//
//  MacAudioMeterMonitor.swift
//  Dante for Creators
//
//  Default-OFF, opt-in 12–15 Hz scalar microphone level monitor for the Film Stage
//  "Test Mic" preflight button (`#146` Phase 4 / `PERF-1`, `SEC-6`).
//  - Never runs automatically on launch or stage entry (zero idle CPU / zero Bluetooth HFP shift).
//  - Gated on `AudioRoutingCoordinator.shared.isMicCaptureAllowed` and microphone authorization.
//  - Throttles on the audio render thread via `OSAllocatedUnfairLock` BEFORE hopping to `@MainActor`.
//  - Applies `NotchSettings.shared.selectedMicUID`, registers an `AudioRoutingCoordinator` halt
//    handler, observes `.AVAudioEngineConfigurationChange`, and cleans up cleanly in `deinit`.
//

import AppKit
import AVFoundation
import CoreAudio
import Foundation
import Observation
import os

@Observable
@MainActor
final class MacAudioMeterMonitor {
    private(set) var isRunning = false
    private(set) var level: Float = 0
    private(set) var statusMessage: String?

    @ObservationIgnored nonisolated(unsafe) private var audioEngine: AVAudioEngine?
    @ObservationIgnored nonisolated(unsafe) private var autoStopTask: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var resignObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var configChangeObserver: NSObjectProtocol?
    @ObservationIgnored nonisolated(unsafe) private var emergencyHaltToken: UUID?
    @ObservationIgnored private var suppressConfigChange = false
    @ObservationIgnored private var sessionGeneration: UInt64 = 0

    static let autoStopDurationSeconds: Double = 15.0
    static let maxUpdateHz: Double = 15.0

    deinit {
        autoStopTask?.cancel()
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
        }
        if let configChangeObserver {
            NotificationCenter.default.removeObserver(configChangeObserver)
        }
        if let engine = audioEngine {
            if engine.isRunning {
                engine.stop()
            }
            engine.inputNode.removeTap(onBus: 0)
        }
        if let haltToken = emergencyHaltToken {
            Task { @MainActor in
                AudioRoutingCoordinator.shared.unregisterEmergencyHaltHandler(haltToken)
            }
        }
    }

    /// Creates a nonisolated audio tap closure so CoreAudio never executes a `@MainActor` thunk
    /// and never spawns more than `maxUpdateHz` MainActor tasks per second.
    nonisolated private static func makeAudioTapBlock(
        minInterval: TimeInterval,
        throttleLock: OSAllocatedUnfairLock<TimeInterval>,
        onLevel: @escaping @Sendable (Float) -> Void
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in
            let now = ProcessInfo.processInfo.systemUptime
            let shouldEmit = throttleLock.withLock { lastUptime -> Bool in
                guard now - lastUptime >= minInterval else { return false }
                lastUptime = now
                return true
            }
            guard shouldEmit else { return }
            guard let channelData = buffer.floatChannelData?[0] else { return }
            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else { return }
            var sum: Float = 0
            for i in 0..<frameLength {
                let sample = channelData[i]
                sum += sample * sample
            }
            let rms = sqrt(sum / Float(frameLength))
            let normalized = min(1.0, max(0.0, rms * 5.5))
            onLevel(normalized)
        }
    }

    func start(listeningMode: ListeningMode) {
        guard !isRunning else { return }
        guard listeningMode != .classic else {
            statusMessage = "Mic test isn't needed in Classic Auto-Scroll mode."
            return
        }

        let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if authStatus == .notDetermined {
            sessionGeneration &+= 1
            let pendingGeneration = sessionGeneration
            statusMessage = "Requesting Microphone permission…"
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionGeneration == pendingGeneration else { return }
                    if granted {
                        self.start(listeningMode: listeningMode)
                    } else {
                        self.statusMessage = "Allow Microphone access in System Settings to test your mic."
                    }
                }
            }
            return
        }
        guard authStatus == .authorized else {
            statusMessage = "Allow Microphone access in System Settings to test your mic."
            return
        }
        guard AudioRoutingCoordinator.shared.isMicCaptureAllowed else {
            statusMessage = "Mic test paused while speech playback is active."
            return
        }

        sessionGeneration &+= 1
        let expectedGeneration = sessionGeneration
        startEngineAttempt(expectedGeneration: expectedGeneration, remainingRetries: 3)
    }

    private func startEngineAttempt(expectedGeneration: UInt64, remainingRetries: Int) {
        guard sessionGeneration == expectedGeneration else { return }
        guard AudioRoutingCoordinator.shared.isMicCaptureAllowed else {
            statusMessage = "Mic test paused while speech playback is active."
            isRunning = false
            return
        }
        suppressConfigChange = false

        let engine = AVAudioEngine()
        let micUID = NotchSettings.shared.selectedMicUID
        if !micUID.isEmpty, let deviceID = AudioInputDevice.deviceID(forUID: micUID) {
            suppressConfigChange = true
            if let audioUnit = engine.inputNode.audioUnit {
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
                guard let self, self.sessionGeneration == expectedGeneration else { return }
                self.suppressConfigChange = false
            }
        }

        let inputNode = engine.inputNode
        guard let format = AudioInputFormatValidation.validateCaptureSource(node: inputNode, bus: 0) else {
            if remainingRetries > 0 {
                statusMessage = "Connecting to microphone…"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.startEngineAttempt(expectedGeneration: expectedGeneration, remainingRetries: remainingRetries - 1)
                }
            } else {
                statusMessage = "No active microphone input detected."
            }
            return
        }

        let minInterval = 1.0 / Self.maxUpdateHz
        let throttleLock = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
        let tapBlock = Self.makeAudioTapBlock(
            minInterval: minInterval,
            throttleLock: throttleLock
        ) { [weak self] normalized in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, self.sessionGeneration == expectedGeneration else { return }
                self.level = normalized
            }
        }
        do {
            try AudioInputTapGuard.installTapSafely(on: inputNode, bus: 0, bufferSize: 1024, format: format, block: tapBlock)
        } catch {
            inputNode.removeTap(onBus: 0)
            if remainingRetries > 0 {
                statusMessage = "Connecting to microphone…"
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.startEngineAttempt(expectedGeneration: expectedGeneration, remainingRetries: remainingRetries - 1)
                }
            } else {
                self.statusMessage = "Microphone is switching or unavailable. Check your mic selection and try again."
                self.isRunning = false
            }
            return
        }

        do {
            try engine.start()
            self.audioEngine = engine
            self.isRunning = true
            self.statusMessage = "Listening for 15s…"
            installObservers(for: engine)
        } catch {
            inputNode.removeTap(onBus: 0)
            self.statusMessage = "Couldn't start microphone test: \(error.localizedDescription)"
            self.isRunning = false
        }
    }

    func stop() {
        sessionGeneration &+= 1
        autoStopTask?.cancel()
        autoStopTask = nil
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        if let configChangeObserver {
            NotificationCenter.default.removeObserver(configChangeObserver)
            self.configChangeObserver = nil
        }
        if let haltToken = emergencyHaltToken {
            AudioRoutingCoordinator.shared.unregisterEmergencyHaltHandler(haltToken)
            self.emergencyHaltToken = nil
        }
        if let engine = audioEngine {
            if engine.isRunning {
                engine.stop()
            }
            engine.inputNode.removeTap(onBus: 0)
            audioEngine = nil
        }
        suppressConfigChange = false
        isRunning = false
        level = 0
        if statusMessage == "Listening for 15s…"
            || statusMessage == "Requesting Microphone permission…"
            || statusMessage == "Connecting to microphone…" {
            statusMessage = nil
        }
    }

    private func installObservers(for engine: AVAudioEngine) {
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.stop()
            }
        }

        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, !self.suppressConfigChange else { return }
                self.stop()
                self.statusMessage = "Audio input changed. Click Test Mic to test again."
            }
        }

        emergencyHaltToken = AudioRoutingCoordinator.shared.registerEmergencyHaltHandler { [weak self] _ in
            self?.stop()
        }

        autoStopTask?.cancel()
        autoStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.autoStopDurationSeconds))
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }
}
