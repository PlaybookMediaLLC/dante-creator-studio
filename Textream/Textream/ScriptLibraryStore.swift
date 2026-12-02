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
    private let notifyService: Bool
    private var allScripts: [DanteScript] = []
    private var allFolders: [DanteFolder] = []
    private(set) var scripts: [DanteScript] = []
    private(set) var folders: [DanteFolder] = []
    @ObservationIgnored private var variantGroupIndex: [UUID: [DanteScript]] = [:]
    private(set) var syncStatus: ScriptSyncStatus = .idle(lastSynced: nil)
    private(set) var lastLANSyncAt: Date?
    private(set) var remoteReloadRevision: Int = 0
    var selectedScriptID: UUID
    var searchQuery: String = ""
    var selectedFolderFilter: ScriptFolderFilter = .all
    var selectedTagFilter: String? = nil

    /// Notifies `ContentView` if the active script's pages or pageTitles changed via remote CloudKit sync.
    @ObservationIgnored var onActiveScriptUpdatedRemotely: ((DanteScript) -> Void)?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var isSyncing = false
    @ObservationIgnored private var needsFollowUpSync = false
    @ObservationIgnored private var lanBroadcastTask: Task<Void, Never>?
    @ObservationIgnored private var lastCloudSyncAttemptAt: Date?

    init(
        persistence: ScriptLibraryPersistence = ScriptLibraryPersistence(),
        syncCoordinator: ScriptSyncCoordinator? = nil,
        notifyService: Bool = true
    ) {
        self.persistence = persistence
        self.notifyService = notifyService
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
        self.variantGroupIndex = ScriptLanguageVariants.buildVariantIndex(from: visible)
        self.selectedScriptID = visible[0].id
        syncActiveScriptToService(visible[0])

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

    private func syncActiveScriptToService(_ script: DanteScript) {
        guard notifyService else { return }
        TextreamService.shared.applyActiveLibraryScript(script)
    }

    private func refreshDerivedVisibleScripts() {
        let visible = allScripts.filter { !$0.isDeleted }
        scripts = visible
        variantGroupIndex = ScriptLanguageVariants.buildVariantIndex(from: visible)
    }

    /// O(1) lookup of ordered active linked language variants for `script` (`#43`).
    func linkedVariants(for script: DanteScript?) -> [DanteScript] {
        ScriptLanguageVariants.linkedVariants(
            for: script,
            in: scripts,
            prebuiltIndex: variantGroupIndex
        )
    }

    /// Single-pass O(N) grouped project-card sections over `matchedScripts` using the cached variant index.
    func groupedSections(
        matchedScripts: [DanteScript],
        fallbackLocale: String = NotchSettings.shared.speechLocale
    ) -> ScriptLibraryGroupedSections {
        ScriptLanguageVariants.groupedSections(
            matchedScripts: matchedScripts,
            allActiveScripts: scripts,
            selectedScriptID: selectedScriptID,
            fallbackLocale: fallbackLocale,
            prebuiltIndex: variantGroupIndex
        )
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

    var allScriptsSnapshot: [DanteScript] {
        allScripts
    }

    func scriptSummaries() -> [StudioRemoteScriptSummary] {
        scripts.map(StudioRemoteScriptSummary.init(script:))
    }

    // MARK: - CloudKit & Real-Time Push Sync

    func startCloudSyncOnLaunch() async {
        guard NotchSettings.shared.iCloudSyncEnabled else { return }
        await syncCoordinator.registerSubscriptionIfNeeded(enabled: true)
        await syncWithCloud()
    }

    func syncIfStale(minInterval: TimeInterval = 30) async {
        guard NotchSettings.shared.iCloudSyncEnabled else { return }
        if let last = lastCloudSyncAttemptAt, Date().timeIntervalSince(last) < minInterval {
            return
        }
        await syncWithCloud()
    }

    func syncWithCloud() async {
        if isSyncing {
            needsFollowUpSync = true
            return
        }
        isSyncing = true
        defer { isSyncing = false }

        repeat {
            needsFollowUpSync = false
            lastCloudSyncAttemptAt = Date()
            let merged = await syncCoordinator.synchronize(
                localScripts: allScripts,
                localFolders: allFolders,
                enabled: NotchSettings.shared.iCloudSyncEnabled
            )
            let scriptsChanged = applyMergedScripts(
                merged.scripts,
                hardDeletedIDs: syncCoordinator.lastHardDeletedIDs,
                enforceLANBounds: false,
                triggerCloudSync: false,
                notifyLANPeers: true
            )
            let localFolderEdited = applyMergedFolders(merged.folders)
            if (localFolderEdited || (scriptsChanged && merged.scripts != allScripts))
                && NotchSettings.shared.iCloudSyncEnabled {
                needsFollowUpSync = true
            }
        } while needsFollowUpSync
    }

    func handleRemoteCloudKitNotification() async {
        guard NotchSettings.shared.iCloudSyncEnabled else { return }
        lastCloudSyncAttemptAt = Date()
        let outcome = await syncCoordinator.pullRemoteChanges(
            snapshotProvider: { [weak self] in self?.allScripts ?? [] },
            enabled: true
        )
        _ = applyMergedScripts(
            outcome.scripts,
            hardDeletedIDs: syncCoordinator.lastHardDeletedIDs,
            enforceLANBounds: false,
            triggerCloudSync: false,
            notifyLANPeers: true
        )
    }

    func handleCloudAccountChanged() async {
        await syncCoordinator.handleAccountChanged()
        await startCloudSyncOnLaunch()
    }

    // MARK: - Local Wi-Fi Bonjour Sync Bridge

    /// Merges incoming scripts from a PIN-authenticated iOS/iPadOS peer over LAN Bonjour
    /// using deterministic LWW + soft-delete tombstones, enforcing post-merge bounds.
    func mergeFromLAN(remoteScripts: [DanteScript]) -> (scripts: [DanteScript], didChange: Bool) {
        let didChange = applyMergedScripts(
            remoteScripts,
            hardDeletedIDs: [],
            enforceLANBounds: true,
            triggerCloudSync: true,
            notifyLANPeers: false
        )
        lastLANSyncAt = Date()
        return (allScripts, didChange)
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
    private func applyMergedFolders(_ incomingFolders: [DanteFolder]) -> Bool {
        let remergedFolders = DanteFolder.merge(local: allFolders, remote: incomingFolders)
        let incomingByID = Dictionary(incomingFolders.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let localWonFolder = remergedFolders.contains { item in
            guard let inc = incomingByID[item.id] else { return true }
            return !inc.isSyncEquivalent(to: item)
        }
        let nextAllFolders = ScriptLibraryPersistence.sortedFolders(remergedFolders)
        let visibleFolders = nextAllFolders.filter { !$0.isDeleted }
        if nextAllFolders != allFolders {
            allFolders = nextAllFolders
            folders = visibleFolders
            if case .folder(let activeFolderID) = selectedFolderFilter,
               !visibleFolders.contains(where: { $0.id == activeFolderID }) {
                selectedFolderFilter = .all
            }
            persistence.saveFolders(allFolders)
        }
        return localWonFolder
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

    private func scheduleLANBroadcast() {
        guard notifyService, TextreamService.shared.directorServer.isRunning else { return }
        lanBroadcastTask?.cancel()
        lanBroadcastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, self != nil else { return }
            TextreamService.shared.directorServer.notifyScriptLibraryChanged(
                lanSyncEnabled: NotchSettings.shared.lanScriptSyncEnabled
            )
        }
    }

    @discardableResult
    private func applyMergedScripts(
        _ incoming: [DanteScript],
        hardDeletedIDs: Set<UUID>,
        enforceLANBounds: Bool,
        triggerCloudSync: Bool,
        notifyLANPeers: Bool
    ) -> Bool {
        // Re-merge against live local scripts so edits typed during async I/O are never lost.
        let previousSelectedID = selectedScriptID
        let previousAll = allScripts
        let previousActive = activeScript
        let incomingByID = Dictionary(uniqueKeysWithValues: incoming.map { ($0.id, $0) })
        let filteredLocal = hardDeletedIDs.isEmpty
            ? allScripts
            : allScripts.filter { script in
                !(hardDeletedIDs.contains(script.id) && incomingByID[script.id] == nil)
            }
        var nextAll = DanteScript.merge(local: filteredLocal, remote: incoming)

        if enforceLANBounds && nextAll.count > StudioBonjour.maxSyncScriptCount {
            let active = nextAll.filter { !$0.isDeleted }
            let tombstones = nextAll.filter(\.isDeleted).sorted { $0.syncTimestamp > $1.syncTimestamp }
            let cappedActive = Array(active.prefix(StudioBonjour.maxSyncScriptCount))
            let remainingBudget = max(0, StudioBonjour.maxSyncScriptCount - cappedActive.count)
            nextAll = ScriptLibraryPersistence.sorted(cappedActive + Array(tombstones.prefix(remainingBudget)))
        }

        var visible = nextAll.filter { !$0.isDeleted }
        if visible.isEmpty {
            let welcome = DanteScript.welcomeScript(forMac: true)
            nextAll.removeAll { $0.id == welcome.id }
            nextAll.append(welcome)
            nextAll = ScriptLibraryPersistence.sorted(nextAll)
            visible = nextAll.filter { !$0.isDeleted }
        }
        guard nextAll != previousAll else { return false }

        allScripts = nextAll
        refreshDerivedVisibleScripts()

        if let active = scripts.first(where: { $0.id == selectedScriptID }) {
            if notifyService,
               TextreamService.shared.currentFileURL == nil,
               !TextreamService.shared.directorIsReading,
               TextreamService.shared.activeScriptID == active.id {
                if !TextreamService.shared.isPrompterActive {
                    syncActiveScriptToService(active)
                } else if previousActive?.localeIdentifier != active.localeIdentifier {
                    // Safe to update stored metadata while prompter is running:
                    // NotchOverlayController snapshots activeSessionSpeechLocaleIdentifier at show().
                    TextreamService.shared.activeScriptLocaleIdentifier = active.localeIdentifier
                }
            }
            if previousActive?.pages != active.pages
                || previousActive?.pageTitles != active.pageTitles
                || previousActive?.title != active.title
                || previousActive?.targetWPM != active.targetWPM {
                remoteReloadRevision &+= 1
                onActiveScriptUpdatedRemotely?(active)
            }
        } else if let fallback = ScriptLanguageVariants.nextSelectionAfterDeleting(
            deletedScript: previousActive,
            remainingVisible: scripts
        ) {
            selectedScriptID = fallback.id
            if notifyService,
               TextreamService.shared.currentFileURL == nil,
               !TextreamService.shared.directorIsReading,
               !TextreamService.shared.isPrompterActive,
               TextreamService.shared.activeScriptID == previousSelectedID {
                syncActiveScriptToService(fallback)
            }
            remoteReloadRevision &+= 1
            onActiveScriptUpdatedRemotely?(fallback)
        }

        persistence.save(allScripts)
        if triggerCloudSync {
            scheduleSync()
        }
        if notifyLANPeers {
            scheduleLANBroadcast()
        }
        return true
    }

    // MARK: - Script CRUD / Local Mutations

    @discardableResult
    func createScript(
        title: String = "Untitled Script",
        pages: [String] = [""],
        presetID: CreatorPresetID? = nil,
        targetWPM: Int? = nil,
        folderID: UUID? = nil,
        tags: [String] = [],
        pageTitles: [String] = []
    ) -> DanteScript {
        let preset = presetID.map { CreatorPreset.preset(for: $0) }
        let resolvedWPM = ScriptMetrics.clampedWPM(targetWPM ?? preset?.targetWPM ?? ScriptMetrics.defaultWPM)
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
            targetWPM: resolvedWPM,
            folderID: resolvedFolderID,
            tags: tags,
            pageTitles: pageTitles
        )
        allScripts.insert(script, at: 0)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        selectedScriptID = script.id
        syncActiveScriptToService(script)
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
        return script
    }

    func selectScript(_ script: DanteScript) {
        selectedScriptID = script.id
        syncActiveScriptToService(script)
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
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
    }

    /// Final speech may arrive after navigation; never write it into a different or edited page.
    @discardableResult
    func updateDictatedPage(scriptID: UUID, page: Int, replacing expectedPages: [String], with text: String) -> Bool {
        guard let idx = allScripts.firstIndex(where: { $0.id == scriptID && !$0.isDeleted }),
              allScripts[idx].pages.indices.contains(page),
              allScripts[idx].pages == expectedPages else { return false }
        guard expectedPages[page] != text else { return true }
        allScripts[idx].pages[page] = text
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
        return true
    }

    func updateActiveMetadata(
        title: String? = nil,
        targetWPM: Int? = nil,
        presetID: CreatorPresetID?? = nil,
        localeIdentifier: String?? = nil,
        folderID: UUID?? = nil,
        tags: [String]? = nil
    ) {
        guard let idx = allScripts.firstIndex(where: { $0.id == selectedScriptID }) else { return }
        var didMutate = false
        if let title {
            if allScripts[idx].title != title {
                allScripts[idx].title = title
                didMutate = true
            }
            if notifyService && TextreamService.shared.activeScriptID == selectedScriptID {
                TextreamService.shared.activeScriptTitle = allScripts[idx].displayTitle
            }
        }
        if let targetWPM {
            let clamped = ScriptMetrics.clampedWPM(targetWPM)
            if allScripts[idx].targetWPM != clamped {
                allScripts[idx].targetWPM = clamped
                didMutate = true
            }
            if notifyService && TextreamService.shared.activeScriptID == selectedScriptID {
                TextreamService.shared.activeTargetWPM = clamped
            }
        }
        if let presetID {
            if allScripts[idx].presetID != presetID {
                allScripts[idx].presetID = presetID
                didMutate = true
            }
        }
        if let localeIdentifier {
            let normalizedLocale: String?
            var localeInputIsValid = true
            if let raw = localeIdentifier {
                if let clean = ScriptLanguageVariants.normalizeLocaleIdentifier(raw) {
                    normalizedLocale = clean
                } else {
                    // Reject invalid non-nil locale strings without wiping an existing valid locale.
                    normalizedLocale = nil
                    localeInputIsValid = false
                }
            } else {
                normalizedLocale = nil
            }
            if localeInputIsValid {
                let collidesWithSibling: Bool = {
                    guard let normalizedLocale,
                          let key = ScriptLanguageVariants.canonicalDeduplicationKey(for: normalizedLocale),
                          let groupID = ScriptLanguageVariants.validatedGroupID(allScripts[idx].linkedVariantGroupID) else {
                        return false
                    }
                    return allScripts.contains {
                        $0.id != selectedScriptID
                            && !$0.isDeleted
                            && ScriptLanguageVariants.validatedGroupID($0.linkedVariantGroupID) == groupID
                            && ScriptLanguageVariants.canonicalDeduplicationKey(for: $0.localeIdentifier) == key
                    }
                }()
                if !collidesWithSibling && allScripts[idx].localeIdentifier != normalizedLocale {
                    allScripts[idx].localeIdentifier = normalizedLocale
                    didMutate = true
                    if notifyService && TextreamService.shared.activeScriptID == selectedScriptID {
                        TextreamService.shared.activeScriptLocaleIdentifier = normalizedLocale
                    }
                }
            }
        }
        if let folderID {
            let resolvedFolder: UUID?
            if let target = folderID, validFolderIDs.contains(target) {
                resolvedFolder = target
            } else {
                resolvedFolder = nil
            }
            if allScripts[idx].folderID != resolvedFolder {
                allScripts[idx].folderID = resolvedFolder
                didMutate = true
            }
        }
        if let tags {
            let normalizedTags = DanteScript.normalizedTags(tags)
            if allScripts[idx].tags != normalizedTags {
                allScripts[idx].tags = normalizedTags
                didMutate = true
            }
        }
        guard didMutate else { return }
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
    }

    // MARK: - Linked Multi-Language Variants (#43)

    /// Creates (or selects an existing deduplicated) linked language variant on `sourceID`
    /// without altering the user's global `NotchSettings.shared.speechLocale`.
    @discardableResult
    func createLanguageVariant(
        from sourceID: UUID,
        localeIdentifier: String,
        fallbackSourceLocale: String = NotchSettings.shared.speechLocale
    ) -> ScriptVariantCreateOutcome {
        let outcome = ScriptLanguageVariants.createVariant(
            in: &allScripts,
            sourceID: sourceID,
            localeIdentifier: localeIdentifier,
            fallbackSourceLocale: fallbackSourceLocale,
            validFolderIDs: validFolderIDs
        )
        switch outcome {
        case .created(let variant, _):
            refreshDerivedVisibleScripts()
            selectedScriptID = variant.id
            syncActiveScriptToService(variant)
            persistence.save(allScripts)
            scheduleSync()
            scheduleLANBroadcast()
        case .existing(let existing):
            selectedScriptID = existing.id
            syncActiveScriptToService(existing)
        case .groupLimitReached, .invalidLocale, .sourceNotFound:
            break
        }
        return outcome
    }

    /// Updates a script's per-script locale override with BCP-47 normalization and sibling uniqueness.
    @discardableResult
    func setLocaleIdentifier(_ localeIdentifier: String?, for id: UUID) -> ScriptLocaleUpdateOutcome {
        let outcome = ScriptLanguageVariants.setLocale(localeIdentifier, for: id, in: &allScripts)
        if case .updated(let updated) = outcome {
            refreshDerivedVisibleScripts()
            if notifyService && id == selectedScriptID && TextreamService.shared.activeScriptID == id {
                TextreamService.shared.activeScriptLocaleIdentifier = updated.localeIdentifier
            }
            persistence.save(allScripts)
            scheduleSync()
            scheduleLANBroadcast()
        }
        return outcome
    }

    /// Detaches a script from its `linkedVariantGroupID` without mutating siblings.
    @discardableResult
    func unlinkLanguageVariant(id: UUID) -> Bool {
        guard ScriptLanguageVariants.unlinkVariant(id: id, in: &allScripts) else { return false }
        refreshDerivedVisibleScripts()
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
        return true
    }

    func togglePinForGroup(representativeID: UUID, targetPinned: Bool) {
        guard ScriptLanguageVariants.setPinnedForGroup(
            representativeID: representativeID,
            isPinned: targetPinned,
            in: &allScripts
        ) else { return }
        refreshDerivedVisibleScripts()
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
    }

    func moveGroupToFolder(representativeID: UUID, toFolderID folderID: UUID?) {
        guard ScriptLanguageVariants.moveGroupToFolder(
            representativeID: representativeID,
            folderID: folderID,
            validFolderIDs: validFolderIDs,
            in: &allScripts
        ) else { return }
        refreshDerivedVisibleScripts()
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
    }

    func moveScript(id: UUID, toFolderID folderID: UUID?) {
        guard let idx = allScripts.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let validated = folderID.flatMap { validFolderIDs.contains($0) ? $0 : nil }
        guard allScripts[idx].folderID != validated else { return }
        allScripts[idx].folderID = validated
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
    }

    func updateTags(id: UUID, tags: [String]) {
        guard let idx = allScripts.firstIndex(where: { $0.id == id && !$0.isDeleted }) else { return }
        let normalized = DanteScript.normalizedTags(tags)
        guard allScripts[idx].tags != normalized else { return }
        allScripts[idx].tags = normalized
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
    }

    func renameScript(id: UUID, to newTitle: String) {
        guard let idx = allScripts.firstIndex(where: { $0.id == id }) else { return }
        allScripts[idx].title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if notifyService, id == selectedScriptID, TextreamService.shared.activeScriptID == id {
            TextreamService.shared.activeScriptTitle = allScripts[idx].displayTitle
        }
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
    }

    func togglePin(id: UUID) {
        guard let idx = allScripts.firstIndex(where: { $0.id == id }) else { return }
        allScripts[idx].isPinned.toggle()
        allScripts[idx].updatedAt = DanteScript.nextMonotonicTimestamp(after: allScripts[idx].syncTimestamp)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
    }

    @discardableResult
    func duplicateScript(id: UUID) -> DanteScript? {
        guard let existing = scripts.first(where: { $0.id == id }) else { return nil }
        let copy = ScriptLanguageVariants.makeDuplicate(of: existing, validFolderIDs: validFolderIDs)
        allScripts.insert(copy, at: 0)
        allScripts = ScriptLibraryPersistence.sorted(allScripts)
        refreshDerivedVisibleScripts()
        selectedScriptID = copy.id
        syncActiveScriptToService(copy)
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
        return copy
    }

    func deleteScript(id: UUID) {
        guard scripts.count > 1 else { return }
        guard let idx = allScripts.firstIndex(where: { $0.id == id }) else { return }
        let deletedSnapshot = allScripts[idx]
        let now = DanteScript.nextMonotonicTimestamp(after: deletedSnapshot.syncTimestamp)
        allScripts[idx].deletedAt = now
        allScripts[idx].updatedAt = now
        refreshDerivedVisibleScripts()
        if selectedScriptID == id,
           let next = ScriptLanguageVariants.nextSelectionAfterDeleting(
            deletedScript: deletedSnapshot,
            remainingVisible: scripts
           ) {
            selectedScriptID = next.id
            syncActiveScriptToService(next)
        }
        persistence.save(allScripts)
        scheduleSync()
        scheduleLANBroadcast()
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
