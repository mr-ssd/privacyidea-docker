## MODIFIED Requirements

### Requirement: Project configuration declares context, rules and evidence
The repository SHALL keep `openspec/config.yaml` declaring the workflow schema, project context, artifact rules, archive guidance, ordered evidence checks and any `post_merge:` steps. New or renamed checks SHALL state their prerequisites and matching CI and contributor guidance SHALL describe them. Guidance that names changed checks SHALL stay aligned.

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

#### Scenario: Changed declaration readers stay aligned
- **WHEN** a contributor reads README, CLAUDE, AGENTS or the project profile for a check or CI job changed by this proposal
- **THEN** the documented check names, commands, prerequisites and job placement agree with the declarations and CI

#### Scenario: Lint severity is documented
- **WHEN** contributors consult ShellCheck guidance
- **THEN** it states the same error threshold enforced by pull-request CI
