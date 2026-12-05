//
//  WebArticleFetcher.swift
//  Dante for Creators
//
//  Hardened public-web URL validator, SSRF / DNS-rebinding defender (with NAT64
//  IPv6 support for cellular & Apple App Review), ephemeral cookieless HTTP
//  fetcher with manual single-hop redirect verification, streaming byte caps,
//  and HTML5 charset decoding (Issue #40).
//

#if canImport(CFNetwork)
import CFNetwork
#endif
#if canImport(CoreFoundation)
import CoreFoundation
#endif
#if canImport(Darwin)
import Darwin
#endif
import Foundation
import os
#if canImport(Security)
import Security
#endif

// MARK: - Typed Error Model

nonisolated enum URLImportError: Error, LocalizedError, Equatable, Sendable {
    case emptyURL
    case invalidURL(String)
    case insecureScheme(suggestedHTTPS: String?)
    case unsupportedScheme(String)
    case privateOrBlockedHost
    case offlineOrDNSFailure
    case timedOut
    case tlsError
    case tooManyRedirects
    case redirectBlocked(String)
    case paywalledOrLoginRequired
    case botChallenge
    case javascriptRequired
    case notFound
    case rateLimited
    case unavailableForLegalReasons
    case accessDenied
    case serverError(statusCode: Int)
    case unsupportedContentType(String)
    case responseTooLarge(maxBytes: Int)
    case noReadableContent
    case networkFailure(String)

    var headline: String {
        switch self {
        case .emptyURL, .invalidURL, .unsupportedScheme:
            return "Invalid article URL"
        case .insecureScheme:
            return "HTTPS required"
        case .privateOrBlockedHost, .redirectBlocked:
            return "Address not allowed"
        case .offlineOrDNSFailure:
            return "Couldn't reach this site"
        case .timedOut:
            return "Request timed out"
        case .tlsError:
            return "Secure connection failed"
        case .tooManyRedirects:
            return "Too many redirects"
        case .paywalledOrLoginRequired:
            return "Paywall or sign-in required"
        case .botChallenge:
            return "Site blocked automated reading"
        case .javascriptRequired:
            return "Page requires JavaScript"
        case .notFound:
            return "Article not found"
        case .rateLimited:
            return "Temporarily rate-limited"
        case .unavailableForLegalReasons:
            return "Unavailable in your region"
        case .accessDenied:
            return "Access denied by site"
        case .serverError:
            return "Site temporarily unavailable"
        case .unsupportedContentType:
            return "Unsupported link type"
        case .responseTooLarge:
            return "Page is too large"
        case .noReadableContent:
            return "No readable article found"
        case .networkFailure:
            return "Couldn't fetch article"
        }
    }

    var errorDescription: String? {
        switch self {
        case .emptyURL:
            return "Paste an https:// article, blog post, press release, or newsletter URL to import."
        case .invalidURL(let detail):
            return detail
        case .insecureScheme(let suggested):
            if suggested != nil {
                return "Only secure https:// article URLs are supported. Switch to https:// and try again."
            }
            return "Only secure https:// article URLs are supported."
        case .unsupportedScheme(let scheme):
            return "Links using \"\(scheme):\" are not supported. Paste a public https:// web article URL."
        case .privateOrBlockedHost:
            return "Only public https:// websites can be imported. Local network and private IP addresses are blocked."
        case .offlineOrDNSFailure:
            return "You appear to be offline or the site could not be found. Check your connection and try again."
        case .timedOut:
            return "The website took too long to respond. Try again in a moment or paste the text manually."
        case .tlsError:
            return "Could not establish a verified HTTPS connection to this site."
        case .tooManyRedirects:
            return "This link redirected too many times. Open it in your browser and paste the final article URL."
        case .redirectBlocked(let detail):
            return detail
        case .paywalledOrLoginRequired:
            return "This article appears to be behind a paywall or sign-in. Copy the text in your browser and paste it into Dante instead."
        case .botChallenge:
            return "This site blocks automated readers with a security check. Copy the article text in your browser and paste it manually."
        case .javascriptRequired:
            return "This page requires JavaScript to render its article text. Copy the text in your browser and paste it manually."
        case .notFound:
            return "This webpage returned Not Found (404). Double-check the URL and try again."
        case .rateLimited:
            return "This website is temporarily rate-limiting requests (HTTP 429). Wait a moment and retry."
        case .unavailableForLegalReasons:
            return "This article is unavailable for legal or regional reasons (HTTP 451)."
        case .accessDenied:
            return "This website denied access to the article (HTTP 403). Copy the text in your browser and paste it manually."
        case .serverError(let code):
            return "The website returned a server error (HTTP \(code)). Try again in a moment."
        case .unsupportedContentType(let mime):
            if mime.contains("pdf") {
                return "This link points to a PDF file. Download the PDF or copy its text to import into Dante."
            }
            return "This link does not point to a readable web article (\(mime))."
        case .responseTooLarge(let maxBytes):
            let mb = max(1, maxBytes / (1024 * 1024))
            return "This webpage exceeds the \(mb) MB import limit."
        case .noReadableContent:
            return "Dante could not find readable article text on this page. Copy the text from your browser and paste it manually."
        case .networkFailure(let detail):
            return detail
        }
    }

    var canRetry: Bool {
        switch self {
        case .offlineOrDNSFailure, .timedOut, .rateLimited, .serverError, .networkFailure:
            return true
        default:
            return false
        }
    }

    var suggestsManualPaste: Bool {
        switch self {
        case .paywalledOrLoginRequired, .botChallenge, .javascriptRequired, .accessDenied, .noReadableContent, .timedOut:
            return true
        default:
            return false
        }
    }

    var suggestedHTTPSURL: String? {
        if case .insecureScheme(let suggested) = self {
            return suggested
        }
        return nil
    }
}

// MARK: - Validated URL & Resolved IP Types

nonisolated struct ValidatedWebURL: Equatable, Sendable {
    let url: URL
    let normalizedHost: String
    let displayHost: String
}

nonisolated enum ResolvedIPAddress: Equatable, Sendable {
    case ipv4(UInt32)
    case ipv6([UInt8])
}

typealias HostAddressResolver = @Sendable (String) async throws -> [ResolvedIPAddress]

// MARK: - Strict Public-Web URL Validator & CIDR Allowlist

nonisolated enum WebURLValidator {
    static let maxURLBytes = 2_048
    static let maxHostLength = 253
    static let maxDNSRecords = 64

    private static let blockedExactHosts: Set<String> = [
        "localhost",
        "ip6-localhost",
        "ip6-loopback",
        "broadcasthost",
        "wpad",
    ]

    private static let blockedSuffixes: [String] = [
        ".localhost",
        ".local",
        ".internal",
        ".arpa",
        ".lan",
        ".corp",
        ".intranet",
        ".localdomain",
        ".home",
        ".localnet",
        ".private",
        ".onion",
        ".alt",
        ".invalid",
    ]

    /// Fast O(1) heuristic for Quick Composer single-line pasted URL detection.
    /// Rejects multiline text and overly long buffers before invoking `URLComponents`.
    static func quickDetectedArticleURLString(in rawText: String) -> String? {
        let trimmed = unwrapAngleBrackets(rawText.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= maxURLBytes,
              !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            return nil
        }
        let lowerPrefix = trimmed.prefix(8).lowercased()
        guard lowerPrefix.hasPrefix("https://") || lowerPrefix.hasPrefix("http://") else {
            return nil
        }
        switch validate(trimmed) {
        case .success(let validated):
            return validated.url.absoluteString
        case .failure(.insecureScheme(let suggested)) where suggested != nil:
            return trimmed
        default:
            return nil
        }
    }

    /// Validates a user-supplied or redirect-supplied public HTTPS article URL.
    static func validate(_ rawInput: String) -> Result<ValidatedWebURL, URLImportError> {
        let trimmed = unwrapAngleBrackets(rawInput.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !trimmed.isEmpty else {
            return .failure(.emptyURL)
        }
        guard trimmed.utf8.count <= maxURLBytes else {
            return .failure(.invalidURL("URL is too long (maximum \(maxURLBytes) characters)."))
        }

        // Reject ASCII control characters, spaces, DEL, and backslashes anywhere in the URL.
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v < 0x21 || v == 0x7F || (v >= 0x80 && v <= 0x9F) || scalar == "\\" {
                return .failure(.invalidURL("URL contains invalid or disallowed characters."))
            }
            if isDisallowedBidiOrInvisible(v) {
                return .failure(.invalidURL("URL contains invisible or disallowed control characters."))
            }
        }

        // Inspect scheme strictly up to the first `:` per RFC 3986 (`m-1`), preventing
        // `javascript:alert(1)//https://x` from reflecting arbitrary payloads in error text.
        guard let firstColon = trimmed.firstIndex(of: ":") else {
            return .failure(.invalidURL("Enter a full https:// article URL (for example, https://example.com/post)."))
        }
        let rawScheme = trimmed[..<firstColon]
        guard !rawScheme.isEmpty,
              rawScheme.count <= 32,
              let firstChar = rawScheme.first,
              firstChar.isASCII && firstChar.isLetter,
              rawScheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == ".") }) else {
            return .failure(.invalidURL("Enter a full https:// article URL (for example, https://example.com/post)."))
        }

        let scheme = rawScheme.lowercased()
        let afterColon = trimmed[trimmed.index(after: firstColon)...]
        guard afterColon.hasPrefix("//") else {
            return .failure(.unsupportedScheme(scheme))
        }
        let afterScheme = afterColon.dropFirst(2)

        if scheme == "http" {
            let upgraded = buildSafeHTTPSUpgradeCandidate(fromHTTPURL: trimmed)
            return .failure(.insecureScheme(suggestedHTTPS: upgraded))
        }
        guard scheme == "https" else {
            return .failure(.unsupportedScheme(scheme))
        }

        // Strictly scope `@` and `%` checks to the raw authority slice so Medium/Substack
        // paths (`/@author/post`) and percent-encoded queries (`?q=100%25`) stay valid (`SEC-4`).
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let rawAuthority = afterScheme[..<authorityEnd]
        guard !rawAuthority.isEmpty else {
            return .failure(.invalidURL("URL is missing a website hostname."))
        }
        if rawAuthority.contains("@") || rawAuthority.contains("%") {
            return .failure(.invalidURL("URLs with embedded credentials or encoded host characters are not allowed."))
        }

        guard let components = parseURLComponents(from: trimmed) else {
            return .failure(.invalidURL("URL could not be parsed. Check for typos and try again."))
        }

        guard components.user == nil,
              components.password == nil,
              components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil else {
            return .failure(.invalidURL("URLs with embedded credentials are not allowed."))
        }

        if let port = components.port, port != 443 {
            return .failure(.privateOrBlockedHost)
        }

        guard let rawHost = components.host, !rawHost.isEmpty else {
            return .failure(.invalidURL("URL is missing a website hostname."))
        }

        guard let normalizedHost = normalizeAndValidatePublicDomain(rawHost) else {
            return .failure(.privateOrBlockedHost)
        }

        // Reconstruct canonical HTTPS URL with lowercase ASCII host, explicit port omitted,
        // and client-side `#fragment` stripped (`SEC-4`).
        var canonical = components
        canonical.scheme = "https"
        canonical.host = normalizedHost
        canonical.port = nil
        canonical.fragment = nil

        guard let finalURL = canonical.url else {
            return .failure(.invalidURL("Could not build a valid HTTPS URL."))
        }

        let safeDisplayHost = WebTextSanitizer.sanitizeSingleLine(normalizedHost, maxCharacters: 128)
        return .success(
            ValidatedWebURL(
                url: finalURL,
                normalizedHost: normalizedHost,
                displayHost: safeDisplayHost.isEmpty ? normalizedHost : safeDisplayHost
            )
        )
    }

    private static func unwrapAngleBrackets(_ s: String) -> String {
        if s.hasPrefix("<") && s.hasSuffix(">") && s.count > 2 {
            return String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    private static func parseURLComponents(from raw: String) -> URLComponents? {
        if let direct = URLComponents(string: raw), direct.host != nil {
            return direct
        }
        // Fallback for unencoded non-ASCII internationalized paths or hosts (`M-6`).
        // Safe because ASCII controls, whitespace, `\`, BiDi chars, and `@`/`%` in authority are already rejected.
        if #available(macOS 14.0, iOS 17.0, *),
           let parsedURL = URL(string: raw, encodingInvalidCharacters: true),
           let comps = URLComponents(url: parsedURL, resolvingAgainstBaseURL: false) {
            return comps
        }
        return nil
    }

    private static func buildSafeHTTPSUpgradeCandidate(fromHTTPURL httpURL: String) -> String? {
        guard httpURL.lowercased().hasPrefix("http://") else { return nil }
        let remainder = httpURL.dropFirst(7)
        let authorityEnd = remainder.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? remainder.endIndex
        let rawAuthority = remainder[..<authorityEnd]
        // Reject `@` / `%` in raw authority BEFORE any `:80` URLComponents stripping (`m-2`).
        guard !rawAuthority.isEmpty,
              !rawAuthority.contains("@"),
              !rawAuthority.contains("%") else {
            return nil
        }

        let candidate = "https://" + remainder
        var adjusted = candidate
        if let comps = parseURLComponents(from: candidate), comps.port == 80 {
            var copy = comps
            copy.port = nil
            if let rebuilt = copy.url?.absoluteString {
                adjusted = rebuilt
            }
        }
        if case .success(let validated) = validate(adjusted) {
            return validated.url.absoluteString
        }
        return nil
    }

    /// Normalizes a domain to lowercase ASCII and enforces RFC 1123 public multi-label TLD rules.
    /// Rejects ALL IP literals (decimal/octal/hex/shorthand IPv4 and IPv6), single-label hosts,
    /// fullwidth/homograph punctuation, and private/reserved suffixes.
    static func normalizeAndValidatePublicDomain(_ rawHost: String) -> String? {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return nil }

        // Reject IPv6 brackets, colons, percent zone-IDs, path/query delimiters, and fullwidth/ideographic dots.
        for scalar in host.unicodeScalars {
            let v = scalar.value
            if scalar == "[" || scalar == "]" || scalar == ":" || scalar == "%"
                || scalar == "/" || scalar == "?" || scalar == "#" || scalar == "@" || scalar == "\\"
                || v == 0x3002 || v == 0xFF0E || v == 0xFF61 || v < 0x21 || v == 0x7F
                || isDisallowedBidiOrInvisible(v) {
                return nil
            }
        }

        // Convert IDN Unicode hosts to ASCII Punycode via URLComponents if non-ASCII.
        if !host.allSatisfy(\.isASCII) {
            guard let idnURL = URL(string: "https://\(host)"),
                  let asciiHost = URLComponents(url: idnURL, resolvingAgainstBaseURL: false)?.percentEncodedHost,
                  !asciiHost.contains("%"),
                  asciiHost.allSatisfy(\.isASCII) else {
                return nil
            }
            host = asciiHost
        }

        host = host.lowercased()

        // Strip at most ONE trailing FQDN dot; reject `..` or leading dot.
        if host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty,
              host.utf8.count <= maxHostLength,
              !host.hasPrefix("."),
              !host.hasSuffix("."),
              !host.contains("..") else {
            return nil
        }

        if blockedExactHosts.contains(host) {
            return nil
        }
        for suffix in blockedSuffixes where host.hasSuffix(suffix) {
            return nil
        }

        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }

        for label in labels {
            guard (1...63).contains(label.count),
                  let first = label.first,
                  let last = label.last,
                  first != "-",
                  last != "-" else {
                return nil
            }
            for scalar in label.unicodeScalars {
                let v = scalar.value
                let ok = (v >= 0x30 && v <= 0x39)      // 0-9
                    || (v >= 0x61 && v <= 0x7A)         // a-z
                    || v == 0x2D                        // -
                if !ok { return nil }
            }
        }

        // Final TLD label must be strictly alphabetic (`[a-z]{2,63}`) OR valid Punycode (`xn--...`).
        // Per WHATWG URL "ends-in-a-number", this provably blocks ALL decimal, octal, hex,
        // and shorthand IPv4 addresses (e.g., 127.0.0.1, 127.1, 0x7f.0.0.1, 0177.0.0.1, 2130706433).
        guard let tld = labels.last else { return nil }
        let isAlphaTLD = tld.count >= 2 && tld.allSatisfy { $0 >= "a" && $0 <= "z" }
        let isPunycodeTLD = tld.hasPrefix("xn--") && tld.count >= 6
        guard isAlphaTLD || isPunycodeTLD else {
            return nil
        }

        return host
    }

    // MARK: - Binary IPv4 / IPv6 Public-Routable Allowlist (NAT64-Safe)

    static func isPublicIPv4(_ ip: UInt32) -> Bool {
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

    /// Default-deny IPv6 global-unicast allowlist (`2000::/3`), with embedded-IPv4 validation
    /// for Well-Known NAT64 (`64:ff9b::/96` — required by cellular IPv6-only carriers and Apple
    /// App Review) and dual-stack IPv4-mapped IPv6 (`::ffff:0:0/96`).
    static func isPublicIPv6(_ bytes: [UInt8]) -> Bool {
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

        // Default-deny: require Global Unicast 2000::/3 (`001xxxxx`)
        guard (bytes[0] & 0xE0) == 0x20 else { return false }

        // Exclude IANA non-global sub-allocations inside 2000::/3:
        // - 2001:0000::/23 (IETF protocol assignments, Teredo, benchmarking, ORCHID/v2)
        if bytes[0] == 0x20 && bytes[1] == 0x01 && (bytes[2] & 0xFE) == 0x00 { return false }
        // - 2001:db8::/32 (Documentation)
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0D && bytes[3] == 0xB8 { return false }
        // - 2002::/16 (6to4)
        if bytes[0] == 0x20 && bytes[1] == 0x02 { return false }
        // - 3fff::/20 (RFC 9637 Documentation)
        if bytes[0] == 0x3F && bytes[1] == 0xFF && (bytes[2] & 0xF0) == 0x00 { return false }

        return true
    }

    static func isPublicAddress(_ address: ResolvedIPAddress) -> Bool {
        switch address {
        case .ipv4(let ip):    return isPublicIPv4(ip)
        case .ipv6(let bytes): return isPublicIPv6(bytes)
        }
    }

    static func isPublicIPString(_ ipString: String) -> Bool {
        var cleaned = ipString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.hasPrefix("[") && cleaned.hasSuffix("]") {
            cleaned = String(cleaned.dropFirst().dropLast())
        }
        // Fail closed on IPv6 scope/zone identifiers (`fe80::1%en0`) or empty strings.
        guard !cleaned.isEmpty, !cleaned.contains("%") else { return false }

        #if canImport(Darwin)
        if cleaned.contains(":") {
            var addr6 = in6_addr()
            guard cleaned.withCString({ inet_pton(AF_INET6, $0, &addr6) }) == 1 else { return false }
            let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
            return isPublicIPv6(bytes)
        } else {
            var addr4 = in_addr()
            guard cleaned.withCString({ inet_pton(AF_INET, $0, &addr4) }) == 1 else { return false }
            return isPublicIPv4(UInt32(bigEndian: addr4.s_addr))
        }
        #else
        return false
        #endif
    }

    static func validateResolvedAddresses(_ addresses: [ResolvedIPAddress]) -> Result<Void, URLImportError> {
        guard !addresses.isEmpty else {
            return .failure(.offlineOrDNSFailure)
        }
        for address in addresses {
            if !isPublicAddress(address) {
                return .failure(.privateOrBlockedHost)
            }
        }
        return .success(())
    }

    static func isDisallowedBidiOrInvisible(_ v: UInt32) -> Bool {
        v == 0x00AD                          // Soft hyphen
            || v == 0x061C                   // Arabic Letter Mark
            || (v >= 0x200B && v <= 0x200F)  // Zero-width / LRM / RLM
            || v == 0x2028 || v == 0x2029    // Line / Paragraph separators
            || (v >= 0x202A && v <= 0x202E)  // BiDi embedding / override
            || (v >= 0x2060 && v <= 0x2064)  // Word joiner / invisible math operators
            || (v >= 0x2066 && v <= 0x2069)  // BiDi isolates
            || v == 0xE000 || v == 0xE001    // Internal ScriptImporter PUA escape sentinels
            || v == 0xFEFF                   // BOM / ZWNBSP
            || (v >= 0xFFF9 && v <= 0xFFFB)  // Interlinear annotation anchors
            || (v >= 0xE0000 && v <= 0xE007F) // Unicode Tags
    }
}

// MARK: - Shared BiDi / Control / Combining-Mark Sanitizer

nonisolated enum WebTextSanitizer {
    static let maxConsecutiveCombiningMarks = 8

    /// Strips NUL, C0/C1 control characters (preserving `\n` and `\t` when `allowNewlines` is true,
    /// or normalizing `\n`/`\r`/`\t` to ASCII space when `allowNewlines` is false so pretty-printed HTML
    /// never fuses adjacent words), soft hyphens, BiDi spoofing/invisible scalars, and caps combining marks (`SEC-5`).
    static func sanitize(_ input: String, allowNewlines: Bool = true) -> String {
        guard !input.isEmpty else { return "" }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(input.unicodeScalars.count)
        var consecutiveCombining = 0

        for scalar in input.unicodeScalars {
            let v = scalar.value
            if !allowNewlines && (v == 0x0A || v == 0x0D || v == 0x09) {
                consecutiveCombining = 0
                out.append(UnicodeScalar(0x20))
                continue
            }
            if v == 0x00 || (v < 0x20 && (!allowNewlines || (v != 0x0A && v != 0x09))) {
                continue
            }
            if v == 0x7F || (v >= 0x80 && v <= 0x9F) {
                continue
            }
            if WebURLValidator.isDisallowedBidiOrInvisible(v) {
                continue
            }
            let cat = scalar.properties.generalCategory
            if cat == .nonspacingMark || cat == .spacingMark || cat == .enclosingMark {
                consecutiveCombining += 1
                if consecutiveCombining > maxConsecutiveCombiningMarks {
                    continue
                }
            } else {
                consecutiveCombining = 0
            }
            out.append(scalar)
        }
        return String(out)
    }

    static func sanitizeSingleLine(_ input: String, maxCharacters: Int, maxUTF8Bytes: Int? = nil) -> String {
        let cleaned = sanitize(input, allowNewlines: false)
        var collapsed = ""
        collapsed.reserveCapacity(min(cleaned.count, maxCharacters))
        var pendingSpace = false
        for ch in cleaned {
            if ch.isWhitespace || ch.isNewline {
                if !collapsed.isEmpty {
                    pendingSpace = true
                }
            } else {
                if pendingSpace {
                    collapsed.append(" ")
                    pendingSpace = false
                }
                collapsed.append(ch)
            }
        }
        var result = collapsed
        if result.count > maxCharacters {
            result = String(result.prefix(maxCharacters)).trimmingCharacters(in: .whitespaces)
        }
        if let maxUTF8Bytes, result.utf8.count > maxUTF8Bytes {
            result = truncateToUTF8Bytes(result, maxBytes: maxUTF8Bytes)
        }
        return result
    }

    static func truncateToUTF8Bytes(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        guard text.utf8.count > maxBytes else { return text }
        var out = ""
        out.reserveCapacity(min(text.count, maxBytes))
        var byteCount = 0
        for ch in text {
            let chBytes = ch.utf8.count
            if byteCount + chBytes > maxBytes {
                break
            }
            out.append(ch)
            byteCount += chBytes
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - Fetched Document & Fetcher Protocol

nonisolated enum WebDocumentContentKind: Equatable, Sendable {
    case html
    case markdown
    case plainText
}

nonisolated struct FetchedWebDocument: Equatable, Sendable {
    let finalURL: URL
    let displayHost: String
    let contentKind: WebDocumentContentKind
    let text: String
    let httpStatusCode: Int

    nonisolated init(
        finalURL: URL,
        displayHost: String,
        contentKind: WebDocumentContentKind,
        text: String,
        httpStatusCode: Int = 200
    ) {
        self.finalURL = finalURL
        self.displayHost = displayHost
        self.contentKind = contentKind
        self.text = text
        self.httpStatusCode = httpStatusCode
    }
}

nonisolated protocol WebArticleFetching: Sendable {
    nonisolated func fetch(urlString: String) async throws -> FetchedWebDocument
}

// MARK: - Ephemeral Cookieless Hardened Fetcher

nonisolated final class URLSessionWebArticleFetcher: WebArticleFetching, Sendable {
    static let maxDownloadBytes = 4 * 1024 * 1024        // 4 MiB decoded payload cap
    static let maxErrorSnippetBytes = 64 * 1024          // 64 KiB cap for 403 / 503 bot/paywall inspection
    static let maxRedirects = 5
    static let totalDeadlineSeconds: Double = 20.0
    static let dnsTimeoutSeconds: Double = 8.0
    static let maxConcurrentDNSLookups = 6

    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) DanteForCreators/1.0"

    private static let dnsQueue = DispatchQueue(
        label: "com.playbookinteractivemediallc.dante.url-import.dns",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let dnsInFlightCount = OSAllocatedUnfairLock<Int>(initialState: 0)

    private let sessionConfigurationFactory: @Sendable () -> URLSessionConfiguration
    private let hostResolver: HostAddressResolver
    private let proxyDetector: @Sendable (URL) -> Bool
    private let allowEmptyRemoteAddressMetricsForTesting: Bool

    nonisolated init(
        sessionConfigurationFactory: @escaping @Sendable () -> URLSessionConfiguration = { URLSessionWebArticleFetcher.makeDefaultConfiguration() },
        hostResolver: @escaping HostAddressResolver = { try await URLSessionWebArticleFetcher.resolveHostAddresses(host: $0) },
        proxyDetector: @escaping @Sendable (URL) -> Bool = { URLSessionWebArticleFetcher.hasExplicitSystemProxy(for: $0) },
        allowEmptyRemoteAddressMetricsForTesting: Bool = false
    ) {
        self.sessionConfigurationFactory = sessionConfigurationFactory
        self.hostResolver = hostResolver
        self.proxyDetector = proxyDetector
        self.allowEmptyRemoteAddressMetricsForTesting = allowEmptyRemoteAddressMetricsForTesting
    }

    nonisolated static func makeDefaultConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 2
        #if canImport(Security)
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        #endif
        return config
    }

    nonisolated func fetch(urlString: String) async throws -> FetchedWebDocument {
        let initial = try WebURLValidator.validate(urlString).get()
        let deadline = ContinuousClock.now + .seconds(Self.totalDeadlineSeconds)

        var current = initial
        var visitedURLs: Set<String> = [current.url.absoluteString]
        var redirectCount = 0

        while true {
            try Task.checkCancellation()
            let remaining = Self.remainingSeconds(until: deadline)
            guard remaining > 0.2 else {
                throw URLImportError.timedOut
            }

            // Always run pre-connect DNS validation (`SEC-B2`). If an explicit static system proxy
            // is active, still block hosts that resolve locally to private IPs; only tolerate
            // local `.offlineOrDNSFailure` to preserve split-DNS corporate proxy support.
            let usesProxy = proxyDetector(current.url)
            let dnsBudget = min(Self.dnsTimeoutSeconds, remaining)
            do {
                let resolved = try await Self.resolveWithTimeout(
                    host: current.normalizedHost,
                    timeoutSeconds: dnsBudget,
                    resolver: hostResolver
                )
                try WebURLValidator.validateResolvedAddresses(resolved).get()
            } catch URLImportError.offlineOrDNSFailure where usesProxy {
                // Split-DNS corporate proxy resolves public hostnames remotely.
            }

            let hopRemaining = Self.remainingSeconds(until: deadline)
            guard hopRemaining > 0.2 else {
                throw URLImportError.timedOut
            }

            let request = Self.makeRequest(for: current.url, timeoutSeconds: min(15.0, hopRemaining))
            let hopResult = try await performSingleHop(
                request: request,
                usesSystemProxy: usesProxy,
                remainingSeconds: hopRemaining
            )

            let status = hopResult.response.statusCode

            // Handle valid HTTP redirects (301, 302, 303, 307, 308 only — never 300/305).
            if [301, 302, 303, 307, 308].contains(status) {
                redirectCount += 1
                guard redirectCount <= Self.maxRedirects else {
                    throw URLImportError.tooManyRedirects
                }
                guard let rawLocation = hopResult.response.value(forHTTPHeaderField: "Location"),
                      !rawLocation.isEmpty else {
                    throw URLImportError.redirectBlocked("Website returned an incomplete redirect.")
                }
                let nextValidated = try Self.validateRedirectTarget(rawLocation: rawLocation, relativeTo: current.url)
                guard visitedURLs.insert(nextValidated.url.absoluteString).inserted else {
                    throw URLImportError.tooManyRedirects
                }
                current = nextValidated
                continue
            }

            if (300...399).contains(status) {
                throw URLImportError.redirectBlocked("Unsupported redirect status (HTTP \(status)).")
            }

            // Classify non-2xx HTTP responses cleanly.
            if !(200...299).contains(status) {
                throw Self.classifyHTTPFailure(
                    statusCode: status,
                    response: hopResult.response,
                    snippetData: hopResult.data
                )
            }

            if status == 204 || hopResult.data.isEmpty {
                throw URLImportError.noReadableContent
            }

            let contentKind = try Self.resolveContentKind(response: hopResult.response, data: hopResult.data)
            let decodedText = Self.decodeWebText(
                data: hopResult.data,
                response: hopResult.response,
                isHTML: contentKind == .html
            )
            guard !decodedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw URLImportError.noReadableContent
            }

            return FetchedWebDocument(
                finalURL: current.url,
                displayHost: current.displayHost,
                contentKind: contentKind,
                text: decodedText,
                httpStatusCode: status
            )
        }
    }

    // MARK: - Single-Hop Execution

    private nonisolated struct HopResult: Sendable {
        let data: Data
        let response: HTTPURLResponse
    }

    private nonisolated func performSingleHop(
        request: URLRequest,
        usesSystemProxy: Bool,
        remainingSeconds: Double
    ) async throws -> HopResult {
        let config = sessionConfigurationFactory()
        config.timeoutIntervalForRequest = min(config.timeoutIntervalForRequest, remainingSeconds)
        config.timeoutIntervalForResource = min(config.timeoutIntervalForResource, remainingSeconds)

        let delegate = SingleHopTransferDelegate(
            maxBodyBytes: Self.maxDownloadBytes,
            maxErrorSnippetBytes: Self.maxErrorSnippetBytes,
            usesSystemProxy: usesSystemProxy,
            allowEmptyRemoteAddressMetricsForTesting: allowEmptyRemoteAddressMetricsForTesting
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await delegate.perform(request: request, session: session)
    }

    private nonisolated static func makeRequest(for url: URL, timeoutSeconds: Double) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeoutSeconds)
        req.httpMethod = "GET"
        req.httpShouldHandleCookies = false
        req.setValue("text/html, application/xhtml+xml, text/markdown;q=0.9, text/plain;q=0.8", forHTTPHeaderField: "Accept")
        req.setValue(sanitizedAcceptLanguage(), forHTTPHeaderField: "Accept-Language")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return req
    }

    nonisolated static func sanitizedAcceptLanguage(from preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        guard let first = preferredLanguages.first else { return "en-US,en;q=0.9" }
        let base = first.split(separator: "@", maxSplits: 1).first.map(String.init) ?? first
        let cleaned = base.replacingOccurrences(of: "_", with: "-")
        var filtered = ""
        for scalar in cleaned.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A) || v == 0x2D
            if ok && filtered.count < 16 {
                filtered.unicodeScalars.append(scalar)
            }
        }
        guard filtered.count >= 2 else { return "en-US,en;q=0.9" }
        if let dash = filtered.firstIndex(of: "-") {
            let primary = String(filtered[..<dash])
            if primary.count >= 2 {
                return "\(filtered),\(primary);q=0.9"
            }
        }
        return filtered
    }

    private nonisolated static func remainingSeconds(until deadline: ContinuousClock.Instant) -> Double {
        let delta = ContinuousClock.now.duration(to: deadline)
        let comps = delta.components
        return Double(comps.seconds) + Double(comps.attoseconds) / 1e18
    }

    // MARK: - Redirect Validation

    nonisolated static func validateRedirectTarget(
        rawLocation: String,
        relativeTo currentURL: URL
    ) throws -> ValidatedWebURL {
        let trimmed = rawLocation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= WebURLValidator.maxURLBytes else {
            throw URLImportError.redirectBlocked("Website redirected to an invalid URL.")
        }
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F || scalar == "\\" {
                throw URLImportError.redirectBlocked("Website redirected to a malformed address.")
            }
        }
        guard let resolved = URL(string: trimmed, relativeTo: currentURL)?.absoluteURL else {
            throw URLImportError.redirectBlocked("Website redirected to an unreadable URL.")
        }
        switch WebURLValidator.validate(resolved.absoluteString) {
        case .success(let validated):
            return validated
        case .failure(.insecureScheme):
            throw URLImportError.redirectBlocked("Blocked redirect from HTTPS to an insecure HTTP address.")
        case .failure(.privateOrBlockedHost):
            throw URLImportError.redirectBlocked("Blocked redirect to a private or local network address.")
        case .failure(let other):
            throw URLImportError.redirectBlocked(other.localizedDescription)
        }
    }

    // MARK: - Off-Pool Bounded DNS & System Proxy Detection

    nonisolated static func hasExplicitSystemProxy(for url: URL) -> Bool {
        #if canImport(CFNetwork)
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() else {
            return false
        }
        let proxies = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue()
        guard let list = proxies as? [[String: Any]], let first = list.first else {
            return false
        }
        let typeKey = kCFProxyTypeKey as String
        guard let proxyType = first[typeKey] as? String else {
            return false
        }
        // Only treat explicit static HTTP/HTTPS/SOCKS proxies as system proxies (`SEC-B2`).
        // PAC / AutoConfiguration URLs may evaluate to DIRECT and must never bypass direct checks.
        return proxyType == (kCFProxyTypeHTTP as String)
            || proxyType == (kCFProxyTypeHTTPS as String)
            || proxyType == (kCFProxyTypeSOCKS as String)
        #else
        return false
        #endif
    }

    private nonisolated static func resolveWithTimeout(
        host: String,
        timeoutSeconds: Double,
        resolver: @escaping HostAddressResolver
    ) async throws -> [ResolvedIPAddress] {
        try await withThrowingTaskGroup(of: [ResolvedIPAddress].self) { group in
            group.addTask {
                try await resolver(host)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(max(0.25, timeoutSeconds)))
                throw URLImportError.timedOut
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw URLImportError.offlineOrDNSFailure
            }
            return first
        }
    }

    private nonisolated struct DNSContinuationState: Sendable {
        var continuation: CheckedContinuation<[ResolvedIPAddress], Error>?
        var isDone = false
    }

    nonisolated static func resolveHostAddresses(host: String) async throws -> [ResolvedIPAddress] {
        #if canImport(Darwin)
        // Cap concurrent blocking `getaddrinfo` pthreads to prevent libdispatch thread-pool starvation (`SEC-M2`).
        let acquiredSlot: Bool = dnsInFlightCount.withLock { count in
            guard count < maxConcurrentDNSLookups else { return false }
            count += 1
            return true
        }
        guard acquiredSlot else {
            throw URLImportError.timedOut
        }

        let gate = OSAllocatedUnfairLock<DNSContinuationState>(initialState: DNSContinuationState())
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldDispatch: Bool = gate.withLock { state in
                    if state.isDone {
                        return false
                    }
                    state.continuation = continuation
                    return true
                }
                guard shouldDispatch else {
                    dnsInFlightCount.withLock { $0 = max(0, $0 - 1) }
                    continuation.resume(throwing: CancellationError())
                    return
                }
                dnsQueue.async {
                    defer {
                        dnsInFlightCount.withLock { $0 = max(0, $0 - 1) }
                    }
                    if gate.withLock({ $0.isDone }) {
                        return
                    }
                    let result = performBlockingGetAddrInfo(host: host)
                    let cont: CheckedContinuation<[ResolvedIPAddress], Error>? = gate.withLock { state in
                        guard !state.isDone, let pending = state.continuation else { return nil }
                        state.isDone = true
                        state.continuation = nil
                        return pending
                    }
                    guard let cont else { return }
                    switch result {
                    case .success(let addrs):
                        cont.resume(returning: addrs)
                    case .failure(let err):
                        cont.resume(throwing: err)
                    }
                }
            }
        } onCancel: {
            let cont: CheckedContinuation<[ResolvedIPAddress], Error>? = gate.withLock { state in
                guard !state.isDone else { return nil }
                state.isDone = true
                let pending = state.continuation
                state.continuation = nil
                return pending
            }
            cont?.resume(throwing: CancellationError())
        }
        #else
        return []
        #endif
    }

    #if canImport(Darwin)
    private nonisolated static func performBlockingGetAddrInfo(host: String) -> Result<[ResolvedIPAddress], URLImportError> {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM

        var resultPtr: UnsafeMutablePointer<addrinfo>?
        let status = host.withCString { hostCStr in
            getaddrinfo(hostCStr, nil, &hints, &resultPtr)
        }
        guard status == 0, let first = resultPtr else {
            return .failure(.offlineOrDNSFailure)
        }
        defer { freeaddrinfo(first) }

        var addresses: [ResolvedIPAddress] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            if addresses.count >= WebURLValidator.maxDNSRecords {
                // Fail closed if DNS returned more than `maxDNSRecords` entries so record #65+ cannot hide a private IP (`SEC-B3`).
                return .failure(.privateOrBlockedHost)
            }
            defer { cursor = current.pointee.ai_next }
            guard let sockaddrPtr = current.pointee.ai_addr else { continue }
            let family = Int32(sockaddrPtr.pointee.sa_family)
            if family == AF_INET {
                let sin = sockaddrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                addresses.append(.ipv4(UInt32(bigEndian: sin.sin_addr.s_addr)))
            } else if family == AF_INET6 {
                let sin6 = sockaddrPtr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                var addr6 = sin6.sin6_addr
                let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
                addresses.append(.ipv6(bytes))
            }
        }
        guard !addresses.isEmpty else {
            return .failure(.offlineOrDNSFailure)
        }
        return .success(addresses)
    }
    #endif

    // MARK: - Content-Type, Binary Sniffing & Error Classification

    nonisolated static func rawMIMEType(from response: HTTPURLResponse) -> String? {
        guard let rawHeader = response.value(forHTTPHeaderField: "Content-Type") else {
            return nil
        }
        let mime = rawHeader.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return (mime?.isEmpty == false) ? mime : nil
    }

    nonisolated static func isAllowedMIME(_ mime: String) -> Bool {
        mime == "text/html"
            || mime == "application/xhtml+xml"
            || mime == "text/plain"
            || mime == "text/markdown"
            || mime == "text/x-markdown"
    }

    nonisolated static func looksLikeBinaryPayload(_ data: Data) -> String? {
        let prefix = Array(data.prefix(512))
        guard !prefix.isEmpty else { return nil }

        if prefix.count >= 5 && prefix[0] == 0x25 && prefix[1] == 0x50 && prefix[2] == 0x44 && prefix[3] == 0x46 && prefix[4] == 0x2D {
            return "application/pdf"
        }
        if prefix.count >= 4 && prefix[0] == 0x89 && prefix[1] == 0x50 && prefix[2] == 0x4E && prefix[3] == 0x47 {
            return "image/png"
        }
        if prefix.count >= 3 && prefix[0] == 0xFF && prefix[1] == 0xD8 && prefix[2] == 0xFF {
            return "image/jpeg"
        }
        if prefix.count >= 4 && prefix[0] == 0x47 && prefix[1] == 0x49 && prefix[2] == 0x46 && prefix[3] == 0x38 {
            return "image/gif"
        }
        if prefix.count >= 4 && prefix[0] == 0x50 && prefix[1] == 0x4B && prefix[2] == 0x03 && prefix[3] == 0x04 {
            return "application/zip"
        }
        if prefix.count >= 2 && prefix[0] == 0x1F && prefix[1] == 0x8B {
            return "application/gzip"
        }
        // Reject UTF-16 BOM? No — allow UTF-16 BOM (`FF FE` / `FE FF`). Otherwise reject NUL bytes.
        let hasUTF16BOM = prefix.count >= 2
            && ((prefix[0] == 0xFF && prefix[1] == 0xFE) || (prefix[0] == 0xFE && prefix[1] == 0xFF))
        if !hasUTF16BOM && prefix.contains(0x00) {
            return "application/octet-stream"
        }
        return nil
    }

    private nonisolated static func resolveContentKind(
        response: HTTPURLResponse,
        data: Data
    ) throws -> WebDocumentContentKind {
        if let binaryMIME = looksLikeBinaryPayload(data) {
            throw URLImportError.unsupportedContentType(binaryMIME)
        }
        if let mime = rawMIMEType(from: response) {
            if mime == "text/markdown" || mime == "text/x-markdown" {
                return .markdown
            }
            if mime == "text/plain" {
                return .plainText
            }
            if mime == "text/html" || mime == "application/xhtml+xml" {
                return .html
            }
            throw URLImportError.unsupportedContentType(mime)
        }
        // No Content-Type header: sniff leading trimmed bytes for JSON vs HTML vs plain text.
        let sample = String(decoding: data.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if sample.hasPrefix("{") || sample.hasPrefix("[") {
            throw URLImportError.unsupportedContentType("application/json")
        }
        let lowerSample = sample.lowercased()
        if lowerSample.contains("<!doctype html") || lowerSample.contains("<html") || lowerSample.contains("<body") || lowerSample.contains("<article") || lowerSample.contains("<p>") {
            return .html
        }
        return .plainText
    }

    private nonisolated static func classifyHTTPFailure(
        statusCode: Int,
        response: HTTPURLResponse,
        snippetData: Data
    ) -> URLImportError {
        switch statusCode {
        case 401, 402:
            return .paywalledOrLoginRequired
        case 403, 503:
            let cfMitigated = response.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() ?? ""
            let snippet = String(decoding: snippetData.prefix(maxErrorSnippetBytes), as: UTF8.self).lowercased()
            if cfMitigated.contains("challenge")
                || snippet.contains("cf-browser-verification")
                || snippet.contains("just a moment...")
                || snippet.contains("checking your browser before accessing")
                || snippet.contains("checking if the site connection is secure")
                || snippet.contains("attention required! | cloudflare")
                || snippet.contains("enable javascript and cookies to continue")
                || snippet.contains("datadome")
                || snippet.contains("px-captcha") {
                return .botChallenge
            }
            if statusCode == 403 {
                if snippet.contains("paywall") || snippet.contains("subscribe") || snippet.contains("sign in") {
                    return .paywalledOrLoginRequired
                }
                return .accessDenied
            }
            return .serverError(statusCode: statusCode)
        case 404, 410:
            return .notFound
        case 429:
            return .rateLimited
        case 451:
            return .unavailableForLegalReasons
        case 500...599:
            return .serverError(statusCode: statusCode)
        default:
            return .networkFailure("Website returned HTTP \(statusCode).")
        }
    }

    // MARK: - HTML5 Charset Decoder (`FM-4`, `SEC-5`, `MNT-2`)

    nonisolated static func decodeWebText(
        data: Data,
        response: HTTPURLResponse,
        isHTML: Bool = true
    ) -> String {
        guard !data.isEmpty else { return "" }

        // 1. BOM sniff (strips BOM bytes cleanly)
        if data.count >= 3, data[data.startIndex] == 0xEF, data[data.startIndex + 1] == 0xBB, data[data.startIndex + 2] == 0xBF {
            return String(decoding: data.dropFirst(3), as: UTF8.self)
        }
        if data.count >= 2, data[data.startIndex] == 0xFF, data[data.startIndex + 1] == 0xFE {
            return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) ?? String(decoding: data, as: UTF8.self)
        }
        if data.count >= 2, data[data.startIndex] == 0xFE, data[data.startIndex + 1] == 0xFF {
            return String(data: data.dropFirst(2), encoding: .utf16BigEndian) ?? String(decoding: data, as: UTF8.self)
        }

        // 2. Declared HTTP Content-Type charset parameter
        let declaredHeaderCharset = extractCharsetFromContentType(response.value(forHTTPHeaderField: "Content-Type"))
            ?? response.textEncodingName
        if let charsetName = sanitizeCharsetName(declaredHeaderCharset),
           let decoded = decode(data: data, ianaCharsetName: charsetName) {
            return decoded
        }

        // 3. Raw-byte ASCII scan of first 2,048 bytes for HTML <meta charset> / <meta http-equiv="content-type">
        //    Only run for HTML payloads so Markdown/plainText docs mentioning `<meta>` never mis-decode (`Ponytail-M8`).
        if isHTML,
           let metaCharset = sniffHTMLMetaCharset(in: data.prefix(2_048)),
           let cleanMeta = sanitizeCharsetName(metaCharset),
           let decoded = decode(data: data, ianaCharsetName: cleanMeta) {
            return decoded
        }

        // 4. Undeclared fallback: strict UTF-8, then Windows-1252
        if let strictUTF8 = String(data: data, encoding: .utf8) {
            return strictUTF8
        }
        return String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }

    nonisolated static func extractCharsetFromContentType(_ header: String?) -> String? {
        guard let header else { return nil }
        let parts = header.split(separator: ";")
        for part in parts.dropFirst() {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("charset=") {
                var val = String(trimmed.dropFirst(8)).trimmingCharacters(in: .whitespacesAndNewlines)
                if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
                    if val.count >= 2 { val = String(val.dropFirst().dropLast()) }
                }
                return val
            }
        }
        return nil
    }

    nonisolated static func sanitizeCharsetName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.count <= 40 else { return nil }
        // Explicitly reject UTF-7 and all its IANA aliases (`SEC-5`, `SEC-M1`).
        if trimmed.contains("utf-7") || trimmed.contains("utf7") || trimmed == "csunicode11utf7" {
            return nil
        }
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 0x30 && v <= 0x39) || (v >= 0x61 && v <= 0x7A) || v == 0x2D || v == 0x5F || v == 0x2E
            if !ok { return nil }
        }
        return trimmed
    }

    private nonisolated static func decode(data: Data, ianaCharsetName: String) -> String? {
        // When UTF-8 is explicitly declared, decode lossily so 1 bad byte never causes whole-page Windows-1252 mojibake (`FM-4`).
        if ianaCharsetName == "utf-8" || ianaCharsetName == "utf8" {
            return String(decoding: data, as: UTF8.self)
        }
        // Per HTML5 Encoding Standard, iso-8859-1 / latin1 map to Windows-1252.
        if ianaCharsetName == "iso-8859-1" || ianaCharsetName == "latin1" || ianaCharsetName == "latin-1" || ianaCharsetName == "windows-1252" || ianaCharsetName == "cp1252" {
            return String(data: data, encoding: .windowsCP1252)
        }
        if ianaCharsetName == "us-ascii" || ianaCharsetName == "ascii" {
            return String(data: data, encoding: .windowsCP1252)
        }
        if ianaCharsetName == "utf-16le" {
            return String(data: data, encoding: .utf16LittleEndian)
        }
        if ianaCharsetName == "utf-16be" {
            return String(data: data, encoding: .utf16BigEndian)
        }
        if ianaCharsetName == "utf-16" {
            return String(data: data, encoding: .utf16)
        }
        #if canImport(CoreFoundation)
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(ianaCharsetName as CFString)
        let invalidEncoding = CFStringEncoding(kCFStringEncodingInvalidId)
        if cfEncoding != invalidEncoding {
            let blockedEncodings: Set<CFStringEncoding> = [
                CFStringConvertIANACharSetNameToEncoding("utf-7" as CFString),
                CFStringConvertIANACharSetNameToEncoding("utf-7-imap" as CFString),
                CFStringBuiltInEncodings.UTF32.rawValue,
                CFStringBuiltInEncodings.UTF32BE.rawValue,
                CFStringBuiltInEncodings.UTF32LE.rawValue,
            ]
            if blockedEncodings.contains(cfEncoding) {
                return nil
            }
            if let canonicalIANA = CFStringConvertEncodingToIANACharSetName(cfEncoding) as String? {
                let lowerCanonical = canonicalIANA.lowercased()
                if lowerCanonical.contains("utf-7") || lowerCanonical.contains("utf7") || lowerCanonical.contains("utf-32") {
                    return nil
                }
            }
            let nsEncoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
            return String(data: data, encoding: String.Encoding(rawValue: nsEncoding))
        }
        #endif
        return nil
    }

    nonisolated static func sniffHTMLMetaCharset(in prefixData: Data) -> String? {
        // ASCII-only raw-byte scan of leading 2 KiB for `<meta charset=...>` or `<meta http-equiv="content-type" content="...; charset=...">`
        let ascii = String(bytes: prefixData.map { $0 < 0x80 ? $0 : 0x20 }, encoding: .ascii) ?? ""
        let lower = ascii.lowercased()
        var cursor = lower.startIndex

        while let metaStart = lower.range(of: "<meta", range: cursor..<lower.endIndex) {
            guard let tagEnd = lower[metaStart.upperBound...].firstIndex(of: ">") else { break }
            let tagSlice = lower[metaStart.upperBound..<tagEnd]
            let isContentTypeMeta = tagSlice.contains("http-equiv") && tagSlice.contains("content-type")
            // Avoid matching arbitrary `<meta name="description" content="charset=iso-8859-1">` (`Ponytail-M8`).
            let hasStandaloneCharsetAttr: Bool = {
                guard let contentRange = tagSlice.range(of: "content") else { return true }
                guard let charsetRange = tagSlice.range(of: "charset") else { return false }
                return charsetRange.lowerBound < contentRange.lowerBound
            }()

            if (isContentTypeMeta || hasStandaloneCharsetAttr),
               let charsetRange = tagSlice.range(of: "charset") {
                var after = tagSlice[charsetRange.upperBound...].drop(while: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" })
                if after.first == "=" {
                    after = after.dropFirst().drop(while: { $0 == " " || $0 == "\t" || $0 == "\r" || $0 == "\n" })
                    let quote: Character? = (after.first == "\"" || after.first == "'") ? after.first : nil
                    if quote != nil { after = after.dropFirst() }
                    let token = after.prefix(while: { ch in
                        if let q = quote { return ch != q && ch != ";" && ch != ">" }
                        return !ch.isWhitespace && ch != ";" && ch != "\"" && ch != "'" && ch != ">" && ch != "/"
                    })
                    if !token.isEmpty {
                        return String(token)
                    }
                }
            }
            cursor = lower.index(after: tagEnd)
        }
        return nil
    }

    // MARK: - Hardened Single-Hop URLSession Delegate (`OSAllocatedUnfairLock`, Zero `@unchecked Sendable`)

    private nonisolated final class SingleHopTransferDelegate: NSObject, URLSessionDataDelegate, Sendable {
        private nonisolated struct State: Sendable {
            var receivedData = Data()
            var httpResponse: HTTPURLResponse?
            var terminalError: URLImportError?
            var activeMaxBytes: Int
            var isRedirectResponse = false
            var hasCompletedBinarySniff = false
            var observedDirectRemoteAddresses: [String?] = []
            var observedAnyNonProxyNetworkLoad = false
            var observedProxyNetworkLoad = false
            var continuation: CheckedContinuation<HopResult, Error>?
            var activeTask: URLSessionDataTask?
            var isCancelled = false
            var hasCompleted = false
        }

        private let maxBodyBytes: Int
        private let maxErrorSnippetBytes: Int
        private let usesSystemProxy: Bool
        private let allowEmptyRemoteAddressMetricsForTesting: Bool
        private let state: OSAllocatedUnfairLock<State>

        nonisolated init(
            maxBodyBytes: Int,
            maxErrorSnippetBytes: Int,
            usesSystemProxy: Bool,
            allowEmptyRemoteAddressMetricsForTesting: Bool
        ) {
            self.maxBodyBytes = maxBodyBytes
            self.maxErrorSnippetBytes = maxErrorSnippetBytes
            self.usesSystemProxy = usesSystemProxy
            self.allowEmptyRemoteAddressMetricsForTesting = allowEmptyRemoteAddressMetricsForTesting
            self.state = OSAllocatedUnfairLock(initialState: State(activeMaxBytes: maxBodyBytes))
            super.init()
        }

        nonisolated func perform(request: URLRequest, session: URLSession) async throws -> HopResult {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let taskToResume: URLSessionDataTask? = state.withLock { s in
                        if s.isCancelled || s.hasCompleted {
                            s.hasCompleted = true
                            return nil
                        }
                        s.continuation = continuation
                        let task = session.dataTask(with: request)
                        s.activeTask = task
                        return task
                    }
                    if let taskToResume {
                        taskToResume.resume()
                    } else {
                        continuation.resume(throwing: CancellationError())
                    }
                }
            } onCancel: {
                let (taskToCancel, contToResume): (URLSessionDataTask?, CheckedContinuation<HopResult, Error>?) = state.withLock { s in
                    s.isCancelled = true
                    let active = s.activeTask
                    if !s.hasCompleted, active == nil, let pending = s.continuation {
                        s.hasCompleted = true
                        s.continuation = nil
                        return (nil, pending)
                    }
                    return (active, nil)
                }
                taskToCancel?.cancel()
                contToResume?.resume(throwing: CancellationError())
            }
        }

        nonisolated func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
                completionHandler(.performDefaultHandling, nil)
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }

        nonisolated func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // Decline automatic redirects so the outer async loop validates every hop (`MNT-1`, `SEC-2`).
            state.withLock { s in
                s.httpResponse = response
                s.isRedirectResponse = true
            }
            completionHandler(nil)
        }

        nonisolated func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                state.withLock { $0.terminalError = .networkFailure("Received an unreadable non-HTTP response.") }
                completionHandler(.cancel)
                return
            }

            let status = http.statusCode

            // Handle 3xx redirects cleanly without downloading redirect body or setting a fatal terminalError (`SEC-B1`).
            if (300...399).contains(status) {
                state.withLock { s in
                    s.httpResponse = http
                    s.isRedirectResponse = true
                }
                completionHandler(.cancel)
                return
            }

            // For non-2xx statuses: cancel with 0 bytes except 403/503 (capped at 64 KiB for bot/paywall detection).
            if !(200...299).contains(status) {
                if status == 403 || status == 503 {
                    state.withLock { s in
                        s.httpResponse = http
                        s.activeMaxBytes = maxErrorSnippetBytes
                    }
                    completionHandler(.allow)
                } else {
                    state.withLock { s in
                        s.httpResponse = http
                        s.terminalError = URLSessionWebArticleFetcher.classifyHTTPFailure(
                            statusCode: status,
                            response: http,
                            snippetData: Data()
                        )
                    }
                    completionHandler(.cancel)
                }
                return
            }

            // Reject disallowed Content-Type before downloading body bytes.
            if let mime = URLSessionWebArticleFetcher.rawMIMEType(from: http),
               !URLSessionWebArticleFetcher.isAllowedMIME(mime) {
                state.withLock { s in
                    s.httpResponse = http
                    s.terminalError = .unsupportedContentType(mime)
                }
                completionHandler(.cancel)
                return
            }

            // Reject declared Content-Length > 4 MiB immediately (ignore unknown `-1`).
            if http.expectedContentLength > 0 && http.expectedContentLength > Int64(maxBodyBytes) {
                state.withLock { s in
                    s.httpResponse = http
                    s.terminalError = .responseTooLarge(maxBytes: maxBodyBytes)
                }
                completionHandler(.cancel)
                return
            }

            let reserveHint = http.expectedContentLength > 0
                ? min(Int(http.expectedContentLength), maxBodyBytes)
                : 0

            state.withLock { s in
                s.httpResponse = http
                s.activeMaxBytes = maxBodyBytes
                if reserveHint > 0 {
                    s.receivedData.reserveCapacity(reserveHint)
                }
            }
            completionHandler(.allow)
        }

        nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let shouldCancel: Bool = state.withLock { s in
                // Do not mutate state for queued chunks arriving after an early abort (`m-2`).
                if s.terminalError != nil || s.isCancelled {
                    return true
                }
                let limit = s.activeMaxBytes
                // For 403/503 error snippets, cap silently at 64 KiB without throwing responseTooLarge.
                if let status = s.httpResponse?.statusCode, (status == 403 || status == 503) {
                    let remaining = max(0, limit - s.receivedData.count)
                    if remaining > 0 {
                        s.receivedData.append(data.prefix(remaining))
                    }
                    return s.receivedData.count >= limit
                }
                if s.receivedData.count + data.count > limit {
                    s.terminalError = .responseTooLarge(maxBytes: maxBodyBytes)
                    return true
                }
                s.receivedData.append(data)
                // Early multi-chunk binary magic sniff across the first 512 bytes regardless of Content-Type (`SEC-5`, `m-2`).
                if !s.hasCompletedBinarySniff {
                    if let binaryMIME = URLSessionWebArticleFetcher.looksLikeBinaryPayload(s.receivedData) {
                        s.terminalError = .unsupportedContentType(binaryMIME)
                        return true
                    }
                    if s.receivedData.count >= 512 {
                        s.hasCompletedBinarySniff = true
                    }
                }
                return false
            }
            if shouldCancel {
                dataTask.cancel()
            }
        }

        nonisolated func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            didFinishCollecting metrics: URLSessionTaskMetrics
        ) {
            // Extract strictly Sendable immutable primitives BEFORE acquiring OSAllocatedUnfairLock (`MNT-3`).
            var collectedDirectAddresses: [String?] = []
            var sawNonProxyNetworkLoad = false
            var sawProxyNetworkLoad = false
            for tx in metrics.transactionMetrics {
                guard tx.resourceFetchType == .networkLoad else { continue }
                if tx.isProxyConnection {
                    sawProxyNetworkLoad = true
                } else {
                    sawNonProxyNetworkLoad = true
                    collectedDirectAddresses.append(tx.remoteAddress)
                }
            }
            guard sawNonProxyNetworkLoad || sawProxyNetworkLoad else { return }
            let immutableDirectAddresses = collectedDirectAddresses
            let immutableSawNonProxy = sawNonProxyNetworkLoad
            let immutableSawProxy = sawProxyNetworkLoad
            state.withLock { s in
                if immutableSawNonProxy {
                    s.observedAnyNonProxyNetworkLoad = true
                    s.observedDirectRemoteAddresses.append(contentsOf: immutableDirectAddresses)
                }
                if immutableSawProxy {
                    s.observedProxyNetworkLoad = true
                }
            }
        }

        nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let fallbackResponse = task.response as? HTTPURLResponse
            let snapshot: (
                cont: CheckedContinuation<HopResult, Error>,
                forcedError: URLImportError?,
                response: HTTPURLResponse?,
                data: Data,
                isRedirect: Bool,
                isCancelled: Bool,
                sawNonProxyLoad: Bool,
                sawProxyLoad: Bool,
                directAddresses: [String?]
            )? = state.withLock { s in
                guard !s.hasCompleted, let cont = s.continuation else { return nil }
                s.hasCompleted = true
                s.continuation = nil
                s.activeTask = nil
                return (
                    cont,
                    s.terminalError,
                    s.httpResponse ?? fallbackResponse,
                    s.receivedData,
                    s.isRedirectResponse,
                    s.isCancelled,
                    s.observedAnyNonProxyNetworkLoad,
                    s.observedProxyNetworkLoad,
                    s.observedDirectRemoteAddresses
                )
            }
            guard let snapshot else { return }

            // 1. Honor explicit user/task cancellation immediately.
            if snapshot.isCancelled {
                snapshot.cont.resume(throwing: CancellationError())
                return
            }

            // 2. Fail-closed TOCTOU DNS-rebinding & proxy verification MUST run BEFORE inspecting
            //    any HTTP status, redirect, 403/503 snippet, or error so rebound private IPs cannot
            //    leak internal status codes or act as a port/HTTP oracle (`SEC-B1`, `SEC-B2`).
            if !allowEmptyRemoteAddressMetricsForTesting {
                // 2a. Any observed direct remoteAddress MUST be a verified public IP — even on TCP/TLS errors.
                var verifiedDirectPublicIP = false
                for remoteOpt in snapshot.directAddresses {
                    if let remote = remoteOpt {
                        guard WebURLValidator.isPublicIPString(remote) else {
                            snapshot.cont.resume(throwing: URLImportError.privateOrBlockedHost)
                            return
                        }
                        verifiedDirectPublicIP = true
                    }
                }
                // 2b. Whenever any HTTP response, redirect, header-abort, or non-error completion occurred,
                //     require either a verified public direct IP or confirmed static-proxy routing.
                //     Pre-connect CFNetwork transport errors (`response == nil && forcedError == nil && error != nil`
                //     with `remoteAddress == nil`) fall through to `mapURLError` (`.timedOut` / `.offlineOrDNSFailure`).
                if snapshot.response != nil || snapshot.forcedError != nil || error == nil {
                    let verifiedViaStaticProxy = usesSystemProxy && snapshot.sawProxyLoad && !snapshot.sawNonProxyLoad
                    guard verifiedDirectPublicIP || verifiedViaStaticProxy else {
                        snapshot.cont.resume(throwing: URLImportError.privateOrBlockedHost)
                        return
                    }
                }
            }

            // 3. Return verified 3xx redirect responses cleanly to the outer single-hop loop (`SEC-B1`).
            if snapshot.isRedirect, let http = snapshot.response {
                snapshot.cont.resume(returning: HopResult(data: Data(), response: http))
                return
            }

            // 4. Preserve explicit terminal errors recorded before calling `dataTask.cancel()` (`FM-3`).
            if let forcedError = snapshot.forcedError {
                snapshot.cont.resume(throwing: forcedError)
                return
            }

            // 5. On 403/503 snippet truncation we deliberately cancelled after 64 KiB; return the captured response.
            if let http = snapshot.response, (http.statusCode == 403 || http.statusCode == 503) {
                let isNormalOrIntentionalCancel: Bool = {
                    guard let error else { return true }
                    let nsError = error as NSError
                    return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
                }()
                if isNormalOrIntentionalCancel {
                    snapshot.cont.resume(returning: HopResult(data: snapshot.data, response: http))
                    return
                }
            }

            if let error {
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                    snapshot.cont.resume(throwing: CancellationError())
                } else {
                    snapshot.cont.resume(throwing: Self.mapURLError(nsError))
                }
                return
            }

            guard let response = snapshot.response else {
                snapshot.cont.resume(throwing: URLImportError.networkFailure("Missing HTTP response."))
                return
            }

            snapshot.cont.resume(returning: HopResult(data: snapshot.data, response: response))
        }

        private nonisolated static func mapURLError(_ nsError: NSError) -> URLImportError {
            guard nsError.domain == NSURLErrorDomain else {
                return .networkFailure("Could not load this webpage. Please try again.")
            }
            switch nsError.code {
            case NSURLErrorNotConnectedToInternet,
                 NSURLErrorCannotFindHost,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorDNSLookupFailed,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorDataNotAllowed,
                 NSURLErrorInternationalRoamingOff:
                return .offlineOrDNSFailure
            case NSURLErrorTimedOut:
                return .timedOut
            case NSURLErrorSecureConnectionFailed,
                 NSURLErrorServerCertificateHasBadDate,
                 NSURLErrorServerCertificateUntrusted,
                 NSURLErrorServerCertificateHasUnknownRoot,
                 NSURLErrorServerCertificateNotYetValid,
                 NSURLErrorClientCertificateRejected,
                 NSURLErrorClientCertificateRequired,
                 NSURLErrorAppTransportSecurityRequiresSecureConnection:
                return .tlsError
            case NSURLErrorHTTPTooManyRedirects,
                 NSURLErrorRedirectToNonExistentLocation:
                return .tooManyRedirects
            default:
                return .networkFailure("Could not connect to this website. Check the link and try again.")
            }
        }
    }
}
