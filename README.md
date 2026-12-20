# PrivacyIDEA Docker Image

![main workflow](https://github.com/kheeklab/privacyidea-docker/actions/workflows/release.yml/badge.svg) ![GitHub](https://img.shields.io/github/license/kheeklab/privacyidea-docker) ![Docker Pulls](https://img.shields.io/docker/pulls/kheeklab/privacyidea) ![GitHub Repo stars](https://img.shields.io/github/stars/kheeklab/privacyidea-docker)

This is a build environment to build a docker image for privacyIDEA based on [official Python image](https://hub.docker.com/_/python) and [PrivacyIDEA](https://github.com/privacyidea/privacyidea)

> [!TIP]
> If you like this project and find it useful, please consider starring :star: it on GitHub to help it reach more people and get more feedback.

## The image

The docker image is a self-contained Debian with privacyIDEA installed, which will run on every distribution.

> [!NOTE]
> **Disclaimer**: The respective trademarks mentioned in the offering are owned by the respective companies. We do not provide a commercial license for any of these products. This listing has an open-source license. privacyIDEA is run and maintained by NetKnights, which is a complete and separate project from kheeklab.

### Registry

The image is stored in below registries:

- [Docker Hub](https://hub.docker.com/r/kheeklab/privacyidea) — stable release tags only.
- [GitHub Container Registry](https://github.com/kheeklab/privacyidea-docker/pkgs/container/privacyidea) — all channels, including `edge`.

### Tags

Version tags identify a released privacyIDEA version and are never rewritten by later builds. `main` publishes only the moving `edge` channel, so use `edge` if you want the newest unreleased code; `edge` is GHCR-only.

Pin production deployments by digest. `latest`, `edge` and `sha-<12>` are mutable tags and can be republished by a later build.

This image targets privacyIDEA 3.14 and newer. Kerberos extras are not installed: upstream dropped the separate `requirements-kerberos.txt` in 3.14.

| Tag | Written from | Description |
| :-- | :-- | :---------- |
| `latest` | Newest stable release | Highest released version. Moves forward only while the GitHub Releases ledger is intact; an older release never moves it back. |
| `X.Y` | Release `vX.Y` | Version alias, e.g. `3.14`. Rewritten only by a release of the same version. |
| `X.Y.Z` | Release `vX.Y.Z` | Patch alias when upstream publishes a patch release. |
| `vX.Y` `vX.Y.Z` | Release tag | Same image as `X.Y` / `X.Y.Z`. |
| `X.Y-YYYYMMDD` | Release build date | Dated snapshot of that release, created once. |
| `edge` | Every push to `main` | Moving GHCR-only development channel for the newest `main` build. Not a release; may be unstable. |
| `sha-<12>` | Every build | Mutable build alias: the first 12 characters of the commit SHA. A re-run republishes the same name with a new digest. Pin by digest, not by this tag. |


## Building

To build the image

```console
make build
```

## Running

Before upgrading, stop any legacy audit rotation and verify a restorable backup. Keep web rotation disabled until you have reviewed its destination and retention.

```console
umask 077
export PI_MANAGED_STORE="$HOME/.local/state/privacyidea-compose"
mkdir -p -m 0700 "$PI_MANAGED_STORE"
PI_CRON_AUDIT_ROTATE=false make run
```

`make run` builds the image, creates any missing file under the git-ignored `secrets/` directory and starts the managed privacyIDEA stack through the launcher on a local rootful Docker daemon. Log in at <http://localhost:8080> as **admin**, with the password stored in `secrets/pi_admin_password`.

`make run` starts the database, runs one-shot initialization, and admits web after init succeeds. To opt into the scheduler, run `scripts/managed-compose.sh -p PROJECT -f docker-compose.yml --profile cron up` with the same project and image as the original launch. Supply each override explicitly with another `-f` in order.

`pi` publishes its plain-HTTP port on the host loopback only (`127.0.0.1:8080`), so the stack serves <http://localhost:8080> on the host and no interface on the network. The login is unchanged. Remote access goes through the optional [TLS reverse proxy](#tls-reverse-proxy-tls-profile); publishing plain HTTP on the network is the deliberate override described under [Publishing privacyIDEA beyond loopback](#publishing-privacyidea-beyond-loopback).

A loopback publish is only a host-only guarantee on a daemon that keeps it off the network: Docker releases older than **28.0.0** let hosts on the same L2 segment reach ports published to localhost, and direct routing to the container network (`allow-direct-routing`, a `routed` gateway mode) re-exposes published ports. Run Docker Engine 28.0.0 or newer with direct routing off, or treat `127.0.0.1:8080` as network-reachable.

Rendering the stack needs **Compose 2.24 or newer**: the TLS proxy declares the optional `env_file` long form (`required: false`), which 2.19–2.23 reject at load with `services.caddy.env_file.0 must be a string` (exit 15), even with the profile inactive. A missing `caddy.env` is supported on a fresh checkout — it only keeps the proxy from starting until you create it.

`PI_BASE_URL` defaults to `http://localhost:8080`, which keeps token-enrol and password-reset links pointing at the local stack. A TLS deployment sets it to the proxy's public HTTPS origin, for example `PI_BASE_URL=https://pi.example.com`, and the stack passes the value through unchanged.

The `pi` service runs with no Linux capabilities (`cap_drop: ["ALL"]`), `no-new-privileges`, and Docker `json-file` logs bounded to five 10 MB files per container; the compose hardening check rejects `privileged: true` and `cap_add`. Its health status in `docker compose ps` comes from `/usr/local/bin/privacyidea_healthcheck.sh`, which follows the listener the entrypoint serves and refuses one it cannot mirror, in which case supply a matching probe. The published image carries the same `HEALTHCHECK`. Build the matching image before recreating any service, including the example stack, because an older image has no probe executable, and recreate the container after changing the TLS mount so the listener and the probe's observed files agree.

> [!CAUTION]
> The compose stack in this repository is a development and demo environment. Every credential it uses now comes from a local secret file that `make secrets` generates, but a deployment must supply its own files or use an external secret manager, never inline compose values. The credentials committed to this repository before this change are public: rotate them in your deployment.
>
> **Additional notes:**
>
> - Production environments must deliver `PI_SECRET_KEY`, `PI_PEPPER`, `PI_DB_PASSWORD` and `PI_ADMIN_PASSWORD` through secret files mounted for the runtime user, or through an external secret manager.
> - Generated development files stay local: `secrets/` is git-ignored and excluded from the image build context.
> - The admin password is random per checkout and survives `make run`; read it from `secrets/pi_admin_password`.

### Publishing privacyIDEA beyond loopback

The only way this repository serves privacyIDEA beyond the host loopback is an operator-written `compose.override.yaml` that you keep yourself; the repository does not track it, and it sends credentials and tokens in the clear. It has to replace the loopback mapping, not add to it:

```yaml
services:
  pi:
    ports: !override
      - '8080:8080'
```

Compose loads that file automatically when it sits next to `docker-compose.yml`. Confirm the replacement before starting, because a version that does not replace leaves the loopback mapping in place beside the broad one, and the stack then serves on the network whether or not that is what you intended:

```console
docker compose -f docker-compose.yml -f compose.override.yaml config   # expect exactly one pi port, with no host_ip
docker compose -f docker-compose.yml -f compose.override.yaml up -d --no-build pi
```

The `!override` tag replaces rather than appends only from **Compose 2.25**. Compose 2.19–2.24 accept the tag silently and append `0.0.0.0:8080` beside `127.0.0.1:8080`, so treat the rendered `ports` as the check, not the presence of the tag.

### TLS reverse proxy (`tls` profile)

The stack ships an optional TLS-terminating proxy, gated by the `tls` Compose profile, so remote clients reach privacyIDEA over HTTPS while `pi` stays on loopback. It publishes host ports 80 and 443, forwards to `pi:8080` over a dedicated compose network (`tls_proxy`, `10.95.0.0/24`, fixed address `10.95.0.2`), and runs with every capability dropped (`cap_drop: ["ALL"]`, no `cap_add`) and `no-new-privileges`. Nothing is published in plaintext.

**Isolate before you start.** The proxy's first start publishes host 80 and 443, before any admission check can run, and a policy that names `10.95.0.2` can match from that moment. A host firewall such as UFW does not isolate it: Docker routes published traffic in the `nat` table, ahead of the `INPUT` and `OUTPUT` chains UFW uses, so published ports bypass it ([Docker and UFW](https://docs.docker.com/engine/network/packet-filtering-firewalls/#docker-and-ufw)). Use a restriction that demonstrably filters Docker-published traffic — rules in Docker's own `DOCKER-USER` chain, or an ACL or security group upstream of the host — and split it by port: allow TCP 80 only from the issuer's HTTP-01 challenge path, and TCP 443 only from your validation client. Confirm it before you grant anything, from a host that must be refused: it must reach neither port. Lift the 443 restriction only after the admission steps below pass.

Copy the tracked template to the git-ignored `caddy.env` and fill in the three operator values:

```console
cp caddy.env.example caddy.env
```

| Key | Meaning |
| :-- | :-- |
| `CADDY_HOST` | The one DNS name the proxy serves. At most 239 characters — see the limit below. |
| `CADDY_MODE` | `internal`, `acme` or `staging`. |
| `CADDY_EMAIL` | One mailbox for the ACME account. Required for `acme` and `staging`, ignored and removed in `internal`. |

`caddy.env` is trusted operator configuration and must never hold a credential, private key or token; it carries only these three values.

The certificate source is the operator's choice, and each mode configures exactly one issuer:

- `internal` — the proxy runs its own local CA. Distribute that CA's root certificate to every client that is not on the host; no public CA is involved and `CADDY_EMAIL` is unused.
- `acme` — Let's Encrypt production, for a site name that resolves publicly to this host.
- `staging` — Let's Encrypt staging, for trying the setup without touching production rate limits, at the cost of a certificate clients do not trust.

Start the profile, and set the public base URL so links leaving privacyIDEA use the proxy instead of the loopback address:

```console
COMPOSE_PROFILES=tls PI_BASE_URL=https://pi.example.com docker compose up -d caddy
```

Name `caddy` explicitly: Compose starts its declared dependency `pi`, and the profile's other services (`wp`, `wp-db`) are left alone instead of being started for a TLS deployment. Publishing host 80 and 443 needs a rootful daemon — a rootless daemon refuses privileged host ports (`ip_unprivileged_port_start=1024`) — so on a rootless host remap both host ports to free ones: host 8080 is already `pi`'s loopback publish and cannot be reused, so use something like `8088:8080` and `8444:8443`. A rootless host cannot serve the canonical `https://<site>/` redirect, or a public ACME challenge, without an external front end on the standard ports.

`pi` still publishes `127.0.0.1:8080` only. The proxy serves HTTPS only: a request for the configured site name on port 80 answers `308` to `https://<site name>/…` with no internal port, and a request with any other `Host` is redirected to that host's own HTTPS origin and never forwarded to privacyIDEA. A failed public issuance fails the TLS handshake — there is no fallback to the local CA and no plaintext service.

The proxy refuses to start, with a diagnostic that names the field and the reason only and never the value, when `caddy.env` is missing or a value is invalid; neither port opens. The site name must be a whole DNS name (labels of 1–63 letters, digits or interior hyphens, no scheme, port, wildcard, empty label or IP literal), the mode must be one of the three, and a public mode needs a single well-formed mailbox. Two delivery-path facts matter when you edit the file:

- Compose interpolates `env_file` values, so a literal `$` must be written `$$`. A single `$` expands and silently yields a different value instead of a refusal.
- Compose strips the CR of a CRLF line ending before the guard sees it, so a CRLF file is accepted while a CR or LF inside a value is refused.

The site name is limited to **239 characters** even though DNS allows 253: the proxy names its certificate-issuance lock `issue_cert_<host>.lock` and a file name stops at 255 bytes, so a longer name starts and redirects but never obtains a certificate.

> [!NOTE]
> Publish both host ports. The redirect always advertises the canonical HTTPS origin `https://<site name>/`, so an operator who publishes only the proxy's HTTPS container port (`8443:8443`) is redirected to a `443` that nothing answers on.

#### The range can collide

`tls_proxy` uses `10.95.0.0/24` with the dynamic range `10.95.0.128/25` and the proxy fixed at `10.95.0.2`. Two copies of this stack on one host (two checkouts or worktrees), or a host network already using that subnet, make the second start fail with the daemon's `invalid pool request: Pool overlaps with other one on this address space` — including a plain `make run`, because `pi` joins the network even with the profile inactive.

Renumbering an existing project, in this order:

1. If the proxy was admitted, remove its entry from `Override Authorization Clients` and read the saved configuration back to confirm nothing grants the old address before you release it — the same read-back a failed admission check needs.
2. Remove the project's old bridge as well as its containers: `docker compose --profile tls down`. The bridge cannot be removed while `pi` is attached, so removing only the proxy is not enough for a renumber; this step stops the whole project, which is acceptable for a renumber.
3. Change the subnet, `ip_range` and the fixed address together in `docker-compose.yml`, then recreate the stack with general ingress still closed by the restriction above.
4. Verify the actual new address on the recreated network: the proxy alone holds it, and no other endpoint does (admission step 1).
5. Add the new address to `Override Authorization Clients` and run the client check under isolation; open general ingress only after it passes (admission steps 2–4).

To run a second stack beside the first instead of renumbering, give it its own subnet **and its own host ports**: its `pi` cannot also publish host 8080, so give it a different loopback port (for example `127.0.0.1:8088:8080`), and its proxy different host ports. Two instances cannot both publish host 8080, and only one can own the standard 80/443 pair.

#### Admission: verify before you admit traffic

The proxy terminates TLS, so privacyIDEA attributes a proxied request to the proxy until you grant its address. Admission is therefore ordered, with general ingress still closed by the upstream restriction above:

1. **Network and address** — only privacyIDEA and the proxy are attached to `tls_proxy`, and the proxy alone holds `10.95.0.2`. Inspect the project network and compare the endpoint IDs and addresses; `docker compose ps` shows published ports, not bridge ownership. Restrict who may attach a container to the network: any other container on it can take part in the traffic.
2. **The grant** — add `10.95.0.2` to **Override Authorization Clients** as described below, without dropping entries that were already there.
3. **The client check** — from an allowed test client, confirm the effective policy and the audit address you expect. Any other result revokes the grant just added: the proxy or a gateway address, an unexpected policy even with the right audit address, a third address, or an inconclusive answer. Remove the entry, read the saved configuration back to confirm it no longer grants `10.95.0.2`, and keep general ingress closed until the check produces the expected result.
4. **Open ingress** — only after step 3 passes, relax the upstream restriction to your intended clients.

#### Override Authorization Clients

Set **Config → System → Override Authorization Clients** in the admin UI to `10.95.0.2`, or write the same key through the admin API — `POST /system/setConfig` with a flat JSON body:

```text
{"OverrideAuthorizationClient": "10.95.0.2"}
```

The stack never sets this value itself: no compose value, image hook or bootstrap script applies it, so a deployment runs with it unset until an operator sets it. An unset value is **not** fail-closed — every proxied request is attributed to the proxy, and a policy that names `10.95.0.2` can still match while the setting is unset — which is why the admission steps above come first. Enter one address, never a subnet. If the field already holds entries, read it, keep them and add `10.95.0.2`: the single-value write above assumes an empty field and would drop the rest.

#### Retiring the proxy

Do these in order; do not skip the first step.

1. Remove the proxy's entry from **Override Authorization Clients** before any address reuse, keeping the entries that were there before and clearing the field only if it was empty. Check the saved configuration to confirm that no entry or overlapping range still grants `10.95.0.2`.
2. Remove only the proxy, not the stack: `docker compose --profile tls rm -sf caddy` (a `compose down` stops unrelated services too), then drop `COMPOSE_PROFILES=tls`. Keep the `/data` and `/config` volumes — they hold the CA keys.
3. Undo any broad `compose.override.yaml` publish and restore `PI_BASE_URL`, then recreate `pi`.
4. Verify that only `127.0.0.1:8080` is published and no proxy listener remains.

`pi` keeps its `tls_proxy` membership, so the network exists whenever the stack runs and `docker network rm` refuses with `network … has active endpoints`; recreating `pi` re-creates it too. To free or renumber the range, remove `pi`'s `tls_proxy` membership in `docker-compose.yml`, recreate `pi`, and only then remove the network — or use `docker compose down` when stopping the whole project is acceptable.

Reverting the compose file instead of retiring only the proxy reopens plain HTTP on every interface unless the loopback binding is kept.

## Configuration

### Admin credentials

The kheeklab privacyIDEA container can create a default admin user by setting the following environment variables:

- `PI_ADMIN_USER`: Administrator default user. Default: **admin**.
- `PI_ADMIN_PASSWORD`: Administrator default password. Default: **privacyidea** for a SQLite database with no `PI_ADMIN_PASSWORD` and no `PI_ADMIN_PASSWORD_FILE`.
- `PI_ADMIN_PASSWORD_FILE`: Path to a file that supplies `PI_ADMIN_PASSWORD`; the compose stack in this repository uses a generated file.

## Environment variables

### PrivacyIDEA Environment Variables

| Environment Variable | Description | Default |
| :------------------- | :---------- | :------ |
| `PI_ADMIN_USER` | Initial admin user for privacyIDEA login | admin |
| `PI_ADMIN_PASSWORD` | Initial admin password | privacyidea |
| `PI_ADMIN_PASSWORD_FILE` | Path to a file that supplies `PI_ADMIN_PASSWORD`; the file content is the single value | |
| `PI_DB_VENDOR` | Database vendor | sqlite |
| `PI_DB_USER` | Database user | |
| `PI_DB_PASSWORD` | Database password (plain text; must not be URL-encoded) | |
| `PI_DB_PASSWORD_FILE` | Path to a file that supplies `PI_DB_PASSWORD`; the file content is the single value | |
| `PI_DB_NAME` | Database name | |
| `PI_DB_HOST` | Database host. For on postgres use it support multiple hosts with comma separated | |
| `PI_DB_PORT` | Database port. For on postgres use it support multiple hosts with comma separated | depnds on PI_DB_VENDOR default for each type |
| `PI_DB_ARGS` | Additional DB attributes as comma-separated `key=value` pairs; commas become `&`, and values are inserted verbatim without URL-encoding. Avoid `&`, `=`, `%`, `,`, and spaces inside values | |
| `SQLALCHEMY_DATABASE_URI` | Full SQL connection string. If set it will override all PI_DB_* settings | |
| `PI_BASE_URL` | Public base URL for token-enrol and password-reset links and external redirects. Set it to the proxy's public HTTPS origin in a `tls` deployment; the compose stacks default it to `http://localhost:8080` | http://localhost:8080 |
| `PI_CACHE_TYPE` | privacyIDEA cache type | simple |
| `PI_PEPPER` | This is used to encrypt the admin passwords | |
| `PI_PEPPER_FILE` | Path to a file that supplies `PI_PEPPER`; the file content is the single value | |
| `PI_AUDIT_NO_SIGN` | If you by any reason want to avoid signing audit entries set it true | false |
| `PI_AUDIT_KEY_PRIVATE_PATH` | This is used to sign the audit log | |
| `PI_AUDIT_KEY_PUBLIC_PATH` | This is used to sign the audit log | |
| `PI_ENCFILE` | This is used to encrypt the token data and token passwords | |
| `PI_HSM` | privacyIDEA HSM | default |
| `PI_LOGFILE` | App log destination. Unset: app logs go to stdout. Set to a real file path: switches to rotating file logging | (unset — stdout) |
| `PI_LOGLEVEL` | privacyIDEA log level | INFO |
| `PI_LOGCONFIG` | privacyIDEA logging configuration file (YAML, loaded via `logging.config.dictConfig`) | /opt/privacyidea/pi-logging.yml |
| `PI_SECRET_KEY` | This is used to encrypt the auth_token | |
| `PI_SECRET_KEY_FILE` | Path to a file that supplies `PI_SECRET_KEY`; the file content is the single value | |
| `PI_SUPERUSER_REALM` | The realm, where users are allowed to login as administrators in comma separated value | administrator |
| `PI_SKIP_BOOTSTRAP` | Set this to true to force skipping bootstrap. Bootstrap runs only on first start, tracked by a marker file in `PI_DATA_DIR` | false |
| `PI_AUTO_UPDATE` | Set this to true to upgrade the privacyIDEA schema when the system is initialized (including when `PI_SKIP_BOOTSTRAP` is true) | false |
| `PI_SSLPORT` | Use https instead of http and listen on this port. To make this work bind mount or copy the private key and the certificate into /etc/privacyidea/server.{key,crt} | 8443 |

> [!WARNING]
> Bootstrap runs only once, on first start, and records initialization in `PI_DATA_DIR`. Setting `PI_SKIP_BOOTSTRAP` to **true** forces bootstrap to be skipped; it does not overwrite admin credentials or keys. For non-SQLite databases, startup refuses to generate new keys if privacyIDEA data exists but key files are missing.
> `PI_AUTO_UPDATE` set to **true** will update privacyIDEA to the latest version. Make sure you have backup your data before setting `PI_AUTO_UPDATE` to **true**.

### Secret files

The four secrets the image consumes can be supplied through a file instead of a value: `PI_SECRET_KEY_FILE`, `PI_PEPPER_FILE`, `PI_DB_PASSWORD_FILE` and `PI_ADMIN_PASSWORD_FILE`. Each file holds exactly one value; trailing newlines are removed and the rest, including embedded newlines, spaces and `=` signs, is used verbatim. A file is never parsed as a dotenv store. Startup refuses to run, naming the variable and the path, when a value and its companion are both set, when the companion path is empty, missing, unreadable, not a regular file or empty after trailing newlines are removed, or when a required value is still absent. `PI_SECRET_KEY` and `PI_PEPPER` have no default.

The compose stacks in this repository deliver every credential this way:

- `docker-compose.yml` mounts the seven files under `secrets/`.
- `example/docker-compose-posgresql.yml` uses four operator-provisioned files under the same `secrets/` directory and builds the image from this checkout under the tag `privacyidea:example`, because the published image has no `_FILE` resolver. Create those four files by hand; `make secrets` generates only the root stack's seven.

`make secrets` creates the files the root stack needs and never overwrites an existing non-empty file, so a restart keeps the same credentials:

```console
make secrets           # create missing or empty files under secrets/
make cleanup-secrets   # delete the seven files and the make-owned secrets/.make staging
```

The directory is created with mode `0700` and each file with mode `0644`, so the container's `nobody` user and the WordPress PHP user can read their own mount without privileges; Compose cannot remap a file secret's mode or ownership. An existing directory must be owned by you and private (`chmod 700 secrets`). Generation and `make cleanup-secrets` share exactly one lock directory, `secrets/.lock`, created in a single step, so a run either owns the lock outright or is refused, and a contender never writes inside a live lock. The owner records its PID inside the lock, but a refused run reads nothing there: it reports the lock path only and leaves the lock and the secret files unchanged. A run refuses whenever the lock exists, live or dead, and only its owner or the operator removes it. There is no automatic staleness test and no separate recovery directory, so a lock left by an interrupted run is cleared by hand with `rm -rf secrets/.lock`, after both `make secrets` and `make cleanup-secrets` have been stopped and have exited. Generation stages every temporary in its own reserved directory, `secrets/.make/`, and marks that directory as its own with a `make-owned` marker in `secrets/.make/owner` when it creates it. `make cleanup-secrets` deletes exactly the seven files and that marked staging directory left by an interrupted run, and no other file, so operator files under `secrets/` — including ones whose names begin with a secret ID or with `.lock` — are left in place. A directory at `secrets/.make/` that does not carry the marker is refused and left untouched, and a symlinked or non-directory `secrets/` or `secrets/.make/` is refused before anything is changed.

Rolling back to a release whose cleanup deleted by prefix is an operator action: stop both `make secrets` and `make cleanup-secrets` and let them exit, delete only the staging directory that carries the marker (`secrets/.make/`), and move or delete any legacy temporary-like file (`secrets/.<id>.*`, `secrets/.lock.*`) deliberately before running the reverted cleanup, because that cleanup deletes those prefixes. Upgrading is safe in the other direction: the current cleanup leaves any old temporary-looking path it does not own in place, so identify and remove it after the upgrade.

A direct `docker compose up` needs `make secrets` first, because the stack has no inline defaults. `make cleanup` stops the `pi`, `pi-cron` and `pi-db` containers but keeps the containers, volumes and secret files. After `make cleanup-secrets` or deleting `secrets/`, the retained database volumes still hold the passwords from their first initialization, so reset with `docker compose down -v` and then `make run`; regenerated files cannot authenticate against the old volumes.

Production deployments must supply the files from a secret manager, or from an orchestrator that mounts each secret for the runtime identity; never commit them and never fall back to inline compose values. Rotating the credentials that were committed to this repository before this change is an operator action for each deployment, and this repository does not rewrite its git history. After replacing a secret file, recreate its consumers (for example `docker compose up -d --force-recreate pi`) so the mount points at the new file, and keep the data volumes.

### gunicorn environment variables

| Environment Variable | Description | Default |
| :------------------- | :---------- | :------ |
| `GUNICORN_WORKERS_PER_CORE` | Gunicorn workers per CPU core | 1 |
| `GUNICORN_MAX_WORKERS` | Maximum number of workers (cap). If unset, no cap is applied | (unset) |
| `GUNICORN_WEB_CONCURRENCY` | Explicit worker count; overrides the per-core calculation (must be > 0) | (unset) |
| `GUNICORN_HOST` | Gunicorn host, ignored if `GUNICORN_BIND` is set | 0.0.0.0 |
| `GUNICORN_PORT` | Gunicorn port, ignored if `GUNICORN_BIND` is set | 8080 |
| `GUNICORN_BIND` | Gunicorn bind address; overrides `GUNICORN_HOST` and `GUNICORN_PORT` | (unset) |
| `GUNICORN_LOG_LEVEL` | Gunicorn log level | info |
| `GUNICORN_ACCESS_LOG` | Gunicorn access log file (`-` = stdout) | - |
| `GUNICORN_ERROR_LOG` | Gunicorn error log file (`-` = stderr) | - |
| `GUNICORN_GRACEFUL_TIMEOUT` | Gunicorn graceful timeout (seconds) | 120 |
| `GUNICORN_TIMEOUT` | Gunicorn worker timeout (seconds) | 120 |
| `GUNICORN_KEEP_ALIVE` | Gunicorn keep-alive (seconds) | 5 |

The number of workers is calculated as `GUNICORN_WORKERS_PER_CORE` × CPU cores, with a minimum of 2. If `GUNICORN_MAX_WORKERS` is set, the count is capped at that value. `GUNICORN_WEB_CONCURRENCY` overrides the whole calculation and must be greater than 0.

This image pins Gunicorn 27.0.1. Since Gunicorn 27.0.0, requests with a `Transfer-Encoding` value that does not end in `chunked` (such as `identity` or `gzip` alone) receive HTTP 400, and overlong request lines receive HTTP 414 (they received 400 with 26.2.0). Valid chunked bodies and normal `Content-Length` requests still reach the application. Before promotion, follow the [proxy request check in the release runbook](docs/release-runbook.md#promotion-and-recovery).

## Maintenance scheduler (`pi-cron`)

The published image provides a second role: when `PI_CRON_MODE=true` the container runs the maintenance scheduler instead of gunicorn. It reads the same rendered `pi.cfg`, database settings and secret files as the web role, runs no lifecycle hook, mount copy, bootstrap, schema upgrade or canary step, and serves no HTTP port. One image, two roles.

**Before the first web start or upgrade**, including `make run` and standalone starts, stop legacy cron, set `PI_CRON_AUDIT_ROTATE=false` on `pi`, and verify a restorable backup. Move all audit settings and explicit opt-outs to the web role before first start, including any file-backed SQLite destination override keys. Review retention before enabling rotation: file-backed SQLite web deployments delete audit rows by default. External audit destinations, including the shipped MariaDB stack, receive the refusal pair, delete nothing, keep their audit rows and need audit backups until SMIT-123. Keep rotation disabled until the destination (file-backed SQLite only) and retention policy have been reviewed. Drain all web owners before changing destination or writer; outside a shared local inode enable only one web replica per destination.

Start the scheduler and its dependencies together after building the image. Use the same `IMAGE` and `IMAGE_TAG` settings for `make build` and `make print-image` if you override either default:

```console
make build
make secrets
image_ref=$(make -s --no-print-directory print-image)
PI_CRON_AUDIT_ROTATE=false PRIVACYIDEA_IMAGE="$image_ref" docker compose --profile cron up -d --no-build pi-cron
```

Compose waits for a healthy `pi-db` and for `pi` to pass its readiness probe before starting `pi-cron`. If `up` returns an unhealthy dependency while web initialization is still progressing, check `docker compose ps`, wait until `pi` reports healthy, then rerun the same command in the same Compose context:

```console
docker compose ps
image_ref=$(make -s --no-print-directory print-image)
PI_CRON_AUDIT_ROTATE=false PRIVACYIDEA_IMAGE="$image_ref" docker compose --profile cron up -d --no-build pi-cron
```

If web initialization fails or the readiness probe keeps failing, inspect `docker compose logs pi` for initialization errors and the container's Docker health state for probe output, resolve the problem, then retry. Use `docker compose ps -a` to see an exited web container; `docker compose ps -a -q pi` prints its ID for `docker inspect`:

```console
docker compose logs pi
docker compose ps -a
docker inspect --format '{{json .State.Health}}' "$(docker compose ps -a -q pi)"
```

Use `up` to apply dependency ordering when starting the stopped stack. For a standalone scheduler, wait for web readiness before starting it. The scheduler still checks database and schema readiness and the web bootstrap marker as described below. Both services mount the same `pi_app_data` volume at `/data/privacyidea`, so the scheduler uses the web role's state and encryption keys; a Compose override of that mount must name both services. The scheduler has its own `hostname` and `PI_NODE_UUID`, so the web node and the `pi-cron` node stay separately registered and selectable in the UI; starting one role does not rename the other. The service disables the image's HTTP `HEALTHCHECK` (the scheduler serves no HTTP); a standalone scheduler container needs `--no-healthcheck` for the same reason.

`make cleanup` stops `pi-cron` with `pi` and `pi-db`. The service has a two-minute `stop_grace_period`: on `docker stop` no new task starts, a running task may finish, and the scheduler exits after it. A task still running when the two minutes end is killed with the container (exit status 137) and is reported unfinished, so only a task that finishes inside two minutes completes.

### Settings

| Environment Variable | Description | Default |
| :------------------- | :---------- | :------ |
| `PI_CRON_MODE` | `true` selects the scheduler role; any other value keeps the web role | `false` |
| `PI_CRON_TASK_TIMEOUT` | Per-task wall-clock limit in seconds | `3600` |
| `PI_CRON_PERIODIC_TASKS` | Enable the every-minute periodic-task run | `true` |
| `PI_CRON_CHALLENGE_CLEANUP` | Enable the hourly challenge cleanup | `true` |
| `PI_CRON_REMEMBERED_DEVICE_CLEANUP` | Enable the 03:00 remembered-device cleanup | `true` |
| `PI_CRON_AUTHCACHE_CLEANUP` | Enable the 03:00 authentication-cache cleanup | `true` |
| `PI_CRON_METRICS_CLEANUP` | Enable the 03:00 metrics cleanup (rows older than 24 hours) | `true` |
| `PI_CRON_CONDITIONAL_ACCESS_PURGE` | Enable the 03:00 IP-block and user-lock purge | `true` |
| `PI_CRON_AUTHLOG_AGE` | Retention of the authentication log in days; unset or `0` keeps it forever | (unset) |

Toggles accept `1`, `true` and `yes` (case-insensitive) as true. Only an absent setting falls back to its default; an invalid non-audit value is reported as `warning: invalid <name>; using <default>` and the default applies. A `PI_CRON_TASK_TIMEOUT` that is not a positive integer or cannot be represented as a bounded monotonic and kernel deadline is reported invalid and falls back to 3600. `PI_CRON_*` is the only environment surface the role adds, and the web role owns audit rotation.

### Tasks and schedule (UTC)

| Task | Schedule |
| :--- | :------- |
| periodic tasks (`privacyidea-cron run_scheduled`) | every minute |
| challenge cleanup | hourly |
| remembered-device cleanup | daily at 03:00 |
| authcache cleanup | daily at 03:00 |
| metrics cleanup | daily at 03:00 |
| IP-block purge | daily at 03:00 |
| user-lock purge | daily at 03:00 |
| authentication-log cleanup | daily at 03:00, only for a positive `PI_CRON_AUTHLOG_AGE` |

Periodic tasks configured in the privacyIDEA web UI start executing once the scheduler runs: each minute it calls `privacyidea-cron run_scheduled`, which runs the tasks whose node name matches this container's `PI_NODE` (from `HOSTNAME`). The shipped `pi-cron` service sets `hostname: pi-cron` and a distinct `PI_NODE_UUID`, so a periodic task is assigned to the scheduler by configuring it for node **`pi-cron`** in the web UI; a task left on another node never runs here, and the web node keeps its own name. A task that is delayed keeps at most one pending occurrence; missed occurrences are not replayed, and a task that shares a tick with the every-minute periodic run is not skipped — both run, one after the other.

### Audit rotation

Audit rotation deletes old rows from the database audit table permanently; it never rotates or truncates a log file. Rotation is restricted to an existing **file-backed SQLite** audit destination: the SQLite main database, or a loaded `PI_AUDIT_SQL_URI` pointing to an existing file-backed SQLite file regardless of the main database vendor. The shipped MariaDB stack and every external (non-SQLite) audit database get no automatic audit rotation, including the default 02:00 UTC run: each eligible Gunicorn worker emits `[pi-cron] audit refused: unsafe destination or engine options` followed by `[pi-cron] start timezone=UTC audit=disabled`, takes no `.pi_audit_rotation.lock`, starts no timer or rotation child, emits no `[pi-cron] task=audit outcome=nothing-to-rotate ...` skip line, leaves audit rows untouched and keeps serving HTTP. External audit rotation is deferred to SMIT-123, which also records the in-process chunked research direction. With no `PI_CRON_AUDIT_AGE`, the run deletes the oldest rows down to `PI_CRON_AUDIT_LOWWATERMARK` when the table exceeds `PI_CRON_AUDIT_HIGHWATERMARK`. With a positive `PI_CRON_AUDIT_AGE`, every row older than that cutoff is deleted and the watermarks are ignored. `PI_CRON_AUDIT_CHUNKSIZE` only limits the batch size. Every run reports what it deleted.

The seven settings below belong on the **web service**. Compose passes an explicitly empty value through and leaves an unset value absent. When the loaded effective audit destination is an existing file-backed SQLite file, a web-only deployment enables rotation by default at 02:00 UTC; an external destination is refused as above. A valid positive `PI_CRON_AUDIT_INTERVAL` takes precedence over the hour, starts one full interval after startup, and runs only on a worker passing all startup checks; a bare number remains whole minutes. Whole-minute intervals report `audit=enabled/every:<minutes>m` (for example `5` or `5m` reports `every:5m`), while other accepted intervals report `audit=enabled/every:<seconds>s` (for example `5s` or `90s`). Production deployments should use an interval of at least 60 seconds; an accepted interval under 60 seconds logs `[pi-cron] warning: PI_CRON_AUDIT_INTERVAL under 60s; production deployments should use at least 1m`. Blank, zero, fractional, malformed or out-of-range intervals warn and fall back to the daily 02:00 UTC schedule even when `PI_CRON_AUDIT_HOUR` is set. Rotation on that fallback schedule still requires a worker to pass all startup checks. An explicit off switch bypasses retention checks. Blank or malformed active retention values or an invalid enable switch disable deletion with `audit refused: invalid rotation arguments`.

| Web environment variable | Meaning | Default |
| :--- | :--- | :--- |
| `PI_CRON_AUDIT_ROTATE` | Enable audit rotation | `true` |
| `PI_CRON_AUDIT_HOUR` | Hour of day (0-23) for audit rotation | `2` |
| `PI_CRON_AUDIT_INTERVAL` | Duration such as `5s` (seconds), `6h`, `90m` or `2d`; a bare number remains minutes; takes precedence over `PI_CRON_AUDIT_HOUR` | (unset) |
| `PI_CRON_AUDIT_HIGHWATERMARK` | Rotate when the audit table holds more rows than this | `50000` |
| `PI_CRON_AUDIT_LOWWATERMARK` | Keep this many newest rows after rotation | `25000` |
| `PI_CRON_AUDIT_AGE` | Delete audit rows older than this many days; replaces the watermarks | (unset) |
| `PI_CRON_AUDIT_CHUNKSIZE` | Delete in chunks of this size (batch size only) | (unset) |

One Gunicorn worker reads the loaded Flask configuration. Direct SQL audit is eligible. A container writer needs a normalized writer list containing the exact SQL module and a literal true `PI_AUDIT_CONTAINER_WRITE_INPUT_VALID` computed before filtering raw input. Configure the container reader too. A missing reader prevents backend construction, and missing writers fail before reader lookup. A complete override with an empty list can construct with zero writers and silently lose ordinary audit events. A non-SQL or malformed writer configuration produces a disabled summary and `nothing-to-rotate`; an external destination produces only the two-line startup refusal and no skip line.

Mount a modified `/opt/templates/pi-config.template`, ship one in a derived image, or set `PRIVACYIDEA_CONFIGFILE` to a mounted complete configuration. Startup regenerates `$PI_CFG_DIR/$PI_CFG_FILE`; edits to that file in a volume are overwritten. The shipped template retains key defaults under `PI_DATA_DIR`. It renders the reader, the normalized import list and the original input validation result. It omits `PI_AUDIT_SQL_URI` and `PI_AUDIT_SQL_OPTIONS`. Setting either solely in the raw environment still leaves the main database as the effective destination: an existing file-backed SQLite main database rotates, while an external main database is refused with the pair above and is never substituted for a refused override. An absent `PI_AUDIT_SQL_OPTIONS` selects `SQLALCHEMY_ENGINE_OPTIONS` (empty mapping by default); an explicit empty mapping is accepted, while null or non-mapping values are rejected. Only existing file-backed SQLite destinations are accepted; missing, relative, in-memory and native in-memory SQLite targets are refused before the lock with the unsafe-destination pair and create no file. SQLite readiness resolves relative paths against the app instance directory, preserves literal-percent plain paths versus native lowercase `file:` URIs, and refuses native in-memory URIs before converting them to file-backed read-only opens.

Destination refusal happens before the lock is attempted, so an external, missing, relative or in-memory destination creates no lock file and starts no timer. An accepted destination makes the owning worker hold an empty mode-0600 regular file named `.pi_audit_rotation.lock` in `PI_DATA_DIR`, owned by the runtime user. Workers open it without following links or truncating it and refuse unsafe files without repairing them. A read-only mount requires a pre-provisioned file. Outside a shared local inode, enable only one web replica per destination. Drain all owners before changing the writer or destination. After an abrupt worker death the child keeps the lock until exit or its original deadline. A refused replacement stays disabled. Check and stop the old container before restarting the intended owner. Leave the lock file in place.

The web service has three minutes of stop grace. An active run drains within Gunicorn's remaining graceful timeout (120 seconds by default). If that expires, Gunicorn kills the worker and the container can exit 0 with an unfinished line and an unknown deletion count. A shorter Docker grace can instead force exit 137. The scheduler has its own two-minute grace.

### Single instance

The scheduler holds a non-blocking `flock` on `/data/privacyidea` for its lifetime. A second scheduler against the same data directory runs no task, reports `refused: another instance holds the scheduler role` (without naming a holder) and exits 1; the first instance is unaffected. The descriptor is private to the scheduler and there is no lock file, holder record or stale-lock cleanup.

The guarantee covers containers on one Linux host that share the same local data directory inode, including a Docker local volume at `/data/privacyidea`, even when the database is external. Different volumes on the same host, database-only sharing across hosts and network filesystems are outside the guarantee: run exactly one scheduler per shared database there, and coordinate manual maintenance commands yourself.

### Readiness and rollback

The role runs no task until one read-only check has confirmed the core privacyIDEA tables exist and the database is reachable, and the web role's bootstrap marker exists (or `PI_SKIP_BOOTSTRAP=true` delegates setup to the operator). Each failure exits 1 before the start line with `refused: privacyIDEA schema missing`, `refused: database unavailable`, `refused: database readiness probe exceeded 30s` or `refused: web bootstrap incomplete`.

To roll back, disable web rotation and drain all web instances, then restore the previous image and Compose definitions. Keep legacy cron stopped or its audit task disabled. Preserve volumes, keys and secrets. The old settings record and empty lock file are inert. Restore a backup to recover deleted rows.

The web audit rotation check exercises SQLite rotation and refuses an external MariaDB audit destination with unchanged SQLite and MariaDB rows; the scheduler check exercises web-independent maintenance tasks. External audit rotation is deferred to SMIT-123, which also records the in-process chunked research direction; external-database deployments keep their audit rows and should retain audit backups because nothing rotates them automatically.

## Providing Files to the Container

The privacyIDEA container uses the files you provide to execute the following use cases:

- Configure PrivacyIDEA with configuration files
- Run scripts

All of the use cases can be triggered on container creation when the container finds files in specific folders within key container folders.

### Key Container Folders

- /mnt/privacyidea
- /usr/local/privacyidea/scripts

The Container Lifecycle and API specifies the scanned subfolders, the phases in which the container scans them, and the actions taken on their files.

You can provide files to the container in several ways.

### Ways to Provide Files

- [Bind mounts](https://docs.docker.com/storage/bind-mounts/)
- [Volumes](https://docs.docker.com/storage/volumes/)
- [Using docker cp](https://docs.docker.com/engine/reference/commandline/cp/)

All of the use cases require making files available on container creation. Bind mounts and volumes accomplish this. Applying config files can be accomplished on container creation using bind mounts and volumes, or at run time using docker cp.

Bind mounts are used in the examples here as they are simpler than volumes for providing files. As you prepare files for mounting to a container, it’s helpful to organize them in a way that’s easiest for you to manage. Bind mounting to privacyIDEA containers, organizing files, and using docker cp are covered here.

Scripts under `/mnt/privacyidea/scripts/*.sh` are sourced into the entrypoint shell, not run in a subshell. A script that calls `exit` terminates container startup; a failing command aborts startup because the shell uses `set -e`; exported variables are available to later stages.

### Bind Mount Format

You can specify any number of bind mounts to a docker run command. Each bind mount follows this format:

```bash
-v [source path in host]:[destination path in container]
```

The bind mount source can be any folder path or file path in the host. The bind mount destination can be any folder path or file path in the container.

### Scanned Container Folders

The container scans these folders.

- /mnt/privacyidea/files (all files and subfolders are scanned)
- /mnt/privacyidea/scripts
- /usr/local/privacyidea/scripts/pre-configure
- /usr/local/privacyidea/scripts/pre-startup

## Container Lifecycle and API

At a high level, the container starts gunicorn with privacyIDEA deployed on it. Additionally, however, the container entry point provides an API for executing these use cases:

- Invoking scripts

The container provides an API for triggering and configuring these use cases. It executes the use cases in different phases of its lifecycle.

### Lifecycle

After you create a container in an environment, the container entry point executes the following lifecycle phases in that environment:

  1. Pre-configure: Runs user-provided scripts before configuring privacyIDEA.
  2. Configure: Prepares for running privacyIDEA.
      1. Set Python's runtime environment.
      2. Run user-provided scripts.
  3. Pre-startup: Runs user-provided scripts before starting privacyIDEA.
  4. Encryption key verification: Records the encryption-key canary when it is absent and verifies it against the configured key (see below).
  5. PrivacyIDEA startup: Launches privacyIDEA.

### Readiness healthcheck

The image declares a `HEALTHCHECK` and the `pi` service mirrors it in Compose. `/usr/local/bin/privacyidea_healthcheck.sh` requests `/healthz/readyz` on the listener the entrypoint serves: HTTPS on `PI_SSLPORT` (default 8443) when both `/etc/privacyidea/server.key` and `server.crt` exist, otherwise HTTP on `GUNICORN_PORT` (default 8080), with a nonempty `GUNICORN_BIND` overriding either port. It issues one loopback GET with a 4 second client timeout and exits 0 only on HTTP 200.

The probe reports web readiness without controlling the web container's own startup or restart or replacing the Gunicorn handoff. Compose consumes that health status to order dependent services, including the scheduler and the optional proxy. An unsupported listener — a Unix socket, or a host outside `0.0.0.0`/`127.0.0.1` — is refused rather than guessed, and the operator supplies a matching probe.

### Encryption key verification

Before gunicorn starts, the entrypoint records and verifies an encryption-key canary: a fixed known plaintext encrypted with the configured encryption key and stored in the privacyIDEA configuration table under the reserved key `__enckey_canary_v1`. The canary is written once, when it is absent, and an existing row is never replaced.

| Canary outcome | Exit status | Container |
| :-- | :-- | :-- |
| The stored canary decrypts to the known plaintext | 0 | privacyIDEA starts and serves |
| No canary exists | 1 | It logs a warning, privacyIDEA starts, and the next start records the canary |
| The canary does not decrypt, or the check cannot complete | 2 | The container exits before gunicorn starts and never serves readiness |

A refusal that says `The encryption key does not match the database canary` means the key file (`PI_ENCFILE`, by default `/data/privacyidea/keys/encfile`) is not the key this database was built with, so the tokens in that database cannot be decrypted. The container refuses to serve instead of running a system that silently fails to decrypt tokens. You can run the check by hand inside an initialized container with `/usr/local/bin/enckey-canary.py verify` (or `install` to record a missing canary).

A deployment upgraded from an image that recorded no canary records one on its first restart with this image, and later starts are verified against it. A key that was swapped *before* that first canary-enabled start becomes the recorded reference and is not detected; the canary can only attest to the key present when it was written.

Startup behaviour around the check:

- A database that was never initialized cannot hold a canary, so a container with `PI_SKIP_BOOTSTRAP=true` over an empty database refuses to start. `PI_SKIP_BOOTSTRAP` skips bootstrap only; it does not skip the canary check.
- An unreachable database, an unreadable or missing effective configuration file (`PRIVACYIDEA_CONFIGFILE`, else `${PI_CFG_DIR}/${PI_CFG_FILE}`), a configuration file whose evaluation fails, or a failing encryption module refuses startup at the canary step with status 2, before privacyIDEA starts. The exit status is per stage: a database outage that a configured `PI_AUTO_UPDATE` schema upgrade reaches first keeps that step's existing status 1, and privacyIDEA still does not start.
- Neither the container nor the reference compose files set a restart policy, so Docker's default (`no`) leaves a refused container stopped. To make a temporary outage delay startup instead of leaving the service down, configure a restart policy, for example `restart: unless-stopped`; without one, start the container again after the cause is fixed. Changing the compose stack is outside this change.
- privacyIDEA filters instance-internal `__` keys in `pi-manage config export` and `pi-manage config import` on the versions this image installs (3.14.1 and later), so one instance's canary is neither exported nor imported. Images built from privacyIDEA `3.14` exactly lack that filter: prefer 3.14.1 or later for configuration transfers.

Recovery:

- A refusal after restoring a key volume from another backup is fixed by restoring the key volume that belongs to this database. Do not delete the canary to get past the refusal: the next start would record the wrong key as the baseline.
- A missing canary (status 1) is recorded on the next start, or immediately with `/usr/local/bin/enckey-canary.py install`.
- If a configuration import from a privacyIDEA `3.14`-exact instance inserted or replaced this instance's canary, stop the container and take a safety copy of the current database. Restore the original canary row from the known-good pre-import backup of this database when one exists. Only when no pre-import backup exists, delete the imported row after confirming its provenance and independently confirming that the mounted keys belong to this database; deleting it against an unverified key makes the next start record that key as the baseline. The safety copy taken now holds the imported (possibly foreign) row and is not a source for the original canary. Only an importer at exactly `3.14` can accept the row: `3.14.1` and later skip instance-internal `__` keys on import.

### API

The container entry point scans the following container folders for files and uses those files to configure the container and privacyIDEA and to act on privacyIDEA.

- /mnt/privacyidea
- /usr/local/privacyidea/scripts

The key folders above have subfolders that are designated for specific actions. The subfolders, the actions taken on their files, and associated use cases are listed in lifecycle phase order in the following sections.

## Backup and restore

`make backup` captures a deployment's database, its keys and the secret files a restore needs into one verified archive, and `make restore` installs a SQLite archive again. The keys live under `/data/privacyidea/keys/` (`encfile`, `private.pem`, `public.pem`) on the same volume as the SQLite database, or beside an external database; a database and its keys are useless apart, so the archive always holds both.

**Restore is SQLite only.** An archive built for `mariadb`, `mysql` or `postgresql` is verified and then refused by name, and `--force` does not clear that: writing a live external database needs an import path whose command boundary is a design decision of its own, and external-database restore is a separate change. An external-database deployment can still be **backed up** (the logical dump), and its archived secrets can be seeded with `--secrets-only`; its database and keys cannot be restored until that change lands.

The tooling runs on the host and needs `docker` with the compose plugin, `jq`, `tar` and `sha256sum`. `age` is needed only for `--encrypt` and for restoring a `.age` archive; it is not installed in the image.

Follow the [backup and restore procedure](docs/backup-restore.md) for the step-by-step drain, target selection and recovery instructions.

### Prerequisites

- Every writer is **stopped and stays stopped** until the run ends: every web service, the scheduler and any project container sharing the data mount. With several web services, stop all of them, not only the selected one. On the shipped stack that is `docker compose stop pi pi-cron`. This also applies to `--secrets-only`, and `--force` does not bypass it. Unrelated services can stay up.
- The right deployment is selected. `PI_COMPOSE_FILE` selects another compose file, for example `PI_COMPOSE_FILE=example/docker-compose-posgresql.yml`, and `--app-service` selects the web service when a stack defines several.
- An external database service is running **for a backup** and is granted the application's database password secret. It is the service named like `PI_DB_HOST`, or the one given with `--db-service`.
- The data volume is fresh or operator-owned. A volume owned by another UID fails startup, so restore refuses to write one that the application user cannot write.
- `secrets/` is populated by `make secrets` (or the equivalent) before the first backup, because the archive reads the host secret files.
- `backups/` is owned by the invoking user and readable by none else; a directory group or others can read is refused.

**`docker compose stop`, not `docker compose down`.** The scripts find the data volume through the application container, so that container must still exist. The root stack mounts the named volume `pi_app_data` at `/data/privacyidea`; `docker compose down` removes the container but keeps that volume, and `docker compose create pi` recreates a container on it without running bootstrap. The PostgreSQL example declares no mount there and gets the image's anonymous volume, which `docker compose down` leaves unattached: a new container gets a different, empty one. A stack that was never started needs the same `docker compose create`. A root deployment created before `pi_app_data` existed must follow [Moving legacy app state](docs/app-state-migration.md) first.

### Commands

```bash
make backup                                  # write backups/privacyidea-backup-<UTC timestamp>.tar.gz
make backup ARGS="--encrypt"                 # the same, encrypted with age (needs AGE_RECIPIENT)
make restore FILE=backups/privacyidea-backup-20260101T000000Z.tar.gz
make restore FILE=backups/<archive>.age ARGS="--identity /path/to/age.key"
make restore FILE=backups/<archive> ARGS="--force"   # replace a differing key or secret file
make restore FILE=backups/<archive> ARGS="--secrets-only"   # install only the verified archived secrets
make backup ARGS="--app-service pi --db-service pi-db"      # name the services when they cannot be inferred
```

`--secrets-only` verifies the whole archive and installs only `pi_secret_key`, `pi_pepper` and, when the archive carries one, `pi_db_password`, without needing an application container or a database; writers that do exist must be stopped. It works for any archive vendor, so a rebuilt external-database host can seed the archived credential before a fresh database initializes — even though this change does not restore that database.

`AGE_RECIPIENT` is an `age` recipient (`age1...`) and `AGE_IDENTITY` (or `--identity`) the matching identity file; both are operator values and never repository credentials. `make backup` prints the archive it wrote.

The archive holds `privacyidea.db` for SQLite or `database.sql` (a logical dump) for an external database, `keys/encfile`, `keys/private.pem`, `keys/public.pem`, `data/.privacyidea_initialized` (the bootstrap marker) and `MANIFEST`. It also holds `secrets/pi_secret_key` and `secrets/pi_pepper` and, for an external database, `secrets/pi_db_password`: a database restored without the application secret and pepper cannot be decrypted or logged into, so they travel with it. `secrets/pi_admin_password` is deliberately **not** archived, because the restored database already holds the admin and its pepper-bound password. Restore writes the archived secret files back to the host paths the rendered stack maps, recreates a lost `secrets/` as `0700`, and keeps each file at the `0644` mode `make secrets` produces.

The `MANIFEST` records the format version, the database vendor, the creation time, the privacyIDEA version and one SHA-256 per member. Those checksums prove **integrity, not authenticity**: they catch corruption and a tampered member, but they do not prove who produced the archive. Take an archive only from custody you trust, or authenticate it independently, before restoring it: `age` provides confidentiality, not authorship, and a substituted archive with a valid manifest would otherwise pass every guard. No archive member is ever executed as a command or passed as a client argument: this change loads no dump at all. The logical dump in an external-database archive is evidence for the separate change that will restore it.

Restore does **not** upgrade the schema. The image defaults `PI_AUTO_UPDATE` to `false`, so an older archive is installed unchanged; enable `PI_AUTO_UPDATE` for the first start when the image is newer than the archive, and the upgrade runs there.

### Supported databases

**Backup:** `sqlite`, `mariadb`, `mysql` and `postgresql`. **Restore:** `sqlite` only. The vendor, endpoint and password file are read from the rendered stack, so `PI_COMPOSE_FILE` makes the PostgreSQL example usable for backups without editing it. The dump runs with the client of one running service: the one named like `PI_DB_HOST`, or the one given with `--db-service`, which need not be the database server itself. Before the password is sent, that service must be granted the web service's exact database password secret and have it mounted. The password is kept in a private directory created for the run, removed afterwards, and never reaches a command line. Nothing here loads a dump.

### Refusals

Every one of these writes nothing and exits non-zero, naming what to do:

| Refusal | What it means |
| :-- | :-- |
| `service ... is running` (or `paused`, `restarting`) `...; stop it first` | A web, scheduler or same-mount container can still write the deployment. Stop every service it names, for example `docker compose stop pi pi-cron`. |
| `writers cannot be established` | A project container could not be inspected. Retry once no other compose command is running. |
| `no application container exists` | The stack has no container, so the data volume cannot be named. Create one without bootstrap: `docker compose create <app>`. |
| `several application containers` | The web service has more than one container. Keep only the one that holds the data. |
| `several web services ... define PI_DB_VENDOR` / `no service ... defines PI_DB_VENDOR` | The rendered stack does not identify exactly one web service. Select one with `--app-service`. |
| `is not a service` / `is a scheduler` | The service given with `--app-service` or `--db-service` does not exist in the stack or has the wrong role. |
| `has no mount at /data/privacyidea` / `several mounts for its data` / `unsupported type` / `mounts a subpath` | The web container does not have exactly one volume or bind mount for its data. |
| `... but <file> declares ...` | The web container's data mount differs from the compose file. Select the file the container was created from, or recreate it with the intended data. |
| `no service ... is named like PI_DB_HOST` | Select the service that runs the dump client with `--db-service`. |
| `the external database service ... is not running` / `has no container` / `several running containers` / `has no usable ...` | The dump needs exactly one running container that has the dump client. |
| `is not authorized for the database credential` | The database service does not hold the application's database password secret, so the password is not sent to it. Grant the secret and recreate the container. |
| `could not create a private directory for the database client file` | The client container cannot create a private directory under `/tmp`, so the password is not sent. Make `/tmp` writable there. |
| `--db-service does not apply` | The deployment uses SQLite, which is read from the data mount. |
| `archive verification failed` / `is missing its required member` / `format version ... is not supported` | The archive is corrupt, incomplete or from a newer format. |
| `absolute path` / `parent-directory segment` / `symbolic-link` / `hard-link` | The archive is crafted or damaged; it is refused before anything is extracted. |
| `differing key file` | The target deployment uses a different encryption key. `--force` replaces it only when you intend to; a differing key means the archived tokens and the installed one disagree. |
| `differing secret file` | An existing secret file differs from the archived one; `--force` replaces it. |
| `requires age` / `requires AGE_RECIPIENT` / `requires an age identity` | Encryption was requested without its tool, recipient or identity. |
| `another run holds backups/.lock` | A backup or restore is running, or an interrupted one left the lock. If no run is active, remove it by hand: `rm -rf backups/.lock` (there is no staleness test). |
| `is accessible by group or others` / `is not owned by the invoking user` | `backups/` is not private; run `chmod 700 backups` and own it as the invoking user. |
| `cannot be read as the application user` | The installed key files exist but the application user cannot read them, so a differing key cannot be compared; fix the volume ownership before restoring. |
| `must run as the unprivileged operator` | Do not run restore with host root; the only privileged step is a `--user 0` helper container. |
| `this change restores SQLite archives only` | The archive was built for an external database. Use `ARGS="--secrets-only"` for its secret members; external-database restore is a separate change, and `--force` does not bypass this. |
| `does not decrypt the archived database` | The archive's key does not match its database. Nothing is written: the pair is proven in a throwaway volume before the restore commits. |
| `could not determine whether the data volume holds key files` / `the key metadata lookup failed inside the helper` | The probe could not establish whether keys exist (a denied or failing lookup, e.g. a root-squashed mount). That is never treated as an empty volume; fix the mount or restore into a fresh volume. |

### Recovering a rebuilt host

When both the data volume and the host's secret files are gone, recover a **SQLite** deployment in this order. It needs no `--force`, because nothing conflicting exists yet. If the project still has web or scheduler containers, stop them first with `docker compose stop pi pi-cron`; start the scheduler only after step 5 reports ready:

```bash
make restore FILE=backups/<archive> ARGS="--secrets-only"   # 1. seed the archived credential
make secrets                                               # 2. the files the archive does not carry
docker compose create pi                                   # 3. an empty data volume, no bootstrap
make restore FILE=backups/<archive>                        # 4. the plain restore
docker compose up -d pi                                    # 5. start and check /healthz/readyz
```

Step 2 recreates `secrets/` entries the archive does not carry (the admin password, the database root password, the WordPress secrets); the regenerated `pi_admin_password` is unused, because the restored bootstrap marker makes the start skip bootstrap. Step 3 creates the container and its volume **without** running bootstrap, so the volume is genuinely empty and the differing-key gate does not fire.

An **external-database** host can take steps 1 and 2 (its archived secrets, so a fresh database initializes with the right credential), but this change does not restore its database and keys; the runbook says so rather than promising a recovery it does not perform.

`--force` is for the other case: a deployment that already holds different keys or secrets. It replaces them. Restore is destructive, so take a backup before running it.

The restored tree is owned by the deployment's runtime user (`nobody:nogroup`), and the three key files are installed owner-read-only (`0400`); an ownership mismatch is the one cause of a startup refusal after an otherwise clean restore. Deleting the tooling later leaves an already-restored deployment working: the image and its startup path are unchanged.

Restore validates the archived key against the archived database in a throwaway volume before writing anything, records which components it actually wrote, and rolls the secret files and volume back if a later step fails. Each recovery step is verified: a rollback that cannot be confirmed is reported as failed, and the saved originals are named (`backups/privacyidea-rollback-<UTC>/` and the volume snapshot) instead of claiming nothing was replaced.

### Relation to the encryption-key canary

The canary detects a key that does not match the database; it cannot undo the loss. Restore is the recovery that makes the canary's refusal actionable: restore the archive that holds both the database and its keys, and never delete the canary row. Restore runs the image's own `enckey-canary.py verify` against the restored state and fails if the archived key does not decrypt the archived database.

## Contributing

We'd love for you to contribute to this container. You can request new features by creating an issue, or submitting a pull request with your contribution.

## Change flow

This repository uses OpenSpec for spec-driven changes. Behaviour is described in `openspec/specs/`; a change is a folder under `openspec/changes/<change-id>/` with a proposal, delta specs, tasks and (when the change needs one) a design. `openspec/config.yaml` declares the project context, the artifact rules, the checks that provide evidence and the steps that run after a merge.

Changes come in three sizes:

| Size | Use it for | Path |
| --- | --- | --- |
| **Direct** | A behaviour-restoring bug fix, typo, dependency bump, config change or tests for existing behaviour, with no change to what the specs say. | Branch, PR, Verify, In Review. No change folder. |
| **Standard** | New or changed behaviour with a clear shape: one or a few capabilities, no new architecture. | Proposal → Proposal Review → Apply → Verify → In Review → Archive. |
| **Large** | Cross-cutting work, new architecture, an unclear problem, or an infra/security surface across several capabilities. | Explore first, then one artifact at a time (proposal, specs, design, tasks) → Proposal Review → Apply → Verify → In Review → Archive. |

Every Standard or Large change follows the same order, on one branch (`openspec/<ISSUE-KEY>-<change-id>`) and one **draft** pull request:

| Stage | What happens | Commands and entry points |
| --- | --- | --- |
| **Proposal** | The change folder and its artifacts are created. | `/openspec-propose "<idea>"` for Standard; `/openspec-new-change` then `/openspec-continue-change` for Large. Validate with `bash tools/openspec/run.sh validate --all --strict`. |
| **Proposal Review** | The maintainer approves the proposal or sends it back. | — |
| **Apply** | The implementation lands; each finished task is ticked in `tasks.md`, and the declared checks are recorded. | `/openspec-apply-change <change-id>`, then the checks below. |
| **Verify** | Every scenario is mapped to its evidence; code review and the triggered Security/DevOps reviews run. | `/openspec-verify-change <change-id>`. |
| **In Review** | The Coordinator marks the pull request ready for review; the maintainer accepts or sends it back. | — |
| **Archive** | The delta specs are merged into `openspec/specs/` and the change folder moves to `openspec/changes/archive/`, in the same pull request. | `bash tools/openspec/run.sh archive <change-id> --yes`, then both validation commands below. |

One change means one branch and one pull request: proposal, apply, verify fixes and archive all land there. Only the Coordinator marks a pull request ready for review, and only the maintainer merges.

The stage commands are the committed OpenSpec skills in `.agents/skills/` (exposed at `.claude/skills/`). They call `openspec` from `PATH`, so put the pinned binary first instead of letting a host-global copy win:

```sh
export PATH="$PWD/tools/openspec/node_modules/.bin:$PATH"
```

### Provisioning and validation

The CLI is pinned through the committed lockfile (`tools/openspec/package.json` and `package-lock.json`) and CI runs it on Node 22.24.0 — the smallest exact release that meets the lockfile's `>= 22.20.0` engine floor. Install it from the repository root:

```sh
npm ci --prefix tools/openspec
```

`bash tools/openspec/run.sh <arguments>` is the shortcut used by the declared checks: it resolves the pinned binary relative to the script, installs it from the lockfile with engine enforcement when `tools/openspec/node_modules` is absent or stale, then runs it. The install, its npm cache and its logs stay inside the git-ignored `tools/openspec/` paths, and a failed install exits non-zero:

```sh
bash tools/openspec/run.sh --version
```

The `OpenSpec validation` CI job installs the lockfile with engine enforcement, audits it, and runs:

```sh
npm ci --engine-strict --prefix tools/openspec
npm audit --omit=dev --prefix tools/openspec
bash tools/openspec/run.sh validate --all --strict
bash tools/openspec/run.sh validate --archived
```

The 21 declared `checks:` entries in `openspec/config.yaml` are the evidence set for a change. Run them from the repository root. Use Node 22.24.0 and run `npm ci --engine-strict --prefix tools/openspec` before `test-wiring` and `release-workflow-wiring` on a clean checkout. Image-dependent checks need `make build IMAGE=privacyidea IMAGE_TAG=test`; the backup/restore suite also needs jq; `backup-restore-mariadb` is amd64-only; `pi-cron` is local-only and not a pull-request CI step. The web audit rotation check additionally requires the pinned runner host toolchain (Bash, Python 3, curl, tar, gzip, xz, sha256sum, mktemp, mv, ln, readlink, dirname, basename, cat, grep, sed and timeout; first use fetches the four pinned archives and later runs use the cache), Docker, the built `privacyidea:test` image, and a preloaded MariaDB fixture image selected by `MARIADB_IMAGE` (default `mariadb:10.11`; an explicit override must already exist locally). The suite never pulls either image; CI pre-pulls `mariadb:10.11` before its step on both architecture legs.

```sh
bash tools/openspec/run.sh validate --all --strict
bash tools/openspec/run.sh validate --archived
node tools/openspec/check-wiring.mjs
bash tools/bats/run.sh tests/unit/release-input.bats
bash tools/bats/run.sh tests/unit/release-promotion.bats
bash tools/bats/run.sh tests/unit/healthcheck-probe.bats
bash tests/test-release-refs.sh
node tests/check-release-workflow-wiring.mjs
bash tests/test-compose-secrets.sh
bash tools/bats/run.sh tests/render/compose-hardening.bats
bash tools/bats/run.sh tests/render/compose-hardening-cases.bats
make test-structure
bash tests/test-db-uri-encoding.sh
bash tools/bats/run.sh tests/runtime/compose-hardening.bats
bash tests/test-enckey-canary.sh
bash tools/bats/run.sh tests/runtime/auto-update.bats
bash tools/bats/run.sh tests/runtime/web-audit-rotation.bats
bash tests/test-backup-restore.sh
env BACKUP_RESTORE_VENDOR=mariadb bash tests/test-backup-restore.sh
bash tests/test-pi-cron.sh
make test-integration
```

### Test harness and tiers

Tests run through the pinned bats harness in `tools/bats/` (`manifest`, `run.sh`, `report.py`): `bash tools/bats/run.sh <suite>` verifies and caches the four reviewed upstream archives under the git-ignored `tools/bats/.cache/`, extracts a private tree per run and reports named TAP scenarios. `tools/bats/report.py` validates a JUnit run against the suite's single-line literal `@test` declarations and preserves the runner status. Shared helpers live in `tests/helpers/load.bash` (tool/Compose/image prerequisites, owned listeners and source-only runtime helper loading), `tests/helpers/compose.bash` (`check_inventory`, `check_render`, `check_health` predicates) and `tests/helpers/runtime.bash` (owned built-image runtime fixtures, seeding, row reads, bounded readiness diagnostics and cleanup); a suite uses those helpers and never copies or invokes another suite (the Compose integration driver/provisioned API pair is the recorded exception).

| Tier | Make target | Suites | Prerequisites |
| --- | --- | --- | --- |
| unit/host | `make test-unit` | `tests/unit/release-input.bats`, `release-promotion.bats`, `healthcheck-probe.bats`, `tests/test-release-refs.sh`, `tests/check-release-workflow-wiring.mjs` plus `test-wiring` | Bash, Git, jq, curl, Python 3, Node 22.24.0 with `npm ci --engine-strict --prefix tools/openspec`; no Docker daemon |
| render | `make test-render` | `tests/test-compose-secrets.sh`, `tests/render/compose-hardening.bats`, `compose-hardening-cases.bats` | Bash, Docker Compose 2.24+, Git, jq, Python 3; no image |
| structure | `make test-structure` | `structure-tests.yaml` via `container-structure-test` | `container-structure-test` and a built test image |
| runtime | `make test-runtime` | `tests/runtime/compose-hardening.bats`, `tests/runtime/auto-update.bats`, `tests/runtime/web-audit-rotation.bats` (five named scenarios), plus the canary, backup/restore, DB-URI and pi-cron scripts | Docker daemon, Compose 2.24+, jq, Python 3, the pinned runner host toolchain for Bats (including timeout), a built `privacyidea:test` image and a preloaded `MARIADB_IMAGE` fixture (default `mariadb:10.11`; the suite never pulls either image); MariaDB backup-only runs only on amd64 |
| integration | `make test-integration` | `docker-compose-test.yml` (`run-tests.sh` + provisioned API script) | Docker daemon, Compose 2.24+, local SUT image and the digest-pinned `alpine` helper image; uses `--pull never`, so it never builds or pulls the SUT image |

`make test` runs the five tiers serially in that order and stops at the first failure. Test targets default `IMAGE=privacyidea` and `IMAGE_TAG=test` (`TEST_IMAGE=privacyidea:test`), accept an explicit `IMAGE`/`IMAGE_TAG` override, pass `IMAGE` to scripts and `PI_IMAGE` to the integration stack, and are separate from the non-test targets' owner-based `IMAGE` and `IMAGE_TAG=dev` defaults. `make test-integration` inspects the local SUT image before starting Compose, refuses a missing image or an older/unavailable Compose with a named error, uses a unique Compose project and `--pull never`, and removes its project volumes on exit or interrupt. Because it never pulls, CI fetches the digest-pinned `alpine:3.24` SUT helper image explicitly before running the target.

To add a test for a behaviour change, choose the tier that can exercise it, add a `@test "…" {` scenario in that tier's bats suite (or a legacy script while its migration is pending), use the shared helpers and existing fixture patterns, and wire the entry point into `openspec/config.yaml` and the matching pull-request CI job. A new declared check must also be registered in the guard's `EXPECTED_JOB` map (or `LOCAL_ONLY_CHECKS` for an intentionally local-only check) in `tools/openspec/check-wiring.mjs`. `node tools/openspec/check-wiring.mjs` is the declared `test-wiring` guard and fails when a tracked test is orphaned, renamed, nested, linked, disabled or missing a matrix leg. Known guard limit (recorded as a maintainer follow-up): Make recipe bodies and tier membership are not structurally validated; the CI-step/target checks and `make test` in CI cover most of the risk.

`openspec validate --all --strict` exits non-zero on an invalid change or spec, and `openspec validate --archived` checks the archived change set.

The wrapper keeps the install only while it matches the committed `package.json` and `package-lock.json`; when either changes it reinstalls, so a tree from an older lockfile is never executed. This repository declares no `post_merge:` step, so nothing runs unattended after a merge and the close-out is merge confirmation.

Upgrading the CLI is its own change: bump the version in `tools/openspec/package.json`, regenerate `tools/openspec/package-lock.json` with `npm install --prefix tools/openspec`, commit both files together, and re-check the engine floor against the Node pin.

### Reverting a merged change

Before a change's pull request merges, reverting it is a draft-branch operation: reset or force-push the branch to drop the unwanted commits (or open a fresh branch from `main`), with nothing to restore on `main` itself.

After a change has merged, revert it with one ordinary revert pull request against `main` reverting the merge commit (`git revert -m 1 <merge-sha>`), never a force-push or a hand edit of the working tree. Size the revert like the original change and never Direct, since undoing an approved change is itself a change to what the specs say; re-run `bash tools/openspec/run.sh validate --all --strict` on the reverted tree before merging the revert. A revert only needs to restore the files the original change actually touched — check with `git diff <merge-base>..<merge-sha> --stat` — so an unrelated change that merged in between (for example another change's CI or wiring repair) is left alone as long as the two changes did not touch the same paths. Git-ignored cache paths such as `tools/bats/.cache/` are never tracked, so a revert neither needs to clean them nor is affected by their presence.

## Persistence

The root `docker-compose.yml` mounts the named volume `pi_app_data` (`<project>_pi_app_data`) at `/data/privacyidea` on both `pi` and `pi-cron`. It holds the encryption and audit keys, the bootstrap marker, the role locks and, with SQLite, the database. It survives `docker compose stop`, `down` and `up --force-recreate`; `docker compose down -v` deletes it together with the database volumes. To use another volume or a bind mount, override `/data/privacyidea` on both services.

**Upgrading an existing root deployment:** earlier versions declared no mount, so the state is in an anonymous volume or your own bind mount. Follow [Moving legacy app state to the explicit Compose mount](docs/app-state-migration.md) before starting the updated stack, or it starts on an empty volume.

The image declares `/data/privacyidea` as a volume, so a standalone `docker run` without a mount, and the PostgreSQL example, still get an anonymous volume that a replacement container does not reuse. Mount a named volume there to keep the state.

The image chowns `/data/privacyidea` and `/etc/privacyidea` to `nobody` at build time. Bind mounts and reused named volumes do not inherit this ownership. If a mount is owned by another UID, `nobody` cannot write: SQLite startup fails with `PI_DATA_DIR ... is not writable`, and external-DB key/config writes fail. Use a fresh named volume, which copies ownership on first use, or pre-chown a bind mount to the `nobody` UID.

## Star History

<a href="https://star-history.com/#kheeklab/privacyidea-docker&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=kheeklab/privacyidea-docker&type=Date&theme=dark" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=kheeklab/privacyidea-docker&type=Date" />
    <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=kheeklab/privacyidea-docker&type=Date" />
  </picture>
</a>
