# Proposal

## Why

SMIT-100's In Review gate accepted three non-blocking hygiene items, and they are still open on `main` (`05dbdff`). Two of them make the declared `compose-secrets` check unable to fail closed: its timeout kills only the top-level process, so a blocked recipe's descendant survives the timeout and outlives fixture cleanup, and its empty-lock assertion accepts a failed directory enumeration as an empty lock, so a listing error that returns no entries reads as "the contender wrote nothing". The third is documentation drift: `AGENTS.md` cites one `Makefile` line that no longer holds the target it names.

Both test defects are in an assertion the repository treats as evidence. A check that cannot distinguish "the invariant held" from "the observation failed" is not evidence, and a check that leaks a process past its own timeout can hang or pollute the CI job that runs it.

## What Changes

- **Bounded command kills its whole process tree.** `run_bounded` in `tests/test-compose-secrets.sh` runs the command it bounds in its own process group and terminates that group on timeout, so a blocked recipe that has spawned a child leaves no descendant running. Keep the existing contract: no dependency on GNU `timeout`, no new external command, the call site still treats the status only as truthy/falsy, and the check still fails when the command blocks.
- **Empty-lock assertion requires enumeration to succeed.** The assertion at `tests/test-compose-secrets.sh:569` fails when the lock cannot be enumerated, and still passes for a readable lock with no entries. The failure fixture must be deterministic on the runner that runs it: a failing enumerator shimmed on `PATH`, not a permission mode that a root run ignores.
- **`AGENTS.md` command map re-derived against the current `Makefile`.** Every `Makefile:<line>` citation in the file is re-checked at the apply head and corrected where it does not resolve. On `05dbdff` seven of the eight resolve and only the default-goal citation is stale (`Makefile:205`; `.DEFAULT_GOAL := help` is at `:226`), so this item is now one line, not eight.
- **No production, requirement or declaration change.** No `Makefile`, compose file, workflow, image or `openspec/config.yaml` edit; the `compose-secrets` declaration keeps its name and command.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

None. The change sets `skip_specs: true`, which is the honest marker here: no requirement's observable contract moves.

- `compose-deployment` states that the declared check exits non-zero on a plaintext secret or a lost `secrets:`/`*_FILE` reference and exits zero when the contract holds, and that a losing lock contender "adds no entry inside the lock". Both remain true and both are enforced more strictly, not differently: the enumeration change only refuses to call an observation a pass when the observation failed.
- `spec-workflow` covers the config's declarations, the pinned CLI, pull-request validation and the documented change flow. It says nothing about a test helper's timeout mechanism or about line-accurate command references, and inventing a requirement for either would bind future `Makefile` edits to a spec gate nobody asked for.

A `spec-workflow` requirement is therefore **not** warranted. It would be padding, and padding is a proportionality defect.

## Impact

**User-visible impact.** None on the image, the compose stack, the secrets or any published artefact: no runtime file changes. For a contributor or reviewer, the `AGENTS.md` command map resolves again, and the compose secret contract check can no longer pass vacuously after a failed listing or leak a descendant process into the `compose-secrets` CI job after its own timeout.

**Changed files.** `tests/test-compose-secrets.sh`, `AGENTS.md`. Nothing under `openspec/specs/`, no `openspec/config.yaml` entry, no workflow file.

**Observed before this proposal** (on `05dbdff`, this runner, bash 5.3.9, GNU coreutils 9.7):

- The current helper, run as `run_bounded 2 sh -c 'sleep 45 & echo $! > ./child.pid; sleep 45'`, returned `rc=137` while the spawned child's PID was still alive (`kill -0` succeeded); the helper killed only the top-level `sh`.
- The same bounded command under bash job control (`set -m`, then a signal to the negative PID of the group) returned `rc=143` and the spawned child was gone. The only call site (`:812`) uses the status as truthy/falsy, so the signal's value is not asserted anywhere.
- With an `ls` shim on `PATH` that exits 2 and prints nothing, the captured output of `ls -A <empty lock>` is zero bytes and the current `elif [ -n "$(ls -A "$dir/.lock")" ]` takes its pass branch; a readable empty lock captures zero bytes as well. The two states are indistinguishable today.
- `Makefile` at `05dbdff` (226 lines): `.DEFAULT_GOAL := help` at `:226`, `build` `:114`, `push` `:117`, `secrets` `:120`, `run` `:183`, `cleanup-secrets` `:197`, `cleanup` `:220`, `test` `:223`.

**Risks.**

- *The group signal could reach the check itself.* Mitigation: the bounded command is the only thing moved into its own group, and the regression case asserts the spawned descendant is gone while the check's own process and later cases still run; the check exiting early or killing itself would fail the case.
- *Portability.* `setsid` is util-linux and absent on macOS, and the file deliberately avoids GNU `timeout` while carrying BSD `stat` fallbacks. Mitigation: the task requires a mechanism that needs no new host command; if the implementer concludes that only a Linux-only primitive works, that is a scope change back to this proposal (document the platform) rather than a silent degradation.
- *A privilege-dependent enumeration fixture.* Mode-based denial is ignored by a root run, the same flaw that removed a permission-dependent fixture in SMIT-100's last round. Mitigation: the fixture fails `ls` deterministically on `PATH`.
- *Line numbers drift again.* Any later `Makefile` or script edit moves the citations, including a rebase of this branch. Mitigation: the citation task re-derives at the apply head against the file it names; the map above is an observation at `05dbdff`, not the expected final value.

**Rollback.** Revert the change commit on the same branch. No secret value, volume, image, compose definition or workflow changes hands, and the previous helper, assertion and citation are restored exactly. There is no migration and no operator step; the reverted check still passes, it is only weaker in the two ways described above.

**Review triggers.** Security: **not fired.** No authentication, authorization or permission surface, no secret value is read, printed or deleted by this change, no untrusted input is parsed, no network access and no new dependency. The `checks:` and `post_merge:` declarations in `openspec/config.yaml` are untouched, and the check keeps its declared name and command; the script only stops accepting a failed observation as a pass. DevOps: **not fired.** No CI/CD workflow file, Dockerfile, Kubernetes, Ansible/IaC, deployment step or runtime-version change; the `compose-secrets` job keeps its command. Repo triggers: `openspec/config.yaml` declares none. No architecture touch: no new module, boundary, external dependency, data model or process model, so no `design.md`.

**Overlap with SMIT-119** (`Professional test harness: bats-core migration and CI gate repair`, todo, sized Large). It replaces this script's ad-hoc harness — three styles, per-file `fail`/`pass`, no shared assertions, no machine-readable output, CI tiering — and its inventory of the script is the same file. This change deliberately stays inside the existing harness: it fixes two defects in the two helpers SMIT-119 inherits and adds no assertion library, no shared helper directory, no bats migration, no reporting format, no `make` test target and no CI job restructuring. SMIT-119 should not need to re-fix these two defects, and nothing here forecloses its layout.

## Affected paths

Every reader of the surface this change edits, and whether it is covered or excluded. This change declares `skip_specs`, so no requirement exists to name: a covered path names the task whose evidence keeps it true, and an excluded path names why it needs no edit.

### Covered

- `tests/test-compose-secrets.sh` — it is the only caller of `run_bounded` (helper `:35`, sole call site `:812`) and the only site of the empty-lock assertion (`:569`); covered by tasks 1.1 and 1.2, whose evidence is the declared `compose-secrets` check exiting zero plus a failing case per defect.
- `AGENTS.md` — the command map (`:11-22`) cites `Makefile` line numbers; covered by task 2.1, whose evidence is a per-citation resolution check at the apply head.
- `.github/workflows/ci.yml` — the `compose-secrets` job (`:89-102`) runs `bash tests/test-compose-secrets.sh` unchanged on `ubuntu-24.04` with `timeout-minutes: 5`. It reads the helper's behaviour, and it is covered without edit: the command is unchanged, and the new group termination is what keeps a blocked case from outliving the job's own bound. Evidence: task 3.1 runs the job's exact command.
- `openspec/config.yaml` — the `checks:` entry `compose-secrets` (name and command) and the `context` sentence describing the check. No entry is added, renamed or edited; coverage is the entry running unchanged, in declared order, under task 3.1.

### Excluded

- `README.md` — it states the check's command and the lock/cleanup contract, but it carries no `Makefile:<line>` citation and does not describe the bounded helper's timeout mechanics; neither the command nor the contract changes.
- `docs/project-profile.md` — a point-in-time profile pinned to `main` at `f3c01c2` (2026-11-26) that says its file references describe that commit; its `Makefile:` ranges therefore belong to that revision. Re-profiling it would rewrite dozens of unrelated citations and is not item 3's scope.
- `CLAUDE.md` — repeats the command list without line citations and states the same lock and cleanup contract, which does not change.
- `Makefile` — read by the citations but not edited by this change; the citations are refreshed to it.
- `openspec/specs/compose-deployment/spec.md` — the requirements on the check and on the lock keep their wording; the assertion change enforces "adds no entry inside the lock" more strictly, and no requirement names a timeout mechanism.
- `openspec/specs/spec-workflow/spec.md` — the config, CLI pin, pull-request validation and documented change flow are untouched; `AGENTS.md` stays the pointer the "Agent reads the project guide" scenario relies on.
- The nine other scripts under `tests/` — `integration-provisioned-api.sh`, `test-backup-restore.sh`, `test-compose-hardening-cases.sh`, `test-compose-hardening.sh`, `test-db-uri-encoding.sh`, `test-enckey-canary.sh`, `test-healthcheck-probe.sh`, `test-release-input.sh`, `test-release-promotion.sh` — none calls `run_bounded`, verified by searching the whole tracked tree for the name (the only hits are `tests/test-compose-secrets.sh` itself and this change's own artifacts), so none reads the helper this change fixes. Each carries its own harness, and unifying them is SMIT-119's scope.

## Triage findings

1. **"Blocking sequencing: the three items are not on `main`" — resolved.** PR #5 merged; `main` is `05dbdff` and carries `run_bounded` (helper `:35`) and the `ls -A` assertion (`:569`). This branch is cut from `origin/main` `05dbdff`, nothing is stacked, and no fix is written against the pre-merge tree.
2. **"Item 3's 'ten lines' is exact — use the resolved map" — resolved, and its premise has moved.** The offset map recorded at `85d1e0e` is superseded by the backup/restore merge: at `05dbdff` seven of the eight `AGENTS.md` citations resolve and only the default-goal citation is stale (`205` → `226`). The issue's "all eight shifted by ten lines" no longer holds. Task 2.1 re-derives every citation at the apply head and asserts resolution rather than a constant offset, which is the evidence form the finding asked for.
3. **"Keep the timeout fix portable, or state that it is Linux-only" — resolved as a task constraint.** Task 1.1 must not add a host dependency and must keep the file's existing portability posture (no GNU `timeout`; BSD fallbacks stay), and its regression case must show a spawned child gone after the timeout while the check still fails the blocked command. The mechanism is the implementer's choice and is named in the Apply report; if only a Linux-only primitive qualifies, the implementer returns a scope change to this proposal instead of degrading the helper silently.
4. **"Item 2's fixture must fail closed for the runner it runs on" — resolved as a task constraint.** Task 1.2 uses a deterministic enumerator failure shimmed on `PATH`, matching the file's existing `make`/`mkdir` shims, and keeps the readable-empty-lock case passing. No mode-permission fixture is used.
5. **"Do not touch `openspec/`" — resolved as superseded by the stage, with the maintainer's Standard decision recorded.** The Standard stage requires this change folder, so this pass commits `openspec/changes/update-test-hygiene-and-doc-refs/` and nothing else under `openspec/`: SMIT-100's archived change is not reopened, no `openspec/specs/` file is edited, and `openspec/config.yaml` is unchanged. For the record, the triage recommendation was **Direct** ("tests for existing behaviour and documentation references only"); the maintainer moved the issue to Proposal and the Coordinator dispatched Standard, and the size of this change is **Standard** at that decision, not by re-derivation of the Direct justification.
