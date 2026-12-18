#!/bin/bash
# Runtime evidence for the backup-restore capability.
#
# A stopped SQLite deployment is backed up, a fresh volume is restored from the
# archive, and the restored deployment must answer readiness with the archived
# database, keys and secret values. The refusal paths are asserted too: a
# running application, a held lock, encryption without its inputs, a crafted or
# tampered archive, a differing key or secret file, a rollback failure, and an
# archive built for another database vendor. `BACKUP_RESTORE_VENDOR=mariadb`
# runs the backup-only external-database scenario.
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

[ -d backups ] && BACKUPS_EXISTED=1

# Every compose and docker call runs under the run's own project and a timeout.
dk() { timeout "$DK_TIMEOUT" docker "$@"; }
compose() { timeout "$HELPER_TIMEOUT" docker compose -f "$COMPOSE_FILE" "$@"; }
compose_down() { timeout "$HELPER_TIMEOUT" docker compose -f "$COMPOSE_FILE" down "$@"; }

export COMPOSE_PROJECT_NAME="$PROJECT"
export PI_COMPOSE_FILE="$COMPOSE_FILE"
export BACKUP_RESTORE_SECRETS_DIR="$SECRETS"
export BACKUP_RESTORE_DB_VENDOR="$VENDOR"
export PRIVACYIDEA_IMAGE="$IMAGE"

cleanup() {
    local ids
    compose_down -v --remove-orphans >/dev/null 2>&1 || true
    ids=$(dk ps -aq --filter "name=^${PREFIX}" 2>/dev/null || true)
    if [ -n "$ids" ]; then
        # shellcheck disable=SC2086 # one container id per word, on purpose
        dk rm -f $ids >/dev/null 2>&1 || true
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
if grep -rn "sudo" Makefile scripts/backup.sh scripts/restore.sh >/dev/null 2>&1; then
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
    compose exec -T pi-db test ! -e /tmp/privacyidea-backup-defaults ||
        fail "the database client defaults file outlived the backup"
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
# A working shim shows where the encrypted run stages its plaintext inputs.
cat >"$WORKDIR/shim/age" <<'SH'
#!/bin/sh
out=
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out=$2; shift 2 ;;
        -r) shift 2 ;;
        *) shift ;;
    esac
done
if [ -n "$out" ]; then
    cat >"$out"
else
    cat >/dev/null
fi
SH
chmod 755 "$WORKDIR/shim/age"
(
    export PATH="$WORKDIR/shim:$PATH"
    export AGE_RECIPIENT="age1qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0qa0"
    bash scripts/backup.sh --encrypt >"$WORKDIR/encrypted.log" 2>&1
) || fail "the encrypted backup with a working age shim failed"
assert_contains "$WORKDIR/encrypted.log" "memory-backed" \
    "an encrypted run did not stage in memory-backed storage"
FAKE_ARCHIVE=$(tail -n 1 "$WORKDIR/encrypted.log")
[ -f "$FAKE_ARCHIVE" ] && rm -f "$FAKE_ARCHIVE"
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
