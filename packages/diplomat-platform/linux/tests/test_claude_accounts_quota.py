"""The quota probe with several Claude Code accounts: each read with its own
credentials and cached on its own, the window's reset time parsed off the endpoint's
answer, and the single-valued callers still answering for the first account."""

from __future__ import annotations

import json
import socket
import threading
import time
from datetime import datetime, timezone
from pathlib import Path

import pytest

from diplomat_runtime import appconfig, claudeaccounts, quota

RESETS = "2026-12-08T07:00:00.323287+00:00"
RESETS_AT = datetime(2026, 12, 8, 7, 0, 0, tzinfo=timezone.utc).timestamp()
#: The real one, which ``home`` stubs out.
_SLEEP = time.sleep


@pytest.fixture
def home(tmp_path, monkeypatch) -> Path:
    """A home whose ``~/.claude`` is the default account, probe switched on, on Linux
    (the credentials file alone)."""
    home = tmp_path / "home"
    (home / ".claude").mkdir(parents=True)
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("DIPLOMAT_CLAUDE_DIR", str(home / ".claude"))
    monkeypatch.setenv("DIPLOMAT_QUOTA_PROBE", "1")
    monkeypatch.setattr(quota.sys, "platform", "linux")
    monkeypatch.setattr(quota.time, "sleep", lambda _: None)
    quota._reset_cache()
    return home


def _account(home: Path, name: str, token: str | None) -> dict:
    d = home / name
    d.mkdir(exist_ok=True)
    if token is not None:
        (d / ".credentials.json").write_text(
            json.dumps({"claudeAiOauth": {"accessToken": token}}))
    return {"name": name, "dir": str(d)}


def _answers(monkeypatch, by_token: dict[str, dict | None]) -> list[str]:
    asked: list[str] = []

    def fetch(token):
        asked.append(token)
        return by_token.get(token)

    monkeypatch.setattr(quota, "_fetch", fetch)
    return asked


def _week(util: float, resets: str | None = None) -> dict:
    window: dict = {"utilization": util}
    if resets is not None:
        window["resets_at"] = resets
    return {"five_hour": None, "seven_day": window}


def test_every_account_is_read_with_its_own_credentials(home, monkeypatch):
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [
        _account(home, ".claude", "oat-default"),
        _account(home, ".claude-gmail", "oat-gmail"),
        _account(home, ".claude-swm", None)])   # signed in nowhere this probe can see
    asked = _answers(monkeypatch, {"oat-default": _week(100.0, RESETS),
                                   "oat-gmail": _week(61.5)})

    got = quota.readings()

    assert got == {
        "": claudeaccounts.Reading(week_left=0.0, resets_at=RESETS_AT),
        str(home / ".claude-gmail"): claudeaccounts.Reading(week_left=0.385, resets_at=None),
    }
    assert asked == ["oat-default", "oat-gmail"]
    # Two rounds, two readings: the account with nothing to ask with is no round.
    assert quota.probe_stats() == (2, 2)


def test_one_accounts_refusal_leaves_the_others_reading_alone(home, monkeypatch):
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [
        _account(home, ".claude", "oat-default"),
        _account(home, ".claude-gmail", "oat-gmail")])
    clock = [1000.0]
    monkeypatch.setattr(quota.time, "monotonic", lambda: clock[0])
    _answers(monkeypatch, {"oat-default": _week(10.0), "oat-gmail": _week(20.0)})
    assert len(quota.readings()) == 2

    _answers(monkeypatch, {"oat-default": _week(30.0)})   # gmail refused from now on
    clock[0] += quota._TTL_SECS
    got = quota.readings()

    assert got[""].week_left == 0.7
    # Kept through its refusal as the single-account probe keeps one, not overwritten
    # by the other account's answer.
    assert got[str(home / ".claude-gmail")].week_left == 0.8
    assert quota.probe_stats() == (4, 3)


def test_week_left_answers_for_the_first_account_listed(home, monkeypatch):
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [
        _account(home, ".claude-gmail", "oat-gmail"),
        _account(home, ".claude", "oat-default")])
    _answers(monkeypatch, {"oat-default": _week(10.0), "oat-gmail": _week(75.0)})

    assert quota.week_left() == 0.25


def test_with_none_configured_the_default_directory_is_the_one_read(home, monkeypatch):
    (home / ".claude" / ".credentials.json").write_text(
        json.dumps({"claudeAiOauth": {"accessToken": "oat-default"}}))
    _answers(monkeypatch, {"oat-default": _week(10.0, RESETS)})

    assert quota.readings() == {"": claudeaccounts.Reading(0.9, RESETS_AT)}
    assert quota.week_left() == 0.9


def test_an_insisting_sample_probes_the_accounts_at_once(home, monkeypatch):
    """The sample insists, and a refused account retries for minutes. Asked one after
    the other, the account behind it would be read only after those retries."""
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [
        _account(home, ".claude", "oat-slow"),
        _account(home, ".claude-gmail", "oat-fast")])
    fast_asked = threading.Event()
    log: list[str] = []

    def fetch(token):
        log.append(token)
        if token == "oat-fast":
            fast_asked.set()
            return _week(50.0)
        return _week(10.0) if log.count("oat-slow") > 1 else None

    monkeypatch.setattr(quota, "_fetch", fetch)
    # Sequential, the slow account's retry waits this out before the fast one is asked.
    monkeypatch.setattr(quota.time, "sleep", lambda _secs: fast_asked.wait(2.0))

    got = quota.readings(insist=True)

    assert len(got) == 2
    assert log.index("oat-fast") < [i for i, t in enumerate(log) if t == "oat-slow"][1], log


def test_signed_in_is_holding_credentials_whether_or_not_they_answer(home, monkeypatch):
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [
        _account(home, ".claude", None),
        _account(home, ".claude-gmail", "oat-expired"),
        _account(home, ".claude-swm", "")])
    (home / ".claude-other").mkdir()
    (home / ".claude-other" / ".credentials.json").write_text("{not json")
    _answers(monkeypatch, {})   # every token refused, as an expired one is

    default, gmail, swm = claudeaccounts.configured()
    other = claudeaccounts.parse([{"dir": str(home / ".claude-other")}])[0]

    assert [quota.signed_in(a) for a in (default, gmail, swm, other)] == [
        False, True, False, False]
    assert quota.reading(gmail) is None


@pytest.mark.parametrize("raw, expected", [
    (RESETS, RESETS_AT),
    ("2026-12-08T07:00:00Z", RESETS_AT),
    ("2026-12-08T07:00:00.5Z", RESETS_AT),
    ("2026-12-08T09:00:00.323287+02:00", RESETS_AT),
    (" 2026-12-08T07:00:00+00:00 ", RESETS_AT),
    ("2026-12-08T07:00:00", None),      # no zone: no instant
    ("2026-13-08T07:00:00Z", None),
    ("not a time", None),
    ("", None),
    (None, None),
    (1797318000, None),
])
def test_the_reset_time_is_read_to_the_second(raw, expected):
    payload = {"seven_day": {"utilization": 1.0, "resets_at": raw}}
    assert quota._resets_at(payload) == expected


def test_a_payload_without_a_reset_time_has_none():
    assert quota._resets_at({"seven_day": {"utilization": 1.0}}) is None
    assert quota._resets_at({"seven_day": None}) is None
    assert quota._resets_at(None) is None


def test_on_macos_another_accounts_keychain_item_is_its_own(home, monkeypatch):
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [_account(home, ".claude-gmail", None)])
    monkeypatch.setattr(quota.sys, "platform", "darwin")
    services: list[str] = []

    def run(argv, **_):
        services.append(argv[argv.index("-s") + 1])

        class Done:
            stdout = json.dumps({"claudeAiOauth": {"accessToken": "oat-gmail"}})
        return Done()

    monkeypatch.setattr(quota.subprocess, "run", run)
    _answers(monkeypatch, {"oat-gmail": _week(10.0)})

    assert quota.week_left() == 0.9
    account = claudeaccounts.configured()[0]
    assert set(services) == {account.keychain_service}
    assert account.keychain_service.startswith("Claude Code-credentials-")

def _http_error(code: int):
    import urllib.error

    return urllib.error.HTTPError(quota._USAGE_URL, code, "no", {}, None)


@pytest.mark.parametrize("failure, expected", [
    (_http_error(401), quota.REFUSED),
    (_http_error(403), quota.REFUSED),
    (_http_error(429), None),
    (_http_error(500), None),
    (_http_error(503), None),
    (TimeoutError("timed out"), None),
    (OSError("network unreachable"), None),
])
def test_a_refusal_that_cannot_clear_is_told_apart(monkeypatch, failure, expected):
    def urlopen(*_a, **_k):
        raise failure

    monkeypatch.setattr(quota.urllib.request, "urlopen", urlopen)
    assert quota._fetch("oat-test") is expected


def test_an_insisting_probe_does_not_wait_out_a_refused_token(home, monkeypatch):
    """An account nobody used lately has an expired token, which only Claude Code
    refreshes, on its next run: asking again for two and a half minutes holds the
    sample for nothing."""
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [_account(home, ".claude", "oat-old")])
    asked: list[str] = []
    slept: list[float] = []
    monkeypatch.setattr(quota, "_fetch", lambda token: asked.append(token) or quota.REFUSED)
    monkeypatch.setattr(quota.time, "sleep", slept.append)

    assert quota.week_left(insist=True) is None
    assert (asked, slept) == (["oat-old"], [])


def test_an_insisting_probe_does_not_wait_out_an_answer_without_the_window(home, monkeypatch):
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [_account(home, ".claude", "oat-x")])
    asked: list[str] = []
    slept: list[float] = []
    monkeypatch.setattr(quota, "_fetch", lambda token: asked.append(token) or {"seven_day": None})
    monkeypatch.setattr(quota.time, "sleep", slept.append)

    assert quota.week_left(insist=True) is None
    assert (asked, slept) == (["oat-x"], [])


def test_one_token_that_may_clear_keeps_the_insisting_probe_trying(home, monkeypatch):
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [_account(home, ".claude", "oat-file")])
    monkeypatch.setattr(quota, "_account_tokens", lambda _a: ["oat-stale", "oat-live"])
    asked: list[str] = []
    monkeypatch.setattr(quota, "_fetch", lambda token: asked.append(token) or (
        quota.REFUSED if token == "oat-stale" else None))

    assert quota.week_left(insist=True) is None
    assert len(asked) == 2 * (quota._INSIST_ATTEMPTS + 1)


def test_an_insisting_probe_blocks_for_the_waits_and_the_request_timeouts_it_documents(
        home, monkeypatch):
    """An endpoint that never answers costs every request its timeout, on top of the
    waits between attempts."""
    assert ":data:`_TIMEOUT_SECS`" in quota.reading.__doc__
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [_account(home, ".claude", "oat-a")])
    monkeypatch.setattr(quota, "_account_tokens", lambda _a: ["oat-a", "oat-b"])
    monkeypatch.setattr(quota, "_TIMEOUT_SECS", 0.1)
    monkeypatch.setattr(quota, "_INSIST_WAIT_SECS", 0.1)
    monkeypatch.setattr(quota.time, "sleep", _SLEEP)
    monkeypatch.setenv("no_proxy", "*")
    with socket.create_server(("127.0.0.1", 0)) as silent:
        monkeypatch.setattr(quota, "_USAGE_URL", f"http://127.0.0.1:{silent.getsockname()[1]}/")
        started = time.monotonic()
        assert quota.week_left(insist=True) is None
        elapsed = time.monotonic() - started
    bound = (quota._INSIST_ATTEMPTS * quota._INSIST_WAIT_SECS
             + (quota._INSIST_ATTEMPTS + 1) * 2 * quota._TIMEOUT_SECS)
    assert bound <= elapsed < bound + 0.5


@pytest.mark.parametrize("code, expected", [(400, quota.REFUSED), (404, quota.REFUSED),
                                            (499, quota.REFUSED), (302, None)])
def test_only_a_4xx_other_than_429_is_refused(monkeypatch, code, expected):
    def urlopen(*_a, **_k):
        raise _http_error(code)

    monkeypatch.setattr(quota.urllib.request, "urlopen", urlopen)
    assert quota._fetch("oat-test") is expected


def test_a_garbled_body_may_clear(monkeypatch):
    class Body:
        def __enter__(self):
            return self

        def __exit__(self, *_):
            return False

        def read(self):
            return b"<html>gateway</html>"

    monkeypatch.setattr(quota.urllib.request, "urlopen", lambda *_a, **_k: Body())
    assert quota._fetch("oat-test") is None