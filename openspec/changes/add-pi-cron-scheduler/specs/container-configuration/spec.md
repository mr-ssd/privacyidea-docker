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
The seven `PI_CRON_AUDIT_*` variables SHALL apply to the `pi` service only as pass-through entries without `=`, preserving absent versus explicitly blank inputs. The web role SHALL read the audit destination and engine options only from its loaded configuration, SHALL rotate only an existing file-backed SQLite destination, and SHALL keep no parity record.

#### Scenario: Audit settings live on the web service only
- **WHEN** the operator stack is rendered
- **THEN** the seven `PI_CRON_AUDIT_*` variables appear on the `pi` service as pass-through environment entries without `=` (never `${…:-}` or `${…-}`), none of them appears on the scheduler service, and no other service carries them

#### Scenario: Absent and blank remain distinct in the rendered service
- **WHEN** a host `PI_CRON_AUDIT_*` variable is unset and another is set to an empty string
- **THEN** the unset variable renders as a null entry removed from the container environment and the empty one renders as an explicit empty string

#### Scenario: File-backed SQLite destination override is honoured from the loaded configuration
- **WHEN** the loaded configuration sets `PI_AUDIT_SQL_URI` to an existing file-backed SQLite file and sets `PI_AUDIT_SQL_OPTIONS`
- **THEN** the web role uses those values as its audit destination and engine options

#### Scenario: External destination override is refused
- **WHEN** the loaded configuration sets `PI_AUDIT_SQL_URI` to a MariaDB, MySQL or PostgreSQL audit database, or the effective destination is the shipped MariaDB main database with no override
- **THEN** the web role refuses rotation before the lock or timer with the unsafe-destination refusal and never substitutes the main database as the destination

#### Scenario: File-backed SQLite override is independent of the main database vendor
- **WHEN** `PI_DB_VENDOR` selects MariaDB, MySQL or PostgreSQL and the loaded `PI_AUDIT_SQL_URI` is an existing file-backed SQLite file
- **THEN** rotation uses that SQLite destination while the external main database serves the scheduler's own tasks and is never targeted for audit deletion

#### Scenario: Raw environment alone does not select a destination
- **WHEN** `PI_AUDIT_SQL_URI` is set only as a raw environment variable
- **THEN** it is not part of the loaded configuration, the main database remains the effective destination only if it is an existing file-backed SQLite file and rotation is refused otherwise, and the README states the override must be set in the loaded configuration

#### Scenario: The shipped template renders neither override key
- **WHEN** the image renders `pi.cfg` from its shipped template
- **THEN** the rendered file contains neither `PI_AUDIT_SQL_URI` nor `PI_AUDIT_SQL_OPTIONS` unless the operator's loaded configuration adds them

#### Scenario: The shipped template keeps the normalized writer list, its validation Boolean and the reader binding
- **WHEN** the image renders `pi.cfg` from its shipped template
- **THEN** `PI_AUDIT_CONTAINER_WRITE` is the sole import list privacyIDEA loads (absent gives `None`; otherwise split on commas, trimmed and empty fields dropped), `PI_AUDIT_CONTAINER_WRITE_INPUT_VALID` is a separate loaded Boolean computed from the raw input before filtering (`True` only for a nonempty list of valid dot-separated Python identifiers; absent, blank, trailing comma or a malformed field gives `False`; the malformed-input refusal rests on this Boolean), `PI_AUDIT_CONTAINER_READ = os.environ.get("PI_AUDIT_CONTAINER_READ")` is retained verbatim (absent gives `None`, no fabricated default) and never participates in rotation eligibility, and the `PI_DATA_DIR`-derived key defaults are retained

#### Scenario: The operator supplies the loaded configuration
- **WHEN** an operator sets an audit destination or engine option override
- **THEN** the README states they bind-mount a modified `/opt/templates/pi-config.template` (or use a derived image) or set `PRIVACYIDEA_CONFIGFILE` to a mounted complete configuration, and that editing the generated `${PI_CFG_DIR}/${PI_CFG_FILE}` in a volume is overwritten on the next start

#### Scenario: No parity record exists
- **WHEN** the web role and the scheduler role start, reconfigure or stop
- **THEN** no `.pi_cron_audit_settings` file is written, invalidated, validated or read, any old file is ignored, and only the parity machinery is removed while the container reader binding is retained
