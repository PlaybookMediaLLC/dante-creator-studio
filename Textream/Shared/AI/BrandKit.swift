//
//  BrandKit.swift
//  Dante for Creators
//
//  Phase 5 Channel Brand Kit model and hardened owner-only persistence store
//  (`Library/BrandKits.json`). Synced via CloudKit in Phase 6 (`DanteBrandKitRecord`).
//  Strictly `nonisolated` + `Sendable`, Foundation-only (zero AppKit/UIKit/SwiftUI imports).
//

import Foundation

nonisolated struct BrandKitProfile: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var name: String
    var primaryHex: String
    var secondaryHex: String
    var accentHex: String
    var backgroundHex: String
    var headlineFontName: String
    var bodyFontName: String
    var toneOfVoice: String
    var forbiddenTerms: [String]
    var requiredDisclaimers: [String]
    var logoAssetID: String?
    var updatedAt: Date

    nonisolated init(
        id: UUID = UUID(),
        name: String,
        primaryHex: String = "#FFFFFF",
        secondaryHex: String = "#94A3B8",
        accentHex: String = "#38BDF8",
        backgroundHex: String = "#0B1120",
        headlineFontName: String = "HelveticaNeue-CondensedBlack",
        bodyFontName: String = "HelveticaNeue-Medium",
        toneOfVoice: String = "Clear, trustworthy, practical creator educator",
        forbiddenTerms: [String] = [],
        requiredDisclaimers: [String] = [],
        logoAssetID: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = ScriptPackaging.sanitizeSingleLine(name, maxCharacters: 80, maxUTF8Bytes: 192)
        self.primaryHex = Self.sanitizeHex(primaryHex, fallback: "#FFFFFF")
        self.secondaryHex = Self.sanitizeHex(secondaryHex, fallback: "#94A3B8")
        self.accentHex = Self.sanitizeHex(accentHex, fallback: "#38BDF8")
        self.backgroundHex = Self.sanitizeHex(backgroundHex, fallback: "#0B1120")
        self.headlineFontName = ScriptPackaging.sanitizeSingleLine(headlineFontName, maxCharacters: 64, maxUTF8Bytes: 160)
        self.bodyFontName = ScriptPackaging.sanitizeSingleLine(bodyFontName, maxCharacters: 64, maxUTF8Bytes: 160)
        self.toneOfVoice = ScriptPackaging.sanitizeSingleLine(toneOfVoice, maxCharacters: 220, maxUTF8Bytes: 640)
        self.forbiddenTerms = forbiddenTerms.prefix(32).map {
            ScriptPackaging.sanitizeSingleLine($0, maxCharacters: 64, maxUTF8Bytes: 160)
        }.filter { !$0.isEmpty }
        self.requiredDisclaimers = requiredDisclaimers.prefix(12).map {
            ScriptPackaging.sanitizeSingleLine($0, maxCharacters: 220, maxUTF8Bytes: 640)
        }.filter { !$0.isEmpty }
        self.logoAssetID = ScriptPackaging.validatedThumbnailAssetID(logoAssetID)
        self.updatedAt = updatedAt
    }

    static let danteDefault = BrandKitProfile(
        id: UUID(uuidString: "11111111-2222-3333-4444-555555555555") ?? UUID(),
        name: "Default Creator Brand Kit",
        primaryHex: "#FFFFFF",
        secondaryHex: "#94A3B8",
        accentHex: "#38BDF8",
        backgroundHex: "#0B1120",
        headlineFontName: "HelveticaNeue-CondensedBlack",
        bodyFontName: "HelveticaNeue-Medium",
        toneOfVoice: "Direct, trustworthy, high-signal creator tone with zero clickbait",
        forbiddenTerms: [],
        requiredDisclaimers: []
    )

    nonisolated var paletteHexes: [String] {
        [primaryHex, secondaryHex, accentHex, backgroundHex]
    }

    nonisolated static func sanitizeHex(_ raw: String, fallback: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        let hexChars = cleaned.unicodeScalars.filter {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 65 && $0.value <= 70)
        }
        let body = String(String.UnicodeScalarView(hexChars))
        guard body.count == 6 else { return fallback }
        return "#\(body)"
    }
}

nonisolated struct BrandKitCatalogSnapshot: Codable, Equatable, Sendable {
    var schemaVersion: Int = 1
    var activeBrandKitID: UUID?
    var kits: [BrandKitProfile]

    nonisolated init(schemaVersion: Int = 1, activeBrandKitID: UUID? = nil, kits: [BrandKitProfile] = [.danteDefault]) {
        self.schemaVersion = schemaVersion
        self.activeBrandKitID = activeBrandKitID ?? kits.first?.id
        self.kits = kits.isEmpty ? [.danteDefault] : Array(kits.prefix(16))
    }

    nonisolated var activeKit: BrandKitProfile {
        if let id = activeBrandKitID, let found = kits.first(where: { $0.id == id }) {
            return found
        }
        return kits.first ?? .danteDefault
    }
}

actor BrandKitStore {
    static let maxCatalogReadBytes = 2 * 1024 * 1024 // 2 MiB

    nonisolated let catalogFileURL: URL
    private var cached: BrandKitCatalogSnapshot?

    nonisolated static func catalogURL(alongsideThumbnailStore packagingThumbnailStore: ScriptThumbnailStore) -> URL {
        packagingThumbnailStore.directoryURL
            .deletingLastPathComponent()
            .appendingPathComponent("BrandKits.json", isDirectory: false)
    }

    nonisolated static func defaultCatalogURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("Dante for Creators", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("BrandKits.json", isDirectory: false)
    }

    init(catalogFileURL: URL? = nil) {
        self.catalogFileURL = catalogFileURL ?? Self.defaultCatalogURL()
    }

    func loadSnapshot() -> BrandKitCatalogSnapshot {
        if let cached { return cached }
        guard let data = try? HardenedAIPersistenceIO.readRegularFileNoFollow(at: catalogFileURL, maxBytes: Self.maxCatalogReadBytes) else {
            let fallback = BrandKitCatalogSnapshot()
            cached = fallback
            return fallback
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snap = (try? decoder.decode(BrandKitCatalogSnapshot.self, from: data)) ?? BrandKitCatalogSnapshot()
        cached = snap
        return snap
    }

    @discardableResult
    func upsertKit(_ kit: BrandKitProfile, setActive: Bool = true) throws -> BrandKitCatalogSnapshot {
        var snap = loadSnapshot()
        var updated = kit
        updated.updatedAt = Date()
        if let idx = snap.kits.firstIndex(where: { $0.id == updated.id }) {
            snap.kits[idx] = updated
        } else {
            snap.kits.insert(updated, at: 0)
            snap.kits = Array(snap.kits.prefix(16))
        }
        if setActive {
            snap.activeBrandKitID = updated.id
        }
        try persist(snap)
        return snap
    }

    func setActiveKit(id: UUID) throws -> BrandKitCatalogSnapshot {
        var snap = loadSnapshot()
        if snap.kits.contains(where: { $0.id == id }) {
            snap.activeBrandKitID = id
            try persist(snap)
        }
        return snap
    }

    private func persist(_ snapshot: BrandKitCatalogSnapshot) throws {
        try FileManager.default.createDirectory(
            at: catalogFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(snapshot)
        guard data.count <= Self.maxCatalogReadBytes else {
            throw GeminiAPIError.invalidConfiguration("Brand kit catalog exceeded 2 MB limit.")
        }
        try HardenedAIPersistenceIO.writeAtomicOwnerOnly(data: data, to: catalogFileURL)
        cached = snapshot
    }
}
