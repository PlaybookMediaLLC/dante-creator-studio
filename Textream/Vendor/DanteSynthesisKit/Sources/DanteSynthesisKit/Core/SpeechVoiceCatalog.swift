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
    public let qualityTier: SpeechVoiceQualityTier

    public init(
        id: String,
        displayName: String,
        providerID: SpeechSynthesisProviderID,
        localeIdentifier: String,
        accentLabel: String,
        g2pDisclaimer: String? = nil,
        gender: String = "neutral",
        isBundledWithCorePack: Bool = false,
        isSyntheticStockVoice: Bool = true,
        qualityTier: SpeechVoiceQualityTier = .standard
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
        self.qualityTier = qualityTier
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName
        case providerID
        case localeIdentifier
        case accentLabel
        case g2pDisclaimer
        case gender
        case isBundledWithCorePack
        case isSyntheticStockVoice
        case qualityTier
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        displayName = try container.decode(String.self, forKey: .displayName)
        providerID = try container.decode(SpeechSynthesisProviderID.self, forKey: .providerID)
        localeIdentifier = try container.decode(String.self, forKey: .localeIdentifier)
        accentLabel = try container.decode(String.self, forKey: .accentLabel)
        g2pDisclaimer = try container.decodeIfPresent(String.self, forKey: .g2pDisclaimer)
        gender = try container.decodeIfPresent(String.self, forKey: .gender) ?? "neutral"
        isBundledWithCorePack = try container.decodeIfPresent(Bool.self, forKey: .isBundledWithCorePack) ?? false
        isSyntheticStockVoice = try container.decodeIfPresent(Bool.self, forKey: .isSyntheticStockVoice) ?? true
        qualityTier = try container.decodeIfPresent(SpeechVoiceQualityTier.self, forKey: .qualityTier) ?? .standard
    }

    public var accessibleBadgeLabel: String {
        "Stock Voice · \(displayName) (Synthetic)"
    }
}

/// Curated, license-clean voice catalog filtering Kokoro v3 English strictly to upstream-accepted
/// `af_`, `am_`, `bf_`, and `bm_` prefixes (28 stock voices, zero voice cloning) and filtering
/// Apple on-device voices away from Personal, Novelty, and legacy robotic Eloquence voices.
public enum SpeechVoiceCatalog {
    public static let allowedEnglishKokoroPrefixes: [String] = ["af_", "am_", "bf_", "bm_"]
    public static let defaultKokoroEnglishVoiceID = "af_heart"
    private static let excludedAppleIdentifierPrefixes: [String] = ["com.apple.eloquence."]

    public static func isValidKokoroEnglishVoiceID(_ id: String) -> Bool {
        guard allowedEnglishKokoroPrefixes.contains(where: { id.hasPrefix($0) }) else {
            return false
        }
        return id.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) || $0 == 95 }
    }

    /// Pure metadata predicate excluding Personal Voice, Novelty voices, and legacy robotic Eloquence voices.
    public static func isAllowedAppleVoiceMetadata(
        identifier: String,
        isPersonalVoice: Bool,
        isNoveltyVoice: Bool
    ) -> Bool {
        guard !isPersonalVoice, !isNoveltyVoice else { return false }
        let lowered = identifier.lowercased()
        guard !excludedAppleIdentifierPrefixes.contains(where: { lowered.hasPrefix($0) }) else {
            return false
        }
        return !identifier.isEmpty
    }

    public static func isAllowedAppleSystemVoice(_ voice: AVSpeechSynthesisVoice) -> Bool {
        isAllowedAppleVoiceMetadata(
            identifier: voice.identifier,
            isPersonalVoice: voice.voiceTraits.contains(.isPersonalVoice),
            isNoveltyVoice: voice.voiceTraits.contains(.isNoveltyVoice)
        )
    }

    public static func qualityTier(for voice: AVSpeechSynthesisVoice) -> SpeechVoiceQualityTier {
        switch voice.quality {
        case .premium:
            return .premium
        case .enhanced:
            return .enhanced
        default:
            return .standard
        }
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
                    isSyntheticStockVoice: true,
                    qualityTier: .premium
                )
            }
    }

    /// Deterministically ranks descriptors for a target locale:
    /// exact locale match > primary language match, then `.premium > .enhanced > systemDefault > .standard`.
    public static func rankAppleVoiceDescriptors(
        _ descriptors: [SpeechVoiceDescriptor],
        localeIdentifier: String,
        preferredDefaultID: String? = nil
    ) -> [SpeechVoiceDescriptor] {
        let normalizedTarget = normalizeLocaleTag(localeIdentifier)
        let targetPrimary = primaryLanguageSubtag(normalizedTarget)

        return descriptors.sorted { lhs, rhs in
            let lhsNorm = normalizeLocaleTag(lhs.localeIdentifier)
            let rhsNorm = normalizeLocaleTag(rhs.localeIdentifier)

            let lhsExact = lhsNorm == normalizedTarget
            let rhsExact = rhsNorm == normalizedTarget
            if lhsExact != rhsExact { return lhsExact }

            let lhsLang = primaryLanguageSubtag(lhsNorm) == targetPrimary
            let rhsLang = primaryLanguageSubtag(rhsNorm) == targetPrimary
            if lhsLang != rhsLang { return lhsLang }

            if lhs.qualityTier != rhs.qualityTier {
                return lhs.qualityTier > rhs.qualityTier
            }

            if let preferredDefaultID {
                let lhsDefault = lhs.id == preferredDefaultID
                let rhsDefault = rhs.id == preferredDefaultID
                if lhsDefault != rhsDefault { return lhsDefault }
            }

            let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    /// Selects the highest-quality allowed Apple system voice for `localeIdentifier`, honoring
    /// `preferredIdentifier` only when it is installed, passes Personal/Novelty/Eloquence filtering,
    /// AND matches the primary language subtag of `localeIdentifier` (`M-6`, `M-7`).
    public static func bestAppleVoice(
        preferredIdentifier: String? = nil,
        localeIdentifier: String,
        availableVoices: [AVSpeechSynthesisVoice]? = nil
    ) -> AVSpeechSynthesisVoice? {
        let normalizedTarget = normalizeLocaleTag(localeIdentifier)
        let targetPrimary = primaryLanguageSubtag(normalizedTarget)

        func matchesTargetLanguage(_ voice: AVSpeechSynthesisVoice) -> Bool {
            guard !targetPrimary.isEmpty else { return true }
            let norm = normalizeLocaleTag(voice.language)
            return norm == normalizedTarget || primaryLanguageSubtag(norm) == targetPrimary
        }

        // Fast path: resolve direct preferred identifier without enumerating speechVoices() XPC (`M-6`)
        if let preferredIdentifier, !preferredIdentifier.isEmpty {
            if let availableVoices {
                if let direct = availableVoices.first(where: {
                    $0.identifier == preferredIdentifier
                        && isAllowedAppleSystemVoice($0)
                        && matchesTargetLanguage($0)
                }) {
                    return direct
                }
            } else if let resolved = AVSpeechSynthesisVoice(identifier: preferredIdentifier),
                      isAllowedAppleSystemVoice(resolved),
                      matchesTargetLanguage(resolved)
            {
                return resolved
            }
        }

        let allowed = (availableVoices ?? AVSpeechSynthesisVoice.speechVoices())
            .filter(isAllowedAppleSystemVoice)

        let matching = allowed.filter(matchesTargetLanguage)

        let defaultForLocale = AVSpeechSynthesisVoice(language: localeIdentifier)
            .flatMap { isAllowedAppleSystemVoice($0) ? $0 : nil }

        if !matching.isEmpty {
            let systemDefaultID = defaultForLocale?.identifier
            let sorted = matching.sorted { lhs, rhs in
                let lhsExact = normalizeLocaleTag(lhs.language) == normalizedTarget
                let rhsExact = normalizeLocaleTag(rhs.language) == normalizedTarget
                if lhsExact != rhsExact { return lhsExact }

                let lhsTier = qualityTier(for: lhs)
                let rhsTier = qualityTier(for: rhs)
                if lhsTier != rhsTier { return lhsTier > rhsTier }

                if let systemDefaultID {
                    let lhsDef = lhs.identifier == systemDefaultID
                    let rhsDef = rhs.identifier == systemDefaultID
                    if lhsDef != rhsDef { return lhsDef }
                }

                let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
                return lhs.identifier < rhs.identifier
            }
            if let winner = sorted.first {
                return winner
            }
        }

        if let defaultForLocale {
            return defaultForLocale
        }
        if normalizedTarget != "en-us" {
            let english = allowed.filter { primaryLanguageSubtag(normalizeLocaleTag($0.language)) == "en" }
            if let bestEnglish = english.sorted(by: { lhs, rhs in
                let lt = qualityTier(for: lhs)
                let rt = qualityTier(for: rhs)
                if lt != rt { return lt > rt }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }).first {
                return bestEnglish
            }
        }
        if let enFallback = AVSpeechSynthesisVoice(language: "en-US"), isAllowedAppleSystemVoice(enFallback) {
            return enFallback
        }
        return allowed.first
    }

    public static func appleSystemVoices(localePrefix: String? = nil) -> [SpeechVoiceDescriptor] {
        let voices = AVSpeechSynthesisVoice.speechVoices()
            .filter(isAllowedAppleSystemVoice)
        let normalizedPrefix = localePrefix.map(normalizeLocaleTag)
        return voices
            .filter { voice in
                guard let normalizedPrefix, !normalizedPrefix.isEmpty else { return true }
                let normLang = normalizeLocaleTag(voice.language)
                return normLang == normalizedPrefix
                    || normLang.hasPrefix(normalizedPrefix + "-")
                    || primaryLanguageSubtag(normLang) == primaryLanguageSubtag(normalizedPrefix)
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
                    isSyntheticStockVoice: true,
                    qualityTier: qualityTier(for: voice)
                )
            }
            .sorted { lhs, rhs in
                if lhs.qualityTier != rhs.qualityTier { return lhs.qualityTier > rhs.qualityTier }
                let nameOrder = lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName)
                if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
                return lhs.id < rhs.id
            }
    }

    private static func normalizeLocaleTag(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
    }

    private static func primaryLanguageSubtag(_ normalized: String) -> String {
        if let idx = normalized.firstIndex(of: "-") {
            return String(normalized[..<idx])
        }
        return normalized
    }
}

/// Off-`@MainActor` cached catalog of installed Apple on-device voices so UI menus and settings
/// never block `@MainActor` on `AVSpeechSynthesisVoice.speechVoices()` XPC enumeration.
public actor AppleVoiceCatalogStore {
    public static let shared = AppleVoiceCatalogStore()

    private var cachedVoices: [SpeechVoiceDescriptor]?

    public init() {}

    public func voices(
        localePrefix: String? = nil,
        forceRefresh: Bool = false
    ) -> [SpeechVoiceDescriptor] {
        let all: [SpeechVoiceDescriptor]
        if !forceRefresh, let cachedVoices {
            all = cachedVoices
        } else {
            let loaded = SpeechVoiceCatalog.appleSystemVoices(localePrefix: nil)
            cachedVoices = loaded
            all = loaded
        }
        guard let localePrefix, !localePrefix.isEmpty else {
            return all
        }
        let targetNorm = localePrefix.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
        let targetPrimary = targetNorm.split(separator: "-").first.map(String.init) ?? targetNorm
        let filtered = all.filter { desc in
            let norm = desc.localeIdentifier.replacingOccurrences(of: "_", with: "-").lowercased()
            let primary = norm.split(separator: "-").first.map(String.init) ?? norm
            return norm == targetNorm || primary == targetPrimary
        }
        return SpeechVoiceCatalog.rankAppleVoiceDescriptors(filtered, localeIdentifier: localePrefix)
    }

    public func bestVoiceDescriptor(
        preferredIdentifier: String?,
        localeIdentifier: String
    ) -> SpeechVoiceDescriptor? {
        let rankedForLocale = voices(localePrefix: localeIdentifier)
        if let preferredIdentifier, !preferredIdentifier.isEmpty,
           let direct = rankedForLocale.first(where: { $0.id == preferredIdentifier })
        {
            return direct
        }
        return rankedForLocale.first ?? voices(localePrefix: nil).first
    }

    public func invalidateCache() {
        cachedVoices = nil
    }
}
