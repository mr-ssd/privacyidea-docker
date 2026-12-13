# container-startup Specification

## Purpose

Defines what the container does from process start until privacyIDEA serves requests, so operators can rely on hook order, bootstrap-once behaviour, TLS selection and graceful shutdown.

## Requirements

### Requirement: Lifecycle hooks run in a fixed order
On every start the entrypoint SHALL select the mount directory, source `pre-configure` hooks, then `pre-startup` hooks, then source the configuration script, then start privacyIDEA. Hooks SHALL be sourced into the entrypoint shell under `set -e`.

#### Scenario: Hooks run before configuration
- **WHEN** scripts exist under `/usr/local/privacyidea/scripts/pre-configure` or `pre-startup`
- **THEN** they run in sorted order before configuration and before privacyIDEA starts

#### Scenario: A failing hook aborts startup
- **WHEN** a hook returns a non-zero status or calls `exit`
- **THEN** container startup stops instead of serving privacyIDEA

#### Scenario: Mount directory selection
- **WHEN** `/etc/privacyidea/mount` exists
- **THEN** it becomes `PI_MOUNT_DIR`; otherwise `/mnt/privacyidea` is used

### Requirement: Startup hands off to gunicorn with exec
The entrypoint SHALL replace itself with gunicorn through `exec`, so gunicorn is a direct child of tini and receives Docker's SIGTERM for a graceful shutdown.

#### Scenario: Container is stopped
- **WHEN** the container receives SIGTERM
- **THEN** gunicorn receives the signal directly and shuts down gracefully through tini

#### Scenario: TLS files are mounted
- **WHEN** both `/etc/privacyidea/server.key` and `/etc/privacyidea/server.crt` exist
- **THEN** gunicorn serves HTTPS on `GUNICORN_BIND`, or on `0.0.0.0:$PI_SSLPORT` when `GUNICORN_BIND` is unset

#### Scenario: TLS files are absent
- **WHEN** either TLS file is missing
- **THEN** gunicorn serves plain HTTP on its configured bind and no TLS port is bound

### Requirement: Bootstrap runs once per data directory
The container SHALL run privacyIDEA bootstrap — tables, keys and the admin user — only when the bootstrap marker is absent and `PI_SKIP_BOOTSTRAP` is not true; it SHALL treat itself as initialized after a first bootstrap or when bootstrap is skipped, and SHALL run the schema upgrade when `PI_AUTO_UPDATE=true` and it is initialized.

#### Scenario: First start
- **WHEN** the bootstrap marker is absent in `${PI_DATA_DIR}` and `PI_SKIP_BOOTSTRAP` is not true
- **THEN** tables, keys and the admin user are created, the marker is written, and the container is treated as initialized for the rest of that start

#### Scenario: Restart of an initialized container
- **WHEN** the bootstrap marker is present
- **THEN** bootstrap is skipped and existing credentials and keys are left unchanged

#### Scenario: Bootstrap is forced off
- **WHEN** `PI_SKIP_BOOTSTRAP=true`
- **THEN** bootstrap does not run, including on the first start, and the container is treated as initialized

#### Scenario: Schema upgrade after a first bootstrap
- **WHEN** `PI_AUTO_UPDATE=true` and bootstrap just ran in this start because the marker was absent
- **THEN** the schema upgrade runs even though no marker existed when the container started

#### Scenario: Schema upgrade when bootstrap is skipped
- **WHEN** `PI_AUTO_UPDATE=true` and `PI_SKIP_BOOTSTRAP=true`
- **THEN** the schema upgrade runs without a pre-existing marker

#### Scenario: Schema upgrade on restart
- **WHEN** `PI_AUTO_UPDATE=true` and the bootstrap marker is present
- **THEN** the schema upgrade runs before gunicorn starts
