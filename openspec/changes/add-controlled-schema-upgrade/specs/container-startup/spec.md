## ADDED Requirements

### Requirement: Managed init classifies and serializes target state
Managed init SHALL distinguish empty, current, older, unreachable and incomplete or inconsistent state. It SHALL serialize mutation against the actual database and application state. It SHALL bootstrap only an empty, eligible target and defer pending migrations to "Managed schema upgrades use a controlled operator path".

#### Scenario: Empty target initializes once
- **WHEN** managed init targets an empty reachable SQLite or MariaDB schema with matching app state and bootstrap is enabled
- **THEN** required keys, tables, admin and canary are ready before initialization is recorded as complete

#### Scenario: Current target starts again
- **WHEN** init repeats against a current, complete target
- **THEN** it validates readiness without recreating tables, rotating keys or resetting the existing admin

#### Scenario: Unreachable or ambiguous target is refused
- **WHEN** the database is unreachable or its schema or key pairing cannot be established
- **THEN** init exits non-zero without treating the target as empty or replacing its keys, and reports the failed prerequisite

#### Scenario: Incomplete bootstrap can be retried safely
- **WHEN** init is interrupted before successful completion and the operator retries
- **THEN** the only permitted remaining bootstrap write is publication of a missing marker after verifying the current schema, required objects, existing admin, intact keys and existing canary under the applicable exclusions
- **AND** otherwise init refuses, preserves the existing state and identifies the prerequisite or recovery action

#### Scenario: Duplicate init shares a target
- **WHEN** two init invocations target the same database or shared app state and their writes could conflict
- **THEN** their mutations do not overlap, and a later invocation reevaluates the resulting state before writing

#### Scenario: Required setup failure blocks admission
- **WHEN** required admin setup or canary installation or verification fails
- **THEN** init exits non-zero without recording successful initialization

#### Scenario: Managed web cannot repeat initialization
- **WHEN** web or cron is admitted through managed startup
- **THEN** it starts its runtime role without creating tables, generating keys, creating the bootstrap admin, migrating the schema or writing the canary
- **AND** web keeps its readiness, hook and direct Tini process handoff contracts

#### Scenario: Managed init accepts only its supported invocation
- **WHEN** the container is selected as managed init
- **THEN** the default invocation selects ordinary init and only the explicit controlled-upgrade invocation selects migration
- **AND** unknown or conflicting roles, other arguments to init, and upgrade on another role are refused before setup

#### Scenario: Managed roles agree with their service and scheduler mode
- **WHEN** managed init, web or cron starts normally or through resolution-only dispatch
- **THEN** its selector matches its service identity, and scheduler mode is true only for cron and absent or false for init and web
- **AND** an unknown, missing or conflicting managed selection is refused before hooks or setup, while standalone flag handling keeps its existing behavior

#### Scenario: Resolution-only probe returns effective configuration
- **WHEN** the launcher requests configuration-only resolution for a matching role with read-only inputs and networking disabled
- **THEN** init and web require both hook phases to return normally, and cron renders privately without hooks
- **AND** the probe returns a private comparison result without invoking the application factory, opening a database, writing persistent state or granting startup admission

#### Scenario: Invalid resolution-only invocation is refused
- **WHEN** the resolution-only request has an absent, conflicting or unknown role, extra inputs, an upgrade request or lacks the required isolation
- **THEN** it refuses before setup and cannot satisfy regular init completion

## MODIFIED Requirements

### Requirement: Bootstrap runs once per data directory
Standalone web SHALL run privacyIDEA bootstrap — tables, keys and the admin user — only when the bootstrap marker is absent and `PI_SKIP_BOOTSTRAP` is not true; it SHALL treat itself as initialized after a first bootstrap or when bootstrap is skipped, and SHALL run the schema upgrade from the installed privacyIDEA package's migrations directory when `PI_AUTO_UPDATE=true` and it is initialized. Skipping bootstrap SHALL NOT skip the encryption-key canary check.

#### Scenario: First start
- **WHEN** the bootstrap marker is absent in `${PI_DATA_DIR}` and `PI_SKIP_BOOTSTRAP` is not true
- **THEN** tables, keys and the admin user are created, the marker is written, and the container is treated as initialized for the rest of that start

#### Scenario: Restart of an initialized container
- **WHEN** the bootstrap marker is present
- **THEN** bootstrap is skipped and existing credentials and keys are left unchanged

#### Scenario: Bootstrap is forced off
- **WHEN** `PI_SKIP_BOOTSTRAP=true`
- **THEN** bootstrap does not run, including on the first start, and the container is treated as initialized

#### Scenario: Schema upgrade after a first bootstrap
- **WHEN** `PI_AUTO_UPDATE=true` and bootstrap just ran in this start because the marker was absent
- **THEN** the schema upgrade runs even though no marker existed when the container started

#### Scenario: Schema upgrade when bootstrap is skipped
- **WHEN** `PI_AUTO_UPDATE=true` and `PI_SKIP_BOOTSTRAP=true`
- **THEN** the schema upgrade runs without a pre-existing marker

#### Scenario: Schema upgrade on restart
- **WHEN** `PI_AUTO_UPDATE=true` and the bootstrap marker is present
- **THEN** the schema upgrade runs before gunicorn starts

#### Scenario: Skipped bootstrap on an uninitialized database
- **WHEN** `PI_SKIP_BOOTSTRAP=true` and the database has no privacyIDEA tables
- **THEN** no bootstrap runs, the canary cannot be recorded, and startup refuses to serve instead of starting privacyIDEA

### Requirement: The encryption key canary is recorded once per database
Standalone web SHALL record an absent canary before serving. Managed init SHALL create it only during the same uninterrupted fresh bootstrap that generates the keys. Both SHALL leave an existing canary unchanged. The canary SHALL hold fixed known plaintext encrypted with the configured key under `__enckey_canary_v1` in the configuration table. A recording failure SHALL block startup.

#### Scenario: First start after bootstrap
- **WHEN** standalone web finds the configuration table without a canary, or managed init generates keys and creates the schema and admin in one uninterrupted fresh bootstrap
- **THEN** a canary encrypted with the configured key is stored before privacyIDEA starts
- **AND** managed init verifies it before publishing completion

#### Scenario: Re-run over an existing canary
- **WHEN** a row already holds the reserved canary key
- **THEN** its stored value is left unchanged and no new value is written, so a canary written with the original key is never replaced

#### Scenario: Upgrade of an existing deployment
- **WHEN** standalone web starts against a database initialized by an earlier image that recorded no canary
- **THEN** a canary is recorded on that start even though bootstrap does not run, and later starts are verified against it

#### Scenario: A populated managed target lacks a verified canary
- **WHEN** ordinary managed init or explicit upgrade encounters a populated target with a missing, mismatched or unverifiable canary, including a legacy target with an existing bootstrap marker
- **THEN** init refuses before mutation and directs the operator to restore a verified matching database and app-state pair with a valid canary
- **AND** it preserves any existing marker and grants no admission from it

#### Scenario: Canary row is not exported or imported
- **WHEN** `pi-manage config export` runs on a database that holds the canary, or an export that explicitly supplies the reserved key is imported, on a privacyIDEA version that filters instance-internal `__` keys
- **THEN** the reserved key is absent from the export and the importing instance neither gains nor replaces a canary row

#### Scenario: Recording failure refuses startup
- **WHEN** the canary is absent and cannot be written, because the database is unreachable or holds no configuration table
- **THEN** startup refuses to serve: when the canary step fails, the container exits with status 2 before privacyIDEA starts, and when an enabled schema upgrade fails before the canary runs, that step's existing status 1 applies and privacyIDEA still does not start

### Requirement: Startup refuses to serve when the encryption key does not match the database
Before starting privacyIDEA, the container SHALL decrypt the stored canary with the configured encryption key and SHALL serve only when the result is the known plaintext. It SHALL exit with status 2, starting no privacyIDEA process, when the canary does not decrypt to that plaintext or the check cannot complete. When no canary exists, verification SHALL report status 1 with a warning. Standalone web SHALL retain its warning behavior. Managed startup SHALL require successful verification.

#### Scenario: Key matches the database
- **WHEN** the canary decrypts to the known plaintext with the configured key
- **THEN** privacyIDEA starts and serves requests

#### Scenario: Key was swapped
- **WHEN** the stored canary does not decrypt to the known plaintext with the configured key
- **THEN** the container exits with status 2 before gunicorn starts, no readiness is ever served, and the message says the encryption key does not match the database

#### Scenario: No canary exists
- **WHEN** no canary row exists when the check runs
- **THEN** `verify` reports status 1 with a warning and standalone web continues starting privacyIDEA

#### Scenario: Check cannot complete
- **WHEN** the database is unreachable, the encryption module fails, the configuration cannot be loaded, or the effective configuration file is missing or unreadable
- **THEN** the canary step refuses to serve: the container exits with status 2 before gunicorn starts, no readiness is served, and no fallback configuration is used; when an enabled schema upgrade reaches the unreachable database first, that step keeps its existing status 1 and privacyIDEA still does not start

#### Scenario: Verification reads the workers' configuration
- **WHEN** `PI_CFG_DIR` or `PI_CFG_FILE` select a non-default configuration file
- **THEN** the check reads that same file and verifies the encryption key the gunicorn workers will load

#### Scenario: Check runs after bootstrap and the schema upgrade
- **WHEN** bootstrap or the `PI_AUTO_UPDATE` schema upgrade runs in the same start
- **THEN** the canary is recorded and verified after that work completes and before gunicorn starts

### Requirement: Lifecycle hooks run in a fixed order
On every start of the web role the entrypoint SHALL select the mount directory, source `pre-configure` hooks, then `pre-startup` hooks, then source the configuration script, then start privacyIDEA. The scheduler role SHALL select no mount directory and SHALL NOT run the `pre-configure` or `pre-startup` hooks. Hooks SHALL be sourced into the entrypoint shell under `set -e`.

#### Scenario: Hooks run before configuration
- **WHEN** scripts exist under `/usr/local/privacyidea/scripts/pre-configure` or `pre-startup`
- **THEN** they run in sorted order before configuration and before privacyIDEA starts

#### Scenario: A failing hook aborts startup
- **WHEN** a hook returns a non-zero status or calls `exit`
- **THEN** container startup stops instead of serving privacyIDEA

#### Scenario: A managed init hook exits before returning
- **WHEN** either managed init hook phase exits before returning normally, including with `exit 0`
- **THEN** init exits nonzero before setup, leaves persistent state unchanged and keeps dependent services blocked

#### Scenario: Mount directory selection
- **WHEN** `/etc/privacyidea/mount` exists
- **THEN** it becomes `PI_MOUNT_DIR`; otherwise `/mnt/privacyidea` is used

#### Scenario: Scheduler role runs no operator hooks
- **WHEN** the container starts with `PI_CRON_MODE=true` and hook scripts exist
- **THEN** neither the `pre-configure` nor the `pre-startup` hooks run, so the web role's hooks never execute a second time from the scheduler container

#### Scenario: Mounted inputs affect initialization
- **WHEN** an operator supplies mounted files or scripts that affect initialization
- **THEN** standalone startup honors the existing mount and script ordering, and managed init honors the effective configuration they supply before evaluating its target
