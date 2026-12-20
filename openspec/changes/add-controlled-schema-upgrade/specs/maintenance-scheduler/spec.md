## MODIFIED Requirements

### Requirement: The scheduler runs no task before the database is ready
Before running any task the scheduler role SHALL make one read-only check that the privacyIDEA core tables `config`, `token` and `periodictask` exist, the database is reachable, and the initialization required by its deployment path is complete. For standalone startup the web bootstrap marker remains required unless `PI_SKIP_BOOTSTRAP=true`. When a check fails it SHALL run no task and report which condition failed: missing schema, unavailable database, or incomplete initialization.

#### Scenario: Empty volume has no schema
- **WHEN** the scheduler starts against a data directory with no database file
- **THEN** it reports that the privacyIDEA schema is missing and runs no task

#### Scenario: Existing database without privacyIDEA tables
- **WHEN** the database exists but holds none of the core privacyIDEA tables
- **THEN** it reports that the privacyIDEA schema is missing and runs no task

#### Scenario: Unreachable database
- **WHEN** the configured database cannot be reached or the probe exceeds 30 seconds
- **THEN** it reports that the database is unavailable or the probe exceeded its bound, and runs no task

#### Scenario: Web bootstrap is incomplete
- **WHEN** the schema exists but the web role's bootstrap marker is absent and `PI_SKIP_BOOTSTRAP` is not true
- **THEN** it reports that the web bootstrap is incomplete and runs no task

#### Scenario: Skipped bootstrap delegates setup
- **WHEN** the schema exists, the marker is absent and `PI_SKIP_BOOTSTRAP=true`
- **THEN** the scheduler proceeds and runs tasks

#### Scenario: Managed initialization is incomplete
- **WHEN** the managed scheduler's database has core tables but required initialization for its target is incomplete
- **THEN** the scheduler reports incomplete initialization and runs no task

#### Scenario: SQLite readiness follows the maintenance app's URL resolution
- **WHEN** the rendered database URI is file-backed SQLite, including a relative path, a literal-percent filename or a native `file:` URI
- **THEN** the probe resolves relative paths against the app instance directory, preserves plain-path versus native-file semantics, escapes ordinary paths exactly once, preserves query options, refuses native in-memory targets before converting them to file-backed read-only opens, and refuses ambiguous or failed conversions as database unavailable rather than connecting to another file
