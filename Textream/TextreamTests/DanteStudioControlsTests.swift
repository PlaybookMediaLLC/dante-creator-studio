//
//  DanteStudioControlsTests.swift
//  TextreamTests (macOS)
//
//  Unit tests for DanteStudioControls helpers (hex color swatch parsing,
//  finite/range clamping for DanteStudioThinProgressBar, and canonical
//  glossary alignment across core macOS models).
//

import AppKit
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
        let button = DanteStudioButton("Start Prompter", icon: "play.fill", shortcutBadge: "⌘↩", style: .primary, palette: palette) {}
        let recButton = DanteStudioButton("Stop Prompter", icon: "stop.fill", style: .recording, palette: palette) {}
        let destructiveButton = DanteStudioButton("Delete", style: .destructive, palette: palette) {}
        let pill = DanteStudioStatusPill(label: "Ready", color: palette.statusSuccess)
        let bar = DanteStudioThinProgressBar(progress: 0.5, tint: palette.accent, palette: palette)
        XCTAssertEqual(button.title, "Start Prompter")
        XCTAssertEqual(button.shortcutBadge, "⌘↩")
        XCTAssertEqual(recButton.style, .recording)
        XCTAssertEqual(destructiveButton.style, .destructive)
        XCTAssertEqual(pill.label, "Ready")
        XCTAssertEqual(bar.progress, 0.5, accuracy: 0.0001)
    }

    func testDesignTokensAndAdaptiveLayoutGeometryContracts() {
        XCTAssertEqual(DanteLayout.sidebarWidth, 240)
        XCTAssertEqual(DanteLayout.inspectorWidth, 280)
        XCTAssertEqual(DanteLayout.stageBarHeight, 44)
        XCTAssertEqual(DanteLayout.documentMaxWidth, 820)
        XCTAssertEqual(DanteLayout.workspaceGutter(forAvailableWidth: 640), 16)
        XCTAssertEqual(DanteLayout.workspaceGutter(forAvailableWidth: 1000), 24)
        XCTAssertEqual(DanteLayout.documentHorizontalPadding(forAvailableWidth: 640), 20)
        XCTAssertEqual(DanteLayout.documentHorizontalPadding(forAvailableWidth: 1000), 32)
        XCTAssertNil(DanteMotion.easeInOut(DanteMotion.stageSwitch, reduceMotion: true))
        XCTAssertNotNil(DanteMotion.easeInOut(DanteMotion.stageSwitch, reduceMotion: false))
    }

    func testHighlightingTextEditorStageCuesAndAppearanceSwitchPreserveState() {
        var scriptText = "Opening line.\n\n[Pause]\n\nSecond line [Look at camera]."
        var caret: Int? = nil
        var liveCaret = 0

        let makeEditor: (Bool?) -> HighlightingTextEditor = { hcOverride in
            HighlightingTextEditor(
                text: Binding(get: { scriptText }, set: { scriptText = $0 }),
                font: .systemFont(ofSize: 16, weight: .regular),
                caretPosition: Binding(get: { caret }, set: { caret = $0 }),
                editorCaretPosition: Binding(get: { liveCaret }, set: { liveCaret = $0 }),
                increasedContrastOverride: hcOverride
            )
        }

        let host = NSHostingView(rootView: makeEditor(false).preferredColorScheme(.light).frame(width: 720, height: 400))
        host.frame = NSRect(x: 0, y: 0, width: 720, height: 400)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        defer { window.orderOut(nil) }

        func findTextView(in view: NSView) -> SpeakabilityTextView? {
            if let tv = view as? SpeakabilityTextView { return tv }
            for sub in view.subviews {
                if let found = findTextView(in: sub) { return found }
            }
            return nil
        }

        guard let textView = findTextView(in: host), let storage = textView.textStorage else {
            XCTFail("Expected SpeakabilityTextView inside HighlightingTextEditor")
            return
        }

        XCTAssertTrue(textView.layoutManager is StageCueLayoutManager)
        let pauseRange = (storage.string as NSString).range(of: "[Pause]")
        XCTAssertNotEqual(pauseRange.location, NSNotFound)

        let lightAttrs = storage.attributes(at: pauseRange.location, effectiveRange: nil)
        let lightCueColor = (lightAttrs[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB)
        let expectedLight = DantePalette.stageCueTokens(isDark: false, increasedContrast: false).foreground
        XCTAssertNotNil(lightCueColor)
        XCTAssertEqual(Double(lightCueColor?.redComponent ?? -1), expectedLight.red, accuracy: 0.01)
        XCTAssertEqual(Double(lightCueColor?.greenComponent ?? -1), expectedLight.green, accuracy: 0.01)
        XCTAssertEqual(Double(lightCueColor?.blueComponent ?? -1), expectedLight.blue, accuracy: 0.01)
        XCTAssertTrue(lightAttrs[.danteStageCuePillBackground] is NSColor)
        let paragraphStyle = lightAttrs[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(paragraphStyle?.paragraphSpacing, 12)
        XCTAssertGreaterThanOrEqual(paragraphStyle?.lineSpacing ?? 0, 5)

        // Push a genuine undoable edit so undo preservation is non-vacuously verified across appearance switches
        textView.insertText("Lead-in. ", replacementRange: NSRange(location: 0, length: 0))
        let updatedPauseRange = (storage.string as NSString).range(of: "[Pause]")
        XCTAssertNotEqual(updatedPauseRange.location, NSNotFound)
        let savedSelection = NSRange(location: 4, length: 5)
        textView.setSelectedRange(savedSelection)
        let canUndoBefore = textView.speakabilityCoordinator?.editorUndoManager.canUndo ?? false
        XCTAssertTrue(canUndoBefore, "Real user edit must register an undoable action before appearance change")
        let originalText = storage.string

        // Light -> Dark transition must restyle stage cues while preserving content, selection, and undo stack
        window.appearance = NSAppearance(named: .darkAqua)
        host.appearance = NSAppearance(named: .darkAqua)
        host.rootView = makeEditor(false).preferredColorScheme(.dark).frame(width: 720, height: 400)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))

        XCTAssertEqual(storage.string, originalText)
        XCTAssertEqual(textView.selectedRange(), savedSelection)
        XCTAssertTrue(textView.speakabilityCoordinator?.editorUndoManager.canUndo ?? false)
        let darkAttrs = storage.attributes(at: updatedPauseRange.location, effectiveRange: nil)
        let darkCueColor = (darkAttrs[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB)
        let expectedDark = DantePalette.stageCueTokens(isDark: true, increasedContrast: false).foreground
        XCTAssertEqual(Double(darkCueColor?.redComponent ?? -1), expectedDark.red, accuracy: 0.01)
        XCTAssertEqual(Double(darkCueColor?.greenComponent ?? -1), expectedDark.green, accuracy: 0.01)
        XCTAssertEqual(Double(darkCueColor?.blueComponent ?? -1), expectedDark.blue, accuracy: 0.01)

        // Increased Contrast Light transition must add pill border and apply exact HC foreground token
        window.appearance = NSAppearance(named: .aqua)
        host.appearance = NSAppearance(named: .aqua)
        host.rootView = makeEditor(true).preferredColorScheme(.light).frame(width: 720, height: 400)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.06))

        let hcAttrs = storage.attributes(at: updatedPauseRange.location, effectiveRange: nil)
        let hcCueColor = (hcAttrs[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB)
        let expectedLightHC = DantePalette.stageCueTokens(isDark: false, increasedContrast: true).foreground
        XCTAssertEqual(Double(hcCueColor?.redComponent ?? -1), expectedLightHC.red, accuracy: 0.01)
        XCTAssertEqual(Double(hcCueColor?.greenComponent ?? -1), expectedLightHC.green, accuracy: 0.01)
        XCTAssertEqual(Double(hcCueColor?.blueComponent ?? -1), expectedLightHC.blue, accuracy: 0.01)
        XCTAssertTrue(hcAttrs[.danteStageCuePillBorder] is NSColor)
        XCTAssertEqual(textView.selectedRange(), savedSelection)
        XCTAssertTrue(textView.speakabilityCoordinator?.editorUndoManager.canUndo ?? false)
    }
}
