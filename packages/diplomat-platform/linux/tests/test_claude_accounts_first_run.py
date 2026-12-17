"""Claude Code's first-run screens: a run held at one keeps its bay, a trust prompt on
another account is answered where ``~/.claude`` trusts the folder, the operator is told
otherwise, and the pick skips an account not set up."""

from __future__ import annotations

import json
import os
import sys
import time
from pathlib import Path

import pytest

from diplomat_runtime import (agentregistry, appconfig, autobudget, claudeaccounts, quota,
                              tmuxwatch)
from diplomat_app.settingsbind import NORMAL, WARN
from test_apiwatch import (_open_like_a_spawn, _pane_of, _until, needs_tmux,  # noqa: F401
                           plain_shell)
from test_autofix import (ROOT, _fixture_root, agent_alive, fake_probes,  # noqa: F401
                          register_run, store)
from test_claude_accounts_budget import _probe
from test_claude_accounts_views import _editor, _statuses, app, make_view  # noqa: F401



def _trust(folder: str, cursor_on_yes: bool = False) -> str:
    """The trust prompt for ``folder`` as an 80-column pane shows it."""
    rows = [folder[i:i + 79] for i in range(0, len(folder), 79)]
    no, yes = ("  ", "❯ ") if cursor_on_yes else ("❯ ", "  ")
    return "\n".join([" Accessing workspace:", "", *(" " + r for r in rows), "",
                      " Quick safety check: Is this a project you created or one you trust?",
                      "", " Security guide", "", f" {no}No, exit",
                      f" {yes}Yes, I trust this folder", "",
                      " Enter to confirm · Esc to cancel", ""])


#: The screens as a tmux capture shows them.
TRUST = _trust(ROOT.path)
SETUP = """\
 Let's get started.
 Choose the text style that looks best with your terminal
 To change this later, run /theme
 ❯ ✔ Auto (match terminal)
     Dark mode"""

BYPASS = """\
  WARNING: Claude Code running in Bypass Permissions mode

  In Bypass Permissions mode, Claude Code will not ask for your approval
  before running potentially dangerous commands.
  This mode should only be used in a sandboxed container/VM that has
  restricted internet access and can easily be restored if damaged.

  By proceeding, you accept all responsibility for actions taken while running
  in Bypass Permissions mode.

  https://code.claude.com/docs/en/security

  ❯ No, exit
    Yes, I accept

  Enter to confirm · Esc to cancel
"""

LABEL = "Auto · Review · #7"
PR_URL = "https://github.com/o/r/pull/7"


@pytest.fixture
def home(tmp_path, monkeypatch) -> Path:
    home = tmp_path / "home"
    for d in (".claude", ".claude-work"):
        (home / d).mkdir(parents=True)
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("DIPLOMAT_CLAUDE_DIR", str(home / ".claude"))
    monkeypatch.setattr(quota.sys, "platform", "linux")
    autobudget._reset_cache()
    return home


def _configure(home: Path, *names: str) -> list[claudeaccounts.Account]:
    """Accounts named ``names``, used in that order; "default" is ``~/.claude``."""
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [
        {"name": n, "dir": str(home / (".claude" if n == "default" else f".claude-{n}"))}
        for n in names])
    appconfig.set_value(claudeaccounts.STRATEGY_KEY, claudeaccounts.ORDERED)
    return claudeaccounts.configured()


def _state(home: Path, account: claudeaccounts.Account, **fields) -> None:
    """Write ``account``'s Claude Code state file."""
    path = home / ".claude.json" if account.is_default else Path(account.dir) / ".claude.json"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(fields))


def _trusted(*folders: str) -> dict:
    return {"projects": {f: {"hasTrustDialogAccepted": True} for f in folders}}


# MARK: - The pick


@pytest.fixture
def signed_in(monkeypatch) -> set[str]:
    """Ids of the accounts holding a sign-in; every one until a test says otherwise."""
    ids: set[str] = set()
    monkeypatch.setattr("diplomat_runtime.quota.signed_in",
                        lambda account: not ids or account.id in ids)
    return ids


def test_an_account_not_set_up_is_skipped(home, signed_in, monkeypatch):
    default, work = _configure(home, "default", "work")
    _state(home, work)
    _probe(monkeypatch, {})

    assert autobudget.pick().account.id == work.id


def test_with_none_set_up_the_pick_falls_back_as_before(home, signed_in, monkeypatch):
    default, _work = _configure(home, "default", "work")
    _probe(monkeypatch, {})

    assert autobudget.pick().account.id == default.id


def test_a_signed_in_account_outranks_a_set_up_one(home, signed_in, monkeypatch):
    """Not set up, it stops at the setup screen, which is reported; not signed in, at a
    login nothing reports."""
    default, work = _configure(home, "default", "work")
    _state(home, default, hasCompletedOnboarding=True)
    signed_in.add(work.id)
    _probe(monkeypatch, {})

    assert autobudget.pick().account.id == work.id


# MARK: - Settings


def test_settings_says_an_account_is_not_set_up(make_view, home):
    default, _work = _configure(home, "default", "work")
    _state(home, default, hasCompletedOnboarding=True)
    for d in (".claude", ".claude-work"):
        (home / d / ".credentials.json").write_text(
            '{"claudeAiOauth": {"accessToken": "oat"}}')
    view = make_view()
    view.store.wait_for_background()
    from PySide6.QtWidgets import QApplication

    QApplication.processEvents()

    assert _statuses(view) == [("no reading", NORMAL),
                               ("not set up - run claude with it once", WARN)]


def test_not_signed_in_is_said_before_not_set_up(make_view, home):
    _configure(home, "default", "work")
    view = make_view()

    _editor(view)._on_readings({}, {""}, set())

    assert _statuses(view) == [("not set up - run claude with it once", WARN),
                               ("not signed in", WARN)]


# MARK: - The tick


@pytest.fixture
def first_run(store, home, monkeypatch):
    """A run on ``pts/3`` past its first-turn grace, the feed's first-run lines, and the
    keys sent to its pane: ``(run, lines, sent)``. :func:`_screen` sets what it shows."""
    from diplomat_app import store as store_module

    run = register_run(7, pid=4242, tty="pts/3", dispatched_at=time.time() - 3600,
                       label=LABEL)
    lines: list[str] = []
    real_log = store_module.activity.log

    def log(source, action, detail):
        if action == "first-run":
            lines.append(detail)
        else:
            real_log(source, action, detail)

    monkeypatch.setattr(store_module.activity, "log", log)
    sent: list[tuple[str, tuple[str, ...]]] = []
    monkeypatch.setattr(tmuxwatch, "pane_on_tty", lambda tty: tmuxwatch.Pane(
        pane_id="%0", tty=f"/dev/{tty}", tail="", server="diplomat-x",
        screen=_screens.get(tty, "")))
    monkeypatch.setattr(tmuxwatch, "send_keys",
                        lambda p, *keys: sent.append((p.pane_id, keys)) or True)
    return run, lines, sent


#: What each tty's pane shows, for the fixture's `pane_on_tty`.
_screens: dict[str, str] = {}


def _screen(monkeypatch, tail: str) -> None:
    monkeypatch.setitem(_screens, "pts/3", tail)
    fake_probes(monkeypatch, processes=agent_alive(4242, tty="pts/3", elapsed=3600),
                tails={"pts/3": tail})


def _on(home: Path, run, account_name: str, *trusted: str) -> claudeaccounts.Account:
    """``run`` on the account named ``account_name``, with ``~/.claude`` trusting
    ``trusted``. Returns that account."""
    accounts = {a.name: a for a in _configure(home, "default", "work")}
    agentregistry.stage_account(run.run_id, accounts[account_name].id)
    _state(home, accounts["default"], hasCompletedOnboarding=True, **_trusted(*trusted))
    return accounts[account_name]


def test_a_trust_prompt_holds_its_bay_and_blocks_its_pr(store, home, first_run,
                                                        monkeypatch):
    """Read as at its prompt, every poll started another agent that stopped there."""
    _screen(monkeypatch, TRUST)
    store.auto_task_limit = 1

    store._settle_agents()

    assert store.free_auto_slots == 0
    assert store._in_flight(PR_URL)


def test_the_setup_screen_holds_its_bay(store, home, first_run, monkeypatch):
    _screen(monkeypatch, SETUP)
    store.auto_task_limit = 1

    store._settle_agents()

    assert store.free_auto_slots == 0


def test_a_trust_prompt_the_default_account_answers_is_answered_once(store, home,
                                                                     first_run,
                                                                     monkeypatch):
    run, lines, sent = first_run
    _on(home, run, "work", os.path.dirname(ROOT.path))
    _screen(monkeypatch, TRUST)

    store._settle_agents()
    store._settle_agents()

    assert sent == [("%0", ("Down", "Enter"))]
    assert lines == [f"Trusted {ROOT.path} for account work, as ~/.claude does"]


def test_a_folder_the_default_account_does_not_trust_is_left_to_the_operator(
        store, home, first_run, monkeypatch):
    run, lines, sent = first_run
    work = _on(home, run, "work", "/src/other")
    _screen(monkeypatch, TRUST)

    store._settle_agents()
    store._settle_agents()

    assert sent == []
    assert lines == [f"{LABEL} waits at Claude Code's trust prompt for {ROOT.path} on "
                     f"account work: run CLAUDE_CONFIG_DIR={work.dir} claude there once"]


def test_a_run_on_the_default_account_is_not_answered(store, home, first_run, monkeypatch):
    run, lines, sent = first_run
    _on(home, run, "default", ROOT.path)
    _screen(monkeypatch, TRUST)

    store._settle_agents()

    assert sent == []
    assert lines == [f"{LABEL} waits at Claude Code's trust prompt for {ROOT.path} on "
                     "account default: run claude there once"]


def test_the_setup_screen_is_never_answered(store, home, first_run, monkeypatch):
    run, lines, sent = first_run
    work = _on(home, run, "work", ROOT.path)
    _screen(monkeypatch, SETUP)

    store._settle_agents()
    store._settle_agents()

    assert sent == []
    assert lines == [f"{LABEL} waits at Claude Code's first-run setup on account work: "
                     f"run CLAUDE_CONFIG_DIR={work.dir} claude there once"]


def test_the_bypass_warning_is_never_answered(store, home, first_run, monkeypatch):
    run, lines, sent = first_run
    work = _on(home, run, "work", ROOT.path)
    _screen(monkeypatch, BYPASS)

    store._settle_agents()
    store._settle_agents()

    assert sent == []
    assert lines == [f"{LABEL} waits at Claude Code's bypass-permissions warning on "
                     f"account work: run CLAUDE_CONFIG_DIR={work.dir} claude "
                     "--dangerously-skip-permissions there once"]


def test_a_run_in_no_tmux_pane_is_left_to_the_operator(store, home, first_run, monkeypatch):
    run, lines, sent = first_run
    _on(home, run, "work", ROOT.path)
    _screen(monkeypatch, TRUST)
    monkeypatch.setattr(tmuxwatch, "pane_on_tty", lambda tty: None)

    store._settle_agents()

    assert sent == []
    assert lines[0].startswith(f"{LABEL} waits at Claude Code's trust prompt")


def test_a_pane_that_moved_on_is_not_typed_into(store, home, first_run, monkeypatch):
    """The tick's screen may be seconds old; an Enter in a prompt the operator is typing
    at would send what they typed."""
    run, lines, sent = first_run
    _on(home, run, "work", ROOT.path)
    _screen(monkeypatch, TRUST)
    monkeypatch.setitem(_screens, "pts/3", "❯ half a sentence")

    store._settle_agents()

    assert sent == []
    assert lines[0].startswith(f"{LABEL} waits at Claude Code's trust prompt")


def test_a_menu_whose_cursor_left_no_exit_is_not_answered(store, home, first_run,
                                                          monkeypatch):
    """The menu wraps: Down from "Yes, I trust this folder" lands on "No, exit", and
    Enter there makes Claude Code exit."""
    run, lines, sent = first_run
    work = _on(home, run, "work", ROOT.path)
    _screen(monkeypatch, _trust(ROOT.path, cursor_on_yes=True))

    store._settle_agents()
    store._settle_agents()

    assert sent == []
    assert lines == [f"{LABEL} waits at Claude Code's trust prompt for {ROOT.path} on "
                     f"account work: run CLAUDE_CONFIG_DIR={work.dir} claude there once"]


def test_a_prompt_for_another_folder_is_not_answered(store, home, first_run, monkeypatch):
    """A spawn whose `cd` into a missing checkout failed asks about wherever it stayed."""
    run, lines, sent = first_run
    _on(home, run, "work", "/")
    _screen(monkeypatch, _trust("/"))

    store._settle_agents()

    assert sent == []
    assert lines[0].startswith(f"{LABEL} waits at Claude Code's trust prompt for "
                               f"{ROOT.path} on account work")


def test_a_folder_the_prompt_wraps_is_read_whole(store, home, first_run, monkeypatch,
                                                 tmp_path):
    run, _lines, sent = first_run
    checkout = tmp_path / "a-checkout-whose-path-takes-more-than-one-row-of-an-80-column-pane"
    checkout.mkdir()
    assert len(str(checkout)) > 79
    agentregistry.stage_directory(run.run_id, str(checkout))
    _on(home, run, "work", str(tmp_path))
    _screen(monkeypatch, _trust(str(checkout)))

    store._settle_agents()

    assert sent == [("%0", ("Down", "Enter"))]


def test_the_prompts_folder_is_compared_through_symlinks(store, home, first_run,
                                                         monkeypatch, tmp_path):
    """Claude Code names the folder by its physical path."""
    run, lines, sent = first_run
    (tmp_path / "real").mkdir()
    (tmp_path / "link").symlink_to(tmp_path / "real")
    agentregistry.stage_directory(run.run_id, str(tmp_path / "link"))
    _on(home, run, "work", str(tmp_path / "real"))
    _screen(monkeypatch, _trust(str(tmp_path / "real")))

    store._settle_agents()

    assert sent == [("%0", ("Down", "Enter"))]
    assert lines == [f"Trusted {tmp_path / 'link'} for account work, as ~/.claude does"]


def test_a_run_with_no_label_is_named_by_its_id(store, home, first_run, monkeypatch):
    _run, lines, _sent = first_run
    unlabelled = register_run(8, pid=4343, tty="pts/4", dispatched_at=time.time() - 3600)
    fake_probes(monkeypatch,
                processes={**agent_alive(4242, tty="pts/3", elapsed=3600),
                           **agent_alive(4343, tty="pts/4", elapsed=3600)},
                tails={"pts/3": "❯", "pts/4": SETUP})

    store._settle_agents()

    assert lines == [f"{unlabelled.run_id} waits at Claude Code's first-run setup on "
                     "account Claude Code: run claude there once"]


def test_a_run_in_its_own_checkout_asks_about_that_folder(store, home, first_run,
                                                          monkeypatch):
    run, lines, sent = first_run
    _on(home, run, "work", ROOT.path)
    agentregistry.stage_directory(run.run_id, "/src/other")
    _screen(monkeypatch, TRUST)

    store._settle_agents()

    assert sent == []
    assert lines[0].startswith(f"{LABEL} waits at Claude Code's trust prompt for "
                               "/src/other on account work")


def test_an_agent_diplomat_did_not_start_is_left_alone(store, home, first_run, monkeypatch):
    """One the operator started in a new folder is theirs to answer."""
    _run, lines, sent = first_run
    _configure(home, "default", "work")
    fake_probes(monkeypatch, processes=agent_alive(4242, tty="pts/3", elapsed=3600),
                live_prs={512}, tails={"pts/3": "❯", "pts/512": TRUST})

    t = store._settle_agents()

    assert [s.first_run for r, s in t.rows if r.untracked] == ["trust"]
    assert lines == [] and sent == []


def test_each_screen_a_run_reaches_is_reported_once_until_it_retires(store, home,
                                                                     first_run,
                                                                     monkeypatch):
    run, lines, _sent = first_run
    _screen(monkeypatch, SETUP)
    store._settle_agents()
    _screen(monkeypatch, TRUST)
    store._settle_agents()
    store._settle_agents()
    assert [line.split(" on account")[0] for line in lines] == [
        f"{LABEL} waits at Claude Code's first-run setup",
        f"{LABEL} waits at Claude Code's trust prompt for {ROOT.path}"]

    store._write_book(lambda: agentregistry.forget({run.run_id}))
    store._settle_agents()

    assert store._first_run_noted == set()


# MARK: - The pane, through a real tmux

#: Shows the trust prompt's answer line, then writes every byte typed at it to a file
#: until Enter.
_READER = r"""
import os, sys, tty
tty.setraw(0)
os.write(1, b"Yes, I trust this folder\r\n")
got = b""
while not got.endswith(b"\r"):
    got += os.read(0, 16)
open(sys.argv[1], "wb").write(got)
"""


@needs_tmux
@pytest.mark.usefixtures("plain_shell")
def test_down_then_enter_reach_the_runs_own_pane(tmp_path):
    script, typed = tmp_path / "reader.py", tmp_path / "typed"
    script.write_text(_READER)
    name = _open_like_a_spawn(f"{sys.executable} {script} {typed}; sleep 120")
    pane_id, tty = _pane_of(name, name)
    tty = tty.removeprefix("/dev/")
    _until(lambda: "trust this folder" in getattr(tmuxwatch.pane_on_tty(tty), "tail", ""),
           "showed the prompt")

    pane = tmuxwatch.pane_on_tty(tty)
    assert (pane.server, pane.pane_id, pane.tty.removeprefix("/dev/")) == (name, pane_id, tty)
    assert pane.screen.startswith("Yes, I trust this folder\n\n")
    assert tmuxwatch.send_keys(pane, "Down", "Enter") is True
    _until(typed.exists, "read the keys")
    assert typed.read_bytes() == b"\x1b[B\r"

    assert tmuxwatch.pane_on_tty("pts/999999") is None