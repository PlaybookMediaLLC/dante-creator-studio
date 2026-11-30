import Foundation
import Observation
import Speech

@Observable
@MainActor
final class AppModel {
    private enum Key {
        static let script = "ios.script"
        static let scriptLibrary = "ios.scriptLibrary"
        static let folderLibrary = "ios.folderLibrary"
        static let selectedScriptID = "ios.selectedScriptID"
        static let selectedPageIndex = "ios.selectedPageIndex"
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
        static let readingMarginPercent = "ios.readingMarginPercent"
        static let lineSpacingMultiplier = "ios.lineSpacingMultiplier"
        static let eyeLineIndicatorStyle = "ios.eyeLineIndicatorStyle"
        static let emphasisColorPreset = "ios.emphasisColorPreset"
        static let splitMarkdownOnHeadings = "ios.splitMarkdownOnHeadings"
        static let markdownHeadingSplitLevel = "ios.markdownHeadingSplitLevel"
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let filePersistence: ScriptLibraryPersistence?
    @ObservationIgnored private let syncCoordinator: ScriptSyncCoordinator
    @ObservationIgnored private var allScripts: [DanteScript]
    @ObservationIgnored private var allFolders: [DanteFolder]
    @ObservationIgnored private var isSynchronizingLibrary = false
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var isSyncing = false
    @ObservationIgnored private var needsFollowUpSync = false

    private(set) var scripts: [DanteScript]
    private(set) var folders: [DanteFolder]
    private(set) var syncStatus: ScriptSyncStatus = .idle(lastSynced: nil)
    var selectedScriptID: UUID
    private(set) var selectedPageIndex: Int = 0
    var selectedFolderFilter: ScriptFolderFilter = .all
    var selectedTagFilter: String? = nil

    var script: String {
        didSet {
            if filePersistence == nil {
                defaults.set(script, forKey: Key.script)
            }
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
    var readingMarginPercent: Double {
        didSet {
            let clamped = ReadingErgonomicsBounds.clampMargin(readingMarginPercent)
            if clamped != readingMarginPercent {
                readingMarginPercent = clamped
                return
            }
            defaults.set(clamped, forKey: Key.readingMarginPercent)
        }
    }
    var lineSpacingMultiplier: Double {
        didSet {
            let clamped = ReadingErgonomicsBounds.clampLineSpacing(lineSpacingMultiplier)
            if clamped != lineSpacingMultiplier {
                lineSpacingMultiplier = clamped
                return
            }
            defaults.set(clamped, forKey: Key.lineSpacingMultiplier)
        }
    }
    var eyeLineIndicatorStyle: EyeLineIndicatorStyle {
        didSet { defaults.set(eyeLineIndicatorStyle.rawValue, forKey: Key.eyeLineIndicatorStyle) }
    }
    var emphasisColorPreset: EmphasisColorPreset {
        didSet { defaults.set(emphasisColorPreset.rawValue, forKey: Key.emphasisColorPreset) }
    }
    var splitMarkdownOnHeadings: Bool {
        didSet { defaults.set(splitMarkdownOnHeadings, forKey: Key.splitMarkdownOnHeadings) }
    }
    var markdownHeadingSplitLevel: MarkdownHeadingSplitLevel {
        didSet { defaults.set(markdownHeadingSplitLevel.rawValue, forKey: Key.markdownHeadingSplitLevel) }
    }

    var isShowingSession = false
    var isShowingSettings = false
    var isShowingLibrary = false
    var isShowingOnboarding = false
    var isShowingQuickComposer = false
    var isShowingStudioRemote = false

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

        let loadedFolders = Self.loadInitialFolders(
            defaults: defaults,
            filePersistence: resolvedPersistence
        )
        self.allFolders = loadedFolders
        self.folders = loadedFolders.filter { !$0.isDeleted }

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

        let savedPageIdx = defaults.integer(forKey: Key.selectedPageIndex)
        let clampedPageIdx = max(0, min(savedPageIdx, max(0, initialSelected.pages.count - 1)))
        self.selectedPageIndex = clampedPageIdx

        if resolvedPersistence == nil,
           let explicitSavedScript = defaults.string(forKey: Key.script),
           initialSelected.pages.count <= 1 {
            script = explicitSavedScript
        } else {
            script = initialSelected.pages[clampedPageIdx]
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

        if defaults.object(forKey: Key.readingMarginPercent) != nil {
            readingMarginPercent = ReadingErgonomicsBounds.clampMargin(defaults.double(forKey: Key.readingMarginPercent))
        } else {
            readingMarginPercent = ReadingErgonomicsBounds.defaultMargin
        }
        if defaults.object(forKey: Key.lineSpacingMultiplier) != nil {
            lineSpacingMultiplier = ReadingErgonomicsBounds.clampLineSpacing(defaults.double(forKey: Key.lineSpacingMultiplier))
        } else {
            lineSpacingMultiplier = ReadingErgonomicsBounds.defaultLineSpacing
        }
        eyeLineIndicatorStyle = EyeLineIndicatorStyle(
            rawValue: defaults.string(forKey: Key.eyeLineIndicatorStyle) ?? ""
        ) ?? .off
        emphasisColorPreset = EmphasisColorPreset(
            rawValue: defaults.string(forKey: Key.emphasisColorPreset) ?? ""
        ) ?? .auto
        splitMarkdownOnHeadings = defaults.object(forKey: Key.splitMarkdownOnHeadings) as? Bool ?? true
        markdownHeadingSplitLevel = MarkdownHeadingSplitLevel(
            rawValue: defaults.string(forKey: Key.markdownHeadingSplitLevel) ?? ""
        ) ?? .h1Only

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
        if let active = activeScript {
            return active.pages.contains { !PromptScript($0).text.isEmpty }
        }
        return !normalizedScript.text.isEmpty
    }

    var activeScript: DanteScript? {
        scripts.first { $0.id == selectedScriptID }
    }

    var activePages: [String] {
        activeScript?.pages ?? [script]
    }

    var activePageTitles: [String] {
        activeScript?.pageTitles ?? []
    }

    func titleForActivePage(at index: Int) -> String? {
        guard index >= 0, index < activePageTitles.count else { return nil }
        let trimmed = activePageTitles[index].trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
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

    var defaultImportOptions: ScriptImportOptions {
        ScriptImportOptions(
            splitMarkdownHeadings: splitMarkdownOnHeadings,
            headingSplitLevel: markdownHeadingSplitLevel,
            preserveBoldEmphasis: true
        )
    }

    var validFolderIDs: Set<UUID> {
        Set(folders.map(\.id))
    }

    var availableTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in scripts {
            for tag in item.tags {
                let key = tag.lowercased()
                if seen.insert(key).inserted {
                    result.append(tag)
                }
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    func folder(for item: DanteScript) -> DanteFolder? {
        guard let fid = item.folderID else { return nil }
        return folders.first { $0.id == fid }
    }

    func scriptCount(for filter: ScriptFolderFilter) -> Int {
        let validIDs = validFolderIDs
        switch filter {
        case .all:
            return scripts.count
        case .unfiled:
            return scripts.filter { item in
                guard let fid = item.folderID else { return true }
                return !validIDs.contains(fid)
            }.count
        case .folder(let folderID):
            return scripts.filter { $0.folderID == folderID }.count
        }
    }

    func filteredScripts(query: String = "") -> [DanteScript] {
        ScriptLibraryPersistence.filtered(
            scripts,
            query: query,
            folderFilter: selectedFolderFilter,
            validFolderIDs: validFolderIDs,
            tag: selectedTagFilter
        )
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

    // MARK: - Single-Flight iCloud Sync

    func syncWithCloud() async {
        if isSyncing {
            needsFollowUpSync = true
            return
        }
        isSyncing = true
        defer { isSyncing = false }

        repeat {
            needsFollowUpSync = false
            let snapshotBeforeAwait = ScriptLibrarySyncSnapshot(
                scripts: allScripts,
                folders: allFolders
            )
            let merged = await syncCoordinator.synchronize(
                localScripts: snapshotBeforeAwait.scripts,
                localFolders: snapshotBeforeAwait.folders,
                enabled: iCloudSyncEnabled
            )
            let localEditedDuringAwait = applyMergedSnapshot(merged)
            if localEditedDuringAwait && iCloudSyncEnabled {
                needsFollowUpSync = true
            }
        } while needsFollowUpSync
    }

    private func scheduleSync() {
        syncTask?.cancel()
        syncTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self else { return }
            await self.syncWithCloud()
        }
    }

    @discardableResult
    private func applyMergedSnapshot(_ incoming: ScriptLibrarySyncSnapshot) -> Bool {
        let remergedScripts = DanteScript.merge(local: allScripts, remote: incoming.scripts)
        let remergedFolders = DanteFolder.merge(local: allFolders, remote: incoming.folders)

        let incomingScriptsByID = Dictionary(incoming.scripts.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let incomingFoldersByID = Dictionary(incoming.folders.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let localWonScript = remergedScripts.contains { item in
            guard let inc = incomingScriptsByID[item.id] else { return true }
            return !inc.isSyncEquivalent(to: item)
        }
        let localWonFolder = remergedFolders.contains { item in
            guard let inc = incomingFoldersByID[item.id] else { return true }
            return !inc.isSyncEquivalent(to: item)
        }

        var nextAllScripts = ScriptLibraryPersistence.sorted(remergedScripts)
        var visibleScripts = nextAllScripts.filter { !$0.isDeleted }
        if visibleScripts.isEmpty {
            let welcome = DanteScript.welcomeScript(forMac: false)
            nextAllScripts.append(welcome)
            nextAllScripts = ScriptLibraryPersistence.sorted(nextAllScripts)
            visibleScripts = nextAllScripts.filter { !$0.isDeleted }
        }

        let nextAllFolders = ScriptLibraryPersistence.sortedFolders(remergedFolders)
        let visibleFolders = nextAllFolders.filter { !$0.isDeleted }

        allScripts = nextAllScripts
        scripts = visibleScripts
        allFolders = nextAllFolders
        folders = visibleFolders

        if case .folder(let activeFolderID) = selectedFolderFilter,
           !visibleFolders.contains(where: { $0.id == activeFolderID }) {
            selectedFolderFilter = .all
        }

        if let active = visibleScripts.first(where: { $0.id == selectedScriptID }) {
            let clamped = max(0, min(selectedPageIndex, max(0, active.pages.count - 1)))
            selectedPageIndex = clamped
            defaults.set(clamped, forKey: Key.selectedPageIndex)
            isSynchronizingLibrary = true
            script = active.pages[clamped]
            isSynchronizingLibrary = false
        } else if let first = visibleScripts.first {
            selectScript(first)
        }

        persistLibrary(triggerSync: false)
        return localWonScript || localWonFolder
    }

    private func refreshVisibleScripts() {
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
    }

    private func refreshVisibleFolders() {
        allFolders = ScriptLibraryPersistence.sortedFolders(allFolders)
        folders = allFolders.filter { !$0.isDeleted }
    }

    // MARK: - Folders (Non-Destructive Delete)

    @discardableResult
    func createFolder(
        name: String,
        colorToken: FolderColorToken = .blue,
        iconName: String = DanteFolder.defaultIconName
    ) -> DanteFolder {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextOrder = (folders.map(\.sortOrder).max() ?? -1) + 1
        let folder = DanteFolder(
            name: trimmed.isEmpty ? "New Project" : trimmed,
            colorToken: colorToken,
            iconName: iconName,
            sortOrder: nextOrder
        )
        allFolders.append(folder)
        refreshVisibleFolders()
        persistLibrary()
        return folder
    }

    func renameFolder(id: UUID, to newName: String) {
        guard let idx = allFolders.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        allFolders[idx].name = trimmed
        allFolders[idx].updatedAt = Date()
        refreshVisibleFolders()
        persistLibrary()
    }

    func updateFolder(
        id: UUID,
        name: String? = nil,
        colorToken: FolderColorToken? = nil,
        iconName: String? = nil
    ) {
        guard let idx = allFolders.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { allFolders[idx].name = trimmed }
        }
        if let colorToken {
            allFolders[idx].colorToken = colorToken
        }
        if let iconName, !iconName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            allFolders[idx].iconName = iconName
        }
        allFolders[idx].updatedAt = Date()
        refreshVisibleFolders()
        persistLibrary()
    }

    /// Soft-deletes ONLY the `DanteFolder` tombstone; member scripts stay untouched and appear as Unfiled.
    func deleteFolder(id: UUID) {
        guard let idx = allFolders.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let now = Date()
        allFolders[idx].deletedAt = now
        allFolders[idx].updatedAt = now
        folders = allFolders.filter { !$0.isDeleted }
        if selectedFolderFilter == .folder(id) {
            selectedFolderFilter = .all
        }
        persistLibrary()
    }

    // MARK: - Creator Script Library & Multi-Page Management

    @discardableResult
    func createNewScript(
        title: String = "Untitled Script",
        text: String = "",
        pages: [String]? = nil,
        presetID: CreatorPresetID? = nil,
        folderID: UUID? = nil,
        tags: [String] = [],
        pageTitles: [String] = []
    ) -> DanteScript {
        let resolvedPages = (pages?.isEmpty == false) ? pages! : [text]
        let resolvedFolderID: UUID?
        if let folderID {
            resolvedFolderID = validFolderIDs.contains(folderID) ? folderID : nil
        } else if case .folder(let activeFolderID) = selectedFolderFilter,
                  validFolderIDs.contains(activeFolderID) {
            resolvedFolderID = activeFolderID
        } else {
            resolvedFolderID = nil
        }
        let resolvedPresetID = presetID ?? activePreset?.id
        let resolvedPreset = resolvedPresetID.map { CreatorPreset.preset(for: $0) }
        let newEntry = DanteScript(
            title: title,
            pages: resolvedPages,
            presetID: resolvedPresetID,
            targetWPM: resolvedPreset?.targetWPM ?? activeTargetWPM,
            folderID: resolvedFolderID,
            tags: tags,
            pageTitles: pageTitles
        )
        allScripts.insert(newEntry, at: 0)
        refreshVisibleScripts()
        selectScript(newEntry)
        persistLibrary()
        return newEntry
    }

    @discardableResult
    func createScriptFromTemplate(_ preset: CreatorPreset) -> DanteScript {
        let combinedText = preset.starterPages.joined(separator: "\n\n")
        let newEntry = DanteScript(
            title: "\(preset.name) Script",
            pages: [combinedText],
            presetID: preset.id,
            targetWPM: preset.targetWPM,
            folderID: activeFolderFilterID
        )
        allScripts.insert(newEntry, at: 0)
        refreshVisibleScripts()
        selectScript(newEntry)
        apply(preset: preset)
        return newEntry
    }

    private var activeFolderFilterID: UUID? {
        if case .folder(let id) = selectedFolderFilter, validFolderIDs.contains(id) {
            return id
        }
        return nil
    }

    func selectScript(_ entry: DanteScript) {
        let isDifferentScript = selectedScriptID != entry.id
        selectedScriptID = entry.id
        defaults.set(entry.id.uuidString, forKey: Key.selectedScriptID)
        if isDifferentScript {
            selectedPageIndex = 0
        } else {
            selectedPageIndex = max(0, min(selectedPageIndex, max(0, entry.pages.count - 1)))
        }
        defaults.set(selectedPageIndex, forKey: Key.selectedPageIndex)
        isSynchronizingLibrary = true
        script = entry.pages[selectedPageIndex]
        isSynchronizingLibrary = false
    }

    func selectPage(at index: Int) {
        guard let active = activeScript else { return }
        let clamped = max(0, min(index, max(0, active.pages.count - 1)))
        selectedPageIndex = clamped
        defaults.set(clamped, forKey: Key.selectedPageIndex)
        isSynchronizingLibrary = true
        script = active.pages[clamped]
        isSynchronizingLibrary = false
    }

    func addPage() {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        allScripts[idx].pages.append("")
        if !allScripts[idx].pageTitles.isEmpty {
            while allScripts[idx].pageTitles.count < allScripts[idx].pages.count {
                allScripts[idx].pageTitles.append("")
            }
        }
        allScripts[idx].updatedAt = Date()
        let newIndex = allScripts[idx].pages.count - 1
        refreshVisibleScripts()
        selectedPageIndex = newIndex
        defaults.set(newIndex, forKey: Key.selectedPageIndex)
        isSynchronizingLibrary = true
        script = ""
        isSynchronizingLibrary = false
        persistLibrary()
    }

    func removePage(at index: Int) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }),
              allScripts[idx].pages.count > 1,
              allScripts[idx].pages.indices.contains(index) else { return }
        allScripts[idx].pages.remove(at: index)
        if index < allScripts[idx].pageTitles.count {
            allScripts[idx].pageTitles.remove(at: index)
        }
        allScripts[idx].updatedAt = Date()
        let nextIndex = max(0, min(selectedPageIndex, allScripts[idx].pages.count - 1))
        let nextText = allScripts[idx].pages[nextIndex]
        refreshVisibleScripts()
        selectedPageIndex = nextIndex
        defaults.set(nextIndex, forKey: Key.selectedPageIndex)
        isSynchronizingLibrary = true
        script = nextText
        isSynchronizingLibrary = false
        persistLibrary()
    }

    func moveScript(scriptID: UUID, toFolderID folderID: UUID?) {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID && !$0.isDeleted }) else { return }
        let validated = folderID.flatMap { validFolderIDs.contains($0) ? $0 : nil }
        guard allScripts[idx].folderID != validated else { return }
        allScripts[idx].folderID = validated
        allScripts[idx].updatedAt = Date()
        refreshVisibleScripts()
        persistLibrary()
    }

    func updateTags(scriptID: UUID, tags: [String]) {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID && !$0.isDeleted }) else { return }
        let normalized = DanteScript.normalizedTags(tags)
        guard allScripts[idx].tags != normalized else { return }
        allScripts[idx].tags = normalized
        allScripts[idx].updatedAt = Date()
        refreshVisibleScripts()
        persistLibrary()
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
        let validFolder = existing.folderID.flatMap { validFolderIDs.contains($0) ? $0 : nil }
        let copy = DanteScript(
            title: "\(existing.displayTitle) Copy",
            pages: existing.pages,
            presetID: existing.presetID,
            targetWPM: existing.targetWPM,
            isPinned: false,
            folderID: validFolder,
            tags: existing.tags,
            pageTitles: existing.pageTitles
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

    /// Imports `.md`, `.docx`, `.rtf`, `.txt`, `.pptx`, or `.key` off the main actor and stores
    /// the resulting multi-page script (with chapter/slide titles) into the library.
    @discardableResult
    func importDocument(
        from url: URL,
        options: ScriptImportOptions? = nil,
        folderID: UUID? = nil
    ) async throws -> DanteScript {
        let resolvedOptions = options ?? defaultImportOptions
        let document = try await Task.detached(priority: .userInitiated) {
            try await ScriptImporter.importDocument(from: url, options: resolvedOptions)
        }.value
        return createNewScript(
            title: document.title,
            pages: document.pages,
            presetID: document.suggestedPresetID ?? activePreset?.id,
            folderID: folderID,
            pageTitles: document.pageTitles
        )
    }

    private func syncScriptTextToActiveLibraryEntry(_ newText: String) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        if allScripts[idx].pages.isEmpty {
            allScripts[idx].pages = [""]
        }
        let clampedPage = max(0, min(selectedPageIndex, allScripts[idx].pages.count - 1))
        guard allScripts[idx].pages[clampedPage] != newText else { return }
        allScripts[idx].pages[clampedPage] = newText
        if let fid = allScripts[idx].folderID, !validFolderIDs.contains(fid) {
            allScripts[idx].folderID = nil
        }
        allScripts[idx].updatedAt = Date()
        refreshVisibleScripts()
        persistLibrary()
    }

    private func persistLibrary(triggerSync: Bool = true) {
        defaults.set(selectedScriptID.uuidString, forKey: Key.selectedScriptID)
        defaults.set(selectedPageIndex, forKey: Key.selectedPageIndex)

        if let filePersistence {
            filePersistence.save(allScripts)
            filePersistence.saveFolders(allFolders)
        } else {
            if let encoded = try? ScriptLibraryJSONCodec.encode(allScripts) {
                defaults.set(encoded, forKey: Key.scriptLibrary)
            }
            if let encodedFolders = try? ScriptLibraryJSONCodec.encode(allFolders) {
                defaults.set(encodedFolders, forKey: Key.folderLibrary)
            }
        }

        if triggerSync {
            scheduleSync()
        }
    }

    private static func loadInitialScripts(
        defaults: UserDefaults,
        filePersistence: ScriptLibraryPersistence?
    ) -> [DanteScript] {
        if let filePersistence {
            let fileLoaded = filePersistence.load()
            if !fileLoaded.isEmpty {
                return fileLoaded
            }
            // One-time migration from legacy UserDefaults blobs to Application Support JSON
            if let data = defaults.data(forKey: Key.scriptLibrary) {
                let migrated = ScriptLibraryJSONCodec.decodeArrayLossy(DanteScript.self, from: data)
                if !migrated.isEmpty {
                    let sorted = ScriptLibraryPersistence.sorted(migrated)
                    if filePersistence.save(sorted) {
                        defaults.removeObject(forKey: Key.scriptLibrary)
                        defaults.removeObject(forKey: Key.script)
                    }
                    return sorted
                }
            }
            if let existingSingleScript = defaults.string(forKey: Key.script) {
                let migrated = [
                    DanteScript(
                        title: "My Script",
                        pages: [existingSingleScript],
                        presetID: .shortsReels,
                        targetWPM: ScriptMetrics.defaultWPM
                    )
                ]
                if filePersistence.save(migrated) {
                    defaults.removeObject(forKey: Key.script)
                }
                return migrated
            }
            return [DanteScript.welcomeScript(forMac: false)]
        }

        if let data = defaults.data(forKey: Key.scriptLibrary) {
            let decoded = ScriptLibraryJSONCodec.decodeArrayLossy(DanteScript.self, from: data)
            if !decoded.isEmpty {
                return ScriptLibraryPersistence.sorted(decoded)
            }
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

    private static func loadInitialFolders(
        defaults: UserDefaults,
        filePersistence: ScriptLibraryPersistence?
    ) -> [DanteFolder] {
        if let filePersistence {
            return filePersistence.loadFolders()
        }
        if let data = defaults.data(forKey: Key.folderLibrary) {
            let decoded = ScriptLibraryJSONCodec.decodeArrayLossy(DanteFolder.self, from: data)
            return ScriptLibraryPersistence.sortedFolders(decoded)
        }
        return []
    }

    func configuration() -> PromptSessionConfiguration {
        let pages = activePages
        let clampedPage = max(0, min(selectedPageIndex, max(0, pages.count - 1)))
        return PromptSessionConfiguration(
            script: pages[clampedPage],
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
            speechLocaleIdentifier: speechLocaleIdentifier,
            targetWPM: activeTargetWPM,
            scriptTitle: activeScript?.displayTitle ?? "Untitled Take",
            pages: pages,
            pageTitles: activePageTitles,
            initialPageIndex: clampedPage,
            readingMarginPercent: readingMarginPercent,
            lineSpacingMultiplier: lineSpacingMultiplier,
            eyeLineIndicatorStyle: eyeLineIndicatorStyle,
            emphasisColorPreset: emphasisColorPreset
        )
    }

    private static let sampleScript = DanteScript.welcomeScript(forMac: false).pages[0]
}
