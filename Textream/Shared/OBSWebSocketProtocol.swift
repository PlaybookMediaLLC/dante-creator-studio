//
//  OBSWebSocketProtocol.swift
//  Dante for Creators
//
//  Zero-dependency OBS WebSocket v5 protocol helpers (SHA-256 challenge/salt
//  authentication, Identify payload builder, and RecordStateChanged parser).
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

enum OBSConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(String)
    case error(String)

    var label: String {
        switch self {
        case .disconnected:     return "Disconnected"
        case .connecting:       return "Connecting…"
        case .connected(let h): return "Connected (\(h))"
        case .error(let msg):   return msg
        }
    }

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }
}

nonisolated enum OBSRecordingState: Equatable, Sendable {
    case idle
    case active(recording: Bool, streaming: Bool)
    case unknownDisconnected

    var isLiveOrUnknown: Bool {
        switch self {
        case .idle:
            return false
        case .active(let recording, let streaming):
            return recording || streaming
        case .unknownDisconnected:
            return true
        }
    }
}

nonisolated struct OBSInputDescriptor: Equatable, Sendable {
    let inputName: String
    let inputKind: String
    let isMuted: Bool

    /// Known macOS / OBS desktop audio capture input kinds that can capture system audio
    /// without any virtual loopback device installed.
    static let desktopAudioCaptureKinds: Set<String> = [
        "sck_audio_capture",
        "mac_screen_capture",
        "coreaudio_output_capture",
        "screen_capture",
    ]

    var isUnmutedDesktopAudioCapture: Bool {
        !isMuted && Self.desktopAudioCaptureKinds.contains(inputKind.lowercased())
    }
}

enum OBSRecordOutputState: String, Equatable, Sendable {
    case starting = "OBS_WEBSOCKET_OUTPUT_STARTING"
    case started  = "OBS_WEBSOCKET_OUTPUT_STARTED"
    case stopping = "OBS_WEBSOCKET_OUTPUT_STOPPING"
    case stopped  = "OBS_WEBSOCKET_OUTPUT_STOPPED"
    case paused   = "OBS_WEBSOCKET_OUTPUT_PAUSED"
    case resumed  = "OBS_WEBSOCKET_OUTPUT_RESUMED"
}

enum OBSWebSocketCloseCode: Int, Equatable, Sendable {
    case notIdentified = 4007
    case alreadyIdentified = 4008
    case authenticationFailed = 4009
    case unsupportedRpcVersion = 4010
    case sessionInvalidated = 4011
    case unsupportedFeature = 4012
}

enum OBSRequestType: String, Equatable, Sendable {
    case startRecord = "StartRecord"
    case stopRecord = "StopRecord"
    case getRecordStatus = "GetRecordStatus"
}

struct OBSRequestResponse: Equatable, Sendable {
    static let statusOK = 100
    static let statusNotReady = 203
    static let statusCannotAct = 207
    static let statusOutputRunning = 500
    static let statusOutputNotRunning = 501
    static let statusOutputDisabled = 504

    let requestType: String
    let requestId: String
    let result: Bool
    let statusCode: Int
    let comment: String?
    let outputActive: Bool?
    let outputPaused: Bool?
    let outputDurationMs: Int?
    let outputFilename: String?
}

struct OBSRecordStateEvent: Equatable, Sendable {
    let outputState: OBSRecordOutputState
    let outputActive: Bool
    let outputFilename: String?
}

struct OBSHelloInfo: Equatable, Sendable {
    let rpcVersion: Int
    let challenge: String?
    let salt: String?
}

enum OBSWebSocketProtocol {
    /// OBS WebSocket v5 RPC protocol version implemented by Dante.
    static let supportedRPCVersion = 1

    /// OBS WebSocket v5 EventSubscription bitmask for `Inputs` (`1 << 3 = 8`).
    static let inputsEventSubscription = 8

    /// OBS WebSocket v5 EventSubscription bitmask for `Outputs` (`1 << 6 = 64`),
    /// which delivers `RecordStateChanged` and `StreamStateChanged` events.
    static let outputsEventSubscription = 64

    /// Combined `Outputs | Inputs` subscription (`72`) for live capture safety monitoring (`#101a`).
    static let outputsAndInputsEventSubscription = outputsEventSubscription | inputsEventSubscription

    /// Maximum accepted incoming WebSocket frame size (64 KiB) to guard against LAN/MITM DoS.
    static let maxIncomingFrameBytes = 65_536

    // MARK: - Strict Wire Decodable Models (eliminates NSNumber/CFBoolean bridging ambiguity)

    private struct OpcodeEnvelope: Decodable {
        let op: Int
    }

    private struct HelloEnvelope: Decodable {
        struct Auth: Decodable {
            let challenge: String?
            let salt: String?
        }
        struct Payload: Decodable {
            let rpcVersion: Int?
            let authentication: Auth?
        }
        let op: Int
        let d: Payload
    }

    private struct EventEnvelope: Decodable {
        struct EventData: Decodable {
            let outputActive: Bool?
            let outputState: String?
            let outputPath: String?
        }
        struct Payload: Decodable {
            let eventType: String
            let eventData: EventData?
        }
        let op: Int
        let d: Payload
    }

    private struct RequestResponseEnvelope: Decodable {
        struct Status: Decodable {
            let result: Bool
            let code: Int
            let comment: String?
        }
        struct ResponseData: Decodable {
            let outputActive: Bool?
            let outputPaused: Bool?
            let outputDuration: Double?
            let outputPath: String?
        }
        struct Payload: Decodable {
            let requestType: String
            let requestId: String
            let requestStatus: Status
            let responseData: ResponseData?
        }
        let op: Int
        let d: Payload
    }

    /// Computes the OBS WebSocket v5 authentication string:
    /// 1. secret = Base64(SHA256(password + salt))
    /// 2. auth   = Base64(SHA256(secret + challenge))
    static func computeAuthenticationString(
        password: String,
        salt: String,
        challenge: String
    ) -> String {
        #if canImport(CryptoKit)
        let firstInput = Data((password + salt).utf8)
        let secretDigest = SHA256.hash(data: firstInput)
        let secretBase64 = Data(secretDigest).base64EncodedString()

        let secondInput = Data((secretBase64 + challenge).utf8)
        let authDigest = SHA256.hash(data: secondInput)
        return Data(authDigest).base64EncodedString()
        #else
        return ""
        #endif
    }

    static func parseOpcode(from data: Data) -> Int? {
        guard data.count <= maxIncomingFrameBytes else { return nil }
        return try? JSONDecoder().decode(OpcodeEnvelope.self, from: data).op
    }

    static func parseHello(from data: Data) -> OBSHelloInfo? {
        guard data.count <= maxIncomingFrameBytes,
              let envelope = try? JSONDecoder().decode(HelloEnvelope.self, from: data),
              envelope.op == 0 else {
            return nil
        }
        let rpcVersion = envelope.d.rpcVersion ?? supportedRPCVersion
        let challenge = cappedToken(envelope.d.authentication?.challenge, maxLength: 256)
        let salt = cappedToken(envelope.d.authentication?.salt, maxLength: 256)
        return OBSHelloInfo(rpcVersion: rpcVersion, challenge: challenge, salt: salt)
    }

    static func makeIdentifyPayload(
        rpcVersion: Int = supportedRPCVersion,
        authentication: String? = nil,
        eventSubscriptions: Int = outputsEventSubscription
    ) -> Data? {
        var d: [String: Any] = [
            "rpcVersion": rpcVersion,
            "eventSubscriptions": eventSubscriptions
        ]
        if let authentication, !authentication.isEmpty {
            d["authentication"] = authentication
        }
        let message: [String: Any] = [
            "op": 1,
            "d": d
        ]
        return try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
    }

    static func makeRequestPayload(
        requestType: OBSRequestType,
        requestId: String = UUID().uuidString,
        requestData: [String: Any]? = nil
    ) -> Data? {
        guard !requestId.isEmpty else { return nil }
        var d: [String: Any] = [
            "requestType": requestType.rawValue,
            "requestId": requestId
        ]
        if let requestData, !requestData.isEmpty {
            d["requestData"] = requestData
        }
        let message: [String: Any] = [
            "op": 6,
            "d": d
        ]
        return try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
    }

    static func makeGetInputListPayload(requestId: String = "dante-get-inputs") -> Data? {
        let message: [String: Any] = [
            "op": 6,
            "d": [
                "requestType": "GetInputList",
                "requestId": requestId,
            ]
        ]
        return try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
    }

    static func makeGetInputMutePayload(inputName: String, requestId: String) -> Data? {
        let message: [String: Any] = [
            "op": 6,
            "d": [
                "requestType": "GetInputMute",
                "requestId": requestId,
                "requestData": ["inputName": inputName]
            ]
        ]
        return try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
    }

    static func makeGetRecordStatusPayload(requestId: String = "dante-get-record-status") -> Data? {
        let message: [String: Any] = [
            "op": 6,
            "d": [
                "requestType": "GetRecordStatus",
                "requestId": requestId,
            ]
        ]
        return try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
    }

    static func makeGetStreamStatusPayload(requestId: String = "dante-get-stream-status") -> Data? {
        let message: [String: Any] = [
            "op": 6,
            "d": [
                "requestType": "GetStreamStatus",
                "requestId": requestId,
            ]
        ]
        return try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])
    }

    static func parseRequestResponse(from data: Data) -> OBSRequestResponse? {
        guard data.count <= maxIncomingFrameBytes,
              let envelope = try? JSONDecoder().decode(RequestResponseEnvelope.self, from: data),
              envelope.op == 7,
              !envelope.d.requestId.isEmpty,
              envelope.d.requestId.count <= 128,
              !envelope.d.requestType.isEmpty,
              envelope.d.requestType.count <= 128 else {
            return nil
        }
        let responseData = envelope.d.responseData
        let durationMs: Int?
        let maxReasonableDurationMs = 31_536_000_000.0 // 1 year in milliseconds, well below 2^53
        if let rawDuration = responseData?.outputDuration,
           rawDuration.isFinite,
           rawDuration >= 0,
           rawDuration <= maxReasonableDurationMs {
            durationMs = Int(exactly: rawDuration.rounded())
        } else {
            durationMs = nil
        }
        return OBSRequestResponse(
            requestType: envelope.d.requestType,
            requestId: envelope.d.requestId,
            result: envelope.d.requestStatus.result,
            statusCode: envelope.d.requestStatus.code,
            comment: sanitizeComment(envelope.d.requestStatus.comment),
            outputActive: responseData?.outputActive,
            outputPaused: responseData?.outputPaused,
            outputDurationMs: durationMs,
            outputFilename: sanitizeOutputFilename(responseData?.outputPath)
        )
    }

    private struct IdentifiedEnvelope: Decodable {
        struct Payload: Decodable {
            let negotiatedRpcVersion: Int
        }
        let op: Int
        let d: Payload
    }

    static func parseIdentified(from data: Data) -> Int? {
        guard data.count <= maxIncomingFrameBytes,
              let envelope = try? JSONDecoder().decode(IdentifiedEnvelope.self, from: data),
              envelope.op == 2 else {
            return nil
        }
        return envelope.d.negotiatedRpcVersion
    }

    static func parseRecordStateEventDetails(from data: Data) -> OBSRecordStateEvent? {
        guard data.count <= maxIncomingFrameBytes,
              let envelope = try? JSONDecoder().decode(EventEnvelope.self, from: data),
              envelope.op == 5,
              envelope.d.eventType == "RecordStateChanged",
              let eventData = envelope.d.eventData,
              let stateString = eventData.outputState,
              let state = OBSRecordOutputState(rawValue: stateString) else {
            return nil
        }
        return OBSRecordStateEvent(
            outputState: state,
            outputActive: eventData.outputActive ?? (state == .started || state == .resumed),
            outputFilename: sanitizeOutputFilename(eventData.outputPath)
        )
    }

    static func parseRecordStateEvent(from data: Data) -> OBSRecordOutputState? {
        parseRecordStateEventDetails(from: data)?.outputState
    }

    /// Extracts a safe display-only basename from an OBS output path (supporting both POSIX `/`
    /// and Windows `\` separators) so full user directories are never stored or exposed.
    nonisolated static func sanitizeOutputFilename(_ rawPath: String?) -> String? {
        guard let rawPath else { return nil }
        let stripped = stripControlAndBidiScalars(rawPath)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty else { return nil }
        // Trailing slash indicates a directory path, not a recording filename.
        guard !stripped.hasSuffix("/"), !stripped.hasSuffix("\\"), !stripped.hasSuffix(":") else {
            return nil
        }

        // Pure string split on POSIX `/`, Windows `\`, and drive/volume `:` separators.
        let parts = stripped.split(whereSeparator: { $0 == "/" || $0 == "\\" || $0 == ":" })
        guard let last = parts.last else { return nil }
        let filename = String(last).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !filename.isEmpty, filename != ".", filename != ".." else { return nil }
        return filename.count > 255 ? String(filename.prefix(255)) : filename
    }

    private static func cappedToken(_ raw: String?, maxLength: Int) -> String? {
        guard let raw, !raw.isEmpty, raw.count <= maxLength else { return nil }
        return raw
    }

    private static func sanitizeComment(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = stripControlAndBidiScalars(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return cleaned.count > 256 ? String(cleaned.prefix(256)) : cleaned
    }

    nonisolated private static func stripControlAndBidiScalars(_ text: String) -> String {
        let filtered = text.unicodeScalars.filter { scalar in
            let v = scalar.value
            // Strip C0 controls, DEL, C1 controls, XML non-characters, and Unicode line separators.
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) { return false }
            if v == 0xFFFE || v == 0xFFFF || v == 0x2028 || v == 0x2029 { return false }
            // Strip Unicode bidirectional marks, overrides, and isolates.
            if v == 0x061C || v == 0x200E || v == 0x200F { return false }
            if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return false }
            return true
        }
        return String(String.UnicodeScalarView(filtered))
    }

    static func parseStreamStateEvent(from data: Data) -> Bool? {
        guard data.count <= maxIncomingFrameBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["op"] as? Int) == 5,
              let d = object["d"] as? [String: Any],
              (d["eventType"] as? String) == "StreamStateChanged",
              let eventData = d["eventData"] as? [String: Any],
              let outputActive = eventData["outputActive"] as? Bool else {
            return nil
        }
        return outputActive
    }

    static func parseInputMuteStateChangedEvent(from data: Data) -> (inputName: String, isMuted: Bool)? {
        guard data.count <= maxIncomingFrameBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["op"] as? Int) == 5,
              let d = object["d"] as? [String: Any],
              (d["eventType"] as? String) == "InputMuteStateChanged",
              let eventData = d["eventData"] as? [String: Any],
              let inputName = eventData["inputName"] as? String,
              let isMuted = eventData["inputMuted"] as? Bool else {
            return nil
        }
        return (inputName, isMuted)
    }

    static func parseInputCreatedEvent(from data: Data) -> OBSInputDescriptor? {
        guard data.count <= maxIncomingFrameBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["op"] as? Int) == 5,
              let d = object["d"] as? [String: Any],
              (d["eventType"] as? String) == "InputCreated",
              let eventData = d["eventData"] as? [String: Any],
              let inputName = eventData["inputName"] as? String,
              let inputKind = eventData["inputKind"] as? String else {
            return nil
        }
        // Fail-closed: assume newly created input is unmuted until GetInputMute confirms otherwise
        return OBSInputDescriptor(inputName: inputName, inputKind: inputKind, isMuted: false)
    }

    static func parseInputRemovedEvent(from data: Data) -> String? {
        guard data.count <= maxIncomingFrameBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["op"] as? Int) == 5,
              let d = object["d"] as? [String: Any],
              (d["eventType"] as? String) == "InputRemoved",
              let eventData = d["eventData"] as? [String: Any],
              let inputName = eventData["inputName"] as? String else {
            return nil
        }
        return inputName
    }

    static func parseInputNameChangedEvent(from data: Data) -> (oldName: String, newName: String)? {
        guard data.count <= maxIncomingFrameBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["op"] as? Int) == 5,
              let d = object["d"] as? [String: Any],
              (d["eventType"] as? String) == "InputNameChanged",
              let eventData = d["eventData"] as? [String: Any],
              let oldName = eventData["oldInputName"] as? String,
              let newName = eventData["inputName"] as? String else {
            return nil
        }
        return (oldName, newName)
    }

    static func parseGetInputListResponse(from data: Data) -> [OBSInputDescriptor]? {
        guard data.count <= maxIncomingFrameBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["op"] as? Int) == 7,
              let d = object["d"] as? [String: Any],
              (d["requestType"] as? String) == "GetInputList",
              let responseData = d["responseData"] as? [String: Any],
              let rawInputs = responseData["inputs"] as? [[String: Any]] else {
            return nil
        }
        return rawInputs.compactMap { item in
            guard let name = item["inputName"] as? String,
                  let kind = item["inputKind"] as? String else {
                return nil
            }
            let muted = (item["inputMuted"] as? Bool) ?? false
            return OBSInputDescriptor(inputName: name, inputKind: kind, isMuted: muted)
        }
    }

    static func parseGetInputMuteResponse(from data: Data) -> (requestId: String, isMuted: Bool)? {
        guard data.count <= maxIncomingFrameBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["op"] as? Int) == 7,
              let d = object["d"] as? [String: Any],
              (d["requestType"] as? String) == "GetInputMute",
              let requestId = d["requestId"] as? String,
              let responseData = d["responseData"] as? [String: Any],
              let isMuted = responseData["inputMuted"] as? Bool else {
            return nil
        }
        return (requestId, isMuted)
    }

    static func parseGetRecordStatusResponse(from data: Data) -> Bool? {
        guard data.count <= maxIncomingFrameBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["op"] as? Int) == 7,
              let d = object["d"] as? [String: Any],
              (d["requestType"] as? String) == "GetRecordStatus",
              let responseData = d["responseData"] as? [String: Any],
              let active = responseData["outputActive"] as? Bool else {
            return nil
        }
        return active
    }

    static func parseGetStreamStatusResponse(from data: Data) -> Bool? {
        guard data.count <= maxIncomingFrameBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["op"] as? Int) == 7,
              let d = object["d"] as? [String: Any],
              (d["requestType"] as? String) == "GetStreamStatus",
              let responseData = d["responseData"] as? [String: Any],
              let active = responseData["outputActive"] as? Bool else {
            return nil
        }
        return active
    }
}
