# Controlled schema upgrades

## Why

Web startup currently owns bootstrap and can run schema upgrades. A separate initializer gives managed Compose a clear startup gate and gives operators a recovery point before the selected application image changes an existing schema.

## What Changes

- Add one-shot `pi-init` to the root operator stack, using the selected application image and the same effective database and persistent app state as web and cron. Admit web and cron only after successful initialization, keeping the existing health gates for cron and Caddy.
- **BREAKING** for managed operator Compose. Existing schemas that require migration must use the explicit upgrade path. Ordinary startup can bootstrap an empty target or start against a current schema. Upgrade instructions cover a verified backup, drained writers, the selected image, readiness and recovery. Standalone hooks, flags and migration behavior continue to apply under the container-startup spec.
- Scope managed bootstrap admin credentials to init. Keep existing admin and keys intact, serialize mutating init and make setup failures visible before services are admitted.
- **BREAKING** for managed adoption of populated state without a verified canary. Init refuses before mutation even if a legacy bootstrap marker exists. The controlled upgrade runbook covers recovery of the matching pair.
- Keep recovery selecting the web and dump services correctly, and account for active init instances alongside existing writers.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `container-startup` — standalone lifecycle and managed initialization, serialization and canary behavior.
- `container-configuration` — effective configuration and secret resolution across roles.
- `compose-deployment` — managed dependency gates, shared state, bootstrap secret grants and operator upgrade.
- `maintenance-scheduler` — preflight recognizes initialization completion in both deployment paths.
- `backup-restore` — web selection and writer guards recognize init.

## Impact

Managed rollout requires aligning custom app-state and configuration overrides across all three roles. An unavailable database, incomplete setup, unverified canary or pending migration can block rollout. The operator procedure in `docs/schema-upgrade.md` implements **Managed schema upgrades use a controlled operator path**, including recovery of the paired database and app state after possible mutation. The Developer probes established the feasibility of the underlying operations. `tasks.md` records the implementation evidence required on the reviewed head.

## Affected paths

Rows name the owning requirement or scenario. Braced names identify individual files. Repository guides and workflow consumers should cite the owning requirement or runbook when they describe the affected behavior.

| Path or reader | Coverage or exclusion |
| --- | --- |
| `docker-compose.yml`, `Makefile` local run and cleanup, `README.md` Compose startup and readiness | **Managed startup waits for successful initialization**, **The scheduler service is part of the operator stack** |
| `rootfs/usr/local/bin/{privacyidea_entrypoint,configure_privacyidea,_privacyidea_common}.sh`, `rootfs/usr/local/bin/privacyidea-init.py`, `rootfs/opt/templates/pi-config.template` | **Managed init classifies and serializes target state**, **Bootstrap runs once per data directory**, **Lifecycle hooks run in a fixed order**, **All application roles use consistent effective configuration**. The existing template remains a render consumer and needs no new configuration syntax. |
| `rootfs/usr/local/bin/enckey-canary.py`, `tests/test-enckey-canary.sh` | **A populated managed target lacks a verified canary**, **Startup refuses to serve when the encryption key does not match the database**, **Required setup failure blocks admission**. Keep the existing standalone canary commands and their exit contract. |
| `Dockerfile` runtime defaults and entrypoint, `structure-tests.yaml`, `tests/runtime/auto-update.bats` | **Bootstrap runs once per data directory**, **Startup hands off to gunicorn with exec**, **Managed web cannot repeat initialization** |
| `rootfs/usr/local/bin/pi-cron.py`, `tests/test-pi-cron.sh` | **The scheduler runs no task before the database is ready**, **The scheduler role uses the web role's rendered configuration** |
| `rootfs/usr/local/bin/privacyidea_healthcheck.sh`, `tests/unit/healthcheck-probe.bats`, `Caddyfile`, `caddy-guard.sh` | **The gate follows the supported web listener**, **Failed init blocks application roles**. Probe and proxy internals are excluded because the change consumes existing readiness. |
| `rootfs/opt/privacyidea/{gunicorn_conf.py,audit_rotation.py}`, `tests/runtime/web-audit-rotation.bats` | **A failed web gate starts no rotation**. Rotation rules are excluded because worker ownership and maintenance policy stay in the scheduler capability. |
| `scripts/{recovery-lib,backup,restore}.sh`, `tests/test-backup-restore.sh`, `docs/backup-restore.md`, `README.md` recovery | **Recovery resolves the intended application**, **Recovery requires quiescent application writers**, **External database backup resolves the intended dump service** |
| `docs/app-state-migration.md` | **Legacy application state migration is documented**, **Both roles resolve the same actual mount** |
| `README.md` upgrade and standalone instructions, `docs/schema-upgrade.md` operator upgrade runbook | **Managed schema upgrades use a controlled operator path**, **Bootstrap runs once per data directory**, **A populated managed target lacks a verified canary** |
| `tests/test-compose-secrets.sh`, `tests/render/compose-hardening.bats`, `tests/render/compose-hardening-cases.bats`, `tests/runtime/compose-hardening.bats` | **Managed bootstrap credentials belong to init**, **Managed startup waits for successful initialization** |
| `tests/test-db-uri-encoding.sh`, `tests/integration-provisioned-api.sh`, `tests/helpers/{compose,runtime,load}.bash`, `run-tests.sh`, `tools/bats/manifest`, `.github/workflows/ci.yml` | **All application roles use consistent effective configuration**, **Managed startup waits for successful initialization** or the existing standalone scenarios where those entry points use standalone fixtures. Existing checks remain evidence inputs. |
| `docker-compose-test.yml`, `docker-compose-backup-test.yml`, `example/docker-compose-posgresql.yml` | **Bootstrap runs once per data directory**, **Recovery resolves the intended application**. Retain these as standalone compatibility consumers, including the PostgreSQL example. |
| `AGENTS.md`, `CLAUDE.md`, `docs/project-profile.md`, `openspec/config.yaml` | Startup, config and recovery summaries and declared checks use the requirements above by reference, including **Managed schema upgrades use a controlled operator path**. |
| Current specs `container-startup`, `container-configuration`, `compose-deployment`, `maintenance-scheduler`, `backup-restore` | Deltas own the changed rules. `container-build` and `test-harness` consume runtime and verification contracts without changing build or suite policy. Archives and the format-1 fixture remain historical inputs. |
| OpenSpec step skills, team protocol §§0.2, 3.0, 3.1 and 4.1, Coordinator, Analyst, Architect, Developer and review roles | Consume the change for review or verification. Workflow, role ownership and validation rules are excluded because this change governs application runtime. |
| `docs/release-runbook.md`, release workflow and scripts, demo/build/remote database overlay changes, external audit rotation | Excluded. Release promotion, image inputs, topology separation and external audit rotation have separate owners. |

## Triage findings

1. **Startup gates and state ownership — resolved in scope.** Container startup owns classification, exclusion and fresh-only canary creation. Compose owns regular init completion and health gates. The design uses the observed completion and read-only classification behavior, preserves the standalone contract, and requires integrated evidence for target parity and failure handling before release.
2. **Recovery helper compatibility — resolved in scope.** The design uses the observed project, role, mount and one-off metadata in the existing shared guard. It excludes init from web selection, names the exact active writer, and retains restore's recheck. The existing external backup requirement owns dump-service discovery and authorization.
3. **Upgrade and rollback evidence — resolved in scope.** The explicit-only procedure uses the SMIT-134 digest and a proven newer package revision. Disposable SQLite and MariaDB advanced from `b7c1e4d2a9f3` to `7e3010cbe03e` and recovered a usable prior deployment after injected partial DDL. Tasks require integrated upgrade and paired recovery evidence, including admin/canary refusal and admission gates. SMIT-141 owns cross-change replay.
4. **Upstream and sibling boundaries — resolved in scope.** Use the pinned upstream one-shot startup dependency as the reference. The explicit offline upgrade path addresses existing writers surviving an upstream-style `up`; fatal required setup errors prevent a false successful dependency. Verify these differences through the upgrade and failed-init scenarios. SMIT-139 owns overlay restructuring, SMIT-140 owns build inputs and layers, and SMIT-141 owns integrated release and rollout verification. [Upstream Compose](https://github.com/privacyidea/privacyidea/blob/c1147ded072da04ecd3f92302a2f73711783296e/deploy/docker/compose.yaml) · [Upstream upgrade](https://github.com/privacyidea/privacyidea/blob/c1147ded072da04ecd3f92302a2f73711783296e/deploy/docker/Makefile#L39-L52)
