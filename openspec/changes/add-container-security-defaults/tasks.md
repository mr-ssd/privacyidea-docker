# Tasks

No `design.md`: this is a Standard change with no new module, boundary, external dependency, data-model or process-model change. The two mechanism decisions it needs are settled in the proposal — which side owns which setting, and the evidence venue (`docker compose config` plus `docker inspect`) — and `openspec/config.yaml`'s design rule applies only when the change touches infrastructure or a runtime version, which it does not; rollback for the runtime change is stated under Risks in `proposal.md`. The Solution Architect confirms this at the Proposal step; if a design is added there, these tasks follow it.

Apply the declared `checks:` in order and record each `name`, command, exit code and result in the pull request. `compose-hardening` and `enckey-canary` read a built image, so `make build IMAGE=privacyidea IMAGE_TAG=test` runs first, as it already does for the canary check. A check that cannot run is reported not run with its exact error, never as passing.

## 1. Runtime settings

- [ ] 1.1 `Dockerfile`: declare the runtime image's `HEALTHCHECK` after `ENTRYPOINT`.
  - `HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 CMD curl -fsS --max-time 5 http://127.0.0.1:8080/healthz/readyz || exit 1`, placed so it documents the probe beside the entrypoint; `curl` stays in the runtime package list (`Dockerfile:41`), and `USER nobody`, the ENTRYPOINT chain and both `exec` gunicorn lines in `rootfs/usr/local/bin/privacyidea_entrypoint.sh` are untouched.
  - Verify: `docker build -t privacyidea:smit93-probe .` then `docker inspect --format '{{json .Config.Healthcheck}}' privacyidea:smit93-probe` prints the `curl` command with `Interval: 30s`, `Timeout: 5s`, `Retries: 3`, `StartPeriod: 30s`; at this base the same command prints `null`. `hadolint` (error threshold) passes.
  - Quoted runtime observation made before the Proposal Review gate, on this runner under Docker 29.9.1 on 2026-12-14, from an image built at this base with `docker build -t privacyidea:smit93-probe .`:
    `docker run -d --cap-drop ALL --security-opt=no-new-privileges:true --health-cmd='curl -fsS --max-time 5 http://127.0.0.1:8080/healthz/readyz' --health-interval=30s --health-timeout=5s --health-retries=3 --health-start-period=30s -e PI_SECRET_KEY=… -e PI_PEPPER=… privacyidea:smit93-probe` on a fresh SQLite volume reported `.State.Health.Status = healthy` 24 s after start; the first two probe results were `curl: (7) Failed to connect to 127.0.0.1 port 8080`, taken while bootstrap ran, and no probe reported `unhealthy`. A direct probe at 23 s returned `{"id": 1, "jsonrpc": "2.0", "result": {"status": true, "value": {"hsm": "OK", "status": "ready"}}, …}`, and `docker exec … id` printed `uid=65534(nobody) gid=65534(nogroup)`, so the probe and the service run with no capability. The same run without `--start-period`/retries settings also observed `healthy`, so the accepted parameters are the observed ones, not a guess.
  - Scenario evidence: "Image metadata declares the probe" — the `docker inspect` read above; "The probe runs as the runtime user" — the `healthy` transition and `id` output above; "The probe binary is missing" — 1.4.

- [ ] 1.2 `docker-compose.yml`: add the privilege-escalation refusal, the capability drop, the log bound and the `pi` healthcheck.
  - `pi`: `cap_drop: ["ALL"]`, `security_opt: ["no-new-privileges:true"]`, `logging: {driver: json-file, options: {max-size: "10m", max-file: "5"}}` and `healthcheck: {test: ["CMD", "curl", "-fsS", "--max-time", "5", "http://127.0.0.1:8080/healthz/readyz"], interval: 30s, timeout: 5s, retries: 3, start_period: 30s}`.
  - `pi-db`, `wp`, `wp-db`: `security_opt: ["no-new-privileges:true"]` and the same `logging:` block, and **no** `cap_drop` — their entrypoints need the capabilities they start with, and the requirement names them as the exception set.
  - Verify: `docker compose --env-file /dev/null -f docker-compose.yml config --format json` renders `cap_drop: ["ALL"]` only for `pi`; `security_opt: ["no-new-privileges:true"]` on all four; `logging.driver = json-file` with `max-size = 10m` and `max-file = 5` on all four; `healthcheck` present on `pi` (at this base it renders `cap_drop: null`, `security_opt: null`, `logging: null`, `healthcheck: null` for `pi`). `docker compose up --no-build pi` after `make secrets` reaches `(healthy)`.
  - Scenario evidence: "The privacyIDEA development stack is configured", "The privacyIDEA development stack bounds its logs", "The privacyIDEA development stack declares the probe" — the render reads above.

- [ ] 1.3 `example/docker-compose-posgresql.yml`: give the documented example the same defaults.
  - `privacyidea`: the same four blocks as `pi` in 1.2. `postgresql`: `security_opt: ["no-new-privileges:true"]` and the same `logging:` block, no `cap_drop` (observed: `postgres:14` with `--cap-drop ALL` exits 1 with `chmod: changing permissions of '/var/lib/postgresql/data': Operation not permitted` and `error: failed switching to 'postgres': operation not permitted`, and with only `no-new-privileges` it reports `database system is ready to accept connections`).
  - Verify: `docker compose --env-file /dev/null -f example/docker-compose-posgresql.yml config --format json` renders `cap_drop: ["ALL"]` for `privacyidea` only, `security_opt: ["no-new-privileges:true"]` and the bounded `logging:` for both services, and the `healthcheck` for `privacyidea`. At this base both services render `cap_drop: null`, `security_opt: null`, `logging: null`, and `privacyidea` has no healthcheck.
  - Scenario evidence: "The documented example stack is configured", "The documented example stack bounds its logs", "The documented example stack declares the probe".

- [ ] 1.4 `structure-tests.yaml`: assert the probe binary the healthcheck depends on.
  - Add a `fileExistenceTests` entry for `/usr/bin/curl` (`shouldExist: true`, `permissions: "-rwxr-xr-x"`), the one fact about the healthcheck container-structure-test can observe; the compose settings and the image's own `Healthcheck` metadata are unreachable from `metadataTest` and command tests and are covered by 2.1.
  - Verify: `make build IMAGE=privacyidea IMAGE_TAG=test` then `make test` exits 0 and reports the new case; deleting `curl` from `Dockerfile:41` on a scratch copy makes it fail.
  - Scenario evidence: "The probe binary is missing" in `container-build`.

## 2. Evidence and CI

- [ ] 2.1 `tests/test-compose-hardening.sh` (new): the declared compose hardening check, following `tests/test-compose-secrets.sh` (scrubbed environment, `docker compose --env-file /dev/null -f <file> config --format json`, one diagnostic line per failure naming the file and service, `passed`/`failed` counters, non-zero exit when anything failed, portable shell with `set -uo pipefail`).
  - Compose half, for `docker-compose.yml` and `example/docker-compose-posgresql.yml`: every service declares `security_opt` containing `no-new-privileges:true`; the capability-drop set is exactly the services running this repository's image (`pi`, `privacyidea`), which declare `cap_drop` containing `ALL`; every service declares `logging.driver = json-file` with `max-size = 10m` and `max-file = 5`; `pi` and `privacyidea` declare a `healthcheck.test` array whose joined form runs `curl -fsS --max-time 5 http://127.0.0.1:8080/healthz/readyz`, with `interval = 30s`, `timeout = 5s`, `retries = 3`, `start_period = 30s`. Reject a different capability-drop set, a missing `security_opt`, a missing or different logging value, and a missing healthcheck, each with its own diagnostic.
  - Image half, unless `--no-image` is passed: `IMAGE` (default `privacyidea:test`) must be present in `docker image inspect` — name it and the `make build IMAGE=privacyidea IMAGE_TAG=test` prerequisite on failure — and `.Config.Healthcheck` must carry the same `curl` command and the four settings; `.Config.User` must still be `nobody` and `.Config.Healthcheck.Test` must run inside the container. Print only the expected form, never raw renderer or inspect output.
  - `--no-image` renders and asserts the compose half only, so the render-only CI job needs no build.
  - Verify: at this base `bash tests/test-compose-hardening.sh --no-image` fails naming `docker-compose.yml`/`pi`, `cap_drop`, then `security_opt`, then `logging`, then `healthcheck`; after 1.2, 1.3 and 1.1 it exits 0 with its assertion count; the default mode fails with `null`-metadata on an image built at this base and passes on the image built after 1.1. `shellcheck --severity=error` is clean.
  - Scenario evidence: "A hardening setting is removed", "The compose contract holds", "A capability-drop exception is widened" in `compose-deployment`; "Image metadata declares the probe" in `container-build`.

- [ ] 2.2 `openspec/config.yaml`: declare the check.
  - Add after `compose-secrets`: `- name: compose-hardening` / `run: bash tests/test-compose-hardening.sh`. One command, no shell metacharacter, unique kebab-case name, and it reads a built image like `enckey-canary` does.
  - Verify: `bash tools/openspec/run.sh validate --all --strict` stays valid, and the six entries keep their order (the new one runs after `compose-secrets`, before `enckey-canary`).
  - Scenario evidence: "The compose hardening contract is checked in CI".

- [ ] 2.3 `.github/workflows/ci.yml`: run the check on every pull request.
  - New job `compose-hardening` (name "Compose hardening contract", `runs-on: ubuntu-24.04`, `timeout-minutes: 5`, `permissions: contents: read`, checkout with `persist-credentials: false`) running `bash tests/test-compose-hardening.sh --no-image`, mirroring the `compose-secrets` job and its comment that rendering needs Compose 2.19 or newer and no image.
  - In each architecture's `test` job, add a step after "Container structure test" that runs `bash tests/test-compose-hardening.sh` with `IMAGE: privacyidea:test`, so the built image's healthcheck metadata is asserted on amd64 and arm64. Pin any action added to the same commit SHAs and comment style the file already uses; no workflow gains a secret or a new permission.
  - Verify: `actionlint` exits 0; a workflow run on the branch shows the new job passing without a build and both test jobs passing the image step.
  - Scenario evidence: "Compose hardening gates the pull request" and "Pull request gates run" in `release-pipeline`.

## 3. Documentation

- [ ] 3.1 `README.md`: document the hardening an operator now gets.
  - In the run path (after the `make run` paragraph) and in "Container Lifecycle and API", state that `pi` runs with `cap_drop: ALL`, `no-new-privileges`, bounded `json-file` logs (10 MB × 5) and a `/healthz/readyz` healthcheck visible in `docker compose ps`, that a sidecar needing capabilities must declare its own `cap_add`, and that the published image carries the same `HEALTHCHECK`. The "Provisioning and validation" check list gains `bash tests/test-compose-hardening.sh` with the `make build IMAGE=privacyidea IMAGE_TAG=test` prerequisite, and "five declared `checks:` entries" becomes six.
  - Verify: every command quoted from the README runs as written at the applied head.

- [ ] 3.2 `AGENTS.md`: keep the guide true.
  - Replace the working rule at `AGENTS.md:140` ("Do not add a HEALTHCHECK-motivated change alone … a healthcheck that does not exist") with the rule that now holds: the image declares a healthcheck, compose mirrors it, and both must change together with `structure-tests.yaml` and the compose hardening check. Add `tests/test-compose-hardening.sh` and `checks: compose-hardening` to the checks block, note its built-image prerequisite beside the canary's, add the file to the repository map and the compose/`Dockerfile` facts to "Repository map" where they name what is asserted.
  - Verify: every file and line reference added or changed here still points at the named content at the applied head.

- [ ] 3.3 `docs/project-profile.md`: add the new gate to the table of commands and checks.
  - One row for `bash tests/test-compose-hardening.sh` with what it asserts (rendered compose hardening and the image healthcheck) and its sources (`.github/workflows/ci.yml`, `tests/test-compose-hardening.sh`, `Dockerfile`, both compose files).
  - Verify: the row's `file:line` references resolve at the applied head.
