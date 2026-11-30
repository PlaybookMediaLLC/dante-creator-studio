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

        // PromptSessionController multi-page navigation emits chapter markers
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
        controller.shutdown()
    }
}
