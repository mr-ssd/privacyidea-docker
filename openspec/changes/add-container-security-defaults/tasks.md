# Tasks

`design.md` settles the probe contract, the capability policy, the check's inventory scope, the alternatives rejected and rollback; these tasks implement it and do not re-decide it. This change touches infrastructure (the `Dockerfile`, both compose files, `structure-tests.yaml`, `ci.yml`) and a `checks:` declaration, which is why that design exists.

Apply the declared `checks:` in order and record each `name`, command, exit code and result in the pull request. `compose-hardening` and `enckey-canary` read a built image, so `make build IMAGE=privacyidea IMAGE_TAG=test` runs first, as it already does for the canary check. A check that cannot run is reported not run with its exact error, never as passing.

## 1. Probe and runtime settings

- [x] 1.1 `rootfs/usr/local/bin/privacyidea_healthcheck.sh` (new, mode `0755`, so `COPY --chown=nobody:nogroup rootfs /` installs it executable): the one readiness probe the image and both stacks invoke.
  - Listener selection, mirroring `privacyidea_entrypoint.sh:64` and `gunicorn_conf.py:12–19`: both `/etc/privacyidea/server.key` and `/etc/privacyidea/server.crt` are regular files → HTTPS on `PI_SSLPORT` (unset or empty → `8443`); otherwise HTTP on `GUNICORN_PORT` (unset → `8080`). A nonempty `GUNICORN_BIND` overrides the port and is accepted only as `0.0.0.0:<port>` or `127.0.0.1:<port>`; HTTP without `GUNICORN_BIND` accepts either of those hosts in `GUNICORN_HOST` (default `0.0.0.0`). Refuse a Unix socket, any other host, an empty port and a port outside decimal 1–65535.
  - Request: exactly one `curl -q --noproxy '*' --max-time 4` GET to `127.0.0.1` on the selected port at `/healthz/readyz`, body discarded, status captured, `-k` added only for loopback HTTPS. Exit 0 only on a successful transfer with HTTP 200; exit 1 on every other outcome, including a refused listener configuration, with a one-line diagnostic on stderr that names the reason and no secret value. No redirect following, no retry, no second listener attempt.
  - Verify: `bash -n` and `shellcheck --severity=error` are clean; inside a container built with 1.2, the script exits 0 for the default HTTP listener, for `GUNICORN_PORT=8000`, for the TLS pair on 8443, and for the TLS pair with `PI_SSLPORT=9443` + `GUNICORN_BIND=0.0.0.0:9444`; it exits 1, issuing no request, for `GUNICORN_BIND` naming a Unix socket, a foreign host, port `0` and port `70000`; with `http_proxy` set to an unreachable address it still exits 0; against a listener answering a non-200 status it exits 1; against a container that has not bound its port it exits 1 with `curl: (7)`; with an unusable `TMPDIR` it still exits 0 because it needs no temporary file. `tests/test-healthcheck-probe.sh` (2.4) exercises every one of those HTTP paths against local listeners.
  - Observed at 0b4a878 on 2026-12-14 (Docker 29.9.1) with `cap_drop: ALL`, `no-new-privileges` and a temporary health command performing the same request, matching the design's observation at `29749ad4`: `GUNICORN_PORT=8000` → `http 8000 200` after 22 s; a self-signed TLS pair → `https 8443 200` after 24 s; the TLS pair with `PI_SSLPORT=9443` and `GUNICORN_BIND=0.0.0.0:9444` → `https 9444 200` after 22 s; in all three the fixed `http://127.0.0.1:8080` request failed with `curl: (7)`, and `id` printed `uid=65534(nobody) gid=65534(nogroup)`. The design's table records the same three results at `29749ad4`. The shipped script is exercised against those listeners at Apply, per the design.
  - Scenario evidence: "The default HTTP listener", "TLS files select HTTPS on PI_SSLPORT", "GUNICORN_BIND overrides the port", "An unsupported listener is refused", "A proxy in the environment is ignored", "A container that does not serve readiness fails the probe", "A non-200 answer fails the probe", "The probe runs as the runtime user" (`container-build`).

- [x] 1.2 `Dockerfile`: declare the image `HEALTHCHECK`, keeping `curl` in the runtime package line (`Dockerfile:61`).
  - `HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 CMD ["/usr/local/bin/privacyidea_healthcheck.sh"]`, placed after `ENTRYPOINT`; `USER nobody`, the entrypoint chain and both `exec` gunicorn lines in `rootfs/usr/local/bin/privacyidea_entrypoint.sh` are untouched.
  - Verify: `docker build -t privacyidea:smit93-test .` succeeds and `docker inspect --format '{{json .Config.Healthcheck}}' privacyidea:smit93-test` prints `Test` = `["CMD","/usr/local/bin/privacyidea_healthcheck.sh"]` with `Interval` `30000000000`, `Timeout` `5000000000`, `StartPeriod` `30000000000` and `Retries` `3`; at this base the same command prints `null`. `hadolint` (error threshold) passes.
  - Observed readiness at the base image with the same probe parameters and hardening: `.State.Health.Status = healthy` 24 s after start on a fresh SQLite volume, the first probes `curl: (7) Failed to connect to 127.0.0.1 port 8080` while bootstrap ran, and no probe reached `unhealthy`.
  - Observed refused start at 0b4a878 on 2026-12-14, Docker 29.9.1: a volume bootstrapped with one encryption key, then restarted with `PI_ENCFILE=/data/privacyidea/keys.donor/encfile` carrying a donor key and the same readiness request as its health command at a 5 s probe interval, was reported `starting` for six probes and then `unhealthy`, never `healthy`; the container exited with status 2 and its log carried `[enckey-canary] ERROR: __enckey_canary_v1 verification failed. The encryption key does not match the database canary or the canary could not be decrypted. Refusing to start.` The probe's own exit status and the container's refusal status are therefore independent, and a refused start never reports healthy.
  - Scenario evidence: "Image metadata declares the probe", "A container that never serves readiness" (`container-build`).

- [x] 1.3 `docker-compose.yml`: the compose-side policy.
  - `pi`: `cap_drop: ["ALL"]`, no `cap_add`, `security_opt: ["no-new-privileges:true"]`, no `privileged`, `logging: {driver: json-file, options: {max-size: "10m", max-file: "5"}}`, and `healthcheck: {test: ["CMD", "/usr/local/bin/privacyidea_healthcheck.sh"], interval: 30s, timeout: 5s, retries: 3, start_period: 30s}`.
  - `pi-db`, `wp`, `wp-db`: `security_opt: ["no-new-privileges:true"]`, the same bounded `logging:` block, no `privileged`; they are three of the named exceptions, so they keep their image's capability defaults and declare no `cap_add` either. The existing `healthcheck` entries on `pi-db` and `wp-db` (`healthcheck.sh --connect --innodb_initialized`) stay exactly as they are.
  - Verify: `docker compose --env-file /dev/null -f docker-compose.yml config --format json` renders `cap_drop: ["ALL"]` only for `pi`, `security_opt: ["no-new-privileges:true"]` on all four, `logging.options` `max-size` `10m` and `max-file` `5` on all four, the healthcheck on `pi` only, and `privileged` on none; `docker compose up --no-build pi` after `make secrets` reaches `(healthy)`.
  - Scenario evidence: "The privacyIDEA development stack refuses escalation", "The privacyIDEA development stack drops every capability", "The privacyIDEA development stack bounds its logs", "The privacyIDEA development stack declares the probe" (`compose-deployment`).

- [x] 1.4 `example/docker-compose-posgresql.yml`: give the documented example the same policy.
  - `privacyidea`: the same six blocks as `pi` in 1.3. `postgresql`: `security_opt: ["no-new-privileges:true"]` and the same bounded `logging:` block, no `privileged`, no `cap_drop` and no `cap_add` — it is the fourth named exception, observed failing with every capability dropped (`chmod: changing permissions of '/var/lib/postgresql/data': Operation not permitted`, then `error: failed switching to 'postgres': operation not permitted`) and starting normally with only `no-new-privileges`.
  - Verify: `docker compose --env-file /dev/null -f example/docker-compose-posgresql.yml config --format json` renders `cap_drop: ["ALL"]` for `privacyidea` only, `security_opt` and bounded `logging` for both, and the healthcheck for `privacyidea`; at this base both services render `cap_drop: null`, `security_opt: null`, `logging: null` and `privacyidea` has no healthcheck.
  - Scenario evidence: "The documented example stack refuses escalation", "The documented example stack drops every capability", "The documented example stack bounds its logs", "The documented example stack declares the probe" (`compose-deployment`).

- [x] 1.5 `structure-tests.yaml`: assert the executable the healthcheck depends on.
  - `fileExistenceTests` entries for `/usr/local/bin/privacyidea_healthcheck.sh` (`shouldExist: true`, `permissions: "-rwxr-xr-x"`) and `/usr/bin/curl` (`-rwxr-xr-x`), plus a `commandTests` entry running `bash -n /usr/local/bin/privacyidea_healthcheck.sh` with exit code 0 — the facts container-structure-test can observe; compose settings and image `Healthcheck` metadata stay with 2.1.
  - Verify: `make build IMAGE=privacyidea IMAGE_TAG=test` then `make test` exits 0 and reports the new cases; removing the execute bit, or `curl` from `Dockerfile:61`, on a scratch copy makes the matching case fail.
  - Scenario evidence: "The probe executable is missing" (`container-build`).

## 2. Evidence and CI

- [x] 2.1 `tests/test-compose-hardening.sh` (new): the declared `compose-hardening` check, following `tests/test-compose-secrets.sh` (scrubbed environment, `env -i PATH=…`, `docker compose --env-file /dev/null -f <file> config --format json`, one diagnostic line per failure, `passed`/`failed` counters, non-zero exit, `set -uo pipefail`).
  - Inventory: run `git ls-files` from the repository root and select every tracked `*.yml`/`*.yaml` whose **basename** contains `compose`, case-insensitively, at any depth. Classify each: the two required operator files (`docker-compose.yml`, `example/docker-compose-posgresql.yml`), the one fixture (`docker-compose-test.yml`), and anything else is unclassified. Fail, naming the path, when `git` cannot list the tracked files or a candidate is unclassified. Match basenames only, never full paths, so archived OpenSpec metadata is not swept in.
  - Render each required file and fail naming the file on a render error; then require the expected services (`docker-compose.yml`: `pi`, `pi-db`, `wp`, `wp-db`; example: `privacyidea`, `postgresql`) and fail naming the file and the missing service.
  - Per service policy: `security_opt` carries `no-new-privileges:true`; `privileged` is not `true`; `cap_add` is absent on every service, the named exceptions included; `cap_drop` contains `ALL` for every service except the four named exception combinations (`docker-compose.yml` `pi-db`/`wp-db` on `mariadb:10.11`, `docker-compose.yml` `wp` on `wordpress:6`, example `postgresql` on `postgres:14`), which may declare no drop or `["ALL"]`, and a service that also declares a local `build:` must drop `ALL` whatever its tag because it runs this repository's Dockerfile; `logging.driver` is `json-file` with `max-size` `10m` and `max-file` `5`; `pi` and `privacyidea` carry an enabled `healthcheck` whose `test` array is exactly `["CMD", "/usr/local/bin/privacyidea_healthcheck.sh"]` with `interval` `30s`, `timeout` `5s`, `retries` `3` and `start_period` `30s`. Both required files render with every profile enabled, and the inventory reads NUL-delimited `git ls-files` output.
  - Image half, unless `--no-image` is passed: `IMAGE` (default `privacyidea:test`) must exist in `docker image inspect` — name it and the `make build IMAGE=privacyidea IMAGE_TAG=test` prerequisite on failure — and `.Config.Healthcheck` must carry exactly `["CMD", "/usr/local/bin/privacyidea_healthcheck.sh"]` with the same four timings. `docker inspect` reports `Interval`, `Timeout` and `StartPeriod` in nanoseconds, so compare each one exactly against the rendered seconds × `1000000000`; do not floor and do not compare an inspect integer with a rendered `30s` string. Do not assert `.Config.User` and do not claim the probe runs inside the container — the structure test owns the user and executable facts.
  - Diagnostics name the path, the service where applicable and the failed rule; never print raw renderer or inspect output.
  - Verify: at the base before 1.3/1.4 the check fails naming `docker-compose.yml`/`pi` on `cap_drop`, `security_opt`, `logging` and `healthcheck` and the example's `privacyidea` likewise, and closes with a non-zero exit; after 1.1–1.4 it exits 0 and prints its assertion count; the 19 committed cases in `tests/test-compose-hardening-cases.sh` (17 fail-closed, plus the passing baseline and the exact-duration positive control) cover a removed `cap_drop`, an added `cap_add` on a dropping service and on a named exception, `privileged: true`, a changed logging option and a changed probe timing, a disabled healthcheck, a missing expected service, an exception declaring a local `build:`, a profile-gated service without hardening, a non-ASCII and a case-variant unclassified compose basename (also under `bash -O nocasematch`), an inherited `GIT_DIR`, a broken render, an unusable `TMPDIR` and a fractional image duration; with `--no-image` it makes no image call. `shellcheck --severity=error` is clean.
  - Scenario evidence: "A service is added without the refusal or in privileged mode", "A capability addition is rejected", "The named exceptions are the only services without a drop", "An unlisted service appears without a drop", "An exception may drop every capability with recorded evidence", "A new third-party service is not exempt by its image", "A service loses one logging option", "The compose probe matches the image probe", "An unclassified compose file is refused", "An inventory error is refused", "A render error is refused", "A missing expected service is refused", "A policy violation is refused", "The compose contract holds" (`compose-deployment`), and "Image metadata declares the probe" (`container-build`).

- [x] 2.2 `openspec/config.yaml`: declare the checks.
  - Add after `compose-secrets`: `- name: compose-hardening` / `run: bash tests/test-compose-hardening.sh`, then `- name: healthcheck-probe` / `run: bash tests/test-healthcheck-probe.sh`. One command each, no shell metacharacter, unique kebab-case names in declared order; only `compose-hardening` and `enckey-canary` read a built image.
  - Verify: `bash tools/openspec/run.sh validate --all --strict` stays valid and the seven entries keep their order.
  - Scenario evidence: "The compose contract holds" and "A policy violation is refused" (`compose-deployment`).

- [x] 2.3 `.github/workflows/ci.yml`: run the check on every pull request.
  - New job `compose-hardening` ("Compose hardening contract", `runs-on: ubuntu-24.04`, `timeout-minutes: 5`, `permissions: contents: read`, checkout with `persist-credentials: false`) running `bash tests/test-compose-hardening.sh --no-image` and then its fail-closed cases `bash tests/test-compose-hardening-cases.sh`, mirroring the `compose-secrets` job and its note that rendering needs Compose 2.19 or newer and no image or secret file.
  - A new image-free job `healthcheck-probe` ("Readiness probe behaviour", same runner, timeout and `contents: read`) running `bash tests/test-healthcheck-probe.sh`, so the probe's listener selection is gated without building an image.
  - In each architecture's `test` job, a step after "Container structure test" running `bash tests/test-compose-hardening.sh` with `IMAGE: privacyidea:test`, so the image healthcheck metadata is compared with the rendered compose probe on amd64 and arm64. Pin any added action to the same commit-SHA style; no workflow gains a secret or a new permission.
  - Verify: `actionlint` exits 0; a workflow run on the branch shows the render-only jobs passing without a build and both test jobs passing the image step.
  - Scenario evidence: "Pull request gates run", "Lint job holds only the permission it needs" (the lint job is unchanged by this change and keeps `security-events: write` for its upload; the new job is `contents: read`), "Fork pull request" (pre-existing and unchanged: the new job uses no secret), "Compose hardening gates the pull request" (`release-pipeline`).

- [x] 2.4 `tests/test-healthcheck-probe.sh` (new): the declared `healthcheck-probe` check, so the listener selection that constitutes the High fix is not left to `bash -n` alone.
  - Copy of the shipped `rootfs/usr/local/bin/privacyidea_healthcheck.sh` run against local loopback fixtures: a 200 listener that answers only `/healthz/readyz` (any other path is 404) on `GUNICORN_PORT` and through `GUNICORN_BIND`, an unreachable `http_proxy`/`HTTPS_PROXY`/`ALL_PROXY` bypassed, an unusable `TMPDIR` still probing, a non-200 answer and an unbound port failing with exit 1, and the Unix-socket, foreign-host, port `0`, oversized-port, empty-port and foreign-`GUNICORN_HOST` refusals issuing no request. The fixture records every requested path and the check asserts the success cases asked for exactly `/healthz/readyz` and that the refusal cases added no request. TLS selection stays the design's recorded observation because it reads `/etc/privacyidea`; the check refuses a runner that already carries those files rather than silently skipping the HTTP branch.
  - Verify: `shellcheck --severity=error` is clean and the check exits 0 with its assertion count; the CI `healthcheck-probe` job runs it on every pull request.
  - Scenario evidence: "The default HTTP listener", "GUNICORN_BIND overrides the port", "An unsupported listener is refused", "A proxy in the environment is ignored", "A container that does not serve readiness fails the probe", "A non-200 answer fails the probe" (`container-build`).

## 3. Documentation

- [x] 3.1 `README.md`: document the hardening an operator now gets.
  - In the run path and in "Container Lifecycle and API", state that `pi` runs with `cap_drop: ALL`, `no-new-privileges`, bounded `json-file` logs (10 MB × 5) and the `/usr/local/bin/privacyidea_healthcheck.sh` healthcheck visible in `docker compose ps`; that the probe follows `PI_SSLPORT`/`GUNICORN_PORT`/`GUNICORN_BIND` and refuses a listener it cannot mirror, in which case the operator supplies a matching probe; that a sidecar needing capabilities must justify its own reviewed exception and that the compose hardening check rejects `privileged: true` and `cap_add`; and that the published image carries the same `HEALTHCHECK`. State that a deployment builds the matching image before recreating services, because an older image has no probe executable, and that a TLS mount change needs a recreate so the listener and the probe's observed files agree. The "Provisioning and validation" check list gains `bash tests/test-compose-hardening.sh` and `bash tests/test-healthcheck-probe.sh` with the image prerequisite, and "five declared `checks:` entries" becomes seven.
  - Verify: every command quoted from the README runs as written at the applied head.

- [x] 3.2 `AGENTS.md`: keep the guide true.
  - Replace the working rule at `AGENTS.md:140` ("Do not add a HEALTHCHECK-motivated change alone … a healthcheck that does not exist") with the rule that now holds: the image declares a healthcheck that runs the shared probe, compose mirrors it, the probe follows the served listener, and all of them change together with `structure-tests.yaml`, the compose hardening check and its cases. Add `tests/test-compose-hardening.sh`, `tests/test-compose-hardening-cases.sh`, `tests/test-healthcheck-probe.sh`, `checks: compose-hardening` and `checks: healthcheck-probe` to the checks block with their prerequisites, add the files to the repository map (including `privacyidea_healthcheck.sh`), and correct the stale `Dockerfile:41` `curl` reference to `Dockerfile:61` wherever it recurs.
  - Verify: every file and line reference added or changed here points at the named content at the applied head.

- [x] 3.3 `docs/project-profile.md`: add the new gate to the table of commands and checks.
  - One row for `bash tests/test-compose-hardening.sh` with what it asserts (inventoried compose files' policy, and the image healthcheck compared with the rendered compose probe), one for `bash tests/test-compose-hardening-cases.sh` (its fail-closed cases) and one for `bash tests/test-healthcheck-probe.sh` (the probe against local listeners), with their sources (`.github/workflows/ci.yml`, `tests/`, `Dockerfile`, `rootfs/usr/local/bin/privacyidea_healthcheck.sh`, both compose files).
  - Verify: the rows' `file:line` references resolve at the applied head.

- [x] 3.4 `CLAUDE.md`: keep the Claude-specific guide true.
  - Its "Container Structure Tests", compose-secret and "CI/CD Workflow" sections list what CI runs; add the probe script and `curl` to the structure-test list, the compose hardening check (with its fail-closed cases) and the readiness probe check to the image-free check paragraphs, and the `Compose hardening contract` and `Readiness probe behaviour` jobs plus the per-architecture image step to the CI description.
  - Verify: the sections name only checks and jobs that exist at the applied head.

## Scenario evidence map

Every scenario in the three delta specs, with the task that carries its evidence.

| Scenario | Task |
| --- | --- |
| container-build: Image metadata declares the probe | 1.2, 2.1 |
| container-build: The probe runs as the runtime user | 1.1 |
| container-build: A container that never serves readiness | 1.2 |
| container-build: The probe executable is missing | 1.5 |
| container-build: The default HTTP listener | 1.1, 2.4 |
| container-build: TLS files select HTTPS on PI_SSLPORT | 1.1 |
| container-build: GUNICORN_BIND overrides the port | 1.1, 2.4 |
| container-build: An unsupported listener is refused | 1.1, 2.4 |
| container-build: A proxy in the environment is ignored | 1.1, 2.4 |
| container-build: A container that does not serve readiness fails the probe | 1.1, 2.4 |
| container-build: A non-200 answer fails the probe | 1.1, 2.4 |
| compose-deployment: The privacyIDEA development stack refuses escalation | 1.3 |
| compose-deployment: The documented example stack refuses escalation | 1.4 |
| compose-deployment: A service is added without the refusal or in privileged mode | 2.1 |
| compose-deployment: The privacyIDEA development stack drops every capability | 1.3 |
| compose-deployment: The documented example stack drops every capability | 1.4 |
| compose-deployment: A capability addition is rejected | 2.1 |
| compose-deployment: The named exceptions are the only services without a drop | 2.1 |
| compose-deployment: An unlisted service appears without a drop | 2.1 |
| compose-deployment: An exception may drop every capability with recorded evidence | 2.1 |
| compose-deployment: A new third-party service is not exempt by its image | 2.1 |
| compose-deployment: The privacyIDEA development stack bounds its logs | 1.3 |
| compose-deployment: The documented example stack bounds its logs | 1.4 |
| compose-deployment: A service loses one logging option | 2.1 |
| compose-deployment: The privacyIDEA development stack declares the probe | 1.3 |
| compose-deployment: The documented example stack declares the probe | 1.4 |
| compose-deployment: The compose probe matches the image probe | 2.1 |
| compose-deployment: An unclassified compose file is refused | 2.1 |
| compose-deployment: An inventory error is refused | 2.1 |
| compose-deployment: A render error is refused | 2.1 |
| compose-deployment: A missing expected service is refused | 2.1 |
| compose-deployment: A policy violation is refused | 2.1, 2.2 |
| compose-deployment: The compose contract holds | 2.1, 2.2 |
| release-pipeline: Pull request gates run | 2.3 |
| release-pipeline: Lint job holds only the permission it needs | 2.3 |
| release-pipeline: Fork pull request | 2.3 |
| release-pipeline: Compose hardening gates the pull request | 2.3 |
