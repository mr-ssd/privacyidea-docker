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
# privacyidea:test, built with `make build IMAGE=privacyidea IMAGE_TAG=test`);
# the image is not built here. Every container and volume name carries this
# run's PID, a trap removes them on success, failure and interruption, waits
# are bounded by a 90 s wall clock, and readiness is probed on a loopback port
# that Docker assigns. Only the scenario name and the failed assertion are
# printed: key material, ciphertext, configuration paths and database URIs
# never reach the output.
set -eu

IMAGE="${IMAGE:-privacyidea:test}"
PREFIX="enckey-canary-$$"
WAIT_LIMIT=90
HELPER_TIMEOUT=180
DK_TIMEOUT=30

SECRET_KEY_VALUE="enckey-canary-test-secret"
PEPPER_VALUE="enckey-canary-test-pepper"

MISMATCH_LINE="[enckey-canary] ERROR: __enckey_canary_v1 verification failed."
VERIFY_FAILURE_LINE="[enckey-canary] ERROR: Could not verify __enckey_canary_v1. Check the configuration, database and encryption module. Refusing to start."
INSTALL_LINE="[enckey-canary] ERROR: Could not install __enckey_canary_v1. Check the configuration, database and encryption module. Refusing to start."
CONFIG_LINE="[enckey-canary] ERROR: Could not read the effective configuration file. Check the configuration. Refusing to start."
WARNING_LINE="[enckey-canary] WARNING: __enckey_canary_v1 is missing."
VERIFIED_LINE="[enckey-canary] __enckey_canary_v1 verified. The encryption key matches the database."
START_LINE="[PrivacyIDEA] Starting privacyIDEA."

WORKDIR=$(mktemp -d)
STARTED_AT=$(date +%s)
SCENARIO="harness"

# Every Docker call is time-limited so a stuck daemon or port probe cannot run
# past the harness contract's bounds.
dk() { timeout "$DK_TIMEOUT" docker "$@"; }

cleanup() {
    local ids
    if ids=$(dk ps -aq --filter "name=^${PREFIX}" 2>/dev/null); then
        if [ -n "$ids" ]; then
            # shellcheck disable=SC2086 # one id per word, on purpose
            dk rm -f $ids >/dev/null 2>&1 || true
        fi
    fi
    if ids=$(dk volume ls -q --filter "name=^${PREFIX}" 2>/dev/null); then
        if [ -n "$ids" ]; then
            # shellcheck disable=SC2086
            dk volume rm -f $ids >/dev/null 2>&1 || true
        fi
    fi
    rm -rf "$WORKDIR"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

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

assert_equals() {
    [ "$1" = "$2" ] || fail "$3"
}

assert_contains() {
    grep -Fq -- "$2" "$1" || fail "$3"
}

assert_not_contains() {
    if grep -Fq -- "$2" "$1"; then
        fail "$3"
    fi
}

assert_count() {
    local count
    count=$(grep -Fc -- "$2" "$1" 2>/dev/null || true)
    [ "$count" = "$3" ] || fail "$4 (expected $3 line(s), found ${count:-0})"
}

new_volume() {
    dk volume create "$1" >/dev/null
}

run_detached() {
    # run_detached <name> <volume> [extra docker run args...]
    local name="$1" volume="$2"
    shift 2
    dk run -d --name "$name" -v "${volume}:/data/privacyidea" \
        -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
        -e PI_PEPPER="$PEPPER_VALUE" \
        -p 127.0.0.1::8080 "$@" "$IMAGE" >/dev/null
}

capture_logs() {
    dk logs "$1" >"${WORKDIR}/$1.log" 2>&1 || true
}

exit_code() {
    dk inspect -f '{{.State.ExitCode}}' "$1" 2>/dev/null || echo unknown
}

is_running() {
    [ "$(dk inspect -f '{{.State.Running}}' "$1" 2>/dev/null || echo false)" = "true" ]
}

ready_code() {
    # ready_code <name> <remaining-seconds>
    local name="$1" remaining="$2" port curl_timeout
    port=$(dk port "$name" 8080 2>/dev/null | head -n 1 | sed 's/.*://') || true
    if [ -z "$port" ]; then
        printf ''
        return 0
    fi
    curl_timeout=3
    if [ "$remaining" -lt "$curl_timeout" ]; then
        curl_timeout="$remaining"
    fi
    if [ "$curl_timeout" -lt 1 ]; then
        curl_timeout=1
    fi
    curl -s -o /dev/null --max-time "$curl_timeout" -w '%{http_code}' \
        "http://127.0.0.1:${port}/healthz/readyz" 2>/dev/null || true
}

# Wait until the container serves readiness. Returns 0 when ready, 1 when the
# container stopped or the 90 s bound elapsed first. Every probe is capped by
# the time left, so a slow probe cannot accept readiness after the deadline.
wait_ready() {
    local name="$1" deadline remaining
    deadline=$(( $(date +%s) + WAIT_LIMIT ))
    while :; do
        remaining=$(( deadline - $(date +%s) ))
        if [ "$remaining" -lt 1 ]; then
            return 1
        fi
        if [ "$(ready_code "$name" "$remaining")" = "200" ]; then
            return 0
        fi
        if ! is_running "$name"; then
            return 1
        fi
        sleep 1
    done
}

# Wait until the container exits without ever serving readiness. Sets
# SERVED_READINESS=1 if a readiness probe ever succeeded. Returns 0 when the
# container exited, 1 when the bound elapsed first, 2 when readiness was served.
SERVED_READINESS=0
wait_refusal() {
    local name="$1" deadline remaining
    SERVED_READINESS=0
    deadline=$(( $(date +%s) + WAIT_LIMIT ))
    while :; do
        remaining=$(( deadline - $(date +%s) ))
        if [ "$remaining" -lt 1 ]; then
            return 1
        fi
        if is_running "$name"; then
            if [ "$(ready_code "$name" "$remaining")" = "200" ]; then
                SERVED_READINESS=1
                return 2
            fi
        else
            return 0
        fi
        sleep 1
    done
}

# Print a tail of the container's approved startup diagnostics only. Worker
# logs can print configuration paths, so raw log lines are never emitted.
diagnose_timeout() {
    local name="$1"
    echo "[diagnose] approved startup lines of $name:" >&2
    dk logs "$name" 2>&1 \
        | grep -E '^\[(PrivacyIDEA|enckey-canary|INFO|ERROR)\]' \
        | tail -n 20 >&2 || true
}

# Write a file into the data volume from this script's standard input.
write_volume_file() {
    # write_volume_file <volume> <path-on-volume>, content on stdin
    local volume="$1" path="$2"
    dk run --rm -i --name "${PREFIX}-helper-write" \
        -v "${volume}:/data/privacyidea" \
        --entrypoint /bin/bash "$IMAGE" -c 'cat > "$1"' _ "$path" \
        || fail "writing ${path} into the data volume failed"
}

read_volume_file() {
    local volume="$1" path="$2"
    dk run --rm --name "${PREFIX}-helper-read" \
        -v "${volume}:/data/privacyidea" \
        --entrypoint /bin/cat "$IMAGE" "$path"
}

remove_volume_file() {
    local volume="$1" path="$2"
    dk run --rm --name "${PREFIX}-helper-remove" \
        -v "${volume}:/data/privacyidea" \
        --entrypoint /bin/rm "$IMAGE" -f "$path" >/dev/null 2>&1 || true
}

# Generate a second valid encryption key inside the data volume, leaving the
# healthy key untouched. Observed on privacyidea:test (3.14.1): the file is
# mode 0400, owned by nobody, 96 bytes.
make_donor_key() {
    local volume="$1"
    timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-helper-donor" \
        -v "${volume}:/data/privacyidea" \
        -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
        -e PI_PEPPER="$PEPPER_VALUE" \
        -e PI_SKIP_BOOTSTRAP=true \
        -e PI_AUTO_UPDATE=false \
        -e PI_ENCFILE=/data/privacyidea/keys.donor/encfile \
        --entrypoint /bin/bash "$IMAGE" -c \
        'mkdir -p /data/privacyidea/keys.donor >/dev/null 2>&1 && . configure_privacyidea.sh >/dev/null 2>&1 && exec pi-manage setup create_enckey' \
        >/dev/null 2>&1 \
        || fail "generating the donor encryption key failed"
}

# Fingerprint of the whole reserved row, or "absent". Never prints a value.
fingerprint_canary() {
    local volume="$1"
    timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-helper-fingerprint" \
        -i -v "${volume}:/data/privacyidea" \
        --entrypoint /opt/privacyidea/bin/python "$IMAGE" - <<'PY'
import hashlib
import sqlite3

connection = sqlite3.connect("/data/privacyidea/privacyidea.db")
row = connection.execute(
    "SELECT Key, Value, Type, Description FROM config WHERE Key = ?",
    ("__enckey_canary_v1",),
).fetchone()
print(hashlib.sha256(repr(row).encode()).hexdigest() if row else "absent")
PY
}

delete_canary() {
    local volume="$1"
    timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-helper-delete" \
        -i -v "${volume}:/data/privacyidea" \
        --entrypoint /opt/privacyidea/bin/python "$IMAGE" - <<'PY'
import sqlite3

connection = sqlite3.connect("/data/privacyidea/privacyidea.db")
connection.execute("DELETE FROM config WHERE Key = ?", ("__enckey_canary_v1",))
connection.commit()
PY
}

set_database_mode() {
    local volume="$1" mode="$2"
    timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-helper-chmod" \
        -v "${volume}:/data/privacyidea" --entrypoint /bin/chmod \
        "$IMAGE" "$mode" /data/privacyidea/privacyidea.db \
        || fail "changing the database file mode failed"
}

# Run the canary directly against a prepared data volume, after regenerating
# the runtime configuration the entrypoint would have written.
run_canary_on_volume() {
    # run_canary_on_volume <volume> <subcommand> [extra docker run args...]
    local volume="$1" subcommand="$2"
    shift 2
    timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-helper-canary" \
        -v "${volume}:/data/privacyidea" \
        -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
        -e PI_PEPPER="$PEPPER_VALUE" \
        -e PI_SKIP_BOOTSTRAP=true \
        -e PI_AUTO_UPDATE=false \
        "$@" --entrypoint /bin/bash "$IMAGE" -c \
        ". configure_privacyidea.sh >/dev/null 2>&1 && exec /usr/local/bin/enckey-canary.py ${subcommand}"
}

# Run the canary directly with an explicit effective configuration path.
run_canary_with_config() {
    # run_canary_with_config <volume> <subcommand> <config-path> [mode000]
    local volume="$1" subcommand="$2" config_path="$3" mode="${4:-}"
    if [ "$mode" = "mode000" ]; then
        timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-helper-config" \
            -v "${volume}:/data/privacyidea" \
            -e PRIVACYIDEA_CONFIGFILE="$config_path" \
            --entrypoint /bin/bash "$IMAGE" -c \
            'printf "open(\"/nonexistent/secret\")\n" > "$PRIVACYIDEA_CONFIGFILE" && chmod 000 "$PRIVACYIDEA_CONFIGFILE" && exec /usr/local/bin/enckey-canary.py "$1"' _ "$subcommand"
    else
        timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-helper-config" \
            -v "${volume}:/data/privacyidea" \
            -e PRIVACYIDEA_CONFIGFILE="$config_path" \
            --entrypoint /usr/local/bin/enckey-canary.py "$IMAGE" "$subcommand"
    fi
}

# Preflight: the check runs against an image it does not build.
if ! dk image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "image $IMAGE not found; run make build IMAGE=privacyidea IMAGE_TAG=test" >&2
    exit 1
fi

VOL_DATA="${PREFIX}-data"
new_volume "$VOL_DATA"

# ---------------------------------------------------------------------------
scenario "a fresh start records the canary and serves readiness"
C_FRESH="${PREFIX}-fresh"
run_detached "$C_FRESH" "$VOL_DATA"
if ! wait_ready "$C_FRESH"; then
    diagnose_timeout "$C_FRESH"
    fail "a fresh data volume did not become ready"
fi
capture_logs "$C_FRESH"
assert_contains "${WORKDIR}/$C_FRESH.log" \
    "[enckey-canary] Installed __enckey_canary_v1." \
    "the canary was not recorded on the first start"
assert_contains "${WORKDIR}/$C_FRESH.log" \
    "$VERIFIED_LINE" \
    "the recorded canary was not verified on the first start"
EXPORT_STATUS=0
timeout "$HELPER_TIMEOUT" docker exec "$C_FRESH" pi-manage config export \
    >"${WORKDIR}/export.json" 2>/dev/null || EXPORT_STATUS=$?
assert_status "$EXPORT_STATUS" 0 "pi-manage config export failed"
assert_not_contains "${WORKDIR}/export.json" "__enckey_canary_v1" \
    "config export contained the reserved canary key"
dk rm -f "$C_FRESH" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "the effective configuration path matches the workers"
C_SLASH="${PREFIX}-slash"
run_detached "$C_SLASH" "$VOL_DATA" -e PI_CFG_FILE=/qa.cfg
if ! wait_ready "$C_SLASH"; then
    diagnose_timeout "$C_SLASH"
    fail "a slash-prefixed PI_CFG_FILE did not serve (the worker path concatenates the two values)"
fi
capture_logs "$C_SLASH"
assert_contains "${WORKDIR}/$C_SLASH.log" "$VERIFIED_LINE" \
    "a slash-prefixed PI_CFG_FILE was not verified"
dk rm -f "$C_SLASH" >/dev/null 2>&1 || true
C_CUSTOM="${PREFIX}-custom"
run_detached "$C_CUSTOM" "$VOL_DATA" \
    -e PI_CFG_DIR=/tmp \
    -e PI_CFG_FILE=enckey-canary-qa.cfg
if ! wait_ready "$C_CUSTOM"; then
    diagnose_timeout "$C_CUSTOM"
    fail "a non-default configuration directory did not become ready"
fi
capture_logs "$C_CUSTOM"
assert_contains "${WORKDIR}/$C_CUSTOM.log" "$VERIFIED_LINE" \
    "a non-default configuration directory was not verified"
dk rm -f "$C_CUSTOM" >/dev/null 2>&1 || true
{
    printf 'SQLALCHEMY_DATABASE_URI = "sqlite:////data/privacyidea/privacyidea.db"\n'
    printf 'SECRET_KEY = "%s"\n' "$SECRET_KEY_VALUE"
    printf 'PI_PEPPER = "%s"\n' "$PEPPER_VALUE"
    printf 'PI_ENCFILE = "/data/privacyidea/keys/encfile"\n'
} >"${WORKDIR}/qa-relative.cfg"
RELATIVE_STATUS=0
RELATIVE_OUTPUT=$(timeout "$HELPER_TIMEOUT" docker run --rm -i --user 0 \
    --name "${PREFIX}-helper-relative" \
    -v "${VOL_DATA}:/data/privacyidea" \
    -e PRIVACYIDEA_CONFIGFILE=qa-relative.cfg \
    --entrypoint /bin/bash "$IMAGE" -c \
    'package=$(/opt/privacyidea/bin/python -c "import privacyidea; print(privacyidea.__path__[0])") \
        && cat > "$package/qa-relative.cfg" \
        && exec /usr/local/bin/enckey-canary.py verify' \
    <"${WORKDIR}/qa-relative.cfg" 2>&1) || RELATIVE_STATUS=$?
assert_status "$RELATIVE_STATUS" 0 \
    "a relative PRIVACYIDEA_CONFIGFILE was not resolved against the application root"
assert_equals "$RELATIVE_OUTPUT" "$VERIFIED_LINE" \
    "a relative PRIVACYIDEA_CONFIGFILE did not print the verified line"
EMPTY_STATUS=0
EMPTY_OUTPUT=$(timeout "$HELPER_TIMEOUT" docker run --rm \
    --name "${PREFIX}-helper-empty" \
    -v "${VOL_DATA}:/data/privacyidea" \
    -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
    -e PI_PEPPER="$PEPPER_VALUE" \
    -e PI_SKIP_BOOTSTRAP=true \
    -e PI_AUTO_UPDATE=false \
    --entrypoint /bin/bash "$IMAGE" -c \
    '. configure_privacyidea.sh >/dev/null 2>&1 && exec env PI_CFG_DIR=/etc/privacyidea PI_CFG_FILE= /usr/local/bin/enckey-canary.py verify' 2>&1) \
    || EMPTY_STATUS=$?
assert_status "$EMPTY_STATUS" 2 \
    "an explicitly empty PI_CFG_FILE did not refuse (empty values must not select the default)"
assert_equals "$EMPTY_OUTPUT" "$CONFIG_LINE" \
    "an explicitly empty PI_CFG_FILE did not print only the fixed configuration line"

# ---------------------------------------------------------------------------
scenario "repeat install and a donor-key restart leave the stored row unchanged"
BEFORE=$(fingerprint_canary "$VOL_DATA") || fail "reading the canary fingerprint failed"
[ "$BEFORE" != "absent" ] || fail "the first start recorded no canary row"
REPEAT_STATUS=0
REPEAT_OUTPUT=$(run_canary_on_volume "$VOL_DATA" install 2>&1) || REPEAT_STATUS=$?
assert_status "$REPEAT_STATUS" 0 "a repeat install did not exit with status 0"
printf '%s\n' "$REPEAT_OUTPUT" >"${WORKDIR}/repeat-install.log"
assert_contains "${WORKDIR}/repeat-install.log" \
    "__enckey_canary_v1 already exists." \
    "a repeat install did not report the existing canary"
AFTER_REPEAT=$(fingerprint_canary "$VOL_DATA") || fail "reading the canary fingerprint failed"
assert_equals "$AFTER_REPEAT" "$BEFORE" "a repeat install changed the stored canary row"
make_donor_key "$VOL_DATA"
C_SWAP="${PREFIX}-swap"
run_detached "$C_SWAP" "$VOL_DATA" \
    -e PI_ENCFILE=/data/privacyidea/keys.donor/encfile
REFUSAL_STATUS=0
wait_refusal "$C_SWAP" || REFUSAL_STATUS=$?
if [ "$REFUSAL_STATUS" -ne 0 ] || [ "$SERVED_READINESS" -ne 0 ]; then
    diagnose_timeout "$C_SWAP"
fi
assert_status "$SERVED_READINESS" 0 \
    "a container with a mismatched key served readiness"
assert_status "$REFUSAL_STATUS" 0 \
    "a container with a mismatched key did not refuse within the bound"
assert_status "$(exit_code "$C_SWAP")" 2 \
    "a container with a mismatched key did not exit with status 2"
capture_logs "$C_SWAP"
assert_contains "${WORKDIR}/$C_SWAP.log" "$MISMATCH_LINE" \
    "the refusal did not name the key/database mismatch"
AFTER_DONOR=$(fingerprint_canary "$VOL_DATA") || fail "reading the canary fingerprint failed"
assert_equals "$AFTER_DONOR" "$BEFORE" "the donor-key start changed the stored canary row"
dk rm -f "$C_SWAP" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "the configuration file is evaluated once per command"
write_volume_file "$VOL_DATA" /data/privacyidea/eval-count.cfg <<EOF
SQLALCHEMY_DATABASE_URI = "sqlite:////data/privacyidea/privacyidea.db"
SECRET_KEY = "$SECRET_KEY_VALUE"
PI_PEPPER = "$PEPPER_VALUE"
PI_ENCFILE = "/data/privacyidea/keys/encfile"
import os
_counter = "/data/privacyidea/eval-count"
_count = 0
if os.path.exists(_counter):
    _count = int(open(_counter).read() or 0)
_count += 1
open(_counter, "w").write(str(_count))
if _count > 1:
    open("/nonexistent/repeat-evaluation").read()
EOF
for subcommand in install verify; do
    remove_volume_file "$VOL_DATA" /data/privacyidea/eval-count
    EVAL_STATUS=0
    timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-helper-eval" \
        -v "${VOL_DATA}:/data/privacyidea" \
        -e PRIVACYIDEA_CONFIGFILE=/data/privacyidea/eval-count.cfg \
        --entrypoint /usr/local/bin/enckey-canary.py "$IMAGE" "$subcommand" \
        >/dev/null 2>&1 || EVAL_STATUS=$?
    assert_status "$EVAL_STATUS" 0 \
        "$subcommand with a configuration that fails on a second evaluation did not exit with status 0"
    EVAL_COUNT=$(read_volume_file "$VOL_DATA" /data/privacyidea/eval-count) \
        || fail "reading the configuration evaluation count failed"
    assert_equals "$EVAL_COUNT" "1" \
        "$subcommand did not evaluate the configuration exactly once"
done
remove_volume_file "$VOL_DATA" /data/privacyidea/eval-count
remove_volume_file "$VOL_DATA" /data/privacyidea/eval-count.cfg

# ---------------------------------------------------------------------------
scenario "a missing canary warns through the entrypoint and the next start records it"
{
    cat <<'PY'
import sqlite3

try:
    _connection = sqlite3.connect("/data/privacyidea/privacyidea.db")
    _connection.execute(
        "DELETE FROM config WHERE Key = ?", ("__enckey_canary_v1",)
    )
    _connection.commit()
    _connection.close()
except sqlite3.Error:
    pass
PY
    printf 'SQLALCHEMY_DATABASE_URI = "sqlite:////data/privacyidea/privacyidea.db"\n'
    printf 'SECRET_KEY = "%s"\n' "$SECRET_KEY_VALUE"
    printf 'PI_PEPPER = "%s"\n' "$PEPPER_VALUE"
    printf 'PI_ENCFILE = "/data/privacyidea/keys/encfile"\n'
} | write_volume_file "$VOL_DATA" /data/privacyidea/warn-serve.cfg
delete_canary "$VOL_DATA" || fail "deleting the canary row failed"
C_WARN="${PREFIX}-warn"
run_detached "$C_WARN" "$VOL_DATA" \
    -e PRIVACYIDEA_CONFIGFILE=/data/privacyidea/warn-serve.cfg
if ! wait_ready "$C_WARN"; then
    diagnose_timeout "$C_WARN"
    fail "a start whose canary disappears before verify did not warn and serve"
fi
capture_logs "$C_WARN"
assert_count "${WORKDIR}/$C_WARN.log" \
    "[enckey-canary] Installed __enckey_canary_v1." 1 \
    "the warn-and-serve start did not install exactly one canary"
assert_count "${WORKDIR}/$C_WARN.log" "$WARNING_LINE" 1 \
    "the entrypoint's status-1 branch did not log exactly one warning"
dk rm -f "$C_WARN" >/dev/null 2>&1 || true
C_ADOPT="${PREFIX}-adopt"
run_detached "$C_ADOPT" "$VOL_DATA"
if ! wait_ready "$C_ADOPT"; then
    diagnose_timeout "$C_ADOPT"
    fail "a start over an existing database did not become ready after recording the canary"
fi
capture_logs "$C_ADOPT"
assert_contains "${WORKDIR}/$C_ADOPT.log" \
    "[enckey-canary] Installed __enckey_canary_v1." \
    "the canary was not recorded on the restart over an existing database"
[ "$(fingerprint_canary "$VOL_DATA")" != "absent" ] \
    || fail "the next start after a missing canary recorded no row"
dk rm -f "$C_ADOPT" >/dev/null 2>&1 || true
remove_volume_file "$VOL_DATA" /data/privacyidea/warn-serve.cfg

# ---------------------------------------------------------------------------
scenario "an unreadable or unloadable configuration refuses before any canary query"
write_volume_file "$VOL_DATA" /data/privacyidea/broken.cfg <<'PY'
open("/nonexistent/secret")
PY
BEFORE=$(fingerprint_canary "$VOL_DATA") || fail "reading the canary fingerprint failed"
# With the database file unreadable, reaching the factory or a canary query
# would produce the database failure line instead of the fixed configuration
# line, so the exact line is the sentinel that neither was reached.
set_database_mode "$VOL_DATA" 000
for subcommand in install verify; do
    CONFIG_STATUS=0
    CONFIG_OUTPUT=$(run_canary_with_config "$VOL_DATA" "$subcommand" \
        /nonexistent/enckey-canary.cfg 2>&1) || CONFIG_STATUS=$?
    assert_status "$CONFIG_STATUS" 2 \
        "a missing configuration file did not make $subcommand exit with status 2"
    assert_equals "$CONFIG_OUTPUT" "$CONFIG_LINE" \
        "$subcommand with a missing configuration file did not print only the fixed line"
    MODE_STATUS=0
    MODE_OUTPUT=$(run_canary_with_config "$VOL_DATA" "$subcommand" \
        /tmp/enckey-canary-mode000.cfg mode000 2>&1) || MODE_STATUS=$?
    assert_status "$MODE_STATUS" 2 \
        "a mode-000 configuration file did not make $subcommand exit with status 2"
    assert_equals "$MODE_OUTPUT" "$CONFIG_LINE" \
        "$subcommand with a mode-000 configuration file did not print only the fixed line"
    BROKEN_STATUS=0
    BROKEN_OUTPUT=$(timeout "$HELPER_TIMEOUT" docker run --rm \
        --name "${PREFIX}-helper-broken-run" \
        -v "${VOL_DATA}:/data/privacyidea" \
        -e PRIVACYIDEA_CONFIGFILE=/data/privacyidea/broken.cfg \
        --entrypoint /usr/local/bin/enckey-canary.py "$IMAGE" "$subcommand" 2>&1) \
        || BROKEN_STATUS=$?
    assert_status "$BROKEN_STATUS" 2 \
        "a readable configuration that raises did not make $subcommand exit with status 2"
    assert_equals "$BROKEN_OUTPUT" "$CONFIG_LINE" \
        "$subcommand with a readable configuration that raises did not print only the fixed line"
done
set_database_mode "$VOL_DATA" 644
assert_equals "$(fingerprint_canary "$VOL_DATA")" "$BEFORE" \
    "an unreadable configuration changed the stored canary row"
C_BROKEN="${PREFIX}-broken"
run_detached "$C_BROKEN" "$VOL_DATA" \
    -e PRIVACYIDEA_CONFIGFILE=/data/privacyidea/broken.cfg
BROKEN_CONTAINER_STATUS=0
wait_refusal "$C_BROKEN" || BROKEN_CONTAINER_STATUS=$?
if [ "$BROKEN_CONTAINER_STATUS" -ne 0 ] || [ "$SERVED_READINESS" -ne 0 ]; then
    diagnose_timeout "$C_BROKEN"
fi
assert_status "$SERVED_READINESS" 0 \
    "a container with an unloadable configuration served readiness"
assert_status "$BROKEN_CONTAINER_STATUS" 0 \
    "a container with an unloadable configuration did not refuse within the bound"
assert_status "$(exit_code "$C_BROKEN")" 2 \
    "a container with an unloadable configuration did not exit with status 2"
capture_logs "$C_BROKEN"
assert_contains "${WORKDIR}/$C_BROKEN.log" "$CONFIG_LINE" \
    "the unloadable-configuration refusal did not print the fixed line"
assert_not_contains "${WORKDIR}/$C_BROKEN.log" "$START_LINE" \
    "a container with an unloadable configuration reached gunicorn"
dk rm -f "$C_BROKEN" >/dev/null 2>&1 || true
write_volume_file "$VOL_DATA" /data/privacyidea/sentinel.cfg <<EOF
SQLALCHEMY_DATABASE_URI = "sqlite:////data/privacyidea/privacyidea.db"
SECRET_KEY = "$SECRET_KEY_VALUE"
PI_PEPPER = "$PEPPER_VALUE"
PI_ENCFILE = "/data/privacyidea/keys/encfile"
print("CANARY-SENTINEL-OUT")
import subprocess
subprocess.run(["sh", "-c", "echo CANARY-SENTINEL-ERR >&2"])
EOF
SENTINEL_STATUS=0
SENTINEL_OUTPUT=$(timeout "$HELPER_TIMEOUT" docker run --rm \
    --name "${PREFIX}-helper-sentinel" \
    -v "${VOL_DATA}:/data/privacyidea" \
    -e PRIVACYIDEA_CONFIGFILE=/data/privacyidea/sentinel.cfg \
    --entrypoint /usr/local/bin/enckey-canary.py "$IMAGE" verify 2>&1) \
    || SENTINEL_STATUS=$?
assert_status "$SENTINEL_STATUS" 0 \
    "verify with a configuration that writes to stdout and stderr did not exit with status 0"
assert_equals "$SENTINEL_OUTPUT" "$VERIFIED_LINE" \
    "configuration output escaped the canary's descriptor redirection"
remove_volume_file "$VOL_DATA" /data/privacyidea/sentinel.cfg
remove_volume_file "$VOL_DATA" /data/privacyidea/broken.cfg

# ---------------------------------------------------------------------------
scenario "an encryption key the module cannot read refuses startup"
delete_canary "$VOL_DATA" || fail "deleting the canary row failed"
HSM_INSTALL_STATUS=0
HSM_INSTALL_OUTPUT=$(run_canary_on_volume "$VOL_DATA" install \
    -e PI_ENCFILE=/nonexistent/encfile 2>&1) || HSM_INSTALL_STATUS=$?
assert_status "$HSM_INSTALL_STATUS" 2 \
    "install with an unreadable encryption key did not exit with status 2"
assert_equals "$HSM_INSTALL_OUTPUT" "$INSTALL_LINE" \
    "install with an unreadable encryption key did not print exactly the fixed install line"
assert_equals "$(fingerprint_canary "$VOL_DATA")" "absent" \
    "install with an unreadable encryption key wrote a canary row"
HSM_RESTORE_STATUS=0
run_canary_on_volume "$VOL_DATA" install >/dev/null 2>&1 || HSM_RESTORE_STATUS=$?
assert_status "$HSM_RESTORE_STATUS" 0 "restoring the canary after the HSM failure failed"
C_HSM="${PREFIX}-hsm"
run_detached "$C_HSM" "$VOL_DATA" -e PI_ENCFILE=/nonexistent/encfile
HSM_STATUS=0
wait_refusal "$C_HSM" || HSM_STATUS=$?
if [ "$HSM_STATUS" -ne 0 ] || [ "$SERVED_READINESS" -ne 0 ]; then
    diagnose_timeout "$C_HSM"
fi
assert_status "$SERVED_READINESS" 0 \
    "a container with an unreadable encryption key served readiness"
assert_status "$HSM_STATUS" 0 \
    "a container with an unreadable encryption key did not refuse within the bound"
assert_status "$(exit_code "$C_HSM")" 2 \
    "a container with an unreadable encryption key did not exit with status 2"
capture_logs "$C_HSM"
assert_contains "${WORKDIR}/$C_HSM.log" "$VERIFY_FAILURE_LINE" \
    "the encryption-module refusal did not report that verification could not complete"
assert_not_contains "${WORKDIR}/$C_HSM.log" "$START_LINE" \
    "a container with an unreadable encryption key reached gunicorn"
assert_not_contains "${WORKDIR}/$C_HSM.log" "Traceback" \
    "the encryption-module refusal printed a traceback"
assert_not_contains "${WORKDIR}/$C_HSM.log" "/nonexistent/encfile" \
    "the encryption-module refusal printed the key path"
assert_not_contains "${WORKDIR}/$C_HSM.log" "PRIVACYIDEA_ENCKEY_CANARY_V1" \
    "the encryption-module refusal printed the canary plaintext"
dk rm -f "$C_HSM" >/dev/null 2>&1 || true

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
if [ "$CLOSED_STATUS" -ne 0 ] || [ "$SERVED_READINESS" -ne 0 ]; then
    diagnose_timeout "$C_CLOSED"
fi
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
EMPTY_DB_STATUS=0
wait_refusal "$C_EMPTY" || EMPTY_DB_STATUS=$?
if [ "$EMPTY_DB_STATUS" -ne 0 ] || [ "$SERVED_READINESS" -ne 0 ]; then
    diagnose_timeout "$C_EMPTY"
fi
assert_status "$SERVED_READINESS" 0 \
    "a container with a skipped bootstrap on an empty database served readiness"
assert_status "$EMPTY_DB_STATUS" 0 \
    "a container with a skipped bootstrap did not refuse within the bound"
assert_status "$(exit_code "$C_EMPTY")" 2 \
    "a container with a skipped bootstrap on an empty database did not exit with status 2"
capture_logs "$C_EMPTY"
assert_contains "${WORKDIR}/$C_EMPTY.log" "$INSTALL_LINE" \
    "the refusal did not report that the canary could not be installed"

# ---------------------------------------------------------------------------
scenario "an import that supplies the canary row is skipped"
BEFORE=$(fingerprint_canary "$VOL_DATA") || fail "reading the canary fingerprint failed"
IMPORT_STATUS=0
timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-helper-import" \
    -v "${VOL_DATA}:/data/privacyidea" \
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
AFTER=$(fingerprint_canary "$VOL_DATA") || fail "reading the canary fingerprint failed"
assert_equals "$AFTER" "$BEFORE" \
    "an import that supplied the reserved canary row replaced the stored canary"
VERIFY_STATUS=0
run_canary_on_volume "$VOL_DATA" verify >/dev/null 2>"${WORKDIR}/verify-after-import.log" \
    || VERIFY_STATUS=$?
assert_status "$VERIFY_STATUS" 0 \
    "verify failed after an import that supplied the reserved canary row"

# ---------------------------------------------------------------------------
scenario "the run removes every container and volume it created"
cleanup
remaining_containers=$(dk ps -aq --filter "name=^${PREFIX}") \
    || fail "listing the run's containers failed"
[ -z "$remaining_containers" ] || fail "a container from this run is still present"
remaining_volumes=$(dk volume ls -q --filter "name=^${PREFIX}") \
    || fail "listing the run's volumes failed"
[ -z "$remaining_volumes" ] || fail "a volume from this run is still present"

echo "[PASS] all enckey canary scenarios passed in $(( $(date +%s) - STARTED_AT ))s"
