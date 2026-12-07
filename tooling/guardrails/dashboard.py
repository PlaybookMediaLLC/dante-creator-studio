"""Machine-Generated Engineering Quality & Verification Posture Dashboard (`Section 23`).

Produces inspectable JSON (`verification/reports/quality-dashboard.json`) and
Markdown (`verification/reports/quality-dashboard.md`) reports clearly distinguishing:
- **Measured guarantees** (executed and passed on this runner)
- **Inferred / static coverage** (structural, static, or cross-platform registry guarantees)
- **Unverified / platform-limited behavior** (macOS-only suites not runnable on Linux, plus tracked open risks)
"""

from __future__ import annotations

from datetime import datetime, timezone
import json
from pathlib import Path
import time
from typing import Any

from .architecture_rules import run_architecture_rules
from .formal_verifier import run_formal_verification
from .impact import analyze_impact, build_dependency_graph
from .mutation_runner import run_mutation_testing
from .registry import load_golden_paths, load_invariants, validate_registries
from .static_guardrails import REPO_ROOT, run_all_static_guardrails
from .verification_integrity import run_verification_integrity

DASHBOARD_JSON_REL = "verification/reports/quality-dashboard.json"
DASHBOARD_MD_REL = "verification/reports/quality-dashboard.md"


def _evaluate_impact_accuracy(repo_root: Path) -> dict[str, Any]:
    """Run deterministic probe changes against impact.py to verify selection accuracy."""
    probes = [
        ("shared_url_policy", ["web/src/server/urlPolicy.ts"], {"GP-09"}, 2),
        ("unrelated_readme", ["README.md"], set(), 0),
        ("verification_infra", ["tooling/guardrails/budgets.json"], {"GP-12"}, 3),
        ("unknown_code_file", ["scripts/unmapped_probe.sh"], None, 3),
    ]
    passed = 0
    details: list[dict[str, Any]] = []
    for name, files, expected_gps, expected_tier in probes:
        res = analyze_impact(files, repo_root=repo_root)
        gp_ok = True if expected_gps is None else expected_gps.issubset(set(res["impacted_golden_paths"]))
        tier_ok = res["tier"] == expected_tier
        ok = gp_ok and tier_ok
        if ok:
            passed += 1
        details.append(
            {
                "probe": name,
                "expected_tier": expected_tier,
                "actual_tier": res["tier"],
                "impacted_golden_paths": res["impacted_golden_paths"],
                "passed": ok,
            }
        )
    return {
        "probes_passed": passed,
        "probes_total": len(probes),
        "accuracy_percent": round((passed / len(probes)) * 100.0, 2),
        "details": details,
    }


def generate_quality_dashboard(
    repo_root: Path = REPO_ROOT,
    *,
    run_mutations: bool = False,
    run_tlc: bool = True,
    write_files: bool = True,
) -> dict[str, Any]:
    t0 = time.perf_counter()

    gp_doc = load_golden_paths(repo_root)
    inv_doc = load_invariants(repo_root)
    golden_paths = gp_doc.get("golden_paths", [])
    invariants = inv_doc.get("invariants", [])

    incidents_path = repo_root / "verification/incidents.json"
    incidents = json.loads(incidents_path.read_text(encoding="utf-8")).get("incidents", []) if incidents_path.is_file() else []

    risks_path = repo_root / "verification/audit/risk-inventory.json"
    risks = json.loads(risks_path.read_text(encoding="utf-8")).get("risks", []) if risks_path.is_file() else []

    t_s = time.perf_counter()
    static_res = run_all_static_guardrails(repo_root=repo_root)
    static_dur = round(time.perf_counter() - t_s, 2)

    t_r = time.perf_counter()
    reg_res = validate_registries(repo_root=repo_root)
    reg_dur = round(time.perf_counter() - t_r, 2)

    t_a = time.perf_counter()
    arch_res = run_architecture_rules(repo_root=repo_root)
    arch_dur = round(time.perf_counter() - t_a, 2)

    t_i = time.perf_counter()
    integrity_res = run_verification_integrity(repo_root=repo_root)
    integrity_dur = round(time.perf_counter() - t_i, 2)

    t_f = time.perf_counter()
    formal_res = run_formal_verification(repo_root=repo_root, require_tlc=False) if run_tlc else None
    formal_dur = round(time.perf_counter() - t_f, 2) if run_tlc else 0.0

    mut_res = None
    mut_dur = 0.0
    if run_mutations:
        t_m = time.perf_counter()
        mut_res = run_mutation_testing(repo_root=repo_root)
        mut_dur = round(time.perf_counter() - t_m, 2)

    dep_graph = build_dependency_graph(repo_root)
    impact_accuracy = _evaluate_impact_accuracy(repo_root)

    missing_specs = [gp["id"] for gp in golden_paths if not gp.get("specifications")]
    missing_e2e = [gp["id"] for gp in golden_paths if not gp.get("tests", {}).get("e2e")]
    protected_gps = [
        gp["id"]
        for gp in golden_paths
        if gp.get("specifications") and gp.get("tests", {}).get("unit") and gp.get("tests", {}).get("e2e") and gp.get("invariants")
    ]
    invs_with_pos_neg = [
        inv["id"]
        for inv in invariants
        if inv.get("positive_verification") and inv.get("negative_verification")
    ]
    macos_only_gps = [gp["id"] for gp in golden_paths if gp.get("platform_execution") == "macos"]
    open_risks = [r for r in risks if r.get("status") != "fixed"]
    fixed_risks = [r for r in risks if r.get("status") == "fixed"]

    report: dict[str, Any] = {
        "schema_version": 1,
        "generated_at_utc": datetime.now(timezone.utc).isoformat(),
        "total_generation_duration_s": round(time.perf_counter() - t0, 2),
        "posture_summary": {
            "registered_golden_paths": len(golden_paths),
            "protected_golden_paths": len(protected_gps),
            "missing_specifications": missing_specs,
            "missing_e2e_coverage": missing_e2e,
            "business_invariants_total": len(invariants),
            "business_invariants_pos_neg_covered": len(invs_with_pos_neg),
            "known_regression_scenarios_registered": len(incidents),
            "architectural_violations": len(arch_res.errors),
            "verification_integrity_violations": len(integrity_res.errors),
            "unprotected_critical_files": reg_res.metrics.get("unregistered_critical_files", []),
            "dependency_graph_nodes": dep_graph["node_count"],
            "dependency_graph_edges": dep_graph["edge_count"],
            "change_impact_analysis_accuracy_percent": impact_accuracy["accuracy_percent"],
            "flaky_tests_detected": None,
            "performance_budget_violations": None,
            "unmeasured_metrics_note": "Run `cli.py e2e --with-perf` and `cli.py web-budgets` for live latency & bundle measurements.",
        },
        "measured_guarantees": {
            "static_guardrails": {"passed": static_res["passed"], "duration_s": static_dur, "errors": static_res["error_count"]},
            "golden_path_registry": {"passed": reg_res.passed, "duration_s": reg_dur, "errors": len(reg_res.errors)},
            "architecture_rules": {"passed": arch_res.passed, "duration_s": arch_dur, "errors": len(arch_res.errors)},
            "verification_integrity": {"passed": integrity_res.passed, "duration_s": integrity_dur, "errors": len(integrity_res.errors)},
            "formal_tlc_verification": (
                {
                    "executed": formal_res.metrics.get("tlc_executed", False),
                    "passed": formal_res.passed,
                    "duration_s": formal_dur,
                    "spec_count": formal_res.metrics.get("spec_count", 0),
                    "specs": formal_res.metrics.get("specs", []),
                }
                if formal_res is not None
                else {"executed": False, "passed": None, "duration_s": 0.0}
            ),
            "mutation_testing": (
                {
                    "executed": True,
                    "passed": mut_res.passed,
                    "duration_s": mut_dur,
                    "overall_score_percent": mut_res.metrics.get("overall_score_percent", 0.0),
                    "killed_mutants": mut_res.metrics.get("killed_mutants", 0),
                    "total_mutants": mut_res.metrics.get("total_mutants", 0),
                    "surviving_mutants": mut_res.metrics.get("surviving_mutants", 0),
                    "module_scores": mut_res.metrics.get("module_scores", {}),
                }
                if mut_res is not None
                else {"executed": False, "note": "Run `cli.py dashboard --with-mutations` or `cli.py mutate` to measure live mutation scores."}
            ),
            "change_impact_probes": impact_accuracy,
        },
        "inferred_or_static_coverage": {
            "swift_static_concurrency_and_purity_files_scanned": next(
                (c["metrics"].get("swift_files_scanned", 0) for c in static_res.get("checks", []) if c["name"] == "swift_safety_and_concurrency"),
                0,
            ),
            "macos_ci_verified_golden_paths": macos_only_gps,
            "note": "macOS/iOS native Swift runtime tests (`TextreamTests`, `TextreamiOSTests`, `benchmarks/speech-tracking -check`) are enforced by GitHub Actions macos-26 runners and cannot execute natively on Linux.",
        },
        "unverified_and_unresolved_gaps": {
            "fixed_audit_risks_count": len(fixed_risks),
            "open_risks_count": len(open_risks),
            "open_risks": open_risks,
        },
    }

    if write_files:
        json_out = repo_root / DASHBOARD_JSON_REL
        md_out = repo_root / DASHBOARD_MD_REL
        json_out.parent.mkdir(parents=True, exist_ok=True)
        json_out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
        md_out.write_text(render_dashboard_markdown(report), encoding="utf-8")

    return report


def render_dashboard_markdown(report: dict[str, Any]) -> str:
    s = report["posture_summary"]
    m = report["measured_guarantees"]
    u = report["unverified_and_unresolved_gaps"]
    mut = m["mutation_testing"]
    tlc = m["formal_tlc_verification"]

    lines = [
        "# Engineering Quality & Verification Posture Dashboard",
        "",
        f"- **Generated (UTC):** `{report['generated_at_utc']}`",
        f"- **Registered / Protected Golden Paths:** `{s['protected_golden_paths']} / {s['registered_golden_paths']}`",
        f"- **Business Invariants (Pos + Neg Verified):** `{s['business_invariants_pos_neg_covered']} / {s['business_invariants_total']}`",
        f"- **Registered Incident Regressions:** `{s['known_regression_scenarios_registered']}`",
        f"- **Unprotected Critical Files:** `{len(s['unprotected_critical_files'])}`",
        f"- **Architectural Violations:** `{s['architectural_violations']}`",
        f"- **Verification Integrity Violations:** `{s['verification_integrity_violations']}`",
        f"- **Dependency Graph:** `{s['dependency_graph_nodes']}` nodes, `{s['dependency_graph_edges']}` edges",
        f"- **Change-Impact Analysis Accuracy:** `{s['change_impact_analysis_accuracy_percent']}%`",
        "",
        "## 1. Measured Guarantees (Executed Live)",
        "",
        "| Check | Status | Duration | Details |",
        "| --- | --- | --- | --- |",
        f"| Static Guardrails | **{'PASS' if m['static_guardrails']['passed'] else 'FAIL'}** | `{m['static_guardrails']['duration_s']}s` | `{m['static_guardrails']['errors']}` error(s) |",
        f"| Golden Path Registry | **{'PASS' if m['golden_path_registry']['passed'] else 'FAIL'}** | `{m['golden_path_registry']['duration_s']}s` | `{m['golden_path_registry']['errors']}` error(s) |",
        f"| Architectural ADR Rules | **{'PASS' if m['architecture_rules']['passed'] else 'FAIL'}** | `{m['architecture_rules']['duration_s']}s` | `{m['architecture_rules']['errors']}` violation(s) |",
        f"| Verification Integrity & AGENTS.md | **{'PASS' if m['verification_integrity']['passed'] else 'FAIL'}** | `{m['verification_integrity']['duration_s']}s` | `{m['verification_integrity']['errors']}` violation(s) |",
        f"| Formal TLA+ (TLC) | **{'PASS' if tlc.get('passed') else 'SKIP/FAIL'}** | `{tlc.get('duration_s', 0)}s` | Executed=`{tlc.get('executed')}`, Specs=`{tlc.get('spec_count', 0)}` |",
    ]
    if mut.get("executed"):
        lines.append(
            f"| Mutation Testing | **{'PASS' if mut['passed'] else 'FAIL'}** | `{mut['duration_s']}s` | "
            f"`{mut['killed_mutants']}/{mut['total_mutants']}` killed (`{mut['overall_score_percent']}%`, `{mut['surviving_mutants']}` surviving) |"
        )
    else:
        lines.append("| Mutation Testing | *Not run in fast mode* | `0s` | Run `cli.py mutate` or `cli.py dashboard --with-mutations` |")

    lines.extend(
        [
            "",
            "## 2. Inferred / Platform-Gated Coverage",
            "",
            f"- Swift static concurrency & cross-platform purity scanned: `{report['inferred_or_static_coverage']['swift_static_concurrency_and_purity_files_scanned']}` Swift files.",
            f"- macOS-runner-only Golden Paths (`xcodebuild` / `speech-tracking`): `{', '.join(report['inferred_or_static_coverage']['macos_ci_verified_golden_paths'])}`.",
            "",
            "## 3. Unverified Behavior & Prioritized Open Risks",
            "",
            f"- Audit risks fixed in this initiative: `{u['fixed_audit_risks_count']}`",
            f"- Remaining open/platform-limited risks: `{u['open_risks_count']}`",
            "",
            "| Risk ID | Severity | Golden Path | Status | Summary |",
            "| --- | --- | --- | --- | --- |",
        ]
    )
    for r in u["open_risks"]:
        lines.append(f"| `{r['id']}` | `{r['severity']}` | `{r['golden_path']}` | `{r['status']}` | {r['title']} |")

    return "\n".join(lines) + "\n"
