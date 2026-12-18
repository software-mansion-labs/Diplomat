"""Claude Code's first-run screens: read off an agent's pane, and holding its run's bay.

A run whose agent waits at the trust prompt or at the first-run theme picker reads as
at its prompt, which would give its bay back: with a cap of one, every poll would start
another agent that stops at the same screen. These pin that such a run keeps its bay,
in both languages.

Twin of the "first-run screens" checks in the core smoke binary
(``DiplomatCoreSmoke/main.swift``), which hold ``AgentActivity.firstRunScreen`` to the
same screens.
"""

from __future__ import annotations

from dataclasses import replace

import pytest

from diplomat_runtime import agentstate as A
from diplomat_runtime import apiwatch

from test_agent_state import (
    AT_PROMPT, PAST_DEADLINE, T0, WORKING, ev, item, proc, rec, released,
)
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

# Claude Code 2.1.326 started with --dangerously-skip-permissions, past the trust prompt,
# on an account that never accepted that mode.
BYPASS_SCREEN = """
────────────────────────────────────────────────────────────────────────────────
  WARNING: Claude Code running in Bypass Permissions mode

  In Bypass Permissions mode, Claude Code will not ask for your approval before running
  potentially dangerous commands.
  This mode should only be used in a sandboxed container/VM that has restricted internet access
  and can easily be restored if damaged.

  By proceeding, you accept all responsibility for actions taken while running in Bypass
  Permissions mode.

  https://code.claude.com/docs/en/security

  ❯ No, exit
    Yes, I accept

  Enter to confirm · Esc to cancel



"""

# The same build's REPL footer in each permission mode, with the notices under it.
REPL_FOOTERS = [
    "  ⏵⏵ bypass permissions on (shift+tab to cycle) · ← for agents",
    "  ⏸ manual mode on · ? for shortcuts",
    "  ⏵⏵ accept edits on (shift+tab to cycle)",
    "  ⏸ plan mode on (shift+tab to cycle)",
    "  ⏵⏵ auto mode on (shift+tab to cycle) · ← for agents",
]
REPL_NOTICES = """\
                                                       Not logged in · Run /login
                                         Update available · run brew upgrade claude-code
                                                                    ◐ medium · /effort"""


def repl(transcript: str, footer: str) -> str:
    """A REPL screen: the agent's transcript, its prompt box and its footer."""
    rule = "─" * 80
    return f"{transcript}\n{rule}\n❯ \n{rule}\n{footer}\n{REPL_NOTICES}\n"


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


def test_the_bypass_warning_is_its_own_screen():
    assert apiwatch.first_run_screen(BYPASS_SCREEN) == apiwatch.FIRST_RUN_BYPASS
    assert apiwatch.FIRST_RUN_PHRASES[apiwatch.FIRST_RUN_BYPASS] == "bypass-permissions warning"


@pytest.mark.parametrize("footer", REPL_FOOTERS)
def test_a_repl_quoting_a_first_run_screen_is_the_agents_own(footer):
    """An agent reviewing this code prints the markers; keys sent to its screen would
    land at its prompt."""
    for screen in (TRUST_SCREEN, SETUP_SCREEN, BYPASS_SCREEN):
        assert apiwatch.first_run_screen(repl(screen, footer)) is None


def test_each_repl_marker_alone_marks_a_footer():
    for marker in ("? for shortcuts", "shift+tab to cycle", "bypass permissions on",
                   "accept edits on", "plan mode on", "auto mode on", "manual mode on"):
        assert apiwatch.first_run_screen(repl(TRUST_SCREEN, f"  {marker}")) is None, marker


def test_a_repl_footer_left_above_a_dialog_does_not_hide_it():
    """Ten lines up is past the footer's deepest place and inside every dialog."""
    for screen, want in ((TRUST_SCREEN, apiwatch.FIRST_RUN_TRUST),
                         (BYPASS_SCREEN, apiwatch.FIRST_RUN_BYPASS)):
        assert apiwatch.first_run_screen(repl("● Done.", REPL_FOOTERS[0]) + screen) == want


# MARK: - The run it belongs to


def _tick(screen: str, **kw) -> A.Tick:
    return A.tick([rec(**kw)], ev(processes={4242: proc()}, tails={"pts/3": screen}),
                  T0, 1, A.RUN_DEADLINE)


@pytest.mark.parametrize("screen,want,phrase", [
    (TRUST_SCREEN, apiwatch.FIRST_RUN_TRUST, "trust prompt"),
    (SETUP_SCREEN, apiwatch.FIRST_RUN_SETUP, "first-run setup"),
    (BYPASS_SCREEN, apiwatch.FIRST_RUN_BYPASS, "bypass-permissions warning"),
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



def test_the_record_remembers_the_last_screen_it_could_read():
    def observe(record, tails, at):
        return A.observe_quiescence([record], tails, at)[0]

    seen = observe(rec(), A.Observation.present({"pts/3": TRUST_SCREEN}), T0)
    assert seen.at_first_run is True
    for unread in (A.Observation.unavailable("are unreadable"),
                   A.Observation.present({"pts/9": AT_PROMPT})):
        assert observe(seen, unread, T0 + 8).at_first_run is True
    assert observe(seen, A.Observation.present({"pts/3": AT_PROMPT}), T0 + 8).at_first_run is False


def test_a_run_that_moves_to_another_window_forgets_the_old_screen():
    moved = A.synthesize_untracked([rec(run_id="untracked:o/r#337", pid=None, untracked=True,
                                        at_first_run=True)],
                                   A.Observation.present({item(337): "pts/5"}), T0)
    assert (moved[0].tty, moved[0].at_first_run) == ("pts/5", False)


def test_the_record_carries_it_through_the_book():
    record = rec(at_first_run=True)
    assert A.RunRecord.from_json(record.to_json()) == record
    for written in ({}, {"atFirstRun": 1}, {"atFirstRun": "true"}):
        assert A.RunRecord.from_json({**rec().to_json(), **written}).at_first_run is False


@pytest.mark.parametrize("tails", [A.Observation.unavailable("are unreadable (tmux would not answer)"),
                                   A.Observation.present({"pts/9": AT_PROMPT})],
                         ids=["unreadable", "no-pane"])
def test_a_tick_that_cannot_read_the_screen_keeps_the_exemption(tails):
    """Twenty-one minutes at the trust prompt, then one tick blind: the run is not
    wedged, its bay is not handed on and its window is not closed."""
    first = A.tick([rec(dispatched_at=T0 - 1500)],
                   ev(processes={4242: proc(elapsed=1500)}, tails={"pts/3": TRUST_SCREEN}),
                   T0 - A.QUIET_TIMEOUT - 60, 1, A.RUN_DEADLINE)
    blind = A.tick(first.records, ev(processes={4242: proc(elapsed=1500)}, tails=tails),
                   T0, 1, A.RUN_DEADLINE)
    got = blind.states["r1"]
    assert (got.state, got.wedged) == (A.RUNNING, False)
    assert blind.cap_load == {"r1"} and blind.reapable == []
    forgot = replace(first.records[0], at_first_run=False)
    assert A.resolve_one(forgot, ev(processes={4242: proc(elapsed=1500)}, tails=tails),
                         T0, A.RUN_DEADLINE).wedged


def _still(record: A.RunRecord, screen: str, quiet: float, **evidence) -> A.Resolution:
    record = replace(record, quiet_digest=A.pane_digest(screen), quiet_since=T0 - quiet)
    return A.resolve_one(record, ev(tails={"pts/3": screen}, **evidence), T0, A.RUN_DEADLINE)


def test_a_released_run_at_a_first_run_screen_is_not_exempt():
    got = _still(released(), TRUST_SCREEN, A.QUIET_TIMEOUT + 60, processes={4242: proc()})
    assert (got.state, got.wedged) == (A.FINISHED, True)


@pytest.mark.parametrize("record,evidence", [
    (rec(run_id="untracked:o/r#337", pid=None, untracked=True, label="", kind=""),
     {"live_agents": {337: "pts/3"}}),
    (rec(dispatched_at=T0 - PAST_DEADLINE),
     {"processes": {4242: proc(elapsed=PAST_DEADLINE)},
      "tokens": A.Observation.unavailable("no limit readable")}),
], ids=["untracked", "no-token-reading"])
def test_the_exemption_lasts_one_run_deadline_of_stillness(record, evidence):
    """For the runs no deadline ends, the stillness backstop is the end."""
    held = _still(record, SETUP_SCREEN, A.RUN_DEADLINE - 60, **evidence)
    assert (held.state, held.first_run, held.wedged) == (
        A.AWAITING_INPUT, apiwatch.FIRST_RUN_SETUP, False)
    over = _still(record, SETUP_SCREEN, A.RUN_DEADLINE, **evidence)
    assert (over.state, over.wedged, over.occupying) == (A.FINISHED, True, False)


def test_the_exemption_follows_the_operators_deadline_and_the_default_while_it_is_off():
    record = rec(run_id="untracked:o/r#337", pid=None, untracked=True, label="", kind="")
    record = replace(record, quiet_digest=A.pane_digest(SETUP_SCREEN), quiet_since=T0 - 2 * 3600)
    evidence = ev(live_agents={337: "pts/3"}, tails={"pts/3": SETUP_SCREEN})
    assert A.resolve_one(record, evidence, T0, 3600.0).wedged
    assert not A.resolve_one(record, evidence, T0, None).wedged


@pytest.mark.parametrize("state", A.STATE_ORDER)
def test_a_first_run_screen_occupies_in_every_state_but_an_ended_one(state):
    held = A.Resolution("r1", state, "", first_run=apiwatch.FIRST_RUN_TRUST)
    assert held.occupying is (state not in A.ENDED)
    assert A.Resolution("r1", state, "", first_run=apiwatch.FIRST_RUN_TRUST,
                        lapsed=True).occupying is False


# MARK: - Both languages


@pytest.mark.skipif(not CORE_BIN, reason="DIPLOMAT_CORE_BIN not set")
def test_both_sides_resolve_first_run_screens_alike():
    still = {"quiet_digest": A.pane_digest(TRUST_SCREEN), "quiet_since": T0 - A.QUIET_TIMEOUT - 60}
    records = [
        rec(run_id="trust", pid=1, tty="pts/1", pr_number=301),
        rec(run_id="setup", pid=2, tty="pts/2", pr_number=302),
        rec(run_id="idle", pid=3, tty="pts/3", pr_number=303),
        rec(run_id="old", pid=4, tty="pts/4", pr_number=304, dispatched_at=T0 - PAST_DEADLINE),
        rec(run_id="still", pid=5, tty="pts/5", pr_number=305, **still),
        rec(run_id="untracked:o/r#306", pid=None, untracked=True, label="", kind="",
            tty="pts/6", pr_number=306, dispatched_at=T0 - PAST_DEADLINE),
        rec(run_id="bypass", pid=7, tty="pts/7", pr_number=307),
        rec(run_id="blind", pid=8, tty="pts/8", pr_number=308, at_first_run=True, **still),
        released(run_id="untracked:o/r#309", pid=9, tty="pts/9", pr_number=309, **still),
        rec(run_id="untracked:o/r#310", pid=None, untracked=True, label="", kind="",
            tty="pts/10", pr_number=310, quiet_digest=A.pane_digest(SETUP_SCREEN),
            quiet_since=T0 - A.RUN_DEADLINE),
        rec(run_id="quoting", pid=11, tty="pts/11", pr_number=311),
    ]
    evidence = ev(processes={1: proc(tty="pts/1"), 2: proc(tty="pts/2"),
                             3: proc(tty="pts/3"), 4: proc(tty="pts/4", elapsed=PAST_DEADLINE),
                             5: proc(tty="pts/5"), 7: proc(tty="pts/7"), 8: proc(tty="pts/8"),
                             9: proc(tty="pts/9"), 11: proc(tty="pts/11")},
                  tails={"pts/1": TRUST_SCREEN, "pts/2": SETUP_SCREEN, "pts/3": AT_PROMPT,
                         "pts/4": TRUST_SCREEN, "pts/5": TRUST_SCREEN, "pts/6": SETUP_SCREEN,
                         "pts/7": BYPASS_SCREEN, "pts/9": TRUST_SCREEN,
                         "pts/10": SETUP_SCREEN, "pts/11": repl(TRUST_SCREEN, REPL_FOOTERS[0])},
                  live_agents={306: "pts/6", 309: "pts/9", 310: "pts/10"})
    swift = _swift(_payload(records, evidence, limit=6))
    assert swift == _python(records, evidence, limit=6)
    states = swift["states"]
    assert {k: v["firstRun"] for k, v in states.items()} == {
        "trust": "trust", "setup": "setup", "idle": None, "old": None, "still": "trust",
        "untracked:o/r#306": "setup", "bypass": "bypass", "blind": None,
        "untracked:o/r#309": "trust", "untracked:o/r#310": "setup", "quoting": None}
    assert states["untracked:o/r#306"]["lapsed"]
    assert [k for k, v in states.items() if v["wedged"]] == ["untracked:o/r#309",
                                                             "untracked:o/r#310"]
    assert swift["capLoad"] == ["blind", "bypass", "setup", "still", "trust"]
    assert swift["freeSlots"] == 1
    assert {r["runId"]: r["atFirstRun"] for r in swift["records"]}["blind"] is True


@pytest.mark.skipif(not CORE_BIN, reason="DIPLOMAT_CORE_BIN not set")
def test_both_sides_hold_a_first_run_screen_for_the_operators_deadline():
    record = replace(rec(run_id="untracked:o/r#337", pid=None, untracked=True, label="", kind=""),
                     quiet_digest=A.pane_digest(SETUP_SCREEN), quiet_since=T0 - 2 * 3600)
    evidence = ev(live_agents={337: "pts/3"}, tails={"pts/3": SETUP_SCREEN})
    for deadline, wedged in ((3600.0, True), (None, False)):
        swift = _swift(_payload([record], evidence, deadline=deadline))
        assert swift == _python([record], evidence, deadline=deadline)
        assert swift["states"][record.run_id]["wedged"] is wedged
