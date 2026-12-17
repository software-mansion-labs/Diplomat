"""Memory short of its floor holds the work this machine starts on its own.

On 2026-12-08 four automatic agents building at once took a 48 GB Mac to its
out-of-memory dialog. These tests point :mod:`memfloor` at a ``/proc/meminfo`` of their
own and drive the real dispatch gate and the queue's drain against it; the spawner is
the only stand-in. What ends an agent already running is test_memoryguard.py.
"""

from __future__ import annotations

import pytest

from diplomat_runtime import activity, autofix, diskfloor, memfloor
from test_autofix import _spawn_recorder, store  # noqa: F401 — the shared Store
# fixture and spawn stub, as test_lowdisk.py reuses them.

_LOW_MEMORY = "low_memory"  # spelled out so a gate that lacks the verdict fails on the value


@pytest.fixture
def available(monkeypatch, tmp_path):
    """Sets the share of memory available, under a 20% floor."""
    meminfo = tmp_path / "meminfo"
    monkeypatch.setattr(memfloor, "MEMINFO", str(meminfo))
    monkeypatch.setenv(memfloor.FLOOR_OVERRIDE, "20")

    def set_pct(pct: int) -> None:
        meminfo.write_text(f"MemTotal: 1000000 kB\nMemAvailable: {pct * 10000} kB\n")

    set_pct(100)
    return set_pct


@pytest.fixture
def repo(monkeypatch, tmp_path):
    root = tmp_path / "repo"
    root.mkdir()
    monkeypatch.setenv("DIPLOMAT_REPO", str(root))
    from diplomat_runtime import review
    from diplomat_runtime.localrepos import LocalRepo
    monkeypatch.setattr(review, "repo_roots", lambda: [LocalRepo("o", "r", str(root))])
    monkeypatch.setattr("diplomat_app.bans.read", lambda: [])


def _job(number: int):
    return autofix.AgentJob(
        kind="review", audit_action="review", label=f"Review · #{number}",
        prompt="PROMPT", pr_url=f"https://github.com/o/r/pull/{number}",
        pr_number=number, counter="review_requests",
    )


def _lines(action: str):
    return [e for e in activity.read() if e.action == action]


def test_auto_work_holds_while_memory_is_short_and_resumes_once_it_frees(
        store, monkeypatch, repo, available):
    calls = _spawn_recorder(monkeypatch)
    store.auto_task_limit = 8  # room enough that only memory can hold anything

    available(19)
    verdicts = [store.dispatch_agent(_job(n), autofix.SOURCE_AUTO) for n in (1, 2, 3)]
    assert verdicts == [_LOW_MEMORY] * 3
    assert calls == [], "nothing was spawned short of memory"
    assert [(e.source, e.detail) for e in _lines("low-memory")] == [
        ("auto", "Deferring auto work — 19% of memory available, under the 20% floor")]
    # Deferred, not dropped.
    store.commit_queue()
    assert [e.id for e in store.queued_tasks] == ["review:o/r#1", "review:o/r#2", "review:o/r#3"]

    # The drain stops at memory: only the one it tried is staged, and it waits on the
    # list in its place with the rest.
    store.queued_tasks = [autofix.QueuedTask("review:o/r#6", _job(6), 1),
                          autofix.QueuedTask("review:o/r#7", _job(7), 1)]
    store._drain_queued_tasks([], closed=set())
    assert calls == []
    assert [e.id for e in store._staged_queue if e.id in ("review:o/r#6", "review:o/r#7")] \
        == ["review:o/r#6"]
    assert [e.id for e in store.queued_tasks] == ["review:o/r#6", "review:o/r#7"]

    # The operator's own starts are not held: a click, and "execute now".
    assert store.dispatch_agent(_job(4), autofix.SOURCE_PANEL) == "spawned"
    entry = autofix.QueuedTask("review:o/r#5", _job(5), 1)
    store.queued_tasks = [entry]
    store._execute_queued_task(entry)
    assert len(calls) == 2
    assert not store.error

    # Exactly the floor is enough.
    available(20)
    assert store.dispatch_agent(_job(8), autofix.SOURCE_AUTO) == "spawned"
    assert len(calls) == 3

    # A second episode gets a line of its own.
    available(19)
    assert store.dispatch_agent(_job(9), autofix.SOURCE_AUTO) == _LOW_MEMORY
    assert len(_lines("low-memory")) == 2
    assert len(calls) == 3


def test_the_operators_floor_holds_auto_work_with_no_override(
        store, monkeypatch, repo, available):
    calls = _spawn_recorder(monkeypatch)
    store.auto_task_limit = 8
    monkeypatch.delenv(memfloor.FLOOR_OVERRIDE)
    store.min_free_memory_pct = 30
    available(25)
    assert store.dispatch_agent(_job(1), autofix.SOURCE_AUTO) == _LOW_MEMORY
    assert [e.detail for e in _lines("low-memory")] == [
        "Deferring auto work — 25% of memory available, under the 30% floor"]
    store.min_free_memory_pct = 0
    assert store.dispatch_agent(_job(2), autofix.SOURCE_AUTO) == "spawned"
    assert len(calls) == 1


def test_a_full_disk_is_named_before_short_memory(store, monkeypatch, repo, available):
    calls = _spawn_recorder(monkeypatch)
    available(1)
    monkeypatch.setattr(store, "_lowest_disk", lambda: diskfloor.Reading("/v", 1, 2))
    assert store.dispatch_agent(_job(1), autofix.SOURCE_AUTO) == autofix.VERDICT_LOW_DISK
    assert (calls, len(_lines("low-disk")), _lines("low-memory")) == ([], 1, [])


def test_memory_recovering_behind_a_full_disk_ends_its_episode(
        store, monkeypatch, repo, available):
    """Memory is read whatever the disk says, so the short spell that starts while the
    disk holds everything gets a line of its own once the disk frees."""
    calls = _spawn_recorder(monkeypatch)
    disk = [None]
    monkeypatch.setattr(store, "_lowest_disk", lambda: disk[0])
    available(19)
    assert store.dispatch_agent(_job(1), autofix.SOURCE_AUTO) == _LOW_MEMORY
    disk[0] = diskfloor.Reading("/v", 1, 2)
    available(100)
    assert store.dispatch_agent(_job(2), autofix.SOURCE_AUTO) == autofix.VERDICT_LOW_DISK
    available(19)
    assert store.dispatch_agent(_job(3), autofix.SOURCE_AUTO) == autofix.VERDICT_LOW_DISK
    disk[0] = None
    assert store.dispatch_agent(_job(4), autofix.SOURCE_AUTO) == _LOW_MEMORY
    assert (calls, len(_lines("low-memory"))) == ([], 2)


def test_short_memory_is_named_before_a_full_cap(store, monkeypatch, repo, available):
    calls = _spawn_recorder(monkeypatch)
    available(1)
    monkeypatch.setattr(store, "_auto_tasks_running", lambda: store.auto_task_limit)
    assert store.dispatch_agent(_job(1), autofix.SOURCE_AUTO) == _LOW_MEMORY
    assert (calls, _lines("at-capacity")) == ([], [])

def test_neither_the_cap_nor_the_budget_is_measured_for_a_job_memory_holds(
        store, monkeypatch, repo, available):
    _spawn_recorder(monkeypatch)
    measured = []
    monkeypatch.setattr(store, "_auto_tasks_running", lambda: measured.append("cap") or 0)
    monkeypatch.setattr("diplomat_app.store.autobudget.enabled", lambda: True)
    monkeypatch.setattr("diplomat_app.store.autobudget.decide", lambda claude=None: (
        measured.append("budget"), autofix.Budget(affordable=True))[1])
    available(1)
    assert store.dispatch_agent(_job(1), autofix.SOURCE_AUTO) == _LOW_MEMORY
    assert measured == []
    available(100)
    assert store.dispatch_agent(_job(2), autofix.SOURCE_AUTO) == "spawned"
    assert measured == ["cap", "budget"]


def test_the_wizard_line_names_memory_rather_than_a_failed_spawn():
    from diplomat_app import widgets

    assert widgets.dispatch_status_text(_LOW_MEMORY, "T") == (
        "Too little free memory for automatic work.")
