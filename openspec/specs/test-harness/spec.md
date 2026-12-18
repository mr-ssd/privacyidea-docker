# test-harness Specification

## Purpose

Defines how the repository's shell, Compose and container contract tests run under one pinned harness, how suites are tiered, reported and declared as evidence, and how future tests follow the same convention.

## Requirements

### Requirement: Repository tests run through one pinned harness
The repository SHALL use one pinned shell harness and helper set, installed from committed pins without manual setup. It SHALL report named per-scenario TAP/JUnit results; pull-request summaries SHALL include every scenario. Failures SHALL fail the suite without exposing captured output, credentials or fixture contents.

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
Tests SHALL have documented unit/host, render, built-image runtime and integration tiers. Unit SHALL include the wiring guard and run without Docker; the full suite SHALL include container-structure-test and harness suites; the structure target SHALL keep its assertions. Test Make targets SHALL pass one repository:tag consistently and SHALL NOT build or pull the SUT. Standalone scripts SHALL retain their documented image default.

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

#### Scenario: Integration runs only against a local SUT image
- **WHEN** the integration tier runs without its required SUT image in the local daemon
- **THEN** it refuses before starting the stack and does not build or pull that image

#### Scenario: An architecture-specific suite is unavailable
- **WHEN** an architecture-specific test variant is requested on an unsupported architecture
- **THEN** the request fails naming the required architecture, while aggregate targets include the variant only on supported architectures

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
Every tracked test entry point SHALL be reachable from a declared check or effectively enabled pull-request CI job and SHALL NOT invoke another, except the recorded Compose integration driver/API pair. Checks and CI SHALL call the same harness entry point. The guard SHALL reject linked targets, disabled or unknown job/step conditions and missing matrix legs; temporary legacy exceptions SHALL be explicit and removable.

#### Scenario: A test entry point is left unwired
- **WHEN** a tracked test entry point is added, renamed or moved without a declared check or pull-request CI wiring
- **THEN** the guard fails naming the unwired entry point

#### Scenario: One test invokes another
- **WHEN** a test entry point invokes another test entry point outside the recorded integration exception
- **THEN** the guard fails naming both entry points

#### Scenario: Declared check and CI job share one entry point
- **WHEN** a migrated suite runs from a declared check and from pull-request CI
- **THEN** both invoke the same harness entry point and report the same scenario set

#### Scenario: A required gate is disabled or points through a link
- **WHEN** a required suite is behind a disabled or unknown job/step condition, a required matrix leg is absent, or its tracked target is a symbolic link
- **THEN** the guard fails and identifies the disabled gate, missing leg or linked path

#### Scenario: A suite path contains control characters
- **WHEN** discovery encounters a suite or helper path containing CR, LF, tab or another control character
- **THEN** discovery refuses before Bats runs and prints a quoted diagnostic naming that path

#### Scenario: Temporary legacy gaps are registered
- **WHEN** the guard encounters a known legacy gap before its separately tracked gate repair lands
- **THEN** it accepts only the explicit exception and removal condition, and after that repair lands the exception is removed and the gap must pass normal wiring checks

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

### Requirement: Web audit rotation scenarios run as named built-image harness cases
The web audit rotation check SHALL report the five retained runtime contracts as separate named scenarios through the repository's pinned harness and shared test helpers.

#### Scenario: Default SQLite rotation reaches the low watermark
- **WHEN** the default SQLite deployment has audit rows above the configured high watermark
- **THEN** its rotation removes rows down to the low watermark and reports the scenario result individually

#### Scenario: Loaded override selects only its configured database
- **WHEN** the loaded configuration selects an override SQLite audit database
- **THEN** rotation applies to that database and leaves the main database untouched

#### Scenario: External audit destination is refused
- **WHEN** the effective audit destination uses an external non-SQLite database
- **THEN** rotation refuses the destination and deletes no audit rows

#### Scenario: One worker owns rotation and a replacement can take over
- **WHEN** multiple web workers start and the owning worker exits cleanly
- **THEN** only one worker performs rotation at a time and an eligible remaining worker can take over

#### Scenario: Stop drains an active rotation
- **WHEN** the container receives a graceful stop while rotation is active and the work completes within its drain bound
- **THEN** rotation completes before shutdown and the container exits successfully

#### Scenario: Migrated check is wired consistently
- **WHEN** the declared check, runtime Make target, or either architecture's CI job invokes web audit rotation
- **THEN** each runs the same pinned harness entry point and reports the same five named scenarios
