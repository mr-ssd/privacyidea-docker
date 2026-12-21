## ADDED Requirements

### Requirement: Managed startup waits for successful initialization
The root operator stack SHALL require successful regular init for the validated image and target before admitting web and cron. Init SHALL wait for a healthy bundled database when used. Cron SHALL retain its applicable web and database health gates. Caddy SHALL retain its web health gate. Init SHALL run once without automatic restart or an HTTP health probe and SHALL have a two-minute stop grace.

#### Scenario: Cold managed deployment starts in order
- **WHEN** the operator starts an empty managed target on SQLite or MariaDB with optional profiles enabled
- **THEN** the bundled database, where used, is healthy before init begins, init completes before web or cron starts, and cron and Caddy wait for healthy web
- **AND** cron and Caddy remain opt-in

#### Scenario: Failed init blocks application roles
- **WHEN** initialization fails or cannot establish readiness for the selected image and target
- **THEN** managed web and cron remain unstarted, Caddy is not admitted, and diagnostics direct the operator to the failed prerequisite

#### Scenario: Stale init completion is insufficient
- **WHEN** the selected image or effective application target changes since the last successful init
- **THEN** managed startup establishes successful initialization for the current image and target before admitting services
- **AND** a successful one-off upgrade cannot stand in for regular init completion

#### Scenario: Init is stopped while a child is active
- **WHEN** init receives SIGTERM during a managed child operation
- **THEN** it stops dispatch, signals and reaps the active child group before releasing its exclusions, exits nonzero and publishes no completion

### Requirement: Managed operations use a validated deployment generation
The launcher SHALL accept only supported project-scoped startup, lifecycle, upgrade and recovery operations. It SHALL validate the ordered files and profiles, refuse conflicting implicit inputs and arbitrary passthrough, and use the saved canonical model.

#### Scenario: Model validation requires all managed roles
- **WHEN** the launcher renders the managed project, including inactive optional services for validation
- **THEN** it verifies distinct selectors for init, web and cron and rejects inconsistent scheduler flags before hooks or writes

#### Scenario: Unsupported host or store is refused
- **WHEN** the operator cannot establish a local rootful daemon on the same filesystem with a verified read-only bind, or cannot establish a private, safe, operator-owned persistent store
- **THEN** the launcher refuses before deployment actions without repairing permissions, escalating privileges or switching stores

#### Scenario: Concurrent actions on a project are refused
- **WHEN** another launcher holds the exclusive project lock, even with different files or profiles
- **THEN** the contender fails immediately without deployment changes
- **AND** the lock is retained across the whole action and cleanup, its file and project directory survive container removal, and reacquisition after interruption requires a fresh writer census

#### Scenario: Managed actions preserve unrelated services and recovery state
- **WHEN** an operator starts or recreates a selected managed deployment with only the supported optional scheduler and proxy profiles
- **THEN** startup targets web with its managed init and bundled database dependencies and enables only the selected optional services, without starting unrelated workloads or recreating a running database
- **AND** stop drains proxy, cron, web and regular init in that order without starting missing containers; removal affects only those stopped regular containers and retains the database, volumes, networks and unrelated services
- **AND** active one-offs are identified individually, and upgrade releases only the recorded application set after verification

#### Scenario: Supported Compose versions replay the selected deployment
- **WHEN** the launcher runs on the minimum supported Compose version or the current verification version with ordered overrides and selected profiles
- **THEN** the canonical model preserves that selection for validation, one-off operations, startup, recreation and stop

#### Scenario: Containers retain their own reference generation
- **WHEN** a container restarts or stops, or a new managed startup replaces it
- **THEN** retained containers keep their original read-only reference and replacements receive a newly validated generation
- **AND** cleanup removes only verified unreferenced generations after considering stopped and one-off containers and preserving recovery inputs

#### Scenario: Unsupported inputs or failed generation cannot authorize writes
- **WHEN** a request is unsupported, inputs change before dispatch, or a generation is missing, stale or invalid for this invocation
- **THEN** the launcher refuses before invoking a writer and does not reuse an older admission for a new launch

#### Scenario: A rollback request is refused
- **WHEN** an operator requests automated rollback through the managed launcher
- **THEN** the unsupported request is rejected without changing deployment state

### Requirement: Managed bootstrap credentials belong to init
The operator stack SHALL grant the bootstrap admin credential only to init. Web and cron SHALL receive the runtime credentials needed for their roles.

#### Scenario: Managed secret ownership is rendered
- **WHEN** the root stack is rendered with or without optional profiles
- **THEN** only init has the bootstrap admin password grant and corresponding credential input, and app runtime secrets retain valid file grants without plaintext values in Compose

### Requirement: Managed schema upgrades use a controlled operator path
Ordinary managed startup SHALL refuse pending schema migrations and direct the operator to an explicit upgrade. The documented path SHALL cover draining writers, verifying the matching backup, running init explicitly for the selected image, checking readiness and recovering the prior deployment if verification fails.

#### Scenario: Ordinary startup sees an older schema
- **WHEN** a selected application image requires migration of an existing managed database
- **THEN** ordinary startup does not migrate that database or admit the application roles and identifies the controlled upgrade path

#### Scenario: Explicit upgrade succeeds
- **WHEN** the operator invokes the public controlled upgrade against an older schema and preflight confirms writer drain, the matching recovery pair and verifier inputs
- **THEN** a dedicated one-off init applies required migrations from that image's installed migration directory within the validated procedure
- **AND** regular init for the same reference must succeed before a named one-off verifier checks readiness and retained state without published ports or reachable ingress before the recorded services resume

#### Scenario: Isolated verifier checks readiness and existing admin
- **WHEN** controlled upgrade verifies the selected web service before resuming traffic
- **THEN** the verifier publishes no ports and uses no network for SQLite or a fresh internal network shared only with the intended MariaDB database
- **AND** it proves internal readiness and denies default and proxy network peers by name and direct address where assigned
- **AND** every verifier, including one derived from legacy web, excludes bootstrap admin inputs, grants and aliases before the existing-admin credential enters privately over stdin
- **AND** inability to exclude access or run the stripped verifier blocks release
- **AND** failed login, unexpected reachability or uncertain isolation blocks release and requires verifier and temporary network cleanup

#### Scenario: Upgrade prerequisites cannot be established
- **WHEN** the operator cannot verify writer drain, the selected image and target, or the matching recovery pair and mandatory verifier inputs using the isolated restored copy
- **THEN** the procedure stops before schema mutation and identifies what must be resolved

#### Scenario: Failed upgrade keeps traffic closed
- **WHEN** migration fails, completion is uncertain, or verification or verifier cleanup fails
- **THEN** the upgrade exits nonzero, keeps application writers and traffic stopped, preserves the verified recovery pair and identifies the failed stage
- **AND** it directs the operator to manual recovery without retrying migration, restarting the prior image or automatically rolling back
- **AND** the existing manual restore procedure uses full SQLite restore or separately imports the MariaDB dump and restores the matching app state and keys; secrets-only restore performs neither MariaDB step

### Requirement: Controlled upgrade uses a recorded verification plan
Before schema writes, the operator SHALL confirm the matching recovery pair and required verifier inputs using an isolated scratch copy. Upgrade release SHALL require the selected image's expected revision, applicable existing key and canary checks, isolated readiness and existing-admin login. The operator SHALL confirm selected optional checks before migration.

#### Scenario: Mandatory evidence is verified before writes and before release
- **WHEN** the operator prepares and verifies a controlled upgrade
- **THEN** preflight confirms the pair, prior revision, key pairing, isolated readiness, existing administrator access and private credential input on the scratch copy without replacing live data or changing the saved archive
- **AND** after migration the verifier checks the selected image's expected head, applicable existing keys and canary, isolated readiness and fresh existing-admin login before traffic resumes

#### Scenario: Optional evidence is classified before login
- **WHEN** preflight prepares the upgrade verification plan
- **THEN** read-only inspection of drained state and effective configuration records each check as selected, available but unselected, or not applicable with a specific reason
- **AND** zero case-insensitive HOTP rows or no pre-migration nonempty signature candidate in the configured store makes the respective check not applicable; disabled effective signing makes new signatures not applicable
- **AND** failed inspection leaves availability unknown and unselected unless requested, never establishes absence and blocks migration if required

#### Scenario: Selected checks require usable upgrade inputs
- **WHEN** an operator selects next-HOTP authentication, historical signature verification or new signature verification
- **THEN** preflight confirms the usable enrollment and account, next valid code and any PIN; or the specific retained entry, verification key and working verification; or enabled signing, usable keys and a distinguishable auditable action without requiring historical rows, respectively
- **AND** preflight consumes no HOTP code, stores no codes, PINs or seeds, and does not enroll a token, enable signing or manufacture history to qualify production
- **AND** missing evidence, inputs or a reliable check blocks migration

#### Scenario: Selected verification failure keeps traffic closed
- **WHEN** a selected check fails, becomes unavailable or yields an indeterminate outcome after migration
- **THEN** traffic remains closed
- **AND** a new audit entry never substitutes for missing historical evidence, and a nonempty signature alone never establishes validity

#### Scenario: Unselected checks do not gate release
- **WHEN** an optional check is unselected, including due to absent enrollment, absent signed history or disabled signing
- **THEN** its status and specific absence reason, if applicable, are recorded and release can proceed once mandatory and any selected checks pass

#### Scenario: Seeded integration proves retained and new evidence
- **WHEN** disposable SQLite and MariaDB fixtures exercise the public upgrade from an older revision through traffic release
- **THEN** each fixture requires a pre-backup enrolled test HOTP with controlled counter state, retained signing keys and an identified signed audit entry
- **AND** after actual migration, mandatory verification and next HOTP authentication succeed, the identified historical signature verifies and a distinct new signed entry verifies before traffic release
- **AND** missing seed evidence fails the fixture

#### Scenario: Unseeded integration verifies the public upgrade
- **WHEN** disposable SQLite and MariaDB fixtures with no enrollment, no signed history and signing disabled exercise the public upgrade
- **THEN** the revision advances, mandatory checks pass, each absent optional check is explicitly recorded as not applicable and traffic is released

## MODIFIED Requirements

### Requirement: The scheduler service is part of the operator stack
The operator Compose stack SHALL offer an opt-in scheduler using the web image, app-state mount, keys, DB settings and secret files. Compose SHALL wait for healthy web and database services before starting cron. Initialization follows "Managed startup waits for successful initialization". Cron SHALL have a stable node identity, a two-minute stop grace, no audit rotation settings and no HTTP probe.

#### Scenario: The cron profile is opt-in
- **WHEN** an operator starts the operator compose stack without the cron profile
- **THEN** init runs and the web and database services start and no scheduler container is created

#### Scenario: Scheduler service is defined
- **WHEN** an operator starts the stack with the cron profile
- **THEN** a scheduler service from the same image starts with the web role's database settings and secret files

#### Scenario: The scheduler inherits the web role's data and keys
- **WHEN** the scheduler service starts in the operator stack
- **THEN** it sees the same app-state content and encryption keys as the web service, including a mount that already holds the web role's data

#### Scenario: The scheduler has a stable node identity and no HTTP probe
- **WHEN** the operator stack is rendered with the cron profile
- **THEN** the scheduler has a stable node name a periodic task can target, a node identity distinct from the web role, and the image's HTTP health probe disabled

#### Scenario: The scheduler carries no audit rotation settings
- **WHEN** the operator stack is rendered with the cron profile
- **THEN** none of the seven audit rotation environment settings appears on the scheduler service

#### Scenario: Stop grace period
- **WHEN** the scheduler service stops
- **THEN** it is given two minutes before the container runtime terminates it

#### Scenario: Database ordering
- **WHEN** web reports healthy but the database has yet to report healthy
- **THEN** Compose waits for the database to report healthy before starting the scheduler

#### Scenario: The inherited volume orders container start, not bootstrap
This legacy scenario title refers to the previous start-order gate.
- **WHEN** the shared mount is available while initialization or web readiness is pending
- **THEN** Compose keeps cron stopped until init succeeds and web reports healthy, even when the shared mount is available.

#### Scenario: Cold startup waits for healthy dependencies
- **WHEN** an operator starts the cron service and its dependencies from an uninitialized operator stack
- **THEN** Compose starts the scheduler only after both the database and the initialized web service report healthy, and the scheduler passes its own preflight before running tasks

#### Scenario: Warm startup reapplies dependency ordering
- **WHEN** an operator stops the initialized operator stack, keeps its data, and brings the cron service and its dependencies back up
- **THEN** Compose waits for both services to report healthy again before starting the scheduler, which can use the retained app state

#### Scenario: Slow initialization can be retried
- **WHEN** initialization has completed but web exhausts its health retry budget before reporting ready
- **THEN** Compose reports an unhealthy dependency and leaves the scheduler unstarted
- **AND** once web reports healthy, rerunning the same startup invocation starts the scheduler if both dependencies are healthy
- **AND** the operator instructions explain how to check health, wait and retry

#### Scenario: Failed initialization holds the scheduler
- **WHEN** managed init fails or web fails to become healthy
- **THEN** the scheduler does not start or run tasks
- **AND** the operator instructions direct the operator to init logs for initialization errors and to web logs for web errors and to Docker health state for probe output before retrying

#### Scenario: The gate follows the supported web listener
- **WHEN** the operator starts the cron profile with a supported default or custom HTTP bind or native TLS bind
- **THEN** Compose waits for a healthy status from the actual web listener before starting cron

#### Scenario: The documented cleanup stops the scheduler
- **WHEN** an operator runs the repository's documented cleanup target
- **THEN** web, cron and regular init are stopped along with any active proxy, and the operator is directed to detect and drain surviving one-offs by container ID

#### Scenario: Local run target stays single-service
- **WHEN** an operator runs the repository's local run target
- **THEN** only web starts as a long-lived application role after its prerequisites, and the README documents how to start the scheduler service separately

#### Scenario: The documented local scheduler start selects a built image
- **WHEN** an operator follows the documented local build and scheduler startup sequence from a clean checkout
- **THEN** Compose uses the image produced by the documented build for init, web and cron and starts cron after init succeeds and the healthy dependencies report ready

### Requirement: The operator stack persists shared application state
The root operator stack SHALL attach init, web and the opt-in scheduler to one explicitly declared persistent app-state mount. The default SHALL be project-scoped. The deployment SHALL preserve its existing project, service, database and proxy identities.

#### Scenario: Both roles resolve the same actual mount
- **WHEN** an operator enables the scheduler with the default volume or a deployment override for app state
- **THEN** init, web and the scheduler have the same effective mount destination and source and each sees the same application state and keys

#### Scenario: Existing deployment identities are preserved
- **WHEN** an operator renders the root stack with the existing project selection and enables or disables its optional profiles
- **THEN** the existing project and service identities and database and proxy volume names are preserved

#### Scenario: Fresh deployment initializes persistent state
- **WHEN** an operator starts a fresh root deployment on SQLite or MariaDB
- **THEN** web becomes ready with the configured admin, and the new persistent mount holds its bootstrap marker and keys and, on SQLite, its database

#### Scenario: Container replacement preserves existing app state
- **WHEN** an operator stops and starts, brings down and back up without requesting volume removal, or forcibly recreates an initialized root deployment on SQLite or MariaDB
- **THEN** the services reuse the selected app-state source with the original marker and keys and the existing admin can log in
- **AND** in fixtures seeded with token and signing evidence, the same enrolled HOTP token accepts the next valid code and historical and new audit signatures verify against the retained signing state

### Requirement: Legacy application state migration is documented
The deployment documentation SHALL provide a migration and rollback procedure for legacy anonymous mounts and operator bind mounts. The procedure SHALL preserve the source and matching database recovery point through verification and preserve the runtime ownership and permissions of the migrated state.

#### Scenario: Operator identifies and transfers the actual legacy mount
- **WHEN** an operator prepares to replace a legacy root deployment using an anonymous volume or a bind mount
- **THEN** the procedure identifies the actual source before container removal, drains all application writers before switching mounts, maps the recorded source or a verified offline copy to init, web and any scheduler, and verifies the effective sources match and the expected state is present before resuming normal operation

#### Scenario: Operator reattaches a legacy source directly
- **WHEN** the operator chooses direct reattachment of a verified legacy source
- **THEN** the procedure attaches that source to init, web and any scheduler without copying data

#### Scenario: Operator copies to an empty destination offline
- **WHEN** the operator chooses to copy app state offline
- **THEN** before copying the procedure verifies that the destination is distinct from the source, empty and under the operator's exclusive control, and mounts the source read-only for the copy

#### Scenario: Operator stops when the source or copy destination cannot be verified
- **WHEN** the source or its matching database is uncertain, or the destination for an offline copy is populated, inaccessible or cannot be verified as distinct, empty and exclusively controlled
- **THEN** the procedure directs the operator to stop before copying or starting any application writer, leaving both trees intact without clearing or merging files

#### Scenario: Operator retains the original state through verification
- **WHEN** the operator validates the migrated SQLite or MariaDB deployment or needs to reverse a failed cutover
- **THEN** the procedure retains the old app mount and matching database recovery point, checks the keys, marker, admin, an enrolled token and signed audit history on the migrated deployment, and describes how to reconnect the recorded source and matching database with the previous deployment configuration
