# container-configuration Specification

## Purpose

Defines the environment-variable configuration contract the image exposes, including template rendering, database URI assembly, secret requirements, logging destinations and data-directory writability.

## Requirements

### Requirement: Configuration is entirely environment-driven
The container SHALL take all runtime configuration from environment variables and render `/etc/privacyidea/pi.cfg` from the bundled template before startup; there SHALL be no dotenv loader in the image.

#### Scenario: Database values reach the rendered config
- **WHEN** the `PI_DB_*` variables or `SQLALCHEMY_DATABASE_URI` are set
- **THEN** the generated `pi.cfg` carries the assembled database URI

#### Scenario: Values the application reads at load time
- **WHEN** `PI_LOGLEVEL` or `PI_BASE_URL` is set
- **THEN** the template keeps an `os.environ` lookup for it and the running application reads the value when its configuration loads, so no substituted literal appears in `pi.cfg` for those two

#### Scenario: Optional variable is unset
- **WHEN** an optional variable such as `PI_LOGLEVEL` or `PI_DB_VENDOR` is unset
- **THEN** the documented default applies without failing startup

### Requirement: Database URI is assembled from PI_DB_ variables
The container SHALL build `SQLALCHEMY_DATABASE_URI` from the `PI_DB_*` variables unless `SQLALCHEMY_DATABASE_URI` is supplied, SHALL percent-encode `PI_DB_PASSWORD` exactly once, and SHALL normalize `PI_DB_ARGS` by converting commas to `&` and stripping spaces and quotes.

#### Scenario: Password contains URL-reserved characters
- **WHEN** `PI_DB_PASSWORD` contains characters such as `@`, `:` or `/`
- **THEN** the generated URI carries the password percent-encoded exactly once and the connection string parses

#### Scenario: PI_DB_ARGS normalization
- **WHEN** `PI_DB_ARGS` contains commas, spaces or single or double quotes
- **THEN** commas become `&`, the spaces and quotes are removed, and the remaining `key=value` text is inserted without further encoding

#### Scenario: Full URI overrides the component variables
- **WHEN** `SQLALCHEMY_DATABASE_URI` is set
- **THEN** it overrides every `PI_DB_*` setting when the config is rendered

### Requirement: Startup refuses to run without secrets
The container SHALL refuse to start and report the missing value when `PI_SECRET_KEY` or `PI_PEPPER` is unset or empty.

#### Scenario: Secret key is missing
- **WHEN** `PI_SECRET_KEY` is unset or empty
- **THEN** startup exits non-zero before privacyIDEA serves requests

#### Scenario: Pepper is missing
- **WHEN** `PI_PEPPER` is unset or empty
- **THEN** startup exits non-zero before privacyIDEA serves requests

### Requirement: Logging goes to stdout unless a file is named
The container SHALL send application logs to standard output unless `PI_LOGFILE` names a real file path, in which case rotating-file logging SHALL be used.

#### Scenario: Default logging
- **WHEN** `PI_LOGFILE` is unset
- **THEN** application logs are written to standard output

#### Scenario: File logging is requested
- **WHEN** `PI_LOGFILE` names a writable file path
- **THEN** application logs are written to that rotating file

### Requirement: The SQLite data directory must be writable
When SQLite is the database vendor and `SQLALCHEMY_DATABASE_URI` is not supplied, the container SHALL refuse to start and name the path when `PI_DATA_DIR` does not exist or is not writable by the runtime user; an explicit `SQLALCHEMY_DATABASE_URI` or an external database vendor bypasses that check.

#### Scenario: SQLite data directory is missing or read-only
- **WHEN** `PI_DB_VENDOR` is `sqlite` or unset, no explicit `SQLALCHEMY_DATABASE_URI` is supplied, and `PI_DATA_DIR` does not exist or is not writable by `nobody`
- **THEN** startup fails with an error naming `PI_DATA_DIR`

#### Scenario: Explicit URI bypasses the check
- **WHEN** `SQLALCHEMY_DATABASE_URI` is supplied with a `sqlite` or unset `PI_DB_VENDOR`
- **THEN** the data-directory writability check does not run and the supplied URI is used

#### Scenario: External database is selected
- **WHEN** `PI_DB_VENDOR` is `mariadb`, `mysql` or `postgresql`
- **THEN** the SQLite data-directory check does not run and the assembled external connection settings are used
