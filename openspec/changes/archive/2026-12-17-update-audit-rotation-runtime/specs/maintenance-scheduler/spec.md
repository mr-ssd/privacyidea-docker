## MODIFIED Requirements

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
