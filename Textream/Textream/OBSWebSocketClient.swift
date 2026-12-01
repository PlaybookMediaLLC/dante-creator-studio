//
//  OBSWebSocketClient.swift
//  Dante for Creators
//
//  Zero-dependency OBS Studio WebSocket v5 client supporting bidirectional
//  recording sync (op: 5 RecordStateChanged/StreamStateChanged/Inputs events,
//  op: 6 StartRecord/StopRecord/GetRecordStatus/GetStreamStatus/GetInputList
//  requests, op: 7 RequestResponse correlation), fail-closed desktop-audio
//  input audit (`#101a`), and AudioRoutingCoordinator + SpeechResourceArbiter coordination.
//

import DanteSynthesisKit
import Darwin
import Foundation
import Observation

enum OBSWebSocketMessage: Equatable, Sendable {
    case string(String)
    case data(Data)
}

@MainActor
protocol OBSWebSocketTransport: AnyObject {
    var closeCodeRawValue: Int { get }
    func resume()
    func receive() async throws -> OBSWebSocketMessage
    func send(_ text: String) async throws
    func cancel(closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

@MainActor
private final class URLSessionOBSWebSocketTransport: OBSWebSocketTransport {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(url: URL) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = OBSWebSocketProtocol.maxIncomingFrameBytes
        self.session = session
        self.task = task
    }

    deinit {
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    var closeCodeRawValue: Int {
        task.closeCode.rawValue
    }

    func resume() {
        task.resume()
    }

    func receive() async throws -> OBSWebSocketMessage {
        let message = try await task.receive()
        switch message {
        case .string(let text):
            return .string(text)
        case .data(let data):
            return .data(data)
        @unknown default:
            return .data(Data())
        }
    }

    func send(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func cancel(closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        task.cancel(with: closeCode, reason: reason)
        session.invalidateAndCancel()
    }
}

enum OBSClientError: LocalizedError, Equatable, Sendable {
    case notConnected
    case tooManyPendingRequests
    case encodingFailed
    case disconnected
    case timeout(OBSRequestType)
    case requestFailed(requestType: String, code: Int, comment: String?)

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "OBS WebSocket is not connected."
        case .tooManyPendingRequests:
            return "Too many pending OBS requests."
        case .encodingFailed:
            return "Failed to encode OBS WebSocket request."
        case .disconnected:
            return "OBS WebSocket disconnected."
        case .timeout(let type):
            return "Timed out waiting for OBS \(type.rawValue)."
        case .requestFailed(let type, let code, let comment):
            if let comment, !comment.isEmpty {
                return "OBS \(type) failed (\(code)): \(comment)"
            }
            return "OBS \(type) failed with code \(code)."
        }
    }
}

@Observable
@MainActor
final class OBSWebSocketClient {
    static let maxPendingRequests = 16

    private struct PendingRequest: Sendable {
        let continuation: CheckedContinuation<OBSRequestResponse, Error>
        let timeoutTask: Task<Void, Never>
    }

    private(set) var state: OBSConnectionState = .disconnected {
        didSet {
            if state != oldValue {
                onConnectionStateChanged?(state)
            }
        }
    }
    private(set) var isOBSRecording: Bool = false
    private(set) var isOBSPaused: Bool = false
    private(set) var isOBSStreaming: Bool = false
    private(set) var recordingState: OBSRecordingState = .idle
    private(set) var trackedInputs: [OBSInputDescriptor] = []
    private(set) var isInputsAuditComplete: Bool = true
    private(set) var lastRecordingStartedAt: TimeInterval? = nil
    private(set) var lastRequestError: String? = nil

    /// True if OBS has any unmuted desktop/screen audio capture input OR if we are connected
    /// and the initial `GetInputList` audit has not yet returned (fail-closed `#101a`).
    var hasUnmutedDesktopAudioCapture: Bool {
        if state.isConnected && !isInputsAuditComplete {
            return true
        }
        return trackedInputs.contains(where: \.isUnmutedDesktopAudioCapture)
    }

    @ObservationIgnored var onRecordingStarting: (() -> Void)?
    @ObservationIgnored var onRecordingStarted: ((TimeInterval) -> Void)?
    @ObservationIgnored var onRecordingStopped: ((String?) -> Void)?
    @ObservationIgnored var onConnectionStateChanged: ((OBSConnectionState) -> Void)?

    @ObservationIgnored private let transportFactory: @MainActor (URL) -> any OBSWebSocketTransport
    @ObservationIgnored private let clock: () -> TimeInterval
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let defaultStartTimeout: Duration
    @ObservationIgnored private let defaultStopTimeout: Duration

    @ObservationIgnored private var activeTransport: (any OBSWebSocketTransport)?
    @ObservationIgnored private nonisolated(unsafe) var receiveLoopTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var recordStatusTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var pendingRequests: [String: PendingRequest] = [:]
    @ObservationIgnored private var activeHost: String = "127.0.0.1"
    @ObservationIgnored private var activePassword: String = ""
    @ObservationIgnored private var didReceiveHello: Bool = false
    @ObservationIgnored private var recordStateRevision: UInt64 = 0
    @ObservationIgnored private var wasConnectedBeforeDrop: Bool = false
    @ObservationIgnored private var pendingMuteRequestMap: [String: String] = [:]
    @ObservationIgnored private nonisolated(unsafe) var obsRecordingLease: SpeechResourceLease?
    @ObservationIgnored private var hasNotifiedRecordingStarted: Bool = false

    nonisolated init() {
        self.transportFactory = { url in URLSessionOBSWebSocketTransport(url: url) }
        self.clock = { ProcessInfo.processInfo.systemUptime }
        self.sleep = { duration in try await Task.sleep(for: duration) }
        self.defaultStartTimeout = .seconds(3)
        self.defaultStopTimeout = .seconds(12)
    }

    init(
        transportFactory: @escaping @MainActor (URL) -> any OBSWebSocketTransport,
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { duration in try await Task.sleep(for: duration) },
        defaultStartTimeout: Duration = .seconds(3),
        defaultStopTimeout: Duration = .seconds(12)
    ) {
        self.transportFactory = transportFactory
        self.clock = clock
        self.sleep = sleep
        self.defaultStartTimeout = defaultStartTimeout
        self.defaultStopTimeout = defaultStopTimeout
    }

    deinit {
        receiveLoopTask?.cancel()
        recordStatusTask?.cancel()
        for (_, pending) in pendingRequests {
            pending.timeoutTask.cancel()
            pending.continuation.resume(throwing: OBSClientError.disconnected)
        }
        if let lease = obsRecordingLease {
            SpeechResourceArbiter.shared.releaseLease(lease)
        }
    }

    /// Safely constructs a `ws://` OBS URL using `URLComponents`, stripping outer IPv6 brackets
    /// and rejecting authority/query/fragment injection, control characters, or malformed `host:port` values.
    static func makeWebSocketURL(host: String, port: UInt16) -> URL? {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? "127.0.0.1" : trimmed
        guard port > 0 else { return nil }
        guard !resolved.contains("://"),
              !resolved.contains("/"),
              !resolved.contains("\\"),
              !resolved.contains("@"),
              !resolved.contains("?"),
              !resolved.contains("#"),
              !resolved.contains("%"),
              !resolved.contains(where: { $0.isWhitespace }),
              resolved.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F && !(0x80...0x9F).contains($0.value) }) else {
            return nil
        }

        let unbracketed: String
        let isIPv6: Bool
        if resolved.hasPrefix("[") && resolved.hasSuffix("]") {
            unbracketed = String(resolved.dropFirst().dropLast())
            let colonCount = unbracketed.filter { $0 == ":" }.count
            guard !unbracketed.isEmpty, colonCount >= 2 else { return nil }
            isIPv6 = true
        } else {
            guard !resolved.contains("["), !resolved.contains("]") else { return nil }
            let colonCount = resolved.filter { $0 == ":" }.count
            // Single colon (e.g. "127.0.0.1:4455") is an embedded port, not an IPv6 literal.
            guard colonCount == 0 || colonCount >= 2 else { return nil }
            unbracketed = resolved
            isIPv6 = colonCount >= 2
        }

        if isIPv6 {
            var addr = in6_addr()
            guard inet_pton(AF_INET6, unbracketed, &addr) == 1 else {
                return nil
            }
            return URL(string: "ws://[\(unbracketed)]:\(port)")
        }

        var components = URLComponents()
        components.scheme = "ws"
        components.host = unbracketed
        components.port = Int(port)
        return components.url
    }

    func connect(host: String, port: UInt16, password: String) {
        disconnect()

        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = trimmedHost.isEmpty ? "127.0.0.1" : trimmedHost
        guard let url = Self.makeWebSocketURL(host: resolvedHost, port: port) else {
            state = .error("Invalid OBS URL")
            return
        }

        activeHost = resolvedHost
        activePassword = password
        didReceiveHello = false
        lastRequestError = nil
        wasConnectedBeforeDrop = false
        isInputsAuditComplete = false
        state = .connecting

        let transport = transportFactory(url)
        activeTransport = transport
        transport.resume()

        receiveLoopTask = Task { @MainActor [weak self] in
            await self?.runReceiveLoop(transport: transport)
        }
    }

    func disconnect() {
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        recordStatusTask?.cancel()
        recordStatusTask = nil
        let transport = activeTransport
        activeTransport = nil
        transport?.cancel(closeCode: .normalClosure, reason: nil)
        activePassword = ""
        didReceiveHello = false
        wasConnectedBeforeDrop = false
        isOBSRecording = false
        isOBSPaused = false
        isOBSStreaming = false
        hasNotifiedRecordingStarted = false
        isInputsAuditComplete = true
        trackedInputs = []
        pendingMuteRequestMap = [:]
        recordingState = .idle
        lastRecordingStartedAt = nil
        lastRequestError = nil
        releaseRecordingLeaseIfHeld()
        drainPendingRequests(with: OBSClientError.disconnected)
        state = .disconnected
        syncAudioRoutingSafetyState()
    }

    func sendRequest(
        _ requestType: OBSRequestType,
        requestData: [String: Any]? = nil,
        timeout: Duration? = nil
    ) async throws -> OBSRequestResponse {
        try Task.checkCancellation()
        guard state.isConnected, let transport = activeTransport else {
            throw OBSClientError.notConnected
        }
        guard pendingRequests.count < Self.maxPendingRequests else {
            throw OBSClientError.tooManyPendingRequests
        }
        let requestId = UUID().uuidString
        guard let payloadData = OBSWebSocketProtocol.makeRequestPayload(
            requestType: requestType,
            requestId: requestId,
            requestData: requestData
        ), let text = String(data: payloadData, encoding: .utf8) else {
            throw OBSClientError.encodingFailed
        }

        let effectiveTimeout = timeout ?? defaultStartTimeout

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timeoutTask = Task { @MainActor [weak self] in
                    do {
                        try await self?.sleep(effectiveTimeout)
                    } catch {
                        return
                    }
                    self?.failPendingRequest(id: requestId, error: OBSClientError.timeout(requestType))
                }
                // Register continuation BEFORE sending so fast loopback/mock op:7 replies never race.
                pendingRequests[requestId] = PendingRequest(
                    continuation: continuation,
                    timeoutTask: timeoutTask
                )
                Task { @MainActor [weak self] in
                    do {
                        try await transport.send(text)
                    } catch {
                        self?.failPendingRequest(id: requestId, error: OBSClientError.disconnected)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.failPendingRequest(id: requestId, error: CancellationError())
            }
        }
    }

    @discardableResult
    func startRecord(timeout: Duration? = nil) async throws -> OBSRequestResponse {
        lastRequestError = nil
        do {
            let response = try await sendRequest(.startRecord, timeout: timeout ?? defaultStartTimeout)
            if response.result {
                return response
            }
            if response.statusCode == OBSRequestResponse.statusOutputRunning {
                isOBSRecording = true
                updateCompositeRecordingState()
                return response
            }
            let err = OBSClientError.requestFailed(
                requestType: response.requestType,
                code: response.statusCode,
                comment: response.comment
            )
            lastRequestError = err.localizedDescription
            throw err
        } catch {
            if !(error is CancellationError) {
                lastRequestError = error.localizedDescription
            }
            throw error
        }
    }

    @discardableResult
    func stopRecord(timeout: Duration? = nil) async throws -> OBSRequestResponse {
        lastRequestError = nil
        do {
            let response = try await sendRequest(.stopRecord, timeout: timeout ?? defaultStopTimeout)
            if response.result {
                return response
            }
            if response.statusCode == OBSRequestResponse.statusOutputNotRunning {
                isOBSRecording = false
                isOBSPaused = false
                updateCompositeRecordingState()
                return response
            }
            let err = OBSClientError.requestFailed(
                requestType: response.requestType,
                code: response.statusCode,
                comment: response.comment
            )
            lastRequestError = err.localizedDescription
            throw err
        } catch {
            if !(error is CancellationError) {
                lastRequestError = error.localizedDescription
            }
            throw error
        }
    }

    private func fetchRecordStatus(for transport: any OBSWebSocketTransport) async {
        let revisionBefore = recordStateRevision
        if let response = try? await sendRequest(.getRecordStatus, timeout: defaultStartTimeout),
           response.result,
           activeTransport === transport,
           recordStateRevision == revisionBefore {
            if let active = response.outputActive {
                isOBSRecording = active
            }
            if let paused = response.outputPaused {
                isOBSPaused = paused
            }
            updateCompositeRecordingState()
        }
        guard activeTransport === transport, state.isConnected else { return }
        for payload in [
            OBSWebSocketProtocol.makeGetStreamStatusPayload(),
            OBSWebSocketProtocol.makeGetInputListPayload(),
        ] {
            if let payload, let text = String(data: payload, encoding: .utf8) {
                try? await transport.send(text)
            }
        }
    }

    private func runReceiveLoop(transport: any OBSWebSocketTransport) async {
        while !Task.isCancelled {
            do {
                let message = try await transport.receive()
                let data: Data
                switch message {
                case .string(let text):
                    data = Data(text.utf8)
                case .data(let raw):
                    data = raw
                }
                try await handleMessage(data, on: transport)
            } catch {
                if !Task.isCancelled && activeTransport === transport {
                    let closeCode = transport.closeCodeRawValue
                    recordStatusTask?.cancel()
                    recordStatusTask = nil
                    activeTransport = nil
                    transport.cancel(closeCode: .goingAway, reason: nil)
                    activePassword = ""
                    didReceiveHello = false
                    isOBSRecording = false
                    isOBSPaused = false
                    isOBSStreaming = false
                    hasNotifiedRecordingStarted = false
                    isInputsAuditComplete = false
                    lastRecordingStartedAt = nil
                    drainPendingRequests(with: OBSClientError.disconnected)
                    state = .error(Self.errorMessage(forCloseCode: closeCode))
                    // Fail-closed (#101a): unexpected disconnect transitions to unknownDisconnected
                    recordingState = wasConnectedBeforeDrop ? .unknownDisconnected : .idle
                    releaseRecordingLeaseIfHeld()
                    syncAudioRoutingSafetyState()
                }
                break
            }
        }
    }

    private func handleMessage(_ data: Data, on transport: any OBSWebSocketTransport) async throws {
        guard activeTransport === transport else { return }
        guard let op = OBSWebSocketProtocol.parseOpcode(from: data) else { return }

        switch op {
        case 0: // Hello (accepted once while connecting)
            guard state == .connecting, !didReceiveHello,
                  let hello = OBSWebSocketProtocol.parseHello(from: data) else { return }
            didReceiveHello = true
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
            // Clear password from heap memory immediately after computing Identify auth.
            activePassword = ""
            if let identifyData = OBSWebSocketProtocol.makeIdentifyPayload(
                rpcVersion: OBSWebSocketProtocol.supportedRPCVersion,
                authentication: authString,
                eventSubscriptions: OBSWebSocketProtocol.outputsAndInputsEventSubscription
            ), let text = String(data: identifyData, encoding: .utf8) {
                try await transport.send(text)
            }

        case 2: // Identified (strictly requires prior op:0 Hello + supported RPC version)
            guard state == .connecting,
                  didReceiveHello,
                  OBSWebSocketProtocol.parseIdentified(from: data) == OBSWebSocketProtocol.supportedRPCVersion else {
                return
            }
            activePassword = ""
            lastRequestError = nil
            wasConnectedBeforeDrop = true
            isInputsAuditComplete = false
            state = .connected(activeHost)
            updateCompositeRecordingState()
            // Never await fetchRecordStatus inline inside runReceiveLoop (would deadlock op:7 read).
            recordStatusTask?.cancel()
            recordStatusTask = Task { @MainActor [weak self] in
                await self?.fetchRecordStatus(for: transport)
            }

        case 5: // Event (ignored prior to op:2 Identified)
            guard state.isConnected else { return }
            if let event = OBSWebSocketProtocol.parseRecordStateEventDetails(from: data) {
                recordStateRevision &+= 1
                applyRecordStateEvent(event.outputState, outputFilename: event.outputFilename)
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
                    await queryInputMute(inputName: created.inputName, on: transport)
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

        case 7: // RequestResponse (ignored prior to op:2 Identified)
            guard state.isConnected else { return }
            if let response = OBSWebSocketProtocol.parseRequestResponse(from: data),
               pendingRequests[response.requestId] != nil {
                resolvePendingRequest(id: response.requestId, response: response)
            } else if let streamActive = OBSWebSocketProtocol.parseGetStreamStatusResponse(from: data) {
                isOBSStreaming = streamActive
                updateCompositeRecordingState()
            } else if let inputs = OBSWebSocketProtocol.parseGetInputListResponse(from: data) {
                trackedInputs = inputs
                isInputsAuditComplete = true
                syncAudioRoutingSafetyState()
                for input in inputs where OBSInputDescriptor.desktopAudioCaptureKinds.contains(input.inputKind.lowercased()) {
                    await queryInputMute(inputName: input.inputName, on: transport)
                }
            } else if let muteResp = OBSWebSocketProtocol.parseGetInputMuteResponse(from: data),
                      let inputName = pendingMuteRequestMap.removeValue(forKey: muteResp.requestId) {
                applyInputMuteUpdate(name: inputName, isMuted: muteResp.isMuted)
            } else if let recActive = OBSWebSocketProtocol.parseGetRecordStatusResponse(from: data) {
                isOBSRecording = recActive
                updateCompositeRecordingState()
            }

        default:
            break
        }
    }

    private func queryInputMute(inputName: String, on transport: any OBSWebSocketTransport) async {
        let reqID = "dante-mute-\(UUID().uuidString)"
        pendingMuteRequestMap[reqID] = inputName
        if let payload = OBSWebSocketProtocol.makeGetInputMutePayload(inputName: inputName, requestId: reqID),
           let text = String(data: payload, encoding: .utf8) {
            try? await transport.send(text)
        }
    }

    func applyRecordStateEvent(_ recordState: OBSRecordOutputState, outputFilename: String? = nil) {
        switch recordState {
        case .starting:
            // Acquire recording resource lease early before output buffers spin up
            isOBSRecording = true
            updateCompositeRecordingState()
            onRecordingStarting?()
        case .started:
            let timestamp = clock()
            isOBSRecording = true
            isOBSPaused = false
            lastRecordingStartedAt = timestamp
            updateCompositeRecordingState()
            if !hasNotifiedRecordingStarted {
                hasNotifiedRecordingStarted = true
                onRecordingStarted?(timestamp)
            }
        case .resumed:
            isOBSRecording = true
            isOBSPaused = false
            updateCompositeRecordingState()
        case .stopped:
            isOBSRecording = false
            isOBSPaused = false
            hasNotifiedRecordingStarted = false
            updateCompositeRecordingState()
            onRecordingStopped?(outputFilename)
        case .paused:
            isOBSPaused = true
        case .stopping:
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

    private func resolvePendingRequest(id: String, response: OBSRequestResponse) {
        guard let pending = pendingRequests.removeValue(forKey: id) else { return }
        pending.timeoutTask.cancel()
        pending.continuation.resume(returning: response)
    }

    private func failPendingRequest(id: String, error: Error) {
        guard let pending = pendingRequests.removeValue(forKey: id) else { return }
        pending.timeoutTask.cancel()
        pending.continuation.resume(throwing: error)
    }

    private func drainPendingRequests(with error: Error) {
        let all = pendingRequests
        pendingRequests.removeAll()
        for (_, pending) in all {
            pending.timeoutTask.cancel()
            pending.continuation.resume(throwing: error)
        }
    }

    private static func errorMessage(forCloseCode rawCode: Int) -> String {
        switch OBSWebSocketCloseCode(rawValue: rawCode) {
        case .authenticationFailed:
            return "Authentication failed"
        case .unsupportedRpcVersion:
            return "Unsupported OBS WebSocket version"
        case .sessionInvalidated:
            return "OBS session invalidated"
        default:
            return "Connection closed"
        }
    }
}
