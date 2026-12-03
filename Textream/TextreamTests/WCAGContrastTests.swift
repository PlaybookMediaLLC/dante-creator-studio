//
//  WCAGContrastTests.swift
//  TextreamTests
//
//  Exact WCAG 2.1 sRGB linearization + alpha-compositing contrast verification (`#146` Phase 5 / TEST-6)
//  covering all 7 remediated contrast pairs plus 5-category Settings completeness.
//

import XCTest
@testable import Textream

final class WCAGContrastTests: XCTestCase {

    private struct SRGB {
        let r: Double
        let g: Double
        let b: Double
        let a: Double

        init(_ r255: Double, _ g255: Double, _ b255: Double, a: Double = 1.0) {
            self.r = r255 / 255.0
            self.g = g255 / 255.0
            self.b = b255 / 255.0
            self.a = a
        }

        func composited(over background: SRGB) -> SRGB {
            SRGB(
                (r * a + background.r * (1.0 - a)) * 255.0,
                (g * a + background.g * (1.0 - a)) * 255.0,
                (b * a + background.b * (1.0 - a)) * 255.0,
                a: 1.0
            )
        }

        var relativeLuminance: Double {
            func linearize(_ c: Double) -> Double {
                c <= 0.04045 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
        }

        func contrastRatio(against other: SRGB) -> Double {
            let l1 = max(relativeLuminance, other.relativeLuminance)
            let l2 = min(relativeLuminance, other.relativeLuminance)
            return (l1 + 0.05) / (l2 + 0.05)
        }
    }

    func testAllSevenRemediatedWCAGContrastPairsMeetAA() {
        // 1. Dark-mode accentText (#7B98FF) on Dark surface (#1C1C20) and canvasBackground (#121215)
        let darkAccentText = SRGB(123, 152, 255)
        let darkSurface = SRGB(28, 28, 32)
        let darkCanvas = SRGB(18, 18, 21)
        XCTAssertGreaterThanOrEqual(darkAccentText.contrastRatio(against: darkSurface), 4.5)
        XCTAssertGreaterThanOrEqual(darkAccentText.contrastRatio(against: darkCanvas), 4.5)

        // 2. Light-mode Floating Glass scrim (black @ >= 0.55 over bright white desktop) vs white prompter text
        let whiteDesktop = SRGB(255, 255, 255)
        let lightGlassScrim = SRGB(0, 0, 0, a: 0.55).composited(over: whiteDesktop)
        let whiteText = SRGB(255, 255, 255)
        XCTAssertGreaterThanOrEqual(whiteText.contrastRatio(against: lightGlassScrim), 4.5)

        // 3. Default CueBrightness (.medium) unread opacity over black overlay >= 3.0:1 large-text AA
        let blackOverlay = SRGB(0, 0, 0)
        let mediumCue = SRGB(255, 255, 255, a: CueBrightness.medium.unreadOpacity).composited(over: blackOverlay)
        XCTAssertGreaterThanOrEqual(mediumCue.contrastRatio(against: blackOverlay), 3.0)

        // 4. MarqueeTextView read-word opacity (0.45 standard, 0.60 increased contrast) over black overlay
        let readStandard = SRGB(255, 255, 255, a: 0.45).composited(over: blackOverlay)
        let readIncreased = SRGB(255, 255, 255, a: 0.60).composited(over: blackOverlay)
        XCTAssertGreaterThanOrEqual(readStandard.contrastRatio(against: blackOverlay), 3.5)
        XCTAssertGreaterThanOrEqual(readIncreased.contrastRatio(against: blackOverlay), 6.0)

        // 5. Clamped glass scrim floor (0.45) over light desktop vs white prompter text >= 3.0:1 large text
        let floorScrim = SRGB(0, 0, 0, a: 0.45).composited(over: whiteDesktop)
        XCTAssertGreaterThanOrEqual(whiteText.contrastRatio(against: floorScrim), 3.0)

        // 6. Light-mode accentText (#2D4FD6) on Light surface (#FFFFFF) >= 4.5:1
        let lightAccentText = SRGB(45, 79, 214)
        XCTAssertGreaterThanOrEqual(lightAccentText.contrastRatio(against: whiteDesktop), 4.5)

        // 7. Dark-mode textTertiary (#9696A0) on keycapBackground (#2B2B2E) >= 4.5:1
        let darkTertiary = SRGB(150, 150, 160)
        let darkKeycap = SRGB(43, 43, 46)
        XCTAssertGreaterThanOrEqual(darkTertiary.contrastRatio(against: darkKeycap), 4.5)
    }

    func testFiveSettingsCategoriesCoverAllThirteenSettingsTabsWithoutDuplicates() {
        XCTAssertEqual(SettingsCategory.allCases.count, 5)
        let flattened = SettingsCategory.allCases.flatMap(\.tabs)
        XCTAssertEqual(flattened.count, SettingsTab.allCases.count)
        XCTAssertEqual(Set(flattened), Set(SettingsTab.allCases))
        for tab in SettingsTab.allCases {
            XCTAssertTrue(tab.category.tabs.contains(tab), "\(tab) must belong to its declared category")
        }
    }
}
