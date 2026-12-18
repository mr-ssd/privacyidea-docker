#!/usr/bin/env bats
#
# Built-image compose hardening suite, migrated from the image half of
# tests/test-compose-hardening.sh (task 4.5). The image defaults to
# privacyidea:test and can be overridden with IMAGE for baseline comparisons.

load "${BATS_TEST_DIRNAME}/../helpers/load.bash"

ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
HELPER="$ROOT/tests/helpers/compose.bash"
IMAGE_REF="${IMAGE:-privacyidea:test}"

git_clear=(-u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE
  -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES
  -u GIT_COMMON_DIR -u GIT_NAMESPACE)

run_image_bundle() {
  local image="$1"
  run env "${git_clear[@]}" bash -c '
    set -uo pipefail
    source "$1"
    root="$2"
    image="$3"
    result=0
    check_inventory "$root" || result=1
    check_render "$root" docker-compose.yml "*" || result=1
    check_render "$root" example/docker-compose-posgresql.yml "*" || result=1
    check_render "$root" docker-compose.yml "" || result=1
    check_render "$root" docker-compose.yml tls || result=1
    check_health "$root" docker-compose.yml "$image" || result=1
    exit "$result"
  ' _ "$HELPER" "$ROOT" "$image"
}

@test "built-image hardening checks pass every assertion" {
  require_tool docker
  require_image "$IMAGE_REF"
  require_compose

  run_image_bundle "$IMAGE_REF"
  assert_success
  local passes
  passes="$(printf '%s\n' "$output" | grep -c '^\[PASS\]')"
  assert_equal "$passes" 86
  assert_output --partial "[PASS] image '$IMAGE_REF' is available"
  assert_output --partial "[PASS] image '$IMAGE_REF': HEALTHCHECK metadata matches the rendered compose probe"
  refute_output --partial "[FAIL]"
}

@test "image HEALTHCHECK metadata matches the rendered compose probe" {
  require_image "$IMAGE_REF"
  require_compose

  run_image_bundle "$IMAGE_REF"
  assert_success
  assert_output --partial "[PASS] image '$IMAGE_REF': HEALTHCHECK metadata matches the rendered compose probe"
}

@test "a missing local image is refused naming the build command" {
  require_compose
  run env "${git_clear[@]}" bash -c '
    source "$1"
    check_health "$2" docker-compose.yml privacyidea-missing-runtime:test
  ' _ "$HELPER" "$ROOT"
  assert_failure 1
  assert_output --partial "image 'privacyidea-missing-runtime:test' is not available; run: make build IMAGE=privacyidea IMAGE_TAG=test"
}

@test "require_image refuses an absent local image without pulling" {
  fake_image() {
    require_image privacyidea-missing-runtime:test
  }
  run fake_image
  assert_failure 1
  assert_output --partial "required local image 'privacyidea-missing-runtime:test' is not present"
}

@test "Compose older than 2.24 is refused before rendering" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho 2.23.0\n' > "$BATS_TEST_TMPDIR/bin/docker"
  chmod 755 "$BATS_TEST_TMPDIR/bin/docker"
  fake_compose() {
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" require_compose
  }
  run fake_compose
  assert_failure 1
  assert_output --partial "older than the required 2.24"
}

@test "an unavailable Compose is reported, not guessed" {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\necho "compose query unavailable" >&2\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/docker"
  chmod 755 "$BATS_TEST_TMPDIR/bin/docker"
  fake_compose() {
    PATH="$BATS_TEST_TMPDIR/bin:$PATH" require_compose
  }
  run fake_compose
  assert_failure 1
  assert_output --partial "docker compose is not available"
}
