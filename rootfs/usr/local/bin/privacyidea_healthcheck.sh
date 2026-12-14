#!/bin/bash
# Report whether privacyIDEA serves readiness on the listener its entrypoint
# actually bound. The image HEALTHCHECK and the compose healthchecks of both
# operator-facing stacks run this one probe, so a working TLS deployment or a
# moved port is not reported as unhealthy. It observes readiness only: it never
# gates startup, restarts the container or replaces the gunicorn exec handoff.
set -e

readonly READINESS_PATH="/healthz/readyz"
readonly TLS_KEY="/etc/privacyidea/server.key"
readonly TLS_CERT="/etc/privacyidea/server.crt"

# A diagnostic names the refused reason; no secret value reaches this probe.
refuse() {
    echo "[healthcheck] refusing to probe: $1" >&2
    exit 1
}

port_is_valid() {
    local port="$1"

    [[ "$port" =~ ^[0-9]+$ ]] || return 1
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ]
}

# Parse GUNICORN_BIND the way the entrypoint and gunicorn_conf.py do: a single
# host:port pair, never a Unix socket or a foreign host. Sets bind_port.
split_bind() {
    local bind="$1"

    bind_host="${bind%:*}"
    bind_port="${bind##*:}"
    case "$bind_host" in
        0.0.0.0 | 127.0.0.1) ;;
        *) refuse "GUNICORN_BIND host '${bind_host}' is not 0.0.0.0 or 127.0.0.1" ;;
    esac
    port_is_valid "$bind_port" || refuse "GUNICORN_BIND port '${bind_port}' is not decimal 1-65535"
}

# Mirror privacyidea_entrypoint.sh: TLS files select HTTPS on PI_SSLPORT, whose
# empty value means 8443; otherwise HTTP on GUNICORN_PORT, whose unset value
# means 8080. A nonempty GUNICORN_BIND overrides either port.
if [ -f "$TLS_KEY" ] && [ -f "$TLS_CERT" ]; then
    scheme="https"
    port="${PI_SSLPORT:-8443}"
else
    scheme="http"
    port="${GUNICORN_PORT-8080}"
fi

if [ -n "${GUNICORN_BIND:-}" ]; then
    split_bind "$GUNICORN_BIND"
    port="$bind_port"
else
    if [ "$scheme" = "http" ]; then
        gunicorn_host="${GUNICORN_HOST:-0.0.0.0}"
        case "$gunicorn_host" in
            0.0.0.0 | 127.0.0.1) ;;
            *) refuse "GUNICORN_HOST '${gunicorn_host}' is not 0.0.0.0 or 127.0.0.1" ;;
        esac
    fi
    port_is_valid "$port" || refuse "listener port '${port}' is not decimal 1-65535"
fi

# One bounded request to loopback. `-k` is limited to loopback HTTPS because a
# deployment certificate need not identify 127.0.0.1. No redirect, retry or
# second listener attempt: those would mask a failed start. The 4 s client cap
# leaves a second against Docker's 5 s probe timeout.
curl_args=(-q -sS --noproxy '*' --max-time 4 --output /dev/null --write-out '%{http_code}')
if [ "$scheme" = "https" ]; then
    curl_args+=(--insecure)
fi
url="${scheme}://127.0.0.1:${port}${READINESS_PATH}"

stderr_file="$(mktemp)"
trap 'rm -f "$stderr_file"' EXIT

curl_status=0
http_code="$(curl "${curl_args[@]}" "$url" 2>"$stderr_file")" || curl_status=$?
if [ "$curl_status" -ne 0 ]; then
    detail="$(head -n 1 "$stderr_file")"
    echo "[healthcheck] ${url} failed (curl exit ${curl_status}): ${detail:-no diagnostic}" >&2
    exit 1
fi

if [ "$http_code" != "200" ]; then
    echo "[healthcheck] ${url} answered HTTP '${http_code}', expected 200" >&2
    exit 1
fi

echo "[healthcheck] ${url} is ready"
