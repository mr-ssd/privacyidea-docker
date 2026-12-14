#!/opt/privacyidea/bin/python
"""Maintenance scheduler role for the privacyIDEA image.

Selected by the entrypoint when PI_CRON_MODE is exactly "true". It reads the
configuration the web role rendered, holds a non-blocking lock on the shared
data directory, checks once that the database is ready, and then runs the
maintenance task table on UTC schedules. Every task runs in its own process
group with a wall-clock timeout. On SIGTERM no new task starts; a running task
is allowed to finish and the scheduler exits after it.

The mechanism is specified in openspec/changes/add-pi-cron-scheduler/design.md
and the settings in its proposal. The script must never print a secret value,
an encryption key, a password or a database URI.
"""
import datetime
import fcntl
import os
import re
import signal
import subprocess
import sys
import time
from dataclasses import dataclass, field

UTC = datetime.timezone.utc
SQL_AUDIT_MODULE = "privacyidea.lib.auditmodules.sqlaudit"
CONTAINER_AUDIT_MODULE = "privacyidea.lib.auditmodules.containeraudit"
READINESS_TABLES = {"config", "token", "periodictask"}
READINESS_TIMEOUT = 30
DEFAULT_TASK_TIMEOUT = 3600

STARTED_AT = time.monotonic()
CONFIGURATION_REFUSAL = "[pi-cron] refused: configuration or required secret unavailable"

stopping = False
stopping_logged = False


def on_term(signum, frame):
    global stopping
    stopping = True


def log(line):
    print(line, flush=True)


def refuse(line):
    log(line)
    sys.exit(1)


def env_value(name):
    """Trim a setting; unset, empty and whitespace-only count as absent."""
    value = os.environ.get(name)
    if value is None:
        return None
    value = value.strip()
    return value if value else None


def parse_toggle(name, default=True):
    value = env_value(name)
    if value is None:
        return default
    lowered = value.lower()
    if lowered in ("1", "true", "yes"):
        return True
    if lowered in ("0", "false", "no"):
        return False
    log("[pi-cron] warning: invalid %s; using %s" % (name, "true" if default else "false"))
    return default


def parse_positive_int(name, default):
    value = env_value(name)
    if value is None:
        return default
    try:
        parsed = int(value, 10)
    except ValueError:
        log("[pi-cron] warning: invalid %s; using %d" % (name, default))
        return default
    if parsed <= 0:
        log("[pi-cron] warning: invalid %s; using %d" % (name, default))
        return default
    return parsed


def parse_duration_minutes(name):
    """Parse a positive whole-minute duration with an optional m/h/d suffix."""
    value = env_value(name)
    if value is None:
        return None
    match = re.fullmatch(r"(\d+)\s*([mhd]?)", value.lower())
    if not match:
        log("[pi-cron] warning: invalid %s; using 1440" % name)
        return None
    minutes = int(match.group(1), 10) * {"": 1, "m": 1, "h": 60, "d": 1440}[match.group(2)]
    if minutes <= 0:
        log("[pi-cron] warning: invalid %s; using 1440" % name)
        return None
    return minutes


def parse_optional_positive(name):
    """Return (present, value-or-None, valid). A supplied blank is invalid."""
    if name not in os.environ:
        return False, None, True
    raw = os.environ.get(name)
    value = raw.strip() if raw is not None else ""
    if not value:
        return True, None, False
    try:
        parsed = int(value, 10)
    except ValueError:
        return True, None, False
    if parsed <= 0:
        return True, None, False
    return True, parsed, True


@dataclass
class Spec:
    kind: str
    hour: int = 2
    minutes: int = 0
    anchor: datetime.datetime = None

    def next_after(self, now):
        if self.kind == "minute":
            boundary = now.replace(second=0, microsecond=0)
            if boundary <= now:
                boundary += datetime.timedelta(minutes=1)
            return boundary
        if self.kind == "hour":
            boundary = now.replace(minute=0, second=0, microsecond=0)
            if boundary <= now:
                boundary += datetime.timedelta(hours=1)
            return boundary
        if self.kind == "daily":
            boundary = now.replace(hour=self.hour, minute=0, second=0, microsecond=0)
            if boundary <= now:
                boundary += datetime.timedelta(days=1)
            return boundary
        # interval: measured from the scheduler start, one full interval later
        boundary = self.anchor
        while boundary <= now:
            boundary += datetime.timedelta(minutes=self.minutes)
        return boundary

    def advance(self, due, now):
        if self.kind == "interval":
            boundary = due
            step = datetime.timedelta(minutes=self.minutes)
            while boundary <= now:
                boundary += step
            return boundary
        return self.next_after(now)

    def describe(self):
        if self.kind == "minute":
            return "every-minute"
        if self.kind == "hour":
            return "hourly"
        if self.kind == "daily":
            return "daily@%02d:00Z" % self.hour
        return "every:%dm" % self.minutes


@dataclass
class Task:
    name: str
    enabled: bool
    spec: Spec
    command: list
    due: datetime.datetime = field(default=None)


@dataclass
class AuditRetention:
    enabled: bool
    age: int = None
    high: int = 50000
    low: int = 25000
    chunksize: int = None


def audit_settings():
    """Audit enablement and retention are fail-closed.

    A supplied invalid audit toggle, or a blank or malformed active age,
    watermark or chunk size, disables rotation alone. A valid off switch
    ignores the retention inputs.
    """
    toggle = env_value("PI_CRON_AUDIT_ROTATE")
    if toggle is not None:
        lowered = toggle.lower()
        if lowered in ("0", "false", "no"):
            return AuditRetention(enabled=False)
        if lowered not in ("1", "true", "yes"):
            log("[pi-cron] audit refused: invalid rotation arguments")
            return AuditRetention(enabled=False)

    retention = AuditRetention(enabled=True)
    invalid = False

    age_present, age, age_valid = parse_optional_positive("PI_CRON_AUDIT_AGE")
    if age_present and not age_valid:
        invalid = True
    if age_valid:
        retention.age = age

    if retention.age is None:
        # A valid positive age replaces the watermarks; only parse them otherwise.
        high_present, high, high_valid = parse_optional_positive("PI_CRON_AUDIT_HIGHWATERMARK")
        low_present, low, low_valid = parse_optional_positive("PI_CRON_AUDIT_LOWWATERMARK")
        if high_present and not high_valid:
            invalid = True
        if low_present and not low_valid:
            invalid = True
        if high_valid:
            retention.high = high if high is not None else 50000
        if low_valid:
            retention.low = low if low is not None else 25000
        if not (0 < retention.low < retention.high):
            invalid = True

    chunk_present, chunk, chunk_valid = parse_optional_positive("PI_CRON_AUDIT_CHUNKSIZE")
    if chunk_present:
        if not chunk_valid:
            invalid = True
        else:
            retention.chunksize = chunk

    if invalid:
        log("[pi-cron] audit refused: invalid rotation arguments")
        return AuditRetention(enabled=False)
    return retention


def rendered_config():
    """Return (uri, audit_writer_evidence) from the rendered pi.cfg."""
    path = os.environ.get("PRIVACYIDEA_CONFIGFILE") or os.path.join(
        os.environ.get("PI_CFG_DIR", "/etc/privacyidea"),
        os.environ.get("PI_CFG_FILE", "pi.cfg"),
    )
    namespace = {"__name__": "pi_cfg"}
    try:
        with open(path, "r", encoding="utf-8") as handle:
            exec(compile(handle.read(), path, "exec"), namespace)
    except (OSError, SystemExit, Exception):
        refuse(CONFIGURATION_REFUSAL)
    uri = namespace.get("SQLALCHEMY_DATABASE_URI")
    if not uri:
        refuse(CONFIGURATION_REFUSAL)
    return uri, namespace


def audit_writer_allowed(namespace):
    """Only the exact SQL writer, or the exact container writer whose rendered
    member list contains the SQL writer, may rotate. Nothing is inferred from
    the environment text or from a historical table."""
    module = namespace.get("PI_AUDIT_MODULE")
    if module == SQL_AUDIT_MODULE:
        return True
    if module == CONTAINER_AUDIT_MODULE:
        writers = namespace.get("PI_AUDIT_CONTAINER_WRITE")
        if isinstance(writers, str):
            members = [member.strip() for member in re.split(r"[,\s]+", writers) if member.strip()]
            return SQL_AUDIT_MODULE in members
    return False


def acquire_lock():
    try:
        descriptor = os.open(os.environ.get("PI_DATA_DIR", "/data/privacyidea"),
                              os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
    except OSError:
        refuse("[pi-cron] refused: cannot lock data directory")
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(descriptor)
        refuse("[pi-cron] refused: another instance holds the scheduler role")
    except OSError:
        os.close(descriptor)
        refuse("[pi-cron] refused: cannot lock data directory")
    return descriptor


READINESS_CODE = r"""
import sys
from sqlalchemy import create_engine, inspect

uri = sys.argv[1]
try:
    names = set(inspect(create_engine(uri)).get_table_names())
except Exception as exception:
    message = str(exception)
    sqlite = uri.startswith("sqlite:")
    missing_file = "unable to open database file" in message or "No such file" in message
    if sqlite and missing_file:
        print("missing-file", flush=True)
        sys.exit(2)
    print("unavailable", flush=True)
    sys.exit(3)
required = {"config", "token", "periodictask"}
missing = required - names
if missing:
    print("missing-tables", flush=True)
    sys.exit(2)
print("ready", flush=True)
sys.exit(0)
"""


def readonly_uri(uri):
    """Open a file-backed SQLite database read-only so it is never created.

    The image renders the SQLite URI as ``sqlite:////${PI_DATA_DIR}/...``, so
    the path may carry more than the usual leading slash; normalize it before
    building the file URI.
    """
    if uri.startswith("sqlite:") and "mode=ro" not in uri:
        path = "/" + uri[len("sqlite:"):].lstrip("/")
        return "sqlite:///file:" + path + "?mode=ro&uri=true"
    return uri


def readiness(uri):
    probe_uri = readonly_uri(uri)
    try:
        result = subprocess.run(
            [sys.executable, "-c", READINESS_CODE, probe_uri],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, timeout=READINESS_TIMEOUT,
        )
    except subprocess.TimeoutExpired:
        refuse("[pi-cron] refused: database readiness probe exceeded %ds" % READINESS_TIMEOUT)
    except OSError:
        refuse("[pi-cron] refused: database unavailable")
    if result.returncode == 2:
        refuse("[pi-cron] refused: privacyIDEA schema missing")
    if result.returncode != 0:
        refuse("[pi-cron] refused: database unavailable")
    if os.environ.get("PI_SKIP_BOOTSTRAP", "") != "true":
        marker = os.path.join(os.environ.get("PI_DATA_DIR", "/data/privacyidea"),
                              ".privacyidea_initialized")
        if not os.path.isfile(marker):
            refuse("[pi-cron] refused: web bootstrap incomplete")


def build_audit_command(retention):
    if retention.age is not None:
        command = ["pi-manage", "audit", "rotate", "--age", str(retention.age)]
    else:
        command = ["pi-manage", "audit", "rotate",
                   "-hw", str(retention.high), "-lw", str(retention.low)]
    if retention.chunksize is not None:
        command += ["--chunksize", str(retention.chunksize)]
    return command


def build_tasks():
    timeout = parse_positive_int("PI_CRON_TASK_TIMEOUT", DEFAULT_TASK_TIMEOUT)
    retention = audit_settings()

    interval_minutes = parse_duration_minutes("PI_CRON_AUDIT_INTERVAL")
    hour = parse_positive_int("PI_CRON_AUDIT_HOUR", 2)
    if hour > 23:
        log("[pi-cron] warning: invalid PI_CRON_AUDIT_HOUR; using 2")
        hour = 2
    if interval_minutes is not None and env_value("PI_CRON_AUDIT_HOUR") is not None:
        log("[pi-cron] warning: PI_CRON_AUDIT_INTERVAL takes precedence over PI_CRON_AUDIT_HOUR")
    if interval_minutes is not None:
        audit_spec = Spec("interval", minutes=interval_minutes, anchor=datetime.datetime.now(UTC))
    else:
        audit_spec = Spec("daily", hour=hour)

    authlog_age = env_value("PI_CRON_AUTHLOG_AGE")
    authlog_enabled = False
    authlog_command = None
    if authlog_age is not None:
        try:
            age_days = int(authlog_age, 10)
        except ValueError:
            age_days = -1
        if age_days > 0:
            authlog_enabled = True
            authlog_command = ["pi-manage", "authlog", "cleanup", "--age", str(age_days)]
        elif age_days == 0:
            authlog_enabled = False
        else:
            log("[pi-cron] warning: invalid PI_CRON_AUTHLOG_AGE; using 0")

    tasks = [
        Task("periodic", parse_toggle("PI_CRON_PERIODIC_TASKS"),
             Spec("minute"), ["privacyidea-cron", "run_scheduled", "--cron"]),
        Task("challenge", parse_toggle("PI_CRON_CHALLENGE_CLEANUP"),
             Spec("hour"), ["pi-manage", "config", "challenge", "cleanup"]),
        Task("audit", retention.enabled, audit_spec, build_audit_command(retention)),
        Task("remembered-device", parse_toggle("PI_CRON_REMEMBERED_DEVICE_CLEANUP"),
             Spec("daily", hour=3), ["pi-manage", "config", "remembered_device", "cleanup"]),
        Task("authcache", parse_toggle("PI_CRON_AUTHCACHE_CLEANUP"),
             Spec("daily", hour=3), ["pi-manage", "config", "authcache", "cleanup"]),
        Task("metrics", parse_toggle("PI_CRON_METRICS_CLEANUP"),
             Spec("daily", hour=3), ["pi-manage", "config", "metrics", "cleanup"]),
        Task("ip-block", parse_toggle("PI_CRON_CONDITIONAL_ACCESS_PURGE"),
             Spec("daily", hour=3), ["pi-manage", "conditionalaccess", "purge-expired-blocks"]),
        Task("user-lock", parse_toggle("PI_CRON_CONDITIONAL_ACCESS_PURGE"),
             Spec("daily", hour=3), ["pi-manage", "conditionalaccess", "purge-expired-locks"]),
        Task("authlog", authlog_enabled, Spec("daily", hour=3), authlog_command),
    ]
    return timeout, tasks


def start_line(tasks):
    parts = ["[pi-cron] start timezone=UTC"]
    for task in tasks:
        state = "enabled" if task.enabled else "disabled"
        parts.append("%s=%s/%s" % (task.name, state, task.spec.describe()))
    return " ".join(parts)


def audit_rows_deleted(output):
    counts = [int(match.group(1), 10)
              for match in re.finditer(r"(?m)^(\d+) entries deleted\.$", output)]
    return sum(counts)


def run_task(task, timeout, audit_allowed):
    started = time.monotonic()
    if task.name == "audit" and not audit_allowed:
        log("[pi-cron] task=audit outcome=nothing-to-rotate rc=0 duration_ms=0 rows_deleted=0")
        return
    try:
        child = subprocess.Popen(
            task.command,
            start_new_session=True,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
    except OSError:
        log("[pi-cron] task=%s outcome=failed rc=na duration_ms=%d rows_deleted=na" % (
            task.name, int((time.monotonic() - started) * 1000)))
        return

    global stopping_logged
    timed_out = False
    while True:
        returncode = child.poll()
        if returncode is not None:
            break
        elapsed = time.monotonic() - started
        if elapsed > timeout:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except OSError:
                try:
                    child.kill()
                except OSError:
                    pass
            timed_out = True
            child.wait()
            break
        if stopping and not stopping_logged:
            stopping_logged = True
            log("[pi-cron] stopping: task=%s unfinished; waiting for completion" % task.name)
        time.sleep(0.1)

    stdout, stderr = child.communicate()
    duration_ms = int((time.monotonic() - started) * 1000)
    if timed_out:
        log("[pi-cron] warning: task=%s exceeded timeout=%ss" % (task.name, timeout))
        log("[pi-cron] task=%s outcome=timeout rc=na duration_ms=%d rows_deleted=na" % (
            task.name, duration_ms))
        return

    if task.name == "audit" and returncode == 0:
        combined = (stdout or "") + (stderr or "")
        deleted = audit_rows_deleted(combined)
        if deleted:
            log("[pi-cron] task=%s outcome=ok rc=0 duration_ms=%d rows_deleted=%d" % (
                task.name, duration_ms, deleted))
        elif "entries deleted." in combined or "The log audit log has" in combined or not combined.strip():
            log("[pi-cron] task=%s outcome=nothing-to-rotate rc=0 duration_ms=%d rows_deleted=0" % (
                task.name, duration_ms))
        else:
            log("[pi-cron] task=%s outcome=ok rc=0 duration_ms=%d rows_deleted=unknown" % (
                task.name, duration_ms))
        return

    outcome = "ok" if returncode == 0 else "failed"
    log("[pi-cron] task=%s outcome=%s rc=%d duration_ms=%d rows_deleted=na" % (
        task.name, outcome, returncode, duration_ms))


def main():
    global stopping
    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, on_term)

    lock_descriptor = acquire_lock()
    uri, namespace = rendered_config()
    timeout, tasks = build_tasks()
    audit_allowed = audit_writer_allowed(namespace)
    readiness(uri)

    now = datetime.datetime.now(UTC)
    for task in tasks:
        task.due = task.spec.next_after(now)
    log(start_line(tasks))

    try:
        while not stopping:
            now = datetime.datetime.now(UTC)
            due_tasks = [task for task in tasks if task.enabled and task.due <= now]
            if not due_tasks:
                sleep_for = 0.2
                enabled = [task for task in tasks if task.enabled]
                if enabled:
                    next_due = min(task.due for task in enabled)
                    sleep_for = min(0.2, max(0.0, (next_due - now).total_seconds()))
                time.sleep(sleep_for)
                continue
            due_tasks.sort(key=lambda task: (task.due, tasks.index(task)))
            task = due_tasks[0]
            task.due = task.spec.advance(task.due, now)
            run_task(task, timeout, audit_allowed)
            if stopping:
                os.close(lock_descriptor)
                sys.exit(0)
            # Coalesce: a delayed child keeps at most one pending occurrence per task.
            now = datetime.datetime.now(UTC)
            for other in tasks:
                if other.enabled:
                    other.due = other.spec.advance(other.due, now)
    finally:
        try:
            os.close(lock_descriptor)
        except OSError:
            pass


if __name__ == "__main__":
    main()
