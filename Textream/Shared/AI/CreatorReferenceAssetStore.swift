//
//  CreatorReferenceAssetStore.swift
//  Dante for Creators
//
//  Manages personal creator reference uploads (up to 14 images per generation),
//  Named Creator Personas (`@Alex`, `@GuestSarah`), and Saved Channel Style Packs.
//  All image binaries are ingested & content-addressed through Dante's existing
//  hardened `ScriptThumbnailStore` (7-UTI magic-byte allowlist, 100 MP decompression-bomb
//  defense, EXIF stripping, SHA-256 content addressing).
//
//  Strictly `nonisolated` + `Sendable`, Foundation-only (zero AppKit/UIKit/SwiftUI imports).
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Reference Asset & Persona Models

nonisolated enum CreatorReferenceRole: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case faceHeadshot
    case subjectCutout
    case propOrProduct
    case backgroundScene
    case brandLogo
    case inspirationStyle

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .faceHeadshot:     return "Face / Persona"
        case .subjectCutout:    return "Subject Cutout"
        case .propOrProduct:    return "Prop / Product"
        case .backgroundScene:  return "Background"
        case .brandLogo:        return "Brand Logo"
        case .inspirationStyle: return "Style Reference"
        }
    }

    nonisolated var systemImage: String {
        switch self {
        case .faceHeadshot:     return "person.crop.circle"
        case .subjectCutout:    return "person.and.background.dotted"
        case .propOrProduct:    return "shippingbox"
        case .backgroundScene:  return "photo.on.rectangle"
        case .brandLogo:        return "seal"
        case .inspirationStyle: return "paintpalette"
        }
    }
}

nonisolated enum PersonaExpressionTag: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case confident
    case shocked
    case skeptical
    case pointing
    case excited
    case sideProfile

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .confident:   return "Confident"
        case .shocked:     return "Shocked"
        case .skeptical:   return "Skeptical"
        case .pointing:    return "Pointing"
        case .excited:     return "Excited"
        case .sideProfile: return "Side Profile"
        }
    }
}

nonisolated struct CreatorReferenceAsset: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    /// SHA-256 asset ID stored in `ScriptThumbnailStore`.
    var thumbnailAssetID: String
    var label: String
    var role: CreatorReferenceRole
    var expressionTag: PersonaExpressionTag?
    var personaID: UUID?
    var createdAt: Date

    nonisolated init(
        id: UUID = UUID(),
        thumbnailAssetID: String,
        label: String,
        role: CreatorReferenceRole = .faceHeadshot,
        expressionTag: PersonaExpressionTag? = nil,
        personaID: UUID? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.thumbnailAssetID = thumbnailAssetID
        let cleanLabel = ScriptPackaging.sanitizeSingleLine(label, maxCharacters: 64, maxUTF8Bytes: 192)
        self.label = cleanLabel.isEmpty ? role.displayName : cleanLabel
        self.role = role
        self.expressionTag = expressionTag
        self.personaID = personaID
        self.createdAt = createdAt
    }
}

nonisolated struct CreatorPersona: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var name: String
    /// Short `@mention` handle (e.g., `Alex`, rendered as `@Alex`).
    var handle: String
    var notes: String
    var createdAt: Date

    nonisolated init(
        id: UUID = UUID(),
        name: String,
        handle: String? = nil,
        notes: String = "",
        createdAt: Date = Date()
    ) {
        self.id = id
        let cleanName = ScriptPackaging.sanitizeSingleLine(name, maxCharacters: 48, maxUTF8Bytes: 128)
        self.name = cleanName.isEmpty ? "Creator" : cleanName
        let rawHandle = handle ?? cleanName
        self.handle = Self.sanitizeHandle(rawHandle)
        self.notes = ScriptPackaging.sanitizeSingleLine(notes, maxCharacters: 180, maxUTF8Bytes: 512)
        self.createdAt = createdAt
    }

    nonisolated var mentionTag: String { "@\(handle)" }

    nonisolated static func sanitizeHandle(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { s in
            let v = s.value
            return (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || (v >= 0x30 && v <= 0x39)
                || v == 0x5F
        }
        let cleaned = String(String.UnicodeScalarView(filtered).prefix(24))
        return cleaned.isEmpty ? "Creator" : cleaned
    }
}

nonisolated struct ThumbnailStylePack: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var name: String
    var handle: String
    var referenceAssetIDs: [String]
    var primaryHex: String
    var accentHex: String
    var lutPresetRawValue: String
    var cameraLens: String
    var lightingRig: String
    var artStyle: String
    var negativePrompt: String

    nonisolated init(
        id: UUID = UUID(),
        name: String,
        handle: String? = nil,
        referenceAssetIDs: [String] = [],
        primaryHex: String = "#0F172A",
        accentHex: String = "#38BDF8",
        lutPresetRawValue: String = "cleanTech",
        cameraLens: String = "50mm Portrait",
        lightingRig: String = "Dual-Tone Neon",
        artStyle: String = "Hyper-Real Photo",
        negativePrompt: String = "blurry face, extra fingers, watermark, low contrast, cluttered text"
    ) {
        self.id = id
        let clean = ScriptPackaging.sanitizeSingleLine(name, maxCharacters: 48, maxUTF8Bytes: 128)
        self.name = clean.isEmpty ? "Channel Style" : clean
        self.handle = CreatorPersona.sanitizeHandle(handle ?? clean)
        self.referenceAssetIDs = Array(referenceAssetIDs.prefix(4))
        self.primaryHex = Self.sanitizeHex(primaryHex, fallback: "#0F172A")
        self.accentHex = Self.sanitizeHex(accentHex, fallback: "#38BDF8")
        self.lutPresetRawValue = ScriptPackaging.sanitizeSingleLine(lutPresetRawValue, maxCharacters: 32, maxUTF8Bytes: 64)
        self.cameraLens = ScriptPackaging.sanitizeSingleLine(cameraLens, maxCharacters: 48, maxUTF8Bytes: 128)
        self.lightingRig = ScriptPackaging.sanitizeSingleLine(lightingRig, maxCharacters: 48, maxUTF8Bytes: 128)
        self.artStyle = ScriptPackaging.sanitizeSingleLine(artStyle, maxCharacters: 48, maxUTF8Bytes: 128)
        self.negativePrompt = ScriptPackaging.sanitizeSingleLine(negativePrompt, maxCharacters: 320, maxUTF8Bytes: 768)
    }

    nonisolated static func sanitizeHex(_ raw: String, fallback: String) -> String {
        let stripped = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
            .uppercased()
        let hexChars = stripped.unicodeScalars.filter { s in
            let v = s.value
            return (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x46)
        }
        let clean = String(String.UnicodeScalarView(hexChars))
        guard clean.count == 6 else { return fallback }
        return "#\(clean)"
    }
}

nonisolated struct CreatorReferenceLibrarySnapshot: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let maxAssets = 200
    static let maxPersonas = 30
    static let maxStylePacks = 30

    var schemaVersion: Int = CreatorReferenceLibrarySnapshot.currentSchemaVersion
    var assets: [CreatorReferenceAsset] = []
    var personas: [CreatorPersona] = []
    var stylePacks: [ThumbnailStylePack] = []

    nonisolated func assets(forPersonaID personaID: UUID) -> [CreatorReferenceAsset] {
        assets.filter { $0.personaID == personaID }
    }

    nonisolated func allReferencedThumbnailAssetIDs() -> Set<String> {
        var ids = Set(assets.map(\.thumbnailAssetID))
        for pack in stylePacks {
            ids.formUnion(pack.referenceAssetIDs)
        }
        return ids
    }
}

// MARK: - Reference Asset Store Actor (`Library/ReferenceAssets.json`)

actor CreatorReferenceAssetStore {
    static let maxCatalogBytes = 4 * 1024 * 1024 // 4 MiB

    nonisolated let catalogFileURL: URL
    private let thumbnailStore: ScriptThumbnailStore
    private var snapshot: CreatorReferenceLibrarySnapshot?

    nonisolated static func defaultCatalogURL(alongsideLibraryFileURL libraryFileURL: URL? = nil) -> URL {
        if let libraryFileURL {
            return libraryFileURL
                .deletingLastPathComponent()
                .appendingPathComponent("ReferenceAssets.json", isDirectory: false)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("Dante for Creators", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("ReferenceAssets.json", isDirectory: false)
    }

    nonisolated static func catalogURL(alongsideThumbnailStore packagingThumbnailStore: ScriptThumbnailStore) -> URL {
        packagingThumbnailStore.directoryURL
            .deletingLastPathComponent()
            .appendingPathComponent("ReferenceAssets.json", isDirectory: false)
    }

    /// Creates a dedicated `ScriptThumbnailStore` under `Library/StudioAssets/` strictly isolated
    /// from `Library/Thumbnails/` so launch-time packaging orphan GC never deletes creator personal
    /// reference photos or draft AI thumbnail candidates.
    nonisolated static func makeIsolatedStudioAssetStore(
        alongsideThumbnailStore packagingThumbnailStore: ScriptThumbnailStore
    ) -> ScriptThumbnailStore {
        let studioDir = packagingThumbnailStore.directoryURL
            .deletingLastPathComponent()
            .appendingPathComponent("StudioAssets", isDirectory: true)
        return ScriptThumbnailStore(
            directoryURL: studioDir,
            excludeFromBackup: packagingThumbnailStore.excludeFromBackup
        )
    }

    init(
        catalogFileURL: URL? = nil,
        thumbnailStore: ScriptThumbnailStore = ScriptThumbnailStore()
    ) {
        self.catalogFileURL = catalogFileURL ?? Self.defaultCatalogURL()
        self.thumbnailStore = thumbnailStore
    }

    func loadSnapshot() -> CreatorReferenceLibrarySnapshot {
        if let snapshot { return snapshot }
        guard let data = try? HardenedAIPersistenceIO.readRegularFileNoFollow(at: catalogFileURL, maxBytes: Self.maxCatalogBytes) else {
            let empty = CreatorReferenceLibrarySnapshot()
            snapshot = empty
            return empty
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = (try? decoder.decode(CreatorReferenceLibrarySnapshot.self, from: data))
            ?? CreatorReferenceLibrarySnapshot()
        snapshot = decoded
        return decoded
    }

    @discardableResult
    func ingestReferenceImage(
        data: Data,
        label: String,
        role: CreatorReferenceRole,
        expressionTag: PersonaExpressionTag? = nil,
        personaID: UUID? = nil
    ) async throws -> CreatorReferenceAsset {
        var current = loadSnapshot()
        guard current.assets.count < CreatorReferenceLibrarySnapshot.maxAssets else {
            throw GeminiAPIError.invalidConfiguration("Reference asset library reached the \(CreatorReferenceLibrarySnapshot.maxAssets)-asset limit.")
        }
        let ingested = try await thumbnailStore.ingestImage(data: data)
        let asset = CreatorReferenceAsset(
            thumbnailAssetID: ingested.assetID,
            label: label,
            role: role,
            expressionTag: expressionTag,
            personaID: personaID
        )
        current.assets.insert(asset, at: 0)
        try persist(current)
        return asset
    }

    @discardableResult
    func ingestReferenceImage(
        fromFileURL url: URL,
        label: String,
        role: CreatorReferenceRole,
        expressionTag: PersonaExpressionTag? = nil,
        personaID: UUID? = nil
    ) async throws -> CreatorReferenceAsset {
        var current = loadSnapshot()
        guard current.assets.count < CreatorReferenceLibrarySnapshot.maxAssets else {
            throw GeminiAPIError.invalidConfiguration("Reference asset library reached the \(CreatorReferenceLibrarySnapshot.maxAssets)-asset limit.")
        }
        // Delegate directly to ScriptThumbnailStore.ingestImage(fromFileURL:) for security-scoped
        // App Sandbox access, isFileURL check, off-actor POSIX O_NOFOLLOW read, and EXIF stripping.
        let ingested = try await thumbnailStore.ingestImage(fromFileURL: url)
        let asset = CreatorReferenceAsset(
            thumbnailAssetID: ingested.assetID,
            label: label,
            role: role,
            expressionTag: expressionTag,
            personaID: personaID
        )
        current.assets.insert(asset, at: 0)
        try persist(current)
        return asset
    }

    func removeAsset(id: UUID) throws {
        var current = loadSnapshot()
        current.assets.removeAll { $0.id == id }
        try persist(current)
    }

    @discardableResult
    func upsertPersona(_ persona: CreatorPersona) throws -> CreatorPersona {
        var current = loadSnapshot()
        if let idx = current.personas.firstIndex(where: { $0.id == persona.id }) {
            current.personas[idx] = persona
        } else {
            guard current.personas.count < CreatorReferenceLibrarySnapshot.maxPersonas else {
                throw GeminiAPIError.invalidConfiguration("Persona library reached the \(CreatorReferenceLibrarySnapshot.maxPersonas)-persona limit.")
            }
            current.personas.insert(persona, at: 0)
        }
        try persist(current)
        return persona
    }

    func deletePersona(id: UUID) throws {
        var current = loadSnapshot()
        current.personas.removeAll { $0.id == id }
        for idx in current.assets.indices where current.assets[idx].personaID == id {
            current.assets[idx].personaID = nil
        }
        try persist(current)
    }

    @discardableResult
    func upsertStylePack(_ pack: ThumbnailStylePack) throws -> ThumbnailStylePack {
        var current = loadSnapshot()
        if let idx = current.stylePacks.firstIndex(where: { $0.id == pack.id }) {
            current.stylePacks[idx] = pack
        } else {
            guard current.stylePacks.count < CreatorReferenceLibrarySnapshot.maxStylePacks else {
                throw GeminiAPIError.invalidConfiguration("Style Pack library reached the \(CreatorReferenceLibrarySnapshot.maxStylePacks)-pack limit.")
            }
            current.stylePacks.insert(pack, at: 0)
        }
        try persist(current)
        return pack
    }

    func deleteStylePack(id: UUID) throws {
        var current = loadSnapshot()
        current.stylePacks.removeAll { $0.id == id }
        try persist(current)
    }

    /// Resolves up to 14 `GeminiReferenceImage` payloads for multimodal Gemini fusion.
    func loadReferenceImages(forAssetIDs assetIDs: [String]) async -> [GeminiReferenceImage] {
        var images: [GeminiReferenceImage] = []
        let bounded = Array(assetIDs.prefix(GeminiModelCatalog.maxReferenceImages))
        images.reserveCapacity(bounded.count)
        for assetID in bounded {
            if let data = await thumbnailStore.storedData(forAssetID: assetID), !data.isEmpty {
                images.append(GeminiReferenceImage(mimeType: "image/jpeg", data: data))
            }
        }
        return images
    }

    private func persist(_ updated: CreatorReferenceLibrarySnapshot) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(updated)
        try FileManager.default.createDirectory(
            at: catalogFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try HardenedAIPersistenceIO.writeAtomicOwnerOnly(data: data, to: catalogFileURL)
        snapshot = updated
    }
}
