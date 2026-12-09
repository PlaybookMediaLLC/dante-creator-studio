//
//  DanteStudioControlsIOSTests.swift
//  TextreamiOSTests
//
//  Swift Testing unit suite for DanteStudioControlsIOS hex color parsing,
//  non-finite progress clamping, icon-only accessibility labeling, and
//  canonical iOS glossary alignment.
//

import SwiftUI
import Testing
@testable import TextreamiOS

@MainActor
@Suite("DanteStudioControlsIOS Unit Suite")
struct DanteStudioControlsIOSTests {

    @Test("Hex swatch parser accepts valid 6-digit hex strings with or without #")
    func parseHexColorValid() {
        #expect(DanteIOSInputField.parseHexColor("#FFFFFF") != nil)
        #expect(DanteIOSInputField.parseHexColor("#09090A") != nil)
        #expect(DanteIOSInputField.parseHexColor("38BDF8") != nil)
        #expect(DanteIOSInputField.parseHexColor("  #456af6 ") != nil)
    }

    @Test("Hex swatch parser rejects incomplete, empty, or non-hex inputs")
    func parseHexColorInvalid() {
        #expect(DanteIOSInputField.parseHexColor("") == nil)
        #expect(DanteIOSInputField.parseHexColor("#") == nil)
        #expect(DanteIOSInputField.parseHexColor("#FFF") == nil)
        #expect(DanteIOSInputField.parseHexColor("#12345") == nil)
        #expect(DanteIOSInputField.parseHexColor("#1234567") == nil)
        #expect(DanteIOSInputField.parseHexColor("#ZZZZZZ") == nil)
    }

    @Test("Thin progress bar clamps negative, >1, NaN, and infinite values safely")
    func thinProgressBarClamping() {
        #expect(DanteIOSThinProgressBar.clampedProgress(0.0) == 0.0)
        #expect(DanteIOSThinProgressBar.clampedProgress(0.65) == 0.65)
        #expect(DanteIOSThinProgressBar.clampedProgress(1.0) == 1.0)
        #expect(DanteIOSThinProgressBar.clampedProgress(-1.0) == 0.0)
        #expect(DanteIOSThinProgressBar.clampedProgress(3.2) == 1.0)
        #expect(DanteIOSThinProgressBar.clampedProgress(.nan) == 0.0)
        #expect(DanteIOSThinProgressBar.clampedProgress(.infinity) == 0.0)
        #expect(DanteIOSThinProgressBar.clampedProgress(-.infinity) == 0.0)
    }

    @Test("iOS FollowMode preserves persisted rawValues while using canonical glossary labels")
    func canonicalFollowModeLabels() {
        #expect(FollowMode.wordTracking.label == "Smart Follow")
        #expect(FollowMode.classic.label == "Classic Auto-Scroll")
        #expect(FollowMode.wordTracking.shortLabel == "Smart Follow")
        #expect(FollowMode.classic.shortLabel == "Auto-Scroll")
        #expect(FollowMode.wordTracking.rawValue == "wordTracking")
        #expect(FollowMode.classic.rawValue == "classic")
    }

    @Test("Icon-only DanteIOSButton preserves explicit accessibility label")
    func iconOnlyButtonAccessibilityLabel() {
        let palette = DantePalette(colorScheme: .dark)
        let button = DanteIOSButton(
            "",
            icon: "icloud.and.arrow.up",
            style: .secondary,
            compact: true,
            accessibilityLabel: "Sync approval state to iCloud",
            palette: palette
        ) {}
        #expect(button.title.isEmpty)
        #expect(button.accessibilityLabelText == "Sync approval state to iCloud")
    }
}
