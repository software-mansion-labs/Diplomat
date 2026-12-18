"""A leading ``~`` in a Diplomat path override is ``$HOME``'s: where the built
``diplomat-core`` reads the same override, the two read and write the same files."""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from diplomat_runtime import (  # noqa: E402
    agentregistry, comms, core, hermesstore, pipeline, promptcore, spend, usagescan)

CORE_BIN = os.environ.get("DIPLOMAT_CORE_BIN")

pytestmark = pytest.mark.skipif(
    not CORE_BIN,
    reason="DIPLOMAT_CORE_BIN not set (build it with "
           "packages/diplomat-platform/linux/install/build-core.sh)")

MESSAGE = {
    "id": "C1:1508284197.000015", "channelID": "C1", "channelName": "general", "isDM": False,
    "userID": "UALICE", "userName": "alice", "teamID": "TOURS", "text": "ping",
    "ts": "1508284197.000015", "permalink": "https://ours.slack.com/archives/C1/p1",
    "reasons": ["mention"],
}


@pytest.fixture
def home(tmp_path, monkeypatch) -> Path:
    """``$HOME``, with the working directory elsewhere: a literal ``~`` lands there."""
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    (tmp_path / "cwd").mkdir()
    monkeypatch.chdir(tmp_path / "cwd")
    return tmp_path / "home"


def test_the_comms_log(home, monkeypatch):
    monkeypatch.setenv("DIPLOMAT_COMMS_DIR", "~/c")
    assert comms.comms_dir() == home / "c"
    comms.comms_dir().mkdir(parents=True)
    comms.events_path().write_text(json.dumps(
        {"at": "2026-10-27T10:00:00Z", "kind": "ping", "id": MESSAGE["id"], "message": MESSAGE}) + "\n")
    assert comms.append_event("started", MESSAGE["id"], label="L",
                              when=comms.parse_iso("2026-10-27T10:02:00Z"))
    items = comms.feed()
    assert [(i["message"]["id"], i["startedAt"]) for i in items] == [
        (MESSAGE["id"], "2026-10-27T10:02:00Z")]


def test_the_run_book(home, monkeypatch):
    monkeypatch.setenv("DIPLOMAT_AGENTS_DIR", "~/a")
    agentregistry.add(agentregistry.RunRecord(run_id="r57", dispatched_at=0.0, label="probe"))
    assert agentregistry.runs_path() == home / "a" / "runs.json"
    out = subprocess.run([CORE_BIN, "agent-registry"], input='{"mode": "read"}',
                         capture_output=True, text=True, timeout=60)
    assert [r["runId"] for r in json.loads(out.stdout)["runs"]] == ["r57"]


def test_the_pipeline_dir(home, monkeypatch):
    monkeypatch.setenv("DIPLOMAT_PIPELINE_DIR", "~/p")
    assert pipeline.pipeline_dir() == home / "p"
    before = json.loads(promptcore.cli(["pipeline-last"]))
    pipeline.pipeline_dir().mkdir(parents=True)
    (pipeline.pipeline_dir() / "last.json").write_text(json.dumps(dict(before, at="2026-12-15T00:00:00Z")))
    last = pipeline.last()
    assert last is not None and last["at"] == "2026-12-15T00:00:00Z"


def test_the_shared_assets(home, monkeypatch):
    core.assets_dir.cache_clear()
    shared = core.assets_dir()
    shutil.copytree(shared, home / "assets")
    rules = home / "assets" / "comms.json"
    rules.write_text(rules.read_text().replace("You triage Slack messages", "Probe57 triages Slack messages"))
    monkeypatch.setenv("DIPLOMAT_CORE", "~/assets")
    core.assets_dir.cache_clear()
    try:
        assert core.assets_dir() == home / "assets"
        prompt = promptcore.cli(["build-prompt"], stdin={
            "kind": "comms-classifier", "owner": "o", "repo": "r", "login": "me"})
    finally:
        core.assets_dir.cache_clear()
    assert prompt.startswith("Probe57 triages Slack messages")


def test_the_claude_dir(home, monkeypatch):
    monkeypatch.setenv("DIPLOMAT_CLAUDE_DIR", "~/cl")
    assert usagescan.claude_dir() == home / "cl"


def test_the_hermes_files(home, monkeypatch):
    monkeypatch.setenv("DIPLOMAT_HERMES_DB", "~/h/state.db")
    monkeypatch.setenv("DIPLOMAT_HERMES_ENV", "~/h/.env")
    assert hermesstore.db_path() == home / "h" / "state.db"
    assert spend.env_path() == home / "h" / ".env"
