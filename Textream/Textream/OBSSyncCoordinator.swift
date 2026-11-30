//
//  OBSSyncCoordinator.swift
//  Dante for Creators
//
//  Loop-free, 6-state bidirectional OBS Studio WebSocket v5 recording coordinator.
//  Ensures Dante-triggered StartRecord / StopRecord sessions anchor TakeTimelineRecorder
//  strictly to confirmed OBS_WEBSOCKET_OUTPUT_STARTED events without echo loops.
//

import Foundation

struct OBSSyncSettingsSnapshot: Equatable, Sendable {
    let obsWebSocketEnabled: Bool
    let obsTriggerRecordingOnStart: Bool
    let obsStopRecordingOnStop: Bool
    let obsAutoStartTeleprompter: Bool
    let obsAutoStopTeleprompter: Bool
}

@MainActor
final class OBSSyncCoordinator {
    typealias SettingsSnapshot = OBSSyncSettingsSnapshot

    enum SyncState: Equatable {
        case idle
        case awaitingOBSStart(token: UUID)
        case cancellingOBSStart(token: UUID)
        case syncedRecording(initiatedByDante: Bool, obsStartedAt: TimeInterval)
        case awaitingOBSStop(token: UUID, takeID: UUID?)
        case awaitingOBSStopThenStart(previousTakeID: UUID?, stopToken: UUID, startToken: UUID)
    }

    private(set) var state: SyncState = .idle

    private let obsClient: OBSWebSocketClient
    private let settingsProvider: () -> SettingsSnapshot
    private let canAutoStartPrompter: () -> Bool
    private let isPrompterActive: () -> Bool
    private let launchPrompter: (_ anchorTimestamp: TimeInterval?, _ obsAnchored: Bool, _ awaitingOBSStart: Bool) -> Bool
    private let anchorAndResumeActivePrompter: (_ anchorTimestamp: TimeInterval) -> Void
    private let releasePrompter: (_ anchorTimestamp: TimeInterval?, _ obsAnchored: Bool, _ warningMessage: String?) -> Void
    private let dismissPrompter: (_ obsOutputFilename: String?) -> Void
    private let attachOBSOutputFilename: (_ filename: String, _ takeID: UUID) -> Void
    private let recordPendingOBSOutputFilename: (_ filename: String) -> Void
    private let clock: () -> TimeInterval
    private let sleep: @Sendable (Duration) async throws -> Void
    private let startTimeout: Duration
    private let startingExtendedTimeout: Duration
    private let cancelGraceDuration: Duration
    private let stopTimeout: Duration

    private var timerTask: Task<Void, Never>?
    private var hasPendingStaleStop: Bool = false
    private var pendingStaleStopTakeID: UUID? = nil

    init(
        obsClient: OBSWebSocketClient,
        settings: @escaping () -> SettingsSnapshot,
        canAutoStartPrompter: @escaping () -> Bool,
        isPrompterActive: @escaping () -> Bool,
        launchPrompter: @escaping (_ anchorTimestamp: TimeInterval?, _ obsAnchored: Bool, _ awaitingOBSStart: Bool) -> Bool,
        anchorAndResumeActivePrompter: @escaping (_ anchorTimestamp: TimeInterval) -> Void,
        releasePrompter: @escaping (_ anchorTimestamp: TimeInterval?, _ obsAnchored: Bool, _ warningMessage: String?) -> Void,
        dismissPrompter: @escaping (_ obsOutputFilename: String?) -> Void,
        attachOBSOutputFilename: @escaping (_ filename: String, _ takeID: UUID) -> Void,
        recordPendingOBSOutputFilename: @escaping (_ filename: String) -> Void,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { duration in try await Task.sleep(for: duration) },
        startTimeout: Duration = .seconds(3),
        startingExtendedTimeout: Duration = .seconds(5),
        cancelGraceDuration: Duration = .seconds(3),
        stopTimeout: Duration = .seconds(12)
    ) {
        self.obsClient = obsClient
        self.settingsProvider = settings
        self.canAutoStartPrompter = canAutoStartPrompter
        self.isPrompterActive = isPrompterActive
        self.launchPrompter = launchPrompter
        self.anchorAndResumeActivePrompter = anchorAndResumeActivePrompter
        self.releasePrompter = releasePrompter
        self.dismissPrompter = dismissPrompter
        self.attachOBSOutputFilename = attachOBSOutputFilename
        self.recordPendingOBSOutputFilename = recordPendingOBSOutputFilename
        self.clock = clock
        self.sleep = sleep
        self.startTimeout = startTimeout
        self.startingExtendedTimeout = startingExtendedTimeout
        self.cancelGraceDuration = cancelGraceDuration
        self.stopTimeout = stopTimeout
    }

    /// Explicit local user-initiated prompter launch (Start button / Cmd+Return).
    /// External URL schemes, macOS Services, and Director Mode MUST NOT call this method.
    func beginPrompterLaunch() {
        let cfg = settingsProvider()
        guard cfg.obsWebSocketEnabled,
              cfg.obsTriggerRecordingOnStart,
              obsClient.state.isConnected else {
            _ = launchPrompter(nil, false, false)
            return
        }

        switch state {
        case .awaitingOBSStart, .awaitingOBSStopThenStart:
            // Ignore duplicate Start clicks while already arming.
            return

        case .cancellingOBSStart(let existingToken):
            // Reuse the in-flight OBS StartRecord token cleanly instead of firing a duplicate.
            cancelTimer()
            state = .awaitingOBSStart(token: existingToken)
            guard launchPrompter(nil, false, true) else {
                state = .cancellingOBSStart(token: existingToken)
                scheduleCancelGraceTimer(token: existingToken)
                return
            }
            scheduleStartTimeout(token: existingToken, duration: startTimeout)

        case .awaitingOBSStop(let stopToken, let prevTakeID):
            // Previous take is still flushing in OBS — arm Take 2 and trigger StartRecord as soon
            // as OBS_WEBSOCKET_OUTPUT_STOPPED arrives (or fall back locally on timeout).
            cancelTimer()
            let startToken = UUID()
            state = .awaitingOBSStopThenStart(
                previousTakeID: prevTakeID,
                stopToken: stopToken,
                startToken: startToken
            )
            guard launchPrompter(nil, false, true) else {
                state = .awaitingOBSStop(token: stopToken, takeID: prevTakeID)
                scheduleStopTimeout(token: stopToken)
                return
            }
            scheduleStopThenStartTimeout(startToken: startToken, duration: startingExtendedTimeout)

        case .idle, .syncedRecording:
            if obsClient.isOBSRecording {
                // OBS is already recording: never fabricate a false 00:00 anchor or claim stop ownership.
                state = .idle
                _ = launchPrompter(nil, false, false)
                return
            }

            let token = UUID()
            state = .awaitingOBSStart(token: token)
            guard launchPrompter(nil, false, true) else {
                state = .idle
                return
            }
            scheduleStartTimeout(token: token, duration: startTimeout)
            dispatchStartRecord(token: token)
        }
    }

    func handleOBSRecordingStarting() {
        if case .awaitingOBSStart(let token) = state {
            // Encoder is initializing — extend confirmation window to avoid premature fallback.
            scheduleStartTimeout(token: token, duration: startingExtendedTimeout)
        }
    }

    func handleOBSRecordingStarted(at timestamp: TimeInterval) {
        let cfg = settingsProvider()
        switch state {
        case .awaitingOBSStart:
            cancelTimer()
            clearPendingStaleStop()
            state = .syncedRecording(initiatedByDante: true, obsStartedAt: timestamp)
            releasePrompter(timestamp, true, nil)

        case .cancellingOBSStart:
            cancelTimer()
            if cfg.obsStopRecordingOnStop, obsClient.state.isConnected {
                let stopToken = UUID()
                state = .awaitingOBSStop(token: stopToken, takeID: nil)
                scheduleStopTimeout(token: stopToken)
                dispatchStopRecord(stopToken: stopToken, takeID: nil)
            } else {
                state = .idle
            }

        case .idle, .awaitingOBSStop, .awaitingOBSStopThenStart:
            if isPrompterActive() {
                clearPendingStaleStop()
                if case .awaitingOBSStopThenStart = state {
                    cancelTimer()
                    state = .syncedRecording(initiatedByDante: true, obsStartedAt: timestamp)
                    releasePrompter(timestamp, true, nil)
                } else {
                    cancelTimer()
                    state = .syncedRecording(initiatedByDante: false, obsStartedAt: timestamp)
                    anchorAndResumeActivePrompter(timestamp)
                }
            } else if cfg.obsAutoStartTeleprompter && canAutoStartPrompter() {
                clearPendingStaleStop()
                if launchPrompter(timestamp, true, false) {
                    state = .syncedRecording(initiatedByDante: false, obsStartedAt: timestamp)
                }
            }

        case .syncedRecording:
            break
        }
    }

    func handlePrompterDismissed(persistedTakeID: UUID?) {
        let cfg = settingsProvider()
        switch state {
        case .awaitingOBSStart(let token):
            cancelTimer()
            state = .cancellingOBSStart(token: token)
            scheduleCancelGraceTimer(token: token)

        case .awaitingOBSStopThenStart(let prevTakeID, let stopToken, _):
            cancelTimer()
            // Preserve the in-flight stop for the previous take so its outputFilename still attaches.
            state = .awaitingOBSStop(token: stopToken, takeID: prevTakeID)
            scheduleStopTimeout(token: stopToken)

        case .syncedRecording(let initiatedByDante, _):
            if initiatedByDante && cfg.obsStopRecordingOnStop && obsClient.state.isConnected && obsClient.isOBSRecording {
                let stopToken = UUID()
                state = .awaitingOBSStop(token: stopToken, takeID: persistedTakeID)
                scheduleStopTimeout(token: stopToken)
                dispatchStopRecord(stopToken: stopToken, takeID: persistedTakeID)
            } else {
                // Always clear syncedRecording so stale state never leaks into subsequent takes.
                state = .idle
            }

        case .idle, .cancellingOBSStart, .awaitingOBSStop:
            break
        }
    }

    func handleOBSRecordingStopped(outputFilename: String?) {
        let cfg = settingsProvider()
        switch state {
        case .awaitingOBSStop(_, let takeID):
            cancelTimer()
            if let outputFilename, let takeID {
                attachOBSOutputFilename(outputFilename, takeID)
            }
            state = .idle

        case .awaitingOBSStopThenStart(let prevTakeID, _, let startToken):
            cancelTimer()
            if let outputFilename, let prevTakeID {
                attachOBSOutputFilename(outputFilename, prevTakeID)
            }
            state = .awaitingOBSStart(token: startToken)
            scheduleStartTimeout(token: startToken, duration: startTimeout)
            dispatchStartRecord(token: startToken)

        case .awaitingOBSStart:
            break

        case .cancellingOBSStart:
            cancelTimer()
            state = .idle

        case .idle:
            // Consume a late OUTPUT_STOPPED left over from a previous take whose stop-then-start timed out,
            // so it attaches to Take 1 instead of dismissing active local Take 2 or stamping Take 2's file.
            if hasPendingStaleStop {
                let staleTakeID = pendingStaleStopTakeID
                clearPendingStaleStop()
                if let outputFilename, let staleTakeID {
                    attachOBSOutputFilename(outputFilename, staleTakeID)
                }
                return
            }
            if isPrompterActive() {
                if cfg.obsAutoStopTeleprompter {
                    dismissPrompter(outputFilename)
                } else if let outputFilename {
                    recordPendingOBSOutputFilename(outputFilename)
                }
            }

        case .syncedRecording:
            state = .idle
            if isPrompterActive() {
                if cfg.obsAutoStopTeleprompter {
                    dismissPrompter(outputFilename)
                } else if let outputFilename {
                    recordPendingOBSOutputFilename(outputFilename)
                }
            }
        }
    }

    func handleOBSConnectionStateChanged(_ connectionState: OBSConnectionState) {
        switch connectionState {
        case .disconnected, .error:
            handleOBSDisconnected()
        case .connecting, .connected:
            break
        }
    }

    func handleOBSDisconnected() {
        cancelTimer()
        clearPendingStaleStop()
        switch state {
        case .awaitingOBSStart, .awaitingOBSStopThenStart:
            state = .idle
            releasePrompter(nil, false, "OBS disconnected — running locally")
        case .syncedRecording, .cancellingOBSStart, .awaitingOBSStop, .idle:
            // Never dismiss an active prompter when OBS drops mid-take.
            state = .idle
        }
    }

    private func dispatchStartRecord(token: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let response = try await self.obsClient.startRecord()
                switch self.state {
                case .awaitingOBSStart(let activeToken) where activeToken == token:
                    if response.statusCode == OBSRequestResponse.statusOutputRunning {
                        self.cancelTimer()
                        self.state = .idle
                        self.releasePrompter(nil, false, "OBS is already recording — running unanchored")
                    }
                case .cancellingOBSStart(let activeToken) where activeToken == token:
                    if response.statusCode == OBSRequestResponse.statusOutputRunning {
                        self.cancelTimer()
                        self.state = .idle
                    }
                default:
                    break
                }
            } catch {
                switch self.state {
                case .awaitingOBSStart(let activeToken) where activeToken == token:
                    self.cancelTimer()
                    self.state = .idle
                    self.releasePrompter(nil, false, "OBS didn't start recording — running locally")
                case .cancellingOBSStart(let activeToken) where activeToken == token:
                    self.cancelTimer()
                    self.state = .idle
                default:
                    break
                }
            }
        }
    }

    private func dispatchStopRecord(stopToken: UUID, takeID: UUID?) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let response = try await self.obsClient.stopRecord()
                // Always attach filename even if op:5 OUTPUT_STOPPED arrived first.
                if let filename = response.outputFilename, let takeID {
                    self.attachOBSOutputFilename(filename, takeID)
                }
                if !self.obsClient.isOBSRecording {
                    switch self.state {
                    case .awaitingOBSStop(let activeToken, _) where activeToken == stopToken:
                        self.cancelTimer()
                        self.state = .idle
                    case .awaitingOBSStopThenStart(_, let activeStopToken, let startToken)
                        where activeStopToken == stopToken:
                        // Previous recording already stopped (e.g. 501 OutputNotRunning); start Take 2 immediately.
                        self.cancelTimer()
                        self.state = .awaitingOBSStart(token: startToken)
                        self.scheduleStartTimeout(token: startToken, duration: self.startTimeout)
                        self.dispatchStartRecord(token: startToken)
                    default:
                        break
                    }
                }
            } catch {
                switch self.state {
                case .awaitingOBSStop(let activeToken, let pendingTakeID) where activeToken == stopToken:
                    self.cancelTimer()
                    if self.obsClient.isOBSRecording {
                        self.hasPendingStaleStop = true
                        self.pendingStaleStopTakeID = pendingTakeID
                    }
                    self.state = .idle
                case .awaitingOBSStopThenStart(let prevTakeID, let activeStopToken, let startToken)
                    where activeStopToken == stopToken:
                    self.cancelTimer()
                    if !self.obsClient.isOBSRecording && self.obsClient.state.isConnected {
                        self.state = .awaitingOBSStart(token: startToken)
                        self.scheduleStartTimeout(token: startToken, duration: self.startTimeout)
                        self.dispatchStartRecord(token: startToken)
                    } else {
                        self.hasPendingStaleStop = true
                        self.pendingStaleStopTakeID = prevTakeID
                        self.state = .idle
                        self.releasePrompter(nil, false, "OBS busy — running locally")
                    }
                default:
                    break
                }
            }
        }
    }

    private func scheduleStartTimeout(token: UUID, duration: Duration) {
        cancelTimer()
        timerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.sleep(duration)
            } catch {
                return
            }
            guard case .awaitingOBSStart(let activeToken) = self.state,
                  activeToken == token else { return }
            self.state = .idle
            self.releasePrompter(nil, false, "OBS didn't start recording — running locally")
        }
    }

    private func scheduleStopThenStartTimeout(startToken: UUID, duration: Duration) {
        cancelTimer()
        timerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.sleep(duration)
            } catch {
                return
            }
            guard case .awaitingOBSStopThenStart(let prevTakeID, _, let activeStartToken) = self.state,
                  activeStartToken == startToken else { return }
            self.hasPendingStaleStop = true
            self.pendingStaleStopTakeID = prevTakeID
            self.state = .idle
            self.releasePrompter(nil, false, "OBS still saving previous take — running locally")
        }
    }

    private func scheduleCancelGraceTimer(token: UUID) {
        cancelTimer()
        timerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.sleep(self.cancelGraceDuration)
            } catch {
                return
            }
            guard case .cancellingOBSStart(let activeToken) = self.state,
                  activeToken == token else { return }
            self.state = .idle
        }
    }

    private func scheduleStopTimeout(token: UUID) {
        cancelTimer()
        timerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.sleep(self.stopTimeout)
            } catch {
                return
            }
            guard case .awaitingOBSStop(let activeToken, let pendingTakeID) = self.state,
                  activeToken == token else { return }
            if self.obsClient.isOBSRecording {
                self.hasPendingStaleStop = true
                self.pendingStaleStopTakeID = pendingTakeID
            }
            self.state = .idle
        }
    }

    private func clearPendingStaleStop() {
        hasPendingStaleStop = false
        pendingStaleStopTakeID = nil
    }

    private func cancelTimer() {
        timerTask?.cancel()
        timerTask = nil
    }
}
