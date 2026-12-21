#!/usr/bin/env bats
#
# Built-image compose hardening suite, migrated from the image half of
# tests/test-compose-hardening.sh (task 4.5). The image defaults to
# privacyidea:test and can be overridden with IMAGE for baseline comparisons.

load "${BATS_TEST_DIRNAME}/../helpers/load.bash"

ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
HELPER="$ROOT/tests/helpers/compose.bash"
IMAGE_REF="${IMAGE:-privacyidea:test}"

git_clear=(-u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE
  -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES
  -u GIT_COMMON_DIR -u GIT_NAMESPACE)

run_image_bundle() {
  local image="$1"
  run env "${git_clear[@]}" bash -c '
    set -uo pipefail
    source "$1"
    root="$2"
    image="$3"
    result=0
    check_inventory "$root" || result=1
    check_render "$root" docker-compose.yml "*" || result=1
    check_render "$root" example/docker-compose-posgresql.yml "*" || result=1
    check_render "$root" docker-compose.yml "" || result=1
    check_render "$root" docker-compose.yml tls || result=1
    check_health "$root" docker-compose.yml "$image" || result=1
    exit "$result"
  ' _ "$HELPER" "$ROOT" "$image"
}

@test "built-image hardening checks pass every assertion" {
  require_tool docker
  require_image "$IMAGE_REF"
  require_compose

  run_image_bundle "$IMAGE_REF"
  assert_success
  local passes
  passes="$(printf '%s\n' "$output" | grep -c '^\[PASS\]')"
  assert_equal "$passes" 94
  assert_output --partial "[PASS] image '$IMAGE_REF' is available"
  assert_output --partial "[PASS] image '$IMAGE_REF': HEALTHCHECK metadata matches the rendered compose probe"
  refute_output --partial "[FAIL]"
}

@test "image HEALTHCHECK metadata matches the rendered compose probe" {
  require_image "$IMAGE_REF"
  require_compose

  run_image_bundle "$IMAGE_REF"
  assert_success
  assert_output --partial "[PASS] image '$IMAGE_REF': HEALTHCHECK metadata matches the rendered compose probe"
}

@test "a missing local image is refused naming the build command" {
  require_compose
  run env "${git_clear[@]}" bash -c '
    source "$1"
    check_health "$2" docker-compose.yml privacyidea-missing-runtime:test
  ' _ "$HELPER" "$ROOT"
  assert_failure 1
  assert_output --partial "image 'privacyidea-missing-runtime:test' is not available; run: make build IMAGE=privacyidea IMAGE_TAG=test"
}

@test "require_image refuses an absent local image without pulling" {
  fake_image() {
    require_image privacyidea-missing-runtime:test
  }
  run fake_image
  assert_failure 1
  assert_output --partial "required local image 'privacyidea-missing-runtime:test' is not present"
}

@test "Compose older than 2.24 is refused before rendering" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho 2.23.0\n' > "$BATS_TEST_TMPDIR/bin/docker"
  chmod 755 "$BATS_TEST_TMPDIR/bin/docker"
  fake_compose() {
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" require_compose
  }
  run fake_compose
  assert_failure 1
  assert_output --partial "older than the required 2.24"
}

@test "an unavailable Compose is reported, not guessed" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho "compose query unavailable" >&2\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/docker"
  chmod 755 "$BATS_TEST_TMPDIR/bin/docker"
  fake_compose() {
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" require_compose
  }
  run fake_compose
  assert_failure 1
  assert_output --partial "docker compose is not available"
}

teardown() {
  if [ -n "${managed_fixture_name:-}" ]; then
    docker rm -f "$managed_fixture_name" >/dev/null 2>&1 || true
    docker volume rm "$managed_fixture_name" >/dev/null 2>&1 || true
  fi
}

@test "managed SQLite init publishes a reusable generation and admits web" {
  require_tool docker
  require_tool jq
  require_image "$IMAGE_REF"

  local name="pi-managed-test-${BASHPID}-$BATS_TEST_NUMBER"
  local reference="$BATS_TEST_TMPDIR/reference.json"
  docker volume create "$name" >/dev/null
  managed_fixture_name="$name"
  local config=(
    -e PI_DB_VENDOR=sqlite -e PI_SECRET_KEY=fixture -e PI_PEPPER=fixture
    -e GUNICORN_WEB_CONCURRENCY=1
  )
  docker run --rm --read-only --network none --tmpfs /tmp:mode=1777 \
    "${config[@]}" -e PI_MANAGED_ROLE=init -v "$name:/data/privacyidea:ro" \
    "$IMAGE_REF" --resolve-only init |
    jq -e '{generation:"fixture", identity}' > "$reference"
  chmod 0444 "$reference"

  local runtime=(
    "${config[@]}" -e PI_MANAGED_GENERATION=fixture
    -v "$name:/data/privacyidea"
    -v "$reference:/run/pi-managed/reference.json:ro"
  )
  local attempt
  for attempt in first repeat; do
    run docker run --rm "${runtime[@]}" -e PI_MANAGED_ROLE=init \
      -e PI_ADMIN_USER=admin -e PI_ADMIN_PASSWORD=disposable-admin "$IMAGE_REF"
    assert_success
  done

  run docker run --rm "${runtime[@]}" -e PI_MANAGED_ROLE=web \
    -e PI_MANAGED_GENERATION=stale "$IMAGE_REF"
  assert_failure 1
  assert_output --partial "validated deployment reference required"

  docker run -d --name "$name" "${runtime[@]}" -e PI_MANAGED_ROLE=web "$IMAGE_REF" >/dev/null
  local tick
  for tick in {1..30}; do
    if docker exec "$name" /usr/local/bin/privacyidea_healthcheck.sh >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done
  run docker exec "$name" /usr/local/bin/privacyidea_healthcheck.sh
  assert_success
}

@test "paired app state rejects archive entries that escape or shadow the destination" {
  require_tool python3

  run python3 - "$ROOT/scripts/managed-pair.py" <<'PY'
import hashlib
from pathlib import Path
import runpy
import sys
import tarfile
import tempfile

pair = runpy.run_path(sys.argv[1])
index = pair["members_by_path"]
refusal = pair["PairError"]


def directory(name):
    member = tarfile.TarInfo(name)
    member.type = tarfile.DIRTYPE
    return member


root = directory(".")
nested = directory("./keys")
regular = tarfile.TarInfo("./keys/encfile")
assert set(index([root, nested, regular])) == {".", "keys", "keys/encfile"}

link = tarfile.TarInfo("./keys")
link.type = tarfile.SYMTYPE
link.linkname = "other"
for invalid in (
    [root, tarfile.TarInfo("../outside")],
    [root, link, regular],
    [root, nested, regular, tarfile.TarInfo("keys/encfile")],
):
    try:
        index(invalid)
    except refusal:
        continue
    raise AssertionError("unsafe app tree accepted")

with tempfile.TemporaryDirectory() as scratch:
    source = Path(scratch) / "pair"
    target = Path(scratch) / "snapshot"
    source.mkdir()
    target.mkdir()
    lines = []
    for name in sorted(pair["PAIR_FILES"]):
        payload = b"{}" if name == "deployment.json" else name.encode()
        (source / name).write_bytes(payload)
        lines.append(hashlib.sha256(payload).hexdigest() + "  " + name)
    (source / "PAIR.SHA256").write_text("\n".join(lines) + "\n", encoding="ascii")
    assert pair["snapshot"](source, target) == {}
    (source / "app-tree.tar").write_bytes(b"changed")
    try:
        pair["snapshot"](source, target)
    except refusal as error:
        assert "checksum mismatch" in str(error)
    else:
        raise AssertionError("changed app tree accepted")
PY
  assert_success
}

@test "isolated verifier strips legacy bootstrap grants and refuses a retained alias" {
  require_tool python3

  run python3 - "$ROOT/scripts/managed-compose.py" "$BATS_TEST_TMPDIR" <<'PY'
from pathlib import Path
import runpy
import sys

api = runpy.run_path(sys.argv[1])
derive = api["verifier_model"]
root = Path(sys.argv[2])
admin = root / "bootstrap-admin"
admin.write_text("disposable")
alias = root / "retained-credential"
alias.hardlink_to(admin)


def source_identity(path):
    info = path.stat()
    return {path: (info.st_dev, info.st_ino)}


# The Bats temporary directory may have a shared ancestor such as /tmp.
# Test the inode comparison independently of the host ownership policy.
derive.__globals__["source_snapshot"] = source_identity
model = {
    "name": "isolated-fixture",
    "services": {
        "legacy": {
            "image": "legacy:test",
            "environment": {
                "PI_ADMIN_USER": "fixture-admin",
                "PI_ADMIN_PASSWORD_FILE": "/run/secrets/bootstrap",
            },
            "secrets": [{"source": "bootstrap", "target": "bootstrap"}],
            "ports": [{"target": 8080, "published": "8080"}],
            "networks": {"default": None, "tls_proxy": None},
        },
    },
    "secrets": {"bootstrap": {"file": str(admin)}},
}
sqlite = derive(model, "legacy")["services"]["legacy"]
assert sqlite["network_mode"] == "none"
assert sqlite["environment"] == {} and sqlite["secrets"] == []
assert "ports" not in sqlite and "networks" not in sqlite
assert model["services"]["legacy"]["environment"]["PI_ADMIN_USER"] == "fixture-admin"
assert model["services"]["legacy"]["secrets"] == [{"source": "bootstrap", "target": "bootstrap"}]

mariadb = derive(model, "legacy", "private-db")
assert mariadb["services"]["legacy"]["networks"] == {"verification": None}
assert mariadb["networks"] == {"verification": {"name": "private-db", "external": True}}

model["secrets"]["runtime"] = {"file": str(alias)}
model["services"]["legacy"]["secrets"].append({"source": "runtime"})
try:
    derive(model, "legacy")
except api["Refusal"] as error:
    assert "aliased" in str(error)
else:
    raise AssertionError("retained hard-link alias was accepted")
PY
  assert_success
}

@test "upgrade evidence refuses selected checks missing on either path" {
  require_tool python3

  run python3 - "$ROOT/scripts/managed-compose.py" "$BATS_TEST_TMPDIR" <<'PY'
from argparse import Namespace
import hashlib
import json
from pathlib import Path
import runpy
import sys

api = runpy.run_path(sys.argv[1])
classify = api["classify_verification_evidence"]
prior = {"hotp": "absent", "historical_audit": "unknown", "new_audit": "absent"}
target = {"hotp": "available", "historical_audit": "unknown", "new_audit": "available"}
unselected = classify(prior, target, set())
assert unselected["hotp"]["rollback"]["status"] == "not-applicable"
assert unselected["historical_audit"]["upgrade"]["status"] == "unknown-unselected"
assert unselected["new_audit"]["upgrade"]["status"] == "available-unselected"
for check in prior:
    for paths in ((prior, target), (target, prior)):
        try:
            classify(*paths, {check})
        except api["Refusal"] as error:
            assert f"selected {check}" in str(error)
        else:
            raise AssertionError(f"selected {check} unexpectedly accepted")

store = Path(sys.argv[2])
record = store / "record"
record.mkdir(mode=0o700)
pair = record / "pair"
pair.mkdir(mode=0o700)
files = {"app-tree.tar": b"tree", "format-1.tar.gz": b"archive",
         "deployment.json": b'{"project":"fixture"}'}
lines = []
for name, content in files.items():
    (pair / name).write_bytes(content)
    (pair / name).chmod(0o600)
    lines.append(f"{hashlib.sha256(content).hexdigest()}  {name}\n")
inventory = "".join(lines).encode()
(pair / "PAIR.SHA256").write_bytes(inventory)
(pair / "PAIR.SHA256").chmod(0o600)
checksum = hashlib.sha256(inventory).hexdigest()
save = api["save_verification_plan"]
save.__globals__["private_directory"] = lambda _path: None
revisions = {"upgrade": "target", "rollback": "prior"}
state = dict(target, revision="prior", canary_present=True)
recorded = save(record, checksum, revisions, state, state, {"hotp"})
destination = record / "verification.json"
assert json.loads(destination.read_bytes()) == recorded
assert destination.stat().st_mode & 0o777 == 0o600
try:
    save(record, checksum, revisions, state, state, set())
except api["Refusal"] as error:
    assert "already recorded" in str(error)
else:
    raise AssertionError("recorded selections could be replaced")
assert json.loads(destination.read_bytes()) == recorded


launcher = api["Launcher"](Namespace(project="fixture", file=[], profile=[]), store)
launcher.verify_recovery_record.__globals__["owned_path"] = lambda path: path.stat()
assert launcher.verify_recovery_record(record) == recorded
(pair / "app-tree.tar").write_bytes(b"changed")
try:
    launcher.verify_recovery_record(record)
except api["Refusal"] as error:
    assert "checksum mismatch" in str(error)
else:
    raise AssertionError("changed recovery pair was accepted")
launcher.verify_isolated = lambda _model, _service, _database, action: action("verifier")
globals_ = launcher.verify_migration_path.__globals__
events = []
globals_["verify_upgrade_state"] = lambda *_args, **_kwargs: target
globals_["verify_admin"] = lambda *_args: events.append("login")
plan = {
    "revision": {"upgrade": "target", "rollback": "prior"},
    "prior_without_canary": False,
    "checks": classify(target, target, {"hotp"}),
}


def credentials():
    events.append("credential")
    return "admin", "disposable"


def hotp(_container):
    events.append("hotp")
    return False


for phase in ("upgrade", "rollback"):
    try:
        launcher.verify_migration_path({}, "pi", None, "/fixture/config", plan, phase,
                                       credentials, {"hotp": hotp})
    except api["Refusal"] as error:
        assert "selected hotp check failed" in str(error)
    else:
        raise AssertionError("failed selected check permitted release")
    assert events == ["credential", "login", "hotp"]
    events.clear()
PY
  assert_success
}

@test "a migration attempt keeps startup blocked after a failed verifier" {
  require_tool python3

  run python3 - "$ROOT/scripts/managed-compose.py" "$BATS_TEST_TMPDIR" <<'PY'
from argparse import Namespace
from pathlib import Path
import runpy
import sys

api = runpy.run_path(sys.argv[1])
store = Path(sys.argv[2])
record = store / "recovery"
record.mkdir(mode=0o700)
launcher = api["Launcher"](Namespace(project="fixture", file=[], profile=[]), store)
events = []
launcher.drain = lambda: events.append("drain")
launcher.containers = lambda: [{"Id": "db", "State": {"Health": {"Status": "healthy"}}}]
recorded_plan = {"checks": "fixture"}
launcher.verify_recovery_record = lambda _record: recorded_plan
launcher.complete_regular_init = lambda _: events.append("regular-init")
launcher.release_managed_services = lambda *_: events.append("release")
globals_ = launcher.apply_preflighted_upgrade.__globals__
globals_["private_directory"] = lambda _path: None
pending = store / "migration-pending.json"


def command(*args, **kwargs):
    assert args[-5:] == ("run", "--rm", "--no-deps", "pi-init", "upgrade")
    assert pending.is_file()
    events.append("migration")


def refuse(plan):
    assert plan is recorded_plan
    events.append("verify")
    raise api["Refusal"]("failed readiness")


globals_["command"] = command
try:
    launcher.apply_preflighted_upgrade(("compose",), "db", record, refuse, [])
except api["Refusal"] as error:
    assert str(error) == "failed readiness"
else:
    raise AssertionError("failed verifier was accepted")
assert events == ["drain", "migration", "regular-init", "verify", "drain"]
assert pending.is_file()
for attempt in (launcher.up, lambda: launcher.apply_preflighted_upgrade(("compose",), "db", record, refuse, [])):
    try:
        attempt()
    except api["Refusal"] as error:
        assert "requires verified paired recovery" in str(error)
    else:
        raise AssertionError("an incomplete migration allowed startup or retry")
assert "release" not in events

launcher.apply_preflighted_rollback.__globals__["owned_path"] = lambda path: path.stat()
pending.chmod(0o600)
events.clear()
try:
    launcher.apply_preflighted_rollback(record, lambda: events.append("restore"),
                                       refuse, lambda: events.append("replay"))
except api["Refusal"] as error:
    assert str(error) == "failed readiness"
else:
    raise AssertionError("failed rollback verifier was accepted")
assert events == ["drain", "restore", "verify", "drain"]
assert pending.is_file()
events.clear()
def approve(plan):
    assert plan is recorded_plan
    events.append("verify")


launcher.apply_preflighted_rollback(record, lambda: events.append("restore"),
                                   approve, lambda: events.append("replay"))
assert events == ["drain", "restore", "verify", "replay"]
assert not pending.exists()
PY
  assert_success
}
