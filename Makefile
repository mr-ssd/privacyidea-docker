REPOSITORY_OWNER := $(shell git remote get-url origin 2>/dev/null | sed -nE '/github\.com[:/]/ { s@^.*github\.com[:/]@@; s@/.*@@; p; }' | tr '[:upper:]' '[:lower:]')
IMAGE ?= $(if $(REPOSITORY_OWNER),$(REPOSITORY_OWNER)/privacyidea,privacyidea)
IMAGE_TAG ?= dev

# One Bash shell per recipe, so each target is a single readable script. Make
# still expands the recipe first: every shell dollar is written as $$.
SHELL := /bin/bash
.ONESHELL:

.PHONY: help build push secrets run cleanup-secrets cleanup test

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

# One ownership-safe lock protocol, shared by `secrets` and `cleanup-secrets`.
# The lock directory exists only after its owner PID is inside it: the owner
# stages the directory under a temporary name, writes the PID, then renames it
# into place, so no contender can observe an ownerless lock. Only the owner
# releases the lock, and stale recovery is serialized by a recover-only
# directory so two contenders cannot delete a lock a third one just acquired.
define SECRET_LOCK_HELPERS
$(SECRET_MODE_HELPER)

release_secret_lock() {
  if [ -d "$$lockdir" ] && [ "$$(cat "$$lockdir/pid" 2>/dev/null)" = "$$$$" ]; then
    rm -rf "$$lockdir"
  fi
}

acquire_secret_lock() {
  local stage
  stage=$$(mktemp -d "$$dir/.lock.XXXXXX") || {
    echo "[ERROR] could not create a lock staging directory under $$dir" >&2
    exit 1
  }
  printf '%s\n' "$$$$" > "$$stage/pid"
  if ! mv "$$stage" "$$lockdir" 2>/dev/null; then
    rm -rf "$$stage"
    return 2
  fi
  if [ "$$(cat "$$lockdir/pid" 2>/dev/null)" = "$$$$" ]; then
    return 0
  fi
  rm -rf "$$lockdir/$$(basename "$$stage")"
  return 2
}

take_secret_lock() {
  local owner
  if acquire_secret_lock; then
    trap release_secret_lock EXIT
    return 0
  fi
  owner=$$(cat "$$lockdir/pid" 2>/dev/null || true)
  if [ -z "$$owner" ]; then
    echo "[ERROR] $$lockdir exists without an owner PID. Remove it by hand: rm -rf $$lockdir" >&2
    exit 1
  fi
  if kill -0 "$$owner" 2>/dev/null; then
    echo "[ERROR] another run holds $$lockdir (pid $$owner). Refusing to change any file." >&2
    exit 1
  fi
  if ! mkdir "$$recover" 2>/dev/null; then
    echo "[ERROR] another run is recovering $$lockdir. Refusing to change any file." >&2
    exit 1
  fi
  owner=$$(cat "$$lockdir/pid" 2>/dev/null || true)
  if [ -n "$$owner" ] && kill -0 "$$owner" 2>/dev/null; then
    rmdir "$$recover" 2>/dev/null || true
    echo "[ERROR] another run holds $$lockdir (pid $$owner). Refusing to change any file." >&2
    exit 1
  fi
  echo "[WARN] Removing stale lock $$lockdir (pid $${owner:-unknown})" >&2
  rm -rf "$$lockdir"
  if ! acquire_secret_lock; then
    rmdir "$$recover" 2>/dev/null || true
    echo "[ERROR] another run acquired $$lockdir while the stale lock was recovered. Refusing to change any file." >&2
    exit 1
  fi
  rmdir "$$recover" 2>/dev/null || true
  trap release_secret_lock EXIT
  return 0
}
endef

help: ## Show this help message
	@echo "Usage: make [target]"
	@echo ""
	@echo "Targets:"
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-30s %s\n", $$1, $$2}' | sort

build: ## Build image
	docker build -t $(IMAGE):$(IMAGE_TAG) .

push: ## Push image
	docker push $(IMAGE):$(IMAGE_TAG)

secrets: ## Create missing or empty secret files under secrets/ (never overwrite)
	@set -euo pipefail
	dir=secrets
	lockdir="$$dir/.lock"
	recover="$$dir/.lock.recover"
	$(SECRET_LOCK_HELPERS)

	if [ -L "$$dir" ] || { [ -e "$$dir" ] && [ ! -d "$$dir" ]; }; then
	  echo "[ERROR] $$dir exists and is not a directory. Refusing to generate secrets." >&2
	  exit 1
	fi
	if [ -d "$$dir" ]; then
	  if [ ! -O "$$dir" ]; then
	    echo "[ERROR] $$dir is not owned by the current user. Refusing to generate secrets." >&2
	    exit 1
	  fi
	  mode=$$(secret_mode "$$dir")
	  if [ "$${mode:1}" != "00" ]; then
	    echo "[ERROR] $$dir is not private (mode $$mode). Run: chmod 700 $$dir" >&2
	    exit 1
	  fi
	else
	  mkdir -m 700 "$$dir"
	fi

	take_secret_lock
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
	  staging=$$(mktemp "$$dir/.$$id.XXXXXX")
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
	PRIVACYIDEA_IMAGE=$(IMAGE):$(IMAGE_TAG) docker compose -f docker-compose.yml up --no-build pi

cleanup-secrets: ## Delete the generated secret files, including operator-provided values
	@set -euo pipefail
	dir=secrets
	lockdir="$$dir/.lock"
	recover="$$dir/.lock.recover"
	$(SECRET_LOCK_HELPERS)

	if [ ! -d "$$dir" ]; then
	  echo "cleanup-secrets: $$dir does not exist"
	  exit 0
	fi

	take_secret_lock
	for id in $(SECRET_IDS); do
	  rm -f "$$dir/$$id"
	  rm -f "$$dir/.$$id".*
	done
	rm -rf "$$dir"/.lock.*
	echo "cleanup-secrets: removed the seven $$dir files and any leftover staging or stale lock"

cleanup: ## Stop the dev stack, keeping containers, volumes and secret files
	@docker compose -f docker-compose.yml stop pi pi-db

test: ## Run container-structure-test against the built image
	container-structure-test test --image $(IMAGE):$(IMAGE_TAG) --config structure-tests.yaml

.DEFAULT_GOAL := help
