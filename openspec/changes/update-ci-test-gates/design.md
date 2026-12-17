## Context

The current PR workflow mixes checks with different failure ownership, omits declared coverage, and has string-based workflow assertions. CI pins Node 22.24.0, but the release-input job currently does not provision Node.

## Goals / Non-Goals

**Goals:** give each suite and variant an explicit declaration, runnable prerequisite, and CI attribution; verify release-ref parsing and workflow wiring structurally.

**Non-Goals:** modify PR #12, change `tools/openspec/`, add a direct yaml dependency, or remove harness exceptions that are not present on the baseline.

## Decisions

Keep the wiring guard in the test/workflow area and load `yaml` using the repository's existing lockfile installation, with Node 22.24.0 provisioned in the job. Give promotion a separate job/check. Split compose hardening into render, cases, and image check identities. Keep URI encoding as an explicitly labelled contract mirror, accepting and documenting drift risk. Cover three release-ref callers through direct cases plus workflow source/wiring assertions.

## Risks / Trade-offs

A contract mirror can diverge from production encoding. Structural tests depend on the pinned YAML package installation and Node runtime. CI job names and check names change, requiring maintainers to update any external references. Rollback: revert this change's CI, declaration, test and documentation edits together; no runtime or infrastructure state is migrated.
