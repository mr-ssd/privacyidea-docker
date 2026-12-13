# Design

## Context

See [proposal.md](proposal.md) for the change scope. The privacyIDEA entrypoint sources its configuration script in the shell that later execs Gunicorn. Resolving and exporting file values in that shell lets URI assembly, template configuration, bootstrap and Gunicorn share the existing environment contract.

## Decisions

### Resolve secrets at the configuration boundary

Add `resolve_secret_file NAME` to `rootfs/usr/local/bin/_privacyidea_common.sh`. In `configure_privacyidea.sh`, call it for `PI_SECRET_KEY`, `PI_PEPPER`, `PI_DB_PASSWORD` and `PI_ADMIN_PASSWORD`, in that order, immediately before `generate_pi_config`. The sourced script exits 1 on the first refusal. Once resolution succeeds, check the two required values in the same order before any template write or bootstrap. Keep the template's application-level guards as a backstop.

Presence includes variables set to the empty string. If the companion is unset, keep the direct value, including an unset value. For a file-only input, use the image's existing Python runtime to check for a regular file and read its bytes with checked I/O. Strip trailing LF bytes and preserve everything else, including embedded newlines, spaces and equals signs. Reject NUL bytes because the environment cannot represent them. Capture the result without logging it, export it under the base name, and unset its companion. Resolve relative paths from the startup working directory.

| Condition, in precedence order for each variable | Exact stderr diagnostic |
| --- | --- |
| Both variables are set | `[ERROR] <NAME> and <NAME>_FILE are both set (path: '<path>'). Refusing to start.` |
| Companion is set to an empty path | `[ERROR] <NAME>_FILE path is empty (''). Refusing to start.` |
| File or a path component is missing, including a dangling symlink | `[ERROR] <NAME>_FILE path '<path>' does not exist. Refusing to start.` |
| Path is non-regular, inaccessible or a read fails | `[ERROR] <NAME>_FILE path '<path>' is not a readable regular file. Refusing to start.` |
| Value is empty after removing trailing LF bytes | `[ERROR] <NAME>_FILE path '<path>' is empty. Refusing to start.` |
| Value contains a NUL byte | `[ERROR] <NAME>_FILE path '<path>' contains a NUL byte. Refusing to start.` |
| Required value is absent or empty after resolution | `[ERROR] <NAME> is unset or empty. Refusing to start.` |

Escape control characters and single quotes in the path representation so each diagnostic stays on one line. Suppress raw reader exceptions. Every declared file error is fatal, including for a password that the chosen configuration would otherwise leave unused. Required values have zero defaults. With both routes absent for the optional passwords, existing behavior applies. Network URI assembly still reports `[ERROR] PI_DB_PASSWORD should be defined` when it needs a password. A complete `SQLALCHEMY_DATABASE_URI` still takes precedence over assembly. SQLite bootstrap retains the existing default-admin behavior and message `[INFO] Creating default admin user for local SQLite setup.` Fresh non-SQLite bootstrap retains `[ERROR] PI_ADMIN_USER and PI_ADMIN_PASSWORD must be set for non-SQLite databases.` when either admin credential is missing.

### Mount each file only in services that need it

Use the secret ID as the filename and mount basename. Source paths start with `./secrets/` in the root Compose file and `../secrets/` in the example. Each environment value below is the corresponding absolute `/run/secrets/<id>` path.

| Compose service | Variable → secret ID |
| --- | --- |
| `pi-db` | `MARIADB_ROOT_PASSWORD_FILE` → `pi_db_root_password`, `MARIADB_PASSWORD_FILE` → `pi_db_password` |
| `pi` | `PI_DB_PASSWORD_FILE` → `pi_db_password`, `PI_SECRET_KEY_FILE` → `pi_secret_key`, `PI_PEPPER_FILE` → `pi_pepper`, `PI_ADMIN_PASSWORD_FILE` → `pi_admin_password` |
| `wp-db` | `MARIADB_ROOT_PASSWORD_FILE` → `wp_db_root_password`, `MARIADB_PASSWORD_FILE` → `wp_db_password` |
| `wp` | `WORDPRESS_DB_PASSWORD_FILE` → `wp_db_password` |
| `postgresql` | `POSTGRES_PASSWORD_FILE` → `pg_db_password` |
| Example `privacyidea` | `PI_DB_PASSWORD_FILE` → `pg_db_password`, `PI_SECRET_KEY_FILE` → `pg_secret_key`, `PI_PEPPER_FILE` → `pg_pepper`, `PI_ADMIN_PASSWORD_FILE` → `pg_admin_password` |

MariaDB 10.11 resolves both password companions in its entrypoint. The `wordpress:6` tag resolves to the Apache variant, whose shipped Docker PHP config reads `WORDPRESS_DB_PASSWORD_FILE` at request time. WordPress uses the application credential and has no database-root variable. With `postgres:14`, `POSTGRES_PASSWORD_FILE` initializes the role named by `POSTGRES_USER`, which is also the role the example app uses. Every in-scope credential has a file route. Database names, user names and hosts stay as ordinary settings. [MariaDB entrypoint](https://github.com/MariaDB/mariadb-docker/blob/master/10.11/docker-entrypoint.sh) · [WordPress 6 Apache config](https://github.com/docker-library/wordpress/blob/62130367dd6835d12c58b79295732b08ddf78cac/latest/php8.3/apache/wp-config-docker.php) · [PostgreSQL image](https://hub.docker.com/_/postgres)

### Start the dev stack with the locally built image

- Keep `build: .` on `pi` and set its image to `${PRIVACYIDEA_IMAGE:-privacyidea:dev}`. `make run` depends on `build` and `secrets`, passes `PRIVACYIDEA_IMAGE=$(IMAGE):$(IMAGE_TAG)` to Compose, and runs `docker compose -f docker-compose.yml up --no-build pi` in the foreground. Compose starts `pi-db` through the dependency. Both WordPress services remain available through `up wp`. `make cleanup` stops `pi` and `pi-db`, keeping their containers, attached volumes and secret files. Running the full root stack deliberately remains possible with `up`.
- Gate each MariaDB consumer on a healthy database using `healthcheck.sh --connect --innodb_initialized`. For the example, use `pg_isready` against TCP loopback so it cannot pass against PostgreSQL's temporary setup socket. Gate the example app on that health check, build it from `..` using `up --build`, and remove the inherited MySQL-specific `ssl_check_hostname=false` argument from that example. [Compose startup order](https://docs.docker.com/compose/how-tos/startup-order/) · [MariaDB health check](https://mariadb.com/docs/server/server-management/automated-mariadb-deployment-and-administration/docker-and-mariadb/using-healthcheck-sh) · [PostgreSQL 14 connection parameters](https://www.postgresql.org/docs/14/libpq-connect.html)
- Implement `make secrets` as one Bash recipe that iterates over the seven root IDs above. Read 32 bytes per file from `/dev/urandom`, encode as 64 lowercase hex digits and check the resulting length before publication. Use a private staging file under `secrets/` and atomically rename it over a missing or zero-byte regular file. Serialize generation and `make cleanup-secrets` with a lock directory inside `secrets/`, release it on exit, and fail a contending invocation before it changes any file. Reject symlinks and other non-regular destinations. Preserve existing nonempty regular files byte-for-byte and mode-for-mode. Generate the example's four separate files through operator provisioning. `make cleanup-secrets` explicitly deletes only the seven root filenames, including operator-provided values at those filenames.
- Create the dev directory with mode `0700` and publish generated files with mode `0644`. The owner-only directory restricts host traversal. The read-only file bind mounts are individually accessible to privacyIDEA's `nobody` and the WordPress PHP worker regardless of the host owner's UID. Keep the dev files in that directory and require an existing directory used for generation to be operator-owned and private. Compose cannot remap mode or ownership for a file-backed secret. For production, use a secret manager or orchestrator to mount per-service secrets with permissions matched to each runtime identity. [Compose service secrets](https://docs.docker.com/reference/compose-file/services/#secrets)

### Verify the rendered contract without printing values

Append the `checks:` entry named `compose-secrets` with `run: bash tests/test-compose-secrets.sh`. Run the same command in PR CI alongside the existing checks. For each operator Compose file, capture `docker compose --env-file /dev/null -f <file> config --format json` and validate it with `jq`. Require each expected top-level file source, service grant and exact `_FILE` reference from the table. Reject direct credential keys and URI overrides, secret-valued Compose environment sources, and grants to unrelated services. Compose resolves source paths during rendering without opening the secret files, as verified with Compose v5.6.0. Render without creating those files. Capture stdout and stderr and report only the file, service and failed assertion or render status.

Exercise generation in a temporary checkout copy with missing, empty and pre-existing files. Compare contents and modes without printing values or digests. Add built-image checks for a successful file read and the refusal branches, using fixtures as `nobody` and checking diagnostics without dumping their inputs. Verify first `make run` and a restart on disposable Compose state, including HTTP readiness and retained credentials. Keep the existing SQLite CI fixture in place.

## Risks / Trade-offs

- A service can retain a mount on the previous file after an atomic replacement. Recreate consumers after an intentional rotation and preserve their data mounts.
- The default dev MariaDB host port is already published by Compose, and `make run` will now start that service. Bind the published database port to loopback so local clients retain access. App-to-database traffic uses the Compose network.

## Migration Plan

For an existing deployment, record the current project name, image and data mounts before replacing containers. Populate the new file locations from the active credentials before starting the new Compose definition. Reuse the existing database volumes and privacyIDEA data mounts, including the keys and bootstrap marker. An initialized MariaDB or PostgreSQL volume keeps its existing passwords, and editing the files alone does not rotate database users or the privacyIDEA bootstrap admin. Coordinate actual password changes with their consumers. If a persisted WordPress config hardcodes its DB password, migrate it to the image's file-aware lookup while preserving its other site settings. Treat previously committed values as exposed and rotate them in the deployment. [MariaDB initialization variables](https://mariadb.com/docs/server/server-management/automated-mariadb-deployment-and-administration/docker-and-mariadb/mariadb-server-docker-official-image-environment-variables) · [WordPress image config](https://hub.docker.com/_/wordpress)

For rollback, stop the affected services and preserve the current secret files, volumes and mount identities. When returning to a privacyIDEA image without the file resolver, replace its four file companions with the active values injected as direct environment variables by the deployment tooling outside the tracked Compose file. Recreate privacyIDEA with the prior image and the same data and database mounts. To roll back the whole stack, use the prior Compose topology with a private credentials override for the active database and application values. Reattach the same volumes, restart databases before clients and verify privacyIDEA login and WordPress connectivity. Keep the current credentials after any rotation. For a legacy rollback configuration that requires direct environment variables, keep rendered Compose output private because it includes their values.
