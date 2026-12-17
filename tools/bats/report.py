#!/usr/bin/env python3
"""Validate a bats-core JUnit report against the suite's literal @test lines.

Reads a JUnit XML report produced by `bats --report-formatter junit` and the
.bats source file(s) that produced it. Cross-checks that every reported
scenario corresponds to exactly one single-line literal `@test "..." {`
declaration, that no declaration is missing, duplicated, skipped or errored,
and that the runner's own exit status agrees with the JUnit summary. Prints a
complete summary and, in CI, emits capped GitHub Actions annotations with the
literal declaration line number and separately encoded properties.

Usage:
    report.py --junit <path/to/report.xml> --suite <path/to/suite.bats> \
        --runner-exit <N> [--max-annotations N]
"""
from __future__ import annotations

import argparse
import re
import sys
import xml.etree.ElementTree as ET
from dataclasses import dataclass, field

AT_TEST_RE = re.compile(r'^@test\s+"((?:[^"\\]|\\.)*)"\s*\{\s*$')
DEFAULT_MAX_ANNOTATIONS = 10


@dataclass
class Declaration:
    name: str
    line: int


@dataclass
class CaseResult:
    name: str
    status: str  # pass | failure | error | skipped
    message: str = ""
    system_out: str = ""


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
    # GitHub Actions workflow-command escaping for message/property text.
    return (
        value.replace("%", "%25")
        .replace("\r", "%0D")
        .replace("\n", "%0A")
    )


def gh_escape_property(value: str) -> str:
    return gh_escape(value).replace(":", "%3A").replace(",", "%2C")


ALLOWLISTED_FIELDS = ("message",)


def parse_junit(junit_path: str) -> tuple[Report, dict]:
    report = Report()
    tree = ET.parse(junit_path)
    root = tree.getroot()
    suites = [root] if root.tag == "testsuite" else list(root.iter("testsuite"))
    totals = {"tests": 0, "failures": 0, "errors": 0, "skipped": 0}
    for suite in suites:
        for key in totals:
            try:
                totals[key] += int(suite.attrib.get(key, 0))
            except ValueError:
                report.malformed.append(f"testsuite attribute '{key}' is not an integer")
        for case in suite.findall("testcase"):
            name = case.attrib.get("name")
            if not name:
                report.malformed.append("<testcase> missing a name attribute")
                continue
            failure = case.find("failure")
            error = case.find("error")
            skipped = case.find("skipped")
            if sum(x is not None for x in (failure, error, skipped)) > 1:
                report.malformed.append(f"testcase '{name}' has more than one of failure/error/skipped")
                continue
            if error is not None:
                status = "error"
                message = error.attrib.get("message", "")
                system_out = error.text or ""
            elif skipped is not None:
                status = "skipped"
                message = skipped.attrib.get("message", "")
                system_out = ""
            elif failure is not None:
                status = "failure"
                message = failure.attrib.get("message", "")
                system_out_el = case.find("system-out")
                system_out = system_out_el.text if system_out_el is not None else (failure.text or "")
            else:
                status = "pass"
                message = ""
                system_out = ""

            if name in report.results:
                report.duplicate_results.append(name)
                continue
            report.results[name] = CaseResult(name=name, status=status, message=message or "", system_out=system_out or "")
    return report, totals


def cross_check(report: Report, declarations: list[Declaration], declared_duplicates: list[str]) -> None:
    report.declarations = declarations
    report.duplicate_declarations = declared_duplicates
    declared_names = {d.name for d in declarations}
    result_names = set(report.results.keys())

    report.missing_results = sorted(declared_names - result_names)
    report.unknown_results = sorted(result_names - declared_names)


def emit_annotations(report: Report, max_annotations: int, suite_path: str) -> int:
    line_of = {d.name: d.line for d in report.declarations}
    emitted = 0
    for name, result in report.results.items():
        if result.status not in ("failure", "error"):
            continue
        if emitted >= max_annotations:
            break
        line = line_of.get(name)
        location = f"file={suite_path}" + (f",line={line}" if line else "")
        message_field = gh_escape(result.message.strip() or f"{result.status} in {name}")
        props = f"title={gh_escape_property(name)}"
        print(f"::error {location},{props}::{message_field}")
        emitted += 1
    remaining = sum(1 for r in report.results.values() if r.status in ("failure", "error")) - emitted
    if remaining > 0:
        print(f"::notice ::{remaining} additional failing scenario(s) omitted from annotations (cap={max_annotations})")
    return emitted


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--junit", required=True)
    parser.add_argument("--suite", required=True, help="path to the .bats source that produced the report")
    parser.add_argument("--runner-exit", type=int, required=True)
    parser.add_argument("--max-annotations", type=int, default=DEFAULT_MAX_ANNOTATIONS)
    parser.add_argument("--ci", action="store_true", help="emit GitHub Actions annotations")
    args = parser.parse_args(argv)

    declarations, declared_duplicates = scan_declarations(args.suite)
    try:
        report, totals = parse_junit(args.junit)
    except ET.ParseError as exc:
        print(f"report.py: malformed JUnit XML: {exc}", file=sys.stderr)
        return 2

    cross_check(report, declarations, declared_duplicates)

    problems: list[str] = []
    if declared_duplicates:
        problems.append(f"duplicate @test declarations: {', '.join(sorted(set(declared_duplicates)))}")
    if report.duplicate_results:
        problems.append(f"duplicate JUnit testcase names: {', '.join(sorted(set(report.duplicate_results)))}")
    if report.missing_results:
        problems.append(f"declared scenarios with no JUnit result: {', '.join(report.missing_results)}")
    if report.unknown_results:
        problems.append(f"JUnit results with no matching @test declaration: {', '.join(report.unknown_results)}")
    for name, result in report.results.items():
        if result.status == "skipped":
            problems.append(f"scenario '{name}' is skipped; this harness runs every scenario")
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

    print(f"report.py: suite={args.suite} declared={len(declarations)} reported={len(report.results)} "
          f"passing={passing} failing={failing}")
    for name, result in sorted(report.results.items()):
        print(f"  [{result.status}] {name}")

    if args.ci and failing:
        emit_annotations(report, args.max_annotations, args.suite)

    if problems:
        print("report.py: FAIL", file=sys.stderr)
        for p in problems:
            print(f"  - {p}", file=sys.stderr)
        return 1

    print("report.py: OK")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
