#!/bin/bash
# Restore a privacyIDEA deployment from a backup archive.
#
# The archive is verified on the host, as the invoking user, before anything is
# written: the manifest format and every member checksum must match, and the
# staged tree must hold exactly the members the manifest lists. Only then does
# a privileged helper container copy the verified members into the data volume
# and a helper install the archived secret files. Nothing is written when any
# check refuses; restores are destructive, so run a backup first.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
cd "$REPO_ROOT"

COMPOSE_FILE=${PI_COMPOSE_FILE:-docker-compose.yml}
BACKUP_DIR=backups
LOCK_DIR="$BACKUP_DIR/.lock"

ARCHIVE=
FORCE=0
IDENTITY=${AGE_IDENTITY:-}
STAGING=
OWN_LOCK=0
DB_SERVICE=
DEFAULTS_STAGED=0
DEFAULTS_PATH=/tmp/privacyidea-restore-defaults

usage() {
    cat <<'EOF'
Usage: scripts/restore.sh FILE [--force] [--identity FILE] [--help]

Installs the archived database, keys, bootstrap marker and application secret
files into a stopped deployment. The archive is verified before anything is
written: an unknown format version, a missing member, a checksum mismatch, an
absolute-path or parent-directory member or a symbolic/hard link is refused.

The application service must be stopped. A differing key file or secret file,
and an external database that already holds tables, are refused unless
--force is given. Restore is destructive: take a backup first.

Options:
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
    remove_defaults_file
    if [ -n "$STAGING" ] && [ -d "$STAGING" ]; then
        rm -rf "$STAGING"
    fi
    release_lock
}
trap cleanup EXIT
trap 'exit 130' INT TERM

release_lock() {
    if [ "$OWN_LOCK" = 1 ] && [ -d "$LOCK_DIR" ] &&
        [ "$(cat "$LOCK_DIR/pid" 2>/dev/null)" = "$$" ]; then
        rm -rf "$LOCK_DIR"
    fi
}

acquire_lock() {
    local stage
    if [ -e "$LOCK_DIR" ] || [ -L "$LOCK_DIR" ]; then
        return 1
    fi
    stage=$(mktemp -d "$BACKUP_DIR/.lock.XXXXXX") ||
        die "could not create a lock staging directory under $BACKUP_DIR"
    printf '%s\n' "$$" >"$stage/pid"
    if ! mv "$stage" "$LOCK_DIR" 2>/dev/null; then
        rm -rf "$stage"
        return 1
    fi
    OWN_LOCK=1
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

resolve_stack() {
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

    APP_CONTAINER=$(docker compose -f "$COMPOSE_FILE" ps -aq "$APP_SERVICE" 2>/dev/null | sed -n '1p')
    [ -n "$APP_CONTAINER" ] ||
        die "no application container exists for service '$APP_SERVICE'. Create one with: docker compose -f $COMPOSE_FILE up -d $APP_SERVICE && docker compose -f $COMPOSE_FILE stop $APP_SERVICE"

    if [ "$(docker inspect -f '{{.State.Running}}' "$APP_CONTAINER")" = "true" ]; then
        die "service '$APP_SERVICE' is running; stop it first: docker compose -f $COMPOSE_FILE stop $APP_SERVICE"
    fi

    MOUNTS_JSON=$(docker inspect -f '{{json .Mounts}}' "$APP_CONTAINER")
    VOLUME_TYPE=$(jq -r '([.[] | select(.Destination == "/data/privacyidea")][0] // {}) | .Type // ""' <<<"$MOUNTS_JSON")
    VOLUME_SOURCE=$(jq -r '([.[] | select(.Destination == "/data/privacyidea")][0] // {}) | if .Type == "volume" then .Name else .Source end' <<<"$MOUNTS_JSON")
    [ -n "$VOLUME_SOURCE" ] ||
        die "the application container of '$APP_SERVICE' has no mount at /data/privacyidea, so the data volume cannot be determined"

    APP_IMAGE=$(docker inspect -f '{{.Image}}' "$APP_CONTAINER")
    [ -n "$APP_IMAGE" ] || die "could not read the image of the application container"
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

# Target host file for an archived secret member. The stack must map its
# *_FILE variable to that same secret id, so the restored value reaches the
# file the deployment reads.
secret_target_for() {
    local id="$1" variable rendered path
    case "$id" in
        pi_secret_key) variable=PI_SECRET_KEY_FILE ;;
        pi_pepper) variable=PI_PEPPER_FILE ;;
        pi_db_password) variable=PI_DB_PASSWORD_FILE ;;
        *) die "no stack secret maps to the archived member 'secrets/$id'" ;;
    esac
    rendered=$(secret_id_for_variable "$variable")
    [ "$rendered" = "$id" ] ||
        die "the stack maps $variable to secret '$rendered', but the archive holds secret '$id'"
    path=$(secret_host_file_for_id "$id")
    [ -n "$path" ] || die "the rendered stack does not map a host file for secret '$id'"
    printf '%s' "$path"
}

stage_db_defaults() {
    local password="$1"
    case "$APP_VENDOR" in
        mariadb | mysql)
            printf '[client]\nuser=%s\nhost=%s\nport=%s\npassword=%s\n' \
                "$DB_USER" "$DB_HOST" "$DB_PORT" "$password" |
                docker compose -f "$COMPOSE_FILE" exec -T "$DB_SERVICE" sh -c "umask 077; cat > $DEFAULTS_PATH" ||
                die "could not stage the database client defaults file inside '$DB_SERVICE'"
            ;;
        postgresql)
            # libpq matches the whole entry, so the database field is a
            # wildcard: the same file serves pg_dump, psql and createdb.
            printf '%s:%s:*:%s:%s\n' "$DB_HOST" "$DB_PORT" "$DB_USER" "$password" |
                docker compose -f "$COMPOSE_FILE" exec -T "$DB_SERVICE" sh -c "umask 077; cat > $DEFAULTS_PATH" ||
                die "could not stage the database client defaults file inside '$DB_SERVICE'"
            ;;
        *) die "no database client path for vendor '$APP_VENDOR'" ;;
    esac
    DEFAULTS_STAGED=1
}

remove_defaults_file() {
    if [ "$DEFAULTS_STAGED" = 1 ] && [ -n "$DB_SERVICE" ]; then
        docker compose -f "$COMPOSE_FILE" exec -T "$DB_SERVICE" rm -f "$DEFAULTS_PATH" >/dev/null 2>&1 || true
        DEFAULTS_STAGED=0
    fi
}

# ---------------------------------------------------------------------------
# Archive verification. Everything here runs as the invoking user and writes
# only inside the private staging directory.

ALLOWED_MEMBERS="MANIFEST privacyidea.db database.sql keys/encfile keys/private.pem keys/public.pem data/.privacyidea_initialized secrets/pi_secret_key secrets/pi_pepper secrets/pi_db_password"

TREE=
MANIFEST_VENDOR=

validate_members() {
    local tarfile="$1" names="$STAGING/members" listing="$STAGING/listing" name line seg
    local -a segments
    tar -tzf "$tarfile" >"$names" || die "could not list the archive members"
    [ -s "$names" ] || die "the archive is empty"

    tar -tvzf "$tarfile" >"$listing" || die "could not inspect the archive member types"
    while IFS= read -r line; do
        case "$line" in
            l*) die "archive holds a symbolic-link member; refusing" ;;
            h*) die "archive holds a hard-link member; refusing" ;;
        esac
    done <"$listing"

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

# Existing key files are read out of the volume as the application user, then
# compared with the archive. A key file the helper cannot read is a refusal,
# not an assumption that it matches.
stage_existing_keys() {
    local tarfile="$STAGING/existing.tar"
    mkdir -p "$STAGING/existing"
    if ! docker run --rm -v "$VOLUME_SOURCE:/data/privacyidea" --entrypoint tar "$APP_IMAGE" \
        -C /data/privacyidea -cf - keys >"$tarfile" 2>/dev/null; then
        # Distinguish "this volume has no keys yet" from "the installed keys
        # cannot be read": the second must refuse, not overwrite blindly.
        if docker run --rm -v "$VOLUME_SOURCE:/data/privacyidea" --entrypoint /bin/sh "$APP_IMAGE" \
            -c 'test -e /data/privacyidea/keys/encfile' 2>/dev/null; then
            die "the key files already installed in the data volume cannot be read as the application user; refusing to compare them"
        fi
        return 0
    fi
    tar -C "$STAGING/existing" -xf "$tarfile" 2>/dev/null || true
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
    stage_db_defaults "$password"
    case "$APP_VENDOR" in
        mariadb | mysql)
            count=$(docker compose -f "$COMPOSE_FILE" exec -T "$DB_SERVICE" mysql \
                --defaults-extra-file="$DEFAULTS_PATH" -N -B \
                -e "SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = '$DB_NAME'") ||
                die "could not reach database '$DB_NAME' in service '$DB_SERVICE'"
            ;;
        postgresql)
            count=$(docker compose -f "$COMPOSE_FILE" exec -T -e PGPASSFILE="$DEFAULTS_PATH" "$DB_SERVICE" \
                psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -tAc \
                "SELECT COUNT(*) FROM pg_database WHERE datname = '$DB_NAME'") ||
                die "could not reach database '$DB_NAME' in service '$DB_SERVICE'"
            if [ "${count//[[:space:]]/}" != "0" ]; then
                count=$(docker compose -f "$COMPOSE_FILE" exec -T -e PGPASSFILE="$DEFAULTS_PATH" "$DB_SERVICE" \
                    psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -tAc \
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
    remove_defaults_file
}

# ---------------------------------------------------------------------------
# Installation.

write_secret_files() {
    local member id hostpath dir mode
    for member in "${SECRET_MEMBERS[@]}"; do
        id=${member##*/}
        hostpath=$(secret_target_for "$id")
        dir=$(dirname "$hostpath")
        if [ ! -d "$dir" ]; then
            mkdir -p "$dir" || die "could not create the secret directory $dir"
            chmod 700 "$dir"
        fi
        if [ ! -O "$dir" ]; then
            die "the secret directory $dir is not owned by the invoking user; refusing to write it"
        fi
        mode=$(stat -c '%a' "$dir" 2>/dev/null || stat -f '%Lp' "$dir")
        if [ "${mode:1}" != "00" ]; then
            die "the secret directory $dir is not private (mode $mode); run: chmod 700 $dir"
        fi
        install -m 644 "$TREE/$member" "$hostpath" || die "could not install the secret file $hostpath"
        info "installed secret file $hostpath"
    done
}

install_volume() {
    local db_member=""
    if [ "$APP_VENDOR" = sqlite ]; then
        db_member="privacyidea.db"
    fi
    docker run --rm --user 0 \
        -v "$VOLUME_SOURCE:/data/privacyidea" \
        -v "$TREE:/src:ro" \
        --entrypoint /bin/sh "$APP_IMAGE" -c "
            set -eu
            test -d /data/privacyidea || { echo 'the data volume has no /data/privacyidea directory' >&2; exit 1; }
            mkdir -p /data/privacyidea/keys
            cp -a /src/keys/encfile /src/keys/private.pem /src/keys/public.pem /data/privacyidea/keys/
            cp -a /src/data/.privacyidea_initialized /data/privacyidea/.privacyidea_initialized
            if [ -f /src/privacyidea.db ]; then cp -a /src/privacyidea.db /data/privacyidea/privacyidea.db; fi
            chown -R nobody:nogroup /data/privacyidea/keys /data/privacyidea/.privacyidea_initialized
            if [ -f /data/privacyidea/privacyidea.db ]; then chown nobody:nogroup /data/privacyidea/privacyidea.db; fi
        " || die "installing the archived state into the data volume failed"
    info "installed keys, bootstrap marker${db_member:+ and database} into $VOLUME_TYPE $VOLUME_SOURCE"
}

install_external_database() {
    local password
    password=$(cat "$TREE/secrets/pi_db_password")
    stage_db_defaults "$password"
    case "$APP_VENDOR" in
        mariadb | mysql)
            docker compose -f "$COMPOSE_FILE" exec -T "$DB_SERVICE" mysql \
                --defaults-extra-file="$DEFAULTS_PATH" "$DB_NAME" <"$TREE/database.sql" ||
                die "loading the dump into database '$DB_NAME' failed"
            ;;
        postgresql)
            docker compose -f "$COMPOSE_FILE" exec -T -e PGPASSFILE="$DEFAULTS_PATH" "$DB_SERVICE" \
                psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -tAc \
                "SELECT 1 FROM pg_database WHERE datname = '$DB_NAME'" | grep -q 1 ||
                docker compose -f "$COMPOSE_FILE" exec -T -e PGPASSFILE="$DEFAULTS_PATH" "$DB_SERVICE" \
                    createdb -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" "$DB_NAME" ||
                die "could not create database '$DB_NAME'"
            if [ "$FORCE" = 1 ]; then
                docker compose -f "$COMPOSE_FILE" exec -T -e PGPASSFILE="$DEFAULTS_PATH" "$DB_SERVICE" \
                    psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -c \
                    'DROP SCHEMA public CASCADE; CREATE SCHEMA public;' >/dev/null ||
                    die "could not clear database '$DB_NAME'"
            fi
            docker compose -f "$COMPOSE_FILE" exec -T -e PGPASSFILE="$DEFAULTS_PATH" "$DB_SERVICE" \
                psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 <"$TREE/database.sql" ||
                die "loading the dump into database '$DB_NAME' failed"
            ;;
    esac
    remove_defaults_file
    info "recreated database '$DB_NAME' from the archive"
}

# The canary verify runs the image's own detector against the restored state.
# Its secrets arrive as files through *_FILE: `docker run -e` values are
# visible to any local Docker user through `docker inspect`.
verify_canary() {
    local srm="$STAGING/secrets-mount" args=(--rm)
    mkdir -m 755 "$srm"
    install -m 444 "$TREE/secrets/pi_secret_key" "$srm/pi_secret_key"
    install -m 444 "$TREE/secrets/pi_pepper" "$srm/pi_pepper"
    # The helper must reach an external database by the stack's own service
    # name, so it joins the application container's compose network.
    NETWORK=$(docker inspect -f '{{range $name, $network := .NetworkSettings.Networks}}{{$name}}{{"\n"}}{{end}}' "$APP_CONTAINER" | sed -n '1p')
    [ -z "$NETWORK" ] || args+=(--network "$NETWORK")
    args+=(-v "$VOLUME_SOURCE:/data/privacyidea")
    args+=(-v "$srm:/run/secrets:ro")
    args+=(-e PI_SECRET_KEY_FILE=/run/secrets/pi_secret_key)
    args+=(-e PI_PEPPER_FILE=/run/secrets/pi_pepper)
    args+=(-e PI_SKIP_BOOTSTRAP=true)
    args+=(-e PI_AUTO_UPDATE=false)
    args+=(-e "PI_DB_VENDOR=$APP_VENDOR")
    if [ "$APP_VENDOR" != sqlite ]; then
        install -m 444 "$TREE/secrets/pi_db_password" "$srm/pi_db_password"
        args+=(-e PI_DB_NAME="$DB_NAME")
        args+=(-e PI_DB_HOST="$DB_HOST")
        args+=(-e PI_DB_USER="$DB_USER")
        args+=(-e PI_DB_PASSWORD_FILE=/run/secrets/pi_db_password)
        [ -z "$DB_PORT" ] || args+=(-e PI_DB_PORT="$DB_PORT")
    fi
    docker run "${args[@]}" --entrypoint /bin/bash "$APP_IMAGE" -c \
        '. configure_privacyidea.sh >/dev/null 2>&1 && exec /usr/local/bin/enckey-canary.py verify' ||
        die "the key-versus-database canary check failed against the restored state; the archived key does not decrypt the archived database"
    info "canary verified: the archived key decrypts the restored database"
}

main() {
    local positional=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --force) FORCE=1 ;;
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
    [ -f "$ARCHIVE" ] || die "archive '$ARCHIVE' does not exist"
    [ -r "$ARCHIVE" ] || die "archive '$ARCHIVE' is not readable"

    ARCHIVE_TAR=$ARCHIVE
    if [ "${ARCHIVE%.age}" != "$ARCHIVE" ]; then
        command -v age >/dev/null 2>&1 || die "restoring an encrypted archive requires age on PATH; install it and retry"
        [ -n "$IDENTITY" ] || die "restoring an encrypted archive requires an age identity: pass --identity <file> or set AGE_IDENTITY"
        [ -r "$IDENTITY" ] || die "the age identity '$IDENTITY' is not readable"
    fi

    require_tools
    resolve_stack
    require_running_external_database

    if [ ! -d "$BACKUP_DIR" ]; then
        mkdir -m 700 "$BACKUP_DIR" || die "could not create $BACKUP_DIR"
    fi
    acquire_lock || refuse_locked

    STAGING=$(mktemp -d "${TMPDIR:-/tmp}/privacyidea-restore.XXXXXX") ||
        die "could not create a staging directory"
    chmod 700 "$STAGING"

    if [ "${ARCHIVE%.age}" != "$ARCHIVE" ]; then
        ARCHIVE_TAR="$STAGING/archive.tar.gz"
        age -d -i "$IDENTITY" "$ARCHIVE" >"$ARCHIVE_TAR" ||
            die "decrypting '$ARCHIVE' failed; nothing was written"
        chmod 600 "$ARCHIVE_TAR"
    fi

    info "application service: $APP_SERVICE (vendor $APP_VENDOR, image $APP_IMAGE)"
    info "data volume: $VOLUME_TYPE $VOLUME_SOURCE"

    validate_members "$ARCHIVE_TAR"
    verify_tree

    SECRET_MEMBERS=(secrets/pi_secret_key secrets/pi_pepper)
    if [ "$APP_VENDOR" != sqlite ]; then
        SECRET_MEMBERS+=(secrets/pi_db_password)
    fi

    stage_existing_keys
    check_differing_keys
    check_differing_secrets
    if [ "$APP_VENDOR" != sqlite ]; then
        external_database_tables
    fi

    # The application user must be able to write the volume before anything is
    # installed: a volume owned by another UID fails startup (AGENTS.md).
    docker run --rm -v "$VOLUME_SOURCE:/data/privacyidea" --entrypoint /bin/sh "$APP_IMAGE" \
        -c 'test -w /data/privacyidea' ||
        die "the data volume is not writable by the application user; a volume owned by another UID fails startup"

    write_secret_files
    install_volume
    if [ "$APP_VENDOR" != sqlite ]; then
        install_external_database
    fi
    verify_canary

    info "restore complete from $ARCHIVE"
    info "start the deployment with the same secret values the archive was taken with, then check /healthz/readyz"
}

main "$@"
