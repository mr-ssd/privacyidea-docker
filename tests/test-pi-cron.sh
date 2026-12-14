#!/bin/bash
# Runtime evidence for the pi-cron maintenance scheduler contract.
#
# The scheduler role must start on a bootstrapped volume and stay up, refuse a
# second instance without running a task, take over after the holder stops,
# stop a task that exceeds PI_CRON_TASK_TIMEOUT, let a task finish inside the
# stop grace period, identify a task killed by grace expiry, refuse to run
# before the database is ready, refuse broken configuration/secret inputs, and
# rotate the audit table exactly as configured.
#
# Usage: IMAGE=privacyidea:test bash tests/test-pi-cron.sh
#
# Requires a Docker daemon and an already-built image (default
# privacyidea:test, built with `make build IMAGE=privacyidea IMAGE_TAG=test`);
# the image is not built here. Every container and volume name carries this
# run's PID, a trap removes them on success, failure and interruption, and all
# waits are bounded. Only the scenario name and the failed assertion are
# printed: secret values, synthetic markers, key paths and database URIs never
# reach the output.
set -eu

IMAGE="${IMAGE:-privacyidea:test}"
PREFIX="pi-cron-$$"
DK_TIMEOUT=60
HELPER_TIMEOUT=180
MINUTE_LIMIT=100
TASK_SETTLE=30

SECRET_KEY_VALUE="pi-cron-test-secret-key"
PEPPER_VALUE="pi-cron-test-pepper"
SECRET_MARKER="SYNTHETIC-SECRET-MARKER"
PEPPER_MARKER="SYNTHETIC-PEPPER-MARKER"
URI_PASSWORD_MARKER="pi-cron-uri-secret-marker"

DEFAULT_START_LINE="[pi-cron] start timezone=UTC periodic=enabled/every-minute challenge=enabled/hourly audit=enabled/daily@02:00Z remembered-device=enabled/daily@03:00Z authcache=enabled/daily@03:00Z metrics=enabled/daily@03:00Z ip-block=enabled/daily@03:00Z user-lock=enabled/daily@03:00Z authlog=disabled/daily@03:00Z"
REFUSAL_CONTENTION="[pi-cron] refused: another instance holds the scheduler role"
REFUSAL_CONFIG="[pi-cron] refused: configuration or required secret unavailable"
REFUSAL_SCHEMA="[pi-cron] refused: privacyIDEA schema missing"
REFUSAL_UNAVAILABLE="[pi-cron] refused: database unavailable"
REFUSAL_MARKER="[pi-cron] refused: web bootstrap incomplete"
AUDIT_REFUSAL="[pi-cron] audit refused: invalid rotation arguments"
STOPPING_LINE="[pi-cron] stopping: task=periodic unfinished; waiting for completion"

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

WORKDIR=$(mktemp -d)
chmod 755 "$WORKDIR"
STARTED_AT=$(date +%s)
SCENARIO="harness"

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

logs_file() {
    printf '%s/%s.log' "$WORKDIR" "$1"
}

capture_logs() {
    dk logs "$1" >"$(logs_file "$1")" 2>&1 || true
}

new_volume() {
    dk volume create "$1" >/dev/null
}

remove_volume_file() {
    dk run --rm --name "${PREFIX}-helper-remove" -v "$1:/data/privacyidea" \
        --entrypoint /bin/rm "$IMAGE" -f "$2" >/dev/null 2>&1 || true
}

touch_volume_file() {
    dk run --rm --name "${PREFIX}-helper-touch" -v "$1:/data/privacyidea" \
        --entrypoint /bin/touch "$IMAGE" "$2" >/dev/null 2>&1 \
        || fail "creating ${2} in the data volume failed"
}

# The web role performs the first bootstrap; the scheduler itself never does.
bootstrap_volume() {
    local volume="$1" name="${PREFIX}-web" deadline
    shift
    dk run -d --name "$name" -v "${volume}:/data/privacyidea" \
        -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
        -e PI_PEPPER="$PEPPER_VALUE" "$@" "$IMAGE" >/dev/null \
        || fail "starting the web role to bootstrap the volume failed"
    deadline=$(( $(date +%s) + 120 ))
    while :; do
        if dk exec "$name" test -f /data/privacyidea/.privacyidea_initialized >/dev/null 2>&1; then
            break
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            fail "the web role did not complete its bootstrap within 120s"
        fi
        if ! is_running "$name"; then
            fail "the web role exited before completing its bootstrap"
        fi
        sleep 1
    done
    dk stop --time 30 "$name" >/dev/null 2>&1 || true
    dk rm -f "$name" >/dev/null 2>&1 || true
}

run_scheduler() {
    # run_scheduler <name> <volume> [extra docker run args...]
    local name="$1" volume="$2"
    shift 2
    dk run -d --name "$name" --hostname pi-cron -v "${volume}:/data/privacyidea" \
        -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
        -e PI_PEPPER="$PEPPER_VALUE" \
        -e PI_CRON_MODE=true "$@" "$IMAGE" >/dev/null \
        || fail "starting the scheduler failed"
}

run_scheduler_foreground() {
    # Prints nothing; the caller captures stdout/stderr.
    local name="$1" volume="$2"
    shift 2
    timeout "$HELPER_TIMEOUT" docker run --rm --name "$name" --hostname pi-cron \
        -v "${volume}:/data/privacyidea" \
        -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
        -e PI_PEPPER="$PEPPER_VALUE" \
        -e PI_CRON_MODE=true "$@" "$IMAGE"
}

is_running() {
    [ "$(dk inspect -f '{{.State.Running}}' "$1" 2>/dev/null || echo false)" = "true" ]
}

exit_code() {
    dk inspect -f '{{.State.ExitCode}}' "$1" 2>/dev/null || echo unknown
}

wait_exit() {
    local name="$1" limit="$2" deadline
    deadline=$(( $(date +%s) + limit ))
    while is_running "$name"; do
        if [ "$(date +%s)" -ge "$deadline" ]; then
            return 1
        fi
        sleep 0.5
    done
    return 0
}

wait_log() {
    # wait_log <name> <pattern> <seconds>
    local limit="$3"
    local deadline=$(( $(date +%s) + limit ))
    while :; do
        if dk logs "$1" 2>&1 | grep -Fq -- "$2"; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            return 1
        fi
        sleep 0.5
    done
}

wait_log_count() {
    # wait_log_count <name> <pattern> <minimum> <seconds>
    local minimum="$3" limit="$4"
    local deadline=$(( $(date +%s) + limit ))
    local count
    while :; do
        count=$(dk logs "$1" 2>&1 | grep -Fc -- "$2" 2>/dev/null || true)
        if [ "${count:-0}" -ge "$minimum" ]; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            return 1
        fi
        sleep 0.5
    done
}

wait_task_in_flight() {
    # wait_task_in_flight <name> <seconds>: a periodic task is running now.
    local limit="$2"
    local deadline=$(( $(date +%s) + limit ))
    while :; do
        if dk top "$1" 2>/dev/null | grep -q 'privacyidea-cron'; then
            return 0
        fi
        if [ "$(date +%s)" -ge "$deadline" ]; then
            return 1
        fi
        sleep 0.2
    done
}

stop_while_task_runs() {
    # Catch a periodic task in flight and stop the container during it. The
    # task lasts a few seconds, so a slow detection can let it finish first and
    # the scheduler would take its idle branch; retry the next minute instead.
    local name="$1" volume="$2" grace="$3" attempt
    for attempt in 1 2 3; do
        dk rm -f "$name" >/dev/null 2>&1 || true
        run_scheduler "$name" "$volume"
        if wait_task_in_flight "$name" "$MINUTE_LIMIT"; then
            dk stop --time "$grace" "$name" >/dev/null 2>&1 || true
            capture_logs "$name"
            if grep -Fq "$STOPPING_LINE" "$(logs_file "$name")"; then
                return 0
            fi
        fi
    done
    return 1
}

assert_no_secret_leak() {
    local file="$1"
    assert_not_contains "$file" "$SECRET_KEY_VALUE" "the output leaked the secret key"
    assert_not_contains "$file" "$PEPPER_VALUE" "the output leaked the pepper"
    assert_not_contains "$file" "$URI_PASSWORD_MARKER" "the output leaked the database password"
    assert_not_contains "$file" "$SECRET_MARKER" "the output leaked a synthetic secret marker"
    assert_not_contains "$file" "$PEPPER_MARKER" "the output leaked a synthetic pepper marker"
}

# Audit-table helpers. The scheduler's own rows_deleted line is asserted; the
# raw pi-manage output is never required by this check.
seed_audit_watermark() {
    local volume="$1" count="${2:-12}"
    timeout "$HELPER_TIMEOUT" docker run --rm -i --name "${PREFIX}-helper-seed" \
        -v "${volume}:/data/privacyidea" \
        --entrypoint /opt/privacyidea/bin/python "$IMAGE" - "$count" <<'PY'
import datetime
import sqlite3
import sys

count = int(sys.argv[1])
connection = sqlite3.connect("/data/privacyidea/privacyidea.db")
now = datetime.datetime.now(datetime.timezone.utc)
for index in range(count, 0, -1):
    connection.execute(
        "INSERT INTO pidea_audit (date, action, success) VALUES (?, ?, ?)",
        ((now - datetime.timedelta(days=index)).strftime("%Y-%m-%d %H:%M:%S"),
         "PI_CRON_PROBE", 1),
    )
connection.commit()
PY
}

seed_audit_age() {
    local volume="$1"
    timeout "$HELPER_TIMEOUT" docker run --rm -i --name "${PREFIX}-helper-seed-age" \
        -v "${volume}:/data/privacyidea" \
        --entrypoint /opt/privacyidea/bin/python "$IMAGE" - <<'PY'
import datetime
import sqlite3

connection = sqlite3.connect("/data/privacyidea/privacyidea.db")
now = datetime.datetime.now(datetime.timezone.utc)
for days in (10, 9, 8):
    connection.execute(
        "INSERT INTO pidea_audit (date, action, success) VALUES (?, ?, ?)",
        ((now - datetime.timedelta(days=days)).strftime("%Y-%m-%d %H:%M:%S"),
         "PI_CRON_PROBE_OLD", 1),
    )
for days in (1, 1, 1, 1, 2, 2, 2, 2, 2):
    connection.execute(
        "INSERT INTO pidea_audit (date, action, success) VALUES (?, ?, ?)",
        ((now - datetime.timedelta(days=days)).strftime("%Y-%m-%d %H:%M:%S"),
         "PI_CRON_PROBE_YOUNG", 1),
    )
connection.commit()
PY
}

reset_audit() {
    local volume="$1"
    timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-helper-reset" \
        -v "${volume}:/data/privacyidea" \
        --entrypoint /opt/privacyidea/bin/python "$IMAGE" -c \
        "import sqlite3;c=sqlite3.connect('/data/privacyidea/privacyidea.db');c.execute('DELETE FROM pidea_audit');c.commit()"
}

audit_rows() {
    local volume="$1"
    timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-helper-count" \
        -v "${volume}:/data/privacyidea" \
        --entrypoint /opt/privacyidea/bin/python "$IMAGE" -c \
        "import sqlite3;c=sqlite3.connect('/data/privacyidea/privacyidea.db');print(c.execute('SELECT count(*) FROM pidea_audit').fetchone()[0])"
}

seed_periodic_task() {
    local volume="$1" name="$2"
    timeout "$HELPER_TIMEOUT" docker run --rm -i --name "${PREFIX}-helper-ptask" \
        -v "${volume}:/data/privacyidea" \
        --entrypoint /opt/privacyidea/bin/python "$IMAGE" - "$name" <<'PY'
import datetime
import sqlite3
import sys

name = sys.argv[1]
connection = sqlite3.connect("/data/privacyidea/privacyidea.db")
now = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=5)
cursor = connection.execute(
    "INSERT INTO periodictask (name, active, retry_if_failed, interval, nodes, taskmodule, ordering, last_update)"
    " VALUES (?, 1, 0, '* * * * *', 'pi-cron', 'eventcounter', 0, ?)",
    (name, now.strftime("%Y-%m-%d %H:%M:%S")),
)
task_id = cursor.lastrowid
for key, value in (("event_counter", "pi_cron_probe"), ("stats_key", "pi_cron_probe")):
    connection.execute(
        "INSERT INTO periodictaskoption (periodictask_id, key, value) VALUES (?, ?, ?)",
        (task_id, key, value),
    )
connection.commit()
PY
}

last_run_count() {
    local volume="$1"
    timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-helper-lastrun" \
        -v "${volume}:/data/privacyidea" \
        --entrypoint /opt/privacyidea/bin/python "$IMAGE" -c \
        "import sqlite3;c=sqlite3.connect('/data/privacyidea/privacyidea.db');print(c.execute(\"SELECT count(*) FROM periodictasklastrun WHERE node='pi-cron'\").fetchone()[0])"
}

# Preflight: the check runs against an image it does not build.
if ! dk image inspect "$IMAGE" >/dev/null 2>&1; then
    echo "image $IMAGE not found; run make build IMAGE=privacyidea IMAGE_TAG=test" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
scenario "the scheduler mechanism self-checks"
SELF_STATUS=0
dk run --rm -i --name "${PREFIX}-self" \
    -v "${repo_root}/rootfs/usr/local/bin/pi-cron.py:/pi-cron.py:ro" \
    --entrypoint /opt/privacyidea/bin/python "$IMAGE" - <<'PY' || SELF_STATUS=$?
import contextlib
import importlib.util
import io
import json
import os
import tempfile
import time
from datetime import datetime, timezone

spec = importlib.util.spec_from_file_location("pi_cron", "/pi-cron.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

# A tick with three tasks due at the same instant must run all three exactly
# once, not drop the ones that lost the tie.
now = datetime(2026, 1, 1, 3, 0, 0, tzinfo=timezone.utc)
tasks = [
    module.Task("periodic", True, module.Spec("minute"), ["true"]),
    module.Task("challenge", True, module.Spec("hour"), ["true"]),
    module.Task("audit", True, module.Spec("daily", hour=3), ["true"]),
]
for task in tasks:
    task.due = now
ran = []
for _ in range(4):
    module.dispatch_due(tasks, now, 100.0, 5, True,
                        runner=lambda task, timeout, allowed: ran.append(task.name))
assert ran == ["periodic", "challenge", "audit"], ran
assert module.dispatch_due(tasks, now, 100.0, 5, True, runner=lambda *a: None) is None

# A supplied empty or whitespace-only audit toggle refuses rotation.
for blank in ("", "   "):
    os.environ["PI_CRON_AUDIT_ROTATE"] = blank
    output = io.StringIO()
    with contextlib.redirect_stdout(output):
        settings = module.audit_settings()
    assert settings.enabled is False, repr(blank)
    assert "audit refused: invalid rotation arguments" in output.getvalue()
del os.environ["PI_CRON_AUDIT_ROTATE"]

# Hour 0 is a valid audit hour; an invalid interval falls back to 02:00 UTC.
os.environ["PI_CRON_AUDIT_HOUR"] = "0"
os.environ.pop("PI_CRON_AUDIT_INTERVAL", None)
_, built = module.build_tasks()
audit = next(task for task in built if task.name == "audit")
assert audit.spec.kind == "daily" and audit.spec.hour == 0, audit.spec
os.environ["PI_CRON_AUDIT_HOUR"] = "7"
os.environ["PI_CRON_AUDIT_INTERVAL"] = "nonsense"
output = io.StringIO()
with contextlib.redirect_stdout(output):
    _, built = module.build_tasks()
audit = next(task for task in built if task.name == "audit")
assert audit.spec.kind == "daily" and audit.spec.hour == 2, audit.spec
assert "using 02:00Z" in output.getvalue(), output.getvalue()
del os.environ["PI_CRON_AUDIT_INTERVAL"]
del os.environ["PI_CRON_AUDIT_HOUR"]

# The container writer is matched as exact entries in a rendered list.
assert module.audit_writer_allowed({
    "PI_AUDIT_MODULE": module.CONTAINER_AUDIT_MODULE,
    "PI_AUDIT_CONTAINER_WRITE": [module.SQL_AUDIT_MODULE, "privacyidea.lib.auditmodules.loggeraudit"],
})
assert not module.audit_writer_allowed({
    "PI_AUDIT_MODULE": module.CONTAINER_AUDIT_MODULE,
    "PI_AUDIT_CONTAINER_WRITE": ["privacyidea.lib.auditmodules.loggeraudit"],
})
assert module.audit_writer_allowed({"PI_AUDIT_MODULE": module.SQL_AUDIT_MODULE})

# The database URI travels over stdin, never argv.
captured = {}
class Result:
    returncode = 0
real_run = module.subprocess.run
def fake_run(args, **kwargs):
    captured["args"] = args
    captured["input"] = kwargs.get("input", "")
    return Result()
module.subprocess.run = fake_run
marker = "SYNTHETIC-URI-MARKER"
os.environ["PI_SKIP_BOOTSTRAP"] = "true"
module.readiness("sqlite:///file:/tmp/probe.db?mode=ro&marker=" + marker)
module.subprocess.run = real_run
assert marker not in " ".join(captured["args"]), captured["args"]
assert marker in captured["input"], captured["input"]

# Output is drained while the child runs: 1 MiB does not hit the timeout.
noisy = module.Task("noisy", True, module.Spec("minute"),
                    ["/bin/bash", "-c", "yes x | head -c 1048576"])
output = io.StringIO()
started = time.monotonic()
with contextlib.redirect_stdout(output):
    module.run_task(noisy, 5, True)
assert time.monotonic() - started < 5, time.monotonic() - started
assert "outcome=ok" in output.getvalue(), output.getvalue()

# A descendant holding the output pipe cannot outlive the task deadline.
leaky = module.Task("leaky", True, module.Spec("minute"),
                    ["/bin/bash", "-c", "sleep 3 & echo started"])
output = io.StringIO()
started = time.monotonic()
with contextlib.redirect_stdout(output):
    module.run_task(leaky, 1, True)
assert time.monotonic() - started < 4, time.monotonic() - started
assert "outcome=timeout" in output.getvalue(), output.getvalue()

# Rotation needs a web parity record that matches the scheduler's render.
record_dir = tempfile.mkdtemp()
os.environ["PI_DATA_DIR"] = record_dir
namespace = {
    "PI_AUDIT_MODULE": module.SQL_AUDIT_MODULE,
    "PI_AUDIT_CONTAINER_WRITE": [module.SQL_AUDIT_MODULE],
    "PI_AUDIT_NO_SIGN": False,
    "PI_ENCFILE": "/data/privacyidea/keys/encfile",
    "PI_AUDIT_KEY_PRIVATE": "/data/privacyidea/keys/private.pem",
    "PI_AUDIT_KEY_PUBLIC": "/data/privacyidea/keys/public.pem",
}
assert module.rotation_allowed(namespace) is False
with open(os.path.join(record_dir, module.PARITY_FILE_NAME), "w", encoding="utf-8") as handle:
    json.dump(module.audit_signature(namespace), handle)
assert module.rotation_allowed(namespace) is True
mismatch = dict(namespace)
mismatch["PI_AUDIT_KEY_PRIVATE"] = "/other/private.pem"
assert module.rotation_allowed(mismatch) is False
assert module.rotation_allowed(dict(namespace, PI_AUDIT_MODULE="privacyidea.lib.auditmodules.loggeraudit")) is False

# Interval deadlines use the monotonic clock.
interval = module.Task("interval", True, module.Spec("interval", minutes=1), ["true"], due_mono=50.0)
module.advance_after_dispatch(interval, datetime.now(timezone.utc), 50.0)
assert interval.due_mono == 110.0, interval.due_mono

print("scheduler self-test ok", flush=True)
PY
assert_status "$SELF_STATUS" 0 "the scheduler mechanism self-checks failed"

VOL_DATA="${PREFIX}-data"
new_volume "$VOL_DATA"
bootstrap_volume "$VOL_DATA"

# ---------------------------------------------------------------------------
scenario "the scheduler starts, writes the start line and ticks once a minute"
C_START="${PREFIX}-start"
run_scheduler "$C_START" "$VOL_DATA"
if ! wait_log "$C_START" "$DEFAULT_START_LINE" 40; then
    capture_logs "$C_START"
    fail "the scheduler did not write the default start line within 40s"
fi
if ! wait_log "$C_START" "task=periodic outcome=ok rc=0" "$MINUTE_LIMIT"; then
    capture_logs "$C_START"
    fail "the first periodic tick was not reported within the bound"
fi
capture_logs "$C_START"
assert_count "$(logs_file "$C_START")" "$DEFAULT_START_LINE" 1 \
    "the scheduler did not write exactly one start line"
assert_count "$(logs_file "$C_START")" "task=periodic outcome=ok rc=0" 1 \
    "the first tick was not reported exactly once"
is_running "$C_START" || fail "the scheduler exited after its first tick"
assert_no_secret_leak "$(logs_file "$C_START")"

# ---------------------------------------------------------------------------
scenario "a second instance is refused while the first keeps ticking"
C_SECOND="${PREFIX}-second"
run_scheduler "$C_SECOND" "$VOL_DATA"
if ! wait_exit "$C_SECOND" 30; then
    fail "the second instance did not exit within 30s"
fi
assert_status "$(exit_code "$C_SECOND")" 1 "the second instance exited with the wrong status"
capture_logs "$C_SECOND"
assert_contains "$(logs_file "$C_SECOND")" "$REFUSAL_CONTENTION" \
    "the second instance did not report that the role is held"
assert_not_contains "$(logs_file "$C_SECOND")" "[pi-cron] start timezone=UTC" \
    "the refused instance printed a start line"
is_running "$C_START" || fail "the first instance stopped while the second was refused"
if ! wait_log_count "$C_START" "task=periodic outcome=ok rc=0" 2 "$MINUTE_LIMIT"; then
    capture_logs "$C_START"
    fail "the first instance stopped ticking after the refusal"
fi
dk rm -f "$C_SECOND" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "a new instance takes over after the holder stops"
dk stop --time 20 "$C_START" >/dev/null 2>&1 || true
assert_status "$(exit_code "$C_START")" 0 "the holder did not exit with status 0"
dk rm -f "$C_START" >/dev/null 2>&1 || true
C_TAKEOVER="${PREFIX}-takeover"
run_scheduler "$C_TAKEOVER" "$VOL_DATA"
if ! wait_log "$C_TAKEOVER" "[pi-cron] start timezone=UTC" 40; then
    capture_logs "$C_TAKEOVER"
    fail "the takeover instance did not write a start line"
fi
if ! wait_log "$C_TAKEOVER" "task=periodic outcome=ok rc=0" "$MINUTE_LIMIT"; then
    capture_logs "$C_TAKEOVER"
    fail "the takeover instance did not tick"
fi
dk stop --time 20 "$C_TAKEOVER" >/dev/null 2>&1 || true
dk rm -f "$C_TAKEOVER" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "a task that exceeds its timeout is stopped and the next minute ticks"
C_TIMEOUT="${PREFIX}-timeout"
run_scheduler "$C_TIMEOUT" "$VOL_DATA" -e PI_CRON_TASK_TIMEOUT=1
if ! wait_log "$C_TIMEOUT" "warning: task=periodic exceeded timeout=1s" "$MINUTE_LIMIT"; then
    capture_logs "$C_TIMEOUT"
    fail "the timeout warning was not printed"
fi
capture_logs "$C_TIMEOUT"
assert_contains "$(logs_file "$C_TIMEOUT")" "task=periodic outcome=timeout rc=na" \
    "the timed-out task was not reported with outcome=timeout"
if ! wait_log_count "$C_TIMEOUT" "warning: task=periodic exceeded timeout=1s" 2 "$MINUTE_LIMIT"; then
    capture_logs "$C_TIMEOUT"
    fail "the next minute did not dispatch another periodic task after the timeout"
fi
is_running "$C_TIMEOUT" || fail "the scheduler exited after a timeout"
dk stop --time 20 "$C_TIMEOUT" >/dev/null 2>&1 || true
dk rm -f "$C_TIMEOUT" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "a stop inside the grace period lets the running task finish with status 0"
C_GRACE="${PREFIX}-grace"
if ! stop_while_task_runs "$C_GRACE" "$VOL_DATA" 20; then
    capture_logs "$C_GRACE"
    fail "no periodic task was caught at a minute boundary"
fi
assert_status "$(exit_code "$C_GRACE")" 0 "a stop inside the grace period did not exit with status 0"
assert_contains "$(logs_file "$C_GRACE")" "task=periodic outcome=ok rc=0" \
    "the running task did not report its completion"
dk rm -f "$C_GRACE" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "a task killed by the grace period is reported unfinished with exit 137"
C_EXPIRE="${PREFIX}-expire"
if ! stop_while_task_runs "$C_EXPIRE" "$VOL_DATA" 1; then
    capture_logs "$C_EXPIRE"
    fail "no periodic task was caught at a minute boundary"
fi
assert_status "$(exit_code "$C_EXPIRE")" 137 "grace expiry did not exit with status 137"
assert_count "$(logs_file "$C_EXPIRE")" "task=periodic outcome=ok rc=0" 0 \
    "grace expiry reported a completion for the killed task"
dk rm -f "$C_EXPIRE" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "an empty volume is refused as a missing schema"
VOL_EMPTY="${PREFIX}-empty"
new_volume "$VOL_EMPTY"
EMPTY_STATUS=0
EMPTY_OUTPUT=$(run_scheduler_foreground "${PREFIX}-empty-run" "$VOL_EMPTY" 2>&1) || EMPTY_STATUS=$?
printf '%s\n' "$EMPTY_OUTPUT" >"${WORKDIR}/empty.log"
assert_status "$EMPTY_STATUS" 1 "an empty volume did not exit with status 1"
assert_contains "${WORKDIR}/empty.log" "$REFUSAL_SCHEMA" \
    "an empty volume was not reported as a missing schema"
assert_not_contains "${WORKDIR}/empty.log" "[pi-cron] start timezone=UTC" \
    "an empty volume reached the start line"

# ---------------------------------------------------------------------------
scenario "an unreachable database is refused without leaking the URI"
VOL_CLOSED="${PREFIX}-closed"
new_volume "$VOL_CLOSED"
CLOSED_STATUS=0
CLOSED_OUTPUT=$(run_scheduler_foreground "${PREFIX}-closed-run" "$VOL_CLOSED" \
    -e SQLALCHEMY_DATABASE_URI="postgresql+psycopg2://pi-cron-user:${URI_PASSWORD_MARKER}@127.0.0.1:1/pidb" 2>&1) \
    || CLOSED_STATUS=$?
printf '%s\n' "$CLOSED_OUTPUT" >"${WORKDIR}/closed.log"
assert_status "$CLOSED_STATUS" 1 "an unreachable database did not exit with status 1"
assert_contains "${WORKDIR}/closed.log" "$REFUSAL_UNAVAILABLE" \
    "an unreachable database was not reported as unavailable"
assert_not_contains "${WORKDIR}/closed.log" "$URI_PASSWORD_MARKER" \
    "the unreachable-database refusal leaked the database password"
assert_not_contains "${WORKDIR}/closed.log" "pi-cron-user" \
    "the unreachable-database refusal leaked the database user"
assert_not_contains "${WORKDIR}/closed.log" "[pi-cron] start timezone=UTC" \
    "an unreachable database reached the start line"

# ---------------------------------------------------------------------------
scenario "a schema without the web bootstrap marker is refused, and PI_SKIP_BOOTSTRAP delegates"
remove_volume_file "$VOL_DATA" /data/privacyidea/.privacyidea_initialized
MARKER_STATUS=0
MARKER_OUTPUT=$(run_scheduler_foreground "${PREFIX}-marker-run" "$VOL_DATA" 2>&1) \
    || MARKER_STATUS=$?
printf '%s\n' "$MARKER_OUTPUT" >"${WORKDIR}/marker.log"
assert_status "$MARKER_STATUS" 1 "an absent web bootstrap marker did not exit with status 1"
assert_contains "${WORKDIR}/marker.log" "$REFUSAL_MARKER" \
    "an absent web bootstrap marker was not reported"
assert_not_contains "${WORKDIR}/marker.log" "[pi-cron] start timezone=UTC" \
    "an absent web bootstrap marker reached the start line"
C_DELEGATE="${PREFIX}-delegate"
run_scheduler "$C_DELEGATE" "$VOL_DATA" -e PI_SKIP_BOOTSTRAP=true
if ! wait_log "$C_DELEGATE" "[pi-cron] start timezone=UTC" 40; then
    capture_logs "$C_DELEGATE"
    fail "PI_SKIP_BOOTSTRAP=true did not delegate setup and start"
fi
dk stop --time 20 "$C_DELEGATE" >/dev/null 2>&1 || true
dk rm -f "$C_DELEGATE" >/dev/null 2>&1 || true
touch_volume_file "$VOL_DATA" /data/privacyidea/.privacyidea_initialized

# ---------------------------------------------------------------------------
scenario "an explicit SQLite URI with query options is read without creating a database"
C_URI="${PREFIX}-uri"
run_scheduler "$C_URI" "$VOL_DATA" \
    -e SQLALCHEMY_DATABASE_URI="sqlite+pysqlite:////data/privacyidea/privacyidea.db?timeout=10"
if ! wait_log "$C_URI" "[pi-cron] start timezone=UTC" 40; then
    capture_logs "$C_URI"
    fail "an explicit sqlite+pysqlite URI with a query option did not start"
fi
dk stop --time 20 "$C_URI" >/dev/null 2>&1 || true
dk rm -f "$C_URI" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "a failed render write refuses with the fixed line, not a stale config"
STALE_STATUS=0
STALE_OUTPUT=$(timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-render-fail" \
    -v "${VOL_DATA}:/data/privacyidea" \
    -e PI_SECRET_KEY="$SECRET_KEY_VALUE" -e PI_PEPPER="$PEPPER_VALUE" -e PI_CRON_MODE=true \
    --entrypoint /bin/bash "$IMAGE" -c \
    'printf "STALE = 1\n" > /etc/privacyidea/pi.cfg; chmod 0400 /etc/privacyidea/pi.cfg; chmod 0500 /etc/privacyidea; exec /usr/local/bin/privacyidea_entrypoint.sh' 2>&1) \
    || STALE_STATUS=$?
printf '%s\n' "$STALE_OUTPUT" >"${WORKDIR}/render-fail.log"
assert_status "$STALE_STATUS" 1 "a failed render write did not exit with status 1"
assert_contains "${WORKDIR}/render-fail.log" "$REFUSAL_CONFIG" \
    "a failed render write did not print the fixed configuration refusal"
assert_not_contains "${WORKDIR}/render-fail.log" "[pi-cron] start timezone=UTC" \
    "a failed render write reached the start line"
assert_not_contains "${WORKDIR}/render-fail.log" "does not exist" \
    "a failed render write leaked a raw helper diagnostic"

# ---------------------------------------------------------------------------
scenario "audit rotation deletes down to the low watermark and reports the count"
reset_audit "$VOL_DATA"
seed_audit_watermark "$VOL_DATA" 12
assert_equals "$(audit_rows "$VOL_DATA")" "12" "seeding the audit table failed"
C_ROTATE="${PREFIX}-rotate"
run_scheduler "$C_ROTATE" "$VOL_DATA" \
    -e PI_CRON_AUDIT_INTERVAL=1m \
    -e PI_CRON_AUDIT_HIGHWATERMARK=10 \
    -e PI_CRON_AUDIT_LOWWATERMARK=5
if ! wait_log "$C_ROTATE" "task=audit outcome=ok rc=0" "$MINUTE_LIMIT"; then
    capture_logs "$C_ROTATE"
    fail "audit rotation did not run"
fi
capture_logs "$C_ROTATE"
assert_contains "$(logs_file "$C_ROTATE")" "rows_deleted=7" \
    "the rotation did not report the seven deleted rows"
assert_contains "$(logs_file "$C_ROTATE")" "task=periodic outcome=ok rc=0" \
    "the periodic task did not run alongside the rotation"
assert_equals "$(audit_rows "$VOL_DATA")" "5" \
    "the audit table did not fall to the low watermark"
dk stop --time 20 "$C_ROTATE" >/dev/null 2>&1 || true
dk rm -f "$C_ROTATE" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "a table at or below the high watermark is reported with count 0"
C_BELOW="${PREFIX}-below"
run_scheduler "$C_BELOW" "$VOL_DATA" \
    -e PI_CRON_AUDIT_INTERVAL=1m
if ! wait_log "$C_BELOW" "task=audit outcome=nothing-to-rotate rc=0" "$MINUTE_LIMIT"; then
    capture_logs "$C_BELOW"
    fail "a below-watermark table was not reported as nothing to rotate"
fi
capture_logs "$C_BELOW"
assert_contains "$(logs_file "$C_BELOW")" "rows_deleted=0" \
    "the below-watermark run did not report count 0"
assert_contains "$(logs_file "$C_BELOW")" "task=periodic outcome=ok rc=0" \
    "the periodic task did not run alongside the below-watermark rotation"
assert_equals "$(audit_rows "$VOL_DATA")" "5" \
    "a below-watermark table was changed"
dk stop --time 20 "$C_BELOW" >/dev/null 2>&1 || true
dk rm -f "$C_BELOW" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "a table exactly at the high watermark is reported with count 0"
reset_audit "$VOL_DATA"
seed_audit_watermark "$VOL_DATA" 10
assert_equals "$(audit_rows "$VOL_DATA")" "10" "seeding the equal-watermark table failed"
C_EQUAL="${PREFIX}-equal"
run_scheduler "$C_EQUAL" "$VOL_DATA" \
    -e PI_CRON_AUDIT_INTERVAL=1m \
    -e PI_CRON_AUDIT_HIGHWATERMARK=10 \
    -e PI_CRON_AUDIT_LOWWATERMARK=5
if ! wait_log "$C_EQUAL" "task=audit outcome=nothing-to-rotate rc=0" "$MINUTE_LIMIT"; then
    capture_logs "$C_EQUAL"
    fail "a table exactly at the high watermark was not reported as nothing to rotate"
fi
capture_logs "$C_EQUAL"
assert_contains "$(logs_file "$C_EQUAL")" "rows_deleted=0" \
    "the equal-watermark run did not report count 0"
assert_equals "$(audit_rows "$VOL_DATA")" "10" \
    "a table exactly at the high watermark was changed"
dk stop --time 20 "$C_EQUAL" >/dev/null 2>&1 || true
dk rm -f "$C_EQUAL" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "age retention deletes every row older than the cutoff and keeps younger rows"
reset_audit "$VOL_DATA"
seed_audit_age "$VOL_DATA"
assert_equals "$(audit_rows "$VOL_DATA")" "12" "seeding the age fixture failed"
C_AGE="${PREFIX}-age"
run_scheduler "$C_AGE" "$VOL_DATA" \
    -e PI_CRON_AUDIT_INTERVAL=1m \
    -e PI_CRON_AUDIT_AGE=3
if ! wait_log "$C_AGE" "task=audit outcome=ok rc=0" "$MINUTE_LIMIT"; then
    capture_logs "$C_AGE"
    fail "age retention did not run"
fi
capture_logs "$C_AGE"
assert_contains "$(logs_file "$C_AGE")" "rows_deleted=3" \
    "age retention did not report the three deleted rows"
assert_contains "$(logs_file "$C_AGE")" "task=periodic outcome=ok rc=0" \
    "the periodic task did not run alongside the age rotation"
assert_equals "$(audit_rows "$VOL_DATA")" "9" \
    "age retention did not keep the younger rows"
dk stop --time 20 "$C_AGE" >/dev/null 2>&1 || true
dk rm -f "$C_AGE" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "invalid audit arguments refuse rotation alone while periodic tasks continue"
reset_audit "$VOL_DATA"
seed_audit_watermark "$VOL_DATA" 12
C_INVALID="${PREFIX}-invalid"
run_scheduler "$C_INVALID" "$VOL_DATA" \
    -e PI_CRON_AUDIT_INTERVAL=1m \
    -e PI_CRON_AUDIT_HIGHWATERMARK=not-a-number
if ! wait_log "$C_INVALID" "$AUDIT_REFUSAL" 40; then
    capture_logs "$C_INVALID"
    fail "an invalid active watermark did not emit the audit refusal"
fi
if ! wait_log "$C_INVALID" "[pi-cron] start timezone=UTC" 20; then
    capture_logs "$C_INVALID"
    fail "the scheduler did not start after the audit refusal"
fi
capture_logs "$C_INVALID"
assert_contains "$(logs_file "$C_INVALID")" "audit=disabled/" \
    "the invalid rotation was not marked disabled in the start line"
assert_count "$(logs_file "$C_INVALID")" "task=audit" 0 \
    "an invalid rotation still ran the audit task"
if ! wait_log "$C_INVALID" "task=periodic outcome=ok rc=0" "$MINUTE_LIMIT"; then
    capture_logs "$C_INVALID"
    fail "periodic tasks did not continue after the audit refusal"
fi
assert_equals "$(audit_rows "$VOL_DATA")" "12" \
    "an invalid rotation changed the audit table"
dk stop --time 20 "$C_INVALID" >/dev/null 2>&1 || true
dk rm -f "$C_INVALID" >/dev/null 2>&1 || true

# Every other supplied-but-invalid audit input disables rotation the same way.
for setting in PI_CRON_AUDIT_AGE=0 PI_CRON_AUDIT_CHUNKSIZE=-1 PI_CRON_AUDIT_ROTATE=maybe; do
    fast_name="${PREFIX}-invalid-${setting%%=*}"
    run_scheduler "$fast_name" "$VOL_DATA" -e "$setting"
    if ! wait_log "$fast_name" "$AUDIT_REFUSAL" 30; then
        capture_logs "$fast_name"
        fail "the invalid active input '${setting%%=*}' did not emit the audit refusal"
    fi
    if ! wait_log "$fast_name" "[pi-cron] start timezone=UTC" 20; then
        capture_logs "$fast_name"
        fail "the invalid active input '${setting%%=*}' did not reach the start line"
    fi
    capture_logs "$fast_name"
    assert_contains "$(logs_file "$fast_name")" "audit=disabled/" \
        "the invalid active input '${setting%%=*}' did not mark audit disabled"
    assert_count "$(logs_file "$fast_name")" "task=audit" 0 \
        "the invalid active input '${setting%%=*}' ran the audit task"
    dk stop --time 20 "$fast_name" >/dev/null 2>&1 || true
    dk rm -f "$fast_name" >/dev/null 2>&1 || true
done

# ---------------------------------------------------------------------------
scenario "a valid off switch ignores retention inputs"
C_OFF="${PREFIX}-off"
run_scheduler "$C_OFF" "$VOL_DATA" \
    -e PI_CRON_AUDIT_ROTATE=false \
    -e PI_CRON_AUDIT_AGE=not-a-number
if ! wait_log "$C_OFF" "[pi-cron] start timezone=UTC" 40; then
    capture_logs "$C_OFF"
    fail "a valid off switch did not start the scheduler"
fi
capture_logs "$C_OFF"
assert_contains "$(logs_file "$C_OFF")" "audit=disabled/" \
    "the valid off switch was not reflected in the start line"
assert_not_contains "$(logs_file "$C_OFF")" "$AUDIT_REFUSAL" \
    "a valid off switch was reported as an invalid argument"
if ! wait_log "$C_OFF" "task=periodic outcome=ok rc=0" "$MINUTE_LIMIT"; then
    capture_logs "$C_OFF"
    fail "periodic tasks did not continue with rotation switched off"
fi
assert_equals "$(audit_rows "$VOL_DATA")" "12" \
    "a disabled rotation changed the audit table"
dk stop --time 20 "$C_OFF" >/dev/null 2>&1 || true
dk rm -f "$C_OFF" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "a non-SQL audit writer reports nothing to rotate without a command"
C_NONSQL="${PREFIX}-nonsql"
run_scheduler "$C_NONSQL" "$VOL_DATA" \
    -e PI_CRON_AUDIT_INTERVAL=1m \
    -e PI_AUDIT_MODULE=privacyidea.lib.auditmodules.loggeraudit
if ! wait_log "$C_NONSQL" "task=audit outcome=nothing-to-rotate" "$MINUTE_LIMIT"; then
    capture_logs "$C_NONSQL"
    fail "a non-SQL writer was not reported as nothing to rotate"
fi
capture_logs "$C_NONSQL"
assert_contains "$(logs_file "$C_NONSQL")" "rows_deleted=0" \
    "the non-SQL writer did not report count 0"
assert_equals "$(audit_rows "$VOL_DATA")" "12" \
    "a non-SQL writer changed the historical audit table"
if ! wait_log "$C_NONSQL" "task=periodic outcome=ok rc=0" "$MINUTE_LIMIT"; then
    capture_logs "$C_NONSQL"
    fail "periodic tasks did not continue with a non-SQL audit writer"
fi
dk stop --time 20 "$C_NONSQL" >/dev/null 2>&1 || true
dk rm -f "$C_NONSQL" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "a web-only audit writer override keeps rotation disabled"
VOL_PARITY="${PREFIX}-parity"
new_volume "$VOL_PARITY"
bootstrap_volume "$VOL_PARITY" -e PI_AUDIT_MODULE=privacyidea.lib.auditmodules.loggeraudit
seed_audit_watermark "$VOL_PARITY" 12
C_PARITY="${PREFIX}-parity-run"
run_scheduler "$C_PARITY" "$VOL_PARITY" \
    -e PI_CRON_AUDIT_INTERVAL=1m \
    -e PI_CRON_AUDIT_HIGHWATERMARK=10 \
    -e PI_CRON_AUDIT_LOWWATERMARK=5
if ! wait_log "$C_PARITY" "task=audit outcome=nothing-to-rotate" "$MINUTE_LIMIT"; then
    capture_logs "$C_PARITY"
    fail "a web-only writer override did not disable rotation"
fi
capture_logs "$C_PARITY"
assert_contains "$(logs_file "$C_PARITY")" "rows_deleted=0" \
    "the mismatched rotation did not report count 0"
assert_count "$(logs_file "$C_PARITY")" "task=audit outcome=ok rc=0" 0 \
    "the mismatched rotation launched the SQL command"
assert_contains "$(logs_file "$C_PARITY")" "task=periodic outcome=ok rc=0" \
    "periodic tasks did not continue after the parity mismatch"
assert_equals "$(audit_rows "$VOL_PARITY")" "12" \
    "a web-only writer override deleted historical SQL rows"
dk stop --time 20 "$C_PARITY" >/dev/null 2>&1 || true
dk rm -f "$C_PARITY" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "a periodic task assigned to the pi-cron node really executes"
seed_periodic_task "$VOL_DATA" "pi-cron probe ${PREFIX}"
C_NODE="${PREFIX}-node"
run_scheduler "$C_NODE" "$VOL_DATA"
if ! wait_log "$C_NODE" "[pi-cron] start timezone=UTC" 40; then
    capture_logs "$C_NODE"
    fail "the scheduler did not start for the periodic-task scenario"
fi
NODE_RUNS=0
for _ in $(seq 1 100); do
    NODE_RUNS=$(last_run_count "$VOL_DATA")
    [ "$NODE_RUNS" -gt 0 ] && break
    sleep 1
done
[ "$NODE_RUNS" -gt 0 ] || {
    capture_logs "$C_NODE"
    fail "a periodic task assigned to node pi-cron never recorded a run"
}
dk stop --time 20 "$C_NODE" >/dev/null 2>&1 || true
dk rm -f "$C_NODE" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "the scheduler render accepts file-delivered secrets"
SECRETS_DIR="${WORKDIR}/secrets"
mkdir -p "$SECRETS_DIR"
chmod 755 "$SECRETS_DIR"
printf '%s' "$SECRET_KEY_VALUE" >"$SECRETS_DIR/pi_secret_key"
printf '%s' "$PEPPER_VALUE" >"$SECRETS_DIR/pi_pepper"
chmod 644 "$SECRETS_DIR/pi_secret_key" "$SECRETS_DIR/pi_pepper"
C_FILES="${PREFIX}-files"
dk run -d --name "$C_FILES" --hostname pi-cron -v "${VOL_DATA}:/data/privacyidea" \
    -v "${SECRETS_DIR}:/secrets:ro" \
    -e PI_SECRET_KEY_FILE=/secrets/pi_secret_key \
    -e PI_PEPPER_FILE=/secrets/pi_pepper \
    -e PI_CRON_MODE=true "$IMAGE" >/dev/null \
    || fail "starting the scheduler with file-delivered secrets failed"
if ! wait_log "$C_FILES" "[pi-cron] start timezone=UTC" 40; then
    capture_logs "$C_FILES"
    fail "file-delivered secrets did not render a usable configuration"
fi
capture_logs "$C_FILES"
assert_no_secret_leak "$(logs_file "$C_FILES")"
dk stop --time 20 "$C_FILES" >/dev/null 2>&1 || true
dk rm -f "$C_FILES" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "the scheduler render refuses conflicting direct and file secrets"
CONFLICT_STATUS=0
CONFLICT_OUTPUT=$(timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-conflict" \
    -v "${VOL_DATA}:/data/privacyidea" -v "${SECRETS_DIR}:/secrets:ro" \
    -e PI_CRON_MODE=true \
    -e PI_SECRET_KEY="$SECRET_MARKER" \
    -e PI_SECRET_KEY_FILE=/secrets/pi_secret_key \
    -e PI_PEPPER="$PEPPER_VALUE" "$IMAGE" 2>&1) || CONFLICT_STATUS=$?
printf '%s\n' "$CONFLICT_OUTPUT" >"${WORKDIR}/conflict.log"
assert_status "$CONFLICT_STATUS" 1 "conflicting secret routes did not exit with status 1"
assert_contains "${WORKDIR}/conflict.log" "$REFUSAL_CONFIG" \
    "conflicting secret routes did not print the fixed configuration refusal"
assert_not_contains "${WORKDIR}/conflict.log" "[pi-cron] start timezone=UTC" \
    "conflicting secret routes reached the start line"
assert_not_contains "${WORKDIR}/conflict.log" "$SECRET_MARKER" \
    "the configuration refusal leaked the direct secret"
assert_not_contains "${WORKDIR}/conflict.log" "/secrets/pi_secret_key" \
    "the configuration refusal leaked the secret file path"

# ---------------------------------------------------------------------------
scenario "the scheduler render refuses unreadable and empty secret files"
printf '%s' "$SECRET_KEY_VALUE" >"$SECRETS_DIR/unreadable_key"
chmod 000 "$SECRETS_DIR/unreadable_key"
: >"$SECRETS_DIR/empty_pepper"
chmod 644 "$SECRETS_DIR/empty_pepper"
for case in unreadable empty; do
    if [ "$case" = unreadable ]; then
        status=0
        output=$(timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-unreadable" \
            -v "${VOL_DATA}:/data/privacyidea" -v "${SECRETS_DIR}:/secrets:ro" \
            -e PI_CRON_MODE=true \
            -e PI_SECRET_KEY_FILE=/secrets/unreadable_key \
            -e PI_PEPPER="$PEPPER_VALUE" "$IMAGE" 2>&1) || status=$?
        marker="unreadable_key"
    else
        status=0
        output=$(timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-empty-secret" \
            -v "${VOL_DATA}:/data/privacyidea" -v "${SECRETS_DIR}:/secrets:ro" \
            -e PI_CRON_MODE=true \
            -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
            -e PI_PEPPER_FILE=/secrets/empty_pepper "$IMAGE" 2>&1) || status=$?
        marker="empty_pepper"
    fi
    printf '%s\n' "$output" >"${WORKDIR}/secret-${case}.log"
    assert_status "$status" 1 "an ${case} secret file did not exit with status 1"
    assert_contains "${WORKDIR}/secret-${case}.log" "$REFUSAL_CONFIG" \
        "an ${case} secret file did not print the fixed configuration refusal"
    assert_not_contains "${WORKDIR}/secret-${case}.log" "[pi-cron] start timezone=UTC" \
        "an ${case} secret file reached the start line"
    assert_not_contains "${WORKDIR}/secret-${case}.log" "$marker" \
        "an ${case} secret file leaked its path"
done

# ---------------------------------------------------------------------------
scenario "the run removes every container and volume it created"
cleanup
remaining_containers=$(dk ps -aq --filter "name=^${PREFIX}") \
    || fail "listing the run's containers failed"
[ -z "$remaining_containers" ] || fail "a container from this run is still present"
remaining_volumes=$(dk volume ls -q --filter "name=^${PREFIX}") \
    || fail "listing the run's volumes failed"
[ -z "$remaining_volumes" ] || fail "a volume from this run is still present"

echo "[PASS] all pi-cron scenarios passed in $(( $(date +%s) - STARTED_AT ))s"
