//
//  HTMLReadabilityExtractor.swift
//  Dante for Creators
//
//  Zero-dependency, linear-time UTF-8 HTML5 tokenizer, flat-arena DOM builder,
//  JSON-LD metadata/paywall/bot/SPA classifier, newsletter-capable readability
//  scorer, and clean block extractor (Issue #40).
//

import Foundation

// MARK: - Extracted Article Models

nonisolated struct ArticleHeadingCounts: Equatable, Sendable {
    let h1: Int
    let h2: Int
    let h3: Int
    let h4Plus: Int

    var h1AndH2: Int { h1 + h2 }
    var h1ThroughH3: Int { h1 + h2 + h3 }
    var total: Int { h1 + h2 + h3 + h4Plus }
    var hasSplitCapableHeadings: Bool { h1ThroughH3 > 0 }
    var hasBothH2AndH3: Bool { h1AndH2 > 0 && h3 > 0 }
}

nonisolated enum ArticleContentBlock: Equatable, Sendable {
    case heading(level: Int, title: String)
    case paragraph([StyledTextSegment])
    case bulletList([String])
    case quote(String)
}

nonisolated struct ExtractedArticle: Equatable, Sendable {
    let title: String
    let sourceHost: String
    let siteName: String?
    let languageHint: String?
    let blocks: [ArticleContentBlock]
    let headingCounts: ArticleHeadingCounts
    let isLikelyTruncatedByPaywall: Bool
    let detectedWordCount: Int
}

// MARK: - Readability Extractor

nonisolated enum HTMLReadabilityExtractor {
    static let maxInputBytes = 4 * 1024 * 1024
    static let maxDOMNodes = 60_000
    static let maxDOMDepth = 128
    static let maxAttributesPerTag = 64
    static let maxAttributeBytes = 2_048
    static let maxJSONLDBlocks = 8
    static let maxSingleJSONLDBytes = 128 * 1024
    static let maxTotalJSONLDBytes = 256 * 1024
    static let maxJSONLDNestingDepth = 32
    static let maxEntityLookaheadBytes = 32

    static func extract(from fetched: FetchedWebDocument) throws -> ExtractedArticle {
        switch fetched.contentKind {
        case .html:
            return try extractHTML(fetched.text, sourceURL: fetched.finalURL, displayHost: fetched.displayHost)
        case .markdown:
            return try extractMarkdown(fetched.text, sourceURL: fetched.finalURL, displayHost: fetched.displayHost)
        case .plainText:
            return try extractPlainText(fetched.text, sourceURL: fetched.finalURL, displayHost: fetched.displayHost)
        }
    }

    // MARK: - Markdown & Plain Text HTTPS URL Extraction

    static func extractMarkdown(
        _ rawText: String,
        sourceURL: URL,
        displayHost: String
    ) throws -> ExtractedArticle {
        guard rawText.utf8.count <= maxInputBytes else {
            throw URLImportError.responseTooLarge(maxBytes: maxInputBytes)
        }
        // Strip raw <script> and <style> blocks from untrusted web Markdown before delegating (`SEC-3`).
        let safeMarkdown = stripRawHTMLScriptAndStyle(WebTextSanitizer.sanitize(rawText))
        let fallbackTitle = fallbackTitleFromURL(sourceURL, displayHost: displayHost)
        let extracted = ScriptImporter.extractMarkdownBlocks(
            safeMarkdown,
            fallbackTitle: fallbackTitle,
            preserveBoldEmphasis: true
        )

        var blocks: [ArticleContentBlock] = []
        var h1 = 0, h2 = 0, h3 = 0, h4Plus = 0
        var wordCount = 0

        let firstMarkdownH1: String? = extracted.blocks.first(where: {
            if case .heading(let level, let title) = $0, level == 1 {
                return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return false
        }).flatMap { block in
            if case .heading(_, let title) = block { return title }
            return nil
        }

        let preferredTitle: String
        if extracted.title.isEmpty || extracted.title == fallbackTitle {
            preferredTitle = firstMarkdownH1 ?? fallbackTitle
        } else {
            preferredTitle = extracted.title
        }

        let resolvedTitle = WebTextSanitizer.sanitizeSingleLine(
            preferredTitle,
            maxCharacters: 200,
            maxUTF8Bytes: 240
        )

        for block in extracted.blocks {
            switch block {
            case .heading(let level, let rawTitle):
                let clean = WebTextSanitizer.sanitizeSingleLine(rawTitle, maxCharacters: 160, maxUTF8Bytes: 200)
                guard !clean.isEmpty else { continue }
                if blocks.isEmpty && level == 1 && titlesMatch(clean, resolvedTitle) {
                    continue
                }
                blocks.append(.heading(level: level, title: clean))
                switch level {
                case 1: h1 += 1
                case 2: h2 += 1
                case 3: h3 += 1
                default: h4Plus += 1
                }
                wordCount += countWords(clean)
            case .paragraph(let text):
                let clean = WebTextSanitizer.sanitize(text).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty else { continue }
                let segments = parseMarkdownBoldSegments(clean)
                guard !segments.isEmpty else { continue }
                blocks.append(.paragraph(segments))
                wordCount += countWords(segments.map(\.text).joined())
            }
        }

        guard !blocks.isEmpty, wordCount > 0 else {
            throw URLImportError.noReadableContent
        }

        return ExtractedArticle(
            title: resolvedTitle.isEmpty ? fallbackTitle : resolvedTitle,
            sourceHost: displayHost,
            siteName: nil,
            languageHint: nil,
            blocks: blocks,
            headingCounts: ArticleHeadingCounts(h1: h1, h2: h2, h3: h3, h4Plus: h4Plus),
            isLikelyTruncatedByPaywall: false,
            detectedWordCount: wordCount
        )
    }

    private static func parseMarkdownBoldSegments(_ text: String) -> [StyledTextSegment] {
        guard text.contains("**") else {
            return [StyledTextSegment(text: text, isBold: false)]
        }
        var segments: [StyledTextSegment] = []
        var cursor = text.startIndex
        while let openRange = text.range(of: "**", range: cursor..<text.endIndex) {
            if let closeRange = text.range(of: "**", range: openRange.upperBound..<text.endIndex) {
                if openRange.lowerBound > cursor {
                    segments.append(StyledTextSegment(text: String(text[cursor..<openRange.lowerBound]), isBold: false))
                }
                let boldText = String(text[openRange.upperBound..<closeRange.lowerBound])
                if !boldText.isEmpty {
                    segments.append(StyledTextSegment(text: boldText, isBold: true))
                }
                cursor = closeRange.upperBound
            } else {
                break
            }
        }
        if cursor < text.endIndex {
            segments.append(StyledTextSegment(text: String(text[cursor..<text.endIndex]), isBold: false))
        }
        return segments
    }

    static func extractPlainText(
        _ rawText: String,
        sourceURL: URL,
        displayHost: String
    ) throws -> ExtractedArticle {
        guard rawText.utf8.count <= maxInputBytes else {
            throw URLImportError.responseTooLarge(maxBytes: maxInputBytes)
        }
        let cleaned = WebTextSanitizer.sanitize(rawText)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let fallbackTitle = fallbackTitleFromURL(sourceURL, displayHost: displayHost)
        let paragraphs = cleaned
            .components(separatedBy: "\n\n")
            .map { collapseInlineWhitespace($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !paragraphs.isEmpty else {
            throw URLImportError.noReadableContent
        }

        var blocks: [ArticleContentBlock] = []
        var wordCount = 0
        for p in paragraphs {
            blocks.append(.paragraph([StyledTextSegment(text: p, isBold: false)]))
            wordCount += countWords(p)
        }

        return ExtractedArticle(
            title: fallbackTitle,
            sourceHost: displayHost,
            siteName: nil,
            languageHint: nil,
            blocks: blocks,
            headingCounts: ArticleHeadingCounts(h1: 0, h2: 0, h3: 0, h4Plus: 0),
            isLikelyTruncatedByPaywall: false,
            detectedWordCount: wordCount
        )
    }

    // MARK: - Main HTML Readability Pipeline

    static func extractHTML(
        _ html: String,
        sourceURL: URL,
        displayHost: String
    ) throws -> ExtractedArticle {
        guard html.utf8.count <= maxInputBytes else {
            throw URLImportError.responseTooLarge(maxBytes: maxInputBytes)
        }

        let parsed = parseHTMLToFlatArena(html)
        let jsonLD = extractJSONLDMetadata(from: parsed.jsonLDBlobs)
        let meta = extractPageMetadata(from: parsed, jsonLD: jsonLD, sourceURL: sourceURL, displayHost: displayHost)

        // Check unmistakable bot-challenge markers before scoring.
        if looksLikeBotChallenge(title: meta.rawDocumentTitle, bodyTextPreview: parsed.bodyTextSample) {
            throw URLImportError.botChallenge
        }

        // Compute bottom-up text/anchor stats once for linkDensity (`O(n)`, zero recursion).
        let nodeStats = computeBottomUpNodeStats(nodes: parsed.nodes)

        // Pass 1: Standard aggressive boilerplate pruning + readability container scoring.
        var extracted = runExtractionPass(
            parsed: parsed,
            stats: nodeStats,
            meta: meta,
            aggressiveClassPruning: true
        )

        // Pass 2 fallback (`COR-4`): only rescue pages where aggressive unlikely-class pruning
        // stripped the main article (`< 40` words and relaxed pass substantially recovers >= max(40, 2x) words),
        // preventing clean short articles/newsletters from re-introducing pruned footer/cookie/sidebar copy.
        if extracted.wordCount < 40 {
            let relaxed = runExtractionPass(
                parsed: parsed,
                stats: nodeStats,
                meta: meta,
                aggressiveClassPruning: false
            )
            if relaxed.wordCount >= max(40, extracted.wordCount * 2) {
                extracted = relaxed
            }
        }

        // Detect paywalls, login walls, and JS-only SPA shells (`COR-5`, `B-6`).
        let hasPaywallGateCopy = containsPaywallGateCopy(parsed.bodyTextSample)
            || containsPaywallGateCopy(parsed.bodyTailSample)
        let hasPaywallSignal = jsonLD.isAccessibleForFree == false
            || parsed.hasPaywallMarkerNode
            || hasPaywallGateCopy

        if extracted.wordCount < 40 {
            if parsed.hasVisiblePasswordInput || hasPaywallSignal {
                throw URLImportError.paywalledOrLoginRequired
            }
            if parsed.hasSPAShellRoot && parsed.scriptTagCount > 0 {
                throw URLImportError.javascriptRequired
            }
            if extracted.wordCount < 10 {
                throw URLImportError.noReadableContent
            }
        }

        if extracted.wordCount < 80 && parsed.hasVisiblePasswordInput {
            throw URLImportError.paywalledOrLoginRequired
        }

        if extracted.wordCount < 150 && hasPaywallSignal {
            throw URLImportError.paywalledOrLoginRequired
        }

        let likelyTruncated = hasPaywallSignal

        let finalTitle = resolveFinalTitle(
            articleH1: extracted.firstArticleH1,
            meta: meta,
            sourceURL: sourceURL,
            displayHost: displayHost
        )

        // Drop duplicate leading H1 when identical to resolved article title.
        var finalBlocks = extracted.blocks
        if let first = finalBlocks.first,
           case .heading(let level, let hTitle) = first,
           level == 1,
           titlesMatch(hTitle, finalTitle) {
            finalBlocks.removeFirst()
        }

        // Trim trailing boilerplate CTA paragraphs (`"Subscribe now"`, `"Share this post"`, etc.).
        finalBlocks = trimTrailingBoilerplateBlocks(finalBlocks)

        guard !finalBlocks.isEmpty else {
            throw URLImportError.noReadableContent
        }

        var h1 = 0, h2 = 0, h3 = 0, h4Plus = 0
        var wordCount = 0
        for block in finalBlocks {
            switch block {
            case .heading(let level, let title):
                switch level {
                case 1: h1 += 1
                case 2: h2 += 1
                case 3: h3 += 1
                default: h4Plus += 1
                }
                wordCount += countWords(title)
            case .paragraph(let segments):
                for seg in segments { wordCount += countWords(seg.text) }
            case .bulletList(let items):
                for item in items { wordCount += countWords(item) }
            case .quote(let text):
                wordCount += countWords(text)
            }
        }

        guard wordCount > 0 else {
            throw URLImportError.noReadableContent
        }

        return ExtractedArticle(
            title: finalTitle,
            sourceHost: displayHost,
            siteName: meta.siteName,
            languageHint: meta.languageHint,
            blocks: finalBlocks,
            headingCounts: ArticleHeadingCounts(h1: h1, h2: h2, h3: h3, h4Plus: h4Plus),
            isLikelyTruncatedByPaywall: likelyTruncated,
            detectedWordCount: wordCount
        )
    }

    // MARK: - Flat-Arena DOM Types

    private nonisolated enum NodeKind: Sendable {
        case document
        case element(tag: String)
        case text(String)
    }

    private nonisolated struct DOMNode: Sendable {
        let kind: NodeKind
        var parent: Int
        var children: [Int] = []
        var idAttr: String = ""
        var classAttr: String = ""
        var roleAttr: String = ""
        var isHidden: Bool = false
        var isAnchor: Bool = false
        var attrs: [String: String] = [:]

        var tagName: String? {
            if case .element(let tag) = kind { return tag }
            return nil
        }
    }

    private nonisolated struct ParsedHTMLArena: Sendable {
        var nodes: [DOMNode]
        var bodyIndex: Int?
        var documentTitle: String
        var metaTags: [(key: String, content: String)]
        var htmlLang: String?
        var jsonLDBlobs: [Data]
        var hasVisiblePasswordInput: Bool
        var hasPaywallMarkerNode: Bool
        var hasSPAShellRoot: Bool
        var scriptTagCount: Int
        var bodyTextSample: String
        var bodyTailSample: String
    }

    private nonisolated struct NodeStats: Sendable {
        var textChars: Int = 0
        var anchorChars: Int = 0
        var hasArticleOrMainDescendant: Bool = false

        var linkDensity: Double {
            guard textChars > 0 else { return 0.0 }
            return min(1.0, Double(anchorChars) / Double(textChars))
        }
    }

    // MARK: - UTF-8 Byte-Level HTML5 Tokenizer & Arena Builder (`COR-2`, `PERF-2`, `SEC-5`)

    private static let voidTags: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr",
    ]

    private static let nestingSkipTags: Set<String> = [
        "svg", "math", "template",
    ]

    private static let pClosingBlockTags: Set<String> = [
        "address", "article", "aside", "blockquote", "details", "dialog",
        "dd", "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer",
        "form", "h1", "h2", "h3", "h4", "h5", "h6", "header", "hgroup", "hr",
        "li", "main", "nav", "ol", "p", "pre", "section", "table", "ul",
    ]

    private static let retainedAttributeNames: Set<String> = [
        "id", "class", "role", "href", "lang", "type", "name", "property",
        "content", "http-equiv", "charset", "hidden", "aria-hidden", "style",
        "itemprop",
    ]

    private static let selfClosableNonVoidTags: Set<String> = [
        "div", "span", "a", "p", "iframe", "script", "section", "aside", "header", "footer", "nav", "i", "b", "strong", "em",
    ]

    private static let chromeContainerTags: Set<String> = [
        "nav", "header", "footer", "aside", "dialog",
    ]

    private static func parseHTMLToFlatArena(_ html: String) -> ParsedHTMLArena {
        let bytes = Array(html.utf8)
        let n = bytes.count

        var nodes: [DOMNode] = [DOMNode(kind: .document, parent: -1)]
        nodes.reserveCapacity(min(8_192, max(256, n / 40)))
        var openStack: [Int] = [0]
        var chromeFlagStack: [Bool] = [false]
        var overflowDepth = 0

        var bodyIndex: Int? = nil
        var documentTitle = ""
        var metaTags: [(key: String, content: String)] = []
        var htmlLang: String? = nil
        var jsonLDBlobs: [Data] = []
        var totalJSONLDBytes = 0
        var hasVisiblePasswordInput = false
        var hasPaywallMarkerNode = false
        var hasSPAShellRoot = false
        var scriptTagCount = 0
        var bodyTextSample = ""
        var bodyTailChunks: [String] = []
        var bodyTailHead = 0
        var bodyTailBytes = 0
        var inBody = false
        var hiddenDepth = 0
        var chromeDepth = 0

        // Foreign / template skip counter (`COR-2`): prevents `<svg/>` from swallowing page or burning DOM budget.
        var skipContainerTag: String? = nil
        var skipContainerDepth = 0

        var i = 0

        func currentParent() -> Int {
            openStack.last ?? 0
        }

        func appendText(_ rawBytes: ArraySlice<UInt8>) {
            guard !rawBytes.isEmpty, skipContainerTag == nil else { return }
            guard nodes.count < maxDOMNodes else { return }
            let rawString = String(decoding: rawBytes, as: UTF8.self)
            let decoded = decodeHTMLEntities(rawString)
            guard !decoded.isEmpty else { return }

            if inBody && hiddenDepth == 0 {
                if bodyTextSample.utf8.count < 8_192 {
                    let remaining = 8_192 - bodyTextSample.utf8.count
                    bodyTextSample.append(WebTextSanitizer.truncateToUTF8Bytes(decoded, maxBytes: remaining))
                    bodyTextSample.append(" ")
                }
                // Maintain a bounded ~4 KiB tail window so paywall gates at the bottom of long previews are detected.
                let tailSlice = decoded.utf8.count > 1_024
                    ? String(decoded.suffix(512))
                    : decoded
                bodyTailChunks.append(tailSlice)
                bodyTailBytes += tailSlice.utf8.count
                while bodyTailBytes > 4_096 && (bodyTailChunks.count - bodyTailHead) > 1 {
                    bodyTailBytes -= bodyTailChunks[bodyTailHead].utf8.count
                    bodyTailHead += 1
                }
                if bodyTailHead >= 512 && bodyTailHead * 2 >= bodyTailChunks.count {
                    bodyTailChunks.removeFirst(bodyTailHead)
                    bodyTailHead = 0
                }
            }

            let parent = currentParent()
            let idx = nodes.count
            nodes.append(DOMNode(kind: .text(decoded), parent: parent))
            nodes[parent].children.append(idx)
        }

        func popOpenNode() {
            guard openStack.count > 1 else { return }
            let popped = openStack.removeLast()
            if chromeFlagStack.count > 1, chromeFlagStack.removeLast(), chromeDepth > 0 {
                chromeDepth -= 1
            }
            if nodes[popped].isHidden && hiddenDepth > 0 {
                hiddenDepth -= 1
            }
        }

        func closeImplicitlyIfOpen(_ tag: String, scopeBarriers: Set<String>) {
            for idx in stride(from: openStack.count - 1, through: 1, by: -1) {
                guard let openTag = nodes[openStack[idx]].tagName else { continue }
                if openTag == tag {
                    while openStack.count - 1 >= idx {
                        popOpenNode()
                    }
                    return
                }
                if scopeBarriers.contains(openTag) {
                    return
                }
            }
        }

        func closeMatchingTag(_ tag: String) {
            if overflowDepth > 0 {
                overflowDepth -= 1
                return
            }
            for idx in stride(from: openStack.count - 1, through: 1, by: -1) {
                guard let openTag = nodes[openStack[idx]].tagName else { continue }
                if openTag == tag {
                    while openStack.count - 1 >= idx {
                        popOpenNode()
                    }
                    return
                }
                // Never pop past <body> or <html> on a stray closing tag (`COR-2`).
                if openTag == "body" || openTag == "html" {
                    return
                }
            }
        }

        while i < n {
            // Fast UTF-8 scan to next `<`
            let textStart = i
            while i < n && bytes[i] != 0x3C /* '<' */ {
                i += 1
            }
            if i > textStart {
                appendText(bytes[textStart..<i])
            }
            guard i < n else { break }

            // Now bytes[i] == '<'
            if i + 1 >= n {
                appendText(bytes[i..<n])
                break
            }

            let next = bytes[i + 1]

            // 1. Comment `<!-- ... -->` or `<!-- ... --!>`, Doctype `<!...>`, CDATA `<![CDATA[...]]>`
            if next == 0x21 /* '!' */ {
                if i + 3 < n && bytes[i + 2] == 0x2D && bytes[i + 3] == 0x2D {
                    // Comment: find `-->` or `--!>`
                    var j = i + 4
                    var foundEnd = false
                    while j + 2 < n {
                        if bytes[j] == 0x2D && bytes[j + 1] == 0x2D {
                            if bytes[j + 2] == 0x3E {
                                i = j + 3
                                foundEnd = true
                                break
                            }
                            if j + 3 < n && bytes[j + 2] == 0x21 && bytes[j + 3] == 0x3E {
                                i = j + 4
                                foundEnd = true
                                break
                            }
                        }
                        j += 1
                    }
                    if !foundEnd { i = n }
                    continue
                }
                if i + 8 < n && asciiSliceEquals(bytes, start: i + 2, literal: "[CDATA[") {
                    var j = i + 9
                    while j + 2 < n {
                        if bytes[j] == 0x5D && bytes[j + 1] == 0x5D && bytes[j + 2] == 0x3E {
                            break
                        }
                        j += 1
                    }
                    let endOfData = min(j, n)
                    appendText(bytes[(i + 9)..<endOfData])
                    i = (j + 2 < n) ? j + 3 : n
                    continue
                }
                // Doctype or bogus comment: scan to `>`
                var j = i + 2
                while j < n && bytes[j] != 0x3E { j += 1 }
                i = (j < n) ? j + 1 : n
                continue
            }

            // 2. Processing instruction `<?...?>`
            if next == 0x3F /* '?' */ {
                var j = i + 2
                while j < n && bytes[j] != 0x3E { j += 1 }
                i = (j < n) ? j + 1 : n
                continue
            }

            // 3. Closing tag `</tag...>`
            if next == 0x2F /* '/' */ {
                var j = i + 2
                let nameStart = j
                while j < n && isASCIIAlphaNumOrHyphen(bytes[j]) { j += 1 }
                let tagName = asciiLowercasedString(bytes[nameStart..<j])
                while j < n && bytes[j] != 0x3E { j += 1 }
                i = (j < n) ? j + 1 : n

                guard !tagName.isEmpty else { continue }
                if let skipping = skipContainerTag {
                    if tagName == skipping {
                        skipContainerDepth -= 1
                        if skipContainerDepth <= 0 {
                            skipContainerTag = nil
                            skipContainerDepth = 0
                        }
                    }
                    continue
                }
                closeMatchingTag(tagName)
                continue
            }

            // 4. Opening tag `<tag ...>` (must start with ASCII letter)
            guard isASCIIAlpha(next) else {
                appendText(bytes[i..<(i + 1)])
                i += 1
                continue
            }

            var j = i + 1
            let nameStart = j
            while j < n && isASCIIAlphaNumOrHyphen(bytes[j]) { j += 1 }
            let tagName = asciiLowercasedString(bytes[nameStart..<j])

            // Parse attributes cleanly (respecting single/double quotes and unquoted URLs with `/`)
            var attrs: [String: String] = [:]
            var attrCount = 0
            var selfClosing = false

            while j < n {
                while j < n && isASCIIWhitespace(bytes[j]) { j += 1 }
                if j >= n { break }
                if bytes[j] == 0x3E /* '>' */ {
                    j += 1
                    break
                }
                if bytes[j] == 0x2F /* '/' */ {
                    if j + 1 < n && bytes[j + 1] == 0x3E {
                        selfClosing = true
                        j += 2
                        break
                    }
                    j += 1
                    continue
                }

                // Attribute name (bounded to 64 bytes to prevent pathological long-attr allocation, `m-2`)
                let attrNameStart = j
                while j < n && !isASCIIWhitespace(bytes[j]) && bytes[j] != 0x3D && bytes[j] != 0x3E && bytes[j] != 0x2F {
                    j += 1
                }
                let attrName = (j - attrNameStart) <= 64
                    ? asciiLowercasedString(bytes[attrNameStart..<j])
                    : ""
                while j < n && isASCIIWhitespace(bytes[j]) { j += 1 }

                var attrVal = ""
                if j < n && bytes[j] == 0x3D /* '=' */ {
                    j += 1
                    while j < n && isASCIIWhitespace(bytes[j]) { j += 1 }
                    if j < n && (bytes[j] == 0x22 || bytes[j] == 0x27) {
                        let quote = bytes[j]
                        j += 1
                        let valStart = j
                        while j < n && bytes[j] != quote { j += 1 }
                        let valEnd = min(j, valStart + maxAttributeBytes)
                        if retainedAttributeNames.contains(attrName) {
                            attrVal = decodeHTMLEntities(String(decoding: bytes[valStart..<valEnd], as: UTF8.self))
                        }
                        if j < n && bytes[j] == quote { j += 1 }
                    } else {
                        let valStart = j
                        while j < n && !isASCIIWhitespace(bytes[j]) && bytes[j] != 0x3E { j += 1 }
                        let valEnd = min(j, valStart + maxAttributeBytes)
                        if retainedAttributeNames.contains(attrName) {
                            attrVal = decodeHTMLEntities(String(decoding: bytes[valStart..<valEnd], as: UTF8.self))
                        }
                    }
                } else {
                    // Boolean attribute (e.g. `hidden`)
                    attrVal = ""
                }

                if !attrName.isEmpty && attrCount < maxAttributesPerTag && retainedAttributeNames.contains(attrName) {
                    attrs[attrName] = attrVal
                    attrCount += 1
                }
            }

            i = j

            // If inside a skipped foreign/template container (`svg`/`math`/`template`), track nesting depth only.
            if let skipping = skipContainerTag {
                if tagName == skipping && !selfClosing {
                    skipContainerDepth += 1
                }
                continue
            }

            if nestingSkipTags.contains(tagName) {
                if !selfClosing {
                    skipContainerTag = tagName
                    skipContainerDepth = 1
                }
                continue
            }

            // RAWTEXT elements: `<script>` and `<style>` (never entity-decoded during tokenization, `COR-2`)
            if tagName == "script" || tagName == "style" {
                if tagName == "script" { scriptTagCount += 1 }
                if selfClosing { continue }

                let contentStart = i
                let closePos = findRawTextClosingTag(bytes: bytes, from: i, tagName: tagName)
                let contentEnd = closePos?.openOffset ?? n
                i = closePos?.afterCloseOffset ?? n

                if tagName == "script",
                   let typeVal = attrs["type"]?.lowercased(),
                   typeVal.contains("ld+json"),
                   jsonLDBlobs.count < maxJSONLDBlocks {
                    let byteLen = contentEnd - contentStart
                    if byteLen > 0 && byteLen <= maxSingleJSONLDBytes && totalJSONLDBytes + byteLen <= maxTotalJSONLDBytes {
                        jsonLDBlobs.append(Data(bytes[contentStart..<contentEnd]))
                        totalJSONLDBytes += byteLen
                    }
                }
                continue
            }

            // RCDATA elements: `<title>` and `<textarea>` (entity-decoded, no child tags)
            if tagName == "title" || tagName == "textarea" {
                if selfClosing { continue }
                let contentStart = i
                let closePos = findRawTextClosingTag(bytes: bytes, from: i, tagName: tagName)
                let contentEnd = closePos?.openOffset ?? n
                i = closePos?.afterCloseOffset ?? n

                if tagName == "title" && documentTitle.isEmpty {
                    let rawTitle = String(decoding: bytes[contentStart..<contentEnd], as: UTF8.self)
                    documentTitle = WebTextSanitizer.sanitizeSingleLine(decodeHTMLEntities(rawTitle), maxCharacters: 256)
                }
                continue
            }

            // Skip `<noscript>` content cleanly.
            if tagName == "noscript" {
                if !selfClosing {
                    let closePos = findRawTextClosingTag(bytes: bytes, from: i, tagName: "noscript")
                    i = closePos?.afterCloseOffset ?? n
                }
                continue
            }

            // Metadata inspection for `<html>`, `<meta>`, `<input>`, SPA shell roots, paywall markers.
            if tagName == "html", let lang = attrs["lang"], htmlLang == nil {
                htmlLang = ScriptLanguageVariants.normalizeLocaleIdentifier(lang)
            }

            if tagName == "meta" {
                if let content = attrs["content"], !content.isEmpty {
                    if let prop = attrs["property"]?.lowercased(), !prop.isEmpty {
                        metaTags.append((prop, content))
                    } else if let name = attrs["name"]?.lowercased(), !name.isEmpty {
                        metaTags.append((name, content))
                    }
                }
                continue
            }

            let idVal = attrs["id"] ?? ""
            let classVal = attrs["class"] ?? ""
            let roleVal = (attrs["role"] ?? "").lowercased()
            let elementHidden = isElementHidden(attrs: attrs)
            let isCurrentlyHidden = hiddenDepth > 0 || elementHidden
            let isPaywallElement = hasPaywallClassOrID(id: idVal, classAttr: classVal)
            let isElementChrome = !isPaywallElement && (
                chromeContainerTags.contains(tagName)
                || prunedRoles.contains(roleVal)
                || splitIdentifierTokens(classVal).contains(where: { $0 == "modal" || $0 == "hidden" || $0 == "popup" })
            )

            // Ignore password inputs inside site chrome (e.g. header login dropdowns / hidden modals) (`Ponytail-M6`).
            if tagName == "input",
               let inputType = attrs["type"]?.lowercased(),
               inputType == "password",
               !isCurrentlyHidden,
               chromeDepth == 0 {
                hasVisiblePasswordInput = true
            }

            if idVal == "root" || idVal == "__next" || idVal == "app" || idVal == "__nuxt" {
                hasSPAShellRoot = true
            }
            if !isCurrentlyHidden && chromeDepth == 0 && isPaywallElement {
                hasPaywallMarkerNode = true
            }

            // HTML5 scope-barrier implicit closing (`COR-2`)
            if pClosingBlockTags.contains(tagName) {
                closeImplicitlyIfOpen("p", scopeBarriers: ["article", "section", "div", "li", "td", "th", "blockquote", "body"])
            }
            if tagName == "li" {
                closeImplicitlyIfOpen("li", scopeBarriers: ["ul", "ol", "menu", "body"])
            } else if tagName == "dt" || tagName == "dd" {
                closeImplicitlyIfOpen("dt", scopeBarriers: ["dl", "body"])
                closeImplicitlyIfOpen("dd", scopeBarriers: ["dl", "body"])
            } else if tagName == "td" || tagName == "th" {
                closeImplicitlyIfOpen("td", scopeBarriers: ["table", "tr", "body"])
                closeImplicitlyIfOpen("th", scopeBarriers: ["table", "tr", "body"])
            } else if tagName == "tr" {
                closeImplicitlyIfOpen("tr", scopeBarriers: ["table", "body"])
            }

            let isVoid = voidTags.contains(tagName) || (selfClosing && selfClosableNonVoidTags.contains(tagName))

            // Enforce DOM depth & node count bounds (`COR-2`, `SEC-5`)
            if openStack.count >= maxDOMDepth {
                if !isVoid { overflowDepth += 1 }
                continue
            }
            guard nodes.count < maxDOMNodes else { continue }

            let parent = currentParent()
            var node = DOMNode(kind: .element(tag: tagName), parent: parent)
            node.idAttr = idVal
            node.classAttr = classVal
            node.roleAttr = roleVal
            node.isHidden = elementHidden
            node.isAnchor = (tagName == "a")
            node.attrs = attrs

            let nodeIndex = nodes.count
            nodes.append(node)
            nodes[parent].children.append(nodeIndex)

            if tagName == "body" && bodyIndex == nil {
                bodyIndex = nodeIndex
                inBody = true
            }

            if !isVoid {
                openStack.append(nodeIndex)
                chromeFlagStack.append(isElementChrome)
                if isElementChrome {
                    chromeDepth += 1
                }
                if elementHidden {
                    hiddenDepth += 1
                }
            }
        }

        return ParsedHTMLArena(
            nodes: nodes,
            bodyIndex: bodyIndex,
            documentTitle: documentTitle,
            metaTags: metaTags,
            htmlLang: htmlLang,
            jsonLDBlobs: jsonLDBlobs,
            hasVisiblePasswordInput: hasVisiblePasswordInput,
            hasPaywallMarkerNode: hasPaywallMarkerNode,
            hasSPAShellRoot: hasSPAShellRoot,
            scriptTagCount: scriptTagCount,
            bodyTextSample: bodyTextSample,
            bodyTailSample: bodyTailChunks[bodyTailHead...].joined(separator: " ")
        )
    }

    private static func findRawTextClosingTag(
        bytes: [UInt8],
        from start: Int,
        tagName: String
    ) -> (openOffset: Int, afterCloseOffset: Int)? {
        let target = Array(tagName.utf8)
        let n = bytes.count
        var i = start
        while i + 2 + target.count < n {
            if bytes[i] == 0x3C /* '<' */ && bytes[i + 1] == 0x2F /* '/' */ {
                var matched = true
                for k in 0..<target.count {
                    let b = bytes[i + 2 + k]
                    let lower = (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
                    if lower != target[k] {
                        matched = false
                        break
                    }
                }
                if matched {
                    let afterName = i + 2 + target.count
                    if afterName < n && (bytes[afterName] == 0x3E || isASCIIWhitespace(bytes[afterName]) || bytes[afterName] == 0x2F) {
                        var j = afterName
                        while j < n && bytes[j] != 0x3E { j += 1 }
                        return (i, j < n ? j + 1 : n)
                    }
                }
            }
            i += 1
        }
        return nil
    }

    private static func isElementHidden(attrs: [String: String]) -> Bool {
        if attrs["hidden"] != nil { return true }
        if attrs["aria-hidden"]?.lowercased() == "true" { return true }
        if let style = attrs["style"]?.lowercased() {
            let compact = style.filter { !$0.isWhitespace }
            if compact.contains("display:none") || compact.contains("visibility:hidden") {
                return true
            }
        }
        return false
    }

    // MARK: - JSON-LD Bounded Metadata & Paywall Extractor (`COR-5`, `SEC-5`)

    private nonisolated struct JSONLDMetadata: Sendable {
        var headline: String?
        var siteName: String?
        var isAccessibleForFree: Bool?
    }

    private static func extractJSONLDMetadata(from blobs: [Data]) -> JSONLDMetadata {
        var result = JSONLDMetadata()
        for blob in blobs {
            guard isJSONNestingDepthSafe(blob, maxDepth: maxJSONLDNestingDepth) else { continue }
            guard let json = try? JSONSerialization.jsonObject(with: blob, options: [.fragmentsAllowed]) else {
                continue
            }
            walkJSONLD(json, depth: 0, into: &result)
        }
        return result
    }

    private static func isJSONNestingDepthSafe(_ data: Data, maxDepth: Int) -> Bool {
        var depth = 0
        var inString = false
        var escaped = false
        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C /* '\\' */ {
                    escaped = true
                } else if byte == 0x22 /* '"' */ {
                    inString = false
                }
                continue
            }
            if byte == 0x22 {
                inString = true
            } else if byte == 0x7B /* '{' */ || byte == 0x5B /* '[' */ {
                depth += 1
                if depth > maxDepth { return false }
            } else if byte == 0x7D /* '}' */ || byte == 0x5D /* ']' */ {
                depth = max(0, depth - 1)
            }
        }
        return true
    }

    private static func walkJSONLD(_ value: Any, depth: Int, into result: inout JSONLDMetadata) {
        guard depth <= 8 else { return }
        if let array = value as? [Any] {
            for item in array {
                walkJSONLD(item, depth: depth + 1, into: &result)
            }
            return
        }
        guard let dict = value as? [String: Any] else { return }

        if let graph = dict["@graph"] {
            walkJSONLD(graph, depth: depth + 1, into: &result)
        }

        let types: [String] = {
            if let s = dict["@type"] as? String { return [s.lowercased()] }
            if let arr = dict["@type"] as? [String] { return arr.map { $0.lowercased() } }
            return []
        }()
        let isArticleType = types.contains { t in
            t.contains("article") || t.contains("blogposting") || t.contains("newsarticle") || t.contains("webpage") || t.contains("report")
        }

        if let free = parseJSONLDBool(dict["isAccessibleForFree"]), !free {
            result.isAccessibleForFree = false
        }
        if let hasPart = dict["hasPart"] {
            if let parts = hasPart as? [Any] {
                for part in parts {
                    if let pDict = part as? [String: Any],
                       let free = parseJSONLDBool(pDict["isAccessibleForFree"]),
                       !free {
                        result.isAccessibleForFree = false
                    }
                }
            } else if let pDict = hasPart as? [String: Any],
                      let free = parseJSONLDBool(pDict["isAccessibleForFree"]),
                      !free {
                result.isAccessibleForFree = false
            }
        }

        if result.headline == nil && (isArticleType || types.isEmpty) {
            if let rawHeadline = (dict["headline"] as? String) ?? (dict["name"] as? String), !rawHeadline.isEmpty {
                let decoded = WebTextSanitizer.sanitizeSingleLine(decodeHTMLEntities(rawHeadline), maxCharacters: 200)
                if !decoded.isEmpty {
                    result.headline = decoded
                }
            }
        }

        if result.siteName == nil,
           let publisher = dict["publisher"] as? [String: Any],
           let pubName = publisher["name"] as? String, !pubName.isEmpty {
            result.siteName = WebTextSanitizer.sanitizeSingleLine(decodeHTMLEntities(pubName), maxCharacters: 80)
        }
    }

    private static func parseJSONLDBool(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let s = value as? String {
            let lower = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower == "false" || lower == "0" || lower == "no" { return false }
            if lower == "true" || lower == "1" || lower == "yes" { return true }
        }
        if let n = value as? NSNumber {
            return n.boolValue
        }
        return nil
    }

    // MARK: - Page Metadata

    private nonisolated struct PageMetadata: Sendable {
        let rawDocumentTitle: String
        let jsonLDHeadline: String?
        let ogTitle: String?
        let siteName: String?
        let languageHint: String?
    }

    private static func extractPageMetadata(
        from parsed: ParsedHTMLArena,
        jsonLD: JSONLDMetadata,
        sourceURL: URL,
        displayHost: String
    ) -> PageMetadata {
        var ogTitle: String?
        var twitterTitle: String?
        var siteName = jsonLD.siteName
        var ogLocale: String?

        for (key, content) in parsed.metaTags {
            let clean = WebTextSanitizer.sanitizeSingleLine(content, maxCharacters: 240)
            guard !clean.isEmpty else { continue }
            switch key {
            case "og:title":
                if ogTitle == nil { ogTitle = clean }
            case "twitter:title":
                if twitterTitle == nil { twitterTitle = clean }
            case "og:site_name", "application-name":
                if siteName == nil { siteName = clean }
            case "og:locale":
                if ogLocale == nil { ogLocale = ScriptLanguageVariants.normalizeLocaleIdentifier(clean) }
            default:
                break
            }
        }

        return PageMetadata(
            rawDocumentTitle: parsed.documentTitle,
            jsonLDHeadline: jsonLD.headline,
            ogTitle: ogTitle ?? twitterTitle,
            siteName: siteName,
            languageHint: parsed.htmlLang ?? ogLocale
        )
    }

    private static func resolveFinalTitle(
        articleH1: String?,
        meta: PageMetadata,
        sourceURL: URL,
        displayHost: String
    ) -> String {
        let docTitleCleaned = stripSiteSuffix(from: meta.rawDocumentTitle, siteName: meta.siteName)

        let candidates: [String?] = [
            articleH1,
            meta.jsonLDHeadline,
            stripSiteSuffix(from: meta.ogTitle ?? "", siteName: meta.siteName),
            docTitleCleaned,
            fallbackTitleFromURL(sourceURL, displayHost: displayHost),
        ]

        for candidate in candidates {
            guard let raw = candidate else { continue }
            let clean = WebTextSanitizer.sanitizeSingleLine(raw, maxCharacters: 200, maxUTF8Bytes: 240)
            if clean.count >= 2 {
                return clean
            }
        }
        return fallbackTitleFromURL(sourceURL, displayHost: displayHost)
    }

    private static func stripSiteSuffix(from title: String, siteName: String?) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let separators = [" | ", " — ", " – ", " - ", " :: ", " • "]
        if let siteName, !siteName.isEmpty {
            let lowerSite = siteName.lowercased()
            for sep in separators {
                if let range = trimmed.range(of: sep, options: .backwards) {
                    let suffix = trimmed[range.upperBound...].trimmingCharacters(in: .whitespaces)
                    if suffix.lowercased().contains(lowerSite) || (suffix.count >= 2 && lowerSite.contains(suffix.lowercased())) {
                        let prefix = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                        if prefix.count >= 4 { return prefix }
                    }
                }
            }
        }
        for sep in [" | ", " — ", " – ", " :: "] {
            if let range = trimmed.range(of: sep, options: .backwards) {
                let prefix = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
                let suffix = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if prefix.count >= 12 && suffix.count <= 36 {
                    return prefix
                }
            }
        }
        return trimmed
    }

    private static func fallbackTitleFromURL(_ url: URL, displayHost: String) -> String {
        let slug = url.lastPathComponent
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let strippedExt = slug.replacingOccurrences(of: ".html", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: ".htm", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: ".md", with: "", options: .caseInsensitive)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if strippedExt.count >= 3 && strippedExt != "/" && strippedExt.lowercased() != "index" {
            let clean = WebTextSanitizer.sanitizeSingleLine(strippedExt, maxCharacters: 120, maxUTF8Bytes: 200)
            if !clean.isEmpty { return clean }
        }
        return WebTextSanitizer.sanitizeSingleLine(displayHost, maxCharacters: 120, maxUTF8Bytes: 200)
    }

    // MARK: - Bottom-Up O(n) Node Stats & Readability Scoring (`COR-4`, `PERF-2`)

    private static func computeBottomUpNodeStats(nodes: [DOMNode]) -> [NodeStats] {
        var stats = Array(repeating: NodeStats(), count: nodes.count)
        guard !nodes.isEmpty else { return stats }

        for idx in stride(from: nodes.count - 1, through: 0, by: -1) {
            let node = nodes[idx]
            if node.isHidden { continue }
            switch node.kind {
            case .text(let s):
                let len = s.trimmingCharacters(in: .whitespacesAndNewlines).count
                stats[idx].textChars += len
            case .element(let tag):
                if tag == "article" || tag == "main" || node.roleAttr == "main" {
                    stats[idx].hasArticleOrMainDescendant = true
                }
                if node.isAnchor {
                    stats[idx].anchorChars = stats[idx].textChars
                }
            case .document:
                break
            }
            let parent = node.parent
            if parent >= 0 {
                stats[parent].textChars += stats[idx].textChars
                stats[parent].anchorChars += stats[idx].anchorChars
                if stats[idx].hasArticleOrMainDescendant {
                    stats[parent].hasArticleOrMainDescendant = true
                }
            }
        }
        return stats
    }

    private nonisolated struct ExtractionPassResult: Sendable {
        var blocks: [ArticleContentBlock]
        var firstArticleH1: String?
        var wordCount: Int
    }

    private static func runExtractionPass(
        parsed: ParsedHTMLArena,
        stats: [NodeStats],
        meta: PageMetadata,
        aggressiveClassPruning: Bool
    ) -> ExtractionPassResult {
        let nodes = parsed.nodes
        let rootIdx = parsed.bodyIndex ?? 0
        guard nodes.indices.contains(rootIdx) else {
            return ExtractionPassResult(blocks: [], firstArticleH1: nil, wordCount: 0)
        }

        // Compute pruned bitmask iteratively (preorder stack).
        var isPruned = Array(repeating: false, count: nodes.count)
        var stack: [(index: Int, insideArticleOrMain: Bool)] = [(rootIdx, false)]
        while let current = stack.popLast() {
            let idx = current.index
            let node = nodes[idx]
            let inArticle = current.insideArticleOrMain || isPrimarySemanticContainer(node)
            if idx != rootIdx && shouldPruneNode(
                node: node,
                nodeStats: stats[idx],
                insideArticleOrMain: current.insideArticleOrMain,
                aggressiveClassPruning: aggressiveClassPruning
            ) {
                isPruned[idx] = true
                continue
            }
            for child in node.children.reversed() {
                stack.append((child, inArticle))
            }
        }

        // Score candidate containers across `<article>`, `<main>`, `<section>`, `<div>`, `<td>`, `<tr>`, `<table>`, `<body>`.
        var scores: [Int: Double] = [:]
        var visitStack: [(idx: Int, insideBlockquote: Bool)] = [(rootIdx, false)]

        while let item = visitStack.popLast() {
            let idx = item.idx
            if isPruned[idx] { continue }
            let node = nodes[idx]
            let isBQ = node.tagName == "blockquote"
            let nextInsideBQ = item.insideBlockquote || isBQ
            if let tag = node.tagName {
                let shouldScoreBlockquote = isBQ && !item.insideBlockquote
                let isScorableFigcaption = tag == "figcaption"
                if tag == "p" || shouldScoreBlockquote || tag == "li" || isScorableFigcaption || isTextHeavyDivOrCell(idx: idx, nodes: nodes, isPruned: isPruned) {
                    // Bound visible-text extraction to 2,048 chars during scoring to prevent O(depth * N) amplification (`SEC-M3`).
                    let text = directVisibleText(of: idx, nodes: nodes, isPruned: isPruned, maxChars: 2_048)
                    let trimmedLen = text.count
                    if trimmedLen >= 25 && (!isScorableFigcaption || !looksLikePhotoCreditCaption(text)) {
                        let commas = text.reduce(0) { $0 + (($1 == "," || $1 == "、" || $1 == "，" || $1 == ";") ? 1 : 0) }
                        let baseScore = 1.0 + Double(commas) + min(Double(trimmedLen) / 100.0, 3.0)
                        // Propagate up 4 ancestor levels (`p -> td -> tr -> tbody -> table`, `COR-4`).
                        let weights: [Double] = [1.0, 0.5, 0.33, 0.25]
                        var ancestor = node.parent
                        var level = 0
                        while ancestor >= 0 && level < weights.count {
                            if !isPruned[ancestor], isScorableContainer(nodes[ancestor]) {
                                scores[ancestor, default: 0.0] += baseScore * weights[level]
                            }
                            ancestor = nodes[ancestor].parent
                            level += 1
                        }
                    }
                }
            }
            for child in node.children.reversed() {
                visitStack.append((child, nextInsideBQ))
            }
        }

        // Apply semantic/class bonuses and linkDensity attenuation.
        var bestContainer = rootIdx
        var bestScore = -Double.greatestFiniteMagnitude

        for (idx, rawScore) in scores {
            let node = nodes[idx]
            let bonus = containerClassAndTagWeight(node: node)
            let density = stats[idx].linkDensity
            let adjusted = (rawScore + bonus) * max(0.05, 1.0 - density)
            if adjusted > bestScore {
                bestScore = adjusted
                bestContainer = idx
            }
        }

        // Fallback if scoring produced no container (`COR-4`): prefer `<article>` -> `<main>` -> `<body>`.
        if scores.isEmpty || bestScore <= 0 {
            bestContainer = findSemanticFallback(from: rootIdx, nodes: nodes, isPruned: isPruned) ?? rootIdx
        }

        // Include qualifying sibling containers using raw-to-raw score comparison so newsletter `<tr>`
        // rows and multi-section press releases aren't starved by semantic bonuses (`Ponytail-M4`).
        let winnerRawScore = scores[bestContainer] ?? 1.0
        let selectedRoots = collectWinningRoots(
            winner: bestContainer,
            scores: scores,
            winnerRawScore: max(1.0, winnerRawScore),
            nodes: nodes,
            stats: stats,
            isPruned: isPruned
        )

        var blocks: [ArticleContentBlock] = []
        var firstArticleH1: String? = nil

        for container in selectedRoots {
            extractBlocks(
                from: container,
                nodes: nodes,
                isPruned: isPruned,
                into: &blocks,
                firstH1: &firstArticleH1
            )
        }

        var wordCount = 0
        for block in blocks {
            switch block {
            case .heading(_, let t): wordCount += countWords(t)
            case .paragraph(let segs): for s in segs { wordCount += countWords(s.text) }
            case .bulletList(let items): for it in items { wordCount += countWords(it) }
            case .quote(let q): wordCount += countWords(q)
            }
        }

        return ExtractionPassResult(blocks: blocks, firstArticleH1: firstArticleH1, wordCount: wordCount)
    }

    private static let alwaysPrunedTags: Set<String> = [
        "nav", "footer", "aside", "form", "button", "input", "select", "option",
        "fieldset", "dialog", "menu", "menuitem", "canvas", "audio", "video",
        "iframe", "object", "embed", "script", "style", "noscript", "template",
        "svg", "math", "pre", "rt", "rp",
    ]

    private static let prunedRoles: Set<String> = [
        "navigation", "banner", "contentinfo", "complementary", "search", "dialog", "alertdialog", "menubar", "toolbar",
    ]

    private static let negativeClassTokens: Set<String> = [
        "nav", "navbar", "navigation", "menu", "sidebar", "footer", "breadcrumb", "breadcrumbs",
        "cookie", "consent", "gdpr", "banner", "promo", "sponsor", "sponsored", "advert", "advertisement",
        "ad", "ads", "social", "share", "sharing", "related", "recommended", "trending", "popular",
        "newsletter-signup", "newsletter-box", "newsletter-form", "newsletter-cta",
        "subscribe", "signup", "comment", "comments", "disqus", "outbrain", "taboola",
        "modal", "popup", "overlay", "toast", "author-bio", "pagination", "pager", "skip-link", "paywall",
        "regwall", "metered", "piano",
    ]

    private static let positiveClassTokens: Set<String> = [
        "article", "body", "content", "entry", "main", "post", "story", "prose", "markdown",
        "markup", "available", "release", "text", "page-content", "article-body", "gh-content",
    ]

    private static let stateTokenPrefixes: [String] = [
        "has-", "no-", "with-", "without-", "show-", "hide-", "enable-", "disable-", "is-",
    ]

    private static func isPrimarySemanticContainer(_ node: DOMNode) -> Bool {
        guard let tag = node.tagName else { return false }
        return tag == "article" || tag == "main" || node.roleAttr == "main" || node.attrs["itemprop"]?.lowercased() == "articlebody"
    }

    private static func shouldPruneNode(
        node: DOMNode,
        nodeStats: NodeStats,
        insideArticleOrMain: Bool,
        aggressiveClassPruning: Bool
    ) -> Bool {
        if node.isHidden { return true }
        guard let tag = node.tagName else { return false }
        if alwaysPrunedTags.contains(tag) { return true }
        if prunedRoles.contains(node.roleAttr) { return true }

        // Never unlikely-prune html, body, main, article, or any ancestor containing article/main (`COR-4`).
        if tag == "html" || tag == "body" || isPrimarySemanticContainer(node) || nodeStats.hasArticleOrMainDescendant {
            return false
        }

        // Prune `<header>` only when it's a site banner outside article/main with high link density or nav (`COR-4`).
        if tag == "header" && !insideArticleOrMain {
            if nodeStats.linkDensity > 0.45 || nodeStats.textChars < 40 {
                return true
            }
        }

        guard aggressiveClassPruning else { return false }

        let combined = "\(node.idAttr) \(node.classAttr)"
        guard !combined.trimmingCharacters(in: .whitespaces).isEmpty else { return false }

        let tokens = splitIdentifierTokens(combined)
        var hasNegative = false
        var hasPositive = false
        for rawToken in tokens {
            if stateTokenPrefixes.contains(where: { rawToken.hasPrefix($0) }) {
                continue
            }
            if positiveClassTokens.contains(rawToken) {
                hasPositive = true
            } else if negativeClassTokens.contains(rawToken) {
                hasNegative = true
            }
            // Also check hyphen-separated sub-tokens (e.g., `site-footer` -> `footer`, `newsletter-signup` -> `signup`)
            for sub in rawToken.split(separator: "-") {
                let s = String(sub)
                if positiveClassTokens.contains(s) { hasPositive = true }
                if negativeClassTokens.contains(s) { hasNegative = true }
            }
        }
        return hasNegative && !hasPositive
    }

    private static let paywallExactTokens: Set<String> = [
        "paywall", "paywall-gate", "paywall-banner", "paywall-overlay", "paywall-container",
        "subscribe-wall", "subscriber-only", "regwall", "signin-wall",
        "member-only", "locked-content", "substack-paywall", "piano-offer", "metered-content",
    ]

    private static func hasPaywallClassOrID(id: String, classAttr: String) -> Bool {
        let combined = "\(id) \(classAttr)"
        guard !combined.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        let tokens = splitIdentifierTokens(combined)
        for token in tokens {
            if stateTokenPrefixes.contains(where: { token.hasPrefix($0) }) {
                continue
            }
            if paywallExactTokens.contains(token) {
                return true
            }
            // Match `-paywall` / `paywall-gate` / `paywall-cta` / `regwall` without matching prose IDs like `paywall-architecture`.
            if token.hasSuffix("-paywall") || token.hasSuffix("-regwall") || token.hasPrefix("paywall-gate") || token.hasPrefix("paywall-cta") || token.hasPrefix("paywall-modal") {
                return true
            }
        }
        return false
    }

    private static func splitIdentifierTokens(_ raw: String) -> [String] {
        raw.lowercased()
            .split { $0.isWhitespace || $0 == "_" }
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    private static func isScorableContainer(_ node: DOMNode) -> Bool {
        guard let tag = node.tagName else { return false }
        return tag == "article" || tag == "main" || tag == "section" || tag == "div"
            || tag == "td" || tag == "tr" || tag == "table" || tag == "body"
    }

    private static func containerClassAndTagWeight(node: DOMNode) -> Double {
        guard let tag = node.tagName else { return 0 }
        var weight = 0.0
        switch tag {
        case "article": weight += 30
        case "main":    weight += 25
        case "section": weight += 8
        case "div":     weight += 5
        case "td":      weight += 4
        case "table":   weight += 2
        default:        break
        }
        if node.roleAttr == "main" || node.attrs["itemprop"]?.lowercased() == "articlebody" {
            weight += 30
        }
        let tokens = splitIdentifierTokens("\(node.idAttr) \(node.classAttr)")
        for tok in tokens {
            if positiveClassTokens.contains(tok) { weight += 20 }
            else if negativeClassTokens.contains(tok) && !stateTokenPrefixes.contains(where: { tok.hasPrefix($0) }) {
                weight -= 20
            }
        }
        return weight
    }

    private static let blockChildTagsForDivOrCell: Set<String> = [
        "p", "div", "article", "section", "table", "tr", "td", "th", "tbody", "thead", "tfoot",
        "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "dl", "blockquote", "figure",
        "header", "footer", "aside", "nav", "hr", "pre",
    ]

    private static func isTextHeavyDivOrCell(idx: Int, nodes: [DOMNode], isPruned: [Bool]) -> Bool {
        guard let tag = nodes[idx].tagName, (tag == "div" || tag == "td") else { return false }
        var visibleChars = 0
        for child in nodes[idx].children {
            if isPruned[child] { continue }
            switch nodes[child].kind {
            case .text(let s):
                visibleChars += s.trimmingCharacters(in: .whitespacesAndNewlines).count
            case .element(let childTag):
                if blockChildTagsForDivOrCell.contains(childTag) {
                    return false
                }
                if visibleChars < 25 {
                    visibleChars += directVisibleText(of: child, nodes: nodes, isPruned: isPruned, maxChars: 64).count
                }
            case .document:
                break
            }
        }
        return visibleChars >= 25
    }

    private static func directVisibleText(
        of idx: Int,
        nodes: [DOMNode],
        isPruned: [Bool],
        maxChars: Int = 8_192
    ) -> String {
        var out = ""
        out.reserveCapacity(min(256, maxChars))
        var stack: [Int] = [idx]
        while let cur = stack.popLast() {
            if isPruned[cur] { continue }
            switch nodes[cur].kind {
            case .text(let s):
                out.append(s)
                if out.count >= maxChars {
                    return collapseInlineWhitespace(String(out.prefix(maxChars))).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            case .element, .document:
                for child in nodes[cur].children.reversed() {
                    stack.append(child)
                }
            }
        }
        return collapseInlineWhitespace(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func findSemanticFallback(from rootIdx: Int, nodes: [DOMNode], isPruned: [Bool]) -> Int? {
        var mainFallback: Int? = nil
        var queue: [Int] = [rootIdx]
        var head = 0
        while head < queue.count {
            let cur = queue[head]
            head += 1
            if isPruned[cur] { continue }
            let node = nodes[cur]
            if let tag = node.tagName {
                if tag == "article" || node.attrs["itemprop"]?.lowercased() == "articlebody" {
                    return cur
                }
                if (tag == "main" || node.roleAttr == "main") && mainFallback == nil {
                    mainFallback = cur
                }
            }
            for child in node.children {
                queue.append(child)
            }
        }
        return mainFallback
    }

    private static func collectWinningRoots(
        winner: Int,
        scores: [Int: Double],
        winnerRawScore: Double,
        nodes: [DOMNode],
        stats: [NodeStats],
        isPruned: [Bool]
    ) -> [Int] {
        let parent = nodes[winner].parent
        guard parent >= 0 else { return [winner] }
        let winnerTag = nodes[winner].tagName
        // For newsletter `<td>` winners inside a `<tr>`, step up to sibling `<tr>`s in the layout table (`COR-4`, `Ponytail-M4`).
        if winnerTag == "td",
           nodes[parent].tagName == "tr",
           nodes[parent].parent >= 0 {
            let tableParent = nodes[parent].parent
            let threshold = max(0.5, winnerRawScore * 0.15)
            var qualifyingRows: [Int] = []
            for siblingRow in nodes[tableParent].children {
                guard !isPruned[siblingRow], nodes[siblingRow].tagName == "tr" else { continue }
                if siblingRow == parent {
                    qualifyingRows.append(siblingRow)
                    continue
                }
                guard stats[siblingRow].linkDensity < 0.45 else { continue }
                let rowScore = max(scores[siblingRow] ?? 0, nodes[siblingRow].children.compactMap({ scores[$0] }).max() ?? 0)
                if (rowScore >= threshold && stats[siblingRow].textChars >= 25)
                    || containsNonPrunedHeading(root: siblingRow, nodes: nodes, isPruned: isPruned) {
                    qualifyingRows.append(siblingRow)
                }
            }
            if !qualifyingRows.isEmpty { return qualifyingRows }
        }

        // Multi-section press releases / release notes: merge qualifying sibling `<section>`/`<div>` containers.
        if winnerTag == "section" || winnerTag == "div" {
            let threshold = max(2.0, winnerRawScore * 0.25)
            var result: [Int] = []
            for sibling in nodes[parent].children {
                guard !isPruned[sibling], nodes[sibling].tagName == winnerTag else { continue }
                if sibling == winner {
                    result.append(sibling)
                    continue
                }
                let sibScore = scores[sibling] ?? 0
                if sibScore >= threshold && stats[sibling].linkDensity < 0.45 {
                    result.append(sibling)
                }
            }
            if !result.isEmpty { return result }
        }

        return [winner]
    }

    private static func containsNonPrunedHeading(
        root: Int,
        nodes: [DOMNode],
        isPruned: [Bool]
    ) -> Bool {
        var stack: [Int] = nodes[root].children
        var visited = 0
        while let idx = stack.popLast(), visited < 128 {
            visited += 1
            if isPruned[idx] { continue }
            if let tag = nodes[idx].tagName {
                if tag == "h1" || tag == "h2" || tag == "h3" || tag == "h4" || tag == "h5" || tag == "h6" {
                    return true
                }
                if tag == "table" { continue }
            }
            for child in nodes[idx].children {
                stack.append(child)
            }
        }
        return false
    }

    // MARK: - Block Extraction & Inline Styled Emission (`COR-4`, `COR-8`)

    private static let headingTags: [String: Int] = [
        "h1": 1, "h2": 2, "h3": 3, "h4": 4, "h5": 5, "h6": 6,
    ]

    private static func extractBlocks(
        from root: Int,
        nodes: [DOMNode],
        isPruned: [Bool],
        into blocks: inout [ArticleContentBlock],
        firstH1: inout String?
    ) {
        // Explicit iterative DFS over block-level structure (depth <= 128).
        var stack: [Int] = [root]
        while let idx = stack.popLast() {
            if isPruned[idx] { continue }
            let node = nodes[idx]

            guard let tag = node.tagName else {
                continue
            }

            // Headings (`<h1>`–`<h6>`)
            if let level = headingTags[tag] {
                let text = WebTextSanitizer.sanitizeSingleLine(
                    extractInlinePlainText(from: idx, nodes: nodes, isPruned: isPruned),
                    maxCharacters: 180
                )
                guard !text.isEmpty else { continue }
                if level == 1 && firstH1 == nil {
                    firstH1 = text
                }
                blocks.append(.heading(level: level, title: text))
                continue
            }

            // Skip photo-credit `<figcaption>` noise (`COR-8`), but emit substantive direct caption prose.
            if tag == "figcaption" {
                let caption = extractInlinePlainText(from: idx, nodes: nodes, isPruned: isPruned)
                if looksLikePhotoCreditCaption(caption) {
                    continue
                }
                let hasParagraphChild = node.children.contains { nodes[$0].tagName == "p" }
                if !hasParagraphChild {
                    let cleanCaption = WebTextSanitizer.sanitize(collapseInlineWhitespace(caption))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if cleanCaption.count >= 25 {
                        blocks.append(.paragraph([StyledTextSegment(text: cleanCaption, isBold: false)]))
                    }
                    continue
                }
            }

            // Blockquote
            if tag == "blockquote" {
                let quoteText = WebTextSanitizer.sanitize(
                    collapseInlineWhitespace(extractInlinePlainText(from: idx, nodes: nodes, isPruned: isPruned))
                ).trimmingCharacters(in: .whitespacesAndNewlines)
                if !quoteText.isEmpty {
                    blocks.append(.quote(quoteText))
                }
                continue
            }

            // Lists (`<ul>`, `<ol>`)
            if tag == "ul" || tag == "ol" {
                var items: [String] = []
                collectListItems(from: idx, nodes: nodes, isPruned: isPruned, into: &items)
                if !items.isEmpty {
                    blocks.append(.bulletList(items))
                }
                continue
            }

            // Paragraphs (`<p>`) or text-only `<div>`/`<td>` containing `<br><br>` virtual paragraphs (`COR-4`).
            if tag == "p" || isTextHeavyDivOrCell(idx: idx, nodes: nodes, isPruned: isPruned) {
                let paragraphs = extractParagraphSegmentsSplitOnDoubleBR(
                    from: idx,
                    nodes: nodes,
                    isPruned: isPruned
                )
                for segs in paragraphs {
                    if !segs.isEmpty {
                        blocks.append(.paragraph(segs))
                    }
                }
                continue
            }

            for child in node.children.reversed() {
                stack.append(child)
            }
        }
    }

    private static func collectListItems(
        from listIdx: Int,
        nodes: [DOMNode],
        isPruned: [Bool],
        into items: inout [String]
    ) {
        for child in nodes[listIdx].children {
            guard !isPruned[child] else { continue }
            guard let tag = nodes[child].tagName else { continue }
            if tag == "li" {
                let raw = extractInlinePlainText(from: child, nodes: nodes, isPruned: isPruned)
                let cleaned = WebTextSanitizer.sanitize(collapseInlineWhitespace(raw))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    items.append(cleaned)
                }
            } else if tag == "ul" || tag == "ol" {
                collectListItems(from: child, nodes: nodes, isPruned: isPruned, into: &items)
            }
        }
    }

    private static func extractInlinePlainText(
        from root: Int,
        nodes: [DOMNode],
        isPruned: [Bool]
    ) -> String {
        let segs = collectInlineStyledSegments(from: root, nodes: nodes, isPruned: isPruned)
        var out = ""
        for s in segs { out.append(s.text) }
        return out
    }

    private static func extractParagraphSegmentsSplitOnDoubleBR(
        from root: Int,
        nodes: [DOMNode],
        isPruned: [Bool]
    ) -> [[StyledTextSegment]] {
        let flat = collectInlineStyledSegments(from: root, nodes: nodes, isPruned: isPruned)
        guard !flat.isEmpty else { return [] }

        // Split on `\n\n` markers emitted by consecutive `<br><br>` runs (`COR-4`).
        var paragraphs: [[StyledTextSegment]] = [[]]
        for seg in flat {
            if seg.text == "\n\n" {
                if !paragraphs[paragraphs.count - 1].isEmpty {
                    paragraphs.append([])
                }
                continue
            }
            if !seg.text.isEmpty {
                paragraphs[paragraphs.count - 1].append(seg)
            }
        }

        var result: [[StyledTextSegment]] = []
        for para in paragraphs {
            let trimmed = trimEdgeWhitespace(of: para)
            if !trimmed.isEmpty {
                result.append(trimmed)
            }
        }
        return result
    }

    private static func collectInlineStyledSegments(
        from root: Int,
        nodes: [DOMNode],
        isPruned: [Bool]
    ) -> [StyledTextSegment] {
        var result: [(text: String, isBold: Bool)] = []
        var pendingSpace = false
        var consecutiveBRs = 0

        func appendRun(_ raw: String, isBold: Bool) {
            let clean = WebTextSanitizer.sanitize(raw, allowNewlines: false)
            guard !clean.isEmpty else { return }
            let startsWithWS = clean.first?.isWhitespace == true
            let endsWithWS = clean.last?.isWhitespace == true
            let collapsed = collapseInlineWhitespace(clean).trimmingCharacters(in: .whitespaces)
            if collapsed.isEmpty {
                if !result.isEmpty { pendingSpace = true }
                return
            }

            if consecutiveBRs >= 2 {
                result.append((text: "\n\n", isBold: false))
                pendingSpace = false
            } else if consecutiveBRs == 1 {
                if !result.isEmpty {
                    result.append((text: "\n", isBold: false))
                }
                pendingSpace = false
            } else if (pendingSpace || startsWithWS) && !result.isEmpty && result.last?.text != "\n" && result.last?.text != "\n\n" {
                if let lastIdx = result.indices.last, result[lastIdx].isBold == isBold {
                    result[lastIdx].text.append(" ")
                } else {
                    result.append((text: " ", isBold: false))
                }
                pendingSpace = false
            }
            consecutiveBRs = 0

            if let lastIdx = result.indices.last, result[lastIdx].isBold == isBold && result[lastIdx].text != "\n" && result[lastIdx].text != "\n\n" {
                result[lastIdx].text.append(collapsed)
            } else {
                result.append((text: collapsed, isBold: isBold))
            }
            if endsWithWS {
                pendingSpace = true
            }
        }

        // Iterative walk maintaining bold depth.
        var stack: [(idx: Int, bold: Bool)] = [(root, false)]
        while let item = stack.popLast() {
            if isPruned[item.idx] { continue }
            let node = nodes[item.idx]
            switch node.kind {
            case .text(let s):
                appendRun(s, isBold: item.bold)
            case .element(let tag):
                if tag == "br" {
                    consecutiveBRs += 1
                    continue
                }
                // Strip inline `<sup>` footnote citations like `[1]`, `[a]`, `[citation needed]` (`COR-1`, `SEC-M3`).
                if tag == "sup" {
                    let supText = directVisibleText(of: item.idx, nodes: nodes, isPruned: isPruned, maxChars: 64)
                    if looksLikeFootnoteCitation(supText) {
                        continue
                    }
                }
                let nextBold = item.bold || tag == "strong" || tag == "b"
                for child in node.children.reversed() {
                    stack.append((child, nextBold))
                }
            case .document:
                break
            }
        }

        return result.map { StyledTextSegment(text: $0.text, isBold: $0.isBold) }
    }

    private static func trimEdgeWhitespace(of segments: [StyledTextSegment]) -> [StyledTextSegment] {
        var mutable = segments
        while let first = mutable.first {
            let trimmed = first.text.drop(while: { $0.isWhitespace || $0.isNewline })
            if trimmed.isEmpty {
                mutable.removeFirst()
            } else {
                mutable[0] = StyledTextSegment(text: String(trimmed), isBold: first.isBold)
                break
            }
        }
        while let last = mutable.last {
            let trimmed = String(last.text.reversed().drop(while: { $0.isWhitespace || $0.isNewline }).reversed())
            if trimmed.isEmpty {
                mutable.removeLast()
            } else {
                mutable[mutable.count - 1] = StyledTextSegment(text: trimmed, isBold: last.isBold)
                break
            }
        }
        return mutable
    }

    // MARK: - Boilerplate, Paywall, Bot & Footnote Classifiers

    private static func looksLikeBotChallenge(title: String, bodyTextPreview: String) -> Bool {
        let lowerTitle = title.lowercased()
        let lowerBody = bodyTextPreview.lowercased()
        if lowerTitle.contains("just a moment") || lowerTitle.contains("attention required! | cloudflare") {
            return true
        }
        if lowerBody.contains("enable javascript and cookies to continue")
            || lowerBody.contains("checking if the site connection is secure")
            || lowerBody.contains("cf-browser-verification") {
            return true
        }
        return false
    }

    private static func containsPaywallGateCopy(_ bodyTextSample: String) -> Bool {
        let lower = bodyTextSample.lowercased()
        let phrases = [
            "this post is for paid subscribers",
            "subscribe to continue reading",
            "subscribe to read the full",
            "member-only story",
            "already a subscriber? sign in",
            "sign in to continue reading",
            "unlock this article",
            "you have reached your limit of free articles",
        ]
        return phrases.contains { lower.contains($0) }
    }

    private static func looksLikeFootnoteCitation(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 24 else { return false }
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            return true
        }
        if trimmed.allSatisfy({ $0.isNumber }) && trimmed.count <= 4 {
            return true
        }
        return false
    }

    private static func looksLikePhotoCreditCaption(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 140 else { return false }
        let lower = trimmed.lowercased()
        let creditTokens = [
            "photo by", "image by", "credit:", "image:", "getty images",
            "unsplash", "shutterstock", "reuters", "associated press", "via getty",
        ]
        return creditTokens.contains { lower.contains($0) }
    }

    private static func trimTrailingBoilerplateBlocks(_ blocks: [ArticleContentBlock]) -> [ArticleContentBlock] {
        var result = blocks
        let exactBoilerplate: Set<String> = [
            "share", "share this", "share this article", "share this post",
            "subscribe", "subscribe now", "sign up", "sign up for our newsletter",
            "read more", "read next", "related articles", "advertisement",
            "unsubscribe", "view in browser", "follow us",
        ]
        while let last = result.last {
            let text: String
            switch last {
            case .paragraph(let segs):
                text = segs.map(\.text).joined()
            case .heading(_, let title):
                text = title
            case .bulletList, .quote:
                return result
            }
            let normalized = text.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: ".:!→»"))
                .lowercased()
            if exactBoilerplate.contains(normalized) {
                result.removeLast()
            } else {
                break
            }
        }
        return result
    }

    private static func stripRawHTMLScriptAndStyle(_ input: String) -> String {
        let bytes = Array(input.utf8)
        let n = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity(n)
        var i = 0
        var inInlineCode = false
        var inCodeFence = false
        // Memoize EOF misses so repeated unclosed `<script>` or unterminated `<script ` cannot trigger O(n^2) scans (`SEC-NEW-B1`).
        var missingClosingTags: Set<String> = []
        var hasNoClosingAngleBracket = false

        while i < n {
            // Respect Markdown fenced code blocks (```) and inline backticks (`<script>`).
            if bytes[i] == 0x60 /* '`' */ {
                if !inInlineCode && i + 2 < n && bytes[i + 1] == 0x60 && bytes[i + 2] == 0x60 {
                    inCodeFence.toggle()
                    out.append(0x60); out.append(0x60); out.append(0x60)
                    i += 3
                    continue
                }
                if !inCodeFence {
                    inInlineCode.toggle()
                }
                out.append(0x60)
                i += 1
                continue
            }
            if bytes[i] == 0x0A {
                inInlineCode = false
            }

            if !inCodeFence && !inInlineCode && !hasNoClosingAngleBracket && bytes[i] == 0x3C /* '<' */ {
                if let tag = matchRawTagOpener(
                    bytes: bytes,
                    at: i,
                    names: ["script", "style"],
                    hasNoClosingAngleBracket: &hasNoClosingAngleBracket
                ) {
                    if tag.selfClosing || missingClosingTags.contains(tag.name) {
                        i = tag.afterOpenOffset
                        continue
                    }
                    if let closePos = findRawTextClosingTag(bytes: bytes, from: tag.afterOpenOffset, tagName: tag.name) {
                        i = closePos.afterCloseOffset
                        continue
                    } else {
                        missingClosingTags.insert(tag.name)
                        i = tag.afterOpenOffset
                        continue
                    }
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func matchRawTagOpener(
        bytes: [UInt8],
        at start: Int,
        names: [String],
        hasNoClosingAngleBracket: inout Bool
    ) -> (name: String, afterOpenOffset: Int, selfClosing: Bool)? {
        let n = bytes.count
        for name in names {
            let target = Array(name.utf8)
            guard start + 1 + target.count < n else { continue }
            var matched = true
            for k in 0..<target.count {
                let b = bytes[start + 1 + k]
                let lower = (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
                if lower != target[k] { matched = false; break }
            }
            if matched {
                let after = start + 1 + target.count
                if bytes[after] == 0x3E || isASCIIWhitespace(bytes[after]) || bytes[after] == 0x2F {
                    var j = after
                    while j < n && bytes[j] != 0x3E { j += 1 }
                    guard j < n else {
                        hasNoClosingAngleBracket = true
                        return nil
                    }
                    let selfClosing = j > after && bytes[j - 1] == 0x2F
                    return (name, j + 1, selfClosing)
                }
            }
        }
        return nil
    }

    // MARK: - Single-Pass HTML5 Entity Decoder (`COR-3`, `SEC-5`)

    /// HTML5 §13.2.5.73 Windows-1252 numeric reference remapping table for `0x80...0x9F`.
    private static let windows1252RemapTable: [UInt32: UInt32] = [
        0x80: 0x20AC, 0x82: 0x201A, 0x83: 0x0192, 0x84: 0x201E, 0x85: 0x2026,
        0x86: 0x2020, 0x87: 0x2021, 0x88: 0x02C6, 0x89: 0x2030, 0x8A: 0x0160,
        0x8B: 0x2039, 0x8C: 0x0152, 0x8E: 0x017D, 0x91: 0x2018, 0x92: 0x2019,
        0x93: 0x201C, 0x94: 0x201D, 0x95: 0x2022, 0x96: 0x2013, 0x97: 0x2014,
        0x98: 0x02DC, 0x99: 0x2122, 0x9A: 0x0161, 0x9B: 0x203A, 0x9C: 0x0153,
        0x9E: 0x017E, 0x9F: 0x0178,
    ]

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "nbsp": " ", "ensp": " ", "emsp": " ", "thinsp": " ", "shy": "",
        "mdash": "—", "ndash": "–", "hellip": "…",
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”",
        "laquo": "«", "raquo": "»", "lsaquo": "‹", "rsaquo": "›",
        "bull": "•", "middot": "·", "copy": "©", "reg": "®", "trade": "™",
        "times": "×", "divide": "÷", "plusmn": "±", "deg": "°", "sect": "§",
        "para": "¶", "euro": "€", "pound": "£", "yen": "¥", "cent": "¢",
        "frac12": "½", "frac14": "¼", "frac34": "¾",
        "larr": "←", "rarr": "→", "uarr": "↑", "darr": "↓",
        "agrave": "à", "aacute": "á", "acirc": "â", "atilde": "ã", "auml": "ä", "aring": "å", "aelig": "æ",
        "ccedil": "ç", "egrave": "è", "eacute": "é", "ecirc": "ê", "euml": "ë",
        "igrave": "ì", "iacute": "í", "icirc": "î", "iuml": "ï", "ntilde": "ñ",
        "ograve": "ò", "oacute": "ó", "ocirc": "ô", "otilde": "õ", "ouml": "ö", "oslash": "ø",
        "ugrave": "ù", "uacute": "ú", "ucirc": "û", "uuml": "ü", "yacute": "ý", "yuml": "ÿ", "szlig": "ß",
        "Agrave": "À", "Aacute": "Á", "Acirc": "Â", "Atilde": "Ã", "Auml": "Ä", "Aring": "Å", "AElig": "Æ",
        "Ccedil": "Ç", "Egrave": "È", "Eacute": "É", "Ecirc": "Ê", "Euml": "Ë",
        "Igrave": "Ì", "Iacute": "Í", "Icirc": "Î", "Iuml": "Ï", "Ntilde": "Ñ",
        "Ograve": "Ò", "Oacute": "Ó", "Ocirc": "Ô", "Otilde": "Õ", "Ouml": "Ö", "Oslash": "Ø",
        "Ugrave": "Ù", "Uacute": "Ú", "Ucirc": "Û", "Uuml": "Ü", "Yacute": "Ý",
    ]

    static func decodeHTMLEntities(_ input: String) -> String {
        guard input.contains("&") else { return input }
        let bytes = Array(input.utf8)
        let n = bytes.count
        var out: [UInt8] = []
        out.reserveCapacity(n)
        var i = 0

        while i < n {
            if bytes[i] == 0x26 /* '&' */ {
                // Bounded lookahead <= 32 bytes for `;` (eliminates O(n²) scans on `&`-heavy text).
                let limit = min(n, i + 1 + maxEntityLookaheadBytes)
                var semi: Int? = nil
                var j = i + 1
                while j < limit {
                    let b = bytes[j]
                    if b == 0x3B /* ';' */ {
                        semi = j
                        break
                    }
                    if b == 0x26 || b == 0x3C || isASCIIWhitespace(b) {
                        break
                    }
                    j += 1
                }

                if let semiIdx = semi, semiIdx > i + 1 {
                    let token = String(decoding: bytes[(i + 1)..<semiIdx], as: UTF8.self)
                    if let replacement = resolveEntity(token) {
                        out.append(contentsOf: replacement.utf8)
                        i = semiIdx + 1
                        continue
                    }
                }
            }
            out.append(bytes[i])
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func resolveEntity(_ token: String) -> String? {
        if token.hasPrefix("#") {
            let rest = token.dropFirst()
            let codePoint: UInt32?
            if rest.hasPrefix("x") || rest.hasPrefix("X") {
                codePoint = UInt32(rest.dropFirst(), radix: 16)
            } else {
                codePoint = UInt32(rest, radix: 10)
            }
            guard var cp = codePoint else { return nil }
            // Strip NUL (`\0`) and map invalid/surrogate codepoints safely (`COR-3`).
            if cp == 0 { return "" }
            if let mapped = windows1252RemapTable[cp] {
                cp = mapped
            }
            if cp == 0x00AD { return "" } // soft hyphen
            if (cp >= 0xD800 && cp <= 0xDFFF) || cp > 0x10FFFF {
                return "\u{FFFD}"
            }
            guard let scalar = Unicode.Scalar(cp) else { return "\u{FFFD}" }
            return String(scalar)
        }

        if let exact = namedEntities[token] {
            return exact
        }
        return namedEntities[token.lowercased()]
    }

    // MARK: - Low-Level ASCII & Whitespace Utilities

    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C
    }

    private static func isASCIIAlpha(_ b: UInt8) -> Bool {
        (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
    }

    private static func isASCIIAlphaNumOrHyphen(_ b: UInt8) -> Bool {
        isASCIIAlpha(b) || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x3A
    }

    private static func asciiLowercasedString(_ slice: ArraySlice<UInt8>) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(slice.count)
        for b in slice {
            out.append((b >= 0x41 && b <= 0x5A) ? (b + 32) : b)
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func asciiSliceEquals(_ bytes: [UInt8], start: Int, literal: String) -> Bool {
        let target = Array(literal.utf8)
        guard start + target.count <= bytes.count else { return false }
        for k in 0..<target.count {
            if bytes[start + k] != target[k] { return false }
        }
        return true
    }

    private static func collapseInlineWhitespace(_ input: String) -> String {
        var out = ""
        out.reserveCapacity(input.count)
        var inWS = false
        for scalar in input.unicodeScalars {
            if scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar == "\u{00A0}" {
                if !inWS {
                    out.append(" ")
                    inWS = true
                }
            } else {
                out.unicodeScalars.append(scalar)
                inWS = false
            }
        }
        return out
    }

    private static func titlesMatch(_ a: String, _ b: String) -> Bool {
        let normA = a.lowercased().filter { $0.isLetter || $0.isNumber }
        let normB = b.lowercased().filter { $0.isLetter || $0.isNumber }
        guard !normA.isEmpty, !normB.isEmpty else { return false }
        return normA == normB
    }

    private static func countWords(_ text: String) -> Int {
        Int(ceil(TalkingPointsParser.effectiveWordCount(for: text)))
    }
}
