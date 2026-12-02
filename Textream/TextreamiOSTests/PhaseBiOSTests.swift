//
//  PhaseBiOSTests.swift
//  TextreamiOSTests
//
//  iOS-specific Phase B unit tests verifying:
//  - AppModel multi-page editing safety (never truncating Mac-synced multi-page scripts)
//  - PresentationNotesExtractor availability in Tier 1 Shared/ on iOS
//  - StageCueParser, PronunciationDictionary, DeliveryProfile, and TimedScrollSchedule parity on iOS
//

import Foundation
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

        let textView = PromptUITextView(usingTextLayoutManager: false)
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
}
