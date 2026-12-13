# Proposal

## Why

`docker-compose.yml` ships the privacyIDEA stack with its secret key, pepper, database password and admin password as plaintext environment literals, and the same practice is reproduced in the repository's PostgreSQL example. Those values are committed to git, are visible in `docker compose config` output, and can only be changed by editing the compose file. Operators copying the stack inherit the practice.

The issue's acceptance criterion — `docker compose config` shows no plaintext secrets — cannot be met by `env_file`/`--env-file` delivery, because compose resolves an env file into the rendered service environment. Meeting it requires compose file secrets and `_FILE` handling in the image, so the change edits the image's environment contract as well as the compose stack. That is why a Standard change carries a short `design.md` before tasks are written.

## What Changes

- Add `_FILE` indirection to the image for the four secrets it consumes — `PI_SECRET_KEY`, `PI_PEPPER`, `PI_DB_PASSWORD`, `PI_ADMIN_PASSWORD` — so `<NAME>_FILE` naming a file supplies `<NAME>` before any consumer reads it. No dotenv loader: one value per file, no key parsing, trailing newlines stripped.
- Refuse to start when a declared secret file is missing, unreadable or empty, and when both `<NAME>` and `<NAME>_FILE` are set (fail closed as upstream images do). Exact precedence and messages are settled in `design.md`; the delta spec states the observable outcome.
- Deliver every secret in `docker-compose.yml` through top-level `secrets:` file mounts and `*_FILE` variables, for both the privacyIDEA stack and the WordPress stack (the MariaDB and WordPress upstream images both support `_FILE`). `docker compose config` then renders only paths and `/run/secrets/*` names.
- Convert `example/docker-compose-posgresql.yml` the same way, so the documented example no longer models inline secrets.
- Replace the root `secretkey` / `pipepper` targets with idempotent generation of `secrets/` files (create only when missing or empty, never overwrite) and switch `make run` to the compose stack, so the local run path exercises the same delivery mechanism the criterion checks. `make cleanup` keeps the secret files; a separate target removes them.
- Extend `.gitignore` to `secrets/` and `.env`-style files, and add `secrets/` to `.dockerignore` so generated secrets never enter the image build context.
- Add `tests/test-compose-secrets.sh` and declare it under `checks:`; pull-request CI runs it, so a reintroduced literal or a dropped `_FILE`/`secrets:` reference fails the change set. This adds a regression gate where none exists today.
- Document the mechanism, the production requirement (secret files or an external secret manager, never inline values), the local generation path, and rotation of the already-committed values as an operator action.

## Capabilities

### New Capabilities

- `compose-deployment`: how the repository's compose stacks and local dev run path deliver secrets as files — no plaintext rendered by compose, idempotent generation, ignore rules, the CI contract check, and the documented production/rotation rule.

### Modified Capabilities

- `container-configuration`: secret values may be delivered through a `_FILE` companion, with defined conflict and missing-file behaviour; "Startup refuses to run without secrets" also covers the file route.

## Impact

**User-visible impact.** `docker compose config` prints no secret value for the repository stacks. `make run` brings up the compose stack with generated `secrets/` files, keeps them across runs, and no longer writes `secretkey`/`pipepper` in the repository root. The image gains an opt-in `_FILE` route; existing environment-variable deployments are unchanged.

**Changed files.** `docker-compose.yml`, `example/docker-compose-posgresql.yml`, `Makefile`, `.gitignore`, `.dockerignore`, `rootfs/usr/local/bin/_privacyidea_common.sh`, `rootfs/usr/local/bin/configure_privacyidea.sh`, `structure-tests.yaml`, `openspec/config.yaml` (declared `checks:` and refreshed context), `.github/workflows/ci.yml`, `README.md`, `AGENTS.md`, `CLAUDE.md`, plus a new `tests/test-compose-secrets.sh`. No `Dockerfile` change and no new dependency.

**Out of scope, with reasons.**

- `docker-compose-test.yml` keeps its literals: it is the CI fixture, its values are consumed and asserted by the `sut` container, and it is never an operator deployment. Making it literal-free would change the integration harness without changing what a real deployment exposes; that can be a follow-up if the maintainer wants literal-free fixtures too.
- enckey and the audit keypair: generated under `/data/privacyidea/keys` at bootstrap and owned by SMIT-91 and SMIT-94.
- Rewriting git history: the current values are already public in the repository history. This change documents rotation as an operator action instead; it does not rewrite history.

**Risks.** Compose file secrets are bind-mounted from host files and Compose cannot remap their mode or ownership, while the image runs as `nobody`. The design therefore keeps the dev `secrets/` directory owner-only (`0700`) and publishes generated files `0644`, so each service's runtime identity can read its own mount without a privileged container; the values are local demo values already public in git history, and production must use a secret manager or orchestrator that mounts per-service secrets for the runtime identity. A service can keep a mount on the old file after an atomic replacement, so an intentional rotation requires recreating its consumers and preserving their data mounts. Supplying both a direct value and its `_FILE` companion is a startup refusal, so no route is silently chosen. Rollback uses the active credentials and the existing volumes: stop the affected services, populate the prior topology from the active database and application values, reattach the same database volumes and privacyIDEA data mounts (keys and bootstrap marker), restart databases before clients, and verify login. An image without the resolver accepts the same values as direct environment variables, and a legacy rollback configuration that needs them keeps its rendered output private.

**Security surface.** Credential delivery and rotation, plus an edit to the `checks:` declaration — the Security trigger fires. The change parses operator-provided files, so unreadable, empty and conflicting inputs are handled explicitly. No secret value is printed by any new command.

**DevOps surface.** `docker-compose.yml`, the example compose file, the `Makefile` dev path and one CI step — the DevOps trigger fires. No Dockerfile, Kubernetes, Ansible or runtime-version change.

## Affected paths

Every path that reads the secret-delivery rule, with the requirement that covers it or the reason it is excluded.

### Covered

- `docker-compose.yml` — both stacks move to `secrets:`/`_FILE`: `compose-deployment` "Compose stacks carry no plaintext secret values".
- `example/docker-compose-posgresql.yml` — same mechanism for the documented example: `compose-deployment` "Compose stacks carry no plaintext secret values".
- `Makefile` — idempotent generation, compose run path, secret cleanup target: `compose-deployment` "Secret files are generated idempotently".
- `secrets/` (new, generated) and `.gitignore` — never tracked: `compose-deployment` "Secret files never enter version control or the image build".
- `.dockerignore` — generated secrets stay out of the build context: `compose-deployment` "Secret files never enter version control or the image build".
- `rootfs/usr/local/bin/_privacyidea_common.sh` — hosts the resolver; `rootfs/usr/local/bin/configure_privacyidea.sh` — resolves before configuration, URI assembly and admin bootstrap: `container-configuration` "Configuration is entirely environment-driven" and "Startup refuses to run without secrets".
- `rootfs/opt/templates/pi-config.template` — reads the resolved `PI_SECRET_KEY` / `PI_PEPPER` from the environment at load time; unchanged code, covered by `container-configuration` "Configuration is entirely environment-driven".
- `structure-tests.yaml` — evidence that the resolver exists in the built image and that the image still requires both secrets: `container-configuration` "Startup refuses to run without secrets".
- `tests/test-compose-secrets.sh` (new) and `.github/workflows/ci.yml` (one named non-matrix PR job) — the regression gate: `compose-deployment` "The compose secret contract is checked in CI".
- `openspec/config.yaml` — the `checks:` entry and the refreshed `context:` block that documents the changed `make` targets and the new CI job: `compose-deployment` "The compose secret contract is checked in CI".
- `README.md`, `AGENTS.md`, `CLAUDE.md` — operator-facing delivery and rotation documentation: `compose-deployment` "Production secret delivery and rotation are documented".

### Excluded

- `docker-compose-test.yml` — CI fixture fed to the integration harness; not an operator stack (see Out of scope).
- `docs/project-profile.md` — a dated snapshot of `main` at a fixed commit, refreshed separately from workflow changes.
- `docs/release-runbook.md` — publication and approval rules; rotation is documented in `README.md`, and this change edits no release automation.
- `Dockerfile` — the runtime user, entrypoint and package set do not change.
- `run-tests.sh`, `tests/integration-provisioned-api.sh` — they consume the test compose file, which is unchanged.
- `.github/workflows/release.yml`, `.github/workflows/check-pi-version.yml`, `.github/scripts/**`, `.github/dependabot.yml` — no release or dependency behaviour changes.
