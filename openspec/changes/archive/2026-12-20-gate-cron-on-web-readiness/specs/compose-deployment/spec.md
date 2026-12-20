## MODIFIED Requirements

### Requirement: The privacyIDEA service reports readiness through compose
The operator and PostgreSQL example web services SHALL use the image's readiness probe with the same timing. The probe SHALL report web readiness without controlling the web container's own startup or restart. Compose SHALL use the status to order services that depend on healthy web.

#### Scenario: The privacyIDEA development stack declares the probe
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** `pi` declares a `healthcheck` whose command is `/usr/local/bin/privacyidea_healthcheck.sh`, with interval `30s`, timeout `5s`, retries `3` and start period `30s`

#### Scenario: The documented example stack declares the probe
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** `privacyidea` declares the same `healthcheck` command and settings

#### Scenario: The compose probe matches the image probe
- **WHEN** a rendered compose file and the image's `Config.Healthcheck` are compared
- **THEN** both invoke `/usr/local/bin/privacyidea_healthcheck.sh` with interval 30 seconds, timeout 5 seconds, 3 retries and a start period of 30 seconds, after the inspect durations are normalised from nanoseconds

#### Scenario: Compose consumes the web readiness report
- **WHEN** Compose starts the operator scheduler or the optional proxy
- **THEN** it waits for the web container to report healthy before starting the dependent service

### Requirement: The scheduler service is part of the operator stack
The operator Compose stack SHALL offer an opt-in scheduler using the web image, app-state mount, keys, DB settings and secret files. Compose SHALL wait for healthy web and database services before starting cron. Web SHALL own initialization. Cron SHALL have a stable node identity, a two-minute stop grace, no audit rotation settings and no HTTP probe.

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
- **WHEN** web reports healthy but the database has yet to report healthy
- **THEN** Compose waits for the database to report healthy before starting the scheduler

#### Scenario: The inherited volume orders container start, not bootstrap
This legacy scenario title refers to the previous start-order gate.
- **WHEN** the web container has started and shares app state with cron while bootstrap is still in progress
- **THEN** Compose keeps cron stopped until web reports healthy, even when the shared mount is available.

#### Scenario: Cold startup waits for healthy dependencies
- **WHEN** an operator starts the cron service and its dependencies from an uninitialized operator stack
- **THEN** Compose starts the scheduler only after both the database and the initialized web service report healthy, and the scheduler passes its own preflight before running tasks

#### Scenario: Warm startup reapplies dependency ordering
- **WHEN** an operator stops the initialized operator stack, keeps its data, and brings the cron service and its dependencies back up
- **THEN** Compose waits for both services to report healthy again before starting the scheduler, which can use the retained app state

#### Scenario: Slow initialization can be retried
- **WHEN** the database is healthy and web exhausts its health retry budget while initialization is still progressing
- **THEN** Compose reports an unhealthy dependency and leaves the scheduler unstarted
- **AND** once web reports healthy, rerunning the same startup invocation starts the scheduler if both dependencies are healthy
- **AND** the operator instructions explain how to check health, wait and retry

#### Scenario: Failed initialization holds the scheduler
- **WHEN** web initialization fails before the web service reports healthy
- **THEN** the scheduler does not start or run tasks
- **AND** the operator instructions direct the operator to web logs for initialization errors and to Docker health state for probe output before retrying

#### Scenario: The gate follows the supported web listener
- **WHEN** the operator starts the cron profile with a supported default or custom HTTP bind or native TLS bind
- **THEN** Compose waits for a healthy status from the actual web listener before starting cron

#### Scenario: The documented cleanup stops the scheduler
- **WHEN** an operator runs the repository's documented cleanup target
- **THEN** the scheduler service is stopped with the web and database services and no scheduler process keeps the data directory locked

#### Scenario: Local run target stays single-service
- **WHEN** an operator runs the repository's local run target
- **THEN** only the web role starts, and the README documents how to start the scheduler service separately

#### Scenario: The documented local scheduler start selects a built image
- **WHEN** an operator follows the documented local build and scheduler startup sequence from a clean checkout
- **THEN** Compose uses the image produced by the documented build for both web and cron and starts cron after both dependencies report healthy
