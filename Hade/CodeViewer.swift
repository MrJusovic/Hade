//
//  CodeViewer.swift
//  Hade
//
//  Yanıt gövdesi için salt-okunur kod görüntüleyici: satır numaraları, türe göre
//  renklendirme, JSON/XML düğüm katlama ve ⌘F ile arama.
//

import SwiftUI
import AppKit

// MARK: - Denetleyici

/// Görüntüleyicinin durumunu tutar; SwiftUI (arama çubuğu, düğmeler) ile AppKit görünümü
/// arasındaki köprüdür.
@Observable
final class CodeViewerController {
    static let font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
    /// Vurgulanacak en fazla eşleşme sayısı.
    static let matchLimit = 10_000

    private static let matchColor = NSColor.systemYellow.withAlphaComponent(0.35)
    private static let currentMatchColor = NSColor.systemOrange.withAlphaComponent(0.75)

    // MARK: Arama durumu (SwiftUI'ye açık)

    var isSearchVisible = false
    var query = "" {
        didSet { if query != oldValue { performSearch(selectFirst: true) } }
    }
    var caseSensitive = false {
        didSet { if caseSensitive != oldValue { performSearch(selectFirst: true) } }
    }
    var useRegex = false {
        didSet { if useRegex != oldValue { performSearch(selectFirst: true) } }
    }

    private(set) var matchCount = 0
    private(set) var isMatchLimitReached = false
    private(set) var currentMatchIndex: Int?
    private(set) var hasInvalidPattern = false
    private(set) var hasFoldableRegions = false
    private(set) var isHighlightingSkipped = false
    /// Her artışta SwiftUI arama alanına odaklanır.
    private(set) var focusRequest = 0

    var matchSummary: String {
        if hasInvalidPattern { return "Geçersiz ifade" }
        if query.isEmpty { return "" }
        if matchCount == 0 { return "Sonuç yok" }
        let total = isMatchLimitReached ? "\(matchCount)+" : "\(matchCount)"
        if let currentMatchIndex { return "\(currentMatchIndex + 1) / \(total)" }
        return "\(total) sonuç"
    }

    // MARK: İç durum

    @ObservationIgnored private var document: CodeDocument?
    @ObservationIgnored private var folded: FoldedText?
    @ObservationIgnored private var collapsed: Set<Int> = []
    @ObservationIgnored private var matches: [NSRange] = []
    @ObservationIgnored private var contentID: String?
    @ObservationIgnored private weak var textView: CodeTextView?
    @ObservationIgnored private weak var scrollView: NSScrollView?
    @ObservationIgnored private weak var gutter: LineNumberGutter?

    // MARK: Bağlama ve içerik

    func attach(textView: CodeTextView, scrollView: NSScrollView, gutter: LineNumberGutter) {
        self.textView = textView
        self.scrollView = scrollView
        self.gutter = gutter
        textView.controller = self
        gutter.controller = self
        // Görünüm yeniden oluşturulduysa (ör. sekme değişimi) mevcut içeriği katlamalarıyla geri yükle.
        if document != nil {
            folded = nil
            render(keepingScroll: false)
        }
    }

    /// Yeni içerik yükler; aynı `contentID` ile tekrar çağrılırsa hiçbir şey yapmaz.
    func load(text: String, language: SyntaxLanguage, contentID: String) {
        guard contentID != self.contentID else { return }
        self.contentID = contentID
        document = CodeDocument(text: text, language: language, font: Self.font)
        collapsed = []
        folded = nil
        render(keepingScroll: false)
        // Gözlenen durumu görünüm güncellemesinin dışında yayınla.
        Task { @MainActor [weak self] in
            self?.didLoadContent()
        }
    }

    private func didLoadContent() {
        hasFoldableRegions = !(document?.folds.isEmpty ?? true)
        isHighlightingSkipped = document?.isHighlightingSkipped ?? false
        performSearch(selectFirst: false)
    }

    // MARK: Katlama

    func toggleFold(atOriginalLine line: Int) {
        guard document?.foldsByStartLine[line] != nil else { return }
        if collapsed.contains(line) {
            collapsed.remove(line)
        } else {
            collapsed.insert(line)
        }
        render(keepingScroll: true)
    }

    func toggleFold(atDisplayCharacter offset: Int) {
        guard let folded, let index = folded.displayLine(startingAt: offset) else { return }
        toggleFold(atOriginalLine: folded.displayLineOriginals[index])
    }

    /// En dış düzeyi açık bırakıp diğer tüm düğümleri katlar (kök nesnenin anahtarları görünür kalır).
    func collapseAll() {
        guard let document, !document.folds.isEmpty else { return }
        let minimumDepth = document.folds.map(\.depth).min() ?? 0
        var targets = document.folds.filter { $0.depth > minimumDepth }
        if targets.isEmpty { targets = document.folds }
        collapsed = Set(targets.map(\.startLine))
        render(keepingScroll: false)
    }

    func expandAll() {
        guard !collapsed.isEmpty else { return }
        collapsed = []
        render(keepingScroll: true)
    }

    // MARK: Arama

    func showSearch() {
        // Görüntüleyicide seçili kısa bir metin varsa onu ara.
        if let textView, textView.window?.firstResponder === textView,
           let selected = selectedOriginalText(), !selected.isEmpty,
           selected.count <= 200, !selected.contains("\n") {
            query = selected
        }
        if !isSearchVisible {
            isSearchVisible = true
            performSearch(selectFirst: true)
        }
        focusRequest += 1
    }

    func useSelectionForSearch() {
        if let selected = selectedOriginalText(), !selected.isEmpty {
            query = selected
        }
        showSearch()
    }

    func closeSearch() {
        guard isSearchVisible else { return }
        let current = currentMatchIndex.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
        isSearchVisible = false
        matches = []
        matchCount = 0
        currentMatchIndex = nil
        isMatchLimitReached = false
        hasInvalidPattern = false
        applySearchHighlights()

        guard let textView else { return }
        // Son eşleşmeyi seçili bırak; böylece ⌘C ile kopyalanabilir.
        if let current, let display = folded?.displayRange(forOriginal: current) {
            textView.setSelectedRange(display)
        }
        textView.window?.makeFirstResponder(textView)
    }

    func nextMatch() { moveMatch(by: 1) }
    func previousMatch() { moveMatch(by: -1) }

    private func moveMatch(by delta: Int) {
        guard !matches.isEmpty else {
            NSSound.beep()
            return
        }
        let count = matches.count
        let index: Int
        if let currentMatchIndex {
            index = ((currentMatchIndex + delta) % count + count) % count
        } else {
            index = delta >= 0 ? firstMatchIndexInViewport() : count - 1
        }
        selectMatch(at: index, scroll: true)
    }

    private func performSearch(selectFirst: Bool) {
        recomputeMatches()
        currentMatchIndex = nil
        if selectFirst, !matches.isEmpty {
            selectMatch(at: firstMatchIndexInViewport(), scroll: true)
        } else {
            applySearchHighlights()
        }
    }

    private func recomputeMatches() {
        var found: [NSRange] = []
        var invalid = false
        if isSearchVisible, !query.isEmpty, let document {
            do {
                found = try document.search(query, caseSensitive: caseSensitive, regex: useRegex, limit: Self.matchLimit)
            } catch {
                invalid = true
            }
        }
        matches = found
        matchCount = found.count
        isMatchLimitReached = found.count >= Self.matchLimit
        hasInvalidPattern = invalid
    }

    private func selectMatch(at index: Int, scroll: Bool) {
        guard matches.indices.contains(index) else { return }
        currentMatchIndex = index
        let range = matches[index]
        reveal(originalRange: range)
        applySearchHighlights()
        guard scroll, let textView, let display = folded?.displayRange(forOriginal: range) else { return }
        textView.scrollRangeToVisible(display)
        textView.showFindIndicator(for: display)
    }

    /// Görünür alanın tepesinden sonraki ilk eşleşme (yazarken sayfanın zıplamasını azaltır).
    private func firstMatchIndexInViewport() -> Int {
        guard let textView, let folded, let layoutManager = textView.layoutManager,
              let container = textView.textContainer, layoutManager.numberOfGlyphs > 0 else {
            return 0
        }
        let top = NSPoint(x: 0, y: textView.visibleRect.minY - textView.textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: top, in: container)
        let displayOffset = layoutManager.characterIndexForGlyph(at: glyph)
        let lineStart = folded.displayLineStarts[folded.displayLine(containing: displayOffset)]
        let originalOffset = folded.originalOffset(forDisplay: lineStart, roundingUp: false)
        return matches.firstIndex { $0.location >= originalOffset } ?? 0
    }

    /// Eşleşme katlanmış bir bölgede kalıyorsa o bölgeleri açar.
    private func reveal(originalRange range: NSRange) {
        guard let document, let folded, folded.displayRange(forOriginal: range) == nil else { return }
        let firstLine = document.line(containing: range.location)
        let lastLine = document.line(containing: max(range.location, NSMaxRange(range) - 1))
        // (start, end] satırları gizlidir; eşleşmenin satırlarıyla kesişenleri aç.
        let hiding = collapsed.filter { start in
            guard let region = document.foldsByStartLine[start] else { return false }
            return region.startLine < lastLine && region.endLine >= firstLine
        }
        guard !hiding.isEmpty else { return }
        collapsed.subtract(hiding)
        render(keepingScroll: true)
    }

    private func applySearchHighlights() {
        guard let textView, let layoutManager = textView.layoutManager, let storage = textView.textStorage else {
            return
        }
        layoutManager.removeTemporaryAttribute(
            .backgroundColor, forCharacterRange: NSRange(location: 0, length: storage.length)
        )
        guard isSearchVisible, let folded, !matches.isEmpty else { return }
        for (index, range) in matches.enumerated() {
            guard let display = folded.displayRange(forOriginal: range) else { continue }
            let color = index == currentMatchIndex ? Self.currentMatchColor : Self.matchColor
            layoutManager.addTemporaryAttribute(.backgroundColor, value: color, forCharacterRange: display)
        }
    }

    // MARK: Çizim

    /// Katlama durumuna göre görüntü metnini yeniden kurar; seçimi ve (istenirse) kaydırmayı korur.
    private func render(keepingScroll: Bool) {
        guard let document, let textView, let storage = textView.textStorage else { return }
        let previousSelection = folded.map { $0.originalRange(forDisplay: textView.selectedRange()) }
        let previousOrigin = scrollView?.contentView.bounds.origin ?? .zero

        let next = document.foldedText(collapsing: collapsed, font: Self.font)
        folded = next
        storage.setAttributedString(next.attributed)

        if let previousSelection {
            textView.setSelectedRange(next.displayRangeClamped(forOriginal: previousSelection))
        } else {
            textView.setSelectedRange(NSRange(location: 0, length: 0))
        }

        gutter?.contentDidChange(lineCount: document.lineCount)

        if keepingScroll, let scrollView {
            let clip = scrollView.contentView
            if let layoutManager = textView.layoutManager, let container = textView.textContainer {
                let visible = NSRect(x: 0, y: previousOrigin.y, width: clip.bounds.width, height: clip.bounds.height)
                layoutManager.ensureLayout(forBoundingRect: visible, in: container)
            }
            let maxY = max(0, textView.frame.height - clip.bounds.height)
            clip.scroll(to: NSPoint(x: previousOrigin.x, y: min(previousOrigin.y, maxY)))
            scrollView.reflectScrolledClipView(clip)
        } else {
            textView.scroll(.zero)
        }
        applySearchHighlights()
    }

    // MARK: Görünümler için sorgular

    enum FoldMarker {
        case none, expanded, collapsed
    }

    /// Görüntü konumu bir satır başıysa o satırın numarası ve katlama işareti.
    func gutterLine(atDisplayCharacter offset: Int) -> (number: Int, marker: FoldMarker)? {
        guard let folded, let document, let index = folded.displayLine(startingAt: offset) else { return nil }
        let line = folded.displayLineOriginals[index]
        let marker: FoldMarker
        if document.foldsByStartLine[line] == nil {
            marker = .none
        } else {
            marker = collapsed.contains(line) ? .collapsed : .expanded
        }
        return (line + 1, marker)
    }

    /// Verilen görüntü konumunu içeren satırın başlangıcı (geçerli satır vurgusu için).
    func displayLineStart(containing offset: Int) -> Int? {
        guard let folded else { return nil }
        return folded.displayLineStarts[folded.displayLine(containing: offset)]
    }

    /// Görüntüdeki seçimin orijinal metindeki karşılığı (katlanmış içerik dahil).
    func originalText(forDisplayRange range: NSRange) -> String? {
        guard let folded, let document, range.length > 0 else { return nil }
        let original = folded.originalRange(forDisplay: range)
        guard NSMaxRange(original) <= document.length else { return nil }
        return document.nsString.substring(with: original)
    }

    private func selectedOriginalText() -> String? {
        guard let textView else { return nil }
        return originalText(forDisplayRange: textView.selectedRange())
    }
}

// MARK: - SwiftUI sarmalayıcı

struct CodeViewer: NSViewRepresentable {
    let text: String
    let language: SyntaxLanguage
    /// İçerik kimliği; değişmediği sürece metin yeniden işlenmez.
    let contentID: String
    let controller: CodeViewerController

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor

        // TextKit 1: satır parçalarına ve geçici özniteliklere (arama vurgusu) erişim için.
        let textView = CodeTextView(usingTextLayoutManager: false)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.usesFindBar = false
        textView.isIncrementalSearchingEnabled = false
        // Metin görünümü cetvelleri yönetmesin; aksi halde odaklanınca satır numarası oluğunu gizler.
        textView.usesRuler = false
        textView.allowsUndo = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.font = CodeViewerController.font
        textView.textContainerInset = NSSize(width: 6, height: 8)

        // Satır kaydırma kapalı: uzun satırlar yatay kayar, her satıra tek numara düşer.
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = true
        textView.autoresizingMask = [.width, .height]
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.containerSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude
        )
        textView.layoutManager?.allowsNonContiguousLayout = true

        scrollView.documentView = textView

        let gutter = LineNumberGutter(scrollView: scrollView, textView: textView)
        scrollView.verticalRulerView = gutter
        scrollView.hasVerticalRuler = true
        scrollView.rulersVisible = true

        controller.attach(textView: textView, scrollView: scrollView, gutter: gutter)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        controller.load(text: text, language: language, contentID: contentID)
    }
}

// MARK: - Metin görünümü

/// Katlama yer tutucusuna tıklama, katlanmış içeriği de kopyalama ve ⌘F menü
/// komutlarını özel arama çubuğuna yönlendirme davranışlarını ekler.
final class CodeTextView: NSTextView {
    weak var controller: CodeViewerController?

    override func mouseDown(with event: NSEvent) {
        if let line = foldPlaceholderLine(at: event) {
            controller?.toggleFold(atOriginalLine: line)
            return
        }
        super.mouseDown(with: event)
    }

    private func foldPlaceholderLine(at event: NSEvent) -> Int? {
        guard let layoutManager, let textContainer, let textStorage, textStorage.length > 0 else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        let containerPoint = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: containerPoint, in: textContainer)
        let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: textContainer)
        guard glyphRect.contains(containerPoint) else { return nil }
        let index = layoutManager.characterIndexForGlyph(at: glyph)
        guard index < textStorage.length else { return nil }
        return textStorage.attribute(CodeDocument.foldPlaceholderKey, at: index, effectiveRange: nil) as? Int
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        // Geçerli satır numarası vurgusunu güncelle.
        enclosingScrollView?.verticalRulerView?.needsDisplay = true
    }

    override func copy(_ sender: Any?) {
        if selectedRanges.count == 1, let text = controller?.originalText(forDisplayRange: selectedRange()) {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            return
        }
        super.copy(sender)
    }

    // Edit ▸ Find menüsünden gelen komutlar.
    override func performTextFinderAction(_ sender: Any?) { handleFindAction(sender) }
    override func performFindPanelAction(_ sender: Any?) { handleFindAction(sender) }

    private func handleFindAction(_ sender: Any?) {
        guard let controller else { return }
        let tag = (sender as? NSValidatedUserInterfaceItem)?.tag ?? NSTextFinder.Action.showFindInterface.rawValue
        switch NSTextFinder.Action(rawValue: tag) {
        case .some(.nextMatch): controller.nextMatch()
        case .some(.previousMatch): controller.previousMatch()
        case .some(.hideFindInterface): controller.closeSearch()
        case .some(.setSearchString): controller.useSelectionForSearch()
        default: controller.showSearch()
        }
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(performTextFinderAction(_:)) || item.action == #selector(performFindPanelAction(_:)) {
            return controller != nil
        }
        return super.validateUserInterfaceItem(item)
    }

    override func cancelOperation(_ sender: Any?) {
        if let controller, controller.isSearchVisible {
            controller.closeSearch()
        } else {
            super.cancelOperation(sender)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        menu.addItem(.separator())
        let find = NSMenuItem(title: "Yanıtta Ara…", action: #selector(menuShowSearch(_:)), keyEquivalent: "")
        find.target = self
        menu.addItem(find)
        if controller?.hasFoldableRegions == true {
            let collapse = NSMenuItem(title: "Tümünü Daralt", action: #selector(menuCollapseAll(_:)), keyEquivalent: "")
            collapse.target = self
            menu.addItem(collapse)
            let expand = NSMenuItem(title: "Tümünü Genişlet", action: #selector(menuExpandAll(_:)), keyEquivalent: "")
            expand.target = self
            menu.addItem(expand)
        }
        return menu
    }

    @objc private func menuShowSearch(_ sender: Any?) { controller?.showSearch() }
    @objc private func menuCollapseAll(_ sender: Any?) { controller?.collapseAll() }
    @objc private func menuExpandAll(_ sender: Any?) { controller?.expandAll() }
}

// MARK: - Satır numarası ve katlama oluğu

/// Metnin solunda satır numaralarını ve katlanabilir satırlar için ok işaretlerini çizer.
/// Katlanmış görünümde de orijinal satır numaralarını gösterir.
final class LineNumberGutter: NSRulerView {
    weak var controller: CodeViewerController?
    private weak var textView: NSTextView?

    private let numberFont = NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
    private let foldAreaWidth: CGFloat = 14
    private var thickness: CGFloat = 40

    private static let expandedImage = chevron("chevron.down")
    private static let collapsedImage = chevron("chevron.right")

    private static func chevron(_ name: String) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: 8, weight: .bold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.secondaryLabelColor]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) ?? NSImage()
    }

    init(scrollView: NSScrollView, textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        clipsToBounds = true
        ruleThickness = thickness
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(clientDidScroll(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) desteklenmiyor")
    }

    override var isFlipped: Bool { true }
    override var requiredThickness: CGFloat { thickness }

    @objc private func clientDidScroll(_ notification: Notification) {
        needsDisplay = true
    }

    /// Metin değiştiğinde genişliği satır sayısının basamağına göre ayarlar.
    func contentDidChange(lineCount: Int) {
        let digits = max(3, String(lineCount).count)
        let digitWidth = ("8" as NSString).size(withAttributes: [.font: numberFont]).width
        let width = ceil(CGFloat(digits) * digitWidth) + 12 + foldAreaWidth
        if abs(width - thickness) > 0.5 {
            thickness = width
            ruleThickness = width
            scrollView?.tile()
        }
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - 1, y: dirtyRect.minY, width: 1, height: dirtyRect.height).fill()
        drawLines()
    }

    private func drawLines() {
        guard let textView, let controller, let layoutManager = textView.layoutManager,
              let container = textView.textContainer, let storage = textView.textStorage else {
            return
        }
        let inset = textView.textContainerOrigin
        let offsetY = convert(NSPoint.zero, from: textView).y + inset.y
        var visible = textView.visibleRect
        visible.origin.y -= inset.y
        let currentLineStart = controller.displayLineStart(containing: textView.selectedRange().location)

        if layoutManager.numberOfGlyphs > 0 {
            let glyphRange = layoutManager.glyphRange(forBoundingRect: visible, in: container)
            layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) { rect, _, _, range, _ in
                let character = layoutManager.characterIndexForGlyph(at: range.location)
                self.drawEntry(
                    atDisplayCharacter: character,
                    y: rect.minY + offsetY,
                    height: rect.height,
                    isCurrent: character == currentLineStart
                )
            }
        }
        // Metin sonundaki boş satır (ya da boş metin).
        let extra = layoutManager.extraLineFragmentRect
        if !extra.isEmpty {
            drawEntry(
                atDisplayCharacter: storage.length,
                y: extra.minY + offsetY,
                height: extra.height,
                isCurrent: storage.length == currentLineStart
            )
        }
    }

    private func drawEntry(atDisplayCharacter character: Int, y: CGFloat, height: CGFloat, isCurrent: Bool) {
        guard let controller, let line = controller.gutterLine(atDisplayCharacter: character) else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: numberFont,
            .foregroundColor: isCurrent ? NSColor.labelColor : NSColor.tertiaryLabelColor,
        ]
        let label = "\(line.number)" as NSString
        let size = label.size(withAttributes: attributes)
        let numberRight = bounds.maxX - foldAreaWidth - 2
        label.draw(at: NSPoint(x: numberRight - size.width, y: y + (height - size.height) / 2), withAttributes: attributes)

        let image: NSImage
        switch line.marker {
        case .none: return
        case .expanded: image = Self.expandedImage
        case .collapsed: image = Self.collapsedImage
        }
        let imageSize = image.size
        let rect = NSRect(
            x: bounds.maxX - foldAreaWidth + (foldAreaWidth - imageSize.width) / 2 - 1,
            y: y + (height - imageSize.height) / 2,
            width: imageSize.width,
            height: imageSize.height
        )
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    /// Oluğa tıklanınca o satırdaki düğüm katlanır/açılır.
    override func mouseDown(with event: NSEvent) {
        guard let textView, let controller, let layoutManager = textView.layoutManager,
              let container = textView.textContainer, layoutManager.numberOfGlyphs > 0 else {
            return
        }
        let pointInText = textView.convert(event.locationInWindow, from: nil)
        let y = pointInText.y - textView.textContainerOrigin.y
        let glyph = layoutManager.glyphIndex(for: NSPoint(x: 0, y: y), in: container)
        var lineGlyphs = NSRange()
        let fragment = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: &lineGlyphs)
        guard y >= fragment.minY, y < fragment.maxY else { return }
        controller.toggleFold(atDisplayCharacter: layoutManager.characterIndexForGlyph(at: lineGlyphs.location))
    }
}
