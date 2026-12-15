//
//  WCAGContrastTests.swift
//  TextreamTests
//
//  Exact WCAG 2.1 sRGB linearization + alpha-compositing contrast verification (`#146` Phase 5 / TEST-6)
//  testing real live `DantePalette`, `NotchSettings`, `WordFlowLayout`, and `CueBrightness` production values,
//  plus 5-category Settings completeness and DirectorServer HTTP/marker security contracts.
//

import AppKit
import SwiftUI
import XCTest
@testable import Textream

final class WCAGContrastTests: XCTestCase {

    private struct SRGB {
        let r: Double
        let g: Double
        let b: Double
        let a: Double

        init(r: Double, g: Double, b: Double, a: Double = 1.0) {
            self.r = r
            self.g = g
            self.b = b
            self.a = a
        }

        init(_ color: Color) {
            let nsColor = NSColor(color)
            guard let srgb = nsColor.usingColorSpace(.sRGB) else {
                XCTFail("Failed to convert SwiftUI Color to sRGB: \(color)")
                self.r = 0; self.g = 0; self.b = 0; self.a = 1
                return
            }
            self.r = Double(srgb.redComponent)
            self.g = Double(srgb.greenComponent)
            self.b = Double(srgb.blueComponent)
            self.a = Double(srgb.alphaComponent)
        }

        func withAlpha(_ alpha: Double) -> SRGB {
            SRGB(r: r, g: g, b: b, a: alpha)
        }

        func composited(over background: SRGB) -> SRGB {
            SRGB(
                r: r * a + background.r * (1.0 - a),
                g: g * a + background.g * (1.0 - a),
                b: b * a + background.b * (1.0 - a),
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

    func testAllRemediatedProductionWCAGContrastPairsMeetAA() {
        let darkPalette = DantePalette(colorScheme: .dark)
        let lightPalette = DantePalette(colorScheme: .light)
        let pureWhite = SRGB(r: 1.0, g: 1.0, b: 1.0)
        let pureBlack = SRGB(r: 0.0, g: 0.0, b: 0.0)

        // 1. Live Dark-mode accentText on Dark surface and canvasBackground >= 4.5:1
        let darkAccentText = SRGB(darkPalette.accentText)
        let darkSurface = SRGB(darkPalette.surface)
        let darkCanvas = SRGB(darkPalette.canvasBackground)
        XCTAssertGreaterThanOrEqual(darkAccentText.contrastRatio(against: darkSurface), 4.5)
        XCTAssertGreaterThanOrEqual(darkAccentText.contrastRatio(against: darkCanvas), 4.5)

        // 2. Live Floating Glass dark scrim floor (NotchSettings.minGlassScrimOpacity) over bright white desktop vs white text >= 4.5:1
        let glassScrimOverWhite = pureBlack
            .withAlpha(NotchSettings.minGlassScrimOpacity)
            .composited(over: pureWhite)
        XCTAssertGreaterThanOrEqual(pureWhite.contrastRatio(against: glassScrimOverWhite), 4.5)

        // 3. Live pinned overlay transparency floor (1 - NotchSettings.maxOverlayTransparencyOpacity) over bright white desktop >= 3.0:1 large text
        let pinnedScrimOpacity = 1.0 - NotchSettings.maxOverlayTransparencyOpacity
        let pinnedOverWhite = SRGB(darkPalette.sidebarBackground)
            .withAlpha(pinnedScrimOpacity)
            .composited(over: pureWhite)
        XCTAssertGreaterThanOrEqual(pureWhite.contrastRatio(against: pinnedOverWhite), 3.0)

        // 4. Default CueBrightness (.medium) unread opacity over black overlay >= 3.0:1 large-text AA
        let mediumCue = pureWhite
            .withAlpha(CueBrightness.medium.unreadOpacity)
            .composited(over: pureBlack)
        XCTAssertGreaterThanOrEqual(mediumCue.contrastRatio(against: pureBlack), 3.0)

        // 5. Live WordFlowLayout.resolvedReadWordOpacity (standard & increased contrast) over black overlay
        let readStandard = pureWhite
            .withAlpha(WordFlowLayout.resolvedReadWordOpacity(increasedContrast: false))
            .composited(over: pureBlack)
        let readIncreased = pureWhite
            .withAlpha(WordFlowLayout.resolvedReadWordOpacity(increasedContrast: true))
            .composited(over: pureBlack)
        XCTAssertGreaterThanOrEqual(readStandard.contrastRatio(against: pureBlack), 3.5)
        XCTAssertGreaterThanOrEqual(readIncreased.contrastRatio(against: pureBlack), 6.0)

        // 6. Live Light-mode accentText on Light surface >= 4.5:1
        let lightAccentText = SRGB(lightPalette.accentText)
        let lightSurface = SRGB(lightPalette.surface)
        XCTAssertGreaterThanOrEqual(lightAccentText.contrastRatio(against: lightSurface), 4.5)

        // 7. Live Dark-mode textTertiary on keycapBackground >= 4.5:1
        let darkTertiary = SRGB(darkPalette.textTertiary)
        let darkKeycap = SRGB(darkPalette.keycapBackground)
        XCTAssertGreaterThanOrEqual(darkTertiary.contrastRatio(against: darkKeycap), 4.5)

        // 8. Live statusWarningText on both Light and Dark surfaces >= 4.5:1
        XCTAssertGreaterThanOrEqual(SRGB(darkPalette.statusWarningText).contrastRatio(against: darkSurface), 4.5)
        XCTAssertGreaterThanOrEqual(SRGB(lightPalette.statusWarningText).contrastRatio(against: lightSurface), 4.5)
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

    func testDirectorServerHTTPRequestValidationBlocksDNSRebindingAndNonGET() {
        let validIndex = Data("GET /?mirror=1 HTTP/1.1\r\nHost: 192.168.1.42:7575\r\n\r\n".utf8)
        XCTAssertEqual(DirectorServer.validateHTTPRequest(validIndex, expectedHTTPPort: 7575), .serveIndex)

        let validFavicon = Data("GET /favicon.ico HTTP/1.1\r\nHost: localhost:7575\r\n\r\n".utf8)
        XCTAssertEqual(DirectorServer.validateHTTPRequest(validFavicon, expectedHTTPPort: 7575), .noContent)

        let unknownPath = Data("GET /admin HTTP/1.1\r\nHost: localhost:7575\r\n\r\n".utf8)
        XCTAssertEqual(DirectorServer.validateHTTPRequest(unknownPath, expectedHTTPPort: 7575), .notFound)

        let postMethod = Data("POST / HTTP/1.1\r\nHost: localhost:7575\r\n\r\n".utf8)
        XCTAssertEqual(DirectorServer.validateHTTPRequest(postMethod, expectedHTTPPort: 7575), .methodNotAllowed)

        let dnsRebinding = Data("GET / HTTP/1.1\r\nHost: attacker.example.com:7575\r\n\r\n".utf8)
        XCTAssertEqual(DirectorServer.validateHTTPRequest(dnsRebinding, expectedHTTPPort: 7575), .forbidden)

        let userInfoSpoof = Data("GET / HTTP/1.1\r\nHost: evil@localhost:7575\r\n\r\n".utf8)
        XCTAssertEqual(DirectorServer.validateHTTPRequest(userInfoSpoof, expectedHTTPPort: 7575), .forbidden)

        let missingHost = Data("GET / HTTP/1.1\r\n\r\n".utf8)
        XCTAssertEqual(DirectorServer.validateHTTPRequest(missingHost, expectedHTTPPort: 7575), .forbidden)

        let duplicateHost = Data("GET / HTTP/1.1\r\nHost: localhost:7575\r\nHost: attacker.example.com:7575\r\n\r\n".utf8)
        XCTAssertEqual(DirectorServer.validateHTTPRequest(duplicateHost, expectedHTTPPort: 7575), .forbidden)
    }

    func testDirectorServerSanitizesZeroWidthBOMAndSpacedFormulaMarkers() {
        XCTAssertEqual(DirectorServer.sanitizedMarkerLabel("\u{FEFF}\u{200B}= +@Good Take"), "Good Take")
        XCTAssertEqual(DirectorServer.sanitizedMarkerLabel("Line\u{2028}One\u{061C}"), "LineOne")
        XCTAssertNil(DirectorServer.sanitizedMarkerLabel("  =  +  -  @  "))
    }

    func testPackagingWCAGContrastPairsMeetAA() {
        let darkPalette = DantePalette(colorScheme: .dark)
        let lightPalette = DantePalette(colorScheme: .light)
        let pureWhite = SRGB(r: 1.0, g: 1.0, b: 1.0)
        let pureBlack = SRGB(r: 0.0, g: 0.0, b: 0.0)

        // Packaging badge accentText over accentSubtle composited on Dark & Light surface >= 4.5:1
        let darkSubtleOnSurface = SRGB(darkPalette.accentSubtle).composited(over: SRGB(darkPalette.surface))
        let lightSubtleOnSurface = SRGB(lightPalette.accentSubtle).composited(over: SRGB(lightPalette.surface))
        XCTAssertGreaterThanOrEqual(SRGB(darkPalette.accentText).contrastRatio(against: darkSubtleOnSurface), 4.5)
        XCTAssertGreaterThanOrEqual(SRGB(lightPalette.accentText).contrastRatio(against: lightSubtleOnSurface), 4.5)

        // YouTube 70-char truncation warning statusWarningText on Dark & Light surface >= 4.5:1
        XCTAssertGreaterThanOrEqual(SRGB(darkPalette.statusWarningText).contrastRatio(against: SRGB(darkPalette.surface)), 4.5)
        XCTAssertGreaterThanOrEqual(SRGB(lightPalette.statusWarningText).contrastRatio(against: SRGB(lightPalette.surface)), 4.5)

        // Lightbox opaque dark scrim (Color.black.opacity(0.78)) over bright white thumbnail vs white text >= 4.5:1
        let lightboxScrimOverWhite = pureBlack.withAlpha(0.78).composited(over: pureWhite)
        XCTAssertGreaterThanOrEqual(pureWhite.contrastRatio(against: lightboxScrimOverWhite), 4.5)
    }

    func testTableReadHighlightAndDockTokensMeetWCAGAA() {
        let dark = DantePalette(colorScheme: .dark)
        let light = DantePalette(colorScheme: .light)

        // Active word highlight wash + underline + dock WPM pill text (`#45`, `UX-6`)
        let darkElevated = SRGB(dark.elevatedSurface)
        let lightElevated = SRGB(light.elevatedSurface)
        XCTAssertGreaterThanOrEqual(SRGB(dark.accentText).contrastRatio(against: darkElevated), 4.5)
        XCTAssertGreaterThanOrEqual(SRGB(light.accentText).contrastRatio(against: lightElevated), 4.5)
        XCTAssertGreaterThanOrEqual(SRGB(dark.textPrimary).contrastRatio(against: darkElevated), 7.0)
        XCTAssertGreaterThanOrEqual(SRGB(light.textPrimary).contrastRatio(against: lightElevated), 7.0)

        // Word highlight wash composited over surface keeps textPrimary >= 4.5:1 in both appearances
        // across standard (0.22) and Increased Contrast (0.35) modes (`M8`)
        for washAlpha in [0.22, 0.35] {
            let darkHighlightBg = SRGB(dark.accentText).withAlpha(washAlpha).composited(over: SRGB(dark.surface))
            let lightHighlightBg = SRGB(light.accentText).withAlpha(washAlpha).composited(over: SRGB(light.surface))
            XCTAssertGreaterThanOrEqual(SRGB(dark.textPrimary).contrastRatio(against: darkHighlightBg), 4.5)
            XCTAssertGreaterThanOrEqual(SRGB(light.textPrimary).contrastRatio(against: lightHighlightBg), 4.5)
        }
    }

    func testStageCueTokensMeetWCAGContrastAcrossLightDarkAndIncreasedContrast() {
        let lightCard = SRGB(DantePalette(colorScheme: .light).settingsCardBackground)
        let darkCard = SRGB(DantePalette(colorScheme: .dark).settingsCardBackground)

        let lightStd = DantePalette.stageCueTokens(isDark: false, increasedContrast: false)
        let lightStdBg = SRGB(
            r: lightStd.background.red,
            g: lightStd.background.green,
            b: lightStd.background.blue,
            a: lightStd.background.alpha
        ).composited(over: lightCard)
        let lightStdFg = SRGB(r: lightStd.foreground.red, g: lightStd.foreground.green, b: lightStd.foreground.blue)
        XCTAssertGreaterThanOrEqual(lightStdFg.contrastRatio(against: lightStdBg), 5.7)

        let lightHC = DantePalette.stageCueTokens(isDark: false, increasedContrast: true)
        let lightHCBg = SRGB(
            r: lightHC.background.red,
            g: lightHC.background.green,
            b: lightHC.background.blue,
            a: lightHC.background.alpha
        ).composited(over: lightCard)
        let lightHCFg = SRGB(r: lightHC.foreground.red, g: lightHC.foreground.green, b: lightHC.foreground.blue)
        XCTAssertGreaterThanOrEqual(lightHCFg.contrastRatio(against: lightHCBg), 7.5)

        let darkStd = DantePalette.stageCueTokens(isDark: true, increasedContrast: false)
        let darkStdBg = SRGB(
            r: darkStd.background.red,
            g: darkStd.background.green,
            b: darkStd.background.blue,
            a: darkStd.background.alpha
        ).composited(over: darkCard)
        let darkStdFg = SRGB(r: darkStd.foreground.red, g: darkStd.foreground.green, b: darkStd.foreground.blue)
        XCTAssertGreaterThanOrEqual(darkStdFg.contrastRatio(against: darkStdBg), 6.5)

        let darkHC = DantePalette.stageCueTokens(isDark: true, increasedContrast: true)
        let darkHCBg = SRGB(
            r: darkHC.background.red,
            g: darkHC.background.green,
            b: darkHC.background.blue,
            a: darkHC.background.alpha
        ).composited(over: darkCard)
        let darkHCFg = SRGB(r: darkHC.foreground.red, g: darkHC.foreground.green, b: darkHC.foreground.blue)
        XCTAssertGreaterThanOrEqual(darkHCFg.contrastRatio(against: darkHCBg), 8.5)
    }
}
