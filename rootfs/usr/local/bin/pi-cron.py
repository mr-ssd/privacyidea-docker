#!/opt/privacyidea/bin/python
"""Maintenance scheduler role for the privacyIDEA image.

Selected by the entrypoint when PI_CRON_MODE is exactly "true". It reads the
configuration the web role rendered, holds a non-blocking lock on the shared
data directory, checks once that the database is ready, and then runs the
maintenance task table on UTC schedules. Every task runs in its own process
group with a wall-clock timeout. On SIGTERM no new task starts; a running task
is allowed to finish and the scheduler exits after it.

Child output is never logged.
"""
import datetime
import fcntl
import os
import signal
import subprocess
import sys
import threading
import time
from dataclasses import dataclass, field
from urllib.parse import quote, unquote

UTC = datetime.timezone.utc
READINESS_TIMEOUT = 30
DEFAULT_TASK_TIMEOUT = 3600
MAX_TASK_TIMEOUT = 10 * 366 * 86400
OUTPUT_LIMIT_BYTES = 64 * 1024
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
    if parsed <= 0 or parsed > MAX_TASK_TIMEOUT:
        log("[pi-cron] warning: invalid %s; using %d" % (name, default))
        return default
    return parsed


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


def generated_config_path():
    return os.path.join(os.environ.get("PI_CFG_DIR", "/etc/privacyidea"),
                        os.environ.get("PI_CFG_FILE", "pi.cfg"))


def load_namespace(path):
    namespace = {"__name__": "pi_cfg"}
    try:
        with open(path, "r", encoding="utf-8") as handle:
            exec(compile(handle.read(), path, "exec"), namespace)
    except (OSError, SystemExit, Exception):
        return None
    return namespace


def rendered_config():
    """Read the database URI from the private rendered pi.cfg."""
    path = os.environ.get("PRIVACYIDEA_CONFIGFILE") or generated_config_path()
    namespace = load_namespace(path)
    if namespace is None:
        refuse(CONFIGURATION_REFUSAL)
    uri = namespace.get("SQLALCHEMY_DATABASE_URI")
    if not uri:
        refuse(CONFIGURATION_REFUSAL)
    return uri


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


def instance_path():
    from flask import Flask
    return Flask("privacyidea.app").instance_path


def readonly_database_uri(uri):
    """Mirror the maintenance app's SQLite URL resolution and force a
    non-creating read-only URI for inspection."""
    if not uri.startswith("sqlite"):
        return uri
    from sqlalchemy.engine import make_url
    from sqlalchemy.util import asbool
    try:
        url = make_url(uri)
    except Exception as exc:
        raise ValueError("invalid SQLite URL") from exc
    if url.get_backend_name() != "sqlite":
        return uri
    database = url.database
    if database is None or database in ("", ":memory:"):
        return uri
    query = dict(url.query)
    if any(not isinstance(value, str) for value in query.values()):
        raise ValueError("ambiguous SQLite query parameters")
    try:
        uri_mode = bool(asbool(query.get("uri", "false")))
    except Exception as exc:
        raise ValueError("invalid SQLite URI flag") from exc
    raw_mode = query.get("mode")
    if raw_mode is not None and raw_mode.strip().lower() == "memory":
        raise ValueError("in-memory SQLite URI cannot be inspected as a file")
    if uri_mode:
        if not database.startswith("file:"):
            raise ValueError("ambiguous SQLite URI")
        raw = database[5:]
        if not raw:
            raise ValueError("empty SQLite URI path")
        if raw == ":memory:" or unquote(raw, errors="strict") == ":memory:":
            raise ValueError("in-memory SQLite URI cannot be inspected as a file")
        if os.path.isabs(raw):
            new_database = database
        else:
            new_database = "file:" + os.path.join(instance_path(), raw)
    else:
        if database.lower().startswith("file:"):
            raise ValueError("ambiguous SQLite path")
        path = database if os.path.isabs(database) else os.path.join(instance_path(), database)
        canonical = "/" + path.lstrip("/")
        encoded = quote(canonical, safe="/")
        if unquote(encoded) != canonical:
            raise ValueError("SQLite path encoding is not lossless")
        new_database = "file:" + encoded
    query["uri"] = "true"
    query["mode"] = "ro"
    try:
        return url.set(database=new_database, query=query).render_as_string(hide_password=False)
    except Exception as exc:
        raise ValueError("SQLite URL conversion failed") from exc


def readiness(uri):
    try:
        probe_uri = readonly_database_uri(uri)
    except Exception:
        refuse("[pi-cron] refused: database unavailable")
    try:
        result = subprocess.run(
            [sys.executable, "-c", READINESS_CODE],
            input=probe_uri + "\n",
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
    if os.environ.get("PI_MANAGED_ROLE") == "cron" or os.environ.get("PI_SKIP_BOOTSTRAP") != "true":
        marker = os.path.join(data_dir(), ".privacyidea_initialized")
        if not os.path.isfile(marker):
            refuse("[pi-cron] refused: web bootstrap incomplete")


def build_tasks():
    timeout = parse_positive_int("PI_CRON_TASK_TIMEOUT", DEFAULT_TASK_TIMEOUT)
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


def run_task(task, timeout):
    started = time.monotonic()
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
        log("[pi-cron] task=%s outcome=timeout rc=%d duration_ms=%d rows_deleted=na" % (
            task.name, child.returncode, duration_ms))
        return

    returncode = child.returncode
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


def dispatch_due(tasks, now, now_mono, timeout, runner=run_task):
    """Dispatch at most one due task."""
    due_tasks = [task for task in tasks if is_due(task, now, now_mono)]
    if not due_tasks:
        return None
    due_tasks.sort(key=lambda task: due_sort_key(task, tasks, now, now_mono))
    task = due_tasks[0]
    advance_after_dispatch(task, now, now_mono)
    runner(task, timeout)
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
    uri = rendered_config()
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
                tasks, now, now_mono, timeout)
            if stopping:
                break
            if dispatched is None:
                time.sleep(min(0.2, max(0.0, seconds_until_due(tasks, now, now_mono))))
    finally:
        try:
            os.close(lock_descriptor)
        except OSError:
            pass


if __name__ == "__main__":
    if len(sys.argv) != 1:
        sys.exit(2)
    main()
