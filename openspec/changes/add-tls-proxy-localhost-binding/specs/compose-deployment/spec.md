# compose-deployment Delta

## ADDED Requirements

### Requirement: privacyIDEA is reachable only on the host loopback interface
Every operator-facing compose file in this repository SHALL publish the privacyIDEA service's plain-HTTP container port on `127.0.0.1` only, so a stack started as documented cannot serve credentials or tokens in the clear on a network interface. A publish beyond loopback SHALL require an operator-written override file that the repository does not track, and the repository SHALL document that override as the one deliberate way to accept the risk.

#### Scenario: The development stack publishes privacyIDEA on loopback
- **WHEN** `docker compose config` renders `docker-compose.yml` without a profile
- **THEN** the `pi` service publishes exactly one port, `127.0.0.1:8080`, and no published port of `pi` binds a non-loopback host address

#### Scenario: The documented example publishes privacyIDEA on loopback
- **WHEN** `docker compose config` renders `example/docker-compose-posgresql.yml`
- **THEN** the `privacyidea` service publishes exactly one port, `127.0.0.1:8080`

#### Scenario: The documented override is the only broad publish
- **WHEN** an operator reads the published deployment documentation
- **THEN** it shows the `compose.override.yaml` `ports: !override` form as the only way to publish privacyIDEA beyond loopback, states that doing so serves credentials in the clear, and states that the file is the operator's own and untracked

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
- **THEN** they hold the site name, the ACME account address, the certificate-source selection and the optional staging-CA switch, and no credential, private key or token value

#### Scenario: The certificate source is an operator choice
- **WHEN** an operator reads the published deployment documentation
- **THEN** it states that a publicly resolvable site obtains a public ACME certificate, that an internal deployment selects the local CA by name in `caddy.env`, and that the local CA's root certificate must be distributed to clients that are not on the host

### Requirement: The proxy runs unprivileged and reaches privacyIDEA over the compose network
The proxy SHALL bind only unprivileged container ports, so it needs no Linux capability, and SHALL reach `pi` over a compose network whose address range the repository fixes, without `pi` becoming reachable through a published port. The proxy SHALL keep the repository's service policy: the escalation refusal, every capability dropped, no capability addition, and bounded `json-file` logging.

#### Scenario: The proxy binds no privileged container port
- **WHEN** the `caddy` service's listener configuration and its published ports are read
- **THEN** its HTTP and HTTPS listeners are unprivileged container ports that map to host 80 and 443, so it runs with every capability dropped

#### Scenario: The proxy reaches privacyIDEA over the compose network
- **WHEN** the `tls` profile is enabled
- **THEN** `caddy` and `pi` join one compose network whose address range the repository fixes, the proxy's site configuration forwards to `pi` on its container port, and `pi`'s published port is still `127.0.0.1:8080`

#### Scenario: Every profile is rendered and the proxy keeps the service policy
- **WHEN** `docker compose config --profile '*'` renders `docker-compose.yml`
- **THEN** `caddy` is rendered and declares `security_opt: ["no-new-privileges:true"]`, `cap_drop: ["ALL"]`, no `cap_add` and the bounded `json-file` logging block

### Requirement: The reverse proxy's client address is an operator configuration step
The stack SHALL NOT set privacyIDEA's `Override Authorization Clients` setting itself: no bootstrap hook, image change or compose value SHALL apply it. The deployment documentation SHALL state the setting, the fixed proxy address to enter, and what a deployment observes until it is set — a proxied request is attributed to the proxy, so client-IP-based policies and the audit log see the proxy rather than the client.

#### Scenario: The proxy address is fixed and documented
- **WHEN** the `tls` profile is rendered and the deployment documentation is read
- **THEN** the `caddy` service has one fixed address on the shared compose network and the documentation names that exact address as the value for `Override Authorization Clients`

#### Scenario: The unset state is documented rather than hidden
- **WHEN** an operator reads the deployment documentation before setting the value
- **THEN** it states that privacyIDEA attributes proxied requests to the proxy until the setting is applied, and that the stack applies nothing automatically

#### Scenario: The stack does not apply the setting
- **WHEN** the compose files are rendered and `rootfs/` is read
- **THEN** neither the `tls` profile nor the image applies `Override Authorization Clients`, and disabling the profile leaves no privacyIDEA setting that has to be reversed

### Requirement: The public base URL is an operator-settable stack value
Both operator-facing stacks SHALL take privacyIDEA's public base URL from the environment, defaulting to `http://localhost:8080`, so a TLS deployment's token enrol and password reset links point at the proxy's public URL instead of a loopback address.

#### Scenario: The default stack keeps the loopback base URL
- **WHEN** either operator-facing stack is rendered with no base URL in the environment
- **THEN** the privacyIDEA service's `PI_BASE_URL` is `http://localhost:8080`

#### Scenario: A TLS deployment sets the public URL
- **WHEN** `PI_BASE_URL` is set to the proxy's public HTTPS URL and the stack is rendered
- **THEN** the rendered privacyIDEA service's `PI_BASE_URL` carries that value unchanged

### Requirement: Restated deployment facts stay in step
The repository documentation that restates the compose service set, the published ports or the compose hardening check's scope SHALL state the loopback-only privacyIDEA publish and the optional `tls` profile after this change, so no restatement contradicts the rendered stack.

#### Scenario: A restatement still exposes privacyIDEA
- **WHEN** `README.md`, `AGENTS.md`, `CLAUDE.md` or `docs/project-profile.md` describes the development stack after this change
- **THEN** it states that `pi` publishes on `127.0.0.1:8080` only and names the `tls` profile and its `caddy` service, and no such document claims that `pi` publishes `8080` on every interface

#### Scenario: The check's scope is restated
- **WHEN** a document describes what the declared compose hardening check enforces
- **THEN** it includes the exposure assertions this change adds and does not describe the check as covering only escalation, capability, logging and readiness

### Requirement: The compose hardening check refuses an exposed privacyIDEA port
The declared compose hardening check SHALL fail closed when a required compose file publishes the privacyIDEA service's plain-HTTP container port on a host address other than `127.0.0.1`, naming the file, the service and the published address. It SHALL also fail closed when the proxy service rendered with every profile enabled publishes a host port other than its client-facing 80 and 443, naming the file, the service and the offending port.

#### Scenario: A broad privacyIDEA publish is refused
- **WHEN** a required compose file publishes the privacyIDEA service's plain-HTTP container port on `0.0.0.0` or another non-loopback host address
- **THEN** the declared check exits non-zero naming the file, the service and the published address

#### Scenario: A proxy port outside its client-facing pair is refused
- **WHEN** the proxy service rendered with every profile enabled publishes a host port other than 80 and 443
- **THEN** the declared check exits non-zero naming the file, the service and the offending port

#### Scenario: The exposure contract holds
- **WHEN** every required compose file publishes privacyIDEA on loopback and the proxy on 80 and 443 only
- **THEN** the exposure assertions pass and the check's remaining assertions decide its exit status

## MODIFIED Requirements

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
