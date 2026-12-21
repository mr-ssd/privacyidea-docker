#!/usr/bin/env bash
#
# Regression check for the compose secret contract, declared in
# openspec/config.yaml as `checks: compose-secrets` and run by pull-request CI.
#
# Every operator-facing compose file is rendered with a scrubbed environment and
# must deliver each secret as a file-backed compose secret referenced through a
# `*_FILE` variable: no credential key, no URI override, no environment-based
# secret source, no unrelated grant, no renamed mount target and no database
# port published beyond loopback. The dev generation path is then exercised in a
# throwaway copy, including its lock protocol and cleanup.
#
# Requires Docker Compose 2.24 or newer: the proxy in the root file declares the
# optional `env_file` long form, which 2.19 and 2.23 reject at load with
# `services.caddy.env_file.0 must be a string` (measured at exit 15), and
# `config --format json` arrived in 2.19. 2.24 omits the implicit secret `target`
# that later releases render, so an absent target is read as `/run/secrets/<source>`
# and the same assertions pass on both. Rendering does not open the secret
# files, and the generation cases run only in a temporary copy, so the
# repository never gains a secret file.
#
# Output names the compose file, the service or key and the failed assertion,
# the expected form or render status. It never prints a rendered value, a
# rendered secret path or raw renderer output.
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# The exact refusal diagnostics the contract requires. The lock refusal names the
# path only; a creation failure names no manual removal; an unmarked staging
# directory is refused as not owned.
lock_held_refusal="[ERROR] another run holds secrets/.lock. Refusing to change any file. If no run is active, remove it by hand: rm -rf secrets/.lock"
lock_create_refusal="[ERROR] could not create secrets/.lock. Refusing to change any file."
staging_unowned_refusal="[ERROR] secrets/.make is not owned by make secrets. Refusing to change any file."

# Run a command under a wall-clock bound without depending on GNU timeout, so a
# regression that blocks on a non-regular marker fails the check instead of
# hanging it. The command runs in its own process group through bash job control,
# the helper itself enforces the bound by polling, and on expiry it signals that
# whole group, so a blocked recipe that has spawned a child leaves no descendant
# running. No separate watchdog process exists, so no wait can outlive the bound: a
# stopped, re-stopped or self-resumed command is still terminated when it expires.
run_bounded() {
  local limit="$1"
  shift
  local pid rc had_monitor=0 ticks i=0

  case "$-" in
    *m*) had_monitor=1 ;;
  esac
  ticks=$((limit * 20))
  set -m
  "$@" &
  pid=$!
  # The command's own process group is fixed at the fork, so the caller's monitor
  # mode is restored immediately: a group killed by the bound is then not announced
  # on the check's stderr.
  [ "$had_monitor" -eq 1 ] || set +m
  while [ "$i" -lt "$ticks" ] && kill -0 "$pid" 2>/dev/null; do
    sleep 0.05
    i=$((i + 1))
  done
  if kill -0 -"$pid" 2>/dev/null; then
    kill -9 -"$pid" 2>/dev/null
  fi
  wait "$pid" 2>/dev/null
  rc=$?
  return "$rc"
}

passed=0
failed=0
work_dir="$(mktemp -d)"
trap 'rm -rf "$work_dir"' EXIT

fail() {
  printf '[FAIL] %s\n' "$*" >&2
  failed=$((failed + 1))
}

pass() {
  passed=$((passed + 1))
}

sorted_words() {
  tr ' ' '\n' | sed '/^$/d' | sort | tr '\n' ' ' | sed 's/ $//'
}

# Portable mode query: GNU stat first, BSD/macOS stat as the fallback.
mode_of() {
  local mode
  if mode=$(stat -c %a "$1" 2>/dev/null); then
    printf '%s' "$mode"
    return 0
  fi
  stat -f %Lp "$1"
}

# A lock may only be called empty when its enumeration succeeded and returned no
# entry. The listing is preserved as bytes in a per-call scratch file rather than
# through command substitution, which would strip a trailing-newline entry to
# nothing, and never in a path shared between calls. Prints the refusal diagnostic
# and returns non-zero otherwise. The message names what was observed and never a
# secret value.
assert_lock_empty() {
  local dir="$1"
  local listing_file

  if ! listing_file="$(mktemp "$work_dir/lock-listing.XXXXXX")"; then
    printf 'the lock could not be enumerated, so its contents are unobserved'
    return 1
  fi
  if ! ls -A "$dir" >"$listing_file" 2>/dev/null; then
    rm -f "$listing_file"
    printf 'the lock could not be enumerated, so its contents are unobserved'
    return 1
  fi
  if [ -s "$listing_file" ]; then
    rm -f "$listing_file"
    printf 'a refused contender wrote inside the empty lock'
    return 1
  fi
  rm -f "$listing_file"
  return 0
}

compose_supports_json() {
  local version="$1"
  local major minor
  major="${version%%.*}"
  minor="${version#*.}"
  minor="${minor%%.*}"
  if [[ ! "$major" =~ ^[0-9]+$ || ! "$minor" =~ ^[0-9]+$ ]]; then
    return 1
  fi
  if [ "$major" -gt 2 ]; then
    return 0
  fi
  if [ "$major" -eq 2 ] && [ "$minor" -ge 24 ]; then
    return 0
  fi
  return 1
}

render() {
  local file="$1"
  local output="$2"
  local status=0

  ( cd "$repo_root" && env -i PATH="$PATH" docker compose --env-file /dev/null -f "$file" config --format json ) >"$output" 2>"$output.stderr" || status=$?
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

# The scheduler service lives behind the opt-in `cron` profile, so the
# profile-less render never contains it. Render the same file with the profile
# and run the same checks against that document.
render_profile() {
  local file="$1"
  local output="$2"
  local status=0

  ( cd "$repo_root" && env -i PATH="$PATH" docker compose --env-file /dev/null --profile cron -f "$file" config --format json ) >"$output" 2>"$output.stderr" || status=$?
  if [ "$status" -ne 0 ]; then
    fail "$file: rendering with the cron profile failed with status $status"
    return 1
  fi
  if ! jq -e . "$output" >/dev/null 2>&1; then
    fail "$file: rendering with the cron profile did not produce JSON"
    return 1
  fi
  pass
  return 0
}

# Compare a rendered set against the literal expectation. Only the expected
# form is printed; the observed values stay out of the diagnostic.
expect_names() {
  local file="$1"
  local subject="$2"
  local actual="$3"
  local expected="$4"

  if [ "$(printf '%s' "$actual" | sorted_words)" != "$(printf '%s' "$expected" | sorted_words)" ]; then
    fail "$file: $subject does not match the expected set '$(printf '%s' "$expected" | sorted_words)'"
    return 1
  fi
  pass
  return 0
}

expect_env_path() {
  local file="$1"
  local rendered="$2"
  local service="$3"
  local key="$4"
  local expected="$5"

  # Compared inside jq: a shell capture strips trailing line feeds and would
  # accept a value that differs from the expected one only by them.
  if ! jq -e --arg svc "$service" --arg key "$key" --arg expected "$expected" \
    '(.services[$svc].environment // {}) | has($key) and .[$key] == $expected' \
    "$rendered" >/dev/null 2>&1; then
    fail "$file: service '$service' variable '$key' should be '$expected', got a different value"
    return 1
  fi
  pass
  return 0
}

check_secret_files() {
  local file="$1"
  local rendered="$2"
  local id source base parent

  for id in $(jq -r '.secrets // {} | keys | join(" ")' "$rendered"); do
    source="$(jq -r --arg id "$id" '.secrets[$id].file // empty' "$rendered")"
    if [ -z "$source" ]; then
      fail "$file: secret '$id' has no file source"
      continue
    fi
    base="${source##*/}"
    parent="${source%/*}"
    parent="${parent##*/}"
    if [ "$base" != "$id" ]; then
      fail "$file: secret '$id' does not come from a file named '$id' under secrets/"
      continue
    fi
    if [ "$parent" != "secrets" ]; then
      fail "$file: secret '$id' does not come from a 'secrets/' directory"
      continue
    fi
    pass
  done

  if [ "$(jq -r '[.secrets // {} | to_entries[] | select(.value.file == null) | .key] | join(" ")' "$rendered")" != "" ]; then
    fail "$file: a secret is not delivered from a file"
  else
    pass
  fi
}

# Compare one grant's rendered target. Compose renders the implicit default
# target explicitly from 2.26 on; 2.24 omits the key for the same grant, so an
# absent `target` key means `/run/secrets/<source>` and is accepted, while a
# present null, empty, non-string or different target is a failure
# to fall back to the default path.
expect_grant_target() {
  local file="$1"
  local rendered="$2"
  local service="$3"
  local source="$4"

  if ! jq -e --arg svc "$service" --arg src "$source" --arg expected "/run/secrets/$source" '
    [.services[$svc].secrets[]? | select(.source == $src)] as $grants
    | ($grants | length) == 1
      and (
        (($grants[0] | has("target")) | not)
        or (($grants[0].target | type) == "string" and $grants[0].target == $expected)
      )
  ' "$rendered" >/dev/null 2>&1; then
    fail "$file: service '$service' grant '$source' does not mount at '/run/secrets/$source'"
    return 1
  fi
  pass
  return 0
}

check_grants() {
  local file="$1"
  local rendered="$2"
  local expected_grants="$3"
  local service expected actual pair source

  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    expected=""
    for pair in $expected_grants; do
      if [ "${pair%%=*}" = "$service" ]; then
        expected="$(printf '%s' "${pair#*=}" | tr ',' ' ')"
      fi
    done
    actual="$(jq -r --arg svc "$service" '[.services[$svc].secrets[]?.source] | join(" ")' "$rendered")"
    if ! expect_names "$file" "service '$service' secret grants" "$actual" "$expected"; then
      continue
    fi
    for source in $expected; do
      expect_grant_target "$file" "$rendered" "$service" "$source" || continue
    done
    if ! jq -e --arg svc "$service" \
      '([.services[$svc].secrets[]? | "/run/secrets/" + .source] | sort) == ([.services[$svc].environment // {} | to_entries[] | select(.value | type == "string" and startswith("/run/secrets/")) | .value] | sort)' \
      "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' mounts a different set of secret targets than its variables reference"
    else
      pass
    fi
  done
}

check_no_direct_credentials() {
  local file="$1"
  local rendered="$2"
  local forbidden

  forbidden='^(PI_SECRET_KEY|PI_PEPPER|PI_DB_PASSWORD|PI_ADMIN_PASSWORD|PI_DB_ROOT_PASSWORD|MARIADB_ROOT_PASSWORD|MARIADB_PASSWORD|WORDPRESS_DB_PASSWORD|POSTGRES_PASSWORD|WP_DB_ROOT_PASSWORD|WP_DB_PASSWORD|SQLALCHEMY_DATABASE_URI)$'
  if [ -n "$(jq -r --arg re "$forbidden" '[.services | to_entries[] | .key as $svc | .value.environment // {} | to_entries[] | select(.key | test($re)) | "\($svc):\(.key)"] | unique | join(" ")' "$rendered")" ]; then
    fail "$file: direct credential variable(s) present: $(jq -r --arg re "$forbidden" '[.services | to_entries[] | .key as $svc | .value.environment // {} | to_entries[] | select(.key | test($re)) | "\($svc):\(.key)"] | unique | join(" ")' "$rendered")"
  else
    pass
  fi

  local unexpected
  unexpected=$(jq -r --arg file "$file" '
    .services | to_entries[] | .key as $service | .value.environment // {} | to_entries[]
    | select(.value == null)
    | select(($file | startswith("docker-compose.yml")) and $service == "pi"
        and (.key | test("^PI_CRON_AUDIT_(ROTATE|HOUR|INTERVAL|AGE|HIGHWATERMARK|LOWWATERMARK|CHUNKSIZE)$")) | not)
    | "\($service):\(.key)"' "$rendered")
  if [ -n "$unexpected" ]; then
    fail "$file: unexpected caller-sourced environment keys: $unexpected"
  else
    pass
  fi
}

check_loopback_ports() {
  local file="$1"
  local rendered="$2"
  local service
  local published

  for service in pi-db wp-db postgresql; do
    published="$(jq -r --arg svc "$service" '.services[$svc] // empty | .ports[]? | .published' "$rendered")"
    if [ -n "$published" ]; then
      if [ "$(jq -r --arg svc "$service" '[.services[$svc].ports[]? | select((.host_ip // "") != "127.0.0.1")] | length' "$rendered")" != "0" ]; then
        fail "$file: service '$service' publishes a database port outside loopback"
        continue
      fi
    fi
    pass
  done
}

check_stack() {
  local file="$1"
  local rendered="$2"
  local file_secrets="$3"
  local grants="$4"
  local env_pairs="$5"
  local pair service rest key expected

  expect_names "$file" "top-level secrets" "$(jq -r '.secrets // {} | keys | join(" ")' "$rendered")" "$file_secrets"
  check_secret_files "$file" "$rendered"
  check_grants "$file" "$rendered" "$grants"
  check_no_direct_credentials "$file" "$rendered"
  check_loopback_ports "$file" "$rendered"

  for pair in $env_pairs; do
    service="${pair%%:*}"
    rest="${pair#*:}"
    key="${rest%%=*}"
    expected="${rest#*=}"
    expect_env_path "$file" "$rendered" "$service" "$key" "$expected"
  done
}

# Negative cases for the diagnostics themselves: a failure caused by an inline
# value, a renamed mount target or a whitespace-containing target must name the
# file, service or key and the expected form, and must never echo the value or
# any part of the rendered target.
# Run one expectation helper in a subshell and require exactly one diagnostic
# line, the safe file/service/key message. The helper's counters stay isolated,
# and a diagnostic that echoed the observed value would add a line and fail.
expect_exact_failure() {
  local subject="$1"
  local expected="$2"
  shift 2
  local err="$work_dir/diagnostics/last.err"
  local out="$work_dir/diagnostics/last.out"

  if ( "$@" ) >"$out" 2>"$err"; then
    fail "diagnostics: $subject was accepted"
    return
  fi
  if [ -s "$out" ]; then
    fail "diagnostics: $subject wrote to stdout instead of only the safe diagnostic"
    return
  fi
  if [ "$(wc -l <"$err")" -ne 1 ] || [ "$(cat "$err")" != "[FAIL] $expected" ]; then
    fail "diagnostics: $subject did not produce exactly the expected file/service/key diagnostic"
    return
  fi
  pass
}

# Negative cases for the diagnostics themselves: a failure caused by an inline
# value, a renamed mount target, a whitespace-containing target, a grant with no
# rendered target or a rendered reference that ends in a line feed must name the
# file, service or key and the expected form, in exactly one line, and must never
# echo the value or any part of the rendered target.
check_diagnostics() {
  local tmp="$work_dir/diagnostics"
  local marker="cst-synthetic-marker-51f0c8"
  local file="$tmp/docker-compose.yml"
  local rendered="$tmp/rendered.json"
  local output
  local grant_diagnostic

  rm -rf "$tmp"
  mkdir -p "$tmp/secrets"

  sed "s|      - PI_ADMIN_PASSWORD_FILE=/run/secrets/pi_admin_password|      - PI_ADMIN_PASSWORD_FILE=/run/secrets/pi_admin_password\n      - PI_ADMIN_PASSWORD=$marker|" \
    "$repo_root/docker-compose.yml" >"$file"
  if ! render "$file" "$rendered"; then
    fail "diagnostics: the synthetic inline-value compose file did not render"
    return
  fi
  output="$( ( check_no_direct_credentials "$file" "$rendered" ) 2>&1 )"
  if printf '%s' "$output" | grep -q "$marker"; then
    fail "diagnostics: a failure printed a synthetic secret value"
  elif ! printf '%s' "$output" | grep -q "PI_ADMIN_PASSWORD"; then
    fail "diagnostics: an inline credential failure did not name the key"
  else
    pass
  fi

  grant_diagnostic="$file: service 'pi-init' grant 'pi_admin_password' does not mount at '/run/secrets/pi_admin_password'"

  sed "s|      - pi_admin_password$|      - source: pi_admin_password\n        target: renamed_admin_password|" \
    "$repo_root/docker-compose.yml" >"$file"
  if ! render "$file" "$rendered"; then
    fail "diagnostics: the renamed-target compose file did not render"
    return
  fi
  expect_exact_failure "a renamed mount target" "$grant_diagnostic" \
    expect_grant_target "$file" "$rendered" pi-init pi_admin_password

  sed "s|      - pi_admin_password$|      - source: pi_admin_password\n        target: 'SYNTHETIC-MARKER suffix'|" \
    "$repo_root/docker-compose.yml" >"$file"
  if ! render "$file" "$rendered"; then
    fail "diagnostics: the whitespace-target compose file did not render"
    return
  fi
  expect_exact_failure "a whitespace-containing target" "$grant_diagnostic" \
    expect_grant_target "$file" "$rendered" pi-init pi_admin_password

  # A grant target whose only defect is a trailing line feed: the exact jq
  # comparison must reject it, and the diagnostic must not echo the line feed.
  sed "s|      - pi_admin_password\$|      - source: pi_admin_password\n        target: \"/run/secrets/pi_admin_password\\\\n\"|" \
    "$repo_root/docker-compose.yml" >"$file"
  if ! render "$file" "$rendered"; then
    fail "diagnostics: the line-feed-target compose file did not render"
    return
  fi
  expect_exact_failure "a grant target ending in a line feed" "$grant_diagnostic" \
    expect_grant_target "$file" "$rendered" pi-init pi_admin_password

  # The same defect on a *_FILE value.
  sed "s|      - PI_PEPPER_FILE=/run/secrets/pi_pepper\$|      - \"PI_PEPPER_FILE=/run/secrets/pi_pepper\\\\n\"|" \
    "$repo_root/docker-compose.yml" >"$file"
  if ! render "$file" "$rendered"; then
    fail "diagnostics: the line-feed-value compose file did not render"
    return
  fi
  expect_exact_failure "a secret file variable ending in a line feed" \
    "$file: service 'pi' variable 'PI_PEPPER_FILE' should be '/run/secrets/pi_pepper', got a different value" \
    expect_env_path "$file" "$rendered" pi PI_PEPPER_FILE /run/secrets/pi_pepper

  # An absent target is the documented default. Compose 2.24 omits the key for
  # the same grant 2.26 renders as '/run/secrets/<source>', so it passes; a
  # non-string target is still a failure.
  printf '%s\n' '{"services":{"pi":{"secrets":[{"source":"pi_admin_password"}],"environment":{}}}}' >"$tmp/absent.json"
  if ( expect_grant_target "$tmp/absent.json" "$tmp/absent.json" pi pi_admin_password ) \
      >"$tmp/absent.out" 2>"$tmp/absent.err"; then
    pass
  else
    fail "an absent rendered target was rejected instead of treated as '/run/secrets/pi_admin_password'"
  fi

  printf '%s\n' '{"services":{"pi":{"secrets":[{"source":"pi_admin_password","target":null}],"environment":{}}}}' >"$tmp/null.json"
  expect_exact_failure "a grant with a null rendered target" \
    "$tmp/null.json: service 'pi' grant 'pi_admin_password' does not mount at '/run/secrets/pi_admin_password'" \
    expect_grant_target "$tmp/null.json" "$tmp/null.json" pi pi_admin_password

  printf '%s\n' '{"services":{"pi":{"secrets":[{"source":"pi_admin_password","target":12}],"environment":{}}}}' >"$tmp/nonstring.json"
  expect_exact_failure "a grant with a non-string rendered target" \
    "$tmp/nonstring.json: service 'pi' grant 'pi_admin_password' does not mount at '/run/secrets/pi_admin_password'" \
    expect_grant_target "$tmp/nonstring.json" "$tmp/nonstring.json" pi pi_admin_password
}

# Poll for the bounded command's process group to disappear. The group id is the
# only identity used, so every member the command started is observed, recorded or
# not, and no numeric PID is ever signalled.
bounded_group_gone() {
  local pgid="$1"
  local i=0

  while kill -0 -"$pgid" 2>/dev/null; do
    [ "$i" -lt 100 ] || return 1
    sleep 0.05
    i=$((i + 1))
  done
  return 0
}

# Terminate what is left of the bounded command's process group. The group id is
# verified immediately before the single group signal, and no recorded PID is ever
# signalled on its own, so a numeric pid that may have been reused cannot receive
# the signal.
reap_bounded_group() {
  local pgid="$1"
  local i=0

  kill -0 -"$pgid" 2>/dev/null || return 0
  kill -9 -"$pgid" 2>/dev/null
  while kill -0 -"$pgid" 2>/dev/null && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  kill -0 -"$pgid" 2>/dev/null && return 1
  return 0
}

# Remove what is left of a bounded-command fixture. When the command led its own
# group, the group id is the only identity signalled; the recorded-PID fallback is
# reached only when the helper failed to give the command its own group, which no
# passing path allows.
cleanup_bounded_fixture() {
  local top_pid="$1"
  local child_pid="$2"
  local leader="$3"

  if [ "$leader" = "yes" ]; then
    reap_bounded_group "$top_pid"
    return
  fi
  if kill -0 "$top_pid" 2>/dev/null; then
    kill -9 "$top_pid" 2>/dev/null
  fi
  if kill -0 "$child_pid" 2>/dev/null; then
    kill -9 "$child_pid" 2>/dev/null
  fi
}

# Report one bounded-command case: the helper must have run the command in its own
# process group, must fail, must not return before the bound expires, and must
# leave nothing of that group running. A status-only check would pass vacuously,
# because a stopped job also returns non-zero (147), and a group probe alone would
# pass vacuously if the command never led its own group. Every diagnostic runs the
# same cleanup first, so a timing failure never leaves the fixture behind.
expect_bounded_timeout() {
  local label="$1"
  local limit="$2"
  local rc="$3"
  local elapsed="$4"
  local prefix="$5"
  local top_pid child_pid leader problem=""

  top_pid="$(cat "$prefix-top.pid" 2>/dev/null || true)"
  child_pid="$(cat "$prefix-child.pid" 2>/dev/null || true)"
  leader="$(cat "$prefix-leader" 2>/dev/null || true)"

  if [ -z "$top_pid" ] || [ -z "$child_pid" ]; then
    fail "run_bounded: $label did not record its process tree, so the timeout case is unobserved"
    return
  elif [ "$leader" != "yes" ]; then
    problem="$label did not run in its own process group, so the group bound is unobserved"
  elif [ "$rc" -eq 0 ]; then
    problem="$label returned success instead of being timed out"
  elif [ "$elapsed" -lt "$limit" ]; then
    problem="$label returned after ${elapsed}s, before the ${limit}s bound expired"
  elif ! bounded_group_gone "$top_pid"; then
    problem="the timeout left the bounded process group $top_pid alive after $label"
  fi

  if [ -z "$problem" ]; then
    pass
    return
  fi
  cleanup_bounded_fixture "$top_pid" "$child_pid" "$leader"
  fail "run_bounded: $problem"
}

# The helper's timeout bounds the whole process tree, not only the shell it
# started: a command that blocks, that stops itself, or that stops and resumes
# itself must not return before the bound expires or leave a member of its group
# running, and the check must still run its later cases afterwards.
check_bounded_timeout() {
  local work="$1"
  local top_pid child_pid rc start elapsed i resumed_job

  # A blocked command that spawned a child: the fixture blocks by waiting for the
  # recorded child, so the group holds exactly the two processes observed here. It
  # records whether it leads its own process group, because the group probe below is
  # meaningless without that.
  rm -f "$work/bounded-top.pid" "$work/bounded-child.pid" "$work/bounded-leader"
  start=$SECONDS
  run_bounded 2 sh -c 'echo $$ >"$1"; if kill -0 -$$ 2>/dev/null; then echo yes >"$3"; else echo no >"$3"; fi; sleep 60 & echo $! >"$2"; wait' \
    sh "$work/bounded-top.pid" "$work/bounded-child.pid" "$work/bounded-leader" >/dev/null 2>&1
  rc=$?
  elapsed=$((SECONDS - start))
  expect_bounded_timeout "a blocked command" 2 "$rc" "$elapsed" "$work/bounded"

  # A command that stops itself: the bound must stay in force instead of returning
  # early with the group still stopped.
  rm -f "$work/stopped-top.pid" "$work/stopped-child.pid" "$work/stopped-leader"
  start=$SECONDS
  run_bounded 2 sh -c 'echo $$ >"$1"; if kill -0 -$$ 2>/dev/null; then echo yes >"$3"; else echo no >"$3"; fi; sleep 60 & echo $! >"$2"; kill -STOP $$; wait' \
    sh "$work/stopped-top.pid" "$work/stopped-child.pid" "$work/stopped-leader" >/dev/null 2>&1
  rc=$?
  elapsed=$((SECONDS - start))
  expect_bounded_timeout "a stopped command" 2 "$rc" "$elapsed" "$work/stopped"

  # A command that stops itself and is resumed immediately must still be bounded:
  # the helper polls the group and terminates it when the bound expires, instead of
  # waiting on a job whose state can change under it. The case is polled from the
  # outside, so a regression that reintroduces a blocking wait fails here instead of
  # hanging the check.
  rm -f "$work/resumed-top.pid" "$work/resumed-child.pid" "$work/resumed-leader" "$work/resumed.result"
  (
    start=$SECONDS
    run_bounded 2 sh -c 'echo $$ >"$1"; if kill -0 -$$ 2>/dev/null; then echo yes >"$3"; else echo no >"$3"; fi; sleep 60 & echo $! >"$2";
      ( while :; do kill -CONT $$ 2>/dev/null || exit 0; done ) &
      kill -STOP $$; wait' \
      sh "$work/resumed-top.pid" "$work/resumed-child.pid" "$work/resumed-leader" >/dev/null 2>&1
    rc=$?
    printf '%s %s' "$rc" "$((SECONDS - start))" >"$work/resumed.result"
  ) &
  resumed_job=$!
  i=0
  while [ ! -e "$work/resumed.result" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  if [ ! -e "$work/resumed.result" ]; then
    fail "run_bounded: a stopped and self-resumed command blocked past the bound"
    kill -9 "$resumed_job" 2>/dev/null
    wait "$resumed_job" 2>/dev/null
    top_pid="$(cat "$work/resumed-top.pid" 2>/dev/null || true)"
    child_pid="$(cat "$work/resumed-child.pid" 2>/dev/null || true)"
    if [ -n "$top_pid" ] && [ -n "$child_pid" ]; then
      cleanup_bounded_fixture "$top_pid" "$child_pid" "$(cat "$work/resumed-leader" 2>/dev/null || true)"
    fi
  else
    read -r rc elapsed <"$work/resumed.result"
    expect_bounded_timeout "a stopped and self-resumed command" 2 "$rc" "$elapsed" "$work/resumed"
  fi

  if run_bounded 20 sh -c 'exit 0' >/dev/null 2>&1; then
    pass
  else
    fail "run_bounded: a command that ended within the bound was reported as timed out"
  fi
}

# Generation and cleanup cases, including the single-lock rule: a live or
# dead-PID lock is refused by both targets and left untouched, manual removal
# lets the next run proceed, no recovery directory is created, and cleanup
# removes exactly the seven files plus its own staging and lock temporaries.
check_generation() {
  local work="$1"
  local snapshot="$2"
  local dir="$work/secrets"
  local id recipe unchanged remaining real_mkdir lock_problem real_ls entry_job i

  mkdir -p "$snapshot"

  if ! ( cd "$work" && make --no-print-directory -s secrets ) >/dev/null 2>&1; then
    fail "make secrets: first run failed"
    return
  fi

  if [ "$(mode_of "$dir")" != "700" ]; then
    fail "make secrets: secrets directory mode is not 700"
  else
    pass
  fi

  for id in pi_db_root_password pi_db_password pi_secret_key pi_pepper pi_admin_password wp_db_root_password wp_db_password; do
    if [ ! -f "$dir/$id" ]; then
      fail "make secrets: '$id' was not created"
      continue
    fi
    if ! grep -Eqx '[0-9a-f]{64}' "$dir/$id"; then
      fail "make secrets: '$id' is not 64 lowercase hex characters"
    else
      pass
    fi
    if [ "$(mode_of "$dir/$id")" != "644" ]; then
      fail "make secrets: '$id' mode is not 644"
    else
      pass
    fi
    cp -p "$dir/$id" "$snapshot/$id"
  done

  if ! ( cd "$work" && make --no-print-directory -s secrets ) >/dev/null 2>&1; then
    fail "make secrets: re-run failed"
    return
  fi
  for id in pi_db_root_password pi_db_password pi_secret_key pi_pepper pi_admin_password wp_db_root_password wp_db_password; do
    if ! cmp -s "$snapshot/$id" "$dir/$id"; then
      fail "make secrets: re-run changed '$id'"
    elif [ "$(mode_of "$dir/$id")" != "$(mode_of "$snapshot/$id")" ]; then
      fail "make secrets: re-run changed the mode of '$id'"
    else
      pass
    fi
  done

  : >"$dir/pi_pepper"
  if ! ( cd "$work" && make --no-print-directory -s secrets ) >/dev/null 2>&1; then
    fail "make secrets: re-run over an empty file failed"
  elif ! grep -Eqx '[0-9a-f]{64}' "$dir/pi_pepper"; then
    fail "make secrets: an empty file was not regenerated"
  else
    pass
  fi

  rm -rf "$snapshot"
  mkdir -p "$snapshot"
  for id in pi_db_root_password pi_db_password pi_secret_key pi_pepper pi_admin_password wp_db_root_password wp_db_password; do
    cp -p "$dir/$id" "$snapshot/$id"
  done

  for recipe in secrets cleanup-secrets; do
    mkdir "$dir/.lock"
    printf '%s\n' "$$" >"$dir/.lock/pid"
    if ( cd "$work" && make --no-print-directory -s "$recipe" ) >"$work/lock-live.log" 2>&1; then
      fail "make $recipe: a live lock was not refused"
    elif ! grep -qxF "$lock_held_refusal" "$work/lock-live.log"; then
      fail "make $recipe: the live-lock refusal is not the exact path-only diagnostic"
    elif [ ! -f "$dir/.lock/pid" ] || [ "$(cat "$dir/.lock/pid")" != "$$" ]; then
      fail "make $recipe: a refused contender changed the live lock"
    else
      unchanged=1
      for id in pi_db_root_password pi_db_password pi_secret_key pi_pepper pi_admin_password wp_db_root_password wp_db_password; do
        cmp -s "$snapshot/$id" "$dir/$id" || unchanged=0
      done
      if [ "$unchanged" != "1" ]; then
        fail "make $recipe: a refused contender changed a secret file"
      else
        pass
      fi
    fi
    rm -rf "$dir/.lock"
  done

  for recipe in secrets cleanup-secrets; do
    mkdir "$dir/.lock"
    printf '%s\n' "999999" >"$dir/.lock/pid"
    if ( cd "$work" && make --no-print-directory -s "$recipe" ) >"$work/lock-dead.log" 2>&1; then
      fail "make $recipe: a dead-PID lock was recovered automatically"
    elif ! grep -qxF "$lock_held_refusal" "$work/lock-dead.log"; then
      fail "make $recipe: the dead-PID refusal is not the exact path-only diagnostic"
    elif [ ! -f "$dir/.lock/pid" ] || [ "$(cat "$dir/.lock/pid")" != "999999" ]; then
      fail "make $recipe: a refused contender changed the dead-PID lock"
    else
      unchanged=1
      for id in pi_db_root_password pi_db_password pi_secret_key pi_pepper pi_admin_password wp_db_root_password wp_db_password; do
        cmp -s "$snapshot/$id" "$dir/$id" || unchanged=0
      done
      if [ "$unchanged" != "1" ]; then
        fail "make $recipe: a refused contender changed a secret file"
      else
        pass
      fi
    fi
    rm -rf "$dir/.lock"
  done

  # The refusal is chosen from the acquisition result, not from a later path
  # check: a lock released between the failed creation and the refusal is still
  # reported as a held lock, never as a creation error.
  mkdir -p "$work/shims"
  cat >"$work/shims/mkdir" <<'SHIM'
#!/usr/bin/env bash
last="${!#}"
if [ "${last##*/}" = ".lock" ]; then
  error="$("$CONTEND_REAL_MKDIR" "$@" 2>&1)"
  status=$?
  if [ "$status" -ne 0 ]; then
    rm -rf "$last"
    printf '%s\n' "$error" >&2
    exit "$status"
  fi
  exit 0
fi
exec "$CONTEND_REAL_MKDIR" "$@"
SHIM
  chmod +x "$work/shims/mkdir"
  real_mkdir="$(command -v mkdir)"
  mkdir "$dir/.lock"
  printf '%s\n' "999999" >"$dir/.lock/pid"
  if ( cd "$work" && PATH="$work/shims:$PATH" CONTEND_REAL_MKDIR="$real_mkdir" \
      make --no-print-directory -s secrets ) >"$work/lock-released.log" 2>&1; then
    fail "make secrets: a lock released before the refusal was reported as a creation error"
  elif ! grep -qxF "$lock_held_refusal" "$work/lock-released.log"; then
    fail "make secrets: a released lock was not reported with the exact path-only refusal"
  else
    pass
  fi
  rm -rf "$dir/.lock"

  # Interrupted acquisition: the lock exists without an owner PID. Both targets
  # must refuse it with the same path-only diagnostic, write nothing inside it and
  # leave the secrets alone; the operator's removal lets the next run proceed.
  for recipe in secrets cleanup-secrets; do
    mkdir "$dir/.lock"
    if ( cd "$work" && make --no-print-directory -s "$recipe" ) >"$work/lock-empty.log" 2>&1; then
      fail "make $recipe: an empty lock was not refused"
    elif ! grep -qxF "$lock_held_refusal" "$work/lock-empty.log"; then
      fail "make $recipe: the empty-lock refusal is not the exact path-only diagnostic"
    elif [ ! -d "$dir/.lock" ] || [ -L "$dir/.lock" ]; then
      fail "make $recipe: the empty lock disappeared instead of being left in place"
    elif ! lock_problem="$(assert_lock_empty "$dir/.lock")"; then
      fail "make $recipe: $lock_problem"
    else
      unchanged=1
      for id in pi_db_root_password pi_db_password pi_secret_key pi_pepper pi_admin_password wp_db_root_password wp_db_password; do
        cmp -s "$snapshot/$id" "$dir/$id" || unchanged=0
      done
      if [ "$unchanged" != "1" ]; then
        fail "make $recipe: a refused contender changed a secret file"
      else
        pass
      fi
    fi
    rm -rf "$dir/.lock"
  done

  # A lock that cannot be enumerated is an unobserved lock, not an empty one. The
  # denial is deterministic: a failing `ls` shimmed on PATH, matching the make and
  # mkdir shims in this file, because a permission mode is ignored by a root run.
  mkdir -p "$work/lock-list-shims" "$work/unlistable/.lock"
  cat >"$work/lock-list-shims/ls" <<'SHIM'
#!/usr/bin/env bash
printf 'ls: cannot open directory: Permission denied\n' >&2
exit 2
SHIM
  chmod +x "$work/lock-list-shims/ls"
  if PATH="$work/lock-list-shims:$PATH" assert_lock_empty "$work/unlistable/.lock" >/dev/null 2>&1; then
    fail "empty-lock assertion: a lock that could not be enumerated was accepted as empty"
  else
    pass
  fi
  if ! assert_lock_empty "$work/unlistable/.lock" >/dev/null 2>&1; then
    fail "empty-lock assertion: a readable lock with no entries was rejected"
  else
    pass
  fi

  # An entry whose name is a newline is exactly the byte sequence a command
  # substitution would strip, so the listing is kept as bytes: the lock must be
  # refused with the written-entry diagnostic instead of accepted as empty.
  mkdir -p "$work/newline-lock/.lock"
  : >"$work/newline-lock/.lock/"$'\n'
  lock_problem="$(assert_lock_empty "$work/newline-lock/.lock" 2>/dev/null || true)"
  if [ "$lock_problem" != "a refused contender wrote inside the empty lock" ]; then
    fail "empty-lock assertion: a lock holding an entry named a newline was not refused as a written entry"
  else
    pass
  fi

  # Two overlapping calls must never share one listing file. The entry call holds
  # its enumeration until the empty call has finished, which is exactly the window
  # in which a shared path would be removed from under it.
  mkdir -p "$work/overlap-shims" "$work/overlap-empty/.lock" "$work/overlap-entry/.lock"
  : >"$work/overlap-entry/.lock/"$'\n'
  real_ls="$(command -v ls)"
  cat >"$work/overlap-shims/ls" <<'SHIM'
#!/usr/bin/env bash
if [ -n "${OVERLAP_ENTERED:-}" ]; then
  : >"$OVERLAP_ENTERED"
  i=0
  while [ ! -e "$OVERLAP_DONE" ] && [ "$i" -lt 200 ]; do
    sleep 0.01
    i=$((i + 1))
  done
fi
exec "$OVERLAP_REAL_LS" "$@"
SHIM
  chmod +x "$work/overlap-shims/ls"
  (
    PATH="$work/overlap-shims:$PATH" OVERLAP_ENTERED="$work/overlap-entered" \
      OVERLAP_DONE="$work/overlap-done" OVERLAP_REAL_LS="$real_ls" \
      assert_lock_empty "$work/overlap-entry/.lock" >/dev/null 2>&1
    printf '%s' "$?" >"$work/overlap-entry.rc"
  ) &
  entry_job=$!
  i=0
  while [ ! -e "$work/overlap-entered" ] && [ "$i" -lt 100 ]; do
    sleep 0.01
    i=$((i + 1))
  done
  if ! assert_lock_empty "$work/overlap-empty/.lock" >/dev/null 2>&1; then
    fail "empty-lock assertion: the readable empty lock failed while a second call overlapped"
  else
    pass
  fi
  : >"$work/overlap-done"
  wait "$entry_job" 2>/dev/null
  if [ "$(cat "$work/overlap-entry.rc" 2>/dev/null)" = "0" ]; then
    fail "empty-lock assertion: an overlapping call accepted a lock holding a newline-named entry"
  else
    pass
  fi

  mkdir "$dir/.lock"
  rm -rf "$dir/.lock"
  if ! ( cd "$work" && make --no-print-directory -s secrets ) >/dev/null 2>&1; then
    fail "make secrets: manual removal of an empty lock did not let the next run proceed"
  elif [ -e "$dir/.lock" ]; then
    fail "make secrets: the lock was not released after a successful run"
  else
    pass
  fi

  if [ -e "$dir/.lock.recover" ]; then
    fail "make secrets: a .lock.recover directory was created"
  else
    pass
  fi

  mkdir "$dir/.lock"
  printf '%s\n' "999999" >"$dir/.lock/pid"
  rm -rf "$dir/.lock"
  if ! ( cd "$work" && make --no-print-directory -s secrets ) >/dev/null 2>&1; then
    fail "make secrets: manual lock removal did not let the next run proceed"
  elif [ -e "$dir/.lock" ]; then
    fail "make secrets: the lock was not released after a successful run"
  else
    pass
  fi

  rm -f "$dir/pi_secret_key"
  ln -s /dev/null "$dir/pi_secret_key"
  if ( cd "$work" && make --no-print-directory -s secrets ) >/dev/null 2>&1; then
    fail "make secrets: a symlink destination was replaced"
  elif [ ! -L "$dir/pi_secret_key" ]; then
    fail "make secrets: a symlink destination is not preserved"
  else
    pass
  fi
  rm -f "$dir/pi_secret_key"

  chmod 755 "$dir"
  if ( cd "$work" && make --no-print-directory -s secrets ) >/dev/null 2>&1; then
    fail "make secrets: a non-private directory was accepted"
  else
    pass
  fi
  chmod 700 "$dir"

  # Operator files whose names collide with the old temporary prefixes, and
  # staging left behind by an interrupted run in the reserved location.
  printf 'operator backup\n' >"$dir/.pi_pepper.operator-backup"
  printf 'operator notes\n' >"$dir/.lock.operator-notes"
  printf 'make notes\n' >"$dir/.make-notes"
  printf 'keep me\n' >"$dir/operator-note"
  if [ "$(cat "$dir/.make/owner" 2>/dev/null)" != "make-owned" ]; then
    fail "make secrets: the reserved staging location carries no ownership marker"
  else
    pass
  fi
  printf 'x' >"$dir/.make/pi_secret_key.ABC123"
  if ! ( cd "$work" && make --no-print-directory -s cleanup-secrets ) >/dev/null 2>&1; then
    fail "make cleanup-secrets: failed"
  else
    remaining="$(find "$dir" -mindepth 1 -maxdepth 1 \
      -not -name operator-note \
      -not -name .pi_pepper.operator-backup \
      -not -name .lock.operator-notes \
      -not -name .make-notes | wc -l)"
    if [ "$remaining" != "0" ]; then
      fail "make cleanup-secrets: $remaining artifact(s) remain under secrets/"
    elif [ -e "$dir/.make" ]; then
      fail "make cleanup-secrets: the reserved staging location was not removed"
    elif [ ! -f "$dir/operator-note" ] || [ "$(cat "$dir/operator-note")" != "keep me" ]; then
      fail "make cleanup-secrets: an unrelated operator file was deleted or changed"
    elif [ ! -f "$dir/.pi_pepper.operator-backup" ] || [ "$(cat "$dir/.pi_pepper.operator-backup")" != "operator backup" ]; then
      fail "make cleanup-secrets: an operator file with a secret-ID prefix was deleted or changed"
    elif [ ! -f "$dir/.lock.operator-notes" ] || [ "$(cat "$dir/.lock.operator-notes")" != "operator notes" ]; then
      fail "make cleanup-secrets: an operator file with a lock-name prefix was deleted or changed"
    elif [ ! -f "$dir/.make-notes" ] || [ "$(cat "$dir/.make-notes")" != "make notes" ]; then
      fail "make cleanup-secrets: an operator file whose name starts with the staging location was deleted or changed"
    else
      pass
    fi
  fi
}

# A symlink or non-directory secret location, or the same at the reserved
# staging location, is refused by both targets before anything is written or
# deleted through it: the link and the files in its target stay unchanged.
check_symlinked_locations() {
  local work="$1"
  local dir="$work/secrets"
  local target="$work/target"
  local recipe log

  rm -rf "$dir" "$target"
  mkdir -p "$target"
  printf 'keep pepper\n' >"$target/pi_pepper"
  printf 'keep db\n' >"$target/pi_db_password"
  ln -s "$target" "$dir"

  for recipe in secrets cleanup-secrets; do
    log="$work/symlink-directory-$recipe.log"
    if ( cd "$work" && make --no-print-directory -s "$recipe" ) >"$log" 2>&1; then
      fail "make $recipe: a symlinked secrets/ was accepted"
    elif ! grep -q 'exists and is not a directory' "$log"; then
      fail "make $recipe: the symlinked secrets/ refusal did not name the directory"
    elif [ ! -L "$dir" ]; then
      fail "make $recipe: the secrets/ symlink was replaced"
    elif [ ! -f "$target/pi_pepper" ] || [ "$(cat "$target/pi_pepper")" != "keep pepper" ]; then
      fail "make $recipe: a file inside a symlinked secrets/ target was changed"
    elif [ ! -f "$target/pi_db_password" ] || [ "$(cat "$target/pi_db_password")" != "keep db" ]; then
      fail "make $recipe: a file inside a symlinked secrets/ target was changed"
    else
      pass
    fi
  done

  rm -f "$dir" "$target/pi_pepper" "$target/pi_db_password"
  mkdir -p "$dir"
  printf 'keep key\n' >"$target/pi_secret_key"
  ln -s "$target" "$dir/.make"

  for recipe in secrets cleanup-secrets; do
    log="$work/symlink-staging-$recipe.log"
    if ( cd "$work" && make --no-print-directory -s "$recipe" ) >"$log" 2>&1; then
      fail "make $recipe: a symlinked secrets/.make was accepted"
    elif ! grep -q 'secrets/.make exists and is not a directory' "$log"; then
      fail "make $recipe: the symlinked secrets/.make refusal did not name it"
    elif [ ! -L "$dir/.make" ]; then
      fail "make $recipe: the secrets/.make symlink was replaced"
    elif [ ! -f "$target/pi_secret_key" ] || [ "$(cat "$target/pi_secret_key")" != "keep key" ]; then
      fail "make $recipe: a file inside a symlinked secrets/.make target was changed"
    else
      pass
    fi
  done
}

# Two contenders on an empty-but-existing secrets/ are released onto the
# acquisition together. `mkdir` and `mv` shims hold the lock creation and any
# staged rename until both contenders have arrived, so the interleaving is
# forced rather than timed, and every rename that reaches the lock path records
# whether its destination holds more than the owner's PID.
# The reserved staging location belongs to make only when it carries the marker
# generation writes when it creates it. A pre-existing operator directory there,
# or a regular file at that path, is refused by both targets and left untouched,
# and no secret file is written or deleted.
check_staging_ownership() {
  local work="$1"
  local dir="$work/secrets"
  local snapshot="$work/snapshot"
  local id recipe unchanged real_mkdir

  mkdir -p "$snapshot"
  if ! ( cd "$work" && make --no-print-directory -s secrets ) >/dev/null 2>&1; then
    fail "make secrets: could not prepare the staging-ownership fixture"
    return
  fi

  rm -rf "$dir/.make"
  mkdir "$dir/.make"
  printf 'keep this operator file\n' >"$dir/.make/operator-sentinel"
  for id in pi_db_root_password pi_db_password pi_secret_key pi_pepper pi_admin_password wp_db_root_password wp_db_password; do
    cp -p "$dir/$id" "$snapshot/$id"
  done

  for recipe in secrets cleanup-secrets; do
    if ( cd "$work" && make --no-print-directory -s "$recipe" ) >"$work/unowned-$recipe.log" 2>&1; then
      fail "make $recipe: an operator directory at secrets/.make was accepted"
    elif ! grep -qxF "$staging_unowned_refusal" "$work/unowned-$recipe.log"; then
      fail "make $recipe: the unowned staging refusal is not the exact diagnostic"
    elif [ ! -f "$dir/.make/operator-sentinel" ] || [ "$(cat "$dir/.make/operator-sentinel")" != "keep this operator file" ]; then
      fail "make $recipe: the operator directory or its contents were changed"
    elif [ -e "$dir/.make/owner" ]; then
      fail "make $recipe: a run claimed an operator directory as make-owned"
    else
      unchanged=1
      for id in pi_db_root_password pi_db_password pi_secret_key pi_pepper pi_admin_password wp_db_root_password wp_db_password; do
        cmp -s "$snapshot/$id" "$dir/$id" || unchanged=0
      done
      if [ "$unchanged" != "1" ]; then
        fail "make $recipe: a refused run changed a secret file"
      else
        pass
      fi
    fi
  done

  rm -rf "$dir/.make"
  printf 'not a directory\n' >"$dir/.make"
  for recipe in secrets cleanup-secrets; do
    if ( cd "$work" && make --no-print-directory -s "$recipe" ) >"$work/regular-$recipe.log" 2>&1; then
      fail "make $recipe: a regular file at secrets/.make was accepted"
    elif ! grep -qxF "[ERROR] secrets/.make exists and is not a directory. Refusing to change any file." "$work/regular-$recipe.log"; then
      fail "make $recipe: the regular-file refusal is not the exact diagnostic"
    elif [ ! -f "$dir/.make" ] || [ "$(cat "$dir/.make")" != "not a directory" ]; then
      fail "make $recipe: the regular file at secrets/.make was changed"
    else
      unchanged=1
      for id in pi_db_root_password pi_db_password pi_secret_key pi_pepper pi_admin_password wp_db_root_password wp_db_password; do
        cmp -s "$snapshot/$id" "$dir/$id" || unchanged=0
      done
      if [ "$unchanged" != "1" ]; then
        fail "make $recipe: a refused run changed a secret file"
      else
        pass
      fi
    fi
  done
  rm -f "$dir/.make"

  # A marker that is not the exact regular file generation writes is not
  # ownership: a symlink, a FIFO (which must not be opened) and malformed bytes
  # are each refused by both targets, leaving the directory and every secret file
  # untouched. Each run is bounded so a regression that reads a FIFO fails here
  # instead of hanging the check.
  printf 'make-owned\n' >"$work/marker-target"
  for variant in symlink fifo missing-newline extra-bytes; do
    rm -rf "$dir/.make"
    mkdir "$dir/.make"
    printf 'keep this operator file\n' >"$dir/.make/operator-sentinel"
    case "$variant" in
      symlink) ln -s "$work/marker-target" "$dir/.make/owner" ;;
      fifo) mkfifo "$dir/.make/owner" ;;
      missing-newline) printf 'make-owned' >"$dir/.make/owner" ;;
      extra-bytes) printf 'make-owned\nextra\n' >"$dir/.make/owner" ;;
    esac
    for recipe in secrets cleanup-secrets; do
      if run_bounded 20 make -C "$work" --no-print-directory -s "$recipe" >"$work/marker-$variant-$recipe.log" 2>&1; then
        fail "make $recipe: a $variant marker at secrets/.make was accepted as ownership"
      elif ! grep -qxF "$staging_unowned_refusal" "$work/marker-$variant-$recipe.log"; then
        fail "make $recipe: the $variant marker refusal is not the exact diagnostic"
      elif [ ! -f "$dir/.make/operator-sentinel" ] || [ "$(cat "$dir/.make/operator-sentinel")" != "keep this operator file" ]; then
        fail "make $recipe: the $variant marker case changed the operator directory"
      else
        unchanged=1
        for id in pi_db_root_password pi_db_password pi_secret_key pi_pepper pi_admin_password wp_db_root_password wp_db_password; do
          cmp -s "$snapshot/$id" "$dir/$id" || unchanged=0
        done
        if [ "$unchanged" != "1" ]; then
          fail "make $recipe: the $variant marker case changed a secret file"
        else
          pass
        fi
      fi
    done
  done
  rm -rf "$dir/.make"

  # A lock that cannot be created while no lock exists is a creation error, not a
  # held lock, and names no manual removal. Only the lock creation is made to fail,
  # so the case does not depend on the runner's identity or privileges.
  mkdir -p "$work/create-shims"
  cat >"$work/create-shims/mkdir" <<'SHIM'
#!/usr/bin/env bash
last="${!#}"
if [ "${last##*/}" = ".lock" ]; then
  printf "mkdir: cannot create directory '%s': Permission denied\n" "$last" >&2
  exit 1
fi
exec "$CONTEND_REAL_MKDIR" "$@"
SHIM
  chmod +x "$work/create-shims/mkdir"
  real_mkdir="$(command -v mkdir)"
  if ( cd "$work" && PATH="$work/create-shims:$PATH" CONTEND_REAL_MKDIR="$real_mkdir" \
      make --no-print-directory -s secrets ) >"$work/lock-create.log" 2>&1; then
    fail "make secrets: an uncreatable lock was accepted"
  elif ! grep -qxF "$lock_create_refusal" "$work/lock-create.log"; then
    fail "make secrets: a lock creation failure is not reported as a creation error"
  elif grep -q 'rm -rf secrets/.lock' "$work/lock-create.log"; then
    fail "make secrets: a lock creation failure names the manual removal"
  elif [ -e "$dir/.lock" ]; then
    fail "make secrets: a failed lock creation left a lock behind"
  else
    pass
  fi
}

check_simultaneous_acquisition() {
  local work="$1"
  local shims="$work/shims"
  local barrier="$work/barrier"
  local log="$work/evidence.log"
  local real_mkdir real_mv
  local i rc winners=0 refusals=0
  local -a pids=() rcs=()

  rm -rf "$shims" "$barrier" "$work/secrets"
  rm -f "$work/contender-"*.log "$work/rc-"*
  mkdir -p "$shims" "$barrier/mkdir" "$barrier/mv" "$work/secrets"
  chmod 700 "$work/secrets"
  : >"$log"
  real_mkdir="$(command -v mkdir)"
  real_mv="$(command -v mv)"

  cat >"$shims/mkdir" <<'SHIM'
#!/usr/bin/env bash
# Record the attempt, run the creation, and hold the winning run inside the
# acquisition until the other contender's creation has finished. The winner
# therefore cannot release the lock before the loser has tried it, so the two
# creations provably overlap and exactly one can succeed; no timing is relied on.
last="${!#}"
if [ "${last##*/}" = ".lock" ] && [ -n "${CONTEND_BARRIER:-}" ]; then
  if [ "${CONTEND_ID:-1}" = "1" ]; then other=2; else other=1; fi
  : >"$CONTEND_BARRIER/mkdir/$$"
  "$CONTEND_REAL_MKDIR" "$@"
  status=$?
  printf 'mkdir_simultaneous status=%s\n' "$status" >>"$CONTEND_LOG"
  : >"$CONTEND_BARRIER/mkdir/done.$$"
  if [ "$status" -eq 0 ]; then
    # Hold the winning acquisition until the losing recipe has entirely exited,
    # so the loser's refusal is printed while this run still owns the lock and
    # before it records its PID. A timeout is recorded as a failure.
    i=0
    while [ ! -e "$CONTEND_RC_DIR/rc-$other" ] && [ "$i" -lt 400 ]; do
      sleep 0.05
      i=$((i + 1))
    done
    if [ ! -e "$CONTEND_RC_DIR/rc-$other" ]; then
      printf 'barrier_timeout=1\n' >>"$CONTEND_LOG"
    fi
    printf 'lock_entries_before_pid=%s\n' "$(find "$last" -mindepth 1 -maxdepth 1 | wc -l)" >>"$CONTEND_LOG"
  fi
  exit "$status"
fi
exec "$CONTEND_REAL_MKDIR" "$@"
SHIM

  cat >"$shims/mv" <<'SHIM'
#!/usr/bin/env bash
# Hold a rename onto the lock path until both contenders are at it, then record
# what the destination holds: more than the owner's PID means a run wrote inside
# a live lock.
last="${!#}"
if [ "${last##*/}" = ".lock" ] && [ -n "${CONTEND_BARRIER:-}" ]; then
  : >"$CONTEND_BARRIER/mv/$$"
  i=0
  while [ "$(find "$CONTEND_BARRIER/mv" -mindepth 1 -maxdepth 1 | wc -l)" -lt 2 ] && [ "$i" -lt 200 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  "$CONTEND_REAL_MV" "$@"
  status=$?
  if [ -d "$last" ]; then
    nested="$(find "$last" -mindepth 1 -maxdepth 1 -not -name pid | wc -l)"
    printf 'mv_staged_rename nested=%s\n' "$nested" >>"$CONTEND_LOG"
  fi
  exit "$status"
fi
exec "$CONTEND_REAL_MV" "$@"
SHIM
  chmod +x "$shims/mkdir" "$shims/mv"

  for i in 1 2; do
    { ( cd "$work" && PATH="$shims:$PATH" \
        CONTEND_BARRIER="$barrier" CONTEND_LOG="$log" CONTEND_ID="$i" CONTEND_RC_DIR="$work" \
        CONTEND_REAL_MKDIR="$real_mkdir" CONTEND_REAL_MV="$real_mv" \
        make --no-print-directory -s secrets ) >"$work/contender-$i.log" 2>&1
      echo "$?" >"$work/rc-$i"
    } &
    pids+=("$!")
  done

  for pid in "${pids[@]}"; do
    wait "$pid"
  done

  for i in 1 2; do
    rc="$(cat "$work/rc-$i" 2>/dev/null || echo missing)"
    rcs+=("$rc")
    if [ "$rc" = "0" ]; then
      winners=$((winners + 1))
    else
      refusals=$((refusals + 1))
      if ! grep -qxF "$lock_held_refusal" "$work/contender-$i.log"; then
        fail "make secrets: a simultaneous contender was refused without the exact path-only diagnostic"
      fi
    fi
  done

  if [ "$winners" != "1" ]; then
    fail "make secrets: simultaneous acquisition produced $winners winner(s) instead of exactly one (contender exits: ${rcs[*]})"
  elif [ "$refusals" -lt 1 ]; then
    fail "make secrets: simultaneous acquisition produced no refusal"
  elif grep -q 'barrier_timeout' "$log"; then
    fail "make secrets: the contender barrier timed out instead of observing the loser's exit"
  elif ! grep -q 'lock_entries_before_pid=0' "$log"; then
    fail "make secrets: the lock was not empty after the loser exited and before the winner recorded its PID"
  elif grep -q 'nested=[1-9]' "$log"; then
    fail "make secrets: a losing contender wrote inside the winner's lock"
  elif grep -q 'mv_staged_rename' "$log"; then
    fail "make secrets: acquisition renamed a staged directory onto the lock"
  elif [ -e "$work/secrets/.lock" ]; then
    fail "make secrets: the lock was not released after simultaneous acquisition"
  else
    pass
  fi
}

# Print the effective source of a service's /data/privacyidea mount: the bind
# path, or the Engine volume name a Compose volume key resolves to.
app_state_source() {
  jq -r --arg service "$2" '
    .volumes as $volumes
    | [.services[$service].volumes[]? | select(.target == "/data/privacyidea")]
    | if length == 1 then .[0] else empty end
    | if .type == "volume" then "volume:" + ($volumes[.source].name // "")
      else .type + ":" + .source end
  ' "$1"
}

# All three managed roles must mount the same effective source.
app_state_shared() {
  local web cron init
  init="$(app_state_source "$1" pi-init)"
  web="$(app_state_source "$1" pi)"
  cron="$(app_state_source "$1" pi-cron)"
  [ -n "$web" ] && [ "$web" != "volume:" ] && [ "$web" = "$cron" ] && [ "$web" = "$init" ]
}

# Project, services and the resolved database and proxy volume names.
deployment_identity() {
  jq -cS '{name, services: (.services | keys), volumes: (.volumes
    | {pi_db_data, wp_db_data, caddy_data, caddy_config} | map_values(.name))}' "$1"
}

# The app-state mount contract: one source for all managed roles in the default render
# and under a bind or recorded-volume override, a detectable mismatch when an
# override names one role only, and unchanged identities throughout.
check_app_state_mount() {
  local dir="$1"
  local name source expected role roles base

  for name in default bind legacy web-only; do
    roles="pi pi-cron pi-init"
    source=""
    case "$name" in
      bind) source="$dir/state"; expected="bind:$dir/state" ;;
      legacy) source=recorded_app_state; expected="volume:recorded-legacy-volume" ;;
      web-only) source=recorded_app_state; expected="volume:recorded-legacy-volume"; roles="pi" ;;
      default) expected="volume:app-state-check_pi_app_data" ;;
    esac
    {
      printf 'services:\n'
      if [ -z "$source" ]; then
        printf '  pi: {}\n'
      else
        for role in $roles; do
          printf '  %s:\n    volumes:\n      - "%s:/data/privacyidea"\n' "$role" "$source"
        done
      fi
      if [ "$source" = recorded_app_state ]; then
        printf 'volumes:\n  recorded_app_state:\n    external: true\n    name: recorded-legacy-volume\n'
      fi
    } >"$dir/$name.yml"
    if ! (cd "$repo_root" && env -i PATH="$PATH" docker compose --env-file /dev/null -p app-state-check \
      -f docker-compose.yml -f "$dir/$name.yml" --profile cron --profile tls config --format json) \
      >"$dir/$name.json" 2>/dev/null; then
      fail "docker-compose.yml: the $name app-state render failed"
      continue
    fi
    if [ "$(app_state_source "$dir/$name.json" pi)" != "$expected" ]; then
      fail "docker-compose.yml: the $name app-state render does not mount the expected source on pi"
    else
      pass
    fi
    if [ "$name" = web-only ]; then
      if app_state_shared "$dir/$name.json"; then
        fail "docker-compose.yml: a web-only app-state override was not detected as a mismatch"
      else
        pass
      fi
    elif ! app_state_shared "$dir/$name.json"; then
      fail "docker-compose.yml: managed roles do not mount the same app-state source in the $name render"
    else
      pass
    fi
    base='{"name":"app-state-check","services":["caddy","pi","pi-cron","pi-db","pi-init","wp","wp-db"],"volumes":{"caddy_config":"app-state-check_caddy_config","caddy_data":"app-state-check_caddy_data","pi_db_data":"app-state-check_pi_db_data","wp_db_data":"app-state-check_wp_db_data"}}'
    if [ "$(deployment_identity "$dir/$name.json")" != "$base" ]; then
      fail "docker-compose.yml: the $name app-state render changes a project, service, database or proxy volume identity"
    else
      pass
    fi
  done
}

main() {
  local compose_version workflow

  if ! compose_version="$(docker compose version --short 2>/dev/null)"; then
    fail "docker compose: not available"
    printf '%d passed, %d failed\n' "$passed" "$failed" >&2
    return 1
  fi
  compose_version="${compose_version#v}"
  if ! compose_supports_json "$compose_version"; then
    fail "docker compose: version ${compose_version} is older than the required 2.24, which the proxy's optional env_file form needs"
    printf '%d passed, %d failed\n' "$passed" "$failed" >&2
    return 1
  fi
  pass

  local tmp="$work_dir"

  if render "docker-compose.yml" "$tmp/root.json"; then
    check_stack "docker-compose.yml" "$tmp/root.json" \
      "pi_admin_password pi_db_password pi_db_root_password pi_pepper pi_secret_key wp_db_password wp_db_root_password" \
      "pi=pi_db_password,pi_pepper,pi_secret_key pi-init=pi_admin_password,pi_db_password,pi_pepper,pi_secret_key pi-db=pi_db_password,pi_db_root_password wp=wp_db_password wp-db=wp_db_password,wp_db_root_password" \
      "pi:PI_DB_PASSWORD_FILE=/run/secrets/pi_db_password pi:PI_SECRET_KEY_FILE=/run/secrets/pi_secret_key pi:PI_PEPPER_FILE=/run/secrets/pi_pepper pi:PI_MANAGED_ROLE=web pi-init:PI_MANAGED_ROLE=init pi-init:PI_ADMIN_PASSWORD_FILE=/run/secrets/pi_admin_password pi-init:PI_DB_PASSWORD_FILE=/run/secrets/pi_db_password pi-init:PI_SECRET_KEY_FILE=/run/secrets/pi_secret_key pi-init:PI_PEPPER_FILE=/run/secrets/pi_pepper pi-db:MARIADB_ROOT_PASSWORD_FILE=/run/secrets/pi_db_root_password pi-db:MARIADB_PASSWORD_FILE=/run/secrets/pi_db_password wp-db:MARIADB_ROOT_PASSWORD_FILE=/run/secrets/wp_db_root_password wp-db:MARIADB_PASSWORD_FILE=/run/secrets/wp_db_password wp:WORDPRESS_DB_PASSWORD_FILE=/run/secrets/wp_db_password"
    expect_names "docker-compose.yml" "privacyIDEA image" "$(jq -r '.services.pi.image // empty' "$tmp/root.json")" "privacyidea:dev"
    if jq -r '.services.pi.environment.PI_DB_ARGS // empty' "$tmp/root.json" | grep -q 'ssl_check_hostname'; then
      fail "docker-compose.yml: PI_DB_ARGS carries the TLS-forcing ssl_check_hostname"
    else
      pass
    fi
  fi

  local profile value key
  local audit_keys=(ROTATE HOUR INTERVAL AGE HIGHWATERMARK LOWWATERMARK CHUNKSIZE)
  local profile_args settings
  for profile in web cron; do
    profile_args=()
    [ "$profile" != cron ] || profile_args=(--profile cron)
    for value in unset '' '  ' false 5; do
      settings=()
      for key in "${audit_keys[@]}"; do
        [ "$value" = unset ] || settings+=("PI_CRON_AUDIT_$key=$value")
      done
      ( cd "$repo_root" && env -i PATH="$PATH" "${settings[@]}" docker compose --env-file /dev/null \
        "${profile_args[@]}" -f docker-compose.yml config --format json ) > "$tmp/audit-env.json" || return 1
      for key in "${audit_keys[@]}"; do
        if ! jq -e --arg k "PI_CRON_AUDIT_$key" --arg v "$value" '
          .services.pi.stop_grace_period == "3m0s" and
          (.services.pi.environment | has($k) and .[$k] == (if $v == "unset" then null else $v end)) and
          all(.services | to_entries[] | select(.key != "pi"); (.value.environment // {} | has($k) | not))
        ' "$tmp/audit-env.json" >/dev/null; then
          fail "docker-compose.yml: pi does not preserve exclusive $key pass-through with $profile profile"
        fi
      done
    done
  done

  if render_profile "docker-compose.yml" "$tmp/cron.json"; then
    check_stack "docker-compose.yml (cron profile)" "$tmp/cron.json" \
      "pi_admin_password pi_db_password pi_db_root_password pi_pepper pi_secret_key wp_db_password wp_db_root_password" \
      "pi=pi_db_password,pi_pepper,pi_secret_key pi-init=pi_admin_password,pi_db_password,pi_pepper,pi_secret_key pi-cron=pi_db_password,pi_pepper,pi_secret_key pi-db=pi_db_password,pi_db_root_password wp=wp_db_password wp-db=wp_db_password,wp_db_root_password" \
      "pi:PI_DB_PASSWORD_FILE=/run/secrets/pi_db_password pi:PI_SECRET_KEY_FILE=/run/secrets/pi_secret_key pi:PI_PEPPER_FILE=/run/secrets/pi_pepper pi:PI_MANAGED_ROLE=web pi-init:PI_MANAGED_ROLE=init pi-init:PI_ADMIN_PASSWORD_FILE=/run/secrets/pi_admin_password pi-init:PI_DB_PASSWORD_FILE=/run/secrets/pi_db_password pi-init:PI_SECRET_KEY_FILE=/run/secrets/pi_secret_key pi-init:PI_PEPPER_FILE=/run/secrets/pi_pepper pi-cron:PI_CRON_MODE=true pi-cron:PI_DB_PASSWORD_FILE=/run/secrets/pi_db_password pi-cron:PI_SECRET_KEY_FILE=/run/secrets/pi_secret_key pi-cron:PI_PEPPER_FILE=/run/secrets/pi_pepper pi-cron:PI_MANAGED_ROLE=cron pi-db:MARIADB_ROOT_PASSWORD_FILE=/run/secrets/pi_db_root_password pi-db:MARIADB_PASSWORD_FILE=/run/secrets/pi_db_password wp-db:MARIADB_ROOT_PASSWORD_FILE=/run/secrets/wp_db_root_password wp-db:MARIADB_PASSWORD_FILE=/run/secrets/wp_db_password wp:WORDPRESS_DB_PASSWORD_FILE=/run/secrets/wp_db_password"
    if jq -e '
      .services as $s
      | $s["pi-init"] as $init
      | ($init.restart == "no")
        and ($init.healthcheck.disable == true)
        and ($init.stop_grace_period == "2m0s")
        and ($init.depends_on["pi-db"].condition == "service_healthy")
        and (($init.ports // []) | length == 0)
        and all($s.pi, $s["pi-cron"];
          .image == $init.image
          and .depends_on["pi-init"].condition == "service_completed_successfully"
          and (.environment | keys | all(startswith("PI_ADMIN_") | not)))
        and all($s.pi, $init; (.environment.PI_CRON_MODE // "false") == "false")
    ' "$tmp/cron.json" >/dev/null; then
      pass
    else
      fail "docker-compose.yml: managed role dependencies, init isolation, or consumer credentials differ from the contract"
    fi
    expect_names "docker-compose.yml" "scheduler image" "$(jq -r '.services["pi-cron"].image // empty' "$tmp/cron.json")" "privacyidea:dev"
    # The scheduler service itself is part of the contract: presence, opt-in
    # profile, shared app-state volume, stop grace period and readiness ordering.
    if [ "$(jq -r '[.services["pi-cron"].profiles[]?] | join(",")' "$tmp/cron.json")" != "cron" ]; then
      fail "docker-compose.yml: the pi-cron service is missing or its 'cron' profile is not exactly ['cron']"
    else
      pass
    fi
    if [ "$(jq -r '.services["pi-cron"].depends_on.pi.condition // empty' "$tmp/cron.json")" != "service_healthy" ]; then
      fail "docker-compose.yml: the pi-cron service does not depend on healthy web"
    else
      pass
    fi
    if [ "$(jq -r '.services["pi-cron"].stop_grace_period // empty' "$tmp/cron.json")" != "2m0s" ]; then
      fail "docker-compose.yml: the pi-cron service does not render the two-minute stop grace period"
    else
      pass
    fi
    if [ "$(jq -r '.services["pi-cron"].depends_on["pi-db"].condition // empty' "$tmp/cron.json")" != "service_healthy" ]; then
      fail "docker-compose.yml: the pi-cron service does not depend on a healthy database"
    else
      pass
    fi
    if [ "$(jq -r '.services["pi-cron"].hostname // empty' "$tmp/cron.json")" != "pi-cron" ]; then
      fail "docker-compose.yml: the pi-cron service does not set the stable 'pi-cron' node hostname"
    else
      pass
    fi
    node_uuid="$(jq -r '.services["pi-cron"].environment.PI_NODE_UUID // empty' "$tmp/cron.json")"
    if [ -z "$node_uuid" ] || [ "$node_uuid" = "$(jq -r '.services.pi.environment.PI_NODE_UUID // empty' "$tmp/cron.json")" ]; then
      fail "docker-compose.yml: the pi-cron service does not carry its own PI_NODE_UUID"
    else
      pass
    fi
    if [ "$(jq -r '.services["pi-cron"].healthcheck.disable // false' "$tmp/cron.json")" != "true" ]; then
      fail "docker-compose.yml: the pi-cron service does not disable the inherited HTTP health probe"
    else
      pass
    fi
  fi

  mkdir -p "$tmp/app-state"
  check_app_state_mount "$tmp/app-state"

  if render "example/docker-compose-posgresql.yml" "$tmp/example.json"; then
    check_stack "example/docker-compose-posgresql.yml" "$tmp/example.json" \
      "pg_admin_password pg_db_password pg_pepper pg_secret_key" \
      "postgresql=pg_db_password privacyidea=pg_admin_password,pg_db_password,pg_pepper,pg_secret_key" \
      "postgresql:POSTGRES_PASSWORD_FILE=/run/secrets/pg_db_password privacyidea:PI_DB_PASSWORD_FILE=/run/secrets/pg_db_password privacyidea:PI_SECRET_KEY_FILE=/run/secrets/pg_secret_key privacyidea:PI_PEPPER_FILE=/run/secrets/pg_pepper privacyidea:PI_ADMIN_PASSWORD_FILE=/run/secrets/pg_admin_password"
    expect_names "example/docker-compose-posgresql.yml" "example image" "$(jq -r '.services.privacyidea.image // empty' "$tmp/example.json")" "privacyidea:example"
    if [ "$(jq -r '.services.privacyidea.build.context // empty' "$tmp/example.json")" = "" ]; then
      fail "example/docker-compose-posgresql.yml: the example does not build from this checkout"
    else
      pass
    fi
    if [ -n "$(jq -r '.services.privacyidea.environment.PI_DB_ARGS // empty' "$tmp/example.json")" ]; then
      fail "example/docker-compose-posgresql.yml: PI_DB_ARGS is set for PostgreSQL"
    else
      pass
    fi
  fi

  workflow="$repo_root/.github/workflows/ci.yml"
  if [ -f "$workflow" ] && ! grep -q 'tests/test-compose-secrets.sh' "$workflow"; then
    fail ".github/workflows/ci.yml: pull-request CI does not run tests/test-compose-secrets.sh"
  else
    pass
  fi

  check_diagnostics

  check_bounded_timeout "$tmp"

  mkdir -p "$tmp/generation"
  cp "$repo_root/Makefile" "$tmp/generation/Makefile"
  check_generation "$tmp/generation" "$tmp/snapshot"

  mkdir -p "$tmp/staging"
  cp "$repo_root/Makefile" "$tmp/staging/Makefile"
  check_staging_ownership "$tmp/staging"

  mkdir -p "$tmp/locations"
  cp "$repo_root/Makefile" "$tmp/locations/Makefile"
  check_symlinked_locations "$tmp/locations"

  mkdir -p "$tmp/contend"
  cp "$repo_root/Makefile" "$tmp/contend/Makefile"
  check_simultaneous_acquisition "$tmp/contend"

  if [ "$failed" -ne 0 ]; then
    printf '%d passed, %d failed\n' "$passed" "$failed" >&2
    return 1
  fi
  printf 'compose secret contract holds (%d assertions)\n' "$passed"
  return 0
}

main "$@"
