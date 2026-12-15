# container-configuration Specification

## ADDED Requirements

### Requirement: The scheduler role uses the web role's rendered configuration
The scheduler role SHALL read the same rendered `pi.cfg`, database URI and secret files as the web role for its scheduler tasks, and SHALL NOT read or act on audit rotation settings. `PI_CRON_*` SHALL be the only variables the role adds, and no `PI_CRON_*` value SHALL change the web role's configuration.

#### Scenario: Scheduler reads the rendered configuration
- **WHEN** the scheduler role starts with the same environment and data directory as the web role
- **THEN** it reads the same rendered `pi.cfg`, including a non-default `PI_CFG_DIR` or `PI_CFG_FILE`, into a private temporary render that never alters the web role's file

#### Scenario: Scheduler resolves the same secret files
- **WHEN** a secret is supplied through its `_FILE` companion and the scheduler role starts
- **THEN** the scheduler resolves it exactly as the web role does and refuses to run when the required value is missing or unreadable

#### Scenario: External database
- **WHEN** `PI_DB_VENDOR` selects MariaDB, MySQL or Postgres, or `SQLALCHEMY_DATABASE_URI` is supplied
- **THEN** the scheduler uses that same connection, with no scheduler-specific database setting

#### Scenario: Cron settings do not reach the web role
- **WHEN** any `PI_CRON_*` variable is set and the web role starts
- **THEN** the rendered `pi.cfg` and the web server's behaviour are unchanged

#### Scenario: Skipped bootstrap still reads the same configuration
- **WHEN** `PI_SKIP_BOOTSTRAP=true`
- **THEN** the scheduler role still reads the rendered configuration and runs no bootstrap of its own

#### Scenario: Scheduler ignores audit rotation settings
- **WHEN** `PI_CRON_AUDIT_*` variables or an old parity record are present where the scheduler role starts
- **THEN** the scheduler reads none of them and runs no audit rotation

### Requirement: Audit rotation settings are owned by the web role and use its loaded configuration
The seven `PI_CRON_AUDIT_*` variables SHALL apply to the `pi` service only, preserving absent versus explicitly blank inputs. The web role SHALL read the audit destination and engine options from its loaded `pi.cfg` — `PI_AUDIT_SQL_URI` and `PI_AUDIT_SQL_OPTIONS` are effective-config-only and the shipped template renders neither key — and SHALL keep no cross-container parity record.

#### Scenario: Audit settings live on the web service only
- **WHEN** the operator stack is rendered
- **THEN** the seven `PI_CRON_AUDIT_*` variables appear on the `pi` service, the scheduler service carries none of them, and an absent variable is not replaced by an empty one

#### Scenario: Destination override is honoured from the loaded configuration
- **WHEN** the loaded `pi.cfg` sets `PI_AUDIT_SQL_URI` and `PI_AUDIT_SQL_OPTIONS`
- **THEN** the web role uses those values as its audit destination and engine options

#### Scenario: Raw environment alone does not select a destination
- **WHEN** `PI_AUDIT_SQL_URI` is set only as a raw environment variable
- **THEN** it is not part of the loaded configuration, the main database remains the effective destination, and the README states the override must be set in the loaded configuration

#### Scenario: The shipped template renders neither override key
- **WHEN** the image renders `pi.cfg` from its shipped template
- **THEN** the rendered file contains neither `PI_AUDIT_SQL_URI` nor `PI_AUDIT_SQL_OPTIONS` unless the operator's loaded configuration adds them

#### Scenario: No parity record exists
- **WHEN** the web role and the scheduler role start, reconfigure or stop
- **THEN** no `.pi_cron_audit_settings` file is written, invalidated, validated or read, and any old file is ignored
