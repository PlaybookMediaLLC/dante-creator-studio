//
//  BrowserServer.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 8.02.2026.
//

import Foundation
import Network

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
struct BrowserState: Codable {
    var words: [String]?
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
    var preRollRemaining: Int?
    var preRollTotal: Int?
    var wordsRevision: Int?
    var displayMode: String?
    var cueCards: [BrowserCueCard]?
    var activeCardIndex: Int?
    var cardElapsedSeconds: Int?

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
    private var broadcastTimer: Timer?

    // Content state
    private var words: [String] = []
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
    var wsPort: UInt16 { httpPort + 1 }
    var isRunning: Bool { httpListener != nil }
    var connectedClients: Int { wsConnections.count }

    // MARK: - Lifecycle

    func start() {
        stop()
        startHTTPListener()
        startWSListener()
    }

    func stop() {
        broadcastTimer?.invalidate()
        broadcastTimer = nil

        httpListener?.cancel()
        httpListener = nil
        wsListener?.cancel()
        wsListener = nil

        for conn in wsConnections { conn.cancel() }
        wsConnections.removeAll()
        needsWords.removeAll()
        lastBroadcast = nil
        overlayContent = nil
        contentActive = false
        isHolding = nil
    }

    // MARK: - Content Management

    func showContent(
        speechRecognizer: SpeechRecognizer,
        words: [String],
        totalCharCount: Int,
        hasNextPage: Bool,
        overlayContent: OverlayContent? = nil,
        isHolding: (() -> Bool)? = nil
    ) {
        self.speechRecognizer = speechRecognizer
        self.overlayContent = overlayContent
        self.words = words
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

    func updateContent(words: [String], totalCharCount: Int, hasNextPage: Bool) {
        self.words = words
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
        hasNextPage: Bool,
        wordProgress: Double
    ) {
        self.words = words
        self.totalCharCount = totalCharCount
        self.hasNextPage = hasNextPage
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

    private func startHTTPListener() {
        guard let port = NWEndpoint.Port(rawValue: httpPort) else { return }
        do {
            httpListener = try NWListener(using: .tcp, on: port)
        } catch { return }

        httpListener?.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.httpListener = nil }
        }
        httpListener?.newConnectionHandler = { [weak self] conn in
            self?.handleHTTPConnection(conn)
        }
        httpListener?.start(queue: .main)
    }

    private func handleHTTPConnection(_ conn: NWConnection) {
        conn.start(queue: .main)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, error in
            guard let self else { conn.cancel(); return }
            guard error == nil else { conn.cancel(); return }

            let response = self.buildHTTPResponse()
            conn.send(content: response, completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }

    private func buildHTTPResponse() -> Data {
        let html = Self.generateHTML(wsPort: wsPort)
        let body = Data(html.utf8)
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-cache\r\nX-Frame-Options: DENY\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
        return Data(header.utf8) + body
    }

    // MARK: - WebSocket Server

    private func startWSListener() {
        guard let port = NWEndpoint.Port(rawValue: wsPort) else { return }
        let params = NWParameters.tcp
        let wsOptions = NWProtocolWebSocket.Options()
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        do {
            wsListener = try NWListener(using: params, on: port)
        } catch { return }

        wsListener?.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.wsListener = nil }
        }
        wsListener?.newConnectionHandler = { [weak self] conn in
            self?.handleWSConnection(conn)
        }
        wsListener?.start(queue: .main)
    }

    private func handleWSConnection(_ conn: NWConnection) {
        conn.start(queue: .main)
        wsConnections.append(conn)
        needsWords.insert(ObjectIdentifier(conn))
        receiveWSMessage(conn)

        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.wsConnections.removeAll { $0 === conn }
                self?.needsWords.remove(ObjectIdentifier(conn))
            default: break
            }
        }
    }

    private func receiveWSMessage(_ conn: NWConnection) {
        conn.receiveMessage { [weak self] _, _, _, error in
            if error != nil { conn.cancel(); return }
            self?.receiveWSMessage(conn)
        }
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

        let state = BrowserState(
            words: nil,
            highlightedCharCount: effective,
            totalCharCount: totalCharCount,
            audioLevels: effectivelyHolding ? [] : (speechRecognizer?.audioLevels ?? []).map { Double($0) },
            isListening: !effectivelyHolding && (speechRecognizer?.isListening ?? false),
            isDone: isDone,
            fontColor: NotchSettings.shared.fontColorPreset.cssColor,
            cueColor: NotchSettings.shared.cueColorPreset.cssColor,
            hasNextPage: hasNextPage,
            isActive: true,
            highlightWords: highlightWords,
            lastSpokenText: effectivelyHolding ? "" : (speechRecognizer?.lastSpokenText ?? ""),
            preRollRemaining: preRollRemaining,
            preRollTotal: preRollTotal,
            displayMode: isTalkingPoints ? displayMode.rawValue : nil,
            activeCardIndex: isTalkingPoints ? (overlayContent?.activeCardIndex ?? 0) : nil,
            cardElapsedSeconds: isTalkingPoints ? (overlayContent?.cardElapsedSeconds ?? 0) : nil
        )
        broadcast(state)
    }

    private func broadcastInactive() {
        let state = BrowserState(
            words: nil, highlightedCharCount: 0, totalCharCount: 0,
            audioLevels: [], isListening: false, isDone: false,
            fontColor: "#ffffff", cueColor: "#ffffff", hasNextPage: false, isActive: false,
            highlightWords: true, lastSpokenText: ""
        )
        broadcast(state)
    }

    private func broadcast(_ state: BrowserState) {
        guard !wsConnections.isEmpty, let data = try? JSONEncoder().encode(state) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "ws", metadata: [meta])

        // Connections without the current script get it once, with this tick's state.
        let fresh = wsConnections.filter { needsWords.contains(ObjectIdentifier($0)) }
        if !fresh.isEmpty, state.isActive {
            var full = state
            full.words = words
            full.wordsRevision = wordsRevision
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

        // Everyone else: only when something changed.
        guard data != lastBroadcast else { return }
        lastBroadcast = data
        for conn in wsConnections where !fresh.contains(where: { $0 === conn }) || !state.isActive {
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

    static func generateHTML(wsPort: UInt16) -> String {
        """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1,user-scalable=no">
        <title>Dante for Creators</title>
        <style>
        *{margin:0;padding:0;box-sizing:border-box}
        html,body{height:100%;overflow:hidden;background:#000;color:#fff;
          font-family:-apple-system,BlinkMacSystemFont,'SF Pro Display','Helvetica Neue',system-ui,sans-serif}
        body{display:flex;flex-direction:column}

        /* Waiting */
        #waiting{flex:1;display:flex;flex-direction:column;align-items:center;
          justify-content:center;gap:16px}
        #waiting .icon{font-size:48px}
        #waiting .title{font-size:20px;font-weight:600;color:rgba(255,255,255,.6);
          animation:pulse 2s ease-in-out infinite}
        #waiting .sub{font-size:14px;color:rgba(255,255,255,.3);text-align:center;
          max-width:320px;line-height:1.5}
        #waiting .url{font-size:12px;color:rgba(255,255,255,.15);margin-top:8px;
          font-family:ui-monospace,monospace}
        @keyframes pulse{0%,100%{opacity:.6}50%{opacity:1}}

        /* Main */
        #main{display:none;flex-direction:column;height:100%;position:relative}
        #main.preroll-active #prompter-wrap,#main.preroll-active #talking-points{opacity:.28;transition:opacity .2s ease}
        @media(prefers-reduced-motion:reduce){
          #prompter-wrap,#talking-points,#main.preroll-active #prompter-wrap,#main.preroll-active #talking-points{transition:none}
        }
        #talking-points{display:none;flex:1;flex-direction:column;padding:28px max(40px,8%) 16px;overflow-y:auto;gap:16px;transition:opacity .2s ease}
        #talking-points::-webkit-scrollbar{display:none}
        #tp-header{display:flex;align-items:center;gap:12px;flex-wrap:wrap}
        #tp-section{font-size:16px;font-weight:700;padding:4px 12px;border-radius:999px;background:rgba(255,255,255,.12);color:rgba(255,255,255,.85)}
        #tp-counter{font-size:16px;font-weight:700;font-variant-numeric:tabular-nums;color:rgba(255,255,255,.65)}
        #tp-timer{margin-left:auto;font-size:18px;font-weight:700;font-variant-numeric:tabular-nums;padding:4px 12px;border-radius:999px;background:rgba(59,130,246,.22);color:#60a5fa}
        #tp-timer.warn{background:rgba(245,158,11,.24);color:#fbbf24}
        #tp-timer.over{background:rgba(239,68,68,.26);color:#f87171}
        #tp-bar-track{height:6px;border-radius:999px;background:rgba(255,255,255,.14);overflow:hidden;flex-shrink:0}
        #tp-bar-fill{height:100%;width:0%;border-radius:999px;background:#60a5fa;transition:width 1s linear,background .2s ease}
        #tp-bar-fill.warn{background:#fbbf24}
        #tp-bar-fill.over{background:#f87171}
        #tp-headline{font-size:clamp(36px,calc(100vw / 16),76px);font-weight:700;line-height:1.25;color:#fff}
        #tp-cues{display:flex;flex-wrap:wrap;gap:8px}
        .tp-cue{font-size:18px;font-weight:600;padding:4px 12px;border-radius:999px;background:rgba(250,204,21,.16);color:#facc15}
        #tp-bullets{list-style:none;display:flex;flex-direction:column;gap:10px;padding:0;margin:0}
        .tp-bullet{font-size:clamp(22px,calc(100vw / 28),40px);font-weight:500;line-height:1.35;color:rgba(255,255,255,.86);display:flex;gap:12px}
        .tp-bullet-dot{color:#60a5fa;font-weight:700;flex-shrink:0}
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

        /* Prompter with fade mask */
        #prompter-wrap{flex:1;position:relative;overflow:hidden;transition:opacity .2s ease}
        #prompter-wrap::before,#prompter-wrap::after{
          content:'';position:absolute;left:0;right:0;z-index:2;pointer-events:none}
        #prompter-wrap::before{top:0;height:8%;
          background:linear-gradient(to bottom,#000,transparent)}
        #prompter-wrap::after{bottom:0;height:8%;
          background:linear-gradient(to top,#000,transparent)}
        #prompter{height:100%;overflow-y:auto;
          padding:20px max(40px,8%);
          -webkit-overflow-scrolling:touch;scroll-behavior:smooth}
        #prompter::-webkit-scrollbar{display:none}

        /* Text: match ExternalDisplayView font sizing: max(48, min(96, width/14)) */
        #text-container{
          font-size:clamp(48px,calc(100vw / 14),96px);
          font-weight:600;line-height:1.4;word-wrap:break-word}
        .w{display:inline;transition:color .12s ease}
        .w.ann{font-style:italic}

        /* Bottom bar — matches ExternalDisplayView layout */
        #bar{flex-shrink:0;padding:12px max(40px,8%) 40px;
          display:flex;align-items:center;gap:16px}
        #waveform{width:240px;height:32px;display:flex;align-items:center;gap:1.5px}
        .wf{width:3px;background:rgba(255,255,255,.15);border-radius:1.5px;
          min-height:3px;transition:height .08s ease,background .12s ease;align-self:center}
        #spoken{font-size:18px;font-weight:500;color:rgba(255,255,255,.5);
          flex:1;overflow:hidden;white-space:nowrap;text-overflow:ellipsis;
          direction:rtl;text-align:left}
        #mic-btn{width:40px;height:40px;border-radius:50%;
          background:rgba(255,255,255,.15);display:flex;align-items:center;
          justify-content:center;flex-shrink:0}
        #mic-dot{width:10px;height:10px;border-radius:50%;
          background:#facc15;opacity:0;transition:opacity .2s}
        #mic-dot.on{opacity:1}

        /* Mirror control — sits above every screen so the rig can be set up
           before the prompter starts, and stays unflipped when mirroring. */
        #mirror-btn{position:fixed;top:12px;right:12px;z-index:10;
          height:36px;padding:0 12px;border-radius:18px;border:0;
          background:rgba(255,255,255,.12);color:rgba(255,255,255,.55);
          display:flex;align-items:center;justify-content:center;gap:6px;
          font:inherit;font-size:12px;font-weight:600;line-height:1;
          cursor:pointer;-webkit-tap-highlight-color:transparent;
          backdrop-filter:blur(8px);
          transition:background .2s ease,color .2s ease}
        #mirror-btn .glyph{font-size:14px}
        #mirror-btn.on{background:rgba(250,204,21,.22);color:#facc15}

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
          #prompter{padding:16px 5%}
          #bar{padding:10px 5% 20px}
          #waveform{width:160px;height:28px}
          #text-container{font-size:clamp(28px,calc(100vw / 10),60px)}
          #mirror-btn{padding:0 10px;top:10px;right:10px}
          #mirror-btn .label{display:none}
        }
        </style>
        </head>
        <body>

        <button id="mirror-btn" type="button" aria-pressed="false"
          title="Mirror for teleprompter glass">
          <span class="glyph" aria-hidden="true">⇄</span>
          <span class="label">Mirror</span>
        </button>

        <div id="waiting">
          <div class="icon">📡</div>
          <div class="title">Waiting for Dante…</div>
          <div class="sub">Start reading in Dante for Creators to see your teleprompter here</div>
          <div class="url" id="conn-status">Connecting…</div>
        </div>

        <div id="main">
          <div id="prompter-wrap">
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
        const WSP=\(wsPort),host=location.hostname;
        const MIRROR_KEY='dante.remote.mirror';
        let ws,rt,prevWordKey='',prevWordsRev=-1,curWords=[],curCards=[],prevCardRenderKey='',scrollTgt=null,mirrored=false;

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

        function connect(){
          ws=new WebSocket('ws://'+host+':'+WSP);
          ws.onopen=()=>{clearTimeout(rt);
            document.getElementById('conn-status').textContent='Connected';};
          ws.onmessage=e=>{try{render(JSON.parse(e.data))}catch(x){console.error(x)}};
          ws.onclose=()=>{
            document.getElementById('conn-status').textContent='Reconnecting…';
            rt=setTimeout(connect,1500);};
          ws.onerror=()=>{ws.close()};
        }

        /* ---- render ---- */

        function render(s){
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

          const fc=s.fontColor||'#ffffff',
                cc=s.cueColor||fc,
                hlWords=s.highlightWords!==false;

          if(s.displayMode==='talkingPoints'){
            wrapEl.style.display='none';
            tpEl.style.display='flex';
            renderTalkingPoints(s,fc,cc);
          } else {
            tpEl.style.display='none';
            wrapEl.style.display='block';

            const c=document.getElementById('text-container'),
                  hasFreshWords=Array.isArray(s.words),
                  words=(hasFreshWords?(curWords=s.words):curWords),
                  rgb=parseColor(fc),
                  crgb=parseColor(cc),
                  hcc=s.highlightedCharCount||0;

            // Rebuild spans when words arrive, wordsRevision changes, or wordKey changes
            const wordKey=words.length+'|'+(words[0]||'')+'|'+(words[words.length-1]||'');
            const revChanged=(typeof s.wordsRevision==='number'&&s.wordsRevision!==prevWordsRev);
            if(hasFreshWords||revChanged||wordKey!==prevWordKey){
              c.replaceChildren();
              let cp=0;
              for(let i=0;i<words.length;i++){
                const wd=words[i],ann=isAnnotation(wd);
                const sp=document.createElement('span');
                sp.className=ann?'w ann':'w';
                sp.dataset.s=cp;
                sp.dataset.l=wd.length;
                sp.dataset.lc=letterCount(wd);
                sp.dataset.a=ann?'1':'0';
                sp.textContent=wd+' ';
                c.appendChild(sp);
                cp+=wd.length+1;
              }
              prevWordKey=wordKey;
              if(typeof s.wordsRevision==='number')prevWordsRev=s.wordsRevision;
            }

            // Find the next-word index (first non-fully-lit non-annotation)
            let nextIdx=-1;
            if(hlWords){
              const spans=c.children;
              for(let i=0;i<spans.length;i++){
                const d=spans[i].dataset;
                if(d.a==='1')continue;
                const charOff=parseInt(d.s),wLen=parseInt(d.l),lc=parseInt(d.lc);
                const litCount=Math.max(0,Math.min(wLen,hcc-charOff));
                if(litCount<lc){nextIdx=i;break}
              }
            }

            // Color each word to match native WordFlowLayout
            scrollTgt=null;
            const spans=c.children;
            for(let i=0;i<spans.length;i++){
              const sp=spans[i],d=sp.dataset;
              const charOff=parseInt(d.s),wLen=parseInt(d.l),lc=parseInt(d.lc);
              const ann=d.a==='1';
              const litCount=Math.max(0,Math.min(wLen,hcc-charOff));
              const isFullyLit=litCount>=lc;
              const charsInto=hcc-charOff;
              const isCurrent=(i===nextIdx)||(charsInto>=0&&!isFullyLit&&!ann);

              let color,underline=false;

              if(!hlWords){
                // Classic / silence-paused: uniform color, no per-word highlight
                color=ann?rgba(crgb,0.4):fc;
              } else if(ann){
                // Annotation: cue color with varying opacity
                color=isFullyLit?rgba(crgb,0.5):rgba(crgb,0.2);
              } else if(isFullyLit){
                // Already read: dimmed
                color=rgba(rgb,0.3);
              } else if(isCurrent){
                // Current / next word: medium + underline
                color=rgba(rgb,0.6);
                underline=true;
              } else {
                // Unread: full brightness
                color=fc;
              }

              sp.style.color=color;
              sp.style.textDecoration=underline?'underline':'none';
              sp.style.textDecorationColor=underline?color:'';
              sp.style.textUnderlineOffset=underline?'4px':'';

              // Track the active word for scrolling
              if(isCurrent||(!scrollTgt&&isFullyLit)){
                scrollTgt=sp;
              }
            }

            // Auto-scroll: keep active word centered
            if(scrollTgt){
              const p=document.getElementById('prompter'),
                    r=scrollTgt.getBoundingClientRect(),
                    pr=p.getBoundingClientRect(),
                    mid=pr.top+pr.height*0.4;
              if(r.top>mid+40||r.bottom<pr.top)
                scrollTgt.scrollIntoView({behavior:'smooth',block:'center'});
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
            wf.children[i].style.height=Math.max(3,l*32)+'px';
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
