# Spec Delta

## MODIFIED Requirements

### Requirement: The compose hardening check inventories every compose file
The declared check SHALL inventory every tracked YAML file whose basename contains `compose` at any depth, case-insensitively, and SHALL match basenames only, never directory names. It SHALL require `docker-compose.yml` and `example/docker-compose-posgresql.yml`, SHALL classify `docker-compose-test.yml` and `docker-compose-backup-test.yml` as CI fixtures, and SHALL fail closed, naming the path, on an unclassified candidate or an inventory error.

#### Scenario: An unclassified compose file is refused
- **WHEN** a tracked YAML file whose basename contains `compose` is neither one of the two required files nor a classified fixture
- **THEN** the declared check exits non-zero naming that path and does not treat it as absent

#### Scenario: An inventory error is refused
- **WHEN** the check cannot list the tracked files
- **THEN** the declared check exits non-zero with that error instead of reporting success

#### Scenario: The backup and restore fixture is classified rather than refused
- **WHEN** the backup and restore round-trip fixture `docker-compose-backup-test.yml` is tracked
- **THEN** the declared check classifies it as a CI fixture and reports no inventory failure for it, so the file is not renamed, relocated or reclassified as an operator stack to satisfy the inventory
