"""Formal Specification Verification Engine (`ADR-006`).

Executes real TLA+ TLC model checking across every specification and deliberately
defective counterexample model registered in `verification/specs/spec-map.json`:
- Verifies valid specifications explore all reachable states with 0 invariant errors.
- Verifies every deliberately defective `*_Buggy.tla` model FAILS TLC with its
  exact documented counterexample invariant (ensuring invariants remain meaningful).
- Validates specification-to-implementation mappings and enforces meaningful
  spec/conformance reconsideration when protected implementation files change.
"""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
from typing import Any
from urllib.request import urlopen

from .static_guardrails import CheckOutcome, REPO_ROOT

SPEC_MAP_REL = "verification/specs/spec-map.json"
DEFAULT_TLA_CACHE_PATH = Path.home() / ".cache" / "dante-verification" / "tla2tools.jar"
SHA256_HEX_RE = re.compile(r"^[0-9a-f]{64}$")
CFG_SECTION_KEYWORDS: frozenset[str] = frozenset(
    {
        "SPECIFICATION",
        "INIT",
        "NEXT",
        "INVARIANT",
        "INVARIANTS",
        "PROPERTY",
        "PROPERTIES",
        "CONSTANT",
        "CONSTANTS",
        "CONSTRAINT",
        "CONSTRAINTS",
        "ACTION_CONSTRAINT",
        "ACTION_CONSTRAINTS",
        "SYMMETRY",
        "VIEW",
        "CHECK_DEADLOCK",
    }
)


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def _normalized_tla_hash(path: Path) -> str:
    """Hash TLA+ tokens ignoring comments and whitespace so meaningless edits cannot spoof spec updates."""
    text = path.read_text(encoding="utf-8", errors="ignore")
    # Remove (* ... *) block comments and \* line comments
    text = re.sub(r"\(\*[\s\S]*?\*\)", "", text)
    text = re.sub(r"\\\*[^\n]*", "", text)
    tokens = re.findall(r"[A-Za-z0-9_]+|[^\sA-Za-z0-9_]", text)
    return hashlib.sha256(" ".join(tokens).encode("utf-8")).hexdigest()


def _parse_cfg_invariants(cfg_path: Path) -> set[str]:
    """Parse INVARIANT / INVARIANTS identifiers declared in a TLC `.cfg` file."""
    invariants: set[str] = set()
    in_inv_section = False
    for raw_line in cfg_path.read_text(encoding="utf-8", errors="ignore").splitlines():
        line = re.sub(r"\\\*[^\n]*", "", raw_line).strip()
        if not line:
            continue
        tokens = line.split()
        head = tokens[0]
        if head in ("INVARIANT", "INVARIANTS"):
            in_inv_section = True
            for tok in tokens[1:]:
                if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", tok):
                    invariants.add(tok)
            continue
        if head in CFG_SECTION_KEYWORDS:
            in_inv_section = False
            continue
        if in_inv_section:
            for tok in tokens:
                if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", tok):
                    invariants.add(tok)
    return invariants


def resolve_tla2tools_jar(
    spec_map: dict[str, Any],
    *,
    allow_download: bool = False,
) -> tuple[Path | None, str | None]:
    """Locate and SHA-256 verify `tla2tools.jar`, optionally downloading if allowed."""
    release = spec_map.get("tla2tools_release", {})
    expected_sha = str(release.get("sha256", "")).strip().lower()
    url = str(release.get("url", "")).strip()

    if not SHA256_HEX_RE.fullmatch(expected_sha):
        return None, f"Invalid or missing 64-hex `tla2tools_release.sha256`: `{expected_sha}`"

    env_path = os.environ.get("TLA2TOOLS_JAR")
    candidates = [Path(env_path)] if env_path else []
    candidates.append(DEFAULT_TLA_CACHE_PATH)

    for cand in candidates:
        if cand.is_file():
            actual = _sha256_file(cand)
            if actual != expected_sha:
                return None, f"SHA-256 mismatch for {cand}: got {actual}, expected {expected_sha}"
            return cand, None

    if allow_download and url:
        DEFAULT_TLA_CACHE_PATH.parent.mkdir(parents=True, exist_ok=True)
        tmp_dest: Path | None = None
        try:
            with tempfile.NamedTemporaryFile(
                dir=DEFAULT_TLA_CACHE_PATH.parent,
                prefix=".tla2tools-",
                suffix=".jar.tmp",
                delete=False,
            ) as tmp_fh:
                tmp_dest = Path(tmp_fh.name)
                with urlopen(url, timeout=60) as resp:  # noqa: S310 (URL pinned & SHA-256 verified)
                    shutil.copyfileobj(resp, tmp_fh)
            actual = _sha256_file(tmp_dest)
            if actual != expected_sha:
                tmp_dest.unlink(missing_ok=True)
                return None, f"Downloaded tla2tools.jar SHA-256 mismatch: {actual} != {expected_sha}"
            tmp_dest.replace(DEFAULT_TLA_CACHE_PATH)
            return DEFAULT_TLA_CACHE_PATH, None
        except Exception as exc:
            if tmp_dest is not None:
                tmp_dest.unlink(missing_ok=True)
            return None, f"Failed downloading tla2tools.jar: {exc}"

    return None, "tla2tools.jar not found in cache (set TLA2TOOLS_JAR or pass --download-tlc)"


def _run_tlc(jar_path: Path, tla_path: Path, cfg_path: Path, timeout_s: int = 90) -> dict[str, Any]:
    with tempfile.TemporaryDirectory() as meta_dir:
        cmd = [
            "java",
            "-XX:+UseParallelGC",
            "-cp",
            str(jar_path),
            "tlc2.TLC",
            "-deadlock",
            "-cleanup",
            "-noGenerateSpecTE",
            "-metadir",
            meta_dir,
            "-config",
            str(cfg_path),
            str(tla_path),
        ]
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False, timeout=timeout_s)
        combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
        states_generated = 0
        distinct_states = 0
        m = re.search(r"(\d+)\s+states generated,\s+(\d+)\s+distinct states found", combined)
        if m:
            states_generated = int(m.group(1))
            distinct_states = int(m.group(2))
        violated = re.findall(r"Invariant\s+([A-Za-z0-9_]+)\s+is violated", combined)
        return {
            "returncode": proc.returncode,
            "states_generated": states_generated,
            "distinct_states": distinct_states,
            "violated_invariants": violated,
            "output_tail": "\n".join(combined.strip().splitlines()[-20:]),
            "combined": combined,
        }


def check_spec_reconsideration(
    changed_files: list[str],
    repo_root: Path = REPO_ROOT,
    base_ref: str | None = None,
) -> list[str]:
    """Detect when spec-mapped implementation files change and verify specs were not trivially whitespace-edited."""
    errors: list[str] = []
    spec_map_path = repo_root / SPEC_MAP_REL
    if not spec_map_path.is_file():
        return [f"[ADR-006] Missing `{SPEC_MAP_REL}`."]
    spec_map = json.loads(spec_map_path.read_text(encoding="utf-8"))
    changed_set = set(changed_files)

    for spec in spec_map.get("specifications", []):
        sid = spec.get("id", "?")
        tla_rel = spec.get("tla_file", "")
        impl_files = set(spec.get("protected_implementation_files", []))
        touched_impl = sorted(impl_files & changed_set)
        if not touched_impl:
            continue

        # If the .tla file itself was touched against base_ref, reject comment/whitespace-only edits.
        if base_ref and tla_rel in changed_set:
            base_blob = subprocess.run(
                ["git", "-C", str(repo_root), "show", f"{base_ref}:{tla_rel}"],
                capture_output=True,
                text=True,
                check=False,
            )
            if base_blob.returncode == 0:
                with tempfile.NamedTemporaryFile("w", suffix=".tla", delete=False, encoding="utf-8") as tf:
                    tf.write(base_blob.stdout)
                    tmp_p = Path(tf.name)
                try:
                    if _normalized_tla_hash(tmp_p) == _normalized_tla_hash(repo_root / tla_rel):
                        errors.append(
                            f"[ADR-006] `{tla_rel}` ({sid}) was modified with only whitespace/comments while "
                            f"protected files {touched_impl} changed. Make a semantic spec update or leave the spec unchanged and run conformance verification."
                        )
                finally:
                    tmp_p.unlink(missing_ok=True)

        # Ensure every mapped conformance test file still exists.
        for ctest in spec.get("conformance_tests", []):
            if not (repo_root / ctest).is_file():
                errors.append(f"[ADR-006] {sid}: mapped conformance test missing: `{ctest}`.")
    return errors


def run_formal_verification(
    repo_root: Path = REPO_ROOT,
    *,
    allow_download: bool = False,
    require_tlc: bool = False,
    only_spec_ids: set[str] | None = None,
) -> CheckOutcome:
    """Validate spec-map.json and execute TLC across valid and deliberately defective TLA+ specs."""
    errors: list[str] = []
    warnings: list[str] = []
    spec_results: list[dict[str, Any]] = []

    spec_map_path = repo_root / SPEC_MAP_REL
    if not spec_map_path.is_file():
        return CheckOutcome(
            name="formal_verification",
            passed=False,
            summary="Missing verification/specs/spec-map.json.",
            errors=[f"[ADR-006] Missing `{SPEC_MAP_REL}`."],
        )

    spec_map = json.loads(spec_map_path.read_text(encoding="utf-8"))
    specs = spec_map.get("specifications", [])
    if not specs:
        return CheckOutcome(
            name="formal_verification",
            passed=False,
            summary="No formal specifications registered.",
            errors=[f"[ADR-006] `{SPEC_MAP_REL}` contains zero specifications."],
        )

    # Validate structural mappings regardless of Java/TLC availability.
    for spec in specs:
        sid = spec.get("id", "?")
        for key in ("tla_file", "cfg_file"):
            rel = spec.get(key, "")
            if not rel or not (repo_root / rel).is_file():
                errors.append(f"[ADR-006] {sid}: missing `{key}` file `{rel}`.")
        min_states = spec.get("min_distinct_states")
        if not isinstance(min_states, int) or min_states < 1:
            errors.append(f"[ADR-006] {sid}: must declare positive integer `min_distinct_states`.")
        req_invs = spec.get("required_invariants", [])
        if not isinstance(req_invs, list) or not req_invs:
            errors.append(f"[ADR-006] {sid}: must declare non-empty `required_invariants`.")
        elif (repo_root / spec.get("cfg_file", "")).is_file():
            cfg_invs = _parse_cfg_invariants(repo_root / spec["cfg_file"])
            missing_invs = [inv for inv in req_invs if inv not in cfg_invs]
            if missing_invs:
                errors.append(
                    f"[ADR-006] {sid}: `{spec['cfg_file']}` missing required invariants {missing_invs}."
                )
        for rel in spec.get("protected_implementation_files", []):
            if not (repo_root / rel).is_file():
                errors.append(f"[ADR-006] {sid}: missing protected implementation file `{rel}`.")
        for rel in spec.get("conformance_tests", []):
            if not (repo_root / rel).is_file():
                errors.append(f"[ADR-006] {sid}: missing conformance test `{rel}`.")
        if not spec.get("bounds_and_assumptions"):
            errors.append(f"[ADR-006] {sid}: must explicitly document `bounds_and_assumptions`.")
        buggy_list = spec.get("buggy_models", [])
        if not buggy_list:
            errors.append(f"[ADR-006] {sid}: must define at least one deliberately defective `buggy_models` entry.")
        for bm in buggy_list:
            for key in ("tla_file", "cfg_file"):
                if not (repo_root / bm.get(key, "")).is_file():
                    errors.append(f"[ADR-006] {sid}: missing buggy model `{key}`: `{bm.get(key)}`.")
            if not bm.get("expected_violated_invariant"):
                errors.append(f"[ADR-006] {sid}: buggy model missing `expected_violated_invariant`.")

    if errors:
        return CheckOutcome(
            name="formal_verification",
            passed=False,
            summary=f"Spec map validation failed with {len(errors)} error(s).",
            errors=errors,
        )

    java_bin = shutil.which("java")
    jar_path, jar_err = resolve_tla2tools_jar(spec_map, allow_download=allow_download)
    tlc_executed = False

    if not java_bin or jar_path is None:
        reason = "java executable not found" if not java_bin else (jar_err or "tla2tools.jar unavailable")
        if require_tlc:
            errors.append(f"[ADR-006] TLC model checker required but unavailable: {reason}.")
        else:
            warnings.append(f"TLC model checker unavailable ({reason}); structural spec-map validated only.")
    else:
        tlc_executed = True
        for spec in specs:
            sid = spec["id"]
            if only_spec_ids is not None and sid not in only_spec_ids:
                continue
            tla_path = repo_root / spec["tla_file"]
            cfg_path = repo_root / spec["cfg_file"]
            min_states = int(spec["min_distinct_states"])
            res = _run_tlc(jar_path, tla_path, cfg_path)
            valid_ok = res["returncode"] == 0 and res["distinct_states"] >= min_states
            if not valid_ok:
                viol_note = f", violated={res['violated_invariants']}" if res.get("violated_invariants") else ""
                errors.append(
                    f"[ADR-006] {sid} ({spec['tla_file']}): TLC failed or under-explored state space "
                    f"(rc={res['returncode']}, distinct_states={res['distinct_states']}, min_required={min_states}{viol_note}):\n"
                    f"{res['output_tail']}"
                )

            buggy_outcomes: list[dict[str, Any]] = []
            for bm in spec.get("buggy_models", []):
                btla = repo_root / bm["tla_file"]
                bcfg = repo_root / bm["cfg_file"]
                expected_inv = bm["expected_violated_invariant"]
                bres = _run_tlc(jar_path, btla, bcfg)
                counterexample_found = (
                    bres["returncode"] != 0
                    and expected_inv in bres["violated_invariants"]
                    and bres["distinct_states"] > 0
                )
                if not counterexample_found:
                    errors.append(
                        f"[ADR-006] {sid} buggy model `{bm['tla_file']}` MUST fail TLC with violated invariant "
                        f"`{expected_inv}` and distinct_states > 0, but rc={bres['returncode']}, "
                        f"violated={bres['violated_invariants']}, distinct_states={bres['distinct_states']}:\n"
                        f"{bres['output_tail']}"
                    )
                buggy_outcomes.append(
                    {
                        "tla_file": bm["tla_file"],
                        "expected_violated_invariant": expected_inv,
                        "counterexample_detected": counterexample_found,
                        "returncode": bres["returncode"],
                        "distinct_states": bres["distinct_states"],
                        "violated_invariants": bres["violated_invariants"],
                    }
                )

            spec_results.append(
                {
                    "id": sid,
                    "tla_file": spec["tla_file"],
                    "passed": valid_ok and all(b["counterexample_detected"] for b in buggy_outcomes),
                    "states_generated": res["states_generated"],
                    "distinct_states": res["distinct_states"],
                    "min_distinct_states": min_states,
                    "normalized_hash": _normalized_tla_hash(tla_path),
                    "buggy_models": buggy_outcomes,
                }
            )

    return CheckOutcome(
        name="formal_verification",
        passed=len(errors) == 0,
        summary=(
            f"Verified {len(spec_results)} TLA+ specification(s) + deliberate counterexamples via TLC; {len(errors)} error(s)."
            if tlc_executed
            else f"Validated {len(specs)} spec-map entries (TLC skipped: {warnings[0] if warnings else 'unavailable'})."
        ),
        errors=errors,
        warnings=warnings,
        metrics={
            "tlc_executed": tlc_executed,
            "spec_count": len(specs),
            "specs": spec_results,
        },
    )
