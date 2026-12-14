"""The operator's own Slack asks on the Linux side: each one a Comms tick hands over is
queued once, joins a waiting ask of its conversation, and is marked taken in Slack when
its agent starts. The scan, the trigger and the prompt are the core's, pinned in
``DiplomatCoreSmoke``. The store fixture and the evidence stub come from ``test_autofix``.
"""

from __future__ import annotations

import pytest
from test_autofix import fake_probes, store  # noqa: F401 - fixture

from diplomat_runtime import activity, autofix, comms, review
from diplomat_runtime.prref import LocalRepo

pytest.importorskip("PySide6")

ROOT = LocalRepo("o", "r", "/src/r")
OTHER = LocalRepo("acme", "argent", "/src/argent")


@pytest.fixture(autouse=True)
def _roots(monkeypatch):
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, OTHER])


def _ask(ts: str, root: str, text: str, *, channel: str = "DSELF", repo: str = "o/r",
         context: list[dict] | None = None) -> dict:
    owner, name = repo.split("/")
    return {"kind": "slack", "channelID": channel, "channelName": "", "isDM": True,
            "rootTS": root,
            "messages": [{"ts": ts, "text": text,
                          "permalink": f"https://x.slack.com/archives/{channel}/p{ts}"}],
            "context": context if context is not None else [
                {"sender": "Alice", "senderID": "UALICE", "ts": "1800000000.000050",
                 "text": "the build broke"}],
            "owner": owner, "repo": name, "reportPath": "/tmp/cc.md",
            "label": f"Slack · DM · {ts[-6:]}"}


@pytest.fixture
def asking(store, monkeypatch):  # noqa: F811 - the shared Store fixture
    """The store, every prompt payload it builds in ``prompts``, every mark it asks for in
    ``marked`` (answered with ``store.mark_answer``), and its background work run inline."""
    fake_probes(monkeypatch, live_prs=set())
    store.prompts, store.marked, store.mark_answer = [], [], []
    monkeypatch.setattr("diplomat_runtime.promptcore.build_prompt",
                        lambda cfg: store.prompts.append(cfg) or f"PROMPT:{cfg.get('kind')}")
    monkeypatch.setattr(type(store), "slack_ask_marker",
                        staticmethod(lambda ask: store.marked.append(ask) or list(store.mark_answer)))
    monkeypatch.setattr(store, "start_background", lambda work, name=None: work())
    store.requested_work, store.queued_tasks = [], []
    return store


def _slack_rows(store) -> list[autofix.QueuedTask]:
    return [t for t in store.queued_tasks if t.job.kind == autofix.QUEUE_SLACK_ACTION]


def _feed() -> list[str]:
    """Oldest first (``activity.read`` is newest first)."""
    return [e.detail for e in reversed(activity.read()) if e.action == autofix.QUEUE_SLACK_ACTION]


def test_an_ask_is_keyed_by_its_channel_and_first_message_and_labelled_by_the_core():
    work = autofix.RequestedWork(number=1, url="u", author="", config=_ask(
        "1800000000.000100", "1800000000.000100", "c.c. Diplomat x"), repo="o/r")
    assert work.key == "slack:DSELF/1800000000.000100"
    assert work.item is None
    assert work.label_among(3) == "Slack · DM · 000100"
    assert autofix.queue_band(work.key) == 0
    assert autofix.QUEUE_SLACK_ACTION in autofix.QUEUE_REQUESTED_ACTIONS


def test_join_asks_appends_the_new_messages_and_keeps_the_context_free_of_them():
    held = _ask("1800000000.000100", "1800000000.000100", "first")
    more = _ask("1800000000.000200", "1800000000.000100", "second", context=[
        {"sender": "me", "senderID": "UME", "ts": "1800000000.000100", "text": "first"},
        {"sender": "Bob", "senderID": "UBOB", "ts": "1800000000.000040", "text": "older"}])
    joined = comms.join_asks(held, more, keep=20)
    assert [m["ts"] for m in joined["messages"]] == ["1800000000.000100", "1800000000.000200"]
    assert [p["ts"] for p in joined["context"]] == ["1800000000.000040", "1800000000.000050"]
    assert [p["ts"] for p in comms.join_asks(held, more, keep=1)["context"]] == ["1800000000.000050"]
    assert comms.join_asks(joined, more, keep=20)["messages"] == joined["messages"]


def test_a_ticks_ask_is_queued_once_and_one_of_its_conversation_joins_it(asking):
    first = _ask("1800000000.000100", "1800000000.000100", "c.c. Diplomat reply with the date")
    asking.queue_slack_asks([first])
    rows = _slack_rows(asking)
    assert [t.id for t in rows] == ["slack:DSELF/1800000000.000100"]
    assert rows[0].job.label == first["label"] and rows[0].job.prompt == "PROMPT:slack"
    assert rows[0].job.checkout == ROOT.path
    assert _feed()[-1].startswith(f"{first['label']} - your Slack ask queued: ")

    reply = _ask("1800000000.000200", "1800000000.000100", "c.c. Diplomat and the logs")
    elsewhere = _ask("1800000000.000300", "1800000000.000300", "x", channel="DOTHER",
                     repo="acme/argent")
    asking.queue_slack_asks([reply, elsewhere])
    rows = _slack_rows(asking)
    assert sorted(t.id for t in rows) == ["slack:DOTHER/1800000000.000300",
                                          "slack:DSELF/1800000000.000100"]
    held = next(r for r in asking.requested_work if r.key == "slack:DSELF/1800000000.000100")
    assert [m["text"] for m in held.config["messages"]] == [
        "c.c. Diplomat reply with the date", "c.c. Diplomat and the logs"]
    assert asking.prompts[-2]["messages"] == held.config["messages"]
    assert next(t for t in rows if t.id.startswith("slack:DOTHER")).job.checkout == OTHER.path
    assert _feed()[-2].startswith(f"{first['label']} - your Slack ask added to it: ")


def test_a_started_ask_is_marked_and_a_refused_mark_is_said(asking):
    first = _ask("1800000000.000100", "1800000000.000100", "c.c. Diplomat x")
    asking.queue_slack_asks([first])
    entry = _slack_rows(asking)[0]
    asking.mark_answer = [":diplomat-is-working-on-this: could not be added to p: "
                          "Slack: execution_failed: invalid_name"]
    asking._settle_requested(entry, "at_capacity")
    assert asking.marked == []
    asking._settle_requested(entry, "spawned")
    assert [a["messages"] for a in asking.marked] == [first["messages"]]
    assert _feed()[-1] == (f"{first['label']} started, but :diplomat-is-working-on-this: "
                           "could not be added to p: Slack: execution_failed: invalid_name")
    assert asking.requested_work == []


def test_the_tick_is_asked_for_them_only_while_the_switch_is_on(store):  # noqa: F811
    assert store.comms_settings_payload()["slackAsks"] is True
    store.comms_slack_asks = False
    assert store.comms_settings_payload()["slackAsks"] is False


def test_a_tick_answer_without_asks_reads_as_none(monkeypatch):
    monkeypatch.setattr("diplomat_runtime.promptcore.cli",
                        lambda *a, **k: '{"me": null, "pings": [], "items": [], "error": null}')
    assert comms.tick({})["asks"] == []
    monkeypatch.setattr("diplomat_runtime.promptcore.cli",
                        lambda *a, **k: '{"failed": ["x"]}')
    assert comms.react({}) == ["x"]