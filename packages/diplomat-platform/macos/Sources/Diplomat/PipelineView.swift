import SwiftUI
import AppKit
import DiplomatCore

/// The Pipeline screen: the last sync's open issues and PRs of the root the header picked
/// as cards on `PipelineGraph`'s grid, Only mine and a lane filter, and the picked cards'
/// actions and detail.
///
/// Draws `store.pipelineShown`, as the Linux twin does. The switches are in Settings; the
/// agent work the pipeline asks for is managed from the Agent-tasks list like any other ask.
struct PipelineView: View {
    @EnvironmentObject var store: Store
    @Binding var isPresented: Bool

    /// nil shows every group.
    @State private var lane: PipelineLane?
    @State private var graph: PipelineGraphModel
    @State private var actionError: String?
    @FocusState private var focused: Bool

    static let detailWidth: CGFloat = 320
    static let detailMinHeight: CGFloat = 120

    /// Seeded only by the headless renders and the self-tests.
    @MainActor
    init(isPresented: Binding<Bool>, seedLane: PipelineLane? = nil, graph: PipelineGraphModel? = nil) {
        _isPresented = isPresented
        _lane = State(initialValue: seedLane)
        _graph = State(initialValue: graph ?? PipelineGraphModel())
    }

    var body: some View {
        let picked = store.selectedRoot
        let off = store.pipelineEnabled && !store.pipelineOn(picked)
        let rooted = store.pipelineShown
        let result = store.pipelineMineOnly ? rooted.map(PipelineView.mineOnly) : rooted
        let layout = result.map { PipelineLayout.make($0, lane: lane) } ?? PipelineLayout()
        return VStack(alignment: .leading, spacing: 8) {
            header(off ? nil : result)
            statusLine(result)
            if store.pipelineEnabled, let error = store.pipelineError {
                banner(error, tint: .red)
            }
            ForEach(result?.notices ?? [], id: \.self) { notice in
                banner(notice, tint: .orange)
            }
            // On `rooted`: with none of the cards the operator's, Only mine stays to switch off.
            if !off, let rooted, let result, !rooted.items.isEmpty {
                let chosen = PipelineView.chosen(result, layout, graph.selection)
                HStack(spacing: 5) {
                    mineChip
                    Divider().frame(height: 14).padding(.horizontal, 2)
                    laneChips(result.items)
                    Spacer(minLength: 8)
                    legend
                    PipelineZoomChip(graph: graph)
                }
                HStack(alignment: .top, spacing: 12) {
                    graphView(result, layout)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    // The actions stay put above the detail, unless too short a window leaves
                    // the detail no room: then the column scrolls whole.
                    ViewThatFits(in: .vertical) {
                        VStack(spacing: 8) {
                            actions(result, chosen)
                            ViewThatFits(in: .vertical) {
                                detail(result, chosen)
                                ScrollView(.vertical) { detail(result, chosen) }
                            }
                            .frame(minHeight: PipelineView.detailMinHeight, idealHeight: PipelineView.detailMinHeight,
                                   maxHeight: .infinity, alignment: .top)
                        }
                        ScrollView(.vertical) {
                            VStack(spacing: 8) {
                                actions(result, chosen)
                                detail(result, chosen)
                            }
                        }
                    }
                    .frame(width: PipelineView.detailWidth, alignment: .topLeading)
                }
            } else {
                Text(PipelineView.emptyText(enabled: store.pipelineEnabled, synced: result != nil,
                                            repo: PRRef.rootLabel(picked, roots: store.roots),
                                            unread: result?.unread.contains { $0.lowercased() == picked.key } == true,
                                            off: off))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .cardChrome(padding: 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
            guard result != nil else { return .ignored }
            let (dx, dy) = PipelineView.arrows[press.key] ?? (0, 0)
            guard let next = layout.step(from: graph.selection.anchor, dx: dx, dy: dy) else { return .ignored }
            graph.selection.pick(next)
            graph.reveal(next, in: layout)
            return .handled
        }
        .onAppear { focused = true }
        .onChange(of: graph.selection) { actionError = nil }
        .onChange(of: result?.items.map(\.id)) { _, ids in graph.selection.keep(Set(ids ?? [])) }
        .task { await store.loadPipelineLast() }
    }

    static let arrows: [KeyEquivalent: (Int, Int)] = [.leftArrow: (-1, 0), .rightArrow: (1, 0),
                                                       .upArrow: (0, -1), .downArrow: (0, 1)]

    /// Kept in view around the card an arrow selects. Twin of `SCROLL_MARGIN`.
    static let scrollMargin: CGFloat = 20

    /// `repo`: the picked root's label; `unread`: the last sync read it in part; `notMine`: it
    /// has cards, but Only mine hides them all; `off`: the pipeline is switched off for it.
    /// Twin of `pipelineview.empty_text`.
    static func emptyText(enabled: Bool, synced: Bool, repo: String, unread: Bool = false,
                          notMine: Bool = false, off: Bool = false) -> String {
        if notMine {
            return "Nothing in \(repo) is yours: no issue or PR you opened or are assigned. "
                + "Turn Only mine off to see everyone's."
        }
        if !enabled {
            return "The pipeline is off. Switched on in Settings, it rates every open issue and your own PRs, "
                + "sends the ones within their repo's limit down the fast track and shows them here."
        }
        if off {
            return "The pipeline is off for \(repo). Switch it on in Settings → Pipeline → Repos."
        }
        guard synced else {
            return "Nothing read yet: the first sync lists every open issue and PR of the repo roots "
                + "and the tracked Linear teams here."
        }
        if unread {
            return "The last sync did not read all of \(repo), and found no open issue or PR in what it did."
        }
        return "The last sync found no open issue or PR in \(repo)."
    }

    /// `result` cut to what picking `root` (a `LocalRepo.key`) shows: each group with a card
    /// in it, a Linear issue's being its team's repo, or with none in any of `roots`, whole.
    /// Twin of `pipelineview.in_root`.
    static func inRoot(_ result: PipelineTickResult, root: String, roots: Set<String>,
                       teams: [PipelineSettings.LinearTeam]) -> PipelineTickResult {
        let group = PipelineLayout.groups(result.graph.nodes, result.graph.edges)
        var picked = Set<String>(), rooted = Set<String>()
        for item in result.items {
            let at = item.source == .linear
                ? teams.first { $0.key.lowercased() == item.repo.lowercased() }?.repo.lowercased() ?? ""
                : item.repo.lowercased()
            if at == root { picked.insert(group[item.id] ?? item.id) }
            if roots.contains(at) { rooted.insert(group[item.id] ?? item.id) }
        }
        func shown(_ id: String) -> Bool {
            picked.contains(group[id] ?? id) || !rooted.contains(group[id] ?? id)
        }
        var out = result
        out.items = result.items.filter { shown($0.id) }
        out.graph.nodes = result.graph.nodes.filter { shown($0.id) }
        out.graph.edges = result.graph.edges.filter { shown($0.from) && shown($0.to) }
        return out
    }

    /// `result` cut to each group with a card of the operator's (`mine`), whole. Twin of
    /// `pipelineview.mine_only`.
    static func mineOnly(_ result: PipelineTickResult) -> PipelineTickResult {
        let group = PipelineLayout.groups(result.graph.nodes, result.graph.edges)
        let kept = Set(result.items.filter { $0.mine == true }.map { group[$0.id] ?? $0.id })
        func shown(_ id: String) -> Bool { kept.contains(group[id] ?? id) }
        var out = result
        out.items = result.items.filter { shown($0.id) }
        out.graph.nodes = result.graph.nodes.filter { shown($0.id) }
        out.graph.edges = result.graph.edges.filter { shown($0.from) && shown($0.to) }
        return out
    }

    // MARK: - Header and status

    private func header(_ result: PipelineTickResult?) -> some View {
        HStack(spacing: 6) {
            Image(systemName: PipelineView.symbol).foregroundStyle(.secondary)
            Text("Pipeline").font(.subheadline.bold())
            PipelineCountPill(count: result?.items.count ?? 0)
            Spacer()
            PipelineActionChip(symbol: "arrow.triangle.2.circlepath",
                               text: store.pipelineSyncing ? "Syncing…" : "Sync now",
                               tint: .accentColor,
                               enabled: store.pipelineEnabled && !store.pipelineSyncing) {
                store.syncPipelineNow()
            }
            Button { withAnimation(.easeInOut(duration: 0.15)) { isPresented = false } } label: {
                Text("Done").bold()
            }
            .buttonStyle(.borderless)
            .keyboardShortcut(.cancelAction)
        }
    }

    static let symbol = "point.3.connected.trianglepath.dotted"

    private func statusLine(_ result: PipelineTickResult?) -> some View {
        let tint: Color = !store.pipelineEnabled ? .secondary
            : store.pipelineError != nil ? .red
            : (result?.notices.isEmpty == false ? .orange : .green)
        return HStack(spacing: 6) {
            Circle().fill(tint).frame(width: 7, height: 7)
            Text(PipelineView.statusText(result, store: store)).font(.system(size: 11)).foregroundStyle(.secondary)
            if store.pipelineSyncing { ProgressView().controlSize(.mini) }
            Spacer()
        }
    }

    static func statusText(_ result: PipelineTickResult?, store: Store) -> String {
        let last = result.map { "last sync \(PipelineTint.syncTime($0.at))" } ?? "not synced yet"
        guard store.pipelineEnabled else { return "Off: switch the pipeline on in Settings · \(last)" }
        let roots = store.roots.filter(store.pipelineOn).count
        let teams = store.pipelineTeamsRead.map(\.key)
        var read = "Open issues and PRs of \(roots) repo root\(roots == 1 ? "" : "s")"
        if !teams.isEmpty { read += " and Linear \(teams.joined(separator: ", "))" }
        let off = [(store.pipelineRate, "rating"), (store.pipelineFix, "fixes"),
                   (store.pipelineFastTrack, "fast track"), (store.pipelineMerge, "merges"),
                   (store.pipelineFracture, "splits")].filter { !$0.0 }.map(\.1)
        let doing = off.isEmpty ? "" : " · \(off.joined(separator: ", ")) off"
        return "\(read) · \(last) · every \(Fmt.duration(Store.pipelineSyncInterval))\(doing)"
    }

    private func banner(_ message: String, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10)).foregroundStyle(tint)
            Text(message).font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .cardChrome(fill: tint.opacity(0.14))
    }

    // MARK: - Lanes

    private func laneChips(_ items: [PipelineItem]) -> some View {
        let counts = Dictionary(grouping: items, by: \.lane).mapValues(\.count)
        return HStack(spacing: 4) {
            PipelineLaneChip(text: "All", count: items.count, tint: .accentColor, on: lane == nil) {
                lane = nil
            }
            ForEach(PipelineView.lanes, id: \.self) { l in
                PipelineLaneChip(text: PipelineTint.word(l), count: counts[l] ?? 0,
                                 tint: PipelineTint.lane(l), on: lane == l) {
                    lane = lane == l ? nil : l
                }
            }
        }
    }

    static let lanes: [PipelineLane] = [.fast, .human, .unrated, .fractured, .done]

    private var mineChip: some View {
        PipelineLaneChip(symbol: "person.fill", text: "Only mine", tint: .accentColor, on: store.pipelineMineOnly) {
            store.pipelineMineOnly.toggle()
        }
        .tooltip(PipelineView.mineTip)
    }

    static let mineTip = "Show only the groups with an issue or PR you opened or are assigned"

    /// A writable open issue not split yet, with no PR fixing it, whose code a sync can read
    /// (`Store.pipelineRooted`). Twin of `pipelineview.can_fracture`.
    static func canFracture(_ item: PipelineItem, edges: [PipelineGraph.Edge], rooted: Bool) -> Bool {
        item.kind == .issue && item.writable && rooted && [.unrated, .human, .candidate].contains(item.stage)
            && !edges.contains { $0.kind == .child && $0.from == item.id }
    }

    /// Whether a sync would rate `item` when asked. Twin of `pipelineview.can_rate`.
    static func canRate(_ item: PipelineItem, me: String, rooted: Bool) -> Bool {
        guard item.state == "open" || item.state == "draft" else { return false }
        if item.kind == .pr { return !me.isEmpty && item.author?.lowercased() == me.lowercased() }
        return rooted
    }

    static func canStartFix(_ item: PipelineItem) -> Bool {
        item.kind == .issue && item.stage == .candidate && item.writable
    }

    /// Twin of `pipelineview.can_take_over`.
    static func canTakeOver(_ item: PipelineItem) -> Bool {
        item.takenOver != true && item.writable && (item.state == "open" || item.state == "draft")
            && [.unrated, .human].contains(item.stage)
    }

    private var legend: some View {
        HStack(spacing: 10) {
            ForEach([PipelineGraph.EdgeKind.fixes, .child, .stacked], id: \.self) { kind in
                HStack(spacing: 4) {
                    Canvas { ctx, size in
                        var path = Path()
                        path.move(to: CGPoint(x: 0, y: size.height / 2))
                        path.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                        ctx.stroke(path, with: .color(PipelineTint.edge(kind)), style: PipelineTint.stroke(kind))
                    }
                    .frame(width: 22, height: 6)
                    Text(PipelineTint.word(kind)).font(.system(size: 9.5)).foregroundStyle(.secondary)
                }
            }
        }
        .fixedSize()
    }

    // MARK: - The graph

    @Environment(\.isImageRendering) private var isImageRendering

    @ViewBuilder
    private func graphView(_ result: PipelineTickResult, _ layout: PipelineLayout) -> some View {
        if layout.cards.isEmpty {
            Text(result.items.isEmpty
                 ? PipelineView.emptyText(enabled: store.pipelineEnabled, synced: true,
                                          repo: PRRef.rootLabel(store.selectedRoot, roots: store.roots), notMine: true)
                 : "No group has a card in this lane.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardChrome(padding: 6)
        } else if isImageRendering {
            // `ImageRenderer` proposes no height: the graph's own, cut at the edge if too wide.
            PipelineViewport(layout: layout, badges: PipelineView.badges(layout, store.pipelineBadges), graph: graph)
                .frame(height: layout.size.height * graph.zoom)
        } else {
            PipelineViewport(layout: layout, badges: PipelineView.badges(layout, store.pipelineBadges), graph: graph) {
                focused = true
            }
        }
    }

    /// Each card's queue badge by its item's id, so a redraw parses no id.
    static func badges(_ layout: PipelineLayout, _ byIdentity: [String: Store.PipelineBadge]) -> [String: Store.PipelineBadge] {
        guard !byIdentity.isEmpty else { return [:] }
        return Dictionary(layout.cards.compactMap { card in byIdentity[Store.pipelineIdentity(card.item.id)].map { (card.item.id, $0) } },
                          uniquingKeysWith: { first, _ in first })
    }

    // MARK: - The picked cards

    /// `result`'s items `selection` holds, in the graph's reading order, any a lane hides last.
    static func chosen(_ result: PipelineTickResult, _ layout: PipelineLayout,
                       _ selection: PipelineSelection) -> [PipelineItem] {
        let order = Dictionary(layout.cards.enumerated().map { ($1.item.id, $0) }, uniquingKeysWith: { first, _ in first })
        return result.items.enumerated().filter { selection.ids.contains($0.element.id) }
            .sorted { (order[$0.element.id] ?? .max, $0.offset) < (order[$1.element.id] ?? .max, $1.offset) }
            .map(\.element)
    }

    /// Why each Start fix queued nothing.
    static func fixErrors(_ answers: [(PipelineItem, String?)]) -> String? {
        if answers.count == 1 { return answers[0].1 }
        let lines = answers.compactMap { item, why in why.map { "\(item.label): \($0)" } }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private func act(_ action: PipelineAction, on items: [PipelineItem]) {
        let error = PipelineView.act(action, on: items, store: store)
        if action == .fix { actionError = error }
    }

    static func act(_ action: PipelineAction, on items: [PipelineItem], store: Store) -> String? {
        let ids = items.map(\.id)
        switch action {
        case .open: items.forEach(PipelineDetail.open)
        case .rate: store.forcePipeline(rate: ids)
        case .fracture: store.forcePipeline(fracture: ids)
        case .fix: return fixErrors(items.map { ($0, store.startPipelineFix($0)) })
        case .takeover: store.forcePipeline(takeover: ids)
        case .revoke: store.forcePipeline(revoke: ids)
        }
        return nil
    }

    @ViewBuilder
    private func actions(_ result: PipelineTickResult, _ chosen: [PipelineItem]) -> some View {
        if chosen.count > 1 {
            PipelineGroupActions(each: chosen.map { PipelineActions($0, in: result, store: store) },
                                 error: actionError) { act($0, on: $1) }
        } else {
            single(chosen.first, in: result)
        }
    }

    private func single(_ item: PipelineItem?, in result: PipelineTickResult) -> PipelineActions {
        guard let item else { return PipelineActions(item: nil) }
        var actions = PipelineActions(item, in: result, store: store)
        actions.error = actionError
        actions.act = { act($0, on: [item]) }
        return actions
    }

    static let severalHint = "⌘-click adds or drops a card, ⇧-click a run of them, ⇧-drag an area."

    @ViewBuilder
    private func detail(_ result: PipelineTickResult, _ chosen: [PipelineItem]) -> some View {
        if chosen.count > 1 {
            PipelineSelectedList(items: chosen, pick: { graph.selection.pick($0) },
                                 clear: { graph.selection = PipelineSelection() })
        } else if let item = chosen.first {
            PipelineDetail(item: item,
                           events: result.events.filter { $0.item == item.id }.reversed(),
                           badge: store.pipelineBadges[Store.pipelineIdentity(item.id)],
                           close: { graph.selection = PipelineSelection() })
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("SELECTED").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                    .kerning(0.5)
                Text("Select a card for its rating, why it is not moving, who may act on it "
                     + "and what happened to it so far.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(PipelineView.severalHint)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .cardChrome(padding: 8)
        }
    }
}

// MARK: - Layout

/// `PipelineGraph`'s columns as they are, its rows packed per connected group, groups one
/// below another in the order of their first row. A lane filter keeps every group with a
/// card in that lane, whole.
struct PipelineLayout {
    struct Card {
        let item: PipelineItem
        let frame: CGRect
    }

    /// `path` runs from the source's right side to the base of `arrow`, whose tip touches
    /// the target's left side.
    struct Link {
        let edge: PipelineGraph.Edge
        let path: Path
        let arrow: Path
    }

    var cards: [Card] = []
    var links: [Link] = []
    /// One behind each group.
    var bands: [CGRect] = []
    var size: CGSize = .zero

    static let cardSize = CGSize(width: 170, height: 88)
    static let columnGap: CGFloat = 40
    static let rowGap: CGFloat = 14
    static let groupGap: CGFloat = 12
    static let inset: CGFloat = 6
    static let arrowLength: CGFloat = 7
    static let arrowHalfWidth: CGFloat = 3.5
    /// The radius a connector turns at.
    static let corner: CGFloat = 6

    /// Each node's id -> a representative id of its connected component. Twin of
    /// `pipelineview.groups`.
    static func groups(_ nodes: [PipelineGraph.Node], _ edges: [PipelineGraph.Edge]) -> [String: String] {
        var parent = Dictionary(nodes.map { ($0.id, $0.id) }, uniquingKeysWith: { first, _ in first })
        func find(_ id: String) -> String {
            var root = id
            while let up = parent[root], up != root { root = up }
            return root
        }
        for edge in edges where parent[edge.from] != nil && parent[edge.to] != nil {
            let a = find(edge.from), b = find(edge.to)
            if a != b { parent[max(a, b)] = min(a, b) }
        }
        return Dictionary(uniqueKeysWithValues: parent.keys.map { ($0, find($0)) })
    }

    static func make(_ result: PipelineTickResult, lane: PipelineLane?) -> PipelineLayout {
        let items = Dictionary(result.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let nodes = result.graph.nodes.filter { items[$0.id] != nil }
        let group = PipelineLayout.groups(nodes, result.graph.edges)
        let edges = result.graph.edges.filter { group[$0.from] != nil && group[$0.to] != nil }
        let groups = Dictionary(grouping: nodes, by: { group[$0.id] ?? $0.id }).values
            .sorted { a, b in
                let ka = (a.map(\.row).min() ?? 0, a.map(\.column).min() ?? 0)
                let kb = (b.map(\.row).min() ?? 0, b.map(\.column).min() ?? 0)
                return ka != kb ? ka < kb : (a.map(\.id).min() ?? "") < (b.map(\.id).min() ?? "")
            }
            .filter { group in lane == nil || group.contains { items[$0.id]?.lane == lane } }

        var out = PipelineLayout()
        var frames: [String: CGRect] = [:]
        let w = cardSize.width, h = cardSize.height
        // Only a connector into column 0 has to come round through a gutter left of it.
        let first = Set(groups.joined().filter { $0.column <= 0 }.map(\.id))
        let left = edges.contains { first.contains($0.to) } ? inset + columnGap / 2 : inset
        var top = inset
        for group in groups {
            let rows = Array(Set(group.map(\.row))).sorted()
            let index = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1, $0) })
            var band = CGRect.null
            for node in group.sorted(by: { ($0.row, $0.column) < ($1.row, $1.column) }) {
                guard let item = items[node.id] else { continue }
                let frame = CGRect(x: left + CGFloat(max(0, node.column)) * (w + columnGap),
                                   y: top + CGFloat(index[node.row] ?? 0) * (h + rowGap),
                                   width: w, height: h)
                frames[node.id] = frame
                out.cards.append(Card(item: item, frame: frame))
                band = band.union(frame)
            }
            out.bands.append(band.insetBy(dx: -inset / 2 - 1, dy: -inset / 2 - 1))
            top = band.maxY + rowGap + groupGap
        }
        out.links = links(edges.filter { frames[$0.from] != nil && frames[$0.to] != nil }, frames)
        let maxX = (out.cards.map(\.frame.maxX) + out.links.map(\.path.boundingRect.maxX)).max() ?? 0
        let maxY = (out.cards.map(\.frame.maxY) + out.links.map(\.path.boundingRect.maxY)).max() ?? 0
        out.size = CGSize(width: maxX + inset, height: maxY + inset)
        return out
    }

    /// The card an arrow `dx`/`dy` moves the selection to: of the cards that way, the one in
    /// the nearest row, then column. None that way keeps `selected`; none selected among the
    /// cards picks the first. Twin of `pipelineview.step`.
    func step(from selected: String?, dx: Int, dy: Int) -> String? {
        func key(_ card: Card, _ at: CGRect) -> (CGFloat, CGFloat, CGFloat, CGFloat) {
            (abs(card.frame.minY - at.minY), abs(card.frame.minX - at.minX), card.frame.minY, card.frame.minX)
        }
        guard let at = cards.first(where: { $0.item.id == selected })?.frame else {
            return cards.min { key($0, .zero) < key($1, .zero) }?.item.id
        }
        let ahead = cards.filter {
            dy != 0 ? ($0.frame.minY - at.minY) * CGFloat(dy) > 0 : ($0.frame.minX - at.minX) * CGFloat(dx) > 0
        }
        return ahead.min { key($0, at) < key($1, at) }?.item.id ?? selected
    }

    /// The cards `rect` touches, in reading order. Twin of `pipelineview.hits`.
    func hits(_ rect: CGRect) -> [String] {
        cards.filter { $0.frame.intersects(rect) }.map(\.item.id)
    }

    /// Each edge from its source's right side to its target's left side, never across a
    /// card: into the next column one curve through the gutter between; anything else out
    /// into the source's gutter, along the middle of the gap between card rows (above the
    /// source's row toward a target above it, else below), and in through the target's
    /// gutter. Connectors sharing a side spread along it in the order they head off to or
    /// come in from.
    private static func links(_ edges: [PipelineGraph.Edge], _ frames: [String: CGRect]) -> [Link] {
        let src = edges.map { frames[$0.from]! }, dst = edges.map { frames[$0.to]! }
        func next(_ i: Int) -> Bool { abs(dst[i].minX - src[i].maxX - columnGap) < 0.5 }
        func gap(_ i: Int) -> CGFloat {
            dst[i].minY < src[i].minY ? src[i].minY - rowGap / 2 : src[i].maxY + rowGap / 2
        }
        func ports(out: Bool) -> [CGFloat] {
            var ys = [CGFloat](repeating: 0, count: edges.count)
            let shares = Dictionary(grouping: edges.indices, by: { out ? edges[$0].from : edges[$0].to })
            for share in shares.values {
                func toward(_ i: Int) -> (CGFloat, CGFloat, Int) {
                    let far = out ? dst[i] : src[i]
                    return (next(i) ? far.midY : gap(i), far.minX, i)
                }
                for (n, i) in share.sorted(by: { toward($0) < toward($1) }).enumerated() {
                    let card = out ? src[i] : dst[i]
                    ys[i] = card.minY + card.height * CGFloat(n + 1) / CGFloat(share.count + 1)
                }
            }
            return ys
        }
        let y0 = ports(out: true), y1 = ports(out: false)
        return edges.indices.map { i in
            let start = CGPoint(x: src[i].maxX, y: y0[i]), tip = CGPoint(x: dst[i].minX, y: y1[i])
            let end = CGPoint(x: tip.x - arrowLength, y: tip.y)
            var path = Path()
            if next(i) {
                let mid = (start.x + end.x) / 2
                path.move(to: start)
                path.addCurve(to: end, control1: CGPoint(x: mid, y: start.y),
                              control2: CGPoint(x: mid, y: end.y))
            } else {
                let run = gap(i), out = src[i].maxX + columnGap / 2, into = dst[i].minX - columnGap / 2
                path = rounded([start, CGPoint(x: out, y: start.y), CGPoint(x: out, y: run),
                                CGPoint(x: into, y: run), CGPoint(x: into, y: end.y), end])
            }
            var arrow = Path()
            arrow.move(to: tip)
            arrow.addLine(to: CGPoint(x: end.x, y: tip.y - arrowHalfWidth))
            arrow.addLine(to: CGPoint(x: end.x, y: tip.y + arrowHalfWidth))
            arrow.closeSubpath()
            return Link(edge: edges[i], path: path, arrow: arrow)
        }
    }

    /// Straight runs through `points`, each corner rounded at `corner` or half the shorter
    /// run beside it.
    private static func rounded(_ points: [CGPoint]) -> Path {
        func toward(_ at: CGPoint, _ other: CGPoint) -> CGPoint {
            let length = hypot(other.x - at.x, other.y - at.y)
            guard length > 0 else { return at }
            let t = min(corner, length / 2) / length
            return CGPoint(x: at.x + (other.x - at.x) * t, y: at.y + (other.y - at.y) * t)
        }
        var path = Path()
        path.move(to: points[0])
        for i in points.indices.dropFirst().dropLast() {
            path.addLine(to: toward(points[i], points[i - 1]))
            path.addQuadCurve(to: toward(points[i], points[i + 1]), control: points[i])
        }
        path.addLine(to: points[points.count - 1])
        return path
    }
}

// MARK: - Zoom, pan and the picked cards

enum PipelineZoom {
    static let range: ClosedRange<CGFloat> = 0.3...2
    /// One wheel notch's factor.
    static let step: CGFloat = 1.1

    static func clamped(_ zoom: CGFloat) -> CGFloat { min(max(zoom, range.lowerBound), range.upperBound) }

    /// Twin of `pipelineview.zoomed`.
    static func zoomed(_ zoom: CGFloat, notches: CGFloat) -> CGFloat { clamped(zoom * pow(step, notches)) }

    /// A card whole; without its title; its stage alone.
    enum Detail { case full, compact, glance }

    /// Twin of `pipelineview.zoom_detail`.
    static func detail(_ zoom: CGFloat) -> Detail { zoom >= 0.8 ? .full : zoom >= 0.5 ? .compact : .glance }

    /// How much a card's chips grow to keep their size on screen, as far as its detail level
    /// allows. Twin of `pipelineview.pill_scale`.
    static func pillScale(_ zoom: CGFloat) -> CGFloat { pillScale(detail(zoom), grow: 1 / zoom) }

    static func pillScale(_ detail: Detail, grow: CGFloat) -> CGFloat {
        switch detail {
        case .full: return 1
        case .compact: return min(grow, 1.8)
        case .glance: return min(grow, 2.4)
        }
    }

    /// `1 / zoom`, at least 1, in 5% steps: what a card's chips and lines grow by to keep their
    /// size on screen. A zoom between two steps leaves every card as it is.
    static func grow(_ zoom: CGFloat) -> CGFloat { max(1, pow(1.05, (-log(zoom) / log(1.05)).rounded())) }

    /// The scales a line too wide for its card tries. Twin of `pipelineview.fit_scale`.
    static func steps(_ scale: CGFloat, down: CGFloat) -> [CGFloat] {
        Array(sequence(first: scale) { $0 * 0.85 }.prefix { $0 > down }) + [down]
    }
}

/// The picked cards, and the anchor a ⇧-click runs from and an arrow steps from.
struct PipelineSelection: Equatable {
    var ids: Set<String> = []
    var anchor: String?

    /// A plain click, a ⌘-click, a ⇧-click.
    enum Click { case plain, toggle, range }

    /// `order`: the cards shown, in reading order. Twin of `pipelineview.click_select`.
    mutating func click(_ id: String, _ how: Click, order: [String]) {
        switch how {
        case .plain:
            pick(id)
        case .toggle:
            if ids.remove(id) == nil { ids.insert(id) }
            anchor = id
        case .range:
            guard let from = anchor.flatMap(order.firstIndex), let to = order.firstIndex(of: id) else {
                ids.insert(id)
                anchor = id
                return
            }
            ids.formUnion(order[min(from, to)...max(from, to)])
        }
    }

    mutating func pick(_ id: String) {
        ids = [id]
        anchor = id
    }

    mutating func keep(_ shown: Set<String>) {
        ids.formIntersection(shown)
        if let anchor, !shown.contains(anchor) { self.anchor = nil }
    }
}

private struct PipelineViewport: View {
    let layout: PipelineLayout
    let badges: [String: Store.PipelineBadge]
    let graph: PipelineGraphModel
    var pressed: () -> Void = {}
    @Environment(\.isImageRendering) private var isImageRendering

    var body: some View {
        let zoom = graph.zoom, pan = graph.pan
        let lit = graph.selection.ids.union(graph.band.map { layout.hits($0) } ?? [])
        Color.clear
            .overlay(alignment: .topLeading) {
                PipelineCanvas(layout: layout, badges: badges, selected: lit, zoom: zoom, shown: graph.shown(layout)) {
                    graph.selection.pick($0)
                }
                .offset(x: pan.x, y: pan.y)
            }
            .overlay(alignment: .topLeading) {
                if let band = graph.band {
                    Rectangle().fill(Color.accentColor.opacity(0.1))
                        .overlay(Rectangle().strokeBorder(Color.accentColor.opacity(0.8), lineWidth: 1))
                        .frame(width: band.width * zoom, height: band.height * zoom)
                        .offset(x: band.minX * zoom + pan.x, y: band.minY * zoom + pan.y)
                }
            }
            .clipped()
            .overlay {
                if !isImageRendering {
                    PipelineMouse(layout: layout, graph: graph, zoom: zoom, pan: pan, pressed: pressed)
                }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                graph.room = size
                graph.fit(layout)
            }
            .onChange(of: layout.size) { graph.fit(layout) }
    }
}

/// The graph's mouse, over all of its room: the wheel and a pinch zoom about the pointer, a
/// drag pans, a ⇧-drag bands cards into the selection, and a click picks as
/// `PipelineSelection.Click` says, ⇧ before ⌘.
private struct PipelineMouse: NSViewRepresentable {
    let layout: PipelineLayout
    let graph: PipelineGraphModel
    /// Read so a zoom or a pan moves the cards' tooltips.
    let zoom: CGFloat
    let pan: CGPoint
    let pressed: () -> Void

    func makeNSView(context: Context) -> PipelineMouseView { PipelineMouseView() }

    func updateNSView(_ view: PipelineMouseView, context: Context) {
        view.layout = layout
        view.graph = graph
        view.pressed = pressed
        view.tip(zoom: zoom, pan: pan)
    }
}

final class PipelineMouseView: NSView, NSViewToolTipOwner {
    var layout = PipelineLayout()
    var graph: PipelineGraphModel?
    var pressed: () -> Void = {}
    private var down: (point: CGPoint, flags: NSEvent.ModifierFlags)?
    private var dragging = false
    private var tips: [(rect: CGRect, text: String)] = []

    /// A press that moves no further than this is a click.
    static let slop: CGFloat = 3
    static let pointsPerNotch: CGFloat = 50

    /// Sees the app's scrolls before AppKit routes them: it hands a trackpad's on to the scroll
    /// view around the graph.
    private var wheels: Any?
    private var gestureOver = false

    override var isFlipped: Bool { true }

    private func point(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let wheels { NSEvent.removeMonitor(wheels) }
        wheels = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, self.owns(event) else { return event }
            self.scrollWheel(with: event)
            return nil
        }
    }

    deinit {
        if let wheels { NSEvent.removeMonitor(wheels) }
    }

    private func owns(_ event: NSEvent) -> Bool {
        PipelineMouseView.owns(over: event.window === window && window?.contentView?.hitTest(event.locationInWindow) === self,
                               phase: event.phase, momentum: event.momentumPhase, gestureOver: &gestureOver)
    }

    /// Whether a scroll is the graph's: one `over` it, or of a trackpad scroll that began over it.
    /// `over`, a hit test of the whole window, is read only for a wheel's notch or a gesture's start.
    static func owns(over: @autoclosure () -> Bool, phase: NSEvent.Phase, momentum: NSEvent.Phase,
                     gestureOver: inout Bool) -> Bool {
        guard !phase.isEmpty || !momentum.isEmpty else { return over() }
        if !phase.isDisjoint(with: [.began, .mayBegin]) { gestureOver = over() }
        return gestureOver
    }

    override func scrollWheel(with event: NSEvent) {
        // Coasting would carry the zoom on past where the fingers stopped.
        guard let graph, event.momentumPhase.isEmpty else { return }
        let notches = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / PipelineMouseView.pointsPerNotch
            : event.scrollingDeltaY
        graph.zoom(to: PipelineZoom.zoomed(graph.zoom, notches: notches), at: point(event), layout)
    }

    override func magnify(with event: NSEvent) {
        guard let graph else { return }
        graph.zoom(to: graph.zoom * (1 + event.magnification), at: point(event), layout)
    }

    override func mouseDown(with event: NSEvent) {
        pressed()
        down = (point(event), event.modifierFlags)
        dragging = false
    }

    /// ⇧ bands, ⌘ alone does nothing, no modifier pans.
    private static func drags(_ flags: NSEvent.ModifierFlags) -> (band: Bool, pan: Bool) {
        (flags.contains(.shift), flags.intersection([.shift, .command]).isEmpty)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let graph, let down else { return }
        let now = point(event), drags = PipelineMouseView.drags(down.flags)
        if !dragging {
            guard hypot(now.x - down.point.x, now.y - down.point.y) > PipelineMouseView.slop else { return }
            dragging = true
            if drags.pan { NSCursor.closedHand.push() }
        }
        if drags.band || drags.pan { graph.drag(from: down.point, to: now, band: drags.band, ended: false, layout) }
    }

    override func mouseUp(with event: NSEvent) {
        guard let graph, let down else { return }
        self.down = nil
        let drags = PipelineMouseView.drags(down.flags)
        if dragging {
            dragging = false
            if drags.band || drags.pan { graph.drag(from: down.point, to: point(event), band: drags.band, ended: true, layout) }
            if drags.pan { NSCursor.pop() }
        } else {
            graph.click(at: down.point, drags.band ? .range : down.flags.contains(.command) ? .toggle : .plain, layout)
        }
    }

    func tip(zoom: CGFloat, pan: CGPoint) {
        removeAllToolTips()
        tips = layout.cards.compactMap { card in
            let rect = CGRect(x: card.frame.minX * zoom + pan.x, y: card.frame.minY * zoom + pan.y,
                              width: card.frame.width * zoom, height: card.frame.height * zoom)
            return rect.intersects(bounds) ? (rect.intersection(bounds), PipelineTint.hover(card.item)) : nil
        }
        for tip in tips { addToolTip(tip.rect, owner: self, userData: nil) }
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
              userData data: UnsafeMutableRawPointer?) -> String {
        tips.first { $0.rect.contains(point) }?.text ?? ""
    }
}

private struct PipelineZoomChip: View {
    let graph: PipelineGraphModel

    var body: some View {
        PipelineActionChip(symbol: "magnifyingglass", text: "\(Int((graph.zoom * 100).rounded()))%",
                           tint: .secondary) { graph.reset() }
            .tooltip(PipelineView.zoomTip)
    }
}

extension PipelineView {
    static let zoomTip = "Scroll to zoom, drag to pan. Click for 100%"
}

// MARK: - Canvas

/// Laid out unzoomed and scaled whole, so a zoom moves no card; only what `shown` touches is drawn.
private struct PipelineCanvas: View {
    let layout: PipelineLayout
    let badges: [String: Store.PipelineBadge]
    let selected: Set<String>
    let zoom: CGFloat
    let shown: CGRect
    let select: (String) -> Void

    var body: some View {
        let detail = PipelineZoom.detail(zoom), grow = PipelineZoom.grow(zoom)
        ZStack(alignment: .topLeading) {
            ForEach(layout.bands.indices.filter { layout.bands[$0].intersects(shown) }, id: \.self) { i in
                let band = layout.bands[i]
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color.gray.opacity(0.07))
                    .frame(width: band.width, height: band.height)
                    .offset(x: band.minX, y: band.minY)
            }
            Canvas { ctx, _ in
                ctx.translateBy(x: -shown.minX, y: -shown.minY)
                for link in layout.links where link.path.boundingRect.union(link.arrow.boundingRect).intersects(shown) {
                    PipelineCanvas.draw(link, in: &ctx)
                }
            }
            .frame(width: shown.width, height: shown.height)
            .offset(x: shown.minX, y: shown.minY)
            ForEach(layout.cards.filter { $0.frame.intersects(shown) }, id: \.item.id) { card in
                PipelineCard(item: card.item, badge: badges[card.item.id],
                             selected: selected.contains(card.item.id), detail: detail, grow: grow) { select(card.item.id) }
                    .equatable()
                    .offset(x: card.frame.minX, y: card.frame.minY)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .scaleEffect(zoom, anchor: .topLeading)
    }

    static func draw(_ link: PipelineLayout.Link, in ctx: inout GraphicsContext) {
        let tint = PipelineTint.edge(link.edge.kind)
        ctx.stroke(link.path, with: .color(tint), style: PipelineTint.stroke(link.edge.kind))
        ctx.fill(link.arrow, with: .color(tint))
    }
}

// MARK: - A card

/// At its unzoomed size, its chips and lines grown by `grow` (`PipelineZoom.grow`).
private struct PipelineCard: View, Equatable {
    let item: PipelineItem
    let badge: Store.PipelineBadge?
    let selected: Bool
    let detail: PipelineZoom.Detail
    let grow: CGFloat
    let select: () -> Void

    static func == (a: PipelineCard, b: PipelineCard) -> Bool {
        a.item == b.item && a.badge == b.badge && a.selected == b.selected && a.detail == b.detail && a.grow == b.grow
    }

    var body: some View {
        let laneTint = PipelineTint.lane(item.lane)
        let shape = RoundedRectangle(cornerRadius: 5)
        let line = grow
        let size = PipelineLayout.cardSize
        return content
            .padding(.leading, 6 + 3 * line).padding(.trailing, 7).padding(.vertical, 6)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(shape.fill(Color(nsColor: .controlBackgroundColor)))
            .background(shape.fill(laneTint.opacity(0.08)).padding(-0.5))
            .overlay(alignment: .leading) {
                Rectangle().fill(laneTint.opacity(item.lane == .done ? 0.5 : 0.9)).frame(width: 3 * line)
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(selected ? Color.accentColor : Color.gray.opacity(0.32),
                                        lineWidth: (selected ? 2 : 1) * line))
            .opacity(item.lane == .done ? 0.6 : 1)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, select)
    }

    @ViewBuilder
    private var content: some View {
        let pills = PipelineZoom.pillScale(detail, grow: grow)
        switch detail {
        case .full:
            VStack(alignment: .leading, spacing: 3) {
                head
                Text(item.title).font(.system(size: 10.5))
                    .lineLimit(2).truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                Spacer(minLength: 0)
                HStack(spacing: 3) {
                    rating
                    Spacer(minLength: 2)
                    PipelineStageChip(stage: item.stage)
                }
            }
        case .compact:
            VStack(alignment: .leading, spacing: 3) {
                PipelineCard.fitting(pills) { head }
                Spacer(minLength: 0)
                PipelineCard.fitting(pills) { PipelineStageChip(stage: item.stage) }
                PipelineCard.fitting(pills) { rating }
            }
        case .glance:
            PipelineCard.fitting(pills, down: 0.5) { PipelineStageChip(stage: item.stage) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// `make` scaled by the largest of `PipelineZoom.steps` that fits.
    private static func fitting<V: View>(_ scale: CGFloat, down: CGFloat = 1,
                                         @ViewBuilder _ make: @escaping () -> V) -> some View {
        let steps = PipelineZoom.steps(scale, down: down)
        return ViewThatFits(in: .horizontal) {
            ForEach(steps.indices, id: \.self) { i in
                PipelineScaled(scale: steps[i]) { make().scaleEffect(steps[i], anchor: .topLeading) }
            }
        }
    }

    private var head: some View {
        HStack(spacing: 4) {
            Image(systemName: PipelineTint.glyph(item))
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(PipelineTint.source(item.source))
            Text(item.label).font(.system(size: 10, weight: .semibold, design: .monospaced))
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 2)
            if item.hold != nil {
                Image(systemName: "hand.raised.fill").font(.system(size: 8.5))
                    .foregroundStyle(.orange)
            }
            if !item.writable {
                Image(systemName: "lock.fill").font(.system(size: 8)).foregroundStyle(.secondary)
            }
            if let badge { PipelineQueueBadge(badge: badge) }
        }
    }

    private var rating: some View {
        HStack(spacing: 3) {
            PipelineLevelBadge(letter: "R", level: item.rating?.risk)
            PipelineLevelBadge(letter: "C", level: item.rating?.complexity)
        }
    }
}

/// Room `scale` times its view's size, for the view drawn scaled as much: a new scale sets no text again.
private struct PipelineScaled: Layout {
    let scale: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(unscaled(proposal)) ?? .zero
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width / scale, height: bounds.height / scale))
    }

    private func unscaled(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: proposal.width.map { $0 / scale }, height: proposal.height.map { $0 / scale })
    }
}

// MARK: - The detail pane

struct PipelineDetail: View {
    let item: PipelineItem
    /// Newest first.
    let events: [PipelineEvent]
    let badge: Store.PipelineBadge?
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: PipelineTint.glyph(item))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(PipelineTint.source(item.source))
                Text(item.label).font(.system(size: 11, weight: .bold, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                    .tooltip(item.label)
                PipelineStageChip(stage: item.stage)
                Spacer(minLength: 4)
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .tooltip("Deselect")
            }
            Text(item.title).font(.system(size: 12, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Text(item.id).font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Color.accentColor)
                .lineLimit(1).truncationMode(.middle)
                .onTapGesture { PipelineDetail.open(item) }
                .tooltip(item.id)
            section("RATING") { rating }
            if let hold = item.hold {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "hand.raised.fill").font(.system(size: 9)).foregroundStyle(.orange)
                    Text(PipelineTint.held(hold)).font(.system(size: 10.5)).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .cardChrome(fill: Color.orange.opacity(0.13), padding: 5)
            }
            section("WHO MAY ACT") {
                Text(PipelineTint.access(item)).font(.system(size: 10.5))
                    .fixedSize(horizontal: false, vertical: true)
                if item.takenOver == true {
                    Text(PipelineDetail.takenOverLine(item)).font(.system(size: 10)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(PipelineTint.people(item)).font(.system(size: 10)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let head = item.headSha {
                    Text(headLine(head)).font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let badge {
                    HStack(spacing: 4) {
                        PipelineQueueBadge(badge: badge)
                        Text(badge == .agent ? "an agent is on it" : "its work is queued")
                            .font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
            }
            section("TRAVERSAL") { traversal }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .cardChrome(padding: 8)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary).kerning(0.5)
            content()
        }
    }

    @ViewBuilder
    private var rating: some View {
        HStack(spacing: 4) {
            PipelineLevelBadge(letter: "risk", level: item.rating?.risk)
            PipelineLevelBadge(letter: "complexity", level: item.rating?.complexity)
            Text(PipelineTint.ratedBy(item)).font(.system(size: 10)).foregroundStyle(.secondary)
        }
        if let why = item.why, !why.isEmpty {
            Text(why).font(.system(size: 10.5)).italic()
                .fixedSize(horizontal: false, vertical: true)
        }
        if let floor = item.floor {
            HStack(spacing: 4) {
                Text("diff floor").font(.system(size: 10)).foregroundStyle(.secondary)
                PipelineLevelBadge(letter: "R", level: floor.risk)
                PipelineLevelBadge(letter: "C", level: floor.complexity)
            }
        }
    }

    static func open(_ item: PipelineItem) {
        if let url = URL(string: item.id) { NSWorkspace.shared.open(url) }
    }

    private func headLine(_ head: String) -> String {
        let short = String(head.prefix(7))
        guard let clean = item.cleanAt else { return "head \(short) · no clean marker" }
        return clean == head ? "head \(short) · clean at it"
            : "head \(short) · clean at \(clean.prefix(7)), an older head"
    }

    /// Twin of `pipelineview.taken_over_line`.
    static func takenOverLine(_ item: PipelineItem) -> String {
        "Taken over: neither its rating nor its " + (item.kind == .pr ? "diff floor" : "triage") + " holds it"
    }

    @ViewBuilder
    private var traversal: some View {
        if events.isEmpty {
            Text("Nothing logged for it yet.").font(.system(size: 10)).foregroundStyle(.secondary)
        }
        ForEach(Array(events.prefix(PipelineDetail.eventsShown).enumerated()), id: \.offset) { _, event in
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(PipelineTint.ago(event.at)).font(.system(size: 9).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 26, alignment: .trailing)
                Text(event.kind.rawValue).font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(PipelineTint.event(event.kind))
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 3)
                        .fill(PipelineTint.event(event.kind).opacity(0.14)))
                    .fixedSize()
                Text(event.detail).font(.system(size: 10.5))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .tooltip(event.at.formatted(date: .abbreviated, time: .shortened))
        }
        if events.count > PipelineDetail.eventsShown {
            Text("\(events.count - PipelineDetail.eventsShown) older in ~/.diplomat/pipeline/log.jsonl")
                .font(.system(size: 9.5)).foregroundStyle(.secondary)
        }
    }

    private static let eventsShown = 14
}

// MARK: - Several cards picked

private struct PipelineSelectedList: View {
    let items: [PipelineItem]
    let pick: (String) -> Void
    let clear: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Text("\(items.count) SELECTED").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                    .kerning(0.5)
                Spacer(minLength: 4)
                Button(action: clear) {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .tooltip("Deselect all")
            }
            ForEach(items, id: \.id) { item in
                Button { pick(item.id) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: PipelineTint.glyph(item))
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(PipelineTint.source(item.source))
                        Text(item.label).font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .lineLimit(1).truncationMode(.middle)
                            .fixedSize()
                        Text(item.title).font(.system(size: 10.5)).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.tail)
                        Spacer(minLength: 2)
                        PipelineStageChip(stage: item.stage)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .tooltip(PipelineTint.hover(item))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .cardChrome(padding: 8)
    }
}
// MARK: - The actions card

/// The actions card's buttons, in its order.
enum PipelineAction: CaseIterable {
    case open, rate, fracture, fix, takeover, revoke

    var symbol: String {
        switch self {
        case .open: return "arrow.up.right.square"
        case .rate: return "gauge.with.needle"
        case .fracture: return "square.split.2x2"
        case .fix: return "wrench.and.screwdriver"
        case .takeover: return "checkmark.shield"
        case .revoke: return "xmark.shield"
        }
    }

    var tint: Color {
        switch self {
        case .open, .rate: return .accentColor
        case .fracture: return .purple
        case .fix: return .green
        case .takeover, .revoke: return .pink
        }
    }

    /// Its text, but where it is asked already.
    var word: String {
        switch self {
        case .open: return "Open"
        case .rate: return "Rate now"
        case .fracture: return "Fracture"
        case .fix: return "Start fix"
        case .takeover: return "Authorize takeover"
        case .revoke: return "Revoke takeover"
        }
    }

    /// Its text once asked; nil for one a sync is not asked for.
    var asked: String? {
        switch self {
        case .open, .fix: return nil
        case .rate: return "Rate asked"
        case .fracture: return "Fracture asked"
        case .takeover: return "Takeover asked"
        case .revoke: return "Revoke asked"
        }
    }
}

/// The selected card's actions, each always in its place: one that does not apply to it,
/// or that something stops, greyed out with why.
struct PipelineActions: View {
    let item: PipelineItem?
    var badge: Store.PipelineBadge?
    /// The master switch: off, a force would wait for a sync that never comes.
    var enabled = false
    var forcedRate = false
    var forcedFracture = false
    var forcedTakeover = false
    var forcedRevoke = false
    var ban: String?
    var banUnread: String?
    var canRate = false
    var canFracture = false
    /// The fix effect is known: a Linear issue's text comes only with a sync's.
    var canStartFix = false
    var fixUnknown = ""
    var error: String?
    var act: (PipelineAction) -> Void = { _ in }

    static let selectFirst = "Select a card to act on it"

    /// Why an action is off before anything about the item: no card, an action that does
    /// not apply to it (`otherwise`), the pipeline off.
    private func gate(_ applies: Bool, _ otherwise: String) -> String? {
        item == nil ? PipelineActions.selectFirst : !applies ? otherwise : !enabled ? "The pipeline is off" : nil
    }

    /// Why work on the card stops a split or a fix.
    private var busy: String? { badge.map { $0 == .agent ? "An agent is on it" : "Its work is queued" } }

    var rateEnabled: Bool { canRate && enabled && !forcedRate && banUnread == nil && item?.rateRefused == nil }
    var rateTip: String {
        gate(canRate, "Only for your open PR, or an open issue whose code a sync can read")
            ?? banUnread ?? item?.rateRefused
            ?? "Queue its rating from a sync started now, past the ones a sync asks for itself"
    }
    var fractureEnabled: Bool {
        canFracture && enabled && !forcedFracture && badge == nil && banUnread == nil && item?.fractureRefused == nil
    }
    var fractureTip: String {
        gate(canFracture, "Only for an open issue Diplomat may write to, not split or being fixed, whose code a sync can read")
            ?? banUnread ?? item?.fractureRefused ?? busy ?? "Split it into low-complexity child issues in a sync started now"
    }
    var fixApplies: Bool { item.map(PipelineView.canStartFix) ?? false }
    var fixEnabled: Bool {
        fixApplies && enabled && canStartFix && badge == nil && !forcedFracture && !forcedRevoke && ban == nil
    }
    var fixTip: String {
        gate(fixApplies, "Only for a candidate issue Diplomat may write to")
            ?? ban ?? (canStartFix ? nil : fixUnknown) ?? busy
            ?? (forcedFracture ? "A split is asked for it" : forcedRevoke ? "A revoke is asked for it" : nil)
            ?? "Queue its fix now, past its retry backoff"
    }
    var takeoverApplies: Bool { item.map(PipelineView.canTakeOver) ?? false }
    var takeoverEnabled: Bool {
        takeoverApplies && enabled && !forcedTakeover && banUnread == nil && item?.takeoverRefused == nil
    }
    var takeoverTip: String {
        gate(takeoverApplies, item?.takenOver == true ? "It is taken over"
                : "Only for an open item Diplomat may write to, unrated or left to a person")
            ?? banUnread ?? item?.takeoverRefused ?? (item?.kind == .pr
                ? "Hand it to Diplomat in a sync started now: reviewed until clean and merged, whatever its rating or diff floor"
                : "Hand it to Diplomat in a sync started now: a fix candidate whatever its rating or triage")
    }
    /// Taken over, or a takeover asked, which a revoke withdraws.
    var revokeApplies: Bool { item?.takenOver == true || forcedTakeover || forcedRevoke }
    var revokeEnabled: Bool { revokeApplies && enabled && !forcedRevoke }
    var revokeTip: String {
        gate(revokeApplies, "Only for an item taken over, or whose takeover is asked")
            ?? (item?.takenOver == true
                ? "Take it back from Diplomat in a sync started now" + (item?.kind == .pr ? ": off the fast track" : "")
                : "Withdraw the takeover asked, before or during its sync")
    }

    func on(_ action: PipelineAction) -> Bool {
        switch action {
        case .open: return item != nil
        case .rate: return rateEnabled
        case .fracture: return fractureEnabled
        case .fix: return fixEnabled
        case .takeover: return takeoverEnabled
        case .revoke: return revokeEnabled
        }
    }

    func tip(_ action: PipelineAction) -> String {
        switch action {
        case .open: return item == nil ? PipelineActions.selectFirst : ""
        case .rate: return rateTip
        case .fracture: return fractureTip
        case .fix: return fixTip
        case .takeover: return takeoverTip
        case .revoke: return revokeTip
        }
    }

    func applies(_ action: PipelineAction) -> Bool {
        switch action {
        case .open: return item != nil
        case .rate: return canRate
        case .fracture: return canFracture
        case .fix: return fixApplies
        case .takeover: return takeoverApplies
        case .revoke: return revokeApplies
        }
    }

    func asked(_ action: PipelineAction) -> Bool {
        switch action {
        case .open, .fix: return false
        case .rate: return forcedRate
        case .fracture: return forcedFracture
        case .takeover: return forcedTakeover
        case .revoke: return forcedRevoke
        }
    }

    var body: some View {
        PipelineActionCard(label: item?.label, error: error, faces: PipelineAction.allCases.map { action in
            PipelineActionCard.Face(action: action, text: asked(action) ? action.asked ?? action.word : action.word,
                                    enabled: on(action), tip: tip(action)) { act(action) }
        })
    }
}

struct PipelineGroupActions: View {
    let each: [PipelineActions]
    var error: String?
    var act: (PipelineAction, [PipelineItem]) -> Void = { _, _ in }

    struct Pick: Equatable {
        let items: [PipelineItem]
        let text: String
        let tip: String
    }

    /// The text says on how many; with none, that it is asked already where it is so for every
    /// card it applies to. The tooltip says what it does, then why it skips the rest. Twin of
    /// `pipelineview._group_action`.
    func pick(_ action: PipelineAction) -> Pick {
        let all = each.compactMap(\.item)
        if action == .open {
            return Pick(items: all, text: "Open · \(all.count)", tip: "Opens all \(all.count) in the browser")
        }
        let on = each.filter { $0.on(action) }
        let applying = each.filter { $0.applies(action) }
        let asked = !applying.isEmpty && applying.allSatisfy { $0.asked(action) }
        let text = on.isEmpty ? (asked ? action.asked ?? action.word : action.word) : "\(action.word) · \(on.count)"
        func distinct(_ texts: [String]) -> [String] { texts.reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }
        var lines = on.isEmpty ? [] : ["\(on.count) of \(each.count): " + distinct(on.map { $0.tip(action) }).joined(separator: " / ")]
        let skipped = each.filter { !$0.on(action) }.map { $0.asked(action) ? "already asked" : $0.tip(action) }
        lines += distinct(skipped).map { why in "\(skipped.filter { $0 == why }.count) skipped: \(why)" }
        return Pick(items: on.compactMap(\.item), text: text, tip: lines.joined(separator: "\n"))
    }

    var body: some View {
        PipelineActionCard(label: "\(each.count) selected", error: error, faces: PipelineAction.allCases.map { action in
            let pick = pick(action)
            return PipelineActionCard.Face(action: action, text: pick.text, enabled: !pick.items.isEmpty,
                                           tip: pick.tip) { act(action, pick.items) }
        })
    }
}

private struct PipelineActionCard: View {
    struct Face {
        let action: PipelineAction
        let text: String
        let enabled: Bool
        let tip: String
        let run: () -> Void
    }

    let label: String?
    let error: String?
    let faces: [Face]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Text("ACTIONS").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary).kerning(0.5)
                Spacer(minLength: 4)
                if let label {
                    Text(label).font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            ForEach(Array(stride(from: 0, to: faces.count, by: 2)), id: \.self) { row in
                HStack(spacing: 6) {
                    ForEach(faces[row..<min(row + 2, faces.count)], id: \.action) { face in
                        PipelineActionButton(symbol: face.action.symbol, text: face.text, tint: face.action.tint,
                                             enabled: face.enabled, tip: face.tip, action: face.run)
                    }
                }
            }
            if let error {
                Text(error).font(.system(size: 10)).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .cardChrome(padding: 8)
    }
}

extension PipelineActions {
    /// `item`'s, as the screen gates them; what each does is the screen's to set.
    @MainActor
    init(_ item: PipelineItem, in result: PipelineTickResult, store: Store) {
        let id = item.id
        self.init(item: item,
                  badge: store.pipelineBadges[Store.pipelineIdentity(id)],
                  enabled: store.pipelineEnabled,
                  forcedRate: store.pipelineForce.rate.contains(id),
                  forcedFracture: store.pipelineForce.fracture.contains(id),
                  forcedTakeover: store.pipelineForce.takeover.contains(id),
                  forcedRevoke: store.pipelineForce.revoke.contains(id),
                  ban: store.pipelineBan(item),
                  banUnread: store.pipelineBanUnread,
                  canRate: store.pipelineCanRate(item),
                  canFracture: PipelineView.canFracture(item, edges: result.graph.edges,
                                                        rooted: store.pipelineRooted(item)),
                  canStartFix: store.pipelineFixEffect(for: item) != nil,
                  fixUnknown: store.pipelineFixUnknown(item))
    }
}

/// Half the actions card's width; grey while off. Drawn by SwiftUI alone, so a headless
/// `ImageRenderer` snapshot shows it.
private struct PipelineActionButton: View {
    let symbol: String
    let text: String
    let tint: Color
    let enabled: Bool
    let tip: String
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold))
                Text(text).font(.system(size: 11, weight: .semibold))
                    .lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(enabled ? tint : Color.secondary.opacity(0.7))
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 28)
            .background(shape.fill(enabled ? tint.opacity(0.14) : Color.gray.opacity(0.08)))
            .overlay(shape.strokeBorder(enabled ? tint.opacity(0.35) : Color.gray.opacity(0.18), lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .tooltip(tip)
    }
}

// MARK: - Small pieces

private struct PipelineLevelBadge: View {
    let letter: String
    let level: PipelineLevel?

    var body: some View {
        let tint = PipelineTint.level(level)
        return Text("\(letter) \(level.map(PipelineTint.word) ?? "?")")
            .font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 3).fill(tint.opacity(0.15)))
            .fixedSize()
    }
}

private struct PipelineStageChip: View {
    let stage: PipelineStage

    var body: some View {
        let tint = PipelineTint.stage(stage)
        return Text(stage.rawValue).font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(tint)
            .lineLimit(1)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.15)))
            .fixedSize()
    }
}

private struct PipelineQueueBadge: View {
    let badge: Store.PipelineBadge

    var body: some View {
        let agent = badge == .agent
        let tint: Color = agent ? .blue : .orange
        return HStack(spacing: 2) {
            Image(systemName: agent ? "cpu" : "clock").font(.system(size: 7.5, weight: .bold))
            Text(agent ? "agent" : "queued").font(.system(size: 8.5, weight: .bold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 4).padding(.vertical, 1)
        .background(Capsule().fill(tint.opacity(0.16)))
        .fixedSize()
    }
}

private struct PipelineLaneChip: View {
    var symbol: String?
    let text: String
    var count: Int?
    let tint: Color
    let on: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .semibold)) }
                Text(text).font(.system(size: 10, weight: .semibold))
                if let count {
                    Text("\(count)").font(.system(size: 9).monospacedDigit())
                        .padding(.horizontal, 4).padding(.vertical, 0.5)
                        .background(Capsule().fill(tint.opacity(on ? 0.25 : 0.12)))
                }
            }
            .foregroundStyle(on ? tint : Color.secondary)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Capsule().fill(tint.opacity(on ? 0.16 : 0.06)))
            .overlay(Capsule().stroke(tint.opacity(on ? 0.6 : 0.2), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}

/// A small button drawn by SwiftUI alone, so a headless `ImageRenderer` snapshot shows it.
private struct PipelineActionChip: View {
    let symbol: String?
    let text: String
    let tint: Color
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                if let symbol { Image(systemName: symbol).font(.system(size: 9, weight: .semibold)) }
                Text(text).font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 6).padding(.vertical, 2.5)
            .background(RoundedRectangle(cornerRadius: 5).fill(tint.opacity(0.12)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .fixedSize()
    }
}

private struct PipelineCountPill: View {
    let count: Int

    var body: some View {
        Text("\(count)").font(.system(size: 9).monospacedDigit())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill(Color.gray.opacity(0.15)))
    }
}

// MARK: - Colours and words

enum PipelineTint {
    static func level(_ l: PipelineLevel?) -> Color {
        switch l {
        case .low: return .green
        case .medium: return .orange
        case .high: return .red
        case nil: return .secondary
        }
    }

    static func word(_ l: PipelineLevel) -> String {
        switch l {
        case .low: return "low"
        case .medium: return "med"
        case .high: return "high"
        }
    }

    static func stage(_ s: PipelineStage) -> Color {
        switch s {
        case .unrated: return .secondary
        case .human: return .blue
        case .candidate, .fastTrack: return .green
        case .fractured: return .purple
        case .fixing: return .teal
        case .clean: return .mint
        case .cleared: return .indigo
        case .merged: return .purple
        case .closed: return .secondary
        }
    }

    static func lane(_ l: PipelineLane) -> Color {
        switch l {
        case .unrated: return .gray
        case .fast: return .green
        case .human: return .blue
        case .fractured: return .purple
        case .done: return .gray
        }
    }

    static func word(_ l: PipelineLane) -> String {
        switch l {
        case .unrated: return "Unrated"
        case .fast: return "Fast"
        case .human: return "Human"
        case .fractured: return "Fractured"
        case .done: return "Done"
        }
    }

    static func edge(_ k: PipelineGraph.EdgeKind) -> Color {
        switch k {
        case .fixes: return Color.primary.opacity(0.5)
        case .child: return Color.purple.opacity(0.75)
        case .stacked: return Color.orange.opacity(0.85)
        }
    }

    static func stroke(_ k: PipelineGraph.EdgeKind) -> StrokeStyle {
        switch k {
        case .fixes: return StrokeStyle(lineWidth: 1.4, lineCap: .round)
        case .child: return StrokeStyle(lineWidth: 1.3, lineCap: .butt, dash: [5, 3])
        case .stacked: return StrokeStyle(lineWidth: 1.7, lineCap: .round, dash: [0.1, 3.5])
        }
    }

    static func word(_ k: PipelineGraph.EdgeKind) -> String {
        switch k {
        case .fixes: return "fixes"
        case .child: return "child"
        case .stacked: return "stacked"
        }
    }

    static func event(_ k: PipelineEvent.Kind) -> Color {
        switch k {
        case .rated, .rerated, .labelled: return .blue
        case .fastTrack, .clean: return .green
        case .cleared: return .indigo
        case .merged, .fractured, .child: return .purple
        case .held: return .orange
        case .asked: return .teal
        case .takeover: return .pink
        case .error: return .red
        }
    }

    static func source(_ s: PipelineSource) -> Color {
        s == .linear ? .indigo : .primary
    }

    static func glyph(_ item: PipelineItem) -> String {
        if item.source == .linear { return "l.square.fill" }
        return item.kind == .pr ? "arrow.triangle.pull" : "smallcircle.filled.circle"
    }

    static func ratedBy(_ item: PipelineItem) -> String {
        switch item.ratedBy {
        case "label": return "from its labels"
        case "local": return "rated here"
        case nil: return "unrated"
        case let other?: return other
        }
    }

    static func access(_ item: PipelineItem) -> String {
        item.writable ? "Writable: Diplomat may label it and act on it."
            : "Read only: Diplomat shows it and writes nothing to it."
    }

    /// `By @bob · assigned to @carol`, a Linear name as it is. Twin of `pipelineview`'s WHO
    /// line.
    static func people(_ item: PipelineItem) -> String {
        func who(_ name: String) -> String { item.source == .linear ? name : "@\(name)" }
        var parts = item.author.flatMap { $0.isEmpty ? nil : ["by \(who($0))"] } ?? []
        parts.append(item.assignees.isEmpty ? "unassigned"
                     : "assigned to " + item.assignees.map(who).joined(separator: ", "))
        let text = parts.joined(separator: " · ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    static func hover(_ item: PipelineItem) -> String {
        let source: String
        switch item.source {
        case .linear: source = "Linear issue"
        case .gitlab: source = item.kind == .pr ? "GitLab MR" : "GitLab issue"
        case .github: source = item.kind == .pr ? "GitHub PR" : "GitHub issue"
        }
        return ([item.title, "\(source) · \(item.stage.rawValue) · \(word(item.lane).lowercased()) lane",
                 item.hold.map(held), item.id] as [String?]).compactMap { $0 }.joined(separator: "\n")
    }

    /// A hold as the card's tooltip and the detail pane say it, as on Linux.
    static func held(_ hold: String) -> String { "Held: \(hold)" }

    static func syncTime(_ date: Date, now: Date = Date()) -> String {
        guard !Calendar.current.isDate(date, inSameDayAs: now) else { return Fmt.clock(date) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM dd HH:mm"
        return f.string(from: date)
    }

    /// `now`, `12m`, `5h`, `3d`.
    static func ago(_ date: Date, now: Date = Date()) -> String {
        now.timeIntervalSince(date) < 60 ? "now" : Fmt.age(date, now: now)
    }
}
