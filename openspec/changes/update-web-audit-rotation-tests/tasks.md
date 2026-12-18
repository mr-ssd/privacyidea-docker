# Tasks

## 1. Baseline and fixture helpers

- [x] 1.1 Verify the existing pinned runtime runner before implementation with `bash tools/bats/run.sh tests/runtime/compose-hardening.bats` (6/6 scenarios passed); verify `node tools/openspec/check-wiring.mjs` (20 declared checks, 16 tracked entries, 2 helpers, 0 temporary exceptions).
- [ ] 1.2 Add `tests/helpers/runtime.bash` with the fail-closed ownership and cleanup API in `design.md`; verify setup failure with an unavailable selected image returns nonzero, preserves the setup diagnostic, and leaves no prefixed container, volume, or network, while teardown after partial setup removes only recorded resources and retains the original failure.
- [ ] 1.3 Load the source-only runtime helpers from `tests/helpers/load.bash`; verify existing host/render Bats suites still load without requiring Docker and `test-wiring` remains green.

## 2. Five web audit scenarios

- [ ] 2.1 Create `tests/runtime/web-audit-rotation.bats` with exactly the five specified scenarios and per-test isolated fixtures; verify `bash tools/bats/run.sh tests/runtime/web-audit-rotation.bats` reports all five named cases individually against the prebuilt `privacyidea:test` image.
- [ ] 2.2 Verify `sqlite-default-control` reaches the configured low watermark; capture the named scenario result and row-count assertion from the declared `web-audit-rotation` check.
- [ ] 2.3 Verify `loaded-override` rotates only the configured destination and leaves the main database unchanged; capture both counts and the named scenario result from the declared check.
- [ ] 2.4 Verify `external-override-refusal` reports the expected refusal pair and no rotation outcome, with seeded external and main row counts unchanged before and after. Retain the MariaDB fixture unless an alternative demonstrates equivalent database refusal and row-preservation evidence; record the named scenario result from the declared check.
- [ ] 2.5 Verify `worker-ownership` observes one lock holder, refusal by the peer, one rotation, and takeover after the holder's clean exit. The focused legacy probe at `7776e0d` passed (47.3 s): ownership web ready in 8 s/7 polls, peer refusal at 04:03:25.506Z, rotation at 04:03:32.889Z, takeover after SIGTERM, clean stop/cleanup. The prior readiness timeout was not reproduced and remains unexplained. Preserve the bounded readiness wait and diagnostics on expiry; diagnose any reproduced failure from captured evidence and do not add retries. Record the named scenario result from the declared check.
- [ ] 2.6 Verify `drain` starts shutdown while rotation is active, observes completion before successful exit, and releases its lock; record the named scenario result from the declared check.
- [ ] 2.7 Remove `tests/test-web-audit-rotation.sh` and only fixtures/helpers made unused by the five cases; verify no suite-specific dead helper remains and `test-wiring` accepts the replacement entry point.

## 3. Check and documentation wiring

- [ ] 3.1 Update the `Makefile` runtime target to invoke the Bats suite; verify the target invokes the same suite entry point as the declared check.
- [ ] 3.2 Update the `web-audit-rotation` declaration and context in `openspec/config.yaml`; retain the check name and document built-image prerequisites. Verify `bash tools/openspec/run.sh validate --all --strict` and `bash tools/openspec/run.sh validate --archived`.
- [ ] 3.3 Update the existing amd64 and arm64 web audit step in `.github/workflows/ci.yml` to the same Bats entry point without changing job/step identity or permissions; verify `test-wiring` maps both architecture legs and the declared check to that entry point.
- [ ] 3.4 Inspect `tools/openspec/check-wiring.mjs` against the replacement path and existing Bats wrapper mapping; change it only if required. Verify `node tools/openspec/check-wiring.mjs` passes with the final tracked entry set.
- [ ] 3.5 Update `AGENTS.md` runtime command, scenario summary, and test inventory; verify the described command and five-case scope match the declared check and suite.
- [ ] 3.6 Update `CLAUDE.md` runtime command, scenario summary, and prerequisites; verify the description matches the declared check and suite.
- [ ] 3.7 Update `README.md` runtime-tier description and remove the stale MariaDB refusal attribution; verify the tier command and coverage description match the declared check and suite.
- [ ] 3.8 Update `openspec/specs/test-harness/spec.md` to reflect the retained web audit scenario contract; verify the delta with `bash tools/openspec/run.sh validate update-web-audit-rotation-tests --strict --json`.

## 4. Integrated evidence

- [ ] 4.1 Run the final declared `web-audit-rotation` check against the built image and confirm all five named scenarios pass; preserve its per-scenario output as the acceptance evidence.
- [ ] 4.2 Run the final wiring guard, `node tools/openspec/check-wiring.mjs`, and strict OpenSpec validation, `bash tools/openspec/run.sh validate --all --strict`; record results on the exact handed-off head. Run the declared archived validation, `bash tools/openspec/run.sh validate --archived`, as well.
