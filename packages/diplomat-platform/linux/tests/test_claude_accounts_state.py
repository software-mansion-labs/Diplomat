"""Claude Code's own state for each account: ``claudeaccounts.state_file``,
``is_set_up`` and ``trusts``.

Twin of the "claude accounts: state" checks in the core smoke binary
(``DiplomatCoreSmoke/ClaudeAccountsSmoke.swift``), which hold ``ClaudeAccounts.swift``
to the same cases.
"""

from __future__ import annotations

import json
import os

import pytest

from diplomat_runtime import claudeaccounts as ca


@pytest.fixture
def home(tmp_path, monkeypatch):
    h = tmp_path / "home"
    h.mkdir()
    monkeypatch.setenv("HOME", str(h))
    monkeypatch.delenv("DIPLOMAT_CLAUDE_DIR", raising=False)
    return h


def _account(path) -> ca.Account:
    return ca.Account(id=str(path), name="other", dir=str(path))


def _state(account: ca.Account, value) -> None:
    account.state_file.parent.mkdir(parents=True, exist_ok=True)
    account.state_file.write_text(value if isinstance(value, str) else json.dumps(value))


def test_each_account_keeps_its_state_beside_its_home(home, monkeypatch):
    default = ca.Account(id="", name="Me", dir=str(home / ".claude"))
    assert default.state_file == home / ".claude.json"
    assert _account(home / ".claude-gmail").state_file == home / ".claude-gmail/.claude.json"
    monkeypatch.setenv("DIPLOMAT_CLAUDE_DIR", str(home / "fence/claude"))
    assert default.state_file == home / "fence/.claude.json"


@pytest.mark.parametrize("value,set_up", [
    ({"hasCompletedOnboarding": True}, True),
    ({"hasCompletedOnboarding": False}, False),
    ({"hasCompletedOnboarding": 1}, False),
    ({"hasCompletedOnboarding": "true"}, False),
    ({"theme": "dark"}, False),
    ([{"hasCompletedOnboarding": True}], False),
    ("{not json", False),
])
def test_an_account_is_set_up_only_on_a_true_onboarding_flag(home, value, set_up):
    account = _account(home / ".claude-gmail")
    _state(account, value)
    assert ca.is_set_up(account) is set_up


def test_an_account_with_no_state_file_is_not_set_up_and_trusts_nothing(home):
    account = _account(home / ".claude-gmail")
    assert ca.is_set_up(account) is False
    assert ca.trusts(account, "/") is False


def test_trust_covers_a_folder_and_everything_under_it(home):
    account = _account(home / ".claude-gmail")
    _state(account, {"projects": {
        "/w/repo": {"hasTrustDialogAccepted": True},
        "/w/no": {"hasTrustDialogAccepted": False},
        "/w/number": {"hasTrustDialogAccepted": 1},
        "/w/slash/": {"hasTrustDialogAccepted": True},
        "/w/dots/./x/..": {"hasTrustDialogAccepted": True},
        "/w/other": {"allowedTools": []},
        "/w/junk": "yes",
    }})
    trusted = ["/w/repo", "/w/repo/", "/w/repo/sub/deeper", "/w/slash/x", "/w/dots/y",
               "/w/x/../repo/a"]
    untrusted = ["/w", "/", "/w/repository", "/w/no", "/w/no/sub", "/w/number",
                 "/w/other", "/w/junk", "/w/repo/../no"]
    assert [d for d in trusted if not ca.trusts(account, d)] == []
    assert [d for d in untrusted if ca.trusts(account, d)] == []


def test_trust_is_read_through_the_folders_symlinks(home):
    """Claude Code keys a folder by its physical path."""
    real = home / "real/repo"
    real.mkdir(parents=True)
    link = home / "link"
    link.symlink_to(home / "real")
    account = _account(home / ".claude-gmail")
    _state(account, {"projects": {os.path.realpath(real): {"hasTrustDialogAccepted": True}}})
    assert ca.trusts(account, str(link / "repo")) is True
    assert ca.trusts(account, str(link)) is False


def test_the_default_accounts_trust_is_read_from_its_own_state_file(home, monkeypatch):
    monkeypatch.setenv("DIPLOMAT_CLAUDE_DIR", str(home / "fence/claude"))
    default = ca.Account(id="", name="Me", dir=str(home / ".claude"))
    (home / "fence").mkdir()
    (home / "fence/.claude.json").write_text(json.dumps({
        "hasCompletedOnboarding": True, "projects": {"/w": {"hasTrustDialogAccepted": True}}}))
    assert ca.is_set_up(default) and ca.trusts(default, "/w/repo")