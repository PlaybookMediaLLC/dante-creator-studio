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
import sys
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


def _parse_cfg_section(cfg_path: Path, headers: tuple[str, ...]) -> set[str]:
    """Parse identifier entries under one of `headers` (e.g. INVARIANT/PROPERTY) in a TLC `.cfg` file."""
    entries: set[str] = set()
    in_section = False
    for raw_line in cfg_path.read_text(encoding="utf-8", errors="ignore").splitlines():
        line = re.sub(r"\\\*[^\n]*", "", raw_line).strip()
        if not line:
            continue
        tokens = line.split()
        head = tokens[0]
        if head in headers:
            in_section = True
            for tok in tokens[1:]:
                if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", tok):
                    entries.add(tok)
            continue
        if head in CFG_SECTION_KEYWORDS:
            in_section = False
            continue
        if in_section:
            for tok in tokens:
                if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", tok):
                    entries.add(tok)
    return entries


def _parse_cfg_invariants(cfg_path: Path) -> set[str]:
    """Parse INVARIANT / INVARIANTS identifiers declared in a TLC `.cfg` file."""
    return _parse_cfg_section(cfg_path, ("INVARIANT", "INVARIANTS"))


def _parse_cfg_properties(cfg_path: Path) -> set[str]:
    """Parse PROPERTY / PROPERTIES identifiers declared in a TLC `.cfg` file."""
    return _parse_cfg_section(cfg_path, ("PROPERTY", "PROPERTIES"))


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


def _run_tlc(
    jar_path: Path,
    tla_path: Path,
    cfg_path: Path,
    timeout_s: int = 90,
    *,
    check_deadlock: bool = True,
) -> dict[str, Any]:
    with tempfile.TemporaryDirectory() as meta_dir:
        cmd = [
            "java",
            "-XX:+UseParallelGC",
            "-cp",
            str(jar_path),
            "tlc2.TLC",
        ]
        if not check_deadlock:
            cmd.append("-deadlock")
        cmd.extend(
            [
                "-cleanup",
                "-noGenerateSpecTE",
                "-metadir",
                meta_dir,
                "-config",
                str(cfg_path),
                str(tla_path),
            ]
        )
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


def _render_appcast_runtime_trace_tla(events: list[dict[str, Any]]) -> str:
    """Render captured runtime AppcastTraceEvent JSON list as a TLA+ module `AppcastRuntimeTrace`."""
    records: list[str] = []
    for ev in events:
        action = str(ev.get("action", "")).replace('"', "")
        cstate = str(ev.get("cacheState", "empty")).replace('"', "")
        cval = "TRUE" if bool(ev.get("cacheValidated")) else "FALSE"
        backoff = "TRUE" if bool(ev.get("backoffActive")) else "FALSE"
        inflight = int(ev.get("inflightCount", 0))
        records.append(
            f'    [action |-> "{action}", cacheState |-> "{cstate}", '
            f"cacheValidated |-> {cval}, backoffActive |-> {backoff}, inflightCount |-> {inflight}]"
        )
    body = ",\n".join(records)
    return (
        "---- MODULE AppcastRuntimeTrace ----\n"
        "EXTENDS Sequences\n"
        "Trace == <<\n"
        f"{body}\n"
        ">>\n"
        "====\n"
    )


def _run_appcast_trace_validation(
    repo_root: Path,
    jar_path: Path,
    trace_cfg: dict[str, Any],
    *,
    require_tlc: bool = False,
) -> tuple[dict[str, Any], list[str]]:
    """Capture a real runtime trace from `web/src/server/appcast.ts` and validate it with TLC."""
    errors: list[str] = []
    trace_tla = repo_root / str(trace_cfg.get("tla_file", ""))
    trace_cfg_path = repo_root / str(trace_cfg.get("cfg_file", ""))
    if not trace_tla.is_file() or not trace_cfg_path.is_file():
        errors.append(f"[ADR-006] Trace validation files missing: `{trace_cfg.get('tla_file')}`.")
        return {"passed": False, "events_validated": 0}, errors

    events: list[dict[str, Any]] = []
    trace_source = "fallback_canonical"
    web_dir = repo_root / "web"
    web_has_node_modules = (web_dir / "node_modules").is_dir() and bool(shutil.which("npm"))
    with tempfile.TemporaryDirectory(prefix="dante-tla-trace-") as tmp:
        tmp_path = Path(tmp)
        trace_json_path = tmp_path / "appcast_trace.json"
        if web_has_node_modules:
            env = os.environ.copy()
            env["DANTE_APPCAST_TRACE_OUT"] = str(trace_json_path)
            try:
                proc = subprocess.run(
                    ["npm", "--prefix", str(web_dir), "run", "test", "--", "tests/golden_paths_properties.test.ts"],
                    cwd=str(repo_root),
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                    timeout=90,
                )
            except subprocess.TimeoutExpired:
                errors.append("[ADR-006] Live appcast trace capture via Vitest timed out after 90s.")
                return {"id": trace_cfg.get("id", "TRACE-APPCAST-CACHE"), "passed": False, "trace_source": "failed", "events_validated": 0, "distinct_states": 0}, errors

            if proc.returncode != 0:
                tail = "\n".join(((proc.stdout or "") + "\n" + (proc.stderr or "")).strip().splitlines()[-15:])
                errors.append(
                    f"[ADR-006] Live appcast trace emitter Vitest run failed (rc={proc.returncode}); refusing fallback:\n{tail}"
                )
                return {"id": trace_cfg.get("id", "TRACE-APPCAST-CACHE"), "passed": False, "trace_source": "failed", "events_validated": 0, "distinct_states": 0}, errors

            if not trace_json_path.is_file():
                errors.append("[ADR-006] Vitest succeeded but did not emit `DANTE_APPCAST_TRACE_OUT` trace JSON; refusing fallback.")
                return {"id": trace_cfg.get("id", "TRACE-APPCAST-CACHE"), "passed": False, "trace_source": "failed", "events_validated": 0, "distinct_states": 0}, errors

            try:
                loaded = json.loads(trace_json_path.read_text(encoding="utf-8"))
                if not isinstance(loaded, list) or not loaded:
                    errors.append("[ADR-006] Emitted appcast runtime trace JSON was empty or non-list; refusing fallback.")
                    return {"id": trace_cfg.get("id", "TRACE-APPCAST-CACHE"), "passed": False, "trace_source": "failed", "events_validated": 0, "distinct_states": 0}, errors
                events = loaded
                trace_source = "live_appcast_runtime"
            except (OSError, json.JSONDecodeError) as exc:
                errors.append(f"[ADR-006] Failed parsing emitted appcast trace JSON: {exc}")
                return {"id": trace_cfg.get("id", "TRACE-APPCAST-CACHE"), "passed": False, "trace_source": "failed", "events_validated": 0, "distinct_states": 0}, errors
        elif require_tlc and (web_dir / "package.json").is_file():
            errors.append(
                "[ADR-006] `--require-tlc` requires live runtime trace validation from `web/src/server/appcast.ts`, "
                "but `web/node_modules` or `npm` is missing. Run `npm --prefix web ci` before `cli.py formal --require-tlc`."
            )
            return {"id": trace_cfg.get("id", "TRACE-APPCAST-CACHE"), "passed": False, "trace_source": "missing_web_deps", "events_validated": 0, "distinct_states": 0}, errors

        if not events:
            # Canonical valid sequence fallback ONLY in non-strict local mode without web/node_modules
            events = [
                {"action": "StartUpstreamFetch", "cacheState": "empty", "cacheValidated": False, "backoffActive": False, "inflightCount": 1},
                {"action": "CoalesceInflight", "cacheState": "empty", "cacheValidated": False, "backoffActive": False, "inflightCount": 1},
                {"action": "CompleteFetchValid", "cacheState": "fresh", "cacheValidated": True, "backoffActive": False, "inflightCount": 0},
                {"action": "ServeFreshCache", "cacheState": "fresh", "cacheValidated": True, "backoffActive": False, "inflightCount": 0},
            ]

        shutil.copy2(trace_tla, tmp_path / trace_tla.name)
        shutil.copy2(trace_cfg_path, tmp_path / trace_cfg_path.name)
        (tmp_path / "AppcastRuntimeTrace.tla").write_text(_render_appcast_runtime_trace_tla(events), encoding="utf-8")

        res = _run_tlc(jar_path, tmp_path / trace_tla.name, tmp_path / trace_cfg_path.name, check_deadlock=True)
        ok = res["returncode"] == 0 and res["distinct_states"] >= len(events)
        if not ok:
            errors.append(
                f"[ADR-006] Runtime trace validation (`{trace_cfg.get('id')}`) failed TLC "
                f"(rc={res['returncode']}, distinct_states={res['distinct_states']}, events={len(events)}):\n{res['output_tail']}"
            )
        return {
            "id": trace_cfg.get("id", "TRACE-APPCAST-CACHE"),
            "passed": ok,
            "trace_source": trace_source,
            "events_validated": len(events),
            "distinct_states": res["distinct_states"],
        }, errors


def _run_smt_proofs(repo_root: Path, smt_cfg: dict[str, Any], *, require_smt: bool) -> tuple[dict[str, Any], list[str], list[str]]:
    """Run Z3 SMT formal proof script and verify every proof passes."""
    errors: list[str] = []
    warnings: list[str] = []
    script_rel = str(smt_cfg.get("script", ""))
    script_path = repo_root / script_rel
    if not script_rel or not script_path.is_file():
        errors.append(f"[ADR-006] Missing Z3 SMT proof script `{script_rel}`.")
        return {"passed": False, "executed": False, "proofs": []}, errors, warnings

    proc = subprocess.run(
        [sys.executable, "-B", str(script_path)],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        check=False,
        timeout=60,
    )
    if proc.returncode != 0:
        if "ModuleNotFoundError" in (proc.stderr or "") and "z3" in (proc.stderr or "") and not require_smt:
            warnings.append("z3-solver not installed; skipped Z3 SMT proofs (`pip install -r requirements-dev.txt`).")
            return {"passed": True, "executed": False, "proofs": []}, errors, warnings
        errors.append(f"[ADR-006] Z3 SMT formal proofs failed (rc={proc.returncode}):\n{(proc.stderr or proc.stdout)[-800:]}")
        return {"passed": False, "executed": True, "proofs": []}, errors, warnings

    try:
        report = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        errors.append(f"[ADR-006] Z3 SMT proof output was not valid JSON: {exc}")
        return {"passed": False, "executed": True, "proofs": []}, errors, warnings

    if not report.get("passed"):
        errors.append(f"[ADR-006] Z3 SMT proof suite reported failure: {report}")
    return {
        "passed": bool(report.get("passed")),
        "executed": True,
        "proofs": report.get("proofs", []),
    }, errors, warnings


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
    """Validate spec-map.json and execute TLC (deadlock + invariants + liveness + trace) and Z3 SMT proofs."""
    errors: list[str] = []
    warnings: list[str] = []
    spec_results: list[dict[str, Any]] = []
    trace_result: dict[str, Any] | None = None
    smt_result: dict[str, Any] | None = None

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
            req_props = spec.get("required_properties", [])
            if req_props:
                cfg_props = _parse_cfg_properties(repo_root / spec["cfg_file"])
                missing_props = [prop for prop in req_props if prop not in cfg_props]
                if missing_props:
                    errors.append(
                        f"[ADR-006] {sid}: `{spec['cfg_file']}` missing required liveness properties {missing_props}."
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

    # Execute Z3 SMT formal proofs when configured
    if isinstance(spec_map.get("smt_proofs"), dict) and only_spec_ids is None:
        smt_result, smt_errs, smt_warns = _run_smt_proofs(repo_root, spec_map["smt_proofs"], require_smt=require_tlc)
        errors.extend(smt_errs)
        warnings.extend(smt_warns)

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
            # Deadlock checking is ON for all valid specs!
            res = _run_tlc(jar_path, tla_path, cfg_path, check_deadlock=True)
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
                bres = _run_tlc(jar_path, btla, bcfg, check_deadlock=False)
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

        if isinstance(spec_map.get("trace_validation"), dict) and only_spec_ids is None:
            trace_result, trace_errs = _run_appcast_trace_validation(
                repo_root, jar_path, spec_map["trace_validation"], require_tlc=require_tlc
            )
            errors.extend(trace_errs)

    return CheckOutcome(
        name="formal_verification",
        passed=len(errors) == 0,
        summary=(
            f"Verified {len(spec_results)} TLA+ specification(s) + counterexamples + trace + Z3 SMT; {len(errors)} error(s)."
            if tlc_executed
            else f"Validated {len(specs)} spec-map entries (TLC skipped: {warnings[0] if warnings else 'unavailable'})."
        ),
        errors=errors,
        warnings=warnings,
        metrics={
            "tlc_executed": tlc_executed,
            "spec_count": len(specs),
            "specs": spec_results,
            "trace_validation": trace_result,
            "smt_proofs": smt_result,
        },
    )
