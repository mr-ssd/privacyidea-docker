## MODIFIED Requirements

### Requirement: The runtime image declares a readiness healthcheck
The runtime image SHALL ship `/usr/local/bin/privacyidea_healthcheck.sh` executable and SHALL declare a `HEALTHCHECK` that runs it with an interval of 30 seconds, a timeout of 5 seconds, 3 retries and a start period of 30 seconds. The probe SHALL report web readiness without replacing the entrypoint, controlling the web container's own startup or restart, or altering the `exec` handoff to Gunicorn. Dependent-service ordering follows the Compose deployment contract.

#### Scenario: Image metadata declares the probe
- **WHEN** an image built from this repository is inspected
- **THEN** `Config.Healthcheck` runs `/usr/local/bin/privacyidea_healthcheck.sh` with interval `30s`, timeout `5s`, retries `3` and start period `30s`

#### Scenario: The probe runs as the runtime user
- **WHEN** the probe runs inside a container started from the image with every capability dropped and `no-new-privileges` set
- **THEN** it executes as `nobody` and succeeds against a container that serves readiness, needing no capability and gaining none

#### Scenario: A container that never serves readiness
- **WHEN** the container refuses startup before gunicorn serves, for example after an encryption-key mismatch against the database canary
- **THEN** the probe never reports healthy, and the container exits with its own refusal status, 2 for the mismatch, unchanged by the probe

#### Scenario: The probe executable is missing
- **WHEN** the image no longer ships the probe script, or ships it without execute permission
- **THEN** the structure test fails naming the path, and every health status the image reports is a failed probe rather than a silent success
