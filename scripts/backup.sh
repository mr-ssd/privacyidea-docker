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
STAGING=
STAGE_DIR=
TMP_OUTPUT=
OWN_LOCK=0
DB_SERVICE=
DEFAULTS_STAGED=0

usage() {
    cat <<'EOF'
Usage: scripts/backup.sh [--encrypt] [--help]

Writes backups/privacyidea-backup-<UTC timestamp>.tar.gz holding:
  privacyidea.db (SQLite) or database.sql (external database)
  keys/encfile, keys/private.pem, keys/public.pem
  data/.privacyidea_initialized
  secrets/pi_secret_key, secrets/pi_pepper, and secrets/pi_db_password
    for an external database
  MANIFEST (format version, database vendor, creation time, privacyIDEA
    version, one SHA-256 per member)

The deployment's application service must be stopped; the archive is only as
safe as the host it is written on, so use --encrypt for any archive that
leaves the host. Per-member SHA-256 proves integrity, not authenticity.

Options:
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

# Resolve the stack from the rendered compose configuration. Everything that
# cannot be resolved is a refusal with a named reason, never a guess.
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

    # The data volume is only discoverable through the application container:
    # neither shipped stack declares /data/privacyidea (the image declares it
    # as an anonymous volume), so the rendered stack renders no such volume.
    APP_CONTAINER=$(docker compose -f "$COMPOSE_FILE" ps -aq "$APP_SERVICE" 2>/dev/null | sed -n '1p')
    [ -n "$APP_CONTAINER" ] ||
        die "no application container exists for service '$APP_SERVICE'. Create one without running bootstrap with: docker compose -f $COMPOSE_FILE create $APP_SERVICE"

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

require_stopped_external_database() {
    local running
    [ "$APP_VENDOR" != sqlite ] || return 0
    running=$(docker compose -f "$COMPOSE_FILE" ps -aq "$DB_SERVICE" 2>/dev/null | sed -n '1p')
    [ -n "$running" ] ||
        die "the external database service '$DB_SERVICE' has no container. Start it with: docker compose -f $COMPOSE_FILE up -d $DB_SERVICE"
    if [ "$(docker inspect -f '{{.State.Running}}' "$running")" != "true" ]; then
        die "the external database service '$DB_SERVICE' is not running. Start it with: docker compose -f $COMPOSE_FILE up -d $DB_SERVICE"
    fi
}

# Secret id behind an application variable: the basename of the container
# path, which is the rendered secret id the host file is mapped under.
secret_id_for_variable() {
    local variable="$1" container_path
    container_path=$(jq -r --arg app "$APP_SERVICE" --arg var "$variable" '.services[$app].environment[$var] // ""' <<<"$STACK_JSON")
    [ -n "$container_path" ] || die "service '$APP_SERVICE' declares no $variable, so the secret file cannot be resolved"
    printf '%s' "${container_path##*/}"
}

# Host file behind a secret id, resolved through the rendered top-level
# secrets mapping.
secret_host_file_for_id() {
    jq -r --arg id "$1" '.secrets[$id].file // ""' <<<"$STACK_JSON"
}

require_secret_file() {
    local id="$1" path
    path=$(secret_host_file_for_id "$id")
    [ -n "$path" ] || die "secret '$id' is not a file-backed secret in $COMPOSE_FILE"
    [ -f "$path" ] || die "the secret file for '$id' ($path) is missing"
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

# The password reaches the database client through a defaults file inside the
# database container (0600, outside the build context and outside the data
# volume), never through argv, and is removed on every exit path.
DEFAULTS_PATH=/tmp/privacyidea-backup-defaults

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
                    docker compose -f "$COMPOSE_FILE" exec -T "$DB_SERVICE" mysqldump \
                        --defaults-extra-file="$DEFAULTS_PATH" --single-transaction --routines --triggers \
                        --no-tablespaces "$DB_NAME" >"$STAGE_DIR/database.sql" ||
                        die "mysqldump of database '$DB_NAME' failed in service '$DB_SERVICE'"
                    ;;
                postgresql)
                    docker compose -f "$COMPOSE_FILE" exec -T -e PGPASSFILE="$DEFAULTS_PATH" "$DB_SERVICE" \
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
    printf '%s\n' "$target"
}

main() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --encrypt) ENCRYPT=1 ;;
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

    # Encryption fails closed before anything is written.
    if [ "$ENCRYPT" = 1 ]; then
        [ -n "${AGE_RECIPIENT:-}" ] || die "--encrypt requires AGE_RECIPIENT (an age recipient such as an age1... public key)"
        command -v age >/dev/null 2>&1 || die "--encrypt requires age on PATH; install age and retry"
    fi

    require_tools
    resolve_stack
    require_stopped_external_database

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
    stage_database
    write_manifest
    write_archive
}

main "$@"
