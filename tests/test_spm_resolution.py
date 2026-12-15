"""Unit tests for resilient SwiftPM resolution, caching, and CI workflow wiring."""
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
RESOLVE_SCRIPT = ROOT / "Textream/scripts/resolve-spm.sh"
BUILD_SCRIPT = ROOT / "Textream/build.sh"

try:
    from tests.test_release_signing import MOCK as RELEASE_MOCK
except ImportError:
    from test_release_signing import MOCK as RELEASE_MOCK

MOCK_XCODEBUILD = r'''
import json, os, pathlib, sys

args = sys.argv[1:]
state_file = pathlib.Path(os.environ["STATE_FILE"])
state = json.loads(state_file.read_text()) if state_file.exists() else {"attempts": 0, "calls": [], "sleeps": []}
state["attempts"] += 1
attempt = state["attempts"]

spm_dir = None
if "-clonedSourcePackagesDirPath" in args:
    spm_dir = args[args.index("-clonedSourcePackagesDirPath") + 1]

sentinel_present = bool(spm_dir and (pathlib.Path(spm_dir) / "corrupt-cache.marker").exists())
state["calls"].append({
    "attempt": attempt,
    "args": args,
    "sentinel_present": sentinel_present,
})
state_file.write_text(json.dumps(state))

fail_until = int(os.environ.get("FAIL_UNTIL", "0"))
fail_code = int(os.environ.get("FAIL_CODE", "74"))
fail_if_sentinel = os.environ.get("FAIL_IF_SENTINEL") == "1"

if fail_if_sentinel and sentinel_present:
    sys.stderr.write("xcodebuild: error: Could not resolve package dependencies: corrupt workspace-state.json\n")
    sys.exit(fail_code)

if attempt <= fail_until:
    sys.stderr.write(
        "xcodebuild: error: Could not resolve package dependencies:\n"
        "  failed downloading 'https://github.com/handy-computer/transcribe.cpp/releases/download/v0.2.3/TranscribeCpp.xcframework.zip' "
        "which is required by binary target 'CTranscribe': downloadError(\"The request timed out.\")\n"
    )
    sys.exit(fail_code)

if spm_dir:
    artifact = pathlib.Path(spm_dir) / "artifacts/transcribecpp/CTranscribe/TranscribeCpp.xcframework"
    artifact.mkdir(parents=True, exist_ok=True)
    (artifact / "Info.plist").write_text("<plist/>")
print("Resolved source packages:\n  TranscribeCpp: local")
'''

MOCK_SWIFT = r'''
import json, os, pathlib, sys

args = sys.argv[1:]
state_file = pathlib.Path(os.environ["STATE_FILE"])
state = json.loads(state_file.read_text()) if state_file.exists() else {"attempts": 0, "calls": [], "sleeps": []}
state["attempts"] += 1
attempt = state["attempts"]

pkg_dir = args[args.index("--package-path") + 1] if "--package-path" in args else None
cache_dir = args[args.index("--cache-path") + 1] if "--cache-path" in args else None

pkg_marker = bool(pkg_dir and (pathlib.Path(pkg_dir) / ".build/artifacts/corrupt.marker").exists())
ws_marker = bool(pkg_dir and (pathlib.Path(pkg_dir) / ".build/workspace-state.json").exists())
cache_marker = bool(cache_dir and (pathlib.Path(cache_dir) / "artifacts/corrupt.zip").exists())

state["calls"].append({
    "attempt": attempt,
    "args": args,
    "pkg_marker": pkg_marker,
    "ws_marker": ws_marker,
    "cache_marker": cache_marker,
})
state_file.write_text(json.dumps(state))

fail_until = int(os.environ.get("FAIL_UNTIL", "0"))
fail_code = int(os.environ.get("FAIL_CODE", "1"))
fail_if_sentinel = os.environ.get("FAIL_IF_SENTINEL") == "1"

if fail_if_sentinel and (pkg_marker or ws_marker or cache_marker):
    sys.stderr.write("error: failed downloading binary target: badResponseStatusCode(618)\n")
    sys.exit(fail_code)

if attempt <= fail_until:
    sys.stderr.write(
        "error: failed downloading 'https://github.com/handy-computer/transcribe.cpp/releases/download/v0.2.3/TranscribeCpp.xcframework.zip' "
        "which is required by binary target 'CTranscribe': badResponseStatusCode(618)\n"
    )
    sys.exit(fail_code)

if pkg_dir:
    artifact = pathlib.Path(pkg_dir) / ".build/artifacts/transcribecpp/CTranscribe"
    artifact.mkdir(parents=True, exist_ok=True)
print("Resolved SwiftPM package dependencies")
'''

MOCK_SLEEP = r'''
import json, os, pathlib, sys

state_file = pathlib.Path(os.environ["STATE_FILE"])
state = json.loads(state_file.read_text()) if state_file.exists() else {"attempts": 0, "calls": [], "sleeps": []}
state.setdefault("sleeps", []).append(sys.argv[1:])
state_file.write_text(json.dumps(state))
'''


class SwiftPMResolutionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="dante spm ")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.state_file = self.root / "state.json"

        xcodebuild = self.bin / "xcodebuild"
        xcodebuild.write_text(f"#!{sys.executable}\n" + MOCK_XCODEBUILD)
        xcodebuild.chmod(0o755)

        swift_bin = self.bin / "swift"
        swift_bin.write_text(f"#!{sys.executable}\n" + MOCK_SWIFT)
        swift_bin.chmod(0o755)

        sleep_bin = self.bin / "sleep"
        sleep_bin.write_text(f"#!{sys.executable}\n" + MOCK_SLEEP)
        sleep_bin.chmod(0o755)

        self.spm_dir = self.root / "spm source packages"
        self.cache_dir = self.root / "spm cli cache"
        self.home_dir = self.root / "home"
        self.home_dir.mkdir()
        self.env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "STATE_FILE": str(self.state_file),
            "HOME": str(self.home_dir),
        }

    def run_resolve(self, *args, **extra_env):
        cmd = ["/bin/bash", str(RESOLVE_SCRIPT), *args]
        result = subprocess.run(cmd, env=self.env | extra_env, text=True, capture_output=True)
        state = (
            json.loads(self.state_file.read_text())
            if self.state_file.exists()
            else {"attempts": 0, "calls": [], "sleeps": []}
        )
        return result, state

    def test_script_is_executable(self):
        mode = RESOLVE_SCRIPT.stat().st_mode
        self.assertTrue(bool(mode & stat.S_IXUSR), "resolve-spm.sh must be executable")

    def test_succeeds_first_attempt_with_spaces_in_paths(self):
        project = self.root / "My Project/Textream.xcodeproj"
        project.mkdir(parents=True)
        result, state = self.run_resolve(
            "--project", str(project),
            "--scheme", "TextreamiOS",
            "--source-packages-dir", str(self.spm_dir),
            "--initial-delay", "0",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state["attempts"], 1)
        self.assertEqual(
            state["calls"][0]["args"],
            [
                "-resolvePackageDependencies",
                "-project", str(project),
                "-scheme", "TextreamiOS",
                "-clonedSourcePackagesDirPath", str(self.spm_dir),
            ],
        )
        self.assertTrue((self.spm_dir / "artifacts/transcribecpp/CTranscribe/TranscribeCpp.xcframework/Info.plist").exists())

    def test_retries_transient_download_timeout_with_exponential_backoff_and_clamping(self):
        result, state = self.run_resolve(
            "--scheme", "TextreamiOS",
            "--source-packages-dir", str(self.spm_dir),
            "--max-attempts", "5",
            "--initial-delay", "08",
            "--max-delay", "20",
            FAIL_UNTIL="3",
            FAIL_CODE="74",
            GITHUB_ACTIONS="true",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state["attempts"], 4)
        self.assertEqual(state["sleeps"], [["8"], ["16"], ["20"]])
        self.assertIn("::warning::", result.stdout)
        self.assertIn("Resolved SwiftPM dependencies on attempt 4/5", result.stdout)

    def test_clamps_initial_delay_when_greater_than_max_delay(self):
        result, state = self.run_resolve(
            "--scheme", "TextreamiOS",
            "--source-packages-dir", str(self.spm_dir),
            "--max-attempts", "3",
            "--initial-delay", "30",
            "--max-delay", "10",
            FAIL_UNTIL="1",
            FAIL_CODE="74",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state["attempts"], 2)
        self.assertEqual(state["sleeps"], [["10"]])

    def test_supports_environment_variable_configuration(self):
        result, state = self.run_resolve(
            "--scheme", "Textream",
            SPM_SOURCE_PACKAGES_DIR=str(self.spm_dir),
            SPM_RESOLVE_MAX_ATTEMPTS="3",
            SPM_RESOLVE_INITIAL_DELAY="04",
            SPM_RESOLVE_MAX_DELAY="09",
            FAIL_UNTIL="2",
            FAIL_CODE="74",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state["attempts"], 3)
        self.assertEqual(state["sleeps"], [["4"], ["8"]])

    def test_resets_corrupt_cache_after_second_failure_and_recovers(self):
        self.spm_dir.mkdir(parents=True)
        marker = self.spm_dir / "corrupt-cache.marker"
        marker.write_text("stale")

        result, state = self.run_resolve(
            "--scheme", "TextreamiOS",
            "--source-packages-dir", str(self.spm_dir),
            "--max-attempts", "4",
            "--initial-delay", "0",
            FAIL_IF_SENTINEL="1",
            FAIL_CODE="74",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state["attempts"], 3)
        self.assertTrue(state["calls"][0]["sentinel_present"])
        self.assertTrue(state["calls"][1]["sentinel_present"])
        self.assertFalse(state["calls"][2]["sentinel_present"])
        self.assertFalse(marker.exists())

    def test_resets_corrupt_cache_when_max_attempts_is_two(self):
        self.spm_dir.mkdir(parents=True)
        marker = self.spm_dir / "corrupt-cache.marker"
        marker.write_text("stale")

        result, state = self.run_resolve(
            "--scheme", "Textream",
            "--source-packages-dir", str(self.spm_dir),
            "--max-attempts", "2",
            "--initial-delay", "0",
            FAIL_IF_SENTINEL="1",
            FAIL_CODE="74",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state["attempts"], 2)
        self.assertTrue(state["calls"][0]["sentinel_present"])
        self.assertFalse(state["calls"][1]["sentinel_present"])

    def test_exhausted_retries_propagate_xcodebuild_exit_code(self):
        result, state = self.run_resolve(
            "--scheme", "TextreamiOS",
            "--source-packages-dir", str(self.spm_dir),
            "--max-attempts", "3",
            "--initial-delay", "0",
            FAIL_UNTIL="10",
            FAIL_CODE="74",
            GITHUB_ACTIONS="true",
        )
        self.assertEqual(result.returncode, 74)
        self.assertEqual(state["attempts"], 3)
        self.assertIn("::error::", result.stdout)
        self.assertIn("failed for scheme 'TextreamiOS' after 3 attempts", result.stderr)

    def test_rejects_invalid_arguments_and_unsafe_paths(self):
        cases = [
            (["--source-packages-dir", str(self.spm_dir)], "missing scheme"),
            (["--project", str(self.root / "Missing.xcodeproj"), "--scheme", "TextreamiOS", "--source-packages-dir", str(self.spm_dir)], "missing project"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", "/"], "root dir"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", "/tmp"], "/tmp dir"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", "/private/tmp"], "/private/tmp dir"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", "/private/var"], "/private/var dir"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", "//tmp"], "double-slash /tmp"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", "//foo"], "double-slash top-level"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", "/foo"], "top-level dir"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", "."], "dot dir"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", "/./tmp"], "interior dot segment"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", "/tmp/../tmp"], "interior dotdot segment"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", "../sibling"], "leading dotdot segment"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", "-weird"], "leading hyphen"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", str(self.home_dir)], "HOME dir"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", f"{self.home_dir}/../{self.home_dir.name}"], "HOME traversal"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", str(self.spm_dir), "--max-attempts", "0"], "zero attempts"),
            (["--scheme", "TextreamiOS", "--source-packages-dir", str(self.spm_dir), "--initial-delay", "abc"], "non-int delay"),
            (["--scheme", "TextreamiOS", "--bogus-flag"], "unknown flag"),
        ]
        for args, label in cases:
            with self.subTest(case=label):
                result, state = self.run_resolve(*args)
                self.assertEqual(result.returncode, 2, f"{label}: stdout={result.stdout} stderr={result.stderr}")
                self.assertEqual(state["attempts"], 0)

    def _run_build_sh(self, extra_env=None):
        temp_bin = self.root / "release-bin"
        temp_bin.mkdir(exist_ok=True)
        shim = temp_bin / "mock"
        shim.write_text(f"#!{sys.executable}\n" + RELEASE_MOCK)
        shim.chmod(0o755)
        for name in ("xcodebuild", "file", "lipo", "codesign", "xattr", "ditto", "hdiutil", "xcrun", "spctl", "security"):
            target = temp_bin / name
            if not target.exists():
                target.symlink_to(shim)

        build_copy = self.root / "build.sh"
        shutil.copyfile(BUILD_SCRIPT, build_copy)
        event_log = self.root / "release-events.jsonl"
        event_log.unlink(missing_ok=True)
        env = {
            "PATH": f"{temp_bin}:{os.environ['PATH']}",
            "EVENT_LOG": str(event_log),
        }
        if extra_env:
            env.update(extra_env)
        result = subprocess.run(["/bin/bash", str(build_copy)], env=env, text=True, capture_output=True)
        events = [json.loads(line) for line in event_log.read_text().splitlines()] if event_log.exists() else []
        return result, events

    def test_build_sh_forwards_spm_source_packages_dir_when_set(self):
        for build_archs, expected_count in ((None, 1), ("universal", 2)):
            with self.subTest(build_archs=build_archs or "default"):
                extra = {"SPM_SOURCE_PACKAGES_DIR": str(self.spm_dir)}
                if build_archs:
                    extra["BUILD_ARCHS"] = build_archs
                result, events = self._run_build_sh(extra)
                self.assertEqual(result.returncode, 0, result.stderr)
                archives = [e for e in events if e[:2] == ["xcodebuild", "archive"]]
                self.assertEqual(len(archives), expected_count)
                for archive_cmd in archives:
                    self.assertNotIn("", archive_cmd)
                    self.assertIn("-clonedSourcePackagesDirPath", archive_cmd)
                    idx = archive_cmd.index("-clonedSourcePackagesDirPath")
                    self.assertEqual(archive_cmd[idx + 1], str(self.spm_dir))

    def test_build_sh_omits_spm_flag_and_empty_args_when_unset_or_empty(self):
        for label, extra in (("unset", {}), ("empty", {"SPM_SOURCE_PACKAGES_DIR": ""})):
            with self.subTest(mode=label):
                result, events = self._run_build_sh(extra)
                self.assertEqual(result.returncode, 0, result.stderr)
                archives = [e for e in events if e[:2] == ["xcodebuild", "archive"]]
                self.assertEqual(len(archives), 1)
                for archive_cmd in archives:
                    self.assertNotIn("-clonedSourcePackagesDirPath", archive_cmd)
                    self.assertNotIn("", archive_cmd)

    def test_package_path_mode_resolves_and_retries_http_618_with_full_cache_reset(self):
        pkg = self.root / "My Swift Package"
        pkg.mkdir(parents=True)
        (pkg / "Package.swift").write_text("// swift-tools-version: 5.9\n")

        # Seed corrupt markers across .build (artifacts, checkouts, workspace-state) and --cache-path (artifacts, repositories, manifests).
        pkg_marker = pkg / ".build/artifacts/corrupt.marker"
        pkg_marker.parent.mkdir(parents=True, exist_ok=True)
        pkg_marker.write_text("bad")
        checkout_marker = pkg / ".build/checkouts/corrupt.swift"
        checkout_marker.parent.mkdir(parents=True, exist_ok=True)
        checkout_marker.write_text("bad")
        ws_marker = pkg / ".build/workspace-state.json"
        ws_marker.write_text("{corrupt")
        cache_marker = self.cache_dir / "artifacts/corrupt.zip"
        cache_marker.parent.mkdir(parents=True, exist_ok=True)
        cache_marker.write_text("bad")
        repo_marker = self.cache_dir / "repositories/corrupt.git"
        repo_marker.parent.mkdir(parents=True, exist_ok=True)
        repo_marker.write_text("bad")
        manifest_marker = self.cache_dir / "manifests/manifest.db"
        manifest_marker.parent.mkdir(parents=True, exist_ok=True)
        manifest_marker.write_text("bad")

        result, state = self.run_resolve(
            "--package-path", str(pkg),
            "--cache-path", str(self.cache_dir),
            "--max-attempts", "4",
            "--initial-delay", "2",
            "--max-delay", "10",
            FAIL_IF_SENTINEL="1",
            FAIL_CODE="1",
            GITHUB_ACTIONS="true",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state["attempts"], 3)
        self.assertEqual(state["sleeps"], [["2"], ["4"]])
        self.assertEqual(
            state["calls"][0]["args"],
            ["package", "resolve", "--package-path", str(pkg), "--cache-path", str(self.cache_dir)],
        )
        self.assertTrue(state["calls"][0]["pkg_marker"])
        self.assertTrue(state["calls"][0]["ws_marker"])
        self.assertTrue(state["calls"][0]["cache_marker"])
        self.assertFalse(state["calls"][2]["pkg_marker"])
        self.assertFalse(state["calls"][2]["ws_marker"])
        self.assertFalse(state["calls"][2]["cache_marker"])
        self.assertIn("::warning::", result.stdout)
        for p in (pkg_marker, checkout_marker, ws_marker, cache_marker, repo_marker, manifest_marker):
            self.assertFalse(p.exists(), f"Expected {p} to be cleared on retry self-heal")
        self.assertTrue(self.cache_dir.is_dir(), "Expected cache_dir to be recreated before retry")

    def test_package_path_mode_without_cache_path_with_env_and_exhaustion(self):
        pkg = self.root / "StandalonePkg"
        pkg.mkdir(parents=True)
        (pkg / "Package.swift").write_text("// swift-tools-version: 5.9\n")

        # 1) Without --cache-path or SPM_CACHE_PATH: omits --cache-path flag.
        result, state = self.run_resolve(
            "--package-path", str(pkg),
            "--max-attempts", "2",
            "--initial-delay", "0",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(state["attempts"], 1)
        self.assertEqual(state["calls"][0]["args"], ["package", "resolve", "--package-path", str(pkg)])

        # 2) With SPM_CACHE_PATH env var and exhausted retries: propagates exit code and emits ::error::.
        self.state_file.unlink(missing_ok=True)
        result, state = self.run_resolve(
            "--package-path", str(pkg),
            "--max-attempts", "2",
            "--initial-delay", "0",
            SPM_CACHE_PATH=str(self.cache_dir),
            FAIL_UNTIL="5",
            FAIL_CODE="1",
            GITHUB_ACTIONS="true",
        )
        self.assertEqual(result.returncode, 1)
        self.assertEqual(state["attempts"], 2)
        self.assertEqual(
            state["calls"][0]["args"],
            ["package", "resolve", "--package-path", str(pkg), "--cache-path", str(self.cache_dir)],
        )
        self.assertIn("::error::", result.stdout)
        self.assertIn("after 2 attempts", result.stderr)

    def test_package_path_mode_rejects_invalid_combinations_and_unsafe_cache_paths(self):
        pkg = self.root / "ValidPkg"
        pkg.mkdir()
        (pkg / "Package.swift").write_text("// swift-tools-version: 5.9\n")
        empty_dir = self.root / "NoManifest"
        empty_dir.mkdir()

        cases = [
            (["--package-path", str(pkg), "--scheme", "Textream", "--source-packages-dir", str(self.spm_dir)], "mutually exclusive"),
            (["--package-path", str(empty_dir)], "missing Package.swift"),
            (["--package-path", str(self.root / "MissingPkg")], "missing dir"),
            (["--package-path", str(pkg), "--cache-path", "/"], "root cache path"),
            (["--package-path", str(pkg), "--cache-path", "/tmp"], "/tmp cache path"),
            (["--package-path", str(pkg), "--cache-path", "../escape"], "dotdot cache path"),
            (["--package-path", str(pkg), "--cache-path", "-flag"], "leading hyphen cache path"),
        ]
        for args, label in cases:
            with self.subTest(case=label):
                result, state = self.run_resolve(*args)
                self.assertEqual(result.returncode, 2, f"{label}: stdout={result.stdout} stderr={result.stderr}")
                self.assertEqual(state["attempts"], 0)

    def test_workflows_wire_spm_cache_and_retry_script(self):
        workflows = [
            (ROOT / ".github/workflows/release.yml", 2, 4),
            (ROOT / ".github/workflows/capture-screenshots.yml", 2, 2),
            (ROOT / ".github/workflows/desktop-bench.yml", 2, 1),
            (ROOT / ".github/workflows/ci-apple.yml", 3, 6),
            (ROOT / ".github/workflows/ci-build-test.yml", 1, 4),
            (ROOT / ".github/workflows/ios-tests.yml", 1, 1),
        ]
        for wf_path, expected_resolve_calls, expected_cloned_flags in workflows:
            with self.subTest(workflow=wf_path.name):
                content = wf_path.read_text()
                self.assertRegex(content, r"uses: actions/cache@[0-9a-f]{40}")
                self.assertIn("path: ${{ runner.temp }}/spm-source-packages", content)
                self.assertIn("key: spm-v1-", content)
                self.assertIn("Textream/Vendor/**/Package.swift", content)
                self.assertIn("Textream/Vendor/**/Package@swift-6.2.swift", content)
                self.assertEqual(content.count("scripts/resolve-spm.sh"), expected_resolve_calls)
                self.assertEqual(
                    content.count('-clonedSourcePackagesDirPath "${{ runner.temp }}/spm-source-packages"'),
                    expected_cloned_flags,
                )

        # Ensure all Apple CI workflows target macos-26 consistently (no stale macos-15 runners)
        for wf_name in (
            "ci-apple.yml",
            "ci-build-test.yml",
            "ios-tests.yml",
            "desktop-bench.yml",
            "speech-tracking.yml",
            "release.yml",
            "capture-screenshots.yml",
        ):
            with self.subTest(macos_runner=wf_name):
                wf_text = (ROOT / ".github/workflows" / wf_name).read_text()
                self.assertIn("runs-on: macos-26", wf_text)
                self.assertNotIn("runs-on: macos-15", wf_text)

        # Speech-tracking workflows must cache SwiftPM CLI + extracted .build artifacts with Xcode version key and run Go unit tests
        for wf_name in ("ci-build-test.yml", "speech-tracking.yml"):
            with self.subTest(speech_tracking_cache=wf_name):
                wf_text = (ROOT / ".github/workflows" / wf_name).read_text()
                self.assertIn("${{ runner.temp }}/spm-cli-cache", wf_text)
                self.assertIn("benchmarks/speech-tracking/.build/artifacts", wf_text)
                self.assertIn("benchmarks/speech-tracking/.build/workspace-state.json", wf_text)
                self.assertIn("key: spm-cli-v1-${{ runner.os }}-${{ runner.arch }}-${{ steps.xcode.outputs.version }}-", wf_text)
                self.assertIn("SPM_CACHE_PATH: ${{ runner.temp }}/spm-cli-cache", wf_text)
                self.assertIn("go test -v -race run.go run_test.go", wf_text)

        ci_build_text = (ROOT / ".github/workflows/ci-build-test.yml").read_text()
        self.assertIn("go test -v -race run.go download_test.go", ci_build_text)

        release_text = (ROOT / ".github/workflows/release.yml").read_text()
        self.assertIn("SPM_SOURCE_PACKAGES_DIR: ${{ runner.temp }}/spm-source-packages", release_text)
        self.assertIn("tests/test_spm_resolution.py", release_text)
        self.assertIn("tests/test_bundle_compliance.py", release_text)
        self.assertIn("scripts/verify_bundle_compliance.py", release_text)
        self.assertIn("--retry-all-errors", release_text)
        self.assertIn("refusing to overwrite Sparkle feed history", release_text)

        ci_apple_text = (ROOT / ".github/workflows/ci-apple.yml").read_text()
        macos_ci_block = ci_apple_text.split("  macos-ci:", 1)[1].split("  ios-ci:", 1)[0]
        self.assertIn("runs-on: macos-26", macos_ci_block)
        self.assertIn(
            "python3 -B -m unittest tests/test_release_signing.py tests/test_spm_resolution.py "
            "tests/test_appcast_generator.py tests/test_bundle_compliance.py "
            "tests/test_synthesis_catalog_sync.py -v",
            macos_ci_block,
        )
        self.assertIn("scripts/verify_bundle_compliance.py", ci_apple_text)
        self.assertIn("ARCHS=arm64", ci_apple_text)
        self.assertNotIn("ARCHS=x86_64", ci_apple_text)
        self.assertIn("BUILD_ARCHS: 'arm64'", release_text)
        self.assertIn("DERIVED_DATA_PATH: ${{ runner.temp }}/xcode-derived-data", release_text)
        self.assertIn("--package-path Textream/Vendor/DanteSynthesisKit", ci_apple_text)
        self.assertIn("${{ runner.temp }}/spm-cli-dsk-cache", ci_apple_text)
        self.assertIn("Textream/Vendor/DanteSynthesisKit/.build/artifacts", ci_apple_text)
        self.assertIn("Textream/Vendor/DanteSynthesisKit/.build/checkouts", ci_apple_text)
        self.assertIn("key: spm-cli-dsk-v1-${{ runner.os }}-${{ runner.arch }}-${{ steps.xcode.outputs.version }}-", ci_apple_text)

        bench_text = (ROOT / ".github/workflows/desktop-bench.yml").read_text()
        self.assertIn("SPM_SOURCE_PACKAGES_DIR: ${{ runner.temp }}/spm-source-packages", bench_text)
        self.assertIn('SPM_SOURCE_PACKAGES_DIR="$BASE_SPM_DIR" go run run.go micro', bench_text)
        self.assertIn("spm-source-packages-base", bench_text)
        self.assertIn("gha-macos-26", bench_text)
        self.assertIn("Textream/SharedSynthesis/**", bench_text)

        bench_go = (ROOT / "benchmarks/desktop/run.go").read_text()
        self.assertIn('os.Getenv("SPM_SOURCE_PACKAGES_DIR")', bench_go)
        self.assertIn('"-clonedSourcePackagesDirPath"', bench_go)
        self.assertIn("code == 618", bench_go)

        speech_go = (ROOT / "benchmarks/speech-tracking/run.go").read_text()
        self.assertIn('os.Getenv("SPM_CACHE_PATH")', speech_go)
        self.assertIn("resolveAndBuildSwiftPackage", speech_go)
        self.assertIn("badresponsestatuscode(", speech_go)

        synth_go = (ROOT / "benchmarks/speech-synthesis/run.go").read_text()
        self.assertIn("resolve-spm.sh", synth_go)
        self.assertIn('os.Getenv("SPM_CACHE_PATH")', synth_go)

    def test_xcode_version_sanitization_from_workflow_is_cache_key_safe(self):
        release_text = (ROOT / ".github/workflows/release.yml").read_text()
        match = re.search(r'^\s*(XCODE_KEY="\$\(.+\)")$', release_text, re.MULTILINE)
        self.assertIsNotNone(match, "Could not locate XCODE_KEY command in release.yml")
        assign_line = match.group(1)

        sample = "Xcode 26.6\nBuild version 17F100\n"
        cmd = f'XCODE_INFO="$1"; {assign_line}; printf "%s" "$XCODE_KEY"'
        res = subprocess.run(["/bin/bash", "-c", cmd, "_", sample], text=True, capture_output=True, check=True)
        self.assertEqual(res.stdout, "Xcode-26.6-Build-version-17F100")


if __name__ == "__main__":
    unittest.main()
