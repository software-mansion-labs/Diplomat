"""The panel's Agent-tasks list: the agents filling the bays of this machine's
automatic-task cap, the queue behind it, and the bays standing empty.

The store's half of this is pinned in ``test_autofix.py``; what is asserted here is
the part a passing store cannot promise — that the rows are actually drawn, that an
agent that IS running holds a row where its bay was rather than emptying the section
at the moment the machine is busiest, that the row a *paused* monitor owns says so (a
bare "queued" would promise a start that is never coming), that a task whose spawn is
under way keeps a row of its own rather than leaving a gap, and that the two handles a
queued row carries reach the store: the click that runs it past the cap, and the drop
that reorders the queue.
"""

from __future__ import annotations

import time

import pytest

from diplomat_runtime import autofix, promptcore
from diplomat_app import glyphs
from diplomat_app.panel import Panel, _task_look
from diplomat_app.store import Store
from test_autofix import AT_PROMPT, WORKING, fake_probes, register_run
from diplomat_app.widgets import (
    FreeSlotsRow,
    QueueAutoRunRow,
    QueuedTaskRow,
    QueuedTasksCard,
    RunningTaskRow,
    StartingTaskRow,
)

pytest.importorskip("PySide6")


@pytest.fixture
def app():
    from PySide6.QtWidgets import QApplication

    return QApplication.instance() or QApplication([])


def _live(monkeypatch, *records, idle=False, elapsed=60.0):
    """Make the machine agree that these registered runs are live processes.

    A record alone is not an agent: the resolver asks the process table whether its pid
    is there, and the screen whether that pid is working or waiting. Both are said
    here, so a row's state is the resolver's answer rather than something the test
    poked into the store."""
    from diplomat_runtime import agentstate as A

    fake_probes(
        monkeypatch,
        processes={r.pid: A.ProcInfo(tty=r.tty, elapsed=elapsed, is_agent=True)
                   for r in records},
        tails={r.tty: (AT_PROMPT if idle else WORKING) for r in records},
    )


@pytest.fixture
def panel(app, monkeypatch):
    # Opening the panel otherwise shells the allocator installer and scans `ps`;
    # neither belongs in a test about the rows it draws.
    monkeypatch.setattr(Store, "refresh_allocator_install_async", lambda self: None)
    monkeypatch.setattr(Store, "refresh_update_status_async", lambda self: None)
    monkeypatch.setattr(promptcore, "core_missing", lambda: False)
    fake_probes(monkeypatch)
    store = Store()
    store.me = "alice"
    p = Panel(store)
    yield p
    p.deleteLater()


def _rows(panel, kind) -> list:
    return [w for w in _drawn(panel) if isinstance(w, kind)]


def _drawn(panel) -> list:
    """The list's widgets in draw order, the queued rows inside their card included."""
    out = []
    for i in range(panel.tasks_col.count()):
        w = panel.tasks_col.itemAt(i).widget()
        out.append(w)
        if isinstance(w, QueuedTasksCard):
            out += [w.layout().itemAt(j).widget() for j in range(w.layout().count())]
    return out


def _free_slots(panel) -> int:
    """How many empty bays the free-slots strip draws; 0 with no strip."""
    strips = _rows(panel, FreeSlotsRow)
    assert len(strips) <= 1
    return strips[0].count if strips else 0


def _queued(number: int, *, counter="review_requests", action="review-req", kind="review",
            author=None):
    return autofix.QueuedTask(
        id=autofix.queue_key(action, number),
        job=autofix.AgentJob(
            kind=kind,
            audit_action=action,
            label=f"Review-req · #{number} (@octocat)",
            prompt="P",
            pr_url=f"https://github.com/o/r/pull/{number}",
            pr_number=number,
            author_login=author,
            counter=counter,
        ),
        attempt=1,
    )


def test_an_idle_machine_shows_its_empty_bays(panel):
    """The list is always there, and on a machine with nothing to do it is the whole
    cap: the panel is where the cap is visible, rather than something to remember."""
    assert panel.store.free_auto_slots == panel.store.auto_task_limit == 2
    [strip] = _rows(panel, FreeSlotsRow)
    assert (strip.count, _row_text(strip).strip()) == (2, "2 free slots")
    assert _rows(panel, QueuedTaskRow) == []


def test_a_ci_fix_wears_its_activity_categorys_look():
    """It has no action card to borrow a look from."""
    from diplomat_runtime import activity

    assert _task_look("ci") == (activity.glyph_for("ci"), activity.color_for("ci")) == (
        "⚒", "#A2845E")


def test_a_queued_task_gets_a_row_and_a_bay_for_each_slot_left(panel, monkeypatch):
    panel.store.queued_tasks = [_queued(512)]
    fake_probes(monkeypatch, live_prs={404})
    panel._rebuild_agent_tasks()

    rows = _rows(panel, QueuedTaskRow)
    assert len(rows) == 1
    [strip] = _rows(panel, FreeSlotsRow)  # cap 2, one agent up
    assert (strip.count, _row_text(strip).strip()) == (1, "1 free slot")


def test_a_running_agent_holds_the_bay_it_took(panel, monkeypatch):
    """The complaint this list was failing: a bay that reads *free slot* while empty
    and then vanishes with nothing in its place the moment an agent starts, so the
    section empties out exactly when the machine is busiest. The agent stands in the
    bay it spent, above the free ones."""
    _live(monkeypatch, register_run(
        512, pid=5121, tty="pts/1",
        label="Auto · Review-req · #512 (@octocat)", kind="review"))
    panel._rebuild_agent_tasks()

    rows = _rows(panel, RunningTaskRow)
    assert len(rows) == 1
    assert "Auto · Review-req · #512 (@octocat)" in _row_text(rows[0])
    assert "running" in _row_text(rows[0])
    # Cap of two: the agent takes one bay and the other is still drawn free.
    assert _row_kinds(panel) == ["RunningTaskRow", "FreeSlotsRow"]
    assert _free_slots(panel) == 1


def test_a_finished_agent_keeps_its_row_and_gives_the_bay_back(panel, monkeypatch):
    """An agent runs in an interactive session, so finishing its work leaves the
    window open at a prompt rather than closing it. Both halves have to be on screen:
    the bay comes back (there is nothing running in it), and the row stays to say what
    the open terminal is — a row that vanished would leave the operator a window with
    no explanation, which is how the wedge went unnoticed for twelve hours.

    So this is the one case where the rows outnumber the cap, and it says why."""
    # Dispatched as long ago as its process has been up: a bare prompt in the first
    # seconds of a run is an agent that has not started its turn, not one that has
    # finished it, and reads as running.
    _live(monkeypatch, register_run(
        512, pid=5121, tty="pts/1", dispatched_at=time.time() - 60,
        label="Auto · Review-req · #512 (@octocat)", kind="review"), idle=True)
    panel._rebuild_agent_tasks()

    rows = _rows(panel, RunningTaskRow)
    assert len(rows) == 1
    assert "awaiting input" in _row_text(rows[0])
    assert "running" not in _row_text(rows[0])
    # Cap of two with nothing working: BOTH bays are free, under the row that explains
    # the terminal still on screen.
    assert _row_kinds(panel) == ["RunningTaskRow", "FreeSlotsRow"]
    assert _free_slots(panel) == 2


def test_every_bay_of_the_cap_is_drawn_whatever_is_in_it(panel, monkeypatch):
    """Running, starting and free are three states of the same bay, so the running and
    starting rows and the strip's empty bays always add up to the cap. Drop any one of
    them and the list stops being a picture of the machine's capacity."""
    panel.store.auto_task_limit = 3  # one bay per state
    _live(monkeypatch, register_run(512, pid=5121, tty="pts/1", label="Auto · #512"))
    task = _queued(508)
    panel.store.queued_tasks = [task]
    panel.store._begin_starting(task)
    panel._rebuild_agent_tasks()

    assert _row_kinds(panel) == ["RunningTaskRow", "StartingTaskRow", "FreeSlotsRow"]
    assert 1 + 1 + _free_slots(panel) == panel.store.auto_task_limit

    panel.store.auto_task_limit = 2  # full: no bay left to draw
    panel._rebuild_agent_tasks()
    assert _row_kinds(panel) == ["RunningTaskRow", "StartingTaskRow"]


def test_an_agent_only_ps_can_see_is_still_given_a_row(panel, monkeypatch):
    """An applet restart loses the book, not the agents — and such an agent counts
    against the cap for as long as it runs. Drawn from its PR number alone, and
    saying so: a bare "#512" beside a dispatched row's label would otherwise read as
    a dispatch that lost its own name."""
    fake_probes(monkeypatch, live_prs={512})
    panel._rebuild_agent_tasks()

    rows = _rows(panel, RunningTaskRow)
    assert len(rows) == 1
    assert "#512" in _row_text(rows[0])
    assert "running · untracked" in _row_text(rows[0])


def test_a_running_row_says_how_long_it_has_been_going(panel, monkeypatch):
    """Whether an agent has been up two minutes or two hours is the difference
    between waiting for it and going to look at it."""
    _live(monkeypatch, register_run(512, pid=5121, tty="pts/1", label="Auto · #512",
                                    dispatched_at=time.time() - 95 * 60),
          elapsed=95 * 60)
    panel._rebuild_agent_tasks()

    assert "running · for 1h 35m" in _row_text(_rows(panel, RunningTaskRow)[0])


def test_a_running_rating_holds_a_bay_and_a_row_of_its_own(panel):
    from diplomat_app.store import RatingJob

    url = "https://github.com/o/r/pull/7"
    panel.store._ratings = {url: RatingJob(url=url, stamp="s1", label="Rating · #7",
                                           started_at=time.time() - 5 * 60, forced=False)}
    panel._rebuild_agent_tasks()

    [row] = _rows(panel, RunningTaskRow)
    assert "Rating · #7 ● running · for 5m" in _row_text(row)
    assert row.toolTip() == RunningTaskRow._RATING_HELP
    assert _row_kinds(panel) == ["RunningTaskRow", "FreeSlotsRow"]
    assert _free_slots(panel) == 1
    assert _task_count(panel) == 1


def test_a_manual_spawn_gets_a_row_but_takes_no_bay(panel, monkeypatch):
    """A panel click spends none of the automatic budget, so every bay of the cap is
    still free. It is drawn anyway: the list answers "what is this machine doing about
    my PRs", and an agent the operator started by hand is part of that answer. Hiding
    it was this front-end's own divergence — macOS always drew one — and it meant the
    rows and the cap were answering different questions."""
    _live(monkeypatch, register_run(512, source=autofix.SOURCE_PANEL, pid=5121,
                                    tty="pts/1", label="Review · #512"))
    panel._rebuild_agent_tasks()

    assert len(_rows(panel, RunningTaskRow)) == 1
    assert _free_slots(panel) == panel.store.auto_task_limit


def test_the_task_count_covers_what_is_running(panel, monkeypatch):
    """The count is the tasks, wherever they are in their life — bays standing empty
    are not tasks. A count that dropped as work STARTED would read as work lost."""
    task = _queued(512)
    panel.store.queued_tasks = [task]
    panel._rebuild_agent_tasks()
    assert _task_count(panel) == 1

    _live(monkeypatch, register_run(508, pid=5081, tty="pts/1", label="Auto · #508"))
    panel._rebuild_agent_tasks()
    assert _task_count(panel) == 2


def test_a_paused_monitors_row_says_nothing_will_start_it(panel):
    """"queued" alone promises a start that is never coming while the toggle is off."""
    panel.store.review_requests_enabled = False
    panel.store.queued_tasks = [_queued(512)]
    panel._rebuild_agent_tasks()
    row = _rows(panel, QueuedTaskRow)[0]
    assert f"{glyphs.G_HELD} monitor off" in _row_text(row)

    panel.store.review_requests_enabled = True
    panel._rebuild_agent_tasks()
    assert "monitor off" not in _row_text(_rows(panel, QueuedTaskRow)[0])


def test_a_row_an_unreadable_ban_list_holds_says_so(panel):
    """Not that its monitor is off: it is on, and starts the row once the list reads."""
    from diplomat_app import bans

    panel.store.queued_tasks = [_queued(512, author="octocat"), _queued(508)]
    panel._rebuild_agent_tasks()
    bans.banned_path().parent.mkdir(parents=True, exist_ok=True)
    bans.banned_path().write_text("{")
    panel.store.refresh_activity()
    rows = _rows(panel, QueuedTaskRow)
    run = _run_button(rows[0])
    assert (f"{glyphs.G_HELD} ban list unreadable" in _row_text(rows[0]),
            "monitor off" in _row_text(rows[0]), "ban list cannot be read" in run.toolTip(),
            glyphs.G_HELD in _row_text(rows[1])) == (True, False, True, False)
    bans.banned_path().unlink()
    panel.store.refresh_activity()
    assert "ban list unreadable" not in _row_text(_rows(panel, QueuedTaskRow)[0])


def test_a_pipeline_ask_held_while_the_pipeline_is_on_reads_no_monitor_off(panel):
    """Held stale, or by an unreadable ban list though it names no author: the next sync,
    or the list read, starts it."""
    from diplomat_app import bans
    from diplomat_app.store import PIPELINE_COUNTER

    st = panel.store
    task = _queued(512, counter=PIPELINE_COUNTER)
    st.pipeline_enabled = True
    st.queued_tasks = [task]

    def reading():
        panel._rebuild_agent_tasks()
        row = _rows(panel, QueuedTaskRow)[0]
        return st.is_held(task), _row_text(row).strip(), _run_button(row).toolTip()

    label = "Auto · Review-req · #512 (@octocat)"
    st._pipeline_stale = {task.id}
    assert reading() == (True, label, QueuedTaskRow._HELD_HELP)
    st._pipeline_stale = set()
    bans.banned_path().parent.mkdir(parents=True, exist_ok=True)
    bans.banned_path().write_text("{")
    st.refresh_activity()
    assert reading() == (True, label, QueuedTaskRow._HELD_HELP)
    bans.banned_path().unlink()
    st.refresh_activity()
    st.pipeline_enabled = False
    assert reading() == (True, f"{label} {glyphs.G_HELD} monitor off",
                         QueuedTaskRow._PAUSED_HELP)


def test_a_row_the_network_refused_says_why(panel):
    """The daemon's sentence may quote a peer's rules: painted plain."""
    task = _queued(512)
    panel.store.queued_tasks = [task, _queued(513)]
    panel.store.network_job_refusals = {task.job.label: "That pool's rules name no <b>review</b>."}
    panel._rebuild_agent_tasks()
    first, second = _rows(panel, QueuedTaskRow)
    assert "not offered: That pool's rules name no <b>review</b>." in _row_text(first)
    assert "&lt;b&gt;review" in first.refusal.toolTip()
    assert "not offered" not in _row_text(second)


def test_the_list_says_what_of_the_network_does_not_work(panel):
    from diplomat_runtime import appconfig, network

    from diplomat_app.widgets import NoticeRow

    panel._rebuild_agent_tasks()
    assert _rows(panel, NoticeRow) == []

    panel.store.network_answered = False
    panel.store.network_changed.emit()
    [notice] = _rows(panel, NoticeRow)
    assert notice.text._full == "Diplomacy Network: the daemon is not answering"

    panel.store.network_answered = True
    panel.store.network_state = network.Snapshot.from_json(
        {"transport": {"state": "failed", "detail": "<b>tor</b> not found"}})
    panel._tasks_expanded = False
    panel.store.network_changed.emit()
    [notice] = _rows(panel, NoticeRow)
    assert notice.text._full == "Diplomacy Network: transport failed (<b>tor</b> not found)"
    assert "&lt;b&gt;tor" in notice.toolTip()
    notice.clicked.emit()
    assert panel._screen == "network"

    panel.store.network_state = network.Snapshot.from_json(
        {"transport": {"state": "ready", "detail": ""}})
    panel.store.network_changed.emit()
    assert _rows(panel, NoticeRow) == []

    # Settings that cannot be read outrank what the daemon says, and a settle that
    # finds them so redraws the line.
    appconfig.set_bool(network.ENABLED_KEY, True)
    panel.store._settle_agents()
    [notice] = _rows(panel, NoticeRow)
    assert notice.text._full == "Diplomacy Network: the daemon is not answering"
    appconfig.path().write_text("{", encoding="utf-8")
    panel.store._settle_agents()
    [notice] = _rows(panel, NoticeRow)
    assert notice.text._full == (
        f"Diplomacy Network: {appconfig.path()} cannot be read as settings")


def test_the_list_says_the_core_is_not_built_and_leads_to_the_update(panel, monkeypatch):
    from diplomat_app.widgets import NoticeRow

    monkeypatch.setattr(promptcore, "core_missing", lambda: True)
    panel._tasks_expanded = False
    panel._rebuild_agent_tasks()
    [notice] = _rows(panel, NoticeRow)
    assert notice.text._full == \
        "diplomat-core is not built, so no agent can start: press Update in Settings"
    panel.settings_view.select("agents")
    notice.clicked.emit()
    assert (panel._screen, panel.settings_view.page_id) == ("settings", "general")


def test_a_pipeline_asks_cancel_says_what_asks_for_it_again(panel):
    from PySide6.QtWidgets import QPushButton

    panel.store.queued_tasks = [
        _queued(31, counter="pipeline", action="review"),
        _queued(32, counter="pipeline", action="issues", kind="issues"),
        _queued(33, counter=None, action="review"),
        _queued(34, counter="pipeline", action="rate", kind="rate"),
    ]
    panel._rebuild_agent_tasks()
    tips = [next(b for b in row.findChildren(QPushButton)
                 if b.accessibleName() == "cancel").toolTip()
            for row in _rows(panel, QueuedTaskRow)]
    assert tips == [
        "Drop this review from the queue without running it. The pipeline asks for it again "
        "once the PR's head moves.",
        "Drop this fix from the queue without running it. The pipeline does not ask for it "
        "again; Start fix on the Pipeline screen does.",
        QueuedTaskRow._CANCEL_HELP,
        "Drop this rating from the queue without running it. The pipeline does not ask for it "
        "again; Rate now on the Pipeline screen does.",
    ]


def test_a_row_reads_as_the_session_it_will_become(panel):
    """Same label the activity feed and the agent will carry — a queued retry that
    dropped its "retry 2" would read as a first attempt."""
    task = _queued(512)
    panel.store.queued_tasks = [autofix.QueuedTask(task.id, task.job, attempt=2)]
    panel._rebuild_agent_tasks()
    assert "Auto · Review-req · #512 (@octocat) · retry 2" in _row_text(
        _rows(panel, QueuedTaskRow)[0]
    )


def test_a_starting_task_keeps_a_row_where_its_agent_will_be(panel):
    """The seconds between the click and the spawn are the whole complaint: with no
    row for them the task vanishes on the press and reappears later, which is what a
    dropped task looks like. It stands above the bays and the queue, where the agent
    it becomes will be — and carries neither handle, since the order no longer decides
    when it runs and it is already running past the cap."""
    task = _queued(512)
    panel.store.queued_tasks = [task, _queued(508)]
    panel.store._begin_starting(task)
    panel._rebuild_agent_tasks()

    rows = _rows(panel, StartingTaskRow)
    assert len(rows) == 1
    assert "Auto · Review-req · #512 (@octocat)" in _row_text(rows[0])
    assert "starting" in _row_text(rows[0])
    from PySide6.QtWidgets import QPushButton

    assert rows[0].findChildren(QPushButton) == []
    assert [t.id for t in panel.store.queued_tasks] == ["review-req:508"]
    # One bay left of the cap of two, because the starting task holds the other.
    assert _row_kinds(panel) == ["StartingTaskRow", "FreeSlotsRow",
                                 "QueueAutoRunRow", "QueuedTaskRow"]
    assert _free_slots(panel) == 1


def test_a_starting_task_draws_above_a_session_nothing_is_known_about(panel, monkeypatch):
    """Sessions and starting tasks are ONE reading order, not two blocks.

    `STARTING` outranks `UNKNOWN` in `agentstate.STATE_ORDER`, and macOS ranks both
    row families through the one `AgentTaskStatus` — so a task whose spawn is under
    way draws above a session nothing could be learned about. Emitting every session
    first put the unknown one on top, which is the single adjacent pair where the two
    front-ends drew the README's order differently.
    """
    from diplomat_runtime import agentstate as A

    panel.store.auto_task_limit = 3
    register_run(512, pid=5121, tty="pts/1", label="Auto · #512")
    # A process table that could not be read: the run keeps its bay and says so.
    fake_probes(monkeypatch, processes=A.Observation.unavailable("ps failed"))
    task = _queued(508)
    panel.store.queued_tasks = [task]
    panel.store._begin_starting(task)
    panel._rebuild_agent_tasks()

    assert "unknown" in _row_text(_rows(panel, RunningTaskRow)[0])
    assert _row_kinds(panel) == ["StartingTaskRow", "RunningTaskRow", "FreeSlotsRow"]
    assert _free_slots(panel) == 1


def test_the_task_count_carries_a_starting_row(panel):
    """Clicking the last queued row would otherwise drop the count to zero for as
    long as its spawn takes."""
    task = _queued(512)
    panel.store.queued_tasks = [task]
    panel._rebuild_agent_tasks()
    assert _task_count(panel) == 1

    panel.store._begin_starting(task)
    panel._rebuild_agent_tasks()
    assert _task_count(panel) == 1


def test_execute_now_asks_the_store_to_run_that_task(panel):
    ran = []
    panel.store.execute_queued_task_async = ran.append
    panel.store.queued_tasks = [_queued(512), _queued(508)]
    panel._rebuild_agent_tasks()

    _run_button(_rows(panel, QueuedTaskRow)[1]).click()
    assert ran == ["review-req:508"]


def test_the_switch_that_holds_the_queue_sits_at_the_top_of_it(panel):
    """Where the queue starts, so the thing it governs is the thing under it — in the
    queue's header, over the one card every queued row shares."""
    panel.store.queued_tasks = [_queued(512), _queued(508)]
    panel._rebuild_agent_tasks()

    assert _row_kinds(panel) == ["FreeSlotsRow", "QueueAutoRunRow",
                                 "QueuedTaskRow", "QueuedTaskRow"]
    assert _free_slots(panel) == 2
    [header] = _rows(panel, QueueAutoRunRow)
    assert "QUEUED 2 auto-execute" in _row_text(header)
    [card] = _rows(panel, QueuedTasksCard)
    assert [row.parent() for row in _rows(panel, QueuedTaskRow)] == [card, card]


def test_the_switch_holds_the_queue_and_starts_it_again(panel, monkeypatch):
    polls = []
    monkeypatch.setattr(Store, "run_autofix_poll_async", lambda self: polls.append(1))
    panel.store.queued_tasks = [_queued(512)]
    panel._rebuild_agent_tasks()

    _switch(panel).setChecked(False)
    assert panel.store.queue_auto_run is False
    assert panel.store.drainable_tasks == []
    assert polls == []

    _switch(panel).setChecked(True)
    assert panel.store.queue_auto_run is True
    assert [t.id for t in panel.store.drainable_tasks] == ["review-req:512"]
    # The drain runs at the top of a poll, so without a kick here the queue would sit
    # still for a whole poll period after the press.
    assert polls == [1]


def test_a_held_queue_keeps_its_switch_once_the_list_empties(panel):
    """Off is the state that keeps the list empty, so a switch drawn only beside queued
    rows would be one there is no way back from."""
    panel.store.queue_auto_run = False
    panel._rebuild_agent_tasks()
    assert len(_rows(panel, QueueAutoRunRow)) == 1

    panel.store.queue_auto_run = True
    panel._rebuild_agent_tasks()
    assert _rows(panel, QueueAutoRunRow) == []  # nothing to say with the queue empty


def test_a_drop_reorders_the_queue_around_the_row_it_landed_on(panel):
    moved = []
    panel.store.move_queued_task = lambda dragged, onto: moved.append((dragged, onto))
    panel.store.queued_tasks = [_queued(512), _queued(508)]
    panel._rebuild_agent_tasks()

    # The row that receives the drop names the dragged one; the pair is what the
    # store's pure reorder takes, in that order.
    _rows(panel, QueuedTaskRow)[1].dropped.emit("review-req:512")
    assert moved == [("review-req:512", "review-req:508")]


def test_a_row_refuses_a_drop_of_itself(app):
    """Not a rearrangement — and accepting it would redraw the list for nothing."""
    row = QueuedTaskRow(task_id="review-req:512", label="l", glyph="☑",
                        hex_color="#FF2D78", paused=False)
    dropped = []
    row.dropped.connect(dropped.append)
    itself, mime_self = _drop_event("review-req:512")
    row.dropEvent(itself)
    assert dropped == []
    other, mime_other = _drop_event("review-req:508")
    row.dropEvent(other)
    assert dropped == ["review-req:508"]
    assert mime_self.text() and mime_other.text()  # kept alive: the event borrows them
    row.deleteLater()


def _switch(panel):
    """The queue's auto-execute switch. Re-read after every flip: the toggle rebuilds
    the list, which frees the row it was pressed on."""
    return _rows(panel, QueueAutoRunRow)[0].switch


def _row_kinds(panel) -> list[str]:
    """The task rows in the order the list draws them."""
    kinds = (RunningTaskRow, StartingTaskRow, FreeSlotsRow, QueueAutoRunRow, QueuedTaskRow)
    return [type(w).__name__ for w in _drawn(panel) if isinstance(w, kinds)]


def _task_count(panel) -> int:
    """The number in the section header's count capsule."""
    from diplomat_app.widgets import SectionHeader

    header = _rows(panel, SectionHeader)[0]
    from PySide6.QtWidgets import QLabel

    return int(
        next(c.text() for c in header.findChildren(QLabel) if c.text().isdigit())
    )


def _row_text(row) -> str:
    from PySide6.QtWidgets import QLabel

    from diplomat_app.widgets import ElidedLabel

    out = []
    for child in row.findChildren(QLabel):
        out.append(child._full if isinstance(child, ElidedLabel) else child.text())
    return " ".join(out)


def _run_button(row):
    from PySide6.QtWidgets import QPushButton

    return next(b for b in row.findChildren(QPushButton)
                if b.accessibleName() == "execute now")


def _drop_event(key: str):
    """A real QDropEvent carrying one queue key, plus the QMimeData it BORROWS — the
    event does not own it, so a caller that drops the reference gets a use-after-free
    the moment the widget reads it."""
    from PySide6.QtCore import QMimeData, QPointF, Qt
    from PySide6.QtGui import QDropEvent

    mime = QMimeData()
    mime.setText(key)
    event = QDropEvent(QPointF(1, 1), Qt.DropAction.MoveAction, mime,
                       Qt.MouseButton.LeftButton, Qt.KeyboardModifier.NoModifier)
    return event, mime


def test_a_cleanup_wears_the_machines_glyph_and_cannot_be_cancelled(panel):
    from PySide6.QtWidgets import QPushButton

    panel.store.queued_tasks = [panel.store.cleanup_task("m-1", "Cleanup · build on tower", 1)]
    panel._rebuild_agent_tasks()

    [row] = _rows(panel, QueuedTaskRow)
    assert _task_look("cleanup") == (glyphs.G_MACHINES, "#8E8E93")
    assert [b.accessibleName() for b in row.findChildren(QPushButton)] == ["execute now"]


def test_a_diplomat_comments_ask_wears_its_own_look_and_can_be_cancelled(panel):
    from PySide6.QtWidgets import QPushButton

    from diplomat_app.widgets import IconChip

    assert _task_look("command") == _task_look("command-issue") == (
        glyphs.G_COMMAND, "#AF52DE") == ("!", "#AF52DE")
    panel.store.queued_tasks = [autofix.QueuedTask(
        id="command:o/r#7",
        job=autofix.AgentJob(kind="command", audit_action="command", label="!Diplomat · #7",
                             prompt="P", pr_url="https://github.com/o/r/pull/7",
                             pr_number=7),
        attempt=1)]
    panel._rebuild_agent_tasks()

    [row] = _rows(panel, QueuedTaskRow)
    [chip] = row.findChildren(IconChip)
    assert (chip._glyph, chip._tint) == ("!", "#AF52DE")
    assert _row_text(row).strip() == "!Diplomat · #7"
    assert [b.accessibleName() for b in row.findChildren(QPushButton)] == [
        "cancel", "execute now"]