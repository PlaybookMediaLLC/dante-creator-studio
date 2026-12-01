//
//  KeynoteIWAReader.swift
//  Dante for Creators
//

import Foundation

enum KeynoteIWAError: Error, LocalizedError, Equatable, Sendable {
    case encryptedArchive
    case unsupportedLegacyFormat(String)
    case noNotesFound
    case sizeLimitExceeded(String)
    case corruptArchive(String)

    nonisolated var errorDescription: String? {
        switch self {
        case .encryptedArchive:
            return "This Keynote file is password-protected. Remove the password or export as .pptx to import."
        case .unsupportedLegacyFormat(let detail):
            return detail
        case .noNotesFound:
            return "No presenter notes found in this Keynote presentation."
        case .sizeLimitExceeded(let detail):
            return detail
        case .corruptArchive(let detail):
            return detail
        }
    }
}

struct KeynoteExtractedSlide: Equatable, Sendable {
    let title: String?
    let notes: String

    nonisolated init(title: String?, notes: String) {
        self.title = title
        self.notes = notes
    }
}

/// Pure-Swift, zero-subprocess Keynote (`.key`) presenter notes and slide title reader.
/// Supports single-file ZIP `.key`, iWork '13/'14 nested `Index.zip`, and iWork '15+ directory bundles.
enum KeynoteIWAReader {
    private nonisolated static let maxObjects = 100_000
    private nonisolated static let maxProtobufDepth = 16

    // Verified Apple iWork Protobuf type identifiers (obriensp/iWorkFileFormat)
    private nonisolated static let typeDocumentArchive: UInt32 = 1
    private nonisolated static let typeShowArchive: UInt32 = 2
    private nonisolated static let typeSlideNodeArchive: UInt32 = 4
    private nonisolated static let typeSlideArchive: UInt32 = 5
    private nonisolated static let typeSlideArchiveAlt: UInt32 = 6
    private nonisolated static let typeNoteArchive: UInt32 = 15
    private nonisolated static let typeTSWPStorageMin: UInt32 = 2000
    private nonisolated static let typeTSWPStorageMax: UInt32 = 2099

    struct ParsedMessage: Sendable {
        let type: UInt32
        let payload: Data
    }

    // MARK: - Public Entry Points

    nonisolated static func extractSlides(from url: URL) throws -> [KeynoteExtractedSlide] {
        let budget = ArchiveDecodeBudget()
        let resourceValues = try? url.resourceValues(forKeys: [.isDirectoryKey])
        if resourceValues?.isDirectory == true {
            return try extractSlidesFromBundle(at: url, budget: budget)
        }
        return try extractSlidesFromZipFile(at: url, budget: budget)
    }

    nonisolated static func extractSlides(fromArchiveData data: Data) throws -> [KeynoteExtractedSlide] {
        let budget = ArchiveDecodeBudget()
        let entries: [ArchiveZipReader.Entry]
        do {
            entries = try ArchiveZipReader.listEntries(in: data)
        } catch let error as ArchiveZipError {
            throw mapZipError(error)
        }

        let iwaBlobs = try loadIWABlobs(from: entries, budget: budget) { entry in
            try ArchiveZipReader.extract(
                entry,
                from: data,
                maxUncompressedBytes: budget.maxEntryBytes,
                budget: budget
            )
        }
        return try decodeSlides(fromIWABlobs: iwaBlobs, budget: budget)
    }

    // MARK: - Container Loaders

    private nonisolated static func extractSlidesFromZipFile(
        at url: URL,
        budget: ArchiveDecodeBudget
    ) throws -> [KeynoteExtractedSlide] {
        let archive: ArchiveZipReader.FileArchive
        do {
            archive = try ArchiveZipReader.FileArchive(url: url)
        } catch let error as ArchiveZipError {
            throw mapZipError(error)
        }

        let iwaBlobs = try loadIWABlobs(from: archive.entries, budget: budget) { entry in
            try archive.extract(
                entry,
                maxUncompressedBytes: budget.maxEntryBytes,
                budget: budget
            )
        }
        return try decodeSlides(fromIWABlobs: iwaBlobs, budget: budget)
    }

    private nonisolated static func loadIWABlobs(
        from entries: [ArchiveZipReader.Entry],
        budget: ArchiveDecodeBudget,
        extractor: (ArchiveZipReader.Entry) throws -> Data
    ) throws -> [(name: String, data: Data)] {
        if entries.contains(where: { isEncryptionKeyPath($0.normalizedLowercasedName) }) {
            throw KeynoteIWAError.encryptedArchive
        }

        let directIWA = entries.filter { isIndexIWAPath($0.normalizedLowercasedName) }
        if !directIWA.isEmpty {
            let ordered = prioritizeIWAEntries(directIWA)
            var result: [(String, Data)] = []
            result.reserveCapacity(ordered.count)
            for entry in ordered {
                do {
                    let raw = try extractor(entry)
                    result.append((entry.name, raw))
                } catch let error as ArchiveZipError {
                    throw mapZipError(error)
                }
            }
            return result
        }

        // iWork '13/'14 nested Index.zip layout (stored or deflated)
        if let indexZipEntry = entries.first(where: { $0.normalizedLowercasedName == "index.zip" }) {
            let indexZipData: Data
            do {
                indexZipData = try extractor(indexZipEntry)
            } catch let error as ArchiveZipError {
                throw mapZipError(error)
            }
            return try loadIWABlobsFromIndexZipData(indexZipData, budget: budget)
        }

        // Legacy Keynote '09 detection
        if entries.contains(where: { isLegacyAPXLPath($0.normalizedLowercasedName) }) {
            throw KeynoteIWAError.unsupportedLegacyFormat(
                "Keynote '09 files are not supported. Open and re-save in modern Keynote or export as .pptx."
            )
        }

        throw KeynoteIWAError.corruptArchive("No Keynote Index/*.iwa streams found in archive.")
    }

    private nonisolated static func loadIWABlobsFromIndexZipData(
        _ indexZipData: Data,
        budget: ArchiveDecodeBudget
    ) throws -> [(name: String, data: Data)] {
        let nestedEntries: [ArchiveZipReader.Entry]
        do {
            nestedEntries = try ArchiveZipReader.listEntries(in: indexZipData)
        } catch let error as ArchiveZipError {
            throw mapZipError(error)
        }

        if nestedEntries.contains(where: { isEncryptionKeyPath($0.normalizedLowercasedName) }) {
            throw KeynoteIWAError.encryptedArchive
        }

        let nestedIWA = nestedEntries.filter {
            let lower = $0.normalizedLowercasedName
            return isIndexIWAPath(lower) || lower.hasSuffix(".iwa")
        }
        guard !nestedIWA.isEmpty else {
            throw KeynoteIWAError.corruptArchive("Keynote Index.zip contains no .iwa streams.")
        }

        let ordered = prioritizeIWAEntries(nestedIWA)
        var result: [(String, Data)] = []
        result.reserveCapacity(ordered.count)
        for entry in ordered {
            do {
                let raw = try ArchiveZipReader.extract(
                    entry,
                    from: indexZipData,
                    maxUncompressedBytes: budget.maxEntryBytes,
                    budget: budget
                )
                result.append((entry.name, raw))
            } catch let error as ArchiveZipError {
                throw mapZipError(error)
            }
        }
        return result
    }

    private nonisolated static let maxBundleIWAFiles = 512

    private nonisolated static func readBoundedBundleData(from url: URL, maxBytes: Int) throws -> Data {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw KeynoteIWAError.corruptArchive("Could not open Keynote bundle file.")
        }
        defer { try? handle.close() }
        do {
            let chunk = try handle.read(upToCount: maxBytes + 1) ?? Data()
            if chunk.count > maxBytes {
                throw KeynoteIWAError.sizeLimitExceeded("Keynote bundle stream exceeds safety size limit.")
            }
            return chunk
        } catch let error as KeynoteIWAError {
            throw error
        } catch {
            throw KeynoteIWAError.corruptArchive("Could not read Keynote bundle stream.")
        }
    }

    private nonisolated static func extractSlidesFromBundle(
        at bundleURL: URL,
        budget: ArchiveDecodeBudget
    ) throws -> [KeynoteExtractedSlide] {
        let fm = FileManager.default
        let canonicalBundle = bundleURL.resolvingSymlinksInPath().standardizedFileURL
        let canonicalBundlePrefix = canonicalBundle.path.hasSuffix("/")
            ? canonicalBundle.path
            : canonicalBundle.path + "/"

        let indexDirURL = canonicalBundle.appendingPathComponent("Index", isDirectory: true)
        var isIndexDir: ObjCBool = false
        if fm.fileExists(atPath: indexDirURL.path, isDirectory: &isIndexDir) {
            let dirValues = try? indexDirURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            let resolvedIndexDir = indexDirURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard dirValues?.isSymbolicLink != true,
                  dirValues?.isDirectory == true,
                  resolvedIndexDir.hasPrefix(canonicalBundlePrefix) else {
                throw KeynoteIWAError.corruptArchive("Keynote bundle Index directory contains unsafe symlink.")
            }

            let encryptionKeyURL = indexDirURL.appendingPathComponent("EncryptionKey")
            if fm.fileExists(atPath: encryptionKeyURL.path) {
                throw KeynoteIWAError.encryptedArchive
            }

            if isIndexDir.boolValue {
                let canonicalIndexPrefix = resolvedIndexDir.hasSuffix("/") ? resolvedIndexDir : resolvedIndexDir + "/"
                let contents: [URL]
                do {
                    contents = try fm.contentsOfDirectory(
                        at: indexDirURL,
                        includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                        options: [.skipsHiddenFiles]
                    )
                } catch {
                    throw KeynoteIWAError.corruptArchive("Could not enumerate Keynote bundle Index directory.")
                }

                var iwaURLs: [URL] = []
                for fileURL in contents {
                    guard fileURL.pathExtension.lowercased() == "iwa" else { continue }
                    let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard values?.isSymbolicLink != true, values?.isRegularFile == true else {
                        continue
                    }
                    let canonicalFile = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
                    guard canonicalFile.hasPrefix(canonicalIndexPrefix) else {
                        throw KeynoteIWAError.corruptArchive("Keynote bundle contains invalid symlink path.")
                    }
                    if let size = values?.fileSize, size > budget.maxEntryBytes {
                        throw KeynoteIWAError.sizeLimitExceeded("Keynote Index stream exceeds safety size limit.")
                    }
                    iwaURLs.append(fileURL)
                    if iwaURLs.count > maxBundleIWAFiles {
                        throw KeynoteIWAError.sizeLimitExceeded("Keynote bundle exceeds maximum Index file count.")
                    }
                }

                if !iwaURLs.isEmpty {
                    let ordered = iwaURLs.sorted { lhs, rhs in
                        let lp = iwaPriority(lhs.lastPathComponent.lowercased())
                        let rp = iwaPriority(rhs.lastPathComponent.lowercased())
                        if lp != rp { return lp < rp }
                        return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending
                    }
                    // Stream-decode each .iwa file immediately against the shared decode budget
                    // instead of preloading all raw blobs into RAM at once.
                    var archivesByID: [UInt64: [ParsedMessage]] = [:]
                    var objectCount = 0
                    for fileURL in ordered {
                        let rawIWA = try readBoundedBundleData(from: fileURL, maxBytes: budget.maxEntryBytes)
                        let decompressed = try decodeSnappyIWAStream(rawIWA, budget: budget)
                        try parseArchiveFrames(
                            from: decompressed,
                            into: &archivesByID,
                            objectCount: &objectCount
                        )
                    }
                    return try finalizeSlides(from: archivesByID)
                }
            }
        }

        // iWork '13/'14 directory bundle containing Index.zip
        let indexZipURL = canonicalBundle.appendingPathComponent("Index.zip")
        if fm.fileExists(atPath: indexZipURL.path) {
            let values = try? indexZipURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            let resolvedIndexZip = indexZipURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard values?.isSymbolicLink != true,
                  values?.isRegularFile == true,
                  resolvedIndexZip.hasPrefix(canonicalBundlePrefix) else {
                throw KeynoteIWAError.corruptArchive("Invalid Keynote Index.zip file.")
            }
            let indexZipData = try readBoundedBundleData(from: indexZipURL, maxBytes: budget.maxTotalBytes)
            let blobs = try loadIWABlobsFromIndexZipData(indexZipData, budget: budget)
            return try decodeSlides(fromIWABlobs: blobs, budget: budget)
        }

        // Legacy Keynote '09 bundle check
        if fm.fileExists(atPath: canonicalBundle.appendingPathComponent("index.apxl").path)
            || fm.fileExists(atPath: canonicalBundle.appendingPathComponent("index.apxl.gz").path) {
            throw KeynoteIWAError.unsupportedLegacyFormat(
                "Keynote '09 files are not supported. Open and re-save in modern Keynote or export as .pptx."
            )
        }

        throw KeynoteIWAError.corruptArchive("No Keynote Index data found in bundle.")
    }

    private nonisolated static func isEncryptionKeyPath(_ lower: String) -> Bool {
        lower == "index/encryptionkey" || lower == "encryptionkey"
    }

    private nonisolated static func isIndexIWAPath(_ lower: String) -> Bool {
        lower.hasPrefix("index/") && lower.hasSuffix(".iwa")
    }

    private nonisolated static func isLegacyAPXLPath(_ lower: String) -> Bool {
        lower == "index.apxl" || lower == "index.apxl.gz"
    }

    private nonisolated static func prioritizeIWAEntries(
        _ entries: [ArchiveZipReader.Entry]
    ) -> [ArchiveZipReader.Entry] {
        entries.sorted { lhs, rhs in
            let lName = (lhs.normalizedLowercasedName as NSString).lastPathComponent
            let rName = (rhs.normalizedLowercasedName as NSString).lastPathComponent
            let lp = iwaPriority(lName)
            let rp = iwaPriority(rName)
            if lp != rp { return lp < rp }
            return lName.localizedStandardCompare(rName) == .orderedAscending
        }
    }

    private nonisolated static func iwaPriority(_ lowerFilename: String) -> Int {
        if lowerFilename == "document.iwa" { return 0 }
        if lowerFilename.hasPrefix("slide") { return 1 }
        return 2
    }

    private nonisolated static func mapZipError(_ error: ArchiveZipError) -> KeynoteIWAError {
        switch error {
        case .encryptedArchive:
            return .encryptedArchive
        case .sizeLimitExceeded(let detail):
            return .sizeLimitExceeded(detail)
        case .corruptArchive(let detail), .ioFailure(let detail):
            return .corruptArchive(detail)
        case .unsupportedCompressionMethod(let method):
            return .corruptArchive("Unsupported ZIP compression method (\(method)).")
        }
    }

    // MARK: - Snappy IWA Framed Decoder & Protobuf Archive Graph

    private nonisolated static func decodeSlides(
        fromIWABlobs blobs: [(name: String, data: Data)],
        budget: ArchiveDecodeBudget
    ) throws -> [KeynoteExtractedSlide] {
        var archivesByID: [UInt64: [ParsedMessage]] = [:]
        var objectCount = 0

        for (_, rawIWA) in blobs {
            let decompressed = try decodeSnappyIWAStream(rawIWA, budget: budget)
            try parseArchiveFrames(
                from: decompressed,
                into: &archivesByID,
                objectCount: &objectCount
            )
        }

        return try finalizeSlides(from: archivesByID)
    }

    private nonisolated static func finalizeSlides(
        from archivesByID: [UInt64: [ParsedMessage]]
    ) throws -> [KeynoteExtractedSlide] {
        // Resolve slide order via DocumentArchive (1) -> ShowArchive (2) -> SlideTreeArchive
        let slideNodeIDs = resolveSlideNodeOrder(in: archivesByID)

        if !slideNodeIDs.isEmpty {
            let slides = extractSlides(fromSlideNodeIDs: slideNodeIDs, archives: archivesByID)
            guard !slides.isEmpty else {
                throw KeynoteIWAError.noNotesFound
            }
            return slides
        }

        // Scoped fallback ONLY when DocumentArchive / SlideTreeArchive could not be resolved
        var noteArchiveEntries: [(UInt64, ParsedMessage)] = []
        for (archiveID, messages) in archivesByID {
            for message in messages where message.type == typeNoteArchive {
                noteArchiveEntries.append((archiveID, message))
            }
        }
        noteArchiveEntries.sort { $0.0 < $1.0 }

        var fallbackSlides: [KeynoteExtractedSlide] = []
        for (_, noteMsg) in noteArchiveEntries {
            if let storageID = extractNoteContainedStorageID(from: noteMsg.payload),
               let text = extractStorageText(archiveID: storageID, archives: archivesByID) {
                let cleaned = sanitizeTSWPText(text)
                if !cleaned.isEmpty {
                    fallbackSlides.append(KeynoteExtractedSlide(title: nil, notes: cleaned))
                }
            }
        }

        guard !fallbackSlides.isEmpty else {
            throw KeynoteIWAError.noNotesFound
        }
        return fallbackSlides
    }

    /// Decodes Apple iWork Snappy-framed `.iwa` streams: consecutive `[type:1][len:3 LE][payload:len]`
    /// chunks concatenated into one Protobuf `ArchiveInfo` byte stream.
    nonisolated static func decodeSnappyIWAStream(
        _ data: Data,
        budget: ArchiveDecodeBudget
    ) throws -> Data {
        guard !data.isEmpty else { return Data() }

        let bytes = [UInt8](data)
        var cursor = 0
        var assembled = Data()
        var compressedConsumedSoFar = 0

        while cursor < bytes.count {
            guard cursor + 4 <= bytes.count else {
                throw KeynoteIWAError.corruptArchive("Truncated Keynote IWA chunk header.")
            }
            let chunkType = bytes[cursor]
            let chunkLength = Int(bytes[cursor + 1])
                | (Int(bytes[cursor + 2]) << 8)
                | (Int(bytes[cursor + 3]) << 16)
            cursor += 4

            guard chunkLength >= 0, chunkLength <= bytes.count - cursor else {
                throw KeynoteIWAError.corruptArchive("Truncated Keynote IWA chunk payload.")
            }

            let chunkSlice = bytes[cursor..<(cursor + chunkLength)]
            cursor += chunkLength
            compressedConsumedSoFar += max(1, chunkLength)

            switch chunkType {
            case 0x00:
                let decodedChunk = try decodeSnappyBlock(
                    chunkSlice,
                    existingEntryBytes: assembled.count,
                    cumulativeCompressedBytes: compressedConsumedSoFar,
                    budget: budget
                )
                assembled.append(contentsOf: decodedChunk)
            case 0x01:
                do {
                    try budget.consume(
                        chunkLength,
                        entryTotalSoFar: assembled.count,
                        compressedSourceBytes: compressedConsumedSoFar
                    )
                } catch let error as ArchiveZipError {
                    throw mapZipError(error)
                }
                assembled.append(contentsOf: chunkSlice)
            default:
                throw KeynoteIWAError.corruptArchive("Unsupported Keynote IWA chunk type (\(chunkType)).")
            }
        }

        return assembled
    }

    /// Decodes a single raw Snappy block into its own output buffer so back-references
    /// stay strictly chunk-local, using byte-by-byte RLE copy when `copyLen > offset`.
    nonisolated static func decodeSnappyBlock(
        _ slice: ArraySlice<UInt8>,
        existingEntryBytes: Int,
        cumulativeCompressedBytes: Int? = nil,
        budget: ArchiveDecodeBudget
    ) throws -> [UInt8] {
        guard !slice.isEmpty else { return [] }

        var idx = slice.startIndex
        let end = slice.endIndex

        // Read uncompressed length varint (at most 5 bytes / 32-bit length)
        var uncompressedLength: UInt64 = 0
        var shift: UInt64 = 0
        var varintBytes = 0
        while true {
            guard idx < end, varintBytes < 5 else {
                throw KeynoteIWAError.corruptArchive("Invalid Snappy uncompressed length varint.")
            }
            let b = slice[idx]
            idx += 1
            varintBytes += 1
            uncompressedLength |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 {
                break
            }
            shift += 7
        }

        guard uncompressedLength <= UInt64(budget.maxEntryBytes) else {
            throw KeynoteIWAError.sizeLimitExceeded("Keynote IWA Snappy block exceeds size limit.")
        }
        let targetCount = Int(uncompressedLength)
        do {
            try budget.consume(
                targetCount,
                entryTotalSoFar: existingEntryBytes,
                compressedSourceBytes: cumulativeCompressedBytes ?? slice.count
            )
        } catch let error as ArchiveZipError {
            throw mapZipError(error)
        }

        var output: [UInt8] = []
        output.reserveCapacity(min(targetCount, 256 * 1024))

        while idx < end {
            let tag = slice[idx]
            idx += 1
            let tagType = tag & 0x03

            if tagType == 0 {
                // Literal
                let lenCode = Int(tag >> 2)
                let literalLen: Int
                if lenCode < 60 {
                    literalLen = lenCode + 1
                } else {
                    let extraBytes = lenCode - 59
                    guard extraBytes >= 1, extraBytes <= 4, idx + extraBytes <= end else {
                        throw KeynoteIWAError.corruptArchive("Truncated Snappy literal length.")
                    }
                    var v = 0
                    for i in 0..<extraBytes {
                        v |= Int(slice[idx + i]) << (i * 8)
                    }
                    idx += extraBytes
                    literalLen = v + 1
                }
                guard literalLen > 0, literalLen <= end - idx, literalLen <= targetCount - output.count else {
                    throw KeynoteIWAError.corruptArchive("Snappy literal overflows declared length.")
                }
                output.append(contentsOf: slice[idx..<(idx + literalLen)])
                idx += literalLen
            } else {
                let copyLen: Int
                let offset: Int
                switch tagType {
                case 1:
                    // 1-byte offset copy
                    guard idx < end else {
                        throw KeynoteIWAError.corruptArchive("Truncated Snappy copy-1 offset.")
                    }
                    copyLen = Int((tag >> 2) & 0x07) + 4
                    offset = (Int(tag & 0xE0) << 3) | Int(slice[idx])
                    idx += 1
                case 2:
                    // 2-byte offset copy
                    guard idx + 2 <= end else {
                        throw KeynoteIWAError.corruptArchive("Truncated Snappy copy-2 offset.")
                    }
                    copyLen = Int(tag >> 2) + 1
                    offset = Int(slice[idx]) | (Int(slice[idx + 1]) << 8)
                    idx += 2
                default:
                    // 4-byte offset copy (tagType == 3)
                    guard idx + 4 <= end else {
                        throw KeynoteIWAError.corruptArchive("Truncated Snappy copy-4 offset.")
                    }
                    copyLen = Int(tag >> 2) + 1
                    let rawOffset = UInt32(slice[idx])
                        | (UInt32(slice[idx + 1]) << 8)
                        | (UInt32(slice[idx + 2]) << 16)
                        | (UInt32(slice[idx + 3]) << 24)
                    idx += 4
                    guard let exactOffset = Int(exactly: rawOffset) else {
                        throw KeynoteIWAError.corruptArchive("Invalid Snappy copy-4 offset.")
                    }
                    offset = exactOffset
                }

                guard offset >= 1, offset <= output.count, copyLen <= targetCount - output.count else {
                    throw KeynoteIWAError.corruptArchive("Invalid Snappy back-reference.")
                }

                if offset >= copyLen {
                    let start = output.count - offset
                    output.append(contentsOf: output[start..<(start + copyLen)])
                } else {
                    // Overlapping RLE copy must proceed byte-by-byte
                    for _ in 0..<copyLen {
                        output.append(output[output.count - offset])
                    }
                }
            }
        }

        guard output.count == targetCount else {
            throw KeynoteIWAError.corruptArchive("Snappy block decoded length mismatch.")
        }
        return output
    }

    // MARK: - Protobuf Framing & Wire Reader

    private nonisolated static func parseArchiveFrames(
        from data: Data,
        into archivesByID: inout [UInt64: [ParsedMessage]],
        objectCount: inout Int
    ) throws {
        var reader = ProtobufReader(data: data)
        while !reader.isAtEnd {
            let archiveInfoLen = try reader.readLength()
            let archiveInfoData = try reader.readBytes(count: archiveInfoLen)
            let (archiveID, messageInfos) = try parseArchiveInfo(archiveInfoData)

            var bucket = archivesByID[archiveID] ?? []
            for info in messageInfos {
                objectCount += 1
                if objectCount > maxObjects {
                    throw KeynoteIWAError.sizeLimitExceeded("Keynote archive exceeds object limit.")
                }
                let payload = try reader.readBytes(count: info.length)
                bucket.append(ParsedMessage(type: info.type, payload: payload))
            }
            if !bucket.isEmpty {
                archivesByID[archiveID] = bucket
            }
        }
    }

    private struct MessageInfoHeader {
        let type: UInt32
        let length: Int
    }

    private nonisolated static func parseArchiveInfo(
        _ data: Data
    ) throws -> (UInt64, [MessageInfoHeader]) {
        var reader = ProtobufReader(data: data)
        var identifier: UInt64 = 0
        var messageInfos: [MessageInfoHeader] = []

        while !reader.isAtEnd {
            let (fieldNumber, wireType) = try reader.readTag()
            switch (fieldNumber, wireType) {
            case (1, 0):
                identifier = try reader.readVarint()
            case (2, 2):
                let len = try reader.readLength()
                let subData = try reader.readBytes(count: len)
                if let info = try parseMessageInfo(subData) {
                    messageInfos.append(info)
                }
            default:
                try reader.skipField(wireType: wireType, depth: 0)
            }
        }
        return (identifier, messageInfos)
    }

    private nonisolated static func parseMessageInfo(_ data: Data) throws -> MessageInfoHeader? {
        var reader = ProtobufReader(data: data)
        var typeID: UInt32 = 0
        var length: Int = 0
        var hasLength = false

        while !reader.isAtEnd {
            let (fieldNumber, wireType) = try reader.readTag()
            switch (fieldNumber, wireType) {
            case (1, 0):
                let val = try reader.readVarint()
                typeID = UInt32(truncatingIfNeeded: val)
            case (3, 0):
                let val = try reader.readVarint()
                guard val <= UInt64(Int.max) else {
                    throw KeynoteIWAError.corruptArchive("Protobuf message length overflow.")
                }
                length = Int(val)
                hasLength = true
            default:
                try reader.skipField(wireType: wireType, depth: 0)
            }
        }
        guard hasLength else { return nil }
        return MessageInfoHeader(type: typeID, length: length)
    }

    // MARK: - Keynote Object Graph Traversal

    private nonisolated static func resolveSlideNodeOrder(
        in archives: [UInt64: [ParsedMessage]]
    ) -> [UInt64] {
        // Locate DocumentArchive (type 1) -> field 2 (TSP.Reference show)
        var showID: UInt64?
        for messages in archives.values {
            if let docMsg = messages.first(where: { $0.type == typeDocumentArchive }),
               let ref = try? extractSingleReference(from: docMsg.payload, targetField: 2) {
                showID = ref
                break
            }
        }

        // Locate ShowArchive (type 2) -> field 3 (embedded KN.SlideTreeArchive)
        let showMessages: [ParsedMessage]
        if let showID, let bucket = archives[showID] {
            showMessages = bucket
        } else {
            showMessages = archives.values.flatMap { $0 }.filter { $0.type == typeShowArchive }
        }

        var slideTreeData: Data?
        for msg in showMessages where msg.type == typeShowArchive {
            if let embedded = try? extractLengthDelimited(from: msg.payload, targetField: 3) {
                slideTreeData = embedded
                break
            }
        }
        guard let slideTreeData else { return [] }

        // KN.SlideTreeArchive: field 2 = repeated slides, field 1 = optional rootSlideNode
        let directSlides = (try? extractRepeatedReferences(from: slideTreeData, targetField: 2)) ?? []
        let rootSlideNode = try? extractSingleReference(from: slideTreeData, targetField: 1)

        var orderedNodeIDs: [UInt64] = []
        var visited: Set<UInt64> = []
        let maxTreeDepth = 64

        var stack: [(id: UInt64, depth: Int)] = []
        if !directSlides.isEmpty {
            for slideNodeID in directSlides.reversed() {
                stack.append((slideNodeID, 0))
            }
        } else if let rootSlideNode {
            stack.append((rootSlideNode, 0))
        }

        while let current = stack.popLast() {
            guard current.depth <= maxTreeDepth, visited.insert(current.id).inserted else {
                continue
            }
            orderedNodeIDs.append(current.id)
            guard let messages = archives[current.id],
                  let nodeMsg = messages.first(where: { $0.type == typeSlideNodeArchive }) else {
                continue
            }
            let children = (try? extractRepeatedReferences(from: nodeMsg.payload, targetField: 1)) ?? []
            for childID in children.reversed() {
                stack.append((childID, current.depth + 1))
            }
        }

        return orderedNodeIDs
    }

    private nonisolated static func extractSlides(
        fromSlideNodeIDs slideNodeIDs: [UInt64],
        archives: [UInt64: [ParsedMessage]]
    ) -> [KeynoteExtractedSlide] {
        struct RawSlideInfo {
            let isHidden: Bool
            let title: String?
            let notes: String
        }

        var rawSlides: [RawSlideInfo] = []

        for nodeID in slideNodeIDs {
            guard let nodeMessages = archives[nodeID],
                  let nodeMsg = nodeMessages.first(where: { $0.type == typeSlideNodeArchive }) else {
                continue
            }

            let parsedNode = parseSlideNodeArchive(nodeMsg.payload)
            guard let slideArchiveID = parsedNode.slideID,
                  let slideMessages = archives[slideArchiveID],
                  let slideMsg = slideMessages.first(where: {
                      $0.type == typeSlideArchive || $0.type == typeSlideArchiveAlt
                  }) else {
                continue
            }

            let parsedSlide = parseSlideArchive(slideMsg.payload)
            var notesText = ""
            if let noteID = parsedSlide.noteID,
               let noteMessages = archives[noteID],
               let noteMsg = noteMessages.first(where: { $0.type == typeNoteArchive }),
               let storageID = extractNoteContainedStorageID(from: noteMsg.payload),
               let rawText = extractStorageText(archiveID: storageID, archives: archives) {
                notesText = sanitizeTSWPText(rawText)
            }

            let cleanedTitle = parsedSlide.title.map(sanitizeTSWPText).flatMap { $0.isEmpty ? nil : $0 }
            rawSlides.append(RawSlideInfo(
                isHidden: parsedNode.isHidden,
                title: cleanedTitle,
                notes: notesText
            ))
        }

        let hasAnyVisible = rawSlides.contains { !$0.isHidden }
        let eligible = hasAnyVisible ? rawSlides.filter { !$0.isHidden } : rawSlides

        return eligible.compactMap { slide in
            guard !slide.notes.isEmpty else { return nil }
            return KeynoteExtractedSlide(title: slide.title, notes: slide.notes)
        }
    }

    private struct ParsedSlideNode {
        var slideID: UInt64?
        var isHidden = false
    }

    private nonisolated static func parseSlideNodeArchive(_ data: Data) -> ParsedSlideNode {
        var result = ParsedSlideNode()
        var reader = ProtobufReader(data: data)
        while !reader.isAtEnd {
            guard let (field, wireType) = try? reader.readTag() else { break }
            switch (field, wireType) {
            case (2, 2):
                if let len = try? reader.readLength(),
                   let sub = try? reader.readBytes(count: len) {
                    result.slideID = try? parseReferenceIdentifier(sub)
                }
            case (4, 0):
                // Verified KN.SlideNodeArchive field 4 = isHidden (bool, wireType == 0)
                if let val = try? reader.readVarint() {
                    result.isHidden = val != 0
                }
            default:
                if (try? reader.skipField(wireType: wireType, depth: 0)) == nil { return result }
            }
        }
        return result
    }

    private struct ParsedSlide {
        var noteID: UInt64?
        var title: String?
        var fallbackName: String?
    }

    private nonisolated static func parseSlideArchive(_ data: Data) -> ParsedSlide {
        var result = ParsedSlide()
        var reader = ProtobufReader(data: data)
        while !reader.isAtEnd {
            guard let (field, wireType) = try? reader.readTag() else { break }
            switch (field, wireType) {
            case (10, 2):
                if let len = try? reader.readLength(),
                   let bytes = try? reader.readBytes(count: len),
                   let str = String(data: bytes, encoding: .utf8) {
                    result.fallbackName = str
                }
            case (27, 2):
                if let len = try? reader.readLength(),
                   let sub = try? reader.readBytes(count: len) {
                    result.noteID = try? parseReferenceIdentifier(sub)
                }
            case (37, 2):
                if let len = try? reader.readLength(),
                   let bytes = try? reader.readBytes(count: len),
                   let str = String(data: bytes, encoding: .utf8) {
                    result.title = str
                }
            default:
                if (try? reader.skipField(wireType: wireType, depth: 0)) == nil { return result }
            }
        }
        if result.title == nil {
            result.title = result.fallbackName
        }
        return result
    }

    private nonisolated static func extractNoteContainedStorageID(from data: Data) -> UInt64? {
        try? extractSingleReference(from: data, targetField: 1)
    }

    private nonisolated static func extractStorageText(
        archiveID: UInt64,
        archives: [UInt64: [ParsedMessage]]
    ) -> String? {
        guard let messages = archives[archiveID] else { return nil }
        let storageMsg = messages.first(where: {
            $0.type >= typeTSWPStorageMin && $0.type <= typeTSWPStorageMax
        }) ?? messages.first
        guard let storageMsg else { return nil }

        var fragments: [String] = []
        var reader = ProtobufReader(data: storageMsg.payload)
        while !reader.isAtEnd {
            guard let (field, wireType) = try? reader.readTag() else { break }
            if field == 3 && wireType == 2 {
                if let len = try? reader.readLength(),
                   let bytes = try? reader.readBytes(count: len),
                   let text = String(data: bytes, encoding: .utf8) {
                    fragments.append(text)
                }
            } else {
                if (try? reader.skipField(wireType: wireType, depth: 0)) == nil { break }
            }
        }
        guard !fragments.isEmpty else { return nil }
        return fragments.joined()
    }

    private nonisolated static func extractSingleReference(
        from data: Data,
        targetField: UInt32
    ) throws -> UInt64? {
        var reader = ProtobufReader(data: data)
        while !reader.isAtEnd {
            let (field, wireType) = try reader.readTag()
            if field == targetField && wireType == 2 {
                let len = try reader.readLength()
                let sub = try reader.readBytes(count: len)
                return try parseReferenceIdentifier(sub)
            }
            try reader.skipField(wireType: wireType, depth: 0)
        }
        return nil
    }

    private nonisolated static func extractRepeatedReferences(
        from data: Data,
        targetField: UInt32
    ) throws -> [UInt64] {
        var refs: [UInt64] = []
        var reader = ProtobufReader(data: data)
        while !reader.isAtEnd {
            let (field, wireType) = try reader.readTag()
            if field == targetField && wireType == 2 {
                let len = try reader.readLength()
                let sub = try reader.readBytes(count: len)
                if let id = try parseReferenceIdentifier(sub) {
                    refs.append(id)
                }
            } else {
                try reader.skipField(wireType: wireType, depth: 0)
            }
        }
        return refs
    }

    private nonisolated static func extractLengthDelimited(
        from data: Data,
        targetField: UInt32
    ) throws -> Data? {
        var reader = ProtobufReader(data: data)
        while !reader.isAtEnd {
            let (field, wireType) = try reader.readTag()
            if field == targetField && wireType == 2 {
                let len = try reader.readLength()
                return try reader.readBytes(count: len)
            }
            try reader.skipField(wireType: wireType, depth: 0)
        }
        return nil
    }

    private nonisolated static func parseReferenceIdentifier(_ data: Data) throws -> UInt64? {
        var reader = ProtobufReader(data: data)
        while !reader.isAtEnd {
            let (field, wireType) = try reader.readTag()
            if field == 1 && wireType == 0 {
                return try reader.readVarint()
            }
            try reader.skipField(wireType: wireType, depth: 0)
        }
        return nil
    }

    /// Strips Apple TSWP object-replacement/control scalars and normalizes line breaks.
    nonisolated static func sanitizeTSWPText(_ raw: String) -> String {
        var scalars: [Unicode.Scalar] = []
        scalars.reserveCapacity(raw.unicodeScalars.count)
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0xFFFC, 0x0004, 0x0005, 0x0006, 0x000B, 0x000C:
                continue
            case 0x2028, 0x2029:
                scalars.append("\n")
            default:
                scalars.append(scalar)
            }
        }
        let cleaned = String(String.UnicodeScalarView(scalars))
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Minimal Wire-Format Protobuf Reader

    struct ProtobufReader {
        private let bytes: [UInt8]
        private var cursor: Int = 0

        nonisolated init(data: Data) {
            self.bytes = [UInt8](data)
        }

        nonisolated var isAtEnd: Bool {
            cursor >= bytes.count
        }

        nonisolated mutating func readVarint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            var count = 0
            while true {
                guard cursor < bytes.count, count < 10 else {
                    throw KeynoteIWAError.corruptArchive("Invalid Protobuf varint.")
                }
                let byte = bytes[cursor]
                cursor += 1
                count += 1
                if count == 10 && byte > 1 {
                    throw KeynoteIWAError.corruptArchive("Overflow in Protobuf varint.")
                }
                result |= UInt64(byte & 0x7F) << shift
                if (byte & 0x80) == 0 {
                    return result
                }
                shift += 7
            }
        }

        nonisolated mutating func readTag() throws -> (fieldNumber: UInt32, wireType: UInt8) {
            let raw = try readVarint()
            let wireType = UInt8(raw & 0x07)
            let fieldNumber = raw >> 3
            guard fieldNumber > 0, fieldNumber <= UInt64(UInt32.max), wireType <= 5 else {
                throw KeynoteIWAError.corruptArchive("Invalid Protobuf tag.")
            }
            return (UInt32(fieldNumber), wireType)
        }

        nonisolated mutating func readLength() throws -> Int {
            let raw = try readVarint()
            guard raw <= UInt64(bytes.count - cursor) else {
                throw KeynoteIWAError.corruptArchive("Protobuf length-delimited field exceeds buffer.")
            }
            return Int(raw)
        }

        nonisolated mutating func readBytes(count: Int) throws -> Data {
            guard count >= 0, count <= bytes.count - cursor else {
                throw KeynoteIWAError.corruptArchive("Truncated Protobuf byte payload.")
            }
            let slice = bytes[cursor..<(cursor + count)]
            cursor += count
            return Data(slice)
        }

        nonisolated mutating func skipField(wireType: UInt8, depth: Int) throws {
            guard depth < KeynoteIWAReader.maxProtobufDepth else {
                throw KeynoteIWAError.corruptArchive("Protobuf nesting depth exceeded.")
            }
            switch wireType {
            case 0:
                _ = try readVarint()
            case 1:
                guard cursor + 8 <= bytes.count else {
                    throw KeynoteIWAError.corruptArchive("Truncated Protobuf fixed64.")
                }
                cursor += 8
            case 2:
                let len = try readLength()
                cursor += len
            case 3:
                // Proto2 start-group: skip until matching end-group (wireType 4)
                while !isAtEnd {
                    let (_, nestedWireType) = try readTag()
                    if nestedWireType == 4 {
                        return
                    }
                    try skipField(wireType: nestedWireType, depth: depth + 1)
                }
                throw KeynoteIWAError.corruptArchive("Unterminated Protobuf group.")
            case 4:
                throw KeynoteIWAError.corruptArchive("Unexpected Protobuf end-group.")
            case 5:
                guard cursor + 4 <= bytes.count else {
                    throw KeynoteIWAError.corruptArchive("Truncated Protobuf fixed32.")
                }
                cursor += 4
            default:
                throw KeynoteIWAError.corruptArchive("Invalid Protobuf wire type (\(wireType)).")
            }
        }
    }
}
