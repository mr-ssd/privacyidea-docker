## MODIFIED Requirements

### Requirement: Pull requests run secret-free CI gates
Every pull request SHALL run secret-free CI gates for release inputs, promotion, database URI encoding, release refs, OpenSpec validation, compose hardening, readiness, and image builds and tests. Each independently runnable test suite or variant SHALL be declared and reported as its own check with prerequisites.

#### Scenario: Pull request gates run
- **WHEN** a pull request is opened or updated
- **THEN** every gate runs, including OpenSpec validation, compose hardening and readiness probe jobs, on its declared architecture, and a failed check is reported on the pull request

#### Scenario: Lint job holds only the permission it needs
- **WHEN** the lint job uploads the hadolint SARIF result
- **THEN** that job holds `security-events: write` for the upload, and every other job runs with `contents: read`

#### Scenario: Fork pull request
- **WHEN** the pull request comes from a fork
- **THEN** no secret is used and the SARIF upload is skipped instead of failing on permission

#### Scenario: Compose hardening gates the pull request
- **WHEN** a pull request is opened or updated
- **THEN** render-only and image-based compose hardening checks run with their prerequisites, the readiness probe runs against local listeners without an image, and each architecture's test job checks image healthcheck metadata against rendered compose probes

#### Scenario: Release promotion fails
- **WHEN** the release-promotion suite fails in pull-request CI
- **THEN** the failure is reported by a dedicated Release promotion check

#### Scenario: Compose hardening variants run
- **WHEN** render-only and built-image hardening suites execute
- **THEN** each has its own declared check with the required Compose version and image prerequisite stated

#### Scenario: Workflow wiring is checked
- **WHEN** the pull-request workflow wiring contract is evaluated
- **THEN** it structurally validates workflow YAML and fails when required workflow/script relationships are absent or changed

#### Scenario: Referenced release-ref suite is run
- **WHEN** release-ref parsing and its workflow callers are checked
- **THEN** tests cover all parsing rules and each of the three callers without network access

#### Scenario: Database URI encoding suite is run
- **WHEN** the database URI encoding contract is checked
- **THEN** CI runs the labelled contract mirror against the built test image
