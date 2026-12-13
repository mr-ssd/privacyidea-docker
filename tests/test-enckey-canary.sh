#!/bin/bash
# Runtime evidence for the enckey canary startup contract.
#
# The container must record a canary in the privacyIDEA configuration table on
# its first start, verify it before gunicorn starts, refuse to serve (exit 2)
# when the encryption key does not match the database, warn but serve (exit 1)
# when no canary exists, and refuse when the check cannot complete.
#
# Usage: IMAGE=privacyidea:test bash tests/test-enckey-canary.sh
#
# Requires a Docker daemon and an already-built image (default
# privacyidea:test); the image is not built here. Every container and volume
# name carries this run's PID, a trap removes them on success, failure and
# interruption, and readiness is probed on a loopback port that Docker assigns.
# Only the scenario name and the failed assertion are printed: key material,
# ciphertext, configuration paths and database URIs never reach the output.
set -eu

IMAGE="${IMAGE:-privacyidea:test}"
PREFIX="enckey-canary-$$"
ATTEMPTS=30
INTERVAL=3

SECRET_KEY_VALUE="enckey-canary-test-secret"
PEPPER_VALUE="enckey-canary-test-pepper"

MISMATCH_LINE="[enckey-canary] ERROR: __enckey_canary_v1 verification failed."
INSTALL_LINE="[enckey-canary] ERROR: Could not install __enckey_canary_v1."
CONFIG_LINE="[enckey-canary] ERROR: Could not read the effective configuration file. Check the configuration. Refusing to start."
WARNING_LINE="[enckey-canary] WARNING: __enckey_canary_v1 is missing."

WORKDIR=$(mktemp -d)
STARTED_AT=$(date +%s)
SCENARIO="harness"

cleanup() {
    local ids
    ids=$(docker ps -aq --filter "name=^${PREFIX}" 2>/dev/null || true)
    if [ -n "$ids" ]; then
        # shellcheck disable=SC2086 # one id per word, on purpose
        docker rm -f $ids >/dev/null 2>&1 || true
    fi
    ids=$(docker volume ls -q --filter "name=^${PREFIX}" 2>/dev/null || true)
    if [ -n "$ids" ]; then
        # shellcheck disable=SC2086
        docker volume rm -f $ids >/dev/null 2>&1 || true
    fi
    rm -rf "$WORKDIR"
}
trap cleanup EXIT INT TERM

scenario() {
    SCENARIO="$1"
    echo "[scenario] ${SCENARIO}"
}

fail() {
    echo "[FAIL] ${SCENARIO}: $1" >&2
    exit 1
}

assert_status() {
    [ "$1" = "$2" ] || fail "$3 (expected status $2, got $1)"
}

assert_contains() {
    grep -Fq -- "$2" "$1" || fail "$3"
}

assert_not_contains() {
    if grep -Fq -- "$2" "$1"; then
        fail "$3"
    fi
}

new_volume() {
    docker volume create "$1" >/dev/null
}

run_detached() {
    # run_detached <name> <volume> [extra docker run args...]
    local name="$1" volume="$2"
    shift 2
    docker run -d --name "$name" -v "${volume}:/data/privacyidea" \
        -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
        -e PI_PEPPER="$PEPPER_VALUE" \
        -p 127.0.0.1::8080 "$@" "$IMAGE" >/dev/null
}

capture_logs() {
    docker logs "$1" >"${WORKDIR}/$1.log" 2>&1 || true
}

exit_code() {
    docker inspect -f '{{.State.ExitCode}}' "$1" 2>/dev/null || echo unknown
}

is_running() {
    [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || echo false)" = "true" ]
}

ready_code() {
    local name="$1" port
    port=$(docker port "$name" 8080 2>/dev/null | head -n 1 | sed 's/.*://')
    if [ -z "$port" ]; then
        printf ''
        return 0
    fi
    curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
        "http://127.0.0.1:${port}/healthz/readyz" 2>/dev/null || true
}

# Wait until the container serves readiness. Returns 0 when ready, 1 when it
# stopped or the bound elapsed without serving.
wait_ready() {
    local name="$1" attempt
    for attempt in $(seq 1 "$ATTEMPTS"); do
        if [ "$(ready_code "$name")" = "200" ]; then
            return 0
        fi
        if ! is_running "$name"; then
            return 1
        fi
        sleep "$INTERVAL"
    done
    return 1
}

# Wait until the container exits without ever serving readiness. Sets
# SERVED_READINESS=1 if a readiness probe ever succeeded. Returns 0 when the
# container exited, 1 when the bound elapsed first.
SERVED_READINESS=0
wait_refusal() {
    local name="$1" attempt
    SERVED_READINESS=0
    for attempt in $(seq 1 "$ATTEMPTS"); do
        if is_running "$name"; then
            if [ "$(ready_code "$name")" = "200" ]; then
                SERVED_READINESS=1
                return 2
            fi
        else
            return 0
        fi
        sleep "$INTERVAL"
    done
    return 1
}

# Generate a second valid encryption key inside the data volume, leaving the
# healthy key untouched. Observed on privacyidea:test (3.14.1): the file is
# mode 0400, owned by nobody, 96 bytes.
make_donor_key() {
    local volume="$1"
    docker run --rm -v "${volume}:/data/privacyidea" \
        -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
        -e PI_PEPPER="$PEPPER_VALUE" \
        -e PI_SKIP_BOOTSTRAP=true \
        -e PI_AUTO_UPDATE=false \
        -e PI_ENCFILE=/data/privacyidea/keys.donor/encfile \
        --entrypoint /bin/bash "$IMAGE" -c \
        'mkdir -p /data/privacyidea/keys.donor >/dev/null 2>&1 && . configure_privacyidea.sh >/dev/null 2>&1 && exec pi-manage setup create_enckey' \
        >/dev/null 2>&1
}

# Fingerprint of the stored canary value, or "absent". Never prints the value.
fingerprint_canary() {
    local volume="$1"
    docker run --rm -i -v "${volume}:/data/privacyidea" \
        --entrypoint /opt/privacyidea/bin/python "$IMAGE" - <<'PY'
import hashlib
import sqlite3

connection = sqlite3.connect("/data/privacyidea/privacyidea.db")
row = connection.execute(
    "SELECT Value FROM config WHERE Key = ?", ("__enckey_canary_v1",)
).fetchone()
print(hashlib.sha256(row[0].encode()).hexdigest() if row else "absent")
PY
}

delete_canary() {
    local volume="$1"
    docker run --rm -i -v "${volume}:/data/privacyidea" \
        --entrypoint /opt/privacyidea/bin/python "$IMAGE" - <<'PY'
import sqlite3

connection = sqlite3.connect("/data/privacyidea/privacyidea.db")
connection.execute("DELETE FROM config WHERE Key = ?", ("__enckey_canary_v1",))
connection.commit()
PY
}

# Run the canary directly against a prepared data volume, after regenerating
# the runtime configuration the entrypoint would have written.
run_canary_on_volume() {
    # run_canary_on_volume <volume> <subcommand> [extra docker run args...]
    local volume="$1" subcommand="$2"
    shift 2
    docker run --rm -v "${volume}:/data/privacyidea" \
        -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
        -e PI_PEPPER="$PEPPER_VALUE" \
        -e PI_SKIP_BOOTSTRAP=true \
        -e PI_AUTO_UPDATE=false \
        "$@" --entrypoint /bin/bash "$IMAGE" -c \
        ". configure_privacyidea.sh >/dev/null 2>&1 && exec /usr/local/bin/enckey-canary.py ${subcommand}"
}

# Preflight: the check runs against an image it does not build.
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "image $IMAGE not found; run make build" >&2
    exit 1
fi

VOL_DATA="${PREFIX}-data"
new_volume "$VOL_DATA"

# ---------------------------------------------------------------------------
scenario "a fresh start records the canary and serves readiness"
C_FRESH="${PREFIX}-fresh"
run_detached "$C_FRESH" "$VOL_DATA"
if ! wait_ready "$C_FRESH"; then
    fail "a fresh data volume did not become ready"
fi
capture_logs "$C_FRESH"
assert_contains "${WORKDIR}/$C_FRESH.log" \
    "[enckey-canary] Installed __enckey_canary_v1." \
    "the canary was not recorded on the first start"
assert_contains "${WORKDIR}/$C_FRESH.log" \
    "[enckey-canary] __enckey_canary_v1 verified." \
    "the recorded canary was not verified on the first start"
EXPORT_STATUS=0
docker exec "$C_FRESH" pi-manage config export \
    >"${WORKDIR}/export.json" 2>/dev/null || EXPORT_STATUS=$?
assert_status "$EXPORT_STATUS" 0 "pi-manage config export failed"
assert_not_contains "${WORKDIR}/export.json" "__enckey_canary_v1" \
    "config export contained the reserved canary key"

# ---------------------------------------------------------------------------
scenario "a swapped encryption key refuses startup"
make_donor_key "$VOL_DATA"
docker rm -f "$C_FRESH" >/dev/null 2>&1 || true
C_SWAP="${PREFIX}-swap"
run_detached "$C_SWAP" "$VOL_DATA" \
    -e PI_ENCFILE=/data/privacyidea/keys.donor/encfile
REFUSAL_STATUS=0
wait_refusal "$C_SWAP" || REFUSAL_STATUS=$?
assert_status "$SERVED_READINESS" 0 \
    "a container with a mismatched key served readiness"
assert_status "$REFUSAL_STATUS" 0 \
    "a container with a mismatched key did not refuse within the bound"
assert_status "$(exit_code "$C_SWAP")" 2 \
    "a container with a mismatched key did not exit with status 2"
capture_logs "$C_SWAP"
assert_contains "${WORKDIR}/$C_SWAP.log" "$MISMATCH_LINE" \
    "the refusal did not name the key/database mismatch"

# ---------------------------------------------------------------------------
scenario "a missing canary warns and the next start records it again"
delete_canary "$VOL_DATA"
VERIFY_STATUS=0
VERIFY_OUTPUT=$(run_canary_on_volume "$VOL_DATA" verify 2>&1) || VERIFY_STATUS=$?
assert_status "$VERIFY_STATUS" 1 "verify without a canary did not exit with status 1"
printf '%s\n' "$VERIFY_OUTPUT" >"${WORKDIR}/verify-missing.log"
assert_contains "${WORKDIR}/verify-missing.log" "$WARNING_LINE" \
    "verify without a canary did not warn that it is missing"
C_ADOPT="${PREFIX}-adopt"
run_detached "$C_ADOPT" "$VOL_DATA"
if ! wait_ready "$C_ADOPT"; then
    fail "a start over an existing database did not become ready after recording the canary"
fi
capture_logs "$C_ADOPT"
assert_contains "${WORKDIR}/$C_ADOPT.log" \
    "[enckey-canary] Installed __enckey_canary_v1." \
    "the canary was not recorded on the restart over an existing database"
docker rm -f "$C_ADOPT" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "an unreadable effective configuration refuses before any canary query"
BEFORE=$(fingerprint_canary "$VOL_DATA")
MISSING_STATUS=0
MISSING_OUTPUT=$(docker run --rm \
    -e PRIVACYIDEA_CONFIGFILE=/nonexistent/enckey-canary.cfg \
    --entrypoint /usr/local/bin/enckey-canary.py "$IMAGE" install 2>&1) || MISSING_STATUS=$?
assert_status "$MISSING_STATUS" 2 \
    "install with a missing configuration file did not exit with status 2"
[ "$MISSING_OUTPUT" = "$CONFIG_LINE" ] || \
    fail "install with a missing configuration file did not print only the fixed line"
VERIFY_CONFIG_STATUS=0
VERIFY_CONFIG_OUTPUT=$(docker run --rm \
    -e PRIVACYIDEA_CONFIGFILE=/nonexistent/enckey-canary.cfg \
    --entrypoint /usr/local/bin/enckey-canary.py "$IMAGE" verify 2>&1) || VERIFY_CONFIG_STATUS=$?
assert_status "$VERIFY_CONFIG_STATUS" 2 \
    "verify with a missing configuration file did not exit with status 2"
[ "$VERIFY_CONFIG_OUTPUT" = "$CONFIG_LINE" ] || \
    fail "verify with a missing configuration file did not print only the fixed line"
MODE000_STATUS=0
MODE000_OUTPUT=$(docker run --rm \
    -e PRIVACYIDEA_CONFIGFILE=/tmp/enckey-canary-mode000.cfg \
    --entrypoint /bin/bash "$IMAGE" -c \
    'printf "SECRET_KEY = \"x\"\n" > "$PRIVACYIDEA_CONFIGFILE" && chmod 000 "$PRIVACYIDEA_CONFIGFILE" && exec /usr/local/bin/enckey-canary.py verify' 2>&1) || MODE000_STATUS=$?
assert_status "$MODE000_STATUS" 2 \
    "verify with a mode-000 configuration file did not exit with status 2"
[ "$MODE000_OUTPUT" = "$CONFIG_LINE" ] || \
    fail "verify with a mode-000 configuration file did not print only the fixed line"
AFTER=$(fingerprint_canary "$VOL_DATA")
[ "$BEFORE" = "$AFTER" ] || \
    fail "an unreadable configuration changed the stored canary row"

# ---------------------------------------------------------------------------
scenario "an unreachable database refuses without leaking the URI"
VOL_CLOSED="${PREFIX}-closed"
new_volume "$VOL_CLOSED"
C_CLOSED="${PREFIX}-closed"
run_detached "$C_CLOSED" "$VOL_CLOSED" \
    -e SQLALCHEMY_DATABASE_URI="postgresql+psycopg2://canaryuser:canary-secret-value@canary-db.invalid:5432/pidb" \
    -e PI_SKIP_BOOTSTRAP=true \
    -e PI_AUTO_UPDATE=false
CLOSED_STATUS=0
wait_refusal "$C_CLOSED" || CLOSED_STATUS=$?
assert_status "$SERVED_READINESS" 0 \
    "a container with an unreachable database served readiness"
assert_status "$CLOSED_STATUS" 0 \
    "a container with an unreachable database did not refuse within the bound"
assert_status "$(exit_code "$C_CLOSED")" 2 \
    "a container with an unreachable database did not exit with status 2"
capture_logs "$C_CLOSED"
assert_contains "${WORKDIR}/$C_CLOSED.log" "$INSTALL_LINE" \
    "the refusal did not report that the canary could not be installed"
assert_not_contains "${WORKDIR}/$C_CLOSED.log" "canary-secret-value" \
    "the refusal output leaked the database password"
assert_not_contains "${WORKDIR}/$C_CLOSED.log" "canary-db.invalid" \
    "the refusal output leaked the database host"
assert_not_contains "${WORKDIR}/$C_CLOSED.log" "canaryuser" \
    "the refusal output leaked the database user"

# ---------------------------------------------------------------------------
scenario "a skipped bootstrap on an empty database refuses"
VOL_EMPTY="${PREFIX}-empty"
new_volume "$VOL_EMPTY"
C_EMPTY="${PREFIX}-empty"
run_detached "$C_EMPTY" "$VOL_EMPTY" \
    -e PI_SKIP_BOOTSTRAP=true \
    -e PI_AUTO_UPDATE=false
EMPTY_STATUS=0
wait_refusal "$C_EMPTY" || EMPTY_STATUS=$?
assert_status "$SERVED_READINESS" 0 \
    "a container with a skipped bootstrap on an empty database served readiness"
assert_status "$EMPTY_STATUS" 0 \
    "a container with a skipped bootstrap did not refuse within the bound"
assert_status "$(exit_code "$C_EMPTY")" 2 \
    "a container with a skipped bootstrap on an empty database did not exit with status 2"
capture_logs "$C_EMPTY"
assert_contains "${WORKDIR}/$C_EMPTY.log" "$INSTALL_LINE" \
    "the refusal did not report that the canary could not be installed"

# ---------------------------------------------------------------------------
scenario "an import that supplies the canary row is skipped"
BEFORE=$(fingerprint_canary "$VOL_DATA")
IMPORT_STATUS=0
docker run --rm -v "${VOL_DATA}:/data/privacyidea" \
    -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
    -e PI_PEPPER="$PEPPER_VALUE" \
    -e PI_SKIP_BOOTSTRAP=true \
    -e PI_AUTO_UPDATE=false \
    --entrypoint /bin/bash "$IMAGE" -c '
        . configure_privacyidea.sh >/dev/null 2>&1 || exit 1
        pi-manage config export > /tmp/enckey-canary-export.json 2>/dev/null || exit 1
        /opt/privacyidea/bin/python - <<'"'"'PY'"'"'
import json

with open("/tmp/enckey-canary-export.json") as handle:
    lines = handle.read().splitlines()
# privacyIDEA logs its startup warnings to stdout, ahead of the document.
document = json.loads("\n".join(lines[lines.index("{"):]))
document.setdefault("config", {})["__enckey_canary_v1"] = {
    "Value": "forged-canary-value",
    "Type": "",
    "Description": "forged",
}
with open("/tmp/enckey-canary-import.json", "w") as handle:
    json.dump(document, handle)
PY
        pi-manage config import -i /tmp/enckey-canary-import.json -t config >/dev/null 2>&1
    ' >/dev/null 2>&1 || IMPORT_STATUS=$?
assert_status "$IMPORT_STATUS" 0 "the configuration import failed"
AFTER=$(fingerprint_canary "$VOL_DATA")
[ "$BEFORE" = "$AFTER" ] || \
    fail "an import that supplied the reserved canary row replaced the stored canary"
VERIFY_STATUS=0
run_canary_on_volume "$VOL_DATA" verify >/dev/null 2>"${WORKDIR}/verify-after-import.log" \
    || VERIFY_STATUS=$?
assert_status "$VERIFY_STATUS" 0 \
    "verify failed after an import that supplied the reserved canary row"

# ---------------------------------------------------------------------------
scenario "the run removes every container and volume it created"
cleanup
if [ -n "$(docker ps -aq --filter "name=^${PREFIX}" 2>/dev/null || true)" ]; then
    fail "a container from this run is still present"
fi
if [ -n "$(docker volume ls -q --filter "name=^${PREFIX}" 2>/dev/null || true)" ]; then
    fail "a volume from this run is still present"
fi

echo "[PASS] all enckey canary scenarios passed in $(( $(date +%s) - STARTED_AT ))s"
