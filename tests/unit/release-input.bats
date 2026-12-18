#!/usr/bin/env bats
#
# Regression suite for .github/scripts/resolve-release-input.sh, migrated from
# tests/test-release-input.sh (task 3.1). Every baseline assert_case is one
# named scenario; no network, GitHub or Docker is used.

load "${BATS_TEST_DIRNAME}/../helpers/load.bash"
bats_require_minimum_version 1.5.0

RELEASE_SCRIPT="${BATS_TEST_DIRNAME}/../../.github/scripts/resolve-release-input.sh"

setup() {
  tmp="$BATS_TEST_TMPDIR"
  test_sha="5e31c9a28ebd033a23997c907690ec8014654bc2"
  test_run_id="43178109188"
  test_attempt="1"

  today="$(date -u +%Y%m%d)"
  yesterday="$(date -u -d '1 day ago' +%Y%m%d)"
  future="$(date -u -d '1 day' +%Y%m%d)"
  backdated="$(date -u -d '20 days ago' +%Y%m%d)"

  upstream_tags="$tmp/upstream-tags.txt"
  pypi_versions="$tmp/pypi-versions.txt"
  printf '%s\n' v3.13 v3.14 v3.14.1 v3.15 > "$upstream_tags"
  printf '%s\n' 3.13 3.14 3.14.1 3.15 > "$pypi_versions"
  upstream_missing="$tmp/upstream-tags-missing.txt"
  printf '%s\n' v3.13 v3.14 > "$upstream_missing"
  pypi_missing="$tmp/pypi-versions-missing.txt"
  printf '%s\n' 3.13 3.14 > "$pypi_missing"

  rebuild_env=(
    "UPSTREAM_TAGS_FILE=$upstream_tags"
    "PYPI_VERSIONS_FILE=$pypi_versions"
  )
}

release_case() {
  local expected_exit="$1" expected_error="$2" expected_output="$3"
  shift 3
  local output_file="$BATS_TEST_TMPDIR/github-output"
  : > "$output_file"

  run --separate-stderr env -i \
    PATH="$PATH" \
    HOME="$HOME" \
    GITHUB_OUTPUT="$output_file" \
    GITHUB_SHA="$test_sha" \
    GITHUB_RUN_ID="$test_run_id" \
    GITHUB_RUN_ATTEMPT="$test_attempt" \
    PI_MIN_SUPPORTED_VERSION="3.14" \
    "$@" \
    bash "$RELEASE_SCRIPT"

  if [[ "$expected_exit" -eq 0 ]]; then
    assert_success
  else
    assert_failure "$expected_exit"
  fi

  local line
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    if [[ "$stderr" != *"$line"* ]]; then
      fail "stderr is missing: ${line}"
    fi
  done <<< "$expected_error"

  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    run grep -Fqx -- "$line" "$output_file"
    assert_success
  done <<< "$expected_output"

  if [[ "$expected_exit" -ne 0 ]]; then
    assert_file_empty "$output_file"
  fi
}

@test "release dispatch on a v* tag succeeds" {
  release_case 0 "" \
        $'route=numeric\nchannel=release\nversion=3.14.1\nidentity=\nrequirements_ref=v3.14.1\nstaging_tag=stg-43178109188-1-3.14.1\nsha_short=5e31c9a28ebd' \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/tags/v3.14.1 EVENT_REF_TYPE=tag EVENT_REF_NAME=v3.14.1 \
        INPUT_CHANNEL=release INPUT_VERSION=3.14.1
}

@test "release dispatch without a channel input defaults to release" {
  release_case 0 "" \
        $'route=numeric\nchannel=release\nversion=3.14.1' \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/tags/v3.14.1 EVENT_REF_TYPE=tag EVENT_REF_NAME=v3.14.1 \
        INPUT_VERSION=3.14.1
}

@test "release dispatch without pi_version is rejected" {
  release_case 1 \
        "pi_version input is required for numeric release dispatch and must equal 3.14.1" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/tags/v3.14.1 EVENT_REF_TYPE=tag EVENT_REF_NAME=v3.14.1 \
        INPUT_CHANNEL=release
}

@test "release dispatch with a mismatched pi_version is rejected" {
  release_case 1 \
        "pi_version 3.14.0 does not match ref v3.14.1" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/tags/v3.14.1 EVENT_REF_TYPE=tag EVENT_REF_NAME=v3.14.1 \
        INPUT_CHANNEL=release INPUT_VERSION=3.14.0
}

@test "release dispatch on a pre-release tag is rejected" {
  release_case 1 \
        "ref v3.14.1-rc1 is not a release or rebuild tag" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/tags/v3.14.1-rc1 EVENT_REF_TYPE=tag EVENT_REF_NAME=v3.14.1-rc1 \
        INPUT_CHANNEL=release INPUT_VERSION=3.14.1-rc1
}

@test "release dispatch below the supported floor is rejected" {
  release_case 1 \
        "version 3.13.0 is below the supported floor 3.14" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/tags/v3.13.0 EVENT_REF_TYPE=tag EVENT_REF_NAME=v3.13.0 \
        INPUT_CHANNEL=release INPUT_VERSION=3.13.0
}

@test "default release dispatch on main names both corrective commands" {
  release_case 1 \
        $'release dispatch must target a release tag or rebuild tag, got refs/heads/main\n--ref v<version> -f pi_version=<version>\n--ref main -f channel=edge' "" \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/heads/main EVENT_REF_TYPE=branch EVENT_REF_NAME=main
}

@test "explicit edge dispatch on main succeeds and resolves the PyPI version" {
  release_case 0 "" \
        $'route=edge\nchannel=edge\nversion=3.14.2\nstaging_tag=stg-43178109188-1-3.14.2' \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/heads/main EVENT_REF_TYPE=branch EVENT_REF_NAME=main \
        INPUT_CHANNEL=edge PYPI_VERSION=3.14.2
}

@test "edge dispatch rejects a pi_version input" {
  release_case 1 \
        "pi_version must be omitted for channel=edge" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/heads/main EVENT_REF_TYPE=branch EVENT_REF_NAME=main \
        INPUT_CHANNEL=edge INPUT_VERSION=3.14.2 PYPI_VERSION=3.14.2
}

@test "edge dispatch rejects a non-release PyPI version" {
  release_case 1 \
        "resolved PyPI version main is not a release version" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/heads/main EVENT_REF_TYPE=branch EVENT_REF_NAME=main \
        INPUT_CHANNEL=edge PYPI_VERSION=main
}

@test "edge dispatch on a tag ref is rejected" {
  release_case 1 \
        "edge dispatch must target the main branch, got refs/tags/v3.14.1" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/tags/v3.14.1 EVENT_REF_TYPE=tag EVENT_REF_NAME=v3.14.1 \
        INPUT_CHANNEL=edge PYPI_VERSION=3.14.1
}

@test "edge dispatch on a feature branch is rejected" {
  release_case 1 \
        "edge dispatch must target the main branch, got refs/heads/feature/x" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/heads/feature/x EVENT_REF_TYPE=branch EVENT_REF_NAME=feature/x \
        INPUT_CHANNEL=edge PYPI_VERSION=3.14.1
}

@test "default release dispatch on a feature branch is rejected with guidance" {
  release_case 1 \
        $'release dispatch must target a release tag or rebuild tag, got refs/heads/feature/x\n--ref main -f channel=edge' "" \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/heads/feature/x EVENT_REF_TYPE=branch EVENT_REF_NAME=feature/x
}

@test "unknown channel value is rejected" {
  release_case 1 \
        "unsupported channel input 'stable'" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/tags/v3.14.1 EVENT_REF_TYPE=tag EVENT_REF_NAME=v3.14.1 \
        INPUT_CHANNEL=stable INPUT_VERSION=3.14.1
}

@test "push of a numeric v* tag is a numeric release" {
  release_case 0 "" \
        $'route=numeric\nchannel=release\nversion=3.14.1\nrequirements_ref=v3.14.1' \
        EVENT_NAME=push EVENT_REF=refs/tags/v3.14.1 EVENT_REF_TYPE=tag EVENT_REF_NAME=v3.14.1
}

@test "push of a non-release tag is rejected" {
  release_case 1 \
        "ref v3.14.1-rc1 is not a release or rebuild tag" "" \
        EVENT_NAME=push EVENT_REF=refs/tags/v3.14.1-rc1 EVENT_REF_TYPE=tag EVENT_REF_NAME=v3.14.1-rc1
}

@test "push of a dated mirror ref without the v prefix is rejected" {
  release_case 1 \
        "ref 3.14-${today} is not a release or rebuild tag" "" \
        EVENT_NAME=push EVENT_REF="refs/tags/3.14-${today}" EVENT_REF_TYPE=tag EVENT_REF_NAME="3.14-${today}"
}

@test "push to main is an edge build" {
  release_case 0 "" \
        $'route=edge\nchannel=edge\nversion=3.15.0' \
        EVENT_NAME=push EVENT_REF=refs/heads/main EVENT_REF_TYPE=branch EVENT_REF_NAME=main \
        PYPI_VERSION=3.15.0
}

@test "push to a feature branch is rejected" {
  release_case 1 \
        "unsupported event/ref: push refs/heads/feature/x" "" \
        EVENT_NAME=push EVENT_REF=refs/heads/feature/x EVENT_REF_TYPE=branch EVENT_REF_NAME=feature/x
}

@test "rebuild dispatch on a bare UTC date succeeds" {
  release_case 0 "" \
        $'route=rebuild\nchannel=release\nversion=3.14\nidentity=3.14-'"${today}"$'\nrequirements_ref=v3.14\nref_date='"${today}"$'\nsequence=\nstaging_tag=stg-43178109188-1-3.14' \
        EVENT_NAME=workflow_dispatch EVENT_REF="refs/tags/v3.14-${today}" EVENT_REF_TYPE=tag EVENT_REF_NAME="v3.14-${today}" \
        INPUT_CHANNEL=release "${rebuild_env[@]}"
}

@test "push of a rebuild tag is a rebuild, not a numeric release" {
  release_case 0 "" \
        $'route=rebuild\nchannel=release\nversion=3.14\nidentity=3.14-'"${today}"$'\nref_date='"${today}" \
        EVENT_NAME=push EVENT_REF="refs/tags/v3.14-${today}" EVENT_REF_TYPE=tag EVENT_REF_NAME="v3.14-${today}" \
        "${rebuild_env[@]}"
}

@test "rebuild dispatch with sequence 001 succeeds" {
  release_case 0 "" \
        $'route=rebuild\nversion=3.14\nidentity=3.14-'"${today}"$'-001\nsequence=001' \
        EVENT_NAME=workflow_dispatch EVENT_REF="refs/tags/v3.14-${today}-001" EVENT_REF_TYPE=tag EVENT_REF_NAME="v3.14-${today}-001" \
        INPUT_CHANNEL=release "${rebuild_env[@]}"
}

@test "rebuild dispatch accepts a matching pi_version" {
  release_case 0 "" \
        $'route=rebuild\nversion=3.14\nidentity=3.14-'"${today}" \
        EVENT_NAME=workflow_dispatch EVENT_REF="refs/tags/v3.14-${today}" EVENT_REF_TYPE=tag EVENT_REF_NAME="v3.14-${today}" \
        INPUT_CHANNEL=release INPUT_VERSION=3.14 "${rebuild_env[@]}"
}

@test "rebuild dispatch with a mismatched pi_version is rejected" {
  release_case 1 \
        "pi_version 3.14.1 does not match rebuild ref" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF="refs/tags/v3.14-${today}" EVENT_REF_TYPE=tag EVENT_REF_NAME="v3.14-${today}" \
        INPUT_CHANNEL=release INPUT_VERSION=3.14.1 "${rebuild_env[@]}"
}

@test "rebuild ref with the ambiguous sequence 000 is rejected" {
  release_case 1 \
        "sequence 000 is ambiguous and not allowed" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF="refs/tags/v3.14-${today}-000" EVENT_REF_TYPE=tag EVENT_REF_NAME="v3.14-${today}-000" \
        INPUT_CHANNEL=release "${rebuild_env[@]}"
}

@test "rebuild ref with a future UTC date is rejected" {
  release_case 1 \
        "which is in the future relative to the UTC date" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF="refs/tags/v3.14-${future}" EVENT_REF_TYPE=tag EVENT_REF_NAME="v3.14-${future}" \
        INPUT_CHANNEL=release "${rebuild_env[@]}"
}

@test "rebuild ref backdated beyond the intent window reaches reservation validation" {
  release_case 0 "" \
        $'route=rebuild\nversion=3.14\nidentity=3.14-'"${backdated}" \
        EVENT_NAME=workflow_dispatch EVENT_REF="refs/tags/v3.14-${backdated}" EVENT_REF_TYPE=tag EVENT_REF_NAME="v3.14-${backdated}" \
        INPUT_CHANNEL=release "${rebuild_env[@]}"
}

@test "rebuild ref with an impossible calendar date is rejected" {
  release_case 1 \
        "which is not a real UTC calendar date" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF=refs/tags/v3.14-20260231 EVENT_REF_TYPE=tag EVENT_REF_NAME=v3.14-20260231 \
        INPUT_CHANNEL=release "${rebuild_env[@]}"
}

@test "rebuild ref below the supported floor is rejected" {
  release_case 1 \
        "version 3.13 is below the supported floor 3.14" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF="refs/tags/v3.13-${today}" EVENT_REF_TYPE=tag EVENT_REF_NAME="v3.13-${today}" \
        INPUT_CHANNEL=release "${rebuild_env[@]}"
}

@test "rebuild ref for a version upstream does not tag is rejected" {
  release_case 1 \
        "upstream privacyIDEA has no v3.14.2 tag" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF="refs/tags/v3.14.2-${today}" EVENT_REF_TYPE=tag EVENT_REF_NAME="v3.14.2-${today}" \
        INPUT_CHANNEL=release "UPSTREAM_TAGS_FILE=$upstream_missing" "PYPI_VERSIONS_FILE=$pypi_versions"
}

@test "rebuild ref for a version PyPI does not serve is rejected" {
  release_case 1 \
        "privacyIDEA 3.14.1 is not on PyPI" "" \
        EVENT_NAME=workflow_dispatch EVENT_REF="refs/tags/v3.14.1-${today}" EVENT_REF_TYPE=tag EVENT_REF_NAME="v3.14.1-${today}" \
        INPUT_CHANNEL=release "UPSTREAM_TAGS_FILE=$upstream_tags" "PYPI_VERSIONS_FILE=$pypi_missing"
}

@test "rebuild of a real patch version keeps its own identity" {
  release_case 0 "" \
        $'route=rebuild\nversion=3.14.1\nidentity=3.14.1-'"${yesterday}"$'\nrequirements_ref=v3.14.1' \
        EVENT_NAME=workflow_dispatch EVENT_REF="refs/tags/v3.14.1-${yesterday}" EVENT_REF_TYPE=tag EVENT_REF_NAME="v3.14.1-${yesterday}" \
        INPUT_CHANNEL=release "${rebuild_env[@]}"
}
