#!/opt/privacyidea/bin/python
"""Own managed schema mutation while the app and database locks are held."""

from contextlib import contextmanager
import fcntl
import hashlib
from importlib.util import find_spec
import os
from pathlib import Path
import runpy
import signal
import stat
import subprocess
import sys
from urllib.parse import quote

from alembic.runtime.migration import MigrationContext
from alembic.script import ScriptDirectory
from sqlalchemy import MetaData, Table, create_engine, inspect, select, text
from sqlalchemy.engine import make_url


LOCK_FILE = ".privacyidea-init.lock"
MARKER = ".privacyidea_initialized"
REQUIRED_TABLES = {"admin", "config", "token", "periodictask", "alembic_version"}
KEY_FIELDS = ("PI_ENCFILE", "PI_AUDIT_KEY_PRIVATE", "PI_AUDIT_KEY_PUBLIC")


class Refusal(Exception):
    pass


def interrupted(_signal, _frame):
    raise Refusal("interrupted; inspect for partial writes before retrying")


@contextmanager
def exclusion(root, url):
    try:
        descriptor = os.open(root / LOCK_FILE, os.O_CREAT | os.O_NOFOLLOW | os.O_RDWR, 0o600)
        with os.fdopen(descriptor, "rb") as handle:
            identity = os.fstat(handle.fileno())
            if not stat.S_ISREG(identity.st_mode) or identity.st_nlink != 1:
                raise Refusal("invalid application lock file")
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise Refusal("application state is locked") from None
            if url.get_backend_name() == "sqlite":
                yield lambda: None
                return
            if url.get_backend_name() not in {"mysql", "mariadb"} or not url.database:
                raise Refusal("unsupported managed database backend")
            engine = create_engine(url)
            try:
                with engine.connect() as connection:
                    name = "pi-init:" + hashlib.sha256(url.database.encode()).hexdigest()[:48]
                    if connection.execute(text("SELECT GET_LOCK(:name, 0)"), {"name": name}).scalar() != 1:
                        raise Refusal("database initialization lock unavailable")

                    def check():
                        try:
                            owns_lock = connection.execute(
                                text("SELECT IS_USED_LOCK(:name) = CONNECTION_ID()"), {"name": name}
                            ).scalar()
                        except Exception:
                            raise Refusal("database initialization lock lost") from None
                        if owns_lock != 1:
                            raise Refusal("database initialization lock lost")

                    yield check
            finally:
                engine.dispose()
    except OSError:
        raise Refusal("application state lock unavailable") from None


def run_stage(stage, command, check, *, canary=False):
    check()
    with subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                          start_new_session=True) as child:
        try:
            while True:
                try:
                    code = child.wait(timeout=0.5)
                    break
                except subprocess.TimeoutExpired:
                    check()
        except BaseException:
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGTERM)
                try:
                    child.wait(timeout=30)
                except subprocess.TimeoutExpired:
                    os.killpg(child.pid, signal.SIGKILL)
                    child.wait()
            raise
    check()
    if code:
        if canary:
            print("Managed init refused: canary verification failed.", file=sys.stderr)
            raise SystemExit(2)
        raise Refusal(f"{stage} failed; inspect for partial writes before retrying")


def inspect_schema(url):
    if url.get_backend_name() == "sqlite":
        path = Path("/" + url.database.lstrip("/")) if url.database and url.database.startswith("/") else Path()
        if not path.is_file():
            if os.path.lexists(path):
                raise Refusal("SQLite target is not a regular file")
            return set(), (), False, False
        uri = f"sqlite:///file:{quote(str(path), safe='/')}?mode=ro&uri=true"
    else:
        uri = url
    engine = create_engine(uri)
    try:
        with engine.connect() as connection:
            catalog = inspect(connection)
            tables = set(catalog.get_table_names())
            if catalog.get_view_names():
                tables.add("<view>")
            heads = MigrationContext.configure(connection).get_current_heads()
            admin = "admin" in tables and bool(
                connection.execute(text("SELECT 1 FROM admin LIMIT 1")).first()
            )
            canary = False
            if "config" in tables:
                config_table = Table("config", MetaData(), autoload_with=connection)
                canary = connection.execute(
                    select(config_table.c.Key).where(config_table.c.Key == "__enckey_canary_v1")
                ).scalar_one_or_none() is not None
            return tables, heads, admin, canary
    finally:
        engine.dispose()


def require_keys(config):
    for name in KEY_FIELDS:
        path = Path(config[name])
        if not path.is_file() or not os.access(path, os.R_OK) or not path.stat().st_size:
            raise Refusal("required key missing")


def initialize(mode):
    configuration = runpy.run_path("/usr/local/bin/privacyidea-managed-config.py")
    config = configuration["read_config"](os.environ["PRIVACYIDEA_CONFIGFILE"])
    configuration["admit"](config)
    root = Path(config["PI_DATA_DIR"]).resolve()
    with open("/proc/self/mountinfo", encoding="utf-8") as mounts:
        # mountinfo encodes whitespace and backslash in mountpoint fields.
        encoded = "".join(
            chr(92) + format(ord(character), "03o")
            if ord(character) in (9, 10, 32, 92) else character
            for character in str(root)
        )
        mounted = any(line.split()[4] == encoded for line in mounts)
    if not mounted:
        raise Refusal("application state is not a dedicated mount")
    url = make_url(config["SQLALCHEMY_DATABASE_URI"])
    if url.get_backend_name() == "sqlite":
        path = Path("/" + url.database.lstrip("/")) if url.database and url.database.startswith("/") else Path()
        if not path.is_absolute() or path != path.resolve() or root not in path.parents or url.query:
            raise Refusal("unsupported SQLite target")
        url = url.set(database=str(path))
    migrations = Path(find_spec("privacyidea").origin).parent / "migrations"
    graph = ScriptDirectory(str(migrations))
    head = graph.get_current_head()
    if not head:
        raise Refusal("installed migration head unavailable")
    canary_command = [sys.executable, "/usr/local/bin/enckey-canary.py"]

    with exclusion(root, url) as check:
        tables, revisions, admin, canary = inspect_schema(url)
        if not tables and not revisions:
            if mode != "ordinary" or os.environ.get("PI_SKIP_BOOTSTRAP") == "true":
                raise Refusal("empty schema is not eligible for this invocation")
            if any(entry.name != LOCK_FILE for entry in root.iterdir()):
                raise Refusal("empty database has retained application state")
            username = os.environ.get("PI_ADMIN_USER")
            password = os.environ.get("PI_ADMIN_PASSWORD")
            if not username or not password:
                raise Refusal("required bootstrap admin input unavailable")
            for name in KEY_FIELDS:
                Path(config[name]).parent.mkdir(parents=True, exist_ok=True)
            run_stage("encryption key creation", ["pi-manage", "setup", "create_enckey"], check)
            run_stage("schema creation", ["pi-manage", "setup", "create_tables"], check)
            run_stage("audit key creation", ["pi-manage", "setup", "create_audit_keys"], check)
            run_stage("admin creation", ["pi-manage", "admin", "add", username, "--password", password], check)
            require_keys(config)
            run_stage("canary creation", [*canary_command, "install"], check, canary=True)
        else:
            if not REQUIRED_TABLES <= tables or len(revisions) != 1 or not admin:
                raise Refusal("incomplete schema or administrator; recover the state pair")
            require_keys(config)
            if not canary:
                raise Refusal("existing database has no verified canary; recover the state pair")
            if revisions != (head,):
                list(graph.iterate_revisions(head, revisions[0]))
                if mode != "upgrade":
                    raise Refusal("pending schema migration; use the controlled upgrade")
            run_stage("canary verification", [*canary_command, "verify"], check, canary=True)
            if revisions != (head,):
                run_stage("schema migration", ["privacyidea-schema-upgrade", "-d", str(migrations)], check)

        tables, revisions, admin, canary = inspect_schema(url)
        if not REQUIRED_TABLES <= tables or revisions != (head,) or not admin or not canary:
            raise Refusal("final schema, administrator or canary state incomplete")
        require_keys(config)
        run_stage("canary verification", [*canary_command, "verify"], check, canary=True)
        check()
        marker = root / MARKER
        if not marker.is_file():
            marker.touch(exist_ok=False)


def main():
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGINT, interrupted)
    try:
        if os.environ.get("PI_MANAGED_ROLE") != "init" or sys.argv[1:] not in ([], ["upgrade"]):
            raise Refusal("invalid initializer invocation")
        initialize("upgrade" if sys.argv[1:] else "ordinary")
    except Refusal as error:
        print(f"Managed init refused: {error}.", file=sys.stderr)
        return 1
    except Exception:
        print("Managed init refused: target, schema or exclusion could not be verified.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
