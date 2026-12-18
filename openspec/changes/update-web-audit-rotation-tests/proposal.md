# Proposal

## Why

The web audit rotation check is still a 1,244-line legacy shell test, so it reports failures as one opaque script and has an intermittent worker ownership readiness failure. Migrating it into the pinned scenario harness will make the five retained contracts individually visible and keep local and amd64/arm64 check wiring consistent. The prior readiness failure was not reproduced and its cause remains open pending maintainer acceptance of the diagnostics-only deferral.

## What Changes

- Replace the legacy script with a five-scenario built-image Bats suite for `sqlite-default-control`, `loaded-override`, `external-override-refusal`, `worker-ownership`, and `drain`.
- Use the pinned Bats runner, shared helper library, named scenario reporting, and existing `privacyidea:test` image default; remove discarded scenarios and now-unused fixtures/helpers.
- Preserve bounded readiness diagnostics and do not add retries. The focused legacy probe did not reproduce the earlier timeout; defer a cause correction pending explicit maintainer acceptance of this diagnostics-only scope.
- Limit failure output to synthetic credentials, fixed event markers and selected state fields; verify a forced failure with a dummy marker does not leak into Bats output or saved evidence.
- Keep the `web-audit-rotation` check name and CI job/step identity, but point the declared check, CI, and runtime Make target at the same new Bats entry point.
- Add a named `mariadb:10.11` pre-pull step before the web audit check in both architecture legs. Locally, require the selected MariaDB fixture image to be preloaded; `MARIADB_IMAGE` selects the image, defaulting to `mariadb:10.11`, and the suite does not pull it.
- Update the affected contributor and agent guidance, including the stale MariaDB attribution in the README.
- Request acceptance of withdrawing the multi-worker refusal assertion as test-only coverage; keep this decision open until the maintainer responds. Product behavior and runtime code remain unchanged.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `test-harness`: specify the retained web audit rotation scenarios and require their named reporting through the common harness and shared helpers.

## Impact

Affected paths include the runtime suite and shared test helpers, pinned harness invocation, Make runtime tier, declared check and CI wiring, MariaDB fixture pre-pull, test wiring guard inputs, `test-harness` spec, and contributor/agent documentation. The suite requires the Bats runner host toolchain (Bash, Python 3, curl, tar, gzip, xz, sha256sum, mktemp, mv, ln, readlink, dirname, basename, cat, grep and sed), Docker, a prebuilt application image, and the selected preloaded MariaDB fixture image. First use of the harness fetches the pinned archives; later runs use its local cache. CI pre-pulls the default MariaDB image on amd64 and arm64. No production code, dependencies, job permissions, CI job identity, or check name change. The shared runtime helper adds a module boundary; the Solution Architect design is included in this change. Before edits, the existing runtime Bats runner passed its six-scenario compose-hardening suite, and the wiring guard passed with 20 checks, 16 tracked entries, two helpers, and no active temporary exceptions.

The shortest available observation was a one-run focused copy of the legacy script's preflight, bootstrap, and `worker-ownership` case against `privacyidea:test` (`sha256:45c7d1dc299033a528ccd5b9cdfc9a3554c31028dae6026fccc805cfc7470f4f`), with runtime image file hashes matching the probe head. It exited 0 in 47.3 seconds. Bootstrap readiness was 20 seconds (18 polls; 04:02:54.536Z–04:03:14.686Z); ownership readiness was 8 seconds (7 polls; 04:03:16.149Z–04:03:24.456Z). The refusal at 04:03:25.506Z was in the original web log; the peer started at 04:03:25.508Z, became ready with its own refusal in its log, and had no rotation outcome. The peer refusal's separate timestamp was not captured. The owner rotated at 04:03:32.889Z (`outcome=ok rc=0 duration_ms=2718 rows_deleted=7`), seeded main/external counts were `5 8`, and the singleton lock-holder assertion passed. After clean SIGTERM to owner PID 346, replacement PID 663 acquired ownership. Owner exit logged the active-work wait and then `outcome=nothing-to-rotate rc=0 duration_ms=2568 rows_deleted=0`. `docker stop -t 30` exited 0, with status `exited` and `OOMKilled=false`; cleanup left no prefixed containers, volumes, or networks. The earlier readiness deadline failure was not reproduced, so its cause remains unknown; this probe indicates no product-code change. The migrated case must attribute the peer refusal to the peer's own log and capture its timestamp, retain bounded readiness and selected inspect/log diagnostics on expiry, and add no retries.

## Triage findings

1. **Migration shape — resolved.** The confirmed Standard scope migrates the legacy script to five named built-image Bats scenarios, uses the shared loader/helpers and pinned harness, retains the application image default, removes the legacy entry and unused fixtures, and preserves bounded ownership diagnostics without retries. Keep MariaDB unless an alternative demonstrates equivalent refusal and row-preservation evidence.
2. **Check and CI wiring — resolved.** Keep the `web-audit-rotation` check name and existing job/step identity. Atomically replace the legacy tracked entry point and update the check, `Makefile` runtime target and CI command to `bash tools/bats/run.sh tests/runtime/web-audit-rotation.bats`; add a named `docker pull mariadb:10.11` step before the web check in both architecture legs. Update all suite descriptions and prerequisites. The wiring guard already accepts the Bats wrapper form and maps this check to the matrix job; verify it after the atomic migration.
3. **SMIT-126 overlap — resolved.** This is not a duplicate. Its MariaDB fixture-recorder and eight-worker assertion items are superseded by the scenario removals here; its separate product-code items remain separate. Correct the README attribution that refers to MariaDB refusal evidence as part of the runtime checks.
4. **SMIT-119 and harness convention — resolved.** SMIT-119 is merged and left this runtime suite for follow-up. This change is the separately scoped migration; it follows the existing harness requirements for shared fixtures/assertions, individual scenario reporting, and the same CI/check entry point.
5. **Spec test-wording tension — open pending explicit maintainer acceptance.** `openspec/specs/maintenance-scheduler/spec.md:206` says tests add a multi-worker case asserting one refusal pair per eligible worker. The five-scenario scope removes that test and keeps external refusal at one worker. The focused legacy ownership probe passed but does not observe multi-worker refusal multiplicity and is not a waiver. Request explicit maintainer acceptance of this test-only coverage withdrawal before Proposal Review; do not change the runtime refusal contract or mark this finding resolved without that acceptance. No maintenance-scheduler spec edit is proposed in this change.

## Open Proposal decisions

- **Diagnostics-only deferral — open pending explicit maintainer acceptance.** The focused legacy ownership probe passed but did not reproduce the earlier readiness deadline, and its cause remains unknown. This proposal provides bounded diagnostics and no retries but does not claim to correct the cause or guarantee the previous failure is eliminated. Request the maintainer's explicit acceptance of this deferred cause correction before Proposal Review; if not accepted, revise the proposal before review.

## Affected paths

| Path | Coverage |
|---|---|
| `tests/test-web-audit-rotation.sh` → `tests/runtime/web-audit-rotation.bats` | Modified capability `test-harness`: five named contracts; obsolete cases/fixtures removed. |
| `tests/helpers/load.bash` | Modified capability `test-harness`: load the shared runtime fixture/helper API for the migrated suite. |
| `tests/helpers/runtime.bash` (new shared helper module) | Modified capability `test-harness`: reusable Docker runtime fixture lifecycle and preconditions; reviewed as a module boundary. |
| `tools/bats/run.sh` | Modified capability `test-harness`: invokes the new suite through the pinned harness. |
| `Makefile` (`test-runtime`) | Modified capability `test-harness`: runtime tier invokes the same Bats entry point. |
| `openspec/config.yaml` (`web-audit-rotation` check and context) | Modified capability `test-harness`: check name retained; command, prerequisites and suite description updated. |
| `.github/workflows/ci.yml` (existing amd64/arm64 step and named MariaDB pre-pull) | Modified capability `test-harness`: both architecture legs pre-pull `mariadb:10.11` before the unchanged web audit job/step invokes the same Bats entry point. |
| `tools/openspec/check-wiring.mjs` | Modified capability `test-harness`: its tracked-entry/check/CI mapping must recognize the renamed `.bats` path; explicitly verify whether code change is needed. |
| `AGENTS.md` | Modified capability `test-harness`: update runtime command, scenario list, and tracked suite inventory. |
| `CLAUDE.md` | Modified capability `test-harness`: update suite description, prerequisites and scenario coverage. |
| `README.md` | Modified capability `test-harness`: document the runtime command and full prerequisites, `MARIADB_IMAGE` selection and preload requirement; remove the stale MariaDB refusal attribution. |
| `openspec/specs/test-harness/spec.md` | Modified capability: retain named web audit coverage and require individual harness reporting with shared helpers. |
| `openspec/specs/maintenance-scheduler/spec.md` | Explicitly excluded from edits: the five-scenario scope withdraws this test assertion only; the runtime refusal contract stays unchanged. |
| `.github/workflows/release.yml`, release scripts and permissions | Explicitly excluded: this test migration does not affect release behavior, secrets, permissions, or release workflow wiring. |
| Product runtime files under `rootfs/`, `Dockerfile`, Compose files, and `structure-tests.yaml` | Explicitly excluded: no product behavior or image contract changes are in scope. |
| Other test entry points and `tests/helpers/compose.bash` | Explicitly excluded: they do not implement or read this suite's runtime fixture behavior; existing compose helpers remain scoped to compose-hardening. |
