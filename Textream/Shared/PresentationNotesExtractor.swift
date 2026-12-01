//
//  PresentationNotesExtractor.swift
//  Dante for Creators
//

import Foundation

/// Backward-compatible façade over `ScriptImporter` and `ArchiveZipReader`.
typealias PPTXZipReader = ArchiveZipReader

nonisolated enum PresentationNotesExtractor {

    nonisolated enum ExtractionError: LocalizedError {
        case unsupportedFormat
        case extractionFailed(String)
        case noNotesFound

        nonisolated var errorDescription: String? {
            switch self {
            case .unsupportedFormat:
                return "Unsupported file format. Please drop a .pptx or .key file."
            case .extractionFailed(let detail):
                return "Failed to extract notes: \(detail)"
            case .noNotesFound:
                return "No presenter notes found in this presentation."
            }
        }
    }

    static func extractNotes(from url: URL) throws -> [String] {
        let ext = url.pathExtension.lowercased()
        do {
            switch ext {
            case "pptx":
                return try ScriptImporter.parsePPTX(fromURL: url).pages
            case "key":
                return try ScriptImporter.parseKeynote(fromURL: url).pages
            default:
                throw ExtractionError.unsupportedFormat
            }
        } catch let error as ExtractionError {
            throw error
        } catch let error as ScriptImportError {
            throw mapError(error)
        } catch {
            throw ExtractionError.extractionFailed(error.localizedDescription)
        }
    }

    /// Parses presenter notes directly from PPTX ZIP bytes in memory without
    /// spawning external subprocesses.
    static func extractPPTXNotes(fromArchiveData data: Data) throws -> [String] {
        do {
            return try ScriptImporter.parsePPTX(fromArchiveData: data).pages
        } catch let error as ScriptImportError {
            throw mapError(error)
        } catch {
            throw ExtractionError.extractionFailed(error.localizedDescription)
        }
    }

    private static func mapError(_ error: ScriptImportError) -> ExtractionError {
        switch error {
        case .unsupportedFormat:
            return .unsupportedFormat
        case .noNotesFound, .emptyDocument:
            return .noNotesFound
        case .unsupportedLegacyFormat(let detail),
             .encryptedFile(let detail),
             .sizeLimitExceeded(let detail),
             .extractionFailed(let detail):
            return .extractionFailed(detail)
        }
    }
}
