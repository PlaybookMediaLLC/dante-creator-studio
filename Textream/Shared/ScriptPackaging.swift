//
//  ScriptPackaging.swift
//  Dante for Creators
//
//  Foundation-only Title & Thumbnail Packaging domain model (`#44`).
//  Strictly `nonisolated` and `Sendable` across macOS (`Textream`, `TextreamAppStore`),
//  iOS (`TextreamiOS` Swift 6 + `SWIFT_DEFAULT_ACTOR_ISOLATION=MainActor`),
//  and `benchmarks/speech-tracking` (Swift 5.9, macOS 14+).
//

import Foundation

/// Per-script pre-production packaging metadata: working YouTube/video title variants,
/// selected working title index, one-line Core Viewer Promise, and an optional
/// content-addressed SHA-256 thumbnail reference (`Library/Thumbnails/<sha256>.jpg`).
nonisolated struct ScriptPackaging: Codable, Equatable, Hashable, Sendable {
    static let maxWorkingTitlesCount = 10
    static let maxWorkingTitleCharacters = 200
    static let maxWorkingTitleUTF8Bytes = 512
    static let maxViewerPromiseCharacters = 280
    static let maxViewerPromiseUTF8Bytes = 1024
    static let youtubeRecommendedTitleLength = 70
    static let recommendedYouTubeTitleLength = youtubeRecommendedTitleLength
    static let thumbnailAssetIDLength = 64
    static let maxCloudKitPackagingJSONBytes = 16_384
    /// Anti-OOM decode ceiling applied to raw LAN wire strings before `StudioRemotePayloadValidator` rejects them.
    static let maxWireRawFieldUTF8Bytes = 65_536

    /// Opt-in `CodingUserInfoKey` set by `StudioRemoteCodec.makeDecoder()` so untrusted LAN frames
    /// decode up to `maxWorkingTitlesCount + 1` elements and preserve raw invalid fields for explicit
    /// rejection by `StudioRemotePayloadValidator`, while local/CloudKit decoding sanitizes & caps safely.
    static let allowPackagingOverflowSentinelKey = CodingUserInfoKey(
        rawValue: "com.playbookmedia.dante.allowPackagingOverflowSentinel"
    )

    var workingTitles: [String]
    var selectedWorkingTitleIndex: Int
    var viewerPromise: String
    var thumbnailAssetID: String?

    private static let forbiddenBidiScalars: Set<UInt32> = [
        0x061C, // Arabic Letter Mark
        0x200E, // Left-To-Right Mark
        0x200F, // Right-To-Left Mark
        0x202A, // LRE
        0x202B, // RLE
        0x202C, // PDF
        0x202D, // LRO
        0x202E, // RLO
        0x2066, // LRI
        0x2067, // RLI
        0x2068, // FSI
        0x2069, // PDI
    ]

    nonisolated init(
        workingTitles: [String] = [],
        selectedWorkingTitleIndex: Int = 0,
        viewerPromise: String = "",
        thumbnailAssetID: String? = nil
    ) {
        let boundedTitles = Array(workingTitles.prefix(Self.maxWorkingTitlesCount)).map {
            Self.sanitizeSingleLine(
                $0,
                maxCharacters: Self.maxWorkingTitleCharacters,
                maxUTF8Bytes: Self.maxWorkingTitleUTF8Bytes,
                trimOuterWhitespace: false
            )
        }
        self.workingTitles = boundedTitles
        self.selectedWorkingTitleIndex = Self.clampedTitleIndex(selectedWorkingTitleIndex, count: boundedTitles.count)
        self.viewerPromise = Self.sanitizeSingleLine(
            viewerPromise,
            maxCharacters: Self.maxViewerPromiseCharacters,
            maxUTF8Bytes: Self.maxViewerPromiseUTF8Bytes,
            trimOuterWhitespace: false
        )
        self.thumbnailAssetID = Self.validatedThumbnailAssetID(thumbnailAssetID)
    }

    /// Raw wire initializer used solely during LAN `StudioRemoteCodec` decoding so
    /// `StudioRemotePayloadValidator` receives un-coerced counts/fields and can reject invalid frames.
    private nonisolated init(
        rawWireWorkingTitles: [String],
        selectedWorkingTitleIndex: Int,
        rawWireViewerPromise: String,
        rawWireThumbnailAssetID: String?
    ) {
        self.workingTitles = rawWireWorkingTitles
        self.selectedWorkingTitleIndex = selectedWorkingTitleIndex
        self.viewerPromise = rawWireViewerPromise
        self.thumbnailAssetID = rawWireThumbnailAssetID
    }

    private nonisolated enum CodingKeys: String, CodingKey {
        case workingTitles
        case selectedWorkingTitleIndex
        case viewerPromise
        case thumbnailAssetID
    }

    private nonisolated struct AnyDecodablePackagingElement: Decodable {
        nonisolated init(from decoder: Decoder) throws {
            _ = try decoder.singleValueContainer()
        }
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let allowOverflowSentinel: Bool = {
            guard let key = Self.allowPackagingOverflowSentinelKey else { return false }
            return (decoder.userInfo[key] as? Bool) == true
        }()
        let decodeLimit = allowOverflowSentinel
            ? (Self.maxWorkingTitlesCount + 1)
            : Self.maxWorkingTitlesCount

        var decodedTitles: [String] = []
        if container.contains(.workingTitles),
           var titlesContainer = try? container.nestedUnkeyedContainer(forKey: .workingTitles) {
            var visited = 0
            while !titlesContainer.isAtEnd && visited < decodeLimit {
                visited += 1
                let before = titlesContainer.currentIndex
                if let value = try? titlesContainer.decode(String.self) {
                    if allowOverflowSentinel {
                        decodedTitles.append(Self.boundedWireRawString(value))
                    } else {
                        decodedTitles.append(value)
                    }
                } else {
                    _ = try? titlesContainer.decode(AnyDecodablePackagingElement.self)
                }
                if titlesContainer.currentIndex == before { break }
            }
        }

        let selectedIndex = (try? container.decodeIfPresent(Int.self, forKey: .selectedWorkingTitleIndex)) ?? 0
        let rawPromise = (try? container.decodeIfPresent(String.self, forKey: .viewerPromise)) ?? ""
        let rawThumbID = try? container.decodeIfPresent(String.self, forKey: .thumbnailAssetID)

        if allowOverflowSentinel {
            self.init(
                rawWireWorkingTitles: decodedTitles,
                selectedWorkingTitleIndex: selectedIndex,
                rawWireViewerPromise: Self.boundedWireRawString(rawPromise),
                rawWireThumbnailAssetID: rawThumbID.map(Self.boundedWireRawString)
            )
        } else {
            self.init(
                workingTitles: decodedTitles,
                selectedWorkingTitleIndex: selectedIndex,
                viewerPromise: rawPromise,
                thumbnailAssetID: rawThumbID
            )
        }
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(workingTitles, forKey: .workingTitles)
        try container.encode(clampedSelectedWorkingTitleIndex, forKey: .selectedWorkingTitleIndex)
        try container.encode(viewerPromise, forKey: .viewerPromise)
        try container.encodeIfPresent(thumbnailAssetID, forKey: .thumbnailAssetID)
    }

    private static func boundedWireRawString(_ value: String) -> String {
        guard value.utf8.count > maxWireRawFieldUTF8Bytes else { return value }
        var result = ""
        result.reserveCapacity(min(value.count, maxWireRawFieldUTF8Bytes))
        var bytes = 0
        for ch in value {
            let chBytes = ch.utf8.count
            if bytes + chBytes > maxWireRawFieldUTF8Bytes { break }
            result.append(ch)
            bytes += chBytes
        }
        return result
    }

    // MARK: - Sanitization & Validation

    /// Strips C0/C1 control characters, `\u{1E}`/`\u{1F}` sync delimiters, and Unicode bidi-override
    /// scalars, collapses newlines/tabs into single spaces, and enforces both Character and UTF-8
    /// byte ceilings in a single grapheme-safe pass (matching `DirectorServer.sanitizedMarkerLabel`).
    nonisolated static func sanitizeSingleLine(
        _ raw: String,
        maxCharacters: Int,
        maxUTF8Bytes: Int,
        trimOuterWhitespace: Bool = true
    ) -> String {
        guard !raw.isEmpty, maxCharacters > 0, maxUTF8Bytes > 0 else { return "" }

        var cleanedScalars = String.UnicodeScalarView()
        cleanedScalars.reserveCapacity(min(raw.unicodeScalars.count, maxUTF8Bytes))
        var pendingSpace = false

        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if forbiddenBidiScalars.contains(v) {
                continue
            }
            if scalar == "\n" || scalar == "\r" || scalar == "\t" || v == 0x2028 || v == 0x2029 {
                pendingSpace = true
                continue
            }
            if v < 0x20 || (v >= 0x7F && v <= 0x9F) || v == 0xFEFF {
                continue
            }
            let cat = scalar.properties.generalCategory
            if cat == .control || cat == .privateUse || cat == .surrogate || cat == .unassigned {
                continue
            }
            if pendingSpace && !cleanedScalars.isEmpty && cleanedScalars.last != " " {
                cleanedScalars.append(" ")
            }
            pendingSpace = false
            cleanedScalars.append(scalar)
        }

        let cleanedString = String(cleanedScalars)
        let candidate = trimOuterWhitespace
            ? cleanedString.trimmingCharacters(in: .whitespacesAndNewlines)
            : cleanedString

        guard !candidate.isEmpty else { return "" }

        var output = ""
        output.reserveCapacity(min(candidate.count, maxCharacters))
        var charCount = 0
        var byteCount = 0
        for ch in candidate {
            if charCount >= maxCharacters { break }
            let chBytes = ch.utf8.count
            if byteCount + chBytes > maxUTF8Bytes { break }
            output.append(ch)
            charCount += 1
            byteCount += chBytes
        }
        return trimOuterWhitespace ? output.trimmingCharacters(in: .whitespacesAndNewlines) : output
    }

    nonisolated static func sanitizeWorkingTitle(
        _ raw: String,
        trimOuterWhitespace: Bool = true
    ) -> String {
        sanitizeSingleLine(
            raw,
            maxCharacters: maxWorkingTitleCharacters,
            maxUTF8Bytes: maxWorkingTitleUTF8Bytes,
            trimOuterWhitespace: trimOuterWhitespace
        )
    }

    nonisolated static func sanitizeViewerPromise(
        _ raw: String,
        trimOuterWhitespace: Bool = true
    ) -> String {
        sanitizeSingleLine(
            raw,
            maxCharacters: maxViewerPromiseCharacters,
            maxUTF8Bytes: maxViewerPromiseUTF8Bytes,
            trimOuterWhitespace: trimOuterWhitespace
        )
    }

    /// Strict O(64) regex-free lowercase ASCII hex validator for content-addressed SHA-256 asset IDs.
    /// Rejects uppercase, path separators, traversal sequences, whitespace, or incorrect lengths.
    nonisolated static func validatedThumbnailAssetID(_ raw: String?) -> String? {
        guard let raw, raw.utf8.count == thumbnailAssetIDLength else { return nil }
        for b in raw.utf8 {
            let isDigit = b >= 0x30 && b <= 0x39 // '0'...'9'
            let isLowerHex = b >= 0x61 && b <= 0x66 // 'a'...'f'
            if !isDigit && !isLowerHex {
                return nil
            }
        }
        return raw
    }

    nonisolated static func clampedTitleIndex(_ index: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(0, index), count - 1)
    }

    // MARK: - Normalization, Computed Projections & Sync Keys

    /// Returns a fully sanitized copy with bounded fields, clamped index, and validated `thumbnailAssetID`,
    /// or `nil` when all content is empty.
    nonisolated func normalizedOrNil() -> ScriptPackaging? {
        let sanitizedTitles = Array(workingTitles.prefix(Self.maxWorkingTitlesCount)).map {
            Self.sanitizeSingleLine(
                $0,
                maxCharacters: Self.maxWorkingTitleCharacters,
                maxUTF8Bytes: Self.maxWorkingTitleUTF8Bytes,
                trimOuterWhitespace: true
            )
        }
        // Compact completely blank slots while preserving the selected variant's logical target.
        var compactedTitles: [String] = []
        compactedTitles.reserveCapacity(sanitizedTitles.count)
        var remappedSelection: Int?
        let oldSelection = Self.clampedTitleIndex(selectedWorkingTitleIndex, count: sanitizedTitles.count)
        for (idx, title) in sanitizedTitles.enumerated() where !title.isEmpty {
            if idx == oldSelection {
                remappedSelection = compactedTitles.count
            }
            compactedTitles.append(title)
        }

        let cleanPromise = Self.sanitizeSingleLine(
            viewerPromise,
            maxCharacters: Self.maxViewerPromiseCharacters,
            maxUTF8Bytes: Self.maxViewerPromiseUTF8Bytes,
            trimOuterWhitespace: true
        )
        let validThumb = Self.validatedThumbnailAssetID(thumbnailAssetID)

        guard !compactedTitles.isEmpty || !cleanPromise.isEmpty || validThumb != nil else {
            return nil
        }

        return ScriptPackaging(
            workingTitles: compactedTitles,
            selectedWorkingTitleIndex: remappedSelection ?? 0,
            viewerPromise: cleanPromise,
            thumbnailAssetID: validThumb
        )
    }

    /// True when no non-whitespace working titles, no non-whitespace viewer promise, and no thumbnail ID exist.
    /// Preserves any non-empty raw `thumbnailAssetID` (even if malformed) so wire validators still inspect it.
    nonisolated var isCompletelyEmpty: Bool {
        let hasTitles = workingTitles.contains { $0.contains(where: { !$0.isWhitespace }) }
        let hasPromise = viewerPromise.contains(where: { !$0.isWhitespace })
        let hasThumb = !(thumbnailAssetID?.isEmpty ?? true)
        return !hasTitles && !hasPromise && !hasThumb
    }

    nonisolated var clampedSelectedWorkingTitleIndex: Int {
        Self.clampedTitleIndex(selectedWorkingTitleIndex, count: min(workingTitles.count, Self.maxWorkingTitlesCount))
    }

    nonisolated var clampedSelectedIndex: Int {
        clampedSelectedWorkingTitleIndex
    }

    /// Currently chosen non-empty working title, falling back to the first non-empty variant if the selected slot is empty.
    nonisolated var chosenWorkingTitle: String? {
        let effectiveCount = min(workingTitles.count, Self.maxWorkingTitlesCount)
        guard effectiveCount > 0 else { return nil }
        let selected = workingTitles[clampedSelectedWorkingTitleIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        if !selected.isEmpty { return selected }
        for title in workingTitles.prefix(effectiveCount) {
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    nonisolated var trimmedViewerPromise: String? {
        let trimmed = viewerPromise.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated var validThumbnailAssetID: String? {
        Self.validatedThumbnailAssetID(thumbnailAssetID)
    }

    nonisolated var nonEmptyWorkingTitleCount: Int {
        workingTitles.prefix(Self.maxWorkingTitlesCount).reduce(0) { acc, title in
            acc + (title.contains(where: { !$0.isWhitespace }) ? 1 : 0)
        }
    }

    nonisolated var hasDisplayableContent: Bool {
        chosenWorkingTitle != nil || trimmedViewerPromise != nil || validThumbnailAssetID != nil
    }

    nonisolated var estimatedUTF8Bytes: Int {
        let titlesBytes = workingTitles.reduce(0) { $0 + $1.utf8.count }
        let promiseBytes = viewerPromise.utf8.count
        let thumbBytes = thumbnailAssetID?.utf8.count ?? 0
        return titlesBytes + promiseBytes + thumbBytes + 8
    }

    /// Length-prefixed, delimiter-collision-free canonical key for `DanteScript.canonicalTieBreakerKey` (`COR-1`).
    nonisolated var canonicalKey: String {
        let normalized = normalizedOrNil()
        let titles = normalized?.workingTitles ?? []
        let selected = normalized?.clampedSelectedWorkingTitleIndex ?? 0
        let promise = normalized?.viewerPromise ?? ""
        let thumb = normalized?.validThumbnailAssetID ?? ""
        let encodedTitles = titles
            .map { "\($0.utf8.count):\($0)" }
            .joined(separator: ",")
        return "\(selected)|[\(encodedTitles)]|\(promise.utf8.count):\(promise)|\(thumb)"
    }

    /// Builds a lightweight, `Sendable` snapshot for Inspector, Rehearse, Film, and collapsed drafting surfaces.
    nonisolated var referenceSnapshot: PackagingReferenceSnapshot? {
        let snapshot = PackagingReferenceSnapshot(packaging: self)
        return snapshot.hasContent ? snapshot : nil
    }

    // MARK: - Pure Mutators

    nonisolated func withThumbnailAssetID(_ assetID: String?) -> ScriptPackaging {
        ScriptPackaging(
            workingTitles: workingTitles,
            selectedWorkingTitleIndex: selectedWorkingTitleIndex,
            viewerPromise: viewerPromise,
            thumbnailAssetID: assetID
        )
    }

    nonisolated func removingWorkingTitle(at index: Int) -> ScriptPackaging {
        var copy = self
        copy.removeWorkingTitle(at: index)
        return copy
    }

    @discardableResult
    nonisolated mutating func addWorkingTitle(_ title: String) -> Int? {
        guard workingTitles.count < Self.maxWorkingTitlesCount else { return nil }
        let sanitized = Self.sanitizeSingleLine(
            title,
            maxCharacters: Self.maxWorkingTitleCharacters,
            maxUTF8Bytes: Self.maxWorkingTitleUTF8Bytes,
            trimOuterWhitespace: true
        )
        guard !sanitized.isEmpty else { return nil }
        workingTitles.append(sanitized)
        let newIndex = workingTitles.count - 1
        if workingTitles.count == 1 {
            selectedWorkingTitleIndex = 0
        }
        return newIndex
    }

    @discardableResult
    nonisolated mutating func updateWorkingTitle(at index: Int, text: String) -> Bool {
        guard index >= 0 && index < workingTitles.count else { return false }
        let sanitized = Self.sanitizeSingleLine(
            text,
            maxCharacters: Self.maxWorkingTitleCharacters,
            maxUTF8Bytes: Self.maxWorkingTitleUTF8Bytes,
            trimOuterWhitespace: false
        )
        guard workingTitles[index] != sanitized else { return false }
        workingTitles[index] = sanitized
        return true
    }

    @discardableResult
    nonisolated mutating func removeWorkingTitle(at index: Int) -> Bool {
        guard index >= 0 && index < workingTitles.count else { return false }
        workingTitles.remove(at: index)
        if workingTitles.isEmpty {
            selectedWorkingTitleIndex = 0
        } else if selectedWorkingTitleIndex > index {
            selectedWorkingTitleIndex -= 1
        } else {
            selectedWorkingTitleIndex = Self.clampedTitleIndex(selectedWorkingTitleIndex, count: workingTitles.count)
        }
        return true
    }

    @discardableResult
    nonisolated mutating func selectWorkingTitle(at index: Int) -> Bool {
        guard index >= 0 && index < workingTitles.count else { return false }
        guard selectedWorkingTitleIndex != index else { return false }
        selectedWorkingTitleIndex = index
        return true
    }

    nonisolated static func exceedsYouTubeRecommendedLength(_ title: String) -> Bool {
        title.trimmingCharacters(in: .whitespacesAndNewlines).count > youtubeRecommendedTitleLength
    }

    nonisolated static func isTitleOverYouTubeLimit(_ title: String) -> Bool {
        exceedsYouTubeRecommendedLength(title)
    }
}

/// Lightweight, immutable value snapshot projected from `ScriptPackaging` for read-only
/// drafting ribbons, Script Inspector cards, and pre-shoot review banners (`MNT-4`).
nonisolated struct PackagingReferenceSnapshot: Equatable, Hashable, Sendable {
    static let empty = PackagingReferenceSnapshot(packaging: nil)

    let chosenWorkingTitle: String?
    let workingTitleCount: Int
    let viewerPromise: String
    let thumbnailAssetID: String?

    nonisolated init(
        chosenWorkingTitle: String? = nil,
        workingTitleCount: Int = 0,
        viewerPromise: String = "",
        thumbnailAssetID: String? = nil
    ) {
        self.chosenWorkingTitle = chosenWorkingTitle
        self.workingTitleCount = max(0, workingTitleCount)
        self.viewerPromise = viewerPromise
        self.thumbnailAssetID = ScriptPackaging.validatedThumbnailAssetID(thumbnailAssetID)
    }

    nonisolated init(packaging: ScriptPackaging?) {
        let normalized = packaging?.normalizedOrNil()
        self.chosenWorkingTitle = normalized?.chosenWorkingTitle
        self.workingTitleCount = normalized?.nonEmptyWorkingTitleCount ?? 0
        self.viewerPromise = normalized?.trimmedViewerPromise ?? ""
        self.thumbnailAssetID = normalized?.validThumbnailAssetID
    }

    nonisolated var hasThumbnail: Bool {
        thumbnailAssetID != nil
    }

    nonisolated var hasContent: Bool {
        chosenWorkingTitle != nil || !viewerPromise.isEmpty || thumbnailAssetID != nil
    }
}
