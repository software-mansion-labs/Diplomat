import Foundation
import Observation

// Not in PipelineView.swift: DiplomatCore's `Observation` would shadow the module that
// `@Observable` expands to.

/// Apart from the view so a self-test can drive and read it.
@MainActor @Observable
final class PipelineGraphModel {
    var selection: PipelineSelection
    var zoom: CGFloat
    /// Where the zoomed graph's top-left sits in its room: zero or less each way.
    var pan: CGPoint = .zero
    /// A ⇧-drag's rectangle while it runs, in the graph's unzoomed points.
    var band: CGRect?
    var room: CGSize = .zero
    @ObservationIgnored private var panFrom: CGPoint?

    init(selected: [String] = [], zoom: CGFloat = 1) {
        selection = PipelineSelection(ids: Set(selected), anchor: selected.last)
        self.zoom = PipelineZoom.clamped(zoom)
    }

    func graphPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - pan.x) / zoom, y: (point.y - pan.y) / zoom)
    }

    func zoom(to new: CGFloat, at point: CGPoint, _ layout: PipelineLayout) {
        let under = graphPoint(point)
        zoom = PipelineZoom.clamped(new)
        pan = CGPoint(x: point.x - under.x * zoom, y: point.y - under.y * zoom)
        fit(layout)
    }

    /// The part of the graph in its room, unzoomed; all of it until the room is known.
    func shown(_ layout: PipelineLayout) -> CGRect {
        let all = CGRect(origin: .zero, size: layout.size)
        guard room != .zero else { return all }
        let rect = CGRect(x: -pan.x / zoom, y: -pan.y / zoom, width: room.width / zoom, height: room.height / zoom)
            .intersection(all)
        return rect.isNull ? .zero : rect
    }

    func reset() {
        zoom = 1
        pan = .zero
    }

    /// No room shown past the graph's far edges, and a graph narrower or shorter than its
    /// room at its top-left.
    func fit(_ layout: PipelineLayout) {
        let w = layout.size.width * zoom, h = layout.size.height * zoom
        pan = CGPoint(x: min(0, max(pan.x, room.width - w)), y: min(0, max(pan.y, room.height - h)))
    }

    func click(at point: CGPoint, _ how: PipelineSelection.Click, _ layout: PipelineLayout) {
        let at = graphPoint(point)
        if let card = layout.cards.first(where: { $0.frame.contains(at) }) {
            selection.click(card.item.id, how, order: layout.cards.map(\.item.id))
        } else if how == .plain {
            selection = PipelineSelection()
        }
    }

    func drag(from start: CGPoint, to now: CGPoint, band banding: Bool, ended: Bool, _ layout: PipelineLayout) {
        if banding {
            let a = graphPoint(start), b = graphPoint(now)
            let rect = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
            band = ended ? nil : rect
            if ended { selection.ids.formUnion(layout.hits(rect)) }
        } else {
            let from = panFrom ?? pan
            panFrom = ended ? nil : from
            pan = CGPoint(x: from.x + now.x - start.x, y: from.y + now.y - start.y)
            fit(layout)
        }
    }

    /// Pans just enough to show `id`'s card with `PipelineView.scrollMargin` around it.
    func reveal(_ id: String, in layout: PipelineLayout) {
        guard let frame = layout.cards.first(where: { $0.item.id == id })?.frame else { return }
        let shown = CGRect(x: frame.minX * zoom + pan.x, y: frame.minY * zoom + pan.y,
                           width: frame.width * zoom, height: frame.height * zoom)
            .insetBy(dx: -PipelineView.scrollMargin, dy: -PipelineView.scrollMargin)
        // Its top-left wins where the room is smaller than it.
        func by(_ low: CGFloat, _ high: CGFloat, _ room: CGFloat) -> CGFloat {
            let back = high > room ? room - high : 0
            return low + back < 0 ? -low : back
        }
        pan.x += by(shown.minX, shown.maxX, room.width)
        pan.y += by(shown.minY, shown.maxY, room.height)
        fit(layout)
    }
}
