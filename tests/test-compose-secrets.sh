#!/usr/bin/env bash
#
# Regression check for the compose secret contract, declared in
# openspec/config.yaml as `checks: compose-secrets` and run by pull-request CI.
#
# Every operator-facing compose file is rendered with a scrubbed environment and
# must deliver each secret as a file-backed compose secret referenced through a
# `*_FILE` variable: no credential key, no URI override, no environment-based
# secret source, no unrelated grant and no database port published beyond
# loopback. The dev generation path is then exercised in a throwaway copy.
#
# Requires Docker Compose 2.19 or newer: `config --format json` arrived in 2.19
# and this check asserts that JSON shape (verified on v5.6.0). Rendering does
# not open the secret files, and the generation cases run only in a temporary
# copy, so the repository never gains a secret file.
#
# Output names the compose file, the service and the failed assertion, never a
# rendered value.
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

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
  if [ "$major" -eq 2 ] && [ "$minor" -ge 19 ]; then
    return 0
  fi
  return 1
}

render() {
  local file="$1"
  local output="$2"

  if ! ( cd "$repo_root" && env -i PATH="$PATH" docker compose --env-file /dev/null -f "$file" config --format json ) >"$output" 2>"$output.error"; then
    fail "$file: rendering failed: $(head -n 1 "$output.error" 2>/dev/null)"
    return 1
  fi
  if ! jq -e . "$output" >/dev/null 2>&1; then
    fail "$file: rendering did not produce JSON"
    return 1
  fi
  return 0
}

expect_names() {
  local file="$1"
  local subject="$2"
  local actual="$3"
  local expected="$4"

  if [ "$(printf '%s' "$actual" | sorted_words)" != "$(printf '%s' "$expected" | sorted_words)" ]; then
    fail "$file: $subject is '$(printf '%s' "$actual" | sorted_words)', expected '$(printf '%s' "$expected" | sorted_words)'"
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
  local actual

  actual="$(jq -r --arg svc "$service" --arg key "$key" '.services[$svc].environment[$key] // empty' "$rendered")"
  if [ "$actual" != "$expected" ]; then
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
      fail "$file: secret '$id' file source basename is '$base', expected '$id'"
      continue
    fi
    if [ "$parent" != "secrets" ]; then
      fail "$file: secret '$id' file source parent is '$parent', expected 'secrets'"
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

check_grants() {
  local file="$1"
  local rendered="$2"
  local expected_grants="$3"
  local service expected actual pair target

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
    for target in $(jq -r --arg svc "$service" '.services[$svc].secrets[]?.target // empty' "$rendered"); do
      if [ "$target" != "/run/secrets/${target##*/}" ]; then
        fail "$file: service '$service' secret target '$target' is not under /run/secrets"
      fi
    done
  done
}

check_no_direct_credentials() {
  local file="$1"
  local rendered="$2"
  local forbidden

  forbidden='^(PI_SECRET_KEY|PI_PEPPER|PI_DB_PASSWORD|PI_ADMIN_PASSWORD|PI_DB_ROOT_PASSWORD|MARIADB_ROOT_PASSWORD|MARIADB_PASSWORD|WORDPRESS_DB_PASSWORD|POSTGRES_PASSWORD|WP_DB_ROOT_PASSWORD|WP_DB_PASSWORD|SQLALCHEMY_DATABASE_URI)$'
  if [ -n "$(jq -r --arg re "$forbidden" '[.services[] | .environment // {} | to_entries[] | select(.key | test($re)) | .key] | unique | join(" ")' "$rendered")" ]; then
    fail "$file: direct credential variable(s) present: $(jq -r --arg re "$forbidden" '[.services[] | .environment // {} | to_entries[] | select(.key | test($re)) | .key] | unique | join(" ")' "$rendered")"
  else
    pass
  fi

  if [ -n "$(jq -r '[.services[] | .environment // {} | to_entries[] | select(.value == null) | .key] | unique | join(" ")' "$rendered")" ]; then
    fail "$file: environment variable(s) sourced from the caller environment: $(jq -r '[.services[] | .environment // {} | to_entries[] | select(.value == null) | .key] | unique | join(" ")' "$rendered")"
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

check_generation() {
  local work="$1"
  local snapshot="$2"
  local dir="$work/secrets"
  local id before_count

  mkdir -p "$snapshot"

  if ! ( cd "$work" && make --no-print-directory -s secrets ) >/dev/null 2>&1; then
    fail "make secrets: first run failed"
    return
  fi

  if [ "$(stat -c %a "$dir")" != "700" ]; then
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
    if [ "$(stat -c %a "$dir/$id")" != "644" ]; then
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
    elif [ "$(stat -c %a "$dir/$id")" != "$(stat -c %a "$snapshot/$id")" ]; then
      fail "make secrets: re-run changed the mode of '$id'"
    else
      pass
    fi
  done

  : > "$dir/pi_pepper"
  if ! ( cd "$work" && make --no-print-directory -s secrets ) >/dev/null 2>&1; then
    fail "make secrets: re-run over an empty file failed"
  elif ! grep -Eqx '[0-9a-f]{64}' "$dir/pi_pepper"; then
    fail "make secrets: an empty file was not regenerated"
  else
    pass
  fi

  rm -f "$dir/pi_admin_password"
  mkdir "$dir/.lock"
  printf '%s\n' "$$" > "$dir/.lock/pid"
  if ( cd "$work" && make --no-print-directory -s secrets ) >/dev/null 2>&1; then
    fail "make secrets: a live lock was not honoured"
  elif [ -e "$dir/pi_admin_password" ]; then
    fail "make secrets: a live lock did not stop writes"
  else
    pass
  fi
  rm -rf "$dir/.lock"

  printf '%s\n' "999999" > "$dir/.lock-pid"
  mkdir "$dir/.lock"
  mv "$dir/.lock-pid" "$dir/.lock/pid"
  if ! ( cd "$work" && make --no-print-directory -s secrets ) >/dev/null 2>&1; then
    fail "make secrets: a stale lock was not recovered"
  elif [ -e "$dir/.lock" ]; then
    fail "make secrets: a stale lock was not removed"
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

  before_count="$(find "$dir" -maxdepth 1 -type f | wc -l)"
  if ! ( cd "$work" && make --no-print-directory -s cleanup-secrets ) >/dev/null 2>&1; then
    fail "make cleanup-secrets: failed"
  elif [ "$(find "$dir" -maxdepth 1 -type f | wc -l)" != "0" ]; then
    fail "make cleanup-secrets: files remain (before: $before_count)"
  else
    pass
  fi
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
    fail "docker compose: version ${compose_version} is older than the required 2.19"
    printf '%d passed, %d failed\n' "$passed" "$failed" >&2
    return 1
  fi
  pass

  local tmp="$work_dir"

  if render "docker-compose.yml" "$tmp/root.json"; then
    check_stack "docker-compose.yml" "$tmp/root.json" \
      "pi_admin_password pi_db_password pi_db_root_password pi_pepper pi_secret_key wp_db_password wp_db_root_password" \
      "pi=pi_admin_password,pi_db_password,pi_pepper,pi_secret_key pi-db=pi_db_password,pi_db_root_password wp=wp_db_password wp-db=wp_db_password,wp_db_root_password" \
      "pi:PI_DB_PASSWORD_FILE=/run/secrets/pi_db_password pi:PI_SECRET_KEY_FILE=/run/secrets/pi_secret_key pi:PI_PEPPER_FILE=/run/secrets/pi_pepper pi:PI_ADMIN_PASSWORD_FILE=/run/secrets/pi_admin_password pi-db:MARIADB_ROOT_PASSWORD_FILE=/run/secrets/pi_db_root_password pi-db:MARIADB_PASSWORD_FILE=/run/secrets/pi_db_password wp-db:MARIADB_ROOT_PASSWORD_FILE=/run/secrets/wp_db_root_password wp-db:MARIADB_PASSWORD_FILE=/run/secrets/wp_db_password wp:WORDPRESS_DB_PASSWORD_FILE=/run/secrets/wp_db_password"
    expect_names "docker-compose.yml" "privacyIDEA image" "$(jq -r '.services.pi.image // empty' "$tmp/root.json")" "privacyidea:dev"
    if jq -r '.services.pi.environment.PI_DB_ARGS // empty' "$tmp/root.json" | grep -q 'ssl_check_hostname'; then
      fail "docker-compose.yml: PI_DB_ARGS carries the TLS-forcing ssl_check_hostname"
    else
      pass
    fi
  fi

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

  mkdir -p "$tmp/generation"
  cp "$repo_root/Makefile" "$tmp/generation/Makefile"
  check_generation "$tmp/generation" "$tmp/snapshot"

  if [ "$failed" -ne 0 ]; then
    printf '%d passed, %d failed\n' "$passed" "$failed" >&2
    return 1
  fi
  printf 'compose secret contract holds (%d assertions)\n' "$passed"
  return 0
}

main "$@"
