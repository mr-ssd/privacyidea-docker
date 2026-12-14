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
    local target="${PI_CFG_DIR}/${PI_CFG_FILE}"
    local render_dump=""
    local cfg_dir_real=""
    local data_real=""
    local private_dir=""

    # The scheduler's configuration is private to its own container. When an
    # operator points PI_CFG_DIR at the shared data volume, render into a
    # private temporary directory instead of unlinking or replacing a file the
    # web role (or a concurrent scheduler) uses.
    cfg_dir_real=$(realpath -m "${PI_CFG_DIR}" 2>/dev/null || printf '%s' "${PI_CFG_DIR}")
    data_real=$(realpath -m "${PI_DATA_DIR:-/data/privacyidea}" 2>/dev/null || printf '%s' "${PI_DATA_DIR:-/data/privacyidea}")
    if [ "$cfg_dir_real" = "$data_real" ] || [[ "$cfg_dir_real" == "$data_real"/* ]]; then
        if ! private_dir=$(mktemp -d /tmp/pi-cron-cfg.XXXXXX); then
            echo "[pi-cron] refused: configuration or required secret unavailable" >&2
            exit 1
        fi
        PI_CFG_DIR="$private_dir"
        export PI_CFG_DIR
        target="${PI_CFG_DIR}/${PI_CFG_FILE}"
    fi

    if ! rm -f "$target" 2>/dev/null; then
        echo "[pi-cron] refused: configuration or required secret unavailable" >&2
        exit 1
    fi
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

function main {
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
    . configure_privacyidea.sh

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
            "privacyidea.app:create_app(config_name='production', config_file='$PI_CFG_DIR/$PI_CFG_FILE')"
    else
        exec /opt/privacyidea/bin/gunicorn \
            -c /opt/privacyidea/gunicorn_conf.py \
            "privacyidea.app:create_app(config_name='production', config_file='$PI_CFG_DIR/$PI_CFG_FILE')"
    fi
}

# Call the main function.
main
