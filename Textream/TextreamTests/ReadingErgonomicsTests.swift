//
//  ReadingErgonomicsTests.swift
//  TextreamTests
//
//  Unit tests for **bold** vocal emphasis parsing, inline # chapter headings,
//  reading margin/line-spacing geometry, WCAG emphasis colors, BrowserState
//  payload discipline, SettingsSearchIndex, and NotchSettings persistence.
//

import Foundation
import SwiftUI
import XCTest
@testable import Textream

final class ReadingErgonomicsTests: XCTestCase {

    // MARK: - PromptMarkupParser & PromptScript

    func testBoldEmphasisStripsDelimitersAndPreservesCleanSpokenWords() {
        let raw = "Welcome **everyone** to un**be**lievable **live video** today!"
        let parsed = PromptMarkupParser.parse(raw)
        XCTAssertEqual(parsed.plainText, "Welcome everyone to unbelievable live video today!")
        XCTAssertFalse(parsed.plainText.contains("**"))
        XCTAssertEqual(parsed.emphasisRanges.count, 3)

        let script = PromptScript(raw)
        XCTAssertEqual(script.text, parsed.plainText)
        XCTAssertEqual(script.words.map(\.text), ["Welcome", "everyone", "to", "unbelievable", "live", "video", "today!"])
        XCTAssertFalse(script.words[0].isEmphasized)
        XCTAssertTrue(script.words[1].isEmphasized)
        XCTAssertTrue(script.words[3].isEmphasized)
        XCTAssertEqual(script.words[3].emphasisSubranges, [2..<4])
        XCTAssertTrue(script.words[4].isEmphasized)
        XCTAssertTrue(script.words[5].isEmphasized)
        XCTAssertFalse(script.words[6].isEmphasized)
    }

    func testInlineChapterHeadingIsNonSpokenAndExcludedFromWordMetrics() {
        let raw = "# Opening Hook\nWelcome back [smile] **creators**."
        let script = PromptScript(raw)

        XCTAssertEqual(script.chapterHeadings.count, 1)
        XCTAssertEqual(script.chapterHeadings[0].title, "Opening Hook")
        XCTAssertFalse(script.text.contains("[Opening Hook]"))

        let spokenWords = script.words.filter { !$0.isAnnotation }
        XCTAssertEqual(spokenWords.map(\.text), ["Welcome", "back", "creators."])
        XCTAssertTrue(script.words.filter(\.isChapterHeading).allSatisfy(\.isAnnotation))

        let metrics = ScriptMetrics.measure(text: raw, wordsPerMinute: 150)
        XCTAssertEqual(metrics.spokenWordCount, 3)
    }

    func testUTF16RawAndPlainOffsetMappingRoundTripsWithEmojiAndBold() {
        let raw = "🎬 Hello **world** today"
        let parsed = PromptMarkupParser.parse(raw)
        XCTAssertEqual(parsed.plainText, "🎬 Hello world today")

        // Plain offset 8 points at 'w' in "world"; raw offset 10 skips "**"
        let utf16Raw = parsed.utf16RawOffset(forPlainCharOffset: 8)
        let roundTrippedPlain = parsed.plainCharOffset(forUTF16RawOffset: utf16Raw)
        XCTAssertEqual(roundTrippedPlain, 8)
    }

    func testRTLBaseDirectionIgnoresLatinChapterHeading() {
        let script = PromptScript("# Chapter 1\nمرحبا بكم في الاستوديو")
        XCTAssertEqual(script.direction, .rightToLeft)
    }

    // MARK: - Reading Ergonomics Layout & Bounds

    func testReadingErgonomicsLineSpacingMatchesLegacyDefaults() {
        // Default 1.2x preserves exact legacy macOS spacing (ratio > 1.5 ? 2 : 8)
        XCTAssertEqual(
            ReadingErgonomicsLayout.macOSLineSpacing(fontPointSize: 20, intrinsicLineHeight: 36, multiplier: 1.2),
            2,
            accuracy: 0.01
        )
        XCTAssertEqual(
            ReadingErgonomicsLayout.macOSLineSpacing(fontPointSize: 20, intrinsicLineHeight: 20, multiplier: 1.2),
            8,
            accuracy: 0.01
        )
        // Larger multipliers increase spacing monotonically
        let looser = ReadingErgonomicsLayout.macOSLineSpacing(fontPointSize: 20, intrinsicLineHeight: 36, multiplier: 2.0)
        XCTAssertGreaterThan(looser, 14)

        // Default 1.2x preserves exact legacy iOS spacing max(8, size * 0.28)
        XCTAssertEqual(
            ReadingErgonomicsLayout.iOSLineSpacing(fontPointSize: 44, multiplier: 1.2),
            max(8, 44 * 0.28),
            accuracy: 0.01
        )
        XCTAssertGreaterThan(
            ReadingErgonomicsLayout.iOSLineSpacing(fontPointSize: 44, multiplier: 2.0),
            ReadingErgonomicsLayout.iOSLineSpacing(fontPointSize: 44, multiplier: 1.2)
        )
    }

    func testHorizontalInsetsPreserveMinimumReadableWidthAndSafeArea() {
        // Narrow phone with huge safe area + max 35% margin must still guarantee minTextWidth
        let insets = ReadingErgonomicsLayout.horizontalInsets(
            containerWidth: 320,
            baseLeading: 56,
            baseTrailing: 16,
            marginPercent: 0.35,
            minTextWidth: 180
        )
        let readableWidth = 320 - insets.leading - insets.trailing
        XCTAssertGreaterThanOrEqual(readableWidth, 180 - 0.5)
        XCTAssertGreaterThanOrEqual(insets.leading, 56)
        XCTAssertGreaterThanOrEqual(insets.trailing, 16)
    }

    func testEmphasisColorAutoDiffersFromPrimaryColorAndHasValidHex() {
        let hexPattern = #/^#[0-9A-F]{6}$/#
        for preset in EmphasisColorPreset.allCases {
            let hex = preset.cssHex(primaryColorRawValue: "white")
            XCTAssertNotNil(hex.wholeMatch(of: hexPattern), "Invalid hex \(hex) for \(preset)")
        }
        // Auto should pick a distinct color when primary is yellow vs white
        XCTAssertNotEqual(
            EmphasisColorPreset.auto.cssHex(primaryColorRawValue: "yellow"),
            EmphasisColorPreset.yellow.cssHex(primaryColorRawValue: "yellow")
        )
    }

    // MARK: - Settings Persistence, Clamping, Reset & Search Index

    func testNotchSettingsClampsPersistsAndResetsErgonomicsAndImportPreferences() throws {
        let suiteName = "com.dante.tests.ergonomics.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertEqual(settings.readingMarginPercent, 0.0, accuracy: 0.0001)
        XCTAssertEqual(settings.lineSpacingMultiplier, 1.2, accuracy: 0.0001)
        XCTAssertEqual(settings.eyeLineIndicatorStyle, .off)
        XCTAssertEqual(settings.emphasisColorPreset, .auto)
        XCTAssertTrue(settings.splitMarkdownOnHeadings)
        XCTAssertEqual(settings.markdownHeadingSplitLevel, .h1Only)

        // Clamping guards
        settings.readingMarginPercent = 0.99
        XCTAssertEqual(settings.readingMarginPercent, ReadingErgonomicsBounds.marginRange.upperBound, accuracy: 0.0001)
        settings.lineSpacingMultiplier = 9.0
        XCTAssertEqual(settings.lineSpacingMultiplier, ReadingErgonomicsBounds.lineSpacingRange.upperBound, accuracy: 0.0001)

        settings.eyeLineIndicatorStyle = .arrowsAndBar
        settings.emphasisColorPreset = .blue
        settings.splitMarkdownOnHeadings = false
        settings.markdownHeadingSplitLevel = .h1AndH2

        // Reload in new instance
        let reloaded = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertEqual(reloaded.readingMarginPercent, ReadingErgonomicsBounds.marginRange.upperBound, accuracy: 0.0001)
        XCTAssertEqual(reloaded.lineSpacingMultiplier, ReadingErgonomicsBounds.lineSpacingRange.upperBound, accuracy: 0.0001)
        XCTAssertEqual(reloaded.eyeLineIndicatorStyle, .arrowsAndBar)
        XCTAssertEqual(reloaded.emphasisColorPreset, .blue)
        XCTAssertFalse(reloaded.splitMarkdownOnHeadings)
        XCTAssertEqual(reloaded.markdownHeadingSplitLevel, .h1AndH2)

        // Factory reset restores defaults
        reloaded.resetToDefaults()
        XCTAssertEqual(reloaded.readingMarginPercent, 0.0, accuracy: 0.0001)
        XCTAssertEqual(reloaded.lineSpacingMultiplier, 1.2, accuracy: 0.0001)
        XCTAssertEqual(reloaded.eyeLineIndicatorStyle, .off)
        XCTAssertEqual(reloaded.emphasisColorPreset, .auto)
        XCTAssertTrue(reloaded.splitMarkdownOnHeadings)
        XCTAssertEqual(reloaded.markdownHeadingSplitLevel, .h1Only)
    }

    func testSettingsSearchIndexIncludesAllNewErgonomicsAndImportItems() {
        XCTAssertTrue(SettingsSearchIndex.search("eye-line").contains { $0.id == "reading.eyeLine" })
        XCTAssertTrue(SettingsSearchIndex.search("margins").contains { $0.id == "reading.margins" })
        XCTAssertTrue(SettingsSearchIndex.search("line spacing").contains { $0.id == "reading.lineSpacing" })
        XCTAssertTrue(SettingsSearchIndex.search("vocal emphasis").contains { $0.id == "reading.emphasisColor" })
        XCTAssertTrue(SettingsSearchIndex.search("markdown").contains { $0.id == "general.markdownImport" })
    }

    func testBrowserStateOmitsErgonomicsAndEmphasisOnProgressTicks() throws {
        let tick = BrowserState(
            words: nil,
            highlightedCharCount: 42,
            totalCharCount: 200,
            audioLevels: [0.2],
            isListening: true,
            isDone: false,
            fontColor: "#FFFFFF",
            cueColor: "#38BDF8",
            hasNextPage: false,
            isActive: true,
            highlightWords: true,
            lastSpokenText: "hello"
        )
        let tickJSON = String(decoding: try JSONEncoder().encode(tick), as: UTF8.self)
        XCTAssertFalse(tickJSON.contains("ergonomics"))
        XCTAssertFalse(tickJSON.contains("emphasizedWordIndices"))

        let contentPush = BrowserState(
            words: ["Hello", "world"],
            highlightedCharCount: 0,
            totalCharCount: 11,
            audioLevels: [],
            isListening: true,
            isDone: false,
            fontColor: "#FFFFFF",
            cueColor: "#38BDF8",
            hasNextPage: false,
            isActive: true,
            highlightWords: true,
            lastSpokenText: "",
            emphasizedWordIndices: [1],
            ergonomics: BrowserErgonomics(
                marginPercent: 0.15,
                lineSpacingMultiplier: 1.5,
                eyeLineStyle: EyeLineIndicatorStyle.arrows.rawValue,
                emphasisColor: "#FACC15"
            )
        )
        let contentJSON = String(decoding: try JSONEncoder().encode(contentPush), as: UTF8.self)
        XCTAssertTrue(contentJSON.contains("\"ergonomics\""))
        XCTAssertTrue(contentJSON.contains("\"emphasizedWordIndices\":[1]"))
    }

    func testDirectorRawTextNormalizationPreservesUTF16ReadBoundary() {
        let rawCRLF = "# Opening   Hook\r\nWelcome   **creators**   to  Dante."
        let normalized = DirectorServer.normalizeDirectorRawText(rawCRLF)
        XCTAssertFalse(normalized.contains("\r"))
        XCTAssertEqual(normalized, "# Opening Hook\nWelcome **creators** to Dante.")

        let parsed = PromptMarkupParser.parse(normalized)
        let targetWordRange = parsed.plainText.range(of: "creators")!
        let plainBoundary = parsed.plainText.distance(from: parsed.plainText.startIndex, to: targetWordRange.upperBound)
        let utf16RawBoundary = parsed.utf16RawOffset(forPlainCharOffset: plainBoundary)
        let roundTrippedPlain = parsed.plainCharOffset(forUTF16RawOffset: utf16RawBoundary)
        XCTAssertEqual(roundTrippedPlain, plainBoundary)
    }
}
