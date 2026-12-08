//
//  DanteStudioControlsTests.swift
//  TextreamTests (macOS)
//
//  Unit tests for DanteStudioControls helpers (hex color swatch parsing,
//  finite/range clamping for DanteStudioThinProgressBar, and canonical
//  glossary alignment across core macOS models).
//

import SwiftUI
import XCTest
@testable import Textream

@MainActor
final class DanteStudioControlsTests: XCTestCase {

    // MARK: - Hex Color Parsing

    func testParseHexColorAcceptsValidSixDigitHexStrings() {
        XCTAssertNotNil(DanteStudioInputField.parseHexColor("#FFFFFF"))
        XCTAssertNotNil(DanteStudioInputField.parseHexColor("#09090A"))
        XCTAssertNotNil(DanteStudioInputField.parseHexColor("38BDF8"))
        XCTAssertNotNil(DanteStudioInputField.parseHexColor("  #456af6  "))
    }

    func testParseHexColorRejectsMalformedInputs() {
        XCTAssertNil(DanteStudioInputField.parseHexColor(""))
        XCTAssertNil(DanteStudioInputField.parseHexColor("#"))
        XCTAssertNil(DanteStudioInputField.parseHexColor("#FFF"))
        XCTAssertNil(DanteStudioInputField.parseHexColor("#12345"))
        XCTAssertNil(DanteStudioInputField.parseHexColor("#1234567"))
        XCTAssertNil(DanteStudioInputField.parseHexColor("#GGGGGG"))
        XCTAssertNil(DanteStudioInputField.parseHexColor("not-a-color"))
    }

    // MARK: - Thin Progress Bar Clamping

    func testThinProgressBarClampsFiniteAndNonFiniteValues() {
        XCTAssertEqual(DanteStudioThinProgressBar.clampedProgress(0.0), 0.0, accuracy: 0.0001)
        XCTAssertEqual(DanteStudioThinProgressBar.clampedProgress(0.42), 0.42, accuracy: 0.0001)
        XCTAssertEqual(DanteStudioThinProgressBar.clampedProgress(1.0), 1.0, accuracy: 0.0001)

        // Out-of-range finite values clamp safely to [0, 1]
        XCTAssertEqual(DanteStudioThinProgressBar.clampedProgress(-0.25), 0.0, accuracy: 0.0001)
        XCTAssertEqual(DanteStudioThinProgressBar.clampedProgress(2.5), 1.0, accuracy: 0.0001)

        // Non-finite values must never crash or produce NaN geometry
        XCTAssertEqual(DanteStudioThinProgressBar.clampedProgress(.nan), 0.0, accuracy: 0.0001)
        XCTAssertEqual(DanteStudioThinProgressBar.clampedProgress(.infinity), 0.0, accuracy: 0.0001)
        XCTAssertEqual(DanteStudioThinProgressBar.clampedProgress(-.infinity), 0.0, accuracy: 0.0001)
    }

    // MARK: - Canonical Glossary Alignment

    func testCanonicalListeningModeLabels() {
        XCTAssertEqual(ListeningMode.wordTracking.label, "Smart Follow")
        XCTAssertEqual(ListeningMode.classic.label, "Classic Auto-Scroll")
        XCTAssertEqual(ListeningMode.wordTracking.rawValue, "wordTracking")
        XCTAssertEqual(ListeningMode.classic.rawValue, "classic")
    }

    func testControlKitInitializationSmoke() {
        let palette = DantePalette(colorScheme: .dark)
        let button = DanteStudioButton("Start Prompter", icon: "play.fill", style: .primary, palette: palette) {}
        let pill = DanteStudioStatusPill(label: "Ready", color: palette.statusSuccess)
        let bar = DanteStudioThinProgressBar(progress: 0.5, tint: palette.accent, palette: palette)
        XCTAssertEqual(button.title, "Start Prompter")
        XCTAssertEqual(pill.label, "Ready")
        XCTAssertEqual(bar.progress, 0.5, accuracy: 0.0001)
    }
}
