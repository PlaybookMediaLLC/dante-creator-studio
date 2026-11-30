//
//  RehearsalCoordinator.swift
//  Dante for Creators
//
//  Explicit finite-state machine for Rehearsal Studio (`#98`) + `#101b` Acoustic Isolation
//  verification harness:
//  - States: idle -> generating / stageCueOnly -> referencePlaying -> awaitingHuman ->
//    listening -> analyzing -> review -> idle (plus cancelled -> idle).
//  - Launch gate: requires `spokenWordCount > 0 || timedSilentCueCount > 0`.
//  - Lazy mic consent: requests microphone permission ONLY when entering `.awaitingHuman`/`.listening`,
//    falling back cleanly to listen-only mode if denied.
//  - VoiceOver safety: signals turn readiness BEFORE acoustic drain completes (never emitting
//    VoiceOver speech announcements once entering `.listening`).
//  - Simultaneous headset shadowing stays strictly feature-flagged OFF until `#101b` passes.
//

import AVFoundation
import DanteSynthesisKit
import Foundation
import Observation
import os

nonisolated enum RehearsalState: Equatable, Sendable {
    case idle
    case generating
    case stageCueOnly(cueLabel: String, remainingSeconds: Double)
    case referencePlaying
    case awaitingHuman
    case listening
    case analyzing
    case review
    case cancelled(reason: String)

    var isActiveSession: Bool {
        switch self {
        case .idle, .cancelled:
            return false
        default:
            return true
        }
    }

    var allowsVoiceOverSpeechAnnouncement: Bool {
        // Never emit VoiceOver spoken announcements once listening begins (`#98`)
        if case .listening = self { return false }
        return true
    }
}

nonisolated struct RehearsalPassage: Identifiable, Equatable, Sendable {
    let id: String
    let pageIndex: Int
    let rawText: String
    let spokenWordCount: Int
    let timedSilentCueSeconds: Double
    let isStageCueOnly: Bool
}

nonisolated struct RehearsalProductionHandoff: Equatable, Sendable {
    let scriptID: UUID
    let targetWPM: Int
    let startCharacterOffset: Int
}

// MARK: - #101b Acoustic Isolation Verification Harness & Hardware Matrix Report

nonisolated enum AcousticRouteMatrixCase: String, CaseIterable, Codable, Sendable {
    case wiredHeadphones
    case bluetoothAirPods
    case airPlay
    case builtInSpeaker
    case usbAudioInterface
    case macOSWithOBS
}

nonisolated struct AcousticIsolationMeasurement: Equatable, Codable, Sendable {
    let routeCase: AcousticRouteMatrixCase
    /// Peak RMS measured on microphone/camera PCM while `AudioInputGate` was closed during cue playback.
    let gatedMicPeakRMS: Float
    /// Number of false `PromptMatcher` character advances observed during cue playback.
    let falseMatcherAdvanceChars: Int
    /// Whether `AudioRoutePolicy` permitted live private cues on this route.
    let policyPermittedLiveCues: Bool
    /// Passes `#101b` iff zero false matcher advances AND either cues were blocked or leakage stays below -54 dBFS (`0.002`).
    var passed: Bool {
        let rmsClean = !policyPermittedLiveCues || gatedMicPeakRMS < 0.002
        return falseMatcherAdvanceChars == 0 && rmsClean
    }
}

nonisolated struct AcousticIsolationMatrixReport: Equatable, Codable, Sendable {
    let measuredAt: Date
    let hardwareModel: String
    let osVersion: String
    let measurements: [AcousticIsolationMeasurement]

    /// Simultaneous headset shadowing may ONLY be enabled after every validated hardware matrix case passes (`#101b`).
    var allCasesPassed: Bool {
        !measurements.isEmpty && measurements.allSatisfy(\.passed)
    }
}

enum AcousticIsolationVerifier {
    /// Verifies that synthetic playback audio fed while `AudioInputGate` is closed produces
    /// zero accepted mic frames and zero false `PromptMatcher` cursor advances (`#101b`).
    static func verifyGateIsolation(
        scriptText: String,
        simulatedCueTranscript: String,
        gate: AudioInputGate = AudioInputGate()
    ) -> (acceptedSamplesWhileClosed: Int, falseMatcherAdvances: Int) {
        let hold = gate.close()
        defer { gate.open(token: hold.token) }

        var matcher = PromptMatcher(source: PromptScript(scriptText))
        let baselineChars = matcher.recognizedCharacterCount
        var acceptedSamples = 0

        // Simulate 480-sample audio frames arriving on tap callback while gate is closed
        for _ in 0..<20 {
            let snap = gate.snapshot()
            if snap.isOpen {
                acceptedSamples += 480
                _ = matcher.match(transcript: simulatedCueTranscript)
            }
        }

        let advance = max(0, matcher.recognizedCharacterCount - baselineChars)
        return (acceptedSamples, advance)
    }
}

// MARK: - RehearsalCoordinator State Machine

@Observable
@MainActor
final class RehearsalCoordinator {
    private(set) var state: RehearsalState = .idle
    private(set) var mode: RehearsalPracticeMode = .sentenceShadowing
    private(set) var passages: [RehearsalPassage] = []
    private(set) var currentPassageIndex: Int = 0
    private(set) var listenOnlyMode: Bool = false
    private(set) var currentMetrics: RehearsalTurnMetrics?
    private(set) var statusBanner: String?
    private(set) var isSimultaneousShadowingAllowed: Bool = false

    var selectedVoiceID: String = SpeechVoiceCatalog.defaultKokoroEnglishVoiceID
    var speakingRate: Double = 1.0
    var targetWPM: Int = ScriptMetrics.defaultWPM
    var telemetryOptInEnabled: Bool = false
    var localeIdentifier: String = "en-US"

    /// Injectable microphone permission requester (defaults to lazy OS authorization request).
    @ObservationIgnored var requestMicrophonePermission: @MainActor () async -> Bool = {
        await RehearsalCoordinator.defaultRequestMicrophonePermission()
    }

    /// Optional earcon/haptic hook invoked BEFORE acoustic drain finishes (VoiceOver-safe `#98`).
    @ObservationIgnored var onPreTurnReadinessSignal: (@MainActor () -> Void)?

    /// Swift 6 Sendable teardown box so `deinit` never reads `@MainActor`-isolated stored properties directly.
    private nonisolated final class TeardownHandles: @unchecked Sendable {
        let routingCoordinator: AudioRoutingCoordinator
        var emergencyHaltToken: UUID?
        var stageCueTimerTask: Task<Void, Never>?

        init(routingCoordinator: AudioRoutingCoordinator) {
            self.routingCoordinator = routingCoordinator
        }
    }

    @ObservationIgnored private let teardownLock: OSAllocatedUnfairLock<TeardownHandles>
    @ObservationIgnored private let tableRead: TableReadController
    @ObservationIgnored private let routingCoordinator: AudioRoutingCoordinator
    @ObservationIgnored private let arbiter: SpeechResourceArbiter
    @ObservationIgnored private let sessionStore: RehearsalSessionStore
    @ObservationIgnored private var activeScriptID: UUID = UUID()
    @ObservationIgnored private var activeScriptTitle: String = ""
    @ObservationIgnored private var activeDictionary: PronunciationDictionary = PronunciationDictionary()
    @ObservationIgnored private var turnStartDate: Date?
    @ObservationIgnored private var activeLease: SpeechResourceLease?

    init(
        tableRead: TableReadController? = nil,
        routingCoordinator: AudioRoutingCoordinator = .shared,
        arbiter: SpeechResourceArbiter = .shared,
        sessionStore: RehearsalSessionStore = RehearsalSessionStore()
    ) {
        self.routingCoordinator = routingCoordinator
        self.arbiter = arbiter
        self.sessionStore = sessionStore
        self.teardownLock = OSAllocatedUnfairLock(initialState: TeardownHandles(routingCoordinator: routingCoordinator))
        self.tableRead = tableRead ?? TableReadController(
            routingCoordinator: routingCoordinator,
            arbiter: arbiter
        )

        self.tableRead.onPlaybackStarted = { [weak self] in
            self?.markReferencePlaybackStarted()
        }
        self.tableRead.onPlaybackFinishedAndDrained = { [weak self] in
            self?.handleReferencePlaybackCompletedAndDrained()
        }
        self.tableRead.onSynthesisFailed = { [weak self] message in
            self?.cancelGeneration(reason: message)
        }

        let token = routingCoordinator.registerEmergencyHaltHandler { [weak self] reason in
            self?.handleBackgroundOrShutdown(reason: reason)
        }
        teardownLock.withLock { $0.emergencyHaltToken = token }
    }

    deinit {
        let (coord, token, timerTask) = teardownLock.withLock { handles -> (AudioRoutingCoordinator, UUID?, Task<Void, Never>?) in
            let t = handles.emergencyHaltToken
            let task = handles.stageCueTimerTask
            handles.emergencyHaltToken = nil
            handles.stageCueTimerTask = nil
            return (handles.routingCoordinator, t, task)
        }
        timerTask?.cancel()
        if let token {
            Task { @MainActor in
                coord.unregisterEmergencyHaltHandler(token)
            }
        }
    }

    /// Lazy OS microphone permission request invoked only when the creator enters a speaking turn.
    static func defaultRequestMicrophonePermission() async -> Bool {
        #if os(iOS)
        return await AVAudioApplication.requestRecordPermission()
        #elseif os(macOS)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
        #else
        return false
        #endif
    }

    var currentPassage: RehearsalPassage? {
        guard currentPassageIndex >= 0 && currentPassageIndex < passages.count else { return nil }
        return passages[currentPassageIndex]
    }

    /// Seeds script metadata before rehearsal starts so early "Start Production Shoot" carries the true script ID & WPM.
    func configureContext(
        scriptID: UUID,
        scriptTitle: String,
        targetWPM: Int,
        dictionary: PronunciationDictionary? = nil
    ) {
        self.activeScriptID = scriptID
        self.activeScriptTitle = scriptTitle
        self.targetWPM = ScriptMetrics.clampedWPM(targetWPM)
        if let dictionary {
            self.activeDictionary = dictionary
        }
    }

    /// Keeps the active rehearsal dictionary in sync when the creator adds an ASR alias mid-session.
    func updateDictionary(_ dictionary: PronunciationDictionary) {
        self.activeDictionary = dictionary
    }

    /// Evaluates `#98` launch gate: requires `spokenWordCount > 0 || timedSilentCueCount > 0`.
    static func canLaunchRehearsal(pages: [String]) -> Bool {
        let joined = pages.joined(separator: "\n\n")
        let spokenCount = PromptScript(joined).words.filter { !$0.isAnnotation }.count
        let timedCueCount = StageCueParser.parse(joined).filter { $0.timingSemantics.silenceSeconds > 0 }.count
        return spokenCount > 0 || timedCueCount > 0
    }

    /// Splits a script into rehearsal passages according to the chosen `RehearsalPracticeMode`.
    static func buildPassages(pages: [String], mode: RehearsalPracticeMode) -> [RehearsalPassage] {
        var result: [RehearsalPassage] = []
        for (pageIdx, rawPage) in pages.enumerated() {
            let trimmed = rawPage.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let spokenCount = PromptScript(trimmed).words.filter { !$0.isAnnotation }.count
            let timedSilence = StageCueParser.totalExplicitSilenceSeconds(in: trimmed)

            // Annotation-only slide (e.g. `[demo 15s]` in `.presentationNotes`) -> `.stageCueOnly`
            if spokenCount == 0 && timedSilence > 0 {
                result.append(RehearsalPassage(
                    id: "cue-p\(pageIdx)",
                    pageIndex: pageIdx,
                    rawText: trimmed,
                    spokenWordCount: 0,
                    timedSilentCueSeconds: timedSilence,
                    isStageCueOnly: true
                ))
                continue
            }
            guard spokenCount > 0 else { continue }

            switch mode {
            case .fullRead, .presentationNotes, .interviewRehearsal:
                result.append(RehearsalPassage(
                    id: "page-\(pageIdx)",
                    pageIndex: pageIdx,
                    rawText: trimmed,
                    spokenWordCount: spokenCount,
                    timedSilentCueSeconds: timedSilence,
                    isStageCueOnly: false
                ))

            case .paragraphLoop:
                let paragraphs = trimmed
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .components(separatedBy: "\n\n")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                for (pIdx, para) in paragraphs.enumerated() {
                    let pWords = PromptScript(para).words.filter { !$0.isAnnotation }.count
                    let pSilence = StageCueParser.totalExplicitSilenceSeconds(in: para)
                    guard pWords > 0 || pSilence > 0 else { continue }
                    result.append(RehearsalPassage(
                        id: "p\(pageIdx)-para\(pIdx)",
                        pageIndex: pageIdx,
                        rawText: para,
                        spokenWordCount: pWords,
                        timedSilentCueSeconds: pSilence,
                        isStageCueOnly: pWords == 0 && pSilence > 0
                    ))
                }

            case .sentenceShadowing:
                let slices = StageCueParser.extractSpokenSlices(from: trimmed)
                for (sIdx, slice) in slices.enumerated() {
                    let units = SpeechSynthesisPlanner.splitIntoSentenceUnits(slice: slice)
                    for (uIdx, unit) in units.enumerated() {
                        let wCount = PromptScript(unit.text).words.filter { !$0.isAnnotation }.count
                        guard wCount > 0 else { continue }
                        result.append(RehearsalPassage(
                            id: "p\(pageIdx)-s\(sIdx)-u\(uIdx)",
                            pageIndex: pageIdx,
                            rawText: unit.text,
                            spokenWordCount: wCount,
                            timedSilentCueSeconds: 0,
                            isStageCueOnly: false
                        ))
                    }
                }
            }
        }
        return result
    }

    // MARK: - State Machine Transitions

    /// Starts a rehearsal session for `scriptID` / `pages`.
    @discardableResult
    func startSession(
        scriptID: UUID,
        scriptTitle: String,
        pages: [String],
        mode: RehearsalPracticeMode,
        dictionary: PronunciationDictionary = PronunciationDictionary(),
        targetWPM: Int = ScriptMetrics.defaultWPM
    ) -> Bool {
        guard Self.canLaunchRehearsal(pages: pages) else {
            statusBanner = "Add spoken script lines or timed [pause] cues before starting Rehearsal Studio."
            state = .idle
            return false
        }

        let built = Self.buildPassages(pages: pages, mode: mode)
        guard !built.isEmpty else {
            statusBanner = "No rehearsal passages found."
            state = .idle
            return false
        }

        self.activeScriptID = scriptID
        self.activeScriptTitle = scriptTitle
        self.activeDictionary = dictionary
        self.mode = mode
        self.targetWPM = ScriptMetrics.clampedWPM(targetWPM)
        self.passages = built
        self.currentPassageIndex = 0
        self.listenOnlyMode = false
        self.currentMetrics = nil
        self.statusBanner = nil

        routingCoordinator.setMode(.turnBasedRehearsal)
        enterCurrentPassage()
        return true
    }

    private func setStageCueTimerTask(_ task: Task<Void, Never>?) {
        let previous = teardownLock.withLock { handles -> Task<Void, Never>? in
            let prev = handles.stageCueTimerTask
            handles.stageCueTimerTask = task
            return prev
        }
        previous?.cancel()
    }

    private func enterCurrentPassage() {
        setStageCueTimerTask(nil)
        releaseLeaseIfHeld()
        tableRead.stop()

        guard let passage = currentPassage else {
            finishSession()
            return
        }

        // Annotation-only slide -> `.stageCueOnly` visual countdown without aborting!
        if passage.isStageCueOnly {
            let duration = max(1.0, passage.timedSilentCueSeconds)
            state = .stageCueOnly(cueLabel: passage.rawText, remainingSeconds: duration)
            let task = Task { @MainActor [weak self] in
                var remaining = duration
                while remaining > 0 && !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    remaining = max(0, remaining - 0.25)
                    guard let self, case .stageCueOnly(let label, _) = self.state else { return }
                    self.state = .stageCueOnly(cueLabel: label, remainingSeconds: remaining)
                }
                guard let self, !Task.isCancelled else { return }
                self.completeStageCueOnly()
            }
            setStageCueTimerTask(task)
            return
        }

        state = .generating
        activeLease = arbiter.acquireLease(priority: .rehearsalTurn, label: "rehearsal-ref")
        tableRead.selectedVoiceID = selectedVoiceID
        tableRead.speakingRate = speakingRate
        tableRead.localeIdentifier = localeIdentifier
        tableRead.startTableRead(
            scriptID: activeScriptID,
            pages: [passage.rawText],
            dictionary: activeDictionary,
            autoPlay: true
        )
    }

    /// Transitions `generating -> referencePlaying` when first chunk begins playing.
    func markReferencePlaybackStarted() {
        guard state == .generating || state == .review || state == .awaitingHuman else { return }
        state = .referencePlaying
    }

    /// Supports `referencePlaying -> referencePlaying` and `review -> referencePlaying` seek.
    func seekReference(toSeconds seconds: Double) {
        guard state == .referencePlaying || state == .review else { return }
        tableRead.seek(toSeconds: seconds)
        state = .referencePlaying
    }

    /// Interrupts active reference playback cleanly through the `#101a` dynamic acoustic drain
    /// (keeping `AudioInputGate` closed until drain finishes) before transitioning to `.awaitingHuman`
    /// and launching the human speaking turn.
    func interruptReferenceAndDrainForHumanTurn() {
        guard state == .referencePlaying || state == .generating else { return }
        statusBanner = "Draining reference audio before microphone opens…"
        tableRead.handoffToTeleprompter { [weak self] in
            guard let self else { return }
            self.statusBanner = nil
            self.handleReferencePlaybackCompletedAndDrained()
            Task { @MainActor [weak self] in
                await self?.beginHumanTurn()
            }
        }
    }

    /// Transitions `referencePlaying -> awaitingHuman` after `.dataPlayedBack` + `#101a` dynamic drain.
    /// Signals VoiceOver-safe non-speech readiness BEFORE entering `.listening`.
    func handleReferencePlaybackCompletedAndDrained() {
        guard state == .referencePlaying || state == .generating else { return }
        releaseLeaseIfHeld()
        onPreTurnReadinessSignal?()
        state = .awaitingHuman
    }

    /// Requests lazy microphone consent when entering human speaking turn (`#98`).
    /// Degrades cleanly to listen-only mode (`awaitingHuman -> referencePlaying`) if mic permission is denied.
    func beginHumanTurn() async {
        guard state == .awaitingHuman || state == .review else { return }
        let granted = await requestMicrophonePermission()
        guard state == .awaitingHuman || state == .review else { return }

        if !granted {
            listenOnlyMode = true
            statusBanner = "Microphone access denied — continuing in listen-only reference mode."
            state = .referencePlaying
            return
        }

        guard routingCoordinator.isMicCaptureAllowed else {
            statusBanner = "Waiting for reference playback audio gate to drain…"
            return
        }

        listenOnlyMode = false
        statusBanner = nil
        turnStartDate = Date()
        state = .listening
    }

    /// Completes the human speaking turn (`listening -> analyzing -> review`) and persists isolated record.
    func completeHumanTurn(
        recognizedTranscript: String,
        overrideDurationSeconds: Double? = nil,
        retakeCount: Int = 0,
        longestPauseSeconds: Double = 0,
        wordTimings: [WordTimingSample] = [],
        audioRMSFrames: [Float] = []
    ) {
        guard state == .listening, let passage = currentPassage else { return }
        state = .analyzing

        let measuredDuration = overrideDurationSeconds
            ?? max(0.5, Date().timeIntervalSince(turnStartDate ?? Date()))
        let metrics = RehearsalMetricsAnalyzer.analyze(
            rawPassageText: passage.rawText,
            recognizedTranscript: recognizedTranscript,
            durationSeconds: measuredDuration,
            targetWPM: targetWPM,
            retakeCount: retakeCount,
            longestPauseSeconds: longestPauseSeconds,
            dictionary: activeDictionary,
            scriptID: activeScriptID,
            localeIdentifier: localeIdentifier,
            wordTimings: wordTimings,
            audioRMSFrames: audioRMSFrames,
            telemetryOptInEnabled: telemetryOptInEnabled
        )
        currentMetrics = metrics
        let record = RehearsalSessionRecord(
            scriptID: activeScriptID,
            scriptTitle: activeScriptTitle,
            mode: mode,
            voiceID: selectedVoiceID,
            speakingRate: speakingRate,
            listenOnlyFallback: listenOnlyMode,
            metrics: metrics
        )
        _ = sessionStore.save(record)
        state = .review
    }

    /// One-tap "Mark spoken & add ASR alias (`#39`)" action during `.review`.
    func markUnmatchedWordSpoken(wordID: String, spokenAlias: String? = nil) -> PronunciationEntry? {
        guard let metrics = currentMetrics else { return nil }
        let (updated, suggested) = RehearsalMetricsAnalyzer.markWordSpoken(
            wordID: wordID,
            in: metrics,
            spokenAlias: spokenAlias,
            scriptID: activeScriptID,
            localeIdentifier: localeIdentifier
        )
        currentMetrics = updated
        if let suggested {
            activeDictionary.upsert(suggested, mergeAliasesOnly: true)
        }
        return suggested
    }

    func replayReference() {
        guard state == .review || state == .awaitingHuman else { return }
        state = .referencePlaying
        tableRead.seek(toSeconds: 0)
        if !tableRead.isPlaying {
            tableRead.togglePlayPause()
        }
    }

    func repeatHumanTurn() {
        guard state == .review else { return }
        state = .awaitingHuman
    }

    func nextPassage() {
        guard currentPassageIndex + 1 < passages.count else {
            finishSession()
            return
        }
        currentPassageIndex += 1
        currentMetrics = nil
        enterCurrentPassage()
    }

    func completeStageCueOnly() {
        guard case .stageCueOnly = state else { return }
        setStageCueTimerTask(nil)
        if currentPassageIndex + 1 < passages.count {
            currentPassageIndex += 1
            enterCurrentPassage()
        } else {
            finishSession()
        }
    }

    func cancelGeneration(reason: String) {
        tableRead.stop()
        setStageCueTimerTask(nil)
        releaseLeaseIfHeld()
        state = .cancelled(reason: reason)
        statusBanner = reason
    }

    func dismissCancelled() {
        guard case .cancelled = state else { return }
        state = .idle
        statusBanner = nil
    }

    func handleBackgroundOrShutdown(reason: String) {
        tableRead.stop()
        setStageCueTimerTask(nil)
        releaseLeaseIfHeld()
        routingCoordinator.setMode(.playbackOnly)
        if state.isActiveSession {
            state = .idle
            statusBanner = reason
        }
    }

    func finishSession() {
        tableRead.stop()
        setStageCueTimerTask(nil)
        releaseLeaseIfHeld()
        routingCoordinator.setMode(.playbackOnly)
        state = .idle
    }

    /// Unlocks simultaneous headset shadowing ONLY after a passing `#101b` hardware matrix report.
    func applyHardwareIsolationReport(_ report: AcousticIsolationMatrixReport) {
        isSimultaneousShadowingAllowed = report.allCasesPassed
    }

    /// Builds a clean handoff payload for "Start Production Shoot" carrying target WPM and cursor (`#98`).
    func makeProductionShootHandoff() -> RehearsalProductionHandoff {
        finishSession()
        return RehearsalProductionHandoff(
            scriptID: activeScriptID,
            targetWPM: targetWPM,
            startCharacterOffset: 0
        )
    }

    private func releaseLeaseIfHeld() {
        if let lease = activeLease {
            activeLease = nil
            arbiter.releaseLease(lease)
        }
    }
}
