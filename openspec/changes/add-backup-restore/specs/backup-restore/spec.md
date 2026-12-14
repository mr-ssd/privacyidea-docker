# Spec Delta

## Purpose

Captures a deployment's database, encryption and audit keys and the secret files a restore needs into one verified archive, and installs that archive into a deployment that then serves with the archived data.

## ADDED Requirements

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
- **THEN** the archive is readable and writable only by its owner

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
- **THEN** the staging tree is created and owned by the invoking user, no member is extracted by a privileged process, and only after verification does a privileged install step copy verified members into the deployment

### Requirement: Restore installs the archived state without silently replacing a differing key
A restore SHALL install the archived keys, database and bootstrap marker as one unit, give the installed tree to the application user and its group so the deployment can write it, and SHALL refuse to replace an existing key file whose content differs from the archive unless the operator forces it. It SHALL leave the encryption-key canary row untouched.

#### Scenario: Restore into a fresh data volume
- **WHEN** the operator restores an archive into a fresh data volume of a stopped deployment
- **THEN** the key directory, the database and the bootstrap marker hold the archived content
- **AND** the installed files are owned by the application user and its group, with the key files readable only by that user

#### Scenario: Installed state is owned by the application user
- **WHEN** the restore runs with the privileges it needs to write the data volume
- **THEN** the application user can read every installed key file and write the data directory, so the first post-restore start does not fail on ownership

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

#### Scenario: External database is restored
- **WHEN** the archive holds a dump for an external database that holds no tables, or the operator forces the restore
- **THEN** the restore recreates that database from the dump, and refuses with no write when the database service is not reachable
- **AND** it writes the keys and marker before reporting success, so the first post-restore start finds them

#### Scenario: External database holding tables is not dropped
- **WHEN** the target external database already contains tables and no force was requested
- **THEN** the restore writes nothing, names the database and exits non-zero, so a populated database is never dropped by a plain run

#### Scenario: Restore keeps the encryption-key canary consistent
- **WHEN** the restore has installed the archived keys and database
- **THEN** the key-versus-database check reports that the key matches the restored database, and the restore never deletes or rewrites the canary row

### Requirement: Restore installs the archived application secrets into the stack's secret files
A restore SHALL install the archived `pi_secret_key`, `pi_pepper` and, for an external database, `pi_db_password` members to the host secret-file paths the rendered stack maps, refuse to replace an existing file whose value differs unless the operator forces it, and keep the secret directory accessible only to its owner.

#### Scenario: Restored deployment receives the archived secrets
- **WHEN** the host secret files are missing or already hold the archived values
- **THEN** after the restore they hold the archived values, so the restored deployment starts with the application secret and pepper its database was built with

#### Scenario: Restore refuses a differing secret file
- **WHEN** an existing secret file differs from the archived member and no force was requested
- **THEN** the restore leaves that file unchanged and exits non-zero, naming the file without printing its value

#### Scenario: Secret directory stays private
- **WHEN** the restore has installed the secret files
- **THEN** the secret directory is accessible only to its owner and each installed file keeps the mode the repository's secret generation produces

### Requirement: A restored deployment serves with the archived data and keys
After a restore, starting the deployment SHALL serve privacyIDEA with the archived database and keys, without re-running bootstrap and without regenerating key material.

#### Scenario: Restored deployment answers readiness
- **WHEN** the restored deployment is started with the same secret values the archive was taken with
- **THEN** its readiness endpoint reports ready, and it serves with the archived tokens and admin

#### Scenario: Restore preserves the bootstrap marker
- **WHEN** the restored data volume already holds the archived bootstrap marker
- **THEN** the first post-restore start skips bootstrap and does not recreate the admin or the database tables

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
The repository SHALL declare a check that performs a backup and restore round trip against the built image, and pull-request CI SHALL run it on both architectures.

#### Scenario: Round trip runs in CI
- **WHEN** a pull request runs CI
- **THEN** the round-trip check runs on amd64 and on arm64 against the image that job builds, and its failure fails the job
