#!/opt/privacyidea/bin/python
"""Inspect migration and verifier prerequisites without starting privacyIDEA."""

from contextlib import contextmanager, redirect_stdout
import json
import os
from pathlib import Path
import runpy
import sys
from urllib.parse import quote

from alembic.migration import MigrationContext
from sqlalchemy import MetaData, Table, create_engine, func, select
from sqlalchemy.engine import make_url


KEY_FIELDS = ("PI_ENCFILE", "PI_AUDIT_KEY_PRIVATE", "PI_AUDIT_KEY_PUBLIC")


@contextmanager
def read_connection(uri):
    url = make_url(uri)
    backend = url.get_backend_name()
    if backend == "sqlite":
        if not url.database or not Path(url.database).is_absolute() or url.query:
            raise ValueError("unsupported SQLite target")
        path = "/" + url.database.lstrip("/")
        target = f"sqlite:///file:{quote(path, safe='/')}?mode=ro&uri=true"
    elif backend in ("mariadb", "mysql"):
        target = url
    else:
        raise ValueError("unsupported database backend")
    engine = create_engine(target)
    try:
        with engine.connect() as connection:
            if backend != "sqlite":
                connection.exec_driver_sql("START TRANSACTION READ ONLY")
            yield connection
    finally:
        engine.dispose()


def presence(check):
    try:
        return "available" if check() else "absent"
    except Exception:
        return "unknown"


def has_hotp(connection):
    token = Table("token", MetaData(), autoload_with=connection)
    return connection.scalar(select(token.c.id).where(func.lower(token.c.tokentype) == "hotp").limit(1)) is not None


def has_signed_audit(uri):
    with read_connection(uri) as connection:
        audit = Table("pidea_audit", MetaData(), autoload_with=connection)
        return connection.scalar(select(audit.c.id).where(func.length(func.trim(audit.c.signature)) > 0).limit(1)) is not None


def inspect(config):
    for field in KEY_FIELDS:
        path = Path(config[field])
        if not path.is_absolute() or not path.is_file():
            raise ValueError("required key is missing")
        with path.open("rb") as key:
            if not key.read(1):
                raise ValueError("required key is empty")

    uri = config["SQLALCHEMY_DATABASE_URI"]
    with read_connection(uri) as connection:
        heads = MigrationContext.configure(connection).get_current_heads()
        if len(heads) != 1:
            raise ValueError("expected one installed database revision")
        canary = Table("config", MetaData(), autoload_with=connection)
        has_canary = connection.scalar(
            select(canary.c.Key).where(canary.c.Key == "__enckey_canary_v1")
        ) is not None
        hotp = presence(lambda: has_hotp(connection))

    signing = config.get("PI_AUDIT_NO_SIGN", False)
    url = make_url(uri)
    database = url.database
    if url.get_backend_name() == "sqlite":
        database = str(Path("/" + database.lstrip("/")).resolve())
    return {
        "identity": {
            "database": [url.drivername, url.username, url.host, url.port, database],
            "state": str(Path(config.get("PI_DATA_DIR", os.environ.get("PI_DATA_DIR", "/data/privacyidea"))).resolve()),
            "keys": {name: str(Path(config[name]).resolve()) for name in KEY_FIELDS},
        },
        "revision": heads[0],
        "canary_present": has_canary,
        "hotp": hotp,
        "historical_audit": presence(lambda: has_signed_audit(config.get("PI_AUDIT_SQL_URI", uri))),
        "new_audit": {False: "available", True: "absent"}[signing] if isinstance(signing, bool) else "unknown",
    }


def inherit_web_environment(expected_config):
    """Use the environment of the isolated Gunicorn worker's parent."""
    children = Path("/proc/1/task/1/children").read_text(encoding="ascii").split()
    pid, = children
    process = Path("/proc") / pid
    arguments = (process / "cmdline").read_bytes().split(b"\0")
    if not any(b"gunicorn" in Path(os.fsdecode(arg)).name.encode() for arg in arguments[:2]):
        raise ValueError("isolated web process is not Gunicorn")
    entries = (process / "environ").read_bytes().rstrip(b"\0").split(b"\0")
    environment = {}
    for entry in entries:
        key, value = entry.split(b"=", 1)
        if key in environment:
            raise ValueError("duplicate web environment entry")
        environment[key] = value
    path = environment.get(b"PRIVACYIDEA_CONFIGFILE")
    if not path:
        path = environment[b"PI_CFG_DIR"] + b"/" + environment[b"PI_CFG_FILE"]
    config = Path(os.fsdecode(path))
    if not config.is_absolute() or not config.is_file():
        raise ValueError("effective web config is not an absolute readable file")
    if expected_config and str(config) != expected_config:
        raise ValueError("effective web config differs from the recorded path")
    os.environb.clear()
    os.environb.update(environment)
    os.environ["PRIVACYIDEA_CONFIGFILE"] = str(config)
    return config


def main():
    try:
        path, = sys.argv[1:]
        config = inherit_web_environment(path)
        with redirect_stdout(sys.stderr):
            result = inspect(runpy.run_path(str(config)))
        print(json.dumps(result, allow_nan=False))
        return 0
    except (Exception, SystemExit):
        print("Could not inspect upgrade evidence.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
