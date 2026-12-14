# Proposal

## Why

The compose secret delivery change merged in [#2](https://github.com/mr-ssd/privacyidea-docker/pull/2) with four defects accepted known and unfixed, and it is archived, so the live `compose-deployment` spec does not state the lock, cleanup or comparison contracts those defects violate. Fixing the code alone would leave the same gap: QA would have no requirement to map the new tests to and nothing would stop the behaviour drifting back. This change restates the four contracts as requirements and fixes the code and the contract check against them.

## What Changes

- Acquire the shared lock with a single indivisible creation instead of a check followed by a staged rename, so a contender either owns the lock or fails and never writes inside the winner's lock; an interrupted acquisition leaves a lock with no nested directory. The refusal names the lock path and its manual removal only, reading nothing inside the lock, and a creation failure with no lock present is reported as a creation error rather than as a held lock.
- Move every generation temporary into one reserved location, `secrets/.make/`, mark that location as make-owned when generation creates it, and make cleanup delete exactly the seven secret files and that marked location, so an operator file whose name shares a prefix with a temporary (`.pi_pepper.operator-backup`, `.lock.operator-notes`) is never deleted. No prefix glob remains, and a directory at the reserved path that does not carry the marker is refused untouched rather than adopted.
- Apply the generation path's directory guard in cleanup before it acquires the lock, so a symlinked or non-directory `secrets/` — and the same name at the reserved location — is refused and neither the link nor its target is touched.
- Compare each rendered secret reference the contract check asserts — a grant's mount target and a `*_FILE` variable's value — exactly inside `jq` instead of after a Bash command substitution, so a value ending in a line feed fails the check.
- Extend `tests/test-compose-secrets.sh` with the regression cases for all four behaviours, and correct the one existing assertion that encodes the old prefix-based cleanup scope.
- Update `README.md`, `AGENTS.md` and `CLAUDE.md` to describe the atomic lock and its path-only refusal, stopping both targets before a manual lock removal, the reserved staging location and its ownership marker, the exact cleanup scope, the symlink refusal, and the rollback and upgrade handling for the temporary-like files the old prefix cleanup deleted.

## Decisions

**Ownership mechanism: a reserved location, `secrets/.make/`, with an ownership marker.** Every temporary the generation path publishes from lives there; when generation creates the location under the lock it writes one marker file, `secrets/.make/owner`, containing `make-owned`, and both paths treat the location as make-owned only when that marker is present with that exact content. A directory at that path without the marker is refused untouched, before any secret file is written or deleted, so a pre-existing operator directory and its contents are neither adopted nor removed, and the reserved name alone is never taken as proof of ownership. Verified naming was rejected because any pattern that accepts a `mktemp` suffix also accepts an operator file that happens to match it, and the reported operator files are exactly that collision. Both paths check the location's type, and its marker, again while holding the lock, before they use or delete it. The cost is one documented marker file inside a location the operator never needs to touch, and one reserved name that must be cleared by hand only if it predates the marker. No staleness, retry or recovery path is added — an interrupted run's lock is still cleared by hand, and marked staging is removed by the next cleanup.

**Interleaving the simultaneous-acquisition test forces: the winner cannot leave acquisition until the loser has tried and refused.** Two contenders run against an empty-but-existing `secrets/`, and `PATH` shims hold (a) any rename of a staged directory onto the lock path until both contenders have arrived and (b) a successful creation of the lock path until the other contender's creation has finished. Holding the winner inside the acquisition makes the two attempts provably overlap without relying on timing: the loser's creation always runs while the winner holds the lock, so exactly one creation can succeed, the loser's refusal happens before the winner records its owner PID, and the winner records no nested entry. Against `80067a2` the staged-rename barrier is reached by both contenders and both renames record a destination holding more than one entry; with the fixed acquisition exactly one creation succeeds and the loser refuses by path. Under `80067a2` the test fails on the nesting evidence; with the fix it passes with one winner, one path-only refusal and no nesting.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `compose-deployment`: adds the lock serialization, cleanup ownership, symlink refusal and exact-reference-comparison contracts as requirements, and extends the documentation requirement to cover the lock, its manual removal and the cleanup scope.

## Impact

**User-visible impact.** `make secrets` and `make cleanup-secrets` still refuse a lock left by an interrupted run, but a simultaneous second run can no longer enter or modify a live lock. `make cleanup-secrets` no longer deletes operator files under `secrets/`; it deletes the seven secret files and its own `secrets/.make/` staging directory. Both targets now refuse a symlinked `secrets/` with the diagnostic generation already used, instead of deleting inside the link target. The compose secret contract check fails on a grant target or `*_FILE` value that carries a trailing line feed. No secret value, compose file, image or published artefact changes.

**Changed files.** `Makefile`, `tests/test-compose-secrets.sh`, `README.md`, `AGENTS.md`, `CLAUDE.md`. No `openspec/config.yaml` change: the `compose-secrets` check is already declared and its command is unchanged.

**Out of scope, with reasons.**

- Automatic staleness testing, lock retry or a recovery directory: the issue asks for fail-closed refusal, and a dead owner's lock is still cleared by hand. Adding recovery would be mechanism the issue did not ask for.
- Deleting operator-provided values at the seven secret names: unchanged behaviour, documented and asserted; this change narrows the scope beyond those names, it does not redefine them.
- Rewriting the archived change or its design: history is a record of what was decided then, and the live requirements now state the contract.
- The failing edge publish after every merge and the absent branch protection (triage F6, F7): repository settings and release automation, untouched here.

**Risks.** The reserved name `secrets/.make` is make-owned only when it carries the marker generation writes: a regular file, a symlink or an unmarked directory at that path is refused by both recipes, and an unmarked directory is left untouched rather than adopted or deleted. The lock is created and then records its owner, so a contender arriving inside that window is refused by path exactly like any other contender and never reads the half-written lock; the cost is that an interruption before the owner records its PID is indistinguishable from a held lock, which is the same manual removal either way. Because the location's type and marker are checked under the lock, an actor that can replace the secret directory between the early check and the use is outside this contract: `secrets/` is a trusted local checkout directory, and `rm -rf` is never pointed at a path that was not checked under the lock. The check's existing cleanup assertion encodes the prefix deletion, so the test file must change in the same commit as the Makefile: with the fixed Makefile alone the current check fails exactly one assertion (`make cleanup-secrets: 3 artifact(s) remain under secrets/`).

**Rollback.** Revert the change commit on the same branch. No secret value, volume, image or compose definition changes hands, `secrets/` is ignored, and the previous `Makefile`, check and documentation are restored exactly; there is no migration. The revert restores prefix-based cleanup, which deletes paths the fixed cleanup preserves, so the operator sequence is documented and verified: stop both targets and let them exit, remove only the staging that carries the marker (`secrets/.make/`), and move or delete any legacy temporary-like file (`secrets/.<id>.*`, `secrets/.lock.*`) deliberately before running the reverted cleanup, because it deletes those by prefix. In the other direction, upgrading leaves old temporary-looking paths that the new cleanup does not own in place, so an operator identifies and removes them after the upgrade; the documentation states both directions.

**Security surface.** The Security trigger fires: the change edits the lifecycle of the secret files — deletion scope in cleanup, symlink following around `secrets/`, and lock acquisition — and it edits the assertions of a declared check. No new dependency, no new command prints a secret value, and the change removes two ways to touch files make does not own.

**DevOps surface.** Not fired: no CI workflow, Dockerfile, compose deployment, Kubernetes, Ansible/IaC, deployment step or runtime version changes. `tests/test-compose-secrets.sh` keeps its existing `compose-secrets` declaration and the check list itself is not edited.

## Affected paths

Every path that reads the rule being changed, with the requirement that covers it or the reason it is excluded.

### Covered

- `Makefile` — the `secrets` and `cleanup-secrets` recipes and the shared `SECRET_LOCK_HELPERS` (both targets, the lock helpers): "Secret generation and cleanup are serialized by one lock", "Cleanup removes only its own temporaries", "Generation and cleanup refuse a symlinked secret location".
- `Makefile` `run` target — `make run` depends on `secrets`, so it inherits generation's refusal before Compose starts; it carries no rule of its own and is covered by the same three requirements.
- `tests/test-compose-secrets.sh` — the declared `compose-secrets` check: "The compose secret contract check compares rendered references exactly" for the two trailing-line-feed cases, and the generation/cleanup cases that evidence the three local-path requirements.
- `.github/workflows/ci.yml` — the `compose-secrets` pull-request job runs that check; unchanged, and named by "The compose secret contract check compares rendered references exactly".
- `README.md` — operator documentation of the generation path, the lock and the cleanup scope: "Production secret delivery and rotation are documented".
- `AGENTS.md` — the commands block, the run paragraph and the repository map describe the same lock and cleanup scope: "Production secret delivery and rotation are documented".
- `CLAUDE.md` — the build-command block and the generated-secret paragraph describe the same lock and cleanup scope: "Production secret delivery and rotation are documented".
- `openspec/specs/compose-deployment/spec.md` — the live spec the delta adds to and modifies from; it is the requirement source, not edited by this change.

### Excluded

- `openspec/changes/archive/2026-12-13-add-compose-secret-delivery/{design,tasks,proposal}.md` — the merged change's record, which names the prefix cleanup and the staged rename; rewriting it would falsify history, and the new requirements supersede those sentences.
- `docs/project-profile.md` — a dated snapshot of `main` at a fixed commit, refreshed from the workflow separately, and it states no lock or cleanup rule.
- `docs/release-runbook.md` — publication routes and approval boundaries; it describes no secret directory, lock or cleanup.
- `openspec/config.yaml` — restates `make cleanup-secrets` as deleting the seven files, which stays true, and declares the unchanged `compose-secrets` check; the change edits no `checks:` or `post_merge:` entry.
- `.gitignore`, `.dockerignore` — ignore the whole `secrets/` directory, so the reserved location needs no new entry.
- `docker-compose.yml`, `example/docker-compose-posgresql.yml` — inputs of the contract check, not the rule; delivery is unchanged.
- `Dockerfile`, `rootfs/**`, `structure-tests.yaml` — the image-side `_FILE` resolver and its built-image contract; the dev lock and cleanup path is outside them.
- `run-tests.sh`, `tests/test-release-input.sh`, `tests/test-enckey-canary.sh` — do not read the lock, the cleanup scope or the secret paths.
- `.agents/skills/**` — vendored skill copies; their "lock" references are package lockfiles, not this rule.

## Triage findings

1. **[High][spec-level] The spec does not state the behaviour being fixed — resolved.** The delta adds four requirements to `compose-deployment` (lock serialization, cleanup ownership, symlink refusal, exact reference comparison) with scenarios, and extends the documentation requirement. The archived design is cited as the history of the merged change, not as the contract.
2. **[High][code-level] `Makefile:162-164` deletes operator files with overlapping prefixes — resolved.** All generation temporaries move to the reserved location `secrets/.make/`, cleanup deletes the seven named files plus that location and no glob remains, and the check asserts that `.pi_pepper.operator-backup`, `.lock.operator-notes`, `.make-notes` and `operator-notes` survive cleanup. Observed after the fix (quoted in task 1.2).
3. **[High][code-level] `Makefile:154-159` follows a symlinked `secrets/` — resolved.** One shared guard refuses a symlinked or non-directory `secrets/` in both targets before the lock is taken, and the same guard covers the reserved location; the check asserts the diagnostic, the intact link and the unchanged target for both targets. Observed after the fix (quoted in task 1.2).
4. **[High][code-level] `Makefile:41-60` acquisition is not atomic — resolved.** The lock directory is created by one `mkdir`, so creation either succeeds or fails because a contender owns it; the staged rename and its `.lock.XXXXXX` staging are removed, a losing contender writes nothing, and an interrupted acquisition leaves no nested directory. Observed after the fix (quoted in task 1.1 and 1.2).
5. **[Medium][code-level] `tests/test-compose-secrets.sh:172-180` accepts a target ending in a line feed — resolved.** The grant-target comparison and the `*_FILE` value comparison move into `jq` exact comparisons, and two diagnostics cases assert that a value ending in a line feed is reported. Observed: the current check exits 0 with a target ending in a line feed; the exact comparison reports it (quoted in task 1.2).
6. **[Medium] Every merge to `main` fires the edge publish, which currently fails — out of scope.** The cause is a GHCR package permission on the repository, and no file in this change touches release automation or credentials. Recorded as a standing risk for the separate DevOps issue the triage recommended; it does not block this fix.
7. **[Low] Nothing enforces green CI on `main` — out of scope.** Branch protection and rulesets are repository settings the maintainer owns, and no source change can supply them. The Apply and Verify evidence stands in until the maintainer decides otherwise.
8. **[Medium][spec-level] The simultaneous-acquisition test is a runtime observation — resolved.** Observed before this gate against `80067a2` and against the fixed prototype: the staged-rename barrier is reached by both contenders and both renames record a destination holding more than one entry before the contender exits, while the fixed acquisition reaches a simultaneous creation barrier from both contenders, exactly one creation succeeds, one contender refuses naming the removal, and no rename onto the lock path is attempted. The observation is quoted in task 1.2.

## Feasibility observations (before the gate)

The four defects and the fixed behaviour were observed on this runner at `80067a2` and against a scratch prototype of the fixed `Makefile`, never in the checkout.

- Prefix cleanup, `80067a2`: with `secrets/` holding `.pi_pepper.operator-backup`, `.lock.operator-notes` and `operator-notes`, `make cleanup-secrets` exits 0 and leaves only `operator-notes`. Fixed: the same files, plus `.make-notes`, survive; the seven secret files and the marked `secrets/.make` are removed.
- Symlinked `secrets/`, `80067a2`: `cleanup-secrets` exits 0 and deletes `pi_pepper` and `pi_db_password` inside the link target; the link remains. Fixed: both targets exit 2 with `[ERROR] secrets exists and is not a directory. Refusing to change any file.`, and the target and link are unchanged.
- Trailing line feed, `80067a2`: with `target: "/run/secrets/pg_admin_password\n"` in the example compose file, `bash tests/test-compose-secrets.sh` reports `compose secret contract holds (112 assertions)` and exits 0. The exact `jq` comparison reports the same render.
- Simultaneous acquisition, `80067a2`: two contenders on an empty `secrets/` with the rename barrier — `mv_staged_rename=2 nested_evidence=2 winners=1 refusals=1 refusals_naming_removal=1`, and the loser exits after reading `another run holds secrets/.lock (pid <winner>)`. Fixed prototype: `mkdir_simultaneous=2 nested_evidence=0 winners=1 refusals=1 refusals_naming_removal=1`, the losing creation fails `File exists`, the loser refuses by path, and the staged-rename barrier is never reached.
