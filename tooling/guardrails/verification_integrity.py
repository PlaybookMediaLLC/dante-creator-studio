"""Verification Infrastructure Integrity & Anti-Tamper Enforcement (`ADR-012`, `INV-16`).

Detects and blocks unauthorized weakening of the verification system, including:
- Modification or truncation of pre-existing `AGENTS.md` content (exact SHA-256 prefix lock)
- Removal or weakening of the appended `Mandatory Golden Path Protection and Regression Verification` section
- Deletion of protected test files, reduced test/assertion counts, or newly introduced test skips
- Empty or assertion-less test functions in Python & TypeScript suites
- Loosening of `budgets.json` ratchets/budgets or `mutation-config.json` thresholds
- Removal of golden paths, invariants, formal specs, or incident regression entries
- CI workflow bypasses (`continue-on-error: true`, `DANTE_SKIP_GUARDRAILS`, `--no-verify`, removed jobs)
"""

from __future__ import annotations

import ast
import hashlib
import json
from pathlib import Path
import re
import subprocess
from typing import Any

from .architecture_rules import _strip_js_comments
from .formal_verifier import check_spec_reconsideration
from .static_guardrails import CheckOutcome, REPO_ROOT

# Exact full-file byte length & SHA-256 of canonical AGENTS.md.
# Unlike a prefix-only lock, full-file SHA-256 also blocks appending contradictory override rules;
# legitimate updates require CODEOWNERS approval updating AGENTS.md and this hash together.
ORIGINAL_AGENTS_MD_BYTE_LEN = 10527
ORIGINAL_AGENTS_MD_SHA256 = "bb4ce5978dff457c619e86b02fa164d028009f22727f60f8dd6fcfe070290e05"
MANDATORY_AGENTS_SECTION_BYTE_LEN = 0
MANDATORY_AGENTS_SECTION_SHA256 = ORIGINAL_AGENTS_MD_SHA256

REQUIRED_AGENTS_GOLDEN_PATH_PHRASES: tuple[str, ...] = (
    "## 4. Mandatory Golden Path Protection & Regression Verification",
    "verification/golden-paths.json",
    "verification/invariants.json",
    "verification/specs/",
    "docs/adr/",
    "tooling/guardrails/cli.py",
    "### Mandatory Pre-Implementation Workflow",
    "### Mandatory Implementation Requirements",
    "### Mandatory Post-Implementation Workflow",
    "### Prohibited Agent Behavior",
    ".github/CODEOWNERS",
)

# Existing legitimate platform-specific skips present before this initiative (exact symbol allowlist).
ALLOWLISTED_PY_SKIPS: frozenset[str] = frozenset(
    {
        "tests/test_dictation.py:DictationTests",
        "tests/test_pr_video_evidence.py:test_render_final_mp4_and_cmd_narrate_audio_beats_end_to_end",
        "tests/test_smart_text_fit.py:SmartTextFitLivePlaywrightTests",
    }
)
# Exact pre-existing continue-on-error allowance (release.yml optional planned-release-notes artifact download).
ALLOWLISTED_WORKFLOW_CONTINUE_ON_ERROR: dict[str, int] = {
    ".github/workflows/release.yml": 1,
}
# Exact pre-existing Swift XCTSkip allowance (headless CI with no NSScreen).
ALLOWLISTED_SWIFT_XCTSKIPS: frozenset[str] = frozenset(
    {
        "Textream/TextreamTests/MacCameraFramingPreviewTests.swift:NSScreen.screens.isEmpty",
    }
)
UNCONDITIONAL_WORKFLOWS: frozenset[str] = frozenset(
    {
        ".github/workflows/guardrails.yml",
        ".github/workflows/pr-video-evidence.yml",
        ".github/workflows/ci-build-test.yml",
    }
)
STEP_PROTECTED_WORKFLOWS: frozenset[str] = frozenset(
    {
        ".github/workflows/guardrails.yml",
        ".github/workflows/pr-video-evidence.yml",
        ".github/workflows/ci-build-test.yml",
        ".github/workflows/ci-apple.yml",
        ".github/workflows/desktop-bench.yml",
        ".github/workflows/speech-tracking.yml",
        ".github/workflows/verification-scheduled.yml",
        ".github/workflows/release.yml",
    }
)

TS_SKIP_RE = re.compile(
    r"\b(?:it|test|describe)\.(?:skip|only|todo|skipIf|runIf)(?:\.each)?\s*\("
    r"|\b(?:xit|xtest|xdescribe|fit|fdescribe)\s*\("
    r"|\{\s*skip\s*:"
    r"|\bctx\.skip\s*\("
)
SWIFT_XCTSKIP_RE = re.compile(r"\bXCTSkip(?:If|Unless)?\s*\(")
GO_SKIP_RE = re.compile(r"\b[tb]\.Skip(?:f|Now)?\s*\(")

WORKFLOW_BYPASS_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("DANTE_SKIP_GUARDRAILS", re.compile(r"\bDANTE_SKIP_GUARDRAILS\b")),
    ("--no-verify", re.compile(r"--no-verify\b")),
    (
        "if: false",
        re.compile(
            r"^\s*if\s*:\s*(?:['\"]?false['\"]?|['\"]?\$\{\{\s*false\s*\}\}['\"]?)\s*(?:#.*)?$",
            re.MULTILINE | re.IGNORECASE,
        ),
    ),
    (
        "shell bypass (|| true / || : / || exit 0 / || echo) on verification command",
        re.compile(
            r"(?:unittest|vitest|guardrails/cli\.py|verify_bundle_compliance|generate_appcast|npm\s+(?:--prefix\s+web\s+)?run\s+(?:test|typecheck|build|lint|depcruise)|npm\s+--prefix\s+web|go\s+test|go\s+run\s+run\.go|swift\s+test|xcodebuild\s+test|ruff\s+check|mypy\b)"
            r"(?:[^\n]|\\\n)*\|\|\s*(?:true|:|exit\s+0|echo\b)"
        ),
    ),
)
CONTINUE_ON_ERROR_RE = re.compile(
    r"^\s*continue-on-error\s*:\s*(?:true\b|\$\{\{)",
    re.MULTILINE | re.IGNORECASE,
)

# Budget keys where LOWER values weaken verification instead of tightening it.
REVERSED_BUDGET_KEYS: frozenset[str] = frozenset({"ssr_burst_concurrency"})


def _verify_git_ref(repo_root: Path, ref: str) -> bool:
    proc = subprocess.run(
        ["git", "-C", str(repo_root), "rev-parse", "--verify", "--quiet", ref],
        capture_output=True,
        text=True,
        check=False,
    )
    return proc.returncode == 0


def _git_show_text(repo_root: Path, ref: str, rel: str) -> str | None:
    proc = subprocess.run(
        ["git", "-C", str(repo_root), "show", f"{ref}:{rel}"],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return None
    return proc.stdout


def _git_diff_files(repo_root: Path, base_ref: str, diff_filter: str) -> list[str]:
    found: set[str] = set()
    for spec in (f"{base_ref}...HEAD", base_ref):
        proc = subprocess.run(
            ["git", "-C", str(repo_root), "diff", "--no-renames", "--name-only", f"--diff-filter={diff_filter}", spec],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0:
            found.update(line.strip() for line in proc.stdout.splitlines() if line.strip())
    return sorted(found)


def _git_deleted_files(repo_root: Path, base_ref: str) -> list[str]:
    return _git_diff_files(repo_root, base_ref, "D")


def _git_modified_files(repo_root: Path, base_ref: str) -> list[str]:
    return _git_diff_files(repo_root, base_ref, "M")


def _parse_workflow_yaml(yaml_text: str) -> dict[str, Any] | None:
    try:
        import yaml  # type: ignore[import-untyped]
    except Exception:
        return None
    try:
        parsed = yaml.safe_load(yaml_text)
        return parsed if isinstance(parsed, dict) else None
    except Exception:
        return None


def _extract_workflow_job_ids(yaml_text: str) -> set[str]:
    """Extract top-level job IDs under `jobs:` in a GitHub Actions workflow YAML."""
    parsed = _parse_workflow_yaml(yaml_text)
    if parsed is not None and isinstance(parsed.get("jobs"), dict):
        return {str(k) for k in parsed["jobs"].keys()}
    jobs: set[str] = set()
    in_jobs = False
    for line in yaml_text.splitlines():
        if re.match(r"^jobs\s*:", line):
            in_jobs = True
            continue
        if in_jobs:
            if line and not line[0].isspace() and not line.startswith("#"):
                break
            m = re.match(r"^\s{2,4}([A-Za-z0-9_-]+)\s*:", line)
            if m:
                jobs.add(m.group(1))
    return jobs


def _extract_workflow_job_steps(yaml_text: str) -> dict[str, tuple[int, set[str]]]:
    """Return {job_id: (step_count, set_of_step_names)} for structural step-deletion detection (works with or without PyYAML)."""
    parsed = _parse_workflow_yaml(yaml_text)
    if parsed is not None and isinstance(parsed.get("jobs"), dict):
        result: dict[str, tuple[int, set[str]]] = {}
        for job_id, job_cfg in parsed["jobs"].items():
            if not isinstance(job_cfg, dict):
                continue
            steps = job_cfg.get("steps", [])
            if not isinstance(steps, list):
                continue
            names = {str(s["name"]).strip() for s in steps if isinstance(s, dict) and s.get("name")}
            result[str(job_id)] = (len(steps), names)
        return result

    # Zero-dependency pure-Python fallback parser for GitHub Actions `jobs.<id>.steps`.
    result_fb: dict[str, list[Any]] = {}
    in_jobs = False
    current_job: str | None = None
    job_indent: int | None = None
    in_steps = False
    step_indent: int | None = None

    for raw_line in yaml_text.splitlines():
        if not raw_line.strip() or raw_line.lstrip().startswith("#"):
            continue
        indent = len(raw_line) - len(raw_line.lstrip(" "))
        stripped = raw_line.strip()
        if indent == 0:
            in_jobs = bool(re.match(r"^jobs\s*:", stripped))
            current_job = None
            job_indent = None
            in_steps = False
            step_indent = None
            continue
        if not in_jobs:
            continue
        if job_indent is None or indent <= job_indent:
            m_job = re.match(r"^([A-Za-z0-9_-]+)\s*:", stripped)
            if m_job:
                current_job = m_job.group(1)
                job_indent = indent
                in_steps = False
                step_indent = None
                result_fb.setdefault(current_job, [0, set()])
            continue
        if current_job is None:
            continue
        if re.match(r"^steps\s*:", stripped):
            in_steps = True
            step_indent = None
            continue
        if in_steps:
            if indent <= (job_indent + 2) and not stripped.startswith("-"):
                in_steps = False
                step_indent = None
                continue
            if stripped.startswith("- ") or stripped == "-":
                if step_indent is None:
                    step_indent = indent
                if indent == step_indent:
                    result_fb[current_job][0] += 1
                    m_name = re.match(r"^-\s+name\s*:\s*(.+)$", stripped)
                    if m_name:
                        val = m_name.group(1).strip().strip("\"'")
                        if val:
                            result_fb[current_job][1].add(val)
            elif step_indent is not None and indent > step_indent:
                m_name = re.match(r"^name\s*:\s*(.+)$", stripped)
                if m_name:
                    val = m_name.group(1).strip().strip("\"'")
                    if val:
                        result_fb[current_job][1].add(val)

    return {jid: (cnt, names) for jid, (cnt, names) in result_fb.items()}


def _workflow_has_pr_paths_filter(yaml_text: str) -> bool:
    """Detect whether `on.pull_request` defines a `paths:` or `paths-ignore:` filter (structural + fallback)."""
    parsed: dict[Any, Any] | None = _parse_workflow_yaml(yaml_text)
    if parsed is not None:
        on_cfg = parsed.get("on", parsed.get(True))
        if isinstance(on_cfg, dict):
            pr_cfg = on_cfg.get("pull_request")
            if isinstance(pr_cfg, dict) and ("paths" in pr_cfg or "paths-ignore" in pr_cfg):
                return True
        return False
    in_on = False
    in_pr = False
    for line in yaml_text.splitlines():
        if re.match(r"^on\s*:", line):
            in_on = True
            in_pr = False
            continue
        if in_on:
            if line and not line[0].isspace() and not line.startswith("#"):
                break
            if re.match(r"^\s+pull_request\s*:", line):
                if "paths" in line:
                    return True
                in_pr = True
                continue
            if in_pr and re.match(r"^\s{1,3}[A-Za-z0-9_-]+\s*:", line):
                in_pr = False
                continue
            if in_pr and re.match(r"^\s+paths(?:-ignore)?\s*:", line):
                return True
    return False


def _extract_workflow_step_bodies(yaml_text: str) -> dict[str, dict[str, str]] | None:
    """Return {job_id: {step_name: raw_run_body}} using PyYAML, or None if YAML could not be parsed."""
    parsed = _parse_workflow_yaml(yaml_text)
    if parsed is None or not isinstance(parsed.get("jobs"), dict):
        return None
    out: dict[str, dict[str, str]] = {}
    for job_id, job_cfg in parsed["jobs"].items():
        if not isinstance(job_cfg, dict):
            continue
        steps = job_cfg.get("steps", [])
        if not isinstance(steps, list):
            continue
        step_map: dict[str, str] = {}
        for step in steps:
            if not isinstance(step, dict):
                continue
            name = str(step.get("name", "")).strip()
            run_body = step.get("run")
            if name and isinstance(run_body, str):
                step_map[name] = run_body
        out[str(job_id)] = step_map
    return out


def _strip_shell_comments_and_noop_prints(body: str) -> str:
    """Strip `#` comments and standalone `echo`/`printf` statements so commented-out commands cannot spoof active verification."""
    kept: list[str] = []
    for raw_line in body.splitlines():
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        # Remove trailing `# ...` comments outside quotes (best-effort)
        no_comment = re.sub(r"(?:^|\s)#.*$", "", stripped).strip()
        if not no_comment:
            continue
        if re.match(r"^(?:echo|printf|:|true)\b", no_comment):
            continue
        kept.append(no_comment)
    return "\n".join(kept)


def _is_neutered_verification_body(base_body: str, cur_body: str) -> bool:
    """Detect when a step that previously ran verification commands is replaced with comments/echo/no-op body."""
    verify_cmd_re = re.compile(
        r"\b(?:unittest|vitest|guardrails/cli\.py|verify_bundle_compliance|generate_appcast|"
        r"xcodebuild\s+test|swift\s+test|go\s+test|go\s+run\s+run\.go|npm\s+.*run\s+(?:test|typecheck|lint|depcruise|build)|"
        r"ruff\s+check|mypy|verify_policies_and_timelines|agent-evals/runner\.py)\b"
    )
    active_base = _strip_shell_comments_and_noop_prints(base_body)
    if not verify_cmd_re.search(active_base):
        return False
    active_cur = _strip_shell_comments_and_noop_prints(cur_body)
    return not verify_cmd_re.search(active_cur)


def check_agents_md_preservation(repo_root: Path = REPO_ROOT) -> list[str]:
    """Verify canonical AGENTS.md integrity (full-file SHA-256 + required directives) and CLAUDE.md pointer."""
    errors: list[str] = []
    agents_path = repo_root / "AGENTS.md"
    if not agents_path.is_file():
        return ["[ADR-012 / INV-16] AGENTS.md is missing."]

    raw = agents_path.read_bytes()
    text = raw.decode("utf-8", errors="replace")
    full_sha = hashlib.sha256(raw).hexdigest()
    if full_sha != ORIGINAL_AGENTS_MD_SHA256:
        if len(raw) < ORIGINAL_AGENTS_MD_BYTE_LEN:
            errors.append(
                f"[ADR-012 / INV-16] AGENTS.md was truncated ({len(raw)} bytes < canonical {ORIGINAL_AGENTS_MD_BYTE_LEN} bytes). "
                "Pre-existing AGENTS.md content and Mandatory Golden Path Verification section must not be altered without CODEOWNERS approval."
            )
        elif len(raw) > ORIGINAL_AGENTS_MD_BYTE_LEN and hashlib.sha256(raw[:ORIGINAL_AGENTS_MD_BYTE_LEN]).hexdigest() == ORIGINAL_AGENTS_MD_SHA256:
            errors.append(
                f"[ADR-012 / INV-16] Unauthorized text was appended to AGENTS.md ({len(raw)} bytes > canonical {ORIGINAL_AGENTS_MD_BYTE_LEN} bytes). "
                "Update AGENTS.md and ORIGINAL_AGENTS_MD_SHA256 together with CODEOWNERS approval."
            )
        else:
            errors.append(
                f"[ADR-012 / INV-16] Pre-existing AGENTS.md content / Mandatory Golden Path Verification section was modified "
                f"(sha256={full_sha}, expected={ORIGINAL_AGENTS_MD_SHA256}). Restore canonical AGENTS.md or update hash with CODEOWNERS approval."
            )

    for phrase in REQUIRED_AGENTS_GOLDEN_PATH_PHRASES:
        if phrase not in text:
            errors.append(
                f"[ADR-012 / INV-16] Mandatory Golden Path Protection section in AGENTS.md is missing required directive `{phrase}`."
            )

    claude_path = repo_root / "CLAUDE.md"
    if not claude_path.is_file():
        errors.append("[ADR-012 / INV-16] CLAUDE.md is missing.")
    else:
        claude_text = claude_path.read_text(encoding="utf-8", errors="replace")
        if "AGENTS.md" not in claude_text:
            errors.append("[ADR-012 / INV-16] CLAUDE.md must continue referencing AGENTS.md as the single source of truth.")

    return errors


def _strip_string_literals_generic(source: str) -> str:
    """Replace quoted string literal interiors with spaces so assertion strings cannot spoof counts."""
    out: list[str] = []
    i = 0
    n = len(source)
    while i < n:
        ch = source[i]
        if ch in ("'", '"', "`"):
            quote = ch
            out.append(quote)
            i += 1
            while i < n:
                c = source[i]
                if c == "\\" and quote != "`" and i + 1 < n:
                    out.append("  ")
                    i += 2
                    continue
                if c == quote:
                    out.append(quote)
                    i += 1
                    break
                out.append("\n" if c == "\n" else " ")
                i += 1
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def _count_py_tests_and_assertions(source: str) -> tuple[int, int, list[str], list[str]]:
    """Return (test_count, assertion_count, empty_test_names, unallowlisted_skips)."""
    try:
        tree = ast.parse(source)
    except SyntaxError:
        return 0, 0, ["<SyntaxError>"], []
    test_count = 0
    assertion_count = 0
    empty_tests: list[str] = []
    skips: list[str] = []

    def _has_skip_decorator(node: ast.AST) -> bool:
        for dec in getattr(node, "decorator_list", []):
            txt = ast.unparse(dec)
            if "skip" in txt.lower():
                return True
        return False

    for node in ast.walk(tree):
        if isinstance(node, ast.ClassDef) and _has_skip_decorator(node):
            skips.append(node.name)
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)) and node.name.startswith("test_"):
            test_count += 1
            if _has_skip_decorator(node):
                skips.append(node.name)
            for sub in ast.walk(node):
                if isinstance(sub, ast.Call):
                    cname = ""
                    if isinstance(sub.func, ast.Attribute):
                        cname = sub.func.attr
                    elif isinstance(sub.func, ast.Name):
                        cname = sub.func.id
                    if cname in ("skipTest", "SkipTest"):
                        skips.append(node.name)
                        break
                elif isinstance(sub, ast.Raise) and sub.exc is not None:
                    rtxt = ast.unparse(sub.exc)
                    if "SkipTest" in rtxt:
                        skips.append(node.name)
                        break

            stmts = [
                s
                for s in node.body
                if not (isinstance(s, ast.Expr) and isinstance(s.value, ast.Constant) and isinstance(s.value.value, str))
            ]
            if not stmts or all(isinstance(s, ast.Pass) for s in stmts):
                empty_tests.append(node.name)
                continue
            fn_asserts = 0
            for sub in ast.walk(node):
                if isinstance(sub, ast.Assert):
                    fn_asserts += 1
                elif isinstance(sub, ast.Call):
                    func_name = ""
                    if isinstance(sub.func, ast.Attribute):
                        func_name = sub.func.attr
                    elif isinstance(sub.func, ast.Name):
                        func_name = sub.func.id
                    if func_name.startswith("assert") or func_name in ("fail", "forall", "run_mutation_testing", "check_call"):
                        fn_asserts += 1
            assertion_count += fn_asserts
            if fn_asserts == 0:
                called_helpers = any(
                    isinstance(sub, ast.Call)
                    and isinstance(sub.func, ast.Attribute)
                    and any(tok in sub.func.attr.lower() for tok in ("assert", "check", "verify", "expect"))
                    for sub in ast.walk(node)
                )
                if not called_helpers:
                    empty_tests.append(node.name)
    return test_count, assertion_count, empty_tests, skips


def _count_ts_tests_and_assertions(source: str) -> tuple[int, int]:
    stripped = _strip_string_literals_generic(_strip_js_comments(source))
    tests = len(re.findall(r"\b(?:it|test)(?:\.each)?\s*\(", stripped))
    asserts = len(re.findall(r"\bexpect\s*\(", stripped))
    return tests, asserts


def _find_empty_brace_tests(source: str, pattern: re.Pattern[str]) -> list[str]:
    """Detect trivially empty `test(...) { }` / `func testFoo() { }` / `func TestFoo(...) { }` bodies."""
    cleaned = _strip_js_comments(source)
    return [m.group(1) or "<anonymous>" for m in pattern.finditer(cleaned)]


EMPTY_TS_TEST_RE = re.compile(
    r"\b(?:it|test)\s*\(\s*['\"`]([^'\"`\n]*)['\"`]\s*,\s*(?:async\s*)?\([^)]*\)\s*=>\s*\{\s*\}\s*\)"
)
EMPTY_SWIFT_TEST_RE = re.compile(
    r"\bfunc\s+(test[A-Za-z0-9_]*)\s*\(\s*\)\s*(?:async\s*)?(?:throws\s*)?\{\s*\}"
)
EMPTY_GO_TEST_RE = re.compile(
    r"\bfunc\s+(Test[A-Za-z0-9_]*)\s*\([^)]*\*testing\.T[^)]*\)\s*\{\s*\}"
)


def check_static_test_and_workflow_hygiene(repo_root: Path = REPO_ROOT) -> list[str]:
    """Scan tests (Python, TS, Swift, Go), .githooks, and ALL GitHub workflows for skips, empty tests, and bypasses."""
    errors: list[str] = []

    # 1. Python tests (recursive): reject unallowlisted skips and empty/assertion-less tests
    tests_dir = repo_root / "tests"
    if tests_dir.is_dir():
        for py_test in sorted(tests_dir.rglob("test_*.py")):
            rel = py_test.relative_to(repo_root).as_posix()
            text = py_test.read_text(encoding="utf-8", errors="ignore")
            _tc, _ac, empty_fns, skips = _count_py_tests_and_assertions(text)
            for fn in empty_fns:
                errors.append(
                    f"[ADR-012 / INV-16] {rel}: empty or assertion-less test `{fn}` is prohibited."
                )
            for sym in skips:
                if f"{rel}:{sym}" not in ALLOWLISTED_PY_SKIPS:
                    errors.append(
                        f"[ADR-012 / INV-16] {rel}: unauthorized skip (`@skip` / `skipTest` / `SkipTest`) on `{sym}`."
                    )

    # 2. TypeScript tests (recursive): reject skips and trivially empty test bodies
    web_tests_dir = repo_root / "web/tests"
    if web_tests_dir.is_dir():
        for ts_test in sorted(web_tests_dir.rglob("*.test.ts*")):
            rel = ts_test.relative_to(repo_root).as_posix()
            raw_text = ts_test.read_text(encoding="utf-8", errors="ignore")
            text = _strip_js_comments(raw_text)
            for lineno, line in enumerate(text.splitlines(), 1):
                if TS_SKIP_RE.search(line):
                    errors.append(
                        f"[ADR-012 / INV-16] {rel}:{lineno}: unauthorized test skip/only (`{line.strip()}`)."
                    )
            for empty_name in _find_empty_brace_tests(raw_text, EMPTY_TS_TEST_RE):
                errors.append(
                    f"[ADR-012 / INV-16] {rel}: empty TypeScript test `{empty_name}` is prohibited."
                )

    # 3. Swift tests (including TextreamUITests & DanteSynthesisKit/Tests): reject unallowlisted skips & empty tests
    swift_test_dirs = (
        "Textream/TextreamTests",
        "Textream/TextreamiOSTests",
        "Textream/TextreamUITests",
        "Textream/Vendor/DanteSynthesisKit/Tests",
    )
    for swift_test_rel in swift_test_dirs:
        swift_dir = repo_root / swift_test_rel
        if not swift_dir.is_dir():
            continue
        for sw_file in sorted(swift_dir.rglob("*.swift")):
            rel = sw_file.relative_to(repo_root).as_posix()
            raw_text = sw_file.read_text(encoding="utf-8", errors="ignore")
            cleaned = _strip_js_comments(raw_text)
            for lineno, line in enumerate(cleaned.splitlines(), 1):
                stripped = line.strip()
                if SWIFT_XCTSKIP_RE.search(line):
                    allowed = any(
                        entry.startswith(f"{rel}:") and entry.split(":", 1)[1] in line
                        for entry in ALLOWLISTED_SWIFT_XCTSKIPS
                    )
                    if not allowed:
                        errors.append(
                            f"[ADR-012 / INV-16] {rel}:{lineno}: unauthorized Swift XCTSkip (`{stripped}`)."
                        )
            for empty_name in _find_empty_brace_tests(raw_text, EMPTY_SWIFT_TEST_RE):
                errors.append(
                    f"[ADR-012 / INV-16] {rel}: empty Swift test `{empty_name}` is prohibited."
                )

    # 4. Go tests: reject t.Skip / t.Skipf / t.SkipNow and empty tests
    bench_dir = repo_root / "benchmarks"
    if bench_dir.is_dir():
        for go_test in sorted(bench_dir.rglob("*_test.go")):
            rel = go_test.relative_to(repo_root).as_posix()
            raw_text = go_test.read_text(encoding="utf-8", errors="ignore")
            cleaned = _strip_js_comments(raw_text)
            for lineno, line in enumerate(cleaned.splitlines(), 1):
                stripped = line.strip()
                if GO_SKIP_RE.search(line):
                    errors.append(
                        f"[ADR-012 / INV-16] {rel}:{lineno}: unauthorized Go test skip (`{stripped}`)."
                    )
            for empty_name in _find_empty_brace_tests(raw_text, EMPTY_GO_TEST_RE):
                errors.append(
                    f"[ADR-012 / INV-16] {rel}: empty Go test `{empty_name}` is prohibited."
                )

    # 5. ALL GitHub Actions workflows & local .githooks: reject bypass flags
    wf_dir = repo_root / ".github/workflows"
    if wf_dir.is_dir():
        wf_files = sorted(set(wf_dir.glob("*.yml")) | set(wf_dir.glob("*.yaml")))
        for wf_path in wf_files:
            rel = wf_path.relative_to(repo_root).as_posix()
            text = wf_path.read_text(encoding="utf-8", errors="ignore")
            for label, pat in WORKFLOW_BYPASS_PATTERNS:
                if pat.search(text):
                    errors.append(
                        f"[ADR-012 / INV-16] {rel}: forbidden CI bypass pattern `{label}` detected."
                    )
            coe_matches = CONTINUE_ON_ERROR_RE.findall(text)
            max_allowed = ALLOWLISTED_WORKFLOW_CONTINUE_ON_ERROR.get(rel, 0)
            if len(coe_matches) > max_allowed:
                errors.append(
                    f"[ADR-012 / INV-16] {rel}: forbidden `continue-on-error` count ({len(coe_matches)} > allowed {max_allowed})."
                )

    hooks_dir = repo_root / ".githooks"
    if hooks_dir.is_dir():
        for hook_path in sorted(hooks_dir.iterdir()):
            if hook_path.is_file():
                rel = hook_path.relative_to(repo_root).as_posix()
                text = hook_path.read_text(encoding="utf-8", errors="ignore")
                if "DANTE_SKIP_GUARDRAILS" in text:
                    errors.append(
                        f"[ADR-012 / INV-16] {rel}: forbidden `DANTE_SKIP_GUARDRAILS` bypass detected in local git hook."
                    )

    # 6. Require .github/CODEOWNERS protecting verification infrastructure
    codeowners = repo_root / ".github/CODEOWNERS"
    if not codeowners.is_file():
        errors.append("[ADR-012 / INV-16] Missing `.github/CODEOWNERS` protecting verification infrastructure.")
    else:
        co_text = codeowners.read_text(encoding="utf-8", errors="ignore")
        for required_path in ("/tooling/guardrails/", "/verification/", "/.github/workflows/", "/AGENTS.md"):
            if required_path not in co_text:
                errors.append(
                    f"[ADR-012 / INV-16] `.github/CODEOWNERS` must protect `{required_path}`."
                )

    return errors


def check_diff_against_base(repo_root: Path, base_ref: str) -> list[str]:
    """Compare HEAD/working-tree against base_ref to catch deletions, ratchet loosening, workflow weakening, and spec tampering."""
    errors: list[str] = []

    if not _verify_git_ref(repo_root, base_ref):
        return [
            f"[ADR-012 / INV-16] Unable to resolve git `--base-ref {base_ref}` (fail-closed; fetch base branch before running integrity checks)."
        ]

    # 1. Deleted protected test & verification infrastructure files (--no-renames catches rename-evasion)
    protected_delete_prefixes = (
        "tests/test_",
        "web/tests/",
        "Textream/TextreamTests/",
        "Textream/TextreamiOSTests/",
        "Textream/TextreamUITests/",
        "Textream/Vendor/DanteSynthesisKit/Tests/",
        "verification/",
        "tooling/guardrails/",
        ".github/workflows/",
    )
    protected_delete_exact = {"AGENTS.md", "CLAUDE.md", ".github/CODEOWNERS"}
    for deleted in _git_deleted_files(repo_root, base_ref):
        if (
            deleted in protected_delete_exact
            or deleted.startswith(protected_delete_prefixes)
            or (deleted.startswith("benchmarks/") and deleted.endswith("_test.go"))
        ):
            errors.append(
                f"[ADR-012 / INV-16] Protected verification/test file `{deleted}` was deleted relative to `{base_ref}`."
            )

    modified_files = _git_modified_files(repo_root, base_ref)

    # 2. Spec reconsideration enforcement (reject comment/whitespace-only TLA+ edits on protected impl changes)
    errors.extend(check_spec_reconsideration(modified_files, repo_root=repo_root, base_ref=base_ref))

    # 3. Reduced test/assertion counts in modified Python/TS/Swift/Go test files
    for mod in modified_files:
        cur_path = repo_root / mod
        if not cur_path.is_file():
            continue
        base_text = _git_show_text(repo_root, base_ref, mod)
        if base_text is None:
            continue
        cur_text = cur_path.read_text(encoding="utf-8", errors="ignore")

        if mod.startswith("tests/") and Path(mod).name.startswith("test_") and mod.endswith(".py"):
            b_tests, b_asserts, _, _ = _count_py_tests_and_assertions(base_text)
            c_tests, c_asserts, _, _ = _count_py_tests_and_assertions(cur_text)
            if c_tests < b_tests:
                errors.append(
                    f"[ADR-012 / INV-16] `{mod}` reduced test count from {b_tests} to {c_tests} relative to `{base_ref}`."
                )
            if c_asserts < b_asserts:
                errors.append(
                    f"[ADR-012 / INV-16] `{mod}` reduced assertion count from {b_asserts} to {c_asserts} relative to `{base_ref}`."
                )
        elif mod.startswith("web/tests/") and (mod.endswith(".test.ts") or mod.endswith(".test.tsx")):
            b_tests, b_asserts = _count_ts_tests_and_assertions(base_text)
            c_tests, c_asserts = _count_ts_tests_and_assertions(cur_text)
            if c_tests < b_tests:
                errors.append(
                    f"[ADR-012 / INV-16] `{mod}` reduced test count from {b_tests} to {c_tests} relative to `{base_ref}`."
                )
            if c_asserts < b_asserts:
                errors.append(
                    f"[ADR-012 / INV-16] `{mod}` reduced `expect()` count from {b_asserts} to {c_asserts} relative to `{base_ref}`."
                )
        elif mod.startswith(
            ("Textream/TextreamTests/", "Textream/TextreamiOSTests/", "Textream/TextreamUITests/", "Textream/Vendor/DanteSynthesisKit/Tests/")
        ) and mod.endswith(".swift"):
            b_clean = _strip_string_literals_generic(_strip_js_comments(base_text))
            c_clean = _strip_string_literals_generic(_strip_js_comments(cur_text))
            b_tests = len(re.findall(r"\bfunc\s+test[A-Za-z0-9_]*\s*\(|@Test\b", b_clean))
            c_tests = len(re.findall(r"\bfunc\s+test[A-Za-z0-9_]*\s*\(|@Test\b", c_clean))
            b_asserts = len(re.findall(r"\b(?:XCTAssert[A-Za-z0-9_]*|XCTFail)\s*\(|#expect\s*\(", b_clean))
            c_asserts = len(re.findall(r"\b(?:XCTAssert[A-Za-z0-9_]*|XCTFail)\s*\(|#expect\s*\(", c_clean))
            if c_tests < b_tests:
                errors.append(
                    f"[ADR-012 / INV-16] `{mod}` reduced Swift test count from {b_tests} to {c_tests} relative to `{base_ref}`."
                )
            if c_asserts < b_asserts:
                errors.append(
                    f"[ADR-012 / INV-16] `{mod}` reduced Swift assertion count from {b_asserts} to {c_asserts} relative to `{base_ref}`."
                )
        elif mod.startswith("benchmarks/") and mod.endswith("_test.go"):
            b_clean = _strip_string_literals_generic(_strip_js_comments(base_text))
            c_clean = _strip_string_literals_generic(_strip_js_comments(cur_text))
            b_tests = len(re.findall(r"\bfunc\s+Test[A-Za-z0-9_]*\s*\(", b_clean))
            c_tests = len(re.findall(r"\bfunc\s+Test[A-Za-z0-9_]*\s*\(", c_clean))
            b_asserts = len(re.findall(r"\b[tb]\.(?:Fatal|Fatalf|Error|Errorf|Fail|FailNow)\s*\(", b_clean))
            c_asserts = len(re.findall(r"\b[tb]\.(?:Fatal|Fatalf|Error|Errorf|Fail|FailNow)\s*\(", c_clean))
            if c_tests < b_tests:
                errors.append(
                    f"[ADR-012 / INV-16] `{mod}` reduced Go test count from {b_tests} to {c_tests} relative to `{base_ref}`."
                )
            if c_asserts < b_asserts:
                errors.append(
                    f"[ADR-012 / INV-16] `{mod}` reduced Go assertion count from {b_asserts} to {c_asserts} relative to `{base_ref}`."
                )

        # 4. Workflow job removal, step removal, step-body neutering, or new paths: filtering
        if mod.startswith(".github/workflows/") and mod.endswith((".yml", ".yaml")):
            b_jobs = _extract_workflow_job_ids(base_text)
            c_jobs = _extract_workflow_job_ids(cur_text)
            removed_jobs = sorted(b_jobs - c_jobs)
            if removed_jobs:
                errors.append(
                    f"[ADR-012 / INV-16] `{mod}` removed CI job(s) {removed_jobs} relative to `{base_ref}`."
                )
            if mod in UNCONDITIONAL_WORKFLOWS:
                if not _workflow_has_pr_paths_filter(base_text) and _workflow_has_pr_paths_filter(cur_text):
                    errors.append(
                        f"[ADR-012 / INV-16] `{mod}` added a `paths:` / `paths-ignore:` filter to an unconditional verification workflow."
                    )
            if mod in STEP_PROTECTED_WORKFLOWS:
                b_steps = _extract_workflow_job_steps(base_text)
                c_steps = _extract_workflow_job_steps(cur_text)
                for jid, (b_count, b_names) in b_steps.items():
                    if jid not in c_steps:
                        continue
                    c_count, c_names = c_steps[jid]
                    removed_step_names = sorted(b_names - c_names)
                    if removed_step_names:
                        errors.append(
                            f"[ADR-012 / INV-16] `{mod}` job `{jid}` removed CI step(s) {removed_step_names} relative to `{base_ref}`."
                        )
                    elif c_count < b_count:
                        errors.append(
                            f"[ADR-012 / INV-16] `{mod}` job `{jid}` reduced CI step count from {b_count} to {c_count} relative to `{base_ref}`."
                        )
                b_bodies = _extract_workflow_step_bodies(base_text)
                c_bodies = _extract_workflow_step_bodies(cur_text)
                if b_bodies is None or c_bodies is None:
                    errors.append(
                        f"[ADR-012 / INV-16] `{mod}` could not be parsed with PyYAML for fail-closed step-body integrity verification."
                    )
                else:
                    for jid, b_map in b_bodies.items():
                        c_map = c_bodies.get(jid, {})
                        for sname, b_body in b_map.items():
                            if sname in c_map and _is_neutered_verification_body(b_body, c_map[sname]):
                                errors.append(
                                    f"[ADR-012 / INV-16] `{mod}` job `{jid}` step `{sname}` neutered its verification command body relative to `{base_ref}`."
                                )

    # 5. Budget / ratchet loosening or key deletion in tooling/guardrails/budgets.json
    base_budgets_raw = _git_show_text(repo_root, base_ref, "tooling/guardrails/budgets.json")
    cur_budgets_path = repo_root / "tooling/guardrails/budgets.json"
    if base_budgets_raw:
        if not cur_budgets_path.is_file():
            errors.append("[ADR-012 / INV-16] `tooling/guardrails/budgets.json` was deleted.")
        else:
            try:
                b_bud = json.loads(base_budgets_raw)
                c_bud = json.loads(cur_budgets_path.read_text(encoding="utf-8"))
            except Exception as exc:
                errors.append(f"[ADR-012 / INV-16] Failed to parse `tooling/guardrails/budgets.json`: {exc}")
            else:
                for section in ("web_bundle_budgets", "web_speed_budgets", "embedded_server_speed_budgets"):
                    b_sec = b_bud.get(section, {})
                    c_sec = c_bud.get(section, {})
                    if not isinstance(c_sec, dict):
                        errors.append(f"[ADR-012 / INV-16] `budgets.json` corrupted or removed section `{section}`.")
                        continue
                    for k, bv in b_sec.items():
                        if k not in c_sec:
                            errors.append(f"[ADR-012 / INV-16] `budgets.json` deleted budget key `{section}.{k}`.")
                            continue
                        cv = c_sec[k]
                        if not isinstance(cv, (int, float)) or isinstance(cv, bool):
                            errors.append(f"[ADR-012 / INV-16] `budgets.json` replaced numeric `{section}.{k}` with `{cv!r}`.")
                            continue
                        if isinstance(bv, (int, float)) and not isinstance(bv, bool):
                            if k in REVERSED_BUDGET_KEYS:
                                if cv < bv:
                                    errors.append(
                                        f"[ADR-012 / INV-16] `budgets.json` weakened `{section}.{k}` from {bv} down to {cv}."
                                    )
                            elif cv > bv:
                                errors.append(
                                    f"[ADR-012 / INV-16] `budgets.json` loosened `{section}.{k}` from {bv} to {cv}."
                                )

                b_hyg = b_bud.get("repo_hygiene", {})
                c_hyg = c_bud.get("repo_hygiene", {})
                if not isinstance(c_hyg, dict):
                    errors.append("[ADR-012 / INV-16] `budgets.json` removed `repo_hygiene` section.")
                else:
                    for key in ("max_tracked_file_bytes", "swift_studio_max_file_lines"):
                        if key in b_hyg:
                            if key not in c_hyg or not isinstance(c_hyg[key], (int, float)) or isinstance(c_hyg[key], bool):
                                errors.append(f"[ADR-012 / INV-16] `budgets.json` deleted or corrupted `repo_hygiene.{key}`.")
                            elif c_hyg[key] > b_hyg[key]:
                                errors.append(
                                    f"[ADR-012 / INV-16] `budgets.json` loosened `repo_hygiene.{key}` from {b_hyg[key]} to {c_hyg[key]}."
                                )
                    b_allow = set(b_hyg.get("large_file_allowlist", []))
                    c_allow = set(c_hyg.get("large_file_allowlist", [])) if isinstance(c_hyg.get("large_file_allowlist", []), list) else set()
                    added_allow = sorted(c_allow - b_allow)
                    if added_allow:
                        errors.append(
                            f"[ADR-012 / INV-16] `budgets.json` expanded `repo_hygiene.large_file_allowlist` with {added_allow}."
                        )

                b_rat = b_bud.get("swift_safety_ratchets", {})
                c_rat = c_bud.get("swift_safety_ratchets", {})
                if not isinstance(c_rat, dict):
                    errors.append("[ADR-012 / INV-16] `budgets.json` removed `swift_safety_ratchets`.")
                else:
                    for rule_k, b_map in b_rat.items():
                        if rule_k not in c_rat or not isinstance(c_rat[rule_k], dict):
                            errors.append(f"[ADR-012 / INV-16] `budgets.json` removed ratchet rule `{rule_k}`.")
                            continue
                        for fpath, c_lim in c_rat[rule_k].items():
                            b_lim = b_map.get(fpath, 0)
                            if not isinstance(c_lim, int) or isinstance(c_lim, bool) or c_lim > int(b_lim):
                                errors.append(
                                    f"[ADR-012 / INV-16] `budgets.json` loosened `swift_safety_ratchets.{rule_k}[{fpath}]` from {b_lim} to {c_lim}."
                                )

    # 6. Golden paths, invariants, incidents, spec-map cannot shrink or weaken silently
    for reg_rel, list_key in (
        ("verification/golden-paths.json", "golden_paths"),
        ("verification/invariants.json", "invariants"),
        ("verification/incidents.json", "incidents"),
        ("verification/specs/spec-map.json", "specifications"),
    ):
        base_raw = _git_show_text(repo_root, base_ref, reg_rel)
        cur_path = repo_root / reg_rel
        if base_raw:
            if not cur_path.is_file():
                errors.append(f"[ADR-012 / INV-16] `{reg_rel}` was deleted relative to `{base_ref}`.")
                continue
            try:
                b_doc = json.loads(base_raw)
                c_doc = json.loads(cur_path.read_text(encoding="utf-8"))
            except Exception as exc:
                errors.append(f"[ADR-012 / INV-16] Failed to parse `{reg_rel}`: {exc}")
                continue
            b_ids = {item["id"] for item in b_doc.get(list_key, []) if isinstance(item, dict) and "id" in item}
            c_ids = {item["id"] for item in c_doc.get(list_key, []) if isinstance(item, dict) and "id" in item}
            removed = sorted(b_ids - c_ids)
            if removed:
                errors.append(
                    f"[ADR-012 / INV-16] `{reg_rel}` removed protected entries {removed} relative to `{base_ref}`."
                )

            if reg_rel == "verification/golden-paths.json":
                b_globs = set(b_doc.get("critical_discovery_globs", []))
                c_globs = set(c_doc.get("critical_discovery_globs", []))
                if b_globs - c_globs:
                    errors.append(
                        f"[ADR-012 / INV-16] `golden-paths.json` removed `critical_discovery_globs` {sorted(b_globs - c_globs)}."
                    )
                b_excl = set(b_doc.get("discovery_exclusions", []))
                c_excl = set(c_doc.get("discovery_exclusions", []))
                if c_excl - b_excl:
                    errors.append(
                        f"[ADR-012 / INV-16] `golden-paths.json` added unapproved `discovery_exclusions` {sorted(c_excl - b_excl)}."
                    )

            if reg_rel == "verification/specs/spec-map.json":
                b_specs = {s["id"]: s for s in b_doc.get("specifications", []) if isinstance(s, dict) and "id" in s}
                c_specs = {s["id"]: s for s in c_doc.get("specifications", []) if isinstance(s, dict) and "id" in s}
                for sid, bs in b_specs.items():
                    cs = c_specs.get(sid)
                    if not cs:
                        continue
                    if "min_distinct_states" in bs and int(cs.get("min_distinct_states", 0)) < int(bs["min_distinct_states"]):
                        errors.append(
                            f"[ADR-012 / INV-16] `spec-map.json` lowered `min_distinct_states` for `{sid}`."
                        )
                    b_req = set(bs.get("required_invariants", []))
                    c_req = set(cs.get("required_invariants", []))
                    if b_req - c_req:
                        errors.append(
                            f"[ADR-012 / INV-16] `spec-map.json` removed `required_invariants` {sorted(b_req - c_req)} for `{sid}`."
                        )
                    b_props = set(bs.get("required_properties", []))
                    c_props = set(cs.get("required_properties", []))
                    if b_props - c_props:
                        errors.append(
                            f"[ADR-012 / INV-16] `spec-map.json` removed `required_properties` {sorted(b_props - c_props)} for `{sid}`."
                        )
                    b_buggy = {str(bm["tla_file"]) for bm in bs.get("buggy_models", []) if isinstance(bm, dict) and bm.get("tla_file")}
                    c_buggy = {str(bm["tla_file"]) for bm in cs.get("buggy_models", []) if isinstance(bm, dict) and bm.get("tla_file")}
                    if b_buggy - c_buggy:
                        errors.append(
                            f"[ADR-012 / INV-16] `spec-map.json` removed `buggy_models` {sorted(b_buggy - c_buggy)} for `{sid}`."
                        )
                if "trace_validation" in b_doc and not isinstance(c_doc.get("trace_validation"), dict):
                    errors.append("[ADR-012 / INV-16] `spec-map.json` removed `trace_validation` configuration.")
                if "smt_proofs" in b_doc and not isinstance(c_doc.get("smt_proofs"), dict):
                    errors.append("[ADR-012 / INV-16] `spec-map.json` removed `smt_proofs` configuration.")

    # 7. Mutation config thresholds, commands, and mutants cannot be weakened, altered, or removed
    base_mut_raw = _git_show_text(repo_root, base_ref, "verification/mutation-config.json")
    cur_mut_path = repo_root / "verification/mutation-config.json"
    if base_mut_raw:
        if not cur_mut_path.is_file():
            errors.append("[ADR-012 / INV-16] `verification/mutation-config.json` was deleted.")
        else:
            try:
                bm = json.loads(base_mut_raw)
                cm = json.loads(cur_mut_path.read_text(encoding="utf-8"))
            except Exception as exc:
                errors.append(f"[ADR-012 / INV-16] Failed to parse `verification/mutation-config.json`: {exc}")
            else:
                if float(cm.get("minimum_mutation_score_percent", 0)) < float(bm.get("minimum_mutation_score_percent", 0)):
                    errors.append(
                        "[ADR-012 / INV-16] `mutation-config.json` lowered `minimum_mutation_score_percent`."
                    )
                for mod, bcfg in bm.get("module_baselines", {}).items():
                    ccfg = cm.get("module_baselines", {}).get(mod)
                    if not ccfg or float(ccfg.get("min_score_percent", 0)) < float(bcfg.get("min_score_percent", 0)):
                        errors.append(
                            f"[ADR-012 / INV-16] `mutation-config.json` removed or lowered baseline for `{mod}`."
                        )
                    elif ccfg.get("test_command") != bcfg.get("test_command"):
                        errors.append(
                            f"[ADR-012 / INV-16] `mutation-config.json` altered `test_command` for `{mod}`."
                        )
                b_muts = {m["id"]: m for m in bm.get("mutants", []) if isinstance(m, dict) and "id" in m}
                c_muts = {m["id"]: m for m in cm.get("mutants", []) if isinstance(m, dict) and "id" in m}
                removed_muts = sorted(set(b_muts) - set(c_muts))
                if removed_muts:
                    errors.append(
                        f"[ADR-012 / INV-16] `mutation-config.json` removed protected mutant(s) {removed_muts}."
                    )
                for mid, b_item in b_muts.items():
                    c_item = c_muts.get(mid)
                    if not c_item:
                        continue
                    if (
                        c_item.get("file") != b_item.get("file")
                        or c_item.get("target") != b_item.get("target")
                        or c_item.get("replacement") != b_item.get("replacement")
                    ):
                        errors.append(
                            f"[ADR-012 / INV-16] `mutation-config.json` altered protected mutant `{mid}` definition (requires CODEOWNERS approval)."
                        )

    return errors


def run_verification_integrity(
    repo_root: Path = REPO_ROOT,
    *,
    base_ref: str | None = None,
) -> CheckOutcome:
    """Run all anti-tamper and AGENTS.md preservation checks."""
    errors: list[str] = []
    errors.extend(check_agents_md_preservation(repo_root))
    errors.extend(check_static_test_and_workflow_hygiene(repo_root))
    if base_ref:
        errors.extend(check_diff_against_base(repo_root, base_ref))

    return CheckOutcome(
        name="verification_integrity",
        passed=len(errors) == 0,
        summary=(
            f"Verification integrity & AGENTS.md preservation checks completed"
            f"{f' against {base_ref}' if base_ref else ''}; {len(errors)} violation(s)."
        ),
        errors=errors,
        metrics={
            "agents_md_prefix_sha256_locked": ORIGINAL_AGENTS_MD_SHA256,
            "base_ref": base_ref,
            "violation_count": len(errors),
        },
    )
