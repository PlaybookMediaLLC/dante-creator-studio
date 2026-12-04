import Foundation
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import TextreamiOS

struct CreatorFeaturesTests {
    @Test
    func scriptMetricsExcludesStageDirectionsAndEstimatesDuration() {
        let script = "[smile] Welcome to Dante for Creators. [pause] " + Array(repeating: "word", count: 145).joined(separator: " ")
        let metrics = ScriptMetrics.measure(text: script, wordsPerMinute: 150)

        #expect(metrics.spokenWordCount == 150)
        #expect(metrics.estimatedSeconds == 60)
        #expect(metrics.formattedDuration == "1:00")
        #expect(metrics.summaryLabel == "150 words · ~1:00")
    }

    @Test
    func scriptMetricsFormatsShortAndLongDurations() {
        #expect(ScriptMetrics.formattedDuration(seconds: 0) == "0:00")
        #expect(ScriptMetrics.formattedDuration(seconds: 57) == "0:57")
        #expect(ScriptMetrics.formattedDuration(seconds: 3665) == "1:01:05")
    }

    @Test
    func scriptLibraryPersistenceRoundTripsAndSortsPinnedFirst() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteLibraryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let persistence = ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json"))

        let olderPinned = DanteScript(
            title: "Pinned Intro",
            pages: ["Intro text"],
            presetID: .youtubeStudio,
            targetWPM: 150,
            isPinned: true,
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        let newerUnpinned = DanteScript(
            title: "Latest Reel",
            pages: ["Short reel script"],
            presetID: .shortsReels,
            targetWPM: 165,
            isPinned: false,
            createdAt: Date(timeIntervalSince1970: 200),
            updatedAt: Date(timeIntervalSince1970: 200)
        )

        #expect(persistence.save([newerUnpinned, olderPinned]))
        let loaded = persistence.load()
        #expect(loaded.count == 2)
        #expect(loaded[0].title == "Pinned Intro")
        #expect(loaded[1].title == "Latest Reel")

        let filtered = ScriptLibraryPersistence.filtered(loaded, query: "reel")
        #expect(filtered.count == 1)
        #expect(filtered[0].title == "Latest Reel")
    }

    @MainActor
    @Test
    func appModelAppliesCreatorPresetsAndManagesScripts() {
        let suiteName = "CreatorFeaturesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        #expect(model.scripts.count == 1)

        model.apply(preset: CreatorPreset.preset(for: .shortsReels))
        #expect(model.sessionMode == .record)
        #expect(model.cameraEnabled)
        #expect(model.followMode == .wordTracking)
        #expect(model.readingPosition == .nearCamera)
        #expect(model.activeTargetWPM == 165)
        #expect(model.activePreset?.id == .shortsReels)

        let second = model.createNewScript(title: "Podcast Episode 12", text: "Hello listeners")
        #expect(model.scripts.count == 2)
        #expect(model.selectedScriptID == second.id)
        #expect(model.script == "Hello listeners")

        model.apply(preset: CreatorPreset.preset(for: .podcastInterview))
        #expect(model.sessionMode == .read)
        #expect(model.activeTargetWPM == 140)

        model.deleteScript(scriptID: second.id)
        #expect(model.scripts.count == 1)
    }

    @Test
    func openSourceLicenseCatalogIncludesRequiredMITAndOpenDyslexicAttributions() {
        let entries = OpenSourceLicenseCatalog.entries(includeLocalSpeechModels: false)
        #expect(entries.count == 2)
        #expect(entries[0].id == "textream")
        #expect(entries[0].fullText.contains("Copyright (c) 2026 Fatih Kadir Akin"))
        #expect(entries[0].fullText.contains("MIT License"))
        #expect(entries[1].id == "opendyslexic")
        #expect(entries[1].licenseType.contains("SIL Open Font License"))
    }

    @Test
    func openSourceLicenseCatalogIncludesSpeechSynthesisWhenEnabled() {
        let entries = OpenSourceLicenseCatalog.entries(
            includeLocalSpeechModels: false,
            includeSpeechSynthesis: true,
            synthesisLicenseText: "Kokoro-82M Apache 2.0 Notice"
        )
        #expect(entries.map(\.id) == ["textream", "opendyslexic", "fluidaudio-kokoro"])
        #expect(entries[2].fullText.contains("Kokoro-82M Apache 2.0 Notice"))
    }

    @MainActor
    @Test
    func appModelPersistsAppearanceAndCreatesTemplateScripts() {
        let suiteName = "CreatorFeaturesTests.Appearance.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        #expect(model.appAppearance == .system)
        #expect(model.appAppearance.colorScheme == nil)

        model.appAppearance = model.appAppearance.next()
        #expect(model.appAppearance == .dark)
        #expect(model.appAppearance.colorScheme == .dark)

        model.appAppearance = model.appAppearance.next()
        #expect(model.appAppearance == .light)
        #expect(model.appAppearance.colorScheme == .light)

        let reloaded = AppModel(defaults: defaults)
        #expect(reloaded.appAppearance == .light)

        let preset = CreatorPreset.preset(for: .youtubeStudio)
        let templated = reloaded.createScriptFromTemplate(preset)
        #expect(templated.presetID == .youtubeStudio)
        #expect(reloaded.selectedScriptID == templated.id)
        #expect(!reloaded.script.isEmpty)
        #expect(reloaded.activeTargetWPM == preset.targetWPM)
    }

    @MainActor
    @Test
    func appModelPreservesMultiPageEditsFoldersTagsAndReadingErgonomics() {
        let suiteName = "CreatorFeaturesTests.Ergonomics.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        let folder = model.createFolder(name: "YouTube Series", colorToken: .emerald)
        let multi = model.createNewScript(
            title: "Launch Episode",
            pages: ["Page one hook", "Page two body"],
            folderID: folder.id,
            tags: ["Launch", "4K"],
            pageTitles: ["Hook", "Body"]
        )

        #expect(model.activePages.count == 2)
        #expect(model.selectedPageIndex == 0)
        #expect(model.script == "Page one hook")

        // Editing page 2 must NEVER overwrite page 1!
        model.selectPage(at: 1)
        #expect(model.script == "Page two body")
        model.script = "Page two revised body"
        #expect(model.activePages == ["Page one hook", "Page two revised body"])

        // Non-destructive folder delete leaves script intact as Unfiled
        model.deleteFolder(id: folder.id)
        #expect(model.folders.isEmpty)
        #expect(model.scripts.contains { $0.id == multi.id })
        #expect(model.scriptCount(for: .unfiled) >= 1)

        // Ergonomics clamping & persistence
        model.readingMarginPercent = 0.85
        model.lineSpacingMultiplier = 5.0
        model.eyeLineIndicatorStyle = .arrowsAndBar
        model.emphasisColorPreset = .blue
        model.markdownHeadingSplitLevel = .h1AndH2

        let reloaded = AppModel(defaults: defaults)
        #expect(abs(reloaded.readingMarginPercent - ReadingErgonomicsBounds.marginRange.upperBound) < 0.001)
        #expect(abs(reloaded.lineSpacingMultiplier - ReadingErgonomicsBounds.lineSpacingRange.upperBound) < 0.001)
        #expect(reloaded.eyeLineIndicatorStyle == .arrowsAndBar)
        #expect(reloaded.emphasisColorPreset == .blue)
        #expect(reloaded.markdownHeadingSplitLevel == .h1AndH2)
        #expect(reloaded.selectedPageIndex == 1)
        #expect(reloaded.script == "Page two revised body")

        // PromptSessionController multi-page navigation updates titles and defers pre-speech chapter markers
        let config = reloaded.configuration()
        #expect(config.resolvedPages == ["Page one hook", "Page two revised body"])
        #expect(config.pageTitles == ["Hook", "Body"])
        let controller = PromptSessionController(configuration: config)
        #expect(controller.currentPageIndex == 1)
        #expect(controller.hasPreviousPage)
        controller.goToPreviousPage()
        #expect(controller.currentPageIndex == 0)
        #expect(controller.currentPageTitle == "Hook")
        #expect(controller.nextPageTitle == "Body")
        #expect(!controller.hasRecordedTimeline)
        controller.shutdown()
    }

    @MainActor
    @Test
    func sharedTakeHistoryAndOBSAnchoringCompileAndRoundTripUnderSwift6() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteiOSTakeHistory-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let script = PromptScript("Welcome back creators ready to film")
        var recorder = TakeTimelineRecorder(script: script)
        recorder.anchorStart(at: 10.0, label: "OBS Record Start", isOBSAnchored: true)
        recorder.recordProgress(characterOffset: script.words[2].characterRange.upperBound, at: 12.0)

        let scriptID = UUID()
        let record = recorder.makeRecord(
            at: 13.0,
            scriptTitle: "iOS Shared Test",
            targetWPM: 150,
            scriptID: scriptID,
            obsOutputFilename: "ios_take.mov"
        )
        let summary = TakeSummary(
            durationSeconds: 3.0,
            averageWPM: 150,
            targetWPM: 150,
            spokenWordsCompleted: 3,
            totalSpokenWords: 6,
            completionRatio: 0.5,
            retakeCount: 0,
            longestPauseSeconds: 0.4
        )

        let summaryData = try JSONEncoder().encode(summary)
        let decodedSummary = try JSONDecoder().decode(TakeSummary.self, from: summaryData)
        #expect(decodedSummary == summary)

        let persistence = TakeHistoryPersistence(baseDirectoryURL: tempDir)
        let merged = TakeHistoryPersistence.mergeUpsert(
            record: record,
            summary: summary,
            scriptID: scriptID,
            obsAnchored: true,
            obsOutputFilename: "ios_take.mov",
            into: []
        )
        #expect(persistence.saveSidecar(merged.effectiveRecord, for: merged.entry.id))
        #expect(persistence.hasSidecar(for: merged.entry.id))
        #expect(persistence.saveIndex(merged.entries))

        let loaded = persistence.loadIndexResult()
        if case .loaded(let entries) = loaded {
            #expect(entries.count == 1)
            #expect(entries[0].obsAnchored == true)
            #expect(entries[0].obsOutputFilename == "ios_take.mov")
        } else {
            Issue.record("Expected .loaded index result")
        }
    }

    @MainActor
    @Test
    func studioRemoteClientDecodesV2ScriptListAndCommandResults() throws {
        let client = StudioRemoteClient()
        let scriptID = UUID()
        let encoder = StudioRemoteCodec.makeEncoder()

        let summary = StudioRemoteScriptSummary(
            id: scriptID,
            title: "Studio Intro",
            previewSnippet: "Welcome back to the channel.",
            pageCount: 2,
            spokenWordCount: 180,
            estimatedSeconds: 72,
            targetWPM: 150,
            presetID: .youtubeStudio,
            isPinned: true,
            updatedAt: Date()
        )
        let listData = try encoder.encode(
            StudioRemoteScriptListPayload(
                activeScriptID: scriptID,
                isSessionActive: true,
                scripts: [summary],
                lanSyncEnabled: true
            )
        )
        client.handleIncomingData(listData)
        #expect(client.remoteScripts.count == 1)
        #expect(client.remoteActiveScriptID == scriptID)
        #expect(client.serverSupportsLANSync)

        let errorResultData = try encoder.encode(
            StudioRemoteCommandResult(
                action: .startScript,
                ok: false,
                error: "Mac has unsaved changes."
            )
        )
        client.handleIncomingData(errorResultData)
        #expect(client.lastCommandError == "Mac has unsaved changes.")

        let authFailData = try encoder.encode(
            StudioRemoteCommandResult(
                action: .auth,
                ok: false,
                error: "Invalid pairing PIN."
            )
        )
        client.handleIncomingData(authFailData)
        if case .failed(let message) = client.connectionState {
            #expect(message == "Invalid pairing PIN.")
        } else {
            Issue.record("Expected failed state after auth rejection, got \(client.connectionState)")
        }
        #expect(client.remoteScripts.isEmpty)
        #expect(!client.serverSupportsLANSync)
    }

    @MainActor
    @Test
    func appModelPreservesMultiPageMacScriptsAndSyncsViaBonjourBridgeAndCloudKitPush() async {
        let suiteName = "CreatorFeaturesTests.Sync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteIOSSync-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let filePersistence = ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json"))
        let cloudTransport = InMemoryScriptSyncTransport()
        let coordinator = ScriptSyncCoordinator(transport: cloudTransport, baselineDefaults: defaults)

        let macMultiPage = DanteScript(
            title: "Multi-Page Mac Script",
            pages: ["Mac Page 1", "Mac Page 2", "Mac Page 3"],
            presetID: .keynoteLive,
            targetWPM: 140
        )
        let mockBridge = MockLANScriptSyncBridge(
            hostName: "Studio Mac",
            remoteScripts: [macMultiPage]
        )

        let model = AppModel(
            defaults: defaults,
            filePersistence: filePersistence,
            syncCoordinator: coordinator,
            lanSyncBridge: mockBridge
        )
        model.iCloudSyncEnabled = false
        model.lanSyncEnabled = true

        // 1-RTT Bonjour LAN merge pulls Mac's 3-page script
        await model.syncScripts()
        #expect(mockBridge.syncCallCount == 1)
        #expect(model.lastLANSyncAt != nil)
        #expect(model.scripts.contains(where: { $0.id == macMultiPage.id }))
        #expect(defaults.data(forKey: "ios.scriptLibrary") == nil)

        // Editing page 1 on iOS must preserve pages 2 and 3 from Mac
        if let pulled = model.scripts.first(where: { $0.id == macMultiPage.id }) {
            model.selectScript(pulled)
            model.script = "Edited Page 1 on iPhone"
            let updated = model.scripts.first(where: { $0.id == macMultiPage.id })
            #expect(updated?.pages == ["Edited Page 1 on iPhone", "Mac Page 2", "Mac Page 3"])
        } else {
            Issue.record("Expected pulled multi-page script in model.scripts")
        }

        // Silent CloudKit push pull returns .newData without echoing writes back
        model.iCloudSyncEnabled = true
        let cloudScript = DanteScript(title: "From CloudKit Push", pages: ["Instant push body"])
        cloudTransport.seedRemote([cloudScript], markAsDelta: true)
        let savesBefore = cloudTransport.pushCallCount
        let pullResult = await model.handleRemoteCloudKitNotification()
        #expect(pullResult == .newData)
        #expect(cloudTransport.pushCallCount == savesBefore)
        #expect(model.scripts.contains(where: { $0.id == cloudScript.id }))
    }

    @Test
    func roughCutBuilderComputesSavingsAndExportsValidTimelinesOnIOS() {
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "iPhone Studio Reel",
            createdAt: Date(timeIntervalSince1970: 1_760_000_000),
            durationSeconds: 14.0,
            targetWPM: 165,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Hook", startSeconds: 0.4, endSeconds: 1.0, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "stumble", startSeconds: 1.3, endSeconds: 2.3, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "clean", startSeconds: 2.8, endSeconds: 3.4, passIndex: 1),
                WordTimingSample(wordIndex: 2, text: "outro", startSeconds: 6.4, endSeconds: 7.2, passIndex: 1),
            ],
            markers: [
                TakeMarker(kind: .chapter, timestampSeconds: 0.0, label: "Hook", wordIndex: 0),
                TakeMarker(kind: .manual, timestampSeconds: 6.6, label: "CTA", wordIndex: 2),
            ]
        )

        let plan = RoughCutBuilder.build(from: record, options: RoughCutOptions(keepRetakesAsDisabledClips: true))
        #expect(plan.isAvailable)
        #expect(plan.clips.count == 3)
        #expect(plan.discardedRetakes.count == 1)
        #expect(plan.summary.hasCuts)
        #expect(abs((plan.summary.retakeSecondsRemoved + plan.summary.silenceSecondsRemoved) - plan.summary.totalSavedSeconds) < 0.001)
        #expect(plan.summary.badgeText.hasPrefix("Rough Cut ready · Cuts "))

        let fcpxmlKeep = TakeExportFormat.roughCutFCPXMLKeepRetakes.render(record: record, frameRate: 30)
        #expect(fcpxmlKeep.contains("<fcpxml version=\"1.10\">"))
        #expect(fcpxmlKeep.contains("enabled=\"0\""))
        #expect(fcpxmlKeep.contains("CTA"))

        let edl = TakeExportFormat.roughCutEDL.render(record: record, frameRate: 30)
        #expect(edl.contains("FCM: NON-DROP FRAME"))
        #expect(edl.contains("AA/V"))
        #expect(edl.contains("* FROM CLIP NAME: iPhone-Studio-Reel-Source.mov"))
    }

    @MainActor
    @Test
    func savedRecordingsStoreHydratesCachesInvalidatesAndExportsRoughCuts() async throws {
        let suiteName = "CreatorFeaturesTests.RoughCut.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteIOSRoughCut-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sidecarPersistence = TakeSidecarPersistence(directoryURL: tempDir)
        let store = SavedRecordingsStore(
            defaults: defaults,
            defaultsKey: "test.roughcut.assets",
            sidecarPersistence: sidecarPersistence
        )
        let assetID = "PHAsset/TEST-ROUGH-CUT:L0/001"
        store.remember(assetIdentifier: assetID)

        let initialRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "iOS Rough Cut Take",
            createdAt: Date(timeIntervalSince1970: 1_760_000_000),
            durationSeconds: 12.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "First", startSeconds: 0.5, endSeconds: 1.2, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "mistake", startSeconds: 1.5, endSeconds: 2.5, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "clean", startSeconds: 3.0, endSeconds: 3.8, passIndex: 1),
                WordTimingSample(wordIndex: 2, text: "done", startSeconds: 7.0, endSeconds: 8.0, passIndex: 1),
            ],
            markers: [TakeMarker(kind: .chapter, timestampSeconds: 0.0, label: "Opening", wordIndex: 0)]
        )

        // Save directly to disk so we test async background hydration from cold cache
        #expect(sidecarPersistence.save(initialRecord, for: assetID))
        #expect(store.sidecarMetadata(for: assetID) == nil)
        await store.hydrateSidecarMetadata(for: assetID)

        let hydrated = try #require(store.sidecarMetadata(for: assetID))
        #expect(hydrated.hasSidecar)
        #expect(hydrated.hasWordTimings)
        let hydratedSummary = try #require(hydrated.roughCutSummary)
        #expect(hydratedSummary.hasCuts)

        // Non-tautological cache proof: delete file on disk directly -> cached metadata still returns hydrated summary
        sidecarPersistence.delete(for: assetID)
        #expect(store.roughCutSummary(for: assetID) == hydratedSummary)

        // Saving updated record invalidates cache and reflects new clean take immediately
        let cleanRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "iOS Clean Take",
            createdAt: Date(timeIntervalSince1970: 1_760_000_100),
            durationSeconds: 2.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Clean", startSeconds: 0.2, endSeconds: 0.9, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "take", startSeconds: 0.9, endSeconds: 1.6, passIndex: 0),
            ],
            markers: []
        )
        store.saveTakeRecord(cleanRecord, for: assetID)
        let updatedSummary = try #require(store.roughCutSummary(for: assetID))
        #expect(!updatedSummary.hasCuts)

        // Temporary exports produce valid .fcpxml (clean & keepRetakes) and .edl files
        store.saveTakeRecord(initialRecord, for: assetID)
        let cleanXMLURL = try #require(store.exportURL(for: assetID, format: .roughCutFCPXML))
        let keepXMLURL = try #require(store.exportURL(for: assetID, format: .roughCutFCPXMLKeepRetakes))
        let edlURL = try #require(store.exportURL(for: assetID, format: .roughCutEDL))
        defer {
            try? FileManager.default.removeItem(at: cleanXMLURL.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: keepXMLURL.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: edlURL.deletingLastPathComponent())
        }

        let cleanXML = try String(contentsOf: cleanXMLURL, encoding: .utf8)
        let keepXML = try String(contentsOf: keepXMLURL, encoding: .utf8)
        let edlText = try String(contentsOf: edlURL, encoding: .utf8)
        #expect(!cleanXML.contains("enabled=\"0\""))
        #expect(keepXML.contains("enabled=\"0\""))
        #expect(edlText.contains("AA/V"))

        // Lazy TakeExportTransferable exports format-accurate UTTypes (fcpxml conforming to .xml, .data for EDL)
        #expect(TakeExportTransferable.fcpxmlContentType.conforms(to: .xml))
        #expect(TakeExportTransferable.fcpxmlContentType.preferredFilenameExtension == "fcpxml")
        let xmlTransferable = store.exportTransferable(for: assetID, format: .roughCutFCPXMLKeepRetakes)
        let edlTransferable = store.exportTransferable(for: assetID, format: .roughCutEDL)
        let exportedXMLData = try await xmlTransferable.exported(as: TakeExportTransferable.fcpxmlContentType)
        let exportedEDLData = try await edlTransferable.exported(as: .data)
        let exportedXMLStr = String(decoding: exportedXMLData, as: UTF8.self)
        let exportedEDLStr = String(decoding: exportedEDLData, as: UTF8.self)
        #expect(exportedXMLStr.contains("<fcpxml version=\"1.10\">"))
        #expect(exportedXMLStr.contains("enabled=\"0\""))
        #expect(exportedEDLStr.contains("AA/V"))

        // Sidecar with all-non-finite wordTimings reports roughCutSummary == nil (unavailable)
        let badWordRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Non-Finite Words",
            createdAt: Date(timeIntervalSince1970: 1_760_000_200),
            durationSeconds: 5.0,
            targetWPM: 150,
            wordTimings: [WordTimingSample(wordIndex: 0, text: "Bad", startSeconds: .nan, endSeconds: .nan, passIndex: 0)],
            markers: []
        )
        let badMeta = SidecarBadgeMetadata.from(record: badWordRecord)
        #expect(badMeta.hasSidecar)
        #expect(badMeta.roughCutSummary == nil)

        // Forget deletes sidecar and evicts in-memory cache; hydrating a forgotten ID does not resurrect metadata
        store.forget(assetIdentifiers: [assetID])
        #expect(store.sidecarMetadata(for: assetID) == nil)
        #expect(!sidecarPersistence.exists(for: assetID))
        await store.hydrateSidecarMetadata(for: assetID)
        #expect(store.sidecarMetadata(for: assetID) == nil)
    }

    @Test @MainActor
    func appModelPersistsClampsResetsAndPropagatesRoughCutOptionsToStore() async throws {
        let suiteName = "CreatorFeaturesTests.RoughCutSettings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults, filePersistence: nil)
        #expect(model.roughCutOptions.hasDefaultTiming)
        #expect(model.configuration().roughCutOptions == .default)

        // Custom values persist across reloads and flow into PromptSessionConfiguration
        model.roughCutMinSilenceSeconds = 0.5
        model.roughCutPrePadSeconds = 0.04
        model.roughCutPostPadSeconds = 0.06
        #expect(!model.roughCutOptions.hasDefaultTiming)
        #expect(model.configuration().roughCutOptions == model.roughCutOptions)

        let reloaded = AppModel(defaults: defaults, filePersistence: nil)
        #expect(abs(reloaded.roughCutMinSilenceSeconds - 0.5) < 0.0001)
        #expect(abs(reloaded.roughCutPrePadSeconds - 0.04) < 0.0001)
        #expect(abs(reloaded.roughCutPostPadSeconds - 0.06) < 0.0001)

        // Hostile non-finite / out-of-range inputs clamp cleanly and persist clamped values
        reloaded.roughCutMinSilenceSeconds = .nan
        reloaded.roughCutPrePadSeconds = -1.0
        reloaded.roughCutPostPadSeconds = 42.0
        #expect(abs(reloaded.roughCutMinSilenceSeconds - RoughCutOptions.defaultMinSilenceSeconds) < 0.0001)
        #expect(abs(reloaded.roughCutPrePadSeconds - RoughCutOptions.padRange.lowerBound) < 0.0001)
        #expect(abs(reloaded.roughCutPostPadSeconds - RoughCutOptions.padRange.upperBound) < 0.0001)

        let postClampReloaded = AppModel(defaults: defaults, filePersistence: nil)
        #expect(abs(postClampReloaded.roughCutMinSilenceSeconds - RoughCutOptions.defaultMinSilenceSeconds) < 0.0001)
        #expect(abs(postClampReloaded.roughCutPrePadSeconds - RoughCutOptions.padRange.lowerBound) < 0.0001)
        #expect(abs(postClampReloaded.roughCutPostPadSeconds - RoughCutOptions.padRange.upperBound) < 0.0001)

        reloaded.resetRoughCutDefaults()
        #expect(reloaded.roughCutOptions.hasDefaultTiming)

        // SavedRecordingsStore invalidates and rehydrates cached SidecarBadgeMetadata when options change
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteiOSRoughCutOpts-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sidecarPersistence = TakeSidecarPersistence(directoryURL: tempDir)
        let store = SavedRecordingsStore(
            defaults: defaults,
            defaultsKey: "ios.savedRecordings.roughCutOpts",
            sidecarPersistence: sidecarPersistence
        )
        let assetID = "ios-asset-opts-\(UUID().uuidString)"
        store.remember(assetIdentifier: assetID)

        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "iOS Custom Threshold",
            createdAt: Date(timeIntervalSince1970: 1_760_000_500),
            durationSeconds: 6.0,
            targetWPM: 150,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "First", startSeconds: 0.2, endSeconds: 1.0, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "Second", startSeconds: 1.9, endSeconds: 2.8, passIndex: 0),
                WordTimingSample(wordIndex: 2, text: "Third", startSeconds: 5.0, endSeconds: 5.8, passIndex: 0),
            ],
            markers: []
        )
        let tight = RoughCutOptions(minSilenceToCutSeconds: 0.5, prePadSeconds: 0.05, postPadSeconds: 0.05)
        let relaxed = RoughCutOptions(minSilenceToCutSeconds: 1.5, prePadSeconds: 0.12, postPadSeconds: 0.18)

        store.saveTakeRecord(record, for: assetID, options: tight)
        let tightSummary = try #require(store.sidecarMetadata(for: assetID, options: tight)?.roughCutSummary)
        #expect(tightSummary.keptClipCount == 3)
        #expect(store.sidecarMetadata(for: assetID, options: relaxed) == nil)

        await store.hydrateSidecarMetadata(for: assetID, options: relaxed)
        let relaxedSummary = try #require(store.sidecarMetadata(for: assetID, options: relaxed)?.roughCutSummary)
        #expect(relaxedSummary.keptClipCount == 2)
        #expect(tightSummary.silenceSecondsRemoved > relaxedSummary.silenceSecondsRemoved)
    }

    @MainActor
    @Test
    func transcriptJSONExportsRoundTripDictionaryPremiereAndTransferableOnIOS() async throws {
        let suiteName = "CreatorFeaturesTests.TranscriptJSON.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteiOSTranscriptJSON-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let scriptID = UUID()
        let personalEntry = PronunciationEntry(term: "dantefx", localeIdentifier: "en-US", scope: .personal)
        let projectEntry = PronunciationEntry(term: "DanteFX", localeIdentifier: "en-US", scope: .project(scriptID))
        let multiWordEntry = PronunciationEntry(term: "DaVinci Resolve", localeIdentifier: "en-US", scope: .personal)
        let dictionary = PronunciationDictionary(entries: [personalEntry, projectEntry, multiWordEntry])

        // 1. Verify PromptSessionController.makeTakeRecord() stamps scriptID & localeIdentifier for project-scoped dictionary overrides
        let config = PromptSessionConfiguration(
            script: "Welcome to dantefx inside davinci resolve.",
            sessionMode: .read,
            cameraEnabled: false,
            followMode: .classic,
            mirrorEnabled: false,
            mirrorAxis: .horizontal,
            readingPosition: .nearCamera,
            scrollSpeed: 3.0,
            fontFamily: .sans,
            fontSize: .lg,
            textColor: .white,
            cueColor: .white,
            cueBrightness: .medium,
            overlayOpacity: 0.5,
            speechLocaleIdentifier: "en-GB",
            scriptTitle: "iOS Exact Spelling Take",
            pages: ["Welcome to dantefx inside davinci resolve."],
            scriptID: scriptID,
            pronunciationDictionary: dictionary
        )
        let session = PromptSessionController(configuration: config)
        let captured = session.makeTakeRecord()
        #expect(captured.scriptID == scriptID)
        #expect(captured.localeIdentifier == "en-GB")

        // 2. Round-trip clean-pass, full-take, and strict Adobe Premiere Pro v1.0.0 JSON on iOS
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "iOS Studio Transcript",
            createdAt: Date(timeIntervalSince1970: 1_760_000_123.789),
            durationSeconds: 7.5,
            targetWPM: 155,
            wordTimings: [
                WordTimingSample(wordIndex: 0, text: "Welcome", startSeconds: 0.5, endSeconds: 0.9, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "stumble", startSeconds: 1.0, endSeconds: 1.4, passIndex: 0),
                WordTimingSample(wordIndex: 1, text: "to", startSeconds: 1.8, endSeconds: 2.0, passIndex: 1),
                WordTimingSample(wordIndex: 2, text: "dantefx", startSeconds: 2.0, endSeconds: 2.6, passIndex: 1),
                WordTimingSample(wordIndex: 3, text: "in", startSeconds: 2.6, endSeconds: 2.8, passIndex: 1),
                WordTimingSample(wordIndex: 4, text: "davinci", startSeconds: 2.8, endSeconds: 3.3, passIndex: 1),
                WordTimingSample(wordIndex: 5, text: "resolve!", startSeconds: 3.3, endSeconds: 4.0, passIndex: 1),
            ],
            markers: [TakeMarker(kind: .chapter, timestampSeconds: 0.0, label: "Intro", wordIndex: 0)],
            scriptID: scriptID,
            localeIdentifier: "en-GB"
        )

        let sidecarPersistence = TakeSidecarPersistence(directoryURL: tempDir)
        let store = SavedRecordingsStore(
            defaults: defaults,
            defaultsKey: "ios.savedRecordings.transcriptJSON",
            sidecarPersistence: sidecarPersistence
        )
        let assetID = "PHAsset/TRANSCRIPT-JSON:L0/001"
        store.remember(assetIdentifier: assetID)
        store.saveTakeRecord(record, for: assetID)

        // Verify SavedRecordingsStore.exportURL respects mode override for .transcriptJSONFullTake
        let sharedCleanOpts = TranscriptExportOptions(mode: .cleanPass, pronunciationDictionary: dictionary)
        let cleanURL = try #require(store.exportURL(for: assetID, format: .transcriptJSON, transcriptOptions: sharedCleanOpts))
        let fullURL = try #require(store.exportURL(for: assetID, format: .transcriptJSONFullTake, transcriptOptions: sharedCleanOpts))
        let premiereURL = try #require(store.exportURL(for: assetID, format: .premiereTranscriptJSON, transcriptOptions: sharedCleanOpts))
        defer {
            try? FileManager.default.removeItem(at: cleanURL.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: fullURL.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: premiereURL.deletingLastPathComponent())
        }

        #expect(cleanURL.pathExtension == "json")
        #expect(fullURL.lastPathComponent.hasSuffix("-Transcript-FullTake.json"))
        #expect(premiereURL.lastPathComponent.hasSuffix("-PremiereTranscript.json"))

        let decoder = TranscriptJSONExporter.makeDecoder()
        let cleanDoc = try decoder.decode(WordAlignedTranscriptDocument.self, from: Data(contentsOf: cleanURL))
        let fullDoc = try decoder.decode(WordAlignedTranscriptDocument.self, from: Data(contentsOf: fullURL))
        let premiereDoc = try decoder.decode(PremiereTranscriptDocument.self, from: Data(contentsOf: premiereURL))

        #expect(cleanDoc.mode == .cleanPass)
        #expect(cleanDoc.language == "en-GB")
        #expect(cleanDoc.segments.flatMap(\.words).map(\.word) == ["Welcome", "to", "DanteFX", "in", "DaVinci", "Resolve!"])
        #expect(fullDoc.mode == .fullTake)
        #expect(fullDoc.wordCount == 7)
        #expect(fullDoc.segments.count >= 2)
        #expect(premiereDoc.language == "en-gb")
        #expect(premiereDoc.segments.flatMap(\.words).map(\.text) == ["Welcome", "to", "DanteFX", "in", "DaVinci", "Resolve!"])

        // 3. Verify lazy TakeExportTransferable exports as UTType.json across all 3 transcript formats
        let transferable = store.exportTransferable(
            for: assetID,
            format: .transcriptJSON,
            fallbackLocaleIdentifier: "fr-FR",
            pronunciationDictionaryProvider: { dictionary }
        )
        let exportedJSONData = try await transferable.exported(as: .json)
        let transferredDoc = try decoder.decode(WordAlignedTranscriptDocument.self, from: exportedJSONData)
        // Recorded locale ("en-GB") MUST beat ambient fallbackLocaleIdentifier ("fr-FR")
        #expect(transferredDoc.language == "en-GB")
        #expect(transferredDoc.segments.flatMap(\.words).contains { $0.word == "DanteFX" })

        let fullTransferable = store.exportTransferable(
            for: assetID,
            format: .transcriptJSONFullTake,
            fallbackLocaleIdentifier: "fr-FR",
            pronunciationDictionaryProvider: { dictionary }
        )
        let exportedFullData = try await fullTransferable.exported(as: .json)
        let transferredFullDoc = try decoder.decode(WordAlignedTranscriptDocument.self, from: exportedFullData)
        #expect(transferredFullDoc.mode == .fullTake)
        #expect(transferredFullDoc.wordCount == 7)

        let premiereTransferable = store.exportTransferable(
            for: assetID,
            format: .premiereTranscriptJSON,
            fallbackLocaleIdentifier: "fr-FR",
            pronunciationDictionaryProvider: { dictionary }
        )
        let exportedPremiereData = try await premiereTransferable.exported(as: .json)
        let transferredPremiereDoc = try decoder.decode(PremiereTranscriptDocument.self, from: exportedPremiereData)
        #expect(transferredPremiereDoc.language == "en-gb")
        #expect(transferredPremiereDoc.segments.flatMap(\.words).contains { $0.text == "DanteFX" })

        // 4. Verify legacy unstamped iOS sidecar uses global fallbackLocaleIdentifier (never active script override)
        let unstampedAssetID = "PHAsset/LEGACY-UNSTAMPED:L0/002"
        store.remember(assetIdentifier: unstampedAssetID)
        let unstampedRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Legacy Unstamped Take",
            createdAt: Date(timeIntervalSince1970: 1_760_000_200),
            durationSeconds: 2.0,
            targetWPM: 150,
            wordTimings: [WordTimingSample(wordIndex: 0, text: "Bonjour", startSeconds: 0.2, endSeconds: 0.8, passIndex: 0)],
            markers: [],
            scriptID: nil,
            localeIdentifier: nil
        )
        store.saveTakeRecord(unstampedRecord, for: unstampedAssetID)
        let unstampedTransferable = store.exportTransferable(
            for: unstampedAssetID,
            format: .premiereTranscriptJSON,
            fallbackLocaleIdentifier: "fr-FR"
        )
        let unstampedPremiere = try decoder.decode(
            PremiereTranscriptDocument.self,
            from: try await unstampedTransferable.exported(as: .json)
        )
        #expect(unstampedPremiere.language == "fr-fr")
    }
}

@MainActor
private final class MockLANScriptSyncBridge: LANScriptSyncBridge {
    var isLANSyncReady: Bool = true
    var connectedHostDisplayName: String?
    var remoteScripts: [DanteScript]
    private(set) var syncCallCount: Int = 0

    init(hostName: String, remoteScripts: [DanteScript]) {
        self.connectedHostDisplayName = hostName
        self.remoteScripts = remoteScripts
    }

    func syncScripts(localScripts: [DanteScript]) async throws -> [DanteScript] {
        syncCallCount += 1
        let merged = DanteScript.merge(local: localScripts, remote: remoteScripts)
        remoteScripts = merged
        return merged
    }
}
