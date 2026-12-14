# compose-deployment Delta

## ADDED Requirements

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

## MODIFIED Requirements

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
