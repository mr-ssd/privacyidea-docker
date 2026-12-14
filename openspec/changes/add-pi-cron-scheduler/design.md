# Scheduler design

## 1. Entrypoint and deployment

Use a branch in the existing entrypoint, before mount selection and hooks. Only the exact string `PI_CRON_MODE=true` selects cron. Unset, empty and every other value use the existing web path without a cron diagnostic. Split `configure_privacyidea.sh` at the render boundary so the scheduler reuses its secret resolution, key-path defaults, database URI assembly and template render inside its own container. Export `PRIVACYIDEA_CONFIGFILE` as the rendered `$PI_CFG_DIR/$PI_CFG_FILE` for the scheduler and every command, then `exec` the virtualenv scheduler under tini. A render or required-secret failure emits the configuration refusal below. The cron path skips hooks, mount copying, bootstrap, schema upgrades and canary installation.

Compose uses the same image, database settings and secret-file wiring as `pi`, with an opt-in `cron` profile and a two-minute stop grace period. Use `volumes_from: [pi]` in the shipped stack to reuse its existing data mount and keys, including an existing anonymous volume. Keep the healthy database dependency. Complete `pi` bootstrap before targeting `pi-cron` because the inherited-volume dependency only orders container startup. In custom deployments mount just the same data volume explicitly. [Compose service specification](https://compose-spec.github.io/compose-spec/05-services.html#volumes_from), [profiles](https://docs.docker.com/compose/how-tos/profiles/), [startup ordering](https://docs.docker.com/compose/how-tos/startup-order/) (checked 2026-12-14).

## 2. Single instance

Open `PI_DATA_DIR` itself read-only as a directory and hold a Linux `flock(LOCK_EX | LOCK_NB)` for the scheduler's lifetime. Contention exits 1 immediately, before any database check or task. An open or lock error also exits 1. Close the descriptor on exit and pass it to each running task so an abruptly killed scheduler cannot release the lock ahead of that task. The kernel releases it on the last close. There is no lock file, holder record, polling or stale-lock cleanup.

The guarantee covers containers on one Linux host sharing the same local directory inode, including a Docker local volume at `/data/privacyidea`, even with an external database. A read-only mount of that inode can participate for external databases. Different volumes on the same host, database-only sharing across hosts, and network filesystems are outside the guarantee. Instances using independent locks can both start, so deploy one scheduler total per shared database in those topologies. The guard coordinates this role's instances. Manual maintenance commands and external schedulers require operator coordination. P2 at `527b236` demonstrated duplicate successful periodic calls on one volume. [Linux flock](https://man7.org/linux/man-pages/man2/flock.2.html), [Python subprocess descriptor inheritance](https://docs.python.org/3.14/library/subprocess.html#popen-constructor) (checked 2026-12-14).

## 3. Readiness

After acquiring the lock, make one read-only readiness probe against the rendered URI. Use the installed SQLAlchemy inspector to require the core privacyIDEA tables `config`, `token` and `periodictask`. Open file-backed SQLite in read-only mode for inspection so a missing database is classified as missing schema without creating an empty file. A SQLite `unable to open database file` or missing-file error raised while opening that file is the schema-missing case, not a connection failure, so an empty volume reports `refused: privacyIDEA schema missing`; any other connection or inspection error is database unavailable. Cap the one probe at 30 seconds in a supervised child, allowing for cold imports while bounding an unresponsive driver. When the schema exists, require the web bootstrap marker unless `PI_SKIP_BOOTSTRAP=true` delegates setup to the operator. This prevents a start during the interval between table creation and key/admin setup. Each failure exits 1 before the start summary or any task. Start a new instance after the operator completes bootstrap or restores connectivity. P5 showed exit 1 and tracebacks from the installed maintenance commands for both failure modes. [SQLAlchemy reflection](https://docs.sqlalchemy.org/en/20/core/reflection.html#sqlalchemy.engine.reflection.Inspector.get_table_names), [SQLite file URI modes](https://www.sqlite.org/uri.html) (checked 2026-12-14).

## 4. Scheduling, timeout and stop

Use the proposal's task table and the installed console commands, with argument vectors and no shell. Run one child at a time. Compute the first UTC wall-clock slot strictly after readiness and the first interval slot one full interval after scheduler start, using a monotonic clock for intervals and elapsed time. Advance due slots independently of child completion and keep at most one pending occurrence per task, ordered by due time and then task-table order. A long child can delay subsequent dispatch, but the oldest due occurrence of each other task is retained without replaying every missed minute. A fresh process starts with an empty queue.

Run each task in its own process group via `Popen(start_new_session=True)`. On timeout, send SIGKILL to the group, reap the child, report timeout and dispatch the next due task. Descendants in that group are killed too. Detached descendants are outside the supported task contract. On SIGTERM, wake the idle loop and exit 0, or mark the active task as unfinished, stop dispatching, and wait for the active task's completion or its original timeout, then exit 0. If the Compose grace period expires first, Docker sends SIGKILL and the container's PID namespace is torn down. The flushed unfinished line plus the absence of a completion line and the SIGKILL exit status (137) identify that case without adding a second grace timer. P3 observed a timed-out direct child and a later tick. P4 observed successful completion during grace. Neither exercised the proposed process-group kill or grace expiry. [Python subprocess](https://docs.python.org/3.13/library/subprocess.html#subprocess.Popen), [tini signal forwarding](https://github.com/krallin/tini/tree/v0.19.0#process-group-killing), [Compose stop grace](https://docs.docker.com/reference/compose-file/services/#stop_grace_period), [Linux PID namespaces](https://man7.org/linux/man-pages/man7/pid_namespaces.7.html) (checked 2026-12-14).

## 5. Settings and audit rotation

Except for role selection, trim values and treat unset, empty and whitespace-only as absent. Use the proposal defaults for ordinary settings. Toggles accept `1/true/yes` and `0/false/no`, case-insensitively. Parse decimal integers with timeout and audit age/chunk size strictly positive, authlog age non-negative, and audit hour 0–23. Authlog age absent, zero or invalid disables authlog cleanup. A positive interval is whole minutes, with optional `m`, `h` or `d` suffix (case-insensitive). A valid interval wins over a supplied hour and emits the precedence warning. An invalid interval uses 02:00 UTC even if an hour was provided. Without an interval, use the valid hour or 02:00 UTC.

Invoke `pi-manage audit rotate` only when the effective audit writer is `sqlaudit` or `containeraudit` explicitly lists `sqlaudit` in `PI_AUDIT_CONTAINER_WRITE`. Otherwise report nothing to rotate and launch no command, even if a historical audit table exists. The upstream CLI can target an existing SQL table irrespective of the active module. Pass `--age N` when valid age is supplied, otherwise pass both `-hw H -lw L` with absent values defaulting to 50000/25000. Require `0 < L < H`. Append `--chunksize C` only for a supplied positive value. Reject explicitly invalid active retention or chunk arguments, including a bad watermark pair, for audit rotation alone. Disabling this deletion avoids silently switching the operator to a different retention policy. The summary marks that task disabled and other tasks proceed. Watermarks are ignored in age mode and arguments are unused when rotation is switched off. [privacyIDEA rotation CLI](https://privacyidea.readthedocs.io/en/latest/installation/system/pi-manage.html#rotating-the-audit-log), [v3.14.1 container audit writer](https://github.com/privacyidea/privacyidea/blob/v3.14.1/privacyidea/lib/auditmodules/containeraudit.py), [upstream runner](https://github.com/privacyidea/privacyidea/blob/master/deploy/docker/cron-runner.py) (checked 2026-12-14).

## 6. Logs and proposal evidence

Default start line, flushed after readiness. Keep the same task order and replace individual states or schedules as configured. Use `every:<N>m` for interval mode and `daily@HH:MMZ` for UTC hours.

```text
[pi-cron] start timezone=UTC periodic=enabled/every-minute challenge=enabled/hourly audit=enabled/daily@02:00Z remembered-device=enabled/daily@03:00Z authcache=enabled/daily@03:00Z metrics=enabled/daily@03:00Z ip-block=enabled/daily@03:00Z user-lock=enabled/daily@03:00Z authlog=disabled/daily@03:00Z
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
[pi-cron] task=<task> outcome=<ok|failed|timeout|nothing-to-rotate> rc=<code|na> duration_ms=<ms> rows_deleted=<count|unknown|na>
[pi-cron] warning: task=<task> exceeded timeout=<seconds>s
[pi-cron] stopping: task=<task> unfinished; waiting for completion
```

For a CLI launch error, use `failed` and `rc=na`. A nonzero exit, including a database failure after startup, is `failed` with that exit status. Each failed task ends the current occurrence. For successful rotation, extract only the count from the anchored `N entries deleted.` line, summing if multiple counts are reported. Below-watermark and recognized zero-row results are `nothing-to-rotate` with count 0, as is a skipped non-SQL writer. Other successful audit output yields count `unknown`. P6 observed 12 → 5 rows, the deletion count on a separate line, and successful below-watermark output without a deletion line. Periodic success was silent at `527b236`, so the probe asserts the scheduler's `task=periodic outcome=ok rc=0` line. Suppress raw scheduler-path render and child output and never echo input values. Allow at least 15 seconds after the first minute boundary for the cold invocation and assert that the first instance stays up after contention. P1/P2 remain open until the proposed startup and contention paths are observed.

## Rollback

Stop and remove only `pi-cron`, remove its Compose service/profile and unset `PI_CRON_MODE` from any standalone service before restoring the previous image if needed. Keep the web and database containers' data volumes and secrets. There is no scheduler schema or lock artifact to undo. Previously deleted audit rows require restoration from a backup.
