# Proposal

## Why

The repository ships no backup or restore tooling: `AGENTS.md` Persistence states it plainly — "volume deletion destroys the database and keys with no recovery path in-repo". The image persists state in the `/data/privacyidea` volume (the SQLite database at `${PI_DATA_DIR}/privacyidea.db` by default, or an external database through `PI_DB_*`) and the encryption and audit keys in `${PI_DATA_DIR}/keys/`. A lost volume, a failed host or a bad migration therefore ends in total data loss: tokens encrypted with a lost enckey are permanently unusable, and SMIT-91's canary can only detect that loss, not undo it.

An operator who cannot recover a deployment has to reconstruct it by hand from a database dump and a key directory that the repository never tells them to keep together. This change makes that recovery a documented, tested operation.

## What Changes

- Add `scripts/backup.sh`: writes one `tar.gz` archive under `backups/` that holds the database (the SQLite file, or a logical dump for an external database), `keys/encfile`, `keys/private.pem`, `keys/public.pem`, the `.privacyidea_initialized` bootstrap marker, and the application secret files the archive needs to be restorable (`secrets/pi_secret_key`, `secrets/pi_pepper`, and `secrets/pi_db_password` when the stack uses an external database). A `MANIFEST` member records a format version, the database vendor, the creation time, the privacyIDEA version and a SHA-256 for every member.
- Add `scripts/restore.sh`: verifies the archive and every checksum into a staging directory, then installs the archived database, keys, marker and secret files as one unit, hands the installed tree to the application user and its group, and refuses to replace a differing key file unless explicitly forced.
- Add `--encrypt` to the backup and transparent `.age` decryption to the restore, for unattended cron runs, with `age` as an operator-provided host tool.
- Add `make backup` / `make restore FILE=<archive>` targets and document the whole operation.
- Exclude `backups/` in `.gitignore` and `.dockerignore`, because an archive holding a database and its keys must never enter version control or the image build context.
- Add `docker-compose-backup-test.yml`, a round-trip override that declares the named application data volume and the MariaDB service, because neither shipped stack declares `/data/privacyidea` (it is only the image's anonymous `VOLUME`) and the check needs a volume the tooling can name.
- Add `tests/test-backup-restore.sh` and run it from the existing `Test amd64` / `Test arm64` matrix job, declared as a `checks:` entry.

## Decisions the proposal takes

These settle triage findings F2, F4, F6, F7 and F8. Each is a decision the maintainer can override at Proposal Review; none is left open.

| # | Decision | Reason |
|---|---|---|
| D1 (F4) | The delta lives in a **new capability `backup-restore`**, not in `compose-deployment`. | `compose-deployment` owns secret *delivery* (no plaintext in compose, idempotent generation, rotation). Backup and restore is a durable operator capability with its own triggers, its own artifacts and its own failure modes; extending the delivery capability would mix two contracts that evolve independently. |
| D2 (F2) | The archive **contains the application secret files by default**: `secrets/pi_secret_key` and `secrets/pi_pepper`, plus `secrets/pi_db_password` when the stack uses an external database. There is no opt-out flag. `secrets/pi_admin_password` is **not** archived, because the admin and its pepper-bound password live in the restored database and the file adds a secret without adding recovery. | A database restored without `PI_SECRET_KEY` and `PI_PEPPER` is not a working deployment: values encrypted with the application secret and the admin password hashed with the pepper cannot be recovered from the database alone. The issue's own rationale ("the DB is useless without the keys") applies to these files as well. The archive is therefore as sensitive as the deployment, which the documentation states and which `--encrypt` addresses. The files are read from the host, not from a `docker exec` environment, because `*_FILE` values are resolved by the entrypoint and never exported to an exec shell. |
| D3 (F6) | Restore prerequisites: the **application service is stopped** (both scripts refuse while it runs), an **external database service is running** (the scripts refuse and name the command that starts it), and restore targets a **fresh or operator-owned data volume**. The **bootstrap marker is archived and restored**, so a restored deployment does not re-run bootstrap. The **canary row is never written or deleted** by restore — it lives in the restored database. The install runs **as root inside a `--user 0` helper container** and hands the installed tree to the application user and group (`nobody:nogroup`); **`make restore` and the CI step never need host root or `sudo`**, because the privilege lives inside the container that writes the volume. | `configure_privacyidea.sh:229–245` refuses to regenerate keys when an external database already holds privacyIDEA data, so keys must be in place before the first post-restore start; restore therefore writes keys and database together. Without the marker the restored deployment would re-run `pi-manage admin add` and `create_tables` over the restored database, resetting the admin password and re-deriving state the archive already holds. A volume that `nobody` cannot write fails startup (`AGENTS.md` Persistence), so a fresh volume — which inherits the image's ownership — is the supported target, the scripts check writability before writing, and the install restores the ownership the archived key files carry (`0400`, `nobody`) rather than leaving root-owned files the application user cannot read. The helper container is the only place that needs `uid 0`: the archived key files are `0400` and owned by `nobody`, so a container running as `nobody` can neither read them nor take ownership, while asking the operator for host root would make the documented command fail for the unprivileged user it is written for — and for the CI runner. |
| D4 (F5) | A differing on-disk key file is a **refusal with a warning**, cleared only by an explicit force flag. The archive-versus-installed comparison decides that refusal; the **key-versus-database question is delegated to the existing canary detector** (`enckey-canary.py verify`), which restore runs against the restored state before it reports success. | Two comparisons, two questions: "is this the same file the archive holds" is a byte comparison, while "does this key decrypt this database" is exactly what SMIT-91's canary answers, and a second implementation of it would be a second source of truth that could disagree with startup. Restore never deletes the canary: deleting it is the one action `README.md:255–257` forbids, because the next start would record a wrong key as the baseline. The runbook restates the existing recovery rule ("restore the key volume that belongs to this database") as "restore the archive that holds both", so the two documents agree. |
| D5 (F7) | Database matrix: **`sqlite`, `mariadb`, `mysql`, `postgresql`**. External databases are dumped and loaded through the **database server's own client** with `docker compose exec` into the stack's database service, so the image needs no client and gains no package. Credentials come from the **stack's own secret file** for its database password, resolved through the rendered compose configuration, never from the command line. The stack is read from `PI_COMPOSE_FILE` (default `docker-compose.yml`). Three things it resolves: the **application service** is the one whose rendered environment defines `PI_DB_VENDOR`, refused as ambiguous when zero or several services match; its **database service** comes from that service's rendered `depends_on`; and its **data volume is read from the application container itself** (`docker compose ps -q` then `docker inspect`, the mount whose destination is `/data/privacyidea`, volume name or bind source), never from the rendered volume list. | The repository's own `docker-compose.yml` runs **MariaDB** (`pi-db`), so an "SQLite only" tool would not back up the stack the repository ships. The server image always carries `mysqldump`/`mysql` and `pg_dump`/`psql`, which also makes the PostgreSQL example stack reachable without a new dependency. The volume has to come from the container because **neither shipped stack declares `/data/privacyidea`**: it exists only as the image's anonymous `VOLUME`, so `docker compose config` renders `volumes: null` and `docker compose run` would create a *second* anonymous volume with an empty directory (observed: two containers from the same image got two distinct volumes). Reading the container's mount is the only resolution that names the volume the deployment actually writes. It also means a container must exist: with none (`docker compose down`, or a stack never started) the script refuses with a named reason and the command that recreates one, and the runbook makes `docker compose stop` — not `down` — the way to stop a deployment without detaching its volume. |
| D6 (F8) | `age` is an **operator-provided host prerequisite**, required only by `--encrypt` and by restores of a `.age` archive. It is not installed in the image and not added to the repository's dependency set. The recipient (and the identity file for a restore) are operator values, not repository credentials. | Encryption is a host-side archive operation; putting `age` in the image would add a package to every deployment for a feature used by a cron job on the operator's host. The dependency audit therefore records no new repository dependency, and the failure mode is fail-closed: `--encrypt` without a usable `age` and a recipient writes no archive and exits non-zero. |
| D7 | Archive format is `backups/privacyidea-backup-<UTC timestamp>.tar.gz` (`+.age` when encrypted) with a `MANIFEST` whose `format` is `1`; an unknown format version, a missing member or a checksum mismatch is refused. Restore extracts to a staging directory outside the volume, verifies, and only then writes. | A restore that half-applies leaves a deployment whose database and keys disagree, which is the failure this tool exists to prevent. Staging plus checksums is the smallest mechanism that makes "verify before write" possible, and the format version is what lets a later change read an old archive instead of guessing. |

**Deliberately not included** (mechanism the issue does not ask for): an automatic pre-restore safety copy, a retention or scheduling policy, restoration of TLS material under `/etc/privacyidea`, and any cross-stack import of an archive from another deployment. Each is either the operator's call or a separate change; the runbook tells the operator to take a backup before restoring rather than the script doing it.

## Capabilities

### New Capabilities

- `backup-restore`: capturing a deployment's database, key material and required secret files into one verified archive, and restoring that archive into a deployment that then serves with the archived data.

### Modified Capabilities

None. `compose-deployment` keeps owning secret delivery; `container-startup` keeps owning the canary, which this change reuses without changing.

## Impact

**User-visible impact.** An operator gains `make backup` and `make restore FILE=<archive>`. After a volume loss or host failure the deployment can be brought back with its tokens intact instead of being rebuilt. `make backup` refuses while the application is running, so it never captures a half-written SQLite file. `make restore` is destructive by nature and fails closed: it verifies the archive before writing, refuses a differing key unless forced, refuses an archive built for a different database vendor, and refuses to run while the application is running. Nothing changes for a deployment that never runs either command: the image, its startup path and its configuration are untouched.

**Security surface.** The change reads and writes the encryption key, the audit keypair, `PI_SECRET_KEY`, `PI_PEPPER` and the database password, and produces an archive that holds all of them. It adds a destructive restore path and an optional `age` host dependency. The Security trigger fires.

**DevOps surface.** The change adds host scripts, Makefile targets, a `checks:` entry and a CI step. The DevOps trigger fires. No Dockerfile, compose, image-content or runtime-version change.

**Risks and trade-offs.**

- **A restore is destructive.** The archive is installed over the target database and keys. Mitigations are the stopped-application precondition, staging plus checksum verification, the force gate for a differing key, and a documented instruction to take a backup first. A mistaken restore of the wrong archive over a live deployment is the worst case; the refusal rules make it require an explicit forced run.
- **The archive is as sensitive as the deployment.** Anyone holding it holds the tokens' keys and the application secrets. Files are written owner-only (`0600`) and the runbook requires `--encrypt` for any archive that leaves the host. The scripts never print a secret value.
- **The application's data volume is anonymous on the shipped stacks.** `/data/privacyidea` is only the image's `VOLUME`, so its name is discoverable through the application container and not through `docker compose config`. A `docker compose down` removes that container and leaves the volume unattached, so the runbook makes `docker compose stop` the way to stop a deployment and the scripts refuse with a named reason, rather than guessing a volume, when no container exists.
- **External dumps depend on the database server.** `docker compose exec` into the database service requires that service to run, and its client version to match the server. A stopped or unreachable database is a refusal with the reason, not a silently empty dump.
- **The encrypted round trip is not exercised in CI.** The check asserts the fail-closed path deterministically — no recipient, and a staged failing `age` shim on `PATH` — rather than reading whether the host has `age`; a host that has it is not required for the check to pass, and a real encrypt/decrypt round trip stays a documented manual verification.
- **CI cost.** The new round trip starts, stops and restarts the image, so it is bounded by its own wall clock in the existing matrix job rather than the 120 s compose integration timeout.
- **Rollback.** Revert this change's commits and redeploy. The image is unchanged, so the previous image keeps working; the only artifacts are host-side `backups/` archives (git-ignored) and whatever the operator restored. No database schema, configuration variable or startup path changes, so no migration or data rollback is needed. Removing the change removes the tool; it does not make a already-restored deployment unusable.

## Affected paths

Every path that reads the rule this change introduces, covered by a requirement or explicitly excluded.

### Covered

- `scripts/backup.sh` (new) — `backup-restore` "A backup archive holds the database, the keys and the required secret files", scenarios "SQLite deployment is backed up", "External-database deployment is backed up", "Backup refuses while the application runs", "Backup refuses when a required input is missing"; "Backups can be encrypted for unattended use", all three scenarios.
- `scripts/restore.sh` (new) — "Restore verifies the archive before writing anything", all scenarios; "Restore installs the archived state without silently replacing a differing key", all scenarios; "A restored deployment serves with the archived data and keys", both scenarios.
- `Makefile` — the two operator entry points: "make targets expose backup and restore", all scenarios.
- `.gitignore`, `.dockerignore` — "Backup artifacts stay out of version control and the image build", scenario "Archive directory is ignored by git and by the build context".
- `tests/test-backup-restore.sh` (new) — runtime evidence for the round trip, the restored deployment's readiness and the refusal paths: "SQLite deployment is backed up", "Restore installs the archived state..." (including "Installed state is owned by the application user"), "Restore verifies the archive before writing anything" (including the containment refusal), "A restored deployment serves with the archived data and keys" (the observed `status=200` with `"status": "ready"`), "Encryption requested without age fails closed". It runs as the unprivileged host user and needs no `sudo`, and it uses the round-trip override below rather than either shipped stack.
- `openspec/config.yaml` — the `checks:` entry `backup-restore` and the refreshed `context:` read: "The backup and restore round trip is checked in pull-request CI".
- `.github/workflows/ci.yml` — the step in the existing matrix job: same requirement.
- `docker-compose-backup-test.yml` (new) — the round-trip stack: a named application data volume mounted at `/data/privacyidea`, the application service, and the MariaDB service the check starts, so the check can address the data volume and the external-database path on a stack whose app volume would otherwise be anonymous: "SQLite deployment is backed up", "External-database deployment is backed up", "Restore into a fresh data volume", "Restored deployment answers readiness", "The backup and restore round trip is checked in pull-request CI".
- `README.md` — operator runbook: prerequisites, the two commands, the archive contents, the vendor matrix, the refusal paths, the recovery relationship with the canary runbook, and the encryption prerequisite.
- `AGENTS.md`, `CLAUDE.md` — repository map, command list and test list gain the scripts and the check: the same requirements, checked so the contributor descriptions do not drift.
- `openspec/specs/backup-restore/spec.md` — created by archive from this change's delta.
- `rootfs/usr/local/bin/enckey-canary.py` — read-only reuse of `verify` as the key-versus-database detector: "Restore installs the archived state...", scenario "Restore keeps the encryption-key canary consistent".
- `rootfs/usr/local/bin/configure_privacyidea.sh` — read-only; its bootstrap marker and external-database key refusal are what the restore prerequisites are built on: "A restored deployment serves...", scenario "Restore preserves the bootstrap marker", and "Restore installs...", scenario "External database is restored".

### Excluded

- `docker-compose.yml`, `docker-compose-test.yml`, `example/docker-compose-posgresql.yml` — the shipped stacks are unchanged. The scripts read them and add no service, volume, secret or variable; the postgres example stays reachable through `PI_COMPOSE_FILE` without editing it. The round trip uses the new `docker-compose-backup-test.yml` override instead of changing any shipped file.
- `Dockerfile`, `structure-tests.yaml`, `prebuildfs/**` — the scripts run on the host, not in the image; `age` is a host prerequisite, so no package, file, permission or entrypoint assertion changes.
- `rootfs/usr/local/bin/privacyidea_entrypoint.sh` — the restore does not hook startup; it delivers the state that startup already knows how to verify.
- `run-tests.sh`, `tests/integration-provisioned-api.sh` — they assert a fresh successful startup and provisioning, which this change does not alter.
- `.github/workflows/release.yml` — pull-request CI already runs the new check on both architectures against the same image, and the change alters no release automation; a merge still fires the existing edge publish, unchanged.
- `docs/project-profile.md` — a dated snapshot of `main` at a fixed commit, refreshed separately from workflow changes.
- `docs/release-runbook.md` — publication and promotion rules; no release behaviour changes.

## Triage findings

Every finding from the Coordinator's triage comment is answered. "Resolved" states the decision; where a decision is one of D1–D7 above, it is named.

- **F1 — wrong key path.** *Resolved.* The premise in the issue is corrected: keys live under `$PI_DATA_DIR/keys/` → `/data/privacyidea/keys/` (`configure_privacyidea.sh:201–203`, `Dockerfile:54`, `AGENTS.md` Persistence), not `/etc/privacyidea/keys/`. The archive path `keys/` and every README statement use the real location. Consequence the proposal uses: for SQLite the database and the keys sit on the same volume, so a single volume restore brings both back; for an external database the archive is what re-unites the keys with a database living elsewhere.
- **F2 — secrets are already file-backed.** *Resolved by D2.* Backup reads the host `secrets/` files rather than a `docker exec` environment, archives `pi_secret_key` and `pi_pepper` (and `pi_db_password` for an external database) by default with no opt-out, and excludes `pi_admin_password` because the restored database already holds the admin and its pepper-bound password. Security reviews the archive contents at this gate.
- **F3 — `.gitignore`/`.dockerignore` item is mostly done.** *Resolved.* Only `backups/` is added to both files; the issue's "exclude `secrets/*`" is a no-op because `secrets/` is already ignored and already out of the build context, which the delta records as an existing fact rather than re-implementing.
- **F4 — capability placement.** *Resolved by D1.* New capability `backup-restore` under `openspec/specs/backup-restore/`, with the affected-path list above.
- **F5 — overlap with SMIT-91.** *Resolved by D4.* Restore reuses `enckey-canary.py verify` instead of adding a second key-versus-database comparison, never installs or deletes the canary row, and the runbook restates the existing "restore the key volume that belongs to this database" recovery as the archive that holds both, so the two documents do not contradict.
- **F6 — restore prerequisites and marker semantics.** *Resolved by D3.* Application stopped (refused otherwise), external database running (refused otherwise), fresh or operator-owned volume, marker archived and restored so bootstrap does not re-run, canary untouched, keys written before the first post-restore start because `configure_privacyidea.sh:229–245` refuses to regenerate keys over existing external data.
- **F7 — external-DB matrix.** *Resolved by D5.* Matrix is `sqlite`, `mariadb`, `mysql`, `postgresql`; dumps and loads run through the database server's own client via `docker compose exec` into the stack's database service; credentials come from the stack's rendered database-password secret file; no client is added to the image. The matrix is fixed here and is not expanded in Apply.
- **F8 — `age`.** *Resolved by D6.* `age` is a host prerequisite for `--encrypt` and for restoring a `.age` archive, never an image or repository dependency; the fail-closed path is asserted in CI and the encrypted path is a documented manual verification.
- **F9 — CI round-trip shape.** *Resolved.* `tests/test-backup-restore.sh` follows the bounded shape of `tests/test-enckey-canary.sh` (image from `IMAGE`, PID-prefixed containers and volumes, `trap` cleanup, 90 s bounded waits, its own wall clock, scenario-named failure output), reads `IMAGE` and does not build, and runs as a step in the existing `Test amd64` / `Test arm64` matrix job after the canary step. No new job.
- **F10 — "smoke test passes" is an unobserved runtime assumption.** *Resolved; observed.* The Developer ran the quoted probe at head `5f89ded` on amd64 and the restored volume answered readiness in 11.0 s with `status=200` and a body carrying `"status": "ready"`; the observation, its log lines and the wall clock are recorded under `## Feasibility observation (F10)`. "Restored deployment answers readiness" is therefore a runtime assertion in the round-trip check (task 3.1), not a documentation excerpt, and the probe's two restore facts are folded in: the install runs as root and hands the tree to `nobody:nogroup` (D3, and a scenario in the delta), and the check reproduces compose's secret mount (`root:root`, `0444`, directory `0755`) instead of bind-mounting the `0700` `secrets/` directory.

## Feasibility observation (F10)

Observed on `privacyidea:test` built at `5f89ded`, amd64, by the probe this proposal quoted before Proposal Review; the volume was captured and re-installed exactly as a restore does, and the second volume answered readiness:

```
RESULT: READY in 11.0s; status=200
body={"id": 1, "jsonrpc": "2.0", "result": {"status": true, "value": {"hsm": "OK", "status": "ready"}}, "time": 1797210903.0981252}

[INFO] privacyIDEA already initialized; skipping bootstrap.
[enckey-canary] __enckey_canary_v1 already exists.
[enckey-canary] __enckey_canary_v1 verified. The encryption key matches the database.
[PrivacyIDEA] Starting privacyIDEA.
... gunicorn 27.0.1 Listening at: http://0.0.0.0:8080
```

Wall clock of the two starts: a first start on a fresh volume takes **23–31 s** to readiness (three samples), and the restored start takes **~11 s** (11.0 s, 11.3 s, 10.9 s). The round trip therefore spends ~35–42 s in the two starts, so its own budget is ~2–3 min — it cannot fit the 120 s compose integration timeout and needs its own wall clock in the matrix job (task 3.3).

Two restore facts the probe surfaced, both now requirements rather than harness detail:

- **The install cannot run as the image's default user.** The archived key files are `0400` and owned by `nobody`, so the image's own user cannot read them, and it cannot take ownership of the volume. The install runs as root and hands the tree to `nobody:nogroup`; the probe reached readiness only with that hand-over, and without it the application user could not write the volume the startup path requires.
- **The check cannot bind-mount `secrets/`.** `secrets/` is `0700` and owned by the host user, so the container's user cannot traverse it and startup refuses with the `PI_SECRET_KEY_FILE ... is not a readable regular file` error. Compose avoids this by mounting the same files as secrets (`root:root`, `0444`, directory `0755`), and the round-trip check reproduces that mount instead of a plain bind mount.

## Proposal review findings applied

The DevOps review (2 High / 4 Medium / 1 Low) and the deputy Security review (5, none Critical/High) were both spec-level and are folded into this proposal, the delta and the tasks in one pass at head `6353115`.

| Finding | Resolution |
|---|---|
| F-D1 [High] application data volume unresolvable from the rendered stack | D5 now resolves the volume from the **application container's** `/data/privacyidea` mount (volume name or bind source), states that neither shipped stack declares it because it is only the image's anonymous `VOLUME`, refuses with a named reason when no container exists, and adds `docker-compose-backup-test.yml` as a new **Covered** affected path. |
| F-D2 [High] "runs as root" named no privilege mechanism | D3 and 1.2 place the privilege **inside a `--user 0` helper container**; `make restore` and the CI step stay free of host root and `sudo`, and 3.1 asserts the round trip passes without them. |
| F-D3 [Medium] "application service" was undefined on a four-service stack | D5 defines it as the service whose rendered environment defines `PI_DB_VENDOR` and refuses when zero or several match; 1.1 verifies both refusals. |
| F-D4 [Medium] the MariaDB round trip had no secret provisioning and leaked `pi_db_data` | 3.1 runs `make secrets` (or stages throwaway `secrets/`) before the stack, removes the stack with `docker compose down -v` in the trap, and 3.3 verifies two consecutive runs are green. |
| F-D5 [Medium] the amd64 MariaDB step was conditional | 3.3 makes it unconditional, with the measured ~2–3 min per-step budget. |
| F-D6 [Medium] the `age` refusal read host state | 3.1 asserts the missing-recipient case and stages a failing `age` shim on `PATH` for the missing-tool case, so the branch is deterministic on any host. |
| F-D7 [Low] the runbook omitted the new operator facts | 4.1 names `PI_COMPOSE_FILE` and `AGE_RECIPIENT`, the `secrets/` prerequisite, the anonymous application volume, and `docker compose stop` (not `down`) as what preserves it. |
| S1 [Medium] extraction had no containment rule | 1.2 extracts only manifest members and refuses absolute, `..`-containing and symlink members before extracting; the delta's verify requirement gains the "Archive member escapes the staging directory" scenario. |
| S2 [Medium] the staging directory had no mode or cleanup rule | 1.2 creates it `0700` and removes it on every exit path through a `trap`, refusal paths included. |
| S3 [Low] the database password defaults file was under-specified | 1.1 writes it `0600`, outside the build context and the data volume, and removes it on exit. |
| S4 [Low] the runbook lacked the archive-sensitivity statement | 4.1 states that the archive is as sensitive as the deployment and that `--encrypt` is required whenever it leaves the host. |
| S5 [Low] checksums were not distinguished from authenticity | 1.1 and 4.1 state that per-member SHA-256 is integrity, not proof of who produced the archive. |
| Editorial: 1.1's verify sentence contradicted itself | Reworded to "a run against a stack whose application service is running refuses with no archive". |

## Open questions

- **PostgreSQL evidence depth.** The matrix includes `postgresql`, but the repository's own stack is MariaDB. Whether CI runs a PostgreSQL scenario on amd64 in addition to the SQLite round trip (one extra bounded step) or PostgreSQL is covered by a quoted manual observation is left to Apply to propose from its measured wall clock; either way it is not silently dropped.
- **External-database and encrypted paths remain unobserved.** Both stay scoped as the proposal states (D5, D6): the probe covered SQLite only, and the runner has no `age`. Apply's evidence for those paths is the fail-closed assertions the tasks name, not a claim that they ran.

## Dependency and budget statement

No new repository dependency: the scripts use `docker compose`, `tar`, `sha256sum`, `sqlite3`-free access through the image's own Python, and the database server's existing client. `age` is an operator host prerequisite (D6), so the dependency audit's result is unchanged, and Security reviews the archive-and-secrets surface.

Task budget: 10 tasks, inside the Standard ceiling of ~15. The round-trip compose fixture (3.4) adds a test-only file, no service or variable to a shipped stack, and no repository dependency. The vendor matrix (D5) and `age` (D6) were chosen so they fit; if the maintainer instead wants a per-vendor test matrix in CI plus `age` in the image, that is more than the Standard budget allows and the change must be re-sized before Apply rather than expanded here.
