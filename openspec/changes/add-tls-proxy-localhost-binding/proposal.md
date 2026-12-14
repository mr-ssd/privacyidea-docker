# Proposal

## Why

`docker-compose.yml` publishes the privacyIDEA service as `8080:8080` on every host interface (`docker-compose.yml:34-35`), and privacyIDEA serves plain HTTP on that port. A stack started from the documented `make run` therefore sends the admin password, tokens, OTPs and audit traffic across the network in the clear, and the repository ships no TLS-terminating proxy an operator can put in front of it. The image already supports HTTPS on `PI_SSLPORT` with a mounted `server.key`/`server.crt`, but that is the image's own listener: it does not give a deployment one public front door with an operator-managed certificate.

The gap is invisible to the repository's evidence. The compose secret contract asserts loopback publishing for the three database services only (`tests/test-compose-secrets.sh:253-263`), and the compose hardening contract asserts escalation, capability, logging and readiness per service (`tests/test-compose-hardening.sh`), so nothing fails when `pi` is exposed on `0.0.0.0` again.

## What Changes

- `docker-compose.yml`: `pi` publishes `127.0.0.1:8080` only, and its base URL becomes an operator-settable value (`PI_BASE_URL=${PI_BASE_URL:-http://localhost:8080}`) so a TLS deployment's token enrol and password-reset links point at the public URL instead of loopback.
- `docker-compose.yml`: an optional `caddy` service gated by the `tls` compose profile (`COMPOSE_PROFILES=tls`). It runs a digest-pinned Caddy image, reads its site configuration from a tracked `Caddyfile` and its operator values from `caddy.env`, publishes host ports 80 and 443, listens on unprivileged container ports so it needs no capability, reaches `pi` over a dedicated compose network at a fixed address, and keeps the repository's service policy (`no-new-privileges`, `cap_drop: ["ALL"]`, no `cap_add`, bounded `json-file` logs).
- `Caddyfile` (new): the proxy's HTTP and HTTPS listener ports, the site address, the certificate source, and the upstream `pi:8080`.
- `caddy.env.example` (new): the operator values the proxy reads — site name, ACME account address and certificate-source selection — with no credential, key or token; `caddy.env` itself stays untracked (`*.env` is already ignored).
- `example/docker-compose-posgresql.yml`: the documented example stack publishes `privacyidea` on `127.0.0.1:8080` and takes `PI_BASE_URL` from the environment, so the rule holds for both operator-facing stacks.
- `tests/test-compose-hardening.sh`: the declared `compose-hardening` check gains exposure assertions — the privacyIDEA plain-HTTP port is published on loopback only, and the TLS profile's proxy publishes host ports 80 and 443 only — with fail-closed diagnostics that name the file, the service and the rule. No `checks:` entry is added, so `release-pipeline` is unchanged.
- `tests/test-compose-hardening-cases.sh`: fail-closed cases for each new assertion (a broad privacyIDEA publish in either stack, a proxy port outside its client-facing pair, a proxy that loses its profile gate).
- `README.md`: the localhost-only default, the `tls` profile quick start, the `caddy.env` contract and the two certificate sources, the `compose.override.yaml` pattern that is the one way to publish plain HTTP on the network, the `Override Authorization Clients` operator step with the fixed proxy address and what an unset deployment sees, and `PI_BASE_URL`.
- `AGENTS.md`, `CLAUDE.md`, `docs/project-profile.md`: the restated compose facts (service set, published ports, what the compose hardening check enforces) and the new profile.
- `design.md`: the Solution Architect's short record of the ports-under-`cap_drop` mechanism, the network and fixed address, the certificate-source selection, `caddy.env` handling when the file is absent, the alternatives rejected and rollback.

**Out of scope, with reasons.**

- Any `rootfs/` or `Dockerfile` change: the issue scopes this to the deployment topology, and the image already provides `PI_SSLPORT` for direct HTTPS. `Override Authorization Clients` is privacyIDEA application state, so applying it from inside the image would be a new startup behaviour and a re-size question, not part of this change (triage F1).
- Bind-mounting certificates into `pi` (`server.key`/`server.crt`): that is the image's own TLS listener, which this change leaves as documented; this change adds the proxy in front of the plain-HTTP listener.
- The WordPress service's `8081:80` publish: the same class of exposure, but the issue scopes the `pi` service, and folding `wp` in would widen the spec delta and the check's scope (triage F5).
- The three database services: `pi-db` and `wp-db` already publish `127.0.0.1:3306`/`:3307` (`docker-compose.yml:4-5`, `:66-67`), and the example's `postgresql` already publishes `127.0.0.1:5432`.
- Kubernetes, Ansible or other orchestration manifests: none exist in this repository.
- A new `checks:` entry or a `release-pipeline` delta (triage F4), an operator-window read-back, and any `post_merge:` step: none is needed for a compose-only change with no unattended follow-up.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `compose-deployment`: adds the loopback-only privacyIDEA publish and the documented override escape, the optional `tls` profile with its proxy contract, the `Override Authorization Clients` operator step and its unset behaviour, the operator-settable public base URL, the requirement that restated deployment facts stay in step, and extends the declared compose hardening check's scope with the exposure assertions.

## Impact

**User-visible impact.** `make run` still works and still logs in at `http://localhost:8080`, but that port is now reachable only from the host: a browser on another machine can no longer load the login page, and nothing is served in the clear on a network interface. Remote access becomes an explicit choice — start the `tls` profile with `COMPOSE_PROFILES=tls` and a `caddy.env`, and the proxy terminates TLS on 443 (redirecting 80) in front of the loopback-bound `pi`; or accept the risk deliberately with an untracked `compose.override.yaml`. A TLS deployment also needs `PI_BASE_URL` set to the public URL, or its reset and enrol links point at loopback. Until the operator sets privacyIDEA's `Override Authorization Clients` to the proxy's fixed address, client-IP-based policies and the audit log record the proxy instead of the client; the stack applies nothing by itself, so disabling the profile needs no reversal. `wp` and the databases keep their current exposure.

**Changed files.** `docker-compose.yml`, `example/docker-compose-posgresql.yml`, `Caddyfile` (new), `caddy.env.example` (new), `tests/test-compose-hardening.sh`, `tests/test-compose-hardening-cases.sh`, `README.md`, `AGENTS.md`, `CLAUDE.md`, `docs/project-profile.md`, and this change's `design.md`.

**Affected paths.** Every path that reads or restates the rule being changed:

| Path | Covered by | Note |
| --- | --- | --- |
| `docker-compose.yml` | R1 scenario 1, R2 scenarios 1–5, R3 scenario 3, R4 scenario 1 | the stack itself |
| `example/docker-compose-posgresql.yml` | R1 scenario 2, R4 scenario 1 | second operator-facing stack |
| `Caddyfile` (new) | R2 scenarios 2–5, R3 scenario 1 | proxy site configuration |
| `caddy.env.example` (new) | R2 scenario 6 | operator values, no secret |
| `tests/test-compose-hardening.sh` | modified check requirement, scenarios 4–6 | enforces the exposure rules |
| `tests/test-compose-hardening-cases.sh` | modified check requirement, scenarios 4–5 | fail-closed cases |
| `README.md` | R1 scenario 3, R2 scenario 7, R3 scenarios 1–2, R4, R5 | operator documentation |
| `AGENTS.md` | R5 | restates the compose service set and ports (`AGENTS.md:63`) |
| `CLAUDE.md` | R5 | restates the compose facts and the hardening check's scope (`CLAUDE.md:77`) |
| `docs/project-profile.md` | R5 | restates the stacks, ports and the check inventory |
| `.gitignore` | excluded | `*.env` already ignores `caddy.env`; no new pattern is needed |
| `tests/test-compose-secrets.sh` | excluded | renders `docker-compose.yml` without a profile, so the profile-gated `caddy` is absent from the model it inspects; this change adds no secret, secret grant or `*_FILE` variable |
| `tests/test-healthcheck-probe.sh` | excluded | exercises the image probe against local listeners; the image and the probe are untouched |
| `docker-compose-test.yml` | excluded | CI fixture with no published ports and no profile; builds the same untouched image |
| `.github/workflows/ci.yml` | excluded | the render-only compose hardening job and its cases step already run the check this change extends; no job, trigger or step changes |
| `openspec/config.yaml` | excluded | no `checks:` or `post_merge:` entry is added or edited |
| `Makefile` | excluded | `make run` still runs `docker compose up --no-build pi`; only the published host address changes, and `make secrets` is untouched |
| `structure-tests.yaml` | excluded | image-only assertions; no image change |
| `rootfs/**`, `Dockerfile` | excluded | deliberately untouched: the image keeps its current listener contract and this change adds no startup behaviour |

**Risks.**

- A hardcoded compose network subnet can collide with an address range on the operator's host or LAN, and `docker compose up` fails closed rather than picking another range. The design names an uncommon private range and the documentation states the override for an operator whose environment uses it.
- The proxy's container ports must stay unprivileged, because the hardening policy drops every capability from every service. A future edit that moves the listeners to 80/443 inside the container would fail at start with a permission error; the requirement states the unprivileged mapping and the check asserts the published pair.
- `caddy.env` is untracked, so a fresh checkout has no such file. If Compose refuses to render a service whose `env_file` is absent even when its profile is disabled, the repository's own render-only checks break; the proposal's probe P1 settles which `env_file` form keeps the unprofiled render green before the gate.
- The `tls` profile is opt-in, so an operator who upgrades without reading the documentation gets a `pi` that is no longer reachable from another machine. That is the intended fail-closed default, and the README's running section states it; an operator who needs the old behaviour uses the documented override.
- Removing exposure from `pi` does not remove it from `wp`, so a host with both stacks still serves the WordPress site in the clear. That is out of scope by the issue's wording and recorded for a follow-up.
- `Override Authorization Clients` stays an operator step, so a deployment can run with client-IP policies evaluating the proxy's address. The documentation states the symptom; nothing silently trusts a caller, and no bootstrap hook or image change is introduced.

**Rollback.** The change is compose, proxy configuration, tests and documentation; it moves no data and changes no image. Revert the pull request and recreate the affected services: `docker compose --profile tls down` removes the proxy and its two named volumes without touching `pi_db_data` or `wp_db_data`, and `docker compose up -d pi` restores the previous publish. An operator who applied `Override Authorization Clients` reverses it in privacyIDEA after the proxy is gone, so no client-IP policy is left trusting an address that no longer proxies. `secrets/` remains unchanged, so no credential is regenerated by a rollback.

**Security surface.** The Security trigger fires: the change alters network exposure of a credential-bearing service, terminates TLS, and adds an external image plus a configuration/env surface. It adds no secret and commits none; `caddy.env` carries the site name, the ACME account address and the certificate-source selection only. The DevOps trigger fires: Compose topology, the TLS runtime, and the deployment documentation change; CI wiring is untouched.

## Triage findings

Each finding from the Coordinator's triage comment is answered here; the numbering follows that comment.

**F1 — `Override Authorization Clients` mechanism. Resolved (documented operator step).** The setting is privacyIDEA application state, not an environment variable or a compose field, so the smallest mechanism that satisfies the requirement is the deployment documentation: the operator sets it in privacyIDEA to the proxy's fixed address, and the stack sets nothing. A bundled hook under `rootfs/` would be an image startup behaviour and a re-size question, so it is deliberately not taken here. The mechanism fails closed: unset means privacyIDEA attributes a proxied request to the proxy, which under-attributes rather than granting anything, and turning the profile off needs no reversal. The exact operator procedure is confirmed against the installed privacyIDEA version by probe P3 before the gate rather than recalled, and the README task quotes the procedure the probe confirms.

**F2 — fixed proxy address. Resolved.** The `tls` profile gets a dedicated compose network with a fixed subnet and one fixed `caddy` address, and the documented `Override Authorization Clients` value is that address. Hardcoding a subnet and an address is acceptable for this repository's default stack, on one condition the design and the documentation carry: an operator whose host or LAN already uses the chosen range overrides it, because `docker compose up` refuses a colliding subnet instead of picking another. The exact range and address are design values, not requirement values.

**F3 — `pi` publishing under the `tls` profile. Resolved (normative: always loopback).** `pi` publishes `127.0.0.1:8080` in both modes. The proxy reaches `pi` over the compose network at `pi:8080`, never through a published port, so enabling `tls` does not widen `pi`'s exposure; the loopback publish stays for a local login on the host. `expose:` is not used, because a published loopback port is what the acceptance criterion asks for and what the check can assert.

**F4 — evidence for `docker compose config`. Resolved by extending the existing check.** The acceptance criterion becomes CI-enforced by adding the exposure assertions to the declared `compose-hardening` check and modifying that requirement in the `compose-deployment` delta, so no `checks:` entry, no `.github/workflows/ci.yml` change and no `release-pipeline` delta are needed. The alternative the triage named — a separate check plus a `checks:` entry and a `release-pipeline` delta — remains the maintainer's choice at the gate; this proposal's default is the extension, and the open question below records it.

**F5 — other published ports. Resolved in part, out of scope in part.** The premise is stale for the databases: `pi-db` publishes `127.0.0.1:3306` and `wp-db` `127.0.0.1:3307` at this base (`docker-compose.yml:4-5`, `:66-67`), and the example's `postgresql` publishes `127.0.0.1:5432`, so no database is exposed. `wp` still publishes `8081:80` on every interface; that is the same class of exposure but outside this issue's `pi` scope, and it is recorded for a follow-up rather than absorbed here. The new assertion is scoped to privacyIDEA's plain-HTTP port precisely so it does not depend on that follow-up, and the hardening check's escalation, capability and logging loops already cover `wp` unchanged.

**F6 — Caddy image and TLS input. Resolved.** The image is pinned by digest, with the digest resolved and recorded at Apply from the release the design names. `caddy.env` carries the site name, the ACME account address and the certificate-source selection only, plus the optional staging-CA switch; no credential, key or token is committed, and `caddy.env` itself stays untracked (`*.env` is already ignored) while `caddy.env.example` records the shape. Its Compose handling when the file is absent is settled by probe P1, because the repository's own render-only checks run without it.

**Waivers.** None recorded. The maintainer may waive any of the above in a comment, and the waiver is recorded in this section.

## Design and probes before the gate

**Design needed: yes, a short `design.md`.** The change touches deployment infrastructure and adds a service, and four decisions are mechanism rather than requirement: the proxy's unprivileged container ports under `cap_drop: ALL`, the dedicated network and its fixed address, how one Caddyfile selects a public ACME certificate or the local CA, and how the proxy renders when `caddy.env` is absent. The Solution Architect writes it before the gate; the Analyst then folds its values into tasks 2.1–2.3 and re-validates. Rollback is already stated here and the design restates it for the runtime change.

**Probe P1 — compose render, required before the gate.** Docker on the runner, a scratch directory, no repository change:

1. In a throwaway compose file, a profile-gated service declaring `env_file: [{path: ./caddy.env, required: false}]` with `caddy.env` absent: `docker compose --profile '*' config --format json` exits 0; without `--profile`, the service is absent and the render still exits 0.
2. The same service with an unconditional `env_file: ./caddy.env` and the file absent: `docker compose config` (no profile) — record whether it exits 0 or refuses, which decides whether `required: false` is mandatory.
3. `ports: ['127.0.0.1:8080:8080']` renders `host_ip` `127.0.0.1` with `published` `8080` in `config --format json`; and an override file using `ports: !override` replaces rather than appends the base list.
4. The Compose version the runner carries, because `env_file.required` needs a newer Compose than the 2.19 the checks already assume.

**Probe P2 — the proxy under the service policy, required after `design.md`.** With the Caddyfile and ports the design fixes: start the pinned Caddy image with `--cap-drop ALL --security-opt no-new-privileges:true`, a local-CA configuration and a stub upstream on a user-defined network; record that it binds its unprivileged listeners, terminates TLS (`curl -k https://127.0.0.1:<published>/healthz` or the proxied response), and proxies to the upstream. If it cannot bind its listeners with every capability dropped, that is a design change, not something Apply should discover.

**Probe P3 — the operator setting, required before the gate.** From the built image: `docker run --rm --entrypoint pi-manage privacyidea:test --help`, and the help of whichever subcommand sets a privacyIDEA configuration entry, so the README documents a procedure observed on the installed version instead of a recalled one. If no command exists, the documentation names the admin-UI path and the probe records that.

**Until P1–P3 are observed,** the tasks that quote a render, an adapt or a command result carry `pending probe` in place of the observation, and Proposal Review does not approve those tasks. The Analyst folds the results into `tasks.md` and re-runs `openspec validate add-tls-proxy-localhost-binding --strict` after the observations land.

## Open questions for the maintainer

1. **Check scope (F4).** The default is to extend the existing `compose-hardening` check and modify its requirement, with no new `checks:` entry and no `release-pipeline` delta. Approve it as the default set, or name the exception if you want a separate check instead.
2. **Policy enforcement level (F1).** The default is the documented operator step with no image hook, which keeps this change Standard. Approve it, or say that `Override Authorization Clients` must be enforced from inside the image, which changes the size to Large and moves the work to a full design.
