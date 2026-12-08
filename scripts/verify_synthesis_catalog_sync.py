#!/usr/bin/env python3
"""Verify lockstep alignment between DanteSynthesisKit's SynthesisModelCatalog.json,
Package.swift / Package@swift-6.2.swift, and GPL-3.0 LuxTtsG2pResources exclusion."""

from __future__ import annotations

import json
import pathlib
import re
import sys


REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
KIT_ROOT = REPO_ROOT / "Textream" / "Vendor" / "DanteSynthesisKit"
CATALOG_PATH = KIT_ROOT / "Sources" / "DanteSynthesisKit" / "Resources" / "SynthesisModelCatalog.json"
LICENSE_PATH = KIT_ROOT / "Sources" / "DanteSynthesisKit" / "Resources" / "FluidAudio-Licenses.txt"
PKG_60 = KIT_ROOT / "Package.swift"
PKG_62 = KIT_ROOT / "Package@swift-6.2.swift"

ALLOWED_ENGLISH_VOICE_PREFIXES = ("af_", "am_", "bf_", "bm_")


def _strip_swift_comments(text: str) -> str:
    """Strip Swift // and nested /* ... */ comments while preserving string literals (including https:// URLs)."""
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
                out.append(open_delim)
                i = j + (3 if is_multiline else 1)
                escape_prefix = "\\" + ("#" * hash_count)
                while i < n:
                    if text[i : i + len(escape_prefix)] == escape_prefix and i + len(escape_prefix) < n:
                        out.append(text[i : i + len(escape_prefix) + 1])
                        i += len(escape_prefix) + 1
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


def verify_catalog_sync(kit_root: pathlib.Path = KIT_ROOT) -> list[str]:
    errors: list[str] = []
    catalog_path = kit_root / "Sources" / "DanteSynthesisKit" / "Resources" / "SynthesisModelCatalog.json"
    license_path = kit_root / "Sources" / "DanteSynthesisKit" / "Resources" / "FluidAudio-Licenses.txt"
    pkg_60 = kit_root / "Package.swift"
    pkg_62 = kit_root / "Package@swift-6.2.swift"

    for p in (catalog_path, license_path, pkg_60, pkg_62):
        if not p.is_file():
            errors.append(f"Missing required synthesis manifest file: {p}")
    if errors:
        return errors

    catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
    fork_meta = catalog.get("fluidAudioFork", {})
    expected_rev = fork_meta.get("revision", "")
    expected_repo = fork_meta.get("repository", "")

    if not re.fullmatch(r"[0-9a-f]{40}", expected_rev):
        errors.append(f"fluidAudioFork.revision must be a 40-char git SHA, got {expected_rev!r}")

    if not isinstance(expected_repo, str) or not expected_repo.strip():
        errors.append("fluidAudioFork.repository must be a non-empty URL")

    if "LuxTtsG2pResources" not in fork_meta.get("excludedCopyleftTargets", []):
        errors.append("fluidAudioFork.excludedCopyleftTargets must document LuxTtsG2pResources exclusion")

    for pkg_path in (pkg_60, pkg_62):
        text = pkg_path.read_text(encoding="utf-8")
        code_only = _strip_swift_comments(text)
        if expected_rev not in code_only:
            errors.append(f"{pkg_path.name} does not pin expected FluidAudio revision {expected_rev} in active Swift code")
        if expected_repo and expected_repo not in code_only:
            errors.append(f"{pkg_path.name} does not reference expected FluidAudio repo {expected_repo} in active Swift code")
        if "LuxTtsG2pResources" in code_only:
            errors.append(f"{pkg_path.name} unexpectedly references LuxTtsG2pResources in active Swift code")

    pins = catalog.get("kokoroAneV3Pins", {})
    for key in ("revision", "baseRevision", "vocoderFloat32Revision"):
        val = pins.get(key, "")
        if not re.fullmatch(r"[0-9a-f]{40}", val):
            errors.append(f"kokoroAneV3Pins.{key} must be an immutable 40-char HF commit SHA, got {val!r}")
    for key in ("englishManifestSHA256", "englishVocabSHA256"):
        val = pins.get(key, "")
        if not re.fullmatch(r"[0-9a-f]{64}", val):
            errors.append(f"kokoroAneV3Pins.{key} must be a 64-char SHA-256 hex digest, got {val!r}")

    voices = catalog.get("englishVoices", [])
    if len(voices) != 28:
        errors.append(f"Expected 28 curated English Kokoro stock voices, found {len(voices)}")
    seen_voice_ids: set[str] = set()
    for v in voices:
        vid = v.get("id", "")
        if not vid.startswith(ALLOWED_ENGLISH_VOICE_PREFIXES):
            errors.append(f"Voice {vid!r} violates allowed English Kokoro prefix allowlist")
        if vid in seen_voice_ids:
            errors.append(f"Duplicate voice ID in catalog: {vid!r}")
        seen_voice_ids.add(vid)

    # Check license file cleanliness
    license_text = license_path.read_text(encoding="utf-8")
    for required_term in ("FluidAudio", "Kokoro-82M", "Apache License, Version 2.0", "FastClusterWrapper"):
        if required_term not in license_text:
            errors.append(f"FluidAudio-Licenses.txt missing required attribution: {required_term}")

    # Ensure every pack declares non-empty permissive licenses with zero GPL / eSpeak / LuxTTS copyleft
    for pack in catalog.get("packs", []):
        licenses = pack.get("licenses", [])
        if not isinstance(licenses, list) or not licenses:
            errors.append(f"Pack {pack.get('id')!r} must declare at least one SPDX license")
            continue
        for lic in licenses:
            if not isinstance(lic, dict):
                errors.append(f"Pack {pack.get('id')!r} has non-object license entry")
                continue
            spdx = str(lic.get("spdx", "")).upper()
            if not spdx:
                errors.append(f"Pack {pack.get('id')!r} has empty SPDX license entry")
            if "GPL" in spdx:
                errors.append(f"Forbidden copyleft license {spdx!r} in pack {pack.get('id')!r}")

    return errors


def main() -> int:
    errors = verify_catalog_sync()
    if errors:
        print("Synthesis catalog sync verification FAILED:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1
    print("Synthesis catalog lockstep verification PASSED (28 voices, immutable HF pins, zero GPL).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
