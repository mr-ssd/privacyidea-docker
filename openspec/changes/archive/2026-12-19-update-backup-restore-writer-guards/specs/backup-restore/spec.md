# Backup and restore delta

## MODIFIED Requirements

### Requirement: A backup archive holds the database, the keys and the required secret files
A backup SHALL produce one archive that contains the deployment's database (the SQLite file, or a logical dump for an external database), the encryption key, the audit keypair, the bootstrap marker and the secret files a restore needs, accompanied by a manifest recording format version 1, the database vendor and a checksum for every member, so that a database is never recoverable apart from the keys that decrypt it.

#### Scenario: SQLite deployment is backed up
- **WHEN** the operator runs the backup against a stopped SQLite deployment
- **THEN** the archive contains the SQLite database file, the key directory, the bootstrap marker and the two application secret files
- **AND** the manifest lists every member with its checksum and names the database vendor

#### Scenario: External-database deployment is backed up
- **WHEN** the operator runs the backup against a deployment whose stack uses a MariaDB, MySQL or PostgreSQL database
- **THEN** the archive contains a logical dump of that database, the key directory, the bootstrap marker, the two application secret files and the database password file
- **AND** the manifest names the database vendor the dump came from

#### Scenario: Backup refuses while the application runs
- **WHEN** the backup is invoked while the selected deployment has an active writer
- **THEN** it writes no archive and exits non-zero, naming the service that must be stopped first

#### Scenario: Backup refuses when a required input is missing
- **WHEN** the stack's key directory, database password file or rendered configuration cannot be read
- **THEN** the backup writes no archive and exits non-zero, naming the missing input

#### Scenario: Backup refuses when the data volume cannot be determined
- **WHEN** the helper cannot resolve the application container or verify its actual data mount
- **THEN** the backup writes no archive and exits non-zero, naming what it could not resolve and how to make it resolvable

### Requirement: Restore verifies the archive before writing anything
A restore SHALL extract the archive on the host into a staging location as the unprivileged invoking user, verify the manifest format version and the checksum of every member, and write nothing into the deployment or the stack's secret files until that verification succeeds. Extraction SHALL run before any privileged step, and only verified members are installed afterwards.

#### Scenario: Archive verifies
- **WHEN** a restore runs against an archive whose format version is 1 and whose member checksums all match
- **THEN** it proceeds to install the archived state

#### Scenario: Pre-change format-1 archive verifies
- **WHEN** the operator provides a valid format-1 archive made before recovery target and writer guards were introduced
- **THEN** it is accepted without conversion and the requested supported restore mode proceeds once its target and writer checks pass

#### Scenario: Archive fails verification
- **WHEN** a member's checksum does not match the manifest, a required member is missing, or a required secret file is absent
- **THEN** the restore writes nothing into the deployment and exits non-zero, naming the failed member

#### Scenario: Archive format is unknown
- **WHEN** the archive's manifest names a format version the tool does not know
- **THEN** the restore writes nothing and exits non-zero, naming the version

#### Scenario: Archive is encrypted
- **WHEN** the archive is an encrypted one
- **THEN** the restore decrypts it through `age` before verification, and refuses with no write when the identity is unavailable

#### Scenario: Archive member escapes the staging directory
- **WHEN** a member is named with an absolute path, contains a parent-directory segment, or is a symbolic link or hard link
- **THEN** the restore refuses before extracting it, writes nothing into the deployment, and names the member

#### Scenario: Extraction runs as the unprivileged operator
- **WHEN** the restore extracts the archive
- **THEN** the staging tree is created and owned by the invoking user, no member is extracted by a privileged process, only after verification does a privileged install step copy verified members into the deployment, and an invocation as host root is refused

#### Scenario: Archive is read from a private snapshot
- **WHEN** the restore verifies and extracts the archive
- **THEN** it copies the caller's archive into its private staging directory first, and a duplicated member name or a member that is neither a regular file nor a directory is refused

#### Scenario: A failed commit leaves the deployment unchanged
- **WHEN** the archived key does not match the archived database, or an installation step fails
- **THEN** the restore leaves the deployment's keys, secret files and database as they were, exits non-zero, and reports that nothing was replaced

#### Scenario: Concurrent runs are refused
- **WHEN** a second backup or restore starts while another run holds the archive lock
- **THEN** the second run refuses atomically, without nesting its staging directory inside the lock, and writes nothing

### Requirement: Restore installs the archived state without silently replacing a differing key
A restore SHALL install the archived keys, SQLite database and bootstrap marker as one unit, give the installed tree to the application user and its group so the deployment can write it, and SHALL refuse to replace an existing key file whose content differs from the archive unless the operator forces it. It SHALL leave the encryption-key canary row untouched.

#### Scenario: Restore into a fresh data volume
- **WHEN** the operator restores an archive into a fresh data volume of a stopped deployment
- **THEN** the key directory, the database and the bootstrap marker hold the archived content
- **AND** the installed files are owned by the application user and its group, with the key files readable only by that user

#### Scenario: Installed state is owned by the application user
- **WHEN** the restore runs with the privileges it needs to write the data volume
- **THEN** the application user can read every installed key file and write the data directory, so the first post-restore start does not fail on ownership
- **AND** the encryption key and the audit keypair are installed owner-read-only regardless of the modes the archive recorded

#### Scenario: Restore over a deployment with a different encryption key
- **WHEN** the target deployment's key file differs from the archived key file and no force was requested
- **THEN** the restore writes no key file and exits non-zero, warning that the archived key differs from the installed one

#### Scenario: Restore is forced
- **WHEN** the operator forces the restore after the differing-key warning
- **THEN** the archived key file is installed and the outcome is reported

#### Scenario: Restore refuses while the application runs
- **WHEN** the restore is invoked while the selected deployment has an active writer
- **THEN** it writes nothing and exits non-zero, naming the service that must be stopped first

#### Scenario: Restore refuses when the data volume cannot be determined
- **WHEN** the helper cannot resolve the application container or verify its actual data mount
- **THEN** the restore writes nothing and exits non-zero, naming the unresolved container or attachment and the action that makes it resolvable

#### Scenario: Archive was built for another database vendor
- **WHEN** the archive's manifest names a database vendor other than SQLite
- **THEN** the restore writes nothing and exits non-zero, naming the vendor, and forcing does not bypass the refusal
- **AND** it points at restoring the secrets with the secrets-only option and at the separate change that owns external-database restore

#### Scenario: Restore keeps the encryption-key canary consistent
- **WHEN** the restore has installed the archived keys and database
- **THEN** the key-versus-database check reports that the key matches the restored database, and the restore never deletes or rewrites the canary row
- **AND** the check runs against a throwaway copy, so the installed database keeps the archived bytes and the archived state is never rewritten by it

## ADDED Requirements

### Requirement: Recovery resolves the intended application
Backup and restore SHALL accept an explicit web service in the selected deployment. Without a selection, each helper SHALL require one eligible web service with a supported database vendor. Backup and full restore SHALL require exactly one corresponding application container.

#### Scenario: One eligible web service resolves without an override
- **WHEN** the selected deployment has one web service with a supported database vendor and also declares a scheduler
- **THEN** the web service is selected without an override, regardless of the scheduler profile

#### Scenario: Explicit selection resolves multiple roles
- **WHEN** more than one eligible web service is declared and the operator selects one
- **THEN** the helper resolves that web service and continues checking relevant writers in the deployment

#### Scenario: Application selection is absent or invalid
- **WHEN** no unique eligible web service can be inferred, or the explicit service is unknown, is a scheduler, or lacks a supported database vendor
- **THEN** the helper exits non-zero before staging or modifying deployment state and identifies the selection problem

#### Scenario: Application container is missing or ambiguous
- **WHEN** backup or full restore finds zero or multiple application containers for the selected service in the project
- **THEN** the helper exits non-zero before staging or modifying deployment state and identifies the missing or ambiguous container

### Requirement: Recovery verifies the actual application data mount
Backup and full restore SHALL require exactly one identifiable, supported app-data attachment on the selected web container, consistent with any explicit app-data mount declaration for that web service.

#### Scenario: Legacy anonymous, named or bind data mount is verified
- **WHEN** the stopped deployment has a single actual app-data attachment supported as an anonymous volume, a named volume or a bind mount and the attachment agrees with any explicit mount declaration for that service
- **THEN** recovery uses that attachment as its source or target
- **AND** a stopped scheduler's separate image-provided anonymous mount does not alone invalidate a legacy web attachment

#### Scenario: Application mount is unresolved or conflicts with the stack
- **WHEN** the application attachment is absent, multiple, unsupported, unidentifiable or differs from an explicit declaration
- **THEN** the helper exits non-zero before staging or modifying deployment state and names the attachment problem

### Requirement: External database backup resolves the intended dump service
External database backup SHALL use the app's configured endpoint and exactly one running client container, from the explicitly selected service or a service name matching the database host. Before transferring the credential, backup SHALL verify a Compose grant for the app's exact database password secret on that container. Unknown or unauthorized targets SHALL be refused without fallback. The credential SHALL be staged there only in private storage created for the run.

#### Scenario: A drained deployment has a running database service
- **WHEN** the app writes to an external database, all application writers have drained, and the inferred or explicitly selected dump service has exactly one running container with a verified grant for the app's database secret
- **THEN** backup runs the logical dump using the selected app's configured database endpoint and retains the dump in the archive

#### Scenario: The credential is staged privately in the client container
- **WHEN** backup transfers the credential to the dump client
- **THEN** it uses a newly created location that only the client's user can access, refuses when that location cannot be created, and removes only what this run created after success or failure

#### Scenario: The running dump client lacks a verified credential grant
- **WHEN** the inferred or explicitly selected service has a running dump client but lacks the matching secret grant, or its grant cannot be verified on the running container
- **THEN** backup exits non-zero before transferring the credential, writes no archive, and identifies the authorization failure without disclosing the secret or choosing another target

#### Scenario: The dump service is ambiguous, invalid or unavailable
- **WHEN** the host matches no unique service name and no override is provided, or the selected service is unknown or has a missing, stopped, ambiguous or uninspectable container or lacks a usable dump client
- **THEN** backup exits non-zero before staging or publishing an archive and identifies the cause and corrective action

#### Scenario: SQLite has no separate dump service
- **WHEN** the operator supplies a database service selection for SQLite backup
- **THEN** the helper exits non-zero and explains that SQLite is read from the app-data attachment

### Requirement: Recovery requires quiescent application writers
Backup and restore SHALL establish that every relevant container of the selected Compose project is stopped, before staging app data and, for restore, again immediately before the first write to deployment state. Across profiles, relevant containers are those of any web service, schedulers, and those holding the selected web container's actual app-data attachment. Uncertain relevance or state SHALL cause refusal.

#### Scenario: Only the scheduler is active
- **WHEN** web is stopped and a container with `PI_CRON_MODE=true` is active in the selected deployment, even if the caller omitted the cron profile or cron has a distinct legacy mount
- **THEN** backup, full restore and secrets-only restore exit non-zero before staging or writing deployment state, identifying the writer to drain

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
- **WHEN** the applicable web, cron and peer writers are stopped and the selected inputs are verified
- **THEN** recovery proceeds using the existing backup or restore behavior
- **AND** secrets-only restore checks for peers using any actual app-data attachment identifiable from the selected web containers if they exist

#### Scenario: Secrets-only restore on a rebuilt host
- **WHEN** no selected web container exists, the application configuration resolves and the project has no active web service or scheduler
- **THEN** secrets-only restore can proceed without an application mount or database container
