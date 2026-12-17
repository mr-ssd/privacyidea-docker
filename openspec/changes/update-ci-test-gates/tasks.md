# Tasks

## 1. Release test ownership

- [ ] 1.1 Label the database URI test as a contract mirror, retain behavior cases, and verify it passes against `privacyidea:test`; declare its built-image prerequisite.
- [ ] 1.2 Remove the promotion tail call from release-input and add a standalone promotion CI job/check; verify failures are attributed to Release promotion and its stubbed suite passes offline.
- [ ] 1.3 Add offline release-ref parser cases for tag, branch, and version rules and caller wiring for all three workflows; verify `bash tests/test-release-refs.sh` passes.

## 2. Workflow wiring and CI declarations

- [ ] 2.1 Replace text/awk workflow checks with structural YAML assertions using the existing locked yaml package; verify mutations to required job/script relationships fail the guard.
- [ ] 2.2 Provision Node 22.24.0 and locked OpenSpec tool dependencies in CI and local instructions for the structural guard; verify the declared check runs from a clean checkout.
- [ ] 2.3 Split compose hardening declarations and CI into render, cases, and image variants with Compose 2.24+ and image prerequisites; verify each variant independently.
- [ ] 2.4 Add declarations and CI steps for database URI and release-ref tests; verify all new names are unique and commands work as declared.

## 3. Reader guidance and integration

- [ ] 3.1 Correct `AGENTS.md` ShellCheck wording and align project profile guidance; verify both state severity error.
- [ ] 3.2 Update every changed check/job reference in repository guidance and verify no stale `compose-hardening` identity remains.
- [ ] 3.3 Run `bash tools/openspec/run.sh validate --all --strict` and each affected declared check; record results on the reviewed change.
