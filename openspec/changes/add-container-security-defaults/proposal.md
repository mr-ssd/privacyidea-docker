# Proposal

## Why

The image already runs as `nobody`, but nothing stops that process from gaining privileges it should never hold: the compose stack keeps Docker's default capability set, allows privilege escalation through setuid binaries or privileged mode, bounds no container log, and the image declares no `HEALTHCHECK` even though `curl` was installed for one (`AGENTS.md:140` records that drift). An operator running the documented stack therefore gets a container that can acquire capabilities a WSGI application has no use for, and a host whose `/var/lib/docker` grows without limit until someone notices.

The settings that close this gap lie in compose, in image metadata and in the process that reports readiness, and the repository asserts neither today: `docker compose config` at this base renders no `cap_drop`, no `security_opt`, no `logging:` and no `healthcheck` for `pi`, and `docker inspect --format '{{json .Config.Healthcheck}}'` on an image built from it returns `null`. A readiness probe also has to agree with the listener the entrypoint actually serves: a probe fixed to `http://127.0.0.1:8080` reports a working TLS deployment (8443) or a moved `GUNICORN_PORT` as unhealthy, which is worse than no probe because a scheduler or an orchestrator may then replace a healthy container. The existing `structure-tests.yaml` can see none of this, so a change that only edits compose would drift back unnoticed.

## What Changes

- `rootfs/usr/local/bin/privacyidea_healthcheck.sh` (new): one readiness probe for the image and both stacks. It selects the listener the way `privacyidea_entrypoint.sh:64` does — HTTPS when both `/etc/privacyidea/server.key` and `server.crt` are regular files, on `PI_SSLPORT` (unset or empty means 8443), otherwise HTTP on `GUNICORN_PORT` (unset means 8080); a nonempty `GUNICORN_BIND` overrides either port and is accepted only as `0.0.0.0:<port>` or `127.0.0.1:<port>`, HTTP without that override accepts the same two hosts in `GUNICORN_HOST` (default `0.0.0.0`). It issues one `curl -q --noproxy '*' --max-time 4` GET to `127.0.0.1` at that port on `/healthz/readyz`, with `-k` only for loopback HTTPS, and exits 0 only on a successful transfer with HTTP 200 — 1 on every other outcome, including an unsupported listener, without retrying, following redirects or trying another port.
- `Dockerfile`: a `HEALTHCHECK` that runs that script with `--interval=30s --timeout=5s --start-period=30s --retries=3`; `curl` stays installed as the probe it was added for, and `USER nobody`, the entrypoint chain and the `exec` gunicorn handoff are unchanged.
- `docker-compose.yml`: `security_opt: ["no-new-privileges:true"]` on every service, `cap_drop: ["ALL"]` and no `cap_add` on `pi`, the capability drop (the named, measured exceptions excepted) and the capability-addition ban on every service, `json-file` logs bounded at 10 MB × 5 on all four services, and the one missing healthcheck on `pi` invoking the same script with the same four timings.
- `example/docker-compose-posgresql.yml`: the same treatment for `privacyidea`; its `postgresql` service is one of the named exceptions, so it keeps its image's capability defaults and gains the escalation refusal and the log bound.
- `structure-tests.yaml`: asserts the probe executable the healthcheck depends on (`/usr/local/bin/privacyidea_healthcheck.sh` present and executable, and `curl` present) — the only facts about the healthcheck container-structure-test can observe.
- `tests/test-compose-hardening.sh` (new): the declared `compose-hardening` check. It inventories tracked YAML files whose **basename** contains `compose` at any depth, requires `docker-compose.yml` and `example/docker-compose-posgresql.yml`, excludes only `docker-compose-test.yml` as the fixture, renders them with `docker compose config --format json`, inspects the image with `docker inspect`, and fails closed — naming the path, the service and the rule — on an unclassified candidate, an inventory or render error, a missing expected service or any policy violation. A `--no-image` mode serves the render-only CI job.
- `.github/workflows/ci.yml`: a render-only `compose-hardening` job that builds nothing and opens no secret file, a render-only fail-closed cases step, an image-free `healthcheck-probe` job for the shipped probe, plus a step in each architecture's test job that runs the check against the built image and compares its healthcheck metadata with the rendered compose probes after normalising inspect nanoseconds.
- `README.md`, `AGENTS.md`, `docs/project-profile.md`, `CLAUDE.md`: document the runtime defaults, the listener-aware healthcheck and what an operator sees in `docker ps`/`docker compose ps`, replace the working rule that says the healthcheck does not exist, and list the seven declared checks with their prerequisites (five need nothing, `compose-hardening` and `enckey-canary` a built image).
- `design.md`: the Solution Architect's record of the probe contract, the capability policy, the check's inventory scope, the alternatives rejected and rollback; every artifact here is aligned to it.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `compose-deployment`: adds the privilege-escalation and privileged-mode refusal, the capability drop with its named measured exceptions and the ban on capability additions, the per-service log rotation bound, the `pi`/`privacyidea` readiness healthcheck that matches the image probe, and the declared fail-closed compose hardening check with its file inventory.
- `container-build`: adds the image's `HEALTHCHECK`, the shared listener-aware probe and its bounded request contract, and the executable the structure test asserts.
- `release-pipeline`: extends "Pull requests run secret-free CI gates" with the render-only compose hardening job, its fail-closed cases, the image-free readiness probe job, and the per-architecture image-versus-compose probe comparison.

## Impact

**User-visible impact.** A stack started from this repository now runs its privacyIDEA container with no Linux capabilities and no path to new privileges, and reports health in `docker ps`/`docker compose ps` that turns `healthy` only once `/healthz/readyz` answers — on the listener the entrypoint actually serves, so a TLS deployment on `PI_SSLPORT` and a stack that moves `GUNICORN_PORT` or sets `GUNICORN_BIND` report health correctly instead of falsely failing. Container logs are bounded to five 10 MB files per service. `docker run` of the published image gains the same health status. An operator whose gunicorn listener is neither `0.0.0.0` nor `127.0.0.1`, or who uses a Unix socket, supplies a matching probe: the shipped script refuses those configurations (exit 1) rather than guessing, so their container reports unhealthy until they do. A service needing more than the image defaults must declare its own reviewed exception; `privileged: true` is rejected outright, and `cap_add` is rejected on every service, the named exceptions included, so a service needing a capability amends the requirement with recorded evidence.

**Changed files.** `rootfs/usr/local/bin/privacyidea_healthcheck.sh` (new), `Dockerfile`, `docker-compose.yml`, `example/docker-compose-posgresql.yml`, `structure-tests.yaml`, `tests/test-compose-hardening.sh` (new), `openspec/config.yaml`, `.github/workflows/ci.yml`, `README.md`, `AGENTS.md`, `docs/project-profile.md`, `CLAUDE.md`, and this change's `design.md`.

**Out of scope, with reasons.**

- `caddy` hardening: the service does not exist at this base and SMIT-95 introduces it, so "Caddy keeps only `NET_BIND_SERVICE`" is that change's requirement (triage F2).
- `pi-cron` hardening: the service does not exist at this base and SMIT-92 introduces it; its proposal carries the same defaults for its own service (triage F3).
- Docker log rotation for SMIT-92's "audit rotation": a different mechanism — database-row retention, not `json-file` rotation (triage F4).
- Hardening the four named third-party exceptions beyond `no-new-privileges` and log bounds: their entrypoints were measured failing with every capability dropped (see Decisions); a later change that measures a working drop may take it, which the requirement allows.
- `docker-compose-test.yml`: the CI fixture keeps its inline values by design (`AGENTS.md:59`) and is the one file the check classifies as a fixture; it builds the same image, so it inherits the probe.
- Kubernetes, Ansible or other orchestration manifests: none exist in this repository.
- Runtime versions, base image and dependency bumps: untouched.

**Risks.**

- The probe follows the listener, but only the listener forms the design accepts. A deployment behind a Unix socket, or on a host address outside `0.0.0.0`/`127.0.0.1`, gets exit 1 until it supplies a matching probe; that is a deliberate fail-closed refusal in place of a false `healthy`.
- Readiness during first bootstrap still fails while the database and gunicorn come up. The 30 s start period plus three 30 s intervals covers the observed ~24 s standalone and ~38 s compose startup; a much slower first boot costs a health status, not a container, because the entrypoint and restart policy are unchanged.
- The image `HEALTHCHECK` is inherited by any container started from the published image, including operator sidecars; a host that cannot run the probe fails only the health status.
- A named exception that later needs to harden must do so with its own startup observation; the check accepts that only when the same change records it, so "hardening" cannot be asserted from an image's origin.
- `docker compose` older than 2.19 cannot render `config --format json`; the check fails closed with its version diagnostic rather than passing silently, and the runners carry `v5.6.0`.

**Rollback.** Per `design.md`: build the matching image before recreating any service, including the example, because an older image has no probe executable. To roll back, revert the change including its checks and the compose files together, restore the prior image, and recreate the affected containers keeping volumes and secrets; removing only the compose probes leaves the image `HEALTHCHECK` active, so the image tag and the compose files are reverted together. Verify the prior database probes and the application endpoint afterwards. No data migration is required, and log files already rotated under the bound stay on disk until the operator prunes them.

**Security surface.** The Security trigger fires: the change hardens process permissions (`cap_drop: ALL`, `no-new-privileges`, no privileged mode), adds a loopback readiness probe, and edits a declared `checks:` entry, which decides what runs unattended on every pull request. It adds no dependency, secret, credential or new network path; the probe is loopback-only, ignores any proxy in the environment and never leaves the container.

**DevOps surface.** The DevOps trigger fires: `Dockerfile`, two compose deployment files, `.github/workflows/ci.yml` and a `checks:` declaration change. No release route, registry channel or merge-time workflow changes; `release.yml` still publishes only `edge`/`sha-<12>` on merge, now from an image with health metadata.

## Decisions

The mechanism decisions are `design.md`'s, and this change follows them. The record below is what the artifacts depend on.

**One local probe, mirroring the entrypoint.** The image, `pi` and the example `privacyidea` all invoke `/usr/local/bin/privacyidea_healthcheck.sh`; no inline selector is duplicated in three places. It reproduces `privacyidea_entrypoint.sh:64` and `gunicorn_conf.py:12–19`: TLS files select HTTPS on `PI_SSLPORT`, otherwise HTTP on `GUNICORN_PORT`, and `GUNICORN_BIND` overrides either. The request is one loopback GET with `curl -q --noproxy '*' --max-time 4`, `-k` only for loopback HTTPS, no redirect following, no retry and no second listener attempt — those would mask a failed start. The 4 s client cap leaves a second against Docker's 5 s probe timeout, so a slow probe is recorded as a curl timeout rather than racing the daemon. Design feasibility at `29749ad4`, 2026-12-14, three hardened SQLite runs with an unreachable proxy set, produced `http 8000 200`, `https 8443 200`, and `https 9444 200` for `PI_SSLPORT=9443` plus `GUNICORN_BIND=0.0.0.0:9444`; the fixed HTTP 8080 request returned `curl: (7)` in all three. The standalone `docker run` observation from the first proposal round (healthy at 24 s, first probes `curl: (7)`) is unchanged by this, because the default case is the same request.

**`cap_drop: ALL` is the default; the exceptions are named and measured.** Only `pi-db`/`wp-db` (`mariadb:10.11`), `wp` (`wordpress:6`) and example `postgresql` (`postgres:14`) may keep their image's capability defaults, each because its entrypoint was observed to fail with every capability dropped on this runner (2026-12-14, Docker 29.9.1): `error: failed switching to 'mysql': operation not permitted`; `tar: … Cannot change ownership to uid 33, gid 33: Operation not permitted`; `error: failed switching to 'postgres': operation not permitted`. The same three run normally with only `no-new-privileges`, which is asserted on every service. The requirement names the combinations rather than deriving an exemption from image origin, so a new service must either drop every capability or carry a reviewed, measured exception, and an exception may harden further in a change that observes it starting.

**The check inventories files and fails closed.** The declared check walks tracked YAML files whose basename contains `compose` (case-insensitive) at any depth — the repository's naming convention — reading NUL-delimited `git ls-files` output so quoted non-ASCII paths are not skipped; it requires the two operator files, and excludes only `docker-compose-test.yml` as the fixture. Both stacks are rendered with every profile enabled, and the measured capability exceptions apply only to image-only services. A candidate it cannot classify, an inventory or render error, a missing expected service, a disabled readiness probe and any policy violation are all non-zero, each with its own diagnostic. Matching directory names would also catch archived OpenSpec metadata, which is why the basename is matched.

**No privileged mode, no capability additions.** `privileged: true` grants everything a capability drop withholds, so it is rejected on every service; `cap_add` re-grants what `cap_drop: ALL` removed, so it is rejected on every service, the named exceptions included. Both are asserted by the check because a rendered policy that can be undone in the same file is not a policy.

## Affected paths

Every path that reads a rule this change touches, with the requirement that covers it or the reason it is excluded.

### Covered

- `rootfs/usr/local/bin/privacyidea_healthcheck.sh` (new) — the listener selection, the request form and the exit contract: "The readiness probe follows the listener the entrypoint serves", "The readiness probe is a bounded loopback request", "The runtime image declares a readiness healthcheck".
- `rootfs/usr/local/bin/privacyidea_entrypoint.sh` and `rootfs/opt/privacyidea/gunicorn_conf.py` (no edit) — they define the listener the probe must mirror; covered by "The readiness probe follows the listener the entrypoint serves", which quotes their defaults.
- `Dockerfile` — the runtime stage's `HEALTHCHECK` and the `curl` install at `Dockerfile:61`: "The runtime image declares a readiness healthcheck".
- `structure-tests.yaml` — the probe executable and `curl` assertions: "The runtime image declares a readiness healthcheck", "The probe executable is missing".
- `docker-compose.yml` — `pi`, `pi-db`, `wp`, `wp-db`: "Services refuse privilege escalation and privileged mode", "Services drop every capability and add none", "The capability-drop exceptions are named", "Capability exceptions come from evidence, not image origin", "Container logs are rotated per service", "The privacyIDEA service reports readiness through compose".
- `example/docker-compose-posgresql.yml` — `privacyidea`, `postgresql`: the same five requirements.
- `tests/test-compose-hardening.sh` (new) and the `compose-hardening` entry in `openspec/config.yaml` — "The compose hardening check inventories every compose file", "The compose hardening check enforces the service policy".
- `.github/workflows/ci.yml` — the render-only job and the per-architecture step: "Pull requests run secret-free CI gates".
- `Makefile` `run` and `cleanup` targets (no edit) — `make run` starts the compose `pi` service, so it inherits every compose setting and the probe; covered by the five compose requirements.
- `run-tests.sh` and `tests/test-enckey-canary.sh` (no edit) — both poll `/healthz/readyz` on the same port and are unaffected by the probe; covered by "The runtime image declares a readiness healthcheck", whose probe observes the same endpoint.
- `README.md` — the run path, the lifecycle section and the declared check list: "The compose hardening check inventories every compose file", "The compose hardening check enforces the service policy" and the documentation expectations of the three modified capabilities.
- `AGENTS.md` — the repository map, the checks list and the working rule at `AGENTS.md:140` that states the healthcheck does not exist: the same requirements plus "The runtime image declares a readiness healthcheck".
- `CLAUDE.md` — its structure-test, compose-secret and CI sections list what CI runs: "The compose hardening check inventories every compose file", "The compose hardening check enforces the service policy" and "Pull requests run secret-free CI gates".
- `docs/project-profile.md` — its table of gates and checks: "The compose hardening check inventories every compose file", "The compose hardening check enforces the service policy".
- `design.md` — the decisions this change implements; read by every artifact and by Apply and Verify.
- `openspec/specs/compose-deployment/spec.md`, `openspec/specs/container-build/spec.md`, `openspec/specs/release-pipeline/spec.md` — the delta specs in this change.

### Excluded, with reasons

- `docker-compose-test.yml` — the CI fixture keeps inline values by design (`AGENTS.md:59`) and is the one file the check classifies as a fixture; it builds the same image and therefore inherits the probe, and its `sut` already polls readiness.
- The four named third-party exceptions' capability sets — their entrypoints were observed to fail with every capability dropped; each is named in the requirement and asserted by the check, so the exception cannot widen silently.
- The `caddy` and `pi-cron` services — they do not exist at this base; SMIT-95 and SMIT-92 own them.
- `rootfs/usr/local/bin/configure_privacyidea.sh` and the canary script — startup order, secret resolution and the `exec` handoff are unchanged; the probe is an external observation of an endpoint that already exists.
- `openspec/specs/container-configuration/spec.md` — its logging requirement owns the application's own log destination (`PI_LOGFILE`), not Docker's log driver.
- `.github/workflows/release.yml`, `check-pi-version.yml` — no release route, tag or publish step changes.

## Triage findings

Each binding finding from the Coordinator's triage, with its disposition.

1. **Evidence venue for compose settings — resolved.** `structure-tests.yaml` cannot assert `cap_drop`, `security_opt`, compose `logging:` or the image `HEALTHCHECK`; the evidence lives in `tests/test-compose-hardening.sh`, declared as `compose-hardening` and run by CI, with the restated acceptance criterion: the rendered compose contract and the image metadata are asserted there, and `structure-tests.yaml` asserts the probe executable and `curl`. The issue's "update `structure-tests.yaml` to assert the new security and logging settings" is superseded by this disposition, which the maintainer accepted.
2. **Caddy belongs to SMIT-95 — out of scope.** No `caddy` service exists at this base (`docker compose config` renders `pi`, `pi-db`, `wp`, `wp-db`), so "Caddy keeps only `NET_BIND_SERVICE`" is SMIT-95's requirement for the service it introduces. Nothing is dropped silently: SMIT-95 adds its own `cap_drop`/`security_opt`.
3. **`pi-cron` belongs to SMIT-92 — out of scope.** The service does not exist here and SMIT-92's proposal owns it; this change states the rule it should adopt and asserts nothing about a service it does not create.
4. **Log rotation reach — resolved.** All four services in `docker-compose.yml` and both in the example stack get the bound; `make run` is covered because it is `docker compose up --no-build pi`; `docker-compose-test.yml` is the one stated fixture exception. SMIT-92's "audit rotation" is database-row retention and is not conflated with `json-file` rotation.
5. **Corrected premises — resolved.** Only `pi` lacks a healthcheck (`pi-db`/`wp-db` have `healthcheck.sh --connect --innodb_initialized`, the example's `postgresql` has `pg_isready`). `cap_drop`/`security_opt`/`privileged` are compose/runtime settings no Dockerfile can declare; the image side owns the `HEALTHCHECK` and the probe executable.
6. **Capability homes — resolved.** `compose-deployment` owns the compose defaults and the readiness contract, `container-build` owns the image `HEALTHCHECK` and the probe, `release-pipeline` owns the CI job. `container-configuration` is not used: its logging requirement owns the application's log destination, not Docker's driver.
7. **Example stack — covered.** `example/docker-compose-posgresql.yml` gains the same treatment for `privacyidea`; `postgresql` is one of the named, measured exceptions, so it keeps its capability defaults and gains the escalation refusal and the log bound. It is neither unhardened nor silently excluded.
8. **Healthcheck runtime observation — resolved, observed.** The standalone observation (healthy at 24 s, first probes `curl: (7)`, `uid=65534(nobody)`) is quoted in the probe task, and the listener observation the design required — `http 8000 200`, `https 8443 200`, `https 9444 200` with the fixed 8080 request failing — is quoted in the same task and repeated against the shipped script at Apply.
9. **Design document (triage recommendation) — resolved.** The triage recommended a short `design.md` for the deployment-contract and verification-mechanism changes, and the maintainer accepted it. `design.md` now exists in this change, written by the Solution Architect, and every artifact here is aligned to it; rollback is recorded there and in Impact.

## Review alignment

The consolidated fix-list from the review round at `29749ad4`, and where each item landed.

1. **Probe contract (Security #1 High, #2; DevOps #7)** — one shared script selected from the listener, with `-q`, `--noproxy '*'` and `--max-time 4`; `container-build` carries the listener requirement and its scenarios, both compose requirements invoke the script, and the tasks create it. The fixed-URL wording is gone everywhere.
2. **Privileged and capability additions (Security #3)** — `privileged: true` is rejected on every service and `cap_add` on a dropping service, in the requirement and in the check.
3. **Capability policy (Security #4, #6; DevOps #5)** — the drop is the default, the four measured third-party combinations are the only named exceptions, an exception may harden further only with recorded startup evidence, image origin never implies an exception, and the reverse "hardened anyway" assertion is gone.
4. **Compose inventory (DevOps #4)** — the requirement enumerates the operator set, keeps `docker-compose-test.yml` as the stated fixture, and the check inventories tracked compose-named YAML, failing closed on unclassified files, inventory and render errors, and missing services, matched by basename only.
5. **Scenario evidence (DevOps #2, #3, #6; Security #5)** — every scenario is cited by its exact name in `tasks.md` with a scenario-to-task map; the two aliases and the requirement-heading citation are gone; the refused-start probe is a task with its own observation.
6. **Over-assertions and units (Security #7; DevOps #10)** — `.Config.User` and the "runs inside the container" claim are out of the image half; inspect durations are normalised from nanoseconds before comparison.
7. **False premise (DevOps #1)** — the "no infrastructure" paragraph is deleted; `design.md` and the probe script are in Changed files and in `## Affected paths`.
8. **Small references (DevOps #8, #9)** — `curl` is cited at `Dockerfile:61`; `CLAUDE.md` is covered by task 3.4.
