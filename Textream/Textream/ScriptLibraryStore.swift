//
//  ScriptLibraryStore.swift
//  Dante for Creators
//

import Foundation
import Observation

@Observable
@MainActor
final class ScriptLibraryStore {
    static let shared = ScriptLibraryStore()

    private let persistence: ScriptLibraryPersistence
    private let syncCoordinator: ScriptSyncCoordinator
    private var allScripts: [DanteScript] = []
    private var allFolders: [DanteFolder] = []
    private(set) var scripts: [DanteScript] = []
    private(set) var folders: [DanteFolder] = []
    private(set) var syncStatus: ScriptSyncStatus = .idle(lastSynced: nil)
    var selectedScriptID: UUID
    var searchQuery: String = ""
    var selectedFolderFilter: ScriptFolderFilter = .all
    var selectedTagFilter: String? = nil

    /// Notifies `ContentView` if the active script's pages or pageTitles changed via remote CloudKit sync.
    @ObservationIgnored var onActiveScriptUpdatedRemotely: ((DanteScript) -> Void)?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var isSyncing = false
    @ObservationIgnored private var needsFollowUpSync = false

    init(
        persistence: ScriptLibraryPersistence = ScriptLibraryPersistence(),
        syncCoordinator: ScriptSyncCoordinator? = nil
    ) {
        self.persistence = persistence
        let coordinator = syncCoordinator ?? ScriptSyncCoordinator.makeDefault()
        self.syncCoordinator = coordinator

        let loadedFolders = persistence.loadFolders()
        self.allFolders = loadedFolders
        self.folders = loadedFolders.filter { !$0.isDeleted }

        var loaded = persistence.load()
        let activeLoaded = loaded.filter { !$0.isDeleted }
        if activeLoaded.isEmpty {
            let welcome = DanteScript.welcomeScript(forMac: true)
            loaded.append(welcome)
            loaded = ScriptLibraryPersistence.sorted(loaded)
            persistence.save(loaded)
        }
        let visible = loaded.filter { !$0.isDeleted }
        self.allScripts = loaded
        self.scripts = visible
        self.selectedScriptID = visible[0].id
        TextreamService.shared.activeTargetWPM = visible[0].targetWPM
        TextreamService.shared.activeScriptTitle = visible[0].displayTitle

        coordinator.onStatusChange = { [weak self] status in
            self?.syncStatus = status
        }
    }

    var validFolderIDs: Set<UUID> {
        Set(folders.map(\.id))
    }

    var availableTags: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for script in scripts {
            for tag in script.tags {
                let key = tag.lowercased()
                if seen.insert(key).inserted {
                    result.append(tag)
                }
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    var filteredScripts: [DanteScript] {
        ScriptLibraryPersistence.filtered(
            scripts,
            query: searchQuery,
            folderFilter: selectedFolderFilter,
            validFolderIDs: validFolderIDs,
            tag: selectedTagFilter
        )
    }

    var activeScript: DanteScript? {
        scripts.first { $0.id == selectedScriptID }
    }

    func folder(for script: DanteScript) -> DanteFolder? {
        guard let fid = script.folderID else { return nil }
        return folders.first { $0.id == fid }
    }

    func scriptCount(for filter: ScriptFolderFilter) -> Int {
        let validIDs = validFolderIDs
        switch filter {
        case .all:
            return scripts.count
        case .unfiled:
            return scripts.filter { script in
                guard let fid = script.folderID else { return true }
                return !validIDs.contains(fid)
            }.count
        case .folder(let folderID):
            return scripts.filter { $0.folderID == folderID }.count
        }
    }

    // MARK: - Single-Flight CloudKit Sync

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
                enabled: NotchSettings.shared.iCloudSyncEnabled
            )
            let localEditedDuringAwait = applyMergedSnapshot(merged)
            if localEditedDuringAwait && NotchSettings.shared.iCloudSyncEnabled {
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

    /// Re-merges incoming cloud snapshot against current live in-memory `allScripts`/`allFolders`
    /// so user edits made during `await` network I/O are never lost. Returns `true` if live local
    /// edits differed from the incoming snapshot (signaling a follow-up push).
    @discardableResult
    private func applyMergedSnapshot(_ incoming: ScriptLibrarySyncSnapshot) -> Bool {
        let previousActive = activeScript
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
            let welcome = DanteScript.welcomeScript(forMac: true)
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

        if !visibleScripts.contains(where: { $0.id == selectedScriptID }), let first = visibleScripts.first {
            selectedScriptID = first.id
            TextreamService.shared.activeTargetWPM = first.targetWPM
            TextreamService.shared.activeScriptTitle = first.displayTitle
            onActiveScriptUpdatedRemotely?(first)
        } else if let updatedActive = visibleScripts.first(where: { $0.id == selectedScriptID }),
                  let previousActive,
                  (updatedActive.pages != previousActive.pages || updatedActive.pageTitles != previousActive.pageTitles) {
            TextreamService.shared.activeTargetWPM = updatedActive.targetWPM
            TextreamService.shared.activeScriptTitle = updatedActive.displayTitle
            onActiveScriptUpdatedRemotely?(updatedActive)
        }

        persistence.save(allScripts)
        persistence.saveFolders(allFolders)
        return localWonScript || localWonFolder
    }

    // MARK: - Folder CRUD (Non-Destructive Delete)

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
        allFolders = ScriptLibraryPersistence.sortedFolders(allFolders)
        folders = allFolders.filter { !$0.isDeleted }
        persistence.saveFolders(allFolders)
        scheduleSync()
        return folder
    }

    func renameFolder(id: UUID, to newName: String) {
        guard let idx = allFolders.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        allFolders[idx].name = trimmed
        allFolders[idx].updatedAt = Date()
        allFolders = ScriptLibraryPersistence.sortedFolders(allFolders)
        folders = allFolders.filter { !$0.isDeleted }
        persistence.saveFolders(allFolders)
        scheduleSync()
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
        allFolders = ScriptLibraryPersistence.sortedFolders(allFolders)
        folders = allFolders.filter { !$0.isDeleted }
        persistence.saveFolders(allFolders)
        scheduleSync()
    }

    /// Soft-deletes ONLY the `DanteFolder` tombstone. Member scripts are intentionally NOT mutated
    /// or bumped in `updatedAt` so offline script edits on other devices are never clobbered via LWW;
    /// scripts referencing a deleted folder resolve cleanly as Unfiled everywhere.
    func deleteFolder(id: UUID) {
        guard let idx = allFolders.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let now = Date()
        allFolders[idx].deletedAt = now
        allFolders[idx].updatedAt = now
        folders = allFolders.filter { !$0.isDeleted }
        if selectedFolderFilter == .folder(id) {
            selectedFolderFilter = .all
        }
        persistence.saveFolders(allFolders)
        scheduleSync()
    }

    // MARK: - Script CRUD

    @discardableResult
    func createScript(
        title: String = "Untitled Script",
        pages: [String] = [""],
        presetID: CreatorPresetID? = nil,
        folderID: UUID? = nil,
        tags: [String] = [],
        pageTitles: [String] = []
    ) -> DanteScript {
        let preset = presetID.map { CreatorPreset.preset(for: $0) }
        let resolvedFolderID: UUID?
        if let folderID {
            resolvedFolderID = validFolderIDs.contains(folderID) ? folderID : nil
        } else if case .folder(let activeFolderID) = selectedFolderFilter,
                  validFolderIDs.contains(activeFolderID) {
            resolvedFolderID = activeFolderID
        } else {
            resolvedFolderID = nil
        }
        let script = DanteScript(
            title: title,
            pages: pages,
            presetID: presetID,
            targetWPM: preset?.targetWPM ?? ScriptMetrics.defaultWPM,
            folderID: resolvedFolderID,
            tags: tags,
            pageTitles: pageTitles
        )
        allScripts.insert(script, at: 0)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
        selectedScriptID = script.id
        TextreamService.shared.activeTargetWPM = script.targetWPM
        TextreamService.shared.activeScriptTitle = script.displayTitle
        persistence.save(allScripts)
        scheduleSync()
        return script
    }

    func selectScript(_ script: DanteScript) {
        selectedScriptID = script.id
        TextreamService.shared.activeTargetWPM = script.targetWPM
        TextreamService.shared.activeScriptTitle = script.displayTitle
    }

    func updateActivePages(_ pages: [String], pageTitles: [String]? = nil) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        let normalized = pages.isEmpty ? [""] : pages
        let nextTitles = pageTitles ?? allScripts[idx].pageTitles
        guard allScripts[idx].pages != normalized || allScripts[idx].pageTitles != nextTitles else { return }
        allScripts[idx].pages = normalized
        allScripts[idx].pageTitles = nextTitles
        // Lazily clear orphan folderID on a legitimate edit
        if let fid = allScripts[idx].folderID, !validFolderIDs.contains(fid) {
            allScripts[idx].folderID = nil
        }
        allScripts[idx].updatedAt = Date()
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
        persistence.save(allScripts)
        scheduleSync()
    }

    /// Final speech may arrive after navigation; never write it into a different or edited page.
    @discardableResult
    func updateDictatedPage(scriptID: UUID, page: Int, replacing expectedPages: [String], with text: String) -> Bool {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID && !$0.isDeleted }),
              allScripts[idx].pages.indices.contains(page),
              allScripts[idx].pages == expectedPages else { return false }
        guard expectedPages[page] != text else { return true }
        allScripts[idx].pages[page] = text
        allScripts[idx].updatedAt = Date()
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
        persistence.save(allScripts)
        scheduleSync()
        return true
    }

    func updateActiveMetadata(
        title: String? = nil,
        targetWPM: Int? = nil,
        presetID: CreatorPresetID?? = nil,
        folderID: UUID?? = nil,
        tags: [String]? = nil
    ) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        if let title {
            allScripts[idx].title = title
            TextreamService.shared.activeScriptTitle = allScripts[idx].displayTitle
        }
        if let targetWPM {
            let clamped = ScriptMetrics.clampedWPM(targetWPM)
            allScripts[idx].targetWPM = clamped
            TextreamService.shared.activeTargetWPM = clamped
        }
        if let presetID {
            allScripts[idx].presetID = presetID
        }
        if let folderID {
            if let target = folderID, validFolderIDs.contains(target) {
                allScripts[idx].folderID = target
            } else {
                allScripts[idx].folderID = nil
            }
        }
        if let tags {
            allScripts[idx].tags = DanteScript.normalizedTags(tags)
        }
        allScripts[idx].updatedAt = Date()
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
        persistence.save(allScripts)
        scheduleSync()
    }

    func moveScript(id: UUID, toFolderID folderID: UUID?) {
        guard let idx = allScripts.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let validated = folderID.flatMap { validFolderIDs.contains($0) ? $0 : nil }
        guard allScripts[idx].folderID != validated else { return }
        allScripts[idx].folderID = validated
        allScripts[idx].updatedAt = Date()
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
        persistence.save(allScripts)
        scheduleSync()
    }

    func updateTags(id: UUID, tags: [String]) {
        guard let idx = allScripts.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let normalized = DanteScript.normalizedTags(tags)
        guard allScripts[idx].tags != normalized else { return }
        allScripts[idx].tags = normalized
        allScripts[idx].updatedAt = Date()
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
        persistence.save(allScripts)
        scheduleSync()
    }

    func renameScript(id: UUID, to newTitle: String) {
        guard let idx = allScripts.firstIndex(where: { $0.id == id }) else { return }
        allScripts[idx].title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if id == selectedScriptID {
            TextreamService.shared.activeScriptTitle = allScripts[idx].displayTitle
        }
        allScripts[idx].updatedAt = Date()
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
        persistence.save(allScripts)
        scheduleSync()
    }

    func togglePin(id: UUID) {
        guard let idx = allScripts.firstIndex(where: { $0.id == id }) else { return }
        allScripts[idx].isPinned.toggle()
        allScripts[idx].updatedAt = Date()
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
        persistence.save(allScripts)
        scheduleSync()
    }

    @discardableResult
    func duplicateScript(id: UUID) -> DanteScript? {
        guard let existing = scripts.first(where: { $0.id == id }) else { return nil }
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
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        scripts = allScripts.filter { !$0.isDeleted }
        selectedScriptID = copy.id
        persistence.save(allScripts)
        scheduleSync()
        return copy
    }

    func deleteScript(id: UUID) {
        guard scripts.count > 1 else { return }
        guard let idx = allScripts.firstIndex(where: { $0.id == id }) else { return }
        let now = Date()
        allScripts[idx].deletedAt = now
        allScripts[idx].updatedAt = now
        scripts = allScripts.filter { !$0.isDeleted }
        if selectedScriptID == id, let first = scripts.first {
            selectedScriptID = first.id
            TextreamService.shared.activeTargetWPM = first.targetWPM
            TextreamService.shared.activeScriptTitle = first.displayTitle
        }
        persistence.save(allScripts)
        scheduleSync()
    }
}

extension NotchSettings {
    func apply(preset: CreatorPreset) {
        listeningMode = preset.prefersWordTracking ? .wordTracking : .classic
        scrollSpeed = preset.recommendedScrollWordsPerSecond
        fontSizePreset = preset.prefersLargeFont ? .lg : .sm
        readingPosition = preset.prefersNearCamera ? .nearTop : .centered
        showParagraphDividers = preset.prefersParagraphDividers
        hideFromScreenShare = preset.prefersHideFromScreenShare
        keepScreenAwake = preset.prefersKeepScreenAwake
        autoNextPage = preset.prefersAutoNextPage
        showElapsedTime = true
        cueBrightness = preset.prefersBrightCues ? .bright : .medium
        if preset.id == .keynoteLive {
            overlayMode = .pinned
        }
    }
}
