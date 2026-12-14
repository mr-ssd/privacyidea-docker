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
`172.30.95.0/24`, [dynamic range](https://docs.docker.com/reference/compose-file/networks/)
`172.30.95.128/25`, Caddy fixed at `172.30.95.2` outside that pool.
Keep pi on default too. Caddy uses only this bridge and
[`reverse_proxy pi:8080`](https://caddyserver.com/docs/caddyfile/directives/reverse_proxy)
with default spoof-resistant X-Forwarded-For handling. Check overlap
even for local-only startup since pi always joins. On conflict stop,
replace the IPAM list (2.25+ `!override`) and static address together,
and update trust before admitting traffic. Never widen trust to a subnet.

## One site, one issuer

Treat the ignored env file as trusted configuration because
[Caddyfile substitution](https://caddyserver.com/docs/caddyfile/concepts)
precedes parsing. Use a short inline shell guard before exec of
`caddy run --config /etc/caddy/Caddyfile --adapter caddyfile` (escape
container dollars as `$$` in Compose). Require CADDY_HOST as one bare
DNS name, rejecting empty labels, schemes, ports, wildcard and non-DNS
characters. Allow only CADDY_MODE values `internal`, `acme` or
`staging`. For either ACME mode require a nonempty single-token
CADDY_EMAIL. Missing file or invalid inputs exit nonzero before serving.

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
Add only `172.30.95.2` for this proxy. Until then expect the proxy IP in
policy and audit. Compose never writes this setting. Before retiring or
renumbering the proxy remove its grant, preserving previous entries
(clear the field if previously empty). Stop and remove Caddy with
`docker compose --profile tls rm -sf caddy`, disable the profile, undo
any broad override, restore PI_BASE_URL and recreate pi. Verify loopback
only and no proxy listeners. [Compose down](https://docs.docker.com/reference/cli/docker/compose/down/)
also stops unrelated services and retains named volumes by default.
Keep volumes and secrets. Reverting to the old file reopens HTTP unless
a loopback binding is retained.

Sources checked 2026-12-14. **Open before review (P2)** Verify the exact
pin and guard under both restrictions, absent-input refusal, local TLS,
redirect destination without an internal port, stub response and forwarded
address. Check adaptation for all three modes. A failed bind or exec
requires revisiting the design without relaxing capabilities.
