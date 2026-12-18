# Shared Bats support/assert/file loading and prerequisite checks.
#
# `tools/bats/run.sh` extracts the four pinned libraries into a fresh
# temporary tree per invocation and exports BATS_LIB_PATH to it. Load them in
# a fixed order (support, then assert and file, which both depend on it) so
# every migrated suite gets the same assertion vocabulary.
bats_load_library bats-support
bats_load_library bats-assert
bats_load_library bats-file

# Shared built-image runtime fixture helpers. Source-only: loading defines
# functions only and does not run Docker, so host and render suites still load
# without a Docker daemon.
source "${BASH_SOURCE[0]%/*}/runtime.bash"

# require_tool NAME — fail the current test if NAME is not on PATH.
require_tool() {
  local name="$1"
  if ! command -v "$name" >/dev/null 2>&1; then
    fail "required tool '$name' not found on PATH"
  fi
}

# require_compose — fail unless `docker compose version` reports at least
# 2.24 (the floor this repository's Compose files need: the proxy's optional
# `env_file` long form is rejected by 2.19-2.23). Parses major/minor
# numerically so "2.9" is not read as newer than "2.24".
require_compose() {
  local version_output status major minor
  if ! version_output="$(docker compose version --short 2>&1)"; then
    fail "docker compose is not available: $version_output"
  fi
  if [[ ! "$version_output" =~ ^([0-9]+)\.([0-9]+) ]]; then
    fail "could not parse a Compose version from: $version_output"
  fi
  major="${BASH_REMATCH[1]}"
  minor="${BASH_REMATCH[2]}"
  if (( major < 2 || (major == 2 && minor < 24) )); then
    fail "Compose $version_output is older than the required 2.24"
  fi
}

# require_image REF — fail unless REF is present in the local image store.
# This never pulls: a missing image is a prerequisite failure, not something
# this helper fixes for the caller.
require_image() {
  local ref="$1"
  if ! docker image inspect "$ref" >/dev/null 2>&1; then
    fail "required local image '$ref' is not present (build it first; this helper never pulls)"
  fi
}

# free_tcp_port — print one currently-unused loopback TCP port.
free_tcp_port() {
  python3 - <<'PY'
import socket

with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    print(sock.getsockname()[1])
PY
}

# start_listener VAR_PORT CMD... — start CMD (expected to listen on the port
# written to the file named by $VAR_PORT's value, see callers) in the
# background, record its PID in BATS_TEST_TMPDIR/listener.pid, and wait up to
# 5s for it to accept a connection on the returned port before returning. A
# spawned process may not be listening the instant it forks, so this bounds
# the wait instead of assuming readiness; a timeout fails the test.
start_listener() {
  local port="$1"
  shift
  # Redirect the child's stdout/stderr to its own log before backgrounding:
  # a caller that captures this function's own output via command
  # substitution (`pid="$(start_listener ...)"`) would otherwise never see
  # EOF on that pipe, because the backgrounded child inherits the write end
  # and keeps it open for its whole lifetime, hanging the substitution.
  "$@" >"$BATS_TEST_TMPDIR/listener.$$.log" 2>&1 3>&- &
  local pid=$!
  echo "$pid" >>"$BATS_TEST_TMPDIR/listener.pids"

  local waited=0
  while ! (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; do
    waited=$((waited + 1))
    if (( waited >= 50 )); then
      stop_listener "$pid"
      fail "listener on port $port did not accept a connection within 5s"
    fi
    sleep 0.1
  done
  echo "$pid"
}

# stop_listener PID — reap exactly the PID this helper started: signal it,
# wait for it, and never touch any other process. Called from teardown so a
# failing assertion still cleans up its own listener.
stop_listener() {
  local pid="$1"
  [[ -z "$pid" ]] && return 0
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

# stop_all_listeners — teardown helper: reap every PID start_listener
# recorded for the current test, in order, and nothing else.
stop_all_listeners() {
  local pid
  [[ -f "$BATS_TEST_TMPDIR/listener.pids" ]] || return 0
  while IFS= read -r pid; do
    stop_listener "$pid"
  done <"$BATS_TEST_TMPDIR/listener.pids"
}
