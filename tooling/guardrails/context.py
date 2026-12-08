"""Compact Pre-Implementation Context Retriever (`cli.py context`).

Replaces reading ~28,000 tokens of raw registries (`golden-paths.json`,
`invariants.json`, `incidents.json`, `risk-inventory.json`, and 15 ADRs) with a
targeted, deterministic <800-token context packet scoped strictly to the files
an engineer or coding agent is about to modify.
"""

from __future__ import annotations

import json
from pathlib import Path
import re
from typing import Any

from .impact import analyze_impact
from .registry import load_golden_paths, load_invariants
from .static_guardrails import REPO_ROOT


def _normalize_repo_relpath(raw: str) -> str:
    cleaned = raw.strip().replace("\\", "/")
    cleaned = re.sub(r"^(?:\./)+", "", cleaned)
    return cleaned.lstrip("/")


def _load_json_if_exists(path: Path) -> dict[str, Any]:
    if not path.is_file():
        return {}
    try:
        parsed = json.loads(path.read_text(encoding="utf-8"))
        return parsed if isinstance(parsed, dict) else {}
    except Exception:
        return {}


def build_agent_context(
    target_files: list[str],
    repo_root: Path = REPO_ROOT,
) -> dict[str, Any]:
    """Build a compact structured context packet for the specified relative paths."""
    repo_root = repo_root.resolve()
    normalized_files = sorted(
        {norm for f in target_files if f and (norm := _normalize_repo_relpath(f))}
    )
    impact = analyze_impact(normalized_files, repo_root=repo_root)

    gp_doc = load_golden_paths(repo_root)
    inv_doc = load_invariants(repo_root)
    inc_doc = _load_json_if_exists(repo_root / "verification/incidents.json")
    risk_doc = _load_json_if_exists(repo_root / "verification/audit/risk-inventory.json")
    spec_doc = _load_json_if_exists(repo_root / "verification/specs/spec-map.json")

    impacted_gp_ids = set(impact.get("impacted_golden_paths", []))
    impacted_inv_ids = set(impact.get("impacted_invariants", []))
    impacted_spec_ids = set(impact.get("impacted_formal_specs", []))

    gps_summary: list[dict[str, Any]] = []
    adr_ids: set[str] = set()
    for gp in gp_doc.get("golden_paths", []):
        if gp.get("id") not in impacted_gp_ids:
            continue
        for adr in gp.get("adrs", []):
            adr_ids.add(str(adr))
        gps_summary.append(
            {
                "id": gp["id"],
                "name": gp["name"],
                "criticality": gp.get("criticality"),
                "owning_module": gp.get("owning_module"),
                "platform_execution": gp.get("platform_execution"),
            }
        )

    invariants_summary: list[dict[str, str]] = []
    for inv in inv_doc.get("invariants", []):
        if inv.get("id") not in impacted_inv_ids:
            continue
        invariants_summary.append(
            {
                "id": inv["id"],
                "title": inv["title"],
                "statement": inv["statement"],
            }
        )

    specs_summary: list[dict[str, Any]] = []
    for spec in spec_doc.get("specifications", []):
        if spec.get("id") not in impacted_spec_ids:
            continue
        specs_summary.append(
            {
                "id": spec["id"],
                "tla_file": spec["tla_file"],
                "conformance_tests": spec.get("conformance_tests", []),
            }
        )

    incidents_summary: list[dict[str, str]] = []
    for inc in inc_doc.get("incidents", []):
        if set(inc.get("golden_paths", [])) & impacted_gp_ids or set(inc.get("invariants", [])) & impacted_inv_ids:
            incidents_summary.append(
                {
                    "id": inc["id"],
                    "title": inc["title"],
                    "regression_test_file": inc["regression_test_file"],
                }
            )

    open_risks: list[dict[str, str]] = []
    for risk in risk_doc.get("risks", []):
        if risk.get("status") == "fixed":
            continue
        loc = str(risk.get("location", ""))
        if risk.get("golden_path") in impacted_gp_ids or any(f in loc for f in normalized_files):
            open_risks.append(
                {
                    "id": risk["id"],
                    "severity": risk.get("severity", "unknown"),
                    "location": loc,
                    "title": risk.get("title", ""),
                }
            )

    adr_files: list[str] = []
    adr_dir = repo_root / "docs/adr"
    if adr_dir.is_dir():
        for aid in sorted(adr_ids):
            matches = sorted(p.name for p in adr_dir.glob(f"{aid}-*.md"))
            adr_files.extend(f"docs/adr/{m}" for m in matches)

    return {
        "target_files": normalized_files,
        "tier": impact["tier"],
        "tier_reason": impact["tier_reason"],
        "macos_ci_required": impact["macos_ci_required"],
        "golden_paths": gps_summary,
        "invariants": invariants_summary,
        "formal_specs": specs_summary,
        "adrs": adr_files,
        "related_incidents": incidents_summary,
        "open_risks": open_risks,
        "recommended_commands": impact.get("recommended_commands", []),
    }


def render_agent_context_markdown(ctx: dict[str, Any]) -> str:
    """Render a concise (<800-token for targeted edits) Markdown briefing for agents."""
    lines: list[str] = [
        "# Targeted Pre-Implementation Context",
        "",
        f"- **Files:** {', '.join(f'`{f}`' for f in ctx['target_files']) or '(none)'}",
        f"- **Tier:** `{ctx['tier']}` — {ctx['tier_reason']}",
        f"- **macOS CI Required:** `{ctx['macos_ci_required']}`",
    ]

    if ctx["golden_paths"]:
        lines.extend(["", "## Impacted Golden Paths"])
        for gp in ctx["golden_paths"]:
            lines.append(f"- **{gp['id']}** ({gp['criticality']}, {gp['platform_execution']}): {gp['name']} (`{gp['owning_module']}`)")

    if ctx["invariants"]:
        lines.extend(["", "## Must-Preserve Invariants"])
        for inv in ctx["invariants"]:
            lines.append(f"- **{inv['id']} — {inv['title']}:** {inv['statement']}")

    if ctx["formal_specs"]:
        lines.extend(["", "## Formal Specs & Conformance"])
        for spec in ctx["formal_specs"]:
            tests = ", ".join(f"`{t}`" for t in spec["conformance_tests"])
            lines.append(f"- **{spec['id']}**: `{spec['tla_file']}` (tests: {tests})")

    if ctx["adrs"]:
        lines.extend(["", "## Applicable ADRs", "- " + ", ".join(f"`{a}`" for a in ctx["adrs"])])

    if ctx["open_risks"]:
        lines.extend(["", "## Open Risks on Impacted Paths"])
        for risk in ctx["open_risks"]:
            lines.append(f"- **{risk['id']}** ({risk['severity']}, `{risk['location']}`): {risk['title']}")

    if ctx["related_incidents"]:
        lines.extend(["", "## Historical Incident Regressions"])
        for inc in ctx["related_incidents"]:
            lines.append(f"- **{inc['id']}**: {inc['title']} (`{inc['regression_test_file']}`)")

    if ctx["recommended_commands"]:
        lines.extend(["", "## Required Verification Commands"])
        for cmd in ctx["recommended_commands"]:
            lines.append(f"- `{cmd}`")

    return "\n".join(lines) + "\n"
