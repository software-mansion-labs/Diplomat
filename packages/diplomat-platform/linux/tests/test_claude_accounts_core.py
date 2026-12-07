"""The configured Claude Code accounts: ``diplomat_runtime.claudeaccounts``.

Twin of the "claude accounts" section of the core smoke binary
(``DiplomatCoreSmoke/ClaudeAccountsSmoke.swift``), which pins the same cases on
``ClaudeAccounts.swift``.
"""

from __future__ import annotations

import json
import os
import subprocess

import pytest

from diplomat_runtime import activity, appconfig, claudeaccounts as ca


@pytest.fixture
def home(tmp_path, monkeypatch):
    h = tmp_path / "home"
    h.mkdir()
    monkeypatch.setenv("HOME", str(h))
    return str(h)


def _configure(value: dict) -> None:
    appconfig.path().write_text(json.dumps(value))


def test_parse_cleans_each_directory_and_drops_repeats(home):
    parsed = ca.parse([
        {"name": "Personal", "dir": "~/.claude/"},
        {"name": "  ", "dir": " ~/.claude-gmail\n"},
        {"name": "Again", "dir": f"{home}/.claude-gmail"},
        {"name": "Work", "dir": "~/x/../.claude-swm"},
        {"name": "no dir"},
        {"name": "blank", "dir": "  "},
        {"name": "number", "dir": 5},
        "junk",
    ])
    assert [a.id for a in parsed] == ["", f"{home}/.claude-gmail", f"{home}/.claude-swm"]
    assert [a.name for a in parsed] == ["Personal", ".claude-gmail", "Work"], (
        "a blank name is the directory's own"
    )
    assert [a.dir for a in parsed] == [f"{home}/.claude", f"{home}/.claude-gmail",
                                      f"{home}/.claude-swm"]
    assert ca.parse({"dir": "/x"}) == [] and ca.parse(None) == []
    assert ca.parse([{"dir": "/"}])[0].name == "/"


def test_with_nothing_configured_the_default_directory_is_the_one_account(home):
    assert ca.configured() == []
    assert ca.all_accounts() == [ca.Account(id="", name="Claude Code",
                                            dir=f"{home}/.claude")]
    assert ca.strategy() == ca.RESET
    assert ca.current() is None


def test_the_configured_accounts_and_strategy_are_read_from_config(home):
    _configure({"claudeAccounts": [{"name": "Gmail", "dir": "~/.claude-gmail"},
                                   {"name": "Me", "dir": "~/.claude"}],
                "claudeAccountStrategy": " ordered\n"})
    gmail = ca.Account(id=f"{home}/.claude-gmail", name="Gmail", dir=f"{home}/.claude-gmail")
    me = ca.Account(id="", name="Me", dir=f"{home}/.claude")
    assert ca.configured() == ca.all_accounts() == [gmail, me]
    assert ca.strategy() == ca.ORDERED
    _configure({"claudeAccountStrategy": "random"})
    assert ca.strategy() == ca.RESET


def test_publish_and_current_round_trip(home):
    _configure({"claudeAccounts": [{"name": "Gmail", "dir": "~/.claude-gmail"},
                                   {"name": "Me", "dir": "~/.claude"}]})
    gmail, me = ca.configured()
    # Beside the activity feed, which the suite redirects away from the real home.
    assert ca.current_path() == activity._dir() / "claude-account.json"
    assert ca.current() == gmail, "nothing published: the first configured"
    ca.publish(me)
    assert ca.current() == me, 'the default account\'s "" id is a published id'
    ca.publish(gmail)
    assert ca.current() == gmail
    os.utime(ca.current_path(), (1_000_000, 1_000_000))
    ca.publish(gmail)
    assert ca.current_path().stat().st_mtime == 1_000_000, (
        "publishing the account already published rewrote the file"
    )
    ca.publish(me)
    assert ca.current_path().stat().st_mtime != 1_000_000
    ca.current_path().write_text('{"id": "/gone"}')
    assert ca.current() == gmail, "an account no longer configured: the first"


def _acct(acc_id: str) -> ca.Account:
    return ca.Account(id=acc_id, name=acc_id, dir=acc_id or "/d")


def test_order_by_reset_and_by_list():
    a, b, c, d, e = (_acct(i) for i in ("", "/b", "/c", "/d", "/e"))
    readings = {"": ca.Reading(.5, 300.0), "/b": ca.Reading(.9, 100.0),
                "/c": ca.Reading(.1, None), "/e": ca.Reading(.2, 100.0)}
    assert [x.id for x in ca.order([a, b, c, d, e], readings, ca.RESET)] == [
        "/b", "/e", "", "/c", "/d"], (
        "soonest reset first, ties in list order, no reset time after, unread last"
    )
    assert [x.id for x in ca.order([d, b, a, c], {"": readings[""]}, ca.RESET)] == [
        "", "/d", "/b", "/c"], "the unread keep their list order"
    assert ca.order([a, b, c, d, e], readings, ca.ORDERED) == [a, b, c, d, e]


def _shell(prefix: str) -> str:
    return subprocess.run(["/bin/sh", "-c", prefix + 'printf %s "${CLAUDE_CONFIG_DIR-unset}"'],
                          env={"CLAUDE_CONFIG_DIR": "/before", "PATH": "/usr/bin:/bin"},
                          capture_output=True, text=True, check=True).stdout


def test_the_spawn_prefix_signs_the_agent_in_as_the_account(home):
    quoted = ca.Account(id="/it's here", name="q", dir="/it's here")
    gmail = ca.Account(id=f"{home}/.claude-gmail", name="g", dir=f"{home}/.claude-gmail")
    assert ca.shell_prefix(None) == ""
    assert ca.shell_prefix(_acct("")) == "unset CLAUDE_CONFIG_DIR; "
    assert ca.shell_prefix(gmail) == f"export CLAUDE_CONFIG_DIR='{home}/.claude-gmail'; "
    assert _shell(ca.shell_prefix(quoted)) == "/it's here"
    assert _shell(ca.shell_prefix(_acct(""))) == "unset"
    assert _shell(ca.shell_prefix(None)) == "/before"


def test_apply_sets_the_childs_config_dir():
    env = {"CLAUDE_CONFIG_DIR": "/before", "PATH": "/bin"}
    quoted = ca.Account(id="/it's here", name="q", dir="/it's here")
    assert ca.apply(None, env) == env
    assert ca.apply(_acct(""), env) == {"PATH": "/bin"}
    assert ca.apply(quoted, env) == {"CLAUDE_CONFIG_DIR": "/it's here", "PATH": "/bin"}
    assert env == {"CLAUDE_CONFIG_DIR": "/before", "PATH": "/bin"}, "the caller's env moved"


def test_where_claude_code_keeps_each_accounts_sign_in():
    assert _acct("").keychain_service == "Claude Code-credentials"
    assert ca.Account(id="x", name="", dir="/Users/latekvo/.claude-gmail").keychain_service \
        == "Claude Code-credentials-d14b0c46"
    assert ca.Account(id="x", name="", dir="/Users/latekvo/.claude-swm").keychain_service \
        == "Claude Code-credentials-0f0bcc9e"
    assert str(_acct("").home) == os.environ["DIPLOMAT_CLAUDE_DIR"]
    assert str(_acct("/x/y").home) == "/x/y"