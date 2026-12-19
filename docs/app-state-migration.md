# Moving legacy app state to the explicit Compose mount

The root `docker-compose.yml` mounts the project-scoped volume `pi_app_data` (Engine name `<project>_pi_app_data`) at `/data/privacyidea` on both `pi` and `pi-cron`. Earlier versions declared no mount there, so the image created an anonymous volume, or an operator override supplied a bind mount.

**Migrate before you start the updated stack on an existing deployment.** Otherwise it starts on an empty `pi_app_data`. With SQLite it bootstraps a new, empty deployment. With an external database it refuses to start because the encryption key is missing. The old state is not deleted in either case: stop both roles and follow this note. A fresh installation needs none of this.

The state is the `.privacyidea_initialized` marker, the three files under `keys/` and, for SQLite, `privacyidea.db`. It belongs to one database: existing tokens and audit signatures only verify with the matching pair.

Until the migrated deployment is verified:

- Do not run `docker compose down -v`, `docker volume prune` or `docker system prune --volumes`. A prune deletes unattached anonymous volumes, which includes the source once its container is gone.
- Keep the source, the database recovery point and the previous image.
- Stop whenever a check below refuses or you are unsure what a source or destination contains. Do not start `pi` or `pi-cron`, and do not clear or merge either tree.

The commands need a Linux host with Bash, GNU coreutils, `jq` and Docker Compose 2.24 or newer, and run from the repository root. Keep one shell open so the variables and functions persist. If your deployment uses more Compose files, add their `-f` options to `STACK` in step 4 and to `PREVIOUS_STACK` in the rollback.

Define the checks that later blocks use. Each one refuses when Docker cannot answer, so a failed listing is never read as "nothing uses it":

```bash
# block: helpers
refuse() { echo "refused: $*" >&2; exit 1; }   # only called inside ( ... ) blocks
state_path() {   # TYPE SOURCE -> normalized host path
  local path
  case "$1" in
    volume) path=$(docker volume inspect -f '{{.Mountpoint}}' "$2") || return 1 ;;
    bind) path=$2 ;;
    *) return 1 ;;
  esac
  case "$path" in /*) realpath -m -- "$path" ;; *) return 1 ;; esac
}
require_idle() {   # SOURCE: no running container uses it
  local users
  users=$(docker ps -q --filter "volume=$1") || refuse "could not list the containers using $1"
  [ -z "$users" ] || refuse "a running container still uses the source"
}
require_unused() {   # DEST: no container at all uses it
  local users
  users=$(docker ps -aq --filter "volume=$1") || refuse "could not list the containers using $1"
  [ -z "$users" ] || refuse "another container uses the destination"
}
require_apart() {   # neither path equals or contains the other
  local from to
  from=$(state_path "$SOURCE_TYPE" "$SOURCE") || refuse "could not resolve the source path"
  to=$(state_path "$DEST_TYPE" "$DEST") || refuse "could not resolve the destination path"
  case "${to%/}/" in "${from%/}/"*) refuse "the destination is the source or inside it" ;; esac
  case "${from%/}/" in "${to%/}/"*) refuse "the source is inside the destination" ;; esac
}
```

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

Keep the previous image and Compose file for rollback:

```bash
PREVIOUS_REV=<commit or tag you deployed before this update>
docker tag "$(docker inspect -f '{{.Image}}' "$(docker ps -aq \
  --filter "label=com.docker.compose.project=$PROJECT" \
  --filter label=com.docker.compose.service=pi)")" privacyidea:before-app-state
git show "${PREVIOUS_REV:?set PREVIOUS_REV first}:docker-compose.yml" > docker-compose.previous.yml
```

## 2. Stop the writers and check the source

```bash
docker compose -p "$PROJECT" --profile cron stop pi pi-cron pi-db
```

```bash
# block: check-source
(
  set -eu
  state_path "$SOURCE_TYPE" "$SOURCE" >/dev/null || refuse "could not resolve the source"
  require_idle "$SOURCE"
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

Record when you did this. A later restore needs it to find the tokens used since:

```bash
RECOVERY_POINT=$(date -u +%FT%TZ); echo "recovery point: $RECOVERY_POINT"
```

Use named volumes for these copies and for the copy in step 4B, because the rollback attaches them by volume name. A bind destination is only for an extra copy that you keep elsewhere.

With an offline copy (step 4B) the untouched source is itself the app-state recovery point, including the SQLite database.

### Copy procedure

The destination must be new, distinct from the source, empty and used by nothing else. Neither path may contain the other. Name it, then create it. The block checks the path and refuses an existing destination before it creates anything:

```bash
DEST_TYPE=volume             # or bind, with an absolute path in DEST
DEST=<new volume name>
```

```bash
# block: create-destination
(
  set -eu
  if [ "$DEST_TYPE" = bind ]; then
    require_apart
    mkdir -- "$DEST" || refuse "could not create $DEST as a new directory"
  else
    volumes=$(docker volume ls -q) || refuse "could not list the volumes"
    if grep -Fxq -- "$DEST" <<<"$volumes"; then refuse "volume $DEST already exists"; fi
    labels=()
    if [ "$DEST" = "${PROJECT}_pi_app_data" ]; then   # let Compose recognise its own volume
      labels=(--label "com.docker.compose.project=$PROJECT" --label com.docker.compose.volume=pi_app_data)
    fi
    docker volume create "${labels[@]}" "$DEST"
  fi
)
```

Then copy. The block mounts the source read-only, refuses before writing anything, and compares content, numeric ownership and modes afterwards:

```bash
# block: copy
(
  set -eu
  require_apart
  require_idle "$SOURCE"
  require_unused "$DEST"
  docker run --rm --network none --user 0 --entrypoint bash \
    --mount "type=$SOURCE_TYPE,source=$SOURCE,target=/from,readonly" \
    --mount "type=$DEST_TYPE,source=$DEST,target=/to" \
    privacyidea:before-app-state -euo pipefail -c '
      from_id=$(stat -c %d:%i /from); to_id=$(stat -c %d:%i /to)
      [ "$from_id" != "$to_id" ] || { echo "refused: source and destination are the same" >&2; exit 1; }
      entries=$(ls -A /to)
      [ -z "$entries" ] || { echo "refused: destination is populated" >&2; exit 1; }
      cp -a /from/. /to/
      manifest() {
        cd "$1" &&
          find . -printf "%y %U:%G %m %P %l\n" | sort &&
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

```bash
STACK=(-f docker-compose.yml -f docker-compose.app-state.yml)
```

From now on every command needs both files. `make run` passes only `docker-compose.yml` and would start on the empty default volume, so start this deployment with `docker compose` and both `-f` options instead, or use an offline copy to the default volume.

### B. Copy offline to the default volume

This needs no override file, and `make run` keeps working. Set this destination, then run the `create-destination` and `copy` blocks from step 3 with the recorded source:

```bash
DEST_TYPE=volume
DEST="${PROJECT}_pi_app_data"
STACK=(-f docker-compose.yml)
```

If the volume already exists, an earlier start may have populated it. Stop, and use a differently named new volume with the override and `STACK` from option A.

## 5. Check the rendered mounts before starting

`STACK` holds the files for the option you chose:

```bash
docker compose -p "$PROJECT" "${STACK[@]:?set STACK in step 4}" --profile cron \
  config --format json > app-state-render.json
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
docker compose -p "$PROJECT" "${STACK[@]:?set STACK in step 4}" up -d pi
```

Verify before resuming normal operation:

- The log says `privacyIDEA already initialized; skipping bootstrap`. If it creates tables or an admin, stop both roles at once: the mount is wrong.
- The step 1 `discover` block reports the intended source for `pi`, and the marker and the three key files are unchanged. An old, stopped `pi-cron` container still shows the previous source until it is recreated below.
- An existing admin can log in.
- A token enrolled before the migration accepts its next code.
- Audit entries from before the migration and the new ones show a valid signature in the audit view.

Then start the scheduler and run `discover` again. Both roles must report the same source:

```bash
docker compose -p "$PROJECT" "${STACK[@]:?set STACK in step 4}" --profile cron up -d pi-cron
```

Keep the source, the recovery point and `privacyidea:before-app-state` until you have also taken and checked a new backup ([Backup and restore](../README.md#backup-and-restore)). Remove them by exact name only after that. With option A the source is now the live volume and must stay.

## Rollback

Work through the steps in order. Clients stay cut off from step 1 until step 7, so no client reaches web before every check has passed. This needs Docker Compose 2.25 or newer. In a new shell, first set `PROJECT`, `SOURCE_TYPE`, `SOURCE` and `STACK` again from your records and define the `helpers` block.

Decide whether the data written since the migration is still good. **With SQLite the database is part of the app state, so the state you attach also decides which database you get.**

| Choice | Migrated by | Attach as app state | Form | `pi_db_data` |
| --- | --- | --- | --- | --- |
| **Keep current data.** The database is healthy and its schema was not upgraded | A, reattached | The recorded source | Volume or bind, as recorded | Omit |
| | B, copied, SQLite | The copy (`<project>_pi_app_data` unless you named it differently): it holds the current database, the recorded source does not | Always volume | Omit |
| | B, copied, external database | The recorded source | Volume or bind, as recorded | Omit |
| **Restore the pre-migration state.** The database is damaged or its schema was upgraded | A, reattached | The app-state recovery copy | Always volume | The database recovery volume (MariaDB) |
| | B, copied | The recorded source | Volume or bind, as recorded | The database recovery volume (MariaDB) |

**Restoring loses data.** Enrollments, logins, token counters and audit entries written since the recovery point are gone, and one-time codes used since then could be accepted again until step 5 is done. Attaching a recovery volume also starts changing it, so copy it first if you need to keep it.

### 1. Cut off clients

Save this as `docker-compose.isolate.yml`. It moves web and its database to a private network and publishes web only on a separate loopback port for you. The TLS proxy, other containers, the usual port 8080 and any wider `ports:` override then have no route to web:

```yaml
# file: docker-compose.isolate.yml
services:
  pi:
    ports: !override
      - "127.0.0.1:${ISOLATED_PORT:?}:8080"
    networks: !override
      rollback_isolated: {}
  pi-cron:
    networks: !override
      rollback_isolated: {}
  pi-db:
    networks: !override
      rollback_isolated: {}
networks:
  rollback_isolated: {}
```

Stop the proxy, the scheduler and web. From here no client request is served:

```bash
unset ROLLBACK_CHECKED
export ISOLATED_PORT=18080   # any free host port that no client uses
docker compose -p "$PROJECT" "${STACK[@]:?set STACK in step 4}" --profile cron --profile tls \
  stop caddy pi-cron pi
CUTOFF=$(date -u +%FT%TZ); echo "client cutoff: $CUTOFF"
```

Run this check each time the steps below ask for it. It refuses if the proxy runs, if web is published or networked any other way, or if another container shares its network:

```bash
# block: check-isolated
(
  set -euo pipefail
  running() {
    docker ps -q --no-trunc --filter "label=com.docker.compose.project=$PROJECT" \
      --filter "label=com.docker.compose.service=$1"
  }
  proxy=$(running caddy) || refuse "could not list the proxy container"
  [ -z "$proxy" ] || refuse "the TLS proxy is running"
  web=$(running pi) || refuse "could not list the web container"
  [ -n "$web" ] && [ "$(wc -l <<<"$web")" -eq 1 ] || refuse "expected exactly one running web container"
  ports=$(docker inspect "$web" | jq -r '.[0].HostConfig.PortBindings // {} | to_entries[]
    | .key as $port | .value[]? | "\(.HostIp):\(.HostPort)->\($port)"') || refuse "could not read the published ports"
  [ "$ports" = "127.0.0.1:$ISOLATED_PORT->8080/tcp" ] || refuse "web is published as: ${ports:-nothing}"
  networks=$(docker inspect "$web" | jq -r '.[0].NetworkSettings.Networks | keys[]') || refuse "could not read the networks"
  [ "$networks" = "${PROJECT}_rollback_isolated" ] || refuse "web is attached to: $networks"
  members=$(docker ps -q --filter "network=${PROJECT}_rollback_isolated") || refuse "could not list the network members"
  for id in $members; do
    member=$(docker inspect "$id" | jq -r '.[0].Config.Labels
      | "\(.["com.docker.compose.project"])/\(.["com.docker.compose.service"])"') || refuse "could not inspect $id"
    case "$member" in
      "$PROJECT/pi" | "$PROJECT/pi-cron" | "$PROJECT/pi-db") ;;
      *) refuse "another container shares the network: $member" ;;
    esac
  done
  echo "isolated: web answers only on 127.0.0.1:$ISOLATED_PORT"
)
```

### 2. Save the audit records (restore only)

Skip this step if you keep current data. Otherwise decide now how you will find the tokens whose codes were used since the recovery point. The restored database cannot tell you, because the restore removes exactly those entries.

**By default, treat every counter-based token as affected.** You may narrow this to a list only if independent records cover the whole time from the recovery point (step 3 of the migration) to the client cutoff. To save such a record, start the current web in isolation and run `check-isolated`:

```bash
docker compose -p "$PROJECT" "${STACK[@]:?set STACK in step 4}" -f docker-compose.isolate.yml up -d --wait pi
```

Then log in on `http://127.0.0.1:$ISOLATED_PORT` and download the complete, unfiltered audit log as CSV. Keep it outside the deployment. Use it only if **all** of these hold:

- It contains entries from before the recovery point. Otherwise audit rotation may have removed part of the period.
- It runs up to the client cutoff, and the audit log was enabled and written to this database all the time.
- Every successful validation since the recovery point names a token serial.

If web does not start, a condition fails, or you are unsure, treat every counter-based token as affected. Client logs can replace the export only if they meet the same conditions for every client.

### 3. Attach the selected state

Remove the containers so that the next start cannot keep an old mount. This removes no volume:

```bash
docker compose -p "$PROJECT" "${STACK[@]:?set STACK in step 4}" --profile cron --profile tls \
  stop caddy pi pi-cron pi-db
docker compose -p "$PROJECT" "${STACK[@]:?set STACK in step 4}" --profile cron --profile tls \
  rm -f caddy pi pi-cron pi-db
```

Set the state from the table row you chose:

```bash
ROLLBACK_TYPE=volume         # bind only if the row says "recorded source" and SOURCE_TYPE is bind
ROLLBACK_STATE=<volume name from the row, or the recorded bind path>
ROLLBACK_DB="${PROJECT}_pi_db_data"   # or the database recovery volume when restoring MariaDB
```

Save `docker-compose.rollback.yml`. The previous Compose file alone would not attach this state. For `ROLLBACK_TYPE=volume`, which includes every copy and recovery copy **even if your recorded source is a bind mount**:

```yaml
# file: docker-compose.rollback.yml (volume)
services:
  pi:
    volumes:
      - rollback_app_state:/data/privacyidea
  pi-cron:
    volumes:
      - rollback_app_state:/data/privacyidea
volumes:
  rollback_app_state:
    external: true
    name: ROLLBACK_STATE
```

For `ROLLBACK_TYPE=bind`:

```yaml
# file: docker-compose.rollback.yml (bind)
services:
  pi:
    volumes:
      - ROLLBACK_STATE:/data/privacyidea
  pi-cron:
    volumes:
      - ROLLBACK_STATE:/data/privacyidea
```

Replace `ROLLBACK_STATE` with its value. Only when restoring the MariaDB recovery volume, also add this under the top-level `volumes:` key (create the key in the bind form):

```yaml
# file: docker-compose.rollback.yml (database)
  pi_db_data:
    external: true
    name: ROLLBACK_DB
```

For another external database, restore the dump from step 3 of the migration with that server's tools now.

Render the previous configuration and check the mounts. Do not continue unless the check confirms them:

```bash
PREVIOUS_STACK=(-f docker-compose.previous.yml -f docker-compose.rollback.yml)
export PRIVACYIDEA_IMAGE=privacyidea:before-app-state
docker compose -p "$PROJECT" "${PREVIOUS_STACK[@]}" -f docker-compose.isolate.yml \
  --profile cron config --format json > app-state-render.json
```

```bash
# block: check-rollback-render
(
  set -euo pipefail
  actual=$(jq -r '.volumes as $v | .services | to_entries[]
    | select(.key == "pi" or .key == "pi-cron") | .key as $role
    | .value.volumes[]? | select(.target == "/data/privacyidea")
    | [$role, .type, (if .type == "volume" then $v[.source].name else .source end)]
    | @tsv' app-state-render.json | sort) || refuse "could not read the render"
  expected=$(printf '%s\t%s\t%s\n' pi "$ROLLBACK_TYPE" "$ROLLBACK_STATE" \
    pi-cron "$ROLLBACK_TYPE" "$ROLLBACK_STATE" | sort)
  [ "$actual" = "$expected" ] || refuse "the rendered mounts are not the selected state: $actual"
  database=$(jq -r '.volumes.pi_db_data.name' app-state-render.json) || refuse "could not read the render"
  [ "$database" = "$ROLLBACK_DB" ] || refuse "the rendered database volume is $database"
  echo "both roles mount $ROLLBACK_TYPE $ROLLBACK_STATE; database volume $database"
)
```

### 4. Start web in isolation and check it

```bash
docker compose -p "$PROJECT" "${PREVIOUS_STACK[@]}" -f docker-compose.isolate.yml up -d --wait --no-build pi
```

Run `check-isolated` again, then check on the isolated port:

- The log says `privacyIDEA already initialized; skipping bootstrap`.
- `discover` from step 1 of the migration shows the selected state for `pi`.
- The marker and the three key files are unchanged, and an existing admin can log in.
- Old audit entries show a valid signature.
- If you keep current data, an existing token accepts its next code. After a restore, do this only after step 5.

If any check fails, stop web and do not continue.

### 5. Reconcile token counters (restore only)

Skip this step if you keep current data. After a restore the counters are behind the users' devices. Counter-based tokens are the types `hotp`, `sms`, `email`, `paper`, `tan` and `daplug`. Work on the isolated port:

1. Make the list of affected tokens. With complete records from step 2, take every serial that appears in them since the recovery point. Otherwise take **every** counter-based token. The restored audit view showing no recent use proves nothing.
2. Disable all affected tokens, and note which were already disabled.
3. Resynchronize each affected `hotp` or `daplug` token with two new consecutive codes from the user's device. This moves the counter past every code already used. Enroll affected `sms`, `email`, `paper` and `tan` tokens again, because they have no device to resynchronize from.
4. Enable a token only after its resynchronization succeeded, and only if it was enabled before. A token whose user is not available stays disabled.
5. Check that a resynchronized token accepts its next code and refuses one that was already used.

Tokens created after the recovery point no longer exist and must be enrolled again.

### 6. Start the scheduler

Only when every check in step 4, and step 5 after a restore, has passed:

```bash
ROLLBACK_CHECKED=yes
```

The next blocks refuse without it:

```bash
# block: start-scheduler
(
  set -eu
  [ "${ROLLBACK_CHECKED:-}" = yes ] || refuse "the checks in steps 4 and 5 are not confirmed"
  docker compose -p "$PROJECT" "${PREVIOUS_STACK[@]}" -f docker-compose.isolate.yml \
    --profile cron up -d --no-build pi-cron
)
```

Run `discover` and `check-isolated` again. Both roles must show the selected state.

### 7. Let clients back in

This recreates the services on their normal networks and port, without the isolation file. Run this block, and the proxy block below if your deployment uses the TLS proxy, with the same `PI_BASE_URL` in the environment as before:

```bash
# block: reopen
(
  set -eu
  [ "${ROLLBACK_CHECKED:-}" = yes ] || refuse "the checks in steps 4 and 5 are not confirmed"
  docker compose -p "$PROJECT" "${PREVIOUS_STACK[@]}" --profile cron up -d --wait --no-build pi pi-cron
  docker network rm "${PROJECT}_rollback_isolated" >/dev/null
)
```

Run `discover` once more. If the deployment uses the TLS proxy, start it last:

```bash
# block: reopen-proxy
(
  set -eu
  [ "${ROLLBACK_CHECKED:-}" = yes ] || refuse "the checks in steps 4 and 5 are not confirmed"
  docker compose -p "$PROJECT" "${PREVIOUS_STACK[@]}" --profile tls up -d --no-build caddy
)
```
