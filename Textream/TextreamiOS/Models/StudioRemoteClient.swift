//
//  StudioRemoteClient.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Discovers nearby macOS Dante instances via Bonjour (_dante-director._tcp),
//  authenticates over native Network.framework WebSocket, browses/launches
//  Mac scripts, controls live sessions, and performs 1-RTT local Wi-Fi script sync.
//

import Foundation
import Network
import Observation

nonisolated struct DiscoveredStudioHost: Identifiable, Hashable, @unchecked Sendable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
    let supportsScripts: Bool
    let lanSyncEnabled: Bool

    init(
        id: String,
        name: String,
        endpoint: NWEndpoint,
        supportsScripts: Bool = false,
        lanSyncEnabled: Bool = false
    ) {
        self.id = id
        self.name = name
        self.endpoint = endpoint
        self.supportsScripts = supportsScripts
        self.lanSyncEnabled = lanSyncEnabled
    }
}

nonisolated enum StudioRemoteConnectionState: Equatable, Sendable {
    case idle
    case connecting(String)
    case authenticating(String)
    case connected(String)
    case failed(String)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isBusy: Bool {
        switch self {
        case .connecting, .authenticating:
            return true
        case .idle, .connected, .failed:
            return false
        }
    }

    var label: String {
        switch self {
        case .idle:                  return "Not Connected"
        case .connecting(let n):     return "Connecting to \(n)…"
        case .authenticating(let n): return "Authenticating with \(n)…"
        case .connected(let n):      return "Connected to \(n)"
        case .failed(let msg):       return msg
        }
    }
}

nonisolated enum StudioRemoteClientError: LocalizedError, Sendable, Equatable {
    case notConnected
    case lanSyncDisabled
    case timeout
    case cancelled
    case serverError(String)
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .notConnected:
            return "Not connected to a Mac over Wi-Fi."
        case .lanSyncDisabled:
            return "Local Wi-Fi Script Sync is turned off on the connected Mac."
        case .timeout:
            return "Wi-Fi script sync timed out waiting for Mac."
        case .cancelled:
            return "Wi-Fi script sync was cancelled."
        case .serverError(let message):
            return message
        case .encodingFailed:
            return "Unable to encode script sync payload."
        }
    }
}

@Observable
@MainActor
final class StudioRemoteClient: LANScriptSyncBridge {
    private(set) var discoveredHosts: [DiscoveredStudioHost] = []
    private(set) var connectionState: StudioRemoteConnectionState = .idle
    private(set) var remoteState: StudioRemoteState?
    private(set) var remoteScripts: [StudioRemoteScriptSummary] = []
    private(set) var remoteActiveScriptID: UUID?
    private(set) var isLoadingScripts: Bool = false
    private(set) var serverSupportsLANSync: Bool = false
    private(set) var lastCommandError: String?
    private(set) var isSearching = false
    private(set) var isLocalNetworkDenied = false
    private(set) var lastConnectedHostName: String?

    @ObservationIgnored var onLANSyncBecameAvailable: (() -> Void)?
    @ObservationIgnored var onRemoteLibraryChanged: (() -> Void)?

    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var discoveryGeneration: Int = 0
    @ObservationIgnored private var connection: NWConnection?
    @ObservationIgnored private var connectionGeneration: Int = 0
    @ObservationIgnored private var activeHostName: String = ""
    @ObservationIgnored private var lastEndpoint: NWEndpoint?
    @ObservationIgnored private var lastPairingPIN: String = ""
    @ObservationIgnored private var authTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var pendingSyncContinuations: [UUID: CheckedContinuation<[DanteScript], Error>] = [:]
    @ObservationIgnored private var pendingSyncTimeouts: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var cancelledSyncRequestIDs: Set<UUID> = []

    var isAuthenticated: Bool {
        connectionState.isConnected
    }

    var isLANSyncAvailable: Bool {
        isAuthenticated && serverSupportsLANSync
    }

    var connectedHostDisplayName: String? {
        guard isAuthenticated, !activeHostName.isEmpty else { return nil }
        return activeHostName
    }

    var canReconnect: Bool {
        lastEndpoint != nil && !activeHostName.isEmpty && !lastPairingPIN.isEmpty && !isAuthenticated
    }

    // MARK: - Bonjour Discovery

    func startDiscovery() {
        stopDiscovery()
        discoveryGeneration &+= 1
        let expectedGeneration = discoveryGeneration
        isLocalNetworkDenied = false

        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: StudioBonjour.serviceType,
            domain: nil
        )
        let params = NWParameters()
        params.includePeerToPeer = true
        let newBrowser = NWBrowser(for: descriptor, using: params)
        browser = newBrowser
        isSearching = true

        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            var dedupedByName: [String: DiscoveredStudioHost] = [:]
            for result in results {
                guard case let .service(name, _, _, _) = result.endpoint else { continue }
                var supportsScripts = false
                var lanSyncEnabled = false
                if case let .bonjour(txtRecord) = result.metadata {
                    let version = txtRecord[StudioBonjour.txtVersionKey]
                    let scriptsFlag = txtRecord[StudioBonjour.txtScriptsKey]
                    let syncFlag = txtRecord[StudioBonjour.txtLANSyncKey]
                    supportsScripts = (scriptsFlag == "1") || (version == StudioBonjour.protocolVersion)
                    lanSyncEnabled = (syncFlag == "1")
                }
                let candidate = DiscoveredStudioHost(
                    id: name,
                    name: name,
                    endpoint: result.endpoint,
                    supportsScripts: supportsScripts,
                    lanSyncEnabled: lanSyncEnabled
                )
                if let existing = dedupedByName[name] {
                    if !existing.lanSyncEnabled && candidate.lanSyncEnabled {
                        dedupedByName[name] = candidate
                    }
                } else {
                    dedupedByName[name] = candidate
                }
            }
            let hosts = dedupedByName.values.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
            Task { @MainActor [weak self] in
                guard let self, self.discoveryGeneration == expectedGeneration else { return }
                self.discoveredHosts = hosts
            }
        }

        newBrowser.stateUpdateHandler = { [weak self] state in
            let denied: Bool
            let stopped: Bool
            switch state {
            case .waiting(let error):
                denied = Self.isPolicyDenied(error)
                stopped = denied
            case .failed(let error):
                denied = Self.isPolicyDenied(error)
                stopped = true
            case .cancelled:
                denied = false
                stopped = true
            default:
                denied = false
                stopped = false
            }
            Task { @MainActor [weak self] in
                guard let self, self.discoveryGeneration == expectedGeneration else { return }
                if denied {
                    self.isLocalNetworkDenied = true
                }
                if stopped {
                    self.isSearching = false
                }
            }
        }
        newBrowser.start(queue: .main)
    }

    func stopDiscovery() {
        discoveryGeneration &+= 1
        browser?.cancel()
        browser = nil
        isSearching = false
    }

    // MARK: - Connection Lifecycle

    func connect(to host: DiscoveredStudioHost, pairingPIN: String) {
        connect(endpoint: host.endpoint, displayName: host.name, pairingPIN: pairingPIN)
    }

    func connectManual(host: String, port: UInt16, pairingPIN: String) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
            connectionState = .failed("Enter a valid Mac IP/hostname and WebSocket port.")
            return
        }
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(trimmed), port: nwPort)
        connect(endpoint: endpoint, displayName: "\(trimmed):\(port)", pairingPIN: pairingPIN)
    }

    func reconnect() {
        guard let endpoint = lastEndpoint, !activeHostName.isEmpty, !lastPairingPIN.isEmpty else { return }
        connect(endpoint: endpoint, displayName: activeHostName, pairingPIN: lastPairingPIN)
    }

    func disconnect(clearReconnectTarget: Bool = false) {
        connectionGeneration &+= 1
        authTimeoutTask?.cancel()
        authTimeoutTask = nil
        failAllPendingSyncs(with: StudioRemoteClientError.notConnected)
        connection?.cancel()
        connection = nil
        remoteState = nil
        remoteScripts = []
        remoteActiveScriptID = nil
        serverSupportsLANSync = false
        isLoadingScripts = false
        lastCommandError = nil
        if clearReconnectTarget {
            lastEndpoint = nil
            lastPairingPIN = ""
            activeHostName = ""
            lastConnectedHostName = nil
        }
        connectionState = .idle
    }

    func prepareForBackground() {
        stopDiscovery()
        if connection != nil {
            disconnect(clearReconnectTarget: false)
        }
    }

    private func connect(endpoint: NWEndpoint, displayName: String, pairingPIN: String) {
        let trimmedPIN = pairingPIN.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPIN.isEmpty else {
            connectionState = .failed("Enter the 6-digit pairing PIN shown on your Mac.")
            return
        }

        disconnect(clearReconnectTarget: false)
        let generation = connectionGeneration
        activeHostName = displayName
        lastConnectedHostName = displayName
        lastEndpoint = endpoint
        lastPairingPIN = trimmedPIN
        connectionState = .connecting(displayName)

        let params = NWParameters.tcp
        params.includePeerToPeer = true
        if let tcpOptions = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = 15
            tcpOptions.keepaliveInterval = 5
            tcpOptions.keepaliveCount = 3
        }
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.maximumMessageSize = StudioBonjour.maxWebSocketFrameBytes
        wsOptions.autoReplyPing = true
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let conn = NWConnection(to: endpoint, using: params)
        connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            enum MappedState: Sendable {
                case ready
                case waitingDenied
                case failed(String)
                case cancelled
                case other
            }
            let mapped: MappedState
            switch state {
            case .ready:
                mapped = .ready
            case .waiting(let error):
                mapped = Self.isPolicyDenied(error) ? .waitingDenied : .other
            case .failed(let error):
                if Self.isPolicyDenied(error) {
                    mapped = .waitingDenied
                } else {
                    mapped = .failed(error.localizedDescription)
                }
            case .cancelled:
                mapped = .cancelled
            default:
                mapped = .other
            }

            Task { @MainActor [weak self] in
                guard let self, self.connectionGeneration == generation else { return }
                switch mapped {
                case .ready:
                    self.connectionState = .authenticating(displayName)
                    self.startAuthTimeout(generation: generation, displayName: displayName)
                    self.sendCommand(StudioRemoteCommand(action: .auth, text: self.lastPairingPIN))
                    self.receiveNextMessage(generation: generation)
                case .waitingDenied:
                    self.isLocalNetworkDenied = true
                    self.authTimeoutTask?.cancel()
                    self.authTimeoutTask = nil
                    self.failAllPendingSyncs(with: StudioRemoteClientError.notConnected)
                    self.connectionGeneration &+= 1
                    self.connection?.cancel()
                    self.connection = nil
                    self.connectionState = .failed("Local Network access denied. Enable Dante in iOS Settings → Privacy & Security → Local Network.")
                case .failed(let failureText):
                    self.authTimeoutTask?.cancel()
                    self.authTimeoutTask = nil
                    self.failAllPendingSyncs(with: StudioRemoteClientError.notConnected)
                    self.connection = nil
                    self.connectionState = .failed("Connection failed: \(failureText)")
                case .cancelled:
                    self.authTimeoutTask?.cancel()
                    self.authTimeoutTask = nil
                    self.failAllPendingSyncs(with: StudioRemoteClientError.notConnected)
                    if self.connectionState.isConnected || self.connectionState.isBusy {
                        self.connectionState = .idle
                    }
                    self.connection = nil
                case .other:
                    break
                }
            }
        }
        conn.start(queue: .main)
    }

    private func startAuthTimeout(generation: Int, displayName: String) {
        authTimeoutTask?.cancel()
        authTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self, self.connectionGeneration == generation else { return }
            if case .authenticating = self.connectionState {
                self.failAllPendingSyncs(with: StudioRemoteClientError.timeout)
                self.connectionGeneration &+= 1
                self.connection?.cancel()
                self.connection = nil
                self.connectionState = .failed("Timed out authenticating with \(displayName). Check your pairing PIN and Mac status.")
            }
        }
    }

    private func receiveNextMessage(generation: Int) {
        guard let conn = connection, connectionGeneration == generation else { return }
        conn.receiveMessage { [weak self] data, context, isComplete, error in
            let isCloseFrame = (context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata)?.opcode == .close
            let errorMessage = error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.connectionGeneration == generation else { return }

                if isCloseFrame {
                    self.handleRemoteDisconnect(message: nil)
                    return
                }
                if let errorMessage {
                    self.handleRemoteDisconnect(message: "Disconnected: \(errorMessage)")
                    return
                }
                if data == nil && isComplete {
                    self.handleRemoteDisconnect(message: nil)
                    return
                }
                if !isComplete {
                    self.handleRemoteDisconnect(message: "Received an incomplete or oversized message from Mac.")
                    return
                }
                if let data {
                    self.handleIncomingData(data)
                }
                if self.connectionGeneration == generation, self.connection != nil {
                    self.receiveNextMessage(generation: generation)
                }
            }
        }
    }

    private func handleRemoteDisconnect(message: String?) {
        authTimeoutTask?.cancel()
        authTimeoutTask = nil
        failAllPendingSyncs(with: StudioRemoteClientError.notConnected)
        connectionGeneration &+= 1
        connection?.cancel()
        connection = nil
        remoteState = nil
        isLoadingScripts = false
        serverSupportsLANSync = false
        if let message {
            connectionState = .failed(message)
        } else {
            connectionState = .idle
        }
    }

    // MARK: - Inbound Message Handling (Internal for Unit Tests)

    func handleIncomingData(_ data: Data) {
        guard let message = StudioRemoteServerMessage.decode(from: data) else { return }

        switch message {
        case .state(let state):
            let justAuthenticated = promoteToConnectedIfAuthenticating()
            remoteState = state
            if let activeID = state.activeScriptID {
                remoteActiveScriptID = activeID
            }
            if justAuthenticated {
                requestScriptList()
            }

        case .scriptList(let payload):
            _ = promoteToConnectedIfAuthenticating()
            let wasLANSyncAvailable = isLANSyncAvailable
            remoteScripts = payload.scripts
            remoteActiveScriptID = payload.activeScriptID
            serverSupportsLANSync = payload.lanSyncEnabled
            isLoadingScripts = false
            if !wasLANSyncAvailable && isLANSyncAvailable {
                onLANSyncBecameAvailable?()
            }

        case .syncPayload(let payload):
            _ = promoteToConnectedIfAuthenticating()
            if let requestID = payload.requestID {
                resolvePendingSync(requestID: requestID, result: .success(payload.scripts))
            } else {
                let ids = Array(pendingSyncContinuations.keys)
                for id in ids {
                    resolvePendingSync(requestID: id, result: .success(payload.scripts))
                }
            }

        case .commandResult(let result):
            if result.action == .auth && !result.ok {
                lastPairingPIN = ""
                authTimeoutTask?.cancel()
                authTimeoutTask = nil
                failAllPendingSyncs(with: StudioRemoteClientError.serverError(result.message ?? "Invalid pairing PIN."))
                connectionGeneration &+= 1
                connection?.cancel()
                connection = nil
                remoteState = nil
                remoteScripts = []
                remoteActiveScriptID = nil
                serverSupportsLANSync = false
                isLoadingScripts = false
                connectionState = .failed(result.message ?? "Invalid pairing PIN.")
                return
            }

            if result.action == .syncScripts && !result.ok {
                let error = StudioRemoteClientError.serverError(result.message ?? "Wi-Fi script sync failed on Mac.")
                if let requestID = result.requestID {
                    resolvePendingSync(requestID: requestID, result: .failure(error))
                } else {
                    failAllPendingSyncs(with: error)
                }
                lastCommandError = error.localizedDescription
                return
            }

            if result.ok {
                lastCommandError = nil
                if let activeID = result.activeScriptID {
                    remoteActiveScriptID = activeID
                }
            } else {
                lastCommandError = result.message ?? "Command failed on Mac."
            }

        case .libraryChanged(let changed):
            let wasLANSyncAvailable = isLANSyncAvailable
            serverSupportsLANSync = changed.lanSyncEnabled
            if isAuthenticated {
                requestScriptList()
            }
            if isLANSyncAvailable {
                if !wasLANSyncAvailable {
                    onLANSyncBecameAvailable?()
                } else {
                    onRemoteLibraryChanged?()
                }
            }
        }
    }

    @discardableResult
    private func promoteToConnectedIfAuthenticating() -> Bool {
        guard case .authenticating(let hostName) = connectionState else { return false }
        authTimeoutTask?.cancel()
        authTimeoutTask = nil
        connectionState = .connected(hostName)
        return true
    }

    // MARK: - Outbound Commands

    @discardableResult
    func sendCommand(_ command: StudioRemoteCommand) -> Bool {
        guard let conn = connection,
              let data = try? StudioRemoteCodec.makeEncoder().encode(command) else {
            return false
        }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "ws", metadata: [meta])
        conn.send(content: data, contentContext: ctx, completion: .idempotent)
        return true
    }

    // MARK: - 1-RTT Local Wi-Fi Script Sync Bridge

    func syncScripts(localScripts: [DanteScript]) async throws -> [DanteScript] {
        guard isAuthenticated else {
            throw StudioRemoteClientError.notConnected
        }
        guard serverSupportsLANSync else {
            throw StudioRemoteClientError.lanSyncDisabled
        }

        let requestID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if cancelledSyncRequestIDs.remove(requestID) != nil {
                    continuation.resume(throwing: StudioRemoteClientError.cancelled)
                    return
                }

                pendingSyncContinuations[requestID] = continuation
                pendingSyncTimeouts[requestID] = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(10))
                    guard !Task.isCancelled, let self else { return }
                    self.resolvePendingSync(requestID: requestID, result: .failure(StudioRemoteClientError.timeout))
                }

                let command = StudioRemoteCommand(
                    action: .syncScripts,
                    scripts: localScripts,
                    requestID: requestID
                )
                if !sendCommand(command) {
                    resolvePendingSync(requestID: requestID, result: .failure(StudioRemoteClientError.encodingFailed))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.pendingSyncContinuations[requestID] != nil {
                    self.resolvePendingSync(requestID: requestID, result: .failure(StudioRemoteClientError.cancelled))
                } else {
                    self.cancelledSyncRequestIDs.insert(requestID)
                }
            }
        }
    }

    private func resolvePendingSync(requestID: UUID, result: Result<[DanteScript], Error>) {
        pendingSyncTimeouts.removeValue(forKey: requestID)?.cancel()
        cancelledSyncRequestIDs.remove(requestID)
        guard let continuation = pendingSyncContinuations.removeValue(forKey: requestID) else { return }
        switch result {
        case .success(let scripts):
            continuation.resume(returning: scripts)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }

    private func failAllPendingSyncs(with error: Error) {
        let ids = Array(pendingSyncContinuations.keys)
        for id in ids {
            resolvePendingSync(requestID: id, result: .failure(error))
        }
        cancelledSyncRequestIDs.removeAll()
    }

    // MARK: - Script Browser & Session Launcher Actions

    func requestScriptList() {
        guard isAuthenticated else { return }
        isLoadingScripts = true
        _ = sendCommand(StudioRemoteCommand(action: .listScripts))
    }

    func startScript(id: UUID, pageIndex: Int? = nil) {
        guard isAuthenticated else { return }
        lastCommandError = nil
        _ = sendCommand(StudioRemoteCommand(action: .startScript, scriptID: id, pageIndex: pageIndex))
    }

    func restartTake() {
        guard isAuthenticated else { return }
        lastCommandError = nil
        _ = sendCommand(StudioRemoteCommand(action: .restartTake))
    }

    func clearCommandError() {
        lastCommandError = nil
    }

    // MARK: - Studio Transport Actions

    func toggleListening() {
        _ = sendCommand(StudioRemoteCommand(action: .toggleListening))
    }

    func rewindSentence() {
        _ = sendCommand(StudioRemoteCommand(action: .rewindSentence))
    }

    func nextPage() {
        _ = sendCommand(StudioRemoteCommand(action: .nextPage))
    }

    func previousPage() {
        _ = sendCommand(StudioRemoteCommand(action: .previousPage))
    }

    func adjustSpeed(delta: Double) {
        _ = sendCommand(StudioRemoteCommand(action: .adjustSpeed, delta: delta))
    }

    func dropMarker(label: String = "Remote Marker") {
        _ = sendCommand(StudioRemoteCommand(action: .dropMarker, label: label))
    }

    func stopSession() {
        _ = sendCommand(StudioRemoteCommand(action: .stop))
    }

    // MARK: - Helpers

    nonisolated private static func isPolicyDenied(_ error: NWError) -> Bool {
        switch error {
        case .dns(let code):
            return code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied)
        case .posix(let code):
            return code == .EPERM || code == .EACCES
        default:
            return false
        }
    }
}
