# shellcheck shell=bash
# Target resolution and writer guards shared by backup.sh and restore.sh.
#
# Sourced, never run. The caller sets COMPOSE_FILE and defines `die`, and may
# set APP_SERVICE_OPTION (--app-service). Everything here only reads: the
# rendered Compose configuration and the live containers of its project. What
# cannot be established is a refusal with a named reason, never a guess.

DATA_DIR=/data/privacyidea

STACK_JSON=
PROJECT_NAME=
CONTAINERS_JSON='[]'
APP_SERVICE=
APP_VENDOR=
APP_CONTAINER=
APP_IMAGE=
VOLUME_TYPE=
VOLUME_SOURCE=

stack() {
    jq -r --arg app "$APP_SERVICE" "$@" <<<"$STACK_JSON"
}

# One line per name, joined for a message.
join_lines() {
    printf '%s' "$1" | tr '\n' ' ' | sed 's/ *$//'
}

# Two host paths name the same object: equal strings, or the same inode when
# both are visible to the invoking user (a symbolic link, a normalized path).
same_path() {
    [ "$1" = "$2" ] || [ "$1" -ef "$2" ]
}

# Render the stack and select the web service. No container is required, so
# --secrets-only can use this on a rebuilt host. A scheduler (PI_CRON_MODE is
# exactly "true") reads the same configuration but is never the web service.
resolve_application() {
    local declared eligible count
    [ -f "$COMPOSE_FILE" ] || die "compose file $COMPOSE_FILE does not exist (set PI_COMPOSE_FILE)"
    STACK_JSON=$(docker compose -f "$COMPOSE_FILE" config --format json 2>/dev/null) ||
        die "could not render $COMPOSE_FILE with docker compose config"
    PROJECT_NAME=$(stack '.name // ""')
    [ -n "$PROJECT_NAME" ] || die "the rendered $COMPOSE_FILE names no compose project"

    if [ -n "${APP_SERVICE_OPTION:-}" ]; then
        APP_SERVICE=$APP_SERVICE_OPTION
        [ "$(stack '.services | has($app)')" = true ] ||
            die "--app-service '$APP_SERVICE' is not a service of the rendered $COMPOSE_FILE (a service behind a profile needs COMPOSE_PROFILES)"
        [ "$(stack '.services[$app].environment.PI_MANAGED_ROLE // ""')" != init ] ||
            die "--app-service '$APP_SERVICE' is an initializer; select the web service"
        [ "$(stack '(.services[$app].environment // {}) |
            (.PI_CRON_MODE == "true" or .PI_MANAGED_ROLE == "cron")')" != true ] ||
            die "--app-service '$APP_SERVICE' is a scheduler (PI_CRON_MODE=true); select the web service"
    else
        declared=$(stack '
            .services | to_entries[]
            | select((.value.environment // {}) | has("PI_DB_VENDOR") and .PI_CRON_MODE != "true" and (.PI_MANAGED_ROLE | IN("init", "cron") | not))
            | .key')
        [ -n "$declared" ] ||
            die "no service in $COMPOSE_FILE defines PI_DB_VENDOR for a web role, so the application service cannot be identified"
        eligible=$(stack '
            .services | to_entries[]
            | select((.value.environment // {}) | .PI_CRON_MODE != "true" and (.PI_MANAGED_ROLE | IN("init", "cron") | not) and
                (.PI_DB_VENDOR | IN("sqlite", "mariadb", "mysql", "postgresql")))
            | .key')
        count=$(printf '%s\n' "$eligible" | grep -c . || true)
        [ "$count" -le 1 ] ||
            die "several web services in $COMPOSE_FILE define PI_DB_VENDOR ($(join_lines "$eligible")), so the application service is ambiguous; select one with --app-service"
        # With none eligible, the vendor check below names what is wrong.
        APP_SERVICE=${eligible:-$(printf '%s\n' "$declared" | sed -n '1p')}
    fi

    APP_VENDOR=$(stack '.services[$app].environment.PI_DB_VENDOR // ""')
    case "$APP_VENDOR" in
        sqlite | mariadb | mysql | postgresql) ;;
        "") die "service '$APP_SERVICE' declares no PI_DB_VENDOR value" ;;
        *) die "service '$APP_SERVICE' declares unsupported PI_DB_VENDOR '$APP_VENDOR' (supported: sqlite, mariadb, mysql, postgresql)" ;;
    esac
}

# Reduce every container of the project, whatever profile or compose command
# created it, to the facts the guards use. Found by label rather than through
# the rendered services, so a scheduler whose profile is not active is seen.
# Environment values stay out of the result: only the writer role is kept.
load_project_containers() {
    local ids inspected
    ids=$(docker ps -aq --no-trunc --filter "label=com.docker.compose.project=$PROJECT_NAME") ||
        die "could not list the containers of compose project '$PROJECT_NAME'"
    if [ -z "$ids" ]; then
        CONTAINERS_JSON='[]'
        return 0
    fi
    # shellcheck disable=SC2086 # one container id per word, on purpose
    inspected=$(docker inspect --type container $ids 2>/dev/null) ||
        die "could not inspect every container of compose project '$PROJECT_NAME', so its writers cannot be established; retry once no compose command is running"
    CONTAINERS_JSON=$(jq -c --arg dir "$DATA_DIR" '
        map({
            id: .Id,
            name: (.Name | ltrimstr("/")),
            service: (.Config.Labels["com.docker.compose.service"] // ""),
            status: (.State.Status // "unknown"),
            oneoff: ((.Config.Labels["com.docker.compose.oneoff"] // "") | ascii_downcase == "true"),
            nonweb_role: any(.Config.Env[]?; IN("PI_MANAGED_ROLE=init", "PI_MANAGED_ROLE=cron", "PI_CRON_MODE=true")),
            image: .Image,
            # A web or scheduler role of the application image: it carries the
            # vendor whether the stack or the image sets it.
            writer_role: (.Config.Labels["com.docker.compose.service"] == "pi-init" or
                any(.Config.Env[]?; . == "PI_CRON_MODE=true" or startswith("PI_DB_VENDOR=") or
                    startswith("PI_MANAGED_ROLE="))),
            # Docker lists a `tmpfs:` entry outside .Mounts.
            mounts: ([.Mounts[]? | {type: .Type, destination: .Destination,
                source: (if .Type == "volume" then .Name else .Source end)}]
                + [.HostConfig.Tmpfs // {} | keys[]
                    | {type: "tmpfs", destination: sub("(?<d>.)/+$"; "\(.d)"), source: ""}]),
            subpath: any(.HostConfig.Mounts[]?;
                .Target == $dir and ((.VolumeOptions.Subpath // "") != ""))
        })' <<<"$inspected") ||
        die "could not read the container metadata of compose project '$PROJECT_NAME'"
}

containers() {
    jq -r --arg app "$APP_SERVICE" --arg dir "$DATA_DIR" "$@" <<<"$CONTAINERS_JSON"
}

# Exactly one container carries the selected service; its attachment is the
# source or target of the run.
resolve_app_container() {
    local names count
    names=$(containers '.[] | select(.service == $app and (.nonweb_role | not)) | .name')
    count=$(printf '%s\n' "$names" | grep -c . || true)
    [ "$count" -gt 0 ] ||
        die "no application container exists for service '$APP_SERVICE' in project '$PROJECT_NAME'. Create one without running bootstrap with: docker compose -f $COMPOSE_FILE create $APP_SERVICE"
    [ "$count" -eq 1 ] ||
        die "service '$APP_SERVICE' has several application containers ($(join_lines "$names")), so the application container is ambiguous; keep only the one that holds the data"
    # shellcheck disable=SC2034 # restore.sh reads the container's network
    APP_CONTAINER=$(containers '.[] | select(.service == $app and (.nonweb_role | not)) | .id')
    APP_IMAGE=$(containers '.[] | select(.service == $app and (.nonweb_role | not)) | .image // ""')
    [ -n "$APP_IMAGE" ] || die "could not read the image of the application container"
}

# The attachment comes from the container, never from a volume name: a legacy
# stack declares none and holds an anonymous volume. A declaration on the
# selected service must agree with it.
resolve_data_mount() {
    local attached count declared type source expected
    # A mount below the data directory hides part of it from the helpers.
    attached=$(containers '.[] | select(.service == $app) | .mounts[]
        | select(.destination == $dir or (.destination | startswith($dir + "/"))) | .destination')
    printf '%s\n' "$attached" | grep -Fxq "$DATA_DIR" ||
        die "the application container of '$APP_SERVICE' has no mount at $DATA_DIR, so the data volume cannot be determined; recreate it with its data attached"
    count=$(printf '%s\n' "$attached" | grep -c . || true)
    [ "$count" -eq 1 ] ||
        die "the application container of '$APP_SERVICE' has several mounts for its data ($(join_lines "$attached")); recovery needs a single mount at $DATA_DIR"
    [ "$(containers '.[] | select(.service == $app) | .subpath')" = false ] ||
        die "the application container of '$APP_SERVICE' mounts a subpath of a volume at $DATA_DIR, which is unsupported"

    VOLUME_TYPE=$(containers '.[] | select(.service == $app) | .mounts[] | select(.destination == $dir) | .type // ""')
    VOLUME_SOURCE=$(containers '.[] | select(.service == $app) | .mounts[] | select(.destination == $dir) | .source // ""')
    case "$VOLUME_TYPE" in
        volume | bind) ;;
        *) die "the mount at $DATA_DIR of '$APP_SERVICE' has the unsupported type '$VOLUME_TYPE' (supported: volume, bind)" ;;
    esac
    [ -n "$VOLUME_SOURCE" ] || die "the mount at $DATA_DIR of '$APP_SERVICE' names no source, so the data volume cannot be determined"

    declared=$(stack --arg dir "$DATA_DIR" -c '
        .services[$app].volumes // [] | .[] | select((.target | sub("/+$"; "")) == $dir)')
    [ -n "$declared" ] || return 0
    type=$(jq -r '.type // ""' <<<"$declared")
    source=$(jq -r '.source // ""' <<<"$declared")
    expected="$type ${source:-anonymous}"
    if [ "$type" = "$VOLUME_TYPE" ]; then
        if [ "$type" = bind ]; then
            same_path "$source" "$VOLUME_SOURCE" && return 0
        elif [ -n "$source" ]; then
            expected="volume $(stack --arg key "$source" '.volumes[$key].name // ""')"
            [ "$expected" = "volume $VOLUME_SOURCE" ] && return 0
        else
            # An anonymous declaration: the Engine named the volume itself.
            [[ "$VOLUME_SOURCE" =~ ^[0-9a-f]{64}$ ]] && return 0
        fi
    fi
    die "the application container of '$APP_SERVICE' has $VOLUME_TYPE $VOLUME_SOURCE at $DATA_DIR, but $COMPOSE_FILE declares $expected; select the compose file the container was created from, or recreate the container with the intended data"
}

# Every container that can write this deployment must be stopped: those of any
# web service, selected or not (they can share its database and secret files),
# every scheduler of the project, and any project container holding the same
# attachment at the data directory. Other project services may stay up. Only a created, exited or dead container is stopped;
# paused, restarting and unknown states are not.
require_stopped_writers() {
    local ids id row name service status relevant oneoff active="" regular=0
    ids=$(containers '.[] | select(.status | IN("created", "exited", "dead") | not) | .id')
    while IFS= read -r id; do
        [ -n "$id" ] || continue
        row=$(containers --arg id "$id" '.[] | select(.id == $id)
            | [.name, .service, .status, (.service == $app or .writer_role), .oneoff] | join("|")')
        IFS='|' read -r name service status relevant oneoff <<<"$row"
        if [ "$relevant" = true ] || shares_data_mount "$id"; then
            active+="${active:+, }service '$service' is $status (container $name)"
            if [ "$oneoff" = true ]; then
                active+="; wait for the one-off or stop exact container: docker stop $id"
            else
                regular=1
            fi
        fi
    done <<<"$ids"
    [ -n "$active" ] || return 0
    if [ "$regular" = 1 ]; then
        active+="; stop regular writers first: docker compose -f $COMPOSE_FILE stop <service>"
    fi
    die "$active; keep writers stopped until this run ends"
}

# Whether a container holds, at the data directory, the attachment of any
# container of the selected service. --secrets-only may find none or several.
shares_data_mount() {
    local pairs type own peer
    pairs=$(containers --arg id "$1" '
        [.[] | select(.service == $app) | .mounts[] | select(.destination == $dir)] as $own
        | .[] | select(.id == $id) | .mounts[] | select(.destination == $dir) as $peer
        | $own[] | select(.type == $peer.type and (.type == "volume" or .type == "bind")) | [.type, .source, $peer.source] | @tsv') ||
        die "could not compare the data mounts of compose project '$PROJECT_NAME'"
    while IFS=$'\t' read -r type own peer; do
        [ -n "$type" ] || continue
        [ "$own" = "$peer" ] && return 0
        [ "$type" = bind ] && same_path "$own" "$peer" && return 0
    done <<<"$pairs"
    return 1
}

# Id of the rendered secret a service reads at a container path. Compose mounts
# a secret at /run/secrets/<id> unless the grant names another target.
granted_secret_at() {
    jq -r --arg service "$1" --arg path "$2" '
        .services[$service].secrets // [] | .[]
        | select((.target // .source) as $t
            | (if ($t | startswith("/")) then $t else "/run/secrets/" + $t end) == $path)
        | .source' <<<"$STACK_JSON"
}

# Secret id behind an application variable: the selected service's grant at that
# path, or the path's basename when the service declares no such grant.
secret_id_for_variable() {
    local variable="$1" container_path id
    container_path=$(stack --arg var "$variable" '.services[$app].environment[$var] // ""')
    [ -n "$container_path" ] || die "service '$APP_SERVICE' declares no $variable, so the secret file cannot be resolved"
    id=$(granted_secret_at "$APP_SERVICE" "$container_path")
    printf '%s' "${id:-${container_path##*/}}"
}

# Host file behind a secret id, resolved through the rendered top-level
# secrets mapping.
secret_host_file_for_id() {
    jq -r --arg id "$1" '.secrets[$id].file // ""' <<<"$STACK_JSON"
}
