# compose-deployment Specification

## ADDED Requirements

### Requirement: Secret generation and cleanup are serialized by one lock
The local secret generation path and the local secret cleanup path SHALL acquire one lock that is created in a single indivisible step, so that a run holding it is never joined or modified by a contender. A run SHALL refuse the lock whenever it exists, whether its owner is alive or not, and SHALL remove it only as its owner or by hand; no automatic staleness test or recovery step SHALL exist.

#### Scenario: Simultaneous acquisition
- **WHEN** two runs attempt to acquire the lock while no lock exists
- **THEN** exactly one acquires it, the other exits non-zero reporting that a run holds it, and no run adds an entry inside the lock

#### Scenario: An existing lock is refused
- **WHEN** a run starts while the lock exists, with a live or a dead owner
- **THEN** it exits non-zero naming the lock and its manual removal, and leaves the lock and every secret file unchanged

#### Scenario: Interrupted acquisition leaves no nested lock
- **WHEN** a run is interrupted after the lock exists but before it records its owner
- **THEN** the lock contains no nested directory, the next run refuses it, and the operator clears it by hand

### Requirement: Cleanup removes only its own temporaries
The local secret cleanup path SHALL delete exactly the named secret files and one reserved staging location that the generation path owns for every temporary it publishes from, and SHALL leave every other file under the secret directory in place, so that an operator file whose name shares a prefix with a temporary is never deleted.

#### Scenario: Operator files with overlapping prefixes survive
- **WHEN** cleanup runs with operator files under the secret directory whose names begin with a secret ID or with the lock name
- **THEN** the seven secret files and the reserved staging location are removed and those operator files are unchanged

#### Scenario: Staging left by an interrupted run is removed
- **WHEN** the reserved staging location holds files left by an interrupted run
- **THEN** cleanup removes them with the location itself and deletes no other path

### Requirement: Generation and cleanup refuse a symlinked secret location
The local secret generation path and the local secret cleanup path SHALL refuse, before acquiring the lock, a secret directory or reserved staging location that is a symlink or a non-directory, so that no run writes or deletes anything through a link.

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
The declared compose secret contract check SHALL compare each rendered secret reference to its expected form exactly, in the checker rather than after a shell capture removes trailing line feeds, so that a grant mount target or a secret file variable value differing in any trailing character fails the check.

#### Scenario: A grant target ends in a line feed
- **WHEN** an operator-facing compose file grants a secret at a target ending in a line feed
- **THEN** the declared check exits non-zero and names the file, the service and the grant

#### Scenario: A secret file variable ends in a line feed
- **WHEN** an operator-facing compose file sets a secret file variable to a value ending in a line feed
- **THEN** the declared check exits non-zero and names the file, the service and the variable

## MODIFIED Requirements

### Requirement: Production secret delivery and rotation are documented
The repository documentation SHALL state that a deployment delivers secrets through secret files or an external secret manager and never as inline compose values, SHALL describe the local generation and run path, and SHALL record rotation of the previously committed values as an operator action rather than a repository change. It SHALL also name the cleanup scope and the manual removal of a lock left by an interrupted run.

#### Scenario: Operator reads the delivery documentation
- **WHEN** an operator reads the published configuration documentation
- **THEN** it states the production requirement, describes how the local secret files are generated and consumed, and names rotation of already-exposed values as an operator action

#### Scenario: Operator reads the cleanup scope
- **WHEN** an operator reads the published configuration documentation
- **THEN** it states that cleanup removes the seven secret files and the reserved staging location only, and how a lock left by an interrupted run is cleared by hand
