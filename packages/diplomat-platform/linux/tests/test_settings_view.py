"""The Settings screen: drawn from settings.json, bound to the Store by settingsbind.

A switch that stops writing through is loud - the knob springs back. A *number* that
stops writing through is silent: the slider sits where you dragged it, the setting keeps
its old value, and the only symptom is behaviour you can't explain. So each control's
two directions are pinned here - the store's value reaching the control, and the
control's reaching the store - along with the registry that ties the two together.
"""

from __future__ import annotations

import errno
import inspect
import json
import time

import pytest

from diplomat_app import settingsbind as bind
from diplomat_app import settingscustom, settingsdata
from diplomat_app.settingsbind import BAD, NORMAL, WARN
from diplomat_app.settingsview import ResultRow, SettingsView, Slider
from diplomat_app.store import Store
from diplomat_app.widgets import SegmentedControl
from diplomat_runtime import autofix, comms, core, review

pytest.importorskip("PySide6")
from PySide6.QtCore import Qt  # noqa: E402
from PySide6.QtWidgets import QApplication  # noqa: E402


@pytest.fixture
def app():
    from PySide6.QtWidgets import QApplication

    return QApplication.instance() or QApplication([])


@pytest.fixture
def make_view(app, monkeypatch):
    # Opening the real screen otherwise shells the allocator installer and starts
    # an update check; neither belongs in a test about one slider.
    monkeypatch.setattr(Store, "refresh_allocator_install_async", lambda self: None)
    monkeypatch.setattr(Store, "refresh_update_status_async", lambda self: None)
    built: list[SettingsView] = []

    def build(**settings) -> SettingsView:
        store = Store()
        store.auto_task_limit = 3
        for key, value in settings.items():
            setattr(store, key, value)
        view = SettingsView(store)
        built.append(view)
        return view

    yield build
    for view in built:
        view.deleteLater()


@pytest.fixture
def view(make_view):
    return make_view()


def _pipeline_view(make_view, monkeypatch, **settings):
    synced: list[bool] = []
    monkeypatch.setattr(Store, "run_pipeline_sync_async",
                        lambda self: synced.append(self.pipeline_enabled))
    monkeypatch.setattr(Store, "run_autofix_poll_async", lambda self: None)
    return make_view(**settings), synced


@pytest.fixture(autouse=True)
def no_kicks(monkeypatch):
    """A write starts no poll or sync, and the runner's CLI is looked for afresh; a test
    that counts kicks records its own."""
    for name in ("run_autofix_poll_async", "run_pipeline_sync_async", "run_comms_poll_async",
                 "run_apiwatch_poll_async", "refresh_startup_async"):
        monkeypatch.setattr(Store, name, lambda self, *a, **k: None)
    bind.forget_probes()
    yield
    bind.forget_probes()


# MARK: helpers


def _rows() -> list[settingsdata.Row]:
    return [r for p in settingsdata.pages() for r in p.rows()]


_PAGE_OF = {r.id: p.id for p in settingsdata.pages() for r in p.rows()}
_PAGE_IDS = [p.id for p in settingsdata.pages()]


def _on(make_view, row_id: str, **settings):
    """A screen open on ``row_id``'s page, and that row."""
    view = make_view(**settings)
    view.select(_PAGE_OF[row_id])
    return view, view.row(row_id)


def _sidebar(view) -> list[str]:
    """The page ids the sidebar lists."""
    items = (view.sidebar.item(i) for i in range(view.sidebar.count()))
    return [i.data(Qt.ItemDataRole.UserRole) for i in items if not i.isHidden()]


def _widgets(layout) -> list:
    return [layout.itemAt(i).widget() for i in range(layout.count())]


def _find(widget, *types) -> list:
    return [w for t in types for w in widget.findChildren(t)]


def _result_blocks(view) -> tuple[str, list[tuple[str, list[ResultRow]]]]:
    """The search's blurb, and each page it lists with its result rows."""
    header, *blocks = [w for w in _widgets(view._results) if w is not None]
    blurb = header.layout().itemAt(1).widget().text()
    return blurb, [(b.layout().itemAt(0).widget().text(),
                    [w for w in _widgets(b.layout().itemAt(1).widget().layout())
                     if isinstance(w, ResultRow)]) for b in blocks]


def _value(result: ResultRow) -> str:
    line = result.layout()
    return line.itemAt(1).widget().text() if line.count() == 3 else ""


def _snippet(result: ResultRow) -> str:
    text = result.layout().itemAt(0).layout()
    return text.itemAt(1).widget().text() if text.count() > 1 else ""


def _results(view) -> tuple[str, list[tuple[str, list[tuple[str, str]]]]]:
    """The search's blurb, and each page it lists with its matches' titles and values."""
    blurb, blocks = _result_blocks(view)
    return blurb, [(page, [(r.accessibleName(), _value(r)) for r in rows])
                   for page, rows in blocks]


def _line(row) -> tuple[str, str] | None:
    """A row's status line as drawn, or None."""
    status = row.status_line
    return None if status.isHidden() else (status.text(), status.tone)


def _shown(view) -> None:
    view.resize(900, 640)
    view.show()
    QApplication.processEvents()


# MARK: the registry


def _texts(value, key: str = ""):
    """Every text under a row's spec but its slider format."""
    if isinstance(value, str) and key != "format":
        yield value
    elif isinstance(value, dict):
        for k, v in value.items():
            yield from _texts(v, k)
    elif isinstance(value, list):
        for v in value:
            yield from _texts(v, key)


def _registry_problems() -> list[str]:
    pages = settingsdata.pages()
    rows = _rows()
    customs = {r.custom for r in rows if r.control == "custom"}
    row_ids = {r.id for r in rows if r.control != "custom"}
    ids = {i for r in rows for i in (r.id, *(item for item, _ in r.items))}
    problems = []
    for r in rows:
        written = ([item for item, _ in r.items] if r.control == "checks"
                   else [] if r.control == "custom" else [r.id])
        for setting_id in written:
            name = settingsdata.attr(setting_id)
            prop = inspect.getattr_static(Store, name, None)
            if setting_id not in bind.WRITERS and not (isinstance(prop, property) and prop.fset):
                problems.append(f"{setting_id}: no Store property with a setter named {name}")
        source = r.spec.get("optionsFrom")
        if source is not None and source not in bind.OPTIONS_FROM:
            problems.append(f"{r.id}: optionsFrom {source!r} is not in OPTIONS_FROM")
        fmt = r.spec.get("format", "{n}")
        if r.control == "slider" and fmt not in settingsdata.FORMATS and "{n}" not in fmt:
            problems.append(f"{r.id}: format {fmt!r} is no FORMATS entry nor holds {{n}}")
        problems += [f"{r.id}: action {a!r} is not in ACTIONS"
                     for a, _label in r.actions if a not in bind.ACTIONS]
        problems += [f"{r.id}: token {{{t}}} is not in TOKENS"
                     for text in _texts(r.spec) for t in sorted(settingsdata.tokens(text))
                     if t not in bind.TOKENS]
    for page in pages:
        texts = [page.title, page.blurb, *(t for b in page.blocks for t in (b.title, b.footer))]
        problems += [f"page {page.id}: token {{{t}}} is not in TOKENS"
                     for text in texts for t in sorted(settingsdata.tokens(text))
                     if t not in bind.TOKENS]
    problems += [f"custom {c!r} is not in EDITORS"
                 for c in sorted(customs - set(settingscustom.EDITORS))]
    problems += [f"EDITORS[{c!r}] is no row's custom"
                 for c in sorted(set(settingscustom.EDITORS) - customs)]
    for name, registry in (("KICKS", bind.KICKS), ("SHOW", bind.SHOW), ("ENABLE", bind.ENABLE),
                           ("WRITERS", bind.WRITERS),
                           ("ATTR_OVERRIDES", settingsdata.ATTR_OVERRIDES)):
        problems += [f"{name}[{k!r}] names no id in settings.json"
                     for k in sorted(set(registry) - ids)]
    for k in sorted(set(bind.STATUS) - row_ids):
        problems.append(f"STATUS[{k!r}] names a custom row, whose status is its editor's"
                        if k in ids else f"STATUS[{k!r}] names no row in settings.json")
    problems += [f"PAGE_STATE[{k!r}] names no page"
                 for k in sorted(set(bind.PAGE_STATE) - {p.id for p in pages})]
    return problems


def test_every_id_in_settings_json_binds_and_every_registry_key_names_one():
    problems = _registry_problems()
    assert not problems, "settings.json and the registry disagree:\n" + "\n".join(problems)


def test_an_id_names_its_store_attribute_in_snake_case_but_where_an_acronym_is_one_word():
    assert settingsdata.ATTR_OVERRIDES == {
        "prAutofixCI": "pr_autofix_ci",
        "pipelinePRModel": "pipeline_pr_model",
        "pipelineMirrorGitHub": "pipeline_mirror_github",
        "pipelineMirrorGitLab": "pipeline_mirror_gitlab",
        "minFreeDiskGiB": "min_free_disk_gib",
    }
    assert {i: settingsdata.attr(i) for i in (
        "autoTaskLimit", "networkMaximumAcceptedH", "commsKeywordsRaw", "prAutofixCI",
        "pipelineMirrorLinear", "minFreeDiskGiB")} == {
        "autoTaskLimit": "auto_task_limit",
        "networkMaximumAcceptedH": "network_maximum_accepted_h",
        "commsKeywordsRaw": "comms_keywords_raw",
        "prAutofixCI": "pr_autofix_ci",
        "pipelineMirrorLinear": "pipeline_mirror_linear",
        "minFreeDiskGiB": "min_free_disk_gib",
    }


# MARK: ranges and defaults


_RANGED = [r for r in _rows() if r.control in ("slider", "number")]
_CHOICES = [r for r in _rows() if r.control in ("menu", "segmented")]


@pytest.mark.parametrize("row", _RANGED, ids=lambda r: r.id)
def test_a_ranged_control_spans_exactly_what_the_store_keeps(view, row):
    """A range wider than the Store's clamp offers a number the store silently changes;
    a narrower one hides values it holds."""
    lo, hi = row.spec["range"]
    name = settingsdata.attr(row.id)
    for below in (lo - 1, lo - 10**6):
        setattr(view.store, name, below)
        assert getattr(view.store, name) == lo
    for above in (hi + 1, hi + 10**6):
        setattr(view.store, name, above)
        assert getattr(view.store, name) == hi
    control = view.row(row.id).input
    assert (control.minimum(), control.maximum()) == (lo, hi)


@pytest.mark.parametrize("row", _CHOICES, ids=lambda r: r.id)
def test_a_choice_opens_on_its_default_among_its_options(make_view, row, tmp_path):
    # Two accounts, so the account strategy is drawn too.
    two = [{"name": "", "dir": str(tmp_path / d)} for d in "ab"]
    view, shown = _on(make_view, row.id, claude_accounts=two)
    assert shown.shown()
    default = bind.read(view.store, row.id)
    values = [value for value, _label, _on in bind.options(view.store, row)]
    assert default in values
    control = shown.input
    if isinstance(control, SegmentedControl):
        assert control.value() == default
    else:
        assert control.currentIndex() == values.index(default)


# MARK: the automatic-task cap


def test_the_slider_opens_on_the_stored_cap(make_view):
    _view, row = _on(make_view, "autoTaskLimit")
    assert isinstance(row.input, Slider)
    assert row.input.value() == 3
    assert row.input.label.text() == "3 at a time"


def test_moving_the_slider_writes_the_cap_through(make_view):
    view, row = _on(make_view, "autoTaskLimit")
    row.input.slider.setValue(4)
    assert view.store.auto_task_limit == 5


def test_the_slider_cannot_offer_a_cap_the_gate_would_clamp(view):
    slider = view.row("autoTaskLimit").input
    assert slider.minimum() == autofix.MIN_AUTO_TASK_LIMIT
    assert slider.maximum() == autofix.MAX_AUTO_TASK_LIMIT
    slider.set_value(999)
    assert slider.value() == autofix.MAX_AUTO_TASK_LIMIT


def test_the_cap_reads_back_beside_the_slider_and_in_the_pages_state(make_view):
    view, row = _on(make_view, "autoTaskLimit")
    row.input.slider.setValue(3)
    assert row.input.label.text() == "4 at a time"
    state = view.page_views["work"].state
    assert (state.text(), state.tone) == ("No poll yet · at most 4 at a time", WARN)


# MARK: budget


def test_the_budget_floor_reads_as_a_whole_percentage_and_writes_through(make_view):
    view, row = _on(make_view, "autoBudgetFloorPct")
    assert row.input.label.text() == "20%"
    row.input.slider.setValue(5)
    assert view.store.auto_budget_floor_pct == 25.0
    assert row.input.label.text() == "25%"


def test_a_floor_between_two_steps_reads_as_stored(make_view):
    """A hand-edited config may hold one; the knob takes the nearest step."""
    from diplomat_runtime import appconfig

    appconfig.set_float(appconfig.AUTO_BUDGET_FLOOR_PCT, 22.5)
    _view, row = _on(make_view, "autoBudgetFloorPct")
    assert (row.input.label.text(), row.input.value()) == ("22.5%", 20)


def test_the_budget_reserve_reads_as_money_and_persists(make_view):
    """In the shared config, which the runtime's budget gate reads with no Qt."""
    from diplomat_runtime import appconfig

    _view, row = _on(make_view, "autoBudgetReserveUsd")
    row.input.slider.setValue(5)
    assert row.input.label.text() == "$5"
    assert appconfig.auto_budget_reserve_usd() == 5.0


# MARK: stalled agents


def test_the_run_deadline_switch_opens_on_the_stored_value_and_writes_through(make_view):
    """Its length is the menu under it, live only while the switch is on."""
    from diplomat_runtime import appconfig

    view, row = _on(make_view, "runDeadlineEnabled")
    switch, after = row.input, view.row("runDeadlineHours")
    assert switch.accessibleName() == "Give up on an automatic task"
    assert switch.isChecked() is True
    assert after.isEnabled()

    switch.setChecked(False)
    assert appconfig.run_deadline() is None
    assert not after.isEnabled()
    switch.setChecked(True)
    assert appconfig.run_deadline() == 4 * 3600
    assert after.isEnabled()

    after.input.setCurrentIndex(after.input.findText("8 hours"))
    assert appconfig.run_deadline() == 8 * 3600


def test_the_run_deadline_switch_opens_off_when_it_was_turned_off(make_view):
    """The half a screen built at the default cannot show."""
    from diplomat_runtime import appconfig

    appconfig.set_bool(appconfig.RUN_DEADLINE, False)
    view, row = _on(make_view, "runDeadlineEnabled")
    assert row.input.isChecked() is False
    assert not view.row("runDeadlineHours").isEnabled()


def test_the_run_deadline_stays_live_with_the_api_watch_off(make_view):
    """The watcher and the deadline are separate backstops: off, the watcher takes only
    its own message with it."""
    view, row = _on(make_view, "runDeadlineEnabled", api_watch_enabled=False)
    assert not view.row("apiWatchMessage").isEnabled()
    assert row.isEnabled() and row.input.isChecked()
    assert view.row("runDeadlineHours").isEnabled()
    assert _line(view.row("apiWatchEnabled")) is None


def test_the_api_watch_line_counts_its_continues_even_while_it_is_off(make_view):
    view, row = _on(make_view, "apiWatchEnabled", api_watch_enabled=False)
    assert _line(row) is None
    view.store.api_watch_continues = 3
    view.store.apiwatch_changed.emit()
    assert _line(row) == ("3 continued so far", NORMAL)
    view.store.apiwatch_status = {"updatedAt": time.time(), "watching": 2, "tmux": True}
    row.input.setChecked(True)
    assert _line(row) == ("Watching 2 panes · 3 continued so far", NORMAL)


# MARK: reviews


def test_the_author_allowlist_opens_on_its_stored_line(make_view):
    _view, row = _on(make_view, "reviewAllowlistRaw", review_allowlist_raw="carol")
    assert row.input.text() == "carol"


def test_typing_an_author_allowlist_writes_through(make_view):
    """A field that stops writing through is silent: the line sits where it was typed
    and the monitor goes on reviewing everyone."""
    view, row = _on(make_view, "reviewAllowlistRaw")
    assert row.input.text() == ""
    assert row.input.placeholderText() == "anyone"

    row.input.setText("@Alice, bob")
    assert view.store.review_allowlist_raw == "@Alice, bob"
    assert view.store.review_allowlist == ["Alice", "bob"]
    assert _line(row) is None

    row.input.setText("")
    assert view.store.review_allowlist == []


_VERDICTS = ("autoApproveEnabled", "verdictWithhold", "softApproveEnabled")


def test_the_allowlist_and_verdicts_stay_editable_while_the_monitor_is_off(make_view):
    """A switched-off monitor still queues the requests it finds, each with the verdict
    set when it was queued, so the rows that decide both stay live."""
    view, row = _on(make_view, "reviewAllowlistRaw", review_requests_enabled=False,
                    auto_approve_enabled=True)
    assert row.isEnabled() and row.isVisibleTo(view)
    assert [view.row(v).isEnabled() for v in _VERDICTS] == [True, True, True]
    view.row("reviewRequestsEnabled").input.setChecked(True)
    assert view.store.review_requests_enabled is True
    assert row.isEnabled() and row.isVisibleTo(view)
    assert [view.row(v).isEnabled() for v in _VERDICTS] == [True, True, True]


def test_the_verdict_exceptions_are_live_only_while_verdicts_are(make_view):
    view, _row = _on(make_view, "verdictWithhold", review_requests_enabled=True,
                     auto_approve_enabled=False)
    assert [view.row(v).isEnabled() for v in _VERDICTS] == [True, False, True]
    view.row("autoApproveEnabled").input.setChecked(True)
    assert [view.row(v).isEnabled() for v in _VERDICTS] == [True, True, True]
    view.row("reviewRequestsEnabled").input.setChecked(False)
    assert [view.row(v).isEnabled() for v in _VERDICTS] == [True, True, True]
    assert view.store.auto_approve_enabled is True


_STANDARD = ("Focused review: Check the changed behavior and verify credible findings in one "
             "pass.")


def test_the_review_depth_picker_opens_on_standard_and_writes_through(make_view):
    view, row = _on(make_view, "autoReviewDefaultDepth")
    picker = row.input
    assert isinstance(picker, SegmentedControl)
    assert [b.text() for b in picker._group.buttons()] == ["Quick", "Standard", "Deep", "Max"]
    assert picker.value() == "standard"
    assert _line(row) == (_STANDARD, NORMAL)
    picker._group.button(review.depth_ids().index("max")).click()
    assert view.store.auto_review_default_depth == "max"
    assert picker.value() == "max"
    assert _line(row) == ("Full E2E · max: Run the affected workflows end to end and reproduce "
                          "findings.", NORMAL)


def test_the_reviews_page_says_whose_requests_it_reviews(make_view):
    """The owed count is the switch's own line, not the page's."""
    view, row = _on(make_view, "reviewRequestsEnabled", review_requests_enabled=False)
    state = view.page_views["reviews"].state
    assert (state.text(), state.tone) == ("Off: requests wait in the queue", NORMAL)
    row.input.setChecked(True)
    assert (state.text(), state.tone) == ("On · from anyone", NORMAL)
    allowlist = view.row("reviewAllowlistRaw").input
    allowlist.setText("@Alice, bob")
    assert state.text() == "On · from 2 authors"
    allowlist.setText("carol")
    assert state.text() == "On · from 1 author"

    view.store.unaddressed_reviews = 2
    view.store.autofix_changed.emit()
    assert state.text() == "On · from 1 author"
    assert _line(row) == ("2 reviews owed, retried until it lands", WARN)


def test_the_depth_rows_stay_editable_while_the_monitor_is_off(make_view):
    """A switched-off monitor still queues its reviews, and "execute now" runs them at
    these depths."""
    view, row = _on(make_view, "autoReviewDefaultDepth", review_requests_enabled=False)
    table = view.row("autoReviewOverrides")
    assert row.isEnabled() and row.isVisibleTo(view)
    assert table.isEnabled() and table.isVisibleTo(view)


def _author_lines(editor) -> list[list]:
    """Each per-author line's widgets: the login (or "Me"), its depth, its remove."""
    return [_widgets(editor._list.itemAt(i).layout()) for i in range(editor._list.count())]


def test_a_removed_me_row_can_be_added_back(make_view):
    view, row = _on(make_view, "autoReviewOverrides")
    editor = row.editor
    assert not editor.add_me.isVisibleTo(view)
    _author_lines(editor)[0][2].click()
    assert view.store.auto_review_overrides == []
    assert _author_lines(editor) == []
    assert editor.add_me.isVisibleTo(view)

    editor.add_me.click()
    assert view.store.auto_review_overrides == [autofix.AutoReviewOverride(None, "max")]
    assert _author_lines(editor)[0][0].text() == "Me"
    assert not editor.add_me.isVisibleTo(view)


def test_the_me_row_shows_a_login_a_poll_resolves(make_view):
    view, row = _on(make_view, "autoReviewOverrides")
    label = _author_lines(row.editor)[0][0]
    view.store.me = "resolved"
    view.store.autofix_changed.emit()
    assert label.text() == "Me (@resolved)"


def test_the_depth_table_opens_on_me_at_max_and_writes_every_edit_through(make_view):
    from PySide6.QtWidgets import QComboBox, QLabel, QLineEdit

    Override = autofix.AutoReviewOverride
    view, row = _on(make_view, "autoReviewOverrides", username_override="octo")
    editor = row.editor
    [me_line] = _author_lines(editor)
    me, depth, _remove = me_line
    assert isinstance(me, QLabel) and me.text() == "Me (@octo)"
    assert isinstance(depth, QComboBox) and depth.currentData() == "max"
    view.row("usernameOverride").input.setText("other")
    assert me.text() == "Me (@other)"

    editor.add.click()
    assert view.store.auto_review_overrides == [Override(None, "max"), Override("", "max")]
    login, box, _remove = _author_lines(editor)[1]
    assert isinstance(login, QLineEdit)
    login.setText("@HubGan")
    box.setCurrentIndex(box.findData("deep"))
    assert view.store.auto_review_overrides == [Override(None, "max"),
                                                Override("@HubGan", "deep")]
    assert view.store.auto_review_depth("hubgan", "other") == "deep"

    _author_lines(editor)[0][2].click()
    assert view.store.auto_review_overrides == [Override("@HubGan", "deep")]
    [(login, _box, _remove)] = _author_lines(editor)
    assert login.text() == "@HubGan"


def test_a_saved_depth_the_table_does_not_know_shows_blank_and_is_kept(make_view):
    Override = autofix.AutoReviewOverride
    saved = [Override(None, "max"), Override("bob", "ultra")]
    view, row = _on(make_view, "autoReviewOverrides", auto_review_overrides=saved)
    [_me, known, _remove], [_login, unknown, _remove2] = _author_lines(row.editor)
    assert known.currentData() == "max"
    assert (unknown.currentIndex(), unknown.currentText()) == (-1, "")
    assert view.store.auto_review_overrides == saved


# MARK: accessible names


def test_every_row_names_its_control_for_a_screen_reader(view):
    """The row's title is a separate label, so an unnamed control reads as a bare
    switch."""
    from PySide6.QtWidgets import (
        QAbstractButton,
        QAbstractSpinBox,
        QComboBox,
        QLineEdit,
        QSlider,
        QSpinBox,
        QTimeEdit,
    )

    from diplomat_app.widgets import SwitchToggle

    wrong = []
    for row_id, row in view.rows.items():
        kind = row.row.control
        if kind == "checks":
            if [b.text() for b in row.checks.values()] != [label for _, label in row.row.items]:
                wrong.append(row_id)
        elif kind == "custom":
            # A line edit's clear button and a spin box's own field are Qt's parts.
            fields = [w for w in _find(row.editor, QLineEdit, QComboBox, QTimeEdit, QSpinBox,
                                       QSlider, SwitchToggle, QAbstractButton)
                      if not isinstance(w.parent(), (QLineEdit, QAbstractSpinBox))]
            wrong += [f"{row_id}: {type(w).__name__}" for w in fields
                      if not (w.accessibleName() or isinstance(w, QAbstractButton) and w.text())]
        else:
            named = row.input.slider if kind == "slider" else row.input
            if named.accessibleName() != row.row.title:
                wrong.append(f"{row_id}: {named.accessibleName()!r}")
    assert wrong == []


# MARK: agents


def test_the_runner_row_says_nothing_of_an_opencode_only_the_shell_finds(make_view,
                                                                         monkeypatch):
    """Resolved through the user's shell, as the spawn resolves it: an install only an rc
    puts on PATH is not on this app's, and is still what runs."""
    from diplomat_runtime import runner, usagescan

    monkeypatch.setattr(usagescan, "opencode_binary", lambda: "/rc-only/opencode")
    monkeypatch.setattr(bind.shutil, "which", lambda name, *a, **k: None)
    _view, row = _on(make_view, "agentRunner", agent_runner=runner.OPENCODE)
    assert _line(row) is None
    assert row.status_line.text() == ""


def test_a_missing_opencode_is_not_promised_to_an_rc(make_view, monkeypatch):
    """The lookup already asked the login shell, so a miss is not one an rc-only install
    could still fill."""
    from diplomat_runtime import runner, usagescan

    monkeypatch.setattr(usagescan, "opencode_binary", lambda: None)
    monkeypatch.setattr(bind.shutil, "which", lambda name, *a, **k: None)
    _view, row = _on(make_view, "agentRunner", agent_runner=runner.OPENCODE)
    assert _line(row) == (
        "Neither your login shell nor this app's PATH has an opencode executable. Check it "
        "if agents finish at once having done nothing.", WARN)


_CLAUDE_MISSING = ("claude is not on this app's PATH. Agents run under your login shell, so "
                   "an install only your shell's startup files add still works; check it if "
                   "agents finish at once having done nothing.", WARN)


def test_opening_the_screen_looks_for_the_runners_cli_again(make_view, monkeypatch):
    found: dict[str, str] = {}
    monkeypatch.setattr(bind.shutil, "which", lambda name, *a, **k: found.get(name))
    view, row = _on(make_view, "agentRunner")
    assert _line(row) == _CLAUDE_MISSING
    found["claude"] = "/usr/local/bin/claude"
    view.refresh()
    assert _line(row) == _CLAUDE_MISSING
    view.opened()
    assert _line(row) is None


def test_picking_a_runner_again_looks_for_its_cli_again(make_view, monkeypatch):
    from diplomat_runtime import usagescan

    found: dict[str, str] = {}
    monkeypatch.setattr(bind.shutil, "which", lambda name, *a, **k: found.get(name))
    monkeypatch.setattr(usagescan, "opencode_binary", lambda: "/usr/bin/opencode")
    view, row = _on(make_view, "agentRunner")
    assert _line(row) == _CLAUDE_MISSING
    found["claude"] = "/usr/local/bin/claude"
    view.refresh()
    assert _line(row) == _CLAUDE_MISSING
    row.input._group.button(1).click()
    assert _line(row) is None
    row.input._group.button(0).click()
    assert _line(row) is None


def test_the_accounts_are_read_again_when_claude_code_is_picked_again(make_view, monkeypatch,
                                                                       tmp_path):
    """Hidden under another runner, the accounts list reads nothing; back, it may be
    stale."""
    two = [{"name": "", "dir": str(tmp_path / d)} for d in "ab"]
    view, row = _on(make_view, "claudeAccounts", claude_accounts=two)
    started: list[str] = []
    monkeypatch.setattr(view.store, "start_background",
                        lambda work, name=None: started.append(name))
    picker = view.row("agentRunner").input
    picker._group.button(1).click()
    assert not row.isVisibleTo(view)
    view.store.changed.emit()
    assert started == []

    picker._group.button(0).click()
    assert row.isVisibleTo(view)
    assert started == ["account-readings"]
    view.store.changed.emit()
    assert started == ["account-readings"]


def test_the_headless_row_opens_on_the_stored_choice_and_writes_a_json_bool(make_view):
    """A bool, and under this key: macOS reads the same file and reads nothing else."""
    from diplomat_runtime import appconfig

    _view, row = _on(make_view, "agentHeadless")
    picker = row.input
    assert isinstance(picker, SegmentedControl)
    assert picker.accessibleName() == "Where agents run"
    assert [b.text() for b in picker._group.buttons()] == ["A window each", "Headless"]
    assert picker.value() is False

    picker._group.button(1).click()
    assert json.loads(appconfig.path().read_text())["agentHeadless"] is True
    _other, reopened = _on(make_view, "agentHeadless")
    assert reopened.input.value() is True
    picker._group.button(0).click()
    assert json.loads(appconfig.path().read_text())["agentHeadless"] is False


_NO_TMUX = ("Headless needs tmux, which is not installed.", NORMAL)
_NO_TMUX_HEADLESS = ("Headless needs tmux. Until it is installed agents open in a window.",
                     WARN)


@pytest.mark.parametrize("headless,tmux,line", [
    (False, "/usr/bin/tmux", None),
    (True, "/usr/bin/tmux", None),
    (False, None, _NO_TMUX),
    (True, None, _NO_TMUX_HEADLESS),
])
def test_the_headless_row_says_tmux_is_missing_and_warns_once_headless_is_chosen(
        make_view, monkeypatch, headless, tmux, line):
    real_which = bind.shutil.which
    monkeypatch.setattr(bind.shutil, "which",
                        lambda n, *a, **k: tmux if n == "tmux" else real_which(n, *a, **k))
    _view, row = _on(make_view, "agentHeadless", agent_headless=headless)
    assert _line(row) == line

    row.input._group.button(0).click()
    assert _line(row) == (None if tmux else _NO_TMUX)
    row.input._group.button(1).click()
    assert _line(row) == (None if tmux else _NO_TMUX_HEADLESS)


# MARK: devices


def test_the_allocator_row_holds_its_install_and_the_idle_limits_are_rows_of_their_own(
        make_view):
    from PySide6.QtWidgets import QPushButton, QSlider, QSpinBox, QToolButton

    from diplomat_runtime import appconfig

    view, row = _on(make_view, "allocator")
    assert _find(row.editor, QSlider, QSpinBox) == []
    assert [b.text() for b in _find(row.editor, QPushButton, QToolButton)] == [
        "Install", "Uninstall", "⟲"]
    idle = view.row("deviceIdleFreeMinutes").input
    idle.slider.setValue(2)
    assert appconfig.device_idle_free_minutes() == 10
    assert idle.label.text() == "10 min"


# MARK: other checkouts


def _other_repo_rows(editor) -> list[list[str]]:
    from PySide6.QtWidgets import QLabel

    return [[w.toolTip() or w.text() for w in host.findChildren(QLabel)]
            for host in _widgets(editor._list)]


def test_other_repos_are_added_named_by_their_remote_and_removed(make_view, tmp_path,
                                                                  monkeypatch):
    import subprocess

    from PySide6.QtWidgets import QPushButton, QToolButton

    monkeypatch.delenv("DIPLOMAT_REPO", raising=False)
    radon = tmp_path / "radon"
    radon.mkdir()
    subprocess.run(["git", "-C", str(radon), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(radon), "remote", "add", "origin",
                    "git@github.com:software-mansion/radon.git"], check=True)
    plain = tmp_path / "plain"
    plain.mkdir()
    view, row = _on(make_view, "otherRepos")
    editor, state = row.editor, view.page_views["repos"].state
    assert _other_repo_rows(editor) == []
    assert (state.text(), state.tone) == ("1 repo", NORMAL)

    add = next(b for b in editor.findChildren(QPushButton) if b.text() == "Add…")
    for picked in (radon, plain, radon):  # the second pick of radon is a no-op
        monkeypatch.setattr(view, "pick_directory", lambda *a, p=picked: str(p))
        add.click()
    assert view.store.other_repo_paths == [str(radon), str(plain)]
    assert _other_repo_rows(editor) == [["software-mansion/radon", str(radon)],
                                        ["No GitHub or GitLab remote", str(plain)]]
    assert (state.text(), state.tone) == ("1 repo · 2 other checkouts, 1 naming no repo", WARN)
    assert [r.repo for r in view.store.local_repos] == ["argent", "radon"], \
        "the repo root comes first"

    _widgets(editor._list)[1].findChild(QToolButton).click()
    assert view.store.other_repo_paths == [str(radon)]
    assert (state.text(), state.tone) == ("1 repo · 1 other checkout", NORMAL)


def test_other_repos_persist_and_resolve_again_at_start(make_view, tmp_path):
    gone = str(tmp_path / "gone")
    _view, row = _on(make_view, "otherRepos", other_repo_paths=[gone])
    assert _other_repo_rows(row.editor) == [["Folder not found", gone]]
    assert Store().other_repo_paths == [gone]


# MARK: Slack


def test_the_comms_settings_have_no_batch_sliders(make_view):
    """A conversation's pings of one poll are one triage: there is no batch to size or
    wait out, and what an earlier build saved for one reaches nothing."""
    from PySide6.QtWidgets import QSlider, QSpinBox

    from diplomat_app.store import app_settings

    app_settings().setValue("commsBatchSize", 5)
    app_settings().setValue("commsFlushAfterSecs", 60)
    view = make_view()
    assert _find(view.page_views["slack"], QSlider, QSpinBox) == []
    assert {"Batch size", "Batch interval"}.isdisjoint(r.row.title for r in view.rows.values())
    assert {"batchSize", "flushAfterSecs"}.isdisjoint(view.store.comms_settings_payload())


def test_the_keywords_help_names_the_wildcard(make_view):
    from PySide6.QtWidgets import QLabel

    _view, row = _on(make_view, "commsKeywordsRaw")
    assert "Commas between them; one may be a phrase. argent* matches any ending." in [
        label.text() for label in row.findChildren(QLabel)]


def test_the_keywords_field_shows_the_format_while_empty(make_view):
    _view, row = _on(make_view, "commsKeywordsRaw")
    assert (row.input.text(), row.input.placeholderText()) == (
        "", "deploy, release train, argent*")


def test_a_triage_model_never_picked_shows_comms_jsons_as_its_placeholder(
        make_view, monkeypatch):
    monkeypatch.setattr(comms, "tunables", lambda: {**core.comms(), "model": "sonnet"})
    _view, row = _on(make_view, "commsModel")
    assert (row.input.text(), row.input.placeholderText()) == ("", "sonnet")


def test_the_slack_options_are_live_only_while_slack_is_watched(make_view):
    """Nothing under the switch acts until the watcher runs."""
    view, switch = _on(make_view, "commsEnabled", comms_enabled=False)
    nested = [view.row(r.id) for r in view.page_views["slack"].page.rows()
              if r.id != "commsEnabled"]
    assert len(nested) == 8
    assert switch.isEnabled()
    assert not any(r.isEnabled() for r in nested)

    switch.input.setChecked(True)
    assert all(r.isEnabled() for r in nested)
    switch.input.setChecked(False)
    assert not any(r.isEnabled() for r in nested)


def test_the_slack_ping_notification_is_live_only_while_slack_is_watched(make_view):
    view, row = _on(make_view, "commsNotify", comms_enabled=False)
    assert not row.isEnabled()
    view.select("slack")
    view.row("commsEnabled").input.setChecked(True)
    view.select("general")
    assert row.isEnabled()


def test_the_slack_login_line_shows_a_test_result_over_the_token_that_wins(make_view,
                                                                           monkeypatch):
    monkeypatch.setenv(comms.TOKEN_ENV, "xoxp-test")
    view, row = _on(make_view, "slackLogin", comms_enabled=True)
    token = "$DIPLOMAT_SLACK_TOKEN, which wins over Claude Code's login"
    assert _line(row) == (token, NORMAL)

    monkeypatch.setattr(view.store, "start_background", lambda work, name=None: work())
    monkeypatch.setattr(comms, "auth", lambda: (None, "invalid_auth"))
    row.editor.test.click()
    assert _line(row) == (f"✗ invalid_auth\n{token}", BAD)
    assert row.editor.test.isEnabled()
    monkeypatch.setattr(comms, "auth", lambda: ({"handle": "ana", "team": "SWM"}, ""))
    row.editor.test.click()
    assert _line(row) == (f"✓ @ana in SWM\n{token}", NORMAL)
    monkeypatch.delenv(comms.TOKEN_ENV)
    view.refresh()
    assert _line(row) == ("✓ @ana in SWM", NORMAL)


# MARK: lines under rows


def test_a_healthy_screen_draws_no_line_under_a_row_but_its_live_state(
        make_view, monkeypatch, tmp_path):
    """The line under a row is for live state: a problem, a reading, a test result.
    Healthy, every line is that and none warns."""
    from diplomat_app import deviceallocator
    from diplomat_runtime import pipeline

    (tmp_path / ".git").mkdir()
    for env in ("DIPLOMAT_REPO", comms.TOKEN_ENV, pipeline.TOKEN_ENV, pipeline.SECS_ENV,
                "DIPLOMAT_AUTOFIX_SECS", "DIPLOMAT_COMMS_SECS"):
        monkeypatch.delenv(env, raising=False)
    monkeypatch.setattr(review, "repo_path", lambda: str(tmp_path))
    monkeypatch.setattr(bind.shutil, "which", lambda name, *a, **k: f"/usr/bin/{name}")
    monkeypatch.setattr(deviceallocator, "package_available", lambda: True)
    monkeypatch.setattr(deviceallocator, "resolve_node", lambda: "/usr/bin/node")
    monkeypatch.setattr(pipeline, "linear_whoami", lambda: None)
    view = make_view(
        update_state={"phase": "idle", "commit": "abc1234", "branch": "main",
                      "upstream": "origin/main", "ahead": 0, "behind": 0},
        allocator_install={"installed": True, "version": "1.2.3", "mcpRegistered": True,
                           "skillInstalled": True, "ruleInstalled": True,
                           "claudeMdInjected": True},
        apiwatch_status={"updatedAt": time.time(), "watching": 2, "tmux": True})
    lines, notes = {}, []
    for page in view.pages:
        view.select(page.id)
        for r in page.rows():
            row = view.row(r.id)
            notes += [r.id] if not row.note_line.isHidden() else []
            if row.shown() and _line(row) is not None:
                lines[r.id] = _line(row)
    assert notes == []
    assert lines == {
        "update": ("Up to date · abc1234 on main", NORMAL),
        "apiWatchEnabled": ("Watching 2 panes", NORMAL),
        "autoReviewDefaultDepth": (_STANDARD, NORMAL),
        "repoRoots": (f"None listed, so agents work in {tmp_path}", NORMAL),
        "pipelineLinearTeamsRaw": ("None: the repos above only", NORMAL),
        "linearLogin": ("Not signed in", NORMAL),
        "allocator": ("Installed · v1.2.3", NORMAL),
    }


_UPDATE = {"phase": "idle", "commit": "abc1234", "branch": "main", "upstream": "origin/main"}


@pytest.mark.parametrize("ahead,behind,line", [
    (0, 0, "Up to date · abc1234 on main"),
    (0, 2, "2 behind · abc1234 on main · upstream origin/main"),
    (1, 0, "Nothing to pull · abc1234 on main · upstream origin/main · 1 local ahead"),
    (1, 2, "2 behind · abc1234 on main · upstream origin/main · 1 local ahead (will merge)"),
])
def test_the_update_line_says_what_there_is_to_pull_or_keep(view, ahead, behind, line):
    view.store.update_state = {**_UPDATE, "ahead": ahead, "behind": behind}
    view.store.update_changed.emit()
    assert _line(view.row("update")) == (line, NORMAL)


@pytest.mark.parametrize("state,copyable,tone", [
    ({"phase": "error", "error": "git merge: exit 1"}, True, BAD),
    ({"phase": "idle", "commit": "abc1234", "error": "git fetch: exit 128"}, True, WARN),
    ({**_UPDATE, "ahead": 0, "behind": 2}, False, NORMAL),
    ({"phase": "updating", "step": "pulling from origin…"}, False, NORMAL),
])
def test_copy_error_is_offered_with_an_error_and_copies_its_line(view, state, copyable, tone):
    from PySide6.QtGui import QGuiApplication

    view.store.update_state = state
    view.store.update_changed.emit()
    row = view.row("update")
    assert row.editor.copy.isVisibleTo(view) is copyable
    assert row.status_line.tone == tone
    if copyable:
        assert row.status_line.text() == state["error"]
        QGuiApplication.clipboard().clear()
        row.editor.copy.click()
        assert QGuiApplication.clipboard().text() == state["error"]


# MARK: the panel


@pytest.fixture
def panel(app, monkeypatch):
    from diplomat_app.panel import Panel

    monkeypatch.delenv("DIPLOMAT_RENDER", raising=False)
    monkeypatch.setattr(Store, "refresh_allocator_install_async", lambda self: None)
    monkeypatch.setattr(Store, "refresh_update_status_async", lambda self: None)
    monkeypatch.setattr(Store, "refresh_auto_task_count_async", lambda self: None)
    p = Panel(Store())
    p.show()
    yield p
    p.hide()
    p.deleteLater()


def test_closing_the_panel_on_settings_reopens_it_on_the_main_screen(panel):
    panel._set_screen("settings")
    panel.close()
    assert panel._screen == "main"
    assert panel.body.currentIndex() == panel._screens["main"]
    panel.show()
    assert panel._screen == "main"


def test_closing_the_panel_on_another_screen_keeps_it(panel):
    panel._set_screen("devices")
    panel.close()
    assert panel._screen == "devices"


def test_minimizing_the_panel_on_settings_keeps_it(panel):
    panel._set_screen("settings")
    panel.setWindowState(Qt.WindowState.WindowMinimized)
    for _ in range(3):
        QApplication.processEvents()
    assert panel.isMinimized()
    assert panel._screen == "settings"


def test_settings_reads_itself_afresh_each_time_the_panel_opens_it(panel, monkeypatch):
    opened: list[str] = []
    monkeypatch.setattr(panel.settings_view, "opened", lambda: opened.append(panel._screen))
    panel._set_screen("devices")
    assert opened == []
    panel._set_screen("settings")
    assert opened == ["settings"]


# MARK: General


def test_the_username_override_says_a_gitlab_root_is_not_its_to_scope(view):
    """In a GitLab repo "me" is glab's user, whatever the override says."""
    row = view.row("usernameOverride")
    row.info.click()
    assert "In a GitLab repo, you are glab's user on its host, which this does not change." \
        in row.more.text()


# MARK: Automatic work


def test_the_diplomat_comments_switch_writes_through_and_polls_only_when_turned_on(
        make_view, monkeypatch):
    """Off keeps every root's mark; on starts a poll, which reads from them."""
    polls: list[bool] = []
    monkeypatch.setattr(Store, "run_autofix_poll_async",
                        lambda self: polls.append(self.diplomat_comments_enabled))
    view, row = _on(make_view, "diplomatCommentsEnabled")
    switch, lookback = row.input, view.row("diplomatCommentsLookbackDays")
    assert switch.accessibleName() == "Act on my !Diplomat comments"
    assert switch.isChecked() is True
    assert lookback.isEnabled()

    marks = '{"o/r": {"since": "2026-12-01T10:00:00Z", "seen": {}}}'
    view.store._settings.setValue("diplomatCommentReads", marks)
    switch.setChecked(False)
    assert view.store.diplomat_comments_enabled is False
    assert view.store._settings.value("diplomatCommentReads", "", str) == marks
    assert polls == []
    assert not lookback.isEnabled()
    switch.setChecked(True)
    assert view.store.diplomat_comments_enabled is True
    assert polls == [True]
    assert lookback.isEnabled()
    _other, reopened = _on(make_view, "diplomatCommentsEnabled")
    assert reopened.input.isChecked() is True


def test_the_automatic_work_page_says_nothing_starts_with_every_monitor_off(make_view):
    view, row = _on(make_view, "diplomatCommentsEnabled", pr_autofix_enabled=False,
                    review_requests_enabled=False)
    state = view.page_views["work"].state
    assert (state.text(), state.tone) == ("No poll yet · at most 3 at a time", WARN)
    row.input.setChecked(False)
    assert (state.text(), state.tone) == (
        "Nothing starts on its own from GitHub · at most 3 at a time", NORMAL)


# MARK: pages


def test_every_page_builds_and_the_sidebar_lists_each_in_file_order_by_its_linux_title(view):
    doc = core.settings()
    expected = [(p["id"], p.get("titleLinux") or p["title"]) for p in doc["pages"]]
    items = [view.sidebar.item(i) for i in range(view.sidebar.count())]
    assert [(i.data(Qt.ItemDataRole.UserRole), i.text()) for i in items] == expected
    assert dict(expected)["machine"] == "This computer"
    assert set(view.rows) == {r["id"] for p in doc["pages"] for b in p["blocks"]
                              for r in b["rows"]}
    for page_id, title in expected:
        view.select(page_id)
        assert view.page_id == page_id
        assert view.stack.currentWidget() is view.page_views[page_id]
        assert view.sidebar.currentItem().data(Qt.ItemDataRole.UserRole) == page_id
        assert view.page_views[page_id].page.title == title


def test_what_paused_fixes_are_queued_with_stays_live_with_fix_my_prs_off(make_view):
    """Paused fixes are still queued, at the reply depth and within the tries set
    now; which kinds start on their own only matters while the switch is on."""
    view, depth = _on(make_view, "autofixThreadsDepth", pr_autofix_enabled=True,
                      pr_autofix_threads=False)
    tries = view.row("conflictAttempts")
    assert depth.isEnabled() and tries.isEnabled()
    view.row("prAutofixEnabled").input.setChecked(False)
    assert view.store.pr_autofix_enabled is False
    assert depth.isEnabled() and tries.isEnabled()
    assert not view.row("prAutofixKinds").isEnabled()
    view.row("prAutofixEnabled").input.setChecked(True)
    assert view.row("prAutofixKinds").isEnabled()


def test_a_row_drawn_for_one_runner_hides_and_shows_with_it(make_view):
    from diplomat_runtime import runner

    view, picker = _on(make_view, "agentRunner")
    claude_model, agent_model = view.row("claudeModel"), view.row("agentModel")
    assert claude_model.isVisibleTo(view) and not agent_model.isVisibleTo(view)
    picker.input._group.button(1).click()
    assert view.store.agent_runner == runner.OPENCODE
    assert not claude_model.isVisibleTo(view) and agent_model.isVisibleTo(view)
    assert agent_model.input.placeholderText() == "OpenCode's choice"
    picker.input._group.button(0).click()
    assert claude_model.isVisibleTo(view) and not agent_model.isVisibleTo(view)


def test_the_account_strategy_is_drawn_only_with_two_accounts_to_choose_between(
        make_view, tmp_path):
    one = [{"name": "", "dir": str(tmp_path / "a")}]
    view, row = _on(make_view, "claudeAccountStrategy", claude_accounts=one)
    assert not row.isVisibleTo(view)
    view.store.claude_accounts = [*one, {"name": "", "dir": str(tmp_path / "b")}]
    view.store.changed.emit()
    assert row.isVisibleTo(view)


def test_the_info_button_opens_and_closes_a_rows_long_text(view):
    row = view.row("repoRoots")
    view.select("repos")
    assert view.row("otherRepos").info is None
    assert row.info.accessibleName() == "More about Repos Diplomat works on"
    assert not row.info.isChecked() and not row.more.isVisibleTo(view)
    row.info.click()
    assert row.more.isVisibleTo(view)
    assert row.more.text() == row.row.more.replace("{defaultRepo}", review.default_repo_path())
    assert "{" not in row.more.text()
    row.info.click()
    assert not row.more.isVisibleTo(view)


# MARK: search


def test_a_search_keeps_the_pages_it_matches_and_lists_each_match_with_its_value(make_view):
    view = make_view(github_poll_minutes=10)
    view.search.setText("poll")
    assert _sidebar(view) == ["work", "pipeline", "slack"]
    assert view.sidebar.currentItem() is None
    assert view.stack.currentWidget() is view.results
    assert _results(view) == ("3 settings on 3 pages match “poll”.", [
        ("Automatic work", [("Check GitHub every", "10 minutes")]),
        ("Pipeline", [("Sync every", "5 minutes")]),
        ("Slack", [("Check every", "5 minutes")]),
    ])


@pytest.mark.parametrize("query,field,row_id", [
    ("Thank-You", "title", "softApproveEnabled"),
    ("weekly-limit", "help", "apiWatchEnabled"),
    ("wedged", "more", "runDeadlineEnabled"),
    ("OVERLOADED", "keywords", "apiWatchEnabled"),
])
def test_a_search_matches_a_rows_title_help_long_text_and_keywords(view, query, field, row_id):
    row = view.row(row_id).row
    fields = {"title": row.title, "help": row.help, "more": row.more,
              "keywords": " ".join(row.keywords)}
    assert [f for f, text in fields.items() if query.casefold() in text.casefold()] == [field]
    view.search.setText(query)
    page = _PAGE_OF[row_id]
    assert _sidebar(view) == [page]
    assert _results(view) == (f"1 setting on 1 page match “{query}”.", [
        (view.page_views[page].page.title, [(row.title, bind.value_text(view.store, row))])])


def test_a_search_for_a_dotted_path_quotes_the_sentence_naming_it(view):
    from PySide6.QtWidgets import QLabel

    view.search.setText(".claude")
    assert view.stack.currentWidget() is view.results
    assert _sidebar(view) == ["agents"]
    [(_page, [result])] = _result_blocks(view)[1]
    assert [label.text() for label in result.findChildren(QLabel)][:2] == [
        "Claude Code accounts",
        "Sign one in with CLAUDE_CONFIG_DIR=~/<b>.claude</b>-work claude, then /login."]


def test_a_long_text_match_is_quoted_with_its_tokens_filled(view):
    view.search.setText("none listed")
    [result] = [r for _p, rows in _result_blocks(view)[1] for r in rows
                if r.accessibleName() == view.row("repoRoots").row.title]
    repo = bind.TOKENS["defaultRepo"](view.store)
    assert _snippet(result) == f"<b>None listed</b> means {repo}."


def test_a_space_typed_first_into_the_search_stays(view):
    view.search.setText(" ")
    assert view.search.text() == " "
    view.search.setText(" thank-you")
    assert [r.accessibleName() for _p, rows in _result_blocks(view)[1] for r in rows] == [
        "Thank-you note on clean PRs"]


def test_a_hidden_screens_search_waits_for_it_to_open_to_be_redrawn(view):
    import shiboken6
    from PySide6.QtCore import QEvent

    view.search.setText("thank-you")
    [(_page, [result])] = _result_blocks(view)[1]
    view.store.changed.emit()
    QApplication.sendPostedEvents(None, QEvent.Type.DeferredDelete)
    assert shiboken6.isValid(result)
    view.opened()
    QApplication.sendPostedEvents(None, QEvent.Type.DeferredDelete)
    assert not shiboken6.isValid(result)
    assert [r.accessibleName() for _p, rows in _result_blocks(view)[1] for r in rows] == [
        "Thank-you note on clean PRs"]


def test_a_new_update_time_is_installed_once(view, monkeypatch):
    from PySide6.QtCore import QTime
    from PySide6.QtTest import QTest

    installs: list[dict] = []
    monkeypatch.setattr(Store, "_change_startup", lambda self, **change: installs.append(change))
    view.select("general")
    editor = view.row("autoUpdateTime").editor
    editor.time.setTime(QTime(7, 45))
    QTest.qWait(900)
    assert installs == [{"update_hour": 7, "update_minute": 45}]


def test_a_search_that_matches_nothing_says_so(view):
    view.search.setText("xyzzy")
    assert _sidebar(view) == []
    assert _results(view) == ("No settings match “xyzzy”.", [])


def test_a_search_matching_only_a_page_title_names_the_page(view):
    view.search.setText("budget")
    assert _sidebar(view) == ["budget"]
    assert _results(view) == ("1 page matches “budget”.", [("Budget", [("Budget", "")])])


def test_clicking_a_result_opens_its_page_and_leaves_the_search(view):
    from PySide6.QtTest import QTest

    _shown(view)
    view.search.setText("thank-you")
    [(_page, [result])] = _result_blocks(view)[1]
    QTest.mouseClick(result, Qt.MouseButton.LeftButton)
    assert view.page_id == "reviews"
    assert view.stack.currentWidget() is view.page_views["reviews"]
    assert view.search.text() == ""
    assert _sidebar(view) == _PAGE_IDS


def test_a_match_only_in_the_long_text_opens_that_text(view):
    from PySide6.QtTest import QTest

    _shown(view)
    view.search.setText("wedged")
    [(_page, [result])] = _result_blocks(view)[1]
    assert _snippet(result) == ("The backstop for a run whose end is never reported: a "
                                "runner without hooks, an agent <b>wedged</b> with its screen "
                                "frozen.")
    QTest.mouseClick(result, Qt.MouseButton.LeftButton)
    row = view.row("runDeadlineEnabled")
    assert view.page_id == "agents"
    assert row.info.isChecked() and row.more.isVisibleTo(view)
    assert row.more.text() == row.row.more

    watch = view.row("apiWatchEnabled")
    view.open("agents", "apiWatchEnabled", "error")
    assert not watch.info.isChecked() and not watch.more.isVisibleTo(view)
    view.open("agents", "apiWatchEnabled", "banners")
    assert watch.info.isChecked() and watch.more.isVisibleTo(view)


def test_clearing_the_search_lists_every_page_again_on_the_one_that_was_open(view):
    view.select("budget")
    view.search.setText("poll")
    assert _sidebar(view) != _PAGE_IDS
    view.search.setText("")
    assert _sidebar(view) == _PAGE_IDS
    assert view.page_id == "budget"
    assert view.stack.currentWidget() is view.page_views["budget"]
    assert view.sidebar.currentItem().data(Qt.ItemDataRole.UserRole) == "budget"


# MARK: refreshes and refusals


def test_a_store_refresh_leaves_a_field_being_typed_in_alone(make_view):
    view, row = _on(make_view, "reviewAllowlistRaw")
    field = row.input
    _shown(view)
    view.activateWindow()
    field.setFocus()
    QApplication.processEvents()
    assert field.hasFocus()
    field.setText("ali")
    assert view.store.review_allowlist_raw == "ali"
    view.store.review_allowlist_raw = "bob"
    view.store.changed.emit()
    assert field.text() == "ali"

    view.search.setFocus()
    QApplication.processEvents()
    view.store.changed.emit()
    assert field.text() == "bob"


def test_a_write_the_disk_refuses_says_so_under_its_row_until_the_next_good_save(
        make_view, monkeypatch):
    from diplomat_runtime import appconfig

    view, row = _on(make_view, "autoBudgetGate")
    before = view.store.auto_budget_gate
    real = appconfig.set_bool

    def full(*_a, **_k):
        raise OSError(errno.ENOSPC, "No space left on device")

    monkeypatch.setattr(appconfig, "set_bool", full)
    row.input.setChecked(not before)
    assert view.store.auto_budget_gate is before
    assert not row.note_line.isHidden()
    assert (row.note_line.text(), row.note_line.tone) == (
        "Couldn't save that change (No space left on device), so it has no effect. Set it "
        "again once the disk has room.", BAD)

    monkeypatch.setattr(appconfig, "set_bool", real)
    row.input.setChecked(not before)
    assert view.store.auto_budget_gate is (not before)
    assert row.note_line.isHidden() and row.note_line.text() == ""


def test_no_explain_switch_is_left(view):
    from PySide6.QtWidgets import QAbstractButton

    assert not hasattr(Store, "settings_explain")
    assert not hasattr(view.store, "settings_explain")
    assert not [n for n in vars(view) if "explain" in n.casefold()]
    assert not [b.text() for b in view.findChildren(QAbstractButton)
                if "explain" in b.text().casefold()]
    assert "settingsExplain" not in view.rows
