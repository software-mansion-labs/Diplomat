"""A Claude Code spawn signs in as the account picked for it: its directory set right
before the agent inside the shell that runs it, the run's record of it, the ledger's
``started`` line, and the feed. With no accounts configured nothing of it moves."""

from __future__ import annotations

import json
import os
import shlex
import shutil
import subprocess
from pathlib import Path

import pytest

from diplomat_runtime import (activity, agentregistry, appconfig, autobudget, autofix,
                              claudeaccounts, review, telemetry)
from test_autofix import _fixture_root, store  # noqa: F401 - the shared Store fixture

UNSET = "unset DIPLOMAT_SLACK_TOKEN DIPLOMAT_LINEAR_TOKEN; "
AGENT = 'claude "$(cat /tmp/p.txt)"'


@pytest.fixture
def home(tmp_path, monkeypatch) -> Path:
    home = tmp_path / "home"
    (home / ".claude").mkdir(parents=True)
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("DIPLOMAT_CLAUDE_DIR", str(home / ".claude"))
    autobudget._reset_cache()
    return home


def _configure(home: Path, *names: str) -> list[claudeaccounts.Account]:
    appconfig.set_list(claudeaccounts.ACCOUNTS_KEY, [
        {"name": n, "dir": str(home / (".claude" if n == "default" else f".claude-{n}"))}
        for n in names])
    return claudeaccounts.configured()


def _inner(cmd: str) -> str:
    """The inner shell's ``-c`` string, unquoted as the outer shell unquotes it."""
    words = shlex.split(cmd.split("2>/dev/null; ", 1)[1])
    return words[words.index("-c") + 1].rstrip(";")


# MARK: - The command


def test_the_accounts_directory_is_set_right_before_the_agent(home):
    work = _configure(home, "default", "work")[1]
    cmd = review.shell_command("/tmp/p.txt", "/tmp/d", "/tmp/pid", account=work)
    assert _inner(cmd) == (f"printf %s $$ > /tmp/pid; {UNSET}"
                           f"export CLAUDE_CONFIG_DIR='{work.dir}'; {AGENT}")


def test_the_default_account_unsets_whatever_the_rc_exported(home):
    default = _configure(home, "default", "work")[0]
    cmd = review.shell_command("/tmp/p.txt", "/tmp/d", "/tmp/pid", account=default)
    assert _inner(cmd).endswith(f"{UNSET}unset CLAUDE_CONFIG_DIR; {AGENT}")


def test_without_an_inner_shell_it_still_leads_the_agent(home, monkeypatch):
    monkeypatch.setattr(review, "repo_path", lambda: "/repo")
    work = _configure(home, "work")[0]
    assert review.shell_command("/tmp/p.txt", done_path="/tmp/d", account=work) == (
        f"cd /repo 2>/dev/null; {UNSET}export CLAUDE_CONFIG_DIR='{work.dir}'; "
        f"{AGENT}; {{ printf %s $? > /tmp/d; }} 2>/dev/null || :; exec \"$SHELL\" -i")


def test_no_account_is_the_command_as_it_always_was(home):
    cmd = review.shell_command("/tmp/p.txt", "/tmp/d", "/tmp/pid", account=None)
    assert cmd == review.shell_command("/tmp/p.txt", "/tmp/d", "/tmp/pid")
    assert _inner(cmd) == f"printf %s $$ > /tmp/pid; {UNSET}{AGENT}"
    assert "CLAUDE_CONFIG_DIR" not in cmd


def _shells() -> list[str]:
    """Shells that exec a ``-c`` string's last command over themselves."""
    out = []
    for sh in ("zsh", "bash"):
        path = shutil.which(sh)
        if not path:
            continue
        major = subprocess.run([path, "-c", "echo ${BASH_VERSINFO[0]:-5}"],
                               capture_output=True, text=True).stdout.strip()
        if major.isdigit() and int(major) >= 5:
            out.append(path)
    return out


@pytest.mark.parametrize("shell", _shells())
@pytest.mark.parametrize("which", ["default", "work", None])
def test_the_agent_signs_in_as_its_account_whatever_the_rc_says(home, tmp_path, shell,
                                                                which, monkeypatch):
    """Run for real: the rc exports another directory, the agent still gets its
    account's, and the pid the run records is still the agent's own. With no account
    (none configured) the rc's stands, which is also what shows the rc ran."""
    accounts = {a.name: a for a in _configure(home, "default", "work")}
    rc = 'export CLAUDE_CONFIG_DIR=/from/the/rc\n'
    (home / ".zshrc").write_text(rc)
    (home / ".bashrc").write_text(rc)
    bindir, run = tmp_path / "bin", tmp_path / "run"
    bindir.mkdir()
    run.mkdir()
    seen = run / "seen"
    (bindir / "claude").write_text(
        f'#!/bin/sh\nprintf "%s %s" "$$" "${{CLAUDE_CONFIG_DIR-unset}}" > {seen}\n')
    (bindir / "claude").chmod(0o755)
    (run / "prompt").write_text("do the thing")
    monkeypatch.setenv("DIPLOMAT_SHELL", shell)
    cmd = review.shell_command(str(run / "prompt"), str(run / "done"), str(run / "pid"),
                               account=accounts.get(which))
    env = {**os.environ, "PATH": f"{bindir}:{os.environ['PATH']}", "SHELL": shell,
           "ZDOTDIR": str(home)}

    subprocess.run([shell, "-i", "-c", cmd], env=env, stdin=subprocess.DEVNULL,
                   capture_output=True, timeout=60, check=False)

    pid, where = seen.read_text().split(" ", 1)
    assert where == {"default": "unset", "work": accounts["work"].dir,
                     None: "/from/the/rc"}[which]
    assert (run / "pid").read_text() == pid, "the agent is no longer the exec'd command"
    assert (run / "done").read_text() == "0"


# MARK: - The store


def _job(number=9):
    return autofix.AgentJob(kind="review", audit_action="review", label=f"Review · #{number}",
                            prompt="PROMPT", pr_url=f"https://github.com/o/r/pull/{number}",
                            pr_number=number, counter="review_requests",
                            ledger_key=f"review:o/r#{number}@sha")


def _recorder(monkeypatch) -> list[dict]:
    calls: list[dict] = []
    monkeypatch.setattr("diplomat_runtime.quota.signed_in", lambda _account: True)

    def spawn(prompt, preferred, **kw):
        calls.append(kw)
        return kw.get("prompt_file") or "/tmp/prompt.txt"

    monkeypatch.setattr(review, "spawn", spawn)
    monkeypatch.setattr("diplomat_app.bans.read", lambda: [])
    return calls


def _started() -> list[dict]:
    lines = telemetry.ledger_path().read_text(encoding="utf-8").splitlines()
    return [e for e in map(json.loads, lines) if e.get("ev") == "started"]


def test_an_auto_spawn_records_and_announces_its_account(store, home, monkeypatch):
    _, b = _configure(home, "a", "b")
    appconfig.set_value(claudeaccounts.STRATEGY_KEY, claudeaccounts.ORDERED)
    monkeypatch.setattr("diplomat_runtime.quota.reading", lambda account, **_: (
        claudeaccounts.Reading(0.0 if account.id != b.id else 0.5, None)))
    calls = _recorder(monkeypatch)

    assert store.dispatch_agent(_job(), autofix.SOURCE_AUTO) == "spawned"

    assert [c["account"] for c in calls] == [b]
    (record,) = agentregistry.load()
    assert agentregistry.run_account(record.run_id) == b.id
    assert [(e["key"], e["account"]) for e in _started()] == [("review:o/r#9@sha", b.id)]
    line = [e for e in activity.read() if e.action == "review"][0]
    assert line.detail.endswith("Review · #9 · account b")


def test_with_no_accounts_configured_a_spawn_is_untouched(store, home, monkeypatch):
    calls = _recorder(monkeypatch)

    assert store.dispatch_agent(_job(), autofix.SOURCE_AUTO) == "spawned"

    assert "account" not in calls[0]
    (record,) = agentregistry.load()
    assert agentregistry.run_account(record.run_id) is None
    assert [sorted(e) for e in _started()] == [["at", "attempt", "ev", "key"]]
    assert [e.detail for e in activity.read() if e.action == "review"] == ["Review · #9"]
    assert not claudeaccounts.current_path().exists()


def test_another_runners_spawn_signs_in_as_no_account(store, home, monkeypatch):
    _configure(home, "a", "b")
    appconfig.set_value(appconfig.AGENT_RUNNER, "hermes")
    calls = _recorder(monkeypatch)

    assert store.dispatch_agent(_job(), autofix.SOURCE_PANEL) == "spawned"

    assert "account" not in calls[0]
    (record,) = agentregistry.load()
    assert agentregistry.run_account(record.run_id) is None

def test_a_spawn_from_the_ui_asks_the_network_nothing(store, home, monkeypatch):
    """A panel click or a wizard spawns on the UI thread, where a probe would freeze the
    window for as long as the endpoint takes. The spawn takes what the probe already
    holds; the gate, in the poll, still asks."""
    from diplomat_runtime import quota

    a, b = _configure(home, "a", "b")
    appconfig.set_value(claudeaccounts.STRATEGY_KEY, claudeaccounts.ORDERED)
    monkeypatch.setenv("DIPLOMAT_QUOTA_PROBE", "1")
    monkeypatch.setattr(quota, "_account_tokens", lambda account: [f"oat-{account.name}"])
    monkeypatch.setattr(quota, "_fetch", lambda token: {"seven_day": {"utilization": 100}})
    assert quota.reading(a).week_left == 0.0   # the poll read a; b was never asked
    fetched: list[str] = []
    monkeypatch.setattr(quota, "_fetch", lambda token: fetched.append(token))
    calls = _recorder(monkeypatch)

    assert store.dispatch_agent(_job(), autofix.SOURCE_PANEL) == "spawned"

    assert fetched == []
    assert [c["account"].id for c in calls] == [b.id], "a's cached 0% was not used"

    autobudget.decide(claude=True)
    assert fetched == ["oat-b"], "the gate stopped probing"