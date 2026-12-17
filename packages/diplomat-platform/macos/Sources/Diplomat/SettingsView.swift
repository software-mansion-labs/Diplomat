import SwiftUI
import AppKit
import DiplomatCore

/// The Settings screen, in place of the panel below the header: a sidebar of
/// `settings.json`'s pages with a search field over it, and the selected page, or what a
/// search found, beside it. Every setting persists through the Store.
struct SettingsView: View {
    @EnvironmentObject var store: Store
    @Binding var isPresented: Bool
    @State private var page: String
    @State private var query: String
    /// The rows whose long text is open.
    @State private var expanded: Set<String>
    /// The row a search result opened its page on, scrolled to once.
    @State private var target: String?

    /// The page the screen was last on, which it opens on next, for this launch.
    static var lastPage: String?
    static let searchPrompt = "Search"
    /// Where the panel's auto-fix banner opens Settings: the fixer's switch.
    static var autofixPage: String? { SettingsRegistry.page(holding: "prAutofixEnabled")?.id }

    init(isPresented: Binding<Bool>, page: String? = nil, query: String = "", expanded: Set<String> = []) {
        _isPresented = isPresented
        _page = State(initialValue: page ?? SettingsView.lastPage ?? SettingsRegistry.pages.first?.id ?? "")
        _query = State(initialValue: query)
        _expanded = State(initialValue: expanded)
    }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: SettingsMetrics.sidebar)
            Divider()
            pane.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { closeButton }
        .onChange(of: page) { _, id in SettingsView.lastPage = id }
        .task {
            await store.refreshAllocatorInstall()
            // Cheap local git fetch/compare, off the UI thread inside the Store.
            store.refreshUpdateStatus()
            store.refreshClaudeAccountReadings()
            await store.refreshStartup()
        }
    }

    /// Esc clears a search, else closes the screen.
    private var closeButton: some View {
        Button("") {
            if searching { query = "" } else { withAnimation(.easeInOut(duration: 0.15)) { isPresented = false } }
        }
        .keyboardShortcut(.cancelAction)
        .opacity(0)
        .accessibilityHidden(true)
    }

    private var sidebar: some View {
        let searching = searching
        let pages = searching ? SettingsRegistry.search(query, store).map(\.page) : SettingsRegistry.pages
        let selection = Binding<String?>(get: { searching ? nil : page },
                                         set: { if let id = $0 { open(id, row: nil) } })
        return VStack(spacing: 0) {
            SettingsSearchField(text: $query)
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 6)
            List(selection: selection) {
                ForEach(pages) { p in
                    Label {
                        Text(verbatim: p.title).font(.system(size: 13)).foregroundStyle(.primary)
                    } icon: {
                        Image(systemName: p.sfSymbol).foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    }
                    .padding(.vertical, 3)
                    .tag(p.id)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
    }

    @ViewBuilder private var pane: some View {
        if SettingsRegistry.pages.isEmpty {
            let why = CoreAssets.firstFailure ?? "settings.json was not found"
            SettingsStatusLine(status: SettingsStatus(text: "Settings could not be read: \(why)", tone: .bad))
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if searching {
            SettingsSearchResults(query: query, open: open)
        } else if let p = SettingsRegistry.page(page) ?? SettingsRegistry.pages.first {
            SettingsPageView(page: p, expanded: $expanded, target: $target).id(p.id)
        }
    }

    /// Shows page `id`, scrolled to `row`, whose long text opens when only it matched the search.
    private func open(_ id: String, row: String?) {
        if let row, let r = SettingsRegistry.row(row), !searchMatchesShortText(r) { expanded.insert(row) }
        query = ""
        target = row
        page = id
    }

    private func searchMatchesShortText(_ r: SettingsModel.Row) -> Bool {
        ([r.title, r.help].compactMap { $0 } + r.keywords).contains {
            $0.range(of: query.trimmingCharacters(in: .whitespacesAndNewlines),
                     options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
    }
}

/// The content column of a page or of search results: a grouped form held to
/// `SettingsMetrics.column`, centred in the pane.
struct SettingsForm<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        GeometryReader { geo in
            Form { content }
                .formStyle(.grouped)
                .contentMargins(.horizontal, max(0, (geo.size.width - SettingsMetrics.column) / 2),
                                for: .scrollContent)
        }
    }
}

/// One page: its title, blurb and state, then each block as a section.
struct SettingsPageView: View {
    let page: SettingsModel.Page
    @Binding var expanded: Set<String>
    @Binding var target: String?

    var body: some View {
        ScrollViewReader { proxy in
            SettingsForm {
                ForEach(Array(page.blocks.enumerated()), id: \.offset) { i, block in
                    SettingsSection(page: page, block: block, first: i == 0, expanded: $expanded)
                }
            }
            .onAppear {
                guard let row = target else { return }
                target = nil
                // After the form has laid its rows out.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { proxy.scrollTo(row, anchor: .top) }
            }
        }
    }
}

struct SettingsSection: View {
    let page: SettingsModel.Page
    let block: SettingsModel.Block
    let first: Bool
    @Binding var expanded: Set<String>
    @EnvironmentObject var store: Store

    var body: some View {
        let rows = block.rows.filter { SettingsRegistry.visible($0, store) }
        Section {
            ForEach(rows) { row in
                SettingsRowView(row: row, expanded: $expanded).id(row.id)
            }
        } header: {
            VStack(alignment: .leading, spacing: 0) {
                if first {
                    SettingsPageHeader(title: page.title, blurb: page.blurb,
                                       state: SettingsRegistry.pageStates[page.id]?(store))
                        .padding(.bottom, block.title == nil ? 6 : 22)
                }
                if let title = block.title {
                    Text(verbatim: title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)
                }
            }
        } footer: {
            if let footer = block.footer {
                Text(verbatim: footer).font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// A page's title, what it is for, its state, and a change config.json refused.
struct SettingsPageHeader: View {
    let title: String
    let blurb: String
    var state: SettingsStatus?
    @EnvironmentObject var store: Store

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: title).font(.system(size: 22, weight: .bold)).foregroundStyle(.primary)
            Text(verbatim: blurb).font(.system(size: 13)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let state {
                SettingsStatusLine(status: state).padding(.top, 2)
            }
            if store.configSaveFailed {
                SettingsStatusLine(status: SettingsStatus(text: SettingsView.unsavedLine, tone: .bad))
                    .padding(.top, 2)
            }
        }
        .padding(.top, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension SettingsView {
    /// What a page says while the last change to config.json did not land.
    static var unsavedLine: String {
        "Couldn't save the last change to \(AppConfig.url.path), so it has no effect until it is made again."
    }
}

struct SettingsSearchField: NSViewRepresentable {
    @Binding var text: String

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = SettingsView.searchPrompt
        field.stringValue = text
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        if field.stringValue != text { field.stringValue = text }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ note: Notification) {
            if let field = note.object as? NSSearchField { text.wrappedValue = field.stringValue }
        }
    }
}

/// What a search found, grouped by page, each row with its current value; a click opens
/// its page at it.
struct SettingsSearchResults: View {
    let query: String
    let open: (_ page: String, _ row: String?) -> Void
    @EnvironmentObject var store: Store

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let hits = SettingsRegistry.search(q, store)
        let count = hits.reduce(0) { $0 + $1.rows.count }
        let blurb = hits.isEmpty ? "No settings match “\(q)”."
            : "\(count) setting\(count == 1 ? "" : "s") on \(hits.count) page\(hits.count == 1 ? "" : "s") match “\(q)”."
        SettingsForm {
            if hits.isEmpty {
                Section {} header: { SettingsPageHeader(title: SettingsView.searchPrompt, blurb: blurb) }
            }
            ForEach(Array(hits.enumerated()), id: \.element.id) { i, hit in
                Section {
                    ForEach(hit.rows) { row in
                        SettingsResultRow(title: SettingsSearchText.highlight(row.title, q, size: 13),
                                          subtitle: SettingsSearchText.snippet(row, q, store).map {
                                              SettingsSearchText.highlight($0, q, size: 12)
                                          },
                                          value: SettingsRegistry.summary(row, store)) {
                            open(hit.page.id, row.id)
                        }
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 0) {
                        if i == 0 {
                            SettingsPageHeader(title: SettingsView.searchPrompt, blurb: blurb).padding(.bottom, 22)
                        }
                        Text(verbatim: hit.page.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)
                    }
                }
            }
        }
    }
}

@MainActor
enum SettingsSearchText {
    /// `text` with each occurrence of `q` in semibold primary.
    static func highlight(_ text: String, _ q: String, size: CGFloat) -> AttributedString {
        var out = AttributedString(text)
        out.font = .system(size: size)
        var from = out.startIndex
        while from < out.endIndex,
              let r = out[from...].range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) {
            out[r].font = .system(size: size, weight: .semibold)
            out[r].foregroundColor = .primary
            from = r.upperBound
        }
        return out
    }

    /// The line under a result: its help, or the sentence of its long text that matched, or
    /// for a match on a keyword alone, the keyword.
    static func snippet(_ row: SettingsModel.Row, _ q: String, _ s: Store) -> String? {
        func has(_ t: String?) -> Bool { t?.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        let help = SettingsRegistry.filled(row.help, s)
        if has(row.title) || has(help) { return help }
        if let more = SettingsRegistry.filled(row.more, s), has(more) {
            return more.split(separator: ".").map { $0.trimmingCharacters(in: .whitespaces) }
                .first(where: has).map { $0 + "." } ?? help
        }
        return row.keywords.first(where: has).map { "Also found as “\($0)”" } ?? help
    }
}

struct SettingsResultRow: View {
    let title: AttributedString
    let subtitle: AttributedString?
    let value: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                    if let subtitle {
                        Text(subtitle).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let value {
                    Text(verbatim: value).font(.system(size: 13)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 200, alignment: .trailing)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}