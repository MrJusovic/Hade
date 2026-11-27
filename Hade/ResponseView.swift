//
//  ResponseView.swift
//  Hade
//
//  Sunucu yanıtını (status, süre, boyut, header, body) gösteren panel.
//

import SwiftUI

struct ResponseView: View {
    let response: ResponseResult?
    let isSending: Bool
    let errorMessage: String?
    var scriptConsole: [String] = []
    var scriptError: String? = nil

    @State private var selectedTab: Tab = .body
    @State private var prettyPrint = true
    /// Kullanıcının seçtiği görünüm dili; `nil` ise otomatik algılanır.
    @State private var languageOverride: SyntaxLanguage?
    @State private var viewer = CodeViewerController()
    @State private var bodyCache = ResponseBodyCache()
    @FocusState private var searchFieldFocused: Bool

    enum Tab: String, CaseIterable, Identifiable {
        case body = "Gövde"
        case headers = "Header"
        case console = "Konsol"
        var id: String { rawValue }
    }

    private var hasScriptOutput: Bool {
        !scriptConsole.isEmpty || scriptError != nil
    }

    private var availableTabs: [Tab] {
        hasScriptOutput ? [.body, .headers, .console] : [.body, .headers]
    }

    /// Seçili sekme kullanılabilir değilse Gövde'ye düşen güvenli seçim.
    private var tabSelection: Binding<Tab> {
        Binding(
            get: { availableTabs.contains(selectedTab) ? selectedTab : .body },
            set: { selectedTab = $0 }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isSending {
                centered {
                    ProgressView("İstek gönderiliyor…")
                }
            } else if let errorMessage {
                centered {
                    ContentUnavailableView {
                        Label("İstek başarısız", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(errorMessage)
                    }
                }
            } else if let response {
                statusBar(response)
                Divider()
                tabPicker
                Divider()
                content(for: response)
            } else {
                centered {
                    ContentUnavailableView(
                        "Henüz yanıt yok",
                        systemImage: "arrow.down.circle",
                        description: Text("Bir istek gönderin, yanıt burada görünecek.")
                    )
                }
            }
        }
        // Yeni yanıtta dil yeniden otomatik algılansın.
        .onChange(of: response?.id) {
            languageOverride = nil
        }
        .onChange(of: viewer.focusRequest) {
            // Arama çubuğu bu güncellemede eklenmiş olabilir; odağı bir sonraki turda ver.
            Task { @MainActor in
                searchFieldFocused = true
            }
        }
    }

    private func renderedBody(_ response: ResponseResult) -> ResponseBodyCache.Rendered {
        bodyCache.rendered(for: response, language: languageOverride, prettyPrint: prettyPrint)
    }

    // MARK: - Alt bileşenler

    private func statusBar(_ response: ResponseResult) -> some View {
        HStack(spacing: 16) {
            HStack(spacing: 6) {
                Circle()
                    .fill(Color(tintName: response.statusTintName))
                    .frame(width: 8, height: 8)
                Text("\(response.statusCode)")
                    .fontWeight(.bold)
                Text(response.statusText)
                    .foregroundStyle(.secondary)
            }
            Label(Format.duration(response.durationMs), systemImage: "clock")
                .foregroundStyle(.secondary)
            Label(Format.size(response.byteCount), systemImage: "shippingbox")
                .foregroundStyle(.secondary)
            Spacer()
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var tabPicker: some View {
        HStack {
            Picker("", selection: tabSelection) {
                ForEach(availableTabs) { tab in
                    if tab == .console, scriptError != nil {
                        Label(tab.rawValue, systemImage: "exclamationmark.triangle.fill").tag(tab)
                    } else {
                        Text(tab.rawValue).tag(tab)
                    }
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Spacer()

            if tabSelection.wrappedValue == .body, let response {
                bodyControls(for: response)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func bodyControls(for response: ResponseResult) -> some View {
        let rendered = renderedBody(response)

        if viewer.isHighlightingSkipped {
            Text("Büyük yanıt: renklendirme kapalı")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Picker("Görünüm", selection: $languageOverride) {
            Text("Otomatik (\(bodyCache.detectedLanguage(for: response).label))")
                .tag(SyntaxLanguage?.none)
            Divider()
            ForEach(SyntaxLanguage.allCases) { language in
                Text(language.label).tag(SyntaxLanguage?.some(language))
            }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .controlSize(.small)
        .fixedSize()
        .help("Görünüm dili: renklendirme ve düğüm katlama buna göre yapılır")

        if rendered.canPrettyPrint {
            Toggle("Biçimlendir", isOn: $prettyPrint)
                .toggleStyle(.switch)
                .controlSize(.small)
        }

        Group {
            if viewer.hasFoldableRegions {
                Button {
                    viewer.collapseAll()
                } label: {
                    Label("Tümünü Daralt", systemImage: "rectangle.compress.vertical")
                }
                .help("Tüm düğümleri daralt")

                Button {
                    viewer.expandAll()
                } label: {
                    Label("Tümünü Genişlet", systemImage: "rectangle.expand.vertical")
                }
                .help("Tüm düğümleri genişlet")
            }

            Button {
                viewer.showSearch()
            } label: {
                Label("Ara", systemImage: "magnifyingglass")
            }
            .keyboardShortcut("f", modifiers: .command)
            .help("Yanıtta ara (⌘F)")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)

        Button {
            copyToClipboard(rendered.text)
        } label: {
            Label("Kopyala", systemImage: "doc.on.doc")
        }
        .buttonStyle(.borderless)
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)

            TextField("Yanıtta ara", text: $viewer.query)
                .textFieldStyle(.plain)
                .focused($searchFieldFocused)
                .onSubmit { viewer.nextMatch() }
                .onExitCommand { viewer.closeSearch() }
                .onKeyPress(.return, phases: .down) { press in
                    // ⇧↩ önceki eşleşme; düz ↩ onSubmit ile sonraki.
                    guard press.modifiers.contains(.shift) else { return .ignored }
                    viewer.previousMatch()
                    return .handled
                }

            Text(viewer.matchSummary)
                .font(.caption.monospacedDigit())
                .foregroundStyle(viewer.hasInvalidPattern ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                .lineLimit(1)

            Toggle(isOn: $viewer.caseSensitive) {
                Text("Aa")
            }
            .help("Büyük/küçük harfe duyarlı")

            Toggle(isOn: $viewer.useRegex) {
                Text(".*")
            }
            .help("Düzenli ifade (regex)")

            Divider()
                .frame(height: 14)

            Button {
                viewer.previousMatch()
            } label: {
                Image(systemName: "chevron.up")
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(viewer.matchCount == 0)
            .help("Önceki eşleşme (⇧⌘G)")

            Button {
                viewer.nextMatch()
            } label: {
                Image(systemName: "chevron.down")
            }
            .keyboardShortcut("g", modifiers: .command)
            .disabled(viewer.matchCount == 0)
            .help("Sonraki eşleşme (⌘G)")

            Button {
                viewer.closeSearch()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .help("Aramayı kapat (Esc)")
        }
        .toggleStyle(.button)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.bar)
    }

    @ViewBuilder
    private func content(for response: ResponseResult) -> some View {
        switch tabSelection.wrappedValue {
        case .body:
            let rendered = renderedBody(response)
            VStack(spacing: 0) {
                if viewer.isSearchVisible {
                    searchBar
                    Divider()
                }
                CodeViewer(
                    text: rendered.text,
                    language: rendered.language,
                    contentID: rendered.id,
                    controller: viewer
                )
            }
        case .headers:
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(response.headers.enumerated()), id: \.offset) { _, pair in
                        HStack(alignment: .top, spacing: 12) {
                            Text(pair.0)
                                .fontWeight(.medium)
                                .frame(width: 200, alignment: .leading)
                            Text(pair.1)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Spacer()
                        }
                        .font(.system(.callout, design: .monospaced))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        Divider()
                    }
                }
            }
        case .console:
            consoleContent
        }
    }

    private var consoleContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if let scriptError {
                    Label(scriptError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
                ForEach(Array(scriptConsole.enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(line)
                            .textSelection(.enabled)
                    }
                }
                if scriptConsole.isEmpty && scriptError == nil {
                    Text("Script çıktısı yok.")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(.callout, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    private func centered<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack {
            Spacer()
            content()
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

/// Yanıt gövdesinin algılanan dilini ve biçimlendirilmiş metnini önbellekler; böylece her
/// SwiftUI çiziminde JSON/XML yeniden ayrıştırılmaz.
final class ResponseBodyCache {
    struct Rendered {
        /// Yanıt + dil + biçimlendirme birleşimini tanımlar (görüntüleyicinin içerik kimliği).
        let id: String
        let text: String
        let language: SyntaxLanguage

        var canPrettyPrint: Bool { language == .json || language == .xml }
    }

    private var detected: (responseID: UUID, language: SyntaxLanguage)?
    private var rendered: Rendered?

    func detectedLanguage(for response: ResponseResult) -> SyntaxLanguage {
        if let detected, detected.responseID == response.id { return detected.language }
        let language = response.detectedLanguage
        detected = (response.id, language)
        return language
    }

    func rendered(for response: ResponseResult, language override: SyntaxLanguage?, prettyPrint: Bool) -> Rendered {
        let language = override ?? detectedLanguage(for: response)
        let id = "\(response.id.uuidString)|\(language.rawValue)|\(prettyPrint)"
        if let rendered, rendered.id == id { return rendered }
        let result = Rendered(
            id: id,
            text: response.formattedBody(as: language, prettyPrint: prettyPrint),
            language: language
        )
        rendered = result
        return result
    }
}
