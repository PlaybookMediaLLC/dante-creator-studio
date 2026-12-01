"""Automated unit, static integrity, and live Playwright E2E tests for Smart Text Fit."""

from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
SCENARIOS_DIR = REPO_ROOT / "tooling" / "pr-video-evidence" / "scenarios"
if str(SCENARIOS_DIR) not in sys.path:
    sys.path.insert(0, str(SCENARIOS_DIR))

from smart_text_fit_harness import (  # noqa: E402
    SHORT_SCRIPT_PARAGRAPHS,
    STUDIO_SCRIPT_PARAGRAPHS,
    SmartTextFitLiveHarness,
    extract_browser_server_html,
    tokenize_paragraphs,
)


def _playwright_chromium_available() -> bool:
    try:
        from playwright.sync_api import sync_playwright  # noqa: PLC0415

        with sync_playwright() as p:
            browser = p.chromium.launch(headless=True)
            browser.close()
        return True
    except Exception:
        return False


class SmartTextFitStaticAndSyntaxTests(unittest.TestCase):
    def test_shared_and_platform_swift_files_exist_and_follow_concurrency_rules(self) -> None:
        required_files = [
            REPO_ROOT / "Textream/Shared/SmartTextFitEngine.swift",
            REPO_ROOT / "Textream/Shared/SmartTextFitViews.swift",
            REPO_ROOT / "Textream/Textream/SmartTextFitOverlayControls.swift",
            REPO_ROOT / "Textream/TextreamTests/SmartTextFitTests.swift",
            REPO_ROOT / "Textream/TextreamiOSTests/SmartTextFitIOSTests.swift",
        ]
        for path in required_files:
            self.assertTrue(path.is_file(), f"Missing expected Smart Text Fit file: {path}")
            content = path.read_text(encoding="utf-8")
            self.assertNotIn("@unchecked Sendable", content, f"Forbidden @unchecked Sendable in {path}")

        engine = (REPO_ROOT / "Textream/Shared/SmartTextFitEngine.swift").read_text(encoding="utf-8")
        # Must remain pure cross-platform Foundation + CoreGraphics
        self.assertNotIn("import AppKit", engine)
        self.assertNotIn("import UIKit", engine)
        # Verify strict 4-stage optimization priority enum order
        stage_match = re.search(
            r"enum SmartTextFitStage.*?case lineSpacing.*?case paragraphSpacing.*?case marginsAndWidth.*?case fontSize",
            engine,
            re.DOTALL,
        )
        self.assertIsNotNone(stage_match, "SmartTextFitStage must preserve 4-stage priority order")

        # Swift 6 strict concurrency: nonisolated SmartTextFitEngine calls PromptTextProcessor helpers
        processor = (REPO_ROOT / "Textream/Shared/PromptTextProcessor.swift").read_text(encoding="utf-8")
        self.assertIn("nonisolated var isPromptCJK: Bool", processor)
        self.assertIn("nonisolated func splitPromptTextIntoWords(", processor)

        # Ensure NotchSettings test references exact NotchSettings property names
        mac_tests = (REPO_ROOT / "Textream/TextreamTests/SmartTextFitTests.swift").read_text(encoding="utf-8")
        self.assertIn("smartTextFitSafeZoneWidth", mac_tests)
        self.assertIn("smartTextFitSafeZoneHeight", mac_tests)
        self.assertIn("smartTextFitSafeZoneVerticalOffset", mac_tests)
        self.assertNotIn("smartTextFitSafeWidthRatio", mac_tests)
        self.assertNotIn("smartTextFitSafeHeightRatio", mac_tests)

    def test_browser_server_html_has_valid_javascript_syntax_and_required_controls(self) -> None:
        html = extract_browser_server_html(ws_port=7374)
        self.assertIn("const WSP=7374", html)
        for required_id in [
            'id="smart-fit-btn"',
            'id="smart-compress-btn"',
            'id="smart-expand-btn"',
            'id="smart-reset-btn"',
            'id="font-size-indicator"',
            'id="smart-slider"',
            'id="lens-preset-select"',
            'id="safe-width-slider"',
            'id="safe-height-slider"',
            'id="safe-voffset-slider"',
            'id="smart-autofit-toggle"',
            'id="smart-guide-toggle"',
            'id="safe-zone-guide"',
            'id="preview-modal"',
            'id="mirror-btn"',
            'id="fullscreen-btn"',
        ]:
            self.assertIn(required_id, html, f"BrowserServer HTML missing {required_id}")

        script_match = re.search(r"<script>(.*)</script>", html, re.DOTALL)
        self.assertIsNotNone(script_match, "Could not extract inline <script> from BrowserServer HTML")
        assert script_match is not None
        js_code = script_match.group(1)

        if shutil.which("node"):
            with tempfile.NamedTemporaryFile("w", suffix=".js", delete=False, encoding="utf-8") as tmp:
                tmp.write(js_code)
                tmp_path = Path(tmp.name)
            try:
                proc = subprocess.run(
                    ["node", "--check", str(tmp_path)],
                    capture_output=True,
                    text=True,
                    check=False,
                )
                self.assertEqual(proc.returncode, 0, f"JS syntax check failed:\n{proc.stderr}")
            finally:
                tmp_path.unlink(missing_ok=True)


@unittest.skipUnless(_playwright_chromium_available(), "Playwright Chromium not available in this environment")
class SmartTextFitLivePlaywrightTests(unittest.TestCase):
    harness: SmartTextFitLiveHarness

    @classmethod
    def setUpClass(cls) -> None:
        cls.harness = SmartTextFitLiveHarness(auto_advance=True)
        cls.harness.start()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.harness.stop()

    def _open_live_teleprompter(self, page: object, width: int, height: int) -> None:
        page.set_viewport_size({"width": width, "height": height})
        page.goto(self.harness.url, wait_until="domcontentloaded")
        page.wait_for_selector("#main", state="visible", timeout=8000)
        page.wait_for_function("() => document.querySelectorAll('#text-container .w').length > 0", timeout=8000)

    def test_priority_order_compression_expansion_fit_reset_and_script_integrity(self) -> None:
        from playwright.sync_api import sync_playwright  # noqa: PLC0415

        expected_words, _, _ = tokenize_paragraphs(STUDIO_SCRIPT_PARAGRAPHS)
        self.harness.set_script(STUDIO_SCRIPT_PARAGRAPHS)

        with sync_playwright() as p:
            browser = p.chromium.launch(headless=True)
            page = browser.new_page()
            try:
                self._open_live_teleprompter(page, 1280, 720)

                # Verify exact script word preservation before and after Smart Fit actions
                initial_words = page.evaluate("() => window.__danteSmartFit.getWords()")
                self.assertEqual(initial_words, expected_words)

                # Open Smart Fit panel and verify 4-stage priority order via slider
                page.click("#smart-panel-btn")
                page.wait_for_selector("#smart-panel.open", state="visible")

                def set_slider_and_read(value: int) -> dict:
                    page.locator("#smart-slider").evaluate(
                        "(el, v) => { el.value = String(v); el.dispatchEvent(new Event('input', { bubbles: true })); }",
                        value,
                    )
                    return page.evaluate("() => window.__danteSmartFit.getResult()")

                base = set_slider_and_read(0)
                s1 = set_slider_and_read(-15)
                self.assertEqual(s1["activeStages"], ["lineSpacing"])
                self.assertLess(s1["lineHeight"], base["lineHeight"])
                self.assertAlmostEqual(s1["paraPx"], base["paraPx"], places=2)
                self.assertAlmostEqual(s1["columnWidth"], base["columnWidth"], places=2)
                self.assertAlmostEqual(s1["fontSize"], base["fontSize"], places=2)

                s2 = set_slider_and_read(-38)
                self.assertEqual(s2["activeStages"], ["lineSpacing", "paragraphSpacing"])
                self.assertLess(s2["paraPx"], base["paraPx"])
                self.assertAlmostEqual(s2["columnWidth"], base["columnWidth"], places=2)
                self.assertAlmostEqual(s2["fontSize"], base["fontSize"], places=2)

                s3 = set_slider_and_read(-60)
                self.assertEqual(s3["activeStages"], ["lineSpacing", "paragraphSpacing", "marginsAndWidth"])
                self.assertGreater(s3["columnWidth"], base["columnWidth"])
                self.assertAlmostEqual(s3["fontSize"], base["fontSize"], places=2)

                s4 = set_slider_and_read(-90)
                self.assertEqual(
                    s4["activeStages"],
                    ["lineSpacing", "paragraphSpacing", "marginsAndWidth", "fontSize"],
                )
                self.assertLess(s4["fontSize"], base["fontSize"])
                self.assertGreaterEqual(s4["fontSize"], 20.0)

                # One-tap Fit Text fits overflowing script inside camera safe zone
                page.click("#smart-fit-btn")
                page.wait_for_timeout(260)
                fitted = page.evaluate("() => window.__danteSmartFit.getResult()")
                self.assertTrue(fitted["fitsInSafeZone"], f"Expected script to fit lens zone: {fitted}")
                self.assertTrue(page.locator("#safe-zone-guide.visible").is_visible())

                # Verify rendered DOM stays strictly inside safe zone horizontally AND vertically with zero overflow
                geometry = page.evaluate(
                    """() => {
                        const tc = document.getElementById('text-container').getBoundingClientRect();
                        const sz = document.getElementById('safe-zone-box').getBoundingClientRect();
                        const pr = document.getElementById('prompter');
                        return {
                            tcLeft: tc.left, tcRight: tc.right,
                            tcTop: tc.top, tcBottom: tc.bottom,
                            szLeft: sz.left, szRight: sz.right,
                            szTop: sz.top, szBottom: sz.bottom,
                            scrollW: pr.scrollWidth, clientW: pr.clientWidth
                        };
                    }"""
                )
                self.assertGreaterEqual(geometry["tcLeft"], geometry["szLeft"] - 2)
                self.assertLessEqual(geometry["tcRight"], geometry["szRight"] + 2)
                self.assertGreaterEqual(geometry["tcTop"], geometry["szTop"] - 2)
                self.assertLessEqual(geometry["tcBottom"], geometry["szBottom"] + 2)
                self.assertLessEqual(geometry["scrollW"], geometry["clientW"] + 2)

                # One-tap Compress & Expand work and update font-size indicator
                before_comp = page.evaluate("() => window.__danteSmartFit.getState().adjustment")
                page.click("#smart-compress-btn")
                after_comp = page.evaluate("() => window.__danteSmartFit.getState().adjustment")
                self.assertLess(after_comp, before_comp)

                page.click("#smart-expand-btn")
                after_exp = page.evaluate("() => window.__danteSmartFit.getState().adjustment")
                self.assertGreater(after_exp, after_comp)

                # Active playback continues uninterrupted across Smart Fit adjustments
                char_before = self.harness.state.highlighted_char_count
                page.wait_for_timeout(420)
                char_after = self.harness.state.highlighted_char_count
                self.assertNotEqual(char_before, char_after, "Active teleprompter playback must not stop")

                # Reset restores original formatting
                page.click("#smart-reset-btn")
                reset_state = page.evaluate("() => window.__danteSmartFit.getState()")
                self.assertFalse(reset_state["enabled"])
                self.assertEqual(reset_state["adjustment"], 0)

                # Script content remained 100% verbatim throughout every adjustment
                final_words = page.evaluate("() => window.__danteSmartFit.getWords()")
                self.assertEqual(final_words, expected_words)
            finally:
                browser.close()

    def test_camera_presets_live_preview_mirror_and_responsive_viewports(self) -> None:
        from playwright.sync_api import sync_playwright  # noqa: PLC0415

        with sync_playwright() as p:
            browser = p.chromium.launch(headless=True)
            page = browser.new_page()
            try:
                # 1. Sparse short script expands cleanly inside DSLR beamsplitter viewing zone
                self.harness.set_script(SHORT_SCRIPT_PARAGRAPHS)
                self._open_live_teleprompter(page, 1280, 720)
                page.click("#smart-panel-btn")
                page.select_option("#lens-preset-select", "dslrMirrorless")
                page.click("#smart-fit-btn")
                dslr_res = page.evaluate("() => window.__danteSmartFit.getResult()")
                self.assertGreater(dslr_res["effectiveAdjustment"], 0, "Short script should expand inside lens zone")
                self.assertTrue(dslr_res["fitsInSafeZone"])
                self.assertTrue(page.locator("#safe-zone-box.dslr").is_visible())

                # 2. Mirror mode flips teleprompter stage while keeping HUD un-flipped
                page.click("#mirror-btn")
                self.assertTrue(page.evaluate("() => document.body.classList.contains('mirrored')"))
                hud_transform = page.evaluate("() => getComputedStyle(document.getElementById('hud-bar')).transform")
                self.assertEqual(hud_transform, "none")

                # 3. Live Preview modal supports Landscape & Portrait and updates instantaneously
                page.click("#smart-preview-btn")
                page.wait_for_selector("#preview-modal.open", state="visible")
                self.assertTrue(page.locator("#preview-device.landscape").is_visible())
                page.click("#preview-portrait-btn")
                self.assertTrue(page.locator("#preview-device.portrait").is_visible())
                before_pv_font = page.locator("#pv-font-metric").inner_text()
                page.click("#pv-compress-btn")
                page.click("#pv-compress-btn")
                page.click("#pv-compress-btn")
                page.click("#pv-compress-btn")
                after_pv_font = page.locator("#pv-font-metric").inner_text()
                self.assertNotEqual(before_pv_font, after_pv_font)
                page.click("#preview-close-btn")

                # 4. Mobile & Tablet viewports with Auto-Fit keep zero horizontal overflow
                self.harness.set_script(STUDIO_SCRIPT_PARAGRAPHS)
                for width, height, preset in [
                    (390, 844, "smartphone"),
                    (768, 1024, "tablet"),
                    (1024, 768, "tablet"),
                ]:
                    page.set_viewport_size({"width": width, "height": height})
                    page.wait_for_timeout(120)
                    page.select_option("#lens-preset-select", preset)
                    page.locator("#smart-autofit-toggle").check()
                    page.wait_for_timeout(120)
                    check = page.evaluate(
                        """() => {
                            const pr = document.getElementById('prompter');
                            const res = window.__danteSmartFit.getResult();
                            return {
                                scrollW: pr.scrollWidth,
                                clientW: pr.clientWidth,
                                fontSize: res.fontSize,
                                colW: res.columnWidth,
                                safeW: res.safeRect.width
                            };
                        }"""
                    )
                    self.assertLessEqual(check["scrollW"], check["clientW"] + 2)
                    self.assertLessEqual(check["colW"], check["safeW"] + 1)
                    self.assertGreaterEqual(check["fontSize"], 16.0)
            finally:
                browser.close()

    def test_xss_safety_corrupted_local_storage_and_50k_word_performance(self) -> None:
        from playwright.sync_api import sync_playwright  # noqa: PLC0415

        xss_paragraphs = [
            "Intro <script>window.__xss=1</script> line.",
            "Second <img src=x onerror=\"window.__xss=2\"> paragraph.",
        ]

        with sync_playwright() as p:
            browser = p.chromium.launch(headless=True)
            context = browser.new_context()
            page = context.new_page()
            try:
                # 1. Corrupted & prototype-key localStorage must recover cleanly without NaN or crashes
                for payload in [
                    '{"preset":"toString","safeW":"bad","safeH":999,"safeVO":null,"adjustment":"NaN","enabled":true}',
                    '["not","an","object"]',
                    '{malformed-json',
                ]:
                    page.add_init_script(
                        f"window.localStorage.setItem('dante.remote.smartFit.v1', {payload!r});"
                    )
                    self.harness.set_script(xss_paragraphs)
                    self._open_live_teleprompter(page, 1280, 720)
                    state = page.evaluate("() => window.__danteSmartFit.getState()")
                    res = page.evaluate("() => window.__danteSmartFit.getResult()")
                    self.assertIn(
                        state["preset"],
                        {"smartphone", "tablet", "laptopNotch", "externalMonitor", "dslrMirrorless", "custom"},
                    )
                    self.assertTrue(0.30 <= state["safeW"] <= 0.96)
                    self.assertTrue(0.25 <= state["safeH"] <= 0.94)
                    self.assertTrue(-0.35 <= state["safeVO"] <= 0.35)
                    self.assertTrue(-1.0 <= state["adjustment"] <= 1.0)
                    self.assertIsNotNone(res)
                    self.assertGreater(res["fontSize"], 0)

                # 2. XSS payloads render strictly as inert literal text in main view and Live Preview
                page.click("#smart-fit-btn")
                page.click("#smart-preview-btn")
                page.wait_for_selector("#preview-modal.open", state="visible")
                xss_check = page.evaluate(
                    """() => ({
                        xssFlag: window.__xss,
                        mainText: document.getElementById('text-container').textContent,
                        previewText: document.getElementById('preview-text-area').textContent,
                        injectedImgs: document.querySelectorAll('#text-container img, #preview-text-area img').length,
                        injectedScripts: document.querySelectorAll('#text-container script, #preview-text-area script').length
                    })"""
                )
                self.assertIsNone(xss_check["xssFlag"])
                self.assertEqual(xss_check["injectedImgs"], 0)
                self.assertEqual(xss_check["injectedScripts"], 0)
                self.assertIn("<script>window.__xss=1</script>", xss_check["mainText"])
                self.assertIn("<img", xss_check["previewText"])
                page.click("#preview-close-btn")

                # 3. 50,000-word script Fit Text + Live Preview remains responsive (< 500 ms)
                big_paragraph = " ".join(["prompter", "reads", "camera", "lens", "line."] * 2000)
                big_script = [big_paragraph] * 5  # 50,000 words total
                self.harness.set_script(big_script)
                page.wait_for_function("() => window.__danteSmartFit.getWords().length === 50000", timeout=15000)
                perf = page.evaluate(
                    """() => {
                        const t0 = performance.now();
                        document.getElementById('smart-fit-btn').click();
                        document.getElementById('smart-preview-btn').click();
                        const t1 = performance.now();
                        const res = window.__danteSmartFit.getResult();
                        const pvCount = document.getElementById('preview-text-area').textContent.split(/\\s+/).filter(Boolean).length;
                        document.getElementById('preview-close-btn').click();
                        return { elapsedMs: t1 - t0, atFloor: res.atFloor, fontSize: res.fontSize, pvCount };
                    }"""
                )
                self.assertLess(perf["elapsedMs"], 500.0, f"50k-word Fit+Preview took too long: {perf}")
                self.assertTrue(perf["atFloor"])
                self.assertGreaterEqual(perf["fontSize"], 20.0)
                self.assertLessEqual(perf["pvCount"], 250)
            finally:
                context.close()
                browser.close()

    def test_harness_binds_strictly_to_loopback_and_shuts_down_cleanly(self) -> None:
        local_harness = SmartTextFitLiveHarness(auto_advance=False)
        url = local_harness.start()
        try:
            self.assertTrue(url.startswith("http://127.0.0.1:"))
            self.assertEqual(local_harness.ws_server._sock.getsockname()[0], "127.0.0.1")
        finally:
            local_harness.stop()
        self.assertFalse(local_harness.ws_server._accept_thread.is_alive())
        self.assertFalse(local_harness.ws_server._tick_thread.is_alive())

    def test_ergonomics_line_height_and_margins_reconcile_with_smart_text_fit(self) -> None:
        from playwright.sync_api import sync_playwright

        self.harness.set_script(STUDIO_SCRIPT_PARAGRAPHS)
        with sync_playwright() as p:
            browser = p.chromium.launch(headless=True)
            context = browser.new_context(viewport={"width": 1280, "height": 720})
            page = context.new_page()
            try:
                page.goto(self.harness.url, wait_until="domcontentloaded")
                page.wait_for_function("() => window.__danteSmartFit && window.__danteSmartFit.getWords().length > 0")
                # Apply ergonomics via synthetic render state with Smart Text Fit OFF -> lineHeight & padding must survive
                result = page.evaluate(
                    """() => {
                        const tc = document.getElementById('text-container');
                        window._danteErg = { marginPercent: 0.2, lineSpacingMultiplier: 1.6, eyeLineStyle: 'bar', emphasisColor: '#FFD60A' };
                        document.getElementById('smart-reset-btn').click();
                        const offState = {
                            lineHeight: tc.style.lineHeight,
                            paddingLeft: tc.style.paddingLeft,
                            paddingRight: tc.style.paddingRight,
                        };
                        // Enable Smart Text Fit -> ergonomics paddingLeft/paddingRight must clear to prevent double margins
                        document.getElementById('smart-fit-btn').click();
                        const onState = {
                            lineHeight: tc.style.lineHeight,
                            paddingLeft: tc.style.paddingLeft,
                            paddingRight: tc.style.paddingRight,
                            maxWidth: tc.style.maxWidth,
                        };
                        // Disable Smart Text Fit again -> ergonomics styles must be restored
                        document.getElementById('smart-reset-btn').click();
                        const restoredState = {
                            lineHeight: tc.style.lineHeight,
                            paddingLeft: tc.style.paddingLeft,
                            paddingRight: tc.style.paddingRight,
                        };
                        return { offState, onState, restoredState };
                    }"""
                )
                self.assertEqual(result["offState"]["lineHeight"], "1.85")
                self.assertEqual(result["offState"]["paddingLeft"], "20%")
                self.assertEqual(result["offState"]["paddingRight"], "20%")
                self.assertEqual(result["onState"]["paddingLeft"], "")
                self.assertEqual(result["onState"]["paddingRight"], "")
                self.assertTrue(result["onState"]["maxWidth"].endswith("px"))
                self.assertEqual(result["restoredState"]["lineHeight"], "1.85")
                self.assertEqual(result["restoredState"]["paddingLeft"], "20%")
                self.assertEqual(result["restoredState"]["paddingRight"], "20%")
            finally:
                context.close()
                browser.close()


if __name__ == "__main__":
    unittest.main()
