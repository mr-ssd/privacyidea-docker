# Project Profile

> **Historical profile.** This document is a point-in-time profile of tracked `main` at `f3c01c28cefd6f3df6ea2fe95c4653088ee4024e` (2026-11-26), kept for historical reference. It is **not** the current test inventory, command map or CI description. For current contributor and agent guidance use `AGENTS.md`, `CLAUDE.md`, `README.md` and the declared `checks:` in `openspec/config.yaml`.

## Purpose and verified source

`privacyidea-docker` builds a container image that installs privacyIDEA from PyPI on the official Python image (`README.md:5`, `Dockerfile:10,48`). This historical profile describes tracked `main` at `f3c01c28cefd6f3df6ea2fe95c4653088ee4024e` (2026-11-26). All file references below refer to that commit except the dated dependency-pin update below, verified against `main` at `259f8de086a251e9185f333e6df53acb67d26d8c` (2026-11-26). Workflow definitions and scripts were inspected; workflow runs, published registry state, and deployment-specific behavior were not independently exercised.

## Languages and versions

- Python application/dependencies, based on `python:3.14-slim`, pinned by image index digest (`Dockerfile:1,10,48`). The project installs privacyIDEA from PyPI; the image targets 3.14 and newer (`Dockerfile:17-29,44`; `README.md:30`).
- Shell scripts run with Bash (`rootfs/usr/local/bin/privacyidea_entrypoint.sh:1-2`; `.github/workflows/ci.yml:59-69`). Workflow tools include actionlint 1.7.12 and container-structure-test 1.22.1 (`.github/workflows/ci.yml:55-69,127-145`).
- Locally pinned Python overrides are `psycopg2==2.9.13`, `gunicorn==27.0.1`, and `certifi==2026.10.23` (`requirements.txt:1-2,19` at `259f8de086a251e9185f333e6df53acb67d26d8c`, 2026-11-26). The psycopg2 pin is unchanged from the profile's recorded commit.

## Frameworks and image build

The builder creates `/opt/privacyidea`, installs privacyIDEA’s upstream requirements first, the exact privacyIDEA package next, and local `requirements.txt` overrides last (`Dockerfile:14-45`). `PI_VERSION` defaults to `main` and empty/`main` resolves to the current PyPI privacyIDEA release. The upstream requirements ref defaults to `v<version>`; Dockerfile falls back to `v<major.minor>` if the first ref has no requirements file (`Dockerfile:2-7,17-38`). The runtime image copies the virtual environment and `rootfs`, installs `tini`, runs as `nobody`, declares port `8080/tcp` and volume `/data/privacyidea` (an anonymous volume unless a deployment mounts one), and starts `tini` with the entrypoint (`Dockerfile:48-70`). The application is served by Gunicorn using `privacyidea.app:create_app(...)` (`rootfs/usr/local/bin/privacyidea_entrypoint.sh:39-50`).

## Build, test, lint, and run commands

The commands and gates in this section are historical, as of the commit named above; current commands and test tiers are in `AGENTS.md`, `CLAUDE.md`, `README.md` and `openspec/config.yaml`. Run commands from the repository root. At that commit the Makefile defined these targets (`Makefile:6-38`):

```sh
make build   # docker build -t $(IMAGE):$(IMAGE_TAG) .
make test    # container-structure-test against the already built image
make run     # cleanup, create_volume, generate secretkey/pipepper, then docker run
make push    # docker push $(IMAGE):$(IMAGE_TAG)
make cleanup # stop/remove privacyidea-dev and remove /tmp/privacyidea-data
```

`IMAGE` defaults to the repository owner’s `privacyidea` image (or `privacyidea` if no owner is detected), and `IMAGE_TAG` defaults to `dev` (`Makefile:2-4`). `make run` uses the existing image; it does not build it. Although its prerequisites create `/tmp/privacyidea-data`, its `docker run` command does not mount that directory. `cleanup` removes the data directory but leaves generated `secretkey` and `pipepper` files in the repository root (`Makefile:18-35`). These details differ from the simplified usage description in `CLAUDE.md:12-16`.

The historical CI gates and their evidence at that commit were:

| Command or gate | What it checks | Source |
| --- | --- | --- |
| Hadolint, `failure-threshold: error` | Dockerfile errors | `.github/workflows/ci.yml:27-33` |
| ShellCheck, `severity: error` | Shell errors; warnings do not fail this gate | `.github/workflows/ci.yml:44-53` |
| `actionlint -color` | Workflow syntax and semantics | `.github/workflows/ci.yml:55-69` |
| `bash tests/test-release-input.sh` | Release input accept/reject cases | `ci.yml` job `release-input` |
| `bash tests/test-release-promotion.sh` | Reservation and promotion with a local bare Git repository and stubbed Docker. Requires Bash, Git and jq | `ci.yml` job `release-promotion` |
| `bash tests/test-release-refs.sh` | Release-ref parsing and offline resolver, promoter and feeder caller checks. Requires Bash and standard shell utilities | `ci.yml` job `release-refs-tests` |
| `node tests/check-release-workflow-wiring.mjs` | Structural release and feeder YAML checks and offline refusal fixtures. Requires Node 22.24.0 and `npm ci --engine-strict --prefix tools/openspec` | `ci.yml` job `openspec`, after toolchain setup |
| `bash tests/test-db-uri-encoding.sh` | Built-image contract mirror for the SQLAlchemy password round trip through one percent-encoding. Requires Docker and `privacyidea:test` | `ci.yml` job `test`, after build on both architectures |
| `docker build --build-arg "PI_VERSION=${PI_VERSION}" -t privacyidea:test .` | Builds the image on amd64 and arm64 runners | `.github/workflows/ci.yml` |
| `container-structure-test test --image privacyidea:test --config structure-tests.yaml` | Image metadata, user, files, permissions, syntax, and selected runtime configuration assertions | `.github/workflows/ci.yml`; `structure-tests.yaml:3-96` |
| `bash tests/test-compose-secrets.sh` | The compose secret contract on both operator stacks: no inline credential, the seven `secrets/` files referenced through `*_FILE`, and idempotent generation in a throwaway copy. Requires Compose 2.24, because the proxy declares the optional `env_file` long form that 2.19–2.23 reject at load; an absent implicit secret `target` is read as `/run/secrets/<source>`, so the 2.24 floor is real (a replacing `!override` needs 2.25) | `.github/workflows/ci.yml`; `tests/test-compose-secrets.sh:1-1082` |
| `bash tests/test-compose-hardening.sh --no-image` | Inventoried compose files' escalation refusal, capability drop or named measured exception (image-only services), bounded `json-file` logging, enabled readiness probe, and the exposure rules: the privacyIDEA service publishes exactly `127.0.0.1:8080->8080/tcp`, the default render omits the profile-gated proxy and any TLS port, and the named `tls` render publishes exactly host 80->8080 and 443->8443; from the compose source, one `env_file` item pairs `./caddy.env` with `required: false` (block or flow), the image is digest-pinned and `profiles` is exactly `tls`, all read from the parsed `services.caddy` node; a floor gate refuses Compose below 2.24 before any render and reports an unavailable Compose. Requires Git, jq and Python 3 alongside Compose 2.24+ | `ci.yml` job `compose-hardening-render`; `tests/test-compose-hardening.sh:1-771`; `Dockerfile:71`; `docker-compose.yml:54-97`; `example/docker-compose-posgresql.yml:58-72` |
| `bash tests/test-compose-hardening.sh` | Runs the render suite and compares built-image `HEALTHCHECK` durations with the rendered compose probe. Requires the render prerequisites and `privacyidea:test` | `ci.yml` job `test`, after build on both architectures |
| `bash tests/test-compose-hardening-cases.sh` | The compose hardening check's 46 committed cases: profiles, disabled probe, local build, unclassified basenames, inherited Git/nocasematch, `TMPDIR`, render error, policy violations, missing service, a broad, moved or removed privacyIDEA publish in either stack, a removed or renamed profile, a proxy port outside 80/443 or no proxy port, an absent, mandatory or mispaired `env_file`, the accepted inline and multiline flow forms, an unused extension that must not satisfy the rule, an unpinned image, the Compose floor and unavailable-Compose gates, the guard's stub-`caddy` whole-value contract, exact/fractional image durations. Requires Compose 2.24+, Git, jq and Python 3 | `ci.yml` job `compose-hardening-cases`; `tests/test-compose-hardening-cases.sh:1-592` |
| `bash tests/test-healthcheck-probe.sh` | The shipped probe's listener selection and request contract against local loopback listeners: success at `/healthz/readyz` only, proxy bypass, unusable `TMPDIR`, non-200 and refused connection, and refusals that issue no request | `.github/workflows/ci.yml`; `tests/test-healthcheck-probe.sh:1-216`; `rootfs/usr/local/bin/privacyidea_healthcheck.sh:1-87` |
| `docker compose --file docker-compose-test.yml up --no-build --exit-code-from sut --timeout 120` | Compose integration startup/readiness and provisioned API scenarios; test services use SQLite | `.github/workflows/ci.yml`; `docker-compose-test.yml:8-18`; `run-tests.sh:9-41`; `tests/integration-provisioned-api.sh:13-115` |
| Installed-version assertion | Compares the image’s installed privacyIDEA package version with the requested version | `.github/workflows/ci.yml` |

The URI suite mirrors the production encoding and URI assembly, so production changes can drift from the mirror. Compose integration uses SQLite (`docker-compose-test.yml:8-18`). Live PostgreSQL, TLS binding and deployment-specific mounts and permissions require separate verification.

## Runtime and configuration

The startup sequence selects the mount root, sources pre-configuration and pre-startup hooks, then sources `configure_privacyidea.sh` before launching Gunicorn (`rootfs/usr/local/bin/privacyidea_entrypoint.sh:14-31`). Hook scripts are sourced in sorted glob order (`rootfs/usr/local/bin/_privacyidea_common.sh:3-24`). Configure owns generated `pi.cfg`, database URI assembly, file/script handling, bootstrap, keys/admin, and optional schema upgrade (`generate_pi_config`, `prestart_privacyidea`, and `render_privacyidea_config` in `rootfs/usr/local/bin/configure_privacyidea.sh`). The entrypoint uses `exec` for Gunicorn, making it a direct child of `tini` for signal delivery (`rootfs/usr/local/bin/privacyidea_entrypoint.sh:33-50`).

| Main inputs and defaults | Source owner and evidence |
| --- | --- |
| `PI_DATA_DIR=/data/privacyidea` (persistent data and SQLite DB); `PI_CFG_DIR=/etc/privacyidea`; `PI_CFG_FILE=pi.cfg`; image volume is `/data/privacyidea`, which the root stack mounts from `pi_app_data` | Docker defaults and volume: `Dockerfile:51-69`; SQLite URI: `rootfs/usr/local/bin/configure_privacyidea.sh:79-95`; generated config path: `rootfs/usr/local/bin/configure_privacyidea.sh:106-117` |
| `PI_DB_VENDOR=sqlite`; empty `SQLALCHEMY_DATABASE_URI` selects `PI_DB_*` construction, while a supplied URI overrides those fields. SQLite stores `privacyidea.db` under `PI_DATA_DIR`; non-SQLite vendor inputs and DB password are required when constructing that URI. | Image default: `Dockerfile:51-55`; selection, URI override, and vendor-specific URI: `rootfs/usr/local/bin/configure_privacyidea.sh:19-103` |
| `PI_SECRET_KEY` and `PI_PEPPER` are required; there is no source default. | Template exits if either is missing: `rootfs/opt/templates/pi-config.template:5-13` |
| `PI_SKIP_BOOTSTRAP=false`; `PI_AUTO_UPDATE=false`. Bootstrap marker is `${PI_DATA_DIR}/.privacyidea_initialized`; update runs the schema upgrade when enabled. | Image defaults: `Dockerfile:51-55`; bootstrap, marker and schema upgrade: `prestart_privacyidea` in `rootfs/usr/local/bin/configure_privacyidea.sh` |
| `PI_LOGLEVEL=INFO`; `PI_LOGFILE` unset uses stdout, a real path selects rotating-file logging; logging config defaults to `/opt/privacyidea/pi-logging.yml`. | Template defaults: `rootfs/opt/templates/pi-config.template:31-33`; log level and destination: `rootfs/usr/local/bin/configure_privacyidea.sh:120-164`; handlers: `rootfs/opt/privacyidea/pi-logging.yml:7-25` |
| Plain HTTP Gunicorn bind defaults to `0.0.0.0:8080`; `GUNICORN_BIND` overrides `GUNICORN_HOST` and `GUNICORN_PORT`. | `rootfs/opt/privacyidea/gunicorn_conf.py:12-19` |
| TLS activates only if both `/etc/privacyidea/server.key` and `/etc/privacyidea/server.crt` exist; bind is `GUNICORN_BIND` if set, otherwise `0.0.0.0:${PI_SSLPORT:-8443}`. Port 8443 is not declared by the image. | `rootfs/usr/local/bin/privacyidea_entrypoint.sh:39-50`; declared port and volume: `Dockerfile:68-70` |

The image declares only `8080/tcp` and `/data/privacyidea` (`Dockerfile:64-70`). The root `docker-compose.yml` mounts the named volume `pi_app_data` at that path on both `pi` and `pi-cron`; `example/docker-compose-posgresql.yml` declares no mount there and gets the image's anonymous volume. Gunicorn environment settings should be read from its tracked config (`rootfs/opt/privacyidea/gunicorn_conf.py:5-48`), not inferred from README’s table.

The operator compose stacks publish that port on `127.0.0.1` only, so a stack started as documented serves the host loopback and no network interface (`docker-compose.yml:31-33`; `example/docker-compose-posgresql.yml:35-37`). The root file’s optional `tls` profile adds a TLS-terminating `caddy` service that publishes host 80 and 443, reaches `pi` over the `tls_proxy` network at the fixed address `10.95.0.2` (subnet `10.95.0.0/24`, dynamic range `10.95.0.128/25`, outside Docker’s built-in pools), and runs with `cap_drop: ["ALL"]` and `no-new-privileges`; rendering the root file needs Compose 2.24 for its optional `caddy.env`, and a replacing `ports: !override` needs 2.25 (`docker-compose.yml:72-98,170-182`; `Caddyfile`; `caddy-guard.sh`).

## Release and CI/CD

Pull requests run lint at the configured error thresholds, separate release input, promotion and ref suites, structural workflow wiring in OpenSpec validation, standalone Compose render and hardening cases, and amd64/arm64 image tests including the DB URI mirror and image hardening (`.github/workflows/ci.yml`). Release has three publication routes (`.github/workflows/release.yml:37-50`): **edge** publishes GHCR `edge` and `sha-<12>` only; **numeric** publishes the dated identity, plain version alias, `v<V>`, and `sha-<12>`, creates a GitHub Release and may move `latest`; **rebuild** publishes only its dated tag and plain version alias in both registries. The workflow’s Trivy SARIF scan reports OS and library vulnerabilities to code scanning and is non-blocking (`.github/workflows/release.yml:387-400,414-419`). The table-format Trivy scan blocks promotion on fixable CRITICAL OS/library findings; `.trivyignore` exceptions are applied (`.github/workflows/release.yml:402-412`).

The version-check workflow runs on a daily schedule or manual dispatch, discovers upstream versions, and dispatches/reconciles releases (`.github/workflows/check-pi-version.yml:3-30,90-130,153-180,205-230`). `FEEDER_APPROVED_VERSIONS` is the member-approved numeric-version allowlist for creating upstream refs and dispatching releases (`docs/release-runbook.md:18-20,52-54`). Release input validation is implemented in `.github/scripts/resolve-release-input.sh:1-252`; promotion in `.github/scripts/promote-release.sh:1-731`; release ref helpers in `.github/scripts/release-refs.sh:1-170`. Operational tag mutability, approval boundaries, and recovery are described in `docs/release-runbook.md:5-22,24-50,52-60`.

README summarizes registries and tag channels (`README.md:17-40`): stable releases are described for Docker Hub, while GHCR carries all channels, including `edge`. It describes version tags as immutable, while `edge` and `sha-<12>` are moving aliases; use the runbook for the precise writer and rebuild rules (`README.md:24-40`; `docs/release-runbook.md:5-16`). Registry contents and workflow execution were not independently verified for this profile.

## Environments

- Local build/run uses Docker and Docker Compose; the Makefile and compose files are the command definitions (`Makefile:12-38`; `docker-compose.yml:1-182`; `docker-compose-test.yml:1-34`). The demo stack publishes privacyIDEA on the host loopback only (`127.0.0.1:8080`); remote access is the opt-in `tls` profile, whose `caddy` service publishes host 80 and 443 and holds the fixed address `10.95.0.2`, and rendering the root file requires Compose 2.24 (2.25 for the replacing override).
- CI uses GitHub-hosted `ubuntu-24.04` and `ubuntu-24.04-arm` runners (`.github/workflows/ci.yml`).
- The container defaults to SQLite and `/data/privacyidea`. The root stack keeps that path in the project-scoped `pi_app_data` volume, shared by web and the scheduler; older root deployments migrate with `docs/app-state-migration.md`. Mounts must be writable by the runtime user. Fresh named volumes inherit image ownership on first use, while bind mounts may need pre-chowning (`Dockerfile:51-63`; `README.md:216-218`).

## Conventions

- Keep the runtime non-root and use the `tini` entrypoint/`exec` startup contract (`Dockerfile:61-70`; `rootfs/usr/local/bin/privacyidea_entrypoint.sh:33-50`).
- The Docker base image is digest-pinned (`Dockerfile:10,48`); GitHub Actions are pinned by full commit SHA with version comments (example: `.github/workflows/ci.yml:22-28`). Dependabot is configured for dependency updates (`.github/dependabot.yml:1-41`).
- Release writes and tag meanings follow the approval boundaries in `docs/release-runbook.md:5-22`; CI success alone does not authorize publication (`docs/release-runbook.md:22`).

## Repository layout

- Root: Dockerfile, requirements, Makefile, README, and demo/test Compose files (`Dockerfile:1-70`; `requirements.txt:1-11`; `Makefile:1-40`; `docker-compose.yml:1-57`; `docker-compose-test.yml:1-34`).
- `rootfs/`: entrypoint/configuration scripts, templates, and Gunicorn/logging configuration (`rootfs/usr/local/bin/privacyidea_entrypoint.sh:1-55`; `rootfs/usr/local/bin/configure_privacyidea.sh:1-342`; `rootfs/opt/templates/pi-config.template:1-42`; `rootfs/opt/privacyidea/gunicorn_conf.py:1-67`).
- `.github/workflows/`: CI, release, and upstream version-check workflows (`.github/workflows/ci.yml`; `.github/workflows/release.yml:1-749`; `.github/workflows/check-pi-version.yml:1-230`).
- `.github/scripts/`: release input resolution and promotion helpers (`.github/scripts/resolve-release-input.sh:1-252`; `.github/scripts/promote-release.sh`; `.github/scripts/release-refs.sh`).
- `tests/`: release input, promotion and ref tests, the structural workflow guard, the DB URI contract mirror, and the provisioned API integration script.
- `docs/`: release runbook (`docs/release-runbook.md:1-60`).

## Known drift and verification limits

- Compare dependency pins in contributor guidance with `requirements.txt:1-11`.
- `CLAUDE.md` places `pre-startup` after configuration; the entrypoint runs both hook directories before sourcing configure (`CLAUDE.md:30-34`; `rootfs/usr/local/bin/privacyidea_entrypoint.sh:23-31`).
- README says `PI_AUTO_UPDATE` updates privacyIDEA to the latest version; source runs a schema upgrade (`README.md:114`; `prestart_privacyidea` in `rootfs/usr/local/bin/configure_privacyidea.sh`).
- README’s TLS description does not fully express that both files are required or that `GUNICORN_BIND` overrides `PI_SSLPORT` (`README.md:110`; `rootfs/usr/local/bin/privacyidea_entrypoint.sh:39-50`).
- README and runbook together describe tag behavior; consult both because mutable aliases and rebuild routes have distinct rules (`README.md:24-40`; `docs/release-runbook.md:5-16`).
- No claim is made here about successful execution of CI or release workflows, remote registry contents, real deployment mounts/proxies, or whether user-provided environment values work in every deployment. Those require environment-specific verification.

## Key directories

`rootfs/` contains runtime behavior; `.github/workflows/` and `.github/scripts/` contain automation; `tests/` contains checks; `docs/` contains operational documentation. See the cited inventory under [Repository layout](#repository-layout).

## Last verified date

Verification date: **2026-11-26**, against `main` SHA `f3c01c28cefd6f3df6ea2fe95c4653088ee4024e`.
