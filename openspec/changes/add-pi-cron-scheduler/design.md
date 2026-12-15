# Scheduler design

## 1. Entrypoint and deployment

Use a branch in the existing entrypoint, before mount selection and hooks. Only the exact string `PI_CRON_MODE=true` selects cron. Unset, empty and every other value use the existing web path without a cron diagnostic. Split `configure_privacyidea.sh` at the render boundary so the scheduler reuses its secret resolution, key-path defaults, database URI assembly and template render inside its own container. Export `PRIVACYIDEA_CONFIGFILE` as the rendered `$PI_CFG_DIR/$PI_CFG_FILE` for the scheduler and every command, then `exec` the virtualenv scheduler under tini. A render or required-secret failure — including a direct exit from the shared secret helper — emits the fixed configuration refusal, exits 1 before any task is dispatched, with the raw render and child output suppressed. The cron path skips hooks, mount copying, bootstrap, schema upgrades and canary installation.

Compose uses the same image, database settings and secret-file wiring as `pi`, with an opt-in `cron` profile and a two-minute stop grace period. The service carries a stable `hostname: pi-cron` and a distinct `PI_NODE_UUID` so both roles stay registered as separate nodes, and it disables the image's HTTP health probe because it serves no HTTP (a standalone container uses `--no-healthcheck`). Cron always renders into a private temporary directory with a single safe filename, so it never unlinks or replaces another role's configuration. Use `volumes_from: [pi]` in the shipped stack to reuse its existing data mount and keys, including an existing anonymous volume. Keep the healthy database dependency. `volumes_from` is a Compose startup dependency: it makes Compose start `pi-cron` after the `pi` container is running — rendered as `depends_on: pi: {condition: service_started}` — and not after the web bootstrap. The shipped stack declares no restart policy, so a first start that brings both up together can leave the scheduler exited with `refused: web bootstrap incomplete`; bring `pi` up and let its bootstrap finish, then start `pi-cron`. In custom deployments mount just the same data volume explicitly. [Compose service specification](https://compose-spec.github.io/compose-spec/05-services.html#volumes_from), [profiles](https://docs.docker.com/compose/how-tos/profiles/), [startup ordering](https://docs.docker.com/compose/how-tos/startup-order/) (checked 2026-12-14).

## 2. Single instance for pi-cron

Open `PI_DATA_DIR` itself read-only as a directory and hold a Linux `flock(LOCK_EX | LOCK_NB)` for the scheduler's lifetime. Contention exits 1 immediately, before any database check or task. An open or lock error also exits 1. Keep the descriptor private to the scheduler: non-inheritable across `exec`, closed on exit, and held through each child's drain and reap. Passing it to a child would let the child duplicate or prolong ownership, so no orphan-survival guarantee is made; the kernel releases the lock when the scheduler closes it. There is no lock file, holder record, polling or stale-lock cleanup.

The guarantee covers containers on one Linux host sharing the same local directory inode, including a Docker local volume at `/data/privacyidea`, even with an external database. A read-only mount of that inode can participate for external databases. Different volumes on the same host, database-only sharing across hosts, and network filesystems are outside the guarantee. Instances using independent locks can both start, so deploy one scheduler total per shared database in those topologies. The guard coordinates this role's instances. Manual maintenance commands and external schedulers require operator coordination. P2 at `527b236` demonstrated duplicate successful periodic calls on one volume. [Linux flock](https://man7.org/linux/man-pages/man2/flock.2.html), [Python subprocess descriptor inheritance](https://docs.python.org/3.14/library/subprocess.html#popen-constructor) (checked 2026-12-14).

## 3. Readiness for pi-cron

After acquiring the lock, make one read-only readiness probe against the rendered URI. Use the installed SQLAlchemy inspector to require the core privacyIDEA tables `config`, `token` and `periodictask`. Open file-backed SQLite in read-only mode for inspection so a missing database is classified as missing schema without creating an empty file. A SQLite `unable to open database file` or missing-file error raised while opening that file is the schema-missing case, not a connection failure, so an empty volume reports `refused: privacyIDEA schema missing`; any other connection or inspection error is database unavailable. Cap the one probe at 30 seconds in a supervised child, allowing for cold imports while bounding an unresponsive driver. When the schema exists, require the web bootstrap marker unless `PI_SKIP_BOOTSTRAP=true` delegates setup to the operator. This prevents a start during the interval between table creation and key/admin setup. Each failure exits 1 before the start summary or any task. Start a new instance after the operator completes bootstrap or restores connectivity. P5 showed exit 1 and tracebacks from the installed maintenance commands for both failure modes. [SQLAlchemy reflection](https://docs.sqlalchemy.org/en/20/core/reflection.html#sqlalchemy.engine.reflection.Inspector.get_table_names), [SQLite file URI modes](https://www.sqlite.org/uri.html) (checked 2026-12-14).

## 4. Scheduling, timeout and stop for pi-cron

Use the eight tasks in §6 and the installed console commands, with argument vectors and no shell. Run one child at a time. Compute the first UTC wall-clock slot strictly after readiness and the first interval slot one full interval after scheduler start, using a monotonic clock for intervals and elapsed time. Advance due slots independently of child completion and keep at most one pending occurrence per task, ordered by due time and then task-table order. A long child can delay subsequent dispatch, but the oldest due occurrence of each other task is retained without replaying every missed minute. A fresh process starts with an empty queue.

Run each task in its own process group via `Popen(start_new_session=True)`. On timeout, send SIGKILL to the group, reap the child, report timeout and dispatch the next due task. Descendants in that group are killed too. Detached descendants are outside the supported task contract. On SIGTERM, wake the idle loop and exit 0, or mark the active task as unfinished, stop dispatching, and wait for the active task's completion or its original timeout, then exit 0. If the Compose grace period expires first, Docker sends SIGKILL and the container's PID namespace is torn down. A forced container stop leaves the unfinished line, no completion line and Docker exit status 137. For a reaped task, both schedulers log the Python child return code, including `rc=-9` for SIGKILL. [Python return codes](https://docs.python.org/3.14/library/subprocess.html#subprocess.Popen.returncode) (checked 2026-12-15). P3 observed a timed-out direct child and a later tick; the mechanism probe then exercised this design's process-group kill (`start_new_session=True`, SIGKILL to the group, `process group gone=True`) and the following slot. P4 observed successful completion during grace, and the mechanism probe observed both the inside-grace completion (exit 0) and the grace-expiry case (unfinished line, no completion line, exit 137). [Python subprocess](https://docs.python.org/3.13/library/subprocess.html#subprocess.Popen), [tini signal forwarding](https://github.com/krallin/tini/tree/v0.19.0#process-group-killing), [Compose stop grace](https://docs.docker.com/reference/compose-file/services/#stop_grace_period), [Linux PID namespaces](https://man7.org/linux/man-pages/man7/pid_namespaces.7.html) (checked 2026-12-14).

## 5. Web-owned audit rotation

### Process and ownership

After hooks, render, bootstrap or explicit skip, upgrade and the existing canary gate, both HTTP and TLS paths still exec Gunicorn directly. A failed web gate starts no rotation. Tini forwards signals to its one immediate child by default and exits with it. A sibling launched by the shell would have neither guaranteed SIGTERM delivery nor a drain period. Keep the existing tini invocation. [Tini forwarding and exit](https://github.com/krallin/tini/blob/v0.19.0/README.md#process-group-killing) (checked 2026-12-15).

Use the existing Gunicorn config's `post_worker_init` hook, after the worker has loaded the actual Flask app. After validating settings, writer and destination, each eligible worker tries once to own one timer thread. Use nonblocking exclusive flock on a separate, stable, empty `PI_DATA_DIR/.pi_audit_rotation.lock` (open without truncation or following symlinks, create mode 0600, require a regular file). The directory lock in §2 belongs to cron. Never replace or unlink the rotation lock. The same local-volume boundary applies. A losing worker or second replica serves HTTP with rotation refused. Open, validation, lock or thread-start failure disables rotation locally and releases any acquired lock. A read-only volume needs a pre-existing readable lock file. No polling or automatic promotion. If the owner disappears, a newly initialized worker can acquire ownership, otherwise restart the intended replica. Deploy one enabled web replica per destination outside this topology. Use a full stop before changing writer or destination across replicas.

Gunicorn forwards TERM to workers. The timer checks the worker's live flag before every launch and wakes at least once a second while idle to detect shutdown without replacing signal handlers. On Gunicorn 27.0.1, `worker_exit` runs in the worker process with the same PID as `post_worker_init` (probe 1). That worker signals its timer to stop, joins it and then releases its lock. On stop, dispatch nothing further, flush the unfinished line for an active run and drain through completion or its original timeout. Pass the lock descriptor only to the bounded rotation child so abrupt worker death cannot admit another deletion during that run. Use §4 process-group timeout and reap. Set `pi` stop grace to 2m alongside the shipped 120s Gunicorn graceful timeout. An earlier worker kill, shorter configured grace or container SIGKILL can cut drain short. An unfinished line without a result indicates an indeterminate run. If a worker dies abruptly its timer cannot enforce the remaining timeout. A surviving child holds the lock until exit or container teardown. Stop that container before replacement. [Gunicorn 27 worker initialization and TERM](https://github.com/benoitc/gunicorn/blob/27.0.1/gunicorn/workers/base.py), [arbiter stop and worker exit](https://github.com/benoitc/gunicorn/blob/27.0.1/gunicorn/arbiter.py) (checked 2026-12-15).

### One effective configuration

Remove all publication, invalidation, comparisons and reader/writer commands for `.pi_cron_audit_settings`. Ignore any old file. Cron has no rotation command, writer inference or audit settings. A web worker uses its loaded `worker.wsgi.config` as the sole source, including hooks, Flask overrides and relative-path resolution. Configuration changes take effect on web replacement. Never evaluate a second config file for deletion.

Accept the exact `privacyidea.lib.auditmodules.sqlaudit` writer or `privacyidea.lib.auditmodules.containeraudit` with that exact SQL member in a well-formed list of nonblank module names. Preserve malformed entries for rejection. Missing, malformed, ambiguous or non-SQL writers yield a disabled summary and one `nothing-to-rotate` result with zero deletions and no child, even with historical SQL rows.

Destination overrides are effective-config-only. Set `PI_AUDIT_SQL_URI` and `PI_AUDIT_SQL_OPTIONS` in the `pi.cfg` loaded by the web app. The shipped `pi-config.template` renders neither key. Raw environment settings alone leave the main database eligible for deletion. Document this in the operator instructions.

Freeze the writer, effective audit URI and engine options together from that app. Follow the SQL writer's key-presence rules. Only an absent `PI_AUDIT_SQL_URI` selects `SQLALCHEMY_DATABASE_URI`, and only absent `PI_AUDIT_SQL_OPTIONS` selects `SQLALCHEMY_ENGINE_OPTIONS` (default empty mapping). Reject empty or ambiguous destinations, relative, in-memory or missing SQLite files, and any options value that is null, is not a mapping or cannot round-trip losslessly as plain JSON. This prevents changing the target or silently dropping connection options. Send only these validated values via private stdin to a fresh virtualenv child in the web container. Invoke the installed `rotate_audit` Click command inside a minimal Flask application context populated from those values. This uses the upstream deletion algorithm without a second app factory, shell, disk record, inherited connection or credentials in arguments. Suppress raw child streams. [3.14.1 SQL writer](https://github.com/privacyidea/privacyidea/blob/v3.14.1/privacyidea/lib/auditmodules/sqlaudit.py), [rotation command](https://github.com/privacyidea/privacyidea/blob/v3.14.1/privacyidea/cli/pimanage/audit.py), [Flask context](https://flask.palletsprojects.com/en/stable/appcontext/) (checked 2026-12-15).

With `PI_SKIP_BOOTSTRAP=true` use the same web gate and require an existing audit schema, without requiring a marker. Validate the destination before launch and recheck it before any child connection. Refuse unsafe targets and missing SQLite files before opening them. Within the task timeout, first inspect the target for `pidea_audit` using a non-creating connection. Only after that preflight succeeds may `rotate_audit` connect. It creates no audit table. A missing table or unavailable database refuses this occurrence.

For SQLite, preserve the validated absolute path and options. Use SQLite URI mode `ro` for inspection and `rw` for rotation, with `uri=true` in each SQLAlchemy URL. Both opens require an existing file, even if it disappears after validation. Refuse conflicting options that defeat this guarantee. [SQLite open modes](https://sqlite.org/uri.html#coreqp), [SQLAlchemy URI connections](https://docs.sqlalchemy.org/en/20/dialects/sqlite.html#uri-connections) (checked 2026-12-15).

A mid-run failure or timeout may leave committed chunks. Report unknown count, keep serving and attempt only the next scheduled slot. No retry, alternate URI, table creation or compensating deletion.

### Settings

Set all seven `PI_CRON_AUDIT_*` settings only on `pi`, including standalone web starts and starts without the cron profile. Preserve absent versus explicitly blank inputs in Compose. Each service reads its own `PI_CRON_TASK_TIMEOUT` (positive seconds, default 3600). Ordinary toggles accept case-insensitive `1/true/yes` and `0/false/no`. Invalid ordinary settings warn and use documented defaults. Absent, zero or invalid authlog age disables that cron task.

- `ROTATE` defaults on only when absent. Explicit off ignores other audit inputs. Blank or invalid enablement or active retention disables rotation alone with the invalid-arguments refusal. No substituted destructive policy.
- Positive decimal `AGE` in days selects `--age` and ignores both watermarks. Otherwise absent age selects `-hw HIGHWATERMARK -lw LOWWATERMARK` (defaults 50000 and 25000, require 0 < low < high). Append `--chunksize` only for supplied positive decimal `CHUNKSIZE`. Blank active values are invalid. Age has no minimum survivor count.
- First daily slot strictly after startup at `HOUR` (0–23, default 2 UTC). Positive whole `INTERVAL` in minutes or with m/h/d suffix overrides hour, first due after one full interval. Warn on conflict. Blank or invalid active schedule warns and uses daily 02:00 UTC as required by the schedule contract. Apply §4 coalescing independently.

## 6. Logs and proposal evidence

Cron owns periodic tasks every minute, challenge cleanup hourly and the six 03:00 tasks below. Both conditional-access purges share one toggle. Flush the first line after cron readiness and the second only when web rotation starts. Keep the same task order and replace individual states or schedules as configured. Use `every:<N>m` for interval mode and `daily@HH:MMZ` for UTC hours.

```text
[pi-cron] start timezone=UTC periodic=enabled/every-minute challenge=enabled/hourly remembered-device=enabled/daily@03:00Z authcache=enabled/daily@03:00Z metrics=enabled/daily@03:00Z ip-block=enabled/daily@03:00Z user-lock=enabled/daily@03:00Z authlog=disabled/daily@03:00Z
[pi-cron] start timezone=UTC audit=enabled/daily@02:00Z
[pi-cron] start timezone=UTC audit=disabled
```

Fixed refusal lines and log templates (`<name>` and `<default>` are safe setting names and canonical defaults).

```text
[pi-cron] refused: configuration or required secret unavailable
[pi-cron] refused: another instance holds the scheduler role
[pi-cron] refused: cannot lock data directory
[pi-cron] refused: privacyIDEA schema missing
[pi-cron] refused: database unavailable
[pi-cron] refused: database readiness probe exceeded 30s
[pi-cron] refused: web bootstrap incomplete
[pi-cron] warning: invalid <name>; using <default>
[pi-cron] warning: PI_CRON_AUDIT_INTERVAL takes precedence over PI_CRON_AUDIT_HOUR
[pi-cron] audit refused: invalid rotation arguments
[pi-cron] audit refused: unsafe destination or engine options
[pi-cron] audit refused: another worker holds rotation
[pi-cron] audit refused: cannot lock rotation
[pi-cron] audit refused: scheduler start failed
[pi-cron] audit refused: audit schema missing
[pi-cron] audit refused: database unavailable
[pi-cron] task=<task> outcome=<ok|failed|timeout|nothing-to-rotate> rc=<code|na> duration_ms=<ms> rows_deleted=<count|unknown|na>
[pi-cron] warning: task=<task> exceeded timeout=<seconds>s
[pi-cron] stopping: task=<task> unfinished; waiting for completion
```

Assert startup order per worker. Flush a startup refusal first, then `[pi-cron] start timezone=UTC audit=disabled`. Explicit off emits only the disabled line. A non-SQL skip emits the disabled line followed by `[pi-cron] task=audit outcome=nothing-to-rotate rc=na duration_ms=0 rows_deleted=0`. Schedule warnings precede the enabled summary. Use defaults `2` for an invalid active hour and `02:00Z` for an invalid interval.

For web runs substitute `audit` for task. Launch and preflight failures report `failed rc=na`. Tests for both roles assert the signed child return code from §4. An externally killed child reports `outcome=failed rc=-9`. A scheduler timeout that kills the child emits the timeout warning then `outcome=timeout rc=-9`. Both leave the audit deletion count unknown. Assert 137 only on the forced container exit.

On success consume anchored deletion counts across the whole stream without retaining arbitrary output. For a launched command only a confirmed zero or below-threshold count yields `nothing-to-rotate`. Unrecognized output yields `unknown`. Non-audit counts use `na`. Never log raw values, exceptions or child output.

## Migration, rollback and evidence

Stop legacy cron before upgrading web. Move audit settings to web before first start, including explicit opt-outs. Review retention because web-only deployments now delete by default. Start cron separately. To roll back, disable web rotation and drain all web instances before restoring the previous image and Compose definitions. Keep legacy cron stopped or explicitly disable its audit task. Preserve volumes, keys and secrets. Old records and the empty lock are inert in this design. Deleted rows require backup restoration.

SMIT-92 probe comment `01a279b5-41dd-7400-befe-38b6ac0c3082` reports nine scratch-prototype observations against design `a728781` with Gunicorn 27.0.1 and privacyIDEA 3.14.1.

- One owner rotated 12 rows to 5. Competing workers and replicas refused rotation and served HTTP 200. A clean worker exit allowed a new worker to take over.
- TERM drained in 28 seconds within 120 seconds and exited 0. A one-second forced stop exited 137 after partial commits. After abrupt worker death the child held the lock beyond the five-second timeout and the replacement stayed disabled after release.
- The loaded override rotated 8 rows to 2 and left 12 main rows intact. Raw environment alone rotated the main database from 12 to 2. Writer, destination, setting refusals and log order matched §6. The minimal Flask context ran `rotate_audit`. Direct invocation on a missing SQLite path created an empty file and no table, motivating the non-creating opens above.
- Killing the child after committed chunks yielded `rc=-9` and `rows_deleted=unknown`. The next scheduled slot reduced 3,843 rows to 10 without an intervening retry.

At `08ba818` there are 17 tasks. Replace 1.6 with the web runner, remove parity work within 1.1/1.7/3.1 and add one Gunicorn hook task (18 total). Reopen affected tasks only. The new worker lifecycle and credential-bearing child boundary warrant Large review before Apply. Keep one change because moving deletion and removing the old path must ship together.
