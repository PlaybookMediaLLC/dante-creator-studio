//
//  StudioRemoteProtocol.swift
//  Dante for Creators
//
//  Shared remote control wire protocol (macOS DirectorServer <-> iOS Studio Remote)
//  and customizable hardware key / foot-pedal / clicker action bindings.
//

import Foundation

nonisolated enum StudioBonjour {
    static let serviceType = "_dante-director._tcp"
    static let protocolVersion = "2"
    static let txtVersionKey = "v"
    static let txtScriptsKey = "scripts"
    static let txtLANSyncKey = "sync"

    static let maxPreAuthFrameBytes = 4 * 1024
    static let maxWebSocketMessageBytes = 8 * 1024 * 1024
    static let maxSyncBatchBytes = 6 * 1024 * 1024
    static let maxSyncScriptCount = 500
    static let maxPagesPerScript = 200
    static let maxTitleBytes = 512
    static let maxSingleScriptBytes = 512 * 1024
    static let maxSyncSnippetCount = 500
    static let maxSnippetTriggerBytes = 32
    static let maxSnippetTitleBytes = 512
    static let maxSnippetBodyBytes = 16 * 1024
    static let maxSyncSnippetsBatchBytes = 2 * 1024 * 1024
    static let maxFutureClockSkewSeconds: TimeInterval = 300
}

nonisolated enum StudioRemoteAction: String, Codable, CaseIterable, Sendable {
    case auth
    case setText
    case updateText
    case stop
    case toggleListening
    case pause
    case resume
    case rewindSentence
    case nextPage
    case previousPage
    case adjustSpeed
    case dropMarker
    case listScripts
    case startScript
    case restartTake
    case syncScripts
    case speakProducerCue
    case stageTextUpdate
    case applyStagedEdit
    case discardStagedEdit
}

/// Sanitizes untrusted producer cue strings received over authenticated LAN WebSocket frames
/// before speaking or displaying (`#101a`).
///
/// Enforces:
/// - Strict 200 UTF-8 byte cap and 120 character speaking cap.
/// - Strips ASCII/Unicode control characters (excluding normal space).
/// - Strips Unicode bidirectional override/isolate characters (`U+202A–U+202E`, `U+2066–U+2069`, `U+200E`, `U+200F`, `U+061C`).
/// - Strips XML/SSML angle-bracket tags (`<...>`) and bracketed cue tags (`[...]`) to prevent markup injection.
/// - Collapses repeated whitespace and returns `nil` if empty after sanitization.
nonisolated enum StudioProducerCueSanitizer {
    static let maxPayloadUTF8Bytes = 200
    static let maxSpokenCharacters = 120

    private static let forbiddenBidiScalars: Set<UInt32> = [
        0x061C, // Arabic Letter Mark
        0x200E, // Left-To-Right Mark
        0x200F, // Right-To-Left Mark
        0x202A, // LRE
        0x202B, // RLE
        0x202C, // PDF
        0x202D, // LRO
        0x202E, // RLO
        0x2066, // LRI
        0x2067, // RLI
        0x2068, // FSI
        0x2069, // PDI
    ]

    static func sanitize(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        guard raw.utf8.count <= maxPayloadUTF8Bytes else { return nil }

        // Strip `<...>` XML/SSML tags and `[...]` cue directives deterministically
        var stripped = ""
        stripped.reserveCapacity(raw.count)
        var angleDepth = 0
        var bracketDepth = 0

        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if forbiddenBidiScalars.contains(v) {
                continue
            }
            if scalar == "<" {
                angleDepth += 1
                continue
            }
            if scalar == ">" {
                if angleDepth > 0 { angleDepth -= 1 }
                continue
            }
            if scalar == "[" {
                bracketDepth += 1
                continue
            }
            if scalar == "]" {
                if bracketDepth > 0 { bracketDepth -= 1 }
                continue
            }
            if angleDepth > 0 || bracketDepth > 0 {
                continue
            }

            let cat = scalar.properties.generalCategory
            if cat == .control || cat == .format || cat == .privateUse || cat == .surrogate || cat == .unassigned {
                if scalar == "\n" || scalar == "\r" || scalar == "\t" {
                    stripped.append(" ")
                }
                continue
            }
            if CharacterSet.illegalCharacters.contains(scalar) {
                continue
            }
            stripped.unicodeScalars.append(scalar)
        }

        let collapsed = stripped
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !collapsed.isEmpty else { return nil }
        if collapsed.count > maxSpokenCharacters {
            return String(collapsed.prefix(maxSpokenCharacters)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return collapsed
    }
}

/// Wire command sent from Web Director or native iOS Studio Remote to macOS.
/// Backward-compatible with legacy DirectorCommand JSON payloads.
nonisolated struct StudioRemoteCommand: Codable, Equatable, Sendable {
    let type: String
    let text: String?
    let readCharCount: Int?
    let delta: Double?
    let label: String?
    let scriptID: UUID?
    let pageIndex: Int?
    let scripts: [DanteScript]?
    let requestID: String?
    let snippets: [StudioSnippet]?

    init(
        type: String,
        text: String? = nil,
        readCharCount: Int? = nil,
        delta: Double? = nil,
        label: String? = nil,
        scriptID: UUID? = nil,
        pageIndex: Int? = nil,
        scripts: [DanteScript]? = nil,
        requestID: String? = nil,
        snippets: [StudioSnippet]? = nil
    ) {
        self.type = type
        self.text = text
        self.readCharCount = readCharCount
        self.delta = delta
        self.label = label
        self.scriptID = scriptID
        self.pageIndex = pageIndex
        self.scripts = scripts
        self.requestID = requestID
        self.snippets = snippets
    }

    init(
        action: StudioRemoteAction,
        text: String? = nil,
        readCharCount: Int? = nil,
        delta: Double? = nil,
        label: String? = nil,
        scriptID: UUID? = nil,
        pageIndex: Int? = nil,
        scripts: [DanteScript]? = nil,
        requestID: String? = nil,
        snippets: [StudioSnippet]? = nil
    ) {
        self.init(
            type: action.rawValue,
            text: text,
            readCharCount: readCharCount,
            delta: delta,
            label: label,
            scriptID: scriptID,
            pageIndex: pageIndex,
            scripts: scripts,
            requestID: requestID,
            snippets: snippets
        )
    }

    var action: StudioRemoteAction? {
        StudioRemoteAction(rawValue: type)
    }
}

/// Live teleprompter telemetry broadcast from macOS to Web Director and native iOS Studio Remote.
/// Optional studio fields decode gracefully from legacy payloads and never repeat script words.
nonisolated struct StudioRemoteState: Codable, Equatable, Sendable {
    let highlightedCharCount: Int
    let totalCharCount: Int
    let isActive: Bool
    let isDone: Bool
    let isListening: Bool
    let fontColor: String
    let cueColor: String
    let lastSpokenText: String
    let audioLevels: [Double]

    // Extended Pro Studio telemetry
    let pageIndex: Int?
    let pageCount: Int?
    let currentWPM: Int?
    let paceDeltaSeconds: Int?
    let elapsedSeconds: Int?
    let retakeCount: Int?
    let scriptTitle: String?
    let scrollSpeed: Double?
    /// UTF-16 character offset in the raw (unparsed) script text for Web Director's live read boundary.
    let directorRawCharCount: Int?
    let preRollRemaining: Int?
    let activeScriptID: UUID?

    // Optional Talking Points telemetry (nil in Teleprompter mode; zero wire overhead)
    let displayMode: String?
    let cardIndex: Int?
    let cardCount: Int?
    let cardTitle: String?
    /// Signed remaining seconds on active Talking Point card (negative on overtime).
    let cardRemainingSeconds: Int?
    let cardTargetSeconds: Int?

    init(
        highlightedCharCount: Int,
        totalCharCount: Int,
        isActive: Bool,
        isDone: Bool,
        isListening: Bool,
        fontColor: String,
        cueColor: String,
        lastSpokenText: String,
        audioLevels: [Double],
        pageIndex: Int? = nil,
        pageCount: Int? = nil,
        currentWPM: Int? = nil,
        paceDeltaSeconds: Int? = nil,
        elapsedSeconds: Int? = nil,
        retakeCount: Int? = nil,
        scriptTitle: String? = nil,
        scrollSpeed: Double? = nil,
        directorRawCharCount: Int? = nil,
        preRollRemaining: Int? = nil,
        activeScriptID: UUID? = nil,
        displayMode: String? = nil,
        cardIndex: Int? = nil,
        cardCount: Int? = nil,
        cardTitle: String? = nil,
        cardRemainingSeconds: Int? = nil,
        cardTargetSeconds: Int? = nil
    ) {
        self.highlightedCharCount = highlightedCharCount
        self.totalCharCount = totalCharCount
        self.isActive = isActive
        self.isDone = isDone
        self.isListening = isListening
        self.fontColor = fontColor
        self.cueColor = cueColor
        self.lastSpokenText = lastSpokenText
        self.audioLevels = audioLevels
        self.pageIndex = pageIndex
        self.pageCount = pageCount
        self.currentWPM = currentWPM
        self.paceDeltaSeconds = paceDeltaSeconds
        self.elapsedSeconds = elapsedSeconds
        self.retakeCount = retakeCount
        self.scriptTitle = scriptTitle
        self.scrollSpeed = scrollSpeed
        self.directorRawCharCount = directorRawCharCount
        self.preRollRemaining = preRollRemaining
        self.activeScriptID = activeScriptID
        self.displayMode = displayMode
        self.cardIndex = cardIndex
        self.cardCount = cardCount
        self.cardTitle = cardTitle
        self.cardRemainingSeconds = cardRemainingSeconds
        self.cardTargetSeconds = cardTargetSeconds
    }

    var progress: Double {
        if displayMode == PrompterDisplayMode.talkingPoints.rawValue,
           let cardIndex,
           let cardCount,
           cardCount > 0 {
            return min(1.0, max(0.0, Double(cardIndex + 1) / Double(cardCount)))
        }
        guard totalCharCount > 0 else { return 0 }
        return min(1.0, max(0.0, Double(highlightedCharCount) / Double(totalCharCount)))
    }
}

// MARK: - Studio Remote v2 Server Envelopes

nonisolated enum StudioRemoteMessageType: String, Codable, Equatable, Sendable {
    case state
    case scriptList
    case syncScriptsResult
    case commandResult
    case scriptLibraryChanged
}

/// Compact metadata summary sent to iOS Studio Remote for browsing and launching Mac scripts
/// without shipping full script bodies over every refresh.
nonisolated struct StudioRemoteScriptSummary: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let title: String
    let previewSnippet: String
    let pageCount: Int
    let spokenWordCount: Int
    let estimatedSeconds: Int
    let targetWPM: Int
    let presetID: CreatorPresetID?
    let isPinned: Bool
    let updatedAt: Date
    let localeIdentifier: String?
    let linkedVariantGroupID: UUID?

    init(
        id: UUID,
        title: String,
        previewSnippet: String,
        pageCount: Int,
        spokenWordCount: Int,
        estimatedSeconds: Int,
        targetWPM: Int,
        presetID: CreatorPresetID?,
        isPinned: Bool,
        updatedAt: Date,
        localeIdentifier: String? = nil,
        linkedVariantGroupID: UUID? = nil
    ) {
        self.id = id
        self.title = title
        self.previewSnippet = previewSnippet
        self.pageCount = max(1, pageCount)
        self.spokenWordCount = max(0, spokenWordCount)
        self.estimatedSeconds = max(0, estimatedSeconds)
        self.targetWPM = min(max(targetWPM, 90), 240)
        self.presetID = presetID
        self.isPinned = isPinned
        self.updatedAt = updatedAt
        self.localeIdentifier = ScriptLanguageVariants.normalizeLocaleIdentifier(localeIdentifier)
        self.linkedVariantGroupID = ScriptLanguageVariants.validatedGroupID(linkedVariantGroupID)
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, previewSnippet, pageCount, spokenWordCount, estimatedSeconds
        case targetWPM, presetID, isPinned, updatedAt, localeIdentifier, linkedVariantGroupID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let title = try container.decode(String.self, forKey: .title)
        let previewSnippet = try container.decode(String.self, forKey: .previewSnippet)
        let pageCount = try container.decode(Int.self, forKey: .pageCount)
        let spokenWordCount = try container.decode(Int.self, forKey: .spokenWordCount)
        let estimatedSeconds = try container.decode(Int.self, forKey: .estimatedSeconds)
        let targetWPM = try container.decode(Int.self, forKey: .targetWPM)
        let presetID = try container.decodeIfPresent(CreatorPresetID.self, forKey: .presetID)
        let isPinned = try container.decode(Bool.self, forKey: .isPinned)
        let updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        let rawLocale = try? container.decodeIfPresent(String.self, forKey: .localeIdentifier)
        let rawGroupID: UUID?
        if let decodedUUID = try? container.decodeIfPresent(UUID.self, forKey: .linkedVariantGroupID) {
            rawGroupID = decodedUUID
        } else if let rawString = try? container.decodeIfPresent(String.self, forKey: .linkedVariantGroupID) {
            rawGroupID = UUID(uuidString: rawString)
        } else {
            rawGroupID = nil
        }
        self.init(
            id: id,
            title: title,
            previewSnippet: previewSnippet,
            pageCount: pageCount,
            spokenWordCount: spokenWordCount,
            estimatedSeconds: estimatedSeconds,
            targetWPM: targetWPM,
            presetID: presetID,
            isPinned: isPinned,
            updatedAt: updatedAt,
            localeIdentifier: rawLocale,
            linkedVariantGroupID: rawGroupID
        )
    }

    var formattedDuration: String {
        let clamped = max(0, estimatedSeconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let remainder = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainder)
        }
        return String(format: "%d:%02d", minutes, remainder)
    }
}

extension StudioRemoteScriptSummary {
    @MainActor
    init(script: DanteScript) {
        let metrics = script.metrics
        self.init(
            id: script.id,
            title: script.displayTitle,
            previewSnippet: script.previewSnippet,
            pageCount: script.pages.count,
            spokenWordCount: metrics.spokenWordCount,
            estimatedSeconds: metrics.estimatedSeconds,
            targetWPM: script.targetWPM,
            presetID: script.presetID,
            isPinned: script.isPinned,
            updatedAt: script.updatedAt,
            localeIdentifier: script.localeIdentifier,
            linkedVariantGroupID: script.linkedVariantGroupID
        )
    }
}

nonisolated struct StudioRemoteScriptListPayload: Codable, Equatable, Sendable {
    let messageType: StudioRemoteMessageType
    let activeScriptID: UUID?
    let isSessionActive: Bool
    let scripts: [StudioRemoteScriptSummary]
    let lanSyncEnabled: Bool
    let requestID: String?

    init(
        activeScriptID: UUID?,
        isSessionActive: Bool,
        scripts: [StudioRemoteScriptSummary],
        lanSyncEnabled: Bool,
        requestID: String? = nil
    ) {
        self.messageType = .scriptList
        self.activeScriptID = activeScriptID
        self.isSessionActive = isSessionActive
        self.scripts = scripts
        self.lanSyncEnabled = lanSyncEnabled
        self.requestID = requestID
    }
}

nonisolated struct StudioRemoteSyncPayload: Codable, Equatable, Sendable {
    let messageType: StudioRemoteMessageType
    let scripts: [DanteScript]
    let serverTimestamp: Date
    let lanSyncEnabled: Bool
    let requestID: String?
    let snippets: [StudioSnippet]?

    init(
        scripts: [DanteScript],
        serverTimestamp: Date = Date(),
        lanSyncEnabled: Bool,
        requestID: String? = nil,
        snippets: [StudioSnippet]? = nil
    ) {
        self.messageType = .syncScriptsResult
        self.scripts = scripts
        self.serverTimestamp = serverTimestamp
        self.lanSyncEnabled = lanSyncEnabled
        self.requestID = requestID
        self.snippets = snippets
    }
}

nonisolated struct StudioRemoteCommandResult: Codable, Equatable, Sendable {
    let messageType: StudioRemoteMessageType
    let action: String
    let ok: Bool
    let error: String?
    let activeScriptID: UUID?
    let requestID: String?

    init(
        action: String,
        ok: Bool,
        error: String? = nil,
        activeScriptID: UUID? = nil,
        requestID: String? = nil
    ) {
        self.messageType = .commandResult
        self.action = action
        self.ok = ok
        self.error = error
        self.activeScriptID = activeScriptID
        self.requestID = requestID
    }

    init(
        action: StudioRemoteAction,
        ok: Bool,
        error: String? = nil,
        activeScriptID: UUID? = nil,
        requestID: String? = nil
    ) {
        self.init(
            action: action.rawValue,
            ok: ok,
            error: error,
            activeScriptID: activeScriptID,
            requestID: requestID
        )
    }

    func withRequestID(_ requestID: String?) -> StudioRemoteCommandResult {
        StudioRemoteCommandResult(
            action: action,
            ok: ok,
            error: error,
            activeScriptID: activeScriptID,
            requestID: requestID ?? self.requestID
        )
    }
}

nonisolated struct StudioRemoteLibraryChangedPayload: Codable, Equatable, Sendable {
    let messageType: StudioRemoteMessageType
    let lanSyncEnabled: Bool
    let updatedAt: Date

    init(lanSyncEnabled: Bool, updatedAt: Date = Date()) {
        self.messageType = .scriptLibraryChanged
        self.lanSyncEnabled = lanSyncEnabled
        self.updatedAt = updatedAt
    }
}

nonisolated enum StudioRemoteServerMessage: Equatable, Sendable {
    case state(StudioRemoteState)
    case scriptList(StudioRemoteScriptListPayload)
    case syncScriptsResult(StudioRemoteSyncPayload)
    case commandResult(StudioRemoteCommandResult)
    case scriptLibraryChanged(StudioRemoteLibraryChangedPayload)

    private struct EnvelopeHeader: Decodable {
        let messageType: StudioRemoteMessageType?
    }

    static func decode(from data: Data, decoder: JSONDecoder = StudioRemoteCodec.makeDecoder()) throws -> StudioRemoteServerMessage {
        let header = try? decoder.decode(EnvelopeHeader.self, from: data)
        switch header?.messageType {
        case .scriptList:
            return .scriptList(try decoder.decode(StudioRemoteScriptListPayload.self, from: data))
        case .syncScriptsResult:
            return .syncScriptsResult(try decoder.decode(StudioRemoteSyncPayload.self, from: data))
        case .commandResult:
            return .commandResult(try decoder.decode(StudioRemoteCommandResult.self, from: data))
        case .scriptLibraryChanged:
            return .scriptLibraryChanged(try decoder.decode(StudioRemoteLibraryChangedPayload.self, from: data))
        case .state, .none:
            return .state(try decoder.decode(StudioRemoteState.self, from: data))
        }
    }
}

// MARK: - Wire Codec, Security & Payload Validation

nonisolated enum StudioRemoteCodec {
    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        if let sentinelKey = DanteScript.allowHookVariantOverflowSentinelKey {
            decoder.userInfo[sentinelKey] = true
        }
        if let packagingSentinelKey = ScriptPackaging.allowPackagingOverflowSentinelKey {
            decoder.userInfo[packagingSentinelKey] = true
        }
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let fractional = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string) {
                return fractional
            }
            if let standard = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(string) {
                return standard
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date string: \(string)"
            )
        }
        return decoder
    }
}

nonisolated enum StudioRemoteSecurity {
    /// Constant-time UTF-8 comparison for pairing PINs and shared auth tokens.
    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard !a.isEmpty, a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }
}

nonisolated enum StudioRemoteValidationError: Error, LocalizedError, Equatable, Sendable {
    case tooManyScripts(limit: Int)
    case titleTooLong(limit: Int)
    case tooManyPages(limit: Int)
    case scriptTooLarge(limit: Int)
    case batchTooLarge(limit: Int)
    case duplicateScriptID
    case tooManySnippets(limit: Int)
    case snippetTooLarge(limit: Int)
    case snippetsBatchTooLarge(limit: Int)
    case duplicateSnippetID
    case invalidSnippetTrigger

    var errorDescription: String? {
        switch self {
        case .tooManyScripts(let limit):
            return "Sync payload exceeds maximum of \(limit) scripts."
        case .titleTooLong(let limit):
            return "A script title exceeds the maximum of \(limit) bytes."
        case .tooManyPages(let limit):
            return "A script exceeds the maximum of \(limit) pages."
        case .scriptTooLarge(let limit):
            return "A script exceeds the maximum size of \(limit / 1024) KB."
        case .batchTooLarge(let limit):
            return "Total sync payload exceeds the maximum size of \(limit / (1024 * 1024)) MB."
        case .duplicateScriptID:
            return "Sync payload contains duplicate script identifiers."
        case .tooManySnippets(let limit):
            return "Sync payload exceeds maximum of \(limit) snippets."
        case .snippetTooLarge(let limit):
            return limit >= 1024
                ? "A studio snippet exceeds the maximum size of \(limit / 1024) KB."
                : "A studio snippet field exceeds the maximum size of \(limit) bytes."
        case .snippetsBatchTooLarge(let limit):
            return "Snippets sync payload exceeds the maximum size of \(limit / (1024 * 1024)) MB."
        case .duplicateSnippetID:
            return "Snippets sync payload contains duplicate snippet identifiers."
        case .invalidSnippetTrigger:
            return "Snippets sync payload contains an active snippet with an empty trigger."
        }
    }
}

nonisolated enum StudioRemotePayloadValidator {
    static let maxLocaleIdentifierBytes = ScriptLanguageVariants.maxLocaleIdentifierBytes
    static let maxSpeakerVoiceAssignments = 64
    static let maxVariantsPerGroup = ScriptLanguageVariants.maxVariantsPerGroup
    private static let uuidByteSize = 36

    /// Computes the exact byte budget consumed by `scripts` under `validateSyncPayload`
    /// so peers can bound outbound snippets to the remaining combined LAN budget (`API-3`).
    static func remainingSnippetByteBudget(forScripts scripts: [DanteScript]) -> Int {
        var scriptsBytes = 0
        for script in scripts {
            scriptsBytes += script.title.utf8.count
            scriptsBytes += script.localeIdentifier?.utf8.count ?? 0
            if ScriptLanguageVariants.validatedGroupID(script.linkedVariantGroupID) != nil {
                scriptsBytes += uuidByteSize
            }
            if let assignments = script.speakerVoiceAssignments {
                for (role, assignment) in assignments {
                    scriptsBytes += role.utf8.count
                    switch assignment {
                    case .humanRole:
                        scriptsBytes += 8
                    case .syntheticStockVoice(let voiceID, let displayName):
                        scriptsBytes += voiceID.utf8.count + displayName.utf8.count
                    }
                }
            }
            for page in script.pages {
                scriptsBytes += page.utf8.count
            }
            for hook in script.hookVariants.prefix(DanteScript.maxHookVariantsCount) {
                scriptsBytes += hook.utf8.count
            }
            for tag in DanteScript.normalizedTags(script.tags) {
                scriptsBytes += tag.utf8.count
            }
            for pageTitle in script.pageTitles.prefix(StudioBonjour.maxPagesPerScript) {
                scriptsBytes += pageTitle.utf8.count
            }
            if let packaging = script.normalizedPackaging {
                scriptsBytes += packaging.estimatedUTF8Bytes
            }
        }
        let remainingCombined = max(0, StudioBonjour.maxSyncBatchBytes - scriptsBytes)
        return min(StudioBonjour.maxSyncSnippetsBatchBytes, remainingCombined)
    }

    static func validateSyncScripts(
        _ scripts: [DanteScript],
        now: Date = Date()
    ) -> Result<[DanteScript], StudioRemoteValidationError> {
        switch validateSyncScriptsWithByteCount(scripts, now: now) {
        case .success(let value):
            return .success(value.scripts)
        case .failure(let error):
            return .failure(error)
        }
    }

    static func validateSyncSnippets(
        _ snippets: [StudioSnippet],
        now: Date = Date()
    ) -> Result<[StudioSnippet], StudioRemoteValidationError> {
        switch validateSyncSnippetsWithByteCount(snippets, now: now) {
        case .success(let value):
            return .success(value.snippets)
        case .failure(let error):
            return .failure(error)
        }
    }

    /// Validates scripts and optional snippets together, enforcing the combined
    /// `scriptsBytes + snippetsBytes <= StudioBonjour.maxSyncBatchBytes` frame budget.
    static func validateSyncPayload(
        scripts: [DanteScript],
        snippets: [StudioSnippet]?,
        now: Date = Date()
    ) -> Result<(scripts: [DanteScript], snippets: [StudioSnippet]?), StudioRemoteValidationError> {
        let scriptsResult = validateSyncScriptsWithByteCount(scripts, now: now)
        guard case .success(let validatedScripts) = scriptsResult else {
            if case .failure(let error) = scriptsResult { return .failure(error) }
            return .failure(.batchTooLarge(limit: StudioBonjour.maxSyncBatchBytes))
        }
        guard let snippets else {
            return .success((scripts: validatedScripts.scripts, snippets: nil))
        }
        let snippetsResult = validateSyncSnippetsWithByteCount(snippets, now: now)
        guard case .success(let validatedSnippets) = snippetsResult else {
            if case .failure(let error) = snippetsResult { return .failure(error) }
            return .failure(.snippetsBatchTooLarge(limit: StudioBonjour.maxSyncSnippetsBatchBytes))
        }
        guard validatedScripts.totalBytes + validatedSnippets.totalBytes <= StudioBonjour.maxSyncBatchBytes else {
            return .failure(.batchTooLarge(limit: StudioBonjour.maxSyncBatchBytes))
        }
        return .success((scripts: validatedScripts.scripts, snippets: validatedSnippets.snippets))
    }

    private static func validateSyncSnippetsWithByteCount(
        _ snippets: [StudioSnippet],
        now: Date
    ) -> Result<(snippets: [StudioSnippet], totalBytes: Int), StudioRemoteValidationError> {
        guard snippets.count <= StudioBonjour.maxSyncSnippetCount else {
            return .failure(.tooManySnippets(limit: StudioBonjour.maxSyncSnippetCount))
        }
        let maxTimestamp = now.addingTimeInterval(StudioBonjour.maxFutureClockSkewSeconds)
        var seenIDs = Set<UUID>()
        seenIDs.reserveCapacity(snippets.count)
        var totalBytes = 0
        var sanitized: [StudioSnippet] = []
        sanitized.reserveCapacity(snippets.count)

        for snippet in snippets {
            guard seenIDs.insert(snippet.id).inserted else {
                return .failure(.duplicateSnippetID)
            }
            if !snippet.isDeleted && snippet.trigger.isEmpty {
                return .failure(.invalidSnippetTrigger)
            }
            let triggerBytes = snippet.trigger.utf8.count
            let titleBytes = snippet.title.utf8.count
            let bodyBytes = snippet.body.utf8.count
            if triggerBytes > StudioBonjour.maxSnippetTriggerBytes {
                return .failure(.snippetTooLarge(limit: StudioBonjour.maxSnippetTriggerBytes))
            }
            if titleBytes > StudioBonjour.maxSnippetTitleBytes {
                return .failure(.snippetTooLarge(limit: StudioBonjour.maxSnippetTitleBytes))
            }
            if bodyBytes > StudioBonjour.maxSnippetBodyBytes {
                return .failure(.snippetTooLarge(limit: StudioBonjour.maxSnippetBodyBytes))
            }
            let snippetBytes = triggerBytes + titleBytes + bodyBytes
            totalBytes += snippetBytes
            guard totalBytes <= StudioBonjour.maxSyncSnippetsBatchBytes else {
                return .failure(.snippetsBatchTooLarge(limit: StudioBonjour.maxSyncSnippetsBatchBytes))
            }

            let clampedCreated = min(snippet.createdAt, maxTimestamp)
            let clampedUpdated = min(snippet.updatedAt, maxTimestamp)
            let clampedDeleted = snippet.deletedAt.map { min($0, maxTimestamp) }
            sanitized.append(
                StudioSnippet(
                    id: snippet.id,
                    trigger: snippet.trigger,
                    title: snippet.title,
                    body: snippet.body,
                    isLocked: snippet.isLocked,
                    createdAt: clampedCreated,
                    updatedAt: clampedUpdated,
                    deletedAt: clampedDeleted
                )
            )
        }
        return .success((snippets: sanitized, totalBytes: totalBytes))
    }

    private static func validateSyncScriptsWithByteCount(
        _ scripts: [DanteScript],
        now: Date
    ) -> Result<(scripts: [DanteScript], totalBytes: Int), StudioRemoteValidationError> {
        guard scripts.count <= StudioBonjour.maxSyncScriptCount else {
            return .failure(.tooManyScripts(limit: StudioBonjour.maxSyncScriptCount))
        }
        let maxTimestamp = now.addingTimeInterval(StudioBonjour.maxFutureClockSkewSeconds)
        var seenIDs = Set<UUID>()
        seenIDs.reserveCapacity(scripts.count)
        var totalBytes = 0
        var sanitized: [DanteScript] = []
        sanitized.reserveCapacity(scripts.count)

        for script in scripts {
            guard seenIDs.insert(script.id).inserted else {
                return .failure(.duplicateScriptID)
            }
            let titleBytes = script.title.utf8.count
            guard titleBytes <= StudioBonjour.maxTitleBytes else {
                return .failure(.titleTooLong(limit: StudioBonjour.maxTitleBytes))
            }
            guard script.pages.count <= StudioBonjour.maxPagesPerScript else {
                return .failure(.tooManyPages(limit: StudioBonjour.maxPagesPerScript))
            }

            // Defense-in-depth for programmatic/untrusted payloads (wire JSON decode also coerces malformed values).
            let sanitizedLocale: String?
            if let rawLocale = script.localeIdentifier {
                let rawBytes = rawLocale.utf8.count
                guard rawBytes <= maxLocaleIdentifierBytes else {
                    return .failure(.scriptTooLarge(limit: StudioBonjour.maxSingleScriptBytes))
                }
                let trimmed = rawLocale.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    sanitizedLocale = nil
                } else if let normalized = ScriptLanguageVariants.normalizeLocaleIdentifier(trimmed) {
                    sanitizedLocale = normalized
                } else {
                    return .failure(.scriptTooLarge(limit: StudioBonjour.maxSingleScriptBytes))
                }
            } else {
                sanitizedLocale = nil
            }
            let localeBytes = sanitizedLocale?.utf8.count ?? 0

            // Note: Do NOT hard-reject >maxVariantsPerGroup during LAN sync; offline multi-device merges
            // can legitimately exceed 24 scripts in a group and would permanently deadlock sync.
            // Creation enforces `maxVariantsPerGroup`, and `ScriptLanguageVariants.groupedSections`
            // safely renders overflow scripts standalone so zero scripts are ever lost.
            let sanitizedGroupID: UUID?
            if let rawGroupID = script.linkedVariantGroupID {
                guard ScriptLanguageVariants.isValidGroupID(rawGroupID) else {
                    return .failure(.scriptTooLarge(limit: StudioBonjour.maxSingleScriptBytes))
                }
                sanitizedGroupID = rawGroupID
            } else {
                sanitizedGroupID = nil
            }
            let groupIDBytes = sanitizedGroupID == nil ? 0 : uuidByteSize

            var assignmentsBytes = 0
            if let assignments = script.speakerVoiceAssignments {
                guard assignments.count <= maxSpeakerVoiceAssignments else {
                    return .failure(.scriptTooLarge(limit: StudioBonjour.maxSingleScriptBytes))
                }
                for (role, assignment) in assignments {
                    assignmentsBytes += role.utf8.count
                    switch assignment {
                    case .humanRole:
                        assignmentsBytes += 8
                    case .syntheticStockVoice(let voiceID, let displayName):
                        assignmentsBytes += voiceID.utf8.count + displayName.utf8.count
                    }
                }
            }
            guard script.hookVariants.count <= DanteScript.maxHookVariantsCount else {
                return .failure(.scriptTooLarge(limit: StudioBonjour.maxSingleScriptBytes))
            }

            let sanitizedPackaging: ScriptPackaging?
            if let rawPackaging = script.packaging, script.purgedAt == nil {
                guard rawPackaging.workingTitles.count <= ScriptPackaging.maxWorkingTitlesCount else {
                    return .failure(.scriptTooLarge(limit: StudioBonjour.maxSingleScriptBytes))
                }
                for title in rawPackaging.workingTitles {
                    guard title.utf8.count <= ScriptPackaging.maxWorkingTitleUTF8Bytes else {
                        return .failure(.scriptTooLarge(limit: StudioBonjour.maxSingleScriptBytes))
                    }
                }
                guard rawPackaging.viewerPromise.utf8.count <= ScriptPackaging.maxViewerPromiseUTF8Bytes else {
                    return .failure(.scriptTooLarge(limit: StudioBonjour.maxSingleScriptBytes))
                }
                let validatedThumb: String?
                if let rawThumb = rawPackaging.thumbnailAssetID, !rawThumb.isEmpty {
                    guard let valid = ScriptPackaging.validatedThumbnailAssetID(rawThumb) else {
                        return .failure(.scriptTooLarge(limit: StudioBonjour.maxSingleScriptBytes))
                    }
                    validatedThumb = valid
                } else {
                    validatedThumb = nil
                }
                let normalized = ScriptPackaging(
                    workingTitles: rawPackaging.workingTitles,
                    selectedWorkingTitleIndex: rawPackaging.selectedWorkingTitleIndex,
                    viewerPromise: rawPackaging.viewerPromise,
                    thumbnailAssetID: validatedThumb
                ).normalizedOrNil()
                sanitizedPackaging = normalized
            } else {
                sanitizedPackaging = nil
            }
            let packagingBytes = sanitizedPackaging?.estimatedUTF8Bytes ?? 0

            let pagesBytes = script.pages.reduce(0) { $0 + $1.utf8.count }
            let hookVariantsBytes = script.hookVariants.reduce(0) { $0 + $1.utf8.count }
            let normalizedTags = DanteScript.normalizedTags(script.tags)
            let boundedPageTitles = Array(script.pageTitles.prefix(StudioBonjour.maxPagesPerScript))
            let tagsBytes = normalizedTags.reduce(0) { $0 + $1.utf8.count }
            let pageTitlesBytes = boundedPageTitles.reduce(0) { $0 + $1.utf8.count }
            let scriptBytes = titleBytes + pagesBytes + hookVariantsBytes + tagsBytes + pageTitlesBytes + localeBytes + groupIDBytes + assignmentsBytes + packagingBytes
            guard scriptBytes <= StudioBonjour.maxSingleScriptBytes else {
                return .failure(.scriptTooLarge(limit: StudioBonjour.maxSingleScriptBytes))
            }
            totalBytes += scriptBytes
            guard totalBytes <= StudioBonjour.maxSyncBatchBytes else {
                return .failure(.batchTooLarge(limit: StudioBonjour.maxSyncBatchBytes))
            }

            let clampedCreated = min(script.createdAt, maxTimestamp)
            let clampedUpdated = min(script.updatedAt, maxTimestamp)
            let clampedDeleted = script.deletedAt.map { min($0, maxTimestamp) }
            let clampedPurged = script.purgedAt.map { min($0, maxTimestamp) }
            sanitized.append(
                DanteScript(
                    id: script.id,
                    title: script.title,
                    pages: script.pages.isEmpty ? [""] : script.pages,
                    presetID: script.presetID,
                    targetWPM: script.targetWPM,
                    isPinned: script.isPinned,
                    createdAt: clampedCreated,
                    updatedAt: clampedUpdated,
                    deletedAt: clampedDeleted,
                    folderID: script.folderID,
                    tags: normalizedTags,
                    pageTitles: boundedPageTitles,
                    localeIdentifier: sanitizedLocale,
                    speakerVoiceAssignments: script.speakerVoiceAssignments,
                    linkedVariantGroupID: sanitizedGroupID,
                    hookVariants: script.hookVariants,
                    activeHookVariantIndex: script.clampedActiveHookVariantIndex,
                    purgedAt: clampedPurged,
                    packaging: sanitizedPackaging
                )
            )
        }
        return .success((scripts: sanitized, totalBytes: totalBytes))
    }
}

// MARK: - Hands-Free Hardware Control Bindings

extension Notification.Name {
    nonisolated static let studioControlBindingsDidChange = Notification.Name("dante.studio.controlBindingsDidChange")
}

nonisolated enum StudioKeyAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case togglePause
    case rewindSentence
    case nextPage
    case previousPage
    case speedUp
    case speedDown
    case dropMarker
    case editCurrentLine
    case stop

    var id: String { rawValue }

    var label: String {
        switch self {
        case .togglePause:     return "Play / Pause"
        case .rewindSentence:  return "Rewind Sentence"
        case .nextPage:        return "Next Page"
        case .previousPage:    return "Previous Page"
        case .speedUp:         return "Increase Speed"
        case .speedDown:       return "Decrease Speed"
        case .dropMarker:      return "Drop Take Marker"
        case .editCurrentLine: return "Edit Current Line"
        case .stop:            return "Stop Prompter"
        }
    }

    var systemImage: String {
        switch self {
        case .togglePause:     return "playpause.fill"
        case .rewindSentence:  return "arrow.uturn.backward"
        case .nextPage:        return "forward.end.fill"
        case .previousPage:    return "backward.end.fill"
        case .speedUp:         return "plus.circle"
        case .speedDown:       return "minus.circle"
        case .dropMarker:      return "flag.fill"
        case .editCurrentLine: return "pencil.line"
        case .stop:            return "stop.fill"
        }
    }
}

/// Customizable macOS HID keyCode mapping supporting presenter clickers
/// (PageUp/PageDown/Left/Right/Period), USB & Bluetooth foot pedals (F13–F19, Space),
/// and keyboard shortcuts.
nonisolated struct StudioControlBindings: Codable, Equatable, Sendable {
    static let defaultsKey = "dante.studio.controlBindings"

    /// Maps macOS virtual keyCode -> StudioKeyAction.
    var keyCodeMap: [UInt16: StudioKeyAction]

    init(keyCodeMap: [UInt16: StudioKeyAction] = StudioControlBindings.defaultKeyCodeMap) {
        self.keyCodeMap = keyCodeMap
    }

    static let defaultKeyCodeMap: [UInt16: StudioKeyAction] = [
        49:  .togglePause,     // Space / Foot pedal center
        47:  .togglePause,     // Period (Logitech presenter blank/pause button)
        53:  .stop,            // Escape
        14:  .editCurrentLine, // E key (Local-only mid-take inline edit)
        123: .rewindSentence,  // Left Arrow
        124: .nextPage,        // Right Arrow
        121: .nextPage,        // Page Down (Presenter clicker forward)
        116: .previousPage,    // Page Up (Presenter clicker back)
        126: .speedUp,         // Up Arrow
        125: .speedDown,       // Down Arrow
        46:  .dropMarker,      // M key (Drop NLE marker)
        105: .togglePause,     // F13 (Foot pedal 1)
        107: .rewindSentence,  // F14 (Foot pedal 2)
        113: .dropMarker,      // F15 (Foot pedal 3)
        106: .previousPage,    // F16
        64:  .nextPage,        // F17
        79:  .speedDown,       // F18
        80:  .speedUp          // F19
    ]

    func action(forKeyCode keyCode: UInt16) -> StudioKeyAction? {
        keyCodeMap[keyCode]
    }

    mutating func bind(keyCode: UInt16, to action: StudioKeyAction?) {
        if let action {
            keyCodeMap[keyCode] = action
        } else {
            keyCodeMap.removeValue(forKey: keyCode)
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> StudioControlBindings {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(StudioControlBindings.self, from: data) else {
            return StudioControlBindings()
        }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
        NotificationCenter.default.post(name: .studioControlBindingsDidChange, object: defaults)
    }
}
