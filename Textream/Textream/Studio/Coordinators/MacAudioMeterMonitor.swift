//
//  MacAudioMeterMonitor.swift
//  Dante for Creators
//
//  Default-OFF, opt-in 12–15 Hz scalar microphone level monitor for the Film Stage
//  "Test Mic" preflight button (`#146` Phase 4 / `PERF-1`, `SEC-6`).
//  - Never runs automatically on launch or stage entry (zero idle CPU / zero Bluetooth HFP shift).
//  - Gated on `AudioRoutingCoordinator.shared.isMicCaptureAllowed` and microphone authorization.
//  - Auto-stops after 15 seconds, on `didResignActive`, stage switch, window hide, or Start Prompter.
//

import AppKit
import AVFoundation
import Foundation
import Observation

@Observable
@MainActor
final class MacAudioMeterMonitor {
    private(set) var isRunning = false
    private(set) var level: Float = 0
    private(set) var statusMessage: String?

    private var audioEngine: AVAudioEngine?
    private var autoStopTask: Task<Void, Never>?
    private var resignObserver: NSObjectProtocol?
    private var lastUIUpdateUptime: TimeInterval = 0

    static let autoStopDurationSeconds: Double = 15.0
    static let maxUpdateHz: Double = 15.0

    func start(listeningMode: ListeningMode) {
        guard !isRunning else { return }
        guard listeningMode != .classic else {
            statusMessage = "Mic test isn't needed in Classic Auto-Scroll mode."
            return
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            statusMessage = "Allow Microphone access in System Settings to test your mic."
            return
        }
        guard AudioRoutingCoordinator.shared.isMicCaptureAllowed else {
            statusMessage = "Mic test paused while speech playback is active."
            return
        }

        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let format = inputNode.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            statusMessage = "No active microphone input detected."
            return
        }

        let minInterval = 1.0 / Self.maxUpdateHz
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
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
            let now = ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in
                guard let self, self.isRunning else { return }
                if now - self.lastUIUpdateUptime >= minInterval {
                    self.lastUIUpdateUptime = now
                    self.level = normalized
                }
            }
        }

        do {
            try engine.start()
            self.audioEngine = engine
            self.isRunning = true
            self.statusMessage = "Listening for 15s…"
            installAutoStopAndResignObservers()
        } catch {
            inputNode.removeTap(onBus: 0)
            self.statusMessage = "Couldn't start microphone test: \(error.localizedDescription)"
            self.isRunning = false
        }
    }

    func stop() {
        autoStopTask?.cancel()
        autoStopTask = nil
        if let resignObserver {
            NotificationCenter.default.removeObserver(resignObserver)
            self.resignObserver = nil
        }
        if let engine = audioEngine {
            if engine.isRunning {
                engine.stop()
            }
            engine.inputNode.removeTap(onBus: 0)
            audioEngine = nil
        }
        isRunning = false
        level = 0
        if statusMessage == "Listening for 15s…" {
            statusMessage = nil
        }
    }

    private func installAutoStopAndResignObservers() {
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.stop()
            }
        }

        autoStopTask?.cancel()
        autoStopTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.autoStopDurationSeconds))
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }
}
