#!/usr/bin/env node
// Structural wiring guard for this repository's declared `checks:` and CI.
//
// Verifies:
//   - every `checks:` entry in openspec/config.yaml resolves to a real,
//     non-symlink file, and has a literal `run` command;
//   - every tracked suite/helper under tests/ is reachable from either a
//     declared check or a compose-file mount (the documented
//     integration-mount exception for files driven by run-tests.sh inside
//     docker-compose-test.yml, e.g. tests/integration-provisioned-api.sh);
//   - tests/helpers/** are never required to be directly wired (they are
//     sourced by suites, not entry points) but must exist and not be
//     symlinks;
//   - no suite performs a "nested dispatch" of another tracked suite's real
//     path outside an isolated scratch/copy context (a line invoking
//     another tests/ file's literal path is only accepted when the same
//     line also references a scratch/workdir variable, matching this
//     repository's documented copy-and-invoke regression-case pattern);
//   - the amd64/arm64 test matrix legs required in .github/workflows/ci.yml
//     both exist and are not disabled by a literal `if: false`.
//
// Exit 0 and prints "check-wiring: OK" when every rule holds. Exit 1 and
// lists every violation otherwise. Control characters in any reported path
// are rendered as \rNN escapes so a CR/LF/tab path cannot corrupt the
// diagnostic output.
import { readFileSync, lstatSync, existsSync, readdirSync } from "node:fs";
import { join, relative } from "node:path";
import { parse as parseYaml } from "yaml";

const REPO_ROOT = join(import.meta.dirname, "..", "..");

function quoteControlChars(path) {
  return [...path]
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

const problems = [];

function isSymlink(path) {
  try {
    return lstatSync(path).isSymbolicLink();
  } catch {
    return false;
  }
}

function walk(dir) {
  const out = [];
  let entries;
  try {
    entries = readdirSync(dir, { withFileTypes: true });
  } catch {
    return out;
  }
  for (const entry of entries) {
    const full = join(dir, entry.name);
    if (entry.isSymbolicLink()) {
      problems.push(`symlink in tracked test tree, refusing: ${rel(full)}`);
      continue;
    }
    if (entry.isDirectory()) {
      out.push(...walk(full));
    } else if (entry.isFile()) {
      out.push(full);
    }
  }
  return out;
}

// --- 1. Load declared checks ------------------------------------------------

const configPath = join(REPO_ROOT, "openspec", "config.yaml");
const config = parseYaml(readFileSync(configPath, "utf8"));
const checks = Array.isArray(config.checks) ? config.checks : [];

if (checks.length === 0) {
  problems.push("openspec/config.yaml declares no checks: entries");
}

const seenNames = new Set();
/** @type {Map<string, string>} tracked-file-relpath -> check name that wires it */
const wiredBy = new Map();

for (const entry of checks) {
  if (
    typeof entry !== "object" ||
    entry === null ||
    typeof entry.name !== "string" ||
    entry.name.trim() === "" ||
    typeof entry.run !== "string" ||
    entry.run.trim() === ""
  ) {
    problems.push(`malformed checks: entry: ${JSON.stringify(entry)}`);
    continue;
  }
  if (seenNames.has(entry.name)) {
    problems.push(`duplicate checks: name '${entry.name}'`);
    continue;
  }
  seenNames.add(entry.name);

  const tokens = entry.run.trim().split(/\s+/);
  const pathTokens = tokens.filter((t) => t.startsWith("tests/") || t.startsWith("tools/"));
  if (pathTokens.length === 0) continue; // e.g. openspec-validate runs the CLI directly, no tests/ file

  for (const scriptToken of pathTokens) {
    const scriptPath = join(REPO_ROOT, scriptToken);
    if (isSymlink(scriptPath)) {
      problems.push(`checks: '${entry.name}' points at a symlink, refusing: ${rel(scriptPath)}`);
      continue;
    }
    if (!existsSync(scriptPath)) {
      problems.push(`checks: '${entry.name}' run command references a missing file: ${rel(scriptPath)}`);
      continue;
    }
    // A tests/ path (including the suite argument of tools/bats/run.sh) is a
    // tracked test entry point this check wires; a tools/ path is tooling.
    if (scriptToken.startsWith("tests/")) {
      wiredBy.set(scriptToken, entry.name);
    }
  }
}

// --- 2. Compose-mount wiring (the documented integration-mount exception) --

const composeFiles = readdirSync(REPO_ROOT).filter(
  (f) => f.startsWith("docker-compose") && (f.endsWith(".yml") || f.endsWith(".yaml")),
);
const composeMounted = new Set();
for (const file of composeFiles) {
  const full = join(REPO_ROOT, file);
  const text = readFileSync(full, "utf8");
  const mountRe = /\.\/(tests\/[^:\s]+)/g;
  let m;
  while ((m = mountRe.exec(text)) !== null) {
    composeMounted.add(m[1]);
  }
}

// --- 3. Tracked suite/helper inventory under tests/ -------------------------

const testsDir = join(REPO_ROOT, "tests");
const trackedFiles = walk(testsDir).map((f) => relative(REPO_ROOT, f));

for (const file of trackedFiles) {
  const posixFile = file.split(process.platform === "win32" ? "\\" : "/").join("/");
  if (posixFile.startsWith("tests/helpers/")) continue; // helpers are sourced, not entry points
  if (wiredBy.has(posixFile) || composeMounted.has(posixFile)) continue;
  problems.push(`orphan test file, not wired to any declared check or compose mount: ${rel(join(REPO_ROOT, file))}`);
}

// --- 4. Forbidden nested dispatch outside a scratch/copy context -----------

for (const file of trackedFiles) {
  const posixFile = file.split(process.platform === "win32" ? "\\" : "/").join("/");
  const full = join(REPO_ROOT, file);
  let text;
  try {
    text = readFileSync(full, "utf8");
  } catch {
    continue;
  }
  const rawLines = text.split("\n");
  // Join backslash-newline shell continuations into one logical line so a
  // scratch-dir `cd` a few physical lines above the invocation is still seen.
  const logical = [];
  const startLine = [];
  let buf = "";
  let start = 0;
  for (let i = 0; i < rawLines.length; i++) {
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
  for (let i = 0; i < logical.length; i++) {
    const line = logical[i];
    if (/^\s*#/.test(line)) continue; // comment line
    const invokeRe = /\b(?:bash|sh|node|python3?)\s+(tests\/[A-Za-z0-9._-]+)/g;
    let m;
    while ((m = invokeRe.exec(line)) !== null) {
      const target = m[1];
      if (target === posixFile) continue; // self-reference (a suite invoking itself)
      const isScratchGuarded = /\$\{?scratch\}?|\$\{?workdir\}?/.test(line);
      if (!isScratchGuarded) {
        problems.push(
          `nested dispatch: ${rel(full)}:${startLine[i] + 1} invokes ${target} directly outside a scratch/workdir context`,
        );
      }
    }
  }
}

// --- 5. Required CI matrix legs ---------------------------------------------

const ciPath = join(REPO_ROOT, ".github", "workflows", "ci.yml");
const ci = parseYaml(readFileSync(ciPath, "utf8"));
const jobs = ci.jobs || {};
const requiredArches = ["amd64", "arm64"];
const matrixJob = Object.values(jobs).find(
  (job) => typeof job?.name === "string" && /\$\{\{\s*matrix\.arch\s*\}\}/.test(job.name),
);
if (!matrixJob) {
  problems.push("no CI job found whose name templates matrix.arch (expected the native build/test job)");
} else {
  const include = matrixJob.strategy?.matrix?.include;
  const arches = Array.isArray(include) ? include.map((row) => row?.arch) : [];
  for (const arch of requiredArches) {
    if (!arches.includes(arch)) {
      problems.push(`required CI matrix leg missing: strategy.matrix.include has no '${arch}' row in .github/workflows/ci.yml`);
    }
  }
}
for (const [jobId, job] of Object.entries(jobs)) {
  if (job && job.if === false) {
    problems.push(`job '${jobId}' is disabled with a literal 'if: false'`);
  }
  for (const step of job?.steps || []) {
    if (step && step.if === false) {
      problems.push(`job '${jobId}' step '${step.name ?? "(unnamed)"}' is disabled with a literal 'if: false'`);
    }
  }
}

// --- Report -------------------------------------------------------------

if (problems.length > 0) {
  console.error(`check-wiring: FAIL (${problems.length} problem(s))`);
  for (const p of problems) console.error(`  - ${p}`);
  process.exit(1);
}
console.log(
  `check-wiring: OK (${checks.length} declared checks, ${trackedFiles.length} tracked test files, ` +
    `${composeMounted.size} compose-mounted exception(s))`,
);
