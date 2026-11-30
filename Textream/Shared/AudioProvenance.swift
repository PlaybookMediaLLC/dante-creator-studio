//
//  AudioProvenance.swift
//  Dante for Creators
//
//  Pure-Foundation audio origin and timing provenance metadata shared across
//  Tier 1 script models, sidecars, and NLE exporters (zero FluidAudio dependency).
//

import Foundation

nonisolated enum DanteAudioOrigin: String, Codable, Equatable, Hashable, Sendable {
    case humanRecording
    case syntheticReference
    case syntheticVoiceover
    case syntheticAudioDescription

    var isSynthetic: Bool {
        self != .humanRecording
    }

    var badgeLabel: String {
        switch self {
        case .humanRecording:
            return "Human Recording"
        case .syntheticReference:
            return "Synthetic Reference"
        case .syntheticVoiceover:
            return "Synthetic Voiceover"
        case .syntheticAudioDescription:
            return "Synthetic Audio Description"
        }
    }
}

nonisolated enum DanteTimingProvenance: String, Codable, Equatable, Hashable, Sendable {
    /// Derived directly from neural TTS provider token duration frames.
    case providerTokenDurations
    /// Derived from offline forced alignment against rendered PCM.
    case forcedAlignment
    /// Estimated proportionally from rendered segment audio duration.
    case segmentEstimated
}

nonisolated struct DanteAudioProvenance: Codable, Equatable, Hashable, Sendable {
    let origin: DanteAudioOrigin
    let providerID: String?
    let modelRevision: String?
    let voiceID: String?
    let localeIdentifier: String?
    let timingProvenance: DanteTimingProvenance?
    let createdAt: Date

    init(
        origin: DanteAudioOrigin,
        providerID: String? = nil,
        modelRevision: String? = nil,
        voiceID: String? = nil,
        localeIdentifier: String? = nil,
        timingProvenance: DanteTimingProvenance? = nil,
        createdAt: Date = Date()
    ) {
        self.origin = origin
        self.providerID = providerID
        self.modelRevision = modelRevision
        self.voiceID = voiceID
        self.localeIdentifier = localeIdentifier
        self.timingProvenance = timingProvenance
        self.createdAt = createdAt
    }

    var isSynthetic: Bool {
        origin.isSynthetic
    }

    static let humanDefault = DanteAudioProvenance(origin: .humanRecording)
}
