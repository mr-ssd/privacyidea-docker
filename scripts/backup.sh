#!/bin/bash
# Capture a privacyIDEA deployment into one verifiable archive.
#
# The archive holds the database (the SQLite file, or a logical dump for an
# external database), the encryption key, the audit keypair, the bootstrap
# marker and the application secret files a restore needs. The encryption key
# lives in the same archive as the database on purpose: a database without its
# key is unrecoverable.
#
# The archive is as sensitive as the deployment. The per-member SHA-256 in the
# manifest proves integrity, not who produced the archive, so encrypt any
# archive that leaves this host.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
cd "$REPO_ROOT"

COMPOSE_FILE=${PI_COMPOSE_FILE:-docker-compose.yml}
BACKUP_DIR=backups
LOCK_DIR="$BACKUP_DIR/.lock"
backups_mode=

ENCRYPT=0
PAIR_DIRECTORY=
PAIR_STAGING=
PUBLISHED_ARCHIVE=
STAGING=
STAGE_DIR=
TMP_OUTPUT=
OWN_LOCK=0
APP_SERVICE_OPTION=
DB_SERVICE_OPTION=
DB_SERVICE=
DB_CONTAINER=

usage() {
    cat <<'EOF'
Usage: scripts/backup.sh [--app-service SERVICE] [--db-service SERVICE]
                         [--encrypt] [--help]

Writes backups/privacyidea-backup-<UTC timestamp>.tar.gz holding:
  privacyidea.db (SQLite) or database.sql (external database)
  keys/encfile, keys/private.pem, keys/public.pem
  data/.privacyidea_initialized
  secrets/pi_secret_key, secrets/pi_pepper, and secrets/pi_db_password
    for an external database
  MANIFEST (format version, database vendor, creation time, privacyIDEA
    version, one SHA-256 per member)

Every container that can write the deployment must be stopped and stay stopped
until the run ends: every web service, every scheduler (PI_CRON_MODE=true) and any
project container sharing the data mount. An external database keeps running
for the dump. The archive is only as safe as the host it is written on, so use
--encrypt for any archive that leaves the host. Per-member SHA-256 proves
integrity, not authenticity.

Options:
  --app-service SERVICE  web service to back up, when the stack defines several
  --db-service SERVICE   service that runs the dump client of an external
               database, when no service is named like PI_DB_HOST; it must be
               granted the application's database password secret
  --encrypt    encrypt the archive with age; requires age on PATH and
               AGE_RECIPIENT
  --help       show this help

Environment:
  PI_COMPOSE_FILE    compose file of the deployment (default docker-compose.yml)
  AGE_RECIPIENT      age recipient for --encrypt
  COMPOSE_PROJECT_NAME  compose project, when the stack is not the default one

Requirements on the host: docker with the compose plugin, jq, tar, sha256sum.
EOF
}

# The scripts print paths, names and outcomes; never a secret value.
die() {
    echo "[ERROR] $*" >&2
    exit 1
}

info() {
    echo "[backup] $*"
}

cleanup() {
    if [ -n "$STAGING" ] && [ -d "$STAGING" ]; then
        rm -rf "$STAGING"
    fi
    if [ -n "$TMP_OUTPUT" ] && [ -e "$TMP_OUTPUT" ]; then
        rm -f "$TMP_OUTPUT"
    fi
    if [ -n "$PAIR_STAGING" ] && [ -d "$PAIR_STAGING" ]; then
        rm -rf -- "$PAIR_STAGING"
    fi
    remove_defaults_file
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

# Atomic acquisition: mkdir fails when the directory exists, so an existing
# lock can never be entered (the staging-and-rename race could nest two runs)
# and two contenders can never both own it. A run refuses whenever the lock
# exists, live or dead; there is no staleness test, so the operator removes a
# dead lock by hand.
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

# shellcheck source=scripts/recovery-lib.sh
. "$SCRIPT_DIR/recovery-lib.sh"

DB_NAME=
DB_HOST=
DB_USER=
DB_PORT=

resolve_database() {
    if [ "$APP_VENDOR" = sqlite ]; then
        [ -z "$DB_SERVICE_OPTION" ] ||
            die "--db-service does not apply: service '$APP_SERVICE' uses SQLite, which is read from the data mount at $DATA_DIR"
        return 0
    fi
    DB_NAME=$(stack '.services[$app].environment.PI_DB_NAME // ""')
    DB_HOST=$(stack '.services[$app].environment.PI_DB_HOST // ""')
    DB_USER=$(stack '.services[$app].environment.PI_DB_USER // ""')
    DB_PORT=$(stack '.services[$app].environment.PI_DB_PORT // ""')
    [ -n "$DB_NAME" ] || die "service '$APP_SERVICE' declares PI_DB_VENDOR=$APP_VENDOR but no PI_DB_NAME"
    [ -n "$DB_HOST" ] || die "service '$APP_SERVICE' declares PI_DB_VENDOR=$APP_VENDOR but no PI_DB_HOST"
    [ -n "$DB_USER" ] || die "service '$APP_SERVICE' declares PI_DB_VENDOR=$APP_VENDOR but no PI_DB_USER"
    if [ -z "$DB_PORT" ]; then
        case "$APP_VENDOR" in
            postgresql) DB_PORT=5432 ;;
            *) DB_PORT=3306 ;;
        esac
    fi

    DB_SERVICE=${DB_SERVICE_OPTION:-$DB_HOST}
    if [ "$(stack --arg db "$DB_SERVICE" '.services | has($db)')" != true ]; then
        [ -z "$DB_SERVICE_OPTION" ] ||
            die "--db-service '$DB_SERVICE' is not a service of the rendered $COMPOSE_FILE"
        die "no service of $COMPOSE_FILE is named like PI_DB_HOST '$DB_HOST', so the database service cannot be identified; select the one that runs the dump client with --db-service"
    fi
    resolve_dump_container
    require_credential_grant
    require_dump_client
}

# The dump client runs in exactly one running container of the service.
resolve_dump_container() {
    local rows running count
    rows=$(containers --arg db "$DB_SERVICE" '.[] | select(.service == $db) | .name')
    [ -n "$rows" ] ||
        die "the external database service '$DB_SERVICE' has no container. Start it with: docker compose -f $COMPOSE_FILE up -d $DB_SERVICE"
    running=$(containers --arg db "$DB_SERVICE" '.[] | select(.service == $db and .status == "running") | .name')
    count=$(printf '%s\n' "$running" | grep -c . || true)
    [ "$count" -gt 0 ] ||
        die "the external database service '$DB_SERVICE' is not running. Start it with: docker compose -f $COMPOSE_FILE up -d $DB_SERVICE"
    [ "$count" -eq 1 ] ||
        die "the external database service '$DB_SERVICE' has several running containers ($(join_lines "$running")), so the dump container is ambiguous; scale it to one"
    DB_CONTAINER=$(containers --arg db "$DB_SERVICE" '.[] | select(.service == $db and .status == "running") | .id')
}

# The dump hands the application's database password to this container, so it
# must already hold that exact secret: granted by the stack, and mounted from
# the same host file in the running container.
require_credential_grant() {
    local path id file target mounted
    path=$(stack '.services[$app].environment.PI_DB_PASSWORD_FILE // ""')
    [ -n "$path" ] || die "service '$APP_SERVICE' declares no PI_DB_PASSWORD_FILE, so the secret file cannot be resolved"
    id=$(granted_secret_at "$APP_SERVICE" "$path")
    [ -n "$id" ] ||
        die "service '$APP_SERVICE' has no secret grant at its PI_DB_PASSWORD_FILE path, so the database credential cannot be matched to the database service"
    file=$(require_secret_file "$id")
    while IFS= read -r target; do
        [ -n "$target" ] || continue
        mounted=$(containers --arg id "$DB_CONTAINER" --arg target "$target" '
            .[] | select(.id == $id) | .mounts[] | select(.destination == $target and .type == "bind") | .source')
        if [ -n "$mounted" ] && same_path "$mounted" "$file"; then
            return 0
        fi
    done <<<"$(stack --arg db "$DB_SERVICE" --arg id "$id" '
        .services[$db].secrets // [] | .[] | select(.source == $id) | (.target // .source)
        | if startswith("/") then . else "/run/secrets/" + . end')"
    die "the database service '$DB_SERVICE' is not authorized for the database credential: secret '$id' is not granted to it and mounted in its running container. Grant that secret to the service and recreate it, or select the authorized service with --db-service"
}

require_dump_client() {
    local client=mysqldump
    [ "$APP_VENDOR" != postgresql ] || client=pg_dump
    docker exec "$DB_CONTAINER" sh -c "command -v $client" >/dev/null 2>&1 ||
        die "the database service '$DB_SERVICE' has no usable $client; select a service that runs the dump client with --db-service"
}

require_secret_file() {
    local id="$1" path
    path=$(secret_host_file_for_id "$id")
    [ -n "$path" ] || die "secret '$id' is not a file-backed secret in $COMPOSE_FILE"
    [ -f "$path" ] || die "the secret file for '$id' ($path) is missing"
    [ -r "$path" ] || die "the secret file for '$id' ($path) cannot be read"
    [ -s "$path" ] || die "the secret file for '$id' ($path) is empty"
    printf '%s' "$path"
}

privacyidea_version() {
    local version
    version=$(docker run --rm --entrypoint /opt/privacyidea/bin/python "$APP_IMAGE" \
        -c 'import importlib.metadata as m; print(m.version("privacyIDEA"))' 2>/dev/null) ||
        die "could not read the privacyIDEA version from the application image"
    printf '%s' "$version"
}

# The password reaches the database client through a file in a directory this
# run creates inside the client container (0700, outside the data volume),
# never through argv, and the directory is removed on every exit path. mktemp
# creates it atomically, so an existing path is never reused or removed.
DEFAULTS_DIR=

stage_db_defaults() {
    local password="$1" directory
    directory=$(docker exec "$DB_CONTAINER" sh -c 'umask 077; mktemp -d /tmp/privacyidea-backup.XXXXXXXX') ||
        die "could not create a private directory for the database client file inside '$DB_SERVICE'"
    [[ "$directory" =~ ^/tmp/privacyidea-backup\.[A-Za-z0-9]+$ ]] ||
        die "could not create a private directory for the database client file inside '$DB_SERVICE'"
    DEFAULTS_DIR=$directory
    case "$APP_VENDOR" in
        mariadb | mysql)
            printf '[client]\nuser=%s\nhost=%s\nport=%s\npassword=%s\n' \
                "$DB_USER" "$DB_HOST" "$DB_PORT" "$password"
            ;;
        postgresql)
            # libpq matches the whole entry, so the database field is a
            # wildcard: the same file serves pg_dump, psql and createdb.
            printf '%s:%s:*:%s:%s\n' "$DB_HOST" "$DB_PORT" "$DB_USER" "$password"
            ;;
        *) die "no database client path for vendor '$APP_VENDOR'" ;;
    esac | docker exec -i "$DB_CONTAINER" sh -c "umask 077; cat > $DEFAULTS_DIR/client" ||
        die "could not stage the database client file inside '$DB_SERVICE'"
}

remove_defaults_file() {
    if [ -n "$DEFAULTS_DIR" ]; then
        docker exec "$DB_CONTAINER" rm -rf "$DEFAULTS_DIR" >/dev/null 2>&1 ||
            echo "[WARNING] could not remove $DEFAULTS_DIR, which holds the database password, from the container of '$DB_SERVICE'; remove it by hand" >&2
        DEFAULTS_DIR=
    fi
}

stage_database() {
    local password
    case "$APP_VENDOR" in
        sqlite)
            docker run --rm -v "$VOLUME_SOURCE:/data/privacyidea" --entrypoint tar "$APP_IMAGE" \
                -C /data/privacyidea -cf - privacyidea.db >"$STAGE_DIR/database.tar" 2>"$STAGING/capture.err" ||
                {
                    cat "$STAGING/capture.err" >&2
                    die "could not read privacyidea.db from the data volume ($VOLUME_TYPE $VOLUME_SOURCE)"
                }
            mkdir -p "$STAGING/capture"
            tar -C "$STAGING/capture" -xf "$STAGE_DIR/database.tar" ||
                die "could not unpack the captured database"
            mv "$STAGING/capture/privacyidea.db" "$STAGE_DIR/privacyidea.db"
            rm -f "$STAGE_DIR/database.tar"
            ;;
        mariadb | mysql | postgresql)
            password=$(cat "$(secret_path_for_variable PI_DB_PASSWORD_FILE)")
            stage_db_defaults "$password"
            case "$APP_VENDOR" in
                mariadb | mysql)
                    # Contents, not `--databases`: the database itself is the
                    # stack's (its name comes from the rendered configuration),
                    # and the application user has no server-wide CREATE
                    # privilege to recreate it.
                    docker exec "$DB_CONTAINER" mysqldump \
                        --defaults-extra-file="$DEFAULTS_DIR/client" --single-transaction --routines --triggers \
                        --no-tablespaces "$DB_NAME" >"$STAGE_DIR/database.sql" ||
                        die "mysqldump of database '$DB_NAME' failed in service '$DB_SERVICE'"
                    ;;
                postgresql)
                    docker exec -e PGPASSFILE="$DEFAULTS_DIR/client" "$DB_CONTAINER" \
                        pg_dump -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$DB_NAME" >"$STAGE_DIR/database.sql" ||
                        die "pg_dump of database '$DB_NAME' failed in service '$DB_SERVICE'"
                    ;;
            esac
            [ -s "$STAGE_DIR/database.sql" ] ||
                die "the logical dump of database '$DB_NAME' is empty; refusing to write an archive without a database"
            remove_defaults_file
            ;;
    esac
}

stage_keys_and_marker() {
    docker run --rm -v "$VOLUME_SOURCE:/data/privacyidea" --entrypoint tar "$APP_IMAGE" \
        -C /data/privacyidea -cf - keys .privacyidea_initialized >"$STAGE_DIR/tree.tar" 2>"$STAGING/capture.err" ||
        {
            cat "$STAGING/capture.err" >&2
            die "could not read the key directory (keys/) from the data volume; a deployment without readable keys cannot be backed up"
        }
    tar -C "$STAGE_DIR" -xf "$STAGE_DIR/tree.tar" || die "could not unpack the captured keys"
    rm -f "$STAGE_DIR/tree.tar"
    mkdir -p "$STAGE_DIR/data"
    [ -f "$STAGE_DIR/.privacyidea_initialized" ] || die "the bootstrap marker .privacyidea_initialized is missing from the data volume"
    mv "$STAGE_DIR/.privacyidea_initialized" "$STAGE_DIR/data/.privacyidea_initialized"
    [ -f "$STAGE_DIR/keys/encfile" ] || die "the encryption key (keys/encfile) is missing from the data volume"
    [ -f "$STAGE_DIR/keys/private.pem" ] || die "the audit private key (keys/private.pem) is missing from the data volume"
    [ -f "$STAGE_DIR/keys/public.pem" ] || die "the audit public key (keys/public.pem) is missing from the data volume"
}

MEMBERS=()

# The archive member name is fixed by format 1; the source is whatever host
# file the application's *_FILE variable maps, so a stack that names its
# secrets differently (the PostgreSQL example uses pg_*) still produces the
# canonical members.
stage_secret_file() {
    local variable="$1" member="$2" id path
    id=$(secret_id_for_variable "$variable")
    path=$(require_secret_file "$id")
    cp -p "$path" "$STAGE_DIR/secrets/$member" || die "could not copy the secret file for '$id'"
    MEMBERS+=("secrets/$member")
}

secret_path_for_variable() {
    local id
    id=$(secret_id_for_variable "$1")
    require_secret_file "$id"
}

require_secret_for_variable() {
    secret_path_for_variable "$1" >/dev/null
}

stage_secret_files() {
    local path
    mkdir -p "$STAGE_DIR/secrets"
    stage_secret_file PI_SECRET_KEY_FILE pi_secret_key
    stage_secret_file PI_PEPPER_FILE pi_pepper
    if [ "$APP_VENDOR" != sqlite ]; then
        stage_secret_file PI_DB_PASSWORD_FILE pi_db_password
    fi
}

write_manifest() {
    local member version created
    version=$(privacyidea_version)
    created=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    {
        printf 'format=1\n'
        printf 'vendor=%s\n' "$APP_VENDOR"
        printf 'created=%s\n' "$created"
        printf 'privacyidea_version=%s\n' "$version"
        for member in "${MEMBERS[@]}"; do
            (cd "$STAGE_DIR" && sha256sum "$member") || die "could not checksum member '$member'"
        done
    } >"$STAGE_DIR/MANIFEST"
}

write_archive() {
    local name target
    name="privacyidea-backup-$(date -u +%Y%m%dT%H%M%SZ).tar.gz"
    if [ "$ENCRYPT" = 1 ]; then
        target="$BACKUP_DIR/$name.age"
        TMP_OUTPUT="$BACKUP_DIR/.$name.age.$$"
        # tar streams straight into age: no plaintext archive and no plaintext
        # temporary ever exists on disk, even when the run is interrupted.
        (
            cd "$STAGE_DIR"
            tar -czf - MANIFEST "${MEMBERS[@]}"
        ) | age -r "$AGE_RECIPIENT" -o "$TMP_OUTPUT" ||
            die "age encryption failed; no archive was written"
        chmod 600 "$TMP_OUTPUT"
        mv "$TMP_OUTPUT" "$target" || die "could not publish the encrypted archive"
        TMP_OUTPUT=
    else
        target="$BACKUP_DIR/$name"
        TMP_OUTPUT="$BACKUP_DIR/.$name.$$"
        tar -czf "$TMP_OUTPUT" -C "$STAGE_DIR" MANIFEST "${MEMBERS[@]}" ||
            die "could not write the archive"
        chmod 600 "$TMP_OUTPUT"
        mv "$TMP_OUTPUT" "$target" || die "could not publish the archive"
        TMP_OUTPUT=
    fi
    info "wrote $target"
    info "members: $(( ${#MEMBERS[@]} + 1 )) (MANIFEST + ${#MEMBERS[@]})"
    PUBLISHED_ARCHIVE=$target
}

prepare_pair_directory() {
    local parent mode
    [ -n "$PAIR_DIRECTORY" ] || return 0
    [ "$ENCRYPT" = 0 ] || die "a paired capture requires private local storage"
    [[ "$PAIR_DIRECTORY" = /* ]] && [ ! -e "$PAIR_DIRECTORY" ] && [ ! -L "$PAIR_DIRECTORY" ] ||
        die "the paired capture destination must be a new absolute path"
    parent=$(dirname -- "$PAIR_DIRECTORY")
    [ "$(realpath -e -- "$parent")" = "$parent" ] && [ -d "$parent" ] && [ -O "$parent" ] ||
        die "the paired capture parent must be a canonical operator-owned directory"
    mode=$(stat -c '%a' "$parent")
    [ "$mode" = 700 ] || die "the paired capture parent must have mode 0700"
    PAIR_STAGING=$(mktemp -d "$parent/.capture.XXXXXX") ||
        die "could not create private paired capture staging"
}

capture_app_tree() {
    local member source attached_image attached_source attached_id
    attached_image=$APP_IMAGE
    attached_source=$VOLUME_SOURCE
    attached_id=$APP_CONTAINER
    load_project_containers
    resolve_app_container
    resolve_data_mount
    require_stopped_writers
    [ "$APP_IMAGE" = "$attached_image" ] && [ "$VOLUME_SOURCE" = "$attached_source" ] &&
        [ "$APP_CONTAINER" = "$attached_id" ] ||
        die "the deployed image or app state changed during paired capture"
    docker run --rm --network none --read-only --user 0 \
        -v "$VOLUME_SOURCE:/data/privacyidea:ro" --entrypoint tar "$APP_IMAGE" \
        --sort=name --numeric-owner -C /data/privacyidea -cf - . >"$PAIR_STAGING/app-tree.tar" ||
        die "failed to capture complete app state"
    for member in keys/encfile keys/private.pem keys/public.pem .privacyidea_initialized privacyidea.db; do
        case "$member:$APP_VENDOR" in
            .privacyidea_initialized:*) source=data/.privacyidea_initialized ;;
            privacyidea.db:sqlite) source=privacyidea.db ;;
            privacyidea.db:*) continue ;;
            *) source=$member ;;
        esac
        tar -xOf "$PAIR_STAGING/app-tree.tar" "./$member" |
            cmp -s "$STAGE_DIR/$source" - ||
            die "app tree disagrees with the staged format-1 member '$source'"
    done
    load_project_containers
    resolve_app_container
    resolve_data_mount
    require_stopped_writers
    [ "$APP_IMAGE" = "$attached_image" ] && [ "$VOLUME_SOURCE" = "$attached_source" ] &&
        [ "$APP_CONTAINER" = "$attached_id" ] ||
        die "the deployed container or app state changed during paired capture"
}

publish_pair() {
    cp -- "$PUBLISHED_ARCHIVE" "$PAIR_STAGING/format-1.tar.gz"
    jq -n --arg project "$PROJECT_NAME" --arg service "$APP_SERVICE" --arg vendor "$APP_VENDOR" \
        --arg image "$APP_IMAGE" --arg source "$VOLUME_SOURCE" --arg type "$VOLUME_TYPE" \
        --argjson format 1 '{ $format, $project, $service, $vendor, $image, $source, $type }' \
        >"$PAIR_STAGING/deployment.json"
    (
        cd "$PAIR_STAGING"
        sha256sum app-tree.tar format-1.tar.gz deployment.json >PAIR.SHA256
        sha256sum --check --status PAIR.SHA256
    ) || die "paired recovery checksum verification failed"
    mv -T --no-clobber -- "$PAIR_STAGING" "$PAIR_DIRECTORY" && [ ! -e "$PAIR_STAGING" ] || die "could not publish the paired capture"
    PAIR_STAGING=
    info "wrote paired app-state capture to $PAIR_DIRECTORY"
}

main() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --encrypt) ENCRYPT=1 ;;
            --capture-pair)
                [ -n "${2:-}" ] || die "$1 requires a destination directory"
                PAIR_DIRECTORY=$2
                shift
                ;;
            --app-service | --db-service)
                [ -n "${2:-}" ] || die "$1 requires a service name"
                if [ "$1" = --app-service ]; then APP_SERVICE_OPTION=$2; else DB_SERVICE_OPTION=$2; fi
                shift
                ;;
            -h | --help)
                usage
                exit 0
                ;;
            *)
                echo "Unknown argument: $1" >&2
                usage >&2
                exit 2
                ;;
        esac
        shift
    done

    umask 077
    if [ -n "${PI_BACKUP_DIR:-}" ]; then
        [ -n "$PAIR_DIRECTORY" ] && [ "$PI_BACKUP_DIR" = "$(dirname -- "$PAIR_DIRECTORY")/backups" ] ||
            die "private backup output must accompany the paired capture"
        BACKUP_DIR=$PI_BACKUP_DIR
        LOCK_DIR="$BACKUP_DIR/.lock"
    fi

    # Encryption fails closed before anything is written.
    if [ "$ENCRYPT" = 1 ]; then
        [ -n "${AGE_RECIPIENT:-}" ] || die "--encrypt requires AGE_RECIPIENT (an age recipient such as an age1... public key)"
        command -v age >/dev/null 2>&1 || die "--encrypt requires age on PATH; install age and retry"
    fi

    require_tools
    resolve_application
    load_project_containers
    resolve_app_container
    resolve_data_mount
    require_stopped_writers
    resolve_database

    # Every required input is checked before the first write, through the
    # variable the application declares (a stack may name the secret pg_*).
    require_secret_for_variable PI_SECRET_KEY_FILE
    require_secret_for_variable PI_PEPPER_FILE
    if [ "$APP_VENDOR" != sqlite ]; then
        require_secret_for_variable PI_DB_PASSWORD_FILE
    fi

    if [ ! -d "$BACKUP_DIR" ]; then
        mkdir -m 700 "$BACKUP_DIR" || die "could not create $BACKUP_DIR"
    fi
    [ -d "$BACKUP_DIR" ] || die "$BACKUP_DIR exists and is not a directory"
    [ -w "$BACKUP_DIR" ] || die "$BACKUP_DIR is not writable"
    if [ ! -O "$BACKUP_DIR" ]; then
        die "$BACKUP_DIR is not owned by the invoking user; refusing to write an archive another user can reach"
    fi
    backups_mode=$(stat -c '%a' "$BACKUP_DIR" 2>/dev/null || stat -f '%Lp' "$BACKUP_DIR")
    if [ "${backups_mode:1}" != "00" ]; then
        die "$BACKUP_DIR is accessible by group or others (mode $backups_mode); run: chmod 700 $BACKUP_DIR"
    fi

    acquire_lock || refuse_locked

    # An encrypted archive must never leave plaintext on disk, so its inputs
    # are staged in memory; the run refuses when memory-backed storage is not
    # available rather than silently falling back to a disk directory.
    staging_base=${TMPDIR:-/tmp}
    if [ "$ENCRYPT" = 1 ]; then
        staging_base=/dev/shm
        if [ ! -d "$staging_base" ] || [ ! -w "$staging_base" ]; then
            die "--encrypt needs memory-backed staging and /dev/shm is not available; refusing to stage plaintext on disk"
        fi
    fi
    STAGING=$(mktemp -d "$staging_base/privacyidea-backup.XXXXXX") ||
        die "could not create a staging directory under $staging_base"
    chmod 700 "$STAGING"
    if [ "$ENCRYPT" = 1 ]; then
        info "staging: $staging_base (memory-backed)"
    fi
    STAGE_DIR="$STAGING/tree"
    mkdir "$STAGE_DIR"

    info "application service: $APP_SERVICE (vendor $APP_VENDOR, image $APP_IMAGE)"
    info "data volume: $VOLUME_TYPE $VOLUME_SOURCE"

    MEMBERS=()
    if [ "$APP_VENDOR" = sqlite ]; then
        MEMBERS+=(privacyidea.db)
    else
        MEMBERS+=(database.sql)
    fi
    stage_keys_and_marker
    MEMBERS+=(keys/encfile keys/private.pem keys/public.pem data/.privacyidea_initialized)
    stage_secret_files
    prepare_pair_directory
    stage_database
    if [ -n "$PAIR_DIRECTORY" ]; then
        capture_app_tree
    fi
    write_manifest
    write_archive
    if [ -n "$PAIR_DIRECTORY" ]; then
        publish_pair
    fi
    printf '%s\n' "$PUBLISHED_ARCHIVE"
}

main "$@"
