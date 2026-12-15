#!/usr/bin/env python3
"""Verify macOS and iOS app bundles for license, privacy, Sparkle, entitlement, and universal-binary compliance.

Enforced in:
- Textream/build.sh (universal Developer ID builds before codesign)
- .github/workflows/ci-apple.yml (unsigned PR archive checks on macOS & iOS)
- .github/workflows/release.yml (Mac App Store, Developer ID universal, and iOS App Store releases)
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass, field
import fnmatch
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
from typing import Any


# Case-insensitive filename/directory globs banned from shipping app bundles (GPL/copyleft assets).
FORBIDDEN_RESOURCE_GLOBS: tuple[str, ...] = (
    "*luxtts*",
    "*espeak*",
)

# Entitlements banned unless explicitly allowlisted via --allow-entitlement.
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

REQUIRED_UNIVERSAL_ARCHS: frozenset[str] = frozenset({"arm64", "x86_64"})


@dataclass
class ComplianceResult:
    """Structured result of verifying an app bundle."""

    passed: bool
    bundle_path: str
    platform: str
    app_store: bool
    checks_run: list[str] = field(default_factory=list)
    errors: list[str] = field(default_factory=list)
    warnings: list[str] = field(default_factory=list)

    def to_dict(self) -> dict[str, Any]:
        return {
            "passed": self.passed,
            "bundle_path": self.bundle_path,
            "platform": self.platform,
            "app_store": self.app_store,
            "checks_run": self.checks_run,
            "errors": self.errors,
            "warnings": self.warnings,
        }


def _is_within_bundle(candidate: Path, app_bundle: Path) -> bool:
    """Return True if ``candidate`` resolves inside ``app_bundle`` (prevents symlink escapes)."""
    try:
        candidate.resolve(strict=True).relative_to(app_bundle.resolve(strict=True))
        return True
    except (OSError, ValueError):
        return False


def _is_macho_file(file_bin: str, candidate: Path) -> tuple[bool, str | None]:
    """Inspect ``candidate`` with ``file -b --`` and return ``(is_macho, error_msg)``."""
    proc = subprocess.run(
        [file_bin, "-b", "--", str(candidate)],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return False, proc.stderr.strip() or f"exit {proc.returncode}"
    return ("Mach-O" in proc.stdout), None


def find_forbidden_resources(app_bundle: Path) -> list[str]:
    """Recursively scan ``app_bundle`` for banned copyleft/GPL resource files or directories."""
    violations: list[str] = []
    for root, dirs, files in os.walk(app_bundle):
        rel_root = Path(root).relative_to(app_bundle)
        for entry in sorted(dirs) + sorted(files):
            lower_name = entry.lower()
            if any(fnmatch.fnmatch(lower_name, pattern) for pattern in FORBIDDEN_RESOURCE_GLOBS):
                rel_path = (rel_root / entry).as_posix()
                violations.append(rel_path)
    return violations


def _parse_privacy_reason_arg(spec: str) -> tuple[str, str]:
    category, sep, code = spec.partition(":")
    category = category.strip()
    code = code.strip()
    if not sep or not category or not code:
        raise ValueError(
            f"Invalid --require-privacy-reason value '{spec}'; expected 'CATEGORY:CODE' "
            "(e.g. 'NSPrivacyAccessedAPICategoryDiskSpace:E174.1')."
        )
    return category, code


def verify_privacy_manifest(
    app_bundle: Path,
    platform: str,
    required_reasons: list[tuple[str, str]],
) -> list[str]:
    """Validate bundled PrivacyInfo.xcprivacy contents and required API reason codes."""
    errors: list[str] = []
    if platform == "macos":
        manifest_path = app_bundle / "Contents" / "Resources" / "PrivacyInfo.xcprivacy"
    else:
        manifest_path = app_bundle / "PrivacyInfo.xcprivacy"

    rel_manifest = manifest_path.relative_to(app_bundle).as_posix()
    if not manifest_path.is_file():
        return [f"Missing required privacy manifest: {rel_manifest}"]
    if not _is_within_bundle(manifest_path, app_bundle):
        return [f"Privacy manifest escapes app bundle via symlink: {rel_manifest}"]

    try:
        data = plistlib.loads(manifest_path.read_bytes())
    except Exception as exc:  # noqa: BLE001
        return [f"Invalid plist in {rel_manifest}: {exc}"]

    if not isinstance(data, dict):
        return [f"PrivacyInfo.xcprivacy root must be a dictionary (got {type(data).__name__})."]

    if data.get("NSPrivacyTracking") is not False:
        errors.append(
            f"PrivacyInfo.xcprivacy must declare NSPrivacyTracking = false (got {data.get('NSPrivacyTracking')!r})."
        )

    collected = data.get("NSPrivacyCollectedDataTypes")
    if not isinstance(collected, list) or len(collected) != 0:
        errors.append(
            f"PrivacyInfo.xcprivacy must declare empty NSPrivacyCollectedDataTypes (got {collected!r})."
        )

    tracking_domains = data.get("NSPrivacyTrackingDomains")
    if tracking_domains is not None and (not isinstance(tracking_domains, list) or len(tracking_domains) != 0):
        errors.append(
            f"PrivacyInfo.xcprivacy must declare empty NSPrivacyTrackingDomains (got {tracking_domains!r})."
        )

    declared: dict[str, set[str]] = {}
    api_types = data.get("NSPrivacyAccessedAPITypes")
    if api_types is not None:
        if not isinstance(api_types, list):
            errors.append("PrivacyInfo.xcprivacy NSPrivacyAccessedAPITypes must be an array.")
        else:
            for idx, entry in enumerate(api_types):
                if not isinstance(entry, dict):
                    errors.append(f"PrivacyInfo.xcprivacy NSPrivacyAccessedAPITypes[{idx}] must be a dictionary.")
                    continue
                category = str(entry.get("NSPrivacyAccessedAPIType") or "").strip()
                reasons = entry.get("NSPrivacyAccessedAPITypeReasons")
                if category and isinstance(reasons, list):
                    declared.setdefault(category, set()).update(str(r).strip() for r in reasons if str(r).strip())

    for req_category, req_code in required_reasons:
        if req_code not in declared.get(req_category, set()):
            errors.append(
                f"PrivacyInfo.xcprivacy missing required API reason '{req_category}:{req_code}'."
            )

    return errors


def verify_macos_app_store_sparkle_free(app_bundle: Path) -> tuple[list[str], list[str]]:
    """Verify a Mac App Store bundle excludes Sparkle.framework, SU* plist keys, and Sparkle linkage."""
    errors: list[str] = []
    warnings: list[str] = []

    # 1. Walk the entire app bundle for any embedded Sparkle framework or binary
    for root, dirs, files in os.walk(app_bundle):
        rel_root = Path(root).relative_to(app_bundle)
        for d in sorted(dirs):
            if d.lower() == "sparkle.framework":
                errors.append(f"Mac App Store bundle must not embed Sparkle: '{(rel_root / d).as_posix()}'")
        for fname in sorted(files):
            lower_f = fname.lower()
            if "sparkle" in lower_f and (lower_f.endswith(".dylib") or lower_f == "sparkle"):
                errors.append(f"Mac App Store bundle must not embed Sparkle binary: '{(rel_root / fname).as_posix()}'")

    # 2. Verify Info.plist excludes Sparkle SU* keys
    info_plist = app_bundle / "Contents" / "Info.plist"
    if not info_plist.is_file():
        errors.append("Missing Contents/Info.plist in macOS app bundle.")
    elif not _is_within_bundle(info_plist, app_bundle):
        errors.append("Contents/Info.plist escapes app bundle via symlink.")
    else:
        try:
            info = plistlib.loads(info_plist.read_bytes())
            if not isinstance(info, dict):
                errors.append("Contents/Info.plist root must be a dictionary.")
            else:
                leaked = sorted(k for k in info if str(k).startswith("SU"))
                if leaked:
                    errors.append(
                        f"Mac App Store Contents/Info.plist must not contain Sparkle SU* keys: {', '.join(leaked)}"
                    )
        except Exception as exc:  # noqa: BLE001
            errors.append(f"Invalid plist in Contents/Info.plist: {exc}")

    # 3. Verify Contents/MacOS exists and inspect Mach-O binaries for Sparkle load commands
    macos_dir = app_bundle / "Contents" / "MacOS"
    if not macos_dir.is_dir():
        errors.append("Missing Contents/MacOS directory in macOS app bundle.")
        return errors, warnings

    macos_binaries = [p for p in sorted(macos_dir.iterdir()) if p.is_file() and not p.is_symlink()]
    if not macos_binaries:
        errors.append("No executable binaries found in Contents/MacOS.")
        return errors, warnings

    otool = shutil.which("otool")
    if not otool:
        if sys.platform == "darwin":
            errors.append("otool not found on macOS host; cannot verify Mach-O binaries are Sparkle-free.")
        else:
            warnings.append("otool not available on this non-macOS host; skipped Mach-O Sparkle link check.")
        return errors, warnings

    file_bin = shutil.which("file")
    candidates: list[Path] = []
    if file_bin:
        for root, _dirs, files in os.walk(app_bundle):
            for fname in sorted(files):
                candidate = Path(root) / fname
                if candidate.is_symlink() or not candidate.is_file():
                    continue
                is_macho, err = _is_macho_file(file_bin, candidate)
                if err:
                    errors.append(f"file inspection failed for '{candidate.relative_to(app_bundle).as_posix()}': {err}")
                elif is_macho:
                    candidates.append(candidate)
    else:
        candidates = macos_binaries

    macos_inspected = 0
    for binary in candidates:
        rel = binary.relative_to(app_bundle).as_posix()
        if binary.parent == macos_dir:
            macos_inspected += 1
        proc = subprocess.run(
            [otool, "-L", str(binary)],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            errors.append(f"otool -L failed on '{rel}': {proc.stderr.strip()}")
        elif "sparkle" in proc.stdout.lower():
            errors.append(f"Mac App Store binary '{rel}' must not link Sparkle.")

    if macos_inspected == 0:
        errors.append("No Mach-O executable binaries found inside Contents/MacOS for Sparkle link check.")

    return errors, warnings


def verify_entitlements(
    entitlements_path: Path,
    *,
    platform: str,
    app_store: bool,
    allow_entitlements: set[str],
) -> list[str]:
    """Validate entitlements plist against banned capabilities and Mac App Store sandbox requirement."""
    errors: list[str] = []
    if not entitlements_path.is_file():
        return [f"Entitlements file not found: {entitlements_path}"]

    try:
        data = plistlib.loads(entitlements_path.read_bytes())
    except Exception as exc:  # noqa: BLE001
        return [f"Invalid entitlements plist '{entitlements_path}': {exc}"]

    if not isinstance(data, dict):
        return [f"Entitlements plist root must be a dictionary (got {type(data).__name__})."]

    for key in FORBIDDEN_ENTITLEMENTS:
        if key in allow_entitlements:
            continue
        if key in data:
            val = data[key]
            enabled = val is True or (not isinstance(val, bool) and bool(val))
            if enabled:
                errors.append(f"Forbidden entitlement enabled in {entitlements_path.name}: '{key}'")

    if app_store and platform == "macos":
        if data.get("com.apple.security.app-sandbox") is not True:
            errors.append(
                f"Mac App Store entitlements '{entitlements_path.name}' must enable 'com.apple.security.app-sandbox'."
            )

    return errors


def verify_macho_archs(
    app_bundle: Path,
    required_archs: frozenset[str] = REQUIRED_UNIVERSAL_ARCHS,
) -> list[str]:
    """Verify every Mach-O binary inside ``app_bundle`` contains all ``required_archs`` slices."""
    errors: list[str] = []
    file_bin = shutil.which("file")
    lipo_bin = shutil.which("lipo")
    if not file_bin or not lipo_bin:
        return ["Mach-O architecture check requires both 'file' and 'lipo' tools on PATH."]

    is_universal = required_archs == REQUIRED_UNIVERSAL_ARCHS
    macho_checked = 0
    for root, _dirs, files in os.walk(app_bundle):
        for fname in sorted(files):
            candidate = Path(root) / fname
            if candidate.is_symlink() or not candidate.is_file():
                continue
            rel = candidate.relative_to(app_bundle).as_posix()
            is_macho, err = _is_macho_file(file_bin, candidate)
            if err:
                errors.append(f"file inspection failed for '{rel}': {err}")
                continue
            if not is_macho:
                continue

            macho_checked += 1
            lipo_proc = subprocess.run(
                [lipo_bin, "-archs", str(candidate)],
                capture_output=True,
                text=True,
                check=False,
            )
            if lipo_proc.returncode != 0:
                errors.append(f"lipo -archs failed for Mach-O '{rel}': {lipo_proc.stderr.strip()}")
                continue
            archs = set(lipo_proc.stdout.split())
            missing = sorted(required_archs - archs)
            if missing:
                label = "Non-universal Mach-O binary" if is_universal else "Mach-O binary missing required architecture"
                errors.append(
                    f"{label} '{rel}': found [{', '.join(sorted(archs)) or 'none'}], "
                    f"missing [{', '.join(missing)}]."
                )

    if macho_checked == 0:
        errors.append(f"No Mach-O binaries found inside '{app_bundle}'.")

    return errors


def verify_universal_macho(app_bundle: Path) -> list[str]:
    """Verify every Mach-O binary inside ``app_bundle`` contains both arm64 and x86_64 slices."""
    return verify_macho_archs(app_bundle, REQUIRED_UNIVERSAL_ARCHS)


def verify_embedded_codesign_entitlements(
    app_bundle: Path,
    *,
    platform: str,
    app_store: bool,
    allow_entitlements: set[str],
) -> tuple[list[str], list[str]]:
    """On macOS, fail-closed inspect actual embedded signature entitlements via `codesign -d --entitlements :-`."""
    errors: list[str] = []
    warnings: list[str] = []
    if sys.platform != "darwin":
        return errors, warnings
    codesign = shutil.which("codesign")
    if not codesign:
        errors.append("codesign not available on darwin; cannot verify required embedded signature entitlements.")
        return errors, warnings

    proc = subprocess.run(
        [codesign, "-d", "--entitlements", ":-", str(app_bundle)],
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0 or not proc.stdout.strip():
        errors.append(
            "Signed bundle verification requested (--require-signed), but bundle has no readable embedded codesign entitlements blob."
        )
        return errors, warnings

    xml_start = proc.stdout.find(b"<?xml")
    plist_bytes = proc.stdout[xml_start:] if xml_start != -1 else proc.stdout
    try:
        data = plistlib.loads(plist_bytes)
    except Exception as exc:  # noqa: BLE001
        return [f"Failed to parse embedded codesign entitlements plist: {exc}"], warnings
    if not isinstance(data, dict):
        return [f"Embedded codesign entitlements root must be a dictionary (got {type(data).__name__})."], warnings

    for key in FORBIDDEN_ENTITLEMENTS:
        if key in allow_entitlements:
            continue
        if key in data:
            val = data[key]
            enabled = val is True or (not isinstance(val, bool) and bool(val))
            if enabled:
                errors.append(f"Forbidden embedded codesign entitlement enabled on signed bundle: '{key}'")
    if app_store and platform == "macos" and data.get("com.apple.security.app-sandbox") is not True:
        errors.append("Signed Mac App Store bundle must embed 'com.apple.security.app-sandbox = true'.")
    return errors, warnings


def verify_bundle(
    app_bundle: Path,
    *,
    platform: str,
    app_store: bool = False,
    require_universal: bool = False,
    require_archs: set[str] | None = None,
    require_signed: bool = False,
    entitlements_path: Path | None = None,
    required_privacy_reasons: list[tuple[str, str]] | None = None,
    allow_entitlements: set[str] | None = None,
) -> ComplianceResult:
    """Run all requested compliance checks on ``app_bundle``."""
    errors: list[str] = []
    warnings: list[str] = []
    checks_run: list[str] = []

    if not app_bundle.is_dir():
        return ComplianceResult(
            passed=False,
            bundle_path=str(app_bundle),
            platform=platform,
            app_store=app_store,
            checks_run=checks_run,
            errors=[f"App bundle directory not found: {app_bundle}"],
        )

    # 1. Banned GPL/copyleft resources
    checks_run.append("forbidden_resources")
    for bad_rel in find_forbidden_resources(app_bundle):
        errors.append(f"Forbidden copyleft/GPL resource found in bundle: '{bad_rel}'")

    # 2. PrivacyInfo.xcprivacy
    checks_run.append("privacy_manifest")
    errors.extend(verify_privacy_manifest(app_bundle, platform, required_privacy_reasons or []))

    # 3. Mac App Store Sparkle exclusion
    if app_store and platform == "macos":
        checks_run.append("macos_app_store_sparkle_free")
        s_errs, s_warns = verify_macos_app_store_sparkle_free(app_bundle)
        errors.extend(s_errs)
        warnings.extend(s_warns)

    # 4. Entitlements validation (source plist + fail-closed embedded signature audit when --require-signed)
    if entitlements_path is not None:
        checks_run.append("entitlements")
        errors.extend(
            verify_entitlements(
                entitlements_path,
                platform=platform,
                app_store=app_store,
                allow_entitlements=allow_entitlements or set(),
            )
        )
    if require_signed and sys.platform == "darwin":
        checks_run.append("embedded_codesign_entitlements")
        e_errs, e_warns = verify_embedded_codesign_entitlements(
            app_bundle,
            platform=platform,
            app_store=app_store,
            allow_entitlements=allow_entitlements or set(),
        )
        errors.extend(e_errs)
        warnings.extend(e_warns)

    # 5. Mach-O architecture verification (universal arm64 + x86_64 or explicit --require-arch)
    target_archs: set[str] = set(require_archs or ())
    if require_universal:
        target_archs.update(REQUIRED_UNIVERSAL_ARCHS)
    if target_archs:
        check_name = "universal_macho" if target_archs == set(REQUIRED_UNIVERSAL_ARCHS) else "macho_archs"
        checks_run.append(check_name)
        errors.extend(verify_macho_archs(app_bundle, frozenset(target_archs)))

    return ComplianceResult(
        passed=len(errors) == 0,
        bundle_path=str(app_bundle),
        platform=platform,
        app_store=app_store,
        checks_run=checks_run,
        errors=errors,
        warnings=warnings,
    )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Verify macOS/iOS app bundle license, privacy, Sparkle, entitlement, and universal-binary compliance."
    )
    parser.add_argument("--app-bundle", required=True, help="Path to .app bundle to verify")
    parser.add_argument("--platform", required=True, choices=["macos", "ios"], help="Target bundle platform layout")
    parser.add_argument("--app-store", action="store_true", help="Enforce App Store distribution gates")
    parser.add_argument(
        "--require-universal",
        action="store_true",
        help="Verify every Mach-O binary inside the bundle contains both arm64 and x86_64 slices",
    )
    parser.add_argument(
        "--require-arch",
        action="append",
        default=[],
        help="Verify every Mach-O binary inside the bundle contains the given architecture slice (e.g. arm64; repeatable)",
    )
    parser.add_argument(
        "--require-signed",
        action="store_true",
        help="On macOS, fail closed if embedded codesign entitlements are missing, invalid, or unsafe",
    )
    parser.add_argument("--entitlements", default=None, help="Optional path to entitlements plist to audit")
    parser.add_argument(
        "--require-privacy-reason",
        action="append",
        default=[],
        help="Require PrivacyInfo.xcprivacy entry in CATEGORY:CODE format (repeatable)",
    )
    parser.add_argument(
        "--allow-entitlement",
        action="append",
        default=[],
        help="Explicitly allow a normally banned entitlement key (repeatable)",
    )
    parser.add_argument("--json", action="store_true", help="Print structured JSON output")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    try:
        required_reasons = [_parse_privacy_reason_arg(item) for item in args.require_privacy_reason]
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    required_archs: set[str] = set()
    for raw_arch in args.require_arch:
        clean_arch = raw_arch.strip()
        if not clean_arch:
            print("ERROR: --require-arch value must be a non-empty architecture name (e.g. arm64).", file=sys.stderr)
            return 2
        required_archs.add(clean_arch)

    result = verify_bundle(
        Path(args.app_bundle).resolve(),
        platform=args.platform,
        app_store=args.app_store,
        require_universal=args.require_universal,
        require_archs=required_archs,
        require_signed=args.require_signed,
        entitlements_path=Path(args.entitlements).resolve() if args.entitlements else None,
        required_privacy_reasons=required_reasons,
        allow_entitlements=set(args.allow_entitlement),
    )

    if args.json:
        print(json.dumps(result.to_dict(), indent=2))
    else:
        for warning in result.warnings:
            print(f"WARNING: {warning}", file=sys.stderr)
        if result.passed:
            print(
                f"Bundle compliance PASSED ({result.platform}, app_store={result.app_store}, "
                f"checks={', '.join(result.checks_run)}): {result.bundle_path}"
            )
        else:
            print(f"Bundle compliance FAILED ({result.platform}): {result.bundle_path}", file=sys.stderr)
            for err in result.errors:
                print(f"  - {err}", file=sys.stderr)

    return 0 if result.passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
