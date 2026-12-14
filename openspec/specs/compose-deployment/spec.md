# compose-deployment Specification

## Purpose

Defines how the repository's compose stacks and local development run path deliver secrets as files, so that no secret value appears in compose output, in version control, or in the image build context, and so that rotation stays an explicit operator action.

## Requirements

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
The repository documentation SHALL state that a deployment delivers secrets through secret files or an external secret manager and never as inline compose values, SHALL describe the local generation and run path, and SHALL record rotation of the previously committed values as an operator action rather than a repository change. It SHALL also name the cleanup scope, the staging location's ownership marker, and how a lock left by an interrupted run is cleared by hand.

#### Scenario: Operator reads the delivery documentation
- **WHEN** an operator reads the published configuration documentation
- **THEN** it states the production requirement, describes how the local secret files are generated and consumed, and names rotation of already-exposed values as an operator action

#### Scenario: Operator reads the cleanup scope
- **WHEN** an operator reads the published configuration documentation
- **THEN** it states that cleanup removes the seven secret files and the staging location that carries make's ownership marker only, that a directory at that location without the marker is refused and left untouched, and how a lock left by an interrupted run is cleared by hand after both targets are stopped

### Requirement: Secret generation and cleanup are serialized by one lock
The local secret generation path and the local secret cleanup path SHALL acquire one lock that is created in a single indivisible step, so that a run holding it is never joined or modified by a contender. A run SHALL refuse the lock whenever it exists, whether its owner is alive or not, and SHALL remove it only as its owner or by hand; no automatic staleness test or recovery step SHALL exist. A refusal SHALL be reported by path alone, reading nothing inside the lock.

#### Scenario: Simultaneous acquisition
- **WHEN** two runs attempt to acquire the lock while no lock exists
- **THEN** exactly one acquires it and records its owner, the other exits non-zero reporting that a run holds it — naming the lock path and its manual removal whether or not the winner has recorded its owner yet — and the losing run adds no entry inside the lock

#### Scenario: An existing lock is refused
- **WHEN** a run starts while the lock exists, with a live or a dead owner
- **THEN** it exits non-zero naming the lock path and its manual removal without reading anything inside the lock, and leaves the lock and every secret file unchanged

#### Scenario: Interrupted acquisition leaves no nested lock
- **WHEN** a run is interrupted after the lock exists but before it records its owner
- **THEN** the lock contains no nested directory, the next run refuses it by path, and the operator clears it by hand

#### Scenario: A creation failure is not reported as a held lock
- **WHEN** the lock cannot be created and no lock exists
- **THEN** the run exits non-zero reporting that the lock could not be created, without naming the manual removal

### Requirement: Cleanup removes only its own temporaries
The local secret cleanup path SHALL delete exactly the named secret files and one reserved staging location that the generation path owns for every temporary it publishes from, and SHALL leave every other file under the secret directory in place, so that an operator file whose name shares a prefix with a temporary is never deleted. Generation SHALL mark that location as its own when it creates it, and both paths SHALL refuse an unmarked directory there untouched.

#### Scenario: Operator files with overlapping prefixes survive
- **WHEN** cleanup runs with operator files under the secret directory whose names begin with a secret ID or with the lock name
- **THEN** the seven secret files and the reserved staging location are removed and those operator files are unchanged

#### Scenario: Staging left by an interrupted run is removed
- **WHEN** the reserved staging location holds files left by an interrupted run
- **THEN** cleanup removes them with the location itself and deletes no other path

#### Scenario: An unowned reserved location is refused
- **WHEN** a directory that carries no ownership marker exists at the reserved staging location and either path starts
- **THEN** both exit non-zero naming the location, and the directory, its contents and every secret file are unchanged

### Requirement: Generation and cleanup refuse a symlinked secret location
The local secret generation path and the local secret cleanup path SHALL refuse, before acquiring the lock, a secret directory or reserved staging location that is a symlink or a non-directory, so that no run writes or deletes anything through a link. Both paths SHALL verify the reserved location's type and its ownership marker again while holding the lock before they use or delete it.

#### Scenario: Cleanup meets a symlinked secret directory
- **WHEN** the secret directory is a symlink to a directory holding secret files and cleanup starts
- **THEN** it exits non-zero naming the directory, and the link and the files inside its target are unchanged

#### Scenario: Generation meets a symlinked secret directory
- **WHEN** the secret directory is a symlink and generation starts
- **THEN** it exits non-zero with the same diagnostic and writes nothing inside the link target

#### Scenario: The reserved staging location is not a directory
- **WHEN** a symlink or a regular file exists at the reserved staging location
- **THEN** both paths exit non-zero naming it and change no file

### Requirement: The compose secret contract check compares rendered references exactly
The declared compose secret contract check SHALL compare each rendered secret reference to its expected form exactly, in the checker rather than after a shell capture removes trailing line feeds, so that a grant mount target or a secret file variable value differing in any trailing character fails the check. A grant whose rendered target is absent, null or not a string SHALL also fail the check.

#### Scenario: A grant target ends in a line feed
- **WHEN** an operator-facing compose file grants a secret at a target ending in a line feed
- **THEN** the declared check exits non-zero and names the file, the service and the grant

#### Scenario: A secret file variable ends in a line feed
- **WHEN** an operator-facing compose file sets a secret file variable to a value ending in a line feed
- **THEN** the declared check exits non-zero and names the file, the service and the variable

#### Scenario: A grant renders no target
- **WHEN** a grant in an operator-facing compose file renders without a target, or with a non-string target
- **THEN** the declared check exits non-zero and names the file, the service and the grant
