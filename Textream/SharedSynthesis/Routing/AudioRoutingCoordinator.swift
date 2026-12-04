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

#if os(macOS)
import CoreAudio
#endif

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

    /// Multi-subscriber emergency audio halt registry so RecordingCueScheduler, TableRead, and
    /// RehearsalCoordinator can all receive fail-closed halts without overwriting each other.
    @ObservationIgnored private var emergencyHaltHandlers: [UUID: @MainActor (String) -> Void] = [:]

    /// Atomic mirrors safe to read from any thread (`nonisolated`).
    @ObservationIgnored private let micAllowedLock = OSAllocatedUnfairLock<Bool>(initialState: true)
    @ObservationIgnored private let captureRecordingActiveLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    @ObservationIgnored private var activeGateHoldToken: UUID?
    @ObservationIgnored private var drainTask: Task<Void, Never>?
    @ObservationIgnored private let audioSessionQueue = DispatchQueue(
        label: "com.playbookinteractivemediallc.app.audio-session-serial",
        qos: .userInitiated
    )
    @ObservationIgnored private var observersInstalled = false
    @ObservationIgnored private var notificationTokens: [NSObjectProtocol] = []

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
    /// and `DictationManager.start` (`#101a`). Always intersects with `inputGate.isOpen`.
    nonisolated var isMicCaptureAllowed: Bool {
        micAllowedLock.withLock { $0 } && inputGate.isOpen
    }

    @discardableResult
    func registerEmergencyHaltHandler(_ handler: @escaping @MainActor (String) -> Void) -> UUID {
        let id = UUID()
        emergencyHaltHandlers[id] = handler
        return id
    }

    func unregisterEmergencyHaltHandler(_ id: UUID) {
        emergencyHaltHandlers.removeValue(forKey: id)
    }

    private func notifyEmergencyAudioHalt(_ reason: String) {
        for handler in emergencyHaltHandlers.values {
            handler(reason)
        }
    }

    func installSystemObservers() {
        guard !observersInstalled else { return }
        observersInstalled = true

        #if os(iOS)
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let rawReason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                    .flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                Task { @MainActor [weak self] in
                    self?.handleAudioRouteChanged(iosRouteChangeReason: rawReason)
                }
            }
        )
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSystemInterruption(reason: "iOS audio session interruption")
                }
            }
        )
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSystemInterruption(reason: "Media services were reset")
                }
            }
        )
        #elseif os(macOS)
        installMacOSCoreAudioListeners()
        #endif
    }

    #if os(macOS)
    private func installMacOSCoreAudioListeners() {
        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyDevices,
        ]
        for selector in selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                DispatchQueue.main
            ) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.handleAudioRouteChanged()
                }
            }
        }
    }
    #endif

    func setMode(_ newMode: AudioIsolationMode) {
        mode = newMode
        refreshMicAllowanceFlag()
        evaluatePrivateCueEligibility()
    }

    /// Marks active video/camera recording state (including `.stopping` until file finalize completes).
    /// On iOS, while `isCaptureRecordingActive == true`, `AudioRoutingCoordinator` NEVER mutates
    /// `AVAudioSession` category/active state.
    func setCaptureRecordingActive(_ active: Bool) {
        isCaptureRecordingActive = active
        captureRecordingActiveLock.withLock { $0 = active }
        if active {
            evaluatePrivateCueEligibility()
            if !lastPrivateCueDecision.isAllowed {
                notifyEmergencyAudioHalt(lastPrivateCueDecision.reason)
            }
        }
    }

    func updateOBSState(recordingState: OBSRecordingState, hasUnmutedDesktopAudioCapture: Bool) {
        obsRecordingState = recordingState
        obsHasUnmutedDesktopAudioCapture = hasUnmutedDesktopAudioCapture
        evaluatePrivateCueEligibility()
        if isCaptureRecordingActive || recordingState.isLiveOrUnknown || hasUnmutedDesktopAudioCapture {
            if !lastPrivateCueDecision.isAllowed {
                notifyEmergencyAudioHalt(lastPrivateCueDecision.reason)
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

        let isHeadphones = route.portKind == .wiredHeadphones || route.isBluetooth
        let drainSec = AudioInputGate.acousticTailDrainSeconds(
            outputPresentationLatency: outputLatency ?? route.outputLatencySeconds,
            inputPresentationLatency: inputLatency,
            isHeadphones: isHeadphones,
            isBluetooth: route.isBluetooth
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

    /// Handles OS audio output route changes (`FAIL-3`):
    /// - Enforces fail-closed private-cue emergency halts whenever recording, OBS live/desktop capture,
    ///   or `.liveRecordingWithPrivateCues` mode is active.
    /// - For standalone `.playbackOnly` / `.turnBasedRehearsal` Table Read (when NOT recording),
    ///   plugging in headphones continues playing seamlessly; only `.oldDeviceUnavailable` (unplugging
    ///   headphones) halts playback cleanly so audio never blares unexpectedly out of speakers.
    #if os(iOS)
    func handleAudioRouteChanged(iosRouteChangeReason: AVAudioSession.RouteChangeReason? = nil) {
        currentOutputRoute = AudioRoutePolicy.currentDefaultOutputRoute()
        evaluatePrivateCueEligibility()
        let enforcesPrivateCueIsolation = isCaptureRecordingActive
            || obsRecordingState.isLiveOrUnknown
            || obsHasUnmutedDesktopAudioCapture
            || mode == .liveRecordingWithPrivateCues
        if enforcesPrivateCueIsolation {
            if !lastPrivateCueDecision.isAllowed {
                notifyEmergencyAudioHalt("Audio output route changed: \(lastPrivateCueDecision.reason)")
            }
            return
        }
        if iosRouteChangeReason == .oldDeviceUnavailable, isSynthesisPlaybackActive {
            notifyEmergencyAudioHalt("Audio output device disconnected.")
        }
    }
    #else
    func handleAudioRouteChanged() {
        currentOutputRoute = AudioRoutePolicy.currentDefaultOutputRoute()
        evaluatePrivateCueEligibility()
        let enforcesPrivateCueIsolation = isCaptureRecordingActive
            || obsRecordingState.isLiveOrUnknown
            || obsHasUnmutedDesktopAudioCapture
            || mode == .liveRecordingWithPrivateCues
        if enforcesPrivateCueIsolation && !lastPrivateCueDecision.isAllowed {
            notifyEmergencyAudioHalt("Audio output route changed: \(lastPrivateCueDecision.reason)")
        }
    }
    #endif

    func handleSystemInterruption(reason: String) {
        notifyEmergencyAudioHalt(reason)
        if isSynthesisPlaybackActive || isAcousticDrainPending {
            abortSynthesisPlaybackImmediately()
        }
    }

    func handleAppSceneInactiveOrBackgrounded() {
        notifyEmergencyAudioHalt("App became inactive or backgrounded; cues halted fail-closed.")
        if isSynthesisPlaybackActive || isAcousticDrainPending {
            abortSynthesisPlaybackImmediately()
        }
    }

    /// Serializes iOS `AVAudioSession` `.playback` setup/teardown for standalone Table Read on
    /// `audioSessionQueue`, atomically gated on `!captureRecordingActiveLock` and `!arbiter.isRecordingOrLiveASRActive`
    /// so Table Read can never interrupt an active `CaptureController` camera recording or live ASR (`SEC-3`, `FAIL-3`).
    @discardableResult
    func configureIOSPlaybackAudioSession(
        active: Bool,
        arbiter: SpeechResourceArbiter = .shared
    ) async -> Bool {
        #if os(iOS)
        guard !captureRecordingActiveLock.withLock({ $0 }),
              !arbiter.isRecordingOrLiveASRActive else {
            return false
        }
        let recordingLock = captureRecordingActiveLock
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            audioSessionQueue.async {
                guard !recordingLock.withLock({ $0 }),
                      !arbiter.isRecordingOrLiveASRActive else {
                    continuation.resume(returning: false)
                    return
                }
                let session = AVAudioSession.sharedInstance()
                do {
                    if active {
                        try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
                        try session.setActive(true)
                    } else {
                        try session.setActive(false, options: [.notifyOthersOnDeactivation])
                    }
                    continuation.resume(returning: true)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }
        #else
        _ = active
        _ = arbiter
        return !captureRecordingActiveLock.withLock({ $0 })
        #endif
    }

    /// Serializes iOS `AVAudioSession` transitions during `.turnBasedRehearsal` ONLY when
    /// `isCaptureRecordingActive == false` (re-checked atomically on `audioSessionQueue` to prevent TOCTOU).
    func configureIOSRehearsalAudioSession(forPlayback: Bool) async {
        #if os(iOS)
        guard !captureRecordingActiveLock.withLock({ $0 }) else { return }
        let recordingLock = captureRecordingActiveLock
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            audioSessionQueue.async {
                guard !recordingLock.withLock({ $0 }) else {
                    continuation.resume()
                    return
                }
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
        if let uid = selectedSecondaryCueDeviceUID, !uid.isEmpty,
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
