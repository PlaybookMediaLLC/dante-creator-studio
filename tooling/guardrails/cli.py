#!/usr/bin/env python3
"""Unified CLI orchestrator for Dante for Creators repository guardrails.

Subcommands:
  static       Fast (<3s) static safety, concurrency, security, schema, workflow & hygiene checks.
  web-budgets  Production web bundle size, font weight & static asset weight budget enforcement.
  e2e          Live Playwright E2E + SSR speed/burst + Web Vitals + embedded server E2E & 50k-word speed.
  all          Full end-to-end guardrail suite (supports --fast for rapid vibe-coding verification).
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import subprocess
import sys
import time
from typing import Any

# Support direct execution (`python3 tooling/guardrails/cli.py ...`) as well as module import.
_REPO_ROOT = Path(__file__).resolve().parents[2]
if str(_REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(_REPO_ROOT))

from tooling.guardrails.e2e_and_perf import run_e2e_suite  # noqa: E402
from tooling.guardrails.static_guardrails import (  # noqa: E402
    BUDGETS_PATH,
    REPO_ROOT,
    run_all_static_guardrails,
)
from tooling.guardrails.web_budgets import check_web_bundle_budgets  # noqa: E402


def _run_subprocess_check(
    name: str,
    cmd: list[str],
    cwd: Path,
    timeout_s: int = 300,
) -> dict[str, Any]:
    t0 = time.perf_counter()
    try:
        proc = subprocess.run(
            cmd,
            cwd=str(cwd),
            capture_output=True,
            text=True,
            check=False,
            timeout=timeout_s,
        )
    except FileNotFoundError as exc:
        return {
            "suite": name,
            "command": " ".join(cmd),
            "passed": False,
            "duration_s": round(time.perf_counter() - t0, 2),
            "errors": [f"Required executable not found for `{' '.join(cmd)}`: {exc}"],
        }
    except subprocess.TimeoutExpired:
        return {
            "suite": name,
            "command": " ".join(cmd),
            "passed": False,
            "duration_s": round(time.perf_counter() - t0, 2),
            "errors": [f"`{' '.join(cmd)}` timed out after {timeout_s}s."],
        }
    duration_s = round(time.perf_counter() - t0, 2)
    passed = proc.returncode == 0
    errors: list[str] = []
    if not passed:
        tail = "\n".join((proc.stdout + "\n" + proc.stderr).strip().splitlines()[-25:])
        errors.append(f"`{' '.join(cmd)}` exited with code {proc.returncode}:\n{tail}")
    return {
        "suite": name,
        "command": " ".join(cmd),
        "passed": passed,
        "duration_s": duration_s,
        "errors": errors,
    }


def _collect_all_errors(report: dict[str, Any]) -> list[str]:
    all_errors: list[str] = []
    for item in report.get("suites", []):
        for err in item.get("errors", []):
            all_errors.append(f"[{item.get('suite')}] {err}")
        for chk in item.get("checks", []):
            for err in chk.get("errors", []):
                all_errors.append(f"[{item.get('suite')}/{chk.get('name')}] {err}")
    return all_errors


def render_markdown_scorecard(report: dict[str, Any]) -> str:
    """Format a guardrail run report into a concise GitHub Step Summary Markdown scorecard."""
    overall = "PASSED" if report.get("passed") else "FAILED"
    lines = [
        f"## Guardrails Scorecard — **{overall}**",
        "",
        f"- **Mode:** `{report.get('mode', 'unknown')}`",
        f"- **Timestamp (UTC):** `{report.get('timestamp_utc', '')}`",
        f"- **Total duration:** `{report.get('duration_s', 0)}s`",
        "",
        "| Suite | Status | Duration | Details |",
        "| --- | --- | --- | --- |",
    ]

    for item in report.get("suites", []):
        suite = item.get("suite", "unknown")
        status = "PASS" if item.get("passed") else "FAIL"
        dur = f"{item.get('duration_s', 0)}s" if "duration_s" in item else "-"
        errs = item.get("errors", [])
        if not errs and "checks" in item:
            errs = [e for c in item["checks"] for e in c.get("errors", [])]
        detail = f"{len(errs)} error(s)" if errs else "All checks within budget"
        lines.append(f"| `{suite}` | **{status}** | {dur} | {detail} |")

    all_errors = _collect_all_errors(report)
    if all_errors:
        lines.extend(["", "### Failures", ""])
        for err in all_errors[:30]:
            first_line = err.splitlines()[0]
            lines.append(f"- {first_line}")

    return "\n".join(lines) + "\n"


def _emit_outputs(
    report: dict[str, Any],
    json_out: str | None,
    markdown_summary: str | None,
    append_summary: bool = False,
    quiet_on_pass: bool = False,
) -> None:
    payload = json.dumps(report, indent=2)
    if quiet_on_pass:
        if not report.get("passed"):
            for err in _collect_all_errors(report):
                print(f"[guardrails] ERROR: {err}", file=sys.stderr)
    else:
        print(payload)

    if json_out:
        out_path = Path(json_out)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(payload + "\n", encoding="utf-8")
    if markdown_summary:
        md_path = Path(markdown_summary)
        md_path.parent.mkdir(parents=True, exist_ok=True)
        md_text = render_markdown_scorecard(report)
        if append_summary:
            with md_path.open("a", encoding="utf-8") as fh:
                fh.write("\n" + md_text)
        else:
            md_path.write_text(md_text, encoding="utf-8")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="guardrails",
        description="Dante for Creators repository-wide safety, E2E, speed, and query performance guardrails.",
    )
    parser.add_argument("--repo-root", default=str(REPO_ROOT), help="Path to repository root.")
    parser.add_argument("--budgets", default=str(BUDGETS_PATH), help="Path to budgets.json.")
    parser.add_argument("--json-out", default=None, help="Optional path to write full JSON report.")
    parser.add_argument(
        "--markdown-summary",
        default=None,
        help="Optional path to write Markdown scorecard.",
    )
    parser.add_argument(
        "--append-summary",
        action="store_true",
        help="Append to --markdown-summary instead of overwriting (safe for $GITHUB_STEP_SUMMARY).",
    )
    parser.add_argument(
        "--quiet-on-pass",
        action="store_true",
        help="Suppress JSON stdout when all checks pass; emit concise errors to stderr on failure (ideal for git hooks).",
    )

    sub = parser.add_subparsers(dest="command", required=True)

    p_static = sub.add_parser("static", help="Run fast static safety, concurrency, security, schema & hygiene checks.")
    p_static.add_argument("--staged-only", action="store_true", help="Scan staged Git blobs only (for pre-commit).")

    sub.add_parser("web-budgets", help="Verify web production bundle size, font & static asset weight budgets.")

    p_e2e = sub.add_parser("e2e", help="Run real-browser Playwright E2E and speed benchmarks.")
    p_e2e.add_argument(
        "--with-perf",
        action="store_true",
        default=True,
        help="Enforce SSR latency, burst, Web Vitals, and 50k-word speed budgets (default: true).",
    )
    p_e2e.add_argument(
        "--no-perf",
        action="store_false",
        dest="with_perf",
        help="Skip strict timing thresholds while still asserting functional E2E correctness.",
    )

    p_all = sub.add_parser("all", help="Run unified repository guardrails suite.")
    p_all.add_argument(
        "--fast",
        action="store_true",
        help="Fast pre-push mode: static guardrails + web typecheck + Vitest unit/perf (skips Playwright E2E).",
    )
    p_all.add_argument(
        "--skip-python-tests",
        action="store_true",
        help="Skip running unittest discovery (useful when invoked from inside unittest).",
    )

    args = parser.parse_args(argv)
    repo_root = Path(args.repo_root).resolve()
    budgets_path = Path(args.budgets).resolve()
    started = time.perf_counter()
    suites: list[dict[str, Any]] = []

    try:
        if args.command == "static":
            t0 = time.perf_counter()
            res = run_all_static_guardrails(
                repo_root=repo_root,
                budgets_path=budgets_path,
                staged_only=args.staged_only,
            )
            res["duration_s"] = round(time.perf_counter() - t0, 2)
            suites.append(res)
        elif args.command == "web-budgets":
            t0 = time.perf_counter()
            res = check_web_bundle_budgets(repo_root=repo_root, budgets_path=budgets_path)
            res["duration_s"] = round(time.perf_counter() - t0, 2)
            suites.append(res)
        elif args.command == "e2e":
            t0 = time.perf_counter()
            res = run_e2e_suite(
                repo_root=repo_root,
                budgets_path=budgets_path,
                with_perf=args.with_perf,
            )
            res["duration_s"] = round(time.perf_counter() - t0, 2)
            suites.append(res)
        elif args.command == "all":
            t0 = time.perf_counter()
            static_res = run_all_static_guardrails(repo_root=repo_root, budgets_path=budgets_path)
            static_res["duration_s"] = round(time.perf_counter() - t0, 2)
            suites.append(static_res)

            web_ready = (repo_root / "web" / "node_modules").is_dir()
            web_build_passed = False
            if web_ready:
                suites.append(_run_subprocess_check("web_typecheck", ["npm", "--prefix", "web", "run", "typecheck"], repo_root))
                suites.append(_run_subprocess_check("web_vitest_and_query_perf", ["npm", "--prefix", "web", "run", "test"], repo_root))
                if not args.fast:
                    build_res = _run_subprocess_check("web_build", ["npm", "--prefix", "web", "run", "build"], repo_root)
                    suites.append(build_res)
                    web_build_passed = bool(build_res["passed"])
                    if web_build_passed:
                        t_b = time.perf_counter()
                        wb_res = check_web_bundle_budgets(repo_root=repo_root, budgets_path=budgets_path)
                        wb_res["duration_s"] = round(time.perf_counter() - t_b, 2)
                        suites.append(wb_res)
            else:
                suites.append(
                    {
                        "suite": "web_checks",
                        "passed": False,
                        "duration_s": 0.0,
                        "errors": ["web/node_modules missing. Run `npm --prefix web ci` first."],
                    }
                )

            if not args.fast:
                if not args.skip_python_tests:
                    suites.append(
                        _run_subprocess_check(
                            "python_unit_tests",
                            [sys.executable, "-B", "-m", "unittest", "discover", "-s", "tests", "-p", "test_*.py", "-v"],
                            repo_root,
                            timeout_s=600,
                        )
                    )
                if web_build_passed:
                    t_e = time.perf_counter()
                    e2e_res = run_e2e_suite(repo_root=repo_root, budgets_path=budgets_path, with_perf=True)
                    e2e_res["duration_s"] = round(time.perf_counter() - t_e, 2)
                    suites.append(e2e_res)
                else:
                    suites.append(
                        {
                            "suite": "e2e_and_perf",
                            "passed": False,
                            "duration_s": 0.0,
                            "errors": ["Skipped E2E because web build did not succeed."],
                        }
                    )
    except Exception as exc:
        suites.append(
            {
                "suite": args.command,
                "passed": False,
                "duration_s": round(time.perf_counter() - started, 2),
                "errors": [f"Unhandled error in guardrails `{args.command}`: {exc}"],
            }
        )

    passed = bool(suites) and all(s.get("passed", False) for s in suites)
    report = {
        "mode": f"{args.command}{':fast' if getattr(args, 'fast', False) else ''}",
        "passed": passed,
        "timestamp_utc": datetime.now(timezone.utc).isoformat(),
        "duration_s": round(time.perf_counter() - started, 2),
        "suites": suites,
    }
    _emit_outputs(
        report,
        args.json_out,
        args.markdown_summary,
        append_summary=args.append_summary,
        quiet_on_pass=args.quiet_on_pass,
    )
    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
