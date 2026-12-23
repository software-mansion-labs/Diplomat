"""What the Telemetry screen says about a given ledger.

The maths behind the figures is pinned across platforms by
``test_telemetry_parity.py``; the ledger's IO by ``test_telemetry.py``. What is
left, and what these cover, is the screen's own judgement — the places where it
decides what a number *means* rather than what it is:

* an empty ledger must not draw cards of zeroes and dashes as if that were a
  measurement;
* a machine whose quota probe never answered has token counts but no way to turn
  them into a share of the limit, and must say so instead of inventing a
  percentage;
* a small sample must be labelled as one, because a bell curve drawn through four
  points looks exactly as authoritative as one drawn through four hundred;
* a probe that has been silent for an hour must not blank a rate-limit figure it
  measured perfectly well an hour ago.

Every test drives the real widget under the offscreen Qt platform, over a ledger
written through the real recorder into the per-test temp dir.
"""

from __future__ import annotations

import re
import time
from pathlib import Path

import pytest

from diplomat_runtime import core, telemetry
from diplomat_app.store import Store

pytest.importorskip("PySide6")


@pytest.fixture
def app():
    from PySide6.QtWidgets import QApplication

    return QApplication.instance() or QApplication([])


@pytest.fixture
def store(app):
    s = Store()
    s.me = "latekvo"
    s.has_loaded = True
    return s


def _view(store):
    from diplomat_app.telemetryview import TelemetryView

    return TelemetryView(store)


def _labels(widget) -> list[str]:
    """Every piece of text the screen is currently showing."""
    from PySide6.QtWidgets import QLabel

    return [lbl.text() for lbl in widget.findChildren(QLabel)]


def _seed(*, samples: bool = True, tasks: int = 8, priced: bool = True,
          week_moves: bool = True, session_moves: bool = True) -> None:
    """A ledger with `tasks` finished local tasks. ``priced`` decides whether the
    samples carry quota readings — i.e. whether either window can be priced at all —
    and ``samples`` whether there are any samples to begin with.

    ``week_moves`` off holds the weekly reading still, which is what a quiet
    account's ledger looks like: the 5-hour window is measurable and the week isn't.
    ``session_moves`` off is the other way round — the 5-hour reading RISES between
    every pair of samples, as it does on a ledger whose samples all straddle one of
    its resets, so it prices nothing while the week prices fine.

    Priced, the readings make the 5-hour window worth 2.5M tokens and the week 25M,
    so the default eight tasks (40k-61k tokens) cost 1.6-2.44% of one and
    0.16-0.24% of the other."""
    now = time.time()
    if samples:
        for i in range(4):
            session = (1.0 - 0.2 * i) if session_moves else (0.4 + 0.2 * i)
            telemetry.append({
                "at": now - (4 - i) * 3600, "ev": "sample",
                "sessionLeft": session if priced else None,
                "weekLeft": (1.0 - 0.02 * i if week_moves else 1.0) if priced else None,
                "repoTokens": 400_000.0 * i, "otherTokens": 100_000.0 * i,
            })
    for i in range(tasks):
        key = f"review:h/o/r#{i}@aa{i}"
        at = now - 6 * 3600 + i * 60
        telemetry.append({"at": at, "ev": "queued", "key": key,
                          "duty": "review", "pr": i})
        telemetry.append({"at": at + 120, "ev": "started", "key": key,
                          "attempt": 1})
        telemetry.append({"at": at + 900, "ev": "done", "key": key,
                          "tokens": 40_000.0 + 3_000.0 * i})
    telemetry._reset_cache()


#: The series colours, read from the shared model rather than restated here — the
#: palette is the one thing the two platforms' charts must agree on.
_TINT = {m["id"]: m["colorHex"].lower() for m in core.telemetry()["metrics"]}


def _chart_colours(view) -> set[str]:
    """Every colour the spread chart actually paints. The stats lines below it are
    built from the summary separately, so they would still read correctly if the
    chart itself drew one window and dropped the other."""
    from diplomat_app.telemetryview import SpreadChart

    chart = view.findChild(SpreadChart)
    assert chart is not None, "the cost card drew no spread chart"
    chart.resize(400, 150)  # the view is never shown, so nothing else sizes it
    image = chart.grab().toImage()
    return {image.pixelColor(x, y).name()
            for y in range(image.height()) for x in range(image.width())}


def _spread_lines(view) -> list[str]:
    """The cost card's per-window figures — the only labels carrying an interval."""
    return [t for t in _labels(view) if "95% CI" in t]


def test_an_empty_ledger_says_so_instead_of_drawing_zeroes(store):
    view = _view(store)
    assert view.empty.isVisibleTo(view)
    assert not view.body.isVisibleTo(view)
    assert not view.coverage.isVisibleTo(view)


def test_a_ledger_with_work_draws_the_cards(store):
    _seed()
    view = _view(store)
    assert view.body.isVisibleTo(view)
    assert not view.empty.isVisibleTo(view)


_NUMBERS = "one two three four five six seven eight nine ten".split()


def test_a_comment_counting_the_cards_counts_the_ones_both_views_build(store):
    from PySide6.QtCore import Qt
    from PySide6.QtWidgets import QWidget

    from diplomat_app import telemetryview

    view = _view(store)
    cards = len(view.body.findChildren(
        QWidget, options=Qt.FindChildOption.FindDirectChildrenOnly))
    swift = (Path(__file__).resolve().parents[2] / "macos" / "Sources" / "Diplomat"
             / "TelemetryView.swift").read_text(encoding="utf-8")
    assert swift.count(".cardChrome(") == cards
    prose = (swift + Path(telemetryview.__file__).read_text(encoding="utf-8")
             + Path(__file__).read_text(encoding="utf-8"))
    stated = re.findall(rf"\b({'|'.join(_NUMBERS)}|\d+)[\s/#]+cards\b", prose, re.I)
    assert ([int(w) if w.isdigit() else _NUMBERS.index(w.lower()) + 1 for w in stated]
            == [cards] * len(stated))


def test_the_share_of_the_limit_is_shown_once_the_window_has_a_price(store):
    _seed()
    view = _view(store)
    text = "\n".join(_labels(view))
    assert "of the 7-day window, per task" in text
    assert "2.0% of the 5-hour window" in text, "the covered tasks lost their 5-hour share"
    assert "7-day window priced at" in text, "the coverage line hid the calibration"
    assert "5-hour window at" in text, "the coverage line quoted one window of two"
    assert "95% CI" in text


def test_the_chart_paints_one_series_per_priced_window(store):
    """Red for the 5-hour window, yellow for the week, both on the one axis. The
    fitted normal and the mean rule are stroked at full opacity, so each series'
    tint lands in the image exactly."""
    _seed()
    view = _view(store)
    colours = _chart_colours(view)
    assert _TINT["spreadSession"] in colours, "the 5-hour series was not drawn"
    assert _TINT["spreadWeek"] in colours, "the weekly series was not drawn"


def test_the_chart_paints_nothing_for_a_window_with_no_price(store):
    _seed(week_moves=False)
    colours = _chart_colours(_view(store))
    assert _TINT["spreadSession"] in colours
    assert _TINT["spreadWeek"] not in colours, (
        "a window the ledger cannot price was drawn as a series at zero"
    )


def test_the_spread_measures_each_window_separately(store):
    """The chart draws both, so both need their own figures under it: a mean and an
    interval per window, in the order the bars are grouped. A screen that rescaled
    one series from the other would print the same spread twice."""
    _seed()
    view = _view(store)
    lines = _spread_lines(view)
    assert len(lines) == 2, "a window was drawn without figures of its own"
    assert lines[0].startswith("◼ 5-hour  2.0%"), "50.5k of a 2.5M window"
    assert lines[1].startswith("◼ 7-day  0.20%"), "the same 50.5k of a 25M week"


def test_the_spread_entry_is_read_for_the_fields_its_comment_names(store, monkeypatch):
    from diplomat_app import telemetryview

    read = set()

    class Recording(dict):
        def get(self, key, default=None):
            read.add(key)
            return super().get(key, default)

        def __getitem__(self, key):
            read.add(key)
            return super().__getitem__(key)

    entry = telemetryview._METRIC["limitSpread"]
    monkeypatch.setitem(telemetryview._METRIC, "limitSpread", Recording(entry))
    _seed()
    _view(store)
    named = re.findall(r"Only its (\w+) is read", entry["_comment"])
    assert read == set(named), "limitSpread's _comment must name what the screens read"
    swift = (Path(__file__).parents[2] / "macos" / "Sources" / "Diplomat"
             / "TelemetryView.swift").read_text(encoding="utf-8")
    assert re.findall(r'(\w*)\(?"limitSpread"', swift) == named


def test_a_week_the_samples_never_priced_says_so_instead_of_drawing_zero(store):
    """The weekly window barely moves, so a quiet fortnight can price the 5-hour one
    and not the week. Its series is absent rather than flat at zero, which would
    read as "a task costs the week nothing"."""
    _seed(week_moves=False)
    view = _view(store)
    lines = _spread_lines(view)
    assert len(lines) == 1 and lines[0].startswith("◼ 5-hour")
    text = "\n".join(_labels(view))
    assert "The 7-day window has no price yet" in text
    assert "of the 7-day window, per task" not in text, "a figure was printed for it anyway"
    assert "tokens per task" in text


def test_a_session_the_samples_never_priced_still_draws_the_week(store):
    """The mirror of the case above, and the one the dispatch gate acts on: the
    5-hour window resets on its own cycle, so a ledger whose samples all straddle a
    reset prices only the week. Drawing nothing here would say "unpriced" on a
    screen whose figures the gate is already holding work against."""
    _seed(session_moves=False)
    view = _view(store)
    lines = _spread_lines(view)
    assert len(lines) == 1 and lines[0].startswith("◼ 7-day  0.20%"), (
        "the one window the ledger could price was left off the card"
    )
    colours = _chart_colours(view)
    assert _TINT["spreadWeek"] in colours, "the priced window was not drawn"
    assert _TINT["spreadSession"] not in colours
    text = "\n".join(_labels(view))
    assert "of the 7-day window, per task" in text
    assert "of the 5-hour window" not in text, "an unpriced window was quoted"
    assert "The 7-day window has no price yet" not in text


def test_work_started_after_the_last_5_hour_reading_is_priced_on_the_week_alone(store):
    """The 5-hour window is priced from history, and that price outlives the
    readings it came from. Tasks started after the last of them carry a weekly
    share and no 5-hour one, so the card leads with the week and never quotes a
    5-hour figure for them."""
    now = time.time()
    for ago, session, week, tok in ((10, 1.0, 1.0, 0.0), (9, 0.8, 0.98, 500_000.0),
                                    (3, None, 0.96, 1_000_000.0),
                                    (2, None, 0.94, 1_500_000.0)):
        sample = {"at": now - ago * 3600, "ev": "sample", "weekLeft": week,
                  "repoTokens": tok, "otherTokens": 0.0}
        if session is not None:
            sample["sessionLeft"] = session
        telemetry.append(sample)
    _seed(samples=False)  # eight tasks, started six hours ago
    view = _view(store)
    lines = _spread_lines(view)
    assert len(lines) == 1 and lines[0].startswith("◼ 7-day  0.20%"), lines
    labels = _labels(view)
    assert "0.20%" in labels, "the headline is not the week's share"
    text = "\n".join(labels)
    assert "of the 7-day window, per task" in text
    assert "of the 5-hour window" not in text
    assert _TINT["spreadSession"] not in _chart_colours(view)


def test_without_two_quota_readings_it_reports_tokens_not_a_percentage(store):
    """Anthropic publishes a utilization percentage and never a token budget, so a
    machine whose probe never answered cannot honestly convert a task's tokens into
    a share of the limit. It shows the tokens and says what is missing — the one
    thing it must not do is print a made-up percentage."""
    _seed(priced=False)
    view = _view(store)
    text = "\n".join(_labels(view))
    assert "tokens per task" in text
    assert "needs two quota readings" in text
    assert "of the 7-day window, per task" not in text
    assert "7-day window priced at" not in text
    assert "5-hour window at" not in text


def test_the_rate_limit_card_leads_with_the_week(store):
    """The quota percentages are measured, not derived — the probe reports them
    every sample — so this card is the one that stays truthful on a machine whose
    window was never priced. The probe reports the 7-day window alone, so that is
    what is left now; an older 5-hour reading in the range keeps its key, and a
    sample carrying no 5-hour reading is not a gap."""
    now = time.time()
    telemetry.append({"at": now - 1800, "ev": "sample", "sessionLeft": 0.60,
                      "weekLeft": 0.95, "repoTokens": 1000.0, "otherTokens": 1000.0})
    telemetry.append({"at": now - 300, "ev": "sample",
                      "weekLeft": 0.91, "repoTokens": 2000.0, "otherTokens": 2000.0})
    telemetry._reset_cache()
    view = _view(store)
    labels = _labels(view)
    assert "91.0%" in labels, "the headline is not the week left"
    from PySide6.QtWidgets import QLabel
    from diplomat_app import telemetryview
    headline = [w for w in view.findChildren(QLabel) if w.text() == "91.0%"][0]
    assert telemetryview._tint("quotaWeek") in headline.styleSheet(), (
        "the week's figure is coloured as the 5-hour series"
    )
    assert "◼ 7-day 91.0%" in labels
    assert "◼ 5-hour" in labels, "the 5-hour reading in the range lost its key"
    assert not any("missing" in t for t in labels), (
        "a sample without a 5-hour reading was counted as a missing one"
    )


def test_a_range_without_5_hour_readings_keys_only_the_week(store):
    """Nothing draws a 5-hour fill here, so a key entry for one would name a series
    the chart does not have."""
    now = time.time()
    for ago, week in ((1800, 0.95), (300, 0.91)):
        telemetry.append({"at": now - ago, "ev": "sample", "weekLeft": week,
                          "repoTokens": 1000.0, "otherTokens": 1000.0})
    telemetry._reset_cache()
    assert _quota_key(_view(store)) == [("◼ 7-day 91.0%", _TINT["quotaWeek"])]


def _quota_key(view) -> list[tuple[str, str]]:
    """The rate-limit card's key, in order, as ``(text, colour)``."""
    from PySide6.QtWidgets import QLabel

    col = view.quota_col
    rows = [col.itemAt(i).layout() for i in range(col.count())]
    keys = [[row.itemAt(i).widget() for i in range(row.count())]
            for row in rows if row is not None]
    (labels,) = [[w for w in ws if isinstance(w, QLabel)] for ws in keys
                 if any(isinstance(w, QLabel) and w.text().startswith("◼ ") for w in ws)]
    return [(w.text(), w.styleSheet().split("color: ")[1].split(";")[0].lower())
            for w in labels]


def _task(key: str, started: float, done: float | None) -> None:
    telemetry.append({"at": started - 60, "ev": "queued", "key": key,
                      "duty": "review", "pr": 1})
    telemetry.append({"at": started, "ev": "started", "key": key, "attempt": 1})
    if done is not None:
        telemetry.append({"at": done, "ev": "done", "key": key, "tokens": 40_000.0})


def test_the_rate_limit_key_names_the_task_markers_in_their_colours(store):
    """The chart marks each task with a green start dot and a red finish dot, so the
    key names both, after the 5-hour fill, in the exact colours the chart paints
    them."""
    from diplomat_app.telemetryview import QuotaChart

    now = time.time()
    day = 86_400.0
    telemetry.append({"at": now - 9 * day, "ev": "sample", "sessionLeft": 0.60,
                      "weekLeft": 0.99, "repoTokens": 1000.0, "otherTokens": 1000.0})
    telemetry.append({"at": now - 300, "ev": "sample", "weekLeft": 0.91,
                      "repoTokens": 2000.0, "otherTokens": 2000.0})
    _task("review:h/o/r#2@b2", now - 2 * day, None)
    _task("review:h/o/r#1@a1", now - 8 * day, now - 5 * day)
    telemetry._reset_cache()
    view = _view(store)
    key = _quota_key(view)
    assert key == [("◼ 7-day 91.0%", _TINT["quotaWeek"]), ("◼ 5-hour", _TINT["quotaLeft"]),
                   ("◼ task started", "#33c759"), ("◼ task finished", "#ff453b")]

    chart = view.findChild(QuotaChart)
    chart.resize(400, 120)
    from PySide6.QtCore import QPoint, Qt
    from PySide6.QtGui import QImage, QRegion
    from PySide6.QtWidgets import QWidget

    image = QImage(chart.size(), QImage.Format.Format_ARGB32)
    image.fill(Qt.GlobalColor.transparent)
    chart.render(image, QPoint(), QRegion(), QWidget.RenderFlag.DrawChildren)
    painted = {image.pixelColor(x, y).name() for x in range(image.width())
               for y in range(image.height()) if image.pixelColor(x, y).alpha() == 255}
    for text, colour in key[2:]:
        assert colour in painted, f"{text!r} is keyed {colour}, a colour the chart never paints"


def test_a_task_still_running_keys_no_finish(store):
    now = time.time()
    for ago, week in ((5 * 3600, 0.95), (300, 0.91)):
        telemetry.append({"at": now - ago, "ev": "sample", "weekLeft": week,
                          "repoTokens": 1000.0, "otherTokens": 1000.0})
    _task("review:h/o/r#1@a1", now - 3600, None)
    telemetry._reset_cache()
    assert _quota_key(_view(store)) == [("◼ 7-day 91.0%", _TINT["quotaWeek"]),
                                        ("◼ task started", "#33c759")]


def test_one_reading_keys_the_week_alone(store):
    """One reading draws no chart, so no fill and no task marker, and the key names
    none of them."""
    now = time.time()
    telemetry.append({"at": now - 300, "ev": "sample", "sessionLeft": 0.60,
                      "weekLeft": 0.91, "repoTokens": 1000.0, "otherTokens": 1000.0})
    _task("review:h/o/r#1@a1", now - 3600, now - 600)
    telemetry._reset_cache()
    assert _quota_key(_view(store)) == [("◼ 7-day 91.0%", _TINT["quotaWeek"])]


def test_the_render_fixture_shows_5_hour_history_and_a_weekly_only_present(store):
    """The ``telemetry`` render is how the screen is eyeballed, so its ledger has to
    hold both eras: 5-hour readings that stop partway, and work after them that only
    the week prices. Only the ledger is seeded here; the render entry point itself
    sweeps the host's agent registry."""
    from diplomat_app import render

    render._telemetry_ledger_fixture()
    now = time.time()
    s = telemetry.summarize(telemetry.load(), now=now, days=14, steps=56,
                            bin_count=20, z=1.96, bucket_hours=12)
    last_session = max(q.at for q in s.quota if q.session_pct is not None)
    assert now - 4 * 86400 < last_session < now - 3 * 86400
    assert s.week_left_pct is not None, "the present has no weekly headline"
    assert 0 < s.per_task.count < s.per_task_week.count, (
        "the render draws no task past the last 5-hour reading"
    )


def test_a_silent_probe_keeps_the_last_reading_it_did_take(store):
    """A missing reading is the probe failing to answer, not the window emptying.
    Blanking the figure — or worse, drawing a plunge to zero — would report an
    exhaustion that never happened."""
    now = time.time()
    telemetry.append({"at": now - 1800, "ev": "sample", "sessionLeft": 0.42,
                      "weekLeft": 0.91, "repoTokens": 1000.0, "otherTokens": 1000.0})
    telemetry.append({"at": now - 300, "ev": "sample", "sessionLeft": None,
                      "weekLeft": None, "repoTokens": 1000.0, "otherTokens": 1000.0})
    telemetry._reset_cache()
    view = _view(store)
    text = "\n".join(_labels(view))
    assert "7-day 91.0%" in text
    assert "1 reading missing" in text


def test_a_thin_sample_is_labelled_as_one(store):
    """A bell curve through three points looks exactly as authoritative as one
    through three hundred, which is the whole reason for the warning."""
    _seed(tasks=3)
    view = _view(store)
    assert any("the curve is a guess" in t for t in _labels(view))


def test_the_thin_sample_warning_counts_the_window_that_was_drawn(store):
    """With only the week priced the 5-hour series is empty, and reading ITS count
    would warn about "0 finished tasks" on a card drawing three of them."""
    _seed(tasks=3, session_moves=False)
    view = _view(store)
    assert any("Only 3 finished tasks" in t for t in _labels(view))


def test_a_full_sample_carries_no_warning(store):
    _seed(tasks=8)
    view = _view(store)
    assert not any("the curve is a guess" in t for t in _labels(view))


def test_the_lookback_changes_what_is_counted(store):
    """The range buttons are the screen's only control, and they must actually
    re-scope the figures rather than just re-style themselves."""
    now = time.time()
    for days, i in ((2, 1), (20, 2)):
        key = f"review:h/o/r#{i}@bb{i}"
        at = now - days * 86400
        telemetry.append({"at": at, "ev": "queued", "key": key,
                          "duty": "review", "pr": i})
        telemetry.append({"at": at + 60, "ev": "started", "key": key,
                          "attempt": 1})
        telemetry.append({"at": at + 660, "ev": "done", "key": key,
                          "tokens": 50_000.0})
    telemetry._reset_cache()

    view = _view(store)
    view._set_days(7)
    assert any("1 started" in t for t in _labels(view))
    view._set_days(30)
    assert any("2 started" in t for t in _labels(view))


def test_flipping_the_lookback_leaves_exactly_one_live_chart_per_card(store):
    """Rebuilding a card destroys everything in it, charts included — Qt just defers
    the destruction to the next event-loop turn. A chart held on the view therefore
    survives the first refresh and is a dangling C++ wrapper by the second, so each
    rebuild has to make its own."""
    from PySide6.QtCore import QEvent
    from PySide6.QtWidgets import QApplication, QWidget

    _seed()
    view = _view(store)
    for days in (7, 30, 14, 60):
        view._set_days(days)
        # Qt flushes deferred deletes only when the event loop turns, which is what
        # turns a re-added chart into a dangling wrapper; force it here.
        QApplication.sendPostedEvents(None, QEvent.Type.DeferredDelete)
        alive = sorted(type(w).__name__ for w in view.findChildren(QWidget)
                       if type(w).__name__.endswith("Chart"))
        assert alive == ["FinishedChart", "PendingChart", "QuotaChart",
                         "SpreadChart"], (
            f"at {days}d the cards held {alive}")


def _session_fill_columns(chart, width: int = 400, height: int = 120) -> list[int]:
    """The x columns where the 5-hour window's fill was actually painted.

    Picked out by hue AND by where it is looked for. The 30%-alpha orange fill lifts
    red over blue by ~74 whatever grey it lands on (blending is linear, and a grey
    background contributes nothing to the difference), while the half-way rule is
    white and the 7-day line purple, both of which have blue at or above red.

    Hue alone is not enough, though: a font stack that antialiases with LCD subpixel
    filtering fringes its glyph edges red on one side and blue on the other, which
    reads as a weak orange — so the axis labels would count as fill on some machines
    and not others. The band scanned is therefore the lower middle of the chart,
    which the fill always covers and no label is ever drawn in.
    """
    from PySide6.QtCore import Qt
    from PySide6.QtGui import QImage

    chart.resize(width, height)
    image = QImage(chart.size(), QImage.Format.Format_ARGB32)
    image.fill(Qt.GlobalColor.transparent)
    chart.render(image)
    band = range(int(height * 0.6), int(height * 0.85))
    return [
        x for x in range(width)
        if any((lambda c: c.alpha() > 0 and c.red() > c.blue() + 50 and
                          c.green() > c.blue())(image.pixelColor(x, y))
               for y in band)
    ]


def test_the_quota_axis_spans_the_lookback_not_just_the_readings(store):
    """A probe that stopped answering days ago must leave visible empty axis. Scaling
    the axis to the readings instead would stretch two days of history across a 60-day
    chart and label its right edge `now`, which reports a currency the data doesn't
    have."""
    from diplomat_app.telemetryview import QuotaChart

    now = 1_785_000_000.0
    day = 86400.0
    # Two days of readings at the end of a sixty-day lookback.
    points = tuple(
        telemetry.QuotaPoint(at=now - 2 * day + i * 900, session_pct=80.0, week_pct=90.0)
        for i in range(192)
    )
    chart = QuotaChart()
    chart.set_series(points, 60.0, now)
    columns = _session_fill_columns(chart)

    assert columns, "the 5-hour window was not drawn at all"
    # 2 of 60 days is the last 3.3% of the width — allow slack for the line width and
    # antialiasing, but nothing near the left half.
    assert min(columns) > 400 * 0.9, (
        f"the fill starts at x={min(columns)} of 400 — the axis was scaled to the "
        f"readings rather than to the 60-day lookback"
    )
    assert max(columns) >= 400 * 0.98, "the newest reading is not at the right edge"


def _owed_chart(reviews: list[int], conflicts: list[int]):
    """The owed-work chart rendered 400x160, over a fortnight owing those counts.

    Rendered without ``DrawWindowBackground``, so every pixel left transparent is one
    the chart did not paint. The widget's background is whatever palette the host Qt
    hands it — light on a bare CI runner, dark on a desktop — and reading ink off it
    by brightness passes on one and not the other.
    """
    from PySide6.QtCore import QPoint, Qt
    from PySide6.QtGui import QImage, QRegion
    from PySide6.QtWidgets import QWidget

    from diplomat_app.telemetryview import PendingChart

    now = 1_785_000_000.0
    steps = len(reviews)
    chart = PendingChart()
    chart.set_series(
        tuple(telemetry.PendingPoint(at=now - (steps - i) * 900, reviews=r, conflicts=c)
              for i, (r, c) in enumerate(zip(reviews, conflicts))),
        14.0,
    )
    chart.resize(400, 160)
    image = QImage(chart.size(), QImage.Format.Format_ARGB32)
    image.fill(Qt.GlobalColor.transparent)
    chart.render(image, QPoint(), QRegion(), QWidget.RenderFlag.DrawChildren)
    return image


def _pending_fill_rows(image) -> tuple[list[int], list[int]]:
    """The y rows each owed-work series painted, as ``(reviews, fixes)``.

    Picked out by hue: reviews are pink (``#FF2D78``, red well over blue) and fixes
    blue (``#32ADE6``, blue well over red), while the card's background is near-black
    and the gridlines white, neither of which leans either way. Scanned down the
    middle of the chart, clear of the ``peak`` label in the top-left corner.
    """
    reviews, fixes = [], []
    for y in range(image.height()):
        colors = [image.pixelColor(x, y)
                  for x in range(image.width() // 3, image.width() * 2 // 3)]
        if any(c.red() > c.blue() + 50 for c in colors):
            reviews.append(y)
        if any(c.blue() > c.red() + 50 for c in colors):
            fixes.append(y)
    return reviews, fixes


def test_owed_work_stacks_rather_than_overlaying(app):
    """Both kinds of work queue for the same executors, so the bands cumulate: the
    fixes ride on top of the reviews and the top edge is the whole backlog. Drawn
    from the axis up instead, the two would cover the same pixels and a moment owing
    three reviews and one fix would read as a backlog of three."""
    reviews, fixes = _pending_fill_rows(_owed_chart([3] * 56, [1] * 56))

    assert reviews and fixes, "a series was not drawn at all"
    # Four owed at once over a plot 136 high (160, padded 8 above and 16 below), so
    # the bands meet three quarters up it. Allowed either side: the 1.8px boundary
    # stroke and its antialiasing.
    plot_top, plot_h = 8, 160 - 8 - 16
    boundary = plot_top + plot_h * (1 - 3 / 4)
    assert min(reviews) > boundary - 4, (
        f"reviews are painted up to y={min(reviews)}, above the {boundary:.0f}px "
        f"boundary — the band was drawn from the axis rather than stacked"
    )
    assert max(fixes) < boundary + 4, (
        f"fixes are painted down to y={max(fixes)}, below the {boundary:.0f}px "
        f"boundary — the band was drawn from the axis rather than off the reviews"
    )
    assert min(fixes) < plot_top + 6, (
        f"the stack tops out at y={min(fixes)}, short of the plot's top — the axis "
        f"is not the peak of what was owed at once"
    )


def test_a_range_that_never_owed_anything_claims_no_peak(app):
    """The count axis is floored at one so an empty range can still be scaled and
    drawn. The peak label reports the data, not that floor — "peak 1 owed" over a
    fortnight in which the agents kept up is a backlog that never existed."""
    def ink(image) -> int:
        """Pixels painted in the corner the peak is written in. Nothing else is drawn
        there over an empty range: the day gridlines land at the right edge and the
        date labels below the plot."""
        return sum(image.pixelColor(x, y).alpha() > 0
                   for x in range(4, 100) for y in range(0, 22))

    # Work only in the last quarter of the range, so the bands stay flat on the floor
    # under the label and the corner holds nothing but it.
    assert ink(_owed_chart([0] * 42 + [3] * 14, [0] * 42 + [1] * 14)) > 0, (
        "nothing was drawn where the peak label belongs — the check below proves "
        "nothing"
    )
    assert ink(_owed_chart([0] * 56, [0] * 56)) == 0, (
        "a range with nothing owed still labelled a peak"
    )


# MARK: - The finished-work bars


def _finished_chart(counts: list[int], *, bucket_hours: float = 4.0,
                    days: float = 1.0):
    """The finished-work chart rendered 400x140 over those bar counts.

    Rendered without ``DrawWindowBackground``, so every pixel left transparent is one
    the chart did not paint — the widget's own background is whatever palette the host
    Qt hands it, and reading ink off that by brightness passes on a dark desktop and
    not on a bare CI runner.
    """
    from PySide6.QtCore import QPoint, Qt
    from PySide6.QtGui import QImage, QRegion
    from PySide6.QtWidgets import QWidget

    from diplomat_app.telemetryview import FinishedChart

    now = 1_785_000_000.0
    width = bucket_hours * 3600
    start = now - len(counts) * width
    chart = FinishedChart()
    chart.set_series(
        tuple(telemetry.FinishedPoint(at=start + i * width, count=c)
              for i, c in enumerate(counts)),
        bucket_hours, days)
    chart.resize(400, 140)
    image = QImage(chart.size(), QImage.Format.Format_ARGB32)
    image.fill(Qt.GlobalColor.transparent)
    chart.render(image, QPoint(), QRegion(), QWidget.RenderFlag.DrawChildren)
    return image


def _bar_tops(image, bars: int) -> dict[int, int]:
    """The topmost bar pixel in each slot, keyed by slot. Picked out by hue: the bars
    are teal (green and blue far above red), while the gridlines are white and the
    labels grey, neither of which leans either way."""
    pad_l = pad_r = 4
    w = image.width() - pad_l - pad_r
    tops: dict[int, int] = {}
    for i in range(bars):
        x = int(pad_l + w * (i + 0.5) / bars)
        for y in range(image.height()):
            c = image.pixelColor(x, y)
            if c.green() > c.red() + 50 and c.blue() > c.red() + 50:
                tops[i] = y
                break
    return tops


def test_a_bar_is_as_tall_as_its_share_of_the_tallest(app):
    """The count axis is scaled to the peak, so a bucket holding half the peak's work
    is drawn half as tall. That ratio is the chart's one readable claim — a bar drawn
    from a count without it says nothing at all."""
    counts = [0, 1, 2, 0, 0, 4]
    tops = _bar_tops(_finished_chart(counts), len(counts))
    plot_top, plot_h = 18, 140 - 18 - 16
    for i, count in ((1, 1), (2, 2), (5, 4)):
        expected = plot_top + plot_h * (1 - count / 4)
        assert abs(tops[i] - expected) <= 2, (
            f"bar {i} holds {count} of a peak 4 and was drawn from y={tops[i]}, not "
            f"{expected:.0f}"
        )
    assert 0 not in tops and 3 not in tops, "a bucket nothing finished in drew a bar"


def test_a_range_in_which_nothing_finished_claims_no_peak(app):
    """The count axis is floored at one so an empty range can still be scaled and
    drawn. The peak label reports the data, not that floor — "peak 1 per 4h" over a
    day in which nothing finished is a delivery that never happened."""
    def ink(image) -> int:
        """Pixels painted in the strip the peak is written in — above the plot, so a
        bar at the peak cannot be mistaken for the label. Nothing else reaches it: the
        gridlines stop at the plot's top edge and the date labels sit below it."""
        return sum(image.pixelColor(x, y).alpha() > 0
                   for x in range(4, 140) for y in range(0, 16))

    # Work only in the last bar, so the corner holds nothing but the label.
    assert ink(_finished_chart([0, 0, 0, 0, 0, 3])) > 0, (
        "nothing was drawn where the peak label belongs — the check below proves "
        "nothing"
    )
    assert ink(_finished_chart([0] * 6)) == 0, (
        "a range in which nothing finished still labelled a peak"
    )


def test_the_bars_re_bucket_with_the_lookback(store):
    """The bar width belongs to the range, so flipping the lookback has to rebuild the
    bars themselves rather than stretch the same ones over more time."""
    from diplomat_app.telemetryview import FinishedChart

    _seed()
    view = _view(store)
    for days, bars in ((7, 42), (14, 28), (30, 30), (60, 30)):
        view._set_days(days)
        chart = view.findChild(FinishedChart)
        assert len(chart._points) == bars, f"{days}d drew {len(chart._points)} bars"
        assert sum(p.count for p in chart._points) == 8, (
            "the seeded tasks finished within the hour, so every lookback reaches "
            "all of them"
        )


def test_the_card_names_the_slice_of_time_a_bar_counts(store):
    """A bar chart whose bar width is not stated is a shape, not a measurement — and
    this one's width changes under the reader as they flip the lookback."""
    _seed()
    view = _view(store)
    view._set_days(14)
    assert any("one bar per 12h" in t for t in _labels(view))
    view._set_days(60)
    assert any("one bar per 48h" in t for t in _labels(view))


# MARK: - The quota chart's gaps


def _quota_runs(readings: list[float | None],
                step: float = telemetry.SAMPLE_INTERVAL_SECS):
    """The runs ``QuotaChart`` draws the 5-hour series as, over readings taken
    ``step`` apart with ``None`` where the probe could not answer."""
    now = 1_785_000_000.0
    points = tuple(
        telemetry.QuotaPoint(at=now - (len(readings) - i) * step,
                             session_pct=v, week_pct=v)
        for i, v in enumerate(readings)
    )
    return telemetry.quota_runs(points, lambda p: p.session_pct)


def test_a_short_silence_is_drawn_through_rather_than_cut():
    """The usage endpoint is one per-account bucket shared with every Claude Code
    session on the machine, so a refused attempt here and there is routine. Cutting at
    each one turned a fortnight of readings into a scatter of specks."""
    assert len(_quota_runs([80.0, 70.0, None, 60.0, 50.0])) == 1


def test_a_long_silence_still_breaks_the_line():
    """The other half: joining across a probe that was down for hours would draw a
    slope nobody measured."""
    runs = _quota_runs([80.0, 70.0] + [None] * 8 + [60.0, 50.0])
    assert [len(r) for r in runs] == [2, 2]


@pytest.mark.parametrize("step", [905.0, 1052.0, 1200.0])
def test_the_line_survives_exactly_the_missed_samples_the_model_names(step):
    """``quotaFreshSamples`` counts missed samples, not seconds: a sample lands a few
    seconds late once its probe returns, ~150 s more when a refused probe insists, and
    a third of an interval late on a ledger paced off a 5-minute timer."""
    n = int(telemetry.model()["quotaFreshSamples"])
    runs = [len(r) for r in _quota_runs([80.0] + [None] * n + [60.0], step)]
    assert runs == [2]
    runs = [len(r) for r in _quota_runs([80.0] + [None] * (n + 1) + [60.0], step)]
    assert runs == [1, 1]


@pytest.mark.parametrize("before", [[], [None]])
def test_samples_the_ledger_never_took_count_as_missed(before):
    """An applet that was not running wrote nothing, so a silence counts a missed
    sample for each whole interval past the next sample's own — after a reading or
    after a sample that could not answer alike."""
    n = int(telemetry.model()["quotaFreshSamples"])
    step = telemetry.SAMPLE_INTERVAL_SECS

    def runs(silence):
        values = [80.0] + before + [60.0]
        ats = [i * step for i in range(len(values) - 1)]
        ats.append(ats[-1] + (silence - len(before)) * step)
        points = tuple(telemetry.QuotaPoint(at=at, session_pct=None, week_pct=v)
                       for at, v in zip(ats, values))
        return [len(r) for r in telemetry.quota_runs(points, lambda p: p.week_pct)]

    assert runs(n + 1.9) == [2]
    assert runs(n + 2.1) == [1, 1]


def test_a_reading_alone_between_two_silences_is_still_a_reading():
    """It is a measurement the probe did return, and the card counts it in "N of M
    missing". Dropping it made the chart disagree with its own caption."""
    assert [len(r) for r in _quota_runs([None] * 8 + [42.0] + [None] * 8)] == [1]


def test_the_telemetry_doc_gives_the_silence_the_line_is_drawn_through():
    doc = Path(__file__).resolve().parents[4] / "docs" / "telemetry.md"
    prose = " ".join(doc.read_text(encoding="utf-8").split())
    n = int(telemetry.model()["quotaFreshSamples"])
    assert re.findall(r"drawn through a silence of up to (\S+) missed samples",
                      prose) == [str(n)]


def _quota_chart(readings: list[float | None]):
    """The quota chart rendered 400x120 over a fortnight of those readings, on a
    transparent ground so every painted pixel is one the chart put there."""
    from PySide6.QtCore import QPoint, Qt
    from PySide6.QtGui import QImage, QRegion
    from PySide6.QtWidgets import QWidget

    from diplomat_app.telemetryview import QuotaChart

    now = 1_785_000_000.0
    step = telemetry.SAMPLE_INTERVAL_SECS
    chart = QuotaChart()
    chart.set_series(
        tuple(telemetry.QuotaPoint(at=now - (len(readings) - i) * step,
                                   session_pct=v, week_pct=v)
              for i, v in enumerate(readings)),
        14.0, now,
    )
    chart.resize(400, 120)
    image = QImage(chart.size(), QImage.Format.Format_ARGB32)
    image.fill(Qt.GlobalColor.transparent)
    chart.render(image, QPoint(), QRegion(), QWidget.RenderFlag.DrawChildren)
    return image


def test_a_lone_reading_is_painted_and_not_a_zero_width_nothing(app):
    """A fortnight of readings is 1300 samples across 400 pixels, so a run of one —
    or of a few minutes — is narrower than a pixel. Drawn as a polygon between its own
    two edges it covers nothing at all, however honestly it was measured."""
    def series_ink(image) -> int:
        """Pixels the two series painted. The band is the top of the plot, right of
        the "100%" caption and above both the half-way rule and the date labels, so
        nothing but a reading near the ceiling can put ink in it."""
        return sum(image.pixelColor(x, y).alpha() > 0
                   for x in range(60, 396) for y in range(8, 40))

    assert series_ink(_quota_chart([None] * 8 + [95.0] + [None] * 8)) > 0, (
        "a lone reading painted nothing"
    )
    assert series_ink(_quota_chart([None] * 17)) == 0, (
        "ink appeared with no reading at all — the check above proves nothing"
    )


def _quota_chart_with_spans(spans):
    """The quota chart rendered 400x120 over a fortnight with two flat readings (so it
    draws at all) and `spans` as its task-lifespan overlay. Each span carries its own
    weekly-quota heights, so the readings only make the chart draw — they do not place
    the dots."""
    from PySide6.QtCore import QPoint, Qt
    from PySide6.QtGui import QImage, QRegion
    from PySide6.QtWidgets import QWidget

    from diplomat_app.telemetryview import QuotaChart

    now = 1_785_000_000.0
    step = telemetry.SAMPLE_INTERVAL_SECS
    chart = QuotaChart()
    chart.set_series(
        (telemetry.QuotaPoint(at=now - 2 * step, session_pct=80.0, week_pct=80.0),
         telemetry.QuotaPoint(at=now - step, session_pct=80.0, week_pct=80.0)),
        14.0, now, tuple(spans),
    )
    chart.resize(400, 120)
    image = QImage(chart.size(), QImage.Format.Format_ARGB32)
    image.fill(Qt.GlobalColor.transparent)
    chart.render(image, QPoint(), QRegion(), QWidget.RenderFlag.DrawChildren)
    return image


def _band_has(image, pred, y0, y1) -> bool:
    """Whether any pixel in the horizontal band ``[y0, y1)`` matches ``pred``."""
    return any(pred(image.pixelColor(x, y))
               for x in range(4, 396) for y in range(y0, y1))


def _green(c) -> bool:
    return c.alpha() > 0 and c.green() > 150 and c.red() < 120


def _red(c) -> bool:
    return c.alpha() > 0 and c.red() > 180 and c.green() < 110 and c.blue() < 110


def test_task_markers_sit_on_the_weekly_line(app):
    """Each marker sits at its instant's weekly-quota height, not on a floor lane: a
    dot given 90% paints near the top, one given 40% low, and the lane the overlay
    would fall back to stays clear. A finished task is a green start and a red finish;
    an unfinished one (``done`` None) is the green start alone — no finish, no line."""
    now = 1_785_000_000.0
    day = 86_400.0
    green, red = _green, _red

    # 400x120 → pad_t 8, h 96, so y_of(pct) = 8 + 96 * (1 - pct/100): 90% → y≈18,
    # 40% → y≈66. The floor lane the overlay drops to without a reading is ≈ y 101.
    top, low, floor = (13, 23), (61, 71), (96, 108)

    finished = _quota_chart_with_spans([
        telemetry.TaskSpan(started=now - 8 * day, done=now - 4 * day,
                           started_pct=90.0, done_pct=40.0)])
    assert _band_has(finished, green, *top), "start dot not on the line at 90%"
    assert _band_has(finished, red, *low), "finish dot not on the line at 40%"
    assert not _band_has(finished, green, *floor), (
        "a marker painted the floor lane — a placed dot must ride the weekly line"
    )

    unfinished = _quota_chart_with_spans([
        telemetry.TaskSpan(started=now - 8 * day, done=None,
                           started_pct=90.0, done_pct=None)])
    assert _band_has(unfinished, green, *top), "unfinished start dot not on the line"
    assert not _band_has(unfinished, red, *low), (
        "an unfinished task painted a finish dot — done=None must be a lone start"
    )


def test_a_run_too_short_to_part_its_dots_shows_its_finish(app):
    """Ten minutes is under a pixel of a fortnight's axis, so both dots land on one
    spot; the finish dot is the one left showing, or the task reads as still
    running."""
    now = 1_785_000_000.0
    start = now - 8 * 86_400.0
    short = _quota_chart_with_spans([
        telemetry.TaskSpan(started=start, done=start + 600,
                           started_pct=90.0, done_pct=90.0)])
    assert _band_has(short, _red, 13, 23), "a finished task's red dot is hidden"


def test_both_split_bars_name_the_token_split_for_the_repo_not_diplomat():
    """The split is by each turn's cwd (tokenShare's ``_comment``), so it cannot be
    credited to Diplomat."""
    from diplomat_app.telemetryview import SplitBar

    swift = (Path(__file__).resolve().parents[3] / "diplomat-ui" / "Sources" / "DiplomatUI"
             / "Components.swift").read_text(encoding="utf-8")
    swift_doc = re.search(r"((?:^///.*\n)+)public struct SplitBar\b", swift, re.M)[1]
    for doc in (swift_doc.replace("///", ""), SplitBar.__doc__):
        named = re.search(r"Telemetry(?: screen)?'s (.+?) share of (?:the|this) "
                          r"machine's tokens", " ".join(doc.split()))
        assert named and named[1] == "repo", doc
