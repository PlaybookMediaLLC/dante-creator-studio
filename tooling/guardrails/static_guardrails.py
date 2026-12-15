"""Fast static safety, concurrency, security, schema, and vibe-coding hygiene guardrails.

Designed to run in < 3 seconds locally (pre-commit / vibe coding) and in CI on
every pull request so high-impact bugs are blocked before code ever lands.
"""

from __future__ import annotations

from dataclasses import dataclass, field
import json
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
BUDGETS_PATH = Path(__file__).resolve().parent / "budgets.json"

EXCLUDED_SWIFT_DIRS: frozenset[str] = frozenset({"Vendor", ".build", "build", "DerivedData", ".swiftpm"})

FORBIDDEN_ENTITLEMENTS: tuple[str, ...] = (
    "com.apple.security.get-task-allow",
    "com.apple.security.cs.allow-jit",
    "com.apple.security.cs.allow-unsigned-executable-memory",
    "com.apple.security.cs.disable-executable-page-protection",
    "com.apple.security.cs.allow-dyld-environment-variables",
    "com.apple.security.cs.disable-library-validation",
    "com.apple.developer.background-tasks.continued-processing.inference",
    "com.apple.developer.coreml.neural-engine-background-execution",
)

SANDBOX_REQUIRED_ENTITLEMENTS: frozenset[str] = frozenset(
    {
        "Textream/Textream/Textream-AppStore.entitlements",
        "Textream/Textream/Textream.entitlements",
    }
)

FORBIDDEN_ASSET_PATTERNS: tuple[str, ...] = ("luxtts", "espeak")

BANNED_MODEL_REPOS: frozenset[str] = frozenset(
    {"handy-computer/moonshine-streaming-tiny-gguf"}
)

# High-confidence secret/credential patterns (must never be committed to Git).
SECRET_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("pem_private_key", re.compile(r"-----BEGIN (?:RSA |EC |DSA |OPENSSH |ENCRYPTED |PGP )?PRIVATE KEY(?: BLOCK)?-----")),
    ("github_pat", re.compile(r"\b(?:gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{22,})\b")),
    ("openai_api_key", re.compile(r"\bsk-(?:proj-)?[A-Za-z0-9_-]{32,}\b")),
    ("aws_access_key", re.compile(r"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b")),
    ("google_api_key", re.compile(r"\bAIza[0-9A-Za-z_-]{35}\b")),
    ("slack_token", re.compile(r"\bxox[baprs]-[0-9]{10,}-[A-Za-z0-9-]{10,}\b")),
    ("anthropic_key", re.compile(r"\bsk-ant-[A-Za-z0-9_-]{24,}\b")),
    ("cloudflare_api_token", re.compile(r"\bCLOUDFLARE_API_TOKEN\s*[:=]\s*['\"]?[A-Za-z0-9_-]{35,64}['\"]?")),
    ("sparkle_ed25519_private_key", re.compile(r"\bSPARKLE_ED(?:25519)?_PRIVATE_KEY\s*[:=]\s*['\"]?[A-Za-z0-9+/]{40,}={0,2}['\"]?")),
    ("apple_notary_key_base64", re.compile(r"\bAPPLE_NOTARY_KEY_BASE64\s*[:=]\s*['\"]?[A-Za-z0-9+/]{64,}={0,2}['\"]?")),
    ("macos_cert_p12_base64", re.compile(r"\bMACOS_CERT_P12_BASE64\s*[:=]\s*['\"]?[A-Za-z0-9+/]{64,}={0,2}['\"]?")),
    ("hardcoded_bearer_token", re.compile(r"Authorization['\"]?\s*[:=]\s*['\"]Bearer\s+[A-Za-z0-9._-]{24,}['\"]")),
)

# Catastrophic nested quantifier patterns (ReDoS hazard).
REDOS_PATTERNS: tuple[re.Pattern[str], ...] = (
    re.compile(r"\((?:\?:)?\s*\.\+\s*\)[+*]"),
    re.compile(r"\((?:\?:)?\s*\.\*\s*\)[+*]"),
    re.compile(r"\((?:\?:)?\s*\\[wdDsS]\+\s*\)[+*]"),
    re.compile(r"\((?:\?:)?\s*\[[^\]]+\]\+\s*\)[+*]"),
    re.compile(r"\((?:\?:)?\s*[A-Za-z0-9_]\+\s*\)[+*]"),
)

# Any `${{ ... }}` expression inside a GitHub Actions `run:` or `script:` block
# referencing attacker-controlled GitHub context fields is a shell/JS injection hazard.
GHA_EXPR_BLOCK_RE = re.compile(r"\$\{\{(.*?)\}\}", re.DOTALL)
UNTRUSTED_GHA_CONTEXT_RE = re.compile(
    r"\bgithub\.event\.(?:"
    r"pull_request\.(?:title|body|head\.ref|head\.label|head\.repo\.default_branch)|"
    r"issue\.(?:title|body)|"
    r"comment\.body|"
    r"review\.body|"
    r"review_comment\.body|"
    r"discussion\.(?:title|body)|"
    r"workflow_run\.(?:head_branch|head_commit\.message)|"
    r"head_commit\.message|"
    r"commits\[[^\]]+\]\.(?:message|author\.(?:name|email))"
    r")\b"
    r"|\bgithub\.head_ref\b"
)

CONFLICT_MARKER_RE = re.compile(r"^(?:<{7} |>{7} )", re.MULTILINE)

CODE_EXTENSIONS_FOR_REDOS: frozenset[str] = frozenset(
    {".py", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".swift", ".go", ".rb"}
)

FORBIDDEN_COMMITTED_MEDIA_EXTENSIONS: frozenset[str] = frozenset(
    {".mov", ".webm", ".wav", ".m4a", ".avi", ".mkv"}
)
FORBIDDEN_KEY_EXTENSIONS: frozenset[str] = frozenset(
    {".p8", ".p12", ".pem", ".key", ".mobileprovision"}
)
ALLOWED_MARKETING_MEDIA: frozenset[str] = frozenset({"docs/video.mp4", "docs/video.gif"})


@dataclass
class CheckOutcome:
    name: str
    passed: bool
    summary: str
    errors: list[str] = field(default_factory=list)
    warnings: list[str] = field(default_factory=list)
    metrics: dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> dict[str, Any]:
        return {
            "name": self.name,
            "passed": self.passed,
            "summary": self.summary,
            "errors": self.errors,
            "warnings": self.warnings,
            "metrics": self.metrics,
        }


def load_budgets(budgets_path: Path = BUDGETS_PATH) -> dict[str, Any]:
    data: dict[str, Any] = json.loads(budgets_path.read_text(encoding="utf-8"))
    return data


def _strip_swift_comments_and_strings(text: str) -> str:
    """Strip Swift comments (including nested /* */) and blank string literals (including
    \"\"\" multiline and #\"...\"# raw strings) while preserving exact line numbers.
    """
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]

        # Line comment //
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                i += 1
            continue

        # Nested block comment /* ... */
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            depth = 1
            i += 2
            while i < n and depth > 0:
                if text[i] == "/" and i + 1 < n and text[i + 1] == "*":
                    depth += 1
                    i += 2
                elif text[i] == "*" and i + 1 < n and text[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    if text[i] == "\n":
                        out.append("\n")
                    i += 1
            continue

        # Raw string delimiter #"..."# or #"""..."""# (optional leading #s before ")
        if ch == "#":
            j = i
            while j < n and text[j] == "#":
                j += 1
            hash_count = j - i
            if j < n and text[j] == '"':
                is_multiline = text[j : j + 3] == '"""'
                delim = ('"""' if is_multiline else '"') + ("#" * hash_count)
                i = j + (3 if is_multiline else 1)
                out.append(" ")
                escape_prefix = "\\" + ("#" * hash_count)
                while i < n:
                    if text[i : i + len(escape_prefix)] == escape_prefix and i + len(escape_prefix) < n:
                        if text[i + len(escape_prefix)] == "\n":
                            out.append("\n")
                        i += len(escape_prefix) + 1
                        continue
                    if text[i : i + len(delim)] == delim:
                        i += len(delim)
                        break
                    if text[i] == "\n":
                        out.append("\n")
                    i += 1
                continue

        # Standard or multiline string literal ("..." or """...""")
        if ch == '"':
            if text[i : i + 3] == '"""':
                i += 3
                out.append(" ")
                while i < n:
                    if text[i] == "\\" and i + 1 < n:
                        if text[i + 1] == "\n":
                            out.append("\n")
                        i += 2
                        continue
                    if text[i : i + 3] == '"""':
                        i += 3
                        break
                    if text[i] == "\n":
                        out.append("\n")
                    i += 1
                continue
            i += 1
            out.append(" ")
            while i < n:
                if text[i] == "\\" and i + 1 < n:
                    i += 2
                    continue
                if text[i] == '"':
                    i += 1
                    break
                if text[i] == "\n":
                    out.append("\n")
                    i += 1
                    break
                i += 1
            continue

        out.append(ch)
        i += 1
    return "".join(out)


def _git_staged_paths(repo_root: Path) -> list[str] | None:
    """Return NUL-split staged relative paths, or None if not a Git repo."""
    proc = subprocess.run(
        ["git", "-C", str(repo_root), "diff", "--cached", "--name-only", "-z", "--diff-filter=ACMR"],
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        return None
    return [p.decode("utf-8", errors="surrogateescape") for p in proc.stdout.split(b"\x00") if p]


def _git_read_staged_blob(repo_root: Path, rel: str) -> bytes | None:
    """Read exact staged blob bytes from the Git index (immune to working-tree divergence)."""
    proc = subprocess.run(
        ["git", "-C", str(repo_root), "show", f":{rel}"],
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        return None
    return proc.stdout


def _list_repo_files(repo_root: Path, staged_only: bool = False) -> list[str]:
    """Return relative POSIX file paths (staged blobs, or tracked + untracked non-ignored files)."""
    if staged_only:
        staged = _git_staged_paths(repo_root)
        if staged is not None:
            return staged
    else:
        proc = subprocess.run(
            ["git", "-C", str(repo_root), "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
            capture_output=True,
            check=False,
        )
        if proc.returncode == 0:
            files = [p.decode("utf-8", errors="surrogateescape") for p in proc.stdout.split(b"\x00") if p]
            if files:
                return files
    return [
        p.relative_to(repo_root).as_posix()
        for p in sorted(repo_root.rglob("*"))
        if p.is_file() and ".git" not in p.parts and "node_modules" not in p.parts
    ]


def _read_repo_file_bytes(repo_root: Path, rel: str, staged_only: bool) -> bytes | None:
    if staged_only:
        blob = _git_read_staged_blob(repo_root, rel)
        if blob is not None:
            return blob
        # Fall back only when not in a Git repo (e.g. unit-test temp dir)
        if (repo_root / ".git").exists():
            return None
    full_path = repo_root / rel
    if not full_path.is_file():
        return None
    return full_path.read_bytes()


def _is_likely_text(raw: bytes) -> bool:
    return b"\x00" not in raw[:8192]


def _has_platform_guard(cond_stack: list[str], framework: str) -> bool:
    allowed_tokens: tuple[str, ...]
    if framework == "AppKit":
        allowed_tokens = ("canImport(AppKit)", "os(macOS)")
    else:
        allowed_tokens = ("canImport(UIKit)", "os(iOS)", "os(tvOS)", "os(visionOS)")
    return any(any(tok in cond for tok in allowed_tokens) for cond in cond_stack)


def check_swift_safety_and_concurrency(
    repo_root: Path = REPO_ROOT,
    budgets: dict[str, Any] | None = None,
    staged_only: bool = False,
) -> CheckOutcome:
    """Enforce Swift 6 concurrency ratchets, crash-safety, deadlock guards, and Shared purity."""
    budgets = budgets or load_budgets()
    ratchets: dict[str, dict[str, int]] = budgets.get("swift_safety_ratchets", {})
    textream_root = repo_root / "Textream"
    if not textream_root.is_dir():
        return CheckOutcome(
            name="swift_safety_and_concurrency",
            passed=True,
            summary="No Textream/ directory found; skipped.",
        )

    errors: list[str] = []
    warnings: list[str] = []
    files_scanned = 0

    rule_patterns: list[tuple[str, str, re.Pattern[str]]] = [
        ("unchecked_sendable", "@unchecked Sendable", re.compile(r"@unchecked\s+Sendable")),
        ("try_bang", "try!", re.compile(r"\btry!")),
        ("fatal_error", "fatalError(", re.compile(r"\bfatalError\s*\(")),
        ("dispatch_main_sync", "DispatchQueue.main.sync", re.compile(r"DispatchQueue\.main\.sync\b")),
        ("nonisolated_unsafe", "nonisolated(unsafe)", re.compile(r"\bnonisolated\s*\(\s*unsafe\s*\)")),
    ]
    xctest_env_re = re.compile(r"XCTestConfigurationFilePath")
    sync_net_re = re.compile(r"\b(?:Data|String)\s*\(\s*contentsOf\s*:\s*URL\s*\(\s*string\s*:\s*\"https?://")
    raw_install_tap_re = re.compile(r"\binstallTap\s*\(\s*onBus\s*:")
    swiftui_single_window_re = re.compile(r"\bWindow\s*\(")
    terminate_after_last_window_re = re.compile(
        r"\bfunc\s+applicationShouldTerminateAfterLastWindowClosed\s*\([^)]*\)\s*->\s*Bool\s*\{"
    )
    shared_non_swift_exts = frozenset({".m", ".mm", ".c", ".cc", ".cpp", ".cxx", ".h", ".hh", ".hpp", ".hxx"})
    totals: dict[str, int] = {k: 0 for k, _, _ in rule_patterns}
    totals["xctest_env_branch"] = 0

    if staged_only:
        staged_all = _list_repo_files(repo_root, staged_only=True)
        candidate_rels = [
            rel
            for rel in staged_all
            if rel.startswith("Textream/") and rel.endswith(".swift")
        ]
        shared_non_swift_rels = [
            rel
            for rel in staged_all
            if rel.startswith("Textream/Shared/") and Path(rel).suffix.lower() in shared_non_swift_exts
        ]
    else:
        candidate_rels = [
            p.relative_to(repo_root).as_posix() for p in sorted(textream_root.rglob("*.swift"))
        ]
        shared_dir = textream_root / "Shared"
        shared_non_swift_rels = (
            [
                p.relative_to(repo_root).as_posix()
                for p in sorted(shared_dir.rglob("*"))
                if p.is_file() and p.suffix.lower() in shared_non_swift_exts
            ]
            if shared_dir.is_dir()
            else []
        )

    for rel in shared_non_swift_rels:
        errors.append(
            f"{rel}: C/C++/Objective-C file in Textream/Shared/ breaks SwiftPM symlinked benchmarks/speech-tracking targets. "
            "Keep ObjC bridges inside Textream/Textream/ and Textream/TextreamiOS/."
        )

    for rel in candidate_rels:
        rel_inside = rel[len("Textream/") :] if rel.startswith("Textream/") else rel
        rel_parts = Path(rel_inside).parts
        is_dante_synth_src = rel_inside.startswith("Vendor/DanteSynthesisKit/Sources/")
        if any(part in EXCLUDED_SWIFT_DIRS for part in rel_parts) and not is_dante_synth_src:
            continue
        raw_bytes = _read_repo_file_bytes(repo_root, rel, staged_only=staged_only)
        if raw_bytes is None:
            continue
        raw_text = raw_bytes.decode("utf-8", errors="ignore")
        is_test_file = bool(rel_parts) and (rel_parts[0].endswith("Tests") or "Tests" in rel_parts)
        files_scanned += 1
        cleaned = _strip_swift_comments_and_strings(raw_text)

        if not is_test_file:
            for rule_key, label, pattern in rule_patterns:
                count = len(pattern.findall(cleaned))
                totals[rule_key] += count
                effective_key = (
                    "dante_synthesis_unchecked_sendable"
                    if is_dante_synth_src and rule_key == "unchecked_sendable"
                    else rule_key
                )
                allowed = int(ratchets.get(effective_key, {}).get(rel_inside, 0))
                if count > allowed:
                    errors.append(
                        f"Textream/{rel_inside}: found {count} occurrence(s) of `{label}` "
                        f"(ratchet limit: {allowed}). Use structured concurrency / safe error handling instead."
                    )
                elif count < allowed:
                    warnings.append(
                        f"Textream/{rel_inside}: `{label}` dropped from {allowed} to {count} — "
                        "tighten tooling/guardrails/budgets.json ratchet!"
                    )

            xctest_count = len(xctest_env_re.findall(raw_text))
            totals["xctest_env_branch"] += xctest_count
            if "xctest_env_branch" in ratchets:
                xctest_allowed = int(ratchets.get("xctest_env_branch", {}).get(rel_inside, 0))
                if xctest_count > xctest_allowed:
                    errors.append(
                        f"Textream/{rel_inside}: found {xctest_count} occurrence(s) of `XCTestConfigurationFilePath` "
                        f"(ratchet limit: {xctest_allowed}). Inject protocol dependencies instead of branching production logic on XCTest env."
                    )
                elif xctest_count < xctest_allowed:
                    warnings.append(
                        f"Textream/{rel_inside}: `XCTestConfigurationFilePath` dropped from {xctest_allowed} to {xctest_count} — "
                        "tighten tooling/guardrails/budgets.json ratchet!"
                    )

            # Check raw text (minus comments) for synchronous HTTP URL fetches so literal URLs are visible.
            if sync_net_re.search(raw_text):
                errors.append(
                    f"Textream/{rel_inside}: synchronous network I/O via Data/String(contentsOf: http...) is forbidden."
                )

            # Enforce INC-009: production Swift must never call raw AVAudioNode.installTap(onBus:) directly
            # because CoreAudio HAL / Bluetooth HFP transitions throw uncatchable Objective-C NSExceptions.
            if raw_install_tap_re.search(cleaned):
                errors.append(
                    f"Textream/{rel_inside}: raw AVAudioNode.installTap(onBus:) call is forbidden (INC-009). "
                    "Use AudioInputTapGuard.installTapSafely(...) on macOS or DanteObjCExceptionCatcher.installTap(...) on iOS."
                )

            # Enforce INC-008: single-window SwiftUI Window(...) scene in TextreamApp.swift MUST implement
            # applicationShouldTerminateAfterLastWindowClosed returning false so hiding the Studio window never quits the app.
            if rel_inside == "Textream/TextreamApp.swift" and swiftui_single_window_re.search(cleaned):
                term_m = terminate_after_last_window_re.search(cleaned)
                if term_m is None:
                    errors.append(
                        f"Textream/{rel_inside}: single-window SwiftUI Window(...) scene MUST implement "
                        "applicationShouldTerminateAfterLastWindowClosed(_:) returning false (INC-008)."
                    )
                else:
                    body = _extract_brace_block(cleaned, term_m.end() - 1).strip()
                    if body == "true" or re.search(r"\breturn\s+true\b", body):
                        errors.append(
                            f"Textream/{rel_inside}: applicationShouldTerminateAfterLastWindowClosed(_:) MUST NOT return true (INC-008)."
                        )

        if rel_parts and rel_parts[0] in {"Shared", "SharedSynthesis"}:
            cond_stack: list[str] = []
            for lineno, line in enumerate(cleaned.splitlines(), 1):
                stripped = line.strip()
                if stripped.startswith("#if "):
                    cond_stack.append(stripped[4:].strip())
                elif stripped.startswith("#elseif "):
                    if cond_stack:
                        cond_stack[-1] = stripped[8:].strip()
                elif stripped.startswith("#else"):
                    if cond_stack:
                        cond_stack[-1] = f"!({cond_stack[-1]})"
                elif stripped.startswith("#endif"):
                    if cond_stack:
                        cond_stack.pop()
                else:
                    imp = re.match(r"^(?:@preconcurrency\s+)?import\s+(AppKit|UIKit)\b", stripped)
                    if imp and not _has_platform_guard(cond_stack, imp.group(1)):
                        errors.append(
                            f"Textream/{rel_inside}:{lineno}: unguarded `{stripped}` in {rel_parts[0]}/ breaks cross-platform macOS/iOS builds. "
                            f"Guard with `#if canImport({imp.group(1)})` or keep {rel_parts[0]}/ platform-agnostic."
                        )
                    if rel_parts[0] == "Shared" and re.match(
                        r"^(?:@preconcurrency\s+)?import\s+(?:FluidAudio|DanteSynthesisKit)\b", stripped
                    ):
                        errors.append(
                            f"Textream/{rel_inside}:{lineno}: `{stripped}` in Shared/ violates ADR-014 boundary. "
                            "Keep FluidAudio/DanteSynthesisKit isolated inside SharedSynthesis/ and Vendor/DanteSynthesisKit/."
                        )

        if not is_test_file:
            # Enforce 1,000-line ratchet on newly decomposed Studio/ files (`#146` MNT-6).
            max_studio_lines = int(budgets.get("repo_hygiene", {}).get("swift_studio_max_file_lines", 1000))
            if (
                rel_inside.startswith("Textream/Studio/")
                and not rel_inside.startswith("Textream/Studio/Legacy/")
            ):
                line_count = len(raw_text.splitlines())
                if line_count > max_studio_lines:
                    errors.append(
                        f"Textream/{rel_inside}: {line_count} lines exceeds Studio decomposition cap ({max_studio_lines}). "
                        "Extract focused subviews or sub-coordinators."
                    )

            # Enforce `#if DEBUG` guard on debug/test launch flags & CloudKit disable env var (`#146` SEC-5).
            debug_only_tokens = (
                '"DANTE_DISABLE_CLOUDKIT"',
                '"-DanteResetOnboarding"',
                '"-DanteSkipOnboarding"',
                '"-DanteInitialStage"',
                '"-DanteClassicMode"',
                '"-DanteLegacyLayout"',
            )
            if any(tok in raw_text for tok in debug_only_tokens):
                # Strip only Swift comments (// and nested /* */) while keeping string literals intact
                # so commented-out `#if DEBUG` directives or flags cannot distort the stack.
                comment_stripped_lines = _strip_swift_comments_preserving_strings(raw_text).splitlines()
                debug_stack: list[bool] = []
                for lineno, line in enumerate(comment_stripped_lines, 1):
                    stripped = line.strip()
                    if stripped.startswith("#if "):
                        debug_stack.append(_condition_requires_debug(stripped[4:].strip()))
                    elif stripped.startswith("#elseif "):
                        if debug_stack:
                            debug_stack[-1] = _condition_requires_debug(stripped[8:].strip())
                    elif stripped.startswith("#else"):
                        if debug_stack:
                            debug_stack[-1] = False
                    elif stripped.startswith("#endif"):
                        if debug_stack:
                            debug_stack.pop()
                    else:
                        for tok in debug_only_tokens:
                            if tok in line:
                                if not any(debug_stack):
                                    errors.append(
                                        f"Textream/{rel_inside}:{lineno}: debug/test launch flag {tok} MUST be guarded inside `#if DEBUG` (`SEC-5`)."
                                    )

    return CheckOutcome(
        name="swift_safety_and_concurrency",
        passed=len(errors) == 0,
        summary=f"Scanned {files_scanned} Swift files; {len(errors)} violation(s).",
        errors=errors,
        warnings=warnings,
        metrics={"swift_files_scanned": files_scanned, "ratchet_totals": totals},
    )


def _extract_brace_block(text: str, open_brace_index: int) -> str:
    """Return contents inside balanced `{ ... }` starting at `open_brace_index`."""
    if open_brace_index < 0 or open_brace_index >= len(text) or text[open_brace_index] != "{":
        return ""
    depth = 0
    for idx in range(open_brace_index, len(text)):
        ch = text[idx]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return text[open_brace_index + 1 : idx]
    return text[open_brace_index + 1 :]


def _strip_swift_comments_preserving_strings(text: str) -> str:
    """Strip Swift // and nested /* ... */ comments while preserving string literals (including #\"...\"# raw strings) and line numbers."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            while i < n and text[i] != "\n":
                i += 1
            continue
        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            depth = 1
            i += 2
            while i < n and depth > 0:
                if text[i] == "/" and i + 1 < n and text[i + 1] == "*":
                    depth += 1
                    i += 2
                elif text[i] == "*" and i + 1 < n and text[i + 1] == "/":
                    depth -= 1
                    i += 2
                else:
                    if text[i] == "\n":
                        out.append("\n")
                    i += 1
            continue
        if ch == "#":
            j = i
            while j < n and text[j] == "#":
                j += 1
            hash_count = j - i
            if j < n and text[j] == '"':
                is_multiline = text[j : j + 3] == '"""'
                open_delim = ("#" * hash_count) + ('"""' if is_multiline else '"')
                close_delim = ('"""' if is_multiline else '"') + ("#" * hash_count)
                escape_prefix = "\\" + ("#" * hash_count)
                out.append(open_delim)
                i = j + (3 if is_multiline else 1)
                while i < n:
                    if text[i : i + len(escape_prefix)] == escape_prefix and i + len(escape_prefix) < n:
                        step = len(escape_prefix) + 1
                        out.append(text[i : i + step])
                        i += step
                        continue
                    if text[i : i + len(close_delim)] == close_delim:
                        out.append(close_delim)
                        i += len(close_delim)
                        break
                    out.append(text[i])
                    i += 1
                continue
        if ch == '"':
            if text[i : i + 3] == '"""':
                out.append('"""')
                i += 3
                while i < n:
                    if text[i] == "\\" and i + 1 < n:
                        out.append(text[i : i + 2])
                        i += 2
                        continue
                    if text[i : i + 3] == '"""':
                        out.append('"""')
                        i += 3
                        break
                    out.append(text[i])
                    i += 1
                continue
            out.append('"')
            i += 1
            while i < n:
                if text[i] == "\\" and i + 1 < n:
                    out.append(text[i : i + 2])
                    i += 2
                    continue
                out.append(text[i])
                if text[i] == '"' or text[i] == "\n":
                    i += 1
                    break
                i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _condition_requires_debug(cond: str) -> bool:
    """Return True only when a Swift `#if` condition unconditionally requires `DEBUG` (rejects `!DEBUG` and `DEBUG || ...`)."""
    cleaned = cond.strip()
    while cleaned.startswith("(") and cleaned.endswith(")"):
        # Only unwrap matching outer parentheses
        depth = 0
        matched = True
        for idx, ch in enumerate(cleaned):
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0 and idx < len(cleaned) - 1:
                    matched = False
                    break
        if matched and depth == 0:
            cleaned = cleaned[1:-1].strip()
        else:
            break
    if cleaned.startswith("!") or "||" in cleaned:
        return False
    parts = [p.strip() for p in cleaned.split("&&")]
    for part in parts:
        p = part.strip("() ")
        if p == "DEBUG":
            return True
    return False


def extract_embedded_html(
    swift_content: str,
    server_name: str,
    *,
    ws_port: int = 7374,
    auth_token: str = "test-token-123456",
) -> tuple[str | None, str | None, str | None]:
    """Extract embedded HTML and inline <script> JS from BrowserServer.swift or DirectorServer.swift."""
    match = re.search(r'"""\s*(<!DOCTYPE html>.*?</html>)\s*"""', swift_content, re.DOTALL)
    if not match:
        return None, None, f"Could not extract embedded HTML template from {server_name}"
    html = match.group(1)
    html = html.replace("\\(wsPort)", str(ws_port)).replace("\\(authToken)", auth_token)
    html = html.replace('\\"', '"').replace("\\\\", "\\")
    scripts = re.findall(r"<script[^>]*>(.*?)</script>", html, re.DOTALL)
    if not scripts:
        return html, None, f"No inline <script> found in {server_name} embedded HTML"
    return html, "\n".join(scripts), None


def check_embedded_web_servers(
    repo_root: Path = REPO_ROOT,
    staged_only: bool = False,
) -> CheckOutcome:
    """Validate JS syntax and XSS hygiene for embedded BrowserServer and DirectorServer HTML."""
    errors: list[str] = []
    warnings: list[str] = []
    checked_servers: list[str] = []
    node_bin = shutil.which("node")

    dangerous_js_patterns: tuple[tuple[str, re.Pattern[str]], ...] = (
        ("eval()", re.compile(r"\beval\s*\(")),
        ("new Function()", re.compile(r"\bnew\s+Function\s*\(")),
        ("document.write()", re.compile(r"\bdocument\.write(?:ln)?\s*\(")),
        ("outerHTML assignment", re.compile(r"\.outerHTML\s*[+]?=")),
        ("insertAdjacentHTML()", re.compile(r"\.insertAdjacentHTML\s*\(")),
        ("innerHTML +=", re.compile(r"\.innerHTML\s*\+=")),
        ("bracket innerHTML assignment", re.compile(r"""\[\s*['"`]innerHTML['"`]\s*\]\s*[+]?=""")),
        ("setHTMLUnsafe()", re.compile(r"\.setHTMLUnsafe\s*\(")),
        ("parseHTMLUnsafe()", re.compile(r"\.parseHTMLUnsafe\s*\(")),
        ("createContextualFragment()", re.compile(r"\.createContextualFragment\s*\(")),
        ("srcdoc assignment", re.compile(r"\.srcdoc\s*=")),
        ("DOMParser.parseFromString()", re.compile(r"\bDOMParser\b")),
        ("string setTimeout()", re.compile(r"""\bsetTimeout\s*\(\s*['"`]""")),
        ("string setInterval()", re.compile(r"""\bsetInterval\s*\(\s*['"`]""")),
        ("location.href assignment", re.compile(r"\blocation\.href\s*=")),
        ("location.assign()/replace()", re.compile(r"\blocation\.(?:assign|replace)\s*\(")),
    )

    staged_set = set(_list_repo_files(repo_root, staged_only=True)) if staged_only else None
    targets = [
        ("BrowserServer", "Textream/Textream/BrowserServer.swift"),
        ("DirectorServer", "Textream/Textream/DirectorServer.swift"),
    ]
    for server_name, rel in targets:
        if staged_set is not None and rel not in staged_set:
            continue
        raw_bytes = _read_repo_file_bytes(repo_root, rel, staged_only=staged_only)
        if raw_bytes is None:
            continue
        checked_servers.append(server_name)
        _html, js_code, err = extract_embedded_html(raw_bytes.decode("utf-8", errors="ignore"), server_name)
        if err or js_code is None:
            errors.append(err or f"Missing JS in {server_name}")
            continue

        for label, pat in dangerous_js_patterns:
            if pat.search(js_code):
                errors.append(f"{server_name}: forbidden unsafe JS sink `{label}` detected.")

        for m in re.finditer(r"\.innerHTML\s*=\s*([^\n;]+)", js_code):
            rhs = m.group(1).split("//", 1)[0].strip()
            if rhs not in {"''", '""'}:
                errors.append(
                    f"{server_name}: dynamic `.innerHTML = {rhs}` detected; use `.textContent` or DOM nodes for XSS safety."
                )

        if node_bin:
            with tempfile.TemporaryDirectory() as tmp_dir:
                tmp_path = Path(tmp_dir) / f"{server_name}.js"
                tmp_path.write_text(js_code, encoding="utf-8")
                proc = subprocess.run(
                    [node_bin, "--check", str(tmp_path)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                if proc.returncode != 0:
                    errors.append(
                        f"{server_name}: embedded JS syntax error (`node --check`):\n{proc.stderr.strip()}"
                    )
        else:
            warnings.append("node not found in PATH; skipped embedded JS syntax parse.")

    return CheckOutcome(
        name="embedded_web_servers",
        passed=len(errors) == 0,
        summary=f"Validated embedded HTML/JS for {', '.join(checked_servers) or 'none'}; {len(errors)} error(s).",
        errors=errors,
        warnings=warnings,
        metrics={"servers_checked": checked_servers},
    )


def _validate_xcode_pbxproj_and_pins(
    repo_root: Path,
    staged_set: set[str] | None,
    staged_only: bool,
) -> list[str]:
    """Validate project.pbxproj AppStore plist/entitlement parity (prevents RISK-014) and Package.resolved SHA pins."""
    errors: list[str] = []
    pbx_rel = "Textream/Textream.xcodeproj/project.pbxproj"
    if staged_set is None or pbx_rel in staged_set:
        raw_pbx = _read_repo_file_bytes(repo_root, pbx_rel, staged_only=staged_only)
        if raw_pbx is not None:
            pbx_text = raw_pbx.decode("utf-8", errors="ignore")
            sec_m = re.search(
                r"/\*\s*Begin XCBuildConfiguration section\s*\*/(.*?)/\*\s*End XCBuildConfiguration section\s*\*/",
                pbx_text,
                re.DOTALL,
            )
            section_text = sec_m.group(1) if sec_m else pbx_text
            matched_macos_appstore = 0
            for m in re.finditer(
                r"([A-F0-9]{24})(?:\s*/\*[^*]*\*/)?\s*=\s*\{\s*isa\s*=\s*XCBuildConfiguration\s*;(.*?)\n[ \t]*\};",
                section_text,
                re.DOTALL,
            ):
                cfg_id, body = m.group(1), m.group(2)
                ent_m = re.search(r'\bCODE_SIGN_ENTITLEMENTS\s*=\s*"?([^";]+)"?;', body)
                plist_m = re.search(r'\bINFOPLIST_FILE\s*=\s*"?([^";]+)"?;', body)
                ent_val = ent_m.group(1).strip() if ent_m else ""
                plist_val = plist_m.group(1).strip() if plist_m else ""
                if ent_val == "Textream/Textream-AppStore.entitlements":
                    matched_macos_appstore += 1
                    if plist_val != "Info-AppStore.plist":
                        errors.append(
                            f"{pbx_rel}: macOS AppStore config `{cfg_id}` uses `{plist_val or '<missing>'}` instead of `Info-AppStore.plist` "
                            "(RISK-014: Mac App Store builds must exclude Sparkle SU* Info.plist keys)."
                        )
                bh_m = re.search(r'\bSWIFT_OBJC_BRIDGING_HEADER\s*=\s*"?([^";]+)"?;', body)
                if bh_m:
                    bh_val = bh_m.group(1).strip()
                    for prefix in ("$(SRCROOT)/", "$(PROJECT_DIR)/"):
                        if bh_val.startswith(prefix):
                            bh_val = bh_val[len(prefix) :]
                            break
                    if bh_val and "$(" not in bh_val:
                        bh_rel = f"Textream/{bh_val.lstrip('/')}"
                        if _read_repo_file_bytes(repo_root, bh_rel, staged_only=staged_only) is None:
                            errors.append(
                                f"{pbx_rel}: config `{cfg_id}` references missing SWIFT_OBJC_BRIDGING_HEADER `{bh_val}`."
                            )
            if matched_macos_appstore == 0:
                errors.append(
                    f"{pbx_rel}: expected at least one macOS XCBuildConfiguration referencing `Textream/Textream-AppStore.entitlements`, found 0."
                )

    resolved_rel = "Textream/Textream.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    if staged_set is None or resolved_rel in staged_set:
        raw_res = _read_repo_file_bytes(repo_root, resolved_rel, staged_only=staged_only)
        if raw_res is not None:
            try:
                res_doc = json.loads(raw_res.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                errors.append(f"{resolved_rel}: invalid JSON ({exc})")
            else:
                hex40 = re.compile(r"^[0-9a-f]{40}$")
                for pin in res_doc.get("pins", []):
                    identity = str(pin.get("identity", "?"))
                    rev = str((pin.get("state") or {}).get("revision", ""))
                    if not hex40.match(rev):
                        errors.append(f"{resolved_rel}: pin `{identity}` has non-40-char SHA revision `{rev}`.")

    return errors


def check_plists_entitlements_and_catalog(
    repo_root: Path = REPO_ROOT,
    staged_only: bool = False,
) -> CheckOutcome:
    """Validate XML plists, PrivacyInfo manifests, entitlements, project.pbxproj, and SpeechModelCatalog.json."""
    errors: list[str] = []
    warnings: list[str] = []
    plists_checked = 0

    staged_set = set(_list_repo_files(repo_root, staged_only=True)) if staged_only else None
    textream_root = repo_root / "Textream"
    if textream_root.is_dir():
        if staged_set is not None:
            plist_rels = [
                rel
                for rel in sorted(staged_set)
                if rel.startswith("Textream/") and Path(rel).suffix in {".plist", ".entitlements", ".xcprivacy"}
            ]
        else:
            plist_rels = sorted(
                p.relative_to(repo_root).as_posix()
                for ext in ("*.plist", "*.entitlements", "*.xcprivacy")
                for p in textream_root.rglob(ext)
            )

        for rel in plist_rels:
            rel_parts = Path(rel).parts
            if any(part in EXCLUDED_SWIFT_DIRS for part in rel_parts):
                continue
            raw_bytes = _read_repo_file_bytes(repo_root, rel, staged_only=staged_only)
            if raw_bytes is None:
                continue
            plists_checked += 1
            try:
                data = plistlib.loads(raw_bytes)
            except Exception as exc:
                errors.append(f"{rel}: invalid plist XML ({exc})")
                continue
            if not isinstance(data, dict):
                errors.append(f"{rel}: root plist object must be a dictionary")
                continue

            p_name = Path(rel).name
            if rel.endswith(".entitlements"):
                for forbidden in FORBIDDEN_ENTITLEMENTS:
                    if data.get(forbidden):
                        errors.append(f"{rel}: forbidden entitlement `{forbidden}` enabled")
                if rel in SANDBOX_REQUIRED_ENTITLEMENTS:
                    if data.get("com.apple.security.app-sandbox") is not True:
                        errors.append(f"{rel}: macOS build must keep com.apple.security.app-sandbox = true")

            if p_name == "PrivacyInfo.xcprivacy":
                if data.get("NSPrivacyTracking") is not False:
                    errors.append(f"{rel}: NSPrivacyTracking must remain false")
                if not isinstance(data.get("NSPrivacyAccessedAPITypes"), list) or not data["NSPrivacyAccessedAPITypes"]:
                    errors.append(f"{rel}: NSPrivacyAccessedAPITypes must be a non-empty list")

        errors.extend(_validate_xcode_pbxproj_and_pins(repo_root, staged_set, staged_only))

    catalog_rel = "Textream/Textream/Resources/SpeechModelCatalog.json"
    models_checked = 0
    if staged_set is None or catalog_rel in staged_set:
        raw_catalog = _read_repo_file_bytes(repo_root, catalog_rel, staged_only=staged_only)
        if raw_catalog is not None:
            try:
                catalog = json.loads(raw_catalog.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                errors.append(f"SpeechModelCatalog.json: invalid JSON ({exc})")
            else:
                ver = catalog.get("catalog_version")
                if not isinstance(ver, int) or isinstance(ver, bool) or ver < 1:
                    errors.append("SpeechModelCatalog.json: missing or invalid integer catalog_version")
                models = catalog.get("models")
                if not isinstance(models, list) or not models:
                    errors.append("SpeechModelCatalog.json: `models` must be a non-empty array")
                else:
                    seen_repos: set[str] = set()
                    hex40 = re.compile(r"^[0-9a-f]{40}$")
                    hex64 = re.compile(r"^[0-9a-f]{64}$")
                    for idx, model in enumerate(models):
                        models_checked += 1
                        repo_id = model.get("repo_id", "")
                        if not isinstance(repo_id, str) or "/" not in repo_id:
                            errors.append(f"SpeechModelCatalog.json: models[{idx}] invalid repo_id `{repo_id}`")
                            continue
                        if repo_id in BANNED_MODEL_REPOS:
                            errors.append(f"SpeechModelCatalog.json: banned model `{repo_id}` must stay excluded")
                        if repo_id in seen_repos:
                            errors.append(f"SpeechModelCatalog.json: duplicate repo_id `{repo_id}`")
                        seen_repos.add(repo_id)

                        rev = model.get("revision", "")
                        if not isinstance(rev, str) or not hex40.match(rev):
                            errors.append(f"SpeechModelCatalog.json: {repo_id} has non-SHA1 revision `{rev}`")

                        files = model.get("files")
                        if not isinstance(files, list) or not files:
                            errors.append(f"SpeechModelCatalog.json: {repo_id} must list at least one file")
                            continue
                        quants: set[str] = set()
                        for f in files:
                            fname = f.get("filename", "")
                            if not isinstance(fname, str) or not fname or "/" in fname or ".." in fname:
                                errors.append(f"SpeechModelCatalog.json: {repo_id} has unsafe filename `{fname}`")
                            quant = f.get("quant", "")
                            quants.add(str(quant))
                            sha = f.get("sha256", "")
                            size = f.get("size_bytes", 0)
                            if not isinstance(sha, str) or not hex64.match(sha):
                                errors.append(f"SpeechModelCatalog.json: {repo_id}/{fname} invalid sha256")
                            if not isinstance(size, int) or isinstance(size, bool) or size <= 0:
                                errors.append(f"SpeechModelCatalog.json: {repo_id}/{fname} invalid size_bytes")
                        default_quant = model.get("default_quant")
                        if default_quant not in quants:
                            errors.append(
                                f"SpeechModelCatalog.json: {repo_id} default_quant `{default_quant}` not in files {sorted(quants)}"
                            )

    for json_rel in ("package.json", "web/package.json", ".releaserc.json", "tooling/guardrails/budgets.json"):
        if staged_set is not None and json_rel not in staged_set:
            continue
        raw_json = _read_repo_file_bytes(repo_root, json_rel, staged_only=staged_only)
        if raw_json is not None:
            try:
                json.loads(raw_json.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError) as exc:
                errors.append(f"{json_rel}: invalid JSON ({exc})")

    return CheckOutcome(
        name="plists_entitlements_and_catalog",
        passed=len(errors) == 0,
        summary=f"Validated {plists_checked} plist/entitlement files and {models_checked} speech catalog models; {len(errors)} error(s).",
        errors=errors,
        warnings=warnings,
        metrics={"plists_checked": plists_checked, "catalog_models_checked": models_checked},
    )


def _find_untrusted_gha_expressions(line: str) -> list[str]:
    hits: list[str] = []
    for expr_match in GHA_EXPR_BLOCK_RE.finditer(line):
        inner = expr_match.group(1)
        if UNTRUSTED_GHA_CONTEXT_RE.search(inner):
            hits.append(expr_match.group(0).strip())
    return hits


GHA_PINNED_SHA_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_./-]+)?@[0-9a-f]{40}$")
GHA_DOCKER_DIGEST_RE = re.compile(r"^docker://[^\s@]+@sha256:[0-9a-f]{64}$")


def _validate_gha_uses_ref(rel: str, scope: str, uses_val: str) -> str | None:
    if uses_val.startswith("./"):
        return None
    if uses_val.startswith("docker://"):
        if not GHA_DOCKER_DIGEST_RE.match(uses_val):
            return (
                f"{rel}: {scope} uses unpinned container action `{uses_val}`; pin `docker://` refs to `@sha256:<64-hex>`."
            )
        return None
    if not GHA_PINNED_SHA_RE.match(uses_val):
        return (
            f"{rel}: {scope} uses floating action ref `{uses_val}`; pin every third-party action to a full 40-char commit SHA."
        )
    return None


def check_github_workflows_security(
    repo_root: Path = REPO_ROOT,
    staged_only: bool = False,
) -> CheckOutcome:
    """Validate workflow files against shell/script injection, unpinned actions, missing timeouts, and YAML errors."""
    wf_dir = repo_root / ".github/workflows"
    if not wf_dir.is_dir():
        return CheckOutcome(name="github_workflows_security", passed=True, summary="No workflows directory.")

    errors: list[str] = []
    warnings: list[str] = []
    workflows_checked = 0

    staged_set = set(_list_repo_files(repo_root, staged_only=True)) if staged_only else None
    if staged_set is not None:
        wf_rels = [
            rel
            for rel in sorted(staged_set)
            if rel.startswith(".github/workflows/") and rel.endswith((".yml", ".yaml"))
        ]
    else:
        wf_rels = sorted(
            wf.relative_to(repo_root).as_posix()
            for wf in list(wf_dir.glob("*.yml")) + list(wf_dir.glob("*.yaml"))
        )

    block_scalar_re = re.compile(r"^[|>][+-]?\d*(?:\s+#.*)?$")
    script_key_re = re.compile(r"^(?:-\s+)?(?:run|script):\s*(.*)$")

    for rel in wf_rels:
        raw_bytes = _read_repo_file_bytes(repo_root, rel, staged_only=staged_only)
        if raw_bytes is None:
            continue
        workflows_checked += 1
        text = raw_bytes.decode("utf-8", errors="ignore")
        lines = text.splitlines()

        if re.search(r"^[ ]*\t", text, re.MULTILINE):
            errors.append(f"{rel}: contains tab indentation (invalid YAML).")

        # Fail closed when PyYAML is unavailable so structural workflow checks can never be silently skipped.
        parsed_wf: dict[str, Any] | None = None
        try:
            import yaml  # type: ignore[import-untyped]  # noqa: PLC0415

            loaded = yaml.safe_load(text)
            if isinstance(loaded, dict):
                parsed_wf = loaded
        except ImportError:
            errors.append(
                f"{rel}: PyYAML is required for fail-closed GitHub Actions workflow validation (`pip install -r requirements-dev.txt`)."
            )
        except Exception as exc:
            errors.append(f"{rel}: invalid YAML syntax ({exc})")

        seen_yaml_expr_errors: set[str] = set()
        if parsed_wf is not None and isinstance(parsed_wf.get("jobs"), dict):
            for job_id, job_cfg in parsed_wf["jobs"].items():
                if not isinstance(job_cfg, dict):
                    continue
                if "uses" in job_cfg:
                    job_uses_err = _validate_gha_uses_ref(rel, f"job `{job_id}`", str(job_cfg["uses"]).strip())
                    if job_uses_err:
                        errors.append(job_uses_err)
                elif "timeout-minutes" not in job_cfg:
                    errors.append(
                        f"{rel}: job `{job_id}` is missing mandatory `timeout-minutes:` (prevents runaway CI billing)."
                    )
                for step in job_cfg.get("steps") or []:
                    if not isinstance(step, dict):
                        continue
                    if "uses" in step:
                        step_uses_err = _validate_gha_uses_ref(rel, f"job `{job_id}`", str(step["uses"]).strip())
                        if step_uses_err:
                            errors.append(step_uses_err)
                    # Scan full parsed YAML `run:` and `with.script:` strings so multi-line `${{\n ...\n}}` cannot bypass line scanning.
                    exec_strings: list[str] = []
                    if isinstance(step.get("run"), str):
                        exec_strings.append(step["run"])
                    with_cfg = step.get("with")
                    if isinstance(with_cfg, dict) and isinstance(with_cfg.get("script"), str):
                        exec_strings.append(with_cfg["script"])
                    for exec_body in exec_strings:
                        for bad in _find_untrusted_gha_expressions(exec_body):
                            compact = re.sub(r"\s+", " ", bad)
                            key = f"{job_id}:{compact}"
                            if key not in seen_yaml_expr_errors:
                                seen_yaml_expr_errors.add(key)
                                errors.append(
                                    f"{rel}: job `{job_id}` interpolates untrusted expression `{compact}` directly inside `run:`/`script:`. "
                                    "Pass it via an `env:` variable to prevent shell/script injection."
                                )

        in_exec_block = False
        block_indent = 0
        for lineno, line in enumerate(lines, 1):
            stripped = line.lstrip(" ")
            indent = len(line) - len(stripped)

            if in_exec_block:
                if not stripped:
                    continue
                if indent <= block_indent:
                    in_exec_block = False
                else:
                    # NEVER skip `#` comments inside run:/script: — GitHub expands ${{ }} before execution!
                    for bad in _find_untrusted_gha_expressions(line):
                        compact = re.sub(r"\s+", " ", bad)
                        if not any(k.endswith(f":{compact}") for k in seen_yaml_expr_errors):
                            errors.append(
                                f"{rel}:{lineno}: untrusted expression `{bad}` interpolated directly inside `run:`/`script:` block. "
                                "Pass it via an `env:` variable to prevent shell/script injection."
                            )
                    continue

            if not stripped or stripped.startswith("#"):
                continue

            key_match = script_key_re.match(stripped)
            if key_match:
                inline_val = key_match.group(1).strip()
                if inline_val == "" or block_scalar_re.match(inline_val):
                    in_exec_block = True
                    block_indent = indent
                else:
                    for bad in _find_untrusted_gha_expressions(inline_val):
                        compact = re.sub(r"\s+", " ", bad)
                        if not any(k.endswith(f":{compact}") for k in seen_yaml_expr_errors):
                            errors.append(
                                f"{rel}:{lineno}: untrusted expression `{bad}` interpolated directly in inline `run:`/`script:`. "
                                "Pass it via an `env:` variable."
                            )

    return CheckOutcome(
        name="github_workflows_security",
        passed=len(errors) == 0,
        summary=f"Audited {workflows_checked} GitHub Actions workflows; {len(errors)} security/syntax issue(s).",
        errors=errors,
        warnings=warnings,
        metrics={"workflows_checked": workflows_checked},
    )


RETIRED_GLOSSARY_TERMS: tuple[tuple[str, str], ...] = (
    ("Remote Connection", "Browser Monitor"),
    ("Director Mode", "Director Console"),
    ("Mac Studio Remote", "iOS Studio Remote"),
    ("Word Tracking", "Smart Follow"),
    ("Project Folder", "Project"),
)


def check_canonical_glossary(
    repo_root: Path = REPO_ROOT,
    staged_only: bool = False,
) -> CheckOutcome:
    """Enforce `#146` Canonical Product Glossary on user-facing web source files."""
    web_src = repo_root / "web/src"
    if not web_src.is_dir():
        return CheckOutcome(name="canonical_glossary", passed=True, summary="No web/src directory.")

    errors: list[str] = []
    scanned = 0
    staged_set = set(_list_repo_files(repo_root, staged_only=True)) if staged_only else None
    if staged_set is not None:
        rels = [
            r
            for r in sorted(staged_set)
            if r.startswith("web/src/") and Path(r).suffix in {".ts", ".tsx"}
        ]
    else:
        rels = sorted(
            p.relative_to(repo_root).as_posix()
            for p in web_src.rglob("*")
            if p.is_file() and p.suffix in {".ts", ".tsx"}
        )

    for rel in rels:
        if Path(rel).name in {"routeTree.gen.ts", "changelog.ts"}:
            continue
        raw_bytes = _read_repo_file_bytes(repo_root, rel, staged_only=staged_only)
        if raw_bytes is None:
            continue
        scanned += 1
        text = raw_bytes.decode("utf-8", errors="ignore")
        for lineno, line in enumerate(text.splitlines(), 1):
            for retired, canonical in RETIRED_GLOSSARY_TERMS:
                if retired in line:
                    errors.append(
                        f"{rel}:{lineno}: retired product term `{retired}` found; use canonical `#146` glossary term `{canonical}`."
                    )

    return CheckOutcome(
        name="canonical_glossary",
        passed=len(errors) == 0,
        summary=f"Scanned {scanned} web source files for #146 canonical glossary compliance; {len(errors)} violation(s).",
        errors=errors,
        metrics={"web_files_scanned": scanned},
    )


def check_secrets_hygiene_and_redos(
    repo_root: Path = REPO_ROOT,
    budgets: dict[str, Any] | None = None,
    staged_only: bool = False,
) -> CheckOutcome:
    """Scan staged blobs (or tracked+untracked files) for secrets, conflict markers, ReDoS, and banned artifacts."""
    budgets = budgets or load_budgets()
    hygiene_cfg = budgets.get("repo_hygiene", {})
    max_file_bytes = int(hygiene_cfg.get("max_tracked_file_bytes", 5 * 1024 * 1024))
    large_allowlist = set(hygiene_cfg.get("large_file_allowlist", []))

    files = _list_repo_files(repo_root, staged_only=staged_only)
    errors: list[str] = []
    warnings: list[str] = []
    scanned = 0

    for rel in files:
        raw_bytes = _read_repo_file_bytes(repo_root, rel, staged_only=staged_only)
        if raw_bytes is None:
            continue
        scanned += 1
        path_obj = Path(rel)
        lower_rel = rel.lower()
        name = path_obj.name
        suffix = path_obj.suffix.lower()

        if name == ".DS_Store" or name == ".env" or (name.startswith(".env.") and name != ".env.example"):
            errors.append(f"{rel}: forbidden environment/OS metadata file committed to Git.")
        if suffix in FORBIDDEN_KEY_EXTENSIONS:
            errors.append(f"{rel}: forbidden private key/certificate file `{suffix}` must not be committed to Git.")
        if rel.startswith(".pr-evidence/") or rel.startswith("artifacts/pr-evidence/"):
            errors.append(f"{rel}: PR video evidence artifacts must never be committed to Git.")
        if suffix in FORBIDDEN_COMMITTED_MEDIA_EXTENSIONS:
            errors.append(f"{rel}: binary recording artifact `{suffix}` must not be committed to Git.")
        if suffix == ".mp4" and rel not in ALLOWED_MARKETING_MEDIA:
            errors.append(f"{rel}: unexpected .mp4 committed outside preserved marketing assets.")

        if rel.startswith("Textream/"):
            for banned in FORBIDDEN_ASSET_PATTERNS:
                if banned in lower_rel:
                    errors.append(f"{rel}: forbidden copyleft/GPL asset pattern `{banned}` in app tree.")

        size_bytes = len(raw_bytes)
        if size_bytes > max_file_bytes and rel not in large_allowlist:
            errors.append(
                f"{rel}: file size {size_bytes / (1024 * 1024):.2f} MB exceeds guardrail cap "
                f"{max_file_bytes / (1024 * 1024):.2f} MB."
            )

        # Binary-sniff instead of relying on an extension allowlist so .p8/.pem/.npmrc/Makefile/etc. are scanned!
        if not _is_likely_text(raw_bytes):
            continue
        text = raw_bytes.decode("utf-8", errors="ignore")

        # NEVER exempt any file from merge-conflict or real secret scanning!
        if CONFLICT_MARKER_RE.search(text):
            errors.append(f"{rel}: unresolved Git merge conflict marker detected.")

        for secret_name, pat in SECRET_PATTERNS:
            if pat.search(text):
                errors.append(f"{rel}: potential secret/credential leak detected ({secret_name}).")

        # Only exempt ReDoS pattern-definition files from the ReDoS regex scan itself.
        if suffix in CODE_EXTENSIONS_FOR_REDOS and rel not in {
            "tooling/guardrails/static_guardrails.py",
            "tests/test_guardrails.py",
        }:
            for redos_pat in REDOS_PATTERNS:
                m = redos_pat.search(text)
                if m:
                    errors.append(
                        f"{rel}: potentially catastrophic nested-quantifier regex `{m.group(0)}` (ReDoS hazard)."
                    )

    return CheckOutcome(
        name="secrets_hygiene_and_redos",
        passed=len(errors) == 0,
        summary=f"Scanned {scanned} repository files ({'staged blobs' if staged_only else 'tracked+untracked'}); {len(errors)} issue(s).",
        errors=errors,
        warnings=warnings,
        metrics={"files_scanned": scanned, "staged_only": staged_only},
    )


def run_all_static_guardrails(
    repo_root: Path = REPO_ROOT,
    budgets_path: Path = BUDGETS_PATH,
    staged_only: bool = False,
) -> dict[str, Any]:
    budgets = load_budgets(budgets_path)
    outcomes = [
        check_swift_safety_and_concurrency(repo_root=repo_root, budgets=budgets, staged_only=staged_only),
        check_embedded_web_servers(repo_root=repo_root, staged_only=staged_only),
        check_plists_entitlements_and_catalog(repo_root=repo_root, staged_only=staged_only),
        check_github_workflows_security(repo_root=repo_root, staged_only=staged_only),
        check_canonical_glossary(repo_root=repo_root, staged_only=staged_only),
        check_secrets_hygiene_and_redos(repo_root=repo_root, budgets=budgets, staged_only=staged_only),
    ]
    passed = all(o.passed for o in outcomes)
    return {
        "suite": "static_guardrails",
        "passed": passed,
        "checks": [o.to_dict() for o in outcomes],
        "error_count": sum(len(o.errors) for o in outcomes),
        "warning_count": sum(len(o.warnings) for o in outcomes),
    }
