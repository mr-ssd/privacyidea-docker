#!/bin/bash
# Runtime evidence for the pi-cron maintenance scheduler contract.
#
# The scheduler role must start on a bootstrapped volume and stay up, refuse a
# second instance without running a task, take over after the holder stops,
# stop a task that exceeds PI_CRON_TASK_TIMEOUT, let a task finish inside the
# stop grace period, identify a task killed by grace expiry, refuse to run
# before the database is ready, and refuse broken configuration or secret inputs.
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

DEFAULT_START_LINE="[pi-cron] start timezone=UTC periodic=enabled/every-minute challenge=enabled/hourly remembered-device=enabled/daily@03:00Z authcache=enabled/daily@03:00Z metrics=enabled/daily@03:00Z ip-block=enabled/daily@03:00Z user-lock=enabled/daily@03:00Z authlog=disabled/daily@03:00Z"
REFUSAL_CONTENTION="[pi-cron] refused: another instance holds the scheduler role"
REFUSAL_CONFIG="[pi-cron] refused: configuration or required secret unavailable"
REFUSAL_SCHEMA="[pi-cron] refused: privacyIDEA schema missing"
REFUSAL_UNAVAILABLE="[pi-cron] refused: database unavailable"
REFUSAL_MARKER="[pi-cron] refused: web bootstrap incomplete"
STOPPING_LINE="[pi-cron] stopping: task=periodic unfinished; waiting for completion"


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
    dk run --rm --name "${PREFIX}-legacy-seed" -v "${volume}:/data/privacyidea" \
        --entrypoint /bin/sh "$IMAGE" -c 'printf "legacy-fixture" > /data/privacyidea/.pi_cron_audit_settings'
    dk run -d --name "$name" --hostname web-probe -v "${volume}:/data/privacyidea" \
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
        -e PI_CRON_MODE=true \
        -e PI_NODE_UUID=c2b7a0e4-6f1d-4a6e-9f0b-2f3c4d5e6a7b "$@" "$IMAGE" >/dev/null \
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
    local name="$1" volume="$2" grace="$3" expected="$4" attempt
    for attempt in 1 2 3; do
        dk rm -f "$name" >/dev/null 2>&1 || true
        run_scheduler "$name" "$volume"
        if wait_task_in_flight "$name" "$MINUTE_LIMIT"; then
            dk stop --time "$grace" "$name" >/dev/null 2>&1 || true
            capture_logs "$name"
            if grep -Fq "$STOPPING_LINE" "$(logs_file "$name")" \
                && [ "$(exit_code "$name")" = "$expected" ]; then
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

node_names() {
    local volume="$1"
    timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-helper-nodes" \
        -v "${volume}:/data/privacyidea" \
        --entrypoint /opt/privacyidea/bin/python "$IMAGE" -c \
        "import sqlite3;c=sqlite3.connect('/data/privacyidea/privacyidea.db');print(','.join(sorted(r[0] for r in c.execute('SELECT name FROM nodename'))))"
}

mkdir_volume_dir() {
    local volume="$1" path="$2"
    timeout "$HELPER_TIMEOUT" docker run --rm --user 0 --name "${PREFIX}-helper-mkdir" \
        -v "${volume}:/data/privacyidea" --entrypoint /bin/bash "$IMAGE" -c \
        'mkdir -p "$1" && chown nobody:nogroup "$1"' _ "$path" >/dev/null 2>&1 \
        || fail "creating ${path} in the data volume failed"
}

volume_dir_empty() {
    local volume="$1" path="$2"
    timeout "$HELPER_TIMEOUT" docker run --rm --name "${PREFIX}-helper-ls" \
        -v "${volume}:/data/privacyidea" --entrypoint /bin/ls "$IMAGE" -A "$path"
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
    --entrypoint /opt/privacyidea/bin/python "$IMAGE" - <<'PY' || SELF_STATUS=$?
import contextlib
import importlib.util
import io
import json
import os
import pathlib
import sqlite3
import tempfile
import time
from datetime import datetime, timezone

from flask import Flask
from sqlalchemy import create_engine

spec = importlib.util.spec_from_file_location("pi_cron", "/usr/local/bin/pi-cron.py")
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

# A tick with three tasks due at the same instant must run all three exactly
# once, not drop the ones that lost the tie.
now = datetime(2026, 1, 1, 3, 0, 0, tzinfo=timezone.utc)
tasks = [
    module.Task("periodic", True, module.Spec("minute"), ["true"]),
    module.Task("challenge", True, module.Spec("hour"), ["true"]),
    module.Task("authcache", True, module.Spec("daily", hour=3), ["true"]),
]
for task in tasks:
    task.due = now
ran = []
for _ in range(4):
    module.dispatch_due(tasks, now, 100.0, 5,
                        runner=lambda task, timeout: ran.append(task.name))
assert ran == ["periodic", "challenge", "authcache"], ran
assert module.dispatch_due(tasks, now, 100.0, 5, runner=lambda *a: None) is None

# Hourly and daily slots fire at the boundary just ahead of the run, and each
# due task runs once at that boundary rather than being dropped.
before_slot = datetime(2026, 1, 1, 2, 59, 59, tzinfo=timezone.utc)
slot = datetime(2026, 1, 1, 3, 0, 0, tzinfo=timezone.utc)
assert module.Spec("hour").next_after(before_slot) == slot
assert module.Spec("daily", hour=3).next_after(before_slot) == slot
assert module.Spec("hour").next_after(slot) == datetime(2026, 1, 1, 4, 0, 0, tzinfo=timezone.utc)
assert module.Spec("daily", hour=3).next_after(slot) == datetime(2026, 1, 2, 3, 0, 0, tzinfo=timezone.utc)
slot_tasks = [
    module.Task("challenge", True, module.Spec("hour"), ["true"]),
    module.Task("user-lock", True, module.Spec("daily", hour=3), ["true"]),
]
module.initialise_schedule(slot_tasks, before_slot, 50.0)
assert [task.due for task in slot_tasks] == [slot, slot]
ran_before = []
assert module.dispatch_due(slot_tasks, before_slot, 50.0, 5,
                           runner=lambda task, timeout: ran_before.append(task.name)) is None
ran_slot = []
for _ in range(3):
    module.dispatch_due(slot_tasks, slot, 51.0, 5,
                        runner=lambda task, timeout: ran_slot.append(task.name))
assert ran_slot == ["challenge", "user-lock"], ran_slot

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
module.readiness("sqlite:///file:/tmp/probe.db?uri=true&mode=ro&marker=" + marker)
module.subprocess.run = real_run
assert marker not in " ".join(captured["args"]), captured["args"]
assert marker in captured["input"], captured["input"]

# A non-representable timeout falls back with the documented warning.
warning = io.StringIO()
os.environ["PI_CRON_TASK_TIMEOUT"] = "9" * 400
with contextlib.redirect_stdout(warning):
    timeout = module.parse_positive_int("PI_CRON_TASK_TIMEOUT", module.DEFAULT_TASK_TIMEOUT)
os.environ.pop("PI_CRON_TASK_TIMEOUT", None)
assert timeout == module.DEFAULT_TASK_TIMEOUT, timeout
assert "warning: invalid PI_CRON_TASK_TIMEOUT; using 3600" in warning.getvalue(), warning.getvalue()

# SQLite URLs resolve relative paths like the maintenance app and become read-only.
base = module.instance_path()
assert base == Flask("privacyidea.app").instance_path, base
relative = module.readonly_database_uri("sqlite:///relative.db")
assert f"file:{base}/relative.db" in relative and "mode=ro" in relative and "uri=true" in relative, relative
absolute = module.readonly_database_uri(
    "sqlite+pysqlite:////data/privacyidea/privacyidea.db?timeout=10")
assert "sqlite+pysqlite" in absolute and "timeout=10" in absolute, absolute
assert "file:/data/privacyidea/privacyidea.db" in absolute and "mode=ro" in absolute, absolute
rendered = module.readonly_database_uri("sqlite://///data/privacyidea/privacyidea.db")
assert "file:/data/privacyidea/privacyidea.db" in rendered, rendered
native = module.readonly_database_uri(
    "sqlite:///file:/data/privacyidea/privacyidea.db?uri=true&mode=ro")
assert native.count("file:") == 1 and "mode=ro" in native, native
for ambiguous in ("sqlite:///FILE:/data/privacyidea/privacyidea.db?uri=true",
                  "sqlite:///file:/data/privacyidea/privacyidea.db"):
    try:
        module.readonly_database_uri(ambiguous)
    except ValueError:
        pass
    else:
        raise AssertionError("ambiguous URI accepted: " + ambiguous)

# Actual opens keep literal-percent and decoded filenames distinct, and a
# relative path resolves against the maintenance app's instance directory.
with tempfile.TemporaryDirectory() as tmp:
    root = pathlib.Path(tmp)
    literal = root / "a%20b.db"
    decoded = root / "a b.db"
    for target, value in ((literal, "literal"), (decoded, "decoded")):
        with sqlite3.connect(target) as connection:
            connection.execute("create table marker(value text)")
            connection.execute("insert into marker values (?)", (value,))
    for uri, expected in ((f"sqlite:////{str(literal)[1:]}", "literal"),
                          (f"sqlite:////{str(decoded)[1:]}", "decoded")):
        engine = create_engine(module.readonly_database_uri(uri))
        with engine.connect() as connection:
            assert connection.exec_driver_sql("select value from marker").scalar() == expected, uri
        engine.dispose()
    missing = root / "missing%20file.db"
    try:
        create_engine(module.readonly_database_uri(f"sqlite:////{str(missing)[1:]}")).connect()
    except Exception:
        assert not missing.exists()
    else:
        raise AssertionError("missing literal path opened another file")
    saved = module.instance_path
    module.instance_path = lambda: tmp
    try:
        with sqlite3.connect(root / "relative.db") as connection:
            connection.execute("create table marker(value text)")
            connection.execute("insert into marker values ('relative')")
        engine = create_engine(module.readonly_database_uri("sqlite:///relative.db"))
        with engine.connect() as connection:
            assert connection.exec_driver_sql("select value from marker").scalar() == "relative"
        engine.dispose()
    finally:
        module.instance_path = saved
    memory_decoy = root / "memory-decoy.db"
    with sqlite3.connect(memory_decoy) as connection:
        connection.execute("create table marker(value text)")
        connection.execute("insert into marker values ('decoy')")
    for uri in (f"sqlite:///file:{memory_decoy}?uri=true&mode=memory",
                "sqlite:///file::memory:?uri=true"):
        try:
            module.readonly_database_uri(uri)
        except ValueError:
            pass
        else:
            raise AssertionError("in-memory URI accepted: " + uri)
    assert memory_decoy.exists()

# Output is drained while the child runs: 1 MiB does not hit the timeout.
noisy = module.Task("noisy", True, module.Spec("minute"),
                    ["/bin/bash", "-c", "yes x | head -c 1048576"])
output = io.StringIO()
started = time.monotonic()
with contextlib.redirect_stdout(output):
    module.run_task(noisy, 5)
assert time.monotonic() - started < 5, time.monotonic() - started
assert "outcome=ok" in output.getvalue(), output.getvalue()

# Binary output does not raise or stall, and dispatch continues afterwards.
binary = module.Task("binary", True, module.Spec("minute"),
                     ["/bin/bash", "-c", "printf '\\xff\\xfe'"])
output = io.StringIO()
with contextlib.redirect_stdout(output):
    module.run_task(binary, 5)
assert "outcome=ok" in output.getvalue(), output.getvalue()
binary.due = datetime.now(timezone.utc)
assert module.dispatch_due([binary], datetime.now(timezone.utc), time.monotonic(),
                           5, runner=lambda *args: None) == "binary"

# A descendant holding the output pipe cannot outlive the task deadline.
leaky = module.Task("leaky", True, module.Spec("minute"),
                    ["/bin/bash", "-c", "sleep 3 & echo started"])
output = io.StringIO()
started = time.monotonic()
with contextlib.redirect_stdout(output):
    module.run_task(leaky, 1)
assert time.monotonic() - started < 4, time.monotonic() - started
assert "outcome=timeout" in output.getvalue(), output.getvalue()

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
assert_contains "$(logs_file "$C_TIMEOUT")" "task=periodic outcome=timeout rc=-9" \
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
if ! stop_while_task_runs "$C_GRACE" "$VOL_DATA" 20 0; then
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
if ! stop_while_task_runs "$C_EXPIRE" "$VOL_DATA" 1 137; then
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
    --read-only -e PI_SECRET_KEY="$SECRET_KEY_VALUE" -e PI_PEPPER="$PEPPER_VALUE" -e PI_CRON_MODE=true \
    --entrypoint /bin/bash "$IMAGE" -c \
    'exec /usr/local/bin/privacyidea_entrypoint.sh' 2>&1) \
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
scenario "non-audit invalid toggles and authlog age are reported"
C_TOGGLE="${PREFIX}-toggle"
run_scheduler "$C_TOGGLE" "$VOL_DATA" -e PI_CRON_PERIODIC_TASKS=maybe
if ! wait_log "$C_TOGGLE" "[pi-cron] warning: invalid PI_CRON_PERIODIC_TASKS; using true" 30; then
    capture_logs "$C_TOGGLE"
    fail "an invalid non-audit toggle was not reported"
fi
if ! wait_log "$C_TOGGLE" "[pi-cron] start timezone=UTC" 20; then
    capture_logs "$C_TOGGLE"
    fail "the scheduler did not start after the invalid non-audit toggle"
fi
capture_logs "$C_TOGGLE"
assert_contains "$(logs_file "$C_TOGGLE")" "periodic=enabled/" \
    "the invalid non-audit toggle did not fall back to enabled"
dk stop --time 20 "$C_TOGGLE" >/dev/null 2>&1 || true
dk rm -f "$C_TOGGLE" >/dev/null 2>&1 || true
C_AUTHLOG="${PREFIX}-authlog"
run_scheduler "$C_AUTHLOG" "$VOL_DATA" -e PI_CRON_AUTHLOG_AGE=7
if ! wait_log "$C_AUTHLOG" "[pi-cron] start timezone=UTC" 30; then
    capture_logs "$C_AUTHLOG"
    fail "a positive authlog age did not start the scheduler"
fi
capture_logs "$C_AUTHLOG"
assert_contains "$(logs_file "$C_AUTHLOG")" "authlog=enabled/daily@03:00Z" \
    "a positive authlog age did not enable the task"
dk stop --time 20 "$C_AUTHLOG" >/dev/null 2>&1 || true
dk rm -f "$C_AUTHLOG" >/dev/null 2>&1 || true
C_AUTHLOG_BAD="${PREFIX}-authlog-bad"
run_scheduler "$C_AUTHLOG_BAD" "$VOL_DATA" -e PI_CRON_AUTHLOG_AGE=maybe
if ! wait_log "$C_AUTHLOG_BAD" "[pi-cron] warning: invalid PI_CRON_AUTHLOG_AGE; using 0" 30; then
    capture_logs "$C_AUTHLOG_BAD"
    fail "an invalid authlog age was not reported"
fi
if ! wait_log "$C_AUTHLOG_BAD" "[pi-cron] start timezone=UTC" 20; then
    capture_logs "$C_AUTHLOG_BAD"
    fail "the scheduler did not start after the invalid authlog age"
fi
capture_logs "$C_AUTHLOG_BAD"
assert_contains "$(logs_file "$C_AUTHLOG_BAD")" "authlog=disabled/daily@03:00Z" \
    "an invalid authlog age did not disable the task"
dk stop --time 20 "$C_AUTHLOG_BAD" >/dev/null 2>&1 || true
dk rm -f "$C_AUTHLOG_BAD" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "a custom data directory uses the same key defaults in both roles"
VOL_CUSTOM="${PREFIX}-custom"
new_volume "$VOL_CUSTOM"
mkdir_volume_dir "$VOL_CUSTOM" /data/privacyidea/customdata
C_CUSTOM_WEB="${PREFIX}-custom-web"
dk run -d --name "$C_CUSTOM_WEB" -v "${VOL_CUSTOM}:/data/privacyidea" \
    -e PI_SECRET_KEY="$SECRET_KEY_VALUE" -e PI_PEPPER="$PEPPER_VALUE" \
    -e PI_DATA_DIR=/data/privacyidea/customdata "$IMAGE" >/dev/null \
    || fail "the web role could not bootstrap a custom data directory"
CUSTOM_READY=0
for _ in $(seq 1 120); do
    if dk exec "$C_CUSTOM_WEB" test -f /data/privacyidea/customdata/.privacyidea_initialized >/dev/null 2>&1; then
        CUSTOM_READY=1
        break
    fi
    sleep 1
done
[ "$CUSTOM_READY" = 1 ] || fail "the web role did not bootstrap the custom data directory"
dk stop --time 30 "$C_CUSTOM_WEB" >/dev/null 2>&1 || true
dk rm -f "$C_CUSTOM_WEB" >/dev/null 2>&1 || true
C_CUSTOM="${PREFIX}-custom-run"
run_scheduler "$C_CUSTOM" "$VOL_CUSTOM" -e PI_DATA_DIR=/data/privacyidea/customdata
if ! wait_log "$C_CUSTOM" "[pi-cron] start timezone=UTC" 40; then
    capture_logs "$C_CUSTOM"
    fail "the scheduler did not accept the custom data directory key defaults"
fi
dk stop --time 20 "$C_CUSTOM" >/dev/null 2>&1 || true
dk rm -f "$C_CUSTOM" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "a shared configuration directory is never mutated by the scheduler"
mkdir_volume_dir "$VOL_DATA" /data/privacyidea/sharedcfg
C_SHARED_A="${PREFIX}-shared-a"
run_scheduler "$C_SHARED_A" "$VOL_DATA" -e PI_CFG_DIR=/data/privacyidea/sharedcfg
if ! wait_log "$C_SHARED_A" "[pi-cron] start timezone=UTC" 40; then
    capture_logs "$C_SHARED_A"
    fail "the scheduler did not start with a shared configuration directory"
fi
if [ -n "$(volume_dir_empty "$VOL_DATA" /data/privacyidea/sharedcfg)" ]; then
    fail "the scheduler wrote its configuration into the shared data directory"
fi
C_SHARED_B="${PREFIX}-shared-b"
run_scheduler "$C_SHARED_B" "$VOL_DATA" -e PI_CFG_DIR=/data/privacyidea/sharedcfg
if ! wait_exit "$C_SHARED_B" 30; then
    fail "a contender against a shared configuration directory did not exit"
fi
assert_status "$(exit_code "$C_SHARED_B")" 1 "the contender exited with the wrong status"
capture_logs "$C_SHARED_B"
assert_contains "$(logs_file "$C_SHARED_B")" "$REFUSAL_CONTENTION" \
    "the contender did not report the held scheduler role"
is_running "$C_SHARED_A" || fail "the first instance stopped after the contender"
if [ -n "$(volume_dir_empty "$VOL_DATA" /data/privacyidea/sharedcfg)" ]; then
    fail "the contender wrote into the shared data directory"
fi
dk stop --time 20 "$C_SHARED_A" >/dev/null 2>&1 || true
dk rm -f "$C_SHARED_A" >/dev/null 2>&1 || true
dk rm -f "$C_SHARED_B" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
scenario "the scheduler node and the web node stay separately selectable and a task really executes"
VOL_NODES="${PREFIX}-nodes"
new_volume "$VOL_NODES"
bootstrap_volume "$VOL_NODES"
NODES_BEFORE=$(node_names "$VOL_NODES")
[[ ",$NODES_BEFORE," == *",web-probe,"* ]] \
    || fail "the web role did not register the literal web-probe node"
seed_periodic_task "$VOL_NODES" "pi-cron probe ${PREFIX}"
C_NODE="${PREFIX}-node"
run_scheduler "$C_NODE" "$VOL_NODES"
if ! wait_log "$C_NODE" "[pi-cron] start timezone=UTC" 40; then
    capture_logs "$C_NODE"
    fail "the scheduler did not start for the periodic-task scenario"
fi
NODES_AFTER=""
NODE_RUNS=0
for _ in $(seq 1 100); do
    NODES_AFTER=$(node_names "$VOL_NODES")
    NODE_RUNS=$(last_run_count "$VOL_NODES")
    if [[ ",$NODES_AFTER," == *",pi-cron,"* && ",$NODES_AFTER," == *",web-probe,"* && "$NODE_RUNS" -gt 0 ]]; then
        break
    fi
    sleep 1
done
[[ ",$NODES_AFTER," == *",pi-cron,"* ]] || fail "the scheduler did not register the pi-cron node"
[[ ",$NODES_AFTER," == *",web-probe,"* ]] || fail "starting the scheduler replaced the web node name"
[ "$NODE_RUNS" -gt 0 ] || {
    capture_logs "$C_NODE"
    fail "a periodic task assigned to node pi-cron never recorded a run"
}
dk stop --time 20 "$C_NODE" >/dev/null 2>&1 || true
dk rm -f "$C_NODE" >/dev/null 2>&1 || true
C_NODE_WEB="${PREFIX}-node-web"
dk run -d --name "$C_NODE_WEB" --hostname web-probe -v "${VOL_NODES}:/data/privacyidea" \
    -e PI_SECRET_KEY="$SECRET_KEY_VALUE" -e PI_PEPPER="$PEPPER_VALUE" "$IMAGE" >/dev/null \
    || fail "restarting the web role for the node check failed"
NODE_WEB_READY=0
for _ in $(seq 1 120); do
    if dk exec "$C_NODE_WEB" curl -fsS http://localhost:8080/healthz/readyz >/dev/null 2>&1; then
        NODE_WEB_READY=1
        break
    fi
    sleep 1
done
[ "$NODE_WEB_READY" = 1 ] || fail "the restarted web role did not become ready"
dk stop --time 30 "$C_NODE_WEB" >/dev/null 2>&1 || true
dk rm -f "$C_NODE_WEB" >/dev/null 2>&1 || true
NODES_FINAL=$(node_names "$VOL_NODES")
[[ ",$NODES_FINAL," == *",pi-cron,"* && ",$NODES_FINAL," == *",web-probe,"* ]] \
    || fail "a web restart removed one of the two registered node names"

# ---------------------------------------------------------------------------
scenario "scheduler false toggles flip the start line and run no task"
C_OFF_P="${PREFIX}-off-periodic"
run_scheduler "$C_OFF_P" "$VOL_DATA" -e PI_CRON_PERIODIC_TASKS=false
if ! wait_log "$C_OFF_P" "[pi-cron] start timezone=UTC periodic=disabled/every-minute" 40; then
    capture_logs "$C_OFF_P"
    fail "PI_CRON_PERIODIC_TASKS=false did not flip the start line"
fi
sleep $(( 60 - $(date +%s) % 60 + 3 ))
capture_logs "$C_OFF_P"
assert_not_contains "$(logs_file "$C_OFF_P")" "task=periodic outcome=" \
    "a disabled periodic task ran"
dk stop --time 20 "$C_OFF_P" >/dev/null 2>&1 || true
dk rm -f "$C_OFF_P" >/dev/null 2>&1 || true
C_OFF_C="${PREFIX}-off-conditional"
run_scheduler "$C_OFF_C" "$VOL_DATA" -e PI_CRON_CONDITIONAL_ACCESS_PURGE=false
if ! wait_log "$C_OFF_C" "ip-block=disabled/daily@03:00Z user-lock=disabled/daily@03:00Z" 40; then
    capture_logs "$C_OFF_C"
    fail "PI_CRON_CONDITIONAL_ACCESS_PURGE=false did not flip the start line"
fi
sleep 3
capture_logs "$C_OFF_C"
assert_not_contains "$(logs_file "$C_OFF_C")" "task=ip-block outcome=" \
    "a disabled IP-block task ran"
assert_not_contains "$(logs_file "$C_OFF_C")" "task=user-lock outcome=" \
    "a disabled user-lock task ran"
dk stop --time 20 "$C_OFF_C" >/dev/null 2>&1 || true
dk rm -f "$C_OFF_C" >/dev/null 2>&1 || true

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
scenario "web and scheduler leave the legacy rotation record inert"
record=$(dk run --rm --name "${PREFIX}-legacy-check" -v "${VOL_DATA}:/data/privacyidea:ro" \
    --entrypoint /bin/cat "$IMAGE" /data/privacyidea/.pi_cron_audit_settings)
assert_equals "$record" legacy-fixture "a role changed the legacy rotation record"

scenario "the run removes every container and volume it created"
cleanup
remaining_containers=$(dk ps -aq --filter "name=^${PREFIX}") \
    || fail "listing the run's containers failed"
[ -z "$remaining_containers" ] || fail "a container from this run is still present"
remaining_volumes=$(dk volume ls -q --filter "name=^${PREFIX}") \
    || fail "listing the run's volumes failed"
[ -z "$remaining_volumes" ] || fail "a volume from this run is still present"

echo "[PASS] all pi-cron scenarios passed in $(( $(date +%s) - STARTED_AT ))s"
