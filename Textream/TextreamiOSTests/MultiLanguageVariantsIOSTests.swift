//
//  MultiLanguageVariantsIOSTests.swift
//  TextreamiOSTests
//
//  iOS Swift 6 complete-concurrency tests for Issue #43:
//  - AC-1: AppModel linked language variant creation, switching, deduplication, unlinking,
//          copy invariants, persistence reload, grouped project cards, and sibling-first deletion.
//  - AC-2: Automatic per-variant speech locale via AppModel.configuration() -> PromptSessionController
//          -> SpeechFollower (with cross-device fallback) without mutating global speechLocaleIdentifier.
//  - AC-3: Backward-compatible legacy JSON decoding and off-MainActor nonisolated domain safety.
//

import Foundation
import Testing
@testable import TextreamiOS

struct MultiLanguageVariantsIOSTests {

    @MainActor
    @Test
    func createSwitchDeduplicateUnlinkAndReloadLinkedLanguageVariants() throws {
        let suiteName = "dante.ios.issue43.crud.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-ios-43-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("scripts.json")
        let persistence = ScriptLibraryPersistence(fileURL: fileURL)

        let model = AppModel(defaults: defaults, filePersistence: persistence)
        model.speechLocaleIdentifier = "en-US"
        let folder = model.createFolder(name: "Bilingual Shorts")
        let source = model.createNewScript(
            title: "Studio Tips",
            pages: ["Welcome back creators!", "Don't forget to subscribe."],
            presetID: .shortsReels,
            targetWPM: 165,
            folderID: folder.id,
            tags: ["Tips", "Shorts"],
            pageTitles: ["Intro", "Outro"]
        )

        // Create Spanish variant
        let esOutcome = model.createLanguageVariant(from: source.id, localeIdentifier: "es-MX")
        guard case .created(let esVariant, let stampedSource) = esOutcome else {
            Issue.record("Expected .created for es-MX")
            return
        }
        #expect(stampedSource == "en-US")
        #expect(esVariant.linkedVariantGroupID == source.id)
        #expect(esVariant.localeIdentifier == "es-MX")
        #expect(esVariant.pages == source.pages)
        #expect(esVariant.pageTitles == ["Intro", "Outro"])
        #expect(esVariant.presetID == .shortsReels)
        #expect(esVariant.targetWPM == 165)
        #expect(esVariant.folderID == folder.id)
        #expect(esVariant.tags == ["Tips", "Shorts"])
        #expect(esVariant.speakerVoiceAssignments == nil)

        // AC-2: Switching/creating variant automatically updates effective & session configuration locale without touching global default!
        #expect(model.selectedScriptID == esVariant.id)
        #expect(model.effectiveSpeechLocaleIdentifier == "es-MX")
        #expect(model.configuration().speechLocaleIdentifier == "es-MX")
        #expect(model.speechLocaleIdentifier == "en-US")

        // Edit ES text, then switch back to EN -> edits preserved, EN text loaded, session locale switches to EN
        model.script = "¡Bienvenidos creadores!"
        let stampedEN = try #require(model.scripts.first(where: { $0.id == source.id }))
        model.selectScript(stampedEN)
        #expect(model.script == "Welcome back creators!")
        #expect(model.effectiveSpeechLocaleIdentifier == "en-US")
        #expect(model.configuration().speechLocaleIdentifier == "en-US")

        // Switch back to ES -> Spanish edit preserved
        let updatedES = try #require(model.scripts.first(where: { $0.id == esVariant.id }))
        model.selectScript(updatedES)
        #expect(model.script == "¡Bienvenidos creadores!")
        #expect(model.configuration().speechLocaleIdentifier == "es-MX")

        // Add French variant -> 3 tracks on one grouped project card
        let frOutcome = model.createLanguageVariant(from: updatedES.id, localeIdentifier: "fr-FR")
        guard case .created(let frVariant, _) = frOutcome else {
            Issue.record("Expected .created for fr-FR")
            return
        }
        #expect(model.linkedVariants(for: frVariant).count == 3)
        #expect(model.configuration().speechLocaleIdentifier == "fr-FR")
        #expect(model.speechLocaleIdentifier == "en-US")

        let grouped = model.groupedSections(matchedScripts: model.scripts)
        let projectCard = grouped.all.first(where: { $0.id == .group(source.id) })
        #expect(projectCard?.isGrouped == true)
        #expect(projectCard?.variants.count == 3)

        // Duplicate preserves localeIdentifier (PhaseCiOSTests parity) while clearing linkedVariantGroupID
        let copy = try #require(model.duplicateScript(scriptID: frVariant.id))
        #expect(copy.localeIdentifier == "fr-FR")
        #expect(copy.linkedVariantGroupID == nil)

        // Reload from disk persistence retains linkedVariantGroupID & localeIdentifier
        let reloaded = AppModel(defaults: defaults, filePersistence: ScriptLibraryPersistence(fileURL: fileURL))
        let reloadedFR = reloaded.scripts.first(where: { $0.id == frVariant.id })
        #expect(reloadedFR?.linkedVariantGroupID == source.id)
        #expect(reloadedFR?.localeIdentifier == "fr-FR")
        #expect(reloaded.linkedVariants(for: reloadedFR).count == 3)

        // Deleting active FR variant selects surviving sibling in the group
        reloaded.selectScript(try #require(reloadedFR))
        reloaded.deleteScript(scriptID: frVariant.id)
        #expect(reloaded.selectedScriptID == source.id || reloaded.selectedScriptID == esVariant.id)

        // Unlink detaches only target script
        #expect(reloaded.unlinkLanguageVariant(scriptID: esVariant.id))
        #expect(reloaded.scripts.first(where: { $0.id == esVariant.id })?.linkedVariantGroupID == nil)
    }

    @MainActor
    @Test
    func promptSessionControllerReceivesActiveVariantSpeechLocaleAndFallbackHandlesCrossDeviceLocale() async {
        let suiteName = "dante.ios.issue43.session.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults, filePersistence: nil)
        model.speechLocaleIdentifier = "en-US"
        model.followMode = .classic

        let base = model.createNewScript(title: "Bilingual Read", pages: ["Hello studio"])
        guard case .created(let frVariant, _) = model.createLanguageVariant(from: base.id, localeIdentifier: "fr-FR") else {
            Issue.record("Expected .created for fr-FR")
            return
        }
        #expect(model.selectedScriptID == frVariant.id)

        let config = model.configuration()
        #expect(config.speechLocaleIdentifier == "fr-FR")
        #expect(model.speechLocaleIdentifier == "en-US")

        let (follower, _) = SpeechFollower.makeIsolatedForTesting()
        let ready = await follower.prepare(
            source: PromptScript("Bonjour studio"),
            mode: .classic,
            localeIdentifier: config.speechLocaleIdentifier
        )
        #expect(ready)
        #expect(follower.activeLocaleIdentifier == "fr-FR")

        // Unconditional closest-supported locale resolution check (`PR-7`)
        let closestSpanish = SpeechLocaleSupport.closestSupportedLocale(
            for: Locale.Language(identifier: "es-419"),
            preferredRegion: Locale.Region("MX"),
            supportedLocales: [Locale(identifier: "es-MX"), Locale(identifier: "es-ES")]
        )
        #expect(closestSpanish?.identifier == "es-MX")

        // Cross-device fallback parity when synced Whisper-only locale isn't supported by Apple Speech (`RC-5`)
        let fallbackResolved = SpeechFollower.makeSpeechRecognizer(
            for: "zz-ZZ",
            fallbackGlobalLocale: "en-US",
            supportedLocalesProvider: { [Locale(identifier: "en-US")] }
        )
        if let fallbackResolved {
            #expect(ScriptLanguageVariants.primaryLanguageCode(fallbackResolved.resolvedLocale) == "en")
        }
    }

    @Test
    @MainActor
    func scaffoldSuppressionSurvivesLocaleTransitionAndUnlinkMaintainsUniqueCardIDs() async {
        let suiteName = "dante.ios.issue43.suppress.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-ios-43-sup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let model = AppModel(
            defaults: defaults,
            filePersistence: ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json"))
        )
        model.speechLocaleIdentifier = "en-US"
        let en = model.createNewScript(
            title: "Launch",
            pages: ["Welcome back everyone to another episode of our creator studio walkthrough."]
        )
        let outcome = model.createLanguageVariant(from: en.id, localeIdentifier: "es-ES")
        guard case .created(let es, _) = outcome else {
            Issue.record("Expected es-ES variant")
            return
        }

        // AppModel seeds pending suppression for the newly created variant (covering both RootView & ScriptLibrarySheet)
        let preserved = model.consumePendingSuppressedLanguage(for: es.id)
        #expect(preserved == "en")
        #expect(model.consumePendingSuppressedLanguage(for: es.id) == nil)

        // SpeechLanguageSuggestionCoordinator preserves suppression across reset and matches zh -> zh-Hans/zh-Hant
        let coordinator = SpeechLanguageSuggestionCoordinator(
            debounceDuration: .milliseconds(5),
            detector: { _, _ in
                SpeechLanguageSuggestion(
                    detectedLanguageIdentifier: "zh-Hans",
                    languageCode: "zh",
                    localeIdentifier: "zh-Hans-CN",
                    confidence: 0.95
                )
            }
        )
        coordinator.reset(text: "你好世界这是一个测试脚本用于验证中文检测抑制功能", currentLocaleIdentifier: "en-US", preserveIgnoredLanguage: "zh")
        try? await Task.sleep(for: .milliseconds(30))
        #expect(coordinator.suggestion == nil)

        // Unlinking original source from 3-variant group keeps unique ScriptLibraryCardIDs & avoids re-absorption
        _ = model.createLanguageVariant(from: en.id, localeIdentifier: "fr-FR")
        #expect(model.unlinkLanguageVariant(scriptID: en.id))
        let sections = model.groupedSections(matchedScripts: model.scripts)
        #expect(Set(sections.all.map(\.id)).count == sections.all.count)

        let freshOutcome = model.createLanguageVariant(from: en.id, localeIdentifier: "es-ES")
        guard case .created(let freshES, _) = freshOutcome else {
            Issue.record("Expected fresh es-ES variant on unlinked source")
            return
        }
        #expect(freshES.linkedVariantGroupID != es.linkedVariantGroupID)

        // Group pin & folder move update all siblings together
        let folder = model.createFolder(name: "Multilingual")
        model.togglePinForGroup(representativeID: es.id, targetPinned: true)
        model.moveGroupToFolder(representativeID: es.id, toFolderID: folder.id)
        let esGroup = model.linkedVariants(for: es)
        #expect(esGroup.count == 2)
        #expect(esGroup.allSatisfy { $0.isPinned })
        #expect(esGroup.allSatisfy { $0.folderID == folder.id })
    }

    @Test
    func offMainActorNonisolatedGroupingAndLegacyJSONDecoding() async throws {
        let result = try await Task.detached { () -> (Int, Bool) in
            let legacyJSON = """
            [
              {
                "id": "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
                "title": "Legacy iOS Script",
                "pages": ["Hello iOS"],
                "targetWPM": 150,
                "isPinned": true,
                "createdAt": "2026-01-01T00:00:00Z",
                "updatedAt": "2026-01-02T00:00:00Z"
              }
            ]
            """
            let decoded = try ScriptLibraryJSONCodec.makeDecoder().decode([DanteScript].self, from: Data(legacyJSON.utf8))
            let sections = ScriptLanguageVariants.groupedSections(
                matchedScripts: decoded,
                allActiveScripts: decoded,
                selectedScriptID: decoded.first?.id
            )
            return (sections.pinned.count, decoded[0].linkedVariantGroupID == nil)
        }.value

        #expect(result.0 == 1)
        #expect(result.1 == true)
    }
}
