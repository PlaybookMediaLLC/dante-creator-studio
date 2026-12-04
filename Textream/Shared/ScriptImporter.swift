//
//  ScriptImporter.swift
//  Dante for Creators
//

import Foundation
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Public Import Models & Options

enum ScriptImportFormat: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case markdown
    case plainText
    case docx
    case rtf
    case pptx
    case keynote

    nonisolated var id: String { rawValue }

    nonisolated static let supportedExtensions: [String] = [
        "md", "markdown", "txt", "docx", "rtf", "pptx", "key"
    ]

    nonisolated var displayName: String {
        switch self {
        case .markdown:  return "Markdown"
        case .plainText: return "Plain Text"
        case .docx:      return "Word Document"
        case .rtf:       return "Rich Text"
        case .pptx:      return "PowerPoint"
        case .keynote:   return "Keynote"
        }
    }

    nonisolated var supportsHeadingSplit: Bool {
        switch self {
        case .markdown, .docx:
            return true
        case .plainText, .rtf, .pptx, .keynote:
            return false
        }
    }

    nonisolated static func from(url: URL) -> ScriptImportFormat? {
        from(pathExtension: url.pathExtension)
    }

    nonisolated static func from(pathExtension ext: String) -> ScriptImportFormat? {
        switch ext.lowercased() {
        case "md", "markdown": return .markdown
        case "txt":            return .plainText
        case "docx":           return .docx
        case "rtf":            return .rtf
        case "pptx":           return .pptx
        case "key":            return .keynote
        default:               return nil
        }
    }

    nonisolated static func isSupported(url: URL) -> Bool {
        from(url: url) != nil
    }

    #if canImport(UniformTypeIdentifiers)
    nonisolated static var allowedContentTypes: [UTType] {
        var types: [UTType] = []
        let identifiers = [
            "net.daringfireball.markdown",
            "org.openxmlformats.wordprocessingml.document",
            "org.openxmlformats.presentationml.presentation",
            "com.apple.iwork.keynote.sffkey",
            "com.apple.iwork.keynote.key"
        ]
        for identifier in identifiers {
            if let utType = UTType(identifier), !types.contains(utType) {
                types.append(utType)
            }
        }
        let extensions = ["md", "markdown", "docx", "pptx", "key"]
        for ext in extensions {
            if let utType = UTType(filenameExtension: ext), !types.contains(utType) {
                types.append(utType)
            }
        }
        for fallback in [UTType.rtf, UTType.plainText] where !types.contains(fallback) {
            types.append(fallback)
        }
        return types
    }
    #endif
}

enum MarkdownHeadingSplitLevel: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case h1Only
    case h1AndH2

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .h1Only:  return "# Headings"
        case .h1AndH2: return "# & ## Headings"
        }
    }

    nonisolated var maxHeadingLevel: Int {
        switch self {
        case .h1Only:  return 1
        case .h1AndH2: return 2
        }
    }
}

struct ScriptImportOptions: Equatable, Hashable, Sendable {
    var splitMarkdownHeadings: Bool
    var headingSplitLevel: MarkdownHeadingSplitLevel
    var preserveBoldEmphasis: Bool

    nonisolated init(
        splitMarkdownHeadings: Bool = true,
        headingSplitLevel: MarkdownHeadingSplitLevel = .h1Only,
        preserveBoldEmphasis: Bool = true
    ) {
        self.splitMarkdownHeadings = splitMarkdownHeadings
        self.headingSplitLevel = headingSplitLevel
        self.preserveBoldEmphasis = preserveBoldEmphasis
    }
}

struct ImportedScriptDocument: Equatable, Sendable {
    let title: String
    let pages: [String]
    let pageTitles: [String]
    let format: ScriptImportFormat
    let detectedHeadingCount: Int
    let suggestedPresetID: CreatorPresetID?

    nonisolated init(
        title: String,
        pages: [String],
        pageTitles: [String],
        format: ScriptImportFormat,
        detectedHeadingCount: Int = 0,
        suggestedPresetID: CreatorPresetID? = nil
    ) {
        self.title = title
        self.pages = pages
        self.pageTitles = pageTitles
        self.format = format
        self.detectedHeadingCount = detectedHeadingCount
        self.suggestedPresetID = suggestedPresetID
    }
}

enum ScriptImportError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedFormat
    case unsupportedLegacyFormat(String)
    case encryptedFile(String)
    case emptyDocument
    case noNotesFound
    case sizeLimitExceeded(String)
    case extractionFailed(String)

    nonisolated var errorDescription: String? {
        switch self {
        case .unsupportedFormat:
            return "Unsupported file format. Supported formats: .md, .docx, .rtf, .txt, .pptx, and .key."
        case .unsupportedLegacyFormat(let detail):
            return detail
        case .encryptedFile(let detail):
            return detail
        case .emptyDocument:
            return "This document does not contain any readable script text."
        case .noNotesFound:
            return "No presenter notes found in this presentation."
        case .sizeLimitExceeded(let detail):
            return detail
        case .extractionFailed(let detail):
            return "Failed to import script: \(detail)"
        }
    }
}

// MARK: - Intermediate Representation

nonisolated enum ImportedBlock: Equatable, Sendable {
    case heading(level: Int, title: String)
    case paragraph(String)
}

nonisolated struct StyledTextSegment: Equatable, Sendable {
    let text: String
    let isBold: Bool

    nonisolated init(text: String, isBold: Bool) {
        self.text = text
        self.isBold = isBold
    }
}

nonisolated struct AssembledScriptPages: Equatable, Sendable {
    let pages: [String]
    let pageTitles: [String]
    let detectedHeadingCount: Int

    nonisolated init(pages: [String], pageTitles: [String], detectedHeadingCount: Int) {
        self.pages = pages
        self.pageTitles = pageTitles
        self.detectedHeadingCount = detectedHeadingCount
    }
}

// MARK: - Unified Multi-Format Script Importer

nonisolated enum ScriptImporter {
    nonisolated static let maxPlainDocumentBytes = 32 * 1024 * 1024
    nonisolated static let maxRTFBytes = 8 * 1024 * 1024

    // MARK: - URL Entry Point (Security-Scoped + NSFileCoordinator)

    /// Imports a supported document from `url`. Runs binary/XML/text parsing off the main actor
    /// and hops to `@MainActor` only when decoding `.rtf` via AppKit/UIKit `NSAttributedString`.
    nonisolated static func importDocument(
        from url: URL,
        options: ScriptImportOptions = ScriptImportOptions()
    ) async throws -> ImportedScriptDocument {
        guard let format = ScriptImportFormat.from(url: url) else {
            throw ScriptImportError.unsupportedFormat
        }
        let fallbackTitle = cleanFallbackTitle(from: url)

        if format == .rtf {
            let rtfData = try coordinatedReadData(from: url, maxBytes: maxRTFBytes)
            return try await parseRTF(data: rtfData, fallbackTitle: fallbackTitle, options: options)
        }

        return try coordinatedRead(from: url) { coordinatedURL in
            try importNonRTF(from: coordinatedURL, format: format, fallbackTitle: fallbackTitle, options: options)
        }
    }

    /// Inspects how many qualifying headings exist in a `.md` or `.docx` file without
    /// modifying app state. Returns `0` for non-heading formats or unreadable files.
    nonisolated static func inspectHeadingCount(
        at url: URL,
        level: MarkdownHeadingSplitLevel = .h1Only
    ) -> Int {
        guard let format = ScriptImportFormat.from(url: url), format.supportsHeadingSplit else {
            return 0
        }
        let opts = ScriptImportOptions(
            splitMarkdownHeadings: false,
            headingSplitLevel: level,
            preserveBoldEmphasis: true
        )
        let fallbackTitle = cleanFallbackTitle(from: url)
        do {
            let doc = try coordinatedRead(from: url) { coordinatedURL in
                try importNonRTF(from: coordinatedURL, format: format, fallbackTitle: fallbackTitle, options: opts)
            }
            return doc.detectedHeadingCount
        } catch {
            return 0
        }
    }

    private nonisolated static func importNonRTF(
        from url: URL,
        format: ScriptImportFormat,
        fallbackTitle: String,
        options: ScriptImportOptions
    ) throws -> ImportedScriptDocument {
        switch format {
        case .plainText:
            let data = try readBoundedFileData(from: url, maxBytes: maxPlainDocumentBytes)
            return try parsePlainText(data: data, fallbackTitle: fallbackTitle)
        case .markdown:
            let data = try readBoundedFileData(from: url, maxBytes: maxPlainDocumentBytes)
            let text = try decodeTextData(data)
            return try parseMarkdown(text, fallbackTitle: fallbackTitle, options: options)
        case .docx:
            return try parseDOCX(fromURL: url, fallbackTitle: fallbackTitle, options: options)
        case .pptx:
            return try parsePPTX(fromURL: url, fallbackTitle: fallbackTitle)
        case .keynote:
            return try parseKeynote(fromURL: url, fallbackTitle: fallbackTitle)
        case .rtf:
            throw ScriptImportError.extractionFailed("Use async importDocument(from:) for RTF files.")
        }
    }

    private nonisolated static func coordinatedRead<T>(
        from url: URL,
        operation: (URL) throws -> T
    ) throws -> T {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }

        var coordError: NSError?
        var result: Result<T, Error>?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordError) { readURL in
            result = Result { try operation(readURL) }
        }
        if let coordError {
            throw ScriptImportError.extractionFailed(coordError.localizedDescription)
        }
        guard let result else {
            throw ScriptImportError.extractionFailed("Could not coordinate read access for file.")
        }
        return try result.get()
    }

    private nonisolated static func coordinatedReadData(from url: URL, maxBytes: Int) throws -> Data {
        try coordinatedRead(from: url) { readURL in
            try readBoundedFileData(from: readURL, maxBytes: maxBytes)
        }
    }

    private nonisolated static func readBoundedFileData(from url: URL, maxBytes: Int) throws -> Data {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        if let size = values?.fileSize, size > maxBytes {
            throw ScriptImportError.sizeLimitExceeded("File exceeds maximum supported size (\(maxBytes / (1024 * 1024)) MB).")
        }
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw ScriptImportError.extractionFailed("Could not open file for reading.")
        }
        defer { try? handle.close() }

        do {
            let chunk = try handle.read(upToCount: maxBytes + 1) ?? Data()
            if chunk.count > maxBytes {
                throw ScriptImportError.sizeLimitExceeded("File exceeds maximum supported size (\(maxBytes / (1024 * 1024)) MB).")
            }
            return chunk
        } catch let error as ScriptImportError {
            throw error
        } catch {
            throw ScriptImportError.extractionFailed("Could not read file contents.")
        }
    }

    private nonisolated static func cleanFallbackTitle(from url: URL) -> String {
        let stem = url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? "Imported Script" : stem
    }

    // MARK: - Plain Text (.txt)

    nonisolated static func parsePlainText(
        data: Data,
        fallbackTitle: String = "Imported Script"
    ) throws -> ImportedScriptDocument {
        guard data.count <= maxPlainDocumentBytes else {
            throw ScriptImportError.sizeLimitExceeded("Text file exceeds maximum supported size.")
        }
        let text = try decodeTextData(data)
        let normalized = normalizeNewlines(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else {
            throw ScriptImportError.emptyDocument
        }
        return ImportedScriptDocument(
            title: fallbackTitle,
            pages: [normalized],
            pageTitles: [fallbackTitle],
            format: .plainText,
            detectedHeadingCount: 0,
            suggestedPresetID: nil
        )
    }

    nonisolated static func decodeTextData(_ data: Data) throws -> String {
        if data.isEmpty { return "" }
        // Strip UTF-8 BOM if present
        if data.count >= 3, data[data.startIndex] == 0xEF, data[data.startIndex + 1] == 0xBB, data[data.startIndex + 2] == 0xBF {
            let stripped = data.dropFirst(3)
            if let s = String(data: stripped, encoding: .utf8) { return s }
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return latin1
        }
        throw ScriptImportError.extractionFailed("Unsupported text encoding.")
    }

    // MARK: - Markdown (.md / .markdown)

    nonisolated static func parseMarkdown(
        _ rawMarkdown: String,
        fallbackTitle: String = "Imported Script",
        options: ScriptImportOptions = ScriptImportOptions()
    ) throws -> ImportedScriptDocument {
        let extracted = extractMarkdownBlocks(
            rawMarkdown,
            fallbackTitle: fallbackTitle,
            preserveBoldEmphasis: options.preserveBoldEmphasis
        )
        return try assembleDocument(
            from: extracted.blocks,
            fallbackTitle: extracted.title,
            format: .markdown,
            options: options
        )
    }

    nonisolated static func extractMarkdownBlocks(
        _ rawMarkdown: String,
        fallbackTitle: String = "Imported Script",
        preserveBoldEmphasis: Bool = true
    ) -> (title: String, blocks: [ImportedBlock]) {
        var working = normalizeNewlines(rawMarkdown)
        var resolvedTitle = fallbackTitle

        // 1. Optional YAML frontmatter at top of file
        let (frontmatterTitle, bodyAfterFrontmatter) = stripYAMLFrontmatter(working)
        if let fmTitle = frontmatterTitle, !fmTitle.isEmpty {
            resolvedTitle = fmTitle
        }
        working = bodyAfterFrontmatter

        // 2. Strip HTML comments (multiline)
        working = stripHTMLComments(working)

        // 3. Line-state machine: fenced code blocks, Setext & ATX headings, HRs, base64 ref defs
        let lines = working.components(separatedBy: "\n")
        var blocks: [ImportedBlock] = []
        var pendingParagraphLines: [String] = []
        var activeFenceChar: Character? = nil
        var activeFenceCount = 0

        func flushParagraph() {
            guard !pendingParagraphLines.isEmpty else { return }
            let joined = pendingParagraphLines.joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            pendingParagraphLines.removeAll(keepingCapacity: true)
            if !joined.isEmpty {
                blocks.append(.paragraph(joined))
            }
        }

        var idx = 0
        while idx < lines.count {
            let line = lines[idx]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Fenced code block state machine (``` or ~~~) — omit raw code blocks from spoken teleprompter copy
            if let fenceChar = activeFenceChar {
                if isClosingFence(trimmed, char: fenceChar, minCount: activeFenceCount) {
                    activeFenceChar = nil
                    activeFenceCount = 0
                }
                idx += 1
                continue
            }

            if let (fenceChar, fenceCount) = parseOpeningFence(trimmed) {
                flushParagraph()
                activeFenceChar = fenceChar
                activeFenceCount = fenceCount
                idx += 1
                continue
            }

            // Strip Google Docs / Markdown base64 data-URI reference definitions
            if isBase64ImageReferenceDefinition(line) {
                idx += 1
                continue
            }

            // Blank line separates paragraphs
            if trimmed.isEmpty {
                flushParagraph()
                idx += 1
                continue
            }

            // ATX heading: up to 3 leading spaces, 1-6 '#', whitespace, title, optional closing '#'
            if let (level, rawTitle) = parseATXHeading(line) {
                flushParagraph()
                let cleanHeading = cleanMarkdownHeadingTitle(rawTitle)
                if !cleanHeading.isEmpty {
                    blocks.append(.heading(level: level, title: cleanHeading))
                }
                idx += 1
                continue
            }

            // Check Setext heading underline on next line BEFORE stripping horizontal rules
            if idx + 1 < lines.count,
               let setextLevel = parseSetextUnderline(lines[idx + 1]),
               !isHorizontalRule(line) {
                flushParagraph()
                let cleanHeading = cleanMarkdownHeadingTitle(trimmed)
                if !cleanHeading.isEmpty {
                    blocks.append(.heading(level: setextLevel, title: cleanHeading))
                }
                idx += 2
                continue
            }

            // Standalone horizontal rule (---, ***, ___)
            if isHorizontalRule(line) {
                flushParagraph()
                idx += 1
                continue
            }

            let normalizedLine = normalizeMarkdownLine(line, preserveBold: preserveBoldEmphasis)
            if !normalizedLine.isEmpty {
                pendingParagraphLines.append(normalizedLine)
            }
            idx += 1
        }
        flushParagraph()

        return (resolvedTitle, blocks)
    }

    // MARK: - Word (.docx)

    nonisolated static func parseDOCX(
        fromURL url: URL,
        fallbackTitle: String = "Imported Script",
        options: ScriptImportOptions = ScriptImportOptions()
    ) throws -> ImportedScriptDocument {
        let archive: ArchiveZipReader.FileArchive
        do {
            archive = try ArchiveZipReader.FileArchive(url: url)
        } catch let error as ArchiveZipError {
            throw mapZipError(error)
        }
        let budget = ArchiveDecodeBudget()
        return try parseDOCXEntries(
            archive.entries,
            fallbackTitle: fallbackTitle,
            options: options
        ) { entry in
            try archive.extract(entry, maxUncompressedBytes: budget.maxEntryBytes, budget: budget)
        }
    }

    nonisolated static func parseDOCX(
        fromArchiveData data: Data,
        fallbackTitle: String = "Imported Script",
        options: ScriptImportOptions = ScriptImportOptions()
    ) throws -> ImportedScriptDocument {
        let entries: [ArchiveZipReader.Entry]
        do {
            entries = try ArchiveZipReader.listEntries(in: data)
        } catch let error as ArchiveZipError {
            throw mapZipError(error)
        }
        let budget = ArchiveDecodeBudget()
        return try parseDOCXEntries(
            entries,
            fallbackTitle: fallbackTitle,
            options: options
        ) { entry in
            try ArchiveZipReader.extract(entry, from: data, maxUncompressedBytes: budget.maxEntryBytes, budget: budget)
        }
    }

    private nonisolated static func parseDOCXEntries(
        _ entries: [ArchiveZipReader.Entry],
        fallbackTitle: String,
        options: ScriptImportOptions,
        extractor: (ArchiveZipReader.Entry) throws -> Data
    ) throws -> ImportedScriptDocument {
        guard let docEntry = entries.first(where: { $0.normalizedLowercasedName == "word/document.xml" }) else {
            throw ScriptImportError.extractionFailed("Word archive does not contain word/document.xml.")
        }

        let docXML: Data
        do {
            docXML = try extractor(docEntry)
        } catch let error as ArchiveZipError {
            throw mapZipError(error)
        }

        var styleHeadingLevels: [String: Int] = [:]
        if let stylesEntry = entries.first(where: { $0.normalizedLowercasedName == "word/styles.xml" }),
           let stylesXML = try? extractor(stylesEntry) {
            let stylesParser = DOCXStylesXMLParser(data: stylesXML)
            styleHeadingLevels = try stylesParser.parse()
        }

        let docParser = DOCXDocumentXMLParser(
            data: docXML,
            styleHeadingLevels: styleHeadingLevels,
            preserveBoldEmphasis: options.preserveBoldEmphasis
        )
        let blocks = try docParser.parse()
        return try assembleDocument(
            from: blocks,
            fallbackTitle: fallbackTitle,
            format: .docx,
            options: options
        )
    }

    // MARK: - Rich Text (.rtf)

    nonisolated static func parseRTF(
        data: Data,
        fallbackTitle: String = "Imported Script",
        options: ScriptImportOptions = ScriptImportOptions()
    ) async throws -> ImportedScriptDocument {
        guard data.count <= maxRTFBytes else {
            throw ScriptImportError.sizeLimitExceeded("RTF file exceeds maximum supported size (8 MB).")
        }
        let prefix = String(data: data.prefix(16), encoding: .ascii)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard prefix.hasPrefix("{\\rtf") else {
            throw ScriptImportError.extractionFailed("Invalid RTF header.")
        }

        #if canImport(AppKit) || canImport(UIKit)
        let blocks = try await MainActor.run { () throws -> [ImportedBlock] in
            let attributed: NSAttributedString
            do {
                attributed = try NSAttributedString(
                    data: data,
                    options: [.documentType: NSAttributedString.DocumentType.rtf],
                    documentAttributes: nil
                )
            } catch {
                throw ScriptImportError.extractionFailed("Could not decode RTF document.")
            }

            let fullNSString = attributed.string as NSString
            let fullRange = NSRange(location: 0, length: fullNSString.length)
            var segments: [StyledTextSegment] = []

            attributed.enumerateAttribute(.font, in: fullRange, options: []) { value, range, _ in
                let rawChunk = fullNSString.substring(with: range)
                    .replacingOccurrences(of: "\u{FFFC}", with: "")
                guard !rawChunk.isEmpty else { return }
                let isBold = fontHasBoldTrait(value)
                segments.append(StyledTextSegment(text: rawChunk, isBold: isBold))
            }

            return buildParagraphBlocks(from: segments, preserveBold: options.preserveBoldEmphasis)
        }
        return try assembleDocument(
            from: blocks,
            fallbackTitle: fallbackTitle,
            format: .rtf,
            options: options
        )
        #else
        throw ScriptImportError.unsupportedFormat
        #endif
    }

    #if canImport(AppKit)
    nonisolated private static func fontHasBoldTrait(_ value: Any?) -> Bool {
        guard let font = value as? NSFont else { return false }
        return font.fontDescriptor.symbolicTraits.contains(.bold)
    }
    #elseif canImport(UIKit)
    nonisolated private static func fontHasBoldTrait(_ value: Any?) -> Bool {
        guard let font = value as? UIFont else { return false }
        return font.fontDescriptor.symbolicTraits.contains(.traitBold)
    }
    #endif

    // MARK: - PowerPoint (.pptx)

    nonisolated static func parsePPTX(
        fromURL url: URL,
        fallbackTitle: String = "Imported Presentation"
    ) throws -> ImportedScriptDocument {
        let archive: ArchiveZipReader.FileArchive
        do {
            archive = try ArchiveZipReader.FileArchive(url: url)
        } catch let error as ArchiveZipError {
            throw mapZipError(error)
        }
        let budget = ArchiveDecodeBudget()
        return try parsePPTXEntries(archive.entries, fallbackTitle: fallbackTitle) { entry in
            try archive.extract(entry, maxUncompressedBytes: budget.maxEntryBytes, budget: budget)
        }
    }

    nonisolated static func parsePPTX(
        fromArchiveData data: Data,
        fallbackTitle: String = "Imported Presentation"
    ) throws -> ImportedScriptDocument {
        let entries: [ArchiveZipReader.Entry]
        do {
            entries = try ArchiveZipReader.listEntries(in: data)
        } catch let error as ArchiveZipError {
            throw mapZipError(error)
        }
        let budget = ArchiveDecodeBudget()
        return try parsePPTXEntries(entries, fallbackTitle: fallbackTitle) { entry in
            try ArchiveZipReader.extract(entry, from: data, maxUncompressedBytes: budget.maxEntryBytes, budget: budget)
        }
    }

    private nonisolated static func parsePPTXEntries(
        _ entries: [ArchiveZipReader.Entry],
        fallbackTitle: String,
        extractor: (ArchiveZipReader.Entry) throws -> Data
    ) throws -> ImportedScriptDocument {
        var entryByLowerPath: [String: ArchiveZipReader.Entry] = [:]
        for entry in entries {
            entryByLowerPath[entry.normalizedLowercasedName] = entry
        }

        // Preferred path: resolve exact slide order & slide->notesSlide pairing via presentation.xml + .rels
        var slidePairs: [(slideEntry: ArchiveZipReader.Entry?, notesEntry: ArchiveZipReader.Entry, slideNumber: Int)] = []

        if let presEntry = entryByLowerPath["ppt/presentation.xml"],
           let presRelsEntry = entryByLowerPath["ppt/_rels/presentation.xml.rels"],
           let presData = try? extractor(presEntry),
           let presRelsData = try? extractor(presRelsEntry) {
            let slideRelIDs = try PPTXPresentationSlideIDParser(data: presData).parse()
            let presRels = try OOXMLRelationshipsParser(data: presRelsData).parse()

            for (idx, relID) in slideRelIDs.enumerated() {
                guard let slideTarget = presRels[relID] else { continue }
                let slidePath = resolveOOXMLPath(baseDir: "ppt", target: slideTarget)
                let slideEntry = entryByLowerPath[slidePath.lowercased()]
                let slideFile = (slidePath as NSString).lastPathComponent
                let slideRelsPath = "ppt/slides/_rels/\(slideFile).rels"
                guard let slideRelsEntry = entryByLowerPath[slideRelsPath.lowercased()],
                      let slideRelsData = try? extractor(slideRelsEntry) else {
                    continue
                }
                let slideRels = try OOXMLRelationshipsParser(data: slideRelsData).parseByTypeSuffix("notesSlide")
                if let notesTarget = slideRels.first {
                    let notesPath = resolveOOXMLPath(baseDir: "ppt/slides", target: notesTarget)
                    if let notesEntry = entryByLowerPath[notesPath.lowercased()] {
                        slidePairs.append((slideEntry, notesEntry, idx + 1))
                    }
                }
            }
        }

        // Fallback path for minimal ZIPs (e.g. unit tests with notesSlides/ only)
        if slidePairs.isEmpty {
            let noteEntries = entries
                .filter { entry in
                    let lower = entry.normalizedLowercasedName
                    guard lower.hasPrefix("ppt/notesslides/") else { return false }
                    let filename = (lower as NSString).lastPathComponent
                    return filename.hasPrefix("notesslide") && filename.hasSuffix(".xml")
                }
                .sorted { lhs, rhs in
                    let n1 = extractDigits(from: (lhs.name as NSString).lastPathComponent) ?? 0
                    let n2 = extractDigits(from: (rhs.name as NSString).lastPathComponent) ?? 0
                    return n1 < n2
                }

            for (idx, noteEntry) in noteEntries.enumerated() {
                let slideNum = extractDigits(from: (noteEntry.name as NSString).lastPathComponent) ?? (idx + 1)
                let candidateSlide = entryByLowerPath["ppt/slides/slide\(slideNum).xml"]
                slidePairs.append((candidateSlide, noteEntry, slideNum))
            }
        }

        guard !slidePairs.isEmpty else {
            throw ScriptImportError.noNotesFound
        }

        var pages: [String] = []
        var pageTitles: [String] = []

        for pair in slidePairs {
            let xmlData: Data
            do {
                xmlData = try extractor(pair.notesEntry)
            } catch let error as ArchiveZipError {
                throw mapZipError(error)
            }
            let noteParser = PPTXNoteXMLParser(data: xmlData)
            let rawText = try noteParser.parse()
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            // Filter out empty slides and slides that only contain a slide number placeholder
            guard !trimmed.isEmpty, Int(trimmed) == nil else { continue }

            var title = "Slide \(pair.slideNumber)"
            if let slideEntry = pair.slideEntry,
               let slideData = try? extractor(slideEntry) {
                let titleParser = PPTXSlideTitleXMLParser(data: slideData)
                if let extractedTitle = try titleParser.parse(), !extractedTitle.isEmpty {
                    title = extractedTitle
                }
            }

            pages.append(trimmed)
            pageTitles.append(title)
        }

        guard !pages.isEmpty else {
            throw ScriptImportError.noNotesFound
        }

        return ImportedScriptDocument(
            title: fallbackTitle,
            pages: pages,
            pageTitles: pageTitles,
            format: .pptx,
            detectedHeadingCount: pages.count,
            suggestedPresetID: .keynoteLive
        )
    }

    // MARK: - Keynote (.key)

    nonisolated static func parseKeynote(
        fromURL url: URL,
        fallbackTitle: String = "Imported Keynote"
    ) throws -> ImportedScriptDocument {
        do {
            let slides = try KeynoteIWAReader.extractSlides(from: url)
            return buildKeynoteDocument(slides: slides, fallbackTitle: fallbackTitle)
        } catch let error as KeynoteIWAError {
            throw mapKeynoteError(error)
        }
    }

    nonisolated static func parseKeynote(
        fromArchiveData data: Data,
        fallbackTitle: String = "Imported Keynote"
    ) throws -> ImportedScriptDocument {
        do {
            let slides = try KeynoteIWAReader.extractSlides(fromArchiveData: data)
            return buildKeynoteDocument(slides: slides, fallbackTitle: fallbackTitle)
        } catch let error as KeynoteIWAError {
            throw mapKeynoteError(error)
        }
    }

    private nonisolated static func buildKeynoteDocument(
        slides: [KeynoteExtractedSlide],
        fallbackTitle: String
    ) -> ImportedScriptDocument {
        let pages = slides.map(\.notes)
        let pageTitles = slides.enumerated().map { idx, slide in
            if let title = slide.title, !title.isEmpty {
                return title
            }
            return "Slide \(idx + 1)"
        }
        return ImportedScriptDocument(
            title: fallbackTitle,
            pages: pages,
            pageTitles: pageTitles,
            format: .keynote,
            detectedHeadingCount: pages.count,
            suggestedPresetID: .keynoteLive
        )
    }

    // MARK: - Shared Block Assembler (Decouples DOCX/RTF/Web from Markdown Syntax)

    nonisolated static func assembleDocument(
        from blocks: [ImportedBlock],
        fallbackTitle: String,
        format: ScriptImportFormat,
        options: ScriptImportOptions
    ) throws -> ImportedScriptDocument {
        let assembled = try assemblePages(
            from: blocks,
            fallbackTitle: fallbackTitle,
            splitHeadings: options.splitMarkdownHeadings,
            maxHeadingLevel: options.headingSplitLevel.maxHeadingLevel,
            skipEmptyHeadingWrappers: false
        )
        return ImportedScriptDocument(
            title: fallbackTitle,
            pages: assembled.pages,
            pageTitles: assembled.pageTitles,
            format: format,
            detectedHeadingCount: assembled.detectedHeadingCount,
            suggestedPresetID: nil
        )
    }

    /// Format-agnostic heading-to-page assembler shared by Markdown, DOCX, RTF, and Web Article imports.
    /// When `skipEmptyHeadingWrappers` is `true`, consecutive qualifying headings with empty body
    /// (e.g. `<h2>Part 1</h2><h3>Subsection</h3>` when splitting on H1–H3) avoid emitting phantom
    /// heading-only pages.
    nonisolated static func assemblePages(
        from blocks: [ImportedBlock],
        fallbackTitle: String,
        splitHeadings: Bool,
        maxHeadingLevel: Int,
        skipEmptyHeadingWrappers: Bool = false
    ) throws -> AssembledScriptPages {
        let safeMaxLevel = max(1, min(6, maxHeadingLevel))
        let qualifyingCount = blocks.reduce(0) { acc, block in
            if case .heading(let level, _) = block, level <= safeMaxLevel {
                return acc + 1
            }
            return acc
        }

        if splitHeadings && qualifyingCount > 0 {
            var pages: [String] = []
            var pageTitles: [String] = []
            var currentTitle: String? = nil
            var currentBodyParts: [String] = []
            var hasSeenQualifyingHeading = false

            func flushSection(isFollowedByQualifyingHeading: Bool) {
                let body = currentBodyParts.joined(separator: "\n\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                currentBodyParts.removeAll(keepingCapacity: true)
                if let title = currentTitle {
                    if body.isEmpty && skipEmptyHeadingWrappers && isFollowedByQualifyingHeading {
                        return
                    }
                    pages.append(body.isEmpty ? title : body)
                    pageTitles.append(title)
                } else if !body.isEmpty {
                    pages.append(body)
                    pageTitles.append("Intro")
                }
            }

            for block in blocks {
                switch block {
                case .heading(let level, let title):
                    if level <= safeMaxLevel {
                        if hasSeenQualifyingHeading || !currentBodyParts.isEmpty {
                            flushSection(isFollowedByQualifyingHeading: true)
                        }
                        hasSeenQualifyingHeading = true
                        currentTitle = title
                    } else {
                        let hashes = String(repeating: "#", count: max(1, min(6, level)))
                        currentBodyParts.append("\(hashes) \(title)")
                    }
                case .paragraph(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        currentBodyParts.append(trimmed)
                    }
                }
            }
            flushSection(isFollowedByQualifyingHeading: false)

            guard !pages.isEmpty else {
                throw ScriptImportError.emptyDocument
            }
            return AssembledScriptPages(
                pages: pages,
                pageTitles: pageTitles,
                detectedHeadingCount: qualifyingCount
            )
        } else {
            var parts: [String] = []
            for block in blocks {
                switch block {
                case .heading(let level, let title):
                    let hashes = String(repeating: "#", count: max(1, min(6, level)))
                    parts.append("\(hashes) \(title)")
                case .paragraph(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        parts.append(trimmed)
                    }
                }
            }
            let combined = parts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !combined.isEmpty else {
                throw ScriptImportError.emptyDocument
            }
            return AssembledScriptPages(
                pages: [combined],
                pageTitles: [fallbackTitle],
                detectedHeadingCount: qualifyingCount
            )
        }
    }

    // MARK: - Bold Coalescing Helpers (Shared by DOCX, RTF & Web Articles)

    /// Coalesces adjacent bold runs (including single-space bridges `"bold" + " " + "bold"`),
    /// splits across line breaks, moves leading/trailing whitespace outside `**...**`,
    /// and avoids wrapping non-alphanumeric punctuation or `[stage cues]`.
    nonisolated static func formatCoalescedParagraph(
        from segments: [StyledTextSegment],
        preserveBold: Bool
    ) -> String {
        guard !segments.isEmpty else { return "" }
        if !preserveBold {
            var raw = ""
            raw.reserveCapacity(segments.reduce(0) { $0 + $1.text.count })
            for seg in segments {
                raw.append(normalizeNewlines(seg.text))
            }
            return raw
        }

        // Split segments across explicit newlines so `**...**` never spans across lines
        var lines: [[StyledTextSegment]] = [[]]
        for seg in segments {
            let normalized = normalizeNewlines(seg.text)
            let pieces = normalized.split(separator: "\n", omittingEmptySubsequences: false)
            for (i, piece) in pieces.enumerated() {
                if i > 0 {
                    lines.append([])
                }
                if !piece.isEmpty {
                    lines[lines.count - 1].append(StyledTextSegment(text: String(piece), isBold: seg.isBold))
                }
            }
        }

        let formattedLines = lines.map { formatCoalescedLine($0) }
        return formattedLines.joined(separator: "\n")
    }

    private nonisolated static func formatCoalescedLine(_ rawSegments: [StyledTextSegment]) -> String {
        guard !rawSegments.isEmpty else { return "" }

        // Step 1: Merge contiguous identical isBold runs in-place (`O(n)`, zero quadratic copying)
        var merged: [(text: String, isBold: Bool)] = []
        merged.reserveCapacity(rawSegments.count)
        for seg in rawSegments where !seg.text.isEmpty {
            if let lastIdx = merged.indices.last, merged[lastIdx].isBold == seg.isBold {
                merged[lastIdx].text.append(seg.text)
            } else {
                merged.append((text: seg.text, isBold: seg.isBold))
            }
        }

        // Step 2: Bridge single-space non-bold separators between two bold runs in-place (`O(n)`)
        var bridged: [(text: String, isBold: Bool)] = []
        bridged.reserveCapacity(merged.count)
        var i = 0
        while i < merged.count {
            if !merged[i].isBold,
               merged[i].text == " ",
               let prevIdx = bridged.indices.last, bridged[prevIdx].isBold,
               i + 1 < merged.count, merged[i + 1].isBold {
                bridged[prevIdx].text.append(" ")
                bridged[prevIdx].text.append(merged[i + 1].text)
                i += 2
            } else {
                if let prevIdx = bridged.indices.last, bridged[prevIdx].isBold == merged[i].isBold {
                    bridged[prevIdx].text.append(merged[i].text)
                } else {
                    bridged.append(merged[i])
                }
                i += 1
            }
        }

        // Step 3: Emit `**...**` with edge whitespace moved outside markers
        var output = ""
        output.reserveCapacity(bridged.reduce(0) { $0 + $1.text.count + ($1.isBold ? 4 : 0) })
        for seg in bridged {
            guard seg.isBold else {
                output.append(seg.text)
                continue
            }
            let leadingWS = String(seg.text.prefix(while: { $0.isWhitespace }))
            let trailingWS = String(seg.text.reversed().prefix(while: { $0.isWhitespace }).reversed())
            let innerStart = seg.text.index(seg.text.startIndex, offsetBy: leadingWS.count)
            let innerEnd = seg.text.index(seg.text.endIndex, offsetBy: -trailingWS.count)
            guard innerStart < innerEnd else {
                output.append(seg.text)
                continue
            }
            let inner = String(seg.text[innerStart..<innerEnd])

            let hasAlphanumeric = inner.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
            let isPureBracketCue = inner.hasPrefix("[") && inner.hasSuffix("]")
            if !hasAlphanumeric || isPureBracketCue || inner.contains("**") {
                output.append(seg.text)
            } else {
                output.append(leadingWS)
                output.append("**")
                output.append(inner)
                output.append("**")
                output.append(trailingWS)
            }
        }
        return output
    }

    private nonisolated static func buildParagraphBlocks(
        from segments: [StyledTextSegment],
        preserveBold: Bool
    ) -> [ImportedBlock] {
        // Split flat styled segments into paragraphs on `\n`
        var paragraphs: [[StyledTextSegment]] = [[]]
        for seg in segments {
            let normalized = normalizeNewlines(seg.text)
            let parts = normalized.split(separator: "\n", omittingEmptySubsequences: false)
            for (idx, part) in parts.enumerated() {
                if idx > 0 {
                    paragraphs.append([])
                }
                if !part.isEmpty {
                    paragraphs[paragraphs.count - 1].append(StyledTextSegment(text: String(part), isBold: seg.isBold))
                }
            }
        }

        var blocks: [ImportedBlock] = []
        for paraSegments in paragraphs {
            let formatted = formatCoalescedParagraph(from: paraSegments, preserveBold: preserveBold)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !formatted.isEmpty {
                blocks.append(.paragraph(formatted))
            }
        }
        return blocks
    }

    // MARK: - Markdown Syntax Helpers

    private nonisolated static func normalizeNewlines(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
    }

    private nonisolated static func stripYAMLFrontmatter(_ text: String) -> (title: String?, body: String) {
        let lines = text.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else {
            return (nil, text)
        }
        var closingIdx: Int? = nil
        for i in 1..<min(lines.count, 100) {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            if t == "---" || t == "..." {
                closingIdx = i
                break
            }
        }
        guard let end = closingIdx else {
            return (nil, text)
        }
        var extractedTitle: String? = nil
        for i in 1..<end {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("title:") {
                var value = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                if (value.hasPrefix("\"") && value.hasSuffix("\"")) || (value.hasPrefix("'") && value.hasSuffix("'")) {
                    if value.count >= 2 {
                        value = String(value.dropFirst().dropLast())
                    }
                }
                if !value.isEmpty {
                    extractedTitle = value
                }
            }
        }
        let remainder = lines[(end + 1)...].joined(separator: "\n")
        return (extractedTitle, remainder)
    }

    private nonisolated static func stripHTMLComments(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var cursor = text.startIndex
        while let openRange = text.range(of: "<!--", range: cursor..<text.endIndex) {
            result.append(contentsOf: text[cursor..<openRange.lowerBound])
            if let closeRange = text.range(of: "-->", range: openRange.upperBound..<text.endIndex) {
                cursor = closeRange.upperBound
            } else {
                cursor = text.endIndex
                break
            }
        }
        result.append(contentsOf: text[cursor..<text.endIndex])
        return result
    }

    private nonisolated static func parseOpeningFence(_ trimmed: String) -> (Character, Int)? {
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let count = trimmed.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        // Backtick info strings cannot contain backticks per CommonMark
        if first == "`", trimmed.dropFirst(count).contains("`") { return nil }
        return (first, count)
    }

    private nonisolated static func isClosingFence(_ trimmed: String, char: Character, minCount: Int) -> Bool {
        let count = trimmed.prefix(while: { $0 == char }).count
        guard count >= minCount else { return false }
        return trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces).isEmpty
    }

    private nonisolated static func isBase64ImageReferenceDefinition(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["), let colonRange = trimmed.range(of: "]:") else { return false }
        let rhs = trimmed[colonRange.upperBound...].trimmingCharacters(in: .whitespaces)
        let unwrapped = rhs.hasPrefix("<") ? String(rhs.dropFirst()) : rhs
        return unwrapped.lowercased().hasPrefix("data:image/")
    }

    /// CommonMark ATX heading: up to 3 leading spaces, 1–6 `#`, required space/tab,
    /// optional closing `#` sequence *only* when preceded by space/tab (so `# Intro to C#` keeps `C#`).
    private nonisolated static func parseATXHeading(_ line: String) -> (level: Int, title: String)? {
        let leadingSpaces = line.prefix(while: { $0 == " " }).count
        guard leadingSpaces <= 3 else { return nil }
        let afterSpaces = line.dropFirst(leadingSpaces)
        let hashCount = afterSpaces.prefix(while: { $0 == "#" }).count
        guard hashCount >= 1 && hashCount <= 6 else { return nil }
        let afterHashes = afterSpaces.dropFirst(hashCount)
        guard let firstAfter = afterHashes.first, firstAfter == " " || firstAfter == "\t" else {
            return nil
        }
        var title = String(afterHashes).trimmingCharacters(in: .whitespaces)
        // Strip optional CommonMark closing hashes preceded by whitespace
        if title.hasSuffix("#") {
            let withoutTrailingHashes = title.reversed().drop(while: { $0 == "#" })
            let candidate = String(withoutTrailingHashes.reversed())
            if candidate.isEmpty {
                title = ""
            } else if let lastChar = candidate.last, lastChar == " " || lastChar == "\t" {
                title = candidate.trimmingCharacters(in: .whitespaces)
            }
        }
        guard !title.isEmpty else { return nil }
        return (hashCount, title)
    }

    private nonisolated static func parseSetextUnderline(_ line: String) -> Int? {
        let leadingSpaces = line.prefix(while: { $0 == " " }).count
        guard leadingSpaces <= 3 else { return nil }
        let trimmed = line.dropFirst(leadingSpaces).trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2 else { return nil }
        if trimmed.allSatisfy({ $0 == "=" }) { return 1 }
        if trimmed.allSatisfy({ $0 == "-" }) { return 2 }
        return nil
    }

    private nonisolated static func isHorizontalRule(_ line: String) -> Bool {
        let leadingSpaces = line.prefix(while: { $0 == " " }).count
        guard leadingSpaces <= 3 else { return false }
        let compact = line.dropFirst(leadingSpaces).filter { $0 != " " && $0 != "\t" }
        guard compact.count >= 3, let first = compact.first,
              first == "-" || first == "*" || first == "_" else {
            return false
        }
        return compact.allSatisfy { $0 == first }
    }

    private nonisolated static func cleanMarkdownHeadingTitle(_ raw: String) -> String {
        var cleaned = normalizeMarkdownInline(raw, preserveBold: false)
        cleaned = cleaned.replacingOccurrences(of: "**", with: "")
        cleaned = cleaned.replacingOccurrences(of: "__", with: "")
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func normalizeMarkdownLine(_ rawLine: String, preserveBold: Bool) -> String {
        // Single-pass blockquote prefix stripping (`> `), avoiding O(n²) repeated String copies.
        var slice = rawLine[...]
        while let first = slice.first, first == " " || first == "\t" || first == ">" {
            if first == ">" {
                slice = slice.dropFirst()
            } else {
                let nextNonSpace = slice.drop(while: { $0 == " " || $0 == "\t" })
                if nextNonSpace.first == ">" {
                    slice = nextNonSpace.dropFirst()
                } else {
                    slice = nextNonSpace
                    break
                }
            }
        }
        var line = String(slice).trimmingCharacters(in: .whitespaces)
        // Strip task-list checkbox prefixes (`- [ ] `, `- [x] `, `* [X] `)
        let taskPrefixes = ["- [ ] ", "- [x] ", "- [X] ", "* [ ] ", "* [x] ", "* [X] ", "+ [ ] ", "+ [x] ", "+ [X] "]
        for prefix in taskPrefixes where line.hasPrefix(prefix) {
            line = String(line.dropFirst(prefix.count))
            break
        }
        // Strip unordered list marker (`- `, `* `, `+ `)
        if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ") {
            line = String(line.dropFirst(2))
        } else {
            // Strip ordered list marker (`1. ` or `1) `) unless escaped (`1\. `)
            let digits = line.prefix(while: { $0.isNumber })
            if !digits.isEmpty && digits.count <= 9 {
                let rest = line.dropFirst(digits.count)
                if rest.hasPrefix(". ") || rest.hasPrefix(") ") {
                    line = String(rest.dropFirst(2))
                }
            }
        }
        return normalizeMarkdownInline(line, preserveBold: preserveBold)
    }

    private nonisolated static func normalizeMarkdownInline(_ input: String, preserveBold: Bool) -> String {
        guard !input.isEmpty else { return "" }

        // Protect CommonMark backslash escapes (`\*`, `\_`, `\#`, `\[`, `\]`, `` \` ``, `\\`, `\.`)
        var escapedChars: [Character] = []
        var protected = ""
        protected.reserveCapacity(input.count)
        let chars = Array(input)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\", i + 1 < chars.count,
               "*_#[]`\\.!-~()".contains(chars[i + 1]) {
                let tokenIndex = escapedChars.count
                escapedChars.append(chars[i + 1])
                protected.append("\u{E000}\(tokenIndex)\u{E001}")
                i += 2
            } else {
                protected.append(chars[i])
                i += 1
            }
        }

        var text = protected

        // Strip Markdown images: ![alt](url)
        text = stripMarkdownImages(text)

        // Convert Markdown links [label](url) -> label (strictly requires `](` so `[stage cues]` stay intact)
        text = unwrapMarkdownLinks(text)

        // Handle lightweight inline HTML tags
        text = normalizeInlineHTML(text, preserveBold: preserveBold)

        // Strip inline code backticks (`code` -> code)
        text = stripInlineBackticks(text)

        // Normalize __bold__ -> **bold** (or strip both when preserveBold == false)
        text = normalizeUnderscoreBold(text, preserveBold: preserveBold)
        if !preserveBold {
            text = text.replacingOccurrences(of: "**", with: "")
        }

        // Strip single *italic* (preserving `**bold**`) and non-intraword _italic_ (preserving `snake_case`)
        text = stripSingleAsteriskItalic(text)
        text = stripNonIntrawordUnderscoreItalic(text)

        // Single-pass O(n) restoration of protected escaped characters (avoids O(n²) replacingOccurrences loop)
        if !escapedChars.isEmpty {
            text = restoreEscapedTokens(text, escapedChars: escapedChars)
        }

        return text.trimmingCharacters(in: .whitespaces)
    }

    private nonisolated static func restoreEscapedTokens(_ text: String, escapedChars: [Character]) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var cursor = text.startIndex
        while let start = text[cursor...].firstIndex(of: "\u{E000}") {
            out.append(contentsOf: text[cursor..<start])
            let afterStart = text.index(after: start)
            // Bound digit scan to at most 10 ASCII digits so untrusted `\u{E000}` floods stay O(n) (`SEC-B4`).
            var scan = afterStart
            var digitCount = 0
            while scan < text.endIndex && digitCount < 10 {
                let ch = text[scan]
                if ch >= "0" && ch <= "9" {
                    digitCount += 1
                    scan = text.index(after: scan)
                } else {
                    break
                }
            }
            if digitCount > 0,
               scan < text.endIndex,
               text[scan] == "\u{E001}",
               let idx = Int(text[afterStart..<scan]),
               escapedChars.indices.contains(idx) {
                out.append(escapedChars[idx])
                cursor = text.index(after: scan)
            } else {
                out.append("\u{E000}")
                cursor = afterStart
            }
        }
        out.append(contentsOf: text[cursor..<text.endIndex])
        return out
    }

    private nonisolated static func stripMarkdownImages(_ text: String) -> String {
        guard text.contains("![") else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        var cursor = text.startIndex
        while let imgStart = text.range(of: "![", range: cursor..<text.endIndex) {
            guard let mid = text.range(of: "](", range: imgStart.upperBound..<text.endIndex),
                  let closeParen = text[mid.upperBound...].firstIndex(of: ")") else {
                // No further valid `](...)` exists in the remainder -> O(n) early exit
                result.append(contentsOf: text[cursor..<text.endIndex])
                return result
            }
            result.append(contentsOf: text[cursor..<imgStart.lowerBound])
            cursor = text.index(after: closeParen)
        }
        result.append(contentsOf: text[cursor..<text.endIndex])
        return result
    }

    private nonisolated static func unwrapMarkdownLinks(_ text: String) -> String {
        guard text.contains("](") else { return text }
        var result = ""
        result.reserveCapacity(text.count)
        var cursor = text.startIndex
        while let openBracket = text[cursor...].firstIndex(of: "[") {
            let afterOpen = text.index(after: openBracket)
            guard let closeBracket = text[afterOpen...].firstIndex(of: "]") else {
                // No remaining `]` anywhere -> O(n) early exit
                result.append(contentsOf: text[cursor..<text.endIndex])
                return result
            }
            let afterClose = text.index(after: closeBracket)
            if afterClose < text.endIndex && text[afterClose] == "(" {
                let urlStart = text.index(after: afterClose)
                if let closeParen = text[urlStart...].firstIndex(of: ")") {
                    result.append(contentsOf: text[cursor..<openBracket])
                    result.append(contentsOf: text[afterOpen..<closeBracket])
                    cursor = text.index(after: closeParen)
                    continue
                } else {
                    result.append(contentsOf: text[cursor..<text.endIndex])
                    return result
                }
            }
            // No `[` between `openBracket` and `closeBracket` can pair with `closeBracket` to form `[...](...)`.
            // Advancing directly past `closeBracket` guarantees strict O(n) complexity (`SEC-B4`).
            result.append(contentsOf: text[cursor..<afterClose])
            cursor = afterClose
        }
        result.append(contentsOf: text[cursor..<text.endIndex])
        return result
    }

    private nonisolated static func normalizeInlineHTML(_ input: String, preserveBold: Bool) -> String {
        guard input.contains("<") else { return input }
        var text = input
        let brReplacements = ["<br>", "<br/>", "<br />", "<BR>", "<BR/>", "<BR />"]
        for tag in brReplacements {
            text = text.replacingOccurrences(of: tag, with: "\n")
        }
        let boldTags = ["<strong>", "</strong>", "<b>", "</b>", "<STRONG>", "</STRONG>", "<B>", "</B>"]
        for tag in boldTags {
            text = text.replacingOccurrences(of: tag, with: preserveBold ? "**" : "")
        }
        let strippedTags = [
            "<aside>", "</aside>", "<u>", "</u>", "<mark>", "</mark>",
            "<em>", "</em>", "<i>", "</i>", "<span>", "</span>",
            "<del>", "</del>", "<s>", "</s>"
        ]
        for tag in strippedTags {
            text = text.replacingOccurrences(of: tag, with: "")
        }
        return text
    }

    private nonisolated static func stripInlineBackticks(_ text: String) -> String {
        guard text.contains("`") else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            if chars[i] == "`" {
                var close = i + 1
                while close < chars.count && chars[close] != "`" {
                    close += 1
                }
                if close < chars.count {
                    out.append(contentsOf: chars[(i + 1)..<close])
                    i = close + 1
                    continue
                } else {
                    // Unmatched trailing backtick -> emit rest in O(n)
                    out.append(contentsOf: chars[i..<chars.count])
                    return out
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    private nonisolated static func normalizeUnderscoreBold(_ text: String, preserveBold: Bool) -> String {
        guard text.contains("__") else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            if i + 1 < chars.count && chars[i] == "_" && chars[i + 1] == "_" {
                let prevIsWord = i > 0 && isWordChar(chars[i - 1])
                let nextIsSpace = i + 2 >= chars.count || chars[i + 2].isWhitespace
                if !prevIsWord && !nextIsSpace {
                    // Find matching `__`
                    var close = i + 2
                    var found: Int? = nil
                    while close + 1 < chars.count {
                        if chars[close] == "_" && chars[close + 1] == "_" {
                            let beforeCloseSpace = chars[close - 1].isWhitespace
                            let afterCloseWord = close + 2 < chars.count && isWordChar(chars[close + 2])
                            if !beforeCloseSpace && !afterCloseWord {
                                found = close
                                break
                            }
                        }
                        close += 1
                    }
                    if let closeIdx = found {
                        if preserveBold { out.append("**") }
                        out.append(contentsOf: chars[(i + 2)..<closeIdx])
                        if preserveBold { out.append("**") }
                        i = closeIdx + 2
                        continue
                    } else {
                        // No valid closing `__` exists in remainder -> O(n) early exit
                        out.append(contentsOf: chars[i..<chars.count])
                        return out
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    private nonisolated static func stripSingleAsteriskItalic(_ text: String) -> String {
        guard text.contains("*") else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            // Preserve `**` intact
            if chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "*" {
                out.append("**")
                i += 2
                continue
            }
            if chars[i] == "*" {
                let nextValid = i + 1 < chars.count && !chars[i + 1].isWhitespace && chars[i + 1] != "*"
                if nextValid {
                    var close = i + 1
                    var found: Int? = nil
                    while close < chars.count {
                        if chars[close] == "*" {
                            let isDouble = (close + 1 < chars.count && chars[close + 1] == "*")
                            if isDouble {
                                close += 2
                                continue
                            }
                            if !chars[close - 1].isWhitespace {
                                found = close
                                break
                            }
                        }
                        close += 1
                    }
                    if let closeIdx = found {
                        out.append(contentsOf: chars[(i + 1)..<closeIdx])
                        i = closeIdx + 1
                        continue
                    } else {
                        // No valid closing `*` exists in remainder -> O(n) early exit
                        out.append(contentsOf: chars[i..<chars.count])
                        return out
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    private nonisolated static func stripNonIntrawordUnderscoreItalic(_ text: String) -> String {
        guard text.contains("_") else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            if chars[i] == "_" {
                let prevIsWord = i > 0 && isWordChar(chars[i - 1])
                let nextValid = i + 1 < chars.count && !chars[i + 1].isWhitespace && chars[i + 1] != "_"
                if !prevIsWord && nextValid {
                    var close = i + 1
                    var found: Int? = nil
                    while close < chars.count {
                        if chars[close] == "_" {
                            let afterIsWord = close + 1 < chars.count && isWordChar(chars[close + 1])
                            if !chars[close - 1].isWhitespace && !afterIsWord {
                                found = close
                                break
                            }
                        }
                        close += 1
                    }
                    if let closeIdx = found {
                        out.append(contentsOf: chars[(i + 1)..<closeIdx])
                        i = closeIdx + 1
                        continue
                    } else {
                        // No valid closing `_` exists in remainder -> O(n) early exit
                        out.append(contentsOf: chars[i..<chars.count])
                        return out
                    }
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    private nonisolated static func isWordChar(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber
    }

    // MARK: - OOXML & Error Utilities

    private nonisolated static func extractDigits(from string: String) -> Int? {
        let digits = string.filter(\.isNumber)
        return Int(digits)
    }

    private nonisolated static func resolveOOXMLPath(baseDir: String, target: String) -> String {
        let cleanedTarget = target.replacingOccurrences(of: "\\", with: "/")
        if cleanedTarget.hasPrefix("/") {
            return String(cleanedTarget.dropFirst())
        }
        var parts = baseDir.split(separator: "/").map(String.init)
        for segment in cleanedTarget.split(separator: "/") {
            if segment == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else if segment != "." {
                parts.append(String(segment))
            }
        }
        return parts.joined(separator: "/")
    }

    private nonisolated static func mapZipError(_ error: ArchiveZipError) -> ScriptImportError {
        switch error {
        case .encryptedArchive:
            return .encryptedFile("This file is password-protected. Remove the password before importing.")
        case .sizeLimitExceeded(let detail):
            return .sizeLimitExceeded(detail)
        case .corruptArchive(let detail), .ioFailure(let detail):
            return .extractionFailed(detail)
        case .unsupportedCompressionMethod(let method):
            return .extractionFailed("Unsupported ZIP compression method (\(method)).")
        }
    }

    private nonisolated static func mapKeynoteError(_ error: KeynoteIWAError) -> ScriptImportError {
        switch error {
        case .encryptedArchive:
            return .encryptedFile(error.localizedDescription)
        case .unsupportedLegacyFormat(let detail):
            return .unsupportedLegacyFormat(detail)
        case .noNotesFound:
            return .noNotesFound
        case .sizeLimitExceeded(let detail):
            return .sizeLimitExceeded(detail)
        case .corruptArchive(let detail):
            return .extractionFailed(detail)
        }
    }
}

// MARK: - DOCX XML Parsers (Hardened, Namespace-Agnostic, Nested Paragraph Stack)

private final class DOCXStylesXMLParser: HardenedXMLParserDelegate {
    private let data: Data
    private nonisolated(unsafe) var currentStyleID: String?
    private nonisolated(unsafe) var styleNameByID: [String: String] = [:]
    private nonisolated(unsafe) var basedOnByID: [String: String] = [:]
    private nonisolated(unsafe) var outlineLevelByID: [String: Int] = [:]

    @available(*, unavailable)
    nonisolated override init() {
        self.data = Data()
        super.init()
    }

    nonisolated init(data: Data) {
        self.data = data
        super.init()
    }

    nonisolated func parse() throws -> [String: Int] {
        let parser = XMLParser.makeHardened(data: data)
        parser.delegate = self
        parser.parse()
        if abortedForSecurity {
            throw ScriptImportError.extractionFailed("Word styles failed XML security validation.")
        }

        var memo: [String: Int?] = [:]
        var resolved: [String: Int] = [:]
        for styleID in Set(styleNameByID.keys).union(outlineLevelByID.keys).union(basedOnByID.keys) {
            if let level = resolveHeadingLevel(for: styleID, memo: &memo) {
                resolved[styleID] = level
            }
        }
        return resolved
    }

    private nonisolated func resolveHeadingLevel(for startStyleID: String, memo: inout [String: Int?]) -> Int? {
        if let cached = memo[startStyleID] {
            return cached
        }
        var visited = Set<String>()
        var chain: [String] = []
        var current: String? = startStyleID
        var found: Int? = nil
        var depth = 0
        let maxDepth = 64

        while let styleID = current, depth < maxDepth {
            depth += 1
            if let cached = memo[styleID] {
                found = cached
                break
            }
            if !visited.insert(styleID).inserted {
                break
            }
            chain.append(styleID)

            if let outline = outlineLevelByID[styleID] {
                found = min(6, max(1, outline + 1))
                break
            }
            if let name = styleNameByID[styleID], let byName = Self.headingLevelFromStyleName(name) {
                found = byName
                break
            }
            if let byID = Self.headingLevelFromStyleName(styleID) {
                found = byID
                break
            }
            current = basedOnByID[styleID]
        }

        for id in chain {
            memo[id] = found
        }
        return found
    }

    nonisolated static func headingLevelFromStyleName(_ raw: String) -> Int? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "title" { return 1 }
        if lower.hasPrefix("heading") {
            let suffix = lower.dropFirst("heading".count).trimmingCharacters(in: .whitespaces)
            if let num = Int(suffix), num >= 1 && num <= 6 {
                return num
            }
        }
        return nil
    }

    nonisolated func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        let local = localElementName(elementName)
        switch local {
        case "style":
            currentStyleID = attributeValue(attributes, localName: "styleId")
        case "name":
            if let id = currentStyleID, let val = attributeValue(attributes, localName: "val") {
                styleNameByID[id] = val
            }
        case "basedOn":
            if let id = currentStyleID, let val = attributeValue(attributes, localName: "val") {
                basedOnByID[id] = val
            }
        case "outlineLvl":
            if let id = currentStyleID,
               let val = attributeValue(attributes, localName: "val"),
               let lvl = Int(val), lvl >= 0 && lvl <= 5 {
                outlineLevelByID[id] = lvl
            }
        default:
            break
        }
    }

    nonisolated func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?
    ) {
        if localElementName(elementName) == "style" {
            currentStyleID = nil
        }
    }
}

private final class DOCXDocumentXMLParser: HardenedXMLParserDelegate {
    private struct ParagraphState {
        var headingLevel: Int? = nil
        var defaultBold = false
        var segments: [StyledTextSegment] = []
    }

    private let data: Data
    private let styleHeadingLevels: [String: Int]
    private let preserveBoldEmphasis: Bool

    private nonisolated(unsafe) var blocks: [ImportedBlock] = []
    private nonisolated(unsafe) var paragraphStack: [ParagraphState] = []
    private nonisolated(unsafe) var insidePPr = false
    private nonisolated(unsafe) var insidePPrRPr = false
    private nonisolated(unsafe) var insideRun = false
    private nonisolated(unsafe) var insideRunRPr = false
    private nonisolated(unsafe) var runBoldOverride: Bool? = nil
    private nonisolated(unsafe) var insideText = false
    private nonisolated(unsafe) var currentTextBuffer = ""
    private nonisolated(unsafe) var skipDepth = 0

    @available(*, unavailable)
    nonisolated override init() {
        self.data = Data()
        self.styleHeadingLevels = [:]
        self.preserveBoldEmphasis = true
        super.init()
    }

    nonisolated init(
        data: Data,
        styleHeadingLevels: [String: Int],
        preserveBoldEmphasis: Bool
    ) {
        self.data = data
        self.styleHeadingLevels = styleHeadingLevels
        self.preserveBoldEmphasis = preserveBoldEmphasis
        super.init()
    }

    nonisolated func parse() throws -> [ImportedBlock] {
        let parser = XMLParser.makeHardened(data: data)
        parser.delegate = self
        parser.parse()
        if abortedForSecurity {
            throw ScriptImportError.extractionFailed("Word document failed XML security validation.")
        }
        return blocks
    }

    private nonisolated func parseBoldToggle(_ attributes: [String: String]) -> Bool {
        guard let rawVal = attributeValue(attributes, localName: "val")?.lowercased() else {
            return true
        }
        return !(rawVal == "0" || rawVal == "false" || rawVal == "off" || rawVal == "none")
    }

    nonisolated func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        let local = localElementName(elementName)

        if local == "del" || local == "moveFrom" || local == "instrText" || local == "fldData" || local == "Fallback" {
            skipDepth += 1
            return
        }
        guard skipDepth == 0 else { return }

        switch local {
        case "p":
            paragraphStack.append(ParagraphState())
        case "pPr":
            if !paragraphStack.isEmpty {
                insidePPr = true
            }
        case "pStyle":
            if insidePPr, !paragraphStack.isEmpty,
               let val = attributeValue(attributes, localName: "val") {
                if let lvl = styleHeadingLevels[val] ?? DOCXStylesXMLParser.headingLevelFromStyleName(val) {
                    paragraphStack[paragraphStack.count - 1].headingLevel = lvl
                }
            }
        case "outlineLvl":
            if insidePPr, !paragraphStack.isEmpty,
               let val = attributeValue(attributes, localName: "val"),
               let lvl = Int(val), lvl >= 0 && lvl <= 5 {
                paragraphStack[paragraphStack.count - 1].headingLevel = lvl + 1
            }
        case "rPr":
            if insideRun {
                insideRunRPr = true
            } else if insidePPr {
                insidePPrRPr = true
            }
        case "b", "bCs":
            let enabled = parseBoldToggle(attributes)
            if insideRunRPr {
                runBoldOverride = enabled
            } else if insidePPrRPr, !paragraphStack.isEmpty {
                paragraphStack[paragraphStack.count - 1].defaultBold = enabled
            }
        case "r":
            if !paragraphStack.isEmpty {
                insideRun = true
                runBoldOverride = nil
            }
        case "t":
            if insideRun {
                insideText = true
                currentTextBuffer = ""
            }
        case "tab":
            if insideRun, !paragraphStack.isEmpty {
                paragraphStack[paragraphStack.count - 1].segments.append(
                    StyledTextSegment(text: " ", isBold: false)
                )
            }
        case "br", "cr":
            if insideRun, !paragraphStack.isEmpty {
                paragraphStack[paragraphStack.count - 1].segments.append(
                    StyledTextSegment(text: "\n", isBold: false)
                )
            }
        default:
            break
        }
    }

    nonisolated func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard skipDepth == 0, insideText else { return }
        guard recordScalars(string, parser: parser) else { return }
        currentTextBuffer.append(string)
    }

    nonisolated func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?
    ) {
        let local = localElementName(elementName)

        if local == "del" || local == "moveFrom" || local == "instrText" || local == "fldData" || local == "Fallback" {
            skipDepth = max(0, skipDepth - 1)
            return
        }
        guard skipDepth == 0 else { return }

        switch local {
        case "t":
            if insideText, !paragraphStack.isEmpty, !currentTextBuffer.isEmpty {
                let effectiveBold = runBoldOverride ?? paragraphStack[paragraphStack.count - 1].defaultBold
                paragraphStack[paragraphStack.count - 1].segments.append(
                    StyledTextSegment(text: currentTextBuffer, isBold: effectiveBold)
                )
            }
            insideText = false
            currentTextBuffer = ""
        case "rPr":
            insideRunRPr = false
            insidePPrRPr = false
        case "r":
            insideRun = false
            runBoldOverride = nil
        case "pPr":
            insidePPr = false
            insidePPrRPr = false
        case "p":
            guard let finished = paragraphStack.popLast() else { return }
            if let headingLevel = finished.headingLevel {
                let rawHeading = finished.segments.map(\.text).joined()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawHeading.isEmpty {
                    blocks.append(.heading(level: headingLevel, title: rawHeading))
                }
            } else {
                let formatted = ScriptImporter.formatCoalescedParagraph(
                    from: finished.segments,
                    preserveBold: preserveBoldEmphasis
                ).trimmingCharacters(in: .whitespacesAndNewlines)
                if !formatted.isEmpty {
                    blocks.append(.paragraph(formatted))
                }
            }
        default:
            break
        }
    }
}

// MARK: - PPTX XML Parsers (Hardened)

private final class PPTXPresentationSlideIDParser: HardenedXMLParserDelegate {
    private let data: Data
    private nonisolated(unsafe) var relIDs: [String] = []

    @available(*, unavailable)
    nonisolated override init() {
        self.data = Data()
        super.init()
    }

    nonisolated init(data: Data) {
        self.data = data
        super.init()
    }

    nonisolated func parse() throws -> [String] {
        let parser = XMLParser.makeHardened(data: data)
        parser.delegate = self
        parser.parse()
        if abortedForSecurity {
            throw ScriptImportError.extractionFailed("PowerPoint presentation manifest failed XML security validation.")
        }
        return relIDs
    }

    nonisolated func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        guard localElementName(elementName) == "sldId" else { return }
        // OOXML `<p:sldId id="256" r:id="rId2"/>` carries both a numeric `id` and a namespaced
        // relationship `r:id`. Always read the namespaced relationship attribute, never unprefixed `id`.
        if let relID = attributes["r:id"] ?? attributes.first(where: { $0.key.hasSuffix(":id") })?.value,
           !relID.isEmpty {
            relIDs.append(relID)
        }
    }
}

private final class OOXMLRelationshipsParser: HardenedXMLParserDelegate {
    private let data: Data
    private nonisolated(unsafe) var targetByID: [String: String] = [:]
    private nonisolated(unsafe) var targetsWithTypes: [(type: String, target: String)] = []

    @available(*, unavailable)
    nonisolated override init() {
        self.data = Data()
        super.init()
    }

    nonisolated init(data: Data) {
        self.data = data
        super.init()
    }

    nonisolated func parse() throws -> [String: String] {
        let parser = XMLParser.makeHardened(data: data)
        parser.delegate = self
        parser.parse()
        if abortedForSecurity {
            throw ScriptImportError.extractionFailed("OOXML relationships failed XML security validation.")
        }
        return targetByID
    }

    nonisolated func parseByTypeSuffix(_ suffix: String) throws -> [String] {
        let parser = XMLParser.makeHardened(data: data)
        parser.delegate = self
        parser.parse()
        if abortedForSecurity {
            throw ScriptImportError.extractionFailed("OOXML relationships failed XML security validation.")
        }
        let lowerSuffix = suffix.lowercased()
        return targetsWithTypes.compactMap { entry in
            entry.type.lowercased().hasSuffix(lowerSuffix) ? entry.target : nil
        }
    }

    nonisolated func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        guard localElementName(elementName) == "Relationship" else { return }
        if let id = attributes["Id"], let target = attributes["Target"] {
            targetByID[id] = target
            targetsWithTypes.append((attributes["Type"] ?? "", target))
        }
    }
}

private final class PPTXNoteXMLParser: HardenedXMLParserDelegate {
    private let data: Data
    private nonisolated(unsafe) var paragraphs: [String] = []
    private nonisolated(unsafe) var currentParagraph = ""
    private nonisolated(unsafe) var currentText = ""
    private nonisolated(unsafe) var insideBody = false
    private nonisolated(unsafe) var insideTextRun = false
    private nonisolated(unsafe) var insideParagraph = false
    private nonisolated(unsafe) var skipPlaceholder = false

    @available(*, unavailable)
    nonisolated override init() {
        self.data = Data()
        super.init()
    }

    nonisolated init(data: Data) {
        self.data = data
        super.init()
    }

    nonisolated func parse() throws -> String {
        let parser = XMLParser.makeHardened(data: data)
        parser.delegate = self
        parser.parse()
        if abortedForSecurity {
            throw ScriptImportError.extractionFailed("PowerPoint notes failed XML security validation.")
        }
        return paragraphs.joined(separator: "\n")
    }

    nonisolated func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        let local = localElementName(elementName)
        switch local {
        case "sp":
            skipPlaceholder = false
        case "ph":
            let type = attributes["type"] ?? ""
            if type == "sldNum" || type == "sldImg" || type == "dt" || type == "hdr" || type == "ftr" {
                skipPlaceholder = true
            }
        case "txBody":
            insideBody = true
        case "p":
            if insideBody && !skipPlaceholder {
                insideParagraph = true
                currentParagraph = ""
            }
        case "t":
            if insideParagraph && !skipPlaceholder {
                insideTextRun = true
                currentText = ""
            }
        case "br":
            if insideParagraph && !skipPlaceholder {
                currentParagraph.append("\n")
            }
        default:
            break
        }
    }

    nonisolated func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard insideTextRun && !skipPlaceholder else { return }
        guard recordScalars(string, parser: parser) else { return }
        currentText.append(string)
    }

    nonisolated func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?
    ) {
        let local = localElementName(elementName)
        switch local {
        case "t":
            if insideTextRun && !skipPlaceholder {
                currentParagraph.append(currentText)
            }
            insideTextRun = false
        case "p":
            if insideParagraph && !skipPlaceholder {
                let trimmed = currentParagraph.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    paragraphs.append(trimmed)
                }
            }
            insideParagraph = false
        case "txBody":
            insideBody = false
        case "sp":
            skipPlaceholder = false
        default:
            break
        }
    }
}

private final class PPTXSlideTitleXMLParser: HardenedXMLParserDelegate {
    private let data: Data
    private nonisolated(unsafe) var isTitleShape = false
    private nonisolated(unsafe) var insideText = false
    private nonisolated(unsafe) var titleParts: [String] = []
    private nonisolated(unsafe) var currentText = ""

    @available(*, unavailable)
    nonisolated override init() {
        self.data = Data()
        super.init()
    }

    nonisolated init(data: Data) {
        self.data = data
        super.init()
    }

    nonisolated func parse() throws -> String? {
        let parser = XMLParser.makeHardened(data: data)
        parser.delegate = self
        parser.parse()
        if abortedForSecurity {
            throw ScriptImportError.extractionFailed("PowerPoint slide title failed XML security validation.")
        }
        let joined = titleParts.joined(separator: " ")
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    nonisolated func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?,
        attributes: [String: String]
    ) {
        let local = localElementName(elementName)
        switch local {
        case "sp":
            isTitleShape = false
        case "ph":
            let type = attributes["type"] ?? ""
            if type == "title" || type == "ctrTitle" {
                isTitleShape = true
            }
        case "t":
            if isTitleShape {
                insideText = true
                currentText = ""
            }
        default:
            break
        }
    }

    nonisolated func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard insideText && isTitleShape else { return }
        guard recordScalars(string, parser: parser) else { return }
        currentText.append(string)
    }

    nonisolated func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName: String?
    ) {
        let local = localElementName(elementName)
        switch local {
        case "t":
            if insideText && isTitleShape {
                let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    titleParts.append(trimmed)
                }
            }
            insideText = false
        case "sp":
            isTitleShape = false
        default:
            break
        }
    }
}


