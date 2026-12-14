# Proposal

## Why

`docker-compose.yml` publishes the privacyIDEA service as `8080:8080` on every host interface (`docker-compose.yml:34-35`), and privacyIDEA serves plain HTTP on that port. A stack started from the documented `make run` therefore sends the admin password, tokens, OTPs and audit traffic across the network in the clear, and the repository ships no TLS-terminating proxy an operator can put in front of it. The image already supports HTTPS on `PI_SSLPORT` with a mounted `server.key`/`server.crt`, but that is the image's own listener: it does not give a deployment one public front door with an operator-managed certificate.

The gap is invisible to the repository's evidence. The compose secret contract asserts loopback publishing for the three database services only (`tests/test-compose-secrets.sh:253-263`), and the compose hardening contract asserts escalation, capability, logging and readiness per service (`tests/test-compose-hardening.sh`), so nothing fails when `pi` is exposed on `0.0.0.0` again.

## What Changes

- `docker-compose.yml`: `pi` publishes `127.0.0.1:8080` only, in both modes, and its base URL becomes an operator-settable value (`PI_BASE_URL=${PI_BASE_URL:-http://localhost:8080}`) so a TLS deployment's token enrol and password-reset links point at the public URL instead of loopback.
- `docker-compose.yml`: an optional `caddy` service gated by the `tls` compose profile (`COMPOSE_PROFILES=tls`). It runs `caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0`, mounts a tracked `Caddyfile` read-only at `/etc/caddy/Caddyfile`, reads its operator values from `caddy.env` through the optional `env_file` form, publishes TCP `80:8080` and `443:8443`, keeps its state in two named volumes at `/data` and `/config`, and joins only `pi` on a project bridge `tls_proxy` (`172.30.95.0/24`, dynamic range `172.30.95.128/25`, Caddy fixed at `172.30.95.2` outside that pool) while `pi` keeps the default network for `pi-db`. It declares `cap_drop: ["ALL"]`, no `cap_add`, `no-new-privileges` and the bounded `json-file` logs; the process runs as the image's default uid 0 with an empty capability set, which is what the policy asserts, not a non-root user.
- `docker-compose.yml`: a short inline shell guard before `exec` of `caddy run --config /etc/caddy/Caddyfile --adapter caddyfile` (container dollars escaped as `$$`). It requires `CADDY_HOST` as one bare DNS name, `CADDY_MODE` in `internal`/`acme`/`staging`, and a single-token `CADDY_EMAIL` for either ACME mode, and it exits non-zero without opening a port when `caddy.env` is absent or any input is invalid.
- `Caddyfile` (new): global `http_port 8080` / `https_port 8443`, one `https://{$CADDY_HOST}` site importing one `tls_{$CADDY_MODE}` snippet, and `reverse_proxy pi:8080`. The three snippets each name exactly one issuer — `tls internal`, or one ACME issuer with the production or staging directory and the operator's email — with no automatic issuer selection and no plaintext fallback. Snippet definitions precede the site block; after it, the container exits 1 with `File to import not found`.
- `caddy.env.example` (new): the guard's inputs — site name, mode, ACME account address — with no credential, key or token; `caddy.env` itself stays untracked.
- `example/docker-compose-posgresql.yml`: the documented example stack publishes `privacyidea` on `127.0.0.1:8080` and takes `PI_BASE_URL` from the environment, so the rule holds for both operator-facing stacks.
- `tests/test-compose-hardening.sh`: the declared `compose-hardening` check gains exposure assertions — the privacyIDEA plain-HTTP port is published on loopback only, and the TLS profile's proxy publishes host ports 80 and 443 only — with fail-closed diagnostics naming the file, the service and the rule. No `checks:` entry is added, so `release-pipeline` is unchanged.
- `tests/test-compose-hardening-cases.sh`: fail-closed cases for each new assertion.
- `tests/test-compose-hardening.sh`, `tests/test-compose-secrets.sh`, `.github/workflows/ci.yml`: the Compose floor these files state moves from 2.19 to 2.24, because the optional `env_file` long syntax is rejected outright by 2.19–2.23 even with the profile disabled, and both render checks are expected to fail closed with a diagnostic naming the floor rather than fail obscurely. Comment-only in `ci.yml`; no job, trigger or step changes.
- `README.md`: the localhost-only default, the `tls` profile quick start, `caddy.env` and the three modes, the local CA's root distribution, `PI_BASE_URL`, the `compose.override.yaml` pattern with the Compose 2.25 floor its `!override` needs, the `8443:8443`-only redirect caveat, `Override Authorization Clients` (Config → System, or `POST /system/setConfig`) with the fixed proxy address and the symptom until it is set, and the entry to remove before the address is reused.
- `AGENTS.md`, `CLAUDE.md`, `docs/project-profile.md`: the restated compose facts (service set, published ports, the proxy's posture, the check's scope and its new floor).

**Out of scope, with reasons.**

- Any `rootfs/` or `Dockerfile` change: the issue scopes this to the deployment topology, and the image already provides `PI_SSLPORT` for direct HTTPS. `Override Authorization Clients` is privacyIDEA application state, so applying it from inside the image would be a new startup behaviour and a re-size question (triage F1).
- Bind-mounting certificates into `pi`: that is the image's own TLS listener, which this change leaves as documented; this change adds the proxy in front of the plain-HTTP listener.
- The WordPress service's `8081:80` publish: the same class of exposure, but the issue scopes the `pi` service, and folding `wp` in would widen the spec delta and the check's scope (triage F5).
- The three database services: `pi-db` and `wp-db` already publish `127.0.0.1:3306`/`:3307` (`docker-compose.yml:4-5`, `:66-67`), and the example's `postgresql` already publishes `127.0.0.1:5432`.
- Kubernetes, Ansible or other orchestration manifests: none exist in this repository.
- A new `checks:` entry or a `release-pipeline` delta (triage F4), an operator-window read-back, and any `post_merge:` step: none is needed for a compose-only change with no unattended follow-up.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `compose-deployment`: adds the loopback-only privacyIDEA publish and the documented override escape, the optional `tls` profile with its proxy contract and its capability posture, the proxy's fail-closed guard, its HTTPS-only behaviour with no issuer fallback, the `Override Authorization Clients` operator step and its retirement, the operator-settable public base URL, the documented Compose floor, the requirement that restated deployment facts stay in step, and extends the declared compose hardening check's scope with the exposure assertions.

## Impact

**User-visible impact.** `make run` still works and still logs in at `http://localhost:8080`, but that port is reachable only from the host: a browser on another machine can no longer load the login page, and nothing is served in the clear on a network interface. Remote access becomes an explicit choice — start the `tls` profile with a `caddy.env` and the proxy terminates TLS on 443, redirecting 80 — or accept the risk deliberately with an untracked `compose.override.yaml`. The proxy advertises the canonical `https://<site>/` origin, so an operator who publishes only `8443:8443` is redirected to an unserved 443 and must publish 443. Missing or malformed input leaves the proxy refusing to start rather than serving unconfigured, and a failed public-ACME issuance yields a failed TLS handshake, not a local certificate. A TLS deployment also needs `PI_BASE_URL` set to the public URL, or its reset and enrol links point at loopback. Rendering the stack now needs Compose 2.24, and the replacing override needs 2.25 — on 2.19–2.24 that tag is accepted silently and appends, which leaves the broad mapping beside the loopback one. Until the operator sets `Override Authorization Clients` to `172.30.95.2`, client-IP policies and the audit log record the proxy; the stack applies nothing by itself. `wp` and the databases keep their current exposure.

**Changed files.** `docker-compose.yml`, `example/docker-compose-posgresql.yml`, `Caddyfile` (new), `caddy.env.example` (new), `tests/test-compose-hardening.sh`, `tests/test-compose-hardening-cases.sh`, `tests/test-compose-secrets.sh`, `.github/workflows/ci.yml`, `README.md`, `AGENTS.md`, `CLAUDE.md`, `docs/project-profile.md`, and this change's `design.md`.

**Affected paths.** Every path that reads or restates the rule being changed:

| Path | Covered by | Note |
| --- | --- | --- |
| `docker-compose.yml` | loopback publish, proxy, guard, base URL, network | the stack itself |
| `example/docker-compose-posgresql.yml` | loopback publish, base URL | second operator-facing stack |
| `Caddyfile` (new) | proxy contract, HTTPS-only behaviour | site configuration |
| `caddy.env.example` (new) | guard inputs, operator values | documents the guard |
| `tests/test-compose-hardening.sh` | exposure assertions, check scope, Compose floor | enforces the exposure rules and states the floor |
| `tests/test-compose-hardening-cases.sh` | exposure assertions | fail-closed cases |
| `tests/test-compose-secrets.sh` | Compose floor | renders the same root file, so its 2.19 floor and version gate are now wrong |
| `.github/workflows/ci.yml` | Compose floor | the render-only job's comment states the old floor; no job, trigger or step changes |
| `README.md` | loopback publish, override, proxy, operator step, base URL, floor | operator documentation |
| `AGENTS.md` | restated facts | restates the compose service set, ports and check (`AGENTS.md:63`) |
| `CLAUDE.md` | restated facts | restates the compose facts and the two checks' floors (`CLAUDE.md:75-77`) |
| `docs/project-profile.md` | restated facts | restates the stacks, ports and the check inventory |
| `.gitignore` | excluded | `*.env` already ignores `caddy.env`; no new pattern is needed |
| `tests/test-healthcheck-probe.sh` | excluded | exercises the image probe against local listeners; the image and the probe are untouched |
| `docker-compose-test.yml` | excluded | CI fixture with no published ports and no profile; builds the same untouched image |
| `openspec/config.yaml` | excluded | no `checks:` or `post_merge:` entry is added or edited |
| `Makefile` | excluded | `make run` still runs `docker compose up --no-build pi`; only the published host address changes, and `make secrets` is untouched |
| `structure-tests.yaml` | excluded | image-only assertions; no image change |
| `rootfs/**`, `Dockerfile` | excluded | deliberately untouched: the image keeps its current listener contract and this change adds no startup behaviour |

**Risks.**

- The fixed subnet can collide with an existing bridge, and the collision is not exotic: on the probe host a stale default bridge holding `172.30.0.0/16` with zero containers swallowed the intended `/24` wholesale, so `docker compose up` refused with `networks have overlapping IPv4`. Startup fails closed; the design's procedure is to stop, replace the IPAM list and the static address together, and update the trust value before admitting traffic. A local-only start also checks overlap, because `pi` always joins the network.
- Rendering the stack needs Compose 2.24: 2.19 and 2.23 reject `env_file` long syntax outright (`services.caddy.env_file.0 must be a string`, exit 15) even with the profile off. The mandatory-file alternative is worse — it breaks every `--profile '*'` render on a clean checkout (exit 1 on v5.6.0, exit 14 on v2.19). Both render checks and their stated floor are corrected in this change so an older Compose fails with a diagnostic, not obscurely.
- The deliberate plaintext override needs Compose 2.25. On 2.19–2.24 `ports: !override` is accepted silently and appends, leaving `0.0.0.0:8080` beside the loopback mapping at exit 0 — a fail-open that the documentation states and the procedure verifies as a single replacement before starting.
- A literal `80`/`443` host publish is not what the sandbox could observe: rootless Docker refuses a privileged host port (`cannot expose privileged port 80`, `ip_unprivileged_port_start=1024`), so the functional runs published `18081→8080` and `18443→8443`. The container-side listeners, TLS, redirect and proxying were observed; the literal host bind is left to the operator's host, and the render assertion covers the mapping.
- The proxy runs as uid 0 with an empty capability set. That is the image's default user and the policy removes every privilege it could use; nothing in this change may claim a non-root proxy.
- The `tls` profile is opt-in, so an operator who upgrades without reading the documentation gets a `pi` that is no longer reachable from another machine. That is the intended fail-closed default, and the documented override restores the old behaviour at the cost the documentation names.
- Removing exposure from `pi` does not remove it from `wp`, so a host with both stacks still serves the WordPress site in the clear. That is out of scope by the issue's wording and recorded for a follow-up.
- `Override Authorization Clients` stays an operator step, so a deployment can run with client-IP policies evaluating the proxy's address. The documentation states the symptom; nothing silently trusts a caller, and no bootstrap hook or image change is introduced.

**Rollback.** The change is compose, proxy configuration, tests and documentation; it moves no data, changes no image and writes nothing into privacyIDEA. The order matters:

1. Remove the proxy's entry from `Override Authorization Clients` before the address is reused or the range is renumbered — Compose never wrote it, and it must not survive to trust a different container. Keep the entries that were there before, and clear the field if it was previously empty.
2. Stop and remove only the proxy: `docker compose --profile tls rm -sf caddy`, then disable the profile. `docker compose down` also stops unrelated services, so it is not the retirement step; plain `down` also retains the named volumes by default, and the proxy's `/data` and `/config` volumes hold its CA keys, so they are kept rather than pruned.
3. Undo any broad `compose.override.yaml` publish, restore `PI_BASE_URL`, and recreate `pi` (`docker compose up -d pi`). Verify the loopback-only publish and that no proxy listener remains.
4. Keep `secrets/` and the database volumes: no credential is regenerated and no state is migrated.

Reverting to the previous `docker-compose.yml` reopens plain HTTP on every interface unless the loopback binding is retained, so a rollback that keeps the security property reverts only the proxy and the profile, not the `pi` publish. A full revert restores the old exposure and must be a deliberate decision.

**Security surface.** The Security trigger fires: the change alters network exposure of a credential-bearing service, terminates TLS, and adds an external image, a configuration/env surface and a fail-closed guard. It adds no secret and commits none; `caddy.env` carries the site name, the mode and the ACME account address only. The proxy handles `X-Forwarded-For` with Caddy's default spoof-resistant behaviour — a client-supplied header was replaced, not trusted — and a failed public-ACME issuance produces a failed handshake with no internal fallback, so nothing silently serves a certificate the operator did not choose. The DevOps trigger fires: Compose topology, the Compose version floor, the TLS runtime and the deployment documentation change.

## Triage findings

Each finding from the Coordinator's triage comment is answered here; the numbering follows that comment.

**F1 — `Override Authorization Clients` mechanism. Resolved (documented operator step).** The setting is privacyIDEA application state, not an environment variable or a compose field. Probe P3 found the stored key `OverrideAuthorizationClient`, the admin-UI field labelled *Override Authorization Clients* at **Config → System**, and the API route `POST /system/setConfig` with `{"OverrideAuthorizationClient": "…"}` requiring admin auth and the `configwrite` action; there is **no** `pi-manage` subcommand that sets one arbitrary system-config key, so the documentation says the UI field or that API call and does not invent a command. The stack sets nothing, so it fails closed: unset attributes a proxied request to the proxy, which under-attributes rather than granting anything. Retiring the proxy requires removing the entry by hand before the address is reused (design, "Trust and rollback"); it is not a no-op.

**F2 — fixed proxy address. Resolved.** The `tls` profile gets `tls_proxy` (`172.30.95.0/24`), dynamic range `172.30.95.128/25`, and Caddy fixed at `172.30.95.2` outside that pool; the documented `Override Authorization Clients` value is that address. The collision caveat is real and was met on the probe host, where a stale `/16` bridge swallowed the `/24`; `docker compose up` refuses, and the design's procedure replaces the IPAM list and the static address together and updates the trust value before admitting traffic, never widening the trust to a subnet.

**F3 — `pi` publishing under the `tls` profile. Resolved (normative: always loopback).** `pi` publishes `127.0.0.1:8080` in both modes. The proxy reaches `pi` over `tls_proxy` at `pi:8080`, never through a published port, so enabling `tls` does not widen `pi`'s exposure; the loopback publish stays for a local login on the host. `expose:` is not used, because a published loopback port is what the acceptance criterion asks for and what the check can assert.

**F4 — evidence for `docker compose config`. Resolved by extending the existing check.** The acceptance criterion becomes CI-enforced by adding the exposure assertions to the declared `compose-hardening` check and modifying that requirement in the `compose-deployment` delta, so no `checks:` entry and no `release-pipeline` delta are needed. The Coordinator confirmed this default at the gate, so the alternative (a separate check plus a `checks:` entry) is not carried.

**F5 — other published ports. Resolved in part, out of scope in part.** The premise is stale for the databases: `pi-db` publishes `127.0.0.1:3306` and `wp-db` `127.0.0.1:3307` at this base (`docker-compose.yml:4-5`, `:66-67`), and the example's `postgresql` publishes `127.0.0.1:5432`, so no database is exposed. `wp` still publishes `8081:80` on every interface; that is the same class of exposure but outside this issue's `pi` scope, and it is recorded for a follow-up rather than absorbed here. The new assertion is scoped to privacyIDEA's plain-HTTP port precisely so it does not depend on that follow-up.

**F6 — Caddy image and TLS input. Resolved.** The image is `caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0`; probe P2 pulled it and confirmed the registry's tag digest is byte-for-byte that pin and that the local image reports `v2.11.9`. `caddy.env` carries the site name, the mode and the ACME account address only; no credential, key or token is committed, and `caddy.env` itself stays untracked (`*.env` is already ignored) while `caddy.env.example` records the shape. Its Compose handling is settled: the optional `env_file` form renders with the file absent (2.24+), and an unconditional `env_file` fails any render with the profile active (P1).

**Waivers.** None recorded. The maintainer may waive any of the above in a comment, and the waiver is recorded in this section.

## Design and observations

`design.md` landed at `7757885`; it fixes the proxy boundary, the network and address, the single-site/single-issuer shape, the guard and the rollback order. The three probes were then observed, and the findings the Architect raised against this proposal are closed in this pass: rollback now removes the trust entry before any IP reuse and keeps volumes and secrets; the Compose floor is 2.24 for the root render and 2.25 for a replacing `!override`, stated where the old 2.19 claim lived.

**P1 — compose render (Compose v5.6.0; legacy binaries 2.19.0–2.32.0 for the floor).** With `caddy.env` absent: the default render omits `caddy` and exits 0; `--profile '*'` and `--profile tls` render it and exit 0 with the optional `env_file` form. With an unconditional `env_file`, the default render still exits 0, but any render with the profile active fails (`env file … not found`, exit 1 on 5.6.0, exit 14 on 2.19.0), so `required: false` is mandatory. Measured floors: `required:` is rejected by 2.19.0 and 2.23.0 (exit 15) and accepted from 2.24.0; `!override` replaces from 2.25.0 and is silently appended by 2.19–2.24. `127.0.0.1:8080:8080` renders `host_ip` `127.0.0.1`, and the documented auto-loaded override produces a single `0.0.0.0:8080` mapping on 5.6.0.

**P2 — the pinned proxy under `cap_drop: ALL` and `no-new-privileges`.** The image runs with `CapEff`/`CapBnd` `0000000000000000` and `NoNewPrivs: 1` as uid 0, and still binds 8080/8443, issues from the local CA, redirects port-lessly (`308` to `https://<host>/…`, never `:8443`), proxies over HTTP/2, and writes its state under the named volume. The guard refused every absent or invalid input (eight cases, exit 1 or 2) with both listeners at `000`, before anything served. `caddy adapt` shows exactly one issuer for each of `internal`, `acme` and `staging`. A dead ACME directory produced a failed TLS handshake (`curl: (35)`, code `000`), not a local certificate; the HTTP listener kept redirecting only. The upstream saw Caddy's fixed address as its TCP peer and a client-supplied `X-Forwarded-For` was replaced rather than trusted.

**P3 — the operator setting.** `pi-manage` exposes `admin api audit authlog backup conditionalaccess config routes run setup shell token`, and `pi-manage config` only `authcache ca challenge event export hsm import metrics policy realm remembered_device resolver`; no subcommand sets a single system-config key. The stored key is `OverrideAuthorizationClient`, the field is in the admin UI at Config → System, and `POST /system/setConfig` writes it.

**What the observations could not settle, and how each task is evidenced instead.** The literal `80`/`443` host publish was not observed — rootless Docker's `ip_unprivileged_port_start=1024` refuses it, so the functional runs used `18081→8080` and `18443→8443`; the tasks rest on the rendered mapping plus the internal-port run, and say so. The literal `172.30.95.0/24` was not observed — a stale `/16` bridge on the shared daemon swallowed it, so the same shape ran at `10.95.0.0/24` with `ip_range 10.95.0.128/25` and a fixed `.2` outside the pool; the tasks quote that and the design's conflict procedure. Real Let's Encrypt issuance and IPv6/dual-stack were not observed; the ACME tasks rest on `caddy adapt` showing one explicit issuer and on the observed failure path, and the two are named as unverified at the gate.

## Open questions for the maintainer

None outstanding. The two defaults this proposal raised were confirmed in the dispatch: F1 stays the documented operator step with no image hook (size Standard), and F4 extends the existing `compose-hardening` check with no new `checks:` entry and no `release-pipeline` delta. The Architect's two findings are closed in this pass rather than deferred, so the gate has one decision: approve the change as it stands, or send it back with an exception.
