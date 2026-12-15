"""Unit, mutation/negative, and integration tests for repository-wide guardrails."""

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

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tooling.guardrails.cli import main as cli_main, render_markdown_scorecard  # noqa: E402
from tooling.guardrails.e2e_and_perf import (  # noqa: E402
    DirectorServerLiveHarness,
    extract_director_server_html,
)
from tooling.guardrails.static_guardrails import (  # noqa: E402
    BUDGETS_PATH,
    check_embedded_web_servers,
    check_github_workflows_security,
    check_plists_entitlements_and_catalog,
    check_secrets_hygiene_and_redos,
    check_swift_safety_and_concurrency,
    load_budgets,
    run_all_static_guardrails,
)
from tooling.guardrails.web_budgets import check_web_bundle_budgets  # noqa: E402


class StaticGuardrailsTests(unittest.TestCase):
    def test_real_repository_passes_all_static_guardrails(self) -> None:
        report = run_all_static_guardrails(repo_root=REPO_ROOT, budgets_path=BUDGETS_PATH)
        self.assertTrue(
            report["passed"],
            f"Real repository failed static guardrails:\n{json.dumps(report, indent=2)}",
        )
        self.assertEqual(report["error_count"], 0)

    def test_swift_ratchets_and_comment_string_lexer_handle_multiline_raw_nested_and_debug_guards(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Textream/Shared").mkdir(parents=True)
            (root / "Textream/Textream").mkdir(parents=True)

            # 1. Unguarded AppKit import and bogus #if DEBUG import AppKit in Shared/
            (root / "Textream/Shared/BadShared.swift").write_text(
                "import Foundation\nimport AppKit\n#if DEBUG\nimport UIKit\n#endif\nstruct Foo {}\n",
                encoding="utf-8",
            )
            # 2. New @unchecked Sendable, try!, fatalError, DispatchQueue.main.sync, sync network call
            (root / "Textream/Textream/BadMac.swift").write_text(
                """
                import Foundation
                final class Bad: @unchecked Sendable {
                    func boom() {
                        let _ = try! JSONSerialization.data(withJSONObject: [:])
                        DispatchQueue.main.sync { }
                        let _ = try? Data(contentsOf: URL(string: "https://example.com")!)
                        fatalError("boom")
                    }
                }
                """,
                encoding="utf-8",
            )
            # 3. Valid guarded Shared/ file with multiline/raw strings & nested comments mentioning try!/fatalError
            (root / "Textream/Shared/GoodShared.swift").write_text(
                '''
                #if canImport(AppKit)
                import AppKit
                #endif
                /* outer comment /* nested comment */ fatalError("inside comment") */
                struct Good: Sendable {
                    let doc = """
                    A "quote" inside multiline string mentioning try! and fatalError("not code")
                    """
                    let raw = #"Also mentions try! and @unchecked Sendable safely"#
                }
                ''',
                encoding="utf-8",
            )

            budgets = {
                "swift_safety_ratchets": {
                    "unchecked_sendable": {},
                    "try_bang": {},
                    "fatal_error": {},
                    "dispatch_main_sync": {},
                }
            }
            outcome = check_swift_safety_and_concurrency(repo_root=root, budgets=budgets)
            self.assertFalse(outcome.passed)
            joined = "\n".join(outcome.errors)
            self.assertIn("unguarded `import AppKit`", joined)
            self.assertIn("unguarded `import UIKit`", joined)
            self.assertIn("@unchecked Sendable", joined)
            self.assertIn("`try!`", joined)
            self.assertIn("`fatalError(`", joined)
            self.assertIn("`DispatchQueue.main.sync`", joined)
            self.assertIn("synchronous network I/O", joined)
            self.assertNotIn("GoodShared.swift", joined)

    def test_embedded_web_server_guard_catches_js_syntax_errors_and_all_xss_sinks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Textream/Textream").mkdir(parents=True)
            (root / "Textream/Textream/DirectorServer.swift").write_text(
                '''
                let html = """
                <!DOCTYPE html>
                <html><body><script>
                const bad = (;
                document.getElementById('x').innerHTML = userInput;
                document.getElementById('y').innerHTML += extra;
                document.getElementById('z').insertAdjacentHTML('beforeend', extra);
                eval('1+1');
                </script></body></html>
                """
                ''',
                encoding="utf-8",
            )
            outcome = check_embedded_web_servers(repo_root=root)
            self.assertFalse(outcome.passed)
            joined = "\n".join(outcome.errors)
            self.assertIn("eval()", joined)
            self.assertIn("dynamic `.innerHTML", joined)
            self.assertIn("innerHTML +=", joined)
            self.assertIn("insertAdjacentHTML()", joined)
            if shutil.which("node"):
                self.assertIn("syntax error", joined)

    def test_workflow_security_guard_blocks_comment_wrapped_and_script_injections(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            wf_dir = root / ".github/workflows"
            wf_dir.mkdir(parents=True)

            (wf_dir / "safe.yml").write_text(
                """
name: Safe
on: [pull_request]
jobs:
  check:
    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - env:
          PR_TITLE: ${{ github.event.pull_request.title }}
        run: |
          printf '%s' "$PR_TITLE"
""",
                encoding="utf-8",
            )
            (wf_dir / "unsafe_comment.yml").write_text(
                """
name: UnsafeComment
on: [pull_request]
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - run: | # trailing comment on block scalar
          # ${{ github.event.pull_request.body }}
          echo "${{ github.event.pull_request.title || 'fallback' }}"
""",
                encoding="utf-8",
            )
            (wf_dir / "unsafe_script.yml").write_text(
                """
name: UnsafeScript
on: [pull_request]
jobs:
  check:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/github-script@v7
        with:
          script: |
            console.log("${{ github.event.pull_request.head.ref }}")
""",
                encoding="utf-8",
            )
            outcome = check_github_workflows_security(repo_root=root)
            self.assertFalse(outcome.passed)
            joined = "\n".join(outcome.errors)
            self.assertIn("/unsafe_comment.yml", joined)
            self.assertIn("pull_request.body", joined)
            self.assertIn("pull_request.title", joined)
            self.assertIn("/unsafe_script.yml", joined)
            self.assertIn("pull_request.head.ref", joined)
            self.assertIn("missing mandatory `timeout-minutes:`", joined)
            self.assertIn("floating action ref `actions/github-script@v7`", joined)
            self.assertNotIn("/safe.yml", joined)

    def test_secrets_hygiene_and_redos_guard_blocks_leaks_keys_conflicts_and_each_redos(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "leak_pat.py").write_text(
                'TOKEN = "' + "ghp_" + "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8" + '"\n',
                encoding="utf-8",
            )
            (root / "redos_single.py").write_text('BAD_RE = r"(a+)+"\n', encoding="utf-8")
            (root / "redos_dot.py").write_text('WORSE_RE = r"(.+)+"\n', encoding="utf-8")
            (root / "conflict.ts").write_text(
                "<" * 7 + " HEAD\nconst a = 1;\n=======\nconst a = 2;\n" + ">" * 7 + " main\n",
                encoding="utf-8",
            )
            (root / "AuthKey_ABCD1234.p8").write_text("dummy key file\n", encoding="utf-8")
            (root / ".env").write_text("SECRET=1\n", encoding="utf-8")
            (root / "recording.mov").write_bytes(b"fake-video")

            outcome = check_secrets_hygiene_and_redos(repo_root=root, budgets=load_budgets())
            self.assertFalse(outcome.passed)
            joined = "\n".join(outcome.errors)
            self.assertIn("github_pat", joined)
            self.assertIn("redos_single.py", joined)
            self.assertIn("redos_dot.py", joined)
            self.assertIn("merge conflict marker", joined)
            self.assertIn("AuthKey_ABCD1234.p8", joined)
            self.assertIn(".env", joined)
            self.assertIn("recording.mov", joined)

    def test_staged_only_scans_exact_git_index_blobs_and_default_scans_untracked(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.email", "test@example.com"], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.name", "Test"], check=True)

            secret_val = "ghp_" + "Z9y8X7w6V5u4T3s2R1q0P9o8N7m6L5k4J3i2"
            staged_file = root / "config.py"
            staged_file.write_text(f'TOKEN = "{secret_val}"\n', encoding="utf-8")
            subprocess.run(["git", "-C", str(root), "add", "config.py"], check=True)
            # Strip secret from working tree without re-staging: staged blob STILL has the secret!
            staged_file.write_text('TOKEN = "clean"\n', encoding="utf-8")

            staged_res = check_secrets_hygiene_and_redos(repo_root=root, budgets=load_budgets(), staged_only=True)
            self.assertFalse(staged_res.passed, "Staged secret must be blocked even when working tree is clean")
            self.assertTrue(any("github_pat" in e for e in staged_res.errors))

            # Now stage clean file and introduce dirty secret ONLY in working tree -> staged_only must pass!
            subprocess.run(["git", "-C", str(root), "add", "config.py"], check=True)
            staged_file.write_text(f'TOKEN = "{secret_val}"\n', encoding="utf-8")
            clean_staged = check_secrets_hygiene_and_redos(repo_root=root, budgets=load_budgets(), staged_only=True)
            self.assertTrue(clean_staged.passed, f"Clean staged blob should pass: {clean_staged.errors}")

            # Reset working tree and add an untracked secret file -> default (staged_only=False) must catch it!
            staged_file.write_text('TOKEN = "clean"\n', encoding="utf-8")
            (root / "untracked_secret.txt").write_text(f"{secret_val}\n", encoding="utf-8")
            default_res = check_secrets_hygiene_and_redos(repo_root=root, budgets=load_budgets(), staged_only=False)
            self.assertFalse(default_res.passed, "Untracked file with secret must be caught in default scan")
            self.assertTrue(any("untracked_secret.txt" in e for e in default_res.errors))

    def test_plist_entitlements_and_catalog_guard_rejects_broken_sandbox_and_bad_model(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Textream/Textream/Resources").mkdir(parents=True)
            with (root / "Textream/Textream/Textream-AppStore.entitlements").open("wb") as fh:
                plistlib.dump(
                    {
                        "com.apple.security.app-sandbox": False,
                        "com.apple.security.get-task-allow": True,
                    },
                    fh,
                )
            with (root / "Textream/Textream/Textream.entitlements").open("wb") as fh:
                plistlib.dump({"com.apple.security.app-sandbox": False}, fh)
            (root / "Textream/Textream/Resources/SpeechModelCatalog.json").write_text(
                json.dumps(
                    {
                        "catalog_version": 2,
                        "models": [
                            {
                                "repo_id": "handy-computer/moonshine-streaming-tiny-gguf",
                                "revision": "not-a-sha",
                                "default_quant": "Q8_0",
                                "files": [{"filename": "../m.gguf", "quant": "Q4_0", "size_bytes": True, "sha256": "bad"}],
                            }
                        ],
                    }
                ),
                encoding="utf-8",
            )
            outcome = check_plists_entitlements_and_catalog(repo_root=root)
            self.assertFalse(outcome.passed)
            joined = "\n".join(outcome.errors)
            self.assertIn("Textream-AppStore.entitlements", joined)
            self.assertIn("Textream.entitlements", joined)
            self.assertIn("get-task-allow", joined)
            self.assertIn("banned model", joined)
            self.assertIn("unsafe filename", joined)
            self.assertIn("invalid size_bytes", joined)


class WebBundleBudgetsTests(unittest.TestCase):
    def test_web_bundle_budgets_catches_oversized_js_and_root_public_images(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "web/dist/client/assets").mkdir(parents=True)
            (root / "web/dist/server").mkdir(parents=True)
            (root / "web/public").mkdir(parents=True)

            huge_js = "".join(f"const v{i} = '{(i * 2654435761) & 0xFFFFFFFF:08x}';\n" for i in range(45000))
            (root / "web/dist/client/assets/bloated.js").write_text(huge_js, encoding="utf-8")
            (root / "web/dist/client/assets/main.css").write_text("body{color:#fff}", encoding="utf-8")
            (root / "web/dist/server/index.js").write_text("export default {}", encoding="utf-8")
            # Oversized root public PNG (> 200 KB) must be caught even outside web/public/images/
            (root / "web/public/og-image.png").write_bytes(b"\x89PNG" + b"X" * (250 * 1024))

            res = check_web_bundle_budgets(repo_root=root, budgets_path=BUDGETS_PATH)
            self.assertFalse(res["passed"])
            joined = "\n".join(res["errors"])
            self.assertIn("client JS", joined)
            self.assertIn("og-image.png", joined)


class CLIGitHooksAndHarnessTests(unittest.TestCase):
    def test_swift_guardrail_test_suites_and_hooks_exist(self) -> None:
        required = [
            REPO_ROOT / "Textream/TextreamTests/PerformanceAndQueryGuardrailTests.swift",
            REPO_ROOT / "Textream/TextreamTests/EndToEndWorkflowGuardrailTests.swift",
            REPO_ROOT / "Textream/TextreamiOSTests/IOSGuardrailTests.swift",
            REPO_ROOT / "web/tests/perf.test.ts",
            REPO_ROOT / ".github/workflows/guardrails.yml",
            REPO_ROOT / ".githooks/pre-commit",
            REPO_ROOT / ".githooks/pre-push",
            REPO_ROOT / "scripts/install-git-hooks.sh",
            REPO_ROOT / "docs/GUARDRAILS.md",
        ]
        for path in required:
            self.assertTrue(path.is_file(), f"Missing expected guardrail file: {path}")

    def test_director_server_harness_extracts_html_and_binds_distinct_loopback_ports(self) -> None:
        html = extract_director_server_html(ws_port=7374, auth_token="unit-token", repo_root=REPO_ROOT)
        self.assertIn("const WSP=7374", html)
        self.assertIn("AUTH_TOKEN='unit-token'", html)
        with DirectorServerLiveHarness(repo_root=REPO_ROOT) as harness:
            self.assertTrue(harness.url.startswith("http://127.0.0.1:"))
            self.assertGreater(harness.http_port, 0)
            self.assertGreater(harness.ws_port, 0)
            self.assertNotEqual(harness.http_port, harness.ws_port)

    def test_cli_quiet_on_pass_surfaces_errors_to_stderr_on_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".env").write_text("SECRET=1\n", encoding="utf-8")
            proc = subprocess.run(
                [
                    sys.executable,
                    "-B",
                    str(REPO_ROOT / "tooling/guardrails/cli.py"),
                    "--repo-root",
                    str(root),
                    "--quiet-on-pass",
                    "static",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 1)
            self.assertIn(".env", proc.stderr)
            self.assertEqual(proc.stdout.strip(), "")

    def test_cli_markdown_scorecard_renders_failures_and_passes_cleanly(self) -> None:
        md = render_markdown_scorecard(
            {
                "mode": "all",
                "passed": False,
                "timestamp_utc": "2026-11-30T14:00:00Z",
                "duration_s": 4.2,
                "suites": [
                    {"suite": "static_guardrails", "passed": True, "duration_s": 2.1, "errors": []},
                    {"suite": "web_bundle_budgets", "passed": False, "duration_s": 0.1, "errors": ["JS too big"]},
                ],
            }
        )
        self.assertIn("FAILED", md)
        self.assertIn("static_guardrails", md)
        self.assertIn("JS too big", md)
        # Smoke-check cli_main exit code 0 on real repo static check
        self.assertEqual(cli_main(["--quiet-on-pass", "static"]), 0)

    def test_swift_debug_flag_guard_rejects_negated_disjunction_else_and_comment_bypass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app_dir = root / "Textream" / "Textream"
            app_dir.mkdir(parents=True)
            (app_dir / "Good.swift").write_text(
                "#if DEBUG\nlet ok = \"-DanteSkipOnboarding\"\n#endif\n"
                "#if DEBUG && os(macOS)\nlet ok2 = \"-DanteClassicMode\"\n#endif\n",
                encoding="utf-8",
            )
            good_res = check_swift_safety_and_concurrency(repo_root=root, budgets=load_budgets())
            self.assertTrue(good_res.passed, f"Expected valid #if DEBUG guards to pass: {good_res.errors}")

            (app_dir / "Bad.swift").write_text(
                "#if !DEBUG\nlet a = \"-DanteSkipOnboarding\"\n#endif\n"
                "#if DEBUG || RELEASE\nlet b = \"-DanteResetOnboarding\"\n#endif\n"
                "#if DEBUG\nlet ok = true\n#else\nlet c = \"-DanteClassicMode\"\n#endif\n"
                "/*\n#if DEBUG\n*/\nlet d = \"-DanteLegacyLayout\"\n",
                encoding="utf-8",
            )
            (app_dir / "BadNegated.swift").write_text(
                "#if !(DEBUG && os(macOS))\nlet e = \"-DanteSkipOnboarding\"\n#endif\n",
                encoding="utf-8",
            )
            bad_res = check_swift_safety_and_concurrency(repo_root=root, budgets=load_budgets())
            self.assertFalse(bad_res.passed)
            joined = "\n".join(bad_res.errors)
            self.assertIn("-DanteSkipOnboarding", joined)
            self.assertIn("-DanteResetOnboarding", joined)
            self.assertIn("-DanteClassicMode", joined)
            self.assertIn("-DanteLegacyLayout", joined)
            self.assertIn("BadNegated.swift", joined)

    def test_swift_guards_block_raw_install_tap_single_window_without_delegate_and_shared_objc(
        self,
    ) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "Textream/Shared").mkdir(parents=True)
            (root / "Textream/Textream").mkdir(parents=True)
            (root / "Textream/TextreamTests").mkdir(parents=True)

            # 1. Raw AVAudioNode.installTap(onBus:) in production Swift must be blocked (INC-009),
            #    including unqualified calls inside an AVAudioNode extension.
            (root / "Textream/Textream/UnsafeAudio.swift").write_text(
                """
                import AVFoundation
                func start(_ node: AVAudioInputNode) {
                    node.installTap(onBus: 0, bufferSize: 1024, format: nil) { _, _ in }
                }
                extension AVAudioNode {
                    func bareStart() {
                        installTap(onBus: 0, bufferSize: 1024, format: nil) { _, _ in }
                    }
                }
                """,
                encoding="utf-8",
            )
            # Safe ObjC-guarded wrapper and test files must be allowed.
            (root / "Textream/Textream/SafeAudio.swift").write_text(
                """
                import AVFoundation
                func startSafe(_ node: AVAudioInputNode) throws {
                    // Comment mentioning node.installTap(onBus: 0, ...) is harmless
                    try AudioInputTapGuard.installTapSafely(on: node, bus: 0, bufferSize: 1024, format: nil) { _, _ in }
                }
                """,
                encoding="utf-8",
            )
            (root / "Textream/TextreamTests/AudioTestHelper.swift").write_text(
                """
                import AVFoundation
                func testHelper(_ node: AVAudioMixerNode) {
                    node.installTap(onBus: 0, bufferSize: 1024, format: nil) { _, _ in }
                }
                """,
                encoding="utf-8",
            )
            # 2. Single-window SwiftUI Window(...) scene without applicationShouldTerminateAfterLastWindowClosed (INC-008).
            (root / "Textream/Textream/TextreamApp.swift").write_text(
                """
                import SwiftUI
                @main
                struct TextreamApp: App {
                    var body: some Scene {
                        Window("Dante for Creators", id: "main") { Text("Hi") }
                    }
                }
                """,
                encoding="utf-8",
            )
            # 3. Objective-C / C++ files placed in Textream/Shared/ break SwiftPM benchmarks/speech-tracking.
            (root / "Textream/Shared/BadObjC.m").write_text("#import <Foundation/Foundation.h>\n", encoding="utf-8")
            (root / "Textream/Shared/BadCpp.cpp").write_text("int x = 0;\n", encoding="utf-8")

            outcome = check_swift_safety_and_concurrency(repo_root=root, budgets=load_budgets())
            self.assertFalse(outcome.passed)
            joined = "\n".join(outcome.errors)
            self.assertIn("UnsafeAudio.swift", joined)
            self.assertIn("installTap(onBus:", joined)
            self.assertNotIn("SafeAudio.swift", joined)
            self.assertNotIn("AudioTestHelper.swift", joined)
            self.assertIn("TextreamApp.swift", joined)
            self.assertIn("applicationShouldTerminateAfterLastWindowClosed", joined)
            self.assertIn("BadObjC.m", joined)
            self.assertIn("BadCpp.cpp", joined)

            # Returning `true` from applicationShouldTerminateAfterLastWindowClosed must also be rejected (INC-008).
            (root / "Textream/Textream/UnsafeAudio.swift").unlink()
            (root / "Textream/Shared/BadObjC.m").unlink()
            (root / "Textream/Shared/BadCpp.cpp").unlink()
            (root / "Textream/Textream/TextreamApp.swift").write_text(
                """
                import AppKit
                import SwiftUI
                final class AppDelegate: NSObject, NSApplicationDelegate {
                    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
                }
                @main
                struct TextreamApp: App {
                    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
                    var body: some Scene {
                        Window("Dante for Creators", id: "main") { Text("Hi") }
                    }
                }
                """,
                encoding="utf-8",
            )
            bad_return_outcome = check_swift_safety_and_concurrency(repo_root=root, budgets=load_budgets())
            self.assertFalse(bad_return_outcome.passed)
            self.assertIn("MUST NOT return true", "\n".join(bad_return_outcome.errors))

            # Returning `false` passes cleanly.
            (root / "Textream/Textream/TextreamApp.swift").write_text(
                """
                import AppKit
                import SwiftUI
                final class AppDelegate: NSObject, NSApplicationDelegate {
                    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
                }
                @main
                struct TextreamApp: App {
                    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
                    var body: some Scene {
                        Window("Dante for Creators", id: "main") { Text("Hi") }
                    }
                }
                """,
                encoding="utf-8",
            )
            clean_outcome = check_swift_safety_and_concurrency(repo_root=root, budgets=load_budgets())
            self.assertTrue(clean_outcome.passed, f"Expected clean Swift layout to pass: {clean_outcome.errors}")

    def test_pbxproj_bridging_header_guard_blocks_missing_and_passes_present_including_staged_only(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.email", "test@example.com"], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.name", "Test"], check=True)

            pbx_dir = root / "Textream/Textream.xcodeproj"
            pbx_dir.mkdir(parents=True)
            (root / "Textream/Textream").mkdir(parents=True)
            pbx_path = pbx_dir / "project.pbxproj"
            pbx_path.write_text(
                """
                /* Begin XCBuildConfiguration section */
                AAAAAAAAAAAAAAAAAAAAAAAA /* Debug */ = {
                    isa = XCBuildConfiguration;
                    buildSettings = {
                        CODE_SIGN_ENTITLEMENTS = "Textream/Textream-AppStore.entitlements";
                        INFOPLIST_FILE = "Info-AppStore.plist";
                        SWIFT_OBJC_BRIDGING_HEADER = "$(SRCROOT)/Textream/MissingHeader.h";
                    };
                    name = Debug;
                };
                /* End XCBuildConfiguration section */
                """,
                encoding="utf-8",
            )
            outcome = check_plists_entitlements_and_catalog(repo_root=root)
            self.assertFalse(outcome.passed)
            joined = "\n".join(outcome.errors)
            self.assertIn("SWIFT_OBJC_BRIDGING_HEADER", joined)
            self.assertIn("MissingHeader.h", joined)

            # Create header on disk without staging it: default scan passes, staged_only MUST fail!
            header_path = root / "Textream/Textream/MissingHeader.h"
            header_path.write_text("#import <Foundation/Foundation.h>\n", encoding="utf-8")
            self.assertTrue(check_plists_entitlements_and_catalog(repo_root=root).passed)

            subprocess.run(["git", "-C", str(root), "add", "Textream/Textream.xcodeproj/project.pbxproj"], check=True)
            staged_missing = check_plists_entitlements_and_catalog(repo_root=root, staged_only=True)
            self.assertFalse(staged_missing.passed, "Unstaged bridging header must fail staged_only check")

            # Stage the bridging header too -> staged_only passes cleanly.
            subprocess.run(["git", "-C", str(root), "add", "Textream/Textream/MissingHeader.h"], check=True)
            staged_ok = check_plists_entitlements_and_catalog(repo_root=root, staged_only=True)
            self.assertTrue(staged_ok.passed, f"Staged bridging header should pass: {staged_ok.errors}")

    def test_resolve_python_script_and_hooks_fail_early_and_respect_env(self) -> None:
        resolver = REPO_ROOT / "scripts/resolve-guardrails-python.sh"
        self.assertTrue(resolver.is_file(), f"Missing Python resolver helper: {resolver}")
        res_proc = subprocess.run(
            ["bash", str(resolver)],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(res_proc.returncode, 0, f"Resolver failed: {res_proc.stderr}")
        resolved_python = res_proc.stdout.strip()
        self.assertTrue(resolved_python, "Resolver must print resolved Python path")
        yaml_check = subprocess.run(
            [resolved_python, "-c", "import sys, yaml; assert sys.version_info >= (3, 10)"],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(yaml_check.returncode, 0, f"Resolved Python '{resolved_python}' cannot import yaml or <3.10")

        # Invalid explicit DANTE_GUARDRAILS_PYTHON must fail fast rather than silently falling back.
        bad_env = dict(os.environ)
        bad_env["DANTE_GUARDRAILS_PYTHON"] = "/nonexistent/python-guardrails-test"
        bad_res = subprocess.run(
            ["bash", str(resolver)],
            cwd=str(REPO_ROOT),
            env=bad_env,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(bad_res.returncode, 0, "Invalid DANTE_GUARDRAILS_PYTHON must fail fast")
        self.assertIn("DANTE_GUARDRAILS_PYTHON", bad_res.stderr)

        # Active VIRTUAL_ENV must take precedence over /opt/homebrew/bin.
        with tempfile.TemporaryDirectory() as venv_tmp:
            venv_bin = Path(venv_tmp) / "bin"
            venv_bin.mkdir(parents=True)
            fake_py = venv_bin / "python3"
            fake_py.write_text(f"#!/bin/sh\nexec \"{resolved_python}\" \"$@\"\n", encoding="utf-8")
            fake_py.chmod(0o755)
            venv_env = dict(os.environ)
            venv_env.pop("DANTE_GUARDRAILS_PYTHON", None)
            venv_env["VIRTUAL_ENV"] = venv_tmp
            venv_res = subprocess.run(
                ["bash", str(resolver)],
                cwd=str(REPO_ROOT),
                env=venv_env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(venv_res.returncode, 0, f"VIRTUAL_ENV resolution failed: {venv_res.stderr}")
            self.assertEqual(Path(venv_res.stdout.strip()).resolve(), fake_py.resolve())

        # Execute the real pre-commit and pre-push hooks in an isolated temp git repo.
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.email", "test@example.com"], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.name", "Test"], check=True)

            # Copy small hook/script files so install-git-hooks.sh chmod never mutates live repo files;
            # symlink read-only tooling/verification dirs.
            (root / "tooling").symlink_to(REPO_ROOT / "tooling")
            (root / "verification").symlink_to(REPO_ROOT / "verification")
            (root / "AGENTS.md").symlink_to(REPO_ROOT / "AGENTS.md")
            shutil.copytree(REPO_ROOT / ".githooks", root / ".githooks")
            (root / "scripts").mkdir()
            shutil.copy2(REPO_ROOT / "scripts/install-git-hooks.sh", root / "scripts/install-git-hooks.sh")
            shutil.copy2(REPO_ROOT / "scripts/resolve-guardrails-python.sh", root / "scripts/resolve-guardrails-python.sh")

            install_proc = subprocess.run(
                ["bash", str(root / "scripts/install-git-hooks.sh")],
                cwd=str(root),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(install_proc.returncode, 0, f"install-git-hooks.sh failed: {install_proc.stderr}")
            hooks_path = subprocess.run(
                ["git", "-C", str(root), "config", "--local", "--get", "core.hooksPath"],
                capture_output=True,
                text=True,
                check=True,
            ).stdout.strip()
            self.assertEqual(hooks_path, ".githooks")

            # 1. Staged INC-009 raw installTap(onBus:) must be blocked by pre-commit.
            (root / "Textream/Textream").mkdir(parents=True)
            bad_swift = root / "Textream/Textream/HookTestAudio.swift"
            bad_swift.write_text(
                "import AVFoundation\nfunc f(_ n: AVAudioInputNode) { n.installTap(onBus: 0, bufferSize: 1024, format: nil) { _, _ in } }\n",
                encoding="utf-8",
            )
            subprocess.run(["git", "-C", str(root), "add", "Textream/Textream/HookTestAudio.swift"], check=True)
            hook_fail = subprocess.run(
                ["bash", str(root / ".githooks/pre-commit")],
                cwd=str(root),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(hook_fail.returncode, 0, "pre-commit hook must block staged raw installTap(onBus:)")
            self.assertIn("installTap(onBus:", hook_fail.stderr + hook_fail.stdout)

            # Fix the staged Swift file and confirm pre-commit passes cleanly.
            bad_swift.write_text("import Foundation\nstruct CleanHookTest {}\n", encoding="utf-8")
            subprocess.run(["git", "-C", str(root), "add", "Textream/Textream/HookTestAudio.swift"], check=True)
            hook_pass = subprocess.run(
                ["bash", str(root / ".githooks/pre-commit")],
                cwd=str(root),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(
                hook_pass.returncode,
                0,
                f"pre-commit hook should pass on clean staged Swift file:\nSTDOUT: {hook_pass.stdout}\nSTDERR: {hook_pass.stderr}",
            )

            # 2. Staged invalid project.pbxproj must be blocked by plutil on macOS.
            if shutil.which("plutil"):
                pbx_dir = root / "Textream/Textream.xcodeproj"
                pbx_dir.mkdir(parents=True, exist_ok=True)
                pbx_file = pbx_dir / "project.pbxproj"
                pbx_file.write_text("{ broken plist syntax\n", encoding="utf-8")
                subprocess.run(["git", "-C", str(root), "add", "Textream/Textream.xcodeproj/project.pbxproj"], check=True)
                pbx_fail = subprocess.run(
                    ["bash", str(root / ".githooks/pre-commit")],
                    cwd=str(root),
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertNotEqual(pbx_fail.returncode, 0, "pre-commit must block corrupt staged project.pbxproj")
                subprocess.run(["git", "-C", str(root), "rm", "-f", "--cached", "Textream/Textream.xcodeproj/project.pbxproj"], check=True)
                pbx_file.unlink()

            # 3. Staged web files with Biome installed: clean .tsx, ignored .css and routeTree.gen.ts pass;
            #    both cleanly staged AND partially staged `as any` violations fail!
            if (REPO_ROOT / "web/node_modules/.bin/biome").is_file():
                (root / "web/src/styles").mkdir(parents=True)
                (root / "web/node_modules").symlink_to(REPO_ROOT / "web/node_modules")
                shutil.copy2(REPO_ROOT / "web/biome.json", root / "web/biome.json")

                clean_tsx = root / "web/src/CleanHookSample.tsx"
                clean_tsx.write_text("export function CleanHookSample() { return <div />; }\n", encoding="utf-8")
                css_file = root / "web/src/styles/hook.css"
                css_file.write_text("body { color: #000; }\n", encoding="utf-8")
                gen_route = root / "web/src/routeTree.gen.ts"
                gen_route.write_text("export const routeTree = {};\n", encoding="utf-8")
                subprocess.run(
                    [
                        "git",
                        "-C",
                        str(root),
                        "add",
                        "web/src/CleanHookSample.tsx",
                        "web/src/styles/hook.css",
                        "web/src/routeTree.gen.ts",
                    ],
                    check=True,
                )
                web_pass = subprocess.run(
                    ["bash", str(root / ".githooks/pre-commit")],
                    cwd=str(root),
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(
                    web_pass.returncode,
                    0,
                    f"pre-commit should pass on clean .tsx + excluded .css + routeTree.gen.ts:\nSTDOUT: {web_pass.stdout}\nSTDERR: {web_pass.stderr}",
                )

                # Introduce Biome lint error (`noExplicitAny`) in cleanly staged file -> must fail.
                bad_ts = root / "web/src/BadHookSample.ts"
                bad_ts.write_text("export const x: any = 1;\n", encoding="utf-8")
                subprocess.run(["git", "-C", str(root), "add", "web/src/BadHookSample.ts"], check=True)
                web_fail = subprocess.run(
                    ["bash", str(root / ".githooks/pre-commit")],
                    cwd=str(root),
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertNotEqual(web_fail.returncode, 0, "pre-commit must block staged Biome lint error")

                # Partial staging: clean the working tree WITHOUT re-staging -> staged blob STILL has `any` and MUST fail!
                bad_ts.write_text("export const x: number = 1;\n", encoding="utf-8")
                web_partial_fail = subprocess.run(
                    ["bash", str(root / ".githooks/pre-commit")],
                    cwd=str(root),
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertNotEqual(
                    web_partial_fail.returncode,
                    0,
                    "pre-commit must block partially staged Biome lint error even when working tree is clean",
                )

            # 4. pre-push delete-only push must short-circuit cleanly with exit 0.
            zero = "0" * 40
            delete_push = subprocess.run(
                ["bash", str(root / ".githooks/pre-push")],
                cwd=str(root),
                input=f"(delete) {zero} refs/heads/old-branch {'a' * 40}\n",
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(delete_push.returncode, 0, f"Delete-only pre-push failed: {delete_push.stderr}")
            self.assertIn("Delete-only push", delete_push.stdout)


if __name__ == "__main__":
    unittest.main()
