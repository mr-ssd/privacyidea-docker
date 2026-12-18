# Spec Delta

## MODIFIED Requirements

### Requirement: The change flow is documented
The repository SHALL document the Direct, Standard and Large sizes and the Proposal Review → Apply → Verify → Archive order with the commands each stage runs in `README.md`, and SHALL point agents at that flow and the declared checks from `AGENTS.md`. It SHALL also document the test-harness convention for adding tests: how to choose a tier, use the shared helpers, run that tier and read per-scenario results, and that declared checks and pull-request CI are the only test entry points.

#### Scenario: Contributor reads the change flow
- **WHEN** a contributor reads `README.md`
- **THEN** the three sizes, the stage order and the commands for each stage are stated

#### Scenario: Agent reads the project guide
- **WHEN** an agent reads `AGENTS.md`
- **THEN** it is directed to the change flow and to the declared evidence commands

#### Scenario: Contributor reads how to add a test
- **WHEN** a contributor reads `README.md` or `AGENTS.md` to add tests for a behaviour change
- **THEN** it states how to choose a tier, use the shared helpers, run the tier, read per-scenario results and that declared checks and pull-request CI are the only test entry points
