//
//  GeminiConfiguration.swift
//  Dante for Creators
//
//  Foundation-only Gemini API configuration, verified model catalog,
//  Hosted Backend Proxy URL validation, and local session usage ledger.
//  Strictly `nonisolated` and `Sendable` across macOS (`Textream`, `TextreamAppStore`),
//  iOS (`TextreamiOS` Swift 6 + `SWIFT_DEFAULT_ACTOR_ISOLATION=MainActor`),
//  and `benchmarks/speech-tracking` (Swift 5.9, macOS 14+).
//

#if canImport(Darwin)
import Darwin
#endif
import Foundation
import os

// MARK: - Provider Mode & Model Tier

nonisolated enum GeminiProviderMode: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case byok
    case hostedProxy

    nonisolated var id: String { rawValue }

    nonisolated var label: String {
        switch self {
        case .byok:        return "Bring Your Own Key"
        case .hostedProxy: return "Hosted Proxy"
        }
    }

    nonisolated var shortLabel: String {
        switch self {
        case .byok:        return "BYOK"
        case .hostedProxy: return "Hosted Proxy"
        }
    }

    nonisolated var description: String {
        switch self {
        case .byok:
            return "Connect directly to Google AI Studio using your own API key stored in device-only Apple Keychain."
        case .hostedProxy:
            return "Route requests through your authenticated Dante hosted backend proxy with server-side key management."
        }
    }
}

nonisolated enum GeminiModelTier: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case economy
    case balanced
    case studioPro

    nonisolated var id: String { rawValue }

    nonisolated var label: String {
        switch self {
        case .economy:   return "Economy"
        case .balanced:  return "Balanced"
        case .studioPro: return "Studio Pro"
        }
    }

    nonisolated var subtitle: String {
        switch self {
        case .economy:
            return "Lowest latency & cost for everyday script tightening, titles, and 1K thumbnails."
        case .balanced:
            return "Recommended mix of Gemini 4 Hydrogen, Gemini 4 Neon, and Nano Banana 2.1 (2K)."
        case .studioPro:
            return "Maximum reasoning depth (Gemini 4 Carbon) and 4K Nano Banana Pro visual fidelity."
        }
    }
}

nonisolated enum GeminiTaskKind: String, CaseIterable, Codable, Hashable, Sendable {
    case fastStructured
    case multimodalAudit
    case thumbnailGeneration
}

// MARK: - Centralized Model Catalog (December 2026 Verified IDs)

nonisolated enum GeminiModelCatalog {
    static let maxCustomModelLength = 96
    static let maxReferenceImages = 14

    // Text & structured tasks
    static let hydrogen = "gemini-4-hydrogen"
    static let flashLite = "gemini-3.5-flash-lite"
    static let neon = "gemini-4-neon"
    static let carbon = "gemini-4-carbon"

    // Native image generation & multi-reference editing (Nano Banana family)
    static let nanoBanana21 = "gemini-nano-banana-2.1"
    static let nanoBanana2Lite = "gemini-3.1-flash-lite-image"
    static let nanoBananaPro = "gemini-3-pro-image"

    nonisolated static func modelID(for task: GeminiTaskKind, tier: GeminiModelTier) -> String {
        switch (task, tier) {
        case (.fastStructured, .economy):
            return flashLite
        case (.fastStructured, .balanced):
            return hydrogen
        case (.fastStructured, .studioPro):
            return neon

        case (.multimodalAudit, .economy):
            return hydrogen
        case (.multimodalAudit, .balanced):
            return neon
        case (.multimodalAudit, .studioPro):
            return carbon

        case (.thumbnailGeneration, .economy):
            return nanoBanana2Lite
        case (.thumbnailGeneration, .balanced):
            return nanoBanana21
        case (.thumbnailGeneration, .studioPro):
            return nanoBananaPro
        }
    }

    nonisolated static func defaultImageSize(for tier: GeminiModelTier) -> String {
        switch tier {
        case .economy:   return "1K"
        case .balanced:  return "2K"
        case .studioPro: return "4K"
        }
    }

    nonisolated static func validateModelID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= maxCustomModelLength,
              !trimmed.hasPrefix("."),
              !trimmed.hasSuffix("."),
              !trimmed.contains("..") else {
            return nil
        }
        guard let firstScalar = trimmed.unicodeScalars.first else { return nil }
        let fv = firstScalar.value
        let firstIsAlphaNum = (fv >= 0x30 && fv <= 0x39)
            || (fv >= 0x41 && fv <= 0x5A)
            || (fv >= 0x61 && fv <= 0x7A)
        guard firstIsAlphaNum else { return nil }

        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            let allowed = (v >= 0x30 && v <= 0x39)      // 0-9
                || (v >= 0x41 && v <= 0x5A)             // A-Z
                || (v >= 0x61 && v <= 0x7A)             // a-z
                || v == 0x2D || v == 0x2E || v == 0x5F  // - . _
            if !allowed {
                return nil
            }
        }
        return trimmed
    }
}

// MARK: - Hosted Backend Proxy Endpoint Validator

nonisolated struct ValidatedGeminiProxyEndpoint: Equatable, Sendable {
    let baseURL: URL
    let normalizedHost: String

    nonisolated func endpointURL(appendingRelativePath relativePath: String) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let cleanedRelative = relativePath.hasPrefix("/") ? relativePath : "/\(relativePath)"
        let basePath = components.path.hasSuffix("/")
            ? String(components.path.dropLast())
            : components.path
        components.path = basePath + cleanedRelative
        return components.url
    }
}

nonisolated enum GeminiProxyEndpointValidator {
    static let defaultHostedProxyBaseURL = "https://creators.usedante.app/api/v1/ai"
    static let maxURLLength = 512

    nonisolated static func validate(
        _ rawURLString: String,
        allowLoopbackForTesting: Bool = false
    ) -> Result<ValidatedGeminiProxyEndpoint, GeminiAPIError> {
        let trimmed = rawURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.invalidEndpoint("Enter a hosted backend proxy URL (for example, \(defaultHostedProxyBaseURL))."))
        }
        guard trimmed.count <= maxURLLength else {
            return .failure(.invalidEndpoint("Hosted proxy URL exceeds the \(maxURLLength)-character limit."))
        }
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v < 0x21 || v >= 0x7F || scalar == "\\" || scalar == "@" || scalar == "%" {
                return .failure(.invalidEndpoint("Hosted proxy URL contains disallowed characters or embedded credentials."))
            }
        }

        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" else {
            return .failure(.invalidEndpoint("Hosted backend proxy URL must use https://."))
        }
        guard components.user == nil && components.password == nil else {
            return .failure(.invalidEndpoint("Embedded credentials in proxy URLs are not allowed."))
        }
        guard components.query == nil && components.fragment == nil else {
            return .failure(.invalidEndpoint("Hosted proxy base URL must not contain query parameters or fragments."))
        }
        guard let rawHost = components.host?.lowercased(), !rawHost.isEmpty else {
            return .failure(.invalidEndpoint("Hosted proxy URL is missing a host."))
        }
        guard !rawHost.hasPrefix("."), !rawHost.contains("..") else {
            return .failure(.invalidEndpoint("Hosted proxy host is malformed."))
        }

        let host = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        let bareHost = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        let isLoopback = bareHost == "localhost" || bareHost == "127.0.0.1" || bareHost == "::1"
        if isLoopback {
            guard allowLoopbackForTesting else {
                return .failure(.invalidEndpoint("Loopback addresses are not permitted for hosted backend proxy endpoints."))
            }
        } else {
            if bareHost.hasSuffix(".localhost")
                || bareHost.hasSuffix(".local")
                || bareHost.hasSuffix(".internal")
                || bareHost.hasSuffix(".home.arpa") {
                return .failure(.invalidEndpoint("Local or internal hostnames are not permitted for hosted backend proxy endpoints."))
            }

            if bareHost.contains(":") {
                // IPv6 literal: must parse via inet_pton and be globally routable public IPv6.
                guard isPublicIPAddress(bareHost) else {
                    return .failure(.invalidEndpoint("Private or non-public IPv6 addresses are not permitted for hosted backend proxy endpoints."))
                }
            } else if isIPv4Literal(bareHost) {
                // IPv4 literal: must parse via inet_pton and be globally routable public IPv4.
                guard isPublicIPAddress(bareHost) else {
                    return .failure(.invalidEndpoint("Private or loopback IPv4 addresses are not permitted for hosted backend proxy endpoints."))
                }
            } else {
                // Hostname: must be an FQDN with a valid alphabetic or punycode TLD (blocks octal/hex/decimal/shorthand IPv4 bypasses).
                guard isValidPublicFQDN(bareHost) else {
                    return .failure(.invalidEndpoint("Hosted proxy host must be a valid public domain name."))
                }
            }
        }

        var normalized = components
        normalized.host = host
        var path = normalized.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        if path == "/" {
            path = ""
        }
        normalized.path = path
        guard let url = normalized.url else {
            return .failure(.invalidEndpoint("Could not construct a valid hosted proxy URL."))
        }
        return .success(ValidatedGeminiProxyEndpoint(baseURL: url, normalizedHost: host))
    }

    /// Validates an IPv4 or IPv6 address string using binary `inet_pton` + RFC public-routable CIDR allowlist.
    /// Used both for URL validation and for post-DNS `URLSessionTaskMetrics.remoteAddress` verification.
    nonisolated static func isPublicIPAddress(_ ipString: String) -> Bool {
        var cleaned = ipString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.hasPrefix("[") && cleaned.hasSuffix("]") {
            cleaned = String(cleaned.dropFirst().dropLast())
        }
        guard !cleaned.isEmpty, !cleaned.contains("%") else { return false }

        #if canImport(Darwin)
        if cleaned.contains(":") {
            var addr6 = in6_addr()
            guard cleaned.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 else { return false }
            let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
            return isPublicIPv6(bytes)
        } else {
            // Reject leading-zero IPv4 octets (e.g., `0177.0.0.1`): Darwin `inet_pton` parses
            // them as decimal (`177.0.0.1`) while POSIX resolvers parse them as octal (`127.0.0.1`).
            let octets = cleaned.split(separator: ".", omittingEmptySubsequences: false)
            guard octets.count == 4,
                  octets.allSatisfy({ !$0.isEmpty && ($0.count == 1 || !$0.hasPrefix("0")) }) else {
                return false
            }
            var addr4 = in_addr()
            guard cleaned.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 else { return false }
            return isPublicIPv4(UInt32(bigEndian: addr4.s_addr))
        }
        #else
        return false
        #endif
    }

    private nonisolated static func isIPv4Literal(_ host: String) -> Bool {
        #if canImport(Darwin)
        var addr4 = in_addr()
        return host.withCString { inet_pton(AF_INET, $0, &addr4) } == 1
        #else
        return false
        #endif
    }

    private nonisolated static func isValidPublicFQDN(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty, label.count <= 63, !label.hasPrefix("-"), !label.hasSuffix("-") else {
                return false
            }
            for scalar in label.unicodeScalars {
                let v = scalar.value
                let ok = (v >= 0x30 && v <= 0x39) || (v >= 0x61 && v <= 0x7A) || v == 0x2D
                if !ok { return false }
            }
        }
        guard let tld = labels.last else { return false }
        let isAlphaTLD = tld.count >= 2 && tld.allSatisfy { $0 >= "a" && $0 <= "z" }
        let isPunycodeTLD = tld.hasPrefix("xn--") && tld.count >= 6
        return isAlphaTLD || isPunycodeTLD
    }

    private nonisolated static func isPublicIPv4(_ ip: UInt32) -> Bool {
        if (ip & 0xFF00_0000) == 0x0000_0000 { return false } // 0.0.0.0/8 (unspecified)
        if (ip & 0xFF00_0000) == 0x0A00_0000 { return false } // 10.0.0.0/8 (RFC 1918)
        if (ip & 0xFFC0_0000) == 0x6440_0000 { return false } // 100.64.0.0/10 (CGNAT)
        if (ip & 0xFF00_0000) == 0x7F00_0000 { return false } // 127.0.0.0/8 (loopback)
        if (ip & 0xFFFF_0000) == 0xA9FE_0000 { return false } // 169.254.0.0/16 (link-local / IMDS)
        if (ip & 0xFFF0_0000) == 0xAC10_0000 { return false } // 172.16.0.0/12 (RFC 1918)
        if (ip & 0xFFFF_FF00) == 0xC000_0000 { return false } // 192.0.0.0/24 (IETF protocol)
        if (ip & 0xFFFF_FF00) == 0xC000_0200 { return false } // 192.0.2.0/24 (TEST-NET-1)
        if (ip & 0xFFFF_FF00) == 0xC058_6300 { return false } // 192.88.99.0/24 (6to4 relay)
        if (ip & 0xFFFF_0000) == 0xC0A8_0000 { return false } // 192.168.0.0/16 (RFC 1918)
        if (ip & 0xFFFE_0000) == 0xC612_0000 { return false } // 198.18.0.0/15 (benchmarking)
        if (ip & 0xFFFF_FF00) == 0xC633_6400 { return false } // 198.51.100.0/24 (TEST-NET-2)
        if (ip & 0xFFFF_FF00) == 0xCB00_7100 { return false } // 203.0.113.0/24 (TEST-NET-3)
        if (ip & 0xE000_0000) == 0xE000_0000 { return false } // 224.0.0.0/4 & 240.0.0.0/4 (multicast/reserved)
        return true
    }

    private nonisolated static func isPublicIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }

        // Well-Known NAT64 prefix: 64:ff9b::/96 (RFC 6052) -> validate embedded IPv4
        let isWellKnownNAT64 = bytes[0] == 0x00 && bytes[1] == 0x64
            && bytes[2] == 0xFF && bytes[3] == 0x9B
            && bytes[4..<12].allSatisfy { $0 == 0 }
        if isWellKnownNAT64 {
            let ipv4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isPublicIPv4(ipv4)
        }

        // Dual-stack IPv4-mapped IPv6: ::ffff:0:0/96 -> validate embedded IPv4
        let isIPv4Mapped = bytes[0..<10].allSatisfy { $0 == 0 }
            && bytes[10] == 0xFF && bytes[11] == 0xFF
        if isIPv4Mapped {
            let ipv4 = (UInt32(bytes[12]) << 24)
                | (UInt32(bytes[13]) << 16)
                | (UInt32(bytes[14]) << 8)
                | UInt32(bytes[15])
            return isPublicIPv4(ipv4)
        }

        // Default-deny: require Global Unicast 2000::/3
        guard (bytes[0] & 0xE0) == 0x20 else { return false }

        // Exclude non-global sub-allocations inside 2000::/3
        if bytes[0] == 0x20 && bytes[1] == 0x01 && (bytes[2] & 0xFE) == 0x00 { return false }
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0D && bytes[3] == 0xB8 { return false }
        if bytes[0] == 0x20 && bytes[1] == 0x02 { return false }
        if bytes[0] == 0x3F && bytes[1] == 0xFF && (bytes[2] & 0xF0) == 0x00 { return false }

        return true
    }
}

// MARK: - Non-Secret Settings Snapshot

/// Pure value snapshot of non-secret Gemini preferences shared between macOS (`NotchSettings`),
/// iOS (`AppModel`), and `GeminiAPIClient`. API keys and proxy tokens NEVER live here.
nonisolated struct GeminiSettingsSnapshot: Codable, Equatable, Hashable, Sendable {
    var isEnabled: Bool
    var providerMode: GeminiProviderMode
    var modelTier: GeminiModelTier
    var hostedProxyBaseURL: String
    var allowSearchGrounding: Bool
    var allowMediaUpload: Bool
    var disclosureAccepted: Bool

    nonisolated static let disabledDefault = GeminiSettingsSnapshot(
        isEnabled: false,
        providerMode: .byok,
        modelTier: .balanced,
        hostedProxyBaseURL: GeminiProxyEndpointValidator.defaultHostedProxyBaseURL,
        allowSearchGrounding: false,
        allowMediaUpload: false,
        disclosureAccepted: false
    )

    nonisolated init(
        isEnabled: Bool = false,
        providerMode: GeminiProviderMode = .byok,
        modelTier: GeminiModelTier = .balanced,
        hostedProxyBaseURL: String = GeminiProxyEndpointValidator.defaultHostedProxyBaseURL,
        allowSearchGrounding: Bool = false,
        allowMediaUpload: Bool = false,
        disclosureAccepted: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.providerMode = providerMode
        self.modelTier = modelTier
        // Preserve empty URL rather than silently falling back to a default host so a cleared
        // custom endpoint fails closed instead of sending a custom Bearer token elsewhere.
        self.hostedProxyBaseURL = hostedProxyBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        self.allowSearchGrounding = allowSearchGrounding
        self.allowMediaUpload = allowMediaUpload
        self.disclosureAccepted = disclosureAccepted
    }

    nonisolated func resolvedModelID(for task: GeminiTaskKind) -> String {
        GeminiModelCatalog.modelID(for: task, tier: modelTier)
    }
}

// MARK: - Local Session Usage Counter (No Prompts, No Keys)

nonisolated struct GeminiSessionUsage: Codable, Equatable, Sendable {
    var requestCount: Int = 0
    var promptTokens: Int = 0
    var candidateTokens: Int = 0
    var generatedImageCount: Int = 0

    nonisolated var totalTokens: Int {
        promptTokens + candidateTokens
    }

    nonisolated var summaryLabel: String {
        if requestCount == 0 {
            return "No Gemini requests this session"
        }
        let reqUnit = requestCount == 1 ? "request" : "requests"
        if generatedImageCount > 0 {
            let imgUnit = generatedImageCount == 1 ? "image" : "images"
            return "\(requestCount) \(reqUnit) · \(totalTokens) tokens · \(generatedImageCount) \(imgUnit)"
        }
        return "\(requestCount) \(reqUnit) · \(totalTokens) tokens"
    }
}

nonisolated final class GeminiSessionUsageTracker: Sendable {
    static let shared = GeminiSessionUsageTracker()

    private let state: OSAllocatedUnfairLock<GeminiSessionUsage>

    nonisolated init(initial: GeminiSessionUsage = GeminiSessionUsage()) {
        self.state = OSAllocatedUnfairLock(initialState: initial)
    }

    nonisolated func snapshot() -> GeminiSessionUsage {
        state.withLock { $0 }
    }

    nonisolated func record(promptTokens: Int, candidateTokens: Int, generatedImages: Int = 0) {
        state.withLock { usage in
            usage.requestCount += 1
            usage.promptTokens += max(0, promptTokens)
            usage.candidateTokens += max(0, candidateTokens)
            usage.generatedImageCount += max(0, generatedImages)
        }
    }

    nonisolated func reset() {
        state.withLock { $0 = GeminiSessionUsage() }
    }
}
