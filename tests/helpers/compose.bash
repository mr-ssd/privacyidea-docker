# Shared compose-hardening predicates for the bats suites.
#
# Each predicate takes explicit inputs and returns 0 when every check passes or
# 1 with `[FAIL]` diagnostics on stderr. Bats assertions stay in the suites;
# nothing here calls `exit`, so a suite can invoke the predicates in an
# isolated Bash process against a scratch repository.
#
# Public API:
#   check_inventory ROOT
#   check_render ROOT FILE RULE      # RULE is the compose profile ("*", "", or tls)
#   check_health ROOT FILE IMAGE
# shellcheck shell=bash

_compose_reset() {
  _compose_failed=0
  _compose_passed=0
  _compose_tmp=""
}

_compose_fail() {
  printf '[FAIL] %s\n' "$*" >&2
  _compose_failed=$((_compose_failed + 1))
}

_compose_pass() {
  printf '[PASS] %s\n' "$*"
  _compose_passed=$((_compose_passed + 1))
}

_compose_workdir() {
  if ! _compose_tmp="$(mktemp -d)"; then
    printf '[FATAL] cannot create a work directory under TMPDIR; refusing to write any fixture\n' >&2
    _compose_failed=$((_compose_failed + 1))
    return 1
  fi
  return 0
}

_compose_cleanup() {
  if [[ -n "${_compose_tmp:-}" ]]; then
    rm -rf "$_compose_tmp"
    _compose_tmp=""
  fi
}

# Classified compose fixtures and required operator files. Repository facts
# checked by tests/test-compose-hardening.sh before migration.
_compose_required_files="docker-compose.yml example/docker-compose-posgresql.yml"
_compose_fixture_files="docker-compose-test.yml docker-compose-backup-test.yml"
_compose_expected_services="docker-compose.yml:pi,pi-cron,pi-db,wp,wp-db example/docker-compose-posgresql.yml:privacyidea,postgresql"
_compose_probe_command='CMD /usr/local/bin/privacyidea_healthcheck.sh'
_compose_probe_command_array='["CMD","/usr/local/bin/privacyidea_healthcheck.sh"]'
_compose_probe_services="docker-compose.yml:pi example/docker-compose-posgresql.yml:privacyidea"
_compose_privacyidea_services="docker-compose.yml:pi example/docker-compose-posgresql.yml:privacyidea"
_compose_proxy_file="docker-compose.yml"

_compose_git_env=(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE
  -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES
  -u GIT_COMMON_DIR -u GIT_NAMESPACE)

_compose_exception_image() {
  case "$1 $2" in
    "docker-compose.yml pi-db" | "docker-compose.yml wp-db") printf '%s' "mariadb:10.11" ;;
    "docker-compose.yml wp") printf '%s' "wordpress:6" ;;
    "example/docker-compose-posgresql.yml postgresql") printf '%s' "postgres:14" ;;
    *) return 1 ;;
  esac
}

_compose_expected_services_of() {
  local file="$1" entry
  for entry in $_compose_expected_services; do
    if [ "${entry%%:*}" = "$file" ]; then
      printf '%s' "${entry#*:}"
      return 0
    fi
  done
  return 1
}

_compose_is_probe_service() {
  local entry
  for entry in $_compose_probe_services; do
    if [ "${entry%%:*}" = "$1" ] && [ "${entry#*:}" = "$2" ]; then
      return 0
    fi
  done
  return 1
}

_compose_is_privacyidea_service() {
  local entry
  for entry in $_compose_privacyidea_services; do
    if [ "${entry%%:*}" = "$1" ] && [ "${entry#*:}" = "$2" ]; then
      return 0
    fi
  done
  return 1
}

_compose_render() {
  local root="$1" file="$2" profile="$3" output="$4"
  local status=0
  local profile_args=()

  # An empty profile renders with no profile selected, so a profile-gated
  # service that leaks into the default stack is visible. "*" renders every
  # profile; a named profile renders exactly that one.
  if [ -n "$profile" ]; then
    profile_args=(--profile "$profile")
  fi
  ( cd "$root" && env -i PATH="$PATH" docker compose "${profile_args[@]+"${profile_args[@]}"}" --env-file /dev/null -f "$file" config --format json ) >"$output" 2>"$output.stderr" || status=$?
  if [ "$status" -ne 0 ]; then
    _compose_fail "$file: rendering failed with status $status"
    return 1
  fi
  if ! jq -e . "$output" >/dev/null 2>&1; then
    _compose_fail "$file: rendering did not produce JSON"
    return 1
  fi
  return 0
}

check_inventory() {
  local root="${1:?check_inventory requires ROOT}"
  local tracked path base lower seen_operator=0 seen_example=0

  _compose_reset
  if ! _compose_workdir; then return 1; fi
  tracked="$_compose_tmp/tracked-files"

  # NUL-delimited so a non-ASCII path is not skipped by git's display quoting.
  if ! ( cd "$root" && "${_compose_git_env[@]}" git ls-files -z ) >"$tracked" 2>/dev/null; then
    _compose_fail "inventory: git ls-files failed; cannot list the tracked compose files"
    _compose_cleanup
    return 1
  fi
  _compose_pass "inventory: tracked compose files listed"

  while IFS= read -r -d '' path; do
    [ -n "$path" ] || continue
    base="${path##*/}"
    lower="${base,,}"
    if [[ "$lower" != *compose* ]] || { [[ "$lower" != *.yml ]] && [[ "$lower" != *.yaml ]]; }; then
      continue
    fi
    if [ "$path" = "docker-compose.yml" ]; then
      seen_operator=1
    elif [ "$path" = "example/docker-compose-posgresql.yml" ]; then
      seen_example=1
    elif printf '%s\n' $_compose_fixture_files | grep -Fxq -- "$path"; then
      :
    else
      _compose_fail "inventory: unclassified compose file '$path'; classify it as an operator file or a classified fixture"
    fi
  done <"$tracked"

  if [ "$seen_operator" -ne 1 ]; then
    _compose_fail "inventory: required operator file 'docker-compose.yml' is not tracked"
  else
    _compose_pass "inventory: required operator file 'docker-compose.yml' is tracked"
  fi
  if [ "$seen_example" -ne 1 ]; then
    _compose_fail "inventory: required operator file 'example/docker-compose-posgresql.yml' is not tracked"
  else
    _compose_pass "inventory: required operator file 'example/docker-compose-posgresql.yml' is tracked"
  fi

  _compose_cleanup
  [[ "$_compose_failed" -eq 0 ]]
}

_compose_check_services_present() {
  local file="$1" rendered="$2" service expected
  expected="$(_compose_expected_services_of "$file")"
  for service in $(printf '%s' "$expected" | tr ',' ' '); do
    if ! jq -e --arg svc "$service" '.services[$svc] != null' "$rendered" >/dev/null 2>&1; then
      _compose_fail "$file: expected service '$service' is missing from the rendered file"
    else
      _compose_pass "$file: expected service '$service' is present"
    fi
  done
}

_compose_check_escalation() {
  local file="$1" rendered="$2" service
  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    if ! jq -e --arg svc "$service" '(.services[$svc].security_opt // []) | index("no-new-privileges:true") != null' "$rendered" >/dev/null 2>&1; then
      _compose_fail "$file: service '$service' does not declare security_opt 'no-new-privileges:true'"
    else
      _compose_pass "$file: service '$service' declares security_opt 'no-new-privileges:true'"
    fi
    if ! jq -e --arg svc "$service" '.services[$svc].privileged != true' "$rendered" >/dev/null 2>&1; then
      _compose_fail "$file: service '$service' sets privileged: true"
    else
      _compose_pass "$file: service '$service' does not set privileged: true"
    fi
  done
}

_compose_check_capabilities() {
  local file="$1" rendered="$2" service service_image has_build expected_image
  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    service_image="$(jq -r --arg svc "$service" '.services[$svc].image // empty' "$rendered")"
    has_build="$(jq -r --arg svc "$service" 'if .services[$svc].build == null then "no" else "yes" end' "$rendered")"
    if ! jq -e --arg svc "$service" '(.services[$svc].cap_add // []) | length == 0' "$rendered" >/dev/null 2>&1; then
      _compose_fail "$file: service '$service' declares a capability addition"
    else
      _compose_pass "$file: service '$service' declares no capability addition"
    fi
    if [ "$has_build" = "no" ] && expected_image="$(_compose_exception_image "$file" "$service")" && [ "$service_image" = "$expected_image" ]; then
      if ! jq -e --arg svc "$service" '((.services[$svc].cap_drop // []) | length) == 0 or ((.services[$svc].cap_drop // []) | index("ALL")) != null' "$rendered" >/dev/null 2>&1; then
        _compose_fail "$file: exception service '$service' declares a capability drop other than ALL"
      else
        _compose_pass "$file: exception service '$service' keeps image defaults or drops ALL"
      fi
    else
      if ! jq -e --arg svc "$service" '(.services[$svc].cap_drop // []) | index("ALL") != null' "$rendered" >/dev/null 2>&1; then
        _compose_fail "$file: service '$service' does not drop every capability"
      else
        _compose_pass "$file: service '$service' drops every capability"
      fi
    fi
  done
}

_compose_check_logging() {
  local file="$1" rendered="$2" service
  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    if ! jq -e --arg svc "$service" '.services[$svc].logging.driver == "json-file"' "$rendered" >/dev/null 2>&1; then
      _compose_fail "$file: service '$service' does not use the json-file logging driver"
    else
      _compose_pass "$file: service '$service' uses json-file logging"
    fi
    if ! jq -e --arg svc "$service" '((.services[$svc].logging.options // {}) | .["max-size"]) == "10m"' "$rendered" >/dev/null 2>&1; then
      _compose_fail "$file: service '$service' does not bound its logs at max-size 10m"
    else
      _compose_pass "$file: service '$service' bounds logs at max-size 10m"
    fi
    if ! jq -e --arg svc "$service" '((.services[$svc].logging.options // {}) | .["max-file"]) == "5"' "$rendered" >/dev/null 2>&1; then
      _compose_fail "$file: service '$service' does not bound its logs at max-file 5"
    else
      _compose_pass "$file: service '$service' bounds logs at max-file 5"
    fi
  done
}

_compose_check_readiness() {
  local file="$1" rendered="$2" service
  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    _compose_is_probe_service "$file" "$service" || continue
    if ! jq -e --arg svc "$service" --argjson cmd "$_compose_probe_command_array" '(.services[$svc].healthcheck.test // null) == $cmd and (.services[$svc].healthcheck.disable // false) != true' "$rendered" >/dev/null 2>&1; then
      _compose_fail "$file: service '$service' does not declare an enabled shared readiness probe"
      continue
    fi
    _compose_pass "$file: service '$service' declares an enabled shared readiness probe"
    if ! jq -e --arg svc "$service" '.services[$svc].healthcheck.interval == "30s" and .services[$svc].healthcheck.timeout == "5s" and .services[$svc].healthcheck.retries == 3 and .services[$svc].healthcheck.start_period == "30s"' "$rendered" >/dev/null 2>&1; then
      _compose_fail "$file: service '$service' does not use the probe timings 30s/5s/3/30s"
    else
      _compose_pass "$file: service '$service' uses probe timings 30s/5s/3/30s"
    fi
  done
}

_compose_check_exposure() {
  local file="$1" rendered="$2" service mapping found=0
  for service in $(jq -r '.services | keys | join(" ")' "$rendered"); do
    _compose_is_privacyidea_service "$file" "$service" || continue
    found=1
    mapping="$(jq -r --arg svc "$service" '
      (.services[$svc].ports // [])
      | map("\(.host_ip // "0.0.0.0"):\(.published // "-")->\(.target // "-")/\(.protocol // "tcp")")
      | join(",")' "$rendered")"
    if [ "$mapping" != "127.0.0.1:8080->8080/tcp" ]; then
      _compose_fail "$file: service '$service' publishes '${mapping:-nothing}' instead of exactly '127.0.0.1:8080->8080/tcp'"
    else
      _compose_pass "$file: service '$service' publishes exactly '127.0.0.1:8080->8080/tcp'"
    fi
  done
  if [ "$found" -eq 0 ]; then
    _compose_fail "$file: no privacyIDEA service ('pi' or 'privacyidea') is rendered, so its publish cannot be checked"
  fi
}

_compose_check_proxy_ports() {
  local file="$1" rendered="$2" mapping
  if ! jq -e '.services.caddy != null' "$rendered" >/dev/null 2>&1; then
    _compose_fail "$file: expected service 'caddy' is not rendered with the tls profile enabled"
    return
  fi
  mapping="$(jq -r '[.services.caddy.ports[]? | "\(.host_ip // "0.0.0.0"):\(.published // "-")->\(.target // "-")/\(.protocol // "tcp")"] | sort | join(",")' "$rendered")"
  if [ "$mapping" != "0.0.0.0:443->8443/tcp,0.0.0.0:80->8080/tcp" ]; then
    _compose_fail "$file: service 'caddy' publishes '${mapping:-nothing}' instead of exactly host 80->8080 and 443->8443"
  else
    _compose_pass "$file: service 'caddy' publishes exactly host 80->8080 and 443->8443"
  fi
}

_compose_check_default_render() {
  local file="$1" rendered="$2" tls_ports
  if jq -e '.services.caddy != null' "$rendered" >/dev/null 2>&1; then
    _compose_fail "$file: service 'caddy' is rendered without the tls profile; the proxy must stay profile-gated"
  else
    _compose_pass "$file: service 'caddy' is omitted without the tls profile"
  fi
  tls_ports="$(jq -r '[.services[].ports[]?.published | tostring] | map(select(. == "80" or . == "443")) | join(",")' "$rendered")"
  if [ -n "$tls_ports" ]; then
    _compose_fail "$file: render without a profile publishes TLS host port(s) $tls_ports"
  else
    _compose_pass "$file: render without a profile publishes no TLS host port"
  fi
  _compose_check_exposure "$file" "$rendered"
}

_compose_check_declaration() {
  local root="$1" file="$2" result env_status image_status profile_status

  result="$(python3 - "$root/$file" <<'DECLPY'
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
    _compose_fail "$file: expected service 'caddy' is missing from the compose source"
    return
  fi
  env_status="$(printf '%s\n' "$result" | sed -n 's/^env_file=//p')"
  image_status="$(printf '%s\n' "$result" | sed -n 's/^image=//p')"
  profile_status="$(printf '%s\n' "$result" | sed -n 's/^profiles=//p')"
  if [ "$env_status" = "ok" ]; then
    _compose_pass "$file: service 'caddy' declares one optional env_file item for caddy.env"
  else
    _compose_fail "$file: service 'caddy' does not declare one optional env_file item for caddy.env (path ./caddy.env, required: false)"
  fi
  if [ "$image_status" = "ok" ]; then
    _compose_pass "$file: service 'caddy' pins its image by digest"
  else
    _compose_fail "$file: service 'caddy' does not pin its image by digest (@sha256:)"
  fi
  if [ "$profile_status" = "ok" ]; then
    _compose_pass "$file: service 'caddy' is gated by exactly the tls profile"
  else
    _compose_fail "$file: service 'caddy' is not gated by exactly the tls profile"
  fi
}

check_render() {
  local root="${1:?check_render requires ROOT}"
  local file="${2:?check_render requires FILE}"
  local rule="${3-}"
  local rendered

  _compose_reset
  if ! _compose_workdir; then return 1; fi
  rendered="$_compose_tmp/rendered.json"

  if [ "$rule" = "*" ] && [ "$file" = "$_compose_proxy_file" ]; then
    _compose_check_declaration "$root" "$file"
  fi

  if _compose_render "$root" "$file" "$rule" "$rendered"; then
    _compose_pass "render: $file (profile '${rule}'): rendered JSON"
    if [ "$rule" = "" ]; then
      _compose_check_default_render "$file" "$rendered"
    elif [ "$rule" = "tls" ]; then
      _compose_check_proxy_ports "$file" "$rendered"
      _compose_check_exposure "$file" "$rendered"
    else
      _compose_check_services_present "$file" "$rendered"
      _compose_check_escalation "$file" "$rendered"
      _compose_check_capabilities "$file" "$rendered"
      _compose_check_logging "$file" "$rendered"
      _compose_check_readiness "$file" "$rendered"
      _compose_check_exposure "$file" "$rendered"
    fi
  fi

  _compose_cleanup
  [[ "$_compose_failed" -eq 0 ]]
}

check_health() {
  local root="${1:?check_health requires ROOT}"
  local file="${2:?check_health requires FILE}"
  local image="${3:?check_health requires IMAGE}"
  local rendered inspected status=0
  local interval timeout start retries

  _compose_reset
  if ! _compose_workdir; then return 1; fi
  rendered="$_compose_tmp/rendered.json"
  inspected="$_compose_tmp/image.json"

  if ! _compose_render "$root" "$file" "*" "$rendered"; then
    _compose_cleanup
    return 1
  fi

  docker image inspect "$image" >"$inspected" 2>"$inspected.stderr" || status=$?
  if [ "$status" -ne 0 ]; then
    _compose_fail "image '$image' is not available; run: make build IMAGE=privacyidea IMAGE_TAG=test"
    _compose_cleanup
    return 1
  fi
  _compose_pass "image '$image' is available"

  # `docker inspect` reports nanoseconds; compare exact nanoseconds, not floored
  # seconds: a 30.5 s interval must not pass against 30 s.
  interval="$(jq -r '.services.pi.healthcheck.interval // empty' "$rendered")"
  timeout="$(jq -r '.services.pi.healthcheck.timeout // empty' "$rendered")"
  start="$(jq -r '.services.pi.healthcheck.start_period // empty' "$rendered")"
  retries="$(jq -r '.services.pi.healthcheck.retries // empty' "$rendered")"
  interval="${interval%s}"
  timeout="${timeout%s}"
  start="${start%s}"

  if ! jq -e --argjson cmd "$_compose_probe_command_array" --argjson interval "$interval" --argjson timeout "$timeout" --argjson start "$start" --argjson retries "$retries" '
    (.[0].Config.Healthcheck // {}) as $hc
    | (($hc.Test // null) == $cmd)
      and $hc.Interval == ($interval * 1000000000)
      and $hc.Timeout == ($timeout * 1000000000)
      and $hc.StartPeriod == ($start * 1000000000)
      and $hc.Retries == $retries
  ' "$inspected" >/dev/null 2>&1; then
    _compose_fail "image '$image': HEALTHCHECK metadata does not match the rendered compose probe ($_compose_probe_command, ${interval}s/${timeout}s/${retries}/${start}s)"
  else
    _compose_pass "image '$image': HEALTHCHECK metadata matches the rendered compose probe"
  fi

  _compose_cleanup
  [[ "$_compose_failed" -eq 0 ]]
}
