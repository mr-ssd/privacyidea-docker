# container-build Specification

## ADDED Requirements

### Requirement: The runtime image declares a readiness healthcheck
The runtime image SHALL declare a `HEALTHCHECK` that runs `curl -fsS --max-time 5 http://127.0.0.1:8080/healthz/readyz` as the unprivileged runtime user, with an interval of 30 seconds, a timeout of 5 seconds, 3 retries and a start period of 30 seconds. The probe SHALL observe readiness only: it SHALL NOT replace the entrypoint, gate startup, restart the container or alter the `exec` handoff to gunicorn, and `curl` SHALL remain installed as the probe it is declared for.

#### Scenario: Image metadata declares the probe
- **WHEN** an image built from this repository is inspected
- **THEN** its `Config.Healthcheck` carries the `curl` command for `http://127.0.0.1:8080/healthz/readyz` with interval `30s`, timeout `5s`, retries `3` and start period `30s`

#### Scenario: The probe runs as the runtime user
- **WHEN** the probe runs inside a container started from the image
- **THEN** it executes as `nobody` and succeeds against a container that serves readiness, with no additional capability or privilege

#### Scenario: A container that never serves readiness
- **WHEN** the container exits before privacyIDEA serves readiness, for example after a refused encryption-key check
- **THEN** the probe never reports healthy, and the container's own exit status and startup behaviour are unchanged

#### Scenario: The probe binary is missing
- **WHEN** the image no longer carries `curl`
- **THEN** the structure test fails on the missing probe binary in the same change that would remove it
