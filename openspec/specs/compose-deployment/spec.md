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

#### Scenario: Scheduler service is rendered
- **WHEN** `docker compose --profile cron config` renders `docker-compose.yml`
- **THEN** the scheduler service receives each secret only through `secrets:` and a `*_FILE` variable, exactly like the web service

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

#### Scenario: The scheduler service is covered
- **WHEN** `docker compose --profile cron config` renders `docker-compose.yml` and a supported secret appears inline in the scheduler service
- **THEN** the declared check exits non-zero and names the compose file

#### Scenario: Null pass-through entries are allowed only for the audit settings
- **WHEN** a rendered stack carries a null environment entry on any service or key other than one of the seven `PI_CRON_AUDIT_*` keys on `pi`, including any credential key
- **THEN** the declared check exits non-zero and names the service and key

#### Scenario: The audit pass-through entries satisfy the check
- **WHEN** the only null environment entries are the seven `PI_CRON_AUDIT_*` keys on `pi`, and none appears on any other service
- **THEN** the declared check exits zero, and its comment records that these non-secret settings are a deliberate host pass-through exception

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
The declared compose secret contract check SHALL compare each rendered secret reference to its expected form exactly, in the checker rather than after a shell capture removes trailing line feeds, so that a target or a variable value differing in any trailing character fails the check. An omitted target key SHALL be accepted as the implicit default `/run/secrets/<source>`; a target that is present but null, empty or not a string SHALL fail.

#### Scenario: A grant target ends in a line feed
- **WHEN** an operator-facing compose file grants a secret at a target ending in a line feed
- **THEN** the declared check exits non-zero and names the file, the service and the grant

#### Scenario: A secret file variable ends in a line feed
- **WHEN** an operator-facing compose file sets a secret file variable to a value ending in a line feed
- **THEN** the declared check exits non-zero and names the file, the service and the variable

#### Scenario: A grant renders no target
- **WHEN** a grant in an operator-facing compose file omits the target key, as Compose 2.24 renders the implicit default
- **THEN** the declared check accepts it as `/run/secrets/<source>` and passes

#### Scenario: A grant target is null or not a string
- **WHEN** a grant in an operator-facing compose file renders a null or a non-string target
- **THEN** the declared check exits non-zero and names the file, the service and the grant

### Requirement: Services refuse privilege escalation and privileged mode
Every service in an operator-facing compose file SHALL declare `security_opt: ["no-new-privileges:true"]`, and no service in one SHALL set `privileged: true`, so no process in it can gain privileges through a setuid binary, a file capability or Docker's privileged mode.

#### Scenario: The privacyIDEA development stack refuses escalation
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** `pi`, `pi-db`, `wp` and `wp-db` each declare `security_opt: ["no-new-privileges:true"]` and none declares `privileged: true`

#### Scenario: The documented example stack refuses escalation
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** `privacyidea` and `postgresql` each declare `security_opt: ["no-new-privileges:true"]` and neither declares `privileged: true`

#### Scenario: A service is added without the refusal or in privileged mode
- **WHEN** a service in an operator-facing compose file declares no `security_opt` entry carrying `no-new-privileges:true`, or sets `privileged: true`
- **THEN** the declared compose hardening check exits non-zero naming the file and the service

### Requirement: Services drop every capability and add none
Every service in an operator-facing compose file SHALL declare `cap_drop: ["ALL"]`, except the named, measured exceptions in "The capability-drop exceptions are named", which MAY omit the drop. No service SHALL declare a `cap_add` entry, the named exceptions included; a service that needs a capability SHALL amend this requirement in the change that records the need and its evidence. A service that runs an image built from this repository's Dockerfile SHALL always drop every capability.

#### Scenario: The privacyIDEA development stack drops every capability
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** `pi` declares `cap_drop: ["ALL"]`, only `pi-db`, `wp` and `wp-db` may omit the drop, and no service declares `cap_add`

#### Scenario: The documented example stack drops every capability
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** `privacyidea` declares `cap_drop: ["ALL"]`, only `postgresql` may omit the drop, and neither service declares `cap_add`

#### Scenario: A capability addition is rejected
- **WHEN** a service in an operator-facing compose file declares a `cap_add` entry, or a service outside the named exceptions declares no `cap_drop: ["ALL"]`
- **THEN** the declared compose hardening check exits non-zero naming the file and the service

### Requirement: The capability-drop exceptions are named
Only these file, service and image combinations MAY retain the image's default capability set: `docker-compose.yml` `pi-db` and `wp-db` on `mariadb:10.11`, `docker-compose.yml` `wp` on `wordpress:6`, and `example/docker-compose-posgresql.yml` `postgresql` on `postgres:14`, each observed to fail its entrypoint with every capability dropped. No other service SHALL omit its capability drop.

#### Scenario: The named exceptions are the only services without a drop
- **WHEN** the operator-facing compose files are rendered
- **THEN** only the named combinations `pi-db`, `wp`, `wp-db` and `postgresql` may omit the drop, no service outside that set omits it, and every service declares no `cap_add`

#### Scenario: An unlisted service appears without a drop
- **WHEN** a compose service that is not one of the named exceptions declares neither `cap_drop: ["ALL"]` nor a capability drop that removes every capability
- **THEN** the declared compose hardening check exits non-zero naming the file and the service

### Requirement: Capability exceptions come from evidence, not image origin
A named exception MAY declare `cap_drop: ["ALL"]` itself when the change that does so records the service starting under the drop, and the check SHALL accept either form for those combinations. An exception SHALL NOT be inferred from image origin, and a new service SHALL either drop every capability or carry a reviewed, measured exception.

#### Scenario: An exception may drop every capability with recorded evidence
- **WHEN** a named exception declares `cap_drop: ["ALL"]` in a change that records the service starting under it
- **THEN** the declared check accepts the service, and the recorded observation is what justifies the drop

#### Scenario: A new third-party service is not exempt by its image
- **WHEN** a service is added on an image the repository has not measured, without a capability drop and without a recorded exception
- **THEN** the declared check exits non-zero naming the file and the service, whatever the service's image

### Requirement: Container logs are rotated per service
Every service in `docker-compose.yml` and `example/docker-compose-posgresql.yml` SHALL use the `json-file` logging driver with `max-size: "10m"` and `max-file: "5"`, so a long-running stack retains at most five 10 MB log files per container instead of growing until the host disk fills. The bound SHALL be declared per service rather than inferred from a host or daemon default.

#### Scenario: The privacyIDEA development stack bounds its logs
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** each of `pi`, `pi-db`, `wp` and `wp-db` declares the `json-file` driver with `max-size: "10m"` and `max-file: "5"`

#### Scenario: The documented example stack bounds its logs
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** each of `privacyidea` and `postgresql` declares the `json-file` driver with `max-size: "10m"` and `max-file: "5"`

#### Scenario: A service loses one logging option
- **WHEN** a service in an operator-facing compose file declares the `json-file` driver without `max-size` or `max-file`, or with a different value
- **THEN** the declared compose hardening check exits non-zero naming the file and the service

### Requirement: The privacyIDEA service reports readiness through compose
The operator and PostgreSQL example web services SHALL use the image's readiness probe with the same timing. The probe SHALL report web readiness without controlling the web container's own startup or restart. Compose SHALL use the status to order services that depend on healthy web.

#### Scenario: The privacyIDEA development stack declares the probe
- **WHEN** `docker compose config` renders `docker-compose.yml`
- **THEN** `pi` declares a `healthcheck` whose command is `/usr/local/bin/privacyidea_healthcheck.sh`, with interval `30s`, timeout `5s`, retries `3` and start period `30s`

#### Scenario: The documented example stack declares the probe
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** `privacyidea` declares the same `healthcheck` command and settings

#### Scenario: The compose probe matches the image probe
- **WHEN** a rendered compose file and the image's `Config.Healthcheck` are compared
- **THEN** both invoke `/usr/local/bin/privacyidea_healthcheck.sh` with interval 30 seconds, timeout 5 seconds, 3 retries and a start period of 30 seconds, after the inspect durations are normalised from nanoseconds

#### Scenario: Compose consumes the web readiness report
- **WHEN** Compose starts the operator scheduler or the optional proxy
- **THEN** it waits for the web container to report healthy before starting the dependent service

### Requirement: The compose hardening check inventories every compose file
The declared check SHALL inventory every tracked YAML file whose basename contains `compose` at any depth, case-insensitively, and SHALL match basenames only, never directory names. It SHALL require `docker-compose.yml` and `example/docker-compose-posgresql.yml`, SHALL classify `docker-compose-test.yml` and `docker-compose-backup-test.yml` as CI fixtures, and SHALL fail closed, naming the path, on an unclassified candidate or an inventory error.

#### Scenario: An unclassified compose file is refused
- **WHEN** a tracked YAML file whose basename contains `compose` is neither one of the two required files nor a classified fixture
- **THEN** the declared check exits non-zero naming that path and does not treat it as absent

#### Scenario: An inventory error is refused
- **WHEN** the check cannot list the tracked files
- **THEN** the declared check exits non-zero with that error instead of reporting success

#### Scenario: The backup and restore fixture is classified rather than refused
- **WHEN** the backup and restore round-trip fixture `docker-compose-backup-test.yml` is tracked
- **THEN** the declared check classifies it as a CI fixture and reports no inventory failure for it, so the file is not renamed, relocated or reclassified as an operator stack to satisfy the inventory

### Requirement: The compose hardening check enforces the service policy
The check SHALL render each required compose file and SHALL fail closed, naming the path, the service where applicable and the failed rule, on a render error, a missing service the policy names, or any service that violates the escalation, capability, logging, readiness or exposure requirements. Pull-request CI SHALL run it.

#### Scenario: A render error is refused
- **WHEN** a required compose file fails to render
- **THEN** the declared check exits non-zero naming the file and the render error

#### Scenario: A missing expected service is refused
- **WHEN** a required operator-facing compose file renders without one of the services the policy names
- **THEN** the declared check exits non-zero naming the file and the missing service

#### Scenario: A policy violation is refused
- **WHEN** a required compose file renders a service that loses its escalation refusal, its capability drop, a logging option or its readiness healthcheck, or gains a capability addition or privileged mode
- **THEN** the declared check exits non-zero naming the path, the service and the failed rule

#### Scenario: The compose contract holds
- **WHEN** every required compose file renders the escalation refusal, the capability drop or its named exception, the bounded logging, the readiness healthcheck and the exposure rules the requirements define
- **THEN** the declared check exits zero

### Requirement: privacyIDEA is reachable only on the host loopback interface
Every operator-facing compose file in this repository SHALL publish the privacyIDEA service's plain-HTTP container port on `127.0.0.1` only, so a stack started as documented cannot serve credentials or tokens in the clear on a network interface. A publish beyond loopback SHALL require an operator-written override file the repository does not track, documented as the one deliberate way to accept the risk.

#### Scenario: The development stack publishes privacyIDEA on loopback
- **WHEN** `docker compose config` renders `docker-compose.yml` without a profile, and again with the `tls` profile enabled
- **THEN** in both renders the `pi` service publishes exactly one port, `127.0.0.1:8080`, and no published port of `pi` binds a non-loopback host address

#### Scenario: The documented example publishes privacyIDEA on loopback
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** the `privacyidea` service publishes exactly one port, `127.0.0.1:8080`

#### Scenario: The documented override is the only broad publish
- **WHEN** an operator reads the published deployment documentation
- **THEN** it shows the `compose.override.yaml` `ports: !override` form as the only way to publish privacyIDEA beyond loopback, states that doing so serves credentials in the clear, states that the file is the operator's own and untracked, and states the Compose version the replacement requires and what an older version does instead

### Requirement: The host-only guarantee is stated with its daemon conditions
The deployment documentation's startup prerequisites SHALL state the Docker Engine version and the network conditions under which a loopback publish keeps the port off the network, so an operator on an older Engine is never told the stack is protected.

#### Scenario: The host-only guarantee names its daemon condition
- **WHEN** an operator reads the deployment documentation's startup prerequisites
- **THEN** it states that the guarantee needs Docker Engine 28.0.0 or newer, because older releases let hosts on the same L2 segment reach ports published to localhost, and that no direct routing to the container network may be enabled

### Requirement: The tls profile adds a TLS-terminating proxy service
The development stack SHALL provide an optional `caddy` service gated by the `tls` compose profile, so enabling the profile adds a TLS-terminating reverse proxy in front of `pi` while the default stack is unchanged. The proxy SHALL run an image pinned by digest, SHALL read its site configuration from a tracked `Caddyfile` and its operator values from `caddy.env`, and SHALL publish only its client-facing host ports 80 and 443.

#### Scenario: The default stack omits the proxy
- **WHEN** `docker compose config` renders `docker-compose.yml` without a profile
- **THEN** no `caddy` service is rendered, no TLS port is published, and `pi` still publishes `127.0.0.1:8080` only

#### Scenario: The tls profile renders the proxy
- **WHEN** `docker compose config` renders `docker-compose.yml` with the `tls` profile enabled
- **THEN** `caddy` is rendered with the digest-pinned image, the mounted `Caddyfile`, the `caddy.env` reference, and host ports 80 and 443 published and no other

#### Scenario: Operator values carry no secret
- **WHEN** the tracked `caddy.env.example` and `Caddyfile` are read
- **THEN** they hold the site name, the mode, the ACME account address and the optional staging selection, and no credential, private key or token value

#### Scenario: The certificate source is an operator choice
- **WHEN** an operator reads the published deployment documentation
- **THEN** it states that a publicly resolvable site obtains a public ACME certificate, that an internal deployment selects the local CA by mode, and that the local CA's root certificate must be distributed to clients that are not on the host

### Requirement: The proxy network's range avoids the daemon's default pools
The proxy's compose network SHALL use a fixed range outside Docker's built-in default address pools, and SHALL keep the proxy's fixed address outside the network's dynamic allocation range. Because privacyIDEA joins the network whether or not the profile is enabled, a range that overlaps a built-in pool SHALL NOT be accepted.

#### Scenario: The range is outside the built-in pools
- **WHEN** the proxy's compose network declaration is read
- **THEN** its subnet lies outside `172.17.0.0/16`–`172.31.0.0/16` and `192.168.0.0/16`, and its dynamic range is a subset that excludes the proxy's fixed address

#### Scenario: A default start still creates the network
- **WHEN** the stack is started with the `tls` profile inactive, because privacyIDEA joins the network regardless
- **THEN** the network is created without an overlap against the daemon's own bridges, and a genuine overlap refuses the start rather than renumbering anything

#### Scenario: The trust value is the fixed address
- **WHEN** the deployment documentation names the value for `Override Authorization Clients`
- **THEN** it is the same address the compose file assigns to the proxy, not a range

### Requirement: A range collision is documented with its remedy
The deployment documentation SHALL name the proxy's range, the daemon's collision error, both causes of a collision — another copy of this stack and a host network already using the subnet — and the ordered remedy that changes the subnet, the dynamic range and the fixed address together and updates the trust value before admitting traffic.

#### Scenario: A collision names how to resolve it
- **WHEN** a second copy of the stack, or a host network on the same subnet, holds `10.95.0.0/24` and a start refuses
- **THEN** the documentation names the daemon's `Pool overlaps with other one on this address space` error, both causes, and the ordered renumber that includes the trust-value update

### Requirement: The proxy holds no capabilities and reaches privacyIDEA over one network
The proxy SHALL declare `cap_drop: ["ALL"]`, no `cap_add` and `no-new-privileges`, SHALL keep its state in the proxy's own volumes, and SHALL bind only container ports above the privileged range, so the process needs no Linux capability whatever user it runs as. It SHALL reach `pi` over one compose network whose address range the repository fixes, without `pi` becoming reachable through a published port.

#### Scenario: The proxy binds no privileged container port
- **WHEN** the `caddy` service's listener configuration and its published ports are read
- **THEN** its HTTP and HTTPS listeners are container ports above the privileged range that map to host 80 and 443

#### Scenario: The proxy holds no capability when it serves
- **WHEN** the proxy runs under the stack's hardening settings
- **THEN** `/proc/self/status` inside it reports `CapEff` and `CapBnd` of `0000000000000000` and `NoNewPrivs` of `1`, while it still binds both listeners and serves TLS

#### Scenario: The proxy reaches privacyIDEA over the compose network
- **WHEN** the `tls` profile is enabled
- **THEN** `caddy` and `pi` join one compose network whose address range the repository fixes, the proxy's site configuration forwards to `pi` on its container port, and `pi`'s published port is still `127.0.0.1:8080`

#### Scenario: Every profile is rendered and the proxy keeps the service policy
- **WHEN** `docker compose config --profile '*'` renders `docker-compose.yml`
- **THEN** `caddy` declares `security_opt: ["no-new-privileges:true"]`, `cap_drop: ["ALL"]`, no `cap_add` and the bounded `json-file` logging block, and its state mounts are the proxy's own volumes

### Requirement: The proxy validates operator input as whole values
Before substituting any value into its configuration the proxy SHALL validate the whole value, rejecting whitespace, control characters including carriage return and line feed, non-ASCII bytes and Caddyfile syntax punctuation. The site name SHALL be a whole DNS name of labels of 1–63 ASCII letters, digits or interior hyphens and never an IP literal. The account address SHALL be one conservative mailbox, unset in a mode that does not use it.

#### Scenario: Synthetic multiline and punctuated values are refused
- **WHEN** the site name contains a line feed, a trailing newline, whitespace, a control character or a Caddyfile syntax character
- **THEN** the container exits non-zero before any listener opens, and neither published port ever accepts a connection

#### Scenario: The site name is validated as a whole DNS name
- **WHEN** the site name carries a scheme, a port, a wildcard, an empty label, a label longer than 63 characters, an IP literal or a non-ASCII byte
- **THEN** the container exits non-zero naming the field, before any listener opens

#### Scenario: The account address is validated as one mailbox
- **WHEN** the account address lacks exactly one `@`, has an empty or punctuated local part, or a domain that fails the DNS rule
- **THEN** the container exits non-zero naming the field, before any listener opens

#### Scenario: An unused account address is unset
- **WHEN** the local-CA mode is selected and the file also sets an account address
- **THEN** the address is removed before the configuration is adapted, and the adapted configuration carries no account address

### Requirement: The accepted hostname fits the certificate lock name
The proxy SHALL accept a site name of at most 239 characters and SHALL refuse a longer one by field and reason, because the pinned proxy names its certificate-issuance lock `issue_cert_<host>.lock` and a file name stops at 255 bytes. A name the proxy accepts SHALL be one it can serve over HTTPS; a DNS-legal name it cannot serve SHALL be refused rather than accepted with a working redirect and no certificate.

#### Scenario: The longest name the proxy can serve is accepted
- **WHEN** the site name is 239 characters and satisfies the DNS rules
- **THEN** the proxy starts, obtains a certificate and answers over HTTPS

#### Scenario: A name past the servable bound is refused
- **WHEN** the site name is 240 characters and otherwise DNS-legal
- **THEN** the container exits non-zero naming the field and the length limit, and neither published port ever accepts a connection

### Requirement: The proxy refuses before serving and names only the field
When `caddy.env` is absent or any input is invalid the proxy SHALL exit non-zero before it opens a listener, and its diagnostic SHALL name the field and the reason only, never the rejected value. It SHALL NOT retry, fall back, or start with a partially validated configuration.

#### Scenario: The input file is absent or empty
- **WHEN** the proxy starts with `caddy.env` absent, or with the site name empty, while the profile is enabled
- **THEN** the container exits non-zero, names the unset site name, and neither published port ever accepts a connection

#### Scenario: The mode is outside the accepted set
- **WHEN** the mode is not one the proxy accepts
- **THEN** the container exits non-zero naming the field, and neither published port ever accepts a connection

#### Scenario: A required account address is missing
- **WHEN** a public mode is selected without an account address
- **THEN** the container exits non-zero naming the field, and neither published port ever accepts a connection

#### Scenario: The diagnostic carries no value
- **WHEN** any input is refused
- **THEN** the diagnostic names the field and the reason, and does not echo the rejected value or any other input value

### Requirement: The proxy serves HTTPS only and never falls back
The proxy's HTTP listener SHALL NOT proxy or serve privacyIDEA in plaintext. For the configured hostname it SHALL redirect to the canonical HTTPS origin, naming no internal port; any other `Host` SHALL be redirected to its own HTTPS origin rather than refused or forwarded, so no request is ever proxied in the clear. Each accepted mode SHALL configure exactly one certificate issuer, and a failed public issuer SHALL produce a failed TLS handshake rather than a certificate from another issuer.

#### Scenario: The configured hostname is redirected canonically
- **WHEN** a request for the configured hostname arrives on the proxy's HTTP listener
- **THEN** the response is a redirect to `https://<configured hostname>/…` that names no internal port, and no request is proxied from that listener

#### Scenario: Any other Host is redirected, never proxied
- **WHEN** a request arrives on the HTTP listener with a `Host` other than the configured hostname
- **THEN** the response redirects to that host's own HTTPS origin and nothing is forwarded to privacyIDEA

#### Scenario: Each mode has one issuer
- **WHEN** the proxy's configuration is adapted for each accepted mode
- **THEN** each adapts with exactly one issuer — the local CA or the one public directory that mode names — and no automatic issuer selection

#### Scenario: A failed public issuer does not fall back
- **WHEN** the selected public issuer cannot be reached and no certificate is held
- **THEN** the TLS handshake fails, no certificate from another issuer is presented, and the HTTP listener still only redirects

### Requirement: The reverse proxy's client address is an operator configuration step
The stack SHALL NOT set privacyIDEA's `Override Authorization Clients` setting itself: no bootstrap hook, image change or compose value SHALL apply it. The deployment documentation SHALL state the setting, the fixed proxy address to enter, where it is set, and what a deployment observes until it is set — a proxied request is attributed to the proxy, and because a policy that names the proxy address can still match, the stack is not fail-closed on this setting alone.

#### Scenario: The proxy address is fixed and documented
- **WHEN** the `tls` profile is rendered and the deployment documentation is read
- **THEN** the `caddy` service has one fixed address on the shared compose network and the documentation names that exact address as the value for `Override Authorization Clients`

#### Scenario: The unset state is documented rather than hidden
- **WHEN** an operator reads the deployment documentation before setting the value
- **THEN** it states that a proxied request is attributed to the proxy, that a policy naming the proxy address can still match, that the stack applies nothing automatically and is not fail-closed on this setting, and where the setting is changed

#### Scenario: Retiring the proxy needs the trust entry removed
- **WHEN** an operator retires or renumbers the proxy
- **THEN** the documentation says to remove the proxy's entry from `Override Authorization Clients` before the address is reused, keeping the entries that were there before and clearing the field if it was previously empty, because Compose never wrote that value

### Requirement: Admission into the TLS profile is verified before traffic
Before a deployment admits general traffic the operator SHALL keep ingress closed and verify, in order: that only privacyIDEA and the proxy are attached to the proxy's network and the proxy alone holds the fixed address; a narrowly scoped grant that preserves unrelated entries; and a known remote client's effective policy and audit address from an allowed test client. Only then SHALL general ingress be opened.

#### Scenario: The admission checks run in order with ingress closed
- **WHEN** an operator follows the deployment documentation to enable the profile
- **THEN** it requires the network-membership and address-ownership checks with general ingress closed, then the narrowly scoped grant, then the known-remote-client policy-and-audit check, and only then opening general ingress

#### Scenario: Attribution that collapses to a proxy or gateway keeps access closed
- **WHEN** the known remote client's effective policy or audit address is the proxy or a gateway rather than the client
- **THEN** the documentation keeps access closed until source preservation is restored, rather than treating the delegation as success

#### Scenario: Adding the entry preserves unrelated grants
- **WHEN** the setting already holds entries and the proxy's address is added
- **THEN** the documented procedure keeps those entries and adds the proxy's address, including for an operator whose field is not empty

### Requirement: A failed admission check is revoked, not kept
When an admission check fails the operator SHALL revoke the grant just added and keep general ingress closed. Revocation SHALL be confirmed before an address is released, overlapping entries and ranges included.

#### Scenario: A failed admission check revokes the grant
- **WHEN** the known-remote-client check fails after the grant has been added
- **THEN** the documentation requires revoking the grant just added and keeping general ingress closed

#### Scenario: Revocation is confirmed before release
- **WHEN** the proxy is retired, its address reassigned, or its ownership is uncertain
- **THEN** the stored configuration is checked to no longer grant that address through any entry or overlapping range before the address is released

### Requirement: The deployment prerequisites are documented
The deployment documentation SHALL state the Compose version this stack needs to render, the higher version the replacing override needs and what an older version does instead, and the consequence of publishing only the proxy's HTTPS container port, so an operator is never told a behaviour their version does not provide.

#### Scenario: The render floor is stated
- **WHEN** an operator reads the deployment documentation
- **THEN** it states that rendering the stack needs the Compose version that accepts the optional environment-file form, and that an older version is refused rather than silently rendered

#### Scenario: The override floor is stated
- **WHEN** an operator reads the override instructions
- **THEN** it states the Compose version at which the replacing tag takes effect, and that older versions accept it silently and append the broad mapping beside the loopback one

#### Scenario: A single-port publish is warned against
- **WHEN** an operator publishes only the proxy's HTTPS container port on the host
- **THEN** the documentation states that the redirect advertises the canonical HTTPS origin, so the port it names must be published or the redirect leads nowhere

### Requirement: The public base URL is an operator-settable stack value
Both operator-facing stacks SHALL take privacyIDEA's public base URL from the environment, defaulting to `http://localhost:8080`, so a TLS deployment's token enrol and password reset links point at the proxy's public URL instead of a loopback address.

#### Scenario: The default stack keeps the loopback base URL
- **WHEN** either operator-facing stack is rendered with no base URL in the environment
- **THEN** the privacyIDEA service's `PI_BASE_URL` is `http://localhost:8080`

#### Scenario: A TLS deployment sets the public URL
- **WHEN** `PI_BASE_URL` is set to the proxy's public HTTPS URL and the stack is rendered
- **THEN** the rendered privacyIDEA service's `PI_BASE_URL` carries that value unchanged

### Requirement: Restated deployment facts stay in step
The repository documentation that restates the compose service set, the published ports, the Compose floor or the compose hardening check's scope SHALL state the loopback-only privacyIDEA publish, the optional `tls` profile and the version floor after this change, so no restatement contradicts the rendered stack.

#### Scenario: A restatement still exposes privacyIDEA
- **WHEN** `README.md`, `AGENTS.md`, `CLAUDE.md` or `docs/project-profile.md` describes the development stack after this change
- **THEN** it states that `pi` publishes on `127.0.0.1:8080` only and names the `tls` profile and its `caddy` service, and no such document claims that `pi` publishes `8080` on every interface

#### Scenario: A restatement keeps an old floor
- **WHEN** the deployment documentation or a document describing the render checks states the Compose version the stack needs
- **THEN** it states the version the optional environment-file form requires, and no document still claims the older floor

#### Scenario: The check's scope is restated
- **WHEN** a document describes what the declared compose hardening check enforces
- **THEN** it includes the exposure assertions this change adds and does not describe the check as covering only escalation, capability, logging and readiness

### Requirement: The compose hardening check keeps every privacyIDEA publish on loopback
The declared compose hardening check SHALL assert, keyed by service rather than by container port, that every published port of the privacyIDEA service binds `127.0.0.1`, and SHALL name that service and the offending address in its diagnostic. It SHALL also fail closed when the proxy service rendered with every profile enabled publishes a host port other than its client-facing 80 and 443, naming the file, the service and the offending port.

#### Scenario: A broad privacyIDEA publish is refused
- **WHEN** a required compose file publishes a port of the privacyIDEA service on `0.0.0.0` or another non-loopback host address
- **THEN** the declared check exits non-zero naming the file, that service and the published address

#### Scenario: The proxy's own port is not mistaken for exposure
- **WHEN** the proxy publishes `80:8080` in the same render and a container-port-keyed assertion would flag it
- **THEN** the check's exposure assertion is keyed to the privacyIDEA service, so that publish is judged only by the proxy's 80/443 rule

#### Scenario: A proxy port outside its client-facing pair is refused
- **WHEN** the proxy service rendered with every profile enabled publishes a host port other than 80 and 443
- **THEN** the declared check exits non-zero naming the file, the service and the offending port

#### Scenario: The exposure contract holds
- **WHEN** every required compose file publishes privacyIDEA on loopback and the proxy on 80 and 443 only
- **THEN** the exposure assertions pass and the check's remaining assertions decide its exit status

### Requirement: The compose hardening check asserts the proxy's declaration
The declared compose hardening check SHALL assert, from the compose source rather than only from a rendered model, that the proxy declares the optional `caddy.env` environment file and a digest-pinned image, because a render resolves a service `env_file` into environment values and never exposes the reference. It SHALL fail closed naming the file and the missing or unpinned declaration.

#### Scenario: The environment-file reference is absent
- **WHEN** the proxy declares no `env_file` entry for `caddy.env`, or declares it without the optional form
- **THEN** the declared check exits non-zero naming the file and the service

#### Scenario: The image is not pinned by digest
- **WHEN** the proxy's image reference carries no `@sha256:` digest
- **THEN** the declared check exits non-zero naming the file, the service and the rule

### Requirement: The compose hardening check refuses an older Compose
The declared compose hardening check SHALL refuse a Compose older than the version the stack needs to render, exiting non-zero with a diagnostic that names the required floor and the feature that requires it, instead of reporting an unexplained render failure.

#### Scenario: An older Compose is refused
- **WHEN** the check runs where the Compose version is below the floor the optional environment-file form needs
- **THEN** it exits non-zero naming the floor and the reason, before it renders any file

### Requirement: Retiring the TLS proxy is an ordered operation
The deployment documentation SHALL give the retirement as ordered steps: remove the trust entry, remove only the proxy and keep its volumes, undo any broad override and restore the base URL, recreate privacyIDEA, then verify that only `127.0.0.1:8080` remains.

#### Scenario: The retirement steps are ordered
- **WHEN** an operator reads the retirement procedure
- **THEN** the trust entry is removed before the proxy is stopped, the proxy is removed without stopping unrelated services, its volumes are kept, and the verification of loopback-only with no proxy listener is the last step

#### Scenario: A full revert reopens plain HTTP
- **WHEN** an operator reverts the compose file instead of retiring only the proxy
- **THEN** the documentation states that plain HTTP is served on every interface again unless the loopback binding is retained

### Requirement: The project network follows privacyIDEA's membership
privacyIDEA keeps its membership of the project network in every profile state, so the network exists whenever the stack runs and cannot be removed while privacyIDEA is attached. The documentation SHALL give the steps that detach privacyIDEA, recreate it and then remove the network when the range must be freed or renumbered.

#### Scenario: The project network follows privacyIDEA's membership
- **WHEN** the proxy service is removed and the profile disabled
- **THEN** the documentation states that the network remains because privacyIDEA is still attached, that removing it then fails with active endpoints, and the ordered steps to detach privacyIDEA, recreate it and remove the network when the range must be freed or renumbered

### Requirement: The scheduler service is part of the operator stack
The operator Compose stack SHALL offer an opt-in scheduler using the web image, app-state mount, keys, DB settings and secret files. Compose SHALL wait for healthy web and database services before starting cron. Web SHALL own initialization. Cron SHALL have a stable node identity, a two-minute stop grace, no audit rotation settings and no HTTP probe.

#### Scenario: The cron profile is opt-in
- **WHEN** an operator starts the operator compose stack without the cron profile
- **THEN** the web and database services start and no scheduler container is created

#### Scenario: Scheduler service is defined
- **WHEN** an operator starts the stack with the cron profile
- **THEN** a scheduler service from the same image starts with the web role's database settings and secret files

#### Scenario: The scheduler inherits the web role's data and keys
- **WHEN** the scheduler service starts in the operator stack
- **THEN** it sees the same app-state content and encryption keys as the web service, including a mount that already holds the web role's data

#### Scenario: The scheduler has a stable node identity and no HTTP probe
- **WHEN** the operator stack is rendered with the cron profile
- **THEN** the scheduler has a stable node name a periodic task can target, a node identity distinct from the web role, and the image's HTTP health probe disabled

#### Scenario: The scheduler carries no audit rotation settings
- **WHEN** the operator stack is rendered with the cron profile
- **THEN** none of the seven audit rotation environment settings appears on the scheduler service

#### Scenario: Stop grace period
- **WHEN** the scheduler service stops
- **THEN** it is given two minutes before the container runtime terminates it

#### Scenario: Database ordering
- **WHEN** web reports healthy but the database has yet to report healthy
- **THEN** Compose waits for the database to report healthy before starting the scheduler

#### Scenario: The inherited volume orders container start, not bootstrap
This legacy scenario title refers to the previous start-order gate.
- **WHEN** the web container has started and shares app state with cron while bootstrap is still in progress
- **THEN** Compose keeps cron stopped until web reports healthy, even when the shared mount is available.

#### Scenario: Cold startup waits for healthy dependencies
- **WHEN** an operator starts the cron service and its dependencies from an uninitialized operator stack
- **THEN** Compose starts the scheduler only after both the database and the initialized web service report healthy, and the scheduler passes its own preflight before running tasks

#### Scenario: Warm startup reapplies dependency ordering
- **WHEN** an operator stops the initialized operator stack, keeps its data, and brings the cron service and its dependencies back up
- **THEN** Compose waits for both services to report healthy again before starting the scheduler, which can use the retained app state

#### Scenario: Slow initialization can be retried
- **WHEN** the database is healthy and web exhausts its health retry budget while initialization is still progressing
- **THEN** Compose reports an unhealthy dependency and leaves the scheduler unstarted
- **AND** once web reports healthy, rerunning the same startup invocation starts the scheduler if both dependencies are healthy
- **AND** the operator instructions explain how to check health, wait and retry

#### Scenario: Failed initialization holds the scheduler
- **WHEN** web initialization fails before the web service reports healthy
- **THEN** the scheduler does not start or run tasks
- **AND** the operator instructions direct the operator to web logs for initialization errors and to Docker health state for probe output before retrying

#### Scenario: The gate follows the supported web listener
- **WHEN** the operator starts the cron profile with a supported default or custom HTTP bind or native TLS bind
- **THEN** Compose waits for a healthy status from the actual web listener before starting cron

#### Scenario: The documented cleanup stops the scheduler
- **WHEN** an operator runs the repository's documented cleanup target
- **THEN** the scheduler service is stopped with the web and database services and no scheduler process keeps the data directory locked

#### Scenario: Local run target stays single-service
- **WHEN** an operator runs the repository's local run target
- **THEN** only the web role starts, and the README documents how to start the scheduler service separately

#### Scenario: The documented local scheduler start selects a built image
- **WHEN** an operator follows the documented local build and scheduler startup sequence from a clean checkout
- **THEN** Compose uses the image produced by the documented build for both web and cron and starts cron after both dependencies report healthy

### Requirement: The web service owns audit rotation settings and its stop grace
The operator compose stack SHALL put the seven `PI_CRON_AUDIT_*` variables on the `pi` service only as pass-through environment entries without `=` (never `${…:-}` or `${…-}`), leaving an unset host variable removed and an explicit blank one empty, add none to the scheduler, and give `pi` a stop grace period of three minutes strictly above Gunicorn's effective graceful timeout (120 seconds by default).

#### Scenario: Audit settings are on the web service as pass-through entries
- **WHEN** the operator stack is rendered
- **THEN** the `pi` service lists the seven `PI_CRON_AUDIT_*` variables as environment entries without `=`, carries a three-minute stop grace period, and no other service carries them

#### Scenario: Absent and blank stay distinct
- **WHEN** an operator leaves one `PI_CRON_AUDIT_*` variable out of the environment and supplies another as an empty string
- **THEN** the rendered stack leaves the first variable as a null entry removed from the container and keeps the second explicitly blank, so the server can distinguish absent from invalid

#### Scenario: Stop grace leaves headroom above Gunicorn's graceful timeout
- **WHEN** the `pi` service is stopped
- **THEN** its stop grace period is strictly greater than Gunicorn's effective graceful timeout, so the arbiter's graceful limit is the inner rotation-drain bound and Docker's grace the outer

#### Scenario: Rotation works without the scheduler on a file-backed SQLite destination
- **WHEN** an operator runs only the web and database services without the `cron` profile and the loaded effective audit destination is an existing file-backed SQLite file
- **THEN** the web service carries its audit settings and runs audit rotation on its schedule

#### Scenario: The shipped MariaDB stack gets no automatic rotation
- **WHEN** the operator stack is rendered with its MariaDB database and no file-backed SQLite audit override
- **THEN** the effective audit destination is external, so the web role refuses rotation with the unsafe-destination pair and no audit rows are deleted; external audit rotation is documented as deferred

### Requirement: The operator stack persists shared application state
The root operator stack SHALL attach web and the opt-in scheduler to one explicitly declared persistent app-state mount. The default SHALL be project-scoped. The deployment SHALL preserve its existing project, service, database and proxy identities.

#### Scenario: Both roles resolve the same actual mount
- **WHEN** an operator enables the scheduler with the default volume or a deployment override for app state
- **THEN** web and the scheduler have the same effective mount destination and source, and both see the same application state and keys

#### Scenario: Existing deployment identities are preserved
- **WHEN** an operator renders the root stack with the existing project selection and enables or disables its optional profiles
- **THEN** the existing project and service identities and database and proxy volume names are preserved

#### Scenario: Fresh deployment initializes persistent state
- **WHEN** an operator starts a fresh root deployment on SQLite or MariaDB
- **THEN** web becomes ready with the configured admin, and the new persistent mount holds its bootstrap marker and keys and, on SQLite, its database

#### Scenario: Container replacement preserves existing app state
- **WHEN** an operator stops and starts, brings down and back up without requesting volume removal, or forcibly recreates an initialized root deployment on SQLite or MariaDB
- **THEN** the services reuse the selected app-state source with the original marker and keys, the existing admin can log in, the same enrolled HOTP token accepts the next valid code, and the original and newly signed audit entries verify against the retained signing state

### Requirement: Legacy application state migration is documented
The deployment documentation SHALL provide a migration and rollback procedure for legacy anonymous mounts and operator bind mounts. The procedure SHALL preserve the source and matching database recovery point through verification and preserve the runtime ownership and permissions of the migrated state.

#### Scenario: Operator identifies and transfers the actual legacy mount
- **WHEN** an operator prepares to replace a legacy root deployment using an anonymous volume or a bind mount
- **THEN** the procedure identifies the actual source before container removal, drains both roles before switching mounts, maps the recorded source or a verified offline copy to both roles, and verifies the effective sources match and the expected state is present before resuming normal operation

#### Scenario: Operator reattaches a legacy source directly
- **WHEN** the operator chooses direct reattachment of a verified legacy source
- **THEN** the procedure attaches that source to both roles without copying data

#### Scenario: Operator copies to an empty destination offline
- **WHEN** the operator chooses to copy app state offline
- **THEN** before copying the procedure verifies that the destination is distinct from the source, empty and under the operator's exclusive control, and mounts the source read-only for the copy

#### Scenario: Operator stops when the source or copy destination cannot be verified
- **WHEN** the source or its matching database is uncertain, or the destination for an offline copy is populated, inaccessible or cannot be verified as distinct, empty and exclusively controlled
- **THEN** the procedure directs the operator to stop before copying or starting either writer, leaving both trees intact without clearing or merging files

#### Scenario: Operator retains the original state through verification
- **WHEN** the operator validates the migrated SQLite or MariaDB deployment or needs to reverse a failed cutover
- **THEN** the procedure retains the old app mount and matching database recovery point, checks the keys, marker, admin, an enrolled token and signed audit history on the migrated deployment, and describes how to reconnect the recorded source and matching database with the previous deployment configuration
