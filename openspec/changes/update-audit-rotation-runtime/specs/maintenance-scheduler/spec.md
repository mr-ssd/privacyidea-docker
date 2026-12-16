## MODIFIED Requirements

### Requirement: Audit rotation schedule is configurable by hour or interval
Audit rotation SHALL run daily at `PI_CRON_AUDIT_HOUR` (0-23, default 2 UTC). A positive `PI_CRON_AUDIT_INTERVAL` (whole minutes or `s`/`m`/`h`/`d` suffix) SHALL take precedence, warn on the conflict, and run one full interval after start. A blank, invalid or out-of-range schedule alone SHALL warn and use 02:00 UTC daily. Start lines SHALL show whole-minute intervals as `every:<minutes>m`, others as `every:<seconds>s`; intervals under one minute warn that production use needs one minute or more.

#### Scenario: Interval takes precedence over the hour
- **WHEN** both `PI_CRON_AUDIT_INTERVAL` and `PI_CRON_AUDIT_HOUR` are set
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
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is `5s` and the destination is otherwise accepted
- **THEN** rotation runs every five seconds on the monotonic clock, the start line reports `audit=enabled/every:5s`, and the first run is one full interval after start

#### Scenario: Bare and minute-suffix intervals remain minutes
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is a bare whole number or carries an `m` suffix
- **THEN** the value is whole minutes as before and the start line reports `every:<minutes>m` (for example `5` and `5m` both report `every:5m`)

#### Scenario: Non-whole-minute seconds interval reports seconds
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is a positive whole number of seconds not divisible by 60, such as `90s`
- **THEN** the start line reports `every:<seconds>s` rather than a fractional minute value

#### Scenario: Sub-minute interval warns
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is a positive interval shorter than 60 seconds
- **THEN** rotation is enabled at that interval and a startup warning tells the operator that production use requires at least one minute, without echoing the raw setting value

#### Scenario: One-minute interval does not warn
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is `1m` or `60s`
- **THEN** the interval is one minute, the start line reports `every:1m`, and no sub-minute warning is logged

#### Scenario: Out-of-range or malformed seconds interval falls back
- **WHEN** `PI_CRON_AUDIT_INTERVAL` is zero, fractional, malformed, or beyond the ten-year ceiling
- **THEN** a warning is logged and the daily 02:00 UTC schedule applies even if an hour was provided, without disabling rotation

#### Scenario: Daily slots follow the UTC wall clock
- **WHEN** the UTC wall clock moves forward or backward while the rotation timer waits for a daily slot
- **THEN** the daily slot is recomputed from the UTC wall clock, at most one pending occurrence runs, and interval mode and elapsed time stay on the monotonic clock
