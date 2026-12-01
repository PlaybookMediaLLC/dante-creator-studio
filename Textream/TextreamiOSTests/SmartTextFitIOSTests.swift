import CoreGraphics
import Foundation
import Testing
@testable import TextreamiOS

@Suite("Smart Text Fit iOS")
struct SmartTextFitIOSTests {
    private let sampleScript = """
    Welcome to today's episode. Keep your eyes close to the camera lens while reading naturally.

    Smart Text Fit adjusts line spacing, paragraph spacing, and horizontal margins before changing font size.

    Switch between portrait and landscape anytime and the text stays comfortably inside your camera viewing zone.
    """

    @MainActor
    @Test
    func appModelPersistsSmartTextFitConfigurationAndForwardsToSessionConfig() {
        let suiteName = "com.dante.ios.tests.smartfit.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        model.smartTextFit.isEnabled = true
        model.smartTextFit.applyPreset(.tablet)
        model.smartTextFit.stepCompress()
        model.smartTextFit.autoFit = true

        let sessionConfig = model.configuration()
        #expect(sessionConfig.smartTextFit.isEnabled)
        #expect(sessionConfig.smartTextFit.lensPreset == .tablet)
        #expect(sessionConfig.smartTextFit.autoFit)

        let displaySettings = PromptDisplaySettings(configuration: sessionConfig)
        #expect(displaySettings.smartTextFit == sessionConfig.smartTextFit)

        let reloaded = AppModel(defaults: defaults)
        #expect(reloaded.smartTextFit == model.smartTextFit)
    }

    @Test
    func responsiveCalculationsFitAcrossPortraitLandscapePhoneAndTablet() {
        let stages: [(CGSize, Bool, CGFloat)] = [
            (CGSize(width: 390, height: 844), false, 44),
            (CGSize(width: 844, height: 390), false, 38),
            (CGSize(width: 820, height: 1180), true, 48),
            (CGSize(width: 1180, height: 820), true, 44)
        ]

        for (stageSize, isTablet, baseFont) in stages {
            let bounds = SmartTextFitReadabilityBounds.ios(isTablet: isTablet)
            let config = SmartTextFitConfiguration(
                isEnabled: true,
                autoFit: true,
                lensPreset: isTablet ? .tablet : .smartphone
            )
            let result = SmartTextFitEngine.resolve(
                script: sampleScript,
                baseFontSize: baseFont,
                viewport: stageSize,
                configuration: config,
                bounds: bounds
            )
            #expect(result.fontSize >= bounds.minFontSize)
            #expect(result.fontSize <= bounds.maxFontSize)
            #expect(result.textColumnWidth <= result.safeZoneRect.width + 0.01)
            #expect(result.safeZoneRect.minX >= 0)
            #expect(result.safeZoneRect.maxX <= stageSize.width + 0.01)
            #expect(result.safeZoneRect.minY >= 0)
            #expect(result.safeZoneRect.maxY <= stageSize.height + 0.01)
        }
    }

    @Test
    func oneTapCompressExpandAndResetMutateStatePredictably() {
        var config = SmartTextFitConfiguration.defaultForIOS(isTablet: false)
        #expect(!config.isEnabled)
        #expect(config.adjustment == 0)

        config.stepCompress()
        #expect(config.isEnabled)
        #expect(abs(config.adjustment - (-0.20)) < 0.001)

        config.stepExpand()
        config.stepExpand()
        #expect(abs(config.adjustment - 0.20) < 0.001)

        config.resetFormatting()
        #expect(!config.isEnabled)
        #expect(config.adjustment == 0)
        #expect(!config.autoFit)
    }

    @Test
    func disabledConfigurationReturnsNeutralBaselineAndIPadDefaultsToTabletPreset() {
        let tabletDefault = SmartTextFitConfiguration.defaultForIOS(isTablet: true)
        #expect(tabletDefault.lensPreset == .tablet)
        #expect(!tabletDefault.isEnabled)

        var disabled = tabletDefault
        disabled.autoFit = true
        disabled.adjustment = -0.8
        let result = SmartTextFitEngine.resolve(
            script: sampleScript,
            baseFontSize: 44,
            viewport: CGSize(width: 820, height: 1180),
            configuration: disabled,
            bounds: .ios(isTablet: true)
        )
        #expect(result.effectiveAdjustment == 0)
        #expect(result.fontSize == 44)
        #expect(result.activeStages.isEmpty)
    }

    @MainActor
    @Test
    func displaySettingsAndNonisolatedTokenizationWorkWithErgonomicsAndSmartTextFit() async {
        let suiteName = "com.dante.ios.tests.smartfit.erg.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        model.readingMarginPercent = 0.2
        model.lineSpacingMultiplier = 1.4
        model.eyeLineIndicatorStyle = .arrowsAndBar
        model.smartTextFit = .defaultForIOS(isTablet: false)
        model.smartTextFit.isEnabled = true

        let config = model.configuration()
        let display = PromptDisplaySettings(configuration: config)
        #expect(display.smartTextFit.isEnabled)
        #expect(abs(display.readingMarginPercent - 0.2) < 0.001)
        #expect(abs(display.lineSpacingMultiplier - 1.4) < 0.001)
        #expect(display.eyeLineIndicatorStyle == .arrowsAndBar)

        let offMainActorResult = await Task.detached {
            let parsed = PromptMarkupParser.parse("# Chapter\nHello **world** today")
            let tokenized = SmartTextFitEngine.tokenizeForLayout(parsed.plainText)
            let words = splitPromptTextIntoWords(parsed.plainText)
            return (parsed.chapterHeadings.map(\.title), tokenized.words, words)
        }.value
        #expect(offMainActorResult.0 == ["Chapter"])
        #expect(offMainActorResult.1 == ["Chapter", "Hello", "world", "today"])
        #expect(offMainActorResult.2 == ["Chapter", "Hello", "world", "today"])
    }
}
