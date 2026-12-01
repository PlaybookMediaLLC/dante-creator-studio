import Foundation

// MARK: - Route Profile & Hardware Environment

public enum KokoroRouteProfile: String, Codable, Hashable, CaseIterable, Sendable {
    /// macOS 15–26 Apple Silicon ANE + Metal GPU iSTFT (~425 MB download / ~850 MB compiled).
    case enV3GPU = "en-v3-gpu"
    /// macOS 27+ / low-RAM Mac / future soak-verified iOS Metal-free ANE + CPU base chain (~149 MB download).
    case enV3CPUBase = "en-v3-cpu-base"

    public var estimatedDownloadBytes: Int64 {
        switch self {
        case .enV3GPU: return 445_644_800
        case .enV3CPUBase: return 156_237_824
        }
    }

    public var requiredFreeSpaceBytes: Int64 {
        // 2.5x download size + 256 MB safety margin for staging + Core ML compilation.
        let safetyMargin: Int64 = 256 * 1024 * 1024
        return Int64(Double(estimatedDownloadBytes) * 2.5) + safetyMargin
    }

    public var usesGPUForTail: Bool {
        self == .enV3GPU
    }

    public var packID: String {
        switch self {
        case .enV3GPU: return "kokoro-en-v3-gpu-core"
        case .enV3CPUBase: return "kokoro-en-v3-cpu-core"
        }
    }
}

public enum SynthesisPlatform: String, Codable, Hashable, Sendable {
    case macOS
    case iOS
    case iOSSimulator
}

public enum CPUArchitecture: String, Codable, Hashable, Sendable {
    case arm64
    case x86_64
}

public struct HardwareCapabilitySnapshot: Equatable, Sendable {
    public let platform: SynthesisPlatform
    public let architecture: CPUArchitecture
    public let osMajor: Int
    public let osMinor: Int
    public let osPatch: Int
    public let physicalMemoryBytes: UInt64
    public let activeLocalASRModelBytes: UInt64
    public let isPhysicalSoakAllowlisted: Bool

    public init(
        platform: SynthesisPlatform,
        architecture: CPUArchitecture,
        osMajor: Int,
        osMinor: Int,
        osPatch: Int = 0,
        physicalMemoryBytes: UInt64,
        activeLocalASRModelBytes: UInt64 = 0,
        isPhysicalSoakAllowlisted: Bool = false
    ) {
        self.platform = platform
        self.architecture = architecture
        self.osMajor = osMajor
        self.osMinor = osMinor
        self.osPatch = osPatch
        self.physicalMemoryBytes = physicalMemoryBytes
        self.activeLocalASRModelBytes = activeLocalASRModelBytes
        self.isPhysicalSoakAllowlisted = isPhysicalSoakAllowlisted
    }

    public static func current(
        activeLocalASRModelBytes: UInt64 = 0,
        isPhysicalSoakAllowlisted: Bool = false
    ) -> HardwareCapabilitySnapshot {
        let ver = ProcessInfo.processInfo.operatingSystemVersion
        #if os(macOS)
        let platform: SynthesisPlatform = .macOS
        #elseif targetEnvironment(simulator)
        let platform: SynthesisPlatform = .iOSSimulator
        #else
        let platform: SynthesisPlatform = .iOS
        #endif

        #if arch(arm64)
        let arch: CPUArchitecture = .arm64
        #else
        let arch: CPUArchitecture = .x86_64
        #endif

        return HardwareCapabilitySnapshot(
            platform: platform,
            architecture: arch,
            osMajor: ver.majorVersion,
            osMinor: ver.minorVersion,
            osPatch: ver.patchVersion,
            physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
            activeLocalASRModelBytes: activeLocalASRModelBytes,
            isPhysicalSoakAllowlisted: isPhysicalSoakAllowlisted
        )
    }
}

public struct SpeechSynthesisCapabilityDecision: Equatable, Sendable {
    public let preferredProvider: SpeechSynthesisProviderID
    public let kokoroEligible: Bool
    public let routeProfile: KokoroRouteProfile?
    public let fallbackReason: String?
    public let advisoryMessage: String?

    public init(
        preferredProvider: SpeechSynthesisProviderID,
        kokoroEligible: Bool,
        routeProfile: KokoroRouteProfile?,
        fallbackReason: String? = nil,
        advisoryMessage: String? = nil
    ) {
        self.preferredProvider = preferredProvider
        self.kokoroEligible = kokoroEligible
        self.routeProfile = routeProfile
        self.fallbackReason = fallbackReason
        self.advisoryMessage = advisoryMessage
    }
}

// MARK: - Fail-Closed Capability Registry

/// Pure, deterministic capability policy governing FluidAudio Kokoro eligibility,
/// explicit `KokoroRouteProfile` selection (never `.default`), and explicit Apple Speech fallback.
public enum SpeechSynthesisCapabilityRegistry {
    public static let minimumIOSPhysicalMemoryBytes: UInt64 = 6 * 1024 * 1024 * 1024
    public static let lowRAMMacThresholdBytes: UInt64 = 12 * 1024 * 1024 * 1024
    public static let largeASRModelThresholdBytes: UInt64 = 400 * 1024 * 1024

    public static func evaluate(
        hardware: HardwareCapabilitySnapshot,
        isKokoroPackInstalled: Bool = true
    ) -> SpeechSynthesisCapabilityDecision {
        // 1. Intel Macs always route explicitly to Apple System Speech (no ANE).
        if hardware.architecture != .arm64 {
            return SpeechSynthesisCapabilityDecision(
                preferredProvider: .appleSystemSpeech,
                kokoroEligible: false,
                routeProfile: nil,
                fallbackReason: "Intel (x86_64) Macs use Apple System Speech; Core ML Kokoro ANE requires Apple Silicon."
            )
        }

        // 2. iOS Simulator never runs hardware Core ML ANE certification.
        if hardware.platform == .iOSSimulator {
            return SpeechSynthesisCapabilityDecision(
                preferredProvider: .appleSystemSpeech,
                kokoroEligible: false,
                routeProfile: nil,
                fallbackReason: "iOS Simulator uses Apple System Speech; on-device Core ML Kokoro requires physical Apple Silicon hardware."
            )
        }

        // 3. iOS physical devices: enforce >= 6 GB RAM and fail closed on BNNS/MPSGraph crash builds (#844/#889)
        //    until physical 100-pass soak allowlists the exact OS build.
        if hardware.platform == .iOS {
            if hardware.physicalMemoryBytes < minimumIOSPhysicalMemoryBytes {
                return SpeechSynthesisCapabilityDecision(
                    preferredProvider: .appleSystemSpeech,
                    kokoroEligible: false,
                    routeProfile: nil,
                    fallbackReason: "This device has less than 6 GB RAM; using Apple System Speech to keep camera capture memory-safe."
                )
            }
            if hardware.osMajor == 26 && hardware.osMinor >= 4 {
                return SpeechSynthesisCapabilityDecision(
                    preferredProvider: .appleSystemSpeech,
                    kokoroEligible: false,
                    routeProfile: nil,
                    fallbackReason: "iOS 26.4–26.6 has an uncatchable Apple libBNNS Core ML crash (FluidAudio #844); using Apple System Speech."
                )
            }
            if !hardware.isPhysicalSoakAllowlisted {
                return SpeechSynthesisCapabilityDecision(
                    preferredProvider: .appleSystemSpeech,
                    kokoroEligible: false,
                    routeProfile: nil,
                    fallbackReason: "Core ML Kokoro on iOS \(hardware.osMajor).\(hardware.osMinor) is gated behind physical-device soak verification; using Apple System Speech."
                )
            }

            let route: KokoroRouteProfile = .enV3CPUBase
            if !isKokoroPackInstalled {
                return SpeechSynthesisCapabilityDecision(
                    preferredProvider: .appleSystemSpeech,
                    kokoroEligible: true,
                    routeProfile: route,
                    fallbackReason: "Kokoro model pack not installed yet; using Apple System Speech until downloaded."
                )
            }
            return SpeechSynthesisCapabilityDecision(
                preferredProvider: .fluidAudioKokoroV3,
                kokoroEligible: true,
                routeProfile: route
            )
        }

        // 4. macOS Apple Silicon (arm64):
        //    - Guard macOS 26.4–26.5 BNNS crash builds (#667/#817; fixed in macOS 26.6).
        //    - Pin explicit routeProfile (never `.default`):
        //      - macOS 27+ -> `.enV3CPUBase` (avoids MPSGraph abort #1103)
        //      - < 12 GB RAM Mac alongside >= 400 MB local ASR -> `.enV3CPUBase`
        //      - macOS 15–26 Apple Silicon -> `.enV3GPU`
        if hardware.osMajor < 15 {
            return SpeechSynthesisCapabilityDecision(
                preferredProvider: .appleSystemSpeech,
                kokoroEligible: false,
                routeProfile: nil,
                fallbackReason: "Core ML Kokoro v3 requires macOS 15 or newer; using Apple System Speech."
            )
        }
        if hardware.osMajor == 26 && (hardware.osMinor == 4 || hardware.osMinor == 5) {
            return SpeechSynthesisCapabilityDecision(
                preferredProvider: .appleSystemSpeech,
                kokoroEligible: false,
                routeProfile: nil,
                fallbackReason: "macOS 26.4–26.5 carries an Apple libBNNS Core ML crash (fixed in macOS 26.6); using Apple System Speech."
            )
        }

        let route: KokoroRouteProfile
        let advisory: String?
        if hardware.osMajor >= 27 {
            route = .enV3CPUBase
            advisory = "Using Metal-free ANE + CPU route on macOS 27+ for stability."
        } else if hardware.physicalMemoryBytes < lowRAMMacThresholdBytes
            && hardware.activeLocalASRModelBytes >= largeASRModelThresholdBytes
        {
            route = .enV3CPUBase
            advisory = "Using compact ANE + CPU synthesis route to preserve RAM alongside your local speech recognition model."
        } else {
            route = .enV3GPU
            advisory = nil
        }

        if !isKokoroPackInstalled {
            return SpeechSynthesisCapabilityDecision(
                preferredProvider: .appleSystemSpeech,
                kokoroEligible: true,
                routeProfile: route,
                fallbackReason: "Kokoro English pack is not installed yet; using Apple System Speech until downloaded.",
                advisoryMessage: advisory
            )
        }

        return SpeechSynthesisCapabilityDecision(
            preferredProvider: .fluidAudioKokoroV3,
            kokoroEligible: true,
            routeProfile: route,
            fallbackReason: nil,
            advisoryMessage: advisory
        )
    }
}
