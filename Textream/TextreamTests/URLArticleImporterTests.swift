//
//  URLArticleImporterTests.swift
//  TextreamTests
//
//  Comprehensive deterministic offline tests for Issue #40:
//  - AC-1: Clean HTTPS article/newsletter/press-release extraction without boilerplate,
//    charset & Windows-1252 C1 entity decoding, RTL/CJK, Markdown/plainText, bracket safety
//  - AC-2: Clean Full Text & Talking Points cue-card modes, heading-to-page split,
//    TalkingPointsParser round-trip, ViewModel caching, generation & double-commit guards
//  - AC-3: URL validation, SSRF & NAT64 IPv6 allowlist, single-hop redirect verification,
//    HTTP status/paywall/bot/SPA classification, streaming 4 MiB cap, cancellation, adversarial stress
//

import Foundation
import os
import XCTest
@testable import Textream

// MARK: - Deterministic Offline Mock URLProtocol (Lock-Protected, Zero @unchecked Sendable)

private nonisolated struct MockURLReply: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let chunks: [Data]
    let error: Error?

    init(
        statusCode: Int = 200,
        headers: [String: String] = ["Content-Type": "text/html; charset=utf-8"],
        body: Data = Data(),
        chunks: [Data]? = nil,
        error: Error? = nil
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.chunks = chunks ?? (body.isEmpty ? [] : [body])
        self.error = error
    }
}

private nonisolated final class MockArticleURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> MockURLReply

    private static let handlerLock = OSAllocatedUnfairLock<Handler?>(initialState: nil)
    private static let requestsLock = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])

    static func install(handler: @escaping Handler) {
        requestsLock.withLock { $0.removeAll() }
        handlerLock.withLock { $0 = handler }
    }

    static func reset() {
        handlerLock.withLock { $0 = nil }
        requestsLock.withLock { $0.removeAll() }
    }

    static func recordedRequests() -> [URLRequest] {
        requestsLock.withLock { $0 }
    }

    private let cancelledLock = OSAllocatedUnfairLock<Bool>(initialState: false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let incomingRequest = request
        Self.requestsLock.withLock { $0.append(incomingRequest) }
        guard let handler = Self.handlerLock.withLock({ $0 }),
              let url = incomingRequest.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let reply = handler(request)
        if cancelledLock.withLock({ $0 }) { return }

        if let error = reply.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }

        guard let response = HTTPURLResponse(
            url: url,
            statusCode: reply.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: reply.headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
            return
        }

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in reply.chunks {
            if cancelledLock.withLock({ $0 }) { return }
            client?.urlProtocol(self, didLoad: chunk)
        }
        if cancelledLock.withLock({ $0 }) { return }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        cancelledLock.withLock { $0 = true }
    }
}

private nonisolated final class StubArticleFetcher: WebArticleFetching, Sendable {
    private let stateLock: OSAllocatedUnfairLock<(callCount: Int, response: @Sendable (String) async throws -> FetchedWebDocument)>

    init(response: @escaping @Sendable (String) async throws -> FetchedWebDocument) {
        self.stateLock = OSAllocatedUnfairLock(initialState: (0, response))
    }

    var callCount: Int {
        stateLock.withLock { $0.callCount }
    }

    nonisolated func fetch(urlString: String) async throws -> FetchedWebDocument {
        let handler = stateLock.withLock { state -> @Sendable (String) async throws -> FetchedWebDocument in
            state.callCount += 1
            return state.response
        }
        return try await handler(urlString)
    }
}

// MARK: - Test Suite

final class URLArticleImporterTests: XCTestCase {

    override func tearDown() {
        MockArticleURLProtocol.reset()
        super.tearDown()
    }

    private func makeTestFetcher(
        resolvedIPs: [ResolvedIPAddress] = [.ipv4(0x5DB8_D822)], // 93.184.216.34 (public)
        resolver: HostAddressResolver? = nil,
        proxyDetector: @escaping @Sendable (URL) -> Bool = { _ in false },
        allowEmptyRemoteAddressMetricsForTesting: Bool = true
    ) -> URLSessionWebArticleFetcher {
        let configFactory: @Sendable () -> URLSessionConfiguration = {
            let config = URLSessionWebArticleFetcher.makeDefaultConfiguration()
            config.protocolClasses = [MockArticleURLProtocol.self]
            return config
        }
        let effectiveResolver: HostAddressResolver = resolver ?? { _ in resolvedIPs }
        return URLSessionWebArticleFetcher(
            sessionConfigurationFactory: configFactory,
            hostResolver: effectiveResolver,
            proxyDetector: proxyDetector,
            allowEmptyRemoteAddressMetricsForTesting: allowEmptyRemoteAddressMetricsForTesting
        )
    }

    // MARK: - AC-3: Strict Public-Web URL Validation

    func testURLValidatorAcceptsPublicHTTPSIncludingMediumAuthorAndPercentEncodedQueries() {
        let medium = WebURLValidator.validate("https://medium.com/@creator_handle/how-we-script-videos-12345?newsletter_token=example123&q=a%25b")
        guard case .success(let ok) = medium else {
            return XCTFail("Expected Medium /@author URL with %25 query to validate, got \(medium)")
        }
        XCTAssertEqual(ok.normalizedHost, "medium.com")

        let substack = WebURLValidator.validate("  <https://newsletter.example.org/p/creator-workflow#section-2>  ")
        guard case .success(let ok2) = substack else {
            return XCTFail("Expected angle-bracketed URL to validate, got \(substack)")
        }
        XCTAssertEqual(ok2.normalizedHost, "newsletter.example.org")
        XCTAssertNil(ok2.url.fragment)
    }

    func testURLValidatorRejectsInsecureHTTPWithSafeUpgradeOnlyForPublicHosts() {
        let publicHTTP = WebURLValidator.validate("http://example.com/blog/post")
        guard case .failure(.insecureScheme(let suggested)) = publicHTTP else {
            return XCTFail("Expected insecureScheme with HTTPS suggestion, got \(publicHTTP)")
        }
        XCTAssertEqual(suggested, "https://example.com/blog/post")

        // Private / localhost http:// must NOT offer an HTTPS upgrade button (`SEC-4`)
        for unsafeHTTP in [
            "http://127.0.0.1/admin",
            "http://localhost/secret",
            "http://printer.local/status",
            "http://user:pass@example.com/post",
            "http://example.com:8080/post",
        ] {
            let result = WebURLValidator.validate(unsafeHTTP)
            if case .failure(.insecureScheme(let suggested)) = result {
                XCTAssertNil(suggested, "Unsafe URL \(unsafeHTTP) must not suggest HTTPS upgrade")
            }
        }
    }

    func testURLValidatorRejectsDisallowedSchemesCredentialsPortsAndIPLiterals() {
        let invalidCases: [String] = [
            "",
            "   ",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "data:text/html,<h1>hi</h1>",
            "dante://read?text=hi",
            "https://user:pass@example.com/post",
            "https://user@example.com/post",
            "https://example.com:8443/post",
            "https://localhost/post",
            "https://localhost./post",
            "https://printer.local./status",
            "https://corp.internal/wiki",
            "https://127.0.0.1/post",
            "https://127.1/post",
            "https://0x7f.0.0.1/post",
            "https://0177.0.0.1/post",
            "https://2130706433/post",
            "https://[::1]/post",
            "https://[2606:2800:220:1:248:1893:25c8:1946]/post",
            "https://example.com\\@evil.org/post",
            "https://ex%61mple.com/post",
            "https://example.com/post?a=1\r\nX-Injected: 1",
        ]
        for raw in invalidCases {
            if case .success(let ok) = WebURLValidator.validate(raw) {
                XCTFail("Expected invalid/blocked URL for \(raw), got \(ok.url)")
            }
        }
    }

    func testQuickDetectedArticleURLRejectsMultilineAndOversizedStrings() {
        XCTAssertEqual(
            WebURLValidator.quickDetectedArticleURLString(in: "https://example.com/blog/story"),
            "https://example.com/blog/story"
        )
        XCTAssertEqual(
            WebURLValidator.quickDetectedArticleURLString(in: "http://example.com/blog/story"),
            "http://example.com/blog/story"
        )
        XCTAssertNil(WebURLValidator.quickDetectedArticleURLString(in: "https://example.com/one\nSecond line of script"))
        XCTAssertNil(WebURLValidator.quickDetectedArticleURLString(in: "Check out https://example.com/one in my script"))
        XCTAssertNil(WebURLValidator.quickDetectedArticleURLString(in: "http://127.0.0.1/local"))
        let huge = "https://example.com/" + String(repeating: "a", count: 3_000)
        XCTAssertNil(WebURLValidator.quickDetectedArticleURLString(in: huge))
    }

    // MARK: - AC-3: SSRF & NAT64 IPv6 Allowlist

    func testPublicIPv4AndIPv6AllowlistIncludingNAT64() {
        // Public IPv4 allowed
        XCTAssertTrue(WebURLValidator.isPublicIPString("93.184.216.34"))
        XCTAssertTrue(WebURLValidator.isPublicIPString("1.1.1.1"))

        // Private / reserved / IMDS / CGNAT / 6to4 IPv4 blocked
        for blockedV4 in [
            "0.0.0.0",
            "10.0.0.1",
            "100.64.0.1",
            "127.0.0.1",
            "169.254.169.254",
            "172.16.0.1",
            "192.0.2.1",
            "192.88.99.1",
            "192.168.1.1",
            "198.18.0.1",
            "224.0.0.1",
            "240.0.0.1",
        ] {
            XCTAssertFalse(WebURLValidator.isPublicIPString(blockedV4), "IPv4 \(blockedV4) must be blocked")
        }

        // Global Unicast IPv6 & NAT64 embedded public IPv4 allowed (`SEC-1`, `FM-1`)
        XCTAssertTrue(WebURLValidator.isPublicIPString("2606:2800:220:1:248:1893:25c8:1946"))
        XCTAssertTrue(WebURLValidator.isPublicIPString("64:ff9b::93.184.216.34"))
        XCTAssertTrue(WebURLValidator.isPublicIPString("::ffff:93.184.216.34"))

        // Loopback, ULA, link-local, zone-scoped, documentation, 6to4, Teredo, private NAT64/IPv4-mapped blocked
        for blockedV6 in [
            "::",
            "::1",
            "fc00::1",
            "fd12:3456:789a::1",
            "fe80::1",
            "fe80::1%en0",
            "ff02::1",
            "2001:db8::1",
            "2001:0000:4136:e378::1",
            "2002:0a00:0001::1",
            "3fff::1",
            "::ffff:127.0.0.1",
            "::ffff:169.254.169.254",
            "64:ff9b::127.0.0.1",
            "64:ff9b::10.0.0.1",
            "64:ff9b::169.254.169.254",
        ] {
            XCTAssertFalse(WebURLValidator.isPublicIPString(blockedV6), "IPv6 \(blockedV6) must be blocked")
        }
    }

    // MARK: - AC-3: Offline URLSessionWebArticleFetcher Redirects, Errors, Caps & Cancellation

    func testFetcherFollowsValidRedirectsAndBlocksExcessiveCyclicDowngradeOrPrivateRedirects() async throws {
        // 1. Valid 2-hop redirect succeeds without carrying Authorization/Cookie
        MockArticleURLProtocol.install { req in
            switch req.url?.absoluteString {
            case "https://example.com/start":
                return MockURLReply(statusCode: 301, headers: ["Location": "/mid"])
            case "https://example.com/mid":
                return MockURLReply(statusCode: 302, headers: ["Location": "https://blog.example.com/final"])
            default:
                let html = "<html><head><title>Final Story</title></head><body><article><h1>Final Story</h1><p>This is a clean public article after two valid redirects with enough words to read comfortably aloud on camera.</p></article></body></html>"
                return MockURLReply(statusCode: 200, body: Data(html.utf8))
            }
        }
        let fetcher = makeTestFetcher()
        let fetched = try await fetcher.fetch(urlString: "https://example.com/start")
        XCTAssertEqual(fetched.finalURL.absoluteString, "https://blog.example.com/final")
        XCTAssertEqual(fetched.displayHost, "blog.example.com")
        for req in MockArticleURLProtocol.recordedRequests() {
            XCTAssertNil(req.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
        }

        // 2. 6th redirect exceeds maxRedirects (5)
        MockArticleURLProtocol.install { req in
            let hop = Int(req.url?.lastPathComponent ?? "0") ?? 0
            return MockURLReply(statusCode: 302, headers: ["Location": "https://example.com/hop/\(hop + 1)"])
        }
        do {
            _ = try await fetcher.fetch(urlString: "https://example.com/hop/0")
            XCTFail("Expected tooManyRedirects")
        } catch let err as URLImportError {
            XCTAssertEqual(err, .tooManyRedirects)
        }

        // 3. Redirect cycle detected immediately
        MockArticleURLProtocol.install { req in
            if req.url?.path == "/a" {
                return MockURLReply(statusCode: 302, headers: ["Location": "https://example.com/b"])
            }
            return MockURLReply(statusCode: 302, headers: ["Location": "https://example.com/a"])
        }
        do {
            _ = try await fetcher.fetch(urlString: "https://example.com/a")
            XCTFail("Expected tooManyRedirects on cycle")
        } catch let err as URLImportError {
            XCTAssertEqual(err, .tooManyRedirects)
        }

        // 4. HTTPS -> HTTP downgrade blocked
        MockArticleURLProtocol.install { _ in
            MockURLReply(statusCode: 302, headers: ["Location": "http://example.com/insecure"])
        }
        do {
            _ = try await fetcher.fetch(urlString: "https://example.com/start")
            XCTFail("Expected redirectBlocked on HTTPS->HTTP downgrade")
        } catch let err as URLImportError {
            if case .redirectBlocked = err { } else { XCTFail("Expected redirectBlocked, got \(err)") }
        }

        // 5. Redirect to private host blocked before network call
        MockArticleURLProtocol.install { _ in
            MockURLReply(statusCode: 302, headers: ["Location": "https://127.0.0.1/secret"])
        }
        do {
            _ = try await fetcher.fetch(urlString: "https://example.com/start")
            XCTFail("Expected redirectBlocked on private IP redirect")
        } catch let err as URLImportError {
            if case .redirectBlocked = err { } else { XCTFail("Expected redirectBlocked, got \(err)") }
        }

        // 6. DNS rebinding to private IP on hop 2 blocked
        let rebindingFetcher = makeTestFetcher(resolver: { host in
            host == "evil-rebind.example.com"
                ? [.ipv4(0xA9FE_A9FE)] // 169.254.169.254
                : [.ipv4(0x5DB8_D822)]
        })
        MockArticleURLProtocol.install { _ in
            MockURLReply(statusCode: 302, headers: ["Location": "https://evil-rebind.example.com/meta"])
        }
        do {
            _ = try await rebindingFetcher.fetch(urlString: "https://example.com/start")
            XCTFail("Expected privateOrBlockedHost on private DNS hop")
        } catch let err as URLImportError {
            XCTAssertEqual(err, .privateOrBlockedHost)
        }
    }

    func testFetcherClassifiesHTTPStatusCodesBotChallengesAndPaywalls() async {
        let fetcher = makeTestFetcher()
        let cases: [(Int, [String: String], String, URLImportError)] = [
            (401, [:], "", .paywalledOrLoginRequired),
            (402, [:], "", .paywalledOrLoginRequired),
            (403, ["cf-mitigated": "challenge"], "<html>Just a moment...</html>", .botChallenge),
            (403, [:], "<html>Subscribe to read this member-only article</html>", .paywalledOrLoginRequired),
            (403, [:], "<html>Forbidden</html>", .accessDenied),
            (404, [:], "", .notFound),
            (410, [:], "", .notFound),
            (429, [:], "", .rateLimited),
            (451, [:], "", .unavailableForLegalReasons),
            (503, ["Server": "cloudflare"], "<html>Checking your browser before accessing</html>", .botChallenge),
            (503, [:], "<html>Service temporarily down</html>", .serverError(statusCode: 503)),
            (204, [:], "", .noReadableContent),
        ]

        for (status, extraHeaders, body, expected) in cases {
            var headers = ["Content-Type": "text/html; charset=utf-8"]
            for (k, v) in extraHeaders { headers[k] = v }
            let responseHeaders = headers
            MockArticleURLProtocol.install { _ in
                MockURLReply(statusCode: status, headers: responseHeaders, body: Data(body.utf8))
            }
            do {
                _ = try await fetcher.fetch(urlString: "https://example.com/status-\(status)")
                XCTFail("Expected \(expected) for HTTP \(status)")
            } catch let actual as URLImportError {
                XCTAssertEqual(actual, expected, "Mismatch for HTTP \(status)")
            } catch {
                XCTFail("Unexpected non-URLImportError for HTTP \(status): \(error)")
            }
        }
    }

    func testFetcherRejectsDisallowedMIMEBinarySniffingAndOversizedStreams() async {
        let fetcher = makeTestFetcher()

        // 1. Disallowed MIME rejected pre-download
        MockArticleURLProtocol.install { _ in
            MockURLReply(statusCode: 200, headers: ["Content-Type": "application/pdf"], body: Data("%PDF-1.7".utf8))
        }
        do {
            _ = try await fetcher.fetch(urlString: "https://example.com/whitepaper.pdf")
            XCTFail("Expected unsupportedContentType for PDF")
        } catch let err as URLImportError {
            if case .unsupportedContentType(let mime) = err {
                XCTAssertEqual(mime, "application/pdf")
            } else {
                XCTFail("Unexpected error \(err)")
            }
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        // 2. Mislabelled PDF served as text/plain caught by binary magic sniffing
        MockArticleURLProtocol.install { _ in
            MockURLReply(statusCode: 200, headers: ["Content-Type": "text/plain"], body: Data("%PDF-1.7\nBinary body".utf8))
        }
        do {
            _ = try await fetcher.fetch(urlString: "https://example.com/disguised")
            XCTFail("Expected unsupportedContentType for binary PDF magic")
        } catch let err as URLImportError {
            if case .unsupportedContentType = err { } else { XCTFail("Unexpected error \(err)") }
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        // 3. Declared Content-Length > 4 MiB rejected immediately
        MockArticleURLProtocol.install { _ in
            MockURLReply(
                statusCode: 200,
                headers: ["Content-Type": "text/html", "Content-Length": "5242880"],
                body: Data("<html>hi</html>".utf8)
            )
        }
        do {
            _ = try await fetcher.fetch(urlString: "https://example.com/huge-header")
            XCTFail("Expected responseTooLarge")
        } catch let err as URLImportError {
            XCTAssertEqual(err, .responseTooLarge(maxBytes: URLSessionWebArticleFetcher.maxDownloadBytes))
        } catch {
            XCTFail("Unexpected error \(error)")
        }

        // 4. Chunked stream exceeding 4 MiB aborted mid-stream
        let oneMiB = Data(repeating: 0x61, count: 1024 * 1024)
        MockArticleURLProtocol.install { _ in
            MockURLReply(
                statusCode: 200,
                headers: ["Content-Type": "text/html; charset=utf-8"],
                chunks: [oneMiB, oneMiB, oneMiB, oneMiB, Data(repeating: 0x62, count: 1024)]
            )
        }
        do {
            _ = try await fetcher.fetch(urlString: "https://example.com/huge-stream")
            XCTFail("Expected responseTooLarge on chunked overflow")
        } catch let err as URLImportError {
            XCTAssertEqual(err, .responseTooLarge(maxBytes: URLSessionWebArticleFetcher.maxDownloadBytes))
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testFetcherDecodesUTF8BOMWindows1252AndMetaCharsetCorrectly() throws {
        let url = try XCTUnwrap(URL(string: "https://example.com/article"))

        // 1. UTF-8 BOM overrides conflicting HTTP latin-1 header per HTML5 spec (`FM-4`)
        let bomResp = try XCTUnwrap(HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/html; charset=iso-8859-1"]
        ))
        let bomData = Data([0xEF, 0xBB, 0xBF]) + Data("Café — Dante".utf8)
        XCTAssertEqual(URLSessionWebArticleFetcher.decodeWebText(data: bomData, response: bomResp), "Café — Dante")

        // 2. HTTP charset=iso-8859-1 maps to Windows-1252 per WHATWG (0x93/0x94 smart quotes, 0x97 em-dash)
        let cp1252Resp = try XCTUnwrap(HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/html; charset=iso-8859-1"]
        ))
        let cp1252Data = Data([0x93, 0x48, 0x69, 0x94, 0x20, 0x97, 0x20, 0x6F, 0x6B])
        XCTAssertEqual(URLSessionWebArticleFetcher.decodeWebText(data: cp1252Data, response: cp1252Resp), "\u{201C}Hi\u{201D} \u{2014} ok")

        // 3. <meta charset="windows-1252"> sniffed when HTTP header omits charset
        let noCharsetResp = try XCTUnwrap(HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/html"]
        ))
        let metaPrefix = Data("<html><head><meta charset=\"windows-1252\"></head><body>".utf8)
        let metaBody = Data([0x49, 0x74, 0x92, 0x73]) + Data(" live</body></html>".utf8)
        let decodedMeta = URLSessionWebArticleFetcher.decodeWebText(data: metaPrefix + metaBody, response: noCharsetResp)
        XCTAssertTrue(decodedMeta.contains("It\u{2019}s live"))

        // 4. UTF-7 is strictly rejected by charset sanitizer (`SEC-5`)
        XCTAssertNil(URLSessionWebArticleFetcher.sanitizeCharsetName("utf-7"))
        XCTAssertEqual(URLSessionWebArticleFetcher.sanitizedAcceptLanguage(from: ["en-US", "fr-CA"]), "en-US,en;q=0.9")
    }

    // MARK: - AC-1: HTML Readability Extractor Fixtures

    private func fetchedHTML(_ html: String, urlString: String = "https://example.com/posts/studio-guide") throws -> FetchedWebDocument {
        let url = try XCTUnwrap(URL(string: urlString))
        return FetchedWebDocument(
            finalURL: url,
            displayHost: url.host ?? "example.com",
            contentKind: .html,
            text: html
        )
    }

    func testSemanticBlogExtractionStripsBoilerplatePreservesBoldListsAndOmitsCodeFences() throws {
        let html = """
        <!doctype html>
        <html lang="en">
        <head>
          <title>How Creators Script Faster | Studio Weekly</title>
          <meta property="og:site_name" content="Studio Weekly">
        </head>
        <body>
          <header><nav><a href="/">Home</a><a href="/pricing">Pricing</a><a href="/login">Sign in</a></nav></header>
          <div class="cookie-banner">We use cookies to track everything. Accept all cookies now.</div>
          <main>
            <article>
              <h1>How Creators Script Faster</h1>
              <p>Recording clean takes starts with <strong>tight opening hooks</strong> and clear phrasing at AT&amp;T&#146;s studio&#151;not walls of dense text.</p>
              <h2>Structure Every Section</h2>
              <p>Split long essays into short spoken beats<sup>[1]</sup> so your eyes stay relaxed on the lens [sic] during a [5m] segment.</p>
              <ul>
                <li>Keep sentences under twenty words when possible.</li>
                <li>Use <code>Smart Follow</code> so scrolling adapts naturally.</li>
              </ul>
              <pre><code>func hiddenCodeBlock() { print("never spoken aloud") }</code></pre>
              <h2>Wrap With One Action</h2>
              <p>Close every video with a single clear takeaway and skip repetitive sign-offs that drain viewer retention.</p>
            </article>
            <aside class="sidebar"><h3>Related Posts</h3><a href="/a">Ten cameras</a><a href="/b">Five mics</a></aside>
          </main>
          <footer><p>Copyright 2026 Studio Weekly. Unsubscribe or manage privacy preferences.</p></footer>
        </body>
        </html>
        """

        let article = try HTMLReadabilityExtractor.extract(from: fetchedHTML(html))
        XCTAssertEqual(article.title, "How Creators Script Faster")
        XCTAssertEqual(article.headingCounts.h2, 2)

        let fullResult = try URLArticleScriptConverter.convert(
            article,
            options: URLScriptImportOptions(mode: .cleanFullText, splitOnHeadings: true, headingSplitLevel: .h1AndH2, preserveBoldEmphasis: true)
        )
        let combined = fullResult.pages.joined(separator: "\n\n")
        XCTAssertTrue(combined.contains("**tight opening hooks**"))
        XCTAssertTrue(combined.contains("AT&T\u{2019}s studio\u{2014}not"))
        XCTAssertTrue(combined.contains("Smart Follow"))
        XCTAssertFalse(combined.contains("Accept all cookies"))
        XCTAssertFalse(combined.contains("Related Posts"))
        XCTAssertFalse(combined.contains("Unsubscribe"))
        XCTAssertFalse(combined.contains("hiddenCodeBlock"))

        // Bracket & footnote sanitization: `[1]` stripped via `<sup>`, `[sic]` and `[5m]` converted to parens so PromptScript skips ZERO spoken words (`COR-1`)
        XCTAssertFalse(combined.contains("[1]"))
        XCTAssertFalse(combined.contains("[sic]"))
        XCTAssertFalse(combined.contains("[5m]"))
        XCTAssertTrue(combined.contains("(sic)"))
        XCTAssertTrue(combined.contains("(5m)"))
        let prompt = PromptScript(combined)
        XCTAssertTrue(
            prompt.annotationRanges.isEmpty && prompt.rawAnnotationUTF16Ranges.isEmpty,
            "Imported web prose must not hijack Dante bracket stage cues"
        )
    }

    func testNewsletterNestedTableExtractionStripsUnsubscribeFooter() throws {
        let html = """
        <html>
        <head><title>Creator Dispatch #42</title></head>
        <body>
          <table width="100%"><tr><td>
            <table width="600">
              <tr><td><img src="https://track.example.com/open.gif" width="1" height="1" /></td></tr>
              <tr><td>
                <h1>Creator Dispatch #42</h1>
                <h2>Why Audio Wins Retention</h2>
                <p>Viewers forgive soft lighting far sooner than muddy room echo. Placing a directional microphone ten inches away transforms voice clarity in seconds.</p>
                <p>Test your room noise floor before every shoot so you never waste a great performance on hum or fan buzz.</p>
                <h2>Lighting In Five Minutes</h2>
                <p>One soft key light angled forty-five degrees off-axis creates depth and crisp catchlights without cluttering a small desk setup.</p>
              </td></tr>
              <tr><td class="email-footer"><p>You received this email because you subscribed. Unsubscribe from this list or update your preferences.</p></td></tr>
            </table>
          </td></tr></table>
        </body>
        </html>
        """

        let article = try HTMLReadabilityExtractor.extract(from: fetchedHTML(html))
        XCTAssertEqual(article.title, "Creator Dispatch #42")
        let result = try URLArticleScriptConverter.convert(article, options: URLScriptImportOptions(mode: .cleanFullText, splitOnHeadings: true))
        let combined = result.pages.joined(separator: "\n")
        XCTAssertTrue(combined.contains("directional microphone"))
        XCTAssertTrue(combined.contains("soft key light"))
        XCTAssertFalse(combined.contains("Unsubscribe"))
    }

    func testBodyWithStatePrefixClassesAndMultiSectionPressReleaseAreNotOverPruned() throws {
        let html = """
        <html lang="en">
        <head><title>Dante Studio 2.0 Press Release</title></head>
        <body class="has-sidebar comments-open has-modal">
          <div id="content">
            <section>
              <h2>Executive Summary</h2>
              <p>Today we are introducing direct article importing so creators can move from research links to studio-ready scripts in under ten seconds.</p>
            </section>
            <section>
              <h2>Availability &amp; Pricing</h2>
              <p>The update ships free to all existing desktop creators and runs completely on-device without accounts, proxies, or tracking cookies.</p>
            </section>
          </div>
        </body>
        </html>
        """

        let article = try HTMLReadabilityExtractor.extract(from: fetchedHTML(html))
        let converted = try URLArticleScriptConverter.convert(article, options: URLScriptImportOptions(mode: .cleanFullText, splitOnHeadings: true))
        XCTAssertEqual(converted.pages.count, 2)
        XCTAssertEqual(converted.pageTitles, ["Executive Summary", "Availability & Pricing"])
    }

    func testRTLArabicAndCJKExtractionAndTalkingPoints() throws {
        let rtlHTML = """
        <html lang="ar" dir="rtl">
        <head><title>دليل صناعة المحتوى السريع</title></head>
        <body>
          <article>
            <h1>دليل صناعة المحتوى السريع</h1>
            <h2>بداية قوية للفيديو</h2>
            <p>ابدأ كل مقطع بجملة واضحة ومباشرة تجذب انتباه المشاهد خلال الثواني الثلاث الأولى وتشرح الفائدة الأساسية بوضوح تام.</p>
            <p>استخدم جملاً قصيرة وإيقاعاً طبيعياً عند القراءة أمام الكاميرا للحفاظ على التواصل البصري المستمر.</p>
          </article>
        </body>
        </html>
        """
        let rtlArticle = try HTMLReadabilityExtractor.extract(from: fetchedHTML(rtlHTML))
        XCTAssertEqual(rtlArticle.languageHint, "ar")
        let rtlResult = try URLArticleScriptConverter.convert(rtlArticle, options: URLScriptImportOptions(mode: .cleanFullText))
        XCTAssertEqual(PromptTextDirection.inferred(from: rtlResult.pages[0]), .rightToLeft)

        let cjkHTML = """
        <html lang="ja">
        <head><title>動画スクリプト作成ガイド</title></head>
        <body>
          <article>
            <h1>動画スクリプト作成ガイド</h1>
            <h2>導入の作り方</h2>
            <p>最初の五秒間で視聴者の関心を引く結論をはっきり伝えることが大切です。専門用語は言い換えて自然な話し言葉に整えましょう。</p>
            <p>一文を短く区切ることでカメラ目線を保ったまま滑らかに読み上げることができます。リハーサルで速度も確認しましょう。</p>
          </article>
        </body>
        </html>
        """
        let cjkArticle = try HTMLReadabilityExtractor.extract(from: fetchedHTML(cjkHTML))
        let cjkDeck = try URLArticleScriptConverter.convert(cjkArticle, options: URLScriptImportOptions(mode: .talkingPoints))
        let parsed = TalkingPointsParser.parse(pages: cjkDeck.pages)
        XCTAssertTrue(parsed.hasStructuredBullets)
        XCTAssertFalse(parsed.cards.isEmpty)
    }

    func testMarkdownAndPlainTextURLDocumentsAndSoftHyphenStripping() throws {
        let mdURL = try XCTUnwrap(URL(string: "https://raw.example.com/docs/launch.md"))
        let mdDoc = FetchedWebDocument(
            finalURL: mdURL,
            displayHost: "raw.example.com",
            contentKind: .markdown,
            text: "# Launch Plan\n\nWelcome **creators** to the release.\n\n## Next Steps\n\nShip the feature today."
        )
        let mdArticle = try HTMLReadabilityExtractor.extract(from: mdDoc)
        XCTAssertEqual(mdArticle.title, "Launch Plan")
        let mdResult = try URLArticleScriptConverter.convert(mdArticle, options: URLScriptImportOptions(mode: .cleanFullText, splitOnHeadings: true))
        XCTAssertEqual(mdResult.pages.count, 2)

        let txtURL = try XCTUnwrap(URL(string: "https://example.com/notes.txt"))
        let txtDoc = FetchedWebDocument(
            finalURL: txtURL,
            displayHost: "example.com",
            contentKind: .plainText,
            text: "First paragraph with soft\u{00AD}hyphen removed cleanly.\n\nSecond spoken paragraph."
        )
        let txtArticle = try HTMLReadabilityExtractor.extract(from: txtDoc)
        let txtResult = try URLArticleScriptConverter.convert(txtArticle, options: URLScriptImportOptions(mode: .cleanFullText))
        XCTAssertTrue(txtResult.pages[0].contains("softhyphen"))
        XCTAssertFalse(txtResult.pages[0].contains("\u{00AD}"))
    }

    // MARK: - AC-3: Paywall, SPA, Bot & Truncation Classification

    func testJSONLDGraphPaywallAndFreeArticleWithNewsletterModalAntiFalsePositive() throws {
        // 1. JSON-LD @graph isAccessibleForFree: false with thin stub -> paywalledOrLoginRequired
        let paywalledHTML = """
        <html>
        <head>
          <title>Subscriber Only Deep Dive</title>
          <script type="application/ld+json">
          {"@context":"https://schema.org","@graph":[{"@type":["NewsArticle","Report"],"headline":"Subscriber Only Deep Dive","isAccessibleForFree":false}]}
          </script>
        </head>
        <body><article><p>Read the first sentence of this member-only investigation.</p><div class="paywall-gate"><p>Subscribe to continue reading.</p></div></article></body>
        </html>
        """
        XCTAssertThrowsError(try HTMLReadabilityExtractor.extract(from: fetchedHTML(paywalledHTML))) { error in
            XCTAssertEqual(error as? URLImportError, .paywalledOrLoginRequired)
        }

        // 2. Substack-style >= 150-word free preview with paywall marker succeeds WITH `isLikelyTruncatedByPaywall = true` (`COR-5`)
        let longPreview = (1...35).map { "This preview sentence number \($0) delivers genuine readable journalism before the subscription break." }.joined(separator: " ")
        let substackPreviewHTML = """
        <html><head><title>Weekly Column</title></head>
        <body>
          <article><h1>Weekly Column</h1><p>\(longPreview)</p></article>
          <div class="paywall">This post is for paid subscribers. Upgrade to paid to keep reading.</div>
        </body></html>
        """
        let previewArticle = try HTMLReadabilityExtractor.extract(from: fetchedHTML(substackPreviewHTML))
        XCTAssertTrue(previewArticle.isLikelyTruncatedByPaywall)

        // 3. Free public article with a newsletter signup modal must NOT falsely trigger paywall
        let freeWithModal = """
        <html><head><title>Open Engineering Guide</title></head>
        <body>
          <article>
            <h1>Open Engineering Guide</h1>
            <p>\(longPreview)</p>
          </article>
          <div class="newsletter-modal"><form><input type="email" placeholder="you@example.com" /><button>Subscribe</button></form></div>
        </body></html>
        """
        let freeArticle = try HTMLReadabilityExtractor.extract(from: fetchedHTML(freeWithModal))
        XCTAssertFalse(freeArticle.isLikelyTruncatedByPaywall)

        // 4. JS-only SPA shell classified as javascriptRequired
        let spaHTML = """
        <html><head><title>Web App</title></head>
        <body><div id="__next"></div><noscript>Please enable JavaScript to view this app.</noscript><script src="/bundle.js"></script></body></html>
        """
        XCTAssertThrowsError(try HTMLReadabilityExtractor.extract(from: fetchedHTML(spaHTML))) { error in
            XCTAssertEqual(error as? URLImportError, .javascriptRequired)
        }
    }

    // MARK: - AC-2: Clean Full Text vs Talking Points & TalkingPointsParser Round-Trip

    func testTalkingPointsRoundTripWithTalkingPointsParserAndSplitModes() throws {
        let html = """
        <html><head><title>Camera Setup Blueprint</title></head>
        <body>
          <article>
            <h1>Camera Setup Blueprint</h1>
            <h2>Lens &amp; Framing</h2>
            <p>Position the camera lens right at eye level so viewers feel natural direct connection throughout your talk. Keep about ten percent headroom above your hairline for clean composition.</p>
            <ul>
              <li>Lock white balance manually at 5600K so skin tones never drift [important].</li>
              <li>Use a 35mm or 50mm lens to avoid wide-angle distortion.</li>
            </ul>
            <h2>Lighting &amp; Audio</h2>
            <p>Place a soft key light slightly above eye line to shape your face without harsh shadows. Record into a quiet room with a close dynamic microphone for warm vocal presence.</p>
            <p>Always run a ten-second test clip before filming the full script so you catch clipped audio immediately.</p>
          </article>
        </body></html>
        """
        let article = try HTMLReadabilityExtractor.extract(from: fetchedHTML(html))

        // Split ON -> 2 pages, each starting with `# <Section Title>` so TalkingPointsParser preserves sectionTitle
        let splitDeck = try URLArticleScriptConverter.convert(
            article,
            options: URLScriptImportOptions(mode: .talkingPoints, splitOnHeadings: true, headingSplitLevel: .h1AndH2)
        )
        XCTAssertEqual(splitDeck.pages.count, 2)
        XCTAssertEqual(splitDeck.pageTitles, ["Lens & Framing", "Lighting & Audio"])

        let parsedSplit = TalkingPointsParser.parse(pages: splitDeck.pages)
        XCTAssertTrue(parsedSplit.hasStructuredBullets)
        XCTAssertGreaterThanOrEqual(parsedSplit.cards.count, 2)
        XCTAssertLessThanOrEqual(parsedSplit.cards.count, URLArticleScriptConverter.maxTalkingPointCards)
        XCTAssertTrue(parsedSplit.cards.allSatisfy { !$0.spokenText.isEmpty })
        XCTAssertTrue(parsedSplit.cards.allSatisfy { $0.sectionTitle != nil })
        XCTAssertTrue(
            parsedSplit.cards.allSatisfy { $0.explicitDurationSeconds == nil && $0.stageCues.isEmpty },
            "Brackets from article text must not hijack Talking Points timers or stage cues"
        )

        // Split OFF -> single page
        let singleDeck = try URLArticleScriptConverter.convert(
            article,
            options: URLScriptImportOptions(mode: .talkingPoints, splitOnHeadings: false)
        )
        XCTAssertEqual(singleDeck.pages.count, 1)
        XCTAssertTrue(TalkingPointsParser.parse(pages: singleDeck.pages).hasStructuredBullets)
    }

    func testConsecutiveEmptyHeadingsDoNotProducePhantomPagesAndH3OnlySplitsCleanly() throws {
        let html = """
        <html><head><title>H3 Guide</title></head>
        <body><article>
          <h1>H3 Guide</h1>
          <h3>Step One</h3>
          <h3>Step One Subtitle</h3>
          <p>First body paragraph with clear spoken delivery for teleprompter reading.</p>
          <h3>Step Two</h3>
          <p>Second body paragraph with crisp actionable advice for creators.</p>
        </article></body></html>
        """
        let article = try HTMLReadabilityExtractor.extract(from: fetchedHTML(html))
        XCTAssertEqual(article.headingCounts.h1AndH2, 0)
        XCTAssertEqual(article.headingCounts.h3, 3)

        let res = try URLArticleScriptConverter.convert(
            article,
            options: URLScriptImportOptions(mode: .cleanFullText, splitOnHeadings: true, headingSplitLevel: .h1ThroughH3)
        )
        XCTAssertEqual(res.pages.count, 2, "Consecutive empty headings must not create an empty phantom page")
        XCTAssertTrue(res.pages.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
    }

    // MARK: - Adversarial HTML, Sanitizer, Size Caps & O(n) Stress

    func testAdversarialHTMLDeepNestingSVGSkipBiDiAndSyncSizeGuardrails() throws {
        // 1. 20k nested <div>s + unclosed <script> + BiDi override + combining mark flood
        let deepOpen = String(repeating: "<div>", count: 5_000)
        let deepClose = String(repeating: "</div>", count: 5_000)
        let combiningFlood = "A" + String(repeating: "\u{0301}", count: 1_000)
        let svgStorm = String(repeating: "<svg><path d=\"M0 0\"/></svg>", count: 2_000)
        let deepJSON = String(repeating: "[", count: 100) + String(repeating: "]", count: 100)

        let hostileHTML = """
        <html><head>
          <title>Hostile \u{202E}Title</title>
          <script type="application/ld+json">\(deepJSON)</script>
        </head><body>
          \(svgStorm)
          \(deepOpen)
          <article>
            <h1>Safe \u{202E}Article</h1>
            <p>Clean spoken text with \(combiningFlood) and plenty of normal words to pass extraction safely without hanging.</p>
          </article>
          \(deepClose)
          <script>var unclosed = "never closes
        </body></html>
        """

        let article = try HTMLReadabilityExtractor.extract(from: fetchedHTML(hostileHTML))
        XCTAssertFalse(article.title.unicodeScalars.contains { $0.value == 0x202E })
        let converted = try URLArticleScriptConverter.convert(article, options: URLScriptImportOptions(mode: .cleanFullText))
        XCTAssertFalse(converted.pages[0].unicodeScalars.contains { $0.value == 0x202E })
        XCTAssertLessThan(converted.pages[0].unicodeScalars.count, 500)

        // 2. >200 headings & >512-byte title clamped to 200 pages / 240B title / 400 KB sync cap (`COR-7`, `API-2`)
        var bigSections = ""
        let longPara = String(repeating: "Creators deliver clear scripts every week. ", count: 60)
        for idx in 1...215 {
            bigSections += "<h2>Section \(idx) \(String(repeating: "LongHeading", count: 20))</h2><p>\(longPara)</p>"
        }
        let oversizedTitle = String(repeating: "HeadlineWord ", count: 40)
        let hugeArticle = try HTMLReadabilityExtractor.extract(
            from: fetchedHTML("<html><head><title>\(oversizedTitle)</title></head><body><article>\(bigSections)</article></body></html>")
        )
        let capped = try URLArticleScriptConverter.convert(
            hugeArticle,
            options: URLScriptImportOptions(mode: .cleanFullText, splitOnHeadings: true)
        )
        XCTAssertLessThanOrEqual(capped.pages.count, URLArticleScriptConverter.maxPages)
        XCTAssertLessThanOrEqual(capped.title.utf8.count, URLArticleScriptConverter.maxTitleUTF8Bytes)
        XCTAssertTrue(capped.pageTitles.allSatisfy { $0.utf8.count <= URLArticleScriptConverter.maxPageTitleUTF8Bytes })
        let combinedBytes = capped.title.utf8.count
            + capped.pages.reduce(0) { $0 + $1.utf8.count }
            + capped.pageTitles.reduce(0) { $0 + $1.utf8.count }
        XCTAssertLessThanOrEqual(combinedBytes, URLArticleScriptConverter.maxCombinedUTF8Bytes)
        XCTAssertTrue(capped.wasTruncatedForSizeLimit)
    }

    // MARK: - AC-2: URLScriptImportViewModel Caching, Generation & Double-Commit Guard

    @MainActor
    func testViewModelCachesPreviewAcrossModeTogglesAndPreventsDoubleCommit() async throws {
        let sampleHTML = """
        <html><head><title>Creator Studio Workflow</title></head>
        <body><article>
          <h1>Creator Studio Workflow</h1>
          <h2>Prep Your Script</h2>
          <p>Break long articles into clean beats before stepping in front of the camera so your pacing stays relaxed and conversational.</p>
          <h2>Record With Smart Follow</h2>
          <p>Let Dante listen to your voice locally so the teleprompter matches every pause and emphasis automatically.</p>
        </article></body></html>
        """
        let sampleURL = try XCTUnwrap(URL(string: "https://example.com/workflow"))
        let stub = StubArticleFetcher { _ in
            FetchedWebDocument(
                finalURL: sampleURL,
                displayHost: "example.com",
                contentKind: .html,
                text: sampleHTML
            )
        }

        let vm = URLScriptImportViewModel(
            initialURLString: "https://example.com/workflow",
            fetcher: stub
        )
        vm.fetch()

        // Wait until preview phase settles
        for _ in 0..<100 {
            if vm.previewResult != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(stub.callCount, 1)
        XCTAssertEqual(vm.previewResult?.mode, .cleanFullText)
        XCTAssertEqual(vm.previewResult?.pages.count, 2)

        // Switching mode & split toggles MUST recompute locally with ZERO extra network fetches (`PERF-1`)
        vm.mode = .talkingPoints
        XCTAssertEqual(stub.callCount, 1)
        XCTAssertEqual(vm.previewResult?.mode, .talkingPoints)
        XCTAssertTrue(TalkingPointsParser.parse(pages: vm.previewResult?.pages ?? []).hasStructuredBullets)

        vm.splitHeadings = false
        XCTAssertEqual(stub.callCount, 1)
        XCTAssertEqual(vm.previewResult?.pages.count, 1)

        // Switching back to Clean Full Text resets opt-in switchToTalkingPointsMode (`FM-5`)
        vm.switchToTalkingPointsMode = true
        vm.mode = .cleanFullText
        XCTAssertFalse(vm.switchToTalkingPointsMode)

        // Title edit applies on commit; double-commit guard prevents duplicate scripts (`FM-5`)
        vm.editableTitle = "Custom Creator Title"
        let firstCommit = vm.beginCommit()
        XCTAssertEqual(firstCommit?.title, "Custom Creator Title")
        XCTAssertNil(vm.beginCommit(), "Second commit while locked must return nil")

        // Rollback allows retry (e.g. user cancelled .dante discard alert)
        vm.rollbackCommitGuard()
        XCTAssertNotNil(vm.beginCommit())
    }

    // MARK: - Hardening & Security Regression Tests (Post-Review)

    func testPrettyPrintedHTMLPreservesWordSpacingAndMarkdownBoldHandling() throws {
        // 1. Pretty-printed HTML with embedded newlines/tabs must map whitespace to spaces (zero word fusion)
        let multilineHTML = """
        <html lang="en">
        <head><title>Pretty\n\tPrinted\r\nTitle</title></head>
        <body>
          <article>
            <h1>Pretty\n\tPrinted\r\nTitle</h1>
            <p>
              Hello
              world\tfrom
              clean
              multiline
              HTML
              paragraphs
              for
              teleprompter
              creators.
            </p>
          </article>
        </body>
        </html>
        """
        let htmlArticle = try HTMLReadabilityExtractor.extract(from: fetchedHTML(multilineHTML))
        XCTAssertEqual(htmlArticle.title, "Pretty Printed Title")
        let htmlConverted = try URLArticleScriptConverter.convert(
            htmlArticle,
            options: URLScriptImportOptions(mode: .cleanFullText)
        )
        XCTAssertTrue(htmlConverted.pages[0].contains("Hello world from clean multiline HTML"))
        XCTAssertFalse(htmlConverted.pages[0].contains("Helloworld"))

        // 2. Markdown bold preserved when preserveBoldEmphasis is true, stripped when false or Talking Points,
        //    and inline code mentioning `<script>` stays intact.
        let mdURL = try XCTUnwrap(URL(string: "https://example.com/guides/bold.md"))
        let mdDoc = FetchedWebDocument(
            finalURL: mdURL,
            displayHost: "example.com",
            contentKind: .markdown,
            text: """
            # Bold Guide

            Always emphasize **clear pacing** when explaining `<script>` tags to creators who record live takes.

            ## Key Habit

            Read **short sentences** out loud before filming so every transition sounds natural on camera.
            """
        )
        let mdArticle = try HTMLReadabilityExtractor.extract(from: mdDoc)

        let withBold = try URLArticleScriptConverter.convert(
            mdArticle,
            options: URLScriptImportOptions(mode: .cleanFullText, preserveBoldEmphasis: true)
        )
        let withBoldText = withBold.pages.joined(separator: "\n")
        XCTAssertTrue(withBoldText.contains("**clear pacing**"))
        XCTAssertTrue(withBoldText.contains("<script>"))

        let withoutBold = try URLArticleScriptConverter.convert(
            mdArticle,
            options: URLScriptImportOptions(mode: .cleanFullText, preserveBoldEmphasis: false)
        )
        let withoutBoldText = withoutBold.pages.joined(separator: "\n")
        XCTAssertFalse(withoutBoldText.contains("**"))
        XCTAssertTrue(withoutBoldText.contains("clear pacing"))

        let talkingPoints = try URLArticleScriptConverter.convert(
            mdArticle,
            options: URLScriptImportOptions(mode: .talkingPoints, preserveBoldEmphasis: true)
        )
        XCTAssertFalse(talkingPoints.pages.joined(separator: "\n").contains("**"))
    }

    func testFailClosedRemoteAddressMetricsAndStaticProxyDNSValidation() async {
        // 1. Fail-closed remoteAddress check (`allowEmptyRemoteAddressMetricsForTesting: false`):
        //    MockArticleURLProtocol produces no URLSessionTaskTransactionMetrics remoteAddress,
        //    so ALL HTTP outcomes (200, 302, 403, 404, 503) must fail closed with `.privateOrBlockedHost`.
        let strictFetcher = makeTestFetcher(allowEmptyRemoteAddressMetricsForTesting: false)
        let strictCases: [MockURLReply] = [
            MockURLReply(statusCode: 200, body: Data("<html><body><article><p>Public article text with enough words for testing.</p></article></body></html>".utf8)),
            MockURLReply(statusCode: 302, headers: ["Location": "https://example.com/next"]),
            MockURLReply(statusCode: 403, headers: ["cf-mitigated": "challenge"], body: Data("Just a moment".utf8)),
            MockURLReply(statusCode: 404, body: Data("Not found".utf8)),
            MockURLReply(statusCode: 503, body: Data("Service unavailable".utf8)),
        ]
        for (index, reply) in strictCases.enumerated() {
            MockArticleURLProtocol.install { _ in reply }
            do {
                _ = try await strictFetcher.fetch(urlString: "https://example.com/strict-\(index)")
                XCTFail("Expected fail-closed .privateOrBlockedHost for case \(index)")
            } catch let err as URLImportError {
                XCTAssertEqual(err, .privateOrBlockedHost, "Case \(index) must fail closed when remoteAddress metrics are absent")
            } catch {
                XCTFail("Unexpected error for case \(index): \(error)")
            }
        }

        // Pre-connect offline URLError with no HTTP response still reports `.offlineOrDNSFailure` cleanly.
        MockArticleURLProtocol.install { _ in MockURLReply(error: URLError(.notConnectedToInternet)) }
        do {
            _ = try await strictFetcher.fetch(urlString: "https://example.com/strict-offline")
            XCTFail("Expected .offlineOrDNSFailure")
        } catch let err as URLImportError {
            XCTAssertEqual(err, .offlineOrDNSFailure)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // 2. Behind an explicit static proxy: locally resolving a private IP MUST STILL be blocked,
        //    while local split-DNS `.offlineOrDNSFailure` is tolerated so the proxy can resolve remotely.
        let proxyPrivateFetcher = makeTestFetcher(
            resolvedIPs: [.ipv4(0x0A00_0001)], // 10.0.0.1
            proxyDetector: { _ in true }
        )
        MockArticleURLProtocol.install { _ in
            MockURLReply(statusCode: 200, body: Data("<html><body><article><p>Secret intranet page</p></article></body></html>".utf8))
        }
        do {
            _ = try await proxyPrivateFetcher.fetch(urlString: "https://intranet.example.com/secret")
            XCTFail("Expected privateOrBlockedHost even with static system proxy")
        } catch let err as URLImportError {
            XCTAssertEqual(err, .privateOrBlockedHost)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let proxySplitDNSFetcher = makeTestFetcher(
            resolver: { _ in throw URLImportError.offlineOrDNSFailure },
            proxyDetector: { _ in true }
        )
        MockArticleURLProtocol.install { _ in
            MockURLReply(statusCode: 200, body: Data("<html><head><title>Proxy Story</title></head><body><article><h1>Proxy Story</h1><p>This split-DNS public article resolves through an explicit corporate proxy cleanly.</p></article></body></html>".utf8))
        }
        do {
            let doc = try await proxySplitDNSFetcher.fetch(urlString: "https://external.example.com/story")
            XCTAssertEqual(doc.displayHost, "external.example.com")
        } catch {
            XCTFail("Split-DNS behind explicit static proxy should succeed: \(error)")
        }
    }

    func testCharsetUTF7AliasesRejectedAndMetaSniffDisabledForNonHTML() throws {
        for alias in ["utf-7", "UTF-7", "unicode-1-1-utf-7", "utf-7-imap", "csunicode11utf7", "utf7"] {
            XCTAssertNil(
                URLSessionWebArticleFetcher.sanitizeCharsetName(alias),
                "UTF-7 alias '\(alias)' must be rejected"
            )
        }

        // Markdown / plain text containing `<meta charset="windows-1252">` must NOT trigger HTML meta sniffing
        let url = try XCTUnwrap(URL(string: "https://example.com/guide.md"))
        let mdResp = try XCTUnwrap(HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/markdown"]
        ))
        let mdUTF8 = "# HTML Meta Tip\n\nExample: `<meta charset=\"windows-1252\">` — Café\n"
        let decoded = URLSessionWebArticleFetcher.decodeWebText(
            data: Data(mdUTF8.utf8),
            response: mdResp,
            isHTML: false
        )
        XCTAssertEqual(decoded, mdUTF8)
    }

    func testURLErrorMappingAndNoSensitiveQueryReflection() async {
        let fetcher = makeTestFetcher()
        let secretQuery = "secret_session_token_9911"
        let errorCases: [(URLError.Code, URLImportError)] = [
            (.notConnectedToInternet, .offlineOrDNSFailure),
            (.cannotFindHost, .offlineOrDNSFailure),
            (.timedOut, .timedOut),
            (.serverCertificateUntrusted, .tlsError),
        ]

        for (code, expected) in errorCases {
            MockArticleURLProtocol.install { _ in
                MockURLReply(error: URLError(code))
            }
            do {
                _ = try await fetcher.fetch(urlString: "https://example.com/article?token=\(secretQuery)")
                XCTFail("Expected \(expected) for URLError.\(code)")
            } catch let err as URLImportError {
                XCTAssertEqual(err, expected)
                XCTAssertFalse((err.errorDescription ?? "").contains(secretQuery))
            } catch {
                XCTFail("Unexpected error: \(error)")
            }
        }

        // Fallback URLError must never reflect request URL / query tokens in networkFailure detail
        MockArticleURLProtocol.install { req in
            MockURLReply(error: URLError(.unknown, userInfo: [
                NSLocalizedDescriptionKey: "Failed loading \(req.url?.absoluteString ?? "")"
            ]))
        }
        do {
            _ = try await fetcher.fetch(urlString: "https://example.com/article?token=\(secretQuery)")
            XCTFail("Expected networkFailure")
        } catch let err as URLImportError {
            if case .networkFailure(let detail) = err {
                XCTAssertFalse(detail.contains(secretQuery), "Error message must never echo URL/query tokens")
            } else {
                XCTFail("Expected networkFailure, got \(err)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testMalformedAndDisallowedRedirectStatusesRejected() async {
        let fetcher = makeTestFetcher()
        let cases: [(Int, [String: String])] = [
            (300, ["Location": "https://example.com/alt"]),
            (305, ["Location": "https://proxy.example.com/alt"]),
            (302, [:]),
            (302, ["Location": "   "]),
            (302, ["Location": "https://example.com/bad\r\nX-Test: 1"]),
        ]
        for (index, item) in cases.enumerated() {
            MockArticleURLProtocol.install { _ in
                MockURLReply(statusCode: item.0, headers: item.1)
            }
            do {
                _ = try await fetcher.fetch(urlString: "https://example.com/redir-\(index)")
                XCTFail("Expected redirect rejection for case \(index) (HTTP \(item.0))")
            } catch let err as URLImportError {
                if case .redirectBlocked = err {
                    // Expected
                } else {
                    XCTFail("Expected .redirectBlocked for case \(index), got \(err)")
                }
            } catch {
                XCTFail("Unexpected error for case \(index): \(error)")
            }
        }
    }

    func testNewsletterMultiRowTableAndHeaderPasswordInputAntiFalsePositive() throws {
        let html = """
        <html lang="en">
        <head><title>Sunday Creator Notes</title></head>
        <body>
          <header>
            <nav>
              <form action="/login"><input type="password" name="pw" /><button>Sign in</button></form>
            </nav>
          </header>
          <table width="100%">
            <tr><td><h2>Opening Beat</h2></td></tr>
            <tr><td><span>Every great video starts with one concrete visual promise that hooks viewers immediately.</span></td></tr>
            <tr><td><h2>Middle Structure</h2><p>Deliver three concise stories with real examples instead of abstract advice so retention stays high.</p></td></tr>
            <tr><td><figure><figcaption>Figure 1: Keep your camera lens at natural eye level for relaxed delivery.</figcaption></figure></td></tr>
          </table>
        </body>
        </html>
        """
        let article = try HTMLReadabilityExtractor.extract(from: fetchedHTML(html))
        let result = try URLArticleScriptConverter.convert(
            article,
            options: URLScriptImportOptions(mode: .cleanFullText, splitOnHeadings: true)
        )
        let combined = result.pages.joined(separator: "\n")
        XCTAssertEqual(result.pageTitles, ["Opening Beat", "Middle Structure"])
        XCTAssertTrue(combined.contains("concrete visual promise"))
        XCTAssertTrue(combined.contains("three concise stories"))
        XCTAssertTrue(combined.contains("natural eye level"))
        XCTAssertFalse(article.isLikelyTruncatedByPaywall)

        let unsplit = try URLArticleScriptConverter.convert(
            article,
            options: URLScriptImportOptions(mode: .cleanFullText, splitOnHeadings: false)
        )
        XCTAssertEqual(unsplit.pages.count, 1)
        XCTAssertTrue(unsplit.pages[0].contains("Opening Beat"))
        XCTAssertTrue(unsplit.pages[0].contains("concrete visual promise"))
        XCTAssertTrue(unsplit.pages[0].contains("three concise stories"))
    }

    @MainActor
    func testLinearTimeAdversarialStressTalkingPointsCapAndViewModelCancelCleanup() async throws {
        // 1. O(n) stress on ScriptImporter.parseMarkdown (`unwrapMarkdownLinks` + `restoreEscapedTokens`)
        let linkStress = String(repeating: "[label](unclosed ", count: 5_000) + "Final clean spoken line."
        let bracketStress = String(repeating: "[", count: 20_000) + "]x]( Final clean bracket line."
        let escapeStress = String(repeating: "\\*", count: 5_000) + " Clean spoken text."
        let puaEscapeStress = String(repeating: "\u{E000}", count: 20_000) + "\\* Clean PUA escape line."
        XCTAssertFalse(try ScriptImporter.parseMarkdown(linkStress).pages.isEmpty)
        XCTAssertFalse(try ScriptImporter.parseMarkdown(bracketStress).pages.isEmpty)
        XCTAssertFalse(try ScriptImporter.parseMarkdown(escapeStress).pages.isEmpty)
        XCTAssertFalse(try ScriptImporter.parseMarkdown(puaEscapeStress).pages.isEmpty)

        // 1b. O(n) stress on `HTMLReadabilityExtractor.stripRawHTMLScriptAndStyle` (`<script>` & `<script ` floods)
        let unclosedScriptFlood = "# Script Flood\n\n" + String(repeating: "<script>", count: 20_000) + "\n\nClean spoken body text with enough words to extract cleanly."
        let unclosedScriptDoc = FetchedWebDocument(
            finalURL: try XCTUnwrap(URL(string: "https://example.com/script-flood.md")),
            displayHost: "example.com",
            contentKind: .markdown,
            text: unclosedScriptFlood
        )
        let scriptFloodArticle = try HTMLReadabilityExtractor.extract(from: unclosedScriptDoc)
        XCTAssertEqual(scriptFloodArticle.title, "Script Flood")

        let unterminatedOpenerFlood = "# Opener Flood\n\n" + String(repeating: "<script ", count: 20_000) + "\n\nClean spoken body text with enough words to extract cleanly."
        let unterminatedOpenerDoc = FetchedWebDocument(
            finalURL: try XCTUnwrap(URL(string: "https://example.com/opener-flood.md")),
            displayHost: "example.com",
            contentKind: .markdown,
            text: unterminatedOpenerFlood
        )
        let openerFloodArticle = try HTMLReadabilityExtractor.extract(from: unterminatedOpenerDoc)
        XCTAssertEqual(openerFloodArticle.title, "Opener Flood")

        // 2. O(n) stress on `stripLeadingMarkdownBlockPrefix` (`"> "` x 20k) + nested blockquotes + 24-card Talking Points cap + Jaccard dedup
        let quotePrefix = String(repeating: "> ", count: 20_000) + "Spoken insight survives deep quote stripping cleanly."
        let mdDoc = FetchedWebDocument(
            finalURL: try XCTUnwrap(URL(string: "https://example.com/quote-stress.md")),
            displayHost: "example.com",
            contentKind: .markdown,
            text: "# Quote Stress\n\n\(quotePrefix)\n"
        )
        let quoteArticle = try HTMLReadabilityExtractor.extract(from: mdDoc)
        let quoteDeck = try URLArticleScriptConverter.convert(quoteArticle, options: URLScriptImportOptions(mode: .talkingPoints))
        XCTAssertTrue(quoteDeck.pages.joined(separator: "\n").contains("Spoken insight survives"))

        var manySectionsHTML = "<html><head><title>Thirty Tips</title></head><body><article><h1>Thirty Tips</h1>"
        for i in 1...30 {
            manySectionsHTML += "<h2>Tip Number \(i)</h2><p>Actionable studio technique number \(i) improves pacing and vocal clarity on camera. Duplicate studio technique number \(i) improves pacing and vocal clarity on camera.</p>"
        }
        manySectionsHTML += "</article></body></html>"
        let manyArticle = try HTMLReadabilityExtractor.extract(from: fetchedHTML(manySectionsHTML))
        let cappedDeck = try URLArticleScriptConverter.convert(manyArticle, options: URLScriptImportOptions(mode: .talkingPoints))
        let parsedCapped = TalkingPointsParser.parse(pages: cappedDeck.pages)
        XCTAssertLessThanOrEqual(parsedCapped.cards.count, URLArticleScriptConverter.maxTalkingPointCards)

        // 3. Single H3 auto-selects .h1ThroughH3 split level
        let singleH3HTML = """
        <html><head><title>Short Notes</title></head><body><article>
          <h1>Short Notes</h1>
          <p>Intro beat for our video script.</p>
          <h3>Only Subheading</h3>
          <p>Detailed follow-up beat with clear phrasing for camera delivery.</p>
        </article></body></html>
        """
        let singleH3URL = try XCTUnwrap(URL(string: "https://example.com/single-h3"))
        let singleH3Stub = StubArticleFetcher { _ in
            FetchedWebDocument(finalURL: singleH3URL, displayHost: "example.com", contentKind: .html, text: singleH3HTML)
        }
        let h3VM = URLScriptImportViewModel(initialURLString: "https://example.com/single-h3", fetcher: singleH3Stub)
        h3VM.fetch()
        for _ in 0..<100 where h3VM.previewResult == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(h3VM.headingSplitLevel, .h1ThroughH3)

        // 4. Mid-flight cancelFetch() resets to .idle and clearSensitiveStateOnDismiss() wipes all transient state
        let slowStub = StubArticleFetcher { _ in
            try await Task.sleep(nanoseconds: 5_000_000_000)
            throw CancellationError()
        }
        let cancelVM = URLScriptImportViewModel(initialURLString: "https://example.com/private-draft?token=abc123", fetcher: slowStub)
        cancelVM.fetch()
        XCTAssertTrue(cancelVM.isFetching)
        cancelVM.cancelFetch()
        XCTAssertFalse(cancelVM.isFetching)
        XCTAssertEqual(cancelVM.phase, .idle)

        cancelVM.urlInput = "http://example.com/private-draft?token=abc123"
        cancelVM.fetch()
        XCTAssertNotNil(cancelVM.currentError?.suggestedHTTPSURL)
        cancelVM.clearSensitiveStateOnDismiss()
        XCTAssertEqual(cancelVM.urlInput, "")
        XCTAssertEqual(cancelVM.editableTitle, "")
        XCTAssertNil(cancelVM.previewResult)
        XCTAssertNil(cancelVM.currentError)
        XCTAssertEqual(cancelVM.phase, .idle)
    }
}
