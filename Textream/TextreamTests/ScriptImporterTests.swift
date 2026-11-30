//
//  ScriptImporterTests.swift
//  TextreamTests
//
//  Unit tests for unified multi-format script import (.txt, .md, .docx, .rtf,
//  .pptx, .key), hardened ZIP / XML security guards, and Keynote IWA parsing.
//

import Foundation
import XCTest
import zlib
@testable import Textream

final class ScriptImporterTests: XCTestCase {

    // MARK: - Plain Text (.txt)

    func testPlainTextImportNormalizesNewlinesAndBOM() throws {
        let bom = Data([0xEF, 0xBB, 0xBF])
        let body = Data("Line one\r\nLine two\rLine three".utf8)
        let doc = try ScriptImporter.parsePlainText(data: bom + body, fallbackTitle: "Notes")
        XCTAssertEqual(doc.title, "Notes")
        XCTAssertEqual(doc.format, .plainText)
        XCTAssertEqual(doc.pages, ["Line one\nLine two\nLine three"])
        XCTAssertEqual(doc.pageTitles, ["Notes"])
    }

    func testPlainTextEmptyDocumentThrows() {
        XCTAssertThrowsError(try ScriptImporter.parsePlainText(data: Data("   \n\t  ".utf8))) { error in
            XCTAssertEqual(error as? ScriptImportError, .emptyDocument)
        }
    }

    // MARK: - Markdown (.md)

    func testMarkdownDefaultH1SplitPreservesH2InlineAndExtractsFrontmatterTitle() throws {
        let md = """
        ---
        title: Launch Keynote
        author: Studio
        ---

        <!-- hidden production comment -->

        # Intro to C# #
        Welcome **creators** and __filmmakers__! Visit [our site](https://example.com) [smile].

        ## Sub-Chapter Beat
        Keep `snake_case_identifier` intact and keep \\*escaped\\* stars.

        ```swift
        let ignoredCodeFence = true
        ```

        # Wrap Up
        Thanks for watching!
        """

        let doc = try ScriptImporter.parseMarkdown(
            md,
            fallbackTitle: "fallback",
            options: ScriptImportOptions(splitMarkdownHeadings: true, headingSplitLevel: .h1Only, preserveBoldEmphasis: true)
        )

        XCTAssertEqual(doc.title, "Launch Keynote")
        XCTAssertEqual(doc.format, .markdown)
        XCTAssertEqual(doc.pages.count, 2)
        XCTAssertEqual(doc.pageTitles, ["Intro to C#", "Wrap Up"])
        XCTAssertTrue(doc.pages[0].contains("**creators**"))
        XCTAssertTrue(doc.pages[0].contains("**filmmakers**"))
        XCTAssertTrue(doc.pages[0].contains("our site"))
        XCTAssertFalse(doc.pages[0].contains("https://example.com"))
        XCTAssertTrue(doc.pages[0].contains("[smile]"))
        XCTAssertTrue(doc.pages[0].contains("# Sub-Chapter Beat"))
        XCTAssertTrue(doc.pages[0].contains("snake_case_identifier"))
        XCTAssertFalse(doc.pages[0].contains("ignoredCodeFence"))
        XCTAssertFalse(doc.pages[0].contains("hidden production comment"))
        XCTAssertTrue(doc.pages[1].contains("Thanks for watching!"))
    }

    func testMarkdownH1AndH2SplitCreatesPagePerHeading() throws {
        let md = """
        # Act One
        Opening hook.

        ## Scene Two
        Rising action.

        # Act Two
        Final call to action.
        """

        let doc = try ScriptImporter.parseMarkdown(
            md,
            fallbackTitle: "Episode",
            options: ScriptImportOptions(splitMarkdownHeadings: true, headingSplitLevel: .h1AndH2, preserveBoldEmphasis: true)
        )
        XCTAssertEqual(doc.pages.count, 3)
        XCTAssertEqual(doc.pageTitles, ["Act One", "Scene Two", "Act Two"])
    }

    func testMarkdownUnsplitKeepsSinglePageWithInlineChapterHeaders() throws {
        let md = """
        # Opening
        Hello world.

        # Closing
        Goodbye world.
        """
        let doc = try ScriptImporter.parseMarkdown(
            md,
            fallbackTitle: "SinglePage",
            options: ScriptImportOptions(splitMarkdownHeadings: false, headingSplitLevel: .h1Only, preserveBoldEmphasis: true)
        )
        XCTAssertEqual(doc.pages.count, 1)
        XCTAssertTrue(doc.pages[0].contains("# Opening"))
        XCTAssertTrue(doc.pages[0].contains("# Closing"))
    }

    // MARK: - Word (.docx)

    func testDOCXImportExtractsStylesHeadingsBoldCoalescingAndSkipsTrackedDeletions() throws {
        let stylesXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:style w:type="paragraph" w:styleId="Heading1">
            <w:name w:val="heading 1"/>
            <w:pPr><w:outlineLvl w:val="0"/></w:pPr>
          </w:style>
          <w:style w:type="paragraph" w:styleId="CustomChapter">
            <w:name w:val="Custom Chapter"/>
            <w:basedOn w:val="Heading1"/>
          </w:style>
        </w:styles>
        """

        let documentXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"
                    xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006">
          <w:body>
            <w:p>
              <w:pPr><w:pStyle w:val="CustomChapter"/></w:pPr>
              <w:r><w:t>Hook</w:t></w:r>
            </w:p>
            <w:p>
              <w:r><w:t xml:space="preserve">Speak </w:t></w:r>
              <w:r><w:rPr><w:b/></w:rPr><w:t>very</w:t></w:r>
              <w:r><w:t xml:space="preserve"> </w:t></w:r>
              <w:r><w:rPr><w:b/></w:rPr><w:t>clearly</w:t></w:r>
              <w:del><w:r><w:delText>DELETED</w:delText></w:r></w:del>
              <w:r><w:instrText>MERGEFIELD SECRET</w:instrText></w:r>
              <w:r><w:rPr><w:b w:val="0"/></w:rPr><w:t> today.</w:t></w:r>
            </w:p>
            <w:p>
              <w:pPr><w:pStyle w:val="Heading1"/></w:pPr>
              <w:r><w:t>Outro</w:t></w:r>
            </w:p>
            <w:p>
              <w:r><w:t>Subscribe now.</w:t></w:r>
            </w:p>
          </w:body>
        </w:document>
        """

        let zipData = Self.makeZipArchive([
            ("word/styles.xml", Data(stylesXML.utf8)),
            ("word/document.xml", Data(documentXML.utf8))
        ])
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test-\(UUID().uuidString).docx")
        try zipData.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let doc = try ScriptImporter.parseDOCX(
            fromURL: tempURL,
            fallbackTitle: "Client Brief",
            options: ScriptImportOptions(splitMarkdownHeadings: true, headingSplitLevel: .h1Only, preserveBoldEmphasis: true)
        )

        XCTAssertEqual(doc.format, .docx)
        XCTAssertEqual(doc.pages.count, 2)
        XCTAssertEqual(doc.pageTitles, ["Hook", "Outro"])
        XCTAssertTrue(doc.pages[0].contains("**very clearly**"))
        XCTAssertFalse(doc.pages[0].contains("DELETED"))
        XCTAssertFalse(doc.pages[0].contains("MERGEFIELD"))
        XCTAssertTrue(doc.pages[1].contains("Subscribe now."))
    }

    func testDOCXRejectsXXEDTDEntities() throws {
        let maliciousXML = """
        <?xml version="1.0"?>
        <!DOCTYPE foo [ <!ENTITY xxe SYSTEM "file:///etc/passwd"> ]>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body><w:p><w:r><w:t>&xxe;</w:t></w:r></w:p></w:body>
        </w:document>
        """
        let zipData = Self.makeZipArchive([("word/document.xml", Data(maliciousXML.utf8))])
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("xxe-\(UUID().uuidString).docx")
        try zipData.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        XCTAssertThrowsError(try ScriptImporter.parseDOCX(fromURL: tempURL, fallbackTitle: "Malicious"))
    }

    // MARK: - Rich Text (.rtf)

    @MainActor
    func testRTFImportPreservesBoldEmphasisAndRejectsInvalidHeader() async throws {
        let rtf = #"{\rtf1\ansi{\fonttbl\f0 Helvetica;}\f0\fs24 Hello \b bold\b0  creator!}"#
        let doc = try await ScriptImporter.parseRTF(
            data: Data(rtf.utf8),
            fallbackTitle: "Draft",
            options: ScriptImportOptions(preserveBoldEmphasis: true)
        )
        XCTAssertEqual(doc.format, .rtf)
        XCTAssertEqual(doc.pages.count, 1)
        XCTAssertTrue(doc.pages[0].contains("**bold**"))
        XCTAssertTrue(doc.pages[0].contains("Hello"))

        do {
            _ = try await ScriptImporter.parseRTF(data: Data("Not an RTF file".utf8), fallbackTitle: "Bad")
            XCTFail("Expected invalid RTF header to throw")
        } catch {
            // Expected ScriptImportError
        }
    }

    // MARK: - PowerPoint (.pptx)

    func testPPTXImportPairsSlideTitlesAndNotesInPresentationOrder() throws {
        let presXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main"
                        xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <p:sldIdLst>
            <p:sldId id="256" r:id="rId2"/>
            <p:sldId id="257" r:id="rId1"/>
          </p:sldIdLst>
        </p:presentation>
        """
        let presRels = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" Target="slides/slide2.xml"/>
          <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" Target="slides/slide1.xml"/>
        </Relationships>
        """
        let slide1XML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
          <p:cSld><p:spTree><p:sp><p:nvSpPr><p:nvPr><p:ph type="title"/></p:nvPr></p:nvSpPr><p:txBody><a:p><a:r><a:t>Opening Deck</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld>
        </p:sld>
        """
        let slide1Rels = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rIdN1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/notesSlide" Target="../notesSlides/notesSlide1.xml"/>
        </Relationships>
        """
        let slide2XML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
          <p:cSld><p:spTree><p:sp><p:nvSpPr><p:nvPr><p:ph type="title"/></p:nvPr></p:nvSpPr><p:txBody><a:p><a:r><a:t>Metrics Slide</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld>
        </p:sld>
        """
        let slide2Rels = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rIdN2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/notesSlide" Target="../notesSlides/notesSlide2.xml"/>
        </Relationships>
        """
        let notes1XML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <p:notes xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
          <p:cSld><p:spTree><p:sp><p:nvSpPr><p:nvPr><p:ph type="body"/></p:nvPr></p:nvSpPr><p:txBody><a:p><a:r><a:t>Welcome to the keynote!</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld>
        </p:notes>
        """
        let notes2XML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <p:notes xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
          <p:cSld><p:spTree><p:sp><p:nvSpPr><p:nvPr><p:ph type="body"/></p:nvPr></p:nvSpPr><p:txBody><a:p><a:r><a:t>Revenue grew 40 percent.</a:t></a:r></a:p></p:txBody></p:sp></p:spTree></p:cSld>
        </p:notes>
        """

        let zipData = Self.makeZipArchive([
            ("ppt/presentation.xml", Data(presXML.utf8)),
            ("ppt/_rels/presentation.xml.rels", Data(presRels.utf8)),
            ("ppt/slides/slide1.xml", Data(slide1XML.utf8)),
            ("ppt/slides/_rels/slide1.xml.rels", Data(slide1Rels.utf8)),
            ("ppt/slides/slide2.xml", Data(slide2XML.utf8)),
            ("ppt/slides/_rels/slide2.xml.rels", Data(slide2Rels.utf8)),
            ("ppt/notesSlides/notesSlide1.xml", Data(notes1XML.utf8)),
            ("ppt/notesSlides/notesSlide2.xml", Data(notes2XML.utf8))
        ])
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("deck-\(UUID().uuidString).pptx")
        try zipData.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let doc = try ScriptImporter.parsePPTX(fromURL: tempURL, fallbackTitle: "Keynote")
        XCTAssertEqual(doc.pages, ["Welcome to the keynote!", "Revenue grew 40 percent."])
        XCTAssertEqual(doc.pageTitles, ["Opening Deck", "Metrics Slide"])
        XCTAssertEqual(doc.suggestedPresetID, .keynoteLive)
    }

    // MARK: - Keynote (.key / IWA + Snappy)

    func testKeynoteIWAExtractsVisibleSlideNotesAndSkipsHiddenSlides() throws {
        // Build minimal valid iWork IWA stream:
        // Document(1) -> Show(2) -> embedded SlideTree -> [SlideNode(10, visible), SlideNode(20, hidden)]
        // SlideNode(10) -> Slide(11) -> Note(12) -> Storage(13, "Visible presenter note.")
        // SlideNode(20, isHidden=1) -> Slide(21) -> Note(22) -> Storage(23, "Hidden slide note.")
        let storage13 = Self.encodeIWAObject(id: 13, type: 2001, payload: Self.pbString(field: 3, "Visible presenter note."))
        let note12 = Self.encodeIWAObject(id: 12, type: 15, payload: Self.pbRef(field: 1, targetID: 13))
        let slide11 = Self.encodeIWAObject(id: 11, type: 5, payload: Self.pbRef(field: 27, targetID: 12))
        let slideNode10 = Self.encodeIWAObject(id: 10, type: 4, payload: Self.pbRef(field: 17, targetID: 11))

        let storage23 = Self.encodeIWAObject(id: 23, type: 2001, payload: Self.pbString(field: 3, "Hidden slide note."))
        let note22 = Self.encodeIWAObject(id: 22, type: 15, payload: Self.pbRef(field: 1, targetID: 23))
        let slide21 = Self.encodeIWAObject(id: 21, type: 5, payload: Self.pbRef(field: 27, targetID: 22))
        var node20Payload = Self.pbRef(field: 17, targetID: 21)
        node20Payload.append(Self.pbVarint(field: 4, value: 1)) // isHidden = true
        let slideNode20 = Self.encodeIWAObject(id: 20, type: 4, payload: node20Payload)

        var rootSlideNodePayload = Self.pbRef(field: 1, targetID: 10)
        rootSlideNodePayload.append(Self.pbRef(field: 1, targetID: 20))
        let rootSlideNode = Self.encodeIWAObject(id: 3, type: 4, payload: rootSlideNodePayload)

        let slideTreeBytes = Self.pbRef(field: 1, targetID: 3)
        let showPayload = Self.pbBytes(field: 2, slideTreeBytes)
        let showObj = Self.encodeIWAObject(id: 2, type: 2, payload: showPayload)
        let docObj = Self.encodeIWAObject(id: 1, type: 1, payload: Self.pbRef(field: 2, targetID: 2))

        var rawStream = Data()
        for chunk in [docObj, showObj, rootSlideNode, slideNode10, slide11, note12, storage13, slideNode20, slide21, note22, storage23] {
            rawStream.append(chunk)
        }
        let iwaData = Self.wrapIWASnappyFrame(uncompressed: rawStream)

        let zipData = Self.makeZipArchive([("Index/Document.iwa", iwaData)])
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("slides-\(UUID().uuidString).key")
        try zipData.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let extracted = try KeynoteIWAReader.extractPresenterNotes(from: tempURL)
        XCTAssertEqual(extracted.count, 1)
        XCTAssertEqual(extracted[0].notes, "Visible presenter note.")
    }

    func testKeynoteEncryptedAndLegacyFilesThrowExpectedErrors() throws {
        let encryptedZip = Self.makeZipArchive([("Index/EncryptionKey", Data([1, 2, 3, 4]))])
        let encryptedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("enc-\(UUID().uuidString).key")
        try encryptedZip.write(to: encryptedURL)
        defer { try? FileManager.default.removeItem(at: encryptedURL) }

        XCTAssertThrowsError(try KeynoteIWAReader.extractPresenterNotes(from: encryptedURL)) { error in
            XCTAssertEqual(error as? ScriptImportError, .encryptedArchive)
        }

        let legacyZip = Self.makeZipArchive([("index.apxl", Data("<key:presentation/>".utf8))])
        let legacyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-\(UUID().uuidString).key")
        try legacyZip.write(to: legacyURL)
        defer { try? FileManager.default.removeItem(at: legacyURL) }

        XCTAssertThrowsError(try KeynoteIWAReader.extractPresenterNotes(from: legacyURL)) { error in
            XCTAssertEqual(error as? ScriptImportError, .unsupportedLegacyFormat)
        }
    }

    // MARK: - ArchiveZipReader Security & Sanitization

    func testArchiveZipReaderSanitizesWindowsPathsAndBlocksTraversal() {
        XCTAssertEqual(
            PPTXZipReader.sanitizedEntryPath("ppt\\notesSlides\\notesSlide1.xml"),
            "ppt/notesSlides/notesSlide1.xml"
        )
        XCTAssertEqual(ArchiveZipReader.sanitizedEntryPath("./word/document.xml"), "word/document.xml")
        XCTAssertNil(ArchiveZipReader.sanitizedEntryPath("../etc/passwd"))
        XCTAssertNil(ArchiveZipReader.sanitizedEntryPath("/absolute/path"))
    }

    // MARK: - Minimal Test Archive & IWA Builders

    private static func makeZipArchive(_ entries: [(String, Data)]) -> Data {
        var archive = Data()
        var centralDirectory = Data()
        var entryCount: UInt16 = 0

        for (name, payload) in entries {
            let nameData = Data(name.utf8)
            let localOffset = UInt32(archive.count)
            let crc = payload.withUnsafeBytes { ptr -> UInt32 in
                let base = ptr.bindMemory(to: Bytef.self).baseAddress
                return UInt32(crc32(0, base, uInt(payload.count)))
            }

            // Local file header (stored, method 0)
            archive.appendLE32(0x04034B50)
            archive.appendLE16(20) // version needed
            archive.appendLE16(0)  // flags
            archive.appendLE16(0)  // method = stored
            archive.appendLE16(0)  // mod time
            archive.appendLE16(0)  // mod date
            archive.appendLE32(crc)
            archive.appendLE32(UInt32(payload.count))
            archive.appendLE32(UInt32(payload.count))
            archive.appendLE16(UInt16(nameData.count))
            archive.appendLE16(0)  // extra len
            archive.append(nameData)
            archive.append(payload)

            // Central directory header
            centralDirectory.appendLE32(0x02014B50)
            centralDirectory.appendLE16(20)
            centralDirectory.appendLE16(20)
            centralDirectory.appendLE16(0)
            centralDirectory.appendLE16(0)
            centralDirectory.appendLE16(0)
            centralDirectory.appendLE16(0)
            centralDirectory.appendLE32(crc)
            centralDirectory.appendLE32(UInt32(payload.count))
            centralDirectory.appendLE32(UInt32(payload.count))
            centralDirectory.appendLE16(UInt16(nameData.count))
            centralDirectory.appendLE16(0)
            centralDirectory.appendLE16(0)
            centralDirectory.appendLE16(0)
            centralDirectory.appendLE16(0)
            centralDirectory.appendLE32(0)
            centralDirectory.appendLE32(localOffset)
            centralDirectory.append(nameData)
            entryCount += 1
        }

        let cdOffset = UInt32(archive.count)
        archive.append(centralDirectory)

        // End of central directory
        archive.appendLE32(0x06054B50)
        archive.appendLE16(0)
        archive.appendLE16(0)
        archive.appendLE16(entryCount)
        archive.appendLE16(entryCount)
        archive.appendLE32(UInt32(centralDirectory.count))
        archive.appendLE32(cdOffset)
        archive.appendLE16(0)
        return archive
    }

    private static func pbVarintRaw(_ value: UInt64) -> Data {
        var data = Data()
        var v = value
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            data.append(byte)
        } while v != 0
        return data
    }

    private static func pbVarint(field: UInt64, value: UInt64) -> Data {
        pbVarintRaw((field << 3) | 0) + pbVarintRaw(value)
    }

    private static func pbBytes(field: UInt64, _ bytes: Data) -> Data {
        pbVarintRaw((field << 3) | 2) + pbVarintRaw(UInt64(bytes.count)) + bytes
    }

    private static func pbString(field: UInt64, _ string: String) -> Data {
        pbBytes(field: field, Data(string.utf8))
    }

    private static func pbRef(field: UInt64, targetID: UInt64) -> Data {
        pbBytes(field: field, pbVarint(field: 1, value: targetID))
    }

    private static func encodeIWAObject(id: UInt64, type: UInt64, payload: Data) -> Data {
        let messageInfo = pbVarint(field: 1, value: type) + pbVarint(field: 3, value: UInt64(payload.count))
        let archiveInfo = pbVarint(field: 1, value: id) + pbBytes(field: 2, messageInfo)
        return pbVarintRaw(UInt64(archiveInfo.count)) + archiveInfo + payload
    }

    private static func wrapIWASnappyFrame(uncompressed: Data) -> Data {
        // Build valid Snappy raw block using pure literal chunks (<= 60 bytes each)
        var snappy = pbVarintRaw(UInt64(uncompressed.count))
        var offset = 0
        while offset < uncompressed.count {
            let chunkLen = min(60, uncompressed.count - offset)
            snappy.append(UInt8((chunkLen - 1) << 2))
            snappy.append(uncompressed[offset..<(offset + chunkLen)])
            offset += chunkLen
        }
        // IWA frame: 0x00 + 3-byte LE length + snappy payload
        var frame = Data([0x00])
        let len = snappy.count
        frame.append(UInt8(len & 0xFF))
        frame.append(UInt8((len >> 8) & 0xFF))
        frame.append(UInt8((len >> 16) & 0xFF))
        frame.append(snappy)
        return frame
    }
}

private extension Data {
    mutating func appendLE16(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendLE32(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }
}
