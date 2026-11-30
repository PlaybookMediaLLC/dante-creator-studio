//
//  MultiSpeakerRehearsalEngine.swift
//  Dante for Creators
//
//  Multi-speaker table reads, podcast co-host practice, and interactive Q&A/interview
//  simulation (`#102`, extends `#46`, `#98`, `#99`, `#101b`):
//  - Modes: Listen-to-All, Practice-My-Lines, and Sequential Q&A / Interview Simulation.
//  - Enforces strict turn-based `AudioInputGate` isolation so counterpart stock voice playback
//    never triggers or contaminates human speech transcription.
//  - Supports segment-only fallback to Apple System Speech when a requested stock voice is
//    unsupported on the current engine/locale.
//

import DanteSynthesisKit
import Foundation
import Observation
import os

nonisolated enum MultiSpeakerMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case listenToAll
    case practiceMyLines
    case interviewQA

    var id: String { rawValue }

    var displayLabel: String {
        switch self {
        case .listenToAll:     return "Listen to All Roles"
        case .practiceMyLines: return "Practice My Lines"
        case .interviewQA:     return "Q&A / Interview Simulation"
        }
    }
}

nonisolated enum MultiSpeakerTurnState: Equatable, Sendable {
    case idle
    case playingCounterpart(role: String, voiceDisplayName: String)
    case awaitingHumanLine(role: String)
    case recordingHumanLine(role: String)
    case paused
    case completed
    case cancelled(reason: String)
}

@Observable
@MainActor
final class MultiSpeakerRehearsalEngine {
    private(set) var mode: MultiSpeakerMode = .practiceMyLines
    private(set) var state: MultiSpeakerTurnState = .idle
    private(set) var turns: [SpeakerScriptTurn] = []
    private(set) var currentTurnIndex: Int = 0
    private(set) var voiceAssignments: [String: SpeakerVoiceAssignment] = [:]
    private(set) var preparedQuestions: [PreparedQuestionItem] = []
    private(set) var freeformAnswers: [FreeformAnswerRecord] = []
    private(set) var scriptedTurnMetrics: [RehearsalTurnMetrics] = []
    private(set) var fallbackWarnings: [String] = []

    private nonisolated final class GateHoldBox: @unchecked Sendable {
        let inputGate: AudioInputGate
        var token: UUID?

        init(inputGate: AudioInputGate) {
            self.inputGate = inputGate
        }
    }

    @ObservationIgnored private let routingCoordinator: AudioRoutingCoordinator
    @ObservationIgnored private let transcriber: FreeformSpeechTranscriber
    @ObservationIgnored private let gateHoldLock: OSAllocatedUnfairLock<GateHoldBox>
    @ObservationIgnored private var targetWPM: Int = ScriptMetrics.defaultWPM
    @ObservationIgnored private var dictionary: PronunciationDictionary = PronunciationDictionary()
    @ObservationIgnored private var scriptID: UUID?

    init(routingCoordinator: AudioRoutingCoordinator = .shared) {
        self.routingCoordinator = routingCoordinator
        self.transcriber = FreeformSpeechTranscriber(routingCoordinator: routingCoordinator)
        self.gateHoldLock = OSAllocatedUnfairLock(initialState: GateHoldBox(inputGate: routingCoordinator.inputGate))
    }

    deinit {
        let (gate, token) = gateHoldLock.withLock { box -> (AudioInputGate, UUID?) in
            let existing = box.token
            box.token = nil
            return (box.inputGate, existing)
        }
        if let token {
            _ = gate.open(token: token)
        }
    }

    var currentTurn: SpeakerScriptTurn? {
        guard currentTurnIndex >= 0 && currentTurnIndex < turns.count else { return nil }
        return turns[currentTurnIndex]
    }

    /// Resolves the voice ID for a role with segment-only fallback when a requested voice is unavailable.
    func resolveVoiceForRole(
        _ role: String,
        supportedVoiceIDs: Set<String>
    ) -> (voiceID: String, usedFallback: Bool) {
        let norm = SpeakerScriptParser.normalizeRoleName(role)
        guard let assignment = voiceAssignments[norm] else {
            return (SpeechVoiceCatalog.defaultKokoroEnglishVoiceID, false)
        }
        switch assignment {
        case .humanRole:
            return (SpeechVoiceCatalog.defaultKokoroEnglishVoiceID, false)
        case .syntheticStockVoice(let voiceID, let displayName):
            if supportedVoiceIDs.isEmpty || supportedVoiceIDs.contains(voiceID) {
                return (voiceID, false)
            }
            let note = "Voice '\(displayName)' unavailable for \(norm); falling back to Apple System Speech for this turn."
            if !fallbackWarnings.contains(note) {
                fallbackWarnings.append(note)
            }
            return ("com.apple.voice.compact.en-US.Samantha", true)
        }
    }

    /// Starts a scripted multi-speaker table read or "Practice My Lines" session.
    @discardableResult
    func startScriptedSession(
        scriptID: UUID,
        pages: [String],
        mode: MultiSpeakerMode,
        assignments: [String: SpeakerVoiceAssignment],
        dictionary: PronunciationDictionary = PronunciationDictionary(),
        targetWPM: Int = ScriptMetrics.defaultWPM
    ) -> Bool {
        releaseGateHoldIfNeeded()
        let normalizedMap = Dictionary(
            assignments.map { (SpeakerScriptParser.normalizeRoleName($0.key), $0.value) },
            uniquingKeysWith: { _, latest in latest }
        )
        let parsed = SpeakerScriptParser.parseTurns(
            pages: pages,
            configuredRoles: Set(normalizedMap.keys),
            forceMultiSpeaker: true
        ).filter { !$0.isAudioDescription }

        guard !parsed.isEmpty else {
            state = .idle
            return false
        }

        self.scriptID = scriptID
        self.mode = mode
        self.voiceAssignments = normalizedMap
        self.dictionary = dictionary
        self.targetWPM = ScriptMetrics.clampedWPM(targetWPM)
        self.turns = parsed
        self.currentTurnIndex = 0
        self.scriptedTurnMetrics = []
        self.fallbackWarnings = []
        routingCoordinator.setMode(.turnBasedRehearsal)
        enterCurrentTurn()
        return true
    }

    /// Starts a sequential Q&A / Interview Simulation from imported prepared questions (`#102`).
    @discardableResult
    func startInterviewSimulation(
        questions: [PreparedQuestionItem],
        interviewerVoiceID: String = SpeechVoiceCatalog.defaultKokoroEnglishVoiceID,
        interviewerDisplayName: String = "Heart"
    ) -> Bool {
        releaseGateHoldIfNeeded()
        let valid = questions.filter { !$0.questionText.isEmpty }
        guard !valid.isEmpty else {
            state = .idle
            return false
        }

        self.mode = .interviewQA
        self.preparedQuestions = valid
        self.freeformAnswers = []
        let interviewerAssignment: SpeakerVoiceAssignment = .syntheticStockVoice(
            voiceID: interviewerVoiceID,
            displayName: interviewerDisplayName
        )
        var assignmentsMap: [String: SpeakerVoiceAssignment] = [
            "INTERVIEWER": interviewerAssignment,
            "GUEST": .humanRole,
        ]
        for q in valid {
            let normRole = SpeakerScriptParser.normalizeRoleName(q.speakerRole)
            if !normRole.isEmpty && normRole != "GUEST" {
                assignmentsMap[normRole] = interviewerAssignment
            }
        }
        self.voiceAssignments = assignmentsMap
        self.turns = valid.enumerated().map { idx, q in
            let normRole = SpeakerScriptParser.normalizeRoleName(q.speakerRole)
            return SpeakerScriptTurn(
                id: "q-\(idx)-\(q.id.uuidString)",
                pageIndex: 0,
                speakerRole: normRole.isEmpty ? "INTERVIEWER" : normRole,
                spokenText: q.questionText,
                rawLineUTF16Location: 0,
                rawLineUTF16Length: (q.questionText as NSString).length,
                isAudioDescription: false
            )
        }
        self.currentTurnIndex = 0
        routingCoordinator.setMode(.turnBasedRehearsal)
        enterCurrentTurn()
        return true
    }

    private func enterCurrentTurn() {
        releaseGateHoldIfNeeded()
        transcriber.cancel()

        guard let turn = currentTurn else {
            finishSession()
            return
        }

        let assignment = voiceAssignments[turn.speakerRole] ?? .syntheticStockVoice(
            voiceID: SpeechVoiceCatalog.defaultKokoroEnglishVoiceID,
            displayName: "Stock Voice"
        )

        if mode == .interviewQA {
            // Interviewer speaks question with AudioInputGate CLOSED so TTS never triggers human ASR
            let voiceName: String
            if case .syntheticStockVoice(_, let name) = assignment {
                voiceName = name
            } else {
                voiceName = "Interviewer"
            }
            acquireGateHold()
            state = .playingCounterpart(role: turn.speakerRole, voiceDisplayName: voiceName)
            return
        }

        if mode == .practiceMyLines && assignment.isHuman {
            state = .awaitingHumanLine(role: turn.speakerRole)
        } else {
            let voiceName: String
            if case .syntheticStockVoice(_, let name) = assignment {
                voiceName = name
            } else {
                voiceName = "Stock Voice"
            }
            acquireGateHold()
            state = .playingCounterpart(role: turn.speakerRole, voiceDisplayName: voiceName)
        }
    }

    /// Called after counterpart stock voice playback finishes and acoustic drain completes.
    func completeCounterpartTurnAndDrain() {
        guard case .playingCounterpart = state else { return }
        releaseGateHoldIfNeeded()

        if mode == .interviewQA {
            state = .awaitingHumanLine(role: "GUEST")
        } else {
            advanceToNextTurn()
        }
    }

    /// Attempts to ingest ASR during a session — strictly rejected while counterpart TTS holds `AudioInputGate` closed!
    @discardableResult
    func ingestLiveSpeechFragment(_ text: String) -> Bool {
        transcriber.ingestTranscriptFragment(text)
    }

    /// Begins human speaking turn (either scripted line in `.practiceMyLines` or free-form answer in `.interviewQA`).
    @discardableResult
    func beginHumanLine() -> Bool {
        guard case .awaitingHumanLine(let role) = state, let turn = currentTurn else { return false }
        guard routingCoordinator.isMicCaptureAllowed else { return false }
        if mode == .interviewQA {
            let qID = (currentTurnIndex < preparedQuestions.count) ? preparedQuestions[currentTurnIndex].id : nil
            guard transcriber.startListening(questionID: qID, promptText: turn.spokenText) else { return false }
        }
        state = .recordingHumanLine(role: role)
        return true
    }

    /// Completes the human turn: records transcript+duration for Q&A or `#98`/`#99` metrics for scripted lines.
    func finishHumanLine(
        transcript: String? = nil,
        durationSeconds: Double = 3.0
    ) {
        guard case .recordingHumanLine = state, let turn = currentTurn else { return }

        if mode == .interviewQA {
            if let transcript, !transcript.isEmpty {
                _ = transcriber.ingestTranscriptFragment(transcript)
            }
            let record = transcriber.finishListening(overrideDurationSeconds: durationSeconds)
            freeformAnswers.append(record)
        } else {
            let metrics = RehearsalMetricsAnalyzer.analyze(
                rawPassageText: turn.spokenText,
                recognizedTranscript: transcript ?? "",
                durationSeconds: durationSeconds,
                targetWPM: targetWPM,
                dictionary: dictionary,
                scriptID: scriptID
            )
            scriptedTurnMetrics.append(metrics)
        }

        advanceToNextTurn()
    }

    func pause() {
        releaseGateHoldIfNeeded()
        transcriber.cancel()
        if state != .idle && state != .completed {
            state = .paused
        }
    }

    func resume() {
        guard state == .paused else { return }
        enterCurrentTurn()
    }

    func repeatCurrentTurn() {
        guard currentTurn != nil else { return }
        enterCurrentTurn()
    }

    func skipCurrentTurn() {
        advanceToNextTurn()
    }

    func cancel(reason: String = "Cancelled by creator") {
        releaseGateHoldIfNeeded()
        transcriber.cancel()
        routingCoordinator.setMode(.playbackOnly)
        state = .cancelled(reason: reason)
    }

    private func advanceToNextTurn() {
        if currentTurnIndex + 1 < turns.count {
            currentTurnIndex += 1
            enterCurrentTurn()
        } else {
            finishSession()
        }
    }

    private func finishSession() {
        releaseGateHoldIfNeeded()
        transcriber.cancel()
        routingCoordinator.setMode(.playbackOnly)
        state = .completed
    }

    private func acquireGateHold() {
        releaseGateHoldIfNeeded()
        let hold = routingCoordinator.inputGate.close()
        gateHoldLock.withLock { box in
            box.token = hold.token
        }
    }

    private func releaseGateHoldIfNeeded() {
        let token = gateHoldLock.withLock { box -> UUID? in
            let existing = box.token
            box.token = nil
            return existing
        }
        if let token {
            _ = routingCoordinator.inputGate.open(token: token)
        }
    }
}
