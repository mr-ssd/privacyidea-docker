## ADDED Requirements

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
