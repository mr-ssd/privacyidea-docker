# Tasks

## 1. Pinned, reproducible toolchain

- [ ] 1.1 Commit `tools/openspec/package.json` (private, dependency `"@fission-ai/openspec": "2.3.0"`) and its generated `tools/openspec/package-lock.json`, and provision the CLI with `npm ci --prefix tools/openspec` on Node 22.12.0 (which satisfies the package's ≥ 22.12 floor); verify `tools/openspec/node_modules/.bin/openspec --version` prints `2.3.0`, and that editing the declared version without regenerating the lockfile makes `npm ci` fail instead of resolving a new tree.
- [ ] 1.2 Run `openspec init --tools claude`, switch to the expanded profile with `openspec config profile` followed by `openspec update`, and commit every generated skill; verify the committed skill directory contains the propose, explore, new, continue, ff, apply, update, sync, archive and verify skills.

## 2. Project configuration

- [ ] 2.1 Write `openspec/config.yaml` with `schema`; `context` whose stack, build/run/test and deployment facts come from `.github/workflows/ci.yml`, `Makefile` and `structure-tests.yaml`, cross-checked against the `docs/project-profile.md` drift list (leave that recorded drift unfixed, as the proposal says), with each fact's source file recorded in the pull request; `rules` for proposal (user-visible impact and risks), specs (SHALL/MUST and at least one `#### Scenario:` with WHEN/THEN per requirement), design (rollback for infra or runtime changes) and tasks (tests and documentation in the group that owns the work); `operations.archive.guidance` (archive in the same pull request before merge); ordered `checks:` entries `openspec-validate` → `tools/openspec/node_modules/.bin/openspec validate --all --strict`, `openspec-validate-archived` → `tools/openspec/node_modules/.bin/openspec validate --archived`, `release-input-tests` → `bash tests/test-release-input.sh`; and the `post_merge:` entry `openspec-validate-main` → `tools/openspec/node_modules/.bin/openspec validate --all --strict`; verify `tools/openspec/node_modules/.bin/openspec validate --all --strict` exits 0, no `run` value contains a shell metacharacter, and the `post_merge` entry is read-only and idempotent.
- [ ] 2.2 After provisioning with `npm ci --prefix tools/openspec`, confirm each declared `checks` entry runs from the repository root in the declared order and record its name, command and exit code in the pull request; verify `tools/openspec/node_modules/.bin/openspec validate --archived` also exits 0.

## 3. Pull-request validation gate

- [ ] 3.1 Add a job to `.github/workflows/ci.yml` with the stable `name: OpenSpec validation`, `runs-on: ubuntu-24.04`, `timeout-minutes: 5`, job `permissions: contents: read`, a SHA-pinned `actions/checkout` with `persist-credentials: false`, a SHA-pinned `actions/setup-node` with an explicit `node-version: '22.12.0'` (no `>=` range), `npm ci --prefix tools/openspec`, then `tools/openspec/node_modules/.bin/openspec validate --all --strict --json` and `tools/openspec/node_modules/.bin/openspec validate --archived`; verify `actionlint -color` reports no errors for the edited workflow and every action in the job is SHA-pinned like its neighbours.
- [ ] 3.2 Confirm the gate's commands fail on an invalid change: temporarily remove a scenario's THEN step from one delta spec, run the job's two validation commands (prefixed as in 3.1) and record the non-zero exit and the reported failure, then restore the file and confirm both exit 0 again.
- [ ] 3.3 Confirm and record whether the `OpenSpec validation` job is a required status check: read the repository ruleset or branch protection required-check list, and if it does not block by default, ask the maintainer to add `OpenSpec validation` to the required checks; record the outcome in the pull request (required, or advisory and reported only) and keep the job `name:` unchanged either way.

## 4. Documentation

- [ ] 4.1 Add a change-flow section to `README.md` covering the Direct, Standard and Large sizes, the Proposal Review → Apply → Verify → Archive order, the draft-pull-request rule, the pinned provisioning command (`npm ci --prefix tools/openspec`, Node 22.12.0, with a CLI upgrade as its own change) and the validation commands; verify every command shown runs as written from a clean checkout.
- [ ] 4.2 Update `AGENTS.md` so its working rules point at the change flow and the pull-request validation gate, and its command list includes the same validation commands; verify each command is named in the form the repository actually runs.

## 5. Integration evidence

- [ ] 5.1 From a clean checkout of the branch, provision with `npm ci --prefix tools/openspec`, then run `tools/openspec/node_modules/.bin/openspec validate --all --strict`, `tools/openspec/node_modules/.bin/openspec validate --archived` and `bash tests/test-release-input.sh`; record each check's name, command and exit code in the pull request, and quote the file and section that evidence every scenario no check covers.

## Workflow follow-up

- Apply runs on this branch after Proposal Review approval; the draft pull request stays a draft until In Review.
- Archive moves the five delta specs into `openspec/specs/` and the change folder into `openspec/changes/archive/` in the same pull request, then both validation commands are re-run.
- The maintainer merges; the declared `post_merge:` step runs from fetched `origin/main` before the issue is closed.
