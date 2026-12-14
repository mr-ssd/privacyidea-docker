# Proposal

## Why

The image runs privacyIDEA as one `pi` service and nothing performs scheduled maintenance. The audit table grows without bound, expired challenges accumulate, and the periodic tasks an operator configures in the privacyIDEA web UI never execute, because no process runs `privacyidea-cron run_scheduled`. Upstream solves this with a scheduler role in the same image (`PI_CRON_MODE=true` runs `cron-runner.py` instead of gunicorn); this repository has no equivalent, so a deployment either needs an external crond or has no maintenance at all.

## What Changes

- Add `rootfs/usr/local/bin/pi-cron.py`: a scheduler role that runs the maintenance task table on a UTC schedule, reads all of its settings from `PI_CRON_*` variables, applies a per-task wall-clock timeout, lets a running task finish after SIGTERM, and refuses to run when another instance already holds the scheduler role.
- Add role selection to `rootfs/usr/local/bin/privacyidea_entrypoint.sh`: with `PI_CRON_MODE=true` the container runs the scheduler instead of gunicorn and never boots the web server; unset or `false` keeps today's behaviour exactly. The scheduler role reads the same rendered `pi.cfg` and the same secret files as the web role and does not bootstrap the database.
- Add a `pi-cron` service to `docker-compose.yml` with the same secrets and database variables as `pi` and `stop_grace_period: 2m`, so a stop lets a running task finish. `make run` keeps starting only `pi`; the scheduler is started with `docker compose up pi-cron` (documented).
- Pin the `PI_CRON_*` contract — variable names, defaults, units and disable rules — in `container-configuration`, and the schedules, timeout, single-instance guarantee, stop behaviour, readiness rule and audit rotation in the new `maintenance-scheduler` capability.
- Add `tests/test-pi-cron.sh`, declared as the `checks:` entry `pi-cron` and run in the pull-request CI matrix from the image those jobs already build. It starts the image directly, because the scheduler contract is about exit statuses, signals and refusals that the compose `sut` harness cannot express.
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

Booleans accept `1`, `true` and `yes` (case-insensitive) as true. A value that is not a valid boolean, integer, hour or duration is reported and the documented default applies, never a crash and never an unintended schedule.

## Capabilities

### New Capabilities

- `maintenance-scheduler`: the scheduler role, its task table and schedules, the `PI_CRON_*` settings, the single-instance guarantee, the per-task timeout, stop behaviour, the readiness rule and what audit rotation deletes.

### Modified Capabilities

- `container-configuration`: a new requirement states that the scheduler role reads the web role's rendered configuration and secret files, and that `PI_CRON_*` is the only new environment surface.
- `container-startup`: the lifecycle-hook and gunicorn-handoff requirements are restated so that the web role's start is unchanged and the scheduler role is selected before those steps and starts no web server.
- `compose-deployment`: the operator stack's secret-delivery requirement gains the scheduler service, and a new requirement places the service in the stack with its stop grace period.

## Impact

**User-visible impact.** A deployment that runs the new `pi-cron` service now performs maintenance automatically: the audit table stops growing without bound, expired challenges and stale authentication log entries are removed, and periodic tasks configured in the web UI finally execute. Audit records older than the retention setting are deleted, permanently. A deployment that does not enable the scheduler is unchanged; the web role's start, environment contract and ports are identical.

**Changed files.** `rootfs/usr/local/bin/pi-cron.py` (new), `rootfs/usr/local/bin/privacyidea_entrypoint.sh`, `docker-compose.yml`, `structure-tests.yaml`, `tests/test-pi-cron.sh` (new), `openspec/config.yaml`, `.github/workflows/ci.yml`, `README.md`, `AGENTS.md`, `CLAUDE.md`, and the three capability deltas. No `Dockerfile` change: `rootfs/` is copied wholesale, no package, user, port, volume or entrypoint line changes, and the scheduler uses the privacyIDEA package and virtualenv the image already installs. No new dependency.

**Out of scope, with reasons.**

- A separate publishable scheduler image: the issue asks for a service (`pi-cron`) and the smallest delivery is a second role in the image that already ships every script and console entry point.
- A usercache cleanup task: the issue's task list does not include it, and it is a no-op unless the user cache is enabled. `privacyidea-usercache-cleanup` remains available for an operator's own schedule.
- An external crond, systemd timer or Kubernetes CronJob: the issue asks for the scheduler inside the image so no external cron is required.
- Rotating or archiving audit rows to a file: rotation here means deleting old audit rows from the audit table; export remains a separate operator action.
- Changes to `pi`'s own startup, bootstrap or health endpoints: the web role is untouched.
- Backup and restore: SMIT-94.

**Risks.**

- **Audit rows are deleted permanently.** A wrong `PI_CRON_AUDIT_AGE` or watermark destroys audit evidence. Mitigation: rotation is on by default only with the documented watermarks, every run reports what it deleted, and the README states the consequence of each setting.
- **A second scheduler instance could race on row deletion.** The requirement forbids it and the second instance must run no task; the mechanism is a design decision (see open questions), and an instance started on another host that shares only the database may fall outside a filesystem lock. The design must state the topology the guarantee covers.
- **Tasks configured in the web UI now run.** Periodic tasks that were dormant start executing after rollout. This is the intended outcome, but an operator should review them before starting the scheduler.
- **Extra database load.** Nine schedules hit the same database as the web workers. The timeout bounds a hung task; the schedules are aligned to minutes to keep each run short.
- **The scheduler can start before the database is ready.** The requirement forbids running a task until the schema exists; the design must state whether the role waits or exits, and a role that exits is restarted by the operator or a restart policy.
- **Rollback.** Remove the `pi-cron` service from the compose stack and stop it; restore the previous image and set `PI_CRON_MODE` unset. The web role needs no change, and the scheduler creates no schema of its own (if the design's single-instance guard uses a lock row, that row is inert for earlier images). Rollback does not restore audit rows that rotation already deleted.

**Security surface.** The scheduler runs `pi-manage` maintenance commands with the database credentials and the audit signing configuration, and audit rotation deletes audit records, so the Security trigger fires (as the triage recorded). It reads the rendered `pi.cfg` and the same secret files as the web role; it prints no secret value, database URI or key. The change also adds a `checks:` entry, which is a second Security trigger. It introduces no untrusted input parsing, no new network surface and no new dependency.

**DevOps surface.** The change adds a container role and a compose service, edits the entrypoint, adds a CI check and changes the runtime process model, so the DevOps trigger fires. No Kubernetes, Ansible or runtime-version change.

## Affected paths

Every path that reads the changed rule, the new service or the `PI_CRON_*` contract, with the requirement or scenario that covers it, or the reason it is excluded.

### Covered

- `rootfs/usr/local/bin/pi-cron.py` (new) — the task table, schedules, settings, timeout, single-instance guard, readiness rule, stop handling and audit rotation: `maintenance-scheduler` requirements "Scheduled maintenance tasks run on a fixed schedule", "Task behaviour is configurable through PI_CRON_ variables", "A task that exceeds its timeout is stopped", "At most one scheduler instance runs tasks", "A stop lets a running task finish", "The scheduler runs no task before the database is ready" and "Audit rotation deletes old audit records".
- `rootfs/usr/local/bin/privacyidea_entrypoint.sh` — role selection before the hooks and handoff, and the scheduler's handoff: `container-startup` "Lifecycle hooks run in a fixed order" and "Startup hands off to the selected role with exec"; `maintenance-scheduler` "The image provides a maintenance scheduler role", scenarios "Scheduler role is selected", "Web role is the default" and "Scheduler role does not bootstrap".
- `rootfs/usr/local/bin/configure_privacyidea.sh`, `rootfs/opt/templates/pi-config.template` — the configuration render and bootstrap the scheduler role must read but not re-run: `container-configuration` "The scheduler role uses the web role's rendered configuration", scenarios "Scheduler reads the rendered configuration" and "Scheduler does not bootstrap"; `maintenance-scheduler` "Scheduler role does not bootstrap".
- `rootfs/usr/local/bin/_privacyidea_common.sh` — secret-file resolution the scheduler role needs: `container-configuration` "The scheduler role uses the web role's rendered configuration", scenario "Scheduler resolves the same secret files".
- `docker-compose.yml` — the `pi-cron` service, its secrets and its `stop_grace_period`: `compose-deployment` "The scheduler service is part of the operator stack" and "Compose stacks carry no plaintext secret values", scenario "Scheduler service is rendered".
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
- `Makefile` — `make run` deliberately keeps the single-service development path; the scheduler service is available through `docker compose up pi-cron` and documented in the README.
- `example/docker-compose-posgresql.yml` — the documented example stays a minimal single-service Postgres stack; the scheduler role needs no compose-specific change to work against Postgres, and adding a second service there is not required by the issue.
- `docs/project-profile.md` — a dated snapshot of `main` at a fixed commit, refreshed separately from behaviour changes.
- `docs/release-runbook.md` — publication, promotion and approval rules; this change edits no release automation.
- `.github/workflows/release.yml` — pull-request CI runs the new check on both architectures against the same image; the release pipeline's `test` job keeps running the structure test and integration test on the published digest, and a merge-time rerun of identical code adds no coverage.
- `prebuildfs/**` — no base-image scripts are touched.
- `openspec/specs/container-build/spec.md` — the image build, user, entrypoint and port contract is unchanged.
- `openspec/specs/release-pipeline/spec.md`, `openspec/specs/spec-workflow/spec.md` — publication and process rules are unchanged; the `checks:` declaration change is recorded in `openspec/config.yaml` and covered above.

## Open questions for design.md

The Solution Architect settles these; the specs state the requirement, not the mechanism.

1. **Scheduler execution path.** Which entrypoint path starts the scheduler: a role branch in the existing entrypoint that renders the configuration and then hands off, or a second script the image's entrypoint dispatches to? The design must state how the scheduler reads the rendered `pi.cfg` without re-running bootstrap, and confirm that the operator hooks do not run for this role (the spec requires they do not).
2. **Single-instance mechanism.** A lock file under `PI_DATA_DIR`, a database-level lock, or both; what a second instance does (exit non-zero, or stay idle without running tasks); whether the guarantee covers instances on separate hosts that share only the database; and how the lock is released when the holder is killed. The spec requires that the second instance runs no task and reports the refusal, and that a new instance runs tasks after the first stops.
3. **Readiness behaviour.** Whether the scheduler waits (and with what bound) when the schema is absent or the database is unreachable, or exits non-zero and leaves recovery to the operator or a restart policy. The spec requires that no task runs before the schema exists and that the reason is reported.
4. **Per-task timeout mechanics.** Which process is limited (the direct child, or a process group), which signal is sent when the timeout expires, and whether the task's own children can outlive it.
5. **Audit-rotation invocation.** Which privacyIDEA interface deletes the rows (`pi-manage audit rotate` flags, or the audit module API directly), and the exact behaviour when the configured audit module keeps no database rows (for example `PI_AUDIT_MODULE` set to a logger or container module). The spec requires that a rotation with nothing to rotate is reported and does not fail the scheduler, and that a configured retention is honoured.
6. **Log shape.** The one-line start summary (task, state and schedule per task) and the per-run line (task, command outcome, duration, rows deleted where the command reports them), so the runtime check can assert it and an operator can audit what ran.

## Runtime observations required before Proposal Review

These are the tasks whose verification is an observation of running behaviour. Their observations must be quoted in `tasks.md` before the gate; the Product Analyst has asked the Coordinator to dispatch the Developer for the probes.

| Probe | Settles |
| --- | --- |
| P1 scheduler starts and stays up | the role selects the scheduler, prints its task summary and keeps looping |
| P2 second instance is refused | two instances against one data directory: the second runs no task and reports, the first is unaffected |
| P3 a hung task is timed out | `PI_CRON_TASK_TIMEOUT` kills the child, the scheduler logs a warning and the next due task still runs |
| P4 a task still completes on graceful stop | SIGTERM during a task: no new task starts, the task finishes, the container exits |
| P5 the database is not ready | an empty or unreachable database: no task runs and the reason is reported |
| P6 audit rotation deletes rows | a seeded audit table: the rotation command runs with the image's rendered configuration and the row count falls to the configured retention |

## Triage findings

Every finding from the Coordinator's triage comment is answered. Each is marked resolved, out of scope, or still open with the reason.

- **F1 — exact `PI_CRON_*` contract.** *Resolved.* The contract is the table in "What Changes": `PI_CRON_MODE` selects the role; one boolean toggle per task (default `true`); `PI_CRON_TASK_TIMEOUT` in seconds (default 3600); audit by `PI_CRON_AUDIT_HOUR` 0–23 (default 2) or `PI_CRON_AUDIT_INTERVAL` (duration, precedence), retention by watermarks 50000/25000 or by `PI_CRON_AUDIT_AGE` days, `PI_CRON_AUDIT_CHUNKSIZE` optional; `PI_CRON_AUTHLOG_AGE` unset or `0` means off. Names, units and defaults follow upstream's `cron-runner.py` so an operator's existing knowledge and any future parity check stay valid. Disabling is per task, because there is no global "enabled" switch in the issue and the role itself is switched by `PI_CRON_MODE`.
- **F2 — execution mechanism.** *Still open, deliberately.* The requirement is that the scheduler reads the web role's rendered configuration and secret files and does not bootstrap; whether that is the entrypoint's own render path or a second script is question 1 for design. It cannot be settled without choosing the entrypoint shape, which is the design's job.
- **F3 — startup ordering and readiness.** *Resolved as a requirement, mechanism still open.* The spec requires that no task runs before the privacyIDEA schema exists and that the reason is reported. Whether the role waits or exits, and with what bound, is question 3 for design; probe P5 observes what the installed commands actually do against an empty and an unreachable database.
- **F4 — single-instance guarantee mechanism.** *Resolved as a requirement, mechanism still open.* The spec requires that a second instance runs no task and reports, that the first is unaffected, and that a new instance runs tasks after the first stops. Lock file versus database lock, the loser's exit behaviour and whether separate hosts are covered are question 2 for design; probe P2 observes the refusal.
- **F5 — "audit rotation" definition and schedule.** *Resolved.* "Audit rotation" means deleting old rows from the `sqlaudit` audit table, not rotating a log file; the audit module is `privacyidea.lib.auditmodules.sqlaudit` in the shipped template. Default is daily at **02:00 UTC** (`PI_CRON_AUDIT_HOUR=2`), matching the acceptance criteria; `PI_CRON_AUDIT_INTERVAL` overrides the hour. Retention is watermark-based by default (delete down to 25000 rows when the table exceeds 50000) and age-based when `PI_CRON_AUDIT_AGE` is set, which replaces the watermarks; that combination is upstream's, and the installed privacyIDEA 3.14.1 supports `pi-manage audit rotate -hw/-lw/--age/--chunksize`. The 03:00 group in the issue's wanted outcome stays as the other daily cleanups; only audit rotation is at 02:00. Which interface the scheduler calls is question 5 for design.
- **F6 — upstream reference.** *Resolved.* Model: `privacyidea/privacyidea`, `deploy/docker/cron-runner.py` on `master` (read 2026-12-14), invoked by `deploy/docker/entrypoint.sh` when `PI_CRON_MODE=true`, with the `pi-cron` service and `stop_grace_period: 2m` in `deploy/docker/compose.yaml`. The parity claim is limited to that file as read on that date; upstream publishes no tagged copy of it that this repository could pin, and the design/apply must not treat upstream's master as a contract. Two facts matter: upstream's runner has **no** single-instance guard (its compose file only comments "keep this at a single instance"), so this change's guarantee is its own requirement; and upstream sets a 02:00 audit hour and 03:00 daily group exactly as proposed here.
- **F7 — delivery shape.** *Resolved.* One image, a second role selected by `PI_CRON_MODE=true`, no second publishable artifact: `rootfs/` already ships every script and the privacyIDEA console entry points come from the installed package. `docker-compose.yml` (the operator stack) gains the `pi-cron` service; `docker-compose-test.yml` does not, because its harness cannot express exit statuses and signals (see Affected paths). `make run` keeps starting only `pi`, and the README documents starting the scheduler.
- **F8 — CI evidence shape.** *Resolved.* "Scheduler startup" is asserted by a new runtime check, `tests/test-pi-cron.sh`, declared as `checks:` entry `pi-cron` and run as a step in the existing `Test amd64` / `Test arm64` matrix job from the image that job already builds. It asserts P1–P5 plus one due task and the second-instance refusal, from container logs, exit statuses and a row count, never from a private API. The declaration adds a `checks:` entry, so the Security trigger fires; that is confirmed in Impact and the Coordinator's trigger record must include it.
- **F9 — configuration parity.** *Resolved.* The scheduler uses the same rendered `pi.cfg`, the same `PI_DB_*`/`SQLALCHEMY_DATABASE_URI` and the same secret files as the web role, so it supports MariaDB, Postgres and SQLite with no vendor-specific path. `PI_SKIP_BOOTSTRAP=true` skips bootstrap in the web role and the scheduler never bootstraps at all, so a database that was never initialized has no schema and the scheduler runs no task (probe P5). A read-only data directory is acceptable whenever the database is external or the scheduler needs no write there; for SQLite the data directory must be writable, as the web role already requires. The CI check exercises SQLite; external-vendor parity rests on the shared configuration path and is a residual risk, not a separately observed result.
- **Preflight and scope findings.** *Resolved.* The issue is in scope, not a duplicate, and sized Standard; nothing in the triage's clear/in-scope/duplicate findings needs a change to this proposal. The preliminary trigger record (Security, DevOps) is confirmed, with the added `checks:` declaration as a second Security trigger.
