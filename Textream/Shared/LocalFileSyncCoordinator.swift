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
//  - Remote CloudKit / LAN merges NEVER trigger automatic disk write-back (S-6).
//  - Never writes stale pre-`await` record snapshots back into `recordsByID`.
//

import Foundation
import Observation
import os
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Watcher Protocol & Actor Handle

nonisolated enum LocalFileWatchEvent: Equatable, Sendable {
    case contentChanged
    case inodeReplacedOrRemoved
}

nonisolated enum LinkedFileDeferralReason: Hashable, Sendable {
    case prompterSession
    case dictation
    case tableRead
    case imeComposition
    case expandedDraft
    case manual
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
/// guaranteed `close(fd)` solely inside `setCancelHandler`, awaited close completion
/// in `stop()` (`0xdead10cc` safe), weak source capture (zero retain cycle),
/// balanced security-scoped resource lease + `deinit` fallback, and trailing debounce
/// + max-wait coalescing.
actor LocalFileWatchHandle: LocalFileWatchHandling {
    private static let watcherQueue = DispatchQueue(
        label: "com.playbookmedia.dante.localfilesync.watcher",
        qos: .utility
    )

    private var source: DispatchSourceFileSystemObject?
    private var scopedURL: URL?
    private var didStartScopedAccess = false
    private var isStopped = false
    private var cancelContinuations: [CheckedContinuation<Void, Never>] = []
    private var hasCompletedCancelClose = false
    private var debounceTask: Task<Void, Never>?
    private var firstPendingEventAt: ContinuousClock.Instant?
    private var pendingInodeReplaced = false
    private var debounceDuration: Duration = .milliseconds(150)
    private var maxWaitDuration: Duration = .milliseconds(450)
    private var eventCallback: (@Sendable (LocalFileWatchEvent) -> Void)?

    init() {}

    deinit {
        debounceTask?.cancel()
        if let activeSource = source {
            activeSource.cancel()
        }
        if didStartScopedAccess, let url = scopedURL {
            url.stopAccessingSecurityScopedResource()
        }
    }

    func start(
        url: URL,
        debounce: Duration,
        maxWait: Duration,
        onEvent: @escaping @Sendable (LocalFileWatchEvent) -> Void
    ) -> Bool {
        guard !isStopped, source == nil else { return false }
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
        dispatchSource.setCancelHandler { [weak self] in
            Darwin.close(fd)
            guard let self else { return }
            Task {
                await self.markCancelCloseCompleted()
            }
        }

        // Capture dispatchSource weakly to avoid a retain cycle (SCC-6).
        dispatchSource.setEventHandler { [weak self, weak dispatchSource] in
            guard let dispatchSource else { return }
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
        self.hasCompletedCancelClose = false
        dispatchSource.resume()
        return true
    }

    func stop() async {
        if isStopped {
            if !hasCompletedCancelClose {
                await withCheckedContinuation { continuation in
                    if hasCompletedCancelClose {
                        continuation.resume()
                    } else {
                        cancelContinuations.append(continuation)
                    }
                }
            }
            return
        }
        isStopped = true
        debounceTask?.cancel()
        debounceTask = nil
        firstPendingEventAt = nil
        eventCallback = nil

        if let activeSource = source {
            source = nil
            activeSource.cancel()
            if !hasCompletedCancelClose {
                await withCheckedContinuation { continuation in
                    if hasCompletedCancelClose {
                        continuation.resume()
                    } else {
                        cancelContinuations.append(continuation)
                    }
                }
            }
        } else {
            hasCompletedCancelClose = true
        }

        if didStartScopedAccess, let url = scopedURL {
            didStartScopedAccess = false
            scopedURL = nil
            url.stopAccessingSecurityScopedResource()
        }
    }

    private func markCancelCloseCompleted() {
        hasCompletedCancelClose = true
        let waiting = cancelContinuations
        cancelContinuations.removeAll()
        for continuation in waiting {
            continuation.resume()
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
        #if os(iOS)
        return await CompositeLocalFileWatchHandle.makeDefaultIOSWatcher(
            url: url,
            debounce: debounce,
            maxWait: maxWait,
            onEvent: onEvent
        )
        #else
        let handle = LocalFileWatchHandle()
        let started = await handle.start(url: url, debounce: debounce, maxWait: maxWait, onEvent: onEvent)
        return started ? handle : nil
        #endif
    }
}

// MARK: - NSFilePresenter File Provider Sync Bridge (iOS File Providers & Cross-Platform Tests)

/// Non-Sendable Obj-C `NSFilePresenter` proxy owned exclusively by `LocalFilePresenterHandle`.
/// Uses `OSAllocatedUnfairLock` for thread-safe internal coordination with zero `@unchecked Sendable`.
private nonisolated final class LinkedFilePresenterProxy: NSObject, NSFilePresenter {
    private struct ProxyState: Sendable {
        var url: URL?
        var isRelinquishedToWriter = false
        var isStopped = false
        var onEvent: (@Sendable (LocalFileWatchEvent) -> Void)?
    }

    private let state: OSAllocatedUnfairLock<ProxyState>
    private let presenterQueue: OperationQueue

    nonisolated init(
        url: URL,
        onEvent: @escaping @Sendable (LocalFileWatchEvent) -> Void
    ) {
        self.state = OSAllocatedUnfairLock(
            initialState: ProxyState(url: url, isRelinquishedToWriter: false, isStopped: false, onEvent: onEvent)
        )
        let q = OperationQueue()
        q.name = "com.playbookmedia.dante.localfilesync.presenter"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .utility
        self.presenterQueue = q
        super.init()
    }

    nonisolated var presentedItemURL: URL? {
        state.withLock { $0.url }
    }

    nonisolated var presentedItemOperationQueue: OperationQueue {
        presenterQueue
    }

    nonisolated func invalidate() {
        state.withLock {
            $0.isStopped = true
            $0.onEvent = nil
            $0.url = nil
        }
        presenterQueue.cancelAllOperations()
    }

    private nonisolated static func dispatchContentChange(
        using state: OSAllocatedUnfairLock<ProxyState>
    ) {
        let callback: (@Sendable (LocalFileWatchEvent) -> Void)? = state.withLock { s in
            guard !s.isStopped, !s.isRelinquishedToWriter else { return nil }
            return s.onEvent
        }
        callback?(.contentChanged)
    }

    nonisolated func presentedItemDidChange() {
        Self.dispatchContentChange(using: state)
    }

    nonisolated func presentedItemDidMove(to newURL: URL) {
        let callback: (@Sendable (LocalFileWatchEvent) -> Void)? = state.withLock { s in
            guard !s.isStopped else { return nil }
            s.url = newURL
            return s.onEvent
        }
        callback?(.inodeReplacedOrRemoved)
    }

    nonisolated func accommodatePresentedItemDeletion(
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
        let callback: (@Sendable (LocalFileWatchEvent) -> Void)? = state.withLock { s in
            guard !s.isStopped else { return nil }
            return s.onEvent
        }
        // Always complete deletion accommodation immediately so iCloud / File Provider never deadlocks.
        completionHandler(nil)
        callback?(.inodeReplacedOrRemoved)
    }

    nonisolated func presentedItemDidChangeUbiquityAttributes(_ attributes: Set<URLResourceKey>) {
        Self.dispatchContentChange(using: state)
    }

    nonisolated func simulateRelinquishToWriterForTesting(
        triggerChangeDuringWrite: Bool,
        duringWrite: (@Sendable () -> Void)?
    ) {
        let lock = state
        relinquishPresentedItem { reacquire in
            if triggerChangeDuringWrite {
                Self.dispatchContentChange(using: lock)
            }
            duringWrite?()
            reacquire?()
        }
    }

    nonisolated func relinquishPresentedItem(
        toWriter writer: @escaping @Sendable ((@Sendable () -> Void)?) -> Void
    ) {
        let lock = state
        lock.withLock { $0.isRelinquishedToWriter = true }
        writer {
            let callback: (@Sendable (LocalFileWatchEvent) -> Void)? = lock.withLock { s in
                s.isRelinquishedToWriter = false
                guard !s.isStopped else { return nil }
                return s.onEvent
            }
            callback?(.contentChanged)
        }
    }
}

/// Actor-isolated `NSFilePresenter` lifecycle handle for iOS File Providers (iCloud Drive,
/// Obsidian Mobile, Working Copy, Dropbox) with debounced/coalesced event delivery and
/// guaranteed `NSFileCoordinator.removeFilePresenter` cleanup on `stop()` (`0xdead10cc`-safe).
actor LocalFilePresenterHandle: LocalFileWatchHandling {
    /// Accessed exclusively from actor-isolated methods and from `deinit` once no other references exist.
    nonisolated(unsafe) private var proxy: LinkedFilePresenterProxy?
    private var scopedURL: URL?
    private var didStartScopedAccess = false
    private var isRegistered = false
    private var isStopped = false
    private var debounceTask: Task<Void, Never>?
    private var firstPendingEventAt: ContinuousClock.Instant?
    private var pendingInodeReplaced = false
    private var debounceDuration: Duration = .milliseconds(150)
    private var maxWaitDuration: Duration = .milliseconds(450)
    private var eventCallback: (@Sendable (LocalFileWatchEvent) -> Void)?

    init() {}

    deinit {
        debounceTask?.cancel()
        if let activeProxy = proxy {
            if isRegistered {
                NSFileCoordinator.removeFilePresenter(activeProxy)
            }
            activeProxy.invalidate()
        }
        if didStartScopedAccess, let url = scopedURL {
            url.stopAccessingSecurityScopedResource()
        }
    }

    var isActivelyRegistered: Bool {
        isRegistered && !isStopped
    }

    var currentPresentedURL: URL? {
        proxy?.presentedItemURL
    }

    @discardableResult
    func start(
        url: URL,
        debounce: Duration,
        maxWait: Duration,
        registerWithCoordinator: Bool = true,
        onEvent: @escaping @Sendable (LocalFileWatchEvent) -> Void
    ) -> Bool {
        guard !isStopped, proxy == nil else { return false }
        debounceDuration = debounce
        maxWaitDuration = maxWait
        eventCallback = onEvent

        let startedScope = url.startAccessingSecurityScopedResource()
        scopedURL = url
        didStartScopedAccess = startedScope

        let createdProxy = LinkedFilePresenterProxy(url: url) { [weak self] rawEvent in
            Task { [weak self] in
                await self?.enqueueRawEvent(rawEvent)
            }
        }
        proxy = createdProxy
        if registerWithCoordinator {
            NSFileCoordinator.addFilePresenter(createdProxy)
            isRegistered = true
        }
        return true
    }

    func stop() async {
        guard !isStopped else { return }
        isStopped = true
        debounceTask?.cancel()
        debounceTask = nil
        firstPendingEventAt = nil
        pendingInodeReplaced = false
        eventCallback = nil

        if let activeProxy = proxy {
            if isRegistered {
                NSFileCoordinator.removeFilePresenter(activeProxy)
                isRegistered = false
            }
            activeProxy.invalidate()
            proxy = nil
        }

        if didStartScopedAccess, let url = scopedURL {
            url.stopAccessingSecurityScopedResource()
        }
        didStartScopedAccess = false
        scopedURL = nil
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

    // MARK: Deterministic Test Hooks (Exercise Real NSFilePresenter Methods)

    func triggerPresentedItemDidChangeForTesting() {
        proxy?.presentedItemDidChange()
    }

    func triggerPresentedItemDidMoveForTesting(to newURL: URL) {
        proxy?.presentedItemDidMove(to: newURL)
    }

    func triggerAccommodateDeletionForTesting() async -> Error? {
        guard let activeProxy = proxy else { return nil }
        return await withCheckedContinuation { continuation in
            activeProxy.accommodatePresentedItemDeletion { error in
                continuation.resume(returning: error)
            }
        }
    }

    func triggerRelinquishToWriterForTesting(
        triggerChangeDuringWrite: Bool = true,
        duringWrite: (@Sendable () -> Void)? = nil
    ) async {
        guard let activeProxy = proxy else { return }
        activeProxy.simulateRelinquishToWriterForTesting(
            triggerChangeDuringWrite: triggerChangeDuringWrite,
            duringWrite: duringWrite
        )
    }
}

/// Pairs local `DispatchSourceFileSystemObject` (`LocalFileWatchHandle`) with `NSFilePresenter`
/// (`LocalFilePresenterHandle`) on iOS so both local edits and File Provider push updates work seamlessly.
actor CompositeLocalFileWatchHandle: LocalFileWatchHandling {
    private var children: [any LocalFileWatchHandling]

    init(children: [any LocalFileWatchHandling]) {
        self.children = children
    }

    func stop() async {
        let current = children
        children = []
        for child in current {
            await child.stop()
        }
    }

    nonisolated static func makeDefaultIOSWatcher(
        url: URL,
        debounce: Duration,
        maxWait: Duration,
        onEvent: @escaping @Sendable (LocalFileWatchEvent) -> Void
    ) async -> (any LocalFileWatchHandling)? {
        var handles: [any LocalFileWatchHandling] = []

        let kqueue = LocalFileWatchHandle()
        if await kqueue.start(url: url, debounce: debounce, maxWait: maxWait, onEvent: onEvent) {
            handles.append(kqueue)
        }

        let presenter = LocalFilePresenterHandle()
        if await presenter.start(url: url, debounce: debounce, maxWait: maxWait, onEvent: onEvent) {
            handles.append(presenter)
        }

        guard !handles.isEmpty else { return nil }
        return CompositeLocalFileWatchHandle(children: handles)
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

    /// Runs a bounded synchronous flush on the background queue with a hard timeout
    /// so closing a window or quitting never hangs forever on a stalled SMB/iCloud mount.
    nonisolated func runBoundedSync(timeoutSeconds: TimeInterval, _ work: @escaping @Sendable () -> Void) {
        let semaphore = DispatchSemaphore(value: 0)
        queue.async {
            work()
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + timeoutSeconds)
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
    let splitOnHeadings: Bool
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
    var splitOnHeadings: Bool
    var status: LinkedFileSyncStatus
    var isDeferredDuringSession: Bool = false
    var lastReloadNotice: String? = nil

    init(record: LinkedScriptFileRecord, status: LinkedFileSyncStatus) {
        self.scriptID = record.scriptID
        self.displayFileName = record.displayFileName
        self.parentDisplay = record.lastKnownParentDisplay
        self.writeBackEnabled = record.writeBackEnabled
        self.splitOnHeadings = record.splitOnHeadings
        self.status = status
    }

    var presentation: LinkedFilePresentationState {
        LinkedFilePresentationState(
            scriptID: scriptID,
            displayFileName: displayFileName,
            parentDisplay: parentDisplay,
            writeBackEnabled: writeBackEnabled,
            splitOnHeadings: splitOnHeadings,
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

    /// Reason-keyed deferral set so `RootView`, `ExpandedScriptEditor`, and `ContentView`
    /// compose cleanly without clobbering each other's deferral state (UI-1 / PR-8).
    @ObservationIgnored private var activeDeferralReasons: Set<LinkedFileDeferralReason> = []

    var isDeferringExternalReloads: Bool {
        get { !activeDeferralReasons.isEmpty }
        set { setDeferralReason(.manual, active: newValue) }
    }

    func setDeferralReason(_ reason: LinkedFileDeferralReason, active: Bool) {
        let wasDeferring = !activeDeferralReasons.isEmpty
        if active {
            activeDeferralReasons.insert(reason)
        } else {
            activeDeferralReasons.remove(reason)
        }
        let isNowDeferring = !activeDeferralReasons.isEmpty
        if wasDeferring && !isNowDeferring {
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
    @ObservationIgnored private var activeSwitchTask: Task<Void, Never>?
    @ObservationIgnored private var activeWatcher: (any LocalFileWatchHandling)?
    @ObservationIgnored private var activeWatchedURL: URL?
    @ObservationIgnored private var activeWatchedScriptID: UUID?
    @ObservationIgnored private var watcherGeneration: UInt64 = 0

    /// One-shot echo hash consumed on the next reconcile after our own write (never left stale!).
    @ObservationIgnored private var inFlightWriteHashByID: [UUID: String] = [:]
    /// Scripts with intentional local edits awaiting write-back (used by quit flush).
    @ObservationIgnored private var pendingDirtyWriteScriptIDs: Set<UUID> = []
    /// Scripts diverged via remote CloudKit/LAN merge — NEVER auto-written back (Security S-6).
    @ObservationIgnored private var remoteDivergedScriptIDs: Set<UUID> = []
    @ObservationIgnored private var writeBackTasksByID: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var serializedOpTailByID: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var serializedOpTokenByID: [UUID: UUID] = [:]
    @ObservationIgnored private var deferredReloadScriptIDs: Set<UUID> = []
    @ObservationIgnored private var pendingReprojectScriptIDs: Set<UUID> = []
    @ObservationIgnored private var isInBackground = false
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
        isInBackground = false
        let previousID = activeScriptID
        let alreadyActiveAndWatched = (previousID == scriptID)
            && (scriptID == nil || !isLinked(scriptID!) || activeWatcher != nil)
        guard !alreadyActiveAndWatched else { return }

        activeScriptID = scriptID

        // Flush pending local write-back when switching away from a previous linked script.
        if let prev = previousID,
           prev != scriptID,
           (writeBackTasksByID[prev] != nil || pendingDirtyWriteScriptIDs.contains(prev)),
           !remoteDivergedScriptIDs.contains(prev) {
            writeBackTasksByID[prev]?.cancel()
            writeBackTasksByID.removeValue(forKey: prev)
            enqueueSerialized(for: prev) { [weak self] in
                await self?.performWriteBack(for: prev, forceOverwrite: false)
            }
        }

        // Cancel any previous in-flight script switch task so rapid switches never race (RC-8).
        activeSwitchTask?.cancel()
        activeSwitchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.detachActiveWatcher()
            guard !Task.isCancelled,
                  let nextID = self.activeScriptID,
                  nextID == scriptID,
                  self.recordsByID[nextID] != nil else {
                return
            }
            self.enqueueSerialized(for: nextID) { [weak self] in
                await self?.reconcileActiveFile(for: nextID, reattachWatcherFirst: true, isUserRetry: false)
            }
        }
    }

    func recheckActiveLink() {
        isInBackground = false
        guard let scriptID = activeScriptID, recordsByID[scriptID] != nil else { return }
        let needsWatcher = (activeWatcher == nil || activeWatchedScriptID != scriptID)
        enqueueSerialized(for: scriptID) { [weak self] in
            await self?.reconcileActiveFile(for: scriptID, reattachWatcherFirst: needsWatcher, isUserRetry: false)
        }
    }

    func recheckActiveLinkAndWait() async {
        isInBackground = false
        guard let scriptID = activeScriptID, recordsByID[scriptID] != nil else { return }
        let needsWatcher = (activeWatcher == nil || activeWatchedScriptID != scriptID)
        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            await self?.reconcileActiveFile(for: scriptID, reattachWatcherFirst: needsWatcher, isUserRetry: false)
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
        splitOnHeadings: Bool = false,
        initialMode: LinkedFileInitialMode = .loadFromDisk,
        preInspected: LinkedFileCandidateInspection? = nil
    ) async throws -> LinkedScriptFileRecord {
        isInBackground = false
        var result: Result<LinkedScriptFileRecord, Error> = .failure(LinkedFileError.fileMissing)
        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            guard let self else { return }
            do {
                let record = try await self.performLinkScript(
                    scriptID,
                    to: url,
                    writeBackEnabled: writeBackEnabled,
                    splitOnHeadings: splitOnHeadings,
                    initialMode: initialMode,
                    preInspected: preInspected
                )
                result = .success(record)
            } catch {
                result = .failure(error)
            }
        }
        return try result.get()
    }

    private func performLinkScript(
        _ scriptID: UUID,
        to url: URL,
        writeBackEnabled: Bool,
        splitOnHeadings: Bool,
        initialMode: LinkedFileInitialMode,
        preInspected: LinkedFileCandidateInspection?
    ) async throws -> LinkedScriptFileRecord {
        let inspection: LinkedFileCandidateInspection
        if let preInspected, preInspected.url == url {
            let dup = existingScriptIDLinked(
                toCanonicalFileID: preInspected.canonicalFileID,
                excluding: scriptID
            )
            if let dup {
                throw LinkedFileError.duplicateTarget(existingScriptID: dup)
            }
            inspection = preInspected
        } else {
            let fresh = try await inspectCandidateFile(at: url, excludingScriptID: scriptID)
            if let dup = fresh.existingLinkedScriptID {
                throw LinkedFileError.duplicateTarget(existingScriptID: dup)
            }
            inspection = fresh
        }

        let io = fileIO
        let now = Date()
        let finalDiskHash: String
        let finalLocalHash: String
        let finalCanonicalID: String
        let bookmarkData: Data

        switch initialMode {
        case .loadFromDisk:
            bookmarkData = try await ioExecutor.runThrowing {
                try io.createBookmark(for: url)
            }
            let projected = LinkedMarkdownCodec.projectBodyToPages(
                inspection.body,
                splitOnHeadings: splitOnHeadings
            )
            host?.applyExternalLinkedFileUpdate(
                scriptID: scriptID,
                pages: projected.pages,
                pageTitles: projected.pageTitles ?? []
            )
            finalDiskHash = inspection.diskHash
            finalLocalHash = LinkedMarkdownCodec.localPagesHash(pages: projected.pages)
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
            // Create bookmark AFTER write so atomic replacement never stores a stale inode bookmark (SCC-10).
            bookmarkData = try await ioExecutor.runThrowing {
                try io.createBookmark(for: url)
            }
            finalDiskHash = writeRes.newDiskHash
            finalLocalHash = LinkedMarkdownCodec.localPagesHash(pages: localPages)
            finalCanonicalID = writeRes.stat.canonicalID
        }

        inFlightWriteHashByID.removeValue(forKey: scriptID)
        pendingDirtyWriteScriptIDs.remove(scriptID)
        remoteDivergedScriptIDs.remove(scriptID)
        deferredReloadScriptIDs.remove(scriptID)
        pendingReprojectScriptIDs.remove(scriptID)

        let record = LinkedScriptFileRecord(
            scriptID: scriptID,
            bookmarkData: bookmarkData,
            displayFileName: inspection.displayFileName,
            lastKnownParentDisplay: inspection.parentDisplay,
            writeBackEnabled: writeBackEnabled,
            splitOnHeadings: splitOnHeadings,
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
            existingState.splitOnHeadings = record.splitOnHeadings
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
        isInBackground = false
        var result: Result<Void, Error> = .success(())
        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            guard let self else { return }
            do {
                try await self.performRelocateLink(for: scriptID, to: newURL)
            } catch {
                result = .failure(error)
            }
        }
        try result.get()
    }

    private func performRelocateLink(for scriptID: UUID, to newURL: URL) async throws {
        guard recordsByID[scriptID] != nil else {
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

        // Re-fetch latest record AFTER await so concurrent toggles/unlinks are never clobbered (PR-3).
        guard var latest = recordsByID[scriptID] else { return }

        writeBackTasksByID[scriptID]?.cancel()
        writeBackTasksByID.removeValue(forKey: scriptID)
        inFlightWriteHashByID.removeValue(forKey: scriptID)
        pendingDirtyWriteScriptIDs.remove(scriptID)
        remoteDivergedScriptIDs.remove(scriptID)
        deferredReloadScriptIDs.remove(scriptID)
        pendingReprojectScriptIDs.remove(scriptID)

        latest.bookmarkData = bookmarkData
        latest.displayFileName = inspection.displayFileName
        latest.lastKnownParentDisplay = inspection.parentDisplay
        latest.canonicalFileID = inspection.canonicalFileID

        let localPages = host?.currentScriptContent(for: scriptID)?.pages ?? [""]
        let localHash = LinkedMarkdownCodec.localPagesHash(pages: localPages)
        let matchesDiskBody: Bool
        if localHash == inspection.bodyHash {
            matchesDiskBody = true
        } else if latest.splitOnHeadings {
            let projectedRelocatePages = LinkedMarkdownCodec.projectBodyToPages(
                inspection.body,
                splitOnHeadings: true
            ).pages
            matchesDiskBody = (localHash == LinkedMarkdownCodec.localPagesHash(pages: projectedRelocatePages))
        } else {
            matchesDiskBody = false
        }

        let nextStatus: LinkedFileSyncStatus
        if matchesDiskBody {
            let now = Date()
            latest.lastSyncedDiskHash = inspection.diskHash
            latest.lastSyncedLocalHash = localHash
            latest.lastSyncedAt = now
            nextStatus = .synced(lastSyncedAt: now)
        } else {
            let localWordCount = ScriptMetrics.measure(pages: localPages).spokenWordCount
            let modDate = await ioExecutor.run {
                (try? io.probeFile(at: newURL))?.stat.modifiedAt
            }
            // Re-verify still linked after probe await.
            guard var refreshed = recordsByID[scriptID] else { return }
            refreshed.bookmarkData = latest.bookmarkData
            refreshed.displayFileName = latest.displayFileName
            refreshed.lastKnownParentDisplay = latest.lastKnownParentDisplay
            refreshed.canonicalFileID = latest.canonicalFileID
            latest = refreshed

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

        recordsByID[scriptID] = latest
        updateViewState(for: scriptID, record: latest, status: nextStatus)
        persistSidecar(immediate: true)

        if activeScriptID == scriptID {
            await attachWatcher(for: scriptID, url: newURL)
        }
    }

    func linkedFileDisplayName(for scriptID: UUID) -> String? {
        recordsByID[scriptID]?.displayFileName
    }

    func unlinkScript(_ scriptID: UUID, flushPendingWrite: Bool = true) async {
        // Cancel pending debounce first, then serialize behind any in-flight op so
        // a finishing read/write can never resurrect the unlinked record (PR-3 / SCC-5).
        let hadPendingLocalWrite = flushPendingWrite
            && (writeBackTasksByID[scriptID] != nil || pendingDirtyWriteScriptIDs.contains(scriptID))
            && !remoteDivergedScriptIDs.contains(scriptID)
        writeBackTasksByID[scriptID]?.cancel()
        writeBackTasksByID.removeValue(forKey: scriptID)

        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            guard let self else { return }
            if flushPendingWrite,
               let record = self.recordsByID[scriptID],
               record.writeBackEnabled,
               hadPendingLocalWrite,
               let status = self.viewStatesByID[scriptID]?.status,
               !status.isConflict && !status.isUnavailable {
                await self.performWriteBack(for: scriptID, forceOverwrite: false)
            }

            self.deferredReloadScriptIDs.remove(scriptID)
            self.pendingReprojectScriptIDs.remove(scriptID)
            self.inFlightWriteHashByID.removeValue(forKey: scriptID)
            self.pendingDirtyWriteScriptIDs.remove(scriptID)
            self.remoteDivergedScriptIDs.remove(scriptID)
            self.reloadToastTasksByID[scriptID]?.cancel()
            self.reloadToastTasksByID.removeValue(forKey: scriptID)

            if self.activeWatchedScriptID == scriptID {
                await self.detachActiveWatcher()
            }

            self.recordsByID.removeValue(forKey: scriptID)
            self.viewStatesByID.removeValue(forKey: scriptID)
            self.linkedScriptIDs.remove(scriptID)
            await self.flushSidecarAsync()
        }
        if recordsByID[scriptID] == nil && serializedOpTokenByID[scriptID] == nil {
            serializedOpTailByID.removeValue(forKey: scriptID)
        }
    }

    func setWriteBackEnabled(_ enabled: Bool, for scriptID: UUID) {
        guard var record = recordsByID[scriptID], record.writeBackEnabled != enabled else { return }

        let shouldFlushBeforeDisable = !enabled
            && (writeBackTasksByID[scriptID] != nil || pendingDirtyWriteScriptIDs.contains(scriptID))
            && !remoteDivergedScriptIDs.contains(scriptID)

        if shouldFlushBeforeDisable {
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

        // Only auto-write pending LOCAL edits when enabling Two-Way — never auto-write remote merges (S-6).
        if enabled,
           !remoteDivergedScriptIDs.contains(scriptID),
           let status = viewStatesByID[scriptID]?.status,
           case .localChangesPending = status {
            pendingDirtyWriteScriptIDs.insert(scriptID)
            enqueueSerialized(for: scriptID) { [weak self] in
                await self?.performWriteBack(for: scriptID, forceOverwrite: false)
            }
        }
    }

    /// Toggles opt-in `# Heading` multi-page split mode for a linked script.
    /// Re-projects in-memory pages without modifying disk or spuriously dirtying a synced file.
    /// When deferred during an active session, preserves `lastSyncedLocalHash` until re-projection applies.
    func setSplitOnHeadings(_ enabled: Bool, for scriptID: UUID) {
        guard var record = recordsByID[scriptID], record.splitOnHeadings != enabled else { return }

        record.splitOnHeadings = enabled
        let shouldDefer = isDeferringExternalReloads && (scriptID == activeScriptID)

        if !shouldDefer {
            let currentPages = host?.currentScriptContent(for: scriptID)?.pages ?? [""]
            let wasCleanlySynced: Bool
            if let status = viewStatesByID[scriptID]?.status, case .synced = status {
                wasCleanlySynced = LinkedMarkdownCodec.localPagesHash(pages: currentPages) == record.lastSyncedLocalHash
            } else {
                wasCleanlySynced = false
            }

            let canonical = LinkedMarkdownCodec.canonicalBody(fromPages: currentPages)
            let projected = LinkedMarkdownCodec.projectBodyToPages(canonical, splitOnHeadings: enabled)
            if wasCleanlySynced {
                record.lastSyncedLocalHash = LinkedMarkdownCodec.localPagesHash(pages: projected.pages)
            }
            recordsByID[scriptID] = record
            viewStatesByID[scriptID]?.splitOnHeadings = enabled
            pendingReprojectScriptIDs.remove(scriptID)
            persistSidecar(immediate: true)

            host?.applyExternalLinkedFileUpdate(
                scriptID: scriptID,
                pages: projected.pages,
                pageTitles: projected.pageTitles ?? []
            )
        } else {
            recordsByID[scriptID] = record
            viewStatesByID[scriptID]?.splitOnHeadings = enabled
            pendingReprojectScriptIDs.insert(scriptID)
            viewStatesByID[scriptID]?.isDeferredDuringSession = true
            persistSidecar(immediate: true)
        }
    }

    /// Loads an on-demand bounded line-by-line conflict diff snapshot off `@MainActor`
    /// (and computes the diff off the serial `ioExecutor` queue so large diffs never block I/O)
    /// without retaining multi-megabyte document strings in persistent view state.
    func loadConflictDiffSnapshot(
        for scriptID: UUID,
        localPagesOverride: [String]? = nil
    ) async -> LinkedFileConflictDiffSnapshot? {
        guard let record = recordsByID[scriptID] else { return nil }
        let localPages = localPagesOverride ?? host?.currentScriptContent(for: scriptID)?.pages ?? [""]
        let displayName = record.displayFileName
        let bookmark = record.bookmarkData
        let io = fileIO

        let readResult: LinkedFileReadResult? = await ioExecutor.run {
            guard let resolved = try? io.resolveBookmark(bookmark),
                  let res = try? io.readFile(at: resolved.url, previouslyNonEmpty: false) else {
                return nil
            }
            return res
        }
        guard let readResult else { return nil }

        let diskBody = readResult.document.body
        let diskHash = readResult.document.diskHash
        let diskModifiedAt = readResult.stat.modifiedAt
        return await Task.detached(priority: .userInitiated) {
            LinkedScriptDiffEngine.makeSnapshot(
                scriptID: scriptID,
                displayFileName: displayName,
                localPages: localPages,
                diskBody: diskBody,
                diskHash: diskHash,
                diskModifiedAt: diskModifiedAt
            )
        }.value
    }

    // MARK: - Local Edit Notification (Strictly O(1) Hot Path)

    func notifyLocalEdit(scriptID: UUID) {
        guard let record = recordsByID[scriptID] else { return }

        // Intentional local edit clears any prior remote-merge block.
        remoteDivergedScriptIDs.remove(scriptID)

        if let currentStatus = viewStatesByID[scriptID]?.status,
           currentStatus.isConflict {
            return
        }

        if !record.writeBackEnabled {
            if let state = viewStatesByID[scriptID], !state.status.isUnavailable {
                setStatus(.localChangesPending, for: scriptID)
            }
            return
        }

        // O(1): Pass only scriptID; pull latest pages once when the debounce fires.
        pendingDirtyWriteScriptIDs.insert(scriptID)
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

    /// Synchronously cancels any pending debounced write-back for `scriptID` so a rapid delete-then-quit
    /// never flushes deleted script content back to disk before async `unlinkScript` finishes (`SEC-P2-3`).
    func cancelPendingWriteBack(for scriptID: UUID) {
        writeBackTasksByID[scriptID]?.cancel()
        writeBackTasksByID.removeValue(forKey: scriptID)
        pendingDirtyWriteScriptIDs.remove(scriptID)
    }

    // MARK: - CloudKit / LAN Remote Merge Hook (NEVER Auto-Writes Back — Security S-6)

    func handleLibraryScriptsMerged(liveScriptIDs: Set<UUID>, changedScriptIDs: Set<UUID>) {
        // 1. Clean up links for any script soft-deleted or hard-deleted remotely (never touching disk).
        let deletedLinkedIDs = recordsByID.keys.filter { !liveScriptIDs.contains($0) }
        for deletedID in deletedLinkedIDs {
            writeBackTasksByID[deletedID]?.cancel()
            writeBackTasksByID.removeValue(forKey: deletedID)
            reloadToastTasksByID[deletedID]?.cancel()
            reloadToastTasksByID.removeValue(forKey: deletedID)
            deferredReloadScriptIDs.remove(deletedID)
            pendingReprojectScriptIDs.remove(deletedID)
            inFlightWriteHashByID.removeValue(forKey: deletedID)
            pendingDirtyWriteScriptIDs.remove(deletedID)
            remoteDivergedScriptIDs.remove(deletedID)
            recordsByID.removeValue(forKey: deletedID)
            viewStatesByID.removeValue(forKey: deletedID)
            linkedScriptIDs.remove(deletedID)
            serializedOpTailByID.removeValue(forKey: deletedID)
            serializedOpTokenByID.removeValue(forKey: deletedID)
            if activeWatchedScriptID == deletedID {
                Task { @MainActor [weak self] in
                    await self?.detachActiveWatcherIfMatching(deletedID)
                }
            }
        }
        if !deletedLinkedIDs.isEmpty {
            persistSidecar(immediate: true)
        }

        // 2. For linked scripts edited remotely via CloudKit/LAN: NEVER auto-write back!
        // Mark remote-diverged so user explicitly chooses Write to File or Reload from File.
        for changedID in changedScriptIDs {
            guard let record = recordsByID[changedID],
                  let pages = host?.currentScriptContent(for: changedID)?.pages else { continue }
            writeBackTasksByID[changedID]?.cancel()
            writeBackTasksByID.removeValue(forKey: changedID)
            pendingDirtyWriteScriptIDs.remove(changedID)
            inFlightWriteHashByID.removeValue(forKey: changedID)
            let localHash = LinkedMarkdownCodec.localPagesHash(pages: pages)
            if localHash != record.lastSyncedLocalHash {
                remoteDivergedScriptIDs.insert(changedID)
                if let state = viewStatesByID[changedID], !state.status.isConflict && !state.status.isUnavailable {
                    setStatus(.localChangesPending, for: changedID)
                }
                if changedID == activeScriptID {
                    enqueueSerialized(for: changedID) { [weak self] in
                        await self?.reconcileActiveFile(for: changedID, reattachWatcherFirst: false, isUserRetry: false)
                    }
                }
            }
        }
    }

    // MARK: - Explicit Manual Actions & Conflict Resolution

    func reloadFromDiskNow(for scriptID: UUID) async {
        isInBackground = false
        guard recordsByID[scriptID] != nil else { return }
        writeBackTasksByID[scriptID]?.cancel()
        writeBackTasksByID.removeValue(forKey: scriptID)
        pendingDirtyWriteScriptIDs.remove(scriptID)
        remoteDivergedScriptIDs.remove(scriptID)
        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            await self?.forceReloadFromDisk(for: scriptID)
        }
    }

    func writeToDiskNow(for scriptID: UUID) async {
        guard recordsByID[scriptID] != nil else { return }
        writeBackTasksByID[scriptID]?.cancel()
        writeBackTasksByID.removeValue(forKey: scriptID)
        remoteDivergedScriptIDs.remove(scriptID)
        pendingDirtyWriteScriptIDs.insert(scriptID)
        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            await self?.performWriteBack(for: scriptID, forceOverwrite: false)
        }
    }

    func resolveConflictUseExternal(for scriptID: UUID) async {
        isInBackground = false
        guard recordsByID[scriptID] != nil else { return }
        writeBackTasksByID[scriptID]?.cancel()
        writeBackTasksByID.removeValue(forKey: scriptID)
        pendingDirtyWriteScriptIDs.remove(scriptID)
        remoteDivergedScriptIDs.remove(scriptID)
        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            await self?.forceReloadFromDisk(for: scriptID)
        }
    }

    func resolveConflictKeepLocal(for scriptID: UUID) async {
        guard recordsByID[scriptID] != nil else { return }
        writeBackTasksByID[scriptID]?.cancel()
        writeBackTasksByID.removeValue(forKey: scriptID)
        remoteDivergedScriptIDs.remove(scriptID)
        pendingDirtyWriteScriptIDs.insert(scriptID)
        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            await self?.performWriteBack(for: scriptID, forceOverwrite: true)
        }
    }

    func retryLink(for scriptID: UUID) async {
        isInBackground = false
        guard recordsByID[scriptID] != nil else { return }
        await enqueueSerializedAndWait(for: scriptID) { [weak self] in
            await self?.reconcileActiveFile(for: scriptID, reattachWatcherFirst: true, isUserRetry: true)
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
        let candidateIDs = Set(writeBackTasksByID.keys).union(pendingDirtyWriteScriptIDs)
        for id in candidateIDs where !remoteDivergedScriptIDs.contains(id) {
            writeBackTasksByID[id]?.cancel()
            writeBackTasksByID.removeValue(forKey: id)
            await enqueueSerializedAndWait(for: id) { [weak self] in
                await self?.performWriteBack(for: id, forceOverwrite: false)
            }
        }
        let tails = Array(serializedOpTailByID.values)
        for tail in tails {
            await tail.value
        }
        await flushSidecarAsync()
    }

    /// Bounded synchronous flush for macOS termination / window close (never blocks
    /// indefinitely on a stalled SMB/iCloud mount; never auto-writes remote merges).
    func flushPendingWriteBacksSynchronouslyForTermination() {
        let candidateIDs = Set(writeBackTasksByID.keys).union(pendingDirtyWriteScriptIDs)
        var dirtyJobs: [(UUID, LinkedScriptFileRecord, [String])] = []
        for id in candidateIDs {
            writeBackTasksByID[id]?.cancel()
            writeBackTasksByID.removeValue(forKey: id)
            guard !remoteDivergedScriptIDs.contains(id),
                  let record = recordsByID[id],
                  record.writeBackEnabled,
                  let pages = host?.currentScriptContent(for: id)?.pages else { continue }
            let localHash = LinkedMarkdownCodec.localPagesHash(pages: pages)
            if localHash != record.lastSyncedLocalHash {
                dirtyJobs.append((id, record, pages))
            }
        }

        let hadPendingSidecarSave = sidecarSaveTask != nil
        sidecarSaveTask?.cancel()
        sidecarSaveTask = nil

        guard !dirtyJobs.isEmpty || hadPendingSidecarSave else {
            pendingDirtyWriteScriptIDs.removeAll()
            return
        }

        let io = fileIO
        let store = persistence
        let allRecordsSnapshot = Array(recordsByID.values)
        let jobs = dirtyJobs
        let flushedBox = OSAllocatedUnfairLock(initialState: [UUID: LinkedScriptFileRecord]())

        ioExecutor.runBoundedSync(timeoutSeconds: 1.5) {
            var updatedMap = Dictionary(uniqueKeysWithValues: allRecordsSnapshot.map { ($0.scriptID, $0) })
            var newlyFlushed: [UUID: LinkedScriptFileRecord] = [:]
            for (id, record, pages) in jobs {
                guard let resolved = try? io.resolveBookmark(record.bookmarkData),
                      let result = try? io.writeFile(
                          at: resolved.url,
                          pages: pages,
                          expectedDiskHash: record.lastSyncedDiskHash,
                          forceOverwrite: false
                      ) else {
                    continue
                }
                var copy = record
                copy.lastSyncedDiskHash = result.newDiskHash
                copy.lastSyncedLocalHash = LinkedMarkdownCodec.localPagesHash(pages: pages)
                copy.lastSyncedAt = Date()
                copy.canonicalFileID = result.stat.canonicalID
                if result.didReplaceInode, let freshBookmark = try? io.createBookmark(for: resolved.url) {
                    copy.bookmarkData = freshBookmark
                } else if let refreshed = resolved.refreshedBookmarkData {
                    copy.bookmarkData = refreshed
                }
                updatedMap[id] = copy
                newlyFlushed[id] = copy
            }
            _ = store.save(Array(updatedMap.values))
            let flushedSnapshot = newlyFlushed
            flushedBox.withLock { $0 = flushedSnapshot }
        }

        // Propagate flushed hashes back into in-memory state so a second termination flush
        // (e.g. window-close -> applicationWillTerminate) or cancelled restart never reverts
        // `linked-files.json` to stale pre-flush hashes.
        let flushed = flushedBox.withLock { $0 }
        for (id, updated) in flushed {
            guard recordsByID[id] != nil else { continue }
            recordsByID[id] = updated
            if !updated.lastSyncedDiskHash.isEmpty {
                inFlightWriteHashByID[id] = updated.lastSyncedDiskHash
            }
            pendingDirtyWriteScriptIDs.remove(id)
            setStatus(.synced(lastSyncedAt: updated.lastSyncedAt), for: id)
        }
        if dirtyJobs.count == flushed.count {
            pendingDirtyWriteScriptIDs.removeAll()
        }
    }

    func handleEnterBackground() async {
        // Detach watcher FIRST and latch `isInBackground` so no in-flight reconcile can
        // re-attach a kqueue fd or NSFilePresenter while suspending (`0xdead10cc`, RC-8).
        isInBackground = true
        activeSwitchTask?.cancel()
        activeSwitchTask = nil
        await detachActiveWatcher()
        await flushPendingWriteBacks()
        // Only perform the post-flush safety detach if still backgrounded so a fast
        // background -> foreground bounce never tears down a freshly attached foreground watcher.
        if isInBackground {
            await detachActiveWatcher()
        }
    }

    func stopAllWatchers() async {
        activeSwitchTask?.cancel()
        activeSwitchTask = nil
        for task in writeBackTasksByID.values { task.cancel() }
        writeBackTasksByID.removeAll()
        for task in reloadToastTasksByID.values { task.cancel() }
        reloadToastTasksByID.removeAll()
        await detachActiveWatcher()
        await flushSidecarAsync()
    }

    // MARK: - Core 3-Way Reconciliation Engine

    private func enqueueSerialized(for scriptID: UUID, operation: @escaping @MainActor () async -> Void) {
        let token = UUID()
        let previous = serializedOpTailByID[scriptID]
        serializedOpTokenByID[scriptID] = token
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await operation()
            if self?.serializedOpTokenByID[scriptID] == token {
                self?.serializedOpTokenByID.removeValue(forKey: scriptID)
                self?.serializedOpTailByID.removeValue(forKey: scriptID)
            }
        }
        serializedOpTailByID[scriptID] = task
    }

    private func enqueueSerializedAndWait(for scriptID: UUID, operation: @escaping @MainActor () async -> Void) async {
        let token = UUID()
        let previous = serializedOpTailByID[scriptID]
        serializedOpTokenByID[scriptID] = token
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await operation()
            if self?.serializedOpTokenByID[scriptID] == token {
                self?.serializedOpTokenByID.removeValue(forKey: scriptID)
                self?.serializedOpTailByID.removeValue(forKey: scriptID)
            }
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

    private func reconcileActiveFile(
        for scriptID: UUID,
        reattachWatcherFirst: Bool,
        isUserRetry: Bool
    ) async {
        guard let initialRecord = recordsByID[scriptID] else { return }
        guard host?.scriptExists(scriptID) ?? true else { return }

        // Resolve path-first on atomic replacement to avoid following an `old~` backup inode.
        let resolvedURL: URL
        if reattachWatcherFirst,
           let knownURL = activeWatchedURL,
           activeWatchedScriptID == scriptID,
           let probedURL = await probeExistingPathWithRetry(knownURL) {
            resolvedURL = probedURL
            let io = fileIO
            if let refreshed = await ioExecutor.run({ try? io.createBookmark(for: probedURL) }) {
                guard var latest = recordsByID[scriptID] else { return }
                latest.bookmarkData = refreshed
                recordsByID[scriptID] = latest
                persistSidecar(immediate: false)
            }
        } else {
            let io = fileIO
            let bookmark = initialRecord.bookmarkData
            do {
                let resolved = try await ioExecutor.runThrowing {
                    try io.resolveBookmark(bookmark)
                }
                resolvedURL = resolved.url
                // Re-fetch latest record AFTER await (PR-3).
                guard var latest = recordsByID[scriptID] else { return }
                var metadataChanged = false
                if let refreshed = resolved.refreshedBookmarkData {
                    latest.bookmarkData = refreshed
                    metadataChanged = true
                }
                if latest.displayFileName != resolved.displayFileName {
                    latest.displayFileName = resolved.displayFileName
                    metadataChanged = true
                }
                if latest.lastKnownParentDisplay != resolved.parentDisplay {
                    latest.lastKnownParentDisplay = resolved.parentDisplay
                    metadataChanged = true
                }
                if metadataChanged {
                    recordsByID[scriptID] = latest
                    viewStatesByID[scriptID]?.displayFileName = latest.displayFileName
                    viewStatesByID[scriptID]?.parentDisplay = latest.lastKnownParentDisplay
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

        // Re-fetch latest record AFTER disk read await (PR-3 / SCC-5).
        guard var latestRecord = recordsByID[scriptID] else { return }

        if latestRecord.canonicalFileID != readResult.stat.canonicalID {
            latestRecord.canonicalFileID = readResult.stat.canonicalID
            recordsByID[scriptID] = latestRecord
            persistSidecar(immediate: false)
        }

        let diskHash = readResult.document.diskHash

        // Consume one-shot self-echo hash so future external Undo/revert back to a prior version
        // is NEVER swallowed as a stale self-echo (PR-2 / SCC-3).
        let expectedEchoHash = inFlightWriteHashByID.removeValue(forKey: scriptID)
        if diskHash == expectedEchoHash || diskHash == latestRecord.lastSyncedDiskHash {
            if diskHash == expectedEchoHash || !reattachWatcherFirst {
                suppressedEchoCount += 1
            }
            let localPages = host?.currentScriptContent(for: scriptID)?.pages ?? [""]
            let localHash = LinkedMarkdownCodec.localPagesHash(pages: localPages)
            if localHash == latestRecord.lastSyncedLocalHash {
                pendingDirtyWriteScriptIDs.remove(scriptID)
                remoteDivergedScriptIDs.remove(scriptID)
                setStatus(.synced(lastSyncedAt: latestRecord.lastSyncedAt), for: scriptID)
            } else {
                // Security S-6 (PR-1 / SEC-1 / RC-1 / SCC-2): NEVER spontaneously schedule write-back
                // from reconcileActiveFile. Leave any existing local debounce intact; otherwise surface
                // `.localChangesPending` requiring explicit user action.
                if writeBackTasksByID[scriptID] == nil {
                    setStatus(.localChangesPending, for: scriptID)
                }
            }
            return
        }

        // Disk changed! Defer BEFORE mutating library if prompter / dictation / Table Read / IME / ExpandedDraft is active.
        if isDeferringExternalReloads && scriptID == activeScriptID {
            deferredReloadScriptIDs.insert(scriptID)
            viewStatesByID[scriptID]?.isDeferredDuringSession = true
            return
        }

        // Full 3-way hash check: compare local pages against lastSyncedLocalHash.
        let localPages = host?.currentScriptContent(for: scriptID)?.pages ?? [""]
        let localHash = LinkedMarkdownCodec.localPagesHash(pages: localPages)
        let localDiverged = (localHash != latestRecord.lastSyncedLocalHash)
        let diskBodyHash = readResult.document.bodyHash
        let bodyMatchesLocal: Bool
        if diskBodyHash == localHash {
            bodyMatchesLocal = true
        } else if latestRecord.splitOnHeadings {
            let projectedDiskPages = LinkedMarkdownCodec.projectBodyToPages(
                readResult.document.body,
                splitOnHeadings: true
            ).pages
            bodyMatchesLocal = (LinkedMarkdownCodec.localPagesHash(pages: projectedDiskPages) == localHash)
        } else {
            bodyMatchesLocal = false
        }

        // Case A: Only YAML frontmatter / formatting changed on disk (body identical to Dante).
        if bodyMatchesLocal {
            let now = Date()
            latestRecord.lastSyncedDiskHash = diskHash
            latestRecord.lastSyncedLocalHash = localHash
            latestRecord.lastSyncedAt = now
            recordsByID[scriptID] = latestRecord
            pendingDirtyWriteScriptIDs.remove(scriptID)
            remoteDivergedScriptIDs.remove(scriptID)
            setStatus(.synced(lastSyncedAt: now), for: scriptID)
            persistSidecar(immediate: false)
            return
        }

        // Case B: Both disk AND Dante changed -> Conflict! Cancel any pending write-back.
        if localDiverged {
            writeBackTasksByID[scriptID]?.cancel()
            writeBackTasksByID.removeValue(forKey: scriptID)
            pendingDirtyWriteScriptIDs.remove(scriptID)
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
        guard let initialRecord = recordsByID[scriptID] else { return }
        let io = fileIO
        let bookmark = initialRecord.bookmarkData
        do {
            let resolved = try await ioExecutor.runThrowing {
                try io.resolveBookmark(bookmark)
            }
            let readResult = try await ioExecutor.runThrowing {
                try io.readFile(at: resolved.url, previouslyNonEmpty: false)
            }
            guard var latest = recordsByID[scriptID] else { return }
            if let refreshed = resolved.refreshedBookmarkData {
                latest.bookmarkData = refreshed
                recordsByID[scriptID] = latest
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
        guard var latest = recordsByID[scriptID] else { return }
        let projected = LinkedMarkdownCodec.projectBodyToPages(
            body,
            splitOnHeadings: latest.splitOnHeadings
        )
        let projectedLocalHash = LinkedMarkdownCodec.localPagesHash(pages: projected.pages)
        let now = Date()
        latest.lastSyncedDiskHash = diskHash
        latest.lastSyncedLocalHash = projectedLocalHash
        latest.lastSyncedAt = now
        latest.canonicalFileID = canonicalID
        recordsByID[scriptID] = latest

        inFlightWriteHashByID.removeValue(forKey: scriptID)
        pendingDirtyWriteScriptIDs.remove(scriptID)
        remoteDivergedScriptIDs.remove(scriptID)
        deferredReloadScriptIDs.remove(scriptID)
        pendingReprojectScriptIDs.remove(scriptID)

        host?.applyExternalLinkedFileUpdate(
            scriptID: scriptID,
            pages: projected.pages,
            pageTitles: projected.pageTitles ?? []
        )
        externalReloadCount += 1
        viewStatesByID[scriptID]?.isDeferredDuringSession = false
        setStatus(.synced(lastSyncedAt: now), for: scriptID)
        showReloadNotice("Reloaded from \(latest.displayFileName)", for: scriptID)
        persistSidecar(immediate: false)
        onExternalReloadForTesting?(scriptID)
    }

    private func performWriteBack(for scriptID: UUID, forceOverwrite: Bool) async {
        guard let initialRecord = recordsByID[scriptID],
              let pages = host?.currentScriptContent(for: scriptID)?.pages else { return }

        let localHash = LinkedMarkdownCodec.localPagesHash(pages: pages)
        if !forceOverwrite && localHash == initialRecord.lastSyncedLocalHash {
            pendingDirtyWriteScriptIDs.remove(scriptID)
            setStatus(.synced(lastSyncedAt: initialRecord.lastSyncedAt), for: scriptID)
            return
        }

        let io = fileIO
        let bookmark = initialRecord.bookmarkData
        let expectedDiskHash = forceOverwrite ? nil : initialRecord.lastSyncedDiskHash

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

        guard recordsByID[scriptID] != nil else { return }

        do {
            let (writeRes, postWriteBookmark): (LinkedFileWriteResult, Data?) = try await ioExecutor.runThrowing {
                let res = try io.writeFile(
                    at: resolved.url,
                    pages: pages,
                    expectedDiskHash: expectedDiskHash,
                    forceOverwrite: forceOverwrite
                )
                let freshBookmark = res.didReplaceInode ? (try? io.createBookmark(for: resolved.url)) : nil
                return (res, freshBookmark)
            }

            // Re-fetch latest record AFTER write await so concurrent toggle/unlink is preserved (PR-3).
            guard var latest = recordsByID[scriptID] else { return }

            inFlightWriteHashByID[scriptID] = writeRes.newDiskHash
            remoteDivergedScriptIDs.remove(scriptID)

            let now = Date()
            latest.lastSyncedDiskHash = writeRes.newDiskHash
            latest.lastSyncedLocalHash = localHash
            latest.lastSyncedAt = now
            latest.canonicalFileID = writeRes.stat.canonicalID
            if let postWriteBookmark {
                latest.bookmarkData = postWriteBookmark
            } else if let refreshed = resolved.refreshedBookmarkData {
                latest.bookmarkData = refreshed
            }
            recordsByID[scriptID] = latest

            // Verify no newer edits were typed while writeFile was in flight (SCC-10).
            let currentPagesNow = host?.currentScriptContent(for: scriptID)?.pages ?? pages
            let currentLocalHashNow = LinkedMarkdownCodec.localPagesHash(pages: currentPagesNow)
            if currentLocalHashNow == localHash {
                pendingDirtyWriteScriptIDs.remove(scriptID)
                setStatus(.synced(lastSyncedAt: now), for: scriptID)
            } else {
                setStatus(.localChangesPending, for: scriptID)
            }

            persistSidecar(immediate: false)

            if activeScriptID == scriptID && (writeRes.didReplaceInode || activeWatcher == nil) {
                await attachWatcher(for: scriptID, url: resolved.url)
            }

            completedWriteBackCount += 1
            onWriteBackCompleteForTesting?(scriptID, true)
        } catch LinkedFileError.conflictDetected {
            pendingDirtyWriteScriptIDs.remove(scriptID)
            let diskRead = await ioExecutor.run {
                try? io.readFile(at: resolved.url, previouslyNonEmpty: false)
            }
            guard recordsByID[scriptID] != nil else { return }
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
        guard !isInBackground else { return }
        watcherGeneration &+= 1
        let generation = watcherGeneration
        await detachActiveWatcher(bumpGeneration: false)
        guard !isInBackground,
              generation == watcherGeneration,
              activeScriptID == scriptID,
              recordsByID[scriptID] != nil else {
            return
        }
        let handle = await watcherFactory(url, timing.watchDebounce, timing.watchMaxWait) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleWatcherEvent(event, for: scriptID)
            }
        }
        guard !isInBackground,
              generation == watcherGeneration,
              activeScriptID == scriptID,
              recordsByID[scriptID] != nil else {
            await handle?.stop()
            return
        }
        if let existing = activeWatcher {
            activeWatcher = nil
            await existing.stop()
            guard !isInBackground,
                  generation == watcherGeneration,
                  activeScriptID == scriptID,
                  recordsByID[scriptID] != nil else {
                await handle?.stop()
                return
            }
        }
        activeWatcher = handle
        activeWatchedURL = handle == nil ? nil : url
        activeWatchedScriptID = handle == nil ? nil : scriptID
    }

    private func detachActiveWatcher(bumpGeneration: Bool = true) async {
        if bumpGeneration {
            watcherGeneration &+= 1
        }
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
        let reproject = pendingReprojectScriptIDs
        pendingReprojectScriptIDs.removeAll()
        var didUpdateSidecarHashes = false
        for id in reproject {
            guard var record = recordsByID[id],
                  let currentPages = host?.currentScriptContent(for: id)?.pages else { continue }
            let wasCleanlySynced: Bool
            if let status = viewStatesByID[id]?.status, case .synced = status {
                wasCleanlySynced = LinkedMarkdownCodec.localPagesHash(pages: currentPages) == record.lastSyncedLocalHash
            } else {
                wasCleanlySynced = false
            }
            let canonical = LinkedMarkdownCodec.canonicalBody(fromPages: currentPages)
            let projected = LinkedMarkdownCodec.projectBodyToPages(canonical, splitOnHeadings: record.splitOnHeadings)
            if wasCleanlySynced {
                let projectedHash = LinkedMarkdownCodec.localPagesHash(pages: projected.pages)
                if record.lastSyncedLocalHash != projectedHash {
                    record.lastSyncedLocalHash = projectedHash
                    recordsByID[id] = record
                    didUpdateSidecarHashes = true
                }
            }
            host?.applyExternalLinkedFileUpdate(
                scriptID: id,
                pages: projected.pages,
                pageTitles: projected.pageTitles ?? []
            )
            viewStatesByID[id]?.isDeferredDuringSession = false
        }
        if didUpdateSidecarHashes {
            persistSidecar(immediate: true)
        }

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
            state.splitOnHeadings = record.splitOnHeadings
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

    private func flushSidecarAsync() async {
        sidecarSaveTask?.cancel()
        sidecarSaveTask = nil
        let snapshot = Array(recordsByID.values)
        let store = persistence
        await ioExecutor.run {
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
