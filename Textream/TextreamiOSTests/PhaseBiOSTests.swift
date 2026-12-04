//
//  PhaseBiOSTests.swift
//  TextreamiOSTests
//
//  iOS-specific Phase B unit tests verifying:
//  - AppModel multi-page editing safety (never truncating Mac-synced multi-page scripts)
//  - PresentationNotesExtractor availability in Tier 1 Shared/ on iOS
//  - StageCueParser, PronunciationDictionary, DeliveryProfile, and TimedScrollSchedule parity on iOS
//

import AVFoundation
import DanteSynthesisKit
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import TextreamiOS

struct PhaseBiOSTests {

    @Test
    func appModelMultiPageEditingAndRelaunchPreservePagesWithoutTruncation() async {
        let suiteName = "dante.ios.multipage.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let multiPage = DanteScript(
            title: "Mac Synced Multi-Page",
            pages: ["Page One Original", "Page Two Original", "Page Three Original"]
        )
        let sync = ScriptSyncCoordinator(
            transport: InMemoryScriptSyncTransport(initialScripts: [multiPage])
        )
        let model = AppModel(defaults: defaults, filePersistence: nil, syncCoordinator: sync)
        await model.syncWithCloud()
        if let synced = model.scripts.first(where: { $0.id == multiPage.id }) {
            model.selectScript(synced)
        }
        #expect(model.activePageCount == 3)

        // Edit page 2 (index 1) -> pages 0 and 2 MUST remain intact!
        model.selectPage(at: 1)
        #expect(model.script == "Page Two Original")
        model.script = "Page Two Edited on iOS"
        #expect(model.activePages == ["Page One Original", "Page Two Edited on iOS", "Page Three Original"])

        // Flush pending debounced disk save (matching iOS background lifecycle) before relaunching AppModel
        model.handleSceneDidEnterBackground()
        let relaunched = AppModel(defaults: defaults, filePersistence: nil, syncCoordinator: sync)
        #expect(relaunched.currentPageIndex == 1)
        #expect(relaunched.script == "Page Two Edited on iOS")
        #expect(relaunched.activePages == ["Page One Original", "Page Two Edited on iOS", "Page Three Original"])

        // Even if current page is cleared, canStart stays true when other pages have spoken content
        relaunched.script = ""
        #expect(relaunched.canStart)

        // Configuration exposes all pages via resolvedPages while tracking initialPageIndex
        let config = relaunched.configuration()
        #expect(config.resolvedPages == ["Page One Original", "", "Page Three Original"])
        #expect(config.initialPageIndex == 1)
    }

    @Test
    func phaseBSharedCoreParityOnIOS() {
        let raw = "Intro **bold** [pause 2s] [B-ROLL: screen 5s] Outro."
        #expect(abs(StageCueParser.totalExplicitSilenceSeconds(in: raw) - 2.0) < 0.001)

        let prompt = PromptScript(raw)
        let nsRaw = raw as NSString
        for word in prompt.words {
            #expect(nsRaw.substring(with: word.rawUTF16Range) == word.text)
        }

        let schedule = TimedScrollSchedule.build(rawText: raw, userExplicitDurationSeconds: 12.0)
        #expect(schedule.source == .userExplicitDuration)
        #expect(abs(schedule.totalDurationSeconds - 12.0) < 0.05)

        var dict = PronunciationDictionary(entries: [
            PronunciationEntry(term: "Dante", asrRecognitionAliases: ["donte"], synthesisSpokenAlias: "Dahn tay")
        ])
        dict.upsert(PronunciationEntry(term: "Dante", asrRecognitionAliases: ["danti"]), mergeAliasesOnly: true)
        #expect(dict.asrAliasMap(for: nil)["Dante"] == ["donte", "danti"])

        let profile = DeliveryProfile()
        let forecast = profile.forecastDuration(spokenWordCount: 150, presetID: .youtubeStudio)
        #expect(forecast.intervalMethod == .insufficientData)

        // PresentationNotesExtractor is now shared and compiles cleanly on iOS
        #expect(throws: (any Error).self) {
            _ = try PresentationNotesExtractor.extractPPTXNotes(fromArchiveData: Data())
        }
    }

    @Test
    @MainActor
    func appModelPronunciationStorePersistenceSyncPullOnlyAndAccountChange() async {
        let suiteName = "dante.ios.pron.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let scriptTransport = InMemoryScriptSyncTransport(initialScripts: [], available: true)
        let pronTransport = InMemoryPronunciationSyncTransport(initialEntries: [], available: true)
        let model = AppModel(
            defaults: defaults,
            filePersistence: nil,
            syncCoordinator: ScriptSyncCoordinator(transport: scriptTransport),
            pronunciationPersistence: nil,
            pronunciationSyncCoordinator: PronunciationSyncCoordinator(transport: pronTransport)
        )

        #expect(model.showPhoneticHints == true)
        model.showPhoneticHints = false
        model.upsertPronunciationEntry(
            PronunciationEntry(
                term: "Kubernetes",
                displayPhoneticHint: "koo-ber-NET-eez",
                asrRecognitionAliases: ["kuber net ease"]
            )
        )
        #expect(model.pronunciationDictionary.activeEntries.count == 1)

        // Relaunch restores both toggle and dictionary from isolated defaults fallback
        let relaunched = AppModel(
            defaults: defaults,
            filePersistence: nil,
            syncCoordinator: ScriptSyncCoordinator(transport: scriptTransport),
            pronunciationPersistence: nil,
            pronunciationSyncCoordinator: PronunciationSyncCoordinator(transport: pronTransport)
        )
        #expect(relaunched.showPhoneticHints == false)
        #expect(relaunched.pronunciationDictionary.activeEntries.map(\.term) == ["Kubernetes"])

        // Configuration carries toggle and dictionary
        let config = relaunched.configuration()
        #expect(config.showPhoneticHints == false)
        #expect(config.pronunciationDictionary.activeEntries.map(\.term) == ["Kubernetes"])

        // Bidirectional CloudKit sync pushes local pronunciation entry
        await relaunched.syncWithCloud()
        #expect(pronTransport.storedEntries().contains { $0.term == "Kubernetes" })

        // Pull-only APNs notification fetches remote pronunciation without pushing back
        let remoteEntry = PronunciationEntry(
            term: "Nginx",
            displayPhoneticHint: "EN-jin-ex",
            asrRecognitionAliases: ["engine x"]
        )
        pronTransport.seedRemote([remoteEntry])
        let pushesBefore = pronTransport.pushCallCount
        let pullResult = await relaunched.handleRemoteCloudKitNotification()
        #expect(pullResult == .newData)
        #expect(pronTransport.pushCallCount == pushesBefore)
        #expect(relaunched.pronunciationDictionary.activeEntries.contains { $0.term == "Nginx" })

        // Account change resets pronunciation transport state
        await relaunched.handleCloudAccountChanged()
        #expect(pronTransport.accountResetCount == 1)
    }

    @Test
    @MainActor
    func promptSessionControllerComputesPhoneticHintsAcrossPages() {
        let dict = PronunciationDictionary(entries: [
            PronunciationEntry(term: "Kubernetes", displayPhoneticHint: "koo-ber-NET-eez"),
            PronunciationEntry(term: "PostgreSQL", displayPhoneticHint: "POST-gres-Q-L")
        ])
        let config = PromptSessionConfiguration(
            script: "Deploy Kubernetes clusters.",
            sessionMode: .read,
            cameraEnabled: false,
            followMode: .classic,
            mirrorEnabled: false,
            mirrorAxis: .horizontal,
            readingPosition: .nearCamera,
            scrollSpeed: 3,
            fontFamily: .sans,
            fontSize: .lg,
            textColor: .white,
            cueColor: .white,
            cueBrightness: .dim,
            overlayOpacity: 0.52,
            speechLocaleIdentifier: "en-US",
            pages: ["Deploy Kubernetes clusters.", "Query PostgreSQL tables."],
            showPhoneticHints: true,
            pronunciationDictionary: dict
        )
        let controller = PromptSessionController(configuration: config)
        #expect(Array(controller.phoneticHints.values) == ["koo-ber-NET-eez"])
        let initialRev = controller.phoneticHintsRevision

        controller.goToPage(1)
        #expect(Array(controller.phoneticHints.values) == ["POST-gres-Q-L"])
        #expect(controller.phoneticHintsRevision != initialRev)
    }

    @Test
    @MainActor
    func promptUITextViewRubyOverlayFloorClearanceAlphasTextStorageInvarianceAndToggle() {
        let prompt = PromptScript("Kubernetes and PostgreSQL inside Dante studio.")
        let dict = PronunciationDictionary(entries: [
            PronunciationEntry(term: "Kubernetes", displayPhoneticHint: "koo-ber-NET-eez"),
            PronunciationEntry(term: "PostgreSQL", displayPhoneticHint: "POST-gres-Q-L")
        ])
        let hints = dict.phoneticHints(for: prompt, scriptID: nil, localeIdentifier: "en-US")
        #expect(hints.count == 2)

        let font = PromptFontFamily.sans.uiFont(size: 34, weight: .semibold)
        // Production lineSpacing helper enforces ruby headroom floor even when Smart Text Fit overrides to 0
        let spacedWithHints = PromptTextView.resolvedLineSpacing(
            lineSpacingOverride: 0,
            lineSpacingMultiplier: ReadingErgonomicsBounds.defaultLineSpacing,
            fontPointSize: font.pointSize,
            hasPhoneticHints: true
        )
        let spacedWithoutHints = PromptTextView.resolvedLineSpacing(
            lineSpacingOverride: 0,
            lineSpacingMultiplier: ReadingErgonomicsBounds.defaultLineSpacing,
            fontPointSize: font.pointSize,
            hasPhoneticHints: false
        )
        #expect(spacedWithHints >= PhoneticHintTypography.headroom(forBodyPointSize: font.pointSize))
        #expect(spacedWithoutHints == 0)

        let textView = PromptUITextView.makeTextKit1()
        textView.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        textView.textContainer.lineFragmentPadding = 0
        textView.baseLineHeight = font.lineHeight
        textView.readingPosition = .nearCamera
        textView.topOverlayClearance = 80

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = spacedWithHints
        let attributed = NSAttributedString(
            string: prompt.text,
            attributes: [.font: font, .paragraphStyle: paragraph]
        )
        textView.attributedText = attributed
        let lengthWithHints = textView.textStorage.length

        textView.syncPhoneticHints(
            prompt: prompt,
            hints: hints,
            revision: 1,
            bodyFontPointSize: font.pointSize,
            isCameraBackdrop: true
        )
        textView.layoutIfNeeded()

        // Unified Eye-Line Guide anchor equals PromptUITextView.effectiveAnchorY and clears Line-0 ruby above top HUD
        let expectedAnchorY = PromptReadingAnchorLayout.effectiveAnchorY(
            viewportHeight: 600,
            lineHeight: font.lineHeight,
            position: .nearCamera,
            topOverlayClearance: 80,
            bottomOverlayClearance: 0,
            rubyTopClearance: PhoneticHintTypography.headroom(forBodyPointSize: font.pointSize)
        )
        #expect(abs(textView.effectiveAnchorY - expectedAnchorY) < 0.5)
        #expect(lengthWithHints == (prompt.text as NSString).length)
        #expect(textView.phoneticHintOverlay.visibleHintLabelCount == 2)
        #expect(textView.phoneticHintOverlay.visibleHintFrames.allSatisfy { $0.minY >= 80 })

        // Verify all 4 opacity states: classic (0.78), active (0.92), unread (0.75), and read (0.28)
        let kubeWord = prompt.words[0]
        let pgWord = prompt.words[2]
        textView.updatePhoneticHintProgress(
            highlightedCharacterCount: 0,
            wordTracking: false,
            activeWordID: nil
        )
        #expect(textView.phoneticHintOverlay.visibleHintAlphas.allSatisfy { abs($0 - 0.78) < 0.02 })

        textView.updatePhoneticHintProgress(
            highlightedCharacterCount: kubeWord.characterRange.upperBound,
            wordTracking: true,
            activeWordID: kubeWord.id
        )
        let activeAlphas = textView.phoneticHintOverlay.visibleHintAlphas
        #expect(activeAlphas.count == 2)
        #expect(abs(activeAlphas[0] - 0.92) < 0.02)
        #expect(abs(activeAlphas[1] - 0.75) < 0.02)

        textView.updatePhoneticHintProgress(
            highlightedCharacterCount: pgWord.characterRange.upperBound,
            wordTracking: true,
            activeWordID: pgWord.id
        )
        let advancedAlphas = textView.phoneticHintOverlay.visibleHintAlphas
        #expect(advancedAlphas.count == 2)
        #expect(abs(advancedAlphas[0] - 0.28) < 0.02)
        #expect(abs(advancedAlphas[1] - 0.92) < 0.02)

        let anchorWithHints = textView.characterOffsetAtAnchor(in: prompt)

        // Toggle off -> zero visible hint labels and textStorage length unchanged
        textView.syncPhoneticHints(
            prompt: prompt,
            hints: [:],
            revision: 2,
            bodyFontPointSize: font.pointSize,
            isCameraBackdrop: false
        )
        textView.layoutIfNeeded()
        #expect(textView.phoneticHintOverlay.visibleHintLabelCount == 0)
        #expect(textView.textStorage.length == lengthWithHints)
        #expect(textView.characterOffsetAtAnchor(in: prompt) == anchorWithHints)
    }

    @Test
    @MainActor
    func speechFollowerPreservesAliasesAcrossUpdateSourceClearsOnResetStopAndSanitizesContextualStrings() async {
        let (follower, _) = SpeechFollower.makeIsolatedForTesting()
        let script1 = PromptScript("Deploy Kubernetes and k8s in production.")
        let aliases = ["Kubernetes": ["kuber net ease"], "k8s": ["kates"]]
        let contextual = ["Kubernetes\u{202E}\n", "kuber net ease", "k8s"]

        _ = await follower.prepare(
            source: script1,
            mode: .classic,
            localeIdentifier: "en-US",
            smartRetakeEnabled: true,
            speechAliases: aliases,
            contextualTerms: contextual
        )
        #expect(follower.activeSpeechAliases == aliases)
        #expect(Array(follower.resolvedContextualStrings(limit: 50).prefix(3)) == ["Kubernetes", "kuber net ease", "k8s"])

        // Page-switch overload preserves aliases when omitted
        let script2 = PromptScript("Scale Kubernetes replicas smoothly.")
        follower.updateSource(script2)
        #expect(follower.activeSpeechAliases == aliases)
        #expect(follower.activeContextualTerms == contextual)

        // Inline-edit overload preserves aliases when nil and updates contextualTerms when supplied
        follower.updateSource(script2, preservingCharacterCount: 5, contextualTerms: ["Kubernetes"])
        #expect(follower.activeSpeechAliases == aliases)
        #expect(follower.activeContextualTerms == ["Kubernetes"])

        // pause preserves aliases; stop(resetProgress: true) clears session-scoped aliases
        follower.pause()
        #expect(follower.activeSpeechAliases == aliases)
        follower.stop(resetProgress: true)
        #expect(follower.activeSpeechAliases.isEmpty)
        #expect(follower.activeContextualTerms.isEmpty)
    }

    // MARK: - #45 Audio Table-Read Rehearsal (iOS Capture Lockout, Route Policy, Streaming, Pooled Overlays, Swift 6 UI)

    @Test
    @MainActor
    func audioRoutingCoordinatorCaptureLockoutAndStandaloneHeadphonePolicy() async {
        let coord = AudioRoutingCoordinator()
        coord.setMode(.playbackOnly)

        var haltReasons: [String] = []
        let token = coord.registerEmergencyHaltHandler { reason in
            haltReasons.append(reason)
        }
        defer { coord.unregisterEmergencyHaltHandler(token) }

        // Active capture recording locks out standalone Table Read AVAudioSession `.playback` (`SEC-3`, `TEST-3`)
        coord.setCaptureRecordingActive(true)
        let allowedDuringCapture = await coord.configureIOSPlaybackAudioSession(active: true)
        #expect(allowedDuringCapture == false)

        // Release capture recording -> standalone Table Read route policy allows headphone plug-in (`.newDeviceAvailable`)
        // and halts ONLY on `.oldDeviceUnavailable` (unplug) while playback is active (`FAIL-3`)
        coord.setCaptureRecordingActive(false)
        haltReasons.removeAll()
        _ = coord.beginSynthesisPlayback()
        coord.handleAudioRouteChanged(iosRouteChangeReason: .newDeviceAvailable)
        #expect(haltReasons.isEmpty)

        coord.handleAudioRouteChanged(iosRouteChangeReason: .oldDeviceUnavailable)
        #expect(haltReasons.count == 1)
        coord.abortSynthesisPlaybackImmediately()
    }

    @Test
    @MainActor
    func tableReadIOSStreamingLiveWPMExternalReloadAndSwift6SharedUICompilation() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-ios-tr45-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coord = AudioRoutingCoordinator()
        let arbiter = SpeechResourceArbiter()
        let mockEngine = PhaseBiOS45MockEngine()
        let controller = TableReadController(
            engine: mockEngine,
            cache: NarrationSegmentCache(rootDirectory: tempDir),
            routingCoordinator: coord,
            arbiter: arbiter
        )

        var persistedWPM: Int?
        controller.onTargetWPMChanged = { persistedWPM = $0 }

        let scriptID = UUID()
        controller.startTableRead(
            scriptID: scriptID,
            pages: ["# Intro\n\nWelcome **creators** [pause 1s] to Dante Studio."],
            autoPlay: false,
            targetWPM: 160,
            activeHook: "Hook line for mobile rehearsal."
        )
        let deadline = Date().addingTimeInterval(3.0)
        while (controller.lifecycle.isSynthesizing || controller.timeline == nil) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(controller.timeline != nil)
        #expect(controller.timeline?.segments.first?.pageIndex == SpeechSynthesisPlanner.activeHookPageIndex)
        #expect(!controller.isPlayerEngineRunning)

        // Live target WPM adjustment propagates to persistence callback
        controller.adjustLiveTargetWPM(185, debounceNanoseconds: 10_000_000)
        #expect(controller.lifecycle.targetWPM == 185)
        #expect(persistedWPM == 185)

        // External reload while paused invalidates cleanly without blocking sync (`SEC-6`)
        controller.lifecycle.isPaused = true
        controller.handleExternalReloadWhilePaused(
            pages: ["Updated remotely from Mac."],
            activeHook: "Hook line for mobile rehearsal."
        )
        #expect(controller.lifecycle.isExternalReloadStale)
        #expect(controller.timeline?.isStale == true)

        // Verify AppModel synthesis preferences round-trip cleanly with UserDefaults
        let suiteName = "dante.ios.synthprefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = AppModel(defaults: defaults, filePersistence: nil)
        defaults.set("com.apple.voice.premium.en-US.Zoe", forKey: "dante.ios.appleSynthesisVoiceID")
        defaults.set("apple", forKey: "dante.ios.preferredSynthesisProvider")
        #expect(model.refreshSynthesisPreferencesFromDefaults() == true)
        #expect(model.refreshSynthesisPreferencesFromDefaults() == false)
        #expect(model.appleSynthesisVoiceID == "com.apple.voice.premium.en-US.Zoe")
        #expect(model.preferredSynthesisProvider == "apple")

        // Verify all SharedSynthesis/UI views compile & instantiate cleanly under Swift 6 strict concurrency (`TEST-3`)
        let dock = TableReadTransportBar(
            tableRead: controller,
            style: .compact,
            localeIdentifier: "en-US",
            preferredProvider: .constant("automatic"),
            selectedKokoroVoiceID: .constant("af_heart"),
            selectedAppleVoiceID: .constant(""),
            isKeyboardFocused: false,
            onStartRequested: {},
            onRereadFromHere: {}
        )
        let panel = TableReadStudioPanel(
            tableRead: controller,
            pages: ["Hello iOS Studio."],
            activeHook: nil,
            localeIdentifier: "en-US",
            canStart: true,
            primaryButtonAccessibilityID: "iosRehearseTableReadButton",
            preferredProvider: .constant("automatic"),
            selectedKokoroVoiceID: .constant("af_heart"),
            selectedAppleVoiceID: .constant(""),
            onStartRequested: {},
            onRereadFromHere: {},
            onEditInWrite: { _, _ in }
        )
        let host = UIHostingController(rootView: VStack { dock; panel })
        host.view.frame = CGRect(x: 0, y: 0, width: 390, height: 640)
        host.view.layoutIfNeeded()
        #expect(host.view.frame.width == 390)
    }

    @Test
    @MainActor
    func iosNarrationSegmentCacheFileProtectionAndNonOwnerStopSafety() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-ios-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = NarrationSegmentCache(rootDirectory: tempDir)

        let meta = CachedSegmentAudio(
            contentKey: "ios-protection-check",
            sampleRateHz: 24_000,
            pcmSampleCount: 240,
            tokenIDs: nil,
            predictedDurations: nil,
            normalizedText: "Protected segment",
            timingProvenance: .segmentEstimated,
            droppedLeadingSilenceSamples: 0,
            wordMarkers: [SpeechWordMarker(canonicalSampleOffset: 20, utf16Location: 0, utf16Length: 9)]
        )
        await cache.store(metadata: meta, pcmSamples: [Float](repeating: 0.02, count: 240))

        // Verify directory and segment files exclude iCloud backup and carry iOS file protection
        let dirValues = try tempDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(dirValues.isExcludedFromBackup == true)

        let pcmURL = tempDir.appendingPathComponent("ios-protection-check.f32")
        let metaURL = tempDir.appendingPathComponent("ios-protection-check.meta.json")
        #expect(FileManager.default.fileExists(atPath: pcmURL.path))
        #expect(FileManager.default.fileExists(atPath: metaURL.path))
        let pcmValues = try pcmURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        let metaValues = try metaURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(pcmValues.isExcludedFromBackup == true)
        #expect(metaValues.isExcludedFromBackup == true)
        let pcmAttrs = try FileManager.default.attributesOfItem(atPath: pcmURL.path)
        let metaAttrs = try FileManager.default.attributesOfItem(atPath: metaURL.path)
        let expectedProtection = FileProtectionType.completeUntilFirstUserAuthentication
        if let pcmProt = pcmAttrs[.protectionKey] as? FileProtectionType {
            #expect(pcmProt == expectedProtection)
        }
        if let metaProt = metaAttrs[.protectionKey] as? FileProtectionType {
            #expect(metaProt == expectedProtection)
        }

        // Calling stop() on an idle TableReadController that never owned iOS playback session must remain safe & idempotent
        let coord = AudioRoutingCoordinator()
        let arbiter = SpeechResourceArbiter()
        let idleController = TableReadController(
            engine: PhaseBiOS45MockEngine(),
            cache: cache,
            routingCoordinator: coord,
            arbiter: arbiter
        )
        let recordingLease = try #require(arbiter.acquireLease(priority: .recording, label: "ios-camera-recording"))
        idleController.stop()
        #expect(arbiter.isRecordingOrLiveASRActive)
        #expect(!idleController.lifecycle.isSessionVisible)
        arbiter.releaseLease(recordingLease)
    }

    @Test
    @MainActor
    func bracketHighlightingTextEditorPooledOverlaysSurrogatePairAndOOBSafety() {
        let sample = "Hello 👨‍👩‍👧‍👦 world! Welcome to Dante."
        var boundText = sample
        let editor = BracketHighlightingTextEditor(
            text: Binding(get: { boundText }, set: { boundText = $0 }),
            isFocused: .constant(false),
            playbackHighlightRange: nil,
            accessibilityLabel: "Script Editor",
            accessibilityIdentifier: "testScriptEditor",
            documentIdentity: "test-doc"
        )
        let coordinator = BracketHighlightingTextEditor.Coordinator(parent: editor)
        let textView = UITextView(frame: CGRect(x: 0, y: 0, width: 360, height: 240))
        textView.font = UIFont.preferredFont(forTextStyle: .body)
        textView.text = sample
        textView.selectedRange = NSRange(location: 3, length: 0)
        textView.layoutIfNeeded()

        let originalText = textView.textStorage.string
        let originalSelection = textView.selectedRange

        // Repeated highlight ticks reuse pooled UIViews without mutating textStorage or selectedRange (`PERF-6`)
        coordinator.applyPlaybackTemporaryHighlight(to: textView, range: NSRange(location: 0, length: 5), increaseContrast: false)
        let poolCountAfterFirst = coordinator.playbackOverlayViews.count
        #expect(poolCountAfterFirst >= 1)

        // Range splitting a UTF-16 emoji surrogate pair snaps cleanly via rangeOfComposedCharacterSequences without crashing
        let nsSample = sample as NSString
        let emojiRange = nsSample.range(of: "👨‍👩‍👧‍👦")
        let splitSurrogate = NSRange(location: emojiRange.location, length: 1)
        coordinator.applyPlaybackTemporaryHighlight(to: textView, range: splitSurrogate, increaseContrast: true)
        #expect(coordinator.playbackOverlayViews.count <= max(2, poolCountAfterFirst + 1))

        // Out-of-bounds range hides overlays safely instead of crashing
        coordinator.applyPlaybackTemporaryHighlight(to: textView, range: NSRange(location: 999, length: 10), increaseContrast: false)
        let allOverlaysHidden = coordinator.playbackOverlayViews.allSatisfy { $0.isHidden }
        #expect(allOverlaysHidden)

        // Clear highlight leaves textStorage and caret selection untouched
        coordinator.applyPlaybackTemporaryHighlight(to: textView, range: nil, increaseContrast: false)
        #expect(textView.textStorage.string == originalText)
        #expect(textView.selectedRange == originalSelection)
        coordinator.clearPlaybackOverlays()
        #expect(coordinator.playbackOverlayViews.isEmpty)
    }
}

private final class PhaseBiOS45MockEngine: SpeechSynthesisEngine, Sendable {
    nonisolated let providerID: SpeechSynthesisProviderID = .appleSystemSpeech

    func initialize() async throws {}

    func capabilities() async -> SpeechSynthesisCapabilities {
        SpeechSynthesisCapabilities(
            providerID: .appleSystemSpeech,
            supportedLocales: ["en-US"],
            supportsCustomLexicon: true,
            supportsPhonemeInput: false,
            supportsSSML: false,
            supportsPunctuationPauses: false,
            supportsWordDurationTimings: false,
            supportsIncrementalChunking: false,
            nativeSampleRateHz: 24_000,
            isOfflineReady: true,
            fallbackReason: nil
        )
    }

    func synthesize(_ request: SpeechSynthesisRequest) async throws -> SpeechSynthesisResult {
        let samples = [Float](repeating: 0.04, count: 4_800)
        let chunk = SpeechSynthesisChunk(
            requestID: request.id,
            chunkIndex: 0,
            pcmSamples: samples,
            sampleRateHz: 24_000,
            normalizedText: request.input.rawText,
            phonemes: nil,
            droppedLeadingSilenceFrames: 0,
            timingProvenance: .segmentEstimated,
            isFinal: true
        )
        return SpeechSynthesisResult(
            pcmSamples: samples,
            sampleRateHz: 24_000,
            channelCount: 1,
            provider: .appleSystemSpeech,
            modelRevision: "apple-avspeech-system-v2",
            voiceID: request.voiceID,
            chunks: [chunk],
            timingProvenance: .segmentEstimated
        )
    }

    nonisolated func synthesizeChunks(_ request: SpeechSynthesisRequest) -> BoundedSynthesisStream {
        BoundedSynthesisStream(onCancel: {}) { continuation in
            Task {
                if let res = try? await self.synthesize(request), let first = res.chunks.first {
                    continuation.yield(first)
                }
                continuation.finish()
            }
        }
    }

    nonisolated func cancel(requestID: UUID) {}
    nonisolated func preempt(reason: PreemptionReason) {}
    func unload() async {}
}
