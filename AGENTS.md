# AGENTS.md — project guide for coding agents

Commands and facts in this file were verified against the files named here; when code and README disagree, the code is the source of truth.

## What this repo is

A Docker image that packages privacyIDEA (installed from PyPI) on `python:3.14-slim`, targeting privacyIDEA 3.14 and newer (upstream removed the separate kerberos requirements file in 3.14, so none are installed). The Dockerfile (build) creates a Python virtualenv at `/opt/privacyidea` in a builder stage, then the runtime stage copies it, adds `tini`, and runs as the non-root user `nobody`. The image has two roles selected by `PI_CRON_MODE`: the web role serves with gunicorn, and `PI_CRON_MODE=true` runs the maintenance scheduler `rootfs/usr/local/bin/pi-cron.py` (Dockerfile:28–50). Configuration is env-var-only: `configure_privacyidea.sh` renders `pi.cfg` from `rootfs/opt/templates/pi-config.template` via `envsubst`, and both roles reuse that render — the scheduler draws only the render boundary (secret resolution, URI assembly, template render), not the bootstrap. Each role is `exec`'d as a direct child of tini so it receives Docker's SIGTERM.

## Commands that matter

From `Makefile` (default target is `help`, Makefile:226):

```bash
make build           # docker build -t $(IMAGE):$(IMAGE_TAG) .  (Makefile:114)
make run             # build + secrets, then docker compose -f docker-compose.yml up --no-build pi (Makefile:183)
make push            # docker push $(IMAGE):$(IMAGE_TAG) (Makefile:117)
make secrets         # create missing or empty files under secrets/, never overwrite (Makefile:120)
make cleanup-secrets # delete the seven secrets/ files and the make-owned secrets/.make staging under the same lock (Makefile:197)
make backup          # scripts/backup.sh: one verified archive under backups/ (ARGS="--encrypt" to encrypt)
make restore         # scripts/restore.sh FILE=<archive>: install a verified archive (ARGS="--force" to replace, ARGS="--secrets-only" to seed the archived secrets)
make cleanup         # docker compose stop pi pi-cron pi-db, keeping volumes and secret files (Makefile:220)
make test            # container-structure-test test --image $(IMAGE):$(IMAGE_TAG) --config structure-tests.yaml (Makefile:223)
```

`make run` needs `make secrets` for a direct `docker compose up` and requires container-structure-test on PATH for `make test`. The compose stack has no inline defaults: `docker-compose.yml` mounts seven files under the git-ignored `secrets/` and passes `*_FILE` variables. `make secrets` and `make cleanup-secrets` share exactly one `secrets/.lock` owner-PID lock, created in a single step, so a run either owns it outright or is refused and never writes inside a live lock. The owner records its PID but a refused run reads nothing inside the lock and reports the path only. A run refuses whenever it exists, live or dead, and only its owner or the operator removes it; there is no automatic staleness test and no `.lock.recover` directory, so an interrupted run's lock is cleared by hand with `rm -rf secrets/.lock` after both targets are stopped. Generation stages every temporary in its own reserved directory, `secrets/.make/`, and marks it with a `make-owned` marker in `secrets/.make/owner`; `make cleanup-secrets` deletes exactly the seven files and that marked staging directory, so operator files under `secrets/` — including ones whose names begin with a secret ID or with `.lock` — are left in place, a directory at `secrets/.make/` without the marker is refused and preserved, and a symlinked or non-directory `secrets/` or `secrets/.make/` is refused before anything is changed. After `make cleanup-secrets` or deleting `secrets/`, run `docker compose down -v` before `make run`, because retained database volumes keep their first-initialization passwords.

CI pipeline in `.github/workflows/ci.yml` (pull requests only, no secrets):

```bash
docker build --build-arg PI_VERSION=${PI_VERSION} -t privacyidea:test .        # ci.yml test job
container-structure-test test --image privacyidea:test --config structure-tests.yaml   # CST v1.22.1 installed in CI
docker compose --file docker-compose-test.yml up --no-build --exit-code-from sut --timeout 120
docker compose --file docker-compose-test.yml down -v
bash tests/test-compose-secrets.sh                                             # ci.yml compose-secrets job (Compose 2.24+)
bash tests/test-release-promotion.sh                                          # Release promotion job (Bash, Git and jq; offline)
bash tests/test-release-refs.sh                                               # Release refs job (Bash and standard utilities; offline)
bash tests/test-compose-hardening.sh --no-image                                # Compose hardening render job (Compose 2.24+, Git, jq and Python 3)
bash tests/test-compose-hardening-cases.sh                                     # Compose hardening cases job (same prerequisites)
bash tests/test-compose-hardening.sh                                           # Compose hardening image in each architecture job (same prerequisites plus built image)
bash tests/test-db-uri-encoding.sh                                             # Database URI encoding in each architecture job (Docker and built image)
bash tests/test-healthcheck-probe.sh                                           # ci.yml healthcheck-probe job (local listeners, no image)
bash tests/test-enckey-canary.sh                                               # ci.yml enckey-canary step (needs make build IMAGE=privacyidea IMAGE_TAG=test)
bash tests/test-pi-cron.sh                                                     # declared checks: pi-cron (run at Apply/Verify; no longer a ci.yml step)
bash tests/test-web-audit-rotation.sh                                         # ci.yml web-audit-rotation step (same image prerequisite)
bash tests/test-backup-restore.sh                                              # ci.yml round-trip step (needs make build IMAGE=privacyidea IMAGE_TAG=test)
BACKUP_RESTORE_VENDOR=mariadb bash tests/test-backup-restore.sh                # ci.yml amd64 MariaDB step
```

`tests/test-pi-cron.sh` remains the declared `pi-cron` check run at Apply and Verify, but it is no longer a pull-request CI step; pull-request CI keeps the web-audit-rotation step above.

The declared checks live in `openspec/config.yaml`. The wrapper provisions the pinned CLI on first use. On a clean checkout, install the locked toolchain before running the release workflow wiring check. The OpenSpec validation job uses Node 22.24.0 for these steps.

```bash
bash tools/openspec/run.sh validate --all --strict        # checks: openspec-validate
bash tools/openspec/run.sh validate --archived            # checks: openspec-validate-archived
bash tests/test-release-input.sh                          # checks: release-input-tests
bash tests/test-release-promotion.sh                      # checks: release-promotion
bash tests/test-release-refs.sh                           # checks: release-refs-tests
npm ci --engine-strict --prefix tools/openspec             # Node 22.24.0, prerequisite for release-workflow-wiring
node tests/check-release-workflow-wiring.mjs              # checks: release-workflow-wiring, OpenSpec validation job
bash tests/test-db-uri-encoding.sh                        # checks: database-uri-encoding (built privacyidea:test)
bash tests/test-compose-secrets.sh                        # checks: compose-secrets (Compose 2.24+; the replacing !override needs 2.25)
bash tests/test-compose-hardening.sh --no-image           # checks: compose-hardening-render
bash tests/test-compose-hardening-cases.sh                # checks: compose-hardening-cases
bash tests/test-compose-hardening.sh                      # checks: compose-hardening-image (built privacyidea:test)
bash tests/test-healthcheck-probe.sh                      # checks: healthcheck-probe (local listeners, no image)
bash tests/test-enckey-canary.sh                          # checks: enckey-canary (needs make build IMAGE=privacyidea IMAGE_TAG=test first)
bash tests/test-pi-cron.sh                                # checks: pi-cron (run at Apply/Verify; not a PR CI step; same image prerequisite)
bash tests/test-web-audit-rotation.sh                     # checks: web-audit-rotation (same image prerequisite)
bash tests/test-backup-restore.sh                         # checks: backup-restore (needs make build IMAGE=privacyidea IMAGE_TAG=test and jq; BACKUP_RESTORE_VENDOR=mariadb runs the backup-only external-database scenario)
npm audit --omit=dev --prefix tools/openspec              # ci.yml openspec job
tools/openspec/node_modules/.bin/openspec validate --all --strict --json   # ci.yml openspec job
tools/openspec/node_modules/.bin/openspec validate --archived             # ci.yml openspec job
```

The committed skills invoke `openspec` from `PATH`; put the pinned binary first with `export PATH="$PWD/tools/openspec/node_modules/.bin:$PATH"` so a skill never picks up a host-global copy.

Release pipeline in `.github/workflows/release.yml` (push to `main`, `v*` tags, validated manual dispatch): builds one multi-platform staging index, tests the exact digest natively on amd64 and arm64, then promotes it in a serialized publish job. Manual dispatch is `channel=release` on a `v*` tag (with matching `pi_version`) or `channel=edge` on `main`; routing and rejection messages live in `.github/scripts/resolve-release-input.sh` and are tested by `bash tests/test-release-input.sh`. Lint is hadolint with `failure-threshold: error`, ShellCheck at `error`, and actionlint. Version tags come only from release refs; `main` publishes `edge` and `sha-<12>`. Trivy is a blocking CRITICAL gate with `ignore-unfixed` and `.trivyignore` exceptions. `.github/workflows/check-pi-version.yml` runs daily, creates missing `v*` tags at or above the 3.14 floor, dispatches release.yml, verifies the queued run, and re-dispatches tags that have no GitHub release.

## Repository map

```text
Dockerfile                 multi-stage build; venv at /opt/privacyidea, nobody, tini, VOLUME /data/privacyidea (Dockerfile:1–50)
docker-compose.yml         demo stack: pi + mariadb (pi-db), wordpress + mariadb (wp-db), and opt-in pi-cron; secrets come from seven files under secrets/ through *_FILE variables; publishes pi loopback-only on 127.0.0.1:8080, wordpress 8081 and loopback-only 3306/3307; an optional `tls` profile adds a TLS-terminating `caddy` proxy that publishes host 80 and 443, holds the fixed address 10.95.0.2 on the `tls_proxy` network and runs with every capability dropped
docker-compose-test.yml    test stack: pi-app (build with PI_VERSION=main) + sut running ./run-tests.sh (docker-compose-test.yml:1–19); keeps inline values as the CI fixture
docker-compose-backup-test.yml  round-trip fixture: named /data/privacyidea volume plus a MariaDB service, so the backup/restore check can address the data volume and run a backup-only external-database scenario; not a supported deployment
Makefile                   build/push/run/secrets/backup/restore/cleanup-secrets/cleanup/test/help targets; secrets generation over the seven root IDs, staged in secrets/.make/ under the shared lock
scripts/                   backup.sh: verified archive of the database, keys, marker and required secrets; restore.sh: verify-then-install restore with force gates; both read the stack from PI_COMPOSE_FILE
backups/                   git-ignored archives written by make backup (0700 directory, 0600 files); never committed or built into the image
secrets/                   generated, git-ignored dev secret files (0700 directory, 0644 files); never committed or built into the image
requirements.txt           psycopg2==2.9.10, gunicorn==23.0.0 (added to the venv)
structure-tests.yaml       schemaVersion 2.0.0 (CI runs container-structure-test v1.22.1): metadata (env defaults, user nobody, workdir, entrypoint, port 8080, volume), file existence/permissions (including the readiness probe and the `curl` it uses), bash -n syntax checks, logging/audit template assertions
run-tests.sh               integration check: waits for pi-app:8080, checks /healthz/readyz HTTP 200 and status "ready", then follows / redirect to /app/v2/ and checks privacyIDEA page content
tests/                     test-pi-cron.sh: scheduler runtime contract; test-web-audit-rotation.sh: web-owned audit rotation runtime contract (writer/destination acceptance, lock ownership, drain/timeout and per-source TLS cases); test-db-uri-encoding.sh: PI_DB_PASSWORD round-trips through one jq @uri encoding; test-release-input.sh: release dispatch channel/ref/version routing (32 cases, no network); test-release-promotion.sh: stubbed promotion; test-release-refs.sh: offline ref parsing and caller checks; check-release-workflow-wiring.mjs: YAML wiring and refusal fixtures; test-compose-secrets.sh: compose secret contract (Compose 2.24+; the replacing !override needs 2.25) and idempotent secret generation; test-compose-hardening.sh: compose hardening contract (compose-dir inventory, escalation/capability/logging/readiness policy, the exact `127.0.0.1:8080->8080/tcp` privacyIDEA mapping in both stacks, the default render omitting the profile-gated proxy and the named `tls` render limiting it to host 80/443, the proxy's optional caddy.env declaration, digest pin and profile list parsed from the `services.caddy` YAML node, a Compose 2.24 floor gate, image HEALTHCHECK compared with the rendered probe); test-compose-hardening-cases.sh: its fail-closed regression cases, including the guard's stub-`caddy` contract; test-backup-restore.sh: the SQLite backup/restore round trip, restored readiness and every refusal, plus the backup-only MariaDB scenario; test-healthcheck-probe.sh: the shipped probe's listener selection and request contract against local listeners; test-enckey-canary.sh: the canary exit-status contract against the built image (the image half of test-compose-hardening.sh, test-backup-restore.sh and test-enckey-canary.sh need make build IMAGE=privacyidea IMAGE_TAG=test; IMAGE selects the image)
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
| Bootstrap | `PI_SKIP_BOOTSTRAP`, `PI_AUTO_UPDATE` | configure_privacyidea.sh:205–223 (marker tracks first bootstrap; skip=true forces skipping); :292–299 (auto-update upgrades schema when initialized, including skip=true); Dockerfile ENV defaults |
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
- `/etc/privacyidea` — runtime config `pi.cfg` and TLS material; chowned to nobody (Dockerfile:42–43) but not a declared volume.
- The image chowns `/data/privacyidea` and `/etc/privacyidea` to `nobody` at build time; bind mounts and reused named volumes do not inherit this ownership. If another UID owns a mount, `nobody` cannot write: SQLite startup fails with `PI_DATA_DIR ... is not writable`, and external-DB key/config writes fail. Use a fresh named volume (which copies ownership on first use) or pre-chown a bind mount to the `nobody` UID.
- External DB — MariaDB/PostgreSQL via `PI_DB_VENDOR` + the `PI_DB_*` variables; reference stacks use official images (`mariadb:10.11`, `postgres:14`) with their standard env vars (docker-compose.yml:4–30).
- Recovery lives in `scripts/backup.sh` and `scripts/restore.sh` (`make backup` for any supported vendor and `make restore FILE=<archive>` for SQLite; `ARGS="--secrets-only"` seeds the archived secrets for any archive vendor before a fresh external database initializes, but external-database restore is a separate change); the runbook is `README.md` → "Backup and restore" and "Recovering a rebuilt host". Both scripts need `jq` on the host. The archive holds the database and its keys together, the bootstrap marker and the application secret files. `/data/privacyidea` is the image's anonymous volume on the shipped stacks, so `docker compose stop` (not `down`) is how a deployment is stopped without detaching the volume the archive names, and a stack with no container gets one with `docker compose create <app>`, which creates the empty volume without running bootstrap.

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
- The image declares a `HEALTHCHECK` that runs `/usr/local/bin/privacyidea_healthcheck.sh` (the `curl` installed at `Dockerfile:61` is its request client), `docker-compose.yml` and `example/docker-compose-posgresql.yml` mirror that probe on `pi`/`privacyidea`, and the probe follows the listener the entrypoint serves (TLS on `PI_SSLPORT`, otherwise `GUNICORN_PORT`, with `GUNICORN_BIND` overriding). Change all of them together with `structure-tests.yaml` and `tests/test-compose-hardening.sh`; never add a healthcheck that does not exist or leave one of the three out of step.
- There is no unit-test framework. Regression gates are container-structure-test (`make test`, structure-tests.yaml), the integration test via docker-compose-test.yml + run-tests.sh, `bash tests/test-db-uri-encoding.sh` (needs a built image, `IMAGE` env selects it), `bash tests/test-compose-hardening.sh` (needs a built image unless `--no-image` is passed) with `bash tests/test-compose-hardening-cases.sh`, `bash tests/test-healthcheck-probe.sh` (local listeners, no image), `bash tests/test-enckey-canary.sh` (needs a built image, `IMAGE` env selects it) and `bash tests/test-pi-cron.sh` and `bash tests/test-web-audit-rotation.sh` (both need a built image); run or extend those for any behaviour change.
- Keep the image non-root (`USER nobody`, Dockerfile:44) and keep both `exec`-based handoffs (gunicorn for the web role, pi-cron.py for the scheduler) so SIGTERM reaches the role process, not a shell wrapper.

## Pointers

- `.opencode/context/project-intelligence/` — detailed code patterns, naming table, and security requirements (owns the excerpt-level detail; this file stays high-level).
- `README.md` — user-facing build/run/config documentation.
- `CLAUDE.md` — Claude-specific guide; useful entry points but partially drifted (listed above).

The web gate completes before Gunicorn calls `post_worker_init`. One worker owns `rootfs/opt/privacyidea/audit_rotation.py` through `.pi_audit_rotation.lock`; `worker_exit` drains the timer. The scheduler runs the eight remaining tasks. Build with `make build IMAGE=privacyidea IMAGE_TAG=test`, then run `bash tests/test-pi-cron.sh` and `bash tests/test-web-audit-rotation.sh`.
