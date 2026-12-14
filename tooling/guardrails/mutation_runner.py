"""Deterministic Mutation Testing Engine for Critical Golden Path Logic (`ADR-004`, `ADR-012`).

Executes realistic, high-consequence mutations defined in `verification/mutation-config.json`
inside an isolated temporary clone/copy (never mutating the working tree), verifies that
existing tests kill each mutant, computes module mutation scores, and fails if any module
drops below its required baseline.
"""

from __future__ import annotations

import ast
from concurrent.futures import ThreadPoolExecutor
import copy
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any

from .static_guardrails import CheckOutcome, REPO_ROOT

MUTATION_CONFIG_REL = "verification/mutation-config.json"

AST_MUTATION_TARGETS: tuple[tuple[str, str, list[str]], ...] = (
    (
        "release_appcast_and_compliance",
        "scripts/generate_appcast.py",
        [sys.executable, "-B", "-m", "unittest", "tests/test_appcast_generator.py", "tests/test_security_fuzz_and_migration.py"],
    ),
    (
        "release_appcast_and_compliance",
        "scripts/verify_synthesis_catalog_sync.py",
        [sys.executable, "-B", "-m", "unittest", "tests/test_synthesis_catalog_sync.py", "tests/test_security_fuzz_and_migration.py"],
    ),
)

_CMP_SWAPS: dict[type[ast.cmpop], type[ast.cmpop]] = {
    ast.Lt: ast.LtE,
    ast.LtE: ast.Lt,
    ast.Gt: ast.GtE,
    ast.GtE: ast.Gt,
    ast.Eq: ast.NotEq,
    ast.NotEq: ast.Eq,
    ast.Is: ast.IsNot,
    ast.IsNot: ast.Is,
}


def _generate_python_ast_mutants(source: str, rel_file: str, max_mutants: int = 12) -> list[dict[str, Any]]:
    """Generate real syntax-valid Python AST mutants (comparison/boolean boundary mutations)."""
    try:
        tree = ast.parse(source)
    except SyntaxError:
        return []

    candidates: list[tuple[int, str, str]] = []
    # Collect comparison and boolean-op nodes on executable function bodies
    for idx, node in enumerate(ast.walk(tree)):
        if isinstance(node, ast.Compare) and len(node.ops) == 1:
            op_type = type(node.ops[0])
            if op_type in _CMP_SWAPS:
                candidates.append((idx, "cmp", f"line {getattr(node, 'lineno', '?')}: swap {op_type.__name__} -> {_CMP_SWAPS[op_type].__name__}"))
        elif isinstance(node, ast.BoolOp) and isinstance(node.op, (ast.And, ast.Or)):
            target_name = "Or" if isinstance(node.op, ast.And) else "And"
            candidates.append((idx, "bool", f"line {getattr(node, 'lineno', '?')}: swap {type(node.op).__name__} -> {target_name}"))

    # Deterministically sample evenly across the module up to max_mutants
    if len(candidates) > max_mutants:
        step = max(1, len(candidates) // max_mutants)
        candidates = candidates[::step][:max_mutants]

    mutants: list[dict[str, Any]] = []
    for m_idx, (walk_idx, kind, desc) in enumerate(candidates, 1):
        cloned = copy.deepcopy(tree)
        for cur_idx, node in enumerate(ast.walk(cloned)):
            if cur_idx != walk_idx:
                continue
            if kind == "cmp" and isinstance(node, ast.Compare) and len(node.ops) == 1:
                swap_cls = _CMP_SWAPS.get(type(node.ops[0]))
                if swap_cls is not None:
                    node.ops[0] = swap_cls()
            elif kind == "bool" and isinstance(node, ast.BoolOp):
                node.op = ast.Or() if isinstance(node.op, ast.And) else ast.And()
            break
        ast.fix_missing_locations(cloned)
        try:
            mutated_src = ast.unparse(cloned) + "\n"
            compile(mutated_src, rel_file, "exec")
        except (SyntaxError, ValueError):
            continue
        if mutated_src != source:
            mutants.append(
                {
                    "id": f"AST-{Path(rel_file).stem}-{m_idx:02d}",
                    "file": rel_file,
                    "description": f"Python AST mutation ({desc})",
                    "mutated_source": mutated_src,
                }
            )
    return mutants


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
    backend_src = repo_root / "backend"
    if backend_src.is_dir():
        os.symlink(backend_src.resolve(), sandbox / "backend")
    for rel_file in ("package.json", "CHANGELOG.md", "AGENTS.md", "CLAUDE.md", ".releaserc.json", "README.md", "docker-compose.yml"):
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
            elif item.name in {"dist", ".wrangler", ".stryker-tmp", "reports", "coverage"}:
                continue
            elif item.is_dir():
                shutil.copytree(item, dst, symlinks=True)
            else:
                shutil.copy2(item, dst)


def _is_compile_or_syntax_error(output: str, *, is_python: bool = False) -> bool:
    if is_python:
        # Python mutant syntax is verified directly via ast.parse() before running tests;
        # only treat unindented top-level Python IndentationError/SyntaxError tracebacks (outside AssertionError) as compile errors.
        if "AssertionError:" in output:
            return False
        return bool(re.search(r"^(?:SyntaxError|IndentationError|TabError):", output, re.MULTILINE))
    return "Transform failed with" in output


def _run_module_mutants_worker(
    repo_root: Path,
    mod: str,
    mod_cfg: dict[str, Any],
    mod_mutants: list[dict[str, Any]],
    copy_textream: bool,
) -> tuple[list[str], list[dict[str, Any]], dict[str, int]]:
    """Run all mutants for one module inside its own dedicated isolated sandbox."""
    errors: list[str] = []
    results: list[dict[str, Any]] = []
    totals = {"total": 0, "killed": 0, "survived": 0, "compile_errors": 0}

    with tempfile.TemporaryDirectory(prefix=f"dante-mut-{mod}-") as tmp_dir:
        sandbox = Path(tmp_dir) / "repo"
        sandbox.mkdir()
        _prepare_isolated_sandbox(repo_root, sandbox, copy_textream=copy_textream)

        env = os.environ.copy()
        env["PYTHONPATH"] = str(sandbox)
        env["DANTE_MUTATION_SANDBOX"] = "1"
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
            return errors, results, totals

        if base_proc.returncode != 0:
            tail = "\n".join(((base_proc.stdout or "") + "\n" + (base_proc.stderr or "")).strip().splitlines()[-15:])
            errors.append(
                f"CLEAN BASELINE FAILED for module `{mod}` (rc={base_proc.returncode}) for `{' '.join(cmd)}`. "
                f"Refusing to score mutants against a failing baseline:\n{tail}"
            )
            return errors, results, totals

        for mutant in mod_mutants:
            mid = mutant["id"]
            rel_file = mutant["file"]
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

            totals["total"] += 1
            m_start = time.perf_counter()
            timed_out = False
            compile_error = False
            is_py_target = target_path.suffix == ".py"
            if is_py_target:
                try:
                    ast.parse(mutated)
                except SyntaxError:
                    compile_error = True
            killed = False
            if not compile_error:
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
                        combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
                        if proc.returncode != 0 and _is_compile_or_syntax_error(combined, is_python=is_py_target):
                            compile_error = True
                            killed = False
                        else:
                            killed = proc.returncode != 0
                    except subprocess.TimeoutExpired:
                        killed = True
                        timed_out = True
                finally:
                    target_path.write_text(original, encoding="utf-8")

            dur = round(time.perf_counter() - m_start, 2)
            if compile_error:
                totals["compile_errors"] += 1
                errors.append(f"COMPILE ERROR in mutant {mid} ({rel_file}): invalid syntax does not count as killed.")
            elif killed:
                totals["killed"] += 1
            else:
                totals["survived"] += 1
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
                    "compile_error": compile_error,
                    "timed_out": timed_out,
                    "duration_s": dur,
                }
            )
    return errors, results, totals


MIN_PYTHON_AST_MUTATION_SCORE_PERCENT = 60.0


def run_mutation_testing(
    repo_root: Path = REPO_ROOT,
    *,
    only_modules: set[str] | None = None,
    only_mutant_ids: set[str] | None = None,
    include_ast_mutants: bool = False,
) -> CheckOutcome:
    """Run targeted + optional Python AST mutations in isolated parallel sandboxes and assert score baselines."""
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

    by_module: dict[str, list[dict[str, Any]]] = {}
    for m in mutants:
        by_module.setdefault(m["module"], []).append(m)

    valid_modules: list[str] = []
    for mod in sorted(by_module):
        if mod not in baselines:
            errors.append(f"Unknown mutation module `{mod}`.")
        else:
            valid_modules.append(mod)

    max_workers = min(3, max(1, len(valid_modules)))
    with ThreadPoolExecutor(max_workers=max_workers) as pool:
        futures = {
            mod: pool.submit(
                _run_module_mutants_worker,
                repo_root,
                mod,
                baselines[mod],
                by_module[mod],
                any(str(m.get("file", "")).startswith("Textream/") for m in by_module[mod]),
            )
            for mod in valid_modules
        }
        for mod in valid_modules:
            m_errs, m_res, m_tot = futures[mod].result()
            errors.extend(m_errs)
            results.extend(m_res)
            if m_tot["total"] > 0:
                module_totals[mod] = m_tot

    ast_summary: dict[str, Any] | None = None
    if include_ast_mutants and only_mutant_ids is None:
        ast_killed = 0
        ast_total = 0
        ast_survived: list[dict[str, Any]] = []
        with tempfile.TemporaryDirectory(prefix="dante-ast-mut-") as tmp_dir:
            sandbox = Path(tmp_dir) / "repo"
            sandbox.mkdir()
            _prepare_isolated_sandbox(repo_root, sandbox, copy_textream=False)
            env = os.environ.copy()
            env["PYTHONPATH"] = str(sandbox)
            env["DANTE_MUTATION_SANDBOX"] = "1"
            for mod_name, rel_file, test_cmd in AST_MUTATION_TARGETS:
                if only_modules is not None and mod_name not in only_modules:
                    continue
                target_path = sandbox / rel_file
                if not target_path.is_file():
                    errors.append(f"AST mutation target missing: `{rel_file}`.")
                    continue
                # Verify clean baseline BEFORE injecting AST mutations (refuse false kills on broken baseline).
                try:
                    ast_base = subprocess.run(
                        test_cmd,
                        cwd=str(sandbox),
                        env=env,
                        capture_output=True,
                        text=True,
                        check=False,
                        timeout=60,
                    )
                except (FileNotFoundError, subprocess.TimeoutExpired) as exc:
                    errors.append(f"AST CLEAN BASELINE FAILED for `{rel_file}`: {exc}")
                    continue
                if ast_base.returncode != 0:
                    errors.append(
                        f"AST CLEAN BASELINE FAILED for `{rel_file}` (rc={ast_base.returncode}); refusing to score AST mutants."
                    )
                    continue

                original = target_path.read_text(encoding="utf-8")
                for ast_m in _generate_python_ast_mutants(original, rel_file, max_mutants=10):
                    ast_total += 1
                    try:
                        target_path.write_text(ast_m["mutated_source"], encoding="utf-8")
                        proc = subprocess.run(
                            test_cmd,
                            cwd=str(sandbox),
                            env=env,
                            capture_output=True,
                            text=True,
                            check=False,
                            timeout=60,
                        )
                        combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
                        killed = proc.returncode != 0 and not _is_compile_or_syntax_error(combined, is_python=True)
                    except subprocess.TimeoutExpired:
                        killed = True
                    finally:
                        target_path.write_text(original, encoding="utf-8")
                    if killed:
                        ast_killed += 1
                    else:
                        ast_survived.append({"id": ast_m["id"], "file": rel_file, "description": ast_m["description"]})
        ast_score = round((ast_killed / ast_total) * 100.0, 2) if ast_total else 0.0
        min_ast_req = float(cfg.get("minimum_ast_mutation_score_percent", MIN_PYTHON_AST_MUTATION_SCORE_PERCENT))
        if ast_total == 0:
            errors.append("Python AST mutation run generated 0 mutants.")
        elif ast_score < min_ast_req:
            errors.append(
                f"Python AST mutation score {ast_score}% dropped below required minimum {min_ast_req}% "
                f"({ast_killed}/{ast_total} killed)."
            )
        ast_summary = {
            "total": ast_total,
            "killed": ast_killed,
            "survived": len(ast_survived),
            "score_percent": ast_score,
            "min_score_percent": min_ast_req,
            "passed": ast_total > 0 and ast_score >= min_ast_req,
            "surviving_details": ast_survived,
        }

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

    metrics: dict[str, Any] = {
        "total_mutants": total_all,
        "killed_mutants": killed_all,
        "surviving_mutants": total_all - killed_all,
        "overall_score_percent": overall_score,
        "module_scores": module_scores,
        "results": results,
    }
    if ast_summary is not None:
        metrics["python_ast_mutants"] = ast_summary

    return CheckOutcome(
        name="mutation_testing",
        passed=len(errors) == 0,
        summary=f"Killed {killed_all}/{total_all} mutants ({overall_score}%) in {round(time.perf_counter() - t0, 2)}s.",
        errors=errors,
        metrics=metrics,
    )
