# Tasks

## 1. Baseline and shared runtime helpers

- [x] 1.1 Before implementation edits, verify the existing pinned runtime runner with `bash tools/bats/run.sh tests/runtime/compose-hardening.bats` (6/6 passed) and `node tools/openspec/check-wiring.mjs` (20 declared checks, 16 tracked entries, 2 helpers, no temporary exceptions).
- [ ] 1.2 Add `tests/helpers/runtime.bash` with the fail-closed ownership, fixture and cleanup API in `design.md`; use an external one-shot helper probe that first acquires and records a disposable fixture resource, then forces setup failure. Verify cleanup removes that acquired resource, retains the original failure, and preserves a separate disposable resource created outside the helper and therefore unowned by it; explicitly remove the unrelated probe resource after confirming it survived.
- [ ] 1.3 Resolve the selected application image ID once per case and make every application container use that ID with `--pull=never`; verify an absent or disappearing selected image fails closed without pulling or substituting an image. Use only synthetic credentials and fixed event markers; report selected fields only (phase, status, exit code, OOM state, elapsed time), never raw logs or full inspect output.
- [ ] 1.4 Load the source-only runtime helpers from `tests/helpers/load.bash`; verify existing host/render Bats suites still load without Docker and the wiring guard remains green.

## 2. Atomic five-scenario migration and runtime evidence

- [ ] 2.1 As one atomic migration, replace `tests/test-web-audit-rotation.sh` with `tests/runtime/web-audit-rotation.bats`, update the `web-audit-rotation` declared command and `Makefile` runtime target, and update the existing amd64/arm64 CI step to the same Bats entry point. Add a named `docker pull mariadb:10.11` CI step before the web check in both architecture legs. Preserve job/step identity and permissions; verify `node tools/openspec/check-wiring.mjs` passes after the coordinated replacement and `bash tools/bats/run.sh tests/runtime/web-audit-rotation.bats` reports exactly five named cases.
- [ ] 2.2 Verify `sqlite-default-control` reaches the configured low watermark; retain the per-scenario result and row-count assertion from the declared `web-audit-rotation` check.
- [ ] 2.3 Verify `loaded-override` rotates only its configured destination and leaves the main database untouched; retain before/after counts and the named scenario result from the declared check.
- [ ] 2.4 Verify `external-override-refusal` uses one worker, emits exactly the refusal and disabled-start pair, emits no rotation outcome, and leaves seeded external and main row counts unchanged. Keep the MariaDB fixture unless equivalent serverless refusal and row-preservation evidence is demonstrated. Fail closed if its image is unavailable; the suite never pulls it. Record the named scenario result.
- [ ] 2.5 Verify `worker-ownership` observes contention, one lock holder, a single rotation, and takeover after clean exit. The focused legacy probe at `7776e0d` passed in 47.3 s; ownership web readiness was 8 s/7 polls, the original web refusal was at 04:03:25.506Z, and the peer started at 04:03:25.508Z. That timestamp is not the peer refusal timestamp. Require the peer's own ready observation, refusal marker and absence of a peer rotation outcome, with its own timestamp captured. Keep the earlier readiness timeout unexplained and add no retries.
- [ ] 2.6 Verify `drain` starts shutdown while rotation is active, observes completion before successful exit, and releases its lock; retain the named scenario result from the declared check.
- [ ] 2.7 Verify the bounded diagnostics on a forced failure with a dummy marker: only synthetic credentials, fixed event markers and selected state fields are emitted, and the marker is absent from Bats output and saved evidence. Keep this helper verification inside the existing five cases; add no scenario.

## 3. Prerequisites and documentation

- [ ] 3.1 Update `openspec/config.yaml` check notes and context to document Bash, Python 3, curl, tar, gzip, xz, sha256sum, mktemp, mv, ln, readlink, dirname, basename, cat, grep and sed for `tools/bats/run.sh`; note first-use pinned archive fetching, Docker, the built application image, and the selected preloaded MariaDB image. Specify `MARIADB_IMAGE` defaults to `mariadb:10.11`, an explicit override must already exist locally, and the suite does not pull either image. Verify the declared command and notes match CI acquisition.
- [ ] 3.2 Update `AGENTS.md` command blocks, runtime tier prerequisites and test inventory with the same host toolchain, app image, MariaDB preload, `MARIADB_IMAGE` behavior and named five-case command; verify each described command matches the declared check.
- [ ] 3.3 Update `CLAUDE.md` command blocks and suite description with the same prerequisites, MariaDB preload and `MARIADB_IMAGE` behavior; verify the description matches the declared check and CI step.
- [ ] 3.4 Update `README.md` runtime command/table and prerequisites with the same host toolchain, app image and MariaDB image acquisition/override behavior; correct the stale MariaDB attribution at the audit rotation section. Verify both descriptions match the five-case suite.
- [ ] 3.5 Inspect `tools/openspec/check-wiring.mjs` mapping; no guard code change is expected. Verify `node tools/openspec/check-wiring.mjs` passes after task 2.1's atomic path/declaration/CI update.
- [ ] 3.6 Verify the authored `specs/test-harness/spec.md` delta matches the five retained cases and named reporting. Apply must not edit `openspec/specs/`; the authored delta remains the source and archive merges it.

## 4. Integrated evidence

- [ ] 4.1 Run the final declared `web-audit-rotation` check on the built application image with the preloaded selected MariaDB fixture; retain all five named results and scenario evidence.
- [ ] 4.2 Run `node tools/openspec/check-wiring.mjs`, `bash tools/openspec/run.sh validate --all --strict`, and `bash tools/openspec/run.sh validate --archived`; record each command and result on the exact handed-off head.

## Workflow follow-up

- Archive the change after Proposal Review approval and the project's archive requirements are met. The maintainer accepted both the multi-worker coverage withdrawal and diagnostics-only deferral in comment `01a28779-d270-72e5-9c92-2b890187d36a`; neither acceptance remains a blocker to Archive.
