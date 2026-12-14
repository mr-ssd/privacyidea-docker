## Context and scope

Plain Docker and both operator stacks need the same readiness signal. Keep `USER nobody`, tini, the canary and both Gunicorn exec paths unchanged. Compose owns process restrictions and Docker log rotation. Application logs, audit rows, future cron and Caddy services are outside this change.

## Decisions

### One local readiness request

The image ships one executable, `/usr/local/bin/privacyidea_healthcheck.sh`, via rootfs. Image HEALTHCHECK covers standalone runs. Explicit Compose healthchecks on `pi` and example `privacyidea` expose the same contract in rendered configuration. All three invoke that path directly with 30 s interval, 30 s start period, 5 s timeout and three retries. Keep database probes intact.

Mirror `privacyidea_entrypoint.sh:64` and `gunicorn_conf.py:12–19` on each invocation.

- Both regular files `/etc/privacyidea/server.key` and `server.crt` present select HTTPS and `PI_SSLPORT` (unset or empty means 8443). Otherwise use HTTP and `GUNICORN_PORT` (unset means 8080).
- A nonempty `GUNICORN_BIND` overrides either port. Accept a single `0.0.0.0:port` or `127.0.0.1:port`. For HTTP without that override accept the same hosts in `GUNICORN_HOST` (default `0.0.0.0`). Refuse other binds, including Unix sockets, and ports outside decimal 1–65535 or empty. Operators using other listeners must supply a matching probe. Recreate after changing TLS mounts so the listener and observed files agree.
- GET only `127.0.0.1` at the selected port and `/healthz/readyz`. Use `curl -q --noproxy '*' --max-time 4` with output discarded and status captured. Allow `-k` only for loopback HTTPS because deployment certificates need not identify loopback. This tests readiness alone. Exit 0 only on successful transfer and HTTP 200, otherwise 1, including configuration errors. Never follow redirects, retry internally or try another listener. Those paths can mask a failed start. The client leaves one second for process overhead. See the [curl manual](https://curl.se/docs/manpage.html#--noproxy) and [Docker HEALTHCHECK](https://docs.docker.com/reference/dockerfile/#healthcheck), checked 2026-12-14.

**Feasibility at 29749ad4, 2026-12-14.** Three fresh SQLite runs with all capabilities dropped, no-new-privileges, the above Docker timings and a temporary health command with an unreachable proxy produced these Docker health log entries after initial connection refusals. All reached `healthy`. The fixed HTTP 8080 request returned `curl: (7)` on all three.

| Inputs (all used GUNICORN_PORT=8000) | Last successful output |
| --- | --- |
| No TLS files | `http 8000 200` |
| Self-signed TLS pair | `https 8443 200` |
| TLS pair, PI_SSLPORT=9443, GUNICORN_BIND=0.0.0.0:9444 | `https 9444 200` |

Repeat against the applied image to verify the shipped executable. A fixed URL breaks working deployments and three inline selectors invite drift.

### Compose policy and evidence

Require no-new-privileges, no privileged mode and json-file rotation (10m × 5) on every service. Require ALL dropped and no capability additions by default. Only these file/service/image combinations may retain defaults. The proposal spike observed startup failures with ALL dropped and successful starts with no-new-privileges alone.

| File | Service and image | Failure |
| --- | --- | --- |
| docker-compose.yml | pi-db and wp-db, mariadb:10.11 | switching to mysql refused |
| docker-compose.yml | wp, wordpress:6 | ownership change to uid 33 refused |
| example/docker-compose-posgresql.yml | postgresql, postgres:14 | switching to postgres refused |

Allow stronger drops on those services with startup evidence. Never infer an exception from image origin. A new service must drop ALL or justify a reviewed, measured exception.

The declared `compose-hardening` check inventories tracked YAML files whose **basename** contains compose (case insensitive) at any depth. Use that naming convention for every Compose file. Matching directory names would include archived OpenSpec metadata. Require both operator files above, exclude only `docker-compose-test.yml` as a fixture and fail on unknown candidates, inventory errors, render errors, missing expected services or policy violations. Report the path, service where applicable and failed rule. Render both files in secret-free PR CI and compare probe commands and timings against image metadata per architecture, normalizing inspect nanoseconds. Structure tests verify executable availability. They cannot inspect host deployment settings.

## Rollout and rollback

Build the matching image before recreating services, including the example. Older images lack the probe executable. Confirm readiness and log options after recreation. To roll back, revert the change including its checks, restore the prior image and Compose files together and recreate affected containers keeping volumes and secrets. Removing only Compose probes leaves the image HEALTHCHECK active. Verify the prior database checks and application endpoint. No data migration is required.
