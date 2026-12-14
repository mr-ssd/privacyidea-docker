# Design

## Context

Add a startup check between `. configure_privacyidea.sh` and the first startup announcement in `privacyidea_entrypoint.sh`. Both the HTTP and TLS Gunicorn branches then use the same check. The sourced script finishes bootstrap and any `PI_AUTO_UPDATE` schema upgrade before returning. See [proposal](proposal.md) and [startup contract](specs/container-startup/spec.md).

## Decisions

### Use the workers' configuration

Run `/usr/local/bin/enckey-canary.py install` and then `/usr/local/bin/enckey-canary.py verify`. The executable uses `/opt/privacyidea/bin/python`. Both commands call `create_app(config_name="production", config_file="$PI_CFG_DIR/$PI_CFG_FILE")` with the shell variables expanded to the same path Gunicorn receives. Preserve the factory's `PRIVACYIDEA_CONFIGFILE` precedence. `create_docker_app()` has a fixed default config path and different precedence, so it can check a different database or key.

Each command's exception boundary starts before app creation and includes context entry, the database lookup, crypto and any commit. App creation can raise on a database connection before the canary query.

The effective configuration path is resolved exactly as the workers and Flask resolve it: `PRIVACYIDEA_CONFIGFILE` when it is set, otherwise `$PI_CFG_DIR/$PI_CFG_FILE` concatenated (an explicitly empty value passes through rather than selecting a default), and a relative path resolved against the application root. The file is evaluated once per command by the factory's own `Config.from_pyfile` call, wrapped for the duration of app creation so that any failure to read or execute it raises instead of being swallowed. A missing, unreadable (including mode `000`), non-regular or failing file is a status-2 refusal with no fallback configuration, before database initialisation or any canary query; there is no separate pre-load, so a file that changes state between evaluations cannot pass a probe and then fail inside the factory. File descriptors 1 and 2 are redirected to `/dev/null` for the whole command, including configuration execution and any helper it starts, and only the fixed diagnostics below are emitted. [privacyIDEA app factory](https://github.com/privacyidea/privacyidea/blob/v3.14.1/privacyidea/app.py#L630-L655)

### Insert once and verify the stored value

Use a fresh database lookup through privacyIDEA's `Config` model for `__enckey_canary_v1`. `install` succeeds immediately if a row already exists. Otherwise use `encryptPassword` with the upstream v1 plaintext `PRIVACYIDEA_ENCKEY_CANARY_V1`. Insert the ciphertext with an empty `Type` and description `enckey canary`, then commit before returning success. `verify` independently reads the row, calls `decryptPassword` and compares the result with the entire v1 plaintext. Only a successful query returning no row counts as missing. An empty or invalid value and `FAILED_TO_DECRYPT_PASSWORD` count as verification failures. [Upstream canary format](https://github.com/privacyidea/privacyidea/blob/master/deploy/docker/enckey-canary.py#L30-L75) · [Crypto helpers](https://github.com/privacyidea/privacyidea/blob/v3.14.1/privacyidea/lib/crypto.py#L376-L425)

Use a plain insert and the existing primary key on `Config.Key`. If two starts both see absence, at most one insert commits. Roll back the losing transaction and fail that start with status 2. The same rule applies to any write error. A later container start can read the committed row through the normal path. The generic configuration setter can update existing data, so it cannot enforce this write-once rule. [Config model](https://github.com/privacyidea/privacyidea/blob/v3.14.1/privacyidea/models/config.py#L84-L110) · [Configuration setter](https://github.com/privacyidea/privacyidea/blob/v3.14.1/privacyidea/lib/config.py#L948-L985)

### Startup statuses and messages

Capture both command statuses explicitly under `set -e`. The table gives the exact line emitted by the script, except the last row, which is emitted by the entrypoint. Successful messages go to stdout. Warnings, errors and usage go to stderr. A status of 2 at either canary step exits the container with 2 before Gunicorn and readiness. The entrypoint forwards the command's message without repeating it.

| Command and outcome | Status | Startup action | Message |
| --- | --- | --- | --- |
| `install` committed a new row | 0 | Run `verify` | `[enckey-canary] Installed __enckey_canary_v1.` |
| `install` found a row | 0 | Run `verify` | `[enckey-canary] __enckey_canary_v1 already exists.` |
| Either command cannot read or evaluate the effective configuration file (missing, unreadable, not a regular file, or a load that raises) | 2 | Exit before any database work | `[enckey-canary] ERROR: Could not read the effective configuration file. Check the configuration. Refusing to start.` |
| `install` failed during configuration, app creation, lookup, encryption or write | 2 | Exit before `verify` | `[enckey-canary] ERROR: Could not install __enckey_canary_v1. Check the configuration, database and encryption module. Refusing to start.` |
| `verify` matched the plaintext | 0 | Start Gunicorn | `[enckey-canary] __enckey_canary_v1 verified. The encryption key matches the database.` |
| `verify` found no row | 1 | Start Gunicorn | `[enckey-canary] WARNING: __enckey_canary_v1 is missing. The encryption key is unverified.` |
| `verify` found an invalid value, a decryption failure sentinel or a different plaintext | 2 | Exit | `[enckey-canary] ERROR: __enckey_canary_v1 verification failed. The encryption key does not match the database canary or the canary could not be decrypted. Refusing to start.` |
| `verify` failed during configuration, app creation, lookup or crypto with an exception | 2 | Exit | `[enckey-canary] ERROR: Could not verify __enckey_canary_v1. Check the configuration, database and encryption module. Refusing to start.` |
| CLI invoked without exactly one valid subcommand | 2 | Direct invocation ends | `Usage: enckey-canary.py {install\|verify}` |
| Any unexpected child status, including status 1 from `install` | Container exits 2 | Exit | `[enckey-canary] ERROR: __enckey_canary_v1 command failed unexpectedly. Refusing to start.` |

A database outage or HSM failure during either canary command stops that start. The configured container restart policy owns the next attempt. On an initialized legacy database, installation records the currently configured key on first start. This establishes the baseline for subsequent starts and cannot detect a key swap that predates the first recording. The status-1 warning still applies if the row is absent when `verify` runs, including when invoked directly.

The exit status is per stage. A failure of `install` or `verify` exits 2, and a failure of the enabled schema upgrade before them keeps its existing exit 1; neither reaches Gunicorn. The reference compose stack sets no restart policy, so a Docker default of `no` leaves the refused container stopped until an operator starts it again.

With `PI_SKIP_BOOTSTRAP=true` and `PI_AUTO_UPDATE=false`, an uninitialized database reaches `install` and exits 2 because it has no configuration table. With `PI_AUTO_UPDATE=true`, the upgrade still runs first. If it fails, the existing schema-upgrade diagnostic and exit 1 apply before the canary can run. After any successful upgrade, `install` still requires the configuration table. A failing bootstrap likewise stops startup before the canary and retains its existing exit status. To recover an uninitialized instance, initialize the intended database through normal bootstrap or point the deployment at its initialized database before restarting. [Bootstrap and upgrade](../../../rootfs/usr/local/bin/configure_privacyidea.sh)

## Migration and rollback

Deploy against the existing database and its matching key volume. privacyIDEA 3.14.1 excludes `__` keys from export and skips them on import, even if the input contains one. Exact version `3.14` can export and import the canary ciphertext, including replacing the target's row. Prefer 3.14.1 or later for config transfers. If a `3.14` import is confirmed to have inserted or replaced the target canary, stop the target, back up its database, and confirm that the mounted keys belong to that database. Restore its original canary from backup if available. Otherwise delete only the confirmed imported `__enckey_canary_v1` row and restart to record the trusted key. If the database and key provenance is uncertain, keep the target stopped and restore a known matching database and key backup. [3.14 export and import](https://github.com/privacyidea/privacyidea/blob/v3.14/privacyidea/lib/config.py#L1098-L1138) · [3.14.1 filter](https://github.com/privacyidea/privacyidea/blob/v3.14.1/privacyidea/lib/config.py#L1096-L1156)

For image rollback, stop the affected containers and redeploy the previous known-good image by digest with the same database, key volume and bootstrap marker. Retain `__enckey_canary_v1` for the next canary-enabled deployment. The canary needs no schema downgrade. If `PI_AUTO_UPDATE` advanced the upstream schema, establish compatibility with the rollback image first. An image rollback removes the startup check, so after a key mismatch restore the key volume that belongs to the database before resuming service.
