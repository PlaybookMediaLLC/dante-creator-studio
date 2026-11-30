//
//  OBSWebSocketClient.swift
//  Dante for Creators
//
//  Zero-dependency OBS Studio WebSocket v5 client using URLSessionWebSocketTask.
//  Subscribes to Outputs | Inputs events (`#101a`) to auto-start/stop the teleprompter,
//  maintain a 3-state `OBSRecordingState`, detect unmuted macOS desktop audio capture
//  inputs (`GetInputList`), and coordinate `AudioRoutingCoordinator` + `SpeechResourceArbiter`.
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

    var hasUnmutedDesktopAudioCapture: Bool {
        trackedInputs.contains(where: \.isUnmutedDesktopAudioCapture)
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

    nonisolated init() {}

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
            state = .connected(activeHost)
            updateCompositeRecordingState()
            if let getInputs = OBSWebSocketProtocol.makeGetInputListPayload(),
               let text = String(data: getInputs, encoding: .utf8) {
                try? await task.send(.string(text))
            }

        case 5: // Event
            if let recordState = OBSWebSocketProtocol.parseRecordStateEvent(from: data) {
                switch recordState {
                case .started:
                    isOBSRecording = true
                    updateCompositeRecordingState()
                    onRecordingStarted?()
                case .stopped:
                    isOBSRecording = false
                    updateCompositeRecordingState()
                    onRecordingStopped?()
                case .starting, .stopping, .paused, .resumed:
                    break
                }
            } else if let streamActive = OBSWebSocketProtocol.parseStreamStateEvent(from: data) {
                isOBSStreaming = streamActive
                updateCompositeRecordingState()
            } else if let muteEvent = OBSWebSocketProtocol.parseInputMuteStateChangedEvent(from: data) {
                applyInputMuteUpdate(name: muteEvent.inputName, isMuted: muteEvent.isMuted)
            }

        case 7: // RequestResponse
            if let inputs = OBSWebSocketProtocol.parseGetInputListResponse(from: data) {
                trackedInputs = inputs
                syncAudioRoutingSafetyState()
                // Query explicit mute state for any desktop audio capture input
                for input in inputs where OBSInputDescriptor.desktopAudioCaptureKinds.contains(input.inputKind.lowercased()) {
                    let reqID = "dante-mute-\(UUID().uuidString)"
                    pendingMuteRequestMap[reqID] = input.inputName
                    if let payload = OBSWebSocketProtocol.makeGetInputMutePayload(inputName: input.inputName, requestId: reqID),
                       let text = String(data: payload, encoding: .utf8) {
                        try? await task.send(.string(text))
                    }
                }
            } else if let muteResp = OBSWebSocketProtocol.parseGetInputMuteResponse(from: data),
                      let inputName = pendingMuteRequestMap.removeValue(forKey: muteResp.requestId) {
                applyInputMuteUpdate(name: inputName, isMuted: muteResp.isMuted)
            }

        default:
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
