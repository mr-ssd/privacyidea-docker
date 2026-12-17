# Tasks

## 1. Release test coverage

- [x] 1.1 Label the database URI suite as a contract mirror, keep its behavior cases, add `database-uri-encoding` with `bash tests/test-db-uri-encoding.sh` and built-image notes, and run it after image build in each architecture job; verify the test passes against `privacyidea:test`.
- [x] 1.2 Remove the promotion tail call from release-input, add `release-promotion` running `bash tests/test-release-promotion.sh` and a dedicated Release promotion job; verify the stubbed suite passes offline and its failure is separately attributed.
- [x] 1.3 Add `release-refs-tests` with `bash tests/test-release-refs.sh` and offline prerequisites; cover `parse_rebuild_ref` and `parse_dated_identity` parsed fields, bare and sequenced dates, malformed inputs, wrong prefixes and rejection of `000`; verify both helper source sites and `is_numeric_tag` filtering at both feeder sites fail when removed, plus resolver/promoter helper use through `release.yml`.

## 2. Workflow wiring and CI declarations

- [x] 2.1 Replace text/awk wiring checks with `tests/check-release-workflow-wiring.mjs`; structurally assert dispatch defaults/options, validation input bindings, route/identity/requirements-ref propagation, each reserve/promote invocation's own environment, direct producer dependencies, and the numeric-only release condition. Mutation cases SHALL prove nonzero exit for unreadable, invalid or ambiguous YAML, absent parser, moved bindings and removed conditions, direct producer dependencies, feeder sources, and feeder filters, operating only on fixture YAML without executing workflows.
- [x] 2.2 Add `release-workflow-wiring` (`node tests/check-release-workflow-wiring.mjs`) with Node 22.24.0 and lockfile-install notes; run it after `actions/setup-node` and `npm ci --engine-strict --prefix tools/openspec` in the existing OpenSpec CI job, raise that job timeout from 5 to 15 minutes, and document `node 22.24.0` plus `npm ci --engine-strict --prefix tools/openspec` for local clean-checkout runs; verify the guard passes after that prerequisite.
- [x] 2.3 Split compose gates into `compose-hardening-render`, `compose-hardening-cases`, and `compose-hardening-image`; keep render and cases in separate no-image jobs and run image variant after build in architecture jobs; verify each variant and its Compose 2.24+, Git, jq, Python 3 and built-image prerequisites. Align suite headers with the declared checks and jobs.
- [x] 2.4 Update `openspec/config.yaml` and CI for `database-uri-encoding` (run after build in each architecture job), `release-refs-tests` (dedicated offline job), and `release-promotion` (dedicated job); verify declaration names are unique and commands/prerequisite notes match placement.
- [x] 2.5 Compare the resulting PR CI gates with the baseline in `openspec/specs/release-pipeline/spec.md`; verify Hadolint/ShellCheck error thresholds, SARIF and fork restrictions, actionlint, amd64/arm64 build/structure/integration/installed-version coverage, and render-only secret-file prohibition remain represented, while new identities cover only the named suites and leave `pi-cron` outside this change.

## 3. Reader guidance and integration

- [x] 3.1 Correct `AGENTS.md` ShellCheck wording and update `docs/project-profile.md` tracked-gate table, CI summary, and known-drift list (including removing the corrected ShellCheck drift); verify these reflect severity error and the new release-input/promotion split and database URI CI coverage.
- [x] 3.2 Update `README.md` declared-check count/list and `CLAUDE.md` compose identity and CI-job split; update all relevant `docs/project-profile.md` entries for release promotion, database URI and release-refs gates; verify no old check identity or obsolete “manual/not in CI” claim remains in those readers.
- [x] 3.3 Run `bash tools/openspec/run.sh validate --all --strict` and the affected declared checks; verify every new declaration's command and notes match the CI placement and record results on the reviewed change.
