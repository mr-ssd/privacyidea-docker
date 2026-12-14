# Proposal

## Why

The image already runs as `nobody`, but nothing stops that process from gaining privileges it should never hold: the compose stack keeps Docker's default capability set, allows privilege escalation through setuid binaries, bounds no container log, and the image declares no `HEALTHCHECK` even though `curl` was installed for one (`AGENTS.md:140` records that drift). An operator running the documented stack therefore gets a container that can acquire capabilities a WSGI application has no use for, and a host whose `/var/lib/docker` grows without limit until someone notices.

The settings that close this gap live in compose and in image metadata, not in the application, and the repository asserts neither today: `docker compose config` at this head renders no `cap_drop`, no `security_opt`, no `logging:` and no `healthcheck` for `pi`, and `docker inspect --format '{{json .Config.Healthcheck}}'` on an image built from this head returns `null`. The existing `structure-tests.yaml` cannot see any of it, so a change that only edits compose would drift back unnoticed.

## What Changes

- `docker-compose.yml`: every service declares `security_opt: ["no-new-privileges:true"]`; `pi` — the only service running the image this repository builds — also declares `cap_drop: ["ALL"]`; all four services bound their container logs with the `json-file` driver at `max-size: "10m"` and `max-file: "5"`; `pi`, the only service without one, gains a `healthcheck` probing `http://127.0.0.1:8080/healthz/readyz`.
- `example/docker-compose-posgresql.yml`: the same treatment for its operator-facing `privacyidea` service, its `postgresql` service keeps its image's capability defaults and gains the privilege-escalation refusal and bounded logging.
- `Dockerfile`: declares a `HEALTHCHECK` that probes `/healthz/readyz` with the `curl` already in the image as the unprivileged runtime user, `--interval=30s --timeout=5s --start-period=30s --retries=3`; startup, the entrypoint chain and the `exec` gunicorn handoff are unchanged.
- `structure-tests.yaml`: asserts the probe binary the healthcheck depends on (`curl` present and executable) — everything about compose runtime settings and image `HEALTHCHECK` metadata is unreachable from container-structure-test and moves to the new check instead.
- `tests/test-compose-hardening.sh` (new): renders every operator-facing compose file with `docker compose config --format json` and inspects the built image with `docker inspect`, failing when a service loses its privilege-escalation refusal, its capability drop, one of its bounded logging options or its readiness healthcheck, or when the image declares no healthcheck. Declared as the `compose-hardening` entry in `openspec/config.yaml` and run by pull-request CI — a render-only job plus a step in each architecture's test job, where the built image exists.
- `README.md`, `AGENTS.md`, `docs/project-profile.md`: document the runtime defaults, the healthcheck and what an operator sees in `docker ps`/`docker compose ps`, replace the working rule that says the healthcheck does not exist, and list the sixth declared check with its image prerequisite.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `compose-deployment`: adds the privilege-escalation refusal and capability drop, the per-service log rotation bound, the `pi` readiness healthcheck and the declared compose hardening check as requirements, and states which third-party services are deliberately left at their image defaults.
- `container-build`: adds the runtime image's `HEALTHCHECK` metadata as a requirement.
- `release-pipeline`: extends "Pull requests run secret-free CI gates" with the new compose hardening job and with the per-architecture image healthcheck assertion.

## Impact

**User-visible impact.** A stack started from this repository now runs its privacyIDEA container with no Linux capabilities, no path from a setuid binary to new privileges, and a health status in `docker ps`/`docker compose ps` that turns `healthy` only once `/healthz/readyz` answers. Container logs are bounded to five 10 MB files per service, so a long-running demo stack no longer grows `/var/lib/docker` without limit. `docker run` of the published image gains the same health status; nothing about startup, ports, secrets, volumes, TLS or the REST API changes. A service that needs more than the image defaults — an operator adding their own sidecar — must declare its own `cap_add`.

**Changed files.** `Dockerfile`, `docker-compose.yml`, `example/docker-compose-posgresql.yml`, `structure-tests.yaml`, `tests/test-compose-hardening.sh` (new), `openspec/config.yaml`, `.github/workflows/ci.yml`, `README.md`, `AGENTS.md`, `docs/project-profile.md`.

**Out of scope, with reasons.**

- `caddy` hardening: the service does not exist at this head and SMIT-95 introduces it, so "Caddy keeps only `NET_BIND_SERVICE`" is that change's requirement (triage F2).
- `pi-cron` hardening: the service does not exist at this head and SMIT-92 introduces it; its proposal carries the same defaults for its own service (triage F3).
- Docker log rotation for SMIT-92's "audit rotation": a different mechanism — database-row retention, not `json-file` rotation (triage F4).
- Capability drops on third-party images (`pi-db`, `wp`, `wp-db`, the example's `postgresql`): their entrypoints need capabilities and the stack stops starting when they are dropped (observations under Decisions). The requirement names each exclusion so it cannot be read as an omission.
- `docker-compose-test.yml`: the CI fixture keeps its inline values by design (`AGENTS.md:59`); it inherits the image `HEALTHCHECK` automatically, and asserting compose hardening there would assert the fixture instead of an operator contract.
- Kubernetes, Ansible or other orchestration manifests: none exist in this repository.
- Runtime versions, base image and dependency bumps: untouched.

**Risks.**

- The probe is a readiness probe against a live endpoint: during first bootstrap it fails, which is why a 30 s start period carries it. A container whose database is very slow to come up can still be reported `unhealthy` and, under `restart: on-failure`-style policies an operator adds, be restarted; the image's own default (`no` restart policy, documented in `README.md`) is unchanged, and the readiness endpoint only reports.
- `docker compose` versions older than 2.19 cannot render `config --format json`; the new check therefore fails closed with its version diagnostic rather than passing silently, and the declared requirement already exists for `compose-secrets` (Compose `v5.6.0` on the runners).
- The image `HEALTHCHECK` is inherited by any container started from the published image, including operator sidecars; a host whose Docker daemon cannot run the probe fails only the health status, never the container.
- `no-new-privileges` is asserted on third-party images too; observed working on `mariadb:10.11`, `postgres:14` and `wordpress:6` under Docker 29.9.1 on 2026-12-14. A future upstream image that needs a setuid helper would start refusing, which the healthcheck and the compose check surface rather than hide.

**Rollback.** Revert the change commit on the same branch. The settings are additive to compose and to image metadata and there is no migration, no data-format change and no volume change: a reverted image and compose file behave exactly as at this base, and a container started with the hardening keeps running (a recreate is what applies or removes it). The one operator-visible residue is log files already rotated under the bound, which stay on disk and are removed by the normal `docker compose down -v`/`docker system prune` operator action; no secret, volume or configuration value is touched. A rollback that must keep the healthcheck for monitoring can revert compose alone, because the image `HEALTHCHECK` and the compose `healthcheck` are independent declarations with the same values.

**Security surface.** The Security trigger fires: the change hardens process permissions (`cap_drop: ALL`, `no-new-privileges`), adds a network readiness probe, and edits a declared `checks:` entry, which decides what runs unattended on every pull request. It adds no dependency, no secret, no credential and no new network path; the probe is loopback-only inside the container.

**DevOps surface.** The DevOps trigger fires: `Dockerfile`, two compose deployment files and `.github/workflows/ci.yml` change, and a check is declared. No release route, registry channel or merge-time workflow changes; `release.yml` publishes the same `edge`/`sha-<12>` tags on merge, now from an image with health metadata.

## Decisions

**The image side owns only what the image can declare.** `cap_drop` and `security_opt` are runtime settings a Dockerfile cannot express, so the issue's "Dockerfile / compose" wording is restated: compose owns capability and privilege policy, the Dockerfile owns the `HEALTHCHECK` and the `curl` it needs, and `structure-tests.yaml` keeps only the file assertion it can actually make.

**`cap_drop: ["ALL"]` only where this repository's image runs.** The privacyIDEA container runs as `nobody` on port 8080, so it needs no capability. The third-party services do: measured on this runner under Docker 29.9.1 on 2026-12-14, with a fresh volume and their normal environment, `mariadb:10.11` with `--cap-drop ALL` exits 1 (`error: failed switching to 'mysql': operation not permitted`), `postgres:14` exits 1 (`chmod: changing permissions of '/var/lib/postgresql/data': Operation not permitted`, then `error: failed switching to 'postgres': operation not permitted`) and `wordpress:6` exits 2 (`Cannot change ownership to uid 33, gid 33: Operation not permitted`). The same three images run normally with only `--security-opt=no-new-privileges:true` (`mariadbd: ready for connections`, `database system is ready to accept connections`, apache2 started), so the privilege-escalation refusal is asserted on every service while the capability drop is not. The requirement names each exception, and the check asserts the exception is exactly those services, so a new service cannot inherit it silently.

**Healthcheck timing is observed, not assumed.** With the accepted parameters (`--start-period=30s --interval=30s --timeout=5s --retries=3`) and both hardening settings, a container started from an image built at this base on a fresh SQLite volume reached `.State.Health.Status = healthy` 24 s after start; the first two probes failed with `curl: (7) Failed to connect to 127.0.0.1 port 8080` while bootstrap ran and no probe reached `unhealthy`. A plain probe of the same container returned `{"result": {"status": true, "value": {"hsm": "OK", "status": "ready"}}}` at 23 s. The compose stack adds `depends_on: pi-db … service_healthy`, so `pi` starts only after MariaDB is up; the 30 s start period plus three 30 s intervals covers that path, and a first boot that exceeds it costs a health status, not a container.

**Evidence venue: a render-plus-inspect check, not `structure-tests.yaml`.** `metadataTest` has no healthcheck field and command tests run inside the image, so neither compose settings nor the image's own `HEALTHCHECK` are reachable there (triage F1). `tests/test-compose-hardening.sh` follows the `tests/test-compose-secrets.sh` pattern: `docker compose config --format json` for the compose half, `docker inspect --format '{{json .Config.Healthcheck}}'` for the image half, `IMAGE` selecting the image, and a `--no-image` mode so the render-only CI job needs no build. `structure-tests.yaml` keeps the one assertion it can make about the probe: `curl` is present.

**Log bounds apply to every service in an operator-facing file.** Four services in `docker-compose.yml` and both in the example stack, with the `json-file` driver at 10 MB × 5 as upstream uses. `make run` is `docker compose up --no-build pi` (`Makefile:183`), so the local run path is covered; `docker-compose-test.yml` is the documented fixture exception.

## Affected paths

Every path that reads a rule this change touches, with the requirement that covers it or the reason it is excluded.

### Covered

- `docker-compose.yml` — `pi`, `pi-db`, `wp`, `wp-db`: "Services refuse privilege escalation" (all four), "The repository image's service drops every capability" (`pi` and the named third-party exception set), "Container logs are rotated per service" (all four), "The privacyIDEA service reports readiness through compose" (`pi`).
- `example/docker-compose-posgresql.yml` — `privacyidea`, `postgresql`: the same four requirements.
- `Dockerfile` — the runtime stage's metadata and its `curl` install: "The runtime image declares a readiness healthcheck".
- `structure-tests.yaml` — the `curl` presence assertion: "The runtime image declares a readiness healthcheck".
- `tests/test-compose-hardening.sh` (new) and the `compose-hardening` entry in `openspec/config.yaml` — "The compose hardening contract is checked in CI".
- `.github/workflows/ci.yml` — the new render-only job and the per-architecture step: "Pull requests run secret-free CI gates".
- `Makefile` `run` target (no edit) — `make run` starts the compose `pi` service, so it inherits every compose setting; covered by the three compose requirements.
- `run-tests.sh` and `tests/test-enckey-canary.sh` (no edit) — both poll `/healthz/readyz` on the same port; the healthcheck observes that endpoint and changes neither their polling nor the endpoint. Covered by "The runtime image declares a readiness healthcheck", whose probe scenario is the same observation they already make.
- `README.md` — the operator-facing description of the run path, the lifecycle section and the declared check list: "The compose hardening contract is checked in CI" and the documentation expectations of the three modified capabilities.
- `AGENTS.md` — the repository map, the checks list and the working rule at `AGENTS.md:140` that states the healthcheck does not exist: the same requirements plus "The runtime image declares a readiness healthcheck".
- `docs/project-profile.md` — its table of gates and checks: "The compose hardening contract is checked in CI".
- `openspec/specs/compose-deployment/spec.md`, `openspec/specs/container-build/spec.md`, `openspec/specs/release-pipeline/spec.md` — the delta specs in this change.

### Excluded, with reasons

- `docker-compose-test.yml` — the CI fixture keeps inline values by design (`AGENTS.md:59`); it builds the same image and therefore inherits the `HEALTHCHECK`, and its `sut` already polls readiness. Rotating its logs or hardening its services would assert the fixture, not an operator contract.
- `pi-db`, `wp`, `wp-db` and the example's `postgresql` capability drops — third-party entrypoints need the capabilities they start with; observed exit 1/1/2/1 above. Each is named in the requirement and asserted absent by the check.
- The `caddy` and `pi-cron` services — they do not exist at this head; SMIT-95 and SMIT-92 own them.
- `rootfs/` entrypoint and configuration scripts — startup order, secret resolution and the `exec` handoff are unchanged; the healthcheck is an external observation of an endpoint that already exists.
- `openspec/specs/container-configuration/spec.md` — its logging requirement owns the application's own log destination (`PI_LOGFILE`), not Docker's log driver; the delta was deliberately not placed there.
- `.github/workflows/release.yml`, `check-pi-version.yml` — no release route, tag or publish step changes.

## Triage findings

Each binding finding from the Coordinator's triage, with its disposition.

1. **Evidence venue for compose settings — resolved.** `structure-tests.yaml` cannot assert `cap_drop`, `security_opt`, compose `logging:` or image `HEALTHCHECK` metadata; the evidence moves to `tests/test-compose-hardening.sh`, declared as `compose-hardening` and run by CI, with the restated acceptance criterion: the rendered compose contract and the image metadata are asserted by that check; `structure-tests.yaml` asserts `curl` is present. The issue's "update `structure-tests.yaml` to assert the new security and logging settings" is superseded by this disposition, which the maintainer accepted.
2. **Caddy belongs to SMIT-95 — out of scope.** No `caddy` service exists at this base (`docker compose config` renders `pi`, `pi-db`, `wp`, `wp-db`), so "Caddy keeps only `NET_BIND_SERVICE`" is SMIT-95's requirement for the service it introduces. Nothing about Caddy is dropped silently: SMIT-95 adds its own `cap_drop`/`security_opt`.
3. **`pi-cron` belongs to SMIT-92 — out of scope.** The service does not exist here and SMIT-92's proposal owns it; this change states the rule it should adopt, in the compose-deployment requirement, and asserts nothing about a service it does not create.
4. **Log rotation reach — resolved.** All four services in `docker-compose.yml` and both in `example/docker-compose-posgresql.yml` get the bound; `make run` is covered because it is `docker compose up --no-build pi`; `docker-compose-test.yml` is excluded as the documented CI fixture. SMIT-92's "audit rotation" is database-row retention and is not conflated with `json-file` rotation.
5. **Corrected premises — resolved.** Only `pi` lacks a healthcheck (`pi-db` and `wp-db` have `healthcheck.sh --connect --innodb_initialized`, the example's `postgresql` has `pg_isready`; verified by rendering both files). `cap_drop`/`security_opt` are compose/runtime settings no Dockerfile can declare, so the proposal assigns each setting its side instead of repeating "Dockerfile / compose".
6. **Capability homes — resolved.** `compose-deployment` owns the compose defaults and the `pi` readiness contract, `container-build` owns the image `HEALTHCHECK`, `release-pipeline` owns the new CI job. `container-configuration` is not used: its logging requirement owns the application's log destination, not Docker's driver.
7. **Example stack — covered.** `example/docker-compose-posgresql.yml` is operator-facing and gains the same treatment for `privacyidea` and `postgresql`, except the capability drop on `postgresql`, which is excluded by name with the observed failure. It is not left unhardened and not silently excluded.
8. **Healthcheck runtime observation — resolved, observed.** Quoted in the tasks and in Decisions: a container from an image built at this base, with `--cap-drop ALL --security-opt=no-new-privileges:true` and the accepted probe parameters, reported `healthy` 24 s after start on a fresh SQLite volume, with the first probes failing `curl: (7)` until gunicorn served and no `unhealthy` state. No task rests on an unobserved runtime assumption; the third-party capability drop was likewise measured rather than assumed.
