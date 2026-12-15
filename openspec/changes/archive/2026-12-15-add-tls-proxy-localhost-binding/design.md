## Exposure and compatibility

Keep `127.0.0.1:8080:8080` in both operator stacks, including under
`tls`. Profiles, these TCP mappings and static IPAM fit the existing
Compose 2.19 baseline. **The root file now requires Compose 2.24** for
`env_file: [{path: ./caddy.env, required: false}]` on Caddy. P1 found
2.19 and 2.23 reject the mapping even with the profile off. This affects
both render checks. A mandatory file breaks clean-checkout
`--profile '*'` renders. With the optional file absent, default config
omits Caddy and both active renders succeed. Inspect the file reference
in source since config can resolve it into environment values.

The loopback publish is only a host-only guarantee on a daemon that
keeps it off the network: Docker documents that in releases older than
28.0.0, hosts within the same L2 segment can reach ports published to
localhost, and that direct routing to the container network
(`allow-direct-routing`, a `routed` gateway mode) re-exposes it. The
documentation's startup prerequisites therefore name Engine 28.0.0 or
newer and no direct routing, so a green render is never presented as
protection on an older Engine
([Docker port publishing](https://docs.docker.com/engine/network/port-publishing/#publishing-ports),
fetched 2026-12-14).

Only the deliberate plaintext override requires **2.25+**. Use explicit
`-f docker-compose.yml -f compose.override.yaml` and verify a single
replacement before starting. P1 saw 2.19–2.24 silently append the broad
mapping alongside loopback with exit 0 on the port fixture. Never run
that result. See Docker's [merge rules](https://docs.docker.com/reference/compose-file/merge/).

## Proxy boundary

Use the [official Alpine image](https://raw.githubusercontent.com/docker-library/official-images/master/library/caddy)
`caddy:2.11.9-alpine@sha256:003a97808e781aa9f7e75cc2f43d34d461099031faf5e20faefb9f61126836f0`
(index from registry inspection). Publish TCP 80→8080 and 443→8443.
Set [http_port and https_port](https://caddyserver.com/docs/caddyfile/options)
to 8080 and 8443. Keep automatic [HTTP redirects](https://caddyserver.com/docs/automatic-https)
and ACME challenges on HTTP, with only HTTPS proxying requests.
Drop ALL capabilities, add none, retain no-new-privileges and bounded
json-file logs. Wait for healthy pi. Mount the Caddyfile read-only at
`/etc/caddy/Caddyfile` and persist [image state](https://raw.githubusercontent.com/caddyserver/caddy-docker/master/2.11/alpine/Dockerfile)
in separate named volumes at `/data` and `/config`. Protect CA keys in data.

Join only pi and Caddy to project bridge `tls_proxy`, subnet
`10.95.0.0/24`, [dynamic range](https://docs.docker.com/reference/compose-file/networks/)
`10.95.0.128/25`, Caddy fixed at `10.95.0.2` outside that pool.
Keep pi on default too. The subnet is outside the daemon's built-in pools
(`172.17.0.0/16`–`172.31.0.0/16`, `192.168.0.0/16`) on purpose: pi joins
this network even with the profile inactive, so a range inside a pool
would break a plain start on a host that already holds such a bridge —
the first choice, `172.30.95.0/24`, did exactly that. Caddy uses only this bridge and
[`reverse_proxy pi:8080`](https://caddyserver.com/docs/caddyfile/directives/reverse_proxy)
with default spoof-resistant X-Forwarded-For handling. Check overlap
even for local-only startup since pi always joins. Two causes remain
after the pool fix — a second copy of this stack on the host (two
checkouts or worktrees) and a host network already on
`10.95.0.0/24` — and both fail the daemon with `invalid pool request:
Pool overlaps with other one on this address space`. On conflict the
ordered remedy, which the documentation carries, is: revoke the old
grant and read it back before releasing the address; `docker compose
--profile tls down` (the bridge cannot be removed while pi is attached,
and a renumber may stop the whole project); replace the IPAM list (2.25+
`!override`), the dynamic range and the static address together; recreate
under isolation; verify the actual new address is held by the proxy alone;
then grant that address and run the client check with ingress closed. A
second simultaneous stack needs its own subnet and its own host ports,
because both instances cannot publish host 8080. Never widen trust to a
subnet.

## One site, one issuer

Treat the ignored env file as trusted configuration because
[Caddyfile substitution](https://caddyserver.com/docs/caddyfile/concepts)
precedes parsing, so validate each value whole before it is substituted.
Use a tracked `caddy-guard.sh` mounted read-only, invoked by the
compose command before exec of
`caddy run --config /etc/caddy/Caddyfile --adapter caddyfile` (escape
container dollars as `$$` in Compose). A tracked script is linted by the
existing ShellCheck gate and can be exercised with `sh` without a
container; keep no guard logic in the YAML, where no declared check sees it. Reject whitespace, control
characters including CR/LF, non-ASCII bytes and Caddyfile syntax
punctuation before any line-based check. Require CADDY_HOST as a whole
DNS name — labels of 1–63 ASCII letters, digits or interior hyphens,
total ≤239, never an IP literal — rejecting empty labels, schemes,
ports, wildcards and non-DNS characters. Allow only CADDY_MODE values
`internal`, `acme` or `staging`. Require CADDY_EMAIL as one conservative
mailbox in every mode that uses it (one `@`, nonempty dot-separated
local parts, a DNS domain) and unset it in `internal` so the unused
snippet is never substituted with an unvalidated value. Diagnose by
field name and reason only, never the value. Bound the site name's total at 239
rather than the DNS maximum of 253 — the mailbox's domain carries no
certificate lock, so that bound applies to `CADDY_HOST` alone. Caddy names its issuance lock
`issue_cert_<host>.lock`, a file name stops at 255 bytes, and P2b measured
239 serving with HTTPS `200` against 240 failing with `file name too long`
and no certificate — a 240–253 name would be accepted by DNS and served
only as a redirect to an HTTPS origin that never answers. Missing file or
invalid inputs exit nonzero before serving; no retry or fallback.

Use one `https://{$CADDY_HOST}` site and
[import](https://caddyserver.com/docs/caddyfile/directives/import)
the validated mode's named snippet. Internal uses `tls internal`.
The two public snippets each specify one [ACME issuer](https://caddyserver.com/docs/caddyfile/directives/tls)
with that email and the explicit Let's Encrypt production or staging
directory respectively. No automatic issuer selection or plaintext
fallback on issuance failure. Distribute only the local root certificate
to clients. Set PI_BASE_URL to the public HTTPS origin.

## Trust and rollback

Record the old value in Config → System → Override Authorization Clients.
This setting is **not** fail-closed while unset: a policy that names the
proxy address can still match, and attribution may collapse to a proxy
or gateway. Admission is ordered, because the third check cannot pass
before the grant exists — privacyIDEA attributes a proxied request to
its peer until the grant is stored. Keep general ingress closed and: (1)
confirm only pi and Caddy are attached to `tls_proxy` and Caddy alone
holds `10.95.0.2`; (2) add `10.95.0.2` without dropping unrelated
entries (the single-value API example assumes an empty field, so
read-modify-write); (3) verify a known remote client's effective policy
and audit address from an allowed test client; (4) open general ingress
only when that check passes, and revoke the grant just added if it
fails. Keep access closed when attribution collapses to a proxy or
gateway, and restrict who may change the network attachment. The
upstream restriction that keeps ingress closed must exist before the
proxy's first start, because the first start publishes host 80 and 443
and a policy naming the proxy address could match before any check runs.
It must demonstrably filter Docker-published traffic: a host firewall
such as UFW does not, because Docker diverts published traffic through
the `nat` table ahead of the `INPUT`/`OUTPUT` chains UFW uses, so the
documented options are rules in Docker's own `DOCKER-USER` chain or an
ACL/security group upstream of the host
([Docker and UFW](https://docs.docker.com/engine/network/packet-filtering-firewalls/#docker-and-ufw),
fetched 2026-12-14). The restriction is split by port — TCP 80 only from
the issuer's HTTP-01 challenge path, TCP 443 only from the validation
client — and the operator confirms it from a client that must be refused
before granting anything. Compose never writes this setting.

Before retiring, renumbering or reassigning the address remove its
grant, preserving previous entries (clear the field if previously
empty), and confirm from the saved configuration that no entry or
overlapping range still grants it. Stop and remove Caddy with
`docker compose --profile tls rm -sf caddy`, disable the profile, undo
any broad override, restore PI_BASE_URL and recreate pi. Verify loopback
only and no proxy listeners. [Compose down](https://docs.docker.com/reference/cli/docker/compose/down/)
also stops unrelated services and retains named volumes by default.
Keep volumes and secrets. The project network does **not** outlive the
stack: pi is attached to `tls_proxy` whether or not the profile is
active, so the network exists whenever the stack runs, `docker network
rm` refuses with active endpoints, and `up -d pi` recreates it. Ordinary
retirement leaves it attached. To free or renumber the range, remove
pi's `tls_proxy` membership (and the profile) in the compose file,
recreate pi, and only then `docker network rm` — or `docker compose
down` when stopping the whole project is acceptable. Reverting to the
old file reopens HTTP unless a loopback binding is retained.

Sources checked 2026-12-14. P2 closed this design unchanged: the pin
resolved to its tag, the pin bound both listeners with `--cap-drop ALL`
and `no-new-privileges`, refused absent and invalid input before serving,
issued from the local CA, redirected without an internal port, and
forwarded to the stub; adaptation succeeded for all three modes. The
whole-value guard cases and the unset-address adaptation were not part of
P2; the guard-input probe (P2b) measured them — 43 refusals, the 239/240
certificate-lock boundary, and `internal` unsetting an unusable address —
and task 2.3 quotes its results.
