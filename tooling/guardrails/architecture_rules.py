"""Executable mechanical enforcement of Core Architectural ADRs (`ADR-001` – `ADR-013`).

Every violation reports:
  [RULE-ID / ADR-NNN] <file>:<line>: <reason> | Remediation: <expected fix>
"""

from __future__ import annotations

import ast
import json
from pathlib import Path
import re

from .registry import load_golden_paths, load_invariants
from .static_guardrails import CheckOutcome, REPO_ROOT

TS_SINGLE_LINE_IMPORT_RE = re.compile(
    r"""^\s*(?:import|export)\s+(?:type\s+)?(?:[^'"\n;]*?\s+from\s+)?['"]([^'"]+)['"]""",
    re.MULTILINE,
)
TS_MULTILINE_IMPORT_RE = re.compile(
    r"""^\s*(?:import|export)\s+(?:type\s+)?\{[^}]*\}\s+from\s+['"]([^'"]+)['"]""",
    re.MULTILINE,
)
TS_DYNAMIC_IMPORT_RE = re.compile(r"""\bimport\s*\(\s*['"]([^'"]+)['"]\s*\)""")


def _iter_python_imports(text: str) -> list[tuple[int, str]]:
    """Extract (lineno, module_spec) pairs from Python source via ast.parse (ignores comments/docstrings)."""
    try:
        tree = ast.parse(text)
    except SyntaxError:
        return []
    found: list[tuple[int, str]] = []
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            for alias in node.names:
                found.append((node.lineno, alias.name))
        elif isinstance(node, ast.ImportFrom):
            prefix = "." * node.level
            mod = f"{prefix}{node.module or ''}"
            if mod:
                found.append((node.lineno, mod))
    return found


def _fmt_violation(rule_id: str, adr: str, location: str, reason: str, remediation: str) -> str:
    return f"[{rule_id} / {adr}] {location}: {reason} | Remediation: {remediation}"


_REGEX_PRECEDING_CHARS = frozenset("=([{,;:!&|?+-*%^~<>")
_REGEX_PRECEDING_KEYWORDS = frozenset(
    {"return", "throw", "case", "in", "of", "typeof", "void", "delete", "else", "do", "new", "yield", "await"}
)


def _can_start_js_regex(prev_non_ws_char: str, prev_word: str) -> bool:
    if not prev_non_ws_char:
        return True
    if prev_non_ws_char in _REGEX_PRECEDING_CHARS:
        return True
    if prev_word in _REGEX_PRECEDING_KEYWORDS:
        return True
    return False


def _strip_js_comments(text: str) -> str:
    """Remove // and /* ... */ JS/TS comments while preserving strings, regex literals (incl. `[/*]`), and newlines."""
    out: list[str] = []
    i = 0
    n = len(text)
    prev_non_ws = ""
    prev_word = ""
    while i < n:
        ch = text[i]
        if ch in ("'", '"', "`"):
            quote = ch
            out.append(ch)
            i += 1
            while i < n:
                c = text[i]
                out.append(c)
                if c == "\\" and i + 1 < n:
                    out.append(text[i + 1])
                    i += 2
                    continue
                i += 1
                if c == quote:
                    break
            prev_non_ws = quote
            prev_word = ""
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            i += 2
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            end_idx = text.find("*/", i + 2)
            if end_idx == -1:
                # Never allow an unclosed `/*` (e.g. inside an exotic regex) to blind the rest of the file.
                out.append("/*")
                i += 2
                prev_non_ws = "*"
                prev_word = ""
                continue
            out.append("\n" * text[i + 2 : end_idx].count("\n"))
            i = end_idx + 2
            continue
        if ch == "/" and _can_start_js_regex(prev_non_ws, prev_word):
            # Lex JS regex literal `/.../` respecting `\.` escapes and `[...]` character classes.
            j = i + 1
            in_class = False
            closed = False
            while j < n and text[j] != "\n":
                rc = text[j]
                if rc == "\\" and j + 1 < n:
                    j += 2
                    continue
                if rc == "[":
                    in_class = True
                elif rc == "]" and in_class:
                    in_class = False
                elif rc == "/" and not in_class:
                    j += 1
                    while j < n and text[j].isalpha():
                        j += 1
                    closed = True
                    break
                j += 1
            if closed:
                out.append(text[i:j])
                i = j
                prev_non_ws = "/"
                prev_word = ""
                continue
        if ch.isalnum() or ch in ("_", "$"):
            start = i
            while i < n and (text[i].isalnum() or text[i] in ("_", "$")):
                i += 1
            word = text[start:i]
            out.append(word)
            prev_non_ws = word[-1]
            prev_word = word
            continue
        out.append(ch)
        if not ch.isspace():
            prev_non_ws = ch
            prev_word = ""
        i += 1
    return "".join(out)


def _iter_ts_imports_with_offsets(text: str) -> list[tuple[int, str]]:
    found: list[tuple[int, str]] = []
    for pat in (TS_SINGLE_LINE_IMPORT_RE, TS_MULTILINE_IMPORT_RE, TS_DYNAMIC_IMPORT_RE):
        for m in pat.finditer(text):
            found.append((m.start(), m.group(1)))
    return found


def _resolve_ts_relative(src_file: Path, spec: str, repo_root: Path) -> str | None:
    repo_root = repo_root.resolve()
    clean_spec = spec.split("?", 1)[0]
    if not clean_spec.startswith("."):
        return None
    base = (src_file.parent / clean_spec).resolve()
    candidates: list[Path] = [base]
    if base.suffix in (".js", ".mjs", ".cjs", ".jsx"):
        stem = base.with_suffix("")
        for ext in (".ts", ".tsx", ".mts", ".cts"):
            candidates.append(Path(str(stem) + ext))
    for ext in (".ts", ".tsx", "/index.ts", "/index.tsx"):
        candidates.append(Path(str(base) + ext))
    for cand in candidates:
        if cand.is_file():
            try:
                return cand.relative_to(repo_root).as_posix()
            except ValueError:
                return None
    try:
        return base.relative_to(repo_root).as_posix()
    except ValueError:
        return None


def _extract_balanced_call(text: str, open_paren_idx: int) -> str:
    depth = 0
    in_quote: str | None = None
    i = open_paren_idx
    n = len(text)
    while i < n:
        ch = text[i]
        if in_quote:
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == in_quote:
                in_quote = None
            i += 1
            continue
        if ch in ("'", '"', "`"):
            in_quote = ch
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return text[open_paren_idx : i + 1]
        i += 1
    return text[open_paren_idx:]


def check_arch_001_canonical_url_policy(repo_root: Path = REPO_ROOT) -> list[str]:
    """ARCH-001 (ADR-001): Enforce one canonical URL allowlist owner (`web/src/server/urlPolicy.ts`)."""
    repo_root = repo_root.resolve()
    errors: list[str] = []
    server_dir = repo_root / "web/src/server"
    if not server_dir.is_dir():
        return errors

    canonical = server_dir / "urlPolicy.ts"
    if not canonical.is_file():
        errors.append(
            _fmt_violation(
                "ARCH-001",
                "ADR-001",
                "web/src/server/urlPolicy.ts",
                "Missing canonical URL security policy module.",
                "Restore `web/src/server/urlPolicy.ts` as the single URL allowlist owner.",
            )
        )
        return errors

    dup_const_re = re.compile(
        r"\b(?:const|let|var)\s+(?:ALLOWED_(?:APPCAST|DOWNLOAD|RELEASE_NOTES)_HOSTS|GITHUB_(?:REPO|RELEASE)_PREFIXES)\b(?:\s*:\s*[^=]+)?\s*="
    )
    dup_fn_re = re.compile(
        r"\b(?:function\s+|(?:const|let|var)\s+)(?:hasUnsafePathTraversal|isAllowed(?:Appcast|ReleaseNotes|GitHubDownload)Url|parseAllowedGitHubDownloadUrl)\b"
    )
    dup_host_set_re = re.compile(
        r"new\s+Set\s*(?:<[^>]+>)?\s*\(\s*\[[^\]]*(?:github\.com|githubusercontent\.com|usedante\.app)[^\]]*\]",
        re.IGNORECASE | re.DOTALL,
    )

    for ts_file in sorted(server_dir.rglob("*.ts*")):
        if ts_file.resolve() == canonical.resolve():
            continue
        rel = ts_file.relative_to(repo_root).as_posix()
        raw_text = ts_file.read_text(encoding="utf-8", errors="ignore")
        text = _strip_js_comments(raw_text)
        for lineno, line in enumerate(text.splitlines(), 1):
            if dup_const_re.search(line) or dup_fn_re.search(line):
                errors.append(
                    _fmt_violation(
                        "ARCH-001",
                        "ADR-001",
                        f"{rel}:{lineno}",
                        f"Duplicate URL allowlist/validator definition outside canonical owner: `{line.strip()}`.",
                        "Import and delegate to `web/src/server/urlPolicy.ts` instead of duplicating host/path checks.",
                    )
                )
        for m in dup_host_set_re.finditer(text):
            lineno = text[: m.start()].count("\n") + 1
            errors.append(
                _fmt_violation(
                    "ARCH-001",
                    "ADR-001",
                    f"{rel}:{lineno}",
                    "Duplicate host allowlist `new Set([...])` outside `web/src/server/urlPolicy.ts`.",
                    "Import canonical host allowlists/validators from `./urlPolicy` instead of redefining host sets.",
                )
            )
        # Any server file that parses URLs for allowlisting must genuinely import urlPolicy.
        if ("sanitizeGitHubUrl" in text or "fetchWithValidatedRedirects" in text):
            imports = [
                _resolve_ts_relative(ts_file, spec, repo_root)
                for _, spec in _iter_ts_imports_with_offsets(text)
            ]
            if "web/src/server/urlPolicy.ts" not in imports:
                errors.append(
                    _fmt_violation(
                        "ARCH-001",
                        "ADR-001",
                        rel,
                        "Server URL validation does not import canonical `./urlPolicy`.",
                        "Import `isAllowedAppcastUrl` / `parseAllowedGitHubDownloadUrl` from `./urlPolicy`.",
                    )
                )
    return errors


def check_arch_003_module_boundaries(repo_root: Path = REPO_ROOT) -> list[str]:
    """ARCH-003 (ADR-003): Enforce directional web & tooling architectural boundaries."""
    repo_root = repo_root.resolve()
    errors: list[str] = []

    data_dir = repo_root / "web/src/data"
    if data_dir.is_dir():
        for ts_file in sorted(data_dir.rglob("*.ts*")):
            rel = ts_file.relative_to(repo_root).as_posix()
            text = _strip_js_comments(ts_file.read_text(encoding="utf-8", errors="ignore"))
            for offset, spec in _iter_ts_imports_with_offsets(text):
                resolved = _resolve_ts_relative(ts_file, spec, repo_root)
                if resolved and resolved.startswith(("web/src/server/", "web/src/routes/", "web/src/components/")):
                    lineno = text[:offset].count("\n") + 1
                    errors.append(
                        _fmt_violation(
                            "ARCH-003",
                            "ADR-003",
                            f"{rel}:{lineno}",
                            f"Pure data layer imports forbidden upper layer `{resolved}`.",
                            "Keep `web/src/data/` dependency-free from server, route, and component modules.",
                        )
                    )

    comp_dir = repo_root / "web/src/components"
    if comp_dir.is_dir():
        for ts_file in sorted(comp_dir.rglob("*.ts*")):
            rel = ts_file.relative_to(repo_root).as_posix()
            text = _strip_js_comments(ts_file.read_text(encoding="utf-8", errors="ignore"))
            for offset, spec in _iter_ts_imports_with_offsets(text):
                resolved = _resolve_ts_relative(ts_file, spec, repo_root)
                if resolved and resolved.startswith("web/src/server/"):
                    lineno = text[:offset].count("\n") + 1
                    errors.append(
                        _fmt_violation(
                            "ARCH-003",
                            "ADR-003",
                            f"{rel}:{lineno}",
                            f"Client component imports server-only module `{resolved}`.",
                            "Pass data through route loaders / `createServerFn` instead of importing server internals into client components.",
                        )
                    )

    guardrails_dir = repo_root / "tooling/guardrails"
    if guardrails_dir.is_dir():
        for py_file in sorted(guardrails_dir.rglob("*.py")):
            rel = py_file.relative_to(repo_root).as_posix()
            text = py_file.read_text(encoding="utf-8", errors="ignore")
            for lineno, mod in _iter_python_imports(text):
                if mod == "tests" or mod.startswith("tests."):
                    errors.append(
                        _fmt_violation(
                            "ARCH-003",
                            "ADR-003",
                            f"{rel}:{lineno}",
                            f"Production guardrail module imports test package `{mod}`.",
                            "Keep `tooling/guardrails/` independent of `tests/`.",
                        )
                    )
    return errors


def check_arch_004_security_boundaries_and_type_safety(repo_root: Path = REPO_ROOT) -> list[str]:
    """ARCH-004 (ADR-004, ADR-008): Enforce security headers on every route Response and ban type/lint bypasses across web/src/."""
    repo_root = repo_root.resolve()
    errors: list[str] = []

    routes_dir = repo_root / "web/src/routes"
    if routes_dir.is_dir():
        for route_file in sorted(routes_dir.rglob("*.ts*")):
            rel = route_file.relative_to(repo_root).as_posix()
            text = _strip_js_comments(route_file.read_text(encoding="utf-8", errors="ignore"))
            for m in re.finditer(r"\bnew\s+Response\s*\(", text):
                call_src = _extract_balanced_call(text, m.end() - 1)
                if "X-Content-Type-Options" not in call_src:
                    lineno = text[: m.start()].count("\n") + 1
                    errors.append(
                        _fmt_violation(
                            "ARCH-004",
                            "ADR-008",
                            f"{rel}:{lineno}",
                            "Server route returns `new Response(...)` without `X-Content-Type-Options: nosniff`.",
                            "Add `'X-Content-Type-Options': 'nosniff'` to every server route Response header.",
                        )
                    )

    web_src_dir = repo_root / "web/src"
    forbidden_ts_bypasses: tuple[tuple[str, re.Pattern[str]], ...] = (
        ("@ts-ignore", re.compile(r"@ts-ignore\b")),
        ("@ts-expect-error", re.compile(r"@ts-expect-error\b")),
        ("@ts-nocheck", re.compile(r"@ts-nocheck\b")),
        ("eslint-disable", re.compile(r"eslint-disable")),
        ("biome-ignore", re.compile(r"biome-ignore")),
        ("as any", re.compile(r"\bas\s+any\b")),
    )
    if web_src_dir.is_dir():
        for ts_file in sorted(web_src_dir.rglob("*.ts*")):
            if ts_file.name == "routeTree.gen.ts":
                continue
            rel = ts_file.relative_to(repo_root).as_posix()
            for lineno, line in enumerate(ts_file.read_text(encoding="utf-8", errors="ignore").splitlines(), 1):
                for label, pat in forbidden_ts_bypasses:
                    if pat.search(line):
                        errors.append(
                            _fmt_violation(
                                "ARCH-004",
                                "ADR-008",
                                f"{rel}:{lineno}",
                                f"Forbidden type/lint suppression `{label}` in web source module.",
                                "Fix the underlying type contract instead of suppressing compiler/linter checks.",
                            )
                        )
    return errors


def check_arch_005_concurrency_and_coalescing(repo_root: Path = REPO_ROOT) -> list[str]:
    """ARCH-005 (ADR-009): Enforce single-flight inflightFetch coalescing & explicit manual redirects in web/src/server/."""
    repo_root = repo_root.resolve()
    errors: list[str] = []
    for rel in ("web/src/server/appcast.ts", "web/src/server/releases.ts"):
        path = repo_root / rel
        if not path.is_file():
            continue
        text = _strip_js_comments(path.read_text(encoding="utf-8", errors="ignore"))
        if "inflightFetch" not in text:
            errors.append(
                _fmt_violation(
                    "ARCH-005",
                    "ADR-009",
                    rel,
                    "Cached upstream fetcher missing `inflightFetch` single-flight coalescing.",
                    "Coalesce concurrent cold/expired requests through a shared `inflightFetch` promise.",
                )
            )
        if re.search(r"""redirect\s*:\s*['"]follow['"]""", text):
            errors.append(
                _fmt_violation(
                    "ARCH-005",
                    "ADR-009",
                    rel,
                    "Upstream proxy uses `redirect: 'follow'`, bypassing per-hop allowlist validation.",
                    "Use `redirect: 'manual'` and validate every redirect hop via `urlPolicy.ts`.",
                )
            )
        if not re.search(r"""redirect\s*:\s*['"]manual['"]""", text):
            errors.append(
                _fmt_violation(
                    "ARCH-005",
                    "ADR-009",
                    rel,
                    "Upstream fetcher omits explicit `redirect: 'manual'` (defaulting to automatic redirect following).",
                    "Pass `redirect: 'manual'` on upstream `fetch(...)` calls so redirects cannot escape the allowlist.",
                )
            )
    return errors


def check_arch_006_cross_language_contract_parity(repo_root: Path = REPO_ROOT) -> list[str]:
    """ARCH-006 (ADR-001, ADR-010): Enforce lockstep parity between TypeScript and Python release/changelog contracts."""
    repo_root = repo_root.resolve()
    errors: list[str] = []

    ts_changelog = repo_root / "web/src/data/changelog.ts"
    py_appcast = repo_root / "scripts/generate_appcast.py"
    if ts_changelog.is_file() and py_appcast.is_file():
        ts_text = ts_changelog.read_text(encoding="utf-8", errors="ignore")
        py_text = py_appcast.read_text(encoding="utf-8", errors="ignore")
        ts_m = re.search(r"const\s+INTERNAL_SCOPES(?:\s*:\s*[^=]+)?\s*=\s*new\s+Set\s*(?:<[^>]+>)?\s*\(\[(.*?)\]\)", ts_text, re.DOTALL)
        py_m = re.search(r"INTERNAL_CHANGELOG_SCOPES(?:\s*:\s*[^=]+)?\s*=\s*frozenset\(\{(.*?)\}\)", py_text, re.DOTALL)
        if ts_m is None or py_m is None:
            errors.append(
                _fmt_violation(
                    "ARCH-006",
                    "ADR-010",
                    "web/src/data/changelog.ts <-> scripts/generate_appcast.py",
                    "Unable to extract `INTERNAL_SCOPES` / `INTERNAL_CHANGELOG_SCOPES` declarations (fail-closed).",
                    "Keep canonical `INTERNAL_SCOPES` (TS) and `INTERNAL_CHANGELOG_SCOPES` (Python) definitions intact.",
                )
            )
        else:
            ts_scopes = set(re.findall(r"['\"]([a-z0-9_-]+)['\"]", ts_m.group(1)))
            py_scopes = set(re.findall(r"['\"]([a-z0-9_-]+)['\"]", py_m.group(1)))
            if ts_scopes != py_scopes:
                errors.append(
                    _fmt_violation(
                        "ARCH-006",
                        "ADR-010",
                        "web/src/data/changelog.ts <-> scripts/generate_appcast.py",
                        f"INTERNAL_SCOPES drift detected: TS-only={sorted(ts_scopes - py_scopes)}, Py-only={sorted(py_scopes - ts_scopes)}.",
                        "Keep INTERNAL_SCOPES identical across `web/src/data/changelog.ts` and `scripts/generate_appcast.py`.",
                    )
                )

    stale_repo_targets = (
        "AGENTS.md",
        "CLAUDE.md",
        "package.json",
        ".agents/skills/pr-video-evidence/SKILL.md",
        "docs/MACOS_RELEASE_SIGNING.md",
        "scripts/provision-sparkle-keys.sh",
        "tooling/pr-video-evidence/cli.py",
    )
    for rel in stale_repo_targets:
        target_path = repo_root / rel
        if not target_path.is_file():
            continue
        sp_text = target_path.read_text(encoding="utf-8", errors="ignore")
        if "PlaybookMediaLLC/textream" in sp_text:
            errors.append(
                _fmt_violation(
                    "ARCH-006",
                    "ADR-010",
                    rel,
                    "Stale GitHub repository name `PlaybookMediaLLC/textream` found.",
                    "Use canonical repository slug `PlaybookMediaLLC/dante-creator-studio` (keep legacy `textream` only in explicit download/migration allowlists).",
                )
            )
    return errors


def check_arch_007_incident_regression_registry(repo_root: Path = REPO_ROOT) -> list[str]:
    """ARCH-007 (ADR-011): Every recorded incident must link to valid golden paths, invariants, and existing regression test symbol."""
    errors: list[str] = []
    inc_path = repo_root / "verification/incidents.json"
    if not inc_path.is_file():
        return [
            _fmt_violation(
                "ARCH-007",
                "ADR-011",
                "verification/incidents.json",
                "Missing incident regression registry.",
                "Create `verification/incidents.json` linking confirmed defects to permanent regression tests.",
            )
        ]

    try:
        inc_doc = json.loads(inc_path.read_text(encoding="utf-8"))
        gp_ids = {g["id"] for g in load_golden_paths(repo_root).get("golden_paths", [])}
        inv_ids = {i["id"] for i in load_invariants(repo_root).get("invariants", [])}
    except Exception as exc:
        return [
            _fmt_violation(
                "ARCH-007",
                "ADR-011",
                "verification/incidents.json",
                f"Unable to parse registry JSON: {exc}",
                "Fix JSON syntax in verification registries.",
            )
        ]

    incidents = inc_doc.get("incidents", [])
    if not isinstance(incidents, list) or not incidents:
        return [
            _fmt_violation(
                "ARCH-007",
                "ADR-011",
                "verification/incidents.json",
                "Incident registry is empty.",
                "Record confirmed defects and link each to a permanent regression test.",
            )
        ]

    seen_ids: set[str] = set()
    for inc in incidents:
        inc_id = str(inc.get("id", "?"))
        if inc_id in seen_ids:
            errors.append(
                _fmt_violation("ARCH-007", "ADR-011", f"verification/incidents.json:{inc_id}", "Duplicate incident ID.", "Assign unique INC-NNN IDs.")
            )
        seen_ids.add(inc_id)
        for gid in inc.get("golden_paths", []):
            if gid not in gp_ids:
                errors.append(
                    _fmt_violation("ARCH-007", "ADR-011", inc_id, f"Unknown golden path `{gid}`.", "Reference a registered GP-NN ID.")
                )
        for iid in inc.get("invariants", []):
            if iid not in inv_ids:
                errors.append(
                    _fmt_violation("ARCH-007", "ADR-011", inc_id, f"Unknown invariant `{iid}`.", "Reference a registered INV-NN ID.")
                )
        test_rel = str(inc.get("regression_test_file", ""))
        test_sym = str(inc.get("regression_test_symbol", ""))
        test_path = repo_root / test_rel
        if not test_rel or not test_path.is_file():
            errors.append(
                _fmt_violation(
                    "ARCH-007",
                    "ADR-011",
                    inc_id,
                    f"Missing regression test file `{test_rel}`.",
                    "Restore or implement the permanent regression test file.",
                )
            )
        elif not test_sym or test_sym not in test_path.read_text(encoding="utf-8", errors="ignore"):
            errors.append(
                _fmt_violation(
                    "ARCH-007",
                    "ADR-011",
                    f"{test_rel} ({inc_id})",
                    f"Regression test symbol `{test_sym}` not found in `{test_rel}`.",
                    "Do not delete or rename registered incident regression tests.",
                )
            )
    return errors


def run_architecture_rules(repo_root: Path = REPO_ROOT) -> CheckOutcome:
    """Run all executable architectural ADR enforcement rules."""
    rule_results: dict[str, list[str]] = {
        "ARCH-001": check_arch_001_canonical_url_policy(repo_root),
        "ARCH-003": check_arch_003_module_boundaries(repo_root),
        "ARCH-004": check_arch_004_security_boundaries_and_type_safety(repo_root),
        "ARCH-005": check_arch_005_concurrency_and_coalescing(repo_root),
        "ARCH-006": check_arch_006_cross_language_contract_parity(repo_root),
        "ARCH-007": check_arch_007_incident_regression_registry(repo_root),
    }
    all_errors = [err for errs in rule_results.values() for err in errs]
    return CheckOutcome(
        name="architecture_rules",
        passed=len(all_errors) == 0,
        summary=f"Executed {len(rule_results)} ADR architectural rules; {len(all_errors)} violation(s).",
        errors=all_errors,
        metrics={
            "rules_executed": sorted(rule_results.keys()),
            "violations_by_rule": {k: len(v) for k, v in rule_results.items()},
        },
    )
