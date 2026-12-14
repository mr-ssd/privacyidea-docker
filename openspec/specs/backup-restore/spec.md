# backup-restore Specification

## Purpose

Captures a deployment's database — the SQLite file or a logical dump for an external database — together with its encryption and audit keys and the secret files a restore needs into one verified archive, and installs a SQLite archive into a deployment that then serves with the archived data.

## Requirements

### Requirement: A backup archive holds the database, the keys and the required secret files
A backup SHALL produce one archive that contains the deployment's database (the SQLite file, or a logical dump for an external database), the encryption key, the audit keypair, the bootstrap marker and the secret files a restore needs, accompanied by a manifest recording a format version, the database vendor and a checksum for every member, so that a database is never recoverable apart from the keys that decrypt it.

#### Scenario: SQLite deployment is backed up
- **WHEN** the operator runs the backup against a stopped SQLite deployment
- **THEN** the archive contains the SQLite database file, the key directory, the bootstrap marker and the two application secret files
- **AND** the manifest lists every member with its checksum and names the database vendor

#### Scenario: External-database deployment is backed up
- **WHEN** the operator runs the backup against a deployment whose stack uses a MariaDB, MySQL or PostgreSQL database
- **THEN** the archive contains a logical dump of that database, the key directory, the bootstrap marker, the two application secret files and the database password file
- **AND** the manifest names the database vendor the dump came from

#### Scenario: Backup refuses while the application runs
- **WHEN** the backup is invoked while the stack's application service is running
- **THEN** it writes no archive and exits non-zero, naming the service that must be stopped first

#### Scenario: Backup refuses when a required input is missing
- **WHEN** the stack's key directory, database password file or rendered configuration cannot be read
- **THEN** the backup writes no archive and exits non-zero, naming the missing input

#### Scenario: Backup refuses when the data volume cannot be determined
- **WHEN** no application container exists for the stack, or no service or more than one service identifies itself as the application
- **THEN** the backup writes no archive and exits non-zero, naming what it could not resolve and how to make it resolvable

### Requirement: Backups can be encrypted for unattended use
A backup SHALL encrypt its archive with `age` when encryption is requested, and SHALL refuse to write anything when encryption is requested but the tool or the recipient is unavailable.

#### Scenario: Encryption is requested and age is available
- **WHEN** the operator requests an encrypted backup and provides an age recipient on a host that has `age`
- **THEN** the only archive written is an encrypted one, and no plaintext archive remains on disk

#### Scenario: Encryption is requested and age is missing
- **WHEN** the operator requests an encrypted backup on a host without a usable `age` or without a recipient
- **THEN** no archive is written and the command exits non-zero, naming what is missing

#### Scenario: Unencrypted archive is owner-only
- **WHEN** a backup completes without encryption
- **THEN** the archive is readable and writable only by its owner from the moment it is created, and the archive directory must be owner-only or the backup refuses

#### Scenario: Encrypted backup keeps plaintext off disk
- **WHEN** a backup is encrypted
- **THEN** the staged database, keys and secret files live in memory-backed storage that the run refuses to substitute with disk, and no plaintext archive or temporary is left behind when the run is interrupted

### Requirement: Restore verifies the archive before writing anything
A restore SHALL extract the archive on the host into a staging location as the unprivileged invoking user, verify the manifest format version and the checksum of every member, and write nothing into the deployment or the stack's secret files until that verification succeeds. Extraction SHALL run before any privileged step, and only verified members are installed afterwards.

#### Scenario: Archive verifies
- **WHEN** a restore runs against an archive whose format version is known and whose member checksums all match
- **THEN** it proceeds to install the archived state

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
- **WHEN** the restore is invoked while the stack's application service is running
- **THEN** it writes nothing and exits non-zero, naming the service that must be stopped first

#### Scenario: Restore refuses when the data volume cannot be determined
- **WHEN** no application container exists for the stack, so the volume the running deployment would use cannot be named
- **THEN** the restore writes nothing and exits non-zero, naming the missing container and the command that recreates it

#### Scenario: Archive was built for another database vendor
- **WHEN** the archive's manifest names a database vendor other than SQLite
- **THEN** the restore writes nothing and exits non-zero, naming the vendor, and forcing does not bypass the refusal
- **AND** it points at restoring the secrets with the secrets-only option and at the separate change that owns external-database restore

#### Scenario: Restore keeps the encryption-key canary consistent
- **WHEN** the restore has installed the archived keys and database
- **THEN** the key-versus-database check reports that the key matches the restored database, and the restore never deletes or rewrites the canary row
- **AND** the check runs against a throwaway copy, so the installed database keeps the archived bytes and the archived state is never rewritten by it

### Requirement: Restore installs the archived application secrets into the stack's secret files
A restore SHALL install the archived `pi_secret_key`, `pi_pepper` and, when the archive carries one, `pi_db_password` member to the host secret-file paths the rendered stack maps, refuse to replace an existing file whose value differs unless the operator forces it, and keep the secret directory accessible only to its owner.

#### Scenario: Restored deployment receives the archived secrets
- **WHEN** the host secret files are missing or already hold the archived values
- **THEN** after the restore they hold the archived values, so the restored deployment starts with the application secret and pepper its database was built with

#### Scenario: Restore refuses a differing secret file
- **WHEN** an existing secret file differs from the archived member and no force was requested
- **THEN** the restore leaves that file unchanged and exits non-zero, naming the file without printing its value

#### Scenario: Secret directory stays private
- **WHEN** the restore has installed the secret files
- **THEN** the secret directory is accessible only to its owner and each installed file keeps the mode the repository's secret generation produces

#### Scenario: Secrets of an external-database archive are installed only when asked
- **WHEN** the archive was built for an external database and the operator asks for the secrets only
- **THEN** the archived secret members are installed to the rendered host paths and no database is written

### Requirement: Restore can seed the archived secrets before the deployment exists
A restore SHALL install only the archived secret members, verified as a full restore verifies them, without requiring an application container, so a rebuilt host can seed the archived database credential before a database that this change does not restore initializes.

#### Scenario: Secrets are restored before the deployment exists
- **WHEN** the operator restores only the archived secret files, and no application container exists yet
- **THEN** the tool verifies the archive as a full restore does and installs the archived secret members to the paths the rendered stack maps, so a fresh external database can initialize with the archived credential

### Requirement: A restore accepts only an archive the operator trusts
A restore SHALL treat the manifest as proof of integrity only and SHALL require the operator to establish trusted custody or independently authenticated provenance of the archive. No member of an archive SHALL ever be executed as a command or passed as a client argument.

#### Scenario: Provenance is the operator's responsibility
- **WHEN** the operator restores an archive
- **THEN** the tooling and the runbook state that a matching checksum does not prove who produced the archive, and that the operator must take it from trusted custody or authenticate it independently first

#### Scenario: Archive contents never become commands
- **WHEN** the restore processes any archive
- **THEN** no member is interpreted as a command or a client argument, and a database dump is only ever loaded by the separate change that owns external-database restore

### Requirement: A restored deployment serves with the archived data and keys
After a restore, starting the deployment SHALL serve privacyIDEA with the archived database and keys, without re-running bootstrap and without regenerating key material. A restore SHALL NOT upgrade the schema itself; the first start applies the upgrade only when the deployment's auto-update setting is enabled.

#### Scenario: Restored deployment answers readiness
- **WHEN** the restored deployment is started with the same secret values the archive was taken with
- **THEN** its readiness endpoint reports ready, and it serves with the archived tokens and admin

#### Scenario: Restore preserves the bootstrap marker
- **WHEN** the restored data volume already holds the archived bootstrap marker
- **THEN** the first post-restore start skips bootstrap and does not recreate the admin or the database tables

#### Scenario: Schema upgrade is left to the first start
- **WHEN** the archived database schema is older than the running image
- **THEN** the restore installs it unchanged and the first start applies the upgrade only when the auto-update setting is enabled, so the operator enables it and restarts when a version transition is needed

### Requirement: make targets expose backup and restore
The repository's operator entry points SHALL expose a backup target and a restore target that take the archive path as an argument and pass operator options through, so the documented commands are the only way to run the tooling.

#### Scenario: Backup target runs a backup
- **WHEN** the operator runs the backup target, with or without extra options
- **THEN** it runs the backup for the repository's stack and reports the archive it wrote

#### Scenario: Restore target requires an archive
- **WHEN** the operator runs the restore target without an archive path
- **THEN** it prints the expected usage and exits non-zero without writing anything

### Requirement: Backup artifacts stay out of version control and the image build
The archive directory SHALL be excluded from version control and from the Docker build context, so a file that holds a database and its keys is never committed or shipped in an image.

#### Scenario: Archive directory is ignored by git and by the build context
- **WHEN** an archive is written under the archive directory
- **THEN** git ignores it and the image build context excludes it

### Requirement: The backup and restore round trip is checked in pull-request CI
The repository SHALL declare a check that performs a backup and restore round trip for a SQLite deployment against the built image and a backup-only check for an external database, and pull-request CI SHALL run the round trip on both architectures.

#### Scenario: Round trip runs in CI
- **WHEN** a pull request runs CI
- **THEN** the round-trip check runs on amd64 and on arm64 against the image that job builds, and its failure fails the job

#### Scenario: External-database backup is checked in CI
- **WHEN** a pull request runs CI
- **THEN** a backup-only scenario runs against an external database on amd64 and asserts that the archive carries a logical dump, the keys, the marker, the secret files and a manifest naming that vendor
