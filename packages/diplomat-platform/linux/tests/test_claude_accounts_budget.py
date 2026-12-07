"""Picking the Claude Code account for the next task: one answer for the budget
gate and the spawn, by the configured strategy, with the gate on or off."""

from __future__ import annotations

import json
import time
from pathlib import Path

import pytest

from diplomat_runtime import (agentregistry, agentstate, appconfig, autobudget, autofix,
                              claudeaccounts)

DAY = 86400.0


#: Ids of the accounts with no sign-in (:func:`quota.signed_in`).
_signed_out: set[str] = set()


@pytest.fixture
def home(tmp_path, monkeypatch) -> Path:
    home = tmp_path / "home"
    (home / ".claude").mkdir(parents=True)
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("DIPLOMAT_CLAUDE_DIR", str(home / ".claude"))
    _signed_out.clear()
    monkeypatch.setattr("diplomat_runtime.quota.signed_in",
                        lambda account: account.id not in _signed_out)
    autobudget._reset_cache()
    return home


def _configure(home: Path, *names: str, strategy: str = claudeaccounts.RESET) -> list[str]:
    """Accounts named ``names``, in that order: "default" is ``~/.claude``. Their ids."""
    dirs = [home / (".claude" if n == "default" else f".claude-{n}") for n in names]
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY,
                       [{"name": n, "dir": str(d)} for n, d in zip(names, dirs)])
    appconfig.set_value(claudeaccounts.STRATEGY_KEY, strategy)
    return ["" if n == "default" else str(d) for n, d in zip(names, dirs)]


def _probe(monkeypatch, by_id: dict[str, tuple[float, float | None]]) -> list[str]:
    """What the probe reads of each account: ``(fraction left, resets_at)``; an id not
    named has no reading. Returns the ids asked, in order."""
    asked: list[str] = []

    def reading(account, **_):
        asked.append(account.id)
        got = by_id.get(account.id)
        return None if got is None else claudeaccounts.Reading(*got)

    monkeypatch.setattr("diplomat_runtime.quota.reading", reading)
    return asked


def _gate(on: bool) -> None:
    appconfig.set_bool(appconfig.AUTO_BUDGET_GATE, on)
    autobudget._reset_cache()


# MARK: - The order


def test_reset_drains_the_account_whose_window_resets_soonest(home, monkeypatch):
    a, b = _configure(home, "a", "b")
    now = time.time()
    _probe(monkeypatch, {a: (0.8, now + 5 * DAY), b: (0.6, now + DAY)})

    assert autobudget.pick().account.id == b


def test_ordered_drains_the_first_while_it_has_room(home, monkeypatch):
    a, b = _configure(home, "a", "b", strategy=claudeaccounts.ORDERED)
    now = time.time()
    _probe(monkeypatch, {a: (0.8, now + 5 * DAY), b: (0.6, now + DAY)})

    assert autobudget.pick().account.id == a


def test_an_account_the_probe_cannot_read_comes_after_the_read_ones(home, monkeypatch):
    a, b = _configure(home, "a", "b")
    _probe(monkeypatch, {b: (0.5, time.time() + 3 * DAY)})

    assert autobudget.pick().account.id == b


# MARK: - The gate


def test_the_gate_skips_an_account_that_cannot_afford_a_task(home, monkeypatch):
    a, b = _configure(home, "a", "b", strategy=claudeaccounts.ORDERED)
    _probe(monkeypatch, {a: (0.05, None), b: (0.5, None)})

    picked = autobudget.pick()

    assert picked.account.id == b
    assert autobudget.decide(claude=True) == picked.budget
    assert picked.budget.affordable and picked.budget.left == pytest.approx(50.0)


def test_with_the_gate_off_an_account_with_any_room_is_used(home, monkeypatch):
    a, b = _configure(home, "a", "b", strategy=claudeaccounts.ORDERED)
    _probe(monkeypatch, {a: (0.05, None), b: (0.5, None)})
    _gate(False)

    assert autobudget.pick().account.id == a


def test_with_the_gate_off_an_empty_account_is_skipped(home, monkeypatch):
    a, b = _configure(home, "a", "b", strategy=claudeaccounts.ORDERED)
    _probe(monkeypatch, {a: (0.0, None), b: (0.05, None)})
    _gate(False)

    assert autobudget.pick().account.id == b


@pytest.mark.parametrize("gate", [True, False])
def test_when_every_account_is_empty_the_first_in_strategy_order_is_used(
        home, monkeypatch, gate):
    a, b = _configure(home, "a", "b")
    now = time.time()
    _probe(monkeypatch, {a: (0.0, now + 5 * DAY), b: (0.0, now + DAY)})
    _gate(gate)

    assert autobudget.pick().account.id == b


def test_an_unread_account_is_affordable_as_the_single_probe_always_was(home, monkeypatch):
    a, b = _configure(home, "a", "b")
    _probe(monkeypatch, {b: (0.05, None)})

    picked = autobudget.pick()

    assert picked.account.id == a
    assert picked.budget == autofix.Budget(affordable=True)


def test_when_every_account_refuses_the_closest_one_is_named(home, monkeypatch):
    a, b = _configure(home, "Personal", "Work", strategy=claudeaccounts.ORDERED)
    _probe(monkeypatch, {a: (0.10, None), b: (0.15, None)})

    budget = autobudget.decide(claude=True)

    assert not budget.affordable
    assert budget.left == pytest.approx(15.0)
    assert autobudget.shortfall(budget) == (
        "15.0% of the 7-day rate limit left on Work, under the 20.0% kept in hand "
        "until the ledger can price a task")
    # A spawn the gate does not hold still skips nothing that has room.
    assert autobudget.pick().account.id == a


def test_the_measured_shortfall_names_the_account_too():
    budget = autofix.Budget(affordable=False, window=autofix.WINDOW_WEEK, left=3.5,
                            needed=12.0, measured=True, account="Gmail")
    assert autobudget.shortfall(budget) == (
        "3.5% of the 7-day rate limit left on Gmail, under the 12.0% a task must "
        "fit inside")


@pytest.mark.parametrize("names", [(), ("solo",)])
def test_with_one_account_the_shortfall_reads_as_it_always_did(home, monkeypatch, names):
    ids = _configure(home, *names) if names else [""]
    _probe(monkeypatch, {ids[0]: (0.10, None)})

    budget = autobudget.decide(claude=True)

    assert budget.account == ""
    assert autobudget.shortfall(budget) == (
        "10.0% of the 7-day rate limit left, under the 20.0% kept in hand until the "
        "ledger can price a task")


@pytest.mark.parametrize("strategy", claudeaccounts.STRATEGIES)
@pytest.mark.parametrize("gate", [True, False])
def test_an_account_with_no_sign_in_is_never_picked(home, monkeypatch, strategy, gate):
    """A spawn there opens Claude Code's login screen and the agent never works."""
    a, b, c = _configure(home, "a", "b", "c", strategy=strategy)
    now = time.time()
    _signed_out.update({a, b})
    _probe(monkeypatch, {b: (0.9, now + DAY), c: (0.4, now + 5 * DAY)})
    _gate(gate)

    picked = autobudget.pick()

    assert picked.account.id == c
    assert picked.budget.left == pytest.approx(40.0)


def test_with_no_account_signed_in_the_pick_falls_back_as_before(home, monkeypatch):
    a, b = _configure(home, "a", "b", strategy=claudeaccounts.ORDERED)
    _signed_out.update({a, b})
    _probe(monkeypatch, {a: (0.0, None), b: (0.5, None)})

    assert autobudget.pick().account.id == b


def test_an_account_with_a_refused_token_is_still_picked(home, monkeypatch):
    """Signed in, it works: Claude Code refreshes an expired token on its next run."""
    a, b = _configure(home, "a", "b", strategy=claudeaccounts.ORDERED)
    _probe(monkeypatch, {b: (0.5, None)})

    assert autobudget.pick().account.id == a


# MARK: - One answer, published


def test_the_gate_and_the_spawn_share_one_pick(home, monkeypatch):
    a, b = _configure(home, "a", "b")
    asked = _probe(monkeypatch, {a: (0.5, None), b: (0.5, None)})

    autobudget.decide(claude=True)
    autobudget.account()

    assert asked == [a, b], "the spawn probed again rather than taking the gate's pick"


def test_a_pick_is_published_for_the_cores_claude_calls(home, monkeypatch):
    a, b = _configure(home, "a", "b", strategy=claudeaccounts.ORDERED)
    _probe(monkeypatch, {a: (0.0, None), b: (0.5, None)})

    autobudget.account()

    published = json.loads(claudeaccounts.current_path().read_text())
    assert published == {"id": b}
    assert claudeaccounts.current().id == b


def test_nothing_is_published_with_no_accounts_configured(home, monkeypatch):
    _probe(monkeypatch, {"": (0.5, None)})

    autobudget.decide(claude=True)

    assert not claudeaccounts.current_path().exists()


def test_switching_the_gate_is_not_answered_from_the_other_states_pick(home, monkeypatch):
    a, b = _configure(home, "a", "b", strategy=claudeaccounts.ORDERED)
    _probe(monkeypatch, {a: (0.05, None), b: (0.5, None)})
    now = time.time()

    assert autobudget.pick(now).account.id == b
    appconfig.set_bool(appconfig.AUTO_BUDGET_GATE, False)
    assert autobudget.pick(now).account.id == a


def test_a_settings_edit_is_picked_up_at_once(home, monkeypatch):
    a, b = _configure(home, "a", "b", strategy=claudeaccounts.ORDERED)
    now = time.time()
    _probe(monkeypatch, {a: (0.5, now + 5 * DAY), b: (0.5, now + DAY)})

    assert autobudget.pick(now).account.id == a
    appconfig.set_value(claudeaccounts.STRATEGY_KEY, claudeaccounts.RESET)
    assert autobudget.pick(now).account.id == b
    _configure(home, "b", "a", strategy=claudeaccounts.ORDERED)
    assert autobudget.pick(now).account.id == b

def test_a_pick_that_probes_nothing_folds_no_ledger(home, monkeypatch):
    """The UI thread takes the task's price from the last pick that probed, and none
    before there was one."""
    a, b = _configure(home, "a", "b", strategy=claudeaccounts.ORDERED)
    _probe(monkeypatch, {a: (0.05, None), b: (0.5, None)})

    def summarized():
        raise AssertionError("the ledger was folded on the UI thread")

    monkeypatch.setattr(autobudget, "_summary", summarized)
    first = autobudget.pick(probe=False)
    assert (first.account.id, first.budget.measured) == (b, False)

    monkeypatch.setattr(autobudget, "_summary", lambda *a: (None, 5))
    monkeypatch.setattr(autobudget, "_cost", lambda *a, **k: 7.5)
    now = time.time()
    autobudget.pick(now)
    monkeypatch.setattr(autobudget, "_summary", summarized)

    later = autobudget.pick(now + autobudget._TTL_SECS + 1, probe=False)
    assert (later.budget.needed, later.budget.measured) == (7.5, True)

# MARK: - The run deadline's reading


def test_a_run_is_asked_about_on_the_account_it_was_spawned_on(home, monkeypatch):
    a, b = _configure(home, "a", "b")
    _probe(monkeypatch, {a: (0.5, None), b: (0.0, None)})

    assert autobudget.tokens_left(["claude"], [a]) is True
    assert autobudget.tokens_left(["claude"], [b]) is False
    assert autobudget.tokens_left(["claude"], [a, b]) is False


def test_a_run_with_no_record_of_its_account_is_on_the_first(home, monkeypatch):
    a, b = _configure(home, "a", "b")
    _probe(monkeypatch, {a: (0.0, None), b: (0.5, None)})

    assert autobudget.tokens_left(["claude"], [None]) is False
    assert autobudget.tokens_left(["claude"]) is False


def test_a_run_on_an_account_since_taken_off_the_list_is_still_read(home, monkeypatch):
    a, b = _configure(home, "a", "b")
    gone = str(home / ".claude-gone")
    asked = _probe(monkeypatch, {a: (0.5, None), gone: (0.0, None)})

    assert autobudget.tokens_left(["claude"], [gone]) is False
    assert asked == [gone]


def test_the_runs_accounts_come_off_the_book(home, monkeypatch, tmp_path):
    monkeypatch.setattr(agentregistry, "run_dir", lambda run_id: tmp_path / "runs" / run_id)

    def run(run_id: str, cli: str | None, account: str | None) -> agentstate.RunRecord:
        (tmp_path / "runs" / run_id).mkdir(parents=True)
        if cli is not None:
            agentregistry.runner_path(run_id).write_text(cli)
        if account is not None:
            agentregistry.stage_account(run_id, account)
        return agentstate.RunRecord(run_id=run_id, dispatched_at=time.time(),
                                    source=agentstate.SOURCE_AUTO)

    records = [run("1", "claude", "/x/.claude-a"), run("2", "claude", None),
               run("3", "hermes", None), run("4", None, "")]

    assert agentregistry.claude_accounts_of(records) == {"/x/.claude-a", None, ""}

def test_a_run_with_no_runner_record_is_the_selected_runners(home, monkeypatch, tmp_path):
    monkeypatch.setattr(agentregistry, "run_dir", lambda run_id: tmp_path / "runs" / run_id)
    (tmp_path / "runs" / "1").mkdir(parents=True)
    agentregistry.stage_account("1", "/x/.claude-a")
    records = [agentstate.RunRecord(run_id="1", dispatched_at=time.time(),
                                    source=agentstate.SOURCE_AUTO)]

    assert agentregistry.claude_accounts_of(records) == {"/x/.claude-a"}
    appconfig.set_value(appconfig.AGENT_RUNNER, "hermes")
    assert agentregistry.claude_accounts_of(records) == set()