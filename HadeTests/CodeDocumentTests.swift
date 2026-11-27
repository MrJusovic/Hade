//
//  CodeDocumentTests.swift
//  HadeTests
//
//  Yanıt görüntüleyicinin katlama, eşleme, arama ve dil algılama mantığı.
//

import Testing
import AppKit
@testable import Hade

@MainActor
struct CodeDocumentTests {
    private let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    private func response(_ body: String, contentType: String?) -> ResponseResult {
        ResponseResult(
            statusCode: 200,
            statusText: "OK",
            headers: contentType.map { [("content-type", $0)] } ?? [],
            body: Data(body.utf8),
            durationMs: 1,
            finalURL: ""
        )
    }

    // MARK: JSON

    @Test func jsonFoldsKeepOutermostRegionPerLine() {
        let text = """
        {
          "a": [
            1,
            2
          ],
          "b": { "c": 1 }
        }
        """
        let document = CodeDocument(text: text, language: .json, font: font)
        #expect(document.lineCount == 7)
        #expect(document.folds == [
            FoldRegion(startLine: 0, endLine: 6, depth: 0),
            FoldRegion(startLine: 1, endLine: 4, depth: 1),
        ])
    }

    @Test func bracketsInsideStringsAreIgnored() {
        let text = "{\n  \"x\": \"{[\\\"\",\n  \"y\": 1\n}"
        let document = CodeDocument(text: text, language: .json, font: font)
        #expect(document.folds == [FoldRegion(startLine: 0, endLine: 3, depth: 0)])
    }

    @Test func windowsLineEndingsAreNormalized() {
        let document = CodeDocument(text: "{\r\n  \"a\": 1\r\n}", language: .json, font: font)
        #expect(document.lineCount == 3)
        #expect(document.folds == [FoldRegion(startLine: 0, endLine: 2, depth: 0)])
    }

    // MARK: Katlama ve eşleme

    @Test func collapsingHidesLinesAndMapsOffsets() {
        let text = "{\n  \"a\": [\n    1,\n    2\n  ],\n  \"b\": 2\n}"
        let document = CodeDocument(text: text, language: .json, font: font)
        let folded = document.foldedText(collapsing: [1], font: font)
        let original = document.nsString
        let display = folded.string as NSString

        #expect(folded.string == "{\n  \"a\": [ … ],\n  \"b\": 2\n}")
        #expect(folded.displayLineOriginals == [0, 1, 5, 6])

        // Görünür bir aralık doğru yere eşlenir.
        let keyRange = original.range(of: "\"b\"")
        let mapped = folded.displayRange(forOriginal: keyRange)
        #expect(mapped.map { display.substring(with: $0) } == "\"b\"")

        // Gizli satırdaki bir aralık eşlenmez.
        let hidden = NSRange(location: original.range(of: "    2").location + 4, length: 1)
        #expect(folded.displayRange(forOriginal: hidden) == nil)

        // Yer tutucuyu kapsayan seçim orijinalde gizli içeriği de kapsar.
        let bracket = display.range(of: "[ … ]")
        let selection = folded.originalRange(forDisplay: bracket)
        #expect(original.substring(with: selection) == "[\n    1,\n    2\n  ]")
    }

    @Test func nestedCollapsedRegionsStayHiddenInsideParent() {
        let text = "{\n  \"a\": {\n    \"b\": [\n      1\n    ]\n  }\n}"
        let document = CodeDocument(text: text, language: .json, font: font)
        let folded = document.foldedText(collapsing: [1, 2], font: font)
        #expect(folded.string == "{\n  \"a\": { … }\n}")
        #expect(folded.displayLineOriginals == [0, 1, 6])
    }

    // MARK: XML / HTML

    @Test func xmlFoldsElementsAndComments() {
        let text = """
        <?xml version="1.0"?>
        <root>
          <item id="1">
            <name>A</name>
          </item>
          <br/>
          <!-- uzun
          yorum -->
        </root>
        """
        let document = CodeDocument(text: text, language: .xml, font: font)
        #expect(document.folds == [
            FoldRegion(startLine: 1, endLine: 8, depth: 0),
            FoldRegion(startLine: 2, endLine: 4, depth: 1),
            FoldRegion(startLine: 6, endLine: 7, depth: 1),
        ])
    }

    @Test func htmlHandlesVoidAndUnclosedElements() {
        let text = "<html>\n<body>\n<ul>\n<li>a\n<li>b\n</ul>\n<br>\n</body>\n</html>"
        let document = CodeDocument(text: text, language: .html, font: font)
        #expect(document.folds == [
            FoldRegion(startLine: 0, endLine: 8, depth: 0),
            FoldRegion(startLine: 1, endLine: 7, depth: 1),
            FoldRegion(startLine: 2, endLine: 5, depth: 2),
        ])
    }

    @Test func xmlTokensAreColoredByKind() {
        let document = CodeDocument(text: "<a href=\"x\">&amp;</a>", language: .xml, font: font)
        func color(at index: Int) -> NSColor? {
            document.highlighted.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor
        }
        #expect(color(at: 1) == .systemBlue)     // a
        #expect(color(at: 3) == .systemPurple)   // href
        #expect(color(at: 8) == .systemGreen)    // "x"
        #expect(color(at: 12) == .systemOrange)  // &amp;
    }

    // MARK: Arama

    @Test func plainSearchIsCaseInsensitiveByDefault() throws {
        let document = CodeDocument(text: "ID id Id", language: .plain, font: font)
        #expect(try document.search("id", caseSensitive: false, regex: false, limit: 100).count == 3)
        #expect(try document.search("id", caseSensitive: true, regex: false, limit: 100).count == 1)
    }

    @Test func regexSearchAndInvalidPattern() throws {
        let document = CodeDocument(text: "a1 b22", language: .plain, font: font)
        #expect(try document.search("\\d+", caseSensitive: false, regex: true, limit: 100).count == 2)
        #expect(throws: (any Error).self) {
            try document.search("(", caseSensitive: false, regex: true, limit: 100)
        }
    }

    @Test func searchRespectsLimit() throws {
        let document = CodeDocument(text: String(repeating: "x", count: 50), language: .plain, font: font)
        #expect(try document.search("x", caseSensitive: false, regex: false, limit: 10).count == 10)
    }

    // MARK: Dil algılama ve biçimlendirme

    @Test func detectsLanguageFromContentTypeAndBody() {
        #expect(response("{}", contentType: "application/json; charset=utf-8").detectedLanguage == .json)
        #expect(response("<a/>", contentType: "application/soap+xml").detectedLanguage == .xml)
        #expect(response("<p/>", contentType: "application/xhtml+xml").detectedLanguage == .html)
        #expect(response("<!DOCTYPE html><html></html>", contentType: nil).detectedLanguage == .html)
        #expect(response("[1, 2]", contentType: "text/plain").detectedLanguage == .json)
        #expect(response("merhaba", contentType: nil).detectedLanguage == .plain)
    }

    @Test func xmlPrettyPrintIndents() {
        let pretty = response("<a><b>1</b></a>", contentType: "application/xml")
            .formattedBody(as: .xml, prettyPrint: true)
        #expect(pretty.contains("\n"))
        #expect(pretty.contains("<b>1</b>"))
        #expect(!pretty.contains("<?xml"))
    }

    @Test func xmlPrettyPrintKeepsOriginalDeclarationAndDoctype() {
        let body = #"<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE note [<!ELEMENT note (#PCDATA)>]><!-- not --><note>hi</note>"#
        let pretty = response(body, contentType: "application/xml").formattedBody(as: .xml, prettyPrint: true)
        #expect(pretty.hasPrefix(#"<?xml version="1.0" encoding="UTF-8"?>"# + "\n"))
        #expect(!pretty.contains("standalone"))
        #expect(pretty.components(separatedBy: "<!DOCTYPE").count == 2)
        #expect(pretty.contains("<!-- not -->"))
        #expect(pretty.contains("<note>hi</note>"))
    }
}
