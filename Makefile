REPOSITORY_OWNER := $(shell git remote get-url origin 2>/dev/null | sed -nE '/github\.com[:/]/ { s@^.*github\.com[:/]@@; s@/.*@@; p; }' | tr '[:upper:]' '[:lower:]')
IMAGE ?= $(if $(REPOSITORY_OWNER),$(REPOSITORY_OWNER)/privacyidea,privacyidea)
IMAGE_TAG ?= dev

# One Bash shell per recipe, so each target is a single readable script. Make
# still expands the recipe first: every shell dollar is written as $$.
SHELL := /bin/bash
.ONESHELL:

# The generated secrets/ directory shares its name with the `secrets` target, so
# every target is phony.
.PHONY: help build push secrets run cleanup-secrets cleanup test

SECRET_IDS := pi_db_root_password pi_db_password pi_secret_key pi_pepper pi_admin_password wp_db_root_password wp_db_password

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
	lock="$$dir/.lock"
	created=0

	if [ -L "$$dir" ] || { [ -e "$$dir" ] && [ ! -d "$$dir" ]; }; then
	  echo "[ERROR] $$dir exists and is not a directory. Refusing to generate secrets." >&2
	  exit 1
	fi
	if [ -d "$$dir" ]; then
	  if [ ! -O "$$dir" ]; then
	    echo "[ERROR] $$dir is not owned by the current user. Refusing to generate secrets." >&2
	    exit 1
	  fi
	  mode=$$(stat -c %a "$$dir")
	  if [ "$${mode:1}" != "00" ]; then
	    echo "[ERROR] $$dir is not private (mode $$mode). Run: chmod 700 $$dir" >&2
	    exit 1
	  fi
	else
	  mkdir -m 700 "$$dir"
	fi

	acquire_lock() {
	  if mkdir "$$lock" 2>/dev/null; then
	    printf '%s\n' "$$$$" > "$$lock/pid"
	    return 0
	  fi
	  owner=""
	  if [ -f "$$lock/pid" ]; then
	    owner=$$(cat "$$lock/pid" 2>/dev/null || true)
	  fi
	  if [ -n "$$owner" ] && kill -0 "$$owner" 2>/dev/null; then
	    echo "[ERROR] another secret generation holds $$lock (pid $$owner). Refusing to change any file." >&2
	    exit 1
	  fi
	  echo "[WARN] Removing stale lock $$lock" >&2
	  rm -rf "$$lock"
	  if ! mkdir "$$lock"; then
	    echo "[ERROR] could not take $$lock. Remove it by hand if no other run is active." >&2
	    exit 1
	  fi
	  printf '%s\n' "$$$$" > "$$lock/pid"
	}

	release_lock() {
	  rm -rf "$$lock"
	}

	trap release_lock EXIT
	acquire_lock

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
	  staging=$$(mktemp "$$dir/.$${id}.XXXXXX")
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
	for id in $(SECRET_IDS); do
	  rm -f "secrets/$$id"
	done
	echo "cleanup-secrets: removed the seven secrets/ files"

cleanup: ## Stop the dev stack, keeping containers, volumes and secret files
	@docker compose -f docker-compose.yml stop pi pi-db

test: ## Run container-structure-test against the built image
	container-structure-test test --image $(IMAGE):$(IMAGE_TAG) --config structure-tests.yaml

.DEFAULT_GOAL := help
