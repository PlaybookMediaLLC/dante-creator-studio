import AVFoundation
import Foundation

public struct SpeechVoiceDescriptor: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let providerID: SpeechSynthesisProviderID
    public let localeIdentifier: String
    public let accentLabel: String
    public let g2pDisclaimer: String?
    public let gender: String
    public let isBundledWithCorePack: Bool
    public let isSyntheticStockVoice: Bool

    public init(
        id: String,
        displayName: String,
        providerID: SpeechSynthesisProviderID,
        localeIdentifier: String,
        accentLabel: String,
        g2pDisclaimer: String? = nil,
        gender: String = "neutral",
        isBundledWithCorePack: Bool = false,
        isSyntheticStockVoice: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.providerID = providerID
        self.localeIdentifier = localeIdentifier
        self.accentLabel = accentLabel
        self.g2pDisclaimer = g2pDisclaimer
        self.gender = gender
        self.isBundledWithCorePack = isBundledWithCorePack
        self.isSyntheticStockVoice = isSyntheticStockVoice
    }

    public var accessibleBadgeLabel: String {
        "Stock Voice · \(displayName) (Synthetic)"
    }
}

/// Curated, license-clean voice catalog filtering Kokoro v3 English strictly to upstream-accepted
/// `af_`, `am_`, `bf_`, and `bm_` prefixes (28 stock voices, zero voice cloning).
public enum SpeechVoiceCatalog {
    public static let allowedEnglishKokoroPrefixes: [String] = ["af_", "am_", "bf_", "bm_"]
    public static let defaultKokoroEnglishVoiceID = "af_heart"

    public static func isValidKokoroEnglishVoiceID(_ id: String) -> Bool {
        guard allowedEnglishKokoroPrefixes.contains(where: { id.hasPrefix($0) }) else {
            return false
        }
        return id.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 95 }
    }

    public static func kokoroEnglishVoices(from catalog: SynthesisModelCatalog = .bundled) -> [SpeechVoiceDescriptor] {
        catalog.englishVoices
            .filter { isValidKokoroEnglishVoiceID($0.id) }
            .map { entry in
                SpeechVoiceDescriptor(
                    id: entry.id,
                    displayName: entry.displayName,
                    providerID: .fluidAudioKokoroV3,
                    localeIdentifier: "en-US",
                    accentLabel: entry.accentLabel,
                    g2pDisclaimer: entry.g2pDisclaimer,
                    gender: entry.gender,
                    isBundledWithCorePack: entry.isBundledWithCore,
                    isSyntheticStockVoice: true
                )
            }
    }

    public static func appleSystemVoices(localePrefix: String? = nil) -> [SpeechVoiceDescriptor] {
        let voices = AVSpeechSynthesisVoice.speechVoices()
        return voices
            .filter { voice in
                guard let localePrefix, !localePrefix.isEmpty else { return true }
                return voice.language.lowercased().hasPrefix(localePrefix.lowercased())
            }
            .map { voice in
                SpeechVoiceDescriptor(
                    id: voice.identifier,
                    displayName: voice.name,
                    providerID: .appleSystemSpeech,
                    localeIdentifier: voice.language,
                    accentLabel: Locale.current.localizedString(forIdentifier: voice.language) ?? voice.language,
                    g2pDisclaimer: nil,
                    gender: "neutral",
                    isBundledWithCorePack: true,
                    isSyntheticStockVoice: true
                )
            }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }
}
