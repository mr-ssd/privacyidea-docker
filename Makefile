REPOSITORY_OWNER := $(shell git remote get-url origin 2>/dev/null | sed -nE '/github\.com[:/]/ { s@^.*github\.com[:/]@@; s@/.*@@; p; }' | tr '[:upper:]' '[:lower:]')
# Capture a caller-supplied image before the defaults below are assigned, so
# the test targets can use their own privacyidea:test defaults while still
# honouring an explicit IMAGE/IMAGE_TAG from the command line or environment.
CMDLINE_IMAGE := $(if $(filter command line environment,$(origin IMAGE)),$(IMAGE),)
CMDLINE_IMAGE_TAG := $(if $(filter command line environment,$(origin IMAGE_TAG)),$(IMAGE_TAG),)
IMAGE ?= $(if $(REPOSITORY_OWNER),$(REPOSITORY_OWNER)/privacyidea,privacyidea)
IMAGE_TAG ?= dev
PI_PROJECT ?= $(or $(COMPOSE_PROJECT_NAME),$(notdir $(CURDIR)))

# One Bash shell per recipe, so each target is a single readable script. Make
# still expands the recipe first: every shell dollar is written as $$.
SHELL := /bin/bash
.ONESHELL:

.PHONY: help build print-image push secrets run backup restore cleanup-secrets cleanup test \
	test-wiring test-unit test-render test-structure test-runtime test-integration \
	test-backup-restore-mariadb

.NOTPARALLEL:

ARCH := $(shell uname -m)
TEST_TARGETS := test test-unit test-render test-structure test-runtime test-integration test-backup-restore-mariadb
$(TEST_TARGETS): IMAGE = $(if $(CMDLINE_IMAGE),$(CMDLINE_IMAGE),privacyidea)
$(TEST_TARGETS): IMAGE_TAG = $(if $(CMDLINE_IMAGE_TAG),$(CMDLINE_IMAGE_TAG),test)
$(TEST_TARGETS): TEST_IMAGE := $(IMAGE):$(IMAGE_TAG)

# The MariaDB backup-only variant is supported on amd64 only. It is included in
# the aggregate runtime target there, and an explicit request on another
# architecture fails naming that prerequisite.
ifeq ($(filter $(ARCH),x86_64 amd64),)
TEST_RUNTIME_MARIADB_CMD = @:
else
TEST_RUNTIME_MARIADB_CMD = IMAGE="$(TEST_IMAGE)" env BACKUP_RESTORE_VENDOR=mariadb bash tests/test-backup-restore.sh
endif

SECRET_IDS := pi_db_root_password pi_db_password pi_secret_key pi_pepper pi_admin_password wp_db_root_password wp_db_password

# Report a file mode portably: GNU stat first, BSD/macOS stat as the fallback.
define SECRET_MODE_HELPER
secret_mode() {
  local mode
  if mode=$$(stat -c %a "$$1" 2>/dev/null); then
    printf '%s' "$$mode"
    return 0
  fi
  stat -f %Lp "$$1"
}
endef

# Exactly one lock protocol, shared by `secrets` and `cleanup-secrets`. The lock
# directory is created by one indivisible `mkdir`, so a run either owns the lock
# or fails because a contender owns it: nothing is ever renamed into a live lock
# and a losing contender writes nothing inside one. The owner records its PID
# immediately after the creation, but a contender never reads it: the refusal
# names the lock path only. A run refuses whenever the lock exists, live or dead,
# and only its owner or the operator removes it. There is no automatic staleness
# test and no separate recovery directory, so no code path exists beside
# acquisition for a lock to race.
define SECRET_LOCK_HELPERS
$(SECRET_MODE_HELPER)

release_secret_lock() {
  if [ -d "$$lockdir" ] && [ "$$(cat "$$lockdir/pid" 2>/dev/null)" = "$$$$" ]; then
    rm -rf "$$lockdir"
  fi
}

# Refuse a secret directory or reserved staging location that is a symlink or not
# a directory, before anything is written or deleted through it.
require_secret_directory() {
  local path
  for path in "$$@"; do
    if [ -L "$$path" ] || { [ -e "$$path" ] && [ ! -d "$$path" ]; }; then
      echo "[ERROR] $$path exists and is not a directory. Refusing to change any file." >&2
      exit 1
    fi
  done
}

# The reserved staging location belongs to make only when it carries the marker
# generation writes when it creates it: a regular file named `owner` whose bytes
# are exactly `make-owned` followed by one newline. The marker's type is checked
# before any read, so a symlink, a FIFO or any other object is refused without
# being opened, and the bytes are compared with cmp, so shell capture cannot trim
# a difference and any read error is a refusal. Called with the lock held, before
# any secret file is written or deleted.
require_make_staging_location() {
  if [ -L "$$staging_dir" ] || [ ! -d "$$staging_dir" ]; then
    echo "[ERROR] $$staging_dir exists and is not a directory. Refusing to change any file." >&2
    exit 1
  fi
  if [ -L "$$staging_dir/owner" ] || [ ! -f "$$staging_dir/owner" ]; then
    echo "[ERROR] $$staging_dir is not owned by make secrets. Refusing to change any file." >&2
    exit 1
  fi
  if ! cmp -s "$$staging_dir/owner" <(printf '%s\n' make-owned); then
    echo "[ERROR] $$staging_dir is not owned by make secrets. Refusing to change any file." >&2
    exit 1
  fi
}

acquire_secret_lock() {
  local error
  if ! error=$$(LC_ALL=C mkdir -m 700 "$$lockdir" 2>&1); then
    # The creation's own result decides the refusal: a path that already exists is
    # a held lock, even if its owner releases it before this run reports, while any
    # other failure is a creation error and must not point at a manual removal.
    case "$$error" in
      *"File exists"*) return 1 ;;
    esac
    echo "[ERROR] could not create $$lockdir. Refusing to change any file." >&2
    exit 1
  fi
  if ! printf '%s\n' "$$$$" > "$$lockdir/pid"; then
    rm -rf "$$lockdir"
    echo "[ERROR] could not record the lock owner in $$lockdir. Refusing to change any file." >&2
    exit 1
  fi
  return 0
}

take_secret_lock() {
  if acquire_secret_lock; then
    trap release_secret_lock EXIT
    return 0
  fi
  echo "[ERROR] another run holds $$lockdir. Refusing to change any file. If no run is active, remove it by hand: rm -rf $$lockdir" >&2
  exit 1
}
endef

help: ## Show this help message
	@echo "Usage: make [target]"
	@echo ""
	@echo "Targets:"
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-30s %s\n", $$1, $$2}' | sort

build: ## Build image
	docker build -t $(IMAGE):$(IMAGE_TAG) .

print-image: ## Print the image reference used by make build
	@printf '%s\n' "$(IMAGE):$(IMAGE_TAG)"

push: ## Push image
	docker push $(IMAGE):$(IMAGE_TAG)

secrets: ## Create missing or empty secret files under secrets/ (never overwrite)
	@set -euo pipefail
	dir=secrets
	lockdir="$$dir/.lock"
	staging_dir="$$dir/.make"
	$(SECRET_LOCK_HELPERS)

	require_secret_directory "$$dir" "$$staging_dir"
	if [ ! -d "$$dir" ]; then
	  mkdir -m 700 "$$dir"
	fi
	if [ ! -O "$$dir" ]; then
	  echo "[ERROR] $$dir is not owned by the current user. Refusing to generate secrets." >&2
	  exit 1
	fi
	mode=$$(secret_mode "$$dir")
	if [ "$${mode:1}" != "00" ]; then
	  echo "[ERROR] $$dir is not private (mode $$mode). Run: chmod 700 $$dir" >&2
	  exit 1
	fi

	take_secret_lock
	if [ -e "$$staging_dir" ] || [ -L "$$staging_dir" ]; then
	  require_make_staging_location
	else
	  mkdir -m 700 "$$staging_dir"
	  if ! printf '%s\n' make-owned > "$$staging_dir/owner"; then
	    rm -rf "$$staging_dir"
	    echo "[ERROR] could not record staging ownership in $$staging_dir. Refusing to change any file." >&2
	    exit 1
	  fi
	  chmod 600 "$$staging_dir/owner"
	fi
	created=0

	for id in $(SECRET_IDS); do
	  target="$$dir/$$id"
	  if [ -L "$$target" ]; then
	    echo "[ERROR] $$target is a symlink. Refusing to replace it." >&2
	    exit 1
	  fi
	  if [ -e "$$target" ] && [ ! -f "$$target" ]; then
	    echo "[ERROR] $$target is not a regular file. Refusing to replace it." >&2
	    exit 1
	  fi
	  if [ -s "$$target" ]; then
	    continue
	  fi
	  staging=$$(mktemp "$$staging_dir/$$id.XXXXXX")
	  hex=$$(head -c 32 /dev/urandom | od -An -v -tx1 | tr -d ' \n')
	  if [ "$${#hex}" -ne 64 ]; then
	    rm -f "$$staging"
	    echo "[ERROR] generated value for $$id is not 64 hex characters. Refusing to publish it." >&2
	    exit 1
	  fi
	  printf '%s' "$$hex" > "$$staging"
	  chmod 644 "$$staging"
	  mv -f "$$staging" "$$target"
	  created=$$((created + 1))
	done

	echo "secrets: $$created file(s) created under $$dir"

run: build secrets ## Build the image, generate secrets, and run the privacyIDEA stack
	PRIVACYIDEA_IMAGE=$(IMAGE):$(IMAGE_TAG) env -u COMPOSE_PROJECT_NAME scripts/managed-compose.sh -p "$(PI_PROJECT)" -f docker-compose.yml up

backup: ## Write a verified backup archive of the deployment under backups/
	@PRIVACYIDEA_IMAGE=$(IMAGE):$(IMAGE_TAG) env -u COMPOSE_PROJECT_NAME scripts/managed-compose.sh -p "$(PI_PROJECT)" -f docker-compose.yml backup $(ARGS)

restore: ## Restore a deployment from an archive: make restore FILE=backups/<archive>
	@set -euo pipefail
	if [ -z "$(FILE)" ]; then
	  echo "Usage: make restore FILE=backups/<archive> [ARGS=\"--force\"]" >&2
	  exit 1
	fi
	PRIVACYIDEA_IMAGE=$(IMAGE):$(IMAGE_TAG) env -u COMPOSE_PROJECT_NAME scripts/managed-compose.sh -p "$(PI_PROJECT)" -f docker-compose.yml restore "$(FILE)" $(ARGS)

cleanup-secrets: ## Delete the generated secret files, including operator-provided values
	@set -euo pipefail
	dir=secrets
	lockdir="$$dir/.lock"
	staging_dir="$$dir/.make"
	$(SECRET_LOCK_HELPERS)

	require_secret_directory "$$dir" "$$staging_dir"
	if [ ! -d "$$dir" ]; then
	  echo "cleanup-secrets: $$dir does not exist"
	  exit 0
	fi

	take_secret_lock
	if [ -e "$$staging_dir" ] || [ -L "$$staging_dir" ]; then
	  require_make_staging_location
	fi
	for id in $(SECRET_IDS); do
	  rm -f "$$dir/$$id"
	done
	rm -rf "$$staging_dir"
	echo "cleanup-secrets: removed the seven $$dir files and make-owned staging"

cleanup: ## Stop managed app services, keeping the database and state
	@env -u COMPOSE_PROJECT_NAME scripts/managed-compose.sh -p "$(PI_PROJECT)" -f docker-compose.yml stop

test-wiring: ## Run the declared checks/CI wiring guard
	@set -euo pipefail
	if ! command -v node >/dev/null 2>&1; then
	  echo "[FAIL] test-wiring requires Node 22.24.0 or newer (node not found on PATH)" >&2
	  exit 2
	fi
	node_version="$$(node --version)"
	if ! [[ "$$node_version" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$$ ]]; then
	  echo "[FAIL] test-wiring requires Node 22.24.0 or newer (could not parse $$node_version)" >&2
	  exit 2
	fi
	if (( BASH_REMATCH[1] < 22 || (BASH_REMATCH[1] == 22 && BASH_REMATCH[2] < 24) )); then
	  echo "[FAIL] test-wiring requires Node 22.24.0 or newer (observed $$node_version)" >&2
	  exit 2
	fi
	if [ ! -d tools/openspec/node_modules ]; then
	  echo "[FAIL] test-wiring requires tools/openspec/node_modules; run: npm ci --engine-strict --prefix tools/openspec" >&2
	  exit 2
	fi
	node tools/openspec/check-wiring.mjs

test-unit: test-wiring ## Run the no-Docker unit/host tier
	@set -euo pipefail
	if ! command -v node >/dev/null 2>&1; then
	  echo "[FAIL] test-unit requires Node 22.24.0 or newer (node not found on PATH)" >&2
	  exit 2
	fi
	node_version="$$(node --version)"
	if ! [[ "$$node_version" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$$ ]]; then
	  echo "[FAIL] test-unit requires Node 22.24.0 or newer (could not parse $$node_version)" >&2
	  exit 2
	fi
	if (( BASH_REMATCH[1] < 22 || (BASH_REMATCH[1] == 22 && BASH_REMATCH[2] < 24) )); then
	  echo "[FAIL] test-unit requires Node 22.24.0 or newer (observed $$node_version)" >&2
	  exit 2
	fi
	if [ ! -d tools/openspec/node_modules ]; then
	  echo "[FAIL] test-unit requires tools/openspec/node_modules; run: npm ci --engine-strict --prefix tools/openspec" >&2
	  exit 2
	fi
	bash tools/bats/run.sh tests/unit/release-input.bats
	bash tools/bats/run.sh tests/unit/release-promotion.bats
	bash tools/bats/run.sh tests/unit/healthcheck-probe.bats
	bash tests/test-release-refs.sh
	node tests/check-release-workflow-wiring.mjs

test-render: ## Run the Compose render-only tier
	@set -euo pipefail
	bash tests/test-compose-secrets.sh
	bash tools/bats/run.sh tests/render/compose-hardening.bats
	bash tools/bats/run.sh tests/render/compose-hardening-cases.bats

test-structure: ## Run container-structure-test against the test image
	@set -euo pipefail
	if ! command -v container-structure-test >/dev/null 2>&1; then
	  echo "[FAIL] test-structure requires container-structure-test on PATH" >&2
	  exit 2
	fi
	container-structure-test test --image $(TEST_IMAGE) --config structure-tests.yaml

test-runtime: ## Run the built-image runtime tier
	@set -euo pipefail
	if ! command -v docker >/dev/null 2>&1; then
	  echo "[FAIL] test-runtime requires docker" >&2
	  exit 2
	fi
	if ! docker info >/dev/null 2>&1; then
	  echo "[FAIL] test-runtime requires a reachable Docker daemon" >&2
	  exit 2
	fi
	if ! docker image inspect "$(TEST_IMAGE)" >/dev/null 2>&1; then
	  echo "[FAIL] test-runtime requires local image '$(TEST_IMAGE)'; build it first: make build IMAGE=$(IMAGE) IMAGE_TAG=$(IMAGE_TAG)" >&2
	  exit 2
	fi
	IMAGE="$(TEST_IMAGE)" bash tests/test-db-uri-encoding.sh
	IMAGE="$(TEST_IMAGE)" bash tools/bats/run.sh tests/runtime/compose-hardening.bats
	IMAGE="$(TEST_IMAGE)" bash tests/test-enckey-canary.sh
	IMAGE="$(TEST_IMAGE)" bash tools/bats/run.sh tests/runtime/auto-update.bats
	IMAGE="$(TEST_IMAGE)" bash tools/bats/run.sh tests/runtime/web-audit-rotation.bats
	IMAGE="$(TEST_IMAGE)" bash tests/test-backup-restore.sh
	IMAGE="$(TEST_IMAGE)" bash tests/test-pi-cron.sh
	$(TEST_RUNTIME_MARIADB_CMD)

test-backup-restore-mariadb: ## Run the amd64-only MariaDB backup-only check
	@set -euo pipefail
	case "$(ARCH)" in
	  x86_64|amd64) ;;
	  *)
	    echo "[FAIL] backup-restore-mariadb requires amd64; detected $(ARCH)" >&2
	    exit 2
	    ;;
	esac
	if ! command -v docker >/dev/null 2>&1; then
	  echo "[FAIL] backup-restore-mariadb requires docker" >&2
	  exit 2
	fi
	if ! docker info >/dev/null 2>&1; then
	  echo "[FAIL] backup-restore-mariadb requires a reachable Docker daemon" >&2
	  exit 2
	fi
	if ! docker image inspect "$(TEST_IMAGE)" >/dev/null 2>&1; then
	  echo "[FAIL] backup-restore-mariadb requires local image '$(TEST_IMAGE)'; build it first: make build IMAGE=$(IMAGE) IMAGE_TAG=$(IMAGE_TAG)" >&2
	  exit 2
	fi
	IMAGE="$(TEST_IMAGE)" env BACKUP_RESTORE_VENDOR=mariadb bash tests/test-backup-restore.sh

test-integration: ## Run the Compose integration tier against a local SUT image
	@set -euo pipefail
	if ! command -v docker >/dev/null 2>&1; then
	  echo "[FAIL] test-integration requires docker" >&2
	  exit 2
	fi
	if ! docker info >/dev/null 2>&1; then
	  echo "[FAIL] test-integration requires a reachable Docker daemon" >&2
	  exit 2
	fi
	version=$$(docker compose version --short 2>/dev/null || true)
	if [ -z "$$version" ]; then
	  echo "[FAIL] test-integration requires Docker Compose 2.24 or newer (compose version query failed)" >&2
	  exit 2
	fi
	major="$${version%%.*}"
	minor="$${version#*.}"
	minor="$${minor%%.*}"
	if ! [[ "$$major" =~ ^[0-9]+$$ && "$$minor" =~ ^[0-9]+$$ ]] || (( major < 2 || (major == 2 && minor < 24) )); then
	  echo "[FAIL] test-integration requires Docker Compose 2.24 or newer (found $$version)" >&2
	  exit 2
	fi
	if ! docker image inspect "$(TEST_IMAGE)" >/dev/null 2>&1; then
	  echo "[FAIL] test-integration requires local SUT image '$(TEST_IMAGE)'; build it first: make build IMAGE=$(IMAGE) IMAGE_TAG=$(IMAGE_TAG)" >&2
	  exit 2
	fi
	project="privacyidea-integration-$$$$-$$(date +%s)"
	cleanup() {
	  local status="$$?"
	  local cleanup_status=0
	  docker compose --project-name "$$project" --file docker-compose-test.yml down -v >/dev/null 2>&1 || cleanup_status="$$?"
	  if [ "$$status" -ne 0 ]; then
	    exit "$$status"
	  fi
	  if [ "$$cleanup_status" -ne 0 ]; then
	    echo "[FAIL] test-integration cleanup failed" >&2
	    exit "$$cleanup_status"
	  fi
	  exit 0
	}
	trap cleanup EXIT INT TERM
	PI_IMAGE="$(TEST_IMAGE)" docker compose --project-name "$$project" --file docker-compose-test.yml up --no-build --pull never --exit-code-from sut --timeout 120

test: test-unit test-render test-structure test-runtime test-integration ## Run the full serial test suite
	@:

.DEFAULT_GOAL := help
