#!/usr/bin/env bats
#
# Render-only compose hardening suite, migrated from
# tests/test-compose-hardening.sh (task 4.1). The baseline scenarios map the
# success sites and the diagnostic scenarios cover the refusal branches
# without an image, build or secret.

load "${BATS_TEST_DIRNAME}/../helpers/load.bash"

ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
HELPER="$ROOT/tests/helpers/compose.bash"
BASELINE="$BATS_FILE_TMPDIR/baseline.out"

setup_file() {
  require_tool bash
  require_tool git
  require_tool jq
  require_tool python3
  require_compose

  local status=0
  ( cd "$ROOT" && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE \
      -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES \
      -u GIT_COMMON_DIR -u GIT_NAMESPACE \
      bash -c '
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
      ' _ "$HELPER" "$ROOT" ) >"$BASELINE" 2>&1 || status=$?
  printf '%s\n' "$status" >"$BATS_FILE_TMPDIR/baseline.status"
}

assert_baseline_line() {
  run grep -Fq -- "[PASS] $1" "$BASELINE"
  assert_success
}

init_scratch() {
  scratch="$BATS_TEST_TMPDIR/repo"
  work_dir="$BATS_TEST_TMPDIR/work"
  mkdir -p "$scratch/example" "$work_dir"
  cp "$ROOT/docker-compose.yml" "$scratch/docker-compose.yml"
  cp "$ROOT/example/docker-compose-posgresql.yml" "$scratch/example/docker-compose-posgresql.yml"
  git_clear=(-u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE
    -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES
    -u GIT_COMMON_DIR -u GIT_NAMESPACE)
  env "${git_clear[@]}" git -C "$scratch" init -q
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

expect_refusal() {
  local diagnostic="$1"
  shift
  run_bundle "$@"
  assert_failure 1
  assert_output --partial "$diagnostic"
}

@test "baseline render-only checks pass every assertion" {
  read -r status < "$BATS_FILE_TMPDIR/baseline.status"
  assert_equal "$status" 0
  run grep -c '^\[PASS\]' "$BASELINE"
  assert_output "84"
  run grep -F '[FAIL]' "$BASELINE"
  assert_failure
}

@test "operator files render with the real Compose renderer" {
  assert_baseline_line "render: docker-compose.yml (profile '*'): rendered JSON"
  assert_baseline_line "render: example/docker-compose-posgresql.yml (profile '*'): rendered JSON"
  assert_baseline_line "render: docker-compose.yml (profile ''): rendered JSON"
  assert_baseline_line "render: docker-compose.yml (profile 'tls'): rendered JSON"
}

@test "inventory lists tracked compose files" {
  assert_baseline_line "inventory: tracked compose files listed"
}

@test "inventory tracks the root operator compose file" {
  assert_baseline_line "inventory: required operator file 'docker-compose.yml' is tracked"
}

@test "inventory tracks the example operator compose file" {
  assert_baseline_line "inventory: required operator file 'example/docker-compose-posgresql.yml' is tracked"
}

@test "every expected service is present in the rendered files" {
  assert_baseline_line "docker-compose.yml: expected service 'pi' is present"
  assert_baseline_line "docker-compose.yml: expected service 'wp' is present"
  assert_baseline_line "example/docker-compose-posgresql.yml: expected service 'privacyidea' is present"
  assert_baseline_line "example/docker-compose-posgresql.yml: expected service 'postgresql' is present"
}

@test "every rendered service declares no-new-privileges" {
  assert_baseline_line "docker-compose.yml: service 'pi' declares security_opt 'no-new-privileges:true'"
  assert_baseline_line "docker-compose.yml: service 'wp' declares security_opt 'no-new-privileges:true'"
}

@test "no rendered service sets privileged true" {
  assert_baseline_line "docker-compose.yml: service 'pi' does not set privileged: true"
  assert_baseline_line "docker-compose.yml: service 'pi-db' does not set privileged: true"
}

@test "no rendered service declares a capability addition" {
  assert_baseline_line "docker-compose.yml: service 'pi' declares no capability addition"
  assert_baseline_line "example/docker-compose-posgresql.yml: service 'privacyidea' declares no capability addition"
}

@test "named exception services keep image defaults or drop ALL" {
  assert_baseline_line "docker-compose.yml: exception service 'pi-db' keeps image defaults or drops ALL"
  assert_baseline_line "docker-compose.yml: exception service 'wp' keeps image defaults or drops ALL"
}

@test "every other rendered service drops every capability" {
  assert_baseline_line "docker-compose.yml: service 'pi' drops every capability"
  assert_baseline_line "example/docker-compose-posgresql.yml: service 'privacyidea' drops every capability"
}

@test "every rendered service uses json-file logging" {
  assert_baseline_line "docker-compose.yml: service 'pi' uses json-file logging"
  assert_baseline_line "docker-compose.yml: service 'wp-db' uses json-file logging"
}

@test "every rendered service bounds logs at max-size 10m" {
  assert_baseline_line "docker-compose.yml: service 'pi' bounds logs at max-size 10m"
  assert_baseline_line "example/docker-compose-posgresql.yml: service 'postgresql' bounds logs at max-size 10m"
}

@test "every rendered service bounds logs at max-file 5" {
  assert_baseline_line "docker-compose.yml: service 'pi' bounds logs at max-file 5"
  assert_baseline_line "example/docker-compose-posgresql.yml: service 'privacyidea' bounds logs at max-file 5"
}

@test "privacyIDEA services declare an enabled shared readiness probe" {
  assert_baseline_line "docker-compose.yml: service 'pi' declares an enabled shared readiness probe"
  assert_baseline_line "example/docker-compose-posgresql.yml: service 'privacyidea' declares an enabled shared readiness probe"
}

@test "privacyIDEA services use the probe timings 30s/5s/3/30s" {
  assert_baseline_line "docker-compose.yml: service 'pi' uses probe timings 30s/5s/3/30s"
  assert_baseline_line "example/docker-compose-posgresql.yml: service 'privacyidea' uses probe timings 30s/5s/3/30s"
}

@test "privacyIDEA services publish exactly the loopback mapping" {
  assert_baseline_line "docker-compose.yml: service 'pi' publishes exactly '127.0.0.1:8080->8080/tcp'"
  assert_baseline_line "example/docker-compose-posgresql.yml: service 'privacyidea' publishes exactly '127.0.0.1:8080->8080/tcp'"
}

@test "the tls profile publishes exactly the caddy client pair" {
  assert_baseline_line "docker-compose.yml: service 'caddy' publishes exactly host 80->8080 and 443->8443"
}

@test "the default render omits the profile-gated proxy" {
  assert_baseline_line "docker-compose.yml: service 'caddy' is omitted without the tls profile"
}

@test "the default render publishes no TLS host port" {
  assert_baseline_line "docker-compose.yml: render without a profile publishes no TLS host port"
}

@test "caddy declares one optional caddy.env env_file item" {
  assert_baseline_line "docker-compose.yml: service 'caddy' declares one optional env_file item for caddy.env"
}

@test "caddy pins its image by digest" {
  assert_baseline_line "docker-compose.yml: service 'caddy' pins its image by digest"
}

@test "caddy is gated by exactly the tls profile" {
  assert_baseline_line "docker-compose.yml: service 'caddy' is gated by exactly the tls profile"
}

@test "render output that is not JSON is refused" {
  init_scratch
  mkdir -p "$work_dir/bin"
  real_docker="$(command -v docker)"
  cat > "$work_dir/bin/docker" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  if [ "\$arg" = "config" ]; then
    printf 'not-json\\n'
    exit 0
  fi
done
exec "$real_docker" "\$@"
EOF
  chmod 755 "$work_dir/bin/docker"
  expect_refusal "rendering did not produce JSON" PATH="$work_dir/bin:$PATH"
}

@test "inventory refuses when git ls-files fails" {
  init_scratch
  rm -rf "$scratch/.git"
  expect_refusal "inventory: git ls-files failed; cannot list the tracked compose files"
}

@test "inventory refuses a missing root operator compose file" {
  init_scratch
  env "${git_clear[@]}" git -C "$scratch" rm -qf docker-compose.yml
  expect_refusal "inventory: required operator file 'docker-compose.yml' is not tracked"
}

@test "inventory refuses a missing example operator compose file" {
  init_scratch
  env "${git_clear[@]}" git -C "$scratch" rm -qf example/docker-compose-posgresql.yml
  expect_refusal "inventory: required operator file 'example/docker-compose-posgresql.yml' is not tracked"
}

@test "an exception service capability drop other than ALL is refused" {
  init_scratch
  mutate_file docker-compose.yml "  pi-db:\n    image: mariadb:10.11\n" \
    "  pi-db:\n    image: mariadb:10.11\n    cap_drop:\n      - \"NET_ADMIN\"\n"
  expect_refusal "exception service 'pi-db' declares a capability drop other than ALL"
}

@test "a non-json-file logging driver is refused" {
  init_scratch
  mutate_file docker-compose.yml "      driver: json-file\n" "      driver: journald\n"
  expect_refusal "service 'pi-db' does not use the json-file logging driver"
}

@test "a changed logging max-size is refused" {
  init_scratch
  mutate_file docker-compose.yml '        max-size: "10m"\n' '        max-size: "20m"\n'
  expect_refusal "service 'pi-db' does not bound its logs at max-size 10m"
}

@test "a default render that publishes a TLS host port is refused" {
  init_scratch
  mutate_file docker-compose.yml "      - '127.0.0.1:8080:8080'\n" \
    "      - '127.0.0.1:8080:8080'\n      - '127.0.0.1:80:80'\n"
  expect_refusal "render without a profile publishes TLS host port(s) 80"
}

@test "a missing caddy service in the compose source is refused" {
  init_scratch
  python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
start = text.index("  caddy:\n")
end = text.index("\nsecrets:\n", start)
path.write_text(text[:start] + text[end + 1:])
PY
  env "${git_clear[@]}" git -C "$scratch" add -A
  expect_refusal "expected service 'caddy' is missing from the compose source"
}

@test "a missing local image is refused naming the build command" {
  init_scratch
  run env "${git_clear[@]}" bash -c '
    source "$1"
    check_health "$2" docker-compose.yml privacyidea-missing-xyz:test
  ' _ "$HELPER" "$scratch"
  assert_failure 1
  assert_output --partial "image 'privacyidea-missing-xyz:test' is not available; run: make build IMAGE=privacyidea IMAGE_TAG=test"
}

@test "a fractional image health interval is refused" {
  init_scratch
  mkdir -p "$work_dir/bin"
  real_docker="$(command -v docker)"
  cat > "$work_dir/bin/docker" <<EOF
#!/usr/bin/env bash
if [ "\$1" = "image" ] && [ "\$2" = "inspect" ]; then
  cat "\$FAKE_INSPECT"
  exit 0
fi
exec "$real_docker" "\$@"
EOF
  chmod 755 "$work_dir/bin/docker"
  python3 - "$work_dir/fractional.json" <<'PY'
import json
import sys

with open(sys.argv[1], "w") as handle:
    json.dump([{"Config": {"Healthcheck": {
        "Test": ["CMD", "/usr/local/bin/privacyidea_healthcheck.sh"],
        "Interval": 30500000000,
        "Timeout": 5000000000,
        "StartPeriod": 30000000000,
        "Retries": 3,
    }}}], handle)
PY
  run env "${git_clear[@]}" PATH="$work_dir/bin:$PATH" FAKE_INSPECT="$work_dir/fractional.json" \
    bash -c 'source "$1"; check_health "$2" docker-compose.yml fake:fractional' _ "$HELPER" "$scratch"
  assert_failure 1
  assert_output --partial "HEALTHCHECK metadata does not match the rendered compose probe"
}
