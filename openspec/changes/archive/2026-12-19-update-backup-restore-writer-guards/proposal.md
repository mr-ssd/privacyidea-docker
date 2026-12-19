# Recovery target and writer guards

## Why

Backup and restore can reject an otherwise valid cron-enabled stack as ambiguous, or miss a running cron writer when its profile is omitted. Selecting the first container or mount can also capture or replace state on the wrong target.

## What Changes

- Add `--app-service <service>` to both helpers, including secrets-only restore. With no override, accept one eligible web service with a supported vendor. An explicit choice must identify an eligible web service in the selected Compose project. Selection never narrows the writer check.
- Add `--db-service <service>` to backup for an external-database logical dump. With no override, infer a unique service from an exact match to the configured database host in the selected stack. An override identifies the in-project service that runs the dump client, while the selected app's configured database endpoint remains authoritative. Before any credential transfer, require the dump service to have an explicit grant for the exact Compose secret used by the selected app's database password and verify that grant on its unique running container. Hold the credential in a private location created for that run and remove only that location. Refuse unknown, ambiguous, unauthorized or unavailable targets without fallback. SQLite rejects a database-service override. Restore retains full SQLite and secrets-only recovery for supported archive vendors.
- Require exactly one app container and one supported mount at `/data/privacyidea` for backup and full restore. Use the actual volume identity or bind source. Compare the attachment with any explicit mount declaration on the selected web service. Allow an image-provided anonymous app volume and a stopped legacy cron container with its own anonymous mount.
- In the selected project, check the containers of every web service (a container configured with `PI_DB_VENDOR`), containers with `PI_CRON_MODE=true` across all profiles, and containers with the same actual app-data attachment at `/data/privacyidea`. Unrelated services such as the demo WordPress stack and proxy may keep running. Refuse when a relevant writer is active or the helper cannot establish its state. Restore checks again immediately before its first write, because verifying an archive takes time. Stop and drain web and cron before running recovery and keep them stopped until it is complete. Keep the database serving a logical dump.
- Keep archive format 1, memory-backed encrypted backup staging, verification and rollback. Retain secrets-only recovery before containers exist, and apply the writer check if the stack already has containers.

## Capabilities

### Modified Capabilities

- `backup-restore` changes target selection, verifies the app-state mount and requires writer quiescence across recovery modes. It explicitly supports compatible pre-change format-1 archives.

## Impact

Operators can use explicit selectors to resolve ambiguous stacks. **BREAKING** stacks with ambiguous container or mount identity, contradictory attachment metadata, or a running writer that previously went unchecked will now refuse before staging or writing deployment state. Diagnostics identify the implicated service or mount and the corrective action without printing secrets.

The helper-only change leaves runtime topology and dependencies outside the change. If a rollout must be reverted, revert the helpers and recovery instructions together, retain the same archives, and manually confirm web and cron are stopped and the target mount is correct before using the prior helpers. The existing restore rollback covers interrupted installs.

At the [pinned upstream audit revision](https://github.com/privacyidea/privacyidea/tree/c1147ded072da04ecd3f92302a2f73711783296e/deploy/docker/scripts), upstream dumps live MariaDB and leaves application quiescence to the operator during restore. Retain downstream's verified archive and rollback so installed keys and database stay paired, and retain memory-backed encrypted staging to keep plaintext archives off disk. The existing backup/restore checks demonstrate these properties, with an `age` shim for encrypted staging and for decryption before verification. The new writer-refusal scenarios verify the additional guard. SMIT-141 owns the evidence for a round trip with the real `age` tool.

## Affected paths

| Path or entry point | Coverage or scope |
| --- | --- |
| `scripts/backup.sh` | Recovery resolves the intended application, mount and dump service. Recovery requires quiescent application writers. The archive contract stays at format 1. |
| `scripts/restore.sh`, including force and secrets-only | Same application and writer requirements. Full restore verifies the app mount. The existing secrets-only scenario covers the rebuilt-host exception. Archive verification covers format 1 and rollback. |
| `scripts/recovery-lib.sh` (new) | Application selection, mount verification and writer checks, sourced by both helpers so the guards stay identical. Same requirements as the helpers. |
| Docker Compose project identity and rendered services, live container labels, runtime roles, app mounts, dump-service secret grants and mapped host secret files | Recovery selection and quiescence requirements. Archive and secret-install requirements continue to govern what is read or written. |
| `tests/test-backup-restore.sh`, `docker-compose-backup-test.yml` | Declared checks cover selection, credential grants, actual attachment, writer refusals, drained recovery, prior archives, shim staging and rollback. The tracked fixture retains its named-volume default and gains an opt-in cron profile. Other variants use disposable YAML through `PI_COMPOSE_FILE`. |
| `tools/fixtures/backup-f9dd56e.txt` (new) | Verbatim pre-change backup helper, run by the declared SQLite check to produce the format-1 archive for **Pre-change format-1 archive verifies**. Not an operator entry point. |
| `README.md` Backup and restore, Refusals, and Recovering a rebuilt host | Link the recovery procedure and align target selection, drain instructions and refusals with the delta. Coordinate the shared README edit before Apply. |
| `docs/backup-restore.md` | Operator instructions for application and database selection, grant verification, writer drain, format-1 recovery and rebuilt-host recovery. |
| `AGENTS.md` | Update recovery and fixture guidance to match the target and writer checks. |
| `CLAUDE.md` | Update backup/restore round-trip coverage, fixture guidance and operator entry points. |
| `Makefile` backup, restore, and cleanup | Existing option forwarding is covered by the make-target requirement. Excluded from edits. Recovery instructions supply a drain sequence that leaves a dump database running. |
| `.github/workflows/ci.yml`, `openspec/config.yaml`, `tests/helpers/compose.bash` | Existing evidence entry points and fixture classification are reused. Excluded from edits because the existing checks can exercise the changed fixture and harness. |
| `docker-compose.yml`, `example/docker-compose-posgresql.yml`, `Dockerfile` and runtime web/cron entrypoints | Existing stack and image contracts are inputs to target resolution. Excluded from edits. SMIT-135 owns shipped app-mount wiring and legacy reattachment or migration. |
| `openspec/specs/compose-deployment/spec.md` | Existing classification of the backup fixture still applies. Excluded from spec changes. |

## Triage findings

- **F1 — Resolved in proposal scope.** SMIT-135 owns shipped mount wiring and the legacy volume migration note. SMIT-136 uses the selected web container's actual attachment and can land against current stacks. Use a dedicated recovery note. Before Apply, confirm that SMIT-135 leaves the README recovery section and backup fixture to SMIT-136, or serialize any shared edit through the Coordinator.
- **F2 — Resolved in the proposed contract.** The two selectors, selected web mount verification, credential grant and project-scoped writer guard are specified above and in the delta. A live probe exposed cron with its profile omitted and identified anonymous, named and bind mounts from observed attachments.
- **F3 — Resolved.** A legacy archive is a format-1 archive produced before the helper change. Keep the version and member contract and restore one produced by the pre-change helper in disposable state.
- **F4 — Resolved in the evidence plan.** Extend the existing fixture and harness for cron-only activity and all three mount forms. Preserve SQLite round trip, MariaDB backup-only, interrupted restore and the age shim, which covers the order of encryption, decryption and verification. Evidence with the real `age` tool belongs to SMIT-141.
- **F5 — Resolved in the documentation plan.** The recovery note will tell operators how to stop and drain web and cron, retain the existing app attachment, and leave the database available for a dump. Replace the README's web-only instruction.

## Readiness

Standard was confirmed by Mika under Forger Guy's recorded delegation. The Coordinator's triage preflight confirms checkout, PR CI visibility, workflow triggers, runner tools and branch protection. It records the missing local structure-test tool, absent real age, and the separate GHCR edge-publishing permission gap. PR recovery checks use disposable fixture secrets and need no new account. The proposal retains the preliminary Security trigger for key and archive handling and the DevOps trigger for Docker operator tooling and the Compose fixture.
