## Why

Pull-request checks omit exercised suites, misattribute release-promotion failures, and cite a missing release-ref test. This leaves maintainers without a reliable, accurately named view of the repository's CI coverage.

## What Changes

- Add independently declared and visibly named gates for database URI encoding, release promotion, release-ref behavior, compose hardening render and image variants, and the structural workflow-wiring contract.
- Replace the release workflow text/indentation grep with structural YAML checks and provision the pinned Node toolchain for that check in CI and local instructions.
- Resolve the encoding test fidelity gap by explicitly labelling it a contract mirror; note that it can drift from the production encoder.
- Reconcile ShellCheck severity documentation with the configured error threshold.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `release-pipeline`: define independently runnable pull-request gates and workflow-wiring coverage.
- `spec-workflow`: ensure repository check declarations describe prerequisites and reader-facing CI gates.

## Impact

Expected paths include release test scripts and `.github/scripts/{release-refs,resolve-release-input,promote-release}.sh`; `.github/workflows/{ci.yml,release.yml,check-pi-version.yml}`; `openspec/config.yaml`; and contributor guidance in `README.md`, `CLAUDE.md`, `AGENTS.md`, and `docs/project-profile.md`. No changes to PR #12 or `tools/openspec/` are in scope.

## Affected paths

- `openspec/specs/release-pipeline/spec.md` — capability owner for PR check behavior; readers include CI maintainers and contributors relying on the declared check list.
- `openspec/specs/spec-workflow/spec.md` — owner for check declarations and prerequisite notes; readers include every SDD role and maintainers following `openspec/config.yaml`.
- `.github/workflows/ci.yml` and `.github/workflows/release.yml` — workflow readers and GitHub PR check consumers.
- `.github/workflows/check-pi-version.yml` and `.github/scripts/{release-refs,resolve-release-input,promote-release}.sh` — feeder, resolver and promoter callers of the shared release-ref rules.
- `openspec/config.yaml` — Developer/QA/Coordinator and local contributors run its declared checks.
- `README.md`, `CLAUDE.md`, `AGENTS.md`, and `docs/project-profile.md` — contributor and project-maintainer readers of check declarations, CI topology and lint guidance.
- `tests/test-db-uri-encoding.sh`, `tests/test-release-input.sh`, `tests/test-release-promotion.sh`, new `tests/test-release-refs.sh`, and new `tests/check-release-workflow-wiring.mjs` — direct suite and guard callers.

## Triage findings

1. **Structural guard ownership and yaml loading:** place the guard in repository test/workflow paths, not `tools/openspec/` or PR #12. The design uses the existing lockfile-resolved `yaml` package from the repository's OpenSpec tooling install, without adding a direct dependency; no harness exception removal is planned here because the triage established none exists on main or PR #12. Reconcile the separate harness proposal during its rebase.
2. **Toolchain prerequisite:** CI and local invocation provision pinned Node 22.24.0 and install from the existing lockfile before running the structural guard. Record this prerequisite on the declared check.
3. **Promotion identity:** use a distinct CI job named `Release promotion` and declared check `release-promotion`; remove the tail call from release-input so failures are attributed independently.
4. **Compose hardening split:** declare `compose-hardening-render` (Compose 2.24+, no image), `compose-hardening-cases` (Compose 2.24+, no image), and `compose-hardening-image` (Compose 2.24+ and built `privacyidea:test`). Rename the existing `compose-hardening` declaration and update all references.
5. **Lint overlap:** this change owns correcting `AGENTS.md` ShellCheck severity, since it lands first. The add-test-harness task should verify the corrected wording rather than repeat the edit. SMIT-121 also touches `AGENTS.md` and `openspec/config.yaml`; preserve its context and AGENTS line-11 edits by integrating this change first and reconciling overlapping config edits during its rebase.
6. **Encoding fidelity:** retain an explicitly labelled contract mirror; it has drift risk because production changes do not automatically alter the inline encoding implementation. Its gate requires a built `privacyidea:test` image via `make build IMAGE=privacyidea IMAGE_TAG=test`.
7. **Release refs coverage and call graph:** test `parse_rebuild_ref` and `parse_dated_identity`, including parsed fields, bare and sequenced dates, malformed values, and rejection of sequence `000`. The shared helper is sourced by `resolve-release-input.sh`, `promote-release.sh`, and twice by `check-pi-version.yml`; `release.yml` invokes the resolver and promoter scripts. Check both feeder source sites and both actual `is_numeric_tag` filters (discovery and reconciliation) so removing either filter fails offline. Cover those paths with deterministic, network-free cases.
