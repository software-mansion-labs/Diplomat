"""The quota probe with several Claude Code accounts: each read with its own
credentials and cached on its own, the window's reset time parsed off the endpoint's
answer, and the single-valued callers still answering for the first account."""

from __future__ import annotations

import json
import os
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
CORE_BIN = os.environ.get("DIPLOMAT_CORE_BIN")
needs_core = pytest.mark.skipif(not CORE_BIN, reason="DIPLOMAT_CORE_BIN not set")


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


def _account(home: Path, name: str, token: str | None,
             expires_at: float | None = None) -> dict:
    d = home / name
    d.mkdir(exist_ok=True)
    if token is not None:
        oauth: dict = {"accessToken": token}
        if expires_at is not None:
            oauth["expiresAt"] = int(expires_at * 1000)
        (d / ".credentials.json").write_text(json.dumps({"claudeAiOauth": oauth}))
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
    monkeypatch.setattr(quota.time, "time", lambda: clock[0])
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


# An account no agent ran on for hours: its token is past the expiry Claude Code wrote on
# it, and only Claude Code renews it.


@pytest.fixture
def refreshes(home, monkeypatch):
    """What the core ran ``claude`` with, one ``<args> <CLAUDE_CONFIG_DIR>`` a call. The
    stub stands in for ``claude mcp list`` renewing the account's login: ``oat-renewed``,
    good for 8 h."""
    log = home / "claude.log"
    stub = home / "claude-stub"
    stub.write_text(
        "#!/bin/sh\n"
        f"echo \"$* ${{CLAUDE_CONFIG_DIR-unset}}\" >> '{log}'\n"
        "printf '{\"claudeAiOauth\": {\"accessToken\": \"oat-renewed\", \"expiresAt\": %s000}}'"
        " \"$(($(date +%s) + 28800))\" > \"${CLAUDE_CONFIG_DIR:-/nowhere}/.credentials.json\"\n")
    stub.chmod(0o755)
    monkeypatch.setenv("DIPLOMAT_CLAUDE", str(stub))
    return lambda: log.read_text().splitlines() if log.exists() else []


def test_a_login_past_its_expiry_is_expired_and_one_with_none_written_is_not(home):
    now = time.time()
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [
        _account(home, ".claude-idle", "oat-expired", now - 60),
        _account(home, ".claude-live", "oat-live", now + 3600),
        _account(home, ".claude-work", "oat-work"),
        _account(home, ".claude-out", None)])

    assert [quota.login_expired(a) for a in claudeaccounts.configured()] == [
        True, False, False, False]


@pytest.mark.parametrize("keychain_expires, expired", [(3600, False), (-60, True)])
def test_on_macos_a_login_is_expired_only_once_the_keychains_credential_is_too(
        home, monkeypatch, keychain_expires, expired):
    now = time.time()
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [
        _account(home, ".claude-gmail", "oat-file", now - 60)])
    monkeypatch.setattr(quota.sys, "platform", "darwin")

    class Done:
        stdout = json.dumps({"claudeAiOauth": {
            "accessToken": "oat-keychain", "expiresAt": int((now + keychain_expires) * 1000)}})

    monkeypatch.setattr(quota.subprocess, "run", lambda *_a, **_k: Done())

    assert quota.login_expired(claudeaccounts.configured()[0]) is expired


@needs_core
def test_a_reading_that_does_not_insist_has_no_login_refreshed(home, refreshes, monkeypatch):
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [
        _account(home, ".claude-idle", "oat-expired", time.time() - 60)])
    _answers(monkeypatch, {"oat-expired": quota.REFUSED})
    idle = claudeaccounts.configured()[0]
    assert quota.login_expired(idle)

    assert quota.reading(idle) is None
    assert refreshes() == []


@needs_core
def test_the_insisting_sample_has_claude_code_refresh_an_expired_login_as_that_account(
        home, refreshes, monkeypatch):
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [
        _account(home, ".claude", "oat-default"),
        _account(home, ".claude-idle", "oat-expired", time.time() - 60)])
    asked = _answers(monkeypatch, {"oat-expired": quota.REFUSED, "oat-renewed": _week(20.0)})
    idle = claudeaccounts.configured()[1]

    assert quota.reading(idle, insist=True) == claudeaccounts.Reading(0.8, None)
    assert refreshes() == [f"mcp list {idle.dir}"]
    assert asked == ["oat-renewed"], "read with the renewed token"


@needs_core
def test_a_login_that_is_not_expired_is_not_refreshed(home, refreshes, monkeypatch):
    now = time.time()
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [
        _account(home, ".claude", "oat-default"),
        _account(home, ".claude-live", "oat-live", now + 3600),
        _account(home, ".claude-idle", "oat-expired", now - 60)])
    _answers(monkeypatch, {"oat-default": _week(10.0), "oat-live": _week(30.0),
                           "oat-expired": quota.REFUSED, "oat-renewed": _week(20.0)})

    assert len(quota.readings(insist=True)) == 3
    assert refreshes() == [f"mcp list {home / '.claude-idle'}"]


@needs_core
def test_an_expired_login_is_refreshed_at_most_once_an_hour(home, refreshes, monkeypatch):
    real = time.time
    offset = [0.0]
    monkeypatch.setattr(quota.time, "time", lambda: real() + offset[0])
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [
        _account(home, ".claude-idle", "oat-expired", real() - 60)])
    _answers(monkeypatch, {"oat-expired": quota.REFUSED, "oat-renewed": _week(20.0)})
    idle = claudeaccounts.configured()[0]
    assert quota.reading(idle, insist=True) is not None

    _account(home, ".claude-idle", "oat-expired", real() - 60)
    offset[0] = quota._TTL_SECS
    assert quota.reading(idle, insist=True) is None
    assert len(refreshes()) == 1

    offset[0] = quota._LOGIN_REFRESH_SECS
    assert quota.reading(idle, insist=True) is not None
    assert len(refreshes()) == 2
