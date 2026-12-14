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

Generate the development secrets and start the stack:

```console
make run
```

`make run` builds the image, creates any missing file under the git-ignored `secrets/` directory and starts the privacyIDEA stack with Compose. Log in at <http://localhost:8080> as **admin**, with the password stored in `secrets/pi_admin_password`.

`pi` publishes its plain-HTTP port on the host loopback only (`127.0.0.1:8080`), so the stack serves <http://localhost:8080> on the host and no interface on the network. The login is unchanged. Remote access goes through the optional [TLS reverse proxy](#tls-reverse-proxy-tls-profile); publishing plain HTTP on the network is the deliberate override described under [Publishing privacyIDEA beyond loopback](#publishing-privacyidea-beyond-loopback).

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

The stack ships an optional TLS-terminating proxy, gated by the `tls` Compose profile, so remote clients reach privacyIDEA over HTTPS while `pi` stays on loopback. It publishes host ports 80 and 443, forwards to `pi:8080` over a dedicated compose network (`tls_proxy`, fixed address `10.95.0.2`), and runs with every capability dropped (`cap_drop: ["ALL"]`, no `cap_add`) and `no-new-privileges`. Nothing is published in plaintext.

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
COMPOSE_PROFILES=tls PI_BASE_URL=https://pi.example.com docker compose up -d
```

`pi` still publishes `127.0.0.1:8080` only. The proxy serves HTTPS only: a request for the configured site name on port 80 answers `308` to `https://<site name>/…` with no internal port, and a request with any other `Host` is redirected to that host's own HTTPS origin and never forwarded to privacyIDEA. A failed public issuance fails the TLS handshake — there is no fallback to the local CA and no plaintext service.

The proxy refuses to start, with a diagnostic that names the field and the reason only and never the value, when `caddy.env` is missing or a value is invalid; neither port opens. The site name must be a whole DNS name (labels of 1–63 letters, digits or interior hyphens, no scheme, port, wildcard, empty label or IP literal), the mode must be one of the three, and a public mode needs a single well-formed mailbox. Two delivery-path facts matter when you edit the file:

- Compose interpolates `env_file` values, so a literal `$` must be written `$$`. A single `$` expands and silently yields a different value instead of a refusal.
- Compose strips the CR of a CRLF line ending before the guard sees it, so a CRLF file is accepted while a CR or LF inside a value is refused.

The site name is limited to **239 characters** even though DNS allows 253: the proxy names its certificate-issuance lock `issue_cert_<host>.lock` and a file name stops at 255 bytes, so a longer name starts and redirects but never obtains a certificate.

> [!NOTE]
> Publish both host ports. The redirect always advertises the canonical HTTPS origin `https://<site name>/`, so an operator who publishes only the proxy's HTTPS container port (`8443:8443`) is redirected to a `443` that nothing answers on.

#### Admission: verify before you admit traffic

The proxy terminates TLS, so privacyIDEA sees the proxy as its client unless you tell it otherwise. Before traffic is admitted, confirm all three, and keep access closed while any of them is unconfirmed:

1. **Network attachment** — only privacyIDEA and the proxy are attached to `tls_proxy`. Restrict who may attach a container to it: any other container on that network can take part in the traffic.
2. **Address ownership** — the proxy alone holds `10.95.0.2`; `docker compose --profile tls ps` or `docker network inspect` shows that address on the `caddy` container and nowhere else.
3. **Real-client attribution** — one known remote client produces the effective policy and the audit address you expect. If either collapses to the proxy or to a gateway address, keep access closed until client-source preservation is restored; that is not a success.

#### Override Authorization Clients

privacyIDEA attributes a proxied request to the proxy (`10.95.0.2`) until you allow it to trust a forwarded client address. Set **Config → System → Override Authorization Clients** in the admin UI to `10.95.0.2`, or write the same key through the API:

```console
POST /system/setConfig        {"OverrideAuthorizationClient": "10.95.0.2"}
```

The stack never sets this value itself: no compose value, image hook or bootstrap script applies it, so a deployment runs with it unset until an operator sets it. An unset value is **not** fail-closed — every proxied request is attributed to the proxy, and a policy that names `10.95.0.2` can still match while the setting is unset — which is why the three admission checks above come first. Enter one address, never a subnet. If the field already holds entries, read it, keep them and add `10.95.0.2`: the single-value write above assumes an empty field and would drop the rest.

#### Retiring the proxy

Do these in order; do not skip the first step.

1. Remove the proxy's entry from **Override Authorization Clients** before any address reuse, keeping the entries that were there before and clearing the field only if it was empty. Check the saved configuration to confirm that no entry or overlapping range still grants `10.95.0.2`.
2. Remove only the proxy, not the stack: `docker compose --profile tls rm -sf caddy` (a `compose down` stops unrelated services too), then drop `COMPOSE_PROFILES=tls`. Keep the `/data` and `/config` volumes — they hold the CA keys.
3. Remove the project's `_tls_proxy` network with `docker network rm` once it is no longer wanted. It survives the service removal until then, and a renumbered range would otherwise stay occupied.
4. Undo any broad `compose.override.yaml` publish and restore `PI_BASE_URL`.
5. Recreate `pi` and verify that only `127.0.0.1:8080` is published and no proxy listener remains.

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

A direct `docker compose up` needs `make secrets` first, because the stack has no inline defaults. `make cleanup` stops the `pi` and `pi-db` containers but keeps the containers, volumes and secret files. After `make cleanup-secrets` or deleting `secrets/`, the retained database volumes still hold the passwords from their first initialization, so reset with `docker compose down -v` and then `make run`; regenerated files cannot authenticate against the old volumes.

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

It observes readiness only: it does not gate startup, restart the container or change the gunicorn handoff. A slow first bootstrap costs health status, not the container. An unsupported listener — a Unix socket, or a host outside `0.0.0.0`/`127.0.0.1` — is refused rather than guessed, and the operator supplies a matching probe.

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
tools/openspec/node_modules/.bin/openspec validate --all --strict --json
tools/openspec/node_modules/.bin/openspec validate --archived
```

The seven declared `checks:` entries in `openspec/config.yaml` are the evidence set for a change, and they run needing no pre-installation except the image-dependent checks:

```sh
bash tools/openspec/run.sh validate --all --strict
bash tools/openspec/run.sh validate --archived
bash tests/test-release-input.sh
bash tests/test-compose-secrets.sh
bash tests/test-compose-hardening.sh --no-image   # renders both stacks, needs no image
bash tests/test-healthcheck-probe.sh
make build IMAGE=privacyidea IMAGE_TAG=test   # prerequisite for the next two checks
bash tests/test-compose-hardening.sh
bash tests/test-enckey-canary.sh
```

`openspec validate --all --strict` exits non-zero on an invalid change or spec, and `openspec validate --archived` checks the archived change set.

The wrapper keeps the install only while it matches the committed `package.json` and `package-lock.json`; when either changes it reinstalls, so a tree from an older lockfile is never executed. This repository declares no `post_merge:` step, so nothing runs unattended after a merge and the close-out is merge confirmation.

Upgrading the CLI is its own change: bump the version in `tools/openspec/package.json`, regenerate `tools/openspec/package-lock.json` with `npm install --prefix tools/openspec`, commit both files together, and re-check the engine floor against the Node pin.

## Persistence

The image chowns `/data/privacyidea` and `/etc/privacyidea` to `nobody` at build time. Bind mounts and reused named volumes do not inherit this ownership. If a mount is owned by another UID, `nobody` cannot write: SQLite startup fails with `PI_DATA_DIR ... is not writable`, and external-DB key/config writes fail. Use a fresh named volume, which copies ownership on first use, or pre-chown a bind mount to the `nobody` UID.

## Star History

<a href="https://star-history.com/#kheeklab/privacyidea-docker&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=kheeklab/privacyidea-docker&type=Date&theme=dark" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=kheeklab/privacyidea-docker&type=Date" />
    <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=kheeklab/privacyidea-docker&type=Date" />
  </picture>
</a>
