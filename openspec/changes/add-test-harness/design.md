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
Exclude that path from the build context too. On absence only, download once
with curl into a private temporary file, verify with sha256sum before extraction
and publish the verified archive by rename. Recheck each existing archive
on every use. Refuse a symlink, wrong digest, failed fetch or failed unpack
with project and tag, exit nonzero and leave existing cache entries untouched.
No retry, automatic replacement, global Bats or alternate mirror. A maintainer
can remove a damaged archive explicitly. Use tag-specific filenames for upgrades.

Extract into a fresh private temporary directory per invocation and invoke
only its `bin/bats` with absolute helper paths. This reuses the offline install
without trusting an editable expanded tree or maintaining a second file manifest.
Clean temporary files on exit and handled interrupts. CI uses this same wrapper
after checkout in every applicable job, with no shared writable Actions cache.
Require Bash, Git, curl, GNU tar/gzip, sha256sum, standard Linux utilities and
Python 3 for reporting. First use needs network access to GitHub.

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
| test-unit | release-input-tests → unit/release-input.bats | Release input job, host shell tools and wiring parser from the gates change |
| test-unit | release-promotion → unit/release-promotion.bats | Independent promotion job, Git, jq and local fakes |
| test-unit | healthcheck-probe → unit/healthcheck-probe.bats | Probe job, curl, Python and loopback listeners |
| test-render | compose-hardening-render → render/compose-hardening.bats | Hardening job, Compose 2.24+, jq and Python, no image |
| test-render | compose-hardening-cases → render/compose-hardening-cases.bats | Separate step in that job, same tools and writable scratch Git repo, simulated image responses |
| test-structure | structure → make test-structure IMAGE=privacyidea IMAGE_TAG=test | Existing matrix CST step using the same image and unchanged structure-tests.yaml |
| test-runtime | compose-hardening-image → runtime/compose-hardening.bats | Both matrix jobs after build, render prerequisites plus daemon and local image. Run render predicates and metadata comparisons |
| test-integration | compose-integration → make test-integration | Both matrix jobs, daemon, Compose 2.24+, built image and SUT image access |

Keep the two OpenSpec validations first. Run the wiring guard next, then
suite checks in tier order. Preserve the independent release-refs and production
DB URI commands from `update-ci-test-gates` in unit and runtime respectively,
retaining its check names where they overlap. Keep Compose secrets in render
with its literal CI command. Include canary, web audit rotation, backup/restore
and pi-cron in local runtime. Keep pi-cron declared **only locally** as after
SMIT-124. Preserve SQLite on both architectures and a distinct amd64-only
`backup-restore-mariadb` check using
`env BACKUP_RESTORE_VENDOR=mariadb bash tests/test-backup-restore.sh`.
Keep the matrix version assertion and existing architecture conditions.
A direct request for an unsupported variant fails with its prerequisite.

`make test` runs the five phony targets serially in table order, propagating
failure. Unit never probes Docker. Keep the old CST recipe under test-structure.
For the aggregate use `privacyidea:test` by default, built beforehand with
`make build IMAGE=privacyidea IMAGE_TAG=test`. Derive the full reference once
from Make's repository and tag and pass it to scripts as IMAGE and to the
integration stack as PI_IMAGE. Never append a second tag. Standalone script
checks default to privacyidea:test. Do not implicitly build or pull the SUT.
Use the existing integration command, SUT exit code and 120-second timeout
with a unique Compose project and project-scoped down -v on exit or interrupt.
Preserve a failing SUT status and fail on cleanup error. Keep the mounted
run-tests.sh → integration-provisioned-api.sh exception exactly as today.

### 4. Show failures without write permissions

Run Bats once per file with `--formatter tap --report-formatter junit --output`
pointing at a fresh private directory. Preserve its exit status while processing
`report.xml` even on failure. Use a small Python standard-library XML reader
in `tools/bats/report.py`. Require a complete nonempty set of unique testcase
names matching the file's literal test declarations. Reject malformed, missing,
skipped, inconsistent or failed results. Print TAP locally. In Actions write
each case and status to GITHUB_STEP_SUMMARY and emit a workflow error annotation
per failure with tracked file, scenario and failed assertion. Use short static
assertion labels and safe expected/observed values, never fixture contents,
credentials or arbitrary captured output. Escape workflow command data and
Markdown, suppress command interpretation of raw TAP in CI, and fail on
reporting errors. No checks-write token, artifact reader or second test run.
A failed assertion does not terminate later Bats scenarios.

### 5. Check reachability and lint the actual files

Add `test-wiring` with `node tools/openspec/check-wiring.mjs` after the pinned
OpenSpec install in CI and in the declared order. Declare the already locked
YAML parser as a direct pinned dependency in both tool manifests. Parse
`checks` and PR job steps structurally. Fail on parse errors, duplicate keys,
malformed declarations or unresolved test commands. Compare exact argv and
tracked paths, never YAML comments, job names or substrings.

Inventory NUL-delimited Git paths including all .bats files, scripts under
tests/, test- and integration-prefixed scripts elsewhere and run-tests.sh.
Allow only source-only .bash helpers under tests/helpers/ with no test blocks
or executable bit. Reject other new suite formats. Require each migrated file
in exactly one check and matching PR step at its tier, every legacy suite in
a declared check, and verify both integration mounts, SUT command and driver
call explicitly. Reject deleted targets and print missing paths. Keep the
local-only cron exception explicit. Require literal direct invocations,
forbid suite basenames in other suites' executable statements including
source, load, bash, run and copied paths, and reject indirect test dispatch.
Report caller and target. Include helpers in the call scan. This convention
checks static references, not arbitrary computed shell behavior. Review
dynamic commands for compliance. Exercise orphan, rename, commented-out step,
nested call and integration exception fixtures.

Keep severity error and actionlint 1.7.12. Pin the existing ShellCheck action's
version input to `v0.12.0`. Its default discovery includes .bash and .sh but
omits .bats. Set additional_files to `install_packages .bats` because it builds
suffix matches with find -name, which expects basenames. Verify the logged
paths include the existing extensionless script and every Bats file. Use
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

Reconcile with the separately merged gates change before harness merge.
Retain its structural wiring coverage and independent checks. Switch each
suite, declarations, Make callers and CI together, removing the old entry
point. Update the command map, agent and contributor guides and historical
profile. Budget about 30–36 tasks including per-file evidence. Keep secrets,
runtime migration and database expansion independently reviewable.

Revert the harness commits as a unit against the post-gates baseline, restoring
scripts, Make targets, tool manifests, CI, checks and docs together. Keep
SMIT-124 and the independent gate repairs. Verify restored commands and PR
job inventory, including absence of a cron step. Unused ignored archives may
remain inert. No deployed state, image rebuild or data restore is needed.

## Open questions and pre-gate observations

No runner choice remains for this slice. Before approval record probes for
fresh/offline/corrupt provisioning, a failing then passing Bats pair with XML
and escaped summary, cleanup after failure and interruption, lint discovery,
unit with an unusable Docker socket, real render versus mocked inspect, and
missing Compose/image refusal. Check the built-image comparison against the
baseline image and capture the actual PR annotation during Apply. These are
verification obligations, not observations claimed by this document.

## External contract evidence

Consulted 2026-12-17. These sources inform the design and do not prove a
repository check passed.

- The four tagged upstream trees linked above supply the runner and helper
  libraries. [Bats usage](https://github.com/bats-core/bats-core/blob/v1.12.0/docs/source/usage.md)
  documents simultaneous console and JUnit output. The [formatter](https://github.com/bats-core/bats-core/blob/v1.12.0/libexec/bats-core/bats-format-junit)
  writes testcase names and failure text. [GitHub workflow commands](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-commands)
  describe error annotations and step summaries.
- [Action 2.0.0 at the CI SHA](https://github.com/ludeeus/action-shellcheck/blob/00cae500b08a931fb5698e11e79bfbd38e612a38/action.yaml)
  defaults to stable, downloads x86_64 and expands additional suffixes.
  The extracted Linux x86_64 stable and [v0.12.0](https://github.com/koalaman/shellcheck/releases/tag/v0.12.0)
  executables both hashed to SHA-256
  `2e1c33d3178d2638978618a20bdb9d0dc099899d2570d91a6f5cc37224aece46`.
  Its [parser](https://github.com/koalaman/shellcheck/blob/v0.12.0/src/ShellCheck/Parser.hs)
  includes Bats test syntax. The local 0.11.0 probe alone cannot establish CI coverage.
