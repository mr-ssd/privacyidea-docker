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
  local pair label file config_json rendered
  for pair in "root:docker-compose.yml" "example:example/docker-compose-posgresql.yml"; do
    label="${pair%%:*}"
    file="${pair#*:}"
    if ! config_json="$( cd "$ROOT" && env -i PATH="$PATH" docker compose --profile '*' --env-file /dev/null -f "$file" config --format json )"; then
      printf 'docker compose config failed for %s\n' "$file" >&2
      return 1
    fi
    rendered="$BATS_FILE_TMPDIR/${label}-rendered.json"
    printf '%s\n' "$config_json" > "$rendered"
    if ! jq -r '.services | keys[]' "$rendered" > "$BATS_FILE_TMPDIR/${label}-services.txt"; then
      printf 'could not read services from rendered %s\n' "$file" >&2
      return 1
    fi
    if [[ ! -s "$BATS_FILE_TMPDIR/${label}-services.txt" ]]; then
      printf 'no services rendered for %s\n' "$file" >&2
      return 1
    fi
  done
}

assert_rule_line() {
  local rule="$1" file="$2" service="$3" line="$4"
  if ! grep -Fqx -- "[PASS] $line" "$BASELINE"; then
    fail "compose-rule rule=$rule file=$file service=$service"
  fi
}

assert_file_rule_line() {
  local rule="$1" file="$2" line="$3"
  assert_rule_line "$rule" "$file" "-" "$line"
}

assert_rule_for_file() {
  local file="$1" label="$2" rulespec="$3"
  local service
  if [[ ! -s "$BATS_FILE_TMPDIR/${label}-services.txt" ]]; then
    fail "compose-rule rule=services-present file=$file service=-"
  fi
  while IFS= read -r service; do
    [[ -n "$service" ]] || continue
    case "$rulespec" in
      security_opt) assert_rule_line "no-new-privileges" "$file" "$service" "$file: service '$service' declares security_opt 'no-new-privileges:true'" ;;
      privileged) assert_rule_line "not-privileged" "$file" "$service" "$file: service '$service' does not set privileged: true" ;;
      cap-add) assert_rule_line "no-cap-add" "$file" "$service" "$file: service '$service' declares no capability addition" ;;
      logging-driver) assert_rule_line "json-file-logging" "$file" "$service" "$file: service '$service' uses json-file logging" ;;
      max-size) assert_rule_line "max-size-10m" "$file" "$service" "$file: service '$service' bounds logs at max-size 10m" ;;
      max-file) assert_rule_line "max-file-5" "$file" "$service" "$file: service '$service' bounds logs at max-file 5" ;;
    esac
  done < "$BATS_FILE_TMPDIR/${label}-services.txt"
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
  if [[ "$status" -ne 0 ]]; then
    grep -F '[FAIL]' "$BASELINE" >&2 || true
    fail "compose-baseline status=$status"
  fi
  run grep -c '^\[PASS\]' "$BASELINE"
  assert_output "92"
  run grep -F '[FAIL]' "$BASELINE"
  assert_failure
}

@test "removing no-new-privileges from wp-db names file service and rule" {
  init_scratch
  python3 - "$scratch/docker-compose.yml" <<'PYTEST'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
start = text.index("  wp-db:\n")
end = text.index("\n  wp:\n", start)
block = text[start:end]
needle = '    security_opt:\n      - "no-new-privileges:true"\n'
assert needle in block
path.write_text(text[:start] + block.replace(needle, "", 1) + text[end:])
PYTEST
  expect_refusal "docker-compose.yml: service 'wp-db' does not declare security_opt 'no-new-privileges:true'"
}

@test "operator files render with the real Compose renderer" {
  assert_rule_line "render" "docker-compose.yml" "-" "render: docker-compose.yml (profile '*'): rendered JSON"
  assert_rule_line "render" "example/docker-compose-posgresql.yml" "-" "render: example/docker-compose-posgresql.yml (profile '*'): rendered JSON"
  assert_rule_line "render" "docker-compose.yml" "-" "render: docker-compose.yml (profile ''): rendered JSON"
  assert_rule_line "render" "docker-compose.yml" "-" "render: docker-compose.yml (profile 'tls'): rendered JSON"
}

@test "inventory lists tracked compose files" {
  assert_file_rule_line "inventory-list" "-" "inventory: tracked compose files listed"
}

@test "inventory tracks the root operator compose file" {
  assert_file_rule_line "inventory-root" "docker-compose.yml" "inventory: required operator file 'docker-compose.yml' is tracked"
}

@test "inventory tracks the example operator compose file" {
  assert_file_rule_line "inventory-example" "example/docker-compose-posgresql.yml" "inventory: required operator file 'example/docker-compose-posgresql.yml' is tracked"
}

@test "every expected service is present in the rendered files" {
  local service
  for service in pi pi-cron pi-db pi-init wp wp-db; do
    assert_rule_line "service-present" "docker-compose.yml" "$service" "docker-compose.yml: expected service '$service' is present"
  done
  for service in privacyidea postgresql; do
    assert_rule_line "service-present" "example/docker-compose-posgresql.yml" "$service" "example/docker-compose-posgresql.yml: expected service '$service' is present"
  done
}

@test "every rendered service declares no-new-privileges" {
  assert_rule_for_file docker-compose.yml root security_opt
  assert_rule_for_file example/docker-compose-posgresql.yml example security_opt
}

@test "no rendered service sets privileged true" {
  assert_rule_for_file docker-compose.yml root privileged
  assert_rule_for_file example/docker-compose-posgresql.yml example privileged
}

@test "no rendered service declares a capability addition" {
  assert_rule_for_file docker-compose.yml root cap-add
  assert_rule_for_file example/docker-compose-posgresql.yml example cap-add
}

@test "named exception services keep image defaults or drop ALL" {
  local service
  for service in pi-db wp wp-db; do
    assert_rule_line "exception-capability" "docker-compose.yml" "$service" "docker-compose.yml: exception service '$service' keeps image defaults or drops ALL"
  done
  assert_rule_line "exception-capability" "example/docker-compose-posgresql.yml" "postgresql" "example/docker-compose-posgresql.yml: exception service 'postgresql' keeps image defaults or drops ALL"
}

@test "every other rendered service drops every capability" {
  local file label service pair
  for pair in "root:docker-compose.yml" "example:example/docker-compose-posgresql.yml"; do
    label="${pair%%:*}"
    file="${pair#*:}"
    while IFS= read -r service; do
      [[ -n "$service" ]] || continue
      case "$file $service" in
        "docker-compose.yml pi-db"|"docker-compose.yml wp-db"|"docker-compose.yml wp"|"example/docker-compose-posgresql.yml postgresql") continue ;;
      esac
      assert_rule_line "cap-drop-all" "$file" "$service" "$file: service '$service' drops every capability"
    done < "$BATS_FILE_TMPDIR/${label}-services.txt"
  done
}

@test "every rendered service uses json-file logging" {
  assert_rule_for_file docker-compose.yml root logging-driver
  assert_rule_for_file example/docker-compose-posgresql.yml example logging-driver
}

@test "every rendered service bounds logs at max-size 10m" {
  assert_rule_for_file docker-compose.yml root max-size
  assert_rule_for_file example/docker-compose-posgresql.yml example max-size
}

@test "every rendered service bounds logs at max-file 5" {
  assert_rule_for_file docker-compose.yml root max-file
  assert_rule_for_file example/docker-compose-posgresql.yml example max-file
}

@test "privacyIDEA services declare an enabled shared readiness probe" {
  assert_rule_line "readiness-probe" "docker-compose.yml" "pi" "docker-compose.yml: service 'pi' declares an enabled shared readiness probe"
  assert_rule_line "readiness-probe" "example/docker-compose-posgresql.yml" "privacyidea" "example/docker-compose-posgresql.yml: service 'privacyidea' declares an enabled shared readiness probe"
}

@test "privacyIDEA services use the probe timings 30s/5s/3/30s" {
  assert_rule_line "probe-timings" "docker-compose.yml" "pi" "docker-compose.yml: service 'pi' uses probe timings 30s/5s/3/30s"
  assert_rule_line "probe-timings" "example/docker-compose-posgresql.yml" "privacyidea" "example/docker-compose-posgresql.yml: service 'privacyidea' uses probe timings 30s/5s/3/30s"
}

@test "privacyIDEA services publish exactly the loopback mapping" {
  assert_rule_line "loopback-exposure" "docker-compose.yml" "pi" "docker-compose.yml: service 'pi' publishes exactly '127.0.0.1:8080->8080/tcp'"
  assert_rule_line "loopback-exposure" "example/docker-compose-posgresql.yml" "privacyidea" "example/docker-compose-posgresql.yml: service 'privacyidea' publishes exactly '127.0.0.1:8080->8080/tcp'"
}

@test "caddy waits for healthy web before starting" {
  local config="$BATS_FILE_TMPDIR/root-rendered.json"
  if ! jq -e '.services.caddy.depends_on.pi.condition == "service_healthy"' "$config" >/dev/null; then
    fail "docker-compose.yml: caddy does not depend on healthy web"
  fi
}

@test "the tls profile publishes exactly the caddy client pair" {
  assert_rule_line "proxy-pair" "docker-compose.yml" "caddy" "docker-compose.yml: service 'caddy' publishes exactly host 80->8080 and 443->8443"
}

@test "the default render omits the profile-gated proxy" {
  assert_file_rule_line "proxy-profile-gated" "docker-compose.yml" "docker-compose.yml: service 'caddy' is omitted without the tls profile"
}

@test "the default render publishes no TLS host port" {
  assert_file_rule_line "default-no-tls-port" "docker-compose.yml" "docker-compose.yml: render without a profile publishes no TLS host port"
}

@test "caddy declares one optional caddy.env env_file item" {
  assert_file_rule_line "caddy-env-file" "docker-compose.yml" "docker-compose.yml: service 'caddy' declares one optional env_file item for caddy.env"
}

@test "caddy pins its image by digest" {
  assert_file_rule_line "caddy-image-digest" "docker-compose.yml" "docker-compose.yml: service 'caddy' pins its image by digest"
}

@test "caddy is gated by exactly the tls profile" {
  assert_file_rule_line "caddy-profile" "docker-compose.yml" "docker-compose.yml: service 'caddy' is gated by exactly the tls profile"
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
