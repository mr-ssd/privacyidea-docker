#!/usr/bin/env bash
#
# Regression check for the shipped readiness probe's listener selection and
# request contract, declared in openspec/config.yaml as `checks:
# healthcheck-probe` and run by pull-request CI.
#
# The probe lives in the image at /usr/local/bin/privacyidea_healthcheck.sh and
# is installed from rootfs/, so this check executes the repository copy against
# local loopback listeners. It needs no image, secret or capability.
#
# The TLS branch reads /etc/privacyidea/server.{key,crt}, which this check does
# not create: TLS selection stays an observation recorded in the change rather
# than a fixture here. A runner that already carries those files cannot test the
# HTTP branch and is refused rather than silently passing.
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
probe_path="$repo_root/rootfs/usr/local/bin/privacyidea_healthcheck.sh"
if ! work_dir="$(mktemp -d)"; then
  printf '[FATAL] cannot create a work directory under TMPDIR; refusing to write any fixture\n' >&2
  exit 1
fi
server_pids=()

# Shimming curl records every invocation, so the refusal cases can prove the
# probe never asked a listener or a proxy anything at all.
real_curl="$(command -v curl)"
shim_dir="$work_dir/shim"
curl_log="$work_dir/curl-calls.log"
mkdir -p "$shim_dir"
cat >"$shim_dir/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$curl_log"
exec "$real_curl" "\$@"
EOF
chmod 755 "$shim_dir/curl"
probe_path_env="$shim_dir:$PATH"

cleanup() {
  local pid

  for pid in "${server_pids[@]}"; do
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  rm -rf "$work_dir"
}
trap cleanup EXIT

passed=0
failed=0

fail() {
  printf '[FAIL] %s\n' "$*" >&2
  failed=$((failed + 1))
}

pass() {
  passed=$((passed + 1))
}

if [ ! -x "$probe_path" ]; then
  fail "the probe '$probe_path' is missing or not executable"
  printf '%s assertions passed, %s failed\n' "$passed" "$failed"
  exit 1
fi
pass

if [ -f /etc/privacyidea/server.key ] && [ -f /etc/privacyidea/server.crt ]; then
  fail "cannot test the HTTP branch: /etc/privacyidea already carries TLS files, so the probe would select HTTPS"
  printf '%s assertions passed, %s failed\n' "$passed" "$failed"
  exit 1
fi
pass

free_port() {
  python3 - <<'PY'
import socket

with socket.socket() as sock:
    sock.bind(("127.0.0.1", 0))
    print(sock.getsockname()[1])
PY
}

# Serve readiness at the real path only, standing in for a privacyIDEA listener
# without bootstrapping an image. Every request is recorded so the check proves
# the probe asked for `/healthz/readyz` and that a refused configuration issued
# no request at all.
start_server() {
  local port="$1"
  local code="$2"
  local log="$3"

  python3 - "$port" "$code" "$log" <<'PY' &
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
  server_pids+=("$!")
}

wait_for_listener() {
  local port="$1"

  for _ in $(seq 1 100); do
    if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then
      return 0
    fi
    sleep 0.1
  done
  return 1
}

probe() {
  env -i PATH="$probe_path_env" "$@" "$probe_path"
}

expect_probe() {
  local description="$1"
  local want_status="$2"
  local want_output="$3"
  shift 3
  local output status=0

  output="$(probe "$@" 2>&1)" || status=$?
  if [ "$status" -ne "$want_status" ]; then
    fail "$description: exit $status, expected $want_status ($(printf '%s' "$output" | head -n 1))"
    return
  fi
  if ! printf '%s' "$output" | grep -q -- "$want_output"; then
    fail "$description: output did not contain '$want_output'"
    return
  fi
  pass
}

ready_port="$(free_port)"
throttled_port="$(free_port)"
ready_log="$work_dir/ready-requests.log"
throttled_log="$work_dir/throttled-requests.log"
start_server "$ready_port" 200 "$ready_log"
start_server "$throttled_port" 503 "$throttled_log"
if ! wait_for_listener "$ready_port" || ! wait_for_listener "$throttled_port"; then
  fail "the fixture listeners did not start"
  printf '%s assertions passed, %s failed\n' "$passed" "$failed"
  exit 1
fi
pass

expect_probe "a ready listener on GUNICORN_PORT" 0 "is ready" GUNICORN_PORT="$ready_port"
expect_probe "a ready listener reached through GUNICORN_BIND" 0 "is ready" \
  GUNICORN_BIND="127.0.0.1:$ready_port"
expect_probe "an unreachable proxy is bypassed" 0 "is ready" \
  GUNICORN_PORT="$ready_port" http_proxy="http://192.0.2.1:9" HTTPS_PROXY="http://192.0.2.1:9" ALL_PROXY="http://192.0.2.1:9"
expect_probe "an unusable TMPDIR still probes" 0 "is ready" \
  GUNICORN_PORT="$ready_port" TMPDIR="$work_dir/absent-tmpdir"

# The four successful probes requested the readiness path exactly, and nothing
# else. A probe fixed to another path would have failed above with HTTP 404.
ready_requests="$(cat "$ready_log")"
if [ "$(printf '%s\n' "$ready_requests" | grep -c '^/healthz/readyz$')" -ne 4 ] ||
  printf '%s\n' "$ready_requests" | grep -qv '^/healthz/readyz$'; then
  fail "the ready fixture saw requests other than four GET /healthz/readyz"
else
  pass
fi

expect_probe "a non-200 answer fails the probe" 1 "answered HTTP '503'" GUNICORN_PORT="$throttled_port"
expect_probe "an unbound port fails the probe" 1 "failed (curl exit 7)" GUNICORN_PORT="$(free_port)"

refusals_before="$(wc -l <"$ready_log")"
curl_calls_before="$(wc -l <"$curl_log" 2>/dev/null || printf '0\n')"
expect_probe "a capability-refusing Unix socket is refused" 1 "refusing to probe" \
  GUNICORN_BIND="/run/gunicorn.sock"
expect_probe "a foreign bind host is refused" 1 "refusing to probe" \
  GUNICORN_BIND="192.0.2.10:$ready_port"
expect_probe "bind port 0 is refused" 1 "refusing to probe" GUNICORN_BIND="0.0.0.0:0"
expect_probe "an oversized bind port is refused" 1 "refusing to probe" \
  GUNICORN_BIND="0.0.0.0:70000"
expect_probe "an empty GUNICORN_PORT is refused" 1 "refusing to probe" GUNICORN_PORT=""
expect_probe "a foreign GUNICORN_HOST is refused" 1 "refusing to probe" \
  GUNICORN_HOST="192.0.2.10" GUNICORN_PORT="$ready_port"
if [ "$(wc -l <"$ready_log")" -ne "$refusals_before" ]; then
  fail "a refused listener configuration issued a request anyway"
else
  pass
fi
if [ "$(wc -l <"$curl_log")" -ne "$curl_calls_before" ]; then
  fail "a refused listener configuration invoked curl"
else
  pass
fi

printf '%s assertions passed, %s failed\n' "$passed" "$failed"
if [ "$failed" -ne 0 ]; then
  exit 1
fi
