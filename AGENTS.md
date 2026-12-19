# AGENTS.md — project guide for coding agents

Commands and facts in this file were verified against the files named here; when code and README disagree, the code is the source of truth.

## What this repo is

A Docker image that packages privacyIDEA (installed from PyPI) on `python:3.14-slim`, targeting privacyIDEA 3.14 and newer (upstream removed the separate kerberos requirements file in 3.14, so none are installed). The Dockerfile (build) creates a Python virtualenv at `/opt/privacyidea` in a builder stage, then the runtime stage copies it, adds `tini`, and runs as the non-root user `nobody`. The image has two roles selected by `PI_CRON_MODE`: the web role serves with gunicorn, and `PI_CRON_MODE=true` runs the maintenance scheduler `rootfs/usr/local/bin/pi-cron.py` (Dockerfile:28–50). Configuration is env-var-only: `configure_privacyidea.sh` renders `pi.cfg` from `rootfs/opt/templates/pi-config.template` via `envsubst`, and both roles reuse that render — the scheduler draws only the render boundary (secret resolution, URI assembly, template render), not the bootstrap. Each role is `exec`'d as a direct child of tini so it receives Docker's SIGTERM.

## Commands that matter

From `Makefile` (default target is `help`):

```bash
make build           # docker build -t $(IMAGE):$(IMAGE_TAG) .
make run             # build + secrets, then docker compose -f docker-compose.yml up --no-build pi
make push            # docker push $(IMAGE):$(IMAGE_TAG)
make secrets         # create missing or empty files under secrets/, never overwrite
make cleanup-secrets # delete the seven secrets/ files and the make-owned secrets/.make staging under the same lock
make backup          # scripts/backup.sh: one verified archive under backups/ (ARGS="--encrypt" to encrypt)
make restore         # scripts/restore.sh FILE=<archive>: install a verified archive (ARGS="--force" to replace, ARGS="--secrets-only" to seed the archived secrets)
make cleanup         # docker compose stop pi pi-cron pi-db, keeping volumes and secret files
make test            # full serial suite: test-unit, test-render, test-structure, test-runtime, test-integration
make test-unit       # no-Docker unit/host tier, including test-wiring
make test-render     # Compose render tier (compose-secrets plus compose hardening suites)
make test-structure  # container-structure-test against the test image
make test-runtime    # built-image runtime tier
make test-integration  # Compose integration against a local SUT image (--pull never)
make test-backup-restore-mariadb  # amd64-only MariaDB backup-only check
```

Non-test targets keep the repository-owner image default and `IMAGE_TAG=dev`. Test targets default `IMAGE=privacyidea` and `IMAGE_TAG=test` (so `TEST_IMAGE=privacyidea:test`) while honouring an explicit `IMAGE`/`IMAGE_TAG` override; they pass `IMAGE` to scripts and `PI_IMAGE` to the integration stack, and never build or pull the SUT image. Callers that meant container-structure-test use `make test-structure`; `make test-integration` refuses without a local SUT image or Compose 2.24+, runs Compose with `--pull never` and a unique project, and expects the digest-pinned `alpine` SUT helper image to be present already (CI pulls that helper explicitly before the target).

`make run` needs `make secrets` for a direct `docker compose up`, and `make test-structure` requires container-structure-test on PATH. The compose stack has no inline defaults: `docker-compose.yml` mounts seven files under the git-ignored `secrets/` and passes `*_FILE` variables. `make secrets` and `make cleanup-secrets` share exactly one `secrets/.lock` owner-PID lock, created in a single step, so a run either owns it outright or is refused and never writes inside a live lock. The owner records its PID but a refused run reads nothing inside the lock and reports the path only. A run refuses whenever it exists, live or dead, and only its owner or the operator removes it; there is no automatic staleness test and no `.lock.recover` directory, so an interrupted run's lock is cleared by hand with `rm -rf secrets/.lock` after both targets are stopped. Generation stages every temporary in its own reserved directory, `secrets/.make/`, and marks it with a `make-owned` marker in `secrets/.make/owner`; `make cleanup-secrets` deletes exactly the seven files and that marked staging directory, so operator files under `secrets/` — including ones whose names begin with a secret ID or with `.lock` — are left in place, a directory at `secrets/.make/` without the marker is refused and preserved, and a symlinked or non-directory `secrets/` or `secrets/.make/` is refused before anything is changed. After `make cleanup-secrets` or deleting `secrets/`, run `docker compose down -v` before `make run`, because retained database volumes keep their first-initialization passwords.

CI pipeline in `.github/workflows/ci.yml` (pull requests only, no secrets):

```bash
docker build --build-arg PI_VERSION=${PI_VERSION} -t privacyidea:test .        # ci.yml test job
make test-structure                                                           # Container structure test (declared `structure`; CST v1.22.1)
docker pull alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf  # SUT helper fixture for --pull never
make test-integration                                                         # Compose integration (declared `compose-integration`)
bash tests/test-compose-secrets.sh                                             # ci.yml compose-secrets job (Compose 2.24+)
bash tools/bats/run.sh tests/unit/release-input.bats                           # Release input validation job
bash tools/bats/run.sh tests/unit/release-promotion.bats                       # Release promotion job (Bash, Git and jq; offline)
bash tests/test-release-refs.sh                                               # Release refs job (Bash and standard utilities; offline)
node tools/openspec/check-wiring.mjs                                          # OpenSpec job: declared `test-wiring`
node tests/check-release-workflow-wiring.mjs                                  # OpenSpec job: declared `release-workflow-wiring`
bash tools/bats/run.sh tests/render/compose-hardening.bats                     # Compose hardening render job (Compose 2.24+, Git, jq, Python 3)
bash tools/bats/run.sh tests/render/compose-hardening-cases.bats               # Compose hardening cases job (same prerequisites)
bash tools/bats/run.sh tests/runtime/compose-hardening.bats                    # Compose hardening image in each architecture job (plus built image)
bash tests/test-db-uri-encoding.sh                                             # Database URI encoding in each architecture job (Docker and built image)
bash tools/bats/run.sh tests/unit/healthcheck-probe.bats                       # ci.yml healthcheck-probe job (local listeners, no image)
bash tests/test-enckey-canary.sh                                               # ci.yml enckey-canary step (needs make build IMAGE=privacyidea IMAGE_TAG=test)
bash tools/bats/run.sh tests/runtime/auto-update.bats                          # ci.yml auto-update step (needs make build IMAGE=privacyidea IMAGE_TAG=test)
bash tests/test-pi-cron.sh                                                     # declared checks: pi-cron (run at Apply/Verify; no longer a ci.yml step)
docker pull mariadb:10.11                                                      # web-audit-rotation MariaDB fixture for the no-pull suite
bash tools/bats/run.sh tests/runtime/web-audit-rotation.bats                   # ci.yml web-audit-rotation step (declared check; five named scenarios)
bash tests/test-backup-restore.sh                                              # ci.yml round-trip step (needs make build IMAGE=privacyidea IMAGE_TAG=test)
env BACKUP_RESTORE_VENDOR=mariadb bash tests/test-backup-restore.sh            # ci.yml amd64 MariaDB step (declared `backup-restore-mariadb`)
```

`tests/test-pi-cron.sh` remains the declared `pi-cron` check run at Apply and Verify, but it is no longer a pull-request CI step; pull-request CI keeps the web-audit-rotation step above. The web audit rotation check requires the pinned runner host toolchain (Bash, Python 3, curl, tar, gzip, xz, sha256sum, mktemp, mv, ln, readlink, dirname, basename, cat, grep, sed and timeout; first use fetches the four pinned archives and later runs use the cache), Docker, a local `privacyidea:test` image built with `make build IMAGE=privacyidea IMAGE_TAG=test`, and a preloaded MariaDB fixture image selected by `MARIADB_IMAGE` (default `mariadb:10.11`; an explicit override must already exist locally). That suite never pulls either image; CI pre-pulls `mariadb:10.11` before its step on both architecture legs. CI lint runs the checksum-verified ShellCheck v0.12.0 binary (`28827970d4166f58329182a0593f506ea54b40e34f18414ff43392baff9dc754`) at `-S error` over tracked `.sh`, `.bash`, `.bats` and `prebuildfs/usr/sbin/install_packages` files.

The declared checks live in `openspec/config.yaml` (21 entries). The wrapper provisions the pinned CLI on first use. On a clean checkout, install the locked toolchain before running `test-wiring` and `release-workflow-wiring`. The OpenSpec validation job uses Node 22.24.0 for these steps. Run every command from the repository root; image-dependent runtime checks need `make build IMAGE=privacyidea IMAGE_TAG=test`, the backup/restore suite also needs jq, and web-audit-rotation needs the pinned runner host toolchain and a preloaded `MARIADB_IMAGE` (default `mariadb:10.11`) fixture without pulling it.

```bash
bash tools/openspec/run.sh validate --all --strict        # checks: openspec-validate
bash tools/openspec/run.sh validate --archived            # checks: openspec-validate-archived
node tools/openspec/check-wiring.mjs                      # checks: test-wiring (Node 22.24.0 + npm ci --engine-strict --prefix tools/openspec)
bash tools/bats/run.sh tests/unit/release-input.bats      # checks: release-input-tests
bash tools/bats/run.sh tests/unit/release-promotion.bats  # checks: release-promotion
bash tools/bats/run.sh tests/unit/healthcheck-probe.bats  # checks: healthcheck-probe (local listeners, no image)
bash tests/test-release-refs.sh                           # checks: release-refs-tests
node tests/check-release-workflow-wiring.mjs              # checks: release-workflow-wiring
bash tests/test-compose-secrets.sh                        # checks: compose-secrets (Compose 2.24+; the replacing !override needs 2.25)
bash tools/bats/run.sh tests/render/compose-hardening.bats        # checks: compose-hardening-render (no image)
bash tools/bats/run.sh tests/render/compose-hardening-cases.bats  # checks: compose-hardening-cases (no image)
make test-structure                                       # checks: structure (CST + built privacyidea:test)
bash tests/test-db-uri-encoding.sh                        # checks: database-uri-encoding (built privacyidea:test)
bash tools/bats/run.sh tests/runtime/compose-hardening.bats       # checks: compose-hardening-image (built privacyidea:test)
bash tests/test-enckey-canary.sh                          # checks: enckey-canary
bash tools/bats/run.sh tests/runtime/auto-update.bats     # checks: auto-update
bash tools/bats/run.sh tests/runtime/web-audit-rotation.bats  # checks: web-audit-rotation (five named scenarios; preload MariaDB)
bash tests/test-backup-restore.sh                         # checks: backup-restore
env BACKUP_RESTORE_VENDOR=mariadb bash tests/test-backup-restore.sh  # checks: backup-restore-mariadb (amd64 only)
bash tests/test-pi-cron.sh                                # checks: pi-cron (local only; not a PR CI step)
make test-integration                                     # checks: compose-integration (Compose 2.24+, local SUT image, --pull never)
npm audit --omit=dev --prefix tools/openspec              # ci.yml openspec job
```

The committed skills invoke `openspec` from `PATH`; put the pinned binary first with `export PATH="$PWD/tools/openspec/node_modules/.bin:$PATH"` so a skill never picks up a host-global copy.

Release pipeline in `.github/workflows/release.yml` (push to `main`, `v*` tags, validated manual dispatch): builds one multi-platform staging index, tests the exact digest natively on amd64 and arm64, then promotes it in a serialized publish job. Manual dispatch is `channel=release` on a `v*` tag (with matching `pi_version`) or `channel=edge` on `main`; routing and rejection messages live in `.github/scripts/resolve-release-input.sh` and are tested by `bash tools/bats/run.sh tests/unit/release-input.bats`. Lint is hadolint with `failure-threshold: error`, ShellCheck at `error`, and actionlint. Version tags come only from release refs; `main` publishes `edge` and `sha-<12>`. Trivy is a blocking CRITICAL gate with `ignore-unfixed` and `.trivyignore` exceptions. `.github/workflows/check-pi-version.yml` runs daily, creates missing `v*` tags at or above the 3.14 floor, dispatches release.yml, verifies the queued run, and re-dispatches tags that have no GitHub release.

## Repository map

```text
Dockerfile                 multi-stage build; venv at /opt/privacyidea, nobody, tini, VOLUME /data/privacyidea (Dockerfile:1–50)
docker-compose.yml         demo stack: pi + mariadb (pi-db), wordpress + mariadb (wp-db), and opt-in pi-cron; pi and pi-cron share the named volume pi_app_data at /data/privacyidea; secrets come from seven files under secrets/ through *_FILE variables; publishes pi loopback-only on 127.0.0.1:8080, wordpress 8081 and loopback-only 3306/3307; an optional `tls` profile adds a TLS-terminating `caddy` proxy that publishes host 80 and 443, holds the fixed address 10.95.0.2 on the `tls_proxy` network and runs with every capability dropped
docker-compose-test.yml    test stack: pi-app (build with PI_VERSION=main) + sut running ./run-tests.sh (docker-compose-test.yml:1–19); keeps inline values as the CI fixture
docker-compose-backup-test.yml  round-trip fixture: named /data/privacyidea volume plus a MariaDB service, so the backup/restore check can address the data volume and run a backup-only external-database scenario, plus an opt-in `cron` profile that stands in for a running scheduler; the check derives every other variant as temporary YAML selected with PI_COMPOSE_FILE; not a supported deployment
Makefile                   build/push/run/secrets/backup/restore/cleanup-secrets/cleanup/test-* tier targets and help; secrets generation over the seven root IDs, staged in secrets/.make/ under the shared lock
scripts/                   backup.sh: verified archive of the database, keys, marker and required secrets; restore.sh: verify-then-install restore with force gates; recovery-lib.sh: target selection, data-mount and stopped-writer checks sourced by both; the stack comes from PI_COMPOSE_FILE
backups/                   git-ignored archives written by make backup (0700 directory, 0600 files); never committed or built into the image
secrets/                   generated, git-ignored dev secret files (0700 directory, 0644 files); never committed or built into the image
requirements.txt           psycopg2==2.9.10, gunicorn==23.0.0 (added to the venv)
structure-tests.yaml       schemaVersion 2.0.0 (CI runs container-structure-test v1.22.1): metadata (env defaults, user nobody, workdir, entrypoint, port 8080, volume), file existence/permissions (including the readiness probe and the `curl` it uses), bash -n syntax checks, logging/audit template assertions
run-tests.sh               integration check: waits for pi-app:8080, checks /healthz/readyz HTTP 200 and status "ready", then follows / redirect to /app/v2/ and checks privacyIDEA page content
tests/                     helpers/load.bash: ordered bats helper loading, require_tool/require_compose/require_image, owned listener lifecycle and source-only runtime helper loading; helpers/compose.bash: shared compose-hardening predicates (check_inventory, check_render, check_health); helpers/runtime.bash: shared built-image runtime fixture ownership, seeding, row reads, bounded readiness and cleanup; unit/: bats suites release-input.bats (32 scenarios), release-promotion.bats (8), healthcheck-probe.bats (16); render/: compose-hardening.bats (35) and compose-hardening-cases.bats (46); runtime/compose-hardening.bats (6), web-audit-rotation.bats (5 named scenarios) and auto-update.bats (4); legacy scripts still in the tree: test-release-refs.sh, test-compose-secrets.sh, test-db-uri-encoding.sh, test-pi-cron.sh, test-enckey-canary.sh, test-backup-restore.sh, integration-provisioned-api.sh; check-release-workflow-wiring.mjs: YAML wiring and refusal fixtures; tools/bats/: pinned bats-core/helper manifest, verified wrapper and report.py; tools/openspec/check-wiring.mjs: declared-check/CI wiring guard
README.md                  user-facing docs (partially drifted — see below)
CLAUDE.md                  Claude-Code-specific guide (partially drifted — see below)
prebuildfs/                /usr/sbin/install_packages helper sourced at Dockerfile:39/41
rootfs/usr/local/bin/      privacyidea_entrypoint.sh, configure_privacyidea.sh, pi-cron.py, enckey-canary.py, privacyidea_healthcheck.sh, _privacyidea_common.sh
rootfs/opt/privacyidea/    audit_rotation.py, gunicorn_conf.py, pi-logging.yml
rootfs/opt/templates/      pi-config.template
example/                   docker-compose-posgresql.yml
.github/workflows/         ci.yml (PR CI), release.yml (release pipeline), check-pi-version.yml (daily tag sync)
.github/scripts/           resolve-release-input.sh: release.yml dispatch ref/channel/version routing and rejection messages
docs/release-runbook.md    release preconditions, manual dispatch targets, partial-publication recovery, latest repair, retention
```

## Runtime contract

Startup chain, in order, all inside the container (files under `rootfs/`, copied to their container paths by Dockerfile:47):

```text
tini (Dockerfile:50 ENTRYPOINT)
  └─ /usr/local/bin/privacyidea_entrypoint.sh        rootfs/usr/local/bin/privacyidea_entrypoint.sh
      ├─ PI_CRON_MODE=true: _PRIVACYIDEA_RENDER_ONLY=. configure_privacyidea.sh  (render only: secrets, URI, template)
      │    └─ exec /opt/privacyidea/bin/python /usr/local/bin/pi-cron.py          (scheduler role; no hooks, mount copy, bootstrap, schema upgrade or canary)
      └─ web role (any other PI_CRON_MODE value):
          ├─ execute_scripts /usr/local/privacyidea/scripts/pre-configure   (helper: _privacyidea_common.sh:3)
          ├─ execute_scripts /usr/local/privacyidea/scripts/pre-startup
          ├─ source configure_privacyidea.sh                                (render, then prestart_privacyidea)
          │    ├─ generate_pi_config: build SQLALCHEMY_DATABASE_URI from PI_DB_*, envsubst template → /etc/privacyidea/pi.cfg, rewrite log level/file in pi-logging.yml
          │    └─ prestart_privacyidea: copy ${PI_MOUNT_DIR}/files into PI_HOME, run ${PI_MOUNT_DIR}/scripts, then bootstrap tables/keys/admin once (marker in PI_DATA_DIR), unless PI_SKIP_BOOTSTRAP is true; PI_AUTO_UPDATE upgrades schema when initialized
          ├─ /usr/local/bin/enckey-canary.py install, then verify           (records __enckey_canary_v1 when absent, exits 2 on a key mismatch or incomplete check, continues on the status-1 warning)
          └─ exec gunicorn -c /opt/privacyidea/gunicorn_conf.py "privacyidea.app:create_app(...)"    (with --certfile/--keyfile if /etc/privacyidea/server.{key,crt} exist; post_worker_init starts worker-owned audit rotation and worker_exit drains it and releases .pi_audit_rotation.lock)
```

The `exec` replaces the shell, making gunicorn (or the scheduler) a direct child of tini (PID 1), so Docker's SIGTERM reaches the role process. Do not replace either handoff with a foreground child shell.

Mount scripts under `${PI_MOUNT_DIR}/scripts/*.sh` are sourced into the entrypoint shell by `_privacyidea_common.sh:3`, not run in a subshell. A hook that calls `exit` terminates container startup; a failing command aborts startup via `set -e`; exported variables are available to later stages.

## Configuration surface

Only environment variables; there is no dotenv loader in the image. Families:

| Family | Variables | Where they act |
| :-- | :-- | :-- |
| Bootstrap | `PI_SKIP_BOOTSTRAP`, `PI_AUTO_UPDATE` | `prestart_privacyidea` in configure_privacyidea.sh:205–223 (marker tracks first bootstrap; skip=true forces skipping), :297–310 (auto-update upgrades schema when initialized, including skip=true); Dockerfile ENV defaults |
| Database | `PI_DB_VENDOR`, `PI_DB_NAME`, `PI_DB_HOST`, `PI_DB_USER`, `PI_DB_PASSWORD`, `PI_DB_ARGS` (+ `PI_DB_PORT`, `SQLALCHEMY_DATABASE_URI` override) | configure_privacyidea.sh:51–103 builds SQLAlchemy URI; `PI_DB_PASSWORD` is the plain password, percent-encoded exactly once with jq at :28–31; `PI_DB_ARGS` is comma-separated `key=value` pairs, commas become `&`, and values are inserted verbatim without URL-encoding (avoid `&`, `=`, `%`, `,`, and spaces inside values); template renders URI at pi-config.template:18 |
| Secrets | `PI_SECRET_KEY`, `PI_PEPPER` (+ `PI_SECRET_KEY_FILE`, `PI_PEPPER_FILE`; the `_FILE` companions also exist for `PI_DB_PASSWORD` and `PI_ADMIN_PASSWORD`) | `resolve_secret_file` in _privacyidea_common.sh resolves a file into its variable before configure_privacyidea.sh:308–315 resolves and checks required values before :318 renders the config; pi-config.template:5–13 keeps the application-level guard; startup refuses on both routes set, an empty path, a missing/unreadable/non-regular file, an empty value or a NUL byte; generated under secrets/ by `make secrets` |
| Admin | `PI_ADMIN_USER`, `PI_ADMIN_PASSWORD` | configure_privacyidea.sh:272–290; admin is created only on first bootstrap; required for non-SQLite, defaults admin/privacyidea for SQLite |
| Paths | `PI_DATA_DIR`, `PI_CFG_DIR`, `PI_CFG_FILE`, `PI_HOME`, `PI_MOUNT_DIR` | Dockerfile ENV (31–37); PI_MOUNT_DIR set to /etc/privacyidea/mount or /mnt/privacyidea at privacyidea_entrypoint.sh:15–21; used for file copy/script hooks (configure_privacyidea.sh:169–196) |
| Logging | `PI_LOGLEVEL`, `PI_LOGFILE`, `PI_LOGCONFIG` | app logs go to stdout via the `console` handler by default; `PI_LOGFILE` set to a real path switches the logger to the rotating `file` handler (configure_privacyidea.sh:120–164); template reads the values at pi-config.template:31–33 |
| TLS | `PI_SSLPORT` + mounted `/etc/privacyidea/server.key` / `server.crt` | gunicorn bind at privacyidea_entrypoint.sh:39–50 (default 8443; only bound when both files exist) |
| Application | `PI_BASE_URL` | read at runtime by pi-config.template:42; base URL for token enrollment/reset links and external redirects |
| Scheduler | `PI_CRON_*` (16 variables: `PI_CRON_MODE`, task toggles, `PI_CRON_TASK_TIMEOUT`, audit hour/interval/watermarks/age/chunk size, `PI_CRON_AUTHLOG_AGE`) | read by the service owning the task; schedules, retention and defaults are in README "Maintenance scheduler (`pi-cron`)" and the `maintenance-scheduler` spec |

gunicorn tuning uses the `GUNICORN_*` variables that `rootfs/opt/privacyidea/gunicorn_conf.py` actually reads (see drift section before trusting README).

## Persistence

- `/data/privacyidea` — declared VOLUME (Dockerfile:49); holds `privacyidea.db` for SQLite (configure_privacyidea.sh:95), the `.privacyidea_initialized` bootstrap marker (configure_privacyidea.sh:205–210,292), and `/data/privacyidea/keys/` (encfile, private.pem/public.pem; configure_privacyidea.sh:201–203).
- The root `docker-compose.yml` mounts the named volume `pi_app_data` there on both `pi` and `pi-cron`; an override must name both services. The PostgreSQL example and a standalone container without a mount fall back to the image's anonymous volume. Root deployments that predate `pi_app_data` migrate with `docs/app-state-migration.md` before the updated stack starts.
- `/etc/privacyidea` — runtime config `pi.cfg` and TLS material; chowned to nobody (Dockerfile:42–43) but not a declared volume.
- The image chowns `/data/privacyidea` and `/etc/privacyidea` to `nobody` at build time; bind mounts and reused named volumes do not inherit this ownership. If another UID owns a mount, `nobody` cannot write: SQLite startup fails with `PI_DATA_DIR ... is not writable`, and external-DB key/config writes fail. Use a fresh named volume (which copies ownership on first use) or pre-chown a bind mount to the `nobody` UID.
- External DB — MariaDB/PostgreSQL via `PI_DB_VENDOR` + the `PI_DB_*` variables; reference stacks use official images (`mariadb:10.11`, `postgres:14`) with their standard env vars (docker-compose.yml:4–30).
- Recovery lives in `scripts/backup.sh` and `scripts/restore.sh` (`make backup` for any supported vendor and `make restore FILE=<archive>` for SQLite; `ARGS="--secrets-only"` seeds the archived secrets for any archive vendor before a fresh external database initializes, but external-database restore is a separate change); the runbook is `docs/backup-restore.md`, with the refusal reference in `README.md` → "Backup and restore". Both scripts need `jq` on the host. Before staging or writing anything, including with `--secrets-only` and `--force`, they refuse unless every web (selected or not), scheduler (`PI_CRON_MODE=true`) and same-mount container of the compose project is stopped; on the shipped stack drain with `docker compose stop pi pi-cron` and leave `pi-db` up for a dump. `--app-service` selects the web service when a stack defines several. `--db-service` (backup only) selects the service that runs the dump client, which must hold the application's database password secret. The web container's actual mount at `/data/privacyidea` must be a single volume or bind mount that agrees with any mount its service declares. The archive holds the database and its keys together, the bootstrap marker and the application secret files. The root stack mounts the named volume `pi_app_data`, so `docker compose stop` (not `down`) keeps the application container through which the scripts resolve it, and a stack with no container gets one with `docker compose create <app>`, which creates the container without running bootstrap. The PostgreSQL example and a standalone container use the image's anonymous volume. Root deployments that predate `pi_app_data` migrate with `docs/app-state-migration.md` before the updated stack starts.

## Conventions in force

- Shell: `set -e` only, no `pipefail`/`-u` (privacyidea_entrypoint.sh:2, configure_privacyidea.sh:2); mixed `function name {}` and `name() {}` styles in the same file (e.g. configure_privacyidea.sh:20 vs _privacyidea_common.sh:3). Keep new code consistent with whichever form sits nearest.
- Dockerfile: global ARGs declared before the first FROM, re-declared inside each stage (Dockerfile:1–7, 28–29); defaults in one multi-key ENV block (31–37); layer ordering installs runtime packages and chowns before `USER nobody`.
- Docs: user-facing docs live as tables in README.md (Environment variables, gunicorn variables); CLAUDE.md carries architecture and testing notes for Claude sessions.
- Commits: recent history uses gitmoji + imperative subject; no format is enforced by CI or hooks.

## Known verified drift (documented; do not fix silently)

None currently. The former `PI_DB_PASSWORD` double-encoding note was a contract, not a defect: input is the plain password, percent-encoded exactly once at configure_privacyidea.sh:32 (see the Database row above and tests/test-db-uri-encoding.sh).

## Working rules for agents

- Follow the change flow in `README.md` → "Change flow": Direct, Standard or Large, then Proposal Review → Apply → Verify → Archive, on one branch and one draft pull request. Behaviour changes go through the OpenSpec specs, and the `OpenSpec validation` job (`npm ci --engine-strict --prefix tools/openspec`, `npm audit --omit=dev`, then the two `openspec validate` commands above) must pass before a pull request is ready; only the Coordinator marks it ready, and only the maintainer merges.
- For the OpenSpec validation checks, `bash tools/openspec/run.sh …` installs the pinned CLI from the committed lockfile into the git-ignored `tools/openspec/` paths when the tree is absent or stale, and reinstalls when either manifest changes. No `post_merge:` step is declared, so the close-out after a merge is merge confirmation.
- Read the code, not the README, to determine behaviour; treat README/CLAUDE.md claims as needing verification (see drift above).
- Configuration/data-plane changes go through environment variables and `pi-config.template` (or new `PI_*` keys read there) — not edits to generated runtime files.
- The image declares a `HEALTHCHECK` that runs `/usr/local/bin/privacyidea_healthcheck.sh` (the `curl` installed at `Dockerfile:61` is its request client), `docker-compose.yml` and `example/docker-compose-posgresql.yml` mirror that probe on `pi`/`privacyidea`, and the probe follows the listener the entrypoint serves (TLS on `PI_SSLPORT`, otherwise `GUNICORN_PORT`, with `GUNICORN_BIND` overriding). Change all of them together with `structure-tests.yaml`, `tests/helpers/compose.bash`, `tests/render/compose-hardening.bats`, `tests/render/compose-hardening-cases.bats` and `tests/runtime/compose-hardening.bats`; never add a healthcheck that does not exist or leave one of the three out of step.
- Tests use the pinned bats harness: `bash tools/bats/run.sh <suite>` provisions the four archives in `tools/bats/manifest` (SHA-256 verified, cached under git-ignored `tools/bats/.cache/`) and runs TAP locally; `tools/bats/report.py` validates JUnit reports against single-line literal `@test` declarations and preserves runner status. Tiers are unit/host (`make test-unit`, no Docker), render (`make test-render`), structure (`make test-structure`), runtime (`make test-runtime`) and integration (`make test-integration`); `make test` runs them serially. New tests must use `tests/helpers/load.bash` and the shared predicates in `tests/helpers/compose.bash` (or the shared runtime fixtures in `tests/helpers/runtime.bash` for built-image runtime cases), declare a tier, report every scenario by name and avoid a private mini-harness. No suite invokes another suite (the Compose integration driver/provisioned API pair is the recorded exception). Every tracked test entry point must be wired to a declared check or enabled PR CI step: `node tools/openspec/check-wiring.mjs` (`test-wiring`) rejects orphans, renames, nested dispatch, disabled/unknown conditions, missing matrix legs and linked paths. Declared checks live in `openspec/config.yaml`, and CI calls the same entry point as the declaration. A new declared check must also be registered in the guard's `EXPECTED_JOB` map (or `LOCAL_ONLY_CHECKS` for an intentionally local-only check) in `tools/openspec/check-wiring.mjs`. Known guard limit (recorded as a maintainer follow-up): Make recipe bodies and tier membership are not structurally validated; the CI-step/target checks and `make test` in CI cover most of the risk.
- ShellCheck is pinned to v0.12.0 in CI from the reviewed archive (SHA-256 `28827970d4166f58329182a0593f506ea54b40e34f18414ff43392baff9dc754`), installed only after checksum verification and run at `-S error` over tracked `.sh`, `.bash`, `.bats` and `prebuildfs/usr/sbin/install_packages` files.
- Keep the image non-root (`USER nobody`, Dockerfile:44) and keep both `exec`-based handoffs (gunicorn for the web role, pi-cron.py for the scheduler) so SIGTERM reaches the role process, not a shell wrapper.

## Pointers

- `.opencode/context/project-intelligence/` — detailed code patterns, naming table, and security requirements (owns the excerpt-level detail; this file stays high-level).
- `README.md` — user-facing build/run/config documentation.
- `CLAUDE.md` — Claude-specific guide; useful entry points but partially drifted (listed above).

The web gate completes before Gunicorn calls `post_worker_init`. One worker owns `rootfs/opt/privacyidea/audit_rotation.py` through `.pi_audit_rotation.lock`; `worker_exit` drains the timer. The scheduler runs the eight remaining tasks. Build with `make build IMAGE=privacyidea IMAGE_TAG=test`, then run `bash tests/test-pi-cron.sh` and `bash tools/bats/run.sh tests/runtime/web-audit-rotation.bats` (with the preloaded `MARIADB_IMAGE` fixture).
