//
//  RemoteDirectorRelayClient.swift
//  Dante for Creators (macOS)
//
//  Outbound WSS bridge connecting Dante's local Director callbacks to the Go
//  `DirectorHub` (`wss://creators.usedante.app/api/v1/director/rooms/:roomId/ws`
//  or `wss://api.usedante.app/v1/director/rooms/:roomId/ws`).
//
//  Security invariants (INV-01, INV-05, INV-17):
//  - Strictly pinned to `wss://creators.usedante.app` and `wss://api.usedante.app`
//    (port 443 / default only; no arbitrary hosts, no RFC1918/link-local/IPv6 loopback SSRF,
//    no userinfo credentials, no 3xx HTTP redirects).
//  - Outbound `hostState` frames are scanned by `CloudSyncSecretFirewall` (INV-17)
//    and strictly capped at `<= 64 KiB` (`DirectorServer.maxWebSocketFrameBytes`).
//  - Strict relay command allowlist: never accepts `.syncScripts`, `.setText`, `.startScript`, or `.stop`.
//  - Defense-in-depth re-sanitization of `.speakProducerCue` via `StudioProducerCueSanitizer`.
//

import Foundation
import os

enum RemoteDirectorRelayState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(roomID: String)
    case failed(String)
}

/// Outbound Go `director.Command` payload for host telemetry (`type: "hostState"`).
nonisolated struct RemoteDirectorHostStateCommand: Codable, Equatable, Sendable {
    let type: String
    let scriptId: String?
    let scriptTitle: String?
    let text: String?
    let readCharCount: Int?
    let isPlaying: Bool?
    let isListening: Bool?
    let speed: Double?

    nonisolated init(
        scriptId: String? = nil,
        scriptTitle: String? = nil,
        text: String? = nil,
        readCharCount: Int? = nil,
        isPlaying: Bool? = nil,
        isListening: Bool? = nil,
        speed: Double? = nil
    ) {
        self.type = "hostState"
        self.scriptId = scriptId
        self.scriptTitle = scriptTitle
        self.text = text
        self.readCharCount = readCharCount
        self.isPlaying = isPlaying
        self.isListening = isListening
        self.speed = speed
    }
}

/// Wire DTOs matching Go `backend/internal/director/hub.go` `WireMessage` 1:1.
nonisolated struct RemoteDirectorWireStagedEdit: Codable, Equatable, Sendable {
    let id: String?
    let proposedText: String
    let authorLabel: String?
    let stagedAt: String?
    let requestedReadCharCount: Int?
}

nonisolated struct RemoteDirectorWireAppliedEdit: Codable, Equatable, Sendable {
    let edit: RemoteDirectorWireStagedEdit
    let committedText: String
    let anchoredReadCharCount: Int
}

nonisolated struct RemoteDirectorWireMarker: Codable, Equatable, Sendable {
    let id: String?
    let label: String
    let readCharCount: Int?
    let authorId: String?
    let createdAt: String?
}

nonisolated struct RemoteDirectorWireCommand: Codable, Equatable, Sendable {
    let type: String
    let scriptId: String?
    let scriptTitle: String?
    let text: String?
    let readCharCount: Int?
    let requestedReadCharCount: Int?
    let isPlaying: Bool?
    let isListening: Bool?
    let speed: Double?
    let delta: Double?
    let label: String?
    let authorLabel: String?
    let isSafeBoundary: Bool?
    let force: Bool?
    let requestId: String?
}

nonisolated struct RemoteDirectorRoomState: Codable, Equatable, Sendable {
    let roomId: String
    let scriptId: String?
    let scriptTitle: String?
    let scriptText: String?
    let readCharCount: Int?
    let isPlaying: Bool?
    let isListening: Bool?
    let speed: Double?
    let pendingStagedEdit: RemoteDirectorWireStagedEdit?
    let appliedEditCount: Int?
    let discardedEditCount: Int?
    let markers: [RemoteDirectorWireMarker]?
    let updatedAt: String?
}

nonisolated struct RemoteDirectorWireMessage: Codable, Equatable, Sendable {
    let type: String
    let roomId: String?
    let senderRole: String?
    let senderId: String?
    let state: RemoteDirectorRoomState?
    let stagedEdit: RemoteDirectorWireStagedEdit?
    let appliedEdit: RemoteDirectorWireAppliedEdit?
    let marker: RemoteDirectorWireMarker?
    let cue: String?
    let command: RemoteDirectorWireCommand?
    let newPin: String?
    let error: String?
    let message: String?
    let requestId: String?
    let timestamp: String?
}

@MainActor
final class RemoteDirectorRelayClient {
    static let defaultRelayOrigin = "wss://creators.usedante.app"
    static let creatorsEdgeOriginHeader = "https://creators.usedante.app"
    static let allowedProductionHosts: Set<String> = [
        "creators.usedante.app",
        "api.usedante.app"
    ]

    private static let wireEnvelopeTypes: Set<String> = [
        "staged_edit",
        "staged_edit_applied",
        "staged_edit_discarded",
        "producer_cue",
        "marker",
        "command",
        "state",
        "pin_rotated",
        "error"
    ]

    private static let permittedRelayActions: Set<StudioRemoteAction> = [
        .stageTextUpdate,
        .applyStagedEdit,
        .discardStagedEdit,
        .speakProducerCue,
        .dropMarker,
        .pause,
        .resume,
        .rewindSentence,
        .nextPage,
        .previousPage,
        .adjustSpeed
    ]

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? DanteAppLinks.bundleIdentifier,
        category: "RemoteDirectorRelay"
    )
    private let encoder = StudioRemoteCodec.makeEncoder()
    private let decoder = StudioRemoteCodec.makeDecoder()
    private let noRedirectDelegate = NoRedirectURLSessionDelegate()

    private var webSocketTask: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var urlSession: URLSession?
    private(set) var state: RemoteDirectorRelayState = .disconnected
    private(set) var stagedEditBuffer = StagedScriptEditBuffer()

    var onStateChanged: ((RemoteDirectorRelayState) -> Void)?
    var onCommandReceived: ((StudioRemoteCommand) -> Void)?
    var onStagedEditQueued: ((StagedScriptEdit) -> Void)?
    var onStagedEditApplied: ((AppliedStagedEditResult) -> Void)?
    var onStagedEditDiscarded: (() -> Void)?
    var onProducerCueReceived: ((String) -> Void)?
    var onRoomStateReceived: ((RemoteDirectorRoomState) -> Void)?
    var onPINRotated: ((String) -> Void)?
    var onRelayError: ((String, String) -> Void)?
    var currentScriptProvider: (() -> (text: String, readCharCount: Int))?
    /// Fail-closed safe-boundary provider (defaults to `false` when unset) so incoming remote
    /// `applyStagedEdit` commands never mutate active lines mid-sentence.
    var isSafeBoundaryProvider: (() -> Bool)?

    deinit {
        receiveTask?.cancel()
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        urlSession?.invalidateAndCancel()
    }

    /// Validates an outbound relay endpoint against the canonical production host allowlist
    /// (`wss://creators.usedante.app` -> `/api/v1/director/rooms/:roomId/ws` or
    /// `wss://api.usedante.app` -> `/v1/director/rooms/:roomId/ws`, default port 443),
    /// rejecting SSRF targets, IP literals, arbitrary ports, userinfo credentials, and path traversal.
    static func validatedHostWebSocketURL(
        origin: String = defaultRelayOrigin,
        roomID: String,
        allowLoopbackForTesting: Bool = false
    ) -> URL? {
        let cleanRoom = roomID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanRoom.count >= 6, cleanRoom.count <= 64,
              cleanRoom.unicodeScalars.allSatisfy({
                  let v = $0.value
                  return (v >= 0x30 && v <= 0x39)
                      || (v >= 0x41 && v <= 0x5A)
                      || (v >= 0x61 && v <= 0x7A)
                      || v == 0x2D || v == 0x5F
              }) else {
            return nil
        }

        guard var components = URLComponents(string: origin.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty || components.path == "/" else {
            return nil
        }

        if scheme == "wss" {
            guard allowedProductionHosts.contains(host),
                  components.port == nil || components.port == 443 else {
                return nil
            }
        } else if scheme == "ws" {
            guard allowLoopbackForTesting, host == "127.0.0.1" else {
                return nil
            }
        } else {
            return nil
        }

        if host == "api.usedante.app" {
            components.path = "/v1/director/rooms/\(cleanRoom)/ws"
        } else {
            components.path = "/api/v1/director/rooms/\(cleanRoom)/ws"
        }
        components.query = nil
        components.fragment = nil
        return components.url
    }

    /// Constructs the authenticated WebSocket upgrade request, attaching the required
    /// `Origin: https://creators.usedante.app` header when targeting the edge proxy.
    static func makeWebSocketRequest(url: URL, hostToken: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(hostToken)", forHTTPHeaderField: "Authorization")
        if url.host?.lowercased() == "creators.usedante.app" {
            request.setValue(creatorsEdgeOriginHeader, forHTTPHeaderField: "Origin")
        }
        request.timeoutInterval = 20
        return request
    }

    /// Encodes host telemetry as a Go `director.Command` (`type: "hostState"`), enforces
    /// `CloudSyncSecretFirewall` (INV-17), and enforces the strict 64 KiB frame cap.
    static func encodeHostStateFrame(
        _ statePayload: StudioRemoteState,
        scriptText: String? = nil
    ) -> String? {
        let scriptID = statePayload.activeScriptID?.uuidString
        let scriptTitle = statePayload.scriptTitle
        let nonEmptyText: String? = {
            guard let text = scriptText, !text.isEmpty else { return nil }
            return text
        }()

        // Pre-flight INV-17 secret scan on every outbound string field before serialization.
        if let scriptID, !CloudSyncSecretFirewall.scan(text: scriptID, fieldName: "scriptId").isEmpty {
            return nil
        }
        if let scriptTitle, !CloudSyncSecretFirewall.scan(text: scriptTitle, fieldName: "scriptTitle").isEmpty {
            return nil
        }
        if let nonEmptyText, !CloudSyncSecretFirewall.scan(text: nonEmptyText, fieldName: "text").isEmpty {
            return nil
        }

        let validSpeed: Double? = {
            guard let speed = statePayload.scrollSpeed, speed.isFinite, speed > 0 else { return nil }
            return speed
        }()

        let cmd = RemoteDirectorHostStateCommand(
            scriptId: scriptID,
            scriptTitle: scriptTitle,
            text: nonEmptyText,
            readCharCount: max(0, statePayload.highlightedCharCount),
            isPlaying: statePayload.isActive && !statePayload.isDone,
            isListening: statePayload.isListening,
            speed: validSpeed
        )

        let encoder = StudioRemoteCodec.makeEncoder()
        guard let data = try? encoder.encode(cmd),
              data.count <= DirectorServer.maxWebSocketFrameBytes,
              let jsonText = String(data: data, encoding: .utf8),
              CloudSyncSecretFirewall.scan(text: jsonText, fieldName: "hostState").isEmpty else {
            return nil
        }
        return jsonText
    }

    func connect(
        roomID: String,
        hostToken: String,
        origin: String = defaultRelayOrigin,
        allowLoopbackForTesting: Bool = false
    ) {
        tearDownConnection()
        let trimmedToken = hostToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty,
              let url = Self.validatedHostWebSocketURL(
                  origin: origin,
                  roomID: roomID,
                  allowLoopbackForTesting: allowLoopbackForTesting
              ) else {
            updateState(.failed("Invalid remote Director room URL or host token."))
            return
        }

        let request = Self.makeWebSocketRequest(url: url, hostToken: trimmedToken)
        let session = NoRedirectURLSessionDelegate.makeEphemeralSession(delegate: noRedirectDelegate)
        let ws = session.webSocketTask(with: request)
        self.urlSession = session
        self.webSocketTask = ws
        updateState(.connecting)
        ws.resume()

        // Confirm live handshake via ping before reporting `.connected`.
        ws.sendPing { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, self.webSocketTask === ws else { return }
                if let error {
                    // Tear down connection cleanly WITHOUT overwriting `.failed` with `.disconnected`.
                    self.tearDownConnection()
                    self.updateState(.failed("Remote Director handshake failed: \(error.localizedDescription)"))
                } else {
                    self.updateState(.connected(roomID: roomID))
                    self.logger.info("Connected Remote Director relay room \(roomID, privacy: .public)")
                }
            }
        }

        receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: ws)
        }
    }

    func broadcastState(_ statePayload: StudioRemoteState, scriptText: String? = nil) {
        guard case .connected = state, let ws = webSocketTask else { return }
        let resolvedText = scriptText ?? currentScriptProvider?().text
        guard let frame = Self.encodeHostStateFrame(statePayload, scriptText: resolvedText) else {
            logger.warning("Blocked outbound Remote Director hostState frame (INV-17 firewall or 64 KiB cap)")
            return
        }
        ws.send(.string(frame)) { _ in }
    }

    func disconnect() {
        tearDownConnection()
        updateState(.disconnected)
    }

    /// Commits a pending staged edit on the host when a safe boundary (pause/paragraph break) or explicit force occurs.
    @discardableResult
    func commitStagedEditIfSafe(isSafeBoundary: Bool, force: Bool = false) -> AppliedStagedEditResult? {
        let ctx = currentScriptProvider?() ?? (text: "", readCharCount: 0)
        guard let applied = stagedEditBuffer.commitIfSafe(
            currentText: ctx.text,
            currentReadCharCount: ctx.readCharCount,
            isSafeBoundary: isSafeBoundary,
            force: force
        ) else {
            return nil
        }
        onStagedEditApplied?(applied)
        return applied
    }

    private func tearDownConnection(clearStagedEdits: Bool = true) {
        receiveTask?.cancel()
        receiveTask = nil
        webSocketTask?.cancel(with: .normalClosure, reason: nil)
        webSocketTask = nil
        urlSession?.invalidateAndCancel()
        urlSession = nil
        if clearStagedEdits {
            _ = stagedEditBuffer.discard()
        }
    }

    private func updateState(_ next: RemoteDirectorRelayState) {
        state = next
        onStateChanged?(next)
    }

    private func receiveLoop(task: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                guard self.webSocketTask === task else { break }
                let data: Data
                switch message {
                case .string(let str):
                    guard str.utf8.count <= DirectorServer.maxWebSocketFrameBytes else { continue }
                    data = Data(str.utf8)
                case .data(let raw):
                    guard raw.count <= DirectorServer.maxWebSocketFrameBytes else { continue }
                    data = raw
                @unknown default:
                    continue
                }

                handleIncomingRelayFrame(data)
            } catch {
                if !Task.isCancelled, self.webSocketTask === task {
                    tearDownConnection(clearStagedEdits: false)
                    updateState(.failed("Remote Director relay disconnected."))
                }
                break
            }
        }
    }

    /// Decodes either a Go `DirectorHub` `WireMessage` envelope or a legacy `StudioRemoteCommand`.
    func handleIncomingRelayFrame(_ data: Data) {
        guard data.count <= DirectorServer.maxWebSocketFrameBytes else { return }

        if let envelope = try? decoder.decode(RemoteDirectorWireMessage.self, from: data),
           Self.wireEnvelopeTypes.contains(envelope.type) {
            handleWireMessage(envelope)
            return
        }

        if let command = try? decoder.decode(StudioRemoteCommand.self, from: data) {
            handleIncomingRelayCommand(command)
        }
    }

    private func handleWireMessage(_ envelope: RemoteDirectorWireMessage) {
        switch envelope.type {
        case "staged_edit":
            guard let edit = envelope.stagedEdit ?? envelope.state?.pendingStagedEdit else { return }
            if case .success(let staged) = stagedEditBuffer.stage(
                text: edit.proposedText,
                authorLabel: DirectorServer.sanitizedMarkerLabel(edit.authorLabel),
                requestedReadCharCount: edit.requestedReadCharCount
            ) {
                onStagedEditQueued?(staged)
            }

        case "staged_edit_applied":
            guard let applied = envelope.appliedEdit else { return }
            _ = stagedEditBuffer.discard()
            let editID = applied.edit.id.flatMap(UUID.init(uuidString:)) ?? UUID()
            let stagedEdit = StagedScriptEdit(
                id: editID,
                proposedText: applied.edit.proposedText,
                authorLabel: DirectorServer.sanitizedMarkerLabel(applied.edit.authorLabel),
                stagedAt: Date(),
                requestedReadCharCount: applied.edit.requestedReadCharCount
            )
            let clampedAnchor = min(max(0, applied.anchoredReadCharCount), applied.committedText.count)
            let result = AppliedStagedEditResult(
                edit: stagedEdit,
                committedText: applied.committedText,
                anchoredReadCharCount: clampedAnchor
            )
            onStagedEditApplied?(result)

        case "staged_edit_discarded":
            _ = stagedEditBuffer.discard()
            onStagedEditDiscarded?()

        case "producer_cue":
            if let safeCue = StudioProducerCueSanitizer.sanitize(envelope.cue) {
                onProducerCueReceived?(safeCue)
            }

        case "marker":
            let safeLabel = DirectorServer.sanitizedMarkerLabel(envelope.marker?.label)
            let cmd = StudioRemoteCommand(
                action: .dropMarker,
                label: safeLabel,
                requestID: envelope.requestId
            )
            onCommandReceived?(cmd)

        case "command":
            guard let wireCmd = envelope.command,
                  let action = StudioRemoteAction(rawValue: wireCmd.type),
                  Self.permittedRelayActions.contains(action) else {
                return
            }
            if action == .adjustSpeed,
               DirectorServer.validatedSpeedDelta(wireCmd.delta) == nil {
                return
            }
            let mapped = StudioRemoteCommand(
                action: action,
                text: wireCmd.text,
                readCharCount: wireCmd.requestedReadCharCount ?? wireCmd.readCharCount,
                delta: wireCmd.delta,
                label: wireCmd.label ?? wireCmd.authorLabel,
                requestID: wireCmd.requestId ?? envelope.requestId
            )
            handleIncomingRelayCommand(
                mapped,
                isSafeBoundary: wireCmd.isSafeBoundary,
                force: wireCmd.force ?? false
            )

        case "state":
            if let roomState = envelope.state {
                onRoomStateReceived?(roomState)
            }

        case "pin_rotated":
            if let newPIN = envelope.newPin?.trimmingCharacters(in: .whitespacesAndNewlines),
               !newPIN.isEmpty {
                onPINRotated?(newPIN)
            }

        case "error":
            let code = envelope.error ?? "relay_error"
            let message = envelope.message ?? ""
            logger.warning("Remote Director relay error (\(code, privacy: .public)): \(message, privacy: .public)")
            onRelayError?(code, message)

        default:
            break
        }
    }

    func handleIncomingRelayCommand(
        _ command: StudioRemoteCommand,
        isSafeBoundary: Bool? = nil,
        force: Bool = false
    ) {
        guard let action = command.action, Self.permittedRelayActions.contains(action) else {
            return
        }
        switch action {
        case .stageTextUpdate:
            if let text = command.text,
               case .success(let staged) = stagedEditBuffer.stage(
                   text: text,
                   authorLabel: DirectorServer.sanitizedMarkerLabel(command.label),
                   requestedReadCharCount: command.readCharCount
               ) {
                onStagedEditQueued?(staged)
            }
        case .applyStagedEdit:
            let hostSafeBoundary = isSafeBoundaryProvider?() ?? false
            let effectiveSafeBoundary = hostSafeBoundary && (isSafeBoundary ?? true)
            let ctx = currentScriptProvider?() ?? (text: "", readCharCount: 0)
            if let applied = stagedEditBuffer.commitIfSafe(
                currentText: ctx.text,
                currentReadCharCount: ctx.readCharCount,
                isSafeBoundary: effectiveSafeBoundary,
                force: force
            ) {
                onStagedEditApplied?(applied)
            }
        case .discardStagedEdit:
            if stagedEditBuffer.discard() {
                onStagedEditDiscarded?()
            }
        case .speakProducerCue:
            // Defense-in-depth: re-sanitize producer cue on host even after DirectorHub sanitization.
            if let safeCue = StudioProducerCueSanitizer.sanitize(command.text) {
                onProducerCueReceived?(safeCue)
            }
        case .dropMarker:
            let safeLabel = DirectorServer.sanitizedMarkerLabel(command.label)
            onCommandReceived?(StudioRemoteCommand(
                action: .dropMarker,
                label: safeLabel,
                requestID: command.requestID
            ))
        case .adjustSpeed:
            guard let validDelta = DirectorServer.validatedSpeedDelta(command.delta) else { return }
            onCommandReceived?(StudioRemoteCommand(
                action: .adjustSpeed,
                delta: validDelta,
                requestID: command.requestID
            ))
        default:
            onCommandReceived?(command)
        }
    }
}
