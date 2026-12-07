"""Adversarial Security, Property-Based Fuzzing, Cross-Language Contract Parity,
Persistence/Migration Compatibility & Concurrency Stress Tests.
"""

from __future__ import annotations

import base64
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re
import shutil
import tempfile
import unittest

from scripts import generate_appcast, verify_synthesis_catalog_sync
from tooling.guardrails.e2e_and_perf import DirectorServerLiveHarness
from tooling.guardrails.pbt import forall, gen_adversarial_url_suffix, shrink_string

REPO_ROOT = Path(__file__).resolve().parents[1]
VALID_SIG = base64.b64encode(b"S" * 64).decode("ascii")


class AdversarialSecurityAndFuzzTests(unittest.TestCase):
    def test_appcast_generator_handles_malformed_ports_and_adversarial_urls(self) -> None:
        """Regression for INC-005 + INV-01 property fuzzing across malformed ports, SSRF, and traversal."""
        malformed_ports = [
            "https://github.com:abc/PlaybookMediaLLC/dante-creator-studio/releases/download/v1/a.zip",
            "https://github.com:99999/PlaybookMediaLLC/dante-creator-studio/releases/download/v1/a.zip",
            "https://github.com:-1/PlaybookMediaLLC/dante-creator-studio/releases/download/v1/a.zip",
            "https://creators.usedante.app/appcast.xml",
            "https://169.254.169.254/latest/meta-data/",
            "https://[::1]/PlaybookMediaLLC/dante-creator-studio/a.zip",
        ]
        for url in malformed_ports:
            self.assertFalse(generate_appcast.is_allowed_https_url(url), f"Expected rejection for {url}")
            self.assertFalse(generate_appcast.is_allowed_release_notes_url(url), f"Expected rejection for {url}")

        # Property-based fuzzing over adversarial URL suffixes with shrinking
        def _prop(suffix: str) -> None:
            for hostile in (
                f"http://github.com/PlaybookMediaLLC/dante-creator-studio/{suffix}",
                f"https://evil.example.com/{suffix}",
                f"https://github.com/OtherOrg/repo/{suffix}",
                f"https://user:pass@github.com/PlaybookMediaLLC/dante-creator-studio/{suffix}",
            ):
                self.assertFalse(generate_appcast.is_allowed_https_url(hostile))

        forall(gen_adversarial_url_suffix, _prop, examples=200, seed=4242, shrink=shrink_string)

    def test_cross_language_changelog_scope_filtering_parity(self) -> None:
        """Regression for INC-004 + INV-04: Python and TypeScript changelog scope rules stay in lockstep."""
        ts_src = (REPO_ROOT / "web/src/data/changelog.ts").read_text(encoding="utf-8")
        ts_m = re.search(r"const\s+INTERNAL_SCOPES\s*=\s*new\s+Set\(\[(.*?)\]\)", ts_src, re.DOTALL)
        self.assertIsNotNone(ts_m)
        ts_scopes = set(re.findall(r"['\"]([a-z0-9_-]+)['\"]", ts_m.group(1)))
        self.assertEqual(ts_scopes, set(generate_appcast.INTERNAL_CHANGELOG_SCOPES))

        # Multi-scope internal commits must be rejected in Python generator too
        self.assertFalse(generate_appcast._is_public_mac_entry("**web,tooling:** address PR2 review findings"))
        self.assertFalse(generate_appcast._is_public_mac_entry("**tooling:** match /docs selector"))
        self.assertFalse(generate_appcast._is_public_mac_entry("**ci,docs,guardrails:** update check"))
        self.assertTrue(generate_appcast._is_public_mac_entry("**web,app:** polish download modal and in-app links"))
        self.assertTrue(generate_appcast._is_public_mac_entry("**macos:** improve notch alignment"))

    def test_synthesis_catalog_rejects_commented_revision_and_empty_licenses(self) -> None:
        """Regression for INC-006 + INV-13: comments cannot spoof revision pins and empty licenses fail."""
        with tempfile.TemporaryDirectory() as tmp:
            kit = Path(tmp) / "DanteSynthesisKit"
            shutil.copytree(REPO_ROOT / "Textream/Vendor/DanteSynthesisKit", kit)

            # 1. Comment out the FluidAudio pin in Package.swift -> must fail!
            pkg60 = kit / "Package.swift"
            original_pkg = pkg60.read_text(encoding="utf-8")
            catalog_path = kit / "Sources/DanteSynthesisKit/Resources/SynthesisModelCatalog.json"
            catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
            rev = catalog["fluidAudioFork"]["revision"]
            pkg60.write_text(
                original_pkg.replace(rev, "deadbeef" * 5) + f"\n// {rev}\n",
                encoding="utf-8",
            )
            errs = verify_synthesis_catalog_sync.verify_catalog_sync(kit)
            self.assertTrue(any("in active Swift code" in e for e in errs), f"Expected comment bypass catch, got: {errs}")

            # 2. Restore Package.swift, blank out pack licenses -> must fail!
            pkg60.write_text(original_pkg, encoding="utf-8")
            catalog["packs"][0]["licenses"] = []
            catalog_path.write_text(json.dumps(catalog), encoding="utf-8")
            errs2 = verify_synthesis_catalog_sync.verify_catalog_sync(kit)
            self.assertTrue(any("must declare at least one SPDX license" in e for e in errs2), f"Got: {errs2}")


class PersistenceAndMigrationCompatibilityTests(unittest.TestCase):
    def test_appcast_migrates_historical_textream_feed_while_dropping_corrupt_entries_and_malformed_ports(self) -> None:
        """ADR-007 migration test: historical feeds with mixed valid legacy items + malformed/corrupt entries migrate safely."""
        historical_xml = f"""<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Dante Updates</title>
    <item>
      <title>Version 1.8.0</title>
      <enclosure url="https://github.com/PlaybookMediaLLC/textream/releases/download/v1.8.0/Dante.app.zip"
                 length="15000000"
                 sparkle:version="91"
                 sparkle:shortVersionString="1.8.0"
                 sparkle:edSignature="{VALID_SIG}" />
    </item>
    <item>
      <title>Corrupt Port Entry</title>
      <sparkle:version>90</sparkle:version>
      <sparkle:shortVersionString>1.7.9</sparkle:shortVersionString>
      <enclosure url="https://github.com:99999/PlaybookMediaLLC/textream/releases/download/v1.7.9/bad.zip"
                 length="15000000"
                 sparkle:edSignature="{VALID_SIG}" />
    </item>
    <item>
      <title>Untrusted Host Entry</title>
      <sparkle:version>89</sparkle:version>
      <sparkle:shortVersionString>1.7.8</sparkle:shortVersionString>
      <enclosure url="https://evil.example.com/malicious.zip"
                 length="15000000"
                 sparkle:edSignature="{VALID_SIG}" />
    </item>
  </channel>
</rss>
"""
        migrated = generate_appcast.generate_appcast_xml(
            version="1.20.0",
            build_number="200",
            download_url="https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.20.0/Dante-for-Creators-macOS-universal.app.zip",
            byte_length=19_000_000,
            ed_signature=VALID_SIG,
            previous_appcast_xml=historical_xml,
        )
        items = generate_appcast.validate_appcast_xml(migrated, expected_archive_size=19_000_000)
        # Latest 1.20.0 + preserved legacy 1.8.0; corrupt port & untrusted entries safely stripped without crash!
        self.assertEqual([it["version"] for it in items], ["1.20.0", "1.8.0"])

    def test_validate_appcast_rejects_duplicate_build_numbers_and_oversized_history(self) -> None:
        dup_xml = f"""<?xml version="1.0" encoding="UTF-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <item>
      <sparkle:version>200</sparkle:version>
      <sparkle:shortVersionString>1.20.0</sparkle:shortVersionString>
      <enclosure url="https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.20.0/a.zip" length="100" sparkle:edSignature="{VALID_SIG}" />
    </item>
    <item>
      <sparkle:version>200</sparkle:version>
      <sparkle:shortVersionString>1.19.0</sparkle:shortVersionString>
      <enclosure url="https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.19.0/b.zip" length="100" sparkle:edSignature="{VALID_SIG}" />
    </item>
  </channel>
</rss>
"""
        with self.assertRaisesRegex(ValueError, "duplicate sparkle:version"):
            generate_appcast.validate_appcast_xml(dup_xml)

        # Oversized previous_xml (>256 KiB) is safely ignored instead of OOM parsing
        huge_prev = "<rss><channel>" + ("A" * (300 * 1024)) + "</channel></rss>"
        out = generate_appcast.generate_appcast_xml(
            version="1.20.0",
            build_number="200",
            download_url="https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.20.0/Dante.app.zip",
            byte_length=12345,
            ed_signature=VALID_SIG,
            previous_appcast_xml=huge_prev,
        )
        items = generate_appcast.validate_appcast_xml(out)
        self.assertEqual(len(items), 1)

    def test_validate_appcast_rejects_invalid_and_all_zero_ed25519_signatures(self) -> None:
        all_zero_sig = base64.b64encode(b"\x00" * 64).decode("ascii")
        short_sig = base64.b64encode(b"A" * 32).decode("ascii")
        for bad_sig in ("", "not-base64!!!", all_zero_sig, short_sig):
            bad_xml = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Dante</title>
    <item>
      <title>1.20.0</title>
      <sparkle:version>200</sparkle:version>
      <sparkle:shortVersionString>1.20.0</sparkle:shortVersionString>
      <enclosure url="https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.20.0/a.zip" length="100" sparkle:edSignature="{bad_sig}" />
    </item>
  </channel>
</rss>
"""
            with self.assertRaisesRegex(ValueError, "invalid Ed25519 signature"):
                generate_appcast.validate_appcast_xml(bad_xml)

    def test_concurrent_appcast_generation_is_deterministic_and_thread_safe(self) -> None:
        def _worker(idx: int) -> str:
            return generate_appcast.generate_appcast_xml(
                version=f"1.20.{idx}",
                build_number=str(200 + idx),
                download_url=f"https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.20.{idx}/Dante.app.zip",
                byte_length=18_000_000 + idx,
                ed_signature=VALID_SIG,
            )

        with ThreadPoolExecutor(max_workers=8) as pool:
            outputs = list(pool.map(_worker, range(16)))
        for idx, xml in enumerate(outputs):
            items = generate_appcast.validate_appcast_xml(xml, expected_archive_size=18_000_000 + idx)
            self.assertEqual(items[0]["version"], f"1.20.{idx}")


class DirectorHarnessAuthAndConcurrencyTests(unittest.TestCase):
    def test_director_live_harness_rejects_unauthenticated_commands_and_handles_concurrent_http_gets(self) -> None:
        """INV-05 & INV-06: verify HTTP concurrency, X-Frame-Options, and unauthenticated WS rejection."""
        import socket
        import struct
        import urllib.request

        with DirectorServerLiveHarness(repo_root=REPO_ROOT) as harness:
            def _fetch(_i: int) -> tuple[int, str]:
                with urllib.request.urlopen(f"http://127.0.0.1:{harness.http_port}/", timeout=5) as resp:
                    body = resp.read().decode("utf-8")
                    self.assertIn(harness.auth_token, body)
                    return resp.status, resp.headers.get("X-Frame-Options", "")

            with ThreadPoolExecutor(max_workers=8) as pool:
                results = list(pool.map(_fetch, range(16)))
            self.assertTrue(all(code == 200 and xfo == "DENY" for code, xfo in results))

            # Connect raw WebSocket client and send an unauthenticated setText command directly (UI bypassed)
            with socket.create_connection(("127.0.0.1", harness.ws_port), timeout=5) as sock:
                key = base64.b64encode(b"0123456789abcdef").decode("ascii")
                req = (
                    f"GET / HTTP/1.1\r\nHost: 127.0.0.1:{harness.ws_port}\r\n"
                    f"Upgrade: websocket\r\nConnection: Upgrade\r\n"
                    f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n"
                ).encode("ascii")
                sock.sendall(req)
                resp = sock.recv(4096)
                self.assertIn(b"101 Switching Protocols", resp)

                # Send masked client text frame with bogus token / unauthenticated command
                payload = json.dumps({"type": "setText", "text": "hijacked"}).encode("utf-8")
                mask = b"\x12\x34\x56\x78"
                masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
                frame = struct.pack("!BB", 0x81, 0x80 | len(payload)) + mask + masked
                sock.sendall(frame)
                sock.settimeout(1.0)
                try:
                    sock.recv(1024)
                except OSError:
                    pass

            # Unauthenticated command must NOT be accepted into authenticated command queue
            self.assertFalse(harness.authenticated.is_set())
            self.assertEqual(harness.snapshot_commands(), [])


if __name__ == "__main__":
    unittest.main()
