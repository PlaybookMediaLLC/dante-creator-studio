#!/usr/bin/env python3
"""Deterministic Sparkle 2 appcast.xml generator, validator, and key-config checker.

Zero external dependencies (Python 3.12 stdlib only) so it runs identically on
Linux CI, macOS CI, and local developer machines.
"""

from __future__ import annotations

import argparse
import base64
from datetime import datetime, timezone
from email.utils import format_datetime, parsedate_to_datetime
import html
from pathlib import Path
import plistlib
import posixpath
import re
import sys
from urllib.parse import unquote, urlparse
import xml.etree.ElementTree as ET

SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DC_NS = "http://purl.org/dc/elements/1.1/"
ALLOWED_HARDWARE_REQUIREMENTS = frozenset({"arm64", "x86_64"})
ET.register_namespace("sparkle", SPARKLE_NS)
ET.register_namespace("dc", DC_NS)

GITHUB_REPO_PREFIXES = (
    "/PlaybookMediaLLC/dante-creator-studio/",
    "/PlaybookMediaLLC/textream/",  # Preserve release history from before the repository rename.
)
GITHUB_RELEASE_PREFIXES = (
    "/PlaybookMediaLLC/dante-creator-studio/releases/",
    "/PlaybookMediaLLC/textream/releases/",
)

ALLOWED_ENCLOSURE_HOSTS = frozenset({
    "github.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
    "creators.usedante.app",
})
ALLOWED_RELEASE_NOTES_HOSTS = frozenset({
    "creators.usedante.app",
    "github.com",
})

MAX_APPCAST_BYTES = 256 * 1024
MAX_BULLET_CHARS = 280
MAX_HEADING_CHARS = 64

SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+(?:[-+][A-Za-z0-9.-]+)?$")
BUILD_NUMBER_RE = re.compile(r"^[1-9]\d*$")
MIN_MACOS_RE = re.compile(r"^\d+(?:\.\d+){1,2}$")
DTD_OR_ENTITY_RE = re.compile(r"<!(?:DOCTYPE|ENTITY)\b", re.IGNORECASE)

CHANNEL_TITLE = "Dante for Creators Updates"
CHANNEL_LINK = "https://creators.usedante.app/changelog"
CHANNEL_DESCRIPTION = "Signed automatic updates for Dante for Creators on macOS."


def _reject_dtd_or_entities(xml_text: str) -> None:
    if DTD_OR_ENTITY_RE.search(xml_text):
        raise ValueError("XML input must not contain DOCTYPE or ENTITY declarations")


def is_valid_ed25519_public_key(raw: str | None) -> bool:
    """Return True iff raw is a non-zero Base64-encoded 32-byte Ed25519 public key."""
    if not raw or not raw.strip():
        return False
    try:
        decoded = base64.b64decode(raw.strip(), validate=True)
    except Exception:
        return False
    return len(decoded) == 32 and any(b != 0 for b in decoded)


def is_valid_ed25519_signature(raw: str | None) -> bool:
    """Return True iff raw is a non-zero Base64-encoded 64-byte Ed25519 signature."""
    if not raw or not raw.strip():
        return False
    try:
        decoded = base64.b64decode(raw.strip(), validate=True)
    except Exception:
        return False
    return len(decoded) == 64 and any(b != 0 for b in decoded)


def _has_unsafe_path_traversal(raw_path: str) -> bool:
    lowered = raw_path.lower()
    if (
        "\\" in raw_path
        or "%2e" in lowered
        or "%2f" in lowered
        or "%5c" in lowered
        or "%252e" in lowered
        or "%252f" in lowered
        or "%255c" in lowered
    ):
        return True
    for candidate in (raw_path, unquote(raw_path)):
        if "\\" in candidate:
            return True
        segments = [seg for seg in candidate.split("/") if seg]
        if any(seg in (".", "..") for seg in segments):
            return True
    return False


def is_allowed_https_url(
    raw: str | None,
    *,
    allowed_hosts: frozenset[str] = ALLOWED_ENCLOSURE_HOSTS,
) -> bool:
    if not raw or not raw.strip():
        return False
    trimmed = raw.strip()
    if any(ord(ch) <= 0x20 or ord(ch) == 0x7F for ch in trimmed):
        return False
    try:
        parsed = urlparse(trimmed)
        port = parsed.port
    except ValueError:
        return False
    if parsed.scheme.lower() != "https":
        return False
    if parsed.username or parsed.password:
        return False
    if port not in (None, 443):
        return False
    host = (parsed.hostname or "").lower()
    if host not in allowed_hosts:
        return False
    if _has_unsafe_path_traversal(parsed.path):
        return False
    collapsed_path = re.sub(r"/+", "/", parsed.path or "/")
    normalized_path = posixpath.normpath(collapsed_path)
    if parsed.path.endswith("/") and not normalized_path.endswith("/"):
        normalized_path += "/"
    if host == "github.com" and not normalized_path.startswith(GITHUB_REPO_PREFIXES):
        return False
    if host == "creators.usedante.app":
        decoded_path = posixpath.normpath(re.sub(r"/+", "/", unquote(normalized_path))).rstrip("/").lower()
        if decoded_path == "/appcast.xml":
            return False
    return True


def is_allowed_release_notes_url(raw: str | None) -> bool:
    """Strict allowlist for `<sparkle:releaseNotesLink>` (never permits unscoped githubusercontent)."""
    if not is_allowed_https_url(raw, allowed_hosts=ALLOWED_RELEASE_NOTES_HOSTS):
        return False
    parsed = urlparse(raw.strip())
    host = (parsed.hostname or "").lower()
    normalized_path = posixpath.normpath(parsed.path or "/")
    if host == "creators.usedante.app":
        return normalized_path == "/changelog"
    if host == "github.com":
        return normalized_path.startswith(GITHUB_RELEASE_PREFIXES)
    return False


INTERNAL_CHANGELOG_SCOPES = frozenset({
    "build", "chore", "ci", "deps", "docs", "guardrails", "ios", "release", "sync", "test", "tests", "tooling", "web",
})
UNRELEASED_MAC_CLAIMS_RE = re.compile(r"\b(?:iOS|iPhone|iPad|App Store|iCloud|CloudKit)\b", re.IGNORECASE)
SCOPE_PREFIX_RE = re.compile(r"^\*\*([^*:]+):\*\*")
TRAILING_LINK_REF_RE = re.compile(r"\s*\(\[[^\]]+\]\([^)]*\)\)")
MARKDOWN_LINK_RE = re.compile(r"\[([^\]]+)\]\([^)]*\)")
BOLD_SCOPE_RE = re.compile(r"\*\*([^*]+?):\*\*\s*")
CLOSES_CLAUSE_RE = re.compile(r",?\s+closes\s+#\S+(?:\s+#\S+)*\s*$", re.IGNORECASE)
ANSI_ESCAPE_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
RELEASE_TITLE_HEADING_RE = re.compile(
    r"^#{1,2}\s+\[?\d+\.\d+\.\d+\]?(?:\s*\([^)]*\))?(?:\s+\(\d{4}-\d{2}-\d{2}\))?\s*$"
)
SEMANTIC_RELEASE_NEXT_VERSION_RE = re.compile(
    r"^\[[^\]]+\]\s+\[semantic-release\]\s+›\s+ℹ\s+The next release version is (\d+\.\d+\.\d+)\s*$"
)
SEMANTIC_RELEASE_NOTES_HEADER_RE = re.compile(
    r"^\[[^\]]+\]\s+\[semantic-release\]\s+›\s+ℹ\s+Release note for version (\d+\.\d+\.\d+):\s*$"
)
SEMANTIC_RELEASE_LOG_PREFIX_RE = re.compile(r"^\[[^\]]+\]\s+\[semantic-release\]")
RUNTIME_WARNING_LINE_RE = re.compile(r"^(?:\(node:\d+\)|\(Use `node |npm (?:warn|notice|WARN)\b)")
THEMATIC_BREAK_RE = re.compile(r"^(?:[-*_]\s*){3,}$")

SECTION_PRIORITY = {
    "features": 0,
    "performance improvements": 1,
    "bug fixes": 2,
}


def _strip_xml_illegal_and_bidi(raw: str) -> str:
    text = ANSI_ESCAPE_RE.sub("", raw)
    out: list[str] = []
    for ch in text:
        code = ord(ch)
        if (0x202A <= code <= 0x202E) or (0x2066 <= code <= 0x2069) or code in (0x200E, 0x200F, 0x061C):
            continue
        if (code < 0x20 and code not in (0x09, 0x0A, 0x0D)) or (0x7F <= code <= 0x9F):
            continue
        out.append(ch)
    return "".join(out)


def _clean_changelog_entry(raw: str) -> str:
    text = _strip_xml_illegal_and_bidi(raw)
    text = TRAILING_LINK_REF_RE.sub("", text)
    text = MARKDOWN_LINK_RE.sub(r"\1", text)
    text = BOLD_SCOPE_RE.sub(r"\1: ", text)
    text = CLOSES_CLAUSE_RE.sub("", text)
    cleaned = " ".join(text.split()).strip()
    if len(cleaned) > MAX_BULLET_CHARS:
        return cleaned[: MAX_BULLET_CHARS - 1].rstrip() + "…"
    return cleaned


def _clean_heading_text(raw: str) -> str:
    cleaned = " ".join(_strip_xml_illegal_and_bidi(raw).split()).strip()
    return cleaned[:MAX_HEADING_CHARS]


def _is_public_mac_entry(raw: str) -> bool:
    scope_match = SCOPE_PREFIX_RE.match(raw)
    if scope_match:
        parts = [p.strip().lower() for p in scope_match.group(1).split(",") if p.strip()]
        if parts and all(p in INTERNAL_CHANGELOG_SCOPES for p in parts):
            return False
    return not UNRELEASED_MAC_CLAIMS_RE.search(_clean_changelog_entry(raw))


def _strip_bullet_marker(stripped: str) -> tuple[bool, str]:
    if stripped.startswith("•"):
        return True, stripped[1:].strip()
    if len(stripped) >= 2 and stripped[0] in ("*", "-") and stripped[1].isspace():
        return True, stripped[2:].strip()
    return False, stripped


def extract_next_version_from_semantic_release_log(log_text: str) -> str | None:
    """Extract the planned semantic version emitted by `semantic-release --dry-run`."""
    if not log_text:
        return None
    for line in log_text.splitlines():
        match = SEMANTIC_RELEASE_NEXT_VERSION_RE.match(line.strip())
        if match:
            return match.group(1)
    return None


def extract_release_notes_from_semantic_release_log(
    log_text: str,
    *,
    expected_version: str | None = None,
) -> str | None:
    """Extract the Markdown release notes block emitted by `semantic-release --dry-run`."""
    if not log_text:
        return None
    lines = log_text.splitlines()
    start_idx: int | None = None
    for idx, line in enumerate(lines):
        match = SEMANTIC_RELEASE_NOTES_HEADER_RE.match(line.strip())
        if match:
            if expected_version and match.group(1) != expected_version:
                continue
            start_idx = idx + 1
    if start_idx is None:
        return None

    collected: list[str] = []
    for line in lines[start_idx:]:
        stripped = line.strip()
        if SEMANTIC_RELEASE_LOG_PREFIX_RE.match(stripped):
            break
        if RUNTIME_WARNING_LINE_RE.match(stripped):
            continue
        collected.append(line)
    notes = "\n".join(collected).strip()
    return notes or None


def render_safe_release_notes_html(
    notes: str | None,
    version: str,
    *,
    filter_mac_public: bool = False,
    max_items: int = 16,
) -> str | None:
    """Convert plain/markdown release notes into safe escaped HTML sections & bullets."""
    if not notes or not notes.strip():
        return None

    sections_order: list[str | None] = []
    sections_map: dict[str | None, list[str]] = {}
    seen_items: set[str] = set()
    current_section: str | None = None

    for raw_line in notes.splitlines():
        stripped = _strip_xml_illegal_and_bidi(raw_line).strip()
        if not stripped or THEMATIC_BREAK_RE.match(stripped) or RUNTIME_WARNING_LINE_RE.match(stripped):
            continue
        if RELEASE_TITLE_HEADING_RE.match(stripped):
            continue
        if stripped.startswith("### "):
            sec_title = _clean_heading_text(stripped.lstrip("# "))
            if sec_title and "dante for creators" not in sec_title.lower():
                current_section = sec_title
            continue
        if stripped.startswith("#"):
            heading_body = _clean_heading_text(stripped.lstrip("# "))
            if not heading_body or "dante for creators" in heading_body.lower() or heading_body.lower() in {
                version.lower(), f"v{version.lower()}", f"version {version.lower()}"
            }:
                continue
            current_section = heading_body
            continue

        is_bullet, bullet_raw = _strip_bullet_marker(stripped)
        if filter_mac_public and not is_bullet:
            continue
        if not bullet_raw:
            continue
        if filter_mac_public and not _is_public_mac_entry(bullet_raw):
            continue
        cleaned = _clean_changelog_entry(bullet_raw)
        if not cleaned or cleaned in seen_items:
            continue
        seen_items.add(cleaned)

        if current_section not in sections_map:
            sections_order.append(current_section)
            sections_map[current_section] = []
        sections_map[current_section].append(cleaned)

    if not sections_order:
        return None

    # Prioritize user-facing Features & Performance Improvements ahead of Bug Fixes
    # so large releases never starve headline features under `max_items`.
    if filter_mac_public or len(sections_order) > 1:
        ordered_keys = sorted(
            sections_order,
            key=lambda key: (
                SECTION_PRIORITY.get((key or "").lower(), 3) if key is not None else -1,
                sections_order.index(key),
            ),
        )
    else:
        ordered_keys = sections_order

    selected: list[tuple[str | None, list[str]]] = []
    remaining = max_items
    for key in ordered_keys:
        if remaining <= 0:
            break
        items = sections_map[key][:remaining]
        if items:
            selected.append((key, [f"<li>{html.escape(item)}</li>" for item in items]))
            remaining -= len(items)

    if not selected:
        return None

    heading = html.escape(f"Dante for Creators {_clean_heading_text(version)}")
    parts = [f"<h3>{heading}</h3>"]
    for sec_title, items in selected:
        if sec_title:
            parts.append(f"<h4>{html.escape(sec_title)}</h4>")
        parts.append(f"<ul>{''.join(items)}</ul>")
    return "".join(parts)


def build_item_element(
    *,
    version: str,
    build_number: str,
    download_url: str,
    byte_length: int,
    ed_signature: str,
    minimum_system_version: str = "15.0",
    hardware_requirements: str | None = None,
    release_notes_url: str = CHANNEL_LINK,
    release_notes: str | None = None,
    filter_mac_public: bool = False,
    pub_date: datetime | None = None,
) -> ET.Element:
    if not SEMVER_RE.match(version):
        raise ValueError(f"Invalid semantic version: {version!r}")
    if not BUILD_NUMBER_RE.match(build_number):
        raise ValueError(f"Invalid monotonic build number: {build_number!r}")
    if not MIN_MACOS_RE.match(minimum_system_version):
        raise ValueError(f"Invalid minimumSystemVersion: {minimum_system_version!r}")
    normalized_hw: str | None = None
    if hardware_requirements is not None:
        normalized_hw = hardware_requirements.strip()
        if normalized_hw not in ALLOWED_HARDWARE_REQUIREMENTS:
            raise ValueError(
                f"Invalid hardwareRequirements: {hardware_requirements!r} "
                f"(expected one of {sorted(ALLOWED_HARDWARE_REQUIREMENTS)})"
            )
    if not is_allowed_https_url(download_url):
        raise ValueError(f"Enclosure URL is not an allowed HTTPS host: {download_url!r}")
    if not is_allowed_release_notes_url(release_notes_url):
        raise ValueError(f"Release notes URL is not an allowed HTTPS host: {release_notes_url!r}")
    if byte_length <= 0:
        raise ValueError(f"Enclosure length must be > 0, got {byte_length}")
    if not is_valid_ed25519_signature(ed_signature):
        raise ValueError("Invalid Ed25519 signature (expected non-zero Base64-encoded 64-byte signature)")

    timestamp = (pub_date or datetime.now(timezone.utc)).astimezone(timezone.utc)

    item = ET.Element("item")
    ET.SubElement(item, "title").text = f"Version {version}"
    ET.SubElement(item, "pubDate").text = format_datetime(timestamp, usegmt=True)
    ET.SubElement(item, f"{{{SPARKLE_NS}}}version").text = build_number
    ET.SubElement(item, f"{{{SPARKLE_NS}}}shortVersionString").text = version
    ET.SubElement(item, f"{{{SPARKLE_NS}}}minimumSystemVersion").text = minimum_system_version
    if normalized_hw is not None:
        ET.SubElement(item, f"{{{SPARKLE_NS}}}hardwareRequirements").text = normalized_hw
    ET.SubElement(item, f"{{{SPARKLE_NS}}}releaseNotesLink").text = release_notes_url

    notes_html = render_safe_release_notes_html(
        release_notes,
        version,
        filter_mac_public=filter_mac_public,
    )
    if notes_html:
        ET.SubElement(item, "description").text = notes_html

    enclosure = ET.SubElement(item, "enclosure")
    enclosure.set("url", download_url)
    enclosure.set("length", str(byte_length))
    enclosure.set("type", "application/octet-stream")
    enclosure.set(f"{{{SPARKLE_NS}}}edSignature", ed_signature.strip())
    return item


def _parse_optional_pub_date(raw: str | None) -> datetime | None:
    if not raw or not raw.strip():
        return None
    try:
        dt = parsedate_to_datetime(raw.strip())
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=timezone.utc)
        return dt.astimezone(timezone.utc)
    except Exception:
        return None


def _extract_valid_previous_items(
    previous_xml: str,
    *,
    exclude_builds: set[str],
    exclude_versions: set[str],
    limit: int,
) -> list[ET.Element]:
    if limit <= 0 or len(previous_xml.encode("utf-8")) > MAX_APPCAST_BYTES:
        return []
    try:
        _reject_dtd_or_entities(previous_xml)
        root = ET.fromstring(previous_xml)
    except (ET.ParseError, ValueError):
        return []
    channel = root.find("channel")
    if channel is None:
        return []

    kept: list[ET.Element] = []
    seen_builds = set(exclude_builds)
    seen_versions = set(exclude_versions)
    for item in channel.findall("item"):
        enclosure = item.find("enclosure")
        if enclosure is None:
            continue
        url = (enclosure.get("url") or "").strip()
        sig = (enclosure.get(f"{{{SPARKLE_NS}}}edSignature") or "").strip()
        length = (enclosure.get("length") or "").strip()
        build = (item.findtext(f"{{{SPARKLE_NS}}}version") or enclosure.get(f"{{{SPARKLE_NS}}}version") or "").strip()
        short = (item.findtext(f"{{{SPARKLE_NS}}}shortVersionString") or enclosure.get(f"{{{SPARKLE_NS}}}shortVersionString") or "").strip()
        min_macos = (item.findtext(f"{{{SPARKLE_NS}}}minimumSystemVersion") or "15.0").strip()
        raw_hw = (item.findtext(f"{{{SPARKLE_NS}}}hardwareRequirements") or "").strip()
        hw_req: str | None = raw_hw if raw_hw else None
        notes_link = (item.findtext(f"{{{SPARKLE_NS}}}releaseNotesLink") or CHANNEL_LINK).strip()
        if not is_allowed_release_notes_url(notes_link):
            notes_link = CHANNEL_LINK

        if not (
            is_allowed_https_url(url)
            and is_valid_ed25519_signature(sig)
            and length.isdigit()
            and int(length) > 0
            and BUILD_NUMBER_RE.match(build)
            and SEMVER_RE.match(short)
            and MIN_MACOS_RE.match(min_macos)
            and (hw_req is None or hw_req in ALLOWED_HARDWARE_REQUIREMENTS)
        ):
            continue
        if build in seen_builds or short in seen_versions:
            continue

        # Reconstruct cleanly via build_item_element so schema is normalized and
        # any untrusted raw HTML or unknown elements from prior feeds are dropped.
        reconstructed = build_item_element(
            version=short,
            build_number=build,
            download_url=url,
            byte_length=int(length),
            ed_signature=sig,
            minimum_system_version=min_macos,
            hardware_requirements=hw_req,
            release_notes_url=notes_link,
            release_notes=None,
            pub_date=_parse_optional_pub_date(item.findtext("pubDate")),
        )
        seen_builds.add(build)
        seen_versions.add(short)
        kept.append(reconstructed)
        if len(kept) >= limit:
            break
    return kept


def generate_appcast_xml(
    *,
    version: str,
    build_number: str,
    download_url: str,
    byte_length: int,
    ed_signature: str,
    minimum_system_version: str = "15.0",
    hardware_requirements: str | None = None,
    release_notes_url: str = CHANNEL_LINK,
    release_notes: str | None = None,
    filter_mac_public: bool = False,
    previous_appcast_xml: str | None = None,
    max_items: int = 10,
    pub_date: datetime | None = None,
) -> str:
    if max_items < 1:
        raise ValueError("max_items must be >= 1")

    rss = ET.Element("rss", {"version": "2.0"})
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = CHANNEL_TITLE
    ET.SubElement(channel, "link").text = CHANNEL_LINK
    ET.SubElement(channel, "description").text = CHANNEL_DESCRIPTION
    ET.SubElement(channel, "language").text = "en"

    latest_item = build_item_element(
        version=version,
        build_number=build_number,
        download_url=download_url,
        byte_length=byte_length,
        ed_signature=ed_signature,
        minimum_system_version=minimum_system_version,
        hardware_requirements=hardware_requirements,
        release_notes_url=release_notes_url,
        release_notes=release_notes,
        filter_mac_public=filter_mac_public,
        pub_date=pub_date,
    )
    channel.append(latest_item)

    if previous_appcast_xml:
        prior = _extract_valid_previous_items(
            previous_appcast_xml,
            exclude_builds={build_number},
            exclude_versions={version},
            limit=max_items - 1,
        )
        for item in prior:
            channel.append(item)

    ET.indent(rss, space="  ")
    return '<?xml version="1.0" encoding="UTF-8"?>\n' + ET.tostring(rss, encoding="unicode") + "\n"


def validate_appcast_xml(xml_text: str, *, expected_archive_size: int | None = None) -> list[dict[str, str]]:
    """Validate Sparkle appcast XML structure, byte limit, DTD safety, HTTPS allowlist, and Ed25519 signatures."""
    if len(xml_text.encode("utf-8")) > MAX_APPCAST_BYTES:
        raise ValueError(f"Appcast exceeds maximum allowed size ({MAX_APPCAST_BYTES} bytes)")
    _reject_dtd_or_entities(xml_text)
    root = ET.fromstring(xml_text)
    if root.tag != "rss":
        raise ValueError(f"Expected <rss> root element, got <{root.tag}>")
    channel = root.find("channel")
    if channel is None:
        raise ValueError("Missing <channel> element")
    items = channel.findall("item")
    if not items:
        raise ValueError("Appcast contains zero <item> elements")

    parsed_items: list[dict[str, str]] = []
    seen_builds: set[str] = set()
    for index, item in enumerate(items):
        enclosure = item.find("enclosure")
        if enclosure is None:
            raise ValueError(f"Item #{index} missing <enclosure>")
        url = (enclosure.get("url") or "").strip()
        sig = (enclosure.get(f"{{{SPARKLE_NS}}}edSignature") or "").strip()
        length_str = (enclosure.get("length") or "").strip()
        build = (item.findtext(f"{{{SPARKLE_NS}}}version") or "").strip()
        short = (item.findtext(f"{{{SPARKLE_NS}}}shortVersionString") or "").strip()
        notes_link = (item.findtext(f"{{{SPARKLE_NS}}}releaseNotesLink") or "").strip()
        hw_req = (item.findtext(f"{{{SPARKLE_NS}}}hardwareRequirements") or "").strip()
        if hw_req and hw_req not in ALLOWED_HARDWARE_REQUIREMENTS:
            raise ValueError(f"Item #{index} has invalid sparkle:hardwareRequirements: {hw_req!r}")
        if not is_allowed_https_url(url):
            raise ValueError(f"Item #{index} enclosure URL not allowed: {url!r}")
        if notes_link and not is_allowed_release_notes_url(notes_link):
            raise ValueError(f"Item #{index} releaseNotesLink URL not allowed: {notes_link!r}")
        if not is_valid_ed25519_signature(sig):
            raise ValueError(f"Item #{index} has invalid Ed25519 signature")
        if not length_str.isdigit() or int(length_str) <= 0:
            raise ValueError(f"Item #{index} has invalid enclosure length: {length_str!r}")
        if index == 0 and expected_archive_size is not None and int(length_str) != expected_archive_size:
            raise ValueError(
                f"Latest item length ({length_str}) does not match archive size ({expected_archive_size})"
            )
        if not BUILD_NUMBER_RE.match(build):
            raise ValueError(f"Item #{index} has invalid sparkle:version: {build!r}")
        if build in seen_builds:
            raise ValueError(f"Item #{index} has duplicate sparkle:version build number: {build!r}")
        seen_builds.add(build)
        if not SEMVER_RE.match(short):
            raise ValueError(f"Item #{index} has invalid sparkle:shortVersionString: {short!r}")
        parsed_items.append({
            "version": short,
            "build": build,
            "url": url,
            "length": length_str,
        })
    return parsed_items


def check_sparkle_key_config(info_plist_path: Path, private_key_present: bool) -> str:
    """Enforce two-way consistency between Info.plist SUPublicEDKey and CI secret.

    Returns one of: 'enabled', 'unprovisioned'. Raises ValueError on mismatch or malformed key.
    """
    info = plistlib.loads(info_plist_path.read_bytes())
    raw_pub = str(info.get("SUPublicEDKey") or "").strip()
    has_pub = bool(raw_pub)

    if has_pub and not is_valid_ed25519_public_key(raw_pub):
        raise ValueError(
            f"{info_plist_path} SUPublicEDKey is non-empty but is not a valid non-zero Base64 32-byte Ed25519 public key."
        )

    if has_pub and not private_key_present:
        raise ValueError(
            "Info.plist configures SUPublicEDKey, but SPARKLE_ED_PRIVATE_KEY secret is missing. "
            "Configure SPARKLE_ED_PRIVATE_KEY in GitHub Actions secrets (see docs/MACOS_RELEASE_SIGNING.md)."
        )

    if private_key_present and not has_pub:
        raise ValueError(
            "SPARKLE_ED_PRIVATE_KEY secret is set, but Info.plist SUPublicEDKey is empty. "
            "Commit the matching public key into Textream/Info.plist (see docs/MACOS_RELEASE_SIGNING.md)."
        )

    return "enabled" if has_pub else "unprovisioned"


def _cmd_generate(args: argparse.Namespace) -> int:
    archive_path = Path(args.archive_path) if args.archive_path else None
    if archive_path is not None:
        if not archive_path.is_file():
            sys.exit(f"Archive does not exist: {archive_path}")
        byte_length = archive_path.stat().st_size
    elif args.length is not None:
        byte_length = args.length
    else:
        sys.exit("Either --archive-path or --length is required.")

    previous_xml = None
    if args.previous_appcast:
        prev_path = Path(args.previous_appcast)
        if prev_path.is_file():
            previous_xml = prev_path.read_text(encoding="utf-8")

    notes = args.release_notes
    if args.release_notes_file:
        notes_path = Path(args.release_notes_file)
        if notes_path.is_file():
            notes = notes_path.read_text(encoding="utf-8")

    xml_text = generate_appcast_xml(
        version=args.version,
        build_number=args.build_number,
        download_url=args.download_url,
        byte_length=byte_length,
        ed_signature=args.ed_signature,
        minimum_system_version=args.min_macos,
        hardware_requirements=args.hardware_requirements,
        release_notes_url=args.release_notes_url,
        release_notes=notes,
        filter_mac_public=args.filter_mac_changelog,
        previous_appcast_xml=previous_xml,
        max_items=args.max_items,
    )
    validate_appcast_xml(xml_text, expected_archive_size=byte_length)

    output_path = Path(args.output)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(xml_text, encoding="utf-8")
    print(f"Generated and validated Sparkle appcast at {output_path} (v{args.version}, build {args.build_number}).")
    return 0


def _cmd_validate(args: argparse.Namespace) -> int:
    xml_text = Path(args.appcast).read_text(encoding="utf-8")
    expected_size = Path(args.archive_path).stat().st_size if args.archive_path else None
    items = validate_appcast_xml(xml_text, expected_archive_size=expected_size)
    print(f"Valid Sparkle appcast with {len(items)} item(s); latest=v{items[0]['version']} (build {items[0]['build']}).")
    return 0


def _cmd_check_key_config(args: argparse.Namespace) -> int:
    try:
        state = check_sparkle_key_config(Path(args.info_plist), private_key_present=args.private_key_present)
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    print(state)
    return 0


def _cmd_extract_notes(args: argparse.Namespace) -> int:
    log_text = Path(args.dry_run_log).read_text(encoding="utf-8", errors="replace")
    notes = extract_release_notes_from_semantic_release_log(
        log_text,
        expected_version=args.version,
    ) or ""
    output_path = Path(args.output)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(notes + ("\n" if notes else ""), encoding="utf-8")
    print(f"Extracted {len(notes)} bytes of release notes to {output_path}.")
    return 0


def _cmd_extract_version(args: argparse.Namespace) -> int:
    log_text = Path(args.dry_run_log).read_text(encoding="utf-8", errors="replace")
    version = extract_next_version_from_semantic_release_log(log_text)
    if version:
        print(version)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Generate and validate Sparkle 2 appcast.xml feeds.")
    sub = parser.add_subparsers(dest="command", required=True)

    gen = sub.add_parser("generate", help="Generate and validate an appcast.xml file.")
    gen.add_argument("--version", required=True, help="Semantic marketing version (e.g. 1.9.0)")
    gen.add_argument("--build-number", required=True, help="Monotonic integer build number (e.g. 105)")
    gen.add_argument("--download-url", required=True, help="HTTPS GitHub release download URL for the .app.zip")
    gen.add_argument("--ed-signature", required=True, help="Base64 Ed25519 signature produced by Sparkle sign_update -p")
    gen.add_argument("--archive-path", help="Local path to the signed archive to determine exact byte length")
    gen.add_argument("--length", type=int, help="Explicit archive byte length (if --archive-path omitted)")
    gen.add_argument("--min-macos", default="15.0", help="Minimum macOS version (default: 15.0)")
    gen.add_argument(
        "--hardware-requirements",
        default=None,
        choices=sorted(ALLOWED_HARDWARE_REQUIREMENTS),
        help="Optional Sparkle 2 hardwareRequirements architecture gate (e.g. arm64)",
    )
    gen.add_argument("--release-notes-url", default=CHANNEL_LINK, help="URL to full changelog")
    gen.add_argument("--release-notes", help="Inline release notes text")
    gen.add_argument("--release-notes-file", help="Path to a release notes text/markdown file")
    gen.add_argument(
        "--filter-mac-changelog",
        action="store_true",
        help="Exclude internal/CI/web/iOS entries when rendering release notes into <description>",
    )
    gen.add_argument("--previous-appcast", help="Optional existing appcast.xml to preserve prior release history")
    gen.add_argument("--max-items", type=int, default=10, help="Maximum release items to retain (default: 10)")
    gen.add_argument("--output", required=True, help="Destination path for generated appcast.xml")
    gen.set_defaults(func=_cmd_generate)

    val = sub.add_parser("validate", help="Validate an existing appcast.xml file.")
    val.add_argument("appcast", help="Path to appcast.xml")
    val.add_argument("--archive-path", help="Optional archive path to verify latest item byte length")
    val.set_defaults(func=_cmd_validate)

    chk = sub.add_parser("check-key-config", help="Verify two-way consistency between Info.plist SUPublicEDKey and CI secret.")
    chk.add_argument("--info-plist", required=True, help="Path to Direct macOS Info.plist")
    chk.add_argument("--private-key-present", action="store_true", help="Pass when SPARKLE_ED_PRIVATE_KEY secret is non-empty")
    chk.set_defaults(func=_cmd_check_key_config)

    ext = sub.add_parser("extract-notes", help="Extract Markdown release notes from a semantic-release --dry-run log.")
    ext.add_argument("--dry-run-log", required=True, help="Path to semantic-release --dry-run log")
    ext.add_argument("--version", help="Expected semantic version to match against the semantic-release notes header")
    ext.add_argument("--output", required=True, help="Destination path for extracted Markdown notes")
    ext.set_defaults(func=_cmd_extract_notes)

    ext_ver = sub.add_parser("extract-version", help="Extract planned next release version from a semantic-release --dry-run log.")
    ext_ver.add_argument("--dry-run-log", required=True, help="Path to semantic-release --dry-run log")
    ext_ver.set_defaults(func=_cmd_extract_version)

    parsed = parser.parse_args(argv)
    return parsed.func(parsed)


if __name__ == "__main__":
    raise SystemExit(main())
