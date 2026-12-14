#!/opt/privacyidea/bin/python
"""Maintenance scheduler role for the privacyIDEA image.

Selected by the entrypoint when PI_CRON_MODE is exactly "true". It reads the
configuration the web role rendered, holds a non-blocking lock on the shared
data directory, checks once that the database is ready, and then runs the
maintenance task table on UTC schedules. Every task runs in its own process
group with a wall-clock timeout. On SIGTERM no new task starts; a running task
is allowed to finish and the scheduler exits after it.

Audit rotation is authorized afresh for every dispatch against a web-role
parity record in the data directory. The script must never print a secret
value, an encryption key, a password or a database URI.
"""
import datetime
import fcntl
import json
import os
import re
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass, field

UTC = datetime.timezone.utc
SQL_AUDIT_MODULE = "privacyidea.lib.auditmodules.sqlaudit"
CONTAINER_AUDIT_MODULE = "privacyidea.lib.auditmodules.containeraudit"
READINESS_TABLES = {"config", "token", "periodictask"}
READINESS_TIMEOUT = 30
DEFAULT_TASK_TIMEOUT = 3600
MAX_INTERVAL_MINUTES = 10 * 366 * 24 * 60
OUTPUT_LIMIT_BYTES = 64 * 1024
PARITY_FILE_NAME = ".pi_cron_audit_settings"
PARITY_SIGNATURE_KEYS = {
    "module", "writers", "no_sign", "encfile", "key_private", "key_public",
}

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


def data_dir():
    return os.environ.get("PI_DATA_DIR", "/data/privacyidea")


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


def parse_audit_hour():
    """PI_CRON_AUDIT_HOUR is an hour of day, so 0 is valid."""
    value = env_value("PI_CRON_AUDIT_HOUR")
    if value is None:
        return 2
    try:
        parsed = int(value, 10)
    except ValueError:
        log("[pi-cron] warning: invalid PI_CRON_AUDIT_HOUR; using 2")
        return 2
    if 0 <= parsed <= 23:
        return parsed
    log("[pi-cron] warning: invalid PI_CRON_AUDIT_HOUR; using 2")
    return 2


def parse_duration_minutes(name):
    """Parse a positive whole-minute duration with an optional m/h/d suffix.

    Returns None for an absent value and False for a supplied invalid one, so
    the caller can distinguish "not configured" from "refused".
    """
    raw = os.environ.get(name)
    if raw is None or not raw.strip():
        return None
    match = re.fullmatch(r"(\d+)\s*([mhd]?)", raw.strip().lower())
    if not match:
        log("[pi-cron] warning: invalid %s; using 02:00Z" % name)
        return False
    try:
        minutes = int(match.group(1), 10) * {"": 1, "m": 1, "h": 60, "d": 1440}[match.group(2)]
    except (ValueError, OverflowError):
        log("[pi-cron] warning: invalid %s; using 02:00Z" % name)
        return False
    if minutes <= 0 or minutes > MAX_INTERVAL_MINUTES:
        log("[pi-cron] warning: invalid %s; using 02:00Z" % name)
        return False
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

    def next_after(self, now):
        """Next wall-clock occurrence strictly after now (not for intervals)."""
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
        boundary = now.replace(hour=self.hour, minute=0, second=0, microsecond=0)
        if boundary <= now:
            boundary += datetime.timedelta(days=1)
        return boundary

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
    due_mono: float = field(default=None)


@dataclass
class AuditRetention:
    enabled: bool
    age: int = None
    high: int = 50000
    low: int = 25000
    chunksize: int = None


def audit_settings():
    """Audit enablement and retention are fail-closed.

    A supplied invalid audit toggle, including an empty or whitespace-only
    value, or a blank or malformed active age, watermark or chunk size,
    disables rotation alone. A valid off switch ignores the retention inputs.
    """
    if "PI_CRON_AUDIT_ROTATE" in os.environ:
        toggle = (os.environ.get("PI_CRON_AUDIT_ROTATE") or "").strip()
        if not toggle:
            log("[pi-cron] audit refused: invalid rotation arguments")
            return AuditRetention(enabled=False)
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


def generated_config_path():
    return os.path.join(os.environ.get("PI_CFG_DIR", "/etc/privacyidea"),
                        os.environ.get("PI_CFG_FILE", "pi.cfg"))


def effective_config_path():
    """The file the web application actually loads.

    Flask's from_pyfile resolves a relative PRIVACYIDEA_CONFIGFILE against the
    application package directory; mirror that instead of trusting the file
    this role generated.
    """
    configured = os.environ.get("PRIVACYIDEA_CONFIGFILE")
    if configured:
        if os.path.isabs(configured):
            return configured
        try:
            import privacyidea
        except Exception:
            return None
        return os.path.join(os.path.dirname(privacyidea.__file__), configured)
    return generated_config_path()


def load_namespace(path):
    namespace = {"__name__": "pi_cfg"}
    try:
        with open(path, "r", encoding="utf-8") as handle:
            exec(compile(handle.read(), path, "exec"), namespace)
    except (OSError, SystemExit, Exception):
        return None
    return namespace


def normalize_writers(value):
    """Return (valid, writers). Only a typed list of non-empty strings is valid."""
    if value is None:
        return True, None
    if not isinstance(value, (list, tuple)):
        return False, None
    writers = []
    for member in value:
        if not isinstance(member, str):
            return False, None
        member = member.strip()
        if not member:
            return False, None
        writers.append(member)
    return True, writers


def audit_signature_from_namespace(namespace):
    """Strict signature of the effective audit settings, or None if malformed."""
    module = namespace.get("PI_AUDIT_MODULE")
    if not isinstance(module, str) or not module:
        return None
    valid, writers = normalize_writers(namespace.get("PI_AUDIT_CONTAINER_WRITE"))
    if not valid:
        return None
    no_sign = namespace.get("PI_AUDIT_NO_SIGN")
    if not isinstance(no_sign, bool):
        return None
    paths = {}
    for key, name in (("encfile", "PI_ENCFILE"),
                      ("key_private", "PI_AUDIT_KEY_PRIVATE"),
                      ("key_public", "PI_AUDIT_KEY_PUBLIC")):
        value = namespace.get(name)
        if value is not None and not isinstance(value, str):
            return None
        paths[key] = value
    return {
        "module": module,
        "writers": writers,
        "no_sign": no_sign,
        "encfile": paths["encfile"],
        "key_private": paths["key_private"],
        "key_public": paths["key_public"],
    }


def audit_writer_allowed(signature):
    """Only the exact SQL writer, or the exact container writer whose typed
    rendered list contains it, may rotate."""
    if signature is None:
        return False
    module = signature.get("module")
    if module == SQL_AUDIT_MODULE:
        return True
    if module == CONTAINER_AUDIT_MODULE:
        writers = signature.get("writers")
        return isinstance(writers, list) and SQL_AUDIT_MODULE in writers
    return False


def parity_path():
    return os.path.join(data_dir(), PARITY_FILE_NAME)


def invalidate_audit_parity():
    try:
        os.unlink(parity_path())
    except FileNotFoundError:
        pass
    except OSError:
        return 1
    return 0


def write_audit_parity():
    """Publish the effective web audit signature as a 0600 atomic record."""
    config_path = effective_config_path()
    if not config_path:
        return 1
    try:
        info = os.stat(config_path)
    except OSError:
        return 1
    if not stat.S_ISREG(info.st_mode):
        return 1
    namespace = load_namespace(config_path)
    if namespace is None:
        return 1
    signature = audit_signature_from_namespace(namespace)
    if signature is None:
        return 1

    target = parity_path()
    payload = json.dumps(signature, sort_keys=True, separators=(",", ":")).encode("utf-8")
    descriptor = None
    temporary = None
    try:
        descriptor, temporary = tempfile.mkstemp(
            prefix=".pi_cron_audit.", suffix=".tmp", dir=data_dir())
        os.fchmod(descriptor, 0o600)
        os.write(descriptor, payload)
        os.fsync(descriptor)
        os.close(descriptor)
        descriptor = None
        os.replace(temporary, target)
        temporary = None
        os.chmod(target, 0o600)
    except OSError:
        if descriptor is not None:
            try:
                os.close(descriptor)
            except OSError:
                pass
        if temporary is not None:
            try:
                os.unlink(temporary)
            except OSError:
                pass
        return 1
    return 0


def web_audit_signature():
    """Read the web parity record, rejecting anything but a trusted 0600 file."""
    try:
        info = os.lstat(parity_path())
    except OSError:
        return None
    if not stat.S_ISREG(info.st_mode):
        return None
    if info.st_uid != os.geteuid():
        return None
    if (info.st_mode & 0o777) != 0o600:
        return None
    try:
        with open(parity_path(), "r", encoding="utf-8") as handle:
            record = json.load(handle)
    except (OSError, ValueError):
        return None
    if not isinstance(record, dict) or set(record) != PARITY_SIGNATURE_KEYS:
        return None
    if not isinstance(record.get("module"), str) or not record["module"]:
        return None
    valid, writers = normalize_writers(record.get("writers"))
    if not valid:
        return None
    record["writers"] = writers
    if not isinstance(record.get("no_sign"), bool):
        return None
    for key in ("encfile", "key_private", "key_public"):
        if record.get(key) is not None and not isinstance(record.get(key), str):
            return None
    return record


def rotation_allowed(namespace):
    """Re-evaluated for every audit dispatch: current web parity is required."""
    signature = audit_signature_from_namespace(namespace)
    if not audit_writer_allowed(signature):
        return False
    return web_audit_signature() == signature


def rendered_config():
    """Return (uri, rendered namespace) from the rendered pi.cfg."""
    path = os.environ.get("PRIVACYIDEA_CONFIGFILE") or generated_config_path()
    namespace = load_namespace(path)
    if namespace is None:
        refuse(CONFIGURATION_REFUSAL)
    uri = namespace.get("SQLALCHEMY_DATABASE_URI")
    if not uri:
        refuse(CONFIGURATION_REFUSAL)
    return uri, namespace


def acquire_lock():
    try:
        descriptor = os.open(data_dir(), os.O_RDONLY | getattr(os, "O_DIRECTORY", 0))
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

uri = sys.stdin.readline().rstrip("\n")
try:
    names = set(inspect(create_engine(uri)).get_table_names())
except Exception as exception:
    message = str(exception)
    missing_file = "unable to open database file" in message or "No such file" in message
    if uri.startswith("sqlite") and missing_file:
        print("missing-file", flush=True)
        sys.exit(2)
    print("unavailable", flush=True)
    sys.exit(3)
required = {"config", "token", "periodictask"}
if required - names:
    print("missing-tables", flush=True)
    sys.exit(2)
print("ready", flush=True)
sys.exit(0)
"""


def readonly_database_uri(uri):
    """Force read-only mode on a file-backed SQLite URL without changing its
    path resolution: relative paths stay relative, an existing native file:
    URI keeps its form, query options are preserved, and driver qualifiers such
    as sqlite+pysqlite are supported."""
    if not uri.startswith("sqlite"):
        return uri
    try:
        from sqlalchemy.engine import make_url
        url = make_url(uri)
    except Exception:
        return uri
    if url.get_backend_name() != "sqlite":
        return uri
    database = url.database
    if not database or database == ":memory:":
        return uri
    query = dict(url.query)
    query["mode"] = "ro"
    query["uri"] = "true"
    if database.startswith("file:"):
        new_database = database
    elif database.startswith("//"):
        # The image renders sqlite:////${PI_DATA_DIR}/..., which parses as //...
        new_database = "file:/" + database.lstrip("/")
    elif os.path.isabs(database):
        new_database = "file:" + database
    else:
        new_database = "file:" + database
    try:
        return url.set(database=new_database, query=query).render_as_string(hide_password=False)
    except Exception:
        return uri


def readiness(uri):
    try:
        result = subprocess.run(
            [sys.executable, "-c", READINESS_CODE],
            input=readonly_database_uri(uri) + "\n",
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            text=True, timeout=READINESS_TIMEOUT,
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
        marker = os.path.join(data_dir(), ".privacyidea_initialized")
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
    if interval_minutes is False:
        hour = 2
        interval_minutes = None
    else:
        hour = parse_audit_hour()
        if interval_minutes is not None and env_value("PI_CRON_AUDIT_HOUR") is not None:
            log("[pi-cron] warning: PI_CRON_AUDIT_INTERVAL takes precedence over PI_CRON_AUDIT_HOUR")
    if interval_minutes is not None:
        audit_spec = Spec("interval", minutes=interval_minutes)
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


def kill_process_group(child):
    try:
        os.killpg(child.pid, signal.SIGKILL)
    except OSError:
        try:
            child.kill()
        except OSError:
            pass


def _drain_stream(stream, sink):
    """Read a pipe with a bounded buffer; binary-safe and never raises."""
    try:
        while True:
            chunk = stream.read(8192)
            if not chunk:
                break
            if len(sink[0]) < OUTPUT_LIMIT_BYTES:
                sink[0] += chunk[:OUTPUT_LIMIT_BYTES - len(sink[0])]
    except (OSError, ValueError):
        pass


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
        )
    except OSError:
        log("[pi-cron] task=%s outcome=failed rc=na duration_ms=%d rows_deleted=na" % (
            task.name, int((time.monotonic() - started) * 1000)))
        return

    stdout = [b""]
    stderr = [b""]
    readers = []
    for stream, sink in ((child.stdout, stdout), (child.stderr, stderr)):
        reader = threading.Thread(target=_drain_stream, args=(stream, sink), daemon=True)
        reader.start()
        readers.append((reader, stream))

    global stopping_logged
    deadline = started + timeout
    timed_out = False
    while True:
        if child.poll() is not None:
            break
        if time.monotonic() >= deadline:
            kill_process_group(child)
            timed_out = True
            break
        if stopping and not stopping_logged:
            stopping_logged = True
            log("[pi-cron] stopping: task=%s unfinished; waiting for completion" % task.name)
        time.sleep(0.1)

    # Reading finishes when the direct child closes its pipes. A same-group
    # descendant can keep them open past the task deadline, so the remaining
    # deadline also bounds the drain; the group is killed if it expires.
    for reader, _stream in readers:
        remaining = max(0.0, deadline - time.monotonic())
        reader.join(timeout=remaining + 0.1)
    if any(reader.is_alive() for reader, _stream in readers):
        kill_process_group(child)
        timed_out = True
        for reader, stream in readers:
            try:
                stream.close()
            except (OSError, ValueError):
                pass
            reader.join(timeout=5)
    try:
        child.wait(timeout=5)
    except subprocess.TimeoutExpired:
        try:
            child.kill()
        except OSError:
            pass
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass
    for _, stream in readers:
        try:
            stream.close()
        except (OSError, ValueError):
            pass

    duration_ms = int((time.monotonic() - started) * 1000)
    if timed_out:
        log("[pi-cron] warning: task=%s exceeded timeout=%ss" % (task.name, timeout))
        log("[pi-cron] task=%s outcome=timeout rc=na duration_ms=%d rows_deleted=na" % (
            task.name, duration_ms))
        return

    returncode = child.returncode
    if task.name == "audit" and returncode == 0:
        combined = (stdout[0] + stderr[0]).decode("utf-8", "replace")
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


def is_due(task, now, now_mono):
    if not task.enabled:
        return False
    if task.spec.kind == "interval":
        return task.due_mono <= now_mono
    return task.due <= now


def due_sort_key(task, tasks, now, now_mono):
    if task.spec.kind == "interval":
        projected = now + datetime.timedelta(seconds=task.due_mono - now_mono)
    else:
        projected = task.due
    return (projected, tasks.index(task))


def advance_after_dispatch(task, now, now_mono):
    """Advance only the task that just ran; every other due task stays pending."""
    if task.spec.kind == "interval":
        step = task.spec.minutes * 60
        if task.due_mono <= now_mono:
            missed = int((now_mono - task.due_mono) // step) + 1
            task.due_mono += missed * step
    else:
        task.due = task.spec.next_after(now)


def dispatch_due(tasks, now, now_mono, timeout, audit_allowed, runner=run_task):
    """Dispatch at most one due task; audit permission is evaluated per dispatch."""
    due_tasks = [task for task in tasks if is_due(task, now, now_mono)]
    if not due_tasks:
        return None
    due_tasks.sort(key=lambda task: due_sort_key(task, tasks, now, now_mono))
    task = due_tasks[0]
    advance_after_dispatch(task, now, now_mono)
    if task.name == "audit":
        allowed = audit_allowed() if callable(audit_allowed) else bool(audit_allowed)
    else:
        allowed = True
    runner(task, timeout, allowed)
    return task.name


def seconds_until_due(tasks, now, now_mono):
    waits = []
    for task in tasks:
        if not task.enabled:
            continue
        if task.spec.kind == "interval":
            waits.append(task.due_mono - now_mono)
        else:
            waits.append((task.due - now).total_seconds())
    return min(waits) if waits else 0.2


def initialise_schedule(tasks, now, now_mono):
    for task in tasks:
        if task.spec.kind == "interval":
            task.due_mono = now_mono + task.spec.minutes * 60
        else:
            task.due = task.spec.next_after(now)


def main():
    global stopping
    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, on_term)

    lock_descriptor = acquire_lock()
    uri, namespace = rendered_config()
    timeout, tasks = build_tasks()
    readiness(uri)

    now = datetime.datetime.now(UTC)
    now_mono = time.monotonic()
    initialise_schedule(tasks, now, now_mono)
    log(start_line(tasks))

    try:
        while not stopping:
            now = datetime.datetime.now(UTC)
            now_mono = time.monotonic()
            dispatched = dispatch_due(
                tasks, now, now_mono, timeout, lambda: rotation_allowed(namespace))
            if stopping:
                os.close(lock_descriptor)
                sys.exit(0)
            if dispatched is None:
                time.sleep(min(0.2, max(0.0, seconds_until_due(tasks, now, now_mono))))
    finally:
        try:
            os.close(lock_descriptor)
        except OSError:
            pass


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--write-audit-parity":
        sys.exit(write_audit_parity())
    if len(sys.argv) > 1 and sys.argv[1] == "--invalidate-audit-parity":
        sys.exit(invalidate_audit_parity())
    main()
