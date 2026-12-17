#!/usr/bin/env bash
# Pinned, offline-after-first-use bats-core wrapper.
#
# Verifies the four rows in tools/bats/manifest (bats-core, bats-support,
# bats-assert, bats-file: "<project> <tag> <sha256>"), fetches each GitHub
# source tarball from github.com/bats-core/<project> on first use, caches the
# verified archive under the git-ignored tools/bats/.cache/, extracts a fresh
# private temporary tree per invocation, and execs the pinned bin/bats with
# the pinned helper libraries on BATS_LIB_PATH.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFEST="$SCRIPT_DIR/manifest"
CACHE_DIR="$SCRIPT_DIR/.cache"
GITHUB_ORG="bats-core"

die() {
  echo "tools/bats/run.sh: $*" >&2
  exit 1
}

require_tool() {
  command -v "$1" >/dev/null 2>&1 || die "required tool '$1' not found on PATH"
}

for tool in bash curl tar gzip sha256sum mktemp mv ln readlink dirname basename cat grep sed; do
  require_tool "$tool"
done

# --- 1. Validate the manifest -------------------------------------------------

[[ -f "$MANIFEST" && ! -L "$MANIFEST" ]] || die "manifest missing or not a regular file: $MANIFEST"

declare -a PROJECTS=() TAGS=() DIGESTS=()
line_no=0
while IFS= read -r line || [[ -n "$line" ]]; do
  line_no=$((line_no + 1))
  [[ -z "$line" ]] && continue
  # shellcheck disable=SC2206
  fields=($line)
  [[ "${#fields[@]}" -eq 3 ]] || die "manifest line $line_no: expected 3 fields, got ${#fields[@]}"
  project="${fields[0]}"; tag="${fields[1]}"; digest="${fields[2]}"
  [[ "$project" =~ ^[A-Za-z0-9._-]+$ ]] || die "manifest line $line_no: malformed project '$project'"
  [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "manifest line $line_no: malformed tag '$tag'"
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || die "manifest line $line_no: malformed SHA-256 digest '$digest'"
  for seen in "${PROJECTS[@]:-}"; do
    [[ "$seen" == "$project" ]] && die "manifest: duplicate project row '$project'"
  done
  PROJECTS+=("$project"); TAGS+=("$tag"); DIGESTS+=("$digest")
done < "$MANIFEST"

[[ "${#PROJECTS[@]}" -eq 4 ]] || die "manifest must declare exactly 4 rows, found ${#PROJECTS[@]}"

declare -A EXPECTED_PROJECTS=([bats-core]=1 [bats-support]=1 [bats-assert]=1 [bats-file]=1)
for p in "${PROJECTS[@]}"; do
  [[ -n "${EXPECTED_PROJECTS[$p]:-}" ]] || die "manifest: unexpected project row '$p'"
  unset 'EXPECTED_PROJECTS[$p]'
done
[[ "${#EXPECTED_PROJECTS[@]}" -eq 0 ]] || die "manifest: missing row(s) for: ${!EXPECTED_PROJECTS[*]}"

# --- 2. Validate (or create) the cache directory, refusing links/non-dirs ----

if [[ -e "$CACHE_DIR" || -L "$CACHE_DIR" ]]; then
  [[ ! -L "$CACHE_DIR" ]] || die "cache directory is a symlink, refusing: $CACHE_DIR"
  [[ -d "$CACHE_DIR" ]] || die "cache path exists and is not a directory: $CACHE_DIR"
else
  mkdir -p "$CACHE_DIR"
fi

# --- 3. Fetch, verify and atomically publish each archive (no replacement) ---

fetch_and_verify() {
  local project="$1" tag="$2" expected_digest="$3"
  local final="$CACHE_DIR/${project}-${tag}.tar.gz"

  if [[ -e "$final" || -L "$final" ]]; then
    [[ ! -L "$final" ]] || die "cached archive is a symlink, refusing: $final"
    [[ -f "$final" ]] || die "cached archive entry is not a regular file, refusing: $final"
    local have_digest
    have_digest="$(sha256sum "$final" | awk '{print $1}')"
    [[ "$have_digest" == "$expected_digest" ]] || die "cached archive for $project $tag has digest $have_digest, expected $expected_digest (not replacing; remove $final by hand to retry)"
    echo "$final"
    return 0
  fi

  local url="https://github.com/${GITHUB_ORG}/${project}/archive/refs/tags/${tag}.tar.gz"
  local tmp
  tmp="$(mktemp "$CACHE_DIR/.download.${project}.XXXXXX")"
  local cleanup_tmp=1
  trap_cleanup() { [[ "$cleanup_tmp" -eq 1 && -e "$tmp" ]] && rm -f "$tmp"; }
  trap trap_cleanup RETURN

  if ! curl -fsSL -o "$tmp" "$url"; then
    die "failed to fetch $project $tag from $url"
  fi

  local got_digest
  got_digest="$(sha256sum "$tmp" | awk '{print $1}')"
  if [[ "$got_digest" != "$expected_digest" ]]; then
    die "SHA-256 mismatch for $project $tag: got $got_digest, expected $expected_digest (cache not replaced)"
  fi

  # Atomic, no-clobber publish: a hard link fails with EEXIST if another
  # concurrent invocation already published this exact file name.
  if ln "$tmp" "$final" 2>/dev/null; then
    cleanup_tmp=1
    echo "$final"
    return 0
  fi

  # Lost the race (or a stale entry already exists): snapshot and verify
  # the winner's published entry instead of overwriting it.
  if [[ -f "$final" && ! -L "$final" ]]; then
    local other_digest
    other_digest="$(sha256sum "$final" | awk '{print $1}')"
    if [[ "$other_digest" == "$expected_digest" ]]; then
      echo "$final"
      return 0
    fi
    die "concurrent publish of $project $tag has digest $other_digest, expected $expected_digest (refusing, not replacing the other writer's entry)"
  fi
  die "failed to publish $project $tag to $final (and no usable existing entry)"
}

declare -A ARCHIVE_PATH=()
i=0
for project in "${PROJECTS[@]}"; do
  path="$(fetch_and_verify "$project" "${TAGS[$i]}" "${DIGESTS[$i]}")"
  ARCHIVE_PATH["$project"]="$path"
  i=$((i + 1))
done

# --- 4. Extract into a fresh private temporary tree for this invocation ------

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/bats-run.XXXXXX")"
cleanup_workdir() {
  rm -rf "$WORKDIR"
}
trap cleanup_workdir EXIT
trap 'cleanup_workdir; trap - INT; kill -INT $$' INT
trap 'cleanup_workdir; trap - TERM; kill -TERM $$' TERM

declare -A EXTRACTED=()
i=0
for project in "${PROJECTS[@]}"; do
  tag="${TAGS[$i]}"
  dest="$WORKDIR/$project"
  mkdir -p "$dest"
  # GitHub source tarballs for tag vX.Y.Z unpack to "<project>-X.Y.Z/".
  tar -xzf "${ARCHIVE_PATH[$project]}" -C "$dest" --strip-components=1
  EXTRACTED["$project"]="$dest"
  i=$((i + 1))
done

export BATS_LIB_PATH="$WORKDIR"
BATS_BIN="${EXTRACTED[bats-core]}/bin/bats"
[[ -x "$BATS_BIN" ]] || die "pinned bats-core binary missing or not executable: $BATS_BIN"

# --- 5. Refuse control characters in any suite/helper path before discovery -
#
# Bats miscounts declarations when a suite or helper path contains a control
# character (observed: a CR/LF/tab path reports "Executed 0 instead of
# expected N tests"). Refuse such paths ourselves, before bats ever sees
# them, with the offending path quoted so the control bytes cannot corrupt
# this diagnostic either.

quote_control_chars() {
  local s="$1" out="" i ch code
  for ((i = 0; i < ${#s}; i++)); do
    ch="${s:i:1}"
    printf -v code '%d' "'$ch"
    if ((code < 32 || code == 127)); then
      out+="$(printf '\\x%02x' "$code")"
    else
      out+="$ch"
    fi
  done
  printf '%s' "$out"
}

has_control_chars() {
  LC_ALL=C grep -qP '[\x00-\x1f\x7f]' <<<"$1"
}

check_path_for_control_chars() {
  local path="$1"
  if has_control_chars "$path"; then
    die "refusing suite/helper path containing a control character: \"$(quote_control_chars "$path")\""
  fi
}

for arg in "$@"; do
  [[ "$arg" == -* ]] && continue
  [[ -e "$arg" ]] || continue
  check_path_for_control_chars "$arg"
  if [[ -d "$arg" ]]; then
    while IFS= read -r -d '' found; do
      check_path_for_control_chars "$found"
    done < <(find "$arg" -print0)
  fi
done

exec "$BATS_BIN" "$@"
