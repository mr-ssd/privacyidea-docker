# Proposal

## Why

The image runs privacyIDEA as one `pi` service and nothing performs scheduled maintenance. The audit table grows without bound, expired challenges accumulate, and the periodic tasks an operator configures in the privacyIDEA web UI never execute, because no process runs `privacyidea-cron run_scheduled`. Upstream solves this with a scheduler role in the same image (`PI_CRON_MODE=true` runs `cron-runner.py` instead of gunicorn); this repository has no equivalent, so a deployment either needs an external crond or has no maintenance at all.

## What Changes

- Add `rootfs/usr/local/bin/pi-cron.py`: a scheduler role that runs the maintenance task table on a UTC schedule from the first boundary after a readiness check, reads all of its settings from `PI_CRON_*` variables, keeps at most one pending occurrence per task when a run is overdue, applies a per-task wall-clock timeout to the whole process group, lets a running task finish after SIGTERM, and holds a non-blocking lock on the shared data directory so a second instance runs no task and exits non-zero.
- Split `rootfs/usr/local/bin/configure_privacyidea.sh` at the render boundary, so the scheduler reuses its secret resolution, key-path defaults, database-URI assembly and template render without running bootstrap. Add role selection to `rootfs/usr/local/bin/privacyidea_entrypoint.sh`: only `PI_CRON_MODE=true` runs the scheduler instead of gunicorn, and it is selected before the hooks; unset or any other value keeps today's behaviour exactly. The scheduler role renders the same `pi.cfg`, exports that configuration path to the commands it runs, and runs no hook, bootstrap, schema upgrade or canary step.
- Add a `pi-cron` service to `docker-compose.yml`, behind an opt-in `cron` profile and from the same image, with the same secrets and database variables as `pi`, reusing the web service's data volume and keys, and with `stop_grace_period: 2m`. `volumes_from` is a Compose startup dependency: it starts the scheduler after the `pi` container is running, not after its bootstrap, so the first start is two steps — bring `pi` up and let its bootstrap finish, then start `pi-cron`. A scheduler started too early exits 1 with the web-bootstrap refusal and is started again. `make run` keeps starting only `pi`, and `make cleanup` stops `pi-cron` too.
- Pin the `PI_CRON_*` contract — variable names, defaults, units and disable rules — in `container-configuration`, and the schedules, timeout, single-instance guarantee, stop behaviour, readiness rule and audit rotation in the new `maintenance-scheduler` capability.
- Add `tests/test-pi-cron.sh`, declared as the `checks:` entry `pi-cron` and run in the pull-request CI matrix from the image those jobs already build. It starts the image directly, because the scheduler contract is about exit statuses, signals and refusals that the compose `sut` harness cannot express. Extend `tests/test-compose-secrets.sh` to render the `cron` profile, so the new service is inside the compose secret contract instead of being invisible to it.
- Extend `structure-tests.yaml` with the scheduler script's path, permissions, syntax and the entrypoint's role selection, and document the operator contract in `README.md`, `AGENTS.md` and `CLAUDE.md`.

### Task table and schedule (UTC)

| Task | Default schedule | Notes |
| --- | --- | --- |
| periodic tasks (`privacyidea-cron run_scheduled`) | every minute | executes the UI-configured periodic tasks for this container's node name |
| challenge cleanup | hourly | expired challenge rows |
| audit rotation | daily at 02:00 | or every `PI_CRON_AUDIT_INTERVAL` when set |
| remembered-device cleanup | daily at 03:00 | |
| authcache cleanup | daily at 03:00 | |
| metrics cleanup | daily at 03:00 | rows older than 24 hours |
| IP-block purge | daily at 03:00 | expired conditional-access blocks |
| user-lock purge | daily at 03:00 | expired conditional-access locks |
| authlog cleanup | daily at 03:00, only when `PI_CRON_AUTHLOG_AGE` is a positive number of days | off when unset or `0` |

### `PI_CRON_*` contract

| Variable | Default | Meaning |
| --- | --- | --- |
| `PI_CRON_MODE` | `false` | `true` selects the scheduler role; any other value keeps the web role |
| `PI_CRON_TASK_TIMEOUT` | `3600` | per-task wall-clock limit in seconds |
| `PI_CRON_PERIODIC_TASKS` | `true` | enable the every-minute periodic-task run |
| `PI_CRON_CHALLENGE_CLEANUP` | `true` | enable the hourly challenge cleanup |
| `PI_CRON_AUDIT_ROTATE` | `true` | enable audit rotation |
| `PI_CRON_AUDIT_HOUR` | `2` | hour of day (0–23) for audit rotation |
| `PI_CRON_AUDIT_INTERVAL` | unset | duration such as `6h`, `90m` or `2d`; takes precedence over `PI_CRON_AUDIT_HOUR` |
| `PI_CRON_AUDIT_HIGHWATERMARK` | `50000` | rotate when the audit table holds more rows than this |
| `PI_CRON_AUDIT_LOWWATERMARK` | `25000` | keep this many newest rows after rotation |
| `PI_CRON_AUDIT_AGE` | unset | delete audit rows older than this many days; when set it replaces the watermarks |
| `PI_CRON_AUDIT_CHUNKSIZE` | unset | delete in chunks of this size |
| `PI_CRON_REMEMBERED_DEVICE_CLEANUP` | `true` | enable the 03:00 remembered-device cleanup |
| `PI_CRON_AUTHCACHE_CLEANUP` | `true` | enable the 03:00 authentication-cache cleanup |
| `PI_CRON_METRICS_CLEANUP` | `true` | enable the 03:00 metrics cleanup |
| `PI_CRON_CONDITIONAL_ACCESS_PURGE` | `true` | enable the 03:00 IP-block and user-lock purge |
| `PI_CRON_AUTHLOG_AGE` | unset | retention in days; unset or `0` keeps the authentication log forever |

Booleans accept `1`, `true` and `yes` (case-insensitive) as true. Default only absent enablement and retention inputs: an invalid non-audit value is reported and the documented default applies, never a crash and never an unintended schedule.

Audit enablement and retention are fail-closed. A supplied invalid audit toggle, or a blank or malformed active age, watermark or chunk size, disables audit rotation alone with `audit refused: invalid rotation arguments`, marks the task disabled and never retries with defaults; a valid off switch ignores the retention inputs, and a valid positive age ignores the watermarks. `0 < L < H` always holds, age deletes every row older than the cutoff with no minimum survivor count, and a chunk size limits only the batch size.

Audit rotation launches only when the rendered effective audit writer is the exact SQL module `privacyidea.lib.auditmodules.sqlaudit`, or the exact container module `privacyidea.lib.auditmodules.containeraudit` with that exact SQL module as a member of the rendered writer list; membership is never inferred from raw environment text or a historical table. Missing or ambiguous writer evidence skips the command, and a non-SQL writer reports that there is nothing to rotate. The scheduler shares the web role's audit module and signing settings, and a web-only override that cannot be reproduced keeps rotation disabled. The scheduler requires the web role's bootstrap marker before running any task unless `PI_SKIP_BOOTSTRAP=true` delegates setup to the operator.

## Capabilities

### New Capabilities

- `maintenance-scheduler`: the scheduler role, its task table and schedules, the `PI_CRON_*` settings, the single-instance guarantee, the per-task timeout, stop behaviour, the readiness rule and what audit rotation deletes.

### Modified Capabilities

- `container-configuration`: a new requirement states that the scheduler role reads the web role's rendered configuration and secret files, and that `PI_CRON_*` is the only new environment surface.
- `container-startup`: the lifecycle-hook and gunicorn-handoff requirements are restated so that the web role's start is unchanged and the scheduler role is selected before those steps and starts no web server.
- `compose-deployment`: the operator stack's secret-delivery requirement gains the scheduler service, and a new requirement places the service behind an opt-in profile that inherits the web service's data and keys, with its stop grace period and its startup-ordering limit.

## Impact

**User-visible impact.** A deployment that runs the new `pi-cron` service now performs maintenance automatically: the audit table stops growing without bound, expired challenges and stale authentication log entries are removed, and periodic tasks configured in the web UI finally execute. Audit records older than the retention setting are deleted, permanently. A deployment that does not enable the scheduler is unchanged; the web role's start, environment contract and ports are identical.

**Changed files.** `rootfs/usr/local/bin/pi-cron.py` (new), `rootfs/usr/local/bin/privacyidea_entrypoint.sh`, `rootfs/usr/local/bin/configure_privacyidea.sh` (render split and audit parity record), `rootfs/opt/templates/pi-config.template` (rendered container-writer list), `docker-compose.yml`, `Makefile` (`cleanup`), `tests/test-compose-secrets.sh` (cron-profile render), `structure-tests.yaml`, `tests/test-pi-cron.sh` (new), `openspec/config.yaml`, `.github/workflows/ci.yml`, `README.md`, `AGENTS.md`, `CLAUDE.md`, and the three capability deltas. No `Dockerfile` change: `rootfs/` is copied wholesale, no package, user, port, volume or entrypoint line changes, and the scheduler uses the privacyIDEA package and virtualenv the image already installs. No new dependency.

**Out of scope, with reasons.**

- A separate publishable scheduler image: the issue asks for a service (`pi-cron`) and the smallest delivery is a second role in the image that already ships every script and console entry point.
- A usercache cleanup task: the issue's task list does not include it, and it is a no-op unless the user cache is enabled. `privacyidea-usercache-cleanup` remains available for an operator's own schedule.
- An external crond, systemd timer or Kubernetes CronJob: the issue asks for the scheduler inside the image so no external cron is required.
- Rotating or archiving audit rows to a file: rotation here means deleting old audit rows from the audit table; export remains a separate operator action.
- Changes to `pi`'s own startup, bootstrap or health endpoints: the web role is untouched.
- Backup and restore: SMIT-94.

**Risks.**

- **Audit rows are deleted permanently.** A wrong `PI_CRON_AUDIT_AGE` or watermark destroys audit evidence. Mitigation: rotation is on by default only with the documented watermarks, every run reports what it deleted, and the README states the consequence of each setting.
- **A second scheduler instance could race on row deletion.** The scheduler holds a non-blocking lock on the shared data directory for its lifetime and a second instance exits without running a task. The guarantee covers containers on one host sharing the same local directory; instances that share only an external database across hosts, or a network filesystem, are outside it and need one scheduler per database, which the README states.
- **Tasks configured in the web UI now run.** Periodic tasks that were dormant start executing after rollout. This is the intended outcome, but an operator should review them before starting the scheduler.
- **Extra database load.** Nine schedules hit the same database as the web workers. The timeout bounds a hung task; the schedules are aligned to minutes to keep each run short.
- **The scheduler can start before the database is ready.** It makes one bounded readiness check and exits 1 with a named reason when the schema is missing, the database is unreachable or the web bootstrap is incomplete. The operator starts it again when the cause is fixed, or a restart policy does. `volumes_from` makes Compose start the scheduler after the `pi` container is running, not after its bootstrap, so a first start is two steps and a scheduler started too early exits 1 and must be started again.
- **The scheduler is opt-in.** It sits behind a `cron` profile, so a deployment that does not enable it keeps today's behaviour, including an unbounded audit table.
- **A writer mismatch would rotate the wrong store.** The scheduler reads the web role's rendered audit writer and signing settings, and keeps rotation disabled when the writer is not the exact SQL module or a container writer that names it, so a mismatch cannot silently delete through a different audit path.
- **Rollback.** Stop and remove only the `pi-cron` service and its profile, unset `PI_CRON_MODE` in any standalone service, and restore the previous image if needed; the web and database volumes and secrets stay. The scheduler keeps no schema and creates no lock file, and the entrypoint's web path is unchanged, so the previous image needs no cleanup. Rollback does not restore audit rows that rotation already deleted.

**Security surface.** The scheduler runs `pi-manage` maintenance commands with the database credentials and the audit signing configuration, and audit rotation deletes audit records, so the Security trigger fires (as the triage recorded). It reads the rendered `pi.cfg` and the same secret files as the web role; it prints no secret value, database URI or key. The change also adds a `checks:` entry, which is a second Security trigger. It introduces no untrusted input parsing, no new network surface and no new dependency.

**DevOps surface.** The change adds a container role and a compose service, edits the entrypoint, adds a CI check and changes the runtime process model, so the DevOps trigger fires. No Kubernetes, Ansible or runtime-version change.

## Affected paths

Every path that reads the changed rule, the new service or the `PI_CRON_*` contract, with the requirement or scenario that covers it, or the reason it is excluded.

### Covered

- `rootfs/usr/local/bin/pi-cron.py` (new) — the task table, schedules, settings, timeout, single-instance guard, readiness rule, stop handling, audit rotation and reporting: `maintenance-scheduler` requirements "Scheduled maintenance tasks run on a UTC schedule", "Audit rotation deletes old audit records", "Maintenance tasks can be enabled or disabled individually", "Audit rotation schedule is configurable by hour or interval", "A task that exceeds its timeout is stopped", "At most one scheduler instance runs tasks against a shared data directory", "A stop lets a running task finish", "The scheduler runs no task before the database is ready" and "Each scheduler run is reported".
- `rootfs/usr/local/bin/privacyidea_entrypoint.sh` — role selection before the hooks and the scheduler's handoff: `container-startup` "Lifecycle hooks run in a fixed order" and "Startup hands off to gunicorn with exec"; `maintenance-scheduler` "The image provides a maintenance scheduler role", scenarios "Scheduler role is selected", "Web role is the default" and "Scheduler role does not prepare the database".
- `rootfs/usr/local/bin/configure_privacyidea.sh`, `rootfs/opt/templates/pi-config.template` — the render boundary is split so the scheduler reuses the secret resolution, URI assembly and template render without the bootstrap: `container-configuration` "The scheduler role uses the web role's rendered configuration", scenarios "Scheduler reads the rendered configuration", "External database" and "Skipped bootstrap still reads the same configuration"; `maintenance-scheduler` "Scheduler role does not prepare the database".
- `rootfs/usr/local/bin/_privacyidea_common.sh` — secret-file resolution the scheduler role needs: `container-configuration` "The scheduler role uses the web role's rendered configuration", scenario "Scheduler resolves the same secret files".
- `docker-compose.yml` — the `pi-cron` service, its `cron` profile, the inherited data volume, its secrets and its `stop_grace_period`: `compose-deployment` "The scheduler service is part of the operator stack" and "Compose stacks carry no plaintext secret values", scenarios "Scheduler service is rendered", "The cron profile is opt-in" and "The scheduler inherits the web role's data and keys".
- `tests/test-compose-secrets.sh` — a second render with the `cron` profile, so the scheduler service is inside the compose secret contract: `compose-deployment` "The compose secret contract is checked in CI", scenario "The scheduler service is covered", and "Compose stacks carry no plaintext secret values", scenario "Scheduler service is rendered".
- `Makefile` — `cleanup` stops the scheduler with the web and database services: `compose-deployment` "The scheduler service is part of the operator stack", scenario "The documented cleanup stops the scheduler".
- `tests/test-pi-cron.sh` (new) — runtime evidence for startup, the refusal of a second instance, the timeout, the stop behaviour and one due task: the `maintenance-scheduler` scenarios named in the task list.
- `structure-tests.yaml` — the script's path, permissions, syntax and the entrypoint's role selection: `maintenance-scheduler` "The image provides a maintenance scheduler role", scenarios "Scheduler role is selected" and "Web role is the default".
- `openspec/config.yaml` — the `checks:` entry `pi-cron` and the refreshed `context:` block (image description, CI list, structure-test description): the same scenarios, as the declaration Apply and Verify run.
- `.github/workflows/ci.yml` — runs the new check in the `Test amd64` / `Test arm64` matrix job: same scenarios, as the CI evidence for the change.
- `README.md` — the `PI_CRON_*` table, the schedule table, how to start and stop the service, the stop grace period, the audit-rotation consequence and the rollback: `container-configuration` "The scheduler role uses the web role's rendered configuration" and `maintenance-scheduler` "Task behaviour is configurable through PI_CRON_ variables" and "Audit rotation deletes old audit records".
- `AGENTS.md`, `CLAUDE.md` — the startup chain, repository map, capability and check lists they document gain the scheduler role and the new check: same requirements; checked so the contributor descriptions do not drift.
- `openspec/specs/container-configuration/spec.md`, `openspec/specs/container-startup/spec.md`, `openspec/specs/compose-deployment/spec.md` — the capabilities whose requirements this change modifies; the deltas carry the new text.

### Excluded

- `Dockerfile` — `rootfs/` is copied wholesale, the console entry points come from the privacyIDEA package, and no package, user, port, volume or entrypoint line changes; the role default lives in the entrypoint, not in `ENV`.
- `docker-compose-test.yml` — the scheduler contract is exit statuses, signals and a refusal, which the `sut`-against-a-ready-service harness cannot express; `tests/test-pi-cron.sh` starts containers from the built image directly, as `tests/test-enckey-canary.sh` already does.
- `run-tests.sh`, `tests/integration-provisioned-api.sh` — they assert the web role's readiness and provisioning, which this change leaves unchanged.
- `example/docker-compose-posgresql.yml` — the documented example stays a minimal single-service Postgres stack; the scheduler role needs no compose-specific change to work against Postgres, and adding a second service there is not required by the issue.
- `docs/project-profile.md` — a dated snapshot of `main` at a fixed commit, refreshed separately from behaviour changes.
- `docs/release-runbook.md` — publication, promotion and approval rules; this change edits no release automation.
- `.github/workflows/release.yml` — pull-request CI runs the new check on both architectures against the same image; the release pipeline's `test` job keeps running the structure test and integration test on the published digest, and a merge-time rerun of identical code adds no coverage.
- `prebuildfs/**` — no base-image scripts are touched.
- `openspec/specs/container-build/spec.md` — the image build, user, entrypoint and port contract is unchanged.
- `openspec/specs/release-pipeline/spec.md`, `openspec/specs/spec-workflow/spec.md` — publication and process rules are unchanged; the `checks:` declaration change is recorded in `openspec/config.yaml` and covered above.

## Design decisions (design.md)

The Solution Architect's `design.md` answers the six questions this proposal left open; the specs state the outcomes and `design.md` owns the mechanism.

1. **Scheduler execution path (§1).** A branch in the existing entrypoint, before mount selection and hooks, selects cron only for the exact string `PI_CRON_MODE=true`. `configure_privacyidea.sh` is split at the render boundary so the scheduler reuses secret resolution, key-path defaults, database-URI assembly and the template render; it exports `PRIVACYIDEA_CONFIGFILE` for its commands and `exec`s the scheduler under tini. A render or required-secret failure, including a direct exit from the shared helper, maps to the fixed configuration refusal with exit 1 and suppressed raw output. Hooks, mount copying, bootstrap, schema upgrades and canary installation are skipped. Compose starts `pi-cron` after the `pi` container is running, not after its bootstrap, so the first start is two steps.
2. **Single-instance mechanism and topology (§2).** A read-only `flock(LOCK_EX|LOCK_NB)` on `PI_DATA_DIR` itself, held for the scheduler's lifetime, with no lock file and no holder record; contention exits 1 immediately, before any database check. The descriptor stays private to the scheduler — close-on-exec, held through child drain and reap, with no orphan-survival guarantee. The guarantee covers containers on one Linux host sharing the same local directory inode, including a Docker local volume; different volumes on one host, database-only sharing across hosts and network filesystems are outside it and need one scheduler per shared database.
3. **Readiness behaviour (§3).** One read-only probe with a 30-second cap: the core tables `config`, `token` and `periodictask` must exist, and the web bootstrap marker is required unless `PI_SKIP_BOOTSTRAP=true`. Each failure exits 1 before the start line and names the condition. A missing SQLite database file is classified as missing schema, not as an unavailable database.
4. **Timeout and stop mechanics (§4).** One child at a time, each in its own process group; the timeout sends SIGKILL to the group and reaps the child, then the scheduler dispatches the next due task. On SIGTERM the idle loop exits 0, or the active task is marked unfinished, no new task is dispatched, and the scheduler waits for completion or the task's original timeout. If the Compose grace period expires first, Docker's SIGKILL and the flushed unfinished line identify the case, with no second grace timer.
5. **Audit-rotation invocation (§5).** `pi-manage audit rotate` runs only when the rendered effective writer is the exact SQL module `privacyidea.lib.auditmodules.sqlaudit`, or the exact container module with that exact SQL module as a member of the rendered writer list; membership is never inferred from raw environment text or a historical table. Missing or ambiguous evidence skips the command. The SQL CLI checks the threshold: `--age` for a valid positive age, otherwise `-hw/-lw` with the defaults and `0 < low < high`, and `--chunksize` only for a supplied positive value. A supplied invalid audit toggle, blank or malformed active age, watermark or chunk size disables only the rotation task, with the audit refusal and no retry under defaults; a valid off switch ignores retention inputs and a valid positive age ignores the watermarks.
6. **Log shape (§6).** One start line naming the time zone and every task's state and schedule, one `task=… outcome=… rc=… duration_ms=… rows_deleted=…` line per run, and fixed lines for each refusal, warning and stop.

The design also settles what the proposal left implicit: overdue occurrences coalesce to at most one pending occurrence per task, and the Compose service is opt-in behind a `cron` profile that inherits the web service's data volume and keys — a startup dependency on the `pi` container, not on its bootstrap.

## Runtime observations

The Developer observed every runtime-observation task before the gate; `tasks.md` quotes the output for each one. The mechanism probe, which read the design at `6c245b8`, used a scratch prototype reproducing the design's lock, readiness, process-group and log behaviour against `privacyidea:test` on a bootstrapped named volume.

| Probe | Observation |
| --- | --- |
| P1 scheduler starts and stays up | Start line emitted 836 ms after process start; first tick `task=periodic outcome=ok rc=0 duration_ms=3032`; `Running=true` |
| P2 second instance is refused | `refused: another instance holds the scheduler role`, exit 1 before readiness; the first instance kept ticking; a third instance acquired the lock after the first stopped |
| P3 a hung task is timed out | Task and its process group killed at `timeout=2s`, `process group gone=True`, next slot dispatched on time |
| P4 a task still completes on graceful stop | Stop inside grace: completion line, exit 0. Grace expiry: `stopping: task=periodic unfinished; waiting for completion`, no completion line, exit 137 |
| P5 the database is not ready | Empty volume and closed port both run no task; the first probe showed the SQLite open failure being classified as `database unavailable`, which design §3 now classifies as `schema missing` |
| P6 audit rotation deletes rows | `-hw 10 -lw 5` took 12 rows to 5; the scheduler's own `rows_deleted=7` is the assertion, not the command's output |

One claim is deliberately not asserted anywhere: whether a task that outlives an abruptly killed scheduler keeps the lock descriptor. The probe could not observe it, so no task or scenario depends on it.

## Triage findings

Every finding from the Coordinator's triage comment is answered. Each is marked resolved or out of scope; no finding is left open.

- **F1 — exact `PI_CRON_*` contract.** *Resolved.* The contract is the table in "What Changes": `PI_CRON_MODE` selects the role; one boolean toggle per task (default `true`); `PI_CRON_TASK_TIMEOUT` in seconds (default 3600); audit by `PI_CRON_AUDIT_HOUR` 0–23 (default 2) or `PI_CRON_AUDIT_INTERVAL` (duration, precedence), retention by watermarks 50000/25000 or by `PI_CRON_AUDIT_AGE` days, `PI_CRON_AUDIT_CHUNKSIZE` optional; `PI_CRON_AUTHLOG_AGE` unset or `0` means off. Names, units and defaults follow upstream's `cron-runner.py` so an operator's existing knowledge and any future parity check stay valid. Disabling is per task, because there is no global "enabled" switch in the issue and the role itself is switched by `PI_CRON_MODE`.
- **F2 — execution mechanism.** *Resolved by design §1.* The scheduler is a branch in the existing entrypoint selected only by `PI_CRON_MODE=true`, before mount selection and the hooks. The configuration render is split out of `configure_privacyidea.sh` at the render boundary, so the role reuses secret resolution, key-path defaults, URI assembly and the template render, exports `PRIVACYIDEA_CONFIGFILE` to the commands it runs, and `exec`s the scheduler under tini. It runs no hook, bootstrap, schema upgrade or canary step, and nothing about the web path changes.
- **F3 — startup ordering and readiness.** *Resolved by design §3.* After the lock, the role makes one read-only probe capped at 30 seconds: the core tables `config`, `token` and `periodictask` must exist, the database must be reachable, and the web bootstrap marker must be present unless `PI_SKIP_BOOTSTRAP=true`. Each failure exits 1 before the start line and names the condition. A missing SQLite database file is classified as missing schema rather than an unavailable database, which the mechanism probe corrected in design §3.
- **F4 — single-instance guarantee mechanism.** *Resolved by design §2.* A read-only `flock(LOCK_EX|LOCK_NB)` on `PI_DATA_DIR` itself, held for the scheduler's lifetime with no lock file and no holder record; contention exits 1 before any database check, and the refusal identifies no holder. The guarantee covers containers on one Linux host sharing the same local directory inode, including a Docker local volume; different volumes on one host, database-only sharing across hosts and network filesystems are outside it, and the README requires one scheduler per shared database there. Probe P2 confirmed both the unsafe baseline at `527b236` (two instances duplicated a periodic run with no message) and the designed refusal and takeover.
- **F5 — "audit rotation" definition and schedule.** *Resolved.* "Audit rotation" means deleting old rows from the `sqlaudit` audit table, not rotating a log file; the audit module is `privacyidea.lib.auditmodules.sqlaudit` in the shipped template. Default is daily at **02:00 UTC** (`PI_CRON_AUDIT_HOUR=2`), matching the acceptance criteria; `PI_CRON_AUDIT_INTERVAL` overrides the hour. Retention is watermark-based by default (delete down to 25000 rows when the table exceeds 50000) and age-based when `PI_CRON_AUDIT_AGE` is set, which replaces the watermarks; that combination is upstream's, and the installed privacyIDEA 3.14.1 supports `pi-manage audit rotate -hw/-lw/--age/--chunksize`. The 03:00 group in the issue's wanted outcome stays as the other daily cleanups; only audit rotation is at 02:00. Design §5 chooses `pi-manage audit rotate` as the interface, restricted to a database-backed audit writer, and refuses an explicitly invalid retention or chunk argument for that task alone.
- **F6 — upstream reference.** *Resolved.* Model: `privacyidea/privacyidea`, `deploy/docker/cron-runner.py` on `master` (read 2026-12-14), invoked by `deploy/docker/entrypoint.sh` when `PI_CRON_MODE=true`, with the `pi-cron` service and `stop_grace_period: 2m` in `deploy/docker/compose.yaml`. The parity claim is limited to that file as read on that date; upstream publishes no tagged copy of it that this repository could pin, and the design/apply must not treat upstream's master as a contract. Two facts matter: upstream's runner has **no** single-instance guard (its compose file only comments "keep this at a single instance"), so this change's guarantee is its own requirement; and upstream sets a 02:00 audit hour and 03:00 daily group exactly as proposed here.
- **F7 — delivery shape.** *Resolved.* One image, a second role selected by `PI_CRON_MODE=true`, no second publishable artifact: `rootfs/` already ships every script and the privacyIDEA console entry points come from the installed package. `docker-compose.yml` (the operator stack) gains the `pi-cron` service; `docker-compose-test.yml` does not, because its harness cannot express exit statuses and signals (see Affected paths). `make run` keeps starting only `pi`, and the README documents starting the scheduler.
- **F8 — CI evidence shape.** *Resolved.* "Scheduler startup" is asserted by a new runtime check, `tests/test-pi-cron.sh`, declared as `checks:` entry `pi-cron` and run as a step in the existing `Test amd64` / `Test arm64` matrix job from the image that job already builds. It asserts the observed startup, refusal, timeout, stop, readiness and rotation behaviour from the scheduler's own log lines, exit statuses and row counts, never from a private API and never from the suppressed CLI output. The compose secret contract is extended to render the `cron` profile (`tests/test-compose-secrets.sh`), so the new service is inside it. The declaration adds a `checks:` entry, so the Security trigger fires; that is confirmed in Impact and the Coordinator's trigger record must include it.
- **F9 — configuration parity.** *Resolved.* A read-only data directory cannot hold the audit parity record, so audit rotation stays disabled there while the other tasks keep running; external-vendor parity rests on the shared configuration path. Otherwise: The scheduler uses the same rendered `pi.cfg`, the same `PI_DB_*`/`SQLALCHEMY_DATABASE_URI` and the same secret files as the web role, so it supports MariaDB, Postgres and SQLite with no vendor-specific path. `PI_SKIP_BOOTSTRAP=true` skips bootstrap in the web role and the scheduler never bootstraps at all, so a database that was never initialized has no schema and the scheduler runs no task (probe P5). A read-only data directory is acceptable whenever the database is external or the scheduler needs no write there; for SQLite the data directory must be writable, as the web role already requires. The CI check exercises SQLite; external-vendor parity rests on the shared configuration path and is a residual risk, not a separately observed result.
- **Preflight and scope findings.** *Resolved.* The issue is in scope, not a duplicate, and sized Standard; nothing in the triage's clear/in-scope/duplicate findings needs a change to this proposal. The preliminary trigger record (Security, DevOps) is confirmed, with the added `checks:` declaration as a second Security trigger.
