#!/usr/bin/env bash
#
# Regression check for the compose hardening contract, declared in
# openspec/config.yaml as `compose-hardening-render` and `compose-hardening-image`.
#
# It inventories every tracked YAML file whose basename contains `compose`, and
# requires the two operator-facing stacks. Each is rendered with a scrubbed
# environment and must give every service the escalation refusal and the bounded
# json-file log rotation, every service outside the named measured exceptions the
# capability drop with no capability addition, and the privacyIDEA service the
# same readiness probe as the image. The privacyIDEA service must publish exactly
# one TCP mapping, `127.0.0.1:8080->8080/tcp`; the root file is also rendered with
# no profile, which must omit the profile-gated proxy and any TLS host port while
# still rendering that privacyIDEA service, and with the `tls` profile named,
# which must render the proxy with exactly host 80->8080 and 443->8443. From the
# compose source, parsed as YAML and read only at the real `services.caddy`
# mapping, one `env_file` item must pair path `./caddy.env` with
# `required: false` (block or flow form), the image must be digest-pinned and the
# declared `profiles` must be exactly `[tls]`, because a render resolves a
# service env_file into environment values. The image's HEALTHCHECK metadata is
# then compared with the rendered compose probe after normalising inspect
# durations.
#
# A candidate it cannot classify, an inventory error, a render error, a missing
# expected service and every policy violation exit non-zero. Output names the
# path, the service where applicable and the failed rule, never a rendered value
# or raw renderer output.
#
# --no-image runs the render-only half, which is what the image-free CI job and
# a checkout without a built image use. Rendering needs Docker Compose 2.24 or
# newer: the proxy declares the optional `env_file` long form
# (`required: false`), which 2.19 and 2.23 reject at load with
# `services.caddy.env_file.0 must be a string` (measured at exit 15), so an
# older host is refused up front with that reason instead of an unexplained
# render failure; a version query that itself fails is reported as
# `docker compose is not available`. The floor gate also covers
# `config --format json` and the `--profile '*'` wildcard, which are older still
# (2.19).
set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if ! work_dir="$(mktemp -d)"; then
  printf '[FATAL] cannot create a work directory under TMPDIR; refusing to write any fixture\n' >&2
  exit 1
fi
trap 'rm -rf "$work_dir"' EXIT

# A caller may export Git's repository-locating variables; the inventory must
# always describe this checkout, never the caller's repository.
git_env=(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE
  -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES
  -u GIT_COMMON_DIR -u GIT_NAMESPACE)

required_files="docker-compose.yml example/docker-compose-posgresql.yml"
# Classified CI fixtures: the integration stack and the backup/restore
# round-trip stack. Every other compose-named file must be an operator file.
fixture_files="docker-compose-test.yml docker-compose-backup-test.yml"
expected_services="docker-compose.yml:pi,pi-cron,pi-db,wp,wp-db example/docker-compose-posgresql.yml:privacyidea,postgresql"
probe_command="CMD /usr/local/bin/privacyidea_healthcheck.sh"
probe_command_array='["CMD","/usr/local/bin/privacyidea_healthcheck.sh"]'
probe_services="docker-compose.yml:pi example/docker-compose-posgresql.yml:privacyidea"
privacyidea_services="docker-compose.yml:pi example/docker-compose-posgresql.yml:privacyidea"
proxy_file="docker-compose.yml"

image="${IMAGE:-privacyidea:test}"
check_image_half=1

while [ "$#" -gt 0 ]; do
  case "$1" in
    --no-image)
      check_image_half=0
      ;;
    *)
      printf '[FAIL] usage: %s [--no-image]\n' "${BASH_SOURCE[0]}" >&2
      exit 1
      ;;
  esac
  shift
done

passed=0
failed=0

fail() {
  printf '[FAIL] %s\n' "$*" >&2
  failed=$((failed + 1))
}

pass() {
  passed=$((passed + 1))
}

# The measured exception table: only these file, service and image combinations
# may keep their image's capability defaults, and only because their entrypoint
# was observed to fail with every capability dropped.
exception_image() {
  case "$1 $2" in
    "docker-compose.yml pi-db" | "docker-compose.yml wp-db") printf '%s' "mariadb:10.11" ;;
    "docker-compose.yml wp") printf '%s' "wordpress:6" ;;
    "example/docker-compose-posgresql.yml postgresql") printf '%s' "postgres:14" ;;
    *) return 1 ;;
  esac
}

expected_services_of() {
  local file="$1"
  local entry

  for entry in $expected_services; do
    if [ "${entry%%:*}" = "$file" ]; then
      printf '%s' "${entry#*:}"
      return 0
    fi
  done
  return 1
}

is_probe_service() {
  local entry

  for entry in $probe_services; do
    if [ "${entry%%:*}" = "$1" ] && [ "${entry#*:}" = "$2" ]; then
      return 0
    fi
  done
  return 1
}

is_privacyidea_service() {
  local entry

  for entry in $privacyidea_services; do
    if [ "${entry%%:*}" = "$1" ] && [ "${entry#*:}" = "$2" ]; then
      return 0
    fi
  done
  return 1
}

# The stack refuses to render below Compose 2.24, where the proxy's optional
# `env_file` long form became valid. Refuse before any render, so an older host
# gets the reason instead of a bare render status.
compose_version_at_least() {
  local version="$1"
  local want_major="$2"
  local want_minor="$3"
  local major minor
  major="${version%%.*}"
  minor="${version#*.}"
  minor="${minor%%.*}"
  if [[ ! "$major" =~ ^[0-9]+$ || ! "$minor" =~ ^[0-9]+$ ]]; then
    return 1
  fi
  if [ "$major" -gt "$want_major" ]; then
    return 0
  fi
  if [ "$major" -eq "$want_major" ] && [ "$minor" -ge "$want_minor" ]; then
    return 0
  fi
  return 1
}

compose_version="$(docker compose version --short 2>/dev/null || true)"
if [ -z "$compose_version" ]; then
  printf '[FAIL] docker compose is not available: the `compose version --short` query failed, so the 2.24 floor cannot be checked\n' >&2
  exit 1
fi
if ! compose_version_at_least "$compose_version" 2 24; then
  printf '[FAIL] docker compose: version %s is older than the required 2.24, which the proxy'"'"'s optional env_file form needs\n' "$compose_version" >&2
  exit 1
fi

render() {
  local file="$1"
  local output="$2"
  local profile="${3-*}"
  local status=0
  local profile_args=()

  # An empty profile argument renders the file with no profile selected, so a
  # profile-gated service that leaks into the default stack is visible. "*"
  # renders every profile; a named profile renders exactly that one, which is
  # how profile drift (a renamed or removed profile) is caught.
  if [ -n "$profile" ]; then
    profile_args=(--profile "$profile")
  fi
  ( cd "$repo_root" && env -i PATH="$PATH" docker compose "${profile_args[@]+"${profile_args[@]}"}" --env-file /dev/null -f "$file" config --format json ) >"$output" 2>"$output.stderr" || status=$?
  if [ "$status" -ne 0 ]; then
    fail "$file: rendering failed with status $status"
    return 1
  fi
  if ! jq -e . "$output" >/dev/null 2>&1; then
    fail "$file: rendering did not produce JSON"
    return 1
  fi
  pass
  return 0
}

# Inventory tracked compose-named YAML by basename only. A candidate that is
# neither a required operator file nor a classified fixture fails closed, so a
# new stack cannot be added without being classified.
inventory() {
  local tracked="$work_dir/tracked-files" path base lower seen_operator=0 seen_example=0

  # NUL-delimited: `git ls-files` quotes a non-ASCII path in its display form,
  # and reading that quoting literally would skip the candidate. The redirect
  # preserves the command's exit status for the failure test.
  if ! ( cd "$repo_root" && "${git_env[@]}" git ls-files -z ) >"$tracked"; then
    fail "inventory: git ls-files failed; cannot list the tracked compose files"
    return 1
  fi
  pass

  while IFS= read -r -d '' path; do
    [ -n "$path" ] || continue
    base="${path##*/}"
    # Candidate detection is case-insensitive (`compose` at any depth, `.yml`
    # or `.yaml`), but classification below compares the approved paths as
    # literal strings (`=` and a fixed-string membership test, never a `case`
    # pattern), so an inherited `nocasematch` cannot promote
    # `Docker-Compose-Test.YML` to a fixture.
    lower="${base,,}"
    if [[ "$lower" != *compose* ]] || { [[ "$lower" != *.yml ]] && [[ "$lower" != *.yaml ]]; }; then
      continue
    fi
    if [ "$path" = "docker-compose.yml" ]; then
      seen_operator=1
    elif [ "$path" = "example/docker-compose-posgresql.yml" ]; then
      seen_example=1
    elif printf '%s\n' $fixture_files | grep -Fxq -- "$path"; then
      :
    else
      fail "inventory: unclassified compose file '$path'; classify it as an operator file or a classified fixture"
    fi
  done <"$tracked"

  if [ "$seen_operator" -ne 1 ]; then
    fail "inventory: required operator file 'docker-compose.yml' is not tracked"
  else
    pass
  fi
  if [ "$seen_example" -ne 1 ]; then
    fail "inventory: required operator file 'example/docker-compose-posgresql.yml' is not tracked"
  else
    pass
  fi
}

check_services_present() {
  local file="$1"
  local rendered="$2"
  local service expected

  expected="$(expected_services_of "$file")"
  for service in $(printf '%s' "$expected" | tr ',' ' '); do
    if ! jq -e --arg svc "$service" '.services[$svc] != null' "$rendered" >/dev/null 2>&1; then
      fail "$file: expected service '$service' is missing from the rendered file"
    else
      pass
    fi
  done
}

check_escalation() {
  local file="$1"
  local rendered="$2"
  local service

  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    if ! jq -e --arg svc "$service" '(.services[$svc].security_opt // []) | index("no-new-privileges:true") != null' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' does not declare security_opt 'no-new-privileges:true'"
    else
      pass
    fi
    if ! jq -e --arg svc "$service" '.services[$svc].privileged != true' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' sets privileged: true"
    else
      pass
    fi
  done
}

check_capabilities() {
  local file="$1"
  local rendered="$2"
  local service service_image has_build expected_image

  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    service_image="$(jq -r --arg svc "$service" '.services[$svc].image // empty' "$rendered")"
    has_build="$(jq -r --arg svc "$service" 'if .services[$svc].build == null then "no" else "yes" end' "$rendered")"
    if ! jq -e --arg svc "$service" '(.services[$svc].cap_add // []) | length == 0' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' declares a capability addition"
    else
      pass
    fi

    # The measured exceptions cover third-party images only. A service that
    # declares a local build runs this repository's Dockerfile, so it must drop
    # every capability whatever tag it is also given.
    if [ "$has_build" = "no" ] && expected_image="$(exception_image "$file" "$service")" && [ "$service_image" = "$expected_image" ]; then
      # A named exception may keep the image defaults or drop ALL itself; it
      # may never add a capability (asserted above).
      if ! jq -e --arg svc "$service" '((.services[$svc].cap_drop // []) | length) == 0 or ((.services[$svc].cap_drop // []) | index("ALL")) != null' "$rendered" >/dev/null 2>&1; then
        fail "$file: exception service '$service' declares a capability drop other than ALL"
      else
        pass
      fi
    else
      if ! jq -e --arg svc "$service" '(.services[$svc].cap_drop // []) | index("ALL") != null' "$rendered" >/dev/null 2>&1; then
        fail "$file: service '$service' does not drop every capability"
      else
        pass
      fi
    fi
  done
}

check_logging() {
  local file="$1"
  local rendered="$2"
  local service

  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    if ! jq -e --arg svc "$service" '.services[$svc].logging.driver == "json-file"' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' does not use the json-file logging driver"
    else
      pass
    fi
    if ! jq -e --arg svc "$service" '((.services[$svc].logging.options // {}) | .["max-size"]) == "10m"' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' does not bound its logs at max-size 10m"
    else
      pass
    fi
    if ! jq -e --arg svc "$service" '((.services[$svc].logging.options // {}) | .["max-file"]) == "5"' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' does not bound its logs at max-file 5"
    else
      pass
    fi
  done
}

check_readiness() {
  local file="$1"
  local rendered="$2"
  local service

  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    is_probe_service "$file" "$service" || continue
    # Compare the exec-form array exactly and require the probe to be enabled:
    # `disable: true` renders beside the command and timings but never runs.
    if ! jq -e --arg svc "$service" --argjson cmd "$probe_command_array" '(.services[$svc].healthcheck.test // null) == $cmd and (.services[$svc].healthcheck.disable // false) != true' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' does not declare an enabled shared readiness probe"
      continue
    fi
    pass
    if ! jq -e --arg svc "$service" '.services[$svc].healthcheck.interval == "30s" and .services[$svc].healthcheck.timeout == "5s" and .services[$svc].healthcheck.retries == 3 and .services[$svc].healthcheck.start_period == "30s"' "$rendered" >/dev/null 2>&1; then
      fail "$file: service '$service' does not use the probe timings 30s/5s/3/30s"
    else
      pass
    fi
  done
}

# Exposure: the privacyIDEA service publishes exactly one TCP mapping on
# loopback. Keyed by service, not by container port: `caddy` publishes 80:8080
# in the same render, so a container-port-keyed rule would flag the proxy or let
# a broad privacyIDEA publish through. The mapping is compared exactly, so a
# removed publish, an extra mapping or a different host port all fail.
check_exposure() {
  local file="$1"
  local rendered="$2"
  local service mapping found=0

  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    is_privacyidea_service "$file" "$service" || continue
    found=1
    mapping="$(jq -r --arg svc "$service" '
      (.services[$svc].ports // [])
      | map("\(.host_ip // "0.0.0.0"):\(.published // "-")->\(.target // "-")/\(.protocol // "tcp")")
      | join(",")' "$rendered")"
    if [ "$mapping" != "127.0.0.1:8080->8080/tcp" ]; then
      fail "$file: service '$service' publishes '${mapping:-nothing}' instead of exactly '127.0.0.1:8080->8080/tcp'"
    else
      pass
    fi
  done
  if [ "$found" -eq 0 ]; then
    fail "$file: no privacyIDEA service ('pi' or 'privacyidea') is rendered, so its publish cannot be checked"
  fi
}

# The proxy may publish only its client-facing pair, as exact mappings.
check_proxy_ports() {
  local file="$1"
  local rendered="$2"
  local mapping

  if ! jq -e '.services.caddy != null' "$rendered" >/dev/null 2>&1; then
    fail "$file: expected service 'caddy' is not rendered with the tls profile enabled"
    return
  fi
  mapping="$(jq -r '[.services.caddy.ports[]? | "\(.host_ip // "0.0.0.0"):\(.published // "-")->\(.target // "-")/\(.protocol // "tcp")"] | sort | join(",")' "$rendered")"
  if [ "$mapping" != "0.0.0.0:443->8443/tcp,0.0.0.0:80->8080/tcp" ]; then
    fail "$file: service 'caddy' publishes '${mapping:-nothing}' instead of exactly host 80->8080 and 443->8443"
  else
    pass
  fi
}

# The default stack must omit the profile-gated proxy, publish no TLS host port,
# and still render the privacyIDEA service with its exact mapping. That last part
# is what catches a service the change moved under the profile: without it, a
# profile-gated `pi` merely disappears from this render and an empty check passes.
check_default_render() {
  local file="$1"
  local rendered="$2"
  local tls_ports

  if jq -e '.services.caddy != null' "$rendered" >/dev/null 2>&1; then
    fail "$file: service 'caddy' is rendered without the tls profile; the proxy must stay profile-gated"
  else
    pass
  fi
  tls_ports="$(jq -r '[.services[].ports[]?.published | tostring] | map(select(. == "80" or . == "443")) | join(",")' "$rendered")"
  if [ -n "$tls_ports" ]; then
    fail "$file: render without a profile publishes TLS host port(s) $tls_ports"
  else
    pass
  fi
  check_exposure "$file" "$rendered"
}

# The declaration is asserted from the compose source: a render resolves a
# service env_file into environment values and never exposes the reference, and
# `config --no-env-resolution` does not exist at this floor (v2.24.0 exits 16
# `unknown flag`). The file is parsed as YAML and only the real `services.caddy`
# mapping is read, so a same-named block under an unused extension cannot shadow
# it; `path` and `required` must sit on the same list item, in block or flow
# form, and the profile list must be exactly `tls`.
check_declaration() {
  local file="$1"
  local result env_status image_status profile_status

  result="$(python3 - "$repo_root/$file" <<'DECLPY'
import re
import sys


def strip_comment(line):
    out = []
    quote = None
    prev = ""
    for char in line:
        if quote:
            out.append(char)
            if char == quote:
                quote = None
            continue
        if char in "'\"":
            quote = char
            out.append(char)
        elif char == "#" and prev in ("", " ", "\t"):
            break
        else:
            out.append(char)
        prev = char
    return "".join(out).rstrip()


def brackets(text):
    depth, quote = 0, None
    for char in text:
        if quote:
            if char == quote:
                quote = None
            continue
        if char in "'\"":
            quote = char
        elif char in "[{":
            depth += 1
        elif char in "]}":
            depth -= 1
    return depth


def split_top(text):
    parts, depth, quote, current = [], 0, None, ""
    for char in text:
        if quote:
            current += char
            if char == quote:
                quote = None
            continue
        if char in "'\"":
            quote = char
            current += char
            continue
        if char in "[{":
            depth += 1
        elif char in "]}":
            depth -= 1
        if char == "," and depth == 0:
            parts.append(current)
            current = ""
        else:
            current += char
    if current.strip():
        parts.append(current)
    return parts


def unquote(text):
    text = text.strip()
    if len(text) >= 2 and text[0] == text[-1] and text[0] in "'\"":
        return text[1:-1]
    return text


def flow(text):
    text = text.strip()
    if text.startswith("[") and text.endswith("]"):
        body = text[1:-1]
        return [flow(part) for part in split_top(body)] if body.strip() else []
    if text.startswith("{") and text.endswith("}"):
        body = text[1:-1]
        out = {}
        if not body.strip():
            return out
        for part in split_top(body):
            key, sep, value = part.partition(":")
            if sep:
                out[unquote(key)] = flow(value)
        return out
    return unquote(text)


class Parser:
    def __init__(self, tokens):
        self.tokens = tokens
        self.index = 0

    def node(self, indent):
        if self.index >= len(self.tokens):
            return None
        current = self.tokens[self.index][0]
        if self.tokens[self.index][1].startswith("-"):
            return self.sequence(current)
        return self.mapping(current)

    def mapping(self, indent):
        out = {}
        while self.index < len(self.tokens):
            level, text = self.tokens[self.index]
            if level < indent:
                break
            if level > indent:
                self.index += 1
                continue
            if text.startswith("-"):
                break
            key, sep, rest = text.partition(":")
            if not sep:
                self.index += 1
                continue
            key, rest = key.strip(), rest.strip()
            self.index += 1
            if rest:
                out[key] = self.value(rest)
                continue
            if self.index < len(self.tokens):
                nlevel, ntext = self.tokens[self.index]
                if nlevel > indent or (nlevel == indent and ntext.startswith("-")):
                    out[key] = self.node(nlevel)
                    continue
            out[key] = None
        return out

    def sequence(self, indent):
        out = []
        while self.index < len(self.tokens):
            level, text = self.tokens[self.index]
            if level != indent or not text.startswith("-"):
                break
            rest = text[1:].strip()
            if not rest:
                self.index += 1
                if self.index < len(self.tokens) and self.tokens[self.index][0] > indent:
                    out.append(self.node(self.tokens[self.index][0]))
                else:
                    out.append(None)
                continue
            if re.match(r"^[^\s\[\]{},'\"]+\s*:", rest) and not rest.startswith(("{", "[")):
                self.tokens[self.index] = [indent + 2, rest]
                out.append(self.mapping(indent + 2))
                continue
            out.append(self.value(rest))
            self.index += 1
        return out

    def value(self, text):
        text = text.strip()
        if text[:1] in "[{":
            while brackets(text) > 0 and self.index < len(self.tokens):
                text += " " + self.tokens[self.index][1]
                self.index += 1
            return flow(text)
        return unquote(text)


def parse(text):
    tokens = []
    for raw in text.splitlines():
        line = strip_comment(raw.replace("\t", "  "))
        if not line.strip():
            continue
        tokens.append([len(line) - len(line.lstrip(" ")), line.strip()])
    return Parser(tokens).node(0)


def main():
    try:
        data = parse(open(sys.argv[1], encoding="utf-8").read())
    except OSError:
        print("service=missing")
        return
    services = data.get("services") if isinstance(data, dict) else None
    caddy = services.get("caddy") if isinstance(services, dict) else None
    if not isinstance(caddy, dict):
        print("service=missing")
        return

    items = caddy.get("env_file")
    matches = [
        item for item in (items if isinstance(items, list) else [])
        if isinstance(item, dict)
        and item.get("path") == "./caddy.env"
        and str(item.get("required")).lower() == "false"
    ]
    env_ok = len(matches) == 1

    image = caddy.get("image")
    image_ok = isinstance(image, str) and bool(re.search(r"@sha256:[0-9a-f]{64}$", image))

    profiles = caddy.get("profiles")
    profiles_ok = profiles == ["tls"]

    print("env_file=" + ("ok" if env_ok else "bad"))
    print("image=" + ("ok" if image_ok else "bad"))
    print("profiles=" + ("ok" if profiles_ok else "bad"))


main()
DECLPY
)"

  if [ "$result" = "service=missing" ]; then
    fail "$file: expected service 'caddy' is missing from the compose source"
    return
  fi
  env_status="$(printf '%s\n' "$result" | sed -n 's/^env_file=//p')"
  image_status="$(printf '%s\n' "$result" | sed -n 's/^image=//p')"
  profile_status="$(printf '%s\n' "$result" | sed -n 's/^profiles=//p')"
  if [ "$env_status" = "ok" ]; then
    pass
  else
    fail "$file: service 'caddy' does not declare one optional env_file item for caddy.env (path ./caddy.env, required: false)"
  fi
  if [ "$image_status" = "ok" ]; then
    pass
  else
    fail "$file: service 'caddy' does not pin its image by digest (@sha256:)"
  fi
  if [ "$profile_status" = "ok" ]; then
    pass
  else
    fail "$file: service 'caddy' is not gated by exactly the tls profile"
  fi
}

check_image() {
  local rendered="$1"
  local inspected="$work_dir/image.json"
  local status=0
  local interval timeout start retries

  docker image inspect "$image" >"$inspected" 2>"$inspected.stderr" || status=$?
  if [ "$status" -ne 0 ]; then
    fail "image '$image' is not available; run: make build IMAGE=privacyidea IMAGE_TAG=test"
    return
  fi
  pass

  # `docker inspect` reports these three durations in nanoseconds while the
  # rendered compose file reports "30s"/"5s". Compare exact nanoseconds, not
  # floored seconds: a 30.5 s interval must not pass against 30 s.
  interval="$(jq -r '.services.pi.healthcheck.interval // empty' "$rendered")"
  timeout="$(jq -r '.services.pi.healthcheck.timeout // empty' "$rendered")"
  start="$(jq -r '.services.pi.healthcheck.start_period // empty' "$rendered")"
  retries="$(jq -r '.services.pi.healthcheck.retries // empty' "$rendered")"
  interval="${interval%s}"
  timeout="${timeout%s}"
  start="${start%s}"

  if ! jq -e --argjson cmd "$probe_command_array" --argjson interval "$interval" --argjson timeout "$timeout" --argjson start "$start" --argjson retries "$retries" '
    (.[0].Config.Healthcheck // {}) as $hc
    | (($hc.Test // null) == $cmd)
      and $hc.Interval == ($interval * 1000000000)
      and $hc.Timeout == ($timeout * 1000000000)
      and $hc.StartPeriod == ($start * 1000000000)
      and $hc.Retries == $retries
  ' "$inspected" >/dev/null 2>&1; then
    fail "image '$image': HEALTHCHECK metadata does not match the rendered compose probe ($probe_command, ${interval}s/${timeout}s/${retries}/${start}s)"
  else
    pass
  fi
}

inventory

# Asserted before rendering: a missing or mandatory env_file reference fails the
# render with a generic status, and this diagnostic is the one that names the
# rule.
check_declaration "$proxy_file"

rendered_files=()
for file in $required_files; do
  rendered="$work_dir/${file##*/}.json"
  if render "$file" "$rendered" "*"; then
    rendered_files+=("$file=$rendered")
  fi
done

# The default render of the root file must omit the profile-gated proxy and any
# TLS host port; a removed profile would otherwise pass.
default_rendered="$work_dir/docker-compose.yml.default.json"
if render "$proxy_file" "$default_rendered" ""; then
  check_default_render "$proxy_file" "$default_rendered"
fi

# The named tls profile must render the proxy with its exact pair, so a renamed
# or removed profile cannot hide behind the wildcard render.
tls_rendered="$work_dir/docker-compose.yml.tls.json"
if render "$proxy_file" "$tls_rendered" "tls"; then
  check_proxy_ports "$proxy_file" "$tls_rendered"
  check_exposure "$proxy_file" "$tls_rendered"
fi

for pair in "${rendered_files[@]}"; do
  file="${pair%%=*}"
  rendered="${pair#*=}"
  check_services_present "$file" "$rendered"
  check_escalation "$file" "$rendered"
  check_capabilities "$file" "$rendered"
  check_logging "$file" "$rendered"
  check_readiness "$file" "$rendered"
  check_exposure "$file" "$rendered"
done

if [ "$check_image_half" -eq 1 ]; then
  for pair in "${rendered_files[@]}"; do
    if [ "${pair%%=*}" = "docker-compose.yml" ]; then
      check_image "${pair#*=}"
    fi
  done
fi

printf '%s assertions passed, %s failed\n' "$passed" "$failed"
if [ "$failed" -ne 0 ]; then
  exit 1
fi
