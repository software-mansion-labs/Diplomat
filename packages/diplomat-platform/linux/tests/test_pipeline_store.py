"""The Pipeline in the Linux Store. Its sync is ``diplomat-core pipeline-tick``'s, here a
literal answer or a stand-in core that records what it was handed.
"""

from __future__ import annotations

import contextlib
import dataclasses
import json
import locale
import os
import signal
import stat
import subprocess
import sys
import threading
import time
from datetime import datetime, timezone
from types import SimpleNamespace

import pytest
from test_autofix import _spawn_recorder, fake_probes, store  # noqa: F401 — fixture
from test_requested_work import _poll

from diplomat_app import bans, issues, settingsbind, widgets
from diplomat_app.store import PIPELINE_ATTEMPTS, PIPELINE_COUNTER, Store, app_settings
from diplomat_runtime import (activity, appconfig, autofix, comms, diskfloor, localrepos, pipeline,
                              promptcore, review)
from diplomat_runtime.prref import LocalRepo, item_key_from_url

pytest.importorskip("PySide6")
from PySide6.QtWidgets import QApplication  # noqa: E402

ROOT =LocalRepo("o", "r", "/src/r")
LAB = LocalRepo("group/sub", "r", "/src/lab", host="gitlab.example.com")
LAB_ISSUE = "https://gitlab.example.com/group/sub/r/-/work_items/5"
LAB_MR = "https://gitlab.example.com/group/sub/r/-/merge_requests/5"
ISSUE = "https://github.com/o/r/issues/12"
PR = "https://github.com/o/r/pull/7"
LINEAR = "https://linear.app/acme/issue/ENG-12/a-thing"
SWITCHES = ("pipeline_enabled", "pipeline_rate", "pipeline_mirror_github",
            "pipeline_mirror_linear", "pipeline_mirror_gitlab", "pipeline_fix",
            "pipeline_fast_track", "pipeline_merge", "pipeline_fracture")
KEYS = ("pipelineEnabled", "pipelineRate", "pipelineMirrorGitHub", "pipelineMirrorLinear",
        "pipelineMirrorGitLab", "pipelineFix", "pipelineFastTrack", "pipelineMerge",
        "pipelineFracture")


def _item(url: str = ISSUE, **fields) -> dict:
    return {"id": url, "source": "github", "kind": "issue", "label": "#12", "title": "t",
            "repo": "o/r", "state": "open", "assignees": [], "writable": True,
            "stage": "candidate", "lane": "fast", **fields}


def _fix(number: int = 12, author: str = "carol") -> dict:
    url = f"https://github.com/o/r/issues/{number}"
    return {"kind": "fixIssue", "repo": "o/r", "number": number, "url": url,
            "author": author, "key": f"pipeline-fix:{url}", "stamp": "fix"}


def _linear() -> dict:
    return {"kind": "fixLinear", "repo": "o/r", "identifier": "ENG-12", "url": LINEAR,
            "text": "A thing\n\nIt breaks.", "key": f"pipeline-fix:{LINEAR}", "stamp": "fix"}


def _review(head: str = "abc123") -> dict:
    return {"kind": "review", "repo": "o/r", "number": 7, "url": PR, "headSha": head,
            "key": f"pipeline-review:{PR}", "stamp": head}


def _now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _result(*effects: dict, items: tuple = (), at: str | None = None,
            unread: tuple = (), fixable: tuple = (), read: tuple = ()) -> dict:
    return {"at": at or _now_iso(), "items": list(items),
            "graph": {"nodes": [], "edges": []}, "effects": list(effects), "events": [],
            "notices": [], "unread": list(unread), "fixable": list(fixable), "read": list(read)}


def _sync(pipe, result: dict) -> None:
    """A sync's own result, begun since the last switch flipped."""
    pipe._apply_pipeline_sync({"result": result, "forced": {}, "started": 0,
                               "epoch": pipe._pipeline_epoch})


@pytest.fixture
def pipe(store, monkeypatch):  # noqa: F811 — the shared Store fixture
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT])
    monkeypatch.setattr(review, "roots_guessed", lambda: False)
    monkeypatch.setattr(review, "roots_complete", lambda: True)
    monkeypatch.setattr("diplomat_app.bans.read",
                        lambda: [bans.BannedAuthor("mallory", "prompt injection")])
    store.pipeline_enabled = True
    store.pipeline_fix = True
    store.pipeline_fast_track = True
    return store


def _keys(st: Store) -> list[str]:
    return [w.key for w in st.requested_work]


def _feed(action: str) -> list[str]:
    path = activity.audit_path()
    lines = [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
    return [e["detail"] for e in lines if e["action"] == action]


# MARK: - Settings


def test_every_pipeline_setting_defaults_off():
    st = Store()
    assert [getattr(st, name) for name in SWITCHES] == [False] * len(SWITCHES)
    assert st.pipeline_linear_teams_raw == ""
    assert st.pipeline_mirror_scope == "prs"
    assert st.pipeline_fix_scope == "all"


def test_the_pipeline_settings_persist_under_their_keys():
    st = Store()
    for name in SWITCHES:
        setattr(st, name, True)
    st.pipeline_linear_teams_raw = "ENG=o/r"
    st.pipeline_mirror_scope = "mine"
    st.pipeline_fix_scope = "contributors"
    raw = app_settings()
    assert [raw.value(k, False, bool) for k in KEYS] == [True] * len(KEYS)
    assert raw.value("pipelineLinearTeams", "", str) == "ENG=o/r"
    assert raw.value("pipelineMirrorScope", "", str) == "mine"
    assert raw.value("pipelineFixScope", "", str) == "contributors"
    again = Store()
    assert [getattr(again, name) for name in SWITCHES] == [True] * len(SWITCHES)
    assert again.pipeline_linear_teams_raw == "ENG=o/r"
    assert again.pipeline_mirror_scope == "mine"
    assert again.pipeline_fix_scope == "contributors"


@pytest.mark.parametrize("stored", ["bogus", "", "PRS", "Mine"])
def test_a_mirror_scope_the_core_has_no_case_for_reads_as_my_prs(stored):
    """``PipelineMirrorScope`` decodes its raw values exactly, and a settings JSON it cannot
    decode is no sync at all."""
    app_settings().setValue("pipelineMirrorScope", stored)
    st = Store()
    assert st.pipeline_mirror_scope == "prs"
    assert st.pipeline_settings_payload()["mirrorScope"] == "prs"


@pytest.mark.parametrize("stored", ["bogus", "", "Mine", "everyone", "contributor"])
def test_a_fix_scope_the_core_has_no_case_for_reads_as_everyone(stored):
    """``PipelineFixScope`` decodes its raw values exactly."""
    app_settings().setValue("pipelineFixScope", stored)
    st = Store()
    assert st.pipeline_fix_scope == "all"
    assert st.pipeline_settings_payload()["fixScope"] == "all"


#: ``pipeline.json``'s limits, which a policy unset hands on.
FILE_LIMITS = {"maxFiles": 6, "maxSourceFiles": 2, "maxSourceLines": 30, "maxTestLines": 300}
POLICY_KEYS = ("pipelineIssueModel", "pipelinePRModel", "pipelineFloorFiles",
               "pipelineFloorSourceFiles", "pipelineFloorSourceLines", "pipelineFloorTestLines",
               "pipelineSkipLabels", "pipelineStopLabels")


def test_unset_the_policy_is_pipeline_json_s():
    assert Store().pipeline_settings_payload()["policy"] == {
        "issueModel": "", "prModel": "", "limits": FILE_LIMITS, "skipLabels": "", "stopLabels": ""}


def test_the_policy_persists_under_its_keys_each_limit_held_to_its_range():
    st = Store()
    st.pipeline_issue_model = " haiku "
    st.pipeline_pr_model = "sonnet"
    st.pipeline_floor_files = 0
    st.pipeline_floor_source_files = 51
    st.pipeline_floor_source_lines = 12
    st.pipeline_floor_test_lines = 100
    st.pipeline_skip_labels = "chore, docs"
    st.pipeline_stop_labels = "Hold"
    policy = {"issueModel": " haiku ", "prModel": "sonnet",
              "limits": {"maxFiles": 1, "maxSourceFiles": 50, "maxSourceLines": 12,
                         "maxTestLines": 100},
              "skipLabels": "chore, docs", "stopLabels": "Hold"}
    assert st.pipeline_settings_payload()["policy"] == policy
    assert [str(app_settings().value(k)) for k in POLICY_KEYS] == [
        " haiku ", "sonnet", "1", "50", "12", "100", "chore, docs", "Hold"]
    assert Store().pipeline_settings_payload()["policy"] == policy


@pytest.mark.parametrize("stored, read", [
    ("9", 9), (9, 9), ("abc", 6), ("0", 6), ("101", 6), ("6.5", 6), (6.5, 6), (True, 6), ("", 6),
    (" 9", 6),
])
def test_a_stored_limit_that_is_no_integer_within_its_range_reads_as_pipeline_json_s(stored,
                                                                                      read):
    app_settings().setValue("pipelineFloorFiles", stored)
    assert Store().pipeline_floor_files == read


@pytest.mark.skipif(not os.environ.get("DIPLOMAT_CORE_BIN"), reason="DIPLOMAT_CORE_BIN not set")
def test_the_real_core_rates_and_holds_by_the_policy_handed(pipe, tmp_path, monkeypatch):
    """#1 is asked of the model set, #2 held by the stop label set, and #3's ``wip`` is no
    stop label once the list set replaces the file's."""
    def issue(n: int, labels: list[str]) -> dict:
        return {"number": n, "id": f"I_{n}", "title": f"Issue {n}", "body": "",
                "url": f"https://github.com/o/r/issues/{n}", "updatedAt": f"2026-12-01T10:0{n}:00Z",
                "state": "OPEN", "author": {"login": "reporter"}, "assignees": {"nodes": []},
                "labels": {"totalCount": len(labels), "nodes": [{"name": x} for x in labels]},
                "parent": None, "subIssues": {"nodes": []}, "issueType": None}
    repo = tmp_path / "repo.json"
    repo.write_text(json.dumps({"data": {"viewer": {"login": "carol"}, "repository": {
        "nameWithOwner": "o/r", "defaultBranchRef": {"name": "main"}, "squashMergeAllowed": True,
        "mergeCommitAllowed": True, "rebaseMergeAllowed": True,
        "issues": {"pageInfo": {"hasNextPage": False, "endCursor": "3"},
                   "nodes": [issue(1, []), issue(2, ["hold"]), issue(3, ["wip"])]},
        "pullRequests": {"pageInfo": {"hasNextPage": False, "endCursor": "0"}, "nodes": []},
        "done": {"nodes": []}}}}))
    gh = tmp_path / "gh"
    gh.write_text(f"#!/bin/sh\ncase \"$*\" in *operationName=Repo*) cat '{repo}';; *) exit 1;; esac\n")
    gh.chmod(0o755)
    monkeypatch.setenv("DIPLOMAT_GH", str(gh))
    monkeypatch.setattr(review, "repo_roots", lambda: [LocalRepo("o", "r", str(tmp_path))])
    pipe.pipeline_rate = True
    pipe.pipeline_issue_model = " haiku "
    pipe.pipeline_stop_labels = "Hold"
    result = pipeline.tick(pipe.pipeline_settings_payload())
    jobs = sorted((pipeline.pipeline_dir() / "rate").glob("*.job.json"))
    assert [e["url"] for e in result["effects"]] == ["https://github.com/o/r/issues/3",
                                                    "https://github.com/o/r/issues/1"]
    assert [json.loads(j.read_text())["model"] for j in jobs] == ["haiku", "haiku"]
    assert next(i for i in result["items"] if i["label"] == "#2")["rateRefused"] == (
        "it carries the label hold")


def test_only_mine_is_on_by_default_and_persists_and_is_the_screens_alone(pipe):
    """It redraws the screen; neither a sync nor a running one is handed it."""
    assert Store().pipeline_mine_only is True
    handed = (_control(), pipe.pipeline_settings_payload())
    drawn = []
    pipe.pipeline_changed.connect(lambda: drawn.append(1))
    pipe.pipeline_mine_only = False
    assert drawn == [1]
    assert app_settings().value("pipelineMineOnly", True, bool) is False
    assert Store().pipeline_mine_only is False
    assert (_control(), pipe.pipeline_settings_payload()) == handed
    pipe.pipeline_mine_only = True
    assert (drawn, Store().pipeline_mine_only) == ([1, 1], True)


def test_a_sync_is_handed_every_root_the_teams_and_the_switches(pipe, monkeypatch):
    """A GitLab root with its host and glab's login there, "" until it is read."""
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, LAB])
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: None)
    pipe.pipeline_linear_teams_raw = "eng = o/r; OPS=o/other, nonsense"
    pipe.pipeline_mirror_linear = True
    pipe.pipeline_mirror_gitlab = True
    pipe.pipeline_mirror_scope = "all"
    pipe.pipeline_fix_scope = "contributors"
    pipe.pipeline_force_now("rate", [ISSUE])
    pipe.pipeline_force_now("rate", [PR])
    pipe.pipeline_force_now("fracture", [ISSUE])
    pipe.pipeline_force_now("takeover", [PR])
    pipe.pipeline_force_now("takeover", [ISSUE])
    pipe.pipeline_force_now("revoke", [LINEAR])
    lab = {"owner": "group/sub", "repo": "r", "path": "/src/lab", "me": "",
           "limit": {"risk": "low", "complexity": "low"}, "host": "gitlab.example.com"}
    assert pipe.pipeline_settings_payload() == {
        "roots": [{"owner": "o", "repo": "r", "path": "/src/r", "me": "alice",
                   "limit": {"risk": "low", "complexity": "low"}}, lab],
        "linearTeams": [{"key": "ENG", "repo": "o/r"}, {"key": "OPS", "repo": "o/other"}],
        "offRoots": [], "rate": False, "mirrorGitHub": False, "mirrorLinear": True, "mirrorGitLab": True,
        "mirrorScope": "all", "fix": True, "fixScope": "contributors", "fastTrack": True,
        "merge": False, "fracture": False,
        "force": {"rate": [ISSUE, PR], "fracture": [ISSUE], "takeover": [ISSUE, PR],
                  "revoke": [LINEAR]}, "queued": [],
        "policy": {"issueModel": "", "prModel": "", "limits": FILE_LIMITS, "skipLabels": "",
                   "stopLabels": ""},
    }
    pipe._gitlab_me[LAB.host] = ("carol", localrepos.glab_host_entry(LAB.host))
    assert pipe.pipeline_settings_payload()["roots"][1] == {**lab, "me": "carol"}


def test_a_takeover_and_a_revoke_of_one_item_drop_each_others_ask(pipe, monkeypatch):
    """Of a takeover and a revoke of one item, the later ask stands. Each asks for a sync
    now."""
    syncs = []
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: syncs.append(1))

    def forced() -> tuple[frozenset, frozenset]:
        return pipe.pipeline_forced("takeover"), pipe.pipeline_forced("revoke")

    pipe.pipeline_force_now("revoke", [ISSUE])
    pipe.pipeline_force_now("revoke", [PR])
    pipe.pipeline_force_now("takeover", [ISSUE])
    assert forced() == ({ISSUE}, {PR})
    pipe.pipeline_force_now("revoke", [ISSUE])
    assert forced() == (frozenset(), {ISSUE, PR})
    assert _control()["revoke"] == [ISSUE, PR]
    pipe.pipeline_force_now("rate", [ISSUE])
    pipe.pipeline_force_now("takeover", [ISSUE])
    assert (pipe.pipeline_forced("rate"), *forced()) == ({ISSUE}, {ISSUE}, {PR})
    assert _control()["revoke"] == [PR]
    pipe.pipeline_force_now("takeover", [PR])
    assert "revoke" not in _control()
    assert len(syncs) == 7


def test_a_groups_ask_is_one_sync_and_one_control_write(pipe, monkeypatch):
    """Of any iterable of ids."""
    syncs, writes = [], []
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: syncs.append(1))
    write = Store._write_pipeline_control
    monkeypatch.setattr(Store, "_write_pipeline_control",
                        lambda self: (writes.append(1), write(self)))
    pipe.pipeline_force_now("takeover", [ISSUE, PR])
    assert (len(syncs), len(writes), pipe.pipeline_forced("takeover")) == (1, 1, {ISSUE, PR})
    pipe.pipeline_force_now("revoke", (i for i in (ISSUE, PR, LINEAR)))
    assert (pipe.pipeline_forced("takeover"), pipe.pipeline_forced("revoke")) == (
        frozenset(), {ISSUE, PR, LINEAR})
    assert _control()["revoke"] == sorted([ISSUE, PR, LINEAR])
    assert (len(syncs), len(writes)) == (2, 2)


def test_a_revoke_no_sync_answered_before_a_quit_is_asked_again_at_launch(pipe, monkeypatch):
    # A sync would rewrite control.json after the corruption below.
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: None)
    pipe.pipeline_force_now("revoke", [PR])
    assert Store().pipeline_forced("revoke") == {PR}
    (pipeline.pipeline_dir() / "control.json").write_text('{"revoke": "not a list"}')
    assert Store().pipeline_forced("revoke") == frozenset()


LOW = {"risk": "low", "complexity": "low"}


def test_each_repos_fast_track_limit_persists_by_its_lowercased_key():
    st = Store()
    assert st.pipeline_limits == {}
    st.set_pipeline_limit("Acme/App", {"risk": "medium", "complexity": "high"})
    st.set_pipeline_limit("o/r", {"risk": "low", "complexity": "medium"})
    st.set_pipeline_limit("gitlab.example.com/Group/Sub/R", LOW)
    stored = {"acme/app": {"risk": "medium", "complexity": "high"},
              "o/r": {"risk": "low", "complexity": "medium"},
              "gitlab.example.com/group/sub/r": LOW}
    assert json.loads(app_settings().value("pipelineLimits", "", str)) == stored
    assert Store().pipeline_limits == stored


@pytest.mark.parametrize("raw, limits", [
    ("not json", {}),
    ("[]", {}),
    ('{"O/R": {"risk": "high", "complexity": "high"}}',
     {"o/r": {"risk": "high", "complexity": "high"}}),
    ('{"o/r": {"risk": "severe", "complexity": 2}, "a/b": "medium", "c/d": {}}',
     {"o/r": LOW, "a/b": LOW, "c/d": LOW}),
    ('{"o/r": {"complexity": "medium", "extra": "high"}}',
     {"o/r": {"risk": "low", "complexity": "medium"}}),
])
def test_a_hand_edited_limit_reads_low_where_it_is_no_level(raw, limits):
    app_settings().setValue("pipelineLimits", raw)
    assert Store().pipeline_limits == limits


def test_a_sync_is_handed_each_roots_limit_by_its_key(pipe, monkeypatch):
    """A GitLab root's by its host and slug, never a GitHub root's of its slug; a root
    never set is low/low."""
    monkeypatch.setattr(review, "repo_roots", lambda: [
        ROOT, LocalRepo("Acme", "App", "/src/app"), LAB,
        LocalRepo("o", "r", "/src/olab", host="gitlab.example.com")])
    app_settings().setValue("pipelineLimits", json.dumps({
        "acme/app": {"risk": "medium", "complexity": "high"},
        "o/r": {"risk": "medium", "complexity": "low"},
        "group/sub/r": {"risk": "low", "complexity": "high"},
        "gitlab.example.com/group/sub/r": {"risk": "medium", "complexity": "medium"}}))
    assert [r["limit"] for r in pipe.pipeline_settings_payload()["roots"]] == [
        {"risk": "medium", "complexity": "low"}, {"risk": "medium", "complexity": "high"},
        {"risk": "medium", "complexity": "medium"}, LOW]


@pytest.mark.parametrize("before, after, cut", [
    (LOW, {"risk": "low", "complexity": "medium"}, False),
    ({"risk": "low", "complexity": "medium"}, {"risk": "medium", "complexity": "medium"}, False),
    ({"risk": "medium", "complexity": "medium"}, {"risk": "low", "complexity": "medium"}, True),
    ({"risk": "low", "complexity": "high"}, {"risk": "low", "complexity": "medium"}, True),
    ({"risk": "low", "complexity": "high"}, {"risk": "medium", "complexity": "low"}, True),
])
def test_a_limit_lowered_in_either_dimension_cuts_off_the_running_sync(pipe, before, after,
                                                                         cut):
    """Its result neither withdraws nor prunes, as after Fix or Fast track turned off; a
    raise leaves it be. Neither withdraws an ask."""
    pipe.set_pipeline_limit("o/r", before)
    pipe._request([pipe.pipeline_work(_fix())])
    epoch = pipe._pipeline_epoch
    pipe.set_pipeline_limit("O/R", after)
    assert pipe._pipeline_epoch == epoch + cut
    assert pipe.pipeline_limits == {"o/r": after}
    assert _keys(pipe) == ["issues:o/r#12"]


def test_each_repos_depth_persists_by_its_lowercased_slug():
    st = Store()
    assert (st.pipeline_depths, st.pipeline_depth("o/r")) == ({}, "deep")
    st.set_pipeline_depth("Acme/App", "max")
    st.set_pipeline_depth("o/r", "standard")
    assert json.loads(app_settings().value("pipelineDepths", "", str)) == {
        "acme/app": "max", "o/r": "standard"}
    again = Store()
    assert again.pipeline_depths == {"acme/app": "max", "o/r": "standard"}
    assert [again.pipeline_depth(s) for s in ("ACME/APP", "o/r", "x/y")] == [
        "max", "standard", "deep"]


@pytest.mark.parametrize("raw, depths", [
    ("not json", {}),
    ("[]", {}),
    ('{"O/R": "max"}', {"o/r": "max"}),
    ('{"o/r": "severe", "a/b": 2, "c/d": {}}', {}),
])
def test_a_hand_edited_depth_that_is_no_depth_id_reads_as_the_default(raw, depths):
    app_settings().setValue("pipelineDepths", raw)
    assert Store().pipeline_depths == depths


def test_one_depth_slider_sets_both_ladders():
    assert issues.depth_ids() == review.depth_ids() == ["quick", "standard", "deep", "max"]


def test_a_depth_change_starts_no_sync_and_leaves_each_queued_ask_at_its_depth(pipe,
                                                                               monkeypatch):
    """No sync reads it, so none is cut, started or written to: only an ask made after it
    is at the new depth."""
    syncs = []
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: syncs.append(1))
    effects = (_fix(), _linear(), _review())
    _sync(pipe, _result(*effects))
    asked = [(w.key, w.config["depth"]) for w in pipe.requested_work]
    assert asked == [("issues:o/r#12", "deep"), ("issues:linear:ENG-12", "deep"),
                     ("review:o/r#7", "deep")]
    epoch, control = pipe._pipeline_epoch, _control()
    pipe.set_pipeline_depth("O/R", "quick")
    assert (pipe._pipeline_epoch, _control(), syncs) == (epoch, control, [])
    _sync(pipe, _result(*effects))
    assert [(w.key, w.config["depth"]) for w in pipe.requested_work] == asked
    assert [pipe.pipeline_work(e).config["depth"] for e in effects] == ["quick"] * 3


WEB = LocalRepo("o", "web", "/src/web")
WEB_ISSUE = "https://github.com/o/web/issues/3"


def _web_fix() -> dict:
    return {**_fix(), "repo": "o/web", "number": 3, "url": WEB_ISSUE,
            "key": f"pipeline-fix:{WEB_ISSUE}"}


@pytest.mark.parametrize("raw, roots", [
    (None, None),
    ("", None),
    ("[]", set()),
    ('["O/R", "gitlab.example.com/Group/Sub/R"]', {"o/r", "gitlab.example.com/group/sub/r"}),
    ('["o/r", 2, null, ["a/b"], {"c": "d"}]', {"o/r"}),
    ('{"o/r": true}', set()),
    ('"o/r"', set()),
    ("not json", set()),
])
def test_the_pipeline_is_on_for_every_root_until_its_roots_are_set(raw, roots):
    """Each entry lowercased, and one that is no string dropped; text that is no JSON
    array switches every root off."""
    if raw is not None:
        app_settings().setValue("pipelineRoots", raw)
    st = Store()
    assert (st.pipeline_roots, pipeline.read_roots(raw or "")) == (roots, roots)
    assert st.pipeline_on("O/R") == (roots is None or "o/r" in roots)


def test_the_first_root_switched_off_leaves_every_other_current_root_on_by_name(pipe,
                                                                                monkeypatch):
    """So a root added after it starts off."""
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, LAB])
    pipe.set_pipeline_root("O/R", False)
    assert app_settings().value("pipelineRoots", "", str) == '["gitlab.example.com/group/sub/r"]'
    assert [pipe.pipeline_on(k) for k in ("o/r", LAB.key, "o/web")] == [False, True, False]
    pipe.set_pipeline_root("o/web", True)
    pipe.set_pipeline_root("o/r", True)
    assert Store().pipeline_roots == {"gitlab.example.com/group/sub/r", "o/r", "o/web"}
    assert json.loads(app_settings().value("pipelineRoots", "", str)) == [
        "gitlab.example.com/group/sub/r", "o/r", "o/web"]


def test_only_a_current_root_switched_off_cuts_off_the_running_sync(pipe, monkeypatch):
    """As after Fix or Fast track turned off: its result neither withdraws nor prunes."""
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, LAB])
    epoch = pipe._pipeline_epoch
    pipe.set_pipeline_root("o/r", True)
    assert (pipe.pipeline_roots, pipe._pipeline_epoch) == ({"o/r", LAB.key}, epoch)
    pipe.set_pipeline_root(LAB.key, False)
    assert pipe._pipeline_epoch == epoch + 1
    pipe.set_pipeline_root(LAB.key, False)
    pipe.set_pipeline_root(LAB.key, True)
    pipe.set_pipeline_root("o/web", True)
    assert pipe._pipeline_epoch == epoch + 1
    # One no longer among the roots.
    pipe.set_pipeline_root("o/web", False)
    assert (pipe.pipeline_roots, pipe._pipeline_epoch) == ({"o/r", LAB.key}, epoch + 1)


def test_a_sync_is_handed_only_the_roots_the_pipeline_is_on_for(pipe, monkeypatch):
    """Every Linear team too, and the roots it is off for."""
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, WEB, LAB])
    pipe.pipeline_linear_teams_raw = "ENG=O/R, WEB=o/web, OPS=o/other"
    pipe.set_pipeline_root("o/r", False)
    settings = pipe.pipeline_settings_payload()
    assert [(r["owner"], r["repo"], r.get("host")) for r in settings["roots"]] == [
        ("o", "web", None), ("group/sub", "r", LAB.host)]
    assert (settings["linearTeams"], settings["offRoots"]) == (
        [{"key": "ENG", "repo": "O/R"}, {"key": "WEB", "repo": "o/web"},
         {"key": "OPS", "repo": "o/other"}], ["o/r"])
    assert _control()["roots"] == ["gitlab.example.com/group/sub/r", "o/web"]


def test_the_roots_the_pipeline_is_on_for_are_written_where_a_running_sync_reads_them(
        pipe, monkeypatch):
    """Left out while every root is on; a root whose path stops resolving stays on."""
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, LAB])
    pipe._write_pipeline_control()
    assert "roots" not in _control()
    pipe.set_pipeline_root(LAB.key, False)
    assert _control()["roots"] == ["o/r"]
    monkeypatch.setattr(review, "repo_roots", lambda: [LAB])
    pipe._write_pipeline_control()
    assert _control()["roots"] == ["o/r"]
    pipe.set_pipeline_root("o/r", False)
    assert _control()["roots"] == []


@pytest.mark.skipif(not os.environ.get("DIPLOMAT_CORE_BIN"), reason="DIPLOMAT_CORE_BIN not set")
@pytest.mark.parametrize("on, stopped", [(False, True), (True, False)])
def test_the_core_stops_a_sync_whose_root_was_switched_off_since(pipe, tmp_path, monkeypatch,
                                                                 on, stopped):
    """The real ``pipeline-tick``, reading the settings and ``control.json`` as written
    here; a root switched on since, which it was not handed, stops nothing."""
    gh = tmp_path / "gh"
    gh.write_text("#!/bin/sh\nexit 1\n")
    gh.chmod(0o755)
    monkeypatch.setenv("DIPLOMAT_GH", str(gh))
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, WEB])
    pipe.set_pipeline_root("o/web", False)
    settings = pipe.pipeline_settings_payload()
    pipe.set_pipeline_root("o/r" if stopped else "o/web", on)
    assert [n for n in pipeline.tick(settings)["notices"] if "switched off" in n] == (
        ["the pipeline was switched off for o/r, so this sync took no step past that"]
        if stopped else [])


def test_a_sync_is_held_while_the_pipeline_is_on_for_no_root(pipe, monkeypatch):
    """Nor is glab asked who it acts as in a root the pipeline is off for."""
    calls, asked = [], []
    monkeypatch.setattr(pipeline, "tick",
                        lambda settings, started=None: calls.append(settings) or _result())
    monkeypatch.setattr("diplomat_app.store.API.fetch_viewer_login",
                        lambda host=None: asked.append(host) or "carol")
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, LAB])
    pipe.set_pipeline_root("o/r", False)
    pipe.set_pipeline_root(LAB.key, False)
    assert pipe._pipeline_sync_once() == {
        "error": "no repo root has the pipeline switched on (Settings → Pipeline → Repos)",
        "forced": {}}
    pipe.set_pipeline_root("o/r", True)
    plan = pipe._pipeline_sync_once()
    assert (plan["handed"], [r["repo"] for r in calls[0]["roots"]], asked) == (None, ["r"], [])
    pipe.set_pipeline_root(LAB.key, True)
    pipe._pipeline_sync_once()
    assert asked == [LAB.host]


def test_no_effect_in_a_root_the_pipeline_is_off_for_is_asked_for(pipe, monkeypatch, rater):
    """Its prompt is not built either: the sync may have been handed the root before it
    went off."""
    built, real = [], Store._requested_task
    monkeypatch.setattr(Store, "_requested_task",
                        lambda self, work: built.append(work.key) or real(self, work))
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, WEB])
    pipe.pipeline_linear_teams_raw = "ENG=o/r"
    pipe.set_pipeline_root("O/R", False)
    result = _result(_fix(), _linear(), _review(), _rate(forced=True), _web_fix())
    pipe._build_pipeline_prompts(result)
    assert built == ["issues:o/web#3"]
    _sync(pipe, result)
    assert _keys(pipe) == ["issues:o/web#3"]


def test_a_root_switched_off_withdraws_every_ask_queued_there_at_once(pipe, monkeypatch, rater):
    """Start fix and Rate now too."""
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, WEB])
    pipe.pipeline_linear_teams_raw = "ENG=o/r"
    _sync(pipe, _result(_fix(), _linear(), _review(), _rate(_pr(8), 8, forced=True),
                        _web_fix()))
    thirteen = _item("https://github.com/o/r/issues/13", label="#13")
    pipe.pipeline_result = _result(items=(thirteen,))
    assert pipe.pipeline_start_fix(thirteen) is None
    assert len(pipe.requested_work) == 6
    pipe.set_pipeline_root("o/r", False)
    assert (_keys(pipe), [t.id for t in pipe.queued_tasks]) == (["issues:o/web#3"],
                                                                 ["issues:o/web#3"])
    pipe.set_pipeline_root("o/r", True)
    assert _keys(pipe) == ["issues:o/web#3"]


def test_withdrawn_takes_every_ask_in_a_root_switched_off_whatever_the_result(pipe,
                                                                             monkeypatch):
    """Though it still owes them, and by hand or not; the others stay."""
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, WEB])
    effects = (_fix(), _review(), _web_fix())
    asks = [pipe.pipeline_work(e) for e in effects]
    asks.append(dataclasses.replace(pipe.pipeline_work(_fix(13)), by_hand=True))
    owing = _result(*effects, fixable=(ISSUE, "https://github.com/o/r/issues/13", WEB_ISSUE))
    for result in (owing, None):
        assert pipeline.withdrawn(asks, result, fix=True, fast_track=True, rate=True,
                                  off={"o/r"}) == [
            "issues:o/r#12", "review:o/r#7", "issues:o/r#13"]
        assert pipeline.withdrawn(asks, result, fix=True, fast_track=True, rate=True) == []


# MARK: - Effects to asks


def test_a_fix_effect_is_the_fix_of_that_one_issue(pipe):
    work = pipe.pipeline_work(_fix())
    assert work.key == "issues:o/r#12"
    assert (work.number, work.url, work.author, work.repo) == (12, ISSUE, "carol", "o/r")
    assert {k: work.config[k] for k in ("kind", "target", "specificIssue", "me", "pipeline")
            } == {"kind": "issues", "target": "specific", "specificIssue": "12",
                  "me": "alice", "pipeline": True}
    assert work.config["home"]["path"] == "/src/r"
    assert work.pipeline


def test_my_own_issue_has_no_author_to_ban(pipe):
    assert pipe.pipeline_work(_fix(author="Alice")).author == ""


def test_an_ask_judges_the_operators_own_by_ghs_account_as_the_sync_does(pipe):
    pipe.username_override = "bob"
    assert [pipe.pipeline_work(_fix(author=who)).author for who in ("alice", "bob")] == ["", "bob"]
    assert pipe.pipeline_work(_review()).config["me"] == "alice"


def test_a_linear_fix_carries_the_issue_and_never_a_github_key(pipe):
    work = pipe.pipeline_work(_linear())
    assert work.key == "issues:linear:ENG-12"
    assert (work.item, work.number) == (None, 0)
    assert work.config["linear"] == {"identifier": "ENG-12", "url": LINEAR,
                                     "text": "A thing\n\nIt breaks."}
    assert work.config["specificIssue"] == ""
    assert (work.author, work.repo) == ("", "o/r")
    assert work.label_among(1) == f"Issues · ENG-12 · {work.config['depth']}"


def test_a_fast_track_effect_is_a_review_of_my_pr(pipe):
    work = pipe.pipeline_work(_review())
    assert work.key == "review:o/r#7"
    assert {k: work.config[k] for k in ("kind", "target", "specificPR", "specificAuthor",
                                        "fastTrack", "depth")
            } == {"kind": "review", "target": "specific", "specificPR": "7",
                  "specificAuthor": "mine", "fastTrack": True, "depth": "deep"}
    assert work.pipeline


def test_a_fix_a_linear_fix_and_a_review_are_asked_at_their_roots_depth(pipe):
    """Deep unless set."""
    effects = (_fix(), _linear(), _review())
    assert [pipe.pipeline_work(e).config["depth"] for e in effects] == ["deep"] * 3
    pipe.set_pipeline_depth("O/R", "standard")
    pipe.set_pipeline_depth("x/y", "max")
    assert [pipe.pipeline_work(e).config["depth"] for e in effects] == ["standard"] * 3


def test_a_linear_fix_is_the_pipelines_work_whatever_its_flags(pipe):
    """The master switch pauses it (``Store.is_paused``), as ``isPipeline`` does on macOS."""
    cfg = {"kind": "issues", "linear": {"identifier": "ENG-12", "url": LINEAR, "text": ""}}
    work = autofix.RequestedWork(number=0, url=LINEAR, author="", config=cfg, repo="o/r")
    assert work.pipeline
    assert not autofix.RequestedWork(number=0, url=LINEAR, author="",
                                     config={"kind": "issues"}, repo="o/r").pipeline


def test_a_linear_fixs_queued_task_carries_the_issues_link(pipe):
    pipe._apply_pipeline_effects(_result(_linear()), time.time())
    [task] = pipe.queued_tasks
    assert (task.id, task.job.pr_url, task.job.pr_number, task.job.counter) == (
        "issues:linear:ENG-12", LINEAR, None, "pipeline")


def test_an_effect_in_no_root_is_no_ask(pipe, monkeypatch):
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, LAB])
    assert pipe.pipeline_work({**_fix(), "repo": "x/y"}) is None


def test_a_rating_on_a_gitlab_root_is_asked_in_it_by_glabs_login(pipe, monkeypatch):
    """The effect names the root by its slug, host first; the operator's own item there is
    glab's user's, whoever gh acts as."""
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, LAB])
    pipe._gitlab_me[LAB.host] = ("Carol", localrepos.glab_host_entry(LAB.host))
    lab = "gitlab.example.com/group/sub/r"
    work = pipe.pipeline_work(_rate(LAB_MR, 5, repo=lab))
    assert (work.key, work.repo, work.author, work.url, work.number) == (
        f"rate:{lab}!5", lab, "", LAB_MR, 5)
    assert pipe.pipeline_work(_rate(LAB_ISSUE, 5, repo=lab, author="alice")).author == "alice"


def test_a_linear_fix_and_the_github_issue_of_its_number_are_two_asks(pipe):
    pipe._apply_pipeline_effects(_result(_fix(12), _linear()), time.time())
    assert _keys(pipe) == ["issues:o/r#12", "issues:linear:ENG-12"]
    assert {t.id for t in pipe.queued_tasks} == {"issues:o/r#12", "issues:linear:ENG-12"}


# MARK: - Once per attempt


def test_an_effect_is_asked_for_once_per_attempt(pipe):
    now = time.time()
    pipe._apply_pipeline_effects(_result(_fix()), now)
    pipe._apply_pipeline_effects(_result(_fix()), now + 60)
    assert _keys(pipe) == ["issues:o/r#12"]
    stored = json.loads(app_settings().value(PIPELINE_ATTEMPTS, "", str))
    assert stored == {f"pipeline-fix:{ISSUE}": {"requestedAt": "fix",
                                                "lastDispatchedAt": now, "attempts": 1}}

    # Dispatched and over, still owed: retried once the backoff has passed, not sooner.
    pipe.requested_work = []
    pipe.queued_tasks = []
    pipe._apply_pipeline_effects(_result(_fix()), now + autofix.retry_delay(1) - 1)
    assert _keys(pipe) == []
    pipe._apply_pipeline_effects(_result(_fix()), now + autofix.retry_delay(1))
    assert _keys(pipe) == ["issues:o/r#12"]
    assert pipe._load_attempts(PIPELINE_ATTEMPTS)[f"pipeline-fix:{ISSUE}"].attempts == 2
    label = pipe.pipeline_work(_fix()).label_among(1)
    assert _feed("pipeline-fix") == [f"{label} queued", f"{label} queued (attempt 2)"]


def test_a_new_head_waits_out_the_re_request_cooldown(pipe):
    now = time.time()
    pipe._apply_pipeline_effects(_result(_review("abc")), now)
    pipe.requested_work = []
    pipe.queued_tasks = []
    pipe._apply_pipeline_effects(_result(_review("def")), now + 600)
    assert _keys(pipe) == []
    pipe._apply_pipeline_effects(_result(_review("def")),
                                 now + autofix.RE_REQUEST_COOLDOWN)
    assert _keys(pipe) == ["review:o/r#7"]
    label = pipe.pipeline_work(_review()).label_among(1)
    assert _feed("pipeline-review") == [f"{label} queued"] * 2


def test_a_cancelled_ask_is_asked_for_again_only_at_another_stamp(pipe):
    """Cancel concludes its record: a review comes back for a new head, a fix only by
    Start fix."""
    now = time.time()
    pipe._apply_pipeline_effects(_result(_fix(), _review("abc")), now)
    keys = ("issues:o/r#12", "review:o/r#7")
    labels = {t.id: t.job.label for t in pipe.queued_tasks}
    for key in keys:
        pipe.cancel_requested_work(key)
    assert (_keys(pipe), pipe.queued_tasks) == ([], [])
    assert _feed("queue-cancel") == [f"{labels[key]} — cancelled, not run" for key in keys]
    later = now + autofix.RETRY_MAX_BACKOFF
    for at in (later, later + 60):
        pipe._apply_pipeline_effects(_result(_fix(), _review("abc")), at)
        assert _keys(pipe) == []
    held = pipe.pipeline_answered(_result(_fix(), _review("abc"), items=(
        _item(), _item(PR, kind="pr", stage="fast-track"))))
    assert [i["hold"] for i in held["items"]] == [
        "its fix run reported back or was cancelled, so no sync asks for another: Start fix does",
        "its review at abc reported back or was cancelled, so no sync asks for another at that head"]
    pipe._apply_pipeline_effects(_result(_fix(), _review("def")), later)
    assert _keys(pipe) == ["review:o/r#7"]
    records = pipe._load_attempts(PIPELINE_ATTEMPTS)
    assert {k: (a.requested_at, a.attempts, a.concluded_at is None) for k, a in records.items()
            } == {f"pipeline-fix:{ISSUE}": ("fix", 1, False),
                  f"pipeline-review:{PR}": ("def", 1, True)}
    assert _start(pipe, _item()) is None
    assert _keys(pipe) == ["review:o/r#7", "issues:o/r#12"]
    pipe.cancel_requested_work("issues:o/r#12")
    pipe._apply_pipeline_effects(_result(_fix()), later + autofix.RETRY_MAX_BACKOFF)
    assert _keys(pipe) == ["review:o/r#7"]


def test_a_cancel_concludes_only_its_own_asks_record():
    now = time.time()
    other = "https://github.com/o/r/issues/13"
    attempts = {f"pipeline-fix:{ISSUE}": _attempt(), f"pipeline-fix:{other}": _attempt(),
                f"pipeline-review:{PR}": _attempt()}
    out = pipeline.cancelled(attempts, autofix.QUEUE_ISSUES_ACTION, ISSUE, now)
    assert {k: a.concluded_at for k, a in out.items()} == {
        f"pipeline-fix:{ISSUE}": now, f"pipeline-fix:{other}": None,
        f"pipeline-review:{PR}": None}
    assert pipeline.cancelled(out, autofix.QUEUE_REVIEW_ACTION, PR, now + 1)[
        f"pipeline-review:{PR}"].concluded_at == now + 1


def test_work_already_queued_is_not_asked_for_again(pipe):
    """So a row the operator re-ordered keeps its place."""
    now = time.time()
    pipe._apply_pipeline_effects(_result(_fix()), now)
    pipe._apply_pipeline_effects(_result(_fix()), now + autofix.RETRY_MAX_BACKOFF)
    assert _keys(pipe) == ["issues:o/r#12"]
    assert pipe._load_attempts(PIPELINE_ATTEMPTS)[f"pipeline-fix:{ISSUE}"].attempts == 1


def test_a_fix_running_under_a_linear_label_is_in_flight(pipe, monkeypatch):
    row = autofix.RunningAgent(pr_number=0, label="Auto · Issues · ENG-12 · quick",
                               kind="issues", tracked=True)
    monkeypatch.setattr(Store, "running_tasks", property(lambda self: [row]))
    pipe._apply_pipeline_effects(_result(_linear()), time.time())
    assert _keys(pipe) == []


def test_a_review_waits_while_an_agent_is_on_its_pr(pipe, monkeypatch):
    monkeypatch.setattr(Store, "_in_flight", lambda self, url: url == PR)
    pipe._apply_pipeline_effects(_result(_review()), time.time())
    assert _keys(pipe) == []
    assert pipe._load_attempts(PIPELINE_ATTEMPTS) == {}


def test_a_banned_authors_issue_is_not_asked_for(pipe):
    pipe._apply_pipeline_effects(_result(_fix(author="mallory")), time.time())
    assert _keys(pipe) == []


def test_the_ban_is_the_effects_author_not_the_items(pipe):
    """A part split off a banned author's issue is filed by the operator; its fix names
    the root's author."""
    child = _item(author="alice")
    pipe._apply_pipeline_effects(_result(_fix(author="mallory"), items=(child,)),
                                 time.time())
    assert _keys(pipe) == []
    pipe._apply_pipeline_effects(_result(_fix(author="carol"), items=(_item(author="mallory"),)),
                                 time.time())
    assert _keys(pipe) == ["issues:o/r#12"]


def test_start_fix_is_banned_by_who_wrote_the_parts_text_not_who_filed_it(pipe):
    pipe.banned_authors = [bans.BannedAuthor("mallory", "prompt injection")]
    assert pipe.pipeline_ban(_item(author="alice", splitFrom="mallory")) == (
        "@mallory is on the prompt-injection ban list")
    assert pipe.pipeline_ban(_item(author="mallory", splitFrom="alice")) is None


def test_a_pipeline_ask_refused_for_a_ban_names_no_sweep(pipe, rater, monkeypatch):
    """No sweep queues a Pipeline ask, so its refusal names none, in the feed or on
    "execute now"; a sweep's own fix of that issue still does."""
    _spawn_recorder(monkeypatch)
    _sync(pipe, _result(_fix(), _rate(), {**_linear(), "author": "Carol"}))
    monkeypatch.setattr("diplomat_app.bans.read",
                        lambda: [bans.BannedAuthor("carol", "prompt injection")])
    first, *rest = pipe.queued_tasks
    swept = dataclasses.replace(rest[0].job, counter=None, swept=True)
    assert Store.ban_refusal(swept).partition(" is banned ")[2] == (
        "(the ask is dropped, sweep again to re-queue it)")
    pipe._execute_queued_task(first)
    assert [pipe._run_queued_task(t, forced=False) for t in rest] == [autofix.VERDICT_BANNED] * 2
    assert pipe.error.partition(":")[0] == "Rating · #7"
    assert pipe.error.partition(" is banned ")[2] == "(the ask is dropped)."
    assert [line.partition(" - ")[0] for line in _feed("ban-skip")] == [
        "Rating · #7", "Issues · #12 · deep", "Issues · ENG-12 · deep"]
    assert [line.partition(" is banned ")[2] for line in _feed("ban-skip")] == [
        "(the ask is dropped)"] * 3
    assert pipe.requested_work == []


@pytest.mark.parametrize("kind, url, who", [
    (autofix.QUEUE_ISSUES_ACTION, ISSUE, "the issue's author"),
    (autofix.QUEUE_ISSUES_ACTION, LINEAR, "the issue's author"),
    (autofix.QUEUE_RATE_ACTION, ISSUE, "the issue's author"),
    (autofix.QUEUE_RATE_ACTION, LAB_ISSUE, "the issue's author"),
    (autofix.QUEUE_RATE_ACTION, LINEAR, "the issue's author"),
    (autofix.QUEUE_RATE_ACTION, PR, "the PR's author"),
    (autofix.QUEUE_RATE_ACTION, LAB_MR, "the PR's author"),
    (autofix.QUEUE_REVIEW_ACTION, PR, "the PR's author"),
])
def test_a_ban_refusal_names_the_author_of_the_item_the_job_works_on(kind, url, who):
    job = autofix.AgentJob(kind=kind, audit_action=kind, label="l", prompt="", pr_url=url,
                           author_login="carol")
    assert Store.refused_who(job) == who
    assert Store.ban_refusal(job).startswith(f"{who} is banned (")


def _unreadable_bans() -> None:
    bans.banned_path().parent.mkdir(parents=True, exist_ok=True)
    bans.banned_path().write_text("{", encoding="utf-8")


@pytest.mark.parametrize("text, unreadable", [
    (None, False), ("{}", False), ('{"banned": []}', False),
    ("{", True), ("[]", True), ('{"banned": {}}', True)])
def test_the_ban_list_is_unreadable_as_a_sync_reads_it(text, unreadable):
    if text is not None:
        bans.banned_path().parent.mkdir(parents=True, exist_ok=True)
        bans.banned_path().write_text(text, encoding="utf-8")
    assert bans.unreadable() is unreadable


def test_an_unreadable_ban_list_asks_for_nothing(pipe):
    """A sync reads it as banning everyone."""
    _unreadable_bans()
    pipe._apply_pipeline_effects(_result(_fix()), time.time())
    assert (_keys(pipe), pipe._load_attempts(PIPELINE_ATTEMPTS)) == ([], {})


def test_an_unreadable_ban_list_holds_each_pipeline_ask_and_every_item(pipe):
    unread = "The prompt-injection ban list could not be read"
    asked = autofix.QueuedTask("review:o/r#8", autofix.AgentJob(
        kind="review", audit_action="review", label="", prompt="",
        pr_url="https://github.com/o/r/pull/8", pr_number=8), 1)
    _sync(pipe, _result(_fix()))
    assert [t.id for t in pipe.drainable_tasks] == ["issues:o/r#12"]
    _unreadable_bans()
    pipe.refresh_activity()
    assert pipe.drainable_tasks == []
    assert (pipe.pipeline_ban_unread(), pipe.pipeline_ban(_item())) == (unread, unread)
    assert not pipe.is_held(asked)
    bans.banned_path().unlink()
    pipe.refresh_activity()
    assert [t.id for t in pipe.drainable_tasks] == ["issues:o/r#12"]
    assert (pipe.pipeline_ban_unread(), pipe.pipeline_ban(_item())) == (None, None)


@pytest.mark.parametrize("off, asked", [
    ("pipeline_fix", ["review:o/r#7"]),
    ("pipeline_fast_track", ["issues:o/r#12", "issues:linear:ENG-12"]),
])
def test_a_switch_off_by_the_time_its_sync_lands_asks_for_nothing(pipe, off, asked):
    setattr(pipe, off, False)
    pipe._apply_pipeline_effects(_result(_fix(), _linear(), _review()), time.time())
    assert _keys(pipe) == asked


def test_a_sync_landing_after_the_pipeline_went_off_asks_for_nothing(pipe):
    pipe.pipeline_enabled = False
    result = _result(_fix())
    _sync(pipe, result)
    assert pipe.pipeline_result == result
    assert _keys(pipe) == []


def test_records_are_kept_while_owed_and_age_out_after(pipe):
    now = time.time()
    old = now - autofix.RETRY_MAX_BACKOFF - 1
    owed = autofix.ReviewAttempt("fix", old, 5)
    fresh = autofix.ReviewAttempt("fix", now - 60, 1)
    pipe._save_attempts(PIPELINE_ATTEMPTS, {
        f"pipeline-fix:{ISSUE}": owed,
        "pipeline-fix:https://github.com/o/r/issues/99": autofix.ReviewAttempt("fix", old, 1),
        "pipeline-fix:https://github.com/o/r/issues/98": fresh,
    })
    # Owed but queued already, so in flight: its record is left as it was.
    pipe._request([pipe.pipeline_work(_fix())])
    pipe._apply_pipeline_effects(_result(_fix()), now)
    assert pipe._load_attempts(PIPELINE_ATTEMPTS) == {
        f"pipeline-fix:{ISSUE}": owed, "pipeline-fix:https://github.com/o/r/issues/98": fresh}


def test_a_record_is_kept_while_its_effect_is_owed_whatever_the_switches(pipe):
    """Owed is what the sync emitted: a fix the switch holds back, or one in a root
    gone, keeps its record, so turning the switch back on does not ask again at once."""
    now = time.time()
    old = now - autofix.RETRY_MAX_BACKOFF - 1
    held = autofix.ReviewAttempt("fix", old, 3)
    gone = autofix.ReviewAttempt("fix", old, 2)
    pipe._save_attempts(PIPELINE_ATTEMPTS, {f"pipeline-fix:{ISSUE}": held,
                                            "pipeline-fix:https://github.com/x/y/issues/1": gone})
    pipe.pipeline_fix = False
    pipe._apply_pipeline_effects(_result(_fix(), {**_fix(1), "repo": "x/y",
                                                  "url": "https://github.com/x/y/issues/1",
                                                  "key": "pipeline-fix:https://github.com/x/y/issues/1"}),
                                 now)
    assert pipe._load_attempts(PIPELINE_ATTEMPTS) == {
        f"pipeline-fix:{ISSUE}": held, "pipeline-fix:https://github.com/x/y/issues/1": gone}


@pytest.mark.parametrize("age", [60, autofix.RETRY_MAX_BACKOFF])
def test_a_record_concluded_while_a_sync_asks_stays_concluded(pipe, monkeypatch, age):
    """A run's retirement saves its record while the sync's pass builds a prompt, cooling
    down or past its backoff."""
    now = time.time()
    other = "https://github.com/o/r/issues/13"
    pipe._save_attempts(PIPELINE_ATTEMPTS, {
        f"pipeline-fix:{other}": autofix.ReviewAttempt("fix", now - age, 1)})
    request = pipe.request_one

    def concluding(work):
        pipe._save_attempts(PIPELINE_ATTEMPTS, pipeline.concluded(
            pipe._load_attempts(PIPELINE_ATTEMPTS), [_run(autofix.QUEUE_ISSUES_ACTION, other)],
            now))
        return request(work)

    monkeypatch.setattr(pipe, "request_one", concluding)
    pipe._apply_pipeline_effects(_result(_fix(), _fix(13)), now)
    assert _keys(pipe) == ["issues:o/r#12"]
    records = pipe._load_attempts(PIPELINE_ATTEMPTS)
    assert {k: (a.attempts, a.concluded_at) for k, a in records.items()} == {
        f"pipeline-fix:{ISSUE}": (1, None), f"pipeline-fix:{other}": (1, now)}


def test_an_ask_that_cannot_be_queued_is_an_attempt(pipe, monkeypatch):
    def broken(cfg):
        raise RuntimeError("diplomat-core build-prompt failed: no such kind")

    monkeypatch.setattr("diplomat_runtime.promptcore.build_prompt", broken)
    now = time.time()
    pipe._apply_pipeline_effects(_result(_fix()), now)
    pipe._apply_pipeline_effects(_result(_fix()), now + 60)
    assert _keys(pipe) == []
    label = pipe.pipeline_work(_fix()).label_among(1)
    assert _feed("pipeline-fix") == [
        f"{label} could not be queued: diplomat-core build-prompt failed: no such kind"]
    assert pipe._load_attempts(PIPELINE_ATTEMPTS)[f"pipeline-fix:{ISSUE}"].attempts == 1


# MARK: - Paused while off


def test_pipeline_asks_wait_while_the_pipeline_is_off(pipe):
    _sync(pipe, _result(_fix(), _review()))
    pipe._request([autofix.RequestedWork(
        number=13, url="https://github.com/o/r/pull/13", author="",
        config=review.ReviewConfig(specific_pr="13", me="alice", home=ROOT).prompt_payload(),
        repo="o/r")])
    jobs = {t.id: t.job.counter for t in pipe.queued_tasks}
    assert jobs == {"issues:o/r#12": "pipeline", "review:o/r#7": "pipeline",
                    "review:o/r#13": None}
    assert [t.id for t in pipe.drainable_tasks] == [t.id for t in pipe.queued_tasks]
    pipe.pipeline_enabled = False
    assert pipe.is_paused("pipeline")
    assert [t.id for t in pipe.drainable_tasks] == ["review:o/r#13"]


def test_a_refused_pipeline_ask_is_left_to_the_ask_list(pipe, monkeypatch):
    """Which re-offers it every poll, so the refusal stages no copy of its own."""
    _spawn_recorder(monkeypatch, finish=False)
    _sync(pipe, _result(_review()))
    _requeue(pipe)
    (task,) = pipe.queued_tasks
    monkeypatch.setattr(pipe, "_lowest_disk", lambda: diskfloor.Reading("/x", 1, 2))
    pipe._staged_queue = []
    assert pipe._run_queued_task(task, forced=False) == autofix.VERDICT_LOW_DISK
    assert (task.id, pipe._staged_queue) == ("review:o/r#7", [])


def test_switched_back_on_no_ask_starts_until_a_sync_begun_since_is_applied(pipe,
                                                                           monkeypatch):
    """The asks queued before may be stale; that sync withdraws the ones it no longer
    owes, and brings the poll that drains the rest forward."""
    _sync(pipe, _result(_fix(), _review()))
    pipe.pipeline_enabled = False
    pipe.pipeline_enabled = True
    assert (pipe.drainable_tasks, len(pipe.queued_tasks)) == ([], 2)
    polls = []
    monkeypatch.setattr(Store, "_bring_poll_forward", lambda self, load: polls.append(load))
    calls = []

    def tick(settings, started=None):
        calls.append(1)
        if len(calls) == 1:
            return _result(_fix(), at="2026-11-20T10:00:00Z")
        if len(calls) == 2:
            pipe.pipeline_enabled = False
            pipe.pipeline_enabled = True
        return _result(_fix())

    monkeypatch.setattr(pipeline, "tick", tick)
    # The last result answered again, then a sync begun before the switch went on.
    for _ in range(2):
        pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
        assert pipe.drainable_tasks == []
        assert sorted(_keys(pipe)) == ["issues:o/r#12", "review:o/r#7"]
    assert polls == []
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert [t.id for t in pipe.drainable_tasks] == ["issues:o/r#12"]
    assert len(polls) == 1
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert len(polls) == 1


def _requeue(st: Store) -> None:
    st._offer_requested_work()
    st.commit_queue()


def _free(st: Store) -> list[str]:
    return sorted(t.id for t in st.drainable_tasks)


def test_an_old_ask_starts_once_a_sync_begun_since_judged_its_item(pipe):
    """In a root it read whole, or by reading the item; an ask that sync queued may start."""
    _sync(pipe, _result(_fix(), _review()))
    pipe.pipeline_enabled = False
    pipe.pipeline_enabled = True
    fresh = _fix(40)
    _sync(pipe, _result(_fix(), _review(), fresh, unread=("o/r",)))
    assert sorted(_keys(pipe)) == ["issues:o/r#12", "issues:o/r#40", "review:o/r#7"]
    assert _free(pipe) == ["issues:o/r#40"]
    _sync(pipe, _result(_fix(), _review(), fresh, unread=("o/r",), read=(PR,)))
    assert _free(pipe) == ["issues:o/r#40", "review:o/r#7"]
    _sync(pipe, _result(_fix(), _review(), fresh))
    assert _free(pipe) == sorted(_keys(pipe))


def test_an_old_ask_withdrawn_then_queued_again_by_a_sync_since_may_start(pipe):
    _sync(pipe, _result(_fix()))
    pipe.pipeline_enabled = False
    pipe.pipeline_enabled = True
    pipe.pipeline_fix = False
    pipe.pipeline_fix = True
    pipe._save_attempts(PIPELINE_ATTEMPTS, {})
    _sync(pipe, _result(_fix(), unread=("o/r",)))
    assert _free(pipe) == ["issues:o/r#12"]


def test_an_ask_a_sync_begun_before_the_switch_queues_waits_too(pipe):
    pipe.pipeline_enabled = False
    pipe.pipeline_enabled = True
    pipe._apply_pipeline_sync({"result": _result(_fix()), "forced": {}, "started": 0,
                               "epoch": pipe._pipeline_epoch - 1})
    assert (_keys(pipe), _free(pipe)) == (["issues:o/r#12"], [])
    _sync(pipe, _result(_fix()))
    assert _free(pipe) == ["issues:o/r#12"]


def test_a_launch_starts_no_old_ask_until_a_sync_judged_its_item(pipe):
    _sync(pipe, _result(_fix(), _review()))
    again = Store()
    _requeue(again)
    assert again.pipeline_enabled and sorted(_keys(again)) == ["issues:o/r#12", "review:o/r#7"]
    assert _free(again) == []
    _sync(again, _result(_fix(), _review(), unread=("o/r",)))
    assert _free(again) == []
    _sync(again, _result(_fix(), _review()))
    assert _free(again) == ["issues:o/r#12", "review:o/r#7"]


@pytest.mark.parametrize("through_settings", [True, False])
def test_whose_issues_changed_holds_each_queued_unasked_fix_till_a_sync_since_judges_it(
        pipe, monkeypatch, through_settings):
    """One the new scope leaves out would start before that sync withdraws it. A Start fix
    and a review stay free."""
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: None)
    thirteen = _item("https://github.com/o/r/issues/13", label="#13")
    _sync(pipe, _result(_fix(), _fix(40), _review(), items=(thirteen,)))
    assert pipe.pipeline_start_fix(thirteen) is None
    assert _free(pipe) == ["issues:o/r#12", "issues:o/r#13", "issues:o/r#40", "review:o/r#7"]
    if through_settings:
        assert settingsbind.write(pipe, "pipelineFixScope", "contributors") == ""
    else:
        pipe.pipeline_fix_scope = "contributors"
    assert _free(pipe) == ["issues:o/r#13", "review:o/r#7"]
    _sync(pipe, _result(_fix(40), _review(), fixable=(thirteen["id"],)))
    assert _free(pipe) == sorted(_keys(pipe)) == [
        "issues:o/r#13", "issues:o/r#40", "review:o/r#7"]


def test_a_fix_a_sync_begun_before_whose_issues_changed_queues_waits_for_one_begun_since(
        pipe, monkeypatch):
    """The first may have taken the old scope in; the next withdraws what the new one
    leaves out."""
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: None)
    _sync(pipe, _result())

    def tick(settings, started=None):
        pipe.pipeline_fix_scope = "contributors"
        return _result(_fix(), _fix(40))

    monkeypatch.setattr(pipeline, "tick", tick)
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert (sorted(_keys(pipe)), _free(pipe)) == (["issues:o/r#12", "issues:o/r#40"], [])
    _sync(pipe, _result(_fix(40)))
    assert (_keys(pipe), _free(pipe)) == (["issues:o/r#40"], ["issues:o/r#40"])


def test_a_sync_begun_before_whose_issues_changed_withdraws_no_fix(pipe, monkeypatch):
    """It may have left out one the new scope takes in."""
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: None)
    _sync(pipe, _result(_fix(), _fix(40)))
    pipe.pipeline_fix_scope = "contributors"

    def tick(settings, started=None):
        pipe.pipeline_fix_scope = "all"
        return _result(_fix(40))

    monkeypatch.setattr(pipeline, "tick", tick)
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert (sorted(_keys(pipe)), _free(pipe)) == (["issues:o/r#12", "issues:o/r#40"], [])
    _sync(pipe, _result(_fix(), _fix(40)))
    assert _free(pipe) == ["issues:o/r#12", "issues:o/r#40"]


def test_whose_issues_set_to_the_scope_it_holds_cuts_nothing(pipe):
    _sync(pipe, _result(_fix()))
    epoch = pipe._pipeline_epoch
    pipe.pipeline_fix_scope = "all"
    pipe._apply_pipeline_effects(_result(_fix(40)), time.time())
    assert (pipe._pipeline_epoch, _free(pipe)) == (epoch, ["issues:o/r#12", "issues:o/r#40"])


def test_whose_issues_changed_frees_no_ask_held_stale(pipe):
    _sync(pipe, _result(_review()))
    pipe.pipeline_enabled = False
    pipe.pipeline_enabled = True
    pipe.pipeline_fix_scope = "mine"
    assert (_keys(pipe), _free(pipe)) == (["review:o/r#7"], [])


def test_a_sync_is_told_the_items_asks_and_attempt_records_are_held_for(pipe):
    """An ask queued or not yet spawned, and a record open or concluded."""
    _sync(pipe, _result(_fix(), _linear(), _review()))
    pipe._request([autofix.RequestedWork(
        number=13, url="https://github.com/o/r/pull/13", author="",
        config=review.ReviewConfig(specific_pr="13", me="alice", home=ROOT).prompt_payload(),
        repo="o/r")])
    assert pipe.pipeline_settings_payload()["queued"] == sorted([ISSUE, LINEAR, PR])
    pipe.requested_work = []
    fixing, ran = "https://github.com/o/r/issues/30", "https://github.com/o/r/issues/31"
    pipe._save_attempts(PIPELINE_ATTEMPTS, {f"pipeline-fix:{fixing}": _attempt(),
                                            f"pipeline-fix:{ran}": _attempt(concluded=200.0),
                                            f"pipeline-review:{PR}": _attempt()})
    assert pipe.pipeline_settings_payload()["queued"] == sorted([fixing, ran, PR])


# MARK: - The sync


def test_a_sync_reads_nothing_while_the_pipeline_is_off(pipe, monkeypatch):
    calls = []
    monkeypatch.setattr(pipeline, "tick", lambda settings, started=None: calls.append(settings) or {})
    pipe.pipeline_enabled = False
    pipe.run_pipeline_sync_async()
    assert pipe.wait_for_background() == []
    assert calls == []
    assert not pipe.pipeline_syncing


def test_a_sync_is_held_while_the_github_login_is_unknown(pipe, monkeypatch):
    calls = []
    monkeypatch.setattr(pipeline, "tick", lambda settings, started=None: calls.append(settings) or {})
    monkeypatch.setattr(Store, "fetch_me", lambda self: None)
    pipe.me = ""
    held = {"error": "GitHub login unknown — is `gh` installed and authenticated?", "forced": {}}
    assert pipe._pipeline_sync_once() == held
    pipe.username_override = "alice"
    assert pipe._pipeline_sync_once() == held
    assert calls == []


def test_only_a_github_root_holds_a_sync_on_an_unknown_login(pipe, monkeypatch):
    """glab's login is asked for first, and unknown holds nothing: the core reads who glab
    acts as itself."""
    calls, asked, logins = [], [], [RuntimeError("glab is not signed in"), "carol"]
    monkeypatch.setattr(pipeline, "tick",
                        lambda settings, started=None: calls.append(settings) or _result())
    monkeypatch.setattr(Store, "fetch_me", lambda self: None)

    def login(host=None):
        asked.append(host)
        answer = logins.pop(0)
        if isinstance(answer, Exception):
            raise answer
        return answer

    monkeypatch.setattr("diplomat_app.store.API.fetch_viewer_login", login)
    monkeypatch.setattr(review, "repo_roots", lambda: [LAB])
    pipe.me = ""
    assert "result" in pipe._pipeline_sync_once()
    assert "result" in pipe._pipeline_sync_once()
    assert [[r["me"] for r in s["roots"]] for s in calls] == [[""], ["carol"]]
    assert asked == [LAB.host, LAB.host]
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, LAB])
    assert pipe._pipeline_sync_once() == {
        "error": "GitHub login unknown — is `gh` installed and authenticated?", "forced": {}}
    assert len(calls) == 2


def test_a_sync_on_roots_not_all_resolved_is_handed_them_by_key(pipe, rater, monkeypatch):
    """A GitLab root's key is its host and slug: read whole, a rating there it owes no more
    is withdrawn."""
    lab = "gitlab.example.com/group/sub/r"
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, LAB])
    monkeypatch.setattr(review, "roots_complete", lambda: False)
    _sync(pipe, _result(_rate(LAB_ISSUE, 5, repo=lab)))
    assert _keys(pipe) == [f"rate:{lab}#5"]
    monkeypatch.setattr(pipeline, "tick", lambda settings, started=None: _result())
    plan = pipe._pipeline_sync_once()
    assert plan["handed"] == ["o/r", lab]
    pipe._apply_pipeline_sync(plan)
    assert _keys(pipe) == []


def test_a_failed_sync_keeps_the_last_result_and_the_forced_items(pipe, monkeypatch):
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: None)
    # Stamped when the sync asks: ran_since reads a result stamped before it began as not run.
    answers = [lambda: {"error": "gh: rate limited"}] * 2 + [lambda: _result(_fix())]
    handed = []

    def tick(settings, started=None):
        handed.append(settings["force"])
        return answers.pop(0)()

    monkeypatch.setattr(pipeline, "tick", tick)
    first = _result()
    pipe.pipeline_result = first
    pipe.pipeline_force_now("rate", [ISSUE])
    for _ in range(2):
        pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
        assert pipe.pipeline_result is first
        assert pipe.pipeline_error == "gh: rate limited"
        assert pipe.pipeline_forced("rate") == {ISSUE}
    # Asked again while the third sync ran: kept for the next one.
    plan = pipe._pipeline_sync_once()
    pipe.pipeline_force_now("rate", [PR])
    pipe._apply_pipeline_sync(plan)
    assert pipe.pipeline_result["effects"] == [_fix()]
    assert pipe.pipeline_error is None
    assert pipe.pipeline_forced("rate") == {PR}
    assert handed == [{"rate": [ISSUE], "fracture": [], "takeover": [], "revoke": []}] * 3
    assert _feed("pipeline-error") == ["gh: rate limited"]
    assert _feed("pipeline-recovered") == ["Pipeline syncing again"]
    assert _keys(pipe) == ["issues:o/r#12"]


def test_a_notice_is_logged_when_it_first_appears(pipe):
    first = {**_result(), "notices": ["Linear was not read: not signed in to Linear"]}
    _sync(pipe, first)
    _sync(pipe, dict(first))
    _sync(pipe, {**first, "notices": [
        "Linear was not read: not signed in to Linear", "o/r could not be read: gh: rate limited"]})
    assert _feed("pipeline-notice") == ["Linear was not read: not signed in to Linear",
                                        "o/r could not be read: gh: rate limited"]


def _event(at: str, item: str, kind: str, detail: str) -> dict:
    return {"at": at, "item": item, "kind": kind, "detail": detail}


def test_each_merge_and_split_is_logged_once(pipe):
    """Whatever the switches: the core made them. The log the core keeps repeats an
    event in every result after it, so only those past the previous result are new."""
    pipe.pipeline_fix = pipe.pipeline_fast_track = False
    old = _event("2026-11-20T09:00:00Z", PR, "merged", "merged 0000000 with --admin --squash")
    merged = _event("2026-11-20T10:00:00Z", PR, "merged", "merged abc1234 with --admin --squash")
    split = _event("2026-11-20T10:00:00Z", ISSUE, "fractured", "split into 2 parts")
    rated = _event("2026-11-20T10:00:00Z", ISSUE, "rated", "low risk, low complexity")
    items = (_item(), _item(PR, kind="pr", label="#7"))
    pipe.pipeline_result = {**_result(items=items), "events": [old]}
    first = {**_result(items=items), "events": [old, rated, merged, split]}
    _sync(pipe, first)
    _sync(pipe, dict(first))
    later = _event("2026-11-20T10:00:00Z", "https://github.com/o/r/pull/8", "merged", "merged")
    _sync(pipe, {**first, "events": [old, rated, merged, split, later]})
    assert _feed("pipeline-merge") == ["#7: merged abc1234 with --admin --squash",
                                       "https://github.com/o/r/pull/8: merged"]
    assert _feed("pipeline-fracture") == ["#12: split into 2 parts"]
    # One older than anything the previous result showed is not new, though that
    # result left it out.
    older = _event("2026-11-20T09:30:00Z", PR, "merged", "merged 1111111")
    _sync(pipe, {**first, "events": [older]})
    assert len(_feed("pipeline-merge")) == 2


def test_the_first_sync_is_told_apart_from_the_last_one_before_launch(pipe, monkeypatch):
    """A relaunch logs no merge the last launch saw: ``last.json`` is read before the
    first sync replaces it."""
    merged = _event("2026-11-20T10:00:00Z", PR, "merged", "merged abc1234")
    before = {**_result(), "events": [merged]}
    read = []
    monkeypatch.setattr(pipeline, "last", lambda: read.append(1) or before)
    monkeypatch.setattr(pipeline, "tick", lambda settings, started=None: dict(before))
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert read == [1]
    assert _feed("pipeline-merge") == []


def test_a_sync_asked_for_while_one_runs_follows_it(pipe, monkeypatch):
    import threading

    entered, gate = threading.Event(), threading.Event()
    handed = []

    def tick(settings, started=None):
        handed.append(settings["force"]["rate"])
        if len(handed) == 1:
            entered.set()
            gate.wait(10)
        return _result()

    monkeypatch.setattr(pipeline, "tick", tick)
    QApplication.instance() or QApplication([])
    pipe.run_pipeline_sync_async()
    assert entered.wait(10)
    pipe.pipeline_force_now("rate", [ISSUE])
    gate.set()
    _land(pipe)
    assert handed == [[], [ISSUE]]
    assert not pipe.pipeline_syncing


def _land(pipe, syncs: int = 2) -> None:
    """Wait out each sync and apply it, which starts the one asked for meanwhile."""
    for _ in range(syncs):
        assert pipe.wait_for_background() == []
        QApplication.processEvents()


def test_a_sync_asked_for_while_one_runs_waits_for_its_plan_to_be_applied(pipe,
                                                                          monkeypatch):
    """So it is handed none of the forces the first one took."""
    entered, gate = threading.Event(), threading.Event()
    handed = []

    def tick(settings, started=None):
        handed.append(settings["force"]["rate"])
        if len(handed) == 1:
            entered.set()
            gate.wait(10)
        return _result()

    monkeypatch.setattr(pipeline, "tick", tick)
    QApplication.instance() or QApplication([])
    pipe.pipeline_force_now("rate", [ISSUE])
    assert entered.wait(10)
    pipe.pipeline_force_now("rate", [PR])
    gate.set()
    assert pipe.wait_for_background() == []
    assert (handed, pipe.pipeline_syncing) == ([[ISSUE]], True)
    QApplication.processEvents()
    assert pipe.pipeline_syncing
    _land(pipe, 1)
    assert handed == [[ISSUE], [PR]]
    assert (pipe.pipeline_forced("rate"), pipe.pipeline_syncing) == (frozenset(), False)


def test_a_syncs_asks_are_assembled_off_the_qt_thread_and_only_those_it_queues(pipe,
                                                                              monkeypatch):
    """Each prompt is a ``diplomat-core`` subprocess. Synced again, all three are queued
    and mallory is banned."""
    on_qt = []
    build = promptcore.build_prompt
    monkeypatch.setattr(promptcore, "build_prompt", lambda cfg: on_qt.append(
        threading.current_thread() is threading.main_thread()) or build(cfg))
    monkeypatch.setattr(pipeline, "tick", lambda settings, started=None: _result(
        _fix(), _fix(13), _review(), _fix(14, author="mallory")))
    QApplication.instance() or QApplication([])
    for _ in range(2):
        pipe.run_pipeline_sync_async()
        _land(pipe, 1)
    assert (_keys(pipe), on_qt) == (
        ["issues:o/r#12", "issues:o/r#13", "review:o/r#7"], [False] * 3)


# MARK: - What the screen shows and starts


def test_badges_name_the_items_something_is_on(pipe, monkeypatch):
    linear_item = _item(LINEAR, source="linear", label="ENG-12")
    other = _item("https://github.com/o/r/issues/13", label="#13")
    running = _item("https://github.com/o/r/issues/14", label="#14")
    pr = _item(PR, kind="pr", label="#7")
    pipe.pipeline_result = _result(items=(_item(), linear_item, other, running, pr))
    pipe._apply_pipeline_effects(_result(_fix(), _linear()), time.time())
    rows = [autofix.RunningAgent(pr_number=7, label="Auto · Review · #7 · max",
                                 kind="review", tracked=True, item="o/r#7"),
            autofix.RunningAgent(pr_number=0, label="Auto · Issues · #14 · quick",
                                 kind="issues", tracked=True)]
    monkeypatch.setattr(Store, "running_tasks", property(lambda self: rows))
    assert pipe.pipeline_badges() == {ISSUE: "queued", LINEAR: "queued",
                                      running["id"]: "agent", PR: "agent"}


def _lab_card(url: str, kind: str, label: str) -> dict:
    return _item(url, source="gitlab", kind=kind, label=label,
                 repo="gitlab.example.com/group/sub/r")


@pytest.mark.parametrize("kind, url, badged", [
    ("issues", LAB_ISSUE, LAB_ISSUE), ("review", LAB_MR, LAB_MR),
    ("conflicts", LAB_MR, LAB_MR), ("rate", LAB_ISSUE, LAB_ISSUE)])
def test_a_gitlab_issue_and_merge_request_of_one_number_are_badged_apart(pipe, monkeypatch,
                                                                         kind, url, badged):
    """An agent's or a queued task's item key names both: a fix, or a rating keyed by it, is
    the issue's, anything else the merge request's."""
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, LAB])
    pipe.pipeline_result = _result(items=(_lab_card(LAB_ISSUE, "issue", "r#5"),
                                          _lab_card(LAB_MR, "pr", "r!5")))
    item = "gitlab.example.com/group/sub/r#5"
    task = autofix.QueuedTask(id=autofix.queue_key(kind, item), attempt=1, job=autofix.AgentJob(
        kind=kind, audit_action=kind, label="x", prompt="", pr_url=url))
    pipe.queued_tasks = [task]
    assert pipe.pipeline_badges() == {badged: "queued"}
    pipe.queued_tasks = [dataclasses.replace(task, job=dataclasses.replace(task.job,
                                                                           pr_url=None))]
    assert pipe.pipeline_badges() == {badged: "queued"}
    if kind == "rate":
        return
    pipe.queued_tasks = []
    row = autofix.RunningAgent(pr_number=5, label="x", kind=kind, tracked=True, item=item)
    monkeypatch.setattr(Store, "running_tasks", property(lambda self: [row]))
    assert pipe.pipeline_badges() == {badged: "agent"}


def test_a_released_agent_is_on_no_item(pipe, monkeypatch):
    """Typed into again it resolves running, though its run ended."""
    from diplomat_runtime import agentstate

    pipe.pipeline_result = _result(items=(_item(PR, kind="pr", label="#7"),))
    heir = agentstate.RunRecord(run_id="untracked:o/r#7", dispatched_at=0.0, pr_number=7,
                                pr_url=PR, untracked=True, released=True)
    rows = [(heir, SimpleNamespace(state="running", reason=""))]
    monkeypatch.setattr(pipe, "_agent_tick", lambda: SimpleNamespace(rows=rows))
    assert pipe.pipeline_badges() == {}
    rows[0] = (dataclasses.replace(heir, released=False), rows[0][1])
    assert pipe.pipeline_badges() == {PR: "agent"}


def _start(pipe, item: dict) -> str | None:
    pipe.pipeline_result = pipe.pipeline_result or _result(items=(item,))
    return pipe.pipeline_start_fix(item)


def test_start_fix_queues_the_candidates_fix_past_its_record(pipe):
    """With the fix switch off the sync owes no effect: the item alone names the fix.
    A record that is cooling down, or concluded, does not stop it."""
    pipe.pipeline_fix = False
    now = time.time()
    pipe._save_attempts(PIPELINE_ATTEMPTS, {f"pipeline-fix:{ISSUE}": autofix.ReviewAttempt(
        "fix", now - 60, 2, concluded_at=now - 30)})
    item = _item(author="carol")
    assert _start(pipe, item) is None
    [task] = pipe.queued_tasks
    assert (task.id, task.job.kind, task.job.prompt, task.job.counter,
            task.job.author_login) == ("issues:o/r#12", "issues", "PROMPT:issues:12",
                                       "pipeline", "carol")
    record = pipe._load_attempts(PIPELINE_ATTEMPTS)[f"pipeline-fix:{ISSUE}"]
    assert (record.requested_at, record.attempts, record.concluded_at) == ("fix", 3, None)
    assert record.last_dispatched_at >= now
    label = pipe.pipeline_work(_fix()).label_among(1)
    assert _feed("pipeline-fix") == [f"{label} queued from the Pipeline screen"]
    assert pipe.pipeline_badges() == {ISSUE: "queued"}
    assert [w.by_hand for w in pipe.requested_work] == [True]
    assert _start(pipe, item) == "Its fix is already queued"


def test_start_fix_says_why_it_queued_nothing(pipe, monkeypatch):
    linear = _item(LINEAR, source="linear", label="ENG-12")
    held = _item(LINEAR.replace("ENG-12", "OPS-7"), source="linear", label="OPS-7",
                 hold="Linear team OPS has no root to fix it in")
    elsewhere = _item("https://github.com/x/y/issues/12", repo="x/y")
    pipe.pipeline_result = _result(items=(_item(), linear, held, elsewhere))
    pipe.pipeline_enabled = False
    assert pipe.pipeline_start_fix(_item()) == "The pipeline is off"
    pipe.pipeline_enabled = True
    assert pipe.pipeline_start_fix(linear) == ("Diplomat has this Linear issue's text only "
                                               "while Open fix PRs is on and Whose issues "
                                               "takes it in")
    assert pipe.pipeline_start_fix(held) == "Linear team OPS has no root to fix it in"
    assert pipe.pipeline_start_fix(elsewhere) == (
        "x/y is no GitHub repo root here, so there is nowhere to fix it")
    row = autofix.RunningAgent(pr_number=0, label="Auto · Issues · #12 · quick",
                               kind="issues", tracked=True)
    monkeypatch.setattr(Store, "running_tasks", property(lambda self: [row]))
    assert pipe.pipeline_start_fix(_item()) == "An agent is already fixing it"
    assert pipe.queued_tasks == []
    assert _feed("pipeline-fix") == []


def test_start_fix_goes_by_the_last_sync_not_the_card_it_was_pressed_on(pipe):
    """The card was drawn from an older result: the issue has since been assigned to
    someone else, been rated past the fast track, or gone."""
    card = _item()
    pipe.pipeline_result = _result(items=(_item(writable=False, assignees=["bob"]),))
    assert pipe.pipeline_start_fix(card) == "It is assigned to someone else"
    pipe.pipeline_result = _result(items=(_item(stage="human", lane="human"),))
    assert pipe.pipeline_start_fix(card) == "The last sync found it no fix candidate"
    pipe.pipeline_result = _result()
    assert pipe.pipeline_start_fix(card) == "The last sync found it no fix candidate"
    assert pipe.queued_tasks == []


def test_start_fix_asks_under_the_author_the_sync_named(pipe):
    """The emitted effect's author, a split part's root author, is its ban dimension."""
    child = _item(author="alice")
    pipe.pipeline_result = _result(_fix(author="mallory"), items=(child,))
    assert pipe.pipeline_start_fix(child) is None
    assert [w.author for w in pipe.requested_work] == ["mallory"]


def test_start_fix_refuses_a_held_part_and_asks_one_it_emitted_nothing_for_as_its_roots(pipe):
    """A part split off mallory's issue, filed by the operator."""
    held = _item(author="alice", splitFrom="mallory",
                 hold="split from an issue of @mallory, who is on the prompt-injection ban list")
    pipe.pipeline_result = _result(items=(held,))
    assert pipe.pipeline_fix_effect(held) is None
    assert pipe.pipeline_start_fix(held) == held["hold"]
    assert pipe.queued_tasks == []
    unheld = {**held, "hold": None}
    pipe.pipeline_result = _result(items=(unheld,))
    assert pipe.pipeline_start_fix(unheld) is None
    assert [w.author for w in pipe.requested_work] == ["mallory"]


def test_start_fix_of_a_linear_issue_queues_its_synced_text(pipe):
    linear = _item(LINEAR, source="linear", label="ENG-12")
    pipe.pipeline_result = _result(_linear(), items=(linear,))
    assert pipe.pipeline_start_fix(linear) is None
    assert [t.id for t in pipe.queued_tasks] == ["issues:linear:ENG-12"]
    assert pipe.pipeline_badges() == {LINEAR: "queued"}


def test_a_pipeline_run_dates_its_record_when_it_spawns_and_concludes_it_when_it_reports(
        pipe, monkeypatch):
    """Twin of ``pipelineSpawned`` and ``pipelineConcluded``: the backoff runs from the
    spawn, not the wait in the queue; a run whose agent said its turn was over answered
    the effect, so no later sync asks again, past the whole backoff ladder."""
    from diplomat_runtime import agentregistry

    calls = _spawn_recorder(monkeypatch)
    asked = time.time() - 600
    pipe._apply_pipeline_effects(_result(_fix()), asked)
    [task] = pipe.queued_tasks
    pipe._execute_queued_task(task)
    assert len(calls) == 1
    record = pipe._load_attempts(PIPELINE_ATTEMPTS)[f"pipeline-fix:{ISSUE}"]
    assert record.last_dispatched_at > asked + 500

    (run,) = agentregistry.load()
    assert (run.kind, run.pr_url) == ("issues", ISSUE)
    fake_probes(monkeypatch, activity={run.run_id: ("idle", time.time() - 5)})
    pipe._settle_agents()
    assert agentregistry.load() == [], "the run must retire, or this pins nothing"
    record = pipe._load_attempts(PIPELINE_ATTEMPTS)[f"pipeline-fix:{ISSUE}"]
    assert record.concluded_at is not None

    pipe.requested_work = []
    pipe.queued_tasks = []
    pipe._apply_pipeline_effects(_result(_fix()), time.time() + 4 * 3600)
    assert _keys(pipe) == []


def _renamed() -> dict:
    """A fix in a root GitHub answers by its new name, which only the url carries."""
    url = "https://github.com/o/renamed/issues/12"
    return {**_fix(), "url": url, "key": f"pipeline-fix:{url}"}


def test_a_renamed_roots_fix_runs_on_its_effects_link(pipe, monkeypatch):
    """Its spawn, its report, the screen's badges and Start fix find it by that link."""
    from diplomat_runtime import agentregistry

    fix = _renamed()
    calls = _spawn_recorder(monkeypatch)
    asked = time.time() - 600
    pipe.pipeline_result = _result(fix, items=(_item(fix["url"]),))
    pipe._apply_pipeline_effects(pipe.pipeline_result, asked)
    [task] = pipe.queued_tasks
    assert task.job.pr_url == fix["url"]
    assert pipe.pipeline_badges() == {fix["url"]: "queued"}
    pipe._execute_queued_task(task)
    assert len(calls) == 1
    assert pipe._load_attempts(PIPELINE_ATTEMPTS)[fix["key"]].last_dispatched_at > asked + 500
    (run,) = agentregistry.load()
    row = autofix.RunningAgent(pr_number=0, label="Auto · Issues · #12 · quick", kind="issues",
                               tracked=True, item=item_key_from_url(run.pr_url))
    with monkeypatch.context() as m:
        m.setattr(Store, "running_tasks", property(lambda self: [row]))
        assert pipe.pipeline_badges() == {fix["url"]: "agent"}
        assert _start(pipe, _item(fix["url"])) == "An agent is already fixing it"
    fake_probes(monkeypatch, activity={run.run_id: ("idle", time.time() - 5)})
    pipe._settle_agents()
    assert agentregistry.load() == [], "the run must retire, or this pins nothing"
    assert pipe._load_attempts(PIPELINE_ATTEMPTS)[fix["key"]].concluded_at is not None


def test_a_renamed_roots_cancelled_fix_is_not_asked_for_again(pipe):
    fix = _renamed()
    now = time.time()
    pipe._apply_pipeline_effects(_result(fix), now)
    pipe.cancel_requested_work(_keys(pipe)[0])
    pipe._apply_pipeline_effects(_result(fix), now + autofix.RETRY_MAX_BACKOFF)
    assert _keys(pipe) == []


def test_a_run_that_did_not_report_leaves_its_record_open(pipe, monkeypatch):
    from diplomat_runtime import agentregistry

    calls = _spawn_recorder(monkeypatch)
    pipe._apply_pipeline_effects(_result(_fix()), time.time())
    pipe._execute_queued_task(pipe.queued_tasks[0])
    with open(calls[0]["done"], "w") as fh:
        fh.write("0")
    fake_probes(monkeypatch)
    pipe._settle_agents()
    assert agentregistry.load() == []
    assert pipe._load_attempts(PIPELINE_ATTEMPTS)[f"pipeline-fix:{ISSUE}"].concluded_at is None


def test_a_pipeline_identity_names_an_item_across_its_links():
    """A GitLab merge request by ``!``: GitLab numbers them apart from issues."""
    assert [pipeline.identity(u) for u in (
        ISSUE, "https://github.com/O/R/issues/12#issuecomment-1", LINEAR,
        "https://linear.app/acme/issue/ENG-12", "https://linear.app/acme/project/x",
        "not a link", LAB_ISSUE, LAB_MR,
        "https://GitLab.example.com/Group/Sub/R/-/merge_requests/5/diffs",
        "https://gitlab.example.com/group/sub/r/-/issues/5",
        "https://gitlab.example.com/group/sub/r/-/issues/5?from=/-/merge_requests/9",
        "https://gitlab.com/g/p/-/issues/3?next=gitlab.com/g/p/-/merge_requests/3")] == [
        "o/r#12", "o/r#12", "linear:ENG-12", "linear:ENG-12",
        "https://linear.app/acme/project/x", "not a link", "gitlab.example.com/group/sub/r#5",
        "gitlab.example.com/group/sub/r!5", "gitlab.example.com/group/sub/r!5",
        "gitlab.example.com/group/sub/r#5", "gitlab.example.com/group/sub/r#5",
        "gitlab.com/g/p#3"]


def test_a_record_of_a_merge_request_in_a_root_read_in_part_is_kept():
    """Its root is read off its ``!`` identity, as an issue's is off its ``#``."""
    lapsed = autofix.ReviewAttempt("abc", 0.0, 1)
    attempts = {f"pipeline-review:{LAB_MR}": lapsed, f"pipeline-fix:{LAB_ISSUE}": lapsed,
                f"pipeline-review:{PR}": lapsed}
    kept = pipeline.retained(attempts, _result(unread=("gitlab.example.com/group/sub/r",)),
                             time.time(), [])
    assert sorted(kept) == [f"pipeline-fix:{LAB_ISSUE}", f"pipeline-review:{LAB_MR}"]


# MARK: - The core's answer


def test_the_sync_setting_defaults_to_sync_secs_in_whole_minutes(monkeypatch):
    for asked, minutes in [(300, 5), (150, 2), (5, 1), (float("inf"), 5), (10**9, 120)]:
        monkeypatch.setattr(pipeline, "tunables",
                            lambda asked=asked: {"syncSecs": asked, "minSyncSecs": 60})
        assert pipeline.default_sync_minutes() == minutes


def test_the_sync_period_is_its_setting_unless_the_override_is_set(monkeypatch):
    monkeypatch.setattr(pipeline, "tunables", lambda: {"syncSecs": 300, "minSyncSecs": 60})
    monkeypatch.delenv(pipeline.SECS_ENV, raising=False)
    assert [pipeline.sync_secs(m) for m in (1, 20, 120)] == [60.0, 1200.0, 7200.0]
    monkeypatch.setenv(pipeline.SECS_ENV, "90")
    assert pipeline.sync_secs(20) == 90.0


@pytest.mark.parametrize("env, held", [
    ("120", 120.0), ("90.5", 90.5), ("1e3", 1000.0), ("5", 60.0), ("999999", 86400.0),
    # Not a finite decimal number: the setting's period.
    ("inf", 300.0), ("nan", 300.0), ("1e999", 300.0), (" 120", 300.0), ("1_000", 300.0),
    ("", 300.0), ("soon", 300.0),
])
def test_the_sync_period_follows_its_environment_override(monkeypatch, env, held):
    """Twin of ``Store.pipelineSyncInterval``: ``Double(_:)`` takes neither spaces nor
    underscores, which ``float`` would."""
    monkeypatch.setattr(pipeline, "tunables", lambda: {"syncSecs": 300, "minSyncSecs": 60})
    monkeypatch.setenv(pipeline.SECS_ENV, env)
    assert pipeline.sync_secs(5) == held


def test_a_syncs_deadline_grows_with_what_it_may_do(monkeypatch):
    monkeypatch.setattr(pipeline, "tunables",
                        lambda: {"rater": {"asks": 4, "timeoutSecs": 300}})
    # 4 rating asks and the 2 forced, 16 gh calls of 65 each and no claude call: a queued
    # job makes that; a fracture and the forced one, 2 claude calls at 300 + 5 + 16 gh
    # calls, and 6 parts of 5 gh calls each; 2 roots of 233 gh calls (below); Linear's
    # 300, its 3 re-reads of 30 and the login's refresh; the lookups and the margin.
    assert pipeline.tick_timeout({
        "roots": [{}, {}], "linearTeams": [{}],
        "force": {"rate": ["a", "b"], "fracture": ["c"]}}) == (
            6 * 1040 + 2 * 1345 + 2 * 1950 + 2 * 15145 + 300 + 4 * 30 + 40)
    assert pipeline.tick_timeout({}) == 4 * 1040 + 1345 + 1950 + 15145 + 40
    # The asks are read from the rater's own setting.
    monkeypatch.setattr(pipeline, "tunables",
                        lambda: {"rater": {"asks": 1, "timeoutSecs": 300}})
    assert pipeline.tick_timeout({}) == 1040 + 1345 + 1950 + 15145 + 40
    # A gh call for each item an ask is held for.
    assert pipeline.tick_timeout({"queued": ["a", "b"]}) == pipeline.tick_timeout({}) + 2 * 65
    # Twice a re-read and two label writes for each takeover or revoke asked.
    assert pipeline.tick_timeout({"force": {"takeover": ["a", "b"], "revoke": ["c"]}}) == (
        pipeline.tick_timeout({}) + 3 * 6 * 65)


def test_a_syncs_deadline_holds_the_labels_a_mirror_writes():
    """``labels.mirrorPerSync`` kept ratings past those answered, each a re-read and, for
    each of its two labels, a create, an add and two removals."""
    assert pipeline.tunables()["labels"]["mirrorPerSync"] == 10
    for mirror in ("mirrorGitHub", "mirrorLinear", "mirrorGitLab"):
        assert pipeline.tick_timeout({mirror: True}) == pipeline.tick_timeout({}) + 10 * 9 * 65
    assert pipeline.tick_timeout({"mirrorGitHub": True, "mirrorLinear": True,
                                  "mirrorGitLab": True}) == (
        pipeline.tick_timeout({}) + 10 * 9 * 65)
    assert pipeline.tick_timeout({"mirrorGitHub": False, "mirrorLinear": False,
                                  "mirrorGitLab": False}) == pipeline.tick_timeout({})


def test_a_syncs_deadline_holds_the_prs_it_puts_on_the_fast_track():
    """``labels.fastTrackPerSync`` PRs, each read again and labelled as a takeover is."""
    assert pipeline.tunables()["labels"]["fastTrackPerSync"] == 10
    assert pipeline.tick_timeout({"fastTrack": True}) == pipeline.tick_timeout({}) + 10 * 6 * 65
    assert pipeline.tick_timeout({"fastTrack": False}) == pipeline.tick_timeout({})


def test_a_syncs_deadline_fits_a_capped_roots_whole_read():
    """A root read whole at ``githubMaxItems`` open issues and as many open PRs, every page
    cut to ``githubPage.least`` by timeouts: 300 / 3 pages of each, the first two in one
    ``Repo`` call, the halvings that cut them (100 issues to 3 in five, 12 PRs in two),
    and 3 merges of 9 calls: two reads before ``gh pr merge`` and one after, three compares
    and two trees."""
    t = pipeline.tunables()
    assert (t["githubMaxItems"], t["githubPage"]) == (300, {"issues": 100, "prs": 12, "least": 3})
    per_root = pipeline.tick_timeout({"roots": [{}, {}]}) - pipeline.tick_timeout({"roots": [{}]})
    assert per_root == (2 * 100 - 1 + 5 + 2 + 3 * 9) * 65


def test_a_syncs_deadline_is_a_day_at_most(monkeypatch):
    monkeypatch.setattr(pipeline, "tunables",
                        lambda: {"githubMaxItems": 10**6, "githubPage": {"least": 0}})
    assert pipeline.tick_timeout({"roots": [{}]}) == pipeline.MAX_SYNC_SECS


def test_the_linear_teams_line_is_read_entry_by_entry():
    assert pipeline.parse_linear_teams(
        " eng=o/r ,\nOPS = o/other.js;ENG=o/elsewhere; nope ,= o/r, A=b") == (
        [{"key": "ENG", "repo": "o/r"}, {"key": "OPS", "repo": "o/other.js"}],
        ["nope", "= o/r", "A=b"])
    assert pipeline.parse_linear_teams("") == ([], [])


def test_a_linear_team_is_ascii_and_trimmed_of_ascii_space_only():
    """``PipelineSettings.LinearTeam.parse``'s rule, pinned to it in test_pipeline_teams_parity.py."""
    assert pipeline.parse_linear_teams("\u00a0ENG=o/r, x=o/\u00f1, \u00c4=o/r, ok=o/r\r") == (
        [{"key": "OK", "repo": "o/r"}], ["\u00a0ENG=o/r", "x=o/\u00f1", "\u00c4=o/r"])


def _fake_core(tmp_path, monkeypatch, answer: str, status: int = 0):
    (tmp_path / "answer").write_text(answer)
    core = tmp_path / "diplomat-core"
    core.write_text(f"#!/bin/sh\nprintf '%s' \"$*\" > {tmp_path}/argv\n"
                    f"cat > {tmp_path}/stdin\ncat {tmp_path}/answer\n"
                    f"echo 'it failed' >&2\nexit {status}\n")
    core.chmod(0o755)
    monkeypatch.setenv("DIPLOMAT_CORE_BIN", str(core))


def test_a_sync_hands_the_core_its_settings_and_reads_back_its_result(tmp_path,
                                                                      monkeypatch):
    answer = {**_result(_fix(), items=(_item(),)), "notices": ["Linear: not signed in"],
              "graph": {"nodes": [{"id": ISSUE, "column": 0, "row": 0}], "edges": []}}
    _fake_core(tmp_path, monkeypatch, json.dumps(answer))
    settings = {"roots": [], "linearTeams": [], "rate": True, "fix": False,
                "fastTrack": False, "merge": False, "fracture": False,
                "force": {"rate": [], "fracture": []}}
    assert pipeline.tick(settings) == answer
    assert (tmp_path / "argv").read_text() == "pipeline-tick"
    assert json.loads((tmp_path / "stdin").read_text()) == settings
    assert pipeline.last() == answer
    assert (tmp_path / "argv").read_text() == "pipeline-last"


@pytest.mark.parametrize("answer, status, error", [
    ("{}", 1, "diplomat-core pipeline-tick failed: it failed"),
    ('{"items": "no"}', 0, "diplomat-core pipeline-tick answered something that is not a "
                           "sync"),
    ("not json", 0, "Expecting value: line 1 column 1 (char 0)"),
])
def test_a_core_that_cannot_answer_is_an_error_never_a_raise(tmp_path, monkeypatch,
                                                             answer, status, error):
    _fake_core(tmp_path, monkeypatch, answer, status)
    assert pipeline.tick({}) == {"error": error}


def test_a_core_past_its_deadline_is_an_error_at_once(tmp_path, monkeypatch):
    """Whatever it started still holding its output open."""
    core = tmp_path / "diplomat-core"
    core.write_text("#!/bin/sh\nsleep 30 &\nsleep 30\n")
    core.chmod(0o755)
    monkeypatch.setenv("DIPLOMAT_CORE_BIN", str(core))
    monkeypatch.setattr(pipeline, "tick_timeout", lambda settings: 1)
    began = time.monotonic()
    assert pipeline.tick({}) == {"error": "diplomat-core pipeline-tick did not answer "
                                          "within 1s"}
    assert time.monotonic() - began < 10


def _script_core(tmp_path, monkeypatch, body: str) -> None:
    core = tmp_path / "diplomat-core"
    core.write_text(f"#!/bin/sh\n{body}\n")
    core.chmod(0o755)
    monkeypatch.setenv("DIPLOMAT_CORE_BIN", str(core))


def test_each_line_of_the_core_is_handed_over_as_it_comes(tmp_path, monkeypatch):
    """The core prints its second line only once its first was handed over."""
    gate = tmp_path / "gate"
    _script_core(tmp_path, monkeypatch,
                 f"echo first\nwhile [ ! -e {gate} ]; do sleep 0.05; done\necho second")
    lines = []
    out = promptcore.cli(["x"], timeout=10, line=lambda text: (lines.append(text), gate.touch()))
    assert lines == ["first\n", "second\n"]
    assert out == "first\nsecond\n"


def test_a_long_answer_reaches_the_line_hook_whole(tmp_path, monkeypatch):
    """communicate() takes none of stdout from the hook."""
    _script_core(tmp_path, monkeypatch, "seq 1 50000")
    lines = []
    out = promptcore.cli(["x"], timeout=20, line=lines.append)
    whole = "".join(f"{n}\n" for n in range(1, 50001))
    assert out == whole
    assert "".join(lines) == whole


@pytest.mark.skipif(not hasattr(locale, "getencoding"),
                    reason="3.10's subprocess asks C for the locale's encoding")
@pytest.mark.parametrize("ask", [
    lambda: promptcore.cli(["x"]),
    lambda: promptcore.cli(["x"], line=lambda text: None),
    lambda: promptcore.build_prompt({}),
    promptcore.opencode_session_model,
])
def test_the_core_is_read_as_utf8_under_any_locale(tmp_path, monkeypatch, ask):
    """The core prints UTF-8 whatever the locale; this text does not decode as EUC-JP."""
    _script_core(tmp_path, monkeypatch, "printf 'zażółć — ready'")
    monkeypatch.setattr(locale, "getencoding", lambda: "euc_jp")
    assert ask() == "zażółć — ready"


def test_a_core_past_its_deadline_is_killed_while_its_lines_are_read(tmp_path, monkeypatch):
    _script_core(tmp_path, monkeypatch, "echo first\nsleep 30")
    lines, procs = [], []
    began = time.monotonic()
    with pytest.raises(RuntimeError, match="^diplomat-core x did not answer within 1s$"):
        promptcore.cli(["x"], timeout=1, started=procs.append, line=lines.append)
    assert time.monotonic() - began < 10
    assert lines == ["first\n"]
    assert procs[0].returncode == -signal.SIGKILL


@pytest.mark.parametrize("call, answer, status, expected", [
    ("linear_login", {"ok": True, "user": "Ada", "organization": "Ours"}, 0,
     ({"user": "Ada", "organization": "Ours"}, "")),
    ("linear_login", {"ok": False, "error": "Linear sign-in was cancelled"}, 0,
     (None, "Linear sign-in was cancelled")),
    ("linear_login", {"ok": False}, 0, (None, "Linear sign-in did not say why it failed")),
    ("linear_login", '["ok"]', 0,
     (None, "diplomat-core linear-login answered something that is not an answer")),
    ("linear_login", "{}", 3, (None, "diplomat-core linear-login failed: it failed")),
    ("linear_logout", {"ok": True, "warning": None}, 0, (True, "")),
    ("linear_logout", {"ok": True, "warning": "Linear answered HTTP 500 to the revocation"},
     0, (True, "Linear answered HTTP 500 to the revocation")),
    ("linear_logout", {"ok": False, "error": "it could not be removed"}, 0,
     (False, "it could not be removed")),
    ("linear_logout", "not json", 0,
     (False, "diplomat-core linear-logout answered something that is not an answer")),
    ("linear_logout", "{}", 1, (False, "diplomat-core linear-logout failed: it failed")),
    ("linear_whoami", {"user": "Ada", "organization": "Ours", "method": "key"}, 0,
     {"user": "Ada", "organization": "Ours", "method": "key"}),
    ("linear_whoami", {"user": "", "organization": ""}, 0,
     {"user": "", "organization": "", "method": ""}),
    ("linear_whoami", {}, 0, None),
    ("linear_whoami", '{"user": "Ada"}', 1, None),
])
def test_the_linear_login_calls_answer_what_the_core_said(tmp_path, monkeypatch, call,
                                                          answer, status, expected):
    _fake_core(tmp_path, monkeypatch,
               answer if isinstance(answer, str) else json.dumps(answer), status)
    assert getattr(pipeline, call)() == expected
    assert (tmp_path / "argv").read_text() == call.replace("_", "-")


@pytest.mark.parametrize("answer, status, expected", [
    ({"ok": True, "user": "Ada", "organization": "Ours"}, 0,
     ({"user": "Ada", "organization": "Ours"}, "")),
    ({"ok": False, "error": "No Linear API key was given"}, 0,
     (None, "No Linear API key was given")),
    ("{}", 1, (None, "diplomat-core linear-login-key failed: it failed")),
])
def test_a_key_reaches_the_core_on_its_stdin_alone(tmp_path, monkeypatch, answer, status,
                                                   expected):
    _fake_core(tmp_path, monkeypatch,
               answer if isinstance(answer, str) else json.dumps(answer), status)
    assert pipeline.linear_login_key("lin_api_x") == expected
    assert (tmp_path / "argv").read_text() == "linear-login-key"
    assert json.loads((tmp_path / "stdin").read_text()) == {"key": "lin_api_x"}


def test_each_linear_login_call_outlasts_the_bounds_the_core_holds_it_to(monkeypatch):
    """A sign-in killed after the browser came back loses it: ``signInSecs``, then the
    client's registration, the code's exchange, the three MCP calls that ask who the token
    is, and a sync's refresh holding the login's lock. A key's sign-in waits on Linear's
    answer and that refresh, a sign-out on that refresh and the revocation."""
    real = pipeline.tunables()
    # Not the default it falls back to.
    t = {**real, "linearMCP": {**real["linearMCP"], "signInSecs": 77}}
    monkeypatch.setattr(pipeline, "tunables", lambda: t)
    call = t["httpTimeoutSecs"] + 5
    seen = []

    class Proc:
        returncode = 0
        stdout = ()

        def __init__(self, argv, **kw):
            self.verb = argv[1]

        def communicate(self, input=None, timeout=None):
            seen.append((self.verb, timeout))
            return "{}", ""

    monkeypatch.setattr("diplomat_runtime.promptcore.core_bin", lambda: "/bin/core")
    monkeypatch.setattr("subprocess.Popen", Proc)
    pipeline.linear_login()
    pipeline.linear_login_key("lin_api_x")
    pipeline.linear_logout()
    pipeline.linear_whoami()
    assert seen == [("linear-login", t["linearMCP"]["signInSecs"] + 6 * call + 30),
                    ("linear-login-key", 2 * call + 30), ("linear-logout", 2 * call + 30),
                    ("linear-whoami", 10)]


def test_only_a_core_handed_started_leaves_the_apps_process_group(tmp_path, monkeypatch):
    """Which a terminal's Ctrl+C reaches: a Comms core ends there with the app, and the
    sync's and the Linear sign-in's, in sessions of their own, by
    :meth:`Store.stop_pipeline_sync`."""
    core = tmp_path / "diplomat-core"
    core.write_text(f"#!/bin/sh\nexec '{sys.executable}' -c 'import os; print(os.getpgrp())'\n")
    core.chmod(0o755)
    monkeypatch.setenv("DIPLOMAT_CORE_BIN", str(core))
    assert int(promptcore.cli(["comms-tick"])) == os.getpgrp()
    started = []
    assert int(promptcore.cli(["pipeline-tick"], started=started.append)) == started[0].pid


def test_a_malformed_result_keeps_only_what_it_should_hold(tmp_path, monkeypatch):
    _fake_core(tmp_path, monkeypatch, json.dumps({
        "at": "x", "items": [{"id": "a"}, 3], "graph": {"nodes": "no", "edges": [None]},
        "effects": [{"kind": "review"}, "x"], "notices": ["one", 2], "unread": ["o/r", 3],
        "fixable": [ISSUE, None], "read": [PR, {}]}))
    assert pipeline.tick({}) == {
        "at": "x", "items": [{"id": "a"}], "graph": {"nodes": [], "edges": []},
        "effects": [{"kind": "review"}], "events": [], "notices": ["one"],
        "unread": ["o/r"], "fixable": [ISSUE], "read": [PR]}


# MARK: - What a running sync reads


def _control() -> dict:
    return json.loads((pipeline.pipeline_dir() / "control.json").read_text())


def test_each_switch_is_written_where_a_running_sync_reads_it(pipe):
    """``control.json``: the core reads it before each write, so a switch turned off
    stops the sync already running."""
    assert _control() == {"enabled": True, "rate": False, "mirrorGitHub": False,
                          "mirrorLinear": False, "mirrorGitLab": False, "mirrorScope": "prs",
                          "fix": True, "fixScope": "all", "fastTrack": True, "merge": False,
                          "fracture": False, "limits": {}}
    for name, key in [("pipeline_merge", "merge"), ("pipeline_fracture", "fracture"),
                      ("pipeline_rate", "rate"), ("pipeline_mirror_github", "mirrorGitHub"),
                      ("pipeline_mirror_linear", "mirrorLinear"),
                      ("pipeline_mirror_gitlab", "mirrorGitLab")]:
        setattr(pipe, name, True)
        assert _control()[key] is True
    pipe.pipeline_mirror_scope = "mine"
    assert _control()["mirrorScope"] == "mine"
    pipe.pipeline_fix_scope = "contributors"
    assert _control()["fixScope"] == "contributors"
    pipe.pipeline_enabled = False
    assert _control()["enabled"] is False
    mode = stat.S_IMODE(os.stat(pipeline.pipeline_dir() / "control.json").st_mode)
    assert mode == 0o600
    assert [f.name for f in pipeline.pipeline_dir().iterdir()] == ["control.json"]


def test_each_limit_is_written_where_a_running_sync_reads_it(pipe):
    """Every repo's, a hand-edited one as a sync would be handed it."""
    app_settings().setValue("pipelineLimits", '{"A/B": {"risk": "high"}}')
    pipe.set_pipeline_limit("o/r", {"risk": "medium", "complexity": "high"})
    assert _control()["limits"] == {"a/b": {"risk": "high", "complexity": "low"},
                                    "o/r": {"risk": "medium", "complexity": "high"}}


@pytest.mark.skipif(not os.environ.get("DIPLOMAT_CORE_BIN"), reason="DIPLOMAT_CORE_BIN not set")
@pytest.mark.parametrize("now, stopped", [
    ({"risk": "low", "complexity": "medium"}, ["fix", "fast track"]),
    ({"risk": "medium", "complexity": "medium"}, []),
    ({"risk": "medium", "complexity": "high"}, []),
])
def test_the_core_stops_the_steps_of_a_sync_whose_limit_was_lowered_since(pipe, tmp_path,
                                                                          monkeypatch, now,
                                                                          stopped):
    """The real ``pipeline-tick``, reading the settings and ``control.json`` as written
    here: one it cannot decode would go by the settings, and stop nothing."""
    gh = tmp_path / "gh"
    gh.write_text("#!/bin/sh\nexit 1\n")
    gh.chmod(0o755)
    monkeypatch.setenv("DIPLOMAT_GH", str(gh))
    pipe.set_pipeline_limit("o/r", {"risk": "medium", "complexity": "medium"})
    settings = pipe.pipeline_settings_payload()
    pipe.set_pipeline_limit("o/r", now)
    assert [n for n in pipeline.tick(settings)["notices"] if "limit" in n] == [
        f"o/r's fast-track limit was lowered, so this sync took no {step} step past that"
        for step in stopped]


def test_a_switch_flipped_while_a_sync_writes_the_switches_is_the_one_left(pipe,
                                                                            monkeypatch):
    real = pipeline.write_control
    entered, go = threading.Event(), threading.Event()

    def slow(control):
        if threading.current_thread() is not threading.main_thread():
            entered.set()
            go.wait(5)
        real(control)

    monkeypatch.setattr(pipeline, "write_control", slow)
    worker = threading.Thread(target=pipe._write_pipeline_control)
    worker.start()
    assert entered.wait(5)
    threading.Timer(0.3, go.set).start()
    pipe.pipeline_fix = False
    worker.join(5)
    assert _control()["fix"] is False


def test_a_sync_writes_the_switches_before_it_starts(pipe, monkeypatch):
    seen = []
    monkeypatch.setattr(pipeline, "tick", lambda settings, started=None: seen.append(
        _control()) or _result())
    (pipeline.pipeline_dir() / "control.json").unlink()
    pipe._pipeline_sync_once()
    assert seen == [{"enabled": True, "rate": False, "mirrorGitHub": False, "mirrorLinear": False,
                     "mirrorGitLab": False, "mirrorScope": "prs", "fix": True, "fixScope": "all",
                     "fastTrack": True, "merge": False, "fracture": False, "limits": {}}]


def test_a_headless_store_writes_the_switches_only_into_a_named_dir(pipe, tmp_path,
                                                                    monkeypatch):
    """A render's switches never reach the live app's sync."""
    monkeypatch.setenv("DIPLOMAT_RENDER", "settings")
    monkeypatch.delenv("DIPLOMAT_PIPELINE_DIR")
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    pipe.pipeline_merge = True
    assert not (tmp_path / "home").exists()
    monkeypatch.setenv("DIPLOMAT_PIPELINE_DIR", str(tmp_path / "named"))
    pipe.pipeline_merge = False
    assert _control()["merge"] is False


def test_an_unwritable_control_file_is_no_raise(pipe, tmp_path, monkeypatch):
    monkeypatch.setenv("DIPLOMAT_PIPELINE_DIR", str(tmp_path / "file"))
    (tmp_path / "file").write_text("not a dir")
    pipe.pipeline_merge = True
    assert (tmp_path / "file").read_text() == "not a dir"


@pytest.mark.parametrize("switches, scope", [
    ({}, "prs"),
    ({"mirrorScope": "all"}, "all"),
    ({"mirrorScope": "bogus"}, "prs"),
    ({"mirrorScope": "MINE"}, "prs"),
    ({"mirrorScope": True}, "prs"),
    ({"mirrorScope": ["all"]}, "prs"),
])
def test_the_mirror_scope_is_written_as_a_case_the_core_decodes(switches, scope):
    """``PipelineControl.read`` takes a ``control.json`` holding every switch and a scope
    ``PipelineMirrorScope`` has a case for, or none of it."""
    pipeline.write_control({**switches, "limits": {}})
    assert _control() == {"enabled": False, "rate": False, "mirrorGitHub": False,
                          "mirrorLinear": False, "mirrorGitLab": False, "mirrorScope": scope,
                          "fix": False, "fixScope": "all", "fastTrack": False, "merge": False,
                          "fracture": False, "limits": {}}


@pytest.mark.parametrize("switches, scope", [
    ({}, "all"),
    ({"fixScope": "mine"}, "mine"),
    ({"fixScope": "contributors"}, "contributors"),
    ({"fixScope": "bogus"}, "all"),
    ({"fixScope": "Mine"}, "all"),
    ({"fixScope": True}, "all"),
    ({"fixScope": ["mine"]}, "all"),
])
def test_the_fix_scope_is_written_as_a_case_the_core_decodes(switches, scope):
    pipeline.write_control({**switches, "limits": {}})
    assert _control()["fixScope"] == scope


def _unread_lab(tmp_path, monkeypatch):
    """:data:`LAB` the only root, read through a ``glab`` that answers nothing; the file it
    logs each call's first three arguments to."""
    log = tmp_path / "glab.log"
    (tmp_path / "bin").mkdir()
    glab = tmp_path / "bin" / "glab"
    glab.write_text(f"#!/bin/sh\necho \"$1 $2 $3\" >> '{log}'\nexit 1\n")
    glab.chmod(0o755)
    monkeypatch.setenv("DIPLOMAT_GLAB", str(glab))
    monkeypatch.setattr(review, "repo_roots", lambda: [LAB])
    return log


LAB_UNREAD = "gitlab.example.com/group/sub/r could not be read: exited 1"
#: Its first read and the one retry of it.
LAB_ASKED = ["api --hostname gitlab.example.com"] * 2


@pytest.mark.skipif(not os.environ.get("DIPLOMAT_CORE_BIN"), reason="DIPLOMAT_CORE_BIN not set")
@pytest.mark.parametrize("mirror", ["pipeline_mirror_github", "pipeline_mirror_linear",
                                    "pipeline_mirror_gitlab"])
def test_the_real_core_takes_the_switches_written_as_its_control(pipe, tmp_path, monkeypatch,
                                                                 mirror):
    """A mirror switched off while a sync runs stops that sync's mirroring: the core reads
    the ``control.json`` the store wrote, where one missing a key would leave it the
    settings it started with."""
    log = _unread_lab(tmp_path, monkeypatch)
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: None)
    real = pipeline.tick

    def switched_off(settings, started=None):
        setattr(pipe, mirror, False)
        return real(settings, started=started)

    monkeypatch.setattr(pipeline, "tick", switched_off)
    setattr(pipe, mirror, True)
    pipe.pipeline_mirror_scope = "mine"
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert pipe.pipeline_error is None
    assert pipe.pipeline_result["notices"] == [
        LAB_UNREAD, "Mirror is switched off, so this sync took no mirror step past that"]
    assert log.read_text().splitlines() == LAB_ASKED


@pytest.mark.skipif(not os.environ.get("DIPLOMAT_CORE_BIN"), reason="DIPLOMAT_CORE_BIN not set")
@pytest.mark.parametrize("scope", pipeline.FIX_SCOPES)
def test_the_real_core_takes_each_fix_scope_in_the_settings_and_the_control(pipe, tmp_path,
                                                                            monkeypatch, scope):
    """Each a case ``PipelineFixScope`` decodes: a settings JSON with another is no sync, a
    ``control.json`` none of its switches."""
    _unread_lab(tmp_path, monkeypatch)
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: None)
    real = pipeline.tick

    def switched_off(settings, started=None):
        pipe.pipeline_mirror_gitlab = False
        return real(settings, started=started)

    monkeypatch.setattr(pipeline, "tick", switched_off)
    pipe.pipeline_mirror_gitlab = True
    pipe.pipeline_fix_scope = scope
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert pipe.pipeline_error is None
    assert pipe.pipeline_result["notices"] == [
        LAB_UNREAD, "Mirror is switched off, so this sync took no mirror step past that"]


def _core_that_waits(tmp_path, monkeypatch):
    """A ``diplomat-core`` whose child has a process group of its own, as Foundation's
    ``Process`` starts ``gh`` and ``claude``."""
    child = ("import os, sys, time; os.setpgid(0, 0); "
             "open(sys.argv[1], 'w').write(f'{os.getppid()} {os.getpid()}'); time.sleep(300)")
    return _core(tmp_path, monkeypatch, f"'{sys.executable}' -c \"{child}\" {tmp_path}/pids &\nwait")


def _core_whose_probe_waits(tmp_path, monkeypatch):
    """A ``diplomat-core`` whose child leads a session of its own with its stdio on
    ``/dev/null``, as ``SessionChild`` starts a login-shell probe, and has a job in a group
    of its own, as an rc under ``set -m`` starts one. Both are named past the 15 bytes the
    kernel keeps, so their names are cut mid-character."""
    child = tmp_path / "probe.py"
    child.write_text("import os, sys, time\n"
                     "os.setsid()\n"
                     "for fd in (0, 1, 2):\n"
                     "    os.dup2(os.open(os.devnull, os.O_RDWR), fd)\n"
                     "open('/proc/self/comm', 'wb').write('aaaaaaaaaaaaaa\\u017c'.encode())\n"
                     "job = os.fork()\n"
                     "if job == 0:\n"
                     "    os.setpgid(0, 0)\n"
                     "else:\n"
                     "    open(sys.argv[1], 'w').write(f'{os.getppid()} {os.getpid()} {job}')\n"
                     "time.sleep(300)\n")
    return _core(tmp_path, monkeypatch, f"'{sys.executable}' '{child}' {tmp_path}/pids &\nwait")


def _core_holding_an_exited_probe(tmp_path, monkeypatch):
    """A ``diplomat-core`` holding unreaped a probe that has exited, its job in a group of
    its own running on, as ``SessionChild`` holds a shell while its answer is waited on."""
    core = tmp_path / "core.py"
    core.write_text("import os, sys, time\n"
                    "if os.fork() == 0:\n"
                    "    os.setsid()\n"
                    "    for fd in (0, 1, 2):\n"
                    "        os.dup2(os.open(os.devnull, os.O_RDWR), fd)\n"
                    "    job = os.fork()\n"
                    "    if job == 0:\n"
                    "        os.setpgid(0, 0)\n"
                    "        time.sleep(300)\n"
                    "    else:\n"
                    "        open(sys.argv[1], 'w').write(f'{os.getppid()} {os.getpid()} {job}')\n"
                    "    os._exit(0)\n"
                    "time.sleep(300)\n")
    return _core(tmp_path, monkeypatch, f"exec '{sys.executable}' '{core}' {tmp_path}/pids")


def _core(tmp_path, monkeypatch, run: str):
    core = tmp_path / "diplomat-core"
    core.write_text(f"#!/bin/sh\n[ \"$1\" = pipeline-tick ] || exit 1\n{run}\n")
    core.chmod(0o755)
    monkeypatch.setenv("DIPLOMAT_CORE_BIN", str(core))
    return tmp_path / "pids"


#: Each kind of child a core leaves running.
CORES = [_core_that_waits,
         *(pytest.param(core, marks=pytest.mark.skipif(
             not os.path.exists("/proc/self/stat"), reason="a session is listed from /proc"))
           for core in (_core_whose_probe_waits, _core_holding_an_exited_probe))]


def _pids(pids_file) -> tuple[int, ...]:
    """The core's pid, then those of what it started."""
    deadline = time.time() + 10
    while not (pids_file.exists() and pids_file.read_text().strip()) and time.time() < deadline:
        time.sleep(0.05)
    return tuple(int(x) for x in pids_file.read_text().split())


def _all_dead(*pids: int) -> bool:
    deadline = time.time() + 5
    while any(_alive(pid) for pid in pids) and time.time() < deadline:
        time.sleep(0.05)
    return not any(_alive(pid) for pid in pids)


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    # A zombie is gone but for its parent's wait; one reaped mid-read shows X, or no entry.
    try:
        with open(f"/proc/{pid}/stat", "rb") as fh:
            return fh.read().split(b") ")[-1][:1] not in b"ZX"
    except OSError:
        # No /proc: the kill answers.
        return not os.path.exists("/proc/self/stat")


@pytest.mark.skipif(not os.path.exists("/proc/self/stat"), reason="reads the real /proc")
def test_a_core_reaped_while_it_is_read_is_dead():
    """A core killed under a parent that then ends, as test_background_threads.py's are,
    is reaped by init at a moment of its own, often while :func:`_alive` reads it."""
    for _ in range(300):
        with subprocess.Popen(["sh", "-c", "sleep 60 & echo $!; exec cat"],
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as parent:
            child = int(parent.stdout.readline())
            # Echoed once cat runs, which never reaps the sleep: only init will.
            parent.stdin.write("\n")
            parent.stdin.flush()
            parent.stdout.readline()
            assert _alive(child)
            os.kill(child, signal.SIGKILL)
            deadline = time.time() + 5
            while _alive(child):
                assert time.time() < deadline, "its zombie reads alive"
            parent.stdin.close()
            while os.path.exists(f"/proc/{child}"):
                assert not _alive(child)
                assert time.time() < deadline, "nothing reaped it"


@pytest.mark.parametrize("waits", CORES)
def test_stopping_the_sync_ends_its_core_and_what_the_core_started(pipe, tmp_path,
                                                                   monkeypatch, waits):
    """Quitting the app: a sync inside the macOS app ends with it."""
    pids_file = waits(tmp_path, monkeypatch)
    monkeypatch.setattr(pipeline, "tick_timeout", lambda settings: 60)
    done = []
    worker = threading.Thread(target=lambda: done.append(pipe._pipeline_sync_once()),
                              daemon=True)
    worker.start()
    pids = _pids(pids_file)
    try:
        pipe.stop_pipeline_sync()
        worker.join(10)
        assert not worker.is_alive()
        assert done[0]["error"].startswith("diplomat-core pipeline-tick failed")
        assert _all_dead(*pids)
    finally:
        for pid in pids:
            with contextlib.suppress(OSError):
                os.kill(pid, signal.SIGKILL)
    # And none starts after.
    monkeypatch.setattr(pipeline, "tick", lambda settings, started=None: pytest.fail("ran"))
    pipe.run_pipeline_sync_async()
    assert pipe.wait_for_background() == []


@pytest.mark.parametrize("waits", CORES)
def test_a_core_past_its_deadline_is_ended_with_what_it_started(tmp_path, monkeypatch, waits):
    pids_file = waits(tmp_path, monkeypatch)
    monkeypatch.setattr(pipeline, "tick_timeout", lambda settings: 2)
    done = []
    worker = threading.Thread(target=lambda: done.append(pipeline.tick({}, lambda proc: None)),
                              daemon=True)
    worker.start()
    pids = _pids(pids_file)
    try:
        worker.join(15)
        assert done == [{"error": "diplomat-core pipeline-tick did not answer within 2s"}]
        assert _all_dead(*pids)
    finally:
        for pid in pids:
            with contextlib.suppress(OSError):
                os.kill(pid, signal.SIGKILL)


def test_a_core_that_starts_after_the_stop_is_stopped_at_once(pipe, monkeypatch):
    stopped = []
    monkeypatch.setattr(promptcore, "stop", lambda proc: stopped.append(proc))
    pipe.stop_pipeline_sync()
    pipe._pipeline_started("proc")
    assert stopped == ["proc"]


# MARK: - The period


def test_then_runs_once_the_syncs_running_end(pipe, monkeypatch):
    """The app's timer is re-armed through ``then``, so the period runs from the end of
    a sync and a long one is not followed at once by the next."""
    entered, gate = threading.Event(), threading.Event()
    ticks = []

    def tick(settings, started=None):
        ticks.append(1)
        if len(ticks) == 1:
            entered.set()
            gate.wait(10)
        return _result()

    monkeypatch.setattr(pipeline, "tick", tick)
    QApplication.instance() or QApplication([])
    calls = []
    pipe.run_pipeline_sync_async(then=lambda: calls.append("first"))
    assert entered.wait(10)
    pipe.run_pipeline_sync_async(then=lambda: calls.append("second"))
    gate.set()
    assert pipe.wait_for_background() == []
    QApplication.processEvents()
    assert calls == []
    _land(pipe, 1)
    assert (len(ticks), calls) == (2, ["first", "second"])
    pipe.pipeline_enabled = False
    pipe.run_pipeline_sync_async(then=lambda: calls.append("off"))
    assert calls[-1] == "off"


def test_the_apps_sync_timer_is_armed_only_once_a_sync_ends(monkeypatch):
    from PySide6.QtCore import QObject, QTimer, Signal

    from diplomat_app import app as app_module

    QApplication.instance() or QApplication([])
    asked = []

    class _Store(QObject):
        autofix_poll_started = Signal()
        cadences_changed = Signal()
        github_poll_minutes = comms_poll_minutes = pipeline_sync_minutes = 5

        def run_pipeline_sync_async(self, *, then=None):
            asked.append(then)

        def __getattr__(self, name):
            return lambda *args, **kwargs: None

    class _Timer(QTimer):
        @staticmethod
        def singleShot(*args, **kwargs):
            pass

    class _Anything:
        def __getattr__(self, name):
            return _Anything()

        def __call__(self, *args, **kwargs):
            return _Anything()

    monkeypatch.setattr(app_module, "Store", _Store)
    monkeypatch.setattr(app_module, "QTimer", _Timer)
    for name in ("QApplication", "Panel", "_app_icon"):
        monkeypatch.setattr(app_module, name, _Anything())
    monkeypatch.setattr(app_module.DiplomatApp, "_build_tray", lambda self: None)
    monkeypatch.setattr(app_module.DiplomatApp, "trigger_refresh", lambda self: None)
    app = app_module.DiplomatApp()
    try:
        timer = app.pipeline_timer
        assert timer.isSingleShot() and not timer.isActive()
        app._pipeline_tick()
        assert not timer.isActive()
        asked[-1]()
        assert timer.isActive()
        assert timer.interval() == int(pipeline.sync_secs(5) * 1000)
    finally:
        for t in vars(app).values():
            if isinstance(t, QTimer):
                t.stop()


def test_a_failing_apply_still_re_arms_the_timer(pipe, monkeypatch):
    def broken(self, result, now, judged, handed):
        raise RuntimeError("boom")

    monkeypatch.setattr(Store, "_apply_pipeline_effects", broken)
    calls = []
    with pipe._pipeline_lock:
        pipe._pipeline_then = [lambda: calls.append(1)]
    with pytest.raises(RuntimeError):
        _sync(pipe, _result())
    assert calls == [1]


def test_a_follow_up_sync_stops_once_the_pipeline_is_off(pipe, monkeypatch):
    entered, gate = threading.Event(), threading.Event()
    ticks = []

    def tick(settings, started=None):
        ticks.append(1)
        entered.set()
        gate.wait(10)
        return _result()

    monkeypatch.setattr(pipeline, "tick", tick)
    QApplication.instance() or QApplication([])
    pipe.run_pipeline_sync_async()
    assert entered.wait(10)
    pipe.pipeline_force_now("rate", [ISSUE])
    pipe.pipeline_enabled = False
    gate.set()
    _land(pipe)
    assert len(ticks) == 1
    assert not pipe.pipeline_syncing


# MARK: - A stale answer


def test_a_sync_that_found_the_lock_held_retires_nothing(pipe, monkeypatch):
    """The core answers the last result again when tick.lock is held or cannot be
    opened: it read nothing, so the forces it was handed stand, and so do the queued asks."""
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: None)
    pipe.pipeline_force_now("rate", [ISSUE])
    pipe._request([pipe.pipeline_work(_fix())])
    stale = _result(items=(_item(writable=False),), at="2026-11-20T10:00:00Z")
    monkeypatch.setattr(pipeline, "tick", lambda settings, started=None: stale)
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert pipe.pipeline_result is stale
    assert pipe.pipeline_forced("rate") == {ISSUE}
    assert _keys(pipe) == ["issues:o/r#12"]
    fresh = _result(items=(_item(writable=False),))
    monkeypatch.setattr(pipeline, "tick", lambda settings, started=None: fresh)
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert pipe.pipeline_forced("rate") == frozenset()
    assert _keys(pipe) == []


def test_a_takeover_and_a_revoke_are_retired_only_by_a_sync_that_ran(pipe, monkeypatch):
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: None)
    # Stamped when the sync asks: ran_since reads a result stamped before it began as not run.
    answers = [lambda: _result(at="2026-11-20T10:00:00Z"), _result]
    handed = []

    def tick(settings, started=None):
        handed.append(settings["force"])
        return answers.pop(0)()

    monkeypatch.setattr(pipeline, "tick", tick)
    pipe.pipeline_force_now("takeover", [ISSUE])
    pipe.pipeline_force_now("revoke", [PR])
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert (pipe.pipeline_forced("takeover"), pipe.pipeline_forced("revoke")) == ({ISSUE}, {PR})
    plan = pipe._pipeline_sync_once()
    # Asked while it ran: kept for the next.
    pipe.pipeline_force_now("takeover", [LINEAR])
    pipe._apply_pipeline_sync(plan)
    assert (pipe.pipeline_forced("takeover"), pipe.pipeline_forced("revoke")) == (
        {LINEAR}, frozenset())
    assert handed == [{"rate": [], "fracture": [], "takeover": [ISSUE], "revoke": [PR]}] * 2


@pytest.mark.skipif(not os.environ.get("DIPLOMAT_CORE_BIN"), reason="DIPLOMAT_CORE_BIN not set")
def test_the_real_core_is_handed_the_takeover_and_the_revoke_asked(pipe, tmp_path,
                                                                    monkeypatch):
    """``diplomat-core pipeline-tick`` with no root it can read: it says why it took nothing
    over, and the sync, which ran, retires both asks."""
    _unread_lab(tmp_path, monkeypatch)
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: None)
    pipe.pipeline_force_now("takeover", [ISSUE])
    pipe.pipeline_force_now("revoke", [PR])
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert pipe.pipeline_error is None
    assert pipe.pipeline_result["notices"] == [
        LAB_UNREAD, f"{ISSUE} was not read, so it was not taken over"]
    assert (pipe.pipeline_forced("takeover"), pipe.pipeline_forced("revoke")) == (
        frozenset(), frozenset())


def test_ran_since_is_to_the_second():
    """A result is dated, to the second, when its sync began."""
    started = datetime(2026, 11, 20, 10, 0, 0, 700000, tzinfo=timezone.utc).timestamp()
    assert pipeline.ran_since({"at": "2026-11-20T10:00:00Z"}, started)
    assert not pipeline.ran_since({"at": "2026-11-20T09:59:59Z"}, started)
    assert not pipeline.ran_since({"at": "x"}, started)
    assert not pipeline.ran_since({}, started)


# MARK: - Asks a later sync no longer owes


def _queued_fix(pipe, effect=None) -> None:
    pipe._apply_pipeline_effects(_result(effect or _fix()), time.time())
    assert _keys(pipe) == [pipe.pipeline_work(effect or _fix()).key]


@pytest.mark.parametrize("now", [
    _item(writable=False, assignees=["bob"]),
    _item(stage="fixing"),
    _item(stage="human", lane="human"),
    _item(state="closed", stage="closed", lane="done", writable=False),
])
def test_a_queued_fix_leaves_when_its_issue_is_no_writable_candidate(pipe, now):
    _queued_fix(pipe)
    _sync(pipe, _result(items=(now,)))
    assert _keys(pipe) == []
    assert pipe.queued_tasks == []
    label = pipe.pipeline_work(_fix()).label_among(1)
    assert _feed("queue-drop") == [f"{label} - the pipeline no longer owes it, not run"]


@pytest.mark.parametrize("fix, now", [
    # Open fix PRs switched off.
    (False, _item()),
    (True, _item(hold="the author is banned")),
])
def test_a_queued_fix_leaves_once_the_sync_emits_none(pipe, fix, now):
    _queued_fix(pipe)
    pipe.pipeline_fix = fix
    _sync(pipe, _result(items=(now,)))
    assert _keys(pipe) == []


def test_a_start_fix_stays_while_its_issue_is_fixable(pipe):
    """``fixable`` names it whether or not ``items``, which the layout caps, holds it."""
    pipe.pipeline_fix = False
    assert _start(pipe, _item()) is None
    _sync(pipe, _result(items=(_item(),), fixable=(ISSUE,)))
    _sync(pipe, _result(fixable=(ISSUE,)))
    assert _keys(pipe) == ["issues:o/r#12"]
    _sync(pipe, _result(items=(_item(writable=False, assignees=["bob"]),)))
    assert _keys(pipe) == []


def test_a_start_fix_leaves_once_a_whole_read_finds_its_issue_gone(pipe):
    pipe.pipeline_fix = False
    assert _start(pipe, _item()) is None
    _sync(pipe, _result())
    assert _keys(pipe) == []


@pytest.mark.parametrize("effect", [_fix(), _linear()])
def test_a_queued_fix_leaves_once_a_whole_read_finds_its_issue_gone(pipe, effect):
    """Closed on GitHub, completed or canceled on Linear: no item, and no effect."""
    _queued_fix(pipe, effect)
    _sync(pipe, _result())
    assert _keys(pipe) == []


def test_nothing_leaves_in_a_root_the_sync_could_not_judge_in_full(pipe):
    _queued_fix(pipe)
    _sync(pipe, _result(items=(_item(writable=False, assignees=["bob"]),), unread=("O/R",)))
    assert _keys(pipe) == ["issues:o/r#12"]


def test_in_such_a_root_an_ask_for_an_item_it_read_leaves(pipe):
    """A capped root: the item read and no longer owed goes, the one past the cap stays."""
    pipe._apply_pipeline_effects(_result(_fix(12), _fix(13)), time.time())
    _sync(pipe, _result(unread=("O/R",), read=(ISSUE,)))
    assert _keys(pipe) == ["issues:o/r#13"]


def test_a_start_fix_there_stays_though_its_issue_was_read(pipe):
    pipe.pipeline_result = _result(items=(_item(),))
    assert _start(pipe, _item()) is None
    _sync(pipe, _result(unread=("O/R",), read=(ISSUE,)))
    assert _keys(pipe) == ["issues:o/r#12"]


def _else(pipe, monkeypatch) -> dict:
    other = LocalRepo("o", "else", "/src/else")
    url = "https://github.com/o/else/issues/3"
    fix = {**_fix(), "repo": "o/else", "number": 3, "url": url, "key": f"pipeline-fix:{url}"}
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, other])
    pipe._apply_pipeline_effects(_result(fix, _review()), time.time())
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT])
    monkeypatch.setattr(review, "roots_complete", lambda: False)
    return fix


def test_a_root_whose_path_did_not_resolve_keeps_its_asks_as_unread(pipe, monkeypatch):
    _else(pipe, monkeypatch)
    monkeypatch.setattr(pipeline, "tick", lambda settings, started=None: _result())
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert _keys(pipe) == ["issues:o/else#3"]
    monkeypatch.setattr(review, "roots_complete", lambda: True)
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert _keys(pipe) == []


def test_a_root_whose_path_did_not_resolve_keeps_its_records(pipe, monkeypatch):
    fix = _else(pipe, monkeypatch)
    lapsed = autofix.ReviewAttempt("fix", time.time() - autofix.RETRY_MAX_BACKOFF - 1, 2)
    pipe._save_attempts(PIPELINE_ATTEMPTS, {fix["key"]: lapsed, f"pipeline-fix:{ISSUE}": lapsed})
    monkeypatch.setattr(pipeline, "tick", lambda settings, started=None: _result())
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert pipe._load_attempts(PIPELINE_ATTEMPTS) == {fix["key"]: lapsed}


@pytest.mark.parametrize("switch, left", [
    ("pipeline_fix", ["issues:o/r#13", "review:o/r#7"]),
    ("pipeline_fast_track", ["issues:linear:ENG-12", "issues:o/r#12", "issues:o/r#13"]),
])
def test_a_switch_turned_off_withdraws_what_syncs_queued_for_it_at_once(pipe, monkeypatch,
                                                                        switch, left):
    """A Start fix stays."""
    syncs = []
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: syncs.append(1))
    _sync(pipe, _result(_fix(), _linear(), _review()))
    thirteen = _item("https://github.com/o/r/issues/13", label="#13")
    pipe.pipeline_result = _result(items=(thirteen,))
    assert pipe.pipeline_start_fix(thirteen) is None
    setattr(pipe, switch, False)
    assert sorted(_keys(pipe)) == left
    assert sorted(t.id for t in pipe.drainable_tasks) == left
    assert syncs == []


@pytest.mark.parametrize("ran", [True, False])
def test_a_sync_withdraws_an_ask_whose_switch_is_off_even_in_a_root_it_could_not_read(
        pipe, ran):
    """However it was queued, and whether the result is its own or the last answered
    again."""
    pipe.pipeline_fix = False
    pipe._request([pipe.pipeline_work(_fix())])
    assert _keys(pipe) == ["issues:o/r#12"]
    pipe._apply_pipeline_sync({"result": _result(unread=("o/r",), at="2026-11-20T10:00:00Z"),
                               "forced": {}, "started": 0 if ran else time.time(),
                               "epoch": pipe._pipeline_epoch})
    assert _keys(pipe) == []


@pytest.mark.parametrize("now", [_item(), _item(writable=False, assignees=["bob"])])
def test_a_sync_landing_after_the_pipeline_went_off_withdraws_nothing(pipe, now):
    """Switched off midway, a sync emits no effect."""
    _queued_fix(pipe)
    pipe.pipeline_enabled = False
    _sync(pipe, _result(items=(now,)))
    assert _keys(pipe) == ["issues:o/r#12"]


def test_a_locked_out_sync_with_no_last_result_is_not_shown(pipe, monkeypatch):
    """The core dates it at the epoch; it retires no force and withdraws no ask."""
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: None)
    pipe.pipeline_result = None
    _queued_fix(pipe)
    pipe.pipeline_force_now("rate", [ISSUE])
    held = {**_result(at=pipeline.NEVER, unread=("o/r",)), "notices": ["another sync held it"]}
    pipe._apply_pipeline_sync({"result": held, "forced": {"rate": [ISSUE]},
                               "started": time.time(), "epoch": pipe._pipeline_epoch})
    assert (pipe.pipeline_result, pipe.pipeline_forced("rate"), _keys(pipe)) == (
        None, {ISSUE}, ["issues:o/r#12"])
    assert _feed("pipeline-notice") == ["another sync held it"]


def test_a_failed_sync_withdraws_nothing(pipe, monkeypatch):
    _queued_fix(pipe)
    monkeypatch.setattr(pipeline, "tick", lambda settings, started=None: {"error": "boom"})
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert _keys(pipe) == ["issues:o/r#12"]


def test_a_queued_review_leaves_when_the_sync_owes_it_no_more(pipe):
    """Off the fast track, or Fast-track my PRs switched off: no review effect."""
    pipe._apply_pipeline_effects(_result(_review()), time.time())
    pr = _item(PR, kind="pr", label="#7", stage="fast-track", lane="fast")
    _sync(pipe, _result(_review(), items=(pr,)))
    assert _keys(pipe) == ["review:o/r#7"]
    pipe.pipeline_fast_track = False
    _sync(pipe, _result(items=(pr,)))
    assert _keys(pipe) == []


def test_a_linear_fix_is_judged_by_its_issue_whatever_its_link(pipe):
    _queued_fix(pipe, _linear())
    item = _item("https://linear.app/acme/issue/ENG-12", source="linear", label="ENG-12",
                 writable=False)
    _sync(pipe, _result(items=(item,)))
    assert _keys(pipe) == []


def test_only_the_pipelines_asks_are_withdrawn(pipe):
    sweep = autofix.RequestedWork(
        number=12, url=ISSUE, author="",
        config={"kind": "issues", "target": "specific", "specificIssue": "12"}, repo="o/r")
    assert not sweep.pipeline
    assert pipeline.withdrawn([sweep], _result(items=(_item(writable=False),)), fix=False,
                              fast_track=False, rate=False) == []


def _asked(effect: dict) -> autofix.RequestedWork:
    """A Fix-issues sweep's fix of the effect's issue, or a Review-PRs sweep's review of
    its PR."""
    if effect["kind"] == "review":
        cfg = review.ReviewConfig(specific_pr="7", me="alice", home=ROOT).prompt_payload()
        return autofix.RequestedWork(number=7, url=PR, author="", config=cfg, repo="o/r")
    cfg = issues.IssueConfig(target=issues.Target.CONTRIBUTORS, me="alice", home=ROOT)
    return autofix.RequestedWork(number=12, url=ISSUE, author="",
                                 config=cfg.for_issue(12).prompt_payload(), repo="o/r")


@pytest.mark.parametrize("effect, off", [(_fix(), "pipeline_fix"), (_fix(), "pipeline_enabled"),
                                         (_fix(), None), (_review(), "pipeline_fast_track")])
def test_an_ask_someone_else_makes_too_is_theirs(pipe, effect, off):
    """In the Pipeline's ask's place, where no Pipeline switch or sync withdraws or pauses
    it, and the Pipeline, finding it queued, asks for no other."""
    _sync(pipe, _result(effect))
    other = _asked(effect)
    assert pipe.request_one(other)
    _sync(pipe, _result(effect))
    assert pipe.requested_work == [other]
    assert [(t.id, t.job.counter) for t in pipe.queued_tasks] == [(other.key, None)]
    if off:
        setattr(pipe, off, False)
    else:
        _sync(pipe, _result())
    assert pipe.requested_work == [other]
    assert [t.id for t in pipe.drainable_tasks] == [other.key]


def test_a_starting_pipeline_ask_is_not_taken_over(pipe):
    _queued_fix(pipe)
    pipe._begin_starting(pipe.queued_tasks[0])
    assert not pipe.request_one(_asked(_fix()))
    assert pipe.queued_tasks == []
    assert [w.pipeline for w in pipe.requested_work] == [True]


def _report(pipe, monkeypatch, task) -> None:
    """``task`` dispatched, and its agent's turn reported over."""
    from diplomat_runtime import agentregistry

    pipe._execute_queued_task(task)
    (run,) = agentregistry.load()
    fake_probes(monkeypatch, activity={run.run_id: ("idle", time.time() - 5)})
    pipe._settle_agents()
    assert agentregistry.load() == [], "the run must retire, or this pins nothing"


@pytest.mark.parametrize("effect", [_review(), _fix()])
def test_the_run_of_an_ask_that_took_the_pipelines_place_answers_none_of_its_effects(
        pipe, monkeypatch, effect):
    """So the Pipeline asks for its own at the same stamp: a fast-track review's clean
    marker comes from no other."""
    _spawn_recorder(monkeypatch)
    _sync(pipe, _result(effect))
    other = _asked(effect)
    assert pipe.request_one(other)
    _report(pipe, monkeypatch, pipe.queued_tasks[0])
    # Still the core's to read past its item cap.
    assert pipe.pipeline_settings_payload()["queued"] == [effect["url"]]
    _sync(pipe, _result(effect))
    assert [(t.id, t.job.counter) for t in pipe.queued_tasks] == [(other.key, PIPELINE_COUNTER)]
    assert pipe._load_attempts(PIPELINE_ATTEMPTS)[effect["key"]].attempts == 1


@pytest.mark.parametrize("effect", [_review(), _fix()])
def test_cancelling_an_ask_that_took_the_pipelines_place_concludes_none_of_its_records(
        pipe, effect):
    """Only the Pipeline's own asks' Cancel does: the Pipeline asks for its own at once."""
    _sync(pipe, _result(effect))
    other = _asked(effect)
    assert pipe.request_one(other)
    pipe.cancel_requested_work(other.key)
    assert pipe._load_attempts(PIPELINE_ATTEMPTS)[effect["key"]].concluded_at is None
    _sync(pipe, _result(effect))
    assert [(t.id, t.job.counter) for t in pipe.queued_tasks] == [(other.key, PIPELINE_COUNTER)]


def test_a_new_head_after_an_ask_that_took_the_pipelines_place_waits_the_hour_from_its_queueing(
        pipe, monkeypatch):
    _spawn_recorder(monkeypatch)
    asked = time.time()
    pipe._apply_pipeline_effects(_result(_review()), asked)
    assert pipe.request_one(_asked(_review()))
    _report(pipe, monkeypatch, pipe.queued_tasks[0])
    pipe._apply_pipeline_effects(_result(_review("def456")), asked + 60)
    assert pipe.queued_tasks == []
    pipe._apply_pipeline_effects(_result(_review("def456")), asked + autofix.RE_REQUEST_COOLDOWN)
    assert [t.job.counter for t in pipe.queued_tasks] == [PIPELINE_COUNTER]


def test_a_preempt_sets_only_its_items_open_record_to_no_attempts(pipe):
    same = "https://github.com/O/R/pull/7"
    attempts = {
        f"pipeline-review:{PR}": autofix.ReviewAttempt("abc123", 100.0, 2),
        f"pipeline-review:{same}": autofix.ReviewAttempt("old", 50.0, 1, concluded_at=60.0),
        "pipeline-review:https://github.com/o/r/pull/8": autofix.ReviewAttempt("def", 100.0, 1),
        "pipeline-fix:https://github.com/o/r/issues/7": autofix.ReviewAttempt("fix", 100.0, 1),
    }
    marked = pipeline.preempted(attempts, [pipe.pipeline_work(_review())])
    assert marked == {**attempts, f"pipeline-review:{PR}": autofix.ReviewAttempt("abc123", 100.0, 0)}


@pytest.mark.parametrize("effect, switch", [(_review(), "pipeline_fast_track"),
                                            (_fix(), "pipeline_fix")])
def test_another_ask_takes_the_place_of_one_the_network_carries_and_outlives_a_withdrawal(
        pipe, effect, switch):
    """As of one whose run started here: the network's run stays the Pipeline's, its
    record untouched."""
    _sync(pipe, _result(effect))
    [held] = pipe.requested_work
    pipe._mark_offered(held.key, "task-1")
    other = _asked(effect)
    assert pipe.request_one(other)
    assert pipe._load_attempts(PIPELINE_ATTEMPTS)[effect["key"]].attempts == 1
    setattr(pipe, switch, False)
    assert pipe.requested_work == [other]
    assert [(t.id, t.job.counter) for t in pipe.queued_tasks] == [(other.key, None)]


def test_a_review_in_the_place_of_one_the_network_carries_waits_for_its_run(pipe, monkeypatch):
    """Whose report concludes the Pipeline's record, so no second Pipeline review follows
    the other's."""
    from diplomat_runtime import agentregistry, agentstate

    _spawn_recorder(monkeypatch)
    _sync(pipe, _result(_review()))
    [held] = pipe.requested_work
    pipe._mark_offered(held.key, "task-1")
    now = time.time()
    agentregistry.create_run(agentstate.RunRecord(
        run_id=agentregistry.new_run_id(now), dispatched_at=now, pr_number=7, pr_url=PR,
        kind="review", network="task-1", pipeline=True), "p")
    assert pipe.request_one(_asked(_review()))
    [task] = pipe.queued_tasks
    assert pipe._run_queued_task(task, forced=False) == autofix.VERDICT_IN_FLIGHT
    ran = agentregistry.load()
    pipe._save_attempts(PIPELINE_ATTEMPTS, pipeline.concluded(
        pipe._load_attempts(PIPELINE_ATTEMPTS), ran, now))
    agentregistry.forget({r.run_id for r in ran})
    _report(pipe, monkeypatch, task)
    pipe._apply_pipeline_effects(_result(_review()), now + autofix.RETRY_MAX_BACKOFF)
    assert pipe.queued_tasks == []


def _died(pipe, monkeypatch, calls) -> None:
    """The Pipeline's queued ask dispatched, and its run gone without reporting."""
    pipe._execute_queued_task(pipe.queued_tasks[0])
    with open(calls[-1]["done"], "w") as fh:
        fh.write("0")
    fake_probes(monkeypatch)
    pipe._settle_agents()


@pytest.mark.parametrize("effect, switch", [(_review(), "pipeline_fast_track"),
                                            (_fix(), "pipeline_fix")])
@pytest.mark.parametrize("gone", ["died", "switched off"])
def test_another_askers_run_answers_none_of_an_open_record_the_pipeline_asks_nothing_for(
        pipe, monkeypatch, effect, switch, gone):
    """So the Pipeline asks for its own again on its ladder."""
    calls = _spawn_recorder(monkeypatch)
    _sync(pipe, _result(effect))
    if gone == "died":
        _died(pipe, monkeypatch, calls)
    else:
        setattr(pipe, switch, False)
        setattr(pipe, switch, True)
    assert (pipe.requested_work, pipe.queued_tasks) == ([], [])
    other = _asked(effect)
    assert pipe.request_one(other)
    _report(pipe, monkeypatch, pipe.queued_tasks[0])
    pipe._apply_pipeline_effects(_result(effect), time.time() + autofix.RETRY_MAX_BACKOFF)
    assert [(t.id, t.job.counter) for t in pipe.queued_tasks] == [(other.key, PIPELINE_COUNTER)]


@pytest.mark.parametrize("effect, job", [
    (_review(), autofix.AgentJob(kind="review", audit_action="review", label="Review · #7 · deep",
                                 prompt="p", pr_url=PR, pr_number=7)),
    (_fix(), autofix.AgentJob(kind="issues", audit_action="issues", label="Issues · #12 · deep",
                              prompt="p", pr_url=ISSUE))])
def test_a_wizards_run_answers_none_of_the_pipelines_records(
        pipe, monkeypatch, effect, job):
    """A wizard's, after the Pipeline's own run died: the Pipeline still asks for its own."""
    from diplomat_runtime import agentregistry

    calls = _spawn_recorder(monkeypatch)
    _sync(pipe, _result(effect))
    _died(pipe, monkeypatch, calls)
    assert pipe.dispatch_agent(job, autofix.SOURCE_PANEL) == "spawned"
    (run,) = agentregistry.load()
    fake_probes(monkeypatch, activity={run.run_id: ("idle", time.time() - 5)})
    pipe._settle_agents()
    assert agentregistry.load() == [], "the run must retire, or this pins nothing"
    pipe._apply_pipeline_effects(_result(effect), time.time() + autofix.RETRY_MAX_BACKOFF)
    assert [t.job.counter for t in pipe.queued_tasks] == [PIPELINE_COUNTER]


def test_another_askers_fix_waits_for_the_pipelines_running_one_and_asks_for_no_third(
        pipe, monkeypatch):
    """A fix has no PR number, so the gate holds the other by its issue until the
    Pipeline's run ends, whose report concludes the Pipeline's record."""
    from diplomat_runtime import agentregistry

    calls = _spawn_recorder(monkeypatch)
    _sync(pipe, _result(_fix()))
    _poll(pipe, monkeypatch)
    assert pipe.request_one(_asked(_fix()))
    _poll(pipe, monkeypatch)
    (run,) = agentregistry.load()
    assert (len(calls), run.pipeline, _keys(pipe)) == (1, True, ["issues:o/r#12"])
    other = pipe.queued_tasks[0]
    pipe._execute_queued_task(other)
    assert pipe.error == f"{other.job.label}: an agent is already fixing this issue."
    wizards = autofix.AgentJob(kind="issues", audit_action="issues", label="Issues · #12 · deep",
                               prompt="p", pr_url=ISSUE)
    assert pipe.dispatch_agent(wizards, autofix.SOURCE_PANEL) == autofix.VERDICT_IN_FLIGHT
    assert _feed("in-flight") == ["Issues · #12 · deep - an agent is already fixing this issue"]
    assert widgets.dispatch_status_text(autofix.VERDICT_IN_FLIGHT, "T", issue=True) == (
        "An agent is already fixing this issue - see its session above.")
    _poll(pipe, monkeypatch)
    assert (len(calls), [t.id for t in pipe.queued_tasks]) == (1, ["issues:o/r#12"])
    fake_probes(monkeypatch, activity={run.run_id: ("idle", time.time() - 5)})
    pipe._settle_agents()
    assert agentregistry.load() == []
    _poll(pipe, monkeypatch)
    (run,) = agentregistry.load()
    assert (len(calls), run.pipeline, _keys(pipe)) == (2, False, [])
    fake_probes(monkeypatch, activity={run.run_id: ("idle", time.time() - 5)})
    pipe._settle_agents()
    pipe._apply_pipeline_effects(_result(_fix()), time.time() + autofix.RETRY_MAX_BACKOFF)
    assert pipe.queued_tasks == []


def test_a_starting_fix_is_left_to_its_dispatch(pipe):
    _queued_fix(pipe)
    pipe._begin_starting(pipe.queued_tasks[0])
    _sync(pipe, _result(items=(_item(writable=False),)))
    assert _keys(pipe) == ["issues:o/r#12"]


# MARK: - Records


def test_a_concluded_record_is_kept_for_thirty_days(pipe):
    """A fix whose run concluded and whose PR was closed unmerged is not asked for
    again when the issue comes back as a candidate."""
    now = time.time()
    day = 86400
    concluded = autofix.ReviewAttempt("fix", now - 10 * day, 1, concluded_at=now - 10 * day)
    stale = autofix.ReviewAttempt("fix", now - 31 * day, 1, concluded_at=now - 31 * day)
    open_old = autofix.ReviewAttempt("fix", now - 10 * day, 1)
    other = "pipeline-fix:https://github.com/o/r/issues/"
    pipe._save_attempts(PIPELINE_ATTEMPTS, {f"{other}1": concluded, f"{other}2": stale,
                                            f"{other}3": open_old})
    pipe._apply_pipeline_effects(_result(), now)
    assert pipe._load_attempts(PIPELINE_ATTEMPTS) == {f"{other}1": concluded}
    pipe._apply_pipeline_effects(_result(_fix(1)), now)
    assert _keys(pipe) == []


def test_a_fix_or_review_concluded_at_the_stamp_the_sync_owes_is_held_so():
    """Not one whose record is open, nor a review concluded at another head."""
    result = _result(_fix(), _review(), items=(_item(), _item(PR, kind="pr", stage="fast-track")))

    def holds(fix: autofix.ReviewAttempt, review: autofix.ReviewAttempt) -> list:
        return [i.get("hold") for i in pipeline.answered(result, {
            f"pipeline-fix:{ISSUE}": fix, f"pipeline-review:{PR}": review})["items"]]

    assert holds(autofix.ReviewAttempt("fix", 1.0, 1, concluded_at=2.0),
                 autofix.ReviewAttempt("abc123", 1.0, 1, concluded_at=2.0)) == [
        pipeline.fix_answered(None),
        "its review at abc123 reported back or was cancelled, so no sync asks for another at "
        "that head"]
    assert holds(autofix.ReviewAttempt("fix", 1.0, 1),
                 autofix.ReviewAttempt("old000", 1.0, 1, concluded_at=2.0)) == [None, None]


@pytest.mark.parametrize("dispatched, said", [
    ("2026-12-14T23:00:00Z", 'ended with "#398 already fixes it."'),
    # The comment is an earlier run's.
    ("2026-12-14T23:30:00Z", "reported back or was cancelled"),
])
def test_a_concluded_fixs_hold_quotes_its_run_and_start_fix_looks_past_it(pipe, dispatched, said):
    at = comms.parse_iso(dispatched).timestamp()
    pipe._save_attempts(PIPELINE_ATTEMPTS, {f"pipeline-fix:{ISSUE}": autofix.ReviewAttempt(
        "fix", at, 1, concluded_at=at + 60)})
    item = _item(outcome={"text": "#398 already fixes it.", "at": "2026-12-14T23:20:42Z"})
    held = pipe.pipeline_answered(_result(_fix(), items=(item,)))["items"][0]
    assert held["hold"] == f"its fix run {said}, so no sync asks for another: Start fix does"
    assert pipe.pipeline_fix_effect(held)["key"] == f"pipeline-fix:{ISSUE}"
    assert pipe.pipeline_fix_effect({**held, "hold": "carries the label on hold"}) is None


@pytest.mark.parametrize("teams, kept", [
    ("ENG=o/r", [f"pipeline-fix:{ISSUE}", f"pipeline-fix:{LINEAR}"]),
    # A Linear issue's root is its team's.
    ("", [f"pipeline-fix:{ISSUE}"]),
])
def test_a_sync_keeps_the_records_in_a_root_it_could_not_judge_in_full(pipe, teams, kept):
    """Read in part, or not at all (``state.json`` unreadable): it may have left their
    effects out."""
    pipe.pipeline_linear_teams_raw = teams
    lapsed = autofix.ReviewAttempt("fix", time.time() - autofix.RETRY_MAX_BACKOFF - 1, 2)
    pipe._save_attempts(PIPELINE_ATTEMPTS, {
        f"pipeline-fix:{ISSUE}": lapsed, f"pipeline-fix:{LINEAR}": lapsed,
        "pipeline-fix:https://github.com/x/y/issues/1": lapsed})
    _sync(pipe, _result(unread=("O/R",)))
    assert pipe._load_attempts(PIPELINE_ATTEMPTS) == {k: lapsed for k in kept}


def test_a_sync_prunes_the_records_of_items_it_read_in_such_a_root(pipe):
    pipe.pipeline_linear_teams_raw = "ENG=o/r"
    lapsed = autofix.ReviewAttempt("fix", time.time() - autofix.RETRY_MAX_BACKOFF - 1, 2)
    past = "pipeline-fix:https://github.com/o/r/issues/13"
    pipe._save_attempts(PIPELINE_ATTEMPTS, {
        f"pipeline-fix:{ISSUE}": lapsed, f"pipeline-fix:{LINEAR}": lapsed, past: lapsed})
    _sync(pipe, _result(unread=("O/R",), read=(ISSUE, "https://linear.app/acme/issue/ENG-12")))
    assert pipe._load_attempts(PIPELINE_ATTEMPTS) == {past: lapsed}


@pytest.mark.parametrize("switch", ["pipeline_enabled", "pipeline_fix",
                                    "pipeline_fast_track"])
def test_a_sync_a_switch_went_off_during_prunes_no_record(pipe, monkeypatch, switch):
    """It may have emitted less than it owes; the next sync prunes."""
    lapsed = autofix.ReviewAttempt("fix", time.time() - autofix.RETRY_MAX_BACKOFF - 1, 2)
    pipe._save_attempts(PIPELINE_ATTEMPTS, {f"pipeline-fix:{ISSUE}": lapsed})

    def flipped(settings, started=None):
        setattr(pipe, switch, False)
        setattr(pipe, switch, True)
        return _result()

    monkeypatch.setattr(pipeline, "tick", flipped)
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert pipe._load_attempts(PIPELINE_ATTEMPTS) == {f"pipeline-fix:{ISSUE}": lapsed}
    monkeypatch.setattr(pipeline, "tick", lambda settings, started=None: _result())
    pipe._apply_pipeline_sync(pipe._pipeline_sync_once())
    assert pipe._load_attempts(PIPELINE_ATTEMPTS) == {}


def test_a_queued_linear_fix_is_queued_again_with_the_repo_and_text_a_sync_reads(
        pipe, monkeypatch):
    """Its agent cannot read Linear: the text and the repo it is handed are all it has."""
    web = LocalRepo("o", "web", "/src/web")
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, web])
    monkeypatch.setattr("diplomat_runtime.promptcore.build_prompt", json.dumps)
    _sync(pipe, _result(_linear()))
    # As Start fix would have queued it.
    pipe.requested_work = [dataclasses.replace(pipe.requested_work[0], by_hand=True)]
    records = pipe._load_attempts(PIPELINE_ATTEMPTS)
    edited = {**_linear(), "text": "A thing\n\nIt breaks twice."}
    moved = {**edited, "repo": "o/web"}
    for effect in (edited, moved, moved):
        _sync(pipe, _result(effect, fixable=(LINEAR,)))
    [work] = pipe.requested_work
    [task] = pipe.queued_tasks
    assert (work.repo, work.config["linear"]["text"], work.by_hand) == (
        "o/web", "A thing\n\nIt breaks twice.", True)
    prompt = json.loads(task.job.prompt)
    assert (prompt["home"]["path"], prompt["linear"]["text"], task.id) == (
        "/src/web", "A thing\n\nIt breaks twice.", work.key)
    assert pipe._load_attempts(PIPELINE_ATTEMPTS) == records
    label = work.label_among(2)
    assert _feed("pipeline-fix") == [f"{label} queued"] + [
        f"{label} queued again: its repo or text changed"] * 2


def test_a_starting_linear_fix_is_not_queued_again(pipe):
    """A second ask beside it would be a second fix run."""
    _sync(pipe, _result(_linear()))
    pipe._begin_starting(pipe.queued_tasks[0])
    _sync(pipe, _result({**_linear(), "text": "A thing\n\nIt breaks twice."}))
    assert [w.config["linear"]["text"] for w in pipe.requested_work] == ["A thing\n\nIt breaks."]
    assert pipe.queued_tasks == []
    assert len(_feed("pipeline-fix")) == 1


# MARK: - The first sync


def test_pipeline_last_before_any_sync_is_no_sync(tmp_path, monkeypatch, pipe):
    _fake_core(tmp_path, monkeypatch, json.dumps({
        "at": "1970-01-01T00:00:00Z", "items": [], "graph": {"nodes": [], "edges": []},
        "effects": [], "events": [], "notices": [], "unread": [], "fixable": [], "read": []}))
    assert pipeline.last() is None
    pipe.refresh_pipeline_last()
    assert pipe.pipeline_result is None


def test_with_no_last_result_only_this_syncs_events_are_new(pipe):
    """last.json missing while the log still holds events: the log's past merges are
    not announced as if just made."""
    at = _now_iso()
    old = _event("2026-11-20T09:00:00Z", PR, "merged", "merged 0000000")
    now = _event(at, PR, "merged", "merged abc1234")
    _sync(pipe, {**_result(at=at), "events": [old, now]})
    assert _feed("pipeline-merge") == ["https://github.com/o/r/pull/7: merged abc1234"]


# MARK: - Which runs answer which records


def _run(kind: str, url: str, pipeline: bool = True) -> SimpleNamespace:
    return SimpleNamespace(kind=kind, pr_url=url, pipeline=pipeline)


def _attempt(concluded=None) -> autofix.ReviewAttempt:
    return autofix.ReviewAttempt("fix", 100.0, 1, concluded_at=concluded)


def test_a_run_concludes_only_its_own_items_record():
    attempts = {f"pipeline-fix:{ISSUE}": _attempt(),
                "pipeline-fix:https://github.com/o/r/issues/13": _attempt(),
                f"pipeline-review:{PR}": _attempt()}
    out = pipeline.concluded(attempts, [_run(autofix.QUEUE_ISSUES_ACTION, ISSUE)], 500.0)
    assert {k: a.concluded_at for k, a in out.items()} == {
        f"pipeline-fix:{ISSUE}": 500.0,
        "pipeline-fix:https://github.com/o/r/issues/13": None,
        f"pipeline-review:{PR}": None}


def test_a_review_run_concludes_its_prs_review_record():
    attempts = {f"pipeline-review:{PR}": _attempt(),
                "pipeline-fix:https://github.com/o/r/issues/7": _attempt()}
    out = pipeline.concluded(attempts, [_run(autofix.QUEUE_REVIEW_ACTION, PR)], 500.0)
    assert {k: a.concluded_at for k, a in out.items()} == {
        f"pipeline-review:{PR}": 500.0,
        "pipeline-fix:https://github.com/o/r/issues/7": None}


def test_a_run_concludes_its_items_record_keyed_by_another_link_to_it():
    """The core keys a Linear issue by its link less the title's slug."""
    key = "pipeline-fix:https://linear.app/acme/issue/ENG-12"
    out = pipeline.concluded({key: _attempt()}, [_run(autofix.QUEUE_ISSUES_ACTION, LINEAR)],
                             500.0)
    assert out[key].concluded_at == 500.0


def test_a_run_the_pipeline_did_not_dispatch_concludes_no_record():
    """A monitor's, another asker's or a wizard's."""
    attempts = {f"pipeline-review:{PR}": _attempt()}
    run = _run(autofix.QUEUE_REVIEW_ACTION, PR, pipeline=False)
    assert pipeline.concluded(attempts, [run], 500.0) == attempts


def test_a_concluded_record_is_not_dated_again_by_a_spawn():
    attempts = {f"pipeline-fix:{ISSUE}": _attempt(concluded=200.0)}
    out = pipeline.spawned(attempts, autofix.QUEUE_ISSUES_ACTION, ISSUE, 900.0)
    assert out[f"pipeline-fix:{ISSUE}"].last_dispatched_at == 100.0


def test_a_fix_running_for_another_linear_issue_is_not_this_ones(pipe, monkeypatch):
    """ENG-12's label holds "ENG-1"; only the delimited label names a run's issue."""
    row = autofix.RunningAgent(pr_number=0, label="Auto · Issues · ENG-12 · quick",
                               kind="issues", tracked=True)
    monkeypatch.setattr(Store, "running_tasks", property(lambda self: [row]))
    eng1 = {**_linear(), "identifier": "ENG-1", "url": "https://linear.app/acme/issue/ENG-1",
            "key": "pipeline-fix:https://linear.app/acme/issue/ENG-1"}
    pipe._apply_pipeline_effects(_result(eng1), time.time())
    assert _keys(pipe) == ["issues:linear:ENG-1"]


# MARK: - Ratings


def _rate(url: str = PR, number: int = 7, stamp: str = "s1", forced: bool = False,
          author: str = "carol", repo: str = "o/r") -> dict:
    return {"kind": "rate", "repo": repo, "number": number, "url": url, "stamp": stamp,
            "forced": forced, "author": author, "key": f"pipeline-rate:{url}"}


def _pr(number: int) -> str:
    return f"https://github.com/o/r/pull/{number}"


class _Rater:
    """``pipeline.rate``, each call recorded and a run held until :attr:`go` is set."""

    def __init__(self) -> None:
        self.calls: list[tuple] = []
        self.go = threading.Event()
        self.answer = {"outcome": "rated", "detail": "risk low, complexity low"}

    def __call__(self, item, stamp, *, cancel=False, started=None):
        self.calls.append((item, stamp, cancel))
        if not cancel:
            self.go.wait(10)
        return dict(self.answer)


@pytest.fixture
def rater(pipe, monkeypatch):
    QApplication.instance() or QApplication([])
    r = _Rater()
    monkeypatch.setattr(pipeline, "rate", r)
    pipe.pipeline_rate = True
    yield r
    # Its answer is delivered here, not to the next test's store.
    _finish(pipe, r)


def _finish(pipe, r: _Rater) -> None:
    """Let every held rating return and its answer reach the Qt thread."""
    r.go.set()
    assert pipe.wait_for_background() == []
    QApplication.processEvents()


def test_a_rate_effect_queues_one_rating_at_its_stamp_between_review_and_fix(pipe, rater):
    _sync(pipe, _result(_fix(), _rate(), _review(), _rate(LINEAR, 0)))
    assert [t.id for t in pipe.queued_tasks] == [
        "review:o/r#7", "rate:o/r#7", "rate:linear:ENG-12", "issues:o/r#12"]
    assert autofix.queue_band("rate:o/r#7") == 2
    task = pipe.queued_tasks[1]
    assert (task.job.kind, task.job.prompt, task.job.pr_url, task.job.attempt_stamp,
            task.job.counter, task.job.item) == ("rate", "", PR, "s1", "pipeline", None)
    assert pipe.queued_tasks[2].job.pr_url == LINEAR
    assert [w.by_hand for w in pipe.requested_work if w.action == "rate"] == [False, False]
    # It keeps no attempt record: the core retries it.
    assert all(not k.startswith("pipeline-rate:") for k in pipe._load_attempts(PIPELINE_ATTEMPTS))
    assert _feed("pipeline-rate") == ["Rating · #7 queued", "Rating · ENG-12 queued"]


def test_a_gitlab_issue_and_merge_request_of_one_number_are_two_ratings(pipe, rater,
                                                                       monkeypatch):
    """Neither replaces the other, each keeps its own stamp, and one no longer owed goes
    alone."""
    lab = "gitlab.example.com/group/sub/r"
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, LAB])
    issue, mr = _rate(LAB_ISSUE, 5, repo=lab), _rate(LAB_MR, 5, repo=lab)
    cards = (_lab_card(LAB_ISSUE, "issue", "r#5"), _lab_card(LAB_MR, "pr", "r!5"))
    _sync(pipe, _result(issue, mr, items=cards))
    _sync(pipe, _result(issue, mr, items=cards))
    assert _keys(pipe) == [f"rate:{lab}#5", f"rate:{lab}!5"]
    assert [(t.id, t.job.pr_url) for t in pipe.queued_tasks] == [
        (f"rate:{lab}#5", LAB_ISSUE), (f"rate:{lab}!5", LAB_MR)]
    assert _feed("pipeline-rate") == ["Rating · r#5 queued", "Rating · r!5 queued"]
    assert pipe.pipeline_badges() == {LAB_ISSUE: "queued", LAB_MR: "queued"}
    _sync(pipe, _result(issue, {**mr, "stamp": "s2"}))
    assert [(w.key, w.config["stamp"]) for w in pipe.requested_work] == [
        (f"rate:{lab}#5", "s1"), (f"rate:{lab}!5", "s2")]
    _sync(pipe, _result({**issue, "stamp": "s2"}))
    assert [(w.key, w.config["stamp"]) for w in pipe.requested_work] == [(f"rate:{lab}#5", "s2")]


@pytest.mark.parametrize("kind, key", [
    ("review", "review:gitlab.example.com/group/sub/r#5"),
    ("issues", "issues:gitlab.example.com/group/sub/r#5"),
    ("rate", "rate:gitlab.example.com/group/sub/r!5")])
def test_only_a_rating_keys_a_gitlab_merge_request_by_its_bang(kind, key):
    """Any other ask on one keeps the ``#`` key the monitors and Comms match it by."""
    work = autofix.RequestedWork(number=5, url=LAB_MR, author="", config={"kind": kind},
                                 repo="gitlab.example.com/group/sub/r")
    assert work.key == key
    if kind == "review":
        assert Store._comms_twin_keys(work.key) == [
            "review-req:gitlab.example.com/group/sub/r#5"]


def test_a_cycle_that_did_not_read_a_gitlab_root_starts_neither_rating_there(pipe, rater,
                                                                            monkeypatch):
    """A merge request's is read off its ``!`` as the issue's is off its ``#``."""
    _spawn_recorder(monkeypatch)
    lab = "gitlab.example.com/group/sub/r"
    monkeypatch.setattr(review, "repo_roots", lambda: [ROOT, LAB])
    pipe.auto_task_limit = 2
    _sync(pipe, _result(_rate(LAB_ISSUE, 5, repo=lab), _rate(LAB_MR, 5, repo=lab)))
    pipe._drain_queued_tasks([], closed=set(), read=[ROOT])
    assert (pipe.running_ratings, [t.id for t in pipe.queued_tasks]) == (
        [], [f"rate:{lab}#5", f"rate:{lab}!5"])
    pipe._drain_queued_tasks([], closed=set())
    assert sorted(r.url for r in pipe.running_ratings) == sorted([LAB_ISSUE, LAB_MR])


def test_a_merge_requests_rating_queued_in_a_root_taken_out_is_the_gone_roots(pipe):
    """With no ask behind it, as with an issue's."""
    assert [pipe._queued_root_gone(f"rate:gl.example.com/gone/x{mark}3") for mark in "#!"] == [
        True, True]


def test_no_rating_is_queued_while_rate_is_off_unless_rate_now_forced_it(pipe):
    _sync(pipe, _result(_rate(), _rate(_pr(8), 8, forced=True)))
    assert _keys(pipe) == ["rate:o/r#8"]
    assert [w.by_hand for w in pipe.requested_work] == [True]
    assert _feed("pipeline-rate") == ["Rating · #8 queued (Rate now)"]


def test_a_banned_authors_rating_is_not_queued(pipe, rater):
    _sync(pipe, _result(_rate(author="mallory"), _rate(_pr(8), 8)))
    assert _keys(pipe) == ["rate:o/r#8"]


def test_a_new_stamp_replaces_the_queued_rating_and_the_same_one_leaves_it(pipe, rater):
    _sync(pipe, _result(_rate()))
    _sync(pipe, _result(_rate()))
    assert [w.config["stamp"] for w in pipe.requested_work] == ["s1"]
    _sync(pipe, _result(_rate(stamp="s2")))
    assert [w.config["stamp"] for w in pipe.requested_work] == ["s2"]
    assert [(t.id, t.job.attempt_stamp) for t in pipe.queued_tasks] == [("rate:o/r#7", "s2")]
    assert _feed("pipeline-rate") == ["Rating · #7 queued", "Rating · #7 queued"]


def test_rate_now_marks_the_queued_rating_by_hand(pipe, rater):
    _sync(pipe, _result(_rate()))
    _sync(pipe, _result(_rate(forced=True)))
    assert [(w.key, w.by_hand) for w in pipe.requested_work] == [("rate:o/r#7", True)]
    assert _feed("pipeline-rate") == ["Rating · #7 queued"]


def test_rate_going_off_withdraws_the_ratings_it_queued_but_not_a_forced_one(pipe, rater):
    _sync(pipe, _result(_rate(), _rate(_pr(8), 8, forced=True)))
    pipe.pipeline_rate = False
    assert _keys(pipe) == ["rate:o/r#8"]
    assert [t.id for t in pipe.queued_tasks] == ["rate:o/r#8"]


@pytest.mark.parametrize("forced", [False, True])
def test_a_judged_sync_with_no_rating_at_its_stamp_withdraws_it(pipe, rater, forced):
    _sync(pipe, _result(_rate(forced=forced)))
    _sync(pipe, _result(_rate(forced=forced)))
    assert _keys(pipe) == ["rate:o/r#7"]
    _sync(pipe, _result())
    assert _keys(pipe) == []
    assert pipe.queued_tasks == []


def test_a_rating_in_a_root_no_sync_judged_stays(pipe, rater):
    _sync(pipe, _result(_rate()))
    _sync(pipe, _result(unread=("o/r",)))
    assert _keys(pipe) == ["rate:o/r#7"]


def test_a_rating_of_the_issue_owes_no_fix_of_it(pipe, rater):
    _queued_fix(pipe)
    _sync(pipe, _result(_rate(ISSUE, 12)))
    assert _keys(pipe) == ["rate:o/r#12"]


def test_a_rating_runs_headless_holding_a_bay_until_it_returns(pipe, rater, monkeypatch):
    calls = _spawn_recorder(monkeypatch)
    pipe.auto_task_limit = 2
    _sync(pipe, _result(_rate()))
    pipe._drain_queued_tasks([], closed=set())
    [job] = pipe.running_ratings
    assert (job.url, job.stamp, job.label, job.forced) == (PR, "s1", "Rating · #7", False)
    assert (calls, _keys(pipe), pipe.queued_tasks) == ([], [], [])
    assert (pipe._auto_tasks_running(), pipe.free_auto_slots) == (1, 1)
    assert "pipeline-rate:" + PR not in pipe._load_attempts(PIPELINE_ATTEMPTS)
    assert pipe.pipeline_badges() == {}
    pipe.pipeline_result = _result(items=(_item(PR, kind="pr", label="#7"),))
    assert pipe.pipeline_badges() == {PR: "agent"}
    # A sync landing meanwhile asks for no second one.
    _sync(pipe, _result(_rate(), items=(_item(PR, kind="pr", label="#7"),)))
    assert _keys(pipe) == []
    _finish(pipe, rater)
    assert rater.calls == [(PR, "s1", False)]
    assert (pipe.running_ratings, pipe._auto_tasks_running()) == ([], 0)


def test_a_queued_rating_badges_its_item_queued(pipe, rater):
    linear = _item(LINEAR, source="linear", label="ENG-12")
    pr = _item(PR, kind="pr", label="#7")
    _sync(pipe, _result(_rate(), _rate(LINEAR, 0), items=(pr, linear)))
    assert pipe.pipeline_badges() == {PR: "queued", LINEAR: "queued"}


@pytest.mark.parametrize("networked", [False, True])
def test_the_drain_starts_no_rating_past_the_cap(pipe, rater, monkeypatch, networked):
    """Networked, the offers behind it still go."""
    from diplomat_app import diplomacynetwork

    offered = []
    monkeypatch.setattr(diplomacynetwork, "enabled", lambda: networked)
    monkeypatch.setattr(Store, "_offer_tracked", lambda self, job, *a: (
        offered.append(job.label), diplomacynetwork.Offered("t1"))[1])
    calls = _spawn_recorder(monkeypatch)
    pipe.auto_task_limit = 1
    _sync(pipe, _result(_rate(_pr(8), 8), _rate(_pr(9), 9), _fix()))
    assert [t.id for t in pipe.queued_tasks] == ["rate:o/r#8", "rate:o/r#9", "issues:o/r#12"]
    pipe._drain_queued_tasks([], closed=set())
    assert [r.url for r in pipe.running_ratings] == [_pr(8)]
    assert calls == []
    assert [t.id for t in pipe.queued_tasks] == (
        ["rate:o/r#9", "issues:o/r#12"] if not networked else ["rate:o/r#9"])
    assert offered == ([pipe.pipeline_work(_fix()).label_among(1)] if networked else [])
    # A rating needs a bay here, whatever room the pool has.
    assert pipe._drain_has_room(0) is False


def test_a_silent_daemon_holds_no_rating_behind_its_offer(pipe, rater, monkeypatch):
    from diplomat_app import diplomacynetwork

    offered = []
    monkeypatch.setattr(diplomacynetwork, "enabled", lambda: True)
    monkeypatch.setattr(Store, "_offer_tracked", lambda self, job, *a: (
        offered.append(job.label), diplomacynetwork.Refused(diplomacynetwork.NOT_ANSWERING))[1])
    _spawn_recorder(monkeypatch)
    pipe.auto_task_limit = 2
    _sync(pipe, _result(_fix(), _rate(_pr(8), 8)))
    pipe.queued_tasks = pipe.queued_tasks[::-1]
    assert [t.id for t in pipe.queued_tasks] == ["issues:o/r#12", "rate:o/r#8"]
    pipe._drain_queued_tasks([], closed=set())
    assert len(offered) == 1
    assert [r.url for r in pipe.running_ratings] == [_pr(8)]


def test_a_rating_the_claude_window_refuses_holds_no_work_priced_in_money(pipe, rater,
                                                                         monkeypatch):
    calls = _spawn_recorder(monkeypatch)
    appconfig.set_value(appconfig.AGENT_RUNNER, "hermes")
    monkeypatch.setattr("diplomat_app.store.autobudget.enabled", lambda: True)
    monkeypatch.setattr("diplomat_app.store.autobudget.decide", lambda claude=None: autofix.Budget(
        affordable=not claude, window="week", left=0.5, needed=5.0))
    pipe.auto_task_limit = 2
    _sync(pipe, _result(_rate(_pr(8), 8), _fix()))
    assert [t.id for t in pipe.queued_tasks] == ["rate:o/r#8", "issues:o/r#12"]
    pipe._drain_queued_tasks([], closed=set())
    assert pipe.running_ratings == [] and len(calls) == 1
    pipe._offer_requested_work()
    pipe.commit_queue()
    assert [t.id for t in pipe.queued_tasks] == ["rate:o/r#8"]
    pipe._drain_queued_tasks([], closed=set())
    assert len(_feed("no-budget")) == 1, "the work that started ends no episode of the window's"


@pytest.mark.parametrize("spent", [{False}, {False, True}])
def test_a_refusal_priced_in_money_holds_no_rating_behind_it(pipe, rater, monkeypatch, spent):
    """Hermes selected, the fix dragged ahead: each currency refused is a line of its own."""
    calls = _spawn_recorder(monkeypatch)
    appconfig.set_value(appconfig.AGENT_RUNNER, "hermes")
    monkeypatch.setattr("diplomat_app.store.autobudget.enabled", lambda: True)
    monkeypatch.setattr("diplomat_app.store.autobudget.decide", lambda claude=None: autofix.Budget(
        affordable=claude not in spent, window="week", left=0.5, needed=5.0))
    pipe.auto_task_limit = 2
    _sync(pipe, _result(_rate(_pr(8), 8), _fix()))
    pipe.queued_tasks = list(reversed(pipe.queued_tasks))
    pipe._drain_queued_tasks([], closed=set())
    assert calls == []
    assert [r.url for r in pipe.running_ratings] == ([] if True in spent else [_pr(8)])
    assert len(_feed("no-budget")) == len(spent)


def test_a_rating_the_claude_window_refuses_holds_no_offer_behind_it(pipe, rater, monkeypatch):
    from diplomat_app import diplomacynetwork

    offered = []
    monkeypatch.setattr(diplomacynetwork, "enabled", lambda: True)
    monkeypatch.setattr(Store, "_offer_tracked", lambda self, job, *a: (
        offered.append(job.label), diplomacynetwork.Offered("t1"))[1])
    _spawn_recorder(monkeypatch)
    monkeypatch.setattr("diplomat_app.store.autobudget.enabled", lambda: True)
    monkeypatch.setattr("diplomat_app.store.autobudget.decide", lambda claude=None: autofix.Budget(
        affordable=False, window="week", left=0.5, needed=5.0))
    _sync(pipe, _result(_rate(_pr(8), 8), _fix()))
    pipe._drain_queued_tasks([], closed=set())
    assert pipe.running_ratings == [] and len(_feed("no-budget")) == 1
    assert offered == [pipe.pipeline_work(_fix()).label_among(1)]


def test_a_rating_counts_the_runs_executed_here_for_the_network(pipe, rater, monkeypatch):
    from diplomat_app import diplomacynetwork
    from diplomat_runtime import network

    monkeypatch.setattr(diplomacynetwork, "enabled", lambda: True)
    pipe.network_state = network.Snapshot(runs=(network.Run(run_id="r1", state="running"),
                                                network.Run(run_id="r0", state="finished")))
    pipe.auto_task_limit = 2
    _sync(pipe, _result(_rate(_pr(8), 8), _rate(_pr(9), 9)))
    pipe._drain_queued_tasks([], closed=set())
    assert [r.url for r in pipe.running_ratings] == [_pr(8)]
    assert [t.id for t in pipe.queued_tasks] == ["rate:o/r#9"]
    assert (pipe._auto_tasks_running(), pipe._drain_has_room(0)) == (2, False)


@pytest.mark.parametrize("hold", ["budget", "disk", "queue"])
def test_a_rating_is_held_by_the_budget_the_disk_and_auto_execute(pipe, rater, monkeypatch,
                                                                    hold):
    """The network switch on, as it is not for them."""
    from diplomat_app import diplomacynetwork
    from diplomat_runtime import diskfloor

    monkeypatch.setattr(diplomacynetwork, "enabled", lambda: True)
    asked = []
    if hold == "budget":
        # Hermes selected: a rating is still priced in the Claude Code window.
        appconfig.set_value(appconfig.AGENT_RUNNER, "hermes")
        monkeypatch.setattr("diplomat_app.store.autobudget.enabled", lambda: True)
        monkeypatch.setattr("diplomat_app.store.autobudget.decide",
                            lambda claude=None: (asked.append(claude), autofix.Budget(
                                affordable=False, window="week", left=0.5, needed=5.0))[1])
    elif hold == "disk":
        monkeypatch.setattr(Store, "_lowest_disk",
                            staticmethod(lambda: diskfloor.Reading("/v", 1, 2)))
    else:
        pipe.queue_auto_run = False
    _sync(pipe, _result(_rate()))
    pipe._drain_queued_tasks([], closed=set())
    assert (rater.calls, pipe.running_ratings, _keys(pipe)) == ([], [], ["rate:o/r#7"])
    feed = {"budget": "no-budget", "disk": "low-disk", "queue": "queue-run"}[hold]
    assert len(_feed(feed)) == (hold != "queue")
    assert asked == ([True] if hold == "budget" else [])


def test_execute_now_starts_a_held_rating(pipe, rater):
    pipe.queue_auto_run = False
    _sync(pipe, _result(_rate()))
    pipe._execute_queued_task(pipe.queued_tasks[0])
    assert [r.url for r in pipe.running_ratings] == [PR]
    assert _feed("queue-run") == ["Rating · #7 — started ahead of the task cap"]


def test_cancel_drops_the_rating_and_cancels_it_in_the_core(pipe, rater):
    _sync(pipe, _result(_rate()))
    assert pipe.pipeline_cancel_help(pipe.queued_tasks[0].job) == (
        "Drop this rating from the queue without running it. The pipeline does not ask for it "
        "again; Rate now on the Pipeline screen does.")
    pipe.cancel_requested_work("rate:o/r#7")
    assert (_keys(pipe), pipe.queued_tasks) == ([], [])
    assert pipe.wait_for_background() == []
    assert rater.calls == [(PR, "s1", True)]
    assert _feed("queue-cancel") == ["Rating · #7 — cancelled, not run"]
    assert _feed("pipeline-rate") == ["Rating · #7 queued"]


def _core_job(tmp_path, monkeypatch) -> tuple:
    """A rating job of ``PR`` at ``s1`` for the real core, as a sync leaves it (named as
    ``PipelineRateJob.name`` names it), and the mark a ``claude`` it runs leaves."""
    ran = tmp_path / "claude-ran"
    claude = tmp_path / "claude"
    rating = json.dumps({"type": "result", "is_error": False, "structured_output": {
        "risk": "low", "complexity": "low", "why": "one line"}})
    claude.write_text(f"#!/bin/sh\ntouch {ran}\necho '{rating}'\n")
    claude.chmod(0o755)
    monkeypatch.setenv("DIPLOMAT_CLAUDE", str(claude))
    name = 0xcbf29ce484222325
    for b in PR.encode():
        name = ((name ^ b) * 0x100000001b3) % 2 ** 64
    jobs = tmp_path / "pipeline" / "rate"
    jobs.mkdir(parents=True)
    (jobs / f"{name:x}-s1.job.json").write_text(json.dumps(
        {"item": PR, "stamp": "s1", "model": "sonnet", "prompt": "p", "input": "i",
         "cwd": str(tmp_path)}))
    return jobs / f"{name:x}-s1.answer.json", ran


@pytest.mark.skipif(not os.environ.get("DIPLOMAT_CORE_BIN"), reason="DIPLOMAT_CORE_BIN not set")
def test_a_cancel_through_the_real_core_runs_nothing(pipe, tmp_path, monkeypatch):
    answer, ran = _core_job(tmp_path, monkeypatch)
    pipe.pipeline_rate = True
    _sync(pipe, _result(_rate()))
    pipe.cancel_requested_work("rate:o/r#7")
    assert pipe.wait_for_background(30) == []
    assert not ran.exists()
    assert json.loads(answer.read_text())["cancelled"] is True
    assert _feed("pipeline-rate") == ["Rating · #7 queued"]


@pytest.mark.skipif(not os.environ.get("DIPLOMAT_CORE_BIN"), reason="DIPLOMAT_CORE_BIN not set")
def test_a_rating_runs_through_the_real_core(pipe, tmp_path, monkeypatch):
    QApplication.instance() or QApplication([])
    answer, ran = _core_job(tmp_path, monkeypatch)
    pipe.pipeline_rate = True
    _sync(pipe, _result(_rate()))
    pipe._drain_queued_tasks([], closed=set())
    assert pipe.wait_for_background(30) == []
    QApplication.processEvents()
    assert ran.exists()
    assert json.loads(answer.read_text())["status"] == 0
    assert _feed("pipeline-rate") == ["Rating · #7 queued",
                                      "Rating · #7 rated: low risk, low complexity"]


def test_a_cancel_the_core_could_not_make_is_logged(pipe, rater):
    rater.answer = {"error": "diplomat-core pipeline-rate failed"}
    _sync(pipe, _result(_rate()))
    pipe.cancel_requested_work("rate:o/r#7")
    assert pipe.wait_for_background() == []
    assert _feed("pipeline-rate")[1:] == [
        "Rating · #7 was not cancelled: diplomat-core pipeline-rate failed"]


@pytest.mark.parametrize("answer, line", [
    ({"outcome": "rated", "detail": "risk low"}, "Rating · #7 rated: risk low"),
    ({"outcome": "failed", "detail": "claude timed out"},
     "Rating · #7 was not rated: claude timed out"),
    ({"error": "core gone"}, "Rating · #7 was not rated: core gone"),
    ({"outcome": "answered", "detail": ""}, None),
    ({"outcome": "superseded", "detail": ""}, None),
])
def test_a_returned_rating_logs_its_outcome_and_frees_its_bay(pipe, rater, monkeypatch,
                                                                answer, line):
    forward, syncs = [], []
    monkeypatch.setattr(Store, "_bring_poll_forward", lambda self, load: forward.append(load))
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: syncs.append(1))
    rater.answer = answer
    _sync(pipe, _result(_rate()))
    pipe._drain_queued_tasks([], closed=set())
    forward.clear()
    _finish(pipe, rater)
    assert _feed("pipeline-rate")[1:] == ([line] if line else [])
    assert (pipe.running_ratings, forward, syncs) == ([], [0], [])


def test_a_forced_rating_starts_a_sync_as_it_returns(pipe, rater, monkeypatch):
    syncs = []
    monkeypatch.setattr(Store, "run_pipeline_sync_async", lambda self: syncs.append(1))
    _sync(pipe, _result(_rate(forced=True)))
    pipe._drain_queued_tasks([], closed=set())
    assert [r.forced for r in pipe.running_ratings] == [True]
    assert syncs == []
    _finish(pipe, rater)
    assert syncs == [1]


def test_quit_stops_each_ratings_core(pipe, rater, monkeypatch):
    stopped = []
    monkeypatch.setattr(promptcore, "stop", lambda proc: stopped.append(proc))

    def rate(item, stamp, *, cancel=False, started=None):
        started("core")
        rater.go.wait(10)
        return {"outcome": "rated", "detail": ""}

    monkeypatch.setattr(pipeline, "rate", rate)
    _sync(pipe, _result(_rate()))
    pipe._drain_queued_tasks([], closed=set())
    deadline = time.monotonic() + 5
    while not any(r.proc for r in pipe.running_ratings) and time.monotonic() < deadline:
        time.sleep(0.01)
    pipe.stop_pipeline_sync()
    assert stopped == ["core"]
