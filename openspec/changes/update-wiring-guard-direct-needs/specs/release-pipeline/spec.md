## MODIFIED Requirements

### Requirement: Pull requests run secret-free CI gates
Every pull request SHALL run secret-free Hadolint and ShellCheck at error level, Hadolint SARIF upload, actionlint, release input, release promotion, release refs, structural workflow wiring, OpenSpec validation, Compose hardening render and fail-closed cases, readiness probes, and amd64/arm64 image builds. Both architecture jobs SHALL run structure, integration, installed-version, database URI encoding and image healthcheck comparison gates.

#### Scenario: Pull request gates run
- **WHEN** a pull request is opened or updated
- **THEN** every gate runs, including OpenSpec validation, compose hardening and readiness probe jobs, on the architecture each declares, and a failed check is reported on the pull request

#### Scenario: Lint job holds only the permission it needs
- **WHEN** the lint job uploads the hadolint SARIF result
- **THEN** that job holds `security-events: write` for the upload, and every other job runs with `contents: read`

#### Scenario: Fork pull request
- **WHEN** the pull request comes from a fork
- **THEN** no secret is used and the SARIF upload is skipped instead of failing on permission

#### Scenario: Compose hardening gates the pull request
- **WHEN** a pull request is opened or updated
- **THEN** the render-only job runs compose hardening without building an image or opening a secret file, the readiness probe runs against local listeners without an image, and each architecture's test job runs compose hardening against its built image and compares image healthcheck metadata with the rendered compose probe

#### Scenario: Release promotion fails
- **WHEN** the release-promotion suite fails in pull-request CI
- **THEN** the failure is reported by a dedicated Release promotion check

#### Scenario: Compose hardening variants run
- **WHEN** render-only, fail-closed case, and built-image hardening suites execute
- **THEN** their declarations identify `compose-hardening-render`, `compose-hardening-cases`, and `compose-hardening-image` with the Compose 2.24+ and built-image prerequisites that apply

#### Scenario: Workflow wiring is checked
- **WHEN** the wiring guard reads release workflow YAML
- **THEN** it verifies dispatch defaults and options, validation input bindings, route/identity/requirements-ref propagation and every direct job dependency supplying outputs or results consumed by a checked condition or binding (`reserve`→`validate`, `build`→`validate` and `reserve`, `test`→`validate` and `build`, `publish`→`validate`, `reserve`, `build` and `test`, and `publish-edge`→`validate`, `build` and `test`), each reserve and promote step's own environment, and the numeric-only release condition without executing workflow content

#### Scenario: Workflow wiring fails closed
- **WHEN** YAML is unreadable, invalid or ambiguous, the parser is missing, a required binding moves, or any direct job dependency supplying a checked condition or binding, feeder source, feeder filter or release condition is removed
- **THEN** the wiring check exits nonzero and, for a removed direct dependency, identifies the missing consumer and producer

#### Scenario: Release-ref suite covers callers
- **WHEN** release-ref parsing and its consumers are checked
- **THEN** offline tests cover the resolver, promoter and feeder workflow helper usage and the feeder's numeric-tag filtering

#### Scenario: Database URI encoding suite is run
- **WHEN** the database URI encoding contract is checked after the test image is built
- **THEN** CI runs the explicitly labelled contract mirror against `privacyidea:test`
