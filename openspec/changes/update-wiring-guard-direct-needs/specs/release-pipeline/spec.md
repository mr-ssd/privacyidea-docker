## ADDED Requirements

### Requirement: Workflow wiring guard checks direct producer dependencies
The workflow wiring check SHALL require every direct job dependency whose outputs or result are consumed by a checked release condition or binding, and SHALL identify the missing consumer and producer when a dependency is absent.

#### Scenario: Required direct dependencies are present
- **WHEN** the wiring guard checks the release workflow
- **THEN** it accepts the existing direct edges `build`→`reserve`, `publish`→`test`, `test`→`validate`, `test`→`build`, and `publish-edge`→`validate`, `publish-edge`→`build`, and `publish-edge`→`test`

#### Scenario: A required direct dependency is removed
- **WHEN** any one of the seven required direct edges is removed from a workflow fixture
- **THEN** the wiring check exits nonzero and its diagnostic names the missing consumer and producer

#### Scenario: Direct dependency refusal fixtures run offline
- **WHEN** the declared release-workflow-wiring check runs
- **THEN** it checks each dependency removal in an isolated workflow fixture without executing workflow content or requiring network access
