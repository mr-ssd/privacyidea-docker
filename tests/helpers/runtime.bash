# shellcheck shell=bash
# Shared built-image runtime fixture helpers for Bats suites.
#
# Source-only: loading defines functions only and performs no Docker work.
# Public API:
#   runtime_setup                         reset per-test ownership and resolve images
#   runtime_cleanup                       remove recorded containers, volumes, networks
#   runtime_volume | runtime_network      create a fresh resource; sets RUNTIME_HANDLE
#   runtime_container KIND [opts...] [-- cmd...]
#                                         create/start by resolved image ID; sets RUNTIME_HANDLE
#   runtime_app_container NAME [opts...]  app container with base fixture environment
#   runtime_wait_ready ID                 bounded readiness observation with diagnostics
#   runtime_wait_mariadb_ready ID         bounded MariaDB readiness observation
#   runtime_exec ID [docker-exec args...] run a command inside a recorded container
#   runtime_logs ID FILE                  write container logs to FILE
#   runtime_stop ID [GRACE]               stop a recorded container
#   runtime_remove_container ID           remove a recorded container and unrecord it
#   runtime_container_exit_code ID        sets RUNTIME_VALUE to the exit code
#   runtime_path_exists ID PATH           sets RUNTIME_VALUE to yes/no
#   runtime_rotation_child_count ID       sets RUNTIME_VALUE to the child process count
#   runtime_template_base FILE            write the image config template to FILE
#   runtime_sqlite_fixture_prepare VOLUME initialise SQLite fixture and template files
#   runtime_sqlite_seed VOLUME [DEST]     seed main/destination audit rows
#   runtime_sqlite_counts VOLUME          sets RUNTIME_VALUE to "main destination"
#   runtime_mariadb_start NETWORK         start and wait for the MariaDB fixture
#   runtime_mariadb_seed_audit ID DB N    create/seed the external audit table
#   runtime_mariadb_audit_count ID DB     sets RUNTIME_VALUE to the external row count
#   runtime_write_mariadb_override SRC DST HOST DB
#                                         build a MariaDB override template
#   runtime_site_packages                sets RUNTIME_VALUE to the image purelib path
#   runtime_lifecycle_gate_prepare DIR AT prepare the post-commit pause fixture files
#   runtime_wait_paused_batch ID TARGET LIMIT
#                                         bounded observation of a paused rotation batch
#   runtime_lock_free VOLUME              verify the rotation lock is released
#
# Resource creation functions record ownership in the calling test shell before
# a resource is used; they set RUNTIME_HANDLE instead of printing to stdout so
# callers do not need command substitution. Failure diagnostics contain only
# fixed event markers and selected fields, never raw logs or inspect output.

_runtime_now() {
  date -u +%Y-%m-%dT%H:%M:%S.%3NZ
}

_runtime_fail() {
  fail "[runtime] $*"
  return 1
}

_runtime_resolve_image() {
  local kind="$1" ref="$2" id status=0
  id="$(timeout 30 docker image inspect --format '{{.Id}}' -- "$ref" 2>/dev/null)" || status=$?
  if [[ $status -ne 0 || ! "$id" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    if [[ "$kind" == mariadb ]]; then
      _runtime_fail "phase=image_resolve status=failed kind=mariadb exit_code=$status"
    else
      _runtime_fail "phase=image_resolve status=failed kind=application exit_code=$status"
    fi
    return 1
  fi
  printf '%s\n' "$id"
}

_runtime_inspect_state() {
  local id="$1" op_timeout="${2:-30}" out status=0
  out="$(timeout "$op_timeout" docker inspect --format '{{.State.Status}} {{.State.ExitCode}} {{.State.OOMKilled}}' "$id" 2>/dev/null)" || status=$?
  if [[ $status -ne 0 ]]; then
    return 1
  fi
  if [[ ! "$out" =~ ^(created|running|paused|restarting|removing|exited|dead)\ ([0-9]+)\ (true|false)$ ]]; then
    return 1
  fi
  _runtime_state_status="${BASH_REMATCH[1]}"
  _runtime_state_exit="${BASH_REMATCH[2]}"
  _runtime_state_oom="${BASH_REMATCH[3]}"
}

_runtime_wait_exit() {
  local id="$1" limit="$2" start now elapsed remaining op_timeout
  start=$(date +%s)
  while :; do
    now=$(date +%s)
    elapsed=$(( now - start ))
    if (( elapsed >= limit )); then
      _runtime_fail "phase=fixture_wait status=deadline_exceeded container=$id state_status=${_runtime_state_status:-unknown} exit_code=${_runtime_state_exit:-unknown} oom_killed=${_runtime_state_oom:-unknown} elapsed_s=$elapsed timestamp=$(_runtime_now)"
      return 1
    fi
    remaining=$(( limit - elapsed ))
    op_timeout=$remaining
    if (( op_timeout > 30 )); then
      op_timeout=30
    fi
    if ! _runtime_inspect_state "$id" "$op_timeout"; then
      now=$(date +%s)
      elapsed=$(( now - start ))
      _runtime_fail "phase=fixture_wait status=inspect_failed container=$id elapsed_s=$elapsed timestamp=$(_runtime_now)"
      return 1
    fi
    case "$_runtime_state_status" in
      exited|dead)
        return 0
        ;;
    esac
    sleep 0.1
  done
}

_runtime_resource_state() {
  local kind="$1" id="$2" list status=0
  case "$kind" in
    container)
      if timeout 30 docker container inspect -f '{{.Id}}' "$id" >/dev/null 2>&1; then
        return 0
      fi
      list="$(timeout 30 docker container ls -a --no-trunc --format '{{.ID}}' 2>/dev/null)" || status=$?
      ;;
    volume)
      if timeout 30 docker volume inspect -f '{{.Name}}' "$id" >/dev/null 2>&1; then
        return 0
      fi
      list="$(timeout 30 docker volume ls -q 2>/dev/null)" || status=$?
      ;;
    network)
      if timeout 30 docker network inspect -f '{{.Id}}' "$id" >/dev/null 2>&1; then
        return 0
      fi
      list="$(timeout 30 docker network ls -q --no-trunc 2>/dev/null)" || status=$?
      ;;
    *)
      return 2
      ;;
  esac
  (( status == 0 )) || return 2
  if grep -Fxq -- "$id" <<<"$list"; then
    return 0
  fi
  return 1
}

_runtime_remove_one() {
  local kind="$1" id="$2" allow_absent="${3:-0}" rc=0
  _runtime_resource_state "$kind" "$id"
  rc=$?
  if (( rc == 1 )); then
    if (( allow_absent == 1 )); then
      return 0
    fi
    return 1
  fi
  if (( rc == 2 )); then
    return 1
  fi
  case "$kind" in
    container) timeout 90 docker rm -fv "$id" >/dev/null 2>&1 || true ;;
    volume) timeout 90 docker volume rm "$id" >/dev/null 2>&1 || true ;;
    network) timeout 90 docker network rm "$id" >/dev/null 2>&1 || true ;;
    *) return 1 ;;
  esac
  _runtime_resource_state "$kind" "$id"
  rc=$?
  (( rc == 1 ))
}

_runtime_container_recorded() {
  local id="$1" item
  if (( ${#_runtime_containers[@]} > 0 )); then
    for item in "${_runtime_containers[@]}"; do
      if [[ "$item" == "$id" ]]; then
        return 0
      fi
    done
  fi
  return 1
}

runtime_setup() {
  _runtime_containers=()
  _runtime_volumes=()
  _runtime_networks=()
  RUNTIME_HANDLE=""
  RUNTIME_VALUE=""
  RUNTIME_IMAGE_REF="${IMAGE:-privacyidea:test}"
  RUNTIME_MARIADB_IMAGE_REF="${MARIADB_IMAGE:-mariadb:10.11}"
  RUNTIME_MARIADB_IMAGE_ID=""

  if [[ -z "${BATS_TEST_TMPDIR:-}" ]]; then
    _runtime_fail "phase=setup status=failed reason=missing_test_tmpdir"
    return 1
  fi
  RUNTIME_SCRATCH="${BATS_TEST_TMPDIR}/runtime"
  if ! mkdir -p "$RUNTIME_SCRATCH" || ! chmod 755 "$RUNTIME_SCRATCH"; then
    _runtime_fail "phase=setup status=failed reason=scratch_unavailable"
    return 1
  fi

  require_tool docker || return 1
  require_tool timeout || return 1
  RUNTIME_IMAGE_ID="$(_runtime_resolve_image application "$RUNTIME_IMAGE_REF")" || return 1
  echo "[runtime] phase=setup status=ready timestamp=$(_runtime_now)"
}

runtime_cleanup() {
  local errors=0 id

  if (( ${#_runtime_containers[@]} > 0 )); then
    for id in "${_runtime_containers[@]}"; do
      if ! _runtime_remove_one container "$id" 1; then
        errors=$((errors + 1))
      fi
    done
  fi
  if (( ${#_runtime_volumes[@]} > 0 )); then
    for id in "${_runtime_volumes[@]}"; do
      if ! _runtime_remove_one volume "$id" 1; then
        errors=$((errors + 1))
      fi
    done
  fi
  if (( ${#_runtime_networks[@]} > 0 )); then
    for id in "${_runtime_networks[@]}"; do
      if ! _runtime_remove_one network "$id" 1; then
        errors=$((errors + 1))
      fi
    done
  fi
  _runtime_containers=()
  _runtime_volumes=()
  _runtime_networks=()
  if (( errors > 0 )); then
    _runtime_fail "phase=cleanup status=failed resources=$errors timestamp=$(_runtime_now)"
    return 1
  fi
}

runtime_volume() {
  local name status=0
  name="$(timeout 90 docker volume create 2>/dev/null)" || status=$?
  if [[ $status -ne 0 || -z "$name" || ! "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
    _runtime_fail "phase=volume_create status=failed exit_code=$status"
    return 1
  fi
  _runtime_volumes+=("$name")
  RUNTIME_HANDLE="$name"
}

runtime_network() {
  local name="runtime-net-$(date +%s%N)-$$-${RANDOM}" id status=0
  id="$(timeout 90 docker network create "$name" 2>/dev/null)" || status=$?
  if [[ $status -ne 0 || ! "$id" =~ ^[0-9a-f]{12,64}$ ]]; then
    _runtime_fail "phase=network_create status=failed exit_code=$status"
    return 1
  fi
  _runtime_networks+=("$id")
  RUNTIME_HANDLE="$id"
}

runtime_container() {
  local kind="$1"
  shift
  local image_id
  case "$kind" in
    app) image_id="$RUNTIME_IMAGE_ID" ;;
    mariadb) image_id="$RUNTIME_MARIADB_IMAGE_ID" ;;
    *)
      _runtime_fail "phase=container_create status=failed kind=unknown"
      return 1
      ;;
  esac
  if [[ -z "$image_id" ]]; then
    _runtime_fail "phase=container_create status=failed reason=setup_not_run"
    return 1
  fi

  local options=() command=() arg seen_separator=0
  for arg in "$@"; do
    if (( seen_separator == 0 )) && [[ "$arg" == "--" ]]; then
      seen_separator=1
      continue
    fi
    if (( seen_separator == 0 )); then
      options+=("$arg")
    else
      command+=("$arg")
    fi
  done

  local id status=0
  id="$(timeout 90 docker container create --pull=never ${options[@]+"${options[@]}"} "$image_id" ${command[@]+"${command[@]}"} 2>/dev/null)" || status=$?
  if [[ $status -ne 0 || ! "$id" =~ ^[0-9a-f]{12,64}$ ]]; then
    _runtime_fail "phase=container_create status=failed kind=$kind exit_code=$status"
    return 1
  fi
  _runtime_containers+=("$id")
  if ! timeout 90 docker start "$id" >/dev/null 2>&1; then
    _runtime_fail "phase=container_start status=failed kind=$kind container=$id"
    return 1
  fi
  RUNTIME_HANDLE="$id"
}

runtime_app_container() {
  local launch_name="$1"
  shift
  runtime_container app \
    -e PYTHONPATH=/data/privacyidea \
    -e "ROTATION_LAUNCH_LOG=/data/privacyidea/.rotation-launch-${launch_name}" \
    -e PI_SECRET_KEY=web-audit-test \
    -e PI_PEPPER=web-audit-test \
    -e GUNICORN_WEB_CONCURRENCY=1 \
    "$@" || return 1
}

_runtime_log_marker_summary() {
  local id="$1" log_file="${RUNTIME_SCRATCH}/log-marker-summary.log" status=0 out=""
  timeout 5 docker logs "$id" >"$log_file" 2>&1 || status=$?
  if (( status != 0 )); then
    rm -f "$log_file" 2>/dev/null || true
    printf 'log_status=unavailable'
    return 0
  fi
  if ! out="$(awk '
    /Booting worker/ { booting++ }
    /WORKER TIMEOUT/ { worker_timeout++ }
    /\[pi-cron\] start/ { pi_cron_start++ }
    /\[pi-cron\] audit refused/ { audit_refused++ }
    END { printf "log_booting_worker=%d log_worker_timeout=%d log_pi_cron_start=%d log_audit_refused=%d", booting+0, worker_timeout+0, pi_cron_start+0, audit_refused+0 }
  ' "$log_file" 2>/dev/null)"; then
    out=""
  fi
  rm -f "$log_file" 2>/dev/null || true
  if [[ "$out" =~ ^log_booting_worker=[0-9]+\ log_worker_timeout=[0-9]+\ log_pi_cron_start=[0-9]+\ log_audit_refused=[0-9]+$ ]]; then
    printf 'log_status=available %s' "$out"
  else
    printf 'log_status=unavailable'
  fi
}

_runtime_fail_readiness_deadline() {
  local id="$1" elapsed="$2" late="$3" summary
  summary="$(_runtime_log_marker_summary "$id")"
  _runtime_fail "phase=readiness status=deadline_exceeded container=$id state_status=${_runtime_state_status:-unknown} exit_code=${_runtime_state_exit:-unknown} oom_killed=${_runtime_state_oom:-unknown} late_success=${late} elapsed_s=${elapsed} timestamp=$(_runtime_now) ${summary}"
  return 1
}

runtime_wait_ready() {
  local id="$1" deadline=120 start now elapsed remaining op_timeout curl_timeout
  start=$(date +%s)
  while :; do
    now=$(date +%s)
    elapsed=$(( now - start ))
    if (( elapsed >= deadline )); then
      _runtime_fail_readiness_deadline "$id" "$elapsed" false
      return 1
    fi
    remaining=$(( deadline - elapsed ))
    op_timeout=$remaining
    if (( op_timeout > 30 )); then
      op_timeout=30
    fi
    if ! _runtime_inspect_state "$id" "$op_timeout"; then
      now=$(_runtime_now)
      elapsed=$(( $(date +%s) - start ))
      _runtime_fail "phase=readiness status=inspect_failed container=$id elapsed_s=$elapsed timestamp=$now"
      return 1
    fi
    now=$(date +%s)
    elapsed=$(( now - start ))
    if (( elapsed >= deadline )); then
      _runtime_fail_readiness_deadline "$id" "$elapsed" false
      return 1
    fi
    if [[ "$_runtime_state_status" == exited || "$_runtime_state_status" == dead || "$_runtime_state_oom" == true ]]; then
      now=$(_runtime_now)
      _runtime_fail "phase=readiness status=premature_exit container=$id state_status=$_runtime_state_status exit_code=$_runtime_state_exit oom_killed=$_runtime_state_oom elapsed_s=$elapsed timestamp=$now"
      return 1
    fi
    if [[ "$_runtime_state_status" == running ]]; then
      remaining=$(( deadline - elapsed ))
      curl_timeout=$remaining
      if (( curl_timeout > 4 )); then
        curl_timeout=4
      fi
      if timeout "$curl_timeout" docker exec "$id" curl -kfsS --max-time "$curl_timeout" http://localhost:8080/healthz/readyz >/dev/null 2>&1; then
        now=$(date +%s)
        elapsed=$(( now - start ))
        if (( elapsed >= deadline )); then
          _runtime_fail_readiness_deadline "$id" "$elapsed" true
          return 1
        fi
        echo "[runtime] phase=readiness status=ready container=$id elapsed_s=$elapsed timestamp=$(_runtime_now)"
        return 0
      fi
    fi
    now=$(date +%s)
    elapsed=$(( now - start ))
    remaining=$(( deadline - elapsed ))
    if (( remaining > 1 )); then
      sleep 1
    elif (( remaining == 1 )); then
      sleep 0.5
    fi
  done
}

runtime_wait_mariadb_ready() {
  local id="$1" deadline=90 start now elapsed remaining op_timeout probe_timeout
  start=$(date +%s)
  while :; do
    now=$(date +%s)
    elapsed=$(( now - start ))
    if (( elapsed >= deadline )); then
      _runtime_fail "phase=mariadb_readiness status=deadline_exceeded container=$id state_status=${_runtime_state_status:-unknown} exit_code=${_runtime_state_exit:-unknown} oom_killed=${_runtime_state_oom:-unknown} elapsed_s=$elapsed timestamp=$(_runtime_now)"
      return 1
    fi
    remaining=$(( deadline - elapsed ))
    op_timeout=$remaining
    if (( op_timeout > 30 )); then
      op_timeout=30
    fi
    if ! _runtime_inspect_state "$id" "$op_timeout"; then
      now=$(_runtime_now)
      elapsed=$(( $(date +%s) - start ))
      _runtime_fail "phase=mariadb_readiness status=inspect_failed container=$id elapsed_s=$elapsed timestamp=$now"
      return 1
    fi
    now=$(date +%s)
    elapsed=$(( now - start ))
    if (( elapsed >= deadline )); then
      _runtime_fail "phase=mariadb_readiness status=deadline_exceeded container=$id state_status=${_runtime_state_status:-unknown} exit_code=${_runtime_state_exit:-unknown} oom_killed=${_runtime_state_oom:-unknown} elapsed_s=$elapsed timestamp=$(_runtime_now)"
      return 1
    fi
    if [[ "$_runtime_state_status" == exited || "$_runtime_state_status" == dead || "$_runtime_state_oom" == true ]]; then
      now=$(_runtime_now)
      _runtime_fail "phase=mariadb_readiness status=premature_exit container=$id state_status=$_runtime_state_status exit_code=$_runtime_state_exit oom_killed=$_runtime_state_oom elapsed_s=$elapsed timestamp=$now"
      return 1
    fi
    if [[ "$_runtime_state_status" == running ]]; then
      remaining=$(( deadline - elapsed ))
      probe_timeout=$remaining
      if (( probe_timeout > 5 )); then
        probe_timeout=5
      fi
      if timeout "$probe_timeout" docker exec -e MYSQL_PWD=web-audit-root-pass "$id" mariadb -uroot -N -e 'SELECT 1' >/dev/null 2>&1; then
        now=$(date +%s)
        elapsed=$(( now - start ))
        if (( elapsed >= deadline )); then
          _runtime_fail "phase=mariadb_readiness status=deadline_exceeded container=$id state_status=${_runtime_state_status:-unknown} exit_code=${_runtime_state_exit:-unknown} oom_killed=${_runtime_state_oom:-unknown} late_success=true elapsed_s=$elapsed timestamp=$(_runtime_now)"
          return 1
        fi
        echo "[runtime] phase=mariadb_readiness status=ready container=$id elapsed_s=$elapsed timestamp=$(_runtime_now)"
        return 0
      fi
    fi
    now=$(date +%s)
    elapsed=$(( now - start ))
    remaining=$(( deadline - elapsed ))
    if (( remaining > 1 )); then
      sleep 1
    elif (( remaining == 1 )); then
      sleep 0.5
    fi
  done
}

runtime_exec() {
  local id="$1"
  shift
  timeout 90 docker exec -i "$id" "$@"
}

runtime_logs() {
  local id="$1" dest="$2" status=0
  timeout 30 docker logs "$id" >"$dest" 2>&1 || status=$?
  if [[ $status -ne 0 ]]; then
    _runtime_fail "phase=logs status=failed container=$id exit_code=$status"
    return 1
  fi
  chmod 644 "$dest" 2>/dev/null || true
}

runtime_stop() {
  local id="$1" grace="${2:-30}" status=0
  if ! _runtime_container_recorded "$id"; then
    _runtime_fail "phase=ownership status=failed kind=container action=stop container=$id"
    return 1
  fi
  timeout 90 docker stop -t "$grace" "$id" >/dev/null 2>&1 || status=$?
  if [[ $status -ne 0 ]]; then
    _runtime_fail "phase=stop status=failed container=$id exit_code=$status"
    return 1
  fi
}

runtime_remove_container() {
  local id="$1"
  if ! _runtime_container_recorded "$id"; then
    _runtime_fail "phase=ownership status=failed kind=container action=remove container=$id"
    return 1
  fi
  if ! _runtime_remove_one container "$id" 0; then
    _runtime_fail "phase=remove status=failed kind=container container=$id"
    return 1
  fi
  local kept=() item
  if (( ${#_runtime_containers[@]} > 0 )); then
    for item in "${_runtime_containers[@]}"; do
      if [[ "$item" != "$id" ]]; then
        kept+=("$item")
      fi
    done
  fi
  _runtime_containers=(${kept[@]+"${kept[@]}"})
}

runtime_container_exit_code() {
  local id="$1" out status=0
  out="$(timeout 30 docker inspect --format '{{.State.ExitCode}}' "$id" 2>/dev/null)" || status=$?
  if [[ $status -ne 0 || ! "$out" =~ ^[0-9]+$ ]]; then
    _runtime_fail "phase=inspect status=failed field=exit_code container=$id exit_code=$status"
    return 1
  fi
  RUNTIME_VALUE="$out"
}

runtime_path_exists() {
  local id="$1" path="$2" out status=0
  out="$(timeout 30 docker exec "$id" /bin/sh -c 'if [ -e "$1" ]; then echo yes; else echo no; fi' sh "$path" 2>/dev/null)" || status=$?
  if [[ $status -ne 0 || ( "$out" != yes && "$out" != no ) ]]; then
    _runtime_fail "phase=path_check status=failed container=$id exit_code=$status"
    return 1
  fi
  RUNTIME_VALUE="$out"
}

runtime_rotation_child_count() {
  local id="$1" out status=0
  out="$(timeout 30 docker exec "$id" /opt/privacyidea/bin/python -c 'import os, pathlib; target = b"/opt/privacyidea/audit_" + b"rotation.py"; print(sum(1 for p in pathlib.Path("/proc").glob("[0-9]*/cmdline") if int(p.parent.name) != os.getpid() and target in p.read_bytes()))' 2>/dev/null)" || status=$?
  if [[ $status -ne 0 || ! "$out" =~ ^[0-9]+$ ]]; then
    _runtime_fail "phase=rotation_child_check status=failed container=$id exit_code=$status"
    return 1
  fi
  RUNTIME_VALUE="$out"
}

_runtime_capture_oneshot() {
  local dest="$1"
  shift
  local cid code
  runtime_container app "$@" || return 1
  cid="$RUNTIME_HANDLE"
  _runtime_wait_exit "$cid" 90 || return 1
  runtime_container_exit_code "$cid" || return 1
  code="$RUNTIME_VALUE"
  runtime_logs "$cid" "$dest" || return 1
  if [[ "$code" -ne 0 ]]; then
    _runtime_fail "phase=fixture_command status=failed container=$cid exit_code=$code"
    return 1
  fi
  chmod 644 "$dest" 2>/dev/null || true
  runtime_remove_container "$cid" || return 1
}

_runtime_run_oneshot() {
  local cid code
  runtime_container app "$@" || return 1
  cid="$RUNTIME_HANDLE"
  _runtime_wait_exit "$cid" 90 || return 1
  runtime_container_exit_code "$cid" || return 1
  code="$RUNTIME_VALUE"
  if [[ "$code" -ne 0 ]]; then
    _runtime_fail "phase=fixture_command status=failed container=$cid exit_code=$code"
    return 1
  fi
  runtime_remove_container "$cid" || return 1
}

runtime_template_base() {
  local dest="$1"
  _runtime_capture_oneshot "$dest" --entrypoint /bin/cat -- /opt/templates/pi-config.template || return 1
  if [[ ! -s "$dest" ]]; then
    _runtime_fail "phase=template_base status=failed reason=empty"
    return 1
  fi
}

runtime_sqlite_fixture_prepare() {
  local volume="$1"
  local sitecustomize="${RUNTIME_SCRATCH}/sitecustomize.py"
  cat >"$sitecustomize" <<'PY'
import os
import subprocess

_original = subprocess.Popen
_log = os.environ.get("ROTATION_LAUNCH_LOG")
if _log:
    class RecorderPopen(_original):
        def __init__(self, args, *positional, **keyword):
            parts = list(args) if isinstance(args, (list, tuple)) else [args]
            if any(str(part).endswith("/audit_rotation.py") for part in parts):
                with open(_log, "a", encoding="utf-8") as handle:
                    handle.write("launch\n")
                if _log.endswith("-loaded-override"):
                    print("[audit-test] rotation launch", flush=True)
            super().__init__(args, *positional, **keyword)
    subprocess.Popen = RecorderPopen
PY
  chmod 644 "$sitecustomize"
  _runtime_run_oneshot \
    -v "$volume:/data/privacyidea" \
    -v "$sitecustomize:/tmp/runtime-sitecustomize.py:ro" \
    --entrypoint /bin/sh -- -c \
    'cp /tmp/runtime-sitecustomize.py /data/privacyidea/sitecustomize.py && chmod 644 /data/privacyidea/sitecustomize.py' || return 1

  local cid
  runtime_app_container bootstrap \
    -v "$volume:/data/privacyidea" \
    -e PI_CRON_AUDIT_ROTATE=false || return 1
  cid="$RUNTIME_HANDLE"
  runtime_wait_ready "$cid" || return 1
  runtime_stop "$cid" 30 || return 1
  runtime_remove_container "$cid" || return 1

  runtime_template_base "${RUNTIME_SCRATCH}/template.base" || return 1
  if ! cp "${RUNTIME_SCRATCH}/template.base" "${RUNTIME_SCRATCH}/override"; then
    _runtime_fail "phase=fixture_files status=failed reason=override_copy"
    return 1
  fi
  printf '%s\n' \
    'PI_AUDIT_SQL_URI = "sqlite:////data/privacyidea/destination-SYNTHETIC-URI-MARKER.db"' \
    'PI_AUDIT_SQL_OPTIONS = {"connect_args": {"timeout": 10, "check_same_thread": "SYNTHETIC-ENGINE-OPTION-MARKER"}}' \
    >>"${RUNTIME_SCRATCH}/override"
  chmod 644 "${RUNTIME_SCRATCH}/override"
}

runtime_sqlite_seed() {
  local volume="$1" destination_count="${2:-8}"
  if [[ ! "$destination_count" =~ ^[0-9]+$ ]]; then
    _runtime_fail "phase=sqlite_seed status=failed reason=invalid_count"
    return 1
  fi
  local script="${RUNTIME_SCRATCH}/sqlite-seed.py"
  cat >"$script" <<'PY'
from pathlib import Path
import sqlite3
import sys

root = Path("/data/privacyidea")
destination_count = int(sys.argv[1])
with sqlite3.connect(root / "privacyidea.db") as main, sqlite3.connect(root / "destination-SYNTHETIC-URI-MARKER.db") as destination:
    main.backup(destination)
    for db, count in [(main, 12), (destination, destination_count)]:
        db.execute("DELETE FROM pidea_audit")
        db.executemany("INSERT INTO pidea_audit(date, action, success) VALUES (CURRENT_TIMESTAMP, ?, 1)",
                       [("rotation-fixture",)] * count)
PY
  chmod 644 "$script"
  _runtime_run_oneshot \
    -v "$volume:/data/privacyidea" \
    -v "$script:/tmp/runtime-seed.py:ro" \
    --entrypoint /opt/privacyidea/bin/python -- /tmp/runtime-seed.py "$destination_count" || return 1
}

runtime_sqlite_counts() {
  local volume="$1"
  local script="${RUNTIME_SCRATCH}/sqlite-counts.py"
  local out="${RUNTIME_SCRATCH}/sqlite-counts.out"
  cat >"$script" <<'PY'
from pathlib import Path
import sqlite3

root = Path("/data/privacyidea")
with sqlite3.connect(root / "privacyidea.db") as main, sqlite3.connect(root / "destination-SYNTHETIC-URI-MARKER.db") as destination:
    print(*(db.execute("SELECT count(*) FROM pidea_audit").fetchone()[0] for db in (main, destination)))
PY
  chmod 644 "$script"
  _runtime_capture_oneshot "$out" \
    -v "$volume:/data/privacyidea" \
    -v "$script:/tmp/runtime-counts.py:ro" \
    --entrypoint /opt/privacyidea/bin/python -- /tmp/runtime-counts.py || return 1
  local counts
  counts="$(cat "$out" 2>/dev/null)" || {
    _runtime_fail "phase=row_query status=failed kind=sqlite reason=missing_output"
    return 1
  }
  counts="${counts//$'\n'/ }"
  counts="${counts%"${counts##*[! ]}"}"
  if [[ ! "$counts" =~ ^[0-9]+[[:space:]]+[0-9]+$ ]]; then
    _runtime_fail "phase=row_query status=failed kind=sqlite reason=invalid_output"
    return 1
  fi
  RUNTIME_VALUE="${counts%%[[:space:]]*} ${counts##*[[:space:]]}"
}

runtime_mariadb_start() {
  local network="$1"
  RUNTIME_MARIADB_IMAGE_ID="$(_runtime_resolve_image mariadb "$RUNTIME_MARIADB_IMAGE_REF")" || return 1
  runtime_container mariadb \
    --network "$network" \
    --network-alias pi-db \
    -e MARIADB_DATABASE=privacyidea \
    -e MARIADB_USER=privacyidea \
    -e MARIADB_PASSWORD=web-audit-db-pass \
    -e MARIADB_ROOT_PASSWORD=web-audit-root-pass || return 1
  runtime_wait_mariadb_ready "$RUNTIME_HANDLE" || return 1
}

runtime_mariadb_seed_audit() {
  local id="$1" database="$2" count="${3:-12}"
  if [[ ! "$database" =~ ^[A-Za-z0-9_]+$ || ! "$count" =~ ^[0-9]+$ ]]; then
    _runtime_fail "phase=mariadb_seed status=failed reason=invalid_input"
    return 1
  fi
  local values="" i
  for ((i = 1; i <= count; i++)); do
    values+="(${i}, NOW(), 'rotation-fixture', 1),"
  done
  values="${values%,}"
  local sql="CREATE DATABASE IF NOT EXISTS ${database}; GRANT ALL ON ${database}.* TO 'privacyidea'@'%'; FLUSH PRIVILEGES; CREATE TABLE IF NOT EXISTS ${database}.pidea_audit (id BIGINT PRIMARY KEY, date DATETIME NULL, action VARCHAR(200) NULL, success INT NULL); DELETE FROM ${database}.pidea_audit; INSERT INTO ${database}.pidea_audit (id, date, action, success) VALUES ${values};"
  if ! timeout 90 docker exec -e MYSQL_PWD=web-audit-root-pass "$id" mariadb -uroot -e "$sql" >/dev/null 2>&1; then
    _runtime_fail "phase=mariadb_seed status=failed container=$id"
    return 1
  fi
}

runtime_mariadb_audit_count() {
  local id="$1" database="$2" out status=0
  if [[ ! "$database" =~ ^[A-Za-z0-9_]+$ ]]; then
    _runtime_fail "phase=row_query status=failed kind=mariadb reason=invalid_database"
    return 1
  fi
  out="$(timeout 90 docker exec -e MYSQL_PWD=web-audit-root-pass "$id" mariadb -N -uroot -e "SELECT COUNT(*) FROM ${database}.pidea_audit" 2>/dev/null)" || status=$?
  out="${out//[[:space:]]/}"
  if [[ $status -ne 0 || ! "$out" =~ ^[0-9]+$ ]]; then
    _runtime_fail "phase=row_query status=failed kind=mariadb container=$id exit_code=$status"
    return 1
  fi
  RUNTIME_VALUE="$out"
}

runtime_write_mariadb_override() {
  local source_template="$1" dest="$2" host="$3" database="$4"
  if [[ ! "$host" =~ ^[A-Za-z0-9_.-]+$ || ! "$database" =~ ^[A-Za-z0-9_]+$ ]]; then
    _runtime_fail "phase=override_write status=failed reason=invalid_input"
    return 1
  fi
  if ! cp "$source_template" "$dest"; then
    _runtime_fail "phase=override_write status=failed reason=copy"
    return 1
  fi
  printf 'PI_AUDIT_SQL_URI = "mariadb+pymysql://privacyidea:%s@%s:3306/%s"\n' \
    web-audit-db-pass "$host" "$database" >>"$dest" || {
    _runtime_fail "phase=override_write status=failed reason=append"
    return 1
  }
  chmod 644 "$dest"
}

runtime_site_packages() {
  local out="${RUNTIME_SCRATCH}/site-packages.out"
  _runtime_capture_oneshot "$out" \
    --entrypoint /opt/privacyidea/bin/python -- \
    -c 'import sysconfig; print(sysconfig.get_path("purelib"))' || return 1
  local value
  value="$(tr -d '\r\n' <"$out" 2>/dev/null)" || value=""
  if [[ ! "$value" =~ ^/[A-Za-z0-9_./-]+$ ]]; then
    _runtime_fail "phase=site_packages status=failed reason=invalid_output"
    return 1
  fi
  RUNTIME_VALUE="$value"
}

runtime_lifecycle_gate_prepare() {
  local gate_dir="$1" pause_at="$2"
  if [[ ! "$pause_at" =~ ^[0-9]+$ ]]; then
    _runtime_fail "phase=lifecycle_gate status=failed reason=invalid_target"
    return 1
  fi
  if ! mkdir -p "$gate_dir" || ! chmod 755 "$gate_dir"; then
    _runtime_fail "phase=lifecycle_gate status=failed reason=directory"
    return 1
  fi
  printf '%s\n' "$pause_at" >"${gate_dir}/pause-at" || {
    _runtime_fail "phase=lifecycle_gate status=failed reason=pause_file"
    return 1
  }
  cat >"${gate_dir}/audit_lifecycle_gate.py" <<'PY'
from contextlib import closing
from pathlib import Path
import sqlite3
import time

from sqlalchemy import event
from sqlalchemy.orm import Session

fixture = Path("/audit-fixture")
target = int((fixture / "pause-at").read_text())
destination = "file:/data/privacyidea/destination-SYNTHETIC-URI-MARKER.db?mode=ro"


@event.listens_for(Session, "after_commit")
def pause_after_batch(_session):
    with closing(sqlite3.connect(destination, uri=True)) as db:
        count = db.execute("SELECT count(*) FROM pidea_audit").fetchone()[0]
    if count != target:
        return

    Path(f"/data/privacyidea/.rotation-paused-{target}").touch()
    deadline = time.monotonic() + 30
    while not (fixture / "resume").exists():
        if time.monotonic() >= deadline:
            raise TimeoutError("audit lifecycle fixture was not released")
        time.sleep(0.02)
PY
  cat >"${gate_dir}/lifecycle.pth" <<'PTH'
/audit-fixture
import sys; sys.argv and sys.argv[0] == "/opt/privacyidea/audit_rotation.py" and __import__("audit_lifecycle_gate")
PTH
  chmod 644 "${gate_dir}/pause-at" "${gate_dir}/audit_lifecycle_gate.py" "${gate_dir}/lifecycle.pth" || {
    _runtime_fail "phase=lifecycle_gate status=failed reason=permissions"
    return 1
  }
}

runtime_wait_paused_batch() {
  local id="$1" target="$2" limit="$3" status=0 start elapsed
  start=$(date +%s)
  timeout 60 docker exec -i "$id" /opt/privacyidea/bin/python - "$target" "$limit" >/dev/null 2>&1 <<'PY' || status=$?
from pathlib import Path
import sqlite3
import sys
import time

target, limit = map(int, sys.argv[1:])
ready = Path(f"/data/privacyidea/.rotation-paused-{target}")
deadline = time.monotonic() + 25
while not ready.exists():
    if time.monotonic() >= deadline:
        raise AssertionError("rotation did not pause after a committed batch")
    time.sleep(0.02)

with sqlite3.connect("file:/data/privacyidea/destination-SYNTHETIC-URI-MARKER.db?mode=ro", uri=True) as db:
    count = db.execute("SELECT count(*) FROM pidea_audit").fetchone()[0]
assert count == target and 10 < count < limit, (count, target, limit)
PY
  if [[ $status -ne 0 ]]; then
    elapsed=$(( $(date +%s) - start ))
    _runtime_fail "phase=paused_batch status=deadline_exceeded container=$id elapsed_s=$elapsed timestamp=$(_runtime_now)"
    return 1
  fi
}

runtime_lock_free() {
  local volume="$1" cid code status
  local code_text='import fcntl, os, sys
try:
    fd = os.open("/data/privacyidea/.pi_audit_rotation.lock", os.O_RDONLY)
except FileNotFoundError:
    sys.exit(2)
try:
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(1)
finally:
    os.close(fd)'
  runtime_container app \
    -v "$volume:/data/privacyidea" \
    --entrypoint /opt/privacyidea/bin/python -- -c "$code_text" || return 1
  cid="$RUNTIME_HANDLE"
  _runtime_wait_exit "$cid" 90 || return 1
  runtime_container_exit_code "$cid" || return 1
  code="$RUNTIME_VALUE"
  if [[ "$code" -ne 0 ]]; then
    _runtime_fail "phase=lock_check status=failed container=$cid exit_code=$code"
    return 1
  fi
  runtime_remove_container "$cid" || return 1
}
