//
//  DictationManager.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 26.02.2026.
//

import Foundation
import OSLog
import Speech
import AVFoundation
import AppKit
import DanteSynthesisKit

private let dictationCaptureLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? DanteAppLinks.bundleIdentifier,
    category: "DictationManager"
)

enum DictationOfflineSpeechStatus: Equatable {
    case localModelReady(filename: String, displayName: String)
    case appleOnDeviceReady(locale: String)
    case localModelMissing(filename: String, appleOnDeviceFallbackLocale: String?)
    case appleOnDeviceUnavailable(locale: String, installedLocalModelFilename: String?)

    var isOfflineReady: Bool {
        switch self {
        case .localModelReady, .appleOnDeviceReady:
            return true
        case .localModelMissing(_, let fallback):
            return fallback != nil
        case .appleOnDeviceUnavailable(_, let installed):
            return installed != nil
        }
    }

    var badgeLabel: String {
        switch self {
        case .localModelReady(_, let displayName):
            return "On-Device · \(displayName)"
        case .appleOnDeviceReady:
            return "Apple On-Device"
        case .localModelMissing(_, let fallback) where fallback != nil:
            return "Apple On-Device"
        case .appleOnDeviceUnavailable(_, let installed) where installed != nil:
            return "On-Device Local Model"
        case .localModelMissing, .appleOnDeviceUnavailable:
            return "Offline Speech Unavailable"
        }
    }
}

@Observable
class DictationManager {
    private static let activeInstances = NSHashTable<DictationManager>.weakObjects()

    static func stopAllActive() {
        for instance in activeInstances.allObjects {
            instance.stop()
        }
    }

    static func offlineSpeechStatus(
        for settings: NotchSettings,
        localeIdentifier: String? = nil
    ) -> DictationOfflineSpeechStatus {
        let locale = LocalizedNarrationCoordinator.effectiveLocale(
            scriptLocaleIdentifier: localeIdentifier,
            globalSpeechLocale: settings.speechLocale
        )
        let appleSupportsOnDevice = SpeechLocaleSupport.makeSpeechRecognizer(
            forSessionLocale: locale,
            fallbackGlobalLocale: nil
        )?.recognizer.supportsOnDeviceRecognition ?? false

        let selectedFilename = settings.localModelFilename
        let selectedURL = selectedFilename.isEmpty
            ? nil
            : LocalSpeechModelStore.modelsDirectory.appendingPathComponent(selectedFilename)
        let selectedExists = selectedURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false

        if settings.speechEngine == .local {
            if selectedExists {
                let displayName = SpeechModelCatalog.models
                    .first(where: { model in model.files.contains(where: { $0.filename == selectedFilename }) })?
                    .name ?? selectedFilename
                return .localModelReady(filename: selectedFilename, displayName: displayName)
            }
            return .localModelMissing(
                filename: selectedFilename,
                appleOnDeviceFallbackLocale: appleSupportsOnDevice ? locale : nil
            )
        }

        if appleSupportsOnDevice {
            return .appleOnDeviceReady(locale: locale)
        }

        return .appleOnDeviceUnavailable(
            locale: locale,
            installedLocalModelFilename: selectedExists ? selectedFilename : nil
        )
    }

    var isRecording: Bool = false
    var isStarting: Bool = false
    var isFinalizing: Bool = false
    var audioLevels: [CGFloat] = Array(repeating: 0, count: 40)
    var error: String?
    var permissionSettingsURL: URL?
    var isOnDeviceRecognitionUnavailable: Bool = false
    /// Per-session speech locale override from the active script variant (`#43`).
    private(set) var activeLocaleIdentifier: String? = nil

    var effectiveSessionLocaleIdentifier: String {
        LocalizedNarrationCoordinator.effectiveLocale(
            scriptLocaleIdentifier: activeLocaleIdentifier,
            globalSpeechLocale: NotchSettings.shared.speechLocale
        )
    }

    /// Called on the main thread with the full transcript for this recording.
    var onTextUpdate: ((String) -> Void)?

    private var transcript = DictationTranscript()
    @ObservationIgnored nonisolated(unsafe) private var appleSession: AppleDictationSession?
    @ObservationIgnored nonisolated(unsafe) private var audioEngine: AVAudioEngine?
    @ObservationIgnored nonisolated(unsafe) private var configurationChangeObserver: Any?
    private var suppressConfigChange: Bool = false
    private var configChangeSuppressionGeneration: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var pendingRestart: DispatchWorkItem?
    @ObservationIgnored nonisolated private let requestLock = NSLock()
    private var shouldRecord: Bool = false
    private var retryCount: Int = 0
    private let maxRetries: Int = 10
    private var requireOnDeviceRecognition: Bool = false
    private var localeIdentifierOverride: String?
    private var restartPolicy = RecognitionRestartPolicy()
    @ObservationIgnored nonisolated(unsafe) private var rolloverBackstopTimer: Timer?

    // Both the editor and Guidance use the selected engine.
    private var engine: SpeechEngine = .apple
    private var localEngineInfo: LocalSpeechEngineInfo?
    @ObservationIgnored nonisolated(unsafe) private var localModelOwnership: Int?
    @ObservationIgnored nonisolated(unsafe) private var currentLocalEngineIsActive = false
    @ObservationIgnored nonisolated(unsafe) private var localEngineSessionID: Int?
    private var finalizationCompletion: (() -> Void)?
    private var keepLocalModelAfterFinalization: Bool = false
    @ObservationIgnored nonisolated(unsafe) private var localAudioConverter: AVAudioConverter?
    @ObservationIgnored nonisolated(unsafe) private var localConverterInputFormat: AVAudioFormat?
    @ObservationIgnored nonisolated(unsafe) private var localConverterOutputFormat: AVAudioFormat?

    @ObservationIgnored nonisolated(unsafe) private var finalizationTimeout: DispatchWorkItem?
    private var sessionGeneration: Int = 0
    @ObservationIgnored nonisolated(unsafe) private var liveASRLease: SpeechResourceLease?

    init() {
        Self.activeInstances.add(self)
    }

    deinit {
        pendingRestart?.cancel()
        finalizationTimeout?.cancel()
        rolloverBackstopTimer?.invalidate()
        if let observer = configurationChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let captureEngine = audioEngine {
            if captureEngine.isRunning {
                captureEngine.stop()
            }
            captureEngine.inputNode.removeTap(onBus: 0)
        }

        requestLock.lock()
        let activeApple = appleSession
        appleSession = nil
        currentLocalEngineIsActive = false
        let activeLocalSessionID = localEngineSessionID
        localEngineSessionID = nil
        let ownership = localModelOwnership
        localModelOwnership = nil
        let leaseToRelease = liveASRLease
        liveASRLease = nil
        localAudioConverter = nil
        localConverterInputFormat = nil
        localConverterOutputFormat = nil
        requestLock.unlock()

        if let leaseToRelease {
            SpeechResourceArbiter.shared.releaseLease(leaseToRelease)
        }
        if let activeApple {
            Task { @MainActor in
                activeApple.cancel()
            }
        }
        if let activeLocalSessionID {
            LocalSpeechEngine.shared.cancel(sessionID: activeLocalSessionID)
        }
        if let ownership {
            LocalSpeechEngine.shared.unloadModel(ownedBy: ownership)
        }
    }

    func start(
        engine: SpeechEngine,
        requireOnDevice: Bool = false,
        localeIdentifier: String? = nil
    ) {
        guard !isRecording, !isStarting, !isFinalizing else { return }
        guard AudioRoutingCoordinator.shared.isMicCaptureAllowed else {
            error = "Microphone capture is paused while speech synthesis playback is active."
            return
        }
        Self.activeInstances.add(self)
        cleanup()
        activeLocaleIdentifier = ScriptLanguageVariants.normalizeLocaleIdentifier(localeIdentifier)
        if engine != .local {
            releaseLocalModel()
        }
        requestLock.lock()
        let needsLease = (liveASRLease == nil)
        requestLock.unlock()
        if needsLease,
           let acquired = SpeechResourceArbiter.shared.acquireLease(
               priority: .liveASR,
               label: "macos-dictation"
           ) {
            requestLock.lock()
            let existing = liveASRLease
            if existing == nil {
                liveASRLease = acquired
            }
            requestLock.unlock()
            if existing != nil {
                SpeechResourceArbiter.shared.releaseLease(acquired)
            }
        }
        self.engine = engine
        self.requireOnDeviceRecognition = requireOnDevice
        self.localeIdentifierOverride = localeIdentifier
        if engine != .local {
            localEngineInfo = nil
        }
        transcript = DictationTranscript()
        audioLevels = Array(repeating: 0, count: 40)
        sessionGeneration &+= 1
        retryCount = 0
        error = nil
        permissionSettingsURL = nil
        isOnDeviceRecognitionUnavailable = false
        keepLocalModelAfterFinalization = false
        shouldRecord = true
        isStarting = true
        isFinalizing = false
        requestMicrophoneAccessAndBegin(for: sessionGeneration)
    }

    func stop() {
        stopInternal(releaseModel: true)
    }

    private func stopInternal(releaseModel: Bool) {
        finalizationTimeout?.cancel()
        finalizationTimeout = nil
        finalizationCompletion = nil
        keepLocalModelAfterFinalization = false
        shouldRecord = false
        sessionGeneration &+= 1
        isRecording = false
        isStarting = false
        error = nil
        permissionSettingsURL = nil
        cleanup()
        activeLocaleIdentifier = nil
        isFinalizing = false
        if releaseModel {
            releaseLocalModel()
        }
        releaseLiveASRLease()
    }

    /// Stop the microphone immediately, but keep callbacks alive until queued speech is finalized.
    func stopAndFinalize(
        keepLocalModelLoaded: Bool = false,
        completion: @escaping () -> Void
    ) {
        if isFinalizing {
            let previous = finalizationCompletion
            keepLocalModelAfterFinalization = keepLocalModelAfterFinalization && keepLocalModelLoaded
            finalizationCompletion = { previous?(); completion() }
            return
        }
        guard isRecording else {
            stopInternal(releaseModel: !keepLocalModelLoaded)
            completion()
            return
        }
        shouldRecord = false
        isRecording = false
        isStarting = false
        isFinalizing = true
        keepLocalModelAfterFinalization = keepLocalModelLoaded
        finalizationCompletion = completion
        stopAudioCapture()

        requestLock.lock()
        let activeApple = appleSession
        let engineSessionID = localEngineSessionID
        if engineSessionID != nil {
            currentLocalEngineIsActive = false
        }
        requestLock.unlock()

        if let activeApple {
            activeApple.finish { [weak self] in self?.completeFinalization() }
        } else if let engineSessionID {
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
        let keepModel = keepLocalModelAfterFinalization
        stopInternal(releaseModel: !keepModel)
        completion?()
    }

    private func requestMicrophoneAccessAndBegin(for generation: Int) {
        guard shouldRecord, sessionGeneration == generation else { return }

        // Headless XCTest runners have no CoreAudio input devices or TCC prompt UI;
        // preserve session state for unit tests without touching CoreAudio HAL or TCC.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            isStarting = false
            return
        }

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
        activeLocaleIdentifier = nil
        error = message
        permissionSettingsURL = settingsURL
        cleanup()
        isFinalizing = false
        releaseLocalModel()
        releaseLiveASRLease()
    }

    private func releaseLiveASRLease() {
        requestLock.lock()
        let lease = liveASRLease
        liveASRLease = nil
        requestLock.unlock()
        if let lease {
            SpeechResourceArbiter.shared.releaseLease(lease)
        }
    }

    private func cleanup() {
        stopAudioCapture()
        requestLock.lock()
        let activeApple = appleSession
        appleSession = nil
        requestLock.unlock()
        activeApple?.cancel()
        stopLocalEngineSession()
    }

    private func stopAudioCapture() {
        configChangeSuppressionGeneration &+= 1
        suppressConfigChange = false
        pendingRestart?.cancel()
        pendingRestart = nil
        rolloverBackstopTimer?.invalidate()
        rolloverBackstopTimer = nil
        if let observer = configurationChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            configurationChangeObserver = nil
        }
        if let captureEngine = audioEngine {
            if captureEngine.isRunning {
                captureEngine.stop()
            }
            captureEngine.inputNode.removeTap(onBus: 0)
            audioEngine = nil
        }
    }

    private func resetAppleRolloverWindow(for generation: Int) {
        restartPolicy.sessionStarted(at: ProcessInfo.processInfo.systemUptime)
        rolloverBackstopTimer?.invalidate()
        rolloverBackstopTimer = Timer.scheduledTimer(withTimeInterval: 58.0, repeats: false) { [weak self] _ in
            guard let self,
                  self.shouldRecord,
                  self.isRecording,
                  self.sessionGeneration == generation else { return }
            self.requestLock.lock()
            let activeApple = self.appleSession
            self.requestLock.unlock()
            activeApple?.rollover()
        }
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

        let captureEngine = AVAudioEngine()
        audioEngine = captureEngine
        suppressConfigChange = false

        // Set selected microphone if configured
        let micUID = NotchSettings.shared.selectedMicUID
        if !micUID.isEmpty, let deviceID = AudioInputDevice.deviceID(forUID: micUID) {
            suppressConfigChange = true
            if let audioUnit = captureEngine.inputNode.audioUnit {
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
            configChangeSuppressionGeneration &+= 1
            let expectedSuppressionGeneration = configChangeSuppressionGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self,
                      self.sessionGeneration == expectedSessionGeneration,
                      self.configChangeSuppressionGeneration == expectedSuppressionGeneration else { return }
                self.suppressConfigChange = false
            }
        }

        if !usesLocalEngine {
            let sessionLocale = effectiveSessionLocaleIdentifier
            guard let resolved = SpeechLocaleSupport.makeSpeechRecognizer(
                forSessionLocale: sessionLocale,
                fallbackGlobalLocale: NotchSettings.shared.speechLocale
            ) else {
                fail("Speech recognition isn't supported for the selected language.")
                return
            }
            let recognizer = resolved.recognizer
            if requireOnDeviceRecognition && !recognizer.supportsOnDeviceRecognition {
                isOnDeviceRecognitionUnavailable = true
                let safeLocaleLabel = ScriptLanguageVariants.normalizeLocaleIdentifier(resolved.resolvedLocale) ?? sessionLocale
                fail(
                    "On-device Apple Speech isn't downloaded for \"\(safeLocaleLabel)\". Download a Local Speech Model in Settings → Speech Models or switch to an on-device locale."
                )
                return
            }
            let session = AppleDictationSession(
                recognizer: recognizer,
                requiresOnDeviceRecognition: requireOnDeviceRecognition
            )
            session.onSegment = { [weak self] in
                guard let self else { return }
                self.transcript.beginSegment()
                if self.shouldRecord && self.sessionGeneration == expectedSessionGeneration {
                    self.resetAppleRolloverWindow(for: expectedSessionGeneration)
                }
            }
            session.onText = { [weak self] text, audioRange in
                guard let self else { return }
                self.transcript.updateApple(text, audioRange: audioRange)
                self.onTextUpdate?(self.transcript.text)
            }
            session.onFailure = { [weak self] message in
                guard let self else { return }
                if self.isFinalizing { self.error = message } else { self.fail(message) }
            }
            requestLock.lock()
            appleSession = session
            requestLock.unlock()
        }

        let inputNode = captureEngine.inputNode
        guard let recordingFormat = AudioInputFormatValidation.validateCaptureSource(node: inputNode, bus: 0) else {
            cleanup()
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
            object: captureEngine,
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

        do {
            try AudioInputTapGuard.installTapSafely(
                on: inputNode,
                bus: 0,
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
                    let sample = channelData[i]
                    if sample.isFinite {
                        sum += sample * sample
                    }
                }
                let rms = sqrt(sum / Float(max(frameLength, 1)))
                let level = CGFloat(min(rms * 5, 1.0))

                let expectedGateGeneration = gateSnapshot.generation
                DispatchQueue.main.async {
                    let currentGate = AudioInputGate.shared.snapshot()
                    guard currentGate.isOpen, currentGate.generation == expectedGateGeneration else { return }
                    guard let self,
                          self.shouldRecord,
                          self.isRecording,
                          self.sessionGeneration == expectedSessionGeneration else { return }
                    var nextLevels = self.audioLevels
                    nextLevels.append(level)
                    if nextLevels.count > 40 {
                        nextLevels.removeFirst(nextLevels.count - 40)
                    }
                    self.audioLevels = nextLevels

                    if !usesLocalEngine {
                        let now = ProcessInfo.processInfo.systemUptime
                        if self.restartPolicy.shouldRestart(level: level, at: now) {
                            self.requestLock.lock()
                            let activeApple = self.appleSession
                            self.requestLock.unlock()
                            activeApple?.rollover()
                        }
                    }
                }
            }
        } catch {
            dictationCaptureLogger.error("AVAudioNode.installTap failed: \(error.localizedDescription, privacy: .public)")
            cleanup()
            if retryCount < maxRetries {
                retryCount += 1
                scheduleRestart(after: 0.5)
            } else {
                fail("Audio input is switching or unavailable. Check your microphone selection and try again.")
            }
            return
        }

        // Install consumers before starting capture so the first buffer is retained.
        if usesLocalEngine {
            transcript.beginSegment()
            startLocalEngineSession()
        } else {
            requestLock.lock()
            let activeApple = appleSession
            requestLock.unlock()
            activeApple?.start()
            resetAppleRolloverWindow(for: expectedSessionGeneration)
        }
        guard shouldRecord else { return }

        do {
            captureEngine.prepare()
            try captureEngine.start()
            guard shouldRecord, sessionGeneration == expectedSessionGeneration else {
                cleanup()
                return
            }
            retryCount = 0
            error = nil
            isStarting = false
            isRecording = true
        } catch {
            dictationCaptureLogger.error("AVAudioEngine.start failed: \(error.localizedDescription, privacy: .public)")
            cleanup()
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

        let startedSessionID = localEngine.start(
            language: Self.localLanguageHint(
                for: info,
                preferredLocale: effectiveSessionLocaleIdentifier,
                explicitLocaleOverride: activeLocaleIdentifier != nil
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
        localEngineSessionID = startedSessionID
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
        let wasActive = currentLocalEngineIsActive || isFinalizing || localEngineSessionID != nil
        currentLocalEngineIsActive = false
        let engineSessionID = localEngineSessionID
        localEngineSessionID = nil
        localAudioConverter?.reset()
        localAudioConverter = nil
        localConverterInputFormat = nil
        localConverterOutputFormat = nil
        requestLock.unlock()

        guard wasActive else { return }
        if let engineSessionID {
            LocalSpeechEngine.shared.cancel(sessionID: engineSessionID)
        }
        finalizationCompletion = nil
    }

    private func releaseLocalModel() {
        requestLock.lock()
        let ownership = localModelOwnership
        localModelOwnership = nil
        requestLock.unlock()
        localEngineInfo = nil
        if let ownership {
            LocalSpeechEngine.shared.unloadModel(ownedBy: ownership)
        }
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

    internal static func localLanguageHint(
        for info: LocalSpeechEngineInfo,
        preferredLocale: String,
        explicitLocaleOverride: Bool = false
    ) -> String? {
        guard !info.languages.isEmpty else { return nil }

        // Free speech usually has no known source language. Nemotron's short
        // streaming chunks can misdetect it, and an explicit per-script language
        // variant override (`#43`) tells Whisper the exact target track language.
        if info.supportsLanguageDetection && !info.isNemotron35Streaming && !explicitLocaleOverride { return nil }

        let normalizedPreferred = ScriptLanguageVariants.normalizeLocaleIdentifier(preferredLocale)
            ?? preferredLocale.replacingOccurrences(of: "_", with: "-")
        let preferred = ScriptLanguageVariants.primaryLanguageCode(normalizedPreferred)
        if !preferred.isEmpty {
            if let exact = info.languages.first(where: {
                $0.replacingOccurrences(of: "_", with: "-")
                    .caseInsensitiveCompare(normalizedPreferred) == .orderedSame
            }) {
                return exact
            }
            if let sameLanguage = info.languages.first(where: {
                ScriptLanguageVariants.primaryLanguageCode($0) == preferred
            }) {
                return sameLanguage
            }
        }

        if info.supportsLanguageDetection && !info.isNemotron35Streaming { return nil }
        if let english = info.languages.first(where: { ScriptLanguageVariants.primaryLanguageCode($0) == "en" }) {
            return english
        }
        return info.languages.first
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
