"""Cleanups on the Linux side: what an agent left on a remote machine past the time it
declared becomes the first row of the queue, and its agent starts on the prompt the
remote-machines daemon hands over with it. Which are due, and the prompt, are the daemon's
(``remote-machines/test/manifests.mjs``).
"""

from __future__ import annotations

import json
import time

import pytest
from test_autofix import _spawn_recorder, fake_probes, store  # noqa: F401 - fixture
from test_requested_work import _poll

from diplomat_app import deviceallocator as da
from diplomat_app import remotemachines as rm
from diplomat_runtime import activity, appconfig, autofix, network

pytest.importorskip("PySide6")

KEY = "cleanup:m-1a2b3c4d"
LABEL = "Cleanup · build argent on tower"


class Daemon:
    """The remote-machines daemon: ``state.json`` with one manifest past its time, and the
    answer to ``manifest/clean``. ``asked`` is every request."""

    def __init__(self, state_json):
        self.file, self.asked, self.running = state_json, [], True
        self.answer = da.DaemonReply(200, {"id": "m-1a2b3c4d", "prompt": "Remove offload/argent"})
        self.publish(ago=60, due=[{"id": "m-1a2b3c4d", "label": LABEL, "attempt": 1}])

    def publish(self, *, ago, due):
        self.file.write_text(json.dumps({
            "machines": [], "cleanups": due,
            "manifests": [{"id": "m-1a2b3c4d", "until": rm.iso_utc(time.time() - ago)}]}))

    def exchange(self, endpoint, body=None, **_kw):
        self.asked.append((endpoint, body))
        if not self.running:
            return da.UNREACHABLE
        return self.answer if endpoint == "manifest/clean" else da.DaemonReply(404)


@pytest.fixture
def daemon(store, monkeypatch, tmp_path):  # noqa: F811 - the shared Store fixture
    monkeypatch.setenv("RM_BASE_DIR", str(tmp_path))
    d = Daemon(tmp_path / "state.json")
    monkeypatch.setattr(da, "exchange", d.exchange)
    monkeypatch.setattr(store, "start_background", lambda work, name=None: work())
    fake_probes(monkeypatch, live_prs=set())
    return d


def _rows(store) -> list[str]:  # noqa: F811
    return [t.id for t in store.queued_tasks]


def test_a_cleanup_waits_ahead_of_everything_and_starts_on_the_daemons_prompt(
        store, daemon, monkeypatch):  # noqa: F811
    calls = _spawn_recorder(monkeypatch)
    _poll(store, monkeypatch)
    assert _rows(store) == [KEY] and calls == []
    assert daemon.asked == [("health", None)]
    assert autofix.queue_order(["review-req:o/r#1", "slack:D/1", KEY], ["review-req:o/r#1"]) == [
        KEY, "review-req:o/r#1", "slack:D/1"]

    daemon.publish(ago=60, due=[])  # what taking it leaves
    _poll(store, monkeypatch)
    assert daemon.asked[1] == ("manifest/clean", {"id": "m-1a2b3c4d"})
    assert [c["prompt"] for c in calls] == ["Remove offload/argent"]
    assert _rows(store) == []
    assert [e.detail for e in activity.read() if e.action == "cleanup"] == [f"Auto · {LABEL}"]


def test_one_no_longer_due_starts_nothing_and_leaves_the_queue(store, daemon, monkeypatch):  # noqa: F811
    calls = _spawn_recorder(monkeypatch)
    _poll(store, monkeypatch)
    daemon.answer = da.DaemonReply(409, {"error": "m-1a2b3c4d is not due a cleanup"})
    store._execute_queued_task(store.queued_tasks[0])
    assert calls == [] and _rows(store) == []
    assert store.error == (f"{LABEL}: not due any more, or the remote-machines daemon did not "
                           "answer.")
    # Extended by its agent, it is not offered again.
    daemon.publish(ago=-600, due=[])
    _poll(store, monkeypatch)
    assert _rows(store) == []


def test_the_queue_switch_holds_a_cleanup(store, daemon, monkeypatch):  # noqa: F811
    calls = _spawn_recorder(monkeypatch)
    store.queue_auto_run = False
    _poll(store, monkeypatch)
    _poll(store, monkeypatch)
    assert _rows(store) == [KEY] and calls == []


def test_a_cleanup_starts_here_with_the_network_on(store, daemon, monkeypatch):  # noqa: F811
    calls = _spawn_recorder(monkeypatch)
    appconfig.set_bool(network.ENABLED_KEY, True)
    _poll(store, monkeypatch)
    _poll(store, monkeypatch)
    assert [c["prompt"] for c in calls] == ["Remove offload/argent"]


@pytest.mark.parametrize("installed", [True, False])
def test_a_daemon_that_is_not_running_is_started_only_where_it_is_installed(
        store, daemon, monkeypatch, installed):  # noqa: F811
    starts = []
    monkeypatch.setattr(rm, "check", lambda: {"installed": installed})
    monkeypatch.setattr(rm, "start_daemon", lambda: starts.append(1) or {"daemonRunning": True})
    daemon.running = False
    # With no daemon to publish it, the cleanup is not in the snapshot.
    daemon.publish(ago=60, due=[])
    _poll(store, monkeypatch)
    assert len(starts) == installed and _rows(store) == []
    assert [e.source for e in activity.read() if e.action == "machines-install"] == (
        ["auto"] if installed else [])


def test_nothing_past_its_time_asks_the_daemon_nothing(store, daemon, monkeypatch):  # noqa: F811
    daemon.publish(ago=-600, due=[])
    _poll(store, monkeypatch)
    daemon.file.write_text("{")
    _poll(store, monkeypatch)
    daemon.file.unlink()
    _poll(store, monkeypatch)
    assert daemon.asked == [] and _rows(store) == []


@pytest.mark.parametrize("state", [
    {"cleanups": None, "manifests": 3}, {"cleanups": [None, {"id": 1, "label": "x"}, {"id": "a"}],
                                         "manifests": [None, {"until": "soon"}, {}]}, []])
def test_a_snapshot_of_another_shape_holds_no_cleanup(daemon, state):
    daemon.file.write_text(json.dumps(state))
    assert rm.cleanups() == () and rm.time_is_up(time.time()) is False
