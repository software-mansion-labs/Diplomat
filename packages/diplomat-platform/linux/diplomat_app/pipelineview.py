"""The Pipeline screen: ``Store.pipeline_result`` of the root the header picked as a graph of
cards, and the selected cards' detail. The layout, stages and lanes are the core's, drawn as
they come. The macOS twin is ``PipelineView.swift``.
"""

from __future__ import annotations

import math
from dataclasses import dataclass
from datetime import datetime

from PySide6.QtCore import QEvent, QPointF, QRectF, QSize, Qt, QUrl, Signal
from PySide6.QtGui import (
    QColor,
    QDesktopServices,
    QFont,
    QFontMetricsF,
    QKeySequence,
    QPainter,
    QPainterPath,
    QPalette,
    QPen,
    QPolygonF,
    QShortcut,
    QTextLayout,
    QTextOption,
)
from PySide6.QtWidgets import (
    QApplication,
    QButtonGroup,
    QFrame,
    QGridLayout,
    QHBoxLayout,
    QLabel,
    QPushButton,
    QScrollArea,
    QSizePolicy,
    QToolTip,
    QVBoxLayout,
    QWidget,
)

from diplomat_runtime import comms, pipeline, review
from diplomat_runtime.models import Fmt
from diplomat_runtime.prref import root_label, root_named
from . import glyphs
from .store import Store
from .widgets import ElidedLabel, GlyphLabel, ToggleChip, _draw_glyph, muted, plain_tooltip, tint_bg

#: assets/pipeline.json → labels.color.
TINT = "#5856D6"
_RED, _GREEN, _ORANGE, _BLUE, _PURPLE, _TEAL = (
    "#FF3B30", "#34C759", "#FF9500", "#0A84FF", "#AF52DE", "#30B0C7")
_GREY = glyphs.MUTED

#: `PipelineLevel`'s raw values.
LEVEL_TINT = {"low": _GREEN, "medium": _ORANGE, "high": _RED}
LEVEL_SHORT = {"low": "LOW", "medium": "MED", "high": "HIGH"}

#: `PipelineStage`'s raw values.
STAGE_TINT = {"unrated": _GREY, "human": _ORANGE, "candidate": TINT, "fractured": _TEAL,
              "fixing": _BLUE, "fast-track": TINT, "clean": TINT, "cleared": _GREEN,
              "merged": _PURPLE, "closed": _GREY}

#: The filter chips in order: "all", then `PipelineLane`'s raw values.
LANES = (("all", "All"), ("fast", "Fast"), ("human", "Human"), ("unrated", "Unrated"),
         ("fractured", "Fractured"), ("done", "Done"))
LANE_TINT = {"fast": TINT, "human": _ORANGE, "unrated": _GREY, "fractured": _TEAL,
             "done": _GREY}

#: `PipelineGraph.EdgeKind`'s raw values, in the edge key's order.
EDGE_STYLE = {"fixes": Qt.PenStyle.SolidLine, "child": Qt.PenStyle.DashLine,
              "stacked": Qt.PenStyle.DotLine}

#: `PipelineEvent.Kind`'s raw values.
EVENT_TINT = {"rated": _GREY, "labelled": _GREY, "fast-track": TINT, "clean": TINT,
              "rerated": _GREY, "cleared": _GREEN, "merged": _PURPLE, "held": _ORANGE,
              "fractured": _TEAL, "child": _TEAL, "asked": _BLUE, "takeover": TINT,
              "error": _RED}

#: A connector bends halfway across a column gap; MARGIN_X gives the outer columns that
#: room too.
CARD_W, CARD_H, RADIUS = 170, 88, 5
COL_GAP, ROW_GAP = 48, 16
MARGIN_X, MARGIN_Y = 28, 12
#: Kept in view around the card an arrow selects. Twin of ``PipelineView.scrollMargin``.
SCROLL_MARGIN = 20
ARROW = 7
DETAIL_W = 320
#: The graph's zoom range, and the factor one wheel notch zooms by. Twin of ``PipelineZoom``.
ZOOM_MIN, ZOOM_MAX = 0.3, 2.0
ZOOM_STEP = 1.1
#: How far a press moves before it is a drag, not a click.
DRAG_SLOP = 3

#: The actions, two to a row in this order, each by its text while no card is selected.
ACTIONS = {"open": "Open", "rate": "Rate now", "fracture": "Fracture", "fix": "Start fix",
           "takeover": "Authorize takeover", "revoke": "Revoke takeover"}
#: Why an item with a queue badge (:meth:`Store.pipeline_badges`) is neither split nor fixed now.
BUSY = {"agent": "An agent is on it", "queued": "Its work is queued"}


def _plain(text: str) -> QLabel:
    """Never markup: titles, names and holds come from GitHub, GitLab, Linear and the
    rater."""
    label = QLabel(text)
    label.setTextFormat(Qt.TextFormat.PlainText)
    return label


class _Wrapped(QLabel):
    """:func:`_plain`, wrapped, and broken inside a word wider than the line, as SwiftUI's
    ``Text`` is: QLabel's own word wrap widens the label to that word."""

    def __init__(self, text: str) -> None:
        super().__init__(text)
        self.setTextFormat(Qt.TextFormat.PlainText)
        self.setWordWrap(True)

    def _layout(self, width: float) -> tuple[QTextLayout, float]:
        layout = QTextLayout(self.text(), self.font())
        option = QTextOption()
        option.setWrapMode(QTextOption.WrapMode.WrapAtWordBoundaryOrAnywhere)
        layout.setTextOption(option)
        layout.beginLayout()
        height = 0.0
        while (line := layout.createLine()).isValid():
            line.setLineWidth(width)
            line.setPosition(QPointF(0, height))
            height += line.height()
        layout.endLayout()
        return layout, height

    def heightForWidth(self, width: int) -> int:  # noqa: N802
        m = self.contentsMargins()
        return math.ceil(self._layout(width - m.left() - m.right())[1]) + m.top() + m.bottom()

    def minimumSizeHint(self) -> QSize:  # noqa: N802
        return QSize(0, super().minimumSizeHint().height())

    def paintEvent(self, event) -> None:  # noqa: N802
        p = QPainter(self)
        p.setPen(self.palette().color(self.foregroundRole()))
        box = self.contentsRect()
        self._layout(box.width())[0].draw(p, QPointF(box.topLeft()))
        p.end()


def _chip(text: str, tint: str) -> QLabel:
    chip = _plain(text)
    chip.setStyleSheet(
        f"color: {tint}; background-color: {tint_bg(tint, 0.15)}; border-radius: 5px;"
        " padding: 1px 5px; font-size: 8px; font-weight: 700;"
    )
    return chip


def _action_button() -> QPushButton:
    btn = QPushButton()
    btn.setCursor(Qt.CursorShape.PointingHandCursor)
    btn.setMinimumHeight(28)
    btn.setSizePolicy(QSizePolicy.Policy.Expanding, QSizePolicy.Policy.Fixed)
    btn.setStyleSheet("font-size: 11px; font-weight: 600;")
    return btn


def _clear(layout) -> None:
    while layout.count():
        item = layout.takeAt(0)
        w = item.widget()
        if w is not None:
            # Hidden first: a show its layout queued this turn would open it as a window of its own.
            w.hide()
            w.setParent(None)
            w.deleteLater()
        elif item.layout() is not None:
            _clear(item.layout())


def open_url(url: str) -> None:
    QDesktopServices.openUrl(QUrl(url))


def _clock(iso: str | None) -> str:
    when = comms.parse_iso(iso or "")
    if when is None:
        return "—"
    today = when.astimezone().date() == datetime.now().astimezone().date()
    return Fmt.clock(when) if today else _when(iso)


def _when(iso: str | None) -> str:
    when = comms.parse_iso(iso or "")
    return when.astimezone().strftime("%b %d %H:%M") if when else "—"


def source_glyph(item: dict) -> str:
    if item.get("source") == "linear":
        return glyphs.G_LINEAR
    return glyphs.G_PULL if item.get("kind") == "pr" else glyphs.G_ISSUES


def _who(name: str, item: dict) -> str:
    return name if item.get("source") == "linear" else f"@{name}"


# MARK: the graph's geometry


def card_rect(column: int, row: int) -> QRectF:
    return QRectF(MARGIN_X + column * (CARD_W + COL_GAP), MARGIN_Y + row * (CARD_H + ROW_GAP),
                  CARD_W, CARD_H)


def _ends(edge: dict) -> tuple[str, str]:
    return str(edge.get("from") or ""), str(edge.get("to") or "")


def groups(nodes: list[dict], edges: list[dict]) -> dict[str, str]:
    """Each node id → a representative id of its connected component."""
    parent = {str(n.get("id")): str(n.get("id")) for n in nodes}

    def find(x: str) -> str:
        while parent[x] != x:
            parent[x] = parent[parent[x]]
            x = parent[x]
        return x

    for edge in edges:
        a, b = _ends(edge)
        if a in parent and b in parent:
            parent[find(a)] = find(b)
    return {n: find(n) for n in parent}


def shown_nodes(result: dict, lane: str) -> list[dict]:
    """The nodes ``lane`` keeps, emptied rows closed up: each whole group with an item in
    ``lane``, so a card keeps what it links to beside it."""
    items = {str(i.get("id")): i for i in result.get("items") or []}
    graph = result.get("graph") or {}
    nodes = [n for n in graph.get("nodes") or [] if str(n.get("id")) in items]
    if lane != "all":
        group = groups(nodes, graph.get("edges") or [])
        kept = {group[str(n["id"])] for n in nodes if items[str(n["id"])].get("lane") == lane}
        nodes = [n for n in nodes if group[str(n["id"])] in kept]
    rows = {r: i for i, r in enumerate(sorted({int(n.get("row") or 0) for n in nodes}))}
    return [{**n, "row": rows[int(n.get("row") or 0)]} for n in nodes]


def in_root(result: dict, root: str, roots: set[str], teams: list[dict]) -> dict:
    """``result`` cut to what picking ``root`` (a ``LocalRepo.key``) shows: each group with a
    card in it, a Linear issue's being its team's repo, or with none in any of ``roots``,
    whole. Twin of ``PipelineView.inRoot``."""
    graph = result.get("graph") or {}
    nodes, edges = graph.get("nodes") or [], graph.get("edges") or []
    group = groups(nodes, edges)
    picked: set[str] = set()
    rooted: set[str] = set()
    for item in result.get("items") or []:
        at = str(item.get("repo") or "").lower()
        if item.get("source") == "linear":
            at = next((t["repo"].lower() for t in teams if t["key"].lower() == at), "")
        item_id = str(item.get("id"))
        if at == root:
            picked.add(group.get(item_id, item_id))
        if at in roots:
            rooted.add(group.get(item_id, item_id))

    def shown(item_id: str) -> bool:
        return group.get(item_id, item_id) in picked or group.get(item_id, item_id) not in rooted

    return {**result,
            "items": [i for i in result.get("items") or [] if shown(str(i.get("id")))],
            "graph": {**graph, "nodes": [n for n in nodes if shown(str(n.get("id")))],
                      "edges": [e for e in edges if all(map(shown, _ends(e)))]}}


def mine_only(result: dict) -> dict:
    """``result`` cut to each group with a card of the operator's (``mine``), whole. Twin of
    ``PipelineView.mineOnly``."""
    graph = result.get("graph") or {}
    nodes, edges = graph.get("nodes") or [], graph.get("edges") or []
    group = groups(nodes, edges)
    kept: set[str] = set()
    for item in result.get("items") or []:
        item_id = str(item.get("id"))
        if item.get("mine") is True:
            kept.add(group.get(item_id, item_id))

    def shown(item_id: str) -> bool:
        return group.get(item_id, item_id) in kept

    return {**result,
            "items": [i for i in result.get("items") or [] if shown(str(i.get("id")))],
            "graph": {**graph, "nodes": [n for n in nodes if shown(str(n.get("id")))],
                      "edges": [e for e in edges if all(map(shown, _ends(e)))]}}


ARROWS = {Qt.Key.Key_Left: (-1, 0), Qt.Key.Key_Right: (1, 0), Qt.Key.Key_Up: (0, -1),
          Qt.Key.Key_Down: (0, 1)}


def step(cards: dict[str, QRectF], selected: str | None, dx: int, dy: int) -> str | None:
    """The card an arrow ``dx``/``dy`` moves the selection to: of the cards that way, the
    one in the nearest row, then column. None that way keeps ``selected``; none selected
    among the cards picks the first. Twin of ``PipelineLayout.step``."""
    at = cards.get(selected or "")
    origin = at or QRectF()

    def key(item_id: str) -> tuple[float, float, float, float]:
        r = cards[item_id]
        return abs(r.top() - origin.top()), abs(r.left() - origin.left()), r.top(), r.left()

    if at is None:
        return min(cards, key=key, default=None)
    ahead = [i for i, r in cards.items()
             if ((r.top() - at.top()) * dy if dy else (r.left() - at.left()) * dx) > 0]
    return min(ahead, key=key, default=selected)


def list_order(cards: dict[str, QRectF]) -> list[str]:
    """The cards' ids as a list reads them: by row, then column."""
    return sorted(cards, key=lambda i: (cards[i].top(), cards[i].left()))


def hits(cards: dict[str, QRectF], rect: QRectF) -> list[str]:
    """The cards ``rect`` touches, in list order. Twin of ``PipelineLayout.hits``."""
    return [i for i in list_order(cards) if cards[i].intersects(rect)]


def click_select(selection: frozenset[str], anchor: str | None, item_id: str, how: str,
                 order: list[str]) -> tuple[frozenset[str], str | None]:
    """The selection and anchor after a click on ``item_id``: ``plain`` selects it alone,
    ``toggle`` adds or drops it, ``range`` adds the run of ``order`` from the anchor to it.
    Twin of ``PipelineSelection.click``."""
    if how == "plain":
        return frozenset({item_id}), item_id
    if how == "toggle":
        return selection ^ {item_id}, item_id
    if anchor in order:
        a, b = sorted((order.index(anchor), order.index(item_id)))
        return selection | set(order[a:b + 1]), anchor
    return selection | {item_id}, item_id


def zoomed(zoom: float, notches: float) -> float:
    """``zoom`` after ``notches`` wheel notches, in while positive. Twin of
    ``PipelineZoom.zoomed``."""
    return min(ZOOM_MAX, max(ZOOM_MIN, zoom * ZOOM_STEP ** notches))


#: The levels of detail, most first: the least zoom each is drawn at, and the most and the
#: least a card's chips are scaled by at it (:func:`pill_scale`, :func:`fit_scale`). Full
#: draws a card as at 100%; compact, its head line, then its stage chip, and its rating chips
#: under that; glance, its stage chip alone.
DETAIL = {"full": (0.8, 1.0, 1.0), "compact": (0.5, 1.8, 1.0), "glance": (0.0, 2.4, 0.5)}
#: What a line's scale shrinks by, a step at a time, while the line does not fit its card.
FIT_STEP = 0.85


def zoom_detail(zoom: float) -> str:
    """Twin of ``PipelineZoom.detail``."""
    return next(name for name, (least, _, _) in DETAIL.items() if zoom >= least)


def pill_scale(zoom: float) -> float:
    """What every card's chips are scaled by at ``zoom``: to keep their size on screen, up to
    the most its level of detail allows. Twin of ``PipelineZoom.pillScale``."""
    return min(max(1.0, 1 / zoom), DETAIL[zoom_detail(zoom)][1])


def fit_scale(scale: float, need: float, room: float, least: float) -> float:
    """``scale``, shrunk a step at a time, no further than ``least``, until a line ``need``
    wide unscaled fits ``room``."""
    while need * scale > room and scale > least:
        scale = max(least, scale * FIT_STEP)
    return scale


def lane_counts(items: list[dict]) -> dict[str, int]:
    counts = {lane: 0 for lane, _ in LANES}
    for item in items:
        if item.get("lane") in counts:
            counts[item["lane"]] += 1
    counts["all"] = len(items)
    return counts


@dataclass(frozen=True)
class Connector:
    """``start`` is on the source card's right side; ``tip``, the arrowhead's point, on the
    target's left."""

    source: str
    target: str
    kind: str
    start: QPointF
    tip: QPointF
    path: QPainterPath
    arrow: QPolygonF

    @property
    def style(self) -> Qt.PenStyle:
        return EDGE_STYLE.get(self.kind, Qt.PenStyle.SolidLine)

    @property
    def bounds(self) -> QRectF:
        return self.path.boundingRect() | self.arrow.boundingRect()


def _toward(at: QPointF, other: QPointF, radius: float) -> QPointF:
    dx, dy = other.x() - at.x(), other.y() - at.y()
    length = math.hypot(dx, dy)
    if not length:
        return at
    t = min(radius, length / 2) / length
    return QPointF(at.x() + dx * t, at.y() + dy * t)


def _rounded(points: list[QPointF], radius: float = 6.0) -> QPainterPath:
    path = QPainterPath(points[0])
    for before, at, after in zip(points, points[1:], points[2:]):
        path.lineTo(_toward(at, before, radius))
        path.quadTo(at, _toward(at, after, radius))
    path.lineTo(points[-1])
    return path


def _adjacent(src: QRectF, dst: QRectF) -> bool:
    """Whether ``dst`` is in the next column."""
    return abs(dst.left() - src.right() - COL_GAP) < 0.5


def _gap(src: QRectF, dst: QRectF) -> float:
    """The row gap a connector not into the next column runs along."""
    return src.top() - ROW_GAP / 2 if dst.top() < src.top() else src.bottom() + ROW_GAP / 2


def _path(src: QRectF, dst: QRectF, y0: float, y1: float) -> QPainterPath:
    """Up to the arrowhead's base. Beyond the next column, or backward, it runs through the
    gutters and a row gap, which hold no card to cross."""
    start, end = QPointF(src.right(), y0), QPointF(dst.left() - ARROW, y1)
    if _adjacent(src, dst):
        mid = (start.x() + end.x()) / 2
        path = QPainterPath(start)
        path.cubicTo(QPointF(mid, y0), QPointF(mid, y1), end)
        return path
    gap = _gap(src, dst)
    out_x, in_x = src.right() + COL_GAP / 2, dst.left() - COL_GAP / 2
    return _rounded([start, QPointF(out_x, y0), QPointF(out_x, gap), QPointF(in_x, gap),
                     QPointF(in_x, y1), end])


def connectors(cards: dict[str, QRectF], edges: list[dict]) -> list[Connector]:
    """A connector per edge between two drawn cards. Those sharing a card's side are
    spread along it in the order they head off or come in from, so neither their lines nor
    their arrowheads land on each other."""
    shown = [e for e in edges
             if (ends := _ends(e))[0] in cards and ends[1] in cards and ends[0] != ends[1]]
    outs: dict[str, list[dict]] = {}
    ins: dict[str, list[dict]] = {}
    for e in shown:
        a, b = _ends(e)
        outs.setdefault(a, []).append(e)
        ins.setdefault(b, []).append(e)

    def toward(e: dict, end: int) -> tuple[float, float]:
        src, dst = cards[_ends(e)[0]], cards[_ends(e)[1]]
        other = (src, dst)[end]
        return (other.center().y() if _adjacent(src, dst) else _gap(src, dst), other.left())

    def slots(by_card: dict[str, list[dict]], end: int) -> dict[int, tuple[int, int]]:
        out: dict[int, tuple[int, int]] = {}
        for es in by_card.values():
            es.sort(key=lambda e: toward(e, end))
            out.update({id(e): (i, len(es)) for i, e in enumerate(es)})
        return out

    out_slot, in_slot = slots(outs, 1), slots(ins, 0)

    def port(rect: QRectF, slot: tuple[int, int]) -> float:
        return rect.top() + rect.height() * (slot[0] + 1) / (slot[1] + 1)

    drawn = []
    for e in shown:
        a, b = _ends(e)
        src, dst = cards[a], cards[b]
        y0, y1 = port(src, out_slot[id(e)]), port(dst, in_slot[id(e)])
        tip = QPointF(dst.left(), y1)
        arrow = QPolygonF([tip, QPointF(tip.x() - ARROW, y1 - ARROW / 2),
                           QPointF(tip.x() - ARROW, y1 + ARROW / 2)])
        drawn.append(Connector(a, b, str(e.get("kind") or ""), QPointF(src.right(), y0), tip,
                               _path(src, dst, y0, y1), arrow))
    return drawn


def two_lines(text: str, font: QFont, width: float) -> list[str]:
    """The first wrapped line of ``text``, then the rest elided onto a second."""
    layout = QTextLayout(text, font)
    option = QTextOption()
    option.setWrapMode(QTextOption.WrapMode.WrapAtWordBoundaryOrAnywhere)
    layout.setTextOption(option)
    layout.beginLayout()
    first = layout.createLine()
    if not first.isValid():
        layout.endLayout()
        return []
    first.setLineWidth(width)
    # QTextLayout counts UTF-16 units, not code points.
    cut = (first.textStart() + first.textLength()) * 2
    layout.endLayout()
    units = text.encode("utf-16-le")
    one = units[:cut].decode("utf-16-le", "ignore").rstrip()
    rest = units[cut:].decode("utf-16-le", "ignore").strip()
    if not rest:
        return [one]
    return [one, QFontMetricsF(font).elidedText(rest, Qt.TextElideMode.ElideRight, width)]


# MARK: the canvas


@dataclass(frozen=True)
class CardFace:
    glyph: str
    label: str
    title: str
    #: `PipelineLevel` raw values; None while unrated.
    risk: str | None
    complexity: str | None
    stage: str
    lane: str
    #: ``agent`` or ``queued`` (:meth:`Store.pipeline_badges`).
    badge: str | None
    locked: bool
    hold: str | None

    @property
    def dimmed(self) -> bool:
        return self.lane == "done"


def card_face(item: dict, badge: str | None) -> CardFace:
    rating = item.get("rating") or {}
    return CardFace(glyph=source_glyph(item), label=str(item.get("label") or ""),
                    title=" ".join(str(item.get("title") or "").split()),
                    risk=rating.get("risk"), complexity=rating.get("complexity"),
                    stage=str(item.get("stage") or ""), lane=str(item.get("lane") or ""),
                    badge=badge, locked=not item.get("writable"), hold=item.get("hold") or None)


def _chip_font(p: QPainter) -> QFont:
    font = QFont(p.font())
    font.setPixelSize(8)
    font.setBold(True)
    return font


def _paint_chip(p: QPainter, x: float, y: float, text: str, tint: str, *,
                right: bool = False, pad: float = 10.0) -> float:
    """Starts at ``x``, or ends there with ``right``. Returns its width."""
    font = _chip_font(p)
    width = QFontMetricsF(font).horizontalAdvance(text) + pad
    box = QRectF(x - width if right else x, y, width, 14)
    color = QColor(tint)
    fill = QColor(color)
    fill.setAlphaF(0.16)
    p.setPen(Qt.PenStyle.NoPen)
    p.setBrush(fill)
    p.drawRoundedRect(box, 4, 4)
    p.setFont(font)
    p.setPen(color)
    p.drawText(box, int(Qt.AlignmentFlag.AlignCenter), text)
    return width


def _paint_lock(p: QPainter, box: QRectF, color: QColor) -> None:
    """Drawn, not a glyph: the text padlocks are all colour emoji."""
    body = QRectF(box.left(), box.top() + box.height() * 0.45, box.width(),
                  box.height() * 0.55)
    p.setPen(Qt.PenStyle.NoPen)
    p.setBrush(color)
    p.drawRoundedRect(body, 1.5, 1.5)
    r = box.width() * 0.3
    left, right = box.left() + box.width() * 0.2, box.left() + box.width() * 0.8
    shackle = QPainterPath(QPointF(left, body.top()))
    shackle.lineTo(left, box.top() + r)
    shackle.arcTo(QRectF(left, box.top(), right - left, 2 * r), 180, -180)
    shackle.lineTo(right, body.top())
    p.setPen(QPen(color, 1.4))
    p.setBrush(Qt.BrushStyle.NoBrush)
    p.drawPath(shackle)


def _paint_hold(p: QPainter, box: QRectF, color: QColor) -> None:
    bar = box.width() / 3
    p.setPen(Qt.PenStyle.NoPen)
    p.setBrush(color)
    p.drawRect(QRectF(box.left(), box.top(), bar, box.height()))
    p.drawRect(QRectF(box.right() - bar, box.top(), bar, box.height()))


def _pills(face: CardFace) -> tuple[list[tuple[str, str]], tuple[str, str]]:
    """The rating chips and the stage chip, each as its text and tint."""
    rating = [(f"{letter} {LEVEL_SHORT.get(level or '', '?')}",
               LEVEL_TINT.get(level or "", _GREY))
              for letter, level in (("R", face.risk), ("C", face.complexity))]
    return rating, (face.stage.upper(), STAGE_TINT.get(face.stage, _GREY))


def _paint_chips(p: QPainter, x: float, top: float, scale: float,
                 chips: list[tuple[str, str]]) -> None:
    p.save()
    p.scale(scale, scale)
    x, top = x / scale, top / scale
    for text, tint in chips:
        x += _paint_chip(p, x, top, text, tint) + 4
    p.restore()

class GraphCanvas(QWidget):
    """Painted at :attr:`zoom` from the cards' unscaled rects. A press and release within
    :data:`DRAG_SLOP` is a click; a drag further pans with no modifier held, and draws a
    band with Shift."""

    #: The id of the card clicked, or "" for none, and how: "plain", "toggle" (Ctrl) or
    #: "range" (Shift).
    clicked = Signal(str, str)
    #: How far a pan drag moved the cursor.
    panned = Signal(QPointF)
    banded = Signal(list)
    #: Wheel notches, in while positive, and the point to zoom about.
    zoom_by = Signal(float, QPointF)

    def __init__(self) -> None:
        super().__init__()
        self.cards: dict[str, QRectF] = {}
        self.faces: dict[str, CardFace] = {}
        self.connectors: list[Connector] = []
        self.selection: frozenset[str] = frozenset()
        self.placeholder = ""
        self.zoom = 1.0
        #: A Shift drag's band, unscaled.
        self.band: QRectF | None = None
        self._base = QSize()
        self._press: QPointF | None = None
        self._press_mods = Qt.KeyboardModifier.NoModifier
        self._last = QPointF()
        #: None until a press moves past the slop, then "pan", "band" or "" for neither.
        self._drag: str | None = None
        self.setMouseTracking(True)

    def set_graph(self, nodes: list[dict], edges: list[dict], faces: dict[str, CardFace],
                  selection: frozenset[str], placeholder: str) -> None:
        self.cards = {str(n["id"]): card_rect(int(n.get("column") or 0), int(n["row"]))
                      for n in nodes}
        self.faces = faces
        self.connectors = connectors(self.cards, edges)
        self.selection = selection
        self.placeholder = "" if self.cards else placeholder
        columns = 1 + max((int(n.get("column") or 0) for n in nodes), default=-1)
        rows = 1 + max((int(n["row"]) for n in nodes), default=-1)
        self._base = QSize(2 * MARGIN_X + columns * CARD_W + max(0, columns - 1) * COL_GAP,
                           2 * MARGIN_Y + rows * CARD_H + max(0, rows - 1) * ROW_GAP)
        self.set_zoom(self.zoom)

    def set_zoom(self, zoom: float) -> None:
        self.zoom = zoom
        self.setMinimumSize(math.ceil(self._base.width() * zoom),
                            math.ceil(self._base.height() * zoom))
        self.update()

    def card_at(self, pos: QPointF) -> str | None:
        at = pos / self.zoom
        return next((i for i, rect in self.cards.items() if rect.contains(at)), None)

    @property
    def marked(self) -> frozenset[str]:
        """The cards drawn selected: the selection and those the band touches."""
        if self.band is None:
            return self.selection
        return self.selection | set(hits(self.cards, self.band))

    def mousePressEvent(self, event) -> None:  # noqa: N802
        if event.button() == Qt.MouseButton.LeftButton:
            self._press = event.position()
            self._press_mods = event.modifiers()
            self._last = event.globalPosition()
            self._drag = None
        super().mousePressEvent(event)

    def mouseMoveEvent(self, event) -> None:  # noqa: N802
        pos = event.position()
        if self._press is not None and self._drag is None:
            moved = pos - self._press
            if math.hypot(moved.x(), moved.y()) > DRAG_SLOP:
                mods = self._press_mods
                self._drag = ("band" if mods & Qt.KeyboardModifier.ShiftModifier
                              else "pan" if mods == Qt.KeyboardModifier.NoModifier else "")
        if self._drag == "band":
            self.band = QRectF(self._press / self.zoom, pos / self.zoom).normalized()
            self.update()
        elif self._drag == "pan":
            # Global: the canvas moves under the cursor as it pans.
            self.panned.emit(event.globalPosition() - self._last)
            self._last = event.globalPosition()
        self.setCursor(Qt.CursorShape.ClosedHandCursor if self._drag == "pan"
                       else Qt.CursorShape.PointingHandCursor if self.card_at(pos)
                       else Qt.CursorShape.ArrowCursor)
        super().mouseMoveEvent(event)

    def mouseReleaseEvent(self, event) -> None:  # noqa: N802
        if event.button() == Qt.MouseButton.LeftButton and self._press is not None:
            press, drag, band = self._press, self._drag, self.band
            self._press, self._drag, self.band = None, None, None
            mods = self._press_mods
            if drag is None:
                self.clicked.emit(self.card_at(press) or "",
                                  "range" if mods & Qt.KeyboardModifier.ShiftModifier
                                  else "toggle" if mods & Qt.KeyboardModifier.ControlModifier
                                  else "plain")
            elif band is not None:
                self.update()
                self.banded.emit(hits(self.cards, band))
        super().mouseReleaseEvent(event)

    def wheelEvent(self, event) -> None:  # noqa: N802
        notches = event.angleDelta().y() / 120
        if not notches:
            super().wheelEvent(event)
            return
        self.zoom_by.emit(notches, event.position())
        event.accept()

    def event(self, event) -> bool:  # noqa: N802
        if event.type() == QEvent.Type.ToolTip:
            hit = self.card_at(QPointF(event.pos()))
            if hit is None:
                QToolTip.hideText()
            else:
                f = self.faces[hit]
                tip = f"{f.label} · {f.title}" + (f"\nHeld: {f.hold}" if f.hold else "")
                QToolTip.showText(event.globalPos(), plain_tooltip(tip), self)
            return True
        if (event.type() == QEvent.Type.NativeGesture
                and event.gestureType() == Qt.NativeGestureType.ZoomNativeGesture):
            self.zoom_by.emit(math.log(1 + event.value(), ZOOM_STEP), event.position())
            return True
        return super().event(event)

    def paintEvent(self, event) -> None:  # noqa: N802
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        p.setRenderHint(QPainter.RenderHint.TextAntialiasing)
        if self.placeholder:
            font = QFont(p.font())
            font.setPixelSize(11)
            p.setFont(font)
            p.setPen(self.palette().color(QPalette.ColorRole.Mid))
            p.drawText(QRectF(self.rect()),
                       int(Qt.AlignmentFlag.AlignCenter | Qt.TextFlag.TextWordWrap),
                       self.placeholder)
        p.scale(self.zoom, self.zoom)
        # Only what the event exposes: a card off it costs its text layout all the same. Grown
        # by a pixel for antialiasing and a unit for half the widest pen.
        exposed = QRectF(event.rect()).adjusted(-1, -1, 1, 1)
        shown = QRectF(exposed.topLeft() / self.zoom,
                       exposed.size() / self.zoom).adjusted(-1, -1, 1, 1)
        marked = self.marked
        for c in self.connectors:
            if not c.bounds.intersects(shown):
                continue
            on = c.source in marked or c.target in marked
            color = QColor(TINT if on else _GREY)
            p.strokePath(c.path, QPen(color, 2.0 if on else 1.5, c.style,
                                      Qt.PenCapStyle.FlatCap, Qt.PenJoinStyle.RoundJoin))
            p.setPen(Qt.PenStyle.NoPen)
            p.setBrush(color)
            p.drawPolygon(c.arrow)
        for item_id, rect in self.cards.items():
            if rect.intersects(shown):
                self._paint_card(p, rect, self.faces[item_id], item_id in marked)
        if self.band is not None:
            pen = QPen(QColor(TINT), 1)
            pen.setCosmetic(True)
            fill = QColor(TINT)
            fill.setAlphaF(0.1)
            p.setPen(pen)
            p.setBrush(fill)
            p.drawRect(self.band)
        p.end()

    def _paint_card(self, p: QPainter, rect: QRectF, face: CardFace, selected: bool) -> None:
        palette = self.palette()
        p.save()
        if face.dimmed:
            p.setOpacity(0.45)
        outline = QPainterPath()
        outline.addRoundedRect(rect, RADIUS, RADIUS)
        p.fillPath(outline, palette.color(QPalette.ColorRole.Base))
        wash = QColor(TINT if selected else "#808080")
        wash.setAlphaF(0.12 if selected else 0.06)
        p.fillPath(outline, wash)
        p.save()
        p.setClipPath(outline)
        p.fillRect(QRectF(rect.left(), rect.top(), 3, rect.height()),
                   QColor(LANE_TINT.get(face.lane, _GREY)))
        p.restore()
        p.setPen(QPen(QColor(TINT), 2) if selected else QPen(QColor(128, 128, 128, 90), 1))
        p.setBrush(Qt.BrushStyle.NoBrush)
        p.drawPath(outline)

        {"full": self._paint_full, "compact": self._paint_compact,
         "glance": self._paint_glance}[zoom_detail(self.zoom)](p, rect, face)
        p.restore()

    def _paint_full(self, p: QPainter, rect: QRectF, face: CardFace) -> None:
        palette = self.palette()
        left, right, top = rect.left() + 10, rect.right() - 8, rect.top() + 7
        self._paint_head(p, rect, face, 1.0, top)
        font = QFont(p.font())
        font.setPixelSize(10)
        p.setFont(font)
        p.setPen(palette.color(QPalette.ColorRole.WindowText))
        for i, line in enumerate(two_lines(face.title, font, right - left)):
            p.drawText(QRectF(left, top + 18 + i * 13, right - left, 13),
                       int(Qt.AlignmentFlag.AlignVCenter | Qt.AlignmentFlag.AlignLeft), line)
        # In a wide font the chips give up padding, down to 4px, to keep them apart.
        foot = rect.bottom() - 7 - 14
        rating, stage = _pills(face)
        metrics = QFontMetricsF(_chip_font(p))
        texts = sum(metrics.horizontalAdvance(text) for text, _ in rating + [stage])
        mark = 12 if face.hold else 0
        pad = min(10.0, max(4.0, (right - left - 8 - mark - texts) / 3))
        x = left
        for text, tint in rating:
            x += _paint_chip(p, x, foot, text, tint, pad=pad) + 4
        if face.hold:
            _paint_hold(p, QRectF(x, foot + 3, 8, 8), QColor(_ORANGE))
        _paint_chip(p, right, foot, *stage, right=True, pad=pad)

    def _paint_compact(self, p: QPainter, rect: QRectF, face: CardFace) -> None:
        _, _, least = DETAIL["compact"]
        scale, room = pill_scale(self.zoom), rect.width() - 18
        rating, stage = _pills(face)
        metrics = QFontMetricsF(_chip_font(p))
        self._paint_head(p, rect, face, fit_scale(scale, self._head_width(p, face), room, least),
                         rect.top() + 4, hold=True)
        below = fit_scale(scale, sum(metrics.horizontalAdvance(t) + 14 for t, _ in rating) - 4,
                          room, least)
        top = rect.bottom() - 4 - 14 * below
        _paint_chips(p, rect.left() + 10, top, below, rating)
        above = fit_scale(scale, metrics.horizontalAdvance(stage[0]) + 10, room, least)
        _paint_chips(p, rect.left() + 10, top - 2 - 14 * above, above, [stage])

    def _paint_glance(self, p: QPainter, rect: QRectF, face: CardFace) -> None:
        _, stage = _pills(face)
        wide = QFontMetricsF(_chip_font(p)).horizontalAdvance(stage[0]) + 10
        scale = fit_scale(pill_scale(self.zoom), wide, rect.width() - 20, DETAIL["glance"][2])
        centre = rect.center()
        _paint_chips(p, centre.x() - wide * scale / 2, centre.y() - 7 * scale, scale, [stage])

    @staticmethod
    def _head_width(p: QPainter, face: CardFace) -> float:
        """The compact head line's width unscaled, with room for a short label, or for a long
        one cut in the middle to keep its number."""
        font = QFont(p.font())
        font.setPixelSize(10)
        font.setBold(True)
        label = QFontMetricsF(font)
        room = 2 * label.horizontalAdvance("#00000") + label.horizontalAdvance("…")
        badge = (QFontMetricsF(_chip_font(p)).horizontalAdvance(face.badge.upper()) + 14
                 if face.badge else 0)
        return (17 + min(label.horizontalAdvance(face.label), room) + badge
                + (13 if face.locked else 0) + (12 if face.hold else 0))

    def _paint_head(self, p: QPainter, rect: QRectF, face: CardFace, scale: float, top: float,
                    *, hold: bool = False) -> None:
        """The glyph, label, lock and queue badge, and with ``hold`` the hold mark."""
        palette = self.palette()
        p.save()
        # Scaled about the canvas's origin: positions divided by the scale stay put.
        p.scale(scale, scale)
        left, x, top = (rect.left() + 10) / scale, (rect.right() - 8) / scale, top / scale
        # The glyph goes first: a chip leaves the painter's font bold.
        p.save()
        _draw_glyph(p, QRectF(left, top, 13, 14), face.glyph,
                    palette.color(QPalette.ColorRole.WindowText).name(), 11)
        p.restore()
        if face.badge:
            x -= _paint_chip(p, x, top, face.badge.upper(),
                             glyphs.AGENT_LIVE if face.badge == "agent" else _GREY,
                             right=True) + 4
        if face.locked:
            x -= 9
            _paint_lock(p, QRectF(x, top + 1, 9, 12), palette.color(QPalette.ColorRole.Mid))
            x -= 4
        if hold and face.hold:
            x -= 8
            _paint_hold(p, QRectF(x, top + 3, 8, 8), QColor(_ORANGE))
            x -= 4
        font = QFont(p.font())
        font.setPixelSize(10)
        font.setBold(True)
        p.setFont(font)
        p.setPen(palette.color(QPalette.ColorRole.WindowText))
        label_box = QRectF(left + 17, top, max(0.0, x - left - 17), 14)
        p.drawText(label_box, int(Qt.AlignmentFlag.AlignVCenter | Qt.AlignmentFlag.AlignLeft),
                   QFontMetricsF(font).elidedText(face.label, Qt.TextElideMode.ElideMiddle,
                                                  label_box.width()))
        p.restore()

class _EdgeKey(QWidget):
    def __init__(self, kind: str) -> None:
        super().__init__()
        self.kind = kind
        self.setFixedSize(24, 12)

    def paintEvent(self, event) -> None:  # noqa: N802
        p = QPainter(self)
        p.setRenderHint(QPainter.RenderHint.Antialiasing)
        color = QColor(_GREY)
        y = self.height() / 2
        p.setPen(QPen(color, 1.5, EDGE_STYLE[self.kind], Qt.PenCapStyle.FlatCap))
        p.drawLine(QPointF(0, y), QPointF(self.width() - ARROW, y))
        p.setPen(Qt.PenStyle.NoPen)
        p.setBrush(color)
        w = self.width()
        p.drawPolygon(QPolygonF([QPointF(w, y), QPointF(w - ARROW, y - ARROW / 2),
                                 QPointF(w - ARROW, y + ARROW / 2)]))
        p.end()


# MARK: the detail


class _Link(ElidedLabel):
    """Elided in the middle, keeping the URL's number."""

    elide = Qt.TextElideMode.ElideMiddle

    def __init__(self, url: str) -> None:
        super().__init__(url, 9, _BLUE)
        self.url = url
        self.setCursor(Qt.CursorShape.PointingHandCursor)
        self.setToolTip(plain_tooltip(url))

    def mouseReleaseEvent(self, event) -> None:  # noqa: N802
        if event.button() == Qt.MouseButton.LeftButton:
            open_url(self.url)
        super().mouseReleaseEvent(event)


class _Head(ElidedLabel):
    """Elided in the middle, keeping ``#N``: ``owner/repo#N`` may be wider than the pane,
    which does not scroll sideways."""

    elide = Qt.TextElideMode.ElideMiddle

    def __init__(self, text: str) -> None:
        super().__init__(text, 11,
                         QApplication.palette().color(QPalette.ColorRole.WindowText).name())
        font = self.font()
        font.setBold(True)
        self.setFont(font)
        self.setTextFormat(Qt.TextFormat.PlainText)
        self.setText(text)
        self.setSizePolicy(QSizePolicy.Policy.Preferred, QSizePolicy.Policy.Fixed)
        self.setToolTip(plain_tooltip(text))

    def sizeHint(self) -> QSize:  # noqa: N802
        # Not QFontMetrics': its rounded-down advance is narrower than the text elides at.
        width = QFontMetricsF(self.font()).horizontalAdvance(self._full)
        return QSize(math.ceil(width), self.height())

    def minimumSizeHint(self) -> QSize:  # noqa: N802
        return QSize(0, self.height())


class _Acting(ElidedLabel):
    """The selected card's label over its actions: right-aligned, cut in the middle."""

    elide = Qt.TextElideMode.ElideMiddle

    def paintEvent(self, event) -> None:  # noqa: N802
        p = QPainter(self)
        p.setPen(self._color)
        p.drawText(self.rect(), int(Qt.AlignmentFlag.AlignVCenter | Qt.AlignmentFlag.AlignRight),
                   self.elided())
        p.end()


class _Pick(QWidget):
    """A selected item's row in the detail: a click selects it alone."""

    def __init__(self, item: dict, pick) -> None:
        super().__init__()
        self.item_id = str(item.get("id") or "")
        self._pick = pick
        self.setCursor(Qt.CursorShape.PointingHandCursor)
        row = QHBoxLayout(self)
        row.setContentsMargins(0, 2, 0, 2)
        row.setSpacing(5)
        row.addWidget(GlyphLabel(source_glyph(item), 12, TINT, font_px=10))
        row.addWidget(_Head(str(item.get("label") or "")))
        stage = str(item.get("stage") or "")
        row.addWidget(_chip(stage.upper(), STAGE_TINT.get(stage, _GREY)))
        title = " ".join(str(item.get("title") or "").split())
        shown = ElidedLabel(title, 10,
                            QApplication.palette().color(QPalette.ColorRole.WindowText).name())
        shown.setToolTip(plain_tooltip(title))
        row.addWidget(shown, 1)

    def mouseReleaseEvent(self, event) -> None:  # noqa: N802
        super().mouseReleaseEvent(event)
        if event.button() == Qt.MouseButton.LeftButton:
            self._pick(self.item_id)


class EventRow(QWidget):
    def __init__(self, event: dict) -> None:
        super().__init__()
        #: Not ``event``: that would shadow ``QWidget.event``.
        self.step = event
        col = QVBoxLayout(self)
        col.setContentsMargins(0, 0, 0, 0)
        col.setSpacing(1)
        head = QHBoxLayout()
        head.setSpacing(5)
        when = QLabel(_when(event.get("at")))
        when.setStyleSheet(muted(9, mono=True))
        head.addWidget(when)
        kind = str(event.get("kind") or "")
        head.addWidget(_chip(kind.upper(), EVENT_TINT.get(kind, _GREY)))
        head.addStretch(1)
        col.addLayout(head)
        if event.get("detail"):
            detail = _Wrapped(str(event["detail"]))
            detail.setStyleSheet("font-size: 10px;")
            col.addWidget(detail)


_KIND_WORD = {("github", "issue"): "GitHub issue", ("github", "pr"): "GitHub PR",
              ("gitlab", "issue"): "GitLab issue", ("gitlab", "pr"): "GitLab MR",
              ("linear", "issue"): "Linear issue"}

_RATED_BY = {"label": "Read off its labels.",
             "local": "Rated here."}


def can_start_fix(item: dict) -> bool:
    """A candidate issue, writable, no open PR fixing it. Twin of
    ``PipelineView.canStartFix``."""
    return (item.get("kind") == "issue" and item.get("stage") == "candidate"
            and bool(item.get("writable")))


def can_fracture(item: dict, edges: list[dict], rooted: bool) -> bool:
    """A writable open issue not split yet and with no PR fixing it, whose code a sync can
    read (``Store.pipeline_rooted``). Twin of ``PipelineView.canFracture``."""
    item_id = str(item.get("id") or "")
    return (item.get("kind") == "issue" and bool(item.get("writable")) and rooted
            and item.get("stage") in ("unrated", "human", "candidate")
            and not any(e.get("kind") == "child" and _ends(e)[0] == item_id for e in edges))


def can_take_over(item: dict) -> bool:
    """A writable open item not taken over, unrated or left to a human. Twin of
    ``PipelineView.canTakeOver``."""
    return (item.get("takenOver") is not True and bool(item.get("writable"))
            and item.get("state") in ("open", "draft")
            and item.get("stage") in ("unrated", "human"))


def taken_over_line(item: dict) -> str:
    """Twin of ``PipelineDetail.takenOverLine``."""
    return ("Taken over: neither its rating nor its "
            + ("diff floor" if item.get("kind") == "pr" else "triage") + " holds it")


def empty_text(repo: str, unread: bool, *, not_mine: bool = False, off: bool = False) -> str:
    """The placeholder where the picked root shows no item. ``repo``: its label;
    ``unread``: the sync read it in part; ``not_mine``: it would show some, but Only mine
    hides them all; ``off``: the pipeline is off for it. Twin of
    ``PipelineView.emptyText``."""
    if not_mine:
        return (f"Nothing in {repo} is yours: no issue or PR you opened or are assigned. "
                "Turn Only mine off to see everyone's.")
    if off:
        return f"The pipeline is off for {repo}. Switch it on in Settings → Pipeline → Repos."
    if unread:
        return (f"The last sync did not read all of {repo}, and found no open issue or PR in "
                "what it did.")
    return f"The last sync found no open issue or PR in {repo}."


def can_rate(item: dict, me: str, rooted: bool) -> bool:
    """An open item a sync rates when asked. Twin of ``PipelineView.canRate``."""
    if item.get("state") not in ("open", "draft"):
        return False
    if item.get("kind") == "pr":
        return bool(me) and str(item.get("author") or "").lower() == me.lower()
    return rooted


def _group_action(key: str, gated: list[tuple[str, str | None, bool, str]]) -> tuple[str, str]:
    """Action ``key``'s text and tooltip for 2 or more items, of each item's text, why it
    does not apply (None where it does), whether it acts on it and its tooltip. Twin of
    ``PipelineGroupActions.pick``."""
    of = len(gated)
    if key == "open":
        return f"Open · {of}", f"Opens all {of} in the browser"
    base = ACTIONS[key]
    tips = [tip for _, _, ok, tip in gated if ok]
    applying = [text for text, why, _, _ in gated if why is None]
    text = (f"{base} · {len(tips)}" if tips
            else applying[0] if applying and base not in applying else base)
    skipped: dict[str, int] = {}
    for shown, _, ok, tip in gated:
        if not ok:
            reason = "already asked" if shown != base else tip
            skipped[reason] = skipped.get(reason, 0) + 1
    lines = [f"{len(tips)} of {of}: " + " / ".join(dict.fromkeys(tips))] if tips else []
    return text, "\n".join(lines + [f"{n} skipped: {reason}" for reason, n in skipped.items()])


class PipelineView(QWidget):
    done = Signal()

    def __init__(self, store: Store) -> None:
        super().__init__()
        self.store = store
        self.setStyleSheet("PipelineView { background: transparent; }")
        self.lane = "all"
        self.selection: frozenset[str] = frozenset()
        #: Where a Shift-click's run and the arrow keys start from.
        self.anchor: str | None = None
        #: Why each item's last "Start fix" was not queued.
        self._fix_answers: dict[str, str] = {}
        #: The items each action acts on.
        self._eligible: dict[str, list[dict]] = {}
        self.fix_answer: QLabel | None = None
        self.event_rows: list[EventRow] = []

        col = QVBoxLayout(self)
        col.setContentsMargins(0, 0, 0, 0)
        col.setSpacing(8)
        col.addLayout(self._build_header())

        self.status = _plain("")
        self.status.setStyleSheet(muted(10))
        self.status.setWordWrap(True)
        col.addWidget(self.status)

        self.error_banner = self._banner(_RED)
        col.addWidget(self.error_banner)
        self.notices_banner = self._banner(_ORANGE)
        col.addWidget(self.notices_banner)
        col.addLayout(self._build_lanes())

        body = QHBoxLayout()
        body.setSpacing(12)
        self.canvas = GraphCanvas()
        self.canvas.setFocusPolicy(Qt.FocusPolicy.ClickFocus)
        self.canvas.clicked.connect(self._click)
        self.canvas.banded.connect(self._band)
        self.canvas.panned.connect(self._pan)
        self.canvas.zoom_by.connect(self._zoom_by)
        for key, (dx, dy) in ARROWS.items():
            QShortcut(QKeySequence(key), self, activated=lambda dx=dx, dy=dy: self._step(dx, dy),
                      context=Qt.ShortcutContext.WidgetWithChildrenShortcut)
        self.graph_scroll = QScrollArea()
        self.graph_scroll.setWidgetResizable(True)
        self.graph_scroll.setFrameShape(QScrollArea.Shape.NoFrame)
        self.graph_scroll.setWidget(self.canvas)
        body.addWidget(self.graph_scroll, 1)

        self.detail = QFrame()
        self.detail.setObjectName("pipelineDetail")
        self.detail.setStyleSheet("#pipelineDetail { background-color: rgba(128,128,128,0.07);"
                                  " border-radius: 8px; }")
        self.detail_col = QVBoxLayout(self.detail)
        self.detail_col.setContentsMargins(10, 10, 10, 10)
        self.detail_col.setSpacing(6)
        self.detail_scroll = QScrollArea()
        self.detail_scroll.setWidgetResizable(True)
        self.detail_scroll.setFrameShape(QScrollArea.Shape.NoFrame)
        self.detail_scroll.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        # A short window takes its height from here, not the actions or the window's own.
        self.detail_scroll.setSizePolicy(QSizePolicy.Policy.Preferred, QSizePolicy.Policy.Ignored)
        self.detail_scroll.setWidget(self.detail)
        self.side = QWidget()
        self.side.setFixedWidth(DETAIL_W)
        side = QVBoxLayout(self.side)
        side.setContentsMargins(0, 0, 0, 0)
        side.setSpacing(8)
        side.addWidget(self._build_actions())
        side.addWidget(self.detail_scroll, 1)
        body.addWidget(self.side)
        col.addLayout(body, 1)

        store.pipeline_changed.connect(self.rebuild)
        store.tasks_changed.connect(self.rebuild)
        store.selected_repo_changed.connect(self.rebuild)
        self.rebuild()

    def _build_header(self) -> QHBoxLayout:
        row = QHBoxLayout()
        row.setContentsMargins(2, 0, 2, 0)
        row.setSpacing(6)
        row.addWidget(GlyphLabel(glyphs.G_PIPELINE, 16, TINT, font_px=14))
        title = QLabel("Pipeline")
        title.setStyleSheet("font-weight: 700; font-size: 13px;")
        row.addWidget(title)
        row.addStretch(1)
        self.sync_btn = QPushButton("Sync now")
        self.sync_btn.setToolTip("Read the trackers, rate and act now rather than at the "
                                 "next sync")
        self.sync_btn.clicked.connect(self.store.run_pipeline_sync_async)
        row.addWidget(self.sync_btn)
        done = QPushButton("Done")
        done.setStyleSheet("font-weight: 700;")
        done.clicked.connect(self.done.emit)
        row.addWidget(done)
        return row

    @staticmethod
    def _banner(tint: str) -> QLabel:
        banner = _Wrapped("")
        banner.setStyleSheet(
            f"background-color: {tint_bg(tint, 0.14)}; border-radius: 6px;"
            " padding: 6px; font-size: 10px;")
        return banner

    def _build_lanes(self) -> QHBoxLayout:
        row = QHBoxLayout()
        row.setSpacing(4)
        self.mine_chip = ToggleChip("Only mine", tint=TINT)
        self.mine_chip.setToolTip(
            "Show only the groups with an issue or PR you opened or are assigned")
        self.mine_chip.clicked.connect(self._set_mine_only)
        row.addWidget(self.mine_chip)
        row.addSpacing(6)
        rule = QFrame()
        rule.setFixedSize(1, 16)
        rule.setStyleSheet("background-color: rgba(128,128,128,0.35);")
        row.addWidget(rule)
        row.addSpacing(6)
        self.lane_group = QButtonGroup(self)
        self.lane_group.setExclusive(True)
        self.lane_chips: dict[str, ToggleChip] = {}
        for lane, _ in LANES:
            chip = ToggleChip("", tint=TINT)
            chip.clicked.connect(lambda _=False, lane=lane: self.set_lane(lane))
            self.lane_group.addButton(chip)
            self.lane_chips[lane] = chip
            row.addWidget(chip)
        row.addStretch(1)
        for kind in EDGE_STYLE:
            row.addWidget(_EdgeKey(kind))
            word = QLabel(kind)
            word.setStyleSheet(muted(9))
            row.addWidget(word)
            row.addSpacing(6)
        self.zoom_chip = ToggleChip("100%", tint=TINT)
        self.zoom_chip.setCheckable(False)
        self.zoom_chip.setMinimumWidth(self.zoom_chip.sizeHint().width())
        self.zoom_chip.setToolTip("Scroll to zoom, drag to pan. Click for 100%")
        self.zoom_chip.clicked.connect(self.reset_zoom)
        row.addWidget(self.zoom_chip)
        return row

    def open(self) -> None:
        self.lane = "all"
        self.selection, self.anchor = frozenset(), None
        self._fix_answers.clear()
        self.rebuild()
        self.reset_zoom()
        self.canvas.setFocus()

    def set_lane(self, lane: str) -> None:
        self.lane = lane
        self.rebuild()

    def _set_mine_only(self, on: bool) -> None:
        self.store.pipeline_mine_only = on

    @property
    def selected(self) -> str | None:
        """The card selected, while it is the only one."""
        return next(iter(self.selection)) if len(self.selection) == 1 else None

    def select(self, item_id: str) -> None:
        """``item_id`` alone, or nothing for ""."""
        self._set_selection(frozenset({item_id}) if item_id else frozenset(), item_id or None)

    def _set_selection(self, selection: frozenset[str], anchor: str | None) -> None:
        self.selection, self.anchor = selection, anchor
        self.rebuild()
        self.detail_scroll.verticalScrollBar().setValue(0)

    def _click(self, item_id: str, how: str) -> None:
        if item_id:
            self._set_selection(*click_select(self.selection, self.anchor, item_id, how,
                                              list_order(self.canvas.cards)))
        elif how == "plain":
            self.select("")

    def _band(self, item_ids: list[str]) -> None:
        self._set_selection(self.selection | set(item_ids), self.anchor)

    def _step(self, dx: int, dy: int) -> None:
        item_id = step(self.canvas.cards, self.anchor, dx, dy)
        if item_id is None:
            return
        if self.selection != {item_id}:
            self.select(item_id)
        z = self.canvas.zoom
        rect = self.canvas.cards[item_id]
        self.graph_scroll.ensureVisible(round(rect.center().x() * z), round(rect.center().y() * z),
                                        round(rect.width() * z / 2) + SCROLL_MARGIN,
                                        round(rect.height() * z / 2) + SCROLL_MARGIN)

    def _pan(self, moved: QPointF) -> None:
        h, v = self.graph_scroll.horizontalScrollBar(), self.graph_scroll.verticalScrollBar()
        h.setValue(h.value() - round(moved.x()))
        v.setValue(v.value() - round(moved.y()))

    def _set_zoom(self, zoom: float) -> None:
        self.canvas.set_zoom(zoom)
        self.zoom_chip.setText(f"{round(zoom * 100)}%")

    def _zoom_by(self, notches: float, at: QPointF) -> None:
        """About ``at``, a point on the canvas: what is under it stays under it."""
        old = self.canvas.zoom
        zoom = zoomed(old, notches)
        port = at + QPointF(self.canvas.pos())
        self._set_zoom(zoom)
        self.graph_scroll.horizontalScrollBar().setValue(round(at.x() * zoom / old - port.x()))
        self.graph_scroll.verticalScrollBar().setValue(round(at.y() * zoom / old - port.y()))

    def reset_zoom(self) -> None:
        self._set_zoom(1.0)
        self.graph_scroll.horizontalScrollBar().setValue(0)
        self.graph_scroll.verticalScrollBar().setValue(0)

    def _start_fix(self, items: list[dict]) -> None:
        for item in items:
            item_id = str(item.get("id") or "")
            error = self.store.pipeline_start_fix(item)
            if error is None:
                self._fix_answers.pop(item_id, None)
            else:
                self._fix_answers[item_id] = error
        self.rebuild()

    # MARK: rebuild

    def _status_text(self, result: dict | None) -> str:
        st = self.store
        if not st.pipeline_enabled:
            return "Off - turn the Pipeline on in Settings."
        items = (result or {}).get("items") or []
        fast = sum(1 for i in items if i.get("lane") == "fast")
        parts = [f"{len(items)} item{'' if len(items) == 1 else 's'}", f"{fast} fast"]
        if st.pipeline_syncing:
            parts.append("syncing…")
        elif result is not None:
            parts.append(f"last sync {_clock(result.get('at'))}")
        else:
            parts.append("not synced yet")
        return " · ".join(parts)

    def rebuild(self) -> None:
        st = self.store
        teams, _ = pipeline.parse_linear_teams(st.pipeline_linear_teams_raw)
        roots = review.repo_roots()
        picked = st.selected_repo
        off = st.pipeline_enabled and not st.pipeline_on(picked.key)
        in_picked = None if st.pipeline_result is None else in_root(
            st.pipeline_answered(st.pipeline_result), picked.key, {r.key for r in roots}, teams)
        if off and in_picked is not None:
            in_picked = {**in_picked, "items": [], "graph": {}}
        mine = st.pipeline_mine_only
        shown = mine_only(in_picked) if in_picked is not None and mine else in_picked
        result = shown or {}
        items = result.get("items") or []
        by_id = {str(i.get("id")): i for i in items}
        self.status.setText(self._status_text(shown))
        self.sync_btn.setEnabled(st.pipeline_enabled and not st.pipeline_syncing)
        error = st.pipeline_error if st.pipeline_enabled else None
        self.error_banner.setVisible(bool(error))
        self.error_banner.setText(f"⚠ {error}" if error else "")
        notices = result.get("notices") or []
        self.notices_banner.setVisible(bool(notices))
        self.notices_banner.setText("\n".join(f"⚠ {n}" for n in notices))
        self.mine_chip.setChecked(mine)
        counts = lane_counts(items)
        for lane, word in LANES:
            self.lane_chips[lane].setText(f"{word} {counts[lane]}")
            self.lane_chips[lane].setChecked(lane == self.lane)

        self.selection = self.selection.intersection(by_id)
        if self.anchor not in by_id:
            self.anchor = None
        badges = st.pipeline_badges()
        nodes = shown_nodes(result, self.lane)
        edges = (result.get("graph") or {}).get("edges") or []
        faces = {str(n["id"]): card_face(by_id[str(n["id"])], badges.get(str(n["id"])))
                 for n in nodes}
        unread = picked.key in {str(u).lower() for u in result.get("unread") or []}
        not_mine = mine and bool((in_picked or {}).get("items"))
        placeholder = ("No sync has run yet." if shown is None and not off
                       else empty_text(root_label(picked, roots), unread, not_mine=not_mine,
                                       off=off)
                       if not items else "Nothing in this lane.")
        self.canvas.set_graph(nodes, edges, faces, self.selection, placeholder)
        # Those the lane hides after those it draws.
        order = dict.fromkeys([*list_order(self.canvas.cards), *by_id])
        chosen = [by_id[i] for i in order if i in self.selection]
        self._update_actions(chosen, badges, edges)
        self._rebuild_detail(chosen, badges, result)

    def _line(self, text: str, style: str) -> QLabel:
        label = _Wrapped(text)
        label.setStyleSheet(style)
        self.detail_col.addWidget(label)
        return label

    def _section(self, title: str, count: int | None = None) -> None:
        row = QHBoxLayout()
        head = QLabel(title)
        head.setStyleSheet(muted(10, bold=True))
        row.addWidget(head)
        if count is not None:
            c = QLabel(str(count))
            c.setStyleSheet(muted(10, mono=True))
            row.addWidget(c)
        row.addStretch(1)
        self.detail_col.addSpacing(4)
        self.detail_col.addLayout(row)

    def _rebuild_detail(self, items: list[dict], badges: dict[str, str], result: dict) -> None:
        _clear(self.detail_col)
        self.event_rows = []
        if not items:
            self._line("Select a card for its rating, who may act on it and its traversal.",
                       muted(10))
            self._line("Ctrl-click adds or drops a card, Shift-click a run of them, Shift-drag "
                       "an area.", muted(9))
            self.detail_col.addStretch(1)
            return
        if len(items) > 1:
            self._section(f"{len(items)} SELECTED")
            for item in items:
                self.detail_col.addWidget(_Pick(item, self.select))
            self.detail_col.addStretch(1)
            return
        [item] = items
        item_id = str(item.get("id") or "")
        badge = badges.get(item_id)

        head = QHBoxLayout()
        head.setSpacing(6)
        head.addWidget(GlyphLabel(source_glyph(item), 14, TINT, font_px=12))
        head.addWidget(_Head(str(item.get("label") or "")))
        kind = _plain(_KIND_WORD.get((item.get("source"), item.get("kind")), ""))
        kind.setStyleSheet(muted(9))
        head.addWidget(kind)
        head.addStretch(1)
        self.detail_col.addLayout(head)
        self._line(str(item.get("title") or ""), "font-weight: 700; font-size: 12px;")
        self.detail_col.addWidget(_Link(item_id))
        chips = QHBoxLayout()
        chips.setSpacing(4)
        stage = str(item.get("stage") or "")
        chips.addWidget(_chip(stage.upper(), STAGE_TINT.get(stage, _GREY)))
        if item.get("state") not in (None, "open"):
            chips.addWidget(_chip(str(item["state"]).upper(), _GREY))
        if badge:
            chips.addWidget(_chip(badge.upper(),
                                  glyphs.AGENT_LIVE if badge == "agent" else _GREY))
        chips.addStretch(1)
        self.detail_col.addLayout(chips)

        self._section("RATING")
        rating = item.get("rating")
        if rating:
            row = QHBoxLayout()
            row.setSpacing(4)
            for dim in ("risk", "complexity"):
                level = str(rating.get(dim) or "")
                row.addWidget(_chip(f"{dim.upper()} {level.upper()}",
                                    LEVEL_TINT.get(level, _GREY)))
            row.addStretch(1)
            self.detail_col.addLayout(row)
            if item.get("ratedBy") in _RATED_BY:
                self._line(_RATED_BY[item["ratedBy"]], muted(9))
        else:
            self._line("Not rated yet.", muted(10))
        if item.get("why"):
            self._line(f"“{item['why']}”", "font-size: 10px;")
        floor = item.get("floor")
        if floor:
            self._line(f"Its diff allows no less than risk {floor.get('risk')} · "
                       f"complexity {floor.get('complexity')}.", muted(9))
        if item.get("hold"):
            self._line(f"Held: {item['hold']}",
                       f"color: {_ORANGE}; background-color: {tint_bg(_ORANGE, 0.12)};"
                       " border-radius: 5px; padding: 4px; font-size: 10px;")

        self._section("WHO")
        self._line("Writable: Diplomat may label it and act on it." if item.get("writable")
                   else "Read only: Diplomat shows it and writes nothing to it.",
                   "font-size: 10px;")
        if item.get("takenOver") is True:
            self._line(taken_over_line(item), muted(9))
        assignees = [str(a) for a in item.get("assignees") or []]
        people = ([f"by {_who(str(item['author']), item)}"] if item.get("author") else [])
        people.append(f"assigned to {', '.join(_who(a, item) for a in assignees)}"
                      if assignees else "unassigned")
        text = " · ".join(people)
        self._line(text[:1].upper() + text[1:], muted(9))
        head_sha = str(item.get("headSha") or "")
        if head_sha:
            clean = str(item.get("cleanAt") or "")
            self._line(f"Head {head_sha[:7]}" + (" · clean at it" if clean == head_sha
                                                  else f" · clean at {clean[:7]}" if clean
                                                  else ""), muted(9, mono=True))

        events = [e for e in result.get("events") or [] if e.get("item") == item_id][::-1]
        self._section("TRAVERSAL", len(events))
        if not events:
            self._line("Nothing logged about it yet.", muted(10))
        for event in events:
            row = EventRow(event)
            self.event_rows.append(row)
            self.detail_col.addWidget(row)
        self.detail_col.addStretch(1)

    def _build_actions(self) -> QFrame:
        card = QFrame()
        card.setObjectName("pipelineActions")
        card.setStyleSheet("#pipelineActions { background-color: rgba(128,128,128,0.07);"
                           " border-radius: 8px; }")
        col = QVBoxLayout(card)
        col.setContentsMargins(10, 10, 10, 10)
        col.setSpacing(6)
        head = QHBoxLayout()
        head.setSpacing(6)
        title = QLabel("ACTIONS")
        title.setStyleSheet(muted(10, bold=True))
        head.addWidget(title)
        self.acting_label = _Acting(
            "", 10, QApplication.palette().color(QPalette.ColorRole.Mid).name())
        head.addWidget(self.acting_label, 1)
        col.addLayout(head)
        grid = QGridLayout()
        grid.setSpacing(6)
        for column in (0, 1):
            grid.setColumnStretch(column, 1)
        self.buttons: dict[str, QPushButton] = {}
        for i, key in enumerate(ACTIONS):
            btn = _action_button()
            btn.clicked.connect(lambda _=False, key=key: self._act(key))
            grid.addWidget(btn, i // 2, i % 2)
            self.buttons[key] = btn
        col.addLayout(grid)
        self._fix_answer = _Wrapped("")
        self._fix_answer.setStyleSheet(f"color: {_RED}; font-size: 10px;")
        col.addWidget(self._fix_answer)
        return card

    def _act(self, key: str) -> None:
        items = self._eligible[key]
        if key == "open":
            for item in items:
                open_url(str(item.get("id") or ""))
        elif key == "fix":
            self._start_fix(items)
        else:
            self.store.pipeline_force_now(key, [str(item.get("id") or "") for item in items])

    def _update_actions(self, items: list[dict], badges: dict[str, str],
                        edges: list[dict]) -> None:
        ids = [str(item.get("id") or "") for item in items]
        if len(items) == 1:
            answer = self._fix_answers.get(ids[0])
        else:
            answer = "\n".join(f"{item.get('label') or ''}: {self._fix_answers[i]}"
                               for item, i in zip(items, ids) if i in self._fix_answers) or None
        self._fix_answer.setText(answer or "")
        self._fix_answer.setVisible(answer is not None)
        self.fix_answer = self._fix_answer if answer is not None else None
        label = (str(items[0].get("label") or "") if len(items) == 1
                 else f"{len(items)} selected" if items else "")
        self.acting_label.set_text(label)
        self.acting_label.setToolTip(plain_tooltip(label) if label else "")
        self._eligible = {key: [] for key in ACTIONS}
        if not items:
            for key, btn in self.buttons.items():
                btn.setText(ACTIONS[key])
                btn.setEnabled(False)
                btn.setToolTip("Select a card to act on it")
            return
        on = self.store.pipeline_enabled
        acts = [self._actions(item, badges.get(i), edges) for item, i in zip(items, ids)]
        for key, btn in self.buttons.items():
            gated = []
            for item, act in zip(items, acts):
                text, missing, enabled, tip = act[key]
                why = missing or (None if on or key == "open" else "The pipeline is off")
                gated.append((text, why, why is None and enabled, why or tip))
            self._eligible[key] = [item for item, (_, _, ok, _) in zip(items, gated) if ok]
            if len(items) == 1:
                [(text, _, ok, tip)] = gated
            else:
                text, tip = _group_action(key, gated)
                ok = bool(self._eligible[key])
            btn.setText(text)
            btn.setEnabled(ok)
            btn.setToolTip(plain_tooltip(tip) if tip else "")

    def _actions(self, item: dict, badge: str | None,
                 edges: list[dict]) -> dict[str, tuple[str, str | None, bool, str]]:
        """Each action's text; why it does not apply to ``item``, None where it does; and,
        the Pipeline on, whether it is enabled and its tooltip. A PR is the operator's by the
        account a sync judges it by (``Store.pipeline_me``)."""
        st = self.store
        item_id = str(item.get("id") or "")
        rooted = st.pipeline_rooted(item)
        ban_unread = st.pipeline_ban_unread()
        me = st.pipeline_me(root_named(str(item.get("repo") or ""), review.repo_roots()))
        pr = item.get("kind") == "pr"
        taken = item.get("takenOver") is True
        asked = {kind: item_id in st.pipeline_forced(kind)
                 for kind in ("rate", "fracture", "takeover", "revoke")}
        rate_refused = ban_unread or item.get("rateRefused")
        split_refused = ban_unread or item.get("fractureRefused")
        takeover_refused = ban_unread or item.get("takeoverRefused")
        ban = st.pipeline_ban(item)
        known = st.pipeline_fix_effect(item) is not None
        return {
            "open": ("Open", None, True, ""),
            "rate": (
                "Rate asked" if asked["rate"] else "Rate now",
                None if can_rate(item, me, rooted)
                else "Only for your open PR, or an open issue whose code a sync can read",
                not asked["rate"] and not rate_refused,
                rate_refused or "Queue its rating from a sync started now, past the ones a sync "
                                "asks for itself"),
            "fracture": (
                "Fracture asked" if asked["fracture"] else "Fracture",
                None if can_fracture(item, edges, rooted)
                else "Only for an open issue Diplomat may write to, not split or being fixed, "
                     "whose code a sync can read",
                not asked["fracture"] and badge is None and not split_refused,
                split_refused or (
                    BUSY[badge] if badge and not asked["fracture"]
                    else "Split it into low-complexity child issues in a sync started now")),
            "fix": (
                "Start fix",
                None if can_start_fix(item) else "Only for a candidate issue Diplomat may write to",
                known and badge is None and not asked["fracture"] and not asked["revoke"]
                and ban is None,
                ban or (st.pipeline_fix_unknown(item) if not known else BUSY[badge] if badge
                        else "A split is asked for it" if asked["fracture"]
                        else "A revoke is asked for it" if asked["revoke"]
                        else "Queue its fix now, past its retry backoff")),
            "takeover": (
                "Takeover asked" if asked["takeover"] else "Authorize takeover",
                None if can_take_over(item) else "It is taken over" if taken
                else "Only for an open item Diplomat may write to, unrated or left to a person",
                not asked["takeover"] and not takeover_refused,
                takeover_refused or (
                    "Hand it to Diplomat in a sync started now: reviewed until clean and merged, "
                    "whatever its rating or diff floor" if pr else
                    "Hand it to Diplomat in a sync started now: a fix candidate whatever its "
                    "rating or triage")),
            # A revoke reads nothing: neither the ban list nor a refusal holds it.
            "revoke": (
                "Revoke asked" if asked["revoke"] else "Revoke takeover",
                None if taken or asked["takeover"] or asked["revoke"]
                else "Only for an item taken over, or whose takeover is asked",
                not asked["revoke"],
                "Take it back from Diplomat in a sync started now"
                + (": off the fast track" if pr else "") if taken
                else "Withdraw the takeover asked, before or during its sync"),
        }
