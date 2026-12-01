import Foundation
import SwiftUI
import Testing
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
