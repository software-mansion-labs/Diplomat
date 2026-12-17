"""The Pipeline page of Settings. Syncs asked for are recorded, not run: a write that
should sync at once and does not is otherwise silent until the next sync period.
"""

from __future__ import annotations

import json
import threading
import time

import pytest
from test_settings_view import _pipeline_view, app, make_view  # noqa: F401 - fixtures

from diplomat_app import settingscustom
from diplomat_app.settingsbind import BAD, NORMAL, WARN
from diplomat_app.store import Store
from diplomat_runtime import pipeline, review
from diplomat_runtime.prref import LocalRepo

pytest.importorskip("PySide6")
from PySide6.QtGui import QGuiApplication  # noqa: E402
from PySide6.QtWidgets import QApplication, QLineEdit  # noqa: E402


@pytest.fixture(autouse=True)
def no_linear_login(monkeypatch):
    monkeypatch.setattr(pipeline, "linear_whoami", lambda: None)


def _page(make_view, monkeypatch, **settings):
    """The screen on its Pipeline page, and ``pipeline_enabled`` at each sync asked."""
    view, synced = _pipeline_view(make_view, monkeypatch, **settings)
    view.select("pipeline")
    return view, synced


def _rows(view) -> list:
    return [row for block in view.page_views["pipeline"].blocks for _rule, row in block.rows]


def _live(view) -> list[str]:
    return [row.row.id for row in _rows(view) if row.isEnabled()]


def _state(view) -> tuple[str, str, bool]:
    state = view.page_views["pipeline"].state
    return state.text(), state.tone, state.isVisibleTo(view)


def _status(row) -> tuple[str, str]:
    return row.status_line.text(), row.status_line.tone


def _control() -> dict:
    return json.loads((pipeline.pipeline_dir() / "control.json").read_text())


# MARK: the switches


def test_the_pipeline_options_are_live_only_while_it_runs(make_view, monkeypatch):
    view, synced = _page(make_view, monkeypatch)
    every = [row.row.id for row in _rows(view)]
    assert every[0] == "pipelineEnabled"
    assert all(row.isVisibleTo(view) for row in _rows(view))
    assert _live(view) == ["pipelineEnabled"]
    assert _state(view) == ("Off", NORMAL, True)

    view.row("pipelineEnabled").input.setChecked(True)
    assert view.store.pipeline_enabled
    # The models wait on Rate, the mirror scope on a mirror, the fix scope on Open fix PRs.
    assert _live(view) == [i for i in every if i not in (
        "pipelineIssueModel", "pipelinePRModel", "pipelineMirrorScope", "pipelineFixScope")]
    assert synced == [True]
    assert _state(view) == ("No sync yet", NORMAL, True)

    view.row("pipelineEnabled").input.setChecked(False)
    assert not view.store.pipeline_enabled
    assert _live(view) == ["pipelineEnabled"]
    assert synced == [True]
    assert _state(view) == ("Off", NORMAL, True)


@pytest.mark.parametrize("row_id, item, setting", [
    ("pipelineRate", None, "pipeline_rate"),
    ("pipelineMirror", "pipelineMirrorGitHub", "pipeline_mirror_github"),
    ("pipelineMirror", "pipelineMirrorLinear", "pipeline_mirror_linear"),
    ("pipelineMirror", "pipelineMirrorGitLab", "pipeline_mirror_gitlab"),
    ("pipelineFix", None, "pipeline_fix"),
    ("pipelineFastTrack", None, "pipeline_fast_track"),
    ("pipelineMerge", None, "pipeline_merge"),
    ("pipelineFracture", None, "pipeline_fracture"),
])
def test_a_pipeline_switch_writes_through_and_syncs_when_turned_on(make_view, monkeypatch,
                                                                   row_id, item, setting):
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True)
    row = view.row(row_id)
    switch = row.checks[item] if item else row.input
    switch.setChecked(True)
    assert getattr(Store(), setting) is True
    assert synced == [True]
    switch.setChecked(False)
    assert getattr(Store(), setting) is False
    assert synced == [True]


def test_the_rate_switch_makes_the_model_rows_live(make_view, monkeypatch):
    view, _ = _page(make_view, monkeypatch, pipeline_enabled=True)
    models = [view.row(i) for i in ("pipelineIssueModel", "pipelinePRModel")]
    assert [m.isEnabled() for m in models] == [False, False]
    view.row("pipelineRate").input.setChecked(True)
    assert [m.isEnabled() for m in models] == [True, True]


def _help(row) -> str:
    return next(label.text() for label in row.findChildren(type(row.title))
                if label is not row.title and label.text() == row.row.help)


def test_the_pipeline_rows_read_as_settings_json_has_them(make_view, monkeypatch):
    monkeypatch.delenv(pipeline.SECS_ENV, raising=False)
    view, _ = _page(make_view, monkeypatch, pipeline_enabled=True)
    ids = ("pipelineEnabled", "pipelineRate", "pipelineFix", "pipelineFastTrack",
           "pipelineMerge", "pipelineFracture", "pipelineMirrorScope",
           "pipelineLinearTeamsRaw")
    assert [(view.row(i).title.text(), view.row(i).input.accessibleName(),
             _help(view.row(i)) if view.row(i).row.help else "") for i in ids] == [
        ("Run the Pipeline", "Run the Pipeline",
         "Off, nothing is read and the work it queued waits."),
        ("Rate issues and PRs", "Rate issues and PRs",
         "Risk and complexity, each by one model call with read-only tools, kept on this "
         "machine."),
        ("Open fix PRs", "Open fix PRs",
         "For each issue within its repo's limit, and each you take over."),
        ("Fast-track my PRs", "Fast-track my PRs",
         "Reviews each fix PR until a review finds nothing, then marks it cleared."),
        ("Merge cleared PRs", "Merge cleared PRs",
         "With admin rights, past branch protection: no person approves first."),
        ("Split big issues", "Split big issues",
         "Into sub-issues within the repo's complexity limit, one issue per sync."),
        ("Label", "Label", ""),
        ("Teams", "Teams",
         "Each team key and the repo its issues are fixed in, commas between them."),
    ]
    mirror = view.row("pipelineMirror")
    assert (mirror.title.text(), [box.text() for box in mirror.checks.values()]) == (
        "Write ratings as labels on", ["GitHub", "GitLab", "Linear"])
    assert [b.text() for b in view.row("pipelineMirrorScope").input._group.buttons()] == [
        "My PRs", "My PRs and issues", "Everything rated"]
    fix_scope = view.row("pipelineFixScope")
    assert (fix_scope.title.text(), _help(fix_scope),
            [b.text() for b in fix_scope.input._group.buttons()]) == (
        "Whose issues", "Mine: opened by or assigned to you. Contributors: filed from outside "
        "the org.", ["Mine", "Contributors", "Everyone"])
    limits, login = view.row("pipelineLimits"), view.row("linearLogin")
    assert (limits.title.text(), _help(limits), login.title.text()) == (
        "Fast-track limits",
        "The highest rating each repo's fast track takes on, and how deep its fix and "
        "review runs go.", "Linear account")

    rate = view.row("pipelineRate")
    assert not rate.more.isVisibleTo(view)
    rate.info.click()
    assert rate.more.isVisibleTo(view)
    assert rate.more.text() == (
        "A few unrated items per sync. Someone else's PR is not rated. Labels already on an "
        "item rate it, or raise its rating, never lower it; a PR's diff can only raise one. "
        "Changing a model or a floor does not rate again what is already rated.")
    for i in ("pipelineEnabled", "pipelineFastTrack", "pipelineMerge", "pipelineLimits"):
        view.row(i).set_more_open(True)
    assert (" It writes labels, opens child issues or merges only on an issue unassigned or "
            "assigned to you, or your own PR from the repo itself into its default branch. On "
            "a GitLab repo it only rates and labels. ") in view.row("pipelineEnabled").more.text()
    assert view.row("pipelineFastTrack").more.text().startswith(
        "Only your own PRs from the repo itself into its default branch that close only "
        "issues the Pipeline asked to fix.")
    assert view.row("pipelineMerge").more.text().startswith(
        "Only while Fast-track is on and none of the holds in docs/pipeline.md applies, "
        "checked again right before the merge. A PR behind its base has the base merged "
        "into it first, one PR per repo at a time.")
    assert limits.more.text() == (
        "Low and low, at deep, unless set. Risk asks before it goes to high. A Linear "
        "team's issues go by the repo it maps to. A GitLab repo only sorts its issues into "
        "Fast and Human.")


def test_the_sync_interval_opens_on_the_default_and_says_when_the_environment_wins(
        make_view, monkeypatch):
    monkeypatch.delenv(pipeline.SECS_ENV, raising=False)
    view, _ = _page(make_view, monkeypatch, pipeline_enabled=True)
    row = view.row("pipelineSyncMinutes")
    assert (row.input.currentText(), row.status_line.isVisibleTo(view)) == ("5 minutes", False)
    row.input.setCurrentIndex(row.input.findText("15 minutes"))
    assert Store().pipeline_sync_minutes == 15
    monkeypatch.setenv(pipeline.SECS_ENV, "120")
    view.refresh()
    assert _status(row) == ("$DIPLOMAT_PIPELINE_SECS wins over this: every 2m.", WARN)


# MARK: repos


def test_the_repos_row_switches_the_pipeline_per_root(make_view, monkeypatch):
    roots = [LocalRepo("o", "r", "/src/r"),
             LocalRepo("o", "r", "/src/olab", host="gitlab.example.com")]
    monkeypatch.setattr(review, "repo_roots", lambda: roots)
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True)
    row = view.row("pipelineRoots")
    assert [r.row.id for _rule, r in view.page_views["pipeline"].blocks[0].rows] == [
        "pipelineEnabled", "pipelineSyncMinutes", "pipelineRoots"]
    assert (row.title.text(), _help(row)) == (
        "Repos", "A repo switched off is not read, nor are the Linear teams mapped to it, "
                 "and its queued work is withdrawn.")
    switches = row.editor.switches
    assert [(k, sw.accessibleName(), sw.isChecked()) for k, sw in switches.items()] == [
        ("o/r", "o/r", True), ("gitlab.example.com/o/r", "gitlab.example.com/o/r", True)]
    limits = view.row("pipelineLimits").editor.limits
    assert [sw.accessibleName() for sw in switches.values()] == [
        c["risk"].accessibleName().removesuffix(" risk limit") for c in limits.values()]

    switches["gitlab.example.com/o/r"].setChecked(False)
    assert (Store().pipeline_roots, synced) == ({"o/r"}, [])
    assert _control()["roots"] == ["o/r"]
    switches["gitlab.example.com/o/r"].setChecked(True)
    assert (Store().pipeline_roots, synced) == ({"o/r", "gitlab.example.com/o/r"}, [True])
    roots.append(LocalRepo("a", "b", "/src/b"))
    view.store.local_repos_changed.emit()
    assert [(k, sw.isChecked()) for k, sw in row.editor.switches.items()] == [
        ("o/r", True), ("gitlab.example.com/o/r", True), ("a/b", False)]


# MARK: limits


def _limits(view) -> dict:
    """Each root's ``(complexity, risk)``, each as (shown level, offered levels)."""
    return {key: tuple((c.currentData(), [c.itemData(i) for i in range(c.count())])
                       for c in combos.values())
            for key, combos in view.row("pipelineLimits").editor.limits.items()}


def test_each_root_has_a_complexity_and_a_risk_limit(make_view, monkeypatch):
    """A GitLab root is named with its host only where another root shares its slug."""
    monkeypatch.setattr(review, "repo_roots", lambda: [
        LocalRepo("o", "r", "/src/r"), LocalRepo("Acme", "App", "/src/app"),
        LocalRepo("group/sub", "r", "/src/lab", host="gitlab.example.com"),
        LocalRepo("o", "r", "/src/olab", host="gitlab.example.com")])
    Store().set_pipeline_limit("acme/app", {"risk": "medium", "complexity": "high"})
    Store().set_pipeline_limit("gitlab.example.com/group/sub/r",
                               {"risk": "low", "complexity": "medium"})
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True)
    levels = ["low", "medium", "high"]
    assert _limits(view) == {
        "o/r": (("low", levels), ("low", levels)),
        "acme/app": (("high", levels), ("medium", levels)),
        "gitlab.example.com/group/sub/r": (("medium", levels), ("low", levels)),
        "gitlab.example.com/o/r": (("low", levels), ("low", levels))}
    editor = view.row("pipelineLimits").editor
    assert [[c.accessibleName() for c in combos.values()]
            for combos in editor.limits.values()] == [
        ["o/r complexity limit", "o/r risk limit"],
        ["Acme/App complexity limit", "Acme/App risk limit"],
        ["group/sub/r complexity limit", "group/sub/r risk limit"],
        ["gitlab.example.com/o/r complexity limit", "gitlab.example.com/o/r risk limit"]]
    combo = editor.limits["o/r"]["risk"]
    assert [combo.itemText(i) for i in range(combo.count())] == ["Low", "Medium", "High"]
    assert synced == []


def test_a_gitlab_roots_limit_writes_its_key(make_view, monkeypatch):
    """Not its slug, which a GitHub root of that name is limited by."""
    lab = LocalRepo("o", "r", "/src/olab", host="gitlab.example.com")
    monkeypatch.setattr(review, "repo_roots", lambda: [LocalRepo("o", "r", "/src/r"), lab])
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True)
    view.row("pipelineLimits").editor.limits[lab.key]["complexity"].setCurrentIndex(2)
    assert (Store().pipeline_limits, synced) == (
        {"gitlab.example.com/o/r": {"risk": "low", "complexity": "high"}}, [True])
    assert _control()["limits"] == {
        "gitlab.example.com/o/r": {"risk": "low", "complexity": "high"}}


def test_changing_a_limit_writes_it_through_and_syncs(make_view, monkeypatch):
    monkeypatch.setattr(review, "repo_roots", lambda: [LocalRepo("o", "r", "/src/r")])
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True)
    combos = view.row("pipelineLimits").editor.limits["o/r"]
    combos["complexity"].setCurrentIndex(1)
    assert (Store().pipeline_limits, synced) == (
        {"o/r": {"risk": "low", "complexity": "medium"}}, [True])
    epoch = view.store._pipeline_epoch
    combos["risk"].setCurrentIndex(1)
    assert view.store._pipeline_epoch == epoch
    combos["complexity"].setCurrentIndex(0)
    assert (Store().pipeline_limits, synced) == (
        {"o/r": {"risk": "medium", "complexity": "low"}}, [True, True, True])
    assert view.store._pipeline_epoch == epoch + 1
    assert combos["complexity"].currentData() == "low"


def test_risk_goes_to_high_only_once_confirmed(make_view, monkeypatch):
    monkeypatch.setattr(review, "repo_roots", lambda: [LocalRepo("O", "R", "/src/r")])
    Store().set_pipeline_limit("o/r", {"risk": "medium", "complexity": "low"})
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True)
    asked: list[str] = []
    answer = [False]
    view.confirm_high_risk = lambda named: asked.append(named) or answer[0]
    combos = view.row("pipelineLimits").editor.limits["o/r"]
    risk = combos["risk"]

    risk.setCurrentIndex(2)
    assert (asked, Store().pipeline_limits, risk.currentData(), synced) == (
        ["O/R"], {"o/r": {"risk": "medium", "complexity": "low"}}, "medium", [])
    answer[0] = True
    risk.setCurrentIndex(2)
    assert (asked, Store().pipeline_limits, risk.currentData(), synced) == (
        ["O/R", "O/R"], {"o/r": {"risk": "high", "complexity": "low"}}, "high", [True])
    combos["complexity"].setCurrentIndex(1)
    risk.setCurrentIndex(0)
    assert (asked, Store().pipeline_limits, synced) == (
        ["O/R", "O/R"], {"o/r": {"risk": "low", "complexity": "medium"}}, [True, True, True])


def test_each_github_root_has_a_depth_over_the_depth_ladder(make_view, monkeypatch):
    monkeypatch.setattr(review, "repo_roots", lambda: [
        LocalRepo("o", "r", "/src/r"), LocalRepo("Acme", "App", "/src/app"),
        LocalRepo("group/sub", "r", "/src/lab", host="gitlab.example.com")])
    Store().set_pipeline_depth("acme/app", "max")
    view, _ = _page(make_view, monkeypatch, pipeline_enabled=True)
    ladder = review.depth_ids()
    assert "deep" in ladder and "max" in ladder
    depths = view.row("pipelineLimits").editor.depths
    assert {key: (c.currentData(), [c.itemData(i) for i in range(c.count())],
                  [c.itemText(i) for i in range(c.count())], c.accessibleName())
            for key, c in depths.items()} == {
        "o/r": ("deep", ladder, [d.capitalize() for d in ladder], "o/r depth"),
        "acme/app": ("max", ladder, [d.capitalize() for d in ladder], "Acme/App depth")}


def test_changing_a_depth_writes_it_through_and_starts_no_sync(make_view, monkeypatch):
    monkeypatch.setattr(review, "repo_roots", lambda: [LocalRepo("O", "R", "/src/r")])
    Store().set_pipeline_limit("o/r", {"risk": "medium", "complexity": "high"})
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True)
    depth = view.row("pipelineLimits").editor.depths["o/r"]
    depth.setCurrentIndex(review.depth_ids().index("standard"))
    assert (Store().pipeline_depths, synced, depth.currentData()) == (
        {"o/r": "standard"}, [], "standard")
    depth.setCurrentIndex(0)
    assert (Store().pipeline_depths, synced, Store().pipeline_limits) == (
        {"o/r": review.depth_ids()[0]}, [], {"o/r": {"risk": "medium", "complexity": "high"}})


def test_the_limit_rows_follow_the_roots(make_view, monkeypatch):
    roots = [LocalRepo("group/sub", "r", "/src/lab", host="gitlab.example.com")]
    monkeypatch.setattr(review, "repo_roots", lambda: roots)
    view, _ = _page(make_view, monkeypatch, pipeline_enabled=True)
    editor = view.row("pipelineLimits").editor
    assert (list(editor.limits), list(editor.depths)) == (
        ["gitlab.example.com/group/sub/r"], [])
    roots.append(LocalRepo("o", "r", "/src/r"))
    view.store.local_repos_changed.emit()
    assert (list(editor.limits), list(editor.depths)) == (
        ["gitlab.example.com/group/sub/r", "o/r"], ["o/r"])
    roots[1:] = [LocalRepo("a", "b", "/src/b")]
    view.store.local_repos_changed.emit()
    assert (list(editor.limits), list(editor.depths)) == (
        ["gitlab.example.com/group/sub/r", "a/b"], ["a/b"])
    # The three column titles, then a name and its combos per root.
    assert editor._grid.count() == 3 + 3 + 4


# MARK: mirror scope


def test_the_mirror_scope_is_live_only_while_a_mirror_is_on(make_view, monkeypatch):
    view, _ = _page(make_view, monkeypatch, pipeline_enabled=True)
    row, mirrors = view.row("pipelineMirrorScope"), view.row("pipelineMirror").checks
    assert row.isVisibleTo(view) and not row.isEnabled()
    mirrors["pipelineMirrorLinear"].setChecked(True)
    assert row.isEnabled()
    mirrors["pipelineMirrorGitHub"].setChecked(True)
    mirrors["pipelineMirrorLinear"].setChecked(False)
    assert row.isEnabled()
    mirrors["pipelineMirrorGitHub"].setChecked(False)
    assert not row.isEnabled()
    mirrors["pipelineMirrorGitLab"].setChecked(True)
    assert row.isEnabled()
    mirrors["pipelineMirrorGitLab"].setChecked(False)
    assert not row.isEnabled()
    # Settings persist across a test's views, so each sets every mirror.
    names = ("pipeline_mirror_github", "pipeline_mirror_gitlab", "pipeline_mirror_linear")
    for mirror in names:
        only = {name: name == mirror for name in names}
        for running in (True, False):
            again, _ = _page(make_view, monkeypatch, pipeline_enabled=running, **only)
            assert again.row("pipelineMirrorScope").isEnabled() is running


def test_the_mirror_scope_opens_on_the_stored_scope_and_a_wider_one_syncs(make_view,
                                                                          monkeypatch):
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True,
                         pipeline_mirror_github=True, pipeline_mirror_scope="mine")
    scope = view.row("pipelineMirrorScope").input
    assert scope.value() == "mine"
    scope._group.button(2).click()
    assert (Store().pipeline_mirror_scope, _control()["mirrorScope"], synced) == (
        "all", "all", [True])
    scope._group.button(0).click()
    assert (Store().pipeline_mirror_scope, synced) == ("prs", [True])
    scope._group.button(1).click()
    assert (Store().pipeline_mirror_scope, synced) == ("mine", [True, True])


# MARK: fix scope


def test_the_fix_scope_is_live_only_while_open_fix_prs_is_on(make_view, monkeypatch):
    view, _ = _page(make_view, monkeypatch, pipeline_enabled=True)
    row, fix = view.row("pipelineFixScope"), view.row("pipelineFix").input
    assert row.isVisibleTo(view) and not row.isEnabled()
    fix.setChecked(True)
    assert row.isEnabled()
    fix.setChecked(False)
    assert not row.isEnabled()
    for running in (True, False):
        again, _ = _page(make_view, monkeypatch, pipeline_enabled=running, pipeline_fix=True)
        assert again.row("pipelineFixScope").isEnabled() is running


def test_the_fix_scope_opens_on_the_stored_scope_and_every_change_syncs(make_view,
                                                                        monkeypatch):
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True, pipeline_fix=True,
                         pipeline_fix_scope="contributors")
    scope = view.row("pipelineFixScope").input
    assert scope.value() == "contributors"
    scope._group.button(0).click()
    assert (Store().pipeline_fix_scope, _control()["fixScope"], synced) == (
        "mine", "mine", [True])
    scope._group.button(1).click()
    assert (Store().pipeline_fix_scope, synced) == ("contributors", [True, True])
    scope._group.button(2).click()
    assert (Store().pipeline_fix_scope, _control()["fixScope"], synced) == (
        "all", "all", [True, True, True])


# MARK: Linear


def test_the_linear_teams_line_reports_what_it_cannot_read(make_view, monkeypatch):
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True)
    row = view.row("pipelineLinearTeamsRaw")
    assert _status(row) == ("None: the repos above only", NORMAL)
    row.input.setText("ENG=o/r, ops; X=y")
    assert view.store.pipeline_linear_teams_raw == "ENG=o/r, ops; X=y"
    assert _status(row) == ("Not KEY=owner/repo, so not tracked: ops, X=y", BAD)
    row.input.setText("eng=o/r, OPS=o/other")
    assert _status(row) == ("ENG → o/r · OPS → o/other", NORMAL)
    row.input.setText("")
    assert _status(row) == ("None: the repos above only", NORMAL)
    assert synced == []


def _whoami(monkeypatch, saved: list) -> list:
    """``pipeline.linear_whoami`` answering the last of ``saved``; returns its calls."""
    calls = []
    monkeypatch.setattr(pipeline, "linear_whoami",
                        lambda: calls.append(1) or (saved[-1] if saved else None))
    return calls


def _settle(view) -> None:
    assert view.store.wait_for_background() == []
    QApplication.processEvents()


def _arrives(probe) -> None:
    deadline = time.monotonic() + 10
    while not probe():
        assert time.monotonic() < deadline
        QApplication.processEvents()
        time.sleep(0.01)


_PAGE = ("https://linear.app/oauth/authorize?client_id=c&redirect_uri="
         "http%3A%2F%2F127.0.0.1%3A29170%2Flinear%2Fcallback&scope=read%20write&state=s")


def _browser(monkeypatch) -> list[str]:
    asked = []
    monkeypatch.setattr(settingscustom.QDesktopServices, "openUrl",
                        lambda url: asked.append(bytes(url.toEncoded()).decode()) or True)
    return asked


def _login(view):
    row = view.row("linearLogin")
    return row, row.editor


def _key_row(view) -> list[bool]:
    _row, ed = _login(view)
    return [w.isVisibleTo(view) for w in (ed.key, ed.key_save, ed.key_cancel, ed.button,
                                          ed.key_button)]


def test_the_linear_login_row_says_who_is_signed_in(make_view, monkeypatch):
    _whoami(monkeypatch, [])
    view, _ = _page(make_view, monkeypatch, pipeline_enabled=True)
    row, ed = _login(view)
    assert (_status(row), ed.button.text()) == (("Not signed in", NORMAL), "Sign in…")
    # A problem once a team needs it.
    view.row("pipelineLinearTeamsRaw").input.setText("ENG=o/r")
    assert _status(row) == ("Not signed in", BAD)
    monkeypatch.setenv(pipeline.TOKEN_ENV, "lin_api_x")
    view.refresh()
    assert _status(row) == ("$DIPLOMAT_LINEAR_TOKEN, which wins over the login", NORMAL)
    row.set_more_open(True)
    assert row.more.text() == (
        "Reads the teams' issues and writes labels and child issues as you. An API key may "
        "need an admin to allow it. Sign in goes through Linear's MCP server and needs no "
        "admin, but no PR is merged while teams are set, since it cannot list the issues "
        "linking a PR. The login is kept in ~/.diplomat/pipeline/linear-login.json, readable "
        "by you alone, and never handed to an agent. $DIPLOMAT_LINEAR_TOKEN wins over it.")


@pytest.mark.parametrize("method, summary", [
    ("key", "Signed in as Ada (Ours) with an API key"),
    ("mcp", "Signed in as Ada (Ours) through Linear's MCP server"),
])
def test_the_linear_login_row_names_how_it_is_signed_in(make_view, monkeypatch, method,
                                                        summary):
    _whoami(monkeypatch, [{"user": "Ada", "organization": "Ours", "method": method}])
    view, _ = _page(make_view, monkeypatch, pipeline_enabled=True)
    row, ed = _login(view)
    assert (_status(row), ed.button.text(), _key_row(view)) == (
        (summary, NORMAL), "Sign out", [False, False, False, True, False])


def test_a_key_is_typed_hidden_and_checked_off_the_ui_thread(make_view, monkeypatch):
    """The check's own answer says who is signed in, never a sync applied meanwhile."""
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
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True)
    row, ed = _login(view)
    assert _key_row(view) == [False, False, False, True, True]
    assert (ed.key_button.text(), ed.button.text()) == ("Use API key…", "Sign in…")
    ed.key_button.click()
    assert _key_row(view) == [True, True, True, False, False]
    assert ed.key.echoMode() == QLineEdit.EchoMode.Password
    ed.key.setText("lin_api_bad")
    ed.key.returnPressed.emit()
    assert (_status(row), ed.key.isEnabled(), ed.key_save.isEnabled(),
            ed.key_cancel.isEnabled()) == (("Checking the key with Linear…", NORMAL),
                                           False, False, False)
    view.store.pipeline_sync_applied.emit()
    back.set()
    _settle(view)
    assert keys == ["lin_api_bad"]
    assert (_status(row), _key_row(view), ed.key.text(), ed.key.isEnabled()) == (
        ("Linear answered HTTP 401: Authentication required", BAD),
        [True, True, True, False, False], "lin_api_bad", True)
    assert synced == []

    ed.key.setText("lin_api_good")
    ed.key_save.click()
    back.set()
    _settle(view)
    assert keys == ["lin_api_bad", "lin_api_good"]
    assert (_status(row), ed.button.text(), _key_row(view), ed.key.text()) == (
        ("Signed in as Ada (Ours) with an API key", NORMAL), "Sign out",
        [False, False, False, True, False], "")
    assert synced == [True]
    assert asked == [1, 1, 1]


def test_cancel_closes_the_key_line_forgetting_the_key_and_its_failure(make_view,
                                                                       monkeypatch):
    _whoami(monkeypatch, [])
    keys = []
    monkeypatch.setattr(pipeline, "linear_login_key",
                        lambda key: keys.append(key) or (None, "Linear answered HTTP 401"))
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True)
    row, ed = _login(view)
    ed.key_button.click()
    ed.key.setText("lin_api_x")
    ed.key_save.click()
    _settle(view)
    assert _status(row) == ("Linear answered HTTP 401", BAD)
    ed.key_cancel.click()
    assert (_key_row(view), ed.key.text(), _status(row)) == (
        [False, False, False, True, True], "", ("Not signed in", NORMAL))
    assert keys == ["lin_api_x"]
    assert synced == []


def test_a_sign_in_waits_off_the_ui_thread_and_its_failure_stays_until_the_next(
        make_view, monkeypatch):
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
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True)
    row, ed = _login(view)
    ed.button.click()
    assert (_status(row), ed.button.text(), ed.button.isEnabled(), _key_row(view)) == (
        ("Waiting for the browser…", NORMAL), "Cancel", True,
        [False, False, False, True, False])
    back.set()
    _settle(view)
    assert (_status(row), ed.button.text()) == (
        ("Linear refused the sign-in: invalid_grant", BAD), "Sign in…")
    assert synced == []
    view.store.pipeline_changed.emit()
    assert _status(row) == ("Linear refused the sign-in: invalid_grant", BAD)

    ed.button.click()
    assert _status(row) == ("Waiting for the browser…", NORMAL)
    back.set()
    _settle(view)
    assert (_status(row), ed.button.text()) == (
        ("Signed in as Ada (Ours) through Linear's MCP server", NORMAL), "Sign out")
    assert synced == [True]


def test_who_is_signed_in_is_read_again_once_a_sync_is_applied(make_view, monkeypatch):
    """A sync forgets the login once Linear refuses its refresh."""
    saved = [{"user": "Ada", "organization": "Ours", "method": "mcp"}]
    asked = _whoami(monkeypatch, saved)
    view, _ = _page(make_view, monkeypatch, pipeline_enabled=True)
    row, ed = _login(view)
    saved.clear()
    view.store.pipeline_changed.emit()
    assert _status(row) == ("Signed in as Ada (Ours) through Linear's MCP server", NORMAL)
    view.store._pipeline_synced.emit({"error": "gh: rate limited", "forced": {}})
    assert (_status(row), ed.button.text()) == (("Not signed in", NORMAL), "Sign in…")
    assert asked == [1, 1]


def test_cancel_stops_the_sign_in_and_says_nothing_failed(make_view, monkeypatch):
    """Nor opens a page the core names after it."""
    _whoami(monkeypatch, [])
    opened = _browser(monkeypatch)
    stopped = threading.Event()

    def login(self, cancelled, page):
        assert stopped.wait(10)
        page(_PAGE)
        return None, "Linear sign-in was cancelled"

    monkeypatch.setattr(Store, "stop_linear_login", lambda self: stopped.set())
    monkeypatch.setattr(Store, "linear_login", login)
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True)
    row, ed = _login(view)
    ed.button.click()
    ed.button.click()
    assert stopped.is_set()
    assert (ed.button.text(), ed.button.isEnabled()) == ("Cancel", False)
    _settle(view)
    assert opened == []
    assert (_status(row), ed.button.text(), ed.button.isEnabled()) == (
        ("Not signed in", NORMAL), "Sign in…", True)
    assert synced == []


def test_a_sign_in_hands_its_page_to_the_desktop_and_copy_link_to_the_clipboard(
        make_view, monkeypatch):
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
    view, _ = _page(make_view, monkeypatch, pipeline_enabled=True)
    row, ed = _login(view)
    assert not ed.copy.isVisibleTo(view)
    for _ in range(2):
        ed.button.click()
        assert (_status(row), ed.copy.isVisibleTo(view), ed.copy.isEnabled()) == (
            ("Waiting for the browser…", NORMAL), True, False)
        handing.set()
        _arrives(ed.copy.isEnabled)
        assert _status(row) == ("Waiting for the browser…", NORMAL)
        QGuiApplication.clipboard().clear()
        ed.copy.click()
        assert QGuiApplication.clipboard().text() == _PAGE
        back.set()
        _settle(view)
        assert not ed.copy.isVisibleTo(view)
        assert _status(row) == ("Linear sign-in was not finished in the browser in time", BAD)
    assert opened == [_PAGE, _PAGE]


def test_a_sign_in_whose_login_is_saved_syncs_whatever_its_core_answered(make_view,
                                                                         monkeypatch):
    """A core killed once it has saved the login."""
    saved: list = []
    _whoami(monkeypatch, saved)

    def login(self, cancelled, page):
        saved.append({"user": "Ada", "organization": "Ours"})
        return None, "diplomat-core linear-login failed: "

    monkeypatch.setattr(Store, "linear_login", login)
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True)
    _row, ed = _login(view)
    ed.button.click()
    _settle(view)
    assert (ed.button.text(), synced) == ("Sign out", [True])


def test_the_api_key_line_gives_way_to_a_sign_in_and_its_note(make_view, monkeypatch):
    _whoami(monkeypatch, [])
    monkeypatch.setenv(pipeline.TOKEN_ENV, "lin_api_x")
    back = threading.Event()

    def login(self, cancelled, page):
        assert back.wait(10)
        return None, "Linear refused the sign-in: invalid_grant"

    monkeypatch.setattr(Store, "linear_login", login)
    view, _ = _page(make_view, monkeypatch, pipeline_enabled=True)
    row, ed = _login(view)
    assert _status(row) == ("$DIPLOMAT_LINEAR_TOKEN, which wins over the login", NORMAL)
    ed.button.click()
    assert _status(row) == ("Waiting for the browser…", NORMAL)
    back.set()
    _settle(view)
    assert _status(row) == ("Linear refused the sign-in: invalid_grant", BAD)


def test_a_sign_out_says_what_it_could_not_do(make_view, monkeypatch):
    """Who is signed in is asked on build, after each action and each sync outside one,
    never on a refresh."""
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
    view, synced = _page(make_view, monkeypatch, pipeline_enabled=True)
    row, ed = _login(view)
    view.store.pipeline_changed.emit()
    view.row("pipelineLinearTeamsRaw").input.setText("ENG=o/r")
    assert asked == [1]
    ed.button.click()
    assert not ed.button.isEnabled()
    # The sign-out's own answer says.
    view.store.pipeline_sync_applied.emit()
    back.set()
    _settle(view)
    assert (_status(row), ed.button.text()) == (
        ("/p/linear-login.json could not be removed", BAD), "Sign out")
    ed.button.click()
    back.set()
    _settle(view)
    assert (_status(row), ed.button.text()) == (
        ("Signed out, but Linear answered HTTP 500 to the revocation", WARN), "Sign in…")
    assert asked == [1, 1, 1]
    assert synced == []


# MARK: the page's state


def test_the_pipeline_state_line_follows_its_sync(make_view, monkeypatch):
    monkeypatch.delenv(pipeline.SECS_ENV, raising=False)
    view, _ = _page(make_view, monkeypatch, pipeline_enabled=True)
    st, switch = view.store, view.row("pipelineEnabled")
    assert _state(view) == ("No sync yet", NORMAL, True)
    st.pipeline_syncing = True
    st.pipeline_changed.emit()
    assert _state(view) == ("Syncing…", NORMAL, True)
    st.pipeline_syncing = False
    st.pipeline_result = {"items": [{"id": "a"}, {"id": "b"}]}
    st.pipeline_changed.emit()
    assert _state(view) == ("2 items · syncs every 5m", NORMAL, True)
    st.pipeline_result = {"items": [{"id": "a"}]}
    st.pipeline_sync_minutes = 60
    assert _state(view) == ("1 item · syncs every 1h", NORMAL, True)
    assert not switch.status_line.isVisibleTo(view)
    st.pipeline_error = "gh: rate limited " + "x" * 80
    st.pipeline_changed.emit()
    assert _state(view) == ("gh: rate limited " + "x" * 62 + "…", BAD, True)
    assert _status(switch) == ("gh: rate limited " + "x" * 80, BAD)
    st.pipeline_enabled = False
    assert _state(view) == ("Off", NORMAL, True)
    assert not switch.status_line.isVisibleTo(view)