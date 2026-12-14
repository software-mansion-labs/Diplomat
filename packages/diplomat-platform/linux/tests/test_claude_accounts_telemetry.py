"""What the ledger writers put down for several Claude Code accounts, and the Python
side's own handling of it. The arithmetic is diffed against Swift in
``test_telemetry_parity.py``."""

from __future__ import annotations

import json

import pytest

from diplomat_runtime import telemetry


@pytest.fixture
def ledger():
    telemetry._reset_cache()
    return telemetry.ledger_path()


def _lines(path) -> list[dict]:
    return [json.loads(line) for line in path.read_text().splitlines()]


def test_a_sample_with_no_accounts_is_the_line_it_always_was(ledger):
    telemetry.record_sample(.5, 100.0, 200.0)
    telemetry.record_sample(.5, 100.0, 200.0, accounts=[])
    for event in _lines(ledger):
        assert set(event) == {"at", "ev", "weekLeft", "repoTokens", "otherTokens"}


def test_a_sample_carries_each_accounts_reading(ledger):
    telemetry.record_sample(0.0, 130_000.0, 1_346.0, accounts=[
        telemetry.AccountReading(id="", week_left=0.0, resets_at=1_797_200_000.0,
                                 tokens=123_456.0),
        telemetry.AccountReading(id="/home/me/.claude-gmail", week_left=.385,
                                 resets_at=None, tokens=7_890.0),
    ])
    assert _lines(ledger)[0]["accounts"] == [
        {"id": "", "weekLeft": 0.0, "resetsAt": 1_797_200_000.0, "tokens": 123_456.0},
        {"id": "/home/me/.claude-gmail", "weekLeft": .385, "resetsAt": None,
         "tokens": 7_890.0},
    ]
    assert telemetry.load().samples[0].accounts[1] == telemetry.AccountReading(
        id="/home/me/.claude-gmail", week_left=.385, resets_at=None, tokens=7_890.0)


def test_a_started_event_names_its_account(ledger):
    telemetry.record_started("review:h/o/r#1@aa")
    telemetry.record_started("review:h/o/r#2@bb", account="")
    telemetry.record_started("review:h/o/r#3@cc", account="/home/me/.claude-gmail")
    assert ["account" in e for e in _lines(ledger)] == [False, True, True]
    assert [t.account for t in telemetry.load().tasks] == [
        "", "", "/home/me/.claude-gmail"]


def test_a_sample_built_without_readings_carries_the_default_accounts():
    sample = telemetry.Sample(at=0.0, session_left=None, week_left=.4,
                              repo_tokens=10.0, other_tokens=5.0)
    assert sample.accounts == (telemetry.AccountReading(
        id="", week_left=.4, resets_at=None, tokens=15.0, legacy=True),)


def test_a_marker_sits_on_its_own_accounts_line_alone():
    line = telemetry.AccountLine(
        id="/y", points=(telemetry.AccountPoint(at=0.0, pct=80.0),
                         telemetry.AccountPoint(at=200.0, pct=60.0)),
        left_pct=60.0, resets_at=None)
    tasks = [telemetry.Task(key="a", started_at=100.0, account="/y"),
             telemetry.Task(key="b", started_at=100.0, account="/x")]
    spans = telemetry.task_span_series(tasks, now=200.0, days=1, accounts=[line])
    assert [sp.started_pct for sp in spans] == [70.0, None]

def test_a_legacy_reading_prices_only_against_another():
    """The default account configured, then the list emptied, then configured again. A
    sample without accounts counts every account's tokens, so across either switch the
    default account's own counter is no base for a delta: only the interval between the
    two legacy samples prices the week, 100k tokens over 1%."""
    lines = [json.dumps(e) for e in [
        {"at": 0, "ev": "sample", "weekLeft": .5, "repoTokens": 45e6, "otherTokens": 15e6,
         "accounts": [{"id": "", "weekLeft": .5, "tokens": 1000},
                      {"id": "/g", "weekLeft": .9, "tokens": 59_999_000}]},
        {"at": 900, "ev": "sample", "weekLeft": .49, "repoTokens": 45e6, "otherTokens": 15e6},
        {"at": 1800, "ev": "sample", "weekLeft": .48, "repoTokens": 45_075_000,
         "otherTokens": 15_025_000},
        {"at": 2700, "ev": "sample", "weekLeft": .47, "repoTokens": 0, "otherTokens": 0,
         "accounts": [{"id": "", "weekLeft": .47, "tokens": 90e6}]},
    ]]
    samples = telemetry.fold(lines).samples
    assert [r.legacy for s in samples for r in s.accounts] == [False, False, True, True, False]
    assert telemetry.calibrate(samples, session=False) == pytest.approx(1e7)