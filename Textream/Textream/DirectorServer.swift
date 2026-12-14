//
//  DirectorServer.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 8.02.2026.
//

import Foundation
import Network
import Security
import SystemConfiguration

// MARK: - Director State & Command Aliases

typealias DirectorState = StudioRemoteState
typealias DirectorCommand = StudioRemoteCommand

enum DirectorAuthTier: Equatable, Sendable {
    /// Authenticated via HTML-embedded browser token (cannot trigger spoken producer cues).
    case browserToken
    /// Authenticated via 6-digit Studio Pairing PIN (authorized for `.speakProducerCue` when opted in).
    case pairingPIN
}

enum DirectorAuthScope: Equatable, Sendable {
    case webDirector
    case studioRemotePIN

    var authTier: DirectorAuthTier {
        switch self {
        case .webDirector: return .browserToken
        case .studioRemotePIN: return .pairingPIN
        }
    }
}

// MARK: - Director Server

class DirectorServer {
    static let maxWebSocketFrameBytes = 64 * 1024
    static let maxFailedAuthAttemptsBeforeLockout = 5
    static let pinLockoutDurationSeconds: TimeInterval = 30.0
    static let cueRateLimitIntervalSeconds: TimeInterval = 5.0

    private var httpListener: NWListener?
    private var wsListener: NWListener?
    private var wsConnections: [NWConnection] = []
    private var httpConnections: [NWConnection] = []
    private var authenticatedClients: [ObjectIdentifier: DirectorAuthScope] = [:]
    private var closingConnections: Set<ObjectIdentifier> = []
    private var partialFrameBuffers: [ObjectIdentifier: Data] = [:]
    private var missedPongsByConnection: [ObjectIdentifier: Int] = [:]
    private var failedAuthAttempts: Int = 0
    private var pinLockoutUntil: Date = .distantPast
    private var lastGlobalCueAcceptedAt: Date = .distantPast
    private var lastConnectionCueAcceptedAt: [ObjectIdentifier: Date] = [:]
    private var broadcastTimer: Timer?
    private var pingTimer: Timer?

    private var activeHTTPPort: UInt16 = 0
    private var activeWSPort: UInt16 = 0
    private var httpIncluded: Bool = false
    private(set) var lanSyncEnabled: Bool = false
    private(set) var isHTTPReady: Bool = false
    private(set) var isWebSocketReady: Bool = false
    private(set) var lastBindError: String? = nil
    private(set) var isLocalNetworkDenied: Bool = false

    // Connection limits to prevent resource exhaustion (CWE-400)
    private let maxAuthenticatedConnections = 5
    private let maxUnauthenticatedConnections = 3
    private let maxHTTPConnections = 16

    // Per-IP PIN brute-force protection + global PIN auto-rotation
    private struct IPFailureState {
        var timestamps: [Date] = []
        var lockoutCount: Int = 0
        var lockedUntil: Date? = nil
    }
    private var failedAuthByIP: [String: IPFailureState] = [:]
    private var cumulativeFailedPINCount: Int = 0
    private let maxCumulativePINFailuresBeforeRotate = 25

    // Dedicated queues to avoid blocking the main/UI thread
    private let broadcastQueue = DispatchQueue(label: "com.playbookinteractivemediallc.app.director.broadcast")
    private let codecQueue = DispatchQueue(label: "com.playbookinteractivemediallc.app.director.codec")
    private let stateEncoder = StudioRemoteCodec.makeEncoder()
    private let cachedBonjourName: String = DirectorServer.resolveComputerName()

    // Security: shared secret token for Web Director + 6-digit pairing PIN for iOS Studio Remote
    private var authToken: String = ""
    private(set) var pairingCode: String = ""

    // Content state
    private var totalCharCount: Int = 0
    private var parsedMarkup: ParsedPromptMarkup = PromptMarkupParser.parse("")
    private(set) var stagedEditBuffer = StagedScriptEditBuffer()
    private weak var speechRecognizer: SpeechRecognizer?
    private weak var overlayContent: OverlayContent?
    private var contentActive: Bool = false
    private var lastBroadcastState: Data?

    // Callbacks
    var onStateChange: (() -> Void)?
    var onSetText: ((String) -> Void)?
    var onUpdateText: ((String, Int) -> Void)?
    var onStageTextUpdate: ((StagedScriptEdit) -> Void)?
    var onApplyStagedEdit: ((AppliedStagedEditResult) -> Void)?
    var onDiscardStagedEdit: (() -> Void)?
    var onStop: (() -> Void)?
    var onToggleListening: (() -> Void)?
    var onPause: (() -> Void)?
    var onResume: (() -> Void)?
    var onRewindSentence: (() -> Void)?
    var onNextPage: (() -> Void)?
    var onPreviousPage: (() -> Void)?
    var onAdjustSpeed: ((Double) -> Void)?
    var onDropMarker: ((String?) -> Void)?
    var onSpeakProducerCue: ((String) -> Void)?
    var onListScripts: (() -> StudioRemoteScriptListPayload)?
    var onStartScript: ((UUID, Int?) -> StudioRemoteCommandResult)?
    var onRestartTake: (() -> StudioRemoteCommandResult)?
    var onSyncScripts: (([DanteScript], ObjectIdentifier) -> Result<(scripts: [DanteScript], didChange: Bool), Error>)?
    var onSyncLibrary: (([DanteScript], [StudioSnippet]?, ObjectIdentifier) -> Result<(scripts: [DanteScript], snippets: [StudioSnippet]?, didChange: Bool), Error>)?

    var httpPort: UInt16 { NotchSettings.shared.directorServerPort }
    var wsPort: UInt16 { httpPort < UInt16.max ? httpPort + 1 : httpPort }
    var isRunning: Bool { wsListener != nil || httpListener != nil }
    var isHTTPRunning: Bool { httpListener != nil && isHTTPReady }
    var isWebSocketRunning: Bool { wsListener != nil && isWebSocketReady }
    var connectedClients: Int { authenticatedClients.count }

    // MARK: - Lifecycle

    func start(includeHTTP: Bool = true, lanSyncEnabled: Bool = false) {
        guard httpPort < UInt16.max else {
            lastBindError = "Director port \(httpPort) cannot reserve WebSocket port \(httpPort) + 1."
            onStateChange?()
            return
        }

        let targetHTTPPort = httpPort
        let targetWSPort = wsPort

        // Hot-update existing server when port has not changed so paired iOS remotes stay connected.
        if wsListener != nil, activeHTTPPort == targetHTTPPort, activeWSPort == targetWSPort {
            let wasHTTPIncluded = httpIncluded
            let wasLANSyncEnabled = self.lanSyncEnabled
            httpIncluded = includeHTTP
            self.lanSyncEnabled = lanSyncEnabled

            if includeHTTP && httpListener == nil {
                authToken = Self.generateToken()
                startHTTPListener(portNumber: targetHTTPPort)
            } else if !includeHTTP && (httpListener != nil || wasHTTPIncluded) {
                httpListener?.cancel()
                httpListener = nil
                isHTTPReady = false
                for conn in httpConnections { conn.cancel() }
                httpConnections.removeAll()
                revokeWebDirectorSessions()
            }

            updateBonjourService(lanSyncEnabled: lanSyncEnabled)
            if lanSyncEnabled != wasLANSyncEnabled {
                notifyScriptLibraryChanged(lanSyncEnabled: lanSyncEnabled)
            }
            onStateChange?()
            return
        }

        stop()
        activeHTTPPort = targetHTTPPort
        activeWSPort = targetWSPort
        httpIncluded = includeHTTP
        self.lanSyncEnabled = lanSyncEnabled
        authToken = includeHTTP ? Self.generateToken() : ""
        pairingCode = Self.generatePairingCode()
        failedAuthAttempts = 0
        lastBindError = nil
        isLocalNetworkDenied = false

        if includeHTTP {
            startHTTPListener(portNumber: targetHTTPPort)
        }
        startWSListener(portNumber: targetWSPort, lanSyncEnabled: lanSyncEnabled)
        if wsListener != nil {
            startPingTimer()
        }
        onStateChange?()
    }

    func stop() {
        broadcastTimer?.invalidate()
        broadcastTimer = nil
        pingTimer?.invalidate()
        pingTimer = nil

        httpListener?.cancel()
        httpListener = nil
        wsListener?.cancel()
        wsListener = nil

        for conn in httpConnections { conn.cancel() }
        httpConnections.removeAll()

        for conn in wsConnections { conn.cancel() }
        wsConnections.removeAll()
        authenticatedClients.removeAll()
        closingConnections.removeAll()
        partialFrameBuffers.removeAll()
        missedPongsByConnection.removeAll()
        failedAuthByIP.removeAll()
        lastConnectionCueAcceptedAt.removeAll()
        failedAuthAttempts = 0
        pinLockoutUntil = .distantPast
        cumulativeFailedPINCount = 0
        overlayContent = nil

        authToken = ""
        pairingCode = ""
        activeHTTPPort = 0
        activeWSPort = 0
        httpIncluded = false
        lanSyncEnabled = false
        isHTTPReady = false
        isWebSocketReady = false
        lastBindError = nil
        isLocalNetworkDenied = false
        contentActive = false
        lastBroadcastState = nil
        onStateChange?()
    }

    func updateBonjourService(lanSyncEnabled: Bool) {
        self.lanSyncEnabled = lanSyncEnabled
        guard let listener = wsListener else { return }
        listener.service = Self.makeBonjourService(
            name: cachedBonjourName,
            lanSyncEnabled: lanSyncEnabled
        )
    }

    private func revokeWebDirectorSessions() {
        authToken = ""
        let webConnections = wsConnections.filter { authenticatedClients[ObjectIdentifier($0)] == .webDirector }
        for conn in webConnections {
            let connId = ObjectIdentifier(conn)
            closingConnections.insert(connId)
            authenticatedClients.removeValue(forKey: connId)
            conn.cancel()
        }
    }

    // MARK: - Content Management

    func showContent(
        speechRecognizer: SpeechRecognizer,
        words: [String],
        totalCharCount: Int,
        overlayContent: OverlayContent? = nil,
        rawText: String? = nil
    ) {
        self.speechRecognizer = speechRecognizer
        self.overlayContent = overlayContent
        self.totalCharCount = totalCharCount
        self.parsedMarkup = PromptMarkupParser.parse(Self.normalizeDirectorRawText(rawText ?? words.joined(separator: " ")))
        self.contentActive = true
        lastBroadcastState = nil
        startBroadcasting()
        broadcastCurrentState()
    }

    func updateContent(words: [String], totalCharCount: Int, rawText: String? = nil) {
        self.totalCharCount = totalCharCount
        if let rawText {
            self.parsedMarkup = PromptMarkupParser.parse(Self.normalizeDirectorRawText(rawText))
        } else {
            self.parsedMarkup = PromptMarkupParser.parse(words.joined(separator: " "))
        }
        lastBroadcastState = nil
        if contentActive {
            broadcastCurrentState()
        }
    }

    /// Mirrors `normalizeDirectorText` in the Web Director JS so UTF-16 offsets stay 1-to-1.
    static func normalizeDirectorRawText(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n").compactMap { line -> String? in
            let collapsed = line
                .split(omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            return collapsed.isEmpty ? nil : collapsed
        }
        return lines.joined(separator: "\n")
    }

    func hideContent() {
        contentActive = false
        overlayContent = nil
        broadcastTimer?.invalidate()
        broadcastTimer = nil
        lastBroadcastState = nil
        broadcastInactive()
    }

    /// Notifies connected PIN-authenticated native iOS Studio Remote clients that
    /// the Mac script library changed (never sent to Web Director browser clients).
    func notifyScriptLibraryChanged(
        lanSyncEnabled: Bool,
        excluding excludedConnId: ObjectIdentifier? = nil
    ) {
        let recipients = wsConnections.filter { conn in
            let id = ObjectIdentifier(conn)
            guard id != excludedConnId, !closingConnections.contains(id) else { return false }
            return authenticatedClients[id] == .studioRemotePIN
        }
        guard !recipients.isEmpty else { return }
        let payload = StudioRemoteLibraryChangedPayload(lanSyncEnabled: lanSyncEnabled)
        broadcastQueue.async {
            let encoder = StudioRemoteCodec.makeEncoder()
            guard let data = try? encoder.encode(payload) else { return }
            let meta = NWProtocolWebSocket.Metadata(opcode: .text)
            let ctx = NWConnection.ContentContext(identifier: "ws", metadata: [meta])
            for conn in recipients {
                conn.send(content: data, contentContext: ctx, completion: .contentProcessed { [weak conn] error in
                    if error != nil {
                        DispatchQueue.main.async { conn?.cancel() }
                    }
                })
            }
        }
    }

    // MARK: - HTTP Server

    private func startHTTPListener(portNumber: UInt16) {
        guard let port = NWEndpoint.Port(rawValue: portNumber) else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            listener = try NWListener(using: params, on: port)
        } catch {
            lastBindError = "Could not bind HTTP port \(portNumber): \(error.localizedDescription)"
            isHTTPReady = false
            onStateChange?()
            return
        }
        httpListener = listener

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.httpListener === listener else { return }
            switch state {
            case .ready:
                self.isHTTPReady = true
                self.onStateChange?()
            case .waiting(let error):
                self.isHTTPReady = false
                self.handleListenerWaitOrFailure(error, port: portNumber, isWebSocket: false)
            case .failed(let error):
                self.isHTTPReady = false
                self.httpListener = nil
                self.handleListenerWaitOrFailure(error, port: portNumber, isWebSocket: false)
            case .cancelled:
                self.isHTTPReady = false
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleHTTPConnection(conn)
        }
        listener.start(queue: .main)
    }

    enum HTTPRequestDisposition: Equatable, Sendable {
        case serveIndex
        case noContent
        case forbidden
        case methodNotAllowed
        case notFound
    }

    static func validateHTTPRequest(_ data: Data?, expectedHTTPPort: UInt16) -> HTTPRequestDisposition {
        guard let data,
              !data.isEmpty,
              let raw = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return .forbidden
        }
        let headerSection = raw.components(separatedBy: "\r\n\r\n").first ?? raw
        let lines = headerSection.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return .forbidden }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return .forbidden }
        let method = String(parts[0]).uppercased()
        guard method == "GET" else { return .methodNotAllowed }

        // Validate Host header against the same RFC1918 / loopback / .local origin policy to block DNS rebinding (reject duplicate Host headers per RFC 7230 §5.4).
        let hostLines = lines.dropFirst().filter { $0.lowercased().hasPrefix("host:") }
        guard hostLines.count == 1, let hostLine = hostLines.first else {
            return .forbidden
        }
        let hostValue = hostLine.dropFirst("host:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostValue.isEmpty,
              !hostValue.contains(where: { $0.isWhitespace || $0 == "@" || $0 == "/" || $0 == "?" || $0 == "#" || $0 == "\\" }),
              isAllowedBrowserOrigin("http://\(hostValue)", expectedHTTPPort: expectedHTTPPort) else {
            return .forbidden
        }

        let rawTarget = String(parts[1])
        let pathOnly = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget
        switch pathOnly {
        case "/", "/index.html":
            return .serveIndex
        case "/favicon.ico":
            return .noContent
        default:
            return .notFound
        }
    }

    static func buildEmptyHTTPResponse(status: String, extraHeaders: String = "") -> Data {
        let header = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Frame-Options: DENY\r\nX-Content-Type-Options: nosniff\r\n\(extraHeaders)Connection: close\r\n\r\n"
        return Data(header.utf8)
    }

    private func handleHTTPConnection(_ conn: NWConnection) {
        guard httpConnections.count < maxHTTPConnections else {
            conn.cancel()
            return
        }
        httpConnections.append(conn)
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .failed, .cancelled:
                self.httpConnections.removeAll { $0 === conn }
            default:
                break
            }
        }
        conn.start(queue: .main)

        // Guard against slowloris / idle HTTP connections
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak conn] in
            conn?.cancel()
        }

        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self, weak conn] data, _, _, error in
            guard let self, let conn else { return }
            guard error == nil, self.httpIncluded, !self.authToken.isEmpty else {
                conn.cancel()
                return
            }

            let expectedPort = self.activeHTTPPort == 0 ? self.httpPort : self.activeHTTPPort
            let response: Data
            switch Self.validateHTTPRequest(data, expectedHTTPPort: expectedPort) {
            case .serveIndex:
                response = self.buildHTTPResponse()
            case .noContent:
                response = Self.buildEmptyHTTPResponse(status: "204 No Content")
            case .forbidden:
                response = Self.buildEmptyHTTPResponse(status: "403 Forbidden")
            case .methodNotAllowed:
                response = Self.buildEmptyHTTPResponse(status: "405 Method Not Allowed", extraHeaders: "Allow: GET\r\n")
            case .notFound:
                response = Self.buildEmptyHTTPResponse(status: "404 Not Found")
            }
            conn.send(content: response, completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }

    private func buildHTTPResponse() -> Data {
        let html = Self.generateHTML(wsPort: activeWSPort == 0 ? wsPort : activeWSPort, authToken: authToken)
        let body = Data(html.utf8)
        let csp = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src ws:; img-src 'self' data:; frame-ancestors 'none'"
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nContent-Security-Policy: \(csp)\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nConnection: close\r\n\r\n"
        return Data(header.utf8) + body
    }

    // MARK: - WebSocket Server (with Bonjour Discovery & TXT Capabilities)

    private func startWSListener(portNumber: UInt16, lanSyncEnabled: Bool) {
        guard let port = NWEndpoint.Port(rawValue: portNumber) else { return }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 15
        tcpOptions.keepaliveInterval = 5
        tcpOptions.keepaliveCount = 3

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = true

        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.maximumMessageSize = StudioBonjour.maxWebSocketMessageBytes
        wsOptions.autoReplyPing = true

        let expectedHTTPPort = activeHTTPPort
        wsOptions.setClientRequestHandler(.main) { [weak self] _, headers in
            if let origin = headers.first(where: { $0.name.caseInsensitiveCompare("Origin") == .orderedSame })?.value {
                guard self?.httpIncluded == true,
                      Self.isAllowedBrowserOrigin(origin, expectedHTTPPort: expectedHTTPPort) else {
                    return NWProtocolWebSocket.Response(status: .reject, subprotocol: nil, additionalHeaders: nil)
                }
            }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil, additionalHeaders: nil)
        }
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let listener: NWListener
        do {
            listener = try NWListener(using: params, on: port)
        } catch {
            lastBindError = "Could not bind WebSocket port \(portNumber): \(error.localizedDescription)"
            isWebSocketReady = false
            pingTimer?.invalidate()
            pingTimer = nil
            onStateChange?()
            return
        }
        wsListener = listener

        listener.service = Self.makeBonjourService(
            name: cachedBonjourName,
            lanSyncEnabled: lanSyncEnabled
        )

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.wsListener === listener else { return }
            switch state {
            case .ready:
                self.isWebSocketReady = true
                self.isLocalNetworkDenied = false
                if self.lastBindError?.contains("Local Network") == true {
                    self.lastBindError = nil
                }
                self.onStateChange?()
            case .waiting(let error):
                self.isWebSocketReady = false
                self.handleListenerWaitOrFailure(error, port: portNumber, isWebSocket: true)
            case .failed(let error):
                self.isWebSocketReady = false
                self.wsListener = nil
                self.pingTimer?.invalidate()
                self.pingTimer = nil
                self.handleListenerWaitOrFailure(error, port: portNumber, isWebSocket: true)
            case .cancelled:
                self.isWebSocketReady = false
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleWSConnection(conn)
        }
        listener.start(queue: .main)
    }

    private func handleListenerWaitOrFailure(_ error: NWError, port: UInt16, isWebSocket: Bool) {
        if case .dns(let code) = error, code == -65570 {
            isLocalNetworkDenied = true
            lastBindError = "Local Network access denied. Enable Dante in System Settings → Privacy & Security → Local Network."
        } else if case .posix(let code) = error, code == .EADDRINUSE {
            let kind = isWebSocket ? "WebSocket" : "HTTP"
            lastBindError = "\(kind) port \(port) is already in use. Choose another port in Settings → Connections → Director Console."
        } else if error.localizedDescription.localizedCaseInsensitiveContains("policy") {
            isLocalNetworkDenied = true
            lastBindError = "Local Network access blocked by macOS. Check System Settings → Privacy & Security → Local Network."
        } else {
            let kind = isWebSocket ? "WebSocket" : "HTTP"
            lastBindError = "\(kind) server error on port \(port): \(error.localizedDescription)"
        }
        onStateChange?()
    }

    private func handleWSConnection(_ conn: NWConnection) {
        let unauthCount = wsConnections.filter { authenticatedClients[ObjectIdentifier($0)] == nil }.count
        guard authenticatedClients.count < maxAuthenticatedConnections,
              unauthCount < maxUnauthenticatedConnections else {
            conn.cancel()
            return
        }
        let connId = ObjectIdentifier(conn)
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            switch state {
            case .failed:
                self.cleanupWSConnection(conn)
                conn.cancel()
            case .cancelled:
                self.cleanupWSConnection(conn)
            default:
                break
            }
        }
        wsConnections.append(conn)
        conn.start(queue: .main)
        receiveWSMessage(conn)

        // Auto-disconnect unauthenticated connections after 3 seconds
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self, weak conn] in
            guard let self, let conn else { return }
            if self.authenticatedClients[connId] == nil {
                self.closingConnections.insert(connId)
                conn.cancel()
            }
        }
    }

    /// Evaluates an authentication credential in constant time (`#101a`).
    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        StudioRemoteSecurity.constantTimeEquals(lhs, rhs)
    }

    /// Evaluates whether a `.speakProducerCue` payload is authorized and rate-limit compliant.
    /// Extracted as a pure testable helper for `#101a` security verification.
    func evaluateProducerCueRequest(
        tier: DirectorAuthTier?,
        rawText: String?,
        optInEnabled: Bool,
        connectionID: ObjectIdentifier,
        now: Date = Date()
    ) -> String? {
        guard optInEnabled else { return nil }
        guard tier == .pairingPIN else { return nil }
        guard let sanitized = StudioProducerCueSanitizer.sanitize(rawText) else { return nil }
        let globalDelta = now.timeIntervalSince(lastGlobalCueAcceptedAt)
        if globalDelta >= 0 && globalDelta < Self.cueRateLimitIntervalSeconds {
            return nil
        }
        if let lastConnAt = lastConnectionCueAcceptedAt[connectionID] {
            let connDelta = now.timeIntervalSince(lastConnAt)
            if connDelta >= 0 && connDelta < Self.cueRateLimitIntervalSeconds {
                return nil
            }
        }
        lastGlobalCueAcceptedAt = now
        lastConnectionCueAcceptedAt[connectionID] = now
        return sanitized
    }

    func isPINLockedOut(at now: Date = Date()) -> Bool {
        now < pinLockoutUntil
    }

    /// Records a failed auth attempt; rotates the 6-digit pairing PIN and starts a lockout cooldown
    /// after `maxFailedAuthAttemptsBeforeLockout` consecutive failures (`#101a`).
    @discardableResult
    func recordFailedAuthAttemptAndCheckRotation(now: Date = Date()) -> Bool {
        failedAuthAttempts += 1
        if failedAuthAttempts >= Self.maxFailedAuthAttemptsBeforeLockout {
            failedAuthAttempts = 0
            pairingCode = Self.generatePairingCode()
            pinLockoutUntil = now.addingTimeInterval(Self.pinLockoutDurationSeconds)
            onStateChange?()
            return true
        }
        return false
    }

    private func cleanupWSConnection(_ conn: NWConnection) {
        let connId = ObjectIdentifier(conn)
        wsConnections.removeAll { $0 === conn }
        authenticatedClients.removeValue(forKey: connId)
        lastConnectionCueAcceptedAt.removeValue(forKey: connId)
        closingConnections.remove(connId)
        partialFrameBuffers.removeValue(forKey: connId)
        missedPongsByConnection.removeValue(forKey: connId)
    }

    private func receiveWSMessage(_ conn: NWConnection) {
        conn.receiveMessage { [weak self, weak conn] data, context, isComplete, error in
            guard let self, let conn else { return }
            let connId = ObjectIdentifier(conn)
            let wsMeta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata

            if wsMeta?.opcode == .ping || wsMeta?.opcode == .pong {
                if !self.closingConnections.contains(connId) {
                    self.receiveWSMessage(conn)
                }
                return
            }

            if error != nil
                || context?.isFinal == true
                || wsMeta?.opcode == .close
                || (data == nil && isComplete) {
                self.closingConnections.insert(connId)
                conn.cancel()
                return
            }

            let frameLimit: Int
            switch self.authenticatedClients[connId] {
            case .studioRemotePIN:
                frameLimit = StudioBonjour.maxWebSocketMessageBytes
            case .webDirector:
                frameLimit = Self.maxWebSocketFrameBytes
            case .none:
                frameLimit = StudioBonjour.maxPreAuthFrameBytes
            }

            if let data, !data.isEmpty {
                if !isComplete {
                    var buffer = self.partialFrameBuffers[connId] ?? Data()
                    if buffer.count + data.count > frameLimit {
                        self.closingConnections.insert(connId)
                        conn.cancel()
                        return
                    }
                    buffer.append(data)
                    self.partialFrameBuffers[connId] = buffer
                } else {
                    let payload: Data
                    if var buffered = self.partialFrameBuffers.removeValue(forKey: connId) {
                        if buffered.count + data.count > frameLimit {
                            self.closingConnections.insert(connId)
                            conn.cancel()
                            return
                        }
                        buffered.append(data)
                        payload = buffered
                    } else {
                        if data.count > frameLimit {
                            self.closingConnections.insert(connId)
                            conn.cancel()
                            return
                        }
                        payload = data
                    }
                    self.handleIncomingMessage(payload, from: conn)
                }
            }

            if !self.closingConnections.contains(connId) {
                self.receiveWSMessage(conn)
            }
        }
    }

    private func handleIncomingMessage(_ data: Data, from conn: NWConnection) {
        let connId = ObjectIdentifier(conn)
        guard !closingConnections.contains(connId) else { return }

        // First message must be authentication (strictly capped at 4 KB before JSON decode)
        guard let scope = authenticatedClients[connId] else {
            guard data.count <= StudioBonjour.maxPreAuthFrameBytes,
                  let command = try? StudioRemoteCodec.makeDecoder().decode(DirectorCommand.self, from: data) else {
                rejectAuthAndClose(conn, error: "Invalid authentication request.")
                return
            }
            handleAuthentication(command, from: conn)
            return
        }

        // Decode large syncScripts payloads off the main thread to avoid UI hitches
        if data.count > 16_384 {
            codecQueue.async { [weak self, weak conn] in
                guard let command = try? StudioRemoteCodec.makeDecoder().decode(DirectorCommand.self, from: data) else {
                    return
                }
                DispatchQueue.main.async {
                    guard let self, let conn,
                          !self.closingConnections.contains(connId),
                          let liveScope = self.authenticatedClients[connId] else { return }
                    self.dispatchAuthenticatedCommand(command, scope: liveScope, from: conn)
                }
            }
            return
        }

        guard let command = try? StudioRemoteCodec.makeDecoder().decode(DirectorCommand.self, from: data) else { return }
        dispatchAuthenticatedCommand(command, scope: scope, from: conn)
    }

    private func handleAuthentication(_ command: DirectorCommand, from conn: NWConnection) {
        let connId = ObjectIdentifier(conn)
        let remoteIP = Self.remoteHostIdentifier(for: conn)
        let now = Date()

        let candidate = command.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard command.action == .auth, !candidate.isEmpty else {
            recordAuthFailure(forIP: remoteIP, now: now, countsTowardPINRotation: false)
            rejectAuthAndClose(conn, error: "Invalid pairing PIN.")
            return
        }

        // Check valid 256-bit web authToken before per-IP PIN lockouts so PIN brute-force lockouts
        // on the same LAN IP cannot lock out freshly reloaded Web Director sessions.
        if httpIncluded,
           !authToken.isEmpty,
           StudioRemoteSecurity.constantTimeEquals(candidate, authToken) {
            // Do NOT clear failedAuthByIP or failedAuthAttempts here — web token is LAN-readable and must not reset PIN backoff.
            authenticatedClients[connId] = .webDirector
            lastBroadcastState = nil
            sendCurrentState(to: conn)
            return
        }

        if let lockedUntil = failedAuthByIP[remoteIP]?.lockedUntil, lockedUntil > now {
            rejectAuthAndClose(conn, error: "Too many PIN attempts. Try again in a moment.")
            return
        }

        if !isPINLockedOut(at: now),
           StudioRemoteSecurity.constantTimeEquals(candidate, pairingCode) {
            failedAuthByIP.removeValue(forKey: remoteIP)
            failedAuthAttempts = 0
            authenticatedClients[connId] = .studioRemotePIN
            lastBroadcastState = nil
            sendCurrentState(to: conn)
            return
        }

        if isPINLockedOut(at: now) {
            rejectAuthAndClose(conn, error: "Too many PIN attempts. Try again in a moment.")
            return
        }

        let looksLikeNumericPIN = candidate.count == 6 && candidate.allSatisfy(\.isNumber)
        recordAuthFailure(forIP: remoteIP, now: now, countsTowardPINRotation: looksLikeNumericPIN)
        rejectAuthAndClose(conn, error: "Invalid pairing PIN.")
    }

    private func recordAuthFailure(forIP ip: String, now: Date, countsTowardPINRotation: Bool = true) {
        // Prune stale IP entries to keep the map bounded over long sessions.
        if failedAuthByIP.count > 64 {
            let staleCutoff = now.addingTimeInterval(-3600)
            failedAuthByIP = failedAuthByIP.filter { _, state in
                if let lockedUntil = state.lockedUntil, lockedUntil > now { return true }
                return state.timestamps.contains { $0 > staleCutoff }
            }
        }
        var state = failedAuthByIP[ip] ?? IPFailureState()
        let windowStart = now.addingTimeInterval(-60)
        state.timestamps.removeAll { $0 < windowStart }
        state.timestamps.append(now)

        if state.timestamps.count >= 5 {
            state.lockoutCount += 1
            let backoffSeconds: TimeInterval
            switch state.lockoutCount {
            case 1:  backoffSeconds = 15
            case 2:  backoffSeconds = 60
            default: backoffSeconds = 300
            }
            state.lockedUntil = now.addingTimeInterval(backoffSeconds)
            state.timestamps.removeAll()
        }
        failedAuthByIP[ip] = state

        // Decouple stale web-director auth failures from iOS Pairing PIN rotation so stale browser tabs cannot DoS iOS Studio Remote (`SEC-3`).
        guard countsTowardPINRotation else { return }
        let rotatedByLockout = recordFailedAuthAttemptAndCheckRotation(now: now)
        cumulativeFailedPINCount += 1
        if !rotatedByLockout, cumulativeFailedPINCount >= maxCumulativePINFailuresBeforeRotate {
            cumulativeFailedPINCount = 0
            pairingCode = Self.generatePairingCode()
            onStateChange?()
        } else if rotatedByLockout {
            cumulativeFailedPINCount = 0
        }
    }

    /// Bounds and sanitizes marker labels received over LAN (`SEC-3`): <= 80 UTF-8 bytes,
    /// strips control/bidi/zero-width/BOM/XML characters and CSV-formula leading characters (`=`, `+`, `-`, `@`, `\t`, `\r`).
    static func sanitizedMarkerLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let forbidden: Set<Character> = ["<", ">", "&", "\"", "'"]
        var cleanedScalars: [Unicode.Scalar] = []
        cleanedScalars.reserveCapacity(min(raw.unicodeScalars.count, 80))
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            // Reject C0/C1 controls, DEL, zero-width/BOM/line-separator/non-characters, and Unicode bidi override/isolate controls
            if v < 0x20
                || (v >= 0x7F && v <= 0x9F)
                || v == 0x061C
                || (v >= 0x200B && v <= 0x200F)
                || v == 0x2028
                || v == 0x2029
                || (v >= 0x202A && v <= 0x202E)
                || (v >= 0x2066 && v <= 0x2069)
                || v == 0xFEFF
                || v == 0xFFFE
                || v == 0xFFFF {
                continue
            }
            if forbidden.contains(Character(scalar)) { continue }
            cleanedScalars.append(scalar)
        }
        var text = String(String.UnicodeScalarView(cleanedScalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = text.first, first == "=" || first == "+" || first == "-" || first == "@" || first == "\t" || first == "\r" {
            text.removeFirst()
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { return nil }
        // Bound strictly to <= 80 UTF-8 bytes on a character boundary
        var bounded = ""
        var utf8Count = 0
        for ch in text {
            let len = String(ch).utf8.count
            if utf8Count + len > 80 { break }
            bounded.append(ch)
            utf8Count += len
        }
        return bounded.isEmpty ? nil : bounded
    }

    /// Validates scroll-speed delta commands (`SEC-3`): finite and within ±8.0 wps.
    static func validatedSpeedDelta(_ delta: Double?) -> Double? {
        guard let delta, delta.isFinite, abs(delta) <= 8.0, delta != 0 else { return nil }
        return delta
    }

    private func rejectAuthAndClose(_ conn: NWConnection, error: String) {
        let connId = ObjectIdentifier(conn)
        closingConnections.insert(connId)
        let result = StudioRemoteCommandResult(
            action: StudioRemoteAction.auth.rawValue,
            ok: false,
            error: error
        )
        sendUnicast(result, to: conn, closeAfterSend: true)
    }

    /// Converts a Swift `Character` offset in `text` to the corresponding UTF-16 code unit offset.
    static func utf16Offset(forCharacterOffset charOffset: Int, in text: String) -> Int {
        let clamped = max(0, min(charOffset, text.count))
        let idx = text.index(text.startIndex, offsetBy: clamped)
        return text.utf16.distance(from: text.startIndex, to: idx)
    }

    private func dispatchAuthenticatedCommand(
        _ command: DirectorCommand,
        scope: DirectorAuthScope,
        from conn: NWConnection
    ) {
        let connId = ObjectIdentifier(conn)
        let requestID = command.requestID
        let canDispatchWebTransport = (scope == .studioRemotePIN) || contentActive

        switch command.action {
        case .setText:
            guard httpIncluded else { return }
            if let text = command.text, text.utf8.count <= StudioBonjour.maxSingleScriptBytes {
                stagedEditBuffer.discard()
                onSetText?(text)
            }
        case .updateText:
            guard httpIncluded else { return }
            if let text = command.text,
               text.utf8.count <= StudioBonjour.maxSingleScriptBytes,
               let readCharCount = command.readCharCount,
               readCharCount >= 0 {
                onUpdateText?(text, min(readCharCount, text.utf16.count))
            }
        case .stageTextUpdate:
            guard httpIncluded || scope == .studioRemotePIN else { return }
            if let text = command.text,
               case .success(let staged) = stagedEditBuffer.stage(
                   text: text,
                   authorLabel: Self.sanitizedMarkerLabel(command.label),
                   requestedReadCharCount: command.readCharCount
               ) {
                onStageTextUpdate?(staged)
            }
        case .applyStagedEdit:
            // Only PIN-authenticated Studio Remote (or local talent pause) may commit staged edits;
            // `.webDirector` browsers can stage edits but cannot force-mutate live text mid-sentence.
            guard scope == .studioRemotePIN, contentActive else { return }
            let currentRawText = parsedMarkup.rawText.isEmpty
                ? (overlayContent?.promptScript.rawText ?? "")
                : parsedMarkup.rawText
            let currentPlainOffset = overlayContent?.liveEffectiveCharCount
                ?? speechRecognizer?.recognizedCharCount
                ?? 0
            let currentRawCharOffset = parsedMarkup.rawOffset(forPlainOffset: max(0, currentPlainOffset))
            if let applied = stagedEditBuffer.commitIfSafe(
                currentText: currentRawText,
                currentReadCharCount: currentRawCharOffset,
                isSafeBoundary: true,
                force: false
            ) {
                let anchoredUTF16RawOffset = Self.utf16Offset(
                    forCharacterOffset: applied.anchoredReadCharCount,
                    in: applied.committedText
                )
                onApplyStagedEdit?(applied)
                onUpdateText?(applied.committedText, anchoredUTF16RawOffset)
            }
        case .discardStagedEdit:
            guard canDispatchWebTransport else { return }
            if stagedEditBuffer.discard() {
                onDiscardStagedEdit?()
            }
        case .stop:
            guard canDispatchWebTransport else { return }
            stagedEditBuffer.discard()
            onStop?()
        case .toggleListening:
            guard canDispatchWebTransport else { return }
            onToggleListening?()
        case .pause:
            guard canDispatchWebTransport else { return }
            onPause?()
        case .resume:
            guard canDispatchWebTransport else { return }
            onResume?()
        case .rewindSentence:
            guard canDispatchWebTransport else { return }
            onRewindSentence?()
        case .nextPage:
            guard canDispatchWebTransport else { return }
            onNextPage?()
        case .previousPage:
            guard canDispatchWebTransport else { return }
            onPreviousPage?()
        case .adjustSpeed:
            guard canDispatchWebTransport, let validDelta = Self.validatedSpeedDelta(command.delta) else { return }
            onAdjustSpeed?(validDelta)
        case .dropMarker:
            guard canDispatchWebTransport else { return }
            onDropMarker?(Self.sanitizedMarkerLabel(command.label))

        // PIN-scoped native iOS Studio Remote v2 commands
        case .listScripts:
            guard scope == .studioRemotePIN else {
                sendUnicast(
                    StudioRemoteCommandResult(
                        action: StudioRemoteAction.listScripts.rawValue,
                        ok: false,
                        error: "Pairing PIN required.",
                        requestID: requestID
                    ),
                    to: conn
                )
                return
            }
            let payload = onListScripts?() ?? StudioRemoteScriptListPayload(
                activeScriptID: MainActor.assumeIsolated { TextreamService.shared.activeScriptID },
                isSessionActive: contentActive,
                scripts: [],
                lanSyncEnabled: lanSyncEnabled,
                requestID: requestID
            )
            let response = StudioRemoteScriptListPayload(
                activeScriptID: payload.activeScriptID,
                isSessionActive: payload.isSessionActive,
                scripts: payload.scripts,
                lanSyncEnabled: lanSyncEnabled,
                requestID: requestID
            )
            sendUnicast(response, to: conn)

        case .startScript:
            guard scope == .studioRemotePIN else {
                sendUnicast(
                    StudioRemoteCommandResult(
                        action: StudioRemoteAction.startScript.rawValue,
                        ok: false,
                        error: "Pairing PIN required.",
                        requestID: requestID
                    ),
                    to: conn
                )
                return
            }
            guard let scriptID = command.scriptID else {
                sendUnicast(
                    StudioRemoteCommandResult(
                        action: StudioRemoteAction.startScript.rawValue,
                        ok: false,
                        error: "Missing script identifier.",
                        requestID: requestID
                    ),
                    to: conn
                )
                return
            }
            let result = (onStartScript?(scriptID, command.pageIndex) ?? StudioRemoteCommandResult(
                action: StudioRemoteAction.startScript.rawValue,
                ok: false,
                error: "Remote script launch is unavailable."
            )).withRequestID(requestID)
            sendUnicast(result, to: conn)
            lastBroadcastState = nil
            if contentActive {
                broadcastCurrentState()
            } else {
                broadcastInactive()
            }

        case .restartTake:
            guard scope == .studioRemotePIN else {
                sendUnicast(
                    StudioRemoteCommandResult(
                        action: StudioRemoteAction.restartTake.rawValue,
                        ok: false,
                        error: "Pairing PIN required.",
                        requestID: requestID
                    ),
                    to: conn
                )
                return
            }
            let result = (onRestartTake?() ?? StudioRemoteCommandResult(
                action: StudioRemoteAction.restartTake.rawValue,
                ok: false,
                error: "Restart take is unavailable."
            )).withRequestID(requestID)
            sendUnicast(result, to: conn)
            lastBroadcastState = nil
            if contentActive {
                broadcastCurrentState()
            } else {
                broadcastInactive()
            }

        case .syncScripts:
            guard scope == .studioRemotePIN else {
                sendUnicast(
                    StudioRemoteCommandResult(
                        action: StudioRemoteAction.syncScripts.rawValue,
                        ok: false,
                        error: "Pairing PIN required.",
                        requestID: requestID
                    ),
                    to: conn
                )
                return
            }
            guard lanSyncEnabled else {
                sendUnicast(
                    StudioRemoteCommandResult(
                        action: StudioRemoteAction.syncScripts.rawValue,
                        ok: false,
                        error: "Local Wi-Fi Script Sync is disabled on this Mac. Enable it in Settings → General.",
                        requestID: requestID
                    ),
                    to: conn
                )
                return
            }
            let incoming = command.scripts ?? []
            switch StudioRemotePayloadValidator.validateSyncPayload(scripts: incoming, snippets: command.snippets) {
            case .failure(let validationError):
                sendUnicast(
                    StudioRemoteCommandResult(
                        action: StudioRemoteAction.syncScripts.rawValue,
                        ok: false,
                        error: validationError.localizedDescription,
                        requestID: requestID
                    ),
                    to: conn
                )
                return
            case .success(let sanitized):
                if let onSyncLibrary {
                    switch onSyncLibrary(sanitized.scripts, sanitized.snippets, connId) {
                    case .success(let outcome):
                        let reply = StudioRemoteSyncPayload(
                            scripts: outcome.scripts,
                            serverTimestamp: Date(),
                            lanSyncEnabled: true,
                            requestID: requestID,
                            snippets: outcome.snippets
                        )
                        sendUnicast(reply, to: conn)
                        if outcome.didChange {
                            notifyScriptLibraryChanged(lanSyncEnabled: true, excluding: connId)
                        }
                    case .failure(let error):
                        sendUnicast(
                            StudioRemoteCommandResult(
                                action: StudioRemoteAction.syncScripts.rawValue,
                                ok: false,
                                error: error.localizedDescription,
                                requestID: requestID
                            ),
                            to: conn
                        )
                    }
                    return
                }
                guard let onSyncScripts else {
                    sendUnicast(
                        StudioRemoteCommandResult(
                            action: StudioRemoteAction.syncScripts.rawValue,
                            ok: false,
                            error: "Script sync bridge is unavailable.",
                            requestID: requestID
                        ),
                        to: conn
                    )
                    return
                }
                switch onSyncScripts(sanitized.scripts, connId) {
                case .success(let outcome):
                    let reply = StudioRemoteSyncPayload(
                        scripts: outcome.scripts,
                        serverTimestamp: Date(),
                        lanSyncEnabled: true,
                        requestID: requestID
                    )
                    sendUnicast(reply, to: conn)
                    if outcome.didChange {
                        notifyScriptLibraryChanged(lanSyncEnabled: true, excluding: connId)
                    }
                case .failure(let error):
                    sendUnicast(
                        StudioRemoteCommandResult(
                            action: StudioRemoteAction.syncScripts.rawValue,
                            ok: false,
                            error: error.localizedDescription,
                            requestID: requestID
                        ),
                        to: conn
                    )
                }
            }

        case .speakProducerCue:
            if let sanitized = self.evaluateProducerCueRequest(
                tier: scope.authTier,
                rawText: command.text,
                optInEnabled: NotchSettings.shared.allowDirectorSpokenCues,
                connectionID: connId
            ) {
                self.onSpeakProducerCue?(sanitized)
            }

        case .auth, .none:
            break
        }
    }

    private func sendUnicast<T: Encodable & Sendable>(
        _ payload: T,
        to conn: NWConnection,
        closeAfterSend: Bool = false
    ) {
        broadcastQueue.async {
            let encoder = StudioRemoteCodec.makeEncoder()
            guard let data = try? encoder.encode(payload) else {
                if closeAfterSend {
                    DispatchQueue.main.async { conn.cancel() }
                }
                return
            }
            let meta = NWProtocolWebSocket.Metadata(opcode: .text)
            let ctx = NWConnection.ContentContext(identifier: "ws", metadata: [meta])
            conn.send(content: data, contentContext: ctx, completion: .contentProcessed { [weak conn] error in
                guard let conn else { return }
                if error != nil {
                    DispatchQueue.main.async { conn.cancel() }
                    return
                }
                if closeAfterSend {
                    let closeMeta = NWProtocolWebSocket.Metadata(opcode: .close)
                    closeMeta.closeCode = .applicationCode(4401)
                    let closeCtx = NWConnection.ContentContext(
                        identifier: "ws-close",
                        isFinal: true,
                        metadata: [closeMeta]
                    )
                    conn.send(content: nil, contentContext: closeCtx, isComplete: true, completion: .contentProcessed { _ in
                        DispatchQueue.main.async { conn.cancel() }
                    })
                }
            })
        }
    }

    // MARK: - Helpers & Security

    private static func makeBonjourService(name: String, lanSyncEnabled: Bool) -> NWListener.Service {
        var txt = NWTXTRecord()
        txt[StudioBonjour.txtVersionKey] = StudioBonjour.protocolVersion
        txt[StudioBonjour.txtScriptsKey] = "1"
        txt[StudioBonjour.txtLANSyncKey] = lanSyncEnabled ? "1" : "0"
        return NWListener.Service(
            name: name,
            type: StudioBonjour.serviceType,
            domain: nil,
            txtRecord: txt
        )
    }

    private static func resolveComputerName() -> String {
        if let name = SCDynamicStoreCopyComputerName(nil, nil) as String?, !name.isEmpty {
            return name
        }
        let host = ProcessInfo.processInfo.hostName
        return host.isEmpty ? "Dante Mac" : host
    }

    static func isAllowedBrowserOrigin(_ origin: String, expectedHTTPPort: UInt16) -> Bool {
        guard let url = URL(string: origin),
              let scheme = url.scheme?.lowercased(),
              scheme == "http",
              let rawHost = url.host?.lowercased(),
              !rawHost.isEmpty else {
            return false
        }
        let port = url.port ?? 80
        guard port == Int(expectedHTTPPort) else { return false }

        // Strip IPv6 brackets if present
        let host = rawHost.hasPrefix("[") && rawHost.hasSuffix("]")
            ? String(rawHost.dropFirst().dropLast())
            : rawHost

        if host == "localhost" || host == "::1" {
            return true
        }
        if let localIP = BrowserServer.localIPAddress()?.lowercased(), host == localIP {
            return true
        }
        // Strict numeric IPv4 check prevents domain-prefix spoofing like "http://10.evil.com:7575".
        if let ipv4 = IPv4Address(host) {
            let octets = [UInt8](ipv4.rawValue)
            if octets.count == 4 {
                let a = octets[0]
                let b = octets[1]
                if a == 127 { return true }                       // 127.0.0.0/8 loopback
                if a == 10 { return true }                        // 10.0.0.0/8 RFC1918
                if a == 172 && (16...31).contains(b) { return true } // 172.16.0.0/12 RFC1918
                if a == 192 && b == 168 { return true }           // 192.168.0.0/16 RFC1918
                if a == 169 && b == 254 { return true }           // 169.254.0.0/16 link-local
            }
            return false
        }
        // Allow single-label Bonjour .local hostnames (e.g. "studio-mac.local")
        if host.hasSuffix(".local") {
            let label = String(host.dropLast(".local".count))
            let allowedChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-")
            return !label.isEmpty
                && !label.contains(".")
                && label.unicodeScalars.allSatisfy { allowedChars.contains($0) }
        }
        return false
    }

    private static func remoteHostIdentifier(for conn: NWConnection) -> String {
        switch conn.endpoint {
        case .hostPort(let host, _):
            return "\(host)"
        default:
            return "unknown"
        }
    }

    // MARK: - Token Generation

    private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for i in 0..<bytes.count {
                bytes[i] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func generatePairingCode() -> String {
        var rng = SystemRandomNumberGenerator()
        let code = UInt32.random(in: 0..<1_000_000, using: &rng)
        return String(format: "%06u", code)
    }

    // MARK: - Broadcasting & Keepalive

    private func startPingTimer() {
        pingTimer?.invalidate()
        pingTimer = Timer.scheduledTimer(withTimeInterval: 20.0, repeats: true) { [weak self] _ in
            self?.sendKeepalivePings()
        }
    }

    private func sendKeepalivePings() {
        let activeConnections = wsConnections.filter {
            let id = ObjectIdentifier($0)
            return authenticatedClients[id] != nil && !closingConnections.contains(id)
        }
        guard !activeConnections.isEmpty else { return }
        for conn in activeConnections {
            let connId = ObjectIdentifier(conn)
            let missed = (missedPongsByConnection[connId] ?? 0) + 1
            if missed > 2 {
                closingConnections.insert(connId)
                conn.cancel()
                cleanupWSConnection(conn)
                continue
            }
            missedPongsByConnection[connId] = missed
            let meta = NWProtocolWebSocket.Metadata(opcode: .ping)
            meta.setPongHandler(.main) { [weak self, weak conn] error in
                guard let self, let conn else { return }
                let id = ObjectIdentifier(conn)
                if error != nil {
                    self.closingConnections.insert(id)
                    conn.cancel()
                    self.cleanupWSConnection(conn)
                } else {
                    self.missedPongsByConnection[id] = 0
                }
            }
            let ctx = NWConnection.ContentContext(identifier: "ws-ping", metadata: [meta])
            broadcastQueue.async {
                conn.send(content: Data(), contentContext: ctx, completion: .contentProcessed { [weak self, weak conn] error in
                    if error != nil {
                        DispatchQueue.main.async {
                            guard let self, let conn else { return }
                            self.closingConnections.insert(ObjectIdentifier(conn))
                            conn.cancel()
                            self.cleanupWSConnection(conn)
                        }
                    }
                })
            }
        }
    }

    private func startBroadcasting() {
        broadcastTimer?.invalidate()
        broadcastTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.broadcastCurrentState()
        }
    }

    private func currentDirectorState() -> DirectorState {
        let (servicePageIndex, servicePageCount, serviceScriptTitle, serviceScriptID) = MainActor.assumeIsolated {
            (
                TextreamService.shared.currentPageIndex,
                TextreamService.shared.pages.count,
                TextreamService.shared.activeScriptTitle,
                TextreamService.shared.activeScriptID
            )
        }
        if !contentActive {
            return DirectorState(
                highlightedCharCount: 0,
                totalCharCount: 0,
                isActive: false,
                isDone: false,
                isListening: false,
                fontColor: "#ffffff",
                cueColor: "#ffffff",
                lastSpokenText: "",
                audioLevels: [],
                pageIndex: servicePageIndex,
                pageCount: servicePageCount,
                scriptTitle: serviceScriptTitle,
                scrollSpeed: NotchSettings.shared.scrollSpeed,
                activeScriptID: serviceScriptID
            )
        }

        let listeningMode = NotchSettings.shared.listeningMode
        let rawCharCount: Int
        let isListeningNow: Bool
        if listeningMode == .wordTracking {
            rawCharCount = speechRecognizer?.recognizedCharCount ?? 0
            isListeningNow = speechRecognizer?.isListening ?? false
        } else {
            rawCharCount = overlayContent?.liveEffectiveCharCount ?? (speechRecognizer?.recognizedCharCount ?? 0)
            isListeningNow = overlayContent?.isEffectivelyListening ?? (listeningMode == .classic)
        }
        let effective = min(rawCharCount, totalCharCount)
        let displayMode = NotchSettings.shared.displayMode
        let isTalkingPoints = displayMode == .talkingPoints
        let isPreRollActive = overlayContent?.isPreRollActive ?? false
        let isInlineEditing = overlayContent?.isInlineEditing ?? false
        let isDone = !isTalkingPoints && !isPreRollActive && !isInlineEditing
            && totalCharCount > 0 && effective >= totalCharCount

        var tpDisplayMode: String? = nil
        var tpCardIndex: Int? = nil
        var tpCardCount: Int? = nil
        var tpCardTitle: String? = nil
        var tpCardRemaining: Int? = nil
        var tpCardTarget: Int? = nil

        if isTalkingPoints {
            tpDisplayMode = displayMode.rawValue
            if let deck = overlayContent?.talkingPointsDeck, !deck.cards.isEmpty {
                let idx = max(0, min(overlayContent?.activeCardIndex ?? 0, deck.cards.count - 1))
                let card = deck.cards[idx]
                let elapsed = max(0, overlayContent?.cardElapsedSeconds ?? 0)
                tpCardIndex = idx
                tpCardCount = deck.cards.count
                tpCardTitle = card.headline
                tpCardTarget = card.targetDurationSeconds
                tpCardRemaining = card.targetDurationSeconds - elapsed
            }
        }

        let rawUTF16Boundary = parsedMarkup.utf16RawOffset(forPlainCharOffset: effective)
        let preRoll = (overlayContent?.preRollRemaining ?? 0) > 0 ? overlayContent?.preRollRemaining : nil

        return DirectorState(
            highlightedCharCount: effective,
            totalCharCount: totalCharCount,
            isActive: true,
            isDone: isDone,
            isListening: isListeningNow,
            fontColor: NotchSettings.shared.fontColorPreset.cssColor,
            cueColor: NotchSettings.shared.cueColorPreset.cssColor,
            lastSpokenText: speechRecognizer?.lastSpokenText ?? "",
            audioLevels: (speechRecognizer?.audioLevels ?? []).map { Double($0) },
            pageIndex: overlayContent?.currentPageIndex,
            pageCount: overlayContent?.pageCount,
            currentWPM: overlayContent?.livePaceWPM,
            paceDeltaSeconds: overlayContent?.livePaceDeltaSeconds,
            elapsedSeconds: overlayContent?.liveElapsedSeconds,
            retakeCount: speechRecognizer?.retakeCount,
            scriptTitle: overlayContent?.scriptTitle.isEmpty == false
                ? overlayContent?.scriptTitle
                : serviceScriptTitle,
            scrollSpeed: NotchSettings.shared.scrollSpeed,
            directorRawCharCount: rawUTF16Boundary,
            preRollRemaining: preRoll,
            activeScriptID: serviceScriptID,
            displayMode: tpDisplayMode,
            cardIndex: tpCardIndex,
            cardCount: tpCardCount,
            cardTitle: tpCardTitle,
            cardRemainingSeconds: tpCardRemaining,
            cardTargetSeconds: tpCardTarget
        )
    }

    private func sendCurrentState(to conn: NWConnection) {
        sendUnicast(currentDirectorState(), to: conn)
    }

    private func broadcastCurrentState() {
        guard contentActive, !wsConnections.isEmpty else { return }
        broadcast(currentDirectorState())
    }

    private func broadcastInactive() {
        broadcast(currentDirectorState())
    }

    private func broadcast(_ state: DirectorState) {
        guard !wsConnections.isEmpty, let data = try? stateEncoder.encode(state) else { return }

        // Skip broadcast if state hasn't changed
        if let last = lastBroadcastState, last == data { return }
        lastBroadcastState = data

        let connections = wsConnections.filter {
            let id = ObjectIdentifier($0)
            return authenticatedClients[id] != nil && !closingConnections.contains(id)
        }
        guard !connections.isEmpty else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "ws", metadata: [meta])

        broadcastQueue.async {
            for conn in connections {
                conn.send(content: data, contentContext: ctx, completion: .contentProcessed { [weak conn] error in
                    if error != nil {
                        DispatchQueue.main.async { conn?.cancel() }
                    }
                })
            }
        }
    }

    // MARK: - HTML Template

    static func generateHTML(wsPort: UInt16, authToken: String) -> String {
        """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
        <title>Dante Director Console</title>
        <style>
        :root{
          --chrome:#09090A;--canvas:#121213;--surface:#1A1A1B;--elevated:#222223;
          --border:rgba(255,255,255,0.09);--border-strong:rgba(255,255,255,0.16);
          --accent:#456AF6;--accent-text:#7B98FF;--accent-soft:rgba(69,106,246,0.22);
          --success:#22c55e;--danger:#ef4444;--text:#F4F4F5;--muted:rgba(255,255,255,0.62);
        }
        *{margin:0;padding:0;box-sizing:border-box}
        html,body{height:100%;overflow:hidden;background:var(--canvas);color:var(--text);
          font-family:-apple-system,BlinkMacSystemFont,'SF Pro Display','Helvetica Neue',system-ui,sans-serif}
        body{display:flex;flex-direction:column}

        /* Status bar */
        #status-bar{flex-shrink:0;padding:12px 20px;display:flex;align-items:center;gap:12px;
          border-bottom:1px solid var(--border);background:var(--chrome)}
        #status-dot{width:8px;height:8px;border-radius:50%;background:var(--danger);flex-shrink:0}
        #status-dot.connected{background:var(--success)}
        #status-dot.active{background:var(--accent-text);box-shadow:0 0 8px rgba(69,106,246,0.65);animation:pulse-dot 1.5s ease-in-out infinite}
        @keyframes pulse-dot{0%,100%{opacity:1}50%{opacity:0.45}}
        #status-text{font-size:13px;color:rgba(255,255,255,0.78);flex:1}
        #progress-text{font-size:13px;font-weight:600;color:var(--muted);
          font-variant-numeric:tabular-nums}

        /* Auth / disconnect banner */
        #auth-banner{display:none;padding:10px 20px;background:rgba(220,38,38,0.22);
          border-bottom:1px solid rgba(248,113,113,0.45);color:#fecaca;font-size:13px;font-weight:500}
        #auth-banner.show{display:block}

        /* Editor area */
        #editor-wrap{flex:1;overflow:hidden;position:relative;background:var(--canvas)}
        #editor-container{height:100%;overflow-y:auto;padding:24px 28px;
          -webkit-overflow-scrolling:touch}
        #editor-container::-webkit-scrollbar{display:none}

        /* Read portion (locked) */
        #read-text{color:rgba(255,255,255,0.42);font-size:18px;line-height:1.7;
          font-weight:500;white-space:pre-wrap;word-wrap:break-word;
          pointer-events:none;user-select:none}
        #read-text:empty{display:none}

        /* Editable portion */
        #edit-text{color:var(--text);font-size:18px;line-height:1.7;font-weight:500;
          white-space:pre-wrap;word-wrap:break-word;outline:none;
          min-height:60vh;caret-color:var(--accent-text)}
        #edit-text:empty::before{content:attr(data-placeholder);color:rgba(255,255,255,0.34)}

        /* Divider between read and edit */
        #read-divider{height:2px;background:linear-gradient(to right,var(--accent),transparent);
          margin:8px 0;border-radius:1px;display:none}
        #read-divider.visible{display:block}

        /* Transport strip (8 pre-rendered static SVG buttons) */
        #transport-bar{flex-shrink:0;padding:10px 20px;display:flex;align-items:center;
          flex-wrap:wrap;gap:8px;border-top:1px solid var(--border);background:var(--surface)}
        .t-btn{border:1px solid var(--border);border-radius:8px;padding:7px 11px;
          background:var(--elevated);color:var(--text);font-size:12px;font-weight:600;
          cursor:pointer;display:inline-flex;align-items:center;gap:5px;transition:background .12s ease,border-color .12s ease}
        .t-btn:hover:not(:disabled){background:#2A2A2D;border-color:var(--border-strong)}
        .t-btn:disabled{opacity:0.4;cursor:not-allowed}
        .t-btn svg{width:14px;height:14px;fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}

        /* Bottom controls */
        #controls{flex-shrink:0;padding:14px 20px;
          border-top:1px solid var(--border);
          display:flex;align-items:center;gap:12px;background:var(--chrome)}
        .ctrl-btn{border:none;border-radius:9px;padding:10px 20px;font-size:13.5px;
          font-weight:600;cursor:pointer;transition:all .15s ease;
          display:inline-flex;align-items:center;gap:8px}
        .ctrl-btn svg{width:14px;height:14px;fill:currentColor}
        #go-btn{background:var(--accent);color:#fff;box-shadow:0 2px 10px rgba(69,106,246,0.35)}
        #go-btn:hover{background:#3B5FEF}
        #go-btn:active{transform:scale(0.98)}
        #go-btn.running{background:#dc2626;box-shadow:0 2px 10px rgba(220,38,38,0.3)}
        #go-btn.running:hover{background:#b91c1c}
        #go-btn:disabled{opacity:0.4;cursor:not-allowed}

        /* Waveform */
        #waveform{display:flex;align-items:center;gap:1.5px;height:28px;flex:1;
          justify-content:flex-end}
        .wf{width:2.5px;background:rgba(255,255,255,.12);border-radius:1.5px;
          min-height:2px;transition:height .08s ease,background .12s ease;align-self:center}

        /* Mic indicator */
        #mic-indicator{width:34px;height:34px;border-radius:50%;border:1px solid var(--border);
          background:var(--surface);color:var(--muted);display:flex;align-items:center;
          justify-content:center;flex-shrink:0;transition:background .15s ease,border-color .15s ease,color .15s ease}
        #mic-indicator svg{width:15px;height:15px;fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}
        #mic-indicator.on{background:var(--accent-soft);border-color:rgba(123,152,255,0.45);color:var(--accent-text)}

        /* Done overlay */
        #done-overlay{display:none;position:fixed;inset:0;background:rgba(9,9,10,0.88);
          flex-direction:column;align-items:center;justify-content:center;gap:16px;z-index:100}
        #done-overlay.show{display:flex}
        #done-overlay .check{width:64px;height:64px;border-radius:50%;background:var(--success);
          display:flex;align-items:center;justify-content:center;
          font-size:32px;color:#fff;animation:pop .4s ease}
        #done-overlay .label{font-size:26px;font-weight:700;animation:fadeUp .4s ease .1s both}
        #done-overlay .reset-btn{margin-top:12px;background:var(--elevated);border:1px solid var(--border-strong);
          color:#fff;border-radius:9px;padding:10px 22px;
          font-size:13.5px;font-weight:600;cursor:pointer}
        @keyframes pop{0%{transform:scale(0);opacity:0}
          60%{transform:scale(1.15)}100%{transform:scale(1);opacity:1}}
        @keyframes fadeUp{0%{opacity:0;transform:translateY(8px)}
          100%{opacity:1;transform:translateY(0)}}

        @media(max-width:768px){
          #editor-container{padding:16px}
          #read-text,#edit-text{font-size:16px;line-height:1.6}
          #controls{padding:12px 16px}
          .ctrl-btn{padding:10px 18px;font-size:13px}
        }
        </style>
        </head>
        <body>

        <div id="status-bar">
          <div id="status-dot"></div>
          <div id="status-text">Connecting to Dante Director Console…</div>
          <div id="progress-text"></div>
        </div>
        <div id="auth-banner" role="alert"></div>

        <div id="editor-wrap">
          <div id="editor-container">
            <div id="read-text"></div>
            <div id="read-divider"></div>
            <div id="edit-text" contenteditable="true" data-placeholder="Type or paste your script here…" spellcheck="false"></div>
          </div>
        </div>

        <div id="transport-bar" aria-label="Teleprompter transport controls">
          <button id="btn-prev-page" class="t-btn" type="button" onclick="sendTransport('previousPage')" disabled>
            <svg viewBox="0 0 24 24" aria-hidden="true"><polyline points="15 18 9 12 15 6"/></svg><span>Prev Page</span>
          </button>
          <button id="btn-rewind" class="t-btn" type="button" onclick="sendTransport('rewindSentence')" disabled>
            <svg viewBox="0 0 24 24" aria-hidden="true"><polyline points="1 4 1 10 7 10"/><path d="M3.51 15a9 9 0 1 0 2.13-9.36L1 10"/></svg><span>Rewind</span>
          </button>
          <button id="btn-pause" class="t-btn" type="button" onclick="sendTransport('pause')" disabled>
            <svg viewBox="0 0 24 24" aria-hidden="true"><rect x="6" y="4" width="4" height="16"/><rect x="14" y="4" width="4" height="16"/></svg><span>Pause</span>
          </button>
          <button id="btn-resume" class="t-btn" type="button" onclick="sendTransport('resume')" disabled>
            <svg viewBox="0 0 24 24" aria-hidden="true"><polygon points="5 3 19 12 5 21 5 3"/></svg><span>Resume</span>
          </button>
          <button id="btn-next-page" class="t-btn" type="button" onclick="sendTransport('nextPage')" disabled>
            <svg viewBox="0 0 24 24" aria-hidden="true"><polyline points="9 18 15 12 9 6"/></svg><span>Next Page</span>
          </button>
          <button id="btn-slower" class="t-btn" type="button" onclick="sendSpeed(-0.5)" disabled>
            <svg viewBox="0 0 24 24" aria-hidden="true"><line x1="5" y1="12" x2="19" y2="12"/></svg><span>Slower</span>
          </button>
          <button id="btn-faster" class="t-btn" type="button" onclick="sendSpeed(0.5)" disabled>
            <svg viewBox="0 0 24 24" aria-hidden="true"><line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/></svg><span>Faster</span>
          </button>
          <button id="btn-marker" class="t-btn" type="button" onclick="sendMarker()" disabled>
            <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 15s1-1 4-1 5 2 8 2 4-1 4-1V3s-1 1-4 1-5-2-8-2-4 1-4 1z"/><line x1="4" y1="22" x2="4" y2="15"/></svg><span>Marker</span>
          </button>
        </div>

        <div id="controls">
          <button id="go-btn" class="ctrl-btn" type="button" onclick="toggleGo()">▶ Start Prompter</button>
          <div id="waveform"></div>
          <div id="mic-indicator" aria-label="Microphone status"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 2a3 3 0 0 0-3 3v7a3 3 0 0 0 6 0V5a3 3 0 0 0-3-3z"/><path d="M19 10v2a7 7 0 0 1-14 0v-2"/><line x1="12" y1="19" x2="12" y2="22"/></svg></div>
        </div>

        <div id="done-overlay">
          <div class="check">✓</div>
          <div class="label">Done!</div>
          <button class="reset-btn" type="button" onclick="resetAll()">New Script</button>
        </div>

        <script>
        const WSP=\(wsPort),host=location.hostname,AUTH_TOKEN='\(authToken)';
        const BACKOFF_MS=[1500,3000,6000,10000];
        let ws,rt,isActive=false,isRunning=false,isAuthed=false,stopReconnect=false,retryIdx=0,lastReadCount=0,lockedReadText='';

        function setTransportDisabled(disabled,pageCount){
          const ids=['btn-prev-page','btn-rewind','btn-pause','btn-resume','btn-next-page','btn-slower','btn-faster','btn-marker'];
          const multiPage=typeof pageCount==='number'?pageCount>1:false;
          for(let i=0;i<ids.length;i++){
            const el=document.getElementById(ids[i]);
            if(!el)continue;
            if(ids[i]==='btn-prev-page'||ids[i]==='btn-next-page'){
              el.disabled=disabled||!multiPage;
            }else{
              el.disabled=disabled;
            }
          }
        }

        function showAuthError(msg){
          stopReconnect=true;
          clearTimeout(rt);
          const banner=document.getElementById('auth-banner');
          banner.textContent=msg;
          banner.classList.add('show');
          document.getElementById('status-dot').className='';
          document.getElementById('status-text').textContent='Authentication rejected';
          setTransportDisabled(true);
        }

        /* ---- connection ---- */
        function connect(){
          if(stopReconnect)return;
          isAuthed=false;
          ws=new WebSocket('ws://'+host+':'+WSP);
          ws.onopen=()=>{clearTimeout(rt);
            document.getElementById('status-text').textContent='Authenticating…';
            ws.send(JSON.stringify({type:'auth',text:AUTH_TOKEN}));};
          ws.onmessage=e=>{try{
            const m=JSON.parse(e.data);
            if(!m||typeof m!=='object')return;
            if(m.messageType==='commandResult'){
              if(m.ok===false&&m.action==='auth'){
                showAuthError('Session token expired or rejected. Reload from Dante Settings -> Connections -> Director Console.');
                try{ws.close()}catch(_){}
              }
              return;
            }
            if(m.messageType&&m.messageType!=='state')return;
            if(!isAuthed){
              isAuthed=true;
              retryIdx=0;
              document.getElementById('auth-banner').classList.remove('show');
              document.getElementById('status-dot').className='connected';
              document.getElementById('status-text').textContent='Connected';
            }
            handleState(m);
          }catch(x){console.error(x)}};
          ws.onclose=ev=>{
            isAuthed=false;
            setTransportDisabled(true);
            if(ev&&(ev.code===4401||ev.code===4409)){
              showAuthError('Session expired or rejected. Reload from Dante Director Console settings.');
              return;
            }
            if(stopReconnect)return;
            document.getElementById('status-dot').className='';
            const delay=BACKOFF_MS[Math.min(retryIdx,BACKOFF_MS.length-1)];
            retryIdx=Math.min(retryIdx+1,BACKOFF_MS.length-1);
            document.getElementById('status-text').textContent='Reconnecting in '+Math.round(delay/1000)+'s…';
            rt=setTimeout(connect,delay);};
          ws.onerror=()=>{try{ws.close()}catch(_){}};
        }

        function send(obj){
          if(ws&&ws.readyState===1)ws.send(JSON.stringify(obj));
        }

        function sendTransport(type){
          if(!isAuthed||!isActive)return;
          send({type:type});
        }

        function sendSpeed(delta){
          if(!isAuthed||!isActive)return;
          send({type:'adjustSpeed',delta:delta});
        }

        function sendMarker(){
          if(!isAuthed||!isActive)return;
          send({type:'dropMarker',label:'Director Marker'});
        }

        /* ---- state handler ---- */
        function handleState(s){
          const doneEl=document.getElementById('done-overlay');

          if(!s.isActive){
            isActive=false;
            isRunning=false;
            updateGoButton();
            setTransportDisabled(true);
            document.getElementById('status-dot').className='connected';
            document.getElementById('progress-text').textContent='';
            return;
          }

          if(s.isDone){
            doneEl.classList.add('show');
            isRunning=false;
            updateGoButton();
            setTransportDisabled(true);
            return;
          }
          doneEl.classList.remove('show');

          isActive=true;
          isRunning=true;
          updateGoButton();
          setTransportDisabled(false,s.pageCount||1);

          document.getElementById('status-dot').className='active';

          if(s.preRollRemaining&&s.preRollRemaining>0){
            document.getElementById('progress-text').textContent='Starting in '+s.preRollRemaining+'…';
          }else{
            const pct=s.totalCharCount>0?Math.round(s.highlightedCharCount/s.totalCharCount*100):0;
            document.getElementById('progress-text').textContent=pct+'%';
          }

          const rawReadPos=s.directorRawCharCount!=null?s.directorRawCharCount:s.highlightedCharCount;
          lastReadCount=rawReadPos;
          updateReadBoundary(rawReadPos);

          const wf=document.getElementById('waveform'),
                lv=s.audioLevels||[];
          while(wf.children.length<lv.length){
            const b=document.createElement('div');b.className='wf';wf.appendChild(b)}
          for(let i=0;i<wf.children.length;i++){
            const l=i<lv.length?lv[i]:0;
            wf.children[i].style.height=Math.max(2,l*28)+'px';
            wf.children[i].style.background=l>0.05?'rgba(250,204,21,0.7)':'rgba(255,255,255,0.1)';
          }

          document.getElementById('mic-indicator').className=s.isListening?'on':'';
        }

        /* ---- read boundary ---- */
        function normalizeDirectorText(text){
          return text.replace(/\\r\\n?/g,'\\n')
            .replace(/[^\\S\\n]+/g,' ')
            .replace(/ *\\n(?:[^\\S\\n]*\\n)* */g,'\\n')
            .trim();
        }
        function getText(el){
          return el.innerText||el.textContent||'';
        }
        function getFullText(){
          const editEl=document.getElementById('edit-text');
          return normalizeDirectorText(lockedReadText+getText(editEl));
        }

        function updateReadBoundary(charCount){
          if(charCount<=0)return;
          const fullText=getFullText();
          if(charCount>fullText.length)charCount=fullText.length;

          const readPart=fullText.substring(0,charCount);
          const editPart=fullText.substring(charCount);

          const readEl=document.getElementById('read-text');
          const editEl=document.getElementById('edit-text');
          const divider=document.getElementById('read-divider');

          lockedReadText=readPart;
          readEl.textContent=readPart;
          divider.classList.toggle('visible',readPart.length>0);

          if(editEl.textContent!==editPart){
            editEl.textContent=editPart;
          }
        }

        /* ---- start/stop ---- */
        function toggleGo(){
          if(isRunning){
            send({type:'stop'});
            isRunning=false;
            updateGoButton();
          } else {
            const fullText=getFullText();
            if(!fullText.trim())return;
            send({type:'setText',text:fullText});
            isRunning=true;
            updateGoButton();
          }
        }

        function updateGoButton(){
          const btn=document.getElementById('go-btn');
          if(isRunning){
            btn.textContent='⏹ Stop Prompter';
            btn.classList.add('running');
          } else {
            btn.textContent='▶ Start Prompter';
            btn.classList.remove('running');
          }
        }

        /* ---- live edit ---- */
        let editDebounce=null;
        document.getElementById('edit-text').addEventListener('input',function(){
          if(!isRunning)return;
          clearTimeout(editDebounce);
          editDebounce=setTimeout(()=>{
            const fullText=getFullText();
            send({type:'updateText',text:fullText,readCharCount:lastReadCount});
          },300);
        });

        /* ---- reset ---- */
        function resetAll(){
          document.getElementById('done-overlay').classList.remove('show');
          document.getElementById('read-text').textContent='';
          document.getElementById('edit-text').textContent='';
          document.getElementById('read-divider').classList.remove('visible');
          document.getElementById('progress-text').textContent='';
          isRunning=false;
          isActive=false;
          lastReadCount=0;
          lockedReadText='';
          updateGoButton();
          setTransportDisabled(true);
        }

        const wfInit=document.getElementById('waveform');
        for(let i=0;i<20;i++){const b=document.createElement('div');
          b.className='wf';b.style.height='2px';wfInit.appendChild(b)}

        connect();
        </script>
        </body>
        </html>
        """
    }
}

#if BENCHMARK
extension DirectorServer {
    /// Cost of one 100 ms broadcast tick's JSON encode (benchmarks/PLAN.md #7).
    static func benchEncodeCost(words: [String], totalCharCount: Int) -> (ns: UInt64, bytes: Int) {
        var bytes = 0
        let ns = Bench.measure(iterations: 20) {
            let state = DirectorState(
                highlightedCharCount: totalCharCount / 2, totalCharCount: totalCharCount,
                isActive: true, isDone: false, isListening: true, fontColor: "#ffffff", cueColor: "#ffffff",
                lastSpokenText: "", audioLevels: Array(repeating: 0.5, count: 30)
            )
            bytes = (try? JSONEncoder().encode(state))?.count ?? 0
        }
        return (ns, bytes)
    }
}
#endif
