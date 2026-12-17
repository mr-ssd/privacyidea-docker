# Proposal

## Why

The release workflow already declares seven direct job dependencies that supply outputs and results used by downstream conditions and bindings, but the wiring guard does not enforce them. A later workflow edit could remove one while both the guard and its refusal fixtures still pass, weakening the documented release-pipeline contract.

## What Changes

- Require all seven existing direct `needs` edges in the workflow wiring guard and add one offline refusal fixture for removal of each edge.
- Specify that removal of any required direct dependency makes the wiring check fail with a diagnostic identifying that dependency.

The workflow YAML and release behavior do not change. User-visible impact is stronger CI detection of workflow wiring regressions before merge. Risk is limited to a false rejection if a fixture or expected edge is modeled incorrectly; the declared wiring check runs offline, and reverting the guard and fixture changes restores the prior behavior.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `release-pipeline`: specify fail-closed coverage for every direct producer dependency consumed by checked conditions and bindings.

## Affected paths

- `tests/check-release-workflow-wiring.mjs` — covered by the changed `Workflow wiring is checked` and `Workflow wiring fails closed` scenarios; add the missing edge assertions and seven removal fixtures.
- `.github/workflows/release.yml` — covered by those scenarios as the workflow input. Excluded from edits because all seven edges already exist; the test reads this file.
- `.github/workflows/ci.yml` — covered by `Workflow wiring is checked`; it invokes the guard in the OpenSpec CI job. No invocation or job change is needed.
- `openspec/config.yaml` — covered by `Workflow wiring is checked`; its `release-workflow-wiring` declaration names the command and offline fixture note. The declaration is already correct and remains unchanged.
- `openspec/specs/release-pipeline/spec.md` — covered by the modified scenarios; the requirement is clarified to name the direct dependency refusal contract.

## Triage findings

1. **All seven workflow edges are already present; the guard table and refusal fixtures omit them. — Resolved.** The confirmed scope changes only the guard and release-pipeline contract. The existing `build`→`reserve`, `publish`→`test`, `test`→`validate`, `test`→`build`, and `publish-edge`→`validate`, `build`, and `test` edges in `.github/workflows/release.yml` are read and verified, not edited.
2. **Overlap with SMIT-127 and excluded work. — Resolved.** SMIT-127 is merged and archived; this change covers only the remaining direct-needs guard coverage. PR #12 and `tools/openspec/` are outside scope and will not be changed.
