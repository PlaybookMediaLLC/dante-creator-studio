//
//  SmartTextFitTests.swift
//  TextreamTests
//
//  Unit tests for Smart Text Fit priority-ordered layout optimization,
//  camera/lens viewing-area safe zones, readability bounds, script preservation,
//  NotchSettings persistence, SettingsSearchIndex, and BrowserServer HTML.
//

import CoreGraphics
import Foundation
import XCTest
@testable import Textream

final class SmartTextFitTests: XCTestCase {

    private let multiParagraphScript = """
    Welcome back to the studio. Look directly into the camera lens and breathe steadily before your opening hook.

    Today we are testing Smart Text Fit, which optimizes line spacing, paragraph spacing, and margins first before touching font size.

    Keeping your text comfortably framed inside the camera viewing area reduces eye sweep and keeps your delivery natural and engaging.

    Take a calm pause at the end of every paragraph so each idea lands cleanly with your audience.
    """

    private let shortScript = "Welcome back to the studio. Look straight into the lens."

    // MARK: - Priority Order Verification

    func testOptimizationPriorityAdjustsLineSpacingThenParagraphThenMarginsThenFontSizeLast() {
        let tokens = SmartTextFitEngine.tokenizeForLayout(multiParagraphScript)
        let viewport = CGSize(width: 440, height: 220)
        let safeZone = CameraLensPreset.laptopNotch.defaultSafeZone
        let bounds = SmartTextFitReadabilityBounds.macOverlay
        let baseFont: CGFloat = 20

        let baseline = SmartTextFitEngine.evaluate(
            adjustment: 0.0,
            words: tokens.words,
            paragraphBreakIndices: tokens.paragraphBreakIndices,
            baseFontSize: baseFont,
            viewport: viewport,
            safeZone: safeZone,
            bounds: bounds
        )

        // Band 1: Line spacing ONLY
        let stage1 = SmartTextFitEngine.evaluate(
            adjustment: -0.15,
            words: tokens.words,
            paragraphBreakIndices: tokens.paragraphBreakIndices,
            baseFontSize: baseFont,
            viewport: viewport,
            safeZone: safeZone,
            bounds: bounds
        )
        XCTAssertEqual(stage1.activeStages, [.lineSpacing])
        XCTAssertLessThan(stage1.lineSpacingMultiplier, baseline.lineSpacingMultiplier)
        XCTAssertEqual(stage1.paragraphSpacing, baseline.paragraphSpacing, accuracy: 0.001)
        XCTAssertEqual(stage1.textColumnWidth, baseline.textColumnWidth, accuracy: 0.001)
        XCTAssertEqual(stage1.fontSize, baseline.fontSize, accuracy: 0.001)

        // Band 2: Line spacing + Paragraph spacing (margins & font size unchanged)
        let stage2 = SmartTextFitEngine.evaluate(
            adjustment: -0.38,
            words: tokens.words,
            paragraphBreakIndices: tokens.paragraphBreakIndices,
            baseFontSize: baseFont,
            viewport: viewport,
            safeZone: safeZone,
            bounds: bounds
        )
        XCTAssertEqual(stage2.activeStages, [.lineSpacing, .paragraphSpacing])
        XCTAssertLessThan(stage2.paragraphSpacing, baseline.paragraphSpacing)
        XCTAssertEqual(stage2.textColumnWidth, baseline.textColumnWidth, accuracy: 0.001)
        XCTAssertEqual(stage2.fontSize, baseline.fontSize, accuracy: 0.001)

        // Band 3: Line spacing + Paragraph spacing + Text width/margins (font size STILL unchanged)
        let stage3 = SmartTextFitEngine.evaluate(
            adjustment: -0.60,
            words: tokens.words,
            paragraphBreakIndices: tokens.paragraphBreakIndices,
            baseFontSize: baseFont,
            viewport: viewport,
            safeZone: safeZone,
            bounds: bounds
        )
        XCTAssertEqual(stage3.activeStages, [.lineSpacing, .paragraphSpacing, .marginsAndWidth])
        XCTAssertGreaterThan(stage3.textColumnWidth, baseline.textColumnWidth)
        XCTAssertLessThanOrEqual(stage3.textColumnWidth, stage3.safeZoneRect.width)
        XCTAssertEqual(stage3.fontSize, baseline.fontSize, accuracy: 0.001)

        // Band 4: Font size adjusted as last resort, respecting readability floor
        let stage4 = SmartTextFitEngine.evaluate(
            adjustment: -0.90,
            words: tokens.words,
            paragraphBreakIndices: tokens.paragraphBreakIndices,
            baseFontSize: baseFont,
            viewport: viewport,
            safeZone: safeZone,
            bounds: bounds
        )
        XCTAssertEqual(stage4.activeStages, [.lineSpacing, .paragraphSpacing, .marginsAndWidth, .fontSize])
        XCTAssertLessThan(stage4.fontSize, baseline.fontSize)
        XCTAssertGreaterThanOrEqual(stage4.fontSize, bounds.minFontSize)
    }

    // MARK: - Automatic Fit Text (Compression, Expansion, Readability Floor)

    func testFitTextCompressesOverflowingScriptWithinSafeZone() {
        let viewport = CGSize(width: 1280, height: 720)
        let safeZone = CameraLensPreset.externalMonitor.defaultSafeZone
        let bounds = SmartTextFitReadabilityBounds.fullscreenDisplay
        let baseFont: CGFloat = 56

        let baseline = SmartTextFitEngine.resolve(
            script: multiParagraphScript,
            baseFontSize: baseFont,
            viewport: viewport,
            configuration: SmartTextFitConfiguration(
                isEnabled: true,
                autoFit: false,
                adjustment: 0,
                lensPreset: .externalMonitor,
                safeZone: safeZone
            ),
            bounds: bounds
        )
        XCTAssertFalse(baseline.fitsInSafeZone, "Baseline should overflow the monitor safe zone so compression is required")

        let fitted = SmartTextFitEngine.resolve(
            script: multiParagraphScript,
            baseFontSize: baseFont,
            viewport: viewport,
            configuration: SmartTextFitConfiguration(
                isEnabled: true,
                autoFit: true,
                adjustment: 0,
                lensPreset: .externalMonitor,
                safeZone: safeZone
            ),
            bounds: bounds
        )
        XCTAssertLessThan(fitted.effectiveAdjustment, 0)
        XCTAssertTrue(fitted.fitsInSafeZone)
        XCTAssertGreaterThanOrEqual(fitted.fontSize, bounds.minFontSize)
        XCTAssertLessThanOrEqual(fitted.textColumnWidth, fitted.safeZoneRect.width)
    }

    func testFitTextExpandsSparseScriptWithoutOverflowingSafeZone() {
        let viewport = CGSize(width: 1280, height: 720)
        let safeZone = CameraLensPreset.dslrMirrorless.defaultSafeZone
        let bounds = SmartTextFitReadabilityBounds.fullscreenDisplay
        let baseFont: CGFloat = 44

        let baseline = SmartTextFitEngine.resolve(
            script: shortScript,
            baseFontSize: baseFont,
            viewport: viewport,
            configuration: SmartTextFitConfiguration(
                isEnabled: true,
                autoFit: false,
                adjustment: 0,
                lensPreset: .dslrMirrorless,
                safeZone: safeZone
            ),
            bounds: bounds
        )
        XCTAssertLessThan(baseline.fillRatio, SmartTextFitEngine.fitExpansionTriggerFill)

        let expanded = SmartTextFitEngine.resolve(
            script: shortScript,
            baseFontSize: baseFont,
            viewport: viewport,
            configuration: SmartTextFitConfiguration(
                isEnabled: true,
                autoFit: true,
                adjustment: 0,
                lensPreset: .dslrMirrorless,
                safeZone: safeZone
            ),
            bounds: bounds
        )
        XCTAssertGreaterThan(expanded.effectiveAdjustment, 0)
        XCTAssertGreaterThan(expanded.lineSpacingMultiplier, baseline.lineSpacingMultiplier)
        XCTAssertGreaterThanOrEqual(expanded.fontSize, baseline.fontSize)
        XCTAssertLessThanOrEqual(expanded.fontSize, bounds.maxFontSize)
        XCTAssertTrue(expanded.fitsInSafeZone)
        XCTAssertLessThanOrEqual(expanded.textColumnWidth, expanded.safeZoneRect.width)
    }

    func testVeryLongScriptStopsAtReadabilityFloorInsteadOfBecomingUnreadable() {
        let longScript = Array(repeating: multiParagraphScript, count: 12).joined(separator: "\n\n")
        let bounds = SmartTextFitReadabilityBounds.macOverlay
        let result = SmartTextFitEngine.resolve(
            script: longScript,
            baseFontSize: 22,
            viewport: CGSize(width: 380, height: 180),
            configuration: SmartTextFitConfiguration(isEnabled: true, autoFit: true, lensPreset: .laptopNotch),
            bounds: bounds
        )
        XCTAssertEqual(result.effectiveAdjustment, -1.0, accuracy: 0.001)
        XCTAssertEqual(result.fontSize, bounds.minFontSize, accuracy: 0.01)
        XCTAssertTrue(result.reachedReadabilityFloor)
    }

    // MARK: - Camera / Lens Presets & Safe Zone Containment

    func testAllCameraLensPresetsResolveStrictlyInsideViewportAndHorizontallyCentered() {
        let viewports = [
            CGSize(width: 390, height: 844),
            CGSize(width: 844, height: 390),
            CGSize(width: 1024, height: 768),
            CGSize(width: 1920, height: 1080),
            CGSize(width: 340, height: 150)
        ]

        for preset in CameraLensPreset.allCases {
            for vp in viewports {
                let rect = preset.defaultSafeZone.resolvedRect(in: vp)
                XCTAssertGreaterThanOrEqual(rect.minX, 0)
                XCTAssertGreaterThanOrEqual(rect.minY, 0)
                XCTAssertLessThanOrEqual(rect.maxX, vp.width + 0.01)
                XCTAssertLessThanOrEqual(rect.maxY, vp.height + 0.01)
                XCTAssertEqual(rect.midX, vp.width * 0.5, accuracy: 0.5)
            }
        }
    }

    func testTokenizationPreservesExactScriptWordsWithoutModification() {
        let original = "Hello [smile] world!\n\nSecond paragraph with 123 numbers and 日本語."
        let tokens = SmartTextFitEngine.tokenizeForLayout(original)
        XCTAssertEqual(tokens.words, splitPromptTextIntoWords(original))
        XCTAssertTrue(tokens.paragraphBreakIndices.contains(3))
    }

    // MARK: - NotchSettings Persistence & Factory Reset

    func testNotchSettingsPersistsAndResetsSmartTextFitPreferences() throws {
        let suiteName = "com.dante.tests.smartfit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        settings.smartTextFitEnabled = true
        settings.smartTextFitAutoFit = true
        settings.applySmartTextFitPreset(.dslrMirrorless)
        settings.stepCompressSmartTextFit()
        settings.smartTextFitShowGuide = false

        let reloaded = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertTrue(reloaded.smartTextFitEnabled)
        XCTAssertFalse(reloaded.smartTextFitAutoFit)
        XCTAssertEqual(reloaded.smartTextFitLensPreset, .dslrMirrorless)
        XCTAssertEqual(reloaded.smartTextFitAdjustment, -0.20, accuracy: 0.001)
        XCTAssertFalse(reloaded.smartTextFitShowGuide)

        reloaded.resetToDefaults()
        XCTAssertFalse(reloaded.smartTextFitEnabled)
        XCTAssertFalse(reloaded.smartTextFitAutoFit)
        XCTAssertEqual(reloaded.smartTextFitAdjustment, 0.0, accuracy: 0.001)
        XCTAssertEqual(reloaded.smartTextFitLensPreset, .laptopNotch)
        XCTAssertTrue(reloaded.smartTextFitShowGuide)
    }

    // MARK: - Settings Search & BrowserServer HTML Verification

    func testSettingsSearchFindsSmartTextFitAndCameraSafeZone() {
        let fitResults = SettingsSearchIndex.search("smart text fit")
        XCTAssertTrue(fitResults.contains(where: { $0.id == "reading.smartTextFit" }))

        let lensResults = SettingsSearchIndex.search("dslr safe zone")
        XCTAssertTrue(lensResults.contains(where: { $0.id == "reading.cameraSafeZone" }))
    }

    func testBrowserServerHTMLContainsSmartTextFitControlsAndGuide() {
        let html = BrowserServer.generateHTML(wsPort: 7374)
        XCTAssertTrue(html.contains("id=\"smart-fit-btn\""))
        XCTAssertTrue(html.contains("id=\"smart-compress-btn\""))
        XCTAssertTrue(html.contains("id=\"smart-expand-btn\""))
        XCTAssertTrue(html.contains("id=\"smart-reset-btn\""))
        XCTAssertTrue(html.contains("id=\"smart-slider\""))
        XCTAssertTrue(html.contains("id=\"font-size-indicator\""))
        XCTAssertTrue(html.contains("id=\"safe-zone-guide\""))
        XCTAssertTrue(html.contains("id=\"lens-preset-select\""))
        XCTAssertTrue(html.contains("id=\"smart-autofit-toggle\""))
        XCTAssertTrue(html.contains("id=\"preview-modal\""))
        XCTAssertTrue(html.contains("id=\"mirror-btn\""))
        XCTAssertTrue(html.contains("const WSP=7374"))
    }

    // MARK: - Disabled State, Expansion Priority, Edge Cases & Performance

    func testDisabledConfigurationReturnsNeutralBaseline() {
        let config = SmartTextFitConfiguration(
            isEnabled: false,
            autoFit: true,
            adjustment: -0.9,
            lensPreset: .dslrMirrorless
        )
        let result = SmartTextFitEngine.resolve(
            script: multiParagraphScript,
            baseFontSize: 22,
            viewport: CGSize(width: 440, height: 220),
            configuration: config,
            bounds: .macOverlay
        )
        XCTAssertEqual(result.effectiveAdjustment, 0.0, accuracy: 0.001)
        XCTAssertEqual(result.fontSize, 22, accuracy: 0.001)
        XCTAssertTrue(result.activeStages.isEmpty)
    }

    func testExpansionPriorityAdjustsLineSpacingThenParagraphThenMarginsThenFontSizeLast() {
        let tokens = SmartTextFitEngine.tokenizeForLayout(shortScript)
        let viewport = CGSize(width: 1280, height: 720)
        let safeZone = CameraLensPreset.dslrMirrorless.defaultSafeZone
        let bounds = SmartTextFitReadabilityBounds.fullscreenDisplay
        let baseFont: CGFloat = 44

        let baseline = SmartTextFitEngine.evaluate(
            adjustment: 0.0, words: tokens.words, paragraphBreakIndices: tokens.paragraphBreakIndices,
            baseFontSize: baseFont, viewport: viewport, safeZone: safeZone, bounds: bounds
        )
        let stage1 = SmartTextFitEngine.evaluate(
            adjustment: 0.15, words: tokens.words, paragraphBreakIndices: tokens.paragraphBreakIndices,
            baseFontSize: baseFont, viewport: viewport, safeZone: safeZone, bounds: bounds
        )
        XCTAssertEqual(stage1.activeStages, [.lineSpacing])
        XCTAssertGreaterThan(stage1.lineSpacingMultiplier, baseline.lineSpacingMultiplier)
        XCTAssertEqual(stage1.paragraphSpacing, baseline.paragraphSpacing, accuracy: 0.001)
        XCTAssertEqual(stage1.fontSize, baseline.fontSize, accuracy: 0.001)

        let stage2 = SmartTextFitEngine.evaluate(
            adjustment: 0.38, words: tokens.words, paragraphBreakIndices: tokens.paragraphBreakIndices,
            baseFontSize: baseFont, viewport: viewport, safeZone: safeZone, bounds: bounds
        )
        XCTAssertEqual(stage2.activeStages, [.lineSpacing, .paragraphSpacing])
        XCTAssertGreaterThan(stage2.paragraphSpacing, baseline.paragraphSpacing)
        XCTAssertEqual(stage2.fontSize, baseline.fontSize, accuracy: 0.001)

        let stage3 = SmartTextFitEngine.evaluate(
            adjustment: 0.60, words: tokens.words, paragraphBreakIndices: tokens.paragraphBreakIndices,
            baseFontSize: baseFont, viewport: viewport, safeZone: safeZone, bounds: bounds
        )
        XCTAssertEqual(stage3.activeStages, [.lineSpacing, .paragraphSpacing, .marginsAndWidth])
        XCTAssertGreaterThan(stage3.textColumnWidth, baseline.textColumnWidth)
        XCTAssertEqual(stage3.fontSize, baseline.fontSize, accuracy: 0.001)

        let stage4 = SmartTextFitEngine.evaluate(
            adjustment: 0.90, words: tokens.words, paragraphBreakIndices: tokens.paragraphBreakIndices,
            baseFontSize: baseFont, viewport: viewport, safeZone: safeZone, bounds: bounds
        )
        XCTAssertEqual(stage4.activeStages, [.lineSpacing, .paragraphSpacing, .marginsAndWidth, .fontSize])
        XCTAssertGreaterThan(stage4.fontSize, baseline.fontSize)
        XCTAssertLessThanOrEqual(stage4.fontSize, bounds.maxFontSize)
    }

    func testEmptyScriptAndZeroViewportHandleGracefullyWithoutNaN() {
        let result = SmartTextFitEngine.resolve(
            script: "   \n\n  ",
            baseFontSize: 20,
            viewport: .zero,
            configuration: SmartTextFitConfiguration(isEnabled: true, autoFit: true),
            bounds: .macOverlay
        )
        XCTAssertTrue(result.fontSize.isFinite)
        XCTAssertTrue(result.safeZoneRect.width.isFinite)
        XCTAssertTrue(result.safeZoneRect.height.isFinite)
        XCTAssertEqual(result.estimatedLineCount, 0)
    }

    func testVerticallyMirroredSafeZoneReflectsYWithinStageHeight() {
        let result = SmartTextFitEngine.resolve(
            script: shortScript,
            baseFontSize: 40,
            viewport: CGSize(width: 1280, height: 720),
            configuration: SmartTextFitConfiguration(isEnabled: true, lensPreset: .externalMonitor),
            bounds: .fullscreenDisplay
        )
        let mirrored = result.withVerticallyMirroredSafeZone(in: 720)
        XCTAssertEqual(mirrored.safeZoneRect.minX, result.safeZoneRect.minX, accuracy: 0.01)
        XCTAssertEqual(mirrored.safeZoneRect.width, result.safeZoneRect.width, accuracy: 0.01)
        XCTAssertEqual(mirrored.safeZoneRect.height, result.safeZoneRect.height, accuracy: 0.01)
        XCTAssertEqual(mirrored.safeZoneRect.minY, 720 - result.safeZoneRect.maxY, accuracy: 0.01)
    }

    func testNotchSettingsClampsNaNAndInfiniteSmartTextFitValues() throws {
        let suiteName = "com.dante.tests.smartfit.nan.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        // Non-finite values recover safely to finite defaults without infinite didSet recursion
        settings.smartTextFitAdjustment = .nan
        XCTAssertTrue(settings.smartTextFitAdjustment.isFinite)
        XCTAssertEqual(settings.smartTextFitAdjustment, 0.0, accuracy: 0.001)

        settings.smartTextFitSafeZoneWidth = .infinity
        XCTAssertTrue(settings.smartTextFitSafeZoneWidth.isFinite)
        XCTAssertEqual(settings.smartTextFitSafeZoneWidth, 0.76, accuracy: 0.001)

        settings.smartTextFitSafeZoneHeight = -.infinity
        XCTAssertTrue(settings.smartTextFitSafeZoneHeight.isFinite)
        XCTAssertEqual(settings.smartTextFitSafeZoneHeight, 0.56, accuracy: 0.001)

        settings.smartTextFitSafeZoneVerticalOffset = .nan
        XCTAssertTrue(settings.smartTextFitSafeZoneVerticalOffset.isFinite)
        XCTAssertEqual(settings.smartTextFitSafeZoneVerticalOffset, -0.10, accuracy: 0.001)

        // Finite out-of-range values clamp to documented safe-zone bounds
        settings.smartTextFitSafeZoneWidth = 5.0
        XCTAssertEqual(settings.smartTextFitSafeZoneWidth, CameraSafeZone.maxWidthRatio, accuracy: 0.001)

        settings.smartTextFitSafeZoneHeight = -2.0
        XCTAssertEqual(settings.smartTextFitSafeZoneHeight, CameraSafeZone.minHeightRatio, accuracy: 0.001)

        settings.smartTextFitSafeZoneVerticalOffset = 2.0
        XCTAssertEqual(settings.smartTextFitSafeZoneVerticalOffset, CameraSafeZone.maxVerticalOffsetRatio, accuracy: 0.001)

        settings.smartTextFitSafeZoneVerticalOffset = -2.0
        XCTAssertEqual(settings.smartTextFitSafeZoneVerticalOffset, CameraSafeZone.minVerticalOffsetRatio, accuracy: 0.001)
    }

    func testFiftyThousandWordScriptResolvesQuicklyWithEarlyExitCap() {
        let bigWords = (0..<50_000).map { ["prompter", "reads", "the", "next", "line."][$0 % 5] }
        let start = CFAbsoluteTimeGetCurrent()
        let adj = SmartTextFitEngine.computeOptimalFitAdjustment(
            words: bigWords,
            paragraphBreakIndices: [10_000, 20_000, 30_000, 40_000],
            baseFontSize: 48,
            viewport: CGSize(width: 1280, height: 720),
            safeZone: CameraLensPreset.externalMonitor.defaultSafeZone,
            bounds: .fullscreenDisplay
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertEqual(adj, -1.0, accuracy: 0.001)
        XCTAssertLessThan(elapsed, 0.5, "50k-word solver should short-circuit early well under 500ms")
    }
}
