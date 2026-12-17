#!/usr/bin/env bash
# Pinned, offline-after-first-use bats-core wrapper.
#
# Verifies the four rows in tools/bats/manifest (bats-core, bats-support,
# bats-assert, bats-file: "<project> <tag> <sha256>"), fetches each GitHub
# source tarball from github.com/bats-core/<project> on first use, caches the
# verified archive under the git-ignored tools/bats/.cache/, extracts a fresh
# private temporary tree per invocation, and runs the pinned bin/bats with the
# pinned helper libraries on BATS_LIB_PATH.
#
# Cache reads use no-follow directory/file opens and copy the opened bytes into
# a private descriptor snapshot; both the digest check and extraction consume
# only that snapshot. New downloads publish atomically without replacement.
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

for tool in bash curl tar gzip xz sha256sum mktemp mv ln readlink dirname basename cat grep sed python3; do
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

# --- 2. Validate the cache directory without following links ------------------

validate_cache_dir() {
  python3 - "$CACHE_DIR" <<'PY'
import os
import stat
import sys

path = sys.argv[1]


def open_cache_dir():
    try:
        return os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except FileNotFoundError:
        try:
            os.mkdir(path, 0o700)
        except FileExistsError:
            pass
        return os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)


try:
    fd = open_cache_dir()
except OSError as exc:
    try:
        info = os.lstat(path)
    except OSError:
        info = None
    if info is not None and stat.S_ISLNK(info.st_mode):
        print(f"cache directory is a symlink, refusing: {path}", file=sys.stderr)
    elif info is not None and not stat.S_ISDIR(info.st_mode):
        print(f"cache path exists and is not a directory: {path}", file=sys.stderr)
    else:
        print(f"cannot open cache directory {path}: {exc}", file=sys.stderr)
    sys.exit(1)
os.close(fd)
PY
}

validate_cache_dir

# --- 3. Snapshot or fetch each archive, then publish without replacement ----

snapshot_or_fetch() {
  local project="$1" tag="$2" expected_digest="$3" url="$4" snapshot="$5"
  python3 - "$CACHE_DIR" "$project" "$tag" "$expected_digest" "$url" "$snapshot" <<'PY'
import errno
import hashlib
import os
import secrets
import signal
import stat
import subprocess
import sys

cache_dir, project, tag, expected_digest, url, snapshot = sys.argv[1:7]


def _interrupted(signum, _frame):
    raise SystemExit(128 + signum)


signal.signal(signal.SIGINT, _interrupted)
signal.signal(signal.SIGTERM, _interrupted)
final_name = f"{project}-{tag}.tar.gz"


def fail(message):
    print(message, file=sys.stderr)
    sys.exit(1)


def open_cache_dir():
    try:
        return os.open(cache_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except FileNotFoundError:
        try:
            os.mkdir(cache_dir, 0o700)
        except FileExistsError:
            pass
        return os.open(cache_dir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)


def snapshot_from_fd(fd, destination):
    os.lseek(fd, 0, os.SEEK_SET)
    out_fd = os.open(destination, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
    try:
        while True:
            chunk = os.read(fd, 1024 * 1024)
            if not chunk:
                break
            view = memoryview(chunk)
            while view:
                written = os.write(out_fd, view)
                view = view[written:]
    finally:
        os.close(out_fd)


def open_regular_entry(dirfd, name):
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dirfd)
    except FileNotFoundError:
        return None
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            fail(f"cached archive is a symlink, refusing: {os.path.join(cache_dir, name)}")
        fail(f"could not open cached archive {os.path.join(cache_dir, name)}: {exc}")
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode):
        os.close(fd)
        fail(f"cached archive entry is not a regular file, refusing: {os.path.join(cache_dir, name)}")
    return fd


try:
    dirfd = open_cache_dir()
except OSError as exc:
    try:
        info = os.lstat(cache_dir)
    except OSError:
        info = None
    if info is not None and stat.S_ISLNK(info.st_mode):
        fail(f"cache directory is a symlink, refusing: {cache_dir}")
    if info is not None and not stat.S_ISDIR(info.st_mode):
        fail(f"cache path exists and is not a directory: {cache_dir}")
    fail(f"cannot open cache directory {cache_dir}: {exc}")

try:
    entry_fd = open_regular_entry(dirfd, final_name)
    if entry_fd is not None:
        try:
            snapshot_from_fd(entry_fd, snapshot)
        finally:
            os.close(entry_fd)
        sys.exit(0)

    # Absent entry: download to a private temporary file created in the cache
    # directory itself, verify before publishing, and publish via a no-clobber
    # hard link so concurrent identical publishers converge.
    temp_name = f".download.{project}.{os.getpid()}.{secrets.token_hex(8)}"
    temp_fd = os.open(temp_name, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dirfd)
    try:
        result = subprocess.run(["curl", "-fsSL", url], stdout=temp_fd, check=False)
        if result.returncode != 0:
            os.unlink(temp_name, dir_fd=dirfd)
            os.close(temp_fd)
            temp_fd = None
            fail(f"failed to fetch {project} {tag} from {url}")

        os.lseek(temp_fd, 0, os.SEEK_SET)
        digest = hashlib.sha256()
        while True:
            chunk = os.read(temp_fd, 1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
        got_digest = digest.hexdigest()
        if got_digest != expected_digest:
            os.unlink(temp_name, dir_fd=dirfd)
            os.close(temp_fd)
            temp_fd = None
            fail(
                f"SHA-256 mismatch for {project} {tag}: got {got_digest}, "
                f"expected {expected_digest} (cache not replaced)"
            )

        try:
            os.link(temp_name, final_name, src_dir_fd=dirfd, dst_dir_fd=dirfd, follow_symlinks=False)
            snapshot_from_fd(temp_fd, snapshot)
        except FileExistsError:
            # Another publisher won; never replace or delete its entry.
            os.unlink(temp_name, dir_fd=dirfd)
            os.close(temp_fd)
            temp_fd = None
            winner_fd = open_regular_entry(dirfd, final_name)
            if winner_fd is None:
                fail(
                    f"failed to publish {project} {tag} to {os.path.join(cache_dir, final_name)} "
                    "(and no usable existing entry)"
                )
            try:
                snapshot_from_fd(winner_fd, snapshot)
            finally:
                os.close(winner_fd)
        else:
            os.unlink(temp_name, dir_fd=dirfd)
            os.close(temp_fd)
            temp_fd = None
    finally:
        if temp_fd is not None:
            try:
                os.close(temp_fd)
            except OSError:
                pass
        try:
            os.unlink(temp_name, dir_fd=dirfd)
        except FileNotFoundError:
            pass
finally:
    os.close(dirfd)
PY
}

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/bats-run.XXXXXX")"
cleanup_workdir() {
  rm -rf "$WORKDIR"
}
trap cleanup_workdir EXIT
trap 'cleanup_workdir; trap - INT; kill -INT $$' INT
trap 'cleanup_workdir; trap - TERM; kill -TERM $$' TERM

SNAPSHOT_DIR="$WORKDIR/snapshots"
mkdir -m 700 "$SNAPSHOT_DIR"

declare -A SNAPSHOT_PATH=()
i=0
for project in "${PROJECTS[@]}"; do
  tag="${TAGS[$i]}"
  expected_digest="${DIGESTS[$i]}"
  snapshot="$SNAPSHOT_DIR/${project}-${tag}.tar.gz"
  url="https://github.com/${GITHUB_ORG}/${project}/archive/refs/tags/${tag}.tar.gz"
  snapshot_or_fetch "$project" "$tag" "$expected_digest" "$url" "$snapshot"
  got_digest="$(sha256sum "$snapshot" | awk '{print $1}')"
  if [[ "$got_digest" != "$expected_digest" ]]; then
    die "cached archive for $project $tag has digest $got_digest, expected $expected_digest (not replacing; remove $CACHE_DIR/${project}-${tag}.tar.gz by hand to retry)"
  fi
  SNAPSHOT_PATH["$project"]="$snapshot"
  i=$((i + 1))
done

# --- 4. Extract the private snapshots into a fresh temporary tree ------------

declare -A EXTRACTED=()
i=0
for project in "${PROJECTS[@]}"; do
  dest="$WORKDIR/$project"
  mkdir -p "$dest"
  # GitHub source tarballs for tag vX.Y.Z unpack to "<project>-X.Y.Z/".
  tar -xzf "${SNAPSHOT_PATH[$project]}" -C "$dest" --strip-components=1
  EXTRACTED["$project"]="$dest"
  i=$((i + 1))
done

export BATS_LIB_PATH="$WORKDIR"
BATS_BIN="${EXTRACTED[bats-core]}/bin/bats"
[[ -x "$BATS_BIN" ]] || die "pinned bats-core binary missing or not executable: $BATS_BIN"

# --- 5. Refuse control characters in any suite/helper path before discovery -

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
  local s="$1" i ch code
  for ((i = 0; i < ${#s}; i++)); do
    ch="${s:i:1}"
    printf -v code '%d' "'$ch"
    if ((code < 32 || code == 127)); then
      return 0
    fi
  done
  return 1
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

# --- 6. CI reporting: one Bats run, isolated raw streams, summary + annotations

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  suite_args=()
  for arg in "$@"; do
    [[ "$arg" == -* ]] && continue
    suite_args+=("$arg")
  done
  if [[ "${#suite_args[@]}" -ne 1 ]]; then
    die "CI reporting expects exactly one suite path, got ${#suite_args[@]}"
  fi
  REPORT_DIR="$(mktemp -d "$WORKDIR/report.XXXXXX")"
  RAW_STDOUT="$WORKDIR/raw.stdout"
  RAW_STDERR="$WORKDIR/raw.stderr"
  runner_status=0
  "$BATS_BIN" --formatter tap --report-formatter junit --output "$REPORT_DIR" "$@" \
    >"$RAW_STDOUT" 2>"$RAW_STDERR" || runner_status=$?
  report_status=0
  python3 "$SCRIPT_DIR/report.py" \
    --junit "$REPORT_DIR/report.xml" \
    --suite "${suite_args[0]}" \
    --runner-exit "$runner_status" \
    --annotations \
    --summary-file "$GITHUB_STEP_SUMMARY" \
    --stdout-file "$RAW_STDOUT" \
    --stderr-file "$RAW_STDERR" || report_status=$?
  if [[ "$report_status" -ne 0 ]]; then
    exit "$report_status"
  fi
  exit "$runner_status"
fi

local_args=()
has_formatter=0
for arg in "$@"; do
  case "$arg" in
    --formatter|-F|--formatter=*) has_formatter=1 ;;
  esac
done
if [[ "$has_formatter" -eq 0 ]]; then
  local_args+=(--formatter tap)
fi
runner_status=0
"$BATS_BIN" ${local_args[@]+"${local_args[@]}"} "$@" || runner_status=$?
exit "$runner_status"
