# container-configuration Specification

## ADDED Requirements

### Requirement: The scheduler role uses the web role's rendered configuration
The scheduler role SHALL read the same `pi.cfg` the web role renders, the same database URI and the same secret files, and SHALL use the same audit writer and signing settings before enabling audit rotation. `PI_CRON_*` SHALL be the only variables the role adds, and no `PI_CRON_*` value SHALL change the web role's configuration.

#### Scenario: Scheduler reads the rendered configuration
- **WHEN** the scheduler role starts with the same environment and data directory as the web role
- **THEN** it reads the same rendered `pi.cfg`, including a non-default `PI_CFG_DIR` or `PI_CFG_FILE`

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

#### Scenario: Scheduler shares the audit writer and signing settings
- **WHEN** the web role's rendered configuration selects an audit writer or audit signing settings
- **THEN** the scheduler reads those same rendered values before it enables audit rotation

#### Scenario: A writer override that cannot be reproduced keeps rotation disabled
- **WHEN** the web role has an audit writer override that the scheduler's render cannot reproduce
- **THEN** the scheduler keeps audit rotation disabled instead of assuming the SQL writer
