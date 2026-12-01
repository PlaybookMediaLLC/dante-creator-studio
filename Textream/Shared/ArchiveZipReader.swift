//
//  ArchiveZipReader.swift
//  Dante for Creators
//

import Compression
import Foundation
import os

// MARK: - Archive Errors & Decode Budget

enum ArchiveZipError: Error, LocalizedError, Equatable, Sendable {
    case encryptedArchive
    case sizeLimitExceeded(String)
    case corruptArchive(String)
    case unsupportedCompressionMethod(UInt16)
    case ioFailure(String)

    nonisolated var errorDescription: String? {
        switch self {
        case .encryptedArchive:
            return "This archive is password-protected or encrypted."
        case .sizeLimitExceeded(let detail):
            return detail
        case .corruptArchive(let detail):
            return detail
        case .unsupportedCompressionMethod(let method):
            return "Unsupported ZIP compression method (\(method))."
        case .ioFailure(let detail):
            return detail
        }
    }
}

/// Shared cumulative decode budget enforced across outer ZIPs, nested `Index.zip`,
/// and Snappy `.iwa` streams to defend against decompression bombs.
nonisolated final class ArchiveDecodeBudget: Sendable {
    nonisolated static let defaultMaxEntryBytes = 16 * 1024 * 1024
    nonisolated static let defaultMaxTotalBytes = 64 * 1024 * 1024
    nonisolated static let defaultMaxRatio: Int = 200
    nonisolated static let ratioEnforcementThresholdBytes = 1 * 1024 * 1024

    nonisolated let maxEntryBytes: Int
    nonisolated let maxTotalBytes: Int
    nonisolated let maxRatio: Int
    private nonisolated let totalDecodedBytesLock = OSAllocatedUnfairLock<Int>(initialState: 0)

    nonisolated init(
        maxEntryBytes: Int = ArchiveDecodeBudget.defaultMaxEntryBytes,
        maxTotalBytes: Int = ArchiveDecodeBudget.defaultMaxTotalBytes,
        maxRatio: Int = ArchiveDecodeBudget.defaultMaxRatio
    ) {
        self.maxEntryBytes = max(1, maxEntryBytes)
        self.maxTotalBytes = max(1, maxTotalBytes)
        self.maxRatio = max(1, maxRatio)
    }

    nonisolated var consumedBytes: Int {
        totalDecodedBytesLock.withLock { $0 }
    }

    nonisolated func consume(
        _ additionalBytes: Int,
        entryTotalSoFar: Int,
        compressedSourceBytes: Int? = nil
    ) throws {
        guard additionalBytes >= 0, entryTotalSoFar >= 0 else {
            throw ArchiveZipError.corruptArchive("Invalid decoded byte count.")
        }
        let maxEntry = maxEntryBytes
        let maxTotal = maxTotalBytes
        let maxRatioLimit = maxRatio
        try totalDecodedBytesLock.withLock { totalDecodedBytes in
            let (newEntryTotal, entryOverflow) = entryTotalSoFar.addingReportingOverflow(additionalBytes)
            if entryOverflow || newEntryTotal > maxEntry {
                throw ArchiveZipError.sizeLimitExceeded("Archive entry exceeds safety size limit.")
            }
            let (newTotal, totalOverflow) = totalDecodedBytes.addingReportingOverflow(additionalBytes)
            if totalOverflow || newTotal > maxTotal {
                throw ArchiveZipError.sizeLimitExceeded("Archive exceeds total decoded size limit.")
            }
            if let compressed = compressedSourceBytes,
               newEntryTotal > Self.ratioEnforcementThresholdBytes {
                let safeCompressed = max(1, compressed)
                if newEntryTotal / safeCompressed > maxRatioLimit {
                    throw ArchiveZipError.sizeLimitExceeded("Archive entry exceeds safe decompression ratio.")
                }
            }
            totalDecodedBytes = newTotal
        }
    }
}

// MARK: - Hardened In-Process ZIP Reader (Stored, Raw DEFLATE, Zip64)

enum ArchiveZipReader {
    struct Entry: Equatable, Sendable {
        let name: String
        let compressionMethod: UInt16
        let generalPurposeBitFlag: UInt16
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64

        nonisolated var isEncrypted: Bool {
            (generalPurposeBitFlag & 0x0001) != 0
                || (generalPurposeBitFlag & 0x0040) != 0
                || compressionMethod == 99
        }

        nonisolated var normalizedLowercasedName: String {
            name.lowercased()
        }
    }

    private nonisolated static let eocdSignature: UInt32 = 0x0605_4b50
    private nonisolated static let zip64EOCDLocatorSignature: UInt32 = 0x0706_4b50
    private nonisolated static let zip64EOCDSignature: UInt32 = 0x0606_4b50
    private nonisolated static let centralDirSignature: UInt32 = 0x0201_4b50
    private nonisolated static let localHeaderSignature: UInt32 = 0x0403_4b50
    private nonisolated static let zip64ExtraHeaderID: UInt16 = 0x0001
    private nonisolated static let maxEntries = 20_000
    private nonisolated static let maxCentralDirectoryBytes: UInt64 = 64 * 1024 * 1024

    // MARK: - In-Memory ZIP API

    nonisolated static func listEntries(in data: Data) throws -> [Entry] {
        guard data.count >= 22 else {
            throw ArchiveZipError.corruptArchive("Invalid ZIP archive.")
        }
        let fileSize = UInt64(data.count)
        let directory = try locateCentralDirectory(fileSize: fileSize) { offset, length in
            try sliceData(data, offset: offset, length: length)
        }
        let cdData = try sliceData(data, offset: directory.offset, length: directory.size)
        return try parseCentralDirectory(cdData, declaredEntries: directory.entryCount)
    }

    nonisolated static func extract(
        _ entry: Entry,
        from data: Data,
        maxUncompressedBytes: Int = ArchiveDecodeBudget.defaultMaxEntryBytes,
        budget: ArchiveDecodeBudget? = nil
    ) throws -> Data {
        let effectiveBudget = budget ?? ArchiveDecodeBudget(
            maxEntryBytes: maxUncompressedBytes,
            maxTotalBytes: max(maxUncompressedBytes, ArchiveDecodeBudget.defaultMaxTotalBytes)
        )
        let fileSize = UInt64(data.count)
        return try extractEntry(
            entry,
            fileSize: fileSize,
            maxUncompressedBytes: min(maxUncompressedBytes, effectiveBudget.maxEntryBytes),
            budget: effectiveBudget
        ) { offset, length in
            try sliceData(data, offset: offset, length: length)
        }
    }

    // MARK: - FileHandle Selective ZIP API (avoids loading embedded media / avoids SIGBUS)

    /// Opens a ZIP file on disk without loading the entire archive into RAM and
    /// without memory-mapping (`mappedIfSafe`), allowing safe selective reading of
    /// metadata/XML entries inside large media-heavy `.pptx` or `.key` decks.
    final class FileArchive {
        private nonisolated let handle: FileHandle
        nonisolated let fileSize: UInt64
        nonisolated let entries: [Entry]

        nonisolated init(url: URL) throws {
            let handle: FileHandle
            do {
                handle = try FileHandle(forReadingFrom: url)
            } catch {
                throw ArchiveZipError.ioFailure("Could not open archive for reading.")
            }

            do {
                let endOffset = try handle.seekToEnd()
                guard endOffset >= 22 else {
                    try? handle.close()
                    throw ArchiveZipError.corruptArchive("Invalid ZIP archive.")
                }
                self.handle = handle
                self.fileSize = endOffset

                let directory = try ArchiveZipReader.locateCentralDirectory(fileSize: endOffset) { offset, length in
                    try Self.readChunk(from: handle, fileSize: endOffset, offset: offset, length: length)
                }
                let cdData = try Self.readChunk(
                    from: handle,
                    fileSize: endOffset,
                    offset: directory.offset,
                    length: directory.size
                )
                self.entries = try ArchiveZipReader.parseCentralDirectory(
                    cdData,
                    declaredEntries: directory.entryCount
                )
            } catch {
                try? handle.close()
                throw error
            }
        }

        deinit {
            try? handle.close()
        }

        nonisolated func extract(
            _ entry: Entry,
            maxUncompressedBytes: Int = ArchiveDecodeBudget.defaultMaxEntryBytes,
            budget: ArchiveDecodeBudget? = nil
        ) throws -> Data {
            let effectiveBudget = budget ?? ArchiveDecodeBudget(
                maxEntryBytes: maxUncompressedBytes,
                maxTotalBytes: max(maxUncompressedBytes, ArchiveDecodeBudget.defaultMaxTotalBytes)
            )
            return try ArchiveZipReader.extractEntry(
                entry,
                fileSize: fileSize,
                maxUncompressedBytes: min(maxUncompressedBytes, effectiveBudget.maxEntryBytes),
                budget: effectiveBudget
            ) { offset, length in
                try Self.readChunk(from: handle, fileSize: fileSize, offset: offset, length: length)
            }
        }

        private nonisolated static func readChunk(
            from handle: FileHandle,
            fileSize: UInt64,
            offset: UInt64,
            length: UInt64
        ) throws -> Data {
            let (end, overflow) = offset.addingReportingOverflow(length)
            guard !overflow, end <= fileSize, length <= UInt64(Int.max) else {
                throw ArchiveZipError.corruptArchive("ZIP read exceeds archive bounds.")
            }
            if length == 0 {
                return Data()
            }
            do {
                try handle.seek(toOffset: offset)
                guard let chunk = try handle.read(upToCount: Int(length)),
                      chunk.count == Int(length) else {
                    throw ArchiveZipError.corruptArchive("Unexpected end of ZIP archive.")
                }
                return chunk
            } catch let error as ArchiveZipError {
                throw error
            } catch {
                throw ArchiveZipError.ioFailure("Failed reading ZIP archive data.")
            }
        }
    }

    // MARK: - Path Sanitization

    /// Normalizes Windows separators and leading `./`, rejecting empty paths, NUL bytes,
    /// absolute paths, and `..` path traversal segments.
    nonisolated static func sanitizedEntryPath(_ rawPath: String) -> String? {
        guard !rawPath.isEmpty, !rawPath.contains("\0") else { return nil }
        var normalized = rawPath.replacingOccurrences(of: "\\", with: "/")
        guard !normalized.hasPrefix("/") else { return nil }
        while normalized.hasPrefix("./") {
            normalized.removeFirst(2)
        }
        guard !normalized.isEmpty, !normalized.hasPrefix("/") else { return nil }
        let components = normalized.split(separator: "/", omittingEmptySubsequences: false)
        var cleaned: [Substring] = []
        cleaned.reserveCapacity(components.count)
        for component in components {
            if component == ".." {
                return nil
            }
            if component == "." {
                continue
            }
            cleaned.append(component)
        }
        guard !cleaned.isEmpty else { return nil }
        let result = cleaned.joined(separator: "/")
        return result.isEmpty ? nil : result
    }

    // MARK: - Central Directory Parsing

    private struct CentralDirectoryInfo {
        let offset: UInt64
        let size: UInt64
        let entryCount: UInt64
    }

    private nonisolated static func locateCentralDirectory(
        fileSize: UInt64,
        read: (UInt64, UInt64) throws -> Data
    ) throws -> CentralDirectoryInfo {
        let tailMaxLen = min(fileSize, UInt64(22 + 65_535))
        let tailStart = fileSize - tailMaxLen
        let tail = try read(tailStart, tailMaxLen)

        guard let localEOCDOffset = findEndOfCentralDirectory(in: tail) else {
            throw ArchiveZipError.corruptArchive("Could not locate ZIP directory.")
        }
        let absoluteEOCDOffset = tailStart + UInt64(localEOCDOffset)

        var entryCount = UInt64(readUInt16(tail, at: localEOCDOffset + 10))
        var centralDirSize = UInt64(readUInt32(tail, at: localEOCDOffset + 12))
        var centralDirOffset = UInt64(readUInt32(tail, at: localEOCDOffset + 16))

        let needsZip64 = entryCount == 0xFFFF
            || centralDirSize == 0xFFFF_FFFF
            || centralDirOffset == 0xFFFF_FFFF

        if needsZip64, absoluteEOCDOffset >= 20 {
            let locatorOffset = absoluteEOCDOffset - 20
            let locator = try read(locatorOffset, 20)
            if readUInt32(locator, at: 0) == zip64EOCDLocatorSignature {
                let zip64EOCDOffset = readUInt64(locator, at: 8)
                let (zip64End, zip64Overflow) = zip64EOCDOffset.addingReportingOverflow(56)
                guard !zip64Overflow, zip64End <= fileSize else {
                    throw ArchiveZipError.corruptArchive("Corrupt Zip64 directory locator.")
                }
                let zip64Header = try read(zip64EOCDOffset, 56)
                guard readUInt32(zip64Header, at: 0) == zip64EOCDSignature else {
                    throw ArchiveZipError.corruptArchive("Invalid Zip64 end-of-central-directory record.")
                }
                entryCount = readUInt64(zip64Header, at: 32)
                centralDirSize = readUInt64(zip64Header, at: 40)
                centralDirOffset = readUInt64(zip64Header, at: 48)
            }
        }

        let (cdEnd, cdOverflow) = centralDirOffset.addingReportingOverflow(centralDirSize)
        guard entryCount <= UInt64(maxEntries),
              centralDirSize <= maxCentralDirectoryBytes,
              !cdOverflow,
              cdEnd <= fileSize else {
            throw ArchiveZipError.corruptArchive("Corrupt or oversized ZIP central directory.")
        }

        return CentralDirectoryInfo(
            offset: centralDirOffset,
            size: centralDirSize,
            entryCount: entryCount
        )
    }

    private nonisolated static func parseCentralDirectory(
        _ cdData: Data,
        declaredEntries: UInt64
    ) throws -> [Entry] {
        var entries: [Entry] = []
        entries.reserveCapacity(min(Int(min(declaredEntries, UInt64(maxEntries))), 256))

        var cursor = 0
        var scannedCount = 0
        let cdEnd = cdData.count

        while cursor + 46 <= cdEnd {
            guard readUInt32(cdData, at: cursor) == centralDirSignature else {
                throw ArchiveZipError.corruptArchive("Invalid ZIP central directory entry.")
            }

            scannedCount += 1
            if scannedCount > maxEntries {
                throw ArchiveZipError.sizeLimitExceeded("Archive contains too many entries.")
            }

            let bitFlag = readUInt16(cdData, at: cursor + 8)
            let compressionMethod = readUInt16(cdData, at: cursor + 10)
            var compressedSize = UInt64(readUInt32(cdData, at: cursor + 20))
            var uncompressedSize = UInt64(readUInt32(cdData, at: cursor + 24))
            let nameLength = Int(readUInt16(cdData, at: cursor + 28))
            let extraLength = Int(readUInt16(cdData, at: cursor + 30))
            let commentLength = Int(readUInt16(cdData, at: cursor + 32))
            var localHeaderOffset = UInt64(readUInt32(cdData, at: cursor + 42))

            let (nameStart, o1) = cursor.addingReportingOverflow(46)
            let (nameEnd, o2) = nameStart.addingReportingOverflow(nameLength)
            let (extraEnd, o3) = nameEnd.addingReportingOverflow(extraLength)
            let (nextCursor, o4) = extraEnd.addingReportingOverflow(commentLength)
            guard !o1, !o2, !o3, !o4, nextCursor <= cdEnd else {
                throw ArchiveZipError.corruptArchive("Truncated ZIP entry header.")
            }

            if compressedSize == 0xFFFF_FFFF
                || uncompressedSize == 0xFFFF_FFFF
                || localHeaderOffset == 0xFFFF_FFFF {
                parseZip64Extra(
                    in: cdData,
                    range: nameEnd..<extraEnd,
                    uncompressedSize: &uncompressedSize,
                    compressedSize: &compressedSize,
                    localHeaderOffset: &localHeaderOffset
                )
            }

            let nameData = cdData[nameStart..<nameEnd]
            if let rawName = String(data: nameData, encoding: .utf8) ?? String(data: nameData, encoding: .isoLatin1),
               let safeName = sanitizedEntryPath(rawName) {
                entries.append(Entry(
                    name: safeName,
                    compressionMethod: compressionMethod,
                    generalPurposeBitFlag: bitFlag,
                    compressedSize: compressedSize,
                    uncompressedSize: uncompressedSize,
                    localHeaderOffset: localHeaderOffset
                ))
            }

            cursor = nextCursor
        }

        return entries
    }

    private nonisolated static func extractEntry(
        _ entry: Entry,
        fileSize: UInt64,
        maxUncompressedBytes: Int,
        budget: ArchiveDecodeBudget,
        read: (UInt64, UInt64) throws -> Data
    ) throws -> Data {
        if entry.isEncrypted {
            throw ArchiveZipError.encryptedArchive
        }
        guard entry.uncompressedSize <= UInt64(maxUncompressedBytes) else {
            throw ArchiveZipError.sizeLimitExceeded("Archive entry exceeds size limit.")
        }

        let (localHeaderEnd, lhOverflow) = entry.localHeaderOffset.addingReportingOverflow(30)
        guard !lhOverflow, localHeaderEnd <= fileSize else {
            throw ArchiveZipError.corruptArchive("Invalid ZIP local header offset.")
        }

        let localHeader = try read(entry.localHeaderOffset, 30)
        guard readUInt32(localHeader, at: 0) == localHeaderSignature else {
            throw ArchiveZipError.corruptArchive("Invalid ZIP local file header.")
        }

        let localBitFlag = readUInt16(localHeader, at: 6)
        let localMethod = readUInt16(localHeader, at: 8)
        if (localBitFlag & 0x0001) != 0 || (localBitFlag & 0x0040) != 0 || localMethod == 99 {
            throw ArchiveZipError.encryptedArchive
        }

        let localNameLength = UInt64(readUInt16(localHeader, at: 26))
        let localExtraLength = UInt64(readUInt16(localHeader, at: 28))
        let (afterName, o1) = localHeaderEnd.addingReportingOverflow(localNameLength)
        let (payloadStart, o2) = afterName.addingReportingOverflow(localExtraLength)
        let (payloadEnd, o3) = payloadStart.addingReportingOverflow(entry.compressedSize)

        guard !o1, !o2, !o3, payloadEnd <= fileSize else {
            throw ArchiveZipError.corruptArchive("Truncated ZIP entry payload.")
        }

        // Guard against oversized compressed payloads before allocating
        let maxCompressedBytes = UInt64(maxUncompressedBytes) + 64 * 1024
        guard entry.compressedSize <= maxCompressedBytes else {
            throw ArchiveZipError.sizeLimitExceeded("Compressed ZIP entry exceeds safety limit.")
        }

        let payload = try read(payloadStart, entry.compressedSize)

        switch entry.compressionMethod {
        case 0:
            guard entry.compressedSize == entry.uncompressedSize else {
                throw ArchiveZipError.corruptArchive("Stored ZIP entry size mismatch.")
            }
            try budget.consume(
                payload.count,
                entryTotalSoFar: 0,
                compressedSourceBytes: payload.count
            )
            return payload
        case 8:
            return try inflateRawDeflate(
                payload,
                maxOutputBytes: maxUncompressedBytes,
                budget: budget
            )
        default:
            throw ArchiveZipError.unsupportedCompressionMethod(entry.compressionMethod)
        }
    }

    private nonisolated static func findEndOfCentralDirectory(in data: Data) -> Int? {
        guard data.count >= 22 else { return nil }
        let minOffset = max(0, data.count - 22 - 65_535)
        var offset = data.count - 22
        while offset >= minOffset {
            if readUInt32(data, at: offset) == eocdSignature {
                let commentLength = Int(readUInt16(data, at: offset + 20))
                if offset + 22 + commentLength == data.count {
                    return offset
                }
            }
            offset -= 1
        }
        return nil
    }

    private nonisolated static func parseZip64Extra(
        in data: Data,
        range: Range<Int>,
        uncompressedSize: inout UInt64,
        compressedSize: inout UInt64,
        localHeaderOffset: inout UInt64
    ) {
        var cursor = range.lowerBound
        while cursor + 4 <= range.upperBound {
            let headerID = readUInt16(data, at: cursor)
            let fieldSize = Int(readUInt16(data, at: cursor + 2))
            let (bodyStart, o1) = cursor.addingReportingOverflow(4)
            let (bodyEnd, o2) = bodyStart.addingReportingOverflow(fieldSize)
            guard !o1, !o2, bodyEnd <= range.upperBound else { break }

            if headerID == zip64ExtraHeaderID {
                var fieldCursor = bodyStart
                if uncompressedSize == 0xFFFF_FFFF, fieldCursor + 8 <= bodyEnd {
                    uncompressedSize = readUInt64(data, at: fieldCursor)
                    fieldCursor += 8
                }
                if compressedSize == 0xFFFF_FFFF, fieldCursor + 8 <= bodyEnd {
                    compressedSize = readUInt64(data, at: fieldCursor)
                    fieldCursor += 8
                }
                if localHeaderOffset == 0xFFFF_FFFF, fieldCursor + 8 <= bodyEnd {
                    localHeaderOffset = readUInt64(data, at: fieldCursor)
                }
                return
            }
            cursor = bodyEnd
        }
    }

    nonisolated static func inflateRawDeflate(
        _ compressed: Data,
        maxOutputBytes: Int,
        budget: ArchiveDecodeBudget? = nil
    ) throws -> Data {
        guard !compressed.isEmpty else { return Data() }

        let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummy.deallocate() }

        var stream = compression_stream(
            dst_ptr: dummy,
            dst_size: 0,
            src_ptr: dummy,
            src_size: 0,
            state: nil
        )
        let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard initStatus == COMPRESSION_STATUS_OK else {
            throw ArchiveZipError.corruptArchive("Could not initialize ZIP decompressor.")
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 64 * 1024
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuffer.deallocate() }

        var output = Data()
        let compressedCount = compressed.count

        try compressed.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.src_ptr = baseAddress
            stream.src_size = rawBuffer.count

            while true {
                let prevSrcSize = stream.src_size
                stream.dst_ptr = dstBuffer
                stream.dst_size = chunkSize

                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.dst_size

                if produced > 0 {
                    if let budget {
                        try budget.consume(
                            produced,
                            entryTotalSoFar: output.count,
                            compressedSourceBytes: compressedCount
                        )
                    } else {
                        let (nextCount, overflow) = output.count.addingReportingOverflow(produced)
                        guard !overflow, nextCount <= maxOutputBytes else {
                            throw ArchiveZipError.sizeLimitExceeded("Decompressed entry exceeds size limit.")
                        }
                    }
                    guard output.count + produced <= maxOutputBytes else {
                        throw ArchiveZipError.sizeLimitExceeded("Decompressed entry exceeds size limit.")
                    }
                    output.append(dstBuffer, count: produced)
                }

                switch status {
                case COMPRESSION_STATUS_OK:
                    // Guard against truncated/corrupt DEFLATE streams making zero forward progress
                    if produced == 0 && stream.src_size == prevSrcSize {
                        throw ArchiveZipError.corruptArchive("Truncated or stalled DEFLATE stream.")
                    }
                    continue
                case COMPRESSION_STATUS_END:
                    return
                default:
                    throw ArchiveZipError.corruptArchive("Could not decompress ZIP entry.")
                }
            }
        }

        return output
    }

    private nonisolated static func sliceData(
        _ data: Data,
        offset: UInt64,
        length: UInt64
    ) throws -> Data {
        let (end, overflow) = offset.addingReportingOverflow(length)
        guard !overflow, end <= UInt64(data.count), length <= UInt64(Int.max) else {
            throw ArchiveZipError.corruptArchive("ZIP offset exceeds data bounds.")
        }
        let startIdx = data.startIndex + Int(offset)
        let endIdx = startIdx + Int(length)
        return Data(data[startIdx..<endIdx])
    }

    private nonisolated static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    private nonisolated static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    private nonisolated static func readUInt64(_ data: Data, at offset: Int) -> UInt64 {
        UInt64(readUInt32(data, at: offset))
            | (UInt64(readUInt32(data, at: offset + 4)) << 32)
    }
}

// MARK: - Hardened XML Parser Helpers (XXE & Billion Laughs Guard)

extension XMLParser {
    nonisolated static func makeHardened(data: Data) -> XMLParser {
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        return parser
    }
}

/// Base `XMLParserDelegate` that aborts parsing on any DTD entity declaration
/// (blocking Billion Laughs / XXE expansion) and tracks a character scalar ceiling.
class HardenedXMLParserDelegate: NSObject, XMLParserDelegate {
    nonisolated static let maxAccumulatedScalars = 4_000_000

    nonisolated(unsafe) private(set) var abortedForSecurity = false
    nonisolated(unsafe) private var accumulatedScalars = 0

    nonisolated override init() {
        super.init()
    }

    nonisolated func recordScalars(_ string: String, parser: XMLParser) -> Bool {
        accumulatedScalars += string.unicodeScalars.count
        if accumulatedScalars > Self.maxAccumulatedScalars {
            abortedForSecurity = true
            parser.abortParsing()
            return false
        }
        return true
    }

    nonisolated func localElementName(_ elementName: String) -> String {
        if let colonIndex = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: colonIndex)...])
        }
        return elementName
    }

    nonisolated func attributeValue(_ attributes: [String: String], localName: String) -> String? {
        if let direct = attributes[localName] {
            return direct
        }
        let suffix = ":\(localName)"
        for (key, value) in attributes where key.hasSuffix(suffix) {
            return value
        }
        return nil
    }

    nonisolated func parser(
        _ parser: XMLParser,
        foundInternalEntityDeclarationWithName name: String,
        value: String?
    ) {
        abortedForSecurity = true
        parser.abortParsing()
    }

    nonisolated func parser(
        _ parser: XMLParser,
        foundExternalEntityDeclarationWithName name: String,
        publicID: String?,
        systemID: String?
    ) {
        abortedForSecurity = true
        parser.abortParsing()
    }

    nonisolated func parser(
        _ parser: XMLParser,
        foundUnparsedEntityDeclarationWithName name: String,
        publicID: String?,
        systemID: String?,
        notationName: String?
    ) {
        abortedForSecurity = true
        parser.abortParsing()
    }
}
