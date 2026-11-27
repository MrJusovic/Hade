//
//  SyntaxHighlighter.swift
//  Hade
//
//  Yanıt görüntüleyici için dil türleri, renklendirme ve katlanabilir bölgelerin tespiti.
//

import AppKit

/// Yanıt gövdesinin hangi dilde gösterileceği.
enum SyntaxLanguage: String, CaseIterable, Identifiable {
    case json
    case xml
    case html
    case plain

    var id: String { rawValue }

    var label: String {
        switch self {
        case .json: return "JSON"
        case .xml: return "XML"
        case .html: return "HTML"
        case .plain: return "Metin"
        }
    }
}

/// Katlanabilir bir bölge. Satırlar 0 tabanlıdır; bölge `startLine`'da açılır, `endLine`'da kapanır.
struct FoldRegion: Equatable {
    let startLine: Int
    let endLine: Int
    /// İç içe geçme derinliği (0 = en dış düzey).
    let depth: Int

    /// Aynı satırda başlayan bölgelerden yalnızca en dıştakini (en geç kapananı) bırakır;
    /// tek satırlık bölgeleri eler.
    static func outermostPerLine(_ regions: [FoldRegion]) -> [FoldRegion] {
        var best: [Int: FoldRegion] = [:]
        for region in regions where region.endLine > region.startLine {
            if let existing = best[region.startLine], existing.endLine >= region.endLine { continue }
            best[region.startLine] = region
        }
        return best.values.sorted { $0.startLine < $1.startLine }
    }
}

/// Metni seçilen dile göre renklendirir ve katlama bölgelerini çıkarır.
enum SyntaxHighlighter {

    /// - Parameter highlight: `false` ise renk uygulanmaz, yalnızca katlama bölgeleri
    ///   hesaplanır (çok büyük yanıtlarda arayüzü kilitlememek için).
    static func analyze(
        _ text: String,
        units: [UInt16],
        language: SyntaxLanguage,
        font: NSFont,
        highlight: Bool
    ) -> (attributed: NSMutableAttributedString, folds: [FoldRegion]) {
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: NSColor.labelColor]
        )
        switch language {
        case .json:
            if highlight {
                JSONHighlighter.apply(to: attributed, font: font)
            }
            return (attributed, JSONFolding.regions(in: units))
        case .xml, .html:
            var scanner = MarkupScanner(units: units, isHTML: language == .html, collectsTokens: highlight)
            scanner.run()
            if highlight {
                attributed.beginEditing()
                for token in scanner.tokens {
                    attributed.addAttribute(.foregroundColor, value: token.kind.color, range: token.range)
                }
                attributed.endEditing()
            }
            return (attributed, scanner.folds)
        case .plain:
            return (attributed, [])
        }
    }
}

// MARK: - JSON katlama

/// JSON'da `{…}` ve `[…]` bloklarını (dize içindeki parantezleri yok sayarak) eşler.
enum JSONFolding {
    static func regions(in units: [UInt16]) -> [FoldRegion] {
        let newline: UInt16 = 0x0A, quote: UInt16 = 0x22, backslash: UInt16 = 0x5C
        let openBrace: UInt16 = 0x7B, closeBrace: UInt16 = 0x7D
        let openBracket: UInt16 = 0x5B, closeBracket: UInt16 = 0x5D

        var stack: [(open: UInt16, line: Int)] = []
        var regions: [FoldRegion] = []
        var line = 0
        var inString = false
        var escaped = false

        for unit in units {
            if unit == newline { line += 1 }
            if inString {
                if escaped {
                    escaped = false
                } else if unit == backslash {
                    escaped = true
                } else if unit == quote {
                    inString = false
                }
                continue
            }
            switch unit {
            case quote:
                inString = true
            case openBrace, openBracket:
                stack.append((unit, line))
            case closeBrace, closeBracket:
                let expected = unit == closeBrace ? openBrace : openBracket
                // Eşleşmeyen kapanışları (bozuk JSON) yok say.
                if let last = stack.last, last.open == expected {
                    stack.removeLast()
                    regions.append(FoldRegion(startLine: last.line, endLine: line, depth: stack.count))
                }
            default:
                break
            }
        }
        return FoldRegion.outermostPerLine(regions)
    }
}

// MARK: - XML / HTML tarayıcı

/// XML ve HTML için elle yazılmış hafif tarayıcı: renk tokenları ile eleman/yorum
/// katlama bölgelerini tek geçişte üretir. Bozuk işaretlemeye karşı toleranslıdır.
struct MarkupScanner {

    enum TokenKind {
        case tag, attribute, value, comment, punctuation, entity, declaration, cdata

        var color: NSColor {
            switch self {
            case .tag: return .systemBlue
            case .attribute: return .systemPurple
            case .value: return .systemGreen
            case .comment: return .systemGray
            case .punctuation: return .secondaryLabelColor
            case .entity: return .systemOrange
            case .declaration: return .systemBrown
            case .cdata: return .systemTeal
            }
        }
    }

    struct Token {
        let range: NSRange
        let kind: TokenKind
    }

    private(set) var tokens: [Token] = []
    private(set) var folds: [FoldRegion] = []

    private let units: [UInt16]
    private let isHTML: Bool
    private let collectsTokens: Bool
    private var stack: [(name: String, line: Int)] = []
    private var rawFolds: [FoldRegion] = []
    // Satır sayacı: konumlar hep ileri doğru sorulduğundan doğrusal maliyetlidir.
    private var lineCursor = 0
    private var currentLine = 0

    private enum Char {
        static let lt: UInt16 = 0x3C, gt: UInt16 = 0x3E, slash: UInt16 = 0x2F
        static let bang: UInt16 = 0x21, question: UInt16 = 0x3F, eq: UInt16 = 0x3D
        static let dquote: UInt16 = 0x22, squote: UInt16 = 0x27, amp: UInt16 = 0x26
        static let semicolon: UInt16 = 0x3B, hash: UInt16 = 0x23, newline: UInt16 = 0x0A
    }

    private static let commentOpen = Array("<!--".utf16)
    private static let commentClose = Array("-->".utf16)
    private static let cdataOpen = Array("<![CDATA[".utf16)
    private static let cdataClose = Array("]]>".utf16)
    /// Kapanış etiketi olmayan HTML elemanları.
    private static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input",
        "link", "meta", "param", "source", "track", "wbr",
    ]

    init(units: [UInt16], isHTML: Bool, collectsTokens: Bool) {
        self.units = units
        self.isHTML = isHTML
        self.collectsTokens = collectsTokens
    }

    mutating func run() {
        let count = units.count
        var index = 0
        while index < count {
            switch units[index] {
            case Char.lt: index = scanMarkup(at: index)
            case Char.amp: index = scanEntity(at: index)
            default: index += 1
            }
        }
        folds = FoldRegion.outermostPerLine(rawFolds)
    }

    // MARK: Etiketler

    /// `<` ile başlayan yapıyı tarar; her zaman `start`'tan büyük bir konum döndürür.
    private mutating func scanMarkup(at start: Int) -> Int {
        let count = units.count
        if hasPrefix(Self.commentOpen, at: start) {
            let end = index(after: Self.commentClose, from: start + Self.commentOpen.count)
            addToken(start, end, .comment)
            addBlockFold(start, end)
            return end
        }
        if hasPrefix(Self.cdataOpen, at: start) {
            let end = index(after: Self.cdataClose, from: start + Self.cdataOpen.count)
            addToken(start, end, .cdata)
            addBlockFold(start, end)
            return end
        }
        guard start + 1 < count else { return start + 1 }
        let next = units[start + 1]
        if next == Char.question || next == Char.bang {
            // <?xml …?>, <!DOCTYPE …>
            let end = index(after: [Char.gt], from: start + 2)
            addToken(start, end, .declaration)
            addBlockFold(start, end)
            return end
        }
        if next == Char.slash, start + 2 < count, Self.isNameStart(units[start + 2]) {
            return scanClosingTag(at: start)
        }
        if Self.isNameStart(next) {
            return scanOpeningTag(at: start)
        }
        return start + 1
    }

    private mutating func scanClosingTag(at start: Int) -> Int {
        let count = units.count
        addToken(start, start + 2, .punctuation)
        var cursor = start + 2
        while cursor < count, Self.isNameChar(units[cursor]) { cursor += 1 }
        addToken(start + 2, cursor, .tag)
        let name = elementName(start + 2, cursor)
        while cursor < count, units[cursor] != Char.gt, units[cursor] != Char.lt { cursor += 1 }
        if cursor < count, units[cursor] == Char.gt {
            addToken(cursor, cursor + 1, .punctuation)
            cursor += 1
        }
        closeElement(named: name, line: line(at: start))
        return cursor
    }

    private mutating func scanOpeningTag(at start: Int) -> Int {
        let count = units.count
        addToken(start, start + 1, .punctuation)
        var cursor = start + 1
        while cursor < count, Self.isNameChar(units[cursor]) { cursor += 1 }
        addToken(start + 1, cursor, .tag)
        let name = elementName(start + 1, cursor)

        var selfClosing = false
        while cursor < count {
            let unit = units[cursor]
            if Self.isWhitespace(unit) {
                cursor += 1
                continue
            }
            if unit == Char.gt {
                addToken(cursor, cursor + 1, .punctuation)
                cursor += 1
                break
            }
            if unit == Char.slash, cursor + 1 < count, units[cursor + 1] == Char.gt {
                addToken(cursor, cursor + 2, .punctuation)
                cursor += 2
                selfClosing = true
                break
            }
            if unit == Char.lt {
                break // Kapanmamış etiket; '<' dış döngüde ele alınır.
            }

            // Öznitelik adı
            let nameStart = cursor
            while cursor < count, Self.isAttributeNameChar(units[cursor]) { cursor += 1 }
            if cursor > nameStart {
                addToken(nameStart, cursor, .attribute)
            }
            var lookahead = cursor
            while lookahead < count, Self.isWhitespace(units[lookahead]) { lookahead += 1 }
            if lookahead < count, units[lookahead] == Char.eq {
                addToken(lookahead, lookahead + 1, .punctuation)
                lookahead += 1
                while lookahead < count, Self.isWhitespace(units[lookahead]) { lookahead += 1 }
                cursor = scanAttributeValue(at: lookahead)
            } else if cursor == nameStart {
                cursor += 1 // Beklenmeyen karakter: ilerlemeyi garanti et.
            }
        }

        let openLine = line(at: start)
        let isVoid = isHTML && Self.voidElements.contains(name)
        if !selfClosing && !isVoid {
            stack.append((name, openLine))
            // <script>/<style> içeriği işaretleme değildir; kapanış etiketine atla.
            if isHTML, name == "script" || name == "style" {
                cursor = rawTextEnd(from: cursor, name: name)
            }
        }
        return cursor
    }

    private mutating func scanAttributeValue(at start: Int) -> Int {
        let count = units.count
        guard start < count else { return count }
        let quote = units[start]
        if quote == Char.dquote || quote == Char.squote {
            var cursor = start + 1
            while cursor < count, units[cursor] != quote { cursor += 1 }
            let end = min(cursor + 1, count)
            addToken(start, end, .value)
            return end
        }
        // Tırnaksız değer (HTML).
        var cursor = start
        while cursor < count, !Self.isWhitespace(units[cursor]), units[cursor] != Char.gt, units[cursor] != Char.lt {
            cursor += 1
        }
        addToken(start, cursor, .value)
        return cursor
    }

    private mutating func scanEntity(at start: Int) -> Int {
        let count = units.count
        var cursor = start + 1
        while cursor < count, cursor - start <= 32, Self.isNameChar(units[cursor]) || units[cursor] == Char.hash {
            cursor += 1
        }
        if cursor < count, cursor > start + 1, units[cursor] == Char.semicolon {
            addToken(start, cursor + 1, .entity)
            return cursor + 1
        }
        return start + 1
    }

    // MARK: Eleman yığını ve katlama

    private mutating func closeElement(named name: String, line: Int) {
        // HTML'de kapatılmamış alt elemanlar (ör. <li>) yığından atılır.
        guard let index = stack.lastIndex(where: { $0.name == name }) else { return }
        let open = stack[index]
        rawFolds.append(FoldRegion(startLine: open.line, endLine: line, depth: index))
        stack.removeSubrange(index...)
    }

    /// Çok satırlı yorum, CDATA veya bildirim bloklarını katlanabilir yapar.
    private mutating func addBlockFold(_ start: Int, _ end: Int) {
        let first = line(at: start)
        let last = line(at: max(start, end - 1))
        rawFolds.append(FoldRegion(startLine: first, endLine: last, depth: stack.count))
    }

    private mutating func line(at position: Int) -> Int {
        let target = min(position, units.count)
        while lineCursor < target {
            if units[lineCursor] == Char.newline { currentLine += 1 }
            lineCursor += 1
        }
        return currentLine
    }

    // MARK: Yardımcılar

    private mutating func addToken(_ start: Int, _ end: Int, _ kind: TokenKind) {
        guard collectsTokens, end > start else { return }
        tokens.append(Token(range: NSRange(location: start, length: end - start), kind: kind))
    }

    private func elementName(_ start: Int, _ end: Int) -> String {
        let name = String(decoding: units[start..<end], as: UTF16.self)
        return isHTML ? name.lowercased() : name
    }

    private func hasPrefix(_ prefix: [UInt16], at index: Int) -> Bool {
        guard index + prefix.count <= units.count else { return false }
        for (offset, unit) in prefix.enumerated() where units[index + offset] != unit {
            return false
        }
        return true
    }

    /// `needle`'ın bitişinden sonraki konum; bulunamazsa metnin sonu.
    private func index(after needle: [UInt16], from start: Int) -> Int {
        var cursor = start
        while cursor + needle.count <= units.count {
            if hasPrefix(needle, at: cursor) { return cursor + needle.count }
            cursor += 1
        }
        return units.count
    }

    /// HTML'de `</script` / `</style` kapanışının başladığı konum (büyük/küçük harf duyarsız).
    private func rawTextEnd(from start: Int, name: String) -> Int {
        let needle = Array(("</" + name).utf16)
        var cursor = start
        while cursor + needle.count <= units.count {
            if units[cursor] == Char.lt, matchesLowercased(needle, at: cursor) { return cursor }
            cursor += 1
        }
        return units.count
    }

    private func matchesLowercased(_ needle: [UInt16], at index: Int) -> Bool {
        for (offset, unit) in needle.enumerated() {
            var candidate = units[index + offset]
            if candidate >= 0x41 && candidate <= 0x5A { candidate += 0x20 }
            if candidate != unit { return false }
        }
        return true
    }

    private static func isWhitespace(_ unit: UInt16) -> Bool {
        unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D || unit == 0x0C
    }

    private static func isNameStart(_ unit: UInt16) -> Bool {
        (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A) || unit == 0x5F || unit == 0x3A || unit >= 0x80
    }

    private static func isNameChar(_ unit: UInt16) -> Bool {
        isNameStart(unit) || (unit >= 0x30 && unit <= 0x39) || unit == 0x2D || unit == 0x2E
    }

    private static func isAttributeNameChar(_ unit: UInt16) -> Bool {
        !isWhitespace(unit) && unit != Char.eq && unit != Char.gt && unit != Char.lt
            && unit != Char.slash && unit != Char.dquote && unit != Char.squote
    }
}
