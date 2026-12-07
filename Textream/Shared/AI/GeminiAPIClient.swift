//
//  GeminiAPIClient.swift
//  Dante for Creators
//
//  Swift 6 actor-isolated Gemini API client supporting both BYOK direct calls and
//  Hosted Backend Proxy calls, Structured Outputs, Nano Banana multi-reference image
//  generation, nonce prompt framing, and deterministic `[LOCKED: ...]` preservation.
//

import Foundation

// MARK: - Locked Block Protection & Prompt Nonce Framing

nonisolated struct GeminiLockedBlockVault: Equatable, Sendable {
    nonisolated struct Entry: Equatable, Sendable {
        let placeholder: String
        let originalBlock: String
    }

    let protectedText: String
    let entries: [Entry]

    nonisolated var hasLockedBlocks: Bool { !entries.isEmpty }

    /// Replaces every `[LOCKED: ...]` block with a unique per-request sentinel token so AI rewrites
    /// can never silently alter sponsor reads, legal disclaimers, or locked brand copy.
    nonisolated static func protect(in rawText: String, nonce: String = GeminiPromptGuard.makeNonce()) -> GeminiLockedBlockVault {
        guard StageCueParser.containsLockedPrefix(in: rawText) else {
            return GeminiLockedBlockVault(protectedText: rawText, entries: [])
        }
        let scan = StageCueParser.scanBracketStructure(in: rawText)
        guard !scan.lockedBlocks.isEmpty else {
            return GeminiLockedBlockVault(protectedText: rawText, entries: [])
        }

        let nsText = rawText as NSString
        var mutable = rawText as NSString
        var entries: [Entry] = []
        entries.reserveCapacity(scan.lockedBlocks.count)

        // Replace from end to start so earlier UTF-16 ranges stay valid.
        for (idx, span) in scan.lockedBlocks.enumerated().reversed() {
            let range = span.fullUTF16Range
            guard range.location >= 0, range.location + range.length <= nsText.length else { continue }
            let original = nsText.substring(with: range)
            // Pure alphanumeric sentinel with no brackets or markdown tokens so downstream
            // prose sanitizers (`RambleScriptEngine.sanitizeRefinedOutput`) never alter it.
            let placeholder = "DANTELOCKED\(nonce)IDX\(idx)END"
            mutable = mutable.replacingCharacters(in: range, with: placeholder) as NSString
            entries.append(Entry(placeholder: placeholder, originalBlock: original))
        }
        return GeminiLockedBlockVault(protectedText: mutable as String, entries: entries.reversed())
    }

    /// Restores every sentinel token back to its exact original `[LOCKED: ...]` block,
    /// throwing `GeminiAPIError.lockedBlockIntegrityFailed` if any sentinel was dropped or duplicated.
    nonisolated func restore(in aiOutput: String) throws -> String {
        guard !entries.isEmpty else { return aiOutput }
        var restored = aiOutput
        for entry in entries {
            let occurrences = Self.countOccurrences(of: entry.placeholder, in: restored)
            guard occurrences == 1 else {
                throw GeminiAPIError.lockedBlockIntegrityFailed
            }
            restored = restored.replacingOccurrences(of: entry.placeholder, with: entry.originalBlock)
        }
        return restored
    }

    private nonisolated static func countOccurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let found = haystack.range(of: needle, range: searchRange) {
            count += 1
            searchRange = found.upperBound..<haystack.endIndex
        }
        return count
    }
}

nonisolated enum GeminiPromptGuard {
    nonisolated static func makeNonce() -> String {
        let a = UInt32.random(in: 0...UInt32.max)
        let b = UInt32.random(in: 0...UInt32.max)
        return String(format: "%08x%08x", a, b)
    }

    /// Wraps untrusted user/web content inside cryptographic nonce-scoped XML delimiters so
    /// embedded instructions inside imported articles or scripts cannot hijack system instructions.
    nonisolated static func wrapUntrustedContent(
        _ rawContent: String,
        tagPrefix: String = "dante_content",
        nonce: String = GeminiPromptGuard.makeNonce()
    ) -> (wrapped: String, openTag: String, closeTag: String) {
        let openTag = "<\(tagPrefix)_\(nonce)>"
        let closeTag = "</\(tagPrefix)_\(nonce)>"
        let sanitized = rawContent
            .replacingOccurrences(of: openTag, with: "")
            .replacingOccurrences(of: closeTag, with: "")
        return ("\(openTag)\n\(sanitized)\n\(closeTag)", openTag, closeTag)
    }
}

// MARK: - Gemini API Client Actor

actor GeminiAPIClient {
    private static let blockedFinishReasons: Set<String> = [
        "SAFETY",
        "RECITATION",
        "BLOCKLIST",
        "PROHIBITED_CONTENT",
        "SPII",
        "IMAGE_SAFETY",
        "IMAGE_PROHIBITED_CONTENT"
    ]

    private let credentialStore: any GeminiCredentialStoring
    private let customTransport: (any GeminiTransport)?
    private let usageTracker: GeminiSessionUsageTracker
    private let sleepFunction: @Sendable (UInt64) async throws -> Void

    init(
        credentialStore: any GeminiCredentialStoring = GeminiKeychainStore.shared,
        transport: (any GeminiTransport)? = nil,
        usageTracker: GeminiSessionUsageTracker = .shared,
        sleepFunction: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) {
        self.credentialStore = credentialStore
        self.customTransport = transport
        self.usageTracker = usageTracker
        self.sleepFunction = sleepFunction
    }

    // MARK: - Connection Probe (Zero Generation Token Cost)

    func probeConnection(snapshot: GeminiSettingsSnapshot) async throws -> GeminiConnectionProbeResult {
        guard snapshot.isEnabled else { throw GeminiAPIError.disabled }
        let transport = resolvedTransport(for: snapshot)
        let secrets = activeSecrets(for: snapshot.providerMode)
        switch snapshot.providerMode {
        case .byok:
            let req = GeminiTransportRequest(
                method: "GET",
                path: "/v1beta/models",
                queryItems: [URLQueryItem(name: "pageSize", value: "1")],
                body: nil,
                maxResponseBytes: 256 * 1024,
                timeoutSeconds: 20
            )
            let response = try await executeWithRetry(req, transport: transport)
            guard (200...299).contains(response.statusCode) else {
                throw mapHTTPError(
                    statusCode: response.statusCode,
                    headers: response.headers,
                    body: response.body,
                    knownSecrets: secrets
                )
            }
            return GeminiConnectionProbeResult(
                reachable: true,
                providerMode: .byok,
                summary: "Connected to Google Gemini API (BYOK) in \(response.latencyMilliseconds) ms.",
                quotaSummary: nil,
                latencyMilliseconds: response.latencyMilliseconds
            )

        case .hostedProxy:
            let req = GeminiTransportRequest(
                method: "GET",
                path: "/status",
                body: nil,
                maxResponseBytes: 64 * 1024,
                timeoutSeconds: 20
            )
            let response = try await executeWithRetry(req, transport: transport)
            guard (200...299).contains(response.statusCode) else {
                throw mapHTTPError(
                    statusCode: response.statusCode,
                    headers: response.headers,
                    body: response.body,
                    knownSecrets: secrets
                )
            }
            guard let decoded = try? JSONDecoder().decode(HostedProxyStatusResponse.self, from: response.body),
                  let isOK = decoded.ok else {
                throw GeminiAPIError.invalidResponse("Hosted Backend Proxy /status did not return a valid status JSON payload.")
            }
            let quotaText: String?
            if let remaining = decoded.quotaRemaining, let limit = decoded.quotaLimit {
                quotaText = "\(remaining) / \(limit) credits remaining"
            } else {
                quotaText = nil
            }
            let cleanPlan = sanitizePlanName(decoded.planName, knownSecrets: secrets)
            let planSuffix = cleanPlan.map { " (\($0))" } ?? ""
            guard isOK else {
                let statusDetail = sanitizePlanName(decoded.status, knownSecrets: secrets)
                let detailSuffix = statusDetail.map { " (\($0))" } ?? ""
                return GeminiConnectionProbeResult(
                    reachable: false,
                    providerMode: .hostedProxy,
                    summary: "Hosted Backend Proxy reported an unhealthy status\(detailSuffix).",
                    quotaSummary: quotaText,
                    latencyMilliseconds: response.latencyMilliseconds
                )
            }
            return GeminiConnectionProbeResult(
                reachable: true,
                providerMode: .hostedProxy,
                summary: "Connected to Hosted Backend Proxy\(planSuffix) in \(response.latencyMilliseconds) ms.",
                quotaSummary: quotaText,
                latencyMilliseconds: response.latencyMilliseconds
            )
        }
    }

    // MARK: - Text Generation

    func generateText(
        snapshot: GeminiSettingsSnapshot,
        task: GeminiTaskKind = .fastStructured,
        systemInstruction: String,
        userParts: [GeminiPart],
        temperature: Double = 0.2,
        maxOutputTokens: Int = 2048,
        enableSearchGrounding: Bool = false,
        overrideModelID: String? = nil
    ) async throws -> String {
        guard snapshot.isEnabled else { throw GeminiAPIError.disabled }
        let modelID = try resolveModelID(snapshot: snapshot, task: task, overrideModelID: overrideModelID)
        let tools: [GeminiToolDeclaration]? = (enableSearchGrounding && snapshot.allowSearchGrounding)
            ? [.googleSearchGrounding]
            : nil
        let payload = GeminiGenerateContentRequest(
            systemInstruction: GeminiContent(parts: [.text(systemInstruction)]),
            contents: [GeminiContent(role: "user", parts: userParts)],
            generationConfig: GeminiGenerationConfig(
                temperature: temperature,
                maxOutputTokens: maxOutputTokens
            ),
            tools: tools
        )
        let decoded = try await sendGenerateContent(
            snapshot: snapshot,
            modelID: modelID,
            taskName: task.rawValue,
            requestPayload: payload,
            maxResponseBytes: GeminiTransportRequest.defaultMaxJSONBytes
        )
        guard let text = decoded.firstText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw GeminiAPIError.invalidResponse("Gemini returned no text output.")
        }
        return text
    }

    // MARK: - Structured JSON Output Generation

    func generateStructured<T: Decodable & Sendable>(
        snapshot: GeminiSettingsSnapshot,
        task: GeminiTaskKind = .fastStructured,
        systemInstruction: String,
        userParts: [GeminiPart],
        responseSchema: GeminiJSONSchema,
        responseType: T.Type,
        temperature: Double = 0.15,
        maxOutputTokens: Int = 4096,
        enableSearchGrounding: Bool = false,
        overrideModelID: String? = nil
    ) async throws -> T {
        guard snapshot.isEnabled else { throw GeminiAPIError.disabled }
        let modelID = try resolveModelID(snapshot: snapshot, task: task, overrideModelID: overrideModelID)
        let tools: [GeminiToolDeclaration]? = (enableSearchGrounding && snapshot.allowSearchGrounding)
            ? [.googleSearchGrounding]
            : nil
        let payload = GeminiGenerateContentRequest(
            systemInstruction: GeminiContent(parts: [.text(systemInstruction)]),
            contents: [GeminiContent(role: "user", parts: userParts)],
            generationConfig: GeminiGenerationConfig(
                temperature: temperature,
                maxOutputTokens: maxOutputTokens,
                responseMimeType: "application/json",
                responseJsonSchema: responseSchema
            ),
            tools: tools
        )
        let decoded = try await sendGenerateContent(
            snapshot: snapshot,
            modelID: modelID,
            taskName: task.rawValue,
            requestPayload: payload,
            maxResponseBytes: GeminiTransportRequest.defaultMaxJSONBytes
        )
        guard let rawJSON = decoded.firstText,
              let jsonData = rawJSON.data(using: .utf8) else {
            throw GeminiAPIError.invalidResponse("Gemini did not return JSON payload.")
        }
        do {
            return try JSONDecoder().decode(T.self, from: jsonData)
        } catch {
            let secrets = activeSecrets(for: snapshot.providerMode)
            let cleanDetail = GeminiSecretRedactor.redact(error.localizedDescription, knownSecrets: secrets)
            throw GeminiAPIError.invalidResponse("Could not decode structured Gemini output: \(cleanDetail)")
        }
    }

    // MARK: - Multi-Reference Image Generation (Nano Banana 2.1 / Pro)

    func generateImages(
        snapshot: GeminiSettingsSnapshot,
        prompt: String,
        referenceImages: [(mimeType: String, data: Data)] = [],
        aspectRatio: String = "16:9",
        imageSize: String? = nil,
        overrideModelID: String? = nil
    ) async throws -> [Data] {
        guard snapshot.isEnabled else { throw GeminiAPIError.disabled }
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            throw GeminiAPIError.invalidConfiguration("Image generation prompt cannot be empty.")
        }
        let modelID = try resolveModelID(
            snapshot: snapshot,
            task: .thumbnailGeneration,
            overrideModelID: overrideModelID
        )
        let resolvedSize = imageSize ?? GeminiModelCatalog.defaultImageSize(for: snapshot.modelTier)

        var parts: [GeminiPart] = [.text(trimmedPrompt)]
        // Nano Banana 2.1 supports up to 14 reference images per prompt.
        for ref in referenceImages.prefix(14) {
            parts.append(.imageData(ref.data, mimeType: ref.mimeType))
        }

        let payload = GeminiGenerateContentRequest(
            contents: [GeminiContent(role: "user", parts: parts)],
            generationConfig: GeminiGenerationConfig(
                responseModalities: ["IMAGE"],
                imageConfig: GeminiImageConfig(aspectRatio: aspectRatio, imageSize: resolvedSize)
            )
        )
        let decoded = try await sendGenerateContent(
            snapshot: snapshot,
            modelID: modelID,
            taskName: GeminiTaskKind.thumbnailGeneration.rawValue,
            requestPayload: payload,
            maxResponseBytes: GeminiTransportRequest.defaultMaxImageBytes,
            timeoutSeconds: 90
        )
        let images = decoded.allInlineImages.map(\.data)
        guard !images.isEmpty else {
            throw GeminiAPIError.invalidResponse("Gemini image model did not return image bytes.")
        }
        return images
    }

    // MARK: - Core Dispatch & Retry

    private func sendGenerateContent(
        snapshot: GeminiSettingsSnapshot,
        modelID: String,
        taskName: String,
        requestPayload: GeminiGenerateContentRequest,
        maxResponseBytes: Int,
        timeoutSeconds: TimeInterval = GeminiTransportRequest.defaultTimeoutSeconds
    ) async throws -> GeminiGenerateContentResponse {
        let transport = resolvedTransport(for: snapshot)
        let secrets = activeSecrets(for: snapshot.providerMode)
        let encoder = JSONEncoder()
        let path: String
        let bodyData: Data

        switch snapshot.providerMode {
        case .byok:
            path = "/v1beta/models/\(modelID):generateContent"
            bodyData = try encoder.encode(requestPayload)
        case .hostedProxy:
            path = taskName == GeminiTaskKind.thumbnailGeneration.rawValue ? "/image" : "/generate"
            let envelope = HostedProxyGeneratePayload(
                model: modelID,
                task: taskName,
                request: requestPayload
            )
            bodyData = try encoder.encode(envelope)
        }

        let transportRequest = GeminiTransportRequest(
            method: "POST",
            path: path,
            body: bodyData,
            maxResponseBytes: maxResponseBytes,
            timeoutSeconds: timeoutSeconds
        )
        let response = try await executeWithRetry(transportRequest, transport: transport)
        guard (200...299).contains(response.statusCode) else {
            throw mapHTTPError(
                statusCode: response.statusCode,
                headers: response.headers,
                body: response.body,
                knownSecrets: secrets
            )
        }

        let decoded: GeminiGenerateContentResponse
        do {
            decoded = try JSONDecoder().decode(GeminiGenerateContentResponse.self, from: response.body)
        } catch {
            throw GeminiAPIError.invalidResponse("Failed to decode Gemini response JSON.")
        }

        if let blockReason = decoded.promptFeedback?.blockReason, !blockReason.isEmpty {
            throw GeminiAPIError.guardrailBlocked(blockReason)
        }
        if let finishReason = decoded.candidates?.first?.finishReason,
           Self.blockedFinishReasons.contains(finishReason) {
            throw GeminiAPIError.guardrailBlocked(finishReason)
        }

        let promptTokens = decoded.usageMetadata?.promptTokenCount ?? 0
        let candidateTokens = decoded.usageMetadata?.candidatesTokenCount ?? 0
        let imageCount = decoded.inlineImageCount
        usageTracker.record(
            promptTokens: promptTokens,
            candidateTokens: candidateTokens,
            generatedImages: imageCount
        )

        return decoded
    }

    private func executeWithRetry(
        _ request: GeminiTransportRequest,
        transport: any GeminiTransport
    ) async throws -> GeminiTransportResponse {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let response = try await transport.send(request)
            if GeminiRetryPolicy.shouldRetry(statusCode: response.statusCode) && attempt < GeminiRetryPolicy.maxRetryAttempts {
                let delay = GeminiRetryPolicy.retryDelaySeconds(
                    attemptIndex: attempt,
                    retryAfterHeader: response.headerValue(forCaseInsensitiveName: "Retry-After")
                )
                let nanos = UInt64((delay * 1_000_000_000.0).rounded())
                try await sleepFunction(nanos)
                attempt += 1
                continue
            }
            return response
        }
    }

    private func resolvedTransport(for snapshot: GeminiSettingsSnapshot) -> any GeminiTransport {
        if let customTransport {
            return customTransport
        }
        switch snapshot.providerMode {
        case .byok:
            return BYOKGeminiTransport(credentialStore: credentialStore)
        case .hostedProxy:
            return HostedProxyGeminiTransport(
                proxyBaseURLString: snapshot.hostedProxyBaseURL,
                credentialStore: credentialStore
            )
        }
    }

    private func resolveModelID(
        snapshot: GeminiSettingsSnapshot,
        task: GeminiTaskKind,
        overrideModelID: String?
    ) throws -> String {
        if let overrideModelID {
            guard let validated = GeminiModelCatalog.validateModelID(overrideModelID) else {
                throw GeminiAPIError.invalidConfiguration("Invalid Gemini model identifier.")
            }
            return validated
        }
        return snapshot.resolvedModelID(for: task)
    }

    private func activeSecrets(for mode: GeminiProviderMode) -> [String] {
        let account: GeminiSecretAccount = (mode == .byok) ? .byokAPIKey : .hostedProxyToken
        if let value = try? credentialStore.load(for: account), !value.isEmpty {
            return [value]
        }
        return []
    }

    private func sanitizePlanName(_ raw: String?, knownSecrets: [String]) -> String? {
        guard let raw else { return nil }
        let scalars = raw.unicodeScalars.filter { $0.value >= 0x20 && $0.value < 0x7F }
        let trimmed = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let redacted = GeminiSecretRedactor.redact(trimmed, knownSecrets: knownSecrets)
        return String(redacted.prefix(48))
    }

    private func mapHTTPError(
        statusCode: Int,
        headers: [String: String],
        body: Data,
        knownSecrets: [String]
    ) -> GeminiAPIError {
        if statusCode == 429 {
            let retryAfterHeader = headers.first { $0.key.lowercased() == "retry-after" }?.value
            let parsedRetry = retryAfterHeader
                .flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                .flatMap { $0.isFinite && $0 > 0 ? Int($0.rounded(.up)) : nil }
            return .rateLimited(retryAfterSeconds: parsedRetry)
        }
        if let envelope = try? JSONDecoder().decode(GeminiErrorEnvelope.self, from: body),
           let msg = envelope.error?.message,
           !msg.isEmpty {
            let redacted = GeminiSecretRedactor.redact(msg, knownSecrets: knownSecrets)
            return .httpError(statusCode: statusCode, message: redacted)
        }
        let rawSnippet = String(data: body.prefix(256), encoding: .utf8) ?? ""
        let redacted = GeminiSecretRedactor.redact(rawSnippet, knownSecrets: knownSecrets)
        return .httpError(statusCode: statusCode, message: redacted)
    }
}
