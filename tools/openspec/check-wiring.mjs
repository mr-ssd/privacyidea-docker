#!/usr/bin/env node
// Structural wiring guard for this repository's declared `checks:` and CI.
//
// Verifies declared checks against the committed Makefile, openspec/config.yaml
// and .github/workflows/ci.yml; inventories tracked test entry points and
// helpers with git ls-files -s -z; validates the Compose integration exception
// structurally; forbids nested suite dispatch; resolves Make targets; and
// enforces explicit temporary legacy exceptions with a removal condition.
//
// Known limit (recorded follow-up for the maintainer): Make recipe bodies and
// tier membership are not structurally validated. The CI-step/target checks
// and `make test` in CI cover most of the risk.
import { readFileSync, lstatSync, existsSync } from "node:fs";
import { join, relative, resolve, posix } from "node:path";
import { spawnSync } from "node:child_process";
import { parseDocument } from "yaml";

const DEFAULT_ROOT = join(import.meta.dirname, "..", "..");
let REPO_ROOT = DEFAULT_ROOT;
let fixturesEnabled = true;
const argv = process.argv.slice(2);
for (let i = 0; i < argv.length; i += 1) {
  if (argv[i] === "--root" && argv[i + 1]) {
    REPO_ROOT = resolve(argv[i + 1]);
    fixturesEnabled = false;
    i += 1;
  }
}

// Explicit temporary legacy exceptions. Each entry is
// { path, reason, removal_condition } where removal_condition is a repo-relative
// file that, once tracked, means the repair landed and the exception expired.
// The list is empty since SMIT-127 merged; fixtures exercise the refuse paths.
const TEMP_LEGACY_EXCEPTIONS = [];

const problems = [];

function quoteControlChars(value) {
  return [...value]
    .map((ch) => {
      const code = ch.codePointAt(0);
      if (code < 0x20 || code === 0x7f) {
        return `\\x${code.toString(16).padStart(2, "0")}`;
      }
      return ch;
    })
    .join("");
}

function rel(path) {
  return quoteControlChars(relative(REPO_ROOT, path));
}

function relPath(path) {
  return quoteControlChars(path);
}

function abs(path) {
  return join(REPO_ROOT, path);
}

function cleanGitEnv() {
  const env = { ...process.env };
  for (const key of [
    "GIT_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_COMMON_DIR",
    "GIT_NAMESPACE",
  ]) {
    delete env[key];
  }
  return env;
}

function readYamlDocument(path, label) {
  let text;
  try {
    text = readFileSync(path, "utf8");
  } catch {
    problems.push(`${label}: unreadable file: ${rel(path)}`);
    return null;
  }
  const doc = parseDocument(text, { strict: true, uniqueKeys: true, stringKeys: true });
  if (doc.errors.length > 0 || doc.warnings.length > 0) {
    for (const err of [...doc.errors, ...doc.warnings]) {
      problems.push(`${label}: invalid or ambiguous YAML in ${rel(path)}: ${quoteControlChars(String(err.message))}`);
    }
    return null;
  }
  try {
    return doc.toJS({ maxAliasCount: 0 });
  } catch (err) {
    problems.push(`${label}: YAML conversion failed in ${rel(path)}: ${quoteControlChars(String(err.message))}`);
    return null;
  }
}

function isSymlink(path) {
  try {
    return lstatSync(path).isSymbolicLink();
  } catch {
    return false;
  }
}

// --- 1. Tracked inventory via git ls-files -s -z ----------------------------

const tracked = new Map();
const trackedPaths = [];
const git = spawnSync("git", ["-C", REPO_ROOT, "ls-files", "-s", "-z"], {
  encoding: "utf8",
  env: cleanGitEnv(),
  maxBuffer: 64 * 1024 * 1024,
});
if (git.error || git.status !== 0) {
  const detail = git.error ? git.error.message : (git.stderr || "").trim();
  problems.push(`git ls-files failed; cannot inventory tracked test files: ${quoteControlChars(detail)}`);
} else {
  for (const record of git.stdout.split("\0")) {
    if (!record) continue;
    const m = /^([0-9]+) ([0-9a-f]+) ([0-9]+)\t(.*)$/s.exec(record);
    if (!m) {
      problems.push(`malformed git ls-files record: ${quoteControlChars(record)}`);
      continue;
    }
    const [, mode, , , path] = m;
    tracked.set(path, { mode });
    trackedPaths.push(path);
  }
}

function verifyTrackedRegular(path, label) {
  const full = abs(path);
  const info = tracked.get(path);
  if (!info) {
    problems.push(`${label}: path is not tracked: ${relPath(path)}`);
    return false;
  }
  if (info.mode === "120000" || isSymlink(full)) {
    problems.push(`${label}: symlink refused: ${relPath(path)}`);
    return false;
  }
  if (info.mode !== "100644" && info.mode !== "100755") {
    problems.push(`${label}: tracked mode ${info.mode} is not a regular file: ${relPath(path)}`);
    return false;
  }
  if (!existsSync(full)) {
    problems.push(`${label}: tracked file is missing from the worktree: ${relPath(path)}`);
    return false;
  }
  let st;
  try {
    st = lstatSync(full);
  } catch {
    problems.push(`${label}: cannot stat file: ${relPath(path)}`);
    return false;
  }
  if (!st.isFile()) {
    problems.push(`${label}: not a regular file: ${relPath(path)}`);
    return false;
  }
  return true;
}

// --- 2. Temporary legacy exceptions -----------------------------------------

const activeExceptions = new Map();
if (!Array.isArray(TEMP_LEGACY_EXCEPTIONS)) {
  problems.push("temporary legacy exceptions must be a list");
} else {
  for (const entry of TEMP_LEGACY_EXCEPTIONS) {
    if (
      typeof entry !== "object" ||
      entry === null ||
      typeof entry.path !== "string" ||
      entry.path.trim() === "" ||
      typeof entry.reason !== "string" ||
      entry.reason.trim() === "" ||
      typeof entry.removal_condition !== "string" ||
      entry.removal_condition.trim() === "" ||
      entry.removal_condition.startsWith("/") ||
      entry.removal_condition.split("/").includes("..")
    ) {
      problems.push(`malformed temporary legacy exception: ${JSON.stringify(entry)}`);
      continue;
    }
    if (activeExceptions.has(entry.path)) {
      problems.push(`duplicate temporary legacy exception for '${relPath(entry.path)}'`);
      continue;
    }
    if (tracked.has(entry.removal_condition) || existsSync(abs(entry.removal_condition))) {
      problems.push(
        `temporary legacy exception for '${relPath(entry.path)}' is expired: ` +
          `removal condition '${relPath(entry.removal_condition)}' exists; remove the exception`,
      );
      continue;
    }
    activeExceptions.set(entry.path, entry);
  }
}

// --- 3. Declared checks and Makefile resolution ------------------------------

const config = readYamlDocument(abs("openspec/config.yaml"), "openspec/config.yaml");
const checks = Array.isArray(config?.checks) ? config.checks : [];
if (checks.length === 0) {
  problems.push("openspec/config.yaml declares no checks: entries");
}

const makeText = (() => {
  try {
    return readFileSync(abs("Makefile"), "utf8");
  } catch {
    problems.push("Makefile: unreadable");
    return "";
  }
})();

function collectMakeTargets(text) {
  const lines = text.split("\n");
  const targets = new Set();
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    if (/^\s/.test(line) || line.startsWith(".")) continue;
    const m = /^([A-Za-z0-9_.-]+(?:\s+[A-Za-z0-9_.-]+)*)\s*:(?!=)/.exec(line);
    if (!m) continue;
    let hasRecipe = false;
    for (let j = i + 1; j < lines.length; j += 1) {
      if (/^\t/.test(lines[j])) {
        hasRecipe = true;
        break;
      }
      if (lines[j].trim() === "" || /^\s*#/.test(lines[j])) continue;
      break;
    }
    if (!hasRecipe) continue;
    for (const name of m[1].trim().split(/\s+/)) {
      if (name && !name.includes("$")) targets.add(name);
    }
  }
  return targets;
}

const makeTargets = collectMakeTargets(makeText);

const SHELL_METACHARS = /[|&;$\`()<>\\"'*?[\]{}~!#]/;
const CHECK_NAME_RE = /^[a-z0-9]+(?:-[a-z0-9]+)*$/;

const declaredByName = new Map();
const wiredBy = new Map();

if (checks.length > 0) {
  for (const entry of checks) {
    if (
      typeof entry !== "object" ||
      entry === null ||
      typeof entry.name !== "string" ||
      entry.name.trim() === "" ||
      typeof entry.run !== "string" ||
      entry.run.trim() === ""
    ) {
      problems.push(`malformed checks: entry: ${quoteControlChars(JSON.stringify(entry))}`);
      continue;
    }
    const name = entry.name;
    if (!CHECK_NAME_RE.test(name)) {
      problems.push(`checks: name '${quoteControlChars(name)}' is not kebab-case`);
      continue;
    }
    if (declaredByName.has(name)) {
      problems.push(`duplicate checks: name '${name}'`);
      continue;
    }
    const run = entry.run.trim();
    if (SHELL_METACHARS.test(run) || run.includes("\n") || run.includes("\r")) {
      problems.push(`checks: '${name}' run command contains a shell metacharacter or newline`);
      continue;
    }
    const tokens = run.split(/\s+/);
    if (tokens.some((t) => t === "")) {
      problems.push(`checks: '${name}' run command splits into empty tokens`);
      continue;
    }
    declaredByName.set(name, { run, tokens });

    const pathTokens = tokens.filter((t) => t.startsWith("tests/") || t.startsWith("tools/"));
    const batsIdx = tokens.indexOf("tools/bats/run.sh");
    if (batsIdx !== -1) {
      if (
        tokens.length !== 3 ||
        tokens[0] !== "bash" ||
        batsIdx !== 1 ||
        !tokens[2].startsWith("tests/") ||
        !tokens[2].endsWith(".bats")
      ) {
        problems.push(
          `checks: '${name}' must use exactly 'bash tools/bats/run.sh <one tracked tests/*.bats suite>'`,
        );
      }
    }
    for (const token of pathTokens) {
      if (!verifyTrackedRegular(token, `checks: '${name}'`)) continue;
      if (token.startsWith("tests/")) {
        // A migrated .bats path is covered only as the sole suite argument of
        // the pinned wrapper; an inert echo/path token earns no coverage.
        if (token.endsWith(".bats")) {
          const wrapped =
            tokens.length === 3 &&
            tokens[0] === "bash" &&
            tokens[1] === "tools/bats/run.sh" &&
            tokens[2] === token;
          if (!wrapped) {
            problems.push(
              `checks: '${name}' migrated path '${relPath(token)}' must be the sole suite argument of ` +
                "'bash tools/bats/run.sh'",
            );
            continue;
          }
        }
        // A script may back more than one declared variant (for example the
        // backup-restore MariaDB check); the exact argv still has one CI step.
        if (!wiredBy.has(token)) wiredBy.set(token, name);
      }
    }

    if (tokens[0] === "make") {
      const targets = tokens.slice(1).filter((t) => !t.startsWith("-"));
      if (targets.length !== 1 || !/^[A-Za-z0-9_.-]+$/.test(targets[0])) {
        problems.push(`checks: '${name}' has an invalid make invocation`);
      } else if (!makeTargets.has(targets[0])) {
        problems.push(`checks: '${name}' runs unknown Make target '${targets[0]}'`);
      }
    }
  }
}

// --- 4. Compose integration exception and structural chain ------------------

const composeFiles = trackedPaths.filter((path) => {
  const base = posix.basename(path);
  const lower = base.toLowerCase();
  return lower.includes("compose") && (lower.endsWith(".yml") || lower.endsWith(".yaml"));
});
const mountedTestPaths = new Set();
let integrationMountValid = true;

for (const path of composeFiles) {
  const doc = readYamlDocument(abs(path), `${path}`);
  if (!doc || typeof doc !== "object") continue;
  const services = doc.services && typeof doc.services === "object" ? doc.services : {};
  for (const [serviceName, service] of Object.entries(services)) {
    const volumes = Array.isArray(service?.volumes) ? service.volumes : [];
    for (const volume of volumes) {
      let source = null;
      let target = null;
      let readOnly = false;
      if (typeof volume === "string") {
        const parts = volume.split(":");
        source = parts[0];
        target = parts[1] ?? null;
        readOnly = parts[2] === "ro";
      } else if (volume && typeof volume === "object") {
        source = volume.source ?? null;
        target = volume.target ?? null;
        readOnly = volume.read_only === true;
      }
      if (typeof source === "string" && source.startsWith("./tests/")) {
        const mounted = source.slice(2);
        mountedTestPaths.add(mounted);
        if (
          path !== "docker-compose-test.yml" ||
          serviceName !== "sut" ||
          mounted !== "tests/integration-provisioned-api.sh" ||
          target !== "/tmp/integration-provisioned-api.sh" ||
          !readOnly
        ) {
          integrationMountValid = false;
          problems.push(
            `unexpected Compose mount of a test path: ${relPath(path)} service '${serviceName}' ` +
              `mounts '${quoteControlChars(String(source))}' at '${quoteControlChars(String(target))}'`,
          );
        }
      }
    }
  }
}

const composeTest = readYamlDocument(abs("docker-compose-test.yml"), "docker-compose-test.yml");
const composeTestSut = composeTest?.services?.sut;
if (!composeTestSut) {
  integrationMountValid = false;
  problems.push("integration chain: docker-compose-test.yml has no services.sut");
} else {
  const command = composeTestSut.command;
  const normalizedCommand = Array.isArray(command) ? command.join(" ") : String(command ?? "").trim();
  if (normalizedCommand !== "/tmp/run-tests.sh") {
    integrationMountValid = false;
    problems.push("integration chain: docker-compose-test.yml services.sut command must be '/tmp/run-tests.sh'");
  }
  const volumes = Array.isArray(composeTestSut.volumes) ? composeTestSut.volumes : [];
  const expectedVolumes = new Set([
    "./run-tests.sh:/tmp/run-tests.sh:ro",
    "./tests/integration-provisioned-api.sh:/tmp/integration-provisioned-api.sh:ro",
  ]);
  if (volumes.length !== 2 || !volumes.every((v) => typeof v === "string" && expectedVolumes.has(v))) {
    integrationMountValid = false;
    problems.push(
      "integration chain: docker-compose-test.yml services.sut must mount exactly " +
        "'./run-tests.sh:/tmp/run-tests.sh:ro' and " +
        "'./tests/integration-provisioned-api.sh:/tmp/integration-provisioned-api.sh:ro'",
    );
  }
}
let runTestsText = "";
try {
  runTestsText = readFileSync(abs("run-tests.sh"), "utf8");
} catch {
  problems.push("integration chain: run-tests.sh is unreadable");
  integrationMountValid = false;
}
if (!runTestsText.includes("sh /tmp/integration-provisioned-api.sh")) {
  integrationMountValid = false;
  problems.push("integration chain: run-tests.sh must invoke 'sh /tmp/integration-provisioned-api.sh'");
}
if (!tracked.has("tests/integration-provisioned-api.sh")) {
  integrationMountValid = false;
  problems.push("integration chain: tests/integration-provisioned-api.sh is not tracked");
}

// --- 5. Tracked test inventory, helpers and orphan detection ----------------

const helperFiles = [];
const testEntries = [];
const callScanFiles = new Set();

for (const path of trackedPaths) {
  if (path.startsWith("tests/helpers/")) {
    helperFiles.push(path);
    callScanFiles.add(path);
    if (!/^tests\/helpers\/[A-Za-z0-9._-]+\.bash$/.test(path)) {
      problems.push(`tests/helpers may contain only source-only .bash helpers: ${relPath(path)}`);
      continue;
    }
    const info = tracked.get(path);
    if (info.mode === "100755") {
      problems.push(`helper must not be executable: ${relPath(path)}`);
    }
    if (!verifyTrackedRegular(path, "helper")) continue;
    let text = "";
    try {
      text = readFileSync(abs(path), "utf8");
    } catch {
      problems.push(`helper is unreadable: ${relPath(path)}`);
      continue;
    }
    if (/^\s*@test\b/m.test(text)) {
      problems.push(`helper contains @test blocks: ${relPath(path)}`);
    }
    continue;
  }
  if (path.endsWith(".bats")) {
    if (!path.startsWith("tests/")) {
      problems.push(`bats suite must live under tests/: ${relPath(path)}`);
    }
    testEntries.push(path);
    callScanFiles.add(path);
    continue;
  }
  if (path.startsWith("tests/")) {
    testEntries.push(path);
    callScanFiles.add(path);
    continue;
  }
  const base = posix.basename(path);
  if (path === "run-tests.sh" || base.startsWith("test-") || base.startsWith("integration-")) {
    testEntries.push(path);
    callScanFiles.add(path);
  }
}

for (const path of new Set([...testEntries, ...helperFiles])) {
  verifyTrackedRegular(path, "test inventory");
}

const INTEGRATION_EXCEPTIONS = new Set(["run-tests.sh", "tests/integration-provisioned-api.sh"]);
for (const path of testEntries) {
  if (INTEGRATION_EXCEPTIONS.has(path)) continue;
  if (wiredBy.has(path)) continue;
  if (activeExceptions.has(path)) continue;
  problems.push(`orphan test entry point, not wired to any declared check: ${relPath(path)}`);
}
for (const [path, exception] of activeExceptions.entries()) {
  if (wiredBy.has(path)) {
    problems.push(
      `temporary legacy exception for '${relPath(path)}' is stale: the path is already wired; ` +
        `remove the exception`,
    );
  }
  if (!tracked.has(path)) {
    problems.push(
      `temporary legacy exception names an untracked path '${relPath(path)}' (${quoteControlChars(exception.reason)})`,
    );
  }
}

// --- 6. Forbidden nested dispatch across suites, helpers and driver ---------

const dispatchTargets = [...new Set([...testEntries, "tools/bats/run.sh"])];
const targetMatchers = dispatchTargets.map((target) => {
  const escapedFull = target.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const base = posix.basename(target);
  const escapedBase = base.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const baseRe = new RegExp(`(?<![A-Za-z0-9._-])${escapedBase}(?![A-Za-z0-9._-])`);
  const fullRe = new RegExp(escapedFull);
  return { target, baseRe, fullRe };
});

for (const file of callScanFiles) {
  let text;
  try {
    text = readFileSync(abs(file), "utf8");
  } catch {
    problems.push(`test file is unreadable: ${relPath(file)}`);
    continue;
  }
  const rawLines = text.split("\n");
  const logical = [];
  const startLine = [];
  let buf = "";
  let start = 0;
  for (let i = 0; i < rawLines.length; i += 1) {
    if (buf === "") start = i;
    buf += rawLines[i];
    if (/\\\s*$/.test(rawLines[i]) && i + 1 < rawLines.length) {
      buf = buf.replace(/\\\s*$/, " ");
      continue;
    }
    logical.push(buf);
    startLine.push(start);
    buf = "";
  }
  for (let i = 0; i < logical.length; i += 1) {
    const line = logical[i];
    if (/^\s*(?:#|\/\/)/.test(line)) continue;
    for (const { target, baseRe, fullRe } of targetMatchers) {
      if (target === file) continue;
      if (file === "run-tests.sh" && target === "tests/integration-provisioned-api.sh" && integrationMountValid) {
        continue;
      }
      if (fullRe.test(line) || baseRe.test(line)) {
        problems.push(
          `nested dispatch: ${relPath(file)}:${startLine[i] + 1} references or executes ` +
            `test entry point '${relPath(target)}'`,
        );
      }
    }
  }
}

// --- 7. CI mapping, conditions, matrix legs and Make/tier resolution --------

const EXPECTED_JOB = {
  "openspec-validate": "openspec",
  "openspec-validate-archived": "openspec",
  "test-wiring": "openspec",
  "release-workflow-wiring": "openspec",
  "release-input-tests": "release-input",
  "release-promotion": "release-promotion",
  "release-refs-tests": "release-refs-tests",
  "healthcheck-probe": "healthcheck-probe",
  "compose-secrets": "compose-secrets",
  "compose-hardening-render": "compose-hardening-render",
  "compose-hardening-cases": "compose-hardening-cases",
  structure: "test",
  "database-uri-encoding": "test",
  "compose-hardening-image": "test",
  "enckey-canary": "test",
  "auto-update": "test",
  "web-audit-rotation": "test",
  "backup-restore": "test",
  "backup-restore-mariadb": "test",
  "compose-integration": "test",
};
const LOCAL_ONLY_CHECKS = new Set(["pi-cron"]);
const EXPECTED_HOST_JOBS = new Set([
  "openspec",
  "release-input",
  "release-promotion",
  "release-refs-tests",
  "healthcheck-probe",
  "compose-secrets",
  "compose-hardening-render",
  "compose-hardening-cases",
]);
const KNOWN_OUTSIDE_STEP_CONDITION =
  "github.event.pull_request.head.repo.full_name == github.repository && github.actor != 'dependabot[bot]'";

const ci = readYamlDocument(abs(".github/workflows/ci.yml"), ".github/workflows/ci.yml");
const jobs = ci?.jobs && typeof ci.jobs === "object" ? ci.jobs : {};
if (!ci || Object.keys(jobs).length === 0) {
  problems.push(".github/workflows/ci.yml has no jobs");
}

function validatePullRequestTrigger(ciDoc) {
  const on = ciDoc?.on;
  if (on === undefined || on === null) {
    problems.push(".github/workflows/ci.yml must declare an unfiltered pull_request trigger under top-level on");
    return;
  }
  let triggers = [];
  let prConfig = null;
  if (typeof on === "string") {
    triggers = [on];
  } else if (Array.isArray(on)) {
    triggers = on.map((item) => String(item));
  } else if (typeof on === "object") {
    triggers = Object.keys(on);
    prConfig = on.pull_request;
  } else {
    problems.push(".github/workflows/ci.yml top-level on must be a pull_request trigger");
    return;
  }
  if (triggers.length !== 1 || triggers[0] !== "pull_request") {
    problems.push(
      ".github/workflows/ci.yml must run only on pull_request; found triggers: " +
        quoteControlChars(triggers.join(", ")),
    );
    return;
  }
  if (prConfig === undefined || prConfig === null) return;
  if (typeof prConfig === "object" && !Array.isArray(prConfig) && Object.keys(prConfig).length === 0) return;
  problems.push(
    ".github/workflows/ci.yml pull_request trigger must be unfiltered (no branch/path/type filters)",
  );
}

validatePullRequestTrigger(ci);

function normalizeCondition(value) {
  if (value === undefined || value === null) return null;
  if (typeof value === "boolean") return value ? "true" : "false";
  let text = String(value).trim();
  const wrapped = /^\$\{\{\s*(.*?)\s*\}\}$/s.exec(text);
  if (wrapped) text = wrapped[1].trim();
  return text;
}

function conditionState(value) {
  const norm = normalizeCondition(value);
  if (norm === null) return "none";
  if (norm === "false") return "disabled";
  if (norm === KNOWN_OUTSIDE_STEP_CONDITION) return "known-sarif";
  if (norm === "always()") return "known-always";
  if (/^matrix\.arch == ['"]amd64['"]$/.test(norm)) return "known-amd64";
  return "unknown";
}

function failureSuppressionDisabled(value) {
  if (value === false) return true;
  if (typeof value === "string") return normalizeCondition(value) === "false";
  return false;
}

function stepLabel(jobId, step, index) {
  return `job '${jobId}' step '${quoteControlChars(String(step?.name ?? `(unnamed #${index})`))}'`;
}

for (const [jobId, job] of Object.entries(jobs)) {
  if (!job || typeof job !== "object") {
    problems.push(`CI job '${quoteControlChars(jobId)}' is malformed`);
    continue;
  }
  if (job.if !== undefined) {
    const state = conditionState(job.if);
    if (state === "disabled") {
      problems.push(`job '${quoteControlChars(jobId)}' is disabled with if: ${quoteControlChars(String(job.if))}`);
    } else {
      problems.push(
        `job '${quoteControlChars(jobId)}' has an unknown or unsupported condition: ` +
          `${quoteControlChars(String(job.if))}`,
      );
    }
  }
  const steps = Array.isArray(job.steps) ? job.steps : [];
  for (let i = 0; i < steps.length; i += 1) {
    const step = steps[i];
    if (!step || typeof step !== "object") continue;
    if (step.if !== undefined) {
      const state = conditionState(step.if);
      if (state === "disabled") {
        problems.push(`${stepLabel(jobId, step, i)} is disabled with if: ${quoteControlChars(String(step.if))}`);
      } else if (!["known-sarif", "known-always", "known-amd64"].includes(state)) {
        problems.push(
          `${stepLabel(jobId, step, i)} has an unknown or unsupported condition: ` +
            `${quoteControlChars(String(step.if))}`,
        );
      }
    }
  }
}

// Matrix legs and runners.
const requiredArches = { amd64: "ubuntu-24.04", arm64: "ubuntu-24.04-arm" };
const matrixJobEntry = Object.entries(jobs).find(
  ([, job]) => typeof job?.name === "string" && /\$\{\{\s*matrix\.arch\s*\}\}/.test(job.name),
);
let matrixJobId = null;
if (!matrixJobEntry) {
  problems.push("no CI job found whose name templates matrix.arch (expected the native build/test job)");
} else {
  [matrixJobId] = matrixJobEntry;
  if (matrixJobId !== "test") {
    problems.push(`matrix CI job must keep id 'test', found '${quoteControlChars(matrixJobId)}'`);
  }
  const include = matrixJobEntry[1].strategy?.matrix?.include;
  const rows = Array.isArray(include) ? include : [];
  if (rows.length !== 2) {
    problems.push(
      `matrix CI job must declare exactly the amd64 and arm64 include rows, found ${rows.length}`,
    );
  }
  const seen = new Set();
  for (const row of rows) {
    const arch = row?.arch;
    if (typeof arch !== "string" || !requiredArches[arch]) {
      problems.push(`unknown CI matrix leg: ${quoteControlChars(String(arch))}`);
      continue;
    }
    if (seen.has(arch)) {
      problems.push(`duplicate CI matrix leg: '${arch}'`);
    }
    seen.add(arch);
    if (row.runner !== requiredArches[arch]) {
      problems.push(
        `CI matrix leg '${arch}' must run on '${requiredArches[arch]}', found ` +
          `${quoteControlChars(String(row.runner))}`,
      );
    }
  }
  for (const arch of Object.keys(requiredArches)) {
    if (!seen.has(arch)) {
      problems.push(
        `required CI matrix leg missing: strategy.matrix.include has no '${arch}' row in .github/workflows/ci.yml`,
      );
    }
  }
}

// Collect exact CI steps and check each declared check mapping.
const exactStepByCommand = new Map();
const commandLinesInSteps = [];
for (const [jobId, job] of Object.entries(jobs)) {
  const steps = Array.isArray(job?.steps) ? job.steps : [];
  for (let i = 0; i < steps.length; i += 1) {
    const step = steps[i];
    if (!step || typeof step.run !== "string") continue;
    const run = step.run.trim();
    if (!run) continue;
    if (!exactStepByCommand.has(run)) exactStepByCommand.set(run, []);
    exactStepByCommand.get(run).push({ jobId, step, index: i });
    for (const line of step.run.split("\n").map((l) => l.trim())) {
      if (line) commandLinesInSteps.push({ jobId, step, index: i, line, fullRun: run });
    }
  }
}

for (const [name, entry] of declaredByName.entries()) {
  if (LOCAL_ONLY_CHECKS.has(name)) {
    const hidden = commandLinesInSteps.filter((item) => item.line === entry.run);
    if (hidden.length > 0) {
      problems.push(
        `local-only declared check '${name}' must not be wired to a pull-request CI step ` +
          `(found in job '${hidden[0].jobId}')`,
      );
    }
    continue;
  }
  const expectedJob = EXPECTED_JOB[name];
  if (!expectedJob) {
    problems.push(`declared check '${name}' has no registered CI tier/job mapping`);
    continue;
  }
  if (!jobs[expectedJob]) {
    problems.push(`declared check '${name}' expects CI job '${expectedJob}', which is missing`);
    continue;
  }
  if (
    jobs[expectedJob]["continue-on-error"] !== undefined &&
    !failureSuppressionDisabled(jobs[expectedJob]["continue-on-error"])
  ) {
    problems.push(
      `required gate '${name}' job '${expectedJob}' sets continue-on-error; required jobs must not suppress failures`,
    );
  }
  const exact = exactStepByCommand.get(entry.run) ?? [];
  if (exact.length === 0) {
    const embedded = commandLinesInSteps.filter((item) => item.line === entry.run);
    if (embedded.length > 0) {
      problems.push(
        `declared check '${name}' must be its own CI step with exact command '${entry.run}' ` +
          `(found embedded in job '${embedded[0].jobId}')`,
      );
    } else {
      problems.push(
        `declared check '${name}' has no pull-request CI step running exact command '${entry.run}'`,
      );
    }
    continue;
  }
  if (exact.length > 1) {
    const places = exact.map((m) => m.jobId).join(", ");
    problems.push(
      `declared check '${name}' must have exactly one CI step running '${entry.run}' (found in ${places})`,
    );
    continue;
  }
  const match = exact[0];
  if (match.jobId !== expectedJob) {
    problems.push(
      `declared check '${name}' must run in CI job '${expectedJob}' at its tier, found in '${match.jobId}'`,
    );
  }
  if (
    match.step["continue-on-error"] !== undefined &&
    !failureSuppressionDisabled(match.step["continue-on-error"])
  ) {
    problems.push(
      `required gate '${name}' step sets continue-on-error; required steps must not suppress failures`,
    );
  }
  if (EXPECTED_HOST_JOBS.has(expectedJob) && jobs[expectedJob]?.["runs-on"] !== "ubuntu-24.04") {
    problems.push(
      `declared check '${name}' in host-tier job '${expectedJob}' must run on ubuntu-24.04`,
    );
  }
  const cond = match.step.if;
  const state = conditionState(cond);
  if (name === "backup-restore-mariadb") {
    if (!/^matrix\.arch == ['"]amd64['"]$/.test(normalizeCondition(cond) ?? "")) {
      problems.push(
        "declared check 'backup-restore-mariadb' must keep the amd64-only condition " +
          "matrix.arch == 'amd64'",
      );
    }
  } else if (state !== "none") {
    if (state === "known-amd64") {
      problems.push(
        `required gate '${name}' is restricted to amd64 by its step condition, so the arm64 matrix leg is missing`,
      );
    } else if (state === "disabled") {
      problems.push(`required gate '${name}' is disabled by its step condition`);
    } else {
      problems.push(
        `required gate '${name}' has an unknown or unsupported step condition: ` +
          `${quoteControlChars(String(cond))}`,
      );
    }
  }
}

// --- 8. Report ---------------------------------------------------------------

if (problems.length > 0) {
  console.error(`check-wiring: FAIL (${problems.length} problem(s))`);
  for (const problem of problems) console.error(`  - ${problem}`);
  process.exit(1);
}

console.log(
  `check-wiring: OK (${declaredByName.size} declared checks, ${testEntries.length} tracked test entries, ` +
    `${helperFiles.length} helpers, ${activeExceptions.size} active temporary exception(s))`,
);

if (fixturesEnabled) {
  const fixtureScript = join(import.meta.dirname, "check-wiring-fixtures.mjs");
  if (!existsSync(fixtureScript)) {
    console.error(
      `check-wiring: FAIL missing committed mutation fixtures script: ${rel(fixtureScript)}`,
    );
    process.exit(1);
  }
  const fixtureRun = spawnSync(process.execPath, [fixtureScript, join(import.meta.dirname, "check-wiring.mjs")], {
    stdio: "inherit",
    env: { ...process.env, CHECK_WIRING_LIVE_ROOT: REPO_ROOT },
  });
  if (fixtureRun.error || fixtureRun.status !== 0) {
    process.exit(1);
  }
}
