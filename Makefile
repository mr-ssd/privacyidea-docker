REPOSITORY_OWNER := $(shell git remote get-url origin 2>/dev/null | sed -nE '/github\.com[:/]/ { s@^.*github\.com[:/]@@; s@/.*@@; p; }' | tr '[:upper:]' '[:lower:]')
IMAGE ?= $(if $(REPOSITORY_OWNER),$(REPOSITORY_OWNER)/privacyidea,privacyidea)
IMAGE_TAG ?= dev

# One Bash shell per recipe, so each target is a single readable script. Make
# still expands the recipe first: every shell dollar is written as $$.
SHELL := /bin/bash
.ONESHELL:

.PHONY: help build push secrets run backup restore cleanup-secrets cleanup test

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
	PRIVACYIDEA_IMAGE=$(IMAGE):$(IMAGE_TAG) docker compose -f docker-compose.yml up --no-build pi

backup: ## Write a verified backup archive of the deployment under backups/
	@bash scripts/backup.sh $(ARGS)

restore: ## Restore a deployment from an archive: make restore FILE=backups/<archive>
	@set -euo pipefail
	if [ -z "$(FILE)" ]; then
	  echo "Usage: make restore FILE=backups/<archive> [ARGS=\"--force\"]" >&2
	  exit 1
	fi
	bash scripts/restore.sh "$(FILE)" $(ARGS)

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

cleanup: ## Stop the dev stack, keeping containers, volumes and secret files
	@docker compose -f docker-compose.yml stop pi pi-cron pi-db

test: ## Run container-structure-test against the built image
	container-structure-test test --image $(IMAGE):$(IMAGE_TAG) --config structure-tests.yaml

.DEFAULT_GOAL := help
