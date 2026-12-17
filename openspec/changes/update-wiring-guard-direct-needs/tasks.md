# Tasks

## 1. Guard and contract coverage

- [ ] 1.1 Update `tests/check-release-workflow-wiring.mjs` to assert the seven direct producer edges and add one offline removal fixture per edge; verify with the declared `release-workflow-wiring` check, `node tests/check-release-workflow-wiring.mjs`, that all seven mutations exit nonzero and name the missing dependency. Feasibility evidence already observed: “`node tests/check-release-workflow-wiring.mjs` exited 0” on the current baseline, and the declaration says “Fixtures run offline.”
- [ ] 1.2 Update the `release-pipeline` requirement and scenarios to state the direct dependency refusal contract; verify `bash tools/openspec/run.sh validate --all --strict` accepts the delta and its WHEN/THEN scenarios.

## 2. Declared evidence

- [ ] 2.1 Run the repository's declared `release-workflow-wiring` check (`node tests/check-release-workflow-wiring.mjs`) and strict OpenSpec validation (`bash tools/openspec/run.sh validate --all --strict`); record successful results for the seven offline refusal fixtures and updated contract.
