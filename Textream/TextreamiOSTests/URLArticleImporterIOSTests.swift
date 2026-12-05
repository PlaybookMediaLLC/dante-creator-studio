//
//  URLArticleImporterIOSTests.swift
//  TextreamiOSTests
//
//  iOS / iPadOS Swift 6 strict-concurrency tests for Issue #40:
//  - AppModel.importArticle (explicit Unfiled vs Project, opt-in Talking Points switch, page 0 selection)
//  - URLScriptImportViewModel Swift 6 concurrency, mode switching cache & rapid double-fetch generation guard
//  - TalkingPointsParser round-trip & graceful error classification on iOS
//

import Foundation
import os
import Testing
@testable import TextreamiOS

private nonisolated final class IOSStubArticleFetcher: WebArticleFetching, Sendable {
    private let stateLock: OSAllocatedUnfairLock<(callCount: Int, handler: @Sendable (String) async throws -> FetchedWebDocument)>

    init(handler: @escaping @Sendable (String) async throws -> FetchedWebDocument) {
        self.stateLock = OSAllocatedUnfairLock(initialState: (0, handler))
    }

    var callCount: Int {
        stateLock.withLock { $0.callCount }
    }

    nonisolated func fetch(urlString: String) async throws -> FetchedWebDocument {
        let handler = stateLock.withLock { state -> @Sendable (String) async throws -> FetchedWebDocument in
            state.callCount += 1
            return state.handler
        }
        return try await handler(urlString)
    }
}

@Suite("URL Article Importer (iOS)", .serialized)
struct URLArticleImporterIOSTests {

    @MainActor
    private func makeIsolatedModel() -> (AppModel, String) {
        let suiteName = "dante.ios.test.urlimport.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let model = AppModel(defaults: defaults)
        return (model, suiteName)
    }

    @MainActor
    @Test
    func appModelImportArticleHonorsExplicitUnfiledAndOptInTalkingPointsSwitch() throws {
        let (model, suiteName) = makeIsolatedModel()
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let folder = model.createFolder(name: "Newsletters")
        model.selectedFolderFilter = .folder(folder.id)
        model.displayMode = .teleprompter

        let html = """
        <html><head><title>iOS Studio Tips</title></head><body><article>
          <h1>iOS Studio Tips</h1>
          <h2>Lens Placement</h2>
          <p>Mount your iPhone at eye level so viewers feel direct natural engagement throughout every take.</p>
          <h2>Audio Clarity</h2>
          <p>Use a compact lavalier or shotgun microphone close to your voice to minimize room echo cleanly.</p>
        </article></body></html>
        """
        let url = try #require(URL(string: "https://example.com/ios-tips"))
        let article = try HTMLReadabilityExtractor.extract(
            from: FetchedWebDocument(finalURL: url, displayHost: "example.com", contentKind: .html, text: html)
        )
        let talkingPointsResult = try URLArticleScriptConverter.convert(
            article,
            options: URLScriptImportOptions(mode: .talkingPoints, splitOnHeadings: true)
        )

        // Verify TalkingPointsParser round-trip directly on iOS target
        let parsed = TalkingPointsParser.parse(pages: talkingPointsResult.pages)
        #expect(parsed.hasStructuredBullets)
        #expect(parsed.cards.allSatisfy { $0.sectionTitle != nil })

        // 1. Default opt-in = false MUST preserve teleprompter displayMode and honor explicit nil (Unfiled)
        let unfiledScript = model.importArticle(
            from: talkingPointsResult,
            folderID: nil,
            switchToTalkingPointsIfOptedIn: false
        )
        #expect(unfiledScript.folderID == nil)
        #expect(unfiledScript.pages.count == 2)
        #expect(model.selectedScriptID == unfiledScript.id)
        #expect(model.selectedPageIndex == 0)
        #expect(model.displayMode == .teleprompter)

        // 2. Explicit folder + opt-in switch mutates displayMode to .talkingPoints
        let projectScript = model.importArticle(
            from: talkingPointsResult,
            folderID: folder.id,
            switchToTalkingPointsIfOptedIn: true
        )
        #expect(projectScript.folderID == folder.id)
        #expect(model.displayMode == .talkingPoints)
    }

    @MainActor
    @Test
    func viewModelRapidDoubleFetchHonorsLatestGenerationAndSurfacesErrors() async throws {
        let slowURL = try #require(URL(string: "https://example.com/slow"))
        let fastURL = try #require(URL(string: "https://example.com/fast"))

        let stub = IOSStubArticleFetcher { urlString in
            if urlString.contains("/slow") {
                try await Task.sleep(nanoseconds: 250_000_000)
                return FetchedWebDocument(
                    finalURL: slowURL,
                    displayHost: "example.com",
                    contentKind: .html,
                    text: "<html><head><title>Stale Slow Article</title></head><body><article><h1>Stale Slow Article</h1><p>This older slow response should never overwrite a newer fast fetch.</p></article></body></html>"
                )
            } else {
                return FetchedWebDocument(
                    finalURL: fastURL,
                    displayHost: "example.com",
                    contentKind: .html,
                    text: "<html><head><title>Latest Fast Article</title></head><body><article><h1>Latest Fast Article</h1><p>This newer fast article should win cleanly across Swift 6 task isolation boundaries.</p></article></body></html>"
                )
            }
        }

        let vm = URLScriptImportViewModel(initialURLString: "https://example.com/slow", fetcher: stub)
        vm.fetch()
        vm.urlInput = "https://example.com/fast"
        vm.fetch()

        for _ in 0..<100 {
            if vm.previewResult != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 300_000_000)

        #expect(vm.previewResult?.title == "Latest Fast Article")
        #expect(vm.editableTitle == "Latest Fast Article")

        // Insecure http:// URL triggers safe https:// suggestion without fetching
        vm.urlInput = "http://example.com/insecure-post"
        vm.fetch()
        #expect(vm.currentError == .insecureScheme(suggestedHTTPS: "https://example.com/insecure-post"))
    }
}
