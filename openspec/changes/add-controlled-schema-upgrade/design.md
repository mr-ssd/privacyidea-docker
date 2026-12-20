# Design

## Context

At `03e400c1`, `configure_privacyidea.sh` uses `.privacyidea_initialized` to avoid replaying table creation and admin creation. That marker can precede upgrade and canary checks. It cannot attest to the revision required by a newly selected image. The root stack also grants the admin password to both long-lived roles. Moving the existing web script wholesale to another service would preserve both the premature success signal and the implicit migration path.

## Goals / Non-Goals

Give managed schema writes one owner and keep the previous deployment recoverable until the replacement passes verification. Preserve standalone behavior, service identities, format-1 archives and the existing readiness endpoint. This change introduces no online migration, distributed deployment controller, automatic rollback, image rebuild policy or new database topology.

## Decisions

### Separate process selection from state changes

Use the same application image for three explicit managed roles. Keep role dispatch in the entrypoint, shared resolution and rendering in the existing configuration helpers, and isolate mutation behind init. Give init a distinct service identity and an explicit upgrade invocation available only in the operator procedure. Default init always uses ordinary mode. Reject conflicting role selectors or an upgrade request on another managed role before setup. Keep the existing standalone path when managed mode is absent, including standalone cron, bootstrap skip, auto-update and installed migration lookup.

Reuse the web mount selection and sorted hook phases for init configuration and web. Hook errors abort. Document that shared hooks must be repeatable and cannot perform schema writes. Cron keeps its private render without hooks or audit settings. Derive database and key identity from the effective application configuration after overrides. Share the image, runtime secret grants, config inputs and app mount in Compose. Grant admin inputs only to init. Reject conflicting file/value inputs, unreadable required files or target disagreement before mutation. Report the role and failing prerequisite without credentials or connection strings. Probe 2 must settle how to compare effective targets when hooks change them.

### Gate admission on successful ordinary init

Use a one-shot service without automatic restart or an HTTP probe. Use Compose health conditions for the bundled database and existing web dependents, and successful completion for both application consumers as specified in compose-deployment. Keep cron and Caddy optional. Web retains direct exec under Tini and readiness. Cron retains its bounded read-only preflight. Both refuse incomplete managed state even with bootstrap skip. Neither repairs it. Require current schema, completion and valid keys before serving or scheduling. A missing canary blocks managed admission.

Treat the explicit migration run as a writer only. Require ordinary service init against the selected image and target before releasing web. Never infer admission from a prior container's exit alone. Probe 1 determines the necessary recreation procedure. An unhealthy dependency leaves dependents stopped. Inspect init logs, web logs or health output as applicable and repeat startup only after correcting the prerequisite. This manual retry covers temporary unavailability without an unbounded restart loop.

### Classify under exclusive ownership

Acquire nonblocking exclusion for shared app state and for the database, in that order, before classifying for writes. Hold both through final verification and marker publication. Contention or uncertain ownership aborts, releasing acquired resources. Stop further work on loss of ownership. A later invocation starts classification anew. A project name misses shared targets and a mount lock alone misses two mounts addressing one database. Probe 3 must establish viable primitives and their lifetime across package commands. Never steal a lock based on elapsed time.

Use read-only inspection before choosing a mutation. Check the actual catalog, required objects, recorded revision against the selected package graph, and matching app state. The following outcomes specify policy. Probes 2 and 3 must establish the predicates and commands.

| Observation | Ordinary init | Explicit upgrade |
| --- | --- | --- |
| Unreachable, unauthorized, ambiguous, unknown or divergent revision, partial tables or missing required existing keys | Fail before setup and identify connection, schema or paired-state recovery needed | Same refusal |
| Proven empty with unused app state | With bootstrap enabled and required inputs present, create keys, tables and configured admin once, then verify setup. Otherwise refuse | Refuse because no existing schema was selected |
| Empty with retained state or marker | Refuse and check the selected database and mount | Same refusal |
| Complete, known older schema with matching state | Exit nonzero and name the controlled upgrade procedure, regardless of auto-update | After operator preconditions, migrate from the installed package directory and require the expected head and complete objects |
| Complete current schema with matching state | Validate existing keys and admin and finish canary checks without replaying bootstrap | Same validation with no migration |
| Interrupted or inconsistent setup | Refuse unless the remaining action is independently proven safe as described below | Refuse incomplete bootstrap and recover before upgrade |

A missing SQLite file is eligible only on a confirmed fresh, writable target with the intended parent mount. An ambiguous path, missing mount or failed open never proves emptiness. Never create tables on an existing database or stamp over missing revision evidence.

Check required admin creation status and the resulting account. On failure exit nonzero and leave any partial data for inspection. Never rerun admin creation over an existing account. If the account is absent on a populated target and bootstrap provenance is uncertain, refuse and direct the operator to recover the pair or restart a confirmed disposable install on fresh state.

Verify an existing canary without overwriting it. If absent, record it only with established key provenance, then verify. If pairing cannot be proven, refuse before recording. A failed write, mismatch or verification error exits 2 at the canary step. Preserve standalone warning and upgrade exit behavior per container-startup. Publish the existing marker last after all required checks. Failure to publish fails init. Leave any prior marker intact on failure and grant no admission from it.

Allow an operator rerun to finish only independently verifiable missing work, such as publishing an absent marker after all checks pass or recording a missing canary with proven keys. This avoids discarding a completed installation after interruption at the last step. No automatic retry, credential reset, key regeneration on existing state or inference of success from a failed command. Probe 3 must identify which interrupted states actually qualify.

### Extend the existing recovery guard

Classify init and cron before the generic database-vendor web selector. Exclude both from web selection even with an explicit override. Keep the existing authorized dump-service selection separate. Inspect all same-project containers across profiles, including one-offs, using actual role and mount identity. Apply backup-restore's writer check before staging and repeat immediately before restore writes. Unknown inspection results, live writers and ambiguous selection fail closed even with force. Require one corresponding web container for backup and full restore. Secrets-only recovery permits absent containers and mounts, checks identifiable peers and restores only archived secrets. It never authorizes startup. Probe 4 must confirm identity detection.

## Risks / Trade-offs

- A dependency controls startup. It cannot establish offline access to an existing deployment. Operators must exclude external writers and concurrent deployment commands throughout the maintenance window. Inspection alone leaves a race.
- A failed migration may leave partial writes even if the revision looks unchanged. Treat any attempted migration without verified success as requiring recovery. This costs downtime but avoids replaying unknown work.
- A missing legacy canary removes one source of pairing evidence. Refusal protects retained encrypted data when no independent proof exists. Resolve supported proof before approval.

## Migration and rollback

1. Record prior image identity, project, service configuration, secrets and actual app and database sources before replacing containers. Apply existing app-state migration instructions for legacy mounts. Map custom sources to all three roles and move bootstrap grants to init. Stop on missing, mismatched or ambiguous sources. Preserve originals.
2. Close ingress including direct web access. Drain web, cron, init, other mount users and external writers. Keep the dump database available. With the old deployment selected, take and verify a matching recovery point under `docs/backup-restore.md`. Check archive integrity, identity, usable keys, database contents and matching app files. Retain a separate offline copy of anything outside archive coverage. Missing backup, failed verification or uncertain drain stops the upgrade before writes.
3. Verify the selected image and actual target, run explicit init once, then ordinary init and isolated web. Check revision, database health, readiness, existing admin login, retained keys, next enrolled HOTP and historical and new audit signatures. Only then enable scheduled work and reopen traffic. Keep ingress closed on any failure.
4. Before any write, correct a failed prerequisite and repeat checks or reconnect the unchanged prior deployment. After possible mutation or failed post-write checks, drain again and restore the paired recovery point. For SQLite use full offline restore of the database and matching app state. For MariaDB restore the verified dump into an isolated clean target and reconnect the matching offline app tree and secrets. Secrets-only restore cannot reload the database. Preserve absent optional files as absent using the recorded tree. Never merge failed-state files into it. Restore prior configuration and image before starting against recovered state. Repeat step 3's service checks against the prior revision and its startup path. If restoration or validation fails, keep writers and traffic stopped, retain saved originals and recover from verified copies. An image downgrade alone cannot reverse schema writes.

## External contracts

Checked 2026-12-20. These references describe intended behavior. Runtime evidence is still required.

- Upstream master matched [Compose at c1147ded0](https://github.com/privacyidea/privacyidea/blob/c1147ded072da04ecd3f92302a2f73711783296e/deploy/docker/compose.yaml). Adopt its single-image one-shot pattern and [entrypoint distinction between creation and upgrade](https://github.com/privacyidea/privacyidea/blob/c1147ded072da04ecd3f92302a2f73711783296e/deploy/docker/entrypoint.sh). Depart from the [backup and restart flow](https://github.com/privacyidea/privacyidea/blob/c1147ded072da04ecd3f92302a2f73711783296e/deploy/docker/Makefile#L39-L52) for offline migration and fatal setup checks. Verify through the pending, failed-init and recovery scenarios.
- Docker documents [health and completion conditions](https://docs.docker.com/compose/how-tos/startup-order/), [per-service secret grants](https://docs.docker.com/compose/how-tos/use-secrets/) and [one-off run semantics](https://docs.docker.com/reference/cli/docker/compose/run/). These do not settle reuse of a particular completion or observed writer metadata.

## Open questions before Proposal Review

Resolve each with disposable observations and incorporate the answers into this design and task evidence before approval.

1. **Probe 1** — Which failed, retried, one-off and recreated service completions count? Establish the minimal fresh admission sequence and inspect role states, images and effective mounts including profile combinations.
2. **Probe 2** — Which read-only package checks, SQLite absence test, mounted override comparison and installed migration command work? Identify reproducible distinct starting and target revisions and observe actual advancement on SQLite and MariaDB, including empty, partial and unavailable controls.
3. **Probe 3** — Which exclusion primitives cover both overlap cases throughout child writes? What evidence proves pairing without a canary and safe remaining work after admin or canary failure? Observe status, marker and preserved credentials on retry.
4. **Probe 4** — Which inspected fields distinguish one-off init and web? Confirm backup verification and exact restore sequences for both engines after induced failure, including prior-image readiness and existing-admin access.
