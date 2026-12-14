//
//  EnterpriseNDAPolicy.swift
//  Dante for Creators
//
//  Organization-level Enterprise NDA compliance shield (`enforce_local_only_media`
//  and `allow_hosted_ai`). When an organization enables local-only media enforcement,
//  cloud speech recognition, R2 asset/handoff uploads, and hosted AI proxying are
//  deterministically blocked so script audio and media never leave the local device
//  (forcing offline on-device GGUF ASR `.local`).
//
//  Strictly Foundation-only, `nonisolated`, `Sendable` (ADR-003, ADR-014).
//

import Foundation

/// Speech execution mode mandated by an organization's `EnterpriseNDAPolicy`.
nonisolated enum EnterpriseSpeechExecutionMode: String, Codable, Equatable, Hashable, Sendable {
    /// Offline on-device GGUF speech recognition only; cloud speech backends are prohibited.
    case localOfflineGGUF = "local_offline_gguf"
    /// Creator may choose between offline on-device ASR and permitted cloud speech engines.
    case userSelectable = "user_selectable"
}

/// Cloud-adjacent capabilities gated by `EnterpriseNDAPolicy`.
nonisolated enum EnterpriseCloudCapability: String, Codable, Equatable, Hashable, Sendable {
    case cloudSpeechRecognition = "cloud_speech_recognition"
    case cloudAssetUpload = "cloud_asset_upload"
    case hostedAIProxy = "hosted_ai_proxy"
}

/// Deterministic decision returned when evaluating a capability against `EnterpriseNDAPolicy`.
nonisolated struct EnterprisePolicyDecision: Equatable, Hashable, Sendable {
    let capability: EnterpriseCloudCapability
    let isPermitted: Bool
    let reason: String

    nonisolated init(
        capability: EnterpriseCloudCapability,
        isPermitted: Bool,
        reason: String
    ) {
        self.capability = capability
        self.isPermitted = isPermitted
        self.reason = reason
    }
}

/// Immutable enterprise compliance policy synced from organization security settings
/// (`GET /v1/orgs/{orgId}/security`).
nonisolated struct EnterpriseNDAPolicy: Codable, Equatable, Hashable, Sendable {
    let orgID: String?
    let enforceLocalOnlyMedia: Bool
    let allowHostedAI: Bool
    let ssoEnforced: Bool
    let requireMFA: Bool
    let updatedAt: Date?
    let orgName: String
    let policyHash: String

    enum CodingKeys: String, CodingKey {
        case orgID = "org_id"
        case enforceLocalOnlyMedia = "enforce_local_only_media"
        case allowHostedAI = "allow_hosted_ai"
        case ssoEnforced = "sso_enforced"
        case requireMFA = "require_mfa"
        case updatedAt = "updated_at"
        case orgName = "org_name"
        case policyHash = "policy_hash"
    }

    nonisolated init(
        orgID: String? = nil,
        enforceLocalOnlyMedia: Bool,
        allowHostedAI: Bool,
        ssoEnforced: Bool = false,
        requireMFA: Bool = false,
        updatedAt: Date? = nil,
        orgName: String = "",
        policyHash: String = ""
    ) {
        let trimmedOrgID = orgID?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.orgID = (trimmedOrgID?.isEmpty == false) ? trimmedOrgID : nil
        self.enforceLocalOnlyMedia = enforceLocalOnlyMedia
        self.allowHostedAI = allowHostedAI
        self.ssoEnforced = ssoEnforced
        self.requireMFA = requireMFA
        self.updatedAt = updatedAt
        self.orgName = orgName.trimmingCharacters(in: .whitespacesAndNewlines)
        self.policyHash = policyHash.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawOrgID = try container.decodeIfPresent(String.self, forKey: .orgID)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.orgID = (rawOrgID?.isEmpty == false) ? rawOrgID : nil
        self.enforceLocalOnlyMedia = try container.decode(Bool.self, forKey: .enforceLocalOnlyMedia)
        self.allowHostedAI = try container.decode(Bool.self, forKey: .allowHostedAI)
        self.ssoEnforced = try container.decodeIfPresent(Bool.self, forKey: .ssoEnforced) ?? false
        self.requireMFA = try container.decodeIfPresent(Bool.self, forKey: .requireMFA) ?? false
        self.orgName = (try container.decodeIfPresent(String.self, forKey: .orgName) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.policyHash = (try container.decodeIfPresent(String.self, forKey: .policyHash) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if let rawUpdatedAt = try? container.decodeIfPresent(String.self, forKey: .updatedAt) {
            self.updatedAt = Self.parseISO8601Date(rawUpdatedAt)
        } else {
            self.updatedAt = try? container.decodeIfPresent(Date.self, forKey: .updatedAt)
        }
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(orgID, forKey: .orgID)
        try container.encode(enforceLocalOnlyMedia, forKey: .enforceLocalOnlyMedia)
        try container.encode(allowHostedAI, forKey: .allowHostedAI)
        try container.encode(ssoEnforced, forKey: .ssoEnforced)
        try container.encode(requireMFA, forKey: .requireMFA)
        if let updatedAt {
            try container.encode(Self.formatISO8601Date(updatedAt), forKey: .updatedAt)
        }
        try container.encode(orgName, forKey: .orgName)
        try container.encode(policyHash, forKey: .policyHash)
    }

    private nonisolated static func parseISO8601Date(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: trimmed)
    }

    private nonisolated static func formatISO8601Date(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// Standard non-NDA default policy for personal / non-restricted workspaces.
    nonisolated static let standardDefault = EnterpriseNDAPolicy(
        enforceLocalOnlyMedia: false,
        allowHostedAI: true,
        orgName: "Personal Studio",
        policyHash: "default-standard"
    )

    /// Restricted JSON payload keys that carry media/audio/video/thumbnail bytes or URLs and MUST
    /// be blocked locally on ALL sync record types (including `.script`) when `localOnlyNDAMode`
    /// is active (parity with Go `backend/internal/sync` NDA restricted media keys).
    nonisolated static let restrictedMediaPayloadKeys: Set<String> = [
        "media",
        "mediaData",
        "mediaUrl",
        "mediaBytes",
        "mediaBase64",
        "mediaAsset",
        "takeMedia",
        "thumbnail",
        "thumbnails",
        "thumbnailData",
        "thumbnailUrl",
        "thumbnailBase64",
        "thumbnailBytes",
        "image",
        "imageData",
        "imageUrl",
        "imageBase64",
        "audio",
        "audioData",
        "audioUrl",
        "audioBase64",
        "rawAudio",
        "video",
        "videoData",
        "videoUrl",
        "videoBase64",
        "rawVideo",
        "recording",
        "recordingData",
        "recordingUrl",
        "attachment"
    ]

    private nonisolated static func normalizePayloadKey(_ key: String) -> String {
        key
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
    }

    private nonisolated static let normalizedRestrictedMediaKeys: Set<String> = Set(
        restrictedMediaPayloadKeys.map { normalizePayloadKey($0) }
    )

    /// Returns `true` when `key` matches a restricted media/thumbnail/audio/video payload field
    /// (case-insensitive, snake_case-insensitive, and kebab-case-insensitive).
    nonisolated static func isRestrictedMediaPayloadKey(_ key: String) -> Bool {
        normalizedRestrictedMediaKeys.contains(normalizePayloadKey(key))
    }

    /// Detects inline `data:image/`, `data:video/`, or `data:audio/` URI payloads inside strings
    /// (parity with Go `backend/internal/sync.containsNDAMediaContent`).
    nonisolated static func inlineMediaDataURIScheme(in value: String) -> String? {
        guard !value.isEmpty else { return nil }
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let restrictedSchemes = ["data:image/", "data:video/", "data:audio/"]
        for scheme in restrictedSchemes where lower.contains(scheme) {
            return scheme
        }
        return nil
    }

    /// Convenience factory for strict NDA organizations locking all speech/media/AI on-device.
    nonisolated static func strictNDA(
        orgName: String,
        policyHash: String,
        orgID: String? = nil
    ) -> EnterpriseNDAPolicy {
        EnterpriseNDAPolicy(
            orgID: orgID,
            enforceLocalOnlyMedia: true,
            allowHostedAI: false,
            orgName: orgName,
            policyHash: policyHash
        )
    }

    /// Indicates whether strict local-only NDA media mode is active for this organization.
    nonisolated var localOnlyNDAMode: Bool {
        enforceLocalOnlyMedia
    }

    /// Cloud speech recognition is strictly disabled when `enforceLocalOnlyMedia == true`,
    /// forcing on-device offline GGUF ASR (`.local`).
    nonisolated var isCloudSpeechPermitted: Bool {
        !enforceLocalOnlyMedia
    }

    /// Required ASR execution mode under this policy.
    nonisolated var requiredSpeechMode: EnterpriseSpeechExecutionMode {
        enforceLocalOnlyMedia ? .localOfflineGGUF : .userSelectable
    }

    /// Cloud asset uploads (thumbnails, brand assets, and R2 editor handoff bundles) are
    /// strictly blocked when `enforceLocalOnlyMedia == true`.
    nonisolated var isCloudAssetUploadPermitted: Bool {
        !enforceLocalOnlyMedia
    }

    /// Hosted AI proxy calls are permitted ONLY when `allowHostedAI == true` AND
    /// `enforceLocalOnlyMedia == false` (fail-closed under NDA local-only enforcement).
    nonisolated var isHostedAIProxyPermitted: Bool {
        allowHostedAI && !enforceLocalOnlyMedia
    }

    /// Returns `true` when `policyHash` is a canonical 64-character lowercase hexadecimal SHA-256 digest.
    nonisolated var hasCanonicalSHA256Hash: Bool {
        guard policyHash.count == 64 else { return false }
        return policyHash.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39) || (v >= 0x61 && v <= 0x66)
        }
    }

    /// Evaluates a specific cloud capability and returns an auditable permit/deny decision.
    nonisolated func evaluate(_ capability: EnterpriseCloudCapability) -> EnterprisePolicyDecision {
        let displayOrg = !orgName.isEmpty ? orgName : (orgID ?? "Organization")
        switch capability {
        case .cloudSpeechRecognition:
            if isCloudSpeechPermitted {
                return EnterprisePolicyDecision(
                    capability: capability,
                    isPermitted: true,
                    reason: "\(displayOrg) permits cloud or local speech recognition."
                )
            }
            return EnterprisePolicyDecision(
                capability: capability,
                isPermitted: false,
                reason: "\(displayOrg) NDA policy enforces local-only media: offline GGUF ASR (.local) is mandatory."
            )

        case .cloudAssetUpload:
            if isCloudAssetUploadPermitted {
                return EnterprisePolicyDecision(
                    capability: capability,
                    isPermitted: true,
                    reason: "\(displayOrg) permits encrypted R2 thumbnail and editor handoff uploads."
                )
            }
            return EnterprisePolicyDecision(
                capability: capability,
                isPermitted: false,
                reason: "\(displayOrg) NDA policy enforces local-only media: R2 thumbnail and handoff uploads are blocked."
            )

        case .hostedAIProxy:
            if isHostedAIProxyPermitted {
                return EnterprisePolicyDecision(
                    capability: capability,
                    isPermitted: true,
                    reason: "\(displayOrg) permits hosted AI proxy requests."
                )
            }
            if enforceLocalOnlyMedia {
                return EnterprisePolicyDecision(
                    capability: capability,
                    isPermitted: false,
                    reason: "\(displayOrg) NDA policy enforces local-only media: hosted AI proxy is blocked."
                )
            }
            return EnterprisePolicyDecision(
                capability: capability,
                isPermitted: false,
                reason: "\(displayOrg) policy disables hosted AI proxy requests."
            )
        }
    }

    /// Compact status badge label for Studio HUD / Settings security indicators.
    nonisolated var shieldStatusLabel: String {
        if enforceLocalOnlyMedia {
            return "NDA Shield Active · Local-Only Media"
        }
        if !allowHostedAI {
            return "Org Policy · Hosted AI Disabled"
        }
        return "Standard Cloud Policy"
    }

    /// Deterministic single-line audit summary suitable for compliance logs and security panels.
    nonisolated var complianceAuditSummary: String {
        let displayOrg = !orgName.isEmpty ? orgName : (orgID ?? "Unnamed Organization")
        let hashPreview = policyHash.isEmpty ? "unhashed" : String(policyHash.prefix(12))
        let speechStatus = isCloudSpeechPermitted ? "selectable" : "local-only-gguf"
        let uploadStatus = isCloudAssetUploadPermitted ? "allowed" : "blocked"
        let aiStatus = isHostedAIProxyPermitted ? "allowed" : "blocked"
        return "org=\(displayOrg) | nda_local_only=\(enforceLocalOnlyMedia) | speech=\(speechStatus) | r2_uploads=\(uploadStatus) | hosted_ai=\(aiStatus) | policy_hash=\(hashPreview)"
    }
}
