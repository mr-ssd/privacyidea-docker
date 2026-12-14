# maintenance-scheduler Specification

## Purpose

Defines the maintenance scheduler role the image provides: the tasks it runs and when, the settings that tune them, the guarantees that keep a second instance and a hung task from corrupting data, and what audit rotation deletes.

## ADDED Requirements

### Requirement: The image provides a maintenance scheduler role
The same published image SHALL provide a maintenance scheduler role, selected by `PI_CRON_MODE=true`. Unset or any other value SHALL keep the web-server role unchanged. The scheduler role SHALL NOT serve HTTP and SHALL NOT bootstrap the database.

#### Scenario: Scheduler role is selected
- **WHEN** `PI_CRON_MODE=true` and the container starts
- **THEN** the scheduler runs instead of the web server, its start summary is written, and no HTTP port is served

#### Scenario: Web role is the default
- **WHEN** `PI_CRON_MODE` is unset or has any value other than `true`
- **THEN** the container starts the web server exactly as before this change and no maintenance task runs

#### Scenario: Scheduler role does not bootstrap
- **WHEN** the scheduler role starts against a database without the privacyIDEA schema
- **THEN** it creates no tables, keys or admin user and does not mark the data directory as initialized

### Requirement: Scheduled maintenance tasks run on a UTC schedule
The scheduler role SHALL run the documented maintenance task set at fixed UTC schedules: periodic tasks every minute, challenge cleanup hourly, audit rotation daily at 02:00, and the remembered-device, authcache, metrics, IP-block and user-lock cleanups daily at 03:00.

#### Scenario: Periodic tasks run every minute
- **WHEN** a privacyIDEA periodic task targets this container's node name and the scheduler is running
- **THEN** the periodic-task run is attempted once per minute

#### Scenario: Challenge cleanup runs hourly
- **WHEN** the scheduler reaches the top of an hour
- **THEN** expired challenge rows are cleaned up once

#### Scenario: Audit rotation runs daily
- **WHEN** the scheduler reaches 02:00 UTC and no audit interval is configured
- **THEN** audit rotation runs once for that day

#### Scenario: The daily cleanup group runs at 03:00
- **WHEN** the scheduler reaches 03:00 UTC
- **THEN** the remembered-device, authcache, metrics, IP-block and user-lock cleanups each run once

#### Scenario: Schedules use UTC
- **WHEN** the host or container local time zone differs from UTC
- **THEN** the documented daily hours are still measured in UTC

### Requirement: Audit rotation deletes old audit records
Audit rotation SHALL be enabled by default and SHALL delete old rows from the database audit table, never rotate a log file. It SHALL delete down to the configured low watermark when the table exceeds the high watermark, or delete rows older than `PI_CRON_AUDIT_AGE` days when that is set, and SHALL report what it deleted.

#### Scenario: Table exceeds the high watermark
- **WHEN** the audit table holds more rows than the configured high watermark and no age is configured
- **THEN** the oldest rows are deleted until the configured low watermark remains

#### Scenario: Age-based retention
- **WHEN** `PI_CRON_AUDIT_AGE` is set to a positive number of days
- **THEN** audit rows older than that many days are deleted and the watermarks are not used

#### Scenario: Table is below the watermark
- **WHEN** the audit table holds fewer rows than the high watermark and no age is configured
- **THEN** no audit row is deleted and the run is reported as having nothing to rotate

#### Scenario: Audit module keeps no database rows
- **WHEN** the configured audit module does not store audit entries in the database
- **THEN** the rotation reports that there is nothing to rotate and the scheduler continues without treating it as a failure

### Requirement: Maintenance tasks can be enabled or disabled individually
Each maintenance task SHALL have its own boolean setting that defaults to enabled. A task with its setting disabled SHALL NOT run. Authentication-log cleanup SHALL run only when `PI_CRON_AUTHLOG_AGE` is a positive number of days; unset or `0` SHALL keep the log forever.

#### Scenario: A disabled task never runs
- **WHEN** a task's setting is disabled
- **THEN** its scheduled time passes without the task running, and the other tasks still run

#### Scenario: Authentication-log cleanup is off by default
- **WHEN** `PI_CRON_AUTHLOG_AGE` is unset or `0`
- **THEN** no authentication-log entry is deleted and the task is reported as disabled

#### Scenario: Authentication-log retention is set
- **WHEN** `PI_CRON_AUTHLOG_AGE` is a positive number of days
- **THEN** authentication-log entries older than that many days are deleted at 03:00 UTC daily

#### Scenario: An invalid boolean is reported
- **WHEN** a task toggle holds a value that is not a valid boolean
- **THEN** the documented default applies, the invalid value is reported, and the scheduler keeps running

### Requirement: Audit rotation schedule is configurable by hour or interval
Audit rotation SHALL run daily at `PI_CRON_AUDIT_HOUR`, an hour from 0 to 23 whose default is 2, unless `PI_CRON_AUDIT_INTERVAL` holds a duration such as `6h`, `90m` or `2d`, which SHALL take precedence and run the rotation once per interval measured from the scheduler's start.

#### Scenario: Interval takes precedence over the hour
- **WHEN** both `PI_CRON_AUDIT_INTERVAL` and `PI_CRON_AUDIT_HOUR` are set
- **THEN** the rotation runs once per interval and the hour is ignored, and the conflict is reported

#### Scenario: Invalid audit hour
- **WHEN** `PI_CRON_AUDIT_HOUR` is outside 0 to 23 or is not an integer
- **THEN** the default hour 2 applies and the invalid value is reported

#### Scenario: Invalid interval
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is not a positive duration
- **THEN** the default daily schedule applies and the invalid value is reported

### Requirement: A task that exceeds its timeout is stopped
The scheduler role SHALL limit each task to a wall-clock timeout of `PI_CRON_TASK_TIMEOUT` seconds, defaulting to 3600. A task that exceeds it SHALL be stopped, the timeout SHALL be reported, and the scheduler SHALL continue running the remaining schedules.

#### Scenario: A hung task is stopped
- **WHEN** a running task exceeds the configured timeout
- **THEN** the task is stopped, a warning names it and the timeout, and no later task is skipped because of it

#### Scenario: Default timeout
- **WHEN** `PI_CRON_TASK_TIMEOUT` is unset
- **THEN** a task is stopped after 3600 seconds

#### Scenario: Invalid timeout
- **WHEN** `PI_CRON_TASK_TIMEOUT` is not a positive integer
- **THEN** the default of 3600 seconds applies and the invalid value is reported

### Requirement: At most one scheduler instance runs tasks against a database
The scheduler role SHALL guarantee that at most one instance executes a maintenance task against a given database and data directory at a time. A second instance SHALL run no task, SHALL report that another instance holds the role, and SHALL NOT affect the running instance. After the running instance stops, a newly started instance SHALL be able to run tasks.

#### Scenario: A second instance is refused
- **WHEN** a second scheduler starts against a database and data directory that a running scheduler already holds
- **THEN** the second instance runs no task and reports that another instance holds the scheduler role

#### Scenario: The running instance is unaffected
- **WHEN** a second instance is refused
- **THEN** the first instance keeps running its schedule without an interruption or a duplicated task

#### Scenario: Takeover after the holder stops
- **WHEN** the instance holding the role has stopped and a new instance starts
- **THEN** the new instance runs tasks on its schedule

### Requirement: A stop lets a running task finish
On SIGTERM the scheduler role SHALL stop scheduling new tasks, SHALL let a task that is already running finish, and SHALL exit after it finishes. A task still running when the container's stop grace period ends SHALL be terminated by the container runtime.

#### Scenario: Stop while idle
- **WHEN** the scheduler receives SIGTERM while no task is running
- **THEN** it exits without waiting for the next scheduled task

#### Scenario: Stop during a task
- **WHEN** the scheduler receives SIGTERM while a task is running
- **THEN** no new task starts, the running task is allowed to finish, and the scheduler exits after it completes

#### Scenario: A task outlives the grace period
- **WHEN** a running task has not finished when the container's two-minute stop grace period ends
- **THEN** the container runtime terminates the container, and the unfinished task is reported

### Requirement: The scheduler runs no task before the database is ready
Before running any task the scheduler role SHALL establish that the privacyIDEA schema exists and that the database is reachable. When either condition does not hold, it SHALL run no task and SHALL report the reason.

#### Scenario: Uninitialized database
- **WHEN** the scheduler starts against a database with no privacyIDEA tables
- **THEN** no maintenance task runs and the reason is reported

#### Scenario: Unreachable database
- **WHEN** the configured database cannot be reached
- **THEN** no maintenance task runs and the reason is reported

#### Scenario: Ready database
- **WHEN** the schema exists and the database is reachable
- **THEN** tasks run on their schedule

### Requirement: Each scheduler run is reported
The scheduler role SHALL write a start summary naming each task, its enabled state and its schedule, and SHALL report each task run with its name and outcome. Reports SHALL NOT contain a secret value, an encryption key, a password or a database URI.

#### Scenario: Start summary
- **WHEN** the scheduler role starts
- **THEN** its output lists every task with its enabled state and schedule

#### Scenario: Task run is reported
- **WHEN** a task runs
- **THEN** its name and outcome are reported, including what audit rotation deleted where the rotation reports a count

#### Scenario: No secret in the output
- **WHEN** the scheduler reports its summary or a task run
- **THEN** no secret value, encryption key, password or database URI appears in the output
