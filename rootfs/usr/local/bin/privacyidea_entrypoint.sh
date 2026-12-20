#!/bin/bash
set -e

# This script sets up and starts PrivacyIDEA within a Docker container.

# Source the common functions used by PrivacyIDEA scripts.
source /usr/local/bin/_privacyidea_common.sh

# Start the scheduler role. The configuration is rendered exactly once in an
# explicit errexit shell that also hands the resolved secrets to this shell, so
# no failure (including a helper's direct exit) can be masked by a later
# success, and no stale non-empty pi.cfg can pass the check. It runs no hook,
# mount copy, bootstrap, schema upgrade or canary step, then hands off to the
# scheduler through exec as a direct child of tini.
function run_cron_role {
    local render_dump="" private_dir
    if ! private_dir=$(mktemp -d /tmp/pi-cron-cfg.XXXXXX 2>/dev/null); then
        echo "[pi-cron] refused: configuration or required secret unavailable" >&2
        exit 1
    fi
    export PI_CFG_DIR="$private_dir" PI_CFG_FILE=pi.cfg
    local target="$PI_CFG_DIR/$PI_CFG_FILE"
    if ! render_dump=$(bash -c 'set -e; export _PRIVACYIDEA_RENDER_ONLY=true; . /usr/local/bin/configure_privacyidea.sh >/dev/null 2>&1; declare -p PI_SECRET_KEY PI_PEPPER' 2>/dev/null); then
        echo "[pi-cron] refused: configuration or required secret unavailable" >&2
        exit 1
    fi
    if [ ! -s "$target" ]; then
        echo "[pi-cron] refused: configuration or required secret unavailable" >&2
        exit 1
    fi
    if ! eval "$render_dump"; then
        echo "[pi-cron] refused: configuration or required secret unavailable" >&2
        exit 1
    fi
    unset PI_SECRET_KEY_FILE PI_PEPPER_FILE PI_DB_PASSWORD_FILE PI_ADMIN_PASSWORD_FILE
    unset _PRIVACYIDEA_RENDER_ONLY

    export PRIVACYIDEA_CONFIGFILE="$target"
    exec /opt/privacyidea/bin/python /usr/local/bin/pi-cron.py
}

# Managed configuration probes run separately from the long-lived roles.
managed_refuse() {
    printf '%s\n' "[privacyIDEA] Managed startup refused: $1" >&2
    exit 1
}

managed_role_valid() {
    case "${PI_MANAGED_ROLE:-}:${PI_CRON_MODE:-}" in
        init:|init:false|web:|web:false|cron:true) return 0 ;;
        *) return 1 ;;
    esac
}

managed_probe_context() {
    local interface
    awk '$5 == "/" && $6 ~ /(^|,)ro(,|$)/ { found = 1 } END { exit !found }' /proc/self/mountinfo ||
        return 1
    for interface in /sys/class/net/*; do
        [ "${interface##*/}" = lo ] || return 1
    done
}

managed_render() {
    local mode="$1" scratch child_status
    umask 077
    scratch=$(mktemp -d /tmp/pi-managed-config.XXXXXX) ||
        managed_refuse "could not allocate private configuration scratch"

    # Keep errexit active inside the child. An early hook exit, including
    # exit 0, cannot publish the completed result.
    set +e
    (
        set -e
        if [ -d /etc/privacyidea/mount ]; then
            export PI_MOUNT_DIR=/etc/privacyidea/mount
        else
            export PI_MOUNT_DIR=/mnt/privacyidea
        fi
        if [ "$PI_MANAGED_ROLE" != cron ]; then
            execute_scripts /usr/local/privacyidea/scripts/pre-configure
            execute_scripts /usr/local/privacyidea/scripts/pre-startup
            execute_scripts "$PI_MOUNT_DIR/scripts"
        fi
        export PI_CFG_DIR="$scratch" PI_CFG_FILE=pi.cfg
        source /usr/local/bin/configure_privacyidea.sh --managed-render-functions
        render_privacyidea_config probe
        export PRIVACYIDEA_CONFIGFILE="${PRIVACYIDEA_CONFIGFILE:-$scratch/pi.cfg}"
        /opt/privacyidea/bin/python -B /usr/local/bin/privacyidea-managed-config.py \
            "$mode" "$PRIVACYIDEA_CONFIGFILE" > "$scratch/result.tmp"
        if [ "$mode" = admit ]; then
            while IFS= read -r name; do
                printf 'export %s=%q\n' "$name" "${!name}"
            done < <(compgen -e) > "$scratch/result.tmp"
        fi
        mv "$scratch/result.tmp" "$scratch/result"
    ) > /dev/null 2>&1
    child_status=$?
    set -e
    if [ "$child_status" -ne 0 ] || [ ! -s "$scratch/result" ]; then
        rm -rf -- "$scratch"
        managed_refuse "configuration resolution or deployment admission did not complete"
    fi

    if [ "$mode" = probe ]; then
        cat "$scratch/result"
        rm -rf -- "$scratch"
    else
        # Bash generated this private file with quoted exports. It contains the
        # environment of the same render that passed admission.
        source "$scratch/result"
        rm -f -- "$scratch/result"
    fi
}

function main {
    if [ "${1:-}" = --resolve-only ]; then
        managed_role_valid && [ "$#" -eq 2 ] && [ "$2" = "$PI_MANAGED_ROLE" ] ||
            managed_refuse "invalid configuration probe role or arguments"
        managed_probe_context ||
            managed_refuse "configuration probe requires a read-only, isolated container"
        managed_render probe
        return
    fi
    if [ "${PI_MANAGED_ROLE+x}" ]; then
        managed_role_valid || managed_refuse "invalid role or cron flag"
        case "$PI_MANAGED_ROLE:$#:${1:-}" in
            init:0:|init:1:upgrade|web:0:|cron:0:) ;;
            *) managed_refuse "invalid arguments for role" ;;
        esac
        /opt/privacyidea/bin/python -B /usr/local/bin/privacyidea-managed-config.py reference >/dev/null 2>&1 ||
            managed_refuse "validated deployment reference required"
        managed_render admit
        case "$PI_MANAGED_ROLE" in
            init) exec /opt/privacyidea/bin/python /usr/local/bin/privacyidea-init.py "$@" ;;
            cron) exec /opt/privacyidea/bin/python /usr/local/bin/pi-cron.py ;;
            web) run_web_server ;;
        esac
    fi
    # Role selection happens before the mount directory and the hooks: only the
    # exact string "true" selects the scheduler; unset or any other value keeps
    # the existing web path below.
    if [ "${PI_CRON_MODE:-}" = "true" ]; then
        run_cron_role
    fi
    # A cron-only render switch never changes the web role's startup.
    unset _PRIVACYIDEA_RENDER_ONLY

    # Print a message indicating how to SSH into the container.
    echo "[PrivacyIDEA] To SSH into this container, run: \"docker exec -it ${HOSTNAME} /bin/bash\"."
    echo ""

    # Set the mount directory for configuration files.
    if [ -d /etc/privacyidea/mount ]
    then
        PI_MOUNT_DIR=/etc/privacyidea/mount
    else
        PI_MOUNT_DIR=/mnt/privacyidea
    fi
    export PI_MOUNT_DIR

    # Execute any pre-configuration scripts.
    execute_scripts /usr/local/privacyidea/scripts/pre-configure

    # Execute any pre-startup scripts.
    execute_scripts /usr/local/privacyidea/scripts/pre-startup

    # Configure and start PrivacyIDEA.
    # Source configure_privacyidea.sh which sets up config, DB, keys, and admin.
    . configure_privacyidea.sh standalone

    # Record the encryption-key canary when it is absent, then verify that the
    # configured key still matches the database. Both statuses are captured
    # explicitly so `set -e` cannot turn the status-1 warning into a refusal.
    # A status of 2 refuses startup: no gunicorn process is started.
    enckey_status=0
    /usr/local/bin/enckey-canary.py install || enckey_status=$?
    if [ "$enckey_status" -ne 0 ]; then
        if [ "$enckey_status" -ne 2 ]; then
            echo "[enckey-canary] ERROR: __enckey_canary_v1 command failed unexpectedly. Refusing to start." >&2
        fi
        exit 2
    fi

    enckey_status=0
    /usr/local/bin/enckey-canary.py verify || enckey_status=$?
    case "$enckey_status" in
        0) ;;
        1) ;;
        2) exit 2 ;;
        *)
            echo "[enckey-canary] ERROR: __enckey_canary_v1 command failed unexpectedly. Refusing to start." >&2
            exit 2
            ;;
    esac

    echo "[PrivacyIDEA] Starting privacyIDEA. To stop the container with CTRL-C, run this container with the option \"-it\"."
    echo ""

    export PRIVACYIDEA_CONFIGFILE="$PI_CFG_DIR/$PI_CFG_FILE"
    run_web_server
}

run_web_server() {
    local factory
    factory=$(/opt/privacyidea/bin/python - <<'PYFACTORY'
import os

path = repr(os.environ["PRIVACYIDEA_CONFIGFILE"])
print(f"privacyidea.app:create_app(config_name='production', config_file={path})")
PYFACTORY
    )
    # After configure_privacyidea.sh returns, we exec into gunicorn.
    # This replaces the shell with gunicorn as a direct child of tini (PID 1),
    # so Docker's SIGTERM is received directly by gunicorn, enabling graceful shutdown.
    if [ -f /etc/privacyidea/server.key -a -f /etc/privacyidea/server.crt ]; then
        TLS_BIND="${GUNICORN_BIND:-0.0.0.0:${PI_SSLPORT:-8443}}"
        exec /opt/privacyidea/bin/gunicorn \
            --certfile=/etc/privacyidea/server.crt \
            --keyfile=/etc/privacyidea/server.key \
            --bind "${TLS_BIND}" \
            -c /opt/privacyidea/gunicorn_conf.py \
            "$factory"
    else
        exec /opt/privacyidea/bin/gunicorn \
            -c /opt/privacyidea/gunicorn_conf.py \
            "$factory"
    fi
}

# Call the main function.
main "$@"
