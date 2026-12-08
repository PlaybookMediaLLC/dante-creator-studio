//
//  SettingsModernizationTests.swift
//  TextreamTests
//
//  Unit tests for the modernized Settings navigation catalog, live search index,
//  network validation, palette tokens, color hex formatting, and isolated
//  factory reset behavior.
//

import Foundation
import SwiftUI
import XCTest
@testable import Textream

final class SettingsModernizationTests: XCTestCase {

    // MARK: - Sidebar Grouping & Tab Compatibility

    func testSidebarGroupsExhaustivelyPartitionAllSettingsTabsWithoutDuplicates() {
        let groupedTabs = SettingsSidebarGroup.allCases.flatMap(\.tabs)
        XCTAssertEqual(groupedTabs.count, SettingsTab.allCases.count)
        XCTAssertEqual(Set(groupedTabs), Set(SettingsTab.allCases))
        XCTAssertNil(SettingsSidebarGroup.core.title)
        XCTAssertEqual(SettingsSidebarGroup.voiceAndAI.title, "Voice & AI")
        XCTAssertEqual(SettingsSidebarGroup.studio.title, "Studio")
        XCTAssertEqual(SettingsSidebarGroup.integrations.title, "Integrations")
        XCTAssertEqual(SettingsSidebarGroup.system.title, "System")
    }

    func testLegacySettingsTabRawValuesAndMetadataRemainIntact() {
        let legacyTabs: [SettingsTab] = [
            .appearance, .guidance, .reading, .teleprompter, .external, .browser, .director
        ]
        for tab in legacyTabs {
            XCTAssertFalse(tab.rawValue.isEmpty)
            XCTAssertFalse(tab.label.isEmpty)
            XCTAssertFalse(tab.subtitle.isEmpty)
            XCTAssertFalse(tab.icon.isEmpty)
        }
        XCTAssertEqual(SettingsTab(rawValue: "appearance"), .appearance)
        XCTAssertEqual(SettingsTab(rawValue: "director"), .director)
        XCTAssertEqual(SettingsTab(rawValue: "browser"), .browser)
    }

    func testAllSettingsTabsHaveNonEmptyMetadataAndUniqueIDs() {
        let ids = SettingsTab.allCases.map(\.id)
        XCTAssertEqual(Set(ids).count, SettingsTab.allCases.count)

        for tab in SettingsTab.allCases {
            XCTAssertFalse(tab.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(tab.subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            XCTAssertFalse(tab.icon.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    // MARK: - Live Settings Search Index

    func testSearchIndexReturnsAllItemsForBlankQuery() {
        XCTAssertEqual(SettingsSearchIndex.search("").count, SettingsSearchIndex.allItems.count)
        XCTAssertEqual(SettingsSearchIndex.search("   \n  ").count, SettingsSearchIndex.allItems.count)
        XCTAssertEqual(SettingsSearchIndex.matchingTabs(for: ""), SettingsTab.allCases)
    }

    func testSearchIndexFindsExpectedSettingsAcrossAllCategories() {
        let presetResults = SettingsSearchIndex.search("creator format")
        XCTAssertTrue(presetResults.contains(where: { $0.id == "general.preset" }))

        let obsResults = SettingsSearchIndex.search("OBS WebSocket")
        XCTAssertTrue(obsResults.contains(where: { $0.tab == .obs }))

        let dyslexiaResults = SettingsSearchIndex.search("dyslexia")
        XCTAssertTrue(dyslexiaResults.contains(where: { $0.id == "appearance.font" }))

        let mirrorResults = SettingsSearchIndex.search("beamsplitter")
        XCTAssertTrue(mirrorResults.contains(where: { $0.tab == .external }))

        let pedalResults = SettingsSearchIndex.search("foot pedal")
        XCTAssertTrue(pedalResults.contains(where: { $0.tab == .shortcuts }))

        let resetResults = SettingsSearchIndex.search("factory reset")
        XCTAssertTrue(resetResults.contains(where: { $0.id == "about.reset" }))

        let bonjourResults = SettingsSearchIndex.search("bonjour pin")
        XCTAssertTrue(bonjourResults.contains(where: { $0.tab == .director }))

        let iCloudResults = SettingsSearchIndex.search("iCloud")
        XCTAssertTrue(iCloudResults.contains(where: { $0.id == "general.icloud" }))

        let preRollResults = SettingsSearchIndex.search("pre-roll")
        XCTAssertTrue(preRollResults.contains(where: { $0.id == "teleprompter.preroll" }))

        let globalHotkeyResults = SettingsSearchIndex.search("accessibility")
        XCTAssertTrue(globalHotkeyResults.contains(where: { $0.id == "shortcuts.globalHotkeys" }))

        let lanSyncResults = SettingsSearchIndex.search("local wifi bonjour")
        XCTAssertTrue(lanSyncResults.contains(where: { $0.id == "general.lanSync" }))

        let speakabilityResults = SettingsSearchIndex.search("speakability breath trap")
        XCTAssertTrue(speakabilityResults.contains(where: { $0.id == "reading.speakability" }))

        let breathThresholdResults = SettingsSearchIndex.search("breath threshold 22")
        XCTAssertTrue(breathThresholdResults.contains(where: { $0.id == "reading.breathThreshold" }))

        let pronunciationResults = SettingsSearchIndex.search("pronunciation hints")
        XCTAssertTrue(pronunciationResults.contains(where: { $0.id == "reading.pronunciationHints" }))

        let phoneticGuideResults = SettingsSearchIndex.search("phonetic ruby guides dictionary")
        XCTAssertTrue(phoneticGuideResults.contains(where: { $0.id == "reading.showPhoneticHints" && $0.tab == .reading }))
        XCTAssertNotEqual("reading.showPhoneticHints", "reading.pronunciationHints")

        let formatShortcutResults = SettingsSearchIndex.search("format teleprompter")
        XCTAssertTrue(formatShortcutResults.contains(where: { $0.id == "shortcuts.formatTeleprompter" }))

        let talkingPointsResults = SettingsSearchIndex.search("talking points cue cards")
        XCTAssertTrue(talkingPointsResults.contains(where: { $0.id == "teleprompter.displayMode" }))

        let cardTimerResults = SettingsSearchIndex.search("card timer")
        XCTAssertTrue(cardTimerResults.contains(where: { $0.id == "teleprompter.talkingPoints" }))

        let inlineEditResults = SettingsSearchIndex.search("inline edit")
        XCTAssertTrue(inlineEditResults.contains(where: { $0.id == "shortcuts.editInline" }))

        let rambleLLMResults = SettingsSearchIndex.search("ollama ramble local llm")
        XCTAssertTrue(rambleLLMResults.contains(where: { $0.id == "models.rambleLocalLLM" && $0.tab == .models }))

        let roughCutSilenceResults = SettingsSearchIndex.search("rough cut silence dead air")
        XCTAssertTrue(roughCutSilenceResults.contains(where: { $0.id == "general.roughCutSilence" && $0.tab == .general }))

        let roughCutPaddingResults = SettingsSearchIndex.search("breath pad room tone")
        XCTAssertTrue(roughCutPaddingResults.contains(where: { $0.id == "general.roughCutPadding" && $0.tab == .general }))

        let framingPreviewResults = SettingsSearchIndex.search("continuity camera rule of thirds")
        XCTAssertTrue(framingPreviewResults.contains(where: { $0.id == "teleprompter.framingPreview" && $0.tab == .teleprompter }))

        let framingPreRollResults = SettingsSearchIndex.search("pre-roll framing obs release")
        XCTAssertTrue(framingPreRollResults.contains(where: { $0.id == "teleprompter.framingPreRoll" && $0.tab == .teleprompter }))

        let geminiResults = SettingsSearchIndex.search("gemini api key proxy")
        XCTAssertTrue(geminiResults.contains(where: { $0.id == "connections.geminiAI" && $0.tab == .geminiAI }))

        let geminiModelResults = SettingsSearchIndex.search("nano banana hydrogen")
        XCTAssertTrue(geminiModelResults.contains(where: { $0.id == "connections.geminiModels" && $0.tab == .geminiAI }))

        let noResults = SettingsSearchIndex.search("nonexistent-xyz-token-12345")
        XCTAssertTrue(noResults.isEmpty)
        XCTAssertTrue(SettingsSearchIndex.matchingTabs(for: "nonexistent-xyz-token-12345").isEmpty)
    }

    func testSearchIndexIDsAreUniqueAndCoverEveryTab() {
        let ids = SettingsSearchIndex.allItems.map(\.id)
        XCTAssertEqual(Set(ids).count, SettingsSearchIndex.allItems.count)

        let indexedTabs = Set(SettingsSearchIndex.allItems.map(\.tab))
        XCTAssertEqual(indexedTabs, Set(SettingsTab.allCases))
    }

    // MARK: - Network Port & Host Validation

    func testNetworkValidatorChecksPortsCollisionsAndOBSHosts() {
        XCTAssertEqual(SettingsNetworkValidator.parseLANPort("7373"), 7373)
        XCTAssertEqual(SettingsNetworkValidator.parseLANPort("1024"), 1024)
        XCTAssertEqual(SettingsNetworkValidator.parseLANPort("65534"), 65534)
        XCTAssertNil(SettingsNetworkValidator.parseLANPort("1023"))
        XCTAssertNil(SettingsNetworkValidator.parseLANPort("65535"))
        XCTAssertNil(SettingsNetworkValidator.parseLANPort(""))
        XCTAssertNil(SettingsNetworkValidator.parseLANPort("abc"))

        XCTAssertEqual(SettingsNetworkValidator.parseOBSPort("1"), 1)
        XCTAssertEqual(SettingsNetworkValidator.parseOBSPort("4455"), 4455)
        XCTAssertEqual(SettingsNetworkValidator.parseOBSPort("65535"), 65535)
        XCTAssertNil(SettingsNetworkValidator.parseOBSPort("0"))
        XCTAssertNil(SettingsNetworkValidator.parseOBSPort("65536"))

        XCTAssertTrue(SettingsNetworkValidator.lanPortsCollide(7373, 7373))
        XCTAssertTrue(SettingsNetworkValidator.lanPortsCollide(7373, 7374))
        XCTAssertTrue(SettingsNetworkValidator.lanPortsCollide(7374, 7373))
        XCTAssertFalse(SettingsNetworkValidator.lanPortsCollide(7373, 7375))

        XCTAssertEqual(SettingsNetworkValidator.sanitizeOBSHost("  127.0.0.1 "), "127.0.0.1")
        XCTAssertEqual(SettingsNetworkValidator.sanitizeOBSHost("   "), "127.0.0.1")
        XCTAssertEqual(SettingsNetworkValidator.sanitizeOBSHost("studio-mac.local"), "studio-mac.local")
        XCTAssertEqual(SettingsNetworkValidator.sanitizeOBSHost("[::1]"), "[::1]")
        XCTAssertEqual(SettingsNetworkValidator.sanitizeOBSHost("::1"), "::1")
        XCTAssertNil(SettingsNetworkValidator.sanitizeOBSHost("ws://127.0.0.1"))
        XCTAssertNil(SettingsNetworkValidator.sanitizeOBSHost("127.0.0.1/path"))
        XCTAssertNil(SettingsNetworkValidator.sanitizeOBSHost("user@127.0.0.1"))
        XCTAssertNil(SettingsNetworkValidator.sanitizeOBSHost("127.0.0.1?x=1"))
        XCTAssertNil(SettingsNetworkValidator.sanitizeOBSHost("127.0.0.1#frag"))
        XCTAssertNil(SettingsNetworkValidator.sanitizeOBSHost("127.0.0.1:4455"))
        XCTAssertNil(SettingsNetworkValidator.sanitizeOBSHost("bad host"))

        XCTAssertTrue(SettingsNetworkValidator.isLoopbackHost("127.0.0.1"))
        XCTAssertTrue(SettingsNetworkValidator.isLoopbackHost("localhost"))
        XCTAssertTrue(SettingsNetworkValidator.isLoopbackHost("::1"))
        XCTAssertTrue(SettingsNetworkValidator.isLoopbackHost("[::1]"))
        XCTAssertFalse(SettingsNetworkValidator.isLoopbackHost("192.168.1.40"))
    }

    // MARK: - Color Hex & Palette Tokens

    func testFontColorPresetsProvideValidHexStrings() {
        let hexPattern = #/^#[0-9A-F]{6}$/#
        for preset in FontColorPreset.allCases {
            XCTAssertNotNil(
                preset.hexString.wholeMatch(of: hexPattern),
                "Preset \(preset.rawValue) has invalid hex string \(preset.hexString)"
            )
        }
    }

    func testDantePaletteExposesSettingsSurfaceTokens() {
        let light = DantePalette(colorScheme: .light)
        let dark = DantePalette(colorScheme: .dark)
        XCTAssertNotEqual(light.settingsCanvasBackground, dark.settingsCanvasBackground)
        XCTAssertNotEqual(light.settingsCardBackground, dark.settingsCardBackground)
        XCTAssertNotEqual(light.settingsDivider, dark.settingsDivider)
        XCTAssertNotEqual(light.settingsSelectedSidebarBackground, dark.settingsSelectedSidebarBackground)
    }

    // MARK: - Isolated Comprehensive Factory Reset & Port Persistence

    func testResetToDefaultsRestoresAllPreferencesInIsolatedSuite() throws {
        let suiteName = "com.dante.tests.settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)

        settings.notchWidth = 460
        settings.textAreaHeight = 320
        settings.speechLocale = "fr-FR"
        settings.fontSizePreset = .xl
        settings.teleprompterFontSize = 36
        settings.editorFontSize = 22
        settings.fontFamilyPreset = .dyslexia
        settings.fontColorPreset = .orange
        settings.cueColorPreset = .pink
        settings.cueBrightness = .bright
        settings.overlayMode = .floating
        settings.notchDisplayMode = .fixedDisplay
        settings.pinnedScreenID = 42
        settings.floatingGlassEffect = true
        settings.glassOpacity = 0.72
        settings.overlayTransparency = true
        settings.overlayTransparencyOpacity = 0.30
        settings.followCursorWhenUndocked = true
        settings.fullscreenScreenID = 99
        settings.externalDisplayMode = .mirror
        settings.externalScreenID = 77
        settings.mirrorAxis = .both
        settings.listeningMode = .classic
        settings.speechEngine = .local
        settings.localModelFilename = "custom-model.gguf"
        settings.scrollSpeed = 6.5
        settings.showElapsedTime = false
        settings.hideFromScreenShare = false
        settings.keepScreenAwake = true
        settings.readingPosition = .nearTop
        settings.showParagraphDividers = true
        settings.showLastSpokenWords = false
        settings.selectedMicUID = "fake-mic-uid"
        settings.autoNextPage = true
        settings.autoNextPageDelay = 5
        settings.browserServerEnabled = true
        settings.browserServerPort = 8080
        settings.directorModeEnabled = true
        settings.directorServerPort = 8181
        settings.appAppearance = .dark
        settings.hasDismissedSetupChecklist = true
        settings.hasCompletedFirstSession = true
        settings.smartRetakeEnabled = false
        settings.showPacingCoach = false
        settings.iCloudSyncEnabled = false
        settings.lanScriptSyncEnabled = true
        settings.obsWebSocketEnabled = true
        settings.obsHost = "192.168.1.44"
        settings.obsPort = 65535
        settings.obsPassword = "studio-test-secret"
        settings.obsAutoStartTeleprompter = false
        settings.obsAutoStopTeleprompter = false
        settings.synthesisVoiceID = "af_bella"
        settings.appleSynthesisVoiceID = "com.apple.voice.enhanced.en-US.Zoe"
        settings.preferredSynthesisProvider = "apple"
        settings.synthesisSpeakingRate = 1.25
        settings.allowDirectorSpokenCues = true
        settings.screenCaptureCueDisclosureAccepted = true
        settings.selectedSecondaryCueDeviceUID = "usb-dac-test-uid"
        settings.usbLoopbackVerified = true
        settings.globalHotkeysEnabled = !NotchSettings.defaultGlobalHotkeysEnabled
        settings.preRollCountdown = .fiveSeconds
        settings.preRollAudioCueEnabled = true
        settings.speakabilityLinterEnabled = false
        settings.speakabilityMaxWordsPerSentence = 30
        settings.speakabilityIncludePronunciationHints = true
        settings.showPhoneticHints = false
        settings.displayMode = .talkingPoints
        settings.talkingPointsDefaultCardSeconds = 45
        settings.talkingPointsShowNextPreview = false
        settings.talkingPointsAutoAdvanceOnVoice = false
        settings.rambleLocalLLMEnabled = true
        settings.rambleLocalLLMAllowLAN = true
        settings.rambleLocalLLMEndpoint = "http://192.168.1.44:11434/v1/chat/completions"
        settings.rambleLocalLLMModel = "qwen2.5:7b"
        settings.calibratedBaselineWPM = 176
        settings.selectedCameraUID = "iphone-16-continuity"
        settings.framingPreviewShowCrosshair = false
        settings.framingPreviewShowRuleOfThirds = false
        settings.framingPreviewMirrored = false
        settings.framingPreviewDockSide = .leading
        settings.framingPreviewSizePreset = .expanded
        settings.framingPreviewAutoCheckOnPreRoll = true
        settings.framingPreviewAutoHideAfterPreRoll = false

        // Verify custom sizes & max OBS port 65535 round-trip across reload before reset
        let reloadedBeforeReset = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertEqual(reloadedBeforeReset.obsPort, 65535)
        XCTAssertEqual(reloadedBeforeReset.teleprompterFontSize, 36)
        XCTAssertEqual(reloadedBeforeReset.editorFontSize, 22)
        XCTAssertEqual(reloadedBeforeReset.preRollCountdown, .fiveSeconds)
        XCTAssertTrue(reloadedBeforeReset.preRollAudioCueEnabled)
        XCTAssertEqual(reloadedBeforeReset.globalHotkeysEnabled, !NotchSettings.defaultGlobalHotkeysEnabled)
        XCTAssertTrue(reloadedBeforeReset.lanScriptSyncEnabled)
        XCTAssertFalse(reloadedBeforeReset.speakabilityLinterEnabled)
        XCTAssertEqual(reloadedBeforeReset.speakabilityMaxWordsPerSentence, 30)
        XCTAssertTrue(reloadedBeforeReset.speakabilityIncludePronunciationHints)
        XCTAssertFalse(reloadedBeforeReset.showPhoneticHints)
        XCTAssertEqual(reloadedBeforeReset.displayMode, .talkingPoints)
        XCTAssertEqual(reloadedBeforeReset.talkingPointsDefaultCardSeconds, 45)
        XCTAssertFalse(reloadedBeforeReset.talkingPointsShowNextPreview)
        XCTAssertFalse(reloadedBeforeReset.talkingPointsAutoAdvanceOnVoice)
        XCTAssertTrue(reloadedBeforeReset.rambleLocalLLMEnabled)
        XCTAssertTrue(reloadedBeforeReset.rambleLocalLLMAllowLAN)
        XCTAssertEqual(reloadedBeforeReset.rambleLocalLLMEndpoint, "http://192.168.1.44:11434/v1/chat/completions")
        XCTAssertEqual(reloadedBeforeReset.rambleLocalLLMModel, "qwen2.5:7b")
        XCTAssertEqual(reloadedBeforeReset.calibratedBaselineWPM, 176)
        XCTAssertEqual(reloadedBeforeReset.appleSynthesisVoiceID, "com.apple.voice.enhanced.en-US.Zoe")
        XCTAssertEqual(reloadedBeforeReset.preferredSynthesisProvider, "apple")
        XCTAssertEqual(reloadedBeforeReset.selectedCameraUID, "iphone-16-continuity")
        XCTAssertFalse(reloadedBeforeReset.framingPreviewShowCrosshair)
        XCTAssertFalse(reloadedBeforeReset.framingPreviewShowRuleOfThirds)
        XCTAssertFalse(reloadedBeforeReset.framingPreviewMirrored)
        XCTAssertEqual(reloadedBeforeReset.framingPreviewDockSide, .leading)
        XCTAssertEqual(reloadedBeforeReset.framingPreviewSizePreset, .expanded)
        XCTAssertTrue(reloadedBeforeReset.framingPreviewAutoCheckOnPreRoll)
        XCTAssertFalse(reloadedBeforeReset.framingPreviewAutoHideAfterPreRoll)

        settings.resetToDefaults()

        XCTAssertEqual(settings.notchWidth, NotchSettings.defaultWidth)
        XCTAssertEqual(settings.textAreaHeight, NotchSettings.defaultHeight)
        XCTAssertEqual(settings.speechLocale, NotchSettings.defaultLocale)
        XCTAssertEqual(settings.fontSizePreset, .lg)
        XCTAssertEqual(settings.teleprompterFontSize, NotchSettings.defaultFontSize)
        XCTAssertEqual(settings.editorFontSize, NotchSettings.defaultEditorFontSize)
        XCTAssertEqual(settings.fontFamilyPreset, .sans)
        XCTAssertEqual(settings.fontColorPreset, .white)
        XCTAssertEqual(settings.cueColorPreset, .white)
        XCTAssertEqual(settings.cueBrightness, .medium)
        XCTAssertEqual(settings.overlayMode, .pinned)
        XCTAssertEqual(settings.notchDisplayMode, .followMouse)
        XCTAssertEqual(settings.pinnedScreenID, 0)
        XCTAssertFalse(settings.floatingGlassEffect)
        XCTAssertEqual(settings.glassOpacity, NotchSettings.minGlassScrimOpacity, accuracy: 0.001)
        XCTAssertFalse(settings.overlayTransparency)
        XCTAssertEqual(settings.overlayTransparencyOpacity, NotchSettings.maxOverlayTransparencyOpacity, accuracy: 0.001)
        XCTAssertFalse(settings.followCursorWhenUndocked)
        XCTAssertEqual(settings.fullscreenScreenID, 0)
        XCTAssertEqual(settings.externalDisplayMode, .off)
        XCTAssertEqual(settings.externalScreenID, 0)
        XCTAssertEqual(settings.mirrorAxis, .horizontal)
        XCTAssertEqual(settings.listeningMode, .wordTracking)
        XCTAssertEqual(settings.speechEngine, .apple)
        XCTAssertEqual(settings.localModelFilename, "")
        XCTAssertEqual(settings.scrollSpeed, 3, accuracy: 0.001)
        XCTAssertTrue(settings.showElapsedTime)
        XCTAssertTrue(settings.hideFromScreenShare)
        XCTAssertFalse(settings.keepScreenAwake)
        XCTAssertEqual(settings.readingPosition, .centered)
        XCTAssertFalse(settings.showParagraphDividers)
        XCTAssertTrue(settings.showLastSpokenWords)
        XCTAssertEqual(settings.selectedMicUID, "")
        XCTAssertFalse(settings.autoNextPage)
        XCTAssertEqual(settings.autoNextPageDelay, 3)
        XCTAssertFalse(settings.browserServerEnabled)
        XCTAssertEqual(settings.browserServerPort, 7373)
        XCTAssertFalse(settings.directorModeEnabled)
        XCTAssertEqual(settings.directorServerPort, 7575)
        XCTAssertEqual(settings.appAppearance, .system)
        XCTAssertFalse(settings.hasDismissedSetupChecklist)
        XCTAssertTrue(settings.hasCompletedFirstSession, "Lifetime session milestone should be preserved")
        XCTAssertTrue(settings.smartRetakeEnabled)
        XCTAssertTrue(settings.showPacingCoach)
        XCTAssertNil(settings.calibratedBaselineWPM)
        XCTAssertTrue(settings.iCloudSyncEnabled)
        XCTAssertFalse(settings.lanScriptSyncEnabled)
        XCTAssertFalse(settings.obsWebSocketEnabled)
        XCTAssertEqual(settings.obsHost, "127.0.0.1")
        XCTAssertEqual(settings.obsPort, 4455)
        XCTAssertEqual(settings.obsPassword, "")
        XCTAssertTrue(settings.obsAutoStartTeleprompter)
        XCTAssertTrue(settings.obsAutoStopTeleprompter)
        XCTAssertEqual(settings.synthesisVoiceID, "af_heart")
        XCTAssertEqual(settings.appleSynthesisVoiceID, "")
        XCTAssertEqual(settings.preferredSynthesisProvider, "automatic")
        XCTAssertEqual(settings.synthesisSpeakingRate, 1.0, accuracy: 0.001)
        XCTAssertFalse(settings.allowDirectorSpokenCues)
        XCTAssertFalse(settings.screenCaptureCueDisclosureAccepted)
        XCTAssertEqual(settings.selectedSecondaryCueDeviceUID, "")
        XCTAssertFalse(settings.usbLoopbackVerified)
        XCTAssertEqual(settings.globalHotkeysEnabled, NotchSettings.defaultGlobalHotkeysEnabled)
        XCTAssertEqual(settings.preRollCountdown, .off)
        XCTAssertFalse(settings.preRollAudioCueEnabled)
        XCTAssertTrue(settings.speakabilityLinterEnabled)
        XCTAssertEqual(settings.speakabilityMaxWordsPerSentence, SpeakabilityConfiguration.defaultMaxWordsPerSentence)
        XCTAssertFalse(settings.speakabilityIncludePronunciationHints)
        XCTAssertTrue(settings.showPhoneticHints)
        XCTAssertEqual(settings.displayMode, .teleprompter)
        XCTAssertEqual(settings.talkingPointsDefaultCardSeconds, 20)
        XCTAssertTrue(settings.talkingPointsShowNextPreview)
        XCTAssertTrue(settings.talkingPointsAutoAdvanceOnVoice)
        XCTAssertFalse(settings.rambleLocalLLMEnabled)
        XCTAssertFalse(settings.rambleLocalLLMAllowLAN)
        XCTAssertEqual(settings.rambleLocalLLMEndpoint, NotchSettings.defaultRambleLocalLLMEndpoint)
        XCTAssertEqual(settings.rambleLocalLLMModel, NotchSettings.defaultRambleLocalLLMModel)
        XCTAssertEqual(settings.selectedCameraUID, "")
        XCTAssertTrue(settings.framingPreviewShowCrosshair)
        XCTAssertTrue(settings.framingPreviewShowRuleOfThirds)
        XCTAssertTrue(settings.framingPreviewMirrored)
        XCTAssertEqual(settings.framingPreviewDockSide, .trailing)
        XCTAssertEqual(settings.framingPreviewSizePreset, .compact)
        XCTAssertFalse(settings.framingPreviewAutoCheckOnPreRoll)
        XCTAssertTrue(settings.framingPreviewAutoHideAfterPreRoll)

        let reloadedAfterReset = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertNil(reloadedAfterReset.calibratedBaselineWPM)
        XCTAssertEqual(reloadedAfterReset.effectiveBaselineWPM, ScriptMetrics.defaultWPM)
    }

    func testSpeakabilitySettingsClampingAndDefaultGuard() throws {
        let suiteName = "com.dante.tests.speakability.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fresh = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertTrue(fresh.speakabilityLinterEnabled)
        XCTAssertEqual(fresh.speakabilityMaxWordsPerSentence, SpeakabilityConfiguration.defaultMaxWordsPerSentence)
        XCTAssertFalse(fresh.speakabilityIncludePronunciationHints)

        fresh.speakabilityMaxWordsPerSentence = 3
        XCTAssertEqual(fresh.speakabilityMaxWordsPerSentence, SpeakabilityConfiguration.minWordsPerSentence)

        fresh.speakabilityMaxWordsPerSentence = 999
        XCTAssertEqual(fresh.speakabilityMaxWordsPerSentence, SpeakabilityConfiguration.maxWordsPerSentenceLimit)
    }

    // MARK: - Opt-In Live Preview Policy

    func testLivePreviewDoesNotAutoStartWhenOpeningSettings() {
        XCTAssertFalse(SettingsPreviewPolicy.defaultShowLivePreview)
        XCTAssertFalse(SettingsPreviewPolicy.initialLivePreviewState(enableLivePreview: true))
        XCTAssertFalse(SettingsPreviewPolicy.initialLivePreviewState(enableLivePreview: false))
        XCTAssertFalse(
            SettingsPreviewPolicy.initialLivePreviewState(
                enableLivePreview: false,
                requestedInitialState: true
            )
        )
        XCTAssertTrue(
            SettingsPreviewPolicy.initialLivePreviewState(
                enableLivePreview: true,
                requestedInitialState: true
            )
        )
    }

    func testLivePreviewOverlayRenderingRespectsAllGuardConditions() {
        // Off by default even when live preview capability is enabled
        XCTAssertFalse(
            SettingsPreviewPolicy.shouldRenderOverlay(
                enableLivePreview: true,
                showLivePreview: false,
                isRunningTests: false,
                isPrompterActive: false,
                hasActiveSheet: false,
                showResetConfirmation: false,
                overlayMode: .pinned
            )
        )

        // Renders only after explicit user opt-in in non-fullscreen idle state
        XCTAssertTrue(
            SettingsPreviewPolicy.shouldRenderOverlay(
                enableLivePreview: true,
                showLivePreview: true,
                isRunningTests: false,
                isPrompterActive: false,
                hasActiveSheet: false,
                showResetConfirmation: false,
                overlayMode: .pinned
            )
        )
        XCTAssertTrue(
            SettingsPreviewPolicy.shouldRenderOverlay(
                enableLivePreview: true,
                showLivePreview: true,
                isRunningTests: false,
                isPrompterActive: false,
                hasActiveSheet: false,
                showResetConfirmation: false,
                overlayMode: .floating
            )
        )

        // Suppressed in fullscreen, active prompter, modal sheets, reset confirmation, or tests
        XCTAssertFalse(
            SettingsPreviewPolicy.shouldRenderOverlay(
                enableLivePreview: true,
                showLivePreview: true,
                isRunningTests: false,
                isPrompterActive: false,
                hasActiveSheet: false,
                showResetConfirmation: false,
                overlayMode: .fullscreen
            )
        )
        XCTAssertFalse(
            SettingsPreviewPolicy.shouldRenderOverlay(
                enableLivePreview: true,
                showLivePreview: true,
                isRunningTests: false,
                isPrompterActive: true,
                hasActiveSheet: false,
                showResetConfirmation: false,
                overlayMode: .pinned
            )
        )
        XCTAssertFalse(
            SettingsPreviewPolicy.shouldRenderOverlay(
                enableLivePreview: true,
                showLivePreview: true,
                isRunningTests: false,
                isPrompterActive: false,
                hasActiveSheet: true,
                showResetConfirmation: false,
                overlayMode: .pinned
            )
        )
        XCTAssertFalse(
            SettingsPreviewPolicy.shouldRenderOverlay(
                enableLivePreview: true,
                showLivePreview: true,
                isRunningTests: false,
                isPrompterActive: false,
                hasActiveSheet: false,
                showResetConfirmation: true,
                overlayMode: .pinned
            )
        )
        XCTAssertFalse(
            SettingsPreviewPolicy.shouldRenderOverlay(
                enableLivePreview: true,
                showLivePreview: true,
                isRunningTests: true,
                isPrompterActive: false,
                hasActiveSheet: false,
                showResetConfirmation: false,
                overlayMode: .pinned
            )
        )
    }

    // MARK: - Teleprompter & Editor Text Sizing

    func testTeleprompterFontSizeClampingSyncAndPersistence() throws {
        let suiteName = "com.dante.tests.fontsize.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertEqual(settings.teleprompterFontSize, 20)
        XCTAssertEqual(settings.fontSizePreset, .lg)
        XCTAssertEqual(settings.font.pointSize, 20, accuracy: 0.01)

        // Custom point size persists and updates NSFont directly
        settings.teleprompterFontSize = 34
        XCTAssertEqual(settings.teleprompterFontSize, 34)
        XCTAssertEqual(settings.font.pointSize, 34, accuracy: 0.01)
        XCTAssertEqual(settings.fontSizePreset, .xl)
        XCTAssertNil(FontSizePreset.exactMatch(for: 34))

        // Out-of-bounds and non-finite values are safely clamped
        settings.teleprompterFontSize = 4
        XCTAssertEqual(settings.teleprompterFontSize, NotchSettings.minFontSize)
        XCTAssertEqual(settings.fontSizePreset, .xs)

        settings.teleprompterFontSize = 180
        XCTAssertEqual(settings.teleprompterFontSize, NotchSettings.maxFontSize)

        settings.teleprompterFontSize = .nan
        XCTAssertEqual(settings.teleprompterFontSize, NotchSettings.defaultFontSize)

        settings.teleprompterFontSize = 27.6
        XCTAssertEqual(settings.teleprompterFontSize, 28)

        // Reload preserves exact custom point size
        let reloaded = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertEqual(reloaded.teleprompterFontSize, 28)
        XCTAssertEqual(reloaded.font.pointSize, 28, accuracy: 0.01)

        // Selecting a quick preset snaps teleprompterFontSize back to the preset point size
        reloaded.fontSizePreset = .sm
        XCTAssertEqual(reloaded.teleprompterFontSize, FontSizePreset.sm.pointSize)
        XCTAssertEqual(FontSizePreset.exactMatch(for: reloaded.teleprompterFontSize), .sm)
    }

    func testLegacyFontSizePresetMigratesLosslesslyWithoutExplicitPointSize() throws {
        let suiteName = "com.dante.tests.fontsize.migration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(FontSizePreset.xl.rawValue, forKey: "fontSizePreset")

        let migrated = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertEqual(migrated.fontSizePreset, .xl)
        XCTAssertEqual(migrated.teleprompterFontSize, FontSizePreset.xl.pointSize)
        XCTAssertEqual(migrated.font.pointSize, 24, accuracy: 0.01)
    }

    func testEditorFontSizeClampingAndPersistence() throws {
        let suiteName = "com.dante.tests.editorfontsize.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertEqual(settings.editorFontSize, NotchSettings.defaultEditorFontSize)
        XCTAssertEqual(settings.editorFont.pointSize, NotchSettings.defaultEditorFontSize, accuracy: 0.01)

        settings.editorFontSize = 22
        XCTAssertEqual(settings.editorFont.pointSize, 22, accuracy: 0.01)

        settings.editorFontSize = 5
        XCTAssertEqual(settings.editorFontSize, NotchSettings.minEditorFontSize)

        settings.editorFontSize = 99
        XCTAssertEqual(settings.editorFontSize, NotchSettings.maxEditorFontSize)

        settings.editorFontSize = 19.4
        XCTAssertEqual(settings.editorFontSize, 19)

        let reloaded = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertEqual(reloaded.editorFontSize, 19)
        XCTAssertEqual(reloaded.editorFont.pointSize, 19, accuracy: 0.01)
    }

    func testExternalDisplayFontScalesProportionallyWithTeleprompterTextSize() throws {
        let suiteName = "com.dante.tests.externalfont.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)

        // Default 20pt preserves baseline max(48, min(96, width / 14))
        let baselineFont = settings.externalDisplayFont(forWidth: 1400)
        XCTAssertEqual(baselineFont.pointSize, 96, accuracy: 0.01)

        let narrowBaseline = settings.externalDisplayFont(forWidth: 840)
        XCTAssertEqual(narrowBaseline.pointSize, 60, accuracy: 0.01)

        // Doubling teleprompter size scales up proportionally (clamped <= 140)
        settings.teleprompterFontSize = 40
        let enlarged = settings.externalDisplayFont(forWidth: 840)
        XCTAssertEqual(enlarged.pointSize, 120, accuracy: 0.01)

        // Reducing teleprompter size scales down proportionally (clamped >= 28)
        settings.teleprompterFontSize = 12
        let compact = settings.externalDisplayFont(forWidth: 840)
        XCTAssertEqual(compact.pointSize, 36, accuracy: 0.01)
    }

    func testSearchIndexFindsTeleprompterAndEditorTextSizeSettings() {
        let textSizeResults = SettingsSearchIndex.search("text size")
        XCTAssertTrue(textSizeResults.contains(where: { $0.id == "appearance.size" }))
        XCTAssertTrue(textSizeResults.contains(where: { $0.id == "appearance.editorSize" }))
        XCTAssertTrue(textSizeResults.contains(where: { $0.id == "teleprompter.dimensions" }))

        let editorResults = SettingsSearchIndex.search("editor text size")
        XCTAssertTrue(editorResults.contains(where: { $0.id == "appearance.editorSize" }))
    }

    func testTwoWayOBSAndExportFrameRatePersistenceNormalizationAndReset() throws {
        let suiteName = "com.dante.tests.issue22settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertFalse(settings.obsTriggerRecordingOnStart)
        XCTAssertTrue(settings.obsStopRecordingOnStop)
        XCTAssertEqual(settings.takeExportFrameRate, 30)

        settings.obsTriggerRecordingOnStart = true
        settings.obsStopRecordingOnStop = false
        settings.takeExportFrameRate = 24

        let reloaded = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertTrue(reloaded.obsTriggerRecordingOnStart)
        XCTAssertFalse(reloaded.obsStopRecordingOnStop)
        XCTAssertEqual(reloaded.takeExportFrameRate, 24)

        // Unsupported FPS values normalize back to 30
        reloaded.takeExportFrameRate = 29
        XCTAssertEqual(reloaded.takeExportFrameRate, 30)
        reloaded.takeExportFrameRate = 0
        XCTAssertEqual(reloaded.takeExportFrameRate, 30)
        reloaded.takeExportFrameRate = 120
        XCTAssertEqual(reloaded.takeExportFrameRate, 30)
        reloaded.takeExportFrameRate = 60
        XCTAssertEqual(reloaded.takeExportFrameRate, 60)

        reloaded.resetToDefaults()
        XCTAssertFalse(reloaded.obsTriggerRecordingOnStart)
        XCTAssertTrue(reloaded.obsStopRecordingOnStop)
        XCTAssertEqual(reloaded.takeExportFrameRate, 30)

        XCTAssertTrue(SettingsSearchIndex.search("two-way").contains(where: { $0.id == "obs.twoWaySync" }))
        XCTAssertTrue(SettingsSearchIndex.search("takes history").contains(where: { $0.tab == .shortcuts }))
    }

    func testSettingsPhoneticPreviewSampleResolvesFallbackOverridesAndToggles() {
        let inlineScript = SettingsInlinePrompterPreview.previewScript
        let notchScript = NotchPreviewContent.previewScript

        // Anchor-word invariants ensure active-word ruby guides sit at the intended tracked words.
        XCTAssertEqual(inlineScript.words[3].text, "Dante")
        XCTAssertEqual(notchScript.words[18].text, "Dante:")

        // Creator's custom dictionary with personal override, extra personal match, project entry, and tombstone.
        let projectID = UUID()
        let customDict = PronunciationDictionary(entries: [
            PronunciationEntry(term: "Dante", displayPhoneticHint: "DAHN-teh", scope: .personal),
            PronunciationEntry(term: "delivery", displayPhoneticHint: "dih-LIV-er-ee", scope: .personal),
            PronunciationEntry(term: "begins", displayPhoneticHint: "bih-GINZ", scope: .project(projectID)),
            PronunciationEntry(
                term: "Clear",
                displayPhoneticHint: "KLEER",
                scope: .personal,
                deletedAt: Date()
            )
        ])

        // Disabled toggle clears both fallback and custom creator entries immediately.
        XCTAssertTrue(
            SettingsPhoneticPreviewSample.resolvedHints(
                for: inlineScript,
                showPhoneticHints: false,
                userDictionary: customDict
            ).isEmpty
        )
        XCTAssertTrue(
            SettingsPhoneticPreviewSample.resolvedHints(
                for: notchScript,
                showPhoneticHints: false,
                userDictionary: customDict
            ).isEmpty
        )

        // Enabled toggle resolves fallback sample hints across both inline and notch preview scripts.
        let inlineFallback = SettingsPhoneticPreviewSample.resolvedHints(
            for: inlineScript,
            showPhoneticHints: true
        )
        XCTAssertEqual(inlineFallback[3], "DAHN-tay")

        let notchFallback = SettingsPhoneticPreviewSample.resolvedHints(
            for: notchScript,
            showPhoneticHints: true
        )
        XCTAssertEqual(notchFallback[18], "DAHN-tay")
        let daVinciWordID = notchScript.words.first { $0.text == "DaVinci" }?.id
        XCTAssertNotNil(daVinciWordID)
        XCTAssertEqual(daVinciWordID.flatMap { notchFallback[$0] }, "duh-VIN-chee")

        // Non-English locale still preserves English sample preview guides.
        let frenchLocaleFallback = SettingsPhoneticPreviewSample.resolvedHints(
            for: inlineScript,
            showPhoneticHints: true,
            localeIdentifier: "fr-FR"
        )
        XCTAssertEqual(frenchLocaleFallback[3], "DAHN-tay")

        // Custom dictionary overrides "Dante", augments "delivery", ignores .project(projectID) and tombstones.
        let merged = SettingsPhoneticPreviewSample.resolvedHints(
            for: inlineScript,
            showPhoneticHints: true,
            userDictionary: customDict
        )
        XCTAssertEqual(merged[3], "DAHN-teh")
        XCTAssertEqual(merged[1], "dih-LIV-er-ee")
        XCTAssertNil(merged[4], "Project-scoped entries must not leak into global Settings previews")
        XCTAssertNil(merged[0], "Deleted/tombstoned user entries must not appear in Settings previews")

        // Single-pass overlap resolution: multi-word user term "in Dante" wins cleanly without colliding with "Dante".
        let overlapDict = PronunciationDictionary(entries: [
            PronunciationEntry(term: "in Dante", displayPhoneticHint: "in DAHN-teh", scope: .personal),
            PronunciationEntry(term: "Resolve", displayPhoneticHint: "ree-ZOLV", scope: .personal)
        ])
        let inlineOverlap = SettingsPhoneticPreviewSample.resolvedHints(
            for: inlineScript,
            showPhoneticHints: true,
            userDictionary: overlapDict
        )
        XCTAssertEqual(inlineOverlap[2], "in DAHN-teh")
        XCTAssertNil(inlineOverlap[3], "Fallback 'Dante' must not collide inside matched span 'in Dante'")

        let notchOverlap = SettingsPhoneticPreviewSample.resolvedHints(
            for: notchScript,
            showPhoneticHints: true,
            userDictionary: overlapDict
        )
        let resolveWordID = notchScript.words.first { $0.text == "Resolve" }?.id
        XCTAssertEqual(daVinciWordID.flatMap { notchOverlap[$0] }, "duh-VIN-chee")
        XCTAssertNil(
            resolveWordID.flatMap { notchOverlap[$0] },
            "Single-word 'Resolve' must not collide inside longer fallback span 'DaVinci Resolve'"
        )

        // Verify WordFlowLayout rubyPrefixCounts, active word tracking, and same-count cache invalidation (contentRevision == 0).
        let font = FontFamilyPreset.sans.font(size: 20, weight: .semibold)
        let words = inlineScript.words.map(\.text)
        let flowOn = WordFlowLayout(
            words: words,
            highlightedCharCount: inlineScript.words[3].characterRange.lowerBound,
            font: font,
            containerWidth: 420,
            promptScript: inlineScript,
            phoneticHints: inlineFallback
        )
        let layoutOn = flowOn.cachedLayout()
        XCTAssertGreaterThan(layoutOn.rubyPrefixCounts.count, 1)
        XCTAssertGreaterThan(layoutOn.rubyPrefixCounts[1], 0, "Line 0 should report ruby headroom for EyeLineGuideOverlay alignment")
        XCTAssertEqual(flowOn.nextWordIndex(items: layoutOn.items), SettingsInlinePrompterPreview.activeWordIndex)

        let widerSameCountHints: [Int: String] = [3: "VERY-LONG-CUSTOM-PHONETIC-GUIDE"]
        let flowEditedSameCount = WordFlowLayout(
            words: words,
            highlightedCharCount: inlineScript.words[3].characterRange.lowerBound,
            font: font,
            containerWidth: 420,
            promptScript: inlineScript,
            phoneticHints: widerSameCountHints
        )
        let layoutEdited = flowEditedSameCount.cachedLayout()
        XCTAssertGreaterThan(
            layoutEdited.reservedHintWidths[3] ?? 0,
            layoutOn.reservedHintWidths[3] ?? 0,
            "Same-count hint text mutation must invalidate WordFlowLayout cache when contentRevision == 0"
        )

        let flowOff = WordFlowLayout(
            words: words,
            highlightedCharCount: inlineScript.words[3].characterRange.lowerBound,
            font: font,
            containerWidth: 420,
            promptScript: inlineScript,
            phoneticHints: [:]
        )
        let layoutOff = flowOff.cachedLayout()
        XCTAssertTrue(layoutOff.rubyPrefixCounts.isEmpty)
    }
}
