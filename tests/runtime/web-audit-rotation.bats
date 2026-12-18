#!/usr/bin/env bats
#
# Built-image web audit rotation suite: five retained scenarios migrated from
# the legacy script to the pinned harness and shared runtime helpers.

load "${BATS_TEST_DIRNAME}/../helpers/load.bash"

setup() {
  runtime_setup
}

teardown() {
  runtime_cleanup
}

prepare_fixture() {
  runtime_volume || return 1
  volume="$RUNTIME_HANDLE"
  runtime_sqlite_fixture_prepare "$volume" || return 1
}

stop_and_remove() {
  runtime_stop "$1" 30 || return 1
  runtime_remove_container "$1" || return 1
}

wait_log_pattern() {
  local id="$1" pattern="$2" seconds="$3" label="$4"
  local start i log="${BATS_TEST_TMPDIR}/wait.log"
  start=$(date +%s)
  for ((i = 0; i < seconds; i++)); do
    runtime_logs "$id" "$log" || return 1
    if grep -Eq -- "$pattern" "$log"; then
      echo "[web-audit-rotation] event=log_observed label=${label} container=${id} elapsed_s=$(( $(date +%s) - start )) timestamp=$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
      return 0
    fi
    sleep 1
  done
  return 1
}

wait_log_count() {
  local id="$1" pattern="$2" expected="$3" seconds="$4"
  local i log="${BATS_TEST_TMPDIR}/wait-count.log" count
  for ((i = 0; i < seconds; i++)); do
    runtime_logs "$id" "$log" || return 1
    count="$(grep -Ec -- "$pattern" "$log" || true)"
    if [[ "$count" == "$expected" ]]; then
      return 0
    fi
    sleep 1
  done
  return 1
}

rotation_lines() {
  local id="$1" dest="$2" raw="${BATS_TEST_TMPDIR}/raw.log"
  runtime_logs "$id" "$raw" || return 1
  grep '^\[pi-cron\]' "$raw" >"$dest" || true
}

wait_drain_completion() {
  local id="$1" pattern="$2" label="$3" limit="$4"
  local start deadline now log="${BATS_TEST_TMPDIR}/drain-completion.log" state
  start=$(date +%s)
  deadline=$(( start + limit ))
  while :; do
    if runtime_logs "$id" "$log" 2>/dev/null &&
      grep -Eq -- "$pattern" "$log"; then
      echo "[web-audit-rotation] event=log_observed label=${label} container=${id} elapsed_s=$(( $(date +%s) - start )) timestamp=$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
      return 0
    fi
    state="$(timeout 10 docker inspect --format '{{.State.Status}}' "$id" 2>/dev/null)" || state=""
    if [[ "$state" == exited || "$state" == dead ]]; then
      if runtime_logs "$id" "$log" 2>/dev/null &&
        grep -Eq -- "$pattern" "$log"; then
        echo "[web-audit-rotation] event=log_observed label=${label} container=${id} elapsed_s=$(( $(date +%s) - start )) timestamp=$(date -u +%Y-%m-%dT%H:%M:%S.%3NZ)"
        return 0
      fi
      return 1
    fi
    now=$(date +%s)
    if (( now >= deadline )); then
      return 1
    fi
    sleep 0.2
  done
}

@test "sqlite-default-control rotates the default SQLite database to the low watermark" {
  prepare_fixture
  runtime_sqlite_seed "$volume" || return 1
  runtime_app_container sqlite-default-control \
    -v "$volume:/data/privacyidea" \
    -e PI_CRON_AUDIT_INTERVAL=5s \
    -e PI_CRON_AUDIT_HIGHWATERMARK=10 \
    -e PI_CRON_AUDIT_LOWWATERMARK=5 || return 1
  web="$RUNTIME_HANDLE"
  runtime_wait_ready "$web" || return 1

  wait_log_pattern "$web" '^\[pi-cron\] task=audit outcome=ok rc=0 duration_ms=[0-9]+ rows_deleted=7$' 100 "sqlite-default-control-outcome" ||
    fail "[web-audit-rotation] scenario=sqlite-default-control event=outcome_timeout"

  runtime_sqlite_counts "$volume" || return 1
  [[ "$RUNTIME_VALUE" == "5 8" ]] ||
    fail "[web-audit-rotation] scenario=sqlite-default-control event=row_count_mismatch"

  rotation_lines "$web" "${BATS_TEST_TMPDIR}/rotation.log"
  local starts
  starts="$(grep -Fxc '[pi-cron] start timezone=UTC audit=enabled/every:5s' "${BATS_TEST_TMPDIR}/rotation.log" || true)"
  [[ "$starts" == "1" ]] ||
    fail "[web-audit-rotation] scenario=sqlite-default-control event=start_line_mismatch"

  local http
  http="$(runtime_exec "$web" curl -sS -o /dev/null -w '%{http_code}' http://localhost:8080/healthz/readyz)" ||
    fail "[web-audit-rotation] scenario=sqlite-default-control event=readiness_check_failed"
  [[ "$http" == "200" ]] ||
    fail "[web-audit-rotation] scenario=sqlite-default-control event=readiness_status_mismatch"

  stop_and_remove "$web"
}

@test "loaded-override rotates the configured override database only" {
  prepare_fixture
  runtime_sqlite_seed "$volume" || return 1
  runtime_sqlite_counts "$volume" || return 1
  [[ "$RUNTIME_VALUE" == "12 8" ]] ||
    fail "[web-audit-rotation] scenario=loaded-override event=seed_row_count_mismatch"
  runtime_app_container loaded-override \
    -v "$volume:/data/privacyidea" \
    -v "${RUNTIME_SCRATCH}/override:/opt/templates/pi-config.template:ro" \
    -e PI_CRON_AUDIT_INTERVAL=5s \
    -e PI_CRON_AUDIT_HIGHWATERMARK=5 \
    -e PI_CRON_AUDIT_LOWWATERMARK=2 || return 1
  web="$RUNTIME_HANDLE"
  runtime_wait_ready "$web" || return 1

  wait_log_pattern "$web" '^\[pi-cron\] task=audit outcome=' 100 "loaded-override-outcome" ||
    fail "[web-audit-rotation] scenario=loaded-override event=outcome_timeout"

  runtime_logs "$web" "${BATS_TEST_TMPDIR}/web.log" || return 1
  awk -v deleted=6 '
    /^\[audit-test\] rotation launch$/ { launches++ }
    /^\[pi-cron\] task=audit outcome=/ {
      passed = (launches == 1 &&
                /^\[pi-cron\] task=audit outcome=ok rc=0 duration_ms=[0-9]+ rows_deleted=[0-9]+$/ &&
                $NF == "rows_deleted=" deleted)
      exit
    }
    END { exit !passed }
  ' "${BATS_TEST_TMPDIR}/web.log" ||
    fail "[web-audit-rotation] scenario=loaded-override event=first_launch_assertion_failed"

  runtime_sqlite_counts "$volume" || return 1
  [[ "$RUNTIME_VALUE" == "12 2" ]] ||
    fail "[web-audit-rotation] scenario=loaded-override event=row_count_mismatch"

  stop_and_remove "$web"
}

@test "external-override-refusal refuses an external non-SQLite destination" {
  prepare_fixture
  runtime_sqlite_seed "$volume" || return 1

  runtime_network || return 1
  local net="$RUNTIME_HANDLE"
  runtime_mariadb_start "$net" || return 1
  local db="$RUNTIME_HANDLE"
  runtime_mariadb_seed_audit "$db" auditdb 12 || return 1
  runtime_write_mariadb_override \
    "${RUNTIME_SCRATCH}/template.base" \
    "${RUNTIME_SCRATCH}/override-mariadb-external" \
    "pi-db" "auditdb" || return 1

  runtime_app_container external-override-refusal \
    --network "$net" \
    -v "$volume:/data/privacyidea" \
    -v "${RUNTIME_SCRATCH}/override-mariadb-external:/opt/templates/pi-config.template:ro" \
    -e GUNICORN_WEB_CONCURRENCY=1 \
    -e PI_CRON_AUDIT_INTERVAL=5s \
    -e PI_CRON_AUDIT_HIGHWATERMARK=10 \
    -e PI_CRON_AUDIT_LOWWATERMARK=5 || return 1
  web="$RUNTIME_HANDLE"
  runtime_wait_ready "$web" || return 1

  wait_log_pattern "$web" '^\[pi-cron\] start timezone=UTC audit=disabled$' 15 "external-refusal-disabled" ||
    fail "[web-audit-rotation] scenario=external-override-refusal event=refusal_timeout"
  sleep 8

  runtime_logs "$web" "${BATS_TEST_TMPDIR}/web.log" || return 1
  grep '^\[pi-cron\]' "${BATS_TEST_TMPDIR}/web.log" >"${BATS_TEST_TMPDIR}/rotation.log" || true
  printf '%s\n' \
    '[pi-cron] audit refused: unsafe destination or engine options' \
    '[pi-cron] start timezone=UTC audit=disabled' \
    >"${BATS_TEST_TMPDIR}/expected.log"
  cmp -s "${BATS_TEST_TMPDIR}/rotation.log" "${BATS_TEST_TMPDIR}/expected.log" ||
    fail "[web-audit-rotation] scenario=external-override-refusal event=refusal_pair_mismatch"

  runtime_sqlite_counts "$volume" || return 1
  [[ "$RUNTIME_VALUE" == "12 8" ]] ||
    fail "[web-audit-rotation] scenario=external-override-refusal event=sqlite_row_count_mismatch"
  runtime_mariadb_audit_count "$db" auditdb || return 1
  [[ "$RUNTIME_VALUE" == "12" ]] ||
    fail "[web-audit-rotation] scenario=external-override-refusal event=external_row_count_mismatch"

  runtime_path_exists "$web" /data/privacyidea/.pi_audit_rotation.lock || return 1
  [[ "$RUNTIME_VALUE" == "no" ]] ||
    fail "[web-audit-rotation] scenario=external-override-refusal event=lock_created"
  runtime_rotation_child_count "$web" || return 1
  [[ "$RUNTIME_VALUE" == "0" ]] ||
    fail "[web-audit-rotation] scenario=external-override-refusal event=rotation_child_started"

  if runtime_exec "$web" curl -fsS http://localhost:8080/healthz/readyz >/dev/null 2>&1; then
    :
  else
    fail "[web-audit-rotation] scenario=external-override-refusal event=readiness_lost"
  fi
  if grep -Fq 'web-audit-db-pass' "${BATS_TEST_TMPDIR}/web.log"; then
    fail "[web-audit-rotation] scenario=external-override-refusal event=credential_marker_logged"
  fi

  stop_and_remove "$web"
  runtime_remove_container "$db" || return 1
}

@test "worker-ownership keeps one rotation owner and takes over after clean exit" {
  prepare_fixture
  runtime_sqlite_seed "$volume" || return 1

  runtime_app_container worker-ownership \
    -v "$volume:/data/privacyidea" \
    -e GUNICORN_WEB_CONCURRENCY=2 \
    -e PI_CRON_AUDIT_INTERVAL=5s \
    -e PI_AUDIT_MODULE=privacyidea.lib.auditmodules.containeraudit \
    -e PI_AUDIT_CONTAINER_READ=privacyidea.lib.auditmodules.sqlaudit \
    -e PI_AUDIT_CONTAINER_WRITE=privacyidea.lib.auditmodules.sqlaudit \
    -e PI_CRON_AUDIT_HIGHWATERMARK=10 \
    -e PI_CRON_AUDIT_LOWWATERMARK=5 || return 1
  web="$RUNTIME_HANDLE"
  runtime_wait_ready "$web" || return 1
  wait_log_pattern "$web" 'audit refused: another worker holds rotation' 20 "worker-contention" ||
    fail "[web-audit-rotation] scenario=worker-ownership event=contention_timeout"

  runtime_container app \
    -v "$volume:/data/privacyidea" \
    -e PI_SECRET_KEY=web-audit-test \
    -e PI_PEPPER=web-audit-test \
    -e GUNICORN_WEB_CONCURRENCY=1 \
    -e PI_CRON_AUDIT_INTERVAL=5s || return 1
  peer="$RUNTIME_HANDLE"

  wait_log_pattern "$web" 'task=audit outcome=ok rc=0 .*rows_deleted=7$' 100 "worker-rotation" ||
    fail "[web-audit-rotation] scenario=worker-ownership event=rotation_timeout"
  runtime_sqlite_counts "$volume" || return 1
  [[ "$RUNTIME_VALUE" == "5 8" ]] ||
    fail "[web-audit-rotation] scenario=worker-ownership event=row_count_mismatch"

  runtime_wait_ready "$peer" || return 1
  wait_log_pattern "$peer" 'audit refused: another worker holds rotation' 20 "peer-refusal" ||
    fail "[web-audit-rotation] scenario=worker-ownership event=peer_refusal_timeout"
  runtime_logs "$peer" "${BATS_TEST_TMPDIR}/peer.log" || return 1
  grep -q 'audit refused: another worker holds rotation' "${BATS_TEST_TMPDIR}/peer.log" ||
    fail "[web-audit-rotation] scenario=worker-ownership event=peer_refusal_missing"
  if grep -q 'task=audit outcome=' "${BATS_TEST_TMPDIR}/peer.log"; then
    fail "[web-audit-rotation] scenario=worker-ownership event=peer_rotation_observed"
  fi
  runtime_exec "$peer" curl -fsS http://localhost:8080/healthz/readyz >/dev/null ||
    fail "[web-audit-rotation] scenario=worker-ownership event=peer_readiness_lost"

  if ! runtime_exec "$web" /opt/privacyidea/bin/python - <<'PYOWNER'
import os
from pathlib import Path
import signal
import sys

holders = []
for proc in Path("/proc").glob("[0-9]*"):
    try:
        if not any(os.readlink(fd) == "/data/privacyidea/.pi_audit_rotation.lock" for fd in (proc / "fd").iterdir()):
            continue
        if b"/opt/privacyidea/audit_rotation.py" in (proc / "cmdline").read_bytes():
            continue
        holders.append(int(proc.name))
    except (PermissionError, FileNotFoundError, ProcessLookupError):
        continue
if len(holders) != 1:
    print("holder_singleton=failed", file=sys.stderr)
    sys.exit(1)
os.kill(holders[0], signal.SIGTERM)
PYOWNER
  then
    fail "[web-audit-rotation] scenario=worker-ownership event=lock_holder_check_failed"
  fi

  wait_log_count "$web" 'audit=enabled/every:5s' 2 30 ||
    fail "[web-audit-rotation] scenario=worker-ownership event=takeover_timeout"

  runtime_logs "$web" "${BATS_TEST_TMPDIR}/web.log" || return 1
  local rotations
  rotations="$(grep -Ec '^\[pi-cron\] task=audit outcome=ok rc=0 .*rows_deleted=7$' "${BATS_TEST_TMPDIR}/web.log" || true)"
  [[ "$rotations" == "1" ]] ||
    fail "[web-audit-rotation] scenario=worker-ownership event=rotation_count_mismatch"

  runtime_remove_container "$peer" || return 1
  stop_and_remove "$web"
}

@test "drain completes an active rotation before container exit" {
  prepare_fixture
  runtime_sqlite_seed "$volume" 400 || return 1

  runtime_site_packages || return 1
  local site_packages="$RUNTIME_VALUE"
  local gate_dir="${BATS_TEST_TMPDIR}/drain-gate"
  runtime_lifecycle_gate_prepare "$gate_dir" 20 || return 1

  runtime_app_container drain \
    -v "$volume:/data/privacyidea" \
    -v "${RUNTIME_SCRATCH}/override:/opt/templates/pi-config.template:ro" \
    -v "${gate_dir}:/audit-fixture:ro" \
    -v "${gate_dir}/lifecycle.pth:${site_packages}/audit-lifecycle.pth:ro" \
    -e GUNICORN_GRACEFUL_TIMEOUT=5 \
    -e PI_CRON_TASK_TIMEOUT=30 \
    -e PI_CRON_AUDIT_INTERVAL=10s \
    -e PI_CRON_AUDIT_HIGHWATERMARK=390 \
    -e PI_CRON_AUDIT_LOWWATERMARK=10 \
    -e PI_CRON_AUDIT_CHUNKSIZE=1 || return 1
  web="$RUNTIME_HANDLE"
  runtime_wait_ready "$web" || return 1
  wait_log_pattern "$web" 'audit=enabled/every:10s' 15 "drain-enabled" ||
    fail "[web-audit-rotation] scenario=drain event=start_timeout"
  runtime_wait_paused_batch "$web" 20 201 || return 1

  timeout 20 docker stop -t 10 "$web" >/dev/null 2>&1 &
  local stop_pid=$!
  local announced=0
  if wait_log_pattern "$web" 'stopping: task=audit unfinished' 4 "drain-stopping"; then
    : >"${gate_dir}/resume"
    announced=1
  fi
  local completion_ok=0
  if (( announced == 1 )); then
    if wait_drain_completion "$web" 'task=audit outcome=ok rc=0 .*rows_deleted=390$' "drain-completion" 20; then
      completion_ok=1
    fi
  fi
  local stop_status=0
  wait "$stop_pid" || stop_status=$?
  (( announced == 1 )) ||
    fail "[web-audit-rotation] scenario=drain event=shutdown_wait_not_observed"
  [[ "$stop_status" == "0" ]] ||
    fail "[web-audit-rotation] scenario=drain event=stop_failed exit_code=${stop_status}"

  runtime_container_exit_code "$web" || return 1
  [[ "$RUNTIME_VALUE" == "0" ]] ||
    fail "[web-audit-rotation] scenario=drain event=exit_code_mismatch exit_code=${RUNTIME_VALUE}"
  (( completion_ok == 1 )) ||
    fail "[web-audit-rotation] scenario=drain event=completion_timeout"

  rotation_lines "$web" "${BATS_TEST_TMPDIR}/rotation.log"
  awk '
    /^\[pi-cron\] stopping: task=audit unfinished/ { stopping=NR }
    /^\[pi-cron\] task=audit outcome=ok rc=0 .*rows_deleted=390$/ { done=NR }
    END { exit !(stopping > 0 && done > 0 && done > stopping) }
  ' "${BATS_TEST_TMPDIR}/rotation.log" ||
    fail "[web-audit-rotation] scenario=drain event=completion_order_mismatch"
  runtime_sqlite_counts "$volume" || return 1
  [[ "$RUNTIME_VALUE" == "12 10" ]] ||
    fail "[web-audit-rotation] scenario=drain event=row_count_mismatch"

  runtime_lock_free "$volume" || return 1
  runtime_remove_container "$web" || return 1
}
