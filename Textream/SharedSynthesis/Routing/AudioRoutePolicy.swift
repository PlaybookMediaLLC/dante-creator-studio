//
//  AudioRoutePolicy.swift
//  Dante for Creators
//
//  Strict audio routing isolation modes and fail-closed hardware output route
//  classification for macOS (Core Audio) and iOS (AVAudioSession) (`#101a`).
//

@preconcurrency import AVFoundation
import DanteSynthesisKit
import Foundation

#if os(macOS)
import AudioToolbox
import CoreAudio
#endif

nonisolated enum AudioIsolationMode: String, Codable, CaseIterable, Hashable, Sendable {
    /// Listening/auditioning only. No microphone permission required; pauses/blocks dictation.
    case playbackOnly
    /// Turn-based practice: reference speaks while `AudioInputGate` is closed, followed by
    /// hardware-aware `.dataPlayedBack` acoustic tail drain before mic capture opens.
    case turnBasedRehearsal
    /// Fail-closed live recording private cues (default OFF). Requires verified isolated
    /// wired/secondary headphone output and zero desktop-audio capture hazard.
    case liveRecordingWithPrivateCues
}

nonisolated enum OutputPortKind: String, Codable, Equatable, Hashable, Sendable {
    case wiredHeadphones
    case usbAudioInterface
    case bluetoothA2DP
    case bluetoothHFP
    case bluetoothLE
    case airPlay
    case builtInSpeaker
    case builtInReceiver
    case hdmi
    case carAudio
    case virtualLoopback
    case unknown
}

nonisolated struct OutputRouteDescriptor: Equatable, Hashable, Sendable {
    let identifier: String
    let name: String
    let portKind: OutputPortKind
    let isDefaultSystemOutput: Bool
    let isJackConnected: Bool
    let outputLatencySeconds: TimeInterval

    init(
        identifier: String,
        name: String,
        portKind: OutputPortKind,
        isDefaultSystemOutput: Bool = true,
        isJackConnected: Bool = true,
        outputLatencySeconds: TimeInterval = 0.02
    ) {
        self.identifier = identifier
        self.name = name
        self.portKind = portKind
        self.isDefaultSystemOutput = isDefaultSystemOutput
        self.isJackConnected = isJackConnected
        self.outputLatencySeconds = outputLatencySeconds
    }

    var isBluetooth: Bool {
        portKind == .bluetoothA2DP || portKind == .bluetoothHFP || portKind == .bluetoothLE
    }
}

nonisolated struct PrivateCueRouteDecision: Equatable, Sendable {
    let isAllowed: Bool
    let isHeadphoneClass: Bool
    let reason: String
}

nonisolated enum AudioRoutePolicy {
    /// Virtual loopback, aggregate, capture, and conferencing drivers that must NEVER be accepted
    /// as isolated private cue outputs during live recording.
    static let deniedDeviceNameSubstrings: [String] = [
        "blackhole",
        "loopback",
        "soundflower",
        "vb-cable",
        "vbcable",
        "zoomaudiodevice",
        "krisp",
        "obs virtual",
        "multi-output",
        "aggregate",
        "teams audio",
        "background music",
        "existential audio",
        "virtual",
        "wave link",
        "elgato",
        "rogue amoeba",
        "ecamm",
        "screenflow",
        "telestream",
        "camtasia",
        "ndi",
        "dante virtual",
        "audinate",
        "rode connect",
        "voicemeeter",
        "continuity",
    ]

    static func isDeniedVirtualDeviceName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return deniedDeviceNameSubstrings.contains { lower.contains($0) }
    }

    /// Evaluates whether a route may carry private spoken cues during active recording.
    /// Strictly fail-closed across macOS and iOS (`#101a`).
    static func evaluateLivePrivateCueRoute(
        route: OutputRouteDescriptor,
        isMacOS: Bool,
        livePrivateCuesOptIn: Bool,
        screenCaptureDisclosureAccepted: Bool,
        usbLoopbackVerified: Bool,
        obsRecordingState: OBSRecordingState = .idle,
        obsHasUnmutedDesktopAudioCapture: Bool = false
    ) -> PrivateCueRouteDecision {
        guard livePrivateCuesOptIn else {
            return PrivateCueRouteDecision(
                isAllowed: false,
                isHeadphoneClass: false,
                reason: "Private live cues are disabled by default. Enable them in Speech Synthesis settings."
            )
        }

        if isDeniedVirtualDeviceName(route.name) || route.portKind == .virtualLoopback {
            return PrivateCueRouteDecision(
                isAllowed: false,
                isHeadphoneClass: false,
                reason: "Virtual or loopback audio device '\(route.name)' is blocked to prevent recording contamination."
            )
        }

        if isMacOS {
            if obsHasUnmutedDesktopAudioCapture {
                return PrivateCueRouteDecision(
                    isAllowed: false,
                    isHeadphoneClass: false,
                    reason: "OBS has an unmuted or unverified desktop/screen audio capture input; private cues are halted."
                )
            }
            if case .unknownDisconnected = obsRecordingState {
                return PrivateCueRouteDecision(
                    isAllowed: false,
                    isHeadphoneClass: false,
                    reason: "OBS WebSocket disconnected unexpectedly; private cues paused fail-closed."
                )
            }
            guard screenCaptureDisclosureAccepted else {
                return PrivateCueRouteDecision(
                    isAllowed: false,
                    isHeadphoneClass: false,
                    reason: "Confirm that screen/desktop audio capture is not recording your cue output device."
                )
            }
            // macOS ScreenCaptureKit / Core Audio Process Taps can capture the default system output
            // even with zero virtual drivers installed; require a distinct secondary physical headphone device.
            guard !route.isDefaultSystemOutput else {
                return PrivateCueRouteDecision(
                    isAllowed: false,
                    isHeadphoneClass: route.portKind == .wiredHeadphones,
                    reason: "Default macOS system output is not isolated; route private cues to a secondary physical headphone output."
                )
            }
        }

        switch route.portKind {
        case .wiredHeadphones:
            guard route.isJackConnected else {
                return PrivateCueRouteDecision(
                    isAllowed: false,
                    isHeadphoneClass: false,
                    reason: "Wired headphone jack is not connected."
                )
            }
            return PrivateCueRouteDecision(
                isAllowed: true,
                isHeadphoneClass: true,
                reason: "Isolated wired headphone output verified."
            )

        case .usbAudioInterface:
            guard usbLoopbackVerified else {
                return PrivateCueRouteDecision(
                    isAllowed: false,
                    isHeadphoneClass: true,
                    reason: "USB audio interface requires explicit loopback confirmation and self-test before carrying live cues."
                )
            }
            return PrivateCueRouteDecision(
                isAllowed: true,
                isHeadphoneClass: true,
                reason: "USB audio interface loopback check confirmed."
            )

        case .bluetoothA2DP, .bluetoothHFP, .bluetoothLE:
            return PrivateCueRouteDecision(
                isAllowed: false,
                isHeadphoneClass: true,
                reason: "Bluetooth audio routes are blocked for live private cues to prevent HFP quality drop and latency drift."
            )

        case .airPlay, .builtInSpeaker, .builtInReceiver, .hdmi, .carAudio, .virtualLoopback, .unknown:
            return PrivateCueRouteDecision(
                isAllowed: false,
                isHeadphoneClass: false,
                reason: "Output route '\(route.name)' (\(route.portKind.rawValue)) is not acoustically isolated for live recording."
            )
        }
    }

    // MARK: - Platform Current Route Inspection

    static func currentDefaultOutputRoute() -> OutputRouteDescriptor {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs
        // Fail closed if multiple simultaneous outputs exist (e.g. wired + AirPlay/HDMI)
        guard outputs.count == 1, let output = outputs.first else {
            let names = outputs.map(\.portName).joined(separator: " + ")
            return OutputRouteDescriptor(
                identifier: "multi-or-none",
                name: names.isEmpty ? "No Output" : "Multiple Outputs (\(names))",
                portKind: .unknown,
                isDefaultSystemOutput: true,
                isJackConnected: false,
                outputLatencySeconds: session.outputLatency
            )
        }
        let kind: OutputPortKind
        switch output.portType {
        case .headphones: kind = .wiredHeadphones
        case .usbAudio: kind = .usbAudioInterface
        case .bluetoothA2DP: kind = .bluetoothA2DP
        case .bluetoothHFP: kind = .bluetoothHFP
        case .bluetoothLE: kind = .bluetoothLE
        case .airPlay: kind = .airPlay
        case .builtInSpeaker: kind = .builtInSpeaker
        case .builtInReceiver: kind = .builtInReceiver
        case .HDMI: kind = .hdmi
        case .carAudio: kind = .carAudio
        default: kind = .unknown
        }
        return OutputRouteDescriptor(
            identifier: output.uid,
            name: output.portName,
            portKind: isDeniedVirtualDeviceName(output.portName) ? .virtualLoopback : kind,
            isDefaultSystemOutput: true,
            isJackConnected: true,
            outputLatencySeconds: session.outputLatency
        )
        #elseif os(macOS)
        let defaultID = macOSDefaultOutputDeviceID()
        if let desc = macOSDescriptor(for: defaultID, defaultOutputID: defaultID) {
            return desc
        }
        return OutputRouteDescriptor(
            identifier: "macos-default",
            name: "Default Output",
            portKind: .unknown,
            isDefaultSystemOutput: true,
            isJackConnected: false,
            outputLatencySeconds: 0.02
        )
        #else
        return OutputRouteDescriptor(identifier: "unknown", name: "Unknown", portKind: .unknown)
        #endif
    }

    #if os(macOS)
    private static var isRunningXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    static func macOSDefaultOutputDeviceID() -> AudioDeviceID {
        guard !isRunningXCTest else { return AudioDeviceID(kAudioObjectUnknown) }
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return deviceID
    }

    static func macOSAudioDeviceID(forUID uid: String) -> AudioDeviceID? {
        guard !uid.isEmpty else { return nil }
        for id in macOSOutputDeviceIDs() {
            if macOSDeviceStringProperty(id, selector: kAudioDevicePropertyDeviceUID) == uid {
                return id
            }
        }
        return nil
    }

    static func macOSOutputDeviceIDs() -> [AudioDeviceID] {
        guard !isRunningXCTest else { return [] }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = Array(repeating: AudioDeviceID(kAudioObjectUnknown), count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceIDs
        ) == noErr else {
            return []
        }
        return deviceIDs.filter { macOSDeviceHasOutputStreams($0) }
    }

    static func macOSOutputDevices() -> [OutputRouteDescriptor] {
        let defaultID = macOSDefaultOutputDeviceID()
        return macOSOutputDeviceIDs().compactMap { id in
            macOSDescriptor(for: id, defaultOutputID: defaultID)
        }
    }

    static func macOSDescriptor(for deviceID: AudioDeviceID, defaultOutputID: AudioDeviceID) -> OutputRouteDescriptor? {
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        let name = macOSDeviceStringProperty(deviceID, selector: kAudioObjectPropertyName) ?? "Audio Device \(deviceID)"
        let uid = macOSDeviceStringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID) ?? String(deviceID)
        let transport = macOSDeviceUInt32Property(deviceID, selector: kAudioDevicePropertyTransportType) ?? 0
        let dataSource = macOSDeviceUInt32Property(
            deviceID,
            selector: kAudioDevicePropertyDataSource,
            scope: kAudioDevicePropertyScopeOutput
        ) ?? 0
        // Fail closed when jack connection status cannot be verified
        let jackConnected = (macOSDeviceUInt32Property(
            deviceID,
            selector: kAudioDevicePropertyJackIsConnected,
            scope: kAudioDevicePropertyScopeOutput
        ) ?? 0) != 0

        let hdpnFourCC: UInt32 = 0x6864706E // 'hdpn'
        let kind: OutputPortKind
        if isDeniedVirtualDeviceName(name) || transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate {
            kind = .virtualLoopback
        } else if transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE {
            kind = transport == kAudioDeviceTransportTypeBluetoothLE ? .bluetoothLE : .bluetoothA2DP
        } else if transport == kAudioDeviceTransportTypeAirPlay {
            kind = .airPlay
        } else if transport == kAudioDeviceTransportTypeHDMI || transport == kAudioDeviceTransportTypeDisplayPort {
            kind = .hdmi
        } else if transport == kAudioDeviceTransportTypeUSB {
            // Never bypass usbLoopbackVerified based on device name substring (e.g. "RODECaster Headphones")
            kind = .usbAudioInterface
        } else if transport == kAudioDeviceTransportTypeBuiltIn {
            if dataSource == hdpnFourCC && jackConnected {
                kind = .wiredHeadphones
            } else {
                kind = .builtInSpeaker
            }
        } else {
            kind = .unknown
        }

        let latencySec = macOSOutputLatencySeconds(deviceID)
        return OutputRouteDescriptor(
            identifier: uid,
            name: name,
            portKind: kind,
            isDefaultSystemOutput: deviceID == defaultOutputID,
            isJackConnected: jackConnected,
            outputLatencySeconds: latencySec
        )
    }

    private static func macOSOutputLatencySeconds(_ deviceID: AudioDeviceID) -> TimeInterval {
        let sampleRate = macOSDeviceFloat64Property(
            deviceID,
            selector: kAudioDevicePropertyNominalSampleRate,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? 48_000.0
        guard sampleRate > 0 else { return 0.02 }
        let deviceLatency = Double(macOSDeviceUInt32Property(
            deviceID,
            selector: kAudioDevicePropertyLatency,
            scope: kAudioDevicePropertyScopeOutput
        ) ?? 0)
        let safetyOffset = Double(macOSDeviceUInt32Property(
            deviceID,
            selector: kAudioDevicePropertySafetyOffset,
            scope: kAudioDevicePropertyScopeOutput
        ) ?? 0)
        let bufferSize = Double(macOSDeviceUInt32Property(
            deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: kAudioDevicePropertyScopeOutput
        ) ?? 512)
        return max(0.015, (deviceLatency + safetyOffset + bufferSize) / sampleRate)
    }

    private static func macOSDeviceHasOutputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr else {
            return false
        }
        return size > 0
    }

    private static func macOSDeviceStringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &cfStr)
        guard status == noErr, let str = cfStr?.takeRetainedValue() else { return nil }
        return str as String
    }

    private static func macOSDeviceUInt32Property(
        _ deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value
    }

    private static func macOSDeviceFloat64Property(
        _ deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return Double(value)
    }
    #endif
}
