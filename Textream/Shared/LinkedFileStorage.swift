//
//  LinkedFileStorage.swift
//  Dante for Creators
//
//  Hardened OS/filesystem layer for Two-Way Local File Sync (Issue #42):
//  - Cross-platform security-scoped bookmark creation/resolution (#if os(macOS)
//    entitlement-gated `.withSecurityScope`; iOS `.minimalBookmark` inside active
//    scoped access) + Trash detection (`FileManager.getRelationship`).
//  - Non-blocking, symlink-safe (`O_NOFOLLOW` + `fstat(S_IFREG)`) POSIX reads with
//    4 MB cap, iCloud ubiquitous pre-check, and transient mid-write stability retry.
//  - Coordinated writes with pre-write SHA-256 + `(st_dev, st_ino)` optimistic lock
//    and zero-`O_TRUNC` sandbox in-place fallback (`O_RDWR` + `fsync` + `ftruncate`).
//  - Hardened `linked-files.json` sidecar persistence (`0o700` dir, `0o600` atomic
//    temp-file+rename, iOS file protection, `isExcludedFromBackup = true`, lossy
//    per-record decoding).
//

import Foundation
#if os(macOS)
import Security
#endif
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Transfer Value Types

nonisolated struct LinkedFileResolvedBookmark: Equatable, Sendable {
    let url: URL
    let refreshedBookmarkData: Data?
    let displayFileName: String
    let parentDisplay: String
}

nonisolated struct LinkedFileStatIdentity: Equatable, Hashable, Sendable {
    let deviceID: Int64
    let inode: UInt64
    let fileSize: Int64
    let modifiedAt: Date?
    let posixMode: UInt16
    let mtimeSec: Int64
    let mtimeNsec: Int64

    nonisolated init(
        deviceID: Int64,
        inode: UInt64,
        fileSize: Int64,
        modifiedAt: Date?,
        posixMode: UInt16 = 0o644,
        mtimeSec: Int64 = 0,
        mtimeNsec: Int64 = 0
    ) {
        self.deviceID = deviceID
        self.inode = inode
        self.fileSize = fileSize
        self.modifiedAt = modifiedAt
        self.posixMode = posixMode
        self.mtimeSec = mtimeSec
        self.mtimeNsec = mtimeNsec
    }

    nonisolated var canonicalID: String {
        "\(deviceID):\(inode)"
    }
}

nonisolated struct LinkedFileReadResult: Equatable, Sendable {
    let document: LinkedMarkdownDecodedDocument
    let stat: LinkedFileStatIdentity
}

nonisolated struct LinkedFileWriteResult: Equatable, Sendable {
    let newDiskHash: String
    let stat: LinkedFileStatIdentity
    let didReplaceInode: Bool
}

nonisolated struct LinkedFileMetadataProbe: Equatable, Sendable {
    let stat: LinkedFileStatIdentity
    let isOfflineInCloud: Bool
}

// MARK: - Injectable File I/O Service Protocol

nonisolated protocol LinkedFileIOServicing: Sendable {
    func createBookmark(for url: URL) throws -> Data
    func resolveBookmark(_ data: Data) throws -> LinkedFileResolvedBookmark
    func probeFile(at url: URL) throws -> LinkedFileMetadataProbe
    func readFile(at url: URL, previouslyNonEmpty: Bool) throws -> LinkedFileReadResult
    func writeFile(
        at url: URL,
        pages: [String],
        expectedDiskHash: String?,
        forceOverwrite: Bool
    ) throws -> LinkedFileWriteResult
    func isInTrash(_ url: URL) -> Bool
    func requestCloudDownload(at url: URL)
}

// MARK: - Security-Scoped Access Helper

nonisolated enum LinkedFileBookmarkHelper {
    #if os(macOS)
    nonisolated static func processHasEntitlement(_ key: String) -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        guard let value = SecTaskCopyValueForEntitlement(task, key as CFString, nil) else {
            return false
        }
        return (value as? Bool) == true
    }

    nonisolated static var isProcessSandboxed: Bool {
        processHasEntitlement("com.apple.security.app-sandbox")
    }

    nonisolated static var hasAppScopeBookmarkEntitlement: Bool {
        processHasEntitlement("com.apple.security.files.bookmarks.app-scope")
    }
    #endif

    nonisolated static func withSecurityScopedAccess<T>(
        _ url: URL,
        _ body: () throws -> T
    ) rethrows -> T {
        let didStart = url.startAccessingSecurityScopedResource()
        defer {
            if didStart {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return try body()
    }

    nonisolated static func createBookmark(for url: URL) throws -> Data {
        guard url.isFileURL else {
            throw LinkedFileError.unsupportedFileType
        }
        return try withSecurityScopedAccess(url) {
            // Guard against symlink-to-bookmark escalation (SEC-3): verify target is a real regular file
            // both before and after calling URL.bookmarkData.
            let preStat = try lstatRegularFileIdentity(at: url)
            let created: Data
            #if os(macOS)
            if hasAppScopeBookmarkEntitlement {
                do {
                    created = try url.bookmarkData(
                        options: [.withSecurityScope],
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    )
                } catch {
                    // Read-only files (e.g. 0o444 or read-only volumes) reject read-write scoped
                    // bookmarks with EACCES; fall back to read-only security scope so watch mode works.
                    do {
                        created = try url.bookmarkData(
                            options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                            includingResourceValuesForKeys: nil,
                            relativeTo: nil
                        )
                    } catch {
                        if isProcessSandboxed {
                            throw LinkedFileError.bookmarkCreationFailed
                        }
                        do {
                            created = try url.bookmarkData(
                                options: [],
                                includingResourceValuesForKeys: nil,
                                relativeTo: nil
                            )
                        } catch {
                            throw LinkedFileError.bookmarkCreationFailed
                        }
                    }
                }
            } else if isProcessSandboxed {
                // Fail closed in App Sandbox if app-scope bookmark entitlement is missing (SEC-7).
                throw LinkedFileError.bookmarkCreationFailed
            } else {
                do {
                    created = try url.bookmarkData(
                        options: [],
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    )
                } catch {
                    throw LinkedFileError.bookmarkCreationFailed
                }
            }
            #else
            do {
                created = try url.bookmarkData(
                    options: [.minimalBookmark],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
            } catch {
                do {
                    created = try url.bookmarkData(
                        options: [],
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    )
                } catch {
                    throw LinkedFileError.bookmarkCreationFailed
                }
            }
            #endif
            let postStat = try lstatRegularFileIdentity(at: url)
            guard preStat.deviceID == postStat.deviceID && preStat.inode == postStat.inode else {
                throw LinkedFileError.nonRegularOrUnsafeFile
            }
            return created
        }
    }

    private nonisolated static func lstatRegularFileIdentity(at url: URL) throws -> (deviceID: Int64, inode: UInt64) {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &st)
        }
        guard rc == 0 else {
            throw LinkedFileError.fileMissing
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw LinkedFileError.nonRegularOrUnsafeFile
        }
        return (Int64(st.st_dev), UInt64(st.st_ino))
    }

    nonisolated static func resolveBookmark(_ data: Data) throws -> LinkedFileResolvedBookmark {
        guard !data.isEmpty, data.count <= LinkedMarkdownCodec.maxBookmarkBytes else {
            throw LinkedFileError.bookmarkResolutionFailed
        }

        var isStale = false
        let resolvedURL: URL

        #if os(macOS)
        do {
            resolvedURL = try URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope, .withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            if isProcessSandboxed {
                throw LinkedFileError.bookmarkResolutionFailed
            }
            do {
                resolvedURL = try URL(
                    resolvingBookmarkData: data,
                    options: [.withoutUI],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                )
            } catch {
                throw LinkedFileError.bookmarkResolutionFailed
            }
        }
        #else
        do {
            resolvedURL = try URL(
                resolvingBookmarkData: data,
                options: [.withoutUI],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        } catch {
            throw LinkedFileError.bookmarkResolutionFailed
        }
        #endif

        // Validate Trash, internal storage, and file extension INSIDE security-scoped access
        // BEFORE refreshing any stale bookmark (SEC-3).
        return try withSecurityScopedAccess(resolvedURL) {
            if isInTrash(resolvedURL) {
                throw LinkedFileError.fileMovedToTrash
            }
            if isInsideInternalAppSupport(resolvedURL) {
                throw LinkedFileError.selfLinkForbidden
            }
            let logicalExt = logicalExtensionForValidation(url: resolvedURL)
            guard LinkedScriptFileFormat.isSupported(pathExtension: logicalExt) else {
                throw LinkedFileError.unsupportedFileType
            }

            var refreshedData: Data?
            if isStale {
                refreshedData = try? createBookmark(for: resolvedURL)
            }

            return LinkedFileResolvedBookmark(
                url: resolvedURL,
                refreshedBookmarkData: refreshedData,
                displayFileName: LinkedMarkdownCodec.sanitizeDisplayFileName(resolvedURL.lastPathComponent),
                parentDisplay: LinkedMarkdownCodec.abbreviatedParentDisplay(for: resolvedURL)
            )
        }
    }

    nonisolated static func logicalExtensionForValidation(url: URL) -> String {
        let name = url.lastPathComponent
        if name.hasPrefix(".") && name.hasSuffix(".icloud") && name.count > 8 {
            let inner = String(name.dropFirst().dropLast(".icloud".count))
            return URL(fileURLWithPath: inner).pathExtension
        }
        return url.pathExtension
    }

    /// Detects files moved into the user's Trash or an external volume's `.Trashes`
    /// directory so Dante never silently keeps syncing a trashed file.
    nonisolated static func isInTrash(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        var relationship: FileManager.URLRelationship = .other
        if (try? FileManager.default.getRelationship(
            &relationship,
            of: .trashDirectory,
            in: .allDomainsMask,
            toItemAt: url
        )) != nil, relationship == .contains {
            return true
        }
        let path = url.standardizedFileURL.path
        if path.contains("/.Trash/") || path.hasSuffix("/.Trash")
            || path.contains("/.Trashes/") || path.hasSuffix("/.Trashes") {
            return true
        }
        return false
    }

    /// Prevents users from linking files inside Dante's own Application Support
    /// library directory (e.g., `scripts.json` or `linked-files.json`), immune to
    /// APFS case-insensitivity (SEC-5).
    nonisolated static func isInsideInternalAppSupport(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let canonicalTargetURL = url.resolvingSymlinksInPath().standardizedFileURL
        let targetLower = canonicalTargetURL.path.lowercased()
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return false
        }
        let canonicalAppSupportURL = appSupport.resolvingSymlinksInPath().standardizedFileURL
        for folder in ["Dante for Creators", "Textream", "Dante"] {
            let folderURL = canonicalAppSupportURL.appendingPathComponent(folder, isDirectory: true)
            var rel: FileManager.URLRelationship = .other
            if (try? FileManager.default.getRelationship(&rel, ofDirectoryAt: folderURL, toItemAt: canonicalTargetURL)) != nil,
               rel == .contains || rel == .same {
                return true
            }
            let prefixLower = folderURL.path.lowercased()
            if targetLower == prefixLower || targetLower.hasPrefix(prefixLower + "/") {
                return true
            }
        }
        return false
    }
}

// MARK: - Hardened POSIX + NSFileCoordinator File I/O

nonisolated struct LinkedFileIO: LinkedFileIOServicing {
    nonisolated init() {}

    nonisolated func createBookmark(for url: URL) throws -> Data {
        try LinkedFileBookmarkHelper.createBookmark(for: url)
    }

    nonisolated func resolveBookmark(_ data: Data) throws -> LinkedFileResolvedBookmark {
        try LinkedFileBookmarkHelper.resolveBookmark(data)
    }

    nonisolated func isInTrash(_ url: URL) -> Bool {
        LinkedFileBookmarkHelper.isInTrash(url)
    }

    nonisolated func requestCloudDownload(at url: URL) {
        LinkedFileBookmarkHelper.withSecurityScopedAccess(url) {
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        }
    }

    nonisolated func probeFile(at url: URL) throws -> LinkedFileMetadataProbe {
        try validateTargetURL(url)
        return try LinkedFileBookmarkHelper.withSecurityScopedAccess(url) {
            if isUbiquitousItemNotDownloaded(url) {
                return LinkedFileMetadataProbe(
                    stat: LinkedFileStatIdentity(deviceID: 0, inode: 0, fileSize: 0, modifiedAt: nil),
                    isOfflineInCloud: true
                )
            }
            let st = try statRegularFileNoFollow(at: url)
            return LinkedFileMetadataProbe(stat: st, isOfflineInCloud: false)
        }
    }

    nonisolated func readFile(at url: URL, previouslyNonEmpty: Bool) throws -> LinkedFileReadResult {
        try validateTargetURL(url)
        return try LinkedFileBookmarkHelper.withSecurityScopedAccess(url) {
            if isUbiquitousItemNotDownloaded(url) {
                throw LinkedFileError.fileOfflineInCloud
            }
            return try autoreleasepool {
                try coordinatedReadWithStabilityRetry(at: url, previouslyNonEmpty: previouslyNonEmpty)
            }
        }
    }

    nonisolated func writeFile(
        at url: URL,
        pages: [String],
        expectedDiskHash: String?,
        forceOverwrite: Bool
    ) throws -> LinkedFileWriteResult {
        try validateTargetURL(url)
        return try LinkedFileBookmarkHelper.withSecurityScopedAccess(url) {
            if isUbiquitousItemNotDownloaded(url) {
                throw LinkedFileError.fileOfflineInCloud
            }
            return try autoreleasepool {
                try coordinatedWrite(
                    at: url,
                    pages: pages,
                    expectedDiskHash: expectedDiskHash,
                    forceOverwrite: forceOverwrite
                )
            }
        }
    }

    // MARK: Validation & Cloud Pre-Check

    private nonisolated func validateTargetURL(_ url: URL) throws {
        guard url.isFileURL else {
            throw LinkedFileError.unsupportedFileType
        }
        if LinkedFileBookmarkHelper.isInsideInternalAppSupport(url) {
            throw LinkedFileError.selfLinkForbidden
        }
        if LinkedFileBookmarkHelper.isInTrash(url) {
            throw LinkedFileError.fileMovedToTrash
        }
        let logicalExt = LinkedFileBookmarkHelper.logicalExtensionForValidation(url: url)
        guard LinkedScriptFileFormat.isSupported(pathExtension: logicalExt) else {
            throw LinkedFileError.unsupportedFileType
        }
    }

    private nonisolated func isUbiquitousItemNotDownloaded(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        if name.hasPrefix(".") && name.hasSuffix(".icloud") {
            return true
        }
        var freshURL = url
        freshURL.removeAllCachedResourceValues()
        let keys: Set<URLResourceKey> = [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
        guard let values = try? freshURL.resourceValues(forKeys: keys),
              values.isUbiquitousItem == true else {
            return false
        }
        if let status = values.ubiquitousItemDownloadingStatus {
            return status == .notDownloaded
        }
        return false
    }

    // MARK: Coordinated Read with Stability & Partial-UTF8 Retry

    private nonisolated func coordinatedReadWithStabilityRetry(
        at url: URL,
        previouslyNonEmpty: Bool
    ) throws -> LinkedFileReadResult {
        let stabilityDelaysMs: [UInt32] = [100, 200]
        var attempt = 0

        while true {
            let (rawData, stat, wasUnstable) = try coordinatedReadRawBytes(at: url)
            if (wasUnstable || (previouslyNonEmpty && rawData.isEmpty)) && attempt < stabilityDelaysMs.count {
                usleep(stabilityDelaysMs[attempt] * 1_000)
                attempt += 1
                continue
            }

            do {
                let decoded = try LinkedMarkdownCodec.decode(data: rawData)
                return LinkedFileReadResult(document: decoded, stat: stat)
            } catch LinkedFileError.invalidTextEncoding where attempt == 0 {
                // Single bounded retry in case a non-atomic editor was mid-flush on a multi-byte UTF-8 character.
                usleep(250 * 1_000)
                attempt += 1
                continue
            }
        }
    }

    private nonisolated func assertRegularFileNoFollowBeforeCoordination(at url: URL, isWrite: Bool) throws {
        var st = stat()
        let rc = url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &st)
        }
        guard rc == 0 else {
            throw mapErrno(errno, isWrite: isWrite)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw LinkedFileError.nonRegularOrUnsafeFile
        }
    }

    private nonisolated func coordinatedReadRawBytes(
        at url: URL
    ) throws -> (data: Data, stat: LinkedFileStatIdentity, unstable: Bool) {
        // Non-blocking lstat pre-check BEFORE NSFileCoordinator so named pipes (FIFOs),
        // sockets, directories, and symlinks fail immediately without filecoordinationd blocking.
        try assertRegularFileNoFollowBeforeCoordination(at: url, isWrite: false)

        var coordError: NSError?
        var outcome: Result<(Data, LinkedFileStatIdentity, Bool), Error>?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &coordError) { readURL in
            outcome = Result { try readRegularFilePOSIX(at: readURL) }
        }
        if let coordError {
            throw mapCocoaOrPOSIXError(coordError, isWrite: false)
        }
        guard let outcome else {
            throw LinkedFileError.fileMissing
        }
        return try outcome.get()
    }

    private nonisolated func readRegularFilePOSIX(
        at url: URL
    ) throws -> (data: Data, stat: LinkedFileStatIdentity, unstable: Bool) {
        let fd = url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.open(cPath, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        }
        guard fd >= 0 else {
            throw mapErrno(errno, isWrite: false)
        }
        defer { Darwin.close(fd) }

        var stBefore = stat()
        guard Darwin.fstat(fd, &stBefore) == 0 else {
            throw mapErrno(errno, isWrite: false)
        }
        guard (stBefore.st_mode & S_IFMT) == S_IFREG else {
            throw LinkedFileError.nonRegularOrUnsafeFile
        }
        if stBefore.st_size > Int64(LinkedMarkdownCodec.maxLinkedFileBytes) {
            throw LinkedFileError.fileTooLarge(maxBytes: LinkedMarkdownCodec.maxLinkedFileBytes)
        }

        let maxAllowed = LinkedMarkdownCodec.maxLinkedFileBytes
        var result = Data()
        result.reserveCapacity(min(maxAllowed, max(0, Int(stBefore.st_size))))

        let chunkSize = 65_536
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var eagainRetries = 0
        let maxEagainRetries = 50
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                return Darwin.read(fd, base, chunkSize)
            }
            if bytesRead > 0 {
                eagainRetries = 0
                if result.count + bytesRead > maxAllowed {
                    throw LinkedFileError.fileTooLarge(maxBytes: maxAllowed)
                }
                result.append(contentsOf: buffer[0..<bytesRead])
            } else if bytesRead == 0 {
                break
            } else {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN && eagainRetries < maxEagainRetries {
                    eagainRetries += 1
                    usleep(10_000)
                    continue
                }
                throw mapErrno(err, isWrite: false)
            }
        }

        var stAfter = stat()
        guard Darwin.fstat(fd, &stAfter) == 0 else {
            throw mapErrno(errno, isWrite: false)
        }
        let unstable = stBefore.st_ino != stAfter.st_ino
            || stBefore.st_size != stAfter.st_size
            || Int64(result.count) != stAfter.st_size
        let identity = makeStatIdentity(from: stAfter)
        return (result, identity, unstable)
    }

    private nonisolated func statRegularFileNoFollow(at url: URL) throws -> LinkedFileStatIdentity {
        let fd = url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.open(cPath, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        }
        guard fd >= 0 else {
            throw mapErrno(errno, isWrite: false)
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw mapErrno(errno, isWrite: false)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw LinkedFileError.nonRegularOrUnsafeFile
        }
        return makeStatIdentity(from: st)
    }

    private nonisolated func makeStatIdentity(from st: stat) -> LinkedFileStatIdentity {
        let sec = Int64(st.st_mtimespec.tv_sec)
        let nsec = Int64(st.st_mtimespec.tv_nsec)
        let modDate = sec > 0 ? Date(timeIntervalSince1970: Double(sec) + Double(nsec) / 1_000_000_000.0) : nil
        let mode = UInt16(st.st_mode & 0o777)
        return LinkedFileStatIdentity(
            deviceID: Int64(st.st_dev),
            inode: UInt64(st.st_ino),
            fileSize: Int64(st.st_size),
            modifiedAt: modDate,
            posixMode: mode == 0 ? 0o600 : mode,
            mtimeSec: sec,
            mtimeNsec: nsec
        )
    }

    // MARK: Coordinated Optimistic-Lock Write (Atomic -> Zero-O_TRUNC Sandbox Fallback)

    private nonisolated func coordinatedWrite(
        at url: URL,
        pages: [String],
        expectedDiskHash: String?,
        forceOverwrite: Bool
    ) throws -> LinkedFileWriteResult {
        try assertRegularFileNoFollowBeforeCoordination(at: url, isWrite: true)

        var coordError: NSError?
        var outcome: Result<LinkedFileWriteResult, Error>?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordError) { writeURL in
            outcome = Result {
                try performLockedWrite(
                    at: writeURL,
                    pages: pages,
                    expectedDiskHash: expectedDiskHash,
                    forceOverwrite: forceOverwrite
                )
            }
        }
        if let coordError {
            throw mapCocoaOrPOSIXError(coordError, isWrite: true)
        }
        guard let outcome else {
            throw LinkedFileError.writeFailed
        }
        return try outcome.get()
    }

    private nonisolated func performLockedWrite(
        at url: URL,
        pages: [String],
        expectedDiskHash: String?,
        forceOverwrite: Bool
    ) throws -> LinkedFileWriteResult {
        // Step 1: Symlink-safe pre-write read with stability retry to verify S_IFREG, capture
        // (dev, ino, size, mtime, mode), validate optimistic lock hash, and extract latest envelope.
        var existingBytes = Data()
        var preStat = LinkedFileStatIdentity(deviceID: 0, inode: 0, fileSize: 0, modifiedAt: nil)
        for attempt in 0..<3 {
            let (bytes, st, unstable) = try readRegularFilePOSIX(at: url)
            existingBytes = bytes
            preStat = st
            if !unstable || attempt == 2 { break }
            usleep(100_000)
        }

        let currentDiskHash = LinkedMarkdownCodec.sha256Hex(existingBytes)

        if !forceOverwrite, let expectedDiskHash, !expectedDiskHash.isEmpty, currentDiskHash != expectedDiskHash {
            throw LinkedFileError.conflictDetected
        }

        let envelope: LinkedMarkdownEnvelope
        do {
            envelope = try LinkedMarkdownCodec.decode(data: existingBytes).envelope
        } catch {
            guard forceOverwrite else { throw error }
            envelope = .defaultUTF8
        }

        // Step 2: Encode updated pages with the verified lossless envelope.
        let encodedData = try LinkedMarkdownCodec.encode(pages: pages, envelope: envelope)
        let newDiskHash = LinkedMarkdownCodec.sha256Hex(encodedData)

        if newDiskHash == currentDiskHash {
            return LinkedFileWriteResult(
                newDiskHash: newDiskHash,
                stat: preStat,
                didReplaceInode: false
            )
        }

        // Step 3: Verify writeability (symlink-safe via lstat/faccessat) and free space.
        try verifyWritableAndFreeSpace(at: url, preStat: preStat, requiredBytes: encodedData.count)

        // Step 4: Prefer mode-preserving atomic replacement (sibling temp file created with
        // preStat.posixMode so 0o600 private files are NEVER downgraded to 0o644) with pre-rename
        // TOCTOU verification (SEC-2). Falls back to Step 5 on parent-dir EPERM/EACCES.
        switch try attemptModePreservingAtomicWrite(
            at: url,
            data: encodedData,
            preStat: preStat,
            forceOverwrite: forceOverwrite
        ) {
        case .succeeded(let postStat):
            return LinkedFileWriteResult(
                newDiskHash: newDiskHash,
                stat: postStat,
                didReplaceInode: postStat.inode != preStat.inode
            )
        case .fallbackToInPlace:
            break
        }

        // Step 5: Sandbox single-file fallback — NEVER open with O_TRUNC!
        // Open O_RDWR | O_NOFOLLOW, verify identical (dev, ino, size, mtime), write from 0, fsync, then ftruncate.
        let postStat = try writeInPlaceNoTruncFallback(
            at: url,
            data: encodedData,
            preStat: preStat,
            forceOverwrite: forceOverwrite
        )
        return LinkedFileWriteResult(
            newDiskHash: newDiskHash,
            stat: postStat,
            didReplaceInode: false
        )
    }

    private nonisolated enum AtomicWriteAttempt {
        case succeeded(LinkedFileStatIdentity)
        case fallbackToInPlace
    }

    private nonisolated func attemptModePreservingAtomicWrite(
        at url: URL,
        data: Data,
        preStat: LinkedFileStatIdentity,
        forceOverwrite: Bool
    ) throws -> AtomicWriteAttempt {
        let dir = url.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".\(url.lastPathComponent).dante-\(UUID().uuidString).tmp")
        let fd = tempURL.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.open(cPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode_t(preStat.posixMode))
        }
        guard fd >= 0 else {
            let err = errno
            if err == EPERM || err == EACCES || err == EROFS {
                return .fallbackToInPlace
            }
            throw mapErrno(err, isWrite: true)
        }

        var cleanupTemp = true
        defer {
            if cleanupTemp {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        do {
            // Preserve exact original mode even when process umask is stricter/looser.
            _ = Darwin.fchmod(fd, mode_t(preStat.posixMode))
            try writeAllBytes(data, to: fd)
            if Darwin.fsync(fd) != 0 {
                let err = errno
                Darwin.close(fd)
                throw mapErrno(err, isWrite: true)
            }
            Darwin.close(fd)
        } catch {
            Darwin.close(fd)
            throw error
        }

        // Re-verify target immediately before rename to catch concurrent edits or symlink swaps (SEC-2).
        var liveSt = stat()
        let lstatRC = url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.lstat(cPath, &liveSt)
        }
        guard lstatRC == 0 else {
            throw mapErrno(errno, isWrite: true)
        }
        guard (liveSt.st_mode & S_IFMT) == S_IFREG else {
            throw LinkedFileError.nonRegularOrUnsafeFile
        }
        if !forceOverwrite {
            let identityChanged = Int64(liveSt.st_dev) != preStat.deviceID
                || UInt64(liveSt.st_ino) != preStat.inode
                || Int64(liveSt.st_size) != preStat.fileSize
                || Int64(liveSt.st_mtimespec.tv_sec) != preStat.mtimeSec
                || Int64(liveSt.st_mtimespec.tv_nsec) != preStat.mtimeNsec
            if identityChanged {
                throw LinkedFileError.conflictDetected
            }
        }

        let renameRC = tempURL.withUnsafeFileSystemRepresentation { src -> Int32 in
            url.withUnsafeFileSystemRepresentation { dst -> Int32 in
                guard let src, let dst else { return -1 }
                return Darwin.rename(src, dst)
            }
        }
        if renameRC != 0 {
            let err = errno
            if err == EPERM || err == EACCES {
                return .fallbackToInPlace
            }
            throw mapErrno(err, isWrite: true)
        }
        cleanupTemp = false
        let postStat = (try? statRegularFileNoFollow(at: url)) ?? preStat
        return .succeeded(postStat)
    }

    private nonisolated func verifyWritableAndFreeSpace(
        at url: URL,
        preStat: LinkedFileStatIdentity,
        requiredBytes: Int
    ) throws {
        // Symlink-safe writability check using faccessat(..., AT_SYMLINK_NOFOLLOW) — never follows symlinks.
        let accessResult = url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.faccessat(AT_FDCWD, cPath, W_OK, AT_SYMLINK_NOFOLLOW)
        }
        if accessResult != 0 {
            let err = errno
            if err == EROFS || err == EACCES || err == EPERM {
                throw LinkedFileError.readOnlyFile
            }
        }
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let available = values.volumeAvailableCapacity {
            if Int64(available) < Int64(requiredBytes) + 65_536 {
                throw LinkedFileError.insufficientDiskSpace
            }
        }
    }

    private nonisolated func writeInPlaceNoTruncFallback(
        at url: URL,
        data: Data,
        preStat: LinkedFileStatIdentity,
        forceOverwrite: Bool
    ) throws -> LinkedFileStatIdentity {
        let fd = url.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.open(cPath, O_RDWR | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        }
        guard fd >= 0 else {
            throw mapErrno(errno, isWrite: true)
        }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw mapErrno(errno, isWrite: true)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw LinkedFileError.nonRegularOrUnsafeFile
        }
        // Guard against both symlink swap and concurrent in-place edit (SEC-2).
        guard Int64(st.st_dev) == preStat.deviceID && UInt64(st.st_ino) == preStat.inode else {
            throw LinkedFileError.conflictDetected
        }
        if !forceOverwrite {
            let modifiedInPlace = Int64(st.st_size) != preStat.fileSize
                || Int64(st.st_mtimespec.tv_sec) != preStat.mtimeSec
                || Int64(st.st_mtimespec.tv_nsec) != preStat.mtimeNsec
            if modifiedInPlace {
                throw LinkedFileError.conflictDetected
            }
        }
        if (st.st_flags & (UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE))) != 0 {
            throw LinkedFileError.readOnlyFile
        }

        guard Darwin.lseek(fd, 0, SEEK_SET) == 0 else {
            throw mapErrno(errno, isWrite: true)
        }

        try writeAllBytes(data, to: fd)

        if Darwin.fsync(fd) != 0 {
            throw mapErrno(errno, isWrite: true)
        }
        // Truncate trailing old bytes ONLY after all new bytes have been written & flushed.
        if Darwin.ftruncate(fd, off_t(data.count)) != 0 {
            throw mapErrno(errno, isWrite: true)
        }
        _ = Darwin.fsync(fd)

        var stAfter = stat()
        guard Darwin.fstat(fd, &stAfter) == 0 else {
            return makeStatIdentity(from: st)
        }
        return makeStatIdentity(from: stAfter)
    }

    private nonisolated func writeAllBytes(_ data: Data, to fd: Int32) throws {
        guard !data.isEmpty else { return }
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            let total = rawBuffer.count
            var eagainRetries = 0
            let maxEagainRetries = 50
            while written < total {
                let n = Darwin.write(fd, base.advanced(by: written), total - written)
                if n > 0 {
                    eagainRetries = 0
                    written += n
                } else if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    if err == EAGAIN && eagainRetries < maxEagainRetries {
                        eagainRetries += 1
                        usleep(10_000)
                        continue
                    }
                    throw mapErrno(err, isWrite: true)
                } else {
                    throw LinkedFileError.writeFailed
                }
            }
        }
    }

    // MARK: Error Mapping (Never Leaks Raw Paths)

    private nonisolated func mapErrno(_ code: Int32, isWrite: Bool) -> LinkedFileError {
        switch code {
        case ENOENT, ENOTDIR:
            return .fileMissing
        case ELOOP, EISDIR:
            return .nonRegularOrUnsafeFile
        case EROFS:
            return .readOnlyFile
        case ENOSPC, EDQUOT:
            return .insufficientDiskSpace
        case EACCES, EPERM:
            return isWrite ? .readOnlyFile : .permissionDenied
        default:
            return isWrite ? .writeFailed : .fileMissing
        }
    }

    private nonisolated func mapCocoaOrPOSIXError(_ error: NSError, isWrite: Bool) -> LinkedFileError {
        if let linked = error as? LinkedFileError {
            return linked
        }
        if error.domain == NSPOSIXErrorDomain {
            return mapErrno(Int32(error.code), isWrite: isWrite)
        }
        if error.domain == NSCocoaErrorDomain {
            switch error.code {
            case NSFileReadNoSuchFileError, NSFileNoSuchFileError:
                return .fileMissing
            case NSFileReadNoPermissionError:
                return .permissionDenied
            case NSFileWriteNoPermissionError, NSFileWriteVolumeReadOnlyError:
                return .readOnlyFile
            case NSFileWriteOutOfSpaceError:
                return .insufficientDiskSpace
            default:
                break
            }
        }
        return isWrite ? .writeFailed : .fileMissing
    }
}

// MARK: - Hardened Sidecar Persistence (`linked-files.json`)

nonisolated struct LinkedFilePersistence: Sendable {
    nonisolated static let maxSidecarBytes = 16 * 1024 * 1024
    nonisolated static let maxRecordCount = 500

    let fileURL: URL

    nonisolated init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = base
                .appendingPathComponent("Dante for Creators", isDirectory: true)
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("linked-files.json")
        }
    }

    nonisolated init(alongsideLibraryFileURL libraryFileURL: URL) {
        self.fileURL = libraryFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("linked-files.json")
    }

    nonisolated func load() -> [LinkedScriptFileRecord] {
        // Symlink-safe bounded read of linked-files.json (SEC-7).
        let fd = fileURL.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.open(cPath, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        }
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0,
              st.st_size <= Int64(Self.maxSidecarBytes) else {
            return []
        }

        var data = Data()
        data.reserveCapacity(min(Self.maxSidecarBytes, Int(st.st_size)))
        var chunk = [UInt8](repeating: 0, count: 65_536)
        var eagainRetries = 0
        while true {
            let n = chunk.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                return Darwin.read(fd, base, 65_536)
            }
            if n > 0 {
                eagainRetries = 0
                if data.count + n > Self.maxSidecarBytes { return [] }
                data.append(contentsOf: chunk[0..<n])
            } else if n == 0 {
                break
            } else {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN && eagainRetries < 50 {
                    eagainRetries += 1
                    usleep(10_000)
                    continue
                }
                return []
            }
        }

        guard let decoded = ScriptLibraryJSONCodec.decodeLossyArray(LinkedScriptFileRecord.self, from: data) else {
            return []
        }
        var seen = Set<UUID>()
        var unique: [LinkedScriptFileRecord] = []
        unique.reserveCapacity(min(decoded.count, Self.maxRecordCount))
        for record in decoded {
            if seen.insert(record.scriptID).inserted {
                unique.append(record)
                if unique.count >= Self.maxRecordCount { break }
            }
        }
        return unique
    }

    @discardableResult
    nonisolated func save(_ records: [LinkedScriptFileRecord]) -> Bool {
        // Deterministic ordering before capping at maxRecordCount (PR-10).
        let sorted = records.sorted { lhs, rhs in
            if lhs.linkedAt != rhs.linkedAt {
                return lhs.linkedAt < rhs.linkedAt
            }
            return lhs.scriptID.uuidString < rhs.scriptID.uuidString
        }
        let capped = Array(sorted.prefix(Self.maxRecordCount))
        guard let data = try? ScriptLibraryJSONCodec.encode(capped),
              data.count <= Self.maxSidecarBytes else {
            return false
        }

        let directory = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        } catch {
            return false
        }

        // Write via 0o600-created temp file + fsync + atomic rename so linked-files.json
        // is never transiently world-readable (0o644).
        let tempURL = directory.appendingPathComponent(".linked-files.\(UUID().uuidString).tmp")
        let fd = tempURL.withUnsafeFileSystemRepresentation { cPath -> Int32 in
            guard let cPath else { return -1 }
            return Darwin.open(cPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        }
        guard fd >= 0 else { return false }

        var writeOK = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            let total = rawBuf.count
            while written < total {
                let n = Darwin.write(fd, base.advanced(by: written), total - written)
                if n > 0 {
                    written += n
                } else if n < 0 {
                    if errno == EINTR { continue }
                    writeOK = false
                    break
                } else {
                    writeOK = false
                    break
                }
            }
        }
        if writeOK {
            _ = Darwin.fsync(fd)
        }
        Darwin.close(fd)

        guard writeOK else {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }

        #if os(iOS)
        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: tempURL.path
        )
        #endif

        // Exclude temp file from iCloud / Time Machine backups BEFORE rename so linked-files.json
        // is excluded from the instant it becomes visible (SEC-7).
        var mutableTempURL = tempURL
        var tempResourceValues = URLResourceValues()
        tempResourceValues.isExcludedFromBackup = true
        try? mutableTempURL.setResourceValues(tempResourceValues)

        let renamed = tempURL.withUnsafeFileSystemRepresentation { src -> Bool in
            fileURL.withUnsafeFileSystemRepresentation { dst -> Bool in
                guard let src, let dst else { return false }
                return Darwin.rename(src, dst) == 0
            }
        }
        guard renamed else {
            try? FileManager.default.removeItem(at: tempURL)
            return false
        }

        var mutableURL = fileURL
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        try? mutableURL.setResourceValues(resourceValues)
        return true
    }
}
