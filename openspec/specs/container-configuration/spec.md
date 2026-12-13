# container-configuration Specification

## Purpose

Defines the environment-variable configuration contract the image exposes, including template rendering, database URI assembly, secret requirements, logging destinations and data-directory writability.

## Requirements

### Requirement: Configuration is entirely environment-driven
The container SHALL take all runtime configuration from environment variables and render `/etc/privacyidea/pi.cfg` from the bundled template before startup; there SHALL be no dotenv loader in the image. A supported secret MAY instead be supplied through its `<NAME>_FILE` companion, as defined by "Secret values may be delivered through files".

#### Scenario: Database values reach the rendered config
- **WHEN** the `PI_DB_*` variables or `SQLALCHEMY_DATABASE_URI` are set
- **THEN** the generated `pi.cfg` carries the assembled database URI

#### Scenario: Values the application reads at load time
- **WHEN** `PI_LOGLEVEL` or `PI_BASE_URL` is set
- **THEN** the template keeps an `os.environ` lookup for it and the running application reads the value when its configuration loads, so no substituted literal appears in `pi.cfg` for those two

#### Scenario: Optional variable is unset
- **WHEN** an optional variable such as `PI_LOGLEVEL` or `PI_DB_VENDOR` is unset
- **THEN** the documented default applies without failing startup

#### Scenario: Secret is delivered through a file
- **WHEN** `PI_SECRET_KEY_FILE` names a readable file and `PI_SECRET_KEY` is not set
- **THEN** the rendered config and the running application use the file's single value with its trailing newlines removed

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
The container SHALL refuse to start and report the missing value when `PI_SECRET_KEY` or `PI_PEPPER` is unset or empty, whether the value was supplied directly or through its `_FILE` companion. A `_FILE` companion that names a path that is missing or unreadable by the runtime user, or a file whose content is empty after trailing newlines are stripped, SHALL be a refusal that names the variable and the path, not a silent default.

#### Scenario: Secret key is missing
- **WHEN** `PI_SECRET_KEY` is unset or empty and no readable `PI_SECRET_KEY_FILE` supplies it
- **THEN** startup exits non-zero before privacyIDEA serves requests

#### Scenario: Pepper is missing
- **WHEN** `PI_PEPPER` is unset or empty and no readable `PI_PEPPER_FILE` supplies it
- **THEN** startup exits non-zero before privacyIDEA serves requests

#### Scenario: Required secret file is missing or unreadable
- **WHEN** `PI_SECRET_KEY_FILE` or `PI_PEPPER_FILE` is set but the named path does not exist or the runtime user cannot read it
- **THEN** startup exits non-zero before privacyIDEA serves requests and the error names the variable and the path

#### Scenario: Required secret file is empty
- **WHEN** `PI_SECRET_KEY_FILE` or `PI_PEPPER_FILE` names a readable file that is empty after trailing newlines are stripped
- **THEN** startup exits non-zero before privacyIDEA serves requests, treating the value as unset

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

### Requirement: Secret values may be delivered through files
The container SHALL accept `PI_SECRET_KEY_FILE`, `PI_PEPPER_FILE`, `PI_DB_PASSWORD_FILE` and `PI_ADMIN_PASSWORD_FILE` as a file that supplies exactly the matching variable. It SHALL resolve the file into that variable before any consumer reads it, strip trailing newlines, keep the remaining content verbatim, and never split the file into assignments. Setting a variable and its companion both SHALL refuse startup naming the pair.

#### Scenario: Secret is resolved before its consumers
- **WHEN** a secret is supplied only through its `_FILE` companion
- **THEN** template rendering, database URI assembly and admin bootstrap read the value exactly as if the variable had been set directly

#### Scenario: Secret is supplied through both routes
- **WHEN** a supported secret variable and its `_FILE` companion are both set
- **THEN** startup exits non-zero naming the conflicting pair, and neither route is silently preferred

#### Scenario: The file is not parsed as a key-value store
- **WHEN** a `_FILE` companion names a file whose content contains `=` or newline-separated text
- **THEN** the whole remaining content is the single value, no assignment is split off, and no other variable is set from it
