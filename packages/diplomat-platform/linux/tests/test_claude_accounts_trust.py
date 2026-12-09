"""A Claude Code spawn first trusts its folder in the account it signs in as, so the
agent stops at neither the trust prompt nor the theme picker. Twin of the trust half of
``DiplomatCoreSmoke/ClaudeAccountsSmoke.swift``."""

from __future__ import annotations

import json
import os
import stat
from pathlib import Path

import pytest

from diplomat_runtime import appconfig, claudeaccounts, completion, review, runner

_real_spawn = review.spawn


@pytest.fixture
def work(tmp_path) -> claudeaccounts.Account:
    d = tmp_path / ".claude-work"
    d.mkdir()
    return claudeaccounts.Account(id=str(d), name="work", dir=str(d))


@pytest.fixture
def repo(tmp_path) -> Path:
    r = tmp_path / "repo"
    r.mkdir()
    return r


def _state(account: claudeaccounts.Account, body: dict) -> Path:
    account.state_file.write_text(json.dumps(body))
    os.chmod(account.state_file, 0o600)
    return account.state_file


def test_the_folder_is_trusted_and_setup_done_and_the_rest_kept(work, repo):
    path = _state(work, {"oauthAccount": {"emailAddress": "a@b"}, "n": 1,
                         "projects": {"/elsewhere": {"allowedTools": ["x"]}}})

    claudeaccounts.trust(str(repo), work)

    state = json.loads(path.read_text())
    assert state["projects"][os.path.realpath(repo)] == {"hasTrustDialogAccepted": True}
    assert state["hasCompletedOnboarding"] is True
    assert state["projects"]["/elsewhere"] == {"allowedTools": ["x"]}
    assert state["oauthAccount"] == {"emailAddress": "a@b"} and state["n"] == 1
    assert stat.S_IMODE(path.stat().st_mode) == 0o600
    assert sorted(p.name for p in path.parent.iterdir()) == [".claude.json"], "no tmp left"


def test_a_folder_claude_code_was_refused_in_keeps_its_other_fields(work, repo):
    key = os.path.realpath(repo)
    path = _state(work, {"hasCompletedOnboarding": True, "projects": {
        key: {"hasTrustDialogAccepted": False, "allowedTools": ["Bash"]}}})

    claudeaccounts.trust(str(repo), work)

    assert json.loads(path.read_text())["projects"][key] == {
        "hasTrustDialogAccepted": True, "allowedTools": ["Bash"]}


def test_the_default_account_is_the_file_beside_its_home(repo):
    path = Path(os.environ["DIPLOMAT_CLAUDE_DIR"]).parent / ".claude.json"
    path.write_text("{}")

    claudeaccounts.trust(str(repo), None)

    state = json.loads(path.read_text())
    assert state["projects"][os.path.realpath(repo)]["hasTrustDialogAccepted"] is True


@pytest.mark.parametrize("body", [None, "not json", "[1, 2]"])
def test_no_usable_state_file_is_left_alone(work, repo, body):
    if body is not None:
        work.state_file.write_text(body)

    claudeaccounts.trust(str(repo), work)

    if body is None:
        assert not work.state_file.exists(), "a state file was made for no sign-in"
    else:
        assert work.state_file.read_text() == body


def test_a_folder_already_trusted_is_not_rewritten(work, repo):
    path = _state(work, {"hasCompletedOnboarding": True, "projects": {
        os.path.realpath(repo): {"hasTrustDialogAccepted": True}}})
    os.utime(path, (1_000_000, 1_000_000))
    before = path.stat()

    claudeaccounts.trust(str(repo), work)

    after = path.stat()
    assert (after.st_ino, after.st_mtime) == (before.st_ino, before.st_mtime)


def test_setup_not_done_is_written_even_where_the_folder_is_trusted(work, repo):
    path = _state(work, {"projects": {os.path.realpath(repo): {"hasTrustDialogAccepted": True}}})

    claudeaccounts.trust(str(repo), work)

    assert json.loads(path.read_text())["hasCompletedOnboarding"] is True


def test_symlinks_are_read_through(work, repo, tmp_path):
    target = tmp_path / "dotfiles" / "claude.json"
    target.parent.mkdir()
    target.write_text("{}")
    work.state_file.symlink_to(target)
    link = tmp_path / "link-to-repo"
    link.symlink_to(repo)

    claudeaccounts.trust(str(link), work)

    assert work.state_file.is_symlink(), "the operator's symlinked state file was replaced"
    assert list(json.loads(target.read_text())["projects"]) == [os.path.realpath(repo)], \
        "Claude Code keys a folder by its physical path"


# MARK: - The spawn


@pytest.fixture
def spawning(monkeypatch, tmp_path, repo):
    """``review.spawn`` with the launcher recording instead of starting anything."""
    monkeypatch.setattr(review, "write_prompt", lambda prompt: str(tmp_path / "p.txt"))
    monkeypatch.setattr(review, "repo_path", lambda: str(repo))
    launched = []
    monkeypatch.setattr(review, "popen_detached", lambda argv, **kw: launched.append(argv))
    return launched


def test_a_claude_code_spawn_trusts_its_folder_in_its_account(spawning, work, repo):
    path = _state(work, {})

    _real_spawn("prompt", review.default_terminal(), account=work)

    assert spawning, "nothing was launched"
    assert json.loads(path.read_text())["projects"] == {
        os.path.realpath(repo): {"hasTrustDialogAccepted": True}}


def test_a_spawn_in_another_checkout_trusts_that_one(spawning, work, tmp_path):
    other = tmp_path / "other"
    other.mkdir()
    path = _state(work, {})

    _real_spawn("prompt", review.default_terminal(), checkout=str(other), account=work)

    assert list(json.loads(path.read_text())["projects"]) == [os.path.realpath(other)]


def test_another_runners_spawn_touches_no_claude_code_state(spawning, work):
    appconfig.set_value(appconfig.AGENT_RUNNER, runner.HERMES)
    path = _state(work, {})

    _real_spawn("prompt", review.default_terminal(), account=work)

    assert spawning and json.loads(path.read_text()) == {}


def test_the_run_settings_skip_the_bypass_permissions_warning():
    assert completion.hook_settings("/a")["skipDangerousModePermissionPrompt"] is True