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

### Covered paths (18)

1. `.github/workflows/ci.yml` — covered by `release-pipeline` / **Pull requests run secret-free CI gates**, **Compose hardening variants run**, and `spec-workflow` / **A changed check has documented prerequisites**; this workflow owns the new job placement and check invocations.
2. `.github/workflows/release.yml` — covered by `release-pipeline` / **Workflow wiring is checked** and **Workflow wiring fails closed**; its dispatch, validation, reserve/promote and numeric-release bindings are guarded.
3. `.github/workflows/check-pi-version.yml` — covered by `release-pipeline` / **Release-ref suite covers callers**; both helper source sites and both numeric-tag filters are asserted.
4. `.github/scripts/release-refs.sh` — covered by `release-pipeline` / **Release-ref suite covers callers**; parser rules and parsed fields receive offline cases.
5. `.github/scripts/resolve-release-input.sh` — covered by `release-pipeline` / **Release-ref suite covers callers** and **Workflow wiring is checked**; its helper use and workflow input path are covered.
6. `.github/scripts/promote-release.sh` — covered by `release-pipeline` / **Release-ref suite covers callers** and **Workflow wiring is checked**; its helper use and reserve/promote environments are covered.
7. `openspec/config.yaml` — covered by `spec-workflow` / **Project configuration declares context, rules and evidence** and **A changed check has documented prerequisites**; declarations and notes describe the new or renamed checks.
8. `tests/test-db-uri-encoding.sh` — covered by `release-pipeline` / **Database URI encoding suite is run**; the named contract mirror runs against the built image.
9. `tests/test-release-input.sh` — covered by `release-pipeline` / **Workflow wiring is checked** and **Workflow wiring fails closed**; its inline text/awk guard and promotion tail-call are removed.
10. `tests/test-release-promotion.sh` — covered by `release-pipeline` / **Release promotion fails**; it runs as an independently attributed offline gate.
11. `tests/test-release-refs.sh` — covered by `release-pipeline` / **Release-ref suite covers callers**; parser and caller behavior is checked offline.
12. `tests/check-release-workflow-wiring.mjs` — covered by `release-pipeline` / **Workflow wiring is checked** and **Workflow wiring fails closed**; structural assertions fail closed on invalid or missing inputs.
13. `tests/test-compose-hardening.sh` — covered by `release-pipeline` / **Compose hardening gates the pull request** and **Compose hardening variants run**; render and built-image variants have separate identities.
14. `tests/test-compose-hardening-cases.sh` — covered by `release-pipeline` / **Compose hardening variants run**; its cases receive an independent declared gate.
15. `README.md` — covered by `spec-workflow` / **Changed declaration readers stay aligned** and **A changed check has documented prerequisites**; its check list and local provisioning instructions are updated.
16. `CLAUDE.md` — covered by `spec-workflow` / **Changed declaration readers stay aligned**; its compose check identity and CI job description are updated.
17. `AGENTS.md` — covered by `spec-workflow` / **Lint severity is documented**; ShellCheck guidance is corrected to the enforced error threshold.
18. `docs/project-profile.md` — covered by `spec-workflow` / **Changed declaration readers stay aligned** and **Lint severity is documented**; its gate table, CI summary and known-drift list are reconciled.

### Explicitly excluded paths (3)

- `openspec/changes/add-test-harness/` (PR #12) — owned by the separate SMIT-119 change; this proposal must land first and the harness branch can rebase against it.
- `tools/openspec/` — excluded by the issue's ownership constraint; use the existing lockfile installation without changing the tooling package.
- `tests/test-pi-cron.sh` — its declared check has no PR CI invocation and is explicitly outside SMIT-127 scope.

## Triage findings

1. **Structural guard ownership and yaml loading:** place the guard in repository test/workflow paths, not `tools/openspec/` or PR #12. The design uses the existing lockfile-resolved `yaml` package from the repository's OpenSpec tooling install, without adding a direct dependency; no harness exception removal is planned here because the triage established none exists on main or PR #12. Reconcile the separate harness proposal during its rebase.
2. **Toolchain prerequisite:** CI and local invocation provision pinned Node 22.24.0 and install from the existing lockfile before running the structural guard. Record this prerequisite on the declared check.
3. **Promotion identity:** use a distinct CI job named `Release promotion` and declared check `release-promotion`; remove the tail call from release-input so failures are attributed independently.
4. **Compose hardening split:** declare `compose-hardening-render` (Compose 2.24+, no image), `compose-hardening-cases` (Compose 2.24+, no image), and `compose-hardening-image` (Compose 2.24+ and built `privacyidea:test`). Rename the existing `compose-hardening` declaration and update all references.
5. **Lint overlap:** this change owns correcting `AGENTS.md` ShellCheck severity, since it lands first. The add-test-harness task should verify the corrected wording rather than repeat the edit. SMIT-121 also touches `AGENTS.md` and `openspec/config.yaml`; preserve its context and AGENTS line-11 edits by integrating this change first and reconciling overlapping config edits during its rebase.
6. **Encoding fidelity:** retain an explicitly labelled contract mirror; it has drift risk because production changes do not automatically alter the inline encoding implementation. Its gate requires a built `privacyidea:test` image via `make build IMAGE=privacyidea IMAGE_TAG=test`.
7. **Release refs coverage and call graph:** test `parse_rebuild_ref` and `parse_dated_identity`, including parsed fields, bare and sequenced dates, malformed values, and rejection of sequence `000`. The shared helper is sourced by `resolve-release-input.sh`, `promote-release.sh`, and twice by `check-pi-version.yml`; `release.yml` invokes the resolver and promoter scripts. Check both feeder source sites and both actual `is_numeric_tag` filters (discovery and reconciliation) so removing either filter fails offline. Cover those paths with deterministic, network-free cases.
