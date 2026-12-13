# Spec Delta

## Purpose

Defines the environment-variable configuration contract the image exposes, including template rendering, database URI assembly, secret requirements, logging destinations and data-directory writability.

## ADDED Requirements

### Requirement: Configuration is entirely environment-driven
The container SHALL take all runtime configuration from environment variables and render `/etc/privacyidea/pi.cfg` from the bundled template before startup; there SHALL be no dotenv loader in the image.

#### Scenario: Environment value reaches the rendered config
- **WHEN** `PI_LOGLEVEL`, `PI_BASE_URL` or a `PI_DB_*` variable is set
- **THEN** the generated `pi.cfg` carries that value

#### Scenario: Optional variable is unset
- **WHEN** an optional variable such as `PI_LOGLEVEL` or `PI_DB_VENDOR` is unset
- **THEN** the documented default applies without failing startup

### Requirement: Database URI is assembled from PI_DB_ variables
The container SHALL build `SQLALCHEMY_DATABASE_URI` from the `PI_DB_*` variables unless `SQLALCHEMY_DATABASE_URI` is supplied, SHALL percent-encode `PI_DB_PASSWORD` exactly once, and SHALL insert `PI_DB_ARGS` values verbatim.

#### Scenario: Password contains URL-reserved characters
- **WHEN** `PI_DB_PASSWORD` contains characters such as `@`, `:` or `/`
- **THEN** the generated URI carries the password percent-encoded exactly once and the connection string parses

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

### Requirement: The data directory must be writable
The container SHALL refuse to start and name the path when `PI_DATA_DIR` is not writable by the runtime user.

#### Scenario: Data directory is owned by another UID
- **WHEN** a mounted `PI_DATA_DIR` is not writable by `nobody`
- **THEN** startup fails with an error naming `PI_DATA_DIR`
