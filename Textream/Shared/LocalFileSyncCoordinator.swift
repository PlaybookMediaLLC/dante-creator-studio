//
//  LocalFileSyncCoordinator.swift
//  Dante for Creators
//
//  Single-active-watcher DispatchSourceFileSystemObject watcher + 3-way hash
//  bidirectional local file sync coordinator for Issue #42.
//
//  Architecture invariants:
//  - Zero `@unchecked Sendable`, zero `try!`, zero `fatalError`, zero `DispatchQueue.main.sync`.
//  - All blocking `NSFileCoordinator`, POSIX I/O, bookmark resolution, SHA-256 hashing,
//    and `linked-files.json` saves run off `@MainActor` on a dedicated `DispatchQueue`.
//  - Per-script `@Observable LinkedScriptFileViewState` boxes prevent status ticks from
//    invalidating `ContentView.body` or `HighlightingTextEditor`.
//  - Remote CloudKit / LAN merges NEVER trigger automatic disk write-back.
//

import Foundation
import Observation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Watcher Protocol & Actor Handle

nonisolated enum LocalFileWatchEvent: Equatable, Sendable {
    case contentChanged
    case inodeReplacedOrRemoved
}

nonisolated protocol LocalFileWatchHandling: AnyObject, Sendable {
    func stop() async
}

nonisolated struct LocalFileSyncTiming: Equatable, Sendable {
    let watchDebounce: Duration
    let watchMaxWait: Duration
    let writeBackDebounce: Duration
    let pathRetryDelaysMs: [UInt64]

    nonisolated static let production = LocalFileSyncTiming(
        watchDebounce: .milliseconds(150),
        watchMaxWait: .milliseconds(450),
        writeBackDebounce: .milliseconds(600),
        pathRetryDelaysMs: [25, 75, 150]
    )

    nonisolated init(
        watchDebounce: Duration = .milliseconds(150),
        watchMaxWait: Duration = .milliseconds(450),
        writeBackDebounce: Duration = .milliseconds(600),
        pathRetryDelaysMs: [UInt64] = [25, 75, 150]
    ) {
        self.watchDebounce = watchDebounce
        self.watchMaxWait = watchMaxWait
        self.writeBackDebounce = writeBackDebounce
        self.pathRetryDelaysMs = pathRetryDelaysMs
    }
}

/// Actor-isolated `DispatchSourceFileSystemObject` wrapper with single-owner fd
/// lifecycle (`O_EVTONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW` + `fstat(S_IFREG)`),
/// guaranteed `close(fd)` solely inside `setCancelHandler`, balanced security-scoped
/// resource lease, and trailing debounce + max-wait coalescing.
nonisolated actor LocalFileWatchHandle: LocalFileWatchHandling {
    private static let watcherQueue = DispatchQueue(
        label: "com.playbookmedia.dante.localfilesync.watcher",
        qos: .utility
    )

    private var source: DispatchSourceFileSystemObject?
    private var scopedURL: URL?
    private var didStartScopedAccess = false
    private var isStopped = false
    private var debounceTask: Task<Void, Never>?
    private var firstPendingEventAt: ContinuousClock.Instant?
    private var pendingInodeReplaced = false
    private var debounceDuration: Duration = .milliseconds(150)
    private var maxWaitDuration: Duration = .milliseconds(450)
    private var eventCallback: (@Sendable (LocalFileWatchEvent) -> Void)?

    init() {}

    func start(
        url: URL,
        debounce: Duration,
        maxWait: Duration,
        onEvent: @escaping @Sendable (LocalFileWatchEvent) -> Void
    ) -> Bool {
        guard !isStopped else { return false }
        self.debounceDuration = debounce
        self.maxWaitDuration = maxWait
        self.eventCallback = onEvent

        let startedScope = url.startAccessingSecurityScopedResource()
        let fd = url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.open(cPath, O_EVTONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        }
        guard fd >= 0 else {
            if startedScope { url.stopAccessingSecurityScopedResource() }
            return false
        }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            if startedScope { url.stopAccessingSecurityScopedResource() }
            return false
        }

        let mask: DispatchSource.FileSystemEvent = [.write, .extend, .rename, .delete, .revoke]
        let dispatchSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: mask,
            queue: Self.watcherQueue
        )

        // Single-owner fd close: once registered on dispatchSource, NEVER close(fd) elsewhere.
        dispatchSource.setCancelHandler {
            Darwin.close(fd)
        }

        dispatchSource.setEventHandler { [weak self] in
            let flags = dispatchSource.data
            let isInodeChange = flags.contains(.rename) || flags.contains(.delete) || flags.contains(.revoke)
            let event: LocalFileWatchEvent = isInodeChange ? .inodeReplacedOrRemoved : .contentChanged
            guard let self else { return }
            Task {
                await self.enqueueRawEvent(event)
            }
        }

        self.scopedURL = startedScope ? url : nil
        self.didStartScopedAccess = startedScope
        self.source = dispatchSource
        dispatchSource.resume()
        return true
    }

    func stop() async {
        guard !isStopped else { return }
        isStopped = true
        debounceTask?.cancel()
        debounceTask = nil
        firstPendingEventAt = nil
        eventCallback = nil

        if let activeSource = source {
            source = nil
            activeSource.cancel()
        }
        if didStartScopedAccess, let url = scopedURL {
            didStartScopedAccess = false
            scopedURL = nil
            url.stopAccessingSecurityScopedResource()
        }
    }

    private func enqueueRawEvent(_ event: LocalFileWatchEvent) {
        guard !isStopped else { return }
        if event == .inodeReplacedOrRemoved {
            pendingInodeReplaced = true
        }
        let now = ContinuousClock.now
        if firstPendingEventAt == nil {
            firstPendingEventAt = now
        }

        let elapsed = firstPendingEventAt.map { $0.duration(to: now) } ?? .zero
        if elapsed >= maxWaitDuration {
            fireCoalescedEvent()
            return
        }

        let remainingToMax = maxWaitDuration - elapsed
        let delay = debounceDuration < remainingToMax ? debounceDuration : remainingToMax
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            await self.fireCoalescedEvent()
        }
    }

    private func fireCoalescedEvent() {
        guard !isStopped else { return }
        debounceTask?.cancel()
        debounceTask = nil
        firstPendingEventAt = nil
        let event: LocalFileWatchEvent = pendingInodeReplaced ? .inodeReplacedOrRemoved : .contentChanged
        pendingInodeReplaced = false
        eventCallback?(event)
    }

    nonisolated static func makeDefaultWatcher(
        url: URL,
        debounce: Duration,
        maxWait: Duration,
        onEvent: @escaping @Sendable (LocalFileWatchEvent) -> Void
    ) async -> (any LocalFileWatchHandling)? {
        let handle = LocalFileWatchHandle()
        let started = await handle.start(url: url, debounce: debounce, maxWait: maxWait, onEvent: onEvent)
        return started ? handle : nil
    }
}

// MARK: - Dedicated Background I/O Queue Executor (Never Blocks MainActor or Cooperative Pool)

private nonisolated struct LinkedFileIOExecutor: Sendable {
    let queue: DispatchQueue

    nonisolated init(label: String = "com.playbookmedia.dante.localfilesync.io") {
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
    }

    nonisolated func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: work())
            }
        }
    }

    nonisolated func runThrowing<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    nonisolated func drainSynchronously() {
        queue.sync {}
    }
}

// MARK: - Host Bridge & Initial Link Types

@MainActor
protocol LinkedScriptLibraryHost: AnyObject {
    func currentScriptContent(for scriptID: UUID) -> (pages: [String], pageTitles: [String])?
    func applyExternalLinkedFileUpdate(scriptID: UUID, pages: [String], pageTitles: [String]?)
    func scriptExists(_ scriptID: UUID) -> Bool
}

nonisolated enum LinkedFileInitialMode: Equatable, Sendable {
    case loadFromDisk
    case keepLocalAndWriteToDisk
}

nonisolated struct LinkedFileCandidateInspection: Equatable, Sendable {
    let url: URL
    let displayFileName: String
    let parentDisplay: String
    let body: String
    let bodyHash: String
    let diskHash: String
    let wordCount: Int
    let canonicalFileID: String
    let existingLinkedScriptID: UUID?
}

// MARK: - Per-Script Observable View State (Isolates SwiftUI Invalidations)

nonisolated struct LinkedFilePresentationState: Equatable, Sendable {
    let scriptID: UUID
    let displayFileName: String
    let parentDisplay: String
    let writeBackEnabled: Bool
    let status: LinkedFileSyncStatus
    let isDeferredDuringSession: Bool
    let lastReloadNotice: String?
}

@Observable
@MainActor
final class LinkedScriptFileViewState {
    let scriptID: UUID
    var displayFileName: String
    var parentDisplay: String
    var writeBackEnabled: Bool
    var status: LinkedFileSyncStatus
    var isDeferredDuringSession: Bool = false
    var lastReloadNotice: String? = nil

    init(record: LinkedScriptFileRecord, status: LinkedFileSyncStatus) {
        self.scriptID = record.scriptID
        self.displayFileName = record.displayFileName
        self.parentDisplay = record.lastKnownParentDisplay
        self.writeBackEnabled = record.writeBackEnabled
        self.status = status
    }

    var presentation: LinkedFilePresentationState {
        LinkedFilePresentationState(
            scriptID: scriptID,
            displayFileName: displayFileName,
            parentDisplay: parentDisplay,
            writeBackEnabled: writeBackEnabled,
            status: status,
            isDeferredDuringSession: isDeferredDuringSession,
            lastReloadNotice: lastReloadNotice
        )
    }
}

// MARK: - Local File Sync Coordinator

@Observable
@MainActor
final class LocalFileSyncCoordinator {
    typealias WatcherFactory = @Sendable (
        URL,
        Duration,
        Duration,
        @escaping @Sendable (LocalFileWatchEvent) -> Void
    ) async -> (any LocalFileWatchHandling)?

    /// Coarse observable set mutated ONLY on link / unlink so sidebar & library link
    /// indicators never re-render on transient status changes.
    private(set) var linkedScriptIDs: Set<UUID> = []

    /// Test-observable telemetry counters (deterministic non-flaky assertions).
    @ObservationIgnored private(set) var suppressedEchoCount: Int = 0
    @ObservationIgnored private(set) var externalReloadCount: Int = 0
    @ObservationIgnored private(set) var completedWriteBackCount: Int = 0
    @ObservationIgnored var onExternalReloadForTesting: ((UUID) -> Void)?
    @ObservationIgnored var onWriteBackCompleteForTesting: ((UUID, Bool) -> Void)?
    @ObservationIgnored var onStatusChangeForTesting: ((UUID, LinkedFileSyncStatus) -> Void)?

    /// Active-session / dictation / Table Read / IME deferral flag.
    @ObservationIgnored var isDeferringExternalReloads: Bool = false {
        didSet {
            guard oldValue && !isDeferringExternalReloads else { return }
            flushDeferredReloadIfNeeded()
        }
    }

    @ObservationIgnored weak var host: (any LinkedScriptLibraryHost)?

    @ObservationIgnored private let persistence: LinkedFilePersistence
    @ObservationIgnored private let fileIO: any LinkedFileIOServicing
    @ObservationIgnored private let watcherFactory: WatcherFactory
    @ObservationIgnored private let timing: LocalFileSyncTiming
    @ObservationIgnored private let ioExecutor = LinkedFileIOExecutor()

    @ObservationIgnored private var recordsByID: [UUID: LinkedScriptFileRecord] = [:]
    @ObservationIgnored private var viewStatesByID: [UUID: LinkedScriptFileViewState] = [:]
    @ObservationIgnored private var activeScriptID: UUID?
    @ObservationIgnored private var activeWatcher: (any LocalFileWatchHandling)?
    @ObservationIgnored private var activeWatchedURL: URL?
    @ObservationIgnored private var activeWatchedScriptID: UUID?

    @ObservationIgnored private var inFlightWriteHashByID: [UUID: String] = [:]
    @ObservationIgnored private var writeBackTasksByID: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var serializedOpTailByID: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var deferredReloadScriptIDs: Set<UUID> = []
    @ObservationIgnored private var sidecarSaveTask: Task<Void, Never>?
    @ObservationIgnored private var reloadToastTasksByID: [UUID: Task<Void, Never>] = [:]

    init(
        persistence: LinkedFilePersistence = LinkedFilePersistence(),
        fileIO: any LinkedFileIOServicing = LinkedFileIO(),
        watcherFactory: @escaping WatcherFactory = LocalFileWatchHandle.makeDefaultWatcher,
        timing: LocalFileSyncTiming = .production
    ) {
        self.persistence = persistence
        self.fileIO = fileIO
        self.watcherFactory = watcherFactory
        self.timing = timing

        let loaded = persistence.load()
        for record in loaded {
            recordsByID[record.scriptID] = record
            viewStatesByID[record.scriptID] = LinkedScriptFileViewState(
                record: record,
                status: .synced(lastSyncedAt: record.lastSyncedAt)
            )
        }
        linkedScriptIDs = Set(recordsByID.keys)
    }

    // MARK: - Queries

    var activeWatcherCount: Int {
        activeWatcher == nil ? 0 : 1
    }

    func isLinked(_ scriptID: UUID) -> Bool {
        recordsByID[scriptID] != nil
    }

    func record(for scriptID: UUID) -> LinkedScriptFileRecord? {
        recordsByID[scriptID]
    }

    func viewState(for scriptID: UUID) -> LinkedScriptFileViewState? {
        viewStatesByID[scriptID]
    }

    func status(for scriptID: UUID) -> LinkedFileSyncStatus? {
        viewStatesByID[scriptID]?.status
    }

    func existingScriptIDLinked(toCanonicalFileID canonicalID: String, excluding excludedID: UUID? = nil) -> UUID? {
        for (id, rec) in recordsByID {
            if id == excludedID { continue }
            if let existing = rec.canonicalFileID, existing == canonicalID {
                return id
            }
        }
        return nil
    }

    func resolvedURLForReveal(scriptID: UUID) async -> URL? {
        guard let record = recordsByID[scriptID] else { return nil }
        let io = fileIO
        let bookmark = record.bookmarkData
        return await ioExecutor.run {
            guard let resolved = try? io.resolveBookmark(bookmark),
                  (try? io.probeFile(at: resolved.url)) != nil else {
                return nil
            }
            return resolved.url
        }
    }

    // MARK: - Active Script Lifecycle (Single Active Watcher)

    func setActiveScript(_ scriptID: UUID?) {
        let previousID = activeScriptID
        guard previousID != scriptID || (scriptID != nil && isLinked(scriptID!) && activeWatcher == nil) else {
            return
        }
        activeScriptID = scriptID

        if let prev = previousID, prev != scriptID, writeBackTasksByID[prev] != nil {
            writeBackTasksByID[prev]?.cancel()
            writeBackTasksByID.removeValue(forKey: prev)
            enqueueSerialized(for: prev) { [weak self] in
                await self?.performWriteBack(for: prev, forceOverwrite: false)
            }
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.detachActiveWatcher()
            guard let nextID = self.activeScriptID, self.recordsByID[nextID] != nil else { return }
            self.enqueueSerialized(for: nextID) { [weak self] in
                await self?.reconcileAndAttachWatcher(for: nextID, isUserRetry: false)
            }
        }
    }

    func recheckActiveLink() {
        guard let scriptID = activeScriptID, recordsByID[scriptID] != nil else { return }
        enqueueSerialized(for: scriptID) { [weak self] in
            await self?.reconcileAndAttachWatcher(for: scriptID, isUserRetry: false)
        }
    }

    func recheckActiveLinkAndWait() async {
        guard let scriptID = activeScriptID, recordsByID[scriptID] != nil else { return }
        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            await self?.reconcileAndAttachWatcher(for: scriptID, isUserRetry: false)
        }
    }

    // MARK: - Candidate Inspection, Linking, Relocating, Unlinking

    func inspectCandidateFile(
        at url: URL,
        excludingScriptID: UUID? = nil
    ) async throws -> LinkedFileCandidateInspection {
        let io = fileIO
        let readResult = try await ioExecutor.runThrowing {
            try io.readFile(at: url, previouslyNonEmpty: false)
        }
        let existingID = existingScriptIDLinked(
            toCanonicalFileID: readResult.stat.canonicalID,
            excluding: excludingScriptID
        )
        return LinkedFileCandidateInspection(
            url: url,
            displayFileName: LinkedMarkdownCodec.sanitizeDisplayFileName(url.lastPathComponent),
            parentDisplay: LinkedMarkdownCodec.abbreviatedParentDisplay(for: url),
            body: readResult.document.body,
            bodyHash: readResult.document.bodyHash,
            diskHash: readResult.document.diskHash,
            wordCount: readResult.document.wordCount,
            canonicalFileID: readResult.stat.canonicalID,
            existingLinkedScriptID: existingID
        )
    }

    @discardableResult
    func linkScript(
        _ scriptID: UUID,
        to url: URL,
        writeBackEnabled: Bool = false,
        initialMode: LinkedFileInitialMode = .loadFromDisk
    ) async throws -> LinkedScriptFileRecord {
        let inspection = try await inspectCandidateFile(at: url, excludingScriptID: scriptID)
        if let existingScriptID = inspection.existingLinkedScriptID {
            throw LinkedFileError.duplicateTarget(existingScriptID: existingScriptID)
        }

        let io = fileIO
        let bookmarkData = try await ioExecutor.runThrowing {
            try io.createBookmark(for: url)
        }

        let now = Date()
        let finalDiskHash: String
        let finalLocalHash: String
        let finalCanonicalID: String

        switch initialMode {
        case .loadFromDisk:
            host?.applyExternalLinkedFileUpdate(scriptID: scriptID, pages: [inspection.body], pageTitles: [])
            finalDiskHash = inspection.diskHash
            finalLocalHash = inspection.bodyHash
            finalCanonicalID = inspection.canonicalFileID

        case .keepLocalAndWriteToDisk:
            let localPages = host?.currentScriptContent(for: scriptID)?.pages ?? [""]
            let writeRes = try await ioExecutor.runThrowing {
                try io.writeFile(
                    at: url,
                    pages: localPages,
                    expectedDiskHash: inspection.diskHash,
                    forceOverwrite: true
                )
            }
            finalDiskHash = writeRes.newDiskHash
            finalLocalHash = LinkedMarkdownCodec.localPagesHash(pages: localPages)
            finalCanonicalID = writeRes.stat.canonicalID
        }

        let record = LinkedScriptFileRecord(
            scriptID: scriptID,
            bookmarkData: bookmarkData,
            displayFileName: inspection.displayFileName,
            lastKnownParentDisplay: inspection.parentDisplay,
            writeBackEnabled: writeBackEnabled,
            lastSyncedDiskHash: finalDiskHash,
            lastSyncedLocalHash: finalLocalHash,
            linkedAt: now,
            lastSyncedAt: now,
            canonicalFileID: finalCanonicalID
        )

        recordsByID[scriptID] = record
        let status = LinkedFileSyncStatus.synced(lastSyncedAt: now)
        if let existingState = viewStatesByID[scriptID] {
            existingState.displayFileName = record.displayFileName
            existingState.parentDisplay = record.lastKnownParentDisplay
            existingState.writeBackEnabled = record.writeBackEnabled
            existingState.status = status
            existingState.isDeferredDuringSession = false
        } else {
            viewStatesByID[scriptID] = LinkedScriptFileViewState(record: record, status: status)
        }
        linkedScriptIDs.insert(scriptID)
        persistSidecar(immediate: true)
        onStatusChangeForTesting?(scriptID, status)

        if activeScriptID == scriptID {
            await attachWatcher(for: scriptID, url: url)
        }
        return record
    }

    func relocateLink(for scriptID: UUID, to newURL: URL) async throws {
        guard var record = recordsByID[scriptID] else {
            throw LinkedFileError.fileMissing
        }

        let inspection = try await inspectCandidateFile(at: newURL, excludingScriptID: scriptID)
        if let existingScriptID = inspection.existingLinkedScriptID {
            throw LinkedFileError.duplicateTarget(existingScriptID: existingScriptID)
        }

        let io = fileIO
        let bookmarkData = try await ioExecutor.runThrowing {
            try io.createBookmark(for: newURL)
        }

        writeBackTasksByID[scriptID]?.cancel()
        writeBackTasksByID.removeValue(forKey: scriptID)

        record.bookmarkData = bookmarkData
        record.displayFileName = inspection.displayFileName
        record.lastKnownParentDisplay = inspection.parentDisplay
        record.canonicalFileID = inspection.canonicalFileID

        let localPages = host?.currentScriptContent(for: scriptID)?.pages ?? [""]
        let localHash = LinkedMarkdownCodec.localPagesHash(pages: localPages)

        let nextStatus: LinkedFileSyncStatus
        if localHash == inspection.bodyHash {
            let now = Date()
            record.lastSyncedDiskHash = inspection.diskHash
            record.lastSyncedLocalHash = localHash
            record.lastSyncedAt = now
            nextStatus = .synced(lastSyncedAt: now)
        } else {
            // Never silently overwrite Dante OR the newly chosen file on relocate.
            let localWordCount = ScriptMetrics.measure(pages: localPages).spokenWordCount
            let modDate = await ioExecutor.run {
                (try? io.probeFile(at: newURL))?.stat.modifiedAt
            }
            nextStatus = .conflict(
                LinkedFileConflict(
                    detectedAt: Date(),
                    diskHash: inspection.diskHash,
                    diskWordCount: inspection.wordCount,
                    localWordCount: localWordCount,
                    diskModifiedAt: modDate
                )
            )
        }

        recordsByID[scriptID] = record
        updateViewState(for: scriptID, record: record, status: nextStatus)
        persistSidecar(immediate: true)

        if activeScriptID == scriptID {
            await attachWatcher(for: scriptID, url: newURL)
        }
    }

    func unlinkScript(_ scriptID: UUID) async {
        guard let record = recordsByID[scriptID] else { return }

        // Flush pending debounced write-back only if healthy and write-back is enabled.
        if record.writeBackEnabled,
           writeBackTasksByID[scriptID] != nil,
           let status = viewStatesByID[scriptID]?.status,
           !status.isConflict && !status.isUnavailable {
            writeBackTasksByID[scriptID]?.cancel()
            writeBackTasksByID.removeValue(forKey: scriptID)
            await enqueueSerializedAndWait(for: scriptID) { [weak self] in
                await self?.performWriteBack(for: scriptID, forceOverwrite: false)
            }
        } else {
            writeBackTasksByID[scriptID]?.cancel()
            writeBackTasksByID.removeValue(forKey: scriptID)
        }

        deferredReloadScriptIDs.remove(scriptID)
        reloadToastTasksByID[scriptID]?.cancel()
        reloadToastTasksByID.removeValue(forKey: scriptID)

        if activeWatchedScriptID == scriptID {
            await detachActiveWatcher()
        }

        recordsByID.removeValue(forKey: scriptID)
        viewStatesByID.removeValue(forKey: scriptID)
        linkedScriptIDs.remove(scriptID)
        persistSidecar(immediate: true)
    }

    func setWriteBackEnabled(_ enabled: Bool, for scriptID: UUID) {
        guard var record = recordsByID[scriptID], record.writeBackEnabled != enabled else { return }

        if !enabled && writeBackTasksByID[scriptID] != nil {
            // Flush edits typed while Two-Way was enabled before disabling.
            writeBackTasksByID[scriptID]?.cancel()
            writeBackTasksByID.removeValue(forKey: scriptID)
            enqueueSerialized(for: scriptID) { [weak self] in
                await self?.performWriteBack(for: scriptID, forceOverwrite: false)
            }
        }

        record.writeBackEnabled = enabled
        recordsByID[scriptID] = record
        viewStatesByID[scriptID]?.writeBackEnabled = enabled
        persistSidecar(immediate: true)

        if enabled,
           let status = viewStatesByID[scriptID]?.status,
           case .localChangesPending = status {
            enqueueSerialized(for: scriptID) { [weak self] in
                await self?.performWriteBack(for: scriptID, forceOverwrite: false)
            }
        }
    }

    // MARK: - Local Edit Notification (Strictly O(1) Hot Path)

    func notifyLocalEdit(scriptID: UUID) {
        guard let record = recordsByID[scriptID] else { return }

        if let currentStatus = viewStatesByID[scriptID]?.status,
           currentStatus.isConflict {
            // Keep conflict active; update local word count lazily if needed.
            return
        }

        if !record.writeBackEnabled {
            if let state = viewStatesByID[scriptID], !state.status.isUnavailable {
                setStatus(.localChangesPending, for: scriptID)
            }
            return
        }

        // O(1): Pass only scriptID; pull latest pages once when the debounce fires.
        writeBackTasksByID[scriptID]?.cancel()
        let delay = timing.writeBackDebounce
        writeBackTasksByID[scriptID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.writeBackTasksByID.removeValue(forKey: scriptID)
            self.enqueueSerialized(for: scriptID) { [weak self] in
                await self?.performWriteBack(for: scriptID, forceOverwrite: false)
            }
        }
    }

    // MARK: - CloudKit / LAN Remote Merge Hook (NEVER Auto-Writes Back)

    func handleLibraryScriptsMerged(liveScriptIDs: Set<UUID>, changedScriptIDs: Set<UUID>) {
        // 1. Clean up links for any script soft-deleted or hard-deleted remotely (never touching disk).
        let deletedLinkedIDs = recordsByID.keys.filter { !liveScriptIDs.contains($0) }
        for deletedID in deletedLinkedIDs {
            writeBackTasksByID[deletedID]?.cancel()
            writeBackTasksByID.removeValue(forKey: deletedID)
            deferredReloadScriptIDs.remove(deletedID)
            recordsByID.removeValue(forKey: deletedID)
            viewStatesByID.removeValue(forKey: deletedID)
            linkedScriptIDs.remove(deletedID)
            if activeWatchedScriptID == deletedID {
                Task { @MainActor [weak self] in
                    await self?.detachActiveWatcher()
                }
            }
        }
        if !deletedLinkedIDs.isEmpty {
            persistSidecar(immediate: true)
        }

        // 2. For linked scripts edited remotely via CloudKit/LAN: NEVER auto-write back!
        // Mark diverged locally so user explicitly chooses Write to File or Use Disk Version.
        for changedID in changedScriptIDs {
            guard let record = recordsByID[changedID],
                  let pages = host?.currentScriptContent(for: changedID)?.pages else { continue }
            writeBackTasksByID[changedID]?.cancel()
            writeBackTasksByID.removeValue(forKey: changedID)
            let localHash = LinkedMarkdownCodec.localPagesHash(pages: pages)
            if localHash != record.lastSyncedLocalHash {
                if let state = viewStatesByID[changedID], !state.status.isConflict && !state.status.isUnavailable {
                    setStatus(.localChangesPending, for: changedID)
                }
                if changedID == activeScriptID {
                    enqueueSerialized(for: changedID) { [weak self] in
                        await self?.reconcileAndAttachWatcher(for: changedID, isUserRetry: false)
                    }
                }
            }
        }
    }

    // MARK: - Explicit Manual Actions & Conflict Resolution

    func reloadFromDiskNow(for scriptID: UUID) async {
        guard recordsByID[scriptID] != nil else { return }
        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            await self?.forceReloadFromDisk(for: scriptID)
        }
    }

    func writeToDiskNow(for scriptID: UUID) async {
        guard recordsByID[scriptID] != nil else { return }
        writeBackTasksByID[scriptID]?.cancel()
        writeBackTasksByID.removeValue(forKey: scriptID)
        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            await self?.performWriteBack(for: scriptID, forceOverwrite: false)
        }
    }

    func resolveConflictUseExternal(for scriptID: UUID) async {
        guard recordsByID[scriptID] != nil else { return }
        writeBackTasksByID[scriptID]?.cancel()
        writeBackTasksByID.removeValue(forKey: scriptID)
        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            await self?.forceReloadFromDisk(for: scriptID)
        }
    }

    func resolveConflictKeepLocal(for scriptID: UUID) async {
        guard recordsByID[scriptID] != nil else { return }
        writeBackTasksByID[scriptID]?.cancel()
        writeBackTasksByID.removeValue(forKey: scriptID)
        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            await self?.performWriteBack(for: scriptID, forceOverwrite: true)
        }
    }

    func retryLink(for scriptID: UUID) async {
        guard recordsByID[scriptID] != nil else { return }
        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            await self?.reconcileAndAttachWatcher(for: scriptID, isUserRetry: true)
        }
    }

    // MARK: - Volume Unmount / Mount (macOS External Drive Safety)

    func handleVolumeWillUnmount(volumeURL: URL) async {
        guard let watchedURL = activeWatchedURL,
              let watchedID = activeWatchedScriptID else { return }
        let volPath = volumeURL.standardizedFileURL.path
        let filePath = watchedURL.standardizedFileURL.path
        if filePath == volPath || filePath.hasPrefix(volPath.hasSuffix("/") ? volPath : volPath + "/") {
            await detachActiveWatcher()
            setStatus(.unavailable(.missing), for: watchedID)
        }
    }

    func handleVolumeDidMount() {
        recheckActiveLink()
    }

    // MARK: - Flush & Teardown (Quit, Window Close, Update Restart, iOS Background)

    func flushPendingWriteBacks() async {
        let pendingIDs = Array(writeBackTasksByID.keys)
        for id in pendingIDs {
            writeBackTasksByID[id]?.cancel()
            writeBackTasksByID.removeValue(forKey: id)
            await enqueueSerializedAndWait(for: id) { [weak self] in
                await self?.performWriteBack(for: id, forceOverwrite: false)
            }
        }
        // Wait for any already in-flight serialized ops to finish.
        let tails = Array(serializedOpTailByID.values)
        for tail in tails {
            await tail.value
        }
        flushSidecarNow()
    }

    func flushPendingWriteBacksSynchronouslyForTermination() {
        let pendingIDs = Array(writeBackTasksByID.keys)
        for id in pendingIDs {
            writeBackTasksByID[id]?.cancel()
            writeBackTasksByID.removeValue(forKey: id)
            guard let record = recordsByID[id],
                  record.writeBackEnabled,
                  let pages = host?.currentScriptContent(for: id)?.pages else { continue }
            let io = fileIO
            let expectedHash = record.lastSyncedDiskHash
            let bookmark = record.bookmarkData
            // Bounded synchronous flush on background queue before process exit.
            var updatedRecord: LinkedScriptFileRecord?
            ioExecutor.queue.sync {
                guard let resolved = try? io.resolveBookmark(bookmark),
                      let result = try? io.writeFile(
                          at: resolved.url,
                          pages: pages,
                          expectedDiskHash: expectedHash,
                          forceOverwrite: false
                      ) else {
                    return
                }
                var copy = record
                copy.lastSyncedDiskHash = result.newDiskHash
                copy.lastSyncedLocalHash = LinkedMarkdownCodec.localPagesHash(pages: pages)
                copy.lastSyncedAt = Date()
                copy.canonicalFileID = result.stat.canonicalID
                if let refreshed = resolved.refreshedBookmarkData {
                    copy.bookmarkData = refreshed
                }
                updatedRecord = copy
            }
            if let updatedRecord {
                recordsByID[id] = updatedRecord
            }
        }
        flushSidecarNow()
        ioExecutor.drainSynchronously()
    }

    func handleEnterBackground() async {
        await flushPendingWriteBacks()
        await detachActiveWatcher()
    }

    func stopAllWatchers() async {
        for task in writeBackTasksByID.values { task.cancel() }
        writeBackTasksByID.removeAll()
        for task in reloadToastTasksByID.values { task.cancel() }
        reloadToastTasksByID.removeAll()
        await detachActiveWatcher()
        flushSidecarNow()
    }

    // MARK: - Core 3-Way Reconciliation Engine

    private func enqueueSerialized(for scriptID: UUID, operation: @escaping @MainActor () async -> Void) {
        let previous = serializedOpTailByID[scriptID]
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        serializedOpTailByID[scriptID] = task
    }

    private func enqueueSerializedAndWait(for scriptID: UUID, operation: @escaping @MainActor () async -> Void) async {
        let previous = serializedOpTailByID[scriptID]
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        serializedOpTailByID[scriptID] = task
        await task.value
    }

    private func handleWatcherEvent(_ event: LocalFileWatchEvent, for scriptID: UUID) {
        guard recordsByID[scriptID] != nil, activeScriptID == scriptID else { return }
        enqueueSerialized(for: scriptID) { [weak self] in
            guard let self else { return }
            switch event {
            case .contentChanged:
                await self.reconcileActiveFile(for: scriptID, reattachWatcherFirst: false, isUserRetry: false)
            case .inodeReplacedOrRemoved:
                // ALWAYS re-attach watcher before evaluating echo suppression so atomic saves never deafen us.
                await self.reconcileActiveFile(for: scriptID, reattachWatcherFirst: true, isUserRetry: false)
            }
        }
    }

    private func reconcileAndAttachWatcher(for scriptID: UUID, isUserRetry: Bool) async {
        await reconcileActiveFile(for: scriptID, reattachWatcherFirst: true, isUserRetry: isUserRetry)
    }

    private func reconcileActiveFile(
        for scriptID: UUID,
        reattachWatcherFirst: Bool,
        isUserRetry: Bool
    ) async {
        guard var record = recordsByID[scriptID] else { return }
        guard host?.scriptExists(scriptID) ?? true else { return }

        // Resolve path-first on atomic replacement to avoid following an `old~` backup inode.
        let resolvedURL: URL
        if reattachWatcherFirst,
           let knownURL = activeWatchedURL,
           activeWatchedScriptID == scriptID,
           let probedURL = await probeExistingPathWithRetry(knownURL) {
            resolvedURL = probedURL
            // Refresh bookmark for the newly replaced file if needed.
            let io = fileIO
            if let refreshed = await ioExecutor.run({ try? io.createBookmark(for: probedURL) }) {
                record.bookmarkData = refreshed
                recordsByID[scriptID] = record
                persistSidecar(immediate: false)
            }
        } else {
            let io = fileIO
            let bookmark = record.bookmarkData
            do {
                let resolved = try await ioExecutor.runThrowing {
                    try io.resolveBookmark(bookmark)
                }
                resolvedURL = resolved.url
                var metadataChanged = false
                if let refreshed = resolved.refreshedBookmarkData {
                    record.bookmarkData = refreshed
                    metadataChanged = true
                }
                if record.displayFileName != resolved.displayFileName {
                    record.displayFileName = resolved.displayFileName
                    metadataChanged = true
                }
                if record.lastKnownParentDisplay != resolved.parentDisplay {
                    record.lastKnownParentDisplay = resolved.parentDisplay
                    metadataChanged = true
                }
                if metadataChanged {
                    recordsByID[scriptID] = record
                    viewStatesByID[scriptID]?.displayFileName = record.displayFileName
                    viewStatesByID[scriptID]?.parentDisplay = record.lastKnownParentDisplay
                    persistSidecar(immediate: false)
                }
            } catch let linkedError as LinkedFileError {
                await detachActiveWatcherIfMatching(scriptID)
                setStatus(.unavailable(mapUnavailableReason(linkedError)), for: scriptID)
                return
            } catch {
                await detachActiveWatcherIfMatching(scriptID)
                setStatus(.unavailable(.missing), for: scriptID)
                return
            }
        }

        // Re-attach watcher BEFORE echo check so subsequent external edits are never missed.
        if activeScriptID == scriptID && (reattachWatcherFirst || activeWatcher == nil || activeWatchedURL != resolvedURL) {
            await attachWatcher(for: scriptID, url: resolvedURL)
        }

        // Read & decode disk file off MainActor.
        let previouslyNonEmpty = !(host?.currentScriptContent(for: scriptID)?.pages.joined().isEmpty ?? true)
        let io = fileIO
        let readResult: LinkedFileReadResult
        do {
            readResult = try await ioExecutor.runThrowing {
                do {
                    return try io.readFile(at: resolvedURL, previouslyNonEmpty: previouslyNonEmpty)
                } catch LinkedFileError.fileOfflineInCloud where isUserRetry {
                    io.requestCloudDownload(at: resolvedURL)
                    throw LinkedFileError.fileOfflineInCloud
                }
            }
        } catch let linkedError as LinkedFileError {
            if linkedError == .fileMissing || linkedError == .fileMovedToTrash || linkedError == .nonRegularOrUnsafeFile {
                await detachActiveWatcherIfMatching(scriptID)
            }
            setStatus(.unavailable(mapUnavailableReason(linkedError)), for: scriptID)
            return
        } catch {
            setStatus(.unavailable(.missing), for: scriptID)
            return
        }

        // Update canonical ID if it changed across an atomic rename.
        if record.canonicalFileID != readResult.stat.canonicalID {
            record.canonicalFileID = readResult.stat.canonicalID
            recordsByID[scriptID] = record
            persistSidecar(immediate: false)
        }

        let diskHash = readResult.document.diskHash

        // Self-echo suppression check.
        if diskHash == inFlightWriteHashByID[scriptID] || diskHash == record.lastSyncedDiskHash {
            if diskHash == inFlightWriteHashByID[scriptID] || !reattachWatcherFirst {
                suppressedEchoCount += 1
            }
            // Also verify local side hasn't diverged while offline.
            let localPages = host?.currentScriptContent(for: scriptID)?.pages ?? [""]
            let localHash = LinkedMarkdownCodec.localPagesHash(pages: localPages)
            if localHash == record.lastSyncedLocalHash {
                setStatus(.synced(lastSyncedAt: record.lastSyncedAt), for: scriptID)
            } else if record.writeBackEnabled {
                notifyLocalEdit(scriptID: scriptID)
            } else {
                setStatus(.localChangesPending, for: scriptID)
            }
            return
        }

        // Disk changed! Defer BEFORE mutating library if prompter / dictation / Table Read / IME is active.
        if isDeferringExternalReloads && scriptID == activeScriptID {
            deferredReloadScriptIDs.insert(scriptID)
            viewStatesByID[scriptID]?.isDeferredDuringSession = true
            return
        }

        // Full 3-way hash check: compare local pages against lastSyncedLocalHash.
        let localPages = host?.currentScriptContent(for: scriptID)?.pages ?? [""]
        let localHash = LinkedMarkdownCodec.localPagesHash(pages: localPages)
        let localDiverged = (localHash != record.lastSyncedLocalHash)
        let diskBodyHash = readResult.document.bodyHash

        // Case A: Only YAML frontmatter / formatting changed on disk (body identical to Dante).
        if diskBodyHash == localHash {
            let now = Date()
            record.lastSyncedDiskHash = diskHash
            record.lastSyncedLocalHash = localHash
            record.lastSyncedAt = now
            recordsByID[scriptID] = record
            setStatus(.synced(lastSyncedAt: now), for: scriptID)
            persistSidecar(immediate: false)
            return
        }

        // Case B: Both disk AND Dante changed -> Conflict! Cancel any pending write-back.
        if localDiverged {
            writeBackTasksByID[scriptID]?.cancel()
            writeBackTasksByID.removeValue(forKey: scriptID)
            let localWordCount = ScriptMetrics.measure(pages: localPages).spokenWordCount
            let conflict = LinkedFileConflict(
                detectedAt: Date(),
                diskHash: diskHash,
                diskWordCount: readResult.document.wordCount,
                localWordCount: localWordCount,
                diskModifiedAt: readResult.stat.modifiedAt
            )
            setStatus(.conflict(conflict), for: scriptID)
            return
        }

        // Case C: Clean external edit -> apply to Dante without losing preset/WPM/metadata!
        applyExternalBody(
            readResult.document.body,
            diskHash: diskHash,
            bodyHash: diskBodyHash,
            canonicalID: readResult.stat.canonicalID,
            to: scriptID
        )
    }

    private func forceReloadFromDisk(for scriptID: UUID) async {
        guard var record = recordsByID[scriptID] else { return }
        let io = fileIO
        let bookmark = record.bookmarkData
        do {
            let resolved = try await ioExecutor.runThrowing {
                try io.resolveBookmark(bookmark)
            }
            let readResult = try await ioExecutor.runThrowing {
                try io.readFile(at: resolved.url, previouslyNonEmpty: false)
            }
            if let refreshed = resolved.refreshedBookmarkData {
                record.bookmarkData = refreshed
                recordsByID[scriptID] = record
            }
            if activeScriptID == scriptID {
                await attachWatcher(for: scriptID, url: resolved.url)
            }
            applyExternalBody(
                readResult.document.body,
                diskHash: readResult.document.diskHash,
                bodyHash: readResult.document.bodyHash,
                canonicalID: readResult.stat.canonicalID,
                to: scriptID
            )
        } catch let linkedError as LinkedFileError {
            setStatus(.unavailable(mapUnavailableReason(linkedError)), for: scriptID)
        } catch {
            setStatus(.unavailable(.missing), for: scriptID)
        }
    }

    private func applyExternalBody(
        _ body: String,
        diskHash: String,
        bodyHash: String,
        canonicalID: String,
        to scriptID: UUID
    ) {
        guard var record = recordsByID[scriptID] else { return }
        let now = Date()
        record.lastSyncedDiskHash = diskHash
        record.lastSyncedLocalHash = bodyHash
        record.lastSyncedAt = now
        record.canonicalFileID = canonicalID
        recordsByID[scriptID] = record

        host?.applyExternalLinkedFileUpdate(scriptID: scriptID, pages: [body], pageTitles: [])
        externalReloadCount += 1
        viewStatesByID[scriptID]?.isDeferredDuringSession = false
        setStatus(.synced(lastSyncedAt: now), for: scriptID)
        showReloadNotice("Reloaded from \(record.displayFileName)", for: scriptID)
        persistSidecar(immediate: false)
        onExternalReloadForTesting?(scriptID)
    }

    private func performWriteBack(for scriptID: UUID, forceOverwrite: Bool) async {
        guard var record = recordsByID[scriptID],
              let pages = host?.currentScriptContent(for: scriptID)?.pages else { return }

        let localHash = LinkedMarkdownCodec.localPagesHash(pages: pages)
        if !forceOverwrite && localHash == record.lastSyncedLocalHash {
            setStatus(.synced(lastSyncedAt: record.lastSyncedAt), for: scriptID)
            return
        }

        let io = fileIO
        let bookmark = record.bookmarkData
        let expectedDiskHash = forceOverwrite ? nil : record.lastSyncedDiskHash

        let resolved: LinkedFileResolvedBookmark
        do {
            resolved = try await ioExecutor.runThrowing {
                try io.resolveBookmark(bookmark)
            }
        } catch let linkedError as LinkedFileError {
            await detachActiveWatcherIfMatching(scriptID)
            setStatus(.unavailable(mapUnavailableReason(linkedError)), for: scriptID)
            onWriteBackCompleteForTesting?(scriptID, false)
            return
        } catch {
            await detachActiveWatcherIfMatching(scriptID)
            setStatus(.unavailable(.missing), for: scriptID)
            onWriteBackCompleteForTesting?(scriptID, false)
            return
        }

        // Pre-compute expected output hash? Since envelope is extracted inside locked write,
        // mark write in-flight and set inFlightWriteHash immediately upon write completion
        // BEFORE re-attaching watcher; also serialize all watcher events behind this op.
        do {
            let writeRes = try await ioExecutor.runThrowing {
                try io.writeFile(
                    at: resolved.url,
                    pages: pages,
                    expectedDiskHash: expectedDiskHash,
                    forceOverwrite: forceOverwrite
                )
            }

            // Record hash immediately so any queued kqueue event from our write is suppressed.
            inFlightWriteHashByID[scriptID] = writeRes.newDiskHash

            let now = Date()
            record.lastSyncedDiskHash = writeRes.newDiskHash
            record.lastSyncedLocalHash = localHash
            record.lastSyncedAt = now
            record.canonicalFileID = writeRes.stat.canonicalID
            if let refreshed = resolved.refreshedBookmarkData {
                record.bookmarkData = refreshed
            }
            recordsByID[scriptID] = record
            setStatus(.synced(lastSyncedAt: now), for: scriptID)
            persistSidecar(immediate: false)

            // Re-attach watcher immediately if atomic write replaced the inode.
            if activeScriptID == scriptID && (writeRes.didReplaceInode || activeWatcher == nil) {
                await attachWatcher(for: scriptID, url: resolved.url)
            }

            completedWriteBackCount += 1
            onWriteBackCompleteForTesting?(scriptID, true)
        } catch LinkedFileError.conflictDetected {
            // Re-read current disk stats to populate accurate conflict metadata.
            let diskRead = await ioExecutor.run {
                try? io.readFile(at: resolved.url, previouslyNonEmpty: false)
            }
            let localWordCount = ScriptMetrics.measure(pages: pages).spokenWordCount
            let conflict = LinkedFileConflict(
                detectedAt: Date(),
                diskHash: diskRead?.document.diskHash ?? "",
                diskWordCount: diskRead?.document.wordCount ?? 0,
                localWordCount: localWordCount,
                diskModifiedAt: diskRead?.stat.modifiedAt
            )
            setStatus(.conflict(conflict), for: scriptID)
            onWriteBackCompleteForTesting?(scriptID, false)
        } catch let linkedError as LinkedFileError {
            setStatus(.unavailable(mapUnavailableReason(linkedError)), for: scriptID)
            onWriteBackCompleteForTesting?(scriptID, false)
        } catch {
            setStatus(.unavailable(.writeError), for: scriptID)
            onWriteBackCompleteForTesting?(scriptID, false)
        }
    }

    // MARK: - Watcher Attachment & Path-First Retry

    private func probeExistingPathWithRetry(_ url: URL) async -> URL? {
        let io = fileIO
        for delayMs in timing.pathRetryDelaysMs {
            let existsAndRegular = await ioExecutor.run {
                (try? io.probeFile(at: url)) != nil
            }
            if existsAndRegular {
                return url
            }
            try? await Task.sleep(for: .milliseconds(delayMs))
        }
        let finalCheck = await ioExecutor.run {
            (try? io.probeFile(at: url)) != nil
        }
        return finalCheck ? url : nil
    }

    private func attachWatcher(for scriptID: UUID, url: URL) async {
        await detachActiveWatcher()
        guard activeScriptID == scriptID, recordsByID[scriptID] != nil else { return }
        let handle = await watcherFactory(url, timing.watchDebounce, timing.watchMaxWait) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleWatcherEvent(event, for: scriptID)
            }
        }
        guard activeScriptID == scriptID, recordsByID[scriptID] != nil else {
            await handle?.stop()
            return
        }
        activeWatcher = handle
        activeWatchedURL = handle == nil ? nil : url
        activeWatchedScriptID = handle == nil ? nil : scriptID
    }

    private func detachActiveWatcher() async {
        let current = activeWatcher
        activeWatcher = nil
        activeWatchedURL = nil
        activeWatchedScriptID = nil
        await current?.stop()
    }

    private func detachActiveWatcherIfMatching(_ scriptID: UUID) async {
        if activeWatchedScriptID == scriptID {
            await detachActiveWatcher()
        }
    }

    private func flushDeferredReloadIfNeeded() {
        let pending = deferredReloadScriptIDs
        guard !pending.isEmpty else { return }
        deferredReloadScriptIDs.removeAll()
        for id in pending {
            viewStatesByID[id]?.isDeferredDuringSession = false
            enqueueSerialized(for: id) { [weak self] in
                await self?.reconcileActiveFile(for: id, reattachWatcherFirst: false, isUserRetry: false)
            }
        }
    }

    // MARK: - ViewState, Notice & Sidecar Helpers

    private func setStatus(_ next: LinkedFileSyncStatus, for scriptID: UUID) {
        guard let state = viewStatesByID[scriptID] else { return }
        if state.status != next {
            state.status = next
            onStatusChangeForTesting?(scriptID, next)
        }
    }

    private func updateViewState(
        for scriptID: UUID,
        record: LinkedScriptFileRecord,
        status: LinkedFileSyncStatus
    ) {
        if let state = viewStatesByID[scriptID] {
            state.displayFileName = record.displayFileName
            state.parentDisplay = record.lastKnownParentDisplay
            state.writeBackEnabled = record.writeBackEnabled
            if state.status != status {
                state.status = status
                onStatusChangeForTesting?(scriptID, status)
            }
        } else {
            viewStatesByID[scriptID] = LinkedScriptFileViewState(record: record, status: status)
            onStatusChangeForTesting?(scriptID, status)
        }
    }

    private func showReloadNotice(_ message: String, for scriptID: UUID) {
        guard let state = viewStatesByID[scriptID] else { return }
        state.lastReloadNotice = message
        reloadToastTasksByID[scriptID]?.cancel()
        reloadToastTasksByID[scriptID] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(3_200))
            guard !Task.isCancelled, let self else { return }
            self.viewStatesByID[scriptID]?.lastReloadNotice = nil
            self.reloadToastTasksByID.removeValue(forKey: scriptID)
        }
    }

    private func persistSidecar(immediate: Bool) {
        let snapshot = Array(recordsByID.values)
        let store = persistence
        sidecarSaveTask?.cancel()
        if immediate {
            sidecarSaveTask = nil
            ioExecutor.queue.async {
                _ = store.save(snapshot)
            }
        } else {
            sidecarSaveTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                let latest = Array(self.recordsByID.values)
                self.ioExecutor.queue.async {
                    _ = store.save(latest)
                }
            }
        }
    }

    private func flushSidecarNow() {
        sidecarSaveTask?.cancel()
        sidecarSaveTask = nil
        let snapshot = Array(recordsByID.values)
        let store = persistence
        ioExecutor.queue.sync {
            _ = store.save(snapshot)
        }
    }

    private func mapUnavailableReason(_ error: LinkedFileError) -> LinkedFileUnavailableReason {
        switch error {
        case .fileMovedToTrash:
            return .movedToTrash
        case .fileMissing, .bookmarkResolutionFailed:
            return .missing
        case .fileOfflineInCloud:
            return .offline
        case .permissionDenied:
            return .permissionDenied
        case .readOnlyFile:
            return .readOnly
        case .fileTooLarge:
            return .fileTooLarge
        case .invalidTextEncoding:
            return .decodeError
        case .unsupportedFileType, .nonRegularOrUnsafeFile, .selfLinkForbidden:
            return .unsafeFile
        case .insufficientDiskSpace, .writeFailed, .bookmarkCreationFailed, .duplicateTarget, .conflictDetected:
            return .writeError
        }
    }
}
