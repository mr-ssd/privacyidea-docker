## Context and scope

The legacy script shares state across cases and suppresses cleanup errors. Give each of the five Bats tests a fresh fixture so a failed setup cannot silently affect the next result. Keep the pinned runner and wiring guard unchanged. Switch the check, Make target and CI step together.

## Decisions

Load source-only `tests/helpers/runtime.bash` through `tests/helpers/load.bash`. Loading defines functions only, so host suites still run without Docker. Keep scenario sequencing and expected outcomes in the suite. Put fixture creation, seeding, row reads and bounded readiness observation in the shared module. Use the existing assertion library.

- `runtime_setup` initializes empty per-test ownership records before checking prerequisites. Use `BATS_TEST_TMPDIR` for scratch files and the existing `require_tool` and `require_image` checks. Unset or empty `IMAGE` selects `privacyidea:test`. Missing tools, unreachable daemon or unavailable selected image fail setup. Never skip, build, pull the application or substitute an image.
- `runtime_volume`, `runtime_network` and `runtime_container` create only requested resources and return their handles to the caller. Record each fresh identifier in the test shell before use, including before container start. Use generated volumes and Docker IDs, never adopt an existing named resource. Create a network only for fixtures needing one. On refusal or uncertain ownership, fail immediately and leave unverified resources alone. Share data only within a case.
- `runtime_wait_ready ID` observes the existing readiness endpoint within a fixed deadline for one start. Fail on premature exit, inspection failure or deadline expiry. Report the scenario, phase, elapsed time and available exit status without dumping logs or fixture values. Missing observations or failed row queries fail the test. Never infer zero from missing output, restart a worker to obtain readiness or rerun a case.
- `runtime_cleanup` runs from teardown after success, partial setup or failure. Remove recorded containers before volumes and networks. Empty records and confirmed absence are harmless here only. Continue through remaining resources on removal errors and fail teardown while retaining the original failure. Never prune or modify shared host state. No prior fixture state needs restoration.

## Evidence and risks

Use one worker for external refusal. Require exactly the unsafe-destination refusal followed by the disabled startup line in the rotation log and unchanged seeded main and external row counts. A dead URI cannot prove preservation. Retain the existing MariaDB fixture unless a serverless fixture demonstrates equivalent evidence. Missing fixture prerequisites fail the case.

For ownership, observe contention and a single rotation on shared data, then a replacement acquiring ownership after the sole holder exits cleanly. For drain, observe active work before stop and completion before successful exit. Cleanup cannot count as either transition.

## Open questions before review

Record the focused ownership probe and its diagnosis before choosing any timing change. Resolve the scheduler spec's multi-worker test obligation explicitly with the maintainer. The single-worker case cannot establish multiplicity.

## Rollback

Revert the suite, helper and loader changes, check, Make and CI invocations, documentation and corresponding spec changes together. Restore the legacy script and verify the wiring guard and restored check. No deployed state changes.
