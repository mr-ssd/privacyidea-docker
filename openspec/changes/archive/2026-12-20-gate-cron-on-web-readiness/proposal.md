# Proposal

## Why

On a cold Compose start, the web container can be running while initialization is still in progress. Starting cron at that point can fail its preflight and leave the scheduler stopped. Verify round 1 also found that the draft startup example selects a different image tag from the local build.

## What Changes

- Keep the readiness ordering prototyped in draft PR #21. An operator's Compose start with the cron profile waits for healthy web and database services before starting the scheduler. Web owns initialization, and the scheduler's preflight and two-minute Compose stop grace still apply.
- Define the probe as a report of web readiness. Compose consumes the reported status for ordering dependent services, including the optional proxy. The probe leaves the web container lifecycle and Gunicorn handoff under their existing owners.
- Document a startup sequence that selects the local build's image. Explain waiting for a progressing bootstrap, retrying after web becomes healthy, and using web logs and Docker health state to diagnose startup and probe failures.
- Record reproducible runtime evidence and obtain DevOps review of dependency ordering.

## Capabilities

### Modified Capabilities

- `compose-deployment` covers the healthy dependencies, cold and warm starts, and delayed or failed initialization.
- `container-build` covers the image probe's readiness reporting and its relationship to the web container lifecycle.

## Impact

Cron may start later on a slow or degraded deployment. If web exhausts its health retry budget while initialization progresses, Compose can return an unhealthy dependency error and leave cron unstarted. Once web reports healthy, the operator can rerun the same start command. An exited web service or persistent probe failure needs diagnosis before retry. The health dependency governs Compose startup, and cron retains its own safety checks.

To roll back, stop the scheduler, restore the previous deployment configuration and matching operator instructions, and keep the existing app and database volumes. Start the web role, verify readiness, then start the scheduler separately under the previous ordering.

The pinned upstream deploy graph gates cron on successful one-shot initialization. Here the web service still initializes the shared state, so its existing readiness signal closes the startup race. SMIT-138 owns the one-shot initialization graph. [Pinned upstream Compose](https://github.com/privacyidea/privacyidea/blob/c1147ded072da04ecd3f92302a2f73711783296e/deploy/docker/compose.yaml#L117-L173)

## Affected paths

| Path | Coverage or scope |
| --- | --- |
| `docker-compose.yml` operator `pi-db`, `pi`, `pi-cron` and `caddy` startup | **The scheduler service is part of the operator stack** and **The privacyIDEA service reports readiness through compose** cover cron and the existing proxy consumption of web health. |
| Shared `pi_app_data` volume and bootstrap marker, DB and secret settings | **The scheduler inherits the web role's data and keys** and **Cold startup waits for healthy dependencies**. Storage, schema and secret handling stay under their existing contracts. |
| `rootfs/usr/local/bin/privacyidea_entrypoint.sh` and `rootfs/usr/local/bin/pi-cron.py` | **A container that never serves readiness** and **Stop grace period** cover the relevant boundaries. Standalone preflight and refusal remain in `maintenance-scheduler`. These programs require no edits for the ordering change. |
| Probe and image wiring in `rootfs/usr/local/bin/privacyidea_healthcheck.sh`, `Dockerfile`, `example/docker-compose-posgresql.yml` | **The runtime image declares a readiness healthcheck** and **The privacyIDEA service reports readiness through compose** cover the shared probe. The edit is limited to the probe header. The example has no scheduler to order. |
| `README.md` scheduler, readiness, and recovery instructions and `Makefile` build, run, secrets, and cleanup entry points | **The documented local scheduler start selects a built image**, **Slow initialization can be retried**, **Failed initialization holds the scheduler**, **Local run target stays single-service**, and **The documented cleanup stops the scheduler**. The recovery instructions already wait for web readiness. Existing Make targets supply the image and secrets. |
| `tests/test-compose-secrets.sh`, `tests/unit/healthcheck-probe.bats`, `tests/test-pi-cron.sh`, Compose hardening checks and `structure-tests.yaml` | Evidence for the rendered dependencies, listener selection, standalone preflight and shutdown, and shipped probe. The disposable runtime matrix supplements these checks. |
| `docker-compose-test.yml`, `docker-compose-backup-test.yml`, `docs/backup-restore.md`, `docs/app-state-migration.md` | Excluded from changing startup ordering. These exercise integration or recovery and use their own lifecycle procedures. |
| One-shot initialization, release pipeline, network exposure and listener configuration | Excluded. The change reuses existing services, health reporting and startup ownership. |

## Triage findings

- **Resolved — sizing and contract drift.** Mika confirmed Standard in decision `01a28f78-d1fe-773e-8b9f-e741f15a23f3` after Verify round 1 found changes to the scheduler and probe contracts. The two deltas reconcile those contracts with the reviewed prototype and put them through Proposal Review.
- **Resolved — ownership overlap with SMIT-138.** Stage 2's shared app-state mount has landed. SMIT-137 addresses the startup race in the existing graph. SMIT-138 owns the one-shot initialization graph and follows this issue.
- **Resolved for feasibility — startup example and diagnostics.** The Developer built the local image in a clean prototype checkout and started cron with the proposed README command after both dependencies became healthy. The shared runner needed a host-port-only override. Task 2.2 records the result and requires the candidate repeat.
- **Resolved for feasibility — runtime evidence gap.** Mika observed cold and warm startup, delay and refusal, and the listener matrix. The Developer also exhausted the shipped health retry budget with a disposable probe override, saw cron held after Compose exited, then let web report healthy and started cron by rerunning the same command. Task 3.4 records the observation and requires the candidate repeat.
- **Resolved — optional proxy evidence.** Task 1.1 records the rendered healthy-web dependency for Caddy and requires a separate readback on the candidate.
- **Still open for Apply — local structure evidence.** Verify round 1 could not run `structure` because `container-structure-test` was absent from PATH. The Apply record must account for this declared check independently of CI.
