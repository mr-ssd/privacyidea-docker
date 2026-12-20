# Backup and restore procedure

How to take and restore a verified archive without a running writer or the wrong
data. The README's [Backup and restore](../README.md#backup-and-restore) covers
the archive contents, encryption, supported databases and every refusal.

Commands use the shipped stack: web service `pi`, scheduler `pi-cron`, database
`pi-db`. Run them from the repository root.

## 1. Select the deployment

Managed deployments use the launcher with the same project, ordered files and
profiles as startup. The launcher verifies the retained Compose selection and
passes its canonical file to the helpers. Drain the project first. The stop
action covers proxy, scheduler, web and regular init, leaving the database
available for a dump. An active one-off initializer must finish or be stopped
by its exact container ID.

```bash
scripts/managed-compose.sh -p privacyidea -f docker-compose.yml --profile cron stop
scripts/managed-compose.sh -p privacyidea -f docker-compose.yml --profile cron backup
```

For a paired capture, add `--capture-pair /private/recovery/point` to backup.
The parent must already be operator-owned with mode `0700`, and the point must
be new. Stage an existing pair into new volumes as follows:

```bash
scripts/managed-compose.sh -p privacyidea -f docker-compose.yml --profile cron \
  restore /private/recovery/point/format-1.tar.gz --app-volume privacyidea_recovered
```

On MariaDB, also supply `--database-volume privacyidea_recovered_db` to import
the dump on an isolated server. Staging checks the exact tree and the expected
schema revision. It leaves the original volumes intact and does not attach the
new volumes or release traffic.

### Standalone helper selection

The following settings apply when invoking `scripts/backup.sh` and
`scripts/restore.sh` directly for a standalone deployment.

| Setting | Use |
| :-- | :-- |
| `PI_COMPOSE_FILE` | The compose file the containers were created from. Default `docker-compose.yml`. |
| `COMPOSE_PROJECT_NAME` | The compose project, when it is not the default one. |
| `--app-service <service>` | Backup and restore. The web service, when the stack defines several. A scheduler is never accepted. |
| `--db-service <service>` | Backup of an external database only. The service that runs the dump client, when no service is named like `PI_DB_HOST`. |

Pass selectors directly, for example `bash scripts/backup.sh --app-service pi`.

The helpers read one compose file and do not pick up `compose.override.yaml`. If
an override changes the data mount, the secrets or the services, merge the files
first and select the result:

```bash
docker compose -f docker-compose.yml -f compose.override.yaml config > /private/path/merged.yml
PI_COMPOSE_FILE=/private/path/merged.yml bash scripts/backup.sh
```

The merged file contains every interpolated value, so keep it private and outside
the checkout.

### The data mount

The helpers use the mount the web container actually has at `/data/privacyidea`:
an anonymous volume, a named volume or a bind mount. They refuse when the service
has no container or several, when the mount is missing, split or of another type,
and when it differs from a mount the compose file declares for that service.

Keep the web container until the run ends, because it identifies the data. Use
`docker compose stop`, not `docker compose down`. If the container is gone, attach
the original volume or directory again before recovering. `docker compose create pi`
alone gives an undeclared mount a new, empty volume.

### The database credential

A backup of an external database runs the dump client inside the database service
and hands it the application's database password. That service must therefore
already hold the same secret: the compose file grants it the secret behind the web
service's `PI_DB_PASSWORD_FILE`, and the running container has it mounted. The
shipped stack and the PostgreSQL example do this. Otherwise grant the secret and
recreate the database container, or select a service that has the grant:

```yaml
services:
  my-db:
    secrets:
      - pi_db_password
```

The password is kept in a private directory created for the run and removed when
it ends.

`--db-service` chooses where the client runs. The dump still connects to the web
service's `PI_DB_HOST` and `PI_DB_PORT`.

## 2. Stop every writer

```bash
docker compose stop pi pi-cron
docker compose --profile '*' ps -a
```

The second command must show `pi` and, if it exists, `pi-cron` as exited. Naming
`pi-cron` stops it without its profile, and is harmless when it was never created.

Both helpers check every container of the project, whatever profile is active, and
refuse while any of these is not stopped (paused and restarting count as active):

- a container of any web service, selected or not (a container with `PI_DB_VENDOR` set, which the image does by default)
- a scheduler, meaning a container with `PI_CRON_MODE=true`
- a container with the same volume or directory at `/data/privacyidea`

The check also applies to `--secrets-only`, and `--force` does not bypass it.
Unrelated services such as the WordPress demo or the proxy can stay up.

Restore checks again right before its first write. A writer started later is not
detected, so **keep the writers stopped until the helper exits**. The check cannot see writers outside the compose project, such as a container
started with `docker run` or another host using the same database. Stop those
yourself.

For an external database, leave `pi-db` running so it can serve the dump. `make
cleanup` stops it too; start it again with `docker compose up -d pi-db`.

## 3. Back up

```bash
make backup                    # or: make backup ARGS="--encrypt"
```

The last line is the archive path. Start the deployment again afterwards, the
scheduler only once the web service is healthy:

```bash
docker compose up -d pi
docker compose --profile cron up -d pi-cron   # only if you run the scheduler
```

## 4. Restore a SQLite deployment

Take a backup of the current state first (steps 2 and 3). If you started the
deployment again afterwards, stop the writers again, then restore:

```bash
docker compose stop pi pi-cron
make restore FILE=backups/<archive>
```

Archives made before these checks existed use the same format 1 and restore
without conversion. Add `ARGS="--force"` only to replace a key or secret file that
differs from the archive.

The archive is verified and its key is tested against its database before anything
is written. If a later step fails or is interrupted, the previous secret files and
data are put back. If that cannot be confirmed, the output names the saved
originals; do not start the deployment until you have recovered them.

Start `pi`, check `/healthz/readyz`, then start the scheduler.

## 5. Recover a rebuilt host

When the data and the secret files are both gone:

```bash
make restore FILE=backups/<archive> ARGS="--secrets-only"   # 1. archived secrets
make secrets                                               # 2. the remaining secret files
docker compose create pi                                   # 3. empty data mount, no bootstrap
make restore FILE=backups/<archive>                        # 4. database, keys and marker
docker compose up -d pi                                    # 5. then check /healthz/readyz
```

Step 1 needs no container. If the project already has containers, stop the writers
first. Start the scheduler last, once `pi` is healthy.

For an external database, only steps 1 and 2 apply. Restore does not load the
dump or install that deployment's keys.

## If a helper refuses

A refusal from the selection, mount, writer or database checks happens before
anything is staged or written. The message names the service, container or mount
and what to change.

| Message contains | Do this |
| :-- | :-- |
| `stop it first` | Stop the named services and keep them stopped. |
| `writers cannot be established` | A container could not be inspected. Wait for other compose commands to finish, then retry. |
| `ambiguous; select one with --app-service` | Pass `--app-service`. |
| `several application containers` | Find the container that holds the data, then remove the others. |
| `declares` | The container's mount differs from the compose file. Select the file it was created from, or recreate it with the intended data. |
| `has no mount` / `several mounts for its data` / `unsupported type` / `mounts a subpath` | Recreate the container with one volume or bind mount at `/data/privacyidea`. |
| `is named like PI_DB_HOST` | Pass `--db-service`. |
| `is not authorized for the database credential` | Grant the secret and recreate the database container, or select the authorized service. |
| `has no container` / `is not running` / `several running containers` / `no usable` | Run exactly one container of a service that has the dump client. |

## Reverting the helpers

Archives stay valid. Revert the helpers and these instructions together. The
earlier helpers do not check the scheduler or the mount declaration, so confirm by
hand that web and cron are stopped and that the web container has the right mount
before using them.
