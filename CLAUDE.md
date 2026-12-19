# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

This repository builds a Docker image for [privacyIDEA](https://github.com/privacyidea/privacyidea), an open-source authentication and authorization solution. The image is based on Python and installs privacyIDEA with gunicorn as the WSGI server. The same image also provides a maintenance scheduler role (`PI_CRON_MODE=true`), started as the separate `pi-cron` compose service behind the opt-in `cron` profile.

## Build Commands

```bash
make build           # Build Docker image locally (tag: mr-ssd/privacyidea:dev)
make run             # Build, create secrets, and run the privacyIDEA compose stack
make secrets         # Create missing or empty files under the git-ignored secrets/
make backup          # Write a verified archive under backups/ (ARGS="--encrypt" to encrypt)
make restore         # Restore from an archive: make restore FILE=backups/<archive> (ARGS="--secrets-only" seeds the archived secrets)
make cleanup-secrets # Delete the seven generated files and the make-owned secrets/.make staging
make test            # Run the full serial test suite: unit, render, structure, runtime, integration
make test-unit       # No-Docker unit/host tier, including test-wiring
make test-render     # Compose render tier (compose-secrets plus compose hardening suites)
make test-structure  # container-structure-test against the test image
make test-runtime    # Built-image runtime tier
make test-integration# Compose integration against a local SUT image (--pull never)
make test-backup-restore-mariadb  # amd64-only MariaDB backup-only check
make push            # Push dev image to registry
make cleanup         # Stop the pi, pi-cron and pi-db containers, keeping volumes and secret files
```

Non-test targets keep the owner-based `IMAGE` default and `IMAGE_TAG=dev`. Test targets default `IMAGE=privacyidea` and `IMAGE_TAG=test` (`TEST_IMAGE=privacyidea:test`) while accepting an explicit `IMAGE`/`IMAGE_TAG` override, pass `IMAGE` to scripts and `PI_IMAGE` to the integration stack, and never build or pull the SUT image. `make test-integration` refuses without a local SUT image or Compose 2.24+, uses a unique Compose project and `--pull never`; CI pre-pulls the digest-pinned `alpine` SUT helper image before calling it.

`make run` builds the image and starts `docker compose -f docker-compose.yml up --no-build pi`. The stack has no inline credentials: `docker-compose.yml` mounts seven files under the git-ignored `secrets/` directory and passes `*_FILE` variables, and `make secrets` creates the missing ones with mode `0644` in a `0700` directory without overwriting existing values. `make secrets` and `make cleanup-secrets` share exactly one `secrets/.lock` owner-PID lock, created in a single step, so a run either owns it outright or is refused and never writes inside a live lock. The owner records its PID but a refused run reads nothing inside the lock and reports the path only. A run refuses whenever it exists, live or dead, and only its owner or the operator removes it; there is no automatic staleness test and no `.lock.recover` directory, so an interrupted run's lock is cleared by hand with `rm -rf secrets/.lock` after both targets are stopped. Generation stages every temporary in its own reserved directory, `secrets/.make/`, and marks it with a `make-owned` marker in `secrets/.make/owner`; `make cleanup-secrets` deletes exactly the seven files and that marked staging directory, so operator files under `secrets/` — including ones whose names begin with a secret ID or with `.lock` — are left in place, a directory at `secrets/.make/` without the marker is refused and preserved, and a symlinked or non-directory `secrets/` or `secrets/.make/` is refused before anything is changed. A direct `docker compose up` therefore needs `make secrets` first. The stack publishes privacyIDEA on `127.0.0.1:8080` only, so it serves the host and no network interface; an optional `tls` profile adds a TLS-terminating `caddy` proxy that publishes host 80 and 443, holds the fixed address `10.95.0.2` on the `tls_proxy` network and forwards to `pi:8080`, and rendering the file needs Compose 2.24 because of the proxy's optional `env_file` (a replacing `!override` needs 2.25). After `make cleanup-secrets` or deleting `secrets/`, run `docker compose down -v` before `make run`: the retained database volumes still hold their first-initialization passwords. The image resolves `PI_SECRET_KEY_FILE`, `PI_PEPPER_FILE`, `PI_DB_PASSWORD_FILE` and `PI_ADMIN_PASSWORD_FILE` in `_privacyidea_common.sh` and refuses to start on a conflicting, missing, unreadable, empty or NUL-containing file.

Build with specific privacyIDEA version:
```bash
docker build --build-arg PI_VERSION=3.14 -t privacyidea:test .
```

## Architecture

### Multi-stage Dockerfile
- **Builder stage**: Creates a Python virtual environment at `/opt/privacyidea`, installs privacyIDEA and dependencies
- **Runtime stage**: Copies the venv from builder, sets up runtime user (`nobody`), exposes port 8080

### Container Lifecycle Phases
0. **role selection**: Only the exact string `PI_CRON_MODE=true` selects the scheduler. That path renders the configuration through the shared render boundary (secret resolution, URI assembly, template render), runs no hook, mount copy, bootstrap, schema upgrade or canary, and `exec`s `/opt/privacyidea/bin/python /usr/local/bin/pi-cron.py` as the tini child. Every other value runs the web phases below unchanged.
1. **pre-configure** (`/usr/local/privacyidea/scripts/pre-configure`): Scripts run before configuration
2. **configure**: Generates `pi.cfg` from template using environment variables
3. **pre-startup** (`/usr/local/privacyidea/scripts/pre-startup`): Scripts run before privacyIDEA starts
4. **encryption key verification**: `enckey-canary.py install` records `__enckey_canary_v1` when it is absent and `enckey-canary.py verify` refuses startup (exit 2) when the configured key does not match the database
5. **privacyIDEA startup**: Launches gunicorn with privacyIDEA

### Key Directories (in container)
- `/opt/privacyidea` - Python virtual environment and application code
- `/etc/privacyidea` - Runtime configuration
- `/data/privacyidea` - Data directory (SQLite DB, keys); the root stack's shared `pi_app_data` volume
- `/var/log/privacyidea` - Log files
- `/mnt/privacyidea` or `/etc/privacyidea/mount` - Mount point for user-provided files and scripts

### Entry Point Scripts
- `rootfs/usr/local/bin/privacyidea_entrypoint.sh` - Main entry point, orchestrates lifecycle
- `rootfs/usr/local/bin/configure_privacyidea.sh` - Generates config, creates DB tables, admin user, encryption keys
- `rootfs/usr/local/bin/enckey-canary.py` - Records and verifies the `__enckey_canary_v1` canary: exit 0 the key matches, 1 no canary (warn and serve), 2 mismatch or an incomplete check (refuse to start)
- `rootfs/usr/local/bin/pi-cron.py` - Maintenance scheduler role: crate-style UTC task table, single-instance directory `flock`, one readiness probe plus bootstrap-marker gate, process-group timeout and SIGTERM drain, and the fixed start/task/refusal log lines
- `rootfs/opt/privacyidea/audit_rotation.py` - Web-owned audit rotation: loaded-config destination validation, single-owner worker lock, supervised minimal-context child, and the fixed audit log lines
- `rootfs/opt/privacyidea/gunicorn_conf.py` - Gunicorn config with `post_worker_init` (starts worker-owned audit rotation) and `worker_exit` (drains the timer and releases the lock without an explicit unlock)
- `rootfs/usr/local/bin/_privacyidea_common.sh` - Shared functions for script execution

### Configuration Template
`rootfs/opt/templates/pi-config.template` is processed by envsubst to generate `/etc/privacyidea/pi.cfg`. Uses `$SQLALCHEMY_DATABASE_URI` which is constructed from `PI_DB_*` environment variables. `configure_privacyidea.sh` exposes that render as `render_privacyidea_config` and the full web preparation as `configure_privacyidea`; the scheduler sources the file with `_PRIVACYIDEA_RENDER_ONLY=true`, so both roles read the same rendered configuration and secret files.

### Database Support
Supports SQLite (default), MariaDB/MySQL, and PostgreSQL. The `SQLALCHEMY_DATABASE_URI` is constructed in `configure_privacyidea.sh` from `PI_DB_VENDOR`, `PI_DB_HOST`, `PI_DB_PORT`, `PI_DB_USER`, `PI_DB_PASSWORD`, `PI_DB_NAME`.

### Secrets
`PI_SECRET_KEY`, `PI_PEPPER`, `PI_DB_PASSWORD` and `PI_ADMIN_PASSWORD` may instead be delivered through their `_FILE` companions before the configuration is generated. The resolver in `_privacyidea_common.sh` strips trailing newlines, keeps the rest of the file verbatim, rejects NUL bytes and exits on every refusal; two routes set at once is a refusal. Required values (`PI_SECRET_KEY`, `PI_PEPPER`) have no defaults. The compose stacks deliver every credential this way, and `example/docker-compose-posgresql.yml` expects four operator-provisioned files under `secrets/` and builds from this checkout under the tag `privacyidea:example`.

## Testing

### Test harness and tiers
Tests run through the pinned bats harness in `tools/bats/` (`manifest`, `run.sh`, `report.py`): `bash tools/bats/run.sh <suite>` verifies and caches the four reviewed archives under git-ignored `tools/bats/.cache/`, runs a private extraction and prints named TAP scenarios; `tools/bats/report.py` validates a JUnit report against the suite's single-line literal `@test` declarations and preserves the runner status. Shared helpers live in `tests/helpers/load.bash` (ordered library loading, `require_tool`/`require_compose`/`require_image`, owned listener lifecycle and source-only runtime helper loading), `tests/helpers/compose.bash` (`check_inventory`, `check_render`, `check_health`) and `tests/helpers/runtime.bash` (owned built-image runtime fixtures, seeding, row reads, bounded readiness diagnostics and cleanup). New tests belong in the unit, render, structure, runtime or integration tier, use these shared helpers and per-scenario `@test` names, and never start a private assertion vocabulary or invoke another suite (the Compose integration driver/provisioned API pair is the recorded exception). Every tracked entry point must be wired to a declared check in `openspec/config.yaml` or an enabled pull-request CI step; a new declared check must also be registered in the guard's `EXPECTED_JOB` map (or `LOCAL_ONLY_CHECKS` for an intentionally local-only check) in `tools/openspec/check-wiring.mjs`. `node tools/openspec/check-wiring.mjs` is the `test-wiring` guard and fails on orphans, renames, nested dispatch, disabled/unknown conditions, missing matrix legs and linked paths; its known limit is that Make recipe bodies and tier membership are not structurally validated (CI-step/target checks and `make test` in CI cover most of the risk). No-Docker work runs in `make test-unit`; the full local suite is `make test`.

### Container Structure Tests
Defined in `structure-tests.yaml`, validates:
- Environment variables
- User (nobody) and workdir (/opt/privacyidea)
- Required files and directories exist, including the readiness probe `/usr/local/bin/privacyidea_healthcheck.sh` and the `/usr/bin/curl` it requests with
- Scripts have valid bash syntax (the readiness probe included, and `pi-cron.py` compilation)
- Binary permissions
- The scheduler script and the entrypoint's `PI_CRON_MODE` role selection before mount selection and hooks

Run with: `make test-structure` (uses the test default `privacyidea:test`, or pass `IMAGE`/`IMAGE_TAG`; the same command is declared `structure` and run by CI after the image build).

The compose secret contract is checked without an image or secret files: `bash tests/test-compose-secrets.sh` renders both operator compose files with a scrubbed environment (Docker Compose 2.24 or newer, because the proxy declares the optional `env_file` long form that 2.19–2.23 reject at load; the replacing `!override` needs 2.25) and exercises `make secrets` in a throwaway copy.

The compose hardening contract is checked through the shared predicates in `tests/helpers/compose.bash` (Docker Compose 2.24 or newer, refused up front by the helper/suite floor gate): the render suite (`bash tools/bats/run.sh tests/render/compose-hardening.bats`, 35 scenarios, declared `compose-hardening-render`) inventories every tracked compose-named YAML file, renders both operator stacks with every profile enabled, asserts escalation refusal, capability drop or a named measured exception (image-only services only), bounded `json-file` logging, the enabled readiness probe on `pi`/`privacyidea`, the exact `127.0.0.1:8080->8080/tcp` mapping, the default render omitting the profile-gated proxy and the named `tls` render limiting it to host 80->8080 and 443->8443, and — from the compose source parsed at `services.caddy` — one `env_file` item pairing `./caddy.env` with `required: false`, digest pin and `profiles: ["tls"]`. Its fail-closed cases (`bash tools/bats/run.sh tests/render/compose-hardening-cases.bats`, 46 scenarios, declared `compose-hardening-cases`) cover the mutations, guard contract and Git/environment independence. The built-image suite (`bash tools/bats/run.sh tests/runtime/compose-hardening.bats`, 6 scenarios, declared `compose-hardening-image`) runs the same predicates plus exact image `Config.Healthcheck` nanosecond comparison against `IMAGE` (default `privacyidea:test`), so run `make build IMAGE=privacyidea IMAGE_TAG=test` first. All three need Compose 2.24+, Git, jq and Python 3; the runtime one also needs the local image.

The shipped readiness probe is exercised without an image by `bash tools/bats/run.sh tests/unit/healthcheck-probe.bats` (16 scenarios, declared `healthcheck-probe`): it starts local loopback listeners via the shared helper and asserts success on `GUNICORN_PORT` and `GUNICORN_BIND`, proxy bypass, non-200 and connection-refused failures, the Unix-socket/foreign-host/empty/out-of-range refusals, and that an unusable `TMPDIR` still probes. TLS listener selection stays a recorded observation.

### Integration Tests
`docker-compose-test.yml` spins up the container and a test script (`run-tests.sh`) that waits for privacyIDEA to be ready and verifies the page title.

### Scheduler Runtime Test
`bash tests/test-pi-cron.sh` asserts the maintenance-scheduler contract against a built image: the start line and first tick on a bootstrapped volume, the refusal of a second instance and takeover after the holder stops, a task stopped at `PI_CRON_TASK_TIMEOUT`, a task finishing inside the stop grace period (exit 0) and one killed by grace expiry (exit 137, unfinished line, no completion), the four readiness refusals, and the scheduler's render/secret refusals (file-only success, conflicting routes, unreadable and empty files). It reads `IMAGE` (default `privacyidea:test`) and does not build the image, so run `make build IMAGE=privacyidea IMAGE_TAG=test` first. It is the declared `checks:` entry `pi-cron`, run at Apply and Verify; it is no longer a step in the `Test amd64`/`Test arm64` pull-request CI jobs.

### Web Audit Rotation Runtime Test
`bash tools/bats/run.sh tests/runtime/web-audit-rotation.bats` asserts the five retained web-owned audit rotation contracts against a built image as named scenarios: default SQLite rotation to the low watermark, loaded-override rotation of only its configured destination with the main database untouched, refusal of an external non-SQLite audit destination with unchanged SQLite and MariaDB rows, single-owner worker rotation with takeover after a clean exit, and a graceful drain that completes active rotation before exit and releases its lock. The suite uses the pinned harness and shared runtime helpers. It requires the harness host toolchain (Bash, Python 3, curl, tar, gzip, xz, sha256sum, mktemp, mv, ln, readlink, dirname, basename, cat, grep, sed and timeout; first use fetches the pinned archives, later runs use the cache), Docker, `privacyidea:test` built with `make build IMAGE=privacyidea IMAGE_TAG=test`, and a preloaded MariaDB fixture image selected by `MARIADB_IMAGE` (default `mariadb:10.11`; an explicit override must already exist locally). It reads `IMAGE` (default `privacyidea:test`) and never builds or pulls either image. It is the declared `checks:` entry `web-audit-rotation` and a step in the `Test amd64`/`Test arm64` CI jobs; CI pre-pulls `mariadb:10.11` in those jobs before the step.

### Canary Runtime Test
`bash tests/test-enckey-canary.sh` asserts the encryption-key canary exit-status contract against a built image: a fresh start serves and records the canary, a swapped key exits 2 without serving, a missing canary warns and is re-recorded, an unreadable effective configuration and an unreachable database refuse without leaking their paths or URI, a skipped bootstrap over an empty database refuses, and a `3.14.1` configuration import skips a supplied canary row. It reads `IMAGE` (default `privacyidea:test`) and does not build the image, so run `make build IMAGE=privacyidea IMAGE_TAG=test` first. It is the declared `checks:` entry `enckey-canary` and a step in the `Test amd64`/`Test arm64` CI jobs.

### Auto Update Runtime Test
`bash tools/bats/run.sh tests/runtime/auto-update.bats` asserts the `PI_AUTO_UPDATE` schema upgrade contract against a built image: a fresh SQLite start, a marker restart and a `PI_SKIP_BOOTSTRAP=true` start over an initialized database each resolve the migration directory from the installed `privacyidea` package, run `privacyidea-schema-upgrade` before the canary and gunicorn, and reach readiness. It reads `IMAGE` (default `privacyidea:test`) and does not build the image, so run `make build IMAGE=privacyidea IMAGE_TAG=test` first. It is the declared `checks:` entry `auto-update` and a step in the `Test amd64`/`Test arm64` CI jobs.

### Backup and Restore Round Trip
`bash tests/test-backup-restore.sh` backs up a stopped deployment, restores it into a fresh volume after deleting the host secret directory, and requires the restored deployment to answer `/healthz/readyz` with `"status": "ready"` while skipping bootstrap and verifying the archived key. It also asserts the refusal paths: an active writer (any web service, a scheduler with its profile omitted or restarting, a project container sharing the data mount, or one started while a restore verifies) in every mode including `--secrets-only` and `--force`, an ambiguous or invalid service selection, a missing, split or unsupported data mount or one that contradicts the stack, a held `backups/.lock`, `--encrypt` without its inputs, a crafted or tampered archive, a differing key or secret file, and an archive built for another database vendor. Anonymous and bind data mounts round-trip as well as the named one, and an archive written by the pre-change helper (`tools/fixtures/backup-f9dd56e.txt`, a verbatim copy) restores to readiness. `env BACKUP_RESTORE_VENDOR=mariadb bash tests/test-backup-restore.sh` runs a **backup-only** scenario against an external database (amd64-only as the declared `backup-restore-mariadb` check), including missing or unreadable inputs, private credential staging, and the refusal of a dump service that is missing, stopped, ambiguous or not granted the application's database secret. It reads `IMAGE` (default `privacyidea:test`) and does not build, so run `make build IMAGE=privacyidea IMAGE_TAG=test` first. It is the declared `checks:` entry `backup-restore`, uses `docker-compose-backup-test.yml` (named data volume, opt-in `cron` profile) under its own project names, derives every other variant as temporary YAML selected with `PI_COMPOSE_FILE`, and never reads or writes the operator's `secrets/`. Restore is **SQLite only**; an external-database archive is backed up and its secrets can be seeded, but loading that dump is a separate change. The operator runbook is `docs/backup-restore.md`, with the refusal reference in `README.md` → "Backup and restore". Stop every writer first (`docker compose stop pi pi-cron` on the shipped stack) and leave an external database running for the dump. The entry points are `make backup`, `make backup ARGS="--encrypt"`, `make restore FILE=<archive>`, `make restore … ARGS="--secrets-only"` for a rebuilt host, `--app-service` (both helpers), `--db-service` (backup), `PI_COMPOSE_FILE` and `AGE_RECIPIENT`. `scripts/recovery-lib.sh` holds the selection, mount and writer checks both helpers source. Restore proves the archived key against the archived database before writing (SQLite, throwaway volume), rolls the secret files and volume back when a later step fails, installs the three key files `0400`, and needs `jq` on the host. The data volume is resolved from the stopped application container, because its source depends on the stack: the root stack mounts the named volume `pi_app_data` at `/data/privacyidea` on `pi` and `pi-cron`, an operator override may replace it, and the PostgreSQL example uses the image's anonymous volume. Root deployments that predate `pi_app_data` migrate with `docs/app-state-migration.md`.

### CI/CD Workflow
`.github/workflows/ci.yml` runs Hadolint, actionlint and ShellCheck at error level on pull requests. ShellCheck is pinned to v0.12.0 from the reviewed archive (SHA-256 `28827970d4166f58329182a0593f506ea54b40e34f18414ff43392baff9dc754`, verified before extraction) and invoked directly over all tracked `.sh`, `.bash`, `.bats` and `prebuildfs/usr/sbin/install_packages` files. Separate Release input validation, Release promotion and Release refs jobs run `bash tools/bats/run.sh tests/unit/release-input.bats`, `bash tools/bats/run.sh tests/unit/release-promotion.bats` and `bash tests/test-release-refs.sh`. Promotion uses Bash, Git and jq with a local bare repository and a stubbed registry; the ref suite uses Bash and standard shell utilities. The OpenSpec validation job uses Node 22.24.0, runs `npm ci --engine-strict --prefix tools/openspec`, then runs `node tools/openspec/check-wiring.mjs`, `node tests/check-release-workflow-wiring.mjs`, `bash tools/openspec/run.sh validate --all --strict` and `bash tools/openspec/run.sh validate --archived`. Use that same setup locally for both wiring checks.

The Compose hardening render and Compose hardening cases jobs run the two image-free bats suites independently. The Readiness probe behaviour job runs `tests/unit/healthcheck-probe.bats`. Each native architecture job builds `privacyidea:test`, runs the DB URI contract mirror (`bash tests/test-db-uri-encoding.sh`), `make test-structure`, the runtime hardening bats suite, pulls the pinned `alpine:3.24` SUT helper image, runs `make test-integration`, then pulls `mariadb:10.11` for the web audit rotation refusal fixture and runs canary, backup/restore, web audit rotation (`bash tools/bats/run.sh tests/runtime/web-audit-rotation.bats`) and installed-version checks. The MariaDB backup-only variant runs on amd64. The declared `pi-cron` check runs at Apply and Verify locally and is not a pull-request CI step.

`.github/workflows/release.yml` runs on pushes to `main`, `v*` tags, and validated manual dispatches:
1. Validates the ref/version and supported floor before any credential exists
2. Builds one multi-platform index (amd64, arm64) and pushes it to a `sha-<12>` staging tag with SBOM and max provenance
3. Tests the staging digest natively on amd64 and arm64: structure tests, compose integration test, installed-version assertion, Trivy CRITICAL gate
4. Promotes the tested digest to version tags, `latest` (forward-only), or `edge` in a serialized publish job
5. Records published digests in the GitHub release

Tag semantics: version tags come only from release refs and are never overwritten; `main` writes `edge` and `sha-<12>`. See `README.md` for the consumer-facing table.

`.github/workflows/check-pi-version.yml` runs daily, creates missing `v*` tags for privacyIDEA releases at or above the support floor, dispatches `release.yml` explicitly (GITHUB_TOKEN tag pushes do not trigger workflows), verifies the queued run, and re-dispatches tags that have no GitHub release.

## Version Resolution
When `PI_VERSION=main` or empty, the builder stage fetches the latest version from PyPI using `curl` and `jq`.

## Gunicorn Configuration
`rootfs/opt/privacyidea/gunicorn_conf.py` is the gunicorn config file. Workers scale based on CPU cores (web_concurrency). Uses environment variables prefixed with `GUNICORN_`.

The web gate completes before Gunicorn calls `post_worker_init`; `rootfs/opt/privacyidea/audit_rotation.py` is imported by path relative to the config so a hook changing directory does not disable rotation. One worker owns `.pi_audit_rotation.lock`; `worker_exit` drains the timer and releases the lock. The scheduler runs the eight remaining tasks. Build with `make build IMAGE=privacyidea IMAGE_TAG=test`, preload the selected `MARIADB_IMAGE` (default `mariadb:10.11`) without pulling it in the suite, then run `bash tests/test-pi-cron.sh` and `bash tools/bats/run.sh tests/runtime/web-audit-rotation.bats`.
