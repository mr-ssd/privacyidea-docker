# compose-deployment Specification

## MODIFIED Requirements

### Requirement: Compose stacks carry no plaintext secret values
The repository's operator-facing compose files SHALL deliver every secret as a mounted secret file referenced through a top-level `secrets:` block and a `*_FILE` variable, so that `docker compose config` renders only file paths and `/run/secrets/*` references and never a secret value. This applies to the privacyIDEA stack, its database, the WordPress stack and its database, and the documented example stack.

#### Scenario: privacyIDEA stack is rendered
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** no privacyIDEA secret key, pepper, database password or admin password appears as a value, and each is referenced only through `secrets:` and a `*_FILE` variable

#### Scenario: WordPress stack is rendered
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** no WordPress or WordPress database password appears as a value, and each is referenced only through `secrets:` and a `*_FILE` variable

#### Scenario: Documented example is rendered
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** no database, secret key, pepper or admin password appears as a value, and each is referenced only through `secrets:` and a `*_FILE` variable

#### Scenario: Scheduler service is rendered
- **WHEN** `docker compose --profile cron config` renders `docker-compose.yml`
- **THEN** the scheduler service receives each secret only through `secrets:` and a `*_FILE` variable, exactly like the web service

### Requirement: The compose secret contract is checked in CI
A declared repository check SHALL fail when an operator-facing compose file renders a plaintext secret value or loses a `secrets:` or `*_FILE` reference, and pull-request CI SHALL run that check.

#### Scenario: A plaintext secret is reintroduced
- **WHEN** a supported secret is put back into a compose file as an inline value
- **THEN** the declared check exits non-zero and names the file

#### Scenario: The compose contract holds
- **WHEN** every operator-facing compose file delivers its secrets through secret files
- **THEN** the declared check exits zero

#### Scenario: The scheduler service is covered
- **WHEN** `docker compose --profile cron config` renders `docker-compose.yml` and a supported secret appears inline in the scheduler service
- **THEN** the declared check exits non-zero and names the compose file

## ADDED Requirements

### Requirement: The scheduler service is part of the operator stack
The operator compose stack SHALL define a scheduler service from the same image behind an opt-in `cron` profile. It SHALL reuse the web service's data volume and keys, receive the same database settings and secret files, carry no audit rotation settings, keep a two-minute stop grace period, the healthy-database dependency, a stable node identity and no HTTP health probe. Compose starts it after the `pi` container is running, not after its bootstrap.

#### Scenario: The cron profile is opt-in
- **WHEN** an operator starts the operator compose stack without the `cron` profile
- **THEN** the web and database services start and no scheduler container is created

#### Scenario: Scheduler service is defined
- **WHEN** an operator starts the stack with the `cron` profile
- **THEN** a scheduler service from the same image starts with the web role's database settings and secret files

#### Scenario: The scheduler inherits the web role's data and keys
- **WHEN** the scheduler service starts in the operator stack
- **THEN** it sees the same `/data/privacyidea` content and encryption keys as the web service, including a volume that already holds the web role's data

#### Scenario: The scheduler has a stable node identity and no HTTP probe
- **WHEN** the operator stack is rendered with the `cron` profile
- **THEN** the scheduler has a stable node name a periodic task can target, a node identity distinct from the web role, and the image's HTTP health probe disabled

#### Scenario: The scheduler carries no audit rotation settings
- **WHEN** the operator stack is rendered with the `cron` profile
- **THEN** none of the seven `PI_CRON_AUDIT_*` variables appears on the scheduler service

#### Scenario: Stop grace period
- **WHEN** the scheduler service stops
- **THEN** it is given two minutes before the container runtime terminates it

#### Scenario: Database ordering
- **WHEN** the operator stack starts
- **THEN** the scheduler service starts only after the database reports healthy, as the web service does

#### Scenario: The inherited volume orders container start, not bootstrap
- **WHEN** the scheduler service starts before the web role has completed bootstrap on the inherited volume
- **THEN** it runs no task and exits non-zero reporting that the web bootstrap is incomplete, and it starts normally on a later attempt

#### Scenario: The documented cleanup stops the scheduler
- **WHEN** an operator runs the repository's documented cleanup target
- **THEN** the scheduler service is stopped with the web and database services and no scheduler process keeps the data directory locked

#### Scenario: Local run target stays single-service
- **WHEN** an operator runs the repository's local run target
- **THEN** only the web role starts, and the README documents how to start the scheduler service separately

### Requirement: The web service owns audit rotation settings and its stop grace
The operator compose stack SHALL put the seven `PI_CRON_AUDIT_*` variables on the `pi` service only, with an absent variable left unset rather than blank, and SHALL give `pi` a two-minute stop grace period. A deployment that never enables the `cron` profile SHALL still carry the audit settings and run rotation.

#### Scenario: Audit settings are on the web service
- **WHEN** the operator stack is rendered
- **THEN** the `pi` service carries the audit rotation settings and a two-minute stop grace period

#### Scenario: Absent and blank stay distinct
- **WHEN** an operator leaves one `PI_CRON_AUDIT_*` variable out of the environment and supplies another as an empty string
- **THEN** the rendered stack leaves the first variable unset and keeps the second explicitly blank, so the server can distinguish absent from invalid

#### Scenario: Rotation works without the scheduler
- **WHEN** an operator runs only the web and database services without the `cron` profile
- **THEN** the web service carries its audit settings and runs audit rotation on its schedule
