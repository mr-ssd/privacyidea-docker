# Tasks

## 1. Compose dependency and probe contract

- [x] 1.1 Reconcile `docker-compose.yml` with the scheduler delta. Keep both required `service_healthy` dependencies from the prototype and the existing opt-in profile, shared state, disabled cron probe and two-minute stop grace. Verify the rendered scheduler edges with the declared `compose-secrets` check. Separately verify the optional proxy edge on the candidate by running the render assertion below.

  On the proposal head, the command exited 0 and returned `{"condition":"service_healthy","required":true}`.

  ```sh
  docker compose --profile tls --profile cron config --format json |
    jq -e '.services.caddy.depends_on.pi | select(.condition == "service_healthy")'
  ```
- [x] 1.2 Retain the focused assertions in `tests/test-compose-secrets.sh` for both healthy dependencies and the scheduler's retained settings. Quote the relevant render checks. Mika's runtime matrix in section 3 supplies evidence for actual container ordering.
- [x] 1.3 Update the header in `rootfs/usr/local/bin/privacyidea_healthcheck.sh` to describe web readiness reporting and Compose's use of it to order dependents. Confirm the diff is comment-only and run `healthcheck-probe` and `compose-hardening-image` to verify listener behavior and matching Compose/image probe metadata.
- [x] 1.4 Run the declared `pi-cron` check and quote the standalone preflight refusal and graceful drain evidence, together with the rendered two-minute Compose stop grace. Verify round 1 passed the standalone suite on the prototype, including incomplete bootstrap, unavailable database, missing schema, graceful drain and grace expiry.

## 2. Operator startup and recovery

- [x] 2.1 Update the README scheduler and readiness sections. The local build and cron startup steps must agree on the image tag. When `up` reports an unhealthy dependency while initialization is still progressing, document checking web health, waiting until it reports healthy, then rerunning the same command in the same Compose context. Task 3.4 supplies the observed retry path. For failure diagnosis, show web logs for initialization errors and Docker health state with probe output, including how to find the web container ID when it has exited. Review these examples against **Slow initialization can be retried** and **Failed initialization holds the scheduler**.
- [x] 2.2 Repeat the exact README build, secrets and scheduler startup sequence in a clean candidate checkout with disposable project data, no preconfigured image override and no reliance on a previously built application tag. Record the commands, versions, image identities, dependency health and cron start. If published ports are already occupied, record any disposable host-port-only override.

  **Prototype observation.** The Developer ran the following from a clean checkout at `5022d37b42eb4912915c9952f4aa465dbfaf81fe` with Docker 29.9.1, Compose v5.6.0 and GNU Make 4.4.1. See issue comment `01a28f95-d726-7e4f-be76-74f32cb17d03`.

  ```sh
  make build
  make secrets
  PI_CRON_AUDIT_ROTATE=false PRIVACYIDEA_IMAGE=mr-ssd/privacyidea:dev docker compose --profile cron up -d --no-build pi-cron
  ```

  The build and secret generation exited 0. Without an override, `up` exited 1 with `listen tcp4 127.0.0.1:8080: bind: address already in use`. The Developer added only these host-port mappings in a disposable `compose.override.yaml` and reran the same invocation in project `smit137-probe1`.

  ```yaml
  services:
    pi:
      ports: !override
        - '127.0.0.1:38949:8080'
    pi-db:
      ports: !override
        - '127.0.0.1:57199:3306'
  ```

  The retry exited 0 in 35s. Compose printed `pi-db-1 Healthy` and `pi-1 Healthy` before `pi-cron-1 Started`. Both web and cron ran `mr-ssd/privacyidea:dev` with image ID `sha256:5d4a8bd7967a1fee8e0fa044aaa19eb6528656c91f2d139f0f9a035878374e0d`. The healthy DB ran `mariadb:10.11` with image ID `sha256:c337adf7a93246ddfda55015e45c8c7a0c7cb04674e4fcde7f8c471dd4f1cf71`. Web health logged `exit=0 out=[healthcheck] http://127.0.0.1:8080/healthz/readyz is ready`. Cron reported `started=2026-12-19T18:28:59.466359467Z` and logged `[pi-cron] start timezone=UTC`. Dropping `--no-build` also exited 0 using the existing image from `make build`. The Developer ran `docker compose --profile cron down -v --timeout 5` (exit 0), removed the local app tag and deleted the disposable checkout.

## 3. Compose runtime evidence

Mika's feasibility attachment `smit137-live.py` (attachment `01a28f78-c1e4-7533-92e5-2287117c0ec1`, decision `01a28f78-d1fe-773e-8b9f-e741f15a23f3`) ran on prototype `5022d37b42eb4912915c9952f4aa465dbfaf81fe`. The reproducer runs as `python3 smit137-live.py` beside the `privacyidea-docker` checkout, with Docker Compose, Python 3, OpenSSL, Make, and local `privacyidea-smit135:test` and `mariadb:10.11` images. It generates disposable project names, secrets, volumes and test TLS material. For Apply, use candidate-built app images and record the exact command or reproducible fixture adaptation, versions, candidate SHA, image IDs, relevant state or log excerpts and cleanup. Keep generated secrets and TLS keys out of the evidence.

- [x] 3.1 Repeat cold HTTP startup and warm stop/up with volumes retained. Show both dependencies healthy before cron starts, successful cron preflight, a clean scheduler stop and a fresh scheduler start on the warm run. Mika observed `PASS http` and `PASS warm stop/up`.
- [x] 3.2 Repeat the delayed-hook and failed-hook startup cases. Record cron held while web is starting, startup proceeding after web becomes healthy, and cron still stopped when web exits before readiness. Capture Compose's dependency result and the web logs and Docker health state that distinguish these cases. Mika observed `PASS slow` (12-second hook, web `starting`, cron unstarted) and `PASS failed` (web exit 42, cron unstarted). Task 3.4 covers the attempt that returns before web becomes healthy.
- [x] 3.3 Exercise HTTP and native TLS on default and custom binds. In each case record the probe's effective readiness URL, healthy web state and scheduler start after readiness. Mika observed `PASS http`, `PASS http-moved`, `PASS tls` and `PASS tls-moved` on ports 8080, 18080, 8443 and 18443 respectively.

- [x] 3.4 Repeat the exhausted-health-budget retry with a disposable project. Keep the shipped health timings, hold the readiness probe failing until Compose returns an unhealthy dependency error, confirm cron is unstarted, allow the next probe to succeed, then rerun the same README start command. Record the dependency error, held cron state, healthy web state before retry, cron start after retry and cleanup.

  **Prototype observation.** The Developer used the same app image and tool versions as task 2.2, a fresh clone and project `smit137-probe2`, and ran `make secrets` (exit 0). The disposable override remapped host ports and replaced the probe command. Rendered timing stayed at interval 30s, timeout 5s, retries 3 and start period 30s.

  ```yaml
  services:
    pi:
      ports: !override
        - '127.0.0.1:60375:8080'
      healthcheck:
        test: ["CMD-SHELL", "test -f /tmp/allow-health"]
    pi-db:
      ports: !override
        - '127.0.0.1:50731:3306'
  ```

  The Developer ran the same `up` invocation as task 2.2. Web initialized and served HTTP while the marker remained absent. Compose exited 1 after 102s with `dependency failed to start: container smit137-probe2-pi-1 is unhealthy`. The DB was healthy, web showed `health=unhealthy failing=3`, and cron stayed `Created` with `started=0001-01-01T00:00:00Z` and empty logs.

  `docker exec smit137-probe2-pi-1 touch /tmp/allow-health` exited 0. Polling `docker inspect -f '{{.State.Health.Status}}' smit137-probe2-pi-1` showed web healthy at about 20s while cron remained `Created`. Repeating the exact same `up` invocation exited 0 after 1s with both dependencies healthy and `pi-cron-1 Started`. Cron reported `started=2026-12-19T18:32:22.616438496Z` and logged `[pi-cron] start timezone=UTC`. Cleanup with `docker compose --profile cron down -v --timeout 5` exited 0 and removed the disposable project's containers, volumes and networks. The Developer removed the local app tag and deleted the disposable checkout.

## 4. Candidate evidence record

- [x] 4.1 On the handed-off candidate head, run the checks in declaration order from `openspec/config.yaml` with the declared prerequisites and record the command, exit status and scenario evidence. Report `structure` (`make test-structure`) separately from PR CI. On the prototype, the local command reported `[FAIL] test-structure requires container-structure-test on PATH`. Report any unrun check with its exact blocker. Record the PR CI result for the same head separately.

## Workflow follow-up

- DevOps review covers the healthy dependency edges, the existing proxy edge, and recovery behavior when a Compose startup attempt returns before web becomes ready. Review trigger confirmation and dispatch follow the Proposal and Verify gates.
