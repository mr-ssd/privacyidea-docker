#!/usr/bin/env bats
#
# Runtime evidence for the PI_AUTO_UPDATE schema upgrade contract.
#
# The upgrade must resolve the migration directory from the installed
# privacyidea package and run it on a fresh bootstrap, on a restart with the
# bootstrap marker present, and with PI_SKIP_BOOTSTRAP=true over an initialized
# database. Each case must reach gunicorn through readiness, and the schema
# upgrade must run before the encryption-key canary and gunicorn.

load "${BATS_TEST_DIRNAME}/../helpers/load.bash"

IMAGE_REF="${IMAGE:-privacyidea:test}"
DK_TIMEOUT=60
WAIT_LIMIT=90
SECRET_KEY_VALUE="auto-update-test-secret"
PEPPER_VALUE="auto-update-test-pepper"
AUTO_UPDATE_LINE="Auto updating privacyIDEA..."
AUTO_UPDATE_DONE_LINE="privacyIDEA successfully updated."
CANARY_INSTALLED_LINE="[enckey-canary] Installed __enckey_canary_v1."
CANARY_VERIFIED_LINE="[enckey-canary] __enckey_canary_v1 verified. The encryption key matches the database."
STARTING_LINE="[PrivacyIDEA] Starting privacyIDEA."

setup() {
  require_tool docker
  require_image "$IMAGE_REF"
  PREFIX="auto-update-$$-${BATS_TEST_NUMBER}"
  WORKDIR="$BATS_TEST_TMPDIR"
}

cleanup_containers() {
  local ids
  if ids=$(timeout 30 docker ps -aq --filter "name=^${PREFIX}" 2>/dev/null); then
    if [ -n "$ids" ]; then
      # shellcheck disable=SC2086 # one id per word, on purpose
      timeout 30 docker rm -f $ids >/dev/null 2>&1 || true
    fi
  fi
}

cleanup_volumes() {
  local ids
  if ids=$(timeout 30 docker volume ls -q --filter "name=^${PREFIX}" 2>/dev/null); then
    if [ -n "$ids" ]; then
      # shellcheck disable=SC2086 # one id per word, on purpose
      timeout 30 docker volume rm -f $ids >/dev/null 2>&1 || true
    fi
  fi
}

teardown() {
  cleanup_containers
  cleanup_volumes
}

start_container() {
  # start_container <name> <volume> [docker run args...]
  local name="$1" volume="$2"
  shift 2
  timeout "$DK_TIMEOUT" docker run -d --name "${PREFIX}-${name}" \
    -v "${volume}:/data/privacyidea" \
    -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
    -e PI_PEPPER="$PEPPER_VALUE" \
    -p 127.0.0.1::8080 "$@" "$IMAGE_REF" >/dev/null \
    || fail "starting container ${name} failed"
}

stop_container() {
  timeout 30 docker rm -f "${PREFIX}-${1}" >/dev/null 2>&1 || true
}

capture_logs() {
  timeout "$DK_TIMEOUT" docker logs "${PREFIX}-${1}" >"${WORKDIR}/${1}.log" 2>&1 || true
}

ready_code() {
  local name="$1" port
  port=$(timeout "$DK_TIMEOUT" docker port "${PREFIX}-${name}" 8080 2>/dev/null \
    | head -n 1 | sed 's/.*://') || true
  if [ -z "$port" ]; then
    printf ''
    return 0
  fi
  curl -s -o /dev/null --max-time 3 -w '%{http_code}' \
    "http://127.0.0.1:${port}/healthz/readyz" 2>/dev/null || true
}

is_running() {
  [ "$(timeout "$DK_TIMEOUT" docker inspect -f '{{.State.Running}}' "${PREFIX}-${1}" 2>/dev/null || echo false)" = "true" ]
}

wait_ready() {
  local name="$1" deadline remaining
  deadline=$(( $(date +%s) + WAIT_LIMIT ))
  while :; do
    remaining=$(( deadline - $(date +%s) ))
    if [ "$remaining" -lt 1 ]; then
      return 1
    fi
    if [ "$(ready_code "$name")" = "200" ]; then
      return 0
    fi
    if ! is_running "$name"; then
      return 1
    fi
    sleep 1
  done
}

assert_log_contains() {
  local file="$1" expected="$2" message="$3"
  run grep -Fq -- "$expected" "$file"
  if [ "$status" -ne 0 ]; then
    fail "${message}: missing '${expected}'"
  fi
}

assert_log_lacks() {
  local file="$1" unexpected="$2" message="$3"
  run grep -Fq -- "$unexpected" "$file"
  if [ "$status" -eq 0 ]; then
    fail "${message}: found '${unexpected}'"
  fi
}

assert_log_order() {
  local file="$1" first="$2" second="$3" message="$4"
  local first_line second_line
  first_line=$(grep -Fn -- "$first" "$file" | head -n 1 | cut -d: -f1)
  second_line=$(grep -Fn -- "$second" "$file" | head -n 1 | cut -d: -f1)
  if [ -z "$first_line" ] || [ -z "$second_line" ] || [ "$first_line" -ge "$second_line" ]; then
    fail "${message}: '${first}' did not appear before '${second}'"
  fi
}

expected_migration_path() {
  timeout "$DK_TIMEOUT" docker run --rm --entrypoint python "$IMAGE_REF" \
    -c 'import os, privacyidea; print(os.path.join(os.path.dirname(privacyidea.__file__), "migrations"))'
}

bootstrap_initialized_volume() {
  local volume="$1" name="$2"
  start_container "$name" "$volume" -e PI_AUTO_UPDATE=false
  if ! wait_ready "$name"; then
    capture_logs "$name"
    fail "bootstrapping the initialized data volume did not reach readiness"
  fi
  stop_container "$name"
}

@test "fresh SQLite deployment with PI_AUTO_UPDATE=true upgrades and reaches gunicorn" {
  local volume="${PREFIX}-fresh"
  local path
  timeout "$DK_TIMEOUT" docker volume create "$volume" >/dev/null \
    || fail "creating the fresh data volume failed"
  path="$(expected_migration_path)" || fail "resolving the installed migration directory failed"

  start_container fresh "$volume" -e PI_AUTO_UPDATE=true
  if ! wait_ready fresh; then
    capture_logs fresh
    fail "a fresh PI_AUTO_UPDATE=true start did not reach readiness"
  fi
  capture_logs fresh
  local log="${WORKDIR}/fresh.log"

  assert_log_contains "$log" "$AUTO_UPDATE_LINE" "the fresh start did not run the schema upgrade"
  assert_log_contains "$log" "Using path '${path}' for the migration." \
    "the schema upgrade did not use the installed package migration directory"
  assert_log_contains "$log" "$AUTO_UPDATE_DONE_LINE" "the fresh schema upgrade did not succeed"
  assert_log_contains "$log" "$CANARY_INSTALLED_LINE" "the canary did not run after the upgrade"
  assert_log_contains "$log" "$STARTING_LINE" "the fresh start did not reach gunicorn"
  assert_log_order "$log" "$AUTO_UPDATE_LINE" "$AUTO_UPDATE_DONE_LINE" "upgrade order is wrong"
  assert_log_order "$log" "$AUTO_UPDATE_DONE_LINE" "$CANARY_INSTALLED_LINE" \
    "the canary did not run after the schema upgrade"
  assert_log_order "$log" "$CANARY_INSTALLED_LINE" "$STARTING_LINE" \
    "gunicorn started before the canary"
  assert_log_lacks "$log" "The migration directory" "the schema upgrade reported a missing directory"

  run timeout "$DK_TIMEOUT" docker run --rm --entrypoint /bin/bash \
    -v "${volume}:/data/privacyidea" "$IMAGE_REF" \
    -c 'test -f /data/privacyidea/.privacyidea_initialized'
  assert_success

  run timeout "$DK_TIMEOUT" docker run --rm --entrypoint /bin/grep "$IMAGE_REF" \
    -F "/opt/privacyidea/lib/" /usr/local/bin/configure_privacyidea.sh
  assert_failure
}

@test "restart with the bootstrap marker present runs the schema upgrade" {
  local volume="${PREFIX}-restart"
  local path
  timeout "$DK_TIMEOUT" docker volume create "$volume" >/dev/null \
    || fail "creating the restart data volume failed"
  path="$(expected_migration_path)" || fail "resolving the installed migration directory failed"

  bootstrap_initialized_volume "$volume" bootstrap
  start_container restart "$volume" -e PI_AUTO_UPDATE=true
  if ! wait_ready restart; then
    capture_logs restart
    fail "a marker restart with PI_AUTO_UPDATE=true did not reach readiness"
  fi
  capture_logs restart
  local log="${WORKDIR}/restart.log"

  assert_log_contains "$log" "[INFO] privacyIDEA already initialized; skipping bootstrap." \
    "the marker restart did not skip bootstrap"
  assert_log_contains "$log" "$AUTO_UPDATE_LINE" "the marker restart did not run the schema upgrade"
  assert_log_contains "$log" "Using path '${path}' for the migration." \
    "the marker restart did not use the installed package migration directory"
  assert_log_contains "$log" "$AUTO_UPDATE_DONE_LINE" "the marker restart schema upgrade did not succeed"
  assert_log_contains "$log" "$STARTING_LINE" "the marker restart did not reach gunicorn"
  assert_log_order "$log" "$AUTO_UPDATE_LINE" "$AUTO_UPDATE_DONE_LINE" "upgrade order is wrong"
  assert_log_order "$log" "$AUTO_UPDATE_DONE_LINE" "$STARTING_LINE" \
    "gunicorn started before the schema upgrade finished"

  run grep -Fc -- "$AUTO_UPDATE_LINE" "$log"
  assert_success
  assert_output "1"
}

@test "skipped bootstrap over an initialized database with PI_AUTO_UPDATE=true upgrades" {
  local volume="${PREFIX}-skip"
  local path
  timeout "$DK_TIMEOUT" docker volume create "$volume" >/dev/null \
    || fail "creating the skip-bootstrap data volume failed"
  path="$(expected_migration_path)" || fail "resolving the installed migration directory failed"

  bootstrap_initialized_volume "$volume" bootstrap
  timeout "$DK_TIMEOUT" docker run --rm --entrypoint /bin/rm \
    -v "${volume}:/data/privacyidea" "$IMAGE_REF" \
    -f /data/privacyidea/.privacyidea_initialized >/dev/null \
    || fail "removing the bootstrap marker failed"
  run timeout "$DK_TIMEOUT" docker run --rm --entrypoint /bin/bash \
    -v "${volume}:/data/privacyidea" "$IMAGE_REF" \
    -c 'test -f /data/privacyidea/.privacyidea_initialized'
  assert_failure

  start_container skip "$volume" -e PI_SKIP_BOOTSTRAP=true -e PI_AUTO_UPDATE=true
  if ! wait_ready skip; then
    capture_logs skip
    fail "a PI_SKIP_BOOTSTRAP=true start with PI_AUTO_UPDATE=true did not reach readiness"
  fi
  capture_logs skip
  local log="${WORKDIR}/skip.log"

  assert_log_contains "$log" "[INFO] Skipping key generation, table creation, and admin user creation." \
    "the skipped-bootstrap start did not skip bootstrap"
  assert_log_contains "$log" "$AUTO_UPDATE_LINE" "the skipped-bootstrap start did not run the schema upgrade"
  assert_log_contains "$log" "Using path '${path}' for the migration." \
    "the skipped-bootstrap start did not use the installed package migration directory"
  assert_log_contains "$log" "$AUTO_UPDATE_DONE_LINE" \
    "the skipped-bootstrap schema upgrade did not succeed"
  assert_log_contains "$log" "$CANARY_VERIFIED_LINE" "the canary did not verify after the upgrade"
  assert_log_contains "$log" "$STARTING_LINE" "the skipped-bootstrap start did not reach gunicorn"
  assert_log_order "$log" "$AUTO_UPDATE_LINE" "$AUTO_UPDATE_DONE_LINE" "upgrade order is wrong"
  assert_log_order "$log" "$AUTO_UPDATE_DONE_LINE" "$CANARY_VERIFIED_LINE" \
    "the canary did not verify after the schema upgrade"
  assert_log_order "$log" "$CANARY_VERIFIED_LINE" "$STARTING_LINE" \
    "gunicorn started before the canary verified"
}
