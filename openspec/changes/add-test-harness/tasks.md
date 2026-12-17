# Tasks

## 1. Pinned harness and wiring guard

- [ ] 1.1 Add `tools/bats/manifest` with the four reviewed upstream project/tag/SHA-256 rows; verify exact row count, digest format and documented source identities with a static manifest check.
- [ ] 1.2 Add `tools/bats/run.sh` to verify cached archives, fetch only absent archives, verify before publishing, extract in a private temporary tree and invoke only the pinned runner; verify fresh, offline-cache, corrupt-cache, symlink, fetch-failure and unpack-failure behavior with the pre-gate probes in 6.1.
- [ ] 1.3 Add `tools/bats/report.py` to validate complete unique JUnit scenarios, preserve runner status, emit local TAP and escaped per-case GitHub summaries/annotations; verify malformed, missing, duplicate, skipped and failed reports plus failure-then-pass output with 6.2.
- [ ] 1.4 Add `tools/openspec/check-wiring.mjs` for structural `checks:`/CI parsing, tracked test inventory and forbidden nested dispatch; exercise orphan, rename, commented step, nested call and integration-mount fixtures, including the documented exception, with `node tools/openspec/check-wiring.mjs`.
- [ ] 1.5 Declare the existing locked `yaml` parser as a direct dependency in `tools/openspec/package.json`; verify the declared version remains pinned and the OpenSpec runner accepts the manifest.
- [ ] 1.6 Update `tools/openspec/package-lock.json` consistently; verify a clean lockfile install and rerun `node tools/openspec/check-wiring.mjs`.
- [ ] 1.7 Exclude `tools/bats/.cache/` in `.gitignore`; verify a populated cache is ignored by `git check-ignore` and cannot enter tracked-file inventory.
- [ ] 1.8 Exclude `tools/bats/.cache/` in `.dockerignore`; verify a populated cache is absent from the Docker build context.

## 2. Shared helpers and declared entry points

- [ ] 2.1 Add `tests/helpers/load.bash` with ordered helper loading, explicit tool/Compose/image prerequisites and owned listener lifecycle; verify missing/malformed tool responses fail with the required diagnostic and owned listeners are reaped using 6.3 and 6.7.
- [ ] 2.2 Add `tests/helpers/compose.bash` with `check_inventory`, `check_render` and `check_health`; verify successful and refused fixtures, ordered checks, scrubbed environment and caller-directory/shell/Git-environment independence using the relevant scenarios in 4.1–4.5.
- [ ] 2.3 Add `Makefile` targets `test`, `test-structure`, `test-unit`, `test-render`, `test-runtime` and `test-integration`; verify serial tier order, failure propagation, default image reference and that `make test-unit` succeeds with an unusable Docker socket using 6.5.
- [ ] 2.4 Update `openspec/config.yaml` checks and context with one literal command per suite/variant, prerequisites, tier mapping, local-only `pi-cron`, and retained `update-ci-test-gates` checks; verify names are unique, commands resolve and no unsupported variant omits its prerequisite.
- [ ] 2.5 Update `.github/workflows/ci.yml` so applicable jobs call the same declared commands, retain job identities/permissions/coverage and cron remains local-only; pin ShellCheck v0.12.0 and `.bats` discovery. Verify actionlint, ShellCheck logged paths, check/step equivalence and no cron PR step using 6.4.

## 3. Unit suites

- [ ] 3.1 Add `tests/unit/release-input.bats`; map every one of the baseline's 32 `assert_case` cases and wiring assertions to named scenarios and explicit status/output assertions, then verify the release-input check reports each scenario.
- [ ] 3.2 Remove `tests/test-release-input.sh` after 3.1 parity; verify the tracked-file guard finds no legacy entry point or dangling CI/check reference.
- [ ] 3.3 Add `tests/unit/release-promotion.bats`; map all six baseline direct check points to named scenarios, including the ledger behavior, and verify the release-promotion check reports each.
- [ ] 3.4 Remove `tests/test-release-promotion.sh` after 3.3 parity; verify no test or declared check still calls the legacy script.
- [ ] 3.5 Add `tests/unit/healthcheck-probe.bats`; map all 12 baseline probe cases and both preflights, verify listener cleanup on pass/failure/interruption with 6.3, and verify every scenario appears in the declared check report.
- [ ] 3.6 Remove `tests/test-healthcheck-probe.sh` after 3.5 parity; verify no test or declared check still calls the legacy script.

## 4. Compose hardening suites

- [ ] 4.1 Add `tests/render/compose-hardening.bats` for the render-only suite; map all 25 success sites and 29 diagnostic branches to named scenarios, preserve exact values and scrubbed-environment behavior, and verify with the real render probe in 6.6.
- [ ] 4.2 Remove `tests/test-compose-hardening.sh` only after render and image parity tasks 4.1 and 4.5; verify no legacy command remains in CI, checks or Make recipes.
- [ ] 4.3 Add `tests/render/compose-hardening-cases.bats`; map all 37 baseline `expect_result`/`expect_env_result` call sites and refusal order to named scenarios, then verify the render check report includes the complete census.
- [ ] 4.4 Remove `tests/test-compose-hardening-cases.sh` after 4.3 parity; verify no legacy invocation remains and the tracked-file guard accepts the replacement.
- [ ] 4.5 Add `tests/runtime/compose-hardening.bats` for the built-image half; preserve render predicates and metadata comparisons, verify refusal for absent image/Compose prerequisites with 6.7, and compare against the baseline image as specified in 6.8.

## 5. Contributor documentation

- [ ] 5.1 Update `AGENTS.md` with the harness convention, helpers, tiers, reporting, exact local commands and current check inventory; verify every documented command matches `openspec/config.yaml` and the ShellCheck severity/version.
- [ ] 5.2 Update `README.md` with `make test`/`make test-structure`, tier prerequisites and how new tests add scenario evidence; verify commands and prerequisites against the declarations.
- [ ] 5.3 Update `CLAUDE.md` with the same contributor test convention and tier/reporting guidance; verify it agrees with `AGENTS.md` and the specs.
- [ ] 5.4 Mark `docs/project-profile.md` as a historical profile pinned to `f3c01c2` (2026-11-26), not current test inventory; verify it no longer presents its old inventory as live guidance.

## 6. Runtime observations and integration evidence

- [ ] 6.1 **Pre-gate probe — harness provisioning:** run the wrapper once with an empty cache and record verified artifacts; rerun with network disabled and the verified cache; then corrupt one cached archive and confirm refusal without replacement. Shortest probe: `bash tools/bats/run.sh tests/unit/release-promotion.bats` for fresh/cache, then repeat offline and with one altered cache byte. **Observed:** none recorded in `design.md` or the current change artifacts.
- [ ] 6.2 **Pre-gate probe — report failure and escaping:** run one temporary Bats file with a failing named case followed by a passing case and GitHub summary variables containing Markdown/workflow metacharacters; verify both cases are reported and annotation data is escaped. Shortest probe: one two-case `.bats` file through `tools/bats/run.sh` with temporary `GITHUB_STEP_SUMMARY` and `GITHUB_ACTIONS=true`. **Observed:** none recorded.
- [ ] 6.3 **Pre-gate probe — cleanup:** force one scenario failure and interrupt one listener-backed scenario; verify only the owned PID is reaped, temporary state is cleaned and cleanup failure makes the run fail. Shortest probe: run the single listener fixture once with an injected assertion failure and once with a bounded interrupt. **Observed:** none recorded.
- [ ] 6.4 **Pre-gate probe — lint discovery:** run the configured ShellCheck action locally or in a disposable workflow probe and capture paths for an extensionless script and every `.bats` file; run actionlint on the workflow. Shortest probe: invoke the exact pinned action inputs against those files. **Observed:** design records that ShellCheck 0.11.0 parsed a minimal `@test` block, and that the action's v0.12.0 binary hash matched the release; actual action discovery of `.bats` and extensionless files remains unobserved.
- [ ] 6.5 **Pre-gate probe — unit without Docker:** run `make test-unit` with an unusable Docker socket and confirm it completes without contacting Docker. Shortest probe: set `DOCKER_HOST=unix:///nonexistent/docker.sock` and run `make test-unit`. **Observed:** none recorded.
- [ ] 6.6 **Pre-gate probe — render semantics:** run the render suite against the real Compose renderer and against the isolated fake-inspect fixtures; verify expected-equivalent results and diagnostic distinctions. Shortest probe: run only `tests/render/compose-hardening.bats`. **Observed:** none recorded.
- [ ] 6.7 **Pre-gate probe — fail-closed prerequisites:** run the targeted suite with Compose unavailable and with the built image absent; verify each refuses before behavior-dependent assertions and reports its required/observed condition. Shortest probe: run the relevant single Bats suite once per missing prerequisite. **Observed:** none recorded.
- [ ] 6.8 **Apply-time observations:** compare built-image metadata to the baseline image and capture the actual PR annotation for a deliberately failing scenario; retain the outputs with the corresponding CI evidence. Shortest probes: invoke `tests/runtime/compose-hardening.bats` against baseline and candidate images, then run the temporary failing case with the PR job's summary environment. **Observed:** none recorded; these are Apply-time checks, not claimed pre-gate evidence.
