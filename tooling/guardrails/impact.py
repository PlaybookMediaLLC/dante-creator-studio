"""Architectural Dependency Graph & Change-Impact Analysis Engine (`ADR-005`).

Builds a directed module dependency graph (`verification/dependency-graph.json`)
across TypeScript/TSX, Python, Swift, workflows, and verification infrastructure,
and maps any set of modified files (or git diff against `--base-ref`) to:
- Direct and transitive impacted files
- Impacted Golden Paths (`GP-01` .. `GP-12`)
- Impacted Invariants (`INV-01` .. `INV-16`)
- Impacted Formal Specs (`SPEC-*`)
- Verification Tier (`0` .. `4`) and exact runnable commands

Fail-closed design:
- Unrelated docs-only edits stay fast at Tier 0.
- Shared dependencies fan out to EVERY dependent golden path.
- Verification infrastructure, CI workflows, build/dependency manifests, or unknown
  unclassified code changes fail closed to Tier 3 (full regression suite).
"""

from __future__ import annotations

import ast
from collections import deque
import json
from pathlib import Path
import re
import subprocess
from typing import Any

from .registry import load_golden_paths
from .static_guardrails import REPO_ROOT

DEP_GRAPH_REL = "verification/dependency-graph.json"

TS_SINGLE_LINE_IMPORT_RE = re.compile(
    r"""^\s*(?:import|export)\s+(?:type\s+)?(?:[^'"\n;]*?\s+from\s+)?['"]([^'"]+)['"]""",
    re.MULTILINE,
)
TS_MULTILINE_IMPORT_RE = re.compile(
    r"""^\s*(?:import|export)\s+(?:type\s+)?\{[^}]*\}\s+from\s+['"]([^'"]+)['"]""",
    re.MULTILINE,
)
TS_DYNAMIC_IMPORT_RE = re.compile(r"""\bimport\s*\(\s*['"]([^'"]+)['"]\s*\)""")

DOC_ONLY_EXTENSIONS: frozenset[str] = frozenset({".md", ".txt", ".png", ".jpg", ".webp", ".svg", ".gif"})
# Docs files that ARE coupled to application runtime or verification policy (never doc-only fast-path!)
CRITICAL_DOC_FILES: frozenset[str] = frozenset(
    {
        "AGENTS.md",
        "CLAUDE.md",
        "CHANGELOG.md",
        "benchmarks/speech-tracking/PLAN.md",
    }
)
SHARED_INFRA_PREFIXES: tuple[str, ...] = (
    "AGENTS.md",
    "CLAUDE.md",
    "tooling/guardrails/",
    "tooling/pr-video-evidence/",
    "verification/",
    ".github/",
    "fastlane/",
    "package.json",
    "web/package.json",
    "web/package-lock.json",
    "web/vite.config.ts",
    "web/vitest.config.ts",
    "web/tsconfig.json",
    "web/wrangler.jsonc",
    "Textream/Textream.xcodeproj/",
    "Textream/Vendor/",
)


def _iter_ts_import_specs(text: str) -> list[str]:
    specs: list[str] = []
    seen: set[str] = set()
    for pat in (TS_SINGLE_LINE_IMPORT_RE, TS_MULTILINE_IMPORT_RE, TS_DYNAMIC_IMPORT_RE):
        for m in pat.finditer(text):
            spec = m.group(1)
            if spec not in seen:
                seen.add(spec)
                specs.append(spec)
    return specs


def _resolve_ts_import(src: Path, spec: str, repo_root: Path) -> str | None:
    repo_root = repo_root.resolve()
    clean_spec = spec.split("?", 1)[0]
    if not clean_spec.startswith("."):
        return None
    base = (src.parent / clean_spec).resolve()
    candidates: list[Path] = [base]
    if base.suffix in (".js", ".mjs", ".cjs", ".jsx"):
        stem = base.with_suffix("")
        for ext in (".ts", ".tsx", ".mts", ".cts"):
            candidates.append(Path(str(stem) + ext))
    for ext in (".ts", ".tsx", ".js", ".css", ".md"):
        candidates.append(Path(str(base) + ext))
    for idx in ("index.ts", "index.tsx"):
        candidates.append(base / idx)
    for cand in candidates:
        if cand.is_file():
            try:
                return cand.relative_to(repo_root).as_posix()
            except ValueError:
                return None
    return None


def _resolve_py_import(src: Path, mod: str, repo_root: Path) -> str | None:
    repo_root = repo_root.resolve()
    if not mod:
        return None
    if mod.startswith("."):
        dots = len(mod) - len(mod.lstrip("."))
        tail = mod.lstrip(".")
        base = src.parent.resolve()
        for _ in range(dots - 1):
            base = base.parent
        rel_parts = tail.split(".") if tail else []
        cand_dir = base.joinpath(*rel_parts)
        for cand in (cand_dir.with_suffix(".py"), cand_dir / "__init__.py"):
            if cand.is_file():
                try:
                    return cand.relative_to(repo_root).as_posix()
                except ValueError:
                    return None
        return None
    parts = mod.split(".")
    cand_dir = repo_root.joinpath(*parts)
    for cand in (cand_dir.with_suffix(".py"), cand_dir / "__init__.py"):
        if cand.is_file():
            try:
                return cand.relative_to(repo_root).as_posix()
            except ValueError:
                return None
    return None


def build_dependency_graph(repo_root: Path = REPO_ROOT) -> dict[str, Any]:
    """Build directed file->dependencies and reverse dependency->dependents maps."""
    repo_root = repo_root.resolve()
    edges: dict[str, set[str]] = {}

    def _add_edge(src_rel: str, dst_rel: str) -> None:
        if src_rel == dst_rel:
            return
        edges.setdefault(src_rel, set()).add(dst_rel)

    # 1. TypeScript / TSX imports in web/src and web/tests
    for base_rel in ("web/src", "web/tests"):
        base_dir = repo_root / base_rel
        if not base_dir.is_dir():
            continue
        for f in sorted(base_dir.rglob("*")):
            if not f.is_file() or f.suffix not in (".ts", ".tsx"):
                continue
            src_rel = f.relative_to(repo_root).as_posix()
            edges.setdefault(src_rel, set())
            text = f.read_text(encoding="utf-8", errors="ignore")
            for spec in _iter_ts_import_specs(text):
                target = _resolve_ts_import(f, spec, repo_root)
                if target:
                    _add_edge(src_rel, target)

    # 2. Python imports in tooling/, scripts/, tests/ (AST-parsed so comments/strings never create false edges)
    for base_rel in ("tooling", "scripts", "tests"):
        base_dir = repo_root / base_rel
        if not base_dir.is_dir():
            continue
        for f in sorted(base_dir.rglob("*.py")):
            src_rel = f.relative_to(repo_root).as_posix()
            edges.setdefault(src_rel, set())
            text = f.read_text(encoding="utf-8", errors="ignore")
            try:
                tree = ast.parse(text)
            except SyntaxError:
                continue
            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    for alias in node.names:
                        target = _resolve_py_import(f, alias.name, repo_root)
                        if target:
                            _add_edge(src_rel, target)
                elif isinstance(node, ast.ImportFrom):
                    mod_spec = ("." * node.level) + (node.module or "")
                    target = _resolve_py_import(f, mod_spec, repo_root)
                    if target:
                        _add_edge(src_rel, target)
                    elif node.level > 0 and not node.module:
                        for alias in node.names:
                            sub_target = _resolve_py_import(f, ("." * node.level) + alias.name, repo_root)
                            if sub_target:
                                _add_edge(src_rel, sub_target)

    # 3. Registry-declared cross-module & Swift dependencies
    gp_doc = load_golden_paths(repo_root)
    for gp in gp_doc.get("golden_paths", []):
        for canon in gp.get("canonical_implementation", []):
            edges.setdefault(canon, set())
            for dep in gp.get("transitive_dependencies", []):
                if (repo_root / dep).exists():
                    _add_edge(canon, dep)

    # Compute reverse adjacency: modifying `dep` impacts every `src` that depends on `dep`.
    reverse_edges: dict[str, set[str]] = {}
    for src, deps in edges.items():
        reverse_edges.setdefault(src, set())
        for dep in deps:
            reverse_edges.setdefault(dep, set()).add(src)

    return {
        "schema_version": 1,
        "node_count": len(set(edges.keys()) | set(reverse_edges.keys())),
        "edge_count": sum(len(v) for v in edges.values()),
        "dependencies": {k: sorted(v) for k, v in sorted(edges.items())},
        "dependents": {k: sorted(v) for k, v in sorted(reverse_edges.items())},
    }


def write_dependency_graph(repo_root: Path = REPO_ROOT) -> Path:
    repo_root = repo_root.resolve()
    graph = build_dependency_graph(repo_root)
    out = repo_root / DEP_GRAPH_REL
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(graph, indent=2) + "\n", encoding="utf-8")
    return out


def _is_unrelated_doc(rel: str) -> bool:
    if rel in CRITICAL_DOC_FILES:
        return False
    if rel.startswith(("docs/adr/", "docs/verification/", "docs/video.")):
        return False
    p = Path(rel)
    if p.suffix.lower() not in DOC_ONLY_EXTENSIONS:
        return False
    return rel == "README.md" or rel == "SECURITY.md" or rel.startswith("docs/")


def get_changed_files_from_git(base_ref: str, repo_root: Path = REPO_ROOT) -> list[str]:
    repo_root = repo_root.resolve()
    verify = subprocess.run(
        ["git", "-C", str(repo_root), "rev-parse", "--verify", "--quiet", base_ref],
        capture_output=True,
        text=True,
        check=False,
    )
    if verify.returncode != 0:
        raise ValueError(f"Unable to resolve git base ref `{base_ref}` in `{repo_root}`.")

    changed: set[str] = set()
    for args in (
        ["git", "-C", str(repo_root), "diff", "--no-renames", "--name-only", "--diff-filter=ACMRD", f"{base_ref}...HEAD"],
        ["git", "-C", str(repo_root), "diff", "--no-renames", "--name-only", "--diff-filter=ACMRD", base_ref],
        ["git", "-C", str(repo_root), "ls-files", "--others", "--exclude-standard"],
    ):
        proc = subprocess.run(args, capture_output=True, text=True, check=False)
        if proc.returncode != 0:
            raise ValueError(f"Git command failed (`{' '.join(args)}`): {proc.stderr.strip()}")
        changed.update(line.strip() for line in proc.stdout.splitlines() if line.strip())
    return sorted(changed)


def _transitive_closure(start_files: list[str], dependents: dict[str, list[str]]) -> set[str]:
    visited: set[str] = set()
    queue: deque[str] = deque(start_files)
    while queue:
        curr = queue.popleft()
        if curr in visited:
            continue
        visited.add(curr)
        for nxt in dependents.get(curr, []):
            if nxt not in visited:
                queue.append(nxt)
    return visited


def analyze_impact(
    changed_files: list[str],
    repo_root: Path = REPO_ROOT,
) -> dict[str, Any]:
    """Map changed files to transitive dependents, impacted Golden Paths, invariants, specs, and CI tier."""
    repo_root = repo_root.resolve()
    graph = build_dependency_graph(repo_root)
    dependents = graph["dependents"]
    gp_doc = load_golden_paths(repo_root)
    golden_paths = gp_doc.get("golden_paths", [])

    spec_map_path = repo_root / "verification/specs/spec-map.json"
    spec_map = json.loads(spec_map_path.read_text(encoding="utf-8")) if spec_map_path.is_file() else {"specifications": []}

    # BFS over reverse dependency graph to capture all transitive dependents.
    transitive_impacted = _transitive_closure(changed_files, dependents)

    # Check whether every changed file is pure unrelated documentation AND has zero code dependents.
    if (
        changed_files
        and all(_is_unrelated_doc(f) for f in changed_files)
        and not (transitive_impacted - set(changed_files))
    ):
        return {
            "changed_files": sorted(changed_files),
            "transitive_impacted_files": sorted(transitive_impacted),
            "tier": 0,
            "tier_reason": "Unrelated documentation-only change; fast Tier 0 static/registry/integrity checks suffice.",
            "fail_closed": False,
            "unmapped_files": [],
            "impacted_golden_paths": [],
            "impacted_invariants": [],
            "impacted_formal_specs": [],
            "recommended_commands": [
                "python3 -B tooling/guardrails/cli.py static",
                "python3 -B tooling/guardrails/cli.py integrity",
            ],
            "macos_ci_required": False,
        }

    # Check for shared/critical infrastructure changes -> fail closed to Tier 3.
    shared_infra_touched = [
        f for f in changed_files if any(f == pref or f.startswith(pref) for pref in SHARED_INFRA_PREFIXES)
    ]

    gp_file_sets: dict[str, set[str]] = {}
    gp_test_sets: dict[str, set[str]] = {}
    for gp in golden_paths:
        gp_file_sets[gp["id"]] = (
            set(gp.get("canonical_implementation", []))
            | set(gp.get("protected_files", []))
            | set(gp.get("transitive_dependencies", []))
        )
        gp_test_sets[gp["id"]] = {
            p for layer in gp.get("tests", {}).values() if isinstance(layer, list) for p in layer
        }

    impacted_gps: list[str] = []
    impacted_invs: set[str] = set()
    impacted_specs: set[str] = set()
    macos_required = False
    web_touched = False
    python_touched = False
    go_touched = False

    for gp in golden_paths:
        gid = gp["id"]
        if (gp_file_sets[gid] | gp_test_sets[gid]) & transitive_impacted:
            impacted_gps.append(gid)
            impacted_invs.update(gp.get("invariants", []))
            if gp.get("platform_execution") in ("macos", "both"):
                macos_required = True

    all_mapped_gp_files = set().union(*gp_file_sets.values(), *gp_test_sets.values()) if golden_paths else set()
    unmapped_files: list[str] = []
    for f in changed_files:
        if _is_unrelated_doc(f) or f in shared_infra_touched:
            continue
        file_closure = _transitive_closure([f], dependents)
        if not (file_closure & all_mapped_gp_files):
            unmapped_files.append(f)

    for spec in spec_map.get("specifications", []):
        spec_files = (
            {spec["tla_file"], spec["cfg_file"]}
            | set(spec.get("protected_implementation_files", []))
            | {bm["tla_file"] for bm in spec.get("buggy_models", [])}
        )
        if spec_files & transitive_impacted:
            impacted_specs.add(spec["id"])

    for f in transitive_impacted:
        if f.startswith("web/"):
            web_touched = True
        if f.startswith(("scripts/", "tooling/", "tests/", "verification/")):
            python_touched = True
        if f.startswith("benchmarks/"):
            go_touched = True
        if f.startswith("Textream/"):
            macos_required = True

    fail_closed = False
    if shared_infra_touched:
        tier = 3
        tier_reason = f"Shared or verification infrastructure modified ({shared_infra_touched[:3]}); escalating to Tier 3 full regression."
        fail_closed = True
        impacted_gps = [gp["id"] for gp in golden_paths]
        impacted_specs.update(s["id"] for s in spec_map.get("specifications", []))
    elif unmapped_files:
        # ANY unmapped non-doc code file fails closed to Tier 3 (prevents piggybacking on a mapped file!).
        tier = 3
        tier_reason = (
            f"Unmapped file(s) {unmapped_files[:3]} could not be confidently scoped to a registered golden path; "
            "failing closed to Tier 3."
        )
        fail_closed = True
        impacted_gps = [gp["id"] for gp in golden_paths]
        impacted_specs.update(s["id"] for s in spec_map.get("specifications", []))
    elif impacted_gps:
        tier = 2
        tier_reason = f"Golden path(s) {sorted(impacted_gps)} impacted directly or transitively."
    else:
        tier = 0
        tier_reason = "No modified files detected."

    commands: list[str] = [
        "python3 -B tooling/guardrails/cli.py static",
        "python3 -B tooling/guardrails/cli.py integrity",
    ]
    if tier >= 2 and impacted_specs:
        commands.append("python3 -B tooling/guardrails/cli.py formal")
    if tier == 3 or web_touched:
        commands.extend(
            [
                "npm --prefix web run lint",
                "npm --prefix web run depcruise",
                "npm --prefix web run typecheck",
                "npm --prefix web run test",
                "npm --prefix web run build",
                "python3 -B tooling/guardrails/cli.py web-budgets",
                "python3 -B tooling/guardrails/cli.py e2e --with-perf",
            ]
        )
    if tier == 3 or python_touched:
        commands.append("python3 -B -m unittest discover -s tests -p 'test_*.py' -v")
    if tier == 3 or any(
        f in {"AGENTS.md", "CLAUDE.md"} or f.startswith(("tooling/agent-evals/", ".agents/skills/"))
        for f in changed_files
    ):
        commands.append("python3 -B tooling/agent-evals/runner.py --validate-datasets --run-graders")
    if tier == 3 or bool({"GP-08", "GP-09", "GP-10", "GP-11", "GP-12"} & set(impacted_gps)):
        commands.append("python3 -B tooling/guardrails/cli.py mutate")
    if tier == 3 or go_touched:
        commands.append("(cd benchmarks/speech-tracking && go test -race run.go run_test.go) && (cd benchmarks/desktop && go test -race run.go download_test.go)")

    return {
        "changed_files": sorted(changed_files),
        "transitive_impacted_files": sorted(transitive_impacted),
        "tier": tier,
        "tier_reason": tier_reason,
        "fail_closed": fail_closed,
        "unmapped_files": sorted(unmapped_files),
        "impacted_golden_paths": sorted(set(impacted_gps)),
        "impacted_invariants": sorted(impacted_invs),
        "impacted_formal_specs": sorted(impacted_specs),
        "recommended_commands": commands,
        "macos_ci_required": macos_required,
    }
