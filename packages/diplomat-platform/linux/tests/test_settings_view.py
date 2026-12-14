"""The Settings controls that are more than a switch bound to a property.

A switch that stops writing through is loud — the knob springs back. A *number*
that stops writing through is silent: the slider sits where you dragged it, the
setting keeps its old value, and the only symptom is behaviour you can't explain.
So the automatic-task cap's two directions are pinned here — the store's value
reaching the slider, and the slider's reaching the store.

The *Explain* switch gets the same treatment for the same reason: it decides
whether a row's paragraph is on screen at all, and a row built after the switch
was last read would otherwise open in the wrong state with nothing to show for it.
"""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from diplomat_runtime import autofix, comms, core, pipeline, review
from diplomat_runtime.prref import LocalRepo
from diplomat_app.settingsview import SettingsView
from diplomat_app.store import Store

pytest.importorskip("PySide6")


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


def test_the_slider_opens_on_the_stored_cap(view):
    assert view._auto_limit.value() == 3


def test_moving_the_slider_writes_the_cap_through(view):
    view._auto_limit.set_value(5)
    view._auto_limit.changed.emit(5)
    assert view.store.auto_task_limit == 5


def test_the_slider_cannot_offer_a_cap_the_gate_would_clamp(view):
    """Range mismatch would let the UI show a number the store silently changes."""
    assert view._auto_limit.minimum() == autofix.MIN_AUTO_TASK_LIMIT
    assert view._auto_limit.maximum() == autofix.MAX_AUTO_TASK_LIMIT
    view._auto_limit.set_value(999)
    assert view._auto_limit.value() == autofix.MAX_AUTO_TASK_LIMIT


def test_the_cap_reads_back_on_the_card(view):
    view._auto_limit._slider.setValue(4)
    assert "4" in view._limits_pill.text()


def _swift_literal(name: str) -> str:
    """SettingsView.swift's multi-line string ``name``, as Swift reads it."""
    src = (Path(__file__).resolve().parents[2] / "macos" / "Sources" / "Diplomat"
           / "SettingsView.swift").read_text(encoding="utf-8")
    body = src.split(f'let {name} = """\n', 1)[1].split('\n        """\n', 1)[0]
    lines = [line.removeprefix(" " * 8) for line in body.split("\n")]
    return "".join(line[:-1] if line.endswith("\\") else line + "\n" for line in lines)[:-1]


def test_the_cap_names_all_the_work_it_holds_as_its_macos_twin_does(view):
    """A sweep's, the Pipeline's and Comms' queued work waits for a bay as a monitor's
    does."""
    text = ("Across every monitor and what the Pipeline or Comms queues. The agent a "
            "wizard press opens on the spot is outside the cap; a review or fix it queues "
            "instead is inside. Work over the cap waits in Agent tasks, in the order you "
            "put it, and starts when a bay frees — unless you switch off Auto-execute "
            "queue there.")
    assert _row_of(view._auto_limit)._detail.text() == text
    assert _swift_literal("autoTaskLimitDetail") == text


def _details(view) -> list:
    """The paragraphs of the rows on screen; a row its switch hides shows nothing."""
    return [row._detail for row in view._rows
            if row._detail.text() and row.isVisibleTo(view)]


def test_a_screen_opened_with_explain_off_shows_no_paragraph(make_view):
    view = make_view(settings_explain=False)
    assert _details(view), "no row carries a paragraph — the test proves nothing"
    assert not any(d.isVisibleTo(view) for d in _details(view))


def test_a_screen_opened_with_explain_on_shows_them(make_view):
    view = make_view(settings_explain=True)
    assert all(d.isVisibleTo(view) for d in _details(view))


def test_the_budget_floor_reads_as_a_percentage_to_one_place(view):
    """The same rendering the panel's own budget readouts and the macOS twin use.
    A bare integer here would report a different number than the Telemetry screen
    for the same setting."""
    view._budget_floor.set_value(20)
    assert view._budget_floor.badge() == "20.0%"


def test_the_budget_reserve_reads_as_money_and_persists(view):
    """The other currency's knob, in the spelling the feed quotes it back in. It
    writes to the SHARED config file rather than QSettings, which the budget gate in
    the runtime package has no Qt to read."""
    from diplomat_runtime import appconfig

    # Driven through the slider itself rather than `set_value`, which is the store
    # writing to the UI and deliberately silent — this is the other direction.
    view._budget_reserve._slider.setValue(5)

    assert view._budget_reserve.badge() == "$5.00"
    assert appconfig.auto_budget_reserve_usd() == 5.0


def test_the_run_deadline_switch_opens_on_the_stored_value_and_writes_through(view):
    """The knob that decides whether a four-hour run is given up on. It writes to the
    SHARED config file rather than QSettings, beside the cap whose bays it hands back —
    and the row is titled from the resolver's own constant, so the number the operator
    reads is the number that fires."""
    from diplomat_runtime import agentstate, apiwatch, appconfig

    assert view._sw_deadline.isChecked() is True  # on unless it was turned off

    view._sw_deadline.setChecked(False)
    assert appconfig.run_deadline() is None
    view._sw_deadline.setChecked(True)
    assert appconfig.run_deadline() == agentstate.RUN_DEADLINE

    cutoff = apiwatch.human_interval(agentstate.RUN_DEADLINE)
    assert cutoff in view._sw_deadline.accessibleName()


def test_the_run_deadline_switch_opens_off_when_it_was_turned_off(make_view):
    """The other half of "opens on the stored value", and the half a screen built at
    the default cannot show: `setChecked(True)` passes the test above, because ON is
    what the config says when nothing turned it off. An operator who switched a
    destructive default-on backstop off has to see it off when they come back — the
    twin `test_the_slider_opens_on_the_stored_cap` builds at a non-default for exactly
    this reason."""
    from diplomat_runtime import appconfig

    appconfig.set_bool(appconfig.RUN_DEADLINE, False)
    assert make_view()._sw_deadline.isChecked() is False


def test_the_stalled_agents_pill_answers_for_both_of_its_switches(make_view):
    """One pill over two switches. With the watcher off and the deadline on the card
    still retires runs and closes their windows, so a pill reading "off" sends an
    operator looking for the cause anywhere but here. The sibling AUTOMATIC WORK card
    is the shape to match: it greys only when every switch under it is off."""
    from diplomat_runtime import appconfig

    appconfig.set_bool(appconfig.RUN_DEADLINE, True)
    view = make_view()
    view.store.api_watch_enabled = False

    view._refresh_apiwatch_ui()
    assert "deadline" in view._apiwatch_pill.text()

    appconfig.set_bool(appconfig.RUN_DEADLINE, False)
    view._refresh_apiwatch_ui()
    assert "deadline" not in view._apiwatch_pill.text()


def test_the_author_allowlist_opens_on_its_stored_line(make_view):
    view = make_view(review_allowlist_raw="carol")
    assert view._allowlist_setting_row._control.text() == "carol"


def test_typing_an_author_allowlist_writes_through(view):
    """A text field that stops writing through is silent in the worst way here: the
    line sits where it was typed and the monitor goes on reviewing everyone."""
    row = view._allowlist_setting_row
    assert row._control.text() == ""

    row._control.setText("@Alice, bob")
    assert view.store.review_allowlist_raw == "@Alice, bob"
    assert view.store.review_allowlist == ["Alice", "bob"]
    assert row.summary() == ""

    row._control.setText("")
    assert view.store.review_allowlist == []


def test_the_author_allowlist_stays_editable_while_the_monitor_is_off(make_view):
    """A switched-off monitor still polls and still lists what it finds, and the list
    is what decides which requests those are — so it is the one row in that nest whose
    effect does not end with the switch. Hidden with the rest, it would go on filtering
    rows the operator has no way to reach. The verdict rows do end with it: nothing
    they govern happens until a review runs."""
    view = make_view(review_requests_enabled=False)
    assert view._allowlist_setting_row.isVisibleTo(view)
    assert not view._verdict_rows.isVisibleTo(view)

    view._sw_review_req.setChecked(True)
    assert view._allowlist_setting_row.isVisibleTo(view)
    assert view._verdict_rows.isVisibleTo(view)


def test_the_review_depth_picker_opens_on_standard_and_writes_through(view):
    picker = view._auto_review_depth
    assert picker.value() == "standard"
    picker._group.button(review.depth_ids().index("max")).click()
    assert view.store.auto_review_default_depth == "max"
    assert view._depth_setting_row._detail.text().startswith(review.depth_by_id("max")["title"])


def test_the_depth_rows_stay_editable_while_the_monitor_is_off(make_view):
    """A switched-off monitor still queues its reviews, and "execute now" runs them at
    these depths."""
    view = make_view(review_requests_enabled=False)
    assert view._depth_setting_row.isVisibleTo(view)
    assert view._overrides_layout.parentWidget().isVisibleTo(view)
    assert not view._verdict_rows.isVisibleTo(view)


def test_the_review_requests_detail_names_the_ping_that_starts_its_held_work(view):
    """A Comms ping that asks for a review the switched-off monitor holds starts it
    (test_comms_store.py), so "execute now" is not the only way. Word for word as
    SettingsView.swift's."""
    detail = _row_of(view._sw_review_req)._detail.text()
    assert detail == _swift_literal("reviewRequestsDetail") == (
        "Inline comments — read-only, never their branch. Re-reviews check new commits and "
        "open findings. A review that never lands (agent died, window closed) is retried. "
        "Off, the requests still list under Agent tasks, queued for “execute now” or a "
        "Comms ping.")


def test_a_removed_me_row_can_be_added_back(view):
    from PySide6.QtWidgets import QLabel, QPushButton

    lines = view._overrides_layout
    assert not view._override_add_me.isVisibleTo(view)
    lines.itemAt(0).widget().findChild(QPushButton).click()
    assert view.store.auto_review_overrides == []
    assert view._override_add_me.isVisibleTo(view)

    view._override_add_me.click()
    assert view.store.auto_review_overrides == [autofix.AutoReviewOverride(None, "max")]
    assert lines.itemAt(0).widget().findChild(QLabel).text().startswith("me")
    assert not view._override_add_me.isVisibleTo(view)


def test_the_me_row_shows_a_login_a_poll_resolves(view):
    from PySide6.QtWidgets import QLabel

    label = view._overrides_layout.itemAt(0).widget().findChild(QLabel)
    view.store.me = "resolved"
    view.store.autofix_changed.emit()
    assert label.text() == "me (@resolved)"


def test_the_depth_table_opens_on_me_at_max_and_writes_every_edit_through(make_view):
    from PySide6.QtWidgets import QComboBox, QLabel, QLineEdit, QPushButton

    Row = autofix.AutoReviewOverride
    view = make_view(username_override="octo")
    lines = view._overrides_layout
    assert lines.count() == 1
    me_line = lines.itemAt(0).widget()
    assert me_line.findChild(QLabel).text() == "me (@octo)"
    assert me_line.findChild(QComboBox).currentData() == "max"
    view._identity_row._control.setText("other")
    assert me_line.findChild(QLabel).text() == "me (@other)"

    view._override_add.click()
    assert view.store.auto_review_overrides == [Row(None, "max"), Row("", "max")]
    added = lines.itemAt(1).widget()
    added.findChild(QLineEdit).setText("@HubGan")
    box = added.findChild(QComboBox)
    box.setCurrentIndex(box.findData("deep"))
    assert view.store.auto_review_overrides == [Row(None, "max"), Row("@HubGan", "deep")]
    assert view.store.auto_review_depth("hubgan", "other") == "deep"

    me_line.findChild(QPushButton).click()
    assert view.store.auto_review_overrides == [Row("@HubGan", "deep")]
    assert lines.count() == 1
    assert lines.itemAt(0).widget().findChild(QLineEdit).text() == "@HubGan"


def test_every_row_names_its_control_for_a_screen_reader(view):
    """The row's name is a separate label, so an unnamed control reads as a bare
    switch. Every row is checked because the naming is one line in `SettingRow`:
    a control that arrives already named keeps its own, and nothing else can."""
    unnamed = [r for r in view._rows if not r._control.accessibleName()]
    assert not unnamed


def test_the_explain_switch_writes_through_and_reveals(view):
    view._explain.setChecked(True)
    assert view.store.settings_explain is True
    assert all(d.isVisibleTo(view) for d in _details(view))
    view._explain.setChecked(False)
    assert view.store.settings_explain is False
    assert not any(d.isVisibleTo(view) for d in _details(view))


def test_the_runner_row_names_the_opencode_a_spawn_would_run(make_view, monkeypatch):
    """Resolved through the user's shell, as the spawn resolves it: an install only an
    rc or profile puts on PATH is not on this app's, and is still what runs."""
    from diplomat_app import settingsview
    from diplomat_runtime import runner, usagescan

    monkeypatch.setattr(usagescan, "opencode_binary", lambda: "/rc-only/opencode")
    monkeypatch.setattr(settingsview.shutil, "which", lambda name: None)
    view = make_view(agent_runner=runner.OPENCODE)
    assert view._runner_row.summary() == ""
    assert view._runner_row._detail.text().startswith(
        "Spawns run `opencode` (/rc-only/opencode). ")


def test_a_missing_opencode_is_not_promised_to_an_rc(make_view, monkeypatch):
    """The lookup already asked the login and interactive shell, so a miss is not one
    an rc-only install could still fill."""
    from diplomat_app import settingsview
    from diplomat_runtime import runner, usagescan

    monkeypatch.setattr(usagescan, "opencode_binary", lambda: None)
    monkeypatch.setattr(settingsview.shutil, "which", lambda name: None)
    view = make_view(agent_runner=runner.OPENCODE)
    assert view._runner_row._summary.text() == (
        "Neither your login shell nor this app's PATH has an `opencode` executable — "
        "check it if spawned runs finish instantly without doing anything.")


def test_the_headless_row_opens_on_the_stored_choice_and_writes_a_json_bool(make_view):
    """A bool, and under this key: macOS reads the same file and reads nothing else."""
    from diplomat_runtime import appconfig

    view = make_view()
    picker = view._headless_picker
    assert view._headless_row in view._rows
    assert picker.accessibleName() == "How a spawn runs"
    assert picker.value() == "windowed"

    picker._group.button(1).click()
    assert json.loads(appconfig.path().read_text())["agentHeadless"] is True
    assert make_view()._headless_picker.value() == "headless"
    picker._group.button(0).click()
    assert json.loads(appconfig.path().read_text())["agentHeadless"] is False

    view._explain.setChecked(True)
    assert view._headless_row._detail.isVisibleTo(view)
    assert "`diplomat-*` socket" in view._headless_row._detail.text()


_NO_TMUX = "Headless needs tmux. Until then agents open windowed."


@pytest.mark.parametrize("headless,tmux,line", [
    (False, None, ""),
    (True, "/usr/bin/tmux", ""),
    (True, None, _NO_TMUX),
])
def test_the_headless_row_warns_only_of_a_headless_choice_with_no_tmux(
        make_view, monkeypatch, headless, tmux, line):
    from diplomat_app import settingsview

    real_which = settingsview.shutil.which
    monkeypatch.setattr(settingsview.shutil, "which",
                        lambda n: tmux if n == "tmux" else real_which(n))
    view = make_view(agent_headless=headless)
    assert view._headless_row.summary() == line
    assert view._headless_picker._group.button(1).text() == (
        "Headless" if tmux else "Headless (needs tmux)")

    view._headless_picker._group.button(0).click()
    assert view._headless_row.summary() == ""
    view._headless_picker._group.button(1).click()
    assert view._headless_row.summary() == ("" if tmux else _NO_TMUX)


def test_the_allocator_card_leaves_the_idle_limits_to_the_devices_screen(view):
    from diplomat_app.widgets import SliderSetting

    assert view._alloc_row.parentWidget().findChildren(SliderSetting) == []


def _other_repo_rows(view) -> list[list[str]]:
    from PySide6.QtWidgets import QLabel

    out = []
    for i in range(view._other_repos_list.count()):
        row = view._other_repos_list.itemAt(i).widget()
        out.append([w.toolTip() or w.text() for w in row.findChildren(QLabel)])
    return out


def test_other_repos_are_added_named_by_their_remote_and_removed(view, tmp_path, monkeypatch):
    import subprocess

    from PySide6.QtWidgets import QFileDialog, QPushButton

    radon = tmp_path / "radon"
    radon.mkdir()
    subprocess.run(["git", "-C", str(radon), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(radon), "remote", "add", "origin",
                    "git@github.com:software-mansion/radon.git"], check=True)
    plain = tmp_path / "plain"
    plain.mkdir()
    assert _other_repo_rows(view) == [] and view._other_repos_pill.text() == ""

    for picked in (radon, plain, radon):  # the second pick of radon is a no-op
        monkeypatch.setattr(QFileDialog, "getExistingDirectory",
                            staticmethod(lambda *a, p=picked: str(p)))
        view._add_other_repo()
    assert view.store.other_repo_paths == [str(radon), str(plain)]
    assert _other_repo_rows(view) == [["software-mansion/radon", str(radon)],
                                      ["⚠ No GitHub or GitLab remote", str(plain)]]
    assert view._other_repos_pill.text() == "check this"
    assert [r.repo for r in view.store.local_repos] == ["argent", "radon"], \
        "the repo root comes first"

    plain_row = view._other_repos_list.itemAt(1).widget()
    plain_row.findChild(QPushButton).click()
    assert view.store.other_repo_paths == [str(radon)]
    assert view._other_repos_pill.text() == "1 repo"


def test_other_repos_persist_and_resolve_again_at_start(make_view, tmp_path):
    view = make_view(other_repo_paths=[str(tmp_path / "gone")])
    assert _other_repo_rows(view) == [["⚠ Folder not found", str(tmp_path / "gone")]]
    from diplomat_app.store import Store

    assert Store().other_repo_paths == [str(tmp_path / "gone")]


def _row_of(control):
    from diplomat_app.widgets import SettingRow

    row = control.parent()
    while not isinstance(row, SettingRow):
        row = row.parent()
    return row


def test_the_comms_settings_have_no_batch_sliders(make_view):
    """A conversation's pings of one poll are one triage: there is no batch to size or
    wait out, and what an earlier build saved for one reaches nothing."""
    from diplomat_app.store import app_settings
    from diplomat_app.widgets import SliderSetting

    app_settings().setValue("commsBatchSize", 5)
    app_settings().setValue("commsFlushAfterSecs", 60)
    view = make_view()
    assert _row_of(view._sw_comms_bumps).parent().findChildren(SliderSetting) == []
    assert {"Batch size", "Batch interval"}.isdisjoint(
        r._control.accessibleName() for r in view._rows)
    assert {"batchSize", "flushAfterSecs"}.isdisjoint(view.store.comms_settings_payload())

def test_the_keywords_hint_names_the_wildcard(view):
    assert "a * ending a word" in _row_of(view._comms_keywords)._detail.text()


def test_the_keywords_field_shows_the_format_while_empty(view):
    assert view._comms_keywords.placeholderText() == "deploy, release train, argent*"


def test_a_triage_model_never_picked_shows_comms_jsons_as_its_placeholder(
        make_view, monkeypatch):
    monkeypatch.setattr(comms, "tunables", lambda: {**core.comms(), "model": "sonnet"})
    field = make_view()._comms_model
    assert (field.text(), field.placeholderText()) == ("", "sonnet")


def test_a_healthy_screen_draws_no_line_under_any_row(make_view, monkeypatch, tmp_path):
    """The line under a row is for live state: a problem, a test result, an update in
    progress. With none of those, every row is its title and its control, and what a
    setting does waits behind Explain."""
    from diplomat_app import deviceallocator, settingsview
    from diplomat_runtime import comms, review

    (tmp_path / ".git").mkdir()
    monkeypatch.delenv("DIPLOMAT_REPO", raising=False)
    monkeypatch.delenv(comms.TOKEN_ENV, raising=False)
    monkeypatch.setattr(review, "repo_path", lambda: str(tmp_path))
    monkeypatch.setattr(settingsview.shutil, "which", lambda name: f"/usr/bin/{name}")
    monkeypatch.setattr(deviceallocator, "package_available", lambda: True)
    monkeypatch.setattr(deviceallocator, "resolve_node", lambda: "/usr/bin/node")
    monkeypatch.delenv("DIPLOMAT_PIPELINE_SECS", raising=False)
    view = make_view(update_state={"phase": "idle", "commit": "abc1234", "branch": "main",
                                   "upstream": "origin/main", "ahead": 0, "behind": 0})
    # But the PIPELINE card's, whose one-liners read as its macOS twin's do.
    pipeline_rows = {view._pipeline_row, view._pipeline_teams_row, view._pipeline_login_row,
                     view._pipeline_scope_row,
                     *(_row_of(w) for w in (view._pipeline_roots, view._sw_pipeline_rate,
                                            view._sw_pipeline_mirror_github,
                                            view._sw_pipeline_mirror_linear,
                                            view._sw_pipeline_mirror_gitlab,
                                            view._sw_pipeline_fix, view._sw_pipeline_fast,
                                            view._pipeline_limits, view._sw_pipeline_merge,
                                            view._sw_pipeline_fracture))}
    assert [(r._control.accessibleName(), r.summary()) for r in view._rows
            if r.summary() and r not in pipeline_rows] == []
    assert [view._pipeline_teams_row.summary(), view._pipeline_login_row.summary()] == [
        "None: repo roots only", "Not signed in"]
    assert "palette(mid)" in view._pipeline_login_row._summary.styleSheet()
    assert str(tmp_path) in view._repo_row._detail.text()
    assert "Devices screen" in view._alloc_row._detail.text()


@pytest.mark.parametrize("ahead,behind,line", [
    (0, 0, ""),
    (0, 2, "abc1234 on main · upstream origin/main"),
    (1, 0, "abc1234 on main · upstream origin/main · 1 local ahead"),
])
def test_the_update_line_is_drawn_only_when_there_is_something_to_pull_or_keep(
        view, ahead, behind, line):
    view.store.update_state = {"phase": "idle", "commit": "abc1234", "branch": "main",
                               "upstream": "origin/main", "ahead": ahead,
                               "behind": behind}
    view._refresh_update_ui()
    assert view._update_row.summary() == line
    assert view._update_row._summary.isVisibleTo(view) is bool(line)


@pytest.mark.parametrize("state,copyable", [
    ({"phase": "error", "error": "git merge: exit 1"}, True),
    ({"phase": "idle", "commit": "abc1234", "error": "git fetch: exit 128"}, True),
    ({"phase": "idle", "commit": "abc1234", "branch": "main", "upstream": "origin/main",
      "ahead": 0, "behind": 2}, False),
    ({"phase": "updating", "step": "pulling from origin…"}, False),
])
def test_copy_error_is_offered_with_an_error_and_copies_its_line(view, state, copyable):
    from PySide6.QtGui import QGuiApplication

    view.store.update_state = state
    view._refresh_update_ui()
    assert view._update_copy.isVisibleTo(view) is copyable
    if copyable:
        QGuiApplication.clipboard().clear()
        view._update_copy.click()
        assert QGuiApplication.clipboard().text() == state["error"]


def test_the_slack_options_are_drawn_only_while_slack_is_watched(make_view, monkeypatch):
    """Like the verdict rows: nothing under the switch acts until the watcher runs."""
    monkeypatch.setattr(Store, "run_comms_poll_async", lambda self: None)
    view = make_view(comms_enabled=False)
    nested = [view._comms_keywords, view._comms_allow, view._sw_comms_requests,
              view._sw_comms_notify, view._comms_model, view._comms_test]
    assert view._comms_row.isVisibleTo(view)
    assert not any(w.isVisibleTo(view) for w in nested)

    view._sw_comms.setChecked(True)
    assert all(w.isVisibleTo(view) for w in nested)
    view._sw_comms.setChecked(False)
    assert not any(w.isVisibleTo(view) for w in nested)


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
    from PySide6.QtCore import Qt
    from PySide6.QtWidgets import QApplication

    panel._set_screen("settings")
    panel.setWindowState(Qt.WindowState.WindowMinimized)
    for _ in range(3):
        QApplication.processEvents()
    assert panel.isMinimized()
    assert panel._screen == "settings"


def test_the_username_override_says_a_gitlab_root_is_not_its_to_scope(view):
    """In a GitLab root "me" is glab's user, whatever the override says."""
    assert "GitLab repo root “me” is `glab`'s user" in view._identity_row._detail.text()


def _pipeline_view(make_view, monkeypatch, **settings):
    synced: list[bool] = []
    monkeypatch.setattr(Store, "run_pipeline_sync_async",
                        lambda self: synced.append(self.pipeline_enabled))
    monkeypatch.setattr(Store, "run_autofix_poll_async", lambda self: None)
    return make_view(**settings), synced


def test_the_pipeline_options_are_drawn_only_while_it_runs(make_view, monkeypatch):
    view, synced = _pipeline_view(make_view, monkeypatch)
    nested = [view._pipeline_roots, view._sw_pipeline_rate, view._sw_pipeline_mirror_github,
              view._sw_pipeline_mirror_linear, view._sw_pipeline_mirror_gitlab,
              view._sw_pipeline_fix, view._sw_pipeline_fast,
              view._pipeline_limits, view._sw_pipeline_merge, view._sw_pipeline_fracture,
              view._pipeline_teams, view._pipeline_login_row]
    assert view._pipeline_row.isVisibleTo(view)
    assert not any(w.isVisibleTo(view) for w in nested)
    assert view._pipeline_pill.text() == "off"

    view._sw_pipeline.setChecked(True)
    assert view.store.pipeline_enabled
    assert all(w.isVisibleTo(view) for w in nested)
    assert synced == [True]
    view._sw_pipeline.setChecked(False)
    assert not view.store.pipeline_enabled
    assert not any(w.isVisibleTo(view) for w in nested)
    assert synced == [True]


@pytest.mark.parametrize("switch, setting", [
    ("_sw_pipeline_rate", "pipeline_rate"),
    ("_sw_pipeline_mirror_github", "pipeline_mirror_github"),
    ("_sw_pipeline_mirror_linear", "pipeline_mirror_linear"),
    ("_sw_pipeline_mirror_gitlab", "pipeline_mirror_gitlab"),
    ("_sw_pipeline_fix", "pipeline_fix"),
    ("_sw_pipeline_fast", "pipeline_fast_track"),
    ("_sw_pipeline_merge", "pipeline_merge"),
    ("_sw_pipeline_fracture", "pipeline_fracture"),
])
def test_a_pipeline_switch_writes_through_and_syncs_when_turned_on(make_view, monkeypatch,
                                                                   switch, setting):
    view, synced = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    getattr(view, switch).setChecked(True)
    assert getattr(Store(), setting) is True
    assert synced == [True]
    getattr(view, switch).setChecked(False)
    assert getattr(Store(), setting) is False
    assert synced == [True]


def test_the_pipeline_rows_read_as_their_macos_twins_do(make_view, monkeypatch):
    """The titles and lines of SettingsView.swift's PIPELINE card, word for word."""
    monkeypatch.delenv("DIPLOMAT_PIPELINE_SECS", raising=False)
    view, _ = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    rows = [_row_of(w) for w in (view._sw_pipeline_rate, view._sw_pipeline_fix,
                                 view._sw_pipeline_fast, view._sw_pipeline_merge,
                                 view._sw_pipeline_fracture, view._sw_pipeline_mirror_github,
                                 view._sw_pipeline_mirror_linear,
                                 view._sw_pipeline_mirror_gitlab)] + [view._pipeline_scope_row]
    assert [(r._control.accessibleName(), r.summary()) for r in rows] == [
        ("Rate issues and PRs", "Risk and complexity, by claude, kept on this machine"),
        ("Open fix PRs",
         "Queues an agent that fixes each issue within its repo's fast-track limit, and each you "
         "take over"),
        ("Fast-track my PRs",
         "Labels diplomat:fast-track each PR of yours within its repo's limit that closes a "
         "candidate issue, or that you take over, and reviews it until clean"),
        ("Merge cleared PRs",
         "Merges past the review requirement with admin rights (gh pr merge --admin): "
         "no person approves the PR first"),
        ("Split big issues",
         "Each sync splits one issue more complex than its repo's limit into low-complexity "
         "child issues"),
        ("Mirror ratings to GitHub",
         "Writes each rating as risk: and complexity: labels on the GitHub items picked below"),
        ("Mirror ratings to Linear",
         "Writes each rating as risk: and complexity: labels on the Linear issues picked below"),
        ("Mirror ratings to GitLab",
         "Writes each rating as risk: and complexity: labels on the GitLab items picked below"),
        ("Mirror onto", "Which rated items get the labels"),
    ]
    limits = _row_of(view._pipeline_limits)
    assert (limits._control.accessibleName(), limits.summary(), limits._detail.text()) == (
        "Fast-track limits",
        "The highest rating each repo's fast track fixes, reviews and merges, and how deep its "
        "runs go",
        "Low/low and deep unless set. Risk asks before it goes to high, and a PR its diff floor "
        "holds at high risk still goes down the fast track only taken over. Depth is the Fix "
        "issues and Review PRs depth its fix and review "
        "runs are asked at. A Linear team's issues go by the repo it maps to. On a GitLab root it "
        "only sorts issues into Fast and Human: nothing there is fixed, fast-tracked or merged.")
    assert rows[0]._detail.text() == (
        "A few unrated items a sync, each rated low, medium or high for risk and complexity "
        "by one claude call with read-only tools in its repo's checkout and the item's text "
        "as data. Each rating is kept on this machine, and goes on the tracker as labels only "
        "where Mirror ratings says; someone else's PR is not rated. Labels already on an item "
        "rate it, or raise the rating kept for it, never lower it; a PR's diff can only raise "
        "one.")
    assert rows[-1]._detail.text() == (
        "My PRs: your own PRs. My PRs and issues: also the issues you opened or are assigned. "
        "All rated items: every rated item Diplomat may write to. A sync labels a few ratings "
        "it has not labelled yet, your PRs first, then the newest. Higher labels a person put "
        "on stay, and raise the rating; a mirror switched off leaves the labels it wrote.")
    assert [b.text() for b in view._pipeline_scope._group.buttons()] == [
        "My PRs", "My PRs and issues", "All rated items"]
    assert (" Its ratings are kept on this machine, and the rest of its state is the trackers' "
            "diplomat: labels. ") in view._pipeline_row._detail.text()
    assert (" everything else is read and shown. On a GitLab root it only rates and labels. "
            "The agent work it asks for waits ") in view._pipeline_row._detail.text()
    assert rows[2]._detail.text().startswith(
        "Only your own PRs from the repo itself into its default branch that close only "
        "candidate issues: the fixes the pipeline asks for.")
    assert rows[2]._detail.text().endswith(" Off, no PR on the fast track is reviewed, cleared or merged.")
    assert rows[3]._detail.text().startswith(
        "A cleared PR is merged only while Fast-track my PRs is on and none of the holds in "
        "docs/pipeline.md applies to it, checked again right before the merge. One behind "
        "its base has the base merged into it first, one PR per repo at a time.")
    assert view._pipeline_row.summary() == (
        "Every 5m, the open issues and PRs of the GitHub and GitLab repo roots and the Linear "
        "teams below")
    assert [view._pipeline_teams_row._control.accessibleName(),
            view._pipeline_login_row._control.accessibleName()] == ["Linear teams",
                                                                    "Linear login"]


def test_the_first_row_under_the_pipeline_switches_it_per_root(make_view, monkeypatch):
    """Each root named as its limit row is; switched back on, it syncs at once."""
    roots = [LocalRepo("o", "r", "/src/r"),
             LocalRepo("o", "r", "/src/olab", host="gitlab.example.com")]
    monkeypatch.setattr(review, "repo_roots", lambda: roots)
    view, synced = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    row = _row_of(view._pipeline_roots)
    inner = row.parentWidget().layout().itemAt(1).layout()
    assert (inner.itemAt(0).widget(), inner.itemAt(1).widget()) == (
        row, _row_of(view._sw_pipeline_rate))
    assert (row._control.accessibleName(), row.summary(), row._detail.text()) == (
        "Repos", "The repo roots it reads and acts on",
        "Every root is on until one is switched off; a root added after that starts off. One "
        "switched off is not read, nor are the Linear teams mapped to it, and the pipeline's "
        "queued work there is withdrawn.")
    switches = view._pipeline_root_switches
    assert [(k, sw.accessibleName(), sw.isChecked()) for k, sw in switches.items()] == [
        ("o/r", "o/r", True), ("gitlab.example.com/o/r", "gitlab.example.com/o/r", True)]
    switches["gitlab.example.com/o/r"].setChecked(False)
    assert (Store().pipeline_roots, synced) == ({"o/r"}, [])
    switches["gitlab.example.com/o/r"].setChecked(True)
    assert (Store().pipeline_roots, synced) == ({"o/r", "gitlab.example.com/o/r"}, [True])
    roots.append(LocalRepo("a", "b", "/src/b"))
    view.store.local_repos_changed.emit()
    assert [(k, sw.isChecked()) for k, sw in view._pipeline_root_switches.items()] == [
        ("o/r", True), ("gitlab.example.com/o/r", True), ("a/b", False)]


def _limit_sliders(view) -> dict:
    """Each root's ``(complexity, risk)``: their badges and their slider ranges."""
    return {key: tuple((s.badge(), s.minimum(), s.maximum()) for s in pair.values())
            for key, pair in view._pipeline_limit_sliders.items()}


def test_each_root_has_a_complexity_and_a_risk_slider_on_its_limit(make_view, monkeypatch):
    """Each is keyed by its root's key, and named by its label: a
    GitLab root by its host where a root of its slug is on GitHub too."""
    monkeypatch.setattr(review, "repo_roots", lambda: [
        LocalRepo("o", "r", "/src/r"), LocalRepo("Acme", "App", "/src/app"),
        LocalRepo("group/sub", "r", "/src/lab", host="gitlab.example.com"),
        LocalRepo("o", "r", "/src/olab", host="gitlab.example.com")])
    Store().set_pipeline_limit("acme/app", {"risk": "medium", "complexity": "high"})
    Store().set_pipeline_limit("gitlab.example.com/group/sub/r",
                               {"risk": "low", "complexity": "medium"})
    view, _ = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    assert _limit_sliders(view) == {"o/r": (("low", 0, 2), ("low", 0, 2)),
                                    "acme/app": (("high", 0, 2), ("medium", 0, 2)),
                                    "gitlab.example.com/group/sub/r": (("medium", 0, 2),
                                                                       ("low", 0, 2)),
                                    "gitlab.example.com/o/r": (("low", 0, 2), ("low", 0, 2))}
    rows = [view._pipeline_limits_list.itemAt(i).widget()
            for i in range(view._pipeline_limits_list.count())]
    assert [r.layout().itemAtPosition(0, 0).widget().text() for r in rows] == [
        "o/r", "Acme/App", "group/sub/r", "gitlab.example.com/o/r"]


def test_a_gitlab_roots_limit_slider_writes_its_key(make_view, monkeypatch):
    """Not its slug, which a GitHub root of that name is limited by."""
    lab = LocalRepo("o", "r", "/src/olab", host="gitlab.example.com")
    monkeypatch.setattr(review, "repo_roots", lambda: [LocalRepo("o", "r", "/src/r"), lab])
    view, synced = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    complexity, _risk = view._pipeline_limit_sliders[lab.key].values()
    complexity._slider.setValue(2)
    assert (Store().pipeline_limits, synced) == (
        {"gitlab.example.com/o/r": {"risk": "low", "complexity": "high"}}, [True])
    assert json.loads((pipeline.pipeline_dir() / "control.json").read_text())["limits"] == {
        "gitlab.example.com/o/r": {"risk": "low", "complexity": "high"}}


def test_moving_a_limit_slider_writes_it_through_and_syncs(make_view, monkeypatch):
    monkeypatch.setattr(review, "repo_roots", lambda: [LocalRepo("o", "r", "/src/r")])
    view, synced = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    complexity, risk = view._pipeline_limit_sliders["o/r"].values()
    complexity._slider.setValue(1)
    assert (Store().pipeline_limits, synced) == (
        {"o/r": {"risk": "low", "complexity": "medium"}}, [True])
    epoch = view.store._pipeline_epoch
    risk._slider.setValue(1)
    complexity._slider.setValue(0)
    assert (Store().pipeline_limits, synced) == (
        {"o/r": {"risk": "medium", "complexity": "low"}}, [True, True, True])
    assert view.store._pipeline_epoch == epoch + 1
    assert complexity.badge() == "low"


def test_risk_goes_to_high_only_once_confirmed_asked_when_the_slider_is_let_go(make_view,
                                                                            monkeypatch):
    from PySide6.QtWidgets import QApplication
    monkeypatch.setattr(review, "repo_roots", lambda: [LocalRepo("O", "R", "/src/r")])
    Store().set_pipeline_limit("o/r", {"risk": "medium", "complexity": "low"})
    view, synced = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    asked: list[str] = []
    answer = [False]
    view.confirm_high_risk = lambda named: asked.append(named) or answer[0]
    risk = view._pipeline_limit_sliders["o/r"]["risk"]
    medium = {"o/r": {"risk": "medium", "complexity": "low"}}

    def move(*to: int) -> list[str]:
        for at in to:
            risk._slider.setValue(at)
        during = list(asked)
        QApplication.processEvents()
        return during

    assert (move(2), asked, Store().pipeline_limits, risk.badge(), synced) == (
        [], ["O/R"], medium, "medium", [])
    answer[0] = True
    move(2, 2)
    assert (asked, Store().pipeline_limits, risk.badge(), synced) == (
        ["O/R", "O/R"], {"o/r": {"risk": "high", "complexity": "low"}}, "high", [True])
    # Lowered with no question, nor one for high left before it was asked.
    move(0)
    Store().set_pipeline_limit("o/r", medium["o/r"])
    move(2, 0)
    assert (asked, Store().pipeline_limits) == (
        ["O/R", "O/R"], {"o/r": {"risk": "low", "complexity": "low"}})
    # Dragged there: asked only once let go.
    Store().set_pipeline_limit("o/r", medium["o/r"])
    risk._slider.setSliderDown(True)
    assert move(2) == ["O/R", "O/R"] and asked == ["O/R", "O/R"]
    risk._slider.setSliderDown(False)
    QApplication.processEvents()
    assert (asked, Store().pipeline_limits) == (
        ["O/R", "O/R", "O/R"], {"o/r": {"risk": "high", "complexity": "low"}})


def test_each_github_root_has_a_depth_slider_over_the_depth_ladder(make_view, monkeypatch):
    """Deep unless set; a GitLab root has none."""
    monkeypatch.setattr(review, "repo_roots", lambda: [
        LocalRepo("o", "r", "/src/r"), LocalRepo("Acme", "App", "/src/app"),
        LocalRepo("group/sub", "r", "/src/lab", host="gitlab.example.com")])
    Store().set_pipeline_depth("acme/app", "max")
    view, _ = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    assert {key: (s.badge(), s.minimum(), s.maximum(), s._slider.accessibleName())
            for key, s in view._pipeline_depth_sliders.items()} == {
        "o/r": ("deep", 0, 3, "o/r depth"), "acme/app": ("max", 0, 3, "Acme/App depth")}


def test_moving_a_depth_slider_writes_it_through_and_starts_no_sync(make_view, monkeypatch):
    monkeypatch.setattr(review, "repo_roots", lambda: [LocalRepo("O", "R", "/src/r")])
    Store().set_pipeline_limit("o/r", {"risk": "medium", "complexity": "high"})
    view, synced = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    depth = view._pipeline_depth_sliders["o/r"]
    depth._slider.setValue(review.depth_ids().index("standard"))
    assert (Store().pipeline_depths, synced, depth.badge()) == (
        {"o/r": "standard"}, [], "standard")
    depth._slider.setValue(0)
    assert (Store().pipeline_depths, synced, Store().pipeline_limits) == (
        {"o/r": "quick"}, [], {"o/r": {"risk": "medium", "complexity": "high"}})


def test_the_limit_rows_follow_the_roots(make_view, monkeypatch):
    roots = [LocalRepo("group/sub", "r", "/src/lab", host="gitlab.example.com")]
    monkeypatch.setattr(review, "repo_roots", lambda: roots)
    view, _ = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    assert (list(view._pipeline_limit_sliders), list(view._pipeline_depth_sliders)) == (
        ["gitlab.example.com/group/sub/r"], [])
    roots.append(LocalRepo("o", "r", "/src/r"))
    view.store.local_repos_changed.emit()
    assert (list(view._pipeline_limit_sliders), list(view._pipeline_depth_sliders)) == (
        ["gitlab.example.com/group/sub/r", "o/r"], ["o/r"])
    assert view._pipeline_limits_list.count() == 2
    roots[1:] = [LocalRepo("a", "b", "/src/b")]
    view.store.local_repos_changed.emit()
    assert (list(view._pipeline_limit_sliders), list(view._pipeline_depth_sliders)) == (
        ["gitlab.example.com/group/sub/r", "a/b"], ["a/b"])


def test_mirror_onto_is_drawn_only_while_a_mirror_is_on(make_view, monkeypatch):
    view, _ = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    row = view._pipeline_scope_row
    assert not row.isVisibleTo(view)
    view._sw_pipeline_mirror_linear.setChecked(True)
    assert row.isVisibleTo(view)
    view._sw_pipeline_mirror_github.setChecked(True)
    view._sw_pipeline_mirror_linear.setChecked(False)
    assert row.isVisibleTo(view)
    view._sw_pipeline_mirror_github.setChecked(False)
    assert not row.isVisibleTo(view)
    view._sw_pipeline_mirror_gitlab.setChecked(True)
    assert row.isVisibleTo(view)
    view._sw_pipeline_mirror_gitlab.setChecked(False)
    assert not row.isVisibleTo(view)
    for mirror in ("pipeline_mirror_github", "pipeline_mirror_gitlab"):
        again = make_view(pipeline_enabled=True, **{mirror: True})
        assert again._pipeline_scope_row.isVisibleTo(again)


def test_mirror_onto_opens_on_the_stored_scope_and_writes_through(make_view, monkeypatch):
    view, synced = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True,
                                  pipeline_mirror_scope="mine")
    assert view._pipeline_scope.value() == "mine"
    view._pipeline_scope._group.button(2).click()
    assert Store().pipeline_mirror_scope == "all"
    assert json.loads((pipeline.pipeline_dir() / "control.json").read_text()
                      )["mirrorScope"] == "all"
    assert synced == [True]
    view._pipeline_scope._group.button(0).click()
    assert Store().pipeline_mirror_scope == "prs"
    assert synced == [True]


def test_the_linear_teams_line_reports_what_it_cannot_read(make_view, monkeypatch):
    view, _ = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    row = _row_of(view._pipeline_teams)
    view._pipeline_teams.setText("ENG=o/r, ops; X=y")
    assert view.store.pipeline_linear_teams_raw == "ENG=o/r, ops; X=y"
    assert row.summary() == "Not KEY=owner/repo, so not tracked: ops, X=y"
    view._pipeline_teams.setText("eng=o/r\nOPS=o/other")
    assert row.summary() == "ENG → o/r · OPS → o/other"
    view._pipeline_teams.setText("")
    assert row.summary() == "None: repo roots only"


def _whoami(monkeypatch, saved: list) -> list:
    """``pipeline.linear_whoami`` answering the last of ``saved``; returns its calls."""
    from diplomat_runtime import pipeline

    calls = []
    monkeypatch.setattr(pipeline, "linear_whoami",
                        lambda: calls.append(1) or (saved[-1] if saved else None))
    return calls


def _settle(view) -> None:
    from PySide6.QtWidgets import QApplication

    assert view.store.wait_for_background() == []
    QApplication.processEvents()


def _arrives(probe) -> None:
    """Waits for ``probe()``, the signals a worker emitted landing meanwhile."""
    import time

    from PySide6.QtWidgets import QApplication

    deadline = time.monotonic() + 10
    while not probe():
        assert time.monotonic() < deadline
        QApplication.processEvents()
        time.sleep(0.01)


_PAGE = ("https://linear.app/oauth/authorize?client_id=c&redirect_uri="
         "http%3A%2F%2F127.0.0.1%3A29170%2Flinear%2Fcallback&scope=read%20write&state=s")


def _browser(monkeypatch) -> list[str]:
    """``QDesktopServices.openUrl`` as settingsview reaches it, opening nothing; returns
    the pages it was asked to open."""
    from diplomat_app import settingsview

    asked = []
    monkeypatch.setattr(settingsview.QDesktopServices, "openUrl",
                        lambda url: asked.append(bytes(url.toEncoded()).decode()) or True)
    return asked


def test_the_linear_login_row_says_who_is_signed_in(make_view, monkeypatch):
    from diplomat_runtime import pipeline

    saved: list = []
    _whoami(monkeypatch, saved)
    view, _ = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    row, button = view._pipeline_login_row, view._linear_button
    assert (row.summary(), button.text()) == ("Not signed in", "Sign in…")
    assert "palette(mid)" in row._summary.styleSheet()
    # A problem once a team needs it.
    view._pipeline_teams.setText("ENG=o/r")
    assert row.summary() == "Not signed in"
    assert "#FF3B30" in row._summary.styleSheet()
    monkeypatch.setenv(pipeline.TOKEN_ENV, "lin_api_x")
    view._refresh_pipeline_ui()
    assert row.summary() == "$DIPLOMAT_LINEAR_TOKEN, which wins over the login"
    assert "palette(mid)" in row._summary.styleSheet()
    assert row._detail.text() == (
        "Reads the tracked teams' issues and writes labels and child issues as you. "
        "Use API key… takes a personal API key, which some workspaces need an admin "
        "to allow. Sign in… goes through Linear's MCP server in the browser and needs "
        "no admin, but a sync makes more calls under it, and as its tools cannot list "
        "the issues linking a PR, no PR is merged while teams are set here. The login "
        "is kept in ~/.diplomat/pipeline/linear-login.json, readable by you alone, "
        "and never handed to an agent: a fix gets the issue's text as Diplomat read "
        "it. Sign out forgets it, and asks Linear to revoke a browser sign-in; a key "
        "stays valid until revoked in Linear's settings. $DIPLOMAT_LINEAR_TOKEN, a "
        "personal API key, wins over it. Without a login, the teams set here are "
        "skipped with a notice and GitHub still syncs, but no PR is merged.")


@pytest.mark.parametrize("method, summary", [
    ("key", "Signed in as Ada (Ours) with an API key"),
    ("mcp", "Signed in as Ada (Ours) through Linear's MCP server"),
])
def test_the_linear_login_row_names_how_it_is_signed_in(make_view, monkeypatch, method,
                                                        summary):
    _whoami(monkeypatch, [{"user": "Ada", "organization": "Ours", "method": method}])
    view, _ = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    assert (view._pipeline_login_row.summary(), view._linear_button.text(),
            view._linear_key_button.isVisibleTo(view)) == (summary, "Sign out", False)


def _key_row(view) -> list[bool]:
    """Which of the key line, its Save and Cancel, Use API key… and Sign in… (or Cancel,
    or Sign out) are drawn."""
    return [w.isVisibleTo(view) for w in (view._linear_key, view._linear_key_save,
                                          view._linear_key_cancel, view._linear_key_button,
                                          view._linear_button)]


def test_a_key_is_typed_hidden_and_checked_off_the_ui_thread(make_view, monkeypatch):
    """Its failure leaves the line open with the key; the check's own answer says who is
    signed in, never a sync applied meanwhile."""
    import threading

    from PySide6.QtWidgets import QLineEdit

    from diplomat_runtime import pipeline

    me = {"user": "Ada", "organization": "Ours", "method": "key"}
    saved: list = []
    asked = _whoami(monkeypatch, saved)
    back = threading.Event()
    keys = []
    answers = [(None, "Linear answered HTTP 401: Authentication required"), (me, "")]

    def login_key(key):
        keys.append(key)
        assert back.wait(10)
        back.clear()
        answer = answers.pop(0)
        saved.extend([answer[0]] if answer[0] else [])
        return answer

    monkeypatch.setattr(pipeline, "linear_login_key", login_key)
    view, synced = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    row, line, save = view._pipeline_login_row, view._linear_key, view._linear_key_save
    assert _key_row(view) == [False, False, False, True, True]
    assert (view._linear_key_button.text(), view._linear_button.text()) == ("Use API key…",
                                                                            "Sign in…")
    view._linear_key_button.click()
    assert _key_row(view) == [True, True, True, False, False]
    assert line.echoMode() == QLineEdit.EchoMode.Password
    line.setText("lin_api_bad")
    line.returnPressed.emit()
    assert (row.summary(), line.isEnabled(), save.isEnabled(),
            view._linear_key_cancel.isEnabled()) == ("Checking the key with Linear…",
                                                     False, False, False)
    view.store.pipeline_sync_applied.emit()
    back.set()
    _settle(view)
    assert keys == ["lin_api_bad"]
    assert (row.summary(), _key_row(view), line.text(), line.isEnabled()) == (
        "Linear answered HTTP 401: Authentication required",
        [True, True, True, False, False], "lin_api_bad", True)
    assert "#FF3B30" in row._summary.styleSheet()
    assert synced == []

    line.setText("lin_api_good")
    save.click()
    back.set()
    _settle(view)
    assert keys == ["lin_api_bad", "lin_api_good"]
    assert (row.summary(), view._linear_button.text(), _key_row(view), line.text()) == (
        "Signed in as Ada (Ours) with an API key", "Sign out",
        [False, False, False, False, True], "")
    assert synced == [True]
    assert asked == [1, 1, 1]


def test_cancel_closes_the_key_line_forgetting_the_key_and_its_failure(make_view,
                                                                       monkeypatch):
    from diplomat_runtime import pipeline

    _whoami(monkeypatch, [])
    keys = []
    monkeypatch.setattr(pipeline, "linear_login_key",
                        lambda key: keys.append(key) or (None, "Linear answered HTTP 401"))
    view, synced = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    row, line = view._pipeline_login_row, view._linear_key
    view._linear_key_button.click()
    line.setText("lin_api_x")
    view._linear_key_save.click()
    _settle(view)
    assert row.summary() == "Linear answered HTTP 401"
    view._linear_key_cancel.click()
    assert (_key_row(view), line.text(), row.summary()) == (
        [False, False, False, True, True], "", "Not signed in")
    assert keys == ["lin_api_x"]
    assert synced == []


def test_a_sign_in_waits_off_the_ui_thread_and_its_failure_stays_until_the_next(
        make_view, monkeypatch):
    import threading

    me = {"user": "Ada", "organization": "Ours", "method": "mcp"}
    saved: list = []
    _whoami(monkeypatch, saved)
    back = threading.Event()
    answers = [(None, "Linear refused the sign-in: invalid_grant"), (me, "")]

    def login(self, cancelled, page):
        assert back.wait(10)
        back.clear()
        answer = answers.pop(0)
        saved.extend([answer[0]] if answer[0] else [])
        return answer

    monkeypatch.setattr(Store, "linear_login", login)
    view, synced = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    row, button = view._pipeline_login_row, view._linear_button
    button.click()
    assert (row.summary(), button.text(), button.isEnabled(), _key_row(view)) == (
        "Waiting for the browser…", "Cancel", True, [False, False, False, False, True])
    back.set()
    _settle(view)
    assert (row.summary(), button.text()) == ("Linear refused the sign-in: invalid_grant",
                                              "Sign in…")
    assert "#FF3B30" in row._summary.styleSheet()
    assert synced == []

    button.click()
    assert row.summary() == "Waiting for the browser…"
    back.set()
    _settle(view)
    assert (row.summary(), button.text()) == (
        "Signed in as Ada (Ours) through Linear's MCP server", "Sign out")
    assert synced == [True]


def test_who_is_signed_in_is_read_again_once_a_sync_is_applied(make_view, monkeypatch):
    """A sync forgets the login once Linear refuses its refresh."""
    saved = [{"user": "Ada", "organization": "Ours", "method": "mcp"}]
    asked = _whoami(monkeypatch, saved)
    view, _ = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    row, button = view._pipeline_login_row, view._linear_button
    saved.clear()
    view.store.pipeline_changed.emit()
    assert row.summary() == "Signed in as Ada (Ours) through Linear's MCP server"
    view.store._pipeline_synced.emit({"error": "gh: rate limited", "forced": {}})
    assert (row.summary(), button.text()) == ("Not signed in", "Sign in…")
    assert asked == [1, 1]


def test_cancel_stops_the_sign_in_and_says_nothing_failed(make_view, monkeypatch):
    """Nor opens a page the core names after it."""
    import threading

    _whoami(monkeypatch, [])
    opened = _browser(monkeypatch)
    stopped = threading.Event()

    def login(self, cancelled, page):
        assert stopped.wait(10)
        page(_PAGE)
        return None, "Linear sign-in was cancelled"

    monkeypatch.setattr(Store, "stop_linear_login", lambda self: stopped.set())
    monkeypatch.setattr(Store, "linear_login", login)
    view, synced = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    row, button = view._pipeline_login_row, view._linear_button
    button.click()
    button.click()
    assert stopped.is_set()
    assert (button.text(), button.isEnabled()) == ("Cancel", False)
    _settle(view)
    assert opened == []
    assert (row.summary(), button.text(), button.isEnabled()) == ("Not signed in",
                                                                  "Sign in…", True)
    assert synced == []


def test_a_sign_in_hands_its_page_to_the_desktop_and_copy_link_to_the_clipboard(
        make_view, monkeypatch):
    import threading

    from PySide6.QtGui import QGuiApplication

    _whoami(monkeypatch, [])
    opened = _browser(monkeypatch)
    handing, back = threading.Event(), threading.Event()

    def login(self, cancelled, page):
        assert handing.wait(10)
        handing.clear()
        page(_PAGE)
        assert back.wait(10)
        back.clear()
        return None, "Linear sign-in was not finished in the browser in time"

    monkeypatch.setattr(Store, "linear_login", login)
    view, _ = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    row, button, copy = view._pipeline_login_row, view._linear_button, view._linear_copy
    assert not copy.isVisibleTo(view)
    for _ in range(2):
        button.click()
        assert (row.summary(), copy.isVisibleTo(view), copy.isEnabled()) == (
            "Waiting for the browser…", True, False)
        handing.set()
        _arrives(lambda: copy.isEnabled())
        assert row.summary() == "Waiting for the browser…"
        QGuiApplication.clipboard().clear()
        copy.click()
        assert QGuiApplication.clipboard().text() == _PAGE
        back.set()
        _settle(view)
        assert not copy.isVisibleTo(view)
        assert row.summary() == "Linear sign-in was not finished in the browser in time"
    assert opened == [_PAGE, _PAGE]


def test_a_sign_in_whose_login_is_saved_syncs_whatever_its_core_answered(make_view,
                                                                         monkeypatch):
    """A core killed once it has saved the login."""
    _whoami(monkeypatch, [])
    view, synced = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    view._linear_signing_in = True
    view._on_linear_answered("diplomat-core linear-login failed: ", "",
                             {"user": "Ada", "organization": "Ours"})
    assert view._linear_button.text() == "Sign out"
    assert synced == [True]


def test_the_api_key_line_gives_way_to_a_sign_in_and_its_note(make_view, monkeypatch):
    import threading

    from diplomat_runtime import pipeline

    _whoami(monkeypatch, [])
    monkeypatch.setenv(pipeline.TOKEN_ENV, "lin_api_x")
    back = threading.Event()

    def login(self, cancelled, page):
        assert back.wait(10)
        return None, "Linear refused the sign-in: invalid_grant"

    monkeypatch.setattr(Store, "linear_login", login)
    view, _ = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    row, button = view._pipeline_login_row, view._linear_button
    assert row.summary() == "$DIPLOMAT_LINEAR_TOKEN, which wins over the login"
    button.click()
    assert row.summary() == "Waiting for the browser…"
    back.set()
    _settle(view)
    assert row.summary() == "Linear refused the sign-in: invalid_grant"
    assert "#FF3B30" in row._summary.styleSheet()


def test_a_sign_out_says_what_it_could_not_do(make_view, monkeypatch):
    """Who is signed in is asked as the card is built, after each action and after each
    sync, never on a refresh."""
    import threading

    from diplomat_runtime import pipeline

    saved = [{"user": "Ada", "organization": "Ours"}]
    asked = _whoami(monkeypatch, saved)
    back = threading.Event()
    answers = [(False, "/p/linear-login.json could not be removed"),
               (True, "Linear answered HTTP 500 to the revocation")]

    def logout():
        assert back.wait(10)
        back.clear()
        ok, text = answers.pop(0)
        if ok:
            saved.clear()
        return ok, text

    monkeypatch.setattr(pipeline, "linear_logout", logout)
    view, synced = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    row, button = view._pipeline_login_row, view._linear_button
    view.store.pipeline_changed.emit()
    view._pipeline_teams.setText("ENG=o/r")
    assert asked == [1]
    button.click()
    assert not button.isEnabled()
    # The sign-out's own answer says.
    view.store.pipeline_sync_applied.emit()
    back.set()
    _settle(view)
    assert (row.summary(), button.text()) == ("/p/linear-login.json could not be removed",
                                              "Sign out")
    assert "#FF3B30" in row._summary.styleSheet()
    button.click()
    back.set()
    _settle(view)
    assert (row.summary(), button.text()) == (
        "Signed out, but Linear answered HTTP 500 to the revocation", "Sign in…")
    assert "#FF9500" in row._summary.styleSheet()
    assert asked == [1, 1, 1]
    assert synced == []


def test_the_pipeline_pill_follows_its_sync(make_view, monkeypatch):
    view, _ = _pipeline_view(make_view, monkeypatch, pipeline_enabled=True)
    st = view.store
    assert view._pipeline_pill.text() == "no sync yet"
    st.pipeline_syncing = True
    st.pipeline_changed.emit()
    assert view._pipeline_pill.text() == "syncing"
    st.pipeline_syncing = False
    st.pipeline_result = {"items": [{"id": "a"}, {"id": "b"}]}
    st.pipeline_changed.emit()
    assert view._pipeline_pill.text() == "2 items"
    st.pipeline_error = "gh: rate limited"
    st.pipeline_changed.emit()
    assert view._pipeline_pill.text() == "gh: rate limited"
    assert view._pipeline_row.summary() == "gh: rate limited"


def test_the_diplomat_comments_switch_sits_under_soft_approve_and_writes_through(
        make_view, monkeypatch):
    """Off keeps every root's mark; on starts a poll, which reads from them."""
    polls: list[bool] = []
    monkeypatch.setattr(Store, "run_autofix_poll_async",
                        lambda self: polls.append(self.diplomat_comments_enabled))
    view = make_view()
    switch = view._sw_diplomat_comments
    row = _row_of(switch)
    rows = view._rows
    assert rows.index(row) == rows.index(_row_of(view._sw_soft_approve)) + 1
    assert switch.accessibleName() == "Act on my !Diplomat comments"
    assert row._detail.text() == (
        "A comment of yours from the last 30 days starting with !Diplomat, on a PR or issue in "
        "a repo root and without your 👀, gets 👀 and an agent that does what it asks. Only "
        "your own account's comments count, and only ones nobody else edited. Off, comments "
        "are not read.")
    assert switch.isChecked() is True

    marks = '{"o/r": {"since": "2026-12-01T10:00:00Z", "seen": {}}}'
    view.store._settings.setValue("diplomatCommentReads", marks)
    switch.setChecked(False)
    assert view.store.diplomat_comments_enabled is False
    assert view.store._settings.value("diplomatCommentReads", "", str) == marks
    assert polls == []
    switch.setChecked(True)
    assert view.store.diplomat_comments_enabled is True
    assert polls == [True]
    assert make_view()._sw_diplomat_comments.isChecked() is True


def test_the_automatic_work_card_is_manual_only_with_every_monitor_off(make_view, monkeypatch):
    monkeypatch.setattr(Store, "run_autofix_poll_async", lambda self: None)
    view = make_view(pr_autofix_enabled=False, review_requests_enabled=False)
    assert view._autofix_pill.text() != "manual"
    view._sw_diplomat_comments.setChecked(False)
    assert view._autofix_pill.text() == "manual"