# Tasks

## 1. Pinned tooling and profile

- [ ] 1.1 Install the OpenSpec CLI with the pinned version (`npm install -g @fission-ai/openspec@2.3.0`), record the exact CLI version and the Node ≥ 22.12 requirement in the README section from 4.1, and verify `openspec --version` prints `2.3.0` and `openspec list --json` reports a repository root.
- [ ] 1.2 Run `openspec init --tools claude`, switch to the expanded profile with `openspec config profile` followed by `openspec update`, and commit every generated skill; verify the committed skill directory contains the propose, explore, new, continue, ff, apply, update, sync, archive and verify skills.

## 2. Project configuration

- [ ] 2.1 Write `openspec/config.yaml` with `schema`, `context` (stack, build/run/test commands and deployment notes taken from `README.md` and `AGENTS.md`), `rules` for proposal (user-visible impact and risks), specs (SHALL/MUST and at least one `#### Scenario:` with WHEN/THEN per requirement), design (rollback for infra or runtime changes) and tasks (tests and documentation in the group that owns the work), `operations.archive.guidance` (archive in the same pull request before merge), the ordered `checks:` entries (`openspec-validate` → `openspec validate --all --strict`, `openspec-validate-archived` → `openspec validate --archived`, `release-input-tests` → `bash tests/test-release-input.sh`) and the `post_merge:` entry (`openspec-validate-main` → `openspec validate --all --strict`); verify `openspec validate --all --strict` exits 0 and no `run` value contains a shell metacharacter.
- [ ] 2.2 Confirm each declared `checks` entry runs from the repository root in the declared order, and record its name, command and exit code in the pull request; verify `openspec validate --archived` also exits 0.

## 3. Pull-request validation gate

- [ ] 3.1 Add an `openspec` job to `.github/workflows/ci.yml` that checks out with `persist-credentials: false`, sets up Node ≥ 22.12 with a SHA-pinned `actions/setup-node`, installs the pinned CLI and runs `openspec validate --all --strict --json` then `openspec validate --archived`; verify `actionlint -color` reports no errors for the edited workflow and the job's `permissions` stay `contents: read`.
- [ ] 3.2 Confirm the gate's commands fail on an invalid change: temporarily remove a scenario's THEN step from one delta spec, run `openspec validate --all --strict` and record the non-zero exit, then restore the file and confirm it exits 0 again.

## 4. Documentation

- [ ] 4.1 Add a change-flow section to `README.md` covering the Direct, Standard and Large sizes, the Proposal Review → Apply → Verify → Archive order, the draft-pull-request rule, the pinned CLI install command with its Node requirement and the validation commands; verify every command shown runs as written from a clean checkout.
- [ ] 4.2 Update `AGENTS.md` so its working rules point at the change flow and the pull-request validation gate, and its command list includes the same validation commands; verify each command is named in the form the repository actually runs.

## 5. Integration evidence

- [ ] 5.1 From a clean checkout of the branch, run `openspec validate --all --strict`, `openspec validate --archived` and `bash tests/test-release-input.sh`; record each check's name, command and exit code in the pull request, and quote the file and section that evidence every scenario no check covers.

## Workflow follow-up

- Apply runs on this branch after Proposal Review approval; the draft pull request stays a draft until In Review.
- Archive moves the five delta specs into `openspec/specs/` and the change folder into `openspec/changes/archive/` in the same pull request, then both validation commands are re-run.
- The maintainer merges; the declared `post_merge:` step runs from fetched `origin/main` before the issue is closed.
