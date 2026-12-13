# Spec Delta

## Purpose

Defines the spec-driven workflow this repository uses for changes: the OpenSpec project configuration and its evidence declarations, the pinned tooling and skills, the pull-request validation gate and the documented change flow.

## ADDED Requirements

### Requirement: Project configuration declares context, rules and evidence
The repository SHALL keep `openspec/config.yaml` declaring the workflow schema, project context, per-artifact rules, archive guidance, an ordered `checks:` list that provides evidence, and any `post_merge:` steps that run after a merge.

#### Scenario: Artifact commands apply the project rules
- **WHEN** a contributor creates or updates a proposal, spec, design or task artifact
- **THEN** the configured project context and that artifact's rules apply to it

#### Scenario: Evidence declaration is well formed
- **WHEN** the `checks:` list is read
- **THEN** every entry has a unique kebab-case name and one command without a shell metacharacter, and the entries run in list order from the repository root

### Requirement: OpenSpec CLI is pinned and its skills committed
The repository SHALL pin one exact OpenSpec 2.x CLI version and SHALL use the expanded profile so the propose, explore, new, continue, ff, apply, update, sync, archive and verify skills exist; the generated skills SHALL be committed.

#### Scenario: Documented install command
- **WHEN** a contributor runs the install command documented in `README.md`
- **THEN** `openspec --version` prints the pinned version

#### Scenario: Expanded-profile skills are committed
- **WHEN** the committed skill directory is inspected
- **THEN** every expanded-profile skill listed in this requirement is present

### Requirement: Pull requests validate the change set
Every pull request SHALL run `openspec validate --all --strict` and `openspec validate --archived` in CI, and SHALL fail when either command reports an invalid change or spec.

#### Scenario: Invalid change blocks merge
- **WHEN** a pull request contains a change whose delta spec is invalid
- **THEN** the validation job exits non-zero and merge is blocked

#### Scenario: Nothing to validate
- **WHEN** the repository has no active change
- **THEN** both validation commands still exit zero

### Requirement: The change flow is documented
The repository SHALL document the Direct, Standard and Large sizes and the Proposal Review → Apply → Verify → Archive order with the commands each stage runs in `README.md`, and SHALL point agents at that flow and the declared checks from `AGENTS.md`.

#### Scenario: Contributor reads the change flow
- **WHEN** a contributor reads `README.md`
- **THEN** the three sizes, the stage order and the commands for each stage are stated

#### Scenario: Agent reads the project guide
- **WHEN** an agent reads `AGENTS.md`
- **THEN** it is directed to the change flow and to the declared evidence commands
