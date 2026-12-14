# compose-deployment Specification

## ADDED Requirements

### Requirement: Services refuse privilege escalation and privileged mode
Every service in an operator-facing compose file SHALL declare `security_opt: ["no-new-privileges:true"]`, and no service in one SHALL set `privileged: true`, so no process in it can gain privileges through a setuid binary, a file capability or Docker's privileged mode.

#### Scenario: The privacyIDEA development stack refuses escalation
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** `pi`, `pi-db`, `wp` and `wp-db` each declare `security_opt: ["no-new-privileges:true"]` and none declares `privileged: true`

#### Scenario: The documented example stack refuses escalation
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** `privacyidea` and `postgresql` each declare `security_opt: ["no-new-privileges:true"]` and neither declares `privileged: true`

#### Scenario: A service is added without the refusal or in privileged mode
- **WHEN** a service in an operator-facing compose file declares no `security_opt` entry carrying `no-new-privileges:true`, or sets `privileged: true`
- **THEN** the declared compose hardening check exits non-zero naming the file and the service

### Requirement: Services drop every capability and add none
Every service in an operator-facing compose file SHALL declare `cap_drop: ["ALL"]`, except the named, measured exceptions in "The capability-drop exceptions are named", which MAY omit the drop. No service SHALL declare a `cap_add` entry, the named exceptions included; a service that needs a capability SHALL amend this requirement in the change that records the need and its evidence. A service that runs an image built from this repository's Dockerfile SHALL always drop every capability.

#### Scenario: The privacyIDEA development stack drops every capability
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** `pi` declares `cap_drop: ["ALL"]`, only `pi-db`, `wp` and `wp-db` may omit the drop, and no service declares `cap_add`

#### Scenario: The documented example stack drops every capability
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** `privacyidea` declares `cap_drop: ["ALL"]`, only `postgresql` may omit the drop, and neither service declares `cap_add`

#### Scenario: A capability addition is rejected
- **WHEN** a service in an operator-facing compose file declares a `cap_add` entry, or a service outside the named exceptions declares no `cap_drop: ["ALL"]`
- **THEN** the declared compose hardening check exits non-zero naming the file and the service

### Requirement: The capability-drop exceptions are named
Only these file, service and image combinations MAY retain the image's default capability set: `docker-compose.yml` `pi-db` and `wp-db` on `mariadb:10.11`, `docker-compose.yml` `wp` on `wordpress:6`, and `example/docker-compose-posgresql.yml` `postgresql` on `postgres:14`, each observed to fail its entrypoint with every capability dropped. No other service SHALL omit its capability drop.

#### Scenario: The named exceptions are the only services without a drop
- **WHEN** the operator-facing compose files are rendered
- **THEN** only the named combinations `pi-db`, `wp`, `wp-db` and `postgresql` may omit the drop, no service outside that set omits it, and every service declares no `cap_add`

#### Scenario: An unlisted service appears without a drop
- **WHEN** a compose service that is not one of the named exceptions declares neither `cap_drop: ["ALL"]` nor a capability drop that removes every capability
- **THEN** the declared compose hardening check exits non-zero naming the file and the service

### Requirement: Capability exceptions come from evidence, not image origin
A named exception MAY declare `cap_drop: ["ALL"]` itself when the change that does so records the service starting under the drop, and the check SHALL accept either form for those combinations. An exception SHALL NOT be inferred from image origin, and a new service SHALL either drop every capability or carry a reviewed, measured exception.

#### Scenario: An exception may drop every capability with recorded evidence
- **WHEN** a named exception declares `cap_drop: ["ALL"]` in a change that records the service starting under it
- **THEN** the declared check accepts the service, and the recorded observation is what justifies the drop

#### Scenario: A new third-party service is not exempt by its image
- **WHEN** a service is added on an image the repository has not measured, without a capability drop and without a recorded exception
- **THEN** the declared check exits non-zero naming the file and the service, whatever the service's image

### Requirement: Container logs are rotated per service
Every service in `docker-compose.yml` and `example/docker-compose-posgresql.yml` SHALL use the `json-file` logging driver with `max-size: "10m"` and `max-file: "5"`, so a long-running stack retains at most five 10 MB log files per container instead of growing until the host disk fills. The bound SHALL be declared per service rather than inferred from a host or daemon default.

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
The `pi` service in `docker-compose.yml` and the `privacyidea` service in the example stack SHALL declare a `healthcheck` that runs `/usr/local/bin/privacyidea_healthcheck.sh` with an interval of 30 seconds, a timeout of 5 seconds, 3 retries and a start period of 30 seconds, matching the image's `HEALTHCHECK` so a rendered stack and a standalone container report readiness the same way. The probe SHALL observe readiness only and SHALL NOT gate startup or restart the container.

#### Scenario: The privacyIDEA development stack declares the probe
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** `pi` declares a `healthcheck` whose command is `/usr/local/bin/privacyidea_healthcheck.sh`, with interval `30s`, timeout `5s`, retries `3` and start period `30s`

#### Scenario: The documented example stack declares the probe
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** `privacyidea` declares the same `healthcheck` command and settings

#### Scenario: The compose probe matches the image probe
- **WHEN** a rendered compose file and the image's `Config.Healthcheck` are compared
- **THEN** both invoke `/usr/local/bin/privacyidea_healthcheck.sh` with interval 30 seconds, timeout 5 seconds, 3 retries and a start period of 30 seconds, after the inspect durations are normalised from nanoseconds

### Requirement: The compose hardening check inventories every compose file
The declared check SHALL inventory every tracked YAML file whose basename contains `compose` at any depth, case-insensitively, and SHALL match basenames only, never directory names. It SHALL require `docker-compose.yml` and `example/docker-compose-posgresql.yml`, SHALL classify only `docker-compose-test.yml` as the CI fixture, and SHALL fail closed, naming the path, on an unclassified candidate or an inventory error.

#### Scenario: An unclassified compose file is refused
- **WHEN** a tracked YAML file whose basename contains `compose` is neither one of the two required files nor the excluded fixture
- **THEN** the declared check exits non-zero naming that path and does not treat it as absent

#### Scenario: An inventory error is refused
- **WHEN** the check cannot list the tracked files
- **THEN** the declared check exits non-zero with that error instead of reporting success

### Requirement: The compose hardening check enforces the service policy
The check SHALL render each required compose file and SHALL fail closed, naming the path, the service where applicable and the failed rule, on a render error, a missing service the policy names, or any service that violates the escalation, capability, logging or readiness requirements. Pull-request CI SHALL run it.

#### Scenario: A render error is refused
- **WHEN** a required compose file fails to render
- **THEN** the declared check exits non-zero naming the file and the render error

#### Scenario: A missing expected service is refused
- **WHEN** a required operator-facing compose file renders without one of the services the policy names
- **THEN** the declared check exits non-zero naming the file and the missing service

#### Scenario: A policy violation is refused
- **WHEN** a required compose file renders a service that loses its escalation refusal, its capability drop, a logging option or its readiness healthcheck, or gains a capability addition or privileged mode
- **THEN** the declared check exits non-zero naming the path, the service and the failed rule

#### Scenario: The compose contract holds
- **WHEN** every required compose file renders the escalation refusal, the capability drop or its named exception, the bounded logging and the readiness healthcheck the requirements define
- **THEN** the declared check exits zero
