#!/opt/privacyidea/bin/python
"""Resolve config without creating an application or opening its database."""

import contextlib
import json
import os
from pathlib import Path
import re
import runpy
import stat
import sys

from sqlalchemy.engine import make_url


REFERENCE = Path("/run/pi-managed/reference.json")
KEY_FIELDS = ("PI_ENCFILE", "PI_AUDIT_KEY_PRIVATE", "PI_AUDIT_KEY_PUBLIC")


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate reference field")
        result[key] = value
    return result


def canonical_path(value):
    path = Path(value)
    if not path.is_absolute():
        raise ValueError("relative state path")
    return str(path.resolve())


def read_config(path):
    with contextlib.redirect_stdout(sys.stderr):
        config = runpy.run_path(path)
    names = ("SQLALCHEMY_DATABASE_URI", "SECRET_KEY", "PI_PEPPER", "PI_DATA_DIR", *KEY_FIELDS)
    values = {name: config[name] for name in names}
    if any(not isinstance(value, str) or not value for value in values.values()):
        raise ValueError("invalid configuration field")
    return values


def public_identity(config):
    url = make_url(config["SQLALCHEMY_DATABASE_URI"])
    # Query values may carry credentials. They are compared privately by the
    # launcher and do not belong in a persistent reference.
    database = url.database
    if url.get_backend_name() == "sqlite":
        if not database or not Path(database).is_absolute() or url.query:
            raise ValueError("unsupported managed SQLite layout")
        database = canonical_path(database)
    return {
        "database": [url.drivername, url.username, url.host, url.port, database],
        "state": canonical_path(config["PI_DATA_DIR"]),
        "keys": {name: canonical_path(config[name]) for name in KEY_FIELDS},
    }


def read_reference():
    # Check the specific bind. A read-only root filesystem by itself does
    # not establish that the reference was mounted by the launcher.
    with open("/proc/self/mountinfo", encoding="utf-8") as mounts:
        rows = [line.split() for line in mounts]
    matches = [row for row in rows if row[4] == str(REFERENCE)]
    if len(matches) != 1 or "ro" not in matches[0][5].split(","):
        raise ValueError("reference bind missing or writable")
    with REFERENCE.open(encoding="utf-8") as handle:
        info = os.fstat(handle.fileno())
        if not stat.S_ISREG(info.st_mode) or stat.S_IMODE(info.st_mode) != 0o444:
            raise ValueError("invalid reference permissions")
        return json.load(handle, object_pairs_hook=unique_object)


def validated_reference():
    generation = os.environ.get("PI_MANAGED_GENERATION", "")
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", generation):
        raise ValueError("invalid generation")
    reference = read_reference()
    if not isinstance(reference, dict) or reference.get("generation") != generation:
        raise ValueError("invalid deployment generation")
    return reference


def admit(config):
    reference = validated_reference()
    if reference.get("identity") != public_identity(config):
        raise ValueError("deployment reference mismatch")
    if os.environ["PI_MANAGED_ROLE"] != "init":
        if not (Path(config["PI_DATA_DIR"]) / ".privacyidea_initialized").is_file():
            raise ValueError("bootstrap is incomplete")
        for name in KEY_FIELDS:
            path = Path(config[name])
            if not path.is_file() or not os.access(path, os.R_OK) or not path.stat().st_size:
                raise ValueError("required key missing")


def main():
    try:
        if sys.argv[1:] == ["reference"]:
            validated_reference()
            return 0
        if len(sys.argv) != 3:
            return 1
        operation, path = sys.argv[1:]
        config = read_config(path)
        if operation == "probe":
            print(json.dumps({"effective": config, "identity": public_identity(config)}, allow_nan=False))
        elif operation == "admit":
            admit(config)
        else:
            return 1
    except (Exception, SystemExit):
        print("Managed configuration could not be resolved or admitted.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
