//
//  Zip64ArchiveWriter.swift
//  DanteSynthesisKit
//
//  Streaming pure-Swift + Apple Compression ZIP64 batch archive writer (`#104`):
//  - Streams entries in 64 KB chunks (zero full-file RAM buffering).
//  - Strictly PKWARE APPNOTE §4.3.9.2 compliant: patches exact CRC-32, sizes, and LFH ZIP64
//    extra field (`0x0001`) back into the Local File Header so both sequential (`libarchive` /
//    macOS Archive Utility / `bsdtar`) and random-access (`zipfile` / `unzip`) readers decode
//    both STORE and DEFLATE entries up to > 4 GiB cleanly with zero Bit-3 desync.
//  - Sets standard Unix POSIX permissions (`0o100644 << 16`) and UTF-8 flag (`0x0800`).
//  - Cross-platform collision-proof filename sanitizer preventing `..` traversal, duplicate
//    paths, trailing dots/spaces after truncation, and Windows reserved device names across
//    compound extensions (`CON.tar.gz`, `NUL.txt`, `COM1.wav`).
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
    case duplicateEntryPath(String)

    public var errorDescription: String? {
        switch self {
        case .cannotCreateArchive(let msg): return "Cannot create ZIP64 archive: \(msg)"
        case .cannotReadSourceFile(let msg): return "Cannot read file for ZIP64 archive: \(msg)"
        case .compressionFailed: return "DEFLATE compression stream failed."
        case .archiveAlreadyFinalized: return "ZIP64 archive has already been finalized."
        case .invalidEntryPath(let path): return "Unsafe ZIP64 entry path: \(path)"
        case .duplicateEntryPath(let path): return "Duplicate ZIP64 entry path: \(path)"
        }
    }
}

public final class Zip64ArchiveWriter {
    public static let chunkSizeBytes = 65_536
    private static let zip64Cutoff: UInt64 = 0xFFFF_FFFF
    private static let unixFileMode644: UInt32 = 0o100644 << 16

    private struct CentralRecord {
        let nameUTF8: Data
        let method: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let modTime: UInt16
        let modDate: UInt16
        let usedZip64LocalHeader: Bool
    }

    private let fileHandle: FileHandle
    private let forceZip64: Bool
    private var bytesWritten: UInt64 = 0
    private var records: [CentralRecord] = []
    private var seenPaths = Set<String>()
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
            #if os(iOS)
            try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destinationURL.path)
            #endif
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
        guard seenPaths.insert(sanitizedPath).inserted else {
            throw Zip64WriterError.duplicateEntryPath(sanitizedPath)
        }
        let resolvedMethod = method ?? Self.defaultMethod(forPath: sanitizedPath)

        guard let reader = try? FileHandle(forReadingFrom: sourceURL) else {
            throw Zip64WriterError.cannotReadSourceFile(sourceURL.lastPathComponent)
        }
        defer { try? reader.close() }

        let attrs = try? FileManager.default.attributesOfItem(atPath: sourceURL.path)
        let modDateVal = (attrs?[.modificationDate] as? Date) ?? Date()
        let fileSizeHint = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
        let (dosTime, dosDate) = Self.dosDateTime(from: modDateVal)

        try streamEntry(
            archivePath: sanitizedPath,
            method: resolvedMethod,
            dosTime: dosTime,
            dosDate: dosDate,
            expectedUncompressedSize: fileSizeHint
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
        guard seenPaths.insert(sanitizedPath).inserted else {
            throw Zip64WriterError.duplicateEntryPath(sanitizedPath)
        }
        let resolvedMethod = method ?? Self.defaultMethod(forPath: sanitizedPath)
        let (dosTime, dosDate) = Self.dosDateTime(from: modificationDate)

        var cursor = 0
        try streamEntry(
            archivePath: sanitizedPath,
            method: resolvedMethod,
            dosTime: dosTime,
            dosDate: dosDate,
            expectedUncompressedSize: UInt64(data.count)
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
            let needsZip64Size = rec.usedZip64LocalHeader || rec.uncompressedSize >= Self.zip64Cutoff || rec.compressedSize >= Self.zip64Cutoff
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
            Self.appendLE(UInt16(0x0800), to: &entry)      // Bit 11 (UTF-8); sizes/CRC patched directly in LFH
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
            Self.appendLE(Self.unixFileMode644, to: &entry) // Unix regular file 0644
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
            Self.appendLE(UInt16(0x032D), to: &z64)      // Version made by: Unix, ZIP 4.5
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

    // MARK: - Streaming Core (APPNOTE §4.3.9.2 Compliant LFH Patching)

    private func streamEntry(
        archivePath: String,
        method: ZipCompressionMethod,
        dosTime: UInt16,
        dosDate: UInt16,
        expectedUncompressedSize: UInt64,
        nextChunk: () throws -> Data?
    ) throws {
        let nameUTF8 = Data(archivePath.utf8)
        let localOffset = bytesWritten
        // Reserve 20-byte ZIP64 extra field in LFH whenever forceZip64 or large entry so sizes
        // can be patched cleanly in-place with zero Bit-3 ambiguity for STORE or DEFLATE readers.
        let useZip64LFH = forceZip64 || expectedUncompressedSize >= Self.zip64Cutoff
        let versionNeeded: UInt16 = useZip64LFH ? 45 : 20

        var lfh = Data()
        Self.appendLE(UInt32(0x0403_4b50), to: &lfh)
        Self.appendLE(versionNeeded, to: &lfh)
        Self.appendLE(UInt16(0x0800), to: &lfh) // Bit 11 (UTF-8), exact sizes patched after streaming
        Self.appendLE(method.rawValue, to: &lfh)
        Self.appendLE(dosTime, to: &lfh)
        Self.appendLE(dosDate, to: &lfh)
        Self.appendLE(UInt32(0), to: &lfh) // crc32 placeholder (offset +14)
        Self.appendLE(useZip64LFH ? UInt32(0xFFFF_FFFF) : UInt32(0), to: &lfh) // compressed placeholder (+18)
        Self.appendLE(useZip64LFH ? UInt32(0xFFFF_FFFF) : UInt32(0), to: &lfh) // uncompressed placeholder (+22)
        Self.appendLE(UInt16(nameUTF8.count), to: &lfh)
        Self.appendLE(useZip64LFH ? UInt16(20) : UInt16(0), to: &lfh) // ZIP64 extra field = 4 + 16 bytes
        lfh.append(nameUTF8)
        if useZip64LFH {
            Self.appendLE(UInt16(0x0001), to: &lfh)
            Self.appendLE(UInt16(16), to: &lfh)
            Self.appendLE(UInt64(0), to: &lfh) // uncompressedSize placeholder
            Self.appendLE(UInt64(0), to: &lfh) // compressedSize placeholder
        }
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
        let endOfEntryOffset = bytesWritten

        // Patch exact CRC-32 and sizes directly into the Local File Header
        try fileHandle.seek(toOffset: localOffset + 14)
        var patch = Data()
        Self.appendLE(finalCRC, to: &patch)
        if useZip64LFH {
            Self.appendLE(UInt32(0xFFFF_FFFF), to: &patch)
            Self.appendLE(UInt32(0xFFFF_FFFF), to: &patch)
            try fileHandle.write(contentsOf: patch)

            let zip64PayloadOffset = localOffset + 30 + UInt64(nameUTF8.count) + 4
            try fileHandle.seek(toOffset: zip64PayloadOffset)
            var z64Sizes = Data()
            Self.appendLE(uncompressedSize, to: &z64Sizes)
            Self.appendLE(compressedSize, to: &z64Sizes)
            try fileHandle.write(contentsOf: z64Sizes)
        } else {
            Self.appendLE(UInt32(compressedSize), to: &patch)
            Self.appendLE(UInt32(uncompressedSize), to: &patch)
            try fileHandle.write(contentsOf: patch)
        }
        try fileHandle.seek(toOffset: endOfEntryOffset)

        records.append(CentralRecord(
            nameUTF8: nameUTF8,
            method: method.rawValue,
            crc32: finalCRC,
            compressedSize: compressedSize,
            uncompressedSize: uncompressedSize,
            localHeaderOffset: localOffset,
            modTime: dosTime,
            modDate: dosDate,
            usedZip64LocalHeader: useZip64LFH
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
    /// strips `/ \ : * ? " < > |`, control chars, `..`, truncates to <= 64 chars BEFORE final
    /// trailing dot/space trim, and neutralizes Windows reserved device stems even with compound
    /// extensions (`CON.tar.gz` -> `_CON.tar.gz`, `NUL.txt` -> `_NUL.txt`).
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
        while cleaned.contains("--") {
            cleaned = cleaned.replacingOccurrences(of: "--", with: "-")
        }
        cleaned = String(cleaned.prefix(64))
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: ". \t\n\r-"))
        if cleaned.isEmpty {
            cleaned = fallback
        }
        // Windows reserves device names matching the stem before the FIRST dot (even with trailing spaces)!
        let firstStem = cleaned.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? cleaned
        if windowsReservedBasenames.contains(firstStem.trimmingCharacters(in: .whitespaces).uppercased()) {
            cleaned = "_\(cleaned)"
        }
        return cleaned
    }

    /// Generates a deterministic, collision-proof folder prefix `01-<slug>-<shortUUID>` for batch exports.
    public static func batchFolderName(index: Int, title: String, scriptID: UUID) -> String {
        let rawSlug = sanitizeFilenameComponent(title, fallback: "script")
        var collapsed = ""
        var prevWasDash = false
        for ch in rawSlug {
            if ch.isWhitespace || ch == "-" {
                if !prevWasDash && !collapsed.isEmpty {
                    collapsed.append("-")
                    prevWasDash = true
                }
            } else {
                collapsed.append(ch)
                prevWasDash = false
            }
        }
        let slug = collapsed.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let safeSlug = slug.isEmpty ? "script" : slug
        let shortID = String(scriptID.uuidString.prefix(8)).lowercased()
        return String(format: "%02d-%@-%@", max(1, index), safeSlug, shortID)
    }

    private static func validateArchivePath(_ path: String) throws -> String {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        if normalized.hasPrefix("/") || normalized.isEmpty {
            throw Zip64WriterError.invalidEntryPath(path)
        }
        let rawSegments = normalized.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !rawSegments.isEmpty else {
            throw Zip64WriterError.invalidEntryPath(path)
        }
        var safeSegments: [String] = []
        for seg in rawSegments {
            // Explicitly reject empty, ".", or ".." path traversal segments
            if seg.isEmpty || seg == "." || seg == ".." {
                throw Zip64WriterError.invalidEntryPath(path)
            }
            safeSegments.append(sanitizeFilenameComponent(seg, fallback: "item"))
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
