# Proposal

## Why

The image generates the privacyIDEA encryption key at bootstrap and stores it in `${PI_DATA_DIR}/keys/encfile`, but nothing checks that a later-mounted key is the one the database was built with. A wrong restore — a database from one backup with the key volume from another — starts normally, and every token decrypt fails silently. Tokens are then effectively lost with no warning at startup.

The image can detect this before serving: encrypt a known plaintext with the configured key and store it in the database, then decrypt it on every start. A key that cannot reproduce the stored plaintext is not the key this database needs, and the container should refuse to start instead of serving a system that cannot decrypt its tokens.

## What Changes

- Add `rootfs/usr/local/bin/enckey-canary.py` with two subcommands. `install` stores a canary — a fixed known plaintext encrypted with the configured encryption key — in the privacyIDEA configuration table under the reserved key `__enckey_canary_v1`, and leaves an existing canary unchanged. `verify` decrypts it and reports the outcome as exit status: `0` the key matches, `1` no canary exists (warning, no refusal), `2` the canary does not decrypt with this key or the check could not complete.
- Wire the two subcommands into startup in `rootfs/usr/local/bin/privacyidea_entrypoint.sh` after the configuration script has bootstrapped the database and run the schema upgrade, and before the `exec` into gunicorn. Install runs on every start when the canary is absent, so a deployment upgraded from an earlier image stops being fail-open on its first restart. A failed install, a mismatched key or a check that cannot complete exits the container with status 2 and no privacyIDEA process starts.
- The canary key is omitted from `pi-manage config export` and skipped by `pi-manage config import` on the privacyIDEA versions this image installs, so one instance's canary is never imported into another.
- Extend `structure-tests.yaml` with the image contract: the script exists, is executable, compiles under `/opt/privacyidea/bin/python`, and the entrypoint verifies before the gunicorn `exec`.
- Add `tests/test-enckey-canary.sh` at the runtime level, because structure tests cannot observe exit codes: a fresh start serves, a restart with a different key exits 2 and never serves readiness, a database without a canary reports 1 and still serves, and `pi-manage config export` omits the reserved key. Declare it as a `checks:` entry and run it in pull-request CI from the already-built test image.
- Document the new fail-closed behaviour, the exit-code contract, the upgrade/adoption path, the interaction with `PI_SKIP_BOOTSTRAP`, the recovery runbook, and the one known limitation, in `README.md`, `AGENTS.md` and `CLAUDE.md`.

## Capabilities

### New Capabilities

None. The behaviour belongs to the existing startup capability.

### Modified Capabilities

- `container-startup`: bootstrap-once is restated so that skipping bootstrap no longer implies "unverified but serving", and two requirements are added — the canary is recorded once per database, and startup refuses to serve when the encryption key does not match the database.

## Impact

**User-visible impact.** A container whose encryption key does not match its database now exits with status 2 before gunicorn starts, instead of serving a system that cannot decrypt tokens. A healthy deployment is unchanged except for one `pi_config` row and a few seconds of extra startup work. A legacy deployment without a canary starts as before on its first restart with this image, records a canary, and is protected from then on. A container that cannot reach its database now refuses to start instead of starting and failing later; the restart policy retries it.

**Changed files.** `rootfs/usr/local/bin/enckey-canary.py` (new), `rootfs/usr/local/bin/privacyidea_entrypoint.sh`, `structure-tests.yaml`, `tests/test-enckey-canary.sh` (new), `openspec/config.yaml`, `.github/workflows/ci.yml`, `README.md`, `AGENTS.md`, `CLAUDE.md`, and the `container-startup` delta. No `Dockerfile` change: `rootfs/` is copied wholesale and no package, user or entrypoint line changes. No new dependency: the script uses the privacyIDEA package and the image's existing virtualenv.

**Out of scope, with reasons.**

- Blocking or filtering the canary in `pi-manage config export/import` from the repository side. The exclusion exists in privacyIDEA itself on the versions this image installs; reimplementing it in the image would add a mechanism the requirement does not need.
- Backup and restore tooling: SMIT-94. This change detects a wrong restore; it does not perform restores.
- Rotating or regenerating the encryption key, and recovering already-undecryptable tokens: no key material is written, moved or re-created by this change.
- A `/healthz` change: the refusal happens before gunicorn starts, so no readiness endpoint exists to report it.

**Risks.**

- **A key swapped before this image first starts is not detected.** The canary can only attest to the key present when it was written. A deployment that restored a foreign key volume before upgrading to this image records that key as the reference and passes, while older tokens stay undecryptable. Detecting the past would require decrypting token data, which this change does not do; the limitation is documented.
- **A database outage now blocks startup.** A temporarily unreachable database makes the container exit 2 and be retried by the restart policy, where it previously started and served errors. This is the fail-closed trade-off the issue asks for, and it is stated in the delta and the README.
- **A fresh database with `PI_SKIP_BOOTSTRAP=true` no longer serves.** Without tables there is nowhere to record a canary, and the check cannot complete, so startup refuses. This is a deliberate behaviour change for a configuration that already cannot serve a working privacyIDEA; it is stated in the delta and the README.
- **Images built from privacyIDEA 3.14 exactly** (not 3.14.1) export the canary row, because the instance-internal key filter landed in 3.14.1. Every build from this branch installs the current PyPI release, which has the filter; the single-release gap is documented rather than papered over.
- **Rollback.** Revert this change's commits and redeploy the previous image. The only persistent artefact is one `pi_config` row with a reserved key, which earlier images neither read nor act on; it can stay, and whatever key file is on disk is untouched by this change. Rollback restores fail-open startup, so a rollback after a real key swap returns the silent data-loss behaviour this change removes.

**Security surface.** The change reads and verifies the encryption key that protects token data, uses the same crypto primitive privacyIDEA uses for sensitive configuration, and adds a `checks:` entry. The Security trigger fires. The script prints the reserved key name and the outcome, never the key, the canary ciphertext or the plaintext.

**DevOps surface.** The change edits the container entrypoint and adds a CI test path. The DevOps trigger fires. No Dockerfile, compose, Kubernetes or runtime-version change.

## Affected paths

Every path that reads the startup rule or the new canary behaviour, with the requirement or scenario that covers it, or the reason it is excluded.

### Covered

- `rootfs/usr/local/bin/privacyidea_entrypoint.sh` — calls install and verify between the configuration script and the gunicorn `exec`: `container-startup` "Startup refuses to serve when the encryption key does not match the database", scenarios "Key matches the database", "Key was swapped", "Check cannot complete".
- `rootfs/usr/local/bin/configure_privacyidea.sh` — creates the key, the tables and the schema upgrade that the check depends on, and returns to the entrypoint: `container-startup` "Bootstrap runs once per data directory", scenarios "Schema upgrade after a first bootstrap" and "Skipped bootstrap on an uninitialized database".
- `rootfs/usr/local/bin/enckey-canary.py` (new) — the `install`/`verify` contract: `container-startup` "The encryption key canary is recorded once per database" and "Startup refuses to serve when the encryption key does not match the database".
- `rootfs/opt/templates/pi-config.template` — supplies `PI_ENCFILE` and the HSM setting the check must use; unchanged code, covered by `container-startup` "Startup refuses to serve when the encryption key does not match the database", scenario "Verification reads the workers' configuration".
- `structure-tests.yaml` — image contract for the script and the entrypoint ordering: `container-startup` "Startup refuses to serve...", scenarios "Key was swapped" (ordering assertion) and "Check cannot complete" (script present and runnable).
- `tests/test-enckey-canary.sh` (new) — runtime evidence for every exit status: `container-startup` "The encryption key canary is recorded once per database" scenarios "First start after bootstrap", "Re-run over an existing canary", "Upgrade of an existing deployment", "Canary row is not exported or imported" and "Recording failure refuses startup"; "Startup refuses to serve..." scenarios "Key was swapped", "No canary exists", "Check cannot complete".
- `.github/workflows/ci.yml` — runs that script on the pull request from the built test image: same scenarios, as the CI evidence for the change.
- `openspec/config.yaml` — the `checks:` entry for the new script and the refreshed `context:` block (startup description and pull-request CI list): the same scenarios, as the declaration Apply and Verify run.
- `README.md` — operator-facing contract, upgrade path, recovery runbook and the documented limitation: `container-startup` "The encryption key canary is recorded once per database" and "Startup refuses to serve...".
- `AGENTS.md`, `CLAUDE.md` — the startup flow, repository map and test list they document gain the new step and script: same requirements; checked so the contributor descriptions do not drift.
- `openspec/specs/container-startup/spec.md` — the capability that owns startup behaviour; this change's delta modifies it.

### Excluded

- `docker-compose-test.yml` — the canary scenario needs a swapped key volume and asserts container exit status, which the compose harness (`run-tests.sh` against a ready service) cannot express; the new script starts containers from the built image directly, as `tests/test-db-uri-encoding.sh` already does.
- `run-tests.sh`, `tests/integration-provisioned-api.sh` — they assert a successful startup and provisioning; that path is unchanged and is still asserted by the existing integration test.
- `docs/project-profile.md` — a dated snapshot of `main` at a fixed commit, refreshed separately from workflow changes.
- `docs/release-runbook.md` — publication, promotion and approval rules; this change edits no release automation.
- `.github/workflows/release.yml` — the workflow a merge fires and the gate on the digest `publish-edge` promotes. Excluded because pull-request CI already runs `tests/test-enckey-canary.sh` on both architectures against the same Dockerfile-built image, so a merge-time rerun of identical code adds no coverage; `release.yml`'s `test` job keeps running the structure test and the integration test on the exact digest before `publish-edge`. If the maintainer prefers inclusion instead, it becomes a task adding the same step to that `test` job with `publish-edge` waiting on it.
- `Dockerfile` — `rootfs/` is copied wholesale, and no package, user, port, volume or entrypoint line changes.
- `docker-compose.yml`, `example/docker-compose-posgresql.yml`, `Makefile` — no compose, secret-delivery or local-target change; `make test` and `make run` keep working unchanged.
- `prebuildfs/**` — no base-image scripts are touched.
- `openspec/specs/container-configuration/spec.md` — the environment and secret contract is unchanged; the canary adds no variable and reads the existing `PI_ENCFILE` / HSM settings.

## Triage findings

Every finding from the Coordinator's preflight comment is answered below. Where an answer is a decision this proposal takes, the maintainer can still override it at Proposal Review; none is left unanswered.

- **F1 — export/import exclusion is unreachable on released privacyIDEA.** *Resolved; the premise is only partly true.* The version this image installs (3.14.1) does filter instance-internal keys: `privacyidea/lib/config.py` has `_is_internal_config_key` (key prefix `__`), `export_config` drops those keys and `import_config` skips them. Observed on a bootstrapped container of the built image: with the canary row present, `pi-manage config export` produced a document containing `__enckey_canary_v1` zero times. The filter is absent from the initial `3.14` release (tag `v3.14` has no such helper) and present from `v3.14.1`. Decision: keep the acceptance criterion, state it as a scenario, and document the one-release gap for images built from `3.14` exactly instead of adding a repository-side guard or raising the version floor (both would be new mechanism for a version no current build installs).
- **F2 — legacy deployments never get a canary.** *Resolved.* `install` runs on every start when the row is absent, after the configuration table exists and independently of the bootstrap marker, so a deployment upgraded from an earlier image records a canary on its first restart. A failed install is fatal (exit 2), matching the fail-closed rule: serving without a canary is the fail-open state this change removes. The unavoidable limitation — a key swapped before that first start is recorded, not detected — is stated in Risks.
- **F3 — app factory mismatch.** *Resolved.* The check uses the same app factory and the same configuration file as the image's gunicorn workers — `create_app(config_name="production", config_file="$PI_CFG_DIR/$PI_CFG_FILE")` — not upstream's `create_docker_app()`, which reads a fixed `/etc/privacyidea/pi.cfg` and the `PRIVACYIDEA_` environment prefix and would verify a different key when `PI_CFG_FILE` is overridden. Evidence: the installed `create_docker_app` source reads `DefaultConfigValues.CFG_PATH`, while the entrypoint passes `config_file` explicitly.
- **F4 — DB outage becomes a startup refusal.** *Resolved.* Accepted as a fail-closed refusal: when the check cannot complete — database unreachable, encryption module failure, or no table to hold the canary — startup exits 2 and the restart policy retries. Ordering: install and verify run after bootstrap and after the `PI_AUTO_UPDATE` schema upgrade, immediately before gunicorn; `PI_SKIP_BOOTSTRAP` skips bootstrap only and does not skip the check. The consequence for a fresh uninitialized database with `PI_SKIP_BOOTSTRAP=true` is stated in Risks and in the delta.
- **F5 — evidence shape.** *Resolved.* Structure tests cannot observe exit codes, so the runtime contract is a new `tests/test-enckey-canary.sh` (Docker, `IMAGE` selectable as in `tests/test-db-uri-encoding.sh`), declared as a `checks:` entry `enckey-canary` and run as a step in the existing `Test amd64` / `Test arm64` matrix job from the image that job already builds. `docker-compose-test.yml` and `run-tests.sh` stay unchanged. The script asserts all three exit statuses, that a refusal never serves readiness, and that export omits the reserved key.
- **F6 — placement and interpreter.** *Resolved.* `/usr/local/bin/enckey-canary.py`, executable, shebang `#!/opt/privacyidea/bin/python`; the structure test asserts the path, the permissions and that it compiles. The upstream `/opt/privacyidea/` placement is not used because every operational script in this image lives under `/usr/local/bin/`. Reserved key: `__enckey_canary_v1`.
- **F7 — docs scope.** *Resolved.* The operator runbook goes in `README.md` only. `AGENTS.md` and `CLAUDE.md` are updated because they describe the startup flow, the repository map and the test list and would otherwise be wrong; `docs/` is not touched (`project-profile.md` is a dated snapshot, `release-runbook.md` covers publication).
