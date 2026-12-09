//
//  BrowserServer.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 8.02.2026.
//

import AppKit
import Foundation
import Network
import Security

// MARK: - Browser State

struct BrowserCueCard: Codable, Equatable, Sendable {
    let index: Int
    let sectionTitle: String?
    let headline: String
    let subBullets: [String]
    let stageCues: [String]
    let targetDurationSeconds: Int
}

/// Broadcast every 100 ms. `words` is only sent to connections that don't have the
/// current script yet (new connections, or after the script changes); the page keeps
/// the last words it received. Re-sending them every tick cost a full-script encode and
/// 4 MB/s per client on a 50k-word script.
struct BrowserErgonomics: Codable, Equatable {
    let marginPercent: Double
    let lineSpacingMultiplier: Double
    let eyeLineStyle: String
    let emphasisColor: String
}

struct BrowserState: Codable {
    var words: [String]?
    var paragraphBreaks: [Int]? = nil
    let highlightedCharCount: Int
    let totalCharCount: Int
    let audioLevels: [Double]
    let isListening: Bool
    let isDone: Bool
    let fontColor: String
    let cueColor: String
    let hasNextPage: Bool
    let isActive: Bool
    let highlightWords: Bool
    let lastSpokenText: String
    var emphasizedWordIndices: [Int]? = nil
    var ergonomics: BrowserErgonomics? = nil
    var preRollRemaining: Int? = nil
    var preRollTotal: Int? = nil
    var wordsRevision: Int? = nil
    var displayMode: String? = nil
    var cueCards: [BrowserCueCard]? = nil
    var activeCardIndex: Int? = nil
    var cardElapsedSeconds: Int? = nil

    init(
        words: [String]?,
        highlightedCharCount: Int,
        totalCharCount: Int,
        audioLevels: [Double],
        isListening: Bool,
        isDone: Bool,
        fontColor: String,
        cueColor: String,
        hasNextPage: Bool,
        isActive: Bool,
        highlightWords: Bool,
        lastSpokenText: String,
        emphasizedWordIndices: [Int]? = nil,
        ergonomics: BrowserErgonomics? = nil,
        preRollRemaining: Int? = nil,
        preRollTotal: Int? = nil,
        wordsRevision: Int? = nil,
        displayMode: String? = nil,
        cueCards: [BrowserCueCard]? = nil,
        activeCardIndex: Int? = nil,
        cardElapsedSeconds: Int? = nil
    ) {
        self.words = words
        self.highlightedCharCount = highlightedCharCount
        self.totalCharCount = totalCharCount
        self.audioLevels = audioLevels
        self.isListening = isListening
        self.isDone = isDone
        self.fontColor = fontColor
        self.cueColor = cueColor
        self.hasNextPage = hasNextPage
        self.isActive = isActive
        self.highlightWords = highlightWords
        self.lastSpokenText = lastSpokenText
        self.emphasizedWordIndices = emphasizedWordIndices
        self.ergonomics = ergonomics
        self.preRollRemaining = preRollRemaining
        self.preRollTotal = preRollTotal
        self.wordsRevision = wordsRevision
        self.displayMode = displayMode
        self.cueCards = cueCards
        self.activeCardIndex = activeCardIndex
        self.cardElapsedSeconds = cardElapsedSeconds
    }
}

// MARK: - Browser Server

class BrowserServer {
    private var httpListener: NWListener?
    private var wsListener: NWListener?
    private var wsConnections: [NWConnection] = []
    /// Connections that haven't received the current script's words yet.
    private var needsWords: Set<ObjectIdentifier> = []
    /// Last words-free payload sent, so unchanged ticks are skipped.
    private var lastBroadcast: Data?
    private var lastSentErgonomics: BrowserErgonomics?
    private var broadcastTimer: Timer?

    // Content state
    private var words: [String] = []
    private var emphasizedWordIndices: [Int] = []
    private var paragraphBreaks: [Int] = []
    private var totalCharCount: Int = 0
    private var hasNextPage: Bool = false
    private weak var speechRecognizer: SpeechRecognizer?
    private weak var overlayContent: OverlayContent?
    private var timerWordProgress: Double = 0
    private var contentActive: Bool = false
    private var isHolding: (() -> Bool)?
    private var wordsRevision: Int = 0
    private var lastSentDisplayMode: PrompterDisplayMode = .teleprompter
    private var lastSentDeckRevision: Int = -1

    var httpPort: UInt16 { NotchSettings.shared.browserServerPort }
    var wsPort: UInt16 { httpPort < UInt16.max ? httpPort + 1 : httpPort }
    var isRunning: Bool { httpListener != nil && wsListener != nil }
    var connectedClients: Int { authenticatedConnections.count }
    private(set) var lastBindError: String? = nil
    private(set) var isLocalNetworkDenied: Bool = false
    private(set) var authToken: String = ""

    private var activeHTTPConnections: [ObjectIdentifier: NWConnection] = [:]
    private var authenticatedConnections: Set<ObjectIdentifier> = []
    private var closingConnections: Set<ObjectIdentifier> = []
    private var missedPongCounts: [ObjectIdentifier: Int] = [:]
    private var wsPingTimer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    private var lastPathStatus: NWPath.Status?

    deinit {
        broadcastTimer?.invalidate()
        wsPingTimer?.invalidate()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        pathMonitor?.cancel()
        httpListener?.cancel()
        wsListener?.cancel()
        for conn in activeHTTPConnections.values { conn.cancel() }
        for conn in wsConnections { conn.cancel() }
    }

    // MARK: - Lifecycle

    func start() {
        guard httpPort < UInt16.max else {
            lastBindError = "Browser Monitor port \(httpPort) cannot reserve WebSocket port \(httpPort) + 1."
            return
        }
        stop()
        lastBindError = nil
        isLocalNetworkDenied = false
        authToken = Self.generateToken()
        startHTTPListener()
        startWSListener()
        startWSPingReaper()
        installWakeAndNetworkObservers()
    }

    func stop() {
        broadcastTimer?.invalidate()
        broadcastTimer = nil
        wsPingTimer?.invalidate()
        wsPingTimer = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathStatus = nil

        httpListener?.cancel()
        httpListener = nil
        wsListener?.cancel()
        wsListener = nil

        for conn in activeHTTPConnections.values { conn.cancel() }
        activeHTTPConnections.removeAll()
        for conn in wsConnections { conn.cancel() }
        wsConnections.removeAll()
        authenticatedConnections.removeAll()
        closingConnections.removeAll()
        missedPongCounts.removeAll()
        needsWords.removeAll()
        authToken = ""
        lastBroadcast = nil
        overlayContent = nil
        contentActive = false
        lastSentErgonomics = nil
        isHolding = nil
    }

    /// Re-binds dropped listeners after macOS sleep/wake or network transitions without
    /// rotating `authToken` or clearing an active teleprompter take.
    private func restartListenersPreservingSession() {
        guard NotchSettings.shared.browserServerEnabled,
              lastBindError == nil,
              !isLocalNetworkDenied,
              httpPort < UInt16.max else {
            return
        }
        if authToken.isEmpty {
            authToken = Self.generateToken()
        }
        if httpListener == nil {
            startHTTPListener()
        }
        if wsListener == nil {
            startWSListener()
        }
        if wsPingTimer == nil && wsListener != nil {
            startWSPingReaper()
        }
    }

    // MARK: - Content Management

    func showContent(
        speechRecognizer: SpeechRecognizer,
        words: [String],
        totalCharCount: Int,
        paragraphBreakBeforeWordIndices: Set<Int> = [],
        hasNextPage: Bool,
        emphasizedWordIndices: [Int] = [],
        overlayContent: OverlayContent? = nil,
        isHolding: (() -> Bool)? = nil
    ) {
        self.speechRecognizer = speechRecognizer
        self.overlayContent = overlayContent
        self.words = words
        self.emphasizedWordIndices = emphasizedWordIndices
        self.paragraphBreaks = paragraphBreakBeforeWordIndices.sorted()
        self.totalCharCount = totalCharCount
        self.hasNextPage = hasNextPage
        self.timerWordProgress = 0
        self.isHolding = isHolding
        self.contentActive = true
        self.wordsRevision &+= 1
        self.lastSentDisplayMode = NotchSettings.shared.displayMode
        self.lastSentDeckRevision = overlayContent?.talkingPointsDeckRevision ?? -1
        resendWordsToAll()
        startBroadcasting()
    }

    func updateContent(
        words: [String],
        totalCharCount: Int,
        paragraphBreakBeforeWordIndices: Set<Int> = [],
        hasNextPage: Bool,
        emphasizedWordIndices: [Int] = []
    ) {
        self.words = words
        self.paragraphBreaks = paragraphBreakBeforeWordIndices.sorted()
        self.emphasizedWordIndices = emphasizedWordIndices
        self.totalCharCount = totalCharCount
        self.hasNextPage = hasNextPage
        self.timerWordProgress = 0
        self.wordsRevision &+= 1
        resendWordsToAll()
    }

    /// Updates script words in place (for mid-take inline edits and live Director edits)
    /// without resetting `timerWordProgress` to zero.
    func updateContentPreservingProgress(
        words: [String],
        totalCharCount: Int,
        paragraphBreakBeforeWordIndices: Set<Int> = [],
        hasNextPage: Bool,
        wordProgress: Double,
        emphasizedWordIndices: [Int] = []
    ) {
        self.words = words
        self.paragraphBreaks = paragraphBreakBeforeWordIndices.sorted()
        self.totalCharCount = totalCharCount
        self.hasNextPage = hasNextPage
        self.emphasizedWordIndices = emphasizedWordIndices
        self.timerWordProgress = max(0, min(wordProgress, Double(words.count)))
        self.wordsRevision &+= 1
        resendWordsToAll()
        if contentActive {
            broadcastCurrentState()
        }
    }

    /// Forces all connected browser clients to receive fresh words / cueCards on the next tick.
    func invalidateScriptPayload() {
        wordsRevision &+= 1
        resendWordsToAll()
        if contentActive {
            broadcastCurrentState()
        }
    }

    private func resendWordsToAll() {
        needsWords = Set(wsConnections.map(ObjectIdentifier.init))
        lastBroadcast = nil
        lastSentErgonomics = nil
    }

    func hideContent() {
        contentActive = false
        isHolding = nil
        overlayContent = nil
        broadcastTimer?.invalidate()
        broadcastTimer = nil
        broadcastInactive()
    }

    // MARK: - HTTP Server

    private static let maxHTTPConnections = 16
    private static let httpIdleTimeoutSeconds: TimeInterval = 3.0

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

    private func startHTTPListener() {
        guard let port = NWEndpoint.Port(rawValue: httpPort) else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener: NWListener
        do {
            listener = try NWListener(using: params, on: port)
        } catch {
            lastBindError = "Could not bind Browser Monitor HTTP port \(httpPort): \(error.localizedDescription)"
            return
        }
        httpListener = listener

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.httpListener === listener else { return }
            switch state {
            case .ready:
                self.isLocalNetworkDenied = false
            case .failed(let err):
                self.lastBindError = err.localizedDescription
                if case .posix(let code) = err, code == .EACCES || code == .EPERM {
                    self.isLocalNetworkDenied = true
                }
                self.httpListener = nil
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleHTTPConnection(conn)
        }
        listener.start(queue: .main)
    }

    private func handleHTTPConnection(_ conn: NWConnection) {
        if activeHTTPConnections.count >= Self.maxHTTPConnections {
            conn.cancel()
            return
        }
        let connID = ObjectIdentifier(conn)
        activeHTTPConnections[connID] = conn

        let timeoutWork = DispatchWorkItem { [weak self, weak conn] in
            guard let self, let conn else { return }
            self.activeHTTPConnections.removeValue(forKey: ObjectIdentifier(conn))
            conn.cancel()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.httpIdleTimeoutSeconds, execute: timeoutWork)

        conn.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state {
                timeoutWork.cancel()
                self?.activeHTTPConnections.removeValue(forKey: connID)
            } else if case .failed = state {
                timeoutWork.cancel()
                self?.activeHTTPConnections.removeValue(forKey: connID)
            }
        }
        conn.start(queue: .main)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, error in
            timeoutWork.cancel()
            guard let self else { conn.cancel(); return }
            guard error == nil, !self.authToken.isEmpty else {
                self.activeHTTPConnections.removeValue(forKey: connID)
                conn.cancel()
                return
            }

            let response: Data
            switch DirectorServer.validateHTTPRequest(data, expectedHTTPPort: self.httpPort) {
            case .serveIndex:
                response = self.buildHTTPResponse()
            case .noContent:
                response = DirectorServer.buildEmptyHTTPResponse(status: "204 No Content")
            case .forbidden:
                response = DirectorServer.buildEmptyHTTPResponse(status: "403 Forbidden")
            case .methodNotAllowed:
                response = DirectorServer.buildEmptyHTTPResponse(status: "405 Method Not Allowed", extraHeaders: "Allow: GET\r\n")
            case .notFound:
                response = DirectorServer.buildEmptyHTTPResponse(status: "404 Not Found")
            }
            conn.send(content: response, completion: .contentProcessed { [weak self] _ in
                self?.activeHTTPConnections.removeValue(forKey: connID)
                conn.cancel()
            })
        }
    }

    private func buildHTTPResponse() -> Data {
        let html = Self.generateHTML(wsPort: wsPort, authToken: authToken)
        let body = Data(html.utf8)
        let csp = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src ws:; img-src 'self' data:; frame-ancestors 'none'"
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nContent-Security-Policy: \(csp)\r\nReferrer-Policy: no-referrer\r\nX-Frame-Options: DENY\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
        return Data(header.utf8) + body
    }

    // MARK: - WebSocket Server

    private static let maxAuthenticatedConnections = 16
    private static let maxUnauthenticatedConnections = 4
    private static let wsAuthTimeoutSeconds: TimeInterval = 3.0
    private static let maxWebSocketMessageBytes = 64 * 1024

    private func startWSListener() {
        guard let port = NWEndpoint.Port(rawValue: wsPort) else { return }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 15
        tcpOptions.keepaliveInterval = 5
        tcpOptions.keepaliveCount = 3

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.maximumMessageSize = Self.maxWebSocketMessageBytes
        wsOptions.autoReplyPing = true

        let expectedHTTPPort = httpPort
        wsOptions.setClientRequestHandler(.main) { _, headers in
            if let origin = headers.first(where: { $0.name.caseInsensitiveCompare("Origin") == .orderedSame })?.value {
                guard DirectorServer.isAllowedBrowserOrigin(origin, expectedHTTPPort: expectedHTTPPort) else {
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
            lastBindError = "Could not bind Browser Monitor WebSocket port \(wsPort): \(error.localizedDescription)"
            return
        }
        wsListener = listener

        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, self.wsListener === listener else { return }
            switch state {
            case .ready:
                self.isLocalNetworkDenied = false
            case .failed(let err):
                self.lastBindError = err.localizedDescription
                if case .posix(let code) = err, code == .EACCES || code == .EPERM {
                    self.isLocalNetworkDenied = true
                }
                self.wsListener = nil
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleWSConnection(conn)
        }
        listener.start(queue: .main)
    }

    private func handleWSConnection(_ conn: NWConnection) {
        let unauthCount = wsConnections.filter { !authenticatedConnections.contains(ObjectIdentifier($0)) }.count
        guard !authToken.isEmpty,
              authenticatedConnections.count < Self.maxAuthenticatedConnections,
              unauthCount < Self.maxUnauthenticatedConnections else {
            conn.cancel()
            return
        }
        let connID = ObjectIdentifier(conn)
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.wsConnections.removeAll { $0 === conn }
                self?.authenticatedConnections.remove(connID)
                self?.closingConnections.remove(connID)
                self?.missedPongCounts.removeValue(forKey: connID)
                self?.needsWords.remove(connID)
            default: break
            }
        }
        wsConnections.append(conn)
        conn.start(queue: .main)
        receiveWSMessage(conn)

        // Close unauthenticated sockets promptly to prevent slot exhaustion.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.wsAuthTimeoutSeconds) { [weak self, weak conn] in
            guard let self, let conn else { return }
            if !self.authenticatedConnections.contains(connID) {
                self.closingConnections.insert(connID)
                conn.cancel()
            }
        }
    }

    private func rejectBrowserAuthAndClose(_ conn: NWConnection) {
        let connID = ObjectIdentifier(conn)
        guard !closingConnections.contains(connID) else { return }
        closingConnections.insert(connID)
        let payload = Data("{\"type\":\"authError\"}".utf8)
        let textMeta = NWProtocolWebSocket.Metadata(opcode: .text)
        let textCtx = NWConnection.ContentContext(identifier: "ws-auth-error", metadata: [textMeta])
        conn.send(content: payload, contentContext: textCtx, completion: .contentProcessed { [weak conn] _ in
            guard let conn else { return }
            let closeMeta = NWProtocolWebSocket.Metadata(opcode: .close)
            closeMeta.closeCode = .applicationCode(4401)
            let closeCtx = NWConnection.ContentContext(identifier: "ws-close", isFinal: true, metadata: [closeMeta])
            conn.send(content: nil, contentContext: closeCtx, isComplete: true, completion: .contentProcessed { _ in
                DispatchQueue.main.async { conn.cancel() }
            })
        })
    }

    private func receiveWSMessage(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] data, context, isComplete, error in
            guard let self else { conn.cancel(); return }
            let connID = ObjectIdentifier(conn)
            let wsMeta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata

            if wsMeta?.opcode == .ping || wsMeta?.opcode == .pong {
                if wsMeta?.opcode == .pong {
                    self.missedPongCounts[connID] = 0
                }
                if !self.closingConnections.contains(connID) {
                    self.receiveWSMessage(conn)
                }
                return
            }

            if error != nil
                || context?.isFinal == true
                || wsMeta?.opcode == .close
                || (data == nil && isComplete) {
                self.closingConnections.insert(connID)
                conn.cancel()
                return
            }

            if !self.authenticatedConnections.contains(connID) {
                guard let data,
                      !data.isEmpty,
                      isComplete,
                      data.count <= StudioBonjour.maxPreAuthFrameBytes,
                      !self.authToken.isEmpty else {
                    self.rejectBrowserAuthAndClose(conn)
                    return
                }
                struct BrowserAuthMessage: Decodable {
                    let type: String?
                    let token: String?
                }
                if let msg = try? JSONDecoder().decode(BrowserAuthMessage.self, from: data),
                   msg.type == "auth",
                   let candidate = msg.token,
                   StudioRemoteSecurity.constantTimeEquals(candidate, self.authToken) {
                    self.authenticatedConnections.insert(connID)
                    self.needsWords.insert(connID)
                    self.missedPongCounts[connID] = 0
                    if self.contentActive {
                        self.broadcastCurrentState()
                    } else {
                        self.broadcastInactive()
                    }
                } else {
                    self.rejectBrowserAuthAndClose(conn)
                    return
                }
            }
            if !self.closingConnections.contains(connID) {
                self.receiveWSMessage(conn)
            }
        }
    }

    private func startWSPingReaper() {
        wsPingTimer?.invalidate()
        wsPingTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            for conn in self.wsConnections {
                let connID = ObjectIdentifier(conn)
                guard !self.closingConnections.contains(connID) else { continue }
                let missed = (self.missedPongCounts[connID] ?? 0) + 1
                if missed > 2 {
                    self.closingConnections.insert(connID)
                    conn.cancel()
                    continue
                }
                self.missedPongCounts[connID] = missed
                let pingMeta = NWProtocolWebSocket.Metadata(opcode: .ping)
                pingMeta.setPongHandler(.main) { [weak self, weak conn] err in
                    guard let self, let conn else { return }
                    if err != nil {
                        conn.cancel()
                    } else {
                        self.missedPongCounts[ObjectIdentifier(conn)] = 0
                    }
                }
                let ctx = NWConnection.ContentContext(identifier: "ws-ping", metadata: [pingMeta])
                conn.send(content: Data(), contentContext: ctx, completion: .contentProcessed { [weak conn] err in
                    if err != nil {
                        DispatchQueue.main.async { conn?.cancel() }
                    }
                })
            }
        }
    }

    private func installWakeAndNetworkObservers() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, NotchSettings.shared.browserServerEnabled else { return }
            if !self.isRunning {
                self.restartListenersPreservingSession()
            }
        }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                guard let self, NotchSettings.shared.browserServerEnabled else { return }
                let previous = self.lastPathStatus
                self.lastPathStatus = path.status
                if path.status == .satisfied && (previous == .unsatisfied || !self.isRunning) {
                    self.restartListenersPreservingSession()
                }
            }
        }
        monitor.start(queue: DispatchQueue.global(qos: .utility))
        pathMonitor = monitor
    }

    // MARK: - Broadcasting

    private func startBroadcasting() {
        broadcastTimer?.invalidate()
        broadcastTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.broadcastCurrentState()
        }
    }

    /// Pure timer-progression helper so pre-roll, classic-pause, inline-edit, and Talking Points gating can be unit-tested directly.
    static func nextTimerWordProgress(
        current: Double,
        mode: ListeningMode,
        scrollSpeed: Double,
        tickInterval: Double = 0.1,
        scrollDone: Bool,
        isPreRollActive: Bool,
        isClassicPaused: Bool,
        isListening: Bool,
        isSpeaking: Bool,
        isInlineEditing: Bool = false,
        isTalkingPoints: Bool = false
    ) -> Double {
        guard !scrollDone, !isPreRollActive, !isInlineEditing, !isTalkingPoints else { return current }
        switch mode {
        case .wordTracking:
            return current
        case .classic:
            return isClassicPaused ? current : current + scrollSpeed * tickInterval
        case .silencePaused:
            return (isListening && isSpeaking) ? current + scrollSpeed * tickInterval : current
        }
    }

    private func broadcastCurrentState() {
        guard contentActive, !wsConnections.isEmpty else { return }

        let displayMode = NotchSettings.shared.displayMode
        let isTalkingPoints = displayMode == .talkingPoints
        let currentDeckRevision = overlayContent?.talkingPointsDeckRevision ?? -1
        if displayMode != lastSentDisplayMode || currentDeckRevision != lastSentDeckRevision {
            lastSentDisplayMode = displayMode
            lastSentDeckRevision = currentDeckRevision
            wordsRevision &+= 1
            resendWordsToAll()
        }

        let holding = isHolding?() ?? false
        let isPreRollActive = overlayContent?.isPreRollActive ?? false
        let isClassicPaused = overlayContent?.isClassicPaused ?? false
        let isInlineEditing = overlayContent?.isInlineEditing ?? false
        let preRollRemaining = isPreRollActive ? overlayContent?.preRollRemaining : nil
        let preRollTotal = isPreRollActive ? overlayContent?.preRollTotal : nil
        let effectivelyHolding = holding || isPreRollActive

        let charCount: Int
        let mode = NotchSettings.shared.listeningMode
        // Check if scroll already reached the end, to stop advancing the timer
        let scrollDone = totalCharCount > 0 && charOffsetForWordProgress(timerWordProgress) >= totalCharCount
        switch mode {
        case .wordTracking:
            charCount = effectivelyHolding ? 0 : (speechRecognizer?.recognizedCharCount ?? 0)
        case .classic, .silencePaused:
            timerWordProgress = Self.nextTimerWordProgress(
                current: timerWordProgress,
                mode: mode,
                scrollSpeed: NotchSettings.shared.scrollSpeed,
                scrollDone: scrollDone,
                isPreRollActive: effectivelyHolding,
                isClassicPaused: isClassicPaused,
                isListening: speechRecognizer?.isListening ?? false,
                isSpeaking: speechRecognizer?.isSpeaking ?? false,
                isInlineEditing: isInlineEditing,
                isTalkingPoints: isTalkingPoints
            )
            charCount = charOffsetForWordProgress(timerWordProgress)
        }

        let effective = min(charCount, totalCharCount)
        let rawDone = totalCharCount > 0 && effective >= totalCharCount
        // Suppress Done in Talking Points, inline edit, pre-roll, or classic/silence-paused last page.
        let isDone = !effectivelyHolding && !isInlineEditing && !isTalkingPoints
            && rawDone && (mode == .wordTracking || hasNextPage)

        let highlightWords = mode == .wordTracking

        let settings = NotchSettings.shared
        let currentErgonomics = BrowserErgonomics(
            marginPercent: settings.readingMarginPercent,
            lineSpacingMultiplier: settings.lineSpacingMultiplier,
            eyeLineStyle: settings.eyeLineIndicatorStyle.rawValue,
            emphasisColor: settings.emphasisColorPreset.cssHex(
                isDarkSurface: true,
                primaryColorRawValue: settings.fontColorPreset.rawValue
            )
        )
        let ergonomicsChanged = currentErgonomics != lastSentErgonomics

        let state = BrowserState(
            words: nil,
            highlightedCharCount: effective,
            totalCharCount: totalCharCount,
            audioLevels: effectivelyHolding ? [] : (speechRecognizer?.audioLevels ?? []).map { Double($0) },
            isListening: !effectivelyHolding && (speechRecognizer?.isListening ?? false),
            isDone: isDone,
            fontColor: settings.fontColorPreset.cssColor,
            cueColor: settings.cueColorPreset.cssColor,
            hasNextPage: hasNextPage,
            isActive: true,
            highlightWords: highlightWords,
            lastSpokenText: effectivelyHolding ? "" : (speechRecognizer?.lastSpokenText ?? ""),
            emphasizedWordIndices: nil,
            ergonomics: ergonomicsChanged ? currentErgonomics : nil,
            preRollRemaining: preRollRemaining,
            preRollTotal: preRollTotal,
            displayMode: isTalkingPoints ? displayMode.rawValue : nil,
            activeCardIndex: isTalkingPoints ? (overlayContent?.activeCardIndex ?? 0) : nil,
            cardElapsedSeconds: isTalkingPoints ? (overlayContent?.cardElapsedSeconds ?? 0) : nil
        )
        broadcast(state, currentErgonomics: currentErgonomics)
    }

    private func broadcastInactive() {
        let state = BrowserState(
            words: nil, highlightedCharCount: 0, totalCharCount: 0,
            audioLevels: [], isListening: false, isDone: false,
            fontColor: "#ffffff", cueColor: "#ffffff", hasNextPage: false, isActive: false,
            highlightWords: true, lastSpokenText: ""
        )
        broadcast(state, currentErgonomics: nil)
    }

    private func broadcast(_ state: BrowserState, currentErgonomics: BrowserErgonomics?) {
        let authed = wsConnections.filter { authenticatedConnections.contains(ObjectIdentifier($0)) }
        guard !authed.isEmpty, let data = try? JSONEncoder().encode(state) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "ws", metadata: [meta])

        // Connections without the current script get words + emphasis + ergonomics once.
        let fresh = authed.filter { needsWords.contains(ObjectIdentifier($0)) }
        if !fresh.isEmpty, state.isActive {
            var full = state
            full.words = words
            full.wordsRevision = wordsRevision
            full.emphasizedWordIndices = emphasizedWordIndices
            full.ergonomics = currentErgonomics
            full.paragraphBreaks = paragraphBreaks
            if state.displayMode == PrompterDisplayMode.talkingPoints.rawValue,
               let deck = overlayContent?.talkingPointsDeck {
                full.cueCards = deck.cards.map { card in
                    BrowserCueCard(
                        index: card.index,
                        sectionTitle: card.sectionTitle,
                        headline: card.headline,
                        subBullets: card.subBullets.map(\.displayText),
                        stageCues: card.stageCues,
                        targetDurationSeconds: card.targetDurationSeconds
                    )
                }
            }
            if let fullData = try? JSONEncoder().encode(full) {
                for conn in fresh { conn.send(content: fullData, contentContext: ctx, completion: .idempotent) }
                needsWords.subtract(fresh.map(ObjectIdentifier.init))
            }
        }

        if let currentErgonomics {
            lastSentErgonomics = currentErgonomics
        }

        // Everyone else: only when something changed.
        guard data != lastBroadcast else { return }
        lastBroadcast = data
        for conn in authed where !fresh.contains(where: { $0 === conn }) || !state.isActive {
            conn.send(content: data, contentContext: ctx, completion: .idempotent)
        }
    }

    // MARK: - Helpers

    private func charOffsetForWordProgress(_ progress: Double) -> Int {
        let wholeWord = Int(progress)
        let frac = progress - Double(wholeWord)
        var offset = 0
        for i in 0..<min(wholeWord, words.count) {
            offset += words[i].count + 1
        }
        if wholeWord < words.count {
            offset += Int(Double(words[wholeWord].count) * frac)
        }
        return min(offset, totalCharCount)
    }

    static func localIPAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var preferred: String?
        var fallback: String?

        for ptr in sequence(first: firstAddr, next: { $0.pointee.ifa_next }) {
            let addr = ptr.pointee
            guard addr.ifa_addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: addr.ifa_name)

            var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(
                addr.ifa_addr, socklen_t(addr.ifa_addr.pointee.sa_len),
                &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST
            ) == 0 else { continue }
            let ip = String(cString: hostname)
            guard ip != "127.0.0.1" else { continue }

            if name == "en0" || name == "en1" {
                preferred = ip
            } else if fallback == nil {
                fallback = ip
            }
        }
        return preferred ?? fallback
    }

    // MARK: - HTML Template

    static func generateHTML(wsPort: UInt16, authToken: String = "") -> String {
        """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
        <title>Dante Browser Monitor</title>
        <style>
        *{margin:0;padding:0;box-sizing:border-box}
        #disconnect-banner{position:fixed;top:14px;left:50%;transform:translate(-50%,-180%);opacity:0;
          pointer-events:none;z-index:200;padding:8px 14px;border-radius:999px;
          background:rgba(185,28,28,.92);color:#fff;font-size:13px;font-weight:600;
          border:1px solid rgba(254,202,202,.4);will-change:transform,opacity;
          transition:transform .2s ease,opacity .2s ease}
        #disconnect-banner.show{transform:translate(-50%,0);opacity:1}
        :root{
          --accent:#456AF6;
          --accent-soft:rgba(69,106,246,.22);
          --accent-text:#7B98FF;
          --surface:rgba(26,26,27,.88);
          --surface-strong:rgba(34,34,35,.95);
          --border:rgba(255,255,255,.11);
          --text:#F4F4F5;
          --muted:rgba(255,255,255,.62);
          --success:#34D399;
          --warning:#FBBF24;
        }
        html,body{height:100%;overflow:hidden;background:#09090A;color:#fff;
          font-family:-apple-system,BlinkMacSystemFont,'SF Pro Display','Helvetica Neue',system-ui,sans-serif}
        body{display:flex;flex-direction:column}

        /* Waiting */
        #waiting{flex:1;display:flex;flex-direction:column;align-items:center;
          justify-content:center;gap:16px}
        #waiting .icon{width:56px;height:56px;border-radius:16px;background:var(--accent-soft);
          border:1px solid rgba(123,152,255,.28);color:var(--accent-text);display:flex;
          align-items:center;justify-content:center}
        #waiting .icon svg{width:28px;height:28px;fill:none;stroke:currentColor;stroke-width:1.8;stroke-linecap:round;stroke-linejoin:round}
        #waiting .title{font-size:20px;font-weight:600;color:rgba(255,255,255,.78);
          animation:pulse 2s ease-in-out infinite}
        #waiting .sub{font-size:14px;color:rgba(255,255,255,.45);text-align:center;
          max-width:340px;line-height:1.5}
        #waiting .url{font-size:12px;color:rgba(255,255,255,.32);margin-top:8px;
          font-family:ui-monospace,monospace}
        @keyframes pulse{0%,100%{opacity:.65}50%{opacity:1}}

        /* Main */
        #main{display:none;flex-direction:column;height:100%;position:relative}
        #main.preroll-active #prompter-wrap,#main.preroll-active #talking-points{opacity:.28;transition:opacity .2s ease}
        @media(prefers-reduced-motion:reduce){
          #prompter-wrap,#talking-points,#main.preroll-active #prompter-wrap,#main.preroll-active #talking-points{transition:none}
        }
        #talking-points{display:none;flex:1;flex-direction:column;padding:72px max(40px,8%) 16px;overflow-y:auto;gap:16px;transition:opacity .2s ease}
        #talking-points::-webkit-scrollbar{display:none}
        #tp-header{display:flex;align-items:center;gap:12px;flex-wrap:wrap}
        #tp-section{font-size:16px;font-weight:700;padding:4px 12px;border-radius:999px;background:rgba(255,255,255,.12);color:rgba(255,255,255,.85)}
        #tp-counter{font-size:16px;font-weight:700;font-variant-numeric:tabular-nums;color:rgba(255,255,255,.65)}
        #tp-timer{margin-left:auto;font-size:18px;font-weight:700;font-variant-numeric:tabular-nums;padding:4px 12px;border-radius:999px;background:var(--accent-soft);color:var(--accent-text)}
        #tp-timer.warn{background:rgba(245,158,11,.24);color:#fbbf24}
        #tp-timer.over{background:rgba(239,68,68,.26);color:#f87171}
        #tp-bar-track{height:6px;border-radius:999px;background:rgba(255,255,255,.14);overflow:hidden;flex-shrink:0}
        #tp-bar-fill{height:100%;width:0%;border-radius:999px;background:var(--accent);transition:width 1s linear,background .2s ease}
        #tp-bar-fill.warn{background:#fbbf24}
        #tp-bar-fill.over{background:#f87171}
        #tp-headline{font-size:clamp(36px,calc(100vw / 16),76px);font-weight:700;line-height:1.25;color:#fff}
        #tp-cues{display:flex;flex-wrap:wrap;gap:8px}
        .tp-cue{font-size:18px;font-weight:600;padding:4px 12px;border-radius:999px;background:rgba(250,204,21,.16);color:#facc15}
        #tp-bullets{list-style:none;display:flex;flex-direction:column;gap:10px;padding:0;margin:0}
        .tp-bullet{font-size:clamp(22px,calc(100vw / 28),40px);font-weight:500;line-height:1.35;color:rgba(255,255,255,.86);display:flex;gap:12px}
        .tp-bullet-dot{color:var(--accent-text);font-weight:700;flex-shrink:0}
        #tp-next{margin-top:auto;padding-top:12px;font-size:18px;color:rgba(255,255,255,.45);display:none;gap:8px;align-items:baseline}
        #tp-next-label{font-weight:700;text-transform:uppercase;letter-spacing:.08em;font-size:13px}
        #preroll{display:none;position:absolute;inset:0;z-index:5;pointer-events:none;
          flex-direction:column;align-items:center;justify-content:center;gap:14px;
          background:rgba(0,0,0,.42);backdrop-filter:blur(6px)}
        #preroll.show{display:flex}
        #preroll .eyebrow{font-size:16px;font-weight:700;letter-spacing:.22em;
          text-transform:uppercase;color:rgba(255,255,255,.72)}
        #preroll .num{font-size:clamp(84px,16vw,180px);font-weight:800;line-height:1;
          font-variant-numeric:tabular-nums;color:#facc15}

        /* Prompter with fade mask & camera safe-zone overlay */
        #prompter-wrap{flex:1;position:relative;overflow:hidden;transition:opacity .2s ease}
        #prompter-wrap::before,#prompter-wrap::after{
          content:'';position:absolute;left:0;right:0;z-index:2;pointer-events:none}
        #prompter-wrap::before{top:0;height:6%;
          background:linear-gradient(to bottom,#000,transparent)}
        #prompter-wrap::after{bottom:0;height:6%;
          background:linear-gradient(to top,#000,transparent)}
        #prompter{height:100%;overflow-y:auto;overflow-x:hidden;
          padding:64px max(40px,8%) 24px;
          -webkit-overflow-scrolling:touch;scroll-behavior:smooth;
          transition:padding .18s ease}
        #prompter::-webkit-scrollbar{display:none}

        /* Text: match ExternalDisplayView font sizing: max(48, min(96, width/14)) */
        #text-container{
          font-size:clamp(48px,calc(100vw / 14),96px);
          font-weight:600;line-height:1.38;font-stretch:normal;
          overflow-wrap:break-word;word-break:break-word;
          max-width:100%;margin:0 auto;
          transition:font-size .18s ease,line-height .18s ease,max-width .18s ease}
        #text-container.sf-centered{text-align:center}
        .para{margin-bottom:var(--para-gap,0.72em);transition:margin-bottom .18s ease}
        .para:last-child{margin-bottom:0!important}
        .w{display:inline;transition:color .12s ease}
        .w.ann{font-style:italic}

        /* Camera / Lens Viewing-Area Boundary Overlay */
        #safe-zone-guide{display:none;position:absolute;inset:0;z-index:4;pointer-events:none}
        #safe-zone-guide.visible{display:block}
        #safe-zone-box{position:absolute;border:1px dashed rgba(69,106,246,.55);
          border-radius:12px;
          box-shadow:0 0 0 9999px rgba(0,0,0,.34);
          transition:left .18s ease,top .18s ease,width .18s ease,height .18s ease,border-color .18s ease}
        #safe-zone-box.overflowing{border-color:rgba(251,191,36,.72)}
        .sz-corner{position:absolute;width:18px;height:18px;border-color:#456AF6;border-style:solid;border-width:0}
        #safe-zone-box.overflowing .sz-corner{border-color:#FBBF24}
        .sz-tl{top:-1px;left:-1px;border-top-width:2.5px;border-left-width:2.5px;border-top-left-radius:12px}
        .sz-tr{top:-1px;right:-1px;border-top-width:2.5px;border-right-width:2.5px;border-top-right-radius:12px}
        .sz-bl{bottom:-1px;left:-1px;border-bottom-width:2.5px;border-left-width:2.5px;border-bottom-left-radius:12px}
        .sz-br{bottom:-1px;right:-1px;border-bottom-width:2.5px;border-right-width:2.5px;border-bottom-right-radius:12px}
        #safe-zone-badge{position:absolute;top:-12px;left:50%;transform:translateX(-50%);
          display:inline-flex;align-items:center;gap:6px;padding:3px 10px;
          border-radius:999px;background:rgba(10,10,14,.92);
          border:1px solid rgba(69,106,246,.5);
          font:600 11px/1.2 ui-monospace,SFMono-Regular,Menlo,monospace;
          color:rgba(255,255,255,.94);white-space:nowrap}
        #safe-zone-dot{width:6px;height:6px;border-radius:50%;background:#456AF6}
        #safe-zone-box.overflowing #safe-zone-dot{background:#FBBF24}
        #safe-zone-crosshair{display:none;position:absolute;left:50%;top:50%;
          transform:translate(-50%,-50%);font-size:18px;color:rgba(69,106,246,.45);line-height:1}
        #safe-zone-box.dslr #safe-zone-crosshair{display:block}

        /* Bottom bar — matches ExternalDisplayView layout */
        #bar{flex-shrink:0;padding:10px max(40px,8%) 28px;
          display:flex;align-items:center;gap:16px;position:relative;z-index:5}
        #waveform{width:220px;height:30px;display:flex;align-items:center;gap:1.5px}
        .wf{width:3px;background:rgba(255,255,255,.15);border-radius:1.5px;
          min-height:3px;transition:height .08s ease,background .12s ease;align-self:center}
        #spoken{font-size:16px;font-weight:500;color:rgba(255,255,255,.5);
          flex:1;overflow:hidden;white-space:nowrap;text-overflow:ellipsis;
          direction:rtl;text-align:left}
        #mic-btn{width:38px;height:38px;border-radius:50%;
          background:rgba(255,255,255,.15);display:flex;align-items:center;
          justify-content:center;flex-shrink:0}
        #mic-dot{width:10px;height:10px;border-radius:50%;
          background:#facc15;opacity:0;transition:opacity .2s}
        #mic-dot.on{opacity:1}

        /* Top non-interrupting HUD bar — stays unflipped when mirroring */
        #hud-bar{position:fixed;top:12px;left:12px;right:12px;z-index:20;
          display:flex;align-items:center;justify-content:space-between;gap:8px;
          pointer-events:none}
        .hud-group{display:flex;align-items:center;gap:6px;padding:4px 6px;
          border-radius:999px;background:var(--surface);border:1px solid var(--border);
          backdrop-filter:blur(12px);pointer-events:auto;flex-wrap:wrap}
        .hud-btn{height:30px;padding:0 11px;border-radius:999px;border:1px solid transparent;
          background:rgba(255,255,255,.08);color:rgba(255,255,255,.86);
          display:inline-flex;align-items:center;justify-content:center;gap:5px;
          font:600 12px/1 inherit;cursor:pointer;-webkit-tap-highlight-color:transparent;
          transition:background .16s ease,color .16s ease,border-color .16s ease;white-space:nowrap}
        .hud-btn:hover{background:rgba(255,255,255,.16);color:#fff}
        .hud-btn.primary{background:var(--accent);color:#fff}
        .hud-btn.primary:hover{background:#5778ff}
        .hud-btn.active{background:var(--accent-soft);color:var(--accent-text);border-color:rgba(69,106,246,.45)}
        #mirror-btn.on{background:rgba(250,204,21,.22);color:#facc15;border-color:rgba(250,204,21,.4)}
        #font-size-indicator{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;
          color:var(--accent-text);background:var(--accent-soft);
          border:1px solid rgba(69,106,246,.35)}

        /* Smart Fit Control Drawer — non-interrupting floating card */
        #smart-panel{display:none;position:fixed;top:56px;left:12px;z-index:25;
          width:min(368px,calc(100vw - 24px));max-height:calc(100vh - 76px);
          overflow-y:auto;padding:16px;border-radius:16px;
          background:var(--surface-strong);border:1px solid var(--border);
          backdrop-filter:blur(18px);box-shadow:0 20px 50px rgba(0,0,0,.6);
          color:var(--text)}
        #smart-panel.open{display:block}
        .sp-head{display:flex;align-items:center;justify-content:space-between;margin-bottom:12px}
        .sp-title{font-size:14px;font-weight:700;display:flex;align-items:center;gap:8px}
        .sp-badge{font:600 11px/1 ui-monospace,monospace;padding:4px 8px;border-radius:999px;
          background:var(--accent-soft);color:var(--accent-text)}
        .sp-close{width:28px;height:28px;border-radius:50%;border:0;
          background:rgba(255,255,255,.1);color:#fff;cursor:pointer;font-size:14px}
        .sp-actions{display:grid;grid-template-columns:1.25fr 1fr 1fr auto;gap:6px;margin-bottom:12px}
        .sp-section{padding-top:11px;margin-top:11px;border-top:1px solid rgba(255,255,255,.09)}
        .sp-row{display:flex;align-items:center;justify-content:space-between;gap:8px;margin-bottom:6px;
          font-size:12px;color:var(--muted)}
        .sp-row strong{color:var(--text);font-family:ui-monospace,monospace;font-size:11.5px}
        .sp-slider{width:100%;accent-color:var(--accent);cursor:pointer;height:6px;margin-bottom:8px}
        .sp-select{width:100%;padding:8px 10px;border-radius:9px;
          background:rgba(255,255,255,.08);color:#fff;border:1px solid var(--border);
          font:500 12.5px/1.2 inherit;margin-bottom:10px}
        .sp-select option{background:#151519;color:#fff}
        .sp-stages{display:flex;flex-wrap:wrap;gap:5px;margin-top:6px}
        .stage-pill{font:600 10.5px/1 inherit;padding:4px 8px;border-radius:999px;
          background:rgba(255,255,255,.06);color:rgba(255,255,255,.45);
          border:1px solid rgba(255,255,255,.08)}
        .stage-pill.active{background:var(--accent-soft);color:var(--accent-text);
          border-color:rgba(69,106,246,.5)}
        .sp-toggle{display:flex;align-items:center;justify-content:space-between;
          padding:6px 0;font-size:12.5px;color:var(--text);cursor:pointer}
        .sp-toggle input{width:16px;height:16px;accent-color:var(--accent);cursor:pointer}
        #smart-status-badge{font:600 11px/1.2 ui-monospace,monospace;
          padding:3px 8px;border-radius:999px;background:rgba(52,211,153,.16);color:var(--success)}
        #smart-status-badge.warn{background:rgba(251,191,36,.16);color:var(--warning)}

        /* Live Preview Modal — Portrait & Landscape Teleprompter Preview */
        #preview-modal{display:none;position:fixed;inset:0;z-index:35;
          background:rgba(0,0,0,.74);backdrop-filter:blur(10px);
          align-items:center;justify-content:center;padding:20px}
        #preview-modal.open{display:flex}
        #preview-card{width:min(760px,100%);max-height:92vh;overflow-y:auto;
          background:var(--surface-strong);border:1px solid var(--border);
          border-radius:18px;padding:18px;display:flex;flex-direction:column;gap:14px;
          box-shadow:0 24px 64px rgba(0,0,0,.7)}
        .pv-head{display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap}
        .pv-title{font-size:15px;font-weight:700}
        .pv-controls{display:flex;align-items:center;gap:6px;flex-wrap:wrap}
        #preview-stage-wrap{display:flex;align-items:center;justify-content:center;
          min-height:280px;padding:12px;border-radius:14px;
          background:rgba(255,255,255,.03);border:1px solid rgba(255,255,255,.07)}
        #preview-device{position:relative;background:#050508;border-radius:14px;
          border:2px solid rgba(255,255,255,.16);overflow:hidden;
          transition:width .2s ease,height .2s ease}
        #preview-device.landscape{width:540px;height:304px;max-width:100%}
        #preview-device.portrait{width:228px;height:390px}
        #preview-lens-dot{position:absolute;top:7px;left:50%;transform:translateX(-50%);
          width:8px;height:8px;border-radius:50%;background:rgba(255,255,255,.28);
          border:1.5px solid var(--accent);z-index:6}
        #preview-device.dslr #preview-lens-dot{top:50%;transform:translate(-50%,-50%)}
        #preview-safe-box{position:absolute;border:1.5px dashed rgba(69,106,246,.75);
          border-radius:8px;z-index:5;pointer-events:none;
          transition:left .18s ease,top .18s ease,width .18s ease,height .18s ease}
        #preview-text-area{position:absolute;overflow:hidden;color:#fff;font-weight:600;
          text-align:center;overflow-wrap:break-word;word-break:break-word;
          transition:all .18s ease}
        #preview-device.mirrored #preview-text-area{transform:scaleX(-1)}
        .pv-footer{display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap}
        .pv-metrics{display:flex;align-items:center;gap:8px;flex-wrap:wrap;
          font:600 11.5px/1 ui-monospace,monospace;color:var(--muted)}
        .pv-metrics span{padding:4px 8px;border-radius:6px;background:rgba(255,255,255,.06);color:var(--text)}

        /* Flip the reading surface for teleprompter glass. */
        body.mirrored #waiting,body.mirrored #main,body.mirrored #done{
          transform:scaleX(-1)}

        /* Done */
        #done{display:none;flex-direction:column;align-items:center;
          justify-content:center;height:100%;gap:12px}
        #done .check{width:64px;height:64px;border-radius:50%;background:#22c55e;
          display:flex;align-items:center;justify-content:center;
          font-size:32px;color:#fff;animation:pop .4s ease}
        #done .label{font-size:32px;font-weight:700;color:#fff;
          animation:fadeUp .4s ease .1s both}
        @keyframes pop{0%{transform:scale(0);opacity:0}
          60%{transform:scale(1.15)}100%{transform:scale(1);opacity:1}}
        @keyframes fadeUp{0%{opacity:0;transform:translateY(8px)}
          100%{opacity:1;transform:translateY(0)}}

        @media(max-width:768px){
          #prompter{padding:64px 5% 18px}
          #bar{padding:10px 5% 18px}
          #waveform{width:130px;height:26px}
          #text-container{font-size:clamp(26px,calc(100vw / 10),56px)}
          .hud-btn{padding:0 8px;font-size:11px;height:28px}
          .hud-btn .hide-sm{display:none}
        }
        @media(prefers-reduced-motion:reduce){
          *,*::before,*::after{transition:none!important;animation:none!important;scroll-behavior:auto!important}
        }
        </style>
        </head>
        <body>
        <div id="disconnect-banner" role="status" aria-live="polite">Reconnecting to Dante…</div>

        <div id="hud-bar" role="toolbar" aria-label="Teleprompter Smart Text Fit controls">
          <div class="hud-group">
            <button id="smart-fit-btn" class="hud-btn primary" type="button" title="Automatically fit text within camera viewing area">Fit Text</button>
            <button id="smart-compress-btn" class="hud-btn" type="button" title="Compress text footprint">− <span class="hide-sm">Compress</span></button>
            <button id="smart-expand-btn" class="hud-btn" type="button" title="Expand text footprint">+ <span class="hide-sm">Expand</span></button>
            <button id="font-size-indicator" class="hud-btn" type="button" title="Current font size — click for Smart Fit controls">48px</button>
            <button id="smart-reset-btn" class="hud-btn" type="button" title="Reset Smart Text Fit formatting">Reset</button>
            <button id="smart-panel-btn" class="hud-btn" type="button" aria-expanded="false" aria-controls="smart-panel">Lens &amp; Fit</button>
            <button id="smart-preview-btn" class="hud-btn" type="button">Preview</button>
          </div>
          <div class="hud-group">
            <button id="fullscreen-btn" class="hud-btn" type="button" title="Toggle fullscreen">⛶ <span class="hide-sm">Fullscreen</span></button>
            <button id="mirror-btn" class="hud-btn" type="button" aria-pressed="false" title="Mirror for teleprompter glass">
              <span class="glyph" aria-hidden="true">⇄</span>
              <span class="label hide-sm">Mirror</span>
            </button>
          </div>
        </div>

        <aside id="smart-panel" role="dialog" aria-label="Smart Text Fit settings">
          <div class="sp-head">
            <div class="sp-title">Smart Text Fit <span class="sp-badge" id="panel-font-badge">48px</span></div>
            <button class="sp-close" id="smart-panel-close" type="button" aria-label="Close Smart Text Fit panel">✕</button>
          </div>

          <div class="sp-actions">
            <button id="panel-fit-btn" class="hud-btn primary" type="button">Fit Text</button>
            <button id="panel-compress-btn" class="hud-btn" type="button">Compress</button>
            <button id="panel-expand-btn" class="hud-btn" type="button">Expand</button>
            <button id="panel-reset-btn" class="hud-btn" type="button">Reset</button>
          </div>

          <div class="sp-row">
            <span>Compress ↔ Expand</span>
            <strong id="smart-adj-readout">0%</strong>
            <span id="smart-status-badge">Balanced</span>
          </div>
          <input id="smart-slider" class="sp-slider" type="range" min="-100" max="100" step="1" value="0" aria-label="Text compression and expansion">

          <div class="sp-stages" aria-label="Optimization priority order">
            <span class="stage-pill" id="stage-line">1. Line Spacing</span>
            <span class="stage-pill" id="stage-para">2. Paragraph</span>
            <span class="stage-pill" id="stage-width">3. Width &amp; Margins</span>
            <span class="stage-pill" id="stage-font">4. Font Size</span>
          </div>

          <div class="sp-section">
            <div class="sp-row"><span>Camera / Teleprompter Lens Setup</span></div>
            <select id="lens-preset-select" class="sp-select" aria-label="Camera or teleprompter setup">
              <option value="smartphone">Smartphone · 6.1–6.9" Front Lens</option>
              <option value="tablet">Tablet · 11–13" Rig</option>
              <option value="laptopNotch">Laptop / Notch · 14–16"</option>
              <option value="externalMonitor" selected>External Monitor · 24–32" Webcam</option>
              <option value="dslrMirrorless">DSLR / Mirrorless · Beamsplitter</option>
              <option value="custom">Custom Lens Safe Zone</option>
            </select>

            <div class="sp-row"><span>Horizontal Safe Zone</span><strong id="safe-width-val">62%</strong></div>
            <input id="safe-width-slider" class="sp-slider" type="range" min="30" max="96" step="1" value="62" aria-label="Horizontal safe zone width">

            <div class="sp-row"><span>Vertical Safe Zone</span><strong id="safe-height-val">52%</strong></div>
            <input id="safe-height-slider" class="sp-slider" type="range" min="25" max="94" step="1" value="52" aria-label="Vertical safe zone height">

            <div class="sp-row"><span>Lens Vertical Offset</span><strong id="safe-voffset-val">-14%</strong></div>
            <input id="safe-voffset-slider" class="sp-slider" type="range" min="-35" max="35" step="1" value="-14" aria-label="Lens vertical offset">
          </div>

          <div class="sp-section">
            <label class="sp-toggle">
              <span>Automatic fitting</span>
              <input id="smart-autofit-toggle" type="checkbox">
            </label>
            <label class="sp-toggle">
              <span>Viewing-area boundary overlay</span>
              <input id="smart-guide-toggle" type="checkbox" checked>
            </label>
          </div>
        </aside>

        <div id="preview-modal" role="dialog" aria-modal="true" aria-label="Live Teleprompter Preview">
          <div id="preview-card">
            <div class="pv-head">
              <div class="pv-title">Live Teleprompter Preview</div>
              <div class="pv-controls">
                <button id="preview-landscape-btn" class="hud-btn active" type="button">Landscape</button>
                <button id="preview-portrait-btn" class="hud-btn" type="button">Portrait</button>
                <button id="preview-mirror-btn" class="hud-btn" type="button">Mirror</button>
                <button id="preview-close-btn" class="sp-close" type="button" aria-label="Close live preview">✕</button>
              </div>
            </div>
            <div id="preview-stage-wrap">
              <div id="preview-device" class="landscape">
                <div id="preview-lens-dot" aria-hidden="true"></div>
                <div id="preview-safe-box" aria-hidden="true"></div>
                <div id="preview-text-area"></div>
              </div>
            </div>
            <div class="pv-footer">
              <div class="pv-metrics">
                <span id="pv-font-metric">Font: 48px</span>
                <span id="pv-line-metric">Line: 1.38×</span>
                <span id="pv-zone-metric">Safe Zone: 62×52%</span>
                <span id="pv-fit-metric">Fits Lens Zone</span>
              </div>
              <div class="pv-controls">
                <button id="pv-fit-btn" class="hud-btn primary" type="button">Fit Text</button>
                <button id="pv-compress-btn" class="hud-btn" type="button">Compress</button>
                <button id="pv-expand-btn" class="hud-btn" type="button">Expand</button>
                <button id="pv-reset-btn" class="hud-btn" type="button">Reset</button>
              </div>
            </div>
          </div>
        </div>

        <div id="waiting">
          <div class="icon" aria-hidden="true"><svg viewBox="0 0 24 24"><path d="M4.9 19.1C1 15.2 1 8.8 4.9 4.9"/><path d="M7.8 16.2c-2.3-2.3-2.3-6.1 0-8.5"/><circle cx="12" cy="12" r="2"/><path d="M16.2 7.8c2.3 2.3 2.3 6.1 0 8.5"/><path d="M19.1 4.9C23 8.8 23 15.1 19.1 19"/></svg></div>
          <div class="title">Waiting for Dante…</div>
          <div class="sub">Start reading in Dante for Creators to see your teleprompter here</div>
          <div class="url" id="conn-status">Connecting…</div>
        </div>

        <div id="main">
          <div id="prompter-wrap">
            <div id="safe-zone-guide" aria-hidden="true">
              <div id="safe-zone-box">
                <span class="sz-corner sz-tl"></span>
                <span class="sz-corner sz-tr"></span>
                <span class="sz-corner sz-bl"></span>
                <span class="sz-corner sz-br"></span>
                <div id="safe-zone-badge"><span id="safe-zone-dot"></span><span id="safe-zone-label">Monitor · 48px</span></div>
                <div id="safe-zone-crosshair">+</div>
              </div>
            </div>
            <div id="prompter"><div id="text-container"></div></div>
          </div>
          <div id="talking-points" aria-live="polite">
            <div id="tp-header">
              <span id="tp-section" style="display:none"></span>
              <span id="tp-counter"></span>
              <span id="tp-timer"></span>
            </div>
            <div id="tp-bar-track"><div id="tp-bar-fill"></div></div>
            <div id="tp-headline"></div>
            <div id="tp-cues"></div>
            <ul id="tp-bullets"></ul>
            <div id="tp-next"><span id="tp-next-label">Up next</span><span id="tp-next-text"></span></div>
          </div>
          <div id="preroll" role="status" aria-live="polite">
            <div class="eyebrow">GET READY</div>
            <div class="num" id="preroll-num">3</div>
          </div>
          <div id="bar">
            <div id="waveform"></div>
            <div id="spoken"></div>
            <div id="mic-btn"><div id="mic-dot"></div></div>
          </div>
        </div>

        <div id="done">
          <div class="check">✓</div>
          <div class="label">Done!</div>
        </div>

        <script>
        const WSP=\(wsPort),host=location.hostname,AUTH_TOKEN='\(authToken)';
        const BROWSER_BACKOFF_MS=[1500,3000,6000,10000];
        let browserRetryIdx=0,hasConnectedOnce=false,browserAuthed=false,browserStopReconnect=false;
        const MIRROR_KEY='dante.remote.mirror';
        const SMART_FIT_KEY='dante.remote.smartFit.v1';
        let ws,rt,prevWordKey='',prevWordsRev=-1,curWords=[],curParagraphBreaks=[],curBreaksKey='',curWordNodes=[],curCards=[],prevCardRenderKey='',scrollTgt=null,mirrored=false,resizeRaf=0;

        /* ---- Smart Text Fit Engine (exact parity with SmartTextFitEngine.swift) ---- */

        const LENS_PRESETS={
          smartphone:{label:'Phone',w:0.86,h:0.48,vo:-0.18,dslr:false},
          tablet:{label:'Tablet',w:0.76,h:0.56,vo:-0.12,dslr:false},
          laptopNotch:{label:'Laptop',w:0.88,h:0.78,vo:-0.06,dslr:false},
          externalMonitor:{label:'Monitor',w:0.62,h:0.52,vo:-0.14,dslr:false},
          dslrMirrorless:{label:'DSLR Rig',w:0.58,h:0.50,vo:0.0,dslr:true},
          custom:{label:'Custom',w:0.74,h:0.60,vo:-0.08,dslr:false}
        };

        const BAND_LINE=0.25,BAND_PARA=0.45,BAND_WIDTH=0.70;
        const FIT_MAX_FILL=0.92,FIT_EXP_TRIGGER=0.60,FIT_EXP_TARGET=0.82,FIT_EXP_CEIL=0.90;
        const SAFE_VERTICAL_INSET=10;

        let sfState={
          enabled:false,
          autoFit:false,
          adjustment:0.0,
          preset:'externalMonitor',
          safeW:0.62,
          safeH:0.52,
          safeVO:-0.14,
          showGuide:true,
          previewOrientation:'landscape',
          previewMirrored:false
        };
        let lastFitResult=null;

        function clamp(v,lo,hi){return Math.min(hi,Math.max(lo,Number.isFinite(v)?v:lo));}
        function lerp(a,b,t){return a+(b-a)*clamp(t,0,1);}
        function bandProg(mag,s,e){return mag<=s?0:clamp((mag-s)/(e-s),0,1);}
        function getLensPreset(key){
          return (typeof key==='string'&&Object.prototype.hasOwnProperty.call(LENS_PRESETS,key))
            ?LENS_PRESETS[key]:LENS_PRESETS.custom;
        }

        function defaultPresetForViewport(){
          const w=window.innerWidth||1280;
          if(w<=540)return 'smartphone';
          if(w<=1024)return 'tablet';
          return 'externalMonitor';
        }

        function readabilityBoundsForViewport(vw,vh){
          const minDim=Math.min(vw,vh);
          if(vw<=540){
            return {minF:16,maxF:54,baseF:clamp(Math.min(vw/11,vh/16),24,40),
              baseLH:1.38,minLH:1.12,maxLH:1.70,
              baseP:0.72,minP:0.22,maxP:1.15,baseM:0.07,minM:0.02};
          }
          if(vw<=1024){
            return {minF:18,maxF:72,baseF:clamp(Math.min(vw/16,vh/15),30,52),
              baseLH:1.38,minLH:1.12,maxLH:1.72,
              baseP:0.72,minP:0.22,maxP:1.15,baseM:0.08,minM:0.02};
          }
          return {minF:20,maxF:96,baseF:clamp(Math.min(vw/24,minDim/13),38,68),
            baseLH:1.38,minLH:1.14,maxLH:1.72,
            baseP:0.72,minP:0.22,maxP:1.15,baseM:0.08,minM:0.02};
        }

        function resolveSafeZoneRect(vw,vh,safeW,safeH,safeVO){
          const sw=Math.max(1,vw),sh=Math.max(1,vh);
          const rw=Math.max(40,Math.min(sw,sw*clamp(safeW,0.30,0.96)));
          const rh=Math.max(40,Math.min(sh,sh*clamp(safeH,0.25,0.94)));
          const x=(sw-rw)*0.5;
          const cy=(sh-rh)*0.5+sh*clamp(safeVO,-0.35,0.35);
          const y=clamp(cy,0,Math.max(0,sh-rh));
          return {x,y,width:rw,height:rh};
        }

        function estWordWidth(word,fontSize){
          let em=0;
          for(const ch of word){
            const cp=ch.codePointAt(0);
            if((cp>=0x4E00&&cp<=0x9FFF)||(cp>=0x3040&&cp<=0x30FF))em+=1.04;
            else if('ilI1.,:;!'.includes(ch))em+=0.34;
            else if('mwMW'.includes(ch))em+=0.88;
            else if(cp>=65&&cp<=90)em+=0.72;
            else em+=0.60;
          }
          return Math.max(fontSize*0.32,em*fontSize);
        }

        function estLineCount(words,paraBreaks,fontSize,lineHeight,paraPx,colW,maxHeight){
          if(!words||!words.length)return {lines:0,pBreaks:0};
          const breakSet=paraBreaks&&paraBreaks.length?new Set(paraBreaks):null;
          const safeW=Math.max(24,colW),spW=fontSize*0.30,linePx=fontSize*lineHeight;
          const heightCap=Number.isFinite(maxHeight)&&maxHeight>0?maxHeight:Infinity;
          let lines=1,curW=0,pCount=0;
          for(let i=0;i<words.length;i++){
            if(i>0&&breakSet&&breakSet.has(i)&&curW>0){lines++;pCount++;curW=0;}
            const ww=estWordWidth(words[i],fontSize);
            if(curW===0){
              if(ww>safeW){lines+=Math.max(0,Math.ceil(ww/safeW)-1);curW=(ww%safeW)||safeW;}
              else curW=ww;
            } else if(curW+spW+ww>safeW){
              lines++;
              if(ww>safeW){lines+=Math.max(0,Math.ceil(ww/safeW)-1);curW=(ww%safeW)||safeW;}
              else curW=ww;
            } else {
              curW+=spW+ww;
            }
            if(lines*linePx+pCount*paraPx>heightCap){
              return {lines,pBreaks:pCount};
            }
          }
          return {lines,pBreaks:pCount};
        }

        function evaluateSmartFit(adj,words,paraBreaks,vw,vh,safeW,safeH,safeVO){
          const a=clamp(adj,-1,1);
          const b=readabilityBoundsForViewport(vw,vh);
          const rect=resolveSafeZoneRect(vw,vh,safeW,safeH,safeVO);
          const mag=Math.abs(a),comp=a<-0.0005,exp=a>0.0005;

          const s1=bandProg(mag,0,BAND_LINE);
          const s2=bandProg(mag,BAND_LINE,BAND_PARA);
          const s3=bandProg(mag,BAND_PARA,BAND_WIDTH);
          const s4=bandProg(mag,BAND_WIDTH,1.0);

          const stages=[];
          if(s1>0)stages.push('lineSpacing');
          if(s2>0)stages.push('paragraphSpacing');
          if(s3>0)stages.push('marginsAndWidth');
          if(s4>0)stages.push('fontSize');

          const lineHeight=comp?lerp(b.baseLH,b.minLH,s1):(exp?lerp(b.baseLH,b.maxLH,s1):b.baseLH);
          const paraRatio=comp?lerp(b.baseP,b.minP,s2):(exp?lerp(b.baseP,b.maxP,s2):b.baseP);
          const marginRatio=(comp||exp)?lerp(b.baseM,b.minM,s3):b.baseM;
          const fontSize=comp
            ?Math.max(b.minF,lerp(b.baseF,Math.min(b.baseF,b.minF),s4))
            :(exp?Math.min(b.maxF,lerp(b.baseF,Math.max(b.baseF,b.maxF),s4)):b.baseF);

          const innerMargin=Math.min(rect.width*0.25,rect.width*marginRatio);
          const colWidth=Math.max(40,rect.width-innerMargin*2);
          const paraPx=Math.max(0,fontSize*paraRatio);
          const usableH=Math.max(24,rect.height-SAFE_VERTICAL_INSET*2);
          const capH=usableH*2.2;
          const m=estLineCount(words,paraBreaks,fontSize,lineHeight,paraPx,colWidth,capH);
          const estH=m.lines===0?0:(m.lines*fontSize*lineHeight+m.pBreaks*paraPx);
          const fill=usableH>0?estH/usableH:0;
          const fits=estH<=usableH*FIT_MAX_FILL;
          const atFloor=comp&&s4>=0.999&&fontSize<=b.minF+0.1;
          const atCeil=exp&&s4>=0.999&&fontSize>=b.maxF-0.1;

          return {
            fontSize,baseFontSize:b.baseF,lineHeight,paraPx,innerMargin,
            columnWidth:colWidth,safeRect:rect,estHeight:estH,estLines:m.lines,
            fillRatio:fill,fitsInSafeZone:fits,effectiveAdjustment:a,
            activeStages:stages,atFloor,atCeil
          };
        }

        function solveOptimalAdjustment(words,paraBreaks,vw,vh,safeW,safeH,safeVO){
          if(!words||!words.length)return 0;
          const base=evaluateSmartFit(0,words,paraBreaks,vw,vh,safeW,safeH,safeVO);
          if(base.fillRatio>FIT_MAX_FILL){
            const floorRes=evaluateSmartFit(-1,words,paraBreaks,vw,vh,safeW,safeH,safeVO);
            if(floorRes.fillRatio>FIT_MAX_FILL)return -1;
            let lo=-1,hi=0;
            for(let i=0;i<18;i++){
              const mid=(lo+hi)*0.5;
              const r=evaluateSmartFit(mid,words,paraBreaks,vw,vh,safeW,safeH,safeVO);
              if(r.fillRatio<=FIT_MAX_FILL)lo=mid;else hi=mid;
            }
            return clamp(Math.floor(lo*1000)/1000,-1,1);
          }
          if(base.fillRatio<FIT_EXP_TRIGGER){
            let best=0,bestDist=Math.abs(base.fillRatio-FIT_EXP_TARGET),lastFit=0;
            for(let step=1;step<=50;step++){
              const cand=step/50;
              const r=evaluateSmartFit(cand,words,paraBreaks,vw,vh,safeW,safeH,safeVO);
              if(r.fillRatio<=FIT_EXP_CEIL){
                lastFit=cand;
                const d=Math.abs(r.fillRatio-FIT_EXP_TARGET);
                if(d<bestDist){bestDist=d;best=cand;}
                if(r.fillRatio>=FIT_EXP_TARGET){
                  let lo=(step-1)/50,hi=cand;
                  for(let k=0;k<10;k++){
                    const mid=(lo+hi)*0.5;
                    const rr=evaluateSmartFit(mid,words,paraBreaks,vw,vh,safeW,safeH,safeVO);
                    if(rr.fillRatio<=FIT_EXP_TARGET)lo=mid;else hi=mid;
                  }
                  return clamp(Math.floor(lo*1000)/1000,-1,1);
                }
              } else {
                let lo=lastFit,hi=cand;
                for(let k=0;k<10;k++){
                  const mid=(lo+hi)*0.5;
                  const rr=evaluateSmartFit(mid,words,paraBreaks,vw,vh,safeW,safeH,safeVO);
                  if(rr.fillRatio<=FIT_EXP_CEIL)lo=mid;else hi=mid;
                }
                return clamp(Math.floor(lo*1000)/1000,-1,1);
              }
            }
            return clamp(Math.floor(best*1000)/1000,-1,1);
          }
          return 0;
        }

        function saveSmartFit(){
          try{localStorage.setItem(SMART_FIT_KEY,JSON.stringify(sfState))}catch(e){}
        }

        function loadSmartFit(){
          const defPreset=defaultPresetForViewport();
          const pz=getLensPreset(defPreset);
          sfState={
            enabled:false,autoFit:false,adjustment:0.0,
            preset:defPreset,safeW:pz.w,safeH:pz.h,safeVO:pz.vo,
            showGuide:true,previewOrientation:'landscape',previewMirrored:false
          };
          try{
            const raw=localStorage.getItem(SMART_FIT_KEY);
            if(!raw)return;
            const parsed=JSON.parse(raw);
            if(!parsed||typeof parsed!=='object'||Array.isArray(parsed))return;
            if(typeof parsed.enabled==='boolean')sfState.enabled=parsed.enabled;
            if(typeof parsed.autoFit==='boolean')sfState.autoFit=parsed.autoFit;
            if(typeof parsed.adjustment==='number'&&Number.isFinite(parsed.adjustment)){
              sfState.adjustment=clamp(parsed.adjustment,-1,1);
            }
            if(typeof parsed.preset==='string'&&Object.prototype.hasOwnProperty.call(LENS_PRESETS,parsed.preset)){
              sfState.preset=parsed.preset;
            }
            if(typeof parsed.safeW==='number'&&Number.isFinite(parsed.safeW)){
              sfState.safeW=clamp(parsed.safeW,0.30,0.96);
            }
            if(typeof parsed.safeH==='number'&&Number.isFinite(parsed.safeH)){
              sfState.safeH=clamp(parsed.safeH,0.25,0.94);
            }
            if(typeof parsed.safeVO==='number'&&Number.isFinite(parsed.safeVO)){
              sfState.safeVO=clamp(parsed.safeVO,-0.35,0.35);
            }
            if(typeof parsed.showGuide==='boolean')sfState.showGuide=parsed.showGuide;
            if(parsed.previewOrientation==='landscape'||parsed.previewOrientation==='portrait'){
              sfState.previewOrientation=parsed.previewOrientation;
            }
            if(typeof parsed.previewMirrored==='boolean')sfState.previewMirrored=parsed.previewMirrored;
          }catch(e){}
        }

        function getPrompterViewport(){
          const wrap=document.getElementById('prompter-wrap');
          const r=wrap?wrap.getBoundingClientRect():null;
          const w=(r&&r.width>40)?r.width:(window.innerWidth||1280);
          const h=(r&&r.height>40)?r.height:Math.max(240,(window.innerHeight||720)-110);
          return {w,h};
        }

        function applySmartFitLayout(){
          const vp=getPrompterViewport();
          const prompter=document.getElementById('prompter');
          const tc=document.getElementById('text-container');
          const guide=document.getElementById('safe-zone-guide');
          const box=document.getElementById('safe-zone-box');
          const presetInfo=getLensPreset(sfState.preset);

          if(!sfState.enabled){
            const b=readabilityBoundsForViewport(vp.w,vp.h);
            const rect=resolveSafeZoneRect(vp.w,vp.h,sfState.safeW,sfState.safeH,sfState.safeVO);
            const neutralRes={
              fontSize:b.baseF,baseFontSize:b.baseF,lineHeight:b.baseLH,
              paraPx:b.baseF*b.baseP,innerMargin:rect.width*b.baseM,
              columnWidth:Math.max(40,rect.width-rect.width*b.baseM*2),
              safeRect:rect,estHeight:0,estLines:0,fillRatio:0,
              fitsInSafeZone:true,effectiveAdjustment:0,activeStages:[],
              atFloor:false,atCeil:false
            };
            lastFitResult=neutralRes;
            prompter.style.padding='';
            tc.style.fontSize='';
            tc.style.maxWidth='';
            tc.style.removeProperty('--para-gap');
            tc.classList.remove('sf-centered');
            if(window._danteErg){
              const mPct=Math.max(0,Math.min(35,Math.round((Number.isFinite(window._danteErg.marginPercent)?window._danteErg.marginPercent:0)*100)));
              const lh=Math.max(1.0,Math.min(2.2,Number.isFinite(window._danteErg.lineSpacingMultiplier)?window._danteErg.lineSpacingMultiplier:1.2))+0.25;
              tc.style.paddingLeft=mPct+'%';
              tc.style.paddingRight=mPct+'%';
              tc.style.lineHeight=lh.toFixed(2);
            } else {
              tc.style.paddingLeft='';
              tc.style.paddingRight='';
              tc.style.lineHeight='';
            }
            guide.classList.remove('visible');
            syncSmartFitControlsUI(neutralRes);
            updateLivePreviewModal();
            return;
          }

          let effAdj=sfState.adjustment;
          if(sfState.autoFit&&curWords.length>0){
            effAdj=solveOptimalAdjustment(curWords,curParagraphBreaks,vp.w,vp.h,sfState.safeW,sfState.safeH,sfState.safeVO);
          }
          const res=evaluateSmartFit(effAdj,curWords,curParagraphBreaks,vp.w,vp.h,sfState.safeW,sfState.safeH,sfState.safeVO);
          lastFitResult=res;

          const sidePad=Math.max(12,(vp.w-res.columnWidth)*0.5);
          const safeMaxW=Math.max(40,Math.min(res.columnWidth,vp.w-sidePad*2));
          const topPad=Math.max(SAFE_VERTICAL_INSET,res.safeRect.y+SAFE_VERTICAL_INSET);
          const bottomPad=Math.max(SAFE_VERTICAL_INSET,vp.h-(res.safeRect.y+res.safeRect.height)+SAFE_VERTICAL_INSET);
          prompter.style.padding=topPad.toFixed(1)+'px '+sidePad.toFixed(1)+'px '+bottomPad.toFixed(1)+'px';
          tc.style.paddingLeft='';
          tc.style.paddingRight='';
          tc.style.fontSize=res.fontSize.toFixed(1)+'px';
          tc.style.lineHeight=res.lineHeight.toFixed(3);
          tc.style.maxWidth=safeMaxW.toFixed(1)+'px';
          tc.style.setProperty('--para-gap',res.paraPx.toFixed(1)+'px');
          tc.classList.add('sf-centered');

          if(sfState.showGuide){
            guide.classList.add('visible');
            box.style.left=res.safeRect.x.toFixed(1)+'px';
            box.style.top=res.safeRect.y.toFixed(1)+'px';
            box.style.width=res.safeRect.width.toFixed(1)+'px';
            box.style.height=res.safeRect.height.toFixed(1)+'px';
            box.classList.toggle('overflowing',!res.fitsInSafeZone);
            box.classList.toggle('dslr',!!presetInfo.dslr);
            document.getElementById('safe-zone-label').textContent=
              presetInfo.label+' · '+Math.round(res.fontSize)+'px · '+Math.round(Math.min(res.fillRatio,9.99)*100)+'%';
          } else {
            guide.classList.remove('visible');
          }

          syncSmartFitControlsUI(res);
          updateLivePreviewModal();
        }

        function syncSmartFitControlsUI(res){
          const displayedFont=sfState.enabled?Math.round(res.fontSize):Math.round(res.baseFontSize);
          document.getElementById('font-size-indicator').textContent=displayedFont+'px';
          document.getElementById('panel-font-badge').textContent=displayedFont+'px';

          const adjPct=Math.round((sfState.enabled?res.effectiveAdjustment:0)*100);
          document.getElementById('smart-adj-readout').textContent=(adjPct>0?'+':'')+adjPct+'%';
          document.getElementById('smart-slider').value=String(adjPct);

          const statusEl=document.getElementById('smart-status-badge');
          if(!sfState.enabled){
            statusEl.textContent='Default';
            statusEl.classList.remove('warn');
          } else if(res.fitsInSafeZone){
            statusEl.textContent='Fits Lens Zone';
            statusEl.classList.remove('warn');
          } else {
            statusEl.textContent=res.atFloor?'Readable Floor':'Scrollable';
            statusEl.classList.add('warn');
          }

          const active=sfState.enabled?res.activeStages:[];
          document.getElementById('stage-line').classList.toggle('active',active.includes('lineSpacing'));
          document.getElementById('stage-para').classList.toggle('active',active.includes('paragraphSpacing'));
          document.getElementById('stage-width').classList.toggle('active',active.includes('marginsAndWidth'));
          document.getElementById('stage-font').classList.toggle('active',active.includes('fontSize'));

          document.getElementById('lens-preset-select').value=sfState.preset;
          document.getElementById('safe-width-slider').value=String(Math.round(sfState.safeW*100));
          document.getElementById('safe-width-val').textContent=Math.round(sfState.safeW*100)+'%';
          document.getElementById('safe-height-slider').value=String(Math.round(sfState.safeH*100));
          document.getElementById('safe-height-val').textContent=Math.round(sfState.safeH*100)+'%';
          document.getElementById('safe-voffset-slider').value=String(Math.round(sfState.safeVO*100));
          document.getElementById('safe-voffset-val').textContent=(sfState.safeVO>0?'+':'')+Math.round(sfState.safeVO*100)+'%';
          document.getElementById('smart-autofit-toggle').checked=!!sfState.autoFit;
          document.getElementById('smart-guide-toggle').checked=!!sfState.showGuide;
          document.getElementById('smart-panel-btn').classList.toggle('active',sfState.enabled);
        }

        function triggerFitText(customViewport){
          const vp=(customViewport&&customViewport.w>40&&customViewport.h>40)?customViewport:getPrompterViewport();
          sfState.enabled=true;
          sfState.autoFit=false;
          sfState.adjustment=solveOptimalAdjustment(curWords,curParagraphBreaks,vp.w,vp.h,sfState.safeW,sfState.safeH,sfState.safeVO);
          saveSmartFit();
          applySmartFitLayout();
        }

        function triggerCompress(){
          sfState.enabled=true;
          sfState.autoFit=false;
          sfState.adjustment=clamp(sfState.adjustment-0.20,-1,1);
          saveSmartFit();
          applySmartFitLayout();
        }

        function triggerExpand(){
          sfState.enabled=true;
          sfState.autoFit=false;
          sfState.adjustment=clamp(sfState.adjustment+0.20,-1,1);
          saveSmartFit();
          applySmartFitLayout();
        }

        function triggerReset(){
          const pz=getLensPreset(sfState.preset);
          sfState.enabled=false;
          sfState.autoFit=false;
          sfState.adjustment=0;
          sfState.safeW=pz.w;
          sfState.safeH=pz.h;
          sfState.safeVO=pz.vo;
          sfState.showGuide=true;
          saveSmartFit();
          applySmartFitLayout();
        }

        function updateLivePreviewModal(){
          const modal=document.getElementById('preview-modal');
          if(!modal||!modal.classList.contains('open'))return;
          const isPortrait=sfState.previewOrientation==='portrait';
          const refW=isPortrait?390:1280,refH=isPortrait?844:720;
          const devW=isPortrait?228:540,devH=isPortrait?390:304;
          const scale=Math.min(devW/refW,devH/refH);
          const sourceWords=curWords.length?curWords:['Welcome','to','Dante','for','Creators.','Keep','your','eyes','locked','on','the','camera','lens','while','reading','naturally.'];
          const sourceBreaks=curWords.length?curParagraphBreaks:[5];
          const adj=sfState.autoFit
            ?solveOptimalAdjustment(sourceWords,sourceBreaks,refW,refH,sfState.safeW,sfState.safeH,sfState.safeVO)
            :(sfState.enabled?sfState.adjustment:0);
          const res=evaluateSmartFit(adj,sourceWords,sourceBreaks,refW,refH,sfState.safeW,sfState.safeH,sfState.safeVO);
          const presetInfo=getLensPreset(sfState.preset);
          const effectiveMirrored=(!!sfState.previewMirrored)!==(!!mirrored);

          const dev=document.getElementById('preview-device');
          dev.className=(isPortrait?'portrait':'landscape')+(presetInfo.dslr?' dslr':'')+(effectiveMirrored?' mirrored':'');
          const sBox=document.getElementById('preview-safe-box');
          sBox.style.display=(sfState.enabled&&sfState.showGuide)?'block':'none';
          sBox.style.left=(res.safeRect.x*scale).toFixed(1)+'px';
          sBox.style.top=(res.safeRect.y*scale).toFixed(1)+'px';
          sBox.style.width=(res.safeRect.width*scale).toFixed(1)+'px';
          sBox.style.height=(res.safeRect.height*scale).toFixed(1)+'px';

          const ta=document.getElementById('preview-text-area');
          ta.style.left=((res.safeRect.x+res.innerMargin)*scale).toFixed(1)+'px';
          ta.style.top=(res.safeRect.y*scale+4).toFixed(1)+'px';
          ta.style.width=(res.columnWidth*scale).toFixed(1)+'px';
          ta.style.height=Math.max(20,res.safeRect.height*scale-8).toFixed(1)+'px';
          ta.style.fontSize=Math.max(7,res.fontSize*scale).toFixed(1)+'px';
          ta.style.lineHeight=res.lineHeight.toFixed(3);
          ta.textContent='';

          // Cap rendered preview DOM to first 250 words and join paragraph arrays in O(N)
          const limit=Math.min(sourceWords.length,250);
          const breakSet=sourceBreaks.length?new Set(sourceBreaks):null;
          const frag=document.createDocumentFragment();
          let buf=[];
          const flushPara=()=>{
            if(!buf.length)return;
            const pDiv=document.createElement('div');
            pDiv.style.marginBottom=(res.paraPx*scale).toFixed(1)+'px';
            pDiv.textContent=buf.join(' ');
            frag.appendChild(pDiv);
            buf=[];
          };
          for(let i=0;i<limit;i++){
            if(i>0&&breakSet&&breakSet.has(i))flushPara();
            buf.push(String(sourceWords[i]));
          }
          flushPara();
          ta.appendChild(frag);

          document.getElementById('preview-landscape-btn').classList.toggle('active',!isPortrait);
          document.getElementById('preview-portrait-btn').classList.toggle('active',isPortrait);
          document.getElementById('preview-mirror-btn').classList.toggle('active',effectiveMirrored);
          document.getElementById('pv-font-metric').textContent='Font: '+Math.round(res.fontSize)+'px';
          document.getElementById('pv-line-metric').textContent='Line: '+res.lineHeight.toFixed(2)+'×';
          document.getElementById('pv-zone-metric').textContent='Safe Zone: '+Math.round(sfState.safeW*100)+'×'+Math.round(sfState.safeH*100)+'%';
          document.getElementById('pv-fit-metric').textContent=res.fitsInSafeZone?'Fits Lens Zone':'Scrollable (Readable Floor)';
        }

        function initSmartFitUI(){
          loadSmartFit();
          const panel=document.getElementById('smart-panel');
          const panelBtn=document.getElementById('smart-panel-btn');
          const togglePanel=(force)=>{
            const next=typeof force==='boolean'?force:!panel.classList.contains('open');
            panel.classList.toggle('open',next);
            panelBtn.setAttribute('aria-expanded',next?'true':'false');
          };

          document.getElementById('smart-fit-btn').addEventListener('click',()=>triggerFitText());
          document.getElementById('panel-fit-btn').addEventListener('click',()=>triggerFitText());
          document.getElementById('pv-fit-btn').addEventListener('click',()=>{
            const isPortrait=sfState.previewOrientation==='portrait';
            triggerFitText({w:isPortrait?390:1280,h:isPortrait?844:720});
          });

          document.getElementById('smart-compress-btn').addEventListener('click',triggerCompress);
          document.getElementById('panel-compress-btn').addEventListener('click',triggerCompress);
          document.getElementById('pv-compress-btn').addEventListener('click',triggerCompress);

          document.getElementById('smart-expand-btn').addEventListener('click',triggerExpand);
          document.getElementById('panel-expand-btn').addEventListener('click',triggerExpand);
          document.getElementById('pv-expand-btn').addEventListener('click',triggerExpand);

          document.getElementById('smart-reset-btn').addEventListener('click',triggerReset);
          document.getElementById('panel-reset-btn').addEventListener('click',triggerReset);
          document.getElementById('pv-reset-btn').addEventListener('click',triggerReset);

          panelBtn.addEventListener('click',()=>togglePanel());
          document.getElementById('font-size-indicator').addEventListener('click',()=>togglePanel());
          document.getElementById('smart-panel-close').addEventListener('click',()=>togglePanel(false));

          document.getElementById('smart-slider').addEventListener('input',e=>{
            sfState.enabled=true;
            sfState.autoFit=false;
            sfState.adjustment=clamp(Number(e.target.value)/100,-1,1);
            saveSmartFit();
            applySmartFitLayout();
          });

          document.getElementById('lens-preset-select').addEventListener('change',e=>{
            const key=e.target.value;
            if(!Object.prototype.hasOwnProperty.call(LENS_PRESETS,key))return;
            sfState.enabled=true;
            sfState.preset=key;
            if(key!=='custom'){
              const pz=getLensPreset(key);
              sfState.safeW=pz.w;
              sfState.safeH=pz.h;
              sfState.safeVO=pz.vo;
            }
            saveSmartFit();
            applySmartFitLayout();
          });

          document.getElementById('safe-width-slider').addEventListener('input',e=>{
            sfState.enabled=true;sfState.preset='custom';
            sfState.safeW=clamp(Number(e.target.value)/100,0.30,0.96);
            saveSmartFit();applySmartFitLayout();
          });
          document.getElementById('safe-height-slider').addEventListener('input',e=>{
            sfState.enabled=true;sfState.preset='custom';
            sfState.safeH=clamp(Number(e.target.value)/100,0.25,0.94);
            saveSmartFit();applySmartFitLayout();
          });
          document.getElementById('safe-voffset-slider').addEventListener('input',e=>{
            sfState.enabled=true;sfState.preset='custom';
            sfState.safeVO=clamp(Number(e.target.value)/100,-0.35,0.35);
            saveSmartFit();applySmartFitLayout();
          });

          document.getElementById('smart-autofit-toggle').addEventListener('change',e=>{
            sfState.autoFit=!!e.target.checked;
            if(sfState.autoFit)sfState.enabled=true;
            saveSmartFit();applySmartFitLayout();
          });
          document.getElementById('smart-guide-toggle').addEventListener('change',e=>{
            sfState.showGuide=!!e.target.checked;
            saveSmartFit();applySmartFitLayout();
          });

          // Live preview modal controls
          const modal=document.getElementById('preview-modal');
          document.getElementById('smart-preview-btn').addEventListener('click',()=>{
            modal.classList.add('open');
            updateLivePreviewModal();
          });
          document.getElementById('preview-close-btn').addEventListener('click',()=>{
            modal.classList.remove('open');
          });
          modal.addEventListener('click',e=>{
            if(e.target===modal)modal.classList.remove('open');
          });
          document.getElementById('preview-landscape-btn').addEventListener('click',()=>{
            sfState.previewOrientation='landscape';updateLivePreviewModal();
          });
          document.getElementById('preview-portrait-btn').addEventListener('click',()=>{
            sfState.previewOrientation='portrait';updateLivePreviewModal();
          });
          document.getElementById('preview-mirror-btn').addEventListener('click',()=>{
            sfState.previewMirrored=!sfState.previewMirrored;updateLivePreviewModal();
          });

          // Fullscreen toggle
          document.getElementById('fullscreen-btn').addEventListener('click',()=>{
            if(!document.fullscreenElement){
              if(document.documentElement.requestFullscreen)document.documentElement.requestFullscreen().catch(()=>{});
            } else {
              if(document.exitFullscreen)document.exitFullscreen().catch(()=>{});
            }
          });

          window.addEventListener('resize',()=>{
            if(resizeRaf)cancelAnimationFrame(resizeRaf);
            resizeRaf=requestAnimationFrame(()=>{resizeRaf=0;applySmartFitLayout();});
          });
          applySmartFitLayout();
        }

        // Read-only diagnostic bridge for automated verification
        window.__danteSmartFit={
          getState:()=>Object.assign({},sfState),
          getResult:()=>lastFitResult?Object.assign({},lastFitResult):null,
          getWords:()=>curWords.slice()
        };

        /* ---- helpers ---- */

        // Parse a CSS color into [r,g,b]
        function parseColor(c){
          if(c.startsWith('#')){
            const v=c.length===4
              ?[c[1]+c[1],c[2]+c[2],c[3]+c[3]]
              :[c.slice(1,3),c.slice(3,5),c.slice(5,7)];
            return v.map(h=>parseInt(h,16));
          }
          const m=c.match(/(\\d+)/g);
          return m?m.slice(0,3).map(Number):[255,255,255];
        }
        function rgba(rgb,a){return 'rgba('+rgb[0]+','+rgb[1]+','+rgb[2]+','+a+')';}
        function fmtClock(sec){
          const n=Math.max(0,Math.floor(sec));
          const m=Math.floor(n/60),r=n%60;
          return m+':'+(r<10?'0':'')+r;
        }

        /* ---- mirror ---- */

        // ?mirror=1 / ?mirror=0 lets a QR code or bookmark preset a device.
        function mirrorOverride(){
          const raw=new URLSearchParams(location.search).get('mirror');
          if(raw===null)return null;
          const v=raw.toLowerCase();
          if(v==='1'||v==='true'||v==='on'||v==='yes')return true;
          if(v==='0'||v==='false'||v==='off'||v==='no')return false;
          return null;
        }

        function applyMirror(){
          document.body.classList.toggle('mirrored',mirrored);
          const b=document.getElementById('mirror-btn');
          b.classList.toggle('on',mirrored);
          b.setAttribute('aria-pressed',mirrored?'true':'false');
          updateLivePreviewModal();
        }

        function initMirror(){
          const o=mirrorOverride();
          try{
            if(o!==null)localStorage.setItem(MIRROR_KEY,o?'1':'0');
            mirrored=o!==null?o:localStorage.getItem(MIRROR_KEY)==='1';
          }catch(e){mirrored=o===true}
          document.getElementById('mirror-btn').addEventListener('click',()=>{
            mirrored=!mirrored;
            try{localStorage.setItem(MIRROR_KEY,mirrored?'1':'0')}catch(e){}
            applyMirror();
          });
          applyMirror();
        }

        // Detect annotation words: [bracket] or emoji-only (no letters/digits)
        function isAnnotation(w){
          if(w.startsWith('[')&&w.endsWith(']'))return true;
          return!/[a-zA-Z0-9\\u00C0-\\u024F\\u0400-\\u04FF\\u3000-\\u9FFF\\uAC00-\\uD7AF]/.test(w);
        }

        // Count letters+digits in a word
        function letterCount(w){
          let n=0;for(const ch of w)if(/[a-zA-Z0-9\\u00C0-\\u024F\\u0400-\\u04FF\\u3000-\\u9FFF\\uAC00-\\uD7AF]/.test(ch))n++;
          return Math.max(1,n);
        }

        function renderTalkingPoints(s,fc,cc){
          if(Array.isArray(s.cueCards)){curCards=s.cueCards;prevCardRenderKey='';}
          const idxRaw=typeof s.activeCardIndex==='number'?s.activeCardIndex:0;
          const idx=(Number.isInteger(idxRaw)&&idxRaw>=0&&idxRaw<curCards.length)?idxRaw:0;
          const card=curCards[idx]||null;
          const secEl=document.getElementById('tp-section');
          const cntEl=document.getElementById('tp-counter');
          const timEl=document.getElementById('tp-timer');
          const fillEl=document.getElementById('tp-bar-fill');
          const hlEl=document.getElementById('tp-headline');
          const cuesEl=document.getElementById('tp-cues');
          const bulEl=document.getElementById('tp-bullets');
          const nxtEl=document.getElementById('tp-next');
          const nxtTxt=document.getElementById('tp-next-text');

          if(!card){
            secEl.style.display='none';
            cntEl.textContent='';
            timEl.textContent='';
            fillEl.style.width='0%';
            hlEl.textContent='No talking points';
            cuesEl.replaceChildren();
            bulEl.replaceChildren();
            nxtEl.style.display='none';
            return;
          }

          const target=Math.max(1,Number(card.targetDurationSeconds)||20);
          const elapsed=Math.max(0,Number(s.cardElapsedSeconds)||0);
          const rem=target-elapsed;
          const isOver=rem<0;
          const isWarn=!isOver&&(rem<=5||(rem/target)<=0.2);

          timEl.textContent=isOver?('+'+fmtClock(-rem)):fmtClock(rem);
          timEl.className=isOver?'over':(isWarn?'warn':'');
          fillEl.style.width=Math.min(100,Math.max(0,(elapsed/target)*100))+'%';
          fillEl.className=isOver?'over':(isWarn?'warn':'');

          const cardKey=idx+'|'+curCards.length+'|'+fc+'|'+cc;
          if(cardKey!==prevCardRenderKey){
            prevCardRenderKey=cardKey;
            if(card.sectionTitle){
              secEl.textContent=String(card.sectionTitle);
              secEl.style.display='inline-block';
            } else {
              secEl.textContent='';
              secEl.style.display='none';
            }
            cntEl.textContent=(idx+1)+' / '+curCards.length;
            hlEl.textContent=String(card.headline||'');
            hlEl.style.color=fc;

            cuesEl.replaceChildren();
            if(Array.isArray(card.stageCues)){
              for(const cue of card.stageCues){
                const pill=document.createElement('span');
                pill.className='tp-cue';
                pill.style.color=cc;
                pill.textContent=String(cue);
                cuesEl.appendChild(pill);
              }
            }

            bulEl.replaceChildren();
            if(Array.isArray(card.subBullets)){
              for(const b of card.subBullets){
                const li=document.createElement('li');
                li.className='tp-bullet';
                const dot=document.createElement('span');
                dot.className='tp-bullet-dot';
                dot.textContent='•';
                const txt=document.createElement('span');
                txt.textContent=String(b);
                li.appendChild(dot);
                li.appendChild(txt);
                bulEl.appendChild(li);
              }
            }

            const nextCard=idx+1<curCards.length?curCards[idx+1]:null;
            if(nextCard&&nextCard.headline){
              nxtTxt.textContent=String(nextCard.headline);
              nxtEl.style.display='flex';
            } else {
              nxtTxt.textContent='';
              nxtEl.style.display='none';
            }
          }
        }

        /* ---- connection ---- */

        function showBrowserAuthError(msg){
          browserStopReconnect=true;
          clearTimeout(rt);
          document.getElementById('conn-status').textContent=msg;
          const banner=document.getElementById('disconnect-banner');
          if(banner){banner.textContent=msg;banner.classList.add('show');}
        }

        function connect(){
          if(browserStopReconnect)return;
          browserAuthed=false;
          ws=new WebSocket('ws://'+host+':'+WSP);
          ws.onopen=()=>{clearTimeout(rt);
            document.getElementById('conn-status').textContent='Authenticating…';
            ws.send(JSON.stringify({type:'auth',token:AUTH_TOKEN}));};
          ws.onmessage=e=>{try{
            const msg=JSON.parse(e.data);
            if(msg&&msg.type==='authError'){
              showBrowserAuthError('Session expired. Reload from Dante Settings → Connections → Browser Monitor.');
              try{ws.close()}catch(_){}
              return;
            }
            if(!browserAuthed){
              browserAuthed=true;
              hasConnectedOnce=true;
              browserRetryIdx=0;
              const banner=document.getElementById('disconnect-banner');
              if(banner)banner.classList.remove('show');
              document.getElementById('conn-status').textContent='Connected';
            }
            render(msg);
          }catch(x){console.error(x)}};
          ws.onclose=ev=>{
            browserAuthed=false;
            if(ev&&(ev.code===4401||ev.code===4409)){
              showBrowserAuthError('Session expired. Reload from Dante Settings → Connections → Browser Monitor.');
              return;
            }
            if(browserStopReconnect)return;
            const delay=BROWSER_BACKOFF_MS[Math.min(browserRetryIdx,BROWSER_BACKOFF_MS.length-1)];
            browserRetryIdx=Math.min(browserRetryIdx+1,BROWSER_BACKOFF_MS.length-1);
            const msg='Reconnecting in '+Math.round(delay/1000)+'s…';
            document.getElementById('conn-status').textContent=msg;
            if(hasConnectedOnce){
              const banner=document.getElementById('disconnect-banner');
              if(banner){banner.textContent=msg;banner.classList.add('show');}
            }
            rt=setTimeout(connect,delay);};
          ws.onerror=()=>{try{ws.close()}catch(_){}};
        }

        /* ---- render ---- */

        function render(s){
          if(!s||typeof s!=='object')return;
          const wEl=document.getElementById('waiting'),
                mEl=document.getElementById('main'),
                dEl=document.getElementById('done'),
                prEl=document.getElementById('preroll'),
                prNum=document.getElementById('preroll-num'),
                wrapEl=document.getElementById('prompter-wrap'),
                tpEl=document.getElementById('talking-points');

          if(!s.isActive){wEl.style.display='flex';mEl.style.display='none';
            dEl.style.display='none';prEl.classList.remove('show');
            mEl.classList.remove('preroll-active');return}
          if(s.isDone){wEl.style.display='none';mEl.style.display='none';
            dEl.style.display='flex';prEl.classList.remove('show');
            mEl.classList.remove('preroll-active');return}
          wEl.style.display='none';mEl.style.display='flex';dEl.style.display='none';

          const preRoll=typeof s.preRollRemaining==='number'&&s.preRollRemaining>0?s.preRollRemaining:0;
          if(preRoll>0){
            const nextStr=String(preRoll);
            if(prNum.textContent!==nextStr)prNum.textContent=nextStr;
            prEl.classList.add('show');
            mEl.classList.add('preroll-active');
          } else {
            prEl.classList.remove('show');
            mEl.classList.remove('preroll-active');
          }

          const fc=typeof s.fontColor==='string'?s.fontColor:'#ffffff',
                cc=typeof s.cueColor==='string'?s.cueColor:fc,
                hlWords=s.highlightWords!==false;

          if(s.displayMode==='talkingPoints'){
            wrapEl.style.display='none';
            const guide=document.getElementById('eyeline-guide');
            if(guide)guide.style.display='none';
            tpEl.style.display='flex';
            renderTalkingPoints(s,fc,cc);
          } else {
            tpEl.style.display='none';
            wrapEl.style.display='block';

            const c=document.getElementById('text-container'),
                  pEl=document.getElementById('prompter'),
                  hasFreshWords=Array.isArray(s.words);
            if(hasFreshWords){
              curWords=s.words.map(w=>String(w));
            }
            if(Array.isArray(s.paragraphBreaks)){
              curParagraphBreaks=s.paragraphBreaks.filter(n=>Number.isInteger(n)&&n>0);
              curBreaksKey=curParagraphBreaks.join(',');
            }
            if(s.ergonomics){
              const rawHex=typeof s.ergonomics.emphasisColor==='string'&&/^#[0-9a-fA-F]{6}$/.test(s.ergonomics.emphasisColor)?s.ergonomics.emphasisColor:'#FFD60A';
              const rawMargin=Number.isFinite(s.ergonomics.marginPercent)?s.ergonomics.marginPercent:0;
              const rawLH=Number.isFinite(s.ergonomics.lineSpacingMultiplier)?s.ergonomics.lineSpacingMultiplier:1.2;
              const rawStyle=typeof s.ergonomics.eyeLineStyle==='string'?s.ergonomics.eyeLineStyle:'off';
              window._danteErg={marginPercent:rawMargin,lineSpacingMultiplier:rawLH,eyeLineStyle:rawStyle,emphasisColor:rawHex};
              const mPct=Math.max(0,Math.min(35,Math.round(rawMargin*100)));
              const lh=Math.max(1.0,Math.min(2.2,rawLH))+0.25;
              c.style.paddingLeft=mPct+'%';
              c.style.paddingRight=mPct+'%';
              c.style.lineHeight=lh.toFixed(2);
              let guide=document.getElementById('eyeline-guide');
              if(!guide&&pEl){
                guide=document.createElement('div');
                guide.id='eyeline-guide';
                guide.style.cssText='position:fixed;left:0;right:0;top:40%;transform:translateY(-50%);pointer-events:none;z-index:5;display:none;align-items:center;justify-content:space-between;padding:0 12px;';
                const arrowL=document.createElement('span');
                arrowL.className='el-arrow-l';
                arrowL.style.cssText='font-size:18px;font-weight:800;';
                arrowL.textContent='▶';
                const arrowR=document.createElement('span');
                arrowR.className='el-arrow-r';
                arrowR.style.cssText='font-size:18px;font-weight:800;';
                arrowR.textContent='◀';
                guide.appendChild(arrowL);
                guide.appendChild(arrowR);
                pEl.appendChild(guide);
              }
              if(guide){
                const bandRgb=parseColor(rawHex);
                if(rawStyle==='off'){
                  guide.style.display='none';
                } else {
                  guide.style.display='flex';
                  guide.style.height='1.6em';
                  guide.style.background=(rawStyle==='bar'||rawStyle==='arrowsAndBar')?rgba(bandRgb,0.12):'transparent';
                  guide.style.borderTop=(rawStyle==='bar'||rawStyle==='arrowsAndBar')?('1px solid '+rgba(bandRgb,0.32)):'none';
                  guide.style.borderBottom=(rawStyle==='bar'||rawStyle==='arrowsAndBar')?('1px solid '+rgba(bandRgb,0.32)):'none';
                  const showArrows=(rawStyle==='arrows'||rawStyle==='arrowsAndBar');
                  guide.querySelector('.el-arrow-l').style.visibility=showArrows?'visible':'hidden';
                  guide.querySelector('.el-arrow-r').style.visibility=showArrows?'visible':'hidden';
                  guide.querySelector('.el-arrow-l').style.color=rawHex;
                  guide.querySelector('.el-arrow-r').style.color=rawHex;
                }
              }
              applySmartFitLayout();
            } else {
              const guide=document.getElementById('eyeline-guide');
              if(guide&&window._danteErg&&window._danteErg.eyeLineStyle&&window._danteErg.eyeLineStyle!=='off'){
                guide.style.display='flex';
              }
            }
            const empHex=(window._danteErg&&window._danteErg.emphasisColor)||'#FFD60A';
            const ergb=parseColor(empHex);
            if(Array.isArray(s.emphasizedWordIndices)){
              window._danteEmpSet=new Set(s.emphasizedWordIndices);
            }
            const empSet=window._danteEmpSet||new Set();

            const words=curWords,
                  pBreaks=curParagraphBreaks,
                  rgb=parseColor(fc),
                  crgb=parseColor(cc),
                  hcc=Number.isFinite(s.highlightedCharCount)?s.highlightedCharCount:0;

            // Rebuild paragraph & word spans when words, wordsRevision, or paragraph breaks change
            const wordKey=words.length+'|'+(words[0]||'')+'|'+(words[words.length-1]||'')+'|'+curBreaksKey;
            const revChanged=(typeof s.wordsRevision==='number'&&s.wordsRevision!==prevWordsRev);
            if(hasFreshWords||revChanged||wordKey!==prevWordKey){
              c.textContent='';
              curWordNodes=[];
              const breakSet=pBreaks.length?new Set(pBreaks):null;
              const frag=document.createDocumentFragment();
              let para=document.createElement('div');
              para.className='para';
              let cp=0;
              for(let i=0;i<words.length;i++){
                if(i>0&&breakSet&&breakSet.has(i)){
                  frag.appendChild(para);
                  para=document.createElement('div');
                  para.className='para';
                }
                const wd=words[i],ann=isAnnotation(wd),lc=letterCount(wd),emp=empSet.has(i);
                const sp=document.createElement('span');
                sp.className=ann?'w ann':(emp?'w emp':'w');
                if(emp)sp.style.fontWeight='800';
                sp.textContent=wd+' ';
                para.appendChild(sp);
                curWordNodes.push({el:sp,s:cp,l:wd.length,lc:lc,a:ann,e:emp});
                cp+=wd.length+1;
              }
              frag.appendChild(para);
              c.appendChild(frag);
              prevWordKey=wordKey;
              if(typeof s.wordsRevision==='number')prevWordsRev=s.wordsRevision;
              applySmartFitLayout();
            }

            // Find the next-word index (first non-fully-lit non-annotation)
            let nextIdx=-1;
            if(hlWords){
              for(let i=0;i<curWordNodes.length;i++){
                const n=curWordNodes[i];
                if(n.a)continue;
                const litCount=Math.max(0,Math.min(n.l,hcc-n.s));
                if(litCount<n.lc){nextIdx=i;break}
              }
            }

            // Color each word to match native WordFlowLayout
            scrollTgt=null;
            for(let i=0;i<curWordNodes.length;i++){
              const n=curWordNodes[i],sp=n.el,emp=n.e;
              const litCount=Math.max(0,Math.min(n.l,hcc-n.s));
              const isFullyLit=litCount>=n.lc;
              const charsInto=hcc-n.s;
              const isCurrent=(i===nextIdx)||(charsInto>=0&&!isFullyLit&&!n.a);

              let color,underline=false;

              if(!hlWords){
                color=n.a?rgba(crgb,0.5):(emp?empHex:fc);
              } else if(n.a){
                color=isFullyLit?rgba(crgb,0.55):rgba(crgb,0.5);
              } else if(emp){
                color=isFullyLit?rgba(ergb,0.45):(isCurrent?rgba(ergb,0.82):empHex);
                underline=isCurrent;
              } else if(isFullyLit){
                color=rgba(rgb,0.45);
              } else if(isCurrent){
                color=rgba(rgb,0.72);
                underline=true;
              } else {
                color=fc;
              }

              sp.style.color=color;
              sp.style.textDecoration=underline?'underline':'none';
              sp.style.textDecorationColor=underline?color:'';
              sp.style.textUnderlineOffset=underline?'4px':'';

              if(isCurrent||(!scrollTgt&&isFullyLit)){
                scrollTgt=sp;
              }
            }

            // Auto-scroll: keep active word visible inside camera reading zone using real DOM bounds
            if(scrollTgt){
              const p=document.getElementById('prompter'),
                    r=scrollTgt.getBoundingClientRect(),
                    pr=p.getBoundingClientRect(),
                    szBox=sfState.enabled&&sfState.showGuide?document.getElementById('safe-zone-box'):null,
                    szR=szBox?szBox.getBoundingClientRect():pr,
                    fitsVisibly=p.scrollHeight<=p.clientHeight+2&&r.bottom<=szR.bottom+2&&r.top>=szR.top-2;
              if(!fitsVisibly){
                const mid=pr.top+pr.height*0.4;
                if(r.top>mid+40||r.bottom<pr.top||r.bottom>szR.bottom)
                  scrollTgt.scrollIntoView({behavior:'smooth',block:'center'});
              }
            }
          }
          // Waveform with progress coloring (matches native AudioWaveformProgressView)
          const wf=document.getElementById('waveform'),
                lv=s.audioLevels||[],
                tpIdx=curCards.length>0?Math.max(0,Math.min(curCards.length-1,Number(s.activeCardIndex)||0)):0,
                pct=(s.displayMode==='talkingPoints'&&curCards.length>0)
                  ?((tpIdx+1)/curCards.length)
                  :(s.totalCharCount>0?s.highlightedCharCount/s.totalCharCount:0);
          while(wf.children.length<lv.length){
            const b=document.createElement('div');b.className='wf';wf.appendChild(b)}
          const barCount=wf.children.length;
          for(let i=0;i<barCount;i++){
            const l=i<lv.length?lv[i]:0;
            const barProgress=barCount>1?i/(barCount-1):0;
            const isLit=barProgress<=pct;
            wf.children[i].style.height=Math.max(3,l*30)+'px';
            wf.children[i].style.background=isLit
              ?'rgba(250,204,21,0.9)':'rgba(255,255,255,0.15)';
          }

          // Last spoken text (word-tracking mode only)
          const spokenEl=document.getElementById('spoken');
          if(hlWords&&s.lastSpokenText){
            const tail=s.lastSpokenText.split(' ').slice(-5).join(' ');
            spokenEl.textContent=tail;
          } else {
            spokenEl.textContent='';
          }

          // Mic indicator
          document.getElementById('mic-dot').classList.toggle('on',!!s.isListening);
        }

        // Init waveform bars
        const wfInit=document.getElementById('waveform');
        for(let i=0;i<30;i++){const b=document.createElement('div');
          b.className='wf';b.style.height='2px';wfInit.appendChild(b)}

        initMirror();
        initSmartFitUI();
        connect();
        </script>
        </body>
        </html>
        """
    }
}

#if BENCHMARK
extension BrowserServer {
    /// Cost of one 100 ms broadcast tick's JSON encode (benchmarks/PLAN.md #7). The words
    /// only go to a connection once, so a tick encodes the state without them.
    static func benchEncodeCost(words: [String], totalCharCount: Int) -> (ns: UInt64, bytes: Int) {
        var bytes = 0
        let ns = Bench.measure(iterations: 20) {
            let state = BrowserState(
                words: nil, highlightedCharCount: totalCharCount / 2, totalCharCount: totalCharCount,
                audioLevels: Array(repeating: 0.5, count: 30), isListening: true, isDone: false,
                fontColor: "#ffffff", cueColor: "#ffffff", hasNextPage: false, isActive: true,
                highlightWords: true, lastSpokenText: ""
            )
            bytes = (try? JSONEncoder().encode(state))?.count ?? 0
        }
        return (ns, bytes)
    }
}
#endif
