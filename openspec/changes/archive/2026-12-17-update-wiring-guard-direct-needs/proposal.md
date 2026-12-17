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

- `tests/check-release-workflow-wiring.mjs` — covered by `Workflow wiring is checked` and `Workflow wiring fails closed`; add assertions and one removal fixture for each of the seven omitted edges.
- `.github/workflows/release.yml` — covered by those scenarios as the guard's input. Excluded from edits because all seven edges already exist; the test reads this file.
- `.github/workflows/ci.yml` — covered by `Workflow wiring is checked`; it invokes the guard in the OpenSpec CI job. Excluded from edits because the invocation and job already exist.
- `openspec/config.yaml` — covered by `Workflow wiring is checked`; its `release-workflow-wiring` declaration names the command and offline fixture note. Excluded from edits because the declaration is already correct.
- `openspec/specs/release-pipeline/spec.md` — covered by the modified `Pull requests run secret-free CI gates` requirement and its `Workflow wiring is checked` and `Workflow wiring fails closed` scenarios.
- `README.md` — describes the declared checks and local wiring-check setup. Excluded from edits because neither command nor prerequisite changes.
- `CLAUDE.md` — describes CI jobs and check invocation. Excluded from edits because the CI job and its command do not change.
- `AGENTS.md` — describes OpenSpec checks and workflow commands. Excluded from edits because this change does not alter the check declaration or workflow procedure.
- `docs/project-profile.md` — inventories release and CI checks. Excluded from edits because the existing inventory remains accurate.
- `openspec/specs/spec-workflow/spec.md` — covers the general OpenSpec check and proposal/apply process. Excluded from edits because no workflow-process requirement changes; the release-pipeline contract is owned by `release-pipeline`.

## Triage findings

1. **All seven workflow edges are already present; the guard table and refusal fixtures omit them. — Resolved.** The confirmed scope changes only the guard and release-pipeline contract. The existing `build`→`reserve`, `publish`→`test`, `test`→`validate`, `test`→`build`, and `publish-edge`→`validate`, `build`, and `test` edges in `.github/workflows/release.yml` are read and verified, not edited. The two changed scenarios are `Workflow wiring is checked` and `Workflow wiring fails closed` under `Pull requests run secret-free CI gates`.
2. **Overlap with SMIT-127 and excluded work. — Resolved.** SMIT-127 is merged and archived; this change covers only the remaining direct-needs guard coverage. PR #12 and `tools/openspec/` are outside scope and will not be changed.
