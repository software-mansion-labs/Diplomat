"""What each row of ``settings.json`` binds on Linux: the Store attribute its id names
(:func:`settingsdata.attr`), what a write starts, the options an ``optionsFrom`` names,
the values of its ``{tokens}``, and the live lines a page and a row draw. Pinned to the
file by ``tests/test_settings_view.py``.
"""

from __future__ import annotations

import os
import shutil
import time
from collections.abc import Callable
from typing import NamedTuple

from diplomat_runtime import apiwatch, autofix, comms, pipeline, review, runner, usagescan
from diplomat_runtime.models import Fmt

from . import settingsdata
from .devicesview import allocator_pill, allocator_summary
from .networkview import hours_note
from .settingsdata import Row, attr
from .store import Store, tools

NORMAL, WARN, BAD = "normal", "warn", "bad"


class Line(NamedTuple):
    """A live line: a page's state or a row's status."""

    text: str
    tone: str = NORMAL


def plural(n: int, word: str) -> str:
    return f"{n} {word}{'' if n == 1 else 's'}"


# MARK: writes


def _poll_when_on(store: Store, _old, new) -> None:
    if new:
        store.run_autofix_poll_async()


def _sync_when_on(store: Store, _old, new) -> None:
    """A switch turned on acts at once, not a sync period later."""
    if new:
        store.run_pipeline_sync_async()


def _sync_when_wider(store: Store, old, new) -> None:
    if pipeline.MIRROR_SCOPES.index(str(new)) > pipeline.MIRROR_SCOPES.index(str(old)):
        store.run_pipeline_sync_async()


#: What a write starts beyond the setting itself, given the store, the old value and
#: the new. Not in the setters: a render or a test seeding a setting must start no poll.
KICKS: dict[str, Callable[[Store, object, object], None]] = {
    **dict.fromkeys(("prAutofixEnabled", "prAutofixConflicts", "prAutofixCI",
                     "prAutofixThreads", "reviewRequestsEnabled", "diplomatCommentsEnabled",
                     "queueAutoRun"), _poll_when_on),
    "apiWatchEnabled": lambda st, _o, new: new and st.run_apiwatch_poll_async(),
    "commsEnabled": lambda st, _o, new: new and st.run_comms_poll_async(),
    **dict.fromkeys(("pipelineEnabled", "pipelineRate", "pipelineMirrorGitHub",
                     "pipelineMirrorGitLab", "pipelineMirrorLinear", "pipelineFix",
                     "pipelineFastTrack", "pipelineMerge", "pipelineFracture"), _sync_when_on),
    "pipelineMirrorScope": _sync_when_wider,
    # A runner picked again is looked for again: it may have been installed since.
    "agentRunner": lambda _st, _old, _new: forget_probes(),
}

#: Settings written through a Store method rather than their property.
WRITERS: dict[str, Callable[[Store, object], None]] = {
    # Starts or stops the daemon, so a fixture reading the switch must not.
    "networkEnabled": lambda st, on: st.set_network_enabled(bool(on)),
}


def refused(exc: OSError) -> str:
    """What a row says when the disk refused its write: everything reads that file, so
    the control has moved and the setting has not."""
    return (f"Couldn't save that change ({exc.strerror or exc}), so it has no effect. "
            "Set it again once the disk has room.")


def read(store: Store, setting_id: str):
    return getattr(store, attr(setting_id))


def write(store: Store, setting_id: str, value) -> str:
    """Set ``setting_id`` through the Store and start what it starts. Returns "" or why
    the disk refused it."""
    old = read(store, setting_id)
    if value == old:
        return ""
    try:
        if setting_id in WRITERS:
            WRITERS[setting_id](store, value)
        else:
            setattr(store, attr(setting_id), value)
    except OSError as exc:
        return refused(exc)
    if (kick := KICKS.get(setting_id)) is not None:
        kick(store, old, value)
    return ""


def _connect_provider(store: Store) -> str:
    try:
        review.open_terminal(runner.setup_command(), store.terminal)
    except review.SpawnError as exc:
        return f"Could not open a terminal: {exc}"
    return ""


#: A row's ``actions`` buttons: each returns "" or what went wrong.
ACTIONS: dict[str, Callable[[Store], str]] = {
    "connectProvider": _connect_provider,
}


# MARK: options, tokens


#: An ``optionsFrom``'s ``(value, label, enabled)`` options.
OPTIONS_FROM: dict[str, Callable[[Store], list[tuple[object, str, bool]]]] = {
    "reviewDepths": lambda _st: [(d, d.capitalize(), True) for d in review.depth_ids()],
    "budgetConfidence": lambda _st: [(level, f"{level}%", True)
                                     for level in sorted(autofix.BUDGET_CONFIDENCE_Z)],
    # A terminal this machine lacks is listed, and cannot be picked.
    "terminals": lambda _st: [(t.key, t.title, t.is_installed) for t in review.TERMINALS],
}


def options(store: Store, row: Row) -> list[tuple[object, str, bool]]:
    if "optionsFrom" in row.spec:
        found = OPTIONS_FROM[row.spec["optionsFrom"]](store)
    else:
        found = [(o["value"], o["label"], True) for o in row.spec["options"]]
    if "empty" in row.spec:
        found = [(row.spec["empty"], row.spec["emptyLabel"], True), *found]
    return found


def _pipeline_labels(key: str) -> str:
    value = pipeline.tunables().get(key)
    return ", ".join(value) if isinstance(value, list) else ""


def _rater(key: str) -> Callable[[Store], str]:
    return lambda _st: str((pipeline.tunables().get("rater") or {}).get(key, ""))


#: The values of the ``{tokens}`` placeholders and long texts hold.
TOKENS: dict[str, Callable[[Store], str]] = {
    "me": lambda st: st.me or "your GitHub login",
    "runner": lambda st: runner.LABELS.get(st.agent_runner, st.agent_runner),
    "nudge": lambda _st: apiwatch.CONTINUE_MESSAGE,
    "defaultRepo": lambda _st: review.default_repo_path(),
    "pipelineIssueModel": _rater("model"),
    "pipelinePRModel": _rater("prModel"),
    "pipelineSkipLabels": lambda _st: _pipeline_labels("triageLabels"),
    "pipelineStopLabels": lambda _st: _pipeline_labels("stopLabels"),
    "commsModel": lambda _st: comms.default_model(),
}


def fill(store: Store, text: str) -> str:
    return settingsdata.fill(text, {t: TOKENS[t](store) for t in settingsdata.tokens(text)})


# MARK: what a row is drawn as, beyond settings.json


#: Rows drawn only while this holds as well as their ``showIf``.
SHOW: dict[str, Callable[[Store], bool]] = {
    # One account has nothing to choose between.
    "claudeAccountStrategy": lambda st: len(st.claude_accounts) > 1,
}

#: Rows live only while this holds as well as their ``enableIf``.
ENABLE: dict[str, Callable[[Store], bool]] = {
    "pipelineMirrorScope": lambda st: (st.pipeline_mirror_github or st.pipeline_mirror_gitlab
                                       or st.pipeline_mirror_linear),
}


# MARK: live lines


#: The script under ``install/`` each startup switch installs and removes.
_STARTUP_SCRIPTS = {"openAtLogin": "login-entry", "reopenAfterCrash": "watchdog",
                    "autoUpdate": "autoupdate"}


def _startup_failed(setting_id: str) -> Callable[[Store], Line | None]:
    def line(st: Store) -> Line | None:
        said = [s for s in st.startup_error.splitlines()
                if s.split(":", 1)[0].removesuffix(".sh").endswith(_STARTUP_SCRIPTS[setting_id])]
        return Line("\n".join(said), BAD) if said else None
    return line


_runner_found: dict[str, str | None] = {}


def forget_probes() -> None:
    """Look for the runner's CLI again on the next read."""
    _runner_found.clear()


def _runner_missing(st: Store) -> Line | None:
    """A missing CLI is otherwise near-silent: the window opens, the shell prints
    "command not found", and the run finishes in a second having done nothing."""
    chosen = st.agent_runner
    if chosen not in _runner_found:
        # OpenCode's is resolved through the user's shell, as its spawns are, which may
        # name another install than this app's PATH.
        _runner_found[chosen] = (usagescan.opencode_binary() if chosen == runner.OPENCODE
                                 else shutil.which(chosen))
    if _runner_found[chosen]:
        return None
    if chosen == runner.OPENCODE:
        return Line(f"Neither your login shell nor this app's PATH has an {chosen} "
                    "executable. Check it if agents finish at once having done nothing.",
                    WARN)
    return Line(f"{chosen} is not on this app's PATH. Agents run under your login shell, "
                "so an install only your shell's startup files add still works; check it if "
                "agents finish at once having done nothing.", WARN)


def _no_tmux(st: Store) -> Line | None:
    if shutil.which("tmux"):
        return None
    if st.agent_headless:
        return Line("Headless needs tmux. Until it is installed agents open in a window.", WARN)
    return Line("Headless needs tmux, which is not installed.")


def _terminal(st: Store) -> Line | None:
    chosen, resolved = st.terminal, review.resolved(st.terminal)
    if resolved.key == chosen.key:
        return None
    return Line(f"{chosen.title} is not installed, so agents open in {resolved.title}.", WARN)


def _live(status: dict | None) -> bool:
    return bool(status) and time.time() - status.get("updatedAt", 0) < 15 * 60


def _apiwatch(st: Store) -> Line | None:
    count = st.api_watch_continues
    if not st.api_watch_enabled:
        return Line(f"{count} continued so far") if count else None
    status = st.apiwatch_status
    if status is not None and not status.get("tmux", True):
        return Line("tmux is not installed. This watches tmux panes: install it and run "
                    "agents inside it.", WARN)
    said = (f"Watching {plural(status.get('watching', 0), 'pane')}" if _live(status)
            else "No scan yet")
    return Line(said + (f" · {count} continued so far" if count else ""))


def _env_wins(env: str, secs: Callable[[], float]) -> Callable[[Store], Line | None]:
    def line(_st: Store) -> Line | None:
        if not os.environ.get(env):
            return None
        return Line(f"${env} wins over this: every {Fmt.duration(secs())}.", WARN)
    return line


def _autofix_secs() -> float:
    from .app import autofix_poll_secs

    return autofix_poll_secs(0)


def _autofix_error(st: Store) -> Line | None:
    err = st.autofix_poll_error
    return Line(f"Polls failing: {err}", BAD) if err and st.pr_autofix_enabled else None


def _reviews_owed(st: Store) -> Line | None:
    owed, handled = st.unaddressed_reviews, st.review_requests_handled
    if st.review_requests_enabled and owed > 0:
        return Line(f"{plural(owed, 'review')} owed, retried until it lands", WARN)
    if handled:
        return Line(f"{plural(handled, 'review')} delivered so far")
    return None


def _depth(st: Store) -> Line:
    depth = review.depth_by_id(st.auto_review_default_depth)
    return Line(f"{depth['title']}: {depth['blurb']}")


def _linear_teams(st: Store) -> Line | None:
    teams, bad = pipeline.parse_linear_teams(st.pipeline_linear_teams_raw)
    if bad:
        return Line(f"Not KEY=owner/repo, so not tracked: {', '.join(bad)}", BAD)
    if not teams:
        return Line("None: the repos above only")
    return Line(" · ".join(f"{t['key']} → {t['repo']}" for t in teams))


def _hours(st: Store) -> Line | None:
    note = hours_note(st.network_required_minimum_h, st.network_maximum_accepted_h)
    return Line(note, WARN) if note and st.network_enabled else None


#: A row's status line. A custom row's comes from its editor.
STATUS: dict[str, Callable[[Store], Line | None]] = {
    **{k: _startup_failed(k) for k in _STARTUP_SCRIPTS},
    "agentRunner": _runner_missing,
    "agentHeadless": _no_tmux,
    "terminalChoice": _terminal,
    "apiWatchEnabled": _apiwatch,
    "githubPollMinutes": _env_wins("DIPLOMAT_AUTOFIX_SECS", _autofix_secs),
    "prAutofixEnabled": _autofix_error,
    "reviewRequestsEnabled": _reviews_owed,
    "autoReviewDefaultDepth": _depth,
    "pipelineEnabled": lambda st: (Line(st.pipeline_error, BAD)
                                   if st.pipeline_enabled and st.pipeline_error else None),
    "pipelineSyncMinutes": _env_wins(pipeline.SECS_ENV, lambda: pipeline.sync_secs(0)),
    "pipelineLinearTeamsRaw": _linear_teams,
    "commsEnabled": lambda st: (Line(st.comms_error, BAD)
                                if st.comms_enabled and st.comms_error else None),
    "commsPollMinutes": _env_wins("DIPLOMAT_COMMS_SECS", lambda: comms.poll_secs(0)),
    "networkMaximumAcceptedH": _hours,
}


def _general(st: Store) -> Line:
    me = st.effective_me
    return Line(f"Working as @{me}") if me else Line("gh is not signed in", WARN)


def _agents(st: Store) -> Line:
    label = runner.LABELS.get(st.agent_runner, st.agent_runner)
    n = len(st.claude_accounts)
    return Line(f"{label} · {plural(n, 'account')}" if st.agent_runner == runner.CLAUDE and n
                else label)


def root_problem(path: str, root) -> str:
    """Why a picked path is no usable root, or "" for none. A relative one gets its
    own: an "is it a checkout?" stat would be judged against THIS process's working
    directory while the spawn's ``cd`` runs in the terminal's. Mirrors
    ``RepoPaths.rootState`` in Swift."""
    where = os.path.expanduser(path)
    if not os.path.isabs(where):
        return "Not an absolute path"
    if not os.path.isdir(where):
        return "Folder not found"
    if not os.path.exists(os.path.join(where, ".git")):
        return "Not a git checkout"
    return "" if root else "No GitHub or GitLab remote, or a repo listed above"


def _repos(st: Store) -> Line:
    if os.environ.get("DIPLOMAT_REPO"):
        return Line(f"DIPLOMAT_REPO is set, so agents work in {review.repo_path()} alone", WARN)
    roots, others = len(review.repo_roots()), st.local_checkouts
    lost = sum(not c.slug for c in others)
    return Line(plural(roots, "repo")
                + (f" · {plural(len(others), 'other checkout')}" if others else "")
                + (f", {lost} naming no repo" if lost else ""), WARN if lost else NORMAL)


def _work(st: Store) -> Line:
    cap = f"at most {st.auto_task_limit} at a time"
    if not (st.pr_autofix_enabled or st.review_requests_enabled
            or st.diplomat_comments_enabled):
        return Line(f"Nothing starts on its own from GitHub · {cap}")
    if st.autofix_poll_error:
        return Line("GitHub polls failing", BAD)
    status = st.autofix_status
    if _live(status):
        return Line(f"Watching {plural(status.get('watching', 0), 'PR')} · {cap}")
    return Line(f"No poll yet · {cap}", WARN)


def _reviews(st: Store) -> Line:
    if not st.review_requests_enabled:
        return Line("Off: requests wait in the queue")
    authors = st.review_allowlist
    return Line(f"On · from {plural(len(authors), 'author')}" if authors else "On · from anyone")


def _budget(st: Store) -> Line:
    return (Line(f"On · a task starts only if it fits with {st.auto_budget_confidence}% "
                 "confidence") if st.auto_budget_gate else Line("Off"))


def _pipeline(st: Store) -> Line:
    if not st.pipeline_enabled:
        return Line("Off")
    if st.pipeline_error:
        return Line(st.comms_snippet(st.pipeline_error, 80), BAD)
    if st.pipeline_syncing:
        return Line("Syncing…")
    if st.pipeline_result is None:
        return Line("No sync yet")
    n = len(st.pipeline_result.get("items") or [])
    every = Fmt.duration(pipeline.sync_secs(st.pipeline_sync_minutes))
    return Line(f"{plural(n, 'item')} · syncs every {every}")


def _slack(st: Store) -> Line:
    if not st.comms_enabled:
        return Line("Off")
    if st.comms_error:
        return Line(st.comms_snippet(st.comms_error, 80), BAD)
    handle = (st.comms_identity or {}).get("handle")
    return Line(f"Watching @{handle}" if handle else "Watching")


def _devices(st: Store) -> Line:
    text, tint = allocator_pill(st.allocator_install)
    if allocator_summary()[1] is not None:
        return Line("The allocator cannot run here", WARN)
    said = {"checking…": "Checking the allocator…", "not installed": "Not installed"}
    return Line(said.get(text) or f"Allocator {text}",
                WARN if (st.allocator_install or {}).get("outdated") else NORMAL)


def _network(st: Store) -> Line:
    if not st.network_enabled:
        return Line("Off: every job runs in a terminal on this machine")
    if st.network_answered is False:
        return Line("On · the daemon is not answering", WARN)
    return Line("On")


def _panel(st: Store) -> Line:
    shown = sum(1 for t in tools() if t.id not in st.hidden_tools)
    return Line(f"{shown} of {len(tools())} cards shown")


#: A page's state line, under its blurb.
PAGE_STATE: dict[str, Callable[[Store], Line | None]] = {
    "general": _general,
    "agents": _agents,
    "repos": _repos,
    "work": _work,
    "reviews": _reviews,
    "budget": _budget,
    "pipeline": _pipeline,
    "slack": _slack,
    "devices": _devices,
    "network": _network,
    "panel": _panel,
}


# MARK: a row's value in a few words, for search


def value_text(store: Store, row: Row) -> str:
    control = row.control
    if control == "custom":
        return ""
    if control == "checks":
        on = sum(bool(read(store, item)) for item, _label in row.items)
        return f"{on} of {len(row.items)}"
    value = read(store, row.id)
    if control == "toggle":
        return "On" if value else "Off"
    if control in ("segmented", "menu"):
        return next((label for v, label, _ in options(store, row) if v == value), str(value))
    if control == "slider":
        return settingsdata.slider_text(row, round(value))
    if control == "number":
        return settingsdata.number_text(row, value)
    return value or fill(store, row.spec.get("placeholder", ""))