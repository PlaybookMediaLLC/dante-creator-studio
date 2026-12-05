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

enum AppUpdateBackgroundTriggerDecision: Equatable, Sendable {
    case runNow
    case deferUntilIdle
    case skip
}

enum AppUpdatePolicy {
    static let expectedEd25519PublicKeyByteCount = 32
    /// Minimum interval between foreground reactivation background checks so app/window
    /// switching never spams the appcast while long-running sessions catch new releases promptly.
    static let foregroundRecheckCooldown: TimeInterval = 15 * 60
    /// Minimum floor between retries when a previously deferred background check recovers.
    static let deferredRetryCooldown: TimeInterval = 30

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
        "/PlaybookMediaLLC/dante-creator-studio/releases/",
        "/PlaybookMediaLLC/textream/releases/",
    ]

    /// Allows only HTTPS changelog / release-notes links on official Dante or repository release paths,
    /// rejecting path traversal (`..`, `.`), percent-encoded slashes/dots, backslashes, userinfo, and custom ports.
    static func isAllowedReleaseNotesURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              url.user == nil,
              url.password == nil,
              url.port == nil || url.port == 443,
              let host = url.host?.lowercased(),
              !host.isEmpty,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: true) else {
            return false
        }

        let rawEncodedPath = components.percentEncodedPath
        let loweredEncoded = rawEncodedPath.lowercased()
        if loweredEncoded.contains("%2e")
            || loweredEncoded.contains("%2f")
            || loweredEncoded.contains("%5c")
            || rawEncodedPath.contains("\\") {
            return false
        }
        let rawSegments = rawEncodedPath.split(separator: "/", omittingEmptySubsequences: true)
        if rawSegments.contains(where: { $0 == "." || $0 == ".." }) {
            return false
        }
        if url.pathComponents.contains(".") || url.pathComponents.contains("..") {
            return false
        }

        let normalizedPath = url.standardized.path
        if host == "creators.usedante.app" {
            return normalizedPath == "/changelog" || normalizedPath == "/changelog/"
        }
        if host == "github.com" {
            return allowedReleaseNotesGitHubPrefixes.contains(where: { normalizedPath.hasPrefix($0) })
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
           candidate.standardized.path == "/changelog" || candidate.standardized.path == "/changelog/",
           (candidate.fragment ?? "").isEmpty {
            return DanteAppLinks.changelogURL(forVersion: version)
        }
        return candidate
    }

    /// Pure status transition when Sparkle finishes a user driver update session
    /// (e.g., user clicks "Remind Me Later", "Skip This Version", or cancels download/install).
    static func statusAfterUserSessionFinished(
        currentStatus: AppUpdateStatus,
        stagedUpdateVersion: String?
    ) -> AppUpdateStatus {
        guard stagedUpdateVersion == nil else {
            return currentStatus
        }
        switch currentStatus {
        case .updateAvailable, .downloading, .checking:
            return .idle
        default:
            return currentStatus
        }
    }

    /// Pure status transition when Sparkle aborts with an ignored cancellation/authorization-later error.
    static func statusAfterIgnoredUserCancellation(
        currentStatus: AppUpdateStatus,
        stagedUpdateVersion: String?,
        availableUpdateVersion: String?
    ) -> AppUpdateStatus {
        guard stagedUpdateVersion == nil else {
            return currentStatus
        }
        switch currentStatus {
        case .downloading, .checking:
            if let available = availableUpdateVersion, !available.isEmpty {
                return .updateAvailable(version: available)
            }
            return .idle
        default:
            return currentStatus
        }
    }

    /// Pure status transition when a Sparkle update cycle finishes cleanly without staging an update.
    static func statusAfterCycleCompleted(
        currentStatus: AppUpdateStatus,
        stagedUpdateVersion: String?,
        availableUpdateVersion: String?,
        hadError: Bool,
        wasUserSessionDismissed: Bool,
        now: Date = Date()
    ) -> AppUpdateStatus {
        guard stagedUpdateVersion == nil else {
            return currentStatus
        }
        if hadError {
            if case .downloading = currentStatus {
                return availableUpdateVersion.map { .updateAvailable(version: $0) } ?? .idle
            }
            return currentStatus
        }
        if case .checking = currentStatus {
            return wasUserSessionDismissed ? .idle : .upToDate(checkedAt: now)
        }
        if case .downloading = currentStatus {
            return availableUpdateVersion.map { .updateAvailable(version: $0) } ?? .idle
        }
        return currentStatus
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

    /// Pure status transition when Sparkle aborts with a non-ignored hard error
    /// (e.g., offline network or download failure). Manual checks surface `.error`
    /// in Settings; silent background checks return to `.idle` so offline launches
    /// never display a spurious red badge while preserving staged updates.
    static func statusAfterHardError(
        stagedUpdateVersion: String?,
        isUserInitiated: Bool,
        errorDescription: String
    ) -> AppUpdateStatus {
        if let staged = stagedUpdateVersion, !staged.isEmpty {
            return .readyToInstall(version: staged)
        }
        return isUserInitiated ? .error(errorDescription) : .idle
    }

    /// Returns a non-future completed check timestamp so backward wall-clock skew
    /// or stale future `SULastCheckTime` defaults never poison UI metadata or cooldowns.
    static func sanitizedCompletedCheckDate(
        updaterDate: Date?,
        fallbackNow: Date = Date()
    ) -> Date {
        guard let updaterDate, updaterDate <= fallbackNow else {
            return fallbackNow
        }
        return updaterDate
    }

    /// Never force-relaunch while filming, downloading a model, or holding unsaved script edits.
    static func shouldPostponeRelaunch(activity: AppUpdateActivitySnapshot) -> Bool {
        activity.isStudioBusy || activity.hasUnsavedChanges
    }

    /// Scheduled background updates surface inside Dante's non-intrusive bottom-right
    /// floating update card (`AppUpdateFloatingCard`) rather than stealing focus with
    /// Sparkle's standalone alert window. Clicking the floating card (or "Check for Updates…")
    /// brings Sparkle's interactive update window into focus on demand.
    static func shouldPresentScheduledPrompt(activity: AppUpdateActivitySnapshot) -> Bool {
        false
    }

    /// Decides whether to run an immediate background check right after Sparkle starts
    /// on launch (Sparkle 2's documented `startUpdater()` -> `checkForUpdatesInBackground()`
    /// pattern), so newly released versions appear automatically without waiting up to a
    /// full scheduled interval after `SULastCheckTime`.
    static func launchBackgroundCheckDecision(
        automaticallyChecksForUpdates: Bool,
        canCheckForUpdates: Bool,
        sessionInProgress: Bool,
        hasKnownUpdate: Bool,
        activity: AppUpdateActivitySnapshot
    ) -> AppUpdateBackgroundTriggerDecision {
        guard automaticallyChecksForUpdates,
              canCheckForUpdates,
              !sessionInProgress,
              !hasKnownUpdate else {
            return .skip
        }
        switch shouldAllowUpdateCheck(isUserInitiated: false, activity: activity) {
        case .allow:
            return .runNow
        case .deferWithReason:
            return .deferUntilIdle
        }
    }

    /// Decides whether foreground reactivation, window reopen, or finishing a take should
    /// trigger a rate-limited background update check (or retry a previously deferred check).
    static func foregroundBackgroundCheckDecision(
        hasStartedUpdater: Bool,
        automaticallyChecksForUpdates: Bool,
        canCheckForUpdates: Bool,
        sessionInProgress: Bool,
        hasKnownUpdate: Bool,
        hasPendingDeferredCheck: Bool,
        lastCompletedCheckDate: Date?,
        lastAttemptDate: Date?,
        now: Date = Date(),
        cooldown: TimeInterval = foregroundRecheckCooldown,
        deferredRetryCooldown: TimeInterval = deferredRetryCooldown,
        activity: AppUpdateActivitySnapshot
    ) -> AppUpdateBackgroundTriggerDecision {
        guard hasStartedUpdater,
              automaticallyChecksForUpdates,
              canCheckForUpdates,
              !sessionInProgress,
              !hasKnownUpdate else {
            return .skip
        }

        if hasPendingDeferredCheck {
            if let lastAttemptDate, now.timeIntervalSince(lastAttemptDate) < deferredRetryCooldown {
                return .skip
            }
        } else if let mostRecentCheck = [lastCompletedCheckDate, lastAttemptDate].compactMap({ $0 }).max() {
            if now.timeIntervalSince(mostRecentCheck) < cooldown {
                return .skip
            }
        }

        switch shouldAllowUpdateCheck(isUserInitiated: false, activity: activity) {
        case .allow:
            return .runNow
        case .deferWithReason:
            return .deferUntilIdle
        }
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
    static let maxItemScalarCount = 512
    static let maxVersionLength = 32

    static func sanitizeVersionString(_ raw: String) -> String {
        let cleaned = collapseWhitespaceAndStripBidi(raw)
        return String(cleaned.prefix(maxVersionLength))
    }

    static func parse(
        rawDescription: String?,
        version: String,
        buildNumber: String? = nil,
        publishedAt: Date? = nil,
        releaseNotesURL: URL? = nil
    ) -> AppUpdateReleaseNotes {
        let safeVersion = sanitizeVersionString(version)
        let safeBuild = buildNumber.map { sanitizeVersionString($0) }
        let safeURL = AppUpdatePolicy.sanitizedReleaseNotesURL(releaseNotesURL, version: safeVersion)
        guard let rawDescription, !rawDescription.isEmpty else {
            return AppUpdateReleaseNotes(
                version: safeVersion,
                buildNumber: safeBuild,
                publishedAt: publishedAt,
                sections: [],
                releaseNotesURL: safeURL
            )
        }

        // Bound strictly by UTF-8 bytes so multi-byte / combining-mark payloads cannot bypass maxInputBytes.
        let bounded: String
        if rawDescription.utf8.count > maxInputBytes {
            bounded = String(decoding: rawDescription.utf8.prefix(maxInputBytes), as: UTF8.self)
        } else {
            bounded = rawDescription
        }

        let scrubbed = stripBlockedTagBlocks(from: stripHTMLComments(from: bounded))
        let sections: [AppUpdateChangelogSection]
        if looksLikeHTML(scrubbed) {
            sections = parseHTMLSections(scrubbed, version: safeVersion)
        } else {
            sections = parseMarkdownSections(scrubbed, version: safeVersion)
        }

        return AppUpdateReleaseNotes(
            version: safeVersion,
            buildNumber: safeBuild,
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

    /// Removes `<!-- ... -->` HTML comments in strictly O(N) time; discards unclosed comment tails safely.
    private static func stripHTMLComments(from input: String) -> String {
        guard input.contains("<!--") else { return input }
        var out = ""
        out.reserveCapacity(input.count)
        var cursor = input.startIndex
        while cursor < input.endIndex {
            guard let open = input.range(of: "<!--", range: cursor..<input.endIndex) else {
                out.append(contentsOf: input[cursor...])
                break
            }
            out.append(contentsOf: input[cursor..<open.lowerBound])
            if let close = input.range(of: "-->", range: open.upperBound..<input.endIndex) {
                cursor = close.upperBound
            } else {
                break
            }
        }
        return out
    }

    /// Removes `<script>...</script>` and `<style>...</style>` blocks in O(N) time,
    /// iterating to a bounded fixed point so nested reconstructions (`<scr<script></script>ipt>`) cannot survive.
    private static func stripBlockedTagBlocks(from input: String) -> String {
        var current = input
        for _ in 0..<4 {
            var next = current
            for tag in ["script", "style"] {
                next = removeTagBlock(named: tag, from: next)
            }
            if next == current {
                break
            }
            current = next
        }
        return current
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

            // Find a genuine closing `</tag>` with word boundary check (rejecting `</script_fake>`).
            var searchStart = afterTag
            var closed = false
            while searchStart < input.endIndex {
                guard let closeRange = input.range(of: closeNeedle, options: .caseInsensitive, range: searchStart..<input.endIndex) else {
                    break
                }
                let afterCloseTag = closeRange.upperBound
                let isBoundary = afterCloseTag == input.endIndex
                    || input[afterCloseTag] == ">"
                    || input[afterCloseTag] == "/"
                    || input[afterCloseTag].isWhitespace
                if isBoundary, let closeEnd = input[afterCloseTag...].firstIndex(of: ">") {
                    cursor = input.index(after: closeEnd)
                    closed = true
                    break
                }
                searchStart = afterCloseTag
            }
            if !closed {
                break
            }
        }
        return out
    }

    private static func parseHTMLSections(_ html: String, version: String) -> [AppUpdateChangelogSection] {
        var listSections: [(title: String?, items: [String])] = []
        var listSeen: Set<String> = []
        var listCount = 0

        var paragraphSections: [(title: String?, items: [String])] = []
        var paragraphSeen: Set<String> = []
        var paragraphCount = 0

        var currentTitle: String? = nil
        var exhaustedCloseTags: Set<String> = []

        func appendItem(
            _ rawText: String,
            into sections: inout [(title: String?, items: [String])],
            seen: inout Set<String>,
            count: inout Int
        ) {
            guard count < maxItems else { return }
            let cleaned = sanitizeBulletText(decodeHTMLEntities(stripAllTags(rawText)))
            guard !cleaned.isEmpty, !seen.contains(cleaned) else { return }
            seen.insert(cleaned)
            count += 1
            if let lastIndex = sections.indices.last, sections[lastIndex].title == currentTitle {
                sections[lastIndex].items.append(cleaned)
            } else {
                sections.append((title: currentTitle, items: [cleaned]))
            }
        }

        var cursor = html.startIndex

        while cursor < html.endIndex && (listCount < maxItems || paragraphCount < maxItems) {
            guard let lt = html[cursor...].firstIndex(of: "<") else { break }
            guard let gt = html[lt...].firstIndex(of: ">") else { break }

            let rawTag = html[html.index(after: lt)..<gt]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let tagName = rawTag.split(whereSeparator: { $0.isWhitespace || $0 == "/" }).first.map(String.init) ?? ""
            let contentStart = html.index(after: gt)

            if tagName == "h2" || tagName == "h3" || tagName == "h4" {
                let closeMarker = "</\(tagName)>"
                if !exhaustedCloseTags.contains(closeMarker) {
                    if let closeRange = html.range(of: closeMarker, options: .caseInsensitive, range: contentStart..<html.endIndex) {
                        let heading = sanitizeHeadingText(decodeHTMLEntities(stripAllTags(String(html[contentStart..<closeRange.lowerBound]))))
                        if !heading.isEmpty && !isRedundantReleaseTitle(heading, version: version) {
                            currentTitle = heading
                        }
                        cursor = closeRange.upperBound
                        continue
                    } else {
                        exhaustedCloseTags.insert(closeMarker)
                    }
                }
            } else if tagName == "li" {
                if !exhaustedCloseTags.contains("</li>") {
                    if let closeRange = html.range(of: "</li>", options: .caseInsensitive, range: contentStart..<html.endIndex) {
                        appendItem(String(html[contentStart..<closeRange.lowerBound]), into: &listSections, seen: &listSeen, count: &listCount)
                        cursor = closeRange.upperBound
                        continue
                    } else {
                        exhaustedCloseTags.insert("</li>")
                    }
                }
            } else if tagName == "p" {
                if !exhaustedCloseTags.contains("</p>") {
                    if let closeRange = html.range(of: "</p>", options: .caseInsensitive, range: contentStart..<html.endIndex) {
                        appendItem(String(html[contentStart..<closeRange.lowerBound]), into: &paragraphSections, seen: &paragraphSeen, count: &paragraphCount)
                        cursor = closeRange.upperBound
                        continue
                    } else {
                        exhaustedCloseTags.insert("</p>")
                    }
                }
            }

            cursor = contentStart
        }

        if listCount > 0 {
            return listSections
                .filter { !$0.items.isEmpty }
                .map { AppUpdateChangelogSection(title: $0.title, items: $0.items) }
        }
        if paragraphCount > 0 {
            return paragraphSections
                .filter { !$0.items.isEmpty }
                .map { AppUpdateChangelogSection(title: $0.title, items: $0.items) }
        }

        // Final fallback for `<br>` / `<div>`-formatted HTML descriptions with neither `<li>` nor `<p>`.
        let lineBroken = replaceLineBreakTagsWithNewlines(html)
        let plainText = decodeHTMLEntities(stripAllTags(lineBroken))
        return parseMarkdownSections(plainText, version: version)
    }

    private static func replaceLineBreakTagsWithNewlines(_ html: String) -> String {
        var out = ""
        out.reserveCapacity(html.count)
        var cursor = html.startIndex
        while cursor < html.endIndex {
            guard let lt = html[cursor...].firstIndex(of: "<"),
                  let gt = html[lt...].firstIndex(of: ">") else {
                out.append(contentsOf: html[cursor...])
                break
            }
            out.append(contentsOf: html[cursor..<lt])
            let rawTag = html[html.index(after: lt)..<gt]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let cleanName = rawTag
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .split(whereSeparator: { $0.isWhitespace || $0 == "/" })
                .first
                .map(String.init) ?? ""
            if cleanName == "br" || cleanName == "div" || cleanName == "p" || cleanName == "li" {
                out.append("\n")
            } else {
                out.append(" ")
            }
            cursor = html.index(after: gt)
        }
        return out
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        let nonSpace = trimmed.filter { !$0.isWhitespace }
        guard nonSpace.count >= 3, let first = nonSpace.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return nonSpace.allSatisfy { $0 == first }
    }

    private static func stripBulletPrefix(_ trimmed: String) -> String {
        if trimmed.hasPrefix("•") {
            return String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
        }
        if (trimmed.hasPrefix("-") || trimmed.hasPrefix("*")), trimmed.count >= 2 {
            let secondIndex = trimmed.index(after: trimmed.startIndex)
            if trimmed[secondIndex].isWhitespace {
                return String(trimmed[secondIndex...]).trimmingCharacters(in: .whitespaces)
            }
        }
        return trimmed
    }

    private static func parseMarkdownSections(_ markdown: String, version: String) -> [AppUpdateChangelogSection] {
        var sections: [(title: String?, items: [String])] = []
        var currentTitle: String? = nil
        var seenItems: Set<String> = []
        var totalItems = 0

        for rawLine in markdown.split(whereSeparator: \.isNewline) {
            guard totalItems < maxItems else { break }
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !isThematicBreak(trimmed) else { continue }

            if trimmed.hasPrefix("#") {
                let heading = sanitizeHeadingText(String(trimmed.drop(while: { $0 == "#" || $0 == " " })))
                if !heading.isEmpty && !isRedundantReleaseTitle(heading, version: version) {
                    currentTitle = heading
                }
                continue
            }

            let candidate = stripBulletPrefix(trimmed)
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
            if input[i] == "&" {
                // Bound search strictly to <= 11 characters ahead for guaranteed O(N) time.
                let searchLimit = input.index(i, offsetBy: 11, limitedBy: input.endIndex) ?? input.endIndex
                if let semi = input[i..<searchLimit].firstIndex(of: ";") {
                    let entity = String(input[input.index(after: i)..<semi])
                    if let decoded = decodeSingleEntity(entity) {
                        out.append(decoded)
                        i = input.index(after: semi)
                        continue
                    }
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
    /// and bold markers (`**scope:**`) in guaranteed O(N) time via bounded lookahead windows.
    private static func cleanMarkdownFormatting(_ input: String) -> String {
        var result = ""
        result.reserveCapacity(input.count)
        var i = input.startIndex
        var hasCloseBracket = input.contains("]")
        var hasCloseParen = input.contains(")")
        let maxLookahead = 512

        while i < input.endIndex {
            // Drop trailing parenthesized markdown link like `([abc1234](https://...))` or `([#41](https://...))`
            if hasCloseBracket && hasCloseParen && input[i] == "(",
               let next = input.index(i, offsetBy: 1, limitedBy: input.endIndex),
               next < input.endIndex,
               input[next] == "[" {
                let bracketLimit = input.index(next, offsetBy: maxLookahead, limitedBy: input.endIndex) ?? input.endIndex
                if let closeBracket = input[next..<bracketLimit].firstIndex(of: "]") {
                    let afterBracket = input.index(after: closeBracket)
                    if afterBracket < input.endIndex, input[afterBracket] == "(" {
                        let urlLimit = input.index(afterBracket, offsetBy: maxLookahead, limitedBy: input.endIndex) ?? input.endIndex
                        if let closeURL = input[afterBracket..<urlLimit].firstIndex(of: ")") {
                            let afterURL = input.index(after: closeURL)
                            if afterURL < input.endIndex, input[afterURL] == ")" {
                                i = input.index(after: afterURL)
                                continue
                            }
                        } else if urlLimit == input.endIndex {
                            hasCloseParen = false
                        }
                    }
                } else if bracketLimit == input.endIndex {
                    hasCloseBracket = false
                }
            }

            // Unwrap standard markdown link `[label](url)` -> `label`
            if hasCloseBracket && hasCloseParen && input[i] == "[" {
                let bracketLimit = input.index(i, offsetBy: maxLookahead, limitedBy: input.endIndex) ?? input.endIndex
                if let closeBracket = input[i..<bracketLimit].firstIndex(of: "]") {
                    let afterBracket = input.index(after: closeBracket)
                    if afterBracket < input.endIndex, input[afterBracket] == "(" {
                        let parenLimit = input.index(afterBracket, offsetBy: maxLookahead, limitedBy: input.endIndex) ?? input.endIndex
                        if let closeParen = input[afterBracket..<parenLimit].firstIndex(of: ")") {
                            let label = input[input.index(after: i)..<closeBracket]
                            result.append(contentsOf: label)
                            i = input.index(after: closeParen)
                            continue
                        } else if parenLimit == input.endIndex {
                            hasCloseParen = false
                        }
                    }
                } else if bracketLimit == input.endIndex {
                    hasCloseBracket = false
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
        let scalarBounded: String
        if cleaned.unicodeScalars.count > maxItemScalarCount {
            scalarBounded = String(cleaned.unicodeScalars.prefix(maxItemScalarCount))
        } else {
            scalarBounded = cleaned
        }
        if scalarBounded.count > maxItemCharacterCount {
            return String(scalarBounded.prefix(maxItemCharacterCount - 1)).trimmingCharacters(in: .whitespaces) + "…"
        }
        return scalarBounded
    }

    private static func collapseWhitespaceAndStripBidi(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(min(raw.count, maxItemScalarCount))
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
        if let staged = stagedUpdateVersion.map(AppUpdateReleaseNotesParser.sanitizeVersionString), !staged.isEmpty {
            phase = .readyToInstall(version: staged)
        } else if case .downloading(let version) = status {
            let safe = AppUpdateReleaseNotesParser.sanitizeVersionString(version)
            guard !safe.isEmpty else { return nil }
            phase = .downloading(version: safe)
        } else if let available = availableUpdateVersion.map(AppUpdateReleaseNotesParser.sanitizeVersionString), !available.isEmpty {
            phase = .updateAvailable(version: available)
        } else if case .updateAvailable(let version) = status {
            let safe = AppUpdateReleaseNotesParser.sanitizeVersionString(version)
            guard !safe.isEmpty else { return nil }
            phase = .updateAvailable(version: safe)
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
            currentVersion: currentVersion.map(AppUpdateReleaseNotesParser.sanitizeVersionString),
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
        // Read observable `canCheckForUpdates` before checking `@ObservationIgnored`
        // `hasStartedUpdater` so views opened before the 2s startup timer still observe
        // readiness transitions when Sparkle starts its launch check.
        let liveCanCheck = canCheckForUpdates
        return hasStartedUpdater ? liveCanCheck : true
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
    @ObservationIgnored private var userSessionDismissedInCurrentCycle = false
    @ObservationIgnored private var isUserInitiatedCheckInFlight = false
    @ObservationIgnored private var hasPendingDeferredBackgroundCheck = false
    @ObservationIgnored private var lastBackgroundCheckAttemptDate: Date?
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
            self?.startUpdaterIfNeeded(performInitialBackgroundCheck: true)
        }
        #endif
    }

    /// Triggers a rate-limited background update check (or retries a deferred check)
    /// when returning to Dante, reopening the hidden studio window, or finishing a take.
    /// No-ops before Sparkle starts so launch latency, benchmarks, and tests stay untouched.
    func checkForUpdatesInBackgroundIfNeeded(now: Date = Date()) {
        #if !APP_STORE
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil,
              hasStartedUpdater,
              let updater = standardController?.updater else {
            return
        }

        let hasKnownUpdate = stagedUpdateVersion != nil || availableUpdateVersion != nil
        // Short-circuit cheap invariants before reading `currentActivitySnapshot()`.
        guard updater.automaticallyChecksForUpdates,
              updater.canCheckForUpdates,
              !updater.sessionInProgress,
              !hasKnownUpdate else {
            return
        }

        // Handle backward wall-clock skew using internal attempt state without fabricating
        // a UI-visible `lastUpdateCheckDate`.
        if let attempt = lastBackgroundCheckAttemptDate, attempt > now {
            lastBackgroundCheckAttemptDate = now
        }
        let effectiveCompletedDate: Date?
        if let completed = lastUpdateCheckDate, completed > now {
            if lastBackgroundCheckAttemptDate == nil {
                lastBackgroundCheckAttemptDate = now
            }
            effectiveCompletedDate = nil
        } else {
            effectiveCompletedDate = lastUpdateCheckDate
        }

        let decision = AppUpdatePolicy.foregroundBackgroundCheckDecision(
            hasStartedUpdater: hasStartedUpdater,
            automaticallyChecksForUpdates: updater.automaticallyChecksForUpdates,
            canCheckForUpdates: updater.canCheckForUpdates,
            sessionInProgress: updater.sessionInProgress,
            hasKnownUpdate: hasKnownUpdate,
            hasPendingDeferredCheck: hasPendingDeferredBackgroundCheck,
            lastCompletedCheckDate: effectiveCompletedDate,
            lastAttemptDate: lastBackgroundCheckAttemptDate,
            now: now,
            activity: currentActivitySnapshot()
        )
        applyBackgroundCheckDecision(decision, using: updater, now: now)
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
        startUpdaterIfNeeded(performInitialBackgroundCheck: false)

        guard let controller = standardController, controller.updater.canCheckForUpdates else {
            return
        }

        userSessionDismissedInCurrentCycle = false
        isUserInitiatedCheckInFlight = true
        let isErrorStatus: Bool = {
            if case .error = status { return true }
            return false
        }()
        // Preserve `.updateAvailable` when resurfacing an already-discovered gentle reminder
        // so dismissing Sparkle's dialog later never misreports `.upToDate`, while clearing
        // any prior `.error` state when retrying manually.
        if availableUpdateVersion == nil || isErrorStatus {
            status = .checking
        }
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

        if !consumeAndInvokeDeferredInstallHandler(),
           let controller = standardController,
           controller.updater.canCheckForUpdates {
            controller.checkForUpdates(nil)
        }
        #endif
    }

    /// Consumes Sparkle's one-shot installation block atomically so rapid double-clicks
    /// can never invoke the installation handler more than once.
    @discardableResult
    func consumeAndInvokeDeferredInstallHandler() -> Bool {
        #if !APP_STORE
        guard let handler = deferredInstallHandler else { return false }
        deferredInstallHandler = nil
        handler()
        return true
        #else
        return false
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

    #if !APP_STORE
    func setDeferredInstallHandlerForTesting(_ handler: (() -> Void)?) {
        deferredInstallHandler = handler
    }

    func resetBannerDismissalForTesting() {
        isReadyToInstallBannerDismissed = false
        dismissedCardVersion = nil
        deferralNotice = nil
    }
    #endif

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
    fileprivate func storeParsedReleaseNotesIfNeeded(for item: SUAppcastItem) {
        let version = AppUpdateReleaseNotesParser.sanitizeVersionString(item.displayVersionString)
        let build = AppUpdateReleaseNotesParser.sanitizeVersionString(item.versionString)
        if let existing = releaseNotes,
           existing.version == version,
           existing.buildNumber == build,
           !existing.isEmpty {
            return
        }
        storeParsedReleaseNotes(AppUpdateReleaseNotesParser.parse(item: item))
    }

    private func startUpdaterIfNeeded(performInitialBackgroundCheck: Bool) {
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
        Self.logger.info(
            "Sparkle auto-updater started (autoCheck=\(updater.automaticallyChecksForUpdates, privacy: .public), autoDownload=\(updater.automaticallyDownloadsUpdates, privacy: .public), interval=\(updater.updateCheckInterval, format: .fixed(precision: 0), privacy: .public)s)."
        )

        if performInitialBackgroundCheck {
            performLaunchBackgroundCheckIfEligible(using: updater)
        }
    }

    private func performLaunchBackgroundCheckIfEligible(using updater: SPUUpdater) {
        let hasKnownUpdate = stagedUpdateVersion != nil || availableUpdateVersion != nil
        guard updater.automaticallyChecksForUpdates,
              updater.canCheckForUpdates,
              !updater.sessionInProgress,
              !hasKnownUpdate else {
            return
        }
        let now = Date()
        let decision = AppUpdatePolicy.launchBackgroundCheckDecision(
            automaticallyChecksForUpdates: updater.automaticallyChecksForUpdates,
            canCheckForUpdates: updater.canCheckForUpdates,
            sessionInProgress: updater.sessionInProgress,
            hasKnownUpdate: hasKnownUpdate,
            activity: currentActivitySnapshot()
        )
        applyBackgroundCheckDecision(decision, using: updater, now: now)
    }

    private func applyBackgroundCheckDecision(
        _ decision: AppUpdateBackgroundTriggerDecision,
        using updater: SPUUpdater,
        now: Date
    ) {
        switch decision {
        case .runNow:
            hasPendingDeferredBackgroundCheck = false
            lastBackgroundCheckAttemptDate = now
            updater.checkForUpdatesInBackground()
        case .deferUntilIdle:
            hasPendingDeferredBackgroundCheck = true
        case .skip:
            break
        }
    }

    fileprivate func handleGentleReminderUpdate(
        version: String,
        buildNumber: String,
        rawDescription: String?,
        publishedAt: Date?,
        releaseNotesURL: URL?
    ) {
        let safeVersion = AppUpdateReleaseNotesParser.sanitizeVersionString(version)
        let parsedNotes = AppUpdateReleaseNotesParser.parse(
            rawDescription: rawDescription,
            version: safeVersion,
            buildNumber: buildNumber,
            publishedAt: publishedAt,
            releaseNotesURL: releaseNotesURL
        )
        storeParsedReleaseNotes(parsedNotes)
        if stagedUpdateVersion == nil {
            availableUpdateVersion = safeVersion
            resetDismissalIfVersionChanged(to: safeVersion)
            status = .updateAvailable(version: safeVersion)
        }
    }

    fileprivate func handleUserDriverSessionWillFinish() {
        userSessionDismissedInCurrentCycle = true
        availableUpdateVersion = nil
        let nextStatus = AppUpdatePolicy.statusAfterUserSessionFinished(
            currentStatus: status,
            stagedUpdateVersion: stagedUpdateVersion
        )
        status = nextStatus
        if stagedUpdateVersion == nil && nextStatus == .idle {
            releaseNotes = nil
        }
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
            if !isUserInitiated {
                hasPendingDeferredBackgroundCheck = true
            }
            throw NSError(
                domain: Self.deferralErrorDomain,
                code: Self.deferralErrorCode,
                userInfo: [NSLocalizedDescriptionKey: reason]
            )
        }
        isUserInitiatedCheckInFlight = isUserInitiated
        if !isUserInitiated {
            hasPendingDeferredBackgroundCheck = false
            lastBackgroundCheckAttemptDate = Date()
        }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = AppUpdateReleaseNotesParser.sanitizeVersionString(item.displayVersionString)
        deferralNotice = nil
        userSessionDismissedInCurrentCycle = false
        storeParsedReleaseNotesIfNeeded(for: item)
        resetDismissalIfVersionChanged(to: version)
        Self.logger.info("Found signed update v\(version, privacy: .public) (build \(item.versionString, privacy: .public)).")
        if stagedUpdateVersion == nil {
            availableUpdateVersion = version
            status = .updateAvailable(version: version)
        }
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: any Error) {
        let now = Date()
        lastUpdateCheckDate = AppUpdatePolicy.sanitizedCompletedCheckDate(
            updaterDate: updater.lastUpdateCheckDate,
            fallbackNow: now
        )
        availableUpdateVersion = nil
        if stagedUpdateVersion == nil {
            releaseNotes = nil
            status = .upToDate(checkedAt: now)
        }
    }

    func updater(_ updater: SPUUpdater, willDownloadUpdate item: SUAppcastItem, with request: NSMutableURLRequest) {
        let version = AppUpdateReleaseNotesParser.sanitizeVersionString(item.displayVersionString)
        deferralNotice = nil
        storeParsedReleaseNotesIfNeeded(for: item)
        if stagedUpdateVersion == nil {
            status = .downloading(version: version)
        }
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        storeParsedReleaseNotesIfNeeded(for: item)
        Self.logger.info("Downloaded and verified update v\(item.displayVersionString, privacy: .public).")
    }

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: any Error) {
        Self.logger.error("Failed to download update v\(item.displayVersionString, privacy: .public): \(error.localizedDescription, privacy: .public)")
        if stagedUpdateVersion == nil {
            availableUpdateVersion = nil
            releaseNotes = nil
            status = AppUpdatePolicy.statusAfterHardError(
                stagedUpdateVersion: stagedUpdateVersion,
                isUserInitiated: isUserInitiatedCheckInFlight,
                errorDescription: error.localizedDescription
            )
        }
    }

    func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        let version = AppUpdateReleaseNotesParser.sanitizeVersionString(item.displayVersionString)
        deferredInstallHandler = immediateInstallHandler
        stagedUpdateVersion = version
        availableUpdateVersion = nil
        deferralNotice = nil
        storeParsedReleaseNotesIfNeeded(for: item)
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
        let version = AppUpdateReleaseNotesParser.sanitizeVersionString(item.displayVersionString)
        deferredInstallHandler = installHandler
        stagedUpdateVersion = version
        availableUpdateVersion = nil
        storeParsedReleaseNotesIfNeeded(for: item)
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
                status = AppUpdatePolicy.statusAfterIgnoredUserCancellation(
                    currentStatus: status,
                    stagedUpdateVersion: stagedUpdateVersion,
                    availableUpdateVersion: availableUpdateVersion
                )
                return
            }
        }
        Self.logger.warning("Update cycle aborted: \(error.localizedDescription, privacy: .public)")
        if stagedUpdateVersion == nil {
            availableUpdateVersion = nil
            releaseNotes = nil
            status = AppUpdatePolicy.statusAfterHardError(
                stagedUpdateVersion: stagedUpdateVersion,
                isUserInitiated: isUserInitiatedCheckInFlight,
                errorDescription: error.localizedDescription
            )
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        let nsError = error as NSError?
        if let nsError,
           nsError.domain == Self.deferralErrorDomain && nsError.code == Self.deferralErrorCode {
            isUserInitiatedCheckInFlight = false
            return
        }
        let now = Date()
        let isNoUpdateError = (nsError?.domain == SUSparkleErrorDomain && nsError?.code == Int(SUError.noUpdateError.rawValue))
        let didCompleteWithoutHardError = (error == nil || isNoUpdateError)

        // Any non-deferred completed cycle (including manual `.updates`) satisfies pending
        // deferred background checks and anchors cooldown backoff cleanly.
        hasPendingDeferredBackgroundCheck = false
        lastBackgroundCheckAttemptDate = now
        if didCompleteWithoutHardError {
            lastUpdateCheckDate = AppUpdatePolicy.sanitizedCompletedCheckDate(
                updaterDate: updater.lastUpdateCheckDate,
                fallbackNow: now
            )
        }
        status = AppUpdatePolicy.statusAfterCycleCompleted(
            currentStatus: status,
            stagedUpdateVersion: stagedUpdateVersion,
            availableUpdateVersion: availableUpdateVersion,
            hadError: error != nil,
            wasUserSessionDismissed: userSessionDismissedInCurrentCycle
        )
        userSessionDismissedInCurrentCycle = false
        isUserInitiatedCheckInFlight = false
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
        // Route scheduled updates into Dante's non-intrusive bottom-right floating card
        // (`AppUpdateFloatingCard`) rather than stealing focus with Sparkle's modal alert.
        // Note: per Sparkle 2's `SPUStandardUserDriver` gentle-reminder contract, Sparkle
        // holds the scheduled session open until the user activates the card or "Check for Updates…".
        false
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        guard !handleShowingUpdate else { return }
        let version = update.displayVersionString
        let buildNumber = update.versionString
        let rawDescription = update.itemDescription
        let publishedAt = update.date
        let releaseNotesURL = update.releaseNotesURL
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.handleGentleReminderUpdate(
                    version: version,
                    buildNumber: buildNumber,
                    rawDescription: rawDescription,
                    publishedAt: publishedAt,
                    releaseNotesURL: releaseNotesURL
                )
            }
        } else {
            Task { @MainActor [weak self] in
                self?.handleGentleReminderUpdate(
                    version: version,
                    buildNumber: buildNumber,
                    rawDescription: rawDescription,
                    publishedAt: publishedAt,
                    releaseNotesURL: releaseNotesURL
                )
            }
        }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.handleUserDriverSessionWillFinish()
            }
        } else {
            Task { @MainActor [weak self] in
                self?.handleUserDriverSessionWillFinish()
            }
        }
    }
}
#endif
