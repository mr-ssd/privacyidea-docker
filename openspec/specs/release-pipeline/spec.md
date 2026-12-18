# release-pipeline Specification

## Purpose

Defines how pull requests are gated and how images reach registries, so consumers can rely on secret-free CI, tag immutability, the vulnerability gate and an approval-bounded version feeder.

## Requirements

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
- **THEN** it verifies dispatch defaults and options, validation input bindings, route/identity/requirements-ref propagation and every direct job dependency supplying outputs or results read by the consuming job (`reserve`→`validate`, `build`→`validate` and `reserve`, `test`→`validate` and `build`, `publish`→`validate`, `reserve`, `build` and `test`, and `publish-edge`→`validate`, `build` and `test`), each reserve and promote step's own environment, and the numeric-only release condition without executing workflow content

#### Scenario: Workflow wiring fails closed
- **WHEN** YAML is unreadable, invalid or ambiguous, the parser is missing, a required binding moves, or any direct job dependency supplying an output or result read by the consuming job, feeder source, feeder filter or release condition is removed
- **THEN** the wiring check exits nonzero and, for a removed direct dependency, identifies the missing consumer and producer

#### Scenario: Release-ref suite covers callers
- **WHEN** release-ref parsing and its consumers are checked
- **THEN** offline tests cover the resolver, promoter and feeder workflow helper usage and the feeder's numeric-tag filtering

#### Scenario: Database URI encoding suite is run
- **WHEN** the database URI encoding contract is checked after the test image is built
- **THEN** CI runs the explicitly labelled contract mirror against `privacyidea:test`

### Requirement: Version tags come only from release refs
The release pipeline SHALL write upstream `v<version>` tags only after the approval gate and SHALL never overwrite them; `main` SHALL publish only the moving `edge` and `sha-<12>` tags, and `latest` SHALL follow the highest numeric release only.

#### Scenario: Numeric release of a version
- **WHEN** a release runs for the approved upstream ref `vX.Y.Z`
- **THEN** it publishes the dated identity and version alias, writes `vX.Y.Z`, creates the GitHub release and may move `latest`

#### Scenario: Push to main
- **WHEN** a commit is pushed to `main`
- **THEN** only `edge` and `sha-<12>` are published, with no `latest` move and no GitHub release

#### Scenario: Older release is rebuilt
- **WHEN** an older approved version is released
- **THEN** `latest` stays on the highest numeric release

### Requirement: Vulnerability gate blocks promotion
The release pipeline SHALL test the staged digest and SHALL block promotion on fixable CRITICAL OS or library findings, and both of its Trivy invocations SHALL filter unfixed findings with `ignore-unfixed`, with `.trivyignore` exceptions honoured.

#### Scenario: Fixable critical finding
- **WHEN** the promotion-time Trivy scan reports a fixable CRITICAL finding
- **THEN** promotion stops and the tested digest is not published under a release tag

#### Scenario: Finding has no fix
- **WHEN** a CRITICAL finding has no fix available
- **THEN** both Trivy invocations filter it with `ignore-unfixed` and neither reports it

#### Scenario: Finding is excepted
- **WHEN** a reported finding matches an entry in `.trivyignore`
- **THEN** it does not block promotion

### Requirement: Daily upstream version reconciliation
A scheduled workflow SHALL discover upstream releases at or above the 3.14 floor, create a `v*` tag only for a version listed in `FEEDER_APPROVED_VERSIONS`, dispatch the release pipeline for it and re-dispatch an approved tag that has no GitHub release.

#### Scenario: Approved release has no tag
- **WHEN** upstream publishes a version at or above the floor and that version is in `FEEDER_APPROVED_VERSIONS`
- **THEN** the workflow creates the tag and dispatches the release pipeline

#### Scenario: Version is unapproved or below the floor
- **WHEN** the discovered version is below 3.14 or is not in `FEEDER_APPROVED_VERSIONS`
- **THEN** no tag is created and no release is dispatched

### Requirement: Pull request gates invoke the pinned test harness
Migrated pull-request gates SHALL run their suites through the repository's pinned test harness at their declared tiers, and each pull-request CI job SHALL invoke the same harness entry point as its declared repository check, so a failing scenario is identified individually in the pull request check without changing the secret-free gate set or job permissions.

#### Scenario: A migrated gate reports its scenarios individually
- **WHEN** a migrated suite or compatibility gate fails in pull-request CI
- **THEN** the pull request check shows the failing scenario and assertion from the harness output, not only a whole-file failure

#### Scenario: CI job and declared check share an entry point
- **WHEN** a migrated suite runs from its declared check and from pull-request CI
- **THEN** both invoke the same harness entry point and report the same scenario set

#### Scenario: The secret-free gate set and permissions stay intact
- **WHEN** pull-request CI runs after the harness migration
- **THEN** the existing gates still run with no secrets and their permissions are unchanged, with only the harness entry points changing
