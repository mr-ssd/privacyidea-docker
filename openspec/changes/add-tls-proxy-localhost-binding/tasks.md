# Tasks

`design.md` (written by the Solution Architect before this change is approved) settles the proxy's unprivileged container ports, the dedicated network and its fixed address, the certificate-source selection inside one Caddyfile, `caddy.env` handling when the file is absent, the Caddy release to pin and rollback. These tasks implement those decisions and do not re-decide them; where the design fixes a value, the task names it here once the design lands.

Apply the declared `checks:` entries in `openspec/config.yaml` in order and record each `name`, command, exit code and result in the pull request. No entry is added or edited: the exposure assertions ride the existing `compose-hardening` check, so the render-only CI job and its cases step pick them up unchanged, and `make build IMAGE=privacyidea IMAGE_TAG=test` runs before the two image-dependent checks as it already does.

Three observations must land before this change is approved (`proposal.md`, "Design and probes before the gate"): P1 compose render, P2 the proxy under the service policy, P3 the operator setting command. A task whose verification rests on running behaviour carries `Observed:` only after that probe has run; until then it reads `pending probe` and the task is not approved.

## 1. Loopback binding

- [ ] 1.1 `docker-compose.yml`: publish `pi` on loopback only and make the base URL operator-settable.
  - `pi.ports` becomes `- '127.0.0.1:8080:8080'`; nothing else about `pi`'s build, secrets, environment, `depends_on`, `cap_drop`, `security_opt`, logging or healthcheck changes. `PI_BASE_URL=http://localhost:8080` becomes `PI_BASE_URL=${PI_BASE_URL:-http://localhost:8080}`.
  - Verify: `docker compose --env-file /dev/null -f docker-compose.yml config --format json` renders `services.pi.ports` with exactly one entry — `host_ip` `127.0.0.1`, `published` `8080`, `target` `8080` — and `services.pi.environment.PI_BASE_URL` `http://localhost:8080`. With `PI_BASE_URL=https://pi.example.com` exported, the rendered value is that URL unchanged. `bash tests/test-compose-secrets.sh` still exits 0 (it reads the same render).
  - Observed: pending probe P1 (render facts settled in the handoff comment).
  - Scenario evidence: "The development stack publishes privacyIDEA on loopback" (`compose-deployment`); "The default stack keeps the loopback base URL", "A TLS deployment sets the public URL" (`compose-deployment`).

- [ ] 1.2 `example/docker-compose-posgresql.yml`: the same two edits for `privacyidea`, so both operator-facing stacks follow the rule.
  - `privacyidea.ports` becomes `- '127.0.0.1:8080:8080'`; `PI_BASE_URL` becomes `${PI_BASE_URL:-http://localhost:8080}`. `postgresql` is untouched.
  - Verify: `docker compose --env-file /dev/null -f example/docker-compose-posgresql.yml config --format json` renders one port entry with `host_ip` `127.0.0.1` and `published` `8080`, and the default base URL.
  - Observed: pending probe P1.
  - Scenario evidence: "The documented example publishes privacyIDEA on loopback", "The default stack keeps the loopback base URL" (`compose-deployment`).

- [ ] 1.3 `README.md`: document the localhost-only default, the override escape and the base URL.
  - In "Running" and "Configuration": state that `make run` serves only `http://localhost:8080`, that no interface serves plain HTTP, and that the login URL is unchanged on the host. State `PI_BASE_URL` and that a TLS deployment sets it to the public URL. Show the `compose.override.yaml` pattern with `ports: !override` publishing `8080:8080` as the one deliberate way to accept plain HTTP on the network, say it is the operator's own untracked file, and say what it re-exposes.
  - Verify: the three statements are present and match 1.1/1.2's rendered defaults; `grep -n 'compose.override.yaml' README.md` and `grep -n 'PI_BASE_URL' README.md` show the new passages; no passage still describes `pi` as publishing `8080` on every interface.
  - Scenario evidence: "The documented override is the only broad publish", "A TLS deployment sets the public URL" (`compose-deployment`).

## 2. Optional TLS profile

- [ ] 2.1 `docker-compose.yml`: add the profile-gated proxy, its network and its volumes.
  - `caddy` under `profiles: ["tls"]` with: the digest-pinned image the design names; `env_file` for `caddy.env` in the form probe P1 shows keeps an unprofiled render green; the `Caddyfile` mounted read-only at `/etc/caddy/Caddyfile`; one fixed `ipv4_address` on the dedicated network; published host ports 80 and 443 mapped to the unprivileged container ports the design fixes; `depends_on: pi: {condition: service_healthy}`; `security_opt: ["no-new-privileges:true"]`; `cap_drop: ["ALL"]`; no `cap_add`; the bounded `json-file` logging block; named volumes for Caddy's data and config. Add the network with a fixed `ipam` range plus the two named volumes at the top level; `pi` joins that network and keeps its existing one.
  - Verify: `docker compose --env-file /dev/null -f docker-compose.yml config --format json` renders no `caddy` and no TLS port; with `--profile tls` it renders `caddy` with exactly two published ports (80 and 443) and the fixed address; with `--profile '*'` the same service declares `cap_drop: ["ALL"]`, `security_opt`, no `cap_add` and the logging block; `bash tests/test-compose-hardening.sh --no-image` exits 0 with the new exposure assertions from 3.1 in place.
  - Observed: pending probe P1 (profile resolution and `env_file` handling) and P2 (listeners under `cap_drop: ALL`).
  - Scenario evidence: "The default stack omits the proxy", "The tls profile renders the proxy", "The proxy reaches privacyIDEA over the compose network", "Every profile is rendered and the proxy keeps the service policy", "The proxy binds no privileged container port" (`compose-deployment`); "The proxy address is fixed and documented" (`compose-deployment`).

- [ ] 2.2 `Caddyfile` (new): the proxy's site configuration.
  - Global options with the unprivileged HTTP and HTTPS listener ports the design fixes (Caddy's documented `http_port` and `https_port`, so a host `80:8080`/`443:8443` publish reaches them); one site for the operator's site name from `caddy.env`; the certificate source selected by `caddy.env` (public ACME or local CA); `reverse_proxy` to `pi:8080`; no secret value and no admin API exposure beyond the image default.
  - Verify: the design's P2 probe is repeated at this head and recorded here — the pinned image starts with `--cap-drop ALL --security-opt no-new-privileges:true`, binds both listeners, answers TLS with a local-CA certificate, and returns the upstream's response through `reverse_proxy`; `caddy adapt` on the committed file exits 0.
  - Observed: pending probe P2.
  - Scenario evidence: "The tls profile renders the proxy", "Operator values carry no secret", "The certificate source is an operator choice", "The proxy binds no privileged container port", "The proxy reaches privacyIDEA over the compose network" (`compose-deployment`).

- [ ] 2.3 `caddy.env.example` (new): the operator values with no secret.
  - The site name, the ACME account address, the certificate-source selection and the optional staging-CA switch, as documented comments plus empty or example values; no credential, private key or token. State in a comment that the operator copies it to `caddy.env`, which is git-ignored.
  - Verify: the file holds no value that looks like a credential, key or token; `git check-ignore -v caddy.env` names the existing `*.env` rule and `git check-ignore -v caddy.env.example` reports nothing; a render with a `caddy.env` copied from it and one with the file absent both exit 0 (P1).
  - Observed: pending probe P1.
  - Scenario evidence: "Operator values carry no secret" (`compose-deployment`).

- [ ] 2.4 `README.md`: the `tls` profile quick start and the operator step.
  - A short TLS section: `COMPOSE_PROFILES=tls` (or `--profile tls`) plus `caddy.env`; the public-ACME path for a resolvable site and the local-CA path for an internal one, including that the local CA's root must be distributed to clients; `PI_BASE_URL` set to the public URL; the published 80/443 ports and that `pi` stays on loopback. Then privacyIDEA's `Override Authorization Clients`: the proxy's fixed address, where to set it, the procedure the P3 probe confirms, and the symptom until it is set (client-IP policies and the audit log record the proxy). State that the stack applies nothing automatically and that stopping the profile needs no reversal.
  - Verify: the section names the profile, `caddy.env`, both certificate sources and the fixed address exactly as 2.1/2.2 define them; the documented procedure is the one P3 observed; `grep -n 'Override Authorization Clients' README.md` and `grep -n 'COMPOSE_PROFILES' README.md` show the new passages.
  - Observed: pending probe P3.
  - Scenario evidence: "The certificate source is an operator choice", "The proxy address is fixed and documented", "The unset state is documented rather than hidden" (`compose-deployment`).

## 3. Evidence

- [ ] 3.1 `tests/test-compose-hardening.sh`: add the exposure assertions and their diagnostics.
  - After the existing per-service loops: fail when a rendered required file publishes the privacyIDEA service's plain-HTTP container port on a `host_ip` other than `127.0.0.1` (an absent `host_ip` counts as every interface, so it fails too), naming the file, the service and the published address; and fail when the proxy rendered under `--profile '*'` publishes a host port other than 80 and 443, naming the file, the service and the port. Keep the script's existing rules: `--no-image` runs the render half, output names the offender and never a rendered value, and the exit status stays fail-closed. It must not require the `Caddyfile` or a `caddy.env` to exist, because the cases harness stages only the two compose files.
  - Verify: `bash tests/test-compose-hardening.sh --no-image` exits 0 on this head; a copy of `docker-compose.yml` with `pi.ports` set to `8080:8080` makes it exit non-zero naming the file, `pi` and the address; a copy with the proxy's 443 publish replaced by `8443:8443` makes it exit non-zero naming the port rule; the count line reports only passes. `bash tests/test-compose-hardening.sh` with the image built exits 0 as before.
  - Scenario evidence: "A broad privacyIDEA publish is refused", "A proxy port outside its client-facing pair is refused", "The exposure contract holds", "A render error is refused", "A missing expected service is refused", "A policy violation is refused", "The compose contract holds" (`compose-deployment`).

- [ ] 3.2 `tests/test-compose-hardening-cases.sh`: add one fail-closed case per new assertion.
  - Cases: a broad `privacyIDEA` publish in `docker-compose.yml`; the same in `example/docker-compose-posgresql.yml`; a proxy host port outside 80/443; a proxy that loses its 80/443 pair (no publish at all). Each mutates a scratch copy of the two compose files the harness already stages and requires the exact diagnostic; the baseline case keeps exiting 0 so a check that refuses everything cannot pass. Expect the case count in the suite's own summary to grow by the number added.
  - Verify: `bash tests/test-compose-hardening-cases.sh` exits 0 and its assertion count includes the new cases; removing any one new assertion from 3.1 makes its case fail.
  - Scenario evidence: "A broad privacyIDEA publish is refused", "A proxy port outside its client-facing pair is refused" (`compose-deployment`).

## 4. Restated facts

- [ ] 4.1 `AGENTS.md`: update the compose facts and the check description.
  - The stack line (`AGENTS.md:63`) states `pi` publishes loopback-only `8080`, names the optional `tls` profile and its `caddy` service, and lists the proxy's 80/443 publish and fixed address; the check description gains the exposure assertions.
  - Verify: `grep -n '8080' AGENTS.md` no longer describes `pi` as publishing on every interface; every port and service named matches 1.1/2.1's render.
  - Scenario evidence: "A restatement still exposes privacyIDEA", "The check's scope is restated" (`compose-deployment`).

- [ ] 4.2 `CLAUDE.md`: the same two corrections where it restates the compose facts and the hardening check's scope (`CLAUDE.md:21`, `:77`).
  - Verify: the compose description and the check description match 1.1/2.1 and 3.1; no passage claims `pi` serves on every interface.
  - Scenario evidence: "A restatement still exposes privacyIDEA", "The check's scope is restated" (`compose-deployment`).

- [ ] 4.3 `docs/project-profile.md`: the deployment rows and the CI-gate table.
  - The runtime/configuration and environments sections state the loopback publish and the optional profile; the CI gate table's `compose-hardening` row states the exposure assertions; the profile's verified-commit line stays truthful (no claim that the work landed at the commit it names).
  - Verify: the rows match 1.1/2.1/3.1 and the file names no port or service the render does not have.
  - Scenario evidence: "A restatement still exposes privacyIDEA", "The check's scope is restated" (`compose-deployment`).

## Workflow follow-up

- After the maintainer accepts at In Review, archive this change in the same pull request and re-run `bash tools/openspec/run.sh validate --all --strict` and `bash tools/openspec/run.sh validate --archived`.
- The repository declares no `post_merge:` step, so the close-out is merge confirmation.
