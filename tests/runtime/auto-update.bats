#!/usr/bin/env bats
#
# Built-image PI_AUTO_UPDATE schema upgrade suite using the shared runtime
# helpers. The upgrade must resolve the migration directory from the installed
# privacyidea package and run on a fresh bootstrap, on a restart with the
# bootstrap marker present, and with PI_SKIP_BOOTSTRAP=true over an initialized
# database. Each case reaches gunicorn through readiness, and the schema
# upgrade runs before the encryption-key canary and gunicorn.

load "${BATS_TEST_DIRNAME}/../helpers/load.bash"

SECRET_KEY_VALUE="auto-update-test-secret"
PEPPER_VALUE="auto-update-test-pepper"
BOOTSTRAP_TABLES_LINE="Generating privacyIDEA database tables"
AUTO_UPDATE_LINE="Auto updating privacyIDEA..."
AUTO_UPDATE_DONE_LINE="privacyIDEA successfully updated."
CANARY_INSTALLED_LINE="[enckey-canary] Installed __enckey_canary_v1."
CANARY_VERIFIED_LINE="[enckey-canary] __enckey_canary_v1 verified. The encryption key matches the database."
STARTING_LINE="[PrivacyIDEA] Starting privacyIDEA."

setup() {
  runtime_setup
}

teardown() {
  runtime_cleanup
}

start_app() {
  local volume="$1"
  shift
  runtime_container app \
    -v "${volume}:/data/privacyidea" \
    -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
    -e PI_PEPPER="$PEPPER_VALUE" \
    "$@" || return 1
  APP_CID="$RUNTIME_HANDLE"
  runtime_wait_ready "$APP_CID"
}

bootstrap_initialized_volume() {
  local volume="$1"
  runtime_container app \
    -v "${volume}:/data/privacyidea" \
    -e PI_SECRET_KEY="$SECRET_KEY_VALUE" \
    -e PI_PEPPER="$PEPPER_VALUE" \
    -e PI_AUTO_UPDATE=false || return 1
  BOOTSTRAP_CID="$RUNTIME_HANDLE"
  runtime_wait_ready "$BOOTSTRAP_CID"
}

log_order_check() {
  local file="$1" first="$2" second="$3"
  awk -v first="$first" -v second="$second" '
    index($0, first) && first_line == 0 { first_line = NR }
    index($0, second) && second_line == 0 { second_line = NR }
    END { exit !(first_line > 0 && second_line > 0 && first_line < second_line) }
  ' "$file"
}

@test "fresh SQLite deployment with PI_AUTO_UPDATE=true upgrades and reaches gunicorn" {
  runtime_volume || return 1
  local volume="$RUNTIME_HANDLE"
  start_app "$volume" -e PI_AUTO_UPDATE=true || return 1
  local cid="$APP_CID"
  local log="${BATS_TEST_TMPDIR}/fresh.log"
  runtime_logs "$cid" "$log" || return 1
  local path
  path="$(runtime_exec "$cid" python -c 'import os, privacyidea; print(os.path.join(os.path.dirname(privacyidea.__file__), "migrations"))')" \
    || fail "[auto-update] scenario=fresh event=migration_path_query_failed"

  run grep -Fq -- "$AUTO_UPDATE_LINE" "$log"
  assert_success
  run grep -Fq -- "Using path '${path}' for the migration." "$log"
  assert_success
  run grep -Fq -- "$AUTO_UPDATE_DONE_LINE" "$log"
  assert_success
  run grep -Fq -- "$CANARY_INSTALLED_LINE" "$log"
  assert_success
  run grep -Fq -- "$STARTING_LINE" "$log"
  assert_success
  log_order_check "$log" "$AUTO_UPDATE_LINE" "$AUTO_UPDATE_DONE_LINE" \
    || fail "[auto-update] scenario=fresh event=upgrade_order"
  log_order_check "$log" "$BOOTSTRAP_TABLES_LINE" "$AUTO_UPDATE_LINE" \
    || fail "[auto-update] scenario=fresh event=bootstrap_before_upgrade"
  log_order_check "$log" "$AUTO_UPDATE_DONE_LINE" "$CANARY_INSTALLED_LINE" \
    || fail "[auto-update] scenario=fresh event=canary_after_upgrade"
  log_order_check "$log" "$CANARY_INSTALLED_LINE" "$STARTING_LINE" \
    || fail "[auto-update] scenario=fresh event=starting_after_canary"
  run grep -Fq -- "The migration directory" "$log"
  assert_failure

  runtime_path_exists "$cid" /data/privacyidea/.privacyidea_initialized || return 1
  assert_equal "$RUNTIME_VALUE" "yes"

  run runtime_exec "$cid" /bin/grep -F "/opt/privacyidea/lib/" /usr/local/bin/configure_privacyidea.sh
  assert_failure 1
  runtime_remove_container "$cid" || return 1
}

@test "restart with the bootstrap marker present runs the schema upgrade" {
  runtime_volume || return 1
  local volume="$RUNTIME_HANDLE"
  bootstrap_initialized_volume "$volume" || return 1
  runtime_remove_container "$BOOTSTRAP_CID" || return 1

  start_app "$volume" -e PI_AUTO_UPDATE=true || return 1
  local cid="$APP_CID"
  local log="${BATS_TEST_TMPDIR}/restart.log"
  runtime_logs "$cid" "$log" || return 1
  local path
  path="$(runtime_exec "$cid" python -c 'import os, privacyidea; print(os.path.join(os.path.dirname(privacyidea.__file__), "migrations"))')" \
    || fail "[auto-update] scenario=restart event=migration_path_query_failed"

  run grep -Fq -- "[INFO] privacyIDEA already initialized; skipping bootstrap." "$log"
  assert_success
  run grep -Fq -- "$AUTO_UPDATE_LINE" "$log"
  assert_success
  run grep -Fq -- "Using path '${path}' for the migration." "$log"
  assert_success
  run grep -Fq -- "$AUTO_UPDATE_DONE_LINE" "$log"
  assert_success
  run grep -Fq -- "$CANARY_VERIFIED_LINE" "$log"
  assert_success
  run grep -Fq -- "$STARTING_LINE" "$log"
  assert_success
  log_order_check "$log" "$AUTO_UPDATE_LINE" "$AUTO_UPDATE_DONE_LINE" \
    || fail "[auto-update] scenario=restart event=upgrade_order"
  log_order_check "$log" "$AUTO_UPDATE_DONE_LINE" "$CANARY_VERIFIED_LINE" \
    || fail "[auto-update] scenario=restart event=canary_after_upgrade"
  log_order_check "$log" "$CANARY_VERIFIED_LINE" "$STARTING_LINE" \
    || fail "[auto-update] scenario=restart event=starting_after_canary"

  run grep -Fc -- "$AUTO_UPDATE_LINE" "$log"
  assert_success
  assert_output "1"
  runtime_remove_container "$cid" || return 1
}

@test "skipped bootstrap over an initialized database with PI_AUTO_UPDATE=true upgrades" {
  runtime_volume || return 1
  local volume="$RUNTIME_HANDLE"
  bootstrap_initialized_volume "$volume" || return 1
  local bootstrap="$BOOTSTRAP_CID"
  runtime_path_exists "$bootstrap" /data/privacyidea/.privacyidea_initialized || return 1
  assert_equal "$RUNTIME_VALUE" "yes"
  runtime_exec "$bootstrap" /bin/rm -f /data/privacyidea/.privacyidea_initialized \
    || fail "[auto-update] scenario=skip-bootstrap event=marker_remove_failed"
  run runtime_exec "$bootstrap" /bin/bash -c 'test ! -f /data/privacyidea/.privacyidea_initialized'
  assert_success
  runtime_remove_container "$bootstrap" || return 1

  start_app "$volume" -e PI_SKIP_BOOTSTRAP=true -e PI_AUTO_UPDATE=true || return 1
  local cid="$APP_CID"
  local log="${BATS_TEST_TMPDIR}/skip.log"
  runtime_logs "$cid" "$log" || return 1
  local path
  path="$(runtime_exec "$cid" python -c 'import os, privacyidea; print(os.path.join(os.path.dirname(privacyidea.__file__), "migrations"))')" \
    || fail "[auto-update] scenario=skip-bootstrap event=migration_path_query_failed"

  run grep -Fq -- "[INFO] Skipping key generation, table creation, and admin user creation." "$log"
  assert_success
  run grep -Fq -- "$AUTO_UPDATE_LINE" "$log"
  assert_success
  run grep -Fq -- "Using path '${path}' for the migration." "$log"
  assert_success
  run grep -Fq -- "$AUTO_UPDATE_DONE_LINE" "$log"
  assert_success
  run grep -Fq -- "$CANARY_VERIFIED_LINE" "$log"
  assert_success
  run grep -Fq -- "$STARTING_LINE" "$log"
  assert_success
  log_order_check "$log" "$AUTO_UPDATE_LINE" "$AUTO_UPDATE_DONE_LINE" \
    || fail "[auto-update] scenario=skip-bootstrap event=upgrade_order"
  log_order_check "$log" "$AUTO_UPDATE_DONE_LINE" "$CANARY_VERIFIED_LINE" \
    || fail "[auto-update] scenario=skip-bootstrap event=canary_after_upgrade"
  log_order_check "$log" "$CANARY_VERIFIED_LINE" "$STARTING_LINE" \
    || fail "[auto-update] scenario=skip-bootstrap event=starting_after_canary"
  runtime_remove_container "$cid" || return 1
}

@test "a missing image fails setup and removes no containers or volumes" {
  local stub_dir="${BATS_TEST_TMPDIR}/stub-bin"
  local log="${BATS_TEST_TMPDIR}/docker-stub.log"
  local saved_path="$PATH" saved_image_ref="$RUNTIME_IMAGE_REF" saved_image_id="$RUNTIME_IMAGE_ID"
  mkdir -p "$stub_dir"
  cat >"${stub_dir}/docker" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >>"${DOCKER_STUB_LOG}"
if [ "$1" = "image" ] && [ "$2" = "inspect" ]; then
  exit 1
fi
exit 0
STUB
  chmod 755 "${stub_dir}/docker"
  export DOCKER_STUB_LOG="$log"
  PATH="${stub_dir}:${PATH}"
  export PATH

  local setup_status=0
  runtime_setup >/dev/null || setup_status=$?
  assert_equal "$setup_status" 1
  assert_equal "$(awk 'END {print NR}' "$log")" 1

  runtime_cleanup || fail "[auto-update] scenario=missing-image event=cleanup_failed"
  assert_equal "$(awk 'END {print NR}' "$log")" 1
  assert_equal "$(grep -Ec '(^| )(rm |volume rm |ps |volume ls )' "$log" || true)" 0

  PATH="$saved_path"
  export PATH
  unset DOCKER_STUB_LOG
  RUNTIME_IMAGE_REF="$saved_image_ref"
  RUNTIME_IMAGE_ID="$saved_image_id"
}
