#!/usr/bin/env bash
#
# Regression check for the compose hardening contract, declared in
# openspec/config.yaml as `checks: compose-hardening` and run by pull-request CI.
#
# It inventories every tracked YAML file whose basename contains `compose`, and
# requires the two operator-facing stacks. Each is rendered with a scrubbed
# environment and must give every service the escalation refusal and the bounded
# json-file log rotation, every service outside the named measured exceptions the
# capability drop with no capability addition, and the privacyIDEA service the
# same readiness probe as the image. The image's HEALTHCHECK metadata is then
# compared with the rendered compose probe after normalising inspect durations.
#
# A candidate it cannot classify, an inventory error, a render error, a missing
# expected service and every policy violation exit non-zero. Output names the
# path, the service where applicable and the failed rule, never a rendered value
# or raw renderer output.
#
# --no-image runs the render-only half, which is what the image-free CI job and
# a checkout without a built image use. Rendering needs Docker Compose 2.19 or
# newer: `config --format json` and the `--profile '*'` wildcard both work on the
# v2.19.0 release (verified 2026-12-14, and on v5.6.0).
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if ! work_dir="$(mktemp -d)"; then
  printf '[FATAL] cannot create a work directory under TMPDIR; refusing to write any fixture\n' >&2
  exit 1
fi
trap 'rm -rf "$work_dir"' EXIT

# A caller may export Git's repository-locating variables; the inventory must
# always describe this checkout, never the caller's repository.
git_env=(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE
  -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES
  -u GIT_COMMON_DIR -u GIT_NAMESPACE)

required_files="docker-compose.yml example/docker-compose-posgresql.yml"
# Classified CI fixtures: the integration stack and the backup/restore
# round-trip stack. Every other compose-named file must be an operator file.
fixture_files="docker-compose-test.yml docker-compose-backup-test.yml"
expected_services="docker-compose.yml:pi,pi-cron,pi-db,wp,wp-db example/docker-compose-posgresql.yml:privacyidea,postgresql"
probe_command="CMD /usr/local/bin/privacyidea_healthcheck.sh"
probe_command_array='["CMD","/usr/local/bin/privacyidea_healthcheck.sh"]'
probe_services="docker-compose.yml:pi example/docker-compose-posgresql.yml:privacyidea"

image="${IMAGE:-privacyidea:test}"
check_image_half=1

while [ "$#" -gt 0 ]; do
  case "$1" in
    --no-image)
      check_image_half=0
      ;;
    *)
      printf '[FAIL] usage: %s [--no-image]\n' "${BASH_SOURCE[0]}" >&2
      exit 1
      ;;
  esac
  shift
done

passed=0
failed=0

fail() {
  printf '[FAIL] %s\n' "$*" >&2
  failed=$((failed + 1))
}

pass() {
  passed=$((passed + 1))
}

# The measured exception table: only these file, service and image combinations
# may keep their image's capability defaults, and only because their entrypoint
# was observed to fail with every capability dropped.
exception_image() {
  case "$1 $2" in
    "docker-compose.yml pi-db" | "docker-compose.yml wp-db") printf '%s' "mariadb:10.11" ;;
    "docker-compose.yml wp") printf '%s' "wordpress:6" ;;
    "example/docker-compose-posgresql.yml postgresql") printf '%s' "postgres:14" ;;
    *) return 1 ;;
  esac
}

expected_services_of() {
  local file="$1"
  local entry

  for entry in $expected_services; do
    if [ "${entry%%:*}" = "$file" ]; then
      printf '%s' "${entry#*:}"
      return 0
    fi
  done
  return 1
}

is_probe_service() {
  local entry

  for entry in $probe_services; do
    if [ "${entry%%:*}" = "$1" ] && [ "${entry#*:}" = "$2" ]; then
      return 0
    fi
  done
  return 1
}

render() {
  local file="$1"
  local output="$2"
  local status=0

  # Render with every profile enabled: a profile-gated service is still an
  # operator-facing service and must satisfy the policy, but `config` omits
  # inactive profiles by default.
  ( cd "$repo_root" && env -i PATH="$PATH" docker compose --profile '*' --env-file /dev/null -f "$file" config --format json ) >"$output" 2>"$output.stderr" || status=$?
  if [ "$status" -ne 0 ]; then
    fail "$file: rendering failed with status $status"
    return 1
  fi
  if ! jq -e . "$output" >/dev/null 2>&1; then
    fail "$file: rendering did not produce JSON"
    return 1
  fi
  pass
  return 0
}

# Inventory tracked compose-named YAML by basename only. A candidate that is
# neither a required operator file nor a classified fixture fails closed, so a
# new stack cannot be added without being classified.
inventory() {
  local tracked="$work_dir/tracked-files" path base lower seen_operator=0 seen_example=0

  # NUL-delimited: `git ls-files` quotes a non-ASCII path in its display form,
  # and reading that quoting literally would skip the candidate. The redirect
  # preserves the command's exit status for the failure test.
  if ! ( cd "$repo_root" && "${git_env[@]}" git ls-files -z ) >"$tracked"; then
    fail "inventory: git ls-files failed; cannot list the tracked compose files"
    return 1
  fi
  pass

  while IFS= read -r -d '' path; do
    [ -n "$path" ] || continue
    base="${path##*/}"
    # Candidate detection is case-insensitive (`compose` at any depth, `.yml`
    # or `.yaml`), but classification below compares the approved paths as
    # literal strings (`=` and a fixed-string membership test, never a `case`
    # pattern), so an inherited `nocasematch` cannot promote
    # `Docker-Compose-Test.YML` to a fixture.
    lower="${base,,}"
    if [[ "$lower" != *compose* ]] || { [[ "$lower" != *.yml ]] && [[ "$lower" != *.yaml ]]; }; then
      continue
    fi
    if [ "$path" = "docker-compose.yml" ]; then
      seen_operator=1
    elif [ "$path" = "example/docker-compose-posgresql.yml" ]; then
      seen_example=1
    elif printf '%s\n' $fixture_files | grep -Fxq -- "$path"; then
      :
    else
      fail "inventory: unclassified compose file '$path'; classify it as an operator file or a classified fixture"
    fi
  done <"$tracked"

  if [ "$seen_operator" -ne 1 ]; then
    fail "inventory: required operator file 'docker-compose.yml' is not tracked"
  else
    pass
  fi
  if [ "$seen_example" -ne 1 ]; then
    fail "inventory: required operator file 'example/docker-compose-posgresql.yml' is not tracked"
  else
    pass
  fi
}

check_services_present() {
  local file="$1"
  local rendered="$2"
  local service expected

  expected="$(expected_services_of "$file")"
  for service in $(printf '%s' "$expected" | tr ',' ' '); do
    if ! jq -e --arg svc "$service" '.services[$svc] != null' "$rendered" >/dev/null 2>&1; then
      fail "$file: expected service '$service' is missing from the rendered file"
    else
      pass
    fi
  done
}

check_escalation() {
  local file="$1"
  local rendered="$2"
  local service

  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    if ! jq -e --arg svc "$service" '(.services[$svc].security_opt // []) | index("no-new-privileges:true") != null' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' does not declare security_opt 'no-new-privileges:true'"
    else
      pass
    fi
    if ! jq -e --arg svc "$service" '.services[$svc].privileged != true' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' sets privileged: true"
    else
      pass
    fi
  done
}

check_capabilities() {
  local file="$1"
  local rendered="$2"
  local service service_image has_build expected_image

  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    service_image="$(jq -r --arg svc "$service" '.services[$svc].image // empty' "$rendered")"
    has_build="$(jq -r --arg svc "$service" 'if .services[$svc].build == null then "no" else "yes" end' "$rendered")"
    if ! jq -e --arg svc "$service" '(.services[$svc].cap_add // []) | length == 0' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' declares a capability addition"
    else
      pass
    fi

    # The measured exceptions cover third-party images only. A service that
    # declares a local build runs this repository's Dockerfile, so it must drop
    # every capability whatever tag it is also given.
    if [ "$has_build" = "no" ] && expected_image="$(exception_image "$file" "$service")" && [ "$service_image" = "$expected_image" ]; then
      # A named exception may keep the image defaults or drop ALL itself; it
      # may never add a capability (asserted above).
      if ! jq -e --arg svc "$service" '((.services[$svc].cap_drop // []) | length) == 0 or ((.services[$svc].cap_drop // []) | index("ALL")) != null' "$rendered" >/dev/null 2>&1; then
        fail "$file: exception service '$service' declares a capability drop other than ALL"
      else
        pass
      fi
    else
      if ! jq -e --arg svc "$service" '(.services[$svc].cap_drop // []) | index("ALL") != null' "$rendered" >/dev/null 2>&1; then
        fail "$file: service '$service' does not drop every capability"
      else
        pass
      fi
    fi
  done
}

check_logging() {
  local file="$1"
  local rendered="$2"
  local service

  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    if ! jq -e --arg svc "$service" '.services[$svc].logging.driver == "json-file"' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' does not use the json-file logging driver"
    else
      pass
    fi
    if ! jq -e --arg svc "$service" '((.services[$svc].logging.options // {}) | .["max-size"]) == "10m"' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' does not bound its logs at max-size 10m"
    else
      pass
    fi
    if ! jq -e --arg svc "$service" '((.services[$svc].logging.options // {}) | .["max-file"]) == "5"' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' does not bound its logs at max-file 5"
    else
      pass
    fi
  done
}

check_readiness() {
  local file="$1"
  local rendered="$2"
  local service

  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    is_probe_service "$file" "$service" || continue
    # Compare the exec-form array exactly and require the probe to be enabled:
    # `disable: true` renders beside the command and timings but never runs.
    if ! jq -e --arg svc "$service" --argjson cmd "$probe_command_array" '(.services[$svc].healthcheck.test // null) == $cmd and (.services[$svc].healthcheck.disable // false) != true' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' does not declare an enabled shared readiness probe"
      continue
    fi
    pass
    if ! jq -e --arg svc "$service" '.services[$svc].healthcheck.interval == "30s" and .services[$svc].healthcheck.timeout == "5s" and .services[$svc].healthcheck.retries == 3 and .services[$svc].healthcheck.start_period == "30s"' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' does not use the probe timings 30s/5s/3/30s"
    else
      pass
    fi
  done
}

check_image() {
  local rendered="$1"
  local inspected="$work_dir/image.json"
  local status=0
  local interval timeout start retries

  docker image inspect "$image" >"$inspected" 2>"$inspected.stderr" || status=$?
  if [ "$status" -ne 0 ]; then
    fail "image '$image' is not available; run: make build IMAGE=privacyidea IMAGE_TAG=test"
    return
  fi
  pass

  # `docker inspect` reports these three durations in nanoseconds while the
  # rendered compose file reports "30s"/"5s". Compare exact nanoseconds, not
  # floored seconds: a 30.5 s interval must not pass against 30 s.
  interval="$(jq -r '.services.pi.healthcheck.interval // empty' "$rendered")"
  timeout="$(jq -r '.services.pi.healthcheck.timeout // empty' "$rendered")"
  start="$(jq -r '.services.pi.healthcheck.start_period // empty' "$rendered")"
  retries="$(jq -r '.services.pi.healthcheck.retries // empty' "$rendered")"
  interval="${interval%s}"
  timeout="${timeout%s}"
  start="${start%s}"

  if ! jq -e --argjson cmd "$probe_command_array" --argjson interval "$interval" --argjson timeout "$timeout" --argjson start "$start" --argjson retries "$retries" '
    (.[0].Config.Healthcheck // {}) as $hc
    | (($hc.Test // null) == $cmd)
      and $hc.Interval == ($interval * 1000000000)
      and $hc.Timeout == ($timeout * 1000000000)
      and $hc.StartPeriod == ($start * 1000000000)
      and $hc.Retries == $retries
  ' "$inspected" >/dev/null 2>&1; then
    fail "image '$image': HEALTHCHECK metadata does not match the rendered compose probe ($probe_command, ${interval}s/${timeout}s/${retries}/${start}s)"
  else
    pass
  fi
}

inventory

rendered_files=()
for file in $required_files; do
  rendered="$work_dir/${file##*/}.json"
  if render "$file" "$rendered"; then
    rendered_files+=("$file=$rendered")
  fi
done

for pair in "${rendered_files[@]}"; do
  file="${pair%%=*}"
  rendered="${pair#*=}"
  check_services_present "$file" "$rendered"
  check_escalation "$file" "$rendered"
  check_capabilities "$file" "$rendered"
  check_logging "$file" "$rendered"
  check_readiness "$file" "$rendered"
done

if [ "$check_image_half" -eq 1 ]; then
  for pair in "${rendered_files[@]}"; do
    if [ "${pair%%=*}" = "docker-compose.yml" ]; then
      check_image "${pair#*=}"
    fi
  done
fi

printf '%s assertions passed, %s failed\n' "$passed" "$failed"
if [ "$failed" -ne 0 ]; then
  exit 1
fi
