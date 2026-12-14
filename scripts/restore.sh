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
DB_SERVICE=
DB_CLIENT_IMAGE=
DB_CREDS_VOLUME=
COMMIT_STARTED=0
COMMIT_DONE=0
SNAPSHOT=
SNAPSHOT_VOLUME=
SNAPSHOT_SECRETS=0
SNAPSHOT_EXTERNAL=
ROLLBACK_FAILED=0
THROWAWAY_VOLUME=

usage() {
    cat <<'EOF'
Usage: scripts/restore.sh FILE [--secrets-only] [--force] [--identity FILE] [--help]

Installs the archived database, keys, bootstrap marker and application secret
files into a stopped deployment. The archive is verified before anything is
written: an unknown format version, a missing member, a checksum mismatch, a
duplicated member, an absolute-path or parent-directory member or a symbolic or
hard link is refused, and the archived key must decrypt the archived database.

The application service must be stopped. A differing key file or secret file,
and an external database that already holds tables, are refused unless
--force is given. Restore is destructive: take a backup first, and take the
archive from trusted custody or authenticate it independently, because the
manifest proves integrity, not who produced it.

The script refuses to run as host root: extraction is the unprivileged
operator's step, and the only privileged step is a --user 0 helper container.

Options:
  --secrets-only    install only the verified archived secret files, without
                    requiring an application container (a rebuilt host seeds
                    the archived database credential this way before a fresh
                    external database initializes)
  --force           replace a differing key or secret file, and drop a
                    populated external database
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
    if [ -n "$SNAPSHOT_VOLUME" ]; then
        docker volume rm -f "$SNAPSHOT_VOLUME" >/dev/null 2>&1 || true
    fi
    if [ -n "$DB_CREDS_VOLUME" ]; then
        docker volume rm -f "$DB_CREDS_VOLUME" >/dev/null 2>&1 || true
    fi
    if [ -n "$STAGING" ] && [ -d "$STAGING" ]; then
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
DB_NAME=
DB_HOST=
DB_USER=
DB_PORT=
APP_CONTAINER=
VOLUME_TYPE=
VOLUME_SOURCE=
APP_IMAGE=

# Render the stack and name the application service, its vendor and (for an
# external database) the database service. No container is required, so
# --secrets-only can use this on a rebuilt host.
render_stack() {
    local candidates count depends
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

    DB_NAME=$(jq -r --arg app "$APP_SERVICE" '.services[$app].environment.PI_DB_NAME // ""' <<<"$STACK_JSON")
    DB_HOST=$(jq -r --arg app "$APP_SERVICE" '.services[$app].environment.PI_DB_HOST // ""' <<<"$STACK_JSON")
    DB_USER=$(jq -r --arg app "$APP_SERVICE" '.services[$app].environment.PI_DB_USER // ""' <<<"$STACK_JSON")
    DB_PORT=$(jq -r --arg app "$APP_SERVICE" '.services[$app].environment.PI_DB_PORT // ""' <<<"$STACK_JSON")

    if [ "$APP_VENDOR" != sqlite ]; then
        [ -n "$DB_NAME" ] || die "service '$APP_SERVICE' declares PI_DB_VENDOR=$APP_VENDOR but no PI_DB_NAME"
        [ -n "$DB_HOST" ] || die "service '$APP_SERVICE' declares PI_DB_VENDOR=$APP_VENDOR but no PI_DB_HOST"
        [ -n "$DB_USER" ] || die "service '$APP_SERVICE' declares PI_DB_VENDOR=$APP_VENDOR but no PI_DB_USER"
        if [ -z "$DB_PORT" ]; then
            case "$APP_VENDOR" in
                postgresql) DB_PORT=5432 ;;
                *) DB_PORT=3306 ;;
            esac
        fi

        depends=$(jq -r --arg app "$APP_SERVICE" '.services[$app].depends_on // {} | keys[]' <<<"$STACK_JSON")
        if printf '%s\n' "$depends" | grep -Fxq "$DB_HOST"; then
            DB_SERVICE=$DB_HOST
        else
            count=$(printf '%s\n' "$depends" | grep -c . || true)
            if [ "$count" -eq 1 ]; then
                DB_SERVICE=$depends
            elif [ "$count" -eq 0 ]; then
                die "service '$APP_SERVICE' uses an external database but depends_on no service, so the database service cannot be identified"
            else
                die "service '$APP_SERVICE' depends on several services ($(printf '%s' "$depends" | tr '\n' ' ')) and none is PI_DB_HOST '$DB_HOST', so the database service is ambiguous"
            fi
        fi
    fi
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

require_running_external_database() {
    local container
    [ "$APP_VENDOR" != sqlite ] || return 0
    container=$(docker compose -f "$COMPOSE_FILE" ps -aq "$DB_SERVICE" 2>/dev/null | sed -n '1p')
    [ -n "$container" ] ||
        die "the external database service '$DB_SERVICE' has no container and is not reachable. Start it with: docker compose -f $COMPOSE_FILE up -d $DB_SERVICE"
    if [ "$(docker inspect -f '{{.State.Running}}' "$container")" != "true" ]; then
        die "the external database service '$DB_SERVICE' is not running and is not reachable. Start it with: docker compose -f $COMPOSE_FILE up -d $DB_SERVICE"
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

db_client_image() {
    local container image
    container=$(docker compose -f "$COMPOSE_FILE" ps -aq "$DB_SERVICE" 2>/dev/null | sed -n '1p')
    [ -n "$container" ] || die "the external database service '$DB_SERVICE' has no container"
    image=$(docker inspect -f '{{.Config.Image}}' "$container")
    [ -n "$image" ] || die "could not read the image of the database service"
    printf '%s' "$image"
}

# The credential lives in a throwaway named volume, readable only by the
# loader's unprivileged user: libpq refuses a password file with group or world
# access, so a bind-mounted 0444 staging file cannot be used.
stage_db_credentials() {
    local password="$1" dest content
    [ -n "${DB_CLIENT_IMAGE:-}" ] || DB_CLIENT_IMAGE=$(db_client_image)
    if [ -z "${DB_CREDS_VOLUME:-}" ]; then
        DB_CREDS_VOLUME="privacyidea-restore-creds-$$"
        docker volume create "$DB_CREDS_VOLUME" >/dev/null ||
            die "could not create the database credential volume"
    fi
    case "$APP_VENDOR" in
        mariadb | mysql)
            dest=defaults
            content=$(printf '[client]\nuser=%s\nhost=%s\nport=%s\npassword=%s\n' \
                "$DB_USER" "$DB_HOST" "$DB_PORT" "$password")
            ;;
        postgresql)
            # libpq matches the whole entry, so the database field is a
            # wildcard: the same file serves psql, createdb and pg_dump.
            dest=pgpass
            content=$(printf '%s:%s:*:%s:%s' "$DB_HOST" "$DB_PORT" "$DB_USER" "$password")
            ;;
        *) die "no database client credentials for vendor '$APP_VENDOR'" ;;
    esac
    # Numeric ids: the database images need not have a nobody/nogroup entry,
    # and the loader runs as the same uid.
    printf '%s\n' "$content" | docker run --rm -i --user 0 -v "$DB_CREDS_VOLUME:/creds" \
        --entrypoint /bin/sh "$DB_CLIENT_IMAGE" -c \
        'umask 077; cat > "/creds/$1"; chown 65534:65534 "/creds/$1"; chmod 600 "/creds/$1"' _ "$dest" ||
        die "could not stage the database credential"
}

# Every client invocation runs in a throwaway loader container: it joins the
# stack network, runs as nobody with a read-only root and no capabilities, and
# mounts only the database credential, never the live container's files or the
# deployment's secrets. The MySQL/MariaDB client additionally runs in
# --binary-mode, which turns its client-local commands (`\!`, `source`,
# `system`) into errors; the restore refuses a dump holding such a line before
# any client sees it, so the archive's SQL runs as SQL only.
db_client() {
    local mode="$1" network
    shift
    [ -n "${DB_CLIENT_IMAGE:-}" ] || DB_CLIENT_IMAGE=$(db_client_image)
    [ -n "${DB_CREDS_VOLUME:-}" ] || die "the database credentials were not staged"
    network=$(docker inspect -f '{{range $n, $x := .NetworkSettings.Networks}}{{$n}}{{"\n"}}{{end}}' "$APP_CONTAINER" | sed -n '1p')
    local args=(--rm -i --user nobody --read-only --tmpfs /tmp --cap-drop ALL
        --security-opt no-new-privileges -v "$DB_CREDS_VOLUME:/etc/dbclient:ro")
    if [ -n "$network" ]; then
        args+=(--network "$network")
    fi
    case "$APP_VENDOR:$mode" in
        mariadb:sql | mysql:sql)
            docker run "${args[@]}" --entrypoint sh "$DB_CLIENT_IMAGE" -c \
                'exec mysql --defaults-extra-file=/etc/dbclient/defaults --binary-mode "$@"' _ "$@" ;;
        mariadb:dump | mysql:dump)
            docker run "${args[@]}" --entrypoint sh "$DB_CLIENT_IMAGE" -c \
                'exec mysqldump --defaults-extra-file=/etc/dbclient/defaults --single-transaction --routines --triggers --no-tablespaces "$@"' _ "$@" ;;
        postgresql:sql)
            docker run "${args[@]}" -e PGPASSFILE=/etc/dbclient/pgpass --entrypoint psql "$DB_CLIENT_IMAGE" \
                -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -v ON_ERROR_STOP=1 "$@" ;;
        postgresql:dump)
            docker run "${args[@]}" -e PGPASSFILE=/etc/dbclient/pgpass --entrypoint pg_dump "$DB_CLIENT_IMAGE" \
                -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" "$@" ;;
        postgresql:createdb)
            docker run "${args[@]}" -e PGPASSFILE=/etc/dbclient/pgpass --entrypoint sh "$DB_CLIENT_IMAGE" -c \
                'exec createdb -h "$1" -p "$2" -U "$3" "$4"' _ "$DB_HOST" "$DB_PORT" "$DB_USER" "$DB_NAME" ;;
        *) die "no database client path for vendor '$APP_VENDOR' mode '$mode'" ;;
    esac
}

# The archived dump is SQL, never a client command. pg_dump and mysqldump never
# emit a line that starts with a client-local command, so refusing one cannot
# reject an honest archive.
refuse_client_commands() {
    local dump="$1" line
    # `\restrict`/`\unrestrict` are pg_dump's own output and carry no command;
    # any other line that opens with a client-local command is refused.
    line=$(awk '
        /^[[:space:]]*(\\|source([[:space:]]|$)|system([[:space:]]|$))/ {
            if (tolower($0) ~ /^[[:space:]]*\\(un)?restrict([[:space:]]|$)/) next
            if (tolower($0) ~ /^[[:space:]]*\\\.([[:space:]]|$)/) next
            print NR": "$0
            exit
        }' "$dump")
    [ -z "$line" ] ||
        die "the archive's dump holds a client-local command at line ${line%%:*}; the archived SQL runs as SQL only"
}

# ---------------------------------------------------------------------------
# Archive verification. Everything here runs as the invoking user and writes
# only inside the private staging directory.

ALLOWED_MEMBERS="MANIFEST privacyidea.db database.sql keys/encfile keys/private.pem keys/public.pem data/.privacyidea_initialized secrets/pi_secret_key secrets/pi_pepper secrets/pi_db_password"

TREE=
MANIFEST_VENDOR=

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
    local format listed required member
    TREE="$STAGING/tree"
    mkdir "$TREE"
    tar -xzf "$ARCHIVE_TAR" -C "$TREE" --no-same-owner || die "could not extract the verified members"

    [ -f "$TREE/MANIFEST" ] || die "the archive holds no MANIFEST member"
    format=$(sed -n 's/^format=//p' "$TREE/MANIFEST")
    [ -n "$format" ] || die "the archive MANIFEST names no format version"
    [ "$format" = "1" ] || die "archive format version '$format' is not supported (this tool reads format 1)"
    MANIFEST_VENDOR=$(sed -n 's/^vendor=//p' "$TREE/MANIFEST")
    [ -n "$MANIFEST_VENDOR" ] || die "the archive MANIFEST names no database vendor"

    listed=$(grep -E '^[0-9a-f]{64}  ' "$TREE/MANIFEST" | sed 's/^[0-9a-f]\{64\}  //' | sort || true)
    [ -n "$listed" ] || die "the archive MANIFEST lists no members"

    if [ "$MANIFEST_VENDOR" != "$APP_VENDOR" ]; then
        die "the archive was built for database vendor '$MANIFEST_VENDOR' but this deployment uses '$APP_VENDOR'; refusing"
    fi

    if [ "$APP_VENDOR" = sqlite ]; then
        required="privacyidea.db keys/encfile keys/private.pem keys/public.pem data/.privacyidea_initialized secrets/pi_secret_key secrets/pi_pepper"
    else
        required="database.sql keys/encfile keys/private.pem keys/public.pem data/.privacyidea_initialized secrets/pi_secret_key secrets/pi_pepper secrets/pi_db_password"
    fi
    for member in $required; do
        printf '%s\n' "$listed" | grep -Fxq "$member" ||
            die "the archive is missing its required member '$member'"
        [ -f "$TREE/$member" ] || die "the archive is missing its required member '$member'"
    done

    (cd "$TREE" && grep -E '^[0-9a-f]{64}  ' MANIFEST | sha256sum --check --quiet -) ||
        die "archive verification failed: a member does not match its manifest checksum"
    info "archive verified: format 1, vendor $MANIFEST_VENDOR, $(printf '%s\n' "$listed" | grep -c .) members"

    # The staged tree holds exactly the listed members, plus the manifest.
    member=$(cd "$TREE" && find . -type f | sed 's|^\./||' | grep -v '^MANIFEST$' | sort | diff - <(printf '%s\n' "$listed") || true)
    [ -z "$member" ] || die "the archive holds members the manifest does not list (or the reverse): $member"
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
    if [ "$APP_VENDOR" != sqlite ]; then
        install -m 444 "$TREE/secrets/pi_db_password" "$srm/pi_db_password"
    fi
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
    args+=(-e "PI_DB_VENDOR=$APP_VENDOR")
    if [ "$APP_VENDOR" != sqlite ]; then
        args+=(-e PI_DB_NAME="$DB_NAME")
        args+=(-e PI_DB_HOST="$DB_HOST")
        args+=(-e PI_DB_USER="$DB_USER")
        args+=(-e PI_DB_PASSWORD_FILE=/run/secrets/pi_db_password)
        [ -z "$DB_PORT" ] || args+=(-e PI_DB_PORT="$DB_PORT")
    fi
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

# Existing key files are read out of the volume as the application user. A
# volume with no keys yet is empty; an existing key set that cannot be read is
# a refusal, never an assumed match.
stage_existing_keys() {
    local tarfile="$STAGING/existing.tar" present=0 probe=0
    mkdir -p "$STAGING/existing"
    # The probe runs as root because it only reads metadata, and it must see a
    # key set the application user can no longer traverse. Exit 0 is a
    # confirmed absence, exit 3 a confirmed presence, anything else is a
    # failed probe and never an empty volume.
    probe=0
    docker run --rm --user 0 -v "$VOLUME_SOURCE:/data/privacyidea" --entrypoint /bin/sh "$APP_IMAGE" -c '
        for key in encfile private.pem public.pem; do
            [ -e "/data/privacyidea/keys/$key" ] && exit 3
        done
        exit 0
    ' >/dev/null 2>&1 || probe=$?
    case "$probe" in
        0) present=0 ;;
        3) present=1 ;;
        *) die "could not determine whether the data volume holds key files (helper exit $probe); refusing to compare them" ;;
    esac
    if docker run --rm -v "$VOLUME_SOURCE:/data/privacyidea" --entrypoint tar "$APP_IMAGE" \
        -C /data/privacyidea -cf - keys >"$tarfile" 2>/dev/null; then
        tar -C "$STAGING/existing" -xf "$tarfile" ||
            die "could not read the installed key files; refusing to compare them"
        rm -f "$tarfile"
        return 0
    fi
    if [ "$present" = 1 ]; then
        die "the key files already installed in the data volume cannot be read as the application user; refusing to compare them"
    fi
    return 0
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

external_database_tables() {
    local password count
    # The archived password is what the archived database was built with, and
    # the host secret file may be exactly what this restore is here to bring
    # back, so the database connection never depends on the host file.
    password=$(cat "$TREE/secrets/pi_db_password")
    stage_db_credentials "$password"
    case "$APP_VENDOR" in
        mariadb | mysql)
            count=$(db_client sql -N -B \
                -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = '$DB_NAME'" "$DB_NAME") ||
                die "could not reach database '$DB_NAME' in service '$DB_SERVICE'"
            ;;
        postgresql)
            count=$(db_client sql -d postgres -tAc \
                "SELECT COUNT(*) FROM pg_database WHERE datname = '$DB_NAME'") ||
                die "could not reach database '$DB_NAME' in service '$DB_SERVICE'"
            if [ "${count//[[:space:]]/}" != "0" ]; then
                count=$(db_client sql -d "$DB_NAME" -tAc \
                    "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema NOT IN ('pg_catalog', 'information_schema')") ||
                    die "could not inspect database '$DB_NAME' in service '$DB_SERVICE'"
            fi
            ;;
    esac
    count=${count//[[:space:]]/}
    if [ "$count" != "0" ] && [ "$FORCE" != 1 ]; then
        die "database '$DB_NAME' already holds $count table(s); a plain restore would drop them. Re-run with --force only when you intend to replace it."
    fi
    info "database '$DB_NAME' holds no tables that a plain restore would drop"
}

# ---------------------------------------------------------------------------
# External-database snapshot: taken before the commit and reloaded by the
# rollback, so a failed import or canary check leaves the previous contents.
snapshot_external_database() {
    local password
    [ "$APP_VENDOR" = sqlite ] && return 0
    password=$(cat "$TREE/secrets/pi_db_password")
    stage_db_credentials "$password"
    SNAPSHOT_EXTERNAL="$SNAPSHOT/previous-database.sql"
    case "$APP_VENDOR" in
        mariadb | mysql) db_client dump "$DB_NAME" >"$SNAPSHOT_EXTERNAL" ;;
        postgresql) db_client dump -d "$DB_NAME" >"$SNAPSHOT_EXTERNAL" ;;
    esac || die "could not snapshot database '$DB_NAME' before writing; refusing to replace it"
    [ -s "$SNAPSHOT_EXTERNAL" ] || die "the snapshot of database '$DB_NAME' is empty; refusing to replace it"
    info "snapshotted database '$DB_NAME' before writing"
    chmod 600 "$SNAPSHOT_EXTERNAL"
}

# Reload the pre-restore snapshot: the same clear-then-load as a forced
# install, from the database's own previous dump.
reload_external_database() {
    local dump="$1" password
    password=$(cat "$TREE/secrets/pi_db_password")
    stage_db_credentials "$password" || return 1
    clear_external_database || return 1
    # The file is opened by this call only: an earlier `docker run -i` in the
    # same function can drain a shared stdin and leave the load empty.
    case "$APP_VENDOR" in
        mariadb | mysql) db_client sql "$DB_NAME" <"$dump" ;;
        postgresql) db_client sql -d "$DB_NAME" <"$dump" ;;
    esac
}

# Drop every object the archived dump could collide with, so the load
# reproduces the archived set and a rollback reload starts from nothing.
clear_external_database() {
    local tables table
    case "$APP_VENDOR" in
        mariadb | mysql)
            tables=$(db_client sql -N -B -e 'SHOW TABLES' "$DB_NAME") || return 1
            [ -n "$tables" ] || return 0
            {
                printf 'SET FOREIGN_KEY_CHECKS=0;\n'
                while IFS= read -r table; do
                    [ -n "$table" ] || continue
                    printf 'DROP TABLE IF EXISTS `%s`;\n' "${table//\`/}"
                done <<<"$tables"
            } | db_client sql "$DB_NAME" || return 1
            ;;
        postgresql)
            db_client sql -d "$DB_NAME" -c 'DROP SCHEMA public CASCADE; CREATE SCHEMA public;' >/dev/null || return 1
            ;;
    esac
    return 0
}

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# Snapshot and rollback. The snapshot is taken immediately before the commit
# and holds the current secret files and volume state; a failure after the
# commit starts restores it.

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
    echo "[restore] installation failed; restoring the previous state" >&2

    for member in secrets/pi_secret_key secrets/pi_pepper secrets/pi_db_password; do
        id=${member##*/}
        hostpath=$(secret_target_for "$id") || continue
        if grep -Fxq "$id" "$SNAPSHOT/existing-secrets" 2>/dev/null; then
            install -m 644 "$SNAPSHOT/secrets/$id" "$hostpath" >/dev/null 2>&1 || true
        else
            rm -f "$hostpath" >/dev/null 2>&1 || true
        fi
    done

    if [ -n "$SNAPSHOT_VOLUME" ]; then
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
    fi

    if [ -n "$SNAPSHOT_EXTERNAL" ] && [ -s "$SNAPSHOT_EXTERNAL" ]; then
        if reload_external_database "$SNAPSHOT_EXTERNAL" >/dev/null 2>&1; then
            echo "[restore] the external database was restored to its previous contents" >&2
        else
            keep="$BACKUP_DIR/privacyidea-rollback-$(date -u +%Y%m%dT%H%M%SZ).sql"
            if cp -p "$SNAPSHOT_EXTERNAL" "$keep" 2>/dev/null; then
                chmod 600 "$keep" 2>/dev/null || true
                echo "[ERROR] the external database could not be restored; its previous contents are saved in $keep" >&2
            else
                echo "[ERROR] the external database could not be restored" >&2
            fi
            ROLLBACK_FAILED=1
        fi
    fi
    echo "[restore] nothing else was replaced" >&2
}

# ---------------------------------------------------------------------------
# Commit.

write_secret_files() {
    local member id hostpath dir mode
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

# A forced load reproduces the archived table set: the target's existing tables
# are dropped first, so a table created after the backup does not survive.
install_external_database() {
    local password
    password=$(cat "$TREE/secrets/pi_db_password")
    stage_db_credentials "$password" || return 1
    case "$APP_VENDOR" in
        mariadb | mysql)
            clear_external_database || return 1
            db_client sql "$DB_NAME" <"$TREE/database.sql" || return 1
            ;;
        postgresql)
            db_client sql -d postgres -tAc \
                "SELECT 1 FROM pg_database WHERE datname = '$DB_NAME'" | grep -q 1 ||
                db_client createdb || return 1
            if [ "$FORCE" = 1 ]; then
                clear_external_database || return 1
            fi
            db_client sql -d "$DB_NAME" <"$TREE/database.sql" || return 1
            ;;
    esac
    info "recreated database '$DB_NAME' from the archive"
}

commit() {
    COMMIT_STARTED=1
    write_secret_files || return 1
    install_volume || return 1
    if [ "$APP_VENDOR" != sqlite ]; then
        install_external_database || return 1
        verify_canary_on "$VOLUME_SOURCE" >"$STAGING/canary.log" 2>&1 || {
            echo "[ERROR] the archived key does not decrypt the restored database" >&2
            cat "$STAGING/canary.log" >&2
            return 1
        }
        info "canary verified: the archived key decrypts the restored database"
    else
        info "canary verified against a staged copy before the commit"
    fi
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
        require_running_external_database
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
    if [ "$APP_VENDOR" != sqlite ]; then
        SECRET_MEMBERS+=(secrets/pi_db_password)
        refuse_client_commands "$TREE/database.sql"
    fi

    if [ "$SECRETS_ONLY" = 1 ]; then
        check_secret_directories
        check_differing_secrets
        write_secret_files || die "installing the archived secret files failed; nothing else was written"
        info "restored the archived secret files only; start the database so it initializes with the archived credential, then run the restore again"
        return 0
    fi

    info "application service: $APP_SERVICE (vendor $APP_VENDOR, image $APP_IMAGE)"
    info "data volume: $VOLUME_TYPE $VOLUME_SOURCE"

    stage_existing_keys
    check_secret_directories
    check_differing_secrets
    check_differing_keys
    if [ "$APP_VENDOR" != sqlite ]; then
        external_database_tables
    fi

    # The application user must be able to write the volume before anything is
    # installed: a volume owned by another UID fails startup (AGENTS.md).
    docker run --rm -v "$VOLUME_SOURCE:/data/privacyidea" --entrypoint /bin/sh "$APP_IMAGE" \
        -c 'test -w /data/privacyidea' ||
        die "the data volume is not writable by the application user; a volume owned by another UID fails startup"

    validate_archived_pair
    snapshot_current_state
    snapshot_external_database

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
