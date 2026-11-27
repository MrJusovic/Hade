//
//  CodeDocument.swift
//  Hade
//
//  Yanıt görüntüleyicinin metin modeli: satırlar, katlama bölgeleri, katlanmış görünümün
//  üretilmesi, orijinal ↔ görüntü konum eşlemesi ve arama.
//

import AppKit

/// Sıralı dizide `key(eleman) <= value` olan son elemanın indeksi (ikili arama).
fileprivate func lastIndex<T>(in array: [T], notGreaterThan value: Int, key: (T) -> Int) -> Int? {
    var low = 0
    var high = array.count
    while low < high {
        let mid = (low + high) / 2
        if key(array[mid]) <= value {
            low = mid + 1
        } else {
            high = mid
        }
    }
    return low == 0 ? nil : low - 1
}

/// Görüntülenen yanıt metni. Konumlar UTF-16 birimidir (NSString/NSRange ile uyumlu).
struct CodeDocument {
    /// Katlanmış bölge yer tutucusunu işaretleyen öznitelik; değeri bölgenin başlangıç satırıdır.
    static let foldPlaceholderKey = NSAttributedString.Key("HadeFoldPlaceholder")
    /// Bu uzunluğun (UTF-16) üzerindeki metinlerde renklendirme atlanır.
    static let highlightLimit = 3_000_000

    let string: String
    let nsString: NSString
    let language: SyntaxLanguage
    /// Her satırın başladığı konum. Metin `\n` ile bitiyorsa son (boş) satır da sayılır.
    let lineStarts: [Int]
    let folds: [FoldRegion]
    let foldsByStartLine: [Int: FoldRegion]
    let highlighted: NSAttributedString
    let isHighlightingSkipped: Bool

    var length: Int { nsString.length }
    var lineCount: Int { lineStarts.count }

    init(text: String, language: SyntaxLanguage, font: NSFont) {
        // Satır sonlarını \n'e indir; aksi halde \r görüntüde ayrı satır sayılır ve numaralar kayar.
        let normalized = text.utf16.contains(0x0D)
            ? text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            : text
        let units = Array(normalized.utf16)
        var starts = [0]
        for (index, unit) in units.enumerated() where unit == 0x0A {
            starts.append(index + 1)
        }

        let highlight = units.count <= Self.highlightLimit
        let analysis = SyntaxHighlighter.analyze(
            normalized, units: units, language: language, font: font, highlight: highlight
        )

        self.string = normalized
        self.nsString = normalized as NSString
        self.language = language
        self.lineStarts = starts
        self.folds = analysis.folds
        self.foldsByStartLine = Dictionary(
            analysis.folds.map { ($0.startLine, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        self.highlighted = analysis.attributed
        self.isHighlightingSkipped = !highlight && language != .plain
    }

    // MARK: - Satırlar

    func line(containing offset: Int) -> Int {
        lastIndex(in: lineStarts, notGreaterThan: offset) { $0 } ?? 0
    }

    /// Satır sonu karakteri dahil bitiş konumu.
    func lineEnd(_ line: Int) -> Int {
        line + 1 < lineCount ? lineStarts[line + 1] : length
    }

    /// Satır sonu karakteri hariç bitiş konumu.
    func contentEnd(_ line: Int) -> Int {
        line + 1 < lineCount ? lineStarts[line + 1] - 1 : length
    }

    /// Satır başındaki boşluk/sekme sayısı.
    func indentation(of line: Int) -> Int {
        let start = lineStarts[line]
        let end = contentEnd(line)
        var cursor = start
        while cursor < end {
            let unit = nsString.character(at: cursor)
            if unit != 0x20 && unit != 0x09 { break }
            cursor += 1
        }
        return cursor - start
    }

    // MARK: - Katlama

    /// `collapsed` içindeki başlangıç satırlarına ait bölgeleri katlanmış olarak gösteren metni üretir.
    /// Katlanan bölge, açılış satırı + " … " + (girintisi atılmış) kapanış satırı olarak tek satıra iner.
    func foldedText(collapsing collapsed: Set<Int>, font: NSFont) -> FoldedText {
        let active = collapsed.filter { foldsByStartLine[$0] != nil }
        if active.isEmpty {
            return FoldedText(
                attributed: highlighted,
                segments: length > 0 ? [FoldedText.Segment(originalStart: 0, displayStart: 0, length: length)] : [],
                displayLineStarts: lineStarts,
                displayLineOriginals: Array(0..<lineCount)
            )
        }

        var builder = FoldedTextBuilder(source: highlighted)
        var line = 0
        while line < lineCount {
            builder.beginLine(original: line)
            guard active.contains(line), var region = foldsByStartLine[line] else {
                builder.copy(lineStarts[line], lineEnd(line))
                line += 1
                continue
            }

            builder.copy(lineStarts[line], contentEnd(line))
            var current = line
            // Kapanış satırı da katlanmış bir bölge açıyorsa (ör. "}, {") zinciri sürdür.
            while true {
                builder.appendPlaceholder(placeholder(for: region, font: font))
                let closing = region.endLine
                builder.copy(lineStarts[closing] + indentation(of: closing), contentEnd(closing))
                current = closing
                guard active.contains(current), let next = foldsByStartLine[current] else { break }
                region = next
            }
            builder.copy(contentEnd(current), lineEnd(current))
            line = current + 1
        }
        return builder.finish()
    }

    private func placeholder(for region: FoldRegion, font: NSFont) -> NSAttributedString {
        let hidden = region.endLine - region.startLine - 1
        let tip = hidden > 0 ? "\(hidden) satır gizli · açmak için tıklayın" : "Açmak için tıklayın"
        return NSAttributedString(string: " … ", attributes: [
            .font: font,
            .foregroundColor: NSColor.secondaryLabelColor,
            .backgroundColor: NSColor.systemGray.withAlphaComponent(0.2),
            .cursor: NSCursor.pointingHand,
            .toolTip: tip,
            Self.foldPlaceholderKey: region.startLine,
        ])
    }

    // MARK: - Arama

    /// Orijinal (katlanmamış) metinde eşleşmeleri bulur. Geçersiz düzenli ifadede hata fırlatır.
    func search(_ query: String, caseSensitive: Bool, regex: Bool, limit: Int) throws -> [NSRange] {
        guard !query.isEmpty, length > 0 else { return [] }
        var results: [NSRange] = []

        if regex {
            var options: NSRegularExpression.Options = [.anchorsMatchLines]
            if !caseSensitive { options.insert(.caseInsensitive) }
            let expression = try NSRegularExpression(pattern: query, options: options)
            expression.enumerateMatches(in: string, range: NSRange(location: 0, length: length)) { match, _, stop in
                guard let range = match?.range, range.length > 0 else { return }
                results.append(range)
                if results.count >= limit { stop.pointee = true }
            }
        } else {
            // Yerel ayar kullanılmaz: Türkçe i/İ kuralı "id" ile "ID"yi eşleştirmezdi.
            let options: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
            var location = 0
            while location < length {
                let found = nsString.range(
                    of: query, options: options, range: NSRange(location: location, length: length - location)
                )
                guard found.location != NSNotFound, found.length > 0 else { break }
                results.append(found)
                if results.count >= limit { break }
                location = NSMaxRange(found)
            }
        }
        return results
    }
}

/// Katlamalar uygulanmış görüntü metni ve orijinal metinle konum eşlemesi.
struct FoldedText {
    /// Orijinal metinden görüntüye aynen kopyalanmış kesintisiz bir aralık.
    struct Segment: Equatable {
        let originalStart: Int
        let displayStart: Int
        let length: Int
    }

    let attributed: NSAttributedString
    /// Hem orijinalde hem görüntüde artan sırada; aralarındaki boşluklar yer tutuculardır.
    let segments: [Segment]
    /// Her görüntü satırının görüntüdeki başlangıç konumu.
    let displayLineStarts: [Int]
    /// Her görüntü satırının karşılık geldiği orijinal satır (satır numarası için).
    let displayLineOriginals: [Int]

    var string: String { attributed.string }

    // MARK: Satırlar

    func displayLine(containing offset: Int) -> Int {
        lastIndex(in: displayLineStarts, notGreaterThan: offset) { $0 } ?? 0
    }

    /// Konum tam olarak bir görüntü satırının başıysa o satırın indeksi.
    func displayLine(startingAt offset: Int) -> Int? {
        let index = displayLine(containing: offset)
        guard displayLineStarts.indices.contains(index), displayLineStarts[index] == offset else { return nil }
        return index
    }

    // MARK: Orijinal → görüntü

    /// Aralık tamamen görünürse görüntüdeki karşılığı; katlanmış bir bölgeye değiyorsa `nil`.
    func displayRange(forOriginal range: NSRange) -> NSRange? {
        guard let start = exactDisplayOffset(forOriginal: range.location),
              let end = exactDisplayOffset(forOriginal: NSMaxRange(range)),
              end - start == range.length else {
            return nil
        }
        return NSRange(location: start, length: range.length)
    }

    /// Gizli konumları, onları saklayan yer tutucunun başına yuvarlar.
    func displayRangeClamped(forOriginal range: NSRange) -> NSRange {
        let start = clampedDisplayOffset(forOriginal: range.location)
        let end = clampedDisplayOffset(forOriginal: NSMaxRange(range))
        return NSRange(location: start, length: max(0, end - start))
    }

    private func exactDisplayOffset(forOriginal offset: Int) -> Int? {
        guard let index = lastIndex(in: segments, notGreaterThan: offset, key: { $0.originalStart }) else {
            return nil
        }
        let segment = segments[index]
        guard offset <= segment.originalStart + segment.length else { return nil }
        return segment.displayStart + (offset - segment.originalStart)
    }

    private func clampedDisplayOffset(forOriginal offset: Int) -> Int {
        guard let index = lastIndex(in: segments, notGreaterThan: offset, key: { $0.originalStart }) else {
            return 0
        }
        let segment = segments[index]
        return segment.displayStart + min(offset - segment.originalStart, segment.length)
    }

    // MARK: Görüntü → orijinal

    /// Yer tutucu içindeki konumlar, gizlenen içeriğin başına (`roundingUp == false`)
    /// ya da sonuna (`roundingUp == true`) eşlenir.
    func originalOffset(forDisplay offset: Int, roundingUp: Bool) -> Int {
        guard let index = lastIndex(in: segments, notGreaterThan: offset, key: { $0.displayStart }) else {
            return segments.first?.originalStart ?? 0
        }
        let segment = segments[index]
        if offset <= segment.displayStart + segment.length {
            return segment.originalStart + (offset - segment.displayStart)
        }
        if roundingUp, index + 1 < segments.count {
            return segments[index + 1].originalStart
        }
        return segment.originalStart + segment.length
    }

    /// Bir görüntü seçimini orijinal metne eşler; yer tutucuyu kapsayan seçim gizli içeriği de kapsar.
    func originalRange(forDisplay range: NSRange) -> NSRange {
        let start = originalOffset(forDisplay: range.location, roundingUp: false)
        let end = originalOffset(forDisplay: NSMaxRange(range), roundingUp: true)
        return NSRange(location: start, length: max(0, end - start))
    }
}

/// Katlanmış metni, bitişik orijinal aralıkları birleştirerek parça parça kurar.
private struct FoldedTextBuilder {
    let source: NSAttributedString
    let output = NSMutableAttributedString()
    private(set) var segments: [FoldedText.Segment] = []
    private(set) var lineStarts: [Int] = []
    private(set) var lineOriginals: [Int] = []
    private var pendingStart = 0
    private var pendingEnd = 0
    private var displayLength = 0

    init(source: NSAttributedString) {
        self.source = source
    }

    mutating func beginLine(original: Int) {
        lineStarts.append(displayLength)
        lineOriginals.append(original)
    }

    mutating func copy(_ start: Int, _ end: Int) {
        guard end > start else { return }
        if pendingEnd > pendingStart, pendingEnd == start {
            pendingEnd = end
        } else {
            flush()
            pendingStart = start
            pendingEnd = end
        }
        displayLength += end - start
    }

    mutating func appendPlaceholder(_ placeholder: NSAttributedString) {
        flush()
        output.append(placeholder)
        displayLength += placeholder.length
    }

    mutating func finish() -> FoldedText {
        flush()
        return FoldedText(
            attributed: output,
            segments: segments,
            displayLineStarts: lineStarts,
            displayLineOriginals: lineOriginals
        )
    }

    private mutating func flush() {
        guard pendingEnd > pendingStart else { return }
        let range = NSRange(location: pendingStart, length: pendingEnd - pendingStart)
        segments.append(FoldedText.Segment(originalStart: pendingStart, displayStart: output.length, length: range.length))
        output.append(source.attributedSubstring(from: range))
        pendingStart = 0
        pendingEnd = 0
    }
}
