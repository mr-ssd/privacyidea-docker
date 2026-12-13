#!/usr/bin/env bash
# Resolve the pinned OpenSpec CLI for this checkout and exec it.
#
# The CLI is installed from the committed lockfile on first use, so a fresh
# clone needs no manual preparation. The install writes only inside
# tools/openspec/ (the git-ignored node_modules, npm cache and log directory),
# is skipped only while the installed tree matches the committed manifests, and
# is repeated when either manifest changes so a stale tree is never executed.
set -euo pipefail

# The CLI writes telemetry/notice state under $XDG_CONFIG_HOME (or ~/.config);
# the checks must leave everything outside the checkout untouched.
export OPENSPEC_TELEMETRY=0
export DO_NOT_TRACK=1

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cli="${script_dir}/node_modules/.bin/openspec"
stamp="${script_dir}/node_modules/.openspec-manifest.sha256"

manifest_hash() {
    cat "${script_dir}/package.json" "${script_dir}/package-lock.json" |
        { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } |
        awk '{print $1}'
}

current=$(manifest_hash)

if [ ! -x "$cli" ] || [ ! -f "$stamp" ] || [ "$(cat "$stamp")" != "$current" ]; then
    echo "[openspec] Installing the pinned CLI from tools/openspec/package-lock.json" >&2
    NPM_CONFIG_CACHE="${script_dir}/.npm-cache" \
    NPM_CONFIG_LOGS_DIR="${script_dir}/.npm-logs" \
        npm ci --engine-strict --prefix "$script_dir" 1>&2
    printf '%s\n' "$current" > "$stamp"
fi

exec "$cli" "$@"
