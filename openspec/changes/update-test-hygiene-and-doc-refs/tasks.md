# Tasks

No `design.md`: this change adds no module or boundary, no external dependency and no data or process model, and `openspec/config.yaml` requires a design only for infrastructure or a runtime version. The change declares `skip_specs: true`, so there are no delta scenarios to map; each task carries the observation or the declared `checks:` entry that is its evidence.

Apply the declared `checks:` in order and record each `name`, command, exit code and result in the pull request; a check that cannot run is reported not run with its exact error. Apply does not edit `proposal.md` or this file; a scope change goes back to Proposal.

## 1. Bounded command terminates the whole process tree

- [x] 1.1 `tests/test-compose-secrets.sh`: make `run_bounded` terminate the process tree it starts, and prove it with a regression case inside the check.
  - Run the command under the bound in its own process group and signal that group on timeout instead of only the top-level PID. Keep the helper's existing properties: no dependency on GNU `timeout`, no new external command or host package, the BSD/macOS fallbacks in the file stay, the timeout is still a wall-clock bound, and the return status stays usable as truthy/falsy by the single call site at `:812` (a signal exit such as 143 is acceptable; no assertion reads the exact value). Move nothing else into the new group, so the rest of the check, its trap and its later cases keep running.
  - Update the helper's comment above `:35` to state what is bounded and that the timeout terminates the process group, replacing the current wording only where it no longer describes the code.
  - Add one regression case, driven by the check itself so pull-request CI runs it: a command that blocks after spawning a child is bounded for a few seconds; assert that `run_bounded` returns non-zero, that the spawned child is no longer alive afterwards (`kill -0` fails), that no descendant of the check remains, and that a later case in the same run still executes and reports. Do not leave a fixed sleep as the only evidence that the child died; poll with a short bound and fail if it is still alive.
  - Verify: `bash tests/test-compose-secrets.sh` exits 0 at the applied head. On a scratch copy, restoring only the old single-PID kill makes the new case fail with the surviving child, and the rest of the check still completes and prints its tally. Observed before this change at `05dbdff`: the old helper returned `rc=137` for `run_bounded 2 sh -c 'sleep 45 & …; sleep 45'` while the spawned child was still alive; the same command under bash job control with a signal to the negative group PID returned `rc=143` with the child gone.

- [x] 1.2 `tests/test-compose-secrets.sh`: make the empty-lock assertion require a successful enumeration, and prove both directions with a deterministic fixture.
  - At `:569`, capture the enumeration and its exit status; fail the assertion when the enumeration fails, and fail it when it reports an entry. A readable lock with no entries still passes. Name the failed enumeration distinctly from "a refused contender wrote inside the empty lock" so the output says which state was observed, and print no secret value.
  - Add the fixture for the failing enumeration: a shim earlier on `PATH` whose `ls` exits non-zero and prints nothing, matching the existing `make`/`mkdir` shims, scoped so the real `ls` is used everywhere else. Do not use a permission mode (`000`) as the denial, because a root run ignores it and would pass vacuously. Keep the existing readable-empty-lock case in the same run and keep it passing.
  - Verify: `bash tests/test-compose-secrets.sh` exits 0, the failed-enumeration case fails when the enumeration status check is removed on a scratch copy, and the readable-empty-lock case still passes in the same run. Observed before this change at `05dbdff`: with an `ls` shim exiting 2 and printing nothing, the captured output is zero bytes and the current `elif [ -n "$(ls -A "$dir/.lock")" ]` takes its pass branch — the same branch a readable empty lock takes.

## 2. Command map citations

- [x] 2.1 `AGENTS.md`: re-derive every `Makefile:<line>` citation against the `Makefile` at the apply head.
  - Resolve each of the eight citations (`:11` default goal, `:14` build, `:15` run, `:16` push, `:17` secrets, `:18` cleanup-secrets, `:21` cleanup, `:22` test) to the line that holds the target or declaration it names, and correct only the ones that do not resolve. At `05dbdff` seven resolve and only the default-goal citation is stale: it says `Makefile:205` while `.DEFAULT_GOAL := help` is at `:226`. Re-check after any rebase; do not apply a constant offset.
  - Do not restructure the file or refresh unrelated content; the ShellCheck severity, dependency-pin and test-description drift recorded in `docs/project-profile.md` is not this change's scope.
  - Verify: for every `Makefile:<line>` citation in `AGENTS.md`, the cited line contains the target or declaration the surrounding sentence names — paste the pairs from `git grep -n 'Makefile:' AGENTS.md` with the resolved line for each.

## 3. Declared evidence

- [x] 3.1 Run every declared `checks:` entry in order at the applied head and record the result.
  - Run, from the repository root and in the declared order, `openspec-validate`, `openspec-validate-archived`, `release-input-tests`, `compose-secrets`, `compose-hardening`, `healthcheck-probe`, `enckey-canary` and `backup-restore`; the `compose-secrets` entry is the one that exercises 1.1 and 1.2, and `openspec-validate` is the one that validates this change folder under `--strict` with `skip_specs`. Report each check's `name`, command, exit code and result in the pull request; report a check that cannot run as not run with its exact error, never as passing.
  - Confirm the evidence proves each defect, not just a green run: the case from 1.1 fails on a scratch copy with only the old single-PID kill, and the case from 1.2 fails with the enumeration status check removed.
  - Verify: the declared list runs in order at the pushed head with every entry reported, and the pull request shows the `compose-secrets` job green on that head.

## Workflow follow-up

- Archive this change in the same pull request after the maintainer accepts at In Review, then re-run `bash tools/openspec/run.sh validate --all --strict` and `bash tools/openspec/run.sh validate --archived` and report both.
