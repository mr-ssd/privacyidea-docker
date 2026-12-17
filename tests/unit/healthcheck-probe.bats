#!/usr/bin/env bats
#
# Regression suite for the shipped readiness probe's listener selection and
# request contract, migrated from tests/test-healthcheck-probe.sh (task 3.5).
# The repository copy of the probe runs against local loopback listeners; no
# image, secret or capability is needed.

load "${BATS_TEST_DIRNAME}/../helpers/load.bash"

PROBE_PATH="${BATS_TEST_DIRNAME}/../../rootfs/usr/local/bin/privacyidea_healthcheck.sh"

setup() {
  require_tool curl
  require_tool python3

  shim_dir="$BATS_TEST_TMPDIR/shim"
  curl_log="$BATS_TEST_TMPDIR/curl-calls.log"
  : > "$curl_log"
  mkdir -p "$shim_dir"
  real_curl="$(command -v curl)"
  cat > "$shim_dir/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$curl_log"
exec "$real_curl" "\$@"
EOF
  chmod 755 "$shim_dir/curl"

  server_script="$BATS_TEST_TMPDIR/server.py"
  cat > "$server_script" <<'PY'
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

port = int(sys.argv[1])
code = int(sys.argv[2])
log = sys.argv[3]


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        with open(log, "a") as handle:
            handle.write(self.path + "\n")
        self.send_response(code if self.path == "/healthz/readyz" else 404)
        self.end_headers()
        self.wfile.write(b"probe fixture")

    def log_message(self, *args):
        pass


HTTPServer(("127.0.0.1", port), Handler).serve_forever()
PY
}

teardown() {
  stop_all_listeners
}

start_server() {
  local port="$1" code="$2" log="$3"
  start_listener "$port" python3 "$server_script" "$port" "$code" "$log" >/dev/null
}

start_ready_listener() {
  ready_port="$(free_tcp_port)"
  ready_log="$BATS_TEST_TMPDIR/ready-requests.log"
  : > "$ready_log"
  start_server "$ready_port" 200 "$ready_log"
}

start_both_listeners() {
  start_ready_listener
  throttled_port="$(free_tcp_port)"
  throttled_log="$BATS_TEST_TMPDIR/throttled-requests.log"
  : > "$throttled_log"
  start_server "$throttled_port" 503 "$throttled_log"
}

expect_probe() {
  local want_status="$1" want_output="$2"
  shift 2
  run env -i PATH="$shim_dir:$PATH" "$@" "$PROBE_PATH"
  if [[ "$want_status" -eq 0 ]]; then
    assert_success
  else
    assert_failure "$want_status"
  fi
  assert_output --partial "$want_output"
}

@test "the shipped probe is present and executable" {
  assert_file_exists "$PROBE_PATH"
  assert_file_executable "$PROBE_PATH"
}

@test "the HTTP branch is testable because TLS files are absent" {
  if [[ -f /etc/privacyidea/server.key && -f /etc/privacyidea/server.crt ]]; then
    fail "cannot test the HTTP branch: /etc/privacyidea already carries TLS files, so the probe would select HTTPS"
  fi
}

@test "a ready listener on GUNICORN_PORT is ready" {
  start_ready_listener
  expect_probe 0 "is ready" GUNICORN_PORT="$ready_port"
}

@test "a ready listener reached through GUNICORN_BIND is ready" {
  start_ready_listener
  expect_probe 0 "is ready" GUNICORN_BIND="127.0.0.1:$ready_port"
}

@test "an unreachable proxy is bypassed" {
  start_ready_listener
  expect_probe 0 "is ready" \
    GUNICORN_PORT="$ready_port" http_proxy="http://192.0.2.1:9" HTTPS_PROXY="http://192.0.2.1:9" ALL_PROXY="http://192.0.2.1:9"
}

@test "an unusable TMPDIR still probes" {
  start_ready_listener
  expect_probe 0 "is ready" GUNICORN_PORT="$ready_port" TMPDIR="$BATS_TEST_TMPDIR/absent-tmpdir"
}

@test "the ready fixture sees four GET /healthz/readyz requests" {
  start_ready_listener
  expect_probe 0 "is ready" GUNICORN_PORT="$ready_port"
  expect_probe 0 "is ready" GUNICORN_BIND="127.0.0.1:$ready_port"
  expect_probe 0 "is ready" \
    GUNICORN_PORT="$ready_port" http_proxy="http://192.0.2.1:9" HTTPS_PROXY="http://192.0.2.1:9" ALL_PROXY="http://192.0.2.1:9"
  expect_probe 0 "is ready" GUNICORN_PORT="$ready_port" TMPDIR="$BATS_TEST_TMPDIR/absent-tmpdir"
  mapfile -t requests < "$ready_log"
  assert_equal "${#requests[@]}" 4
  local request
  for request in "${requests[@]}"; do
    assert_equal "$request" "/healthz/readyz"
  done
}

@test "a non-200 answer fails the probe" {
  start_both_listeners
  expect_probe 1 "answered HTTP '503'" GUNICORN_PORT="$throttled_port"
}

@test "an unbound port fails the probe" {
  local unbound_port
  unbound_port="$(free_tcp_port)"
  expect_probe 1 "failed (curl exit 7)" GUNICORN_PORT="$unbound_port"
}

@test "a capability-refusing Unix socket is refused" {
  start_ready_listener
  expect_probe 1 "refusing to probe" GUNICORN_BIND="/run/gunicorn.sock"
}

@test "a foreign bind host is refused" {
  start_ready_listener
  expect_probe 1 "refusing to probe" GUNICORN_BIND="192.0.2.10:$ready_port"
}

@test "bind port 0 is refused" {
  start_ready_listener
  expect_probe 1 "refusing to probe" GUNICORN_BIND="0.0.0.0:0"
}

@test "an oversized bind port is refused" {
  start_ready_listener
  expect_probe 1 "refusing to probe" GUNICORN_BIND="0.0.0.0:70000"
}

@test "an empty GUNICORN_PORT is refused" {
  start_ready_listener
  expect_probe 1 "refusing to probe" GUNICORN_PORT=""
}

@test "a foreign GUNICORN_HOST is refused" {
  start_ready_listener
  expect_probe 1 "refusing to probe" GUNICORN_HOST="192.0.2.10" GUNICORN_PORT="$ready_port"
}

@test "refused listener configurations issue no request and invoke no curl" {
  start_ready_listener
  expect_probe 1 "refusing to probe" GUNICORN_BIND="/run/gunicorn.sock"
  expect_probe 1 "refusing to probe" GUNICORN_BIND="192.0.2.10:$ready_port"
  expect_probe 1 "refusing to probe" GUNICORN_BIND="0.0.0.0:0"
  expect_probe 1 "refusing to probe" GUNICORN_BIND="0.0.0.0:70000"
  expect_probe 1 "refusing to probe" GUNICORN_PORT=""
  expect_probe 1 "refusing to probe" GUNICORN_HOST="192.0.2.10" GUNICORN_PORT="$ready_port"
  assert_file_empty "$ready_log"
  assert_file_empty "$curl_log"
}
