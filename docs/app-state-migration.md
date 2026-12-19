# Moving legacy app state to the explicit Compose mount

The root `docker-compose.yml` mounts the project-scoped volume `pi_app_data` (Engine name `<project>_pi_app_data`) at `/data/privacyidea` on both `pi` and `pi-cron`. Earlier versions declared no mount there, so the image created an anonymous volume, or an operator override supplied a bind mount.

**Migrate before you start the updated stack on an existing deployment.** Otherwise it starts on an empty `pi_app_data`. With SQLite it bootstraps a new, empty deployment. With an external database it refuses to start because the encryption key is missing. The old state is not deleted in either case: stop both roles and follow this note. A fresh installation needs none of this.

The state is the `.privacyidea_initialized` marker, the three files under `keys/` and, for SQLite, `privacyidea.db`. It belongs to one database: existing tokens and audit signatures only verify with the matching pair.

Until the migrated deployment is verified:

- Do not run `docker compose down -v`, `docker volume prune` or `docker system prune --volumes`. A prune deletes unattached anonymous volumes, which includes the source once its container is gone.
- Keep the source, the database recovery point and the previous image.
- Stop whenever a check below refuses or you are unsure what a source or destination contains. Do not start `pi` or `pi-cron`, and do not clear or merge either tree.

The commands need Bash, `jq` and Docker Compose 2.24 or newer, and run from the repository root. Keep one shell open so the variables persist. If your deployment uses more Compose files, add their `-f` options to every `docker compose` command.

## 1. Identify the source

Do this while the old containers still exist. Find the project name, then read the actual mount:

```bash
docker ps -a --filter label=com.docker.compose.service=pi \
  --format '{{.Names}}  project={{.Label "com.docker.compose.project"}}  {{.Status}}'
```

```bash
# block: discover
PROJECT=privacyidea-docker   # the project= value printed above
for role in pi pi-cron; do
  for id in $(docker ps -aq --filter "label=com.docker.compose.project=$PROJECT" \
      --filter "label=com.docker.compose.service=$role"); do
    docker inspect "$id" | jq -r --arg role "$role" '.[0].Mounts[]
      | select(.Destination == "/data/privacyidea")
      | [$role, .Type, (if .Type == "volume" then .Name else .Source end)] | @tsv'
  done
done
```

There must be one `pi` line. A `pi-cron` line, if present, must show the same type and source. Record them:

```bash
SOURCE_TYPE=volume           # volume or bind, as printed
SOURCE=<volume name or absolute bind path, as printed>
```

Stop here if there is no line, if the lines differ, or if several candidate volumes exist and none is tied to this deployment by its container or your records. A volume's age or size does not identify it.

Keep the previous image and Compose file for rollback. `PREVIOUS_REV` is the revision you deployed before this update:

```bash
docker tag "$(docker inspect -f '{{.Image}}' "$(docker ps -aq \
  --filter "label=com.docker.compose.project=$PROJECT" \
  --filter label=com.docker.compose.service=pi)")" privacyidea:before-app-state
git show "$PREVIOUS_REV:docker-compose.yml" > docker-compose.previous.yml
```

## 2. Stop the writers and check the source

```bash
docker compose -p "$PROJECT" --profile cron stop pi pi-cron pi-db
```

```bash
# block: check-source
(
  set -eu
  if [ "$SOURCE_TYPE" = volume ]; then docker volume inspect "$SOURCE" >/dev/null; fi
  if [ -n "$(docker ps -q --filter "volume=$SOURCE")" ]; then
    echo "refused: a running container still uses the source" >&2; exit 1
  fi
  docker run --rm --network none --user 0 --entrypoint bash \
    --mount "type=$SOURCE_TYPE,source=$SOURCE,target=/from,readonly" \
    privacyidea:before-app-state -euc '
      cd /from
      for f in .privacyidea_initialized keys/encfile keys/private.pem keys/public.pem; do
        [ -f "$f" ] || { echo "refused: $f is missing from the source" >&2; exit 1; }
      done
      find . -printf "%U:%G %m %P\n" | sort -k3'
)
```

Review the listing. The owner must be `65534:65534` (`nobody:nogroup`) as seen inside the container, and a SQLite deployment must also list `privacyidea.db`. Do not repair anything in the source: a wrong owner or a missing file means this may not be the right one.

## 3. Create the matching recovery point

The app state and the database must be captured from the same stopped moment. Use the copy procedure below to copy into new volumes:

| Deployment | Copy now |
| --- | --- |
| MariaDB from this stack | `${PROJECT}_pi_db_data` to a new volume, for example `${PROJECT}_pi_db_recovery` |
| Reattaching the source directly (step 4A), any database | Also copy the app-state source to a new volume, for example `${PROJECT}_pi_app_recovery`, because the new stack writes to the original |
| Another external database | Take a dump with that server's own tools while both roles are stopped |

With an offline copy (step 4B) the untouched source is itself the app-state recovery point, including the SQLite database.

### Copy procedure

The destination must be new, distinct from the source, empty and used by nothing else. Neither path may contain the other. Create it first:

```bash
DEST_TYPE=volume
DEST=<new volume name>
docker volume inspect "$DEST" >/dev/null 2>&1 && echo "stop: $DEST already exists" || docker volume create "$DEST"
```

For a bind destination use `DEST_TYPE=bind`, an absolute path in `DEST` and `mkdir "$DEST"` without `-p`, so that an existing directory is an error. Then copy. The block mounts the source read-only, refuses before writing anything, and compares content, numeric ownership and modes afterwards:

```bash
# block: copy
(
  set -eu
  for pair in "$SOURCE_TYPE:$SOURCE" "$DEST_TYPE:$DEST"; do
    if [ "${pair%%:*}" = volume ]; then docker volume inspect "${pair#*:}" >/dev/null; fi
  done
  if [ -n "$(docker ps -q --filter "volume=$SOURCE")" ]; then
    echo "refused: a running container still uses the source" >&2; exit 1
  fi
  if [ -n "$(docker ps -aq --filter "volume=$DEST")" ]; then
    echo "refused: another container uses the destination" >&2; exit 1
  fi
  docker run --rm --network none --user 0 --entrypoint bash \
    --mount "type=$SOURCE_TYPE,source=$SOURCE,target=/from,readonly" \
    --mount "type=$DEST_TYPE,source=$DEST,target=/to" \
    privacyidea:before-app-state -euo pipefail -c '
      [ "$(stat -c %d:%i /from)" != "$(stat -c %d:%i /to)" ] ||
        { echo "refused: source and destination are the same" >&2; exit 1; }
      entries=$(ls -A /to)
      [ -z "$entries" ] || { echo "refused: destination is populated" >&2; exit 1; }
      cp -a /from/. /to/
      manifest() {
        cd "$1"
        find . -printf "%y %U:%G %m %P %l\n" | sort
        find . -type f -print0 | sort -z | xargs -0r sha256sum
      }
      from=$(manifest /from); to=$(manifest /to)
      [ "$from" = "$to" ] || { echo "failed: the copy differs from the source" >&2; exit 1; }
      echo "copied and verified"'
)
```

After a refusal or failure leave both trees as they are and start again with another new destination.

To copy the MariaDB volume, set `SOURCE_TYPE=volume` and `SOURCE="${PROJECT}_pi_db_data"` for that copy only, then restore the recorded app-state values.

## 4. Attach the state to both roles

Choose one.

### A. Reattach the source directly

No data is copied into a new app-state volume. Save this as `docker-compose.app-state.yml`, with the recorded volume name:

```yaml
services:
  pi:
    volumes:
      - legacy_app_state:/data/privacyidea
  pi-cron:
    volumes:
      - legacy_app_state:/data/privacyidea
volumes:
  legacy_app_state:
    external: true
    name: RECORDED_VOLUME_NAME
```

For a bind source, drop the `volumes:` section at the end and use `- /absolute/path:/data/privacyidea` on both services.

The override must replace `/data/privacyidea` on **both** `pi` and `pi-cron`. Compose merges mounts per service, so naming only one leaves the other on the default volume.

From now on every command needs both files. `make run` passes only `docker-compose.yml` and would start on the empty default volume, so start this deployment with `docker compose` and both `-f` options instead, or use an offline copy to the default volume.

### B. Copy offline to the default volume

This needs no override afterwards, and `make run` keeps working. Run the copy procedure with the recorded source and this destination. The labels let Compose recognise the volume as its own:

```bash
DEST_TYPE=volume
DEST="${PROJECT}_pi_app_data"
docker volume inspect "$DEST" >/dev/null 2>&1 && echo "stop: $DEST already exists" ||
  docker volume create --label "com.docker.compose.project=$PROJECT" \
    --label com.docker.compose.volume=pi_app_data "$DEST"
```

If the volume already exists, an earlier start may have populated it. Stop, and use a differently named new volume with the override from option A.

## 5. Check the rendered mounts before starting

Include `-f docker-compose.app-state.yml` only if you created it:

```bash
docker compose -p "$PROJECT" -f docker-compose.yml -f docker-compose.app-state.yml \
  --profile cron config --format json > app-state-render.json
```

A service mount names a Compose volume *key*. The Engine name is in the top-level `volumes.<key>.name`, so resolve the key before comparing:

```bash
# block: check-render
jq -r '.volumes as $v | .services | to_entries[]
  | select(.key == "pi" or .key == "pi-cron") | .key as $role
  | .value.volumes[]? | select(.target == "/data/privacyidea")
  | [$role, .type, (if .type == "volume" then $v[.source].name else .source end)]
  | @tsv' app-state-render.json
```

Expect exactly one line for `pi` and one for `pi-cron`, both with the same type and with the recorded source (option A) or the copy destination (option B). Anything else means stop. Also check that `.name` is your project and `.volumes.pi_db_data.name` is the existing database volume.

## 6. Start and verify

Start web alone and wait until it reports healthy:

```bash
docker compose -p "$PROJECT" -f docker-compose.yml -f docker-compose.app-state.yml up -d pi
```

Verify before resuming normal operation:

- The log says `privacyIDEA already initialized; skipping bootstrap`. If it creates tables or an admin, stop both roles at once: the mount is wrong.
- The step 1 `discover` block reports the intended source for `pi`, and the marker and the three key files are unchanged. An old, stopped `pi-cron` container still shows the previous source until it is recreated below.
- An existing admin can log in.
- A token enrolled before the migration accepts its next code.
- Audit entries from before the migration and the new ones show a valid signature in the audit view.

Then start the scheduler with the same files and `--profile cron up -d pi-cron`, and run `discover` again: both roles must report the same source.

Keep the source, the recovery point and `privacyidea:before-app-state` until you have also taken and checked a new backup ([Backup and restore](../README.md#backup-and-restore)). Remove them by exact name only after that. With option A the source is now the live volume and must stay.

## Rollback

Stop both roles, and stop the database before switching its volume:

```bash
docker compose -p "$PROJECT" --profile cron stop pi pi-cron pi-db
```

Save `docker-compose.rollback.yml`. It attaches the recorded source explicitly, because the previous Compose file alone would create another anonymous volume:

```yaml
services:
  pi:
    volumes:
      - legacy_app_state:/data/privacyidea
  pi-cron:
    volumes:
      - legacy_app_state:/data/privacyidea
volumes:
  legacy_app_state:
    external: true
    name: RECORDED_VOLUME_NAME
  # Only when the database must return to its recovery point:
  pi_db_data:
    external: true
    name: DATABASE_RECOVERY_VOLUME_NAME
```

For a bind source use its path on both services, as in option A.

- **The database was not changed beyond normal use:** the recorded source and the current database still match. Omit `pi_db_data`.
- **The database is damaged or its schema was upgraded:** attach the recovery volume. After a direct reattachment, also use the app-state recovery copy instead of the source. Logins, token counters and audit entries written since the recovery point are lost, so one-time codes used since then could be accepted again. Copy a recovery volume first if you need to keep it unmodified.

Render, check the mounts as in step 5, then start the previous configuration:

```bash
export PRIVACYIDEA_IMAGE=privacyidea:before-app-state
docker compose -p "$PROJECT" -f docker-compose.previous.yml -f docker-compose.rollback.yml up -d --no-build pi
```

Repeat the step 6 checks before starting `pi-cron` with the same files and resuming normal use.
