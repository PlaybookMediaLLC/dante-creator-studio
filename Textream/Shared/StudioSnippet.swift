//
//  StudioSnippet.swift
//  Dante for Creators
//
//  Reusable slash-command Studio Snippets (`/hook`, `/cta`, `/sponsor`, `/disclaimer`),
//  deterministic LWW cross-device sync reducer, and O(1) UTF-16 slash-command detector.
//

import Foundation

// MARK: - StudioSnippet Model

nonisolated struct StudioSnippet: Identifiable, Codable, Equatable, Hashable, Sendable {
    /// Deterministic seed UUIDs for built-in starter templates so fresh installs on
    /// Mac, iPhone, and iPad never synthesize duplicate starter snippets on first sync.
    nonisolated static let hookSeedID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0x01, 0x01))
    nonisolated static let ctaSeedID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0x01, 0x02))
    nonisolated static let sponsorSeedID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0x01, 0x03))
    nonisolated static let disclaimerSeedID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0x01, 0x04))
    nonisolated static let starterSeedIDs: Set<UUID> = [
        hookSeedID, ctaSeedID, sponsorSeedID, disclaimerSeedID
    ]
    nonisolated static let seedEpoch = Date(timeIntervalSince1970: 0)

    nonisolated static let maxTriggerLength = 32
    nonisolated static let maxTitleLength = 80
    nonisolated static let maxBodyUTF8Bytes = 16 * 1024
    nonisolated static let syncDateToleranceSeconds: TimeInterval = 0.002

    var id: UUID
    var trigger: String
    var title: String
    var body: String
    var isLocked: Bool
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?

    nonisolated init(
        id: UUID = UUID(),
        trigger: String,
        title: String,
        body: String,
        isLocked: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        deletedAt: Date? = nil
    ) {
        let normalizedTrigger = Self.normalizeTrigger(trigger)
        let cleanedTitle = Self.sanitizeSingleLine(title, maxLength: Self.maxTitleLength)
        let cleanedBody = Self.sanitizeBody(body)

        self.id = id
        self.trigger = normalizedTrigger
        self.title = cleanedTitle.isEmpty
            ? (normalizedTrigger.isEmpty ? "Untitled Snippet" : "/\(normalizedTrigger)")
            : cleanedTitle
        self.body = cleanedBody
        self.isLocked = isLocked
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, trigger, title, body, isLocked, createdAt, updatedAt, deletedAt
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let rawTrigger = (try? container.decodeIfPresent(String.self, forKey: .trigger)) ?? ""
        let rawTitle = (try? container.decodeIfPresent(String.self, forKey: .title)) ?? ""
        let rawBody = (try? container.decodeIfPresent(String.self, forKey: .body)) ?? ""
        let isLocked = (try? container.decodeIfPresent(Bool.self, forKey: .isLocked)) ?? false
        let createdAt = (try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        let updatedAt = (try? container.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? createdAt
        let deletedAt = try? container.decodeIfPresent(Date.self, forKey: .deletedAt)
        self.init(
            id: id,
            trigger: rawTrigger,
            title: rawTitle,
            body: rawBody,
            isLocked: isLocked,
            createdAt: createdAt,
            updatedAt: updatedAt,
            deletedAt: deletedAt
        )
    }

    // MARK: - Computed Properties

    nonisolated var slashCommand: String {
        "/\(trigger)"
    }

    nonisolated var isDeleted: Bool {
        deletedAt != nil
    }

    /// True when this snippet is an untouched built-in starter template at epoch 0.
    /// Excluded from outbound CloudKit and LAN pushes so untouched starters never
    /// waste sync writes or resurrect deleted starters on peer devices.
    nonisolated var isUntouchedStarterSeed: Bool {
        Self.starterSeedIDs.contains(id) && syncTimestamp == Self.seedEpoch && !isDeleted
    }

    nonisolated var isValidForInsertion: Bool {
        !trigger.isEmpty && !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    nonisolated var syncTimestamp: Date {
        if let deletedAt {
            return max(updatedAt, deletedAt)
        }
        return updatedAt
    }

    nonisolated var bodyPreview: String {
        let collapsed = body
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        if collapsed.count <= 96 {
            return collapsed
        }
        return String(collapsed.prefix(95)) + "…"
    }

    /// Text inserted into the script editor when this snippet is selected.
    /// Locked snippets wrap cleanly in `[LOCKED: ...]` while escaping unbalanced brackets
    /// and any inner `[LOCKED:` openers so legal copy can never prematurely break out.
    nonisolated var insertionText: String {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isLocked else { return body }
        guard !trimmed.isEmpty else { return "" }
        if Self.isAlreadyWrappedAsLockedBlock(trimmed) {
            return trimmed
        }
        var safeBody = Self.escapeForLockedBlock(trimmed)
        // Guard against a trailing `\` escaping the closing `]` of `[LOCKED: ...]`
        if safeBody.hasSuffix("\\") {
            safeBody.append(" ")
        }
        return "[LOCKED: \(safeBody)]"
    }

    // MARK: - Normalization & Sanitization

    /// Canonicalizes user-entered trigger strings to lowercase ASCII `[a-z0-9_-]` (max 32 chars).
    nonisolated static func normalizeTrigger(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(min(raw.count, maxTriggerLength))
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if (0x41...0x5A).contains(v) { // A-Z -> a-z
                if let lowered = Unicode.Scalar(v + 32) {
                    result.unicodeScalars.append(lowered)
                }
            } else if (0x61...0x7A).contains(v) || (0x30...0x39).contains(v) || v == 0x5F || v == 0x2D {
                result.unicodeScalars.append(scalar)
            }
            if result.count >= maxTriggerLength {
                break
            }
        }
        return result
    }

    nonisolated static func isTriggerASCIIByte(_ byte: UInt8) -> Bool {
        (byte >= 0x41 && byte <= 0x5A)
            || (byte >= 0x61 && byte <= 0x7A)
            || (byte >= 0x30 && byte <= 0x39)
            || byte == 0x5F
            || byte == 0x2D
    }

    private nonisolated static let forbiddenBidiScalars: Set<UInt32> = [
        0x061C, 0x200E, 0x200F,
        0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
        0x2066, 0x2067, 0x2068, 0x2069,
        0xFEFF
    ]

    nonisolated static func sanitizeSingleLine(_ raw: String, maxLength: Int, maxUTF8Bytes: Int = 256) -> String {
        var cleaned = ""
        cleaned.reserveCapacity(min(raw.count, maxLength))
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if forbiddenBidiScalars.contains(v) { continue }
            if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) {
                if scalar == "\n" || scalar == "\r" || scalar == "\t" {
                    cleaned.append(" ")
                }
                continue
            }
            cleaned.unicodeScalars.append(scalar)
        }
        let collapsed = cleaned
            .split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        var bounded = ""
        bounded.reserveCapacity(min(collapsed.count, maxLength))
        var charCount = 0
        var utf8Bytes = 0
        for ch in collapsed {
            let chBytes = ch.utf8.count
            if charCount + 1 > maxLength || utf8Bytes + chBytes > maxUTF8Bytes {
                break
            }
            bounded.append(ch)
            charCount += 1
            utf8Bytes += chBytes
        }
        return bounded.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func sanitizeBody(_ raw: String) -> String {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var cleaned = ""
        cleaned.reserveCapacity(min(normalized.count, maxBodyUTF8Bytes))
        var utf8Count = 0
        for scalar in normalized.unicodeScalars {
            let v = scalar.value
            if forbiddenBidiScalars.contains(v) { continue }
            if v < 0x20 && scalar != "\n" && scalar != "\t" { continue }
            if v == 0x7F || (0x80...0x9F).contains(v) { continue }
            let scalarBytes = scalar.utf8.count
            if utf8Count + scalarBytes > maxBodyUTF8Bytes { break }
            cleaned.unicodeScalars.append(scalar)
            utf8Count += scalarBytes
        }
        return cleaned
    }

    /// True if `trimmed` begins with `[LOCKED:` (ASCII case-insensitive), contains no inner
    /// unescaped `[LOCKED:` opener, and its opening `[` pairs with the final `]` without premature closing.
    nonisolated static func isAlreadyWrappedAsLockedBlock(_ trimmed: String) -> Bool {
        let scalars = Array(trimmed.unicodeScalars)
        guard scalars.count >= 9, scalars.first == "[", scalars.last == "]" else { return false }
        guard matchesLockedPrefix(in: scalars, at: 0) != nil else { return false }

        var depth = 0
        var i = 0
        while i < scalars.count {
            let s = scalars[i]
            if s == "\\", i + 1 < scalars.count, (scalars[i + 1] == "[" || scalars[i + 1] == "]") {
                i += 2
                continue
            }
            if s == "[" {
                if i > 0, matchesLockedPrefix(in: scalars, at: i) != nil {
                    return false
                }
                depth += 1
            } else if s == "]" {
                depth -= 1
                if depth == 0 {
                    return i == scalars.count - 1
                }
            }
            i += 1
        }
        return false
    }

    /// Preserves balanced inner `[stage cues]` (such as `[pause 2s]` or `[smile]`) while
    /// escaping unbalanced `[`/`]` and any nested `[LOCKED:` opener via `\[`/`\]`.
    nonisolated static func escapeForLockedBlock(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        let n = scalars.count
        guard n > 0 else { return "" }

        var matched = Array(repeating: false, count: n)
        var openStack: [Int] = []
        var scan = 0
        while scan < n {
            let s = scalars[scan]
            if s == "\\", scan + 1 < n, (scalars[scan + 1] == "[" || scalars[scan + 1] == "]") {
                scan += 2
                continue
            }
            if s == "[" {
                if matchesLockedPrefix(in: scalars, at: scan) != nil {
                    // Never allow nested `[LOCKED:` to pair as a cue; force escape.
                    scan += 1
                    continue
                }
                openStack.append(scan)
            } else if s == "]", let openIdx = openStack.popLast() {
                matched[openIdx] = true
                matched[scan] = true
            }
            scan += 1
        }

        var output = ""
        output.reserveCapacity(text.count + 8)
        var i = 0
        while i < n {
            let s = scalars[i]
            if s == "\\", i + 1 < n, (scalars[i + 1] == "[" || scalars[i + 1] == "]") {
                output.unicodeScalars.append(s)
                output.unicodeScalars.append(scalars[i + 1])
                i += 2
                continue
            }
            if (s == "[" || s == "]") && !matched[i] {
                output.append("\\")
                output.unicodeScalars.append(s)
            } else {
                output.unicodeScalars.append(s)
            }
            i += 1
        }
        return output
    }

    /// Checks ASCII case-insensitive `[LOCKED:` at `start` in `scalars`, returning the scalar
    /// index immediately after `[LOCKED:` (plus at most one optional ASCII space).
    nonisolated static func matchesLockedPrefix(in scalars: [Unicode.Scalar], at start: Int) -> Int? {
        // "[locked:" is 8 ASCII scalars
        guard start + 8 <= scalars.count else { return nil }
        let expected: [UInt32] = [0x5B, 0x6C, 0x6F, 0x63, 0x6B, 0x65, 0x64, 0x3A] // "[locked:"
        for offset in 0..<8 {
            var v = scalars[start + offset].value
            if v >= 0x41 && v <= 0x5A { v += 32 }
            if v != expected[offset] { return nil }
        }
        var contentStart = start + 8
        if contentStart < scalars.count && scalars[contentStart] == " " {
            contentStart += 1
        }
        return contentStart
    }

    // MARK: - Starter Templates

    nonisolated static var starterTemplates: [StudioSnippet] {
        [
            StudioSnippet(
                id: hookSeedID,
                trigger: "hook",
                title: "Opening Hook",
                body: "If you've ever struggled with [topic], stick around—because in the next few minutes I'm breaking down the exact workflow I use every week. [smile]",
                isLocked: false,
                createdAt: seedEpoch,
                updatedAt: seedEpoch
            ),
            StudioSnippet(
                id: ctaSeedID,
                trigger: "cta",
                title: "Subscribe & Newsletter CTA",
                body: "If this helped, hit subscribe and grab the free breakdown linked in the description below. [point down]",
                isLocked: false,
                createdAt: seedEpoch,
                updatedAt: seedEpoch
            ),
            StudioSnippet(
                id: sponsorSeedID,
                trigger: "sponsor",
                title: "Sponsor Read",
                body: "Today's video is sponsored by Brand Name. Head to brand.example/creator or click the link in the description to claim your creator offer today.",
                isLocked: true,
                createdAt: seedEpoch,
                updatedAt: seedEpoch
            ),
            StudioSnippet(
                id: disclaimerSeedID,
                trigger: "disclaimer",
                title: "Legal Disclosure",
                body: "This video is for informational purposes only and is not financial, legal, or medical advice. Some links in the description are affiliate links.",
                isLocked: true,
                createdAt: seedEpoch,
                updatedAt: seedEpoch
            )
        ]
    }

    // MARK: - Sync Equivalence, Sorting, Filtering & Deterministic LWW Merge

    nonisolated func isSyncEquivalent(to other: StudioSnippet) -> Bool {
        guard id == other.id,
              trigger == other.trigger,
              title == other.title,
              body == other.body,
              isLocked == other.isLocked else {
            return false
        }
        let tol = Self.syncDateToleranceSeconds
        guard abs(createdAt.timeIntervalSince(other.createdAt)) <= tol,
              abs(updatedAt.timeIntervalSince(other.updatedAt)) <= tol else {
            return false
        }
        switch (deletedAt, other.deletedAt) {
        case (nil, nil):
            return true
        case (let a?, let b?):
            return abs(a.timeIntervalSince(b)) <= tol
        default:
            return false
        }
    }

    nonisolated static func nextMonotonicTimestamp(after existing: Date?, now: Date = Date()) -> Date {
        guard let existing else { return now }
        let minimumNext = existing.addingTimeInterval(0.001)
        return max(now, minimumNext)
    }

    /// Strictly transitive, commutative LWW preference comparison (exact timestamp comparison;
    /// `syncDateToleranceSeconds` is reserved strictly for `isSyncEquivalent`).
    private nonisolated static func shouldPrefer(_ candidate: StudioSnippet, over current: StudioSnippet) -> Bool {
        if candidate.syncTimestamp != current.syncTimestamp {
            return candidate.syncTimestamp > current.syncTimestamp
        }
        if candidate.isDeleted != current.isDeleted {
            return candidate.isDeleted
        }
        if candidate.trigger != current.trigger {
            return candidate.trigger > current.trigger
        }
        if candidate.title != current.title {
            return candidate.title > current.title
        }
        if candidate.body != current.body {
            return candidate.body > current.body
        }
        if candidate.isLocked != current.isLocked {
            return candidate.isLocked && !current.isLocked
        }
        return false
    }

    /// Deterministic, commutative, associative LWW merge across devices.
    /// Built-in starter seed IDs retain soft-delete tombstones permanently (<1 KB total)
    /// so deleting a starter template never resurrects after 30 days.
    nonisolated static func merge(
        local: [StudioSnippet],
        remote: [StudioSnippet],
        now: Date = Date(),
        tombstoneRetentionDays: Int = 30
    ) -> [StudioSnippet] {
        var byID: [UUID: StudioSnippet] = [:]
        byID.reserveCapacity(local.count + remote.count)
        for snippet in local {
            if let existing = byID[snippet.id] {
                if shouldPrefer(snippet, over: existing) {
                    byID[snippet.id] = snippet
                }
            } else {
                byID[snippet.id] = snippet
            }
        }
        for incoming in remote {
            if let existing = byID[incoming.id] {
                if shouldPrefer(incoming, over: existing) {
                    byID[incoming.id] = incoming
                }
            } else {
                byID[incoming.id] = incoming
            }
        }
        let cutoff = now.addingTimeInterval(-Double(max(1, tombstoneRetentionDays)) * 86_400)
        let retained = byID.values.filter { snippet in
            guard let deletedAt = snippet.deletedAt else { return true }
            if starterSeedIDs.contains(snippet.id) {
                return true
            }
            return deletedAt >= cutoff
        }
        return sorted(Array(retained))
    }

    nonisolated static func sorted(_ snippets: [StudioSnippet]) -> [StudioSnippet] {
        snippets.sorted { lhs, rhs in
            if lhs.trigger != rhs.trigger {
                return lhs.trigger < rhs.trigger
            }
            let titleOrder = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
            if titleOrder != .orderedSame {
                return titleOrder == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }

    /// Single-pass O(N) ranked filtering for the inline `/` autocomplete popover/tray and manager search.
    /// Tiers: 0 = exact trigger match, 1 = trigger prefix, 2 = trigger substring, 3 = title match, 4 = body match.
    nonisolated static func filtered(_ snippets: [StudioSnippet], query: String) -> [StudioSnippet] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let strippedSlash = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
        let lowerQuery = strippedSlash.lowercased()

        if lowerQuery.isEmpty {
            return sorted(snippets.filter { !$0.isDeleted && $0.isValidForInsertion })
        }

        var scored: [(tier: Int, snippet: StudioSnippet)] = []
        scored.reserveCapacity(min(snippets.count, 32))

        for snippet in snippets where !snippet.isDeleted && snippet.isValidForInsertion {
            let trig = snippet.trigger
            if trig == lowerQuery {
                scored.append((0, snippet))
            } else if trig.hasPrefix(lowerQuery) {
                scored.append((1, snippet))
            } else if trig.contains(lowerQuery) {
                scored.append((2, snippet))
            } else if snippet.title.localizedCaseInsensitiveContains(lowerQuery) {
                scored.append((3, snippet))
            } else if snippet.body.localizedCaseInsensitiveContains(lowerQuery) {
                scored.append((4, snippet))
            }
        }

        scored.sort { lhs, rhs in
            if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
            if lhs.snippet.trigger != rhs.snippet.trigger {
                return lhs.snippet.trigger < rhs.snippet.trigger
            }
            if lhs.snippet.updatedAt != rhs.snippet.updatedAt {
                return lhs.snippet.updatedAt > rhs.snippet.updatedAt
            }
            return lhs.snippet.id < rhs.snippet.id
        }
        return scored.map(\.snippet)
    }
}

private extension UUID {
    nonisolated static func < (lhs: UUID, rhs: UUID) -> Bool {
        withUnsafeBytes(of: lhs.uuid) { lhsBytes in
            withUnsafeBytes(of: rhs.uuid) { rhsBytes in
                for i in 0..<16 {
                    if lhsBytes[i] != rhsBytes[i] {
                        return lhsBytes[i] < rhsBytes[i]
                    }
                }
                return false
            }
        }
    }
}

// MARK: - Shared Pure Snippet Library Reducer (macOS & iOS Single Source of Truth)

nonisolated enum StudioSnippetLibraryError: Error, LocalizedError, Equatable, Sendable {
    case invalidTrigger
    case emptyBody
    case duplicateTrigger(String)

    nonisolated var errorDescription: String? {
        switch self {
        case .invalidTrigger:
            return "Enter a trigger using letters, numbers, hyphens, or underscores (e.g. sponsor)."
        case .emptyBody:
            return "Snippet text cannot be empty."
        case .duplicateTrigger(let trigger):
            return "A snippet with trigger /\(trigger) already exists."
        }
    }
}

nonisolated struct StudioSnippetMergeOutcome: Equatable, Sendable {
    let allSnippets: [StudioSnippet]
    let visibleSnippets: [StudioSnippet]
    let didChange: Bool
    let localWon: Bool
}

/// Pure, platform-agnostic state transitions shared by macOS `ScriptLibraryStore`
/// and iOS `AppModel` so CRUD, seeding, tombstone handling, and LWW reconciliation never diverge.
nonisolated enum StudioSnippetLibrary {
    nonisolated static func initialSnippets(from loadResult: SnippetLoadResult) -> (all: [StudioSnippet], shouldPersist: Bool) {
        switch loadResult {
        case .missing:
            return (StudioSnippet.sorted(StudioSnippet.starterTemplates), true)
        case .loaded(let snippets):
            // Never resurrect deleted starter templates when user intentionally emptied library.
            return (StudioSnippet.sorted(snippets), false)
        case .corrupt:
            return (StudioSnippet.sorted(StudioSnippet.starterTemplates), true)
        case .unreadable:
            // Transient I/O or pre-first-unlock EPERM: do NOT persist/overwrite existing file on disk.
            return (StudioSnippet.sorted(StudioSnippet.starterTemplates), false)
        }
    }

    nonisolated static func visible(_ all: [StudioSnippet]) -> [StudioSnippet] {
        all.filter { !$0.isDeleted }
    }

    nonisolated static func validate(
        trigger: String,
        body: String,
        existing: [StudioSnippet],
        excludingID: UUID? = nil
    ) -> Result<(normalizedTrigger: String, sanitizedBody: String), StudioSnippetLibraryError> {
        let normalized = StudioSnippet.normalizeTrigger(trigger)
        guard !normalized.isEmpty else {
            return .failure(.invalidTrigger)
        }
        let sanitizedBody = StudioSnippet.sanitizeBody(body)
        guard !sanitizedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.emptyBody)
        }
        let duplicate = existing.contains { snippet in
            !snippet.isDeleted
                && snippet.id != excludingID
                && snippet.trigger == normalized
        }
        if duplicate {
            return .failure(.duplicateTrigger(normalized))
        }
        return .success((normalized, sanitizedBody))
    }

    nonisolated static func create(
        in all: [StudioSnippet],
        trigger: String,
        title: String,
        body: String,
        isLocked: Bool,
        now: Date = Date()
    ) -> Result<(snippet: StudioSnippet, all: [StudioSnippet]), StudioSnippetLibraryError> {
        switch validate(trigger: trigger, body: body, existing: all) {
        case .failure(let error):
            return .failure(error)
        case .success(let validated):
            let snippet = StudioSnippet(
                trigger: validated.normalizedTrigger,
                title: title,
                body: validated.sanitizedBody,
                isLocked: isLocked,
                createdAt: now,
                updatedAt: now
            )
            var next = all
            next.append(snippet)
            return .success((snippet, StudioSnippet.sorted(next)))
        }
    }

    nonisolated static func update(
        in all: [StudioSnippet],
        id: UUID,
        trigger: String,
        title: String,
        body: String,
        isLocked: Bool,
        now: Date = Date()
    ) -> Result<[StudioSnippet], StudioSnippetLibraryError> {
        guard let idx = all.firstIndex(where: { $0.id == id && !$0.isDeleted }) else {
            return .success(all)
        }
        switch validate(trigger: trigger, body: body, existing: all, excludingID: id) {
        case .failure(let error):
            return .failure(error)
        case .success(let validated):
            var next = all
            let timestamp = StudioSnippet.nextMonotonicTimestamp(after: next[idx].syncTimestamp, now: now)
            let cleanedTitle = StudioSnippet.sanitizeSingleLine(title, maxLength: StudioSnippet.maxTitleLength)
            next[idx].trigger = validated.normalizedTrigger
            next[idx].title = cleanedTitle.isEmpty ? "/\(validated.normalizedTrigger)" : cleanedTitle
            next[idx].body = validated.sanitizedBody
            next[idx].isLocked = isLocked
            next[idx].updatedAt = timestamp
            return .success(StudioSnippet.sorted(next))
        }
    }

    nonisolated static func softDelete(
        in all: [StudioSnippet],
        id: UUID,
        now: Date = Date()
    ) -> [StudioSnippet] {
        guard let idx = all.firstIndex(where: { $0.id == id && !$0.isDeleted }) else {
            return all
        }
        var next = all
        let timestamp = StudioSnippet.nextMonotonicTimestamp(after: next[idx].syncTimestamp, now: now)
        next[idx].deletedAt = timestamp
        next[idx].updatedAt = timestamp
        return StudioSnippet.sorted(next)
    }

    /// Outbound sync snapshot excluding untouched built-in epoch starter templates so
    /// fresh installs never push unnecessary records or resurrect deleted starters on peers.
    nonisolated static func syncableOutboundSnapshot(from all: [StudioSnippet]) -> [StudioSnippet] {
        all.filter { !$0.isUntouchedStarterSeed }
    }

    /// Wire-bounded outbound snapshot for LAN Bonjour sync so large local libraries never
    /// produce payloads rejected by `StudioRemotePayloadValidator` (deadlocking script sync).
    /// Prioritizes starter tombstones first, then most-recently-updated active snippets, then custom tombstones.
    nonisolated static func lanOutboundSnapshot(
        from all: [StudioSnippet],
        maxCount: Int,
        maxBytes: Int
    ) -> [StudioSnippet] {
        let candidates = syncableOutboundSnapshot(from: all)
        guard maxCount > 0, maxBytes > 0, !candidates.isEmpty else { return [] }

        let starterTombstones = candidates
            .filter { $0.isDeleted && StudioSnippet.starterSeedIDs.contains($0.id) }
            .sorted { $0.syncTimestamp > $1.syncTimestamp }
        let active = candidates
            .filter { !$0.isDeleted }
            .sorted { lhs, rhs in
                if lhs.syncTimestamp != rhs.syncTimestamp {
                    return lhs.syncTimestamp > rhs.syncTimestamp
                }
                return lhs.trigger < rhs.trigger
            }
        let customTombstones = candidates
            .filter { $0.isDeleted && !StudioSnippet.starterSeedIDs.contains($0.id) }
            .sorted { $0.syncTimestamp > $1.syncTimestamp }

        var selected: [StudioSnippet] = []
        selected.reserveCapacity(min(candidates.count, maxCount))
        var usedBytes = 0

        for item in (starterTombstones + active + customTombstones) {
            if selected.count >= maxCount { break }
            let itemBytes = item.trigger.utf8.count + item.title.utf8.count + item.body.utf8.count
            if usedBytes + itemBytes > maxBytes { continue }
            selected.append(item)
            usedBytes += itemBytes
        }
        return StudioSnippet.sorted(selected)
    }

    nonisolated static func reconcileMerged(
        local: [StudioSnippet],
        incoming: [StudioSnippet],
        maxCount: Int? = nil,
        now: Date = Date()
    ) -> StudioSnippetMergeOutcome {
        var merged = StudioSnippet.merge(local: local, remote: incoming, now: now)
        if let maxCount, merged.count > maxCount {
            // Preserve all active local snippets and permanent starter tombstones; trim only
            // excess non-starter tombstones first so LAN merges never silently delete user data.
            let starterTombstones = merged.filter { $0.isDeleted && StudioSnippet.starterSeedIDs.contains($0.id) }
            let active = merged.filter { !$0.isDeleted }
            let otherTombstones = merged
                .filter { $0.isDeleted && !StudioSnippet.starterSeedIDs.contains($0.id) }
                .sorted { $0.syncTimestamp > $1.syncTimestamp }
            let remainingForOtherTombstones = max(0, maxCount - active.count - starterTombstones.count)
            merged = StudioSnippet.sorted(
                active + starterTombstones + Array(otherTombstones.prefix(remainingForOtherTombstones))
            )
        }

        let incomingByID = Dictionary(incoming.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let localWon = merged.contains { item in
            if item.isUntouchedStarterSeed { return false }
            guard let inc = incomingByID[item.id] else { return true }
            return !inc.isSyncEquivalent(to: item)
        }
        let sortedLocal = StudioSnippet.sorted(local)
        return StudioSnippetMergeOutcome(
            allSnippets: merged,
            visibleSnippets: visible(merged),
            didChange: merged != sortedLocal,
            localWon: localWon
        )
    }
}

// MARK: - O(1) UTF-16 Slash-Command Detector & Shared Session State

nonisolated struct SlashCommandMatch: Equatable, Hashable, Sendable {
    let query: String
    /// Exact UTF-16 range covering `/query` in the editor buffer.
    let utf16Range: NSRange

    nonisolated var rawTokenText: String {
        "/\(query)"
    }
}

nonisolated struct SlashSnippetInsertCommand: Equatable, Sendable {
    let id: UUID
    let documentIdentity: String
    let expectedTriggerText: String
    let fallbackUTF16Range: NSRange
    let snippet: StudioSnippet
    let isDirectInsertAtCaret: Bool

    nonisolated init(
        id: UUID = UUID(),
        documentIdentity: String,
        match: SlashCommandMatch,
        snippet: StudioSnippet
    ) {
        self.id = id
        self.documentIdentity = documentIdentity
        self.expectedTriggerText = match.rawTokenText
        self.fallbackUTF16Range = match.utf16Range
        self.snippet = snippet
        self.isDirectInsertAtCaret = false
    }

    /// Inserts `snippet.insertionText` directly at the live caret/selection through the
    /// native editor's undo stack (used by the Snippets Manager sheet).
    nonisolated init(
        id: UUID = UUID(),
        documentIdentity: String,
        snippet: StudioSnippet
    ) {
        self.id = id
        self.documentIdentity = documentIdentity
        self.expectedTriggerText = ""
        self.fallbackUTF16Range = NSRange(location: NSNotFound, length: 0)
        self.snippet = snippet
        self.isDirectInsertAtCaret = true
    }
}

nonisolated struct SlashInsertionPlan: Equatable, Sendable {
    let targetUTF16Range: NSRange
    let replacementText: String
    let newCaretUTF16Location: Int
}

nonisolated enum SlashCommandDetector {
    /// Strict O(1) backward UTF-16 scan (at most 33 code units) using direct `NSString.character(at:)`.
    /// Activates only when `selection.length == 0`, `/` is at start-of-text or preceded by whitespace,
    /// and every character between `/` and caret is ASCII `[A-Za-z0-9_-]` (0..32 chars).
    nonisolated static func activeMatch(in text: NSString, selectionUTF16: NSRange) -> SlashCommandMatch? {
        guard selectionUTF16.length == 0 else { return nil }
        let caret = selectionUTF16.location
        let totalLength = text.length
        guard caret > 0, caret <= totalLength else { return nil }

        let maxBack = min(caret, StudioSnippet.maxTriggerLength + 1)
        var scan = caret - 1
        let lowerLimit = caret - maxBack

        while scan >= lowerLimit {
            let unit = text.character(at: scan)
            if unit == 0x2F { // '/'
                // Require start-of-string or whitespace/newline right before '/'
                if scan > 0 {
                    let prevUnit = text.character(at: scan - 1)
                    guard isSlashBoundaryUnit(prevUnit) else { return nil }
                }
                let range = NSRange(location: scan, length: caret - scan)
                let queryRange = NSRange(location: scan + 1, length: caret - scan - 1)
                let query = queryRange.length > 0 ? text.substring(with: queryRange) : ""
                return SlashCommandMatch(query: query, utf16Range: range)
            }
            guard unit <= 0x7F, StudioSnippet.isTriggerASCIIByte(UInt8(unit)) else {
                return nil
            }
            if scan == 0 { break }
            scan -= 1
        }
        return nil
    }

    nonisolated static func activeMatch(in text: String, caretUTF16Location: Int, selectionUTF16Length: Int = 0) -> SlashCommandMatch? {
        activeMatch(
            in: text as NSString,
            selectionUTF16: NSRange(location: caretUTF16Location, length: selectionUTF16Length)
        )
    }

    /// Re-detects synchronously against live `text` + `selectionUTF16` (protecting against stale
    /// async ranges during fast typing), falling back to `command.fallbackUTF16Range` only if it
    /// still matches `command.expectedTriggerText` verbatim. For `isDirectInsertAtCaret` commands
    /// (from the Snippets Manager sheet), inserts directly at the clamped live selection/caret.
    nonisolated static func planInsertion(
        for command: SlashSnippetInsertCommand,
        in liveText: NSString,
        liveSelectionUTF16: NSRange
    ) -> SlashInsertionPlan? {
        let replacement = command.snippet.insertionText
        guard !replacement.isEmpty else { return nil }
        let replacementUTF16Length = (replacement as NSString).length

        if command.isDirectInsertAtCaret {
            let safeLoc: Int
            let safeLen: Int
            if liveSelectionUTF16.location == NSNotFound {
                safeLoc = liveText.length
                safeLen = 0
            } else {
                safeLoc = max(0, min(liveSelectionUTF16.location, liveText.length))
                safeLen = max(0, min(liveSelectionUTF16.length, liveText.length - safeLoc))
            }
            let targetRange = NSRange(location: safeLoc, length: safeLen)
            return SlashInsertionPlan(
                targetUTF16Range: targetRange,
                replacementText: replacement,
                newCaretUTF16Location: safeLoc + replacementUTF16Length
            )
        }

        if let liveMatch = activeMatch(in: liveText, selectionUTF16: liveSelectionUTF16),
           liveMatch.utf16Range.location + liveMatch.utf16Range.length <= liveText.length {
            return SlashInsertionPlan(
                targetUTF16Range: liveMatch.utf16Range,
                replacementText: replacement,
                newCaretUTF16Location: liveMatch.utf16Range.location + replacementUTF16Length
            )
        }

        let fallback = command.fallbackUTF16Range
        if fallback.location != NSNotFound,
           fallback.location >= 0,
           fallback.length > 0,
           fallback.location + fallback.length <= liveText.length,
           liveText.substring(with: fallback) == command.expectedTriggerText {
            return SlashInsertionPlan(
                targetUTF16Range: fallback,
                replacementText: replacement,
                newCaretUTF16Location: fallback.location + replacementUTF16Length
            )
        }
        return nil
    }

    private nonisolated static func isSlashBoundaryUnit(_ unit: unichar) -> Bool {
        unit == 0x20       // space
            || unit == 0x0A // \n
            || unit == 0x0D // \r
            || unit == 0x09 // \t
            || unit == 0xA0 // NBSP
            || unit == 0x3000 // ideographic space
    }
}

nonisolated enum SlashCommandKeyEvent: Equatable, Hashable, Sendable {
    case moveUp
    case moveDown
    case confirm
    case dismiss
}

/// Shared value-type session state for the inline `/` autocomplete picker across macOS & iOS.
nonisolated struct SlashCommandSessionState: Equatable, Sendable {
    var activeMatch: SlashCommandMatch? = nil
    var selectedIndex: Int = 0
    var pendingInsertCommand: SlashSnippetInsertCommand? = nil
    /// Tracks a user-dismissed `/` range so moving inside the same dismissed token doesn't reopen immediately.
    var dismissedUTF16Location: Int? = nil

    nonisolated var isOpen: Bool {
        activeMatch != nil
    }

    nonisolated mutating func updateMatch(_ nextMatch: SlashCommandMatch?) {
        guard let nextMatch else {
            activeMatch = nil
            selectedIndex = 0
            dismissedUTF16Location = nil
            return
        }
        if let dismissedLoc = dismissedUTF16Location, dismissedLoc == nextMatch.utf16Range.location {
            return
        }
        dismissedUTF16Location = nil
        if activeMatch?.query != nextMatch.query || activeMatch?.utf16Range.location != nextMatch.utf16Range.location {
            selectedIndex = 0
        }
        activeMatch = nextMatch
    }

    nonisolated mutating func moveSelection(delta: Int, matchCount: Int) {
        guard matchCount > 0 else {
            selectedIndex = 0
            return
        }
        let next = (selectedIndex + delta) % matchCount
        selectedIndex = next < 0 ? next + matchCount : next
    }

    nonisolated mutating func clampSelection(matchCount: Int) {
        if matchCount <= 0 {
            selectedIndex = 0
        } else if selectedIndex >= matchCount {
            selectedIndex = matchCount - 1
        } else if selectedIndex < 0 {
            selectedIndex = 0
        }
    }

    nonisolated mutating func dismiss(suppressCurrentToken: Bool = true) {
        if suppressCurrentToken, let loc = activeMatch?.utf16Range.location {
            dismissedUTF16Location = loc
        } else {
            dismissedUTF16Location = nil
        }
        activeMatch = nil
        selectedIndex = 0
    }

    nonisolated mutating func resetForDocumentChange() {
        activeMatch = nil
        selectedIndex = 0
        pendingInsertCommand = nil
        dismissedUTF16Location = nil
    }

    @discardableResult
    nonisolated mutating func requestInsertion(
        of snippet: StudioSnippet,
        documentIdentity: String
    ) -> SlashSnippetInsertCommand? {
        guard let match = activeMatch else { return nil }
        let command = SlashSnippetInsertCommand(
            documentIdentity: documentIdentity,
            match: match,
            snippet: snippet
        )
        pendingInsertCommand = command
        activeMatch = nil
        selectedIndex = 0
        dismissedUTF16Location = nil
        return command
    }
}
