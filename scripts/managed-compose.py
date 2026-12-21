"""Host-side managed Compose preflight and scoped service control."""

import argparse
from contextlib import contextmanager
from copy import deepcopy
import hashlib
from getpass import getpass, GetPassWarning
import fcntl
import json
import os
from pathlib import Path, PurePosixPath
import re
import runpy
import signal
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
import warnings


ROLES = {"pi-init": "init", "pi": "web", "pi-cron": "cron"}
STOP_ORDER = ("caddy", "pi-cron", "pi", "pi-init")
REFERENCE = "/run/pi-managed/reference.json"
ROLE_PROFILES = {"pi": [], "pi-init": [], "pi-cron": ["cron"], "caddy": ["tls"]}


class Refusal(Exception):
    pass


def require(condition, message):
    if not condition:
        raise Refusal(message)


def unique_object(pairs):
    result = {}
    for name, value in pairs:
        require(name not in result, "duplicate configuration field")
        result[name] = value
    return result


def command(*args, stage, env=None, input_bytes=None):
    stdin = subprocess.DEVNULL if input_bytes is None else subprocess.PIPE
    with subprocess.Popen(args, stdin=stdin, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, start_new_session=True, env=env) as process:
        try:
            output, _ = process.communicate(input_bytes)
        except BaseException:
            try:
                os.killpg(process.pid, signal.SIGTERM)
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
            except ProcessLookupError:
                process.wait()
            raise
        require(process.returncode == 0, f"{stage} failed (exit {process.returncode})")
    return output


def decode(payload):
    def invalid_constant(_value):
        raise Refusal("invalid JSON constant")

    return json.loads(payload, object_pairs_hook=unique_object, parse_constant=invalid_constant)


def owned_path(path, *, directory=False):
    require(path.is_absolute() and path == path.resolve(strict=True), "source path is not canonical")
    info = path.stat()
    require(info.st_uid in (0, os.getuid()) and not info.st_mode & 0o022, "source is writable by another user")
    require(stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode),
            "unsupported source type")
    for ancestor in path.parents:
        metadata = ancestor.stat()
        require(metadata.st_uid in (0, os.getuid()) and not metadata.st_mode & 0o022,
                "unsafe source ancestor")
    return info


def private_directory(path):
    info = owned_path(path, directory=True)
    require(info.st_uid == os.getuid() and stat.S_IMODE(info.st_mode) == 0o700
            and os.access(path, os.W_OK | os.X_OK), "store directory must be operator-owned and private")


def check_daemon():
    require(sys.platform == "linux" and not os.environ.get("DOCKER_HOST"),
            "managed launches require a local Docker context")
    context = decode(command("docker", "context", "inspect", stage="Docker context inspection"))
    host = context[0]["Endpoints"]["docker"]["Host"]
    require(host.startswith("unix:///") and stat.S_ISSOCK(Path(host[7:]).stat().st_mode),
            "managed launches require a local Docker socket")
    info = decode(command("docker", "info", "--format", "{{json .}}", stage="Docker daemon inspection"))
    require(info["OSType"] == "linux" and not any("rootless" in flag for flag in info["SecurityOptions"]),
            "managed launches require a rootful Linux Docker daemon")


def verifier_model(model, service, network=None):
    """Derive a web-only Compose model without ingress or bootstrap credentials."""
    web = deepcopy(model["services"][service])
    env = web["environment"]
    password_target = env.get("PI_ADMIN_PASSWORD_FILE")
    admin_sources = set()
    retained = []
    for grant in web.get("secrets", []):
        source = grant["source"]
        target = grant.get("target") or source
        if not target.startswith("/"):
            target = "/run/secrets/" + target
        if target == password_target or source == "pi_admin_password":
            admin_sources.add(source)
        else:
            retained.append(grant)
    require(not password_target or admin_sources, "cannot identify bootstrap administrator grant")

    def inputs(path):
        return {(info[0], info[1]) for info in source_snapshot(Path(path)).values()}

    removed = set()
    for source in admin_sources:
        removed.update(inputs(model["secrets"][source]["file"]))
    for grant in retained:
        require(removed.isdisjoint(inputs(model["secrets"][grant["source"]]["file"])),
                "bootstrap administrator file is aliased by a verifier grant")
    for volume in web.get("volumes", []):
        if volume["type"] == "bind":
            require(removed.isdisjoint(inputs(volume["source"])),
                    "bootstrap administrator file is exposed through a verifier bind")
        else:
            require(volume["type"] == "volume" and not model["volumes"][volume["source"]].get("driver_opts"),
                    "unsupported verifier volume source")
    require(not any(web.get(field) for field in
                    ("configs", "volumes_from", "external_links", "devices", "privileged", "use_api_socket")),
            "unsupported verifier attachment")
    for key in tuple(env):
        if key.startswith("PI_ADMIN_"):
            del env[key]
    web["secrets"] = retained
    for field in ("ports", "expose", "links", "networks", "network_mode", "depends_on", "container_name"):
        web.pop(field, None)
    web["restart"] = "no"
    result = {"name": model["name"], "services": {service: web}}
    secrets = {grant["source"]: model["secrets"][grant["source"]] for grant in retained}
    volumes = {entry["source"]: model["volumes"][entry["source"]]
               for entry in web.get("volumes", []) if entry["type"] == "volume"}
    if secrets:
        result["secrets"] = secrets
    if volumes:
        result["volumes"] = volumes
    if network is None:
        web["network_mode"] = "none"
    else:
        result["networks"] = {"verification": {"name": network, "external": True}}
        web["networks"] = {"verification": None}
    return result


INSTALLED_HEAD = """
from importlib.util import find_spec
from pathlib import Path

from alembic.script import ScriptDirectory

migrations = Path(find_spec("privacyidea").origin).parent / "migrations"
head = ScriptDirectory(str(migrations)).get_current_head()
if not head:
    raise SystemExit(1)
print(head)
"""


def installed_head(image):
    require(re.fullmatch(r"sha256:[0-9a-f]{64}", image), "expected an immutable application image ID")
    output = command("docker", "run", "--rm", "--pull", "never", "--network", "none",
                     "--read-only", "--entrypoint", "python", image, "-c", INSTALLED_HEAD,
                     stage="inspect installed migration head").decode().strip()
    require(re.fullmatch(r"[A-Za-z0-9_]+", output), "installed migration head is missing or ambiguous")
    return output


EVIDENCE_REASONS = {
    "hotp": "no enrolled HOTP token",
    "historical_audit": "no retained nonempty audit signature",
    "new_audit": "audit signing disabled",
}


def inspect_upgrade_evidence(container, config):
    probe = Path(__file__).resolve().with_name("managed-evidence.py")
    output = command("docker", "exec", "-i", container, "python", "-", config or "",
                     input_bytes=probe.read_bytes(), stage="read-only upgrade evidence")
    result = decode(output)
    require(set(result) == {"revision", "canary_present", "identity", *EVIDENCE_REASONS}
            and re.fullmatch(r"[A-Za-z0-9_]+", result["revision"])
            and isinstance(result["canary_present"], bool)
            and all(result[name] in ("available", "absent", "unknown") for name in EVIDENCE_REASONS),
            "unexpected upgrade evidence")
    return result


def classify_verification_evidence(prior, target, selected):
    require(set(selected) <= EVIDENCE_REASONS.keys(), "unknown deployment verification check")
    result = {}
    for name, reason in EVIDENCE_REASONS.items():
        paths = {}
        for phase, evidence in (("rollback", prior), ("upgrade", target)):
            status = evidence[name]
            if name in selected:
                require(status == "available", f"selected {name} check unavailable on {phase}")
                paths[phase] = {"status": "selected"}
            elif status == "absent":
                paths[phase] = {"status": "not-applicable", "reason": reason}
            else:
                paths[phase] = {"status": f"{status}-unselected"}
        result[name] = paths
    return result


def save_verification_plan(record, pair_checksum, revisions, prior, target, selected):
    """Save choices and observed prerequisites beside the immutable recovery pair."""
    private_directory(record)
    require(re.fullmatch(r"[0-9a-f]{64}", pair_checksum), "invalid recovery pair checksum")
    require(set(revisions) == {"upgrade", "rollback"}
            and all(re.fullmatch(r"[A-Za-z0-9_]+", revision) for revision in revisions.values()),
            "invalid pinned migration heads")
    require(prior["revision"] == target["revision"] == revisions["rollback"],
            "preflight state does not match the prior package head")
    require(prior["canary_present"] is True and target["canary_present"] is True,
            "controlled upgrade requires a retained canary")
    checks = classify_verification_evidence(prior, target, selected)
    plan = {
        "pair_checksum": pair_checksum,
        "revision": revisions,
        "prior_without_canary": False,
        "checks": checks,
    }
    destination = record / "verification.json"
    require(not destination.exists() and not destination.is_symlink(), "verification plan already recorded")
    with tempfile.NamedTemporaryFile(mode="w", dir=record, encoding="utf-8") as staging:
        json.dump(plan, staging, allow_nan=False)
        staging.flush()
        os.fsync(staging.fileno())
        os.link(staging.name, destination, follow_symlinks=False)
    descriptor = os.open(record, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)
    return plan


ADMIN_LOGIN = """
import json
import ssl
import sys
from urllib.parse import urlencode
from urllib.request import HTTPSHandler, HTTPRedirectHandler, ProxyHandler, build_opener


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


credential = json.load(sys.stdin)
opener = build_opener(ProxyHandler({}), NoRedirect(),
                      HTTPSHandler(context=ssl._create_unverified_context()))
with opener.open(sys.argv[1] + "/auth", urlencode(credential).encode(), timeout=10) as response:
    result = json.load(response)["result"]
if result.get("status") is not True or not result.get("value", {}).get("token"):
    sys.exit(1)
"""


PEER_PROBE = """
import errno
import socket
import ssl
import sys
from urllib.error import URLError
from urllib.request import HTTPSHandler, HTTPRedirectHandler, ProxyHandler, build_opener


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


scheme, port = sys.argv[1:3]
opener = build_opener(ProxyHandler({}), NoRedirect(),
                      HTTPSHandler(context=ssl._create_unverified_context()))
for host in sys.argv[3:]:
    try:
        with opener.open(f"{scheme}://{host}:{port}/healthz/readyz", timeout=3):
            sys.exit(1)
    except URLError as error:
        reason = error.reason
        if isinstance(reason, (socket.gaierror, TimeoutError)):
            continue
        if getattr(reason, "errno", None) not in (errno.ECONNREFUSED, errno.ENETUNREACH, errno.EHOSTUNREACH):
            sys.exit(1)
    except TimeoutError:
        pass
"""


def verifier_endpoint(container):
    probe = Path(__file__).resolve().parents[1] / "rootfs/usr/local/bin/privacyidea_healthcheck.sh"
    output = command("docker", "exec", "-i", container, "/bin/bash", "-s",
                     input_bytes=probe.read_bytes(), stage="isolated web readiness").decode().strip()
    ready = re.fullmatch(r"\[healthcheck\] (https?://127\.0\.0\.1:(\d+))/healthz/readyz is ready", output)
    require(ready and 1 <= int(ready[2]) <= 65535, "could not identify the isolated readiness endpoint")
    return ready[1]


def read_verifier_login(username):
    require(isinstance(username, str) and username.strip(), "existing administrator account is required")
    try:
        with open("/dev/tty", "w", encoding="utf-8") as terminal, warnings.catch_warnings():
            warnings.simplefilter("error", GetPassWarning)
            password = getpass("Existing administrator password: ", stream=terminal)
    except (OSError, EOFError, GetPassWarning):
        raise Refusal("private administrator credential input is unavailable") from None
    require(password, "existing administrator password is required")
    return username, password


def verify_admin(container, username, password):
    require(username and password, "existing administrator credentials are required")
    payload = json.dumps({"username": username, "password": password}).encode()
    command("docker", "exec", "-i", container, "python", "-c", ADMIN_LOGIN, verifier_endpoint(container),
            stage="existing administrator login", input_bytes=payload)


def verify_upgrade_state(container, config, expected_revision, *, prior_without_canary=False):
    evidence = inspect_upgrade_evidence(container, config)
    require(evidence["revision"] == expected_revision, "verifier schema does not match the selected image")
    if evidence["canary_present"]:
        probe = Path(__file__).resolve().parents[1] / "rootfs/usr/local/bin/enckey-canary.py"
        evidence_source = Path(__file__).resolve().with_name("managed-evidence.py").read_bytes()
        program = (
            'evidence = {"__name__": "upgrade_evidence"}\n'
            f'exec(compile({evidence_source!r}, "managed-evidence.py", "exec"), evidence)\n'
            'import sys\n'
            'evidence["inherit_web_environment"](sys.argv.pop(1))\n'
            f'exec(compile({probe.read_bytes()!r}, "enckey-canary.py", "exec"))\n'
        )
        command("docker", "exec", "-i", container, "python", "-", config or "", "verify",
                input_bytes=program.encode(), stage="verify retained encryption canary")
    else:
        require(prior_without_canary, "required encryption canary is absent")
    return evidence


def roles(model):
    return {service: model["services"][service] for service in ROLES}


def source_snapshot(path):
    if path.is_dir():
        paths = [path]
        for parent, directories, files in os.walk(path, followlinks=False):
            paths.extend(Path(parent) / name for name in (*directories, *files))
    else:
        paths = [path]
    result = {}
    for item in paths:
        info = owned_path(item, directory=item.is_dir())
        result[item] = (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
    return result


def mount_target(value):
    path = PurePosixPath(value)
    require(path.is_absolute() and str(path) == value and ".." not in path.parts,
            "invalid mount destination")
    return path


def overlaps(left, right):
    return left == right or left in right.parents or right in left.parents


def validate_model(model, project):
    require(model.get("name") == project, "rendered project differs from selection")
    for item in model["services"].values():
        require(not any(
            value and re.search(r"(?:PASSWORD|SECRET_KEY|PEPPER)$", key)
            for key, value in item.get("environment", {}).items()
        ), "embedded credential in rendered model")
    snapshots = {}
    secrets = {}
    mounts = {}
    for service, role in ROLES.items():
        item = model["services"][service]
        env = item["environment"]
        require(env.get("PI_MANAGED_ROLE") == role and env.get("PI_CRON_MODE", "") in
                ({"true"} if role == "cron" else {"", "false"}), "inconsistent managed role")
        require(sorted(item.get("profiles", [])) == ROLE_PROFILES[service],
                "unexpected managed role profile")
        require(not any(item.get(key) for key in ("entrypoint", "command", "configs", "privileged",
                                                   "devices", "volumes_from", "env_file", "user",
                                                   "pid", "ipc", "tmpfs", "network_mode")),
                "unsupported managed service override")
        require(not any(key in env for key in ("PI_DB_PASSWORD", "PI_ADMIN_PASSWORD", "PI_PEPPER",
                                               "PI_SECRET_KEY", "SQLALCHEMY_DATABASE_URI",
                                               "PI_MANAGED_GENERATION")), "embedded credential or generation")
        if role != "init":
            require(not any(key.startswith("PI_ADMIN_") for key in env), "admin input on a consumer")

        destinations = [mount_target(REFERENCE)]
        mapping = {}
        for grant in item.get("secrets", []):
            spec = model["secrets"][grant["source"]]
            target = grant.get("target") or grant["source"]
            target = target if target.startswith("/") else "/run/secrets/" + target
            target = mount_target(target)
            require(not any(overlaps(target, prior) for prior in destinations), "overlapping secret mount")
            destinations.append(target)
            require(set(spec) <= {"name", "file"} and "file" in spec, "unsupported secret source")
            path = Path(spec["file"])
            snapshot = source_snapshot(path)
            require(len(snapshot) == 1 and path.is_file(), "secret is not a regular file")
            snapshots.update(snapshot)
            mapping[str(target)] = path
        required_files = ("PI_SECRET_KEY_FILE", "PI_PEPPER_FILE")
        if env.get("PI_DB_VENDOR") != "sqlite":
            required_files += ("PI_DB_PASSWORD_FILE",)
        if role == "init":
            required_files += ("PI_ADMIN_PASSWORD_FILE",)
        require(all(env.get(name) in mapping for name in required_files),
                "required credential does not resolve to a declared grant")
        require(all(value in mapping for name, value in env.items()
                    if name in {"PI_SECRET_KEY_FILE", "PI_PEPPER_FILE",
                                "PI_DB_PASSWORD_FILE", "PI_ADMIN_PASSWORD_FILE"}),
                "credential path does not resolve to a declared grant")
        secrets[role] = mapping

        app = None
        visible = {}
        for entry in item.get("volumes", []):
            target = mount_target(entry["target"])
            require(not any(overlaps(target, prior) for prior in destinations), "overlapping input mount")
            destinations.append(target)
            if str(target) == "/data/privacyidea":
                require(entry["type"] == "volume" and not entry.get("volume", {}).get("subpath"),
                        "managed application state must use a whole named volume")
                app = entry["source"]
                continue
            require(entry["type"] == "bind" and entry.get("read_only") is True,
                    "extra application inputs must be read-only binds")
            snapshot = source_snapshot(Path(entry["source"]))
            snapshots.update(snapshot)
            visible.update(snapshot)
        require(app is not None, "managed application volume is missing")
        mounts[role] = (app, visible)

    require(len({entry[0] for entry in mounts.values()}) == 1, "application volume differs between roles")
    admin_target = model["services"]["pi-init"]["environment"]["PI_ADMIN_PASSWORD_FILE"]
    admin = secrets["init"].pop(admin_target)
    admin_identity = snapshots[admin][:2]
    require(secrets["web"] == secrets["cron"] == secrets["init"], "runtime secret grants differ")
    for role in mounts:
        require(all(snapshots[path][:2] != admin_identity for path in secrets[role].values()),
                "admin source aliases a runtime secret")
        require(all(value[:2] != admin_identity for value in mounts[role][1].values()),
                "admin source is visible through an input mount")

    expected = {"pi": {"pi-db", "pi-init"}, "pi-init": {"pi-db"},
                "pi-cron": {"pi", "pi-db", "pi-init"}, "caddy": {"pi"}, "pi-db": set()}
    for service, dependencies in expected.items():
        require(set(model["services"][service].get("depends_on", {})) == dependencies,
                "unexpected application dependency")
    require(sorted(model["services"]["caddy"].get("profiles", [])) == ["tls"],
            "unexpected proxy profile")
    return snapshots


class Launcher:
    def __init__(self, options, store):
        self.options = options
        self.store = store
        self.prefix = ("docker", "compose", "-p", options.project)
        self.profiles = tuple(flag for value in options.profile for flag in ("--profile", value))

    def model(self):
        files = tuple(flag for path in self.options.file for flag in ("-f", path))
        return decode(command(*self.prefix, *files, "--profile", "cron", "--profile", "tls",
                              "config", "--format", "json", stage="Compose rendering"))

    def containers(self):
        ids = command("docker", "ps", "-aq", "--filter",
                      f"label=com.docker.compose.project={self.options.project}",
                      stage="container census").decode().split()
        return decode(command("docker", "inspect", *ids, stage="container inspection")) if ids else []

    def drain(self, *, remove=False):
        containers = self.containers()
        self.verify_store(containers)
        regular = {service: [] for service in STOP_ORDER}
        for container in containers:
            labels = container["Config"]["Labels"]
            role = labels.get("com.docker.compose.service")
            if role not in regular:
                continue
            oneoff = labels.get("com.docker.compose.oneoff", "").lower() == "true"
            if oneoff and container["State"]["Status"] not in ("exited", "created", "dead"):
                raise Refusal(f"drain active one-off {container['Id']} before continuing")
            if not oneoff:
                regular[role].append(container["Id"])
        for service in STOP_ORDER:
            if regular[service]:
                command("docker", "stop", *regular[service], stage=f"stop {service}")
                if remove:
                    command("docker", "rm", *regular[service], stage=f"remove {service}")

    def pin(self, model):
        identities = set()
        for item in roles(model).values():
            identities.add(command("docker", "image", "inspect", "--format", "{{.Id}}",
                                   item["image"], stage="application image inspection").decode().strip())
        require(len(identities) == 1, "managed images differ")
        image = identities.pop()
        require(re.fullmatch(r"sha256:[0-9a-f]{64}", image), "unrecognized image identity")
        for item in roles(model).values():
            item["image"] = image
            item["pull_policy"] = "never"
            item.pop("build", None)
        return image

    def probe(self, image, model, scratch):
        payloads = []
        for service, role in ROLES.items():
            item = model["services"][service]
            args = ["docker", "run", "--rm", "--pull", "never", "--read-only", "--network", "none",
                    "--tmpfs", "/tmp:mode=1777", "--entrypoint", "/usr/local/bin/privacyidea_entrypoint.sh"]
            for key, value in item["environment"].items():
                if value is not None:
                    args += ["--env", f"{key}={value}"]
            for grant in item.get("secrets", []):
                source = model["secrets"][grant["source"]]["file"]
                target = grant.get("target") or grant["source"]
                if not target.startswith("/"):
                    target = "/run/secrets/" + target
                args += ["--mount", bind(source, target)]
            for entry in item["volumes"]:
                source = scratch if entry["type"] == "volume" else entry["source"]
                args += ["--mount", bind(source, entry["target"])]
            payloads.append(decode(command(*args, image, "--resolve-only", role,
                                           stage=f"{role} configuration probe")))
        require(payloads[0] == payloads[1] == payloads[2], "effective configuration differs between roles")
        identity = payloads[0]["identity"]
        require(set(identity) == {"database", "state", "keys"}, "unexpected probe identity")
        require(identity["state"] == "/data/privacyidea", "effective application mount differs")
        return identity

    def verify_store(self, containers):
        for container in containers:
            for entry in container["Mounts"]:
                if entry["Destination"] == REFERENCE:
                    require(Path(entry["Source"]).parent.parent == self.store, "deployed reference uses another store")

    def prune_generations(self):
        generations = list(self.store.glob("generation-*"))
        if not generations:
            return
        # Include stopped containers and containers outside this project: a
        # surviving bind is enough to retain the reference.
        ids = command("docker", "ps", "-aq", stage="generation census").decode().split()
        inspected = decode(command("docker", "inspect", *ids, stage="generation reference census")) if ids else []
        mounts = [entry for item in inspected for entry in item["Mounts"]]
        for generation in generations:
            private_directory(generation)
            if {entry.name for entry in generation.iterdir()} != {"compose.json", "reference.json", "selection.json"}:
                continue
            if any(entry["Type"] == "bind" and overlaps(Path(entry["Source"]), generation)
                   for entry in mounts):
                continue
            shutil.rmtree(generation)

    def prepare_managed_launch(self):
        self.verify_store(self.containers())
        model = self.model()
        snapshots = validate_model(model, self.options.project)
        selection = self.selection(model)
        image = self.pin(model)
        with tempfile.TemporaryDirectory(prefix="probe-", dir=self.store) as temporary:
            scratch = Path(temporary) / "state"
            scratch.mkdir(mode=0o755)
            scratch.chmod(0o755)
            # Bind visibility also checks that the selected Docker context
            # sees the operator's actual filesystem.
            marker = scratch / "host-marker"
            marker.write_text(scratch.name, encoding="utf-8")
            marker.chmod(0o444)
            seen = command("docker", "run", "--rm", "--pull", "never", "--network", "none",
                           "--read-only", "--mount", bind(marker, "/probe-marker"),
                           "--entrypoint", "/bin/cat", image, "/probe-marker", stage="daemon bind probe")
            require(seen == b"state", "daemon cannot read operator files")
            identity = self.probe(image, model, scratch)
        for path, expected in snapshots.items():
            info = owned_path(path, directory=path.is_dir())
            actual = (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
            require(actual == expected, "application input changed during preflight")

        generation = Path(tempfile.mkdtemp(prefix="generation-", dir=self.store))
        reference = generation / "reference.json"
        reference.write_text(json.dumps({"generation": generation.name, "identity": identity}), encoding="utf-8")
        reference.chmod(0o444)
        for item in roles(model).values():
            item["environment"]["PI_MANAGED_GENERATION"] = generation.name
            item["volumes"].append({"type": "bind", "source": str(reference), "target": REFERENCE,
                                    "read_only": True, "bind": {"create_host_path": False}})
        (generation / "selection.json").write_text(json.dumps(selection), encoding="utf-8")
        frozen = generation / "compose.json"
        frozen.write_text(json.dumps(model), encoding="utf-8")
        compose = (*self.prefix, "-f", str(frozen))
        replay = decode(command(*compose, "--profile", "cron", "--profile", "tls",
                                "config", "--format", "json", stage="frozen model verification"))
        require(model == replay, "frozen model changed during rendering")

        app_volume_key = next(v["source"] for v in model["services"]["pi"]["volumes"]
                              if v["target"] == "/data/privacyidea")
        app_volume = model["volumes"][app_volume_key]["name"]
        selected_ids = {item["Id"] for item in self.containers()
                        if item["Config"]["Labels"].get("com.docker.compose.service") in STOP_ORDER}
        peers = command("docker", "ps", "-q", "--no-trunc", "--filter", f"volume={app_volume}",
                        stage="shared application volume census").decode().split()
        require(set(peers) <= selected_ids, "unrelated containers share application state")

        database = [item for item in self.containers()
                    if item["Config"]["Labels"].get("com.docker.compose.service") == "pi-db"]
        require(len(database) <= 1, "ambiguous database service")
        if database:
            actual = database[0]["Config"]["Labels"].get("com.docker.compose.config-hash")
            expected = command(*compose, "config", "--hash", "pi-db",
                               stage="database model comparison").decode().split()
            require(len(expected) == 2 and expected[0] == "pi-db" and actual == expected[1],
                    "running database configuration differs from the selected deployment")

        return model, compose

    def up(self):
        pending = self.store / "migration-pending.json"
        require(not pending.exists() and not pending.is_symlink(),
                "a prior migration requires verified paired recovery")
        _model, compose = self.prepare_managed_launch()
        self.drain()
        command(*compose, "up", "-d", "--no-deps", "--no-recreate", "pi-db", stage="start database")
        self.wait_service("pi-db", "healthy", 120)
        try:
            self.complete_regular_init(compose)
            self.release_managed_services(compose, self.options.profile)
        except BaseException:
            self.drain()
            raise

    def capture_prior_deployment(self, record):
        """Freeze the deployed prior model and capture its drained recovery pair."""
        private_directory(record)
        require(record.parent == self.store, "recovery record is outside the project store")
        containers = self.containers()
        self.verify_store(containers)
        regular = {}
        for item in containers:
            labels = item["Config"]["Labels"]
            name = labels.get("com.docker.compose.service")
            if name in {*STOP_ORDER, "pi-db"} and labels.get("com.docker.compose.oneoff", "").lower() == "false":
                require(name not in regular, "ambiguous prior service")
                regular[name] = item
        require("pi" in regular and "pi-db" in regular, "prior web and database must be identifiable")
        web = regular["pi"]
        database = regular["pi-db"]
        require(database["State"].get("Health", {}).get("Status") == "healthy", "prior database is not healthy")
        frozen = record / "prior-compose.json"
        reference = [item for item in web["Mounts"] if item["Destination"] == REFERENCE]
        if reference:
            require(len(reference) == 1 and reference[0]["Type"] == "bind" and not reference[0]["RW"],
                    "prior managed reference is ambiguous")
            generation = Path(reference[0]["Source"]).parent
            private_directory(generation)
            for path in (generation / "compose.json", generation / "selection.json"):
                info = owned_path(path)
                require(info.st_uid == os.getuid() and stat.S_IMODE(info.st_mode) == 0o600,
                        "prior generation is not private")
            original = decode((generation / "selection.json").read_bytes())
            saved = decode((generation / "compose.json").read_bytes())
            require(saved["services"]["pi"]["image"] == web["Image"], "prior image differs from generation")
            profiles = original["profiles"]
            files = original["files"]
        else:
            labels = web["Config"]["Labels"]
            files = labels["com.docker.compose.project.config_files"].split(",")
            require(all(files), "legacy Compose files are unavailable")
            for file in files:
                owned_path(Path(file))
            profiles = [profile for profile, role in (("cron", "pi-cron"), ("tls", "caddy")) if role in regular]
            args = tuple(flag for file in files for flag in ("-f", file))
            saved = decode(command(*self.prefix, *args, "--profile", "cron", "--profile", "tls",
                                   "config", "--format", "json", stage="render prior legacy deployment"))
            self.freeze_legacy_recovery(saved, "pi", web, frozen)
        require(set(profiles) <= {"cron", "tls"}, "unsupported prior profiles")
        require(saved["name"] == self.options.project, "prior Compose project differs")
        app = [entry for entry in web["Mounts"] if entry["Destination"] == "/data/privacyidea"]
        require(len(app) == 1 and app[0]["Type"] == "volume", "prior app state must be a named volume")
        mount = next(entry for entry in saved["services"]["pi"]["volumes"] if entry["target"] == "/data/privacyidea")
        require(mount["type"] == "volume" and saved["volumes"][mount["source"]]["name"] == app[0]["Name"],
                "prior app volume differs from the deployed mount")

        db_hash = command(*self.prefix, *(("-f", str(frozen)) if not reference else
                          ("-f", str(generation / "compose.json"))), "config", "--hash", "pi-db",
                          stage="verify prior database service").decode().split()
        require(db_hash == ["pi-db", database["Config"]["Labels"].get("com.docker.compose.config-hash")],
                "prior database differs from the deployed definition")
        db_image = command("docker", "image", "inspect", "--format", "{{.Id}}",
                           saved["services"]["pi-db"]["image"], stage="pin prior database").decode().strip()
        require(db_image == database["Image"], "prior database image differs")
        frozen.write_text(json.dumps(saved), encoding="utf-8")
        deployment = {"files": files, "profiles": profiles, "web": web["Id"], "database": database["Id"],
                      "database_image": db_image}
        (record / "prior-selection.json").write_text(json.dumps(deployment), encoding="utf-8")
        self.drain()
        helper = Path(__file__).resolve().with_name("backup.sh")
        env = dict(os.environ, COMPOSE_PROJECT_NAME=self.options.project,
                   COMPOSE_PROFILES=",".join(profiles), PI_COMPOSE_FILE=str(frozen),
                   PI_BACKUP_DIR=str(record / "backups"))
        command("bash", str(helper), "--capture-pair", str(record / "pair"), "--app-service", "pi",
                stage="capture drained prior deployment", env=env)
        return frozen, web, database, deployment

    def stage_prior_record(self, record, frozen, web):
        """Restore a private verification copy without replacing deployed inputs."""
        model = decode(frozen.read_bytes())
        vendor = model["services"]["pi"]["environment"]["PI_DB_VENDOR"]
        suffix = record.name + "-" + Path(tempfile.mkdtemp(prefix="copy-", dir=record)).name
        application = f"{self.options.project}-{suffix}-app"
        database = f"{self.options.project}-{suffix}-db" if vendor == "mariadb" else None
        options = argparse.Namespace(app_volume=application, database_volume=database, force=False,
                                     secrets_only=False, identity=None)
        self.stage_recovery_pair(frozen, "pi", web, str(record / "pair" / "format-1.tar.gz"), options)
        for service in ROLES:
            for volume in model["services"].get(service, {}).get("volumes", []):
                if volume["target"] == "/data/privacyidea":
                    model["volumes"][volume["source"]] = {"name": application, "external": True}
        if database:
            for volume in model["services"]["pi-db"]["volumes"]:
                if volume["target"] == "/var/lib/mysql":
                    model["volumes"][volume["source"]] = {"name": database, "external": True}
        return model, application, database

    @contextmanager
    def recovered_database(self, volume, image):
        if volume is None:
            yield None
            return
        network_name = f"{volume}-verification"
        network = command("docker", "network", "create", "--internal", network_name,
                          stage="create recovery database network").decode().strip()
        name = f"{volume}-verification"
        try:
            command("docker", "run", "-d", "--pull", "never", "--name", name, "--network", network,
                    "--mount", f"type=volume,source={volume},target=/var/lib/mysql",
                    image, "--event-scheduler=OFF", stage="start recovered database")
            deadline = time.monotonic() + 90
            while time.monotonic() < deadline:
                try:
                    command("docker", "exec", name, "healthcheck.sh", "--connect", "--innodb_initialized",
                            stage="check recovered database readiness")
                except Refusal:
                    time.sleep(1)
                else:
                    break
            else:
                raise Refusal("recovered database did not become ready")
            identifier = command("docker", "inspect", "--format", "{{.Id}}", name,
                                 stage="identify recovered database").decode().strip()
            yield identifier
        finally:
            try:
                names = command("docker", "ps", "-a", "--format", "{{.Names}}",
                                stage="recovery database census").decode().splitlines()
                if name in names:
                    command("docker", "rm", "-f", name, stage="remove recovered database container")
            finally:
                command("docker", "network", "rm", network, stage="remove recovery database network")

    def upgrade(self):
        pending = self.store / "migration-pending.json"
        require(not pending.exists() and not pending.is_symlink(),
                "a prior migration requires manual recovery")
        try:
            with open("/dev/tty", "r", encoding="utf-8") as terminal, \
                 open("/dev/tty", "w", encoding="utf-8") as prompt:
                prompt.write("Existing administrator account: ")
                prompt.flush()
                username = terminal.readline().strip()
                require(username, "existing administrator account is required")
                prompt.write("Optional checks (blank for mandatory checks only): ")
                prompt.flush()
                selection = terminal.readline()
                require(selection and not selection.strip(), "requested optional checks are unavailable")
        except OSError:
            raise Refusal("upgrade requires a private operator terminal") from None

        target, compose = self.prepare_managed_launch()
        record = Path(tempfile.mkdtemp(prefix="upgrade-", dir=self.store))
        print(f"Recovery record: {record}", flush=True)
        database, prior = self.migration_preflight(record, target, username)
        database_id = database["Id"] if target["services"]["pi"]["environment"]["PI_DB_VENDOR"] == "mariadb" else None

        def verify(plan):
            self.verify_migration_path(target, "pi", database_id, None, plan, "upgrade",
                                       lambda: read_verifier_login(username), {})

        self.apply_preflighted_upgrade(compose, database["Id"], record, verify, prior["profiles"])

    def migration_preflight(self, record, target, username):
        frozen, web, database, selection = self.capture_prior_deployment(record)
        prior, app_volume, database_volume = self.stage_prior_record(record, frozen, web)
        revisions = {"rollback": installed_head(web["Image"]),
                     "upgrade": installed_head(target["services"]["pi"]["image"])}
        require(revisions["upgrade"] != revisions["rollback"], "selected image has no new migration head")
        reference = next(entry["source"] for entry in target["services"]["pi"]["volumes"]
                         if entry["target"] == REFERENCE)
        identity = decode(Path(reference).read_bytes())["identity"]
        evidence = {}

        def verify(container):
            prior_state = verify_upgrade_state(container, None, revisions["rollback"])
            require(prior_state["identity"] == identity, "target configuration differs from the recovered prior state")
            evidence.update(prior_state)
            account, password = read_verifier_login(username)
            try:
                verify_admin(container, account, password)
            finally:
                del password

        try:
            with self.recovered_database(database_volume, selection["database_image"]) as clone:
                self.verify_isolated(prior, "pi", clone, verify)
        finally:
            for volume in (app_volume, database_volume):
                if volume:
                    command("docker", "volume", "rm", volume, stage="remove preflight recovery copy")

        target_evidence = dict(evidence, new_audit="unknown")
        checksum = hashlib.sha256((record / "pair" / "PAIR.SHA256").read_bytes()).hexdigest()
        save_verification_plan(record, checksum, revisions, evidence, target_evidence, ())
        return database, selection

    def verify_recovery_record(self, record):
        private_directory(record)
        require(record.parent == self.store, "recovery record is outside the project store")
        plan_file = record / "verification.json"
        info = owned_path(plan_file)
        require(info.st_uid == os.getuid() and info.st_nlink == 1
                and stat.S_IMODE(info.st_mode) == 0o600, "verification plan is not private")
        plan = decode(plan_file.read_bytes())
        pair = record / "pair"
        private_directory(pair)
        module = runpy.run_path(str(Path(__file__).resolve().with_name("managed-pair.py")))
        for name in module["PAIR_FILES"] | {"PAIR.SHA256"}:
            info = owned_path(pair / name)
            require(info.st_uid == os.getuid() and info.st_nlink == 1
                    and stat.S_IMODE(info.st_mode) == 0o600, "recovery pair member is not private")
        try:
            metadata = module["verified_inventory"](pair)
            require(metadata["project"] == self.options.project
                    and module["digest"](pair / "PAIR.SHA256") == plan["pair_checksum"],
                    "verification plan does not identify the selected recovery pair")
        except module["PairError"] as error:
            raise Refusal(str(error)) from None
        return plan

    def apply_preflighted_upgrade(self, compose, database, record, verify, enabled_profiles):
        """Run the write interval after the caller has verified the drained recovery pair."""
        pending = self.store / "migration-pending.json"
        require(not pending.exists() and not pending.is_symlink(),
                "a prior migration requires verified paired recovery")
        require(database is not None, "selected database container is unavailable")
        self.drain()
        drained_database = [item for item in self.containers() if item["Id"] == database]
        require(len(drained_database) == 1
                and drained_database[0]["State"].get("Health", {}).get("Status") == "healthy",
                "selected database is not healthy")
        plan = self.verify_recovery_record(record)
        self.mark_migration_pending(pending, record)
        try:
            command(*compose, "run", "--rm", "--no-deps", "pi-init", "upgrade",
                    stage="explicit managed schema upgrade")
            self.complete_regular_init(compose)
            verify(plan)
            self.release_managed_services(compose, enabled_profiles)
            pending.unlink()
            self.sync_store()
        except BaseException:
            self.drain()
            raise

    def sync_store(self):
        descriptor = os.open(self.store, os.O_RDONLY | os.O_DIRECTORY)
        try:
            os.fsync(descriptor)
        finally:
            os.close(descriptor)

    def mark_migration_pending(self, pending, record):
        with pending.open("x", encoding="utf-8") as handle:
            json.dump({"record": record.name}, handle)
            handle.flush()
            os.fsync(handle.fileno())
        self.sync_store()

    def apply_preflighted_rollback(self, record, restore, verify, replay):
        """Keep services drained until the staged prior state passes its verifier."""
        pending = self.store / "migration-pending.json"
        if pending.exists() or pending.is_symlink():
            info = owned_path(pending)
            require(info.st_uid == os.getuid() and info.st_nlink == 1
                    and stat.S_IMODE(info.st_mode) == 0o600
                    and decode(pending.read_bytes()) == {"record": record.name},
                    "rollback record does not match the pending migration")
        plan = self.verify_recovery_record(record)
        self.drain()
        if not pending.exists():
            self.mark_migration_pending(pending, record)
        try:
            restore()
            verify(plan)
            replay()
            pending.unlink()
            self.sync_store()
        except BaseException:
            self.drain()
            raise

    def complete_regular_init(self, compose):
        command(*compose, "up", "-d", "--no-deps", "--no-build", "--force-recreate", "pi-init",
                stage="start ordinary init")
        self.wait_service("pi-init", "completed", 180)

    def release_managed_services(self, compose, enabled_profiles):
        command(*compose, "up", "-d", "--no-deps", "--no-build", "--force-recreate", "pi",
                stage="start web")
        self.wait_service("pi", "healthy", 120)
        if "cron" in enabled_profiles:
            command(*compose, "--profile", "cron", "up", "-d", "--no-deps", "--no-build",
                    "--force-recreate", "pi-cron", stage="start scheduler")
        if "tls" in enabled_profiles:
            command(*compose, "--profile", "tls", "up", "-d", "--no-deps", "--no-build",
                    "--force-recreate", "caddy", stage="start proxy")

    def selection(self, model):
        payload = json.dumps(model, sort_keys=True, separators=(",", ":"), allow_nan=False)
        return {
            "files": self.options.file,
            "profiles": sorted(self.options.profile),
            "model_sha256": hashlib.sha256(payload.encode()).hexdigest(),
        }

    def recovery(self):
        containers = self.containers()
        self.verify_store(containers)
        model = self.model()
        managed = "pi-init" in model["services"]
        candidates = [
            name for name, service in model["services"].items()
            if service.get("environment", {}).get("PI_DB_VENDOR") in ("sqlite", "mariadb", "mysql", "postgresql")
            and service.get("environment", {}).get("PI_CRON_MODE") != "true"
            and service.get("environment", {}).get("PI_MANAGED_ROLE") not in ("init", "cron")
        ]
        require(len(candidates) == 1 and (not managed or candidates == ["pi"]),
                "web service selection is ambiguous")
        service = candidates[0]
        web = [
            item for item in containers
            if item["Config"]["Labels"].get("com.docker.compose.service") == service
            and item["Config"]["Labels"].get("com.docker.compose.oneoff", "").lower() == "false"
        ]
        require(len(web) == 1, "one verified web container is required for recovery")
        references = [item for item in web[0]["Mounts"] if item["Destination"] == REFERENCE]
        if not managed:
            require(not references and not any(
                value.startswith("PI_MANAGED_ROLE=") for value in web[0]["Config"]["Env"]
            ), "legacy model cannot identify a managed deployment")
            with tempfile.TemporaryDirectory(prefix="legacy-", dir=self.store) as temporary:
                frozen = Path(temporary) / "compose.json"
                self.freeze_legacy_recovery(model, service, web[0], frozen)
                self.run_recovery_helper(frozen, service, web[0])
            return
        require(len(references) == 1 and references[0]["Type"] == "bind" and not references[0]["RW"],
                "deployed web has no retained read-only reference")
        generation = Path(references[0]["Source"]).parent
        private_directory(generation)
        selection_path = generation / "selection.json"
        frozen = generation / "compose.json"
        for path in (selection_path, frozen):
            metadata = owned_path(path)
            require(metadata.st_uid == os.getuid() and stat.S_IMODE(metadata.st_mode) == 0o600,
                    "retained recovery model is not private")
        validate_model(model, self.options.project)
        require(self.selection(model) == decode(selection_path.read_bytes()),
                "requested files, profiles or model differ from the saved deployment")
        saved = decode(frozen.read_bytes())
        require(saved["services"]["pi"]["image"] == web[0]["Image"],
                "deployed web image differs from the saved model")
        app_mount = next(item for item in saved["services"]["pi"]["volumes"]
                         if item["target"] == "/data/privacyidea")
        actual_mounts = [item for item in web[0]["Mounts"] if item["Destination"] == "/data/privacyidea"]
        require(len(actual_mounts) == 1 and actual_mounts[0]["Type"] == "volume"
                and actual_mounts[0]["Name"] == saved["volumes"][app_mount["source"]]["name"],
                "deployed app-state differs from the saved model")
        self.run_recovery_helper(frozen, service, web[0])

    def freeze_legacy_recovery(self, model, service, container, frozen):
        require(model.get("name") == self.options.project, "legacy project selection differs")
        for definition in model["services"].values():
            require(not any(
                value and re.search(r"(?:PASSWORD|SECRET_KEY|PEPPER)$", key)
                for key, value in definition.get("environment", {}).items()
            ), "legacy model contains an embedded credential")

        # Compose labels describe the service definition used at creation.
        # Also inspect image, attachments and grants: neither the hash nor
        # the current tag alone proves what the running container used.
        frozen.write_text(json.dumps(model), encoding="utf-8")
        expected_hash = command(*self.prefix, "-f", str(frozen), *self.profiles,
                                "config", "--hash", service,
                                stage="legacy service definition verification").decode().split()
        actual_hash = container["Config"]["Labels"].get("com.docker.compose.config-hash")
        require(len(expected_hash) == 2 and expected_hash == [service, actual_hash],
                "legacy service definition differs from the deployed container")

        definition = model["services"][service]
        expected_image = command("docker", "image", "inspect", "--format", "{{.Id}}",
                                 definition["image"], stage="legacy image verification").decode().strip()
        require(expected_image == container["Image"], "legacy deployed image differs")
        actual = {entry["Destination"]: entry for entry in container["Mounts"]}
        require(len(actual) == len(container["Mounts"]), "legacy mount destinations are ambiguous")
        expected_mounts = {"/data/privacyidea"}
        for grant in definition.get("secrets", []):
            secret = model["secrets"][grant["source"]]
            target = grant.get("target") or grant["source"]
            if not target.startswith("/"):
                target = "/run/secrets/" + target
            require(set(secret) <= {"name", "file"}, "unsupported legacy secret source")
            expected_mounts.add(target)
            source = Path(secret["file"])
            owned_path(source)
            entry = actual.get(target, {})
            require(entry.get("Type") == "bind" and entry.get("Source") == str(source)
                    and entry.get("RW") is False, "legacy deployed secret grant differs")

        for entry in definition.get("volumes", []):
            expected_mounts.add(entry["target"])
            mount = actual.get(entry["target"], {})
            if entry["type"] == "volume":
                source = model["volumes"][entry["source"]]["name"]
                matches = mount.get("Name") == source
            elif entry["type"] == "bind":
                matches = mount.get("Source") == entry["source"]
            else:
                matches = False
            require(matches and mount.get("Type") == entry["type"]
                    and mount.get("RW") == (not entry.get("read_only", False)),
                    "legacy deployed mount differs")

        require(set(actual) == expected_mounts, "legacy deployed attachment set differs")
        require(actual["/data/privacyidea"]["Type"] in ("bind", "volume"),
                "legacy app-state attachment is unsupported")
        definition["image"] = expected_image
        definition["pull_policy"] = "never"
        definition.pop("build", None)
        frozen.write_text(json.dumps(model), encoding="utf-8")

    def stage_recovery_pair(self, frozen, service, web, archive, options):
        pair = Path(archive).parent
        private_directory(pair)
        require(Path(archive).name == "format-1.tar.gz", "paired staging requires the pair's format-1 archive")
        require(options.app_volume and not (options.force or options.secrets_only or options.identity),
                "paired staging requires a new application volume and no in-place restore flags")
        canonical = decode(frozen.read_bytes())
        env = canonical["services"][service]["environment"]
        vendor = env["PI_DB_VENDOR"]
        mounts = [entry for entry in web["Mounts"] if entry["Destination"] == "/data/privacyidea"]
        require(len(mounts) == 1 and mounts[0]["Type"] == "volume", "paired staging requires a named source volume")
        database = None
        active = [item for item in self.containers() if item["State"]["Status"] not in ("created", "exited", "dead")]
        for item in active:
            label = item["Config"]["Labels"].get("com.docker.compose.service")
            require(label not in STOP_ORDER and label != service and not any(
                item_env.startswith(("PI_DB_VENDOR=", "PI_MANAGED_ROLE=", "PI_CRON_MODE=true"))
                for item_env in item["Config"]["Env"]
            ), "a writer is still active")
        users = command("docker", "ps", "-q", "--filter", f"volume={mounts[0]['Name']}",
                        stage="paired staging writer inspection")
        require(not users.strip(), "the source volume still has an active container")
        if vendor == "mariadb":
            db_service = env.get("PI_DB_HOST")
            require(db_service == "pi-db" and options.database_volume,
                    "MariaDB staging requires the bundled database and a new database volume")
            matches = [item for item in active if item["Config"]["Labels"].get("com.docker.compose.service") == db_service]
            require(len(matches) == 1, "could not identify a running bundled MariaDB")
            db_mounts = [entry for entry in matches[0]["Mounts"] if entry["Destination"] == "/var/lib/mysql"]
            require(len(db_mounts) == 1 and db_mounts[0]["Type"] == "volume",
                    "bundled database volume is unavailable")
            definition = canonical["services"][db_service]
            root_target = definition["environment"]["MARIADB_ROOT_PASSWORD_FILE"]
            grants = []
            for grant in definition.get("secrets", []):
                target = grant.get("target") or grant["source"]
                if not target.startswith("/"):
                    target = "/run/secrets/" + target
                if target == root_target:
                    grants.append(canonical["secrets"][grant["source"]]["file"])
            require(len(grants) == 1, "cannot establish bundled database administrator grant")
            root_secret = Path(grants[0])
            owned_path(root_secret)
            require(re.fullmatch(r"[^,\r\n\"]+", str(root_secret)) is not None,
                    "unsupported bundled database administrator grant path")
            actual = [entry for entry in matches[0]["Mounts"] if entry["Destination"] == root_target]
            require(len(actual) == 1 and actual[0]["Type"] == "bind" and not actual[0]["RW"]
                    and actual[0]["Source"] == str(root_secret),
                    "bundled database administrator grant differs from deployed mount")
            database = {"image": matches[0]["Image"], "user": env["PI_DB_USER"], "name": env["PI_DB_NAME"],
                        "original": db_mounts[0]["Name"], "destination": options.database_volume,
                        "root_secret": str(root_secret)}
        else:
            require(vendor == "sqlite" and not options.database_volume, "unsupported paired staging backend")

        module = runpy.run_path(str(Path(__file__).resolve().with_name("managed-pair.py")))
        try:
            revision = module["stage_pair"](pair, self.options.project, service, mounts[0]["Name"],
                                            vendor, web["Image"], options.app_volume, database)
        except module["PairError"] as error:
            raise Refusal(str(error)) from None
        except (OSError, ValueError, tarfile.TarError):
            raise Refusal("paired archive could not be verified or staged") from None
        print(f"Staged and verified application volume: {options.app_volume}")
        if options.database_volume:
            print(f"Staged MariaDB volume: {options.database_volume}")
        print(f"Verified prior schema revision: {revision}")
        print("Source retained. The staged volumes have not been attached to the deployment.")

    def run_recovery_helper(self, frozen, service, web):
        env = dict(os.environ, COMPOSE_PROJECT_NAME=self.options.project,
                   COMPOSE_PROFILES=",".join(self.options.profile), PI_COMPOSE_FILE=str(frozen))
        helper = Path(__file__).resolve().with_name(f"{self.options.action}.sh")
        args = list(self.options.helper_args)
        if self.options.action == "restore":
            require(args and not args[0].startswith("-"), "restore requires an archive path")
            archive_input = Path(args.pop(0)).absolute()
            archive = str(archive_input.resolve())
            options = restore_arguments(args)
            if options.app_volume or options.database_volume:
                require(archive_input == Path(archive), "paired archive path must be canonical")
                self.stage_recovery_pair(frozen, service, web, archive, options)
                return
            args = [archive, *legacy_restore_flags(options)]
        else:
            args = backup_arguments(args)
        output = command("bash", str(helper), *args, "--app-service", service,
                         stage=f"managed {self.options.action}", env=env)
        sys.stdout.buffer.write(output)

    def verify_isolated(self, model, service, database, checks):
        """Run checks inside an isolated one-off and remove all temporary attachments."""
        project = self.options.project
        name = f"{project}-verify"
        vendor = model["services"][service]["environment"]["PI_DB_VENDOR"]
        require(vendor in ("sqlite", "mariadb"), "unsupported verifier backend")
        require(vendor == "sqlite" if database is None else vendor == "mariadb",
                "verifier database attachment does not match backend")
        census = command("docker", "ps", "-a", "--format", "{{.Names}}", stage="verifier census")
        require(name not in census.decode().splitlines(), "a verifier with this name already exists")
        with tempfile.TemporaryDirectory(prefix="verifier-", dir=self.store) as temporary:
            path = Path(temporary) / "compose.json"
            network = f"{project}-{Path(temporary).name}" if database else None
            derived = verifier_model(model, service, network)
            path.write_text(json.dumps(derived), encoding="utf-8")
            verifier = None
            created_network = None
            try:
                if database:
                    require(model["services"][service]["environment"].get("PI_DB_HOST") == "pi-db",
                            "external verifier database is unsupported")
                    created_network = command("docker", "network", "create", "--internal", network,
                                              stage="create private verifier network").decode().strip()
                    command("docker", "network", "connect", "--alias", "pi-db", created_network, database,
                            stage="attach database for verification")
                command(*self.prefix, "-f", str(path), "run", "-d", "--no-deps", "--name", name, service,
                        stage="start isolated verifier")
                item, = decode(command("docker", "inspect", name, stage="inspect isolated verifier"))
                labels = item["Config"]["Labels"]
                require(labels.get("com.docker.compose.project") == project
                        and labels.get("com.docker.compose.service") == service
                        and labels.get("com.docker.compose.oneoff", "").lower() == "true",
                        "unexpected verifier identity")
                verifier = item["Id"]
                require(not item["HostConfig"]["PortBindings"]
                        and not any((item["NetworkSettings"]["Ports"] or {}).values()),
                        "verifier exposes host ports")
                memberships = set(item["NetworkSettings"]["Networks"])
                if network:
                    private, = decode(command("docker", "network", "inspect", created_network,
                                              stage="inspect private verifier network"))
                    require(memberships == {network} and private["Internal"] is True
                            and set(private["Containers"]) == {database, verifier},
                            "unexpected verifier network membership")
                else:
                    require(item["HostConfig"]["NetworkMode"] == "none"
                            and memberships <= {"none"}, "SQLite verifier is networked")
                require(not any(value.startswith("PI_ADMIN_") for value in item["Config"]["Env"]),
                        "verifier retains bootstrap administrator environment")
                expected_targets = {entry["target"] for entry in derived["services"][service].get("volumes", [])}
                for grant in derived["services"][service]["secrets"]:
                    target = grant.get("target") or grant["source"]
                    expected_targets.add(target if target.startswith("/") else f"/run/secrets/{target}")
                require({entry["Destination"] for entry in item["Mounts"]} == expected_targets,
                        "unexpected verifier mounts")
                endpoint = self.wait_verifier(verifier)
                scheme, port = endpoint.split(":")[0], endpoint.rsplit(":", 1)[1]
                targets = [name]
                if network:
                    address = item["NetworkSettings"]["Networks"][network]["IPAddress"]
                    require(re.fullmatch(r"[0-9]+(?:\.[0-9]+){3}", address), "missing private verifier address")
                    targets.append(address)
                peers = model.get("networks", {})
                for key in ("default", "tls_proxy"):
                    if key in peers:
                        peer = peers[key]["name"]
                        networks = command("docker", "network", "ls", "--format", "{{.Name}}",
                                           stage="discover verifier peer networks").decode().splitlines()
                        if peer in networks:
                            command("docker", "run", "--rm", "--pull", "never", "--network", peer,
                                    "--read-only", "--entrypoint", "python", item["Image"],
                                    "-c", PEER_PROBE, scheme, port, *targets, stage=f"prove isolation from {key}")
                checks(verifier)
            finally:
                # A failed Compose run can leave a container behind before returning an ID.
                if verifier is None:
                    candidates = self.containers()
                    for item in candidates:
                        labels = item["Config"]["Labels"]
                        if (item["Name"] == f"/{name}" and labels.get("com.docker.compose.service") == service
                                and labels.get("com.docker.compose.oneoff", "").lower() == "true"):
                            verifier = item["Id"]
                            break
                try:
                    if verifier:
                        command("docker", "rm", "-f", verifier, stage="remove isolated verifier")
                finally:
                    if created_network:
                        try:
                            network_info, = decode(command("docker", "network", "inspect", created_network,
                                                           stage="inspect verifier network for cleanup"))
                            if database in network_info["Containers"]:
                                command("docker", "network", "disconnect", created_network, database,
                                        stage="detach verifier database")
                        finally:
                            command("docker", "network", "rm", created_network, stage="remove verifier network")

    def verify_migration_path(self, model, service, database, config, plan, phase,
                              credential_input, selected_checks):
        require(phase in ("upgrade", "rollback"), "invalid verification phase")
        expected = plan["revision"][phase]
        checks = plan["checks"]
        require(set(checks) == EVIDENCE_REASONS.keys(), "incomplete recorded verification checks")
        requested = {name for name, entry in checks.items() if entry[phase]["status"] == "selected"}
        require(set(selected_checks) == requested, "selected deployment check inputs are incomplete")

        def verify(container):
            evidence = verify_upgrade_state(
                container, config, expected,
                prior_without_canary=phase == "rollback" and plan["prior_without_canary"] is True,
            )
            for name in requested:
                require(evidence[name] == "available", f"selected {name} check became unavailable")
            username, password = credential_input()
            try:
                verify_admin(container, username, password)
            finally:
                del password
            for name in sorted(requested):
                require(selected_checks[name](container) is True, f"selected {name} check failed")

        self.verify_isolated(model, service, database, verify)

    def wait_verifier(self, verifier):
        deadline = time.monotonic() + 120
        while time.monotonic() < deadline:
            state = decode(command("docker", "inspect", "--format", "{{json .State}}", verifier,
                                   stage="inspect verifier readiness"))
            require(state["Running"], "isolated verifier stopped before readiness")
            try:
                return verifier_endpoint(verifier)
            except Refusal:
                time.sleep(1)
        raise Refusal("isolated verifier did not become ready before the deadline")

    def wait_service(self, service, expected, seconds):
        def regular():
            return [item for item in self.containers()
                    if item["Config"]["Labels"].get("com.docker.compose.service") == service
                    and item["Config"]["Labels"].get("com.docker.compose.oneoff", "").lower() == "false"]

        candidates = regular()
        require(len(candidates) == 1, f"cannot identify regular {service} container")
        identifier = candidates[0]["Id"]
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            items = regular()
            require(len(items) == 1 and items[0]["Id"] == identifier,
                    f"{service} changed during verification")
            state = items[0]["State"]
            if expected == "completed" and state["Status"] == "exited":
                require(state["ExitCode"] == 0, f"{service} failed (exit {state['ExitCode']})")
                return
            if expected == "healthy" and state.get("Health", {}).get("Status") == "healthy":
                return
            require(state["Status"] not in ("dead", "exited"), f"{service} stopped during startup")
            time.sleep(1)
        raise Refusal(f"{service} did not become {expected} before the deadline")


def restore_arguments(values):
    parser = argparse.ArgumentParser(prog="managed-compose restore")
    parser.add_argument("--force", action="store_true")
    parser.add_argument("--secrets-only", action="store_true")
    parser.add_argument("--identity", type=Path)
    parser.add_argument("--app-volume")
    parser.add_argument("--database-volume")
    return parser.parse_args(values)


def legacy_restore_flags(result):
    flags = []
    if result.force:
        flags.append("--force")
    if result.secrets_only:
        flags.append("--secrets-only")
    if result.identity:
        flags.extend(("--identity", str(result.identity.resolve())))
    return flags


def backup_arguments(values):
    parser = argparse.ArgumentParser(prog="managed-compose backup")
    parser.add_argument("--encrypt", action="store_true")
    parser.add_argument("--db-service")
    parser.add_argument("--capture-pair", type=Path)
    result = parser.parse_args(values)
    flags = ["--encrypt"] if result.encrypt else []
    if result.db_service:
        flags.extend(("--db-service", result.db_service))
    if result.capture_pair:
        flags.extend(("--capture-pair", str(result.capture_pair.absolute())))
    return flags


def bind(source, target):
    require(not any(ch in str(source) + str(target) for ch in ',\r\n"'), "unsupported bind path")
    return f"type=bind,source={source},target={target},readonly"


def interrupted(_signal, _frame):
    raise Refusal("interrupted")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("-p", required=True, dest="project")
    parser.add_argument("-f", required=True, action="append", dest="file")
    parser.add_argument("--profile", choices=("cron", "tls"), action="append", default=[])
    parser.add_argument("action", choices=("up", "stop", "down", "upgrade", "rollback", "backup", "restore"))
    parser.add_argument("helper_args", nargs=argparse.REMAINDER)
    options = parser.parse_args()
    try:
        require(options.action in ("backup", "restore") or not options.helper_args,
                "unexpected arguments for managed action")
        os.umask(0o077)
        signal.signal(signal.SIGTERM, interrupted)
        signal.signal(signal.SIGINT, interrupted)
        require(re.fullmatch(r"[a-z0-9][a-z0-9_-]*", options.project), "invalid project name")
        require(not any(os.environ.get(key) for key in
                        ("COMPOSE_FILE", "COMPOSE_PROFILES", "COMPOSE_PROJECT_NAME", "COMPOSE_ENV_FILES", "PI_COMPOSE_FILE")),
                "implicit Compose selection is unsupported")
        options.file = [str(Path(file).absolute()) for file in options.file]
        for file in options.file:
            owned_path(Path(file))
        root = Path(os.environ.get("PI_MANAGED_STORE", Path.home() / ".local/state/privacyidea-compose"))
        private_directory(root)
        check_daemon()
        store = root / options.project
        store.mkdir(mode=0o700, exist_ok=True)
        private_directory(store)
        descriptor = os.open(store / "launcher.lock", os.O_CREAT | os.O_NOFOLLOW | os.O_RDWR, 0o600)
        with os.fdopen(descriptor, "rb") as lock:
            info = os.fstat(lock.fileno())
            require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_uid == os.getuid()
                    and stat.S_IMODE(info.st_mode) == 0o600, "invalid project lock")
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise Refusal("another managed action owns this project") from None
            launcher = Launcher(options, store)
            if options.action == "up":
                launcher.up()
            elif options.action in ("stop", "down"):
                launcher.drain(remove=options.action == "down")
                if options.action == "down":
                    launcher.prune_generations()
            elif options.action in ("backup", "restore"):
                launcher.recovery()
            elif options.action == "upgrade":
                launcher.upgrade()
            else:
                raise Refusal("automated rollback is deferred; use the manual recovery runbook")
    except Refusal as error:
        print(f"Managed Compose refused: {error}.", file=sys.stderr)
        return 1
    except (OSError, KeyError, ValueError, TypeError, IndexError):
        print("Managed Compose refused: configuration or runtime identity could not be verified.", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
