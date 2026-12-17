#!/usr/bin/env bats
#
# Fail-closed regression cases for the compose hardening predicates, migrated
# from tests/test-compose-hardening-cases.sh (task 4.3). Each baseline
# expect_result/expect_env_result call site is one named scenario; the guard
# contract and caller/Git-environment checks are preserved too.

load "${BATS_TEST_DIRNAME}/../helpers/load.bash"

ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
HELPER="$ROOT/tests/helpers/compose.bash"
PI_MAPPING='127.0.0.1:8080->8080/tcp'

setup_file() {
  require_tool bash
  require_tool git
  require_tool jq
  require_tool python3
  require_compose
}

setup() {
  require_tool bash
  require_tool git
  require_tool jq
  require_tool python3

  scratch="$BATS_TEST_TMPDIR/repo"
  work_dir="$BATS_TEST_TMPDIR/work"
  mkdir -p "$scratch/example" "$work_dir" "$work_dir/caddy-bin"
  real_docker="$(command -v docker)"

  git_clear=(-u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE
    -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES
    -u GIT_COMMON_DIR -u GIT_NAMESPACE)
  env "${git_clear[@]}" git -C "$scratch" init -q
  reset_fixtures

  cat > "$work_dir/caddy-bin/caddy" <<'EOF'
#!/bin/sh
if [ -n "${STUB_ENV_FILE:-}" ]; then
  env >"$STUB_ENV_FILE"
fi
printf 'stub-caddy-ran\n'
exit 0
EOF
  chmod 755 "$work_dir/caddy-bin/caddy"
}

reset_fixtures() {
  cp "$ROOT/docker-compose.yml" "$scratch/docker-compose.yml"
  cp "$ROOT/example/docker-compose-posgresql.yml" "$scratch/example/docker-compose-posgresql.yml"
  cp "$ROOT/caddy-guard.sh" "$scratch/caddy-guard.sh"
  rm -f "$scratch/example/docker-compose-café.yml" "$scratch/Docker-Compose-Test.YML"
  env "${git_clear[@]}" git -C "$scratch" add -A
}

mutate_file() {
  local file="$1" old="$2" new="$3"
  python3 - "$scratch/$file" "$old" "$new" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = sys.argv[2].replace("\\n", "\n")
replacement = sys.argv[3].replace("\\n", "\n")
assert needle in text, "mutation target not found: %r" % needle
path.write_text(text.replace(needle, replacement, 1))
PY
}

mutate_compose() {
  mutate_file docker-compose.yml "$1" "$2"
}

run_bundle() {
  run env "${git_clear[@]}" "$@" bash -c '
    set -uo pipefail
    source "$1"
    root="$2"
    result=0
    check_inventory "$root" || result=1
    check_render "$root" docker-compose.yml "*" || result=1
    check_render "$root" example/docker-compose-posgresql.yml "*" || result=1
    check_render "$root" docker-compose.yml "" || result=1
    check_render "$root" docker-compose.yml tls || result=1
    exit "$result"
  ' _ "$HELPER" "$scratch"
}

expect_result() {
  local expected_status="$1" expected_output="$2"
  shift 2
  run_bundle "$@"
  if [[ "$expected_status" -eq 0 ]]; then
    assert_success
  else
    assert_failure "$expected_status"
  fi
  if [[ -n "$expected_output" ]]; then
    assert_output --partial "$expected_output"
  fi
}

write_image_shim() {
  mkdir -p "$work_dir/bin"
  cat > "$work_dir/bin/docker" <<EOF
#!/usr/bin/env bash
if [ "\$1" = "image" ] && [ "\$2" = "inspect" ] && [ -n "\${FAKE_INSPECT:-}" ]; then
  cat "\$FAKE_INSPECT"
  exit 0
fi
exec "$real_docker" "\$@"
EOF
  chmod 755 "$work_dir/bin/docker"
}

make_inspect() {
  local interval_ns="$1" file="$2"
  python3 - "$interval_ns" "$file" <<'PY'
import json
import sys

with open(sys.argv[2], "w") as handle:
    json.dump([{"Config": {"Healthcheck": {
        "Test": ["CMD", "/usr/local/bin/privacyidea_healthcheck.sh"],
        "Interval": int(sys.argv[1]),
        "Timeout": 5000000000,
        "StartPeriod": 30000000000,
        "Retries": 3,
    }}}], handle)
PY
}

run_guard() {
  run env -i PATH="$work_dir/caddy-bin:$PATH" "$@" bash -c 'cd "$1"; exec sh ./caddy-guard.sh' _ "$scratch"
}

@test "baseline contract holds" {
  expect_result 0 ""
}

@test "a profiled service without hardening is refused" {
  python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = "\nsecrets:\n"
assert needle in text
block = "\n  profiled:\n    image: redis:8\n    profiles: [\"extra\"]\n"
path.write_text(text.replace(needle, block + needle, 1))
PY
  expect_result 1 "service 'profiled'"
}

@test "a disabled readiness probe is refused" {
  mutate_compose "      start_period: 30s\n" "      start_period: 30s\n      disable: true\n"
  expect_result 1 "enabled shared readiness probe"
}

@test "an exception with a local build is refused" {
  mutate_compose "  pi-db:\n    image: mariadb:10.11\n" \
    "  pi-db:\n    build: .\n    image: mariadb:10.11\n"
  expect_result 1 "does not drop every capability"
}

@test "a non-ASCII compose basename is refused" {
  printf 'services: {}\n' > "$scratch/example/docker-compose-café.yml"
  env "${git_clear[@]}" git -C "$scratch" add -A
  expect_result 1 "unclassified compose file 'example/docker-compose-café.yml'"
}

@test "a case-variant fixture name is refused" {
  printf 'services: {}\n' > "$scratch/Docker-Compose-Test.YML"
  env "${git_clear[@]}" git -C "$scratch" add -A
  expect_result 1 "unclassified compose file 'Docker-Compose-Test.YML'"
}

@test "a case-variant fixture name is refused under inherited nocasematch" {
  printf 'services: {}\n' > "$scratch/Docker-Compose-Test.YML"
  env "${git_clear[@]}" git -C "$scratch" add -A
  run env "${git_clear[@]}" bash -O nocasematch -c '
    set -uo pipefail
    source "$1"
    root="$2"
    result=0
    check_inventory "$root" || result=1
    check_render "$root" docker-compose.yml "*" || result=1
    check_render "$root" example/docker-compose-posgresql.yml "*" || result=1
    check_render "$root" docker-compose.yml "" || result=1
    check_render "$root" docker-compose.yml tls || result=1
    exit "$result"
  ' _ "$HELPER" "$scratch"
  assert_failure 1
  assert_output --partial "unclassified compose file 'Docker-Compose-Test.YML'"
}

@test "a broken required compose file is refused" {
  printf 'services: [\n' > "$scratch/example/docker-compose-posgresql.yml"
  expect_result 1 "rendering failed"
}

@test "an unusable TMPDIR fails before any fixture is written" {
  expect_result 1 "cannot create a work directory" TMPDIR=/nonexistent/absent
}

@test "a removed capability drop is refused" {
  mutate_compose '    cap_drop:\n      - "ALL"\n' ""
  expect_result 1 "does not drop every capability"
}

@test "an added capability is refused" {
  mutate_compose '    cap_drop:\n      - "ALL"\n' \
    '    cap_drop:\n      - "ALL"\n    cap_add:\n      - "SYS_ADMIN"\n'
  expect_result 1 "declares a capability addition"
}

@test "a capability added to a named exception is refused" {
  mutate_compose "  pi-db:\n" "  pi-db:\n    cap_add:\n      - \"SYS_ADMIN\"\n"
  expect_result 1 "declares a capability addition"
}

@test "privileged mode is refused" {
  mutate_compose "  pi:\n    build: .\n" "  pi:\n    privileged: true\n    build: .\n"
  expect_result 1 "sets privileged: true"
}

@test "a changed probe timing is refused" {
  mutate_compose "      interval: 30s\n" "      interval: 60s\n"
  expect_result 1 "probe timings 30s/5s/3/30s"
}

@test "a changed logging option is refused" {
  mutate_compose '        max-file: "5"\n' '        max-file: "3"\n'
  expect_result 1 "does not bound its logs at max-file 5"
}

@test "a missing expected service is refused" {
  python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
start = text.index("  wp:\n")
end = text.index("\nsecrets:\n", start)
path.write_text(text[:start] + text[end + 1:])
PY
  expect_result 1 "expected service 'wp' is missing"
}

@test "a broad privacyIDEA publish is refused" {
  mutate_compose "      - '127.0.0.1:8080:8080'\n" "      - '8080:8080'\n"
  expect_result 1 "service 'pi' publishes '0.0.0.0:8080->8080/tcp' instead of exactly '$PI_MAPPING'"
}

@test "the example stack's broad publish is refused" {
  mutate_file example/docker-compose-posgresql.yml \
    "      - '127.0.0.1:8080:8080'\n" "      - '8080:8080'\n"
  expect_result 1 "service 'privacyidea' publishes '0.0.0.0:8080->8080/tcp' instead of exactly '$PI_MAPPING'"
}

@test "a different loopback host port is refused" {
  mutate_compose "      - '127.0.0.1:8080:8080'\n" "      - '127.0.0.1:8082:8080'\n"
  expect_result 1 "service 'pi' publishes '127.0.0.1:8082->8080/tcp' instead of exactly '$PI_MAPPING'"
}

@test "a removed privacyIDEA publish is refused" {
  mutate_compose "    ports:\n      - '127.0.0.1:8080:8080'\n" ""
  expect_result 1 "service 'pi' publishes 'nothing' instead of exactly '$PI_MAPPING'"
}

@test "a proxy port outside its client-facing pair is refused" {
  mutate_compose "      - '443:8443'\n" "      - '8443:8443'\n"
  expect_result 1 "service 'caddy' publishes '0.0.0.0:80->8080/tcp,0.0.0.0:8443->8443/tcp' instead of exactly host 80->8080 and 443->8443"
}

@test "a proxy that publishes no host port is refused" {
  mutate_compose "    ports:\n      - '80:8080'\n      - '443:8443'\n" ""
  expect_result 1 "service 'caddy' publishes 'nothing' instead of exactly host 80->8080 and 443->8443"
}

@test "a removed tls profile is refused" {
  mutate_compose '    profiles: ["tls"]\n' ""
  expect_result 1 "service 'caddy' is rendered without the tls profile; the proxy must stay profile-gated"
}

@test "a renamed tls profile is refused" {
  mutate_compose '    profiles: ["tls"]\n' '    profiles: ["tlsx"]\n'
  expect_result 1 "expected service 'caddy' is not rendered with the tls profile enabled"
}

@test "an absent caddy.env reference is refused" {
  mutate_compose "    env_file:\n      - path: ./caddy.env\n        required: false\n" ""
  expect_result 1 "does not declare one optional env_file item for caddy.env"
}

@test "a mandatory caddy.env reference is refused" {
  mutate_compose "        required: false\n" "        required: true\n"
  expect_result 1 "does not declare one optional env_file item for caddy.env"
}

@test "a mandatory caddy.env beside a second optional file is refused" {
  mutate_compose "    env_file:\n      - path: ./caddy.env\n        required: false\n" \
    "    env_file:\n      - path: ./caddy.env\n        required: true\n      - path: ./extra.env\n        required: false\n"
  expect_result 1 "does not declare one optional env_file item for caddy.env"
}

@test "the inline env_file form is accepted" {
  mutate_compose "    env_file:\n      - path: ./caddy.env\n        required: false\n" \
    "    env_file: [{path: ./caddy.env, required: false}]\n"
  expect_result 0 ""
}

@test "the multiline flow env_file form is accepted" {
  mutate_compose "    env_file:\n      - path: ./caddy.env\n        required: false\n" \
    "    env_file: [\n      {path: ./caddy.env, required: false}\n    ]\n"
  expect_result 0 ""
}

@test "an unused extension does not satisfy the env_file rule" {
  python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = "    env_file:\n      - path: ./caddy.env\n        required: false\n"
assert needle in text
text = text.replace(needle, "    env_file:\n      - path: ./caddy.env\n        required: true\n", 1)
text += "\nx-defaults:\n  caddy:\n    env_file:\n      - path: ./caddy.env\n        required: false\n"
path.write_text(text)
PY
  expect_result 1 "does not declare one optional env_file item for caddy.env"
}

@test "an unused extension does not satisfy the digest pin" {
  python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = "    image: caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0\n"
assert needle in text
text = text.replace(needle, "    image: caddy:2.11.9-alpine\n", 1)
text += "\nx-images:\n  image: caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0\n"
path.write_text(text)
PY
  expect_result 1 "does not pin its image by digest (@sha256:)"
}

@test "a profile-gated privacyIDEA service is refused" {
  mutate_compose "  pi:\n" "  pi:\n    profiles: [\"tls\"]\n"
  expect_result 1 "no privacyIDEA service ('pi' or 'privacyidea') is rendered"
}

@test "a proxy with a second profile is refused" {
  mutate_compose '    profiles: ["tls"]\n' '    profiles: ["tls", "extra"]\n'
  expect_result 1 "service 'caddy' is not gated by exactly the tls profile"
}

@test "an unpinned proxy image is refused" {
  mutate_compose "    image: caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0\n" \
    "    image: caddy:2.11.9-alpine\n"
  expect_result 1 "service 'caddy' does not pin its image by digest (@sha256:)"
}

@test "guard refuses an absent site name" {
  run_guard CADDY_MODE=internal
  assert_failure 1
  assert_output --partial "refused: CADDY_HOST: is empty"
}

@test "guard refuses a multiline site name" {
  run_guard CADDY_MODE=internal "CADDY_HOST=$(printf 'pi.example.com\nmk9q')"
  assert_failure 1
  assert_output --partial "contains a byte outside"
  refute_output --partial "mk9q"
}

@test "guard refuses a site name with a port" {
  run_guard CADDY_MODE=internal CADDY_HOST='pi.example.com:443'
  assert_failure 1
  assert_output --partial "contains a byte outside"
  refute_output --partial "pi.example.com:443"
}

@test "guard refuses a 240-character site name" {
  local h240
  h240="$(printf 'a%.0s' $(seq 62)).$(printf 'b%.0s' $(seq 62)).$(printf 'c%.0s' $(seq 62)).$(printf 'd%.0s' $(seq 51))"
  run_guard CADDY_MODE=internal "CADDY_HOST=$h240"
  assert_failure 1
  assert_output --partial "is longer than 239 characters"
}

@test "guard accepts a 239-character site name" {
  local h239
  h239="$(printf 'a%.0s' $(seq 62)).$(printf 'b%.0s' $(seq 62)).$(printf 'c%.0s' $(seq 62)).$(printf 'd%.0s' $(seq 50))"
  run_guard CADDY_MODE=internal "CADDY_HOST=$h239"
  assert_success
  assert_output --partial "stub-caddy-ran"
}

@test "guard unsets the address in internal mode" {
  run_guard CADDY_MODE=internal CADDY_HOST=pi.example.com CADDY_EMAIL='not-an-address{{' \
    STUB_ENV_FILE="$work_dir/stub-env"
  assert_success
  assert_output --partial "stub-caddy-ran"
}

@test "the internal-mode guard leaves the unused address out of the child environment" {
  run_guard CADDY_MODE=internal CADDY_HOST=pi.example.com CADDY_EMAIL='not-an-address{{' \
    STUB_ENV_FILE="$work_dir/stub-env"
  assert_success
  run grep -q '^CADDY_EMAIL=' "$work_dir/stub-env"
  assert_failure
}

@test "the suite never stages into a caller-supplied git repository" {
  caller="$work_dir/caller"
  mkdir -p "$caller"
  env "${git_clear[@]}" git -C "$caller" init -q
  printf 'sentinel\n' > "$caller/sentinel.txt"
  printf 'tracked\n' > "$caller/tracked.txt"
  env "${git_clear[@]}" git -C "$caller" add tracked.txt
  local before_index before_status
  before_index="$(env "${git_clear[@]}" git -C "$caller" ls-files -s)"
  before_status="$(env "${git_clear[@]}" git -C "$caller" status --porcelain)"

  run env GIT_DIR="$caller/.git" GIT_WORK_TREE="$caller" bash -c '
    set -uo pipefail
    source "$1"
    root="$2"
    result=0
    check_inventory "$root" || result=1
    check_render "$root" docker-compose.yml "*" || result=1
    check_render "$root" example/docker-compose-posgresql.yml "*" || result=1
    check_render "$root" docker-compose.yml "" || result=1
    check_render "$root" docker-compose.yml tls || result=1
    exit "$result"
  ' _ "$HELPER" "$scratch"
  assert_success

  local after_index after_status
  after_index="$(env "${git_clear[@]}" git -C "$caller" ls-files -s)"
  after_status="$(env "${git_clear[@]}" git -C "$caller" status --porcelain)"
  assert_equal "$after_index" "$before_index"
  assert_equal "$after_status" "$before_status"
}

@test "an older Compose is refused before rendering" {
  mkdir -p "$work_dir/vbin"
  printf '#!/bin/sh\necho 2.23.0\n' > "$work_dir/vbin/docker"
  chmod 755 "$work_dir/vbin/docker"
  fake_compose() {
    PATH="$work_dir/vbin:$PATH" require_compose
  }
  run fake_compose
  assert_failure 1
  assert_output --partial "older than the required 2.24"
}

@test "an unavailable Compose is reported, not guessed" {
  mkdir -p "$work_dir/vbin"
  printf '#!/bin/sh\necho "compose query unavailable" >&2\nexit 1\n' > "$work_dir/vbin/docker"
  chmod 755 "$work_dir/vbin/docker"
  fake_compose() {
    PATH="$work_dir/vbin:$PATH" require_compose
  }
  run fake_compose
  assert_failure 1
  assert_output --partial "docker compose is not available"
}

@test "exact image durations pass" {
  write_image_shim
  make_inspect 30000000000 "$work_dir/exact.json"
  run env "${git_clear[@]}" PATH="$work_dir/bin:$PATH" FAKE_INSPECT="$work_dir/exact.json" \
    bash -c 'source "$1"; check_health "$2" docker-compose.yml fake:exact' _ "$HELPER" "$scratch"
  assert_success
  assert_output --partial "HEALTHCHECK metadata matches"
}

@test "a fractional image interval is refused" {
  write_image_shim
  make_inspect 30500000000 "$work_dir/fractional.json"
  run env "${git_clear[@]}" PATH="$work_dir/bin:$PATH" FAKE_INSPECT="$work_dir/fractional.json" \
    bash -c 'source "$1"; check_health "$2" docker-compose.yml fake:fractional' _ "$HELPER" "$scratch"
  assert_failure 1
  assert_output --partial "HEALTHCHECK metadata does not match"
}
