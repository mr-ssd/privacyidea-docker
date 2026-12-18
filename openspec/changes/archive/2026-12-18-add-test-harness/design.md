# Design

## Context

At `96c4bf1`, release input calls promotion and the hardening regression cases
copy and invoke the hardening suite in a scratch repository. Wrapping each
script in a single Bats test would retain both dependencies and hide which
assertion broke. The image matrix also runs the render checks again before
comparing image metadata. Preserve that coverage on both architectures.

## Goals / Non-Goals

Give each scenario a stable name, one owning tier and one command shared by
local checks and CI. Move five suites now. Keep CST, Compose secrets, the
existing container scripts and the SUT driver operational during migration.
The single-runner rule applies to new and migrated tests. Runtime runner
questions, the database matrix and the six secrets defects stay with their
follow-ups. No product, release credential or image changes.

## Decisions

### 1. Pin the executable inputs once

Commit `tools/bats/run.sh` and a four-row SHA-256 manifest under `tools/bats/`.
Use GitHub source tarballs from the bats-core organization for
[bats-core v1.12.0](https://github.com/bats-core/bats-core/tree/v1.12.0),
[bats-support v0.3.0](https://github.com/bats-core/bats-support/tree/v0.3.0),
[bats-assert v2.1.0](https://github.com/bats-core/bats-assert/tree/v2.1.0)
and [bats-file v0.4.0](https://github.com/bats-core/bats-file/tree/v0.4.0).
Record project, tag and reviewed archive digest together in Apply. Reject
missing, duplicate, extra or malformed rows. Construct HTTPS URLs from those
fixed projects and tags. Never source the manifest or fetch checksums at run
time. These are Bash sources, so Linux amd64 and arm64 share all four pins.
Submodules require extra checkout state and a runner image would require
Docker for host tests.

The install is the four verified archives in git-ignored `tools/bats/.cache/`.
Exclude that path from the build context too. Refuse a cache directory that is
a symlink (including a dangling link) or is not a directory; refuse archive
entries that are symlinks (including dangling links) or are not regular files.
Open the cache directory without following links, open each existing archive
without following links, copy its bytes from that open descriptor into private
staging, and hash and unpack only that snapshot. This prevents a path swap
between inspection, hashing and extraction from changing the consumed bytes.
On absence only, download to a private temporary file on the cache filesystem,
verify with sha256sum before extraction, and publish atomically without
replacement. If another writer wins, safely snapshot and verify its entry:
accept an identical verified archive as success; otherwise refuse without
deleting or replacing the other writer's entry. Concurrent duplicate downloads
are allowed and idempotent. Use private temporary files, verify before publish,
no lock, no recovery loop and no shared writable Actions cache. Refuse a wrong
digest, failed fetch or failed unpack with project and tag, exit nonzero and
leave existing cache entries untouched. No automatic replacement, global
Bats or alternate mirror. A maintainer can remove a damaged archive explicitly.
Use tag-specific filenames for upgrades.

Extract into a fresh private temporary directory per invocation and invoke
only its `bin/bats` with absolute helper paths. This reuses the offline install
without trusting an editable expanded tree or maintaining a second file manifest.
Clean temporary files on exit and handled interrupts. CI uses this same wrapper
after checkout in every applicable job, with no shared writable Actions cache.
Require Bash, Git, curl, GNU tar/gzip/xz, sha256sum, standard Linux utilities
and Python 3 for reporting. First use needs network access to GitHub.

### 2. Share fixtures and contract logic

Use ordinary named `@test` blocks, one per independently diagnosable scenario,
with unique literal names. No parallel jobs, retries, skip-on-missing or tag
selection. Directory and exact file select the tier and suite.

- `tests/helpers/load.bash` loads support, assert and file in order from the
  verified tree. Export `require_tool NAME`, `require_compose` (parse major/minor
  numerically, require at least 2.24), and `require_image REF` (local inspect
  only). Fail with the tool, required condition and observed version or status
  on absence, malformed output or command failure. Use Bats `run` plus explicit
  status and output assertions, including exact negative statuses. Use file
  assertions for artifacts. Keep required checks inside the relevant suite.
- Put each case's scratch tree, fake remote, command shims and logs under
  `BATS_TEST_TMPDIR`. Shared `start_listener` and `stop_listener` own and reap
  only the Python listener PID they started. Retain the bounded readiness
  check because a spawned process may not yet be listening. Timeout fails
  that case. Close inherited Bats descriptors in the child. Register cleanup
  immediately, use teardown on failure and signal cleanup for owned children.
  Absent resources need no action. A cleanup error fails the run even after a
  passing assertion. No migrated case creates Docker volumes or containers.
- Extract the predicates into `tests/helpers/compose.bash`. Expose
  `check_inventory ROOT`, `check_render ROOT FILE RULE` and
  `check_health ROOT FILE IMAGE` with explicit inputs, status and specific
  diagnostic. Preserve scrubbed environment, tracked-file inventory, profile
  selection, raw YAML checks and exact duration comparisons. Keep Bats
  assertions outside these predicates. Run the same predicates in an isolated
  Bash process against the real root or a fresh mutated Git fixture. Exercise
  the complete ordered checks for refusal cases, including caller directory,
  shell options, Git environment and fake inspect/version responses. No suite
  sources or copies another suite. No fake Docker in the built-image gate.

### 3. One command per check

In `openspec/config.yaml` use unique kebab-case names and literal root-relative
argv commands, with prerequisites in human-readable `notes`. Each path below
is relative to `tests/`. For example, `release-input-tests` runs
`bash tools/bats/run.sh tests/unit/release-input.bats`. Use exactly that form
with one tracked path in both declarations and CI. Reject unknown paths,
extra arguments and empty suites. Keep existing independent job identities
and permissions. Tier labels group jobs without adding an aggregate CI rerun.

| Make target | Check name and file or command | PR placement and additional prerequisites |
| --- | --- | --- |
| test-unit | `test-wiring` → `node tools/openspec/check-wiring.mjs` | Unit/host tier; Node 22.24.0 and installed `tools/openspec/node_modules` |
| test-unit | release-input-tests → unit/release-input.bats | Release input job, host shell tools |
| test-unit | release-promotion → unit/release-promotion.bats | Independent promotion job, Git, jq and local fakes |
| test-unit | healthcheck-probe → unit/healthcheck-probe.bats | Probe job, curl, Python and loopback listeners |
| test-render | compose-hardening-render → render/compose-hardening.bats | Hardening job, Compose 2.24+, jq and Python, no image |
| test-render | compose-hardening-cases → render/compose-hardening-cases.bats | Separate step in that job, same tools and writable scratch Git repo, simulated image responses |
| test-structure | structure → make test-structure | Existing matrix CST step using `TEST_IMAGE`, container-structure-test and unchanged structure-tests.yaml |
| test-runtime | compose-hardening-image → runtime/compose-hardening.bats | Both matrix jobs after build, render prerequisites plus daemon and local image. Run render predicates and metadata comparisons |
| test-integration | compose-integration → make test-integration | Both matrix jobs, daemon, Compose 2.24+, built image and SUT image access |

Keep the two OpenSpec validations first. Run the wiring guard next, then
suite checks in tier order. The `test-wiring` check is in the unit/host tier;
its explicit prerequisite is Node 22.24.0 and installed
`tools/openspec/node_modules`. Preserve the independent release-refs and
production DB URI commands from SMIT-127 in unit and runtime respectively,
retaining their check names where they overlap. Keep Compose secrets in render
with its literal CI command. Include canary, web audit rotation, backup/restore
and pi-cron in local runtime. Keep pi-cron declared **only locally** as after
SMIT-124. Preserve SQLite on both architectures and a distinct amd64-only
`backup-restore-mariadb` check using
`env BACKUP_RESTORE_VENDOR=mariadb bash tests/test-backup-restore.sh`; include
it in runtime and aggregate targets only on amd64. An explicit unsupported
arm64 request fails naming the amd64 prerequisite. Keep the matrix version
assertion and existing architecture conditions.

Set `TEST_IMAGE := $(IMAGE):$(IMAGE_TAG)`. Test targets default `IMAGE=privacyidea`
and `IMAGE_TAG=test`, while command-line overrides remain supported. Pass the
single full reference as `IMAGE` to scripts and `PI_IMAGE` to the integration
stack. Standalone scripts continue to default to `privacyidea:test`; never
append a second tag. Test-target defaults do not alter non-test targets.

`make test` runs the five phony targets serially in table order, propagating
failure. Unit includes the wiring guard after the pinned OpenSpec tool install
and never probes Docker. Keep the old CST recipe under test-structure, but fail
with a named prerequisite if `container-structure-test` is absent. The
integration target checks the Compose floor and daemon at Make level and fails
with the missing prerequisite before running the stack. Before integration
starts, inspect the local SUT image and refuse if it is absent;
invoke the existing Compose command with `--no-build --pull never`, the SUT
exit code and 120-second timeout, a unique Compose project and project-scoped
`down -v` on exit or interrupt. Preserve a failing SUT status and fail on
cleanup error. Keep the mounted `run-tests.sh` →
`integration-provisioned-api.sh` exception exactly as today.

Docker's [`docker compose up` reference](https://docs.docker.com/reference/cli/docker/compose/up/)
documents `--pull` policies including `never` (consulted 2026-12-17). Task
6.7 verifies this option at the declared Compose 2.24 floor and verifies that
an absent local SUT image causes refusal without a pull.

### 4. Show failures without write permissions

Run Bats once per file with `--formatter tap --report-formatter junit --output`
pointing at a fresh private directory. Bats `--formatter tap` is the sole TAP
producer; `report.py` does not synthesize TAP. Accepted declarations are unique,
single-line literal `@test "..." {` headers; use their source line in reports
and annotations. Preserve the runner exit status while processing `report.xml`
even on failure. Use a small Python standard-library XML reader in
`tools/bats/report.py`. Require a complete nonempty set of unique testcase names
matching those declarations. Accept `<failure>` testcases and preserve the
nonzero runner status; reject malformed, incomplete, duplicate, skipped or
errored reports and any mismatch between runner status and JUnit failures.
In CI isolate both raw stdout and stderr in private files. Render only
allowlisted assertion fields (static assertion label and bounded expected /
observed values), never captured output, fixture contents or credentials.
Quote control characters in paths (for example, render newline as `\\n` and
other control bytes as `\\xNN`). Write every scenario and status to
`GITHUB_STEP_SUMMARY`; this is the complete per-scenario guarantee. Annotations
are best-effort within GitHub's limits. Include tracked file, literal `@test`
line as `line=<literal @test line>` and scenario; encode file, line and title properties separately from
message data, escape workflow delimiters/percent/CR/LF, and safely truncate
fields to platform limits. Keep all failures in the summary when annotations
reach their cap. Locally print Bats TAP. No checks-write token, artifact reader
or second test run. Reporting errors fail the suite.

### 5. Check reachability and lint the actual files

Add `test-wiring` with `node tools/openspec/check-wiring.mjs` after the pinned
OpenSpec install in CI and in the declared order. Declare the already locked
YAML parser as a direct pinned dependency in both tool manifests. Parse
`checks` and PR job steps structurally. Fail on parse errors, duplicate keys,
malformed declarations or unresolved test commands. Compare exact argv and
tracked paths, never YAML comments, job names or substrings.

Inventory NUL-delimited Git paths including all `.bats` files, scripts under
`tests/`, test- and integration-prefixed scripts elsewhere and `run-tests.sh`.
Require suite and helper paths to be regular tracked files: reject Git symlink
mode and linked worktree targets, including targets outside the inventory.
Allow only source-only `.bash` helpers under `tests/helpers/` with no test
blocks or executable bit. Reject other new suite formats. Require each
migrated file in exactly one check and an effectively enabled PR job and step
at its tier. Parse job/step conditions and known matrix predicates; reject
disabled or unknown gating conditions for required suites. Verify expected
matrix legs explicitly. Preserve only the declared amd64 MariaDB and
local-only cron exceptions. Verify both integration mounts, SUT command and
driver call explicitly. Reject deleted targets, print missing paths and quote
control characters in all path diagnostics. Keep
the temporary legacy exception list explicit: `tests/test-db-uri-encoding.sh`
is currently unwired, and the release-refs workflow/script citation refers to
the absent `tests/test-release-refs.sh`. Remove these exceptions once SMIT-127
(`update-ci-test-gates`) lands. SMIT-127 is raised and MUST merge before PR #12
merges and before the Apply exit gate/Verify handoff. Harness Apply may begin
in parallel; the guard accepts only these two recorded gaps until SMIT-127
lands, and task 1.9 removes them before Apply can exit.

Require literal direct invocations, forbid suite basenames in other suites'
executable statements including source, load, bash, run and copied paths, and
reject indirect test dispatch. Report caller and target. Include helpers in the
call scan. This convention checks static references, not arbitrary computed
shell behavior. Review dynamic commands for compliance. Exercise orphan,
rename, commented-out step, nested call, disabled job/step, linked target,
missing matrix leg and integration exception fixtures.

Keep severity `error` and actionlint 1.7.12. Replace the ShellCheck action's
download with a pinned v0.12.0 archive install in the amd64-only lint job. Fetch
the reviewed Linux x86_64 `.tar.xz` archive into private staging, verify SHA-256
`28827970d4166f58329182a0593f506ea54b40e34f18414ff43392baff9dc754` before
unpacking, and invoke that exact binary directly with `-S error`. Preserve the
reviewed discovery set: tracked `.sh`, `.bash` and `.bats` files plus the
extensionless `prebuildfs/usr/sbin/install_packages`. Verify all paths are
logged, and a mismatched archive refuses before extraction. Use
`#!/usr/bin/env bats` and native single-line test headers. Keep harness logic
out of workflow shell snippets. Exclude shfmt because adding a formatter and
a new pin contributes no parity evidence to this migration.

## Risks / Trade-offs

Archive changes upstream block fresh installs until pins are reviewed.
Per-invocation unpacking costs local I/O but makes cache checks deterministic.
The largest parity risk is splitting the hardening predicates. Map old lines
to named scenarios and assertions in tasks, including all 25 success sites,
29 diagnostics and 37 case sites plus direct checks. Map all 32 release inputs
and wiring assertions, six promotion checks and 12 probe cases plus both
preflights. Counts alone cannot prove refusal semantics.

## Migration and rollback

SMIT-127 (`update-ci-test-gates`) MUST merge before PR #12 merges and before
the Apply exit gate/Verify handoff. Harness Apply may start in parallel. The
test-wiring exception list makes interim checks satisfiable until SMIT-127
lands; task 1.9 removes those exceptions after the merge. Retain SMIT-127's
structural wiring coverage and independent checks. Switch each suite,
declaration, Make caller and CI entry together, removing the old entry point.
Update the command map, agent and contributor guides and historical profile.
The change has 40 tracked tasks, including task 1.10, within the Large
budget. Keep secrets, runtime migration and database expansion independently
reviewable.

Before merge, rollback is a draft-branch revert of the harness commits. After
merge, rollback is one revert PR against `main` reverting the harness merge
commit, sized like the original change and restoring scripts, Make targets,
tool manifests, CI, checks and docs together. Both paths retain SMIT-127's gate
repairs and SMIT-124, verify restored commands and PR job inventory (including
absence of a cron step), and leave ignored `tools/bats/.cache/` archives inert.
No deployed state, image rebuild or data restore is needed.

## Open questions and pre-gate observations

The Developer's probes at `5db2fff` and delta probes at `cb80d66` are recorded
in tasks 6.1–6.7; all were scratch implementations outside the tracked tree
and do not establish final implementation behaviour. The delta probes observed
cache swap/race and link refusal, 13-row reporting and annotation caps, direct
ShellCheck digest refusal, unit wiring without Docker, named Make prerequisite
refusals, target architecture mapping, and Compose 2.24.0 no-pull behavior.
Bats 1.12.0 also demonstrated that CR/LF/tab suite paths miscount declarations;
task 1.10 requires discovery-time refusal with a quoted path diagnostic. The
arm64 Compose client ran under QEMU against a native amd64 daemon, so native
arm64-daemon behavior remains unobserved and is a native CI verification item
in task 6.7. The probes do not establish final implementation behavior. Check
the built-image comparison against the baseline image and capture actual
annotation behavior during Apply (task 6.8).

## External contract evidence

Consulted 2026-12-17. These sources inform the design and do not prove a
repository check passed.

- The four tagged upstream trees linked above supply the runner and helper
  libraries. [Bats usage](https://github.com/bats-core/bats-core/blob/v1.12.0/docs/source/usage.md)
  documents simultaneous console and JUnit output. The [formatter](https://github.com/bats-core/bats-core/blob/v1.12.0/libexec/bats-core/bats-format-junit)
  writes testcase names and failure text. [GitHub workflow commands](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-commands)
  describe error annotations and step summaries.
- The [ShellCheck v0.12.0 release API](https://api.github.com/repos/koalaman/shellcheck/releases/tags/v0.12.0)
  archive digest `28827970d4166f58329182a0593f506ea54b40e34f18414ff43392baff9dc754`
  was confirmed by DevOps on 2026-12-17. The
  [v0.12.0 parser](https://github.com/koalaman/shellcheck/blob/v0.12.0/src/ShellCheck/Parser.hs)
  includes Bats test syntax. The Developer's 2026-12-17 scratch probe replayed
  the pinned action discovery inputs and logged all `.bats` files and the
  extensionless script; task 6.4 verifies mismatch refusal for the direct
  install specified here.
- Docker's [`docker compose up` reference](https://docs.docker.com/reference/cli/docker/compose/up/)
  documents `--pull` policies including `never` (consulted 2026-12-17). Task
  6.7 verifies it at this repository's Compose 2.24 minimum.
