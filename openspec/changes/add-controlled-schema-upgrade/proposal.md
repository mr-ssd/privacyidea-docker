# Controlled schema upgrades

## Why

Web startup currently owns bootstrap and can run schema upgrades. A separate initializer gives managed Compose a clear startup gate and gives operators a recovery point before the selected application image changes an existing schema.

## What Changes

- Add one-shot `pi-init` to the root operator stack, using the selected application image and the same effective database and persistent app state as web and cron. Admit web and cron only after successful initialization, keeping the existing health gates for cron and Caddy.
- **BREAKING** for bare managed Compose startup. Use `scripts/managed-compose.sh` for managed startup, lifecycle, upgrade and recovery actions. It validates a single deployment generation before writes. Bare managed startup without the generation reference refuses.
- **BREAKING** for managed operator Compose. Existing schemas that require migration must use the explicit upgrade path. Ordinary startup can bootstrap an empty target or start against a current schema. Upgrade instructions cover a verified backup, drained writers, the selected image, readiness and recovery. Standalone hooks, flags and migration behavior continue to apply under the container-startup spec.
- Scope managed bootstrap admin credentials to init. Keep existing admin and keys intact, serialize mutating init and make setup failures visible before services are admitted.
- **BREAKING** for managed adoption of populated state without a verified canary. Init refuses before mutation even if a legacy bootstrap marker exists. The controlled upgrade runbook covers recovery of the matching pair.
- Deliver the public controlled upgrade through verification and traffic release. Migration or verification failure leaves traffic stopped and directs operators to the existing manual restore procedure.
- Keep recovery selecting the web and dump services correctly, and account for active init instances alongside existing writers.

## Deferred scope

[SMIT-142](mention://issue/01a296a9-90db-78ed-bd65-fe00df4f318b) owns the automated rollback command, prior-stack replay and verification, clean-destination recovery and the dedicated rollback matrix. The internal rollback and clean-destination methods pushed through `833b7c6` remain preserved as non-gating work in progress. A rollback request is refused without deployment changes.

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

Managed operators supply ordered Compose files and selected profiles to the launcher. Trusted host configuration, hooks and secret sources remain fixed for each referencing container's lifetime. The launcher checks effective inputs in read-only probes, refuses ambiguous grants or per-role drift, and retains generations in an operator-owned store on the verified local rootful Docker host. A per-project lock serializes all actions. Managed stop and down preserve the database and unrelated workloads. The upgrade runbook in `docs/schema-upgrade.md` covers preflight and isolated verification, private stdin login and manual failure recovery through `docs/backup-restore.md`. MariaDB dump import and restoration of matching app state and keys are separate manual steps. Secrets-only restore performs neither. The fifth probe used a rootless amd64 runner after access to its rootful socket was denied. It demonstrated store and lock primitives, scoped operations and stripped-verifier login on disposable fixtures. The recorded rootful Docker verification waiver applies. Native arm64 and the 14-minute provisioning, 25-minute suite and five-minute cleanup bounds remain Apply/CI evidence.

The operator verifier requires the selected-image revision, applicable existing key and canary checks, isolated readiness and existing-admin login before release. The isolated restored copy confirms the matching pair and required inputs before migration. Optional HOTP and audit checks gate release only when selected during upgrade preflight. Disposable SQLite and MariaDB coverage includes both mandatory seeded checks and unseeded deployments.

## Affected paths

Rows name the owning requirement or scenario. Braced names identify individual files. Repository guides and workflow consumers should cite the owning requirement or runbook when they describe the affected behavior.

| Path or reader | Coverage or exclusion |
| --- | --- |
| `docker-compose.yml`, `Makefile` run, cleanup, backup and restore, `README.md` Compose startup and readiness | **Managed startup waits for successful initialization**, **Managed actions preserve unrelated services and recovery state**, **Managed Make recovery uses the launcher**, **The scheduler service is part of the operator stack** |
| `scripts/managed-compose.sh`, `scripts/managed-compose.py`, `scripts/managed-evidence.py`, operator-owned `PI_MANAGED_STORE` and its project generation store and `launcher.lock`, managed role references and `tests/runtime/compose-hardening.bats` | **Managed operations use a validated deployment generation**, **Unsupported host or store is refused**, **Concurrent actions on a project are refused**, **Host inputs and consumer grants cannot be verified**, **One role diverges from the shared deployment**, **Bare managed startup lacks a validated reference**, **Init is stopped while a child is active** and **Managed schema upgrades use a controlled operator path**. Extend the existing declared `compose-hardening-image` runtime check and its CI execution. |
| `rootfs/usr/local/bin/{privacyidea_entrypoint,configure_privacyidea,_privacyidea_common}.sh`, `rootfs/usr/local/bin/privacyidea-init.py`, `rootfs/opt/templates/pi-config.template` | **Managed roles agree with their service and scheduler mode**, **Resolution-only probe returns effective configuration**, **Managed init classifies and serializes target state**, **Bootstrap runs once per data directory**, **Lifecycle hooks run in a fixed order**, **All application roles use consistent effective configuration**. The existing template remains a render consumer and needs no new configuration syntax. |
| `rootfs/usr/local/bin/enckey-canary.py`, `tests/test-enckey-canary.sh` | **A populated managed target lacks a verified canary**, **Startup refuses to serve when the encryption key does not match the database**, **Required setup failure blocks admission**. Keep the existing standalone canary commands and their exit contract. |
| `Dockerfile` runtime defaults and entrypoint, `structure-tests.yaml`, `tests/runtime/auto-update.bats` | **Bootstrap runs once per data directory**, **Startup hands off to gunicorn with exec**, **Managed web cannot repeat initialization** |
| `rootfs/usr/local/bin/pi-cron.py`, `tests/test-pi-cron.sh` | **The scheduler runs no task before the database is ready**, **The scheduler role uses the web role's rendered configuration** |
| `rootfs/usr/local/bin/privacyidea_healthcheck.sh`, `tests/unit/healthcheck-probe.bats`, `Caddyfile`, `caddy-guard.sh` | **The gate follows the supported web listener**, **Failed init blocks application roles**. Probe and proxy internals are excluded because the change consumes existing readiness. |
| `rootfs/opt/privacyidea/{gunicorn_conf.py,audit_rotation.py}`, `tests/runtime/web-audit-rotation.bats` | **A failed web gate starts no rotation**. Rotation rules are excluded because worker ownership and maintenance policy stay in the scheduler capability. |
| `scripts/{recovery-lib,backup,restore}.sh`, `tests/test-backup-restore.sh`, `docs/backup-restore.md`, `README.md` recovery | **Recovery resolves the intended application**, **Recovery requires quiescent application writers**, **External database backup resolves the intended dump service**, **Controlled upgrade preflight verifies the matching recovery pair**, **Managed recovery uses the verified canonical deployment** |
| `scripts/managed-pair.py` | **Controlled upgrade preflight verifies the matching recovery pair**. Internal clean-destination recovery is deferred to SMIT-142. |
| `docs/app-state-migration.md` | **Legacy application state migration is documented**, **Both roles resolve the same actual mount** |
| `README.md` upgrade and standalone instructions, `docs/schema-upgrade.md` operator upgrade runbook | **Managed schema upgrades use a controlled operator path**, **Isolated verifier checks readiness and existing admin**, **Controlled upgrade uses a recorded verification plan**, **Bootstrap runs once per data directory**, **A populated managed target lacks a verified canary** |
| `tests/test-compose-secrets.sh`, `tests/render/compose-hardening.bats`, `tests/render/compose-hardening-cases.bats`, `tests/runtime/compose-hardening.bats` | **Managed bootstrap credentials belong to init**, **Managed startup waits for successful initialization** |
| `tests/test-db-uri-encoding.sh`, `tests/integration-provisioned-api.sh`, `tests/helpers/{compose,runtime,load}.bash`, `run-tests.sh`, `tools/bats/manifest`, `.github/workflows/ci.yml` | **All application roles use consistent effective configuration**, **Managed startup waits for successful initialization** or the existing standalone scenarios where those entry points use standalone fixtures. Existing checks remain evidence inputs. |
| `docker-compose-test.yml`, `docker-compose-backup-test.yml`, `example/docker-compose-posgresql.yml` | **Bootstrap runs once per data directory**, **Recovery resolves the intended application**. Retain these as standalone compatibility consumers, including the PostgreSQL example. |
| `AGENTS.md`, `CLAUDE.md`, `docs/project-profile.md`, `openspec/config.yaml`, `tools/openspec/check-wiring.mjs` | Startup, config and recovery summaries cite **Managed schema upgrades use a controlled operator path**. Keep the declared `compose-hardening-image` command and move it to a dedicated native four-cell CI job. Update `EXPECTED_JOB`, check notes, version dispatch and fixture/time bounds. Other `test` job checks retain their existing scope. The wiring checker remains a consumer of that declaration. |
| Current specs `container-startup`, `container-configuration`, `compose-deployment`, `maintenance-scheduler`, `backup-restore` | Deltas own the changed rules. `container-build` and `test-harness` consume runtime and verification contracts without changing build or suite policy. Archives and the format-1 fixture remain historical inputs. |
| OpenSpec step skills, team protocol §§0.2, 3.0, 3.1 and 4.1, Coordinator, Analyst, Architect, Developer and review roles | Consume the change for review or verification. Workflow, role ownership and validation rules are excluded because this change governs application runtime. |
| `docs/release-runbook.md`, release workflow and scripts, demo/build/remote database overlay changes, external audit rotation | Excluded. Release promotion, image inputs, topology separation and external audit rotation have separate owners. |

## Triage findings

1. **Startup gates and state ownership — resolved in scope.** The launcher validates one deployment-wide reference using fixed trusted inputs, isolated role probes and verified grants. A new invocation requires a fresh generation with no reuse of stale admission. Container startup owns selector consistency before hooks, target classification, exclusion and fresh-only canary creation. The launcher requires a verified local rootful daemon, a safe operator-owned store and a nonblocking project lock. Compose owns regular init completion, bounded init shutdown and health gates. Standalone behavior stays under the existing contract. Tasks cover bare-start refusal and divergence before writes.
2. **Recovery helper compatibility — resolved in scope.** The shared `PI_MANAGED_ROLE=init` selector and observed project, mount and one-off metadata exclude init from web selection and include it in writer census. An active one-off is drained by exact container ID and restore rechecks before writes. Make backup and restore use the launcher, saved canonical model and recorded project and profiles. Legacy intake verifies deployed attachments and grants. Recovery actions do not start or stop services. Existing dump-service authorization applies.
3. **Upgrade evidence — resolved in scope.** Verify the matching recovery pair and required inputs in private scratch before any schema write. Exercise the public upgrade from a known older revision through traffic release on seeded and unseeded SQLite and MariaDB fixtures. Check the selected image's expected head, applicable key/canary, isolated readiness, existing-admin login and selected optional evidence. Migration or verification failure leaves traffic closed with manual recovery guidance. Existing probes establish revision advance, scratch preflight and verifier feasibility. Public upgrade and integrated seeded/unseeded checks remain Apply evidence. [SMIT-142](mention://issue/01a296a9-90db-78ed-bd65-fe00df4f318b) owns automated recovery and its matrix.
4. **Upstream and sibling boundaries — resolved in scope.** Use the pinned upstream one-shot startup dependency as the reference. The explicit offline upgrade path addresses existing writers surviving an upstream-style `up`; fatal required setup errors prevent a false successful dependency. Verify these differences through the upgrade and failed-init scenarios. SMIT-139 owns overlay restructuring, SMIT-140 owns build inputs and layers, and SMIT-141 owns integrated release and rollout verification. [Upstream Compose](https://github.com/privacyidea/privacyidea/blob/c1147ded072da04ecd3f92302a2f73711783296e/deploy/docker/compose.yaml) · [Upstream upgrade](https://github.com/privacyidea/privacyidea/blob/c1147ded072da04ecd3f92302a2f73711783296e/deploy/docker/Makefile#L39-L52)
