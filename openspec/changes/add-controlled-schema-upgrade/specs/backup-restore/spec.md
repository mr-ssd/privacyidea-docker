## ADDED Requirements

### Requirement: Controlled upgrade recovery restores an exact offline app tree
The upgrade recovery path SHALL capture a verified full app tree in the same drained interval as its paired database recovery point. It SHALL restore the tree into a distinct empty destination and verify exact contents and metadata before attachment. Legacy format-1 archives SHALL remain supported.

#### Scenario: Paired capture includes optional files and sidecars
- **WHEN** the drained deployment is backed up for a controlled SQLite or MariaDB upgrade
- **THEN** the recovery point binds the complete app tree, including hidden entries and any SQLite sidecars, to the correct database and prior deployment

#### Scenario: Clean destination restores the exact recorded tree
- **WHEN** paired recovery restores into a distinct empty volume or directory
- **THEN** the result matches the saved inventory, contents, ownership, permissions and link targets before attachment, including absence of files missing from the saved tree

#### Scenario: Destination is nonempty or cannot be established as distinct
- **WHEN** the destination is nonempty, its identity is ambiguous, or it is the failed source
- **THEN** recovery refuses before copying and preserves both sources

### Requirement: Managed recovery uses the verified canonical deployment
Managed backup and restore SHALL use the saved canonical model as the sole recovery definition with the recorded project and profiles. Legacy intake SHALL verify the full supplied definition against deployed containers before staging.

#### Scenario: Overrides select the verified recovery target
- **WHEN** the saved model includes multiple original files, overrides and profiles
- **THEN** recovery uses its verified web service, actual app-state attachment and effective secret source without reapplying implicit files

#### Scenario: Managed Make recovery uses the launcher
- **WHEN** an operator invokes a managed backup or restore Make target
- **THEN** the launcher forwards supported recovery options, requires a restore archive, and supplies the verified saved deployment to the helper without starting or stopping services or accepting project or file overrides from helper options

#### Scenario: Missing or ambiguous recovery provenance is refused
- **WHEN** legacy intake or recovery cannot verify service identity, mount or secret mappings, or a same-service one-off makes selection ambiguous
- **THEN** backup and restore refuse before staging or writes without falling back to a default file

## MODIFIED Requirements

### Requirement: Recovery resolves the intended application
Backup and restore SHALL accept an explicit web service in the selected deployment. Init identified by the managed role selector and scheduler services SHALL be ineligible for web selection. Without a selection, each helper SHALL require one eligible web service with a supported database vendor. Backup and full restore SHALL require exactly one corresponding application container.

#### Scenario: One eligible web service resolves without an override
- **WHEN** the selected deployment has one web service with a supported database vendor and also declares init, a scheduler or both
- **THEN** the web service is selected without an override, regardless of the scheduler profile

#### Scenario: Explicit selection resolves multiple roles
- **WHEN** more than one eligible web service is declared and the operator selects one
- **THEN** the helper resolves that web service and continues checking relevant writers in the deployment

#### Scenario: Application selection is absent or invalid
- **WHEN** no unique eligible web service can be inferred, or the explicit service is unknown, is init or a scheduler, or lacks a supported database vendor
- **THEN** the helper exits non-zero before staging or modifying deployment state and identifies the selection problem

#### Scenario: Application container is missing or ambiguous
- **WHEN** backup or full restore finds zero or multiple application containers for the selected service in the project
- **THEN** the helper exits non-zero before staging or modifying deployment state and identifies the missing or ambiguous container

### Requirement: Recovery requires quiescent application writers
Backup and restore SHALL establish that every relevant container of the selected Compose project is stopped, before staging app data and, for restore, again immediately before the first write to deployment state. Across profiles, relevant containers are those of any web service, schedulers, init instances including one-off Compose runs, and those holding the selected web container's actual app-data attachment. Uncertain relevance or state SHALL cause refusal.

#### Scenario: Only the scheduler is active
- **WHEN** web is stopped and a container with `PI_CRON_MODE=true` is active in the selected deployment, even if the caller omitted the cron profile or cron has a distinct legacy mount
- **THEN** backup, full restore and secrets-only restore exit non-zero before staging or writing deployment state, identifying the writer to drain

#### Scenario: Only an init instance is active
- **WHEN** web and cron are stopped but managed init or a one-off init in the selected project is active
- **THEN** backup, full restore and secrets-only restore refuse before staging or writing deployment state and identify the active init instance

#### Scenario: Another web service is active
- **WHEN** the operator selects one web service and a container of a different web service in the project, configured with an application database vendor, is active, even on its own app-data attachment
- **THEN** backup, full restore and secrets-only restore exit non-zero before staging or writing deployment state, identifying that service

#### Scenario: A writer starts while a restore is being verified
- **WHEN** every relevant writer is stopped when full or secrets-only restore begins and one becomes active before its first write to deployment state
- **THEN** the restore exits non-zero with keys, database and secret files unchanged and identifies that writer

#### Scenario: A project peer using the same attachment is active
- **WHEN** another project container is active with the selected web container's actual volume identity or bind source at the app-data destination
- **THEN** backup and restore refuse before staging or writing deployment state and name that container

#### Scenario: Unrelated project workloads stay up
- **WHEN** an unrelated project container such as a demo WordPress or proxy container remains active without a web service role, scheduler role or shared app-data attachment, and all relevant writers are stopped
- **THEN** the guard permits recovery to proceed when its other prerequisites pass

#### Scenario: Another applicable writer is active or uninspectable
- **WHEN** a relevant writer is active, including paused or restarting, or its state cannot be established
- **THEN** recovery refuses before staging or modifying deployment state and identifies the active writer or the failed observation
- **AND** forcing replacement of differing content does not bypass the refusal

#### Scenario: Recovery proceeds after the writers drain
- **WHEN** the applicable web, cron, init and peer writers are stopped and the selected inputs are verified
- **THEN** recovery proceeds using the existing backup or restore behavior
- **AND** secrets-only restore checks for peers using any actual app-data attachment identifiable from the selected web containers if they exist

#### Scenario: Secrets-only restore on a rebuilt host
- **WHEN** no selected web container exists, the application configuration resolves and the project has no active web, scheduler or init instance
- **THEN** secrets-only restore can proceed without an application mount or database container
