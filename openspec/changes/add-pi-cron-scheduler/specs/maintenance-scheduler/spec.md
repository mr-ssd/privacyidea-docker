# maintenance-scheduler Specification

## Purpose

Defines the maintenance scheduler role the image provides: the tasks it runs and when, the settings that tune them, the guarantees that keep a second instance and a hung task from corrupting data, and what audit rotation deletes.

## ADDED Requirements

### Requirement: The image provides a maintenance scheduler role
The same published image SHALL provide a maintenance scheduler role, selected only by `PI_CRON_MODE=true`. Unset or any other value SHALL keep the web-server role unchanged. The scheduler role SHALL NOT serve HTTP and SHALL NOT bootstrap the database, run a schema upgrade or install the encryption-key canary.

#### Scenario: Scheduler role is selected
- **WHEN** `PI_CRON_MODE=true` and the container starts
- **THEN** the scheduler runs instead of the web server, its start line is written, and no HTTP port is served

#### Scenario: Web role is the default
- **WHEN** `PI_CRON_MODE` is unset or has any value other than `true`
- **THEN** the container starts the web server exactly as before this change and no maintenance task runs

#### Scenario: Scheduler role does not prepare the database
- **WHEN** the scheduler role starts
- **THEN** it creates no tables, keys or admin user, runs no schema upgrade, installs no encryption-key canary and does not mark the data directory as initialized

### Requirement: Scheduled maintenance tasks run on a UTC schedule
The scheduler role SHALL run the documented task set at fixed UTC schedules: periodic tasks every minute, challenge cleanup hourly, audit rotation daily at 02:00, and the remembered-device, authcache, metrics, IP-block and user-lock cleanups daily at 03:00. The first slot SHALL be the next boundary after readiness. It SHALL execute the periodic tasks that target its node name, and the shipped stack SHALL give the scheduler a stable node name an operator can select in the web UI.

#### Scenario: Periodic tasks run every minute
- **WHEN** a privacyIDEA periodic task targets the scheduler's node name (node `pi-cron` in the shipped stack) and the scheduler is ready
- **THEN** the periodic-task run is attempted once a minute, starting at the next minute boundary, and a task that really targets that node executes

#### Scenario: Challenge cleanup runs hourly
- **WHEN** the scheduler reaches the top of an hour
- **THEN** expired challenge rows are cleaned up once

#### Scenario: Audit rotation runs daily
- **WHEN** the scheduler reaches 02:00 UTC and no audit interval is configured
- **THEN** audit rotation runs once for that day, even when the every-minute periodic run is also due at that instant

#### Scenario: The daily cleanup group runs at 03:00
- **WHEN** the scheduler reaches 03:00 UTC
- **THEN** the remembered-device, authcache, metrics, IP-block and user-lock cleanups each run once, even when another task is due at the same instant

#### Scenario: Schedules use UTC
- **WHEN** the host or container local time zone differs from UTC
- **THEN** the documented daily hours are still measured in UTC

#### Scenario: Overdue occurrences do not accumulate
- **WHEN** a running task delays the scheduler past several occurrences of another task
- **THEN** that task keeps at most one pending occurrence and every missed occurrence is not replayed

### Requirement: Audit rotation deletes old audit records
Audit rotation SHALL be enabled by default and delete old rows from the database audit table, never rotate a log file. It SHALL delete down to the low watermark when the table exceeds the high watermark, or delete every row older than `PI_CRON_AUDIT_AGE` days when set, and SHALL report what it deleted. A chunk size SHALL limit only the batch size.

#### Scenario: Table exceeds the high watermark
- **WHEN** the audit table holds more rows than the configured high watermark and no age is configured
- **THEN** the oldest rows are deleted until the configured low watermark remains, and the number deleted is reported

#### Scenario: Age-based retention
- **WHEN** `PI_CRON_AUDIT_AGE` is set to a positive number of days
- **THEN** every audit row older than that cutoff is deleted, no minimum survivor count applies, and the watermarks are not used

#### Scenario: Table is below the watermark
- **WHEN** the audit table holds rows at or fewer than the high watermark and no age is configured
- **THEN** no audit row is deleted and the run is reported as having nothing to rotate

#### Scenario: Audit writer keeps no database rows
- **WHEN** the rendered effective audit writer is not the exact SQL module, or is the container module without that exact SQL module as a member of the rendered writer list
- **THEN** the rotation reports that there is nothing to rotate, launches no rotation command even when a historical audit table exists, and the scheduler continues

#### Scenario: Writer evidence is missing or ambiguous
- **WHEN** the container writer's membership cannot be read from the rendered configuration
- **THEN** the rotation launches no command and reports that there is nothing to rotate

#### Scenario: Invalid rotation arguments are refused
- **WHEN** a supplied audit toggle, active age, watermark or chunk size is invalid, including a watermark pair that is not ordered low below high
- **THEN** rotation alone is disabled with the audit refusal, the task is marked disabled, no rotation runs with substituted defaults, and the other tasks keep running

#### Scenario: A valid off switch ignores retention inputs
- **WHEN** audit rotation is switched off with a valid off value and retention inputs are also set
- **THEN** no rotation runs, the retention inputs are unused, and the off switch is not reported as an invalid argument

### Requirement: Maintenance tasks can be enabled or disabled
The periodic, challenge, audit, remembered-device, authcache and metrics tasks SHALL each have their own boolean setting that defaults to enabled. The IP-block and user-lock purges SHALL share the single `PI_CRON_CONDITIONAL_ACCESS_PURGE` setting. A task whose setting is disabled SHALL NOT run. Authentication-log cleanup SHALL have no separate boolean: it SHALL run only when `PI_CRON_AUTHLOG_AGE` is a positive number of days, and unset or `0` SHALL keep the log forever.

#### Scenario: A disabled task never runs
- **WHEN** a task's setting is disabled
- **THEN** its scheduled time passes without the task running, and the other tasks still run

#### Scenario: The conditional-access purges share one setting
- **WHEN** `PI_CRON_CONDITIONAL_ACCESS_PURGE` is disabled
- **THEN** both the IP-block purge and the user-lock purge skip their 03:00 slot

#### Scenario: Authentication-log cleanup is off by default
- **WHEN** `PI_CRON_AUTHLOG_AGE` is unset or `0`
- **THEN** no authentication-log entry is deleted and the task is reported as disabled

#### Scenario: Authentication-log retention is set
- **WHEN** `PI_CRON_AUTHLOG_AGE` is a positive number of days
- **THEN** authentication-log entries older than that many days are deleted at 03:00 UTC daily

#### Scenario: An invalid task toggle is reported
- **WHEN** a task toggle other than audit rotation holds a value that is not a valid boolean
- **THEN** the documented default applies, the invalid value is reported, and the scheduler keeps running

### Requirement: Audit rotation schedule is configurable by hour or interval
Audit rotation SHALL run daily at `PI_CRON_AUDIT_HOUR`, an hour from 0 to 23 whose default is 2, unless `PI_CRON_AUDIT_INTERVAL` holds a positive duration such as `6h`, `90m` or `2d`, which SHALL take precedence and run the rotation once per interval.

#### Scenario: Interval takes precedence over the hour
- **WHEN** both `PI_CRON_AUDIT_INTERVAL` and `PI_CRON_AUDIT_HOUR` are set
- **THEN** the rotation runs once per interval, the hour is ignored, and the conflict is reported

#### Scenario: The first interval run is one interval after start
- **WHEN** an audit interval is configured
- **THEN** the first rotation is one full interval after the scheduler starts, not at startup

#### Scenario: Invalid audit hour
- **WHEN** `PI_CRON_AUDIT_HOUR` is outside 0 to 23 or is not an integer
- **THEN** the default hour 2 applies and the invalid value is reported

#### Scenario: Invalid interval
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is not a positive duration
- **THEN** the daily schedule applies and the invalid value is reported

### Requirement: A task that exceeds its timeout is stopped
The scheduler role SHALL limit each task to a wall-clock timeout of `PI_CRON_TASK_TIMEOUT` seconds, defaulting to 3600. A task that exceeds it SHALL be stopped together with its descendants, the timeout SHALL be reported, and the scheduler SHALL continue running the remaining schedules.

#### Scenario: A hung task is stopped
- **WHEN** a running task exceeds the configured timeout
- **THEN** the task and its process group are stopped, a warning names it and the timeout, and no later task is skipped because of it

#### Scenario: Default timeout
- **WHEN** `PI_CRON_TASK_TIMEOUT` is unset
- **THEN** a task is stopped after 3600 seconds

#### Scenario: Invalid timeout
- **WHEN** `PI_CRON_TASK_TIMEOUT` is not a positive integer
- **THEN** the default of 3600 seconds applies and the invalid value is reported

### Requirement: At most one scheduler instance runs tasks against a shared data directory
The scheduler role SHALL guarantee that at most one instance executes a maintenance task against one shared local data directory at a time. A second instance SHALL run no task, report that the role is held without identifying the holder, and not affect the running instance. After the holder stops, a newly started instance SHALL run tasks. Instances that share only a database across hosts, or a network filesystem, are outside the guarantee.

#### Scenario: A second instance is refused
- **WHEN** a second scheduler starts against a data directory that a running scheduler already holds
- **THEN** the second instance runs no task, reports that the role is held, identifies no holder, and exits non-zero

#### Scenario: The running instance is unaffected
- **WHEN** a second instance is refused
- **THEN** the first instance keeps running its schedule without an interruption or a duplicated task

#### Scenario: Takeover after the holder stops
- **WHEN** the instance holding the role has stopped and a new instance starts
- **THEN** the new instance runs tasks on its schedule

### Requirement: A stop lets a running task finish
On SIGTERM the scheduler role SHALL stop scheduling new tasks, let a task that is already running finish, and exit 0 after it finishes. A task still running when the container's stop grace period ends SHALL be terminated with the container.

#### Scenario: Stop while idle
- **WHEN** the scheduler receives SIGTERM while no task is running
- **THEN** it exits without waiting for the next scheduled task

#### Scenario: Stop during a task
- **WHEN** the scheduler receives SIGTERM while a task is running and the task finishes within the stop grace period
- **THEN** no new task starts, the running task completes, and the container exits 0

#### Scenario: A task outlives the grace period
- **WHEN** a running task has not finished when the container's stop grace period ends
- **THEN** the scheduler reports the task as unfinished before it is terminated, no completion is reported for it, and the container is killed with the grace-expiry exit status

### Requirement: The scheduler runs no task before the database is ready
Before running any task the scheduler role SHALL make one read-only check that the privacyIDEA core tables exist, the database is reachable, and the web bootstrap is complete unless `PI_SKIP_BOOTSTRAP=true`. When a check fails it SHALL run no task and report which condition failed: missing schema, unavailable database, or incomplete web bootstrap.

#### Scenario: Empty volume has no schema
- **WHEN** the scheduler starts against a data directory with no database file
- **THEN** it reports that the privacyIDEA schema is missing and runs no task

#### Scenario: Existing database without privacyIDEA tables
- **WHEN** the database exists but holds none of the core privacyIDEA tables
- **THEN** it reports that the privacyIDEA schema is missing and runs no task

#### Scenario: Unreachable database
- **WHEN** the configured database cannot be reached
- **THEN** it reports that the database is unavailable and runs no task

#### Scenario: Web bootstrap is incomplete
- **WHEN** the schema exists but the web role's bootstrap marker is absent and `PI_SKIP_BOOTSTRAP` is not true
- **THEN** it reports that the web bootstrap is incomplete and runs no task

#### Scenario: Skipped bootstrap delegates setup
- **WHEN** the schema exists, the marker is absent and `PI_SKIP_BOOTSTRAP=true`
- **THEN** the scheduler proceeds and runs tasks

#### Scenario: Ready database
- **WHEN** the schema exists, the database is reachable and the bootstrap is complete or delegated
- **THEN** tasks run on their schedule

### Requirement: Each scheduler run is reported
The scheduler role SHALL write one start line naming the time zone and each task with its state and schedule, and one line per task run with its name, outcome, exit status where one exists, duration and rows deleted where a rotation reports a count. Reports SHALL NOT contain a secret value, an encryption key, a password or a database URI.

#### Scenario: Start line
- **WHEN** the scheduler role is ready
- **THEN** a single line names the time zone and every task with its enabled state and schedule

#### Scenario: Task run is reported
- **WHEN** a task runs
- **THEN** one line names it with its outcome, exit status where one exists, duration, and the number of audit rows deleted where the rotation reports a count

#### Scenario: No secret in the output
- **WHEN** the scheduler reports its start line or a task run
- **THEN** no secret value, encryption key, password or database URI appears in the output
