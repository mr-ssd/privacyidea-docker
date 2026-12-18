#!/usr/bin/env bats
#
# Offline regression suite for .github/scripts/promote-release.sh, migrated
# from tests/test-release-promotion.sh (task 3.3). Each baseline direct check
# point is a named scenario; a local bare Git repository and a Docker stub
# replace the registry, so no network or registry writes occur.

load "${BATS_TEST_DIRNAME}/../helpers/load.bash"

PROMOTE_SCRIPT="${BATS_TEST_DIRNAME}/../../.github/scripts/promote-release.sh"

setup() {
  local tmp="$BATS_TEST_TMPDIR"
  mkdir -p "$tmp/bin" "$tmp/registry"
  git init --bare --quiet "$tmp/remote.git"
  cat > "$tmp/bin/docker" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "$3" in
  inspect)
    key="${4//\//_}"
    if [[ -f "$REGISTRY_DIR/$key" ]]; then
      cat "$REGISTRY_DIR/$key"
    else
      echo 'manifest unknown' >&2
      exit 1
    fi
    ;;
  create)
    key="${5//\//_}"
    printf '%s\n' "${6##*@}" > "$REGISTRY_DIR/$key"
    ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$tmp/bin/docker"

  export PATH="$tmp/bin:$PATH"
  export REGISTRY_DIR="$tmp/registry"
  export GHCR_REPO=ghcr.io/example/privacyidea HUB_ENABLED=true HUB_REPO=example/privacyidea
  export INTENTS_REMOTE_URL="$tmp/remote.git" INTENT_STORE_DIR="$tmp/store"
  export TODAY_UTC=20261112 VERSION=3.14 ROUTE=rebuild IDENTITY=3.14-20261112-003 REF_NAME=v3.14-20261112-003
  export JOURNAL="$tmp/nested/journal.md" GITHUB_OUTPUT="$tmp/output" LEDGER_FILE="$tmp/ledger"
  export TESTED_DIGEST="sha256:$(printf '%064d' 1)"
  export SHA_SHORT=123456789abc
  export HUB_DIGEST="$TESTED_DIGEST"
  printf '3.14\n' > "$LEDGER_FILE"
}

reserve_rebuild() {
  run bash "$PROMOTE_SCRIPT" reserve
  assert_success
}

promote() {
  run bash "$PROMOTE_SCRIPT" promote
  assert_success
}

use_numeric() {
  export ROUTE=numeric VERSION=3.14.1 IDENTITY='' REF_NAME=v3.14.1
  run bash "$PROMOTE_SCRIPT" reserve
  assert_success
  export IDENTITY=3.14.1-20261112
}

@test "rebuild reserve records a reserved intent" {
  reserve_rebuild
  run jq -e '.status == "reserved"' "$INTENT_STORE_DIR/intents/$VERSION/$IDENTITY.json"
  assert_success
}

@test "rebuild promote records promoted status and the tested digest" {
  reserve_rebuild
  promote
  run jq -e --arg digest "$TESTED_DIGEST" '.status == "promoted" and .tested_digest == $digest' \
    "$INTENT_STORE_DIR/intents/$VERSION/$IDENTITY.json"
  assert_success
}

@test "rebuild promote writes a non-empty promotion journal" {
  reserve_rebuild
  promote
  assert_file_not_empty "$JOURNAL"
}

@test "rebuild promote does not leak a git error file into the intent ledger" {
  reserve_rebuild
  promote
  run git --git-dir="$BATS_TEST_TMPDIR/remote.git" ls-tree -r --name-only release-intents
  assert_success
  refute_output --partial '.git-err'
}

@test "numeric reserve records a reserved intent" {
  use_numeric
  run jq -e '.status == "reserved"' "$INTENT_STORE_DIR/intents/3.14.1/3.14.1-20261112.json"
  assert_success
}

@test "numeric promote records promoted status" {
  use_numeric
  promote
  run jq -e '.status == "promoted"' "$INTENT_STORE_DIR/intents/3.14.1/3.14.1-20261112.json"
  assert_success
}

@test "numeric promote records the release ledger high-water mark" {
  use_numeric
  promote
  assert_file_contains "$JOURNAL" 'upstream numeric ledger highest at promotion: 3.14'
}

@test "numeric promotion after a rebuild keeps both intents in one store" {
  reserve_rebuild
  promote
  use_numeric
  promote
  run jq -e '.status == "promoted"' "$INTENT_STORE_DIR/intents/3.14/3.14-20261112-003.json"
  assert_success
  run jq -e '.status == "promoted"' "$INTENT_STORE_DIR/intents/3.14.1/3.14.1-20261112.json"
  assert_success
}
