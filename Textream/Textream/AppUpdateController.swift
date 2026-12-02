//
//  AppUpdateController.swift
//  Dante for Creators
//
//  Creator-safe automatic background update coordinator powered by Sparkle 2
//  for direct Developer ID macOS builds. Compiled out completely in Mac App
//  Store builds (`APP_STORE`).
//

import AppKit
import DanteSynthesisKit
import Foundation
import Observation
import OSLog

#if !APP_STORE
import Sparkle
#endif

// MARK: - Activity Snapshot & Pure Policy (100% Unit-Testable)

/// Captures live studio state so automatic update checks, prompts, and
/// relaunches never disrupt an active teleprompter take, local speech model
/// download, or unsaved script session.
struct AppUpdateActivitySnapshot: Equatable, Sendable {
    var isTeleprompterShowing: Bool
    var isDirectorReading: Bool
    var isSpeechRecognizerActive: Bool
    var hasActiveModelDownload: Bool
    var hasUnsavedChanges: Bool
    var launchedExternally: Bool

    /// True whenever the teleprompter or speech tracking is actively running.
    var isPrompterBusy: Bool {
        isTeleprompterShowing
            || isDirectorReading
            || isSpeechRecognizerActive
    }

    /// True whenever live teleprompter audio/UI or heavy model downloads are active.
    var isStudioBusy: Bool {
        isPrompterBusy || hasActiveModelDownload
    }
}

enum AppUpdateCheckDecision: Equatable, Sendable {
    case allow
    case deferWithReason(String)
}

enum AppUpdatePolicy {
    static let expectedEd25519PublicKeyByteCount = 32

    /// Returns true only when `raw` is a non-empty, non-zero Base64-encoded
    /// 32-byte Ed25519 public key.
    static func isValidEd25519PublicKey(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let decoded = Data(base64Encoded: trimmed),
              decoded.count == expectedEd25519PublicKeyByteCount,
              decoded.contains(where: { $0 != 0 }) else {
            return false
        }
        return true
    }

    /// Requires HTTPS feed URLs with an explicit host so updates never fetch over plaintext HTTP.
    static func isAllowedFeedURL(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty else {
            return false
        }
        return true
    }

    private static let allowedReleaseNotesGitHubPrefixes = [
        "/PlaybookMediaLLC/dante-creator-studio/",
        "/PlaybookMediaLLC/textream/",
    ]

    /// Allows only HTTPS changelog / release-notes links on official Dante or repository hosts.
    static func isAllowedReleaseNotesURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        if host == "creators.usedante.app" {
            return true
        }
        if host == "github.com" {
            return allowedReleaseNotesGitHubPrefixes.contains(where: { url.path.hasPrefix($0) })
        }
        return false
    }

    /// Returns a validated HTTPS changelog URL, preferring a version-anchored link
    /// when an appcast provides the bare `/changelog` URL or an untrusted/missing link.
    static func sanitizedReleaseNotesURL(_ candidate: URL?, version: String) -> URL {
        guard let candidate, isAllowedReleaseNotesURL(candidate) else {
            return DanteAppLinks.changelogURL(forVersion: version)
        }
        if candidate.host?.lowercased() == "creators.usedante.app",
           candidate.path == "/changelog" || candidate.path == "/changelog/",
           (candidate.fragment ?? "").isEmpty {
            return DanteAppLinks.changelogURL(forVersion: version)
        }
        return candidate
    }

    static func canStartAutomaticUpdater(
        isAppStoreBuild: Bool,
        isRunningTests: Bool,
        isBenchmark: Bool,
        launchedExternally: Bool,
        hasValidPublicKey: Bool,
        hasValidFeedURL: Bool
    ) -> Bool {
        guard !isAppStoreBuild,
              !isRunningTests,
              !isBenchmark,
              !launchedExternally,
              hasValidPublicKey,
              hasValidFeedURL else {
            return false
        }
        return true
    }

    /// Background checks are deferred whenever the studio is busy or launched externally via `dante://`.
    /// Manual user-initiated checks are deferred only while the teleprompter is live.
    static func shouldAllowUpdateCheck(
        isUserInitiated: Bool,
        activity: AppUpdateActivitySnapshot
    ) -> AppUpdateCheckDecision {
        if isUserInitiated {
            if activity.isPrompterBusy {
                return .deferWithReason("Stop the active teleprompter session before checking for updates.")
            }
            return .allow
        }

        if activity.launchedExternally {
            return .deferWithReason("Background update checks are paused during external dante:// sessions.")
        }
        if activity.isStudioBusy {
            return .deferWithReason("Background update checks are paused while a studio session or model download is active.")
        }
        return .allow
    }

    /// Never force-relaunch while filming, downloading a model, or holding unsaved script edits.
    static func shouldPostponeRelaunch(activity: AppUpdateActivitySnapshot) -> Bool {
        activity.isStudioBusy || activity.hasUnsavedChanges
    }

    /// Never steal focus with a scheduled update modal during a live session or external deep-link run.
    static func shouldPresentScheduledPrompt(activity: AppUpdateActivitySnapshot) -> Bool {
        !activity.isStudioBusy && !activity.launchedExternally
    }

    /// Returns a clear user-facing explanation when an immediate restart cannot proceed yet.
    static func busyInstallMessage(for activity: AppUpdateActivitySnapshot) -> String? {
        if activity.isPrompterBusy {
            return "Stop the active teleprompter session before restarting to install the update."
        }
        if activity.hasActiveModelDownload {
            return "Wait for the active speech model download to finish before restarting to install the update."
        }
        return nil
    }
}

// MARK: - Release Notes & Changelog Models (100% Pure & Unit-Testable)

struct AppUpdateChangelogSection: Equatable, Sendable, Identifiable {
    let title: String?
    let items: [String]

    var id: String {
        "\(title ?? "Changes"):\(items.joined(separator: "|"))"
    }
}

struct AppUpdateReleaseNotes: Equatable, Sendable {
    let version: String
    let buildNumber: String?
    let publishedAt: Date?
    let sections: [AppUpdateChangelogSection]
    let releaseNotesURL: URL

    var totalChangeCount: Int {
        sections.reduce(0) { $0 + $1.items.count }
    }

    var isEmpty: Bool {
        totalChangeCount == 0
    }
}

/// Pure, strictly linear-time parser turning Sparkle appcast `<description>` HTML or
/// plain Markdown release notes into sanitized, categorized changelog bullets.
enum AppUpdateReleaseNotesParser {
    static let maxInputBytes = 65_536
    static let maxItems = 40
    static let maxItemCharacterCount = 280

    static func parse(
        rawDescription: String?,
        version: String,
        buildNumber: String? = nil,
        publishedAt: Date? = nil,
        releaseNotesURL: URL? = nil
    ) -> AppUpdateReleaseNotes {
        let safeURL = AppUpdatePolicy.sanitizedReleaseNotesURL(releaseNotesURL, version: version)
        guard let rawDescription, !rawDescription.isEmpty else {
            return AppUpdateReleaseNotes(
                version: version,
                buildNumber: buildNumber,
                publishedAt: publishedAt,
                sections: [],
                releaseNotesURL: safeURL
            )
        }

        let bounded = rawDescription.utf8.count > maxInputBytes
            ? String(rawDescription.prefix(maxInputBytes))
            : rawDescription
        let scrubbed = stripBlockedTagBlocks(from: bounded)
        let sections: [AppUpdateChangelogSection]
        if looksLikeHTML(scrubbed) {
            sections = parseHTMLSections(scrubbed, version: version)
        } else {
            sections = parseMarkdownSections(scrubbed, version: version)
        }

        return AppUpdateReleaseNotes(
            version: version,
            buildNumber: buildNumber,
            publishedAt: publishedAt,
            sections: sections,
            releaseNotesURL: safeURL
        )
    }

    private static func looksLikeHTML(_ text: String) -> Bool {
        let lower = text.lowercased()
        let markers = ["<li", "<ul", "<ol", "<h2", "<h3", "<h4", "<p>", "<p ", "<br", "<div"]
        return markers.contains(where: { lower.contains($0) })
    }

    /// Removes `<script>...</script>` and `<style>...</style>` blocks in O(N) time.
    private static func stripBlockedTagBlocks(from input: String) -> String {
        var result = input
        for tag in ["script", "style"] {
            result = removeTagBlock(named: tag, from: result)
        }
        return result
    }

    private static func removeTagBlock(named tag: String, from input: String) -> String {
        let openNeedle = "<\(tag)"
        let closeNeedle = "</\(tag)"
        var out = ""
        var cursor = input.startIndex

        while cursor < input.endIndex {
            guard let openRange = input.range(of: openNeedle, options: .caseInsensitive, range: cursor..<input.endIndex) else {
                out.append(contentsOf: input[cursor...])
                break
            }
            // Verify word boundary after `<script` / `<style` (must be whitespace, `>`, or `/`)
            let afterTag = openRange.upperBound
            if afterTag < input.endIndex {
                let nextChar = input[afterTag]
                if nextChar != ">" && nextChar != "/" && !nextChar.isWhitespace {
                    out.append(contentsOf: input[cursor..<afterTag])
                    cursor = afterTag
                    continue
                }
            }
            out.append(contentsOf: input[cursor..<openRange.lowerBound])
            if let closeRange = input.range(of: closeNeedle, options: .caseInsensitive, range: afterTag..<input.endIndex),
               let closeEnd = input[closeRange.upperBound...].firstIndex(of: ">") {
                cursor = input.index(after: closeEnd)
            } else {
                break
            }
        }
        return out
    }

    private static func parseHTMLSections(_ html: String, version: String) -> [AppUpdateChangelogSection] {
        var sections: [(title: String?, items: [String])] = []
        var currentTitle: String? = nil
        var seenItems: Set<String> = []
        var totalItems = 0

        func appendItem(_ rawText: String) {
            guard totalItems < maxItems else { return }
            let cleaned = sanitizeBulletText(decodeHTMLEntities(stripAllTags(rawText)))
            guard !cleaned.isEmpty, !seenItems.contains(cleaned) else { return }
            seenItems.insert(cleaned)
            totalItems += 1
            if let lastIndex = sections.indices.last, sections[lastIndex].title == currentTitle {
                sections[lastIndex].items.append(cleaned)
            } else {
                sections.append((title: currentTitle, items: [cleaned]))
            }
        }

        var cursor = html.startIndex
        var foundListItem = false

        while cursor < html.endIndex && totalItems < maxItems {
            guard let lt = html[cursor...].firstIndex(of: "<") else { break }
            guard let gt = html[lt...].firstIndex(of: ">") else { break }

            let rawTag = html[html.index(after: lt)..<gt]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let tagName = rawTag.split(whereSeparator: { $0.isWhitespace || $0 == "/" }).first.map(String.init) ?? ""
            let contentStart = html.index(after: gt)

            if tagName == "h2" || tagName == "h3" || tagName == "h4" {
                let closeMarker = "</\(tagName)>"
                if let closeRange = html.range(of: closeMarker, options: .caseInsensitive, range: contentStart..<html.endIndex) {
                    let heading = sanitizeHeadingText(decodeHTMLEntities(stripAllTags(String(html[contentStart..<closeRange.lowerBound]))))
                    if !heading.isEmpty && !isRedundantReleaseTitle(heading, version: version) {
                        currentTitle = heading
                    }
                    cursor = closeRange.upperBound
                    continue
                }
            } else if tagName == "li" {
                if let closeRange = html.range(of: "</li>", options: .caseInsensitive, range: contentStart..<html.endIndex) {
                    foundListItem = true
                    appendItem(String(html[contentStart..<closeRange.lowerBound]))
                    cursor = closeRange.upperBound
                    continue
                }
            }

            cursor = contentStart
        }

        if !foundListItem {
            // Fallback for paragraph-based HTML descriptions without `<li>` elements.
            var pCursor = html.startIndex
            while pCursor < html.endIndex && totalItems < maxItems {
                guard let open = html.range(of: "<p", options: .caseInsensitive, range: pCursor..<html.endIndex),
                      let gt = html[open.upperBound...].firstIndex(of: ">") else {
                    break
                }
                let afterTag = open.upperBound
                if afterTag < html.endIndex {
                    let nextChar = html[afterTag]
                    if nextChar != ">" && nextChar != "/" && !nextChar.isWhitespace {
                        pCursor = afterTag
                        continue
                    }
                }
                let contentStart = html.index(after: gt)
                if let close = html.range(of: "</p>", options: .caseInsensitive, range: contentStart..<html.endIndex) {
                    appendItem(String(html[contentStart..<close.lowerBound]))
                    pCursor = close.upperBound
                } else {
                    appendItem(String(html[contentStart...]))
                    break
                }
            }
        }

        return sections
            .filter { !$0.items.isEmpty }
            .map { AppUpdateChangelogSection(title: $0.title, items: $0.items) }
    }

    private static func parseMarkdownSections(_ markdown: String, version: String) -> [AppUpdateChangelogSection] {
        var sections: [(title: String?, items: [String])] = []
        var currentTitle: String? = nil
        var seenItems: Set<String> = []
        var totalItems = 0

        for rawLine in markdown.split(whereSeparator: \.isNewline) {
            guard totalItems < maxItems else { break }
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            if trimmed.hasPrefix("#") {
                let heading = sanitizeHeadingText(String(trimmed.drop(while: { $0 == "#" || $0 == " " })))
                if !heading.isEmpty && !isRedundantReleaseTitle(heading, version: version) {
                    currentTitle = heading
                }
                continue
            }

            var candidate = trimmed
            if let first = candidate.first, first == "-" || first == "*" || first == "•" {
                candidate = String(candidate.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let cleaned = sanitizeBulletText(cleanMarkdownFormatting(candidate))
            guard !cleaned.isEmpty, !seenItems.contains(cleaned) else { continue }
            seenItems.insert(cleaned)
            totalItems += 1

            if let lastIndex = sections.indices.last, sections[lastIndex].title == currentTitle {
                sections[lastIndex].items.append(cleaned)
            } else {
                sections.append((title: currentTitle, items: [cleaned]))
            }
        }

        return sections
            .filter { !$0.items.isEmpty }
            .map { AppUpdateChangelogSection(title: $0.title, items: $0.items) }
    }

    private static func stripAllTags(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        var insideTag = false
        for ch in input {
            if ch == "<" {
                insideTag = true
                out.append(" ")
            } else if ch == ">" {
                insideTag = false
            } else if !insideTag {
                out.append(ch)
            }
        }
        return out
    }

    private static func decodeHTMLEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        var out = ""
        out.reserveCapacity(input.count)
        var i = input.startIndex
        while i < input.endIndex {
            if input[i] == "&",
               let semi = input[i...].firstIndex(of: ";"),
               input.distance(from: i, to: semi) <= 10 {
                let entity = String(input[input.index(after: i)..<semi])
                if let decoded = decodeSingleEntity(entity) {
                    out.append(decoded)
                    i = input.index(after: semi)
                    continue
                }
            }
            out.append(input[i])
            i = input.index(after: i)
        }
        return out
    }

    private static func decodeSingleEntity(_ entity: String) -> String? {
        switch entity {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return " "
        case "ndash": return "–"
        case "mdash": return "—"
        case "hellip": return "…"
        case "lsquo": return "‘"
        case "rsquo": return "’"
        case "ldquo": return "“"
        case "rdquo": return "”"
        default:
            if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                if let value = UInt32(entity.dropFirst(2), radix: 16),
                   let scalar = UnicodeScalar(value),
                   value >= 0x20 {
                    return String(scalar)
                }
            } else if entity.hasPrefix("#") {
                if let value = UInt32(entity.dropFirst(1), radix: 10),
                   let scalar = UnicodeScalar(value),
                   value >= 0x20 {
                    return String(scalar)
                }
            }
            return nil
        }
    }

    /// Strips inline markdown links `[label](url)`, trailing commit/issue ref links `([abc1234](...))`,
    /// and bold markers (`**scope:**`) in guaranteed O(N) time without complex regexes.
    private static func cleanMarkdownFormatting(_ input: String) -> String {
        var result = ""
        result.reserveCapacity(input.count)
        var i = input.startIndex

        while i < input.endIndex {
            // Drop trailing parenthesized markdown link like `([abc1234](https://...))` or `([#41](https://...))`
            if input[i] == "(",
               let next = input.index(i, offsetBy: 1, limitedBy: input.endIndex),
               next < input.endIndex,
               input[next] == "[",
               let closeBracket = input[next...].firstIndex(of: "]") {
                let afterBracket = input.index(after: closeBracket)
                if afterBracket < input.endIndex, input[afterBracket] == "(",
                   let closeURL = input[afterBracket...].firstIndex(of: ")") {
                    let afterURL = input.index(after: closeURL)
                    if afterURL < input.endIndex, input[afterURL] == ")" {
                        i = input.index(after: afterURL)
                        continue
                    }
                }
            }

            // Unwrap standard markdown link `[label](url)` -> `label`
            if input[i] == "[",
               let closeBracket = input[i...].firstIndex(of: "]") {
                let afterBracket = input.index(after: closeBracket)
                if afterBracket < input.endIndex, input[afterBracket] == "(",
                   let closeParen = input[afterBracket...].firstIndex(of: ")") {
                    let label = input[input.index(after: i)..<closeBracket]
                    result.append(contentsOf: label)
                    i = input.index(after: closeParen)
                    continue
                }
            }

            // Strip `**` bold wrappers cleanly
            if input[i] == "*" {
                let next = input.index(after: i)
                if next < input.endIndex, input[next] == "*" {
                    i = input.index(after: next)
                    continue
                }
            }

            result.append(input[i])
            i = input.index(after: i)
        }

        // Drop trailing `, closes #123` clause if present
        if let closesRange = result.range(of: ", closes #", options: [.caseInsensitive, .backwards]) {
            result = String(result[..<closesRange.lowerBound])
        } else if let closesRange = result.range(of: " closes #", options: [.caseInsensitive, .backwards]) {
            result = String(result[..<closesRange.lowerBound])
        }
        return result
    }

    private static func isRedundantReleaseTitle(_ heading: String, version: String) -> Bool {
        let lower = heading.lowercased()
        let vLower = version.lowercased()
        if lower.contains("dante for creators") { return true }
        if lower == vLower || lower == "v\(vLower)" || lower == "version \(vLower)" { return true }
        if lower.hasPrefix("\(vLower) (") || lower.hasPrefix("v\(vLower) (") || lower.hasPrefix("[\(vLower)]") {
            return true
        }
        return false
    }

    private static func sanitizeHeadingText(_ raw: String) -> String {
        let cleaned = collapseWhitespaceAndStripBidi(cleanMarkdownFormatting(raw))
        return String(cleaned.prefix(64))
    }

    private static func sanitizeBulletText(_ raw: String) -> String {
        let cleaned = collapseWhitespaceAndStripBidi(raw)
        guard !cleaned.isEmpty else { return "" }
        if cleaned.count > maxItemCharacterCount {
            return String(cleaned.prefix(maxItemCharacterCount - 1)).trimmingCharacters(in: .whitespaces) + "…"
        }
        return cleaned
    }

    private static func collapseWhitespaceAndStripBidi(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        var lastWasSpace = true
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            // Strip Bidi override/isolate characters & C0/C1 control characters
            if (v >= 0x202A && v <= 0x202E)
                || (v >= 0x2066 && v <= 0x2069)
                || v == 0x200E || v == 0x200F || v == 0x061C
                || (v < 0x20 && v != 0x09 && v != 0x0A && v != 0x0D)
                || (v >= 0x7F && v <= 0x9F) {
                continue
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !lastWasSpace {
                    out.append(" ")
                    lastWasSpace = true
                }
            } else {
                out.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Bottom-Right Floating Update Card Model

enum AppUpdateCardPhase: Equatable, Sendable {
    case readyToInstall(version: String)
    case updateAvailable(version: String)
    case downloading(version: String)

    var version: String {
        switch self {
        case .readyToInstall(let version),
             .updateAvailable(let version),
             .downloading(let version):
            return version
        }
    }

    var primaryButtonTitle: String {
        switch self {
        case .readyToInstall:
            return "Restart to Update"
        case .updateAvailable(let version):
            return "Update to v\(version)"
        case .downloading(let version):
            return "Downloading v\(version)…"
        }
    }

    var showsTrailingArrow: Bool {
        switch self {
        case .readyToInstall, .updateAvailable:
            return true
        case .downloading:
            return false
        }
    }

    var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }

    var dropdownTitle: String {
        "What's New in v\(version)"
    }

    var statusBadgeLabel: String {
        switch self {
        case .readyToInstall:
            return "Verified"
        case .updateAvailable:
            return "Available"
        case .downloading:
            return "Downloading"
        }
    }

    var dismissActionTitle: String {
        switch self {
        case .readyToInstall:
            return "Install on Quit"
        case .updateAvailable, .downloading:
            return "Dismiss"
        }
    }

    var emptyNotesSummary: String {
        switch self {
        case .readyToInstall(let version):
            return "Dante for Creators v\(version) is downloaded, verified, and ready to install on restart or quit."
        case .updateAvailable(let version):
            return "Dante for Creators v\(version) is available to download and install."
        case .downloading(let version):
            return "Downloading and verifying Dante for Creators v\(version) in the background."
        }
    }
}

struct AppUpdateCardModel: Equatable, Sendable {
    let phase: AppUpdateCardPhase
    let currentVersion: String?
    let releaseNotes: AppUpdateReleaseNotes
    let deferralNotice: String?

    var version: String { phase.version }

    var isPrimaryActionDisabled: Bool {
        phase.isDownloading
    }

    static func make(
        status: AppUpdateStatus,
        stagedUpdateVersion: String?,
        availableUpdateVersion: String?,
        releaseNotes: AppUpdateReleaseNotes?,
        deferralNotice: String?,
        isBannerDismissed: Bool,
        dismissedCardVersion: String?,
        currentVersion: String?,
        isPrompterActive: Bool
    ) -> AppUpdateCardModel? {
        guard !isPrompterActive else { return nil }

        let phase: AppUpdateCardPhase
        if let staged = stagedUpdateVersion, !staged.isEmpty {
            phase = .readyToInstall(version: staged)
        } else if case .downloading(let version) = status, !version.isEmpty {
            phase = .downloading(version: version)
        } else if let available = availableUpdateVersion, !available.isEmpty {
            phase = .updateAvailable(version: available)
        } else if case .updateAvailable(let version) = status, !version.isEmpty {
            phase = .updateAvailable(version: version)
        } else {
            return nil
        }

        if isBannerDismissed && (dismissedCardVersion == nil || dismissedCardVersion == phase.version) {
            return nil
        }

        let resolvedNotes: AppUpdateReleaseNotes
        if let releaseNotes, releaseNotes.version == phase.version {
            resolvedNotes = releaseNotes
        } else {
            resolvedNotes = AppUpdateReleaseNotes(
                version: phase.version,
                buildNumber: nil,
                publishedAt: nil,
                sections: [],
                releaseNotesURL: DanteAppLinks.changelogURL(forVersion: phase.version)
            )
        }

        return AppUpdateCardModel(
            phase: phase,
            currentVersion: currentVersion,
            releaseNotes: resolvedNotes,
            deferralNotice: deferralNotice
        )
    }
}

// MARK: - Observable Update Status

enum AppUpdateStatus: Equatable, Sendable {
    case idle
    case unconfigured
    case checking
    case updateAvailable(version: String)
    case downloading(version: String)
    case readyToInstall(version: String)
    case upToDate(checkedAt: Date)
    case error(String)

    var badgeLabel: String {
        switch self {
        case .idle:
            return "Ready"
        case .unconfigured:
            return "Not configured"
        case .checking:
            return "Checking…"
        case .updateAvailable(let version):
            return "v\(version) available"
        case .downloading(let version):
            return "Downloading v\(version)…"
        case .readyToInstall(let version):
            return "v\(version) ready"
        case .upToDate:
            return "Up to date"
        case .error:
            return "Check failed"
        }
    }
}

// MARK: - Update Controller

@Observable
@MainActor
final class AppUpdateController: NSObject {
    static let shared = AppUpdateController()

    #if APP_STORE
    static let isSupportedByBuild = false
    #else
    static let isSupportedByBuild = true
    #endif

    private static let deferralErrorDomain = "com.playbookinteractivemediallc.app.update-deferral"
    private static let deferralErrorCode = 1001

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? DanteAppLinks.bundleIdentifier,
        category: "AppUpdates"
    )

    private(set) var status: AppUpdateStatus = .idle
    private(set) var canCheckForUpdates: Bool = false
    private(set) var lastUpdateCheckDate: Date?
    private(set) var isReadyToInstallBannerDismissed: Bool = false
    private(set) var dismissedCardVersion: String?

    /// Retained independently of `status` so transient busy notices never erase a
    /// downloaded, EdDSA-verified update or strand Sparkle's install handler.
    private(set) var stagedUpdateVersion: String?
    /// Tracks a gentle reminder surfaced when a scheduled prompt was deferred.
    private(set) var availableUpdateVersion: String?
    /// Parsed release notes & validated changelog link for the active update.
    private(set) var releaseNotes: AppUpdateReleaseNotes?
    /// Transient, non-destructive notice shown if a restart/check was deferred while busy.
    private(set) var deferralNotice: String?

    var automaticallyChecksForUpdates: Bool = true {
        didSet {
            #if !APP_STORE
            guard !isSyncingFromUpdater else { return }
            pendingAutoCheckOverride = automaticallyChecksForUpdates
            if let updater = standardController?.updater {
                if updater.automaticallyChecksForUpdates != automaticallyChecksForUpdates {
                    updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
                }
                pendingAutoCheckOverride = nil
            }
            if !automaticallyChecksForUpdates && automaticallyDownloadsUpdates {
                automaticallyDownloadsUpdates = false
            }
            #endif
        }
    }

    var automaticallyDownloadsUpdates: Bool = true {
        didSet {
            #if !APP_STORE
            guard !isSyncingFromUpdater else { return }
            pendingAutoDownloadOverride = automaticallyDownloadsUpdates
            if let updater = standardController?.updater {
                if updater.automaticallyDownloadsUpdates != automaticallyDownloadsUpdates {
                    updater.automaticallyDownloadsUpdates = automaticallyDownloadsUpdates
                }
                pendingAutoDownloadOverride = nil
            }
            #endif
        }
    }

    var readyToInstallVersion: String? {
        stagedUpdateVersion
    }

    var activeCardVersion: String? {
        if let staged = stagedUpdateVersion, !staged.isEmpty { return staged }
        if case .downloading(let version) = status, !version.isEmpty { return version }
        if let available = availableUpdateVersion, !available.isEmpty { return available }
        if case .updateAvailable(let version) = status, !version.isEmpty { return version }
        return nil
    }

    func cardModel(
        currentVersion: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
        isPrompterActive: Bool = false
    ) -> AppUpdateCardModel? {
        AppUpdateCardModel.make(
            status: status,
            stagedUpdateVersion: stagedUpdateVersion,
            availableUpdateVersion: availableUpdateVersion,
            releaseNotes: releaseNotes,
            deferralNotice: deferralNotice,
            isBannerDismissed: isReadyToInstallBannerDismissed,
            dismissedCardVersion: dismissedCardVersion,
            currentVersion: currentVersion,
            isPrompterActive: isPrompterActive
        )
    }

    /// True whenever the user can manually trigger an update check (including
    /// lazily starting Sparkle before the 2s deferred startup or after reopening
    /// from an external `dante://` launch).
    var canTriggerManualCheck: Bool {
        #if APP_STORE
        return false
        #else
        guard isConfiguredForSignedUpdates else { return false }
        return hasStartedUpdater ? canCheckForUpdates : true
        #endif
    }

    var isConfiguredForSignedUpdates: Bool {
        #if APP_STORE
        return false
        #else
        let info = Bundle.main.infoDictionary
        let key = info?["SUPublicEDKey"] as? String
        let feed = info?["SUFeedURL"] as? String
        return AppUpdatePolicy.isValidEd25519PublicKey(key)
            && AppUpdatePolicy.isAllowedFeedURL(feed)
        #endif
    }

    #if !APP_STORE
    @ObservationIgnored private var standardController: SPUStandardUpdaterController?
    @ObservationIgnored private var canCheckObservation: NSKeyValueObservation?
    @ObservationIgnored private var deferredInstallHandler: (() -> Void)?
    @ObservationIgnored private var hasScheduledStartup = false
    @ObservationIgnored private var hasStartedUpdater = false
    @ObservationIgnored private var isSyncingFromUpdater = false
    @ObservationIgnored private var pendingAutoCheckOverride: Bool?
    @ObservationIgnored private var pendingAutoDownloadOverride: Bool?
    #endif

    private override init() {
        super.init()
        #if APP_STORE
        status = .unconfigured
        canCheckForUpdates = false
        #else
        if !isConfiguredForSignedUpdates {
            status = .unconfigured
        }
        #endif
    }

    // MARK: - Lifecycle

    /// Schedules asynchronous Sparkle initialization well after first frame so
    /// desktop launch latency benchmarks remain unaffected. Safe to call again
    /// when reopening from an external `dante://` accessory launch.
    func scheduleStartupIfEligible() {
        #if !APP_STORE
        guard !hasScheduledStartup && !hasStartedUpdater else { return }

        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        #if BENCHMARK
        let isBenchmark = true
        #else
        let isBenchmark = false
        #endif

        // Local Debug builds run under App Sandbox without Sparkle XPC exceptions.
        #if DEBUG
        if ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil {
            return
        }
        #endif

        let info = Bundle.main.infoDictionary
        let eligible = AppUpdatePolicy.canStartAutomaticUpdater(
            isAppStoreBuild: false,
            isRunningTests: isRunningTests,
            isBenchmark: isBenchmark,
            launchedExternally: TextreamService.shared.launchedExternally,
            hasValidPublicKey: AppUpdatePolicy.isValidEd25519PublicKey(info?["SUPublicEDKey"] as? String),
            hasValidFeedURL: AppUpdatePolicy.isAllowedFeedURL(info?["SUFeedURL"] as? String)
        )

        guard eligible else {
            if !isRunningTests && !isBenchmark && !TextreamService.shared.launchedExternally && !isConfiguredForSignedUpdates {
                status = .unconfigured
                Self.logger.info("Sparkle auto-updater inactive: SUPublicEDKey or SUFeedURL is not configured in this build.")
            }
            return
        }

        hasScheduledStartup = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.startUpdaterIfNeeded()
        }
        #endif
    }

    func checkForUpdates() {
        #if !APP_STORE
        guard isConfiguredForSignedUpdates else {
            status = .unconfigured
            return
        }

        if stagedUpdateVersion != nil || deferredInstallHandler != nil {
            installStagedUpdateNow()
            return
        }

        let decision = AppUpdatePolicy.shouldAllowUpdateCheck(
            isUserInitiated: true,
            activity: currentActivitySnapshot()
        )
        if case .deferWithReason(let reason) = decision {
            deferralNotice = reason
            return
        }

        deferralNotice = nil
        startUpdaterIfNeeded()

        guard let controller = standardController, controller.updater.canCheckForUpdates else {
            return
        }

        status = .checking
        isReadyToInstallBannerDismissed = false
        dismissedCardVersion = nil
        controller.checkForUpdates(nil)
        #endif
    }

    /// Triggers installation and relaunch for an already-downloaded, EdDSA-verified update.
    func installStagedUpdateNow() {
        #if !APP_STORE
        let snapshot = currentActivitySnapshot()
        if let busyMessage = AppUpdatePolicy.busyInstallMessage(for: snapshot) {
            // Preserve stagedUpdateVersion and deferredInstallHandler so the user
            // can still trigger the restart as soon as the session/download finishes.
            deferralNotice = busyMessage
            return
        }

        deferralNotice = nil

        if snapshot.hasUnsavedChanges {
            guard TextreamService.shared.confirmSaveOrDiscardBeforeRestart() else {
                return
            }
        }

        if let handler = deferredInstallHandler {
            handler()
        } else if let controller = standardController, controller.updater.canCheckForUpdates {
            controller.checkForUpdates(nil)
        }
        #endif
    }

    func dismissReadyBanner() {
        isReadyToInstallBannerDismissed = true
        dismissedCardVersion = activeCardVersion
    }

    /// Restores automatic update toggles back to their recommended defaults.
    func resetPreferencesToDefaults() {
        #if !APP_STORE
        automaticallyChecksForUpdates = true
        automaticallyDownloadsUpdates = true
        #endif
    }

    // MARK: - Live Activity Helper

    func currentActivitySnapshot() -> AppUpdateActivitySnapshot {
        let service = TextreamService.shared
        let recognizer = service.overlayController.speechRecognizer
        return AppUpdateActivitySnapshot(
            isTeleprompterShowing: service.overlayController.isShowing,
            isDirectorReading: service.directorIsReading,
            isSpeechRecognizerActive: recognizer.isListening || recognizer.isStarting,
            hasActiveModelDownload: ModelDownloadManager.shared.hasActiveDownload
                || SynthesisModelManager.shared.hasActiveDownload,
            hasUnsavedChanges: service.hasUnsavedChanges,
            launchedExternally: service.launchedExternally
        )
    }

    fileprivate func storeParsedReleaseNotes(_ parsed: AppUpdateReleaseNotes) {
        if let existing = releaseNotes,
           existing.version == parsed.version,
           !existing.isEmpty,
           parsed.isEmpty {
            return
        }
        releaseNotes = parsed
    }

    fileprivate func resetDismissalIfVersionChanged(to version: String) {
        if dismissedCardVersion != version {
            isReadyToInstallBannerDismissed = false
            dismissedCardVersion = nil
        }
    }

    // MARK: - Sparkle Wiring

    #if !APP_STORE
    private func startUpdaterIfNeeded() {
        guard !hasStartedUpdater else { return }
        hasStartedUpdater = true

        let controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: self,
            userDriverDelegate: self
        )
        standardController = controller

        let updater = controller.updater
        // Enforce zero-telemetry invariant regardless of stored defaults.
        updater.sendsSystemProfile = false

        // Apply any user toggle edits made before the deferred startup timer fired.
        if let pendingAutoCheck = pendingAutoCheckOverride {
            updater.automaticallyChecksForUpdates = pendingAutoCheck
            pendingAutoCheckOverride = nil
        }
        if let pendingAutoDownload = pendingAutoDownloadOverride {
            updater.automaticallyDownloadsUpdates = pendingAutoDownload
            pendingAutoDownloadOverride = nil
        }

        isSyncingFromUpdater = true
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
        lastUpdateCheckDate = updater.lastUpdateCheckDate
        isSyncingFromUpdater = false

        canCheckObservation = updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] _, change in
            guard let canCheck = change.newValue else { return }
            Task { @MainActor [weak self] in
                self?.canCheckForUpdates = canCheck
            }
        }

        controller.startUpdater()
        canCheckForUpdates = updater.canCheckForUpdates
        Self.logger.info("Sparkle auto-updater started (autoCheck=\(updater.automaticallyChecksForUpdates, privacy: .public), autoDownload=\(updater.automaticallyDownloadsUpdates, privacy: .public)).")
    }
    #endif
}

// MARK: - Sparkle Delegates (Direct Builds Only)

#if !APP_STORE
private extension AppUpdateReleaseNotesParser {
    static func parse(item: SUAppcastItem) -> AppUpdateReleaseNotes {
        parse(
            rawDescription: item.itemDescription,
            version: item.displayVersionString,
            buildNumber: item.versionString,
            publishedAt: item.date,
            releaseNotesURL: item.releaseNotesURL
        )
    }
}

extension AppUpdateController: SPUUpdaterDelegate {
    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        let isUserInitiated = (updateCheck == .updates)
        let decision = AppUpdatePolicy.shouldAllowUpdateCheck(
            isUserInitiated: isUserInitiated,
            activity: currentActivitySnapshot()
        )
        if case .deferWithReason(let reason) = decision {
            throw NSError(
                domain: Self.deferralErrorDomain,
                code: Self.deferralErrorCode,
                userInfo: [NSLocalizedDescriptionKey: reason]
            )
        }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        deferralNotice = nil
        storeParsedReleaseNotes(AppUpdateReleaseNotesParser.parse(item: item))
        resetDismissalIfVersionChanged(to: version)
        Self.logger.info("Found signed update v\(version, privacy: .public) (build \(item.versionString, privacy: .public)).")
        if updater.automaticallyDownloadsUpdates {
            status = .downloading(version: version)
        } else {
            availableUpdateVersion = version
            status = .updateAvailable(version: version)
        }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        let now = Date()
        lastUpdateCheckDate = updater.lastUpdateCheckDate ?? now
        availableUpdateVersion = nil
        if stagedUpdateVersion == nil {
            releaseNotes = nil
            status = .upToDate(checkedAt: now)
        }
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        deferralNotice = nil
        storeParsedReleaseNotes(AppUpdateReleaseNotesParser.parse(item: item))
        status = .downloading(version: item.displayVersionString)
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        storeParsedReleaseNotes(AppUpdateReleaseNotesParser.parse(item: item))
        Self.logger.info("Downloaded and verified update v\(item.displayVersionString, privacy: .public).")
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: any Error) {
        Self.logger.error("Failed to download update v\(item.displayVersionString, privacy: .public): \(error.localizedDescription, privacy: .public)")
        if stagedUpdateVersion == nil {
            status = .error(error.localizedDescription)
        }
    }

    func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        let version = item.displayVersionString
        deferredInstallHandler = immediateInstallHandler
        stagedUpdateVersion = version
        availableUpdateVersion = nil
        deferralNotice = nil
        storeParsedReleaseNotes(AppUpdateReleaseNotesParser.parse(item: item))
        status = .readyToInstall(version: version)
        isReadyToInstallBannerDismissed = false
        dismissedCardVersion = nil
        Self.logger.info("Verified update v\(version, privacy: .public) staged for silent install on quit or user relaunch.")
        return true
    }

    func updater(
        _ updater: SPUUpdater,
        shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        let snapshot = currentActivitySnapshot()
        guard AppUpdatePolicy.shouldPostponeRelaunch(activity: snapshot) else {
            return false
        }
        let version = item.displayVersionString
        deferredInstallHandler = installHandler
        stagedUpdateVersion = version
        availableUpdateVersion = nil
        storeParsedReleaseNotes(AppUpdateReleaseNotesParser.parse(item: item))
        status = .readyToInstall(version: version)
        isReadyToInstallBannerDismissed = false
        dismissedCardVersion = nil
        Self.logger.info("Postponed relaunch for v\(version, privacy: .public) until studio session finishes.")
        return true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        let nsError = error as NSError
        // Ignore intentional creator-safe deferrals so background skips never look like failures.
        if nsError.domain == Self.deferralErrorDomain && nsError.code == Self.deferralErrorCode {
            return
        }
        if nsError.domain == SUSparkleErrorDomain {
            let ignoredCodes: Set<Int> = [
                Int(SUError.noUpdateError.rawValue),
                Int(SUError.installationCanceledError.rawValue),
                Int(SUError.installationAuthorizeLaterError.rawValue),
            ]
            if ignoredCodes.contains(nsError.code) {
                return
            }
        }
        Self.logger.warning("Update cycle aborted: \(error.localizedDescription, privacy: .public)")
        if stagedUpdateVersion == nil {
            status = .error(error.localizedDescription)
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        lastUpdateCheckDate = updater.lastUpdateCheckDate ?? Date()
        if let nsError = error as NSError?,
           nsError.domain == Self.deferralErrorDomain && nsError.code == Self.deferralErrorCode {
            return
        }
        if error == nil, stagedUpdateVersion == nil {
            if case .checking = status {
                status = .upToDate(checkedAt: Date())
            }
        }
    }
}

extension AppUpdateController: SPUStandardUserDriverDelegate {
    nonisolated var supportsGentleScheduledUpdateReminders: Bool {
        true
    }

    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated {
            AppUpdatePolicy.shouldPresentScheduledPrompt(activity: currentActivitySnapshot())
        }
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        let version = update.displayVersionString
        let buildNumber = update.versionString
        let rawDescription = update.itemDescription
        let publishedAt = update.date
        let releaseNotesURL = update.releaseNotesURL
        guard !handleShowingUpdate else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let parsedNotes = AppUpdateReleaseNotesParser.parse(
                rawDescription: rawDescription,
                version: version,
                buildNumber: buildNumber,
                publishedAt: publishedAt,
                releaseNotesURL: releaseNotesURL
            )
            self.storeParsedReleaseNotes(parsedNotes)
            if self.stagedUpdateVersion == nil {
                self.availableUpdateVersion = version
                self.resetDismissalIfVersionChanged(to: version)
                self.status = .updateAvailable(version: version)
            }
        }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.availableUpdateVersion = nil
            if case .updateAvailable = self.status {
                self.status = .idle
                if self.stagedUpdateVersion == nil {
                    self.releaseNotes = nil
                }
            }
        }
    }
}
#endif
