#!/usr/bin/env python3
"""End-to-end redaction fixture for report.py summaries and annotations.

Runs a failing Bats case that compares captured output with assert_equal and
asserts that the synthetic captured marker never appears in the step summary or
GitHub annotation output, while the assertion identifier and scenario row do.
"""
from __future__ import annotations

import os
import pathlib
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
REPO_ROOT = HERE.parent.parent
RUNNER = HERE / "run.sh"
LOAD = REPO_ROOT / "tests" / "helpers" / "load.bash"
MARKER = "CAPTURED_SECRET_MARKER_7f3a"


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="report-fixture-") as tmp:
        root = pathlib.Path(tmp)
        suite = root / "fixture.bats"
        summary = root / "summary.md"
        suite.write_text(
            "#!/usr/bin/env bats\n"
            f'load "{LOAD}"\n'
            '@test "equality failure does not leak captured output" {\n'
            f"  run printf '{MARKER}\\n'\n"
            '  assert_equal "$output" "expected value"\n'
            "}\n"
            '@test "safe passing scenario" {\n'
            "  true\n"
            "}\n",
            encoding="utf-8",
        )
        env = os.environ.copy()
        env["GITHUB_STEP_SUMMARY"] = str(summary)
        env["GITHUB_ANNOTATIONS_USED"] = "0"
        result = subprocess.run(
            ["bash", str(RUNNER), str(suite)],
            cwd=REPO_ROOT,
            env=env,
            text=True,
            capture_output=True,
        )
        combined = result.stdout + result.stderr + (summary.read_text(encoding="utf-8") if summary.exists() else "")
        if result.returncode == 0:
            raise SystemExit("report-fixtures: failing assert_equal suite unexpectedly exited 0")
        if MARKER in combined:
            raise SystemExit(f"report-fixtures: captured marker {MARKER} leaked into summary/annotations/output")
        if "equality failure does not leak captured output" not in summary.read_text(encoding="utf-8"):
            raise SystemExit("report-fixtures: declared scenario row missing from step summary")
        if "assertion=assert_equal" not in result.stdout:
            raise SystemExit("report-fixtures: annotation did not retain the fixed assert_equal identifier")
        if "expected=" in result.stdout or "observed=" in result.stdout:
            raise SystemExit("report-fixtures: equality diagnostic values should not be rendered by default")
        print("report-fixtures: OK (captured assert_equal marker redacted from summary and annotations)")
        return 0


if __name__ == "__main__":
    sys.exit(main())
