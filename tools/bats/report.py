#!/usr/bin/env python3
"""Validate a bats-core JUnit report against the suite's literal @test lines.

Reads a JUnit XML report produced by `bats --report-formatter junit` and the
.bats source file(s) that produced it. Cross-checks that every reported
scenario corresponds to exactly one single-line literal `@test "..." {`
declaration, that no declaration is missing, duplicated, skipped or errored,
and that the runner's own exit status agrees with the JUnit summary.

In CI mode it writes every declared scenario and status to
GITHUB_STEP_SUMMARY and emits capped best-effort GitHub Actions annotations
using only fixed assertion identifiers and explicitly allowlisted typed values
(never free-form diagnostic text, captured streams, fixture contents or
credentials). Raw stdout/stderr are expected to have been isolated by the
caller in private files.
"""
from __future__ import annotations

import argparse
import os
import re
import sys
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field

AT_TEST_RE = re.compile(r'^@test\s+"((?:[^"\\]|\\.)*)"\s*\{\s*$')
DEFAULT_MAX_ANNOTATIONS = 10
GITHUB_TOTAL_ANNOTATION_CAP = 50
MAX_TITLE_CHARS = 200
MAX_MESSAGE_CHARS = 500
SAFE_TOKEN_RE = re.compile(r"^[A-Za-z0-9._:@/+-]{1,80}$")
SAFE_VALUE_RE = re.compile(r"^[A-Za-z0-9._:/@%+,\- ]{1,80}$")
COMPOSE_RULE_RE = re.compile(
    r"compose-rule rule=([a-z0-9-]+) file=([A-Za-z0-9._/-]+) service=([A-Za-z0-9._-]+)"
)
COMPOSE_BASELINE_RE = re.compile(r"compose-baseline status=([0-9]+)")


@dataclass
class Declaration:
    name: str
    line: int


@dataclass
class CaseResult:
    name: str
    status: str  # pass | failure | error | skipped
    failure_text: str = ""


@dataclass
class Report:
    declarations: list[Declaration] = field(default_factory=list)
    results: dict[str, CaseResult] = field(default_factory=dict)
    duplicate_declarations: list[str] = field(default_factory=list)
    duplicate_results: list[str] = field(default_factory=list)
    unknown_results: list[str] = field(default_factory=list)
    missing_results: list[str] = field(default_factory=list)
    malformed: list[str] = field(default_factory=list)
    setup_failure: str = ""


def unescape_bats_string(raw: str) -> str:
    return raw.replace('\\"', '"').replace("\\\\", "\\")


def quote_control_chars(value: str) -> str:
    out = []
    for ch in value:
        code = ord(ch)
        if code < 0x20 or code == 0x7F:
            out.append(f"\\x{code:02x}")
        else:
            out.append(ch)
    return "".join(out)


def display_text(value: str) -> str:
    return quote_control_chars(value)


def truncate_text(value: str, limit: int) -> str:
    if len(value) <= limit:
        return value
    if limit <= 3:
        return value[:limit]
    return value[: limit - 3] + "..."


def scan_declarations(suite_path: str) -> tuple[list[Declaration], list[str]]:
    declarations: list[Declaration] = []
    seen: dict[str, int] = {}
    duplicates: list[str] = []
    with open(suite_path, "r", encoding="utf-8") as fh:
        for lineno, raw_line in enumerate(fh, start=1):
            line = raw_line.rstrip("\n")
            m = AT_TEST_RE.match(line)
            if not m:
                continue
            name = unescape_bats_string(m.group(1))
            if name in seen:
                duplicates.append(name)
            else:
                seen[name] = lineno
            declarations.append(Declaration(name=name, line=lineno))
    return declarations, duplicates


def gh_escape(value: str) -> str:
    return (
        value.replace("%", "%25")
        .replace("\r", "%0D")
        .replace("\n", "%0A")
    )


def gh_escape_property(value: str) -> str:
    return gh_escape(value).replace(":", "%3A").replace(",", "%2C")


def parse_junit(junit_path: str) -> Report:
    report = Report()
    root = ET.parse(junit_path).getroot()
    if root.tag not in ("testsuite", "testsuites"):
        report.malformed.append(f"unexpected JUnit root element <{root.tag}>")
        return report
    suites = [root] if root.tag == "testsuite" else list(root.iter("testsuite"))
    if not suites:
        report.malformed.append("JUnit report contains no testsuite")
        return report

    for suite in suites:
        cases = suite.findall("testcase")
        declared_tests = suite.attrib.get("tests")
        if declared_tests is not None:
            try:
                declared_int = int(declared_tests)
            except ValueError:
                report.malformed.append("testsuite attribute 'tests' is not an integer")
                declared_int = None
            if declared_int is not None and declared_int != len(cases):
                report.malformed.append(
                    f"testsuite declares {declared_int} tests but has {len(cases)} testcase elements"
                )

        counts = {"pass": 0, "failure": 0, "error": 0, "skipped": 0}
        for case in cases:
            name = case.attrib.get("name")
            failure = case.find("failure")
            error = case.find("error")
            skipped = case.find("skipped")
            if not name:
                if failure is not None and "setup_file" in (failure.text or ""):
                    report.setup_failure = safe_failure_message(failure.text or "", setup=True)
                    counts["failure"] += 1
                    continue
                report.malformed.append("<testcase> missing a name attribute")
                continue
            if sum(x is not None for x in (failure, error, skipped)) > 1:
                report.malformed.append(
                    f"testcase '{display_text(name)}' has more than one of failure/error/skipped"
                )
                continue
            if error is not None:
                status = "error"
                failure_text = error.text or ""
            elif skipped is not None:
                status = "skipped"
                failure_text = skipped.text or ""
            elif failure is not None:
                status = "failure"
                failure_text = failure.text or ""
            else:
                status = "pass"
                failure_text = ""
            counts[status] += 1

            if name in report.results:
                report.duplicate_results.append(name)
                continue
            report.results[name] = CaseResult(name=name, status=status, failure_text=failure_text)

        for attr_name, status in (
            ("failures", "failure"),
            ("errors", "error"),
            ("skipped", "skipped"),
        ):
            try:
                attr = int(suite.attrib.get(attr_name, 0))
            except ValueError:
                report.malformed.append(f"testsuite attribute '{attr_name}' is not an integer")
                continue
            if attr < 0:
                report.malformed.append(f"testsuite attribute '{attr_name}' is negative")
            elif attr != counts[status]:
                report.malformed.append(
                    f"testsuite declares {attr} {attr_name} but has {counts[status]} {status} testcase element(s)"
                )

    for attr_name in ("tests", "failures", "errors", "skipped"):
        if attr_name not in root.attrib:
            continue
        try:
            total = int(root.attrib[attr_name])
        except ValueError:
            report.malformed.append(f"testsuites attribute '{attr_name}' is not an integer")
            continue
        child_sum = sum(int(s.attrib.get(attr_name, 0)) for s in suites if s.attrib.get(attr_name, "0").isdigit())
        if total != child_sum:
            report.malformed.append(
                f"testsuites declares {total} {attr_name} but its suites declare {child_sum}"
            )
    return report


def cross_check(report: Report, declarations: list[Declaration], declared_duplicates: list[str]) -> None:
    report.declarations = declarations
    report.duplicate_declarations = declared_duplicates
    declared_names = {d.name for d in declarations}
    result_names = set(report.results.keys())

    report.missing_results = sorted(declared_names - result_names)
    report.unknown_results = sorted(result_names - declared_names)


def captured_output_values(failure_text: str) -> list[str]:
    values: list[str] = []
    in_output_block = False
    for raw in failure_text.splitlines():
        line = raw.strip()
        if in_output_block:
            if line == "--":
                in_output_block = False
            elif line:
                values.append(line.lstrip("- ").strip())
            continue
        m = re.match(r"^output(?:\s*\([0-9]+ lines\))?\s*:\s*(.*)$", line)
        if m:
            after = m.group(1).strip()
            if after:
                values.append(after)
            else:
                in_output_block = True
    return [v for v in values if v]


def safe_value(value: str, captured: list[str]) -> str | None:
    if not SAFE_VALUE_RE.match(value):
        return None
    if any(cap and (cap == value or cap in value or value in cap) for cap in captured):
        return None
    return value


def safe_failure_message(failure_text: str, setup: bool = False) -> str:
    """Return a fixed identifier plus explicitly safe typed values only."""
    m = COMPOSE_RULE_RE.search(failure_text)
    if m:
        return f"compose-rule rule={m.group(1)} file={m.group(2)} service={m.group(3)}"
    m = COMPOSE_BASELINE_RE.search(failure_text)
    if m:
        return f"compose-baseline status={m.group(1)}"

    m = re.search(r"required tool '([A-Za-z0-9._-]+)' not found on PATH", failure_text)
    if m:
        return f"prerequisite=tool name={m.group(1)}"
    m = re.search(r"required local image '([A-Za-z0-9._:/@-]+)' is not present", failure_text)
    if m:
        return f"prerequisite=image ref={m.group(1)} state=missing"
    m = re.search(r"Compose ([0-9]+\.[0-9]+\.[0-9]+) is older than the required 2\.24", failure_text)
    if m:
        return f"prerequisite=compose required=2.24 observed={m.group(1)}"
    if "docker compose is not available" in failure_text:
        return "prerequisite=compose state=unavailable"
    m = re.search(r"could not parse a Compose version from: ([A-Za-z0-9._-]+)", failure_text)
    if m:
        return f"prerequisite=compose state=unparseable observed={m.group(1)}"

    funcs = re.findall(r"from function `(assert_[a-z_]+|fail)'", failure_text)
    assertion = next((f for f in funcs if f.startswith("assert_")), funcs[0] if funcs else None)
    if assertion is None:
        m = re.match(r"^\s*`((?:assert_[a-z_]+|fail))\b", failure_text, re.MULTILINE)
        if m:
            assertion = m.group(1)
    if setup:
        return "setup_file=failed"
    if assertion in ("assert_equal", "assert_not_equal"):
        captured = captured_output_values(failure_text)
        fields: dict[str, str] = {}
        for raw in failure_text.splitlines():
            line = raw.strip()
            m = re.match(r"^(expected|actual)\s*:\s*(.*)$", line)
            if not m:
                continue
            value = safe_value(m.group(2).strip(), captured)
            if value is not None:
                fields["expected" if m.group(1) == "expected" else "observed"] = value
        parts = [f"assertion={assertion}"]
        if "expected" in fields:
            parts.append(f"expected={fields['expected']}")
        if "observed" in fields:
            parts.append(f"observed={fields['observed']}")
        return " ".join(parts)
    if assertion:
        return f"assertion={assertion}"
    return "assertion=failed"


def result_message(result: CaseResult) -> str:
    if result.status == "failure":
        return safe_failure_message(result.failure_text)
    if result.status == "error":
        return "assertion=error"
    if result.status == "skipped":
        return "assertion=skipped"
    return ""


def markdown_literal(value: str) -> str:
    out = []
    for ch in value:
        code = ord(ch)
        if code < 0x20 or code == 0x7F:
            out.append(f"\\x{code:02x}")
        elif ch in "\\`*_{}[]()<>#|~":
            out.append("\\" + ch)
        else:
            out.append(ch)
    return "".join(out)


def write_summary(path: str, suite_path: str, report: Report) -> None:
    lines = [
        f"## Test results: {markdown_literal(suite_path)}",
        "",
        "| Scenario | Status | Assertion |",
        "| --- | --- | --- |",
    ]
    if report.setup_failure:
        for decl in report.declarations:
            lines.append(
                f"| {markdown_literal(decl.name)} | setup-error | {markdown_literal(report.setup_failure)} |"
            )
    else:
        for decl in report.declarations:
            result = report.results.get(decl.name)
            if result is None:
                status = "missing"
                assertion = "assertion=missing"
            else:
                status = result.status
                assertion = markdown_literal(result_message(result))
            lines.append(f"| {markdown_literal(decl.name)} | {status} | {assertion} |")
    lines.append("")
    with open(path, "a", encoding="utf-8") as handle:
        handle.write("\n".join(lines))


def emit_annotations(
    report: Report,
    annotation_cap: int,
    suite_path: str,
    annotations_used: int,
) -> int:
    line_of = {d.name: d.line for d in report.declarations}
    effective_cap = max(0, min(annotation_cap, GITHUB_TOTAL_ANNOTATION_CAP - annotations_used))
    emitted = 0
    display_suite = display_text(suite_path)
    if report.setup_failure and effective_cap > 0:
        message = gh_escape(truncate_text(report.setup_failure, MAX_MESSAGE_CHARS))
        print(
            f"::error file={gh_escape_property(display_suite)},line=1,"
            f"title=setup_file failed::{message}"
        )
        emitted += 1
        return emitted
    for decl in report.declarations:
        result = report.results.get(decl.name)
        if result is None or result.status not in ("failure", "error"):
            continue
        if emitted >= effective_cap:
            break
        title = truncate_text(display_text(decl.name), MAX_TITLE_CHARS)
        location = f"file={gh_escape_property(display_suite)},line={decl.line},title={gh_escape_property(title)}"
        message = gh_escape(truncate_text(result_message(result), MAX_MESSAGE_CHARS))
        print(f"::error {location}::{message}")
        emitted += 1
    failing = sum(
        1 for decl in report.declarations
        if (r := report.results.get(decl.name)) is not None and r.status in ("failure", "error")
    )
    remaining = failing - emitted
    if remaining > 0:
        print(
            f"annotations capped at {effective_cap}; {remaining} additional failing "
            "scenario(s) remain in the step summary"
        )
    return emitted


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--junit", required=True)
    parser.add_argument("--suite", required=True, help="path to the .bats source that produced the report")
    parser.add_argument("--runner-exit", type=int, required=True)
    parser.add_argument("--max-annotations", type=int, default=DEFAULT_MAX_ANNOTATIONS)
    parser.add_argument("--annotations", action="store_true", help="emit GitHub Actions annotations")
    parser.add_argument("--ci", action="store_true", help="alias for --annotations")
    parser.add_argument("--summary-file", default=None)
    parser.add_argument("--stdout-file", default=None, help="private raw stdout file (never rendered)")
    parser.add_argument("--stderr-file", default=None, help="private raw stderr file (never rendered)")
    parser.add_argument("--annotations-used", type=int, default=0)
    args = parser.parse_args(argv)
    emit_annotations_flag = args.annotations or args.ci
    summary_file = args.summary_file or os.environ.get("GITHUB_STEP_SUMMARY") or ""
    annotations_used = args.annotations_used
    if annotations_used == 0:
        try:
            annotations_used = int(os.environ.get("GITHUB_ANNOTATIONS_USED", "0"))
        except ValueError:
            annotations_used = 0

    declarations, declared_duplicates = scan_declarations(args.suite)
    try:
        report = parse_junit(args.junit)
    except (ET.ParseError, OSError) as exc:
        print(f"report.py: malformed or unreadable JUnit report: {display_text(str(exc))}", file=sys.stderr)
        return 2

    cross_check(report, declarations, declared_duplicates)

    problems: list[str] = []
    if not declarations:
        problems.append("suite has no single-line literal @test declarations")
    if not report.results and not report.setup_failure:
        problems.append("JUnit report contains no testcase results")
    if declared_duplicates:
        names = ", ".join(sorted({display_text(n) for n in declared_duplicates}))
        problems.append(f"duplicate @test declarations: {names}")
    if report.duplicate_results:
        names = ", ".join(sorted({display_text(n) for n in report.duplicate_results}))
        problems.append(f"duplicate JUnit testcase names: {names}")
    if report.missing_results and not report.setup_failure:
        names = ", ".join(sorted({display_text(n) for n in report.missing_results}))
        problems.append(f"declared scenarios with no JUnit result: {names}")
    if report.unknown_results:
        names = ", ".join(sorted({display_text(n) for n in report.unknown_results}))
        problems.append(f"JUnit results with no matching @test declaration: {names}")
    for name, result in report.results.items():
        if result.status == "skipped":
            problems.append(f"scenario '{display_text(name)}' is skipped; this harness runs every scenario")
        elif result.status == "error":
            problems.append(f"scenario '{display_text(name)}' errored; this harness accepts only pass/failure")
    if report.malformed:
        problems.extend(report.malformed)

    failing = sum(1 for r in report.results.values() if r.status in ("failure", "error"))
    passing = sum(1 for r in report.results.values() if r.status == "pass")
    expected_runner_failure = failing > 0 or bool(report.setup_failure)
    actual_runner_failure = args.runner_exit != 0
    if expected_runner_failure != actual_runner_failure:
        problems.append(
            f"runner exit status ({args.runner_exit}) does not agree with JUnit results "
            f"({failing} failing of {len(report.results)})"
        )

    if report.setup_failure:
        print(
            f"report.py: suite={display_text(args.suite)} declared={len(declarations)} "
            f"reported=0 setup-error={report.setup_failure}"
        )
    else:
        print(
            f"report.py: suite={display_text(args.suite)} declared={len(declarations)} "
            f"reported={len(report.results)} passing={passing} failing={failing}"
        )
        for decl in declarations:
            result = report.results.get(decl.name)
            status = result.status if result is not None else "missing"
            print(f"  [{status}] line={decl.line} {display_text(decl.name)}")

    if summary_file:
        write_summary(summary_file, args.suite, report)

    if emit_annotations_flag and (failing or report.setup_failure):
        emit_annotations(report, args.max_annotations, args.suite, annotations_used)

    if problems:
        print("report.py: FAIL", file=sys.stderr)
        for p in problems:
            print(f"  - {display_text(p)}", file=sys.stderr)
        return 2

    print("report.py: OK")
    return args.runner_exit


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
