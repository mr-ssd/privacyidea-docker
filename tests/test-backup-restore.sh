#!/bin/bash
# Runtime evidence for the backup-restore capability.
#
# A stopped SQLite deployment is backed up, a fresh volume is restored from the
# archive, and the restored deployment must answer readiness with the archived
# database, keys and secret values. The refusal paths are asserted too: a
# running application, a held lock, encryption without its inputs, a crafted or
# tampered archive, a differing key or secret file, a rollback failure, an
# archive built for another database vendor, an ambiguous or invalid service
# selection, a data mount that cannot be verified, and any active writer (web,
# scheduler or a peer on the same mount). `BACKUP_RESTORE_VENDOR=mariadb` runs
# the backup-only external-database scenario with its dump-service refusals.
#
# Usage: IMAGE=privacyidea:test bash tests/test-backup-restore.sh
#        IMAGE=privacyidea:test BACKUP_RESTORE_VENDOR=mariadb \
#          bash tests/test-backup-restore.sh
#
# The image is not built here: run `make build IMAGE=privacyidea IMAGE_TAG=test`
# first. The stack comes from docker-compose-backup-test.yml under this run's
# own project name, so it never touches the shipped compose files or the
# operator's secrets/ directory. Every container and volume carries this run's
# prefix; a trap removes the stack, its volumes and the staging directory on
# success, failure and interruption. All Docker calls are time-limited and
# every readiness wait is bounded by 90 s. Output names only the scenario and
# the failed assertion: no key, secret, password or database URI is printed.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

IMAGE=${IMAGE:-privacyidea:test}
VENDOR=${BACKUP_RESTORE_VENDOR:-sqlite}
case "$VENDOR" in
    sqlite | mariadb) ;;
    *)
        echo "unsupported BACKUP_RESTORE_VENDOR='$VENDOR' (expected sqlite or mariadb)" >&2
        exit 1
        ;;
esac

COMPOSE_FILE=docker-compose-backup-test.yml
PREFIX="backup-restore-${VENDOR}-$$"
PROJECT=$PREFIX
VOLUME_DATA="${PROJECT}_backup_test_data"
VOLUME_DB="${PROJECT}_backup_test_db"
WAIT_LIMIT=90
# The first start of the MariaDB variant bootstraps the schema over the network
# and can take longer than the 90 s bound that the restored-deployment scenario
# carries; that 90 s bound still applies to every restored start.
FRESH_WAIT=$WAIT_LIMIT
HELPER_TIMEOUT=240
DK_TIMEOUT=60

WORKDIR=$(mktemp -d)
SECRETS="$WORKDIR/secrets"
SCENARIO="harness"
BACKUP_ARCHIVE=
LAST_LOG=
BACKUPS_EXISTED=0
# Projects of the generated variants, removed by the trap, and the bind-mounted
# data directory of one of them, whose files belong to the container's user.
OWN_PROJECTS=()
BIND_DIR="$WORKDIR/bound"

[ -d backups ] && BACKUPS_EXISTED=1

# Every compose and docker call runs under the run's own project and a timeout.
dk() { timeout "$DK_TIMEOUT" docker "$@"; }
compose() { timeout "$HELPER_TIMEOUT" docker compose -f "$COMPOSE_FILE" "$@"; }
compose_down() { timeout "$HELPER_TIMEOUT" docker compose -f "$COMPOSE_FILE" --profile cron down "$@"; }

export COMPOSE_PROJECT_NAME="$PROJECT"
export PI_COMPOSE_FILE="$COMPOSE_FILE"
export BACKUP_RESTORE_SECRETS_DIR="$SECRETS"
export BACKUP_RESTORE_DB_VENDOR="$VENDOR"
export PRIVACYIDEA_IMAGE="$IMAGE"

cleanup() {
    local ids project
    for project in ${OWN_PROJECTS[@]+"${OWN_PROJECTS[@]}"}; do
        COMPOSE_PROJECT_NAME="$project" compose_down -v --remove-orphans >/dev/null 2>&1 || true
    done
    if [ -d "$BIND_DIR" ]; then
        dk run --rm --user 0 -v "$BIND_DIR:/bound" --entrypoint find "$IMAGE" /bound -mindepth 1 -delete >/dev/null 2>&1 || true
    fi
    export COMPOSE_PROJECT_NAME="$PROJECT"
    compose_down -v --remove-orphans >/dev/null 2>&1 || true
    ids=$(dk ps -aq --filter "name=^${PREFIX}" 2>/dev/null || true)
    if [ -n "$ids" ]; then
        # shellcheck disable=SC2086 # one container id per word, on purpose
        dk rm -fv $ids >/dev/null 2>&1 || true
    fi
    ids=$(dk volume ls -q --filter "name=^${PREFIX}" 2>/dev/null || true)
    if [ -n "$ids" ]; then
        # shellcheck disable=SC2086 # one volume name per word, on purpose
        dk volume rm -f $ids >/dev/null 2>&1 || true
    fi
    rm -rf "$WORKDIR"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

scenario() {
    SCENARIO="$1"
    echo "[scenario] ${SCENARIO}"
}

fail() {
    echo "[FAIL] ${SCENARIO}: $1" >&2
    exit 1
}

assert_equals() {
    [ "$1" = "$2" ] || fail "$3 (expected '$2', got '$1')"
}

assert_contains() {
    grep -Fq -- "$2" "$1" || fail "$3"
}

assert_not_contains() {
    if grep -Fq -- "$2" "$1"; then
        fail "$3"
    fi
}

# ---------------------------------------------------------------------------
# Secrets, stack and readiness.

new_secret() {
    head -c 32 /dev/urandom | od -An -v -tx1 | tr -d ' \n'
}

# The fixture's five file-backed secrets; the check supplies its own so it
# never reads or writes the operator's secrets/ directory.
ensure_secret_files() {
    local id mode
    mkdir -p "$SECRETS"
    chmod 700 "$SECRETS"
    for id in pi_db_root_password pi_db_password pi_secret_key pi_pepper pi_admin_password; do
        if [ -s "$SECRETS/$id" ]; then
            continue
        fi
        new_secret >"$SECRETS/$id"
        chmod 644 "$SECRETS/$id"
    done
    mode=$(stat -c '%a' "$SECRETS" 2>/dev/null || stat -f '%Lp' "$SECRETS")
    [ "${mode:1}" = "00" ] || fail "the secret directory is not private (mode $mode)"
}

app_container() {
    compose ps -aq pi-app 2>/dev/null | sed -n '1p'
}

app_running() {
    local container
    container=$(app_container)
    [ -n "$container" ] || return 1
    [ "$(dk inspect -f '{{.State.Running}}' "$container")" = "true" ]
}

wait_app_stopped() {
    local deadline=$(( $(date +%s) + 30 ))
    while app_running; do
        [ "$(date +%s)" -lt "$deadline" ] || fail "the application container did not stop"
        sleep 1
    done
}

app_port() {
    compose port pi-app 8080 2>/dev/null | sed 's/.*://' || true
}

ready_code() {
    local port
    port=$(app_port)
    if [ -z "$port" ]; then
        printf ''
        return 0
    fi
    curl -s -o "$WORKDIR/ready.body" --max-time 3 -w '%{http_code}' \
        "http://127.0.0.1:${port}/healthz/readyz" 2>/dev/null || true
}

wait_ready() {
    local limit=${1:-$WAIT_LIMIT}
    local deadline=$(( $(date +%s) + limit ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if [ "$(ready_code)" = "200" ]; then
            return 0
        fi
        if ! app_running; then
            return 1
        fi
        sleep 1
    done
    return 1
}

start_database() {
    compose up -d --no-build pi-db >/dev/null ||
        fail "starting the MariaDB service failed"
    local deadline=$(( $(date +%s) + WAIT_LIMIT )) container
    container=$(compose ps -aq pi-db | sed -n '1p')
    while [ "$(date +%s)" -lt "$deadline" ]; do
        if [ "$(dk inspect -f '{{.State.Health.Status}}' "$container" 2>/dev/null || true)" = "healthy" ]; then
            return 0
        fi
        sleep 2
    done
    fail "the MariaDB service did not become healthy"
}

start_app() {
    # The SQLite leg starts the application alone: the fixture's depends_on
    # exists so the scripts can name the database service, not to make the
    # SQLite run pull and health-wait on MariaDB.
    if [ "$VENDOR" = sqlite ]; then
        compose up -d --no-build --no-deps pi-app >/dev/null ||
            fail "starting the application service failed"
    else
        compose up -d --no-build pi-app >/dev/null ||
            fail "starting the application service failed"
    fi
}

start_both() {
    if [ "$VENDOR" = mariadb ]; then
        start_database
    fi
    start_app
}

# ---------------------------------------------------------------------------
# Deployment state.

# Token and admin row counts, printed as "<tokens> <admins>".
db_counts() {
    dk run --rm -v "$VOLUME_DATA:/data/privacyidea" --entrypoint /opt/privacyidea/bin/python "$IMAGE" -c '
import sqlite3

connection = sqlite3.connect("/data/privacyidea/privacyidea.db")
tokens = connection.execute("select count(*) from token").fetchone()[0]
admins = connection.execute("select count(*) from admin").fetchone()[0]
print(tokens, admins)
'
}

# Count archives without failing on a fresh checkout, where backups/ does not
# exist yet (find would exit non-zero under pipefail).
archive_count() {
    if [ -d backups ]; then
        find backups -maxdepth 1 -name 'privacyidea-backup-*' 2>/dev/null | wc -l | tr -d ' '
    else
        printf '0'
    fi
}

# The installed encryption key, read through the container so the host never
# needs access to the 0400 file.
read_volume_key() {
    dk run --rm -v "$VOLUME_DATA:/data/privacyidea" --entrypoint /bin/cat "$IMAGE" \
        /data/privacyidea/keys/encfile 2>/dev/null
}

# A fingerprint of the whole data volume, read as the application user.
volume_fingerprint() {
    dk run --rm -v "$VOLUME_DATA:/data/privacyidea" --entrypoint tar "$IMAGE" \
        -C /data/privacyidea -cf - . 2>/dev/null | sha256sum | cut -d' ' -f1
}

# Everything a refused run must leave alone besides the archive count.
deployment_fingerprint() {
    (volume_fingerprint && sha256sum "$SECRETS"/*) | sha256sum | cut -d' ' -f1
}

# A disposable variant of the tracked fixture: the rendered stack through a jq
# filter, written to VARIANT. JSON is valid compose YAML. The resolved names are
# dropped so a variant run under its own project gets its own volumes.
render_variant() {
    VARIANT="$WORKDIR/$1.yml"
    compose config --format json | jq "del(.name, .volumes[]?.name, .networks[]?.name) | $2" >"$VARIANT" ||
        fail "could not render the $1 variant"
}

# Remove the variant's own project, including volumes only the variant declares.
variant_down() {
    COMPOSE_PROJECT_NAME="$OWN_PROJECT" timeout "$HELPER_TIMEOUT" \
        docker compose -f "$VARIANT" down -v --remove-orphans >/dev/null 2>&1 ||
        fail "removing the project of $VARIANT failed"
}

# A compose project of its own for one scenario, set in OWN_PROJECT.
own_project() {
    OWN_PROJECT="$PREFIX-$1"
    OWN_PROJECTS+=("$OWN_PROJECT")
}

# ---------------------------------------------------------------------------
# Script invocations.

# Both runners keep the script's full output in LAST_LOG and also emit it, so
# a caller that captures the output (`expect_refusal`) can inspect it.
backup_run() {
    local log="$WORKDIR/backup.log" status=0
    bash scripts/backup.sh "$@" >"$log" 2>&1 || status=$?
    LAST_LOG=$log
    cat "$log"
    [ "$status" -ne 0 ] && return "$status"
    BACKUP_ARCHIVE=$(tail -n 1 "$log")
    [ -f "$BACKUP_ARCHIVE" ] || fail "the backup reported '$BACKUP_ARCHIVE', which does not exist"
    return 0
}

restore_run() {
    local log="$WORKDIR/restore.log" status=0
    bash scripts/restore.sh "$@" >"$log" 2>&1 || status=$?
    LAST_LOG=$log
    cat "$log"
    return "$status"
}

expect_refusal() {
    local pattern="$1" log="$WORKDIR/refusal.log" status=0
    shift
    "$@" >"$log" 2>&1 || status=$?
    LAST_LOG=$log
    [ "$status" -ne 0 ] || fail "expected a refusal, but the command exited 0"
    grep -Fq -- "$pattern" "$log" || {
        cat "$log" >&2
        fail "the refusal did not name '$pattern'"
    }
    return 0
}

# ---------------------------------------------------------------------------
# Archive assertions.

member_list() {
    tar -tzf "$1" | sort
}

assert_members() {
    local archive="$1" expected="$2" actual
    actual=$(member_list "$archive" | tr '\n' ' ')
    assert_equals "$actual" "$expected" "the archive members are not the expected set"
}

extract_archive() {
    local archive="$1" dir="$2"
    rm -rf "$dir"
    mkdir -p "$dir"
    tar -xzf "$archive" -C "$dir" || fail "extracting $archive failed"
}

verify_manifest_checksums() {
    local dir="$1"
    (cd "$dir" && grep -E '^[0-9a-f]{64}  ' MANIFEST | sha256sum --check --quiet -) ||
        fail "a member does not match its manifest checksum"
}

# Rebuild an archive from a directory with the format's member list, so a
# scenario can tamper with one member and keep everything else valid.
rebuild_archive() {
    local dir="$1" target="$2"
    (cd "$dir" && tar -czf "$target" MANIFEST "${ARCHIVE_MEMBERS[@]}")
}

# ---------------------------------------------------------------------------
scenario "the make targets expose backup and restore"
make help >"$WORKDIR/help.log" 2>&1 || fail "make help failed"
assert_contains "$WORKDIR/help.log" "backup" "make help does not list the backup target"
assert_contains "$WORKDIR/help.log" "restore" "make help does not list the restore target"
if make restore >"$WORKDIR/make-restore.log" 2>&1; then
    fail "make restore without FILE exited 0"
fi
assert_contains "$WORKDIR/make-restore.log" "Usage: make restore" "make restore did not print its usage"
grep -Fq -- "--encrypt" <(make -n backup ARGS="--encrypt" 2>&1) ||
    fail "make backup does not forward ARGS"
if grep -rn "sudo" Makefile scripts/*.sh >/dev/null 2>&1; then
    fail "the tooling needs host sudo; the privileged step must live inside a container"
fi

# ---------------------------------------------------------------------------
scenario "the image is present"
if ! dk image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "image $IMAGE not found; run make build IMAGE=privacyidea IMAGE_TAG=test" >&2
    exit 1
fi

ensure_secret_files
if [ "$VENDOR" = mariadb ]; then
    FRESH_WAIT=180
fi

scenario "a fresh ${VENDOR} stack serves readiness"
STARTED=$(date +%s)
start_both
if ! wait_ready "$FRESH_WAIT"; then
    compose logs --tail 30 pi-app 2>&1 | grep -E '^\[(PrivacyIDEA|enckey-canary|INFO|ERROR)\]' >&2 || true
    fail "the fresh ${VENDOR} stack did not become ready"
fi
FRESH_SECONDS=$(( $(date +%s) - STARTED ))
echo "[timing] fresh ${VENDOR} start reached readiness in ${FRESH_SECONDS}s"
COUNTS_BEFORE=""
if [ "$VENDOR" = sqlite ]; then
    COUNTS_BEFORE=$(db_counts) || fail "reading the token and admin row counts failed"
fi
compose logs pi-app >"$WORKDIR/fresh.log" 2>&1 || true
assert_contains "$WORKDIR/fresh.log" "Installed __enckey_canary_v1." \
    "the fresh start did not record the canary"

# ---------------------------------------------------------------------------
scenario "a backup refuses while the application runs"
BEFORE_ARCHIVES=$(archive_count)
expect_refusal "stop it first" backup_run
AFTER_ARCHIVES=$(archive_count)
assert_equals "$AFTER_ARCHIVES" "$BEFORE_ARCHIVES" "a refused backup still wrote an archive"

# ---------------------------------------------------------------------------
scenario "a stopped ${VENDOR} deployment backs up"
compose stop pi-app >/dev/null || fail "stopping the application service failed"
wait_app_stopped
backup_run >/dev/null || fail "the backup of a stopped deployment failed"
ARCHIVE=$BACKUP_ARCHIVE
echo "[timing] archive written: $(basename "$ARCHIVE")"
MODE=$(stat -c '%a' "$ARCHIVE" 2>/dev/null || stat -f '%Lp' "$ARCHIVE")
assert_equals "$MODE" "600" "the archive is not owner-only"
if [ "$BACKUPS_EXISTED" = 0 ]; then
    MODE=$(stat -c '%a' backups 2>/dev/null || stat -f '%Lp' backups)
    assert_equals "$MODE" "700" "the archive directory is not owner-only"
fi

if [ "$VENDOR" = sqlite ]; then
    ARCHIVE_MEMBERS=(privacyidea.db keys/encfile keys/private.pem keys/public.pem data/.privacyidea_initialized secrets/pi_secret_key secrets/pi_pepper)
else
    ARCHIVE_MEMBERS=(database.sql keys/encfile keys/private.pem keys/public.pem data/.privacyidea_initialized secrets/pi_secret_key secrets/pi_pepper secrets/pi_db_password)
fi
EXPECTED="MANIFEST "
for member in "${ARCHIVE_MEMBERS[@]}"; do
    EXPECTED+="$member "
done
EXPECTED=$(printf '%s\n' $EXPECTED | sort | tr '\n' ' ')
assert_members "$ARCHIVE" "$EXPECTED"
if tar -tzf "$ARCHIVE" | grep -Fq "pi_admin_password"; then
    fail "the archive holds the admin password, which the restored database already provides"
fi
extract_archive "$ARCHIVE" "$WORKDIR/good"
verify_manifest_checksums "$WORKDIR/good"
assert_contains "$WORKDIR/good/MANIFEST" "vendor=$VENDOR" "the manifest does not name the database vendor"

if [ "$VENDOR" = sqlite ]; then
    KEYSTONE="$WORKDIR/good/privacyidea.db"
else
    KEYSTONE="$WORKDIR/good/database.sql"
    assert_equals "$(compose exec -T pi-db find /tmp -name 'privacyidea-backup*')" "" \
        "the database client file outlived the backup"
fi
[ -s "$KEYSTONE" ] || fail "the archive holds an empty database member"

# ---------------------------------------------------------------------------
scenario "a backup refuses while another run holds the lock"
mkdir "$WORKDIR/lock.owner"
printf '%s\n' "999999" >"$WORKDIR/lock.owner/pid"
if [ ! -e backups/.lock ]; then
    cp -a "$WORKDIR/lock.owner" backups/.lock
    HELD_LOCK=1
else
    HELD_LOCK=0
fi
if [ "$HELD_LOCK" = 1 ]; then
    expect_refusal "another run holds" backup_run
    rm -rf backups/.lock
fi

# ---------------------------------------------------------------------------
scenario "encryption without its inputs writes nothing"
COUNT_BEFORE=$(archive_count)
expect_refusal "AGE_RECIPIENT" env -u AGE_RECIPIENT bash scripts/backup.sh --encrypt
mkdir "$WORKDIR/shim"
printf '#!/bin/sh\nexit 1\n' >"$WORKDIR/shim/age"
chmod 755 "$WORKDIR/shim/age"
(
    export PATH="$WORKDIR/shim:$PATH"
    export AGE_RECIPIENT="age1qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0"
    expect_refusal "age encryption failed" bash scripts/backup.sh --encrypt
)
# A working shim shows where the encrypted run stages its plaintext inputs. Its
# output is not a readable archive until the shim decrypts it, so the restore
# below proves decryption comes before verification. The real tool is SMIT-141's.
cat >"$WORKDIR/shim/age" <<'SH'
#!/bin/sh
out= decrypt= file=
while [ $# -gt 0 ]; do
    case "$1" in
        -d) decrypt=1; shift ;;
        -o) out=$2; shift 2 ;;
        -r | -i) shift 2 ;;
        *) file=$1; shift ;;
    esac
done
if [ -n "$decrypt" ]; then
    [ "$(head -n 1 "$file" | tr -d '\000')" = AGE-SHIM ] || exit 1
    exec tail -n +2 "$file"
fi
{ echo AGE-SHIM; cat; } >"$out"
SH
chmod 755 "$WORKDIR/shim/age"
printf 'shim identity\n' >"$WORKDIR/identity"
(
    export PATH="$WORKDIR/shim:$PATH"
    export AGE_RECIPIENT="age1qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0"
    bash scripts/backup.sh --encrypt >"$WORKDIR/encrypted.log" 2>&1
) || fail "the encrypted backup with a working age shim failed"
assert_contains "$WORKDIR/encrypted.log" "memory-backed" \
    "an encrypted run did not stage in memory-backed storage"
FAKE_ARCHIVE=$(tail -n 1 "$WORKDIR/encrypted.log")
[ -f "$FAKE_ARCHIVE" ] || fail "the encrypted backup reported no archive"
if tar -tzf "$FAKE_ARCHIVE" >/dev/null 2>&1; then
    fail "the encrypted archive is readable without decrypting it"
fi
DECRYPT_MODE=()
[ "$VENDOR" = sqlite ] || DECRYPT_MODE=(--secrets-only)
(
    export PATH="$WORKDIR/shim:$PATH"
    restore_run ${DECRYPT_MODE[@]+"${DECRYPT_MODE[@]}"} --identity "$WORKDIR/identity" "$FAKE_ARCHIVE" >/dev/null
) || fail "an archive decrypted through the age shim did not restore"
assert_contains "$WORKDIR/restore.log" "archive verified: format 1" "the decrypted archive was not verified"
rm -f "$FAKE_ARCHIVE"
COUNT_AFTER=$(archive_count)
assert_equals "$COUNT_AFTER" "$COUNT_BEFORE" "a refused encrypted backup still wrote an archive"
NEWER=$(find backups -maxdepth 1 -name '*.tar.gz' -newer "$ARCHIVE" 2>/dev/null || true)
if [ -n "$NEWER" ]; then
    fail "a refused encrypted backup left a plaintext archive behind"
fi

# ---------------------------------------------------------------------------
scenario "an archive with a parent-directory member is refused before extraction"
mkdir "$WORKDIR/evil"
printf 'x' >"$WORKDIR/evil/evil.txt"
tar -czf "$WORKDIR/parent.tar.gz" -C "$WORKDIR/evil" --transform='s|evil.txt|../evil.txt|' evil.txt 2>/dev/null ||
    fail "could not build the test archive"
FINGERPRINT_BEFORE=$(volume_fingerprint)
expect_refusal "parent-directory segment" restore_run "$WORKDIR/parent.tar.gz"
assert_equals "$(volume_fingerprint)" "$FINGERPRINT_BEFORE" "a refused archive still wrote to the data volume"

scenario "an archive with an absolute member is refused before extraction"
tar -czf "$WORKDIR/absolute.tar.gz" -C "$WORKDIR/evil" --transform='s|evil.txt|/evil.txt|' evil.txt 2>/dev/null ||
    fail "could not build the test archive"
expect_refusal "absolute path" restore_run "$WORKDIR/absolute.tar.gz"
assert_equals "$(volume_fingerprint)" "$FINGERPRINT_BEFORE" "a refused archive still wrote to the data volume"

scenario "an archive with a symbolic-link member is refused before extraction"
mkdir -p "$WORKDIR/link/keys"
ln -s /etc/passwd "$WORKDIR/link/keys/encfile"
tar -czf "$WORKDIR/symlink.tar.gz" -C "$WORKDIR/link" keys ||
    fail "could not build the test archive"
expect_refusal "symbolic-link" restore_run "$WORKDIR/symlink.tar.gz"
assert_equals "$(volume_fingerprint)" "$FINGERPRINT_BEFORE" "a refused archive still wrote to the data volume"

scenario "an archive with a hard-link member is refused before extraction"
mkdir -p "$WORKDIR/hard"
printf 'key' >"$WORKDIR/hard/encfile"
ln "$WORKDIR/hard/encfile" "$WORKDIR/hard/link"
mkdir -p "$WORKDIR/hard/keys"
mv "$WORKDIR/hard/encfile" "$WORKDIR/hard/keys/encfile"
ln "$WORKDIR/hard/keys/encfile" "$WORKDIR/hard/keys/link"
tar -czf "$WORKDIR/hardlink.tar.gz" -C "$WORKDIR/hard" keys ||
    fail "could not build the test archive"
expect_refusal "hard-link" restore_run "$WORKDIR/hardlink.tar.gz"
assert_equals "$(volume_fingerprint)" "$FINGERPRINT_BEFORE" "a refused archive still wrote to the data volume"

scenario "an archive with a duplicated member name is refused before extraction"
tar -czf "$WORKDIR/duplicate.tar.gz" -C "$WORKDIR/good" MANIFEST MANIFEST ||
    fail "could not build the test archive"
expect_refusal "duplicated member name" restore_run "$WORKDIR/duplicate.tar.gz"
assert_equals "$(volume_fingerprint)" "$FINGERPRINT_BEFORE" "a refused archive still wrote to the data volume"

scenario "an archive with a special-file member is refused before extraction"
mkdir -p "$WORKDIR/special/keys"
mkfifo "$WORKDIR/special/keys/encfile"
tar -czf "$WORKDIR/special.tar.gz" -C "$WORKDIR/special" keys ||
    fail "could not build the test archive"
expect_refusal "is not a regular file or directory" restore_run "$WORKDIR/special.tar.gz"
assert_equals "$(volume_fingerprint)" "$FINGERPRINT_BEFORE" "a refused archive still wrote to the data volume"

scenario "extraction runs as the invoking user before any container starts"
mkdir "$WORKDIR/shim-extract"
cat >"$WORKDIR/shim-extract/tar" <<SH
#!/bin/bash
"$(command -v tar)" "\$@"
status=\$?
dir=
while [ \$# -gt 0 ]; do
    case "\$1" in
        -xzf) extract=1 ;;
        -C) dir=\$2 ;;
    esac
    shift
done
if [ "\${extract:-}" = 1 ]; then
    echo "uid=\$(id -u) foreign=\$(find "\$dir" ! -user "\$(id -u)" | wc -l | tr -d ' ')" >>"$WORKDIR/extract.log"
fi
exit "\$status"
SH
cat >"$WORKDIR/shim-extract/docker" <<SH
#!/bin/sh
[ "\$1" != run ] || echo run >>"$WORKDIR/extract.log"
exec "$(command -v docker)" "\$@"
SH
chmod 755 "$WORKDIR/shim-extract/tar" "$WORKDIR/shim-extract/docker"
[ "$(id -u)" != 0 ] || fail "this check must run as an unprivileged user"
cp -a "$WORKDIR/good" "$WORKDIR/unverified"
printf 'tampered' >>"$WORKDIR/unverified/data/.privacyidea_initialized"
rebuild_archive "$WORKDIR/unverified" "$WORKDIR/unverified.tar.gz"
expect_refusal "does not match its manifest checksum" \
    env PATH="$WORKDIR/shim-extract:$PATH" bash scripts/restore.sh "$WORKDIR/unverified.tar.gz"
# One extraction, owned by this user, and no container before verification.
assert_equals "$(cat "$WORKDIR/extract.log")" "uid=$(id -u) foreign=0" \
    "the archive was not extracted by the invoking user alone"
mkdir "$WORKDIR/shim-root"
printf '#!/bin/sh\necho 0\n' >"$WORKDIR/shim-root/id"
chmod 755 "$WORKDIR/shim-root/id"
expect_refusal "must run as the unprivileged operator" \
    env PATH="$WORKDIR/shim-root:$PATH" bash scripts/restore.sh "$ARCHIVE"
assert_equals "$(volume_fingerprint)" "$FINGERPRINT_BEFORE" "a refused restore still wrote to the data volume"

scenario "an ambiguous or missing application service is refused"
cat >"$WORKDIR/ambiguous.yml" <<'YAML'
services:
  one:
    image: alpine:3.24
    environment:
      - PI_DB_VENDOR=sqlite
  two:
    image: alpine:3.24
    environment:
      - PI_DB_VENDOR=sqlite
YAML
expect_refusal "ambiguous" env PI_COMPOSE_FILE="$WORKDIR/ambiguous.yml" bash scripts/backup.sh
cat >"$WORKDIR/no-app.yml" <<'YAML'
services:
  only:
    image: alpine:3.24
    environment:
      - PI_OTHER=value
YAML
expect_refusal "no service" env PI_COMPOSE_FILE="$WORKDIR/no-app.yml" bash scripts/backup.sh
cat >"$WORKDIR/bad-vendor.yml" <<'YAML'
services:
  one:
    image: alpine:3.24
    environment:
      - PI_DB_VENDOR=cockroach
YAML
expect_refusal "unsupported PI_DB_VENDOR" env PI_COMPOSE_FILE="$WORKDIR/bad-vendor.yml" bash scripts/backup.sh

# ---------------------------------------------------------------------------
# Recovery targets and writers. Every variant is disposable YAML rendered from
# the tracked fixture into this run's temporary directory, so no further
# compose-named file is tracked. Unless it names a project of its own, a
# variant addresses the running fixture's project.

assert_untouched() {
    assert_equals "$(archive_count) $(deployment_fingerprint)" "$UNTOUCHED" "$1"
}

# Each refusal is checked on every entry point that could write something.
expect_backup_refusal() {
    local pattern="$1" file="$2"
    shift 2
    expect_refusal "$pattern" env PI_COMPOSE_FILE="$file" bash scripts/backup.sh "$@"
    assert_untouched "a refused backup wrote an archive or changed the deployment"
}

expect_restore_refusal() {
    local pattern="$1" file="$2"
    shift 2
    expect_refusal "$pattern" env PI_COMPOSE_FILE="$file" bash scripts/restore.sh --force "$@" "$ARCHIVE"
    assert_untouched "a refused forced restore changed the deployment"
}

backup_accepted() {
    local file="$1"
    shift
    PI_COMPOSE_FILE="$file" backup_run "$@" >/dev/null || {
        cat "$LAST_LOG" >&2
        fail "a backup with a resolvable target and drained writers was refused"
    }
    assert_members "$BACKUP_ARCHIVE" "$EXPECTED"
    rm -f "$BACKUP_ARCHIVE"
}

scenario "a backup refuses when a required input is missing or unreadable"
expect_no_archive() {
    local pattern="$1" before
    before=$(archive_count)
    expect_refusal "$pattern" bash scripts/backup.sh
    assert_equals "$(archive_count)" "$before" "a backup without a required input wrote an archive"
}
REQUIRED_SECRETS=(pi_secret_key pi_pepper)
[ "$VENDOR" = sqlite ] || REQUIRED_SECRETS+=(pi_db_password)
for id in "${REQUIRED_SECRETS[@]}"; do
    mv "$SECRETS/$id" "$WORKDIR/held-secret"
    expect_no_archive "the secret file for '$id'"
    : >"$SECRETS/$id"
    expect_no_archive "the secret file for '$id'"
    rm -f "$SECRETS/$id"
    mv "$WORKDIR/held-secret" "$SECRETS/$id"
    chmod 000 "$SECRETS/$id"
    expect_no_archive "cannot be read"
    chmod 644 "$SECRETS/$id"
done
# Rename one entry of the data volume.
volume_rename() {
    dk run --rm --user 0 -v "$VOLUME_DATA:/data/privacyidea" --entrypoint mv "$IMAGE" \
        "/data/privacyidea/$1" "/data/privacyidea/$2" || fail "could not rename $1 in the data volume"
}
volume_rename keys keys.held
expect_no_archive "could not read the key directory"
volume_rename keys.held keys
for entry in keys/encfile keys/private.pem keys/public.pem; do
    volume_rename "$entry" held
    expect_no_archive "($entry) is missing"
    volume_rename held "$entry"
done
printf 'services: [\n' >"$WORKDIR/unrenderable.yml"
PI_COMPOSE_FILE="$WORKDIR/unrenderable.yml" expect_no_archive "could not render"
PI_COMPOSE_FILE="$WORKDIR/absent.yml" expect_no_archive "does not exist"

UNTOUCHED="$(archive_count) $(deployment_fingerprint)"

scenario "the web service is inferred beside a scheduler and selected when ambiguous"
COMPOSE_PROFILES=cron backup_accepted "$COMPOSE_FILE"
render_variant two-webs '.services["pi-other"] = .services["pi-app"]'
expect_backup_refusal "select one with --app-service" "$VARIANT"
expect_restore_refusal "select one with --app-service" "$VARIANT"
expect_restore_refusal "select one with --app-service" "$VARIANT" --secrets-only
backup_accepted "$VARIANT" --app-service pi-app

scenario "an invalid application selection is refused"
expect_backup_refusal "is not a service" "$COMPOSE_FILE" --app-service absent
expect_backup_refusal "declares no PI_DB_VENDOR" "$COMPOSE_FILE" --app-service pi-db
expect_restore_refusal "is not a service" "$COMPOSE_FILE" --secrets-only --app-service absent
export COMPOSE_PROFILES=cron
expect_backup_refusal "is a scheduler" "$COMPOSE_FILE" --app-service pi-cron
expect_restore_refusal "is a scheduler" "$COMPOSE_FILE" --app-service pi-cron
unset COMPOSE_PROFILES
render_variant bad-vendor '.services["pi-app"].environment.PI_DB_VENDOR = "cockroach"'
expect_restore_refusal "unsupported PI_DB_VENDOR" "$VARIANT" --app-service pi-app

scenario "a missing or ambiguous application container is refused"
own_project missing
export COMPOSE_PROJECT_NAME="$OWN_PROJECT"
expect_backup_refusal "no application container exists" "$COMPOSE_FILE"
expect_restore_refusal "no application container exists" "$COMPOSE_FILE"
export COMPOSE_PROJECT_NAME="$PROJECT"
compose create --no-recreate --scale pi-app=2 pi-app >/dev/null 2>&1 ||
    fail "creating a second application container failed"
expect_backup_refusal "several application containers" "$COMPOSE_FILE"
expect_restore_refusal "several application containers" "$COMPOSE_FILE"
dk rm -fv "${PROJECT}-pi-app-2" >/dev/null || fail "removing the second application container failed"

# ---------------------------------------------------------------------------
scenario "a running scheduler alone refuses every recovery mode without its profile"
compose --profile cron up -d --no-build --no-deps pi-cron >/dev/null 2>&1 ||
    fail "starting the scheduler container failed"
if compose config --services | grep -Fxq pi-cron; then
    fail "the default render includes the scheduler, so this scenario does not omit its profile"
fi
expect_backup_refusal "service 'pi-cron' is running" "$COMPOSE_FILE"
expect_restore_refusal "service 'pi-cron' is running" "$COMPOSE_FILE"
expect_restore_refusal "service 'pi-cron' is running" "$COMPOSE_FILE" --secrets-only
dk pause "${PROJECT}-pi-cron-1" >/dev/null || fail "pausing the scheduler failed"
expect_backup_refusal "service 'pi-cron' is paused" "$COMPOSE_FILE"
expect_restore_refusal "service 'pi-cron' is paused" "$COMPOSE_FILE" --secrets-only
dk unpause "${PROJECT}-pi-cron-1" >/dev/null || fail "resuming the scheduler failed"
# The documented drain names the scheduler without its profile. The stopped
# container keeps its own anonymous data mount, which must not matter.
compose stop pi-app pi-cron >/dev/null 2>&1 || fail "draining web and cron failed"
backup_accepted "$COMPOSE_FILE"

scenario "initializer selection and one-off writer refusal use role and project identity"
render_variant managed-init '
    .services["pi-init"] = {
        image: .services["pi-app"].image,
        profiles: ["init-test"],
        entrypoint: ["sleep", "infinity"],
        environment: {
            PI_MANAGED_ROLE: "init",
            PI_DB_VENDOR: .services["pi-app"].environment.PI_DB_VENDOR
        }
    }'
COMPOSE_PROFILES=init-test backup_accepted "$VARIANT"
COMPOSE_PROFILES=init-test expect_backup_refusal "is an initializer" "$VARIANT" --app-service pi-init
COMPOSE_PROFILES=init-test expect_restore_refusal "is an initializer" "$VARIANT" --app-service pi-init
init_id=$(timeout "$HELPER_TIMEOUT" docker compose -f "$VARIANT" --profile init-test \
    run -d --no-deps --name "${PROJECT}-active-init" pi-init) ||
    fail "could not start a disposable one-off initializer"
expect_backup_refusal "docker stop $init_id" "$COMPOSE_FILE"
expect_restore_refusal "docker stop $init_id" "$COMPOSE_FILE"
expect_restore_refusal "docker stop $init_id" "$COMPOSE_FILE" --secrets-only
dk rm -fv "$init_id" >/dev/null || fail "removing the one-off initializer failed"
backup_accepted "$COMPOSE_FILE"

scenario "a writer that starts while a restore verifies is refused before the first write"
# The first checksum call comes after the opening writer check has passed.
mkdir "$WORKDIR/shim-race"
cat >"$WORKDIR/shim-race/sha256sum" <<SH
#!/bin/sh
if [ ! -e "$WORKDIR/raced" ]; then
    : >"$WORKDIR/raced"
    docker start "${PROJECT}-pi-cron-1" >/dev/null 2>&1
fi
exec "$(command -v sha256sum)" "\$@"
SH
chmod 755 "$WORKDIR/shim-race/sha256sum"
for mode in --force --secrets-only; do
    [ "$VENDOR" = sqlite ] || [ "$mode" = --secrets-only ] || continue
    rm -f "$WORKDIR/raced"
    expect_refusal "service 'pi-cron' is running" \
        env PATH="$WORKDIR/shim-race:$PATH" bash scripts/restore.sh --force "$mode" "$ARCHIVE"
    assert_contains "$LAST_LOG" "archive verified" "the writer was refused before verification, not after it"
    assert_untouched "a writer that started during verification did not stop the restore"
    compose stop pi-cron >/dev/null 2>&1 || fail "stopping the scheduler failed"
done

scenario "a restarting scheduler is refused"
render_variant restarting '
    .services.crasher = {image: .services["pi-app"].image, entrypoint: ["false"], restart: "always",
        healthcheck: {disable: true}, environment: {PI_CRON_MODE: "true"}}'
timeout "$HELPER_TIMEOUT" docker compose -f "$VARIANT" up -d --no-build --no-deps crasher >/dev/null 2>&1 ||
    fail "starting the crash-looping scheduler failed"
# The Engine doubles its delay per restart, so after eight it stays in the
# restarting state for longer than the refusals take.
for _ in $(seq 90); do
    [ "$(dk inspect -f '{{.RestartCount}}' "${PROJECT}-crasher-1")" -lt 8 ] || break
    sleep 1
done
expect_backup_refusal "service 'crasher' is restarting" "$COMPOSE_FILE"
expect_restore_refusal "service 'crasher' is restarting" "$COMPOSE_FILE"
expect_restore_refusal "service 'crasher' is restarting" "$COMPOSE_FILE" --secrets-only
dk rm -fv "${PROJECT}-crasher-1" >/dev/null || fail "removing the crash-looping scheduler failed"

scenario "another running web service blocks recovery of the selected one"
# It has its own data mount, so only its role identifies it.
render_variant other-web '
    .services["pi-other"] = (.services["pi-app"] | del(.ports, .depends_on)) + {
        entrypoint: ["sleep", "infinity"], init: true, healthcheck: {disable: true},
        volumes: [{type: "volume", target: "/data/privacyidea"}]}'
timeout "$HELPER_TIMEOUT" docker compose -f "$VARIANT" up -d --no-build --no-deps pi-other >/dev/null 2>&1 ||
    fail "starting the other web service failed"
for file in "$VARIANT" "$COMPOSE_FILE"; do
    expect_backup_refusal "service 'pi-other' is running" "$file" --app-service pi-app
    expect_restore_refusal "service 'pi-other' is running" "$file" --app-service pi-app
    expect_restore_refusal "service 'pi-other' is running" "$file" --app-service pi-app --secrets-only
done
dk stop -t 2 "${PROJECT}-pi-other-1" >/dev/null || fail "stopping the other web service failed"
backup_accepted "$VARIANT" --app-service pi-app
dk rm -fv "${PROJECT}-pi-other-1" >/dev/null || fail "removing the other web service failed"

scenario "writer state that cannot be read is refused"
mkdir "$WORKDIR/shim-inspect"
cat >"$WORKDIR/shim-inspect/docker" <<SH
#!/bin/sh
[ "\$1" != inspect ] || exit 1
exec "$(command -v docker)" "\$@"
SH
chmod 755 "$WORKDIR/shim-inspect/docker"
PATH_BEFORE=$PATH
PATH="$WORKDIR/shim-inspect:$PATH"
expect_backup_refusal "writers cannot be established" "$COMPOSE_FILE"
expect_restore_refusal "writers cannot be established" "$COMPOSE_FILE" --secrets-only
PATH=$PATH_BEFORE

scenario "a peer sharing the data mount blocks recovery and an unrelated service does not"
render_variant peers '
    .services["pi-app"] as $app
    | {image: $app.image, entrypoint: ["sleep", "infinity"], init: true, healthcheck: {disable: true}} as $idle
    | .services.unrelated = $idle + {image: "mariadb:10.11"}
    | .services.peer = $idle + {image: "mariadb:10.11", volumes: $app.volumes}'
PEERS=$VARIANT
timeout "$HELPER_TIMEOUT" docker compose -f "$PEERS" up -d --no-build --no-deps peer unrelated >/dev/null 2>&1 ||
    fail "starting the peer containers failed"
# The caller's file does not know the peer: it is found through its project.
for file in "$PEERS" "$COMPOSE_FILE"; do
    expect_backup_refusal "service 'peer' is running" "$file"
    assert_not_contains "$LAST_LOG" "unrelated" "the refusal names a service that cannot write the deployment"
    expect_restore_refusal "service 'peer' is running" "$file"
    expect_restore_refusal "service 'peer' is running" "$file" --secrets-only
done
dk stop -t 2 "${PROJECT}-peer-1" >/dev/null || fail "stopping the peer failed"
backup_accepted "$PEERS"
if [ "$VENDOR" = sqlite ]; then
    restore_run "$ARCHIVE" >/dev/null || fail "an unrelated running service blocked a restore"
fi
restore_run --secrets-only "$ARCHIVE" >/dev/null ||
    fail "an unrelated running service blocked a secrets-only restore"
assert_equals "$(dk inspect -f '{{.State.Running}}' "${PROJECT}-unrelated-1")" "true" \
    "recovery stopped the unrelated service"
dk rm -fv "${PROJECT}-peer-1" "${PROJECT}-unrelated-1" "${PROJECT}-pi-cron-1" >/dev/null ||
    fail "removing the extra containers failed"
# A restore rewrites what it installs, so later comparisons start from here.
UNTOUCHED="$(archive_count) $(deployment_fingerprint)"

scenario "a scheduler blocks seeding secrets on a host without a web container"
own_project rebuilt
export COMPOSE_PROJECT_NAME="$OWN_PROJECT"
compose --profile cron up -d --no-build --no-deps pi-cron >/dev/null 2>&1 ||
    fail "starting the scheduler container failed"
expect_restore_refusal "service 'pi-cron' is running" "$COMPOSE_FILE" --secrets-only
compose stop pi-cron >/dev/null 2>&1 || fail "stopping the scheduler failed"
restore_run --secrets-only "$ARCHIVE" >/dev/null ||
    fail "a stopped scheduler blocked a secrets-only restore without a web container"
export COMPOSE_PROJECT_NAME="$PROJECT"

# ---------------------------------------------------------------------------
scenario "a data mount that differs from the stack's declaration is refused"
render_variant mismatch '.volumes.replacement = {} | .services["pi-app"].volumes[0].source = "replacement"'
expect_backup_refusal "declares volume" "$VARIANT"
expect_restore_refusal "declares volume" "$VARIANT"
render_variant mismatch-bind '.services["pi-app"].volumes = [{type: "bind", source: "/nonexistent/app-data", target: "/data/privacyidea"}]'
expect_backup_refusal "declares bind /nonexistent/app-data" "$VARIANT"
render_variant mismatch-anonymous '.services["pi-app"].volumes = [{type: "volume", target: "/data/privacyidea"}]'
expect_backup_refusal "declares volume anonymous" "$VARIANT"

scenario "an absent, split or unsupported data mount is refused"
# Any image without the data volume serves the absent case; nothing is started.
try_mount() {
    local name="$1" pattern="$2" filter="$3"
    own_project "$name"
    render_variant "$name" "$filter | del(.services[\"pi-app\"].depends_on)"
    COMPOSE_PROJECT_NAME="$OWN_PROJECT" timeout "$HELPER_TIMEOUT" \
        docker compose -f "$VARIANT" create pi-app >/dev/null 2>&1 ||
        fail "creating the $name container failed"
    export COMPOSE_PROJECT_NAME="$OWN_PROJECT"
    expect_backup_refusal "$pattern" "$VARIANT"
    expect_restore_refusal "$pattern" "$VARIANT"
    export COMPOSE_PROJECT_NAME="$PROJECT"
    variant_down
}
try_mount absent "has no mount at /data/privacyidea" \
    '.services["pi-app"].image = "mariadb:10.11" | .services["pi-app"].volumes = []'
try_mount split "has several mounts for its data" \
    '.volumes.keys = {} | .services["pi-app"].volumes += [{type: "volume", source: "keys", target: "/data/privacyidea/keys"}]'
try_mount shadowed "has several mounts for its data" \
    '.services["pi-app"].tmpfs = ["/data/privacyidea/keys"]'
try_mount tmpfs "unsupported type 'tmpfs'" \
    '.services["pi-app"].volumes = [{type: "tmpfs", target: "/data/privacyidea"}]'
try_mount subpath "mounts a subpath" \
    '.services["pi-app"].volumes[0].volume = {subpath: "nested"}'

if [ "$VENDOR" = sqlite ]; then
scenario "anonymous and bind data mounts round-trip like the named one"
# Both the undeclared legacy form, where the image supplies the volume, and an
# explicit anonymous declaration.
round_trip_mount() {
    local name="$1" filter="$2"
    own_project "$name"
    render_variant "$name" "$filter"
    export COMPOSE_PROJECT_NAME="$OWN_PROJECT" PI_COMPOSE_FILE="$VARIANT"
    timeout "$HELPER_TIMEOUT" docker compose -f "$VARIANT" create pi-app >/dev/null 2>&1 ||
        fail "creating the $name container failed"
    restore_run "$ARCHIVE" >/dev/null || {
        cat "$LAST_LOG" >&2
        fail "the restore into a $name data mount failed"
    }
    backup_run >/dev/null || {
        cat "$LAST_LOG" >&2
        fail "the backup of a $name data mount failed"
    }
    extract_archive "$BACKUP_ARCHIVE" "$WORKDIR/$name-tree"
    rm -f "$BACKUP_ARCHIVE"
    for member in "${ARCHIVE_MEMBERS[@]}"; do
        cmp -s "$WORKDIR/$name-tree/$member" "$WORKDIR/good/$member" ||
            fail "the $name data mount does not hold the archived $member"
    done
    export COMPOSE_PROJECT_NAME="$PROJECT" PI_COMPOSE_FILE="$COMPOSE_FILE"
    variant_down
}
round_trip_mount legacy 'del(.services["pi-app"].volumes)'
round_trip_mount anonymous '.services["pi-app"].volumes = [{type: "volume", target: "/data/privacyidea"}]'
mkdir "$BIND_DIR"
dk run --rm --user 0 -v "$BIND_DIR:/bound" --entrypoint chown "$IMAGE" nobody:nogroup /bound ||
    fail "could not give the bind directory to the application user"
round_trip_mount bind ".services[\"pi-app\"].volumes = [{type: \"bind\", source: \"$BIND_DIR\", target: \"/data/privacyidea\"}]"
dk run --rm -v "$BIND_DIR:/bound:ro" --entrypoint test "$IMAGE" -s /bound/privacyidea.db ||
    fail "the restore did not write the bind directory"
assert_untouched "recovery of another project changed this deployment"

scenario "an archive written by the pre-change helper restores and serves"
# A verbatim copy of scripts/backup.sh at f9dd56e, run from a tree of its own.
LEGACY_HELPER=tools/fixtures/backup-f9dd56e.txt
assert_equals "$(sha256sum "$LEGACY_HELPER" | cut -d' ' -f1)" \
    "88996b6a38b6a9e2313d23d0bff8b4dd2790a2e802968fc1af9393da722c54d7" "the pre-change helper is not the original"
mkdir -p "$WORKDIR/legacy/scripts"
cp "$LEGACY_HELPER" "$WORKDIR/legacy/scripts/backup.sh"
PI_COMPOSE_FILE="$PWD/$COMPOSE_FILE" bash "$WORKDIR/legacy/scripts/backup.sh" >"$WORKDIR/legacy.log" 2>&1 || {
    cat "$WORKDIR/legacy.log" >&2
    fail "the pre-change helper wrote no archive"
}
LEGACY_ARCHIVE="$WORKDIR/legacy/$(tail -n 1 "$WORKDIR/legacy.log")"
assert_members "$LEGACY_ARCHIVE" "$EXPECTED"
extract_archive "$LEGACY_ARCHIVE" "$WORKDIR/legacy-tree"
own_project prior
export COMPOSE_PROJECT_NAME="$OWN_PROJECT"
compose create pi-app >/dev/null 2>&1 || fail "creating the target container failed"
restore_run "$LEGACY_ARCHIVE" >/dev/null || {
    cat "$LAST_LOG" >&2
    fail "the pre-change archive was not restored"
}
mkdir "$WORKDIR/legacy-installed"
dk run --rm -v "${OWN_PROJECT}_backup_test_data:/data/privacyidea" --entrypoint tar "$IMAGE" \
    -C /data/privacyidea -cf - privacyidea.db keys .privacyidea_initialized |
    tar -C "$WORKDIR/legacy-installed" -xf - || fail "could not read the restored state"
for member in privacyidea.db keys/encfile keys/private.pem keys/public.pem; do
    cmp -s "$WORKDIR/legacy-installed/$member" "$WORKDIR/legacy-tree/$member" ||
        fail "the restored $member differs from the pre-change archive"
done
cmp -s "$WORKDIR/legacy-installed/.privacyidea_initialized" "$WORKDIR/legacy-tree/data/.privacyidea_initialized" ||
    fail "the restored marker differs from the pre-change archive"
start_app
wait_ready || fail "the deployment restored from the pre-change archive did not become ready"
compose logs pi-app >"$WORKDIR/legacy-start.log" 2>&1 || true
assert_contains "$WORKDIR/legacy-start.log" "__enckey_canary_v1 verified" \
    "the restored start did not verify the pre-change archive's key"
compose_down -v >/dev/null 2>&1 || fail "removing the target project failed"
export COMPOSE_PROJECT_NAME="$PROJECT"
echo "[legacy] format 1 archive of f9dd56e restored: 5 members identical, readiness and key check passed"

scenario "a database service selection is refused for SQLite"
expect_backup_refusal "uses SQLite" "$COMPOSE_FILE" --db-service pi-db
else
# ---------------------------------------------------------------------------
# The client services run no server: they dump through the configured endpoint.
render_variant clients '
    {image: "mariadb:10.11", entrypoint: ["sleep", "infinity"], init: true} as $idle
    | [{source: "pi_db_password", target: "/run/secrets/pi_db_password"}] as $grant
    | .services.granted = $idle + {secrets: $grant}
    | .services.ungranted = $idle + {secrets: [{source: "pi_db_root_password", target: "/run/secrets/pi_db_password"}]}
    | .services.clientless = $idle + {secrets: $grant,
        entrypoint: ["sh", "-c", "rm -f /usr/bin/mysqldump; exec sleep infinity"]}'
CLIENTS=$VARIANT
timeout "$HELPER_TIMEOUT" docker compose -f "$CLIENTS" up -d --no-build --no-deps \
    --scale granted=2 granted ungranted clientless >/dev/null 2>&1 ||
    fail "starting the dump client containers failed"

# The refused client saw no credential file (a created and removed file would
# still show /tmp as changed) and the output carries no credential.
assert_no_transfer() {
    dk diff "${PROJECT}-ungranted-1" >"$WORKDIR/client.diff" || fail "could not inspect the refused client"
    assert_not_contains "$WORKDIR/client.diff" "/tmp" "a refused dump client received a file"
    tr -d '\n' <"$SECRETS/pi_db_password" >"$WORKDIR/secret-pattern"
    if grep -Fq -f "$WORKDIR/secret-pattern" "$LAST_LOG"; then
        fail "a refused backup printed the database password"
    fi
    rm -f "$WORKDIR/secret-pattern"
}

scenario "a dump client without the application's database secret is refused"
expect_backup_refusal "is not authorized for the database credential" "$CLIENTS" --db-service ungranted
assert_no_transfer
jq '.services["pi-app"].environment.PI_DB_HOST = "ungranted"' "$CLIENTS" >"$WORKDIR/inferred-ungranted.yml"
expect_backup_refusal "is not authorized for the database credential" "$WORKDIR/inferred-ungranted.yml"
assert_no_transfer
# A grant added to the file after the container was created is not a grant.
jq '.services.ungranted.secrets = .services.granted.secrets' "$CLIENTS" >"$WORKDIR/stale-grant.yml"
expect_backup_refusal "is not authorized for the database credential" "$WORKDIR/stale-grant.yml" --db-service ungranted
assert_no_transfer

scenario "an ambiguous, unknown or unusable dump service is refused"
expect_backup_refusal "several running containers" "$CLIENTS" --db-service granted
jq '.services["pi-app"].environment.PI_DB_HOST = "granted"' "$CLIENTS" >"$WORKDIR/inferred-several.yml"
expect_backup_refusal "several running containers" "$WORKDIR/inferred-several.yml"
expect_backup_refusal "has no usable mysqldump" "$CLIENTS" --db-service clientless
expect_backup_refusal "is not a service" "$CLIENTS" --db-service absent
jq '.services["pi-app"].environment.PI_DB_HOST = "db.example.net"' "$CLIENTS" >"$WORKDIR/external-host.yml"
expect_backup_refusal "with --db-service" "$WORKDIR/external-host.yml"

scenario "an explicitly selected authorized client dumps the configured endpoint"
dk rm -fv "${PROJECT}-granted-2" >/dev/null || fail "removing the second client failed"
backup_accepted "$COMPOSE_FILE" --db-service pi-db
backup_accepted "$CLIENTS" --db-service granted

scenario "the credential is private to the run inside the dump client"
# Entries with the earlier fixed name and with this run's prefix must survive,
# and a wrapper around the client records the modes it is given.
CLIENT="${PROJECT}-granted-1"
dk exec "$CLIENT" sh -c '
    set -eu
    echo unrelated >/tmp/privacyidea-backup-defaults
    chmod 644 /tmp/privacyidea-backup-defaults
    mkdir /tmp/privacyidea-backup.unrelated
    echo unrelated >/tmp/privacyidea-backup.unrelated/client
    rm /usr/bin/mysqldump
    cat >/usr/bin/mysqldump <<"SH"
#!/bin/sh
file=${1#--defaults-extra-file=}
stat -c %a "$(dirname "$file")" "$file" >/var/client-modes
[ ! -e /var/fail-dump ] || exit 1
exec mariadb-dump "$@"
SH
    chmod 755 /usr/bin/mysqldump
' || fail "could not prepare the dump client"
assert_client_clean() {
    assert_equals "$(dk exec "$CLIENT" sh -c 'cd /tmp && find . -path "./privacyidea-backup*" | sort | tr "\n" " "')" \
        "./privacyidea-backup-defaults ./privacyidea-backup.unrelated ./privacyidea-backup.unrelated/client " \
        "$1 left its credential directory behind or removed an unrelated entry"
    assert_equals "$(dk exec "$CLIENT" cat /tmp/privacyidea-backup-defaults /tmp/privacyidea-backup.unrelated/client | sort -u)" \
        "unrelated" "$1 wrote to an unrelated file"
}
backup_accepted "$CLIENTS" --db-service granted
assert_equals "$(dk exec "$CLIENT" cat /var/client-modes | tr '\n' ' ')" "700 600 " \
    "the credential is accessible to other users of the client container"
assert_client_clean "a successful dump"
dk exec "$CLIENT" touch /var/fail-dump
expect_backup_refusal "mysqldump of database" "$CLIENTS" --db-service granted
assert_client_clean "a failed dump"
dk exec "$CLIENT" sh -c 'printf "#!/bin/sh\nexit 1\n" >/usr/local/bin/mktemp && chmod 755 /usr/local/bin/mktemp && rm /var/client-modes'
expect_backup_refusal "could not create a private directory" "$CLIENTS" --db-service granted
assert_client_clean "a refused credential transfer"
if dk exec "$CLIENT" test -e /var/client-modes; then
    fail "the dump client ran without a private credential directory"
fi

scenario "a stopped or missing database container is refused"
dk stop -t 2 "${PROJECT}-granted-1" >/dev/null || fail "stopping the client failed"
expect_backup_refusal "is not running" "$CLIENTS" --db-service granted
dk rm -fv "${PROJECT}-granted-1" "${PROJECT}-ungranted-1" "${PROJECT}-clientless-1" >/dev/null ||
    fail "removing the dump clients failed"
expect_backup_refusal "has no container" "$CLIENTS" --db-service granted
compose stop pi-db >/dev/null 2>&1 || fail "stopping the database failed"
expect_backup_refusal "'pi-db' is not running" "$COMPOSE_FILE"
start_database
fi

# ---------------------------------------------------------------------------
scenario "four simultaneous backups write exactly one archive"
BEFORE_PAR=$(archive_count)
PAR_PIDS=()
for i in 1 2 3 4; do
    bash scripts/backup.sh >"$WORKDIR/par$i.log" 2>&1 &
    PAR_PIDS+=("$!")
done
for pid in "${PAR_PIDS[@]}"; do
    wait "$pid" || true
done
AFTER_PAR=$(archive_count)
assert_equals "$((AFTER_PAR - BEFORE_PAR))" "1" "concurrent backups did not write exactly one archive"
if ! grep -lq "another run holds" "$WORKDIR"/par*.log; then
    fail "concurrent backups did not report the held lock"
fi
[ ! -e backups/.lock ] || fail "a concurrent backup left the lock behind"
find backups -maxdepth 1 -name '.lock.*' | grep -q . &&
    fail "a concurrent backup nested a lock staging directory behind"

scenario "the archived secrets install on a stack with non-canonical secret ids"
QA_SECRETS="$WORKDIR/qa-secrets"
mkdir -m 700 "$QA_SECRETS"
for id in qa_secret_key qa_pepper qa_db_password; do
    printf 'different-%s-value' "$id" >"$QA_SECRETS/$id"
    chmod 644 "$QA_SECRETS/$id"
done
cat >"$WORKDIR/qa-secrets.yml" <<YAML
services:
  qa-app:
    image: alpine:3.24
    environment:
      - PI_DB_VENDOR=$VENDOR
      - PI_DB_NAME=privacyidea
      - PI_DB_HOST=qa-db
      - PI_DB_USER=privacyidea
      - PI_SECRET_KEY_FILE=/run/secrets/qa_secret_key
      - PI_PEPPER_FILE=/run/secrets/qa_pepper
      - PI_DB_PASSWORD_FILE=/run/secrets/qa_db_password
    secrets:
      - qa_secret_key
      - qa_pepper
      - qa_db_password
    depends_on:
      qa-db:
        condition: service_started
  qa-db:
    image: alpine:3.24
secrets:
  qa_secret_key:
    file: $QA_SECRETS/qa_secret_key
  qa_pepper:
    file: $QA_SECRETS/qa_pepper
  qa_db_password:
    file: $QA_SECRETS/qa_db_password
YAML
expect_refusal "differing secret file" env PI_COMPOSE_FILE="$WORKDIR/qa-secrets.yml" bash scripts/restore.sh --secrets-only "$ARCHIVE"
env PI_COMPOSE_FILE="$WORKDIR/qa-secrets.yml" bash scripts/restore.sh --secrets-only --force "$ARCHIVE" >/dev/null ||
    fail "the secrets-only restore did not map the non-canonical secret ids"
for pair in "qa_secret_key pi_secret_key" "qa_pepper pi_pepper" "qa_db_password pi_db_password"; do
    set -- $pair
    [ -f "$WORKDIR/good/secrets/$2" ] || continue
    cmp -s "$QA_SECRETS/$1" "$WORKDIR/good/secrets/$2" ||
        fail "the secrets-only restore did not write the archived value to $1"
done

# ---------------------------------------------------------------------------
scenario "an archive built for another database vendor is verified, then refused"
if [ "$VENDOR" = sqlite ]; then
    # A sound external archive: the format's members for that vendor, a valid
    # manifest, so verification passes and the refusal is the vendor gate.
    mkdir -p "$WORKDIR/foreign"
    cp -a "$WORKDIR/good/keys" "$WORKDIR/good/data" "$WORKDIR/good/secrets" "$WORKDIR/foreign/"
    printf 'CREATE TABLE foreign_probe (id INT);\n' >"$WORKDIR/foreign/database.sql"
    printf 'archived-db-password' >"$WORKDIR/foreign/secrets/pi_db_password"
    {
        printf 'format=1\nvendor=mariadb\n'
        (cd "$WORKDIR/foreign" &&
            sha256sum database.sql keys/encfile keys/private.pem keys/public.pem \
                data/.privacyidea_initialized secrets/pi_secret_key secrets/pi_pepper \
                secrets/pi_db_password)
    } >"$WORKDIR/foreign/MANIFEST"
    (cd "$WORKDIR/foreign" && tar -czf "$WORKDIR/foreign.tar.gz" MANIFEST \
        database.sql keys/encfile keys/private.pem keys/public.pem \
        data/.privacyidea_initialized secrets/pi_secret_key secrets/pi_pepper \
        secrets/pi_db_password) || fail "could not build the external archive"
    expect_refusal "this change restores SQLite archives only" restore_run "$WORKDIR/foreign.tar.gz"
    expect_refusal "this change restores SQLite archives only" restore_run --force "$WORKDIR/foreign.tar.gz"

    # A corrupt external archive fails verification first: the refusal follows
    # the vendor's archive contract, it does not replace it.
    cp -a "$WORKDIR/foreign" "$WORKDIR/foreign-broken"
    printf 'tampered' >>"$WORKDIR/foreign-broken/database.sql"
    (cd "$WORKDIR/foreign-broken" && tar -czf "$WORKDIR/foreign-broken.tar.gz" MANIFEST \
        database.sql keys/encfile keys/private.pem keys/public.pem \
        data/.privacyidea_initialized secrets/pi_secret_key secrets/pi_pepper \
        secrets/pi_db_password)
    expect_refusal "does not match its manifest checksum" restore_run "$WORKDIR/foreign-broken.tar.gz"
else
    expect_refusal "this change restores SQLite archives only" restore_run "$ARCHIVE"
    expect_refusal "this change restores SQLite archives only" restore_run --force "$ARCHIVE"
    cp -a "$WORKDIR/good" "$WORKDIR/foreign-broken"
    printf 'tampered' >>"$WORKDIR/foreign-broken/database.sql"
    rebuild_archive "$WORKDIR/foreign-broken" "$WORKDIR/foreign-broken.tar.gz"
    expect_refusal "does not match its manifest checksum" restore_run "$WORKDIR/foreign-broken.tar.gz"
fi

# A rollback only visits the members the snapshot recorded: the fixture maps a
# database-password file even for SQLite, and it must survive untouched.
scenario "a failed commit restores the snapshotted members and leaves the others"
printf 'fixture-db-password' >"$SECRETS/pi_db_password"
chmod 644 "$SECRETS/pi_db_password"
DB_PW_BEFORE=$(sha256sum "$SECRETS/pi_db_password" | cut -d' ' -f1)
# The first member is given a distinguishable pre-run value, so the assertion
# proves the rollback restored it rather than leaving the archive's own.
printf 'pre-run-application-secret' >"$SECRETS/pi_secret_key"
chmod 644 "$SECRETS/pi_secret_key"
SECRET_BEFORE=$(sha256sum "$SECRETS/pi_secret_key" | cut -d' ' -f1)
# A directory at one target path makes that write fail after the first one.
mkdir -p "$WORKDIR/blocker"
mv "$SECRETS/pi_pepper" "$WORKDIR/blocker/pi_pepper"
mkdir "$SECRETS/pi_pepper"
chmod 500 "$SECRETS/pi_pepper"
expect_refusal "installing the archived secret files failed" \
    restore_run --secrets-only --force "$ARCHIVE"
chmod 700 "$SECRETS/pi_pepper"
rmdir "$SECRETS/pi_pepper"
cp -p "$WORKDIR/blocker/pi_pepper" "$SECRETS/pi_pepper"
assert_equals "$(sha256sum "$SECRETS/pi_secret_key" | cut -d' ' -f1)" "$SECRET_BEFORE" \
    "a failed secrets-only commit did not restore the first member it had written"
assert_equals "$(sha256sum "$SECRETS/pi_db_password" | cut -d' ' -f1)" "$DB_PW_BEFORE" \
    "a failed secrets-only commit changed a member the snapshot never covered"
# Back to the archived values for the scenarios that follow.
cp -p "$WORKDIR/good/secrets/pi_secret_key" "$SECRETS/pi_secret_key"

if [ "$VENDOR" = sqlite ]; then
scenario "a mid-install failure restores the state it replaced"
# A target-only row makes the live database differ from the archive; a dangling
# entry at the marker path makes the install fail after the keys were written,
# so the rollback has a written component to repair.
dk run --rm -v "$VOLUME_DATA:/data/privacyidea" --entrypoint /opt/privacyidea/bin/python "$IMAGE" -c '
import sqlite3

connection = sqlite3.connect("/data/privacyidea/privacyidea.db")
connection.execute("CREATE TABLE IF NOT EXISTS restore_probe (id INT)")
connection.execute("INSERT INTO restore_probe VALUES (1)")
connection.commit()
' || fail "could not create the target-only row"
dk run --rm --user 0 -v "$VOLUME_DATA:/data/privacyidea" --entrypoint /bin/sh "$IMAGE" -c '
    set -eu
    rm -f /data/privacyidea/.privacyidea_initialized
    ln -s /nonexistent/marker /data/privacyidea/.privacyidea_initialized
' || fail "could not stage the failing install step"
dk run --rm -v "$VOLUME_DATA:/data/privacyidea" --entrypoint /bin/cat "$IMAGE" \
    /data/privacyidea/privacyidea.db >"$WORKDIR/db-before-failure.db" || fail "could not read the live database"
expect_refusal "the restore failed while writing the deployment" restore_run "$ARCHIVE"
dk run --rm -v "$VOLUME_DATA:/data/privacyidea" --entrypoint /bin/cat "$IMAGE" \
    /data/privacyidea/privacyidea.db >"$WORKDIR/db-after-failure.db" || fail "could not read the restored database"
cmp -s "$WORKDIR/db-before-failure.db" "$WORKDIR/db-after-failure.db" ||
    fail "a failed install did not restore the database bytes"
for key in encfile private.pem public.pem; do
    dk run --rm -v "$VOLUME_DATA:/data/privacyidea" --entrypoint /bin/cat "$IMAGE" \
        "/data/privacyidea/keys/$key" >"$WORKDIR/$key.after-failure" || fail "could not read the restored key $key"
    cmp -s "$WORKDIR/$key.after-failure" "$WORKDIR/good/keys/$key" ||
        fail "a failed install did not restore the key $key"
done
# The refusals below must not touch the volume in the state these scenarios
# leave it in.
FINGERPRINT_BEFORE=$(volume_fingerprint)
fi

scenario "an interrupted secrets-only commit never leaves a mixed credential set"
# The preserved deployment is running; these scenarios write host files only.
compose stop pi-app >/dev/null 2>&1 || true
wait_app_stopped
# A large pepper member makes the second write long enough for a real SIGTERM
# to land inside it instead of after both writes.
cp -a "$WORKDIR/good" "$WORKDIR/interrupt"
dd if=/dev/zero of="$WORKDIR/interrupt/secrets/pi_pepper" bs=1M count=64 status=none
INTERRUPT_SUM=$(cd "$WORKDIR/interrupt" && sha256sum secrets/pi_pepper | cut -d' ' -f1)
sed -i "s|^[0-9a-f]*  secrets/pi_pepper\$|$INTERRUPT_SUM  secrets/pi_pepper|" "$WORKDIR/interrupt/MANIFEST"
rebuild_archive "$WORKDIR/interrupt" "$WORKDIR/interrupt.tar.gz"
printf 'pre-run-application-secret' >"$SECRETS/pi_secret_key"
chmod 644 "$SECRETS/pi_secret_key"
printf 'pre-run-pepper-value' >"$SECRETS/pi_pepper"
chmod 644 "$SECRETS/pi_pepper"
PRE_SECRET=$(sha256sum "$SECRETS/pi_secret_key" | cut -d' ' -f1)
PRE_PEPPER=$(sha256sum "$SECRETS/pi_pepper" | cut -d' ' -f1)
ARCHIVE_SECRET=$(sha256sum "$WORKDIR/interrupt/secrets/pi_secret_key" | cut -d' ' -f1)
ARCHIVE_PEPPER=$(sha256sum "$WORKDIR/interrupt/secrets/pi_pepper" | cut -d' ' -f1)
bash scripts/restore.sh --secrets-only --force "$WORKDIR/interrupt.tar.gz" \
    >"$WORKDIR/interrupt.log" 2>&1 &
INTERRUPT_PID=$!
FIRST_WRITE_OBSERVED=0
for _ in $(seq 1 2000); do
    if cmp -s "$SECRETS/pi_secret_key" "$WORKDIR/interrupt/secrets/pi_secret_key"; then
        FIRST_WRITE_OBSERVED=1
        break
    fi
    sleep 0.005
done
if [ "$FIRST_WRITE_OBSERVED" = 0 ]; then
    kill -TERM "$INTERRUPT_PID" 2>/dev/null || true
    wait "$INTERRUPT_PID" || true
    fail "the first secret write was not observed before the polling budget expired; the rollback path was not exercised"
fi
ALIVE=0
kill -0 "$INTERRUPT_PID" 2>/dev/null && ALIVE=1
kill -TERM "$INTERRUPT_PID" 2>/dev/null || true
wait "$INTERRUPT_PID" || true
if [ "$ALIVE" = 0 ]; then
    fail "the commit completed before the signal landed; the rollback path was not exercised"
fi
echo "[interrupt] the signal landed while the second write was still running"
AFTER_SECRET=$(sha256sum "$SECRETS/pi_secret_key" | cut -d' ' -f1)
AFTER_PEPPER=$(sha256sum "$SECRETS/pi_pepper" | cut -d' ' -f1)
# The interrupted commit rolled back: both members are the pre-run values.
assert_equals "$AFTER_SECRET" "$PRE_SECRET" \
    "an interrupted commit did not restore the first member it wrote"
assert_equals "$AFTER_PEPPER" "$PRE_PEPPER" \
    "an interrupted commit left a mixed credential set"
assert_contains "$WORKDIR/interrupt.log" "installation failed; restoring the previous state" \
    "an interrupted commit did not run the verified rollback"
# The archived values again for the following scenarios.
cp -p "$WORKDIR/good/secrets/pi_secret_key" "$SECRETS/pi_secret_key"
cp -p "$WORKDIR/good/secrets/pi_pepper" "$SECRETS/pi_pepper"

if [ "$VENDOR" = sqlite ]; then
scenario "a tampered member is refused"
cp -a "$WORKDIR/good" "$WORKDIR/tampered"
printf 'tampered' >>"$WORKDIR/tampered/${KEYSTONE##*/}"
rebuild_archive "$WORKDIR/tampered" "$WORKDIR/tampered.tar.gz"
expect_refusal "checksum" restore_run "$WORKDIR/tampered.tar.gz"
assert_equals "$(volume_fingerprint)" "$FINGERPRINT_BEFORE" "a tampered archive still wrote to the data volume"

scenario "an unknown archive format version is refused"
cp -a "$WORKDIR/good" "$WORKDIR/unknown"
sed -i 's/^format=1$/format=2/' "$WORKDIR/unknown/MANIFEST"
rebuild_archive "$WORKDIR/unknown" "$WORKDIR/unknown.tar.gz"
expect_refusal "format version '2'" restore_run "$WORKDIR/unknown.tar.gz"
assert_equals "$(volume_fingerprint)" "$FINGERPRINT_BEFORE" "an unknown-format archive still wrote to the data volume"

scenario "an archive missing a required member is refused"
cp -a "$WORKDIR/good" "$WORKDIR/missing"
rm -f "$WORKDIR/missing/keys/public.pem"
MISSING_MEMBERS=()
for member in "${ARCHIVE_MEMBERS[@]}"; do
    if [ "$member" != "keys/public.pem" ]; then
        MISSING_MEMBERS+=("$member")
    fi
done
(cd "$WORKDIR/missing" && tar -czf "$WORKDIR/missing.tar.gz" MANIFEST "${MISSING_MEMBERS[@]}") ||
    fail "could not build the test archive"
expect_refusal "missing its required member 'keys/public.pem'" restore_run "$WORKDIR/missing.tar.gz"
assert_equals "$(volume_fingerprint)" "$FINGERPRINT_BEFORE" "a refused archive still wrote to the data volume"

scenario "an encrypted archive without an identity is refused"
printf 'not an age file' >"$WORKDIR/fake.tar.gz.age"
mkdir "$WORKDIR/shim-ok"
printf '#!/bin/sh\nexit 0\n' >"$WORKDIR/shim-ok/age"
chmod 755 "$WORKDIR/shim-ok/age"
(
    unset AGE_IDENTITY
    export PATH="$WORKDIR/shim-ok:$PATH"
    expect_refusal "age identity" restore_run "$WORKDIR/fake.tar.gz.age"
)

scenario "an archive whose key does not decrypt its database is refused before writing"
cp -a "$WORKDIR/good" "$WORKDIR/donor"
chmod 600 "$WORKDIR/donor/keys/encfile"
printf '%s' "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" >"$WORKDIR/donor/keys/encfile"
chmod 400 "$WORKDIR/donor/keys/encfile"
DONOR_SUM=$(cd "$WORKDIR/donor" && sha256sum keys/encfile | cut -d' ' -f1)
sed -i "s|^[0-9a-f]*  keys/encfile\$|$DONOR_SUM  keys/encfile|" "$WORKDIR/donor/MANIFEST"
grep -Fq -- "$DONOR_SUM  keys/encfile" "$WORKDIR/donor/MANIFEST" ||
    fail "could not rebuild the manifest for the donor-key archive"
rebuild_archive "$WORKDIR/donor" "$WORKDIR/donor.tar.gz"
# The live volume carries the same donor key, so the differing-key gate passes
# and the archive's key/database pair is what the pre-commit check must catch.
dk run --rm --user 0 -v "$VOLUME_DATA:/data/privacyidea" -v "$WORKDIR/donor/keys:/src:ro" \
    --entrypoint /bin/sh "$IMAGE" -c '
        set -eu
        cp -a /src/encfile /data/privacyidea/keys/encfile
        chown nobody:nogroup /data/privacyidea/keys/encfile
    ' || fail "could not install the donor key into the data volume"
SECRET_FINGERPRINT=$(sha256sum "$SECRETS/pi_secret_key" "$SECRETS/pi_pepper" "$SECRETS/pi_db_password" 2>/dev/null | sha256sum | cut -d' ' -f1)
KEY_FINGERPRINT=$(read_volume_key | sha256sum | cut -d' ' -f1)
# The pair is proven in a throwaway volume before any write.
expect_refusal "does not decrypt the archived database" restore_run "$WORKDIR/donor.tar.gz"
assert_equals "$(sha256sum "$SECRETS/pi_secret_key" "$SECRETS/pi_pepper" "$SECRETS/pi_db_password" 2>/dev/null | sha256sum | cut -d' ' -f1)" \
    "$SECRET_FINGERPRINT" "a wrong-key archive changed the host secret files"
assert_equals "$(read_volume_key | sha256sum | cut -d' ' -f1)" "$KEY_FINGERPRINT" \
    "a wrong-key archive changed the installed key"
# Put the archived key back so the following scenarios start from the archive.
dk run --rm --user 0 -v "$VOLUME_DATA:/data/privacyidea" -v "$WORKDIR/good/keys:/src:ro" \
    --entrypoint /bin/sh "$IMAGE" -c '
        set -eu
        cp -a /src/encfile /data/privacyidea/keys/encfile
        chown nobody:nogroup /data/privacyidea/keys/encfile
    ' || fail "could not restore the archived key into the data volume"

scenario "unreadable existing keys are refused and left unchanged"
dk run --rm -v "$VOLUME_DATA:/data/privacyidea" --user 0 --entrypoint /bin/sh "$IMAGE" -c '
    chown root:root /data/privacyidea/keys
    chmod 700 /data/privacyidea/keys
' || fail "could not make the installed keys unreadable"
expect_refusal "cannot be read" restore_run "$ARCHIVE"

scenario "a partial key set without encfile is still refused"
dk run --rm -v "$VOLUME_DATA:/data/privacyidea" --user 0 --entrypoint /bin/sh "$IMAGE" -c '
    set -eu
    cd /data/privacyidea
    rm -rf keys
    mkdir keys
    printf k > keys/private.pem
    chown -R root:root keys
    chmod 700 keys
' || fail "could not stage a partial key set"
expect_refusal "cannot be read" restore_run "$ARCHIVE"

# Put the archived keys back with the ownership and modes the following
# scenarios expect.
dk run --rm -v "$VOLUME_DATA:/data/privacyidea" -v "$WORKDIR/good/keys:/src:ro" --user 0 --entrypoint /bin/sh "$IMAGE" -c '
    set -eu
    rm -rf /data/privacyidea/keys
    mkdir /data/privacyidea/keys
    cp -a /src/. /data/privacyidea/keys/
    chmod 0400 /data/privacyidea/keys/encfile /data/privacyidea/keys/private.pem /data/privacyidea/keys/public.pem
    chown -R nobody:nogroup /data/privacyidea/keys
' || fail "could not restore the archived key directory"

scenario "a differing secret file is refused and installed only when forced"
ORIGINAL_SECRET="$WORKDIR/pepper.original"
cp -p "$SECRETS/pi_pepper" "$ORIGINAL_SECRET"
new_secret >"$SECRETS/pi_pepper"
printf '%s' "$(cat "$SECRETS/pi_pepper")" >"$WORKDIR/pepper.changed"
expect_refusal "differing secret file" restore_run "$ARCHIVE"
cmp -s "$SECRETS/pi_pepper" "$WORKDIR/pepper.changed" ||
    fail "a refused restore changed the existing secret file"
restore_run --force "$ARCHIVE" >/dev/null || {
    cat "$LAST_LOG" >&2
    fail "a forced restore failed"
}
cmp -s "$SECRETS/pi_pepper" "$WORKDIR/good/secrets/pi_pepper" ||
    fail "the forced restore did not install the archived secret"
cp -p "$ORIGINAL_SECRET" "$SECRETS/pi_pepper"

# ---------------------------------------------------------------------------
scenario "a differing key file is refused and installed only when forced"
dk run --rm -v "$VOLUME_DATA:/data/privacyidea" --user 0 --entrypoint /bin/sh "$IMAGE" -c '
    set -eu
    mkdir -p /data/privacyidea/keys.donor
    printf "%s" "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef" >/data/privacyidea/keys.donor/encfile
    chmod 400 /data/privacyidea/keys.donor/encfile
    cp -a /data/privacyidea/keys.donor/encfile /data/privacyidea/keys/encfile
    chown nobody:nogroup /data/privacyidea/keys/encfile
' || fail "could not install a donor key"
read_volume_key >"$WORKDIR/donor.encfile" || fail "could not read the donor key"
expect_refusal "differing key file" restore_run "$ARCHIVE"
read_volume_key >"$WORKDIR/after-refusal.encfile" || fail "could not read the refused key"
cmp -s "$WORKDIR/donor.encfile" "$WORKDIR/after-refusal.encfile" ||
    fail "a refused restore changed the installed key"
restore_run --force "$ARCHIVE" >/dev/null ||
    fail "a forced restore after the differing-key refusal failed"
read_volume_key >"$WORKDIR/restored.encfile" || fail "could not read the restored key"
cmp -s "$WORKDIR/restored.encfile" "$WORKDIR/good/keys/encfile" ||
    fail "the forced restore did not install the archived key"

# ---------------------------------------------------------------------------
scenario "a rebuilt host with both volumes and every secret file gone recovers in the documented order"
compose_down >/dev/null 2>&1 || fail "removing the stack containers failed"
dk volume rm "$VOLUME_DATA" >/dev/null 2>&1 || fail "removing the data volume failed"
rm -rf "$SECRETS"

# 1. The archived secrets are seeded before any database initializes, so a
#    fresh external database adopts the archived credential.
restore_run --secrets-only "$ARCHIVE" >/dev/null || fail "restoring the archived secrets only failed"
MODE=$(stat -c '%a' "$SECRETS" 2>/dev/null || stat -f '%Lp' "$SECRETS")
assert_equals "$MODE" "700" "the recreated secret directory is not private"
for id in pi_secret_key pi_pepper; do
    cmp -s "$SECRETS/$id" "$WORKDIR/good/secrets/$id" ||
        fail "the secrets-only restore did not install $id"
    MODE=$(stat -c '%a' "$SECRETS/$id" 2>/dev/null || stat -f '%Lp' "$SECRETS/$id")
    assert_equals "$MODE" "644" "the installed secret $id does not keep the make-secrets mode"
done

# 2. The files the archive does not carry, as `make secrets` recreates them.
ensure_secret_files

# 3. An empty data volume, then the plain restore.
compose create pi-app >/dev/null || fail "creating a stopped application container failed"
STARTED=$(date +%s)
restore_run "$ARCHIVE" >/dev/null || fail "the plain restore on the rebuilt host failed"
RESTORED_SECONDS=$(( $(date +%s) - STARTED ))
echo "[timing] restore completed in ${RESTORED_SECONDS}s"

# 4. The volume holds the archived state, owned by the application user, with
#    owner-only key files.
dk run --rm -v "$VOLUME_DATA:/data/privacyidea" --entrypoint tar "$IMAGE" \
    -C /data/privacyidea -cf - keys .privacyidea_initialized 2>/dev/null | tar -C "$WORKDIR" -xf - ||
    fail "could not read the restored state"
for key in encfile private.pem public.pem; do
    cmp -s "$WORKDIR/keys/$key" "$WORKDIR/good/keys/$key" ||
        fail "the restored key $key differs from the archive"
done
dk run --rm -v "$VOLUME_DATA:/data/privacyidea" --entrypoint /bin/sh "$IMAGE" -c '
    set -eu
    test "$(stat -c %a /data/privacyidea/keys/encfile)" = "400"
    test "$(stat -c %a /data/privacyidea/keys/private.pem)" = "400"
    test "$(stat -c %a /data/privacyidea/keys/public.pem)" = "400"
    test "$(stat -c %U:%G /data/privacyidea/keys/encfile)" = "nobody:nogroup"
    test "$(stat -c %U:%G /data/privacyidea/.privacyidea_initialized)" = "nobody:nogroup"
' || fail "the restored tree is not owned by the application user with owner-only keys"
dk run --rm -v "$VOLUME_DATA:/data/privacyidea" --entrypoint /bin/cat "$IMAGE" \
    /data/privacyidea/privacyidea.db >"$WORKDIR/restored.db" || fail "could not read the restored database"
cmp -s "$WORKDIR/restored.db" "$WORKDIR/good/privacyidea.db" ||
    fail "the restored database differs from the archived database"

# 5. The deployment serves with the archived data and keys.
STARTED=$(date +%s)
start_app
if ! wait_ready; then
    compose logs --tail 40 pi-app 2>&1 | grep -E '^\[(PrivacyIDEA|enckey-canary|INFO|ERROR)\]' >&2 || true
    fail "the restored deployment did not become ready"
fi
RESTORED_START_SECONDS=$(( $(date +%s) - STARTED ))
echo "[timing] restored start reached readiness in ${RESTORED_START_SECONDS}s"
assert_equals "$(ready_code)" "200" "the restored deployment answered readiness with a non-200 status"
grep -Eq '"status"[[:space:]]*:[[:space:]]*"ready"' "$WORKDIR/ready.body" ||
    fail "the restored readiness body does not carry status ready"
compose logs pi-app >"$WORKDIR/restored.log" 2>&1 || true
assert_contains "$WORKDIR/restored.log" "privacyIDEA already initialized; skipping bootstrap" \
    "the restored start re-ran bootstrap"
assert_contains "$WORKDIR/restored.log" "__enckey_canary_v1 verified" \
    "the restored start did not verify the archived key"
COUNTS_AFTER=$(db_counts) || fail "reading the restored token and admin row counts failed"
assert_equals "$COUNTS_AFTER" "$COUNTS_BEFORE" "the restored database row counts differ from the archived deployment"

# The restore output never carries a secret value.
for id in pi_secret_key pi_pepper; do
    # The pattern goes through a file: a secret must never appear in argv.
    cp -p "$SECRETS/$id" "$WORKDIR/secret-pattern" 2>/dev/null || continue
    if grep -Fq -f "$WORKDIR/secret-pattern" "$WORKDIR/restore.log" 2>/dev/null; then
        rm -f "$WORKDIR/secret-pattern"
        fail "the restore output printed the value of a secret"
    fi
    rm -f "$WORKDIR/secret-pattern"
done
if grep -nE -- '-e +PI_(SECRET_KEY|PEPPER)=' scripts/restore.sh >/dev/null 2>&1; then
    fail "the canary helper receives secrets through docker run -e, which docker inspect exposes"
fi

scenario "a partial key set is restored without a false rollback failure"
# Only one key file exists; the install fails at the marker, so the rollback
# must accept the partial set it snapshotted instead of comparing absent keys.
compose stop pi-app >/dev/null 2>&1 || true
wait_app_stopped
dk run --rm --user 0 -v "$VOLUME_DATA:/data/privacyidea" --entrypoint /bin/sh "$IMAGE" -c '
    set -eu
    cd /data/privacyidea
    rm -rf keys
    mkdir keys
    printf key > keys/encfile
    chmod 400 keys/encfile
    chown -R nobody:nogroup keys
    rm -f .privacyidea_initialized
    ln -s /nonexistent/marker .privacyidea_initialized
' || fail "could not stage the partial key set"
expect_refusal "the restore failed while writing the deployment" restore_run --force "$ARCHIVE"
if grep -Fq "could not be fully restored" "$LAST_LOG"; then
    fail "a partial key set reported a false rollback failure"
fi
dk run --rm -v "$VOLUME_DATA:/data/privacyidea" --entrypoint /bin/sh "$IMAGE" -c '
    set -eu
    test -f /data/privacyidea/keys/encfile
    test ! -e /data/privacyidea/keys/private.pem
    test ! -e /data/privacyidea/keys/public.pem
' || fail "the partial key set was not restored"
# The archived keys again for the following scenarios.
dk run --rm --user 0 -v "$VOLUME_DATA:/data/privacyidea" -v "$WORKDIR/good/keys:/src:ro" \
    --entrypoint /bin/sh "$IMAGE" -c '
        set -eu
        rm -rf /data/privacyidea/keys
        mkdir /data/privacyidea/keys
        cp -a /src/. /data/privacyidea/keys/
        chmod 0400 /data/privacyidea/keys/encfile /data/privacyidea/keys/private.pem
        chmod 0644 /data/privacyidea/keys/public.pem
        chown -R nobody:nogroup /data/privacyidea/keys
    ' || fail "could not restore the archived key directory"

# ---------------------------------------------------------------------------
compose stop pi-app >/dev/null 2>&1 || true
wait_app_stopped

fi

scenario "a restore refuses while another run holds the lock"
if [ ! -e backups/.lock ]; then
    cp -a "$WORKDIR/lock.owner" backups/.lock
    expect_refusal "another run holds" restore_run "$ARCHIVE"
    rm -rf backups/.lock
fi

# ---------------------------------------------------------------------------
scenario "the run leaves no container or volume behind"
for project in "${OWN_PROJECTS[@]}"; do
    COMPOSE_PROJECT_NAME="$project" compose_down -v --remove-orphans >/dev/null 2>&1 || true
done
compose_down -v --remove-orphans >/dev/null 2>&1 || true
if [ -n "$(dk ps -aq --filter "name=^${PREFIX}" 2>/dev/null || true)" ]; then
    fail "containers of this run were left behind"
fi
if [ -n "$(dk volume ls -q --filter "name=^${PREFIX}" 2>/dev/null || true)" ]; then
    fail "volumes of this run were left behind"
fi

rm -f "$ARCHIVE"
if [ "$VENDOR" = sqlite ]; then
    echo "[ok] sqlite backup and restore round trip passed"
else
    echo "[ok] mariadb backup-only scenario passed"
fi
