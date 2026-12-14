//
//  ElgatoPrompterProfile.swift
//  Dante for Creators
//
//  Pure Foundation detection, optical anti-blue-flare calibration, and DisplayLink
//  reconnect-matching engine powering Dante's "Elgato Prompter Software Brain" mode.
//  Drives Elgato Prompter (9" 1024x600) and Prompter XL (1920x1080) directly as a
//  standard macOS mirrored display with Smith-Waterman Smart Follow & offline ASR —
//  bypassing Elgato Camera Hub Voice Sync stalls and DisplayLink sleep/wake blackouts.
//
//  Strictly `nonisolated` + `Sendable`, Foundation-only (zero AppKit/UIKit/SwiftUI).
//

import Foundation

nonisolated enum ElgatoPrompterHardwareModel: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case prompter9Inch
    case prompterXL
    case genericBeamsplitter

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .prompter9Inch:       return "Elgato Prompter (9\")"
        case .prompterXL:          return "Elgato Prompter XL"
        case .genericBeamsplitter: return "Beamsplitter Rig"
        }
    }

    /// Native panel dimensions used for hardware heuristic matching when DisplayLink
    /// re-enumerates a display under a new CGDirectDisplayID after sleep/wake.
    nonisolated var nativePixelWidth: Int {
        switch self {
        case .prompter9Inch:       return 1024
        case .prompterXL:          return 1920
        case .genericBeamsplitter: return 1280
        }
    }

    nonisolated var nativePixelHeight: Int {
        switch self {
        case .prompter9Inch:       return 600
        case .prompterXL:          return 1080
        case .genericBeamsplitter: return 720
        }
    }

    /// Recommended horizontal margin fraction (each side) so talent keeps tight
    /// center-lens eye contact without side-to-side eye darting.
    nonisolated var recommendedEyeLineMarginPercent: Double {
        switch self {
        case .prompter9Inch:       return 0.16
        case .prompterXL:          return 0.24
        case .genericBeamsplitter: return 0.20
        }
    }
}

nonisolated struct ExternalDisplayDescriptor: Equatable, Hashable, Codable, Sendable {
    let displayID: UInt32
    let localizedName: String
    let pixelWidth: Int
    let pixelHeight: Int
    let isMainDisplay: Bool
    let vendorNumber: UInt32?
    let modelNumber: UInt32?

    nonisolated init(
        displayID: UInt32,
        localizedName: String,
        pixelWidth: Int,
        pixelHeight: Int,
        isMainDisplay: Bool = false,
        vendorNumber: UInt32? = nil,
        modelNumber: UInt32? = nil
    ) {
        self.displayID = displayID
        self.localizedName = localizedName
        self.pixelWidth = max(0, pixelWidth)
        self.pixelHeight = max(0, pixelHeight)
        self.isMainDisplay = isMainDisplay
        self.vendorNumber = vendorNumber
        self.modelNumber = modelNumber
    }
}

nonisolated struct ElgatoPrompterMatch: Equatable, Hashable, Sendable {
    let display: ExternalDisplayDescriptor
    let model: ElgatoPrompterHardwareModel
    /// Higher confidence indicates an explicit Elgato EDID/localized name match vs. resolution heuristic.
    let confidenceScore: Int
}

/// Optical & reliability configuration applied by Dante's Elgato Prompter Software Brain.
nonisolated struct ElgatoPrompterOpticalProfile: Equatable, Hashable, Codable, Sendable {
    /// Warm low-blue RGB multiplier (`#F3E6CE` equivalent) to suppress 450 nm blue LED
    /// reflection off beamsplitter glass into wide-aperture camera lenses.
    static let antiBlueFlareRed: Double = 0.95
    static let antiBlueFlareGreen: Double = 0.90
    static let antiBlueFlareBlue: Double = 0.80
    static let antiBlueFlareLuminanceCap: Double = 0.88

    let model: ElgatoPrompterHardwareModel
    let antiBlueFlareEnabled: Bool
    let autoRecoverDisplayLink: Bool
    let eyeLineMarginPercent: Double
    let preferOfflineASR: Bool

    nonisolated static func recommended(for model: ElgatoPrompterHardwareModel) -> ElgatoPrompterOpticalProfile {
        ElgatoPrompterOpticalProfile(
            model: model,
            antiBlueFlareEnabled: true,
            autoRecoverDisplayLink: true,
            eyeLineMarginPercent: model.recommendedEyeLineMarginPercent,
            preferOfflineASR: true
        )
    }
}

nonisolated enum ElgatoPrompterDetector {
    /// Known EDID PNP and USB vendor numbers reported by macOS `CGDisplayVendorNumber` for
    /// Elgato Systems (`ELG` = `0x1587`, USB VID `0x0FD9`) and Corsair Gaming (`CRS` = `0x0E53`,
    /// `COR` = `0x0DF2`, USB VID `0x1B1C`).
    static let elgatoVendorNumbers: Set<UInt32> = [0x1587, 0x0FD9]
    static let corsairVendorNumbers: Set<UInt32> = [0x0E53, 0x0DF2, 0x1B1C]
    static let elgatoCorsairVendorNumbers: Set<UInt32> = elgatoVendorNumbers.union(corsairVendorNumbers)

    /// Inspects connected non-main displays and returns the strongest Elgato Prompter match, if any.
    nonisolated static func detectBestMatch(
        in displays: [ExternalDisplayDescriptor]
    ) -> ElgatoPrompterMatch? {
        let externalDisplays = displays.filter { !$0.isMainDisplay }
        var best: ElgatoPrompterMatch?

        for display in externalDisplays {
            guard let candidate = classify(display) else { continue }
            if let existing = best {
                if candidate.confidenceScore > existing.confidenceScore
                    || (candidate.confidenceScore == existing.confidenceScore
                        && candidate.display.displayID < existing.display.displayID) {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }
        return best
    }

    /// Classifies a single display descriptor as an Elgato Prompter (or DisplayLink 1024x600 prompter).
    nonisolated static func classify(_ display: ExternalDisplayDescriptor) -> ElgatoPrompterMatch? {
        guard !display.isMainDisplay else { return nil }
        let normalized = display.localizedName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let hasElgato = normalized.contains("elgato")
        let hasPrompter = normalized.contains("prompter")
        let hasXL = normalized.contains(" xl") || normalized.hasSuffix("xl") || normalized.contains("prompter xl")
        let is1024x600 = (display.pixelWidth == 1024 && display.pixelHeight == 600)
            || (display.pixelWidth == 2048 && display.pixelHeight == 1200)
        let is1920x1080 = (display.pixelWidth == 1920 && display.pixelHeight == 1080)
            || (display.pixelWidth == 3840 && display.pixelHeight == 2160)
        let isElgatoVendor = display.vendorNumber.map { Self.elgatoVendorNumbers.contains($0) } ?? false
        let isElgatoOrCorsairVendor = display.vendorNumber.map { Self.elgatoCorsairVendorNumbers.contains($0) } ?? false

        if hasElgato && hasPrompter {
            let model: ElgatoPrompterHardwareModel = (hasXL || (is1920x1080 && !is1024x600))
                ? .prompterXL
                : .prompter9Inch
            return ElgatoPrompterMatch(display: display, model: model, confidenceScore: 100)
        }

        if isElgatoOrCorsairVendor && hasPrompter {
            let model: ElgatoPrompterHardwareModel = (hasXL || (is1920x1080 && !is1024x600))
                ? .prompterXL
                : .prompter9Inch
            return ElgatoPrompterMatch(display: display, model: model, confidenceScore: 95)
        }

        if isElgatoOrCorsairVendor && is1024x600 {
            return ElgatoPrompterMatch(display: display, model: .prompter9Inch, confidenceScore: 92)
        }

        if isElgatoVendor && is1920x1080 {
            return ElgatoPrompterMatch(display: display, model: .prompterXL, confidenceScore: 90)
        }

        if isElgatoOrCorsairVendor && is1920x1080 && !normalized.contains("xeneon") {
            return ElgatoPrompterMatch(display: display, model: .prompterXL, confidenceScore: 86)
        }

        if hasPrompter && (is1024x600 || hasXL) {
            let model: ElgatoPrompterHardwareModel = hasXL ? .prompterXL : .prompter9Inch
            return ElgatoPrompterMatch(display: display, model: model, confidenceScore: 85)
        }

        if hasElgato && is1024x600 {
            return ElgatoPrompterMatch(display: display, model: .prompter9Inch, confidenceScore: 80)
        }

        // DisplayLink USB prompter panels frequently report "DisplayLink" or generic monitor
        // names with the distinctive 1024x600 9-inch beamsplitter panel geometry.
        if is1024x600 && (normalized.contains("displaylink") || normalized.contains("usb") || normalized.isEmpty) {
            return ElgatoPrompterMatch(display: display, model: .prompter9Inch, confidenceScore: 65)
        }

        return nil
    }

    /// Resolves the best target external display across DisplayLink USB disconnects or macOS sleep/wake
    /// where CGDirectDisplayID can change even though the same Elgato Prompter reconnected.
    nonisolated static func resolveTargetDisplayID(
        savedDisplayID: UInt32,
        preferElgatoAutoRecovery: Bool,
        in displays: [ExternalDisplayDescriptor]
    ) -> UInt32? {
        let externalDisplays = displays.filter { !$0.isMainDisplay }
        guard !externalDisplays.isEmpty else { return nil }

        if savedDisplayID != 0,
           let exact = externalDisplays.first(where: { $0.displayID == savedDisplayID }) {
            return exact.displayID
        }

        if preferElgatoAutoRecovery,
           let elgatoMatch = detectBestMatch(in: externalDisplays) {
            return elgatoMatch.display.displayID
        }

        return externalDisplays.first?.displayID
    }
}
