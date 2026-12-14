//
//  TakeSessionController.swift
//  Dante for Creators
//
//  Single-source-of-truth take recording & pacing coordinator owned by
//  NotchOverlayController and shared across Pinned, Floating, Fullscreen,
//  and External Mirror views.
//

import Foundation
import Observation

@Observable
@MainActor
final class TakeSessionController {
    struct FinalizedTake: Equatable {
        let record: TakeTranscriptRecord
        let summary: TakeSummary
        let roughCutSummary: RoughCutSummary?

        init(
            record: TakeTranscriptRecord,
            summary: TakeSummary,
            roughCutSummary: RoughCutSummary? = nil
        ) {
            self.record = record
            self.summary = summary
            self.roughCutSummary = roughCutSummary
        }
    }

    @ObservationIgnored private var pacingEngine: PacingCoachEngine
    @ObservationIgnored private var timelineRecorder: TakeTimelineRecorder
    @ObservationIgnored private let clock: () -> TimeInterval
    @ObservationIgnored private var hasUnpersistedMutations: Bool = false
    @ObservationIgnored private var completedAt: TimeInterval? = nil
    @ObservationIgnored private var lastRecordedCharacterOffset: Int = 0
    @ObservationIgnored private(set) var lastPersistedTakeID: UUID? = nil

    private(set) var scriptID: UUID? = nil
    private(set) var scriptTitle: String = "Untitled Script"
    private(set) var targetWPM: Int = ScriptMetrics.defaultWPM
    private(set) var localeIdentifier: String? = nil
    private(set) var paceSnapshot: PaceSnapshot? = nil
    private(set) var isOBSAnchored: Bool = false
    private(set) var isAwaitingOBSStart: Bool = false
    private(set) var obsSyncStatusMessage: String? = nil
    private(set) var timerAnchorDate: Date? = nil
    private(set) var finalizedSnapshot: FinalizedTake? = nil
    private(set) var pendingOBSOutputFilename: String? = nil
    private(set) var localCleanFeedFilename: String? = nil
    private(set) var didPersistLastTake: Bool = false

    init(
        script: PromptScript = PromptScript(""),
        targetWPM: Int = ScriptMetrics.defaultWPM,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.pacingEngine = PacingCoachEngine(script: script, targetWPM: targetWPM)
        self.timelineRecorder = TakeTimelineRecorder(script: script)
        self.targetWPM = ScriptMetrics.clampedWPM(targetWPM)
        self.clock = clock
    }

    var currentSessionID: UUID {
        timelineRecorder.currentSessionID
    }

    var hasMeaningfulContent: Bool {
        timelineRecorder.hasMeaningfulContent
    }

    func beginSession(
        script: PromptScript,
        pageIndex: Int = 0,
        chapterTitle: String? = nil,
        scriptID: UUID?,
        scriptTitle: String,
        targetWPM: Int,
        anchorTimestamp: TimeInterval? = nil,
        obsAnchored: Bool = false,
        awaitingOBSStart: Bool = false,
        awaitingPreRoll: Bool = false,
        initialMarkerKind: TakeMarkerKind = .chapter,
        localeIdentifier: String? = nil
    ) {
        let safeWPM = ScriptMetrics.clampedWPM(targetWPM)
        self.scriptID = scriptID
        self.scriptTitle = scriptTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Untitled Script"
            : scriptTitle
        self.targetWPM = safeWPM
        self.localeIdentifier = ScriptLanguageVariants.normalizeLocaleIdentifier(localeIdentifier)

        self.pacingEngine = PacingCoachEngine(
            script: script,
            targetWPM: safeWPM,
            initialPageIndex: pageIndex
        )
        self.timelineRecorder = TakeTimelineRecorder(
            script: script,
            initialPageIndex: pageIndex,
            initialChapterTitle: chapterTitle,
            initialMarkerKind: initialMarkerKind
        )

        self.paceSnapshot = nil
        self.isOBSAnchored = false
        self.isAwaitingOBSStart = awaitingOBSStart
        self.obsSyncStatusMessage = nil
        self.finalizedSnapshot = nil
        self.pendingOBSOutputFilename = nil
        self.localCleanFeedFilename = nil
        self.didPersistLastTake = false
        self.completedAt = nil
        self.lastRecordedCharacterOffset = 0
        self.lastPersistedTakeID = nil
        self.hasUnpersistedMutations = false

        if let anchorTimestamp {
            let label = obsAnchored ? "OBS Record Start" : "Take Start"
            timelineRecorder.anchorStart(
                at: anchorTimestamp,
                label: label,
                isOBSAnchored: obsAnchored
            )
            pacingEngine.anchorStart(at: anchorTimestamp)
            self.isOBSAnchored = obsAnchored
            self.timerAnchorDate = Date().addingTimeInterval(anchorTimestamp - clock())
        } else if awaitingOBSStart || awaitingPreRoll {
            self.timerAnchorDate = nil
        } else {
            self.timerAnchorDate = Date()
        }
    }

    /// Anchors the active take timeline to frame 0 of a local macOS CFR clean-feed recording
    /// so `RoughCutBuilder` FCPXML/EDL exports link directly to the recorded `.mov` with 0-frame drift.
    func attachLocalCleanFeedRecording(
        filename: String,
        anchorSystemUptime: TimeInterval
    ) {
        guard let cleanFilename = OBSWebSocketProtocol.sanitizeOutputFilename(filename) else {
            return
        }
        localCleanFeedFilename = cleanFilename
        pendingOBSOutputFilename = cleanFilename
        isOBSAnchored = false
        isAwaitingOBSStart = false
        timelineRecorder.anchorStart(
            at: anchorSystemUptime,
            label: "Local Clean-Feed Record Start",
            isOBSAnchored: false
        )
        pacingEngine.anchorStart(at: anchorSystemUptime)
        timerAnchorDate = Date().addingTimeInterval(anchorSystemUptime - clock())
        hasUnpersistedMutations = true
    }

    /// Stamps the local elapsed-timer anchor when active reading actually starts
    /// (for example, after a pre-roll countdown completes or is skipped), while
    /// preserving any OBS-anchored start timestamp that arrived mid-pre-roll.
    func markLiveStart() {
        guard !isOBSAnchored && localCleanFeedFilename == nil else { return }
        timerAnchorDate = Date()
    }

    func anchorToOBSStart(at timestamp: TimeInterval) {
        timelineRecorder.anchorStart(at: timestamp, label: "OBS Record Start", isOBSAnchored: true)
        pacingEngine.anchorStart(at: timestamp)
        isOBSAnchored = true
        isAwaitingOBSStart = false
        obsSyncStatusMessage = nil
        timerAnchorDate = Date().addingTimeInterval(timestamp - clock())
        if timelineRecorder.hasMeaningfulContent {
            hasUnpersistedMutations = true
        }
    }

    func failOBSArming(message: String) {
        isAwaitingOBSStart = false
        obsSyncStatusMessage = message
        timerAnchorDate = Date()
    }

    func clearOBSSyncStatusMessage() {
        obsSyncStatusMessage = nil
    }

    func recordProgress(
        characterOffset: Int,
        at timestamp: TimeInterval? = nil,
        isRetake: Bool = false,
        overlayContent: OverlayContent? = nil
    ) {
        guard !isAwaitingOBSStart else { return }
        let now = timestamp ?? clock()
        let clampedOffset = max(0, characterOffset)
        let prevRetakes = pacingEngine.retakeCount
        let snapshot = pacingEngine.recordProgress(
            characterOffset: clampedOffset,
            at: now,
            isRetake: isRetake
        )
        timelineRecorder.recordProgress(
            characterOffset: clampedOffset,
            at: now,
            isRetake: isRetake
        )
        if timelineRecorder.hasMeaningfulContent {
            hasUnpersistedMutations = true
        }
        if isRetake || pacingEngine.retakeCount > prevRetakes || (completedAt != nil && clampedOffset != lastRecordedCharacterOffset) {
            completedAt = nil
        }
        lastRecordedCharacterOffset = clampedOffset

        // Only publish observable pace updates when visible display fields change (avoids 20 Hz redraws).
        if paceSnapshot == nil
            || paceSnapshot?.rollingWPM != snapshot.rollingWPM
            || paceSnapshot?.deltaSeconds != snapshot.deltaSeconds
            || paceSnapshot?.status != snapshot.status {
            paceSnapshot = snapshot
        }

        if let overlayContent {
            if overlayContent.livePaceWPM != snapshot.rollingWPM {
                overlayContent.livePaceWPM = snapshot.rollingWPM
            }
            if overlayContent.livePaceDeltaSeconds != snapshot.deltaSeconds {
                overlayContent.livePaceDeltaSeconds = snapshot.deltaSeconds
            }
            let elapsedInt = Int(snapshot.elapsedSeconds)
            if overlayContent.liveElapsedSeconds != elapsedInt {
                overlayContent.liveElapsedSeconds = elapsedInt
            }
        }
    }

    func switchToPage(
        index: Int,
        script: PromptScript,
        chapterTitle: String? = nil,
        markerKind: TakeMarkerKind? = nil,
        at timestamp: TimeInterval? = nil
    ) {
        let now = timestamp ?? clock()
        pacingEngine.switchToPage(index: index, script: script, at: now)
        timelineRecorder.switchToPage(
            index: index,
            script: script,
            chapterTitle: chapterTitle,
            markerKind: markerKind,
            at: now
        )
        completedAt = nil
        lastRecordedCharacterOffset = 0
        if timelineRecorder.hasMeaningfulContent {
            hasUnpersistedMutations = true
        }
    }

    func updateLiveScript(_ script: PromptScript) {
        pacingEngine.updateLiveScript(script)
        timelineRecorder.updateLiveScript(script)
    }

    func updateScript(
        _ script: PromptScript,
        preservingCharacterOffset offset: Int,
        at timestamp: TimeInterval? = nil
    ) {
        let now = timestamp ?? clock()
        let clamped = max(0, min(offset, script.characterCount))
        pacingEngine.updateScript(script, preservingCharacterOffset: clamped, at: now)
        timelineRecorder.updateScript(script, preservingCharacterOffset: clamped, at: now)
        lastRecordedCharacterOffset = clamped
        completedAt = nil
        if timelineRecorder.hasMeaningfulContent {
            hasUnpersistedMutations = true
        }
    }

    func addManualMarker(label: String, at timestamp: TimeInterval? = nil) {
        guard !isAwaitingOBSStart else { return }
        let now = timestamp ?? clock()
        timelineRecorder.addManualMarker(label: label, at: now)
        completedAt = nil
        hasUnpersistedMutations = true
    }

    func recordPendingOBSOutputFilename(_ rawFilename: String?) {
        guard let clean = OBSWebSocketProtocol.sanitizeOutputFilename(rawFilename) else { return }
        pendingOBSOutputFilename = clean
        if finalizedSnapshot != nil {
            hasUnpersistedMutations = true
        }
    }

    func currentSummary(at timestamp: TimeInterval? = nil) -> TakeSummary {
        pacingEngine.makeSummary(at: timestamp ?? completedAt ?? clock())
    }

    func currentRecord(at timestamp: TimeInterval? = nil, createdAt: Date = Date()) -> TakeTranscriptRecord {
        timelineRecorder.makeRecord(
            at: timestamp ?? completedAt ?? clock(),
            scriptTitle: scriptTitle,
            targetWPM: targetWPM,
            scriptID: scriptID,
            obsOutputFilename: pendingOBSOutputFilename,
            createdAt: createdAt,
            localeIdentifier: localeIdentifier
        )
    }

    /// Finalizes and persists the active take idempotently (upsert by stable `sessionID`).
    /// Skips persistence for empty 0-word aborted sessions and `#if BENCHMARK` runs.
    @discardableResult
    func finalizeAndPersist(
        at timestamp: TimeInterval? = nil,
        createdAt: Date = Date(),
        store: TakeHistoryStore,
        obsOutputFilename: String? = nil,
        isCompletionFreeze: Bool = false,
        roughCutOptions: RoughCutOptions = .default
    ) -> FinalizedTake? {
        if let obsOutputFilename,
           let sanitized = OBSWebSocketProtocol.sanitizeOutputFilename(obsOutputFilename),
           pendingOBSOutputFilename != sanitized {
            pendingOBSOutputFilename = sanitized
            hasUnpersistedMutations = true
        }

        guard timelineRecorder.hasMeaningfulContent else { return nil }

        if !hasUnpersistedMutations, let cached = finalizedSnapshot {
            return cached
        }

        let effectiveTimestamp = completedAt ?? timestamp ?? clock()
        if isCompletionFreeze {
            completedAt = effectiveTimestamp
        }

        let summary = pacingEngine.makeSummary(at: effectiveTimestamp)
        let record = timelineRecorder.makeRecord(
            at: effectiveTimestamp,
            scriptTitle: scriptTitle,
            targetWPM: targetWPM,
            scriptID: scriptID,
            obsOutputFilename: pendingOBSOutputFilename,
            createdAt: createdAt,
            localeIdentifier: localeIdentifier
        )

        #if !BENCHMARK
        let saved = store.saveTake(
            record: record,
            summary: summary,
            scriptID: scriptID,
            obsAnchored: isOBSAnchored,
            obsOutputFilename: pendingOBSOutputFilename,
            roughCutOptions: roughCutOptions
        )
        didPersistLastTake = (saved != nil)
        #else
        didPersistLastTake = false
        #endif

        let roughCutSummary: RoughCutSummary? = record.wordTimings.isEmpty
            ? nil
            : RoughCutBuilder.build(from: record, options: roughCutOptions).summary
        let finalized = FinalizedTake(
            record: record,
            summary: summary,
            roughCutSummary: roughCutSummary
        )
        finalizedSnapshot = finalized
        if didPersistLastTake {
            lastPersistedTakeID = record.id
        }
        hasUnpersistedMutations = false
        return finalized
    }
}
