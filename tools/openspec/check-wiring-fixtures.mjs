#!/usr/bin/env node
// Committed mutation fixtures for tools/openspec/check-wiring.mjs.
// Each fixture copies the tracked tree into a private temp directory, applies
// one mutation, and requires the guard to refuse with the expected diagnostic.
import { cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, unlinkSync, writeFileSync, appendFileSync, chmodSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { tmpdir } from "node:os";
import { spawnSync } from "node:child_process";

const guardScript = resolve(process.argv[2] ?? join(import.meta.dirname, "check-wiring.mjs"));
const liveRoot = process.env.CHECK_WIRING_LIVE_ROOT
  ? resolve(process.env.CHECK_WIRING_LIVE_ROOT)
  : resolve(dirname(guardScript), "..", "..");

function cleanGitEnv() {
  const env = { ...process.env };
  for (const key of [
    "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_COMMON_DIR", "GIT_NAMESPACE",
  ]) {
    delete env[key];
  }
  return env;
}

function runGit(cwd, args) {
  const result = spawnSync("git", ["-C", cwd, ...args], { encoding: "utf8", env: cleanGitEnv() });
  if (result.status !== 0) {
    throw new Error(`git ${args.join(" ")} failed in ${cwd}: ${result.stderr}`);
  }
  return result.stdout;
}

function copyTrackedTree(destination) {
  const listing = runGit(liveRoot, ["ls-files", "-z"]);
  for (const path of listing.split("\0")) {
    if (!path) continue;
    const source = join(liveRoot, path);
    const target = join(destination, path);
    mkdirSync(dirname(target), { recursive: true });
    try {
      cpSync(source, target);
    } catch {
      // Deleted tracked files are not copied.
    }
  }
  runGit(destination, ["init", "-q"]);
  runGit(destination, ["add", "-A"]);
}

function stage(cwd) {
  runGit(cwd, ["add", "-A"]);
}

function read(cwd, path) {
  return readFileSync(join(cwd, path), "utf8");
}

function write(cwd, path, text) {
  const target = join(cwd, path);
  mkdirSync(dirname(target), { recursive: true });
  writeFileSync(target, text);
}

function spawnGuard(cwd, script = guardScript) {
  return spawnSync(process.execPath, [script, "--root", cwd], {
    encoding: "utf8",
    env: cleanGitEnv(),
  });
}

function expectRefusal(baseRoot, name, mutate, expectedSubstring, options = {}) {
  const fixture = mkdtempSync(join(tmpdir(), "check-wiring-fixture-"));
  try {
    cpSync(baseRoot, fixture, { recursive: true });
    mutate(fixture);
    stage(fixture);
    const result = spawnGuard(fixture, options.script ?? guardScript);
    if (result.status === 0) {
      throw new Error(`${name}: guard unexpectedly accepted the fixture\n${result.stdout}`);
    }
    const output = `${result.stdout}\n${result.stderr}`;
    if (!output.includes(expectedSubstring)) {
      throw new Error(`${name}: guard refused but output lacks ${JSON.stringify(expectedSubstring)}:\n${output}`);
    }
    return name;
  } finally {
    rmSync(fixture, { recursive: true, force: true });
  }
}

const base = mkdtempSync(join(tmpdir(), "check-wiring-base-"));
const passed = [];
try {
  copyTrackedTree(base);

  const ciText = (root) => read(root, ".github/workflows/ci.yml");
  const writeCi = (root, text) => write(root, ".github/workflows/ci.yml", text);
  const configText = (root) => read(root, "openspec/config.yaml");
  const writeConfig = (root, text) => write(root, "openspec/config.yaml", text);

  passed.push(expectRefusal(base, "orphan test entry point", (root) => {
    write(root, "tests/unit/orphan.bats", "#!/usr/bin/env bats\n@test \"orphan\" { true; }\n");
  }, "orphan test entry point, not wired to any declared check"));

  passed.push(expectRefusal(base, "bats suite outside tests", (root) => {
    write(root, "outside.bats", "#!/usr/bin/env bats\n@test \"outside\" { true; }\n");
  }, "bats suite must live under tests/"));

  passed.push(expectRefusal(base, "bats helper type", (root) => {
    write(root, "tests/helpers/extra.bats", "#!/usr/bin/env bats\n@test \"helper\" { true; }\n");
  }, "tests/helpers may contain only source-only .bash helpers"));

  passed.push(expectRefusal(base, "executable helper", (root) => {
    chmodSync(join(root, "tests/helpers/load.bash"), 0o755);
  }, "helper must not be executable"));

  passed.push(expectRefusal(base, "renamed check path", (root) => {
    writeConfig(root, configText(root).replace(
      "run: bash tools/bats/run.sh tests/unit/release-input.bats",
      "run: bash tools/bats/run.sh tests/unit/renamed.bats",
    ));
  }, "is not tracked"));

  passed.push(expectRefusal(base, "nested source dispatch", (root) => {
    appendFileSync(join(root, "tests/unit/release-input.bats"), "\nsource tests/test-release-refs.sh\n");
  }, "nested dispatch: tests/unit/release-input.bats"));

  passed.push(expectRefusal(base, "nested computed path dispatch", (root) => {
    appendFileSync(join(root, "tests/unit/release-input.bats"), "\nbash \"$PWD/tests/test-release-refs.sh\"\n");
  }, "nested dispatch: tests/unit/release-input.bats"));

  passed.push(expectRefusal(base, "nested runner invocation", (root) => {
    appendFileSync(join(root, "tests/unit/release-promotion.bats"), "\nbash tools/bats/run.sh tests/unit/release-input.bats\n");
  }, "nested dispatch: tests/unit/release-promotion.bats"));

  passed.push(expectRefusal(base, "CI step replaced with echo skipped", (root) => {
    writeCi(root, ciText(root).replace(
      "        run: bash tools/bats/run.sh tests/unit/release-input.bats",
      "        run: echo skipped",
    ));
  }, "declared check 'release-input-tests' has no pull-request CI step running exact command"));

  passed.push(expectRefusal(base, "inert echo path in declaration and CI", (root) => {
    writeConfig(root, configText(root).replace(
      "    run: bash tools/bats/run.sh tests/unit/release-input.bats",
      "    run: echo tests/unit/release-input.bats",
    ));
    writeCi(root, ciText(root).replace(
      "        run: bash tools/bats/run.sh tests/unit/release-input.bats",
      "        run: echo tests/unit/release-input.bats",
    ));
  }, "must be the sole suite argument of 'bash tools/bats/run.sh'"));

  passed.push(expectRefusal(base, "job-level continue-on-error on required gate", (root) => {
    writeCi(root, ciText(root).replace(
      "  release-input:\n    name: Release input validation",
      "  release-input:\n    name: Release input validation\n    continue-on-error: true",
    ));
  }, "sets continue-on-error; required jobs must not suppress failures"));

  passed.push(expectRefusal(base, "step-level continue-on-error on required gate", (root) => {
    writeCi(root, ciText(root).replace(
      "      - name: Test release input resolution\n        run: bash tools/bats/run.sh tests/unit/release-input.bats",
      "      - name: Test release input resolution\n        continue-on-error: true\n        run: bash tools/bats/run.sh tests/unit/release-input.bats",
    ));
  }, "required gate 'release-input-tests' step sets continue-on-error"));

  passed.push(expectRefusal(base, "non-literal continue-on-error expression", (root) => {
    writeCi(root, ciText(root).replace(
      "  release-input:\n    name: Release input validation",
      "  release-input:\n    name: Release input validation\n    continue-on-error: ${{ github.event_name == 'push' }}",
    ));
  }, "sets continue-on-error; required jobs must not suppress failures"));

  passed.push(expectRefusal(base, "non-pull_request workflow trigger", (root) => {
    writeCi(root, ciText(root).replace("on:\n  pull_request:", "on:\n  workflow_dispatch:"));
  }, "must run only on pull_request"));

  passed.push(expectRefusal(base, "filtered pull_request trigger", (root) => {
    writeCi(root, ciText(root).replace(
      "on:\n  pull_request:",
      "on:\n  pull_request:\n    branches: [main]",
    ));
  }, "pull_request trigger must be unfiltered"));

  passed.push(expectRefusal(base, "commented-out CI step", (root) => {
    writeCi(root, ciText(root).replace(
      "      - name: Test release promotion offline\n        run: bash tools/bats/run.sh tests/unit/release-promotion.bats",
      "      # - name: Test release promotion offline\n      #   run: bash tools/bats/run.sh tests/unit/release-promotion.bats",
    ));
  }, "declared check 'release-promotion' has no pull-request CI step running exact command"));

  passed.push(expectRefusal(base, "CI job deleted", (root) => {
    const text = ciText(root);
    const start = text.indexOf("  compose-hardening-cases:");
    const end = text.indexOf("  # The shipped probe", start);
    if (start < 0 || end < 0) throw new Error("fixture could not find compose-hardening-cases job");
    writeCi(root, text.slice(0, start) + text.slice(end));
  }, "expects CI job 'compose-hardening-cases', which is missing"));

  passed.push(expectRefusal(base, "job disabled with if false", (root) => {
    writeCi(root, ciText(root).replace(
      "  release-input:\n    name: Release input validation",
      "  release-input:\n    if: false\n    name: Release input validation",
    ));
  }, "job 'release-input' is disabled"));

  passed.push(expectRefusal(base, "job disabled with expression false", (root) => {
    writeCi(root, ciText(root).replace(
      "  release-input:\n    name: Release input validation",
      "  release-input:\n    if: ${{ false }}\n    name: Release input validation",
    ));
  }, "job 'release-input' is disabled"));

  passed.push(expectRefusal(base, "unknown step condition", (root) => {
    writeCi(root, ciText(root).replace(
      "      - name: Test release input resolution\n        run: bash tools/bats/run.sh tests/unit/release-input.bats",
      "      - name: Test release input resolution\n        if: github.event_name == 'push'\n        run: bash tools/bats/run.sh tests/unit/release-input.bats",
    ));
  }, "unknown or unsupported condition"));

  passed.push(expectRefusal(base, "hardening-image restricted to amd64", (root) => {
    writeCi(root, ciText(root).replace(
      "      - name: Compose hardening image\n        run: bash tools/bats/run.sh tests/runtime/compose-hardening.bats",
      "      - name: Compose hardening image\n        if: matrix.arch == 'amd64'\n        run: bash tools/bats/run.sh tests/runtime/compose-hardening.bats",
    ));
  }, "restricted to amd64"));

  passed.push(expectRefusal(base, "unknown Make target", (root) => {
    writeConfig(root, configText(root).replace("    run: make test-structure", "    run: make test-nonexistent"));
  }, "runs unknown Make target 'test-nonexistent'"));

  passed.push(expectRefusal(base, "linked target refused", (root) => {
    const path = join(root, "tests/unit/release-input.bats");
    unlinkSync(path);
    symlinkSync("release-promotion.bats", path);
  }, "symlink refused"));

  passed.push(expectRefusal(base, "missing arm64 matrix leg", (root) => {
    writeCi(root, ciText(root).replace(
      "          - arch: arm64\n            runner: ubuntu-24.04-arm\n",
      "",
    ));
  }, "required CI matrix leg missing"));

  passed.push(expectRefusal(base, "integration mount broken", (root) => {
    write(root, "docker-compose-test.yml", read(root, "docker-compose-test.yml").replace(
      "      - ./tests/integration-provisioned-api.sh:/tmp/integration-provisioned-api.sh:ro\n",
      "",
    ));
  }, "integration chain: docker-compose-test.yml services.sut must mount exactly"));

  passed.push(expectRefusal(base, "control-character path quoted", (root) => {
    write(root, "tests/unit/bad\nname.bats", "#!/usr/bin/env bats\n@test \"bad path\" { true; }\n");
  }, "\\x0a"));

  // Temporary legacy exception: accepted while the removal condition is absent,
  // refused once the removal-condition file exists.
  {
    const fixture = mkdtempSync(join(tmpdir(), "check-wiring-exception-"));
    try {
      cpSync(base, fixture, { recursive: true });
      write(fixture, "tests/unit/temp-gap.bats", "#!/usr/bin/env bats\n@test \"gap\" { true; }\n");
      const exception = [{
        path: "tests/unit/temp-gap.bats",
        reason: "fixture temporary gap",
        removal_condition: "tests/unit/temp-gap-fixed.marker",
      }];
      const source = read(liveRoot, "tools/openspec/check-wiring.mjs");
      const marker = "const TEMP_LEGACY_EXCEPTIONS = [];";
      if (!source.includes(marker)) throw new Error("fixture could not find TEMP_LEGACY_EXCEPTIONS marker");
      const patched = source.replace(marker, `const TEMP_LEGACY_EXCEPTIONS = ${JSON.stringify(exception)};`);
      write(fixture, "tools/openspec/check-wiring.mjs", patched);
      symlinkSync(join(liveRoot, "tools/openspec/node_modules"), join(fixture, "tools/openspec/node_modules"), "dir");
      stage(fixture);
      const active = spawnGuard(fixture, join(fixture, "tools/openspec/check-wiring.mjs"));
      if (active.status !== 0 || !active.stdout.includes("1 active temporary exception")) {
        throw new Error(`active temporary exception was not accepted:\n${active.stdout}\n${active.stderr}`);
      }
      write(fixture, "tests/unit/temp-gap-fixed.marker", "repair landed\n");
      stage(fixture);
      const expired = spawnGuard(fixture, join(fixture, "tools/openspec/check-wiring.mjs"));
      if (expired.status === 0 || !(expired.stdout + expired.stderr).includes("is expired")) {
        throw new Error(`expired temporary exception was not refused:\n${expired.stdout}\n${expired.stderr}`);
      }
      passed.push("temporary exception active then expired");
    } finally {
      rmSync(fixture, { recursive: true, force: true });
    }
  }

  console.log(`check-wiring fixtures: OK (${passed.length} mutation fixtures refused as required)`);
} catch (error) {
  console.error(`check-wiring fixtures: FAIL: ${error.message}`);
  process.exit(1);
} finally {
  rmSync(base, { recursive: true, force: true });
}
