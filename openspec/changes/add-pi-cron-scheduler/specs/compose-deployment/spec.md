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

## ADDED Requirements

### Requirement: The scheduler service is part of the operator stack
The operator compose stack SHALL define a scheduler service from the same image behind an opt-in `cron` profile. It SHALL reuse the web service's data volume and keys, receive the same database settings and secret files, keep a two-minute stop grace period and the healthy-database dependency. Because the inherited volume orders no startup, the scheduler SHALL refuse until the web role's bootstrap is complete.

#### Scenario: The cron profile is opt-in
- **WHEN** an operator starts the operator compose stack without the `cron` profile
- **THEN** the web and database services start and no scheduler container is created

#### Scenario: Scheduler service is defined
- **WHEN** an operator starts the stack with the `cron` profile
- **THEN** a scheduler service from the same image starts with the web role's database settings and secret files

#### Scenario: The scheduler inherits the web role's data and keys
- **WHEN** the scheduler service starts in the operator stack
- **THEN** it sees the same `/data/privacyidea` content and encryption keys as the web service, including a volume that already holds the web role's data

#### Scenario: Stop grace period
- **WHEN** the scheduler service stops
- **THEN** it is given two minutes before the container runtime terminates it

#### Scenario: Database ordering
- **WHEN** the operator stack starts
- **THEN** the scheduler service starts only after the database reports healthy, as the web service does

#### Scenario: The inherited volume does not order startup
- **WHEN** the scheduler service starts before the web role has completed bootstrap on the inherited volume
- **THEN** it runs no task and reports that the web bootstrap is incomplete, and it starts normally on a later attempt

#### Scenario: Local run target stays single-service
- **WHEN** an operator runs the repository's local run target
- **THEN** only the web role starts, and the README documents how to start the scheduler service separately
