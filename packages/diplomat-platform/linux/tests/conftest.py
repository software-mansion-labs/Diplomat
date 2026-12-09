"""Shared pytest setup: import path + QSettings and Qt-lifetime isolation.

Every test that builds a Store must never touch the user's real QSettings
(a user who e.g. hid tools would otherwise change test outcomes — and tests
would scribble on their live config). Redirect all QSettings to a per-test
temp dir before anything constructs one.

Qt object lifetime is isolated the same way: a test that builds a widget with
a running QTimer (the panel does) must not let that timer outlive the
test. All tests share one process-wide QApplication, so a leaked QTimer fires
into freed memory during a *later* test's ``processEvents`` — a segfault whose
victim depends on ordering. Draining leftover widgets after each test keeps
that from leaking across the boundary.

The host's agent launchers are fenced off for the same reason: a test that
reaches a dispatch path is running on the operator's own machine, where a spawn
opens a real terminal and turns a stub prompt loose in their checkout.
"""

from __future__ import annotations

import os
import subprocess
import sys
import time
import urllib.request

import pytest

_HERE = os.path.dirname(os.path.abspath(__file__))
_LINUX_DIR = os.path.dirname(_HERE)
_PACKAGES = os.path.dirname(os.path.dirname(_LINUX_DIR))
sys.path.insert(0, _LINUX_DIR)
# The shared runtime, which the applet's own ``__init__`` would put here anyway —
# spelled out because plenty of these tests import ``diplomat_runtime`` without ever
# touching ``diplomat_app``.
sys.path.insert(0, os.path.join(_PACKAGES, "diplomat-runtime"))

from PySide6.QtCore import QCoreApplication, QEvent, QSettings  # noqa: E402
from PySide6.QtWidgets import QApplication  # noqa: E402


@pytest.fixture(autouse=True)
def isolated_qsettings(tmp_path):
    """Point QSettings at a fresh temp dir for the duration of each test."""
    QSettings.setDefaultFormat(QSettings.Format.IniFormat)
    QSettings.setPath(
        QSettings.Format.IniFormat, QSettings.Scope.UserScope, str(tmp_path)
    )
    yield


@pytest.fixture(autouse=True)
def no_host_agent_spawn(monkeypatch):
    """Fail loudly instead of launching a real agent on the machine running the tests.

    ``review.spawn`` is the path that detaches a terminal window or tmux session
    running ``claude`` in :func:`review.repo_path` - the operator's own checkout, with their
    credentials. A test that reaches a dispatch path without stubbing it therefore
    turns a *stub* prompt into a live agent in a real repo, and the suite still
    passes green because the spawn is fire-and-forget. Tests that exercise dispatch
    stub the spawner themselves (see ``_spawn_recorder`` in test_autofix.py); this is
    the backstop for the ones that reach it by accident.
    """
    from diplomat_runtime import review

    def refuse(*args, **kwargs):
        raise AssertionError(
            "a test reached a real agent launch — stub the spawner "
            "(see _spawn_recorder in tests/test_autofix.py)"
        )

    monkeypatch.setattr(review, "spawn", refuse)
    yield


@pytest.fixture(autouse=True)
def no_host_window_closed(monkeypatch):
    """Close no tmux window on the machine running the tests, and yield the real
    ``(kill_session, kill_window_for_tty)`` for the tests of those two.

    Every automatic run a test retires on its own turn report has its window closed
    (:meth:`Store._close_finished_windows`), and the fixtures' ttys (``pts/3``) are
    real ones on a Linux box. Both routes answer "nothing closed" here, as on a machine
    with no tmux; a test about the close says what it closed itself (``_killed`` in
    test_autofix.py).
    """
    from diplomat_runtime import tmuxwatch

    real = (tmuxwatch.kill_session, tmuxwatch.kill_window_for_tty)
    monkeypatch.setattr(tmuxwatch, "kill_session", lambda name: False)
    monkeypatch.setattr(tmuxwatch, "kill_window_for_tty", lambda tty: False)
    yield real


@pytest.fixture(autouse=True)
def private_tmux_server(monkeypatch):
    """Give every tmux the suite reaches a socket directory of its own.

    Otherwise a test lists, kills and types into whatever server ``tmux`` reaches,
    which is the operator's own when the suite runs inside their tmux, and the readers
    unlink stale ``diplomat-`` sockets in the operator's socket directory. ``/tmp``
    because a tmux socket path is capped at 108 bytes."""
    import shutil
    import tempfile

    sockets = tempfile.mkdtemp(prefix="dpt-", dir="/tmp")
    monkeypatch.delenv("TMUX", raising=False)
    monkeypatch.delenv("TMUX_PANE", raising=False)
    monkeypatch.setenv("TMUX_TMPDIR", sockets)
    yield
    servers = os.path.join(sockets, f"tmux-{os.getuid()}")
    if shutil.which("tmux") and os.path.isdir(servers):
        # By socket: a test that set $TMUX would otherwise name the server killed.
        for name in os.listdir(servers):
            subprocess.run(["tmux", "-S", os.path.join(servers, name), "kill-server"],
                           capture_output=True, check=False)
    shutil.rmtree(sockets, ignore_errors=True)


@pytest.fixture(autouse=True)
def outside_a_user_service(tmp_path, monkeypatch):
    """Launch a tray the plain way whatever cgroup the suite runs in.

    From a user manager's service :func:`selfupdate.relaunch` goes through
    ``systemd-run --user``, which cannot reach the manager from the scratch
    ``XDG_RUNTIME_DIR`` the launching tests set. The tests about that path pick the
    cgroup themselves."""
    from diplomat_app import selfupdate

    monkeypatch.setattr(selfupdate, "_CGROUP_FILE", tmp_path / "no-cgroup")
    yield


@pytest.fixture(scope="session", autouse=True)
def no_github_reads():
    """Fail loudly instead of shelling out to the real ``gh``.

    Every GitHub read in the applet funnels through :func:`gh.run`, and a test that
    reaches it is a test whose answer depends on the operator's own PRs, their auth,
    and the network — green here, red on a runner with no ``GH_TOKEN``, and slow and
    rate-limit-consuming in both. It is easy to reach by accident: one poll drives
    every monitor, so stubbing one monitor's fetch leaves the others' live.

    Tests that mean to exercise a fetch stub ``autofixmonitor.fetch_*`` (or
    ``models.API``) themselves; this is the backstop for the ones that don't.

    Session-wide and never undone: a poll a test started on a daemon thread outlives
    it, and ``gh.graphql`` swallows this refusal and retries 0.8 s later, by when a
    per-test patch is gone.
    """
    from diplomat_runtime import gh

    def refuse(args, timeout=60.0):
        raise AssertionError(
            f"a test reached the real `gh` ({' '.join(args[:2])}…) — stub the fetch "
            "it goes through (autofixmonitor.fetch_snapshots / fetch_review_requests "
            "/ fetch_closed_prs / fetch_open_issues)"
        )

    gh.run = refuse


@pytest.fixture(scope="session", autouse=True)
def no_gitlab_reads():
    """:func:`no_github_reads` for ``glab``: every GitLab read funnels through
    :func:`glab.run`."""
    from diplomat_runtime import glab

    def refuse(args, timeout=60.0):
        raise AssertionError(f"a test reached the real `glab` ({' '.join(args[:4])}…)")

    glab.run = refuse


@pytest.fixture(autouse=True)
def isolated_glab_config(tmp_path, monkeypatch):
    """An empty glab config, so which hosts count as GitLab never depends on the hosts
    the operator's glab is signed in to (:func:`localrepos.gitlab_hosts`)."""
    (tmp_path / "glab").mkdir()
    (tmp_path / "glab" / "config.yml").write_text("")
    monkeypatch.setenv("GLAB_CONFIG_DIR", str(tmp_path / "glab"))
    yield


@pytest.fixture(autouse=True)
def nothing_closed(monkeypatch):
    """Answer the poll's closed-PR read with "nothing has closed", and yield the real
    function for the one test that is about the read itself.

    The third fetch of a cycle, and the only one whose neutral answer is not the one a
    missing stub gives: unreachable, it reads as a poll failure and stands the whole
    drain down (:meth:`Store._fetch_my_prs`), which would silently take the queue
    out of every test that is not about closure. An empty set is what those were
    written against; a test about a PR leaving the open state names the numbers itself.
    """
    from diplomat_app import autofixmonitor

    real = autofixmonitor.fetch_closed_prs
    monkeypatch.setattr(autofixmonitor, "fetch_closed_prs", lambda *a, **k: set())
    yield real


@pytest.fixture(autouse=True)
def no_open_issues(monkeypatch):
    """Answer the new-community-issue monitor's read with an empty repo, and yield the
    real function. Unstubbed it would reach ``gh`` on every poll and stand the cycle
    down as a failed fetch; a test about that monitor stubs the issues itself."""
    from diplomat_app import autofixmonitor

    real = autofixmonitor.fetch_open_issues
    monkeypatch.setattr(autofixmonitor, "fetch_open_issues", lambda *a, **k: [])
    yield real


@pytest.fixture(autouse=True)
def no_diplomat_comments(monkeypatch):
    """:func:`no_open_issues` for the ``!Diplomat`` comment read."""
    from diplomat_app import autofixmonitor
    from diplomat_runtime import commands

    real = autofixmonitor.fetch_diplomat_comments
    monkeypatch.setattr(autofixmonitor, "fetch_diplomat_comments",
                        lambda *a, **k: commands.CommandPage([]))
    yield real


@pytest.fixture(autouse=True)
def no_command_reactions(monkeypatch):
    """The 👀 a queued ``!Diplomat`` comment gets, answered as added; yields the real call."""
    from diplomat_app import autofixmonitor

    real = autofixmonitor.react_to_command
    monkeypatch.setattr(autofixmonitor, "react_to_command", lambda *a, **k: None)
    yield real


@pytest.fixture(autouse=True)
def no_free_disk_floor(monkeypatch):
    """Turn the free-disk floor off, so no dispatch or self-update test passes or
    fails by how full the disk running the suite is. The tests about the floor set
    their own (test_lowdisk.py, test_diskfloor.py)."""
    monkeypatch.setenv("DIPLOMAT_MIN_FREE_DISK_MIB", "0")
    yield


@pytest.fixture(autouse=True)
def no_free_memory_floor(monkeypatch):
    """:func:`no_free_disk_floor`, for memory (test_lowmemory.py, test_memfloor.py)."""
    monkeypatch.setenv("DIPLOMAT_MIN_FREE_MEMORY_PCT", "0")
    monkeypatch.setenv("DIPLOMAT_MEMORY_STOP_PCT", "0")
    yield


@pytest.fixture(autouse=True)
def isolated_activity_feed(tmp_path, monkeypatch):
    """Redirect the shared ``~/.diplomat/pr-monitor`` activity feed to a per-test temp
    dir so tests never scribble on the user's real audit.jsonl. The monitor + API-error
    watcher dispatch paths call :func:`activity.log`, which otherwise appends to the
    user's live feed (``activity._dir`` resolves via ``Path.home()``, which the
    QSettings redirect above does not cover)."""
    from diplomat_runtime import activity

    feed = tmp_path / "diplomat-feed"
    feed.mkdir()
    monkeypatch.setattr(activity, "_dir", lambda: feed)
    yield


@pytest.fixture(autouse=True)
def isolated_claude_dir(tmp_path, monkeypatch):
    """Fence the telemetry gatherers off from the developer's own Claude Code state.

    :mod:`usagescan` walks ``~/.claude/projects`` — every prompt and every reply the
    operator has ever sent — and :mod:`quota` reads the OAuth token beside it and
    spends it on a live request to Anthropic. Neither belongs in a test: the scan
    would be slow and machine-dependent, and the probe would make the suite need the
    network and a logged-in Claude Code.

    Both honour ``DIPLOMAT_CLAUDE_DIR``; the probe additionally has an off switch, so
    a test that reaches a sample path gets ``(None, None)`` instead of a socket. With
    no reading, the auto-work budget has no opinion (:func:`autofix.budget_decide`),
    so a test that reaches a dispatch path is gated by the task cap alone unless it
    stubs the probe itself.

    The four caches are cleared around each test because all four are module state a
    per-test temp file can collide on: the fold is keyed on the ledger's mtime and
    size, two are keyed on a clock, and the last remembers a path to an ``opencode``
    that the next test replaces with its own.
    """
    from diplomat_runtime import autobudget, quota, telemetry, usagescan

    monkeypatch.setenv("DIPLOMAT_CLAUDE_DIR", str(tmp_path / "claude"))
    monkeypatch.setenv("DIPLOMAT_QUOTA_PROBE", "0")
    quota._reset_cache()
    telemetry._reset_cache()
    autobudget._reset_cache()
    usagescan._reset_cache()
    yield
    quota._reset_cache()
    telemetry._reset_cache()
    autobudget._reset_cache()
    usagescan._reset_cache()


@pytest.fixture(autouse=True)
def isolated_hermes_state(tmp_path, monkeypatch):
    """Fence the Hermes readers off from the developer's own ``~/.hermes``.

    Same reasoning as the Claude Code redirect above, for all three files Diplomat
    reads there: ``state.db`` is every session the operator has ever run, so a test
    reaching :mod:`hermesstore` would match a run against their real work,
    ``config.yaml`` holds the model their picker is on, which the attribution tag
    names, and ``.env`` holds the OpenRouter key :mod:`spend` prices an account
    through — which a test must neither read nor spend a live request on. All three
    point at files that do not exist, which is the "nothing to read" case each reader
    already degrades to; a test that wants one writes it there.

    The spend probe additionally has an off switch, like the quota probe: with no
    reading the money budget has no opinion, so a test reaching a dispatch path is
    gated by the task cap alone unless it stubs the probe itself."""
    monkeypatch.setenv("DIPLOMAT_HERMES_DB", str(tmp_path / "hermes" / "state.db"))
    monkeypatch.setenv("DIPLOMAT_HERMES_CONFIG", str(tmp_path / "hermes" / "config.yaml"))
    monkeypatch.setenv("DIPLOMAT_HERMES_ENV", str(tmp_path / "hermes" / ".env"))
    monkeypatch.setenv("DIPLOMAT_SPEND_PROBE", "0")
    # …and out of the environment, which `spend.api_key` falls back to and a
    # developer running the suite in their working shell may well have exported.
    monkeypatch.delenv("OPENROUTER_API_KEY", raising=False)

    from diplomat_runtime import spend

    spend._reset_cache()
    yield
    spend._reset_cache()


@pytest.fixture(autouse=True)
def isolated_opencode_state(tmp_path, monkeypatch):
    """Fence the OpenCode reader off from the developer's own OpenCode settings.

    ``AgentModel`` names an unpinned OpenCode run by the model OpenCode itself would
    start on, which it reads out of two directories the operator's own OpenCode owns:
    the ``model`` in their config, and the recent list their model picker keeps in
    ``model.json``. Unfenced, the attribution-tag tests would assert against whichever
    model the developer last used in OpenCode — green on their machine and red on the
    next one, or the reverse. Both point at directories that do not exist, which is the
    "nothing to read" case the reader already degrades to; a test that wants one writes
    it there.

    ``XDG_STATE_HOME`` for the same reason, and a sharper one: it is where OpenCode 2.x
    keeps ``service.json``, the URL and password of the operator's own per-user
    service. A test reaching :mod:`opencodeapi`'s 2.x half unfenced would ask their live
    service about sessions — and an interrupt would stop a real turn.

    The user's shell is fenced too, because it is where both ``opencode`` and that
    state directory are resolved from (:func:`usagescan.opencode_install`): run for
    real, it sources the developer's own profile and rc and names their install and
    their service. It is asked only in a test that picks a shell itself with
    ``DIPLOMAT_SHELL``; anywhere else it names nothing, and the resolver falls back to
    this process's ``PATH`` and the ``XDG_STATE_HOME`` above.

    ``shutil.which`` is fenced too: a distro package puts the developer's ``opencode``
    in ``/usr/bin``, which the tests that build a ``PATH`` keep, so it finds only the
    fakes a test puts there itself."""
    import shutil

    from diplomat_runtime import opencodeapi, usagescan

    monkeypatch.setenv("DIPLOMAT_OPENCODE_CONFIG_DIR", str(tmp_path / "opencode" / "config"))
    monkeypatch.setenv("DIPLOMAT_OPENCODE_STATE_DIR", str(tmp_path / "opencode" / "state"))
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "xdg-state"))
    monkeypatch.delenv("DIPLOMAT_SHELL", raising=False)
    real_probe = usagescan._shell_probe
    monkeypatch.setattr(usagescan, "_shell_probe",
                        lambda: real_probe() if os.environ.get("DIPLOMAT_SHELL")
                        else (None, None))
    real_which = shutil.which
    dirs = [*os.environ.get("PATH", "").split(os.pathsep), "/usr/local/bin", "/usr/bin", "/bin"]
    host = {os.path.realpath(found) for found in (real_which("opencode", path=d) for d in dirs if d)
            if found}

    def which(cmd, mode=os.F_OK | os.X_OK, path=None):
        if cmd != "opencode":
            return real_which(cmd, mode, path)
        for d in (os.environ.get("PATH", "") if path is None else path).split(os.pathsep):
            found = real_which(cmd, mode, d) if d else None
            if found and os.path.realpath(found) not in host:
                return found
        return None

    monkeypatch.setattr(shutil, "which", which)
    opencodeapi._opening_prompts.clear()
    opencodeapi._prompt_misses.clear()
    yield
    opencodeapi._opening_prompts.clear()
    opencodeapi._prompt_misses.clear()


@pytest.fixture(autouse=True)
def isolated_app_config(tmp_path, monkeypatch):
    """Redirect the shared ``~/.diplomat/config.json`` to a per-test temp file, for the
    same reason as the two fixtures above: it holds the repo root every spawn `cd`s
    into, so a test that writes it would retarget the operator's real agents. Uses the
    documented ``DIPLOMAT_CONFIG`` hook, so the redirect also reaches any child process
    a test starts."""
    monkeypatch.setenv("DIPLOMAT_CONFIG", str(tmp_path / "diplomat-config.json"))
    yield


@pytest.fixture(autouse=True)
def isolated_comms_dir(tmp_path, monkeypatch):
    """Redirect ``~/.diplomat/comms`` to a per-test temp dir: the real one holds the
    watermark, which a test would move past messages nobody triaged. The variable reaches
    the child ``diplomat-core`` too. The core's Slack login is the one in the scratch
    ``DIPLOMAT_CLAUDE_DIR`` (:func:`isolated_claude_dir`), so ``DIPLOMAT_SLACK_TOKEN`` is
    dropped and no test reaches the operator's Slack; ``DIPLOMAT_CLAUDE`` names no file,
    so neither a triage nor a login refresh starts the operator's ``claude``."""
    monkeypatch.setenv("DIPLOMAT_COMMS_DIR", str(tmp_path / "comms"))
    monkeypatch.delenv("DIPLOMAT_SLACK_TOKEN", raising=False)
    monkeypatch.setenv("DIPLOMAT_CLAUDE", str(tmp_path / "no-claude"))
    yield


@pytest.fixture(autouse=True)
def isolated_pipeline_dir(tmp_path, monkeypatch):
    """Keeps the operator's last sync, which ``pipeline-last`` would hand a test, their
    Linear and their ``glab`` out of every test: ``DIPLOMAT_GLAB`` names no file."""
    monkeypatch.setenv("DIPLOMAT_PIPELINE_DIR", str(tmp_path / "pipeline"))
    monkeypatch.delenv("DIPLOMAT_LINEAR_TOKEN", raising=False)
    monkeypatch.setenv("DIPLOMAT_GLAB", str(tmp_path / "no-glab"))
    yield


@pytest.fixture(autouse=True)
def isolated_ban_list(tmp_path, monkeypatch):
    """Redirect ``~/.diplomat/pr-monitor/banned.json`` to a per-test temp dir: the real
    one decides what the operator's monitors skip, and Comms writes to it when no
    daemon answers."""
    monkeypatch.setenv("DA_BAN_DIR", str(tmp_path / "ban"))
    yield


@pytest.fixture(autouse=True)
def isolated_device_allocator(tmp_path, monkeypatch):
    """Point the allocator's state file and socket at an empty dir: a panel built here
    otherwise draws the operator's leased devices, and its Free/Kill buttons would ask
    their real daemon."""
    monkeypatch.setenv("DA_BASE_DIR", str(tmp_path / "device-allocator"))
    yield


@pytest.fixture(autouse=True)
def isolated_remote_machines(tmp_path, monkeypatch):
    """Point the remote-machines snapshot, history and socket at an empty dir: a panel
    built here otherwise draws the operator's machines, and Refresh would ask their
    real daemon for a scan."""
    monkeypatch.setenv("RM_BASE_DIR", str(tmp_path / "remote-machines"))
    yield


@pytest.fixture(autouse=True)
def isolated_diplomacy_network(tmp_path, monkeypatch):
    """Point the daemon's directory (its socket) at an empty dir and its package at a
    missing one: otherwise a test that flips the switch asks the operator's daemon and
    runs its installer (tor and docker with it). A test that wants an answer serves one
    on a socket in ``DN_BASE_DIR`` and stubs ``deviceallocator.run_installer``. The
    retired mesh node's directory is empty too, and its signal raises: a launch removes
    that directory, keys included, and ends the node it names."""
    from diplomat_app import diplomacynetwork

    def no_signal(pid):
        raise AssertionError(f"a test signalled pid {pid}")

    monkeypatch.setenv("DN_BASE_DIR", str(tmp_path / "network"))
    monkeypatch.setenv("DIPLOMAT_DIPLOMACY_NETWORK_DIR", str(tmp_path / "no-network-package"))
    monkeypatch.setattr(diplomacynetwork, "legacy_dir", lambda: tmp_path / "mesh")
    monkeypatch.setattr(diplomacynetwork, "_terminate", no_signal)
    yield


@pytest.fixture(autouse=True)
def isolated_state_dir(tmp_path, monkeypatch):
    """Redirect ``~/.local/state/diplomat`` to a per-test temp dir: quitting the applet
    writes the operator-quit mark there, which would keep the operator's real tray from
    being brought back after a crash."""
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    yield


@pytest.fixture(autouse=True)
def isolated_agent_registry(tmp_path, monkeypatch):
    """Redirect the run registry (``~/.diplomat/agents``) to a per-test temp dir.

    Same reasoning as the fixtures above, with sharper teeth: :func:`agentregistry.forget`
    deletes run directories, so a test running against the real one would delete the
    operator's live agents' prompts and pid files. Uses the ``DIPLOMAT_AGENTS_DIR`` hook
    so the redirect reaches a child process too: the ``DIPLOMAT_AGENTS`` dump reads the
    same book."""
    monkeypatch.setenv("DIPLOMAT_AGENTS_DIR", str(tmp_path / "agents"))
    yield


@pytest.fixture(autouse=True)
def no_noted_start(monkeypatch):
    """Forget the commit a test's ``run_app`` noted (:func:`selfupdate.note_started`):
    module state naming the real checkout, which every later update check would
    measure from."""
    from diplomat_app import selfupdate

    monkeypatch.setattr(selfupdate, "_started_commit", None)
    yield


@pytest.fixture(autouse=True)
def _reset_probe_cache():
    """Drop the shared ``ps`` cache between tests — it is module state, and a test that
    stubs the process table would otherwise be answered from the previous test's real
    one (or vice versa)."""
    from diplomat_app import probes
    probes.reset_cache()
    yield
    probes.reset_cache()


def drain_qt_widgets(app: QApplication) -> None:
    """Delete every top-level widget, and with it each child timer.

    ``processEvents`` outside a running loop never delivers ``DeferredDelete``, so
    the deletions are sent explicitly.
    """
    for widget in app.topLevelWidgets():
        widget.deleteLater()
    QCoreApplication.sendPostedEvents(None, QEvent.Type.DeferredDelete)


@pytest.fixture(autouse=True)
def _drain_qt_widgets():
    """After each test, delete any leftover top-level widgets, so no QTimer/QObject
    survives into the next test's event loop.

    No-op for the many tests that never build a QApplication.
    """
    yield
    app = QApplication.instance()
    if app is not None:
        drain_qt_widgets(app)


@pytest.fixture
def clock_in():
    """Set this machine's clock, and that of every process the test starts, to a time
    zone by its name."""
    before = os.environ.get("TZ")

    def to(zone: str) -> None:
        os.environ["TZ"] = zone
        time.tzset()

    yield to
    if before is None:
        os.environ.pop("TZ", None)
    else:
        os.environ["TZ"] = before
    time.tzset()


@pytest.fixture
def kolkata(clock_in):
    """That clock five and a half hours ahead of UTC."""
    clock_in("Asia/Kolkata")


@pytest.fixture
def proxy_in_the_environment(monkeypatch):
    """``http_proxy`` naming a port nothing listens on, and no ``no_proxy`` exempting
    loopback. ``urlopen``'s default opener reads the proxy once, when first built, so
    one an earlier test built is dropped."""
    from diplomat_runtime.opencodeapi import free_port

    for name in ("no_proxy", "NO_PROXY"):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("http_proxy", f"http://127.0.0.1:{free_port()}")
    monkeypatch.setattr(urllib.request, "_opener", None)
