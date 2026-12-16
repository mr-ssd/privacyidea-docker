# Proposal

## Why

The audit-rotation integration check spends most of its wall-clock time deliberately waiting: `PI_CRON_AUDIT_INTERVAL` accepts only whole minutes or `m`/`h`/`d`, so every scenario that needs the timer to fire waits for a real minute tick, while the lifecycle scenarios use long grace windows and large seeded fixtures to keep rotation in flight. At this head the timer is already monotonic from worker start and treats the interval as an opaque positive duration; only the parser's unit set imposes the one-minute floor. The web role and the scheduler role share the image and the same maintenance-scheduler capability, so the observable schedule contract changes with the parser.

## What Changes

- **Seconds in `PI_CRON_AUDIT_INTERVAL`.** Accept a positive whole number with an `s` suffix (for example `5s`), alongside the existing `m`, `h` and `d` suffixes; a bare number remains whole minutes and `0`, fractional, malformed or out-of-range values keep the existing warning and 02:00 UTC daily fallback, without disabling rotation. The ten-year ceiling is preserved, expressed in seconds. The timer runs intervals in seconds on the monotonic clock; the enabled start line keeps `every:<minutes>m` for whole-minute values and uses `every:<seconds>s` otherwise, so existing whole-minute assertions remain valid. Values under 60 seconds log a fixed startup warning, `[pi-cron] warning: PI_CRON_AUDIT_INTERVAL under 60s; production deployments should use at least 1m`, and the README documents the production guidance that rotation intervals should be at least 60 seconds. The warning never echoes the raw value.
- **Faster runtime fixtures and grace windows in `tests/test-web-audit-rotation.sh`.** Tick waits use a short seconds interval instead of minute ticks; the `drain` and `docker-grace` scenarios use a small configured `GUNICORN_GRACEFUL_TIMEOUT` rather than 90 seconds, and `gunicorn-grace` keeps its existing small value; lifecycle seeds and task timeouts are reduced while keeping rotation observably mid-flight (partial committed batch, stop or kill while running). No scenario is removed and no assertion is weakened: scenario count and assertions stay unchanged, to be confirmed by QA at Verify.
- **Operator documentation.** README updates the `PI_CRON_AUDIT_INTERVAL` table row and audit-rotation prose with the `s` suffix, the production floor guidance, the sub-minute startup warning and the unchanged invalid/out-of-range fallback.
- **Evidence.** Re-measure and record the before/after runtime of both `tests/test-web-audit-rotation.sh` and `tests/test-pi-cron.sh` and of the `Test <arch>` CI job; `tests/test-pi-cron.sh` is unchanged and only timed, because `PI_CRON_AUDIT_INTERVAL` belongs to the web role and the scheduler role has no audit settings.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `maintenance-scheduler`: the requirement "Audit rotation schedule is configurable by hour or interval" gains the `s` suffix, seconds-based start-line display, the sub-minute startup warning and explicit out-of-range fallback scenarios; existing schedule scenarios are kept verbatim.

## Affected paths

Every path that reads, documents or exercises the changed interval rule is listed here; each is either covered by a requirement/scenario or excluded with its reason.

| Path | Disposition |
| :--- | :--- |
| `rootfs/opt/privacyidea/audit_rotation.py` | **Covered** by modified requirement "Audit rotation schedule is configurable by hour or interval" (parser, timer interval, start-line format and sub-minute warning) and its scenarios "Seconds suffix is accepted", "Bare and minute-suffix intervals remain minutes", "Non-whole-minute seconds interval reports seconds", "Sub-minute interval warns", "One-minute interval does not warn" and "Out-of-range or malformed seconds interval falls back". |
| `openspec/specs/maintenance-scheduler/spec.md` | **Covered** by the delta MODIFIED requirement "Audit rotation schedule is configurable by hour or interval" in this change. |
| `tests/test-web-audit-rotation.sh` | **Covered** by the scenarios "Seconds suffix is accepted", "Bare and minute-suffix intervals remain minutes", "Non-whole-minute seconds interval reports seconds", "Sub-minute interval warns", "One-minute interval does not warn" and "Out-of-range or malformed seconds interval falls back" through the declared `web-audit-rotation` check, and by the existing interval-display scenarios it already asserted; the file also holds the runtime fixtures and grace-window changes whose observed baseline is quoted under "Baseline and feasibility observations". |
| `README.md` | **Covered** by modified requirement "Audit rotation schedule is configurable by hour or interval" and scenario "Sub-minute interval warns"; the table row and prose document the `s` unit, the production floor and the warning. |
| `tests/test-pi-cron.sh` | **Excluded**: the scheduler role carries no audit settings and does not read `PI_CRON_AUDIT_INTERVAL`; the script is unchanged and only timed for before/after evidence. |
| `rootfs/usr/local/bin/pi-cron.py` | **Excluded**: the maintenance scheduler role has no audit rotation or audit settings; it reads no interval. |
| `rootfs/opt/privacyidea/gunicorn_conf.py` | **Excluded**: its `post_worker_init`/`worker_exit` call `audit_rotation.start()` and the worker lifecycle is unchanged; it reads no interval grammar. |
| `docker-compose.yml` | **Excluded**: the `pi` service passes `PI_CRON_AUDIT_INTERVAL` through verbatim as an environment entry without interpreting its unit or grammar; no edit needed. |
| `tests/test-compose-secrets.sh` | **Excluded**: it verifies pass-through names and verbatim values (including the sample `5`, still valid bare minutes) and does not interpret the interval grammar; no edit needed. |
| `openspec/config.yaml` | **Excluded**: its context names the checks and roles but does not restate the interval grammar; the declared checks list is unchanged. |
| `.github/workflows/ci.yml` | **Excluded**: it runs the two checks with existing timeouts and does not read the interval; the `Test <arch>` job duration is recorded as evidence, and no workflow change is needed. |
| `structure-tests.yaml` | **Excluded**: it asserts the audit module's path and compilation only; the module keeps its path and compiles, no interval rule is read. |
| `AGENTS.md` | **Excluded**: it names the scheduler/audit files and test commands but states no interval grammar or production guidance; no edit needed. |
| `CLAUDE.md` | **Excluded**: same as `AGENTS.md`; it describes the rotation contract without restating the interval grammar. |
| `docs/project-profile.md` | **Excluded**: stale profile that records neither the interval rule nor audit rotation; unchanged. |
| `openspec/changes/archive/**` | **Excluded**: historical archived changes are read-only record; not edited by this change. |

## Triage findings

1. **Stale sequencing premise — resolved by events.** SMIT-92 is `done`; PR #10 (`Merge pull request #10 from mr-ssd/openspec/SMIT-92-add-pi-cron-scheduler`, commit `5d92d16433e5a93e637ec776fc2d1e2ba302c6ef`) is the base of this branch `openspec/SMIT-124-update-audit-rotation-runtime`, and the archived `add-pi-cron-scheduler` change is already on main. The sequencing condition is satisfied and no SMIT-92 conflict remains.
2. **Overlap with SMIT-126 (backlog) — not a duplicate; left untouched.** SMIT-126's Low code-level findings on `tests/test-web-audit-rotation.sh:65,81` (recorder readiness), `tests/test-web-audit-rotation.sh:334` (worker identity) and `rootfs/opt/privacyidea/audit_rotation.py:93` (URL authority) are not fixed here. This change edits only interval arguments, bounded waits, grace-window parameters, fixture seeds/timeouts and the schedule parser/timer/warning; it leaves those hunks and the destination URI authority code untouched, so SMIT-126 remains a separate follow-up without conflicting edits.
3. **Overlap with SMIT-119 (todo) — not a duplicate; boundary stated.** Runtime work stays in the existing bash harness and existing test script; a bats-core harness migration is out of scope and this change adds or moves no harness files. SMIT-119 retains the harness migration; this change does not rewrite the shell harness structure or introduce bats.
4. **Runtime observations are part of acceptance evidence — resolved for this head.** The before timings in the issue came from SMIT-92's checkout; this proposal records the baseline measured at this head (`5d92d164`) with its probe under "Baseline and feasibility observations". Apply re-measures both scripts and the CI job on the exact handed-off head, and QA confirms scenario count and semantics are unchanged at Verify.
5. **Open decision: production guidance for sub-minute values — settled.** This proposal chooses **both** a documented production floor of 60 seconds in the README **and** a fixed startup warning for accepted intervals below 60 seconds. The warning is observable in logs without echoing the raw value, the parser remains a general seconds-unit contract rather than a hidden test-only backdoor, and invalid or out-of-range values keep today's fail-safe daily 02:00 UTC fallback. The delta spec and README task both carry this behavior.

## Baseline and feasibility observations

Observed at this head (`5d92d16433e5a93e637ec776fc2d1e2ba302c6ef`) with the image built from the same `rootfs` files (the `privacyidea:test` image hashes match the checkout for `audit_rotation.py` and `gunicorn_conf.py`):

- **Parser probe (before change):** running `audit_rotation.schedule()` in the image gave:
  - `PI_CRON_AUDIT_INTERVAL=5s` -> `[pi-cron] warning: invalid PI_CRON_AUDIT_INTERVAL; using 02:00Z` and `(0, 2)` (daily 02:00 UTC), proving the seconds value is currently refused.
  - `PI_CRON_AUDIT_INTERVAL=1m` -> `(1, 0)` and the start line `[pi-cron] start timezone=UTC audit=enabled/every:1m`.
  - no interval with `PI_CRON_AUDIT_HOUR=2` -> `(0, 2)`.
- **Baseline timed runs at this head (probe: `time bash tests/test-web-audit-rotation.sh` and `time bash tests/test-pi-cron.sh` with `IMAGE=privacyidea:test`, sequential on the local runner):**
  - `tests/test-web-audit-rotation.sh`: exit 0, **1354 s (22m34s)**.
  - `tests/test-pi-cron.sh`: exit 0, **527 s (8m47s)**; the script self-reported `[PASS] all pi-cron scenarios passed in 526s`.
- **Scenario inventory at this head:** `tests/test-web-audit-rotation.sh` emitted 25 `PASS` lines and assigns 31 named scenario labels (preflight, bootstrap, retention, loaded-override, environment-only, trailing-comma, mariadb-service, mariadb-shipped-refusal, mariadb-raw-env-refusal, external-override-refusal, mariadb-sqlite-override, sqlite-default-control, absence-missing, absence-relative, absence-memory, absence-closed-port, absence-invalid-rotate, absence-invalid-watermarks, configuration-and-locks, worker-ownership, drain, docker-grace, gunicorn-grace, kill-child, timeout, kill-owner, tls, failed-web-gate, skip-bootstrap, readonly-lock, cleanup); `tests/test-pi-cron.sh` emitted 21 `[scenario]` lines plus `[PASS] all pi-cron scenarios passed in 526s`. Scenario labels/assertions are the comparison baseline for Apply and QA.
- **Feasibility prototype probe (seconds interval):** a temporary uncommitted copy of `audit_rotation.py` with the proposed parser/timer change, mounted read-only into a probe container with `PI_CRON_AUDIT_INTERVAL=5s`, produced `[pi-cron] warning: PI_CRON_AUDIT_INTERVAL under 60s; production deployments should use at least 1m` then `[pi-cron] start timezone=UTC audit=enabled/every:5s`, ticked on the 5-second interval, and after seeding 12 rows at high 10 / low 5 deleted 7 rows (`[pi-cron] task=audit outcome=ok rc=0 duration_ms=2435 rows_deleted=7`, rows 12 -> 5).
- **Small-seed rotation timing probe:** running the rotation child directly against a bootstrapped image database at chunksize 1 deleted 90, 190 and 390 rows for 100, 200 and 400 seeded rows in 2.63 s, 2.91 s and 3.66 s respectively (all rc=0), showing a startup floor of about 2.4 s plus roughly 4 ms per row. Smaller seeds therefore keep rotation observable in flight for seconds, settling the fixture-shrinking assumption for task 2.2.
- **Feasibility conclusion:** the delta is limited to the parser/timer unit representation and test timing/fixture parameters; the timer already schedules arbitrary positive intervals monotonically, and existing scenario assertions (schedule lines `every:1m`, rotation in-flight partial commits, drain completion, graceful-timeout kill, orphan deadline and refusal pairs) remain the same. The Apply re-measurement task carries these baseline numbers and requires quoted after numbers plus a scenario-name inventory diff showing no scenario was removed or weakened.

## Impact

**User-visible impact.** Operators can set `PI_CRON_AUDIT_INTERVAL` with an `s` suffix (for example `5s`) to rotate audit rows on a seconds interval; whole-minute values (bare numbers and `m`/`h`/`d`) keep their current meaning, and the default 02:00 UTC daily schedule is unchanged. Sub-minute intervals are enabled but log `[pi-cron] warning: PI_CRON_AUDIT_INTERVAL under 60s; production deployments should use at least 1m`, and the README documents the 60-second production floor. Invalid, blank, zero or out-of-range values keep the same warning and daily fallback. Destination acceptance, retention, single-owner locking, refusal pairs, stop draining and log-secret rules are unchanged. Runtime of the audit-rotation integration check and the `Test <arch>` CI job drops, with the same scenarios and assertions.

**Changed files.** `rootfs/opt/privacyidea/audit_rotation.py`, `tests/test-web-audit-rotation.sh`, `README.md`, and the `maintenance-scheduler` delta spec. No new dependency, image change, Compose change, scheduler script change or CI workflow change is needed.

**Out of scope, with reasons.**

- Changing what any scenario asserts or dropping/renaming a scenario: this is a latency and interval-unit change; QA confirms scenario count and semantics are unchanged.
- The bats-core harness migration of SMIT-119, or fixing the Low findings of SMIT-126: separate follow-ups.
- Trimming the CI matrix (arm64 gating) or lowering `timeout-minutes`: out of scope per the issue; the job simply gets faster.
- External (non-SQLite) audit rotation or changes to retention/destination/writer rules: deferred to SMIT-123/tracked elsewhere.
- Any new external dependency, service or secret: none needed.

**Risks.**

- **Sub-minute rotation deletes more often than operators expect.** Mitigated by the startup warning, the documented production floor of 60 seconds and the README table; the default remains daily 02:00 UTC. A sub-minute value is an explicit opt-in.
- **Timer unit representation could regress minute-interval behavior.** Mitigated by keeping existing `every:<minutes>m` assertions, the configuration matrix rows for bare/`m`/`h`/`d` values, and the unchanged `Probe` monotonic-slot check adapted to seconds; QA verifies existing scenarios are unchanged.
- **Smaller fixtures or grace windows could make the lifecycle scenarios flaky on slower runners.** Mitigated by observed baseline timings and chosen margins (partial-batch observation, kill/stop while still in flight, bounded waits), and by running the declared `web-audit-rotation` check and CI twice at Verify; assertions are not weakened.
- **Rollback.** Revert this commit (or restore the previous image and Compose definitions). There is no schema, data, secret or persistent-state migration: the change only alters accepted interval syntax, timer internal units, start-line formatting, a startup warning and test/doc content. After rollback, a previously configured `s` value becomes invalid again and falls back to daily 02:00 UTC with the existing warning (fail-safe), and whole-minute values behave as before.
