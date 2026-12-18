# Proposal

## Why

The web audit rotation check is still a 1,244-line legacy shell test, so it reports failures as one opaque script and has an intermittent worker ownership readiness failure. Migrating it into the repository's pinned scenario harness while retaining five high-value contracts will make local and amd64/arm64 CI results identifiable and consistent.

## What Changes

- Replace the legacy script with a five-scenario built-image Bats suite for `sqlite-default-control`, `loaded-override`, `external-override-refusal`, `worker-ownership`, and `drain`.
- Use the pinned Bats runner, shared helper library, named scenario reporting, and existing `privacyidea:test` image default; remove discarded scenarios and now-unused fixtures/helpers.
- Diagnose and correct the intermittent `worker-ownership` readiness failure based on captured evidence, without adding retries.
- Keep the `web-audit-rotation` check name and CI job/step identity, but point the declared check, CI, and runtime Make target at the same new Bats entry point.
- Update the affected contributor and agent guidance, including the stale MariaDB attribution in the README.
- Explicitly withdraw the multi-worker refusal test assertion as test-only coverage; product behavior and runtime code remain unchanged.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `test-harness`: specify the retained web audit rotation scenarios and require their named reporting through the common harness and shared helpers.

## Impact

Affected paths include the runtime suite and shared test helpers, pinned harness invocation, Make runtime tier, declared check and CI wiring, test wiring guard inputs, `test-harness` spec, and contributor/agent documentation. The suite remains Docker-backed and requires the built image; CI continues to run it on amd64 and arm64. No production code, dependencies, job permissions, CI job identity, or check name change. The helper API adds a shared test module boundary, so a short Solution Architect review/design is needed before tasks are finalized. The shortest runtime observation for the intermittent ownership case is one focused run of the new ownership scenario against the local built image, capturing container readiness timestamps, worker logs, exit status, and cleanup state. This observation is required before Proposal Review; the Coordinator is asked to dispatch the Developer to perform it.

## Triage findings

1. **Migration shape — resolved.** The confirmed Standard scope migrates the legacy script to five named built-image Bats scenarios, uses the shared loader/helpers and pinned harness, retains the image default, removes the legacy entry and unused fixtures, and diagnoses worker ownership without retries. The external destination refusal should use a local/synthetic refusal fixture if it can prove the same refusal without MariaDB.
2. **Check and CI wiring — resolved.** Keep the `web-audit-rotation` check and existing CI step identity/placement. Update the check, CI command and `Makefile` runtime target together to `bash tools/bats/run.sh tests/runtime/web-audit-rotation.bats`; update all identified suite descriptions. The wiring guard already accepts a Bats suite through the wrapper; `test-wiring` will verify that mapping.
3. **SMIT-126 overlap — resolved.** This is not a duplicate. Its MariaDB fixture-recorder and eight-worker assertion items are superseded by the scenario removals here; its separate product-code items remain separate. Correct the README attribution that refers to MariaDB refusal evidence as part of the runtime checks.
4. **SMIT-119 and harness convention — resolved.** SMIT-119 is merged and left this runtime suite for follow-up. This change is the separately scoped migration; it follows the existing harness requirements for shared fixtures/assertions, individual scenario reporting, and the same CI/check entry point.
5. **Spec test-wording tension — resolved as an explicit coverage withdrawal.** The existing maintenance-scheduler wording calls for a multi-worker refusal test, while the confirmed five-scenario scope removes that test and uses the single-worker external refusal case. This proposal records the test-only withdrawal; it does not change product behavior or weaken the operational refusal contract. No maintenance-scheduler requirement edit is proposed. The test-harness delta will state the retained suite contract.

## Affected paths

| Path | Coverage |
|---|---|
| `tests/test-web-audit-rotation.sh` → `tests/runtime/web-audit-rotation.bats` | Modified capability `test-harness`: five named contracts; obsolete cases/fixtures removed. |
| `tests/helpers/load.bash` | Modified capability `test-harness`: load the shared runtime fixture/helper API for the migrated suite. |
| `tests/helpers/runtime.bash` (new shared helper module) | Modified capability `test-harness`: reusable Docker runtime fixture lifecycle and preconditions; reviewed as a module boundary. |
| `tools/bats/run.sh` | Modified capability `test-harness`: invokes the new suite through the pinned harness. |
| `Makefile` (`test-runtime`) | Modified capability `test-harness`: runtime tier invokes the same Bats entry point. |
| `openspec/config.yaml` (`web-audit-rotation` check and context) | Modified capability `test-harness`: check name retained; command, prerequisites and suite description updated. |
| `.github/workflows/ci.yml` (existing amd64/arm64 step) | Modified capability `test-harness`: same job and step identity invoke the same Bats entry point on both architectures. |
| `tools/openspec/check-wiring.mjs` | Modified capability `test-harness`: its tracked-entry/check/CI mapping must recognize the renamed `.bats` path; explicitly verify whether code change is needed. |
| `AGENTS.md` | Modified capability `test-harness`: update runtime command, scenario list, and tracked suite inventory. |
| `CLAUDE.md` | Modified capability `test-harness`: update suite description, prerequisites and scenario coverage. |
| `README.md` | Modified capability `test-harness`: update runtime tier command/description and remove the stale MariaDB refusal attribution. |
| `openspec/specs/test-harness/spec.md` | Modified capability: retain named web audit coverage and require individual harness reporting with shared helpers. |
| `openspec/specs/maintenance-scheduler/spec.md` | Explicitly excluded from edits: the five-scenario scope withdraws this test assertion only; the runtime refusal contract stays unchanged. |
| `.github/workflows/release.yml`, release scripts and permissions | Explicitly excluded: this test migration does not affect release behavior, secrets, permissions, or release workflow wiring. |
| Product runtime files under `rootfs/`, `Dockerfile`, Compose files, and `structure-tests.yaml` | Explicitly excluded: no product behavior or image contract changes are in scope. |
| Other test entry points and `tests/helpers/compose.bash` | Explicitly excluded: they do not implement or read this suite's runtime fixture behavior; existing compose helpers remain scoped to compose-hardening. |
