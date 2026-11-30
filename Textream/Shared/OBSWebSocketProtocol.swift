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

struct OBSHelloInfo: Equatable, Sendable {
    let rpcVersion: Int
    let challenge: String?
    let salt: String?
}

enum OBSWebSocketProtocol {
    /// OBS WebSocket v5 EventSubscription bitmask for `Inputs` (`1 << 3 = 8`).
    static let inputsEventSubscription = 8

    /// OBS WebSocket v5 EventSubscription bitmask for `Outputs` (`1 << 6 = 64`),
    /// which delivers `RecordStateChanged` and `StreamStateChanged` events.
    static let outputsEventSubscription = 64

    /// Combined `Outputs | Inputs` subscription (`72`) for live capture safety monitoring (`#101a`).
    static let outputsAndInputsEventSubscription = outputsEventSubscription | inputsEventSubscription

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
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object["op"] as? Int
    }

    static func parseHello(from data: Data) -> OBSHelloInfo? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["op"] as? Int) == 0,
              let d = object["d"] as? [String: Any] else {
            return nil
        }
        let rpcVersion = d["rpcVersion"] as? Int ?? 1
        let auth = d["authentication"] as? [String: Any]
        let challenge = auth?["challenge"] as? String
        let salt = auth?["salt"] as? String
        return OBSHelloInfo(rpcVersion: rpcVersion, challenge: challenge, salt: salt)
    }

    static func makeIdentifyPayload(
        rpcVersion: Int = 1,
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

    static func parseRecordStateEvent(from data: Data) -> OBSRecordOutputState? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["op"] as? Int) == 5,
              let d = object["d"] as? [String: Any],
              (d["eventType"] as? String) == "RecordStateChanged",
              let eventData = d["eventData"] as? [String: Any],
              let stateString = eventData["outputState"] as? String else {
            return nil
        }
        return OBSRecordOutputState(rawValue: stateString)
    }

    static func parseStreamStateEvent(from data: Data) -> Bool? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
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
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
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
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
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
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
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
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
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
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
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
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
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
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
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
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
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
