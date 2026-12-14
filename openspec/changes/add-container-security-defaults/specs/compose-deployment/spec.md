# compose-deployment Specification

## ADDED Requirements

### Requirement: Services refuse privilege escalation
Every service in an operator-facing compose file SHALL declare `security_opt: ["no-new-privileges:true"]`, so no process in it can gain privileges through a setuid binary or a file capability.

#### Scenario: The privacyIDEA development stack refuses escalation
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** `pi`, `pi-db`, `wp` and `wp-db` each declare `security_opt: ["no-new-privileges:true"]`

#### Scenario: The documented example stack refuses escalation
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** `privacyidea` and `postgresql` each declare `security_opt: ["no-new-privileges:true"]`

#### Scenario: A service is added without the refusal
- **WHEN** a service in an operator-facing compose file declares no `security_opt` entry carrying `no-new-privileges:true`
- **THEN** the declared compose hardening check exits non-zero naming the file and the service

### Requirement: The repository image's service drops every capability
A service that runs the image built from this repository's Dockerfile SHALL declare `cap_drop: ["ALL"]`, because privacyIDEA runs as the unprivileged `nobody` user and needs no Linux capability. A service that runs a third-party image SHALL keep its image's default capability set, and the exception set SHALL be exactly the third-party services the file defines, so a newly added service cannot inherit an exception silently.

#### Scenario: The privacyIDEA development stack drops every capability
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** `pi` declares `cap_drop: ["ALL"]` and `pi-db`, `wp` and `wp-db` declare no capability drop

#### Scenario: The documented example stack drops every capability
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** `privacyidea` declares `cap_drop: ["ALL"]` and `postgresql` declares no capability drop

#### Scenario: The hardened privacyIDEA service still serves
- **WHEN** a container started from the image with all capabilities dropped and `no-new-privileges` set has finished bootstrapping
- **THEN** it runs as `nobody` and answers `/healthz/readyz` with HTTP 200 and status `ready`

#### Scenario: A capability-drop exception is widened
- **WHEN** a service outside the named third-party set omits its capability drop, or a named third-party service gains one
- **THEN** the declared compose hardening check exits non-zero naming the file and the service

### Requirement: Container logs are rotated per service
Every service in an operator-facing compose file SHALL use the `json-file` logging driver with `max-size: "10m"` and `max-file: "5"`, so a long-running stack retains at most five 10 MB log files per container instead of growing until the host disk fills. The bound SHALL be declared per service rather than inferred from a host or daemon default.

#### Scenario: The privacyIDEA development stack bounds its logs
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** each of `pi`, `pi-db`, `wp` and `wp-db` declares the `json-file` driver with `max-size: "10m"` and `max-file: "5"`

#### Scenario: The documented example stack bounds its logs
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** each of `privacyidea` and `postgresql` declares the `json-file` driver with `max-size: "10m"` and `max-file: "5"`

#### Scenario: A service loses one logging option
- **WHEN** a service in an operator-facing compose file declares the `json-file` driver without `max-size` or `max-file`, or with a different value
- **THEN** the declared compose hardening check exits non-zero naming the file and the service

### Requirement: The privacyIDEA service reports readiness through compose
The `pi` service in `docker-compose.yml` and the `privacyidea` service in the example stack SHALL declare a `healthcheck` that runs `curl` against `http://127.0.0.1:8080/healthz/readyz` with an interval of 30 seconds, a timeout of 5 seconds, 3 retries and a start period of 30 seconds, so Compose reports the service healthy only while privacyIDEA answers readiness. The probe SHALL observe readiness only and SHALL NOT gate startup or restart the container.

#### Scenario: The privacyIDEA development stack declares the probe
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** `pi` declares a `healthcheck` whose command runs `curl` against `http://127.0.0.1:8080/healthz/readyz`, with interval `30s`, timeout `5s`, retries `3` and start period `30s`

#### Scenario: The documented example stack declares the probe
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** `privacyidea` declares the same `healthcheck` command and settings

#### Scenario: The probe reports a serving container
- **WHEN** a container started from the image has bootstrapped and serves readiness
- **THEN** the probe exits zero and the service is reported healthy within the start period plus the retry budget

#### Scenario: The container is still bootstrapping
- **WHEN** the container has not yet bound port 8080
- **THEN** the probe exits non-zero and the service is reported starting rather than unhealthy during the start period

### Requirement: The compose hardening contract is checked in CI
A declared repository check SHALL render every operator-facing compose file and SHALL fail, naming the file, the service and the failed setting, when a service loses its privilege-escalation refusal, its capability drop, either bounded logging option or its readiness healthcheck. Pull-request CI SHALL run that check.

#### Scenario: A hardening setting is removed
- **WHEN** an operator-facing compose file loses a `cap_drop`, a `security_opt` entry, a logging option or a `healthcheck` for a service that must carry it
- **THEN** the declared check exits non-zero and names the file, the service and the setting

#### Scenario: The compose contract holds
- **WHEN** every operator-facing compose file carries the capability drop, privilege-escalation refusal, bounded logging and readiness healthcheck the requirements define
- **THEN** the declared check exits zero

#### Scenario: An excluded third-party service is hardened anyway
- **WHEN** a named third-party service gains a capability drop its entrypoint cannot start with
- **THEN** the declared check exits non-zero naming the file and the service
