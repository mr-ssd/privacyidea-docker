#!/bin/bash
set -e

# This script sets up and starts PrivacyIDEA within a Docker container.

# Source the common functions used by PrivacyIDEA scripts.
source /usr/local/bin/_privacyidea_common.sh

function main {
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
