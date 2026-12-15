"""Exercise the real release shell scripts with isolated Apple-tool stand-ins."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[1]
IDENTITY = "Developer ID Application: Test (T44K9669GA)"
APPLE_ID_AUTH = {"APPLE_ID": "test@example.invalid", "APPLE_APP_PASSWORD": "fake-password", "APPLE_TEAM_ID": "T44K9669GA"}
API_AUTH = {"APPLE_NOTARY_KEY_PATH": "/fixture/AuthKey.p8", "APPLE_NOTARY_KEY_ID": "key-id", "APPLE_NOTARY_ISSUER_ID": "issuer-id"}

MOCK = r'''
import json, os, pathlib, shutil, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
with open(os.environ["EVENT_LOG"], "a") as log:
    log.write(json.dumps([name, *args]) + "\n")
if os.environ.get("FAIL_COMMAND") and os.environ["FAIL_COMMAND"] in " ".join([name, *args]):
    sys.exit(9)
if name == "xcodebuild":
    import plistlib
    app = pathlib.Path(args[args.index("-archivePath") + 1]) / "Products/Applications/Dante.app"
    for binary in (
        "MacOS/Dante",
        "Frameworks/Test.framework/Versions/A/Test",
        "Frameworks/libtest.dylib",
        "Frameworks/Sparkle.framework/Versions/B/Sparkle",
        "Frameworks/Sparkle.framework/Versions/B/Autoupdate",
        "Frameworks/Sparkle.framework/Versions/B/Updater.app/Contents/MacOS/Updater",
        "Frameworks/Sparkle.framework/Versions/B/XPCServices/Downloader.xpc/Contents/MacOS/Downloader",
        "Frameworks/Sparkle.framework/Versions/B/XPCServices/Installer.xpc/Contents/MacOS/Installer",
    ):
        target = app / "Contents" / binary
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text("arm64" if "ARCHS=arm64" in args else "x86_64")
    if os.environ.get("MOCK_INJECT_GPL"):
        gpl_file = app / "Contents/Resources/FluidAudio_LuxTtsG2pResources.bundle/luxtts_en_us_lexicon.tsv.zz"
        gpl_file.parent.mkdir(parents=True, exist_ok=True)
        gpl_file.write_text("gpl")
    if os.environ.get("MOCK_ARM64_ONLY_BIN") and "ARCHS=arm64" in args:
        straggler = app / "Contents/Frameworks/ArmOnly.framework/Versions/A/ArmOnly"
        straggler.parent.mkdir(parents=True, exist_ok=True)
        straggler.write_text("arm64")
    if os.environ.get("MOCK_X86_ONLY_BIN"):
        bad_arch = app / "Contents/Frameworks/IntelOnly.framework/Versions/A/IntelOnly"
        bad_arch.parent.mkdir(parents=True, exist_ok=True)
        bad_arch.write_text("x86_64")
    if not os.environ.get("MOCK_OMIT_PRIVACY") and os.environ.get("MOCK_PRIVACY_SRC"):
        priv = app / "Contents/Resources/PrivacyInfo.xcprivacy"
        priv.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(os.environ["MOCK_PRIVACY_SRC"], priv)
    info_plist = app / "Contents/Info.plist"
    info_plist.write_bytes(plistlib.dumps({
        "CFBundleShortVersionString": os.environ.get("MOCK_SHORT_VERSION", "1.9.0"),
        "CFBundleVersion": os.environ.get("MOCK_BUILD_NUMBER", "120"),
    }))
elif name == "file":
    brief = "-b" in args
    target = args[-1]
    desc = "XML 1.0 document" if target.endswith((".plist", ".xcprivacy", ".zz")) else "Mach-O universal binary"
    print(desc if brief else f"{target}: {desc}")
elif name == "uuidgen":
    print("00000000-0000-0000-0000-000000000000")
elif name == "lipo":
    if args[0] == "-create":
        pathlib.Path(args[-1]).write_text("arm64 x86_64")
    else:
        print(pathlib.Path(args[-1]).read_text())
elif name == "ditto":
    if "-c" in args:
        pathlib.Path(args[-1]).touch()
    else:
        shutil.copytree(args[-2], args[-1])
elif name == "hdiutil":
    source = pathlib.Path(args[args.index("-srcfolder") + 1])
    if os.environ.get("REQUIRE_NOTARIZATION") == "1":
        assert (source / "Dante.app/Contents/.stapled").exists(), "DMG contains an unstapled app"
    pathlib.Path(args[-2]).touch()
elif name == "xcrun":
    if args[:2] == ["notarytool", "submit"]:
        status = "Invalid" if os.environ.get("REJECT_SUFFIX") and args[2].endswith(os.environ["REJECT_SUFFIX"]) else "Accepted"
        print(json.dumps({"status": status}))
    elif args[:2] == ["stapler", "staple"] and args[-1].endswith(".app"):
        (pathlib.Path(args[-1]) / "Contents/.stapled").touch()
elif name == "codesign":
    ent_store = pathlib.Path(os.environ["EVENT_LOG"]).parent / ".mock-entitlements.plist"
    if "-d" in args and "--entitlements" in args:
        if ent_store.exists():
            sys.stdout.write(ent_store.read_text(encoding="utf-8"))
        else:
            sys.exit(1)
    elif "--entitlements" in args:
        ent_src = pathlib.Path(args[args.index("--entitlements") + 1])
        if ent_src.exists():
            shutil.copyfile(ent_src, ent_store)
elif name == "security" and args[0] == "find-identity":
    if not os.environ.get("NO_IDENTITY"):
        print('  1) ABCDEF "Developer ID Application: Test (T44K9669GA)"')
'''


class ReleaseSigningTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="dante release ")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        shim = self.bin / "mock"
        shim.write_text(f"#!{sys.executable}\n" + MOCK)
        shim.chmod(0o755)
        for name in ("xcodebuild", "file", "lipo", "codesign", "xattr", "ditto", "hdiutil", "xcrun", "spctl", "security", "uuidgen"):
            (self.bin / name).symlink_to(shim)
        self.project_dir = self.root / "Textream"
        self.project_dir.mkdir(parents=True)
        self.script = self.project_dir / "build.sh"
        shutil.copyfile(ROOT / "Textream/build.sh", self.script)
        ent_dst = self.project_dir / "Textream/Textream-DeveloperID.entitlements"
        ent_dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / "Textream/Textream/Textream-DeveloperID.entitlements", ent_dst)
        self.compliance_script = self.root / "scripts/verify_bundle_compliance.py"
        self.compliance_script.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / "scripts/verify_bundle_compliance.py", self.compliance_script)
        self.log = self.root / "events.jsonl"
        self.env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "EVENT_LOG": str(self.log),
            "RUNNER_TEMP": str(self.root),
            "GITHUB_ENV": str(self.root / "github-env"),
            "MOCK_PRIVACY_SRC": str(ROOT / "Textream/Textream/PrivacyInfo.xcprivacy"),
        }

    def run_build(self, **env):
        result = subprocess.run(["/bin/bash", str(self.script)], env=self.env | env, text=True, capture_output=True)
        events = [json.loads(line) for line in self.log.read_text().splitlines()] if self.log.exists() else []
        return result, events

    def test_required_credentials_fail_before_clean_or_build(self):
        sentinel = self.project_dir / "build/release/keep"
        sentinel.parent.mkdir(parents=True)
        sentinel.touch()
        for env in ({}, {"SIGNING_IDENTITY": IDENTITY}, APPLE_ID_AUTH, {"SIGNING_IDENTITY": "-", **APPLE_ID_AUTH}, {"SIGNING_IDENTITY": IDENTITY, "APPLE_NOTARY_KEY_PATH": "only-one-field"}):
            with self.subTest(env=env):
                result, events = self.run_build(REQUIRE_NOTARIZATION="1", **env)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Release requires", result.stderr)
                self.assertEqual(events, [])
                self.assertTrue(sentinel.exists())

    def test_local_adhoc_build_still_works(self):
        result, events = self.run_build()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(any(e[0] == "xcrun" for e in events))
        self.assertTrue(any(e[:4] == ["codesign", "--force", "--sign", "-"] and e[-1].endswith(".framework") for e in events))

    def test_both_auth_modes_staple_before_packaging(self):
        for auth in (APPLE_ID_AUTH, API_AUTH):
            with self.subTest(auth=list(auth)):
                self.log.unlink(missing_ok=True)
                result, events = self.run_build(REQUIRE_NOTARIZATION="1", SIGNING_IDENTITY=IDENTITY, **auth)
                self.assertEqual(result.returncode, 0, result.stderr)
                submissions = [e for e in events if e[:3] == ["xcrun", "notarytool", "submit"]]
                self.assertEqual(len(submissions), 2)
                self.assertTrue(submissions[0][3].endswith(".zip"))
                self.assertTrue(submissions[1][3].endswith(".dmg"))
                for submission in submissions:
                    self.assertIn("--apple-id" if auth is APPLE_ID_AUTH else "--key", submission)
                app_staple = next(i for i, e in enumerate(events) if e[:3] == ["xcrun", "stapler", "staple"] and e[-1].endswith("Dante.app"))
                packaging = next(i for i, e in enumerate(events) if e[0] == "hdiutil")
                self.assertLess(app_staple, packaging)
                self.assertFalse(any(e[0] == "xattr" for e in events[app_staple:]))
                self.assertEqual(len([e for e in events if e[:3] == ["xcrun", "stapler", "validate"]]), 2)
                self.assertEqual(len([e for e in events if e[0] == "spctl"]), 2)
                signed = [e[-1] for e in events if e[:2] == ["codesign", "--force"]]
                self.assertLess(next(i for i, p in enumerate(signed) if p.endswith(".framework")), next(i for i, p in enumerate(signed) if p.endswith("/Dante.app")))

    def test_rejected_notarization_stops_release(self):
        for suffix in (".zip", ".dmg"):
            with self.subTest(suffix=suffix):
                result, _ = self.run_build(REQUIRE_NOTARIZATION="1", SIGNING_IDENTITY=IDENTITY, REJECT_SUFFIX=suffix, **APPLE_ID_AUTH)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Notarization was not accepted", result.stderr)
                self.assertNotIn("Done!", result.stdout)

    def test_tool_failures_stop_release(self):
        for command in ("codesign --force", "codesign --verify", "xcrun notarytool submit", "xcrun stapler staple", "xcrun stapler validate", "spctl --assess --type execute", "spctl --assess --type open"):
            with self.subTest(command=command):
                result, _ = self.run_build(REQUIRE_NOTARIZATION="1", SIGNING_IDENTITY=IDENTITY, FAIL_COMMAND=command, **APPLE_ID_AUTH)
                self.assertNotEqual(result.returncode, 0)
                self.assertNotIn("Done!", result.stdout)

    def run_setup(self, **env):
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        step = workflow.split("      - name: Configure required Developer ID signing & Apple notarization\n", 1)[1].split("\n      - name:", 1)[0]
        script = textwrap.dedent(step.split("        run: |\n", 1)[1])
        secrets = {name: "" for name in ("MACOS_CERT_P12_BASE64", "MACOS_CERT_PASSWORD", "MACOS_SIGNING_IDENTITY", "APPLE_NOTARY_KEY_BASE64", "APPLE_NOTARY_KEY_ID", "APPLE_NOTARY_ISSUER_ID", "APPLE_ID", "APPLE_APP_PASSWORD", "APPLE_TEAM_ID")}
        return subprocess.run(["/bin/bash", "-euo", "pipefail", "-c", script], env=self.env | secrets | env, capture_output=True, text=True)

    def test_workflow_rejects_missing_and_partial_secrets(self):
        for env in ({}, {"MACOS_CERT_P12_BASE64": "Zml4dHVyZQ=="}, {"MACOS_CERT_P12_BASE64": "Zml4dHVyZQ==", "MACOS_CERT_PASSWORD": "fake"}, {"MACOS_CERT_P12_BASE64": "Zml4dHVyZQ==", "MACOS_CERT_PASSWORD": "fake", "APPLE_NOTARY_KEY_BASE64": "Zml4dHVyZQ==", "APPLE_NOTARY_KEY_ID": "key"}):
            with self.subTest(env=list(env)):
                result = self.run_setup(**env)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("::error::Release requires", result.stdout)
                self.assertFalse(self.log.exists())

    def test_workflow_exports_each_auth_mode(self):
        for auth in ({"APPLE_ID": "test@example.invalid", "APPLE_APP_PASSWORD": "fake"}, {"APPLE_NOTARY_KEY_BASE64": "Zml4dHVyZQ==", "APPLE_NOTARY_KEY_ID": "key", "APPLE_NOTARY_ISSUER_ID": "issuer"}):
            with self.subTest(auth=list(auth)):
                result = self.run_setup(MACOS_CERT_P12_BASE64="Zml4dHVyZQ==", MACOS_CERT_PASSWORD="fake", **auth)
                self.assertEqual(result.returncode, 0, result.stderr)
                exports = (self.root / "github-env").read_text()
                self.assertIn(f"SIGNING_IDENTITY={IDENTITY}", exports)
                self.assertIn("APPLE_TEAM_ID=T44K9669GA" if "APPLE_ID" in auth else "APPLE_NOTARY_KEY_PATH=", exports)
                self.assertEqual((self.root / "developer-id.p12").stat().st_mode & 0o777, 0o600)

    def test_workflow_rejects_certificate_without_private_identity(self):
        result = self.run_setup(MACOS_CERT_P12_BASE64="Zml4dHVyZQ==", MACOS_CERT_PASSWORD="fake", NO_IDENTITY="1", **APPLE_ID_AUTH)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no Developer ID Application identity", result.stdout)

    def test_sparkle_nested_helpers_signed_inside_out_with_hardened_runtime(self):
        result, events = self.run_build(
            REQUIRE_NOTARIZATION="1",
            BUILD_ARCHS="universal",
            SIGNING_IDENTITY=IDENTITY,
            EXPECTED_MARKETING_VERSION="1.9.0",
            EXPECTED_BUILD_NUMBER="120",
            **APPLE_ID_AUTH,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        signed_events = [e for e in events if e[:2] == ["codesign", "--force"]]
        signed_paths = [e[-1] for e in signed_events]

        idx_downloader = next(i for i, p in enumerate(signed_paths) if p.endswith("Downloader.xpc"))
        idx_installer = next(i for i, p in enumerate(signed_paths) if p.endswith("Installer.xpc"))
        idx_autoupdate = next(i for i, p in enumerate(signed_paths) if p.endswith("/Autoupdate"))
        idx_updater_app = next(i for i, p in enumerate(signed_paths) if p.endswith("Updater.app"))
        idx_sparkle_fw = next(i for i, p in enumerate(signed_paths) if p.endswith("Sparkle.framework"))
        idx_dante_app = next(i for i, p in enumerate(signed_paths) if p.endswith("Dante.app"))

        self.assertLess(idx_downloader, idx_sparkle_fw)
        self.assertLess(idx_installer, idx_sparkle_fw)
        self.assertLess(idx_autoupdate, idx_sparkle_fw)
        self.assertLess(idx_updater_app, idx_sparkle_fw)
        self.assertLess(idx_sparkle_fw, idx_dante_app)

        for idx in (idx_downloader, idx_installer, idx_autoupdate, idx_updater_app, idx_sparkle_fw):
            self.assertIn("--options", signed_events[idx])
            self.assertIn("runtime", signed_events[idx])
            self.assertIn("--timestamp", signed_events[idx])
            self.assertNotIn("--deep", signed_events[idx])
        self.assertIn("--preserve-metadata=entitlements", signed_events[idx_downloader])

        archive_events = [e for e in events if e[:2] == ["xcodebuild", "archive"]]
        self.assertEqual(len(archive_events), 2)
        for archive_cmd in archive_events:
            self.assertNotIn("BUILD_LIBRARY_FOR_DISTRIBUTION=YES", archive_cmd)

    def test_expected_version_mismatch_fails_before_signing(self):
        result, events = self.run_build(
            REQUIRE_NOTARIZATION="1",
            SIGNING_IDENTITY=IDENTITY,
            EXPECTED_MARKETING_VERSION="2.0.0",
            EXPECTED_BUILD_NUMBER="120",
            MOCK_SHORT_VERSION="1.0.0",
            **APPLE_ID_AUTH,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CFBundleShortVersionString mismatch", result.stderr)
        self.assertFalse(any(e[0] == "codesign" for e in events))

    def test_gpl_resource_rejected_before_signing(self):
        result, events = self.run_build(
            REQUIRE_NOTARIZATION="1",
            SIGNING_IDENTITY=IDENTITY,
            MOCK_INJECT_GPL="1",
            **APPLE_ID_AUTH,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Forbidden copyleft/GPL resource", result.stderr)
        self.assertFalse(any(e[0] == "codesign" for e in events))

    def test_single_arch_macho_rejected_before_signing(self):
        result, events = self.run_build(
            REQUIRE_NOTARIZATION="1",
            BUILD_ARCHS="universal",
            SIGNING_IDENTITY=IDENTITY,
            MOCK_ARM64_ONLY_BIN="1",
            **APPLE_ID_AUTH,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Non-universal Mach-O binary", result.stderr)
        self.assertFalse(any(e[0] == "codesign" for e in events))

    def test_default_arm64_build_skips_x86_forwards_derived_data_and_notarizes(self):
        derived_dir = str(self.root / "derived-data")
        result, events = self.run_build(
            REQUIRE_NOTARIZATION="1",
            SIGNING_IDENTITY=IDENTITY,
            DERIVED_DATA_PATH=derived_dir,
            EXPECTED_MARKETING_VERSION="1.9.0",
            EXPECTED_BUILD_NUMBER="120",
            **API_AUTH,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        archive_events = [e for e in events if e[:2] == ["xcodebuild", "archive"]]
        self.assertEqual(len(archive_events), 1, "Default arm64 build must only run 1 archive (no x86_64)")
        self.assertIn("ARCHS=arm64", archive_events[0])
        self.assertNotIn("ARCHS=x86_64", archive_events[0])
        self.assertIn("-derivedDataPath", archive_events[0])
        self.assertIn(derived_dir, archive_events[0])
        self.assertFalse(any(e[:2] == ["lipo", "-create"] for e in events))
        self.assertTrue((self.project_dir / "build/release/arm64/Dante.app").is_dir())

    def test_arm64_build_rejects_x86_only_macho_and_invalid_build_archs(self):
        bad_arch_res, bad_arch_events = self.run_build(
            REQUIRE_NOTARIZATION="1",
            SIGNING_IDENTITY=IDENTITY,
            MOCK_X86_ONLY_BIN="1",
            **APPLE_ID_AUTH,
        )
        self.assertNotEqual(bad_arch_res.returncode, 0)
        self.assertIn("missing required architecture", bad_arch_res.stderr)
        self.assertFalse(any(e[0] == "codesign" for e in bad_arch_events))

        self.log.unlink(missing_ok=True)
        invalid_mode_res, invalid_mode_events = self.run_build(BUILD_ARCHS="x86_64")
        self.assertNotEqual(invalid_mode_res.returncode, 0)
        self.assertIn("Unsupported BUILD_ARCHS", invalid_mode_res.stderr)
        self.assertEqual(invalid_mode_events, [])

    def test_missing_privacy_manifest_rejected_before_signing(self):
        result, events = self.run_build(
            REQUIRE_NOTARIZATION="1",
            SIGNING_IDENTITY=IDENTITY,
            MOCK_OMIT_PRIVACY="1",
            **APPLE_ID_AUTH,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("PrivacyInfo.xcprivacy", result.stderr)
        self.assertFalse(any(e[0] == "codesign" for e in events))

    def test_missing_compliance_script_fails_closed_for_notarized_release(self):
        self.compliance_script.unlink()
        result, events = self.run_build(
            REQUIRE_NOTARIZATION="1",
            SIGNING_IDENTITY=IDENTITY,
            **APPLE_ID_AUTH,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Required bundle compliance script not found", result.stderr)
        self.assertFalse(any(e[0] == "codesign" for e in events))


class EntitlementAndManifestTests(unittest.TestCase):
    def _load_plist(self, relative_path: str) -> dict:
        import plistlib

        path = ROOT / relative_path
        self.assertTrue(path.exists(), f"Missing expected plist: {relative_path}")
        with path.open("rb") as fh:
            return plistlib.load(fh)

    def test_app_store_and_ios_entitlements_include_cloudkit_and_apns(self):
        mac_appstore = self._load_plist("Textream/Textream/Textream-AppStore.entitlements")
        self.assertTrue(mac_appstore.get("com.apple.security.app-sandbox"))
        self.assertIn("CloudKit", mac_appstore.get("com.apple.developer.icloud-services", []))
        self.assertIn(
            "iCloud.com.playbookinteractivemediallc.app",
            mac_appstore.get("com.apple.developer.icloud-container-identifiers", []),
        )
        self.assertEqual(mac_appstore.get("com.apple.developer.aps-environment"), "development")

        ios_entitlements = self._load_plist("Textream/TextreamiOS/TextreamiOS.entitlements")
        self.assertIn("CloudKit", ios_entitlements.get("com.apple.developer.icloud-services", []))
        self.assertIn(
            "iCloud.com.playbookinteractivemediallc.app",
            ios_entitlements.get("com.apple.developer.icloud-container-identifiers", []),
        )
        self.assertEqual(ios_entitlements.get("aps-environment"), "development")

    def test_direct_dmg_entitlements_stay_isolated_from_cloudkit_and_apns(self):
        for rel in (
            "Textream/Textream/Textream.entitlements",
            "Textream/Textream/Textream-DeveloperID.entitlements",
        ):
            ent = self._load_plist(rel)
            self.assertNotIn("com.apple.developer.icloud-services", ent)
            self.assertNotIn("com.apple.developer.icloud-container-identifiers", ent)
            self.assertNotIn("com.apple.developer.aps-environment", ent)
            self.assertNotIn("aps-environment", ent)

    def test_sandboxed_macos_entitlements_enable_app_scoped_bookmarks_and_developer_id_stays_minimal(self):
        for rel in (
            "Textream/Textream/Textream.entitlements",
            "Textream/Textream/Textream-AppStore.entitlements",
        ):
            ent = self._load_plist(rel)
            self.assertTrue(ent.get("com.apple.security.app-sandbox"))
            self.assertTrue(ent.get("com.apple.security.files.user-selected.read-write"))
            self.assertTrue(ent.get("com.apple.security.files.bookmarks.app-scope"))

        dev_id = self._load_plist("Textream/Textream/Textream-DeveloperID.entitlements")
        self.assertNotIn("com.apple.security.app-sandbox", dev_id)
        self.assertNotIn("com.apple.security.files.bookmarks.app-scope", dev_id)

    def test_info_plists_declare_bonjour_service_and_remote_notification_background_mode(self):
        ios_info = self._load_plist("Textream/TextreamiOS-Info.plist")
        self.assertIn("_dante-director._tcp", ios_info.get("NSBonjourServices", []))
        self.assertIn("remote-notification", ios_info.get("UIBackgroundModes", []))
        self.assertIn("script sync", ios_info.get("NSLocalNetworkUsageDescription", "").lower())

        mac_direct = self._load_plist("Textream/Info.plist")
        self.assertIn("_dante-director._tcp", mac_direct.get("NSBonjourServices", []))
        self.assertIn("SUFeedURL", mac_direct)

        mac_appstore = self._load_plist("Textream/Info-AppStore.plist")
        self.assertIn("_dante-director._tcp", mac_appstore.get("NSBonjourServices", []))
        sparkle_keys = [k for k in mac_appstore if k.startswith("SU")]
        self.assertEqual(sparkle_keys, [], f"App Store Info.plist must not contain Sparkle keys: {sparkle_keys}")

    def test_pbxproj_assigns_ios_entitlements_to_debug_and_updates_local_network_usage(self):
        pbxproj = (ROOT / "Textream/Textream.xcodeproj/project.pbxproj").read_text()
        # TextreamiOS Debug, Release, and AppStore configs all reference TextreamiOS.entitlements
        self.assertGreaterEqual(
            pbxproj.count("CODE_SIGN_ENTITLEMENTS = TextreamiOS/TextreamiOS.entitlements;"),
            3,
        )
        self.assertGreaterEqual(
            pbxproj.count("and sync scripts over your local network."),
            6,
        )

    def test_macos_entitlements_and_pbxproj_declare_camera_framing_preview_access(self):
        for rel in (
            "Textream/Textream/Textream.entitlements",
            "Textream/Textream/Textream-AppStore.entitlements",
            "Textream/Textream/Textream-DeveloperID.entitlements",
        ):
            ent = self._load_plist(rel)
            self.assertTrue(
                ent.get("com.apple.security.device.camera"),
                f"{rel} must enable com.apple.security.device.camera for Continuity Camera & webcam framing preview",
            )

        pbxproj = (ROOT / "Textream/Textream.xcodeproj/project.pbxproj").read_text()
        self.assertGreaterEqual(
            pbxproj.count("INFOPLIST_KEY_NSCameraUsageDescription ="),
            6,
            "All 6 macOS app build configurations (Textream + TextreamAppStore × Debug/Release/AppStore) must declare INFOPLIST_KEY_NSCameraUsageDescription",
        )
        self.assertGreaterEqual(
            pbxproj.count("Video is never recorded or transmitted."),
            6,
        )

    def test_privacy_manifests_remain_valid_plists(self):
        for rel in (
            "Textream/Textream/PrivacyInfo.xcprivacy",
            "Textream/TextreamiOS/PrivacyInfo.xcprivacy",
        ):
            manifest = self._load_plist(rel)
            self.assertIsInstance(manifest, dict)
            api_types = manifest.get("NSPrivacyAccessedAPITypes", [])
            file_ts_entry = next(
                (entry for entry in api_types if entry.get("NSPrivacyAccessedAPIType") == "NSPrivacyAccessedAPICategoryFileTimestamp"),
                None,
            )
            self.assertIsNotNone(file_ts_entry, f"Missing FileTimestamp entry in {rel}")
            reasons = set(file_ts_entry.get("NSPrivacyAccessedAPITypeReasons", []))
            self.assertTrue({"C617.1", "3B52.1", "DDA9.1"}.issubset(reasons), f"Missing required reasons in {rel}: {reasons}")

    def test_release_workflow_permissions_support_semantic_release_dry_run_and_publish(self):
        workflow = (ROOT / ".github/workflows/release.yml").read_text()
        self.assertIn("permissions:\n  contents: read\n", workflow)
        plan_block = workflow.split("  plan-release:\n", 1)[1].split("\n  build-macos:\n", 1)[0]
        self.assertIn(
            "    permissions:\n      contents: write\n",
            plan_block,
            "plan-release runs semantic-release --dry-run (git push --dry-run) and requires contents: write",
        )
        publish_block = workflow.split("  semantic-release:\n", 1)[1]
        self.assertIn("    permissions:\n      contents: write\n      issues: write\n      pull-requests: write\n", publish_block)
        self.assertIn("    needs: [plan-release, build-macos, build-ios]\n", publish_block)
        self.assertIn("needs.build-ios.result == 'skipped'", publish_block)
        self.assertIn("if: needs.build-ios.result == 'success'", publish_block)
        self.assertIn("BUILD_ARCHS: 'arm64'", workflow)
        self.assertIn("Dante-for-Creators-macOS-arm64.dmg", workflow)
        self.assertIn('--hardware-requirements "arm64"', workflow)

    def test_semantic_release_does_not_push_commits_to_protected_master(self) -> None:
        config_path = ROOT / ".releaserc.json"
        config = json.loads(config_path.read_text(encoding="utf-8"))
        plugins = config.get("plugins", [])
        plugin_names = [
            entry[0] if isinstance(entry, list) else entry
            for entry in plugins
        ]

        # Protected `master` rejects direct pushes via GITHUB_TOKEN (GH006).
        # Semantic release must publish tags and GitHub Releases without
        # `@semantic-release/git` or `@semantic-release/changelog`.
        self.assertNotIn("@semantic-release/git", plugin_names)
        self.assertNotIn("@semantic-release/changelog", plugin_names)
        self.assertIn("@semantic-release/commit-analyzer", plugin_names)
        self.assertIn("@semantic-release/release-notes-generator", plugin_names)
        self.assertIn("@semantic-release/github", plugin_names)

        github_plugin = next(
            entry[1]
            for entry in plugins
            if isinstance(entry, list) and entry[0] == "@semantic-release/github"
        )
        asset_paths = [asset["path"] for asset in github_plugin.get("assets", [])]
        self.assertIn("release-artifacts/Dante-for-Creators-macOS-arm64.dmg", asset_paths)
        self.assertIn("release-artifacts/Dante-for-Creators-macOS-arm64.app.zip", asset_paths)
        self.assertIn("release-artifacts/appcast*.xml", asset_paths)
        self.assertIn("release-artifacts/Dante-for-Creators-macOS-AppStore.xcarchive.zip", asset_paths)

        workflow = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        self.assertNotIn("@semantic-release/git", workflow)
        self.assertNotIn("@semantic-release/changelog", workflow)
        # Because CHANGELOG.md is not pushed to protected `master`, Sparkle's
        # external release notes link must point at the live GitHub Release tag.
        self.assertIn(
            '--release-notes-url "https://github.com/${GITHUB_REPOSITORY}/releases/tag/v${NEXT_VERSION}"',
            workflow,
        )
        self.assertNotIn("https://creators.usedante.app/changelog#${RELEASE_ANCHOR}", workflow)

        sys.path.insert(0, str(ROOT / "scripts"))
        try:
            import generate_appcast  # type: ignore[import-not-found]
        finally:
            sys.path.pop(0)
        self.assertTrue(
            generate_appcast.is_allowed_release_notes_url(
                "https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/tag/v1.21.0"
            )
        )


if __name__ == "__main__":
    unittest.main()
