# maintenance-scheduler Specification

## Purpose

Defines the maintenance scheduler role the image provides and the web-owned audit rotation restricted to the verified file-backed SQLite path: the tasks the scheduler runs on a UTC schedule, the audit rotation the web workers run and the external audit destinations they refuse, their settings and refusals, their single-owner guarantees, stop behaviour and log contract.

## Requirements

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
- **WHEN** `PI_CRON_TASK_TIMEOUT` is not a positive integer or cannot be represented as a bounded monotonic and kernel deadline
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

#### Scenario: SQLite readiness follows the maintenance app's URL resolution
- **WHEN** the rendered database URI is file-backed SQLite, including a relative path, a literal-percent filename or a native `file:` URI
- **THEN** the probe resolves relative paths against the app instance directory, preserves plain-path versus native-file semantics, escapes ordinary paths exactly once, preserves query options, refuses native in-memory targets before converting them to file-backed read-only opens, and refuses ambiguous or failed conversions as database unavailable rather than connecting to another file

### Requirement: Audit rotation runs in the web role by default
The web role SHALL run audit rotation on every start where rotation is enabled and the loaded effective audit destination is an existing file-backed SQLite file, including deployments that never start the scheduler role. It SHALL start only after the web gate — hooks, configuration render, bootstrap or explicit skip, schema upgrade and the encryption-key canary — and SHALL run daily at 02:00 UTC by default from one owning Gunicorn worker.

#### Scenario: Rotation is on by default
- **WHEN** the web role starts with an existing file-backed SQLite audit destination and `PI_CRON_AUDIT_ROTATE` is absent
- **THEN** the web role reports an enabled rotation schedule and runs a rotation at its first due slot

#### Scenario: A failed web gate starts no rotation
- **WHEN** a hook, the configuration render, bootstrap, the schema upgrade or the canary gate refuses startup
- **THEN** no rotation timer starts and no rotation runs

#### Scenario: Both HTTP and TLS paths serve while rotation is owned
- **WHEN** the web role owns rotation over HTTP or over TLS
- **THEN** gunicorn is still the process the entrypoint execs directly, serves requests, and the rotation timer runs inside one worker

#### Scenario: A web-only deployment rotates
- **WHEN** the web role runs without the scheduler profile and its audit destination is an existing file-backed SQLite file
- **THEN** audit rotation still runs on its schedule

#### Scenario: An external audit destination gets no rotation
- **WHEN** the loaded effective audit destination is external (non-SQLite), including the shipped MariaDB stack with no override
- **THEN** rotation is disabled before any lock or timer and no audit rows are deleted

### Requirement: Audit rotation is limited to file-backed SQLite
Audit rotation SHALL delete rows only when the loaded effective audit destination is an existing file-backed SQLite pysqlite file. Every external (non-SQLite) audit destination SHALL be refused before the lock is taken or a timer starts, regardless of the main database vendor, and the main database SHALL never be substituted for a refused override.

#### Scenario: Shipped MariaDB stack refuses rotation
- **WHEN** the web role starts with the shipped MariaDB database and no audit override
- **THEN** each eligible worker logs `[pi-cron] audit refused: unsafe destination or engine options` followed by `[pi-cron] start timezone=UTC audit=disabled`, with no `audit=enabled` line, no `task=audit outcome=` line, no `.pi_audit_rotation.lock`, no rotation child, HTTP 200, and 12 seeded audit rows unchanged

#### Scenario: Distinct external audit override is refused
- **WHEN** the main database is SQLite and the loaded `PI_AUDIT_SQL_URI` is a MariaDB or PostgreSQL audit database
- **THEN** each eligible worker logs the same refusal pair, no lock file or child is created, both the main audit rows and the external audit rows remain unchanged, and the main database is never substituted as the destination

#### Scenario: File-backed SQLite override with an external main database rotates
- **WHEN** the main database is MariaDB, MySQL or PostgreSQL and the loaded `PI_AUDIT_SQL_URI` is an existing file-backed SQLite file at high 10 / low 5 with 12 seeded rows
- **THEN** the enabled start line is written, the rotation reports `task=audit outcome=ok rc=0 ... rows_deleted=7`, the SQLite destination falls 12 → 5, the external main audit table is untouched, and HTTP stays 200

#### Scenario: SQLite default destination rotates
- **WHEN** the main database is the default file-backed SQLite file at high 10 / low 5 with 12 seeded rows
- **THEN** the enabled start line is written and the rotation reports `task=audit outcome=ok rc=0 ... rows_deleted=7`, taking the table 12 → 5

#### Scenario: External refusal emits only the startup pair
- **WHEN** an external audit destination is refused
- **THEN** only the two startup lines are emitted, in order, with no `[pi-cron] task=audit outcome=nothing-to-rotate ...` skip line, no lock file, no timer and no rotation child

#### Scenario: Refusal multiplicity is one pair per eligible worker
- **WHEN** a container runs several eligible Gunicorn workers and an external destination is refused
- **THEN** each eligible worker emits the refusal pair once, so the lines repeat once per worker and not once per container; tests fix the worker count for deterministic assertions and add a multi-worker case asserting one pair per eligible worker

#### Scenario: Unsafe or missing SQLite target is refused before the lock
- **WHEN** the file-backed SQLite destination is missing, relative or in memory
- **THEN** the refusal pair is emitted, no file is created, the main rows stay unchanged, and no lock file or child exists

### Requirement: Audit rotation settings live on the web role and refuse invalid active inputs
The seven `PI_CRON_AUDIT_*` settings SHALL be read by the web role only, checking presence before trimming: only an absent `ROTATE` defaults on, an explicit off switch bypasses the retention inputs, a positive age bypasses the watermarks, and supplied blank or invalid enablement or active retention disables rotation alone with the audit refusal and no default retention.

#### Scenario: Absent enablement defaults on
- **WHEN** `PI_CRON_AUDIT_ROTATE` is absent from the environment and no retention input is invalid
- **THEN** rotation is enabled at its documented defaults

#### Scenario: Explicit off switch
- **WHEN** `PI_CRON_AUDIT_ROTATE` is a valid off value and retention inputs are also set or invalid
- **THEN** rotation is disabled, the retention inputs are unused, and no refusal is logged

#### Scenario: Blank or invalid enablement
- **WHEN** `PI_CRON_AUDIT_ROTATE` is supplied but empty, whitespace-only, or not a valid boolean
- **THEN** rotation alone is disabled with the invalid-rotation-arguments refusal and the other server behaviour continues

#### Scenario: Blank or malformed active retention
- **WHEN** an active age, watermark or chunk size is supplied empty or whitespace-only, malformed, non-positive, or the low watermark is not below the high watermark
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
Audit rotation SHALL run daily at `PI_CRON_AUDIT_HOUR` (0–23, default 2 UTC). Valid `PI_CRON_AUDIT_INTERVAL` values (positive whole minutes or `s`/`m`/`h`/`d`) SHALL override the hour, warn on conflict and first run one full interval after scheduler startup. An invalid interval SHALL warn and select daily 02:00 UTC. Rotation SHALL run only after startup checks pass. Start lines SHALL show whole minutes as `every:<minutes>m` and others as `every:<seconds>s`. Intervals under 60 seconds SHALL warn.

#### Scenario: Interval takes precedence over the hour
- **WHEN** both `PI_CRON_AUDIT_HOUR` and a valid positive `PI_CRON_AUDIT_INTERVAL` are set and the worker passes all startup checks (accepted destination, accepted writer, rotation lock won)
- **THEN** the rotation runs once per interval, the hour is ignored, the conflict is warned, and the first run is one full interval after start

#### Scenario: Hour zero is valid
- **WHEN** `PI_CRON_AUDIT_HOUR` is `0`
- **THEN** rotation is daily at 00:00 UTC with no warning

#### Scenario: Invalid hour
- **WHEN** `PI_CRON_AUDIT_HOUR` is supplied empty, whitespace-only, outside 0 to 23, or not an integer
- **THEN** a warning is logged and the default hour 2 applies without disabling rotation

#### Scenario: Blank or invalid interval
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is supplied empty or whitespace-only, or is not a positive duration
- **THEN** a warning is logged and the daily 02:00 UTC schedule applies even if an hour was provided, without disabling rotation

#### Scenario: Seconds suffix is accepted
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is `5s` and the worker passes all startup checks (accepted destination, accepted writer, rotation lock won)
- **THEN** rotation runs every five seconds on the monotonic clock, the start line reports `audit=enabled/every:5s`, and the first run is one full interval after start

#### Scenario: Bare and minute-suffix intervals remain minutes
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is a bare whole number or carries an `m` suffix and the worker passes all startup checks
- **THEN** the value is whole minutes as before and the start line reports `every:<minutes>m` (for example `5` and `5m` both report `every:5m`)

#### Scenario: Non-whole-minute seconds interval reports seconds
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is a positive whole number of seconds not divisible by 60, such as `90s`, and the worker passes all startup checks
- **THEN** the start line reports `every:<seconds>s` rather than a fractional minute value

#### Scenario: Sub-minute interval warns
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is a positive interval shorter than 60 seconds and the worker passes all startup checks
- **THEN** rotation is enabled at that interval and a startup warning tells the operator that production use requires at least one minute, without echoing the raw setting value

#### Scenario: One-minute interval does not warn
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is `1m` or `60s` and the worker passes all startup checks
- **THEN** the interval is one minute, the start line reports `every:1m`, and no sub-minute warning is logged

#### Scenario: Out-of-range or malformed seconds interval falls back
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is zero, fractional, malformed, or beyond the ten-year ceiling, including with `PI_CRON_AUDIT_HOUR=7`
- **THEN** a warning is logged and the daily 02:00 UTC schedule applies (not hour 7), without disabling rotation

#### Scenario: A valid interval does not bypass startup checks
- **WHEN** a valid short `PI_CRON_AUDIT_INTERVAL` such as `5s` is set with a refused destination, a refused writer, or a worker that loses the rotation lock
- **THEN** the existing refusal and disabled lines are emitted, no timer or rotation child runs for the refused or losing worker, and the interval does not enable rotation

#### Scenario: Daily slots follow the UTC wall clock
- **WHEN** the UTC wall clock moves forward or backward while the rotation timer waits for a daily slot
- **THEN** the daily slot is recomputed from the UTC wall clock, at most one pending occurrence runs, and interval mode and elapsed time stay on the monotonic clock

### Requirement: Only accepted audit writers rotate
Rotation SHALL run only when the loaded configuration names the exact SQL audit module `privacyidea.lib.auditmodules.sqlaudit`, or the exact container module `privacyidea.lib.auditmodules.containeraudit` with literal `True` in `PI_AUDIT_CONTAINER_WRITE_INPUT_VALID` and an independently valid loaded writer list containing that SQL module. Missing, false, mistyped or malformed evidence, or a non-SQL writer, SHALL disable rotation with the two fixed lines and no child.

#### Scenario: Exact SQL writer
- **WHEN** the loaded audit module is the exact SQL module
- **THEN** rotation is enabled

#### Scenario: Container writer listing the SQL module
- **WHEN** the loaded audit module is the exact container module, `PI_AUDIT_CONTAINER_WRITE_INPUT_VALID` is the literal Boolean `True`, and the validated normalized `PI_AUDIT_CONTAINER_WRITE` list contains the exact SQL module
- **THEN** rotation is enabled

#### Scenario: Container reader is excluded from rotation eligibility
- **WHEN** `PI_AUDIT_CONTAINER_READ` is present, absent or holds any value while the writer evidence is otherwise valid or invalid
- **THEN** the reader value neither grants nor revokes rotation eligibility and is not evidence for or against rotation

#### Scenario: Missing, false or mistyped validation flag
- **WHEN** the container module is loaded and `PI_AUDIT_CONTAINER_WRITE_INPUT_VALID` is missing, false, `1` or `"true"`, even when the normalized list retained the exact SQL module
- **THEN** rotation is disabled, no child launches, and `[pi-cron] start timezone=UTC audit=disabled` is followed in order by `[pi-cron] task=audit outcome=nothing-to-rotate rc=na duration_ms=0 rows_deleted=0`

#### Scenario: Container writer omitting the SQL module
- **WHEN** the validation Boolean is `True` and the loaded writer list is valid but omits the SQL module
- **THEN** rotation is disabled, no child launches, and the disabled start line is followed by the nothing-to-rotate line

#### Scenario: Malformed container writer input
- **WHEN** the validation Boolean is `False`, or the loaded writer value is a scalar string, a tuple, a list with a non-string or blank member, or a malformed module name, even alongside the exact SQL member
- **THEN** the refusal rests on the separate validation Boolean and loaded writer list, rotation is disabled, no child launches, and the disabled start line is followed by the nothing-to-rotate line

#### Scenario: Complete configuration override supplies the validation Boolean
- **WHEN** a complete configuration override supplies container writers
- **THEN** it must supply `PI_AUDIT_CONTAINER_WRITE_INPUT_VALID` computed from its original list before any filtering, and missing input, an empty list, a scalar, a tuple, a non-string or blank member or a malformed name fails closed

#### Scenario: Non-SQL writer with historical rows
- **WHEN** the loaded audit module is a non-SQL writer and the database still holds audit rows
- **THEN** rotation is disabled, one nothing-to-rotate result with `rows_deleted=0` is reported, and no rows are deleted

#### Scenario: Missing writer evidence
- **WHEN** the loaded configuration names no recognizable audit module
- **THEN** rotation is disabled and no rotation child runs

### Requirement: Audit rotation uses only the loaded effective configuration
The owning worker SHALL freeze the writer, effective audit URI and engine options from its loaded configuration and SHALL never evaluate a second configuration file for deletion. Only an absent `PI_AUDIT_SQL_URI` selects `SQLALCHEMY_DATABASE_URI` and only an absent `PI_AUDIT_SQL_OPTIONS` selects `SQLALCHEMY_ENGINE_OPTIONS`; overrides are effective-config-only and only an existing file-backed SQLite destination is accepted.

#### Scenario: Loaded file-backed SQLite destination override
- **WHEN** the loaded configuration sets `PI_AUDIT_SQL_URI` to an existing file-backed SQLite file distinct from the main database
- **THEN** rotation deletes only in that destination and the main database is unchanged

#### Scenario: Raw environment alone does not select a destination
- **WHEN** `PI_AUDIT_SQL_URI` is set only as a raw environment variable and absent from the loaded configuration
- **THEN** the main database remains the effective destination, rotation runs only if that destination is an existing file-backed SQLite file and is refused otherwise, and the README states that the override is effective-config-only

#### Scenario: Key presence selects the fallback
- **WHEN** `PI_AUDIT_SQL_URI` or `PI_AUDIT_SQL_OPTIONS` is absent from the loaded configuration
- **THEN** the corresponding `SQLALCHEMY_*` setting is used; a present empty or null `PI_AUDIT_SQL_URI` is rejected instead of falling back, a null or non-mapping `PI_AUDIT_SQL_OPTIONS` is rejected, and an explicit empty mapping is accepted without selecting the fallback

#### Scenario: Unsafe destination is refused
- **WHEN** the effective destination is empty or ambiguous, a relative or in-memory SQLite URL, a SQLite file that does not exist, or any external (non-SQLite) audit destination
- **THEN** rotation is disabled before any lock or timer with the unsafe-destination refusal and no child connects

#### Scenario: Engine options must round-trip as JSON
- **WHEN** the effective audit options are null, not a mapping, or cannot round-trip losslessly as plain JSON
- **THEN** rotation is disabled with the unsafe-destination refusal and no child connects

#### Scenario: Validated values reach the child privately
- **WHEN** the destination and options are valid
- **THEN** only those validated values, the writer and the retention reach the rotation child through bounded private stdin, never as command arguments, inherited environment credentials or a disk record

#### Scenario: Literal-percent and decoded SQLite names stay distinct
- **WHEN** the destination directory holds both a literal-percent file such as `a%20b.db` and a decoded file `a b.db`
- **THEN** ordinary paths and native file URIs are distinguished, a URI-mode value without an exact lowercase `file:` prefix or containing raw TAB/CR/LF is refused before parsing or connection, the writer's exact target is preserved through both conversions or the destination is refused as ambiguous, and only the intended file can change

#### Scenario: Native file URI destination
- **WHEN** the loaded `PI_AUDIT_SQL_URI` is a native SQLite file URI
- **THEN** the exact target it names is preserved for both the read-only inspection and the read-write rotation, or the destination is refused if ambiguity cannot be excluded or a normalized scheme would target another file

### Requirement: Operators supply the loaded configuration for audit rotation
The generated configuration SHALL be re-rendered from the template on every web start, so the loaded configuration carrying `PI_AUDIT_SQL_URI` and `PI_AUDIT_SQL_OPTIONS` SHALL come from a modified bind-mounted template, a derived image, or `PRIVACYIDEA_CONFIGFILE`; editing the generated file SHALL be documented as overwritten.

#### Scenario: Modified template bind-mount
- **WHEN** an operator bind-mounts a modified `/opt/templates/pi-config.template` or uses a derived image that changes it
- **THEN** every web start renders the modified template and the audit destination override is in the loaded configuration

#### Scenario: Complete configuration through PRIVACYIDEA_CONFIGFILE
- **WHEN** `PRIVACYIDEA_CONFIGFILE` names a mounted complete configuration
- **THEN** the web role loads that file and reads the destination override from it

#### Scenario: Generated configuration is overwritten
- **WHEN** an operator edits `${PI_CFG_DIR}/${PI_CFG_FILE}` in a volume and restarts the web role
- **THEN** the next start regenerates the file from the template and the README states that such edits do not persist

#### Scenario: Template keeps the normalized import list, its validation Boolean and the reader binding
- **WHEN** the shipped template is rendered
- **THEN** `PI_AUDIT_CONTAINER_WRITE` is the normalized import list privacyIDEA loads (absent gives `None`; otherwise split on commas, trimmed, empty fields dropped, so a trailing comma leaves one importable writer), `PI_AUDIT_CONTAINER_WRITE_INPUT_VALID` is the Boolean computed from the raw input before any field is dropped, `PI_AUDIT_CONTAINER_READ = os.environ.get("PI_AUDIT_CONTAINER_READ")` is retained verbatim (absent gives `None`, no fabricated default) and excluded from rotation eligibility, the `PI_DATA_DIR`-derived key defaults are retained, and neither audit override key is rendered

#### Scenario: Trailing-comma input keeps ordinary audit writes working
- **WHEN** `PI_AUDIT_CONTAINER_WRITE` holds a trailing comma after the SQL writer and the SQL reader is configured
- **THEN** the normalized import list contains only the SQL writer so an ordinary web SQL audit write through the shipped template succeeds, while the validation Boolean is `False` so rotation is refused on the same input with the two fixed lines and historical rows survive a due slot

#### Scenario: Rendered template constructs the container audit backend
- **WHEN** the shipped template is rendered and the selected backend is instantiated with real modules on the installed privacyIDEA 3.14.1
- **THEN** direct SQL with both container bindings absent constructs, the container module with the SQL reader and a SQL, trailing-comma SQL or logger-only writer list constructs (the last two refusing rotation), a missing reader with valid SQL writers raises `AttributeError`, and missing writers raise `TypeError` first including when both container bindings are absent; the two failing cases are documented as expected negative controls

### Requirement: One web worker owns audit rotation
At most one worker across web replicas sharing a local data directory SHALL own rotation, guarded by a non-blocking exclusive lock on the regular `PI_DATA_DIR/.pi_audit_rotation.lock` file: opened without following links, blocking on special files or truncating, validated as regular, empty, owned by the runtime UID and mode 0600. A losing worker or replica SHALL serve HTTP with rotation refused and no automatic promotion.

#### Scenario: A second worker in one container is refused
- **WHEN** a container runs more than one Gunicorn worker
- **THEN** one worker runs the rotation timer, each other worker logs that another worker holds rotation followed by the disabled summary, all workers serve HTTP, and the losing worker runs no rotation

#### Scenario: A second web replica is refused
- **WHEN** a second web container shares the local data directory and the first owns rotation
- **THEN** the second serves HTTP with rotation refused and its disabled summary, and no row is deleted by it

#### Scenario: The lock file is stable and private
- **WHEN** rotation takes ownership
- **THEN** the lock is a regular, empty, mode-0600 file owned by the runtime UID that is never truncated, replaced or unlinked across runs

#### Scenario: Unsafe existing lock file is refused
- **WHEN** the lock path is a symlink, a FIFO or other special file, a non-empty file, a file with the wrong mode, or a file owned by another user
- **THEN** it is refused without repair, replacement or unlinking, rotation is disabled locally, and the web role keeps serving

#### Scenario: Lock descriptor held through the child
- **WHEN** a rotation child is running
- **THEN** the worker holds the same open file description through the child's reap and releases ownership only by closing it, never by an explicit unlock while a child may survive

#### Scenario: A clean worker exit allows takeover
- **WHEN** the owning worker exits cleanly and a new worker starts
- **THEN** the new worker acquires the same lock file and runs its first scheduled rotation

#### Scenario: No automatic promotion while a container keeps running
- **WHEN** a worker was refused and the lock later becomes free without a new worker starting
- **THEN** the refused worker stays disabled and runs no rotation until the intended replica is restarted

#### Scenario: Read-only data directory
- **WHEN** the data directory is read-only
- **THEN** rotation runs only if a readable pre-existing lock file is present that passes the descriptor validation; otherwise it is disabled locally

#### Scenario: Worker-exit hook outside the owning worker is a no-op
- **WHEN** `worker_exit` is invoked in another process, such as the Gunicorn arbiter's `kill_worker` path or a different worker PID
- **THEN** the hook raises no exception and releases no lock, controller state or descriptor it does not own

#### Scenario: Worker initialisation never crashes Gunicorn
- **WHEN** settings, writer, destination, lock or timer start fails in `post_worker_init`
- **THEN** every failure is caught, rotation is disabled locally, any acquired lock is released, and the worker keeps serving HTTP instead of exiting

### Requirement: Rotation never creates schema or opens a target unsafely
The worker SHALL validate the destination and options without database I/O. Inside the supervised rotation child, on its deadline before the Click command connects, a non-creating connection SHALL inspect the target for `pidea_audit`; for SQLite, inspection uses URI mode `ro` and rotation `rw` with `uri=true`, both requiring an existing file. A missing table, missing file, conflicting option or removal between preflight and rotation SHALL refuse the occurrence and create nothing.

#### Scenario: Missing audit table
- **WHEN** the target database exists but has no `pidea_audit` table
- **THEN** the occurrence is refused with the audit-schema-missing refusal and no table is created

#### Scenario: A missing SQLite file is never created
- **WHEN** the effective SQLite path does not exist
- **THEN** it is refused before any connection and no empty database file is created

#### Scenario: SQLite files are opened read-only for inspection and read-write for rotation
- **WHEN** the destination is a valid SQLite file
- **THEN** inspection opens it in `ro` mode and rotation in `rw` mode with `uri=true`, and a conflicting connect option that defeats either guarantee is refused

#### Scenario: File removed between preflight and rotation
- **WHEN** the SQLite file disappears after the non-creating inspection and before the read-write open
- **THEN** the rotation is refused and no file is created

#### Scenario: Unreachable database
- **WHEN** the target database cannot be reached
- **THEN** the occurrence is refused with the database-unavailable refusal and the web role keeps serving

#### Scenario: Blocking database connection is bounded and reaped
- **WHEN** a connection or inspection blocks inside the supervised child
- **THEN** the child is bound by the task timeout, fully reaped and reported as a failed occurrence, while worker start and HTTP serving are never stalled

#### Scenario: Skipped bootstrap uses the same gate
- **WHEN** `PI_SKIP_BOOTSTRAP=true`
- **THEN** rotation still requires the web gate and an existing audit schema, without requiring the bootstrap marker

### Requirement: A failed or timed-out rotation reports an unknown count
A rotation that fails, times out or is killed after committed chunks may leave those chunks; it SHALL report the signed child return code and `rows_deleted=unknown`, keep the web role serving, and make no retry, alternate URI, table creation or compensating deletion. Only the next scheduled slot runs. The rotation child SHALL carry an independent hard deadline from the remaining original timeout before any database access.

#### Scenario: Child killed mid-run
- **WHEN** the rotation child is killed by SIGKILL after committing chunks
- **THEN** the result line reports `outcome=failed rc=-9 rows_deleted=unknown`, the web role keeps serving, and the next scheduled slot runs a fresh rotation without an intervening retry

#### Scenario: Live-owner timeout kills the rotation child
- **WHEN** the owning worker's timer expires while the rotation child is running
- **THEN** the child's process group is terminated and reaped, the timeout warning is followed by a signed timeout result with `outcome=timeout rc=-9` and `rows_deleted=unknown` after any partial commits, HTTP serving continues, and no immediate catch-up or retry runs

#### Scenario: Owner dies during a long rotation
- **WHEN** the owning worker dies abruptly while a rotation child is running
- **THEN** the child retains the inherited lock, stops deleting at its independent hard deadline, the lock releases only when the child exits, and a refused replacement worker stays disabled until the intended replica is restarted

#### Scenario: Next scheduled slot reports the real count
- **WHEN** the next scheduled slot completes normally after a failed run
- **THEN** it reports the rows it deleted without an intervening retry

### Requirement: A stop drains the rotation worker
On SIGTERM the owning worker SHALL stop dispatching, flush the unfinished line when a rotation is active, wait for completion or its original timeout, join its timer and release the lock. The effective drain bound is Gunicorn's graceful timeout minus in-flight request drain, so the `pi` service SHALL set a stop grace strictly above Gunicorn's graceful timeout (120 seconds by default).

#### Scenario: Rotation finishes inside the drain
- **WHEN** the container receives SIGTERM while a rotation is running and it finishes within Gunicorn's graceful timeout
- **THEN** the unfinished line is followed by the completion result, the container exits 0, and the lock is free afterwards

#### Scenario: Rotation outlives Gunicorn's graceful timeout
- **WHEN** the rotation is still running when Gunicorn's graceful timeout expires
- **THEN** the arbiter SIGKILLs the worker at that limit, the container exits 0 with the unfinished line, no completion line and `rows_deleted=unknown`, and the lock is free afterwards

#### Scenario: Forced container stop
- **WHEN** the container is stopped with a grace shorter than Gunicorn's graceful timeout or killed directly
- **THEN** the unfinished line is flushed, no completion line follows, the container exits 137, and the lock is free after the container stops

#### Scenario: Worker exit releases the lock
- **WHEN** the owning worker exits
- **THEN** its exit hook runs in that same worker process, joins the timer and releases the rotation lock

#### Scenario: An abruptly killed owner leaves the child to its deadline
- **WHEN** the owning worker dies abruptly while its rotation child is running
- **THEN** the child keeps the lock and stops deleting by its independent deadline, releases the lock only on exit, a replacement worker is refused and stays disabled, the operator checks and stops the old container before replacement, and no stale-lock cleanup runs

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

#### Scenario: External destination refusal pair
- **WHEN** the effective audit destination is external and refused
- **THEN** each eligible worker writes `[pi-cron] audit refused: unsafe destination or engine options` followed by `[pi-cron] start timezone=UTC audit=disabled`, emits no `task=audit outcome=nothing-to-rotate` skip line, and creates no lock file or child

#### Scenario: Task run line
- **WHEN** a scheduled task runs
- **THEN** one line names it with outcome, signed return code where one exists, duration and rows deleted where a count is known

#### Scenario: No secret in the output
- **WHEN** either role reports a start, refusal or task run
- **THEN** no secret value, encryption key, password, database URI, raw setting value, exception or child output appears in the output

#### Scenario: Rotation child carries no credentials
- **WHEN** the rotation child is launched, succeeds, refuses, fails or times out
- **THEN** it runs the absolute virtualenv executable without a shell, with an explicit minimal non-secret environment and unrelated descriptors closed, with only the rotation lock passed through, and synthetic credential markers never appear in its argv, inherited environment or logs
