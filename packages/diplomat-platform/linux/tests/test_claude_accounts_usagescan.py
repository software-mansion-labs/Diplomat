"""The token half of the telemetry with several Claude Code accounts: every account's
transcripts scanned, a counter per account kept across restarts, a task priced from
whichever account's directory it ran in, and the sample that carries all of it."""

from __future__ import annotations

import json
import time
from pathlib import Path

import pytest

from diplomat_runtime import appconfig, claudeaccounts, quota, telemetry, usagescan


@pytest.fixture
def home(tmp_path, monkeypatch) -> Path:
    home = tmp_path / "home"
    repo = tmp_path / "repo"
    for d in (home / ".claude" / "projects", home / ".claude-work" / "projects", repo):
        d.mkdir(parents=True)
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("DIPLOMAT_CLAUDE_DIR", str(home / ".claude"))
    monkeypatch.setattr(usagescan, "repo_roots", lambda: [repo])
    return home


def _configure(home: Path, *names: str) -> None:
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [
        {"name": n, "dir": str(home / (".claude" if n == "default" else f".claude-{n}"))}
        for n in names])


def _append(path: Path, *records: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "a", encoding="utf-8") as fh:
        for rec in records:
            fh.write(json.dumps(rec) + "\n")


def _turn(home: Path, tokens: int, *, repo: bool = True) -> dict:
    cwd = str(home.parent / "repo") if repo else "/elsewhere"
    return {"type": "assistant", "cwd": cwd,
            "message": {"usage": {"input_tokens": tokens, "output_tokens": 0}}}


def _cursor() -> dict:
    return json.loads(usagescan.cursor_path().read_text(encoding="utf-8"))


# MARK: - Counting


def test_every_accounts_transcripts_are_counted_and_kept_apart(home):
    _configure(home, "default", "work")
    work = str(home / ".claude-work")
    usagescan.totals()   # seeds

    _append(home / ".claude" / "projects" / "p" / "a.jsonl", _turn(home, 300))
    _append(home / ".claude-work" / "projects" / "q" / "b.jsonl",
            _turn(home, 500, repo=False))
    first = usagescan.totals()

    assert (first.repo, first.other) == (300, 500)
    assert first.accounts == {"": 300, work: 500}

    _append(home / ".claude-work" / "projects" / "q" / "b.jsonl", _turn(home, 40))
    second = usagescan.totals()

    assert (second.repo, second.other) == (340, 500)
    assert second.accounts == {"": 300, work: 540}
    assert _cursor()["totals"]["accounts"] == {"": 300, work: 540}


def test_with_none_configured_the_cursor_is_written_as_it_always_was(home):
    usagescan.totals()
    _append(home / ".claude" / "projects" / "p" / "a.jsonl", _turn(home, 700))
    _append(home / ".claude-work" / "projects" / "q" / "b.jsonl", _turn(home, 99))

    got = usagescan.totals()

    assert got == usagescan.Totals(repo=700.0, other=0.0)
    assert sorted(_cursor()) == ["files", "scannedAt", "startedAt", "totals"]
    assert sorted(_cursor()["totals"]) == ["other", "repo"]


def test_every_accounts_counter_starts_at_zero(home):
    usagescan.totals()
    _append(home / ".claude" / "projects" / "p" / "a.jsonl", _turn(home, 700))
    usagescan.totals()

    _configure(home, "default", "work")
    got = usagescan.totals()

    assert (got.repo, got.accounts) == (700, {"": 0, str(home / ".claude-work"): 0})


def test_an_account_taken_off_the_list_and_put_back_carries_on(home):
    _configure(home, "default", "work")
    work = str(home / ".claude-work")
    usagescan.totals()
    _append(home / ".claude-work" / "projects" / "q" / "b.jsonl", _turn(home, 500))
    usagescan.totals()

    _configure(home, "default")
    assert usagescan.totals().accounts == {"": 0}

    _configure(home, "default", "work")
    _append(home / ".claude-work" / "projects" / "q" / "c.jsonl", _turn(home, 25))
    assert usagescan.totals().accounts[work] == 525


def test_an_account_put_back_reads_only_what_its_transcripts_gained_meanwhile(home):
    """Its live transcript kept growing while it was off the list. With its cursor
    forgotten the file would be new on its return and read whole, counting again
    everything its counter already holds."""
    _configure(home, "default", "work")
    work = str(home / ".claude-work")
    live = home / ".claude-work" / "projects" / "q" / "b.jsonl"
    usagescan.totals()
    _append(live, _turn(home, 500))
    usagescan.totals()

    _configure(home, "default")
    usagescan.totals()
    assert str(live) in _cursor()["files"]
    _append(live, _turn(home, 25))

    _configure(home, "default", "work")
    assert usagescan.totals().accounts[work] == 525


def test_a_transcript_gone_from_a_scanned_directory_loses_its_cursor(home):
    _configure(home, "default", "work")
    gone = home / ".claude" / "projects" / "p" / "a.jsonl"
    _append(gone, _turn(home, 5))
    usagescan.totals()
    assert str(gone) in _cursor()["files"]

    gone.unlink()
    usagescan.totals()

    assert str(gone) not in _cursor()["files"]

def test_a_cursor_spelled_through_a_symlink_is_still_inside_its_directory(home, tmp_path):
    """A scanned directory reached through a symlink and a cursor written under the
    resolved path (or the other way round) name one place; a gone transcript there
    still loses its cursor."""
    real = tmp_path / "elsewhere" / ".claude-work"
    (real / "projects").mkdir(parents=True)
    link = home / ".claude-linked"
    link.symlink_to(real)
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [{"name": "work", "dir": str(link)}])
    gone = str(real.resolve() / "projects" / "q" / "gone.jsonl")
    usagescan.cursor_path().parent.mkdir(parents=True, exist_ok=True)
    usagescan.cursor_path().write_text(json.dumps({
        "startedAt": 1.0, "scannedAt": 2.0, "totals": {"repo": 0.0, "other": 0.0},
        "files": {gone: {"offset": 10, "mtime": 1.0}}}))

    usagescan.totals()

    assert gone not in _cursor()["files"]

def test_the_counters_are_kept_where_the_macos_scanner_keeps_them(home):
    """One cursor format for both front-ends: ``totals.accounts``, id -> tokens."""
    _configure(home, "default", "work")
    work = str(home / ".claude-work")
    usagescan.cursor_path().parent.mkdir(parents=True, exist_ok=True)
    usagescan.cursor_path().write_text(json.dumps({
        "startedAt": time.time() - 60, "scannedAt": time.time() - 30, "files": {},
        "totals": {"repo": 30.0, "other": 0.0, "accounts": {"": 10.0, work: 20.0}}}))
    _append(home / ".claude-work" / "projects" / "q" / "b.jsonl", _turn(home, 5))

    got = usagescan.totals()

    assert got.accounts == {"": 10.0, work: 25.0}
    assert _cursor()["totals"] == {"repo": 35.0, "other": 0.0,
                                   "accounts": {"": 10.0, work: 25.0}}
    assert "accounts" not in _cursor()

# MARK: - One task


def _session(path: Path, prompt: str, tokens: int, home: Path) -> None:
    _append(path, {"type": "user", "message": {"content": prompt}}, _turn(home, tokens))


def test_a_task_is_found_in_whichever_accounts_directory_it_ran_in(home):
    _configure(home, "default", "work")
    _session(home / ".claude-work" / "projects" / "q" / "s.jsonl", "review PR #41", 900, home)

    run = usagescan.task_run("review PR #41", time.time() - 60, time.time())

    assert run is not None and run.tokens == 900


def test_the_runs_own_account_is_searched_first(home):
    _configure(home, "default", "work")
    work = str(home / ".claude-work")
    _session(home / ".claude" / "projects" / "p" / "s.jsonl", "review PR #41", 100, home)
    _session(home / ".claude-work" / "projects" / "q" / "s.jsonl", "review PR #41", 900, home)
    start, end = time.time() - 60, time.time()

    assert usagescan.task_run("review PR #41", start, end).tokens == 100
    assert usagescan.task_run("review PR #41", start, end, account=work).tokens == 900


def test_a_finished_run_is_priced_from_its_own_accounts_directory(home, monkeypatch):
    """Two accounts can hold a transcript opening with the same prompt (a retry of one
    PR's review); the run's own account is the one that ran it."""
    from diplomat_runtime import agentregistry, agentstate
    from diplomat_app.store import Store
    from test_autofix import register_run

    _configure(home, "default", "work")
    work = claudeaccounts.configured()[1]
    record = register_run(7, ledger_key="review:h/o/r#7@aa", prompt="review PR #7")
    agentregistry.stage_account(record.run_id, work.id)
    _session(home / ".claude" / "projects" / "p" / "s.jsonl", "review PR #7", 100, home)
    _session(home / ".claude-work" / "projects" / "q" / "s.jsonl", "review PR #7", 900, home)
    agentregistry.done_path(record.run_id).write_text("0", encoding="utf-8")
    tick = agentstate.tick([record], agentstate.Evidence(
        processes=agentstate.Observation.present({}),
        sentinels=agentstate.Observation.present({record.run_id})), time.time(), 2)
    monkeypatch.setattr("diplomat_runtime.reviewaudit.audit", lambda *a: [])

    Store._retire_finished(Store(), tick)

    (task,) = telemetry.load().tasks
    assert task.tokens == 900

def test_a_run_on_an_account_taken_off_the_list_is_searched_there_first(home):
    _configure(home, "default")
    gone = str(home / ".claude-work")
    _session(home / ".claude" / "projects" / "p" / "s.jsonl", "review PR #41", 100, home)
    _session(home / ".claude-work" / "projects" / "q" / "s.jsonl", "review PR #41", 900, home)

    run = usagescan.task_run("review PR #41", time.time() - 60, time.time(), account=gone)

    assert run is not None and run.tokens == 900


def test_a_run_on_the_default_account_finds_it_unlisted(home):
    _configure(home, "work")
    _session(home / ".claude" / "projects" / "p" / "s.jsonl", "review PR #41", 100, home)

    assert usagescan.task_run("review PR #41", time.time() - 60, time.time(),
                              account="").tokens == 100

# MARK: - The sample


def _sample_store(monkeypatch, readings, totals):
    from diplomat_app.store import Store

    monkeypatch.setattr(quota, "readings", lambda *, insist=False: readings)
    monkeypatch.setattr(quota, "week_left", lambda *, insist=False: 0.5)
    monkeypatch.setattr(usagescan, "totals", lambda: totals)
    store = Store()
    store.run_telemetry_sample_async()
    assert store.wait_for_background() == []
    lines = telemetry.ledger_path().read_text(encoding="utf-8").splitlines()
    return [json.loads(line) for line in lines]


def test_the_sample_carries_every_accounts_reading_and_counter(home, monkeypatch):
    _configure(home, "default", "work", "gmail")
    work, gmail = str(home / ".claude-work"), str(home / ".claude-gmail")
    readings = {"": claudeaccounts.Reading(0.0, 1797200000.0),
                gmail: claudeaccounts.Reading(0.385, None)}
    totals = usagescan.Totals(repo=100.0, other=50.0,
                              accounts={"": 123456.0, work: 7890.0, gmail: 0.0})

    (sample,) = _sample_store(monkeypatch, readings, totals)

    assert sample.pop("at") == pytest.approx(time.time(), abs=60)
    assert sample == {
        "ev": "sample", "weekLeft": 0.0, "repoTokens": 100.0, "otherTokens": 50.0,
        "accounts": [
            {"id": "", "weekLeft": 0.0, "resetsAt": 1797200000.0, "tokens": 123456.0},
            {"id": work, "weekLeft": None, "resetsAt": None, "tokens": 7890.0},
            {"id": gmail, "weekLeft": 0.385, "resetsAt": None, "tokens": 0.0},
        ]}


def test_the_first_accounts_missing_reading_is_a_missing_week(home, monkeypatch):
    _configure(home, "work", "default")
    totals = usagescan.Totals(repo=0.0, other=0.0, accounts={})

    (sample,) = _sample_store(monkeypatch, {"": claudeaccounts.Reading(0.9, None)}, totals)

    assert sample["weekLeft"] is None
    assert [a["id"] for a in sample["accounts"]] == [str(home / ".claude-work"), ""]


def test_with_none_configured_the_sample_is_the_line_it_always_was(home, monkeypatch):
    (sample,) = _sample_store(monkeypatch, {}, usagescan.Totals(repo=1.0, other=2.0))

    assert sorted(sample) == ["at", "ev", "otherTokens", "repoTokens", "weekLeft"]
    assert (sample["weekLeft"], sample["repoTokens"], sample["otherTokens"]) == (0.5, 1.0, 2.0)