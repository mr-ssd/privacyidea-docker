# container-startup Specification

## MODIFIED Requirements

### Requirement: Lifecycle hooks run in a fixed order
On every start of the web role the entrypoint SHALL select the mount directory, source `pre-configure` hooks, then `pre-startup` hooks, then source the configuration script, then start privacyIDEA. The scheduler role SHALL select no mount directory and SHALL NOT run the `pre-configure` or `pre-startup` hooks. Hooks SHALL be sourced into the entrypoint shell under `set -e`.

#### Scenario: Hooks run before configuration
- **WHEN** scripts exist under `/usr/local/privacyidea/scripts/pre-configure` or `pre-startup`
- **THEN** they run in sorted order before configuration and before privacyIDEA starts

#### Scenario: A failing hook aborts startup
- **WHEN** a hook returns a non-zero status or calls `exit`
- **THEN** container startup stops instead of serving privacyIDEA

#### Scenario: Mount directory selection
- **WHEN** `/etc/privacyidea/mount` exists
- **THEN** it becomes `PI_MOUNT_DIR`; otherwise `/mnt/privacyidea` is used

#### Scenario: Scheduler role runs no operator hooks
- **WHEN** the container starts with `PI_CRON_MODE=true` and hook scripts exist
- **THEN** neither the `pre-configure` nor the `pre-startup` hooks run, so the web role's hooks never execute a second time from the scheduler container

### Requirement: Startup hands off to gunicorn with exec
For the web role the entrypoint SHALL replace itself with gunicorn through `exec`, so gunicorn is a direct child of tini and receives Docker's SIGTERM for a graceful shutdown; audit rotation SHALL run only after the web gate has passed and inside that worker lifecycle, never as a sibling process of gunicorn. For the scheduler role it SHALL replace itself with the scheduler process through `exec`, so the scheduler is a direct child of tini and receives SIGTERM.

#### Scenario: Container is stopped
- **WHEN** the web role receives SIGTERM
- **THEN** gunicorn receives the signal directly and shuts down gracefully through tini

#### Scenario: TLS files are mounted
- **WHEN** both `/etc/privacyidea/server.key` and `/etc/privacyidea/server.crt` exist
- **THEN** gunicorn serves HTTPS on `GUNICORN_BIND`, or on `0.0.0.0:$PI_SSLPORT` when `GUNICORN_BIND` is unset

#### Scenario: TLS files are absent
- **WHEN** either TLS file is missing
- **THEN** gunicorn serves plain HTTP on its configured bind and no TLS port is bound

#### Scenario: Scheduler role is stopped
- **WHEN** the scheduler role receives SIGTERM
- **THEN** the scheduler receives the signal directly through tini and exits after the task it is running, if any, completes

#### Scenario: A failed web gate starts no rotation
- **WHEN** a hook, the configuration render, bootstrap, the schema upgrade or the encryption-key canary gate refuses startup
- **THEN** startup stops before gunicorn starts, no rotation timer starts and no audit rotation runs

#### Scenario: Worker lifecycle owns rotation
- **WHEN** the web gate passes over the HTTP or the TLS path with an existing file-backed SQLite audit destination
- **THEN** the entrypoint execs gunicorn directly, it serves requests, and the rotation timer and its drain run inside its worker lifecycle

#### Scenario: External audit destination starts no rotation timer
- **WHEN** the web gate passes with an external (non-SQLite) audit destination
- **THEN** the entrypoint execs gunicorn directly, the workers serve HTTP, no rotation timer starts, and each eligible worker logs the refusal pair
