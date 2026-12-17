#!/usr/bin/env bash
# Offline checks for the shared release-ref rules and their shell callers.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=.github/scripts/release-refs.sh
. "$root/.github/scripts/release-refs.sh"

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_parsed() {
  local parser=$1 input=$2 version=$3 date=$4 sequence=$5
  "$parser" "$input" || fail "$parser rejected $input"
  [[ "$PARSED_VERSION" == "$version" && "$PARSED_DATE" == "$date" &&
     "$PARSED_SEQUENCE" == "$sequence" ]] || fail "$parser parsed $input incorrectly"
}

assert_rejected() {
  local parser=$1 input=$2
  if "$parser" "$input"; then
    fail "$parser accepted $input"
  fi
}

for parser in parse_rebuild_ref parse_dated_identity; do
  prefix=''
  if [[ "$parser" == parse_rebuild_ref ]]; then
    prefix=v
  fi
  assert_parsed "$parser" "${prefix}3.14.1-20261112-001" 3.14.1 20261112 001
  assert_parsed "$parser" "${prefix}3.14-20261112" 3.14 20261112 ''
  for suffix in '' '-202611' '-20261112-01' '-20261112-000' '-20261112-1000' '-20261112-rc1'; do
    assert_rejected "$parser" "${prefix}3.14${suffix}"
  done
done

assert_rejected parse_rebuild_ref 3.14-20261112
assert_rejected parse_rebuild_ref xv3.14-20261112
assert_rejected parse_dated_identity v3.14-20261112

is_numeric_tag v3.14 && is_numeric_tag v3.14.1 || fail 'numeric tag rejected'
for tag in 3.14 v3.14.1rc1 v3.14-20261112 v3.14-20261112-001; do
  if is_numeric_tag "$tag"; then
    fail "non-numeric tag accepted: $tag"
  fi
done

# Check active shell lines offline. The structural wiring guard also locates
# the feeder lines within the corresponding YAML steps and checks release.yml.
assert_shell_line() {
  local path=$1 count=$2 line=$3 matches
  matches=$(sed 's/^[[:space:]]*//' "$root/$path" | grep -Fxc -- "$line" || true)
  [[ "$matches" == "$count" ]] || fail "$path: expected $count instance(s) of $line"
}

for caller in resolve-release-input promote-release; do
  assert_shell_line ".github/scripts/$caller.sh" 1 '. "${script_dir}/release-refs.sh"'
done
feeder=.github/workflows/check-pi-version.yml
assert_shell_line "$feeder" 2 '. .github/scripts/release-refs.sh'
assert_shell_line "$feeder" 1 'is_numeric_tag "$tag" && printf '\''%s\n'\'' "$tag"'
assert_shell_line "$feeder" 1 'is_numeric_tag "$tag" || continue'

echo 'Release-ref rules and offline caller checks passed'
