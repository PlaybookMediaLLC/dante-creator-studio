"""Unit tests for Sparkle 2 appcast.xml generation, validation, and key checks."""

import base64
from datetime import datetime, timezone
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import generate_appcast as appcast  # noqa: E402

VALID_SIG = base64.b64encode(b"\x42" * 64).decode("ascii")
VALID_SIG_OLD = base64.b64encode(b"\x11" * 64).decode("ascii")
VALID_PUBKEY = base64.b64encode(b"\xAA" * 32).decode("ascii")
DOWNLOAD_URL = "https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.9.0/Dante-for-Creators-macOS-universal.app.zip"
OLD_DOWNLOAD_URL = "https://github.com/PlaybookMediaLLC/textream/releases/download/v1.8.0/Dante-for-Creators-macOS-universal.app.zip"


class AppcastGeneratorTests(unittest.TestCase):
    def test_generate_and_validate_appcast_with_previous_history(self):
        prev_xml = appcast.generate_appcast_xml(
            version="1.8.0",
            build_number="91",
            download_url=OLD_DOWNLOAD_URL,
            byte_length=15_000_000,
            ed_signature=VALID_SIG_OLD,
            pub_date=datetime(2026, 11, 20, 12, 0, 0, tzinfo=timezone.utc),
        )
        new_xml = appcast.generate_appcast_xml(
            version="1.9.0",
            build_number="105",
            download_url=DOWNLOAD_URL,
            byte_length=16_500_000,
            ed_signature=VALID_SIG,
            release_notes="- Automatic background updates via Sparkle 2\n- <script>alert(1)</script> escaped safely",
            previous_appcast_xml=prev_xml,
            pub_date=datetime(2026, 11, 28, 16, 0, 0, tzinfo=timezone.utc),
        )

        items = appcast.validate_appcast_xml(new_xml, expected_archive_size=16_500_000)
        self.assertEqual(len(items), 2)
        self.assertEqual(items[0]["version"], "1.9.0")
        self.assertEqual(items[0]["build"], "105")
        self.assertEqual(items[1]["version"], "1.8.0")
        self.assertEqual(items[1]["build"], "91")
        self.assertEqual([item["url"] for item in items], [DOWNLOAD_URL, OLD_DOWNLOAD_URL])

        # Verify XSS payload was HTML-escaped inside <description>
        root = ET.fromstring(new_xml)
        desc = root.find("./channel/item/description").text or ""
        self.assertNotIn("<script>", desc)
        self.assertIn("&lt;script&gt;alert(1)&lt;/script&gt;", desc)

    def test_preserves_history_and_release_notes_from_renamed_repository(self):
        notes_url = "https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/tag/v1.8.0"
        previous_url = OLD_DOWNLOAD_URL.replace("/textream/", "/dante-creator-studio/")
        previous_xml = appcast.generate_appcast_xml(
            version="1.8.0",
            build_number="91",
            download_url=previous_url,
            byte_length=5000,
            ed_signature=VALID_SIG_OLD,
            release_notes_url=notes_url,
        )
        xml_text = appcast.generate_appcast_xml(
            version="1.9.0",
            build_number="105",
            download_url=DOWNLOAD_URL,
            byte_length=6000,
            ed_signature=VALID_SIG,
            previous_appcast_xml=previous_xml,
        )
        items = appcast.validate_appcast_xml(xml_text, expected_archive_size=6000)
        self.assertEqual([item["url"] for item in items], [DOWNLOAD_URL, previous_url])
        prior_item = ET.fromstring(xml_text).findall("./channel/item")[1]
        self.assertEqual(prior_item.findtext(f"{{{appcast.SPARKLE_NS}}}releaseNotesLink"), notes_url)

    def test_repository_rename_keeps_url_restrictions(self):
        for url in (
            DOWNLOAD_URL.replace("https://", "http://"),
            DOWNLOAD_URL.replace("github.com/", "github.com.evil.example/"),
            DOWNLOAD_URL.replace("github.com/", "user:pass@github.com/"),
            DOWNLOAD_URL.replace("github.com/", "github.com:8443/"),
            DOWNLOAD_URL.replace("/PlaybookMediaLLC/", "/OtherOrg/"),
            DOWNLOAD_URL.replace("/dante-creator-studio/", "/another-repo/"),
            DOWNLOAD_URL.replace("/dante-creator-studio/", "/dante-creator-studio-evil/"),
            OLD_DOWNLOAD_URL.replace("/textream/", "/textream-evil/"),
        ):
            with self.subTest(url=url):
                self.assertFalse(appcast.is_allowed_https_url(url))

    def test_deduplicates_matching_version_and_drops_untrusted_prior_items(self):
        poisoned_prev = f"""<?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:sparkle="{appcast.SPARKLE_NS}">
          <channel>
            <item>
              <sparkle:version>105</sparkle:version>
              <sparkle:shortVersionString>1.9.0</sparkle:shortVersionString>
              <enclosure url="{DOWNLOAD_URL}" length="100" type="application/octet-stream" sparkle:edSignature="{VALID_SIG}" />
            </item>
            <item>
              <sparkle:version>80</sparkle:version>
              <sparkle:shortVersionString>1.7.0</sparkle:shortVersionString>
              <enclosure url="https://evil.example.com/dante.zip" length="100" type="application/octet-stream" sparkle:edSignature="{VALID_SIG_OLD}" />
            </item>
          </channel>
        </rss>
        """
        xml_text = appcast.generate_appcast_xml(
            version="1.9.0",
            build_number="105",
            download_url=DOWNLOAD_URL,
            byte_length=12345,
            ed_signature=VALID_SIG,
            previous_appcast_xml=poisoned_prev,
        )
        items = appcast.validate_appcast_xml(xml_text, expected_archive_size=12345)
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["version"], "1.9.0")

    def test_rejects_bad_urls_signatures_and_versions(self):
        with self.assertRaises(ValueError):
            appcast.generate_appcast_xml(
                version="1.9.0",
                build_number="105",
                download_url="http://github.com/PlaybookMediaLLC/textream/releases/download/v1.9.0/app.zip",
                byte_length=100,
                ed_signature=VALID_SIG,
            )
        with self.assertRaises(ValueError):
            appcast.generate_appcast_xml(
                version="1.9.0",
                build_number="105",
                download_url="https://evil.example.com/app.zip",
                byte_length=100,
                ed_signature=VALID_SIG,
            )
        with self.assertRaises(ValueError):
            appcast.generate_appcast_xml(
                version="1.9.0",
                build_number="105",
                download_url=DOWNLOAD_URL,
                byte_length=100,
                ed_signature=base64.b64encode(b"short").decode("ascii"),
            )
        with self.assertRaises(ValueError):
            appcast.generate_appcast_xml(
                version="not-semver",
                build_number="105",
                download_url=DOWNLOAD_URL,
                byte_length=100,
                ed_signature=VALID_SIG,
            )

    def test_two_way_sparkle_key_consistency_check(self):
        with tempfile.TemporaryDirectory() as tmp:
            plist_path = Path(tmp) / "Info.plist"

            # Neither configured -> unprovisioned
            plist_path.write_bytes(plistlib.dumps({"SUPublicEDKey": ""}))
            self.assertEqual(appcast.check_sparkle_key_config(plist_path, private_key_present=False), "unprovisioned")

            # Both configured -> enabled
            plist_path.write_bytes(plistlib.dumps({"SUPublicEDKey": VALID_PUBKEY}))
            self.assertEqual(appcast.check_sparkle_key_config(plist_path, private_key_present=True), "enabled")

            # Mismatch: public key present without CI secret -> error
            with self.assertRaises(ValueError):
                appcast.check_sparkle_key_config(plist_path, private_key_present=False)

            # Mismatch: CI secret present without public key -> error
            plist_path.write_bytes(plistlib.dumps({"SUPublicEDKey": ""}))
            with self.assertRaises(ValueError):
                appcast.check_sparkle_key_config(plist_path, private_key_present=True)

            # Malformed public key -> error
            plist_path.write_bytes(plistlib.dumps({"SUPublicEDKey": "invalid-key"}))
            with self.assertRaises(ValueError):
                appcast.check_sparkle_key_config(plist_path, private_key_present=True)

    def test_cli_end_to_end_generate_and_validate(self):
        with tempfile.TemporaryDirectory() as tmp:
            archive = Path(tmp) / "Dante.app.zip"
            archive.write_bytes(b"PK\x03\x04" + b"x" * 2048)
            output = Path(tmp) / "appcast.xml"

            res = subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "scripts/generate_appcast.py"),
                    "generate",
                    "--version", "1.9.0",
                    "--build-number", "105",
                    "--download-url", DOWNLOAD_URL,
                    "--archive-path", str(archive),
                    "--ed-signature", VALID_SIG,
                    "--output", str(output),
                ],
                text=True,
                capture_output=True,
                check=True,
            )
            self.assertIn("v1.9.0", res.stdout)

            val = subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "scripts/generate_appcast.py"),
                    "validate",
                    str(output),
                    "--archive-path", str(archive),
                ],
                text=True,
                capture_output=True,
                check=True,
            )
            self.assertIn("Valid Sparkle appcast", val.stdout)

    def test_repository_plists_respect_app_store_isolation(self):
        direct_info = plistlib.loads((ROOT / "Textream/Info.plist").read_bytes())
        appstore_info = plistlib.loads((ROOT / "Textream/Info-AppStore.plist").read_bytes())

        self.assertEqual(direct_info.get("SUFeedURL"), "https://creators.usedante.app/appcast.xml")
        self.assertIs(direct_info.get("SUAutomaticallyUpdate"), True)
        self.assertIs(direct_info.get("SUEnableAutomaticChecks"), True)
        self.assertEqual(direct_info.get("SUScheduledCheckInterval"), 3600)
        self.assertIs(direct_info.get("SUEnableSystemProfiling"), False)

        leaked = [k for k in appstore_info if k.startswith("SU")]
        self.assertEqual(leaked, [], f"Mac App Store Info-AppStore.plist must not contain Sparkle keys: {leaked}")

    def test_rejects_dtd_entities_all_zero_keys_and_unscoped_github_urls(self):
        xxe_xml = f"""<?xml version="1.0"?>
        <!DOCTYPE lolz [<!ENTITY lol "lol">]>
        <rss version="2.0" xmlns:sparkle="{appcast.SPARKLE_NS}">
          <channel><item>
            <sparkle:version>105</sparkle:version>
            <sparkle:shortVersionString>1.9.0</sparkle:shortVersionString>
            <enclosure url="{DOWNLOAD_URL}" length="100" type="application/octet-stream" sparkle:edSignature="{VALID_SIG}" />
          </item></channel>
        </rss>
        """
        with self.assertRaises(ValueError):
            appcast.validate_appcast_xml(xxe_xml)

        # Previous appcast with DTD is safely ignored (not parsed)
        clean_xml = appcast.generate_appcast_xml(
            version="1.9.0",
            build_number="105",
            download_url=DOWNLOAD_URL,
            byte_length=100,
            ed_signature=VALID_SIG,
            previous_appcast_xml=xxe_xml,
        )
        self.assertEqual(len(appcast.validate_appcast_xml(clean_xml)), 1)

        # All-zero 32-byte key / 64-byte sig rejected
        self.assertFalse(appcast.is_valid_ed25519_public_key(base64.b64encode(b"\x00" * 32).decode("ascii")))
        self.assertFalse(appcast.is_valid_ed25519_signature(base64.b64encode(b"\x00" * 64).decode("ascii")))

        # Wrong GitHub repo, non-443 port, and userinfo rejected
        self.assertFalse(appcast.is_allowed_https_url("https://github.com/OtherOrg/evil/releases/download/v1/a.zip"))
        self.assertFalse(appcast.is_allowed_https_url("https://user:pass@github.com/PlaybookMediaLLC/textream/releases/download/v1/a.zip"))
        self.assertFalse(appcast.is_allowed_https_url("https://github.com:8443/PlaybookMediaLLC/textream/releases/download/v1/a.zip"))

    def test_reconstructs_legacy_attribute_prior_items_and_strips_raw_html(self):
        legacy_prev = f"""<?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:sparkle="{appcast.SPARKLE_NS}">
          <channel>
            <item>
              <title>Old</title>
              <description><![CDATA[<script>alert(1)</script>]]></description>
              <sparkle:releaseNotesLink>javascript:alert(1)</sparkle:releaseNotesLink>
              <enclosure url="{OLD_DOWNLOAD_URL}" length="5000" type="application/octet-stream" sparkle:version="91" sparkle:shortVersionString="1.8.0" sparkle:edSignature="{VALID_SIG_OLD}" />
            </item>
          </channel>
        </rss>
        """
        xml_text = appcast.generate_appcast_xml(
            version="1.9.0",
            build_number="105",
            download_url=DOWNLOAD_URL,
            byte_length=6000,
            ed_signature=VALID_SIG,
            previous_appcast_xml=legacy_prev,
        )
        items = appcast.validate_appcast_xml(xml_text, expected_archive_size=6000)
        self.assertEqual(len(items), 2)
        self.assertEqual(items[1]["version"], "1.8.0")
        self.assertEqual(items[1]["build"], "91")
        self.assertNotIn("<script>", xml_text)
        self.assertNotIn("javascript:", xml_text)

    def test_set_macos_marketing_version_updates_both_mac_targets_only(self):
        import shutil
        with tempfile.TemporaryDirectory() as tmp:
            pbx_copy = Path(tmp) / "project.pbxproj"
            shutil.copyfile(ROOT / "Textream/Textream.xcodeproj/project.pbxproj", pbx_copy)

            res = subprocess.run(
                [
                    "ruby",
                    str(ROOT / ".github/set-macos-marketing-version.rb"),
                    "1.9.0",
                    str(pbx_copy),
                    "--build-number",
                    "142",
                ],
                text=True,
                capture_output=True,
                check=True,
            )
            self.assertIn("Textream, TextreamAppStore", res.stdout)
            text = pbx_copy.read_text(encoding="utf-8")
            self.assertEqual(text.count("MARKETING_VERSION = 1.9.0;"), 6)
            self.assertEqual(text.count("CURRENT_PROJECT_VERSION = 142;"), 6)
            # iOS target remains untouched at 1.0.0
            self.assertGreaterEqual(text.count("MARKETING_VERSION = 1.0.0;"), 3)

            # Build number 0 must be rejected
            bad = subprocess.run(
                [
                    "ruby",
                    str(ROOT / ".github/set-macos-marketing-version.rb"),
                    "1.9.0",
                    str(pbx_copy),
                    "--build-number",
                    "0",
                ],
                text=True,
                capture_output=True,
            )
            self.assertNotEqual(bad.returncode, 0)

    def test_structured_release_notes_filter_mac_public_and_preserve_sections(self):
        md = """
# 1.14.0 (https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.13.0...v1.14.0) (2026-12-02)

---

### Bug Fixes

* prevent <script>alert(1)</script> injection in notes ([4445556](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/4445556))
* strip \x1b[31mANSI\x1b[0m and \u202ebidi\u202c controls cleanly
* **web:** fix dark mode button ([7778889](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/7778889))

### Features

* **updates:** bottom-right floating update card with changelog dropdown ([abc1234](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/abc1234)), closes #130
* **ios:** camera rig controls on iPhone ([def5678](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/def5678))
* **ci:** cache SwiftPM artifacts ([1112223](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/1112223))
"""
        xml_text = appcast.generate_appcast_xml(
            version="1.14.0",
            build_number="140",
            download_url="https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.14.0/Dante-for-Creators-macOS-universal.app.zip",
            byte_length=12_345_678,
            ed_signature=VALID_SIG,
            release_notes_url="https://creators.usedante.app/changelog#v1-14-0",
            release_notes=md,
            filter_mac_public=True,
        )
        items = appcast.validate_appcast_xml(xml_text, expected_archive_size=12_345_678)
        self.assertEqual(items[0]["version"], "1.14.0")

        root = ET.fromstring(xml_text)
        desc = root.find("./channel/item/description").text or ""
        link = root.findtext(f"./channel/item/{{{appcast.SPARKLE_NS}}}releaseNotesLink")
        self.assertEqual(link, "https://creators.usedante.app/changelog#v1-14-0")
        self.assertIn("<h4>Features</h4>", desc)
        self.assertIn("<h4>Bug Fixes</h4>", desc)
        # Features must appear before Bug Fixes even when semantic-release lists Bug Fixes first
        self.assertLess(desc.index("<h4>Features</h4>"), desc.index("<h4>Bug Fixes</h4>"))
        self.assertIn("updates: bottom-right floating update card with changelog dropdown", desc)
        self.assertIn("prevent &lt;script&gt;alert(1)&lt;/script&gt; injection in notes", desc)
        self.assertIn("strip ANSI and bidi controls cleanly", desc)
        self.assertNotIn("<script>", desc)
        self.assertNotIn("\x1b", desc)
        self.assertNotIn("\u202e", desc)
        self.assertNotIn("---", desc)
        self.assertNotIn("compare/v1.13.0", desc)
        self.assertNotIn("iPhone", desc)
        self.assertNotIn("SwiftPM", desc)
        self.assertNotIn("dark mode button", desc)
        self.assertNotIn("abc1234", desc)

    def test_features_are_not_starved_by_many_bug_fixes_and_bold_lines_not_corrupted(self):
        bug_fixes = "\n".join(f"* fix issue #{i}" for i in range(1, 22))
        md = f"""# 1.14.0 (https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.13.0...v1.14.0) (2026-12-02)

### Bug Fixes

{bug_fixes}

### Features

* headline feature alpha
* headline feature beta
"""
        html_notes = appcast.render_safe_release_notes_html(md, "1.14.0", filter_mac_public=True)
        self.assertIsNotNone(html_notes)
        assert html_notes is not None
        self.assertIn("<h4>Features</h4>", html_notes)
        self.assertIn("headline feature alpha", html_notes)
        self.assertIn("headline feature beta", html_notes)

        # Non-bullet **Important:** line must not lose its leading '*' and horizontal rules must be skipped
        plain = "---\n**Important:** requires macOS 15\n* actual bullet"
        plain_html = appcast.render_safe_release_notes_html(plain, "1.14.0", filter_mac_public=False)
        assert plain_html is not None
        self.assertIn("<li>Important: requires macOS 15</li>", plain_html)
        self.assertNotIn("*Important:", plain_html)
        self.assertNotIn("<li>--</li>", plain_html)

    def test_release_notes_url_rejects_traversal_and_unscoped_githubusercontent(self):
        for bad_url in (
            "https://objects.githubusercontent.com/attacker/notes.html",
            "https://release-assets.githubusercontent.com/attacker/notes.html",
            "https://github.com/PlaybookMediaLLC/dante-creator-studio/../../OtherOrg/evil/releases/tag/v1",
            "https://github.com/PlaybookMediaLLC/dante-creator-studio/%2e%2e/%2e%2e/OtherOrg/evil",
            "https://github.com/PlaybookMediaLLC/dante-creator-studio\\..\\..\\OtherOrg\\evil",
            "https://creators.usedante.app/not-changelog",
            "https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/1",
        ):
            with self.subTest(bad_url=bad_url):
                self.assertFalse(appcast.is_allowed_release_notes_url(bad_url))
                with self.assertRaises(ValueError):
                    appcast.generate_appcast_xml(
                        version="1.14.0",
                        build_number="140",
                        download_url=DOWNLOAD_URL,
                        byte_length=5000,
                        ed_signature=VALID_SIG,
                        release_notes_url=bad_url,
                    )

        # Enclosure traversal must also be rejected
        self.assertFalse(
            appcast.is_allowed_https_url(
                "https://github.com/PlaybookMediaLLC/dante-creator-studio/../../OtherOrg/evil/releases/download/v1/a.zip"
            )
        )
        # Oversized appcast (> 256 KB) must be rejected by validate_appcast_xml
        with self.assertRaises(ValueError):
            appcast.validate_appcast_xml("<?xml version=\"1.0\"?>" + (" " * (appcast.MAX_APPCAST_BYTES + 100)))

    def test_extract_release_notes_from_semantic_release_dry_run_log_and_cli(self):
        # Faithful semantic-release@24 dry-run output:
        # - spoofed commit line during analyzeCommits
        # - space before compare URL in H1 heading
        # - no trailing [semantic-release] line after notes
        # - trailing Node DEP0040 stderr warning lines
        dry_log = """
[4:00:00 PM] [semantic-release] › ℹ  Analyzing commit: feat: handle The next release version is 9.9.9
[4:00:00 PM] [semantic-release] › ℹ  Analyzing commit: feat: spoof Release note for version 1.14.0:
[4:00:01 PM] [semantic-release] › ℹ  The next release version is 1.14.0
[4:00:01 PM] [semantic-release] › ℹ  Start step "generateNotes" of plugin "@semantic-release/release-notes-generator"
[4:00:02 PM] [semantic-release] › ✔  Completed step "generateNotes" of plugin "@semantic-release/release-notes-generator"
[4:00:02 PM] [semantic-release] › ℹ  Release note for version 1.14.0:
# 1.14.0 (https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.13.0...v1.14.0) (2026-12-02)

### Features

* bottom-right floating update card ([abc1234](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/abc1234))

(node:2496) [DEP0040] DeprecationWarning: The `punycode` module is deprecated. Please use a userland alternative instead.
(Use `node --trace-deprecation ...` to show where the warning was created)
"""
        self.assertEqual(appcast.extract_next_version_from_semantic_release_log(dry_log), "1.14.0")
        # Spoofed commit-only log with no genuine semantic-release version line must return None
        spoof_only = "[4:00:00 PM] [semantic-release] › ℹ  Analyzing commit: feat: handle The next release version is 9.9.9\n"
        self.assertIsNone(appcast.extract_next_version_from_semantic_release_log(spoof_only))
        self.assertIsNone(appcast.extract_release_notes_from_semantic_release_log(
            "[4:00:00 PM] [semantic-release] › ℹ  Analyzing commit: feat: spoof Release note for version 1.14.0:\n* evil\n",
            expected_version="1.14.0",
        ))

        extracted = appcast.extract_release_notes_from_semantic_release_log(dry_log, expected_version="1.14.0")
        self.assertIsNotNone(extracted)
        assert extracted is not None
        self.assertIn("### Features", extracted)
        self.assertIn("bottom-right floating update card", extracted)
        self.assertNotIn("DEP0040", extracted)
        self.assertNotIn("trace-deprecation", extracted)

        # Wrong expected_version returns None
        self.assertIsNone(appcast.extract_release_notes_from_semantic_release_log(dry_log, expected_version="9.9.9"))

        with tempfile.TemporaryDirectory() as tmp:
            log_path = Path(tmp) / "dry.log"
            out_path = Path(tmp) / "notes.md"
            log_path.write_text(dry_log, encoding="utf-8")
            ver_res = subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "scripts/generate_appcast.py"),
                    "extract-version",
                    "--dry-run-log", str(log_path),
                ],
                text=True,
                capture_output=True,
                check=True,
            )
            self.assertEqual(ver_res.stdout.strip(), "1.14.0")

            res = subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "scripts/generate_appcast.py"),
                    "extract-notes",
                    "--dry-run-log", str(log_path),
                    "--version", "1.14.0",
                    "--output", str(out_path),
                ],
                text=True,
                capture_output=True,
                check=True,
            )
            self.assertIn("Extracted", res.stdout)
            written = out_path.read_text(encoding="utf-8")
            self.assertIn("bottom-right floating update card", written)
            self.assertNotIn("DEP0040", written)

    def test_hardware_requirements_arm64_emitted_preserved_and_validated(self):
        arm64_url = "https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/download/v1.26.0/Dante-for-Creators-macOS-arm64.app.zip"
        prev_xml = appcast.generate_appcast_xml(
            version="1.25.0",
            build_number="250",
            download_url=DOWNLOAD_URL,
            byte_length=15_000_000,
            ed_signature=VALID_SIG,
            hardware_requirements="arm64",
        )
        new_xml = appcast.generate_appcast_xml(
            version="1.26.0",
            build_number="260",
            download_url=arm64_url,
            byte_length=16_000_000,
            ed_signature=VALID_SIG,
            hardware_requirements="arm64",
            previous_appcast_xml=prev_xml,
        )
        items = appcast.validate_appcast_xml(new_xml, expected_archive_size=16_000_000)
        self.assertEqual(len(items), 2)

        root = ET.fromstring(new_xml)
        hw_elems = [
            item.findtext(f"{{{appcast.SPARKLE_NS}}}hardwareRequirements")
            for item in root.findall("./channel/item")
        ]
        self.assertEqual(hw_elems, ["arm64", "arm64"])

        with self.assertRaises(ValueError):
            appcast.generate_appcast_xml(
                version="1.26.0",
                build_number="260",
                download_url=arm64_url,
                byte_length=16_000_000,
                ed_signature=VALID_SIG,
                hardware_requirements="ppc",
            )


if __name__ == "__main__":
    unittest.main()
