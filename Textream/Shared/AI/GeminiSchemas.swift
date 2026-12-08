//
//  GeminiSchemas.swift
//  Dante for Creators
//
//  Strictly typed `nonisolated` + `Sendable` wire models for the Google Gemini REST API
//  (`/v1beta/models/{id}:generateContent`), Structured Outputs JSON Schema,
//  Nano Banana image generation, and typed error surfaces.
//

import Foundation

// MARK: - Typed API Errors

nonisolated enum GeminiAPIError: Error, LocalizedError, Equatable, Sendable {
    case disabled
    case missingCredential(GeminiProviderMode)
    case invalidConfiguration(String)
    case invalidEndpoint(String)
    case redirectBlocked
    case responseTooLarge(maxBytes: Int)
    case rateLimited(retryAfterSeconds: Int?)
    case httpError(statusCode: Int, message: String)
    case guardrailBlocked(String)
    case networkFailure(String)
    case invalidResponse(String)
    case lockedBlockIntegrityFailed
    case keychainFailure(String)

    nonisolated var errorDescription: String? {
        switch self {
        case .disabled:
            return "Gemini AI is turned off. Enable it in Settings → Connections → Gemini AI."
        case .missingCredential(let mode):
            switch mode {
            case .byok:
                return "Add your Google AI Studio API key in Settings → Connections → Gemini AI."
            case .hostedProxy:
                return "Sign in or add your Hosted Backend Proxy token in Settings → Connections → Gemini AI."
            }
        case .invalidConfiguration(let detail):
            return GeminiSecretRedactor.redact(detail)
        case .invalidEndpoint(let detail):
            return GeminiSecretRedactor.redact(detail)
        case .redirectBlocked:
            return "Gemini request attempted an HTTP redirect, which is blocked for security."
        case .responseTooLarge(let maxBytes):
            return "Gemini response exceeded the \(max(1, maxBytes / (1024 * 1024))) MB safety limit."
        case .rateLimited(let retryAfter):
            if let retryAfter, retryAfter > 0 {
                return "Gemini rate limit reached. Try again in \(retryAfter) seconds."
            }
            return "Gemini rate limit reached. Please wait a moment and try again."
        case .httpError(let statusCode, let message):
            let clean = GeminiSecretRedactor.redact(message)
            if statusCode == 401 || statusCode == 403 {
                return "Authentication failed (HTTP \(statusCode)). Check your Gemini credentials in Settings."
            }
            return clean.isEmpty
                ? "Gemini API returned HTTP \(statusCode)."
                : "Gemini API error (HTTP \(statusCode)): \(clean)"
        case .guardrailBlocked(let reason):
            return "Gemini could not complete this request due to content safety filters (\(reason))."
        case .networkFailure(let detail):
            return "Couldn't reach Gemini API: \(GeminiSecretRedactor.redact(detail))"
        case .invalidResponse(let detail):
            return "Received an unreadable response from Gemini: \(GeminiSecretRedactor.redact(detail))"
        case .lockedBlockIntegrityFailed:
            return "AI output altered a [LOCKED: ...] block. Your original script was kept unchanged."
        case .keychainFailure(let detail):
            return GeminiSecretRedactor.redact(detail)
        }
    }
}

// MARK: - JSON Schema Builder for Gemini Structured Outputs

nonisolated indirect enum GeminiJSONSchema: Encodable, Equatable, Sendable {
    case string(description: String? = nil, enumValues: [String]? = nil)
    case integer(description: String? = nil)
    case number(description: String? = nil)
    case boolean(description: String? = nil)
    case array(items: GeminiJSONSchema, description: String? = nil)
    case object(
        properties: [String: GeminiJSONSchema],
        required: [String],
        description: String? = nil,
        additionalProperties: Bool = false
    )

    private nonisolated enum CodingKeys: String, CodingKey {
        case type
        case description
        case enumValues = "enum"
        case items
        case properties
        case required
        case additionalProperties
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .string(let description, let enumValues):
            try container.encode("string", forKey: .type)
            try container.encodeIfPresent(description, forKey: .description)
            if let enumValues, !enumValues.isEmpty {
                try container.encode(enumValues, forKey: .enumValues)
            }
        case .integer(let description):
            try container.encode("integer", forKey: .type)
            try container.encodeIfPresent(description, forKey: .description)
        case .number(let description):
            try container.encode("number", forKey: .type)
            try container.encodeIfPresent(description, forKey: .description)
        case .boolean(let description):
            try container.encode("boolean", forKey: .type)
            try container.encodeIfPresent(description, forKey: .description)
        case .array(let items, let description):
            try container.encode("array", forKey: .type)
            try container.encode(items, forKey: .items)
            try container.encodeIfPresent(description, forKey: .description)
        case .object(let properties, let required, let description, let additionalProperties):
            try container.encode("object", forKey: .type)
            try container.encode(properties, forKey: .properties)
            try container.encode(required, forKey: .required)
            try container.encodeIfPresent(description, forKey: .description)
            try container.encode(additionalProperties, forKey: .additionalProperties)
        }
    }
}

// MARK: - Multimodal Content & Request Payloads

nonisolated struct GeminiInlineData: Codable, Equatable, Sendable {
    let mimeType: String
    let data: String
}

nonisolated struct GeminiFileData: Codable, Equatable, Sendable {
    let mimeType: String
    let fileUri: String
}

nonisolated struct GeminiPart: Codable, Equatable, Sendable {
    let text: String?
    let inlineData: GeminiInlineData?
    let fileData: GeminiFileData?
    let thought: Bool?

    nonisolated init(
        text: String? = nil,
        inlineData: GeminiInlineData? = nil,
        fileData: GeminiFileData? = nil,
        thought: Bool? = nil
    ) {
        self.text = text
        self.inlineData = inlineData
        self.fileData = fileData
        self.thought = thought
    }

    nonisolated static func text(_ value: String) -> GeminiPart {
        GeminiPart(text: value)
    }

    nonisolated static func imageData(_ data: Data, mimeType: String = "image/jpeg") -> GeminiPart {
        GeminiPart(inlineData: GeminiInlineData(mimeType: mimeType, data: data.base64EncodedString()))
    }
}

nonisolated struct GeminiContent: Codable, Equatable, Sendable {
    let role: String?
    let parts: [GeminiPart]

    nonisolated init(role: String? = nil, parts: [GeminiPart]) {
        self.role = role
        self.parts = parts
    }
}

nonisolated struct GeminiImageConfig: Encodable, Equatable, Sendable {
    let aspectRatio: String
    let imageSize: String

    nonisolated init(aspectRatio: String = "16:9", imageSize: String = "2K") {
        self.aspectRatio = aspectRatio
        self.imageSize = imageSize
    }
}

nonisolated struct GeminiGenerationConfig: Encodable, Equatable, Sendable {
    let temperature: Double?
    let maxOutputTokens: Int?
    let responseMimeType: String?
    let responseJsonSchema: GeminiJSONSchema?
    let responseModalities: [String]?
    let imageConfig: GeminiImageConfig?

    nonisolated init(
        temperature: Double? = nil,
        maxOutputTokens: Int? = nil,
        responseMimeType: String? = nil,
        responseJsonSchema: GeminiJSONSchema? = nil,
        responseModalities: [String]? = nil,
        imageConfig: GeminiImageConfig? = nil
    ) {
        self.temperature = temperature
        self.maxOutputTokens = maxOutputTokens
        self.responseMimeType = responseMimeType
        self.responseJsonSchema = responseJsonSchema
        self.responseModalities = responseModalities
        self.imageConfig = imageConfig
    }
}

nonisolated struct GeminiToolDeclaration: Encodable, Equatable, Sendable {
    let googleSearch: [String: String]?

    nonisolated static var googleSearchGrounding: GeminiToolDeclaration {
        GeminiToolDeclaration(googleSearch: [:])
    }

    private nonisolated enum CodingKeys: String, CodingKey {
        case googleSearch = "google_search"
    }
}

nonisolated struct GeminiGenerateContentRequest: Encodable, Equatable, Sendable {
    let systemInstruction: GeminiContent?
    let contents: [GeminiContent]
    let generationConfig: GeminiGenerationConfig?
    let tools: [GeminiToolDeclaration]?

    nonisolated init(
        systemInstruction: GeminiContent? = nil,
        contents: [GeminiContent],
        generationConfig: GeminiGenerationConfig? = nil,
        tools: [GeminiToolDeclaration]? = nil
    ) {
        self.systemInstruction = systemInstruction
        self.contents = contents
        self.generationConfig = generationConfig
        self.tools = tools
    }
}

// MARK: - Response Payloads

nonisolated struct GeminiUsageMetadata: Decodable, Equatable, Sendable {
    let promptTokenCount: Int?
    let candidatesTokenCount: Int?
    let totalTokenCount: Int?
}

nonisolated struct GeminiPromptFeedback: Decodable, Equatable, Sendable {
    let blockReason: String?
}

nonisolated struct GeminiCandidate: Decodable, Equatable, Sendable {
    let content: GeminiContent?
    let finishReason: String?
}

nonisolated struct GeminiGenerateContentResponse: Decodable, Equatable, Sendable {
    let candidates: [GeminiCandidate]?
    let usageMetadata: GeminiUsageMetadata?
    let promptFeedback: GeminiPromptFeedback?

    nonisolated var firstText: String? {
        guard let parts = candidates?.first?.content?.parts else { return nil }
        let combined = parts
            .filter { $0.thought != true }
            .compactMap(\.text)
            .joined()
        return combined.isEmpty ? nil : combined
    }

    nonisolated var inlineImageCount: Int {
        guard let candidates else { return 0 }
        var count = 0
        for candidate in candidates {
            for part in candidate.content?.parts ?? [] {
                if let inline = part.inlineData,
                   inline.mimeType.lowercased().hasPrefix("image/"),
                   !inline.data.isEmpty {
                    count += 1
                }
            }
        }
        return count
    }

    nonisolated var allInlineImages: [(mimeType: String, data: Data)] {
        guard let candidates else { return [] }
        var images: [(mimeType: String, data: Data)] = []
        for candidate in candidates {
            for part in candidate.content?.parts ?? [] {
                if let inline = part.inlineData,
                   inline.mimeType.lowercased().hasPrefix("image/"),
                   let decoded = Data(base64Encoded: inline.data),
                   !decoded.isEmpty {
                    images.append((mimeType: inline.mimeType, data: decoded))
                }
            }
        }
        return images
    }
}

nonisolated struct GeminiErrorEnvelope: Decodable, Equatable, Sendable {
    nonisolated struct APIErrorBody: Decodable, Equatable, Sendable {
        let code: Int?
        let message: String?
        let status: String?
    }
    let error: APIErrorBody?
}

// MARK: - Hosted Proxy Envelope & Connection Probe

nonisolated struct HostedProxyGeneratePayload: Encodable, Equatable, Sendable {
    let model: String
    let task: String
    let request: GeminiGenerateContentRequest
}

nonisolated struct HostedProxyStatusResponse: Decodable, Equatable, Sendable {
    let ok: Bool?
    let status: String?
    let quotaRemaining: Int?
    let quotaLimit: Int?
    let planName: String?
}

nonisolated struct GeminiConnectionProbeResult: Equatable, Sendable {
    let reachable: Bool
    let providerMode: GeminiProviderMode
    let summary: String
    let quotaSummary: String?
    let latencyMilliseconds: Int
}
