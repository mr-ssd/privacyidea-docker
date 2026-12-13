# compose-deployment Specification

## Purpose

Defines how the repository's compose stacks and local development run path deliver secrets as files, so that no secret value appears in compose output, in version control, or in the image build context, and so that rotation stays an explicit operator action.

## ADDED Requirements

### Requirement: Compose stacks carry no plaintext secret values
The repository's operator-facing compose files SHALL deliver every secret as a mounted secret file referenced through a top-level `secrets:` block and a `*_FILE` variable, so that `docker compose config` renders only file paths and `/run/secrets/*` references and never a secret value. This applies to the privacyIDEA stack, its database, the WordPress stack and its database, and the documented example stack.

#### Scenario: privacyIDEA stack is rendered
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** no privacyIDEA secret key, pepper, database password or admin password appears as a value, and each is referenced only through `secrets:` and a `*_FILE` variable

#### Scenario: WordPress stack is rendered
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** no WordPress or WordPress database password appears as a value, and each is referenced only through `secrets:` and a `*_FILE` variable

#### Scenario: Documented example is rendered
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** no database, secret key, pepper or admin password appears as a value, and each is referenced only through `secrets:` and a `*_FILE` variable

### Requirement: Secret files are generated idempotently
The local development run path SHALL create each missing or empty secret file under a single ignored secret directory with a strong random value and SHALL leave an existing non-empty file unchanged, so that repeated runs never rotate a secret or overwrite an operator-provided value. Generated files SHALL be readable by the container's runtime user without raising the container's privileges.

#### Scenario: First run creates the secret files
- **WHEN** the local run path starts and the secret files are missing
- **THEN** each file is created with a non-empty random value before the stack starts

#### Scenario: Re-run keeps the existing secrets
- **WHEN** the local run path starts and every secret file already holds a non-empty value
- **THEN** each file keeps its existing content and the stack starts with the same secrets

#### Scenario: Empty secret file is regenerated
- **WHEN** a secret file exists but is empty
- **THEN** it is replaced with a non-empty random value before the stack starts

#### Scenario: Container can read the generated files
- **WHEN** the stack starts from generated secret files
- **THEN** the container reads them as its runtime user without a permission error and without privileged mode

### Requirement: Secret files never enter version control or the image build
The repository SHALL ignore the secret directory and `.env`-style files in version control, and SHALL exclude the secret directory from the image build context, so a generated secret file is never tracked and never baked into an image layer.

#### Scenario: Generated secret files stay untracked
- **WHEN** a secret file exists in the ignored secret directory
- **THEN** git reports it as ignored and no generated secret file appears in the working tree status

#### Scenario: Secret directory stays out of the build context
- **WHEN** the image is built
- **THEN** the secret directory is excluded from the build context

### Requirement: The compose secret contract is checked in CI
A declared repository check SHALL fail when an operator-facing compose file renders a plaintext secret value or loses a `secrets:` or `*_FILE` reference, and pull-request CI SHALL run that check.

#### Scenario: A plaintext secret is reintroduced
- **WHEN** a supported secret is put back into a compose file as an inline value
- **THEN** the declared check exits non-zero and names the file

#### Scenario: The compose contract holds
- **WHEN** every operator-facing compose file delivers its secrets through secret files
- **THEN** the declared check exits zero

### Requirement: Production secret delivery and rotation are documented
The repository documentation SHALL state that a deployment delivers secrets through secret files or an external secret manager and never as inline compose values, SHALL describe the local generation and run path, and SHALL record rotation of the previously committed values as an operator action rather than a repository change.

#### Scenario: Operator reads the delivery documentation
- **WHEN** an operator reads the published configuration documentation
- **THEN** it states the production requirement, describes how the local secret files are generated and consumed, and names rotation of already-exposed values as an operator action
