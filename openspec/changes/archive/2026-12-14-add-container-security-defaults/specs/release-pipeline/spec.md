# release-pipeline Specification

## MODIFIED Requirements

### Requirement: Pull requests run secret-free CI gates
Every pull request SHALL run hadolint at error level with its SARIF upload, shellcheck at error level, actionlint, the release-input tests, OpenSpec validation, a render-only compose hardening job, an image-free readiness probe behaviour job, and amd64 and arm64 build, structure, integration and installed-version tests with no secrets; each architecture's test job SHALL also compare the image healthcheck metadata with the rendered compose probes.

#### Scenario: Pull request gates run
- **WHEN** a pull request is opened or updated
- **THEN** every gate runs, the OpenSpec validation, compose hardening and readiness probe jobs included, on the architecture each declares, and a failed check is reported on the pull request

#### Scenario: Lint job holds only the permission it needs
- **WHEN** the lint job uploads the hadolint SARIF result
- **THEN** that job holds `security-events: write` for the upload, and every other job runs with `contents: read`

#### Scenario: Fork pull request
- **WHEN** the pull request comes from a fork
- **THEN** no secret is used and the SARIF upload is skipped instead of failing on permission

#### Scenario: Compose hardening gates the pull request
- **WHEN** a pull request is opened or updated
- **THEN** the render-only job runs the compose hardening check without building an image or opening a secret file, the readiness probe behaviour job runs the probe check against local listeners without an image, and each architecture's test job runs the same compose check against the image it built, comparing the image healthcheck metadata with the rendered compose probe
