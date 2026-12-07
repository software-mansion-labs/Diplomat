"""Claude Code's first-run screens: read off an agent's pane, and holding its run's bay.

A run whose agent stopped at the trust prompt or at the first-run theme picker reads
as at its prompt, and a run at its prompt gives its bay back: with a cap of one, every
poll started another agent that stopped at the same screen. These pin that such a run
keeps its bay, in both languages.

Twin of the "first-run screens" checks in the core smoke binary
(``DiplomatCoreSmoke/main.swift``), which hold ``AgentActivity.firstRunScreen`` to the
same screens.
"""

from __future__ import annotations

import pytest

from diplomat_runtime import agentstate as A
from diplomat_runtime import apiwatch

from test_agent_state import AT_PROMPT, PAST_DEADLINE, T0, WORKING, ev, item, proc, rec
from test_agent_state_parity import CORE_BIN, _payload, _python, _swift

# tmux captures of Claude Code 2.1.326: in a folder its account never trusted (path
# shortened), and on a config directory that never finished its first run (welcome
# banner cut).
TRUST_SCREEN = """
────────────────────────────────────────────────────────────────────────────────
 Accessing workspace:

 /Users/me/dev/repo

 Quick safety check: Is this a project you created or one you trust? (Like your own code, a
 well-known open source project, or work from your team). If not, take a moment to review what's in
 this folder first.

 Claude Code'll be able to read, edit, and execute files here.

 Security guide

 ❯ No, exit
   Yes, I trust this folder

 Enter to confirm · Esc to cancel



"""

SETUP_SCREEN = """
 Let's get started.

 Choose the text style that looks best with your terminal
 To change this later, run /theme

 ❯ ✔ Auto (match terminal)
     Dark mode
     Light mode
     Dark mode (colorblind-friendly)
     Light mode (colorblind-friendly)
     Dark mode (ANSI colors only)
     Light mode (ANSI colors only)

 ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
  1  function greet() {
  2 -  console.log("Hello, World!");
  2 +  console.log("Hello, Claude!");
  3  }
 ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
  Syntax theme: Monokai Extended (ctrl+t to disable)



"""


# MARK: - Reading the screen


def test_each_screen_is_read_off_its_capture():
    assert apiwatch.first_run_screen(TRUST_SCREEN) == apiwatch.FIRST_RUN_TRUST
    assert apiwatch.first_run_screen(SETUP_SCREEN) == apiwatch.FIRST_RUN_SETUP
    for other in (AT_PROMPT, WORKING, ""):
        assert apiwatch.first_run_screen(other) is None


def test_a_marker_a_narrow_pane_wrapped_or_coloured_still_reads():
    wrapped = TRUST_SCREEN.replace("Yes, I trust this folder", "Yes, I tru\n st this  folder")
    coloured = SETUP_SCREEN.replace("Choose the text", "\x1b[1mCHOOSE\x1b[22m the \x1b[38;5;2mtext")
    assert apiwatch.first_run_screen(wrapped) == apiwatch.FIRST_RUN_TRUST
    assert apiwatch.first_run_screen(coloured) == apiwatch.FIRST_RUN_SETUP


def test_a_marker_left_in_scrollback_is_not_a_screen():
    """The trust marker sits second from the bottom, so 28 later lines leave it on the
    thirtieth and 29 push it out."""
    def after(n: int) -> str:
        return TRUST_SCREEN + "\n".join(f"line {i}" for i in range(n))

    assert apiwatch.first_run_screen(after(28)) == apiwatch.FIRST_RUN_TRUST
    assert apiwatch.first_run_screen(after(29)) is None
    assert apiwatch.first_run_screen(TRUST_SCREEN + WORKING) is None


# MARK: - The run it belongs to


def _tick(screen: str, **kw) -> A.Tick:
    return A.tick([rec(**kw)], ev(processes={4242: proc()}, tails={"pts/3": screen}),
                  T0, 1, A.RUN_DEADLINE)


@pytest.mark.parametrize("screen,want,phrase", [
    (TRUST_SCREEN, apiwatch.FIRST_RUN_TRUST, "trust prompt"),
    (SETUP_SCREEN, apiwatch.FIRST_RUN_SETUP, "first-run setup"),
])
def test_a_run_at_a_first_run_screen_holds_its_bay_and_its_pr(screen, want, phrase):
    t = _tick(screen)
    got = t.states["r1"]
    assert (got.state, got.first_run) == (A.AWAITING_INPUT, want)
    assert got.reason == f"pid 4242 alive; at Claude Code's {phrase}"
    assert got.occupying and t.cap_load == {"r1"} and t.free_slots == 0
    assert t.in_flight(item(337))


def test_the_same_run_at_its_prompt_gives_its_bay_back():
    t = _tick(AT_PROMPT)
    got = t.states["r1"]
    assert (got.state, got.first_run, got.occupying) == (A.AWAITING_INPUT, None, False)
    assert t.cap_load == set() and t.free_slots == 1


def test_a_first_run_screen_seconds_after_dispatch_is_already_one():
    got = _tick(TRUST_SCREEN, dispatched_at=T0 - 6).states["r1"]
    assert (got.state, got.first_run, got.occupying) == (
        A.AWAITING_INPUT, apiwatch.FIRST_RUN_TRUST, True)


def test_the_run_deadline_ends_a_run_held_at_a_first_run_screen():
    record = rec(dispatched_at=T0 - PAST_DEADLINE)
    got = A.resolve_one(record, ev(processes={4242: proc(elapsed=PAST_DEADLINE)},
                                   tails={"pts/3": TRUST_SCREEN}), T0, A.RUN_DEADLINE)
    assert (got.state, got.expired, got.occupying) == (A.FINISHED, True, False)
    assert got.reason == ("pid 4242 alive; at Claude Code's trust prompt; has run for 5h, "
                          "past the 4h deadline")


def test_an_untracked_agent_at_a_first_run_screen_lapses_past_the_deadline():
    record = rec(run_id="untracked:o/r#337", pid=None, untracked=True, label="", kind="",
                 dispatched_at=T0 - PAST_DEADLINE)
    got = A.resolve_one(record, ev(live_agents={337: "pts/3"}, tails={"pts/3": SETUP_SCREEN}),
                        T0, A.RUN_DEADLINE)
    assert (got.state, got.first_run, got.lapsed, got.occupying) == (
        A.AWAITING_INPUT, apiwatch.FIRST_RUN_SETUP, True, False)


def test_a_first_run_screen_unchanged_past_the_stillness_timeout_keeps_its_bay():
    """Still by nature: ended by the stillness backstop, its bay went to the next poll,
    whose agent stopped at the same screen."""
    def still_for_21m(screen: str) -> A.Tick:
        record = rec(quiet_digest=A.pane_digest(screen),
                     quiet_since=T0 - A.QUIET_TIMEOUT - 60)
        return A.tick([record], ev(processes={4242: proc()}, tails={"pts/3": screen}),
                      T0, 1, A.RUN_DEADLINE)

    t = still_for_21m(TRUST_SCREEN)
    got = t.states["r1"]
    assert (got.state, got.wedged, got.first_run) == (
        A.AWAITING_INPUT, False, apiwatch.FIRST_RUN_TRUST)
    assert t.cap_load == {"r1"} and t.reapable == [] and t.retirable == []
    assert still_for_21m(AT_PROMPT).states["r1"].wedged


@pytest.mark.parametrize("state", A.STATE_ORDER)
def test_a_first_run_screen_occupies_in_every_state_but_an_ended_one(state):
    held = A.Resolution("r1", state, "", first_run=apiwatch.FIRST_RUN_TRUST)
    assert held.occupying is (state not in A.ENDED)
    assert A.Resolution("r1", state, "", first_run=apiwatch.FIRST_RUN_TRUST,
                        lapsed=True).occupying is False


# MARK: - Both languages


@pytest.mark.skipif(not CORE_BIN, reason="DIPLOMAT_CORE_BIN not set")
def test_both_sides_resolve_first_run_screens_alike():
    records = [
        rec(run_id="trust", pid=1, tty="pts/1", pr_number=301),
        rec(run_id="setup", pid=2, tty="pts/2", pr_number=302),
        rec(run_id="idle", pid=3, tty="pts/3", pr_number=303),
        rec(run_id="old", pid=4, tty="pts/4", pr_number=304, dispatched_at=T0 - PAST_DEADLINE),
        rec(run_id="still", pid=5, tty="pts/5", pr_number=305,
            quiet_digest=A.pane_digest(TRUST_SCREEN), quiet_since=T0 - A.QUIET_TIMEOUT),
        rec(run_id="untracked:o/r#306", pid=None, untracked=True, label="", kind="",
            tty="pts/6", pr_number=306, dispatched_at=T0 - PAST_DEADLINE),
    ]
    evidence = ev(processes={1: proc(tty="pts/1"), 2: proc(tty="pts/2"),
                             3: proc(tty="pts/3"), 4: proc(tty="pts/4", elapsed=PAST_DEADLINE),
                             5: proc(tty="pts/5")},
                  tails={"pts/1": TRUST_SCREEN, "pts/2": SETUP_SCREEN, "pts/3": AT_PROMPT,
                         "pts/4": TRUST_SCREEN, "pts/5": TRUST_SCREEN, "pts/6": SETUP_SCREEN},
                  live_agents={306: "pts/6"})
    swift = _swift(_payload(records, evidence, limit=3))
    assert swift == _python(records, evidence, limit=3)
    assert {k: v["firstRun"] for k, v in swift["states"].items()} == {
        "trust": "trust", "setup": "setup", "idle": None, "old": None, "still": "trust",
        "untracked:o/r#306": "setup"}
    assert swift["states"]["untracked:o/r#306"]["lapsed"]
    assert swift["capLoad"] == ["setup", "still", "trust"] and swift["freeSlots"] == 0