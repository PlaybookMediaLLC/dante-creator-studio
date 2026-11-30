//
//  OBSWebSocketClient.swift
//  Dante for Creators
//
//  Zero-dependency OBS Studio WebSocket v5 client using URLSessionWebSocketTask.
//  Subscribes to Outputs | Inputs events (`#101a`), queries initial GetRecordStatus,
//  GetStreamStatus, and GetInputList on connect, tracks InputCreated/InputRemoved/
//  InputNameChanged/InputMuteStateChanged dynamically, fails closed until initial
//  input audit completes, and coordinates AudioRoutingCoordinator + SpeechResourceArbiter.
//

import DanteSynthesisKit
import Foundation
import Observation

@Observable
@MainActor
final class OBSWebSocketClient {
    private(set) var state: OBSConnectionState = .disconnected
    private(set) var isOBSRecording: Bool = false
    private(set) var isOBSStreaming: Bool = false
    private(set) var recordingState: OBSRecordingState = .idle
    private(set) var trackedInputs: [OBSInputDescriptor] = []
    private(set) var isInputsAuditComplete: Bool = true

    /// True if OBS has any unmuted desktop/screen audio capture input OR if we are connected
    /// and the initial `GetInputList` audit has not yet returned (fail-closed `#101a`).
    var hasUnmutedDesktopAudioCapture: Bool {
        if state.isConnected && !isInputsAuditComplete {
            return true
        }
        return trackedInputs.contains(where: \.isUnmutedDesktopAudioCapture)
    }

    var onRecordingStarted: (() -> Void)?
    var onRecordingStopped: (() -> Void)?

    @ObservationIgnored private var webSocketTask: URLSessionWebSocketTask?
    @ObservationIgnored private var receiveLoopTask: Task<Void, Never>?
    @ObservationIgnored private var activeHost: String = "127.0.0.1"
    @ObservationIgnored private var activePassword: String = ""
    @ObservationIgnored private var wasConnectedBeforeDrop: Bool = false
    @ObservationIgnored private var pendingMuteRequestMap: [String: String] = [:]
    @ObservationIgnored private var obsRecordingLease: SpeechResourceLease?
    @ObservationIgnored private var hasNotifiedRecordingStarted: Bool = false

    nonisolated init() {}

    deinit {
        if let lease = obsRecordingLease {
            SpeechResourceArbiter.shared.releaseLease(lease)
        }
    }

    func connect(host: String, port: UInt16, password: String) {
        disconnect()

        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = trimmedHost.isEmpty ? "127.0.0.1" : trimmedHost
        guard let url = URL(string: "ws://\(resolvedHost):\(port)") else {
            state = .error("Invalid OBS URL")
            return
        }

        activeHost = resolvedHost
        activePassword = password
        wasConnectedBeforeDrop = false
        isInputsAuditComplete = false
        state = .connecting

        let task = URLSession.shared.webSocketTask(with: url)
        webSocketTask = task
        task.resume()

        receiveLoopTask = Task { @MainActor [weak self] in
            await self?.runReceiveLoop(task: task)
        }
    }

    func disconnect() {
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        wasConnectedBeforeDrop = false
        isOBSRecording = false
        isOBSStreaming = false
        hasNotifiedRecordingStarted = false
        isInputsAuditComplete = true
        trackedInputs = []
        pendingMuteRequestMap = [:]
        recordingState = .idle
        releaseRecordingLeaseIfHeld()
        state = .disconnected
        syncAudioRoutingSafetyState()
    }

    private func runReceiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                let data: Data
                switch message {
                case .string(let text):
                    data = Data(text.utf8)
                case .data(let raw):
                    data = raw
                @unknown default:
                    continue
                }
                await handleMessage(data, on: task)
            } catch {
                if !Task.isCancelled && webSocketTask === task {
                    isOBSRecording = false
                    isOBSStreaming = false
                    hasNotifiedRecordingStarted = false
                    isInputsAuditComplete = false
                    state = .error("Connection closed")
                    webSocketTask = nil
                    // Fail-closed (#101a): unexpected disconnect transitions to unknownDisconnected
                    recordingState = wasConnectedBeforeDrop ? .unknownDisconnected : .idle
                    releaseRecordingLeaseIfHeld()
                    syncAudioRoutingSafetyState()
                }
                break
            }
        }
    }

    private func handleMessage(_ data: Data, on task: URLSessionWebSocketTask) async {
        guard let op = OBSWebSocketProtocol.parseOpcode(from: data) else { return }

        switch op {
        case 0: // Hello
            guard let hello = OBSWebSocketProtocol.parseHello(from: data) else { return }
            let authString: String?
            if let challenge = hello.challenge, let salt = hello.salt {
                authString = OBSWebSocketProtocol.computeAuthenticationString(
                    password: activePassword,
                    salt: salt,
                    challenge: challenge
                )
            } else {
                authString = nil
            }
            if let identifyData = OBSWebSocketProtocol.makeIdentifyPayload(
                rpcVersion: hello.rpcVersion,
                authentication: authString,
                eventSubscriptions: OBSWebSocketProtocol.outputsAndInputsEventSubscription
            ), let text = String(data: identifyData, encoding: .utf8) {
                try? await task.send(.string(text))
            }

        case 2: // Identified
            wasConnectedBeforeDrop = true
            isInputsAuditComplete = false
            state = .connected(activeHost)
            updateCompositeRecordingState()
            for payload in [
                OBSWebSocketProtocol.makeGetRecordStatusPayload(),
                OBSWebSocketProtocol.makeGetStreamStatusPayload(),
                OBSWebSocketProtocol.makeGetInputListPayload(),
            ] {
                if let payload, let text = String(data: payload, encoding: .utf8) {
                    try? await task.send(.string(text))
                }
            }

        case 5: // Event
            if let recordState = OBSWebSocketProtocol.parseRecordStateEvent(from: data) {
                applyRecordStateEvent(recordState)
            } else if let streamActive = OBSWebSocketProtocol.parseStreamStateEvent(from: data) {
                isOBSStreaming = streamActive
                updateCompositeRecordingState()
            } else if let muteEvent = OBSWebSocketProtocol.parseInputMuteStateChangedEvent(from: data) {
                applyInputMuteUpdate(name: muteEvent.inputName, isMuted: muteEvent.isMuted)
            } else if let created = OBSWebSocketProtocol.parseInputCreatedEvent(from: data) {
                trackedInputs.removeAll { $0.inputName == created.inputName }
                trackedInputs.append(created)
                syncAudioRoutingSafetyState()
                if OBSInputDescriptor.desktopAudioCaptureKinds.contains(created.inputKind.lowercased()) {
                    await queryInputMute(inputName: created.inputName, on: task)
                }
            } else if let removedName = OBSWebSocketProtocol.parseInputRemovedEvent(from: data) {
                trackedInputs.removeAll { $0.inputName == removedName }
                syncAudioRoutingSafetyState()
            } else if let renamed = OBSWebSocketProtocol.parseInputNameChangedEvent(from: data) {
                if let idx = trackedInputs.firstIndex(where: { $0.inputName == renamed.oldName }) {
                    let old = trackedInputs[idx]
                    trackedInputs[idx] = OBSInputDescriptor(
                        inputName: renamed.newName,
                        inputKind: old.inputKind,
                        isMuted: old.isMuted
                    )
                    syncAudioRoutingSafetyState()
                }
            }

        case 7: // RequestResponse
            if let recActive = OBSWebSocketProtocol.parseGetRecordStatusResponse(from: data) {
                isOBSRecording = recActive
                updateCompositeRecordingState()
            } else if let streamActive = OBSWebSocketProtocol.parseGetStreamStatusResponse(from: data) {
                isOBSStreaming = streamActive
                updateCompositeRecordingState()
            } else if let inputs = OBSWebSocketProtocol.parseGetInputListResponse(from: data) {
                trackedInputs = inputs
                isInputsAuditComplete = true
                syncAudioRoutingSafetyState()
                for input in inputs where OBSInputDescriptor.desktopAudioCaptureKinds.contains(input.inputKind.lowercased()) {
                    await queryInputMute(inputName: input.inputName, on: task)
                }
            } else if let muteResp = OBSWebSocketProtocol.parseGetInputMuteResponse(from: data),
                      let inputName = pendingMuteRequestMap.removeValue(forKey: muteResp.requestId) {
                applyInputMuteUpdate(name: inputName, isMuted: muteResp.isMuted)
            }

        default:
            break
        }
    }

    private func queryInputMute(inputName: String, on task: URLSessionWebSocketTask) async {
        let reqID = "dante-mute-\(UUID().uuidString)"
        pendingMuteRequestMap[reqID] = inputName
        if let payload = OBSWebSocketProtocol.makeGetInputMutePayload(inputName: inputName, requestId: reqID),
           let text = String(data: payload, encoding: .utf8) {
            try? await task.send(.string(text))
        }
    }

    func applyRecordStateEvent(_ recordState: OBSRecordOutputState) {
        switch recordState {
        case .starting:
            // Acquire recording resource lease early before output buffers spin up
            isOBSRecording = true
            updateCompositeRecordingState()
        case .started:
            isOBSRecording = true
            updateCompositeRecordingState()
            if !hasNotifiedRecordingStarted {
                hasNotifiedRecordingStarted = true
                onRecordingStarted?()
            }
        case .resumed:
            isOBSRecording = true
            updateCompositeRecordingState()
        case .stopped:
            isOBSRecording = false
            hasNotifiedRecordingStarted = false
            updateCompositeRecordingState()
            onRecordingStopped?()
        case .stopping, .paused:
            break
        }
    }

    private func applyInputMuteUpdate(name: String, isMuted: Bool) {
        if let idx = trackedInputs.firstIndex(where: { $0.inputName == name }) {
            let existing = trackedInputs[idx]
            trackedInputs[idx] = OBSInputDescriptor(
                inputName: existing.inputName,
                inputKind: existing.inputKind,
                isMuted: isMuted
            )
            syncAudioRoutingSafetyState()
        }
    }

    private func updateCompositeRecordingState() {
        if isOBSRecording || isOBSStreaming {
            recordingState = .active(recording: isOBSRecording, streaming: isOBSStreaming)
            if obsRecordingLease == nil {
                obsRecordingLease = SpeechResourceArbiter.shared.acquireLease(
                    priority: .recording,
                    label: "obs-live-output"
                )
            }
        } else {
            recordingState = .idle
            releaseRecordingLeaseIfHeld()
        }
        syncAudioRoutingSafetyState()
    }

    private func releaseRecordingLeaseIfHeld() {
        if let lease = obsRecordingLease {
            obsRecordingLease = nil
            SpeechResourceArbiter.shared.releaseLease(lease)
        }
    }

    private func syncAudioRoutingSafetyState() {
        AudioRoutingCoordinator.shared.updateOBSState(
            recordingState: recordingState,
            hasUnmutedDesktopAudioCapture: hasUnmutedDesktopAudioCapture
        )
    }
}
