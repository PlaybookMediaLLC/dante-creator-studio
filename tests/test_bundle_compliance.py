"""Unit and CLI tests for scripts/verify_bundle_compliance.py."""

from __future__ import annotations

import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

import verify_bundle_compliance as vbc  # noqa: E402


def _make_macos_bundle(
    root: Path,
    *,
    privacy_plist: bytes | None = None,
    info_plist: dict | None = None,
    include_sparkle: bool = False,
) -> Path:
    app = root / "Dante.app"
    (app / "Contents" / "MacOS").mkdir(parents=True, exist_ok=True)
    (app / "Contents" / "Resources").mkdir(parents=True, exist_ok=True)
    (app / "Contents" / "Frameworks").mkdir(parents=True, exist_ok=True)

    (app / "Contents" / "MacOS" / "Dante").write_text("arm64 x86_64", encoding="utf-8")
    info = info_plist if info_plist is not None else {
        "CFBundleIdentifier": "com.playbookinteractivemediallc.app",
        "CFBundleShortVersionString": "1.9.0",
        "CFBundleVersion": "120",
    }
    (app / "Contents" / "Info.plist").write_bytes(plistlib.dumps(info))

    if privacy_plist is not None:
        (app / "Contents" / "Resources" / "PrivacyInfo.xcprivacy").write_bytes(privacy_plist)

    if include_sparkle:
        sparkle = app / "Contents" / "Frameworks" / "Sparkle.framework" / "Versions" / "B" / "Sparkle"
        sparkle.parent.mkdir(parents=True, exist_ok=True)
        sparkle.write_text("arm64 x86_64", encoding="utf-8")
    return app


def _make_ios_bundle(root: Path, *, privacy_plist: bytes | None = None) -> Path:
    app = root / "Dante.app"
    app.mkdir(parents=True, exist_ok=True)
    (app / "Dante").write_text("arm64", encoding="utf-8")
    (app / "Info.plist").write_bytes(
        plistlib.dumps(
            {
                "CFBundleIdentifier": "com.playbookinteractivemediallc.app",
                "CFBundleShortVersionString": "1.9.0",
                "CFBundleVersion": "120",
            }
        )
    )
    if privacy_plist is not None:
        (app / "PrivacyInfo.xcprivacy").write_bytes(privacy_plist)
    return app


class BundleComplianceTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="dante-compliance-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.macos_privacy = (ROOT / "Textream/Textream/PrivacyInfo.xcprivacy").read_bytes()
        self.ios_privacy = (ROOT / "Textream/TextreamiOS/PrivacyInfo.xcprivacy").read_bytes()

    def _install_tool_shims(self) -> Path:
        bin_dir = self.root / "bin"
        bin_dir.mkdir(exist_ok=True)
        mock_script = bin_dir / "tool_mock.py"
        mock_script.write_text(
            f"#!{sys.executable}\n"
            "import os, pathlib, sys\n"
            "name = pathlib.Path(sys.argv[0]).name\n"
            "args = sys.argv[1:]\n"
            "if name == 'file':\n"
            "    brief = '-b' in args\n"
            "    p = args[-1]\n"
            "    desc = 'ASCII text' if p.endswith(('.plist', '.xcprivacy', '.zz', '.bin', '.txt')) else 'Mach-O universal binary'\n"
            "    print(desc if brief else f'{p}: {desc}')\n"
            "elif name == 'lipo':\n"
            "    print(pathlib.Path(args[-1]).read_text().strip())\n"
            "elif name == 'otool':\n"
            "    print(os.environ.get('MOCK_OTOOL_OUTPUT', ''))\n",
            encoding="utf-8",
        )
        mock_script.chmod(0o755)
        for tool in ("file", "lipo", "otool"):
            link = bin_dir / tool
            if not link.exists():
                link.symlink_to(mock_script)
        return bin_dir

    def _shim_env(self, bin_dir: Path, *, otool_output: str = "") -> dict[str, str]:
        path_entries = [str(bin_dir)]
        existing_path = os.environ.get("PATH", "")
        if existing_path:
            path_entries.append(existing_path)
        return {
            "PATH": os.pathsep.join(path_entries),
            "MOCK_OTOOL_OUTPUT": otool_output,
        }

    def _run_cli(self, args: list[str], *, bin_dir: Path | None = None, otool_output: str = "") -> subprocess.CompletedProcess[str]:
        env = dict(os.environ)
        if bin_dir is not None:
            env.update(self._shim_env(bin_dir, otool_output=otool_output))
        return subprocess.run(
            [sys.executable, "-B", str(SCRIPTS / "verify_bundle_compliance.py"), *args],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_repo_macos_app_store_and_developer_id_manifests_pass(self) -> None:
        bin_dir = self._install_tool_shims()

        # Mac App Store bundle (Sparkle-free + AppStore entitlements + real PrivacyInfo)
        mas_app = _make_macos_bundle(self.root / "mas", privacy_plist=self.macos_privacy, include_sparkle=False)
        res_mas = self._run_cli(
            [
                "--app-bundle", str(mas_app),
                "--platform", "macos",
                "--app-store",
                "--entitlements", str(ROOT / "Textream/Textream/Textream-AppStore.entitlements"),
                "--require-privacy-reason", "NSPrivacyAccessedAPICategoryUserDefaults:CA92.1",
                "--require-privacy-reason", "NSPrivacyAccessedAPICategorySystemBootTime:35F9.1",
                "--require-privacy-reason", "NSPrivacyAccessedAPICategoryDiskSpace:E174.1",
                "--require-privacy-reason", "NSPrivacyAccessedAPICategoryDiskSpace:85F4.1",
                "--require-privacy-reason", "NSPrivacyAccessedAPICategoryFileTimestamp:C617.1",
                "--json",
            ],
            bin_dir=bin_dir,
            otool_output="/usr/lib/libSystem.B.dylib\n/System/Library/Frameworks/AppKit.framework/AppKit",
        )
        self.assertEqual(res_mas.returncode, 0, res_mas.stdout + res_mas.stderr)
        payload = json.loads(res_mas.stdout)
        self.assertTrue(payload["passed"])
        self.assertIn("macos_app_store_sparkle_free", payload["checks_run"])

        # Direct Developer ID universal bundle (Sparkle allowed + DeveloperID entitlements + universal Mach-O)
        direct_app = _make_macos_bundle(
            self.root / "direct",
            privacy_plist=self.macos_privacy,
            include_sparkle=True,
            info_plist={"CFBundleIdentifier": "com.playbookinteractivemediallc.app", "SUFeedURL": "https://example.invalid/appcast.xml"},
        )
        res_direct = self._run_cli(
            [
                "--app-bundle", str(direct_app),
                "--platform", "macos",
                "--require-universal",
                "--entitlements", str(ROOT / "Textream/Textream/Textream-DeveloperID.entitlements"),
                "--require-privacy-reason", "NSPrivacyAccessedAPICategoryDiskSpace:E174.1",
                "--require-privacy-reason", "NSPrivacyAccessedAPICategoryDiskSpace:85F4.1",
                "--json",
            ],
            bin_dir=bin_dir,
        )
        self.assertEqual(res_direct.returncode, 0, res_direct.stdout + res_direct.stderr)
        self.assertTrue(json.loads(res_direct.stdout)["passed"])

    def test_repo_ios_app_store_manifest_passes(self) -> None:
        ios_app = _make_ios_bundle(self.root / "ios", privacy_plist=self.ios_privacy)
        res = self._run_cli(
            [
                "--app-bundle", str(ios_app),
                "--platform", "ios",
                "--app-store",
                "--entitlements", str(ROOT / "Textream/TextreamiOS/TextreamiOS.entitlements"),
                "--require-privacy-reason", "NSPrivacyAccessedAPICategoryUserDefaults:CA92.1",
                "--require-privacy-reason", "NSPrivacyAccessedAPICategorySystemBootTime:35F9.1",
                "--require-privacy-reason", "NSPrivacyAccessedAPICategoryDiskSpace:E174.1",
                "--require-privacy-reason", "NSPrivacyAccessedAPICategoryDiskSpace:85F4.1",
                "--require-privacy-reason", "NSPrivacyAccessedAPICategoryFileTimestamp:C617.1",
                "--json",
            ]
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertTrue(json.loads(res.stdout)["passed"])

    def test_forbidden_gpl_luxtts_and_espeak_resources_rejected(self) -> None:
        app = _make_macos_bundle(self.root / "gpl", privacy_plist=self.macos_privacy)
        bad_bundle = app / "Contents" / "Resources" / "FluidAudio_LuxTtsG2pResources.bundle"
        bad_bundle.mkdir(parents=True)
        (bad_bundle / "luxtts_en_us_lexicon.tsv.zz").write_bytes(b"gpl")
        espeak_dir = app / "Contents" / "Resources" / "espeak-ng-data"
        espeak_dir.mkdir(parents=True)
        (espeak_dir / "phontab").write_bytes(b"gpl")

        result = vbc.verify_bundle(app, platform="macos")
        self.assertFalse(result.passed)
        joined = "\n".join(result.errors)
        self.assertIn("FluidAudio_LuxTtsG2pResources.bundle", joined)
        self.assertIn("luxtts_en_us_lexicon.tsv.zz", joined)
        self.assertIn("espeak-ng-data", joined)

    def test_privacy_manifest_validation_catches_missing_tracking_and_reasons(self) -> None:
        # Missing PrivacyInfo.xcprivacy
        app_missing = _make_macos_bundle(self.root / "no_priv", privacy_plist=None)
        res_missing = vbc.verify_bundle(app_missing, platform="macos")
        self.assertFalse(res_missing.passed)
        self.assertTrue(any("Missing required privacy manifest" in e for e in res_missing.errors))

        # Tracking enabled + collected data + missing required reason
        bad_privacy = plistlib.dumps(
            {
                "NSPrivacyTracking": True,
                "NSPrivacyCollectedDataTypes": [{"NSPrivacyCollectedDataType": "AudioData"}],
                "NSPrivacyTrackingDomains": ["tracker.example.invalid"],
                "NSPrivacyAccessedAPITypes": [],
            }
        )
        app_bad = _make_macos_bundle(self.root / "bad_priv", privacy_plist=bad_privacy)
        res_bad = vbc.verify_bundle(
            app_bad,
            platform="macos",
            required_privacy_reasons=[("NSPrivacyAccessedAPICategoryDiskSpace", "E174.1")],
        )
        self.assertFalse(res_bad.passed)
        joined = "\n".join(res_bad.errors)
        self.assertIn("NSPrivacyTracking = false", joined)
        self.assertIn("NSPrivacyCollectedDataTypes", joined)
        self.assertIn("NSPrivacyTrackingDomains", joined)
        self.assertIn("NSPrivacyAccessedAPICategoryDiskSpace:E174.1", joined)

    def test_macos_app_store_rejects_sparkle_framework_keys_and_linkage(self) -> None:
        bin_dir = self._install_tool_shims()
        app = _make_macos_bundle(
            self.root / "sparkle_leak",
            privacy_plist=self.macos_privacy,
            include_sparkle=True,
            info_plist={
                "CFBundleIdentifier": "com.playbookinteractivemediallc.app",
                "SUFeedURL": "https://example.invalid/appcast.xml",
                "SUPublicEDKey": "abc123",
            },
        )
        res = self._run_cli(
            ["--app-bundle", str(app), "--platform", "macos", "--app-store", "--json"],
            bin_dir=bin_dir,
            otool_output="@rpath/Sparkle.framework/Versions/B/Sparkle",
        )
        self.assertEqual(res.returncode, 1)
        payload = json.loads(res.stdout)
        joined = "\n".join(payload["errors"])
        self.assertIn("Sparkle.framework", joined)
        self.assertIn("SUFeedURL", joined)
        self.assertIn("SUPublicEDKey", joined)
        self.assertIn("must not link Sparkle", joined)

    def test_entitlements_audit_blocks_forbidden_keys_and_missing_sandbox(self) -> None:
        bin_dir = self._install_tool_shims()
        app = _make_macos_bundle(self.root / "ent_app", privacy_plist=self.macos_privacy)
        bad_ent = self.root / "bad.entitlements"
        bad_ent.write_bytes(
            plistlib.dumps(
                {
                    "com.apple.security.cs.allow-jit": True,
                    "com.apple.developer.background-tasks.continued-processing.inference": True,
                    "com.apple.security.app-sandbox": False,
                }
            )
        )
        ok_ent = self.root / "allow.entitlements"
        ok_ent.write_bytes(
            plistlib.dumps(
                {
                    "com.apple.security.app-sandbox": True,
                    "com.apple.developer.background-tasks.continued-processing.inference": True,
                }
            )
        )
        with mock.patch.dict(
            os.environ,
            self._shim_env(bin_dir, otool_output="/usr/lib/libSystem.B.dylib"),
        ):
            res = vbc.verify_bundle(app, platform="macos", app_store=True, entitlements_path=bad_ent)
            self.assertFalse(res.passed)
            self.assertEqual(res.warnings, [])
            self.assertEqual(len(res.errors), 3, res.errors)
            joined = "\n".join(res.errors)
            self.assertIn("com.apple.security.cs.allow-jit", joined)
            self.assertIn("com.apple.developer.background-tasks.continued-processing.inference", joined)
            self.assertIn("com.apple.security.app-sandbox", joined)

            # Explicitly allowlisted key is permitted
            res_allow = vbc.verify_bundle(
                app,
                platform="macos",
                app_store=True,
                entitlements_path=ok_ent,
                allow_entitlements={"com.apple.developer.background-tasks.continued-processing.inference"},
            )
            self.assertTrue(res_allow.passed, res_allow.errors)
            self.assertEqual(res_allow.warnings, [])

    def test_macos_app_store_rejects_non_macho_binary_in_macos_dir(self) -> None:
        bin_dir = self._install_tool_shims()
        app = _make_macos_bundle(self.root / "non_macho_app", privacy_plist=self.macos_privacy)
        (app / "Contents" / "MacOS" / "Dante").unlink()
        (app / "Contents" / "MacOS" / "Dante.txt").write_text("not a Mach-O binary", encoding="utf-8")
        # Include an unrelated non-Sparkle Mach-O under Contents/Frameworks to prove
        # verification enforces a Mach-O executable specifically inside Contents/MacOS.
        helper = app / "Contents" / "Frameworks" / "Helper.framework" / "Versions" / "A" / "Helper"
        helper.parent.mkdir(parents=True, exist_ok=True)
        helper.write_text("arm64 x86_64", encoding="utf-8")

        res = self._run_cli(
            ["--app-bundle", str(app), "--platform", "macos", "--app-store", "--json"],
            bin_dir=bin_dir,
            otool_output="/usr/lib/libSystem.B.dylib",
        )
        self.assertEqual(res.returncode, 1)
        payload = json.loads(res.stdout)
        self.assertFalse(payload["passed"])
        self.assertEqual(payload["warnings"], [])
        self.assertEqual(
            payload["errors"],
            ["No Mach-O executable binaries found inside Contents/MacOS for Sparkle link check."],
        )

    def test_require_universal_catches_single_arch_macho_straggler(self) -> None:
        bin_dir = self._install_tool_shims()
        app = _make_macos_bundle(self.root / "uni_fail", privacy_plist=self.macos_privacy)
        neutral = app / "Contents" / "Frameworks" / "ThirdParty.framework" / "Versions" / "A" / "ThirdParty"
        neutral.parent.mkdir(parents=True, exist_ok=True)
        neutral.write_text("arm64", encoding="utf-8")

        res = self._run_cli(
            ["--app-bundle", str(app), "--platform", "macos", "--require-universal", "--json"],
            bin_dir=bin_dir,
        )
        self.assertEqual(res.returncode, 1)
        payload = json.loads(res.stdout)
        self.assertTrue(any("Non-universal Mach-O binary" in e and "ThirdParty" in e for e in payload["errors"]))

    def test_require_arch_arm64_accepts_arm64_only_and_rejects_x86_only(self) -> None:
        bin_dir = self._install_tool_shims()
        app_arm = _make_macos_bundle(self.root / "arm64_ok", privacy_plist=self.macos_privacy)
        (app_arm / "Contents" / "MacOS" / "Dante").write_text("arm64", encoding="utf-8")

        res_ok = self._run_cli(
            ["--app-bundle", str(app_arm), "--platform", "macos", "--require-arch", "arm64", "--json"],
            bin_dir=bin_dir,
        )
        self.assertEqual(res_ok.returncode, 0, res_ok.stdout + res_ok.stderr)
        payload_ok = json.loads(res_ok.stdout)
        self.assertTrue(payload_ok["passed"])
        self.assertIn("macho_archs", payload_ok["checks_run"])

        (app_arm / "Contents" / "MacOS" / "Dante").write_text("x86_64", encoding="utf-8")
        res_fail = self._run_cli(
            ["--app-bundle", str(app_arm), "--platform", "macos", "--require-arch", "arm64", "--json"],
            bin_dir=bin_dir,
        )
        self.assertEqual(res_fail.returncode, 1)
        payload_fail = json.loads(res_fail.stdout)
        self.assertFalse(payload_fail["passed"])
        self.assertTrue(any("missing [arm64]" in e for e in payload_fail["errors"]))

        res_empty = self._run_cli(
            ["--app-bundle", str(app_arm), "--platform", "macos", "--require-arch", "   "],
            bin_dir=bin_dir,
        )
        self.assertEqual(res_empty.returncode, 2)

    def test_edge_cases_macho_path_missing_macos_dir_debug_entitlement_and_cli_exit_2(self) -> None:
        bin_dir = self._install_tool_shims()

        # 1. Bundle path containing "Mach-O" must NOT misclassify .plist/.xcprivacy as Mach-O
        macho_named_parent = self.root / "Mach-O-build-dir"
        app_macho_path = _make_macos_bundle(macho_named_parent, privacy_plist=self.macos_privacy)
        res_path = self._run_cli(
            ["--app-bundle", str(app_macho_path), "--platform", "macos", "--require-universal", "--json"],
            bin_dir=bin_dir,
        )
        self.assertEqual(res_path.returncode, 0, res_path.stdout + res_path.stderr)

        # 2. Mac App Store bundle missing Contents/MacOS must fail closed
        app_no_bin = _make_macos_bundle(self.root / "no_macos_bin", privacy_plist=self.macos_privacy)
        shutil.rmtree(app_no_bin / "Contents" / "MacOS")
        res_no_bin = self._run_cli(
            ["--app-bundle", str(app_no_bin), "--platform", "macos", "--app-store", "--json"],
            bin_dir=bin_dir,
        )
        self.assertEqual(res_no_bin.returncode, 1)
        self.assertTrue(any("Contents/MacOS" in e for e in json.loads(res_no_bin.stdout)["errors"]))

        # 3. Debug entitlement get-task-allow rejected
        debug_ent = self.root / "debug.entitlements"
        debug_ent.write_bytes(plistlib.dumps({"com.apple.security.get-task-allow": True}))
        res_dbg = vbc.verify_bundle(app_macho_path, platform="macos", entitlements_path=debug_ent)
        self.assertFalse(res_dbg.passed)
        self.assertTrue(any("com.apple.security.get-task-allow" in e for e in res_dbg.errors))

        # 4. Corrupt PrivacyInfo.xcprivacy rejected cleanly
        app_corrupt = _make_macos_bundle(self.root / "corrupt", privacy_plist=b"not-a-valid-plist")
        res_corrupt = vbc.verify_bundle(app_corrupt, platform="macos")
        self.assertFalse(res_corrupt.passed)
        self.assertTrue(any("Invalid plist" in e for e in res_corrupt.errors))

        # 5. Missing bundle directory fails cleanly; invalid --require-privacy-reason returns exit 2
        res_missing = vbc.verify_bundle(self.root / "does-not-exist.app", platform="macos")
        self.assertFalse(res_missing.passed)
        res_bad_arg = self._run_cli(
            [
                "--app-bundle", str(app_macho_path),
                "--platform", "macos",
                "--require-privacy-reason", "MISSING_COLON",
            ]
        )
        self.assertEqual(res_bad_arg.returncode, 2)

    def test_darwin_require_signed_entitlements_fail_closed_and_unsigned_no_warnings(self) -> None:
        app = _make_macos_bundle(self.root / "darwin_signed", privacy_plist=self.macos_privacy)

        # Without --require-signed on darwin, unsigned test bundles emit zero spurious warnings.
        with mock.patch.object(vbc.sys, "platform", "darwin"):
            res_unsigned = vbc.verify_bundle(app, platform="macos", require_signed=False)
            self.assertTrue(res_unsigned.passed, res_unsigned.errors)
            self.assertEqual(res_unsigned.warnings, [])
            self.assertNotIn("embedded_codesign_entitlements", res_unsigned.checks_run)

        real_which = shutil.which
        real_run = subprocess.run

        def _mock_codesign(proc: mock.Mock) -> tuple[mock.MagicMock, mock.MagicMock]:
            def _which(name: str, *args: object, **kwargs: object) -> str | None:
                if name in {"codesign", "otool"}:
                    return f"/usr/bin/{name}"
                return real_which(name, *args, **kwargs)  # type: ignore[arg-type]

            def _run(cmd: list[str], *args: object, **kwargs: object) -> object:
                if cmd and Path(cmd[0]).name == "codesign":
                    return proc
                if cmd and Path(cmd[0]).name == "otool":
                    return mock.Mock(returncode=0, stdout="", stderr="")
                if cmd and Path(cmd[0]).name == "file":
                    target = str(cmd[-1])
                    if target.endswith("/Contents/MacOS/Dante"):
                        return mock.Mock(returncode=0, stdout="Mach-O universal binary", stderr="")
                    return mock.Mock(returncode=0, stdout="ASCII text", stderr="")
                return real_run(cmd, *args, **kwargs)  # type: ignore[call-overload]

            return mock.MagicMock(side_effect=_which), mock.MagicMock(side_effect=_run)

        # With --require-signed on darwin, missing/empty codesign entitlements MUST fail closed.
        empty_proc = mock.Mock(returncode=1, stdout=b"", stderr=b"code object is not signed")
        which_fn, run_fn = _mock_codesign(empty_proc)
        with (
            mock.patch.object(vbc.sys, "platform", "darwin"),
            mock.patch.object(vbc.shutil, "which", which_fn),
            mock.patch.object(vbc.subprocess, "run", run_fn),
        ):
            res_missing_sig = vbc.verify_bundle(app, platform="macos", require_signed=True)
            self.assertFalse(res_missing_sig.passed)
            self.assertIn("embedded_codesign_entitlements", res_missing_sig.checks_run)
            self.assertTrue(any("--require-signed" in e for e in res_missing_sig.errors), res_missing_sig.errors)

        # With --require-signed --app-store on darwin, forbidden embedded entitlement or missing app-sandbox fails closed.
        bad_plist = plistlib.dumps(
            {
                "com.apple.security.app-sandbox": False,
                "com.apple.security.cs.allow-jit": True,
            }
        )
        bad_proc = mock.Mock(returncode=0, stdout=bad_plist, stderr=b"")
        which_fn, run_fn = _mock_codesign(bad_proc)
        with (
            mock.patch.object(vbc.sys, "platform", "darwin"),
            mock.patch.object(vbc.shutil, "which", which_fn),
            mock.patch.object(vbc.subprocess, "run", run_fn),
        ):
            res_bad_sig = vbc.verify_bundle(app, platform="macos", app_store=True, require_signed=True)
            self.assertFalse(res_bad_sig.passed)
            joined = "\n".join(res_bad_sig.errors)
            self.assertIn("com.apple.security.cs.allow-jit", joined)
            self.assertIn("com.apple.security.app-sandbox", joined)

        # Signed Mac App Store bundle with app-sandbox = true passes with zero warnings.
        good_plist = plistlib.dumps({"com.apple.security.app-sandbox": True})
        good_proc = mock.Mock(returncode=0, stdout=good_plist, stderr=b"")
        which_fn, run_fn = _mock_codesign(good_proc)
        with (
            mock.patch.object(vbc.sys, "platform", "darwin"),
            mock.patch.object(vbc.shutil, "which", which_fn),
            mock.patch.object(vbc.subprocess, "run", run_fn),
        ):
            res_good_sig = vbc.verify_bundle(app, platform="macos", app_store=True, require_signed=True)
            self.assertTrue(res_good_sig.passed, res_good_sig.errors)
            self.assertEqual(res_good_sig.warnings, [])

        # Signed Developer ID bundle (app_store=False) using real Textream-DeveloperID.entitlements passes without app-sandbox.
        dev_id_entitlements = (ROOT / "Textream" / "Textream" / "Textream-DeveloperID.entitlements").read_bytes()
        dev_id_proc = mock.Mock(returncode=0, stdout=dev_id_entitlements, stderr=b"")
        which_fn, run_fn = _mock_codesign(dev_id_proc)
        with (
            mock.patch.object(vbc.sys, "platform", "darwin"),
            mock.patch.object(vbc.shutil, "which", which_fn),
            mock.patch.object(vbc.subprocess, "run", run_fn),
        ):
            res_dev_id = vbc.verify_bundle(app, platform="macos", app_store=False, require_signed=True)
            self.assertTrue(res_dev_id.passed, res_dev_id.errors)
            self.assertEqual(res_dev_id.warnings, [])

        # Signed Developer ID bundle still fails closed if a forbidden entitlement (allow-jit) is embedded.
        dev_id_bad_plist = plistlib.dumps(
            {
                "com.apple.security.device.audio-input": True,
                "com.apple.security.cs.allow-jit": True,
            }
        )
        dev_id_bad_proc = mock.Mock(returncode=0, stdout=dev_id_bad_plist, stderr=b"")
        which_fn, run_fn = _mock_codesign(dev_id_bad_proc)
        with (
            mock.patch.object(vbc.sys, "platform", "darwin"),
            mock.patch.object(vbc.shutil, "which", which_fn),
            mock.patch.object(vbc.subprocess, "run", run_fn),
        ):
            res_dev_id_bad = vbc.verify_bundle(app, platform="macos", app_store=False, require_signed=True)
            self.assertFalse(res_dev_id_bad.passed)
            self.assertTrue(
                any("com.apple.security.cs.allow-jit" in e for e in res_dev_id_bad.errors),
                res_dev_id_bad.errors,
            )


if __name__ == "__main__":
    unittest.main()
