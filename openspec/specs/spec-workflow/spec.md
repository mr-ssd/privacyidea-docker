# spec-workflow Specification

## Purpose

Defines the spec-driven workflow this repository uses for changes: the OpenSpec project configuration and its evidence declarations, the pinned tooling and skills, the pull-request validation gate and the documented change flow.

## Requirements

### Requirement: Project configuration declares context, rules and evidence
The repository SHALL keep `openspec/config.yaml` declaring the workflow schema, project context, artifact rules, archive guidance, ordered evidence checks and any `post_merge:` steps. New or renamed checks SHALL state their prerequisites and matching CI and contributor guidance SHALL describe them. Contributor guidance for any declared check or CI job SHALL agree with the declarations and CI.

#### Scenario: Artifact commands apply the project rules
- **WHEN** a contributor creates or updates a proposal, spec, design or task artifact
- **THEN** the configured project context and that artifact's rules apply to it

#### Scenario: Evidence declaration is well formed
- **WHEN** the `checks:` list is read
- **THEN** every entry has a unique kebab-case name and one command without a shell metacharacter, and the entries run in list order from the repository root

#### Scenario: Post-merge steps are safe to run unattended
- **WHEN** a `post_merge:` entry is reviewed
- **THEN** it is checked against the team protocol's unattended-step rules — read-only, idempotent, one command without a shell, no deploy and no permission, secret or host change — and the protocol section that owns those rules is cited

#### Scenario: A changed check has documented prerequisites
- **WHEN** a change adds or renames a declared check
- **THEN** its prerequisites are stated in `notes` and contributor guidance, and any pull-request job invoking it provisions those prerequisites before running it; checks not invoked in PR CI are not required to have a PR job

#### Scenario: Declaration readers stay aligned
- **WHEN** a contributor reads README, CLAUDE, AGENTS or the project profile for a declared check or CI job
- **THEN** the documented check names, commands, prerequisites and job placement agree with the declarations and CI

#### Scenario: Lint severity is documented
- **WHEN** contributors consult ShellCheck guidance
- **THEN** it states the same error threshold enforced by pull-request CI

### Requirement: OpenSpec CLI is pinned and its skills committed
The repository SHALL pin one exact OpenSpec 2.x CLI version with a committed lockfile that fixes its transitive dependency tree, SHALL provision it from that lockfile on every runner and in CI — directly or through the committed wrapper the declared checks use — and SHALL use the expanded profile so the propose, explore, new, continue, ff, apply, update, sync, archive and verify skills exist; the generated skills SHALL be committed.

#### Scenario: Reproducible install
- **WHEN** the documented provisioning command runs on a clean machine
- **THEN** the lockfile's exact dependency tree is installed and `openspec --version` prints the pinned version

#### Scenario: Lockfile drift is rejected
- **WHEN** the declared dependency version no longer matches the committed lockfile
- **THEN** `npm ci` fails instead of resolving a different dependency tree

#### Scenario: Declared checks need no manual pre-installation
- **WHEN** an OpenSpec validation check runs through the committed wrapper in a fresh clone with no prior installation
- **THEN** it resolves the pinned CLI from the committed lockfile and validates, and a repeat run reuses that install

#### Scenario: The wiring check needs the locked parser
- **WHEN** a contributor runs the release workflow wiring check in a fresh clone
- **THEN** they use the pinned Node version and provision the locked toolchain before running it, and the check exits nonzero with setup guidance if the locked parser is missing

#### Scenario: Expanded-profile skills are committed
- **WHEN** the committed skill directory is inspected
- **THEN** every expanded-profile skill listed in this requirement is present

### Requirement: Pull requests validate the change set
Every pull request SHALL run `openspec validate --all --strict` and `openspec validate --archived` in CI, and SHALL fail when either command reports an invalid change or spec.

#### Scenario: Invalid change fails the validation job
- **WHEN** a pull request contains a change whose delta spec is invalid
- **THEN** the validation job exits non-zero and the failure is reported on the pull request

#### Scenario: Nothing to validate
- **WHEN** the repository has no active change
- **THEN** both validation commands still exit zero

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
