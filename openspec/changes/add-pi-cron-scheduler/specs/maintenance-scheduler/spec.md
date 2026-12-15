# maintenance-scheduler Specification

## Purpose

Defines the maintenance scheduler role the image provides and the web-owned audit rotation: the tasks the scheduler runs on a UTC schedule, the audit rotation the web workers run, their settings and refusals, their single-owner guarantees, stop behaviour and log contract.

## ADDED Requirements

### Requirement: The image provides a maintenance scheduler role
The same published image SHALL provide a maintenance scheduler role, selected only by `PI_CRON_MODE=true`. Unset or any other value SHALL keep the web-server role unchanged. The scheduler role SHALL NOT serve HTTP, bootstrap the database, run a schema upgrade, install the canary or rotate the audit log, and SHALL ignore any legacy `.pi_cron_audit_settings` record.

#### Scenario: Scheduler role is selected
- **WHEN** `PI_CRON_MODE=true` and the container starts
- **THEN** the scheduler runs instead of the web server, its start line is written, and no HTTP port is served

#### Scenario: Web role is the default
- **WHEN** `PI_CRON_MODE` is unset or has any value other than `true`
- **THEN** the container starts the web server exactly as before this change and no maintenance task runs

#### Scenario: Scheduler role does not prepare the database
- **WHEN** the scheduler role starts
- **THEN** it creates no tables, keys or admin user, runs no schema upgrade, installs no encryption-key canary and does not mark the data directory as initialized

#### Scenario: Scheduler role does not rotate the audit log
- **WHEN** the scheduler role starts with audit settings present or an old `.pi_cron_audit_settings` file in the data directory
- **THEN** it reads no audit settings, runs no rotation command, infers no audit writer and leaves any old record untouched

### Requirement: Scheduled maintenance tasks run on a UTC schedule
The scheduler role SHALL run the eight documented tasks at fixed UTC schedules: periodic tasks every minute, challenge cleanup hourly, the remembered-device, authcache, metrics, IP-block and user-lock cleanups daily at 03:00, and authentication-log cleanup daily at 03:00 when enabled. The first slot SHALL be the next boundary after readiness.

#### Scenario: Periodic tasks run every minute
- **WHEN** a privacyIDEA periodic task targets the scheduler's node name (node `pi-cron` in the shipped stack) and the scheduler is ready
- **THEN** the periodic-task run is attempted once a minute, starting at the next minute boundary

#### Scenario: Challenge cleanup runs hourly
- **WHEN** the scheduler reaches the top of an hour
- **THEN** expired challenge rows are cleaned up once

#### Scenario: The daily cleanup group runs at 03:00
- **WHEN** the scheduler reaches 03:00 UTC
- **THEN** the remembered-device, authcache, metrics, IP-block and user-lock cleanups each run once, even when another task is due at the same instant

#### Scenario: Authentication-log retention is set
- **WHEN** `PI_CRON_AUTHLOG_AGE` is a positive number of days
- **THEN** authentication-log entries older than that many days are deleted at 03:00 UTC daily

#### Scenario: Schedules use UTC
- **WHEN** the host or container local time zone differs from UTC
- **THEN** the documented daily hours are still measured in UTC

#### Scenario: Overdue occurrences do not accumulate
- **WHEN** a running task delays the scheduler past several occurrences of another task
- **THEN** that task keeps at most one pending occurrence and every missed occurrence is not replayed

#### Scenario: No audit task is scheduled by the scheduler role
- **WHEN** the scheduler starts
- **THEN** its start line lists exactly the eight role tasks and no audit task

### Requirement: Maintenance tasks can be enabled or disabled
The periodic, challenge, remembered-device, authcache and metrics tasks SHALL each have their own boolean setting that defaults to enabled. The IP-block and user-lock purges SHALL share the single `PI_CRON_CONDITIONAL_ACCESS_PURGE` setting. A task whose setting is disabled SHALL NOT run. Authentication-log cleanup SHALL have no separate boolean and SHALL run only when `PI_CRON_AUTHLOG_AGE` is a positive number of days; unset or `0` SHALL keep the log forever.

#### Scenario: A disabled task never runs
- **WHEN** a task's setting is disabled
- **THEN** its scheduled time passes without the task running, and the other tasks still run

#### Scenario: The conditional-access purges share one setting
- **WHEN** `PI_CRON_CONDITIONAL_ACCESS_PURGE` is disabled
- **THEN** both the IP-block purge and the user-lock purge skip their 03:00 slot

#### Scenario: Authentication-log cleanup is off by default
- **WHEN** `PI_CRON_AUTHLOG_AGE` is unset or `0`
- **THEN** no authentication-log entry is deleted and the task is reported as disabled

#### Scenario: An invalid task toggle is reported
- **WHEN** a scheduler task toggle holds a value that is not a valid boolean
- **THEN** the documented default applies, the invalid value is reported, and the scheduler keeps running

### Requirement: A task that exceeds its timeout is stopped
The scheduler role SHALL limit each task to `PI_CRON_TASK_TIMEOUT` seconds (default 3600) in its own process group. A task that exceeds it SHALL be killed with its descendants, reported with the timeout warning and a timeout result, and the scheduler SHALL continue with the other schedules. A reaped task SHALL report the signed child return code, including `rc=-9` for SIGKILL.

#### Scenario: A hung task is stopped
- **WHEN** a running task exceeds the configured timeout
- **THEN** its process group is killed, the timeout warning names it, the result is `outcome=timeout`, and the next scheduled task still runs

#### Scenario: Default timeout
- **WHEN** `PI_CRON_TASK_TIMEOUT` is unset
- **THEN** a task is stopped after 3600 seconds

#### Scenario: Invalid timeout
- **WHEN** `PI_CRON_TASK_TIMEOUT` is not a positive integer
- **THEN** the default of 3600 seconds applies and the invalid value is reported

#### Scenario: A killed task reports the signed signal status
- **WHEN** a task child is killed by SIGKILL
- **THEN** its result line carries `rc=-9` and an unknown count where a count cannot be known

### Requirement: A stop lets a running task finish or ends it
On SIGTERM the scheduler role SHALL stop dispatching tasks, let a running task finish or reach its original timeout, then exit 0. A task still running when the container's stop grace period ends SHALL be killed with the container (exit 137) after the unfinished line is flushed, with no completion line.

#### Scenario: Stop while idle
- **WHEN** the scheduler receives SIGTERM while no task is running
- **THEN** it exits without waiting for the next scheduled task

#### Scenario: Stop during a task
- **WHEN** the scheduler receives SIGTERM while a task is running and the task finishes within the stop grace period
- **THEN** no new task starts, the running task completes, and the container exits 0

#### Scenario: A task outlives the grace period
- **WHEN** a running task has not finished when the container's stop grace period ends
- **THEN** the unfinished line is flushed, no completion is reported for it, and the container exits 137

### Requirement: At most one scheduler instance runs tasks against a shared data directory
The scheduler role SHALL guarantee that at most one instance executes a maintenance task against one shared local data directory at a time, with a non-inheritable lock held through child drain and reap and no orphan-survival guarantee. A second instance SHALL run no task, report that the role is held without identifying the holder, and not affect the running instance. After the holder stops, a new instance SHALL run tasks.

#### Scenario: A second instance is refused
- **WHEN** a second scheduler starts against a data directory that a running scheduler already holds
- **THEN** the second instance runs no task, reports that the role is held, identifies no holder, and exits 1 before any readiness check or start line

#### Scenario: The running instance is unaffected
- **WHEN** a second instance is refused
- **THEN** the first instance keeps running its schedule without an interruption or a duplicated task

#### Scenario: Takeover after the holder stops
- **WHEN** the instance holding the role has stopped and a new instance starts
- **THEN** the new instance runs tasks on its schedule

#### Scenario: Topology outside the shared local directory
- **WHEN** two scheduler instances share only an external database across hosts, or a network filesystem
- **THEN** the lock is not shared, the documented one-scheduler-per-database rule applies, and the README states it

### Requirement: The scheduler runs no task before the database is ready
Before running any task the scheduler role SHALL make one read-only check that the privacyIDEA core tables `config`, `token` and `periodictask` exist, the database is reachable, and the web bootstrap is complete unless `PI_SKIP_BOOTSTRAP=true`. When a check fails it SHALL run no task and report which condition failed: missing schema, unavailable database, or incomplete web bootstrap.

#### Scenario: Empty volume has no schema
- **WHEN** the scheduler starts against a data directory with no database file
- **THEN** it reports that the privacyIDEA schema is missing and runs no task

#### Scenario: Existing database without privacyIDEA tables
- **WHEN** the database exists but holds none of the core privacyIDEA tables
- **THEN** it reports that the privacyIDEA schema is missing and runs no task

#### Scenario: Unreachable database
- **WHEN** the configured database cannot be reached or the probe exceeds 30 seconds
- **THEN** it reports that the database is unavailable or the probe exceeded its bound, and runs no task

#### Scenario: Web bootstrap is incomplete
- **WHEN** the schema exists but the web role's bootstrap marker is absent and `PI_SKIP_BOOTSTRAP` is not true
- **THEN** it reports that the web bootstrap is incomplete and runs no task

#### Scenario: Skipped bootstrap delegates setup
- **WHEN** the schema exists, the marker is absent and `PI_SKIP_BOOTSTRAP=true`
- **THEN** the scheduler proceeds and runs tasks

### Requirement: Audit rotation runs in the web role by default
The web role SHALL run audit rotation on every start where rotation is enabled, including deployments that never start the scheduler role. It SHALL start only after the web gate — hooks, configuration render, bootstrap or explicit skip, schema upgrade and the encryption-key canary — and SHALL run daily at 02:00 UTC by default from one owning Gunicorn worker.

#### Scenario: Rotation is on by default
- **WHEN** the web role starts and `PI_CRON_AUDIT_ROTATE` is absent
- **THEN** the web role reports an enabled rotation schedule and runs a rotation at its first due slot

#### Scenario: A failed web gate starts no rotation
- **WHEN** a hook, the configuration render, bootstrap, the schema upgrade or the canary gate refuses startup
- **THEN** no rotation timer starts and no rotation runs

#### Scenario: Both HTTP and TLS paths serve while rotation is owned
- **WHEN** the web role owns rotation over HTTP or over TLS
- **THEN** gunicorn is still the process the entrypoint execs directly, serves requests, and the rotation timer runs inside one worker

#### Scenario: A web-only deployment rotates
- **WHEN** the web role runs without the scheduler profile
- **THEN** audit rotation still runs on its schedule

### Requirement: Audit rotation settings live on the web role and refuse invalid active inputs
The seven `PI_CRON_AUDIT_*` settings SHALL be read by the web role only. `ROTATE` SHALL default on only when absent, and an explicit off switch SHALL ignore the retention inputs. A supplied invalid or blank enablement, active age, watermark or chunk size SHALL disable rotation alone with the audit refusal and never substitute a default retention.

#### Scenario: Explicit off switch
- **WHEN** `PI_CRON_AUDIT_ROTATE` is a valid off value and retention inputs are also set
- **THEN** rotation is disabled, the retention inputs are unused, and no refusal is logged

#### Scenario: Blank or invalid enablement
- **WHEN** `PI_CRON_AUDIT_ROTATE` is blank or not a valid boolean
- **THEN** rotation alone is disabled with the invalid-rotation-arguments refusal and the other server behaviour continues

#### Scenario: Blank or malformed active retention
- **WHEN** an active age, watermark or chunk size is blank, malformed, non-positive, or the low watermark is not below the high watermark
- **THEN** rotation alone is disabled with the invalid-rotation-arguments refusal and no rows are deleted

#### Scenario: Watermark retention
- **WHEN** retention is active with no age and the audit table exceeds the high watermark
- **THEN** the oldest rows are deleted down to the low watermark and the number deleted is reported

#### Scenario: Age retention deletes every older row
- **WHEN** a positive `PI_CRON_AUDIT_AGE` in days is set
- **THEN** every audit row older than that cutoff is deleted, no minimum survivor count applies, and the watermarks are not used

#### Scenario: Chunk size limits only the batch
- **WHEN** a positive `PI_CRON_AUDIT_CHUNKSIZE` is set
- **THEN** deletion proceeds in chunks of that size and the configured retention still decides the rows removed

#### Scenario: Table at or below the watermark
- **WHEN** the audit table holds no more rows than the high watermark and no age is configured
- **THEN** no row is deleted and the run is reported as having nothing to rotate

### Requirement: Audit rotation schedule is configurable by hour or interval
Audit rotation SHALL run daily at `PI_CRON_AUDIT_HOUR` (0 to 23, default 2 UTC). A positive `PI_CRON_AUDIT_INTERVAL` in whole minutes or with an `m`, `h` or `d` suffix SHALL take precedence and run first one full interval after start, with a conflict warning. A blank or invalid active schedule SHALL warn and use daily 02:00 UTC.

#### Scenario: Interval takes precedence over the hour
- **WHEN** both `PI_CRON_AUDIT_INTERVAL` and `PI_CRON_AUDIT_HOUR` are set
- **THEN** the rotation runs once per interval, the hour is ignored, the conflict is warned, and the first run is one full interval after start

#### Scenario: Hour zero is valid
- **WHEN** `PI_CRON_AUDIT_HOUR` is `0`
- **THEN** rotation is daily at 00:00 UTC with no warning

#### Scenario: Invalid hour
- **WHEN** `PI_CRON_AUDIT_HOUR` is outside 0 to 23 or is not an integer
- **THEN** a warning is logged and the default hour 2 applies

#### Scenario: Blank or invalid interval
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is blank or not a positive duration
- **THEN** a warning is logged and the daily 02:00 UTC schedule applies even if an hour was provided

### Requirement: Only accepted audit writers rotate
Rotation SHALL run only when the loaded configuration names the exact SQL audit module `privacyidea.lib.auditmodules.sqlaudit`, or the exact container module `privacyidea.lib.auditmodules.containeraudit` with that exact SQL module as a nonblank member of a typed writer list. Missing, malformed, ambiguous or non-SQL writers SHALL disable rotation and report one nothing-to-rotate result with zero deletions and no child, even with historical audit rows.

#### Scenario: Exact SQL writer
- **WHEN** the loaded audit module is the exact SQL module
- **THEN** rotation is enabled

#### Scenario: Container writer listing the SQL module
- **WHEN** the loaded audit module is the exact container module and its writer list is a well-formed list of nonblank names containing the exact SQL module
- **THEN** rotation is enabled

#### Scenario: Container writer omitting the SQL module
- **WHEN** the container writer list omits the SQL module, contains a malformed entry, or is not a list
- **THEN** rotation is disabled and one nothing-to-rotate result with `rows_deleted=0` is reported with no child launched

#### Scenario: Non-SQL writer with historical rows
- **WHEN** the loaded audit module is a non-SQL writer and the database still holds audit rows
- **THEN** rotation is disabled, one nothing-to-rotate result with `rows_deleted=0` is reported, and no rows are deleted

#### Scenario: Missing writer evidence
- **WHEN** the loaded configuration names no recognizable audit module
- **THEN** rotation is disabled and no rotation child runs

### Requirement: Audit rotation uses only the loaded effective configuration
The owning worker SHALL freeze the writer, effective audit URI and engine options from its loaded configuration and SHALL never evaluate a second configuration file for deletion. Only an absent `PI_AUDIT_SQL_URI` selects `SQLALCHEMY_DATABASE_URI` and only an absent `PI_AUDIT_SQL_OPTIONS` selects `SQLALCHEMY_ENGINE_OPTIONS`; overrides are effective-config-only.

#### Scenario: Loaded destination override
- **WHEN** the loaded configuration sets `PI_AUDIT_SQL_URI` to a distinct database
- **THEN** rotation deletes only in that destination and the main database is unchanged

#### Scenario: Raw environment alone does not select a destination
- **WHEN** `PI_AUDIT_SQL_URI` is set only as a raw environment variable and absent from the loaded configuration
- **THEN** rotation treats the main database as the destination and the README states that the override is effective-config-only

#### Scenario: Key presence selects the fallback
- **WHEN** `PI_AUDIT_SQL_URI` or `PI_AUDIT_SQL_OPTIONS` is absent from the loaded configuration
- **THEN** the corresponding `SQLALCHEMY_*` setting is used, and a present but empty or null value is rejected instead of falling back

#### Scenario: Unsafe destination is refused
- **WHEN** the effective destination is empty or ambiguous, a relative or in-memory SQLite URL, or a SQLite file that does not exist
- **THEN** rotation is disabled with the unsafe-destination refusal and no child connects

#### Scenario: Engine options must round-trip as JSON
- **WHEN** the effective audit options are null, not a mapping, or cannot round-trip losslessly as plain JSON
- **THEN** rotation is disabled with the unsafe-destination refusal and no child connects

#### Scenario: Validated values reach the child privately
- **WHEN** the destination and options are valid
- **THEN** only those validated values and the writer reach the rotation child through private stdin, never as command arguments, environment credentials or a disk record

### Requirement: One web worker owns audit rotation
At most one worker across web replicas sharing a local data directory SHALL own rotation, guarded by a non-blocking exclusive lock on the regular `PI_DATA_DIR/.pi_audit_rotation.lock` file created with mode 0600, never truncated, replaced or unlinked. A losing worker or replica SHALL serve HTTP with rotation refused and no automatic promotion.

#### Scenario: A second worker in one container is refused
- **WHEN** a container runs more than one Gunicorn worker
- **THEN** one worker runs the rotation timer, each other worker logs that another worker holds rotation followed by the disabled summary, all workers serve HTTP, and the losing worker runs no rotation

#### Scenario: A second web replica is refused
- **WHEN** a second web container shares the local data directory and the first owns rotation
- **THEN** the second serves HTTP with rotation refused and its disabled summary, and no row is deleted by it

#### Scenario: The lock file is stable and private
- **WHEN** rotation takes ownership
- **THEN** the lock is a regular, empty, mode-0600 `.pi_audit_rotation.lock` that is never replaced or unlinked across runs

#### Scenario: A clean worker exit allows takeover
- **WHEN** the owning worker exits cleanly and a new worker starts
- **THEN** the new worker acquires the same lock file and runs its first scheduled rotation

#### Scenario: No automatic promotion while a container keeps running
- **WHEN** a worker was refused and the lock later becomes free without a new worker starting
- **THEN** the refused worker stays disabled and runs no rotation until the intended replica is restarted

#### Scenario: Read-only data directory
- **WHEN** the data directory is read-only
- **THEN** rotation runs only if a readable pre-existing lock file is present; otherwise it is disabled locally

### Requirement: Rotation never creates schema or opens a target unsafely
Before the rotation child connects, the worker SHALL validate the destination and inspect the target for `pidea_audit` with a non-creating connection. For SQLite, inspection SHALL use URI mode `ro` and rotation `rw` with `uri=true`, both requiring an existing file. A missing table, missing file or conflicting open option SHALL refuse the occurrence and create nothing.

#### Scenario: Missing audit table
- **WHEN** the target database exists but has no `pidea_audit` table
- **THEN** the occurrence is refused with the audit-schema-missing refusal and no table is created

#### Scenario: A missing SQLite file is never created
- **WHEN** the effective SQLite path does not exist
- **THEN** it is refused before any connection and no empty database file is created

#### Scenario: SQLite files are opened read-only for inspection and read-write for rotation
- **WHEN** the destination is a valid SQLite file
- **THEN** inspection opens it in `ro` mode and rotation in `rw` mode with `uri=true`, and a conflicting option that defeats either guarantee is refused

#### Scenario: Unreachable database
- **WHEN** the target database cannot be reached
- **THEN** the occurrence is refused with the database-unavailable refusal and the web role keeps serving

#### Scenario: Skipped bootstrap uses the same gate
- **WHEN** `PI_SKIP_BOOTSTRAP=true`
- **THEN** rotation still requires the web gate and an existing audit schema, without requiring the bootstrap marker

### Requirement: A failed or timed-out rotation reports an unknown count
A rotation that fails or is killed after committed chunks may leave those chunks; it SHALL report the signed child return code and `rows_deleted=unknown`, keep the web role serving, and make no retry, alternate URI, table creation or compensating deletion. Only the next scheduled slot runs.

#### Scenario: Child killed mid-run
- **WHEN** the rotation child is killed by SIGKILL after committing chunks
- **THEN** the result line reports `outcome=failed rc=-9 rows_deleted=unknown`, the web role keeps serving, and the next scheduled slot runs a fresh rotation

#### Scenario: Scheduler timeout kills the rotation child
- **WHEN** the rotation exceeds its task timeout
- **THEN** the timeout warning is logged before a result with `outcome=timeout rc=-9` and `rows_deleted=unknown`, and the next scheduled slot still runs

#### Scenario: Next scheduled slot reports the real count
- **WHEN** the next scheduled slot completes normally after a failed run
- **THEN** it reports the rows it deleted without an intervening retry

### Requirement: A stop drains the rotation worker
On SIGTERM the owning worker SHALL stop dispatching, flush the unfinished line when a rotation is active, wait for completion or its original timeout, join its timer and release the lock; the `pi` service SHALL allow two minutes for this drain. If the grace period expires first the container is killed with exit 137.

#### Scenario: Rotation finishes inside the grace period
- **WHEN** the container receives SIGTERM while a rotation is running and it finishes within two minutes
- **THEN** the unfinished line is followed by the completion result, the worker exits 0, and the lock is free afterwards

#### Scenario: Forced stop
- **WHEN** the container is stopped with a grace period shorter than the running rotation
- **THEN** the unfinished line is flushed, no completion line follows, the container exits 137, and the lock is free after the container stops

#### Scenario: Worker exit releases the lock
- **WHEN** a worker exits
- **THEN** its exit hook runs in that same worker process, joins the timer and releases the rotation lock

#### Scenario: An abruptly killed owner strands the lock
- **WHEN** the owning worker dies abruptly while its rotation child is running
- **THEN** the surviving child keeps the lock until it exits, a replacement worker is refused and stays disabled, and the operator stops that container before replacement

### Requirement: Both roles report on a fixed log contract without secrets
The scheduler role SHALL write its one-line start summary after readiness; the web role SHALL write one audit start line (`audit=enabled/...` or `audit=disabled`). A startup refusal SHALL be flushed before the disabled summary. Per-run lines SHALL name the task, outcome, return code, duration and rows deleted; no raw value, exception, child output, secret, key, password or database URI SHALL be logged.

#### Scenario: Scheduler start line lists its eight tasks
- **WHEN** the scheduler role is ready
- **THEN** one line lists the time zone and the eight scheduler tasks with state and schedule, and contains no audit task

#### Scenario: Web audit start lines
- **WHEN** the web role starts its rotation timer enabled or disabled
- **THEN** it writes one `[pi-cron] start timezone=UTC audit=...` line with the effective schedule, or `audit=disabled`

#### Scenario: Refusal precedes the disabled summary
- **WHEN** rotation startup is refused
- **THEN** the refusal line is flushed first, followed by the disabled start line

#### Scenario: Non-SQL writer skip order
- **WHEN** the writer is not accepted
- **THEN** the disabled start line is followed by one `task=audit outcome=nothing-to-rotate rc=na duration_ms=0 rows_deleted=0` line

#### Scenario: Task run line
- **WHEN** a scheduled task runs
- **THEN** one line names it with outcome, signed return code where one exists, duration and rows deleted where a count is known

#### Scenario: No secret in the output
- **WHEN** either role reports a start, refusal or task run
- **THEN** no secret value, encryption key, password, database URI, raw setting value, exception or child output appears in the output
