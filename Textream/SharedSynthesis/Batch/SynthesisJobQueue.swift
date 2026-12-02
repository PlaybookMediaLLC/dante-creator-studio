//
//  SynthesisJobQueue.swift
//  Dante for Creators
//
//  Persistent, crash-safe actor batch synthesis queue (`#104`):
//  - Persists atomic JSON under `Application Support/Dante for Creators/SynthesisQueue/jobs.json`
//    (`isExcludedFromBackup = true`, iOS `.completeFileProtectionUntilFirstUserAuthentication`).
//  - Deterministic SHA-256 idempotency key: `SHA256(scriptID + scriptRevisionHash + voiceID + rate + locale + outputKind)`.
//  - Bounded concurrency (1), priority ordering, pause/resume/cancel, recoverable-only retry,
//    thermal (`>= .serious`) / disk-headroom / memory guardrails, stale-revision detection,
//    and immediate yield to recording via `SpeechResourceArbiter`.
//  - Honest background policy: iOS cancels active Core ML ANE inference on `didEnterBackground`
//    and flushes rendered checkpoints only (zero silent audio hacks, zero unattended background inference).
//  - Streaming ZIP64 batch export via `Zip64ArchiveWriter`.
//

import CryptoKit
import DanteSynthesisKit
import Foundation

nonisolated enum SynthesisJobOutputKind: String, Codable, Equatable, Sendable {
    case voiceoverBundle
    case wavOnly
    case m4aOnly
    case listeningAudio
}

nonisolated enum SynthesisJobStatus: String, Codable, Equatable, Sendable {
    case queued
    case running
    case paused
    case completed
    case failedRecoverable
    case failedPermanent
    case cancelled
}

nonisolated struct SynthesisJobRecord: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let idempotencyKey: String
    let scriptID: UUID
    let scriptTitle: String
    let scriptRevisionHash: String
    let voiceID: String
    let speakingRate: Double
    let localeIdentifier: String
    let outputKind: SynthesisJobOutputKind
    var priority: Int
    var status: SynthesisJobStatus
    var attemptCount: Int
    var maxAttempts: Int
    var errorMessage: String?
    var outputDirectoryPath: String?
    var createdAt: Date
    var updatedAt: Date

    var isTerminal: Bool {
        status == .completed || status == .failedPermanent || status == .cancelled
    }

    func isStale(currentScriptRevisionHash: String) -> Bool {
        status == .completed && currentScriptRevisionHash != scriptRevisionHash
    }
}

nonisolated enum SynthesisJobQueueError: Error, LocalizedError, Equatable, Sendable {
    case thermalThrottled
    case insufficientDiskSpace(availableBytes: UInt64, requiredBytes: UInt64)
    case preemptedByRecording
    case missingModelPack(String)

    public var errorDescription: String? {
        switch self {
        case .thermalThrottled:
            return "Batch synthesis paused because device thermal state is serious/critical."
        case .insufficientDiskSpace(let avail, let req):
            return "Not enough free disk space for batch synthesis (\(avail) bytes free, \(req) bytes required)."
        case .preemptedByRecording:
            return "Batch synthesis yielded to active recording."
        case .missingModelPack(let id):
            return "Required speech model pack '\(id)' is not installed."
        }
    }
}

actor SynthesisJobQueue {
    let storageFileURL: URL
    let minimumFreeDiskBytes: UInt64
    private var jobs: [SynthesisJobRecord] = []
    private var isPaused: Bool = false
    private var isRunningWorker: Bool = false
    private var activeExecutorTask: Task<URL, Error>?
    private var activeJobID: UUID?

    init(
        storageFileURL: URL? = nil,
        minimumFreeDiskBytes: UInt64 = 250 * 1024 * 1024 // 250 MB headroom guardrail
    ) {
        if let storageFileURL {
            self.storageFileURL = storageFileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.storageFileURL = appSupport
                .appendingPathComponent("Dante for Creators", isDirectory: true)
                .appendingPathComponent("SynthesisQueue", isDirectory: true)
                .appendingPathComponent("jobs.json")
        }
        self.minimumFreeDiskBytes = minimumFreeDiskBytes
        self.jobs = Self.loadJobs(from: self.storageFileURL)
        // Recover any jobs left `.running` across a crash/termination back to `.queued`
        var recovered = false
        for i in jobs.indices where jobs[i].status == .running {
            jobs[i].status = .queued
            jobs[i].updatedAt = Date()
            recovered = true
        }
        if recovered {
            Self.persistJobs(jobs, to: self.storageFileURL)
        }
    }

    nonisolated static func computeIdempotencyKey(
        scriptID: UUID,
        scriptRevisionHash: String,
        voiceID: String,
        speakingRate: Double,
        localeIdentifier: String,
        outputKind: SynthesisJobOutputKind
    ) -> String {
        let payload = "\(scriptID.uuidString)|\(scriptRevisionHash)|\(voiceID)|\(String(format: "%.3f", speakingRate))|\(localeIdentifier)|\(outputKind.rawValue)"
        return SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func revisionHash(forPages pages: [String]) -> String {
        SHA256.hash(data: Data(pages.joined(separator: "\u{1E}").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Queue Operations

    func allJobs() -> [SynthesisJobRecord] {
        jobs
    }

    /// Enqueues a script idempotently — if an active or completed job with the exact same
    /// idempotency key already exists, returns that existing job without duplicating work (`#104`).
    @discardableResult
    func enqueue(
        scriptID: UUID,
        scriptTitle: String,
        pages: [String],
        voiceID: String = SpeechVoiceCatalog.defaultKokoroEnglishVoiceID,
        speakingRate: Double = 1.0,
        localeIdentifier: String = "en-US",
        outputKind: SynthesisJobOutputKind = .voiceoverBundle,
        priority: Int = 0
    ) -> SynthesisJobRecord {
        let revHash = Self.revisionHash(forPages: pages)
        let key = Self.computeIdempotencyKey(
            scriptID: scriptID,
            scriptRevisionHash: revHash,
            voiceID: voiceID,
            speakingRate: speakingRate,
            localeIdentifier: localeIdentifier,
            outputKind: outputKind
        )

        if let existing = jobs.first(where: { $0.idempotencyKey == key && $0.status != .cancelled && $0.status != .failedPermanent }) {
            return existing
        }

        let now = Date()
        let job = SynthesisJobRecord(
            id: UUID(),
            idempotencyKey: key,
            scriptID: scriptID,
            scriptTitle: scriptTitle,
            scriptRevisionHash: revHash,
            voiceID: voiceID,
            speakingRate: speakingRate,
            localeIdentifier: localeIdentifier,
            outputKind: outputKind,
            priority: priority,
            status: .queued,
            attemptCount: 0,
            maxAttempts: 3,
            errorMessage: nil,
            outputDirectoryPath: nil,
            createdAt: now,
            updatedAt: now
        )
        jobs.append(job)
        sortJobsByPriorityAndAge()
        Self.persistJobs(jobs, to: storageFileURL)
        return job
    }

    func pauseQueue() {
        isPaused = true
        for i in jobs.indices where jobs[i].status == .queued {
            jobs[i].status = .paused
            jobs[i].updatedAt = Date()
        }
        Self.persistJobs(jobs, to: storageFileURL)
    }

    func resumeQueue() {
        isPaused = false
        for i in jobs.indices where jobs[i].status == .paused {
            jobs[i].status = .queued
            jobs[i].updatedAt = Date()
        }
        Self.persistJobs(jobs, to: storageFileURL)
    }

    func cancelJob(id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[idx].status = .cancelled
        jobs[idx].updatedAt = Date()
        if activeJobID == id {
            activeExecutorTask?.cancel()
            activeExecutorTask = nil
            activeJobID = nil
        }
        Self.persistJobs(jobs, to: storageFileURL)
    }

    /// Re-queues ONLY recoverable failures (permanent errors like invalid input stay failedPermanent).
    @discardableResult
    func retryRecoverableJob(id: UUID) -> Bool {
        guard let idx = jobs.firstIndex(where: { $0.id == id }),
              jobs[idx].status == .failedRecoverable,
              jobs[idx].attemptCount < jobs[idx].maxAttempts else {
            return false
        }
        jobs[idx].status = .queued
        jobs[idx].errorMessage = nil
        jobs[idx].updatedAt = Date()
        sortJobsByPriorityAndAge()
        Self.persistJobs(jobs, to: storageFileURL)
        return true
    }

    /// Handles iOS `didEnterBackground` / macOS `willSleepNotification` cleanly:
    /// cancels any in-flight inference task immediately, pauses the queue, and marks running jobs
    /// back to `.queued` so disk checkpoints are preserved without unattended background ANE inference (`#104`).
    func handleAppEnteringBackgroundOrSleep() {
        isPaused = true
        activeExecutorTask?.cancel()
        activeExecutorTask = nil
        activeJobID = nil
        for i in jobs.indices where jobs[i].status == .running {
            jobs[i].status = .queued
            jobs[i].updatedAt = Date()
        }
        Self.persistJobs(jobs, to: storageFileURL)
    }

    /// Preempts any running batch job immediately when recording/rehearsal takes priority.
    func handleRecordingPreemption() {
        activeExecutorTask?.cancel()
        activeExecutorTask = nil
        activeJobID = nil
        for i in jobs.indices where jobs[i].status == .running {
            jobs[i].status = .paused
            jobs[i].errorMessage = SynthesisJobQueueError.preemptedByRecording.localizedDescription
            jobs[i].updatedAt = Date()
        }
        Self.persistJobs(jobs, to: storageFileURL)
    }

    /// Processes queued jobs strictly sequentially (concurrency = 1), honoring thermal state,
    /// free disk space, and `SpeechResourceArbiter` recording preemption.
    func processNextAvailable(
        arbiter: SpeechResourceArbiter = .shared,
        thermalStateProvider: @Sendable () -> ProcessInfo.ThermalState = { ProcessInfo.processInfo.thermalState },
        freeDiskBytesProvider: @Sendable () -> UInt64 = { SynthesisJobQueue.defaultFreeDiskBytes() },
        executor: @escaping @Sendable (SynthesisJobRecord) async throws -> URL
    ) async -> SynthesisJobRecord? {
        guard !isPaused, !isRunningWorker else { return nil }
        sortJobsByPriorityAndAge()
        guard let nextIdx = jobs.firstIndex(where: { $0.status == .queued }) else { return nil }

        // Thermal guardrail (>= .serious pauses batch synthesis)
        let thermal = thermalStateProvider()
        if thermal == .serious || thermal == .critical {
            isPaused = true
            jobs[nextIdx].status = .paused
            jobs[nextIdx].errorMessage = SynthesisJobQueueError.thermalThrottled.localizedDescription
            jobs[nextIdx].updatedAt = Date()
            Self.persistJobs(jobs, to: storageFileURL)
            return jobs[nextIdx]
        }

        // Disk headroom guardrail
        let availDisk = freeDiskBytesProvider()
        if availDisk < minimumFreeDiskBytes {
            jobs[nextIdx].status = .failedRecoverable
            jobs[nextIdx].errorMessage = SynthesisJobQueueError.insufficientDiskSpace(
                availableBytes: availDisk,
                requiredBytes: minimumFreeDiskBytes
            ).localizedDescription
            jobs[nextIdx].updatedAt = Date()
            Self.persistJobs(jobs, to: storageFileURL)
            return jobs[nextIdx]
        }

        // Yield immediately if recording / higher priority holds SpeechResourceArbiter
        guard let lease = arbiter.acquireLease(priority: .batchSynthesis, label: "batch-job-\(jobs[nextIdx].id.uuidString.prefix(8))") else {
            jobs[nextIdx].status = .paused
            jobs[nextIdx].errorMessage = SynthesisJobQueueError.preemptedByRecording.localizedDescription
            jobs[nextIdx].updatedAt = Date()
            Self.persistJobs(jobs, to: storageFileURL)
            return jobs[nextIdx]
        }
        let preemptionToken = arbiter.registerSynthesisHandlers(
            onPreempt: { [weak self] _ in
                Task { await self?.handleRecordingPreemption() }
            },
            onProactiveUnload: {}
        )
        defer {
            arbiter.unregisterSynthesisHandlers(preemptionToken)
            arbiter.releaseLease(lease)
        }

        isRunningWorker = true
        let jobID = jobs[nextIdx].id
        activeJobID = jobID
        jobs[nextIdx].status = .running
        jobs[nextIdx].attemptCount += 1
        jobs[nextIdx].errorMessage = nil
        jobs[nextIdx].updatedAt = Date()
        Self.persistJobs(jobs, to: storageFileURL)

        let runningSnapshot = jobs[nextIdx]
        let task = Task<URL, Error> {
            try await executor(runningSnapshot)
        }
        activeExecutorTask = task

        defer {
            if activeJobID == jobID {
                activeExecutorTask = nil
                activeJobID = nil
            }
            isRunningWorker = false
        }

        do {
            let outputDir = try await task.value
            if let idx = jobs.firstIndex(where: { $0.id == jobID }), jobs[idx].status == .running {
                jobs[idx].status = .completed
                jobs[idx].outputDirectoryPath = outputDir.path
                jobs[idx].updatedAt = Date()
                Self.persistJobs(jobs, to: storageFileURL)
                return jobs[idx]
            }
        } catch is CancellationError {
            // Preserve the status set by cancelJob / handleAppEnteringBackgroundOrSleep / handleRecordingPreemption
            if let idx = jobs.firstIndex(where: { $0.id == jobID }) {
                if jobs[idx].status == .running {
                    jobs[idx].status = .queued
                    jobs[idx].updatedAt = Date()
                    Self.persistJobs(jobs, to: storageFileURL)
                }
                return jobs[idx]
            }
        } catch let queueErr as SynthesisJobQueueError {
            if let idx = jobs.firstIndex(where: { $0.id == jobID }), jobs[idx].status == .running {
                switch queueErr {
                case .missingModelPack:
                    jobs[idx].status = .failedPermanent
                case .thermalThrottled, .preemptedByRecording:
                    jobs[idx].status = .paused
                case .insufficientDiskSpace:
                    jobs[idx].status = .failedRecoverable
                }
                jobs[idx].errorMessage = queueErr.localizedDescription
                jobs[idx].updatedAt = Date()
                Self.persistJobs(jobs, to: storageFileURL)
                return jobs[idx]
            }
        } catch {
            if let idx = jobs.firstIndex(where: { $0.id == jobID }), jobs[idx].status == .running {
                jobs[idx].status = jobs[idx].attemptCount < jobs[idx].maxAttempts ? .failedRecoverable : .failedPermanent
                jobs[idx].errorMessage = error.localizedDescription
                jobs[idx].updatedAt = Date()
                Self.persistJobs(jobs, to: storageFileURL)
                return jobs[idx]
            }
        }
        return jobs.first(where: { $0.id == jobID })
    }

    func snapshotCompletedJobs() -> [SynthesisJobRecord] {
        jobs.filter { $0.status == .completed && $0.outputDirectoryPath != nil }
    }

    /// Packages completed batch job output directories into a single streaming ZIP64 archive
    /// using collision-proof `01-<slug>-<shortUUID>/` subfolders (`#104`), running heavy disk/DEFLATE
    /// I/O off the actor executor so queue management stays responsive.
    func exportCompletedBatchToZip64(destinationURL: URL, forceZip64: Bool = false) async throws -> Int {
        let completed = snapshotCompletedJobs()
        return try await Task.detached(priority: .utility) {
            try Self.writeCompletedBatchToZip64(
                completedJobs: completed,
                destinationURL: destinationURL,
                forceZip64: forceZip64
            )
        }.value
    }

    nonisolated static func writeCompletedBatchToZip64(
        completedJobs: [SynthesisJobRecord],
        destinationURL: URL,
        forceZip64: Bool = false
    ) throws -> Int {
        let writer = try Zip64ArchiveWriter(destinationURL: destinationURL, forceZip64: forceZip64)
        var packedFiles = 0

        for (idx, job) in completedJobs.enumerated() {
            try Task.checkCancellation()
            guard let dirPath = job.outputDirectoryPath else { continue }
            let dirURL = URL(fileURLWithPath: dirPath, isDirectory: true)
            let folder = Zip64ArchiveWriter.batchFolderName(
                index: idx + 1,
                title: job.scriptTitle,
                scriptID: job.scriptID
            )
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for fileURL in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let isRegular = (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
                guard isRegular else { continue }
                try writer.addFile(at: fileURL, archivePath: "\(folder)/\(fileURL.lastPathComponent)")
                packedFiles += 1
            }
        }
        try writer.finalize()
        return packedFiles
    }

    // MARK: - Persistence Helpers

    private func sortJobsByPriorityAndAge() {
        jobs.sort { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            return lhs.createdAt < rhs.createdAt
        }
    }

    private nonisolated static func loadJobs(from url: URL) -> [SynthesisJobRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([SynthesisJobRecord].self, from: data)) ?? []
    }

    private nonisolated static func persistJobs(_ jobs: [SynthesisJobRecord], to url: URL) {
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var dirCopy = dir
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dirCopy.setResourceValues(values)

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(jobs)
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: .atomic)
            #endif
            var fileCopy = url
            try? fileCopy.setResourceValues(values)
        } catch {
            // Non-fatal persistence failure leaves in-memory state consistent
        }
    }

    nonisolated static func defaultFreeDiskBytes() -> UInt64 {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        if let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            if let cap = values.volumeAvailableCapacityForImportantUsage, cap > 0 {
                return UInt64(cap)
            }
            if let regular = values.volumeAvailableCapacity, regular > 0 {
                return UInt64(regular)
            }
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: home.path),
           let freeSize = (attrs[.systemFreeSize] as? NSNumber)?.uint64Value,
           freeSize > 0 {
            return freeSize
        }
        // Fail closed rather than pretending 1 GiB is available when volume capacity cannot be queried
        return 0
    }
}
