## Context

The current PR workflow combines release input and promotion attribution, lacks CI coverage for the database URI and release-ref suites, and uses text/indentation matching for workflow wiring. Node 22.24.0 and `npm ci --engine-strict --prefix tools/openspec` already run in the `openspec` job; the `release-input` job does not install Node.

## Goals / Non-Goals

**Goals:** preserve current PR gate coverage while adding independently declared suites and fail-closed structural checks for workflow wiring and release references.

**Non-Goals:** modify PR #12 or `tools/openspec/`, add a direct YAML dependency, audit prerequisites for unrelated existing checks such as `pi-cron`, or change release runtime behavior.

## Decisions

- Put `tests/check-release-workflow-wiring.mjs` in the test suite. Its declared check is `release-workflow-wiring`, run `node tests/check-release-workflow-wiring.mjs`, with notes requiring Node 22.24.0 and `npm ci --engine-strict --prefix tools/openspec`. Run it as a step in the existing `openspec` CI job after the pinned setup and lockfile install; raise that job's timeout from 5 to 15 minutes so install, wiring checks and validation have room to complete. Document the same Node and npm prerequisite for local runs in README. Load `yaml` through `createRequire` rooted at `tools/openspec/package.json`, resolving the locked package under `tools/openspec/node_modules` without declaring a new direct dependency.
- Keep release-input validation in its own job; add `release-promotion` (`bash tests/test-release-promotion.sh`) with stubbed docker/git and no network, in a dedicated Release promotion job. Add `release-refs-tests` (`bash tests/test-release-refs.sh`) with no external service prerequisite, in a dedicated offline release-refs job.
- Declare `database-uri-encoding` (`bash tests/test-db-uri-encoding.sh`) with notes requiring `make build IMAGE=privacyidea IMAGE_TAG=test`; invoke it in each existing architecture test job after its image build.
- Give compose render and cases separate CI jobs and check entries: `compose-hardening-render` runs `bash tests/test-compose-hardening.sh --no-image`, and `compose-hardening-cases` runs `bash tests/test-compose-hardening-cases.sh`; both note Compose 2.24+ and no image. `compose-hardening-image` runs `bash tests/test-compose-hardening.sh` in the architecture image-test jobs after build, with Compose 2.24+ and built-image notes.
- Extend the structural assertions to cover the current protections in release.yml, check-pi-version.yml and helper call sites. Parse YAML as data only; reject missing parser, unreadable/invalid/ambiguous YAML and missing direct producer dependencies, removed feeder source lines or filters, and absent or moved required bindings or conditions with nonzero exit. Mutation cases operate on temporary fixture text and never execute workflow content.
- Preserve the URI suite as a labelled contract mirror; production encoder changes can drift from this duplicated expectation.

## Risks / Trade-offs

CI job and declared check names change, requiring updates to contributor guidance and the PR #12 rebase. The URI mirror can drift, and the structural guard depends on the pinned Node/YAML toolchain. Rollback is a revert of this change's spec, test, declaration, CI and documentation edits together; no runtime or infrastructure state is migrated.
