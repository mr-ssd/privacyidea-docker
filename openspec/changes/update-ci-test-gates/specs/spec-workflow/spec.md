## MODIFIED Requirements

### Requirement: Project configuration declares context, rules and evidence
The repository SHALL keep `openspec/config.yaml` declaring the workflow schema, project context, per-artifact rules, archive guidance, an ordered `checks:` list that provides evidence, and any `post_merge:` steps that run after a merge. Each check SHALL identify an independently runnable check and its toolchain or image prerequisites; corresponding CI and contributor guidance SHALL describe those prerequisites and agree with enforced lint severity.

#### Scenario: Artifact commands apply the project rules
- **WHEN** a contributor creates or updates a proposal, spec, design or task artifact
- **THEN** the configured project context and that artifact's rules apply to it

#### Scenario: Evidence declaration is well formed
- **WHEN** the `checks:` list is read
- **THEN** every entry has a unique kebab-case name and one command without a shell metacharacter, and the entries run in list order from the repository root

#### Scenario: Post-merge steps are safe to run unattended
- **WHEN** a `post_merge:` entry is reviewed
- **THEN** it is checked against the team protocol's unattended-step rules — read-only, idempotent, one command without a shell, no deploy and no permission, secret or host change — and the protocol section that owns those rules is cited

#### Scenario: Check requires a toolchain
- **WHEN** a declared check needs Node or a built image
- **THEN** its prerequisite is documented and CI provisions it before invocation

#### Scenario: Lint severity is documented
- **WHEN** contributors consult ShellCheck guidance
- **THEN** it states the same error threshold enforced by pull-request CI
