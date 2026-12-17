# Spec Delta

## Purpose

Defines how the repository's shell, Compose and container contract tests run under one pinned harness, how suites are tiered, reported and declared as evidence, and how future tests follow the same convention.

## ADDED Requirements

### Requirement: Repository tests run through one pinned harness
The repository SHALL run its shell, Compose and container contract suites through one pinned shell test harness and pinned helper libraries, provisioned from committed pins without manual pre-installation, and SHALL report each scenario result individually as TAP or JUnit rather than only a whole-file status. A failing scenario SHALL fail its suite and be named in the output.

#### Scenario: Pinned harness provisions from the repository
- **WHEN** a declared check runs in a fresh clone with no prior harness installation
- **THEN** it resolves the pinned harness and helper libraries from the committed pins, runs the suite, and a repeated run reuses that install

#### Scenario: Installed harness differs from the pin
- **WHEN** an installed harness or helper version does not match the committed pin
- **THEN** provisioning refuses and the check fails rather than running a different version

#### Scenario: A failing scenario is named individually
- **WHEN** one scenario in a suite fails
- **THEN** the suite exits non-zero, the failing scenario and failed assertion are named, and the other scenarios' results are reported separately

### Requirement: Tests are grouped into declared tiers with explicit prerequisites
Tests SHALL be organised into declared tiers: a no-Docker unit and host tier, a Compose-render tier, a built-image runtime tier and an integration tier. The unit-tier target SHALL run without a Docker daemon, the full-suite target SHALL include container-structure-test and the harness suites, the structure-test target SHALL keep its existing assertions, and each tier's prerequisites SHALL be documented.

#### Scenario: The unit tier runs without a daemon
- **WHEN** the unit-tier target runs on a host without a usable Docker daemon
- **THEN** it runs the host and render-free unit suites and exits zero when they hold

#### Scenario: The full suite includes structure and harness checks
- **WHEN** the full-suite target runs with its prerequisites present
- **THEN** it runs container-structure-test and the harness suites, and fails if any of them fails

#### Scenario: The structure check keeps a dedicated target
- **WHEN** the structure-test target runs against the built image
- **THEN** it runs container-structure-test with the same assertions as before the harness change

#### Scenario: A tier without its prerequisite fails closed
- **WHEN** a tier whose prerequisite (Compose floor, built image or host tool) is missing is run
- **THEN** it fails closed naming the missing prerequisite and does not pass or skip silently

### Requirement: Shared helper library unifies assertions and fixtures
Migrated and new test scenarios SHALL use the repository's shared test helper library for assertions, fixtures, cleanup and preconditions instead of suite-local private copies, and a failed scenario SHALL preserve its diagnostic specificity while naming the scenario and leaving no container, volume or temporary directory behind.

#### Scenario: A migrated scenario fails
- **WHEN** a migrated scenario violates its asserted contract
- **THEN** the failure names the scenario and expected versus observed condition, and leaves no fixture container, volume or temporary directory behind

#### Scenario: A fixture precondition cannot be met
- **WHEN** a required prerequisite such as a Compose version, built image or host tool is unavailable
- **THEN** the suite fails closed naming the missing prerequisite instead of passing vacuously

#### Scenario: A suite reuses the shared vocabulary
- **WHEN** a test suite is added or changed
- **THEN** its assertions and fixtures come from the shared helper library and it does not add a private reimplementation of that assertion vocabulary

### Requirement: Every tracked test entry point is wired to a declared check
Every tracked test entry point SHALL be reachable from at least one declared repository check or pull-request CI job, and no test entry point SHALL invoke another test entry point; the existing Compose integration driver and its provisioned-API script are the recorded single exception until their runtime migration. Declared checks and CI jobs SHALL invoke the same harness entry point for a suite, and a guard SHALL fail when a tracked test entry point is not wired.

#### Scenario: A test entry point is left unwired
- **WHEN** a tracked test entry point is added, renamed or moved without a declared check or pull-request CI wiring
- **THEN** the guard fails naming the unwired entry point

#### Scenario: One test invokes another
- **WHEN** a test entry point invokes another test entry point outside the recorded integration exception
- **THEN** the guard fails naming both entry points

#### Scenario: Declared check and CI job share one entry point
- **WHEN** a migrated suite runs from a declared check and from pull-request CI
- **THEN** both invoke the same harness entry point and report the same scenario set

### Requirement: Future tests follow the harness and tier convention
New behaviour SHALL add its scenario evidence as harness scenarios at the tier that owns the behaviour — no-Docker host, Compose render, built-image runtime or integration — using the shared helpers and reporting per scenario. Contributor and agent guides SHALL state how to choose a tier, use the helpers, run the tier and read per-scenario results; a new test SHALL use this harness rather than starting another private mini-harness.

#### Scenario: Contributor reads how to add a test
- **WHEN** a contributor reads the contributor documentation to add a test
- **THEN** it explains the tier choice, shared helpers, the tier command and how to read per-scenario results

#### Scenario: A behaviour change adds evidence at its tier
- **WHEN** a change adds or changes observable behaviour
- **THEN** it adds scenarios at the tier that can exercise that behaviour and records their evidence at that tier's declared check or CI review

#### Scenario: A private test harness is proposed
- **WHEN** a proposed test introduces its own assertion or fixture helpers instead of the shared library
- **THEN** the convention and review reject it in favour of the shared harness
