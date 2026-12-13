#!/usr/bin/env bash
# Resolve the pinned OpenSpec CLI for this checkout and exec it.
#
# The CLI is installed from the committed lockfile on first use, so a fresh
# clone (or a close-out after a merge) needs no manual preparation.
# The install writes only to the git-ignored tools/openspec/node_modules and is
# reused by later runs.
set -euo pipefail

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cli="${script_dir}/node_modules/.bin/openspec"

if [ ! -x "$cli" ]; then
    echo "[openspec] Installing the pinned CLI from tools/openspec/package-lock.json" >&2
    npm ci --prefix "$script_dir"
fi

exec "$cli" "$@"
