import AVFoundation
import Foundation
import Speech

protocol DictationRecognitionTask: AnyObject {
    func cancel()
    func finish()
}

extension SFSpeechRecognitionTask: DictationRecognitionTask {}

/// Owns recognition requests, never the microphone. Request rollover leaves capture running.
final class AppleDictationSession {
    typealias ResultHandler = (String?, Bool, Error?, ClosedRange<TimeInterval>?) -> Void
    typealias TaskFactory = (SFSpeechAudioBufferRecognitionRequest, @escaping ResultHandler) throws -> DictationRecognitionTask

    var onText: ((String, ClosedRange<TimeInterval>?) -> Void)?
    var onSegment: (() -> Void)?
    var onFailure: ((String) -> Void)?

    private let makeTask: TaskFactory
    private let finalizationTimeout: TimeInterval
    private let requiresOnDeviceRecognition: Bool
    private let requestLock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: DictationRecognitionTask?
    private var generation = 0
    private var isActive = false
    private var isFinishing = false
    private var failuresWithoutText = 0
    private var timeout: DispatchWorkItem?
    private var completion: (() -> Void)?

    convenience init(
        recognizer: SFSpeechRecognizer,
        requiresOnDeviceRecognition: Bool = false
    ) {
        self.init(requiresOnDeviceRecognition: requiresOnDeviceRecognition) { request, receive in
            guard recognizer.isAvailable else {
                throw NSError(domain: "Dante.Dictation", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Speech recognizer is not available."])
            }
            if requiresOnDeviceRecognition && !recognizer.supportsOnDeviceRecognition {
                throw NSError(
                    domain: "Dante.Dictation",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey: "On-device Apple Speech isn't downloaded for this language. Download a Local Speech Model in Settings → Speech Models or switch to an on-device locale."
                    ]
                )
            }
            return recognizer.recognitionTask(with: request) { result, error in
                let segments = result?.bestTranscription.segments ?? []
                let audioRange: ClosedRange<TimeInterval>?
                if let first = segments.first, let last = segments.last,
                   last.timestamp + last.duration > first.timestamp {
                    audioRange = first.timestamp...(last.timestamp + last.duration)
                } else {
                    audioRange = nil
                }
                receive(result?.bestTranscription.formattedString, result?.isFinal ?? false, error, audioRange)
            }
        }
    }

    init(
        finalizationTimeout: TimeInterval = 5,
        requiresOnDeviceRecognition: Bool = false,
        makeTask: @escaping TaskFactory
    ) {
        self.finalizationTimeout = finalizationTimeout
        self.requiresOnDeviceRecognition = requiresOnDeviceRecognition
        self.makeTask = makeTask
    }

    func start() {
        cancel()
        failuresWithoutText = 0
        isActive = true
        beginRequest()
    }

    /// Proactively rolls over to a fresh recognition request (e.g. on silence gap after 45s)
    /// while leaving audio capture running uninterrupted.
    func rollover() {
        guard isActive, !isFinishing else { return }
        beginRequest()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        requestLock.lock()
        request?.append(buffer)
        requestLock.unlock()
    }

    func finish(completion: @escaping () -> Void) {
        guard isActive else { completion(); return }
        guard !isFinishing else { return }
        isFinishing = true
        self.completion = completion
        requestLock.lock()
        request?.endAudio()
        request = nil
        requestLock.unlock()
        task?.finish()
        let token = generation
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.generation == token, self.isFinishing else { return }
            self.onFailure?("Speech recognition took too long to finish. The last available text was kept.")
            self.complete()
        }
        timeout = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + finalizationTimeout, execute: deadline)
    }

    func cancel() {
        generation &+= 1
        isActive = false
        isFinishing = false
        timeout?.cancel()
        timeout = nil
        completion = nil
        requestLock.lock()
        request?.endAudio()
        request = nil
        requestLock.unlock()
        task?.cancel()
        task = nil
    }

    private func beginRequest() {
        guard isActive, !isFinishing else { return }
        generation &+= 1
        let token = generation
        let next = SFSpeechAudioBufferRecognitionRequest()
        next.shouldReportPartialResults = true
        next.taskHint = .dictation
        next.addsPunctuation = true
        if requiresOnDeviceRecognition {
            next.requiresOnDeviceRecognition = true
        }

        // The tap sees either request, never a nil request during rollover.
        requestLock.lock()
        request?.endAudio()
        request = next
        requestLock.unlock()
        task?.cancel()
        task = nil
        onSegment?()
        do {
            task = try makeTask(next) { [weak self] text, isFinal, error, audioRange in
                DispatchQueue.main.async {
                    guard let self, self.isActive, self.generation == token else { return }
                    if let text {
                        if !text.isEmpty { self.failuresWithoutText = 0 }
                        self.onText?(text, audioRange)
                    }
                    guard isFinal || error != nil else { return }
                    if self.isFinishing {
                        if let error, !isFinal { self.onFailure?(error.localizedDescription) }
                        self.complete()
                    } else if let error, !isFinal {
                        self.failuresWithoutText += 1
                        if self.failuresWithoutText >= 10 {
                            self.cancel()
                            self.onFailure?("Speech recognition stopped: \(error.localizedDescription)")
                        } else {
                            self.beginRequest()
                        }
                    } else {
                        self.beginRequest()
                    }
                }
            }
        } catch {
            cancel()
            onFailure?(error.localizedDescription)
        }
    }

    private func complete() {
        let callback = completion
        cancel()
        callback?()
    }
}
