#!/usr/bin/env python3
"""Validate a bats-core JUnit report against the suite's literal @test lines.

Reads a JUnit XML report produced by `bats --report-formatter junit` and the
.bats source file(s) that produced it. Cross-checks that every reported
scenario corresponds to exactly one single-line literal `@test "..." {`
declaration, that no declaration is missing, duplicated, skipped or errored,
and that the runner's own exit status agrees with the JUnit summary.

In CI mode it writes every scenario and status to GITHUB_STEP_SUMMARY and emits
capped best-effort GitHub Actions annotations using only allowlisted assertion
fields (a static assertion label and bounded expected/observed values), never
captured streams, fixture contents or credentials. Raw stdout/stderr are
expected to have been isolated by the caller in private files.

Usage:
    report.py --junit <path/to/report.xml> --suite <path/to/suite.bats> \
        --runner-exit <N> [--max-annotations N] [--annotations] \
        [--summary-file <path>] [--stdout-file <path>] [--stderr-file <path>] \
        [--annotations-used N]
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
MAX_FIELD_CHARS = 160
MAX_MESSAGE_CHARS = 500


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
    # GitHub Actions workflow-command escaping for message text.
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
        declared_tests = suite.attrib.get("tests")
        cases = suite.findall("testcase")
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
        for key in ("failures", "errors", "skipped"):
            try:
                attr = int(suite.attrib.get(key, 0))
            except ValueError:
                report.malformed.append(f"testsuite attribute '{key}' is not an integer")
                continue
            if attr < 0:
                report.malformed.append(f"testsuite attribute '{key}' is negative")

        for case in cases:
            name = case.attrib.get("name")
            if not name:
                report.malformed.append("<testcase> missing a name attribute")
                continue
            failure = case.find("failure")
            error = case.find("error")
            skipped = case.find("skipped")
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

            if name in report.results:
                report.duplicate_results.append(name)
                continue
            report.results[name] = CaseResult(name=name, status=status, failure_text=failure_text)
    return report


def cross_check(report: Report, declarations: list[Declaration], declared_duplicates: list[str]) -> None:
    report.declarations = declarations
    report.duplicate_declarations = declared_duplicates
    declared_names = {d.name for d in declarations}
    result_names = set(report.results.keys())

    report.missing_results = sorted(declared_names - result_names)
    report.unknown_results = sorted(result_names - declared_names)


def allowed_assertion_fields(failure_text: str) -> str:
    """Render only static assertion labels and bounded expected/observed fields.

    Bats failure text also embeds captured output blocks (`output :`,
    `output (N lines): ...`); those are deliberately never rendered.
    """
    labels: list[str] = []
    reasons: list[str] = []
    values: list[str] = []
    captured_lines: list[str] = []
    in_output_block = False

    for raw in failure_text.splitlines():
        line = raw.strip()
        if not line:
            continue
        if in_output_block:
            if line == "--":
                in_output_block = False
            elif line:
                captured_lines.append(line)
            continue
        if re.match(r"^output\s*(\([0-9]+ lines\))?\s*:", line):
            # The output block is captured stream data: collect it only for
            # redaction of assertion values, never render it.
            after = line.split(":", 1)[1].strip()
            if after:
                captured_lines.append(after)
            else:
                in_output_block = True
            continue
        m_func = re.search(r"from function `(assert_[a-z_]+)'", line)
        if m_func:
            labels.append(m_func.group(1))
            continue
        m_call = re.match(r"^`((?:assert_|fail\b)[^`]*)' failed$", line)
        if m_call:
            call = m_call.group(1).strip()
            if call:
                labels.append(call)
            continue
        m_reason = re.match(r"^--\s+(.+?)\s+--$", line)
        if m_reason:
            reason = m_reason.group(1)
            if reason:
                reasons.append(reason)
            continue
        m_value = re.match(r"^(expected|substring)\s*:\s*(.*)$", line)
        if m_value:
            field_name, value = m_value.group(1), m_value.group(2)
            if any(cap and (cap in value or value in cap) for cap in captured_lines):
                continue
            values.append(f"{field_name}={truncate_text(display_text(value), MAX_FIELD_CHARS)}")
            continue

    parts: list[str] = []
    if reasons:
        parts.append(truncate_text(display_text(reasons[0]), MAX_FIELD_CHARS))
    if labels:
        # Prefer the literal assertion invocation line when present.
        call = next((label for label in labels if " " in label), labels[0])
        parts.append("assertion=" + truncate_text(display_text(call), MAX_FIELD_CHARS))
    for value in values:
        if len("; ".join(parts + [value])) > MAX_MESSAGE_CHARS:
            break
        parts.append(value)
    message = "; ".join(parts) if parts else "scenario failed"
    return truncate_text(message, MAX_MESSAGE_CHARS)


def result_message(result: CaseResult) -> str:
    if result.status == "failure":
        return allowed_assertion_fields(result.failure_text)
    if result.status == "error":
        return "errored result"
    if result.status == "skipped":
        return "skipped scenario"
    return ""


def summary_escape(value: str) -> str:
    escaped = display_text(value).replace("|", "\\|")
    return escaped


def write_summary(path: str, suite_path: str, report: Report) -> None:
    ordered = [d.name for d in report.declarations]
    seen = set(ordered)
    for name in report.results:
        if name not in seen:
            ordered.append(name)
            seen.add(name)
    lines = [
        f"## Test results: {summary_escape(suite_path)}",
        "",
        "| Scenario | Status | Assertion |",
        "| --- | --- | --- |",
    ]
    for name in ordered:
        result = report.results.get(name)
        status = result.status if result is not None else "missing"
        assertion = summary_escape(result_message(result)) if result is not None else ""
        lines.append(f"| {summary_escape(name)} | {status} | {assertion} |")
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
    for name, result in report.results.items():
        if result.status not in ("failure", "error"):
            continue
        if emitted >= effective_cap:
            break
        line = line_of.get(name)
        title = truncate_text(display_text(name), MAX_TITLE_CHARS)
        location = f"file={gh_escape_property(display_suite)}"
        if line:
            location += f",line={line}"
        location += f",title={gh_escape_property(title)}"
        message = gh_escape(truncate_text(result_message(result), MAX_MESSAGE_CHARS))
        print(f"::error {location}::{message}")
        emitted += 1
    failing = sum(1 for r in report.results.values() if r.status in ("failure", "error"))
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
        print(f"report.py: malformed or unreadable JUnit report: {exc}", file=sys.stderr)
        return 2

    cross_check(report, declarations, declared_duplicates)

    problems: list[str] = []
    if not declarations:
        problems.append("suite has no single-line literal @test declarations")
    if not report.results:
        problems.append("JUnit report contains no testcase results")
    if declared_duplicates:
        names = ", ".join(sorted(set(declared_duplicates)))
        problems.append(f"duplicate @test declarations: {names}")
    if report.duplicate_results:
        names = ", ".join(sorted(set(report.duplicate_results)))
        problems.append(f"duplicate JUnit testcase names: {names}")
    if report.missing_results:
        problems.append(f"declared scenarios with no JUnit result: {', '.join(report.missing_results)}")
    if report.unknown_results:
        problems.append(f"JUnit results with no matching @test declaration: {', '.join(report.unknown_results)}")
    for name, result in report.results.items():
        if result.status == "skipped":
            problems.append(f"scenario '{display_text(name)}' is skipped; this harness runs every scenario")
        elif result.status == "error":
            problems.append(f"scenario '{display_text(name)}' errored; this harness accepts only pass/failure")
    if report.malformed:
        problems.extend(report.malformed)

    failing = sum(1 for r in report.results.values() if r.status in ("failure", "error"))
    passing = sum(1 for r in report.results.values() if r.status == "pass")
    expected_runner_failure = failing > 0
    actual_runner_failure = args.runner_exit != 0
    if expected_runner_failure != actual_runner_failure:
        problems.append(
            f"runner exit status ({args.runner_exit}) does not agree with JUnit results "
            f"({failing} failing of {len(report.results)})"
        )

    print(
        f"report.py: suite={display_text(args.suite)} declared={len(declarations)} "
        f"reported={len(report.results)} passing={passing} failing={failing}"
    )
    for name, result in sorted(report.results.items()):
        line = ""
        for decl in declarations:
            if decl.name == name:
                line = f" line={decl.line}"
                break
        print(f"  [{result.status}]{line} {display_text(name)}")

    if summary_file:
        write_summary(summary_file, args.suite, report)

    if emit_annotations_flag and failing:
        emit_annotations(report, args.max_annotations, args.suite, annotations_used)

    if problems:
        print("report.py: FAIL", file=sys.stderr)
        for p in problems:
            print(f"  - {p}", file=sys.stderr)
        return 2

    print("report.py: OK")
    return args.runner_exit


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
