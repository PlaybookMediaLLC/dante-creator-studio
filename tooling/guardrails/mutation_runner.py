"""Deterministic Mutation Testing Engine for Critical Golden Path Logic (`ADR-004`, `ADR-012`).

Executes realistic, high-consequence mutations defined in `verification/mutation-config.json`
inside an isolated temporary clone/copy (never mutating the working tree), verifies that
existing tests kill each mutant, computes module mutation scores, and fails if any module
drops below its required baseline.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
from typing import Any

from .static_guardrails import CheckOutcome, REPO_ROOT

MUTATION_CONFIG_REL = "verification/mutation-config.json"


def _apply_mutant_text(content: str, target: str, replacement: str, occurrence: int | None = None) -> str | None:
    count = content.count(target)
    if count == 0:
        return None
    if occurrence is None:
        if count != 1:
            return None
        return content.replace(target, replacement, 1)
    if occurrence < 1 or occurrence > count:
        return None
    idx = -1
    start = 0
    for _ in range(occurrence):
        idx = content.find(target, start)
        start = idx + len(target)
    return content[:idx] + replacement + content[idx + len(target) :]


def _prepare_isolated_sandbox(repo_root: Path, sandbox: Path, *, copy_textream: bool = False) -> None:
    """Create a fast isolated sandbox copying mutable code dirs and symlinking heavy read-only dirs."""
    for rel in ("scripts", "tests", "tooling", "verification", "docs"):
        src = repo_root / rel
        if src.exists():
            shutil.copytree(src, sandbox / rel, symlinks=True, ignore=shutil.ignore_patterns("__pycache__", "*.pyc", ".build"))
    textream_src = repo_root / "Textream"
    if textream_src.exists():
        if copy_textream:
            shutil.copytree(
                textream_src,
                sandbox / "Textream",
                symlinks=True,
                ignore=shutil.ignore_patterns("__pycache__", "*.pyc", ".build"),
            )
        else:
            os.symlink(textream_src.resolve(), sandbox / "Textream")
    bench_src = repo_root / "benchmarks"
    if bench_src.is_dir():
        shutil.copytree(
            bench_src,
            sandbox / "benchmarks",
            symlinks=True,
            ignore=shutil.ignore_patterns("fixtures", "results", ".build", "__pycache__"),
        )
    for rel_file in ("package.json", "CHANGELOG.md", "AGENTS.md", "CLAUDE.md", ".releaserc.json", "README.md"):
        src = repo_root / rel_file
        if src.is_file():
            shutil.copy2(src, sandbox / rel_file)
    for hidden_dir in (".github", ".githooks"):
        hd_src = repo_root / hidden_dir
        if hd_src.is_dir():
            shutil.copytree(hd_src, sandbox / hidden_dir, symlinks=True)

    web_src = repo_root / "web"
    if web_src.is_dir():
        web_dst = sandbox / "web"
        web_dst.mkdir(parents=True, exist_ok=True)
        for item in web_src.iterdir():
            dst = web_dst / item.name
            if item.name == "node_modules":
                os.symlink(item.resolve(), dst)
            elif item.name == "dist":
                continue
            elif item.is_dir():
                shutil.copytree(item, dst, symlinks=True)
            else:
                shutil.copy2(item, dst)


def run_mutation_testing(
    repo_root: Path = REPO_ROOT,
    *,
    only_modules: set[str] | None = None,
    only_mutant_ids: set[str] | None = None,
) -> CheckOutcome:
    """Run targeted mutations in an isolated sandbox and assert mutation score baselines."""
    cfg_path = repo_root / MUTATION_CONFIG_REL
    if not cfg_path.is_file():
        return CheckOutcome(
            name="mutation_testing",
            passed=False,
            summary="Missing verification/mutation-config.json.",
            errors=[f"Missing `{MUTATION_CONFIG_REL}`."],
        )

    cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
    baselines: dict[str, Any] = cfg.get("module_baselines", {})
    mutants: list[dict[str, Any]] = cfg.get("mutants", [])
    if only_modules is not None:
        mutants = [m for m in mutants if m["module"] in only_modules]
    if only_mutant_ids is not None:
        mutants = [m for m in mutants if m["id"] in only_mutant_ids]

    if not mutants:
        return CheckOutcome(
            name="mutation_testing",
            passed=False,
            summary="No mutants selected.",
            errors=["No mutants matched selection criteria."],
        )

    errors: list[str] = []
    results: list[dict[str, Any]] = []
    module_totals: dict[str, dict[str, int]] = {}
    t0 = time.perf_counter()

    copy_textream = any(str(m.get("file", "")).startswith("Textream/") for m in mutants)

    with tempfile.TemporaryDirectory(prefix="dante-mutation-") as tmp_dir:
        sandbox = Path(tmp_dir) / "repo"
        sandbox.mkdir()
        _prepare_isolated_sandbox(repo_root, sandbox, copy_textream=copy_textream)

        env = os.environ.copy()
        env["PYTHONPATH"] = str(sandbox)
        env["DANTE_MUTATION_SANDBOX"] = "1"

        # Verify unmutated clean baseline passes (rc == 0) once per selected module before mutating!
        # Prevents false 100% mutant kills when a test binary/dependency (e.g. vitest) is missing.
        baseline_ok_by_module: dict[str, bool] = {}
        selected_modules = sorted({m["module"] for m in mutants})
        for mod in selected_modules:
            mod_cfg = baselines.get(mod)
            if not mod_cfg:
                errors.append(f"Unknown mutation module `{mod}`.")
                baseline_ok_by_module[mod] = False
                continue
            cmd = list(mod_cfg["test_command"])
            try:
                base_proc = subprocess.run(
                    cmd,
                    cwd=str(sandbox),
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                    timeout=120,
                )
            except (FileNotFoundError, subprocess.TimeoutExpired) as exc:
                errors.append(
                    f"CLEAN BASELINE FAILED for module `{mod}` (`{' '.join(cmd)}`): {exc}. "
                    "Refusing to score mutants against a broken baseline."
                )
                baseline_ok_by_module[mod] = False
                continue
            if base_proc.returncode != 0:
                tail = "\n".join(((base_proc.stdout or "") + "\n" + (base_proc.stderr or "")).strip().splitlines()[-15:])
                errors.append(
                    f"CLEAN BASELINE FAILED for module `{mod}` (rc={base_proc.returncode}) for `{' '.join(cmd)}`. "
                    f"Refusing to score mutants against a failing baseline:\n{tail}"
                )
                baseline_ok_by_module[mod] = False
            else:
                baseline_ok_by_module[mod] = True

        for mutant in mutants:
            mid = mutant["id"]
            mod = mutant["module"]
            rel_file = mutant["file"]
            if not baseline_ok_by_module.get(mod, False):
                continue
            mod_cfg = baselines[mod]

            target_path = sandbox / rel_file
            if not target_path.is_file():
                errors.append(f"{mid}: target file `{rel_file}` missing.")
                continue

            original = target_path.read_text(encoding="utf-8")
            mutated = _apply_mutant_text(
                original,
                mutant["target"],
                mutant["replacement"],
                occurrence=mutant.get("occurrence"),
            )
            if mutated is None:
                errors.append(
                    f"{mid}: target snippet not uniquely matched in `{rel_file}` (config drifted from source)."
                )
                continue

            module_totals.setdefault(mod, {"total": 0, "killed": 0, "survived": 0})
            module_totals[mod]["total"] += 1

            cmd = list(mod_cfg["test_command"])
            m_start = time.perf_counter()
            timed_out = False
            try:
                target_path.write_text(mutated, encoding="utf-8")
                try:
                    proc = subprocess.run(
                        cmd,
                        cwd=str(sandbox),
                        env=env,
                        capture_output=True,
                        text=True,
                        check=False,
                        timeout=120,
                    )
                    killed = proc.returncode != 0
                except subprocess.TimeoutExpired:
                    killed = True
                    timed_out = True
            finally:
                # Always restore original file cleanly before next mutant.
                target_path.write_text(original, encoding="utf-8")

            dur = round(time.perf_counter() - m_start, 2)
            if killed:
                module_totals[mod]["killed"] += 1
            else:
                module_totals[mod]["survived"] += 1
                errors.append(
                    f"SURVIVING MUTANT {mid} ({rel_file}): `{mutant['description']}` was NOT caught by `{' '.join(cmd)}`."
                )

            results.append(
                {
                    "id": mid,
                    "module": mod,
                    "file": rel_file,
                    "description": mutant["description"],
                    "killed": killed,
                    "timed_out": timed_out,
                    "duration_s": dur,
                }
            )

    module_scores: dict[str, dict[str, Any]] = {}
    total_all = sum(v["total"] for v in module_totals.values())
    killed_all = sum(v["killed"] for v in module_totals.values())
    overall_score = round((killed_all / total_all) * 100.0, 2) if total_all else 0.0

    for mod, stats in module_totals.items():
        score = round((stats["killed"] / stats["total"]) * 100.0, 2) if stats["total"] else 0.0
        min_req = float(baselines[mod].get("min_score_percent", cfg.get("minimum_mutation_score_percent", 95.0)))
        module_scores[mod] = {
            **stats,
            "score_percent": score,
            "min_score_percent": min_req,
            "passed": score >= min_req,
        }
        if score < min_req:
            errors.append(
                f"Module `{mod}` mutation score {score}% dropped below required baseline {min_req}%."
            )

    return CheckOutcome(
        name="mutation_testing",
        passed=len(errors) == 0,
        summary=f"Killed {killed_all}/{total_all} mutants ({overall_score}%) in {round(time.perf_counter() - t0, 2)}s.",
        errors=errors,
        metrics={
            "total_mutants": total_all,
            "killed_mutants": killed_all,
            "surviving_mutants": total_all - killed_all,
            "overall_score_percent": overall_score,
            "module_scores": module_scores,
            "results": results,
        },
    )
