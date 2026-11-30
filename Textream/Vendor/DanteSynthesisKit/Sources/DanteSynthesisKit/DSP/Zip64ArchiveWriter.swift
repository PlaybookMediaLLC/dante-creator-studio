//
//  Zip64ArchiveWriter.swift
//  DanteSynthesisKit
//
//  Streaming pure-Swift + Apple Compression ZIP64 batch archive writer (`#104`):
//  - Streams entries in 64 KB chunks (zero full-file RAM buffering).
//  - Supports > 4 GiB archives via ZIP64 extra field (`0x0001`), ZIP64 EOCD (`0x06064b50`),
//    ZIP64 EOCD Locator (`0x07064b50`), and UTF-8 filename flag (`0x0800`).
//  - Uses STORE (method 0) for already-compressed/large media (`.wav`, `.m4a`) and
//    raw DEFLATE (`COMPRESSION_ZLIB`, method 8) for text/captions/manifests.
//  - Cross-platform collision-proof filename sanitizer preventing path traversal and
//    Windows reserved device names (`CON`, `NUL`, `PRN`, `AUX`, `COM1-9`, `LPT1-9`).
//

import Compression
import Foundation

public enum ZipCompressionMethod: UInt16, Sendable {
    case store = 0
    case deflate = 8
}

public enum Zip64WriterError: Error, LocalizedError, Equatable, Sendable {
    case cannotCreateArchive(String)
    case cannotReadSourceFile(String)
    case compressionFailed
    case archiveAlreadyFinalized
    case invalidEntryPath(String)

    public var errorDescription: String? {
        switch self {
        case .cannotCreateArchive(let msg): return "Cannot create ZIP64 archive: \(msg)"
        case .cannotReadSourceFile(let msg): return "Cannot read file for ZIP64 archive: \(msg)"
        case .compressionFailed: return "DEFLATE compression stream failed."
        case .archiveAlreadyFinalized: return "ZIP64 archive has already been finalized."
        case .invalidEntryPath(let path): return "Unsafe ZIP64 entry path: \(path)"
        }
    }
}

public final class Zip64ArchiveWriter {
    public static let chunkSizeBytes = 65_536
    private static let zip64Cutoff: UInt64 = 0xFFFF_FFFF

    private struct CentralRecord {
        let nameUTF8: Data
        let method: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let modTime: UInt16
        let modDate: UInt16
    }

    private let fileHandle: FileHandle
    private let forceZip64: Bool
    private var bytesWritten: UInt64 = 0
    private var records: [CentralRecord] = []
    private var isFinalized = false

    public init(destinationURL: URL, forceZip64: Bool = false) throws {
        self.forceZip64 = forceZip64
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            guard fm.createFile(atPath: destinationURL.path, contents: nil) else {
                throw Zip64WriterError.cannotCreateArchive("FileManager.createFile returned false.")
            }
            self.fileHandle = try FileHandle(forWritingTo: destinationURL)
        } catch let err as Zip64WriterError {
            throw err
        } catch {
            throw Zip64WriterError.cannotCreateArchive(error.localizedDescription)
        }
    }

    deinit {
        if !isFinalized {
            try? fileHandle.close()
        }
    }

    /// Streams a file from disk into the archive in 64 KB chunks without loading the whole file into RAM.
    public func addFile(
        at sourceURL: URL,
        archivePath: String,
        method: ZipCompressionMethod? = nil
    ) throws {
        guard !isFinalized else { throw Zip64WriterError.archiveAlreadyFinalized }
        let sanitizedPath = try Self.validateArchivePath(archivePath)
        let resolvedMethod = method ?? Self.defaultMethod(forPath: sanitizedPath)

        guard let reader = try? FileHandle(forReadingFrom: sourceURL) else {
            throw Zip64WriterError.cannotReadSourceFile(sourceURL.lastPathComponent)
        }
        defer { try? reader.close() }

        let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let modDateVal = (attrs?[.modificationDate] as? Date) ?? Date()
        let (dosTime, dosDate) = Self.dosDateTime(from: modDateVal)

        try streamEntry(
            archivePath: sanitizedPath,
            method: resolvedMethod,
            dosTime: dosTime,
            dosDate: dosDate
        ) {
            try reader.read(upToCount: Self.chunkSizeBytes)
        }
    }

    /// Adds an in-memory Data payload (e.g. captions, FCPXML, JSON manifest) into the archive.
    public func addData(
        _ data: Data,
        archivePath: String,
        method: ZipCompressionMethod? = nil,
        modificationDate: Date = Date()
    ) throws {
        guard !isFinalized else { throw Zip64WriterError.archiveAlreadyFinalized }
        let sanitizedPath = try Self.validateArchivePath(archivePath)
        let resolvedMethod = method ?? Self.defaultMethod(forPath: sanitizedPath)
        let (dosTime, dosDate) = Self.dosDateTime(from: modificationDate)

        var cursor = 0
        try streamEntry(
            archivePath: sanitizedPath,
            method: resolvedMethod,
            dosTime: dosTime,
            dosDate: dosDate
        ) {
            guard cursor < data.count else { return nil }
            let end = min(data.count, cursor + Self.chunkSizeBytes)
            let chunk = data.subdata(in: cursor..<end)
            cursor = end
            return chunk
        }
    }

    /// Writes Central Directory, ZIP64 EOCD + Locator (when needed or forced), and EOCD, then closes the file.
    public func finalize() throws {
        guard !isFinalized else { throw Zip64WriterError.archiveAlreadyFinalized }
        defer {
            isFinalized = true
            try? fileHandle.close()
        }

        let cdOffset = bytesWritten
        for rec in records {
            var entry = Data()
            let needsZip64Size = forceZip64 || rec.uncompressedSize >= Self.zip64Cutoff || rec.compressedSize >= Self.zip64Cutoff
            let needsZip64Offset = forceZip64 || rec.localHeaderOffset >= Self.zip64Cutoff

            var extra = Data()
            if needsZip64Size || needsZip64Offset {
                var fieldPayload = Data()
                if needsZip64Size {
                    Self.appendLE(rec.uncompressedSize, to: &fieldPayload)
                    Self.appendLE(rec.compressedSize, to: &fieldPayload)
                }
                if needsZip64Offset {
                    Self.appendLE(rec.localHeaderOffset, to: &fieldPayload)
                }
                Self.appendLE(UInt16(0x0001), to: &extra)
                Self.appendLE(UInt16(fieldPayload.count), to: &extra)
                extra.append(fieldPayload)
            }

            let versionNeeded: UInt16 = (needsZip64Size || needsZip64Offset) ? 45 : 20
            Self.appendLE(UInt32(0x0201_4b50), to: &entry) // Central Directory signature
            Self.appendLE(UInt16(0x032D), to: &entry)      // Version made by: Unix, ZIP 4.5
            Self.appendLE(versionNeeded, to: &entry)
            Self.appendLE(UInt16(0x0808), to: &entry)      // Bit 3 (data descriptor) + Bit 11 (UTF-8)
            Self.appendLE(rec.method, to: &entry)
            Self.appendLE(rec.modTime, to: &entry)
            Self.appendLE(rec.modDate, to: &entry)
            Self.appendLE(rec.crc32, to: &entry)
            Self.appendLE(needsZip64Size ? UInt32(0xFFFF_FFFF) : UInt32(rec.compressedSize), to: &entry)
            Self.appendLE(needsZip64Size ? UInt32(0xFFFF_FFFF) : UInt32(rec.uncompressedSize), to: &entry)
            Self.appendLE(UInt16(rec.nameUTF8.count), to: &entry)
            Self.appendLE(UInt16(extra.count), to: &entry)
            Self.appendLE(UInt16(0), to: &entry)           // comment length
            Self.appendLE(UInt16(0), to: &entry)           // disk number start
            Self.appendLE(UInt16(0), to: &entry)           // internal file attrs
            Self.appendLE(UInt32(0), to: &entry)           // external file attrs
            Self.appendLE(needsZip64Offset ? UInt32(0xFFFF_FFFF) : UInt32(rec.localHeaderOffset), to: &entry)
            entry.append(rec.nameUTF8)
            entry.append(extra)
            try writeData(entry)
        }

        let cdSize = bytesWritten - cdOffset
        let entryCount = UInt64(records.count)
        let needsZip64EOCD = forceZip64
            || entryCount >= 0xFFFF
            || cdSize >= Self.zip64Cutoff
            || cdOffset >= Self.zip64Cutoff

        if needsZip64EOCD {
            let zip64EOCDOffset = bytesWritten
            var z64 = Data()
            Self.appendLE(UInt32(0x0606_4b50), to: &z64) // ZIP64 EOCD signature
            Self.appendLE(UInt64(44), to: &z64)          // Size of remaining ZIP64 EOCD record
            Self.appendLE(UInt16(45), to: &z64)          // Version made by
            Self.appendLE(UInt16(45), to: &z64)          // Version needed
            Self.appendLE(UInt32(0), to: &z64)           // Disk number
            Self.appendLE(UInt32(0), to: &z64)           // Disk with start of CD
            Self.appendLE(entryCount, to: &z64)          // Total entries on this disk
            Self.appendLE(entryCount, to: &z64)          // Total entries
            Self.appendLE(cdSize, to: &z64)              // Size of CD
            Self.appendLE(cdOffset, to: &z64)            // Offset of CD
            try writeData(z64)

            var locator = Data()
            Self.appendLE(UInt32(0x0706_4b50), to: &locator) // ZIP64 EOCD Locator signature
            Self.appendLE(UInt32(0), to: &locator)           // Disk with ZIP64 EOCD
            Self.appendLE(zip64EOCDOffset, to: &locator)
            Self.appendLE(UInt32(1), to: &locator)           // Total disks
            try writeData(locator)
        }

        var eocd = Data()
        Self.appendLE(UInt32(0x0605_4b50), to: &eocd)
        Self.appendLE(UInt16(0), to: &eocd)
        Self.appendLE(UInt16(0), to: &eocd)
        Self.appendLE(needsZip64EOCD ? UInt16(0xFFFF) : UInt16(entryCount), to: &eocd)
        Self.appendLE(needsZip64EOCD ? UInt16(0xFFFF) : UInt16(entryCount), to: &eocd)
        Self.appendLE(needsZip64EOCD ? UInt32(0xFFFF_FFFF) : UInt32(cdSize), to: &eocd)
        Self.appendLE(needsZip64EOCD ? UInt32(0xFFFF_FFFF) : UInt32(cdOffset), to: &eocd)
        Self.appendLE(UInt16(0), to: &eocd)
        try writeData(eocd)
    }

    // MARK: - Streaming Core

    private func streamEntry(
        archivePath: String,
        method: ZipCompressionMethod,
        dosTime: UInt16,
        dosDate: UInt16,
        nextChunk: () throws -> Data?
    ) throws {
        let nameUTF8 = Data(archivePath.utf8)
        let localOffset = bytesWritten

        // Local File Header with Bit 3 (data descriptor) + Bit 11 (UTF-8) so we stream in 1 pass
        // without seeking backward; version 45 declares ZIP64 data descriptor compatibility.
        var lfh = Data()
        Self.appendLE(UInt32(0x0403_4b50), to: &lfh)
        Self.appendLE(UInt16(45), to: &lfh)           // version needed (4.5 for ZIP64)
        Self.appendLE(UInt16(0x0808), to: &lfh)       // bit 3 (data descriptor) | bit 11 (UTF-8)
        Self.appendLE(method.rawValue, to: &lfh)
        Self.appendLE(dosTime, to: &lfh)
        Self.appendLE(dosDate, to: &lfh)
        Self.appendLE(UInt32(0), to: &lfh)            // crc32 deferred to data descriptor
        Self.appendLE(UInt32(0), to: &lfh)            // compressed size deferred
        Self.appendLE(UInt32(0), to: &lfh)            // uncompressed size deferred
        Self.appendLE(UInt16(nameUTF8.count), to: &lfh)
        Self.appendLE(UInt16(0), to: &lfh)            // extra length
        lfh.append(nameUTF8)
        try writeData(lfh)

        var crc: UInt32 = 0xFFFF_FFFF
        var uncompressedSize: UInt64 = 0
        var compressedSize: UInt64 = 0

        switch method {
        case .store:
            while let chunk = try nextChunk(), !chunk.isEmpty {
                crc = Self.updateCRC32(crc, data: chunk)
                uncompressedSize += UInt64(chunk.count)
                compressedSize += UInt64(chunk.count)
                try writeData(chunk)
            }

        case .deflate:
            let dummyPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
            defer { dummyPtr.deallocate() }
            var stream = compression_stream(
                dst_ptr: dummyPtr,
                dst_size: 0,
                src_ptr: UnsafePointer(dummyPtr),
                src_size: 0,
                state: nil
            )
            let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB)
            guard initStatus == COMPRESSION_STATUS_OK else {
                throw Zip64WriterError.compressionFailed
            }
            defer { compression_stream_destroy(&stream) }

            let dstCapacity = Self.chunkSizeBytes
            let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
            defer { dstBuffer.deallocate() }

            var reachedEOF = false
            while !reachedEOF {
                let chunk = try nextChunk()
                if let chunk, !chunk.isEmpty {
                    crc = Self.updateCRC32(crc, data: chunk)
                    uncompressedSize += UInt64(chunk.count)
                    try chunk.withUnsafeBytes { rawBuf in
                        guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                        stream.src_ptr = base
                        stream.src_size = chunk.count
                        while stream.src_size > 0 {
                            stream.dst_ptr = dstBuffer
                            stream.dst_size = dstCapacity
                            let status = compression_stream_process(&stream, 0)
                            guard status == COMPRESSION_STATUS_OK || status == COMPRESSION_STATUS_END else {
                                throw Zip64WriterError.compressionFailed
                            }
                            let produced = dstCapacity - stream.dst_size
                            if produced > 0 {
                                compressedSize += UInt64(produced)
                                try writeData(Data(bytes: dstBuffer, count: produced))
                            }
                        }
                    }
                } else {
                    reachedEOF = true
                    stream.src_ptr = UnsafePointer(dummyPtr)
                    stream.src_size = 0
                    while true {
                        stream.dst_ptr = dstBuffer
                        stream.dst_size = dstCapacity
                        let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                        let produced = dstCapacity - stream.dst_size
                        if produced > 0 {
                            compressedSize += UInt64(produced)
                            try writeData(Data(bytes: dstBuffer, count: produced))
                        }
                        if status == COMPRESSION_STATUS_END {
                            break
                        }
                        if status == COMPRESSION_STATUS_ERROR {
                            throw Zip64WriterError.compressionFailed
                        }
                    }
                }
            }
        }

        let finalCRC = crc ^ 0xFFFF_FFFF
        let use64BitDescriptor = forceZip64 || compressedSize >= Self.zip64Cutoff || uncompressedSize >= Self.zip64Cutoff
        var dd = Data()
        Self.appendLE(UInt32(0x0807_4b50), to: &dd)
        Self.appendLE(finalCRC, to: &dd)
        if use64BitDescriptor {
            Self.appendLE(compressedSize, to: &dd)
            Self.appendLE(uncompressedSize, to: &dd)
        } else {
            Self.appendLE(UInt32(compressedSize), to: &dd)
            Self.appendLE(UInt32(uncompressedSize), to: &dd)
        }
        try writeData(dd)

        records.append(CentralRecord(
            nameUTF8: nameUTF8,
            method: method.rawValue,
            crc32: finalCRC,
            compressedSize: compressedSize,
            uncompressedSize: uncompressedSize,
            localHeaderOffset: localOffset,
            modTime: dosTime,
            modDate: dosDate
        ))
    }

    private func writeData(_ data: Data) throws {
        guard !data.isEmpty else { return }
        try fileHandle.write(contentsOf: data)
        bytesWritten += UInt64(data.count)
    }

    // MARK: - Cross-Platform Collision-Proof Filename Sanitization

    private static let windowsReservedBasenames: Set<String> = [
        "CON", "PRN", "AUX", "NUL",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    ]

    /// Sanitizes a single path component for macOS, iOS, Linux, and Windows filesystems:
    /// strips `/ \ : * ? " < > |`, control chars, `..`, trailing dots/spaces, and neutralizes
    /// Windows reserved device basenames (`CON`, `NUL`, `PRN`, `AUX`, `COM1-9`, `LPT1-9`).
    public static func sanitizeFilenameComponent(_ raw: String, fallback: String = "untitled") -> String {
        let forbidden: Set<Unicode.Scalar> = ["/", "\\", ":", "*", "?", "\"", "<", ">", "|"]
        var cleaned = ""
        for scalar in raw.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F || forbidden.contains(scalar) {
                cleaned.append("-")
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }
        cleaned = cleaned.replacingOccurrences(of: "..", with: "-")
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n\r"))
        while cleaned.contains("--") {
            cleaned = cleaned.replacingOccurrences(of: "--", with: "-")
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if cleaned.isEmpty {
            cleaned = fallback
        }
        if windowsReservedBasenames.contains(cleaned.uppercased()) {
            cleaned = "_\(cleaned)"
        }
        return String(cleaned.prefix(64))
    }

    /// Generates a deterministic, collision-proof folder prefix `01-<slug>-<shortUUID>` for batch exports.
    public static func batchFolderName(index: Int, title: String, scriptID: UUID) -> String {
        let slug = sanitizeFilenameComponent(title, fallback: "script")
        let shortID = String(scriptID.uuidString.prefix(8)).lowercased()
        return String(format: "%02d-%@-%@", max(1, index), slug, shortID)
    }

    private static func validateArchivePath(_ path: String) throws -> String {
        let normalized = path
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !normalized.isEmpty else {
            throw Zip64WriterError.invalidEntryPath(path)
        }
        let segments = normalized.split(separator: "/").map(String.init)
        guard !segments.isEmpty else {
            throw Zip64WriterError.invalidEntryPath(path)
        }
        let safeSegments = segments.map { seg -> String in
            let parts = seg.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count >= 2, let ext = parts.last, !ext.isEmpty {
                let base = parts.dropLast().joined(separator: ".")
                let safeBase = sanitizeFilenameComponent(base, fallback: "file")
                let safeExt = sanitizeFilenameComponent(String(ext), fallback: "bin")
                return "\(safeBase).\(safeExt)"
            }
            return sanitizeFilenameComponent(seg, fallback: "item")
        }
        return safeSegments.joined(separator: "/")
    }

    private static func defaultMethod(forPath path: String) -> ZipCompressionMethod {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "wav", "m4a", "mp3", "aac", "flac", "mp4", "mov", "zip", "png", "jpg", "jpeg":
            return .store
        default:
            return .deflate
        }
    }

    // MARK: - IEEE 802.3 CRC-32 & DOS DateTime

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    public static func computeCRC32(_ data: Data) -> UInt32 {
        updateCRC32(0xFFFF_FFFF, data: data) ^ 0xFFFF_FFFF
    }

    private static func updateCRC32(_ crc: UInt32, data: Data) -> UInt32 {
        var c = crc
        for byte in data {
            let idx = Int((c ^ UInt32(byte)) & 0xFF)
            c = crc32Table[idx] ^ (c >> 8)
        }
        return c
    }

    private static func dosDateTime(from date: Date) -> (UInt16, UInt16) {
        let cal = Calendar(identifier: .gregorian)
        let comps = cal.dateComponents(in: TimeZone(secondsFromGMT: 0) ?? .current, from: date)
        let year = max(1980, min(2107, comps.year ?? 2026))
        let month = max(1, min(12, comps.month ?? 1))
        let day = max(1, min(31, comps.day ?? 1))
        let hour = max(0, min(23, comps.hour ?? 0))
        let minute = max(0, min(59, comps.minute ?? 0))
        let second = max(0, min(59, comps.second ?? 0))
        let dosTime = UInt16((hour << 11) | (minute << 5) | (second / 2))
        let dosDate = UInt16(((year - 1980) << 9) | (month << 5) | day)
        return (dosTime, dosDate)
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
