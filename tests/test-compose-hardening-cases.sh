#!/usr/bin/env bash
#
# Fail-closed regression cases for `tests/test-compose-hardening.sh`, declared as
# `compose-hardening-cases` and run by the `Compose hardening cases` CI job.
#
# Each case copies the two operator compose files and the check into a throwaway
# git repository, mutates one thing, and requires the check to exit non-zero with
# the diagnostic that names the offender. A baseline case requires exit 0, so a
# check that fails everything cannot pass either.
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
check_script="$repo_root/tests/test-compose-hardening.sh"
if ! work_dir="$(mktemp -d)"; then
  printf '[FATAL] cannot create a work directory under TMPDIR; refusing to write any fixture\n' >&2
  exit 1
fi
scratch="$work_dir/repo"
real_docker="$(command -v docker)"

# A caller may export Git's repository-locating variables. Every scratch-repo
# operation clears them so the suite can only stage files inside its own
# work_dir, and the check under test is invoked the same way.
git_env=(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE
  -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES
  -u GIT_COMMON_DIR -u GIT_NAMESPACE)

scratch_git() {
  "${git_env[@]}" git -C "$scratch" "$@"
}

cleanup() {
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

reset_fixtures() {
  cp "$repo_root/docker-compose.yml" "$scratch/docker-compose.yml"
  cp "$repo_root/example/docker-compose-posgresql.yml" \
    "$scratch/example/docker-compose-posgresql.yml"
  rm -f "$scratch/example/docker-compose-café.yml" "$scratch/Docker-Compose-Test.YML"
  scratch_git add -A
}

# Run the check under test inside the scratch repository. Arguments after the
# description are passed through (this check's own extra environment is set by
# the caller), and Git's repository-locating variables are cleared so the check
# always inventories the scratch repository.
run_check() {
  ( cd "$scratch" && "${git_env[@]}" bash tests/test-compose-hardening.sh "$@" )
}

expect_result() {
  local description="$1"
  local want_status="$2"
  local want_output="$3"
  shift 3
  local output status=0

  output="$(run_check "$@" 2>&1)" || status=$?
  if [ "$status" -ne "$want_status" ]; then
    fail "$description: exit $status, expected $want_status"
    return
  fi
  if [ -n "$want_output" ] && ! printf '%s' "$output" | grep -q -- "$want_output"; then
    fail "$description: output did not contain '$want_output'"
    return
  fi
  pass
}

# Same, with KEY=VALUE environment assignments before the check's own defaults.
expect_env_result() {
  local description="$1"
  local want_status="$2"
  local want_output="$3"
  shift 3
  local output status=0

  output="$( cd "$scratch" && "${git_env[@]}" env "$@" bash tests/test-compose-hardening.sh 2>&1 )" || status=$?
  if [ "$status" -ne "$want_status" ]; then
    fail "$description: exit $status, expected $want_status"
    return
  fi
  if [ -n "$want_output" ] && ! printf '%s' "$output" | grep -q -- "$want_output"; then
    fail "$description: output did not contain '$want_output'"
    return
  fi
  pass
}

mkdir -p "$scratch/tests" "$scratch/example"
cp "$check_script" "$scratch/tests/test-compose-hardening.sh"
cp "$repo_root/caddy-guard.sh" "$scratch/caddy-guard.sh"
scratch_git init -q
reset_fixtures

expect_result "baseline contract holds" 0 "" --no-image

# 1. A profile-gated service is still an operator-facing service; `config` omits
# inactive profiles unless every profile is enabled.
python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = "\nsecrets:\n"
assert needle in text
block = "\n  profiled:\n    image: redis:8\n    profiles: [\"extra\"]\n"
path.write_text(text.replace(needle, block + needle, 1))
PY
expect_result "a profiled service without hardening is refused" 1 "service 'profiled'" --no-image
reset_fixtures

# 2. An explicitly disabled healthcheck renders beside the expected command and
# timings but never runs.
python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = "      start_period: 30s\n"
assert needle in text
path.write_text(text.replace(needle, needle + "      disable: true\n", 1))
PY
expect_result "a disabled readiness probe is refused" 1 "enabled shared readiness probe" --no-image
reset_fixtures

# 3. A local build runs this repository's Dockerfile, so the third-party
# exception must not apply whatever tag the service also names.
python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = "  pi-db:\n    image: mariadb:10.11\n"
assert needle in text
path.write_text(text.replace(needle, "  pi-db:\n    build: .\n    image: mariadb:10.11\n", 1))
PY
expect_result "an exception with a local build is refused" 1 "does not drop every capability" --no-image
reset_fixtures

# 4. `git ls-files` quotes a non-ASCII display path; reading NUL-delimited paths
# keeps the candidate visible instead of silently skipping it.
printf 'services: {}\n' >"$scratch/example/docker-compose-café.yml"
scratch_git add -A
expect_result "a non-ASCII compose basename is refused" 1 \
  "unclassified compose file 'example/docker-compose-café.yml'" --no-image
reset_fixtures

# 4b. Candidate detection is case-insensitive, classification is exact: a
# case-variant fixture name is a candidate, not this repository's fixture.
printf 'services: {}\n' >"$scratch/Docker-Compose-Test.YML"
scratch_git add -A
expect_result "a case-variant fixture name is refused" 1 \
  "unclassified compose file 'Docker-Compose-Test.YML'" --no-image

# 4c. An inherited `nocasematch` must not turn the same file into the fixture.
shopt_status=0
shopt_output="$( cd "$scratch" && "${git_env[@]}" bash -O nocasematch tests/test-compose-hardening.sh --no-image 2>&1 )" || shopt_status=$?
if [ "$shopt_status" -eq 0 ] ||
  ! printf '%s' "$shopt_output" | grep -q "unclassified compose file 'Docker-Compose-Test.YML'"; then
  fail "a case-variant fixture passed under bash -O nocasematch"
else
  pass
fi
reset_fixtures

# 5. A render error is reported, not treated as absent.
printf 'services: [\n' >"$scratch/example/docker-compose-posgresql.yml"
expect_result "a broken required compose file is refused" 1 "rendering failed" --no-image
reset_fixtures

# 5b. An unusable TMPDIR must fail before any fixture is written.
expect_env_result "an unusable TMPDIR fails before any fixture" 1 "cannot create a work directory" \
  TMPDIR=/nonexistent/absent

# 5c. Policy violations each name the file, the service and the rule.
python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = '    cap_drop:\n      - "ALL"\n'
assert needle in text
path.write_text(text.replace(needle, "", 1))
PY
expect_result "a removed capability drop is refused" 1 "does not drop every capability" --no-image
reset_fixtures

python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = '    cap_drop:\n      - "ALL"\n'
assert needle in text
path.write_text(text.replace(needle, needle + '    cap_add:\n      - "SYS_ADMIN"\n', 1))
PY
expect_result "an added capability is refused" 1 "declares a capability addition" --no-image
reset_fixtures

python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = '  pi-db:\n'
assert needle in text
path.write_text(text.replace(needle, needle + '    cap_add:\n      - "SYS_ADMIN"\n', 1))
PY
expect_result "a capability added to a named exception is refused" 1 "declares a capability addition" --no-image
reset_fixtures

python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = "  pi:\n    build: .\n"
assert needle in text
path.write_text(text.replace(needle, "  pi:\n    privileged: true\n    build: .\n", 1))
PY
expect_result "privileged mode is refused" 1 "sets privileged: true" --no-image
reset_fixtures

python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = "      interval: 30s\n"
assert needle in text
path.write_text(text.replace(needle, "      interval: 60s\n", 1))
PY
expect_result "a changed probe timing is refused" 1 "probe timings 30s/5s/3/30s" --no-image
reset_fixtures

python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = '        max-file: "5"\n'
assert needle in text
path.write_text(text.replace(needle, '        max-file: "3"\n', 1))
PY
expect_result "a changed logging option is refused" 1 "does not bound its logs at max-file 5" --no-image
reset_fixtures

python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
start = text.index("  wp:\n")
end = text.index("\nsecrets:\n", start)
path.write_text(text[:start] + text[end + 1:])
PY
expect_result "a missing expected service is refused" 1 "expected service 'wp' is missing" --no-image
reset_fixtures

# 6. Exposure and declaration assertions, the two root renders, the gates and
# the guard. Every mutation below changes exactly one thing in a scratch copy.
mutate_compose() {
  local old="$1"
  local new="$2"

  python3 - "$scratch/docker-compose.yml" "$old" "$new" <<'PY'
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

pi_mapping='127.0.0.1:8080->8080/tcp'

mutate_compose "      - '127.0.0.1:8080:8080'\n" "      - '8080:8080'\n"
expect_result "a broad privacyIDEA publish is refused" 1 \
  "service 'pi' publishes '0.0.0.0:8080->8080/tcp' instead of exactly '$pi_mapping'" --no-image
reset_fixtures

python3 - "$scratch/example/docker-compose-posgresql.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = "      - '127.0.0.1:8080:8080'\n"
assert needle in text
path.write_text(text.replace(needle, "      - '8080:8080'\n", 1))
PY
expect_result "the example stack's broad publish is refused" 1 \
  "service 'privacyidea' publishes '0.0.0.0:8080->8080/tcp' instead of exactly '$pi_mapping'" --no-image
reset_fixtures

# A changed host port and a removed publish: the exact mapping is what passes,
# not merely the presence of a loopback address.
mutate_compose "      - '127.0.0.1:8080:8080'\n" "      - '127.0.0.1:8082:8080'\n"
expect_result "a different loopback host port is refused" 1 \
  "service 'pi' publishes '127.0.0.1:8082->8080/tcp' instead of exactly '$pi_mapping'" --no-image
reset_fixtures

mutate_compose "    ports:\n      - '127.0.0.1:8080:8080'\n" ""
expect_result "a removed privacyIDEA publish is refused" 1 \
  "service 'pi' publishes 'nothing' instead of exactly '$pi_mapping'" --no-image
reset_fixtures

mutate_compose "      - '443:8443'\n" "      - '8443:8443'\n"
expect_result "a proxy port outside its client-facing pair is refused" 1 \
  "service 'caddy' publishes '0.0.0.0:80->8080/tcp,0.0.0.0:8443->8443/tcp' instead of exactly host 80->8080 and 443->8443" --no-image
reset_fixtures

mutate_compose "    ports:\n      - '80:8080'\n      - '443:8443'\n" ""
expect_result "a proxy that publishes no host port is refused" 1 \
  "service 'caddy' publishes 'nothing' instead of exactly host 80->8080 and 443->8443" --no-image
reset_fixtures

# Profile drift: a removed profile leaks caddy into the default render, and a
# renamed one leaves the explicit tls render without the proxy. The wildcard
# render would hide both.
mutate_compose '    profiles: ["tls"]\n' ""
expect_result "a removed tls profile is refused" 1 \
  "service 'caddy' is rendered without the tls profile; the proxy must stay profile-gated" --no-image
reset_fixtures

mutate_compose '    profiles: ["tls"]\n' '    profiles: ["tlsx"]\n'
expect_result "a renamed tls profile is refused" 1 \
  "expected service 'caddy' is not rendered with the tls profile enabled" --no-image
reset_fixtures

mutate_compose "    env_file:\n      - path: ./caddy.env\n        required: false\n" ""
expect_result "an absent caddy.env reference is refused" 1 \
  "does not declare one optional env_file item for caddy.env" --no-image
reset_fixtures

mutate_compose "        required: false\n" "        required: true\n"
expect_result "a mandatory caddy.env reference is refused" 1 \
  "does not declare one optional env_file item for caddy.env" --no-image
reset_fixtures

# The two keys must sit on the same item: a mandatory caddy.env beside a second
# optional file is not the optional form.
mutate_compose "    env_file:\n      - path: ./caddy.env\n        required: false\n" \
  "    env_file:\n      - path: ./caddy.env\n        required: true\n      - path: ./extra.env\n        required: false\n"
expect_result "a mandatory caddy.env beside a second optional file is refused" 1 \
  "does not declare one optional env_file item for caddy.env" --no-image
reset_fixtures

# The inline flow form the design allows is accepted.
mutate_compose "    env_file:\n      - path: ./caddy.env\n        required: false\n" \
  "    env_file: [{path: ./caddy.env, required: false}]\n"
expect_result "the inline env_file form is accepted" 0 "" --no-image
reset_fixtures

# The same declaration in the multiline flow form is accepted too.
mutate_compose "    env_file:\n      - path: ./caddy.env\n        required: false\n" \
  "    env_file: [\n      {path: ./caddy.env, required: false}\n    ]\n"
expect_result "the multiline flow env_file form is accepted" 0 "" --no-image
reset_fixtures

# Only the real services.caddy mapping counts: a same-named block under an
# unused top-level extension must not satisfy the rule.
python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = "    env_file:\n      - path: ./caddy.env\n        required: false\n"
assert needle in text
text = text.replace(needle, "    env_file:\n      - path: ./caddy.env\n        required: true\n", 1)
text += "\nx-defaults:\n  caddy:\n    env_file:\n      - path: ./caddy.env\n        required: false\n"
path.write_text(text)
PY
expect_result "an unused extension does not satisfy the env_file rule" 1 \
  "does not declare one optional env_file item for caddy.env" --no-image
reset_fixtures

# A digest pin under an unused extension must not satisfy the image rule.
python3 - "$scratch/docker-compose.yml" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
text = path.read_text()
needle = "    image: caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0\n"
assert needle in text
text = text.replace(needle, "    image: caddy:2.11.9-alpine\n", 1)
text += "\nx-images:\n  image: caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0\n"
path.write_text(text)
PY
expect_result "an unused extension does not satisfy the digest pin" 1 \
  "does not pin its image by digest (@sha256:)" --no-image
reset_fixtures

# The default render must still contain privacyIDEA with its exact mapping: a
# service moved under the tls profile disappears from it, and an empty check
# must not pass.
mutate_compose "  pi:\n" "  pi:\n    profiles: [\"tls\"]\n"
expect_result "a profile-gated privacyIDEA service is refused" 1 \
  "no privacyIDEA service ('pi' or 'privacyidea') is rendered" --no-image
reset_fixtures

# The proxy must be gated by exactly tls: a second profile would start it
# without the admission path.
mutate_compose '    profiles: ["tls"]\n' '    profiles: ["tls", "extra"]\n'
expect_result "a proxy with a second profile is refused" 1 \
  "service 'caddy' is not gated by exactly the tls profile" --no-image
reset_fixtures

mutate_compose "    image: caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0\n" \
  "    image: caddy:2.11.9-alpine\n"
expect_result "an unpinned proxy image is refused" 1 \
  "service 'caddy' does not pin its image by digest (@sha256:)" --no-image
reset_fixtures

# The guard regression: a stub caddy on PATH proves the whole-value contract
# without a container. The stub records the environment it was exec'd with.
mkdir -p "$work_dir/caddy-bin"
cat >"$work_dir/caddy-bin/caddy" <<'EOF'
#!/bin/sh
if [ -n "${STUB_ENV_FILE:-}" ]; then
  env >"$STUB_ENV_FILE"
fi
printf 'stub-caddy-ran\n'
exit 0
EOF
chmod 755 "$work_dir/caddy-bin/caddy"

guard_result() {
  local description="$1"
  local want_status="$2"
  local want_output="$3"
  local forbidden="$4"
  shift 4
  local out status=0

  out="$( cd "$scratch" && "${git_env[@]}" env -i PATH="$work_dir/caddy-bin:$PATH" "$@" sh ./caddy-guard.sh 2>&1 )" || status=$?
  if [ "$status" -ne "$want_status" ]; then
    fail "$description: exit $status, expected $want_status"
    return
  fi
  if [ -n "$want_output" ] && ! printf '%s' "$out" | grep -q -- "$want_output"; then
    fail "$description: output did not contain '$want_output'"
    return
  fi
  if [ -n "$forbidden" ] && printf '%s' "$out" | grep -qF -- "$forbidden"; then
    fail "$description: the diagnostic echoed the rejected value"
    return
  fi
  pass
}

guard_result "guard refuses an absent site name" 1 "refused: CADDY_HOST: is empty" "" CADDY_MODE=internal
guard_result "guard refuses a multiline site name" 1 "contains a byte outside" "mk9q" \
  CADDY_MODE=internal "CADDY_HOST=$(printf 'pi.example.com\nmk9q')"
guard_result "guard refuses a site name with a port" 1 "contains a byte outside" "pi.example.com:443" \
  CADDY_MODE=internal CADDY_HOST='pi.example.com:443'
# The measured boundary is a 239-character name that the pinned proxy can serve
# and a 240-character one it cannot; every label stays within 63 characters.
h239="$(printf 'a%.0s' $(seq 62)).$(printf 'b%.0s' $(seq 62)).$(printf 'c%.0s' $(seq 62)).$(printf 'd%.0s' $(seq 50))"
h240="$(printf 'a%.0s' $(seq 62)).$(printf 'b%.0s' $(seq 62)).$(printf 'c%.0s' $(seq 62)).$(printf 'd%.0s' $(seq 51))"
guard_result "guard refuses a 240-character site name" 1 "is longer than 239 characters" "" \
  CADDY_MODE=internal "CADDY_HOST=$h240"
guard_result "guard accepts a 239-character site name" 0 "stub-caddy-ran" "" \
  CADDY_MODE=internal "CADDY_HOST=$h239"

rm -f "$work_dir/stub-env"
guard_result "guard unsets the address in internal mode" 0 "stub-caddy-ran" "" \
  CADDY_MODE=internal CADDY_HOST=pi.example.com CADDY_EMAIL='not-an-address{{' \
  STUB_ENV_FILE="$work_dir/stub-env"
if grep -q '^CADDY_EMAIL=' "$work_dir/stub-env" 2>/dev/null; then
  fail "guard passed the unused address through in internal mode"
else
  pass
fi

# 6. The suite must never stage into a caller-supplied git repository.
caller="$work_dir/caller"
mkdir -p "$caller"
"${git_env[@]}" git -C "$caller" init -q
printf 'sentinel\n' >"$caller/sentinel.txt"
printf 'tracked\n' >"$caller/tracked.txt"
"${git_env[@]}" git -C "$caller" add tracked.txt
caller_index_before="$("${git_env[@]}" git -C "$caller" ls-files -s)"
caller_status_before="$("${git_env[@]}" git -C "$caller" status --porcelain)"
caller_check_status=0
caller_output="$( cd "$scratch" && env GIT_DIR="$caller/.git" GIT_WORK_TREE="$caller" \
  bash tests/test-compose-hardening.sh --no-image 2>&1 )" || caller_check_status=$?
caller_index_after="$("${git_env[@]}" git -C "$caller" ls-files -s)"
caller_status_after="$("${git_env[@]}" git -C "$caller" status --porcelain)"
if [ "$caller_check_status" -ne 0 ]; then
  fail "the check failed under an inherited GIT_DIR: $(printf '%s' "$caller_output" | head -n 1)"
elif [ "$caller_index_before" != "$caller_index_after" ] ||
  [ "$caller_status_before" != "$caller_status_after" ]; then
  fail "an inherited GIT_DIR let the suite change the caller's index or worktree"
else
  pass
fi

# 7. Image durations are compared exactly, not floored: 30.5 s must not pass
# against the rendered 30 s. A docker shim answers only `image inspect`.
mkdir -p "$work_dir/bin"
cat >"$work_dir/bin/docker" <<EOF
#!/usr/bin/env bash
if [ "\$1" = "image" ] && [ "\$2" = "inspect" ] && [ -n "\${FAKE_INSPECT:-}" ]; then
  cat "\$FAKE_INSPECT"
  exit 0
fi
if [ "\$1" = "compose" ] && [ "\$2" = "version" ] && [ -n "\${FAKE_COMPOSE_FAIL:-}" ]; then
  printf '[FAIL] docker compose: shimmed version query failure\n' >&2
  exit 1
fi
if [ "\$1" = "compose" ] && [ "\$2" = "version" ] && [ -n "\${FAKE_COMPOSE_VERSION:-}" ]; then
  printf '%s\n' "\$FAKE_COMPOSE_VERSION"
  exit 0
fi
exec "$real_docker" "\$@"
EOF
chmod 755 "$work_dir/bin/docker"

# The floor gate fires before any render, so the version shim needs no legacy
# binary and no image.
expect_env_result "an older Compose is refused before rendering" 1 \
  "older than the required 2.24" "PATH=$work_dir/bin:$PATH" "FAKE_COMPOSE_VERSION=2.23.0"

# A failed version query is an unavailable Compose, not an old one.
expect_env_result "an unavailable Compose is reported, not guessed" 1 \
  "docker compose is not available" "PATH=$work_dir/bin:$PATH" "FAKE_COMPOSE_FAIL=1"

healthcheck_probe='["CMD","/usr/local/bin/privacyidea_healthcheck.sh"]'
make_inspect() {
  local interval_ns="$1"
  local file="$2"

  python3 - "$interval_ns" "$file" "$healthcheck_probe" <<'PY'
import json
import sys

interval = int(sys.argv[1])
with open(sys.argv[2], "w") as handle:
    json.dump([{"Config": {"Healthcheck": {
        "Test": json.loads(sys.argv[3]),
        "Interval": interval,
        "Timeout": 5000000000,
        "StartPeriod": 30000000000,
        "Retries": 3,
    }}}], handle)
PY
}

make_inspect 30000000000 "$work_dir/exact.json"
expect_env_result "exact image durations pass" 0 "" \
  "PATH=$work_dir/bin:$PATH" "FAKE_INSPECT=$work_dir/exact.json" IMAGE=fake:exact

make_inspect 30500000000 "$work_dir/fractional.json"
expect_env_result "a fractional image interval is refused" 1 "HEALTHCHECK metadata does not match" \
  "PATH=$work_dir/bin:$PATH" "FAKE_INSPECT=$work_dir/fractional.json" IMAGE=fake:fractional

printf '%s assertions passed, %s failed\n' "$passed" "$failed"
if [ "$failed" -ne 0 ]; then
  exit 1
fi
