"""Restore the offline recovery pair into new, unexposed Docker volumes."""

import hashlib
import json
from pathlib import Path, PurePosixPath
import posixpath
import re
import shutil
import secrets
import subprocess
import tarfile
import tempfile
import time


PAIR_FILES = {"app-tree.tar", "format-1.tar.gz", "deployment.json"}
VOLUME_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]+")
IMAGE_ID = re.compile(r"sha256:[0-9a-f]{64}")


class PairError(Exception):
    pass


def check(condition, message):
    if not condition:
        raise PairError(message)


def invoke(*args, stage, input_file=None):
    with subprocess.Popen(args, stdin=input_file if input_file is not None else subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as process:
        output, _ = process.communicate()
        check(process.returncode == 0, f"{stage} failed (exit {process.returncode})")
    return output


def checksum_stream(stream):
    checksum = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        checksum.update(block)
    return checksum.hexdigest()


def digest(path):
    with path.open("rb") as stream:
        return checksum_stream(stream)


def snapshot(pair, directory):
    check(pair == pair.resolve(strict=True) and pair.is_dir(), "pair directory is not canonical")
    check({entry.name for entry in pair.iterdir()} == PAIR_FILES | {"PAIR.SHA256"},
          "unexpected recovery-pair members")
    for name in PAIR_FILES | {"PAIR.SHA256"}:
        source = pair / name
        check(source.is_file() and not source.is_symlink(), "pair member is not a regular file")
        shutil.copyfile(source, directory / name)
    return verified_inventory(directory)


def verified_inventory(directory):
    check({entry.name for entry in directory.iterdir()} == PAIR_FILES | {"PAIR.SHA256"},
          "unexpected recovery-pair members")
    for name in PAIR_FILES | {"PAIR.SHA256"}:
        source = directory / name
        check(source.is_file() and not source.is_symlink(), "pair member is not a regular file")
    actual = {}
    for line in (directory / "PAIR.SHA256").read_text(encoding="ascii").splitlines():
        entry = re.fullmatch(r"([a-f0-9]{64})  ([A-Za-z0-9.-]+)", line)
        check(entry is not None and entry[2] not in actual and entry[2] in PAIR_FILES,
              "invalid pair checksum inventory")
        actual[entry[2]] = entry[1]
    check(set(actual) == PAIR_FILES, "incomplete pair checksum inventory")
    check(all(digest(directory / name) == value for name, value in actual.items()),
          "pair checksum mismatch")
    return json.loads((directory / "deployment.json").read_bytes())


def members_by_path(tree):
    members = {}
    for member in tree:
        parts = PurePosixPath(member.name)
        check(not parts.is_absolute() and ".." not in parts.parts, "unsafe archive path")
        path = str(parts)
        check(path not in members, "duplicate archive path")
        check(member.isdir() or member.isreg() or member.issym() or member.islnk(),
              "unsupported archive entry type")
        members[path] = member
    check("." in members and members["."].isdir(), "app tree has no directory root")
    for path, member in members.items():
        for parent in PurePosixPath(path).parents:
            check(str(parent) in members and members[str(parent)].isdir(),
                  "app tree has a missing or non-directory parent")
        if member.issym() or member.islnk():
            target = PurePosixPath(member.linkname)
            check(not target.is_absolute(), "absolute archive link")
            base = posixpath.dirname(path) if member.issym() else "."
            normalized = posixpath.normpath(posixpath.join(base, member.linkname))
            check(normalized != ".." and not normalized.startswith("../"), "escaping archive link")
            if member.islnk():
                check(normalized in members and members[normalized].isreg(), "invalid archive hard link")
    return members


def named_member(archive, name):
    matches = [member for member in archive.getmembers() if member.name == name]
    check(len(matches) == 1 and matches[0].isreg(), f"missing or ambiguous {name}")
    return archive.extractfile(matches[0])


def prove_tree_pair(directory, vendor):
    with tarfile.open(directory / "app-tree.tar") as tree, tarfile.open(directory / "format-1.tar.gz") as archive:
        members = members_by_path(tree)
        paths = {"keys/encfile": "keys/encfile", "keys/private.pem": "keys/private.pem",
                 "keys/public.pem": "keys/public.pem", ".privacyidea_initialized": "data/.privacyidea_initialized"}
        if vendor == "sqlite":
            paths["privacyidea.db"] = "privacyidea.db"
        for name, archive_name in paths.items():
            check(name in members and members[name].isreg(), "required app file is missing or not regular")
            with tree.extractfile(members[name]) as left, named_member(archive, archive_name) as right:
                check(checksum_stream(left) == checksum_stream(right),
                      "app tree does not match its format-1 archive")


def create_volume(name, project):
    check(VOLUME_NAME.fullmatch(name) is not None, "invalid destination volume name")
    names = invoke("docker", "volume", "ls", "--format", "{{.Name}}", stage="volume census").decode().splitlines()
    check(name not in names, "destination volume already exists; choose a new name")
    ownership = secrets.token_hex(16)
    invoke("docker", "volume", "create", "--label", f"privacyidea.recovery-project={project}",
           "--label", f"privacyidea.recovery-owner={ownership}", name, stage="create recovery volume")
    observed = invoke("docker", "volume", "inspect", "--format",
                      '{{index .Labels "privacyidea.recovery-owner"}}', name,
                      stage="verify recovery volume ownership").decode().strip()
    check(observed == ownership, "destination volume was created concurrently")


def restore_tree(directory, volume, image):
    args = ["docker", "run", "--rm", "--pull", "never", "--network", "none", "--read-only", "--user", "0",
            "--mount", f"type=volume,source={volume},target=/destination,volume-nocopy"]
    archive = directory / "app-tree.tar"
    with archive.open("rb") as stream:
        invoke(*args, "-i", "--entrypoint", "/bin/sh", image, "-ec",
               'test -z "$(ls -A /destination)"; '
               'tar --extract --numeric-owner --same-owner --same-permissions '
               '--delay-directory-restore -C /destination -f -',
               input_file=stream, stage="restore app state into empty volume")
    with (directory / "restored.tar").open("wb") as output:
        result = subprocess.run(
            [*args, "--entrypoint", "tar", image, "--sort=name", "--numeric-owner",
             "-C", "/destination", "-cf", "-", "."],
            stdin=subprocess.DEVNULL, stdout=output, stderr=subprocess.DEVNULL, check=False,
        )
    check(result.returncode == 0 and digest(archive) == digest(directory / "restored.tar"),
          "restored app tree differs from the paired archive")


def restore_mariadb(directory, volume, image, user, database, container, root_secret):
    check(re.fullmatch(r"[A-Za-z0-9_]+", database) and re.fullmatch(r"[A-Za-z0-9_]+", user)
          and user.casefold() != "root",
          "unsupported MariaDB user or database name")
    with tarfile.open(directory / "format-1.tar.gz") as archive:
        for name, member in (("password", "secrets/pi_db_password"), ("database.sql", "database.sql")):
            with named_member(archive, member) as source, (directory / name).open("xb") as destination:
                shutil.copyfileobj(source, destination)
    check((directory / "database.sql").stat().st_size > 0, "empty MariaDB dump")
    identifier = invoke("docker", "run", "-d", "--pull", "never", "--network", "none",
                        "--name", container, "--mount", f"type=volume,source={volume},target=/var/lib/mysql",
                        "--mount", f"type=bind,source={directory / 'password'},target=/run/recovery-password,readonly",
                        "--mount", f"type=bind,source={root_secret},target=/run/recovery-root,readonly",
                        "-e", "MARIADB_ROOT_PASSWORD_FILE=/run/recovery-root",
                        "-e", "MARIADB_PASSWORD_FILE=/run/recovery-password",
                        "-e", f"MARIADB_USER={user}", "-e", f"MARIADB_DATABASE={database}",
                        image, "--event-scheduler=OFF", stage="start isolated recovery database").decode().strip()
    try:
        for _ in range(90):
            probe = subprocess.run(
                ["docker", "exec", identifier, "healthcheck.sh", "--connect", "--innodb_initialized"],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
            )
            if probe.returncode == 0:
                break
            time.sleep(1)
        else:
            raise PairError("isolated recovery database did not become healthy")
        client = (
            'MYSQL_PWD=$(cat /run/recovery-password); export MYSQL_PWD; '
            'exec mariadb --protocol=socket --user="$1" --database="$2" --batch --skip-column-names'
        )
        with (directory / "database.sql").open("rb") as dump:
            invoke("docker", "exec", "-i", identifier, "/bin/sh", "-ec", client, "_", user, database,
                   input_file=dump, stage="import paired MariaDB dump")
        with tempfile.TemporaryFile() as query:
            query.write(b"SELECT version_num FROM alembic_version;\n")
            query.seek(0)
            revision = invoke("docker", "exec", "-i", identifier, "/bin/sh", "-ec", client, "_", user, database,
                              input_file=query, stage="read restored MariaDB revision").decode().splitlines()
        check(len(revision) == 1 and re.fullmatch(r"[A-Za-z0-9_]+", revision[0]),
              "restored database revision is missing or ambiguous")
        invoke("docker", "stop", identifier, stage="stop recovered MariaDB")
        return revision[0]
    finally:
        invoke("docker", "rm", "-f", identifier, stage="remove isolated recovery database container")


def image_head(image):
    script = """
from importlib.util import find_spec
from pathlib import Path
from alembic.script import ScriptDirectory
path = Path(find_spec("privacyidea").origin).parent / "migrations"
head = ScriptDirectory(str(path)).get_current_head()
if not head:
    raise SystemExit(1)
print(head)
"""
    return invoke("docker", "run", "--rm", "--pull", "never", "--network", "none", "--read-only",
                  "--entrypoint", "/opt/privacyidea/bin/python", image, "-B", "-c", script,
                  stage="resolve prior image migration head").decode().strip()


def sqlite_revision(volume, image):
    script = """
import sqlite3
with sqlite3.connect("file:/data/privacyidea/privacyidea.db?mode=ro", uri=True) as database:
    rows = database.execute("SELECT version_num FROM alembic_version").fetchall()
if len(rows) != 1:
    raise SystemExit(1)
print(rows[0][0])
"""
    return invoke("docker", "run", "--rm", "--pull", "never", "--network", "none", "--read-only",
                  "--mount", f"type=volume,source={volume},target=/data/privacyidea,readonly,volume-nocopy",
                  "--entrypoint", "/opt/privacyidea/bin/python", image, "-B", "-c", script,
                  stage="read restored SQLite revision").decode().strip()


def stage_pair(pair, project, service, source, vendor, image, app_volume, database=None):
    with tempfile.TemporaryDirectory(prefix="restore-", dir=pair.parent) as scratch:
        directory = Path(scratch)
        record = snapshot(pair, directory)
        check(record == {"format": 1, "project": project, "service": service, "vendor": vendor,
                         "image": image, "source": source, "type": "volume"},
              "pair does not match the selected deployment")
        check(IMAGE_ID.fullmatch(image) is not None, "pair image is not immutable")
        check(vendor in ("sqlite", "mariadb"), "unsupported paired recovery engine")
        prove_tree_pair(directory, vendor)
        check(app_volume != source, "recovery destination aliases the source")
        if vendor == "mariadb":
            check(database is not None and IMAGE_ID.fullmatch(database["image"]) is not None
                  and database["destination"] not in (database["original"], app_volume, source),
                  "isolated MariaDB destination is invalid")
        created = []
        try:
            create_volume(app_volume, project)
            created.append(app_volume)
            restore_tree(directory, app_volume, image)
            if vendor == "sqlite":
                revision = sqlite_revision(app_volume, image)
            else:
                destination = database["destination"]
                create_volume(destination, project)
                created.append(destination)
                revision = restore_mariadb(directory, destination, database["image"], database["user"],
                                           database["name"], f"{project}-{directory.name}", database["root_secret"])
            check(revision == image_head(image), "restored revision does not match the prior image")
            return revision
        except BaseException:
            for volume in reversed(created):
                invoke("docker", "volume", "rm", volume, stage="remove failed recovery volume")
            raise
