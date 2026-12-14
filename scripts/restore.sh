#!/bin/bash
# Restore a privacyIDEA deployment from a backup archive.
#
# The archive is verified on the host, as the invoking user, before anything is
# written: it is copied into private staging, the manifest format and every
# member checksum must match, and the staged tree must hold exactly the members
# the manifest lists. The archived key is then proven against the archived
# database in a throwaway volume. Only after that does a privileged helper
# container copy the verified members into the data volume and install the
# archived secret files, and a failure after that point restores the previous
# state. Nothing is written when any check refuses.
#
# `--secrets-only` installs just the verified archived secret files, so a
# rebuilt host can seed the archived database credential before a fresh
# external database initializes.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
cd "$REPO_ROOT"

COMPOSE_FILE=${PI_COMPOSE_FILE:-docker-compose.yml}
BACKUP_DIR=backups
LOCK_DIR="$BACKUP_DIR/.lock"

ARCHIVE=
ARCHIVE_TAR=
FORCE=0
SECRETS_ONLY=0
IDENTITY=${AGE_IDENTITY:-}
STAGING=
OWN_LOCK=0
COMMIT_STARTED=0
COMMIT_DONE=0
WROTE_SECRETS=0
WROTE_VOLUME=0
KEEP_STAGING=0
SNAPSHOT=
SNAPSHOT_VOLUME=
SNAPSHOT_SECRETS=0
THROWAWAY_VOLUME=

usage() {
    cat <<'EOF'
Usage: scripts/restore.sh FILE [--secrets-only] [--force] [--identity FILE] [--help]

Installs the archived database, keys, bootstrap marker and application secret
files into a stopped deployment. The archive is verified before anything is
written: an unknown format version, a missing member, a checksum mismatch, a
duplicated member, an absolute-path or parent-directory member or a symbolic or
hard link is refused, and the archived key must decrypt the archived database.

Restore is SQLite only. An archive built for an external database is verified,
then refused by name — --force never clears that — because external-database
restore belongs to a separate change; its secret members can still be installed
with --secrets-only.

The application service must be stopped. A differing key file or secret file is
refused unless --force is given. Restore is destructive: take a backup first,
and take the archive from trusted custody or authenticate it independently,
because the manifest proves integrity, not who produced it.

The script refuses to run as host root: extraction is the unprivileged
operator's step, and the only privileged step is a --user 0 helper container.

Options:
  --secrets-only    install only the verified archived secret files, without
                    requiring an application container or a database; this is
                    how a rebuilt host seeds the archived credential before a
                    fresh external database initializes (this change does not
                    restore that database)
  --force           replace a differing key or secret file
  --identity FILE   age identity for a .age archive (or AGE_IDENTITY)
  --help            show this help

Environment:
  PI_COMPOSE_FILE    compose file of the deployment (default docker-compose.yml)
  AGE_IDENTITY       age identity file for a .age archive
  COMPOSE_PROJECT_NAME  compose project, when the stack is not the default one

Requirements on the host: docker with the compose plugin, jq, tar, sha256sum,
and age only for a .age archive.
EOF
}

die() {
    echo "[ERROR] $*" >&2
    exit 1
}

info() {
    echo "[restore] $*"
}

cleanup() {
    if [ "$COMMIT_STARTED" = 1 ] && [ "$COMMIT_DONE" = 0 ]; then
        rollback || true
    fi
    remove_throwaway_volume
    # A failed rollback keeps its volume snapshot: it is the retained original.
    if [ -n "$SNAPSHOT_VOLUME" ] && [ "${ROLLBACK_FAILED:-0}" != 1 ]; then
        docker volume rm -f "$SNAPSHOT_VOLUME" >/dev/null 2>&1 || true
    fi
    if [ "$KEEP_STAGING" != 1 ] && [ -n "$STAGING" ] && [ -d "$STAGING" ]; then
        rm -rf "$STAGING"
    fi
    release_lock
}
trap cleanup EXIT
trap 'exit 130' INT TERM

release_lock() {
    if [ "$OWN_LOCK" = 1 ] && [ -d "$LOCK_DIR" ] && [ "$(cat "$LOCK_DIR/pid" 2>/dev/null)" = "$$" ]; then
        rm -rf "$LOCK_DIR"
    fi
}

# Atomic acquisition: mkdir fails when the directory exists, so an existing
# lock can never be entered, and two contenders can never both own it.
acquire_lock() {
    if ! mkdir "$LOCK_DIR" 2>/dev/null; then
        return 1
    fi
    OWN_LOCK=1
    printf '%s\n' "$$" >"$LOCK_DIR/pid"
    return 0
}

refuse_locked() {
    local owner
    owner=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
    if [ -n "$owner" ]; then
        die "another run holds $LOCK_DIR (pid $owner). If no run is active, remove it by hand: rm -rf $LOCK_DIR"
    fi
    die "$LOCK_DIR is present without a readable owner PID. If no run is active, remove it by hand: rm -rf $LOCK_DIR"
}

require_tools() {
    command -v jq >/dev/null 2>&1 ||
        die "jq is required to read the rendered compose configuration; install it and retry"
    command -v tar >/dev/null 2>&1 || die "tar is required; install it and retry"
    command -v sha256sum >/dev/null 2>&1 || die "sha256sum is required; install it and retry"
    docker compose version >/dev/null 2>&1 ||
        die "docker compose is required; install the compose plugin and retry"
}

STACK_JSON=
APP_SERVICE=
APP_VENDOR=
APP_CONTAINER=
VOLUME_TYPE=
VOLUME_SOURCE=
APP_IMAGE=

# Render the stack and name the application service and its vendor. No
# container is required, so --secrets-only can use this on a rebuilt host.
render_stack() {
    local candidates count
    [ -f "$COMPOSE_FILE" ] || die "compose file $COMPOSE_FILE does not exist (set PI_COMPOSE_FILE)"
    STACK_JSON=$(docker compose -f "$COMPOSE_FILE" config --format json 2>/dev/null) ||
        die "could not render $COMPOSE_FILE with docker compose config"

    candidates=$(jq -r '
        .services | to_entries[]
        | select(.value.environment != null)
        | select(.value.environment | has("PI_DB_VENDOR"))
        | .key' <<<"$STACK_JSON")
    count=$(printf '%s\n' "$candidates" | grep -c . || true)
    if [ "$count" -eq 0 ]; then
        die "no service in $COMPOSE_FILE defines PI_DB_VENDOR, so the application service cannot be identified"
    fi
    if [ "$count" -gt 1 ]; then
        die "several services in $COMPOSE_FILE define PI_DB_VENDOR ($(printf '%s' "$candidates" | tr '\n' ' ')), so the application service is ambiguous"
    fi
    APP_SERVICE=$candidates

    APP_VENDOR=$(jq -r --arg app "$APP_SERVICE" '.services[$app].environment.PI_DB_VENDOR // ""' <<<"$STACK_JSON")
    case "$APP_VENDOR" in
        sqlite | mariadb | mysql | postgresql) ;;
        "") die "service '$APP_SERVICE' declares no PI_DB_VENDOR value" ;;
        *) die "service '$APP_SERVICE' declares unsupported PI_DB_VENDOR '$APP_VENDOR' (supported: sqlite, mariadb, mysql, postgresql)" ;;
    esac

}

resolve_container() {
    local mounts
    APP_CONTAINER=$(docker compose -f "$COMPOSE_FILE" ps -aq "$APP_SERVICE" 2>/dev/null | sed -n '1p')
    [ -n "$APP_CONTAINER" ] ||
        die "no application container exists for service '$APP_SERVICE'. Create one without running bootstrap with: docker compose -f $COMPOSE_FILE create $APP_SERVICE"

    if [ "$(docker inspect -f '{{.State.Running}}' "$APP_CONTAINER")" = "true" ]; then
        die "service '$APP_SERVICE' is running; stop it first: docker compose -f $COMPOSE_FILE stop $APP_SERVICE"
    fi

    mounts=$(docker inspect -f '{{json .Mounts}}' "$APP_CONTAINER")
    VOLUME_TYPE=$(jq -r '([.[] | select(.Destination == "/data/privacyidea")][0] // {}) | .Type // ""' <<<"$mounts")
    VOLUME_SOURCE=$(jq -r '([.[] | select(.Destination == "/data/privacyidea")][0] // {}) | if .Type == "volume" then .Name else .Source end' <<<"$mounts")
    [ -n "$VOLUME_SOURCE" ] ||
        die "the application container of '$APP_SERVICE' has no mount at /data/privacyidea, so the data volume cannot be determined"

    APP_IMAGE=$(docker inspect -f '{{.Image}}' "$APP_CONTAINER")
    [ -n "$APP_IMAGE" ] || die "could not read the image of the application container"
}

refuse_running_application() {
    local container
    container=$(docker compose -f "$COMPOSE_FILE" ps -aq "$APP_SERVICE" 2>/dev/null | sed -n '1p')
    [ -n "$container" ] || return 0
    if [ "$(docker inspect -f '{{.State.Running}}' "$container")" = "true" ]; then
        die "service '$APP_SERVICE' is running; stop it first: docker compose -f $COMPOSE_FILE stop $APP_SERVICE"
    fi
}

secret_id_for_variable() {
    local variable="$1" container_path
    container_path=$(jq -r --arg app "$APP_SERVICE" --arg var "$variable" '.services[$app].environment[$var] // ""' <<<"$STACK_JSON")
    [ -n "$container_path" ] || die "service '$APP_SERVICE' declares no $variable, so the secret file cannot be resolved"
    printf '%s' "${container_path##*/}"
}

secret_host_file_for_id() {
    jq -r --arg id "$1" '.secrets[$id].file // ""' <<<"$STACK_JSON"
}

# Target host file for an archived secret member. The stack's own *_FILE
# variable decides which rendered secret and host file it is, whatever id the
# stack names it (the PostgreSQL example uses pg_secret_key, pg_pepper, ...);
# the archive member name stays canonical.
secret_target_for() {
    local id="$1" variable rendered path
    case "$id" in
        pi_secret_key) variable=PI_SECRET_KEY_FILE ;;
        pi_pepper) variable=PI_PEPPER_FILE ;;
        pi_db_password) variable=PI_DB_PASSWORD_FILE ;;
        *) die "no stack secret maps to the archived member 'secrets/$id'" ;;
    esac
    rendered=$(secret_id_for_variable "$variable")
    path=$(secret_host_file_for_id "$rendered")
    [ -n "$path" ] || die "the rendered stack does not map a host file for secret '$rendered' (from $variable)"
    printf '%s' "$path"
}

# ---------------------------------------------------------------------------
# Archive verification. Everything here runs as the invoking user and writes
# only inside the private staging directory.

ALLOWED_MEMBERS="MANIFEST privacyidea.db database.sql keys/encfile keys/private.pem keys/public.pem data/.privacyidea_initialized secrets/pi_secret_key secrets/pi_pepper secrets/pi_db_password"

TREE=
MANIFEST_VENDOR=
REQUIRED_MEMBERS=

validate_members() {
    local tarfile="$1" names="$STAGING/members" types="$STAGING/types" name line seg type
    local -a segments
    tar -tzf "$tarfile" >"$names" || die "could not list the archive members"
    [ -s "$names" ] || die "the archive is empty"
    [ -z "$(sort "$names" | uniq -d)" ] || die "the archive holds a duplicated member name; refusing"

    tar -tvzf "$tarfile" >"$STAGING/listing" || die "could not inspect the archive member types"
    cut -c1 "$STAGING/listing" >"$types"
    paste -d' ' "$types" "$names" >"$STAGING/pairs"
    while IFS=' ' read -r type name; do
        case "$type" in
            - | d) ;;
            l) die "archive holds a symbolic-link member '$name'; refusing" ;;
            h) die "archive holds a hard-link member '$name'; refusing" ;;
            *) die "archive member '$name' is not a regular file or directory; refusing" ;;
        esac
    done <"$STAGING/pairs"

    while IFS= read -r name; do
        case "$name" in
            /*) die "archive member '$name' is an absolute path; refusing" ;;
        esac
        IFS='/' read -r -a segments <<<"$name"
        for seg in "${segments[@]}"; do
            [ "$seg" != ".." ] || die "archive member '$name' contains a parent-directory segment; refusing"
        done
        case " $ALLOWED_MEMBERS " in
            *" $name "*) ;;
            *) die "archive member '$name' is not part of format 1; refusing" ;;
        esac
    done <"$names"
}

verify_tree() {
    local format listed required member duplicates checksums
    TREE="$STAGING/tree"
    mkdir "$TREE"
    tar -xzf "$ARCHIVE_TAR" -C "$TREE" --no-same-owner || die "could not extract the verified members"

    [ -f "$TREE/MANIFEST" ] || die "the archive holds no MANIFEST member"
    format=$(sed -n 's/^format=//p' "$TREE/MANIFEST")
    [ -n "$format" ] || die "the archive MANIFEST names no format version"
    [ "$format" = "1" ] || die "archive format version '$format' is not supported (this tool reads format 1)"
    MANIFEST_VENDOR=$(sed -n 's/^vendor=//p' "$TREE/MANIFEST")
    [ -n "$MANIFEST_VENDOR" ] || die "the archive MANIFEST names no database vendor"

    case "$MANIFEST_VENDOR" in
        sqlite)
            required="privacyidea.db keys/encfile keys/private.pem keys/public.pem data/.privacyidea_initialized secrets/pi_secret_key secrets/pi_pepper"
            ;;
        mariadb | mysql | postgresql)
            required="database.sql keys/encfile keys/private.pem keys/public.pem data/.privacyidea_initialized secrets/pi_secret_key secrets/pi_pepper secrets/pi_db_password"
            ;;
        *) die "the archive MANIFEST names an unsupported database vendor '$MANIFEST_VENDOR'" ;;
    esac
    REQUIRED_MEMBERS=$required

    # The member list is validated against the format's fixed set before any
    # manifest-supplied path is handed to the checksum reader: every listed
    # member belongs to the vendor's archive contract, appears once, and the
    # staged tree holds exactly those members plus the manifest.
    listed=$(grep -E '^[0-9a-f]{64}  ' "$TREE/MANIFEST" | sed 's/^[0-9a-f]\{64\}  //' | sort || true)
    [ -n "$listed" ] || die "the archive MANIFEST lists no members"
    duplicates=$(printf '%s\n' "$listed" | uniq -d || true)
    [ -z "$duplicates" ] || die "the archive MANIFEST lists a member more than once: $duplicates"
    while IFS= read -r member; do
        case " $required " in
            *" $member "*) ;;
            *) die "the archive MANIFEST lists '$member', which this vendor's archive does not hold" ;;
        esac
    done <<<"$listed"
    for member in $required; do
        printf '%s\n' "$listed" | grep -Fxq "$member" ||
            die "the archive is missing its required member '$member'"
        [ -f "$TREE/$member" ] || die "the archive is missing its required member '$member'"
    done
    printf '%s\n' "$listed" >"$STAGING/expected"
    member=$(cd "$TREE" && find . -type f | sed 's|^\./||' | grep -v '^MANIFEST$' | sort | diff - "$STAGING/expected" || true)
    [ -z "$member" ] || die "the archive holds members the manifest does not list (or the reverse): $member"

    # Only the validated paths are hashed, and only against the manifest lines
    # for those paths.
    checksums="$STAGING/checksums"
    : >"$checksums"
    while IFS= read -r member; do
        grep -E "^[0-9a-f]{64}  $(printf '%s' "$member" | sed 's/[.[\*^$]/\\&/g')$" "$TREE/MANIFEST" >>"$checksums" ||
            die "the archive MANIFEST has no checksum for '$member'"
    done <<<"$listed"
    (cd "$TREE" && sha256sum --check --quiet "$checksums") ||
        die "archive verification failed: a member does not match its manifest checksum"

    # Restore is SQLite only. An external-database archive is verified first,
    # so the operator learns the archive is sound and that only its secrets can
    # be installed here; --force never clears this, and external restore is a
    # separate change.
    if [ "$SECRETS_ONLY" = 0 ]; then
        if [ "$MANIFEST_VENDOR" != "sqlite" ]; then
            die "the archive was built for database vendor '$MANIFEST_VENDOR'; this change restores SQLite archives only. Install its secret members with --secrets-only; external-database restore belongs to a separate change"
        fi
        if [ "$APP_VENDOR" != "sqlite" ]; then
            die "this deployment uses database vendor '$APP_VENDOR'; this change restores SQLite archives only, and external-database restore belongs to a separate change"
        fi
    fi
    info "archive verified: format 1, vendor $MANIFEST_VENDOR, $(printf '%s\n' "$listed" | grep -c .) members"
}

# The caller's archive path is copied into the private staging directory and
# every later step reads that snapshot, so the file cannot change between the
# listing, the type check and the extraction.
snapshot_archive() {
    [ -f "$ARCHIVE" ] || die "archive '$ARCHIVE' is not a regular file"
    ARCHIVE_TAR="$STAGING/archive.tar.gz"
    cp -- "$ARCHIVE" "$ARCHIVE_TAR" || die "could not copy '$ARCHIVE' into the staging directory"
    chmod 600 "$ARCHIVE_TAR"
    if [ "${ARCHIVE%.age}" != "$ARCHIVE" ]; then
        command -v age >/dev/null 2>&1 || die "restoring an encrypted archive requires age on PATH; install it and retry"
        [ -n "$IDENTITY" ] || die "restoring an encrypted archive requires an age identity: pass --identity <file> or set AGE_IDENTITY"
        [ -r "$IDENTITY" ] || die "the age identity '$IDENTITY' is not readable"
        age -d -i "$IDENTITY" "$ARCHIVE_TAR" >"$STAGING/archive.decrypted.tar.gz" ||
            die "decrypting '$ARCHIVE' failed; nothing was written"
        chmod 600 "$STAGING/archive.decrypted.tar.gz"
        ARCHIVE_TAR="$STAGING/archive.decrypted.tar.gz"
    fi
}

# ---------------------------------------------------------------------------
# The archived key/database pair is proven in a throwaway volume before the
# live deployment is touched, so a checksum-valid archive with the wrong key
# can no longer partially replace a deployment.

remove_throwaway_volume() {
    if [ -n "$THROWAWAY_VOLUME" ]; then
        docker volume rm -f "$THROWAWAY_VOLUME" >/dev/null 2>&1 || true
        THROWAWAY_VOLUME=
    fi
}

verify_canary_on() {
    local volume="$1" srm="$STAGING/secrets-mount" args=(--rm) network
    mkdir -p "$srm"
    chmod 755 "$srm"
    install -m 444 "$TREE/secrets/pi_secret_key" "$srm/pi_secret_key"
    install -m 444 "$TREE/secrets/pi_pepper" "$srm/pi_pepper"
    network=$(docker inspect -f '{{range $name, $network := .NetworkSettings.Networks}}{{$name}}{{"\n"}}{{end}}' "$APP_CONTAINER" | sed -n '1p')
    if [ -n "$network" ]; then
        args+=(--network "$network")
    fi
    args+=(-v "$volume:/data/privacyidea")
    args+=(-v "$srm:/run/secrets:ro")
    args+=(-e PI_SECRET_KEY_FILE=/run/secrets/pi_secret_key)
    args+=(-e PI_PEPPER_FILE=/run/secrets/pi_pepper)
    args+=(-e PI_SKIP_BOOTSTRAP=true)
    args+=(-e PI_AUTO_UPDATE=false)
    args+=(-e "PI_DB_VENDOR=sqlite")
    docker run "${args[@]}" --entrypoint /bin/bash "$APP_IMAGE" -c \
        '. configure_privacyidea.sh >/dev/null 2>&1 && exec /usr/local/bin/enckey-canary.py verify'
}

# SQLite: install the archived state into a throwaway volume and verify the key
# against it there, so the live database is never written by the check.
validate_archived_pair() {
    [ "$APP_VENDOR" = sqlite ] || return 0
    THROWAWAY_VOLUME="privacyidea-restore-check-$$"
    docker volume create "$THROWAWAY_VOLUME" >/dev/null || die "could not create the verification volume"
    docker run --rm --user 0 \
        -v "$THROWAWAY_VOLUME:/data/privacyidea" \
        -v "$TREE:/src:ro" \
        --entrypoint /bin/sh "$APP_IMAGE" -c '
            set -eu
            mkdir -p /data/privacyidea/keys
            cp -a /src/privacyidea.db /data/privacyidea/privacyidea.db
            cp -a /src/keys/. /data/privacyidea/keys/
            cp -a /src/data/.privacyidea_initialized /data/privacyidea/.privacyidea_initialized
            chown -R nobody:nogroup /data/privacyidea
        ' || die "could not stage the archived state for verification"
    if ! verify_canary_on "$THROWAWAY_VOLUME" >"$STAGING/canary-check.log" 2>&1; then
        cat "$STAGING/canary-check.log" >&2
        die "the archived key does not decrypt the archived database; nothing was written"
    fi
    remove_throwaway_volume
    info "verified the archived key against the archived database before writing anything"
}

# ---------------------------------------------------------------------------
# State checks against the live deployment.

# Existing key files are read out of the volume as the application user. The
# probe has three answers and only one of them is "no keys": a metadata lookup
# that fails inside the helper is indeterminate, never an empty volume, and a
# copy helper that fails is a refusal even so.
stage_existing_keys() {
    local tarfile="$STAGING/existing.tar" probe=0
    mkdir -p "$STAGING/existing"
    # The probe runs as root because it only reads metadata, and it must see a
    # key set the application user can no longer traverse. `os.lstat` maps a
    # missing entry to absence and every other OSError (a denied or failing
    # lookup on a root-squashed or otherwise restricted mount) to exit 4.
    probe=0
    docker run --rm --user 0 -v "$VOLUME_SOURCE:/data/privacyidea" \
        --entrypoint /opt/privacyidea/bin/python "$APP_IMAGE" -c '
import os
import sys

present = False
for key in ("encfile", "private.pem", "public.pem"):
    try:
        os.lstat(os.path.join("/data/privacyidea/keys", key))
        present = True
    except FileNotFoundError:
        pass
    except OSError:
        sys.exit(4)
sys.exit(3 if present else 0)
' >/dev/null 2>&1 || probe=$?
    case "$probe" in
        0)
            # Verified absence: a fresh volume, and no copy is attempted.
            return 0
            ;;
        3) ;;
        4) die "the key metadata lookup failed inside the helper; whether the data volume holds key files is indeterminate, so refusing to compare them" ;;
        *) die "could not determine whether the data volume holds key files (helper exit $probe); refusing to compare them" ;;
    esac

    docker run --rm -v "$VOLUME_SOURCE:/data/privacyidea" --entrypoint tar "$APP_IMAGE" \
        -C /data/privacyidea -cf - keys >"$tarfile" 2>/dev/null ||
        die "the installed key files cannot be read as the application user; refusing to compare them"
    tar -C "$STAGING/existing" -xf "$tarfile" ||
        die "could not read the installed key files; refusing to compare them"
    rm -f "$tarfile"
}

check_differing_keys() {
    local key differing=()
    for key in keys/encfile keys/private.pem keys/public.pem; do
        if [ -f "$STAGING/existing/$key" ] && ! cmp -s "$STAGING/existing/$key" "$TREE/$key"; then
            differing+=("$key")
        fi
    done
    if [ "${#differing[@]}" -gt 0 ] && [ "$FORCE" != 1 ]; then
        for key in "${differing[@]}"; do
            echo "[WARNING] the archived $key differs from the installed $key;" >&2
        done
        die "refusing to replace a differing key file. Re-run with --force only when you intend to replace it."
    fi
}

# The secret directory is validated before the commit starts, so a bad mode or
# ownership is a refusal with nothing written rather than a rolled-back commit.
check_secret_directories() {
    local member id hostpath dir mode
    for member in "${SECRET_MEMBERS[@]}"; do
        id=${member##*/}
        hostpath=$(secret_target_for "$id")
        dir=$(dirname "$hostpath")
        [ -d "$dir" ] || continue
        if [ ! -O "$dir" ]; then
            die "the secret directory $dir is not owned by the invoking user; refusing to write it"
        fi
        mode=$(stat -c '%a' "$dir" 2>/dev/null || stat -f '%Lp' "$dir")
        if [ "${mode:1}" != "00" ]; then
            die "the secret directory $dir is not private (mode $mode); run: chmod 700 $dir"
        fi
    done
}

check_differing_secrets() {
    local member id hostpath differing=()
    for member in "${SECRET_MEMBERS[@]}"; do
        id=${member##*/}
        hostpath=$(secret_target_for "$id")
        if [ -f "$hostpath" ] && ! cmp -s "$hostpath" "$TREE/$member"; then
            differing+=("$hostpath")
        fi
    done
    if [ "${#differing[@]}" -gt 0 ] && [ "$FORCE" != 1 ]; then
        for id in "${differing[@]}"; do
            echo "[WARNING] the archived value differs from the existing secret file $id;" >&2
        done
        die "refusing to replace a differing secret file. Re-run with --force only when you intend to replace it."
    fi
}

# ---------------------------------------------------------------------------
# Snapshot and rollback: the current secret files and volume state are captured
# immediately before the commit, and a failure after that point restores them.

snapshot_current_state() {
    local member id hostpath
    SNAPSHOT="$STAGING/secrets-snapshot"
    mkdir -p "$SNAPSHOT/secrets"
    for member in "${SECRET_MEMBERS[@]}"; do
        id=${member##*/}
        hostpath=$(secret_target_for "$id")
        if [ -f "$hostpath" ]; then
            cp -p "$hostpath" "$SNAPSHOT/secrets/$id" ||
                die "could not snapshot the existing secret file $hostpath"
            printf '%s\n' "$id" >>"$SNAPSHOT/existing-secrets"
        fi
    done
    SNAPSHOT_SECRETS=1

    # A --secrets-only run has no data volume to capture.
    [ -n "${VOLUME_SOURCE:-}" ] || return 0

    # The volume state lives in a throwaway named volume: a bind-mounted host
    # directory cannot be written by the container under a user namespace.
    SNAPSHOT_VOLUME="privacyidea-restore-snapshot-$$"
    docker volume create "$SNAPSHOT_VOLUME" >/dev/null ||
        die "could not create the rollback snapshot volume"
    docker run --rm --user 0 \
        -v "$VOLUME_SOURCE:/data/privacyidea" \
        -v "$SNAPSHOT_VOLUME:/out" \
        --entrypoint /bin/sh "$APP_IMAGE" -c '
            set -eu
            : >/out/present
            if [ -e /data/privacyidea/keys ]; then cp -a /data/privacyidea/keys /out/keys; echo keys >>/out/present; fi
            if [ -e /data/privacyidea/.privacyidea_initialized ]; then cp -a /data/privacyidea/.privacyidea_initialized /out/.privacyidea_initialized; echo marker >>/out/present; fi
            if [ -e /data/privacyidea/privacyidea.db ]; then cp -a /data/privacyidea/privacyidea.db /out/privacyidea.db; echo db >>/out/present; fi
        ' || die "could not snapshot the current data volume before writing"
}

# shellcheck disable=SC2317 # called from the EXIT trap
rollback() {
    local member id hostpath keep
    [ "$SNAPSHOT_SECRETS" = 1 ] || return 0
    ROLLBACK_FAILED=0
    echo "[restore] installation failed; restoring the previous state" >&2

    # Only the components that actually reached a write are rolled back, and
    # the same member set is used for the snapshot and the recovery.
    if [ "$WROTE_SECRETS" = 1 ]; then
        for member in "${SECRET_MEMBERS[@]}"; do
            id=${member##*/}
            hostpath=$(secret_target_for "$id") || continue
            if grep -Fxq "$id" "$SNAPSHOT/existing-secrets" 2>/dev/null; then
                install -m 644 "$SNAPSHOT/secrets/$id" "$hostpath" >/dev/null 2>&1 || true
            else
                rm -f "$hostpath" >/dev/null 2>&1 || true
            fi
        done
        verify_recovered_secrets || ROLLBACK_FAILED=1
    fi

    if [ "$WROTE_VOLUME" = 1 ] && [ -n "$SNAPSHOT_VOLUME" ]; then
        docker run --rm --user 0 \
            -v "$VOLUME_SOURCE:/data/privacyidea" \
            -v "$SNAPSHOT_VOLUME:/src:ro" \
            --entrypoint /bin/sh "$APP_IMAGE" -c '
                if grep -qx keys /src/present 2>/dev/null; then
                    rm -rf /data/privacyidea/keys
                    cp -a /src/keys /data/privacyidea/keys
                else
                    rm -rf /data/privacyidea/keys
                fi
                if grep -qx marker /src/present 2>/dev/null; then
                    cp -a /src/.privacyidea_initialized /data/privacyidea/.privacyidea_initialized
                else
                    rm -f /data/privacyidea/.privacyidea_initialized
                fi
                if grep -qx db /src/present 2>/dev/null; then
                    cp -a /src/privacyidea.db /data/privacyidea/privacyidea.db
                else
                    rm -f /data/privacyidea/privacyidea.db
                fi
                chown -R nobody:nogroup /data/privacyidea 2>/dev/null || true
            ' >/dev/null 2>&1 || true
        verify_recovered_volume || ROLLBACK_FAILED=1
    fi

    if [ "$ROLLBACK_FAILED" = 1 ]; then
        # The originals are exported only when the export is verified; when it
        # is not, the private staging snapshot is retained and named instead of
        # claiming originals that may not be there.
        keep="$BACKUP_DIR/privacyidea-rollback-$(date -u +%Y%m%dT%H%M%SZ)"
        if export_secret_originals "$keep"; then
            echo "[ERROR] the previous state could not be fully restored: the saved secret originals are in $keep" >&2
        else
            KEEP_STAGING=1
            echo "[ERROR] the previous state could not be fully restored and the secret originals could not be exported; they remain in the retained staging directory $SNAPSHOT" >&2
        fi
        if [ -n "$SNAPSHOT_VOLUME" ]; then
            echo "[ERROR] the volume snapshot is retained as $SNAPSHOT_VOLUME; do not start the deployment" >&2
        fi
    else
        echo "[restore] the previous secret files and volume state were restored" >&2
    fi
}

# Copy the snapshotted host secret files to a durable directory and prove the
# copy byte for byte. Returns non-zero when the export cannot be produced, so
# the caller keeps the private staging copy.
export_secret_originals() {
    local keep="$1" source target
    mkdir -m 700 "$keep" 2>/dev/null || return 1
    if [ -f "$SNAPSHOT/existing-secrets" ]; then
        cp -p "$SNAPSHOT/existing-secrets" "$keep/existing-secrets" 2>/dev/null || return 1
        cmp -s "$SNAPSHOT/existing-secrets" "$keep/existing-secrets" || return 1
    fi
    for source in "$SNAPSHOT"/secrets/*; do
        [ -e "$source" ] || continue
        target="$keep/$(basename "$source")"
        cp -p "$source" "$target" 2>/dev/null || return 1
        cmp -s "$source" "$target" || return 1
    done
    chmod 600 "$keep"/* 2>/dev/null || true
    return 0
}

verify_recovered_secrets() {
    local member id hostpath
    [ "$SNAPSHOT_SECRETS" = 1 ] || return 0
    for member in "${SECRET_MEMBERS[@]}"; do
        id=${member##*/}
        hostpath=$(secret_target_for "$id") || return 1
        if grep -Fxq "$id" "$SNAPSHOT/existing-secrets" 2>/dev/null; then
            cmp -s "$SNAPSHOT/secrets/$id" "$hostpath" || return 1
        else
            [ ! -e "$hostpath" ] || return 1
        fi
    done
}

# Compare (or confirm the absence of) every object the snapshot recorded,
# including the database bytes and the marker's original absence.
verify_recovered_volume() {
    [ -n "$SNAPSHOT_VOLUME" ] || return 0
    docker run --rm --user 0 \
        -v "$VOLUME_SOURCE:/data/privacyidea" \
        -v "$SNAPSHOT_VOLUME:/src:ro" \
        --entrypoint /bin/sh "$APP_IMAGE" -c '
            set -eu
            check_file() {
                if [ -e "/src/$1" ]; then
                    cmp -s "/src/$1" "/data/privacyidea/$1"
                else
                    [ ! -e "/data/privacyidea/$1" ]
                fi
            }
            if [ -e /src/keys ]; then
                for key in encfile private.pem public.pem; do
                    cmp -s "/src/keys/$key" "/data/privacyidea/keys/$key"
                done
            else
                [ ! -e /data/privacyidea/keys ]
            fi
            check_file .privacyidea_initialized
            check_file privacyidea.db
        ' >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# Commit.

write_secret_files() {
    local member id hostpath dir mode
    WROTE_SECRETS=1
    for member in "${SECRET_MEMBERS[@]}"; do
        id=${member##*/}
        hostpath=$(secret_target_for "$id")
        dir=$(dirname "$hostpath")
        if [ ! -d "$dir" ]; then
            mkdir -p "$dir" || return 1
            chmod 700 "$dir"
        fi
        if [ ! -O "$dir" ]; then
            echo "[ERROR] the secret directory $dir is not owned by the invoking user; refusing to write it" >&2
            return 1
        fi
        mode=$(stat -c '%a' "$dir" 2>/dev/null || stat -f '%Lp' "$dir")
        if [ "${mode:1}" != "00" ]; then
            echo "[ERROR] the secret directory $dir is not private (mode $mode); run: chmod 700 $dir" >&2
            return 1
        fi
        install -m 644 "$TREE/$member" "$hostpath" || return 1
        info "installed secret file $hostpath"
    done
}

install_volume() {
    WROTE_VOLUME=1
    docker run --rm --user 0 \
        -v "$VOLUME_SOURCE:/data/privacyidea" \
        -v "$TREE:/src:ro" \
        --entrypoint /bin/sh "$APP_IMAGE" -c "
            set -eu
            test -d /data/privacyidea || { echo 'the data volume has no /data/privacyidea directory' >&2; exit 1; }
            mkdir -p /data/privacyidea/keys
            cp -a /src/keys/encfile /src/keys/private.pem /src/keys/public.pem /data/privacyidea/keys/
            chmod 0400 /data/privacyidea/keys/encfile /data/privacyidea/keys/private.pem /data/privacyidea/keys/public.pem
            cp -a /src/data/.privacyidea_initialized /data/privacyidea/.privacyidea_initialized
            if [ -f /src/privacyidea.db ]; then cp -a /src/privacyidea.db /data/privacyidea/privacyidea.db; fi
            chown -R nobody:nogroup /data/privacyidea/keys /data/privacyidea/.privacyidea_initialized
            if [ -f /data/privacyidea/privacyidea.db ]; then chown nobody:nogroup /data/privacyidea/privacyidea.db; fi
        " || return 1
    info "installed keys, bootstrap marker and database into $VOLUME_TYPE $VOLUME_SOURCE"
}

commit() {
    COMMIT_STARTED=1
    write_secret_files || return 1
    install_volume || return 1
    info "canary verified against a staged copy before the commit"
    COMMIT_DONE=1
    return 0
}

main() {
    local positional=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --force) FORCE=1 ;;
            --secrets-only) SECRETS_ONLY=1 ;;
            --identity)
                shift
                [ $# -gt 0 ] || die "--identity requires a file path"
                IDENTITY=$1
                ;;
            -h | --help)
                usage
                exit 0
                ;;
            -*)
                echo "Unknown option: $1" >&2
                usage >&2
                exit 2
                ;;
            *)
                [ "$positional" -eq 0 ] || die "only one archive path may be given"
                ARCHIVE=$1
                positional=1
                ;;
        esac
        shift
    done

    [ -n "$ARCHIVE" ] || {
        usage >&2
        exit 2
    }
    [ "$(id -u)" != "0" ] ||
        die "restore must run as the unprivileged operator, not as host root; the only privileged step is a --user 0 helper container"

    umask 077

    require_tools
    render_stack
    if [ "$SECRETS_ONLY" = 0 ]; then
        resolve_container
    else
        refuse_running_application
    fi

    if [ ! -d "$BACKUP_DIR" ]; then
        mkdir -m 700 "$BACKUP_DIR" || die "could not create $BACKUP_DIR"
    fi
    acquire_lock || refuse_locked

    STAGING=$(mktemp -d "${TMPDIR:-/tmp}/privacyidea-restore.XXXXXX") ||
        die "could not create a staging directory"
    chmod 700 "$STAGING"

    snapshot_archive
    validate_members "$ARCHIVE_TAR"
    verify_tree

    SECRET_MEMBERS=(secrets/pi_secret_key secrets/pi_pepper)
    case " $REQUIRED_MEMBERS " in
        *" secrets/pi_db_password "*) SECRET_MEMBERS+=(secrets/pi_db_password) ;;
    esac

    if [ "$SECRETS_ONLY" = 1 ]; then
        check_secret_directories
        check_differing_secrets
        # The same verified rollback as a full restore: snapshot the secret
        # members first, then restore only what reached a write.
        snapshot_current_state
        if ! write_secret_files; then
            COMMIT_STARTED=0
            rollback
            if [ "$ROLLBACK_FAILED" = 1 ]; then
                die "installing the archived secret files failed and the previous state could not be fully restored; see the errors above"
            fi
            die "installing the archived secret files failed; the previous state was restored"
        fi
        COMMIT_DONE=1
        if [ "$MANIFEST_VENDOR" = sqlite ]; then
            info "restored the archived secret files only; start the deployment with these values, then check /healthz/readyz"
        else
            info "restored the archived secret files only; this change does not restore a '$MANIFEST_VENDOR' database — start it with these values, and restore its data with the separate change"
        fi
        return 0
    fi

    info "application service: $APP_SERVICE (vendor $APP_VENDOR, image $APP_IMAGE)"
    info "data volume: $VOLUME_TYPE $VOLUME_SOURCE"

    stage_existing_keys
    check_secret_directories
    check_differing_secrets
    check_differing_keys

    # The application user must be able to write the volume before anything is
    # installed: a volume owned by another UID fails startup (AGENTS.md).
    docker run --rm -v "$VOLUME_SOURCE:/data/privacyidea" --entrypoint /bin/sh "$APP_IMAGE" \
        -c 'test -w /data/privacyidea' ||
        die "the data volume is not writable by the application user; a volume owned by another UID fails startup"

    validate_archived_pair
    snapshot_current_state

    if ! commit; then
        COMMIT_STARTED=0
        rollback
        if [ "$ROLLBACK_FAILED" = 1 ]; then
            die "the restore failed and the previous state could not be fully restored; see the errors above"
        fi
        die "the restore failed while writing the deployment; nothing was replaced"
    fi
    # The snapshot is no longer needed once the commit succeeded.
    if [ -n "$SNAPSHOT_VOLUME" ]; then
        docker volume rm -f "$SNAPSHOT_VOLUME" >/dev/null 2>&1 || true
        SNAPSHOT_VOLUME=
    fi

    info "restore complete from $ARCHIVE"
    info "start the deployment with the same secret values the archive was taken with, then check /healthz/readyz"
}

main "$@"
