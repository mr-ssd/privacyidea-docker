# Tasks

## 1. Compose dependency and probe contract

- [ ] 1.1 Reconcile `docker-compose.yml` with the scheduler delta. Keep both required `service_healthy` dependencies from the prototype and the existing opt-in profile, shared state, disabled cron probe and two-minute stop grace. Verify the rendered scheduler and proxy dependency edges with the declared `compose-secrets` and Compose hardening checks.
- [ ] 1.2 Retain the focused assertions in `tests/test-compose-secrets.sh` for both healthy dependencies and the scheduler's retained settings. Quote the relevant render checks. Mika's runtime matrix in section 3 supplies evidence for actual container ordering.
- [ ] 1.3 Update the header in `rootfs/usr/local/bin/privacyidea_healthcheck.sh` to describe web readiness reporting and Compose's use of it to order dependents. Confirm the diff is comment-only and run `healthcheck-probe` and `compose-hardening-image` to verify listener behavior and matching Compose/image probe metadata.
- [ ] 1.4 Run the declared `pi-cron` check and quote the standalone preflight refusal and graceful drain evidence, together with the rendered two-minute Compose stop grace. Verify round 1 passed the standalone suite on the prototype, including incomplete bootstrap, unavailable database, missing schema, graceful drain and grace expiry.

## 2. Operator startup and recovery

- [ ] 2.1 Update the README scheduler and readiness sections. The local build and cron startup steps must agree on the image tag. Document reusing the same Compose context when waiting for a progressing bootstrap to become healthy and retrying with `up`. For failure diagnosis, show web logs for initialization errors and Docker health state with probe output, including how to find the web container ID when it has exited. Review these examples against **Slow initialization can be retried** and **Failed initialization holds the scheduler**.
- [ ] 2.2 In a clean candidate checkout with disposable project data and no preconfigured image override or reliance on a pre-existing application tag, run the README build, secrets and scheduler startup steps exactly as documented. Record the commands, versions, image identity selected by both services, healthy dependencies and cron start. Proposal feasibility check: `make -n build` printed `docker build -t mr-ssd/privacyidea:dev .`, and rendering with `PRIVACYIDEA_IMAGE=mr-ssd/privacyidea:dev` selected that tag for web and cron and returned both required healthy edges. The corrected README sequence still needs a clean-checkout runtime run.

## 3. Compose runtime evidence

Mika's feasibility attachment `smit137-live.py` (attachment `01a28f78-c1e4-7533-92e5-2287117c0ec1`, decision `01a28f78-d1fe-773e-8b9f-e741f15a23f3`) ran on prototype `5022d37b42eb4912915c9952f4aa465dbfaf81fe`. The reproducer runs as `python3 smit137-live.py` beside the `privacyidea-docker` checkout, with Docker Compose, Python 3, OpenSSL, Make, and local `privacyidea-smit135:test` and `mariadb:10.11` images. It generates disposable project names, secrets, volumes and test TLS material. For Apply, use candidate-built app images and record the exact command or reproducible fixture adaptation, versions, candidate SHA, image IDs, relevant state or log excerpts and cleanup. Keep generated secrets and TLS keys out of the evidence.

- [ ] 3.1 Repeat cold HTTP startup and warm stop/up with volumes retained. Show both dependencies healthy before cron starts, successful cron preflight, a clean scheduler stop and a fresh scheduler start on the warm run. Mika observed `PASS http` and `PASS warm stop/up`.
- [ ] 3.2 Repeat the delayed-hook and failed-hook startup cases. Record cron held while web is starting, startup proceeding after web becomes healthy, and cron still stopped when web exits before readiness. Capture Compose's dependency result and the web logs and Docker health state that distinguish these cases. Mika observed `PASS slow` (12-second hook, web `starting`, cron unstarted) and `PASS failed` (web exit 42, cron unstarted). The fixed-delay probe establishes waiting during progress. The README also needs to cover the operator retry if Compose has already returned.
- [ ] 3.3 Exercise HTTP and native TLS on default and custom binds. In each case record the probe's effective readiness URL, healthy web state and scheduler start after readiness. Mika observed `PASS http`, `PASS http-moved`, `PASS tls` and `PASS tls-moved` on ports 8080, 18080, 8443 and 18443 respectively.

## 4. Candidate evidence record

- [ ] 4.1 On the handed-off candidate head, run the checks in declaration order from `openspec/config.yaml` with the declared prerequisites and record the command, exit status and scenario evidence. Report `structure` (`make test-structure`) separately from PR CI. On the prototype, the local command reported `[FAIL] test-structure requires container-structure-test on PATH`. Report any unrun check with its exact blocker. Record the PR CI result for the same head separately.

## Workflow follow-up

- DevOps review covers the healthy dependency edges, the existing proxy edge, and recovery behavior when a Compose startup attempt returns before web becomes ready. Review trigger confirmation and dispatch follow the Proposal and Verify gates.
