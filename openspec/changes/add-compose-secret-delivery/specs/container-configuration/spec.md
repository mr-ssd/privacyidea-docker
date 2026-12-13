# container-configuration Specification

## MODIFIED Requirements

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

## ADDED Requirements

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
