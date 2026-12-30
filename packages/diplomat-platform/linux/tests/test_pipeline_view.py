"""The Pipeline screen and its ⊶ header button, built offscreen from a literal
``PipelineTickResult``: what is pinned is how the screen draws one, not how a sync makes it.
"""

from __future__ import annotations

import math
import os
import re
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

import pytest
from test_autofix import fake_probes

from diplomat_app import bans, pipelineview
from diplomat_app.pipelineview import EventRow, PipelineView, two_lines
from diplomat_app.store import PIPELINE_ATTEMPTS, Store
from diplomat_app.widgets import dim_color
from diplomat_runtime import autofix, comms, review
from diplomat_runtime.prref import LocalRepo
from diplomat_runtime.models import Fmt

pytest.importorskip("PySide6")

from PySide6.QtCore import QPoint, QPointF, QRectF, Qt  # noqa: E402
from PySide6.QtGui import (  # noqa: E402
    QColor, QFont, QFontMetrics, QFontMetricsF, QImage, QPalette, QTextDocument)
from PySide6.QtGui import Qt as GuiQt  # noqa: E402
from PySide6.QtWidgets import QLabel  # noqa: E402

_LINUX_DIR = Path(__file__).resolve().parents[1]
_PIPELINE_SWIFT = (Path(__file__).resolve().parents[3] / "diplomat-core" / "Sources"
                   / "DiplomatCore" / "Pipeline.swift")

H = "https://github.com/o/r"


def _url(n: int, kind: str = "issue") -> str:
    return f"{H}/{'pull' if kind == 'pr' else 'issues'}/{n}"


I1, P2, P3, I4, I5, I6, I7, I8, P9 = (_url(1), _url(2, "pr"), _url(3, "pr"), _url(4), _url(5),
                                      _url(6), _url(7), _url(8), _url(9, "pr"))
LOW = {"risk": "low", "complexity": "low"}


def _item(n: int, *, kind: str = "issue", stage: str, lane: str, writable: bool = True,
          **extra) -> dict:
    return {"id": _url(n, kind), "source": "github", "kind": kind, "label": f"#{n}",
            "title": f"Item {n}", "repo": "o/r", "state": "open", "assignees": [],
            "writable": writable, "stage": stage, "lane": lane, **extra}


def _result() -> dict:
    """Four groups: issue #1, fixed by PR #2 and by #3 stacked on it; #4 fractured into #5
    and #6; someone else's #7; closed #8 and #9, the merged PR that closed it."""
    items = [
        _item(1, stage="fixing", lane="fast", rating=LOW, ratedBy="label"),
        _item(2, kind="pr", stage="fast-track", lane="fast", rating=LOW, ratedBy="label",
              why="One timeout around one call.", floor={"risk": "low", "complexity": "medium"},
              hold="CI is pending on abc1234", headSha="abc1234def", cleanAt="0ff1ce0000",
              author="me"),
        _item(3, kind="pr", stage="clean", lane="fast", rating=LOW),
        _item(4, stage="fractured", lane="fractured",
              rating={"risk": "medium", "complexity": "high"}),
        _item(5, stage="candidate", lane="fast", rating=LOW),
        _item(6, stage="unrated", lane="unrated"),
        _item(7, stage="human", lane="human", writable=False, author="carol",
              assignees=["bob", "dave"], rating={"risk": "high", "complexity": "low"},
              ratedBy="local"),
        _item(8, stage="closed", lane="done", state="closed"),
        _item(9, kind="pr", stage="merged", lane="done", state="merged"),
    ]
    nodes = [(I1, 0, 0), (P2, 1, 0), (P3, 2, 0), (I4, 0, 1), (I5, 1, 1), (I6, 1, 2),
             (I7, 0, 3), (I8, 0, 4), (P9, 1, 4)]
    edges = [(I1, P2, "fixes"), (P2, P3, "stacked"), (I1, P3, "fixes"), (I4, I5, "child"),
             (I4, I6, "child"), (I8, P9, "fixes")]
    events = [("2026-11-20T10:00:00Z", P2, "rated", "low risk, low complexity"),
              ("2026-11-20T10:01:00Z", I1, "labelled", "risk:low, complexity:low"),
              ("2026-11-20T10:02:00Z", P2, "fast-track", "labelled diplomat:fast-track"),
              ("2026-11-20T10:05:00Z", P2, "held", "CI is pending on abc1234")]
    return {"at": "2026-11-20T10:06:00Z", "items": items,
            "graph": {"nodes": [{"id": i, "column": c, "row": r} for i, c, r in nodes],
                      "edges": [{"from": a, "to": b, "kind": k} for a, b, k in edges]},
            "effects": [],
            "events": [{"at": t, "item": i, "kind": k, "detail": d} for t, i, k, d in events],
            "notices": [], "unread": [], "fixable": [I5], "read": [it["id"] for it in items]}


def _rect(column: int, row: int) -> QRectF:
    """170x88 cards, 48 between columns and 16 between rows, inside 28/12 margins."""
    return QRectF(28 + column * 218, 12 + row * 104, 170, 88)


@pytest.fixture
def app():
    from PySide6.QtWidgets import QApplication

    return QApplication.instance() or QApplication([])


@pytest.fixture
def store(app, monkeypatch):
    monkeypatch.setattr(Store, "refresh_allocator_install_async", lambda self: None)
    monkeypatch.setattr(Store, "refresh_update_status_async", lambda self: None)
    fake_probes(monkeypatch)
    st = Store()
    st.me = "me"
    st.pipeline_enabled = True
    # No item of _result() is mine.
    st.pipeline_mine_only = False
    st.pipeline_result = _result()
    return st


def _fixing(monkeypatch, n: int) -> None:
    row = autofix.RunningAgent(pr_number=0, label=f"Auto · Issues · #{n} · quick",
                               kind="issues", tracked=True, item=f"o/r#{n}")
    monkeypatch.setattr(Store, "running_tasks", property(lambda self: [row]))


def _labels(widget) -> list[str]:
    return [label.text() for label in widget.findChildren(QLabel) if label.parent() is not None]


def _tip(widget) -> str:
    """Its tooltip as Qt draws it: as markup when the text might be some."""
    tip = widget.toolTip()
    if not GuiQt.mightBeRichText(tip):
        return tip
    shown = QTextDocument()
    shown.setHtml(tip)
    return shown.toPlainText()


# MARK: the graph


def test_one_card_per_node_at_its_column_and_row(store):
    view = PipelineView(store)
    assert view.canvas.cards == {I1: _rect(0, 0), P2: _rect(1, 0), P3: _rect(2, 0),
                                 I4: _rect(0, 1), I5: _rect(1, 1), I6: _rect(1, 2),
                                 I7: _rect(0, 3), I8: _rect(0, 4), P9: _rect(1, 4)}
    # Three columns and five rows, so the scroll area scrolls the whole graph.
    assert (view.canvas.minimumWidth(), view.canvas.minimumHeight()) == (
        2 * 28 + 3 * 170 + 2 * 48, 2 * 12 + 5 * 88 + 4 * 16)


def test_each_edge_is_one_connector_from_a_right_side_to_a_left_side(store):
    view = PipelineView(store)
    cards = view.canvas.cards
    drawn = {(c.source, c.target): c for c in view.canvas.connectors}
    assert set(drawn) == {(I1, P2), (P2, P3), (I1, P3), (I4, I5), (I4, I6), (I8, P9)}
    assert {k: c.style for k, c in drawn.items()} == {
        (I1, P2): Qt.PenStyle.SolidLine, (I1, P3): Qt.PenStyle.SolidLine,
        (I8, P9): Qt.PenStyle.SolidLine, (P2, P3): Qt.PenStyle.DotLine,
        (I4, I5): Qt.PenStyle.DashLine, (I4, I6): Qt.PenStyle.DashLine}
    for (a, b), c in drawn.items():
        assert c.start.x() == cards[a].right()
        assert cards[a].top() < c.start.y() < cards[a].bottom()
        assert c.tip.x() == cards[b].left()
        assert cards[b].top() < c.tip.y() < cards[b].bottom()
        # The arrowhead's tip touches the card; the line meets the arrowhead's base.
        assert c.arrow[0] == c.tip
        end, start = c.path.pointAtPercent(1.0), c.path.pointAtPercent(0.0)
        assert (end.x(), end.y()) == pytest.approx((cards[b].left() - 7, c.tip.y()))
        assert (start.x(), start.y()) == pytest.approx((c.start.x(), c.start.y()))


def test_connectors_sharing_a_side_take_their_own_places_on_it(store):
    """In the order they head off or come in from."""
    view = PipelineView(store)
    drawn = {(c.source, c.target): c for c in view.canvas.connectors}
    upper, lower, middle = 12 + 88 / 3, 12 + 88 * 2 / 3, 12 + 44
    assert drawn[(I1, P2)].start.y() == pytest.approx(upper)
    assert drawn[(I1, P3)].start.y() == pytest.approx(lower)
    assert drawn[(P2, P3)].tip.y() == pytest.approx(upper)
    assert drawn[(I1, P3)].tip.y() == pytest.approx(lower)
    assert drawn[(P2, P3)].start.y() == pytest.approx(middle)
    assert drawn[(I1, P2)].tip.y() == pytest.approx(middle)


def _crossings(canvas) -> list[tuple[str, str, str]]:
    hits = []
    for c in canvas.connectors:
        points = [c.path.pointAtPercent(i / 400) for i in range(401)]
        for card, rect in canvas.cards.items():
            inside = rect.adjusted(1, 1, -1, -1)
            if any(inside.contains(p) for p in points):
                hits.append((c.source, c.target, card))
    return hits


def test_no_connector_crosses_a_card(store):
    view = PipelineView(store)
    assert len(view.canvas.connectors) == 6
    assert _crossings(view.canvas) == []


def test_a_connector_into_its_own_or_an_earlier_column_goes_round_the_cards(store):
    """Only a cycle puts a target in or before its source's column."""
    x, y, z = _url(10), _url(11, "pr"), _url(12, "pr")
    store.pipeline_result = {
        "at": "2026-11-20T10:00:00Z", "effects": [], "events": [], "notices": [],
        "unread": [], "fixable": [], "read": [x, y, z],
        "items": [_item(10, stage="fixing", lane="fast"),
                  _item(11, kind="pr", stage="human", lane="human"),
                  _item(12, kind="pr", stage="human", lane="human")],
        "graph": {"nodes": [{"id": x, "column": 0, "row": 0}, {"id": y, "column": 1, "row": 0},
                            {"id": z, "column": 1, "row": 1}],
                  "edges": [{"from": x, "to": y, "kind": "fixes"},
                            {"from": y, "to": z, "kind": "stacked"},
                            {"from": z, "to": x, "kind": "stacked"}]}}
    view = PipelineView(store)
    cards = view.canvas.cards
    drawn = {(c.source, c.target): c for c in view.canvas.connectors}
    for (a, b) in ((y, z), (z, x)):
        assert drawn[(a, b)].start.x() == cards[a].right()
        assert drawn[(a, b)].tip.x() == cards[b].left()
    assert _crossings(view.canvas) == []
    # Back into column 0 it bends in the margin left of it, inside the canvas.
    lefts = [drawn[(z, x)].path.pointAtPercent(i / 100).x() for i in range(101)]
    assert min(lefts) == pytest.approx(28 - 24)


# MARK: lanes


def test_each_lane_chip_counts_its_items(store):
    view = PipelineView(store)
    assert [view.lane_chips[k].text() for k, _ in pipelineview.LANES] == [
        "All 9", "Fast 4", "Human 1", "Unrated 1", "Fractured 1", "Done 2"]
    assert view.lane_chips["all"].isChecked()


def test_a_lane_keeps_whole_groups_and_closes_up_their_rows(store):
    view = PipelineView(store)
    view.lane_chips["unrated"].click()
    # #6 is the only unrated item; its parent and its sibling stay beside it.
    assert view.canvas.cards == {I4: _rect(0, 0), I5: _rect(1, 0), I6: _rect(1, 1)}
    assert {(c.source, c.target) for c in view.canvas.connectors} == {(I4, I5), (I4, I6)}
    view.lane_chips["human"].click()
    assert view.canvas.cards == {I7: _rect(0, 0)}
    assert view.canvas.connectors == []
    view.lane_chips["done"].click()
    assert view.canvas.cards == {I8: _rect(0, 0), P9: _rect(1, 0)}
    view.lane_chips["fast"].click()
    assert view.canvas.cards == {I1: _rect(0, 0), P2: _rect(1, 0), P3: _rect(2, 0),
                                 I4: _rect(0, 1), I5: _rect(1, 1), I6: _rect(1, 2)}
    assert [k for k, chip in view.lane_chips.items() if chip.isChecked()] == ["fast"]


def test_an_empty_lane_says_so(store):
    store.pipeline_result = {**_result(), "items": [i for i in _result()["items"]
                                                    if i["lane"] != "human"]}
    view = PipelineView(store)
    view.lane_chips["human"].click()
    assert view.canvas.cards == {}
    assert view.canvas.placeholder == "Nothing in this lane."


def _mine(result: dict, *ns: int) -> dict:
    """``result`` with the items numbered ``ns`` the operator's."""
    ids = {_url(n, kind) for n in ns for kind in ("issue", "pr")}
    return {**result, "items": [{**i, "mine": True} if i["id"] in ids else i
                                for i in result["items"]]}


NOT_MINE = ("Nothing in {} is yours: no issue or PR you opened or are assigned. Turn Only mine "
            "off to see everyone's.").format


def test_only_mine_keeps_each_group_with_a_card_of_mine_whole():
    """Someone else's issue my PR fixes stays beside it; an item in no node is a group of
    its own."""
    result = _mine(_result(), 2)
    cut = pipelineview.mine_only(result)
    assert [i["id"] for i in cut["items"]] == [I1, P2, P3]
    assert [n["id"] for n in cut["graph"]["nodes"]] == [I1, P2, P3]
    assert [(e["from"], e["to"]) for e in cut["graph"]["edges"]] == [
        (I1, P2), (P2, P3), (I1, P3)]
    assert (cut["events"], cut["notices"]) == (result["events"], result["notices"])
    loose, other = ({**_item(n, stage="unrated", lane="unrated"), "mine": mine}
                    for n, mine in ((10, True), (11, False)))
    cut = pipelineview.mine_only({**result, "items": result["items"] + [loose, other]})
    assert [i["id"] for i in cut["items"]] == [I1, P2, P3, loose["id"]]
    assert pipelineview.mine_only(_result())["items"] == []


def test_only_mine_shows_the_groups_with_a_card_of_mine_and_its_chip_turns_it_off(store):
    store.pipeline_result = _mine(_result(), 2, 5)
    store.pipeline_mine_only = True
    view = PipelineView(store)
    view.select(I7)
    chip = view.mine_chip
    assert (chip.text(), chip.isChecked(), _tip(chip)) == (
        "Only mine", True, "Show only the groups with an issue or PR you opened or are assigned")
    row = _row_of(view.layout(), chip)
    lanes = [row.itemAt(i).widget() for i in range(row.count())]
    assert lanes.index(chip) < lanes.index(view.lane_chips["all"])
    assert view.selected is None
    assert view.canvas.cards == {I1: _rect(0, 0), P2: _rect(1, 0), P3: _rect(2, 0),
                                 I4: _rect(0, 1), I5: _rect(1, 1), I6: _rect(1, 2)}
    assert [view.lane_chips[k].text() for k, _ in pipelineview.LANES] == [
        "All 6", "Fast 4", "Human 0", "Unrated 1", "Fractured 1", "Done 0"]
    assert view.status.text().startswith("6 items · 4 fast · ")
    chip.click()
    assert (store.pipeline_mine_only, chip.isChecked(), len(view.canvas.cards)) == (
        False, False, 9)
    assert view.lane_chips["all"].text() == "All 9"
    chip.click()
    assert (store.pipeline_mine_only, chip.isChecked(), len(view.canvas.cards)) == (
        True, True, 6)


def test_with_nothing_of_mine_only_mine_says_so_and_stays_in_reach(store, monkeypatch):
    monkeypatch.setattr(review, "repo_roots", lambda: [LocalRepo("o", "r", "/src/r")])
    store.pipeline_mine_only = True
    view = PipelineView(store)
    assert view.canvas.cards == {}
    assert view.canvas.placeholder == NOT_MINE("o/r")
    assert view.lane_chips["all"].text() == "All 0"
    assert not view.mine_chip.isHidden() and view.mine_chip.isEnabled()
    view.mine_chip.click()
    assert (len(view.canvas.cards), view.canvas.placeholder) == (9, "")


def test_nothing_of_mine_is_said_before_what_the_sync_did_not_read():
    """Only where the root shows something: then Only mine is what hides it."""
    assert pipelineview.empty_text("o/r", True, not_mine=True) == NOT_MINE("o/r")
    assert pipelineview.empty_text("o/r", False) == (
        "The last sync found no open issue or PR in o/r.")


WEB = "https://github.com/o/web"
MINE, CROSS_FIX, WEB_ISSUE, WEB_FIX = (f"{H}/issues/50", f"{WEB}/pull/51", f"{WEB}/issues/52",
                                       f"{WEB}/pull/53")
ENG, OPS = "https://linear.app/acme/issue/ENG-54", "https://linear.app/acme/issue/OPS-55"
GITLAB = LocalRepo("g", "third", "/src/third", host="gitlab.com")


def _roots_result() -> dict:
    """o/r#50 is fixed by a PR of o/web; OPS's team names no root."""
    def item(item_id: str, repo: str, source: str = "github") -> dict:
        return {"id": item_id, "source": source, "kind": "pr" if "/pull/" in item_id else "issue",
                "label": item_id.rsplit("/", 1)[-1], "title": item_id, "repo": repo,
                "state": "open", "assignees": [], "writable": True, "stage": "unrated",
                "lane": "unrated"}

    nodes = [(MINE, 0, 0), (CROSS_FIX, 1, 0), (WEB_ISSUE, 0, 1), (WEB_FIX, 1, 1), (ENG, 0, 2),
             (OPS, 0, 3)]
    return {**_result(),
            "items": [item(MINE, "o/r"), item(CROSS_FIX, "o/web"), item(WEB_ISSUE, "o/web"),
                      item(WEB_FIX, "o/web"), item(ENG, "ENG", "linear"),
                      item(OPS, "OPS", "linear")],
            "graph": {"nodes": [{"id": i, "column": c, "row": r} for i, c, r in nodes],
                      "edges": [{"from": MINE, "to": CROSS_FIX, "kind": "fixes"},
                                {"from": WEB_ISSUE, "to": WEB_FIX, "kind": "fixes"}]},
            "notices": ["o/web: a page timed out"], "fixable": [], "read": []}


@pytest.fixture
def two_roots(store, monkeypatch):
    roots = [LocalRepo("o", "r", "/src/r"), LocalRepo("o", "web", "/src/web"), GITLAB]
    monkeypatch.setattr(review, "repo_roots", lambda: roots)
    store.pipeline_linear_teams_raw = "ENG=O/Web, OPS=g/fourth"
    store.pipeline_result = _roots_result()
    return store


def test_the_picked_root_shows_its_groups_whole_and_those_in_no_root(two_roots):
    store = two_roots
    store.select_repo("o/r")
    view = PipelineView(store)
    assert view.canvas.cards == {MINE: _rect(0, 0), CROSS_FIX: _rect(1, 0), OPS: _rect(0, 1)}
    assert {(c.source, c.target) for c in view.canvas.connectors} == {(MINE, CROSS_FIX)}
    assert view.lane_chips["all"].text() == "All 3"
    assert view.status.text().startswith("3 items · 0 fast · ")
    assert view.notices_banner.text() == "⚠ o/web: a page timed out"
    # A pick while the screen is open redraws it.
    store.select_repo("o/web")
    assert set(view.canvas.cards) == {MINE, CROSS_FIX, WEB_ISSUE, WEB_FIX, ENG, OPS}
    assert view.lane_chips["all"].text() == "All 6"
    store.select_repo(GITLAB.key)
    assert view.canvas.cards == {OPS: _rect(0, 0)}


def test_a_pick_with_nothing_to_show_says_what_the_sync_did_with_it(two_roots):
    store = two_roots
    store.pipeline_result = {**_roots_result(),
                             "items": [i for i in _roots_result()["items"] if i["id"] == WEB_ISSUE]}
    store.select_repo("o/r")
    view = PipelineView(store)
    assert view.canvas.placeholder == "The last sync found no open issue or PR in o/r."
    store.pipeline_result = {**store.pipeline_result, "unread": ["O/R"]}
    store.pipeline_changed.emit()
    assert view.canvas.placeholder == ("The last sync did not read all of o/r, and found no "
                                       "open issue or PR in what it did.")
    store.select_repo(GITLAB.key)
    assert view.canvas.placeholder == "The last sync found no open issue or PR in g/third."
    # Only mine hides nothing of a root that shows nothing.
    store.pipeline_mine_only = True
    assert view.canvas.placeholder == "The last sync found no open issue or PR in g/third."
    store.pipeline_result = {**store.pipeline_result, "unread": ["gitlab.com/g/third"]}
    store.pipeline_changed.emit()
    assert view.canvas.placeholder == ("The last sync did not read all of g/third, and found no "
                                       "open issue or PR in what it did.")


def test_a_gitlab_pick_with_nothing_of_mine_says_only_mine_hides_it(two_roots):
    """It shows the groups in no root."""
    store = two_roots
    store.pipeline_mine_only = True
    store.select_repo(GITLAB.key)
    view = PipelineView(store)
    assert (view.canvas.cards, view.canvas.placeholder) == ({}, NOT_MINE("g/third"))
    store.pipeline_mine_only = False
    assert view.canvas.cards == {OPS: _rect(0, 0)}


OFF = "The pipeline is off for {}. Switch it on in Settings → Pipeline → Repos.".format


def test_a_root_switched_off_is_said_after_only_mine_and_before_what_the_sync_did_not_read():
    """In ``PipelineView.emptyText``'s order."""
    assert pipelineview.empty_text("o/r", True, off=True) == OFF("o/r")
    assert pipelineview.empty_text("o/r", True, not_mine=True, off=True) == NOT_MINE("o/r")


def test_a_root_the_pipeline_is_off_for_shows_no_card_and_says_where_to_switch_it_on(two_roots):
    """Before any sync too, and with Only mine on; with the pipeline itself off, the last
    result as it is."""
    store = two_roots
    store.select_repo("o/r")
    store.set_pipeline_root("o/r", False)
    view = PipelineView(store)
    assert (view.canvas.cards, view.canvas.placeholder, view.lane_chips["all"].text()) == (
        {}, OFF("o/r"), "All 0")
    assert view.status.text().startswith("0 items · 0 fast · last sync ")
    store.pipeline_mine_only = True
    assert view.canvas.placeholder == OFF("o/r")
    store.pipeline_result = None
    store.pipeline_changed.emit()
    assert view.canvas.placeholder == OFF("o/r")
    store.select_repo("o/web")
    assert view.canvas.placeholder == "No sync has run yet."
    store.pipeline_result = _roots_result()
    store.pipeline_mine_only = False
    assert len(view.canvas.cards) == 6
    store.select_repo(GITLAB.key)
    assert view.canvas.cards == {OPS: _rect(0, 0)}
    store.select_repo("o/r")
    store.pipeline_enabled = False
    store.pipeline_changed.emit()
    assert set(view.canvas.cards) == {MINE, CROSS_FIX, OPS}


# MARK: cards


def test_done_cards_dim_and_a_card_diplomat_may_not_write_is_locked(store):
    view = PipelineView(store)
    faces = view.canvas.faces
    assert {i for i, f in faces.items() if f.dimmed} == {I8, P9}
    assert {i for i, f in faces.items() if f.locked} == {I7}
    assert (faces[P2].risk, faces[P2].complexity, faces[P2].stage, faces[P2].hold) == (
        "low", "low", "fast-track", "CI is pending on abc1234")
    assert (faces[I6].risk, faces[I6].complexity) == (None, None)
    assert (faces[P2].glyph, faces[I1].glyph) == ("⎇", "⊙")


def test_the_painted_cards_show_the_dimming_and_the_lock(store):
    view = PipelineView(store)
    canvas = view.canvas
    canvas.resize(canvas.minimumSize())
    image = canvas.grab().toImage()
    cards = canvas.cards

    def stripe(item: str) -> str:
        return image.pixelColor(int(cards[item].left()) + 1,
                                int(cards[item].center().y())).name(QColor.NameFormat.HexArgb)

    def lock(item: str) -> str:
        return image.pixelColor(int(cards[item].right()) - 13,
                                int(cards[item].top()) + 16).name(QColor.NameFormat.HexArgb)

    # #6 is unrated and #8 done: one grey stripe, and the done one painted faded.
    assert stripe(I6) == "#ff9aa0a6"
    assert stripe(I8) != stripe(I6)
    dim, bare = dim_color(), QColor(lock(I6))
    over = [round(d * dim.alphaF() + b * (1 - dim.alphaF())) for d, b in
            zip(dim.getRgb()[:3], bare.getRgb()[:3], strict=True)]
    assert QColor(lock(I7)).getRgb()[:3] == pytest.approx(over, abs=2)
    assert lock(I7) != lock(I6)


@pytest.mark.parametrize("family", ["DejaVu Sans", None])
def test_a_held_cards_mark_sits_right_after_its_rating_chips(store, monkeypatch, family):
    """In a wide font as well: the chips give up padding before anything touches."""
    from PySide6.QtGui import QFontInfo, QPainter

    font = QFont(family) if family else QFont()
    if family and QFontInfo(font).family() != family:
        pytest.skip(f"{family} is not installed")
    boxes: list[tuple[float, float, str]] = []
    chip, hold = pipelineview._paint_chip, pipelineview._paint_hold

    def chip_spy(p, x, y, text, tint, **kw):
        width = chip(p, x, y, text, tint, **kw)
        boxes.append((x - width, x, text) if kw.get("right") else (x, x + width, text))
        return width

    def hold_spy(p, box, color):
        boxes.append((box.left(), box.right(), "hold"))
        hold(p, box, color)

    monkeypatch.setattr(pipelineview, "_paint_chip", chip_spy)
    monkeypatch.setattr(pipelineview, "_paint_hold", hold_spy)
    canvas = pipelineview.GraphCanvas()
    rect = pipelineview.card_rect(0, 0)
    image = QImage(int(rect.right()) + 10, int(rect.bottom()) + 10, QImage.Format.Format_ARGB32)
    levels = [*pipelineview.LEVEL_SHORT, None]
    for stage in pipelineview.STAGE_TINT:
        for risk in levels:
            for complexity in levels:
                boxes.clear()
                face = pipelineview.CardFace(glyph="⊙", label="#1", title="t", risk=risk,
                                             complexity=complexity, stage=stage, lane="fast",
                                             badge=None, locked=False, hold="on hold")
                p = QPainter(image)
                p.setFont(font)
                canvas._paint_card(p, rect, face, False)
                p.end()
                boxes.sort()
                edges = [rect.left() + 10, *(e for box in boxes for e in box[:2]),
                         rect.right() - 8]
                assert [b[2] for b in boxes][2:] == ["hold", stage.upper()], boxes
                assert boxes[2][0] == boxes[1][1] + 4, boxes
                assert edges == sorted(edges), (stage, risk, complexity, boxes)


def test_badges_follow_the_queue(store, monkeypatch):
    view = PipelineView(store)
    assert {i: f.badge for i, f in view.canvas.faces.items() if f.badge} == {}
    _fixing(monkeypatch, 5)
    store.queued_tasks = [autofix.QueuedTask(
        autofix.queue_key(autofix.QUEUE_REVIEW_ACTION, "o/r#2"),
        autofix.AgentJob(kind="review", audit_action="review", label="Review · #2",
                         prompt=""), 1)]
    store.tasks_changed.emit()
    assert {i: f.badge for i, f in view.canvas.faces.items() if f.badge} == {
        I5: "agent", P2: "queued"}


def test_a_badge_leaves_the_source_glyph_as_it_is_without_one(store, monkeypatch):
    _fixing(monkeypatch, 5)
    view = PipelineView(store)
    canvas = view.canvas
    canvas.resize(canvas.minimumSize())
    image = canvas.grab().toImage()

    def glyph(item: str):
        rect = canvas.cards[item]
        return image.copy(int(rect.left()) + 10, int(rect.top()) + 7, 14, 14)

    assert (canvas.faces[I5].badge, canvas.faces[I6].badge) == ("agent", None)
    assert glyph(I5) == glyph(I6)


def test_two_lines_cuts_the_second():
    font = QFont()
    font.setPixelSize(10)
    words = " ".join(f"word{n}" for n in range(40))
    first, second = two_lines(words, font, 150)
    assert words.startswith(first)
    assert second.endswith("…")
    assert two_lines("Short", font, 150) == ["Short"]
    # Qt counts an emoji as two units; the cut still falls between whole characters.
    emoji = "🙂 " * 40
    first, second = two_lines(emoji, font, 150)
    assert emoji.startswith(first) and set(first) <= {"🙂", " "}


# MARK: the detail


def _select(view, item_id: str, mods=Qt.KeyboardModifier.NoModifier) -> None:
    from PySide6.QtTest import QTest

    centre = (view.canvas.cards[item_id].center() * view.canvas.zoom).toPoint()
    QTest.mouseClick(view.canvas, Qt.MouseButton.LeftButton, mods, centre)


def test_a_click_selects_the_card_and_its_detail_shows_its_traversal_newest_first(store):
    view = PipelineView(store)
    assert view.event_rows == []
    _select(view, P2)
    assert view.selected == P2
    assert view.canvas.selection == {P2}
    assert [(r.step["kind"], r.step["at"]) for r in view.event_rows] == [
        ("held", "2026-11-20T10:05:00Z"), ("fast-track", "2026-11-20T10:02:00Z"),
        ("rated", "2026-11-20T10:00:00Z")]
    texts = _labels(view.detail)
    for line in ("#2", "GitHub PR", "Item 2", "FAST-TRACK", "RISK LOW", "COMPLEXITY LOW",
                 "Read off its labels.", "“One timeout around one call.”",
                 "Its diff allows no less than risk low · complexity medium.",
                 "Held: CI is pending on abc1234",
                 "Writable: Diplomat may label it and act on it.", "By @me · unassigned",
                 "Head abc1234 · clean at 0ff1ce0", "TRAVERSAL", "3"):
        assert line in texts, line
    # A click beside every card clears the selection.
    from PySide6.QtTest import QTest

    QTest.mouseClick(view.canvas, Qt.MouseButton.LeftButton, Qt.KeyboardModifier.NoModifier,
                     QPoint(5, 5))
    assert view.selected is None
    assert view.event_rows == []


def test_someone_elses_item_says_who_holds_it(store):
    view = PipelineView(store)
    view.select(I7)
    texts = _labels(view.detail)
    assert "Read only: Diplomat shows it and writes nothing to it." in texts
    assert "By @carol · assigned to @bob, @dave" in texts
    assert "Rated here." in texts
    assert "Nothing logged about it yet." in texts


@pytest.mark.parametrize("label, whole", [
    ("#1810", True),
    # A root's `owner/repo#N`: the pane does not scroll sideways.
    ("software-mansion/react-native-reanimated#6789", False),
])
def test_the_head_label_is_cut_only_past_the_detail_and_nothing_else_is(store, app, label,
                                                                        whole):
    result = _result()
    result["items"][1] = {**result["items"][1], "label": label}
    store.pipeline_result = result
    view = PipelineView(store)
    view.resize(1100, 700)
    view.show()
    try:
        view.select(P2)
        app.processEvents()
        port = view.detail_scroll.viewport().width()
        assert view.detail.minimumSizeHint().width() <= port
        assert view.detail.width() == port
        [head] = view.detail.findChildren(pipelineview._Head)
        assert head.text() == label and label in head.toolTip()
        drawn = head.fontMetrics().elidedText(label, head.elide, head.width())
        assert (drawn == label) is whole
        [kind] = [w for w in view.detail.findChildren(QLabel) if w.text() == "GitHub PR"]
        assert kind.mapTo(view.detail, kind.rect().topRight()).x() < port
    finally:
        view.close()


WORD = "0123456789abcdef" * 4


@pytest.mark.parametrize("field", ["title", "why", "hold", "event"])
def test_a_word_wider_than_the_detail_breaks_inside_it(store, app, field):
    result = _result()
    if field == "event":
        result["events"].append({"at": "2026-11-20T10:07:00Z", "item": P2, "kind": "held",
                                 "detail": WORD})
    else:
        result["items"][1] = {**result["items"][1], field: WORD}
    store.pipeline_result = result
    view = PipelineView(store)
    view.resize(1100, 700)
    view.show()
    try:
        view.select(P2)
        for _ in range(3):
            app.processEvents()
        port = view.detail_scroll.viewport().width()
        assert view.detail.minimumSizeHint().width() <= port
        assert view.detail.width() == port
        [link] = view.detail.findChildren(pipelineview._Link)
        [shown] = [w for w in view.detail.findChildren(QLabel) if WORD in w.text()]
        for label in (link, shown):
            assert label.mapTo(view.detail, label.rect().topRight()).x() < port
        assert shown.height() > shown.minimumSizeHint().height()
    finally:
        view.close()


def test_a_word_wider_than_the_screen_in_a_banner_leaves_its_width(store):
    view = PipelineView(store)
    narrowest = view.minimumSizeHint().width()
    store.pipeline_error = f"diplomat-core pipeline-tick failed: {WORD * 3}"
    store.pipeline_result = {**_result(), "notices": [WORD * 3]}
    store.pipeline_changed.emit()
    assert view.minimumSizeHint().width() == narrowest


def test_a_label_cut_for_width_keeps_its_number(store, app, monkeypatch):
    """On the card, the detail's head and its link alike."""
    import PySide6.QtGui as QtGui

    drawn: list[tuple[str, str]] = []

    class Recording(QtGui.QPainter):
        def __init__(self, *args):
            super().__init__(*args)
            self.on = type(args[0]).__name__ if args else ""

        def drawText(self, *args):  # noqa: N802
            drawn.extend((self.on, a) for a in args if isinstance(a, str))
            return super().drawText(*args)

    monkeypatch.setattr(pipelineview, "QPainter", Recording)
    monkeypatch.setattr(QtGui, "QPainter", Recording)
    label = "software-mansion/react-native-reanimated#6789"
    url = "https://github.com/software-mansion/react-native-reanimated/pull/6789"
    result = _result()
    result["items"][1] = {**result["items"][1], "label": label, "id": url}
    for node in result["graph"]["nodes"]:
        node["id"] = url if node["id"] == P2 else node["id"]
    for edge in result["graph"]["edges"]:
        edge.update({k: url for k in ("from", "to") if edge[k] == P2})
    store.pipeline_result = result
    view = PipelineView(store)
    view.resize(1100, 700)
    view.show()
    try:
        app.processEvents()
        view.canvas.grab()
        view.select(url)
        app.processEvents()
        view.detail.grab()
        cut = {(on, t[-5:]) for on, t in drawn if "…" in t}
        assert {(type(view.canvas).__name__, "#6789"), ("_Head", "#6789"),
                ("_Link", "/6789")} <= cut, drawn
    finally:
        view.close()


def test_picking_a_card_shows_its_detail_from_the_top(store, app):
    result = _result()
    result["events"] += [{"at": "2026-11-20T10:06:00Z", "item": item, "kind": "held",
                          "detail": f"step {n}"} for item in (P2, I1) for n in range(40)]
    store.pipeline_result = result
    view = PipelineView(store)
    view.resize(1100, 520)
    view.show()
    bar = view.detail_scroll.verticalScrollBar()

    def pick(item_id):
        view.select(item_id)
        for _ in range(3):
            app.processEvents()

    try:
        pick(P2)
        assert bar.maximum() > 0
        bar.setValue(bar.maximum())
        pick(I1)
        assert (bar.maximum() > 0, bar.value()) == (True, 0)
    finally:
        view.close()


def test_selection_and_lane_survive_a_rebuild_and_an_opening_resets_them(store):
    """The zoom as well."""
    view = PipelineView(store)
    view.lane_chips["fast"].click()
    view.select(P2)
    store.pipeline_result = _result()
    store.pipeline_changed.emit()
    store.tasks_changed.emit()
    assert (view.lane, view.selected, view.canvas.selection) == ("fast", P2, {P2})
    assert len(view.event_rows) == 3
    _select(view, I5, Qt.KeyboardModifier.ControlModifier)
    _wheel(view.canvas, QPointF(100, 100), 4 * 120)
    store.pipeline_changed.emit()
    assert (view.selection, view.anchor, view.canvas.zoom) == (
        {P2, I5}, I5, pytest.approx(1.1 ** 4))
    view.open()
    assert (view.lane, view.selection, view.anchor) == ("all", frozenset(), None)
    assert (view.canvas.zoom, view.zoom_chip.text()) == (1.0, "100%")
    assert view.lane_chips["all"].isChecked()
    assert len(view.canvas.cards) == 9


def test_a_selection_whose_item_is_gone_is_dropped(store):
    view = PipelineView(store)
    view.select(P2)
    store.pipeline_result = {**_result(), "items": [i for i in _result()["items"]
                                                    if i["id"] != P2]}
    store.pipeline_changed.emit()
    assert view.selected is None
    assert P2 not in view.canvas.cards


# MARK: the arrow keys

#: Each arrow in turn from no selection, and the card it selects. PipelineTest's
#: "pipeline: arrow keys" walks the same.
_WALK = [(Qt.Key.Key_Right, I1), (Qt.Key.Key_Right, P2), (Qt.Key.Key_Right, P3),
         (Qt.Key.Key_Right, P3), (Qt.Key.Key_Down, I5), (Qt.Key.Key_Down, I6),
         (Qt.Key.Key_Left, I4), (Qt.Key.Key_Up, I1), (Qt.Key.Key_Down, I4),
         (Qt.Key.Key_Down, I6), (Qt.Key.Key_Down, I7), (Qt.Key.Key_Down, I8),
         (Qt.Key.Key_Right, P9), (Qt.Key.Key_Down, P9), (Qt.Key.Key_Up, I7),
         (Qt.Key.Key_Left, I7)]


def test_each_arrow_steps_to_the_nearest_row_that_way_then_the_nearest_column(store):
    """Past an edge, nowhere."""
    cards = PipelineView(store).canvas.cards
    at, walked = None, []
    for key, _ in _WALK:
        at = pipelineview.step(cards, at, *pipelineview.ARROWS[key])
        walked.append(at)
    assert walked == [want for _, want in _WALK]


def test_a_selection_off_the_graph_starts_at_its_first_card_and_an_empty_graph_has_none(store):
    assert pipelineview.step(PipelineView(store).canvas.cards, _url(99), 0, -1) == I1
    assert pipelineview.step({}, I1, 1, 0) is None


def test_two_selections_in_one_turn_open_no_window_of_their_own(store):
    """As a held arrow key makes them."""
    from PySide6.QtTest import QTest
    from PySide6.QtWidgets import QApplication

    view = PipelineView(store)
    try:
        view.show()
        view.activateWindow()
        assert QTest.qWaitForWindowActive(view)
        view.select(I1)
        view.select(P2)
        QApplication.processEvents()
        assert [w for w in QApplication.topLevelWidgets()
                if w.isVisible() and isinstance(w, QLabel)] == []
        assert QApplication.activeWindow() is view
    finally:
        view.close()


def _press(window, key) -> None:
    from PySide6.QtTest import QTest

    QTest.keyClick(window.windowHandle(), key)


def test_the_arrow_keys_select_wherever_the_screen_has_focus_and_nowhere_else(store):
    from PySide6.QtTest import QTest
    from diplomat_app.panel import Panel

    panel = Panel(store)
    view = panel.pipeline_view
    try:
        panel.show()
        panel.activateWindow()
        assert QTest.qWaitForWindowActive(panel)
        panel.pipeline_btn.click()
        walked = []
        for key, _ in _WALK:
            _press(panel, key)
            walked.append(view.selected)
        assert walked == [want for _, want in _WALK]
        assert view.canvas.selection == {I7} and "Item 7" in _labels(view.detail)
        # A lane chip's own arrow keys would pick the next chip.
        view.lane_chips["fast"].setFocus()
        _press(panel, Qt.Key.Key_Right)
        assert (view.selected, view.lane) == (I6, "all")
        panel.pipeline_btn.setFocus()
        _press(panel, Qt.Key.Key_Down)
        assert view.selected == I6
        QTest.mouseClick(view.canvas, Qt.MouseButton.LeftButton,
                         pos=view.canvas.cards[I5].center().toPoint())
        assert view.selected == I5
        _press(panel, Qt.Key.Key_Down)
        assert view.selected == I6 and view.canvas.hasFocus()
        _press(panel, Qt.Key.Key_Escape)
        assert panel._screen == "main"
        _press(panel, Qt.Key.Key_Down)
        assert view.selected == I6
    finally:
        panel.hide()
        panel.deleteLater()


@pytest.mark.parametrize("zoom", [1.0, 1.5])
def test_an_arrow_scrolls_the_card_it_selects_into_view_with_room_around_it(store, zoom):
    from PySide6.QtTest import QTest

    view = PipelineView(store)
    view.resize(700, 300)
    try:
        view.show()
        view.activateWindow()
        assert QTest.qWaitForWindowActive(view)
        view.open()
        view._set_zoom(zoom)
        scroll = view.graph_scroll

        def shown(item_id: str) -> bool:
            port = scroll.viewport()
            m = pipelineview.SCROLL_MARGIN
            room = (_scaled(view.canvas.cards[item_id], zoom).adjusted(-m, -m, m, m)
                    & QRectF(view.canvas.rect()))
            return QRectF(scroll.horizontalScrollBar().value(), scroll.verticalScrollBar().value(),
                          port.width(), port.height()).contains(room)

        assert not shown(P3) and not shown(I8)
        for key, want in _WALK:
            _press(view, key)
            assert (view.selected, shown(want)) == (want, True), key
    finally:
        view.close()


def test_an_arrow_past_the_edge_keeps_the_detail_where_it_was(store, app):
    from PySide6.QtTest import QTest

    result = _result()
    result["events"] += [{"at": "2026-11-20T10:06:00Z", "item": P3, "kind": "held",
                          "detail": f"step {n}"} for n in range(40)]
    store.pipeline_result = result
    view = PipelineView(store)
    view.resize(1100, 520)
    bar = view.detail_scroll.verticalScrollBar()
    try:
        view.show()
        view.activateWindow()
        assert QTest.qWaitForWindowActive(view)
        view.open()
        view.select(P3)
        for _ in range(3):
            app.processEvents()
        bar.setValue(bar.maximum())
        bottom = bar.value()
        _press(view, Qt.Key.Key_Right)
        assert (view.selected, bottom > 0, bar.value()) == (P3, True, bottom)
    finally:
        view.close()


def test_an_arrow_on_an_empty_graph_selects_nothing(store, monkeypatch):
    from PySide6.QtTest import QTest

    seen = []
    monkeypatch.setattr(sys, "excepthook", lambda t, v, tb: seen.append(v))
    store.pipeline_result = {**_result(), "items": [], "graph": {"nodes": [], "edges": []}}
    view = PipelineView(store)
    try:
        view.show()
        view.activateWindow()
        assert QTest.qWaitForWindowActive(view)
        view.open()
        _press(view, Qt.Key.Key_Down)
        assert (view.selected, seen) == (None, [])
    finally:
        view.close()


def test_titles_are_never_markup(store):
    hostile = "<b>bold</b> &amp; <a href='x'>link</a>"
    result = _result()
    result["items"][1] = {**result["items"][1], "title": hostile, "hold": hostile}
    store.pipeline_result = result
    view = PipelineView(store)
    view.select(P2)
    shown = [w for w in view.detail.findChildren(QLabel) if hostile in w.text()]
    assert [w.text() for w in shown] == [hostile, f"Held: {hostile}"]
    assert all(w.textFormat() == Qt.TextFormat.PlainText for w in shown)


# MARK: zoom and pan


CTRL, SHIFT = Qt.KeyboardModifier.ControlModifier, Qt.KeyboardModifier.ShiftModifier
LEFT = Qt.MouseButton.LeftButton
#: The graph of _result() unscaled: three columns and five rows.
BASE = (2 * 28 + 3 * 170 + 2 * 48, 2 * 12 + 5 * 88 + 4 * 16)


def _scaled(rect: QRectF, zoom: float) -> QRectF:
    return QRectF(rect.topLeft() * zoom, rect.size() * zoom)


def _wheel(widget, pos: QPointF, dy: int) -> None:
    from PySide6.QtGui import QWheelEvent
    from PySide6.QtWidgets import QApplication

    QApplication.sendEvent(widget, QWheelEvent(
        pos, widget.mapToGlobal(pos), QPoint(), QPoint(0, dy), Qt.MouseButton.NoButton,
        Qt.KeyboardModifier.NoModifier, Qt.ScrollPhase.NoScrollPhase, False))


def _drag(widget, start: QPoint, end: QPoint, mods=Qt.KeyboardModifier.NoModifier,
          release: bool = True) -> None:
    from PySide6.QtTest import QTest

    QTest.mousePress(widget, LEFT, mods, start)
    QTest.mouseMove(widget, end)
    if release:
        QTest.mouseRelease(widget, LEFT, mods, end)


@pytest.fixture
def small(store, app):
    """A window the graph overflows both ways."""
    view = PipelineView(store)
    view.resize(700, 400)
    view.show()
    for _ in range(3):
        app.processEvents()
    yield view
    view.close()


def _scroll(view) -> QPointF:
    return QPointF(view.graph_scroll.horizontalScrollBar().value(),
                   view.graph_scroll.verticalScrollBar().value())


def test_a_notch_zooms_by_a_tenth_within_30_to_200_percent():
    zoomed = pipelineview.zoomed
    assert zoomed(1.0, 1) == pytest.approx(1.1)
    assert zoomed(1.0, -2) == pytest.approx(1.1 ** -2)
    assert zoomed(1.0, 0.5) == pytest.approx(1.1 ** 0.5)
    assert (zoomed(1.9, 3), zoomed(0.35, -5)) == (2.0, 0.3)


def test_each_zoom_has_its_level_of_detail():
    assert [pipelineview.zoom_detail(z) for z in (2.0, 1.0, 0.8, 0.79, 0.5, 0.49, 0.3)] == [
        "full", "full", "full", "compact", "compact", "glance", "glance"]


def test_chips_keep_their_size_on_screen_up_to_what_their_level_of_detail_allows():
    assert [pipelineview.pill_scale(z) for z in (2.0, 0.8, 0.6, 0.5, 0.45, 0.3)] == [
        1.0, 1.0, pytest.approx(1 / 0.6), 1.8, pytest.approx(1 / 0.45), 2.4]


def test_a_line_too_wide_shrinks_by_steps_no_further_than_its_least():
    fit = pipelineview.fit_scale
    assert (fit(1.8, 50, 152, 1.0), fit(2.0, 76, 152, 1.0)) == (1.8, 2.0)
    assert fit(1.8, 100, 152, 1.0) == pytest.approx(1.8 * 0.85 ** 2)
    assert fit(1.8, 400, 152, 1.0) == 1.0
    assert fit(2.4, 65, 150, 0.5) == pytest.approx(2.4 * 0.85)
    assert fit(2.4, 400, 150, 0.5) == 0.5

def test_the_wheel_zooms_about_the_cursor(small):
    """What is under the cursor stays under it, in and out."""
    view, canvas = small, small.canvas
    view.graph_scroll.horizontalScrollBar().setValue(50)
    view.graph_scroll.verticalScrollBar().setValue(40)
    for at, notches, zoom in ((QPointF(300, 220), 3, 1.1 ** 3), (None, -5, 1.1 ** -2)):
        at = at or _scroll(view) + QPointF(120, 90)
        port, graph = at - _scroll(view), at / canvas.zoom
        _wheel(canvas, at, notches * 120)
        assert canvas.zoom == pytest.approx(zoom)
        now = graph * canvas.zoom - _scroll(view)
        assert (abs(now.x() - port.x()) <= 1, abs(now.y() - port.y()) <= 1) == (True, True), (
            now, port)
        assert (canvas.minimumWidth(), canvas.minimumHeight()) == (
            math.ceil(BASE[0] * zoom), math.ceil(BASE[1] * zoom))
    assert view.zoom_chip.text() == "83%"
    _wheel(canvas, QPointF(10, 10), 30 * 120)
    assert (canvas.zoom, view.zoom_chip.text()) == (2.0, "200%")


def test_a_pinch_zooms_about_the_fingers(small):
    from PySide6.QtGui import QNativeGestureEvent, QPointingDevice
    from PySide6.QtWidgets import QApplication

    canvas = small.canvas
    at = QPointF(200, 150)
    QApplication.sendEvent(canvas, QNativeGestureEvent(
        Qt.NativeGestureType.ZoomNativeGesture, QPointingDevice.primaryPointingDevice(), 2, at,
        at, canvas.mapToGlobal(at), 0.25, QPointF(), 0))
    assert canvas.zoom == pytest.approx(1.25)
    assert _scroll(small) == QPointF(50, 38)


def test_a_drag_pans_the_graph_and_a_press_that_barely_moves_is_a_click(small):
    view, canvas = small, small.canvas
    start = canvas.cards[I5].center().toPoint()
    _drag(canvas, start, start - QPoint(40, 30))
    assert (_scroll(view), view.selection) == (QPointF(40, 30), frozenset())
    # From empty space too.
    _drag(canvas, QPoint(210, 300), QPoint(200, 290))
    assert (_scroll(view), view.selection) == (QPointF(50, 40), frozenset())
    _drag(canvas, start + QPoint(40, 30), start + QPoint(42, 32))
    assert (_scroll(view), view.selection) == (QPointF(50, 40), {I5})
    # With Ctrl held it is neither.
    _drag(canvas, start + QPoint(40, 30), start + QPoint(20, 30), CTRL)
    assert (_scroll(view), view.selection) == (QPointF(50, 40), {I5})


def test_the_zoom_chip_shows_the_zoom_and_puts_back_100_percent_from_the_top_left(small):
    view, canvas = small, small.canvas
    chip = view.zoom_chip
    row = _row_of(view.layout(), chip)
    lanes = [row.itemAt(i).widget() for i in range(row.count())]
    assert [w for w in lanes if w is not None][-1] is chip
    assert lanes.index(chip) > max(i for i, w in enumerate(lanes)
                                   if isinstance(w, pipelineview._EdgeKey))
    assert (chip.text(), _tip(chip)) == ("100%", "Scroll to zoom, drag to pan. Click for 100%")
    _wheel(canvas, QPointF(200, 200), -120)
    assert chip.text() == "91%"
    _wheel(canvas, QPointF(200, 200), -5 * 120)
    assert chip.text() == "56%"
    _wheel(canvas, QPointF(200, 200), 12 * 120)
    assert chip.text() == "177%" and _scroll(view) != QPointF(0, 0)
    chip.click()
    assert (canvas.zoom, chip.text(), _scroll(view)) == (1.0, "100%", QPointF(0, 0))
    assert (canvas.minimumWidth(), canvas.minimumHeight()) == BASE


def test_a_zoomed_graph_is_painted_and_clicked_at_its_zoom(store):
    view = PipelineView(store)
    canvas = view.canvas
    view._set_zoom(2.0)
    canvas.resize(canvas.minimumSize())
    image = canvas.grab().toImage()
    stripe = _scaled(canvas.cards[I6], 2.0)
    assert image.pixelColor(int(stripe.left()) + 2, int(stripe.center().y())).name(
        QColor.NameFormat.HexArgb) == "#ff9aa0a6"
    # Its unscaled centre, beside every card at 200%.
    _select(view, I5)
    from PySide6.QtTest import QTest

    QTest.mouseClick(canvas, LEFT, pos=canvas.cards[P9].center().toPoint())
    assert view.selection == frozenset()
    _select(view, P9)
    assert view.selection == {P9}


def _render(canvas, region=None) -> QImage:
    """The canvas as a paint draws it: whole, or only ``region`` as an exposure of it does."""
    from PySide6.QtGui import QRegion

    image = QImage(canvas.size(), QImage.Format.Format_ARGB32_Premultiplied)
    image.fill(0)
    if region is None:
        canvas.render(image)
    else:
        canvas.render(image, region.topLeft(), QRegion(region))
    return image


def test_a_paint_lays_out_only_the_cards_and_connectors_it_exposes(store, monkeypatch):
    """A step of zoom or pan on a tall graph costs what the window shows, not the graph."""
    import PySide6.QtGui as QtGui
    from PySide6.QtCore import QRect

    cards, stroked = [], []
    paint = pipelineview.GraphCanvas._paint_card

    def card_spy(self, p, rect, face, selected):
        cards.append(face.label)
        paint(self, p, rect, face, selected)

    class Recording(QtGui.QPainter):
        def strokePath(self, path, pen):  # noqa: N802
            stroked.append(path)
            return super().strokePath(path, pen)

    monkeypatch.setattr(pipelineview.GraphCanvas, "_paint_card", card_spy)
    monkeypatch.setattr(pipelineview, "QPainter", Recording)
    view = PipelineView(store)
    canvas = view.canvas
    view._set_zoom(2.0)
    canvas.resize(canvas.minimumSize())
    ends = {id(c.path): (c.source, c.target) for c in canvas.connectors}

    def painted(region: QRect) -> tuple[list[str], set]:
        del cards[:], stroked[:]
        _render(canvas, region)
        return cards[:], {ends[id(path)] for path in stroked}

    # Inside #5, and in the gap between #4 and the column it splits into.
    assert painted(_scaled(canvas.cards[I5], 2.0).toRect().adjusted(20, 20, -20, -20)) == (
        ["#5"], set())
    assert painted(QRect(410, 260, 54, 120)) == ([], {(I4, I5), (I4, I6)})
    assert len(painted(canvas.rect())[0]) == 9


@pytest.mark.parametrize("zoom", [2.0, 1.0, 0.6, 0.35])
def test_a_paint_of_part_of_the_graph_draws_it_as_a_whole_paint_does(store, zoom):
    """Up to the antialiased edge of each outline and connector beside what it exposes.
    Solid connectors: Qt lays a dotted one's dots out differently under a clip."""
    from PySide6.QtCore import QRect

    result = _result()
    for edge in result["graph"]["edges"]:
        edge["kind"] = "fixes"
    store.pipeline_result = result
    view = PipelineView(store)
    view._set_selection(frozenset({P2, I5}), I5)
    view._set_zoom(zoom)
    # Out of its scroll area, which would resize it as it renders.
    canvas = view.graph_scroll.takeWidget()
    canvas.resize(canvas.minimumSize())
    whole = _render(canvas)
    strips = []
    for rect in canvas.cards.values():
        r = _scaled(rect, zoom).toAlignedRect()
        strips += [QRect(r.left(), r.top() - 3, r.width(), 3),
                   QRect(r.left(), r.bottom() + 1, r.width(), 3),
                   QRect(r.left() - 3, r.top(), 3, r.height()),
                   QRect(r.right() + 1, r.top(), 3, r.height())]
    strips += [QRect(round((28 + 170 + 24 + column * 218) * zoom) - 1, 0, 3, canvas.height())
               for column in (0, 1)]
    for strip in strips:
        assert _render(canvas, strip).copy(strip) == whole.copy(strip), strip

def _ink(view, zoom: float, monkeypatch, *items: str) -> list[tuple[str, float, QRectF | None]]:
    """What the canvas draws at ``zoom``, of ``items`` alone if any: each text with the scale
    it is drawn at on screen and its box there, if it has one. A hold mark is "hold"."""
    import PySide6.QtGui as QtGui

    drawn: list[tuple[str, float, QRectF | None]] = []

    class Recording(QtGui.QPainter):
        def drawText(self, *args):  # noqa: N802
            box = next((self.transform().mapRect(a) for a in args if isinstance(a, QRectF)),
                       None)
            drawn.extend((a, round(self.transform().m11(), 3), box)
                         for a in args if isinstance(a, str))
            return super().drawText(*args)

    hold = pipelineview._paint_hold

    def hold_spy(p, box, color):
        drawn.append(("hold", round(p.transform().m11(), 3), p.transform().mapRect(box)))
        hold(p, box, color)

    monkeypatch.setattr(pipelineview, "QPainter", Recording)
    monkeypatch.setattr(pipelineview, "_paint_hold", hold_spy)
    view._set_zoom(zoom)
    canvas = view.canvas
    if items:
        canvas.cards = {i: canvas.cards[i] for i in items}
        canvas.connectors = []
    canvas.grab()
    return drawn


def test_full_draws_a_card_as_at_100_percent(store, monkeypatch):
    _fixing(monkeypatch, 5)
    drawn = _ink(PipelineView(store), 0.8, monkeypatch, I5)
    assert {t for t, _, _ in drawn} == {"⊙", "#5", "Item 5", "R LOW", "C LOW", "CANDIDATE",
                                        "AGENT"}
    assert {s for _, s, _ in drawn} == {0.8}


def test_compact_draws_the_head_then_the_stage_then_the_rating_and_no_title(store, monkeypatch):
    """Each line at its size on screen at 100%."""
    _fixing(monkeypatch, 5)
    view = PipelineView(store)
    drawn = _ink(view, 0.6, monkeypatch, I5)
    assert sorted(t for t, _, _ in drawn) == sorted(["⊙", "#5", "AGENT", "CANDIDATE", "R LOW",
                                                     "C LOW"])
    assert {s for _, s, _ in drawn} == {1.0}
    box = {t: b for t, _, b in drawn if b is not None}
    card = _scaled(view.canvas.cards[I5], 0.6)
    assert card.top() < box["#5"].top() < box["#5"].bottom() <= box["CANDIDATE"].top()
    assert box["CANDIDATE"].bottom() <= box["R LOW"].top() < box["R LOW"].bottom() < card.bottom()
    assert (box["C LOW"].top(), box["R LOW"].right() < box["C LOW"].left()) == (
        box["R LOW"].top(), True)
    assert box["CANDIDATE"].left() == box["R LOW"].left()


def test_compact_puts_the_hold_mark_on_the_head_line_and_shrinks_the_line_to_fit_it(
        store, monkeypatch):
    """The label stays whole."""
    store.queued_tasks = [autofix.QueuedTask(
        autofix.queue_key(autofix.QUEUE_REVIEW_ACTION, "o/r#2"),
        autofix.AgentJob(kind="review", audit_action="review", label="Review · #2",
                         prompt=""), 1)]
    drawn = _ink(PipelineView(store), 0.55, monkeypatch, P2)
    scale = {t: s for t, s, _ in drawn}
    box = {t: b for t, _, b in drawn if b is not None}
    assert box["#2"].top() < box["hold"].center().y() < box["#2"].bottom()
    assert box["#2"].left() < box["hold"].left() < box["QUEUED"].left()
    assert scale["#2"] == scale["hold"] == scale["QUEUED"] < scale["FAST-TRACK"] == (
        pytest.approx(0.55 * 1.8, abs=1e-3))


def test_in_a_wide_font_each_compact_line_shrinks_only_as_far_as_it_takes_to_fit(store,
                                                                                  monkeypatch):
    font = QFont()
    font.setLetterSpacing(QFont.SpacingType.AbsoluteSpacing, 4)
    view = PipelineView(store)
    view.canvas.setFont(font)
    zoom = 0.55
    drawn = _ink(view, zoom, monkeypatch, I4)
    scale = {t: s for t, s, _ in drawn}
    box = {t: b for t, _, b in drawn if b is not None}
    card = _scaled(view.canvas.cards[I4], zoom)
    left, right = card.left() + 10 * zoom, card.right() - 8 * zoom
    for first, last in (("FRACTURED", "FRACTURED"), ("R MED", "C HIGH")):
        end = box[last].right()
        assert (scale[first] < zoom * 1.8, end <= right + 0.01) == (True, True), first
        # A step larger would not.
        assert left + (end - left) / 0.85 > right, first


def test_a_compact_line_shrinks_no_further_than_100_percent(store, monkeypatch):
    wide = "waiting-for-a-person-to-decide"
    result = _result()
    result["items"][5] = {**result["items"][5], "stage": wide}
    store.pipeline_result = result
    drawn = _ink(PipelineView(store), 0.55, monkeypatch, I6)
    scale = {t: s for t, s, _ in drawn}
    assert (scale[wide.upper()], scale["R ?"]) == (pytest.approx(0.55, abs=1e-3),
                                                   pytest.approx(0.55 * 1.8, abs=1e-3))

def test_at_a_zoom_every_cards_chips_are_one_size(store, monkeypatch):
    _fixing(monkeypatch, 5)
    drawn = _ink(PipelineView(store), 0.7, monkeypatch)
    assert {t for t, _, _ in drawn} >= {"FAST-TRACK", "FRACTURED", "R MED", "C HIGH", "AGENT",
                                        "hold"}
    assert {s for _, s, _ in drawn} == {1.0}


def test_glance_draws_the_stage_alone_centred_shrinking_one_too_wide_for_the_card(store,
                                                                                   monkeypatch):
    wide = "waiting-for-a-person-to-decide"
    result = _result()
    result["items"][6] = {**result["items"][6], "stage": wide}
    store.pipeline_result = result
    view = PipelineView(store)
    drawn = _ink(view, 0.35, monkeypatch, I6, I7)
    by = {t: (s, b) for t, s, b in drawn}
    assert set(by) == {"UNRATED", wide.upper()}
    scale, box = by["UNRATED"]
    card = _scaled(view.canvas.cards[I6], 0.35)
    assert scale == pytest.approx(0.35 * 2.4, abs=1e-3)
    assert (box.center() - card.center()).manhattanLength() < 0.5
    # By steps, as far as it takes to fit.
    scale, box = by[wide.upper()]
    steps = math.log(scale / 0.35 / 2.4, 0.85)
    room = (170 - 20) * 0.35
    assert (steps > 0, steps == pytest.approx(round(steps), abs=1e-2)) == (True, True)
    assert box.width() <= room < box.width() / 0.85


def test_a_long_label_shrinks_its_head_line_alone_and_keeps_its_number(store, monkeypatch):
    long = "software-mansion/react-native-reanimated#6789"
    result = _result()
    result["items"][4] = {**result["items"][4], "label": long}
    store.pipeline_result = result
    drawn = _ink(PipelineView(store), 0.55, monkeypatch, I5)
    scale = {t: s for t, s, _ in drawn}
    [label] = [t for t in scale if "…" in t]
    assert label.endswith("#6789")
    assert 0.55 <= scale[label] == scale["⊙"] < scale["CANDIDATE"] == scale["R LOW"] == (
        pytest.approx(0.55 * 1.8, abs=1e-3))

# MARK: several cards


def test_list_order_reads_rows_then_columns_and_a_band_hits_what_it_touches(store):
    cards = PipelineView(store).canvas.cards
    assert pipelineview.list_order(cards) == [I1, P2, P3, I4, I5, I6, I7, I8, P9]
    assert pipelineview.hits(cards, QRectF(240, 50, 30, 120)) == [P2, I5]
    # The gutter between them.
    assert pipelineview.hits(cards, QRectF(200, 101, 40, 14)) == []


def test_a_click_selects_one_a_toggle_flips_one_and_a_range_adds_the_run_from_the_anchor():
    order = [I1, P2, P3, I4, I5, I6]
    pick = pipelineview.click_select
    assert pick(frozenset({P2}), P2, I4, "plain", order) == ({I4}, I4)
    assert pick(frozenset({P2}), P2, I4, "toggle", order) == ({P2, I4}, I4)
    assert pick(frozenset({P2, I4}), I1, I4, "toggle", order) == ({P2}, I4)
    assert pick(frozenset({I6}), P2, I4, "range", order) == ({I6, P2, P3, I4}, P2)
    assert pick(frozenset(), I5, P2, "range", order) == ({P2, P3, I4, I5}, I5)
    # With no anchor among the cards, the card alone joins and anchors.
    assert pick(frozenset({I6}), None, I4, "range", order) == ({I6, I4}, I4)
    assert pick(frozenset({I6}), P9, I4, "range", order) == ({I6, I4}, I4)


def test_ctrl_click_toggles_a_card_and_shift_click_adds_the_run_from_the_last_clicked(store):
    from PySide6.QtTest import QTest

    view = PipelineView(store)
    _select(view, P2)
    _select(view, I5, CTRL)
    assert (view.selection, view.anchor, view.canvas.selection) == ({P2, I5}, I5, {P2, I5})
    _select(view, P2, CTRL)
    assert (view.selection, view.anchor) == ({I5}, P2)
    _select(view, I4, SHIFT)
    assert (view.selection, view.anchor) == ({I5, P2, P3, I4}, P2)
    # Beside every card, only a plain click clears them.
    for mods in (CTRL, SHIFT):
        QTest.mouseClick(view.canvas, LEFT, mods, QPoint(5, 5))
        assert (view.selection, view.anchor) == ({I5, P2, P3, I4}, P2)
    QTest.mouseClick(view.canvas, LEFT, Qt.KeyboardModifier.NoModifier, QPoint(5, 5))
    assert (view.selection, view.anchor) == (frozenset(), None)


def test_a_shift_drag_draws_a_band_whose_cards_join_the_selection(store, app):
    view = PipelineView(store)
    view.resize(1100, 700)
    view.show()
    canvas = view.canvas
    try:
        app.processEvents()
        _select(view, I7)
        ground = canvas.grab().toImage()
        end = canvas.cards[I5].center().toPoint()
        _drag(canvas, QPoint(5, 5), end, SHIFT, release=False)
        assert (canvas.marked, view.selection) == ({I7, I1, P2, I4, I5}, {I7})
        image = canvas.grab().toImage()

        def edge(item_id: str, of) -> str:
            rect = canvas.cards[item_id]
            return of.pixelColor(int(rect.center().x()), int(rect.top())).name()

        def near(a: str, b: str) -> bool:
            return all(abs(x - y) <= 3 for x, y in zip(QColor(a).getRgb(), QColor(b).getRgb()))

        # Each card it touches is drawn selected; the band is drawn in the gap.
        assert near(edge(I1, image), edge(I7, image)) and not near(edge(I1, ground),
                                                                    edge(I7, image))
        assert edge(P3, image) == edge(P3, ground)
        assert image.pixelColor(205, 108) != ground.pixelColor(205, 108)
        from PySide6.QtTest import QTest

        QTest.mouseRelease(canvas, LEFT, SHIFT, end)
        assert (view.selection, view.anchor, canvas.band) == ({I7, I1, P2, I4, I5}, I7, None)
    finally:
        view.close()


def test_an_arrow_steps_from_the_card_clicked_last_and_selects_only_the_one_it_reaches(store):
    from PySide6.QtTest import QTest

    view = PipelineView(store)
    try:
        view.show()
        view.activateWindow()
        assert QTest.qWaitForWindowActive(view)
        _select(view, P2)
        _select(view, I6, CTRL)
        _press(view, Qt.Key.Key_Up)
        assert (view.selection, view.anchor) == ({I5}, I5)
    finally:
        view.close()


def test_selected_cards_whose_items_are_gone_are_dropped_and_the_anchor_with_them(store):
    view = PipelineView(store)
    _select(view, P2)
    _select(view, I5, CTRL)
    store.pipeline_result = {**_result(), "items": [i for i in _result()["items"]
                                                    if i["id"] != I5]}
    store.pipeline_changed.emit()
    assert (view.selection, view.anchor) == ({P2}, None)


def test_several_selected_are_listed_in_the_detail_and_a_row_picks_one(store):
    from PySide6.QtTest import QTest

    view = PipelineView(store)
    for item, mods in ((I7, Qt.KeyboardModifier.NoModifier), (P2, CTRL), (I5, CTRL)):
        _select(view, item, mods)
    rows = view.detail.findChildren(pipelineview._Pick)
    assert [r.item_id for r in rows] == [P2, I5, I7]
    assert "3 SELECTED" in _labels(view.detail) and view.event_rows == []
    [head] = rows[0].findChildren(pipelineview._Head)
    [title] = [w for w in rows[0].findChildren(QLabel) if getattr(w, "_full", "") == "Item 2"]
    assert (head.text(), "FAST-TRACK" in _labels(rows[0]), title.isVisibleTo(rows[0])) == (
        "#2", True, True)
    QTest.mouseClick(rows[1], LEFT)
    assert (view.selection, view.anchor) == ({I5}, I5)
    assert "TRAVERSAL" in _labels(view.detail)


def test_a_selected_card_the_lane_hides_is_listed_after_those_it_shows(store):
    view = PipelineView(store)
    _select(view, P2)
    _select(view, I6, CTRL)
    view.lane_chips["unrated"].click()
    assert view.selection == {P2, I6}
    assert [r.item_id for r in view.detail.findChildren(pipelineview._Pick)] == [I6, P2]

# MARK: actions


ORDER = ["open", "rate", "fracture", "fix", "takeover", "revoke"]
#: Why each action that does not apply to a card is off.
NOT_FOR = {
    "rate": "Only for your open PR, or an open issue whose code a sync can read",
    "fracture": ("Only for an open issue Diplomat may write to, not split or being fixed, "
                 "whose code a sync can read"),
    "fix": "Only for a candidate issue Diplomat may write to",
    "takeover": "Only for an open item Diplomat may write to, unrated or left to a person",
    "revoke": "Only for an item taken over, or whose takeover is asked",
}


def _offered(view) -> list[str]:
    """The actions that apply to the selected card. All six are there in their order, and
    each that does not apply is off, saying why."""
    assert list(view.buttons) == ORDER
    offered = []
    for key, btn in view.buttons.items():
        assert not btn.isHidden(), key
        if _tip(btn) in (NOT_FOR.get(key), "It is taken over"):
            assert not btn.isEnabled(), key
        else:
            offered.append(key)
    return offered


def _recorder(store, monkeypatch) -> list:
    calls = []
    monkeypatch.setattr(store, "pipeline_force_now",
                        lambda kind, item_ids: calls.append((kind, *item_ids)))
    monkeypatch.setattr(store, "pipeline_start_fix",
                        lambda item: calls.append(("fix", item["id"])))
    return calls


def test_with_no_card_selected_every_action_is_there_and_off(store):
    view = PipelineView(store)
    pick = (False, "Select a card to act on it")
    assert [(k, b.text(), b.isEnabled(), _tip(b)) for k, b in view.buttons.items()] == [
        (k, text, *pick) for k, text in zip(ORDER, ("Open", "Rate now", "Fracture", "Start fix",
                                                   "Authorize takeover", "Revoke takeover"))]
    assert view.acting_label._full == ""
    assert "Select a card for its rating, who may act on it and its traversal." in _labels(
        view.detail)
    assert ("Ctrl-click adds or drops a card, Shift-click a run of them, Shift-drag an area."
            in _labels(view.detail))
    view.select(P2)
    assert (view.acting_label._full, _tip(view.acting_label)) == ("#2", "#2")
    assert view.buttons["open"].isEnabled()
    view.select("")
    assert [(b.isEnabled(), _tip(b)) for b in view.buttons.values()] == [pick] * 6
    assert view.acting_label._full == ""


def test_each_action_asks_the_store_about_the_selected_item(store, monkeypatch):
    calls = _recorder(store, monkeypatch)
    opened = []
    monkeypatch.setattr(pipelineview.QDesktopServices, "openUrl",
                        lambda url: opened.append(url.toString()))
    view = PipelineView(store)
    view.select(I5)
    assert _offered(view) == ["open", "rate", "fracture", "fix"]
    assert all(view.buttons[k].isEnabled() for k in ("open", "rate", "fracture", "fix"))
    for key in ("rate", "fracture", "fix"):
        view.buttons[key].click()
    view.buttons["open"].click()
    assert calls == [("rate", I5), ("fracture", I5), ("fix", I5)]
    assert opened == [I5]


@pytest.mark.parametrize("item, shown", [
    # A fixing issue: a PR is on it, so it is neither split nor fixed again.
    (I1, ["open", "rate"]),
    (P2, ["open", "rate"]),
    # Not mine: a sync rates only my own PRs.
    (P3, ["open"]),
    (I4, ["open", "rate"]),
    # Unrated, writable, no child: it may be split, and taken over.
    (I6, ["open", "rate", "fracture", "takeover"]),
    # Someone else's: never split.
    (I7, ["open", "rate"]),
    # Done: nothing left to ask.
    (I8, ["open"]),
    (P9, ["open"]),
])
def test_actions_are_offered_where_they_can_act(store, item, shown):
    view = PipelineView(store)
    view.select(item)
    assert _offered(view) == shown


def test_my_pr_is_mine_whatever_the_case_of_my_login():
    mine = _item(2, kind="pr", stage="fast-track", lane="fast", author="Me")
    assert pipelineview.can_rate(mine, "me", rooted=False)
    assert not pipelineview.can_rate({**mine, "author": "carol"}, "me", rooted=False)


def test_a_linear_issue_is_rated_and_split_only_in_a_team_with_a_root(store, monkeypatch):
    from diplomat_runtime import review
    from diplomat_runtime.prref import LocalRepo

    linear = "https://linear.app/acme/issue/ENG-6"
    result = _result()
    result["items"].append({**result["items"][5], "id": linear, "source": "linear",
                            "label": "ENG-6", "repo": "ENG"})
    store.pipeline_result = result
    monkeypatch.setattr(review, "repo_roots", lambda: [LocalRepo("o", "r", "/src/r")])
    view = PipelineView(store)
    view.select(linear)
    # A takeover with no root is the sync's to refuse (``takeoverRefused``).
    assert _offered(view) == ["open", "takeover"]
    store.pipeline_linear_teams_raw = "ENG=o/elsewhere"
    store.pipeline_changed.emit()
    assert _offered(view) == ["open", "takeover"]
    store.pipeline_linear_teams_raw = "eng=O/R"
    store.pipeline_changed.emit()
    assert _offered(view) == ["open", "rate", "fracture", "takeover"]


def test_an_issue_with_children_is_not_split_again(store):
    result = _result()
    result["items"][3] = {**result["items"][3], "stage": "human", "lane": "human"}
    store.pipeline_result = result
    view = PipelineView(store)
    view.select(I4)
    assert _offered(view) == ["open", "rate", "takeover"]


def test_an_ask_waiting_for_its_sync_shows_asked(store, monkeypatch):
    monkeypatch.setattr(store, "run_pipeline_sync_async", lambda: None)
    view = PipelineView(store)
    view.select(I6)
    view.buttons["rate"].click()
    assert (view.buttons["rate"].text(), view.buttons["rate"].isEnabled()) == ("Rate asked", False)
    assert (view.buttons["fracture"].text(), view.buttons["fracture"].isEnabled()) == (
        "Fracture", True)
    view.buttons["fracture"].click()
    assert (view.buttons["fracture"].text(), view.buttons["fracture"].isEnabled()) == (
        "Fracture asked", False)


def test_start_fix_is_off_once_a_fracture_is_asked(store, monkeypatch):
    """A busy item's split, asked, says what it does."""
    monkeypatch.setattr(store, "run_pipeline_sync_async", lambda: None)
    view = PipelineView(store)
    view.select(I5)
    view.buttons["fracture"].click()
    assert (view.buttons["fix"].isEnabled(), _tip(view.buttons["fix"])) == (
        False, "A split is asked for it")
    _fixing(monkeypatch, 5)
    store.tasks_changed.emit()
    assert _tip(view.buttons["fracture"]) == (
        "Split it into low-complexity child issues in a sync started now")


def test_start_fix_is_off_once_a_revoke_is_asked(store, monkeypatch):
    monkeypatch.setattr(store, "run_pipeline_sync_async", lambda: None)
    store.pipeline_result = _taken_over(4)
    view = PipelineView(store)
    view.select(I5)
    assert view.buttons["fix"].isEnabled()
    view.buttons["revoke"].click()
    assert (view.buttons["fix"].isEnabled(), _tip(view.buttons["fix"])) == (
        False, "A revoke is asked for it")


def test_rate_now_and_fracture_are_off_where_the_last_sync_would_refuse_them(store):
    """Each with the reason it gave."""
    split = "it is tracked on GitHub as o/r#24"
    part = "split from an issue whose author could not be read"
    stop = "it carries the label wip"
    result = _result()
    result["items"][1] = {**result["items"][1], "rateRefused": stop}
    result["items"][4] = {**result["items"][4], "stage": "human", "lane": "human",
                          "hold": split, "fractureRefused": split}
    result["items"][5] = {**result["items"][5], "hold": part, "rateRefused": part,
                          "fractureRefused": part}
    store.pipeline_result = result
    view = PipelineView(store)

    def shown(*keys: str) -> list[tuple[bool, str]]:
        return [(view.buttons[k].isEnabled(), _tip(view.buttons[k])) for k in keys]

    view.select(I5)
    assert shown("rate", "fracture") == [
        (True, "Queue its rating from a sync started now, past the ones a sync asks for itself"), (False, split)]
    view.select(I6)
    assert shown("rate", "fracture") == [(False, part), (False, part)]
    view.select(P2)
    assert shown("rate") == [(False, stop)]


def test_no_hold_ban_or_root_read_in_part_turns_rate_now_or_fracture_off_by_itself(store):
    """The last sync says which of them it refuses on."""
    result = _result()
    result["items"][4] = {**result["items"][4], "stage": "human", "lane": "human",
                          "hold": "carries the label wip", "author": "mallory"}
    result["items"][5] = {**result["items"][5], "hold": "triaged as enhancement"}
    store.pipeline_result = {**result, "unread": ["O/R"]}
    store.banned_authors = [bans.BannedAuthor("mallory", "prompt injection")]
    view = PipelineView(store)
    for item in (I5, I6):
        view.select(item)
        assert [view.buttons[k].isEnabled() for k in ("rate", "fracture")] == [True, True]


def test_start_fix_is_off_for_a_banned_authors_text(store):
    """Its fix would be refused at dispatch."""
    result = _result()
    result["items"][4] = {**result["items"][4], "author": "mallory"}
    store.pipeline_result = result
    store.banned_authors = [bans.BannedAuthor("mallory", "prompt injection")]
    view = PipelineView(store)
    view.select(I5)
    fix = view.buttons["fix"]
    assert (fix.isEnabled(), _tip(fix)) == (False, "@mallory is on the prompt-injection ban list")


def test_rate_now_fracture_and_start_fix_are_off_while_the_ban_list_cannot_be_read(store):
    """A sync then holds every item, whatever the last one refused it for."""
    result = _result()
    result["items"][4] = {**result["items"][4], "rateRefused": "it carries the label wip",
                          "fractureRefused": "it carries the label wip"}
    store.pipeline_result = result
    bans.banned_path().parent.mkdir(parents=True, exist_ok=True)
    bans.banned_path().write_text("{", encoding="utf-8")
    store.refresh_activity()
    view = PipelineView(store)
    view.select(I5)
    held = (False, "The prompt-injection ban list could not be read")
    assert [(view.buttons[k].isEnabled(), _tip(view.buttons[k]))
            for k in ("rate", "fracture", "fix")] == [held] * 3


def test_tracker_text_in_an_actions_tooltip_is_never_read_as_markup(store):
    """Labels and names are anyone's text."""
    triaged = "triaged as enhancement: <b>urgent</b>"
    banned = "@<i>m</i> is on the prompt-injection ban list"
    result = _result()
    result["items"][4] = {**result["items"][4], "hold": triaged, "fractureRefused": triaged,
                          "author": "<i>m</i>"}
    result["items"][5] = {**result["items"][5], "rateRefused": banned, "takeoverRefused": banned}
    store.pipeline_result = result
    store.banned_authors = [bans.BannedAuthor("<i>m</i>", "prompt injection")]
    view = PipelineView(store)
    view.select(I5)
    assert [_tip(view.buttons[k]) for k in ("fracture", "fix")] == [triaged, banned]
    view.select(I6)
    assert [_tip(view.buttons[k]) for k in ("rate", "takeover")] == [banned, banned]


def test_a_sync_that_read_no_item_says_what_it_did_not_read(store, monkeypatch):
    github = [LocalRepo("o", "r", "/src/r")]
    monkeypatch.setattr(review, "repo_roots", lambda: github)
    empty = {**_result(), "items": [], "graph": {"nodes": [], "edges": []}, "read": []}
    store.pipeline_result = {**empty, "unread": ["o/r"]}
    view = PipelineView(store)
    assert view.canvas.placeholder == ("The last sync did not read all of o/r, and found no "
                                       "open issue or PR in what it did.")
    store.pipeline_result = empty
    store.pipeline_changed.emit()
    assert view.canvas.placeholder == "The last sync found no open issue or PR in o/r."
    monkeypatch.setattr(review, "repo_roots", lambda: [LocalRepo("g", "r", "/src/g",
                                                                 host="gitlab.com")])
    store.pipeline_changed.emit()
    assert view.canvas.placeholder == "The last sync found no open issue or PR in g/r."


def test_the_empty_graphs_text_wraps_inside_the_canvas(store, app, monkeypatch):
    root = LocalRepo("software-mansion-labs", "react-native-shared-element-transitions-for-the-"
                     "new-architecture-and-fabric-renderer", "/src/r")
    monkeypatch.setattr(review, "repo_roots", lambda: [root])
    store.pipeline_result = {**_result(), "items": [], "graph": {"nodes": [], "edges": []},
                             "read": [], "unread": [root.slug]}
    view = PipelineView(store)
    view.resize(700, 700)
    view.show()
    try:
        for _ in range(3):
            app.processEvents()
        canvas = view.canvas
        ground = canvas.palette().color(QPalette.ColorRole.Window).rgb()
        image = canvas.grab().toImage()
        inked = [y for y in range(image.height())
                 if any(image.pixel(x, y) != ground for x in range(image.width()))]
        font = QFont(canvas.font())
        font.setPixelSize(11)
        assert inked[-1] - inked[0] > 2 * QFontMetrics(font).lineSpacing()
    finally:
        view.close()


def test_a_change_to_the_ban_list_redraws_the_actions(store, monkeypatch):
    result = _result()
    result["items"][4] = {**result["items"][4], "author": "mallory"}
    store.pipeline_result = result
    view = PipelineView(store)
    view.select(I5)
    listed = []
    monkeypatch.setattr(bans, "read", lambda: list(listed))

    def on() -> list[bool]:
        return [view.buttons[k].isEnabled() for k in ("rate", "fracture", "fix")]

    assert on() == [True, True, True]
    listed.append(bans.BannedAuthor("mallory", "prompt injection"))
    store.refresh_activity()
    assert on() == [True, True, False]
    listed.clear()
    store.refresh_activity()
    assert on() == [True, True, True]


def test_rate_now_is_on_the_prs_of_ghs_account_not_the_settings_username(store):
    """A sync judges the operator's own by the account gh acts as."""
    result = _result()
    result["items"][2] = {**result["items"][2], "author": "alice"}
    store.pipeline_result = result
    store.username_override = "alice"
    view = PipelineView(store)
    view.select(P2)
    assert "rate" in _offered(view)
    view.select(P3)
    assert "rate" not in _offered(view)


def test_a_gitlab_item_is_named_and_rated_as_glabs_user_sees_it(store, monkeypatch):
    """Rate now on a merge request of glab's user there, whoever gh acts as."""
    from diplomat_runtime import localrepos

    lab = LocalRepo("g", "third", "/src/third", host="gitlab.com")
    monkeypatch.setattr(review, "repo_roots", lambda: [lab])
    url = "https://gitlab.com/g/third/-/merge_requests/"
    issue = "https://gitlab.com/g/third/-/work_items/13"
    result = _result()
    gl = {"source": "gitlab", "repo": "gitlab.com/g/third"}
    result["items"] += [{**result["items"][2], **gl, "id": f"{url}11", "label": "!11",
                         "author": "gl-me"},
                        {**result["items"][2], **gl, "id": f"{url}12", "label": "!12",
                         "author": "me"},
                        {**result["items"][5], **gl, "id": issue, "label": "#13"}]
    store.pipeline_result = result
    view = PipelineView(store)
    view.select(f"{url}11")
    assert "GitLab MR" in _labels(view.detail)
    assert "rate" not in _offered(view)
    store._gitlab_me[lab.host] = ("GL-me", localrepos.glab_host_entry(lab.host))
    view.select(f"{url}11")
    assert "rate" in _offered(view)
    view.select(f"{url}12")
    assert "rate" not in _offered(view)
    view.select(issue)
    assert "GitLab issue" in _labels(view.detail)


def test_start_fix_and_fracture_are_off_while_anything_is_on_it(store, monkeypatch):
    view = PipelineView(store)
    view.select(I5)
    fix = view.buttons["fix"]
    assert (fix.text(), fix.isEnabled(), _tip(fix)) == (
        "Start fix", True, "Queue its fix now, past its retry backoff")
    assert view.buttons["fracture"].isEnabled()

    def on() -> list[bool]:
        return [view.buttons[k].isEnabled() for k in ("fix", "fracture")]

    def tips() -> list[str]:
        return [_tip(view.buttons[k]) for k in ("fix", "fracture")]

    store.queued_tasks = [autofix.QueuedTask(
        autofix.queue_key(autofix.QUEUE_ISSUES_ACTION, "o/r#5"),
        autofix.AgentJob(kind="issues", audit_action="issues", label="Issues · #5",
                         prompt=""), 1)]
    store.tasks_changed.emit()
    assert (on(), tips()) == ([False, False], ["Its work is queued"] * 2)
    store.queued_tasks = []
    _fixing(monkeypatch, 5)
    store.tasks_changed.emit()
    assert (on(), tips()) == ([False, False], ["An agent is on it"] * 2)
    # A ban, or a refusal of the split, is said first.
    store.banned_authors = [bans.BannedAuthor("me", "prompt injection")]
    store.pipeline_result["items"][4] = {**store.pipeline_result["items"][4], "author": "me",
                                         "fractureRefused": "it carries the label wip"}
    store.pipeline_changed.emit()
    assert tips() == ["@me is on the prompt-injection ban list", "it carries the label wip"]


def test_start_fix_is_for_a_writable_candidate_whose_fix_is_known(store):
    linear = "https://linear.app/acme/issue/ENG-5/a-thing"
    result = _result()
    result["items"][4] = {**result["items"][4], "writable": False}
    result["items"].append({**result["items"][4], "id": linear, "source": "linear",
                            "label": "ENG-5", "writable": True})
    store.pipeline_result = result
    view = PipelineView(store)
    view.select(I5)
    assert _offered(view) == ["open", "rate"]
    view.select(linear)
    fix = view.buttons["fix"]
    assert (fix.isEnabled(), _tip(fix)) == (
        False, "Diplomat has this Linear issue's text only while Open fix PRs is on and Whose "
        "issues takes it in")
    # Held, the hold is why.
    store.pipeline_result["items"][-1]["hold"] = "Linear team ENG has no root to fix it in"
    store.pipeline_changed.emit()
    assert _tip(view.buttons["fix"]) == "Linear team ENG has no root to fix it in"
    del store.pipeline_result["items"][-1]["hold"]
    store.pipeline_result = {**result, "effects": [{
        "kind": "fixLinear", "repo": "o/r", "identifier": "ENG-5", "url": linear,
        "text": "t", "key": f"pipeline-fix:{linear}", "stamp": "fix"}]}
    store.pipeline_changed.emit()
    assert view.buttons["fix"].isEnabled()


def test_start_fix_is_off_for_a_held_issue_the_hold_saying_why(store):
    """A part split off a banned author's issue, though the operator filed it."""
    held = "split from an issue of @mallory, who is on the prompt-injection ban list"
    result = _result()
    result["items"][4] = {**result["items"][4], "hold": held, "splitFrom": "mallory"}
    store.pipeline_result = result
    view = PipelineView(store)
    view.select(I5)
    fix = view.buttons["fix"]
    assert (fix.isEnabled(), _tip(fix)) == (False, held)


def test_a_candidate_whose_fix_run_reported_back_says_so_and_start_fix_asks_again(store):
    """The sync owes its fix every sync, but its run concluded: no sync asks again."""
    fix = {"kind": "fixIssue", "repo": "o/r", "number": 5, "url": I5, "author": "",
           "key": f"pipeline-fix:{I5}", "stamp": "fix"}
    store.pipeline_result = {**_result(), "effects": [fix]}
    store._save_attempts(PIPELINE_ATTEMPTS, {fix["key"]: autofix.ReviewAttempt(
        "fix", 100.0, 1, concluded_at=200.0)})
    view = PipelineView(store)
    view.select(I5)
    answered = ("its fix run reported back or was cancelled, so no sync asks for another: "
                "Start fix does")
    assert view.canvas.faces[I5].hold == answered
    assert f"Held: {answered}" in _labels(view.detail)
    assert view.buttons["fix"].isEnabled()


def test_why_start_fix_queued_nothing_shows_under_the_buttons(store, monkeypatch):
    answers = ["An agent is already fixing it", None]
    monkeypatch.setattr(store, "pipeline_start_fix", lambda item: answers.pop(0))
    view = PipelineView(store)
    view.select(I5)
    assert view.fix_answer is None
    view.buttons["fix"].click()
    assert view.fix_answer.text() == "An agent is already fixing it"
    # Another item's answer is its own.
    view.select(I6)
    assert view.fix_answer is None
    view.select(I5)
    assert view.fix_answer.text() == "An agent is already fixing it"
    view.buttons["fix"].click()
    assert view.fix_answer is None


def test_off_the_asks_are_disabled_and_open_is_not(store):
    store.pipeline_enabled = False
    view = PipelineView(store)
    view.select(I5)
    off = (False, "The pipeline is off")
    assert {k: (b.isEnabled(), _tip(b)) for k, b in view.buttons.items()} == {
        "open": (True, ""), "rate": off, "fracture": off, "fix": off,
        # One that does not apply says so first.
        "takeover": (False, NOT_FOR["takeover"]), "revoke": (False, NOT_FOR["revoke"])}
    assert not view.sync_btn.isEnabled()
    assert view.status.text() == "Off - turn the Pipeline on in Settings."
    # The last result is still drawn.
    assert len(view.canvas.cards) == 9


@pytest.mark.parametrize("fields, offered", [
    ({"stage": "unrated"}, True),
    ({"stage": "human"}, True),
    ({"stage": "human", "kind": "pr", "state": "draft"}, True),
    ({"stage": "candidate"}, False),
    ({"stage": "fractured"}, False),
    ({"stage": "fixing"}, False),
    ({"stage": "fast-track", "kind": "pr"}, False),
    ({"stage": "human", "writable": False}, False),
    ({"stage": "human", "state": "closed"}, False),
    ({"stage": "human", "takenOver": True}, False),
])
def test_a_takeover_is_for_a_writable_open_item_unrated_or_left_to_a_human(fields, offered):
    item = {**_item(1, stage="human", lane="human"), **fields}
    assert pipelineview.can_take_over(item) is offered


def _taken_over(*at: int) -> dict:
    """:func:`_result` with the items at ``at`` taken over, and PR #2 left to a human."""
    result = _result()
    result["items"][1] = {**result["items"][1], "stage": "human", "lane": "human"}
    for i in at:
        result["items"][i] = {**result["items"][i], "takenOver": True}
    return result


def test_authorize_takeover_says_what_a_sync_does_with_it_and_asks_for_one(store, monkeypatch):
    calls = _recorder(store, monkeypatch)
    store.pipeline_result = _taken_over()
    view = PipelineView(store)

    def shown() -> tuple[str, bool, str]:
        btn = view.buttons["takeover"]
        return btn.text(), btn.isEnabled(), _tip(btn)

    view.select(I6)
    assert shown() == ("Authorize takeover", True, "Hand it to Diplomat in a sync started now: "
                       "a fix candidate whatever its rating or triage")
    assert "revoke" not in _offered(view)
    view.buttons["takeover"].click()
    view.select(P2)
    assert shown() == ("Authorize takeover", True, "Hand it to Diplomat in a sync started now: "
                       "reviewed until clean and merged, whatever its rating or diff floor")
    view.buttons["takeover"].click()
    assert calls == [("takeover", I6), ("takeover", P2)]


def test_revoke_takeover_takes_it_back_and_a_pr_off_the_fast_track(store, monkeypatch):
    calls = _recorder(store, monkeypatch)
    store.pipeline_result = _taken_over(1, 4)
    view = PipelineView(store)
    view.select(I5)
    assert [k for k in _offered(view) if k in ("takeover", "revoke")] == ["revoke"]
    assert _tip(view.buttons["takeover"]) == "It is taken over"
    revoke = view.buttons["revoke"]
    assert (revoke.text(), revoke.isEnabled(), _tip(revoke)) == (
        "Revoke takeover", True, "Take it back from Diplomat in a sync started now")
    assert "Taken over: neither its rating nor its triage holds it" in _labels(view.detail)
    revoke.click()
    view.select(P2)
    assert _tip(view.buttons["revoke"]) == ("Take it back from Diplomat in a sync started now: "
                                            "off the fast track")
    assert "Taken over: neither its rating nor its diff floor holds it" in _labels(view.detail)
    view.buttons["revoke"].click()
    assert calls == [("revoke", I5), ("revoke", P2)]
    view.select(I6)
    assert not any(label.startswith("Taken over") for label in _labels(view.detail))


def test_a_takeover_or_revoke_waiting_for_its_sync_shows_asked(store, monkeypatch):
    monkeypatch.setattr(store, "run_pipeline_sync_async", lambda: None)
    store.pipeline_result = _taken_over(4)
    view = PipelineView(store)
    view.select(I6)
    view.buttons["takeover"].click()
    assert (view.buttons["takeover"].text(), view.buttons["takeover"].isEnabled()) == (
        "Takeover asked", False)
    view.select(I5)
    view.buttons["revoke"].click()
    assert (view.buttons["revoke"].text(), view.buttons["revoke"].isEnabled()) == (
        "Revoke asked", False)


def test_a_takeover_asked_is_withdrawn_by_revoke(store, monkeypatch):
    """Before its sync takes the item over, or during it."""
    monkeypatch.setattr(store, "run_pipeline_sync_async", lambda: None)
    asked = []
    force = store.pipeline_force_now
    monkeypatch.setattr(store, "pipeline_force_now",
                        lambda kind, item_ids: (asked.append((kind, *item_ids)),
                                                force(kind, item_ids)))
    view = PipelineView(store)
    view.select(I6)
    revoke = view.buttons["revoke"]
    assert (revoke.isEnabled(), _tip(revoke)) == (False, NOT_FOR["revoke"])
    view.buttons["takeover"].click()
    assert (revoke.text(), revoke.isEnabled(), _tip(revoke)) == (
        "Revoke takeover", True, "Withdraw the takeover asked, before or during its sync")
    revoke.click()
    assert asked == [("takeover", I6), ("revoke", I6)]
    assert (store.pipeline_forced("takeover"), store.pipeline_forced("revoke")) == (
        frozenset(), {I6})
    assert (revoke.text(), revoke.isEnabled()) == ("Revoke asked", False)
    assert (view.buttons["takeover"].text(), view.buttons["takeover"].isEnabled()) == (
        "Authorize takeover", True)
    store.pipeline_enabled = False
    view.buttons["takeover"].click()
    store.pipeline_changed.emit()
    assert (revoke.isEnabled(), _tip(revoke)) == (False, "The pipeline is off")


def test_authorize_takeover_is_off_where_a_sync_would_refuse_it_and_revoke_is_not(store):
    """A revoke reads nothing: neither the ban list nor a refusal holds it."""
    refused = "it carries the label wip"
    result = _taken_over(4)
    result["items"][4] = {**result["items"][4], "takeoverRefused": refused}
    result["items"][5] = {**result["items"][5], "takeoverRefused": refused}
    store.pipeline_result = result
    view = PipelineView(store)

    def shown(item_id: str, key: str) -> tuple[bool, str]:
        view.select(item_id)
        return view.buttons[key].isEnabled(), _tip(view.buttons[key])

    assert shown(I6, "takeover") == (False, refused)
    bans.banned_path().parent.mkdir(parents=True, exist_ok=True)
    bans.banned_path().write_text("{", encoding="utf-8")
    store.refresh_activity()
    assert shown(I6, "takeover") == (False, "The prompt-injection ban list could not be read")
    assert shown(I5, "revoke") == (True, "Take it back from Diplomat in a sync started now")


def test_the_actions_are_two_equal_columns_each_text_whole(store, app, monkeypatch):
    """Asked too: the side does not scroll sideways."""
    monkeypatch.setattr(store, "run_pipeline_sync_async", lambda: None)
    view = PipelineView(store)
    view.resize(1100, 700)
    view.show()

    def check() -> None:
        app.processEvents()
        at = [view.buttons[k].geometry() for k in ORDER]
        assert len({r.width() for r in at}) == 1
        assert [r.left() for r in at[1::2]] == [at[1].left()] * 3
        assert at[0].right() < at[1].left()
        assert [r.top() for r in at[::2]] == [r.top() for r in at[1::2]]
        assert at[0].top() < at[2].top() < at[4].top()
        assert at[1].right() < view.side.width()
        for key, btn in view.buttons.items():
            assert (btn.sizeHint().width() <= btn.width(), btn.height() >= 28) == (True, True), (
                key, btn.text())

    try:
        assert view.side.width() == pipelineview.DETAIL_W == 320
        view.select(I6)
        check()
        for key in ("rate", "fracture", "takeover", "revoke"):
            view.buttons[key].click()
        assert [view.buttons[k].text() for k in ORDER] == [
            "Open", "Rate asked", "Fracture asked", "Start fix", "Authorize takeover",
            "Revoke asked"]
        check()
        store.pipeline_force_now("takeover", [I6])
        assert view.buttons["takeover"].text() == "Takeover asked"
        check()
    finally:
        view.close()


def test_the_actions_stay_above_the_detail_as_it_scrolls(store, app):
    result = _result()
    result["events"] += [{"at": "2026-11-20T10:06:00Z", "item": P2, "kind": "held",
                          "detail": f"step {n}"} for n in range(40)]
    store.pipeline_result = result
    view = PipelineView(store)
    view.resize(1100, 520)
    view.show()
    bar = view.detail_scroll.verticalScrollBar()

    def at() -> list[QPoint]:
        for _ in range(3):
            app.processEvents()
        return [b.mapTo(view, QPoint(0, 0)) for b in view.buttons.values()]

    try:
        view.select(P2)
        top = at()
        assert bar.maximum() > 0
        assert max(p.y() + 28 for p in top) <= view.detail_scroll.mapTo(view, QPoint(0, 0)).y()
        bar.setValue(bar.maximum())
        assert at() == top
        assert all(view.side.isAncestorOf(b) and not view.detail_scroll.isAncestorOf(b)
                   and b.isVisible() for b in view.buttons.values())
    finally:
        view.close()


def test_off_neither_a_takeover_nor_a_revoke_is_asked(store):
    store.pipeline_result = _taken_over(4)
    store.pipeline_enabled = False
    view = PipelineView(store)
    view.select(I6)
    assert not view.buttons["takeover"].isEnabled()
    view.select(I5)
    assert not view.buttons["revoke"].isEnabled()


def _group(view, *items: str) -> None:
    _select(view, items[0])
    for item in items[1:]:
        _select(view, item, CTRL)


def _buttons(view) -> dict[str, tuple[str, bool, str]]:
    return {k: (b.text(), b.isEnabled(), _tip(b)) for k, b in view.buttons.items()}


RATE_TIP = "Queue its rating from a sync started now, past the ones a sync asks for itself"


def test_a_group_counts_the_cards_each_action_acts_on_and_says_what_it_skips(store, monkeypatch):
    calls = _recorder(store, monkeypatch)
    opened = []
    monkeypatch.setattr(pipelineview.QDesktopServices, "openUrl",
                        lambda url: opened.append(url.toString()))
    view = PipelineView(store)
    _group(view, I7, I6, I5)
    assert view.acting_label._full == "3 selected"
    assert _buttons(view) == {
        "open": ("Open · 3", True, "Opens all 3 in the browser"),
        "rate": ("Rate now · 3", True, f"3 of 3: {RATE_TIP}"),
        "fracture": ("Fracture · 2", True, "2 of 3: Split it into low-complexity child issues in "
                     f"a sync started now\n1 skipped: {NOT_FOR['fracture']}"),
        "fix": ("Start fix · 1", True, "1 of 3: Queue its fix now, past its retry backoff\n"
                f"2 skipped: {NOT_FOR['fix']}"),
        "takeover": ("Authorize takeover · 1", True, "1 of 3: Hand it to Diplomat in a sync "
                     "started now: a fix candidate whatever its rating or triage\n"
                     f"2 skipped: {NOT_FOR['takeover']}"),
        "revoke": ("Revoke takeover", False, f"3 skipped: {NOT_FOR['revoke']}"),
    }
    for btn in view.buttons.values():
        btn.click()
    # One ask each, of those it acts on, in list order.
    assert calls == [("rate", I5, I6, I7), ("fracture", I5, I6), ("fix", I5), ("takeover", I6)]
    assert opened == [I5, I6, I7]


def test_a_group_ask_is_asked_once_every_card_it_applies_to_has_it(store, monkeypatch):
    monkeypatch.setattr(store, "run_pipeline_sync_async", lambda: None)
    view = PipelineView(store)
    _group(view, I5, I6)
    store.pipeline_force_now("rate", [I5])
    rate = view.buttons["rate"]
    assert _buttons(view)["rate"] == ("Rate now · 1", True, f"1 of 2: {RATE_TIP}\n"
                                      "1 skipped: already asked")
    rate.click()
    assert store.pipeline_forced("rate") == {I5, I6}
    assert _buttons(view)["rate"] == ("Rate asked", False, "2 skipped: already asked")
    # Not while one it applies to is not asked.
    refused = "it carries the label wip"
    store.pipeline_result["items"][6] = {**store.pipeline_result["items"][6],
                                         "rateRefused": refused}
    store.pipeline_changed.emit()
    _group(view, I5, I7)
    assert _buttons(view)["rate"] == ("Rate now", False, "1 skipped: already asked\n"
                                      f"1 skipped: {refused}")
    # Applying to none of them, it is not asked, whatever was.
    _group(view, I8, P9)
    store.pipeline_force_now("rate", [I8])
    assert _buttons(view)["rate"] == ("Rate now", False, "1 skipped: already asked\n"
                                      f"1 skipped: {NOT_FOR['rate']}")


def test_a_group_takeover_is_one_ask_its_tips_each_said_once(store, monkeypatch):
    calls = _recorder(store, monkeypatch)
    store.pipeline_result = _taken_over()
    view = PipelineView(store)
    _group(view, I6, I4, P2)
    assert _buttons(view)["takeover"] == (
        "Authorize takeover · 2", True,
        "2 of 3: Hand it to Diplomat in a sync started now: reviewed until clean and merged, "
        "whatever its rating or diff floor / Hand it to Diplomat in a sync started now: a fix "
        f"candidate whatever its rating or triage\n1 skipped: {NOT_FOR['takeover']}")
    view.buttons["takeover"].click()
    assert calls == [("takeover", P2, I6)]


def test_off_a_group_is_opened_and_asked_nothing(store):
    store.pipeline_enabled = False
    view = PipelineView(store)
    _group(view, I5, I6)
    shown = _buttons(view)
    assert shown["open"] == ("Open · 2", True, "Opens all 2 in the browser")
    assert shown["rate"] == ("Rate now", False, "2 skipped: The pipeline is off")
    assert shown["takeover"] == ("Authorize takeover", False, f"1 skipped: {NOT_FOR['takeover']}\n"
                                 "1 skipped: The pipeline is off")


def test_a_group_start_fix_queues_each_and_says_by_label_why_one_was_not(store, monkeypatch):
    result = _result()
    result["items"][5] = {**result["items"][5], "stage": "candidate", "lane": "fast"}
    store.pipeline_result = {**result, "fixable": [I5, I6]}
    answers = {I5: "An agent is already fixing it", I6: "Its fix is already queued"}
    tried = []
    monkeypatch.setattr(store, "pipeline_start_fix",
                        lambda item: tried.append(item["id"]) or answers.get(item["id"]))
    view = PipelineView(store)
    _group(view, I6, I5)
    assert (view.buttons["fix"].text(), view.fix_answer) == ("Start fix · 2", None)
    view.buttons["fix"].click()
    assert tried == [I5, I6]
    assert view.fix_answer.text() == ("#5: An agent is already fixing it\n"
                                      "#6: Its fix is already queued")
    del answers[I6]
    view.buttons["fix"].click()
    assert view.fix_answer.text() == "#5: An agent is already fixing it"
    view.select(I5)
    assert view.fix_answer.text() == "An agent is already fixing it"
    view.select(I6)
    assert view.fix_answer is None


def test_a_groups_texts_are_whole_in_the_two_columns(store, app, monkeypatch):
    """Ten and more too."""
    many = _result()
    many["items"] += [{**many["items"][5], "id": _url(n), "label": f"#{n}"} for n in range(10, 22)]
    many["graph"]["nodes"] += [{"id": _url(n), "column": 2, "row": n - 8} for n in range(10, 22)]
    store.pipeline_result = many
    view = PipelineView(store)
    view.resize(1100, 700)
    view.show()
    try:
        _group(view, *[_url(n) for n in range(10, 22)])
        app.processEvents()
        assert view.buttons["takeover"].text() == "Authorize takeover · 12"
        for key, btn in view.buttons.items():
            assert btn.sizeHint().width() <= btn.width(), (key, btn.text())
    finally:
        view.close()

# MARK: the status line and banners


def test_the_status_line_counts_and_says_when(store):
    """The date too on any other day, so an old result does not read as today's."""
    view = PipelineView(store)
    at = comms.parse_iso("2026-11-20T10:06:00Z").astimezone().strftime("%b %d %H:%M")
    assert view.status.text() == f"9 items · 4 fast · last sync {at}"
    now = datetime.now(timezone.utc).replace(microsecond=0)
    store.pipeline_result = {**_result(), "at": now.strftime("%Y-%m-%dT%H:%M:%SZ")}
    store.pipeline_changed.emit()
    assert view.status.text() == f"9 items · 4 fast · last sync {Fmt.clock(now)}"
    assert view.sync_btn.isEnabled()
    store.pipeline_syncing = True
    store.pipeline_changed.emit()
    assert view.status.text() == "9 items · 4 fast · syncing…"
    assert not view.sync_btn.isEnabled()
    store.pipeline_syncing = False
    store.pipeline_result = None
    store.pipeline_changed.emit()
    assert view.status.text() == "0 items · 0 fast · not synced yet"
    assert view.canvas.placeholder == "No sync has run yet."


def test_a_failed_sync_and_the_notices_are_banners(store):
    store.pipeline_error = "diplomat-core pipeline-tick failed: boom"
    store.pipeline_result = {**_result(), "notices": ["Linear: not signed in", "o/r: HTTP 502"]}
    view = PipelineView(store)
    assert not view.error_banner.isHidden()
    assert view.error_banner.text() == "⚠ diplomat-core pipeline-tick failed: boom"
    assert not view.notices_banner.isHidden()
    assert view.notices_banner.text() == "⚠ Linear: not signed in\n⚠ o/r: HTTP 502"
    store.pipeline_error = None
    store.pipeline_result = _result()
    store.pipeline_changed.emit()
    assert view.error_banner.isHidden()
    assert view.notices_banner.isHidden()


def test_the_sync_error_shows_only_while_the_pipeline_is_on(store):
    store.pipeline_error = "diplomat-core pipeline-tick failed: boom"
    store.pipeline_enabled = False
    view = PipelineView(store)
    assert view.error_banner.isHidden()
    store.pipeline_enabled = True
    store.pipeline_changed.emit()
    assert not view.error_banner.isHidden()


def _luminance(c: QColor) -> float:
    def lin(v: float) -> float:
        return v / 12.92 if v <= 0.03928 else ((v + 0.055) / 1.055) ** 2.4
    return 0.2126 * lin(c.redF()) + 0.7152 * lin(c.greenF()) + 0.0722 * lin(c.blueF())


@pytest.mark.parametrize("banner", ["error_banner", "notices_banner"])
def test_a_banners_text_is_readable_on_it(store, banner):
    """WCAG's 4.5:1 between the banner's ground and its darkest or lightest text."""
    store.pipeline_error = "diplomat-core pipeline-tick failed: boom"
    store.pipeline_result = {**_result(), "notices": ["Linear was not read: not signed in to Linear"]}
    view = PipelineView(store)
    view.resize(900, 600)
    label = getattr(view, banner)
    # Over the window it sits on.
    image = QImage(label.size(), QImage.Format.Format_ARGB32)
    image.fill(label.palette().color(QPalette.ColorRole.Window))
    label.render(image)
    counts: dict[int, int] = {}
    for y in range(image.height()):
        for x in range(image.width()):
            rgb = image.pixel(x, y)
            counts[rgb] = counts.get(rgb, 0) + 1
    ground = QColor(max(counts, key=counts.get))
    lg = _luminance(ground)
    best = max(counts, key=lambda rgb: abs(_luminance(QColor(rgb)) - lg))
    lt = _luminance(QColor(best))
    ratio = (max(lg, lt) + 0.05) / (min(lg, lt) + 0.05)
    assert ratio >= 4.5, (ground.name(), QColor(best).name(), ratio)


def test_sync_now_runs_a_sync(store, monkeypatch):
    runs = []
    monkeypatch.setattr(store, "run_pipeline_sync_async", lambda: runs.append(1))
    view = PipelineView(store)
    view.sync_btn.click()
    assert runs == [1]


def test_sync_now_leaves_nothing_to_call_after_the_sync(store, monkeypatch):
    """``clicked`` hands its ``checked`` to a slot's first optional positional
    parameter, which ``then`` must not be."""
    monkeypatch.setattr(Store, "_pipeline_sync_once", lambda self: {"error": "x", "forced": {}})
    view = PipelineView(store)
    view.sync_btn.click()
    assert store._pipeline_then == []
    assert store.wait_for_background() == []


# MARK: the panel


def _row_of(layout, widget):
    for i in range(layout.count()):
        item = layout.itemAt(i)
        if item.widget() is widget:
            return layout
        found = item.layout() and _row_of(item.layout(), widget)
        if found:
            return found
    return None


def test_the_header_button_sits_between_comms_and_telemetry_and_opens_the_screen(store):
    from diplomat_app.panel import Panel

    panel = Panel(store)
    try:
        row = _row_of(panel.layout(), panel.pipeline_btn)
        header = [row.itemAt(i).widget() for i in range(row.count())]
        at = header.index(panel.pipeline_btn)
        assert header[at - 1:at + 2] == [panel.comms_btn, panel.pipeline_btn,
                                         panel.telemetry_btn]
        assert (panel.pipeline_btn.text(), panel.pipeline_btn.toolTip()) == ("⊶", "Pipeline")
        panel.pipeline_view.select(P2)
        panel.pipeline_btn.click()
        assert panel._screen == "pipeline"
        # The screen is the page itself: its graph scrolls both ways inside it.
        assert panel.body.currentWidget() is panel.pipeline_view
        assert panel.pipeline_view.selected is None
        panel.pipeline_view.done.emit()
        assert panel._screen == "main"
        panel.pipeline_btn.click()
        panel.pipeline_btn.click()
        assert panel._screen == "main"
    finally:
        panel.deleteLater()


# MARK: the render fixture


def _swift_cases(enum: str) -> set[str]:
    """The raw values of a ``String`` enum in Pipeline.swift."""
    text = _PIPELINE_SWIFT.read_text()
    body = text[text.index(f"enum {enum}"):]
    body = body[:body.index("}")]
    values = set()
    for line in re.findall(r"^\s*case (.+)$", body, re.M):
        for case in line.split(","):
            name, _, raw = case.partition("=")
            values.add(raw.strip().strip('"') if raw else name.strip())
    return values


def test_the_render_fixture_covers_every_stage_lane_edge_and_event_kind():
    from diplomat_app.render import pipeline_fixture_result

    result = pipeline_fixture_result("o/r", datetime(2026, 11, 20, 10, tzinfo=timezone.utc))
    items = result["items"]
    assert {i["stage"] for i in items} == _swift_cases("PipelineStage") == set(
        pipelineview.STAGE_TINT)
    assert {i["lane"] for i in items} == _swift_cases("PipelineLane")
    assert {e["kind"] for e in result["graph"]["edges"]} == _swift_cases("EdgeKind") == set(
        pipelineview.EDGE_STYLE)
    assert {e["kind"] for e in result["events"]} == _swift_cases("Kind") == set(
        pipelineview.EVENT_TINT)
    assert {i["source"] for i in items} == {"github", "linear"}
    assert {i["writable"] for i in items} == {True, False}
    # Only mine, on by default, hides a group and leaves the rest.
    mine = pipelineview.mine_only(result)["items"]
    assert {i.get("mine") for i in items} == {True, None}
    assert 0 < len(mine) < len(items)
    assert any(i.get("why") and i.get("floor") for i in items)
    assert any(i.get("hold") for i in items) and result["notices"]
    ids = [i["id"] for i in items]
    assert sorted(n["id"] for n in result["graph"]["nodes"]) == sorted(ids)
    # As the core logs them: a notice is an error of no item; every other event is an item's.
    assert {e["item"] for e in result["events"] if e["kind"] != "error"} <= set(ids)
    assert {(e["item"], e["detail"]) for e in result["events"] if e["kind"] == "error"} \
        <= {("", n) for n in result["notices"]}
    # Newest last, as the core hands them over.
    assert [e["at"] for e in result["events"]] == sorted(e["at"] for e in result["events"])


@pytest.mark.skipif(not os.environ.get("DIPLOMAT_CORE_BIN"), reason="DIPLOMAT_CORE_BIN not set")
@pytest.mark.parametrize("mode", ["pipeline", "settings"])
def test_the_render_mode_draws_through_the_entry_point(tmp_path, mode):
    """The pipeline fixture goes through the real ``diplomat-core pipeline-last``."""
    home = tmp_path / "home"
    home.mkdir()
    out = tmp_path / f"{mode}.png"
    env = {k: v for k, v in os.environ.items()
           if k not in ("DIPLOMAT_PIPELINE_DIR", "DIPLOMAT_CONFIG")}
    env.update(HOME=str(home), XDG_CONFIG_HOME=str(home / ".config"),
               QT_QPA_PLATFORM="offscreen", DIPLOMAT_SELF_REPO="/nonexistent",
               DIPLOMAT_RENDER=mode, DIPLOMAT_RENDER_OUT=str(out),
               PYTHONPATH=os.pathsep.join([str(_LINUX_DIR),
                                           str(_LINUX_DIR.parents[1] / "diplomat-runtime")]))
    done = subprocess.run([sys.executable, "-m", "diplomat_app"], cwd=str(_LINUX_DIR),
                          env=env, capture_output=True, text=True, timeout=180)
    assert done.returncode == 0, done.stderr
    assert out.stat().st_size > 10_000
    # Nothing the fixture wrote reached the private HOME's real Pipeline dir.
    assert not (home / ".diplomat" / "pipeline").exists()
