//
//  FreeformSpeechTranscriber.swift
//  Dante for Creators
//
//  Dedicated free-form Q&A / interview answer transcriber (`#102`):
//  - Strictly separated from `PromptMatcher`-coupled `SpeechRecognizer`/`SpeechFollower`
//    (never hacking empty-script bypasses into Smart Follow).
//  - Gated by `AudioInputGate` (`#101a`/`#101b`) so synthetic interviewer/co-host TTS audio
//    is NEVER transcribed or logged as human speech.
//  - Returns transcript + duration ONLY (zero fabricated correctness or grading).
//

import DanteSynthesisKit
import Foundation
import Observation

nonisolated struct FreeformAnswerRecord: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let questionID: UUID?
    let promptText: String
    let transcript: String
    let durationSeconds: Double
    let recordedAt: Date
    let droppedGatedChunks: Int

    init(
        id: UUID = UUID(),
        questionID: UUID? = nil,
        promptText: String,
        transcript: String,
        durationSeconds: Double,
        recordedAt: Date = Date(),
        droppedGatedChunks: Int = 0
    ) {
        self.id = id
        self.questionID = questionID
        self.promptText = promptText
        self.transcript = transcript
        self.durationSeconds = max(0, durationSeconds)
        self.recordedAt = recordedAt
        self.droppedGatedChunks = max(0, droppedGatedChunks)
    }
}

@Observable
@MainActor
final class FreeformSpeechTranscriber {
    private(set) var isListening: Bool = false
    private(set) var liveTranscript: String = ""
    private(set) var droppedGatedChunkCount: Int = 0

    @ObservationIgnored private let routingCoordinator: AudioRoutingCoordinator
    @ObservationIgnored private var startedAt: Date?
    @ObservationIgnored private var activeQuestionID: UUID?
    @ObservationIgnored private var activePromptText: String = ""

    init(routingCoordinator: AudioRoutingCoordinator = .shared) {
        self.routingCoordinator = routingCoordinator
    }

    /// Starts capturing a free-form human answer ONLY if `AudioInputGate` is open and mic capture is permitted.
    @discardableResult
    func startListening(questionID: UUID? = nil, promptText: String) -> Bool {
        guard routingCoordinator.isMicCaptureAllowed else {
            return false
        }
        activeQuestionID = questionID
        activePromptText = promptText
        liveTranscript = ""
        droppedGatedChunkCount = 0
        startedAt = Date()
        isListening = true
        return true
    }

    /// Ingests a recognized transcript chunk from platform ASR (`DictationManager` on macOS /
    /// `AVCaptureAudioDataOutput`-fed `SFSpeechRecognizer` on iOS), strictly dropping chunks
    /// whenever `AudioInputGate` is closed so counterpart TTS is never logged as human speech (`#102`).
    @discardableResult
    func ingestTranscriptFragment(_ text: String) -> Bool {
        guard isListening else { return false }
        guard routingCoordinator.isMicCaptureAllowed else {
            droppedGatedChunkCount += 1
            return false
        }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return false }
        if liveTranscript.isEmpty {
            liveTranscript = cleaned
        } else {
            liveTranscript += " " + cleaned
        }
        return true
    }

    /// Finishes the free-form answer and returns transcript + duration ONLY (zero fabricated correctness).
    func finishListening(overrideDurationSeconds: Double? = nil) -> FreeformAnswerRecord {
        let elapsed = overrideDurationSeconds ?? max(0.1, Date().timeIntervalSince(startedAt ?? Date()))
        let record = FreeformAnswerRecord(
            questionID: activeQuestionID,
            promptText: activePromptText,
            transcript: liveTranscript,
            durationSeconds: elapsed,
            droppedGatedChunks: droppedGatedChunkCount
        )
        isListening = false
        startedAt = nil
        return record
    }

    func cancel() {
        isListening = false
        liveTranscript = ""
        startedAt = nil
    }
}
