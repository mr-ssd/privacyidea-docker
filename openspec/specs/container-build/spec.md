# container-build Specification

## Purpose

Defines how the privacyIDEA container image is built and what the resulting runtime image guarantees to operators who pull and run it.

## Requirements

### Requirement: Image build resolves the privacyIDEA version
The image SHALL build in two stages from the digest-pinned `python:3.14-slim` base, installing privacyIDEA from PyPI into `/opt/privacyidea`; an empty or `main` `PI_VERSION` SHALL resolve to the newest PyPI release, and any other value SHALL be installed exactly.

#### Scenario: Build with the default version
- **WHEN** `PI_VERSION` is empty or `main`
- **THEN** the builder installs the newest privacyIDEA release published on PyPI

#### Scenario: Build with a requested version
- **WHEN** `PI_VERSION` names a release such as `3.14`
- **THEN** the builder installs exactly that privacyIDEA version and fails the build when it cannot be resolved

#### Scenario: Upstream requirements fall back to the minor tag
- **WHEN** the upstream tag `v<version>` has no `requirements.txt`
- **THEN** the builder retries `v<major.minor>` and fails the build when that file is also missing

### Requirement: Runtime image runs non-root behind tini
The runtime image SHALL run as the user `nobody` with `/opt/privacyidea` as workdir, SHALL start `/usr/bin/tini` as PID 1 with the entrypoint script, and SHALL declare port `8080/tcp` and the `/data/privacyidea` volume.

#### Scenario: Inspect image metadata
- **WHEN** the built image is inspected
- **THEN** its user is `nobody`, its workdir is `/opt/privacyidea`, its entrypoint is tini with the entrypoint script, port 8080 is exposed and `/data/privacyidea` is a volume

#### Scenario: Writable runtime paths are owned by the runtime user
- **WHEN** the runtime image is built
- **THEN** `/data/privacyidea`, `/etc/privacyidea` and `/var/log/privacyidea` are owned by `nobody`
