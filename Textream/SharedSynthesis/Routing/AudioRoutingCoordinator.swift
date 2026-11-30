//
//  AudioRoutingCoordinator.swift
//  Dante for Creators
//
//  Central coordinator enforcing `#101a` audio routing isolation, atomic `AudioInputGate`
//  control, dynamic `.dataPlayedBack` acoustic tail drain, `SpeechResourceArbiter` leases,
//  OBS desktop-audio safety, and fail-closed route/interruption/background teardown.
//

@preconcurrency import AVFoundation
import DanteSynthesisKit
import Foundation
import Observation
import os

@Observable
@MainActor
final class AudioRoutingCoordinator {
    static let shared = AudioRoutingCoordinator()

    private(set) var mode: AudioIsolationMode = .playbackOnly
    private(set) var isSynthesisPlaybackActive: Bool = false
    private(set) var isAcousticDrainPending: Bool = false
    private(set) var isCaptureRecordingActive: Bool = false
    private(set) var currentOutputRoute: OutputRouteDescriptor = AudioRoutePolicy.currentDefaultOutputRoute()
    private(set) var lastPrivateCueDecision: PrivateCueRouteDecision = PrivateCueRouteDecision(
        isAllowed: false,
        isHeadphoneClass: false,
        reason: "Private live cues are disabled by default."
    )
    private(set) var obsRecordingState: OBSRecordingState = .idle
    private(set) var obsHasUnmutedDesktopAudioCapture: Bool = false

    // Opt-in policy flags (strictly fail-closed defaults)
    var livePrivateCuesOptIn: Bool = false {
        didSet { evaluatePrivateCueEligibility() }
    }
    var screenCaptureDisclosureAccepted: Bool = false {
        didSet { evaluatePrivateCueEligibility() }
    }
    var usbLoopbackVerified: Bool = false {
        didSet { evaluatePrivateCueEligibility() }
    }
    var selectedSecondaryCueDeviceUID: String? {
        didSet { evaluatePrivateCueEligibility() }
    }

    /// Callback invoked when route change, interruption, OBS hazard, or backgrounding requires
    /// immediate fail-closed stoppage of synthesis or private cues (without stopping video capture).
    @ObservationIgnored var onEmergencyAudioHalt: (@MainActor (String) -> Void)?

    /// Atomic mirror of microphone capture allowance safe to read from any thread (`nonisolated`).
    @ObservationIgnored private let micAllowedLock = OSAllocatedUnfairLock<Bool>(initialState: true)
    @ObservationIgnored private var activeGateHoldToken: UUID?
    @ObservationIgnored private var drainTask: Task<Void, Never>?
    @ObservationIgnored private let audioSessionQueue = DispatchQueue(
        label: "com.playbookinteractivemediallc.app.audio-session-serial",
        qos: .userInitiated
    )
    @ObservationIgnored private var observersInstalled = false

    let inputGate: AudioInputGate
    let resourceArbiter: SpeechResourceArbiter

    init(
        inputGate: AudioInputGate = .shared,
        resourceArbiter: SpeechResourceArbiter = .shared
    ) {
        self.inputGate = inputGate
        self.resourceArbiter = resourceArbiter
        evaluatePrivateCueEligibility()
    }

    /// Thread-safe guard checked by `SpeechRecognizer.start/resume`, `SpeechFollower.start/resume`,
    /// and `DictationManager.start` (`#101a`).
    nonisolated var isMicCaptureAllowed: Bool {
        micAllowedLock.withLock { $0 }
    }

    func installSystemObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true

        #if os(iOS)
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAudioRouteChanged()
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemInterruption(reason: "iOS audio session interruption")
            }
        }
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemInterruption(reason: "Media services were reset")
            }
        }
        #endif
    }

    func setMode(_ newMode: AudioIsolationMode) {
        mode = newMode
        refreshMicAllowanceFlag()
        evaluatePrivateCueEligibility()
    }

    /// Marks active video/camera recording state. On iOS, while `isCaptureRecordingActive == true`,
    /// `AudioRoutingCoordinator` NEVER mutates `AVAudioSession` category/active state.
    func setCaptureRecordingActive(_ active: Bool) {
        isCaptureRecordingActive = active
        if active {
            evaluatePrivateCueEligibility()
            if !lastPrivateCueDecision.isAllowed {
                onEmergencyAudioHalt?(lastPrivateCueDecision.reason)
            }
        }
    }

    func updateOBSState(recordingState: OBSRecordingState, hasUnmutedDesktopAudioCapture: Bool) {
        obsRecordingState = recordingState
        obsHasUnmutedDesktopAudioCapture = hasUnmutedDesktopAudioCapture
        evaluatePrivateCueEligibility()
        if isCaptureRecordingActive || recordingState.isLiveOrUnknown {
            if !lastPrivateCueDecision.isAllowed {
                onEmergencyAudioHalt?(lastPrivateCueDecision.reason)
            }
        }
    }

    /// Called right before synthesis playback begins: atomically closes `AudioInputGate`
    /// and blocks microphone capture / dictation so synthetic audio cannot leak into ASR.
    @discardableResult
    func beginSynthesisPlayback() -> UInt64 {
        drainTask?.cancel()
        drainTask = nil
        isSynthesisPlaybackActive = true
        isAcousticDrainPending = false

        let hold: (token: UUID, generation: UInt64)
        if let existing = activeGateHoldToken {
            hold = (existing, inputGate.generation)
        } else {
            hold = inputGate.close()
            activeGateHoldToken = hold.token
        }
        refreshMicAllowanceFlag()
        return hold.generation
    }

    /// Called strictly from `.dataPlayedBack` (never `.dataConsumed`) when playback audio finishes.
    /// Waits the hardware-aware acoustic tail drain before reopening `AudioInputGate`.
    func finishSynthesisPlaybackAndDrain(
        outputLatency: TimeInterval? = nil,
        inputLatency: TimeInterval = 0.02,
        onDrainComplete: (@MainActor () -> Void)? = nil
    ) {
        isSynthesisPlaybackActive = false
        isAcousticDrainPending = true
        let route = AudioRoutePolicy.currentDefaultOutputRoute()
        currentOutputRoute = route

        let isHeadphones = route.portKind == .wiredHeadphones
            || route.portKind == .bluetoothA2DP
            || route.portKind == .bluetoothHFP
            || route.portKind == .bluetoothLE
        let drainSec = AudioInputGate.acousticTailDrainSeconds(
            outputPresentationLatency: outputLatency ?? route.outputLatencySeconds,
            inputPresentationLatency: inputLatency,
            isHeadphones: isHeadphones
        )

        drainTask?.cancel()
        drainTask = Task { @MainActor [weak self] in
            let ns = UInt64(max(0.05, drainSec) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            guard !Task.isCancelled, let self else { return }
            self.completeDrainAndOpenGate()
            onDrainComplete?()
        }
    }

    /// Immediately aborts synthesis playback and releases the gate hold cleanly (e.g. stop / cancel).
    func abortSynthesisPlaybackImmediately() {
        drainTask?.cancel()
        drainTask = nil
        isSynthesisPlaybackActive = false
        isAcousticDrainPending = false
        completeDrainAndOpenGate()
    }

    private func completeDrainAndOpenGate() {
        isAcousticDrainPending = false
        if let token = activeGateHoldToken {
            activeGateHoldToken = nil
            _ = inputGate.open(token: token)
        }
        refreshMicAllowanceFlag()
    }

    func handleAudioRouteChanged() {
        currentOutputRoute = AudioRoutePolicy.currentDefaultOutputRoute()
        evaluatePrivateCueEligibility()
        if !lastPrivateCueDecision.isAllowed {
            onEmergencyAudioHalt?("Audio output route changed: \(lastPrivateCueDecision.reason)")
        }
    }

    func handleSystemInterruption(reason: String) {
        onEmergencyAudioHalt?(reason)
        if isSynthesisPlaybackActive || isAcousticDrainPending {
            abortSynthesisPlaybackImmediately()
        }
    }

    func handleAppSceneInactiveOrBackgrounded() {
        onEmergencyAudioHalt?("App became inactive or backgrounded; cues halted fail-closed.")
        if isSynthesisPlaybackActive || isAcousticDrainPending {
            abortSynthesisPlaybackImmediately()
        }
    }

    /// Serializes iOS `AVAudioSession` transitions during `.turnBasedRehearsal` ONLY when
    /// `isCaptureRecordingActive == false` (hard `#101a` invariant).
    func configureIOSRehearsalAudioSession(forPlayback: Bool) async {
        #if os(iOS)
        guard !isCaptureRecordingActive else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            audioSessionQueue.async {
                let session = AVAudioSession.sharedInstance()
                do {
                    if forPlayback {
                        try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
                    } else {
                        try session.setCategory(.record, mode: .measurement, options: [])
                    }
                    try session.setActive(true)
                } catch {
                    // Fail safely without crashing rehearsal
                }
                continuation.resume()
            }
        }
        #else
        _ = forPlayback
        #endif
    }

    @discardableResult
    func evaluatePrivateCueEligibility() -> PrivateCueRouteDecision {
        let route: OutputRouteDescriptor
        #if os(macOS)
        if let uid = selectedSecondaryCueDeviceUID,
           let matched = AudioRoutePolicy.macOSOutputDevices().first(where: { $0.identifier == uid })
        {
            route = matched
        } else {
            route = AudioRoutePolicy.currentDefaultOutputRoute()
        }
        let isMacOS = true
        #else
        route = AudioRoutePolicy.currentDefaultOutputRoute()
        let isMacOS = false
        #endif
        currentOutputRoute = route

        let decision = AudioRoutePolicy.evaluateLivePrivateCueRoute(
            route: route,
            isMacOS: isMacOS,
            livePrivateCuesOptIn: livePrivateCuesOptIn,
            screenCaptureDisclosureAccepted: screenCaptureDisclosureAccepted,
            usbLoopbackVerified: usbLoopbackVerified,
            obsRecordingState: obsRecordingState,
            obsHasUnmutedDesktopAudioCapture: obsHasUnmutedDesktopAudioCapture
        )
        lastPrivateCueDecision = decision
        return decision
    }

    private func refreshMicAllowanceFlag() {
        let allowed: Bool
        if isSynthesisPlaybackActive || isAcousticDrainPending {
            allowed = false
        } else if mode == .playbackOnly && activeGateHoldToken != nil {
            allowed = false
        } else {
            allowed = inputGate.isOpen
        }
        micAllowedLock.withLock { $0 = allowed }
    }
}
