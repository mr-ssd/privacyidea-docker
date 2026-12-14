# container-build Specification

## ADDED Requirements

### Requirement: The runtime image declares a readiness healthcheck
The runtime image SHALL ship `/usr/local/bin/privacyidea_healthcheck.sh` executable and SHALL declare a `HEALTHCHECK` that runs it with an interval of 30 seconds, a timeout of 5 seconds, 3 retries and a start period of 30 seconds. The probe SHALL observe readiness only: it SHALL NOT replace the entrypoint, gate startup, restart the container or alter the `exec` handoff to gunicorn.

#### Scenario: Image metadata declares the probe
- **WHEN** an image built from this repository is inspected
- **THEN** `Config.Healthcheck` runs `/usr/local/bin/privacyidea_healthcheck.sh` with interval `30s`, timeout `5s`, retries `3` and start period `30s`

#### Scenario: The probe runs as the runtime user
- **WHEN** the probe runs inside a container started from the image with every capability dropped and `no-new-privileges` set
- **THEN** it executes as `nobody` and succeeds against a container that serves readiness, needing no capability and gaining none

#### Scenario: A container that never serves readiness
- **WHEN** the container refuses startup before gunicorn serves, for example after an encryption-key mismatch against the database canary
- **THEN** the probe never reports healthy, and the container exits with its own refusal status, 2 for the mismatch, unchanged by the probe

#### Scenario: The probe executable is missing
- **WHEN** the image no longer ships the probe script, or ships it without execute permission
- **THEN** the structure test fails naming the path, and every health status the image reports is a failed probe rather than a silent success

### Requirement: The readiness probe follows the listener the entrypoint serves
The probe SHALL select the listener the entrypoint serves: HTTPS when both `/etc/privacyidea/server.key` and `server.crt` are regular files, on `PI_SSLPORT` (unset or empty means 8443), otherwise HTTP on `GUNICORN_PORT` (unset means 8080). A nonempty `GUNICORN_BIND` overrides either port and is accepted only as `0.0.0.0:<port>` or `127.0.0.1:<port>`; HTTP without it accepts the same two hosts in `GUNICORN_HOST`, default `0.0.0.0`.

#### Scenario: The default HTTP listener
- **WHEN** no TLS files are mounted and neither `GUNICORN_PORT` nor `GUNICORN_BIND` is set
- **THEN** the probe requests `http://127.0.0.1:8080/healthz/readyz` and succeeds once privacyIDEA serves readiness

#### Scenario: TLS files select HTTPS on PI_SSLPORT
- **WHEN** both `/etc/privacyidea/server.key` and `server.crt` are regular files
- **THEN** the probe requests `https://127.0.0.1:<PI_SSLPORT>/healthz/readyz`, 8443 when `PI_SSLPORT` is unset, with `-k` for the loopback certificate

#### Scenario: GUNICORN_BIND overrides the port
- **WHEN** TLS files are present, `PI_SSLPORT` is `9443` and `GUNICORN_BIND` is `0.0.0.0:9444`
- **THEN** the probe requests `https://127.0.0.1:9444/healthz/readyz` and succeeds, and the fixed HTTP 8080 request fails with `curl: (7)`

#### Scenario: An unsupported listener is refused
- **WHEN** `GUNICORN_BIND` names a Unix socket, a host other than `0.0.0.0` or `127.0.0.1`, or a port that is empty or outside 1–65535
- **THEN** the probe exits 1 without issuing a request or trying another listener, and the operator must supply a matching probe

### Requirement: The readiness probe is one bounded loopback request
The probe SHALL issue one GET to `127.0.0.1` on the selected port at `/healthz/readyz` through `curl -q --noproxy '*' --max-time 4`, adding `-k` only for loopback HTTPS, discarding the body and capturing the status. It SHALL exit 0 only on a successful transfer with HTTP 200 and 1 on every other outcome, without following redirects, retrying or trying another listener.

#### Scenario: A proxy in the environment is ignored
- **WHEN** `http_proxy` or `HTTPS_PROXY` names an unreachable or answering proxy
- **THEN** the probe still requests its loopback URL directly and reports the listener's own answer

#### Scenario: A container that does not serve readiness fails the probe
- **WHEN** the listener is not bound yet, or privacyIDEA answers without being ready
- **THEN** the probe exits 1, a connection refusal is reported as `curl: (7)`, and the container is reported starting rather than healthy

#### Scenario: A non-200 answer fails the probe
- **WHEN** the listener answers readiness with a status other than 200, or the transfer does not complete within 4 seconds
- **THEN** the probe exits 1 without following a redirect or retrying the request
