//
//  DictationManager.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 26.02.2026.
//

import Foundation
import Speech
import AVFoundation
import AppKit
import DanteSynthesisKit

@Observable
class DictationManager {
    var isRecording: Bool = false
    var isStarting: Bool = false
    var isFinalizing: Bool = false
    var audioLevels: [CGFloat] = Array(repeating: 0, count: 40)
    var error: String?
    var permissionSettingsURL: URL?

    /// Called on the main thread with the full transcript for this recording.
    var onTextUpdate: ((String) -> Void)?

    private var transcript = DictationTranscript()
    private var appleSession: AppleDictationSession?
    private var audioEngine = AVAudioEngine()
    private var configurationChangeObserver: Any?
    private var suppressConfigChange: Bool = false
    private var pendingRestart: DispatchWorkItem?
    private var requestLock = NSLock()
    private var shouldRecord: Bool = false
    private var retryCount: Int = 0
    private let maxRetries: Int = 10

    // Both the editor and Guidance use the selected engine.
    private var engine: SpeechEngine = .apple
    private var localEngineInfo: LocalSpeechEngineInfo?
    private var localModelOwnership: Int?
    private var currentLocalEngineIsActive = false
    private var localEngineSessionID: Int?
    private var finalizationCompletion: (() -> Void)?
    private var localAudioConverter: AVAudioConverter?
    private var localConverterInputFormat: AVAudioFormat?
    private var localConverterOutputFormat: AVAudioFormat?

    private var finalizationTimeout: DispatchWorkItem?
    private var sessionGeneration: Int = 0
    private var liveASRLease: SpeechResourceLease?

    func start(engine: SpeechEngine) {
        guard !isRecording, !isStarting, !isFinalizing else { return }
        guard AudioRoutingCoordinator.shared.isMicCaptureAllowed else {
            error = "Microphone capture is paused while speech synthesis playback is active."
            return
        }
        cleanup()
        releaseLocalModel()
        if liveASRLease == nil {
            liveASRLease = SpeechResourceArbiter.shared.acquireLease(
                priority: .liveASR,
                label: "macos-dictation"
            )
        }
        self.engine = engine
        localEngineInfo = nil
        transcript = DictationTranscript()
        audioLevels = Array(repeating: 0, count: 40)
        sessionGeneration &+= 1
        retryCount = 0
        error = nil
        permissionSettingsURL = nil
        shouldRecord = true
        isStarting = true
        isFinalizing = false
        requestMicrophoneAccessAndBegin(for: sessionGeneration)
    }

    func stop() {
        finalizationTimeout?.cancel()
        finalizationTimeout = nil
        finalizationCompletion = nil
        shouldRecord = false
        sessionGeneration &+= 1
        isRecording = false
        isStarting = false
        cleanup()
        isFinalizing = false
        releaseLocalModel()
        if let lease = liveASRLease {
            liveASRLease = nil
            SpeechResourceArbiter.shared.releaseLease(lease)
        }
    }

    /// Stop the microphone immediately, but keep callbacks alive until queued speech is finalized.
    func stopAndFinalize(completion: @escaping () -> Void) {
        if isFinalizing {
            let previous = finalizationCompletion
            finalizationCompletion = { previous?(); completion() }
            return
        }
        guard isRecording else {
            stop()
            completion()
            return
        }
        shouldRecord = false
        isRecording = false
        isStarting = false
        isFinalizing = true
        finalizationCompletion = completion
        stopAudioCapture()

        if let appleSession {
            appleSession.finish { [weak self] in self?.completeFinalization() }
        } else if let engineSessionID = localEngineSessionID {
            currentLocalEngineIsActive = false
            LocalSpeechEngine.shared.stop(sessionID: engineSessionID)
            let generation = sessionGeneration
            let deadline = DispatchWorkItem { [weak self] in
                guard let self, self.isFinalizing, self.sessionGeneration == generation else { return }
                self.error = "The local model took too long to finish. The last available text was kept."
                self.completeFinalization()
            }
            finalizationTimeout = deadline
            DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: deadline)
        } else {
            completeFinalization()
        }
    }

    private func completeFinalization() {
        let completion = finalizationCompletion
        stop()
        completion?()
    }

    private func requestMicrophoneAccessAndBegin(for generation: Int) {
        guard shouldRecord, sessionGeneration == generation else { return }

        // Check microphone permission
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .denied, .restricted:
            fail(
                "Microphone access denied. Allow Dante for Creators in System Settings → Privacy & Security → Microphone.",
                settingsURL: SpeechRecognizer.microphoneSettingsURL
            )
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self,
                          self.shouldRecord,
                          self.sessionGeneration == generation else { return }
                    if granted {
                        self.beginAfterMicrophoneAccess(for: generation)
                    } else {
                        self.fail(
                            "Microphone access denied. Allow Dante for Creators in System Settings → Privacy & Security → Microphone.",
                            settingsURL: SpeechRecognizer.microphoneSettingsURL
                        )
                    }
                }
            }
        case .authorized:
            beginAfterMicrophoneAccess(for: generation)
        @unknown default:
            fail("Microphone authorization is unavailable.")
        }
    }

    private func beginAfterMicrophoneAccess(for generation: Int) {
        guard shouldRecord, sessionGeneration == generation else { return }
        if engine == .local {
            prepareLocalRecognition(for: generation)
        } else {
            requestSpeechAuthAndBegin(for: generation)
        }
    }

    private func prepareLocalRecognition(for generation: Int) {
        guard shouldRecord, sessionGeneration == generation else { return }

        let filename = NotchSettings.shared.localModelFilename
        guard !filename.isEmpty else {
            fail("No local model selected. Open Settings → Guidance → Manage Models to download one.")
            return
        }

        let modelURL = LocalSpeechModelStore.modelsDirectory.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            fail("The local model \"\(filename)\" is missing. Download it again in Settings → Guidance → Manage Models.")
            return
        }

        localModelOwnership = LocalSpeechEngine.shared.loadModel(at: modelURL.path) { [weak self] result in
            guard let self,
                  self.shouldRecord,
                  self.sessionGeneration == generation else { return }
            switch result {
            case .success(let info):
                self.localEngineInfo = info
                self.beginRecognition()
            case .failure(let error):
                self.localEngineInfo = nil
                self.fail("Couldn't load the local model \"\(filename)\": \(error.localizedDescription)")
            }
        }
    }

    private func requestSpeechAuthAndBegin(for generation: Int) {
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                guard let self,
                      self.shouldRecord,
                      self.sessionGeneration == generation else { return }
                switch status {
                case .authorized:
                    self.beginRecognition()
                default:
                    self.fail(
                        "Speech recognition not authorized. Allow Dante for Creators in System Settings → Privacy & Security → Speech Recognition.",
                        settingsURL: SpeechRecognizer.speechRecognitionSettingsURL
                    )
                }
            }
        }
    }

    func openPermissionSettings() {
        if let url = permissionSettingsURL {
            NSWorkspace.shared.open(url)
        }
    }

    private func fail(_ message: String, settingsURL: URL? = nil) {
        shouldRecord = false
        isRecording = false
        isStarting = false
        error = message
        permissionSettingsURL = settingsURL
        cleanup()
        isFinalizing = false
        releaseLocalModel()
        releaseLiveASRLease()
    }

    private func releaseLiveASRLease() {
        if let lease = liveASRLease {
            liveASRLease = nil
            SpeechResourceArbiter.shared.releaseLease(lease)
        }
    }

    private func cleanup() {
        stopAudioCapture()
        appleSession?.cancel()
        appleSession = nil
        stopLocalEngineSession()
    }

    private func stopAudioCapture() {
        pendingRestart?.cancel()
        pendingRestart = nil
        if let observer = configurationChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configurationChangeObserver = nil
        }
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    private func beginRecognition() {
        guard shouldRecord else { return }
        guard AudioRoutingCoordinator.shared.isMicCaptureAllowed else {
            fail("Microphone capture is paused while speech synthesis playback is active.")
            return
        }
        if engine == .local, localEngineInfo == nil {
            prepareLocalRecognition(for: sessionGeneration)
            return
        }

        let usesLocalEngine = engine == .local && localEngineInfo != nil
        let expectedSessionGeneration = sessionGeneration
        cleanup()
        guard shouldRecord, sessionGeneration == expectedSessionGeneration else { return }

        audioEngine = AVAudioEngine()
        suppressConfigChange = false

        // Set selected microphone if configured
        let micUID = NotchSettings.shared.selectedMicUID
        if !micUID.isEmpty, let deviceID = AudioInputDevice.deviceID(forUID: micUID) {
            suppressConfigChange = true
            if let audioUnit = audioEngine.inputNode.audioUnit {
                var devID = deviceID
                AudioUnitSetProperty(
                    audioUnit,
                    kAudioOutputUnitProperty_CurrentDevice,
                    kAudioUnitScope_Global,
                    0,
                    &devID,
                    UInt32(MemoryLayout<AudioDeviceID>.size)
                )
                AudioUnitUninitialize(audioUnit)
                AudioUnitInitialize(audioUnit)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self,
                      self.sessionGeneration == expectedSessionGeneration else { return }
                self.suppressConfigChange = false
            }
        }

        if !usesLocalEngine {
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: NotchSettings.shared.speechLocale)) else {
                fail("Speech recognition isn't supported for the selected language.")
                return
            }
            let session = AppleDictationSession(recognizer: recognizer)
            session.onSegment = { [weak self] in self?.transcript.beginSegment() }
            session.onText = { [weak self] text, audioRange in
                guard let self else { return }
                self.transcript.updateApple(text, audioRange: audioRange)
                self.onTextUpdate?(self.transcript.text)
            }
            session.onFailure = { [weak self] message in
                guard let self else { return }
                if self.isFinalizing { self.error = message } else { self.fail(message) }
            }
            appleSession = session
        }

        let inputNode = audioEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)

        guard recordingFormat.sampleRate > 0, recordingFormat.channelCount > 0 else {
            if retryCount < maxRetries {
                retryCount += 1
                scheduleRestart(after: 0.5)
            } else {
                fail("Audio input is unavailable.")
            }
            return
        }

        guard let tapFormat = speechCaptureFormat(for: recordingFormat) else {
            fail("Audio input format is unsupported.")
            return
        }

        // Observe audio configuration changes
        configurationChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            guard let self,
                  self.shouldRecord,
                  !self.suppressConfigChange else { return }
            self.restartAudioCapture()
        }

        inputNode.removeTap(onBus: 0)

        let waveformFrameInterval = AVAudioFrameCount(max(1, tapFormat.sampleRate / 20.0))
        var framesSinceWaveformUpdate = waveformFrameInterval
        var wasGateOpen = true

        inputNode.installTap(
            onBus: 0,
            bufferSize: speechCaptureBufferSize(for: tapFormat),
            format: tapFormat
        ) { [weak self] buffer, _ in
            let gateSnapshot = AudioInputGate.shared.snapshot()
            guard gateSnapshot.isOpen else {
                if wasGateOpen {
                    wasGateOpen = false
                    self?.resetLocalConverterOnGateClose()
                }
                return
            }
            wasGateOpen = true
            self?.appendBuffer(buffer)

            framesSinceWaveformUpdate &+= buffer.frameLength
            guard framesSinceWaveformUpdate >= waveformFrameInterval else { return }
            framesSinceWaveformUpdate %= waveformFrameInterval

            guard let channelData = buffer.floatChannelData?[0] else { return }
            let frameLength = Int(buffer.frameLength)
            var sum: Float = 0
            for i in 0..<frameLength {
                sum += channelData[i] * channelData[i]
            }
            let rms = sqrt(sum / Float(max(frameLength, 1)))
            let level = CGFloat(min(rms * 5, 1.0))

            let expectedGateGeneration = gateSnapshot.generation
            DispatchQueue.main.async {
                let currentGate = AudioInputGate.shared.snapshot()
                guard currentGate.isOpen, currentGate.generation == expectedGateGeneration else { return }
                self?.audioLevels.append(level)
                if (self?.audioLevels.count ?? 0) > 40 {
                    self?.audioLevels.removeFirst()
                }
            }
        }

        // Install consumers before starting capture so the first buffer is retained.
        if usesLocalEngine {
            transcript.beginSegment()
            startLocalEngineSession()
        } else {
            appleSession?.start()
        }
        guard shouldRecord else { return }

        do {
            audioEngine.prepare()
            try audioEngine.start()
            guard shouldRecord, sessionGeneration == expectedSessionGeneration else {
                cleanup()
                return
            }
            retryCount = 0
            error = nil
            isStarting = false
            isRecording = true
        } catch {
            if retryCount < maxRetries {
                retryCount += 1
                scheduleRestart(after: 0.5)
            } else {
                fail("Audio engine failed: \(error.localizedDescription)")
            }
        }
    }

    private func resetLocalConverterOnGateClose() {
        requestLock.lock()
        localAudioConverter?.reset()
        requestLock.unlock()
    }

    private func appendBuffer(_ buffer: AVAudioPCMBuffer) {
        requestLock.lock()
        defer { requestLock.unlock() }
        if currentLocalEngineIsActive {
            feedLocalEngine(buffer)
        } else {
            appleSession?.append(buffer)
        }
    }

    // MARK: - Local model

    private func startLocalEngineSession() {
        guard let info = localEngineInfo else { return }
        guard let modelOwner = localModelOwnership else {
            fail("The local model must be loaded before dictation can start.")
            return
        }

        let generation = sessionGeneration
        let localEngine = LocalSpeechEngine.shared

        let startedID = localEngine.start(
            language: Self.localLanguageHint(
                for: info,
                preferredLocale: NotchSettings.shared.speechLocale
            ),
            initialPrompt: nil,
            wordTimestamps: !info.supportsStreaming,
            modelOwner: modelOwner,
            onText: { [weak self] text, _, windowOverlapPrefix, isNewWindow, engineSessionID in
                guard let self,
                      (self.shouldRecord || self.isFinalizing),
                      self.sessionGeneration == generation,
                      self.matchesLocalSessionID(engineSessionID) else { return }
                if isNewWindow {
                    self.transcript.beginSegment(overlapping: true)
                }
                self.retryCount = 0
                self.transcript.update(text, overlapPrefix: windowOverlapPrefix)
                self.onTextUpdate?(self.transcript.text)
            },
            onError: { [weak self] message, engineSessionID in
                guard let self,
                      (self.shouldRecord || self.isFinalizing),
                      self.sessionGeneration == generation,
                      self.matchesLocalSessionID(engineSessionID) else { return }
                if self.isFinalizing {
                    self.error = message
                } else {
                    self.fail(message)
                }
            },
            onFinished: { [weak self] engineSessionID in
                self?.localEngineDidFinish(
                    engineSessionID,
                    managerGeneration: generation
                )
            }
        )

        requestLock.lock()
        localEngineSessionID = startedID
        currentLocalEngineIsActive = true
        requestLock.unlock()
    }

    private func matchesLocalSessionID(_ engineSessionID: Int) -> Bool {
        requestLock.lock()
        let matches = (localEngineSessionID == engineSessionID)
        requestLock.unlock()
        return matches
    }

    private func localEngineDidFinish(
        _ engineSessionID: Int,
        managerGeneration: Int
    ) {
        guard sessionGeneration == managerGeneration,
              matchesLocalSessionID(engineSessionID) else { return }

        if isFinalizing {
            completeFinalization()
        } else if shouldRecord {
            fail("Dictation ended because another speech session took over. Your last words were kept.")
        }
    }

    private func stopLocalEngineSession() {
        requestLock.lock()
        guard currentLocalEngineIsActive || isFinalizing else {
            requestLock.unlock()
            return
        }
        currentLocalEngineIsActive = false
        let engineSessionID = localEngineSessionID
        localEngineSessionID = nil
        localAudioConverter?.reset()
        localAudioConverter = nil
        localConverterInputFormat = nil
        localConverterOutputFormat = nil
        requestLock.unlock()

        if let engineSessionID {
            LocalSpeechEngine.shared.cancel(sessionID: engineSessionID)
        }
        finalizationCompletion = nil
    }

    private func releaseLocalModel() {
        guard let ownership = localModelOwnership else { return }
        localModelOwnership = nil
        localEngineInfo = nil
        LocalSpeechEngine.shared.unloadModel(ownedBy: ownership)
    }

    /// Converts the selected microphone's hardware format to the 16 kHz mono
    /// float samples expected by transcribe.cpp.
    private func feedLocalEngine(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }

        let inputFormat = buffer.format
        if localAudioConverter == nil
            || localConverterInputFormat?.sampleRate != inputFormat.sampleRate
            || localConverterInputFormat?.channelCount != inputFormat.channelCount {
            guard let outputFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: 16_000,
                channels: 1,
                interleaved: false
            ), let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else { return }
            localConverterOutputFormat = outputFormat
            localConverterInputFormat = inputFormat
            localAudioConverter = converter
        }

        guard let converter = localAudioConverter,
              let outputFormat = localConverterOutputFormat else { return }

        let ratio = outputFormat.sampleRate / inputFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(
            pcmFormat: outputFormat,
            frameCapacity: capacity
        ) else { return }

        var conversionError: NSError?
        var suppliedInput = false
        converter.convert(to: output, error: &conversionError) { _, status in
            if suppliedInput {
                status.pointee = .noDataNow
                return nil
            }
            suppliedInput = true
            status.pointee = .haveData
            return buffer
        }

        guard conversionError == nil,
              output.frameLength > 0,
              let channel = output.floatChannelData?[0] else { return }
        guard let localEngineSessionID else { return }
        LocalSpeechEngine.shared.feed(
            Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength))),
            sessionID: localEngineSessionID
        )
    }

    private static func localLanguageHint(
        for info: LocalSpeechEngineInfo,
        preferredLocale: String
    ) -> String? {
        guard !info.languages.isEmpty else { return nil }

        // Free speech usually has no known source language. Nemotron's short
        // streaming chunks can misdetect it, so use the selected locale.
        if info.supportsLanguageDetection && !info.isNemotron35Streaming { return nil }

        let preferred = baseLanguageCode(preferredLocale)
        if !preferred.isEmpty {
            if let exact = info.languages.first(where: {
                $0.caseInsensitiveCompare(preferredLocale) == .orderedSame
            }) {
                return exact
            }
            if let sameLanguage = info.languages.first(where: {
                baseLanguageCode($0) == preferred
            }) {
                return sameLanguage
            }
        }

        if let english = info.languages.first(where: { baseLanguageCode($0) == "en" }) {
            return english
        }
        return info.languages.first
    }

    private static func baseLanguageCode(_ identifier: String) -> String {
        identifier
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map { String($0).lowercased() } ?? ""
    }

    private func restartAudioCapture() {
        guard shouldRecord else { return }
        isRecording = false
        isStarting = true
        cleanup()
        scheduleRestart(after: 0.3)
    }

    private func scheduleRestart(after delay: TimeInterval) {
        pendingRestart?.cancel()
        let expectedSessionGeneration = sessionGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.shouldRecord,
                  self.sessionGeneration == expectedSessionGeneration else { return }
            self.pendingRestart = nil
            self.beginRecognition()
        }
        pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
