//
//  LinkedScriptFile.swift
//  Dante for Creators
//
//  Pure, Foundation-only (+ CryptoKit / UniformTypeIdentifiers) models and
//  lossless Markdown/plain-text codec for Two-Way Local File Sync (Issue #42).
//
//  Design invariants:
//  - Strictly `nonisolated` and `Sendable` so it compiles cleanly across macOS
//    (`Textream`), iOS (`TextreamiOS` Swift 6 + `SWIFT_DEFAULT_ACTOR_ISOLATION=MainActor`),
//    and `benchmarks/speech-tracking` (Swift 5.9, macOS 14+).
//  - Never falls back to ISO-Latin-1 or BOM-less UTF-16 so binary/corrupt files
//    can never be ingested or silently overwritten.
//  - Never persists YAML frontmatter or raw file contents into `linked-files.json`;
//    the formatting envelope is extracted on-demand from verified disk bytes.
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

// MARK: - Supported Local Link Formats

nonisolated enum LinkedScriptFileFormat {
    nonisolated static let supportedExtensions: Set<String> = ["md", "markdown", "txt"]

    nonisolated static func isSupported(url: URL) -> Bool {
        guard url.isFileURL else { return false }
        return isSupported(pathExtension: url.pathExtension)
    }

    nonisolated static func isSupported(pathExtension ext: String) -> Bool {
        supportedExtensions.contains(ext.lowercased())
    }

    #if canImport(UniformTypeIdentifiers)
    nonisolated static var allowedContentTypes: [UTType] {
        var types: [UTType] = []
        if let md = UTType("net.daringfireball.markdown") {
            types.append(md)
        }
        for ext in ["md", "markdown"] {
            if let ut = UTType(filenameExtension: ext), !types.contains(ut) {
                types.append(ut)
            }
        }
        if !types.contains(.plainText) {
            types.append(.plainText)
        }
        return types
    }
    #endif
}

// MARK: - Strict Text Encoding & Formatting Envelope

nonisolated enum LinkedFileEncoding: String, Codable, Equatable, Hashable, Sendable {
    case utf8
    case utf8BOM
    case utf16LE
    case utf16BE
}

/// Lossless round-trip formatting envelope extracted from disk bytes right before
/// reading or writing. Kept transient in memory — never serialized to `linked-files.json`.
nonisolated struct LinkedMarkdownEnvelope: Equatable, Hashable, Sendable {
    let encoding: LinkedFileEncoding
    let usesCRLF: Bool
    /// Exact count of trailing `\n` characters at the end of the body on disk.
    let trailingNewlineCount: Int
    /// Exact verbatim YAML frontmatter block (including closing `---`/`...` and
    /// any immediately following blank-line separator, normalized to `\n`), or `""`
    /// if the file has no valid YAML frontmatter. Capped at 64 KiB.
    let frontmatterPrefix: String

    nonisolated static let defaultUTF8 = LinkedMarkdownEnvelope(
        encoding: .utf8,
        usesCRLF: false,
        trailingNewlineCount: 1,
        frontmatterPrefix: ""
    )

    nonisolated init(
        encoding: LinkedFileEncoding,
        usesCRLF: Bool,
        trailingNewlineCount: Int,
        frontmatterPrefix: String
    ) {
        self.encoding = encoding
        self.usesCRLF = usesCRLF
        self.trailingNewlineCount = max(0, trailingNewlineCount)
        self.frontmatterPrefix = frontmatterPrefix
    }
}

nonisolated struct LinkedMarkdownDecodedDocument: Equatable, Sendable {
    /// Teleprompter-ready Markdown/text body (with optional YAML frontmatter excluded
    /// and line endings normalized to `\n`).
    let body: String
    let envelope: LinkedMarkdownEnvelope
    /// SHA-256 hex digest of the exact raw bytes read from disk.
    let diskHash: String
    /// SHA-256 hex digest of the canonical single-page body stored in `DanteScript.pages`.
    let bodyHash: String
    /// Approximate spoken word count for conflict comparison context.
    let wordCount: Int
}

// MARK: - Typed Sanitized Errors (Never Interpolates Raw POSIX Paths)

nonisolated enum LinkedFileError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedFileType
    case fileTooLarge(maxBytes: Int)
    case nonRegularOrUnsafeFile
    case selfLinkForbidden
    case duplicateTarget(existingScriptID: UUID)
    case invalidTextEncoding
    case bookmarkCreationFailed
    case bookmarkResolutionFailed
    case fileMovedToTrash
    case fileMissing
    case fileOfflineInCloud
    case permissionDenied
    case readOnlyFile
    case insufficientDiskSpace
    case writeFailed
    case conflictDetected

    nonisolated var errorDescription: String? {
        switch self {
        case .unsupportedFileType:
            return "Only local Markdown (.md, .markdown) and plain-text (.txt) files can be linked."
        case .fileTooLarge(let maxBytes):
            let mb = max(1, maxBytes / (1024 * 1024))
            return "Linked files must be \(mb) MB or smaller."
        case .nonRegularOrUnsafeFile:
            return "This item is a folder, symbolic link, or special file and cannot be linked."
        case .selfLinkForbidden:
            return "Cannot link a file inside Dante's internal library storage."
        case .duplicateTarget:
            return "This file is already linked to another script in your library."
        case .invalidTextEncoding:
            return "This file is not valid UTF-8 or UTF-16 text (or contains binary data)."
        case .bookmarkCreationFailed:
            return "Could not create a persistent link bookmark for this file."
        case .bookmarkResolutionFailed:
            return "Could not locate the linked file."
        case .fileMovedToTrash:
            return "The linked file was moved to Trash. Your local copy in Dante is safe."
        case .fileMissing:
            return "The linked file could not be found. Your local copy in Dante is safe."
        case .fileOfflineInCloud:
            return "The linked file is stored in iCloud Drive and not downloaded locally yet."
        case .permissionDenied:
            return "Dante no longer has permission to access the linked file."
        case .readOnlyFile:
            return "The linked file is read-only and cannot be written back."
        case .insufficientDiskSpace:
            return "Not enough free disk space to safely write back to the linked file."
        case .writeFailed:
            return "Could not write changes back to the linked file."
        case .conflictDetected:
            return "Both Dante and the linked file changed. Choose which version to keep."
        }
    }
}

// MARK: - Sync Status & Conflict Metadata (Lightweight, Zero Retained 4 MB Strings)

nonisolated enum LinkedFileUnavailableReason: Equatable, Hashable, Sendable {
    case missing
    case movedToTrash
    case offline
    case permissionDenied
    case readOnly
    case fileTooLarge
    case decodeError
    case unsafeFile
    case writeError

    nonisolated var shortLabel: String {
        switch self {
        case .missing, .movedToTrash:
            return "Missing"
        case .offline:
            return "Offline"
        case .readOnly:
            return "Read-Only"
        case .permissionDenied, .fileTooLarge, .decodeError, .unsafeFile, .writeError:
            return "Error"
        }
    }

    nonisolated var headline: String {
        switch self {
        case .missing:
            return "Linked file not found"
        case .movedToTrash:
            return "Linked file was moved to Trash"
        case .offline:
            return "Linked file is offline in iCloud Drive"
        case .permissionDenied:
            return "File access permission needed"
        case .readOnly:
            return "Linked file is read-only"
        case .fileTooLarge:
            return "Linked file exceeds 4 MB limit"
        case .decodeError:
            return "Linked file is not valid UTF-8 / UTF-16 text"
        case .unsafeFile:
            return "Linked file target is unavailable or unsupported"
        case .writeError:
            return "Could not write back to linked file"
        }
    }

    nonisolated var detail: String {
        switch self {
        case .missing:
            return "Your script, preset, and WPM are safely preserved in Dante. Relocate the file, retry, or unlink to keep a local copy."
        case .movedToTrash:
            return "Dante paused syncing to protect your script. Restore or relocate the file, or unlink to keep a local copy."
        case .offline:
            return "Download the file in Finder or Files, or tap Retry to request download. Your local script remains editable."
        case .permissionDenied:
            return "Relocate the file to grant Dante permission again, or unlink to keep a local copy."
        case .readOnly:
            return "External edits still reload into Dante, but write-back is paused until the file is writable."
        case .fileTooLarge:
            return "Files larger than 4 MB are not live-synced. Your last synced version remains safe in Dante."
        case .decodeError:
            return "Write-back is paused to protect the file on disk. Save the file as UTF-8 and tap Retry."
        case .unsafeFile:
            return "Only regular local .md or .txt files are supported. Relocate or unlink to keep your local copy."
        case .writeError:
            return "Check disk space and permissions, then retry or keep working locally in Dante."
        }
    }

    nonisolated var isWarningSeverity: Bool {
        switch self {
        case .offline, .readOnly:
            return true
        case .missing, .movedToTrash, .permissionDenied, .fileTooLarge, .decodeError, .unsafeFile, .writeError:
            return false
        }
    }

    nonisolated var symbolName: String {
        switch self {
        case .missing, .movedToTrash:
            return "doc.questionmark.fill"
        case .offline:
            return "icloud.slash"
        case .readOnly:
            return "lock.doc.fill"
        case .permissionDenied, .fileTooLarge, .decodeError, .unsafeFile, .writeError:
            return "exclamationmark.octagon.fill"
        }
    }
}

nonisolated struct LinkedFileConflict: Equatable, Hashable, Sendable {
    let detectedAt: Date
    let diskHash: String
    let diskWordCount: Int
    let localWordCount: Int
    let diskModifiedAt: Date?

    nonisolated init(
        detectedAt: Date = Date(),
        diskHash: String,
        diskWordCount: Int,
        localWordCount: Int,
        diskModifiedAt: Date? = nil
    ) {
        self.detectedAt = detectedAt
        self.diskHash = diskHash
        self.diskWordCount = max(0, diskWordCount)
        self.localWordCount = max(0, localWordCount)
        self.diskModifiedAt = diskModifiedAt
    }
}

nonisolated enum LinkedFileSyncStatus: Equatable, Hashable, Sendable {
    case synced(lastSyncedAt: Date)
    case localChangesPending
    case conflict(LinkedFileConflict)
    case unavailable(LinkedFileUnavailableReason)

    nonisolated var isConflict: Bool {
        if case .conflict = self { return true }
        return false
    }

    nonisolated var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }

    nonisolated var needsBannerAttention: Bool {
        switch self {
        case .conflict, .unavailable:
            return true
        case .synced, .localChangesPending:
            return false
        }
    }
}

// MARK: - Device-Local Sidecar Link Record

/// Stored strictly in device-local `linked-files.json` (`0o600`, excluded from iCloud backup).
/// Never placed on `DanteScript`, never synced to CloudKit or LAN Bonjour.
nonisolated struct LinkedScriptFileRecord: Codable, Equatable, Hashable, Sendable {
    var scriptID: UUID
    var bookmarkData: Data
    var displayFileName: String
    /// Sanitized, `~`-abbreviated parent folder display string (never logged publicly).
    var lastKnownParentDisplay: String
    var writeBackEnabled: Bool
    /// SHA-256 hex digest of the last raw file bytes cleanly synced between disk and Dante.
    var lastSyncedDiskHash: String
    /// SHA-256 hex digest of the canonical Dante `pages` content at the last clean sync.
    var lastSyncedLocalHash: String
    var linkedAt: Date
    var lastSyncedAt: Date
    /// Canonical filesystem identity token (base64 of `fileResourceIdentifier` or `"dev:ino"`)
    /// used by the duplicate-target guard across symlinks, case-insensitive APFS, and hard links.
    var canonicalFileID: String?

    nonisolated init(
        scriptID: UUID,
        bookmarkData: Data,
        displayFileName: String,
        lastKnownParentDisplay: String,
        writeBackEnabled: Bool = false,
        lastSyncedDiskHash: String,
        lastSyncedLocalHash: String,
        linkedAt: Date = Date(),
        lastSyncedAt: Date = Date(),
        canonicalFileID: String? = nil
    ) {
        self.scriptID = scriptID
        self.bookmarkData = bookmarkData
        self.displayFileName = LinkedMarkdownCodec.sanitizeDisplayFileName(displayFileName)
        self.lastKnownParentDisplay = LinkedMarkdownCodec.sanitizeDisplayPath(lastKnownParentDisplay)
        self.writeBackEnabled = writeBackEnabled
        self.lastSyncedDiskHash = lastSyncedDiskHash
        self.lastSyncedLocalHash = lastSyncedLocalHash
        self.linkedAt = linkedAt
        self.lastSyncedAt = lastSyncedAt
        self.canonicalFileID = canonicalFileID
    }

    private enum CodingKeys: String, CodingKey {
        case scriptID, bookmarkData, displayFileName, lastKnownParentDisplay
        case writeBackEnabled, lastSyncedDiskHash, lastSyncedLocalHash
        case linkedAt, lastSyncedAt, canonicalFileID
    }

    nonisolated init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let scriptID = try c.decode(UUID.self, forKey: .scriptID)
        let bookmarkData = try c.decode(Data.self, forKey: .bookmarkData)
        guard !bookmarkData.isEmpty, bookmarkData.count <= LinkedMarkdownCodec.maxBookmarkBytes else {
            throw DecodingError.dataCorruptedError(
                forKey: .bookmarkData,
                in: c,
                debugDescription: "Bookmark data is empty or exceeds maximum allowed size."
            )
        }
        let rawName = (try? c.decodeIfPresent(String.self, forKey: .displayFileName)) ?? "Linked Script.md"
        let rawParent = (try? c.decodeIfPresent(String.self, forKey: .lastKnownParentDisplay)) ?? ""
        let writeBackEnabled = (try? c.decodeIfPresent(Bool.self, forKey: .writeBackEnabled)) ?? false
        let lastSyncedDiskHash = (try? c.decodeIfPresent(String.self, forKey: .lastSyncedDiskHash)) ?? ""
        let lastSyncedLocalHash = (try? c.decodeIfPresent(String.self, forKey: .lastSyncedLocalHash)) ?? ""
        let linkedAt = (try? c.decodeIfPresent(Date.self, forKey: .linkedAt)) ?? Date()
        let lastSyncedAt = (try? c.decodeIfPresent(Date.self, forKey: .lastSyncedAt)) ?? linkedAt
        let canonicalFileID = try? c.decodeIfPresent(String.self, forKey: .canonicalFileID)
        self.init(
            scriptID: scriptID,
            bookmarkData: bookmarkData,
            displayFileName: rawName,
            lastKnownParentDisplay: rawParent,
            writeBackEnabled: writeBackEnabled,
            lastSyncedDiskHash: lastSyncedDiskHash,
            lastSyncedLocalHash: lastSyncedLocalHash,
            linkedAt: linkedAt,
            lastSyncedAt: lastSyncedAt,
            canonicalFileID: canonicalFileID
        )
    }
}

// MARK: - Lossless Markdown / Plain-Text Codec

nonisolated enum LinkedMarkdownCodec {
    nonisolated static let maxLinkedFileBytes = 4 * 1024 * 1024
    nonisolated static let maxFrontmatterBytes = 64 * 1024
    nonisolated static let maxFrontmatterLines = 400
    nonisolated static let maxBookmarkBytes = 64 * 1024

    // MARK: Canonical Body & SHA-256 Digest

    /// Joins Dante pages into a single Markdown/text body. Linked scripts operate
    /// natively as a single page (with `# Headings` parsed live by `SectionRuntimeBudgetBar`
    /// and `PromptMarkupParser`); if a user manually adds extra pages, they join cleanly
    /// with `\n\n` while avoiding stray trailing blank lines for empty pages.
    nonisolated static func canonicalBody(fromPages pages: [String]) -> String {
        guard !pages.isEmpty else { return "" }
        if pages.count == 1 {
            return normalizeLineEndings(pages[0]).text
        }
        let normalizedPages = pages.map { normalizeLineEndings($0).text }
        return normalizedPages.joined(separator: "\n\n")
    }

    nonisolated static func localPagesHash(pages: [String]) -> String {
        let canonical = canonicalBody(fromPages: pages)
        return sha256Hex(Data(canonical.utf8))
    }

    nonisolated static func sha256Hex(_ data: Data) -> String {
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: data)
        var hex = ""
        hex.reserveCapacity(64)
        for byte in digest {
            let hi = byte >> 4
            let lo = byte & 0x0F
            hex.unicodeScalars.append(hexScalar(hi))
            hex.unicodeScalars.append(hexScalar(lo))
        }
        return hex
        #else
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in data {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(format: "%016llx", hash)
        #endif
    }

    private nonisolated static func hexScalar(_ nibble: UInt8) -> UnicodeScalar {
        let code: UInt32 = nibble < 10 ? (48 + UInt32(nibble)) : (87 + UInt32(nibble))
        return UnicodeScalar(code) ?? "0"
    }

    // MARK: Strict Decoding (UTF-8 & BOM-Tagged UTF-16 Only)

    nonisolated static func decode(data: Data) throws -> LinkedMarkdownDecodedDocument {
        guard data.count <= maxLinkedFileBytes else {
            throw LinkedFileError.fileTooLarge(maxBytes: maxLinkedFileBytes)
        }

        let diskHash = sha256Hex(data)
        let (encoding, rawText) = try decodeStrictText(data)
        let (normalizedText, usesCRLF) = normalizeLineEndings(rawText)

        let (frontmatterPrefix, remainder) = extractYAMLFrontmatterPrefix(from: normalizedText)
        let (body, trailingNewlineCount) = splitTrailingNewlines(from: remainder)
        let bodyHash = sha256Hex(Data(body.utf8))
        let wordCount = ScriptMetrics.measure(text: body).spokenWordCount

        let envelope = LinkedMarkdownEnvelope(
            encoding: encoding,
            usesCRLF: usesCRLF,
            trailingNewlineCount: trailingNewlineCount,
            frontmatterPrefix: frontmatterPrefix
        )
        return LinkedMarkdownDecodedDocument(
            body: body,
            envelope: envelope,
            diskHash: diskHash,
            bodyHash: bodyHash,
            wordCount: wordCount
        )
    }

    /// Strict encoding detector: accepts UTF-8 (with or without BOM, rejecting NUL bytes)
    /// and BOM-tagged UTF-16LE / UTF-16BE. Never falls back to BOM-less UTF-16 or Latin-1.
    nonisolated static func decodeStrictText(_ data: Data) throws -> (LinkedFileEncoding, String) {
        if data.isEmpty {
            return (.utf8, "")
        }

        // UTF-8 BOM: EF BB BF
        if data.count >= 3,
           data[data.startIndex] == 0xEF,
           data[data.startIndex + 1] == 0xBB,
           data[data.startIndex + 2] == 0xBF {
            let payload = data.dropFirst(3)
            if payload.contains(0x00) {
                throw LinkedFileError.invalidTextEncoding
            }
            guard let text = String(data: payload, encoding: .utf8) else {
                throw LinkedFileError.invalidTextEncoding
            }
            return (.utf8BOM, text)
        }

        // UTF-16LE BOM: FF FE (reject UTF-32LE FF FE 00 00, NUL, and unpaired surrogates)
        if data.count >= 2,
           data[data.startIndex] == 0xFF,
           data[data.startIndex + 1] == 0xFE {
            if data.count >= 4, data[data.startIndex + 2] == 0x00, data[data.startIndex + 3] == 0x00 {
                throw LinkedFileError.invalidTextEncoding
            }
            let payload = data.dropFirst(2)
            guard isValidUTF16Payload(payload, littleEndian: true),
                  let text = String(data: payload, encoding: .utf16LittleEndian) else {
                throw LinkedFileError.invalidTextEncoding
            }
            return (.utf16LE, text)
        }

        // UTF-16BE BOM: FE FF (reject NUL and unpaired surrogates)
        if data.count >= 2,
           data[data.startIndex] == 0xFE,
           data[data.startIndex + 1] == 0xFF {
            let payload = data.dropFirst(2)
            guard isValidUTF16Payload(payload, littleEndian: false),
                  let text = String(data: payload, encoding: .utf16BigEndian) else {
                throw LinkedFileError.invalidTextEncoding
            }
            return (.utf16BE, text)
        }

        // Plain UTF-8: reject embedded NUL bytes to catch binary files
        if data.contains(0x00) {
            throw LinkedFileError.invalidTextEncoding
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw LinkedFileError.invalidTextEncoding
        }
        return (.utf8, text)
    }

    /// Strictly validates UTF-16 code units: even byte length, zero NUL code units,
    /// and zero unpaired high (`0xD800...0xDBFF`) or low (`0xDC00...0xDFFF`) surrogates.
    private nonisolated static func isValidUTF16Payload(_ payload: Data.SubSequence, littleEndian: Bool) -> Bool {
        guard payload.count % 2 == 0 else { return false }
        var idx = payload.startIndex
        let end = payload.endIndex
        while idx < end {
            let next = payload.index(after: idx)
            let b0 = UInt16(payload[idx])
            let b1 = UInt16(payload[next])
            let unit: UInt16 = littleEndian ? (b0 | (b1 << 8)) : ((b0 << 8) | b1)
            idx = payload.index(after: next)

            if unit == 0x0000 { return false }
            if unit >= 0xD800 && unit <= 0xDBFF {
                guard idx < end else { return false }
                let lowNext = payload.index(after: idx)
                let lb0 = UInt16(payload[idx])
                let lb1 = UInt16(payload[lowNext])
                let lowUnit: UInt16 = littleEndian ? (lb0 | (lb1 << 8)) : ((lb0 << 8) | lb1)
                idx = payload.index(after: lowNext)
                guard lowUnit >= 0xDC00 && lowUnit <= 0xDFFF else { return false }
            } else if unit >= 0xDC00 && unit <= 0xDFFF {
                return false
            }
        }
        return true
    }

    // MARK: Lossless Encoding (Preserves Frontmatter, BOM, Encoding, CRLF, Trailing Newlines)

    nonisolated static func encode(
        pages: [String],
        envelope: LinkedMarkdownEnvelope
    ) throws -> Data {
        let rawBody = canonicalBody(fromPages: pages)
        let existingTrailing = countTrailingNewlines(in: rawBody)
        let neededExtra = max(0, envelope.trailingNewlineCount - existingTrailing)

        var combined = ""
        let needsFrontmatterNewline = !envelope.frontmatterPrefix.isEmpty
            && !rawBody.isEmpty
            && !envelope.frontmatterPrefix.hasSuffix("\n")
        combined.reserveCapacity(
            envelope.frontmatterPrefix.utf8.count
                + (needsFrontmatterNewline ? 1 : 0)
                + rawBody.utf8.count
                + neededExtra
        )
        combined.append(envelope.frontmatterPrefix)
        if needsFrontmatterNewline {
            combined.append("\n")
        }
        combined.append(rawBody)
        if neededExtra > 0 {
            combined.append(String(repeating: "\n", count: neededExtra))
        }

        let lineEnded: String
        if envelope.usesCRLF {
            lineEnded = combined.replacingOccurrences(of: "\n", with: "\r\n")
        } else {
            lineEnded = combined
        }

        let encodedData: Data
        switch envelope.encoding {
        case .utf8:
            encodedData = Data(lineEnded.utf8)
        case .utf8BOM:
            var out = Data([0xEF, 0xBB, 0xBF])
            out.append(Data(lineEnded.utf8))
            encodedData = out
        case .utf16LE:
            guard let bodyBytes = lineEnded.data(using: .utf16LittleEndian) else {
                throw LinkedFileError.invalidTextEncoding
            }
            var out = Data([0xFF, 0xFE])
            out.append(bodyBytes)
            encodedData = out
        case .utf16BE:
            guard let bodyBytes = lineEnded.data(using: .utf16BigEndian) else {
                throw LinkedFileError.invalidTextEncoding
            }
            var out = Data([0xFE, 0xFF])
            out.append(bodyBytes)
            encodedData = out
        }

        guard encodedData.count <= maxLinkedFileBytes else {
            throw LinkedFileError.fileTooLarge(maxBytes: maxLinkedFileBytes)
        }
        return encodedData
    }

    // MARK: Line Endings & YAML Frontmatter (Strictly Linear O(N), Zero Regex)

    private nonisolated static func normalizeLineEndings(_ text: String) -> (text: String, usesCRLF: Bool) {
        // LF fast path: zero allocation when no '\r' is present.
        guard text.utf8.contains(0x0D) else {
            return (text, false)
        }
        let hasCRLF = text.contains("\r\n")
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return (normalized, hasCRLF)
    }

    /// Extracts optional Obsidian/Markdown YAML frontmatter strictly at offset 0.
    /// Validates YAML plausibility so a document starting with a horizontal rule
    /// (`---\n\nSpoken line\n\n---`) is NEVER misclassified and stripped.
    nonisolated static func extractYAMLFrontmatterPrefix(from normalizedText: String) -> (prefix: String, remainder: String) {
        guard normalizedText.hasPrefix("---") else {
            return ("", normalizedText)
        }
        let utf8 = normalizedText.utf8
        guard let firstNL = utf8.firstIndex(of: 0x0A) else {
            return ("", normalizedText)
        }
        let firstLine = normalizedText[normalizedText.startIndex..<firstNL]
        guard isYAMLOpeningDelimiter(firstLine) else {
            return ("", normalizedText)
        }

        var cursor = normalizedText.index(after: firstNL)
        var lineCount = 0
        var hasKeyValueEntry = false
        var closingEnd: String.Index?

        while cursor < normalizedText.endIndex {
            let byteOffset = normalizedText.utf8.distance(from: normalizedText.startIndex, to: cursor)
            if byteOffset > maxFrontmatterBytes || lineCount >= maxFrontmatterLines {
                return ("", normalizedText)
            }

            let lineEnd: String.Index
            let nextCursor: String.Index
            if let nl = normalizedText.utf8[cursor...].firstIndex(of: 0x0A) {
                lineEnd = nl
                nextCursor = normalizedText.index(after: nl)
            } else {
                lineEnd = normalizedText.endIndex
                nextCursor = normalizedText.endIndex
            }

            let line = normalizedText[cursor..<lineEnd]
            if isYAMLClosingDelimiter(line) {
                closingEnd = nextCursor
                break
            }

            let classification = classifyYAMLFrontmatterLine(line)
            switch classification {
            case .blankOrComment, .indentedOrSequence:
                break
            case .keyValue:
                hasKeyValueEntry = true
            case .notYAML:
                return ("", normalizedText)
            }

            lineCount += 1
            cursor = nextCursor
        }

        // Require a valid closing delimiter AND either empty frontmatter or at least one YAML key: value line.
        guard var prefixEnd = closingEnd, (lineCount == 0 || hasKeyValueEntry) else {
            return ("", normalizedText)
        }

        // Preserve any blank-line separator immediately following the closing `---`/`...`
        // inside `frontmatterPrefix` when there is body text after it, so round-trip spacing stays exact.
        var scan = prefixEnd
        while scan < normalizedText.endIndex && normalizedText[scan] == "\n" {
            scan = normalizedText.index(after: scan)
        }
        if scan < normalizedText.endIndex {
            prefixEnd = scan
        }

        let prefix = String(normalizedText[normalizedText.startIndex..<prefixEnd])
        let remainder = String(normalizedText[prefixEnd..<normalizedText.endIndex])
        return (prefix, remainder)
    }

    private nonisolated enum YAMLLineClass {
        case blankOrComment
        case keyValue
        case indentedOrSequence
        case notYAML
    }

    private nonisolated static func isYAMLOpeningDelimiter(_ line: Substring) -> Bool {
        guard line.hasPrefix("---") else { return false }
        return line.dropFirst(3).allSatisfy { $0 == " " || $0 == "\t" }
    }

    private nonisolated static func isYAMLClosingDelimiter(_ line: Substring) -> Bool {
        if line.hasPrefix("---") {
            return line.dropFirst(3).allSatisfy { $0 == " " || $0 == "\t" }
        }
        if line.hasPrefix("...") {
            return line.dropFirst(3).allSatisfy { $0 == " " || $0 == "\t" }
        }
        return false
    }

    private nonisolated static func classifyYAMLFrontmatterLine(_ line: Substring) -> YAMLLineClass {
        if line.allSatisfy({ $0 == " " || $0 == "\t" }) {
            return .blankOrComment
        }
        if let first = line.first, first == " " || first == "\t" {
            return .indentedOrSequence
        }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("#") {
            return .blankOrComment
        }
        if trimmed == "-" || trimmed.hasPrefix("- ") {
            return .indentedOrSequence
        }
        // Top-level YAML mapping key: `key:` or `"key":` / `'key':`
        if let colonIdx = line.firstIndex(of: ":") {
            let key = line[line.startIndex..<colonIdx]
            let afterColon = line.index(after: colonIdx)
            let validBoundary = afterColon == line.endIndex
                || line[afterColon] == " "
                || line[afterColon] == "\t"
            if validBoundary, !key.isEmpty, key.count <= 120 {
                let firstChar = key.first!
                let isQuoted = (firstChar == "\"" && key.last == "\"") || (firstChar == "'" && key.last == "'")
                let isPlainKey = !key.contains("[") && !key.contains("]") && !key.contains("#")
                    && key.unicodeScalars.allSatisfy { scalar in
                        CharacterSet.alphanumerics.contains(scalar)
                            || scalar == "_" || scalar == "-" || scalar == "." || scalar == " " || scalar == "/"
                    }
                if isQuoted || isPlainKey {
                    return .keyValue
                }
            }
        }
        return .notYAML
    }

    private nonisolated static func splitTrailingNewlines(from text: String) -> (body: String, trailingCount: Int) {
        let count = countTrailingNewlines(in: text)
        guard count > 0 else { return (text, 0) }
        var end = text.endIndex
        for _ in 0..<count {
            end = text.index(before: end)
        }
        return (String(text[text.startIndex..<end]), count)
    }

    private nonisolated static func countTrailingNewlines(in text: String) -> Int {
        var count = 0
        var idx = text.endIndex
        while idx > text.startIndex {
            let prev = text.index(before: idx)
            if text[prev] == "\n" {
                count += 1
                idx = prev
            } else {
                break
            }
        }
        return count
    }

    // MARK: Display Filename & Path Sanitization (BiDi / Control Stripping)

    nonisolated static func sanitizeDisplayFileName(_ raw: String) -> String {
        let cleaned = stripControlAndBidiScalars(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "Linked Script.md" }
        if cleaned.count > 120 {
            return String(cleaned.prefix(119)) + "…"
        }
        return cleaned
    }

    nonisolated static func sanitizeDisplayPath(_ raw: String) -> String {
        let cleaned = stripControlAndBidiScalars(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.count > 160 {
            return "…" + String(cleaned.suffix(159))
        }
        return cleaned
    }

    nonisolated static func abbreviatedParentDisplay(for url: URL) -> String {
        let parent = url.standardizedFileURL.deletingLastPathComponent().path
        #if os(macOS)
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        #else
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        #endif
        let abbreviated: String
        if !home.isEmpty && parent == home {
            abbreviated = "~"
        } else if !home.isEmpty && parent.hasPrefix(home + "/") {
            abbreviated = "~" + String(parent.dropFirst(home.count))
        } else {
            abbreviated = url.deletingLastPathComponent().lastPathComponent
        }
        return sanitizeDisplayPath(abbreviated)
    }

    private nonisolated static func stripControlAndBidiScalars(_ input: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(input.unicodeScalars.count)
        for scalar in input.unicodeScalars {
            let v = scalar.value
            // Reject C0/C1 controls, DEL, line/paragraph separators, and Unicode BiDi format overrides
            if v <= 0x1F || (v >= 0x7F && v <= 0x9F)
                || v == 0x061C
                || v == 0x200E || v == 0x200F
                || (v >= 0x2028 && v <= 0x202E)
                || (v >= 0x2066 && v <= 0x2069) {
                continue
            }
            out.append(scalar)
        }
        return String(out)
    }
}
