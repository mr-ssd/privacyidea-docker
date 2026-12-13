# Proposal

## Why

This repository has no spec layer and no agreed change process: every rule about what the container does lives in code, README tables and CI workflow files, so a behaviour change is reviewed only as a diff. The team's OpenSpec SDD workflow (Direct / Standard / Large, with a Proposal Review and an In Review gate) exists but cannot run here because the repository has no `openspec/` root, no evidence declarations and no validation gate. Bootstrapping it now, mirroring SMIT-9 for `mr-ssd/tg-tunnel-bot`, gives future changes a written contract, the existing behaviour a baseline, and CI a check that the contract stays valid.

## What Changes

- Add `openspec/config.yaml` declaring the workflow schema, the project context (stack, build/run/test commands, deployment notes), per-artifact rules, archive guidance, the ordered `checks:` that provide evidence and the `post_merge:` steps.
- Pin the OpenSpec CLI to an exact 2.x version with a committed `tools/openspec/package.json` and `package-lock.json`, add a committed wrapper that resolves the pinned CLI from that lockfile when it is absent and then runs it, provision it with `npm ci` under Node 22.24.0 locally and in CI, run `openspec init --tools claude`, switch to the expanded profile and commit the generated skills.
- Capture the repository's current behaviour as baseline capability specs — `container-build`, `container-startup`, `container-configuration`, `release-pipeline` — delivered as this change's delta specs so archive creates `openspec/specs/`.
- Introduce the `spec-workflow` capability covering the OpenSpec configuration, the pinned tooling and profile, the pull-request validation gate and the documented change flow.
- Add an `openspec` job to `.github/workflows/ci.yml` that runs `openspec validate --all --strict` and `openspec validate --archived` on every pull request.
- Document the change flow (sizes, Proposal Review → Apply → Verify → Archive, draft-PR rule, commands) in `README.md`, and point agents at it from `AGENTS.md`, including the close-out guidance that the declared commands resolve their own toolchain and need no manual pre-installation.
- No change to the Dockerfile, `rootfs/` scripts, compose files or the release pipeline. No **BREAKING** change.

## Capabilities

### New Capabilities
- `container-build`: how the image is built (digest-pinned base, version resolution, two stages) and what the runtime image guarantees (non-root `nobody`, tini entrypoint, port 8080, `/data/privacyidea` volume).
- `container-startup`: the entrypoint lifecycle — hook order, mount-directory selection, bootstrap-once marker, schema upgrade, TLS selection and the `exec` handoff to gunicorn.
- `container-configuration`: the environment-variable configuration contract — template rendering, `PI_DB_*` URI assembly with single encoding, secret requirements, logging destination and writable data directory.
- `release-pipeline`: pull-request CI gates, tag and channel write rules, the CRITICAL Trivy promotion gate and the daily approved-version reconciliation.
- `spec-workflow`: the OpenSpec project configuration and evidence declarations, the pinned CLI and expanded-profile skills, the pull-request validation gate, and the documented change flow.

### Modified Capabilities
None. There is no existing `openspec/specs/` content, so no requirement is changing.

## Impact

- New: `openspec/config.yaml`, `openspec/specs/<capability>/spec.md` (at archive), the expanded-profile skills under `.claude/skills/`, the committed toolchain pin `tools/openspec/package.json` + `tools/openspec/package-lock.json`, and the committed wrapper `tools/openspec/run.sh`.
- Changed: `.github/workflows/ci.yml` (one new job), `README.md` (change-flow and close-out section), `AGENTS.md` (flow, gate and close-out pointers).
- Tooling: the OpenSpec CLI pinned to `@fission-ai/openspec@2.3.0` with its transitive dependency tree fixed by the committed lockfile, on Node 22.24.0 (the smallest exact version that satisfies the locked toolchain's `>= 22.20.0` engine floor). CI installs it with `npm ci --prefix tools/openspec`; the declared `checks:` and `post_merge:` commands run the committed wrapper, which resolves the same lockfile install when it is absent and reuses it on later runs. That keeps the unattended post-merge command working from a fresh clone with no manual pre-installation, while its only side effect is the git-ignored `tools/openspec/node_modules`; a first run without network fails and is reported as not run.
- Review decision: the new `OpenSpec validation` job is advisory unless the maintainer adds it to the repository's required status checks. Task 3.3 records the outcome; if it stays advisory, the gate reports a failure on the pull request rather than blocking merge.
- Security surface: the change adds the `checks:` and `post_merge:` declarations that decide what runs unattended after a merge, and adds a new tooling dependency (the pinned CLI). It parses no untrusted input, so the Security trigger fires on the declaration and the dependency only.
- DevOps surface: one new job in the pull-request workflow. No Dockerfile, Kubernetes, Ansible or runtime-version change, and no release-workflow change.
- Rollback: this is a config, CI and documentation change. Reverting the merge removes the CI job and the declarations; the committed specs are documentation only and no runtime behaviour depends on them.

## Affected paths

Every path that reads the change process, the evidence rule or the spec layer, with the requirement that covers it or the reason it is excluded.

### Covered
- `openspec/config.yaml` (new) — the root configuration, evidence declarations and archive guidance: `spec-workflow` "Project configuration declares context, rules and evidence".
- `openspec/specs/<capability>/spec.md` (created at archive from the delta specs) — the four baseline capability specs and their requirements.
- `openspec/changes/<change-id>/` and `openspec/changes/archive/` — the change folder, its delta specs and the archive destination: `spec-workflow` "Pull requests validate the change set", plus the `operations.archive.guidance` rule.
- `.github/workflows/ci.yml` — the new `openspec` validation job: `spec-workflow` "Pull requests validate the change set".
- `README.md` — the change-flow section: `spec-workflow` "The change flow is documented".
- `AGENTS.md` — the agent-side pointer to the flow and the evidence commands: `spec-workflow` "The change flow is documented".
- `.claude/skills/openspec-*/SKILL.md` (new, generated and committed) — the expanded-profile skills that read the config and drive each stage: `spec-workflow` "OpenSpec CLI is pinned and its skills committed".
- `tools/openspec/package.json` and `tools/openspec/package-lock.json` (new, committed) — the pinned CLI and its fixed transitive dependency tree, installed by the runner and by the CI job: `spec-workflow` "OpenSpec CLI is pinned and its skills committed".
- `tools/openspec/run.sh` (new, committed) — the wrapper the declared `checks:` and `post_merge:` commands run; it resolves the pinned CLI from the lockfile when absent and reuses it afterwards: `spec-workflow` "Declared commands need no manual pre-installation" and "Post-merge step records how it obtains its toolchain".

### Excluded
- `CLAUDE.md` — Claude-Code-specific guide; it states no change-process or evidence rule today, so the new flow introduces no contradiction, and the flow is documented once, in `README.md` and `AGENTS.md`.
- `docs/project-profile.md` — a dated snapshot of `main` at a fixed commit, not a process document; it is refreshed separately from workflow changes.
- `docs/release-runbook.md` — publication and approval rules are unchanged; `release-pipeline` captures them as baseline behaviour without editing the runbook.
- `Makefile` — no new local target is needed; the validation commands are documented in `README.md` and `AGENTS.md` and run from the repository root.
- `.github/workflows/release.yml`, `.github/workflows/check-pi-version.yml`, `.github/scripts/**` — release behaviour is captured as baseline only; this change edits no release automation.
- `.github/dependabot.yml` — dependency updates; it does not read the change process.
- `Dockerfile`, `rootfs/**`, `docker-compose.yml`, `docker-compose-test.yml`, `structure-tests.yaml`, `run-tests.sh`, `tests/**` — these are the baseline behaviour and the evidence sources the baseline specs describe; this change edits none of them.
- `.opencode/context/project-intelligence/` — referenced by `AGENTS.md` but not tracked in this repository, so there is no path to update here.

## Open question (maintainer decision)

The In Review gate reported that the repository is a fork and that GitHub Actions has never run here, so no CI evidence exists for the pull-request validation job or for the issue's "passes locally and in CI" acceptance criterion. Enabling Actions for the fork is the maintainer's action; making the CI requirement local-evidence-only would be a further re-proposal. This change leaves the approved CI requirement and acceptance wording unchanged and does not attempt either outcome — the decision stays open at the gate.

