## ADDED Requirements

### Requirement: The operator stack persists shared application state
The root operator stack SHALL attach web and the opt-in scheduler to one explicitly declared persistent app-state mount. The default SHALL be project-scoped. The deployment SHALL preserve its existing project, service, database and proxy identities.

#### Scenario: Both roles resolve the same actual mount
- **WHEN** an operator enables the scheduler with the default volume or a deployment override for app state
- **THEN** web and the scheduler have the same effective mount destination and source, and both see the same application state and keys

#### Scenario: Existing deployment identities are preserved
- **WHEN** an operator renders the root stack with the existing project selection and enables or disables its optional profiles
- **THEN** the existing project and service identities and database and proxy volume names are preserved

#### Scenario: Fresh deployment initializes persistent state
- **WHEN** an operator starts a fresh root deployment on SQLite or MariaDB
- **THEN** web becomes ready with the configured admin, and the new persistent mount holds its bootstrap marker and keys and, on SQLite, its database

#### Scenario: Container replacement preserves existing app state
- **WHEN** an operator stops and starts, brings down and back up without requesting volume removal, or forcibly recreates an initialized root deployment on SQLite or MariaDB
- **THEN** the services reuse the selected app-state source with the original marker and keys, the existing admin can log in, the same enrolled HOTP token accepts the next valid code, and the original and newly signed audit entries verify against the retained signing state

### Requirement: Legacy application state migration is documented
The deployment documentation SHALL provide a migration and rollback procedure for legacy anonymous mounts and operator bind mounts. The procedure SHALL preserve the source and matching database recovery point through verification and preserve the runtime ownership and permissions of the migrated state.

#### Scenario: Operator identifies and transfers the actual legacy mount
- **WHEN** an operator prepares to replace a legacy root deployment using an anonymous volume or a bind mount
- **THEN** the procedure identifies the actual source before container removal, drains both roles before switching mounts, maps the recorded source or a verified offline copy to both roles, and verifies the effective sources match and the expected state is present before resuming normal operation

#### Scenario: Operator reattaches a legacy source directly
- **WHEN** the operator chooses direct reattachment of a verified legacy source
- **THEN** the procedure attaches that source to both roles without copying data

#### Scenario: Operator copies to an empty destination offline
- **WHEN** the operator chooses to copy app state offline
- **THEN** before copying the procedure verifies that the destination is distinct from the source, empty and under the operator's exclusive control, and mounts the source read-only for the copy

#### Scenario: Operator stops when the source or copy destination cannot be verified
- **WHEN** the source or its matching database is uncertain, or the destination for an offline copy is populated, inaccessible or cannot be verified as distinct, empty and exclusively controlled
- **THEN** the procedure directs the operator to stop before copying or starting either writer, leaving both trees intact without clearing or merging files

#### Scenario: Operator retains the original state through verification
- **WHEN** the operator validates the migrated SQLite or MariaDB deployment or needs to reverse a failed cutover
- **THEN** the procedure retains the old app mount and matching database recovery point, checks the keys, marker, admin, an enrolled token and signed audit history on the migrated deployment, and describes how to reconnect the recorded source and matching database with the previous deployment configuration

## MODIFIED Requirements

### Requirement: The scheduler service is part of the operator stack
The operator compose stack SHALL define a scheduler service from the same image behind an opt-in cron profile. It SHALL share the web service's app-state mount and keys, receive the same database settings and secret files, carry no audit rotation settings, keep a two-minute stop grace period, the healthy-database dependency, a stable node identity and no HTTP health probe. It SHALL depend on the web container having started.

#### Scenario: The cron profile is opt-in
- **WHEN** an operator starts the operator compose stack without the cron profile
- **THEN** the web and database services start and no scheduler container is created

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
- **WHEN** the operator stack starts
- **THEN** the scheduler service starts only after the database reports healthy, as the web service does

#### Scenario: The inherited volume orders container start, not bootstrap
- **WHEN** the scheduler service starts after the web container has started but before web has completed bootstrap on the shared mount
- **THEN** it runs no task and exits non-zero reporting that the web bootstrap is incomplete, and it starts normally on a later attempt

#### Scenario: The documented cleanup stops the scheduler
- **WHEN** an operator runs the repository's documented cleanup target
- **THEN** the scheduler service is stopped with the web and database services and no scheduler process keeps the data directory locked

#### Scenario: Local run target stays single-service
- **WHEN** an operator runs the repository's local run target
- **THEN** only the web role starts, and the README documents how to start the scheduler service separately
