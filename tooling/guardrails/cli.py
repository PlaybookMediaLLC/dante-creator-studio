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

from tooling.guardrails.architecture_rules import run_architecture_rules  # noqa: E402
from tooling.guardrails.context import (  # noqa: E402
    build_agent_context,
    render_agent_context_markdown,
)
from tooling.guardrails.dashboard import generate_quality_dashboard  # noqa: E402
from tooling.guardrails.e2e_and_perf import run_e2e_suite  # noqa: E402
from tooling.guardrails.formal_verifier import run_formal_verification  # noqa: E402
from tooling.guardrails.impact import (  # noqa: E402
    analyze_impact,
    get_changed_files_from_git,
    write_dependency_graph,
)
from tooling.guardrails.mutation_runner import run_mutation_testing  # noqa: E402
from tooling.guardrails.registry import validate_registries  # noqa: E402
from tooling.guardrails.static_guardrails import (  # noqa: E402
    BUDGETS_PATH,
    REPO_ROOT,
    run_all_static_guardrails,
)
from tooling.guardrails.verification_integrity import run_verification_integrity  # noqa: E402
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


def _outcome_suite(outcome: Any, duration_s: float) -> dict[str, Any]:
    d = outcome.to_dict()
    return {
        "suite": d["name"],
        "passed": d["passed"],
        "duration_s": duration_s,
        "summary": d["summary"],
        "errors": d["errors"],
        "warnings": d["warnings"],
        "metrics": d["metrics"],
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="guardrails",
        description="Dante for Creators repository-wide safety, Golden Path protection, formal verification, E2E, and speed guardrails.",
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

    p_static = sub.add_parser("static", help="Run fast Tier 0 static safety, registry, ADR architecture & hygiene checks.")
    p_static.add_argument("--staged-only", action="store_true", help="Scan staged Git blobs only (for pre-commit).")

    sub.add_parser("registry", help="Validate canonical golden-paths.json, invariants.json & unregistered critical files.")
    sub.add_parser("arch", help="Run executable ADR mechanical architectural enforcement rules.")

    p_formal = sub.add_parser("formal", help="Run TLA+ TLC formal verification on valid & deliberately defective models.")
    p_formal.add_argument("--download-tlc", action="store_true", help="Allow SHA-256 verified download of tla2tools.jar if not cached.")
    p_formal.add_argument("--require-tlc", action="store_true", help="Fail if Java/TLC is unavailable instead of warning.")

    p_impact = sub.add_parser("impact", help="Analyze change impact, refresh dependency graph & select verification tier.")
    p_impact.add_argument("--base-ref", default=None, help="Git base ref to diff against (e.g. origin/master).")
    p_impact.add_argument("--files", nargs="*", default=None, help="Explicit list of relative file paths to analyze.")
    p_impact.add_argument("--write-graph", action="store_true", help="Write refreshed verification/dependency-graph.json.")
    p_impact.add_argument(
        "--github-output",
        default=None,
        help="Optional path (e.g. $GITHUB_OUTPUT) to write tier/macos/mutate CI routing outputs.",
    )

    p_context = sub.add_parser(
        "context",
        help="Emit a compact (<800-token) targeted pre-implementation context packet for specific files.",
    )
    p_context.add_argument("--files", nargs="*", default=None, help="Target relative file paths.")
    p_context.add_argument("--base-ref", default=None, help="Optional git base ref to derive changed files from.")
    p_context.add_argument("--format", choices=("markdown", "json"), default="markdown", help="Output format (default: markdown).")

    p_mutate = sub.add_parser("mutate", help="Run isolated-sandbox mutation testing across critical golden paths.")
    p_mutate.add_argument("--module", action="append", default=None, help="Restrict to specific mutation module(s).")
    p_mutate.add_argument("--mutant", action="append", default=None, help="Restrict to specific mutant ID(s).")
    p_mutate.add_argument("--base-ref", default=None, help="Restrict mutation run to modules impacted relative to git base ref.")
    p_mutate.add_argument("--ast", action="store_true", help="Also run automated Python AST mutant operators.")

    p_integrity = sub.add_parser("integrity", help="Verify anti-tamper protections & AGENTS.md preservation.")
    p_integrity.add_argument("--base-ref", default=None, help="Git base ref for diff-based anti-tamper checks.")

    sub.add_parser("evals", help="Validate 50-case agent judgment eval suite and run deterministic grader self-tests.")

    p_dash = sub.add_parser("dashboard", help="Generate engineering quality & verification posture dashboard.")
    p_dash.add_argument("--with-mutations", action="store_true", help="Execute full mutation suite for dashboard metrics.")
    p_dash.add_argument("--no-tlc", action="store_true", help="Skip TLC execution when generating dashboard.")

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
        help="Fast pre-push mode: static + registry + arch + integrity + web lint/depcruise/typecheck + Vitest unit/perf (skips Playwright E2E).",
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
            if not args.staged_only and (
                repo_root == REPO_ROOT.resolve()
                or (repo_root / "AGENTS.md").is_file()
                or (repo_root / "verification").is_dir()
                or (repo_root / "tooling" / "guardrails").is_dir()
            ):
                t1 = time.perf_counter()
                suites.append(_outcome_suite(validate_registries(repo_root), round(time.perf_counter() - t1, 2)))
                t2 = time.perf_counter()
                suites.append(_outcome_suite(run_architecture_rules(repo_root), round(time.perf_counter() - t2, 2)))
                t3 = time.perf_counter()
                suites.append(_outcome_suite(run_verification_integrity(repo_root), round(time.perf_counter() - t3, 2)))
        elif args.command == "registry":
            t0 = time.perf_counter()
            suites.append(_outcome_suite(validate_registries(repo_root), round(time.perf_counter() - t0, 2)))
        elif args.command == "arch":
            t0 = time.perf_counter()
            suites.append(_outcome_suite(run_architecture_rules(repo_root), round(time.perf_counter() - t0, 2)))
        elif args.command == "formal":
            t0 = time.perf_counter()
            outcome = run_formal_verification(
                repo_root=repo_root,
                allow_download=args.download_tlc,
                require_tlc=args.require_tlc,
            )
            suites.append(_outcome_suite(outcome, round(time.perf_counter() - t0, 2)))
        elif args.command == "impact":
            t0 = time.perf_counter()
            if args.write_graph:
                write_dependency_graph(repo_root)
            changed = list(args.files) if args.files is not None else (
                get_changed_files_from_git(args.base_ref, repo_root) if args.base_ref else []
            )
            impact_res = analyze_impact(changed, repo_root=repo_root)
            if args.github_output:
                gh_out = Path(args.github_output)
                gh_out.parent.mkdir(parents=True, exist_ok=True)
                impacted_gps = set(impact_res.get("impacted_golden_paths", []))
                run_mutate = bool(impact_res["tier"] >= 3 or ({"GP-08", "GP-09", "GP-10", "GP-11", "GP-12"} & impacted_gps))
                with gh_out.open("a", encoding="utf-8") as fh:
                    fh.write(f"tier={impact_res['tier']}\n")
                    fh.write(f"macos_ci_required={'true' if impact_res['macos_ci_required'] else 'false'}\n")
                    fh.write(f"run_mutations={'true' if run_mutate else 'false'}\n")
                    fh.write(f"impacted_golden_paths={','.join(sorted(impacted_gps))}\n")
            suites.append(
                {
                    "suite": "change_impact",
                    "passed": True,
                    "duration_s": round(time.perf_counter() - t0, 2),
                    "errors": [],
                    "impact": impact_res,
                }
            )
        elif args.command == "context":
            changed = list(args.files) if args.files is not None else (
                get_changed_files_from_git(args.base_ref, repo_root) if args.base_ref else []
            )
            ctx = build_agent_context(changed, repo_root=repo_root)
            if args.format == "json":
                print(json.dumps(ctx, indent=2))
            else:
                print(render_agent_context_markdown(ctx), end="")
            return 0
        elif args.command == "mutate":
            t0 = time.perf_counter()
            only_mods = set(args.module) if args.module else None
            selection_mode = "explicit" if only_mods else "full"
            if args.base_ref and not only_mods:
                changed = get_changed_files_from_git(args.base_ref, repo_root)
                imp = analyze_impact(changed, repo_root=repo_root)
                impacted_gps = set(imp.get("impacted_golden_paths", []))
                mut_cfg = json.loads((repo_root / "verification/mutation-config.json").read_text(encoding="utf-8"))
                selected = {
                    mod
                    for mod, mcfg in mut_cfg.get("module_baselines", {}).items()
                    if set(mcfg.get("golden_paths", [])) & impacted_gps
                }
                if selected:
                    only_mods = selected
                    selection_mode = "impact_filtered"
                else:
                    selection_mode = "full_fallback_no_impacted_modules"
            outcome = run_mutation_testing(
                repo_root=repo_root,
                only_modules=only_mods,
                only_mutant_ids=set(args.mutant) if args.mutant else None,
                include_ast_mutants=bool(args.ast),
            )
            outcome.metrics["selection_mode"] = selection_mode
            suites.append(_outcome_suite(outcome, round(time.perf_counter() - t0, 2)))
        elif args.command == "integrity":
            t0 = time.perf_counter()
            outcome = run_verification_integrity(repo_root=repo_root, base_ref=args.base_ref)
            suites.append(_outcome_suite(outcome, round(time.perf_counter() - t0, 2)))
        elif args.command == "evals":
            suites.append(
                _run_subprocess_check(
                    "agent_judgment_evals",
                    [sys.executable, "-B", "tooling/agent-evals/runner.py", "--validate-datasets", "--run-graders"],
                    repo_root,
                    timeout_s=120,
                )
            )
        elif args.command == "dashboard":
            t0 = time.perf_counter()
            dash = generate_quality_dashboard(
                repo_root=repo_root,
                run_mutations=args.with_mutations,
                run_tlc=not args.no_tlc,
                write_files=True,
            )
            m = dash["measured_guarantees"]
            dash_ok = (
                m["static_guardrails"]["passed"]
                and m["golden_path_registry"]["passed"]
                and m["architecture_rules"]["passed"]
                and m["verification_integrity"]["passed"]
                and (m["formal_tlc_verification"]["passed"] is not False)
                and (not m["mutation_testing"].get("executed") or m["mutation_testing"]["passed"])
            )
            suites.append(
                {
                    "suite": "quality_dashboard",
                    "passed": bool(dash_ok),
                    "duration_s": round(time.perf_counter() - t0, 2),
                    "errors": [] if dash_ok else ["One or more measured guarantees failed in quality dashboard."],
                    "dashboard": dash,
                }
            )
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
            if (
                repo_root == REPO_ROOT.resolve()
                or (repo_root / "AGENTS.md").is_file()
                or (repo_root / "verification").is_dir()
                or (repo_root / "tooling" / "guardrails").is_dir()
            ):
                t1 = time.perf_counter()
                suites.append(_outcome_suite(validate_registries(repo_root), round(time.perf_counter() - t1, 2)))
                t2 = time.perf_counter()
                suites.append(_outcome_suite(run_architecture_rules(repo_root), round(time.perf_counter() - t2, 2)))
                t3 = time.perf_counter()
                suites.append(_outcome_suite(run_verification_integrity(repo_root), round(time.perf_counter() - t3, 2)))

            web_ready = (repo_root / "web" / "node_modules").is_dir()
            web_build_passed = False
            if web_ready:
                suites.append(_run_subprocess_check("web_lint", ["npm", "--prefix", "web", "run", "lint"], repo_root))
                suites.append(_run_subprocess_check("web_depcruise", ["npm", "--prefix", "web", "run", "depcruise"], repo_root))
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
