# Controlled schema upgrade

Use a local rootful Docker daemon and keep the existing Compose project name.
Provide the target image in the Compose files and pass the files in their usual
order. Keep the prior Compose files and its mounted configuration and secret
files available for recovery.

```sh
scripts/managed-compose.sh -p PROJECT -f docker-compose.yml upgrade
```

Run from a private terminal. Enter the existing administrator account and
provide its password when prompted. The current launcher accepts the mandatory
checks only. It refuses a nonempty optional-check selection before draining the
deployment.

The launcher prints the private recovery record path. It drains application
writers, captures the app tree and matching database state, and verifies a
restored copy before attempting migration. After migration it checks revision,
retained keys and canary, readiness, and existing administrator login in the
isolated verifier before releasing web traffic.

## Recover from a failed upgrade

If migration or subsequent verification fails, keep writers stopped and
preserve the printed recovery directory with its checksum inventory.
Use the matching database and application state from that record. Follow the
[backup and restore runbook](backup-restore.md) for full SQLite restore or for
the separate MariaDB dump and app-state recovery steps. Secrets-only recovery
does not restore schema or application state.

The launcher blocks ordinary startup while a migration attempt remains
unresolved. The public launcher has no automated rollback action.
