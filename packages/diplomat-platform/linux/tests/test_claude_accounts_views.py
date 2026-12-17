"""The Claude Code accounts on screen: Settings' editor on the Agents page, what its
rows say the probe read, and the Telemetry screen's line per account."""

from __future__ import annotations

import re
import time
from pathlib import Path

import pytest

from diplomat_runtime import appconfig, claudeaccounts, quota
from diplomat_app.settingsbind import BAD, NORMAL, WARN
from diplomat_app.settingscustom import account_status, ink
from diplomat_app.settingsview import SettingsView
from diplomat_app.store import Store

pytest.importorskip("PySide6")


@pytest.fixture
def app():
    from PySide6.QtWidgets import QApplication

    return QApplication.instance() or QApplication([])


@pytest.fixture
def home(tmp_path, monkeypatch) -> Path:
    home = tmp_path / "home"
    for d in (".claude", ".claude-work"):
        (home / d).mkdir(parents=True)
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("DIPLOMAT_CLAUDE_DIR", str(home / ".claude"))
    monkeypatch.setattr(quota.sys, "platform", "linux")
    return home


@pytest.fixture
def make_view(app, home, monkeypatch):
    """The Settings screen, open on its Agents page."""
    monkeypatch.setattr(Store, "refresh_allocator_install_async", lambda self: None)
    monkeypatch.setattr(Store, "refresh_update_status_async", lambda self: None)
    built: list[tuple[Store, SettingsView]] = []

    def build() -> SettingsView:
        store = Store()
        view = SettingsView(store)
        view.select("agents")
        built.append((store, view))
        return view

    yield build
    for store, view in built:
        store.wait_for_background()
        view.deleteLater()


def _stored() -> list[dict]:
    return appconfig.claude_accounts()


def _editor(view: SettingsView):
    return view.row("claudeAccounts").editor


def _statuses(view: SettingsView) -> list[tuple[str, str]]:
    """Each account line's status and its tone, or its colour when that is no tone's."""
    from PySide6.QtGui import QColor, QPalette
    from PySide6.QtWidgets import QLabel

    def color(label: QLabel) -> str:
        return label.palette().color(QPalette.ColorGroup.Active,
                                     QPalette.ColorRole.WindowText).name(
            QColor.NameFormat.HexArgb)

    fresh = QLabel()
    tones = {ink(fresh, t).name(QColor.NameFormat.HexArgb): t for t in (NORMAL, WARN, BAD)}
    return [(label.text(), tones.get(color(label), color(label)))
            for label, _id, _problem in _editor(view)._lines]


def _lines(view: SettingsView) -> list:
    """The editor's account lines, top to bottom."""
    listed = _editor(view)._list
    return [listed.itemAt(i).widget() for i in range(listed.count())]


def _click(host, name: str) -> None:
    from PySide6.QtWidgets import QAbstractButton

    (button,) = [b for b in host.findChildren(QAbstractButton)
                 if name in (b.accessibleName(), b.text())]
    button.click()


def _pick(view: SettingsView, row_id: str, value: str) -> None:
    """Click ``value``'s segment of ``row_id``'s picker."""
    picker = view.row(row_id).input
    picker._group.button(picker._keys.index(value)).click()


# MARK: - The status line


def test_a_reading_says_what_is_left_and_when_it_resets():
    now = 1_800_000_000.0
    assert account_status(claudeaccounts.Reading(0.62, now + 14 * 3600 - 60), now) == \
        "62% left · resets in 14h"
    assert account_status(claudeaccounts.Reading(0.385, None), now) == "38% left"
    assert account_status(claudeaccounts.Reading(0.0, now + 600), now) == \
        "0% left · resets in 1h"
    assert account_status(claudeaccounts.Reading(0.385, now + 48 * 3600), now) == \
        "38% left · resets in 48h"
    assert account_status(claudeaccounts.Reading(0.385, now + 100.5 * 3600), now) == \
        "38% left · resets in 4d"
    assert account_status(None, now) == "no reading"


# MARK: - The editor


def test_none_listed_is_the_default_directory_and_no_strategy(make_view):
    view = make_view()

    assert view.row("claudeAccounts").isVisibleTo(view)
    assert _lines(view) == []
    assert not view.row("claudeAccountStrategy").isVisibleTo(view)


def test_the_editor_belongs_to_claude_code_alone(make_view):
    appconfig.set_value(appconfig.AGENT_RUNNER, "hermes")
    view = make_view()
    assert not view.row("claudeAccounts").isVisibleTo(view)

    _pick(view, "agentRunner", "claude")

    assert appconfig.get(appconfig.AGENT_RUNNER) == "claude"
    assert view.row("claudeAccounts").isVisibleTo(view)


def test_the_first_account_added_joins_the_default_one(make_view, home, monkeypatch):
    view = make_view()
    work = str(home / ".claude-work")
    monkeypatch.setattr(view, "pick_account_dir", lambda *_: work)

    _click(_editor(view), "Add…")

    assert _stored() == [{"name": "", "dir": "~/.claude"}, {"name": "", "dir": work}]
    assert len(_lines(view)) == 2
    assert view.row("claudeAccountStrategy").isVisibleTo(view)

    _click(_editor(view), "Add…")   # the same directory again
    assert len(_stored()) == 2


def test_rows_rename_reorder_and_remove(make_view, home):
    work = str(home / ".claude-work")
    appconfig.set_claude_accounts([{"name": "Personal", "dir": "~/.claude"},
                                   {"name": "", "dir": work}])
    view = make_view()
    from PySide6.QtWidgets import QLineEdit

    names = [line.findChild(QLineEdit) for line in _lines(view)]
    assert [n.text() for n in names] == ["Personal", ""]
    assert names[1].placeholderText() == ".claude-work"
    names[1].setText(" Work ")
    names[1].editingFinished.emit()
    assert _stored()[1] == {"name": "Work", "dir": work}

    _click(_lines(view)[1], f"Move up: {work}")
    assert [e["name"] for e in _stored()] == ["Work", "Personal"]

    _click(_lines(view)[0], f"Stop using this account: {work}")
    assert _stored() == [{"name": "Personal", "dir": "~/.claude"}]
    assert not view.row("claudeAccountStrategy").isVisibleTo(view)


def test_the_strategy_is_stored_where_the_gate_reads_it(make_view, home):
    appconfig.set_claude_accounts([{"name": "", "dir": "~/.claude"},
                                   {"name": "", "dir": str(home / ".claude-work")}])
    view = make_view()
    assert view.row("claudeAccountStrategy").input.value() == claudeaccounts.RESET

    _pick(view, "claudeAccountStrategy", claudeaccounts.ORDERED)

    assert claudeaccounts.strategy() == claudeaccounts.ORDERED


def test_each_row_shows_its_own_accounts_reading(make_view, home):
    work = str(home / ".claude-work")
    (home / ".claude-other").mkdir()
    appconfig.set_claude_accounts([{"name": "", "dir": "~/.claude"},
                                   {"name": "", "dir": work},
                                   {"name": "", "dir": str(home / ".claude-other")},
                                   {"name": "", "dir": str(home / ".claude-gone")}])
    view = make_view()

    _editor(view)._on_readings({work: claudeaccounts.Reading(0.5, time.time() + 7200)},
                               {"", work}, None)

    assert _statuses(view) == [("no reading", NORMAL), ("50% left · resets in 2h", NORMAL),
                               ("Not signed in", WARN), ("Folder not found", WARN)]


def test_a_line_that_warned_reads_plain_once_its_account_signs_in(make_view, home):
    work = str(home / ".claude-work")
    appconfig.set_claude_accounts([{"name": "", "dir": "~/.claude"},
                                   {"name": "", "dir": work}])
    view = make_view()
    _editor(view)._on_readings({}, {""}, None)
    assert _statuses(view) == [("no reading", NORMAL), ("Not signed in", WARN)]

    _editor(view)._on_readings({work: claudeaccounts.Reading(0.5, None)}, {"", work}, None)

    assert _statuses(view) == [("no reading", NORMAL), ("50% left", NORMAL)]


def test_the_rows_learn_who_is_signed_in_from_the_credentials(make_view, home):
    (home / ".claude-work" / ".credentials.json").write_text(
        '{"claudeAiOauth": {"accessToken": "oat-work"}}')
    (home / ".claude-work" / ".claude.json").write_text('{"hasCompletedOnboarding": true}')
    appconfig.set_claude_accounts([{"name": "", "dir": "~/.claude"},
                                   {"name": "", "dir": str(home / ".claude-work")}])
    view = make_view()
    view.store.wait_for_background()
    from PySide6.QtWidgets import QApplication

    QApplication.processEvents()

    assert _statuses(view) == [("Not signed in", WARN), ("no reading", NORMAL)]

# MARK: - The Telemetry screen


@pytest.fixture
def store(app):
    s = Store()
    s.me = "latekvo"
    s.has_loaded = True
    return s


def _ledger(home: Path, *, accounts: bool) -> list[str]:
    """Two days of samples for the default account and ``~/.claude-work``, the latter
    read from the second day on, with one task on each. Their ids."""
    from diplomat_runtime import telemetry

    ids = ["", str(home / ".claude-work")]
    now = time.time()
    for k in range(48):
        at = now - 2 * 86400 + k * 3600
        entries = [{"id": "", "weekLeft": 0.9 - k * 0.01, "resetsAt": now + 86400,
                    "tokens": 1000.0 * k}]
        if k >= 24:
            entries.append({"id": ids[1], "weekLeft": 0.6 - (k - 24) * 0.005,
                            "resetsAt": None, "tokens": 500.0 * k})
        sample = {"at": at, "ev": "sample", "weekLeft": entries[0]["weekLeft"],
                  "repoTokens": 600.0 * k, "otherTokens": 400.0 * k}
        if accounts:
            sample["accounts"] = entries
        telemetry.append(sample)
    for n, acc in enumerate(ids):
        key = f"review:o/r#{n}@sha"
        started = {"at": now - 3600 * (3 + n), "ev": "started", "key": key, "attempt": 1}
        if accounts:
            started["account"] = acc
        telemetry.append(started)
        telemetry.append({"at": now - 3600 * (2 + n), "ev": "done", "key": key,
                          "tokens": 40_000.0})
    telemetry._reset_cache()
    return ids


def _quota_card(view):
    from PySide6.QtWidgets import QLabel

    from diplomat_app.telemetryview import QuotaChart

    labels = [lbl.text() for lbl in view.quota_host.findChildren(QLabel)]
    (chart,) = view.quota_host.findChildren(QuotaChart)
    return labels, chart


def test_each_account_is_its_own_line_named_in_the_key(store, home):
    from diplomat_app.telemetryview import TelemetryView, account_tint

    appconfig.set_claude_accounts([{"name": "Personal", "dir": "~/.claude"},
                                   {"name": "Work", "dir": str(home / ".claude-work")}])
    _ledger(home, accounts=True)

    labels, chart = _quota_card(TelemetryView(store))

    assert [color for color, _points in chart._lines] == [account_tint(0), account_tint(1)]
    assert [len(points) for _color, points in chart._lines] == [48, 24]
    assert "◼ Personal 43.0%" in labels and "◼ Work 48.5%" in labels
    headline = next(t for t in labels if "<span" in t)
    assert re.findall(r'color: (#\w+)">([^<]+)<', headline) == [
        (account_tint(0), "43.0%"), (account_tint(1), "48.5%")]
    # Each task's markers ride its own account's line: the second, on the first's,
    # would sit at 46.0%.
    assert [round(sp.started_pct, 1) for sp in chart._spans] == [45.0, 50.0]


def test_one_account_draws_the_chart_it_always_did(store, home):
    from diplomat_app.telemetryview import TelemetryView

    _ledger(home, accounts=False)

    labels, chart = _quota_card(TelemetryView(store))

    assert chart._lines == ()
    assert "◼ 7-day 43.0%" in labels and "43.0%" in labels
    assert not any("<span" in t for t in labels)


def test_the_lines_take_the_weeks_tint_first_then_the_models_colours_cycled():
    from diplomat_runtime import core
    from diplomat_app.telemetryview import _tint, account_tint

    colors = core.telemetry()["accountColors"]
    tints = [account_tint(i) for i in range(len(colors) + 2)]
    assert tints == [_tint("quotaWeek"), *colors, colors[0]]


def test_a_line_is_named_by_the_list_else_by_its_directory(home):
    from diplomat_app.telemetryview import account_name

    listed = claudeaccounts.parse([{"name": "Work", "dir": str(home / ".claude-work")}])
    assert account_name(str(home / ".claude-work"), listed) == "Work"
    assert account_name("/old/.claude-gmail", listed) == ".claude-gmail"
    assert account_name("", listed) == "Claude Code"
    assert account_name("", claudeaccounts.parse([{"name": "Me", "dir": "~/.claude"}])) == "Me"