import CryptoKit
import Foundation

// MARK: - Lockstep Synthesis Catalog Models

public enum SynthesisPackKind: String, Codable, Hashable, Sendable {
    case coreModel
    case voice
    case g2pLexicon
}

public struct SynthesisComponentLicense: Codable, Equatable, Hashable, Sendable {
    public let component: String
    public let spdx: String

    public init(component: String, spdx: String) {
        self.component = component
        self.spdx = spdx
    }
}

public struct SynthesisPackFileEntry: Codable, Equatable, Hashable, Sendable {
    public let relativePath: String
    public let remotePath: String
    public let revision: String
    public let sha256: String
    public let gitBlobSha1: String?
    public let lfsOid: String?
    public let bytes: Int64

    public init(
        relativePath: String,
        remotePath: String,
        revision: String,
        sha256: String,
        gitBlobSha1: String? = nil,
        lfsOid: String? = nil,
        bytes: Int64
    ) {
        self.relativePath = relativePath
        self.remotePath = remotePath
        self.revision = revision
        self.sha256 = sha256
        self.gitBlobSha1 = gitBlobSha1
        self.lfsOid = lfsOid
        self.bytes = bytes
    }
}

public struct SynthesisRouteProfileSpec: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let localeIdentifier: String
    public let computeRoute: String
    public let foldedGenerator: Bool
    public let vocoderPrecision: String
    public let estimatedDownloadBytes: Int64
    public let estimatedCompiledBytes: Int64
    public let supportedPlatforms: [String]
    public let description: String
}

public struct SynthesisPackDescriptor: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let kind: SynthesisPackKind
    public let routeProfileID: String
    public let localeIdentifier: String
    public let displayName: String
    public let summary: String
    public let repository: String
    public let revision: String
    public let estimatedDownloadBytes: Int64
    public let licenses: [SynthesisComponentLicense]
    public let requiredFiles: [SynthesisPackFileEntry]
}

public struct SynthesisVoiceCatalogEntry: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let accentLabel: String
    public let g2pDisclaimer: String?
    public let gender: String
    public let isBundledWithCore: Bool
}

public struct FluidAudioForkMetadata: Codable, Equatable, Hashable, Sendable {
    public let repository: String
    public let revision: String
    public let upstreamRepository: String
    public let upstreamBaseRevision: String
    public let excludedCopyleftTargets: [String]
}

public struct KokoroAneV3CatalogPins: Codable, Equatable, Hashable, Sendable {
    public let repository: String
    public let revision: String
    public let baseRevision: String
    public let vocoderFloat32Revision: String
    public let englishManifestSHA256: String
    public let englishVocabSHA256: String
    public let englishVocabBytes: Int
}

public struct SynthesisModelCatalog: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let catalogVersion: String
    public let fluidAudioFork: FluidAudioForkMetadata
    public let kokoroAneV3Pins: KokoroAneV3CatalogPins
    public let routeProfiles: [SynthesisRouteProfileSpec]
    public let packs: [SynthesisPackDescriptor]
    public let englishVoices: [SynthesisVoiceCatalogEntry]

    public static let bundled: SynthesisModelCatalog = {
        guard let url = Bundle.module.url(forResource: "SynthesisModelCatalog", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(SynthesisModelCatalog.self, from: data)
        else {
            preconditionFailure("DanteSynthesisKit missing valid bundled SynthesisModelCatalog.json")
        }
        return decoded
    }()

    public static var bundledLicenseText: String {
        guard let url = Bundle.module.url(forResource: "FluidAudio-Licenses", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return "FluidAudio and Kokoro-82M components are licensed under the Apache License, Version 2.0."
        }
        return text
    }

    public func corePack(for routeProfile: KokoroRouteProfile) -> SynthesisPackDescriptor? {
        packs.first { $0.kind == .coreModel && $0.routeProfileID == routeProfile.rawValue }
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(ofFile url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Converts FluidAudio's JSON voice table (`{"1": [256 floats], ..., "510": [256 floats]}`)
    /// into a verified 522,240-byte flat little-endian Float32 `.bin` file, rejecting any non-finite value.
    public static func convertVoiceJSONToFlatBinary(_ jsonData: Data) throws -> Data {
        let rows = try JSONDecoder().decode([String: [Float]].self, from: jsonData)
        let expectedRows = 510
        let expectedCols = 256
        var output = Data(capacity: expectedRows * expectedCols * 4)
        for index in 1...expectedRows {
            guard let row = rows[String(index)],
                  row.count == expectedCols,
                  row.allSatisfy(\.isFinite)
            else {
                throw SpeechSynthesisError.audioConversionFailed("Invalid or non-finite voice embedding row \(index)")
            }
            for value in row {
                var bits = value.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { output.append(contentsOf: $0) }
            }
        }
        return output
    }

    public static func isValidFlatVoiceBinary(_ data: Data) -> Bool {
        guard data.count == 510 * 256 * 4 else { return false }
        return data.withUnsafeBytes { raw in
            stride(from: 0, to: raw.count, by: 4).allSatisfy { offset in
                let bits = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                return Float(bitPattern: bits).isFinite
            }
        }
    }
}
