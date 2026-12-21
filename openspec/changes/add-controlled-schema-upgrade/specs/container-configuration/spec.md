## ADDED Requirements

### Requirement: All application roles use consistent effective configuration
The host launcher SHALL validate one deployment-wide reference for managed init, web and cron before invoking a writer. Each role SHALL receive the reference read-only and check its effective configuration against it before use. The web and scheduler SHALL use only the runtime secrets applicable to their roles.

#### Scenario: Managed roles agree on the database and key identity
- **WHEN** managed startup uses a configured database URI, component variables, mounted configuration or key-path overrides
- **THEN** init, web and any enabled scheduler resolve the same effective database and key identity, or startup refuses the inconsistent inputs before the wrong target is used

#### Scenario: One role diverges from the shared deployment
- **WHEN** a role differs in database identity, runtime secret source, immutable image, app-state attachment or effective mounted configuration, including after hooks
- **THEN** the launcher refuses before writes even if individual roles would accept their own inputs

#### Scenario: Bare managed startup lacks a validated reference
- **WHEN** a managed role starts without its generation's validated reference, or the reference is malformed, mismatched or writable
- **THEN** startup refuses before writes and directs the operator to managed startup

#### Scenario: Host inputs and consumer grants cannot be verified
- **WHEN** the launcher encounters mutable or untrusted sources, duplicate model keys, unresolved mappings, source aliases or overlapping effective destinations
- **THEN** it refuses before writes, including when a consumer can access the bootstrap admin source through a different grant or enclosing mount
- **AND** the trusted administrator keeps verified local sources fixed throughout their referencing containers' lifetime

#### Scenario: Preflight sees keys absent on a fresh mount
- **WHEN** config-only probes see intended key paths with absent keys
- **THEN** they compare sources and paths without generating keys
- **AND** only init holding applicable exclusions can generate keys after proving the target empty, and consumers require verified keys before admission

#### Scenario: File secrets retain precedence and refusal rules
- **WHEN** a runtime credential is supplied through its file companion
- **THEN** each consuming role applies the existing file-resolution rules, including conflicts and missing required inputs, without exposing the credential in diagnostics
- **AND** raw operator-visible diagnostics exclude credentials and connection strings from configuration and child-command failures

## MODIFIED Requirements

### Requirement: The scheduler role uses the web role's rendered configuration
The scheduler role SHALL read the same rendered `pi.cfg`, database URI and runtime secret files as the web role for its scheduler tasks, and SHALL NOT read or act on audit rotation settings. `PI_CRON_*` SHALL be the only variables the role adds, and no `PI_CRON_*` value SHALL change the web role's configuration.

#### Scenario: Scheduler reads the rendered configuration
- **WHEN** the scheduler role starts with the same environment and data directory as the web role
- **THEN** it reads the same rendered `pi.cfg`, including a non-default `PI_CFG_DIR` or `PI_CFG_FILE`, into a private temporary render that never alters the web role's file

#### Scenario: Scheduler resolves the same secret files
- **WHEN** a runtime secret is supplied through its `_FILE` companion and the scheduler role starts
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
