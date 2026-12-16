"""Web-worker ownership and supervision of scheduled SQL audit retention."""
import contextlib
import datetime
import fcntl
import io
import json
import os
import re
import signal
import stat
import subprocess
import sys
import threading
import time
from urllib.parse import quote, unquote, urlsplit

SQL = "privacyidea.lib.auditmodules.sqlaudit"
CONTAINER = "privacyidea.lib.auditmodules.containeraudit"
DISABLED = "start timezone=UTC audit=disabled"
MAX_INPUT = 65536
MAX_TIMEOUT = 10 * 366 * 86400


def log(line):
    print("[pi-cron] " + line, flush=True)


def decimal(value):
    if not re.fullmatch("[0-9]+", value.strip()):
        raise ValueError
    n = int(value)
    if n <= 0:
        raise ValueError
    return n


def retention():
    env = os.environ
    enabled = env.get("PI_CRON_AUDIT_ROTATE", "true").strip().lower()
    if enabled in ("false", "0", "no"):
        return None
    if enabled not in ("true", "1", "yes"):
        raise ValueError
    if "PI_CRON_AUDIT_AGE" in env:
        args = ["--age", str(decimal(env["PI_CRON_AUDIT_AGE"]))]
    else:
        high = decimal(env.get("PI_CRON_AUDIT_HIGHWATERMARK", "50000"))
        low = decimal(env.get("PI_CRON_AUDIT_LOWWATERMARK", "25000"))
        if low >= high:
            raise ValueError
        args = ["-hw", str(high), "-lw", str(low)]
    if "PI_CRON_AUDIT_CHUNKSIZE" in env:
        args.extend(["--chunksize", str(decimal(env["PI_CRON_AUDIT_CHUNKSIZE"]))])
    return args


def accepts_writer(config):
    module = config.get("PI_AUDIT_MODULE")
    writers = config.get("PI_AUDIT_CONTAINER_WRITE")
    return module == SQL or (
        module == CONTAINER and config.get("PI_AUDIT_CONTAINER_WRITE_INPUT_VALID") is True
        and isinstance(writers, list) and SQL in writers
        and all(isinstance(w, str) and all(p.isidentifier() for p in w.split(".")) for w in writers)
    )


def schedule():
    env = os.environ
    if "PI_CRON_AUDIT_INTERVAL" in env:
        match = re.fullmatch(r"([0-9]+)([mhd]?)", env["PI_CRON_AUDIT_INTERVAL"].strip().lower())
        try:
            minutes = decimal(match[1]) * {"": 1, "m": 1, "h": 60, "d": 1440}[match[2]] if match else 0
            if not 0 < minutes <= 10 * 366 * 1440:
                raise ValueError
        except ValueError:
            log("warning: invalid PI_CRON_AUDIT_INTERVAL; using 02:00Z")
            return 0, 2
        if "PI_CRON_AUDIT_HOUR" in env:
            log("warning: PI_CRON_AUDIT_INTERVAL takes precedence over PI_CRON_AUDIT_HOUR")
        return minutes, 0
    raw = env.get("PI_CRON_AUDIT_HOUR", "2").strip()
    if not re.fullmatch(r"[0-9]{1,2}", raw) or int(raw) > 23:
        log("warning: invalid PI_CRON_AUDIT_HOUR; using 2")
        return 0, 2
    return 0, int(raw)


def _external_destination(url, options, backend):
    query = url.query
    for value in query.values():
        if not isinstance(value, str):
            raise ValueError
    connect_args = options.get("connect_args", {})
    if not isinstance(connect_args, dict):
        raise ValueError
    if backend in ("postgresql", "postgres"):
        forbidden = {"host", "hostaddr", "port", "dbname", "database", "user",
                     "password", "passfile", "service", "options", "dsn"}
        db_keys = ("dbname",)
    elif backend in ("mysql", "mariadb"):
        forbidden = {"host", "port", "db", "database", "user", "passwd",
                     "password", "unix_socket"}
        db_keys = ("db",)
    else:
        raise ValueError
    if forbidden & set(connect_args):
        raise ValueError
    host = query.get("host")
    if host is None:
        host = url.host
    database = None
    for key in db_keys:
        if key in query:
            database = query[key]
            break
    if database is None:
        database = url.database
    for value in (host, database):
        if not isinstance(value, str) or not value.strip() or "," in value or any(ch.isspace() for ch in value):
            raise ValueError
    if "port" in query:
        port = query["port"]
        if not isinstance(port, str) or not port.isdigit():
            raise ValueError
    if "hostaddr" in query:
        hostaddr = query["hostaddr"]
        if not isinstance(hostaddr, str) or not hostaddr.strip() or "," in hostaddr or any(ch.isspace() for ch in hostaddr):
            raise ValueError
    env = os.environ
    if backend in ("postgresql", "postgres"):
        if any(key.startswith("PG") for key in env):
            raise ValueError
    elif any(key.startswith("MYSQL_") or key.startswith("MARIADB_") for key in env):
        raise ValueError
    return url, host, database


def destinations(uri, options):
    from sqlalchemy.engine import make_url
    from sqlalchemy.util import asbool
    if not isinstance(uri, str) or not uri.strip() or any(ch in uri for ch in "\t\r\n\x00"):
        raise ValueError
    url = make_url(uri)
    backend = url.get_backend_name()
    if backend != "sqlite":
        _external_destination(url, options, backend)
        return uri, uri
    if url.get_driver_name() != "pysqlite":
        raise ValueError
    path = url.database
    if not isinstance(path, str) or not path:
        raise ValueError
    query = dict(url.query)
    connect_args = options.get("connect_args", {})
    if not isinstance(connect_args, dict) or {"uri", "database"} & connect_args.keys():
        raise ValueError
    try:
        uri_mode = bool(asbool(query.pop("uri", "false")))
    except Exception as exc:
        raise ValueError from exc
    if query.pop("mode", "rw") not in ("rw", "rwc"):
        raise ValueError
    if set(query) - {"timeout", "check_same_thread", "cached_statements"}:
        raise ValueError
    if uri_mode:
        if not path.startswith("file:"):
            raise ValueError
        target = urlsplit(path)
        if target.scheme != "file" or target.netloc or target.query or target.fragment or path != "file:" + target.path:
            raise ValueError
        path = unquote(target.path, errors="strict")
    else:
        if path.lower().startswith("file:"):
            raise ValueError
    if not os.path.isabs(path) or "\x00" in path or not os.path.isfile(path):
        raise ValueError
    encoded = quote("/" + path.lstrip("/"), safe="/")
    if unquote(encoded) != "/" + path.lstrip("/"):
        raise ValueError
    def build(mode):
        return str(url.set(database="file:" + encoded, query=dict(query, uri="true", mode=mode)))
    return build("ro"), build("rw")


def payload(config, args):
    uri = config["PI_AUDIT_SQL_URI"] if "PI_AUDIT_SQL_URI" in config else config.get("SQLALCHEMY_DATABASE_URI")
    if "PI_AUDIT_SQL_OPTIONS" in config:
        options = config["PI_AUDIT_SQL_OPTIONS"]
    else:
        options = config.get("SQLALCHEMY_ENGINE_OPTIONS", {})
    if not isinstance(uri, str) or not uri.strip() or not isinstance(options, dict):
        raise ValueError
    if json.loads(json.dumps(options, allow_nan=False)) != options:
        raise ValueError
    destinations(uri, options)
    data = json.dumps([config["PI_AUDIT_MODULE"], uri, options, args]).encode()
    if len(data) > MAX_INPUT:
        raise ValueError
    return data


def lock():
    path = os.path.join(os.environ.get("PI_DATA_DIR", "/data/privacyidea"), ".pi_audit_rotation.lock")
    flags = os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW
    try:
        fd = os.open(path, flags)
    except FileNotFoundError:
        fd = os.open(path, flags | os.O_CREAT, 0o600)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o600 or info.st_uid != os.getuid() or info.st_size:
            raise ValueError
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return fd
    except BaseException:
        os.close(fd)
        raise


def next_daily_slot(now, hour):
    slot = now.replace(hour=hour, minute=0, second=0, microsecond=0)
    if slot <= now:
        slot += datetime.timedelta(days=1)
    return slot


class Rotation:
    def __init__(self, worker, data, minutes, hour, fd):
        self.worker = worker
        self.data = data
        self.fd = fd
        self.minutes = minutes
        self.hour = hour
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self.timer, daemon=True)
        try:
            timeout = decimal(os.getenv("PI_CRON_TASK_TIMEOUT", "3600"))
            if timeout > MAX_TIMEOUT:
                raise ValueError
            self.timeout = timeout
        except ValueError:
            self.timeout = 3600
            log("warning: invalid PI_CRON_TASK_TIMEOUT; using 3600")

    def now_utc(self):
        return datetime.datetime.now(datetime.timezone.utc)

    def mono(self):
        return time.monotonic()

    def timer(self):
        interval = self.minutes * 60
        if interval:
            due = self.mono() + interval
            while self.worker.alive and not self.stop.is_set():
                remaining = due - self.mono()
                if remaining <= 0:
                    self.run()
                    elapsed = max(0, self.mono() - due)
                    due += (int(elapsed // interval) + 1) * interval
                    continue
                self.stop.wait(min(remaining, 1))
            return
        slot = next_daily_slot(self.now_utc(), self.hour)
        while self.worker.alive and not self.stop.is_set():
            now = self.now_utc()
            remaining = (slot - now).total_seconds()
            if remaining <= 0:
                self.run()
                slot = next_daily_slot(max(now, slot), self.hour)
                continue
            self.stop.wait(min(remaining, 1))

    def run(self):
        start = time.monotonic()
        deadline = start + self.timeout
        result, rc, rows = "failed", "na", "unknown"
        try:
            with subprocess.Popen(["/opt/privacyidea/bin/python", __file__, str(deadline)], env={}, pass_fds=(self.fd,),
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                  start_new_session=True) as child:
                data = self.data
                announced = False
                while True:
                    if not announced and (self.stop.is_set() or not self.worker.alive):
                        log("stopping: task=audit unfinished; waiting for completion")
                        announced = True
                    try:
                        output, _ = child.communicate(data, timeout=min(0.2, max(0, deadline - time.monotonic())))
                        break
                    except subprocess.TimeoutExpired:
                        data = None
                        if time.monotonic() >= deadline:
                            with contextlib.suppress(ProcessLookupError):
                                os.killpg(child.pid, signal.SIGKILL)
                            output, _ = child.communicate()
                            break
                rc = child.returncode
                if rc < 0 and time.monotonic() >= deadline:
                    result = "timeout"
                    log(f"warning: task=audit exceeded timeout={self.timeout}s")
                elif rc == 0 and re.fullmatch(rb"(unknown|[0-9]+)\n", output):
                    rows = output.strip().decode()
                    result = "nothing-to-rotate" if rows == "0" else "ok"
                elif rc in (3, 4):
                    log("audit refused: " + ("audit schema missing" if rc == 3 else "database unavailable"))
                    rc = "na"
        except OSError:
            pass
        ms = int((time.monotonic() - start) * 1000)
        log(f"task=audit outcome={result} rc={rc} duration_ms={ms} rows_deleted={rows}")


def start(worker):
    config = worker.wsgi.config
    try:
        args = retention()
    except ValueError:
        log("audit refused: invalid rotation arguments")
        args = None
    if args is None:
        log(DISABLED)
        return
    if not accepts_writer(config):
        log(DISABLED)
        log("task=audit outcome=nothing-to-rotate rc=na duration_ms=0 rows_deleted=0")
        return
    try:
        data = payload(config, args)
    except Exception:
        log("audit refused: unsafe destination or engine options")
        log(DISABLED)
        return
    minutes, hour = schedule()
    try:
        fd = lock()
    except (OSError, ValueError) as exc:
        log("audit refused: " + ("another worker holds rotation" if isinstance(exc, BlockingIOError) else "cannot lock rotation"))
        log(DISABLED)
        return
    try:
        owner = Rotation(worker, data, minutes, hour, fd)
        owner.thread.start()
        worker.audit_rotation = owner
    except BaseException:
        os.close(fd)
        raise
    frequency = f"every:{minutes}m" if minutes else f"daily@{hour:02d}:00Z"
    log("start timezone=UTC audit=enabled/" + frequency)


class CountOutput(io.TextIOBase):
    def __init__(self, args):
        self.partial = ""
        self.rows = None
        self.high = int(args[1]) if args[0] == "-hw" else None

    def flush(self):
        pass

    def write(self, chunk):
        if not isinstance(chunk, str):
            raise TypeError("expected text")
        for part in chunk.splitlines(keepends=True):
            self.partial = (self.partial + part)[:512]
            if part.endswith("\n"):
                line = self.partial.rstrip("\n")
                self.partial = ""
                deleted = re.fullmatch(r"([0-9]+) entries deleted\.", line)
                count = re.fullmatch(r"The log audit log has ([0-9]+) entries, the last one is [0-9]+", line)
                if deleted:
                    self.rows = (self.rows or 0) + int(deleted[1])
                elif count and self.high is not None and int(count[1]) <= self.high:
                    self.rows = 0
        return len(chunk)


def arm_deadline(deadline):
    """Arm a Linux kernel timer. SIGKILL works even inside a blocked driver."""
    import ctypes

    class Sigevent(ctypes.Structure):
        # Linux sigval_t is pointer-sized. SIGEV_SIGNAL is zero.
        _fields_ = [("value", ctypes.c_void_p), ("signo", ctypes.c_int),
                    ("notify", ctypes.c_int), ("padding", ctypes.c_char * 48)]

    class Timespec(ctypes.Structure):
        _fields_ = [("seconds", ctypes.c_long), ("nanoseconds", ctypes.c_long)]

    class Itimerspec(ctypes.Structure):
        _fields_ = [("interval", Timespec), ("value", Timespec)]

    libc = ctypes.CDLL(None, use_errno=True)
    timer = ctypes.c_void_p()
    event = Sigevent(signo=signal.SIGKILL)
    if libc.timer_create(time.CLOCK_MONOTONIC, ctypes.byref(event), ctypes.byref(timer)):
        raise OSError(ctypes.get_errno(), "timer_create")
    seconds, nanos = divmod(int(deadline * 1_000_000_000), 1_000_000_000)
    expiry = Itimerspec(value=Timespec(seconds, nanos))
    if libc.timer_settime(timer, 1, ctypes.byref(expiry), None):  # TIMER_ABSTIME
        raise OSError(ctypes.get_errno(), "timer_settime")


def child_main():
    arm_deadline(float(sys.argv[1]))
    module, uri, options, args = json.loads(sys.stdin.buffer.read(MAX_INPUT + 1))
    # Reserve stdout exclusively for a validated result, even for native driver writes.
    with os.fdopen(os.dup(1), "w") as result, open(os.devnull, "w") as null:
        os.dup2(null.fileno(), 1)
        from flask import Flask
        from sqlalchemy import create_engine, inspect
        from privacyidea.cli.pimanage.audit import rotate_audit
        try:
            inspection, writable = destinations(uri, options)
            engine = create_engine(inspection, **options)
            try:
                if "pidea_audit" not in inspect(engine).get_table_names():
                    return 3
            finally:
                engine.dispose()
        except Exception:
            return 4
        app = Flask(__name__)
        app.config.update(PI_AUDIT_MODULE=module, SQLALCHEMY_DATABASE_URI=writable,
                          PI_AUDIT_SQL_URI=writable, PI_AUDIT_SQL_OPTIONS=options)
        counts = CountOutput(args)
        with app.app_context(), contextlib.redirect_stdout(counts):
            rotate_audit.main(args=args, prog_name="rotate", standalone_mode=False)
        print("unknown" if counts.rows is None else counts.rows, file=result)
    return 0


if __name__ == "__main__":
    sys.exit(child_main())
