"""Canonical Golden Path & Business Invariant Registry Validator (`ADR-002`, `ADR-004`).

Prevents `verification/golden-paths.json` and `verification/invariants.json` from
drifting out of sync with the application by mechanically checking:
- Schema structure and unique IDs
- Zero duplicate canonical file ownership across golden paths
- Existence of every referenced implementation file, protected file, dependency,
  specification, ADR, invariant, and unit/integration/contract/E2E test
- Positive and negative verification requirements on every invariant
- Unregistered critical implementation detection across critical source globs
"""

from __future__ import annotations

import fnmatch
import json
from pathlib import Path
from typing import Any

from .static_guardrails import CheckOutcome, REPO_ROOT

GOLDEN_PATHS_REL = "verification/golden-paths.json"
INVARIANTS_REL = "verification/invariants.json"

REQUIRED_GP_FIELDS: tuple[str, ...] = (
    "id",
    "name",
    "description",
    "criticality",
    "owning_module",
    "entry_points",
    "canonical_implementation",
    "protected_files",
    "transitive_dependencies",
    "persistence_models",
    "invariants",
    "specifications",
    "tests",
    "security_requirements",
    "performance_requirements",
    "adrs",
    "required_ci_checks",
)
REQUIRED_TEST_LAYERS: tuple[str, ...] = ("unit", "integration", "contract", "e2e")
ALLOWED_CRITICALITIES: frozenset[str] = frozenset({"critical", "high", "medium"})


def load_golden_paths(repo_root: Path = REPO_ROOT) -> dict[str, Any]:
    path = repo_root / GOLDEN_PATHS_REL
    data: dict[str, Any] = json.loads(path.read_text(encoding="utf-8"))
    return data


def load_invariants(repo_root: Path = REPO_ROOT) -> dict[str, Any]:
    path = repo_root / INVARIANTS_REL
    data: dict[str, Any] = json.loads(path.read_text(encoding="utf-8"))
    return data


def _resolve_adr_exists(repo_root: Path, adr_id: str) -> bool:
    adr_dir = repo_root / "docs/adr"
    if not adr_dir.is_dir():
        return False
    return any(p.name.startswith(f"{adr_id}-") and p.suffix == ".md" for p in adr_dir.iterdir())


def _discover_matching_files(repo_root: Path, globs: list[str], exclusions: set[str]) -> list[str]:
    matched: set[str] = set()
    for pattern in globs:
        # Support both `**` and single-level glob patterns deterministically.
        for candidate in repo_root.glob(pattern):
            if not candidate.is_file():
                continue
            rel = candidate.relative_to(repo_root).as_posix()
            if "node_modules/" in rel or "/.git/" in rel or rel.startswith(".git/"):
                continue
            if any(fnmatch.fnmatch(rel, ex) for ex in exclusions):
                continue
            matched.add(rel)
    return sorted(matched)


def validate_registries(repo_root: Path = REPO_ROOT) -> CheckOutcome:
    """Validate golden-paths.json, invariants.json, cross-references, and unregistered critical files."""
    errors: list[str] = []
    warnings: list[str] = []

    gp_path = repo_root / GOLDEN_PATHS_REL
    inv_path = repo_root / INVARIANTS_REL
    if not gp_path.is_file():
        return CheckOutcome(
            name="golden_path_registry",
            passed=False,
            summary="Missing verification/golden-paths.json.",
            errors=[f"[ADR-002] Missing canonical registry `{GOLDEN_PATHS_REL}`."],
        )
    if not inv_path.is_file():
        return CheckOutcome(
            name="golden_path_registry",
            passed=False,
            summary="Missing verification/invariants.json.",
            errors=[f"[ADR-004] Missing invariant registry `{INVARIANTS_REL}`."],
        )

    try:
        gp_doc = json.loads(gp_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return CheckOutcome(
            name="golden_path_registry",
            passed=False,
            summary=f"Invalid JSON in {GOLDEN_PATHS_REL}.",
            errors=[f"[ADR-002] {GOLDEN_PATHS_REL} invalid JSON: {exc}"],
        )

    try:
        inv_doc = json.loads(inv_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        return CheckOutcome(
            name="golden_path_registry",
            passed=False,
            summary=f"Invalid JSON in {INVARIANTS_REL}.",
            errors=[f"[ADR-004] {INVARIANTS_REL} invalid JSON: {exc}"],
        )

    invariants = inv_doc.get("invariants", [])
    if not isinstance(invariants, list) or not invariants:
        errors.append(f"[ADR-004] {INVARIANTS_REL}: `invariants` must be a non-empty list.")
        invariants = []

    invariant_ids: set[str] = set()
    for idx, inv in enumerate(invariants):
        iid = inv.get("id", "")
        if not isinstance(iid, str) or not iid.startswith("INV-"):
            errors.append(f"[ADR-004] {INVARIANTS_REL}: invariants[{idx}] has invalid id `{iid}`.")
            continue
        if iid in invariant_ids:
            errors.append(f"[ADR-004] {INVARIANTS_REL}: duplicate invariant id `{iid}`.")
        invariant_ids.add(iid)

        for key in ("title", "statement", "bypass_proof"):
            if not isinstance(inv.get(key), str) or not inv[key].strip():
                errors.append(f"[ADR-004] {iid}: missing non-empty `{key}`.")
        for key in ("enforcement_layers", "golden_paths", "positive_verification", "negative_verification"):
            vals = inv.get(key)
            if not isinstance(vals, list) or not vals:
                errors.append(f"[ADR-004] {iid}: `{key}` must be a non-empty list.")
                continue
            if key in ("positive_verification", "negative_verification"):
                for ref in vals:
                    if not (repo_root / ref).exists():
                        errors.append(f"[ADR-004] {iid}: `{key}` references missing path `{ref}`.")

    golden_paths = gp_doc.get("golden_paths", [])
    if not isinstance(golden_paths, list) or not golden_paths:
        errors.append(f"[ADR-002] {GOLDEN_PATHS_REL}: `golden_paths` must be a non-empty list.")
        golden_paths = []

    gp_ids: set[str] = set()
    canonical_owner_by_file: dict[str, str] = {}
    all_registered_files: set[str] = set()

    for idx, gp in enumerate(golden_paths):
        gid = gp.get("id", f"index-{idx}")
        if not isinstance(gid, str) or not gid.startswith("GP-"):
            errors.append(f"[ADR-002] {GOLDEN_PATHS_REL}: golden_paths[{idx}] has invalid id `{gid}`.")
            continue
        if gid in gp_ids:
            errors.append(f"[ADR-002] {GOLDEN_PATHS_REL}: duplicate golden path id `{gid}`.")
        gp_ids.add(gid)

        for req_field in REQUIRED_GP_FIELDS:
            if req_field not in gp:
                errors.append(f"[ADR-002] {gid}: missing required field `{req_field}`.")

        crit = gp.get("criticality")
        if crit not in ALLOWED_CRITICALITIES:
            errors.append(f"[ADR-002] {gid}: invalid criticality `{crit}` (expected one of {sorted(ALLOWED_CRITICALITIES)}).")

        canon = gp.get("canonical_implementation", [])
        if not isinstance(canon, list) or not canon:
            errors.append(f"[ADR-002] {gid}: `canonical_implementation` must be a non-empty list.")
        else:
            for rel in canon:
                if rel in canonical_owner_by_file:
                    errors.append(
                        f"[ADR-002] Duplicate canonical ownership of `{rel}` between "
                        f"`{canonical_owner_by_file[rel]}` and `{gid}`. Assign one authoritative owner."
                    )
                else:
                    canonical_owner_by_file[rel] = gid
                all_registered_files.add(rel)
                if not (repo_root / rel).exists():
                    errors.append(f"[ADR-002] {gid}: canonical implementation file missing: `{rel}`.")

        for list_field in ("protected_files", "transitive_dependencies", "specifications"):
            entries = gp.get(list_field, [])
            if not isinstance(entries, list) or not entries:
                errors.append(f"[ADR-002] {gid}: `{list_field}` must be a non-empty list.")
                continue
            for rel in entries:
                if list_field == "protected_files":
                    all_registered_files.add(rel)
                if not (repo_root / rel).exists():
                    errors.append(f"[ADR-002] {gid}: `{list_field}` references missing path `{rel}`.")

        gp_invs = gp.get("invariants", [])
        if not isinstance(gp_invs, list) or not gp_invs:
            errors.append(f"[ADR-004] {gid}: must reference at least one invariant ID.")
        else:
            for iid in gp_invs:
                if iid not in invariant_ids:
                    errors.append(f"[ADR-004] {gid}: references unknown invariant `{iid}`.")

        adrs = gp.get("adrs", [])
        if not isinstance(adrs, list) or not adrs:
            errors.append(f"[ADR-002] {gid}: must reference at least one ADR.")
        else:
            for adr_id in adrs:
                if not _resolve_adr_exists(repo_root, str(adr_id)):
                    errors.append(f"[ADR-002] {gid}: references missing ADR `{adr_id}` under `docs/adr/`.")

        tests_obj = gp.get("tests", {})
        if not isinstance(tests_obj, dict):
            errors.append(f"[ADR-005] {gid}: `tests` must be an object with keys {REQUIRED_TEST_LAYERS}.")
        else:
            for layer in REQUIRED_TEST_LAYERS:
                layer_files = tests_obj.get(layer)
                if not isinstance(layer_files, list) or not layer_files:
                    errors.append(f"[ADR-005] {gid}: missing required test layer `{layer}`.")
                    continue
                for tref in layer_files:
                    if not (repo_root / tref).exists():
                        errors.append(f"[ADR-005] {gid}: `tests.{layer}` references missing file `{tref}`.")

        for non_empty_list in ("entry_points", "persistence_models", "security_requirements", "performance_requirements", "required_ci_checks"):
            vals = gp.get(non_empty_list)
            if not isinstance(vals, list) or not vals:
                errors.append(f"[ADR-002] {gid}: `{non_empty_list}` must be a non-empty list.")

    # Verify every invariant points back to valid golden path IDs.
    for inv in invariants:
        iid = inv.get("id", "?")
        for gid in inv.get("golden_paths", []):
            if gid not in gp_ids:
                errors.append(f"[ADR-004] {iid}: references unknown golden path `{gid}`.")

    # Detect duplicate ADR numbering prefixes (e.g., two ADR-001-*.md files).
    adr_dir = repo_root / "docs/adr"
    if adr_dir.is_dir():
        adr_by_id: dict[str, list[str]] = {}
        for p in sorted(adr_dir.iterdir()):
            if p.is_file() and p.suffix == ".md" and p.name.startswith("ADR-"):
                parts = p.name.split("-", 2)
                if len(parts) >= 2:
                    aid = f"{parts[0]}-{parts[1]}"
                    adr_by_id.setdefault(aid, []).append(p.name)
        for aid, files in sorted(adr_by_id.items()):
            if len(files) > 1:
                errors.append(
                    f"[ADR-002] Duplicate ADR numbering collision for `{aid}`: {files}. Renumber so every ADR ID is unique."
                )

    # Verify quality-dashboard.md includes every open risk tracked in risk-inventory.json.
    risk_inv_path = repo_root / "verification/audit/risk-inventory.json"
    dash_md_path = repo_root / "verification/reports/quality-dashboard.md"
    if risk_inv_path.is_file() and dash_md_path.is_file():
        try:
            risk_doc = json.loads(risk_inv_path.read_text(encoding="utf-8"))
            dash_text = dash_md_path.read_text(encoding="utf-8")
            for risk in risk_doc.get("risks", []):
                if risk.get("status") != "fixed":
                    rid = str(risk.get("id", ""))
                    if rid and rid not in dash_text:
                        errors.append(
                            f"[ADR-002] Open risk `{rid}` in `verification/audit/risk-inventory.json` is missing from "
                            "`verification/reports/quality-dashboard.md`. Regenerate the quality dashboard."
                        )
        except Exception as exc:
            errors.append(f"[ADR-002] Failed to cross-check risk-inventory.json against quality-dashboard.md: {exc}")

    # Cross-validate spec-map.json against golden-paths.json and invariants.json so formal specs cannot drift onto wrong GPs.
    spec_map_path = repo_root / "verification/specs/spec-map.json"
    if spec_map_path.is_file():
        try:
            spec_doc = json.loads(spec_map_path.read_text(encoding="utf-8"))
            gp_by_id = {gp["id"]: gp for gp in golden_paths if isinstance(gp, dict) and "id" in gp}
            for spec in spec_doc.get("specifications", []):
                if not isinstance(spec, dict):
                    continue
                sid = str(spec.get("id", "?"))
                s_gps = [str(g) for g in spec.get("golden_paths", [])]
                s_invs = [str(i) for i in spec.get("invariants", [])]
                s_files = [str(f) for f in spec.get("protected_implementation_files", [])]
                gp_owned_files: set[str] = set()
                gp_owned_invs: set[str] = set()
                for gid in s_gps:
                    gp_entry = gp_by_id.get(gid)
                    if gp_entry is None:
                        errors.append(f"[ADR-006] `{sid}` references unknown golden path `{gid}`.")
                        continue
                    gp_owned_files.update(gp_entry.get("canonical_implementation", []))
                    gp_owned_files.update(gp_entry.get("protected_files", []))
                    gp_owned_invs.update(gp_entry.get("invariants", []))
                for rel in s_files:
                    if gp_owned_files and rel not in gp_owned_files:
                        errors.append(
                            f"[ADR-006] `{sid}` declares `protected_implementation_files` `{rel}` which is not registered under its `golden_paths` {s_gps}."
                        )
                for iid in s_invs:
                    if gp_owned_invs and iid not in gp_owned_invs:
                        errors.append(
                            f"[ADR-006] `{sid}` declares invariant `{iid}` which is not listed on its `golden_paths` {s_gps}."
                        )
        except Exception as exc:
            errors.append(f"[ADR-006] Failed to cross-check `verification/specs/spec-map.json`: {exc}")

    # Detect unregistered critical implementations matching discovery globs.
    discovery_globs = gp_doc.get("critical_discovery_globs", [])
    exclusions = set(gp_doc.get("discovery_exclusions", []))
    discovered = _discover_matching_files(repo_root, discovery_globs, exclusions)
    unregistered = [rel for rel in discovered if rel not in all_registered_files]
    for rel in unregistered:
        errors.append(
            f"[ADR-002] Unregistered critical implementation `{rel}` detected. "
            f"Register it under an owning golden path in `{GOLDEN_PATHS_REL}` (or create a new GP entry)."
        )

    return CheckOutcome(
        name="golden_path_registry",
        passed=len(errors) == 0,
        summary=(
            f"Validated {len(gp_ids)} golden paths, {len(invariant_ids)} invariants, "
            f"and {len(discovered)} critical files ({len(unregistered)} unregistered); {len(errors)} error(s)."
        ),
        errors=errors,
        warnings=warnings,
        metrics={
            "golden_path_count": len(gp_ids),
            "invariant_count": len(invariant_ids),
            "canonical_owned_files": len(canonical_owner_by_file),
            "critical_files_discovered": len(discovered),
            "unregistered_critical_files": unregistered,
        },
    )
