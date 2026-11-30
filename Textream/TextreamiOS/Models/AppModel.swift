import Foundation
import Observation
import Speech

@Observable
@MainActor
final class AppModel {
    private enum Key {
        static let script = "ios.script"
        static let scriptLibrary = "ios.scriptLibrary"
        static let selectedScriptID = "ios.selectedScriptID"
        static let currentPageIndex = "ios.currentPageIndex"
        static let hasCompletedOnboarding = "ios.hasCompletedOnboarding"
        static let sessionMode = "ios.sessionMode"
        static let cameraEnabled = "ios.cameraEnabled"
        static let followMode = "ios.followMode"
        static let mirrorEnabled = "ios.mirrorEnabled"
        static let mirrorAxis = "ios.mirrorAxis"
        static let readingPosition = "ios.readingPosition"
        static let scrollSpeed = "ios.scrollSpeed"
        static let fontFamily = "ios.fontFamily"
        static let fontSize = "ios.fontSize"
        static let textColor = "ios.textColor"
        static let cueColor = "ios.cueColor"
        static let cueBrightness = "ios.cueBrightness"
        static let overlayOpacity = "ios.overlayOpacity"
        static let speechLocale = "ios.speechLocale"
        static let appAppearance = "ios.appAppearance"
        static let iCloudSyncEnabled = "ios.iCloudSyncEnabled"
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let filePersistence: ScriptLibraryPersistence?
    @ObservationIgnored private let syncCoordinator: ScriptSyncCoordinator
    @ObservationIgnored private var allScripts: [DanteScript]
    @ObservationIgnored private var isSynchronizingLibrary = false
    @ObservationIgnored private var syncTask: Task<Void, Never>?

    private(set) var scripts: [DanteScript]
    private(set) var syncStatus: ScriptSyncStatus = .idle(lastSynced: nil)
    var selectedScriptID: UUID
    /// Active page index within `activeScript?.pages` so editing on iOS never truncates
    /// Mac-synced multi-page scripts (`#96` prerequisite).
    var currentPageIndex: Int = 0 {
        didSet {
            defaults.set(currentPageIndex, forKey: Key.currentPageIndex)
        }
    }

    var script: String {
        didSet {
            defaults.set(script, forKey: Key.script)
            if !isSynchronizingLibrary {
                syncScriptTextToActiveLibraryEntry(script)
            }
        }
    }
    var sessionMode: SessionMode { didSet { defaults.set(sessionMode.rawValue, forKey: Key.sessionMode) } }
    var cameraEnabled: Bool { didSet { defaults.set(cameraEnabled, forKey: Key.cameraEnabled) } }
    var followMode: FollowMode { didSet { defaults.set(followMode.rawValue, forKey: Key.followMode) } }
    var mirrorEnabled: Bool { didSet { defaults.set(mirrorEnabled, forKey: Key.mirrorEnabled) } }
    var mirrorAxis: PromptMirrorAxis { didSet { defaults.set(mirrorAxis.rawValue, forKey: Key.mirrorAxis) } }
    var readingPosition: PromptReadingPosition {
        didSet { defaults.set(readingPosition.rawValue, forKey: Key.readingPosition) }
    }
    var scrollSpeed: Double { didSet { defaults.set(scrollSpeed, forKey: Key.scrollSpeed) } }
    var fontFamily: PromptFontFamily { didSet { defaults.set(fontFamily.rawValue, forKey: Key.fontFamily) } }
    var fontSize: PromptFontSize { didSet { defaults.set(fontSize.rawValue, forKey: Key.fontSize) } }
    var textColor: PromptColorPreset { didSet { defaults.set(textColor.rawValue, forKey: Key.textColor) } }
    var cueColor: PromptColorPreset { didSet { defaults.set(cueColor.rawValue, forKey: Key.cueColor) } }
    var cueBrightness: CueBrightness { didSet { defaults.set(cueBrightness.rawValue, forKey: Key.cueBrightness) } }
    var overlayOpacity: Double { didSet { defaults.set(overlayOpacity, forKey: Key.overlayOpacity) } }
    var speechLocaleIdentifier: String { didSet { defaults.set(speechLocaleIdentifier, forKey: Key.speechLocale) } }
    var appAppearance: AppAppearance {
        didSet { defaults.set(appAppearance.rawValue, forKey: Key.appAppearance) }
    }
    var iCloudSyncEnabled: Bool {
        didSet {
            defaults.set(iCloudSyncEnabled, forKey: Key.iCloudSyncEnabled)
            syncCoordinator.setEnabled(iCloudSyncEnabled)
        }
    }
    var hasCompletedOnboarding: Bool {
        didSet { defaults.set(hasCompletedOnboarding, forKey: Key.hasCompletedOnboarding) }
    }
    var isShowingSession = false
    var isShowingSettings = false
    var isShowingLibrary = false
    var isShowingOnboarding = false
    var isShowingQuickComposer = false
    var isShowingStudioRemote = false
    var isShowingRehearsalStudio = false
    var isShowingPronunciationEditor = false
    var isShowingVoiceoverStudio = false

    init(
        defaults: UserDefaults = .standard,
        filePersistence: ScriptLibraryPersistence? = nil,
        syncCoordinator: ScriptSyncCoordinator? = nil
    ) {
        self.defaults = defaults
        let resolvedPersistence: ScriptLibraryPersistence? =
            filePersistence ?? (defaults === UserDefaults.standard ? ScriptLibraryPersistence() : nil)
        self.filePersistence = resolvedPersistence
        let coordinator = syncCoordinator ?? ScriptSyncCoordinator.makeDefault()
        self.syncCoordinator = coordinator

        let hasPersistedLibrary = defaults.data(forKey: Key.scriptLibrary) != nil
            || (resolvedPersistence?.load().isEmpty == false)
        let loadedAll = Self.loadInitialScripts(
            defaults: defaults,
            filePersistence: resolvedPersistence
        )
        var visible = loadedAll.filter { !$0.isDeleted }
        var normalizedAll = loadedAll
        if visible.isEmpty {
            let welcome = DanteScript.welcomeScript(forMac: false)
            normalizedAll.append(welcome)
            normalizedAll = ScriptLibraryPersistence.sorted(normalizedAll)
            visible = normalizedAll.filter { !$0.isDeleted }
        }
        self.allScripts = normalizedAll
        self.scripts = visible

        let savedSelection = defaults.string(forKey: Key.selectedScriptID).flatMap(UUID.init(uuidString:))
        let initialSelected = visible.first(where: { $0.id == savedSelection }) ?? visible[0]
        self.selectedScriptID = initialSelected.id

        let savedPageIndex = defaults.integer(forKey: Key.currentPageIndex)
        let clampedPageIndex = max(0, min(savedPageIndex, max(0, initialSelected.pages.count - 1)))
        self.currentPageIndex = clampedPageIndex

        if hasPersistedLibrary, !initialSelected.pages.isEmpty {
            script = initialSelected.pages[clampedPageIndex]
        } else if let explicitSavedScript = defaults.string(forKey: Key.script) {
            script = explicitSavedScript
        } else {
            script = initialSelected.pages.first ?? Self.sampleScript
        }

        let restoredSessionMode = SessionMode(
            rawValue: defaults.string(forKey: Key.sessionMode) ?? ""
        ) ?? .read
        sessionMode = restoredSessionMode
        cameraEnabled = restoredSessionMode == .record
            || (defaults.object(forKey: Key.cameraEnabled) as? Bool ?? false)
        followMode = FollowMode(rawValue: defaults.string(forKey: Key.followMode) ?? "") ?? .wordTracking
        mirrorEnabled = defaults.object(forKey: Key.mirrorEnabled) as? Bool ?? false
        mirrorAxis = PromptMirrorAxis(
            rawValue: defaults.string(forKey: Key.mirrorAxis) ?? ""
        ) ?? .horizontal
        readingPosition = PromptReadingPosition(
            rawValue: defaults.string(forKey: Key.readingPosition) ?? ""
        ) ?? .nearCamera
        let savedSpeed = defaults.double(forKey: Key.scrollSpeed)
        scrollSpeed = savedSpeed > 0 ? savedSpeed : 3
        fontFamily = PromptFontFamily(rawValue: defaults.string(forKey: Key.fontFamily) ?? "") ?? .sans
        fontSize = PromptFontSize(rawValue: defaults.string(forKey: Key.fontSize) ?? "") ?? .lg
        textColor = PromptColorPreset(rawValue: defaults.string(forKey: Key.textColor) ?? "") ?? .white
        cueColor = PromptColorPreset(rawValue: defaults.string(forKey: Key.cueColor) ?? "") ?? .white
        cueBrightness = CueBrightness(rawValue: defaults.string(forKey: Key.cueBrightness) ?? "") ?? .dim
        let savedOpacity = defaults.double(forKey: Key.overlayOpacity)
        overlayOpacity = savedOpacity > 0 ? savedOpacity : 0.52
        appAppearance = AppAppearance(rawValue: defaults.string(forKey: Key.appAppearance) ?? "") ?? .system
        iCloudSyncEnabled = defaults.object(forKey: Key.iCloudSyncEnabled) as? Bool ?? true
        hasCompletedOnboarding = defaults.bool(forKey: Key.hasCompletedOnboarding)
        if let savedLocale = defaults.string(forKey: Key.speechLocale), !savedLocale.isEmpty {
            speechLocaleIdentifier = savedLocale
        } else {
            // Asking Speech for every supported locale can synchronously load
            // linguistic assets. Keep cold launch lightweight; Settings loads
            // the full list only when the user opens it.
            // en-US is guaranteed by Speech on supported iOS devices and is a
            // valid Picker tag until Settings lazily resolves a closer locale.
            speechLocaleIdentifier = "en-US"
            defaults.set(speechLocaleIdentifier, forKey: Key.speechLocale)
        }
        coordinator.onStatusChange = { [weak self] status in
            self?.syncStatus = status
        }
    }

    var normalizedScript: PromptScript { PromptScript(script) }
    var canStart: Bool {
        activePages.contains { !PromptScript($0).text.isEmpty }
    }

    var activeScript: DanteScript? {
        scripts.first { $0.id == selectedScriptID }
    }

    var activePages: [String] {
        activeScript?.pages ?? [script]
    }

    var activePageCount: Int {
        max(1, activePages.count)
    }

    var activeTargetWPM: Int {
        activeScript?.targetWPM ?? ScriptMetrics.defaultWPM
    }

    var activePreset: CreatorPreset? {
        activeScript?.presetID.map { CreatorPreset.preset(for: $0) }
    }

    var scriptMetrics: ScriptMetrics {
        ScriptMetrics.measure(pages: activePages, wordsPerMinute: activeTargetWPM)
    }

    func selectPage(at index: Int) {
        let pages = activePages
        guard !pages.isEmpty else { return }
        let clamped = max(0, min(index, pages.count - 1))
        currentPageIndex = clamped
        isSynchronizingLibrary = true
        script = pages[clamped]
        isSynchronizingLibrary = false
    }

    func addPage(text: String = "") {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        allScripts[idx].pages.append(text)
        allScripts[idx].updatedAt = Date()
        let newIndex = allScripts[idx].pages.count - 1
        refreshVisibleScripts()
        selectPage(at: newIndex)
        persistLibrary()
    }

    func startSession() {
        guard canStart else { return }
        isShowingSession = true
    }

    func markOnboardingCompleted() {
        hasCompletedOnboarding = true
    }

    func apply(preset: CreatorPreset) {
        sessionMode = preset.prefersRecordModeOnIOS ? .record : .read
        if sessionMode == .record {
            cameraEnabled = true
        }
        followMode = preset.prefersWordTracking ? .wordTracking : .classic
        readingPosition = preset.prefersNearCamera ? .nearCamera : .center
        fontSize = preset.prefersLargeFont ? .lg : .sm
        cueBrightness = preset.prefersBrightCues ? .bright : .medium
        scrollSpeed = preset.recommendedScrollWordsPerSecond

        if let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) {
            allScripts[idx].presetID = preset.id
            allScripts[idx].targetWPM = preset.targetWPM
            allScripts[idx].updatedAt = Date()
            refreshVisibleScripts()
            persistLibrary()
        }
    }

    // MARK: - iCloud Sync

    func syncWithCloud() async {
        let merged = await syncCoordinator.synchronize(
            localScripts: allScripts,
            enabled: iCloudSyncEnabled
        )
        applyMergedScripts(merged)
    }

    private func scheduleSync() {
        syncTask?.cancel()
        syncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self else { return }
            await self.syncWithCloud()
        }
    }

    private func applyMergedScripts(_ merged: [DanteScript]) {
        var nextAll = ScriptLibraryPersistence.sorted(merged)
        var visible = nextAll.filter { !$0.isDeleted }
        if visible.isEmpty {
            let welcome = DanteScript.welcomeScript(forMac: false)
            nextAll.append(welcome)
            nextAll = ScriptLibraryPersistence.sorted(nextAll)
            visible = nextAll.filter { !$0.isDeleted }
        }
        allScripts = nextAll
        scripts = visible
        if let active = visible.first(where: { $0.id == selectedScriptID }) {
            let clamped = max(0, min(currentPageIndex, max(0, active.pages.count - 1)))
            currentPageIndex = clamped
            isSynchronizingLibrary = true
            script = active.pages.isEmpty ? "" : active.pages[clamped]
            isSynchronizingLibrary = false
        } else if let first = visible.first {
            selectScript(first)
        }
        persistLibrary(triggerSync: false)
    }

    private func refreshVisibleScripts() {
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
    }

    // MARK: - Creator Script Library

    @discardableResult
    func createNewScript(title: String = "Untitled Script", text: String = "") -> DanteScript {
        let newEntry = DanteScript(
            title: title,
            pages: [text],
            presetID: activePreset?.id,
            targetWPM: activeTargetWPM
        )
        allScripts.insert(newEntry, at: 0)
        refreshVisibleScripts()
        selectScript(newEntry)
        persistLibrary()
        return newEntry
    }

    @discardableResult
    func createScriptFromTemplate(_ preset: CreatorPreset) -> DanteScript {
        let newEntry = DanteScript(
            title: "\(preset.name) Script",
            pages: preset.starterPages.isEmpty ? [""] : preset.starterPages,
            presetID: preset.id,
            targetWPM: preset.targetWPM
        )
        allScripts.insert(newEntry, at: 0)
        refreshVisibleScripts()
        selectScript(newEntry)
        apply(preset: preset)
        persistLibrary()
        return newEntry
    }

    func selectScript(_ entry: DanteScript) {
        selectedScriptID = entry.id
        currentPageIndex = 0
        defaults.set(entry.id.uuidString, forKey: Key.selectedScriptID)
        isSynchronizingLibrary = true
        script = entry.pages.first ?? ""
        isSynchronizingLibrary = false
    }

    func renameScript(scriptID: UUID, to newTitle: String) {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID }) else { return }
        allScripts[idx].title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        allScripts[idx].updatedAt = Date()
        refreshVisibleScripts()
        persistLibrary()
    }

    func togglePin(scriptID: UUID) {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID }) else { return }
        allScripts[idx].isPinned.toggle()
        allScripts[idx].updatedAt = Date()
        refreshVisibleScripts()
        persistLibrary()
    }

    @discardableResult
    func duplicateScript(scriptID: UUID) -> DanteScript? {
        guard let existing = scripts.first(where: { $0.id == scriptID }) else { return nil }
        let copy = DanteScript(
            title: "\(existing.displayTitle) Copy",
            pages: existing.pages,
            presetID: existing.presetID,
            targetWPM: existing.targetWPM,
            isPinned: false,
            folderID: existing.folderID,
            localeIdentifier: existing.localeIdentifier,
            speakerVoiceAssignments: existing.speakerVoiceAssignments
        )
        allScripts.insert(copy, at: 0)
        refreshVisibleScripts()
        selectScript(copy)
        persistLibrary()
        return copy
    }

    func deleteScript(scriptID: UUID) {
        guard scripts.count > 1 else { return }
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID }) else { return }
        let now = Date()
        allScripts[idx].deletedAt = now
        allScripts[idx].updatedAt = now
        _ = RehearsalSessionStore().deleteSessions(forScriptID: scriptID)
        refreshVisibleScripts()
        if selectedScriptID == scriptID, let first = scripts.first {
            selectScript(first)
        }
        persistLibrary()
    }

    func setActiveTargetWPM(_ wpm: Int) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        allScripts[idx].targetWPM = ScriptMetrics.clampedWPM(wpm)
        allScripts[idx].updatedAt = Date()
        refreshVisibleScripts()
        persistLibrary()
    }

    /// Strict `#103` locale precedence: `script.localeIdentifier ?? globalSpeechLocale`.
    var effectiveSpeechLocaleIdentifier: String {
        LocalizedNarrationCoordinator.effectiveLocale(
            scriptLocaleIdentifier: activeScript?.localeIdentifier,
            globalSpeechLocale: speechLocaleIdentifier
        )
    }

    /// Sets the active script's locale without mutating the creator's global default (`#103`).
    func setActiveLocaleIdentifier(_ localeIdentifier: String?) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        allScripts[idx].localeIdentifier = localeIdentifier
        allScripts[idx].updatedAt = Date()
        refreshVisibleScripts()
        persistLibrary()
    }

    private func syncScriptTextToActiveLibraryEntry(_ newText: String) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        if allScripts[idx].pages.isEmpty {
            allScripts[idx].pages = [""]
        }
        let safePageIdx = max(0, min(currentPageIndex, allScripts[idx].pages.count - 1))
        currentPageIndex = safePageIdx
        guard allScripts[idx].pages[safePageIdx] != newText else { return }
        allScripts[idx].pages[safePageIdx] = newText
        allScripts[idx].updatedAt = Date()
        refreshVisibleScripts()
        persistLibrary()
    }

    private func persistLibrary(triggerSync: Bool = true) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let encoded = try? encoder.encode(allScripts) {
            defaults.set(encoded, forKey: Key.scriptLibrary)
        }
        defaults.set(selectedScriptID.uuidString, forKey: Key.selectedScriptID)
        filePersistence?.save(allScripts)
        if triggerSync {
            scheduleSync()
        }
    }

    private static func loadInitialScripts(
        defaults: UserDefaults,
        filePersistence: ScriptLibraryPersistence?
    ) -> [DanteScript] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let data = defaults.data(forKey: Key.scriptLibrary),
           let decoded = try? decoder.decode([DanteScript].self, from: data),
           !decoded.isEmpty {
            return ScriptLibraryPersistence.sorted(decoded)
        }

        if let fileLoaded = filePersistence?.load(), !fileLoaded.isEmpty {
            return fileLoaded
        }

        if let existingSingleScript = defaults.string(forKey: Key.script) {
            return [
                DanteScript(
                    title: "My Script",
                    pages: [existingSingleScript],
                    presetID: .shortsReels,
                    targetWPM: ScriptMetrics.defaultWPM
                )
            ]
        }

        return [DanteScript.welcomeScript(forMac: false)]
    }

    func configuration() -> PromptSessionConfiguration {
        PromptSessionConfiguration(
            script: activePages.joined(separator: "\n\n"),
            sessionMode: sessionMode,
            cameraEnabled: cameraEnabled,
            followMode: followMode,
            mirrorEnabled: mirrorEnabled,
            mirrorAxis: mirrorAxis,
            readingPosition: readingPosition,
            scrollSpeed: scrollSpeed,
            fontFamily: fontFamily,
            fontSize: fontSize,
            textColor: textColor,
            cueColor: cueColor,
            cueBrightness: cueBrightness,
            overlayOpacity: overlayOpacity,
            speechLocaleIdentifier: effectiveSpeechLocaleIdentifier,
            targetWPM: activeTargetWPM,
            scriptTitle: activeScript?.displayTitle ?? "Untitled Take"
        )
    }

    private static let sampleScript = DanteScript.welcomeScript(forMac: false).pages[0]
}
