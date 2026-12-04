@preconcurrency import Photos
@preconcurrency import AVFoundation
import CoreTransferable
import Observation
import UIKit
import UniformTypeIdentifiers

struct SavedRecording: Identifiable {
    let assetIdentifier: String
    let thumbnail: UIImage
    let createdAt: Date
    let duration: TimeInterval

    var id: String { assetIdentifier }
}

nonisolated struct SidecarBadgeMetadata: Equatable, Sendable {
    let hasSidecar: Bool
    let hasWordTimings: Bool
    let hasMarkers: Bool
    let scriptTitle: String
    let roughCutSummary: RoughCutSummary?

    static let missing = SidecarBadgeMetadata(
        hasSidecar: false,
        hasWordTimings: false,
        hasMarkers: false,
        scriptTitle: "",
        roughCutSummary: nil
    )

    static func from(
        record: TakeTranscriptRecord,
        options: RoughCutOptions = .default
    ) -> SidecarBadgeMetadata {
        let hasWords = !record.wordTimings.isEmpty
        let roughCut: RoughCutSummary?
        if hasWords {
            let built = RoughCutBuilder.build(from: record, options: options).summary
            roughCut = built.isAvailable ? built : nil
        } else {
            roughCut = nil
        }
        return SidecarBadgeMetadata(
            hasSidecar: true,
            hasWordTimings: hasWords,
            hasMarkers: !record.markers.isEmpty,
            scriptTitle: record.scriptTitle,
            roughCutSummary: roughCut
        )
    }
}

/// Lazy `Transferable` wrapper that renders and writes a temporary export file ONLY when
/// the user actually activates a `ShareLink`, avoiding main-thread I/O inside `.contextMenu`.
nonisolated struct TakeExportTransferable: Transferable, Sendable {
    static let fcpxmlContentType: UTType = UTType(filenameExtension: "fcpxml", conformingTo: .xml) ?? .xml

    let assetIdentifier: String
    let format: TakeExportFormat
    let frameRate: Int
    let roughCutOptions: RoughCutOptions?
    let transcriptOptions: TranscriptExportOptions?
    let fallbackLocaleIdentifier: String?
    let pronunciationDictionaryProvider: (@Sendable () async -> PronunciationDictionary?)?
    let sidecarPersistence: TakeSidecarPersistence

    init(
        assetIdentifier: String,
        format: TakeExportFormat,
        frameRate: Int = 30,
        roughCutOptions: RoughCutOptions? = nil,
        transcriptOptions: TranscriptExportOptions? = nil,
        fallbackLocaleIdentifier: String? = nil,
        pronunciationDictionaryProvider: (@Sendable () async -> PronunciationDictionary?)? = nil,
        sidecarPersistence: TakeSidecarPersistence
    ) {
        self.assetIdentifier = assetIdentifier
        self.format = format
        self.frameRate = frameRate
        self.roughCutOptions = roughCutOptions
        self.transcriptOptions = transcriptOptions
        self.fallbackLocaleIdentifier = fallbackLocaleIdentifier
        self.pronunciationDictionaryProvider = pronunciationDictionaryProvider
        self.sidecarPersistence = sidecarPersistence
    }

    private func writeExportedFile() async throws -> SentTransferredFile {
        guard let record = sidecarPersistence.load(for: assetIdentifier) else {
            throw CocoaError(.fileReadUnknown)
        }
        let resolvedTranscriptOptions: TranscriptExportOptions?
        if format.isTranscriptFormat {
            if let transcriptOptions {
                resolvedTranscriptOptions = transcriptOptions
            } else {
                let dict = await pronunciationDictionaryProvider?()
                resolvedTranscriptOptions = TranscriptExportOptions(
                    fallbackLocaleIdentifier: fallbackLocaleIdentifier,
                    pronunciationDictionary: dict
                )
            }
        } else {
            resolvedTranscriptOptions = transcriptOptions
        }
        guard let url = sidecarPersistence.writeTemporaryExport(
            record: record,
            format: format,
            frameRate: frameRate,
            roughCutOptions: roughCutOptions,
            transcriptOptions: resolvedTranscriptOptions
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return SentTransferredFile(url, allowAccessingOriginalFile: false)
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: fcpxmlContentType) { item in
            try await item.writeExportedFile()
        }
        .exportingCondition { item in
            item.format.fileExtension == "fcpxml"
        }

        FileRepresentation(exportedContentType: .json) { item in
            try await item.writeExportedFile()
        }
        .exportingCondition { item in
            item.format.fileExtension == "json"
        }

        FileRepresentation(exportedContentType: .commaSeparatedText) { item in
            try await item.writeExportedFile()
        }
        .exportingCondition { item in
            item.format == .premiereCSV
        }

        FileRepresentation(exportedContentType: .data) { item in
            try await item.writeExportedFile()
        }
        .exportingCondition { item in
            item.format.fileExtension != "fcpxml"
                && item.format.fileExtension != "json"
                && item.format != .premiereCSV
        }
    }
}

final class SavedRecordingVideoAsset: @unchecked Sendable {
    nonisolated(unsafe) let asset: AVAsset

    nonisolated init(_ asset: AVAsset) {
        self.asset = asset
    }
}

private final class ThumbnailContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var didResume = false

    nonisolated func claim() -> Bool {
        lock.withLock {
            guard !didResume else { return false }
            didResume = true
            return true
        }
    }
}

nonisolated enum SavedRecordingsAuthorizationState: Equatable, Sendable {
    case notDetermined
    case ready
    case limited
    case denied
}

enum SavedRecordingsDeleteError: LocalizedError {
    case photosAccessDenied
    case recordingsUnavailable
    case deletionFailed(String)

    var errorDescription: String? {
        switch self {
        case .photosAccessDenied:
            "Allow full Photos access to delete Dante recordings."
        case .recordingsUnavailable:
            "The selected recordings are no longer available in Photos."
        case .deletionFailed(let detail):
            "The recordings could not be deleted: \(detail)"
        }
    }
}

enum SavedRecordingsEditError: LocalizedError {
    case photosAccessDenied
    case recordingUnavailable
    case exportUnavailable
    case nativeEditorUnavailable
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .photosAccessDenied:
            "Allow Photos access to save an edited copy of this recording."
        case .recordingUnavailable:
            "This recording is no longer available in Photos."
        case .exportUnavailable:
            "This recording could not be prepared for editing."
        case .nativeEditorUnavailable:
            "This video cannot be edited with the Photos editor."
        case .saveFailed(let detail):
            "The edited recording could not be saved: \(detail)"
        }
    }
}

struct SavedRecordingEditWorkspace: Equatable, Sendable {
    let directoryURL: URL
    let sourceURL: URL

    nonisolated static func make(
        in temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) throws -> Self {
        let directory = temporaryDirectory
            .appendingPathComponent("DanteVideoEdits", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return Self(
            directoryURL: directory,
            sourceURL: directory.appendingPathComponent("source.mov")
        )
    }
}

private final class PhotoAssetIdentifierBox: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var identifier: String?

    nonisolated func store(_ identifier: String?) {
        lock.withLock { self.identifier = identifier }
    }

    nonisolated func load() -> String? {
        lock.withLock { identifier }
    }
}

@MainActor
private final class PhotosSaveBackgroundActivity {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init() {
        identifier = UIApplication.shared.beginBackgroundTask(
            withName: "Save Dante Edit"
        ) { [weak self] in
            Task { @MainActor in self?.end() }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        let current = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(current)
    }
}

nonisolated struct OrphanedTakeTranscript: Identifiable, Equatable, Sendable {
    let assetIdentifier: String
    let metadata: SidecarBadgeMetadata

    var id: String { assetIdentifier }
}

private final class PhotoLibraryChangeObserverBridge: NSObject, PHPhotoLibraryChangeObserver {
    nonisolated private let onLibraryChange: @MainActor @Sendable () -> Void

    init(onLibraryChange: @escaping @MainActor @Sendable () -> Void) {
        self.onLibraryChange = onLibraryChange
        super.init()
        PHPhotoLibrary.shared().register(self)
    }

    deinit {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        let callback = onLibraryChange
        Task { @MainActor in
            callback()
        }
    }
}

@Observable
@MainActor
final class SavedRecordingsStore {
    private enum Constants {
        static let defaultsKey = "ios.savedRecordingAssetIdentifiers"
        static let maximumRememberedRecordings = 250
    }

    private(set) var recordings: [SavedRecording] = []
    private(set) var removedVideoTranscripts: [OrphanedTakeTranscript] = []
    private(set) var authorizationState: SavedRecordingsAuthorizationState = .notDetermined
    private(set) var isLoading = false
    private(set) var isDeleting = false
    private(set) var isEditing = false
    private(set) var recordedAssetIdentifiers: [String]
    private(set) var sidecarMetadataByAssetID: [String: SidecarBadgeMetadata] = [:]
    private(set) var cachedRoughCutOptions: RoughCutOptions = .default

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let defaultsKey: String
    @ObservationIgnored private let loadsFromPhotos: Bool
    @ObservationIgnored let sidecarPersistence: TakeSidecarPersistence
    @ObservationIgnored private let sidecarHydrationQueue = DispatchQueue(
        label: "com.dante.ios.sidecarHydration",
        qos: .utility
    )
    @ObservationIgnored private var hydrationInFlight: Set<String> = []
    @ObservationIgnored private var hydrationEpoch: UInt64 = 0
    @ObservationIgnored private var photoObserver: PhotoLibraryChangeObserverBridge?
    @ObservationIgnored private var photoObserverReferenceCount: Int = 0
    @ObservationIgnored private var photoChangeRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var activeEditPrepareTask: Task<URL, Error>?
    @ObservationIgnored private var activeEditSaveTask: Task<SavedRecording, Error>?

    init(
        defaults: UserDefaults = .standard,
        defaultsKey: String = Constants.defaultsKey,
        sidecarPersistence: TakeSidecarPersistence = TakeSidecarPersistence()
    ) {
        self.defaults = defaults
        self.defaultsKey = defaultsKey
        self.sidecarPersistence = sidecarPersistence
        loadsFromPhotos = true
        recordedAssetIdentifiers = Self.normalizedIdentifiers(
            defaults.stringArray(forKey: defaultsKey) ?? [],
            limit: Constants.maximumRememberedRecordings
        )
        Task.detached(priority: .background) {
            TakeSidecarPersistence.pruneStaleTemporaryExports()
        }
    }

    #if DEBUG
    init(
        previewRecordings: [SavedRecording],
        sidecarPersistence: TakeSidecarPersistence = TakeSidecarPersistence()
    ) {
        defaults = .standard
        defaultsKey = Constants.defaultsKey
        self.sidecarPersistence = sidecarPersistence
        loadsFromPhotos = false
        recordings = previewRecordings
        recordedAssetIdentifiers = previewRecordings.map(\.assetIdentifier)
        authorizationState = .ready
    }
    #endif

    var hasRememberedRecordings: Bool { !recordedAssetIdentifiers.isEmpty }

    /// Reloads remembered recording identifiers persisted by any `CaptureController` / `SavedRecordingsStore`
    /// sharing `defaults` so newly saved takes appear immediately in the Review tab (`SCC-03`).
    func reloadRememberedIdentifiersFromDefaults() {
        let persisted = defaults.stringArray(forKey: defaultsKey) ?? []
        recordedAssetIdentifiers = Self.normalizedIdentifiers(
            persisted,
            limit: Constants.maximumRememberedRecordings
        )
    }

    func remember(assetIdentifier: String) {
        guard !assetIdentifier.isEmpty else { return }
        let persisted = defaults.stringArray(forKey: defaultsKey) ?? recordedAssetIdentifiers
        recordedAssetIdentifiers = Self.normalizedIdentifiers(
            [assetIdentifier] + persisted,
            limit: Constants.maximumRememberedRecordings
        )
        defaults.set(recordedAssetIdentifiers, forKey: defaultsKey)
    }

    /// Ref-counted observer lifecycle so Photos changes during filming on another tab never trigger
    /// thumbnail fetches or spinner resets while the gallery is unmounted (`PERF-P1-4`).
    func beginObservingPhotoLibrary() {
        photoObserverReferenceCount += 1
        if authorizationState == .ready || authorizationState == .limited {
            ensurePhotoLibraryObserverRegistered()
        }
    }

    func endObservingPhotoLibrary() {
        photoObserverReferenceCount = max(0, photoObserverReferenceCount - 1)
        if photoObserverReferenceCount == 0 {
            photoChangeRefreshTask?.cancel()
            photoChangeRefreshTask = nil
            photoObserver = nil
        }
    }

    /// Pure classification helper enforcing `FAIL-8`:
    /// - Under `.limited` access, unreturned `PHAsset` IDs are **never** pruned or classified as removed
    ///   because Photos withholds unselected assets from fetches.
    /// - Under `.ready` (`.authorized`) access, remembered IDs absent from Photos that still have a
    ///   local transcript sidecar are surfaced as `"Video Removed from Photos (Transcript Available)"`.
    nonisolated static func classifyMissingAssets(
        rememberedIdentifiers: [String],
        fetchedIdentifiers: Set<String>,
        authorizationState: SavedRecordingsAuthorizationState,
        hasSidecar: (String) -> Bool
    ) -> (removedWithTranscript: [String], shouldPruneUnreturnedSidecars: Bool) {
        guard authorizationState == .ready else {
            return ([], false)
        }
        var removedWithTranscript: [String] = []
        for identifier in rememberedIdentifiers where !fetchedIdentifiers.contains(identifier) {
            if hasSidecar(identifier) {
                removedWithTranscript.append(identifier)
            }
        }
        return (removedWithTranscript, false)
    }

    private func ensurePhotoLibraryObserverRegistered() {
        guard loadsFromPhotos, photoObserverReferenceCount > 0, photoObserver == nil else { return }
        photoObserver = PhotoLibraryChangeObserverBridge { [weak self] in
            self?.schedulePhotoLibraryChangeRefresh()
        }
    }

    private func schedulePhotoLibraryChangeRefresh() {
        guard photoObserverReferenceCount > 0 else { return }
        photoChangeRefreshTask?.cancel()
        photoChangeRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, self.photoObserverReferenceCount > 0 else { return }
            await self.refreshIfAuthorized()
        }
    }

    func removeOrphanedTranscript(assetIdentifier: String) {
        removedVideoTranscripts.removeAll { $0.assetIdentifier == assetIdentifier }
        forget(assetIdentifiers: [assetIdentifier])
    }

    func loadRecordings(showLoadingIndicator: Bool? = nil) async {
        guard loadsFromPhotos, !isLoading, !isDeleting, !isEditing else { return }
        let shouldShowSpinner = showLoadingIndicator ?? recordings.isEmpty
        if shouldShowSpinner {
            isLoading = true
        }
        defer {
            if shouldShowSpinner {
                isLoading = false
            }
        }

        reloadRememberedIdentifiersFromDefaults()

        let status = await Self.requestReadAuthorization()
        guard !Task.isCancelled else { return }
        switch status {
        case .authorized:
            authorizationState = .ready
            ensurePhotoLibraryObserverRegistered()
        case .limited:
            authorizationState = .limited
            ensurePhotoLibraryObserverRegistered()
        case .denied, .restricted:
            authorizationState = .denied
            recordings = []
            removedVideoTranscripts = []
            return
        case .notDetermined:
            authorizationState = .notDetermined
            recordings = []
            removedVideoTranscripts = []
            return
        @unknown default:
            authorizationState = .denied
            recordings = []
            removedVideoTranscripts = []
            return
        }

        let identifiers = recordedAssetIdentifiers
        guard !identifiers.isEmpty else {
            recordings = []
            removedVideoTranscripts = []
            return
        }

        let result = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var assetsByIdentifier: [String: PHAsset] = [:]
        result.enumerateObjects { asset, _, _ in
            guard asset.mediaType == .video else { return }
            assetsByIdentifier[asset.localIdentifier] = asset
        }

        let existingByID = Dictionary(
            recordings.map { ($0.assetIdentifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var loaded: [SavedRecording] = []
        loaded.reserveCapacity(assetsByIdentifier.count)
        for identifier in identifiers {
            guard !Task.isCancelled,
                  let asset = assetsByIdentifier[identifier] else { continue }
            let thumbnail: UIImage
            if let cached = existingByID[identifier] {
                thumbnail = cached.thumbnail
            } else if let fetched = await Self.requestThumbnail(for: asset) {
                thumbnail = fetched
            } else {
                continue
            }
            loaded.append(
                SavedRecording(
                    assetIdentifier: identifier,
                    thumbnail: thumbnail,
                    createdAt: asset.creationDate ?? .distantPast,
                    duration: asset.duration
                )
            )
        }
        recordings = loaded

        let fetchedSet = Set(assetsByIdentifier.keys)
        let authState = authorizationState
        if authState == .ready {
            let persistence = sidecarPersistence
            let options = cachedRoughCutOptions
            let queue = sidecarHydrationQueue
            let orphaned: [OrphanedTakeTranscript] = await withCheckedContinuation { continuation in
                queue.async {
                    let classification = Self.classifyMissingAssets(
                        rememberedIdentifiers: identifiers,
                        fetchedIdentifiers: fetchedSet,
                        authorizationState: authState,
                        hasSidecar: { persistence.exists(for: $0) }
                    )
                    var results: [OrphanedTakeTranscript] = []
                    for identifier in classification.removedWithTranscript {
                        if let record = persistence.load(for: identifier) {
                            let meta = SidecarBadgeMetadata.from(record: record, options: options)
                            results.append(OrphanedTakeTranscript(assetIdentifier: identifier, metadata: meta))
                        }
                    }
                    continuation.resume(returning: results)
                }
            }
            guard !Task.isCancelled else { return }
            for item in orphaned {
                sidecarMetadataByAssetID[item.assetIdentifier] = item.metadata
            }
            removedVideoTranscripts = orphaned
        } else {
            // Under `.limited`, never prune or mark unreturned sidecars as removed.
            removedVideoTranscripts = []
        }
    }

    func refreshIfAuthorized() async {
        guard loadsFromPhotos, !isDeleting, !isEditing else { return }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return }
        await loadRecordings(showLoadingIndicator: false)
    }

    func videoAsset(for recording: SavedRecording) async -> SavedRecordingVideoAsset? {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: [recording.assetIdentifier], options: nil)
        guard let asset = result.firstObject, asset.mediaType == .video else { return nil }
        return await Self.requestVideoAsset(for: asset)
    }

    /// Store-owned video edit preparation task that survives view dismissal cleanly (`FAIL-8`).
    func runPrepareEdit(for recording: SavedRecording) async throws -> URL {
        if let existing = activeEditPrepareTask {
            return try await existing.value
        }
        let task = Task<URL, Error> { @MainActor [weak self] in
            guard let self else { throw SavedRecordingsEditError.exportUnavailable }
            defer { self.activeEditPrepareTask = nil }
            return try await self.beginEditing(recording)
        }
        activeEditPrepareTask = task
        return try await task.value
    }

    /// Store-owned edited video save task that completes Photos persistence and cleans up temporary
    /// workspaces even if the presenting view or tab switches mid-save (`FAIL-8`).
    func runSaveEditedRecording(
        at editedURL: URL,
        sourceWorkspaceURL: URL
    ) async throws -> SavedRecording {
        if let existing = activeEditSaveTask {
            return try await existing.value
        }
        let task = Task<SavedRecording, Error> { @MainActor [weak self] in
            defer {
                Self.removeTemporaryVideo(at: sourceWorkspaceURL)
                Self.removeTemporaryVideo(at: editedURL)
                self?.activeEditSaveTask = nil
            }
            guard let self else { throw SavedRecordingsEditError.saveFailed("Store released.") }
            return try await self.saveEditedRecording(at: editedURL)
        }
        activeEditSaveTask = task
        return try await task.value
    }

    func beginEditing(_ recording: SavedRecording) async throws -> URL {
        guard !isEditing, !isDeleting, !isLoading else {
            throw SavedRecordingsEditError.exportUnavailable
        }
        isEditing = true
        var workspace: SavedRecordingEditWorkspace?
        do {
            let result = PHAsset.fetchAssets(
                withLocalIdentifiers: [recording.assetIdentifier],
                options: nil
            )
            guard let photoAsset = result.firstObject, photoAsset.mediaType == .video else {
                throw SavedRecordingsEditError.recordingUnavailable
            }
            guard let videoAsset = await Self.requestVideoAsset(for: photoAsset) else {
                throw SavedRecordingsEditError.recordingUnavailable
            }

            let preparedWorkspace = try SavedRecordingEditWorkspace.make()
            workspace = preparedWorkspace
            let destination = try await Self.exportEditableVideo(
                videoAsset.asset,
                into: preparedWorkspace
            )
            try Task.checkCancellation()
            return destination
        } catch {
            Self.removeTemporaryVideo(at: workspace?.directoryURL)
            isEditing = false
            throw error
        }
    }

    func saveEditedRecording(at videoURL: URL) async throws -> SavedRecording {
        guard isEditing, !isDeleting, !isLoading else {
            throw SavedRecordingsEditError.saveFailed("No recording is being edited.")
        }
        defer { finishEditing() }
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw SavedRecordingsEditError.photosAccessDenied
        }

        // Build the player/gallery metadata before the Photos transaction. A
        // successful write must remain a success even if Photos needs time to
        // surface the newly-created PHAsset in a subsequent fetch.
        let metadata = try await Self.editedVideoMetadata(at: videoURL)
        let backgroundActivity = PhotosSaveBackgroundActivity()
        defer { backgroundActivity.end() }
        let identifier = try await Self.createPhotoAsset(fromVideoAt: videoURL)
        remember(assetIdentifier: identifier)

        let recording = SavedRecording(
            assetIdentifier: identifier,
            thumbnail: metadata.thumbnail,
            createdAt: .now,
            duration: metadata.duration
        )
        cacheNewest(recording)
        return recording
    }

    func finishEditing() {
        isEditing = false
    }

    func saveStitchedVideo(
        at videoURL: URL,
        transcriptRecord: TakeTranscriptRecord? = nil
    ) async throws -> SavedRecording {
        let status = await Self.requestAddOnlyAuthorization()
        guard status == .authorized || status == .limited else {
            throw SavedRecordingsEditError.photosAccessDenied
        }

        let metadata = try await Self.editedVideoMetadata(at: videoURL)
        let backgroundActivity = PhotosSaveBackgroundActivity()
        defer { backgroundActivity.end() }
        let identifier = try await Self.createPhotoAsset(fromVideoAt: videoURL)
        remember(assetIdentifier: identifier)
        if let transcriptRecord {
            saveTakeRecord(transcriptRecord, for: identifier)
        }

        let recording = SavedRecording(
            assetIdentifier: identifier,
            thumbnail: metadata.thumbnail,
            createdAt: .now,
            duration: metadata.duration
        )
        cacheNewest(recording)
        return recording
    }

    func cacheNewest(_ recording: SavedRecording) {
        recordings.removeAll { $0.assetIdentifier == recording.assetIdentifier }
        recordings.insert(recording, at: 0)
    }

    func deleteRecordings(with identifiers: Set<String>) async throws -> Set<String> {
        let remembered = identifiers.intersection(recordedAssetIdentifiers)
        guard !remembered.isEmpty, !isDeleting, !isLoading, !isEditing else { return [] }
        isDeleting = true
        defer { isDeleting = false }

        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else {
            throw SavedRecordingsDeleteError.photosAccessDenied
        }
        let deletedIdentifiers = try await Self.deletePhotoAssets(
            with: Array(remembered),
            authorizationStatus: status
        )
        let deleted = Set(deletedIdentifiers)
        forget(assetIdentifiers: deleted)
        return deleted
    }

    func forget(assetIdentifiers: Set<String>) {
        guard !assetIdentifiers.isEmpty else { return }
        recordedAssetIdentifiers.removeAll { assetIdentifiers.contains($0) }
        recordings.removeAll { assetIdentifiers.contains($0.assetIdentifier) }
        defaults.set(recordedAssetIdentifiers, forKey: defaultsKey)
        for identifier in assetIdentifiers {
            sidecarPersistence.delete(for: identifier)
            invalidateSidecarCache(for: identifier)
        }
    }

    func saveTakeRecord(
        _ record: TakeTranscriptRecord,
        for assetIdentifier: String,
        options: RoughCutOptions? = nil
    ) {
        _ = sidecarPersistence.save(record, for: assetIdentifier)
        let resolvedOptions = options ?? cachedRoughCutOptions
        if resolvedOptions != cachedRoughCutOptions {
            resetSidecarCache(for: resolvedOptions)
        }
        hydrationInFlight.remove(assetIdentifier)
        sidecarMetadataByAssetID[assetIdentifier] = SidecarBadgeMetadata.from(
            record: record,
            options: resolvedOptions
        )
    }

    func takeRecord(for assetIdentifier: String) -> TakeTranscriptRecord? {
        sidecarPersistence.load(for: assetIdentifier)
    }

    /// Pure O(1) in-memory metadata lookup with zero disk I/O (safe to call inside SwiftUI `body`).
    func sidecarMetadata(
        for assetIdentifier: String,
        options: RoughCutOptions = .default
    ) -> SidecarBadgeMetadata? {
        guard options == cachedRoughCutOptions else { return nil }
        return sidecarMetadataByAssetID[assetIdentifier]
    }

    private func resetSidecarCache(for options: RoughCutOptions) {
        cachedRoughCutOptions = options
        hydrationEpoch &+= 1
        sidecarMetadataByAssetID.removeAll()
        hydrationInFlight.removeAll()
    }

    /// Lazily hydrates lightweight sidecar/rough-cut metadata off `@MainActor` on a dedicated serial queue
    /// so scrolling a 250-recording gallery never spawns unbounded concurrent decodes or resurrects deleted items.
    func hydrateSidecarMetadata(
        for assetIdentifier: String,
        options: RoughCutOptions = .default
    ) async {
        if options != cachedRoughCutOptions {
            resetSidecarCache(for: options)
        }
        guard !assetIdentifier.isEmpty,
              sidecarMetadataByAssetID[assetIdentifier] == nil,
              hydrationInFlight.insert(assetIdentifier).inserted else {
            return
        }
        let epoch = hydrationEpoch
        let persistence = sidecarPersistence
        let queue = sidecarHydrationQueue
        let loadedMetadata: SidecarBadgeMetadata = await withCheckedContinuation { continuation in
            queue.async {
                guard let record = persistence.load(for: assetIdentifier) else {
                    continuation.resume(returning: .missing)
                    return
                }
                continuation.resume(returning: SidecarBadgeMetadata.from(record: record, options: options))
            }
        }

        // Discard stale results if forget(), saveTakeRecord(), option changes, or Task cancellation invalidated this request.
        guard epoch == hydrationEpoch,
              hydrationInFlight.remove(assetIdentifier) != nil,
              !Task.isCancelled,
              sidecarMetadataByAssetID[assetIdentifier] == nil,
              recordedAssetIdentifiers.contains(assetIdentifier)
                || recordings.contains(where: { $0.assetIdentifier == assetIdentifier }) else {
            return
        }
        sidecarMetadataByAssetID[assetIdentifier] = loadedMetadata
    }

    func roughCutSummary(
        for assetIdentifier: String,
        options: RoughCutOptions = .default
    ) -> RoughCutSummary? {
        if options == cachedRoughCutOptions, let cached = sidecarMetadataByAssetID[assetIdentifier] {
            return cached.roughCutSummary
        }
        guard let record = sidecarPersistence.load(for: assetIdentifier) else {
            if options == cachedRoughCutOptions {
                sidecarMetadataByAssetID[assetIdentifier] = .missing
            }
            return nil
        }
        if options == cachedRoughCutOptions {
            let meta = SidecarBadgeMetadata.from(record: record, options: options)
            sidecarMetadataByAssetID[assetIdentifier] = meta
            return meta.roughCutSummary
        }
        guard !record.wordTimings.isEmpty else { return nil }
        let summary = RoughCutBuilder.build(from: record, options: options).summary
        return summary.isAvailable ? summary : nil
    }

    func exportTransferable(
        for assetIdentifier: String,
        format: TakeExportFormat,
        frameRate: Int = 30,
        roughCutOptions: RoughCutOptions? = nil,
        transcriptOptions: TranscriptExportOptions? = nil,
        fallbackLocaleIdentifier: String? = nil,
        pronunciationDictionaryProvider: (@Sendable () async -> PronunciationDictionary?)? = nil
    ) -> TakeExportTransferable {
        TakeExportTransferable(
            assetIdentifier: assetIdentifier,
            format: format,
            frameRate: frameRate,
            roughCutOptions: roughCutOptions,
            transcriptOptions: transcriptOptions,
            fallbackLocaleIdentifier: fallbackLocaleIdentifier,
            pronunciationDictionaryProvider: pronunciationDictionaryProvider,
            sidecarPersistence: sidecarPersistence
        )
    }

    func exportURL(
        for assetIdentifier: String,
        format: TakeExportFormat,
        roughCutOptions: RoughCutOptions? = nil,
        transcriptOptions: TranscriptExportOptions? = nil
    ) -> URL? {
        guard let record = sidecarPersistence.load(for: assetIdentifier) else { return nil }
        return sidecarPersistence.writeTemporaryExport(
            record: record,
            format: format,
            roughCutOptions: roughCutOptions,
            transcriptOptions: transcriptOptions
        )
    }

    private func invalidateSidecarCache(for assetIdentifier: String) {
        sidecarMetadataByAssetID.removeValue(forKey: assetIdentifier)
        hydrationInFlight.remove(assetIdentifier)
    }

    static func normalizedIdentifiers(_ identifiers: [String], limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        var seen: Set<String> = []
        return identifiers.filter { !$0.isEmpty && seen.insert($0).inserted }.prefix(limit).map { $0 }
    }

    nonisolated static func removeTemporaryVideo(at url: URL?) {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static func exportEditableVideo(
        _ asset: AVAsset,
        into workspace: SavedRecordingEditWorkspace
    ) async throws -> URL {
        var lastError: Error?
        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
            guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
                continue
            }
            let fileType: AVFileType
            if session.supportedFileTypes.contains(.mov) {
                fileType = .mov
            } else if session.supportedFileTypes.contains(.mp4) {
                fileType = .mp4
            } else {
                continue
            }
            let destination = fileType == .mov
                ? workspace.sourceURL
                : workspace.sourceURL.deletingPathExtension().appendingPathExtension("mp4")
            removeTemporaryVideo(at: destination)
            do {
                try await session.export(to: destination, as: fileType)
                return destination
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                removeTemporaryVideo(at: destination)
            }
        }
        throw lastError ?? SavedRecordingsEditError.exportUnavailable
    }

    private static func editedVideoMetadata(
        at url: URL
    ) async throws -> (thumbnail: UIImage, duration: TimeInterval) {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 720, height: 720)
        let generated = try await generator.image(at: .zero)
        return (
            UIImage(cgImage: generated.image),
            max(0, duration.seconds.isFinite ? duration.seconds : 0)
        )
    }

    nonisolated private static func requestReadAuthorization() async -> PHAuthorizationStatus {
        let existing = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard existing == .notDetermined else { return existing }
        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                continuation.resume(returning: status)
            }
        }
    }

    nonisolated private static func requestAddOnlyAuthorization() async -> PHAuthorizationStatus {
        let existing = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        guard existing == .notDetermined else { return existing }
        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
    }

    nonisolated private static func requestThumbnail(for asset: PHAsset) async -> UIImage? {
        await withCheckedContinuation { continuation in
            let gate = ThumbnailContinuationGate()
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 720, height: 720),
                contentMode: .aspectFit,
                options: options
            ) { image, info in
                let isDegraded = info?[PHImageResultIsDegradedKey] as? Bool == true
                guard !isDegraded, gate.claim() else { return }
                let cancelled = info?[PHImageCancelledKey] as? Bool == true
                let failed = info?[PHImageErrorKey] != nil
                continuation.resume(returning: cancelled || failed ? nil : image)
            }
        }
    }

    nonisolated private static func requestVideoAsset(for asset: PHAsset) async -> SavedRecordingVideoAsset? {
        await withCheckedContinuation { continuation in
            let options = PHVideoRequestOptions()
            options.deliveryMode = .automatic
            options.isNetworkAccessAllowed = true
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { videoAsset, _, _ in
                continuation.resume(returning: videoAsset.map(SavedRecordingVideoAsset.init))
            }
        }
    }

    /// Saves the editor's temporary output as a separate Photos asset. The
    /// original recording is intentionally left unchanged.
    nonisolated private static func createPhotoAsset(fromVideoAt url: URL) async throws -> String {
        let identifierBox = PhotoAssetIdentifierBox()
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetChangeRequest.creationRequestForAssetFromVideo(
                    atFileURL: url
                )
                identifierBox.store(request?.placeholderForCreatedAsset?.localIdentifier)
            }, completionHandler: { success, error in
                if success {
                    continuation.resume()
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(
                        throwing: SavedRecordingsEditError.saveFailed(
                            "Photos did not create the edited recording."
                        )
                    )
                }
            })
        }
        guard let identifier = identifierBox.load() else {
            throw SavedRecordingsEditError.saveFailed(
                "Photos did not return the new recording identifier."
            )
        }
        return identifier
    }


    /// PhotoKit runs its completion on an arbitrary serial queue. Keeping the
    /// entire bridge nonisolated avoids inheriting the app's MainActor default.
    nonisolated private static func deletePhotoAssets(
        with identifiers: [String],
        authorizationStatus: PHAuthorizationStatus
    ) async throws -> [String] {
        let result = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var deletableAssets: [PHAsset] = []
        var foundIdentifiers: Set<String> = []
        result.enumerateObjects { asset, _, _ in
            foundIdentifiers.insert(asset.localIdentifier)
            guard asset.mediaType == .video, asset.canPerform(.delete) else { return }
            deletableAssets.append(asset)
        }
        guard deletableAssets.count == foundIdentifiers.count else {
            throw SavedRecordingsDeleteError.recordingsUnavailable
        }

        let missingIdentifiers = Set(identifiers).subtracting(foundIdentifiers)
        if authorizationStatus == .limited, !missingIdentifiers.isEmpty {
            throw SavedRecordingsDeleteError.recordingsUnavailable
        }

        guard !deletableAssets.isEmpty else { return Array(missingIdentifiers) }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.deleteAssets(deletableAssets as NSArray)
            }, completionHandler: { success, error in
                if success {
                    continuation.resume()
                } else {
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(
                            throwing: SavedRecordingsDeleteError.deletionFailed(
                                "Photos did not delete the recordings."
                            )
                        )
                    }
                }
            })
        }
        return identifiers
    }
}
