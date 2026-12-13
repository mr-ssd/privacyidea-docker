# Spec Delta

## Purpose

Defines how pull requests are gated and how images reach registries, so consumers can rely on secret-free CI, tag immutability, the vulnerability gate and an approval-bounded version feeder.

## ADDED Requirements

### Requirement: Pull requests run secret-free CI gates
Every pull request SHALL run hadolint at error level with its SARIF upload, shellcheck at error level, actionlint, the release-input tests, the OpenSpec validation job, and amd64 and arm64 build, structure, integration and installed-version tests with no secrets.

#### Scenario: Pull request gates run
- **WHEN** a pull request is opened or updated
- **THEN** every gate runs, the OpenSpec validation job included, on the architecture each declares, and a failed check is reported on the pull request

#### Scenario: Lint job holds only the permission it needs
- **WHEN** the lint job uploads the hadolint SARIF result
- **THEN** that job holds `security-events: write` for the upload, and every other job runs with `contents: read`

#### Scenario: Fork pull request
- **WHEN** the pull request comes from a fork
- **THEN** no secret is used and the SARIF upload is skipped instead of failing on permission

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
The release pipeline SHALL test the staged digest and SHALL block promotion on fixable CRITICAL OS or library findings while `ignore-unfixed` keeps unfixed findings out of the gate and `.trivyignore` exceptions are honoured; unfixed findings are reported without blocking.

#### Scenario: Fixable critical finding
- **WHEN** the promotion-time Trivy scan reports a fixable CRITICAL finding
- **THEN** promotion stops and the tested digest is not published under a release tag

#### Scenario: Finding has no fix
- **WHEN** a CRITICAL finding has no fix available
- **THEN** `ignore-unfixed` keeps it out of the blocking gate and it is still reported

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
