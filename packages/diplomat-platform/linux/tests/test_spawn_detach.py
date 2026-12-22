"""The detached-launch contract the agent spawner keeps.

An agent is launched fire-and-forget by the applet's terminal spawner, which wants
two properties from ``Popen``, both load-bearing rather than cosmetic:

* ``start_new_session=True`` - the agent must outlive the applet that spawned it.
  Sharing the parent's process group means a tray quit SIGTERMs a review mid-flight.
* stdio pinned to ``DEVNULL`` - the parent's stdin/stdout may be a closed pipe, a
  tty it no longer owns, or the journal; a child inheriting it can block on a full
  pipe or scribble over the parent's own output.

Dropping either kwarg fails silently - the child still starts, and only dies later,
under a signal or a full pipe - so the contract is asserted here.
"""

from __future__ import annotations

import json
import os
import pty
import shlex
import shutil
import subprocess
import time
import uuid

import pytest

from diplomat_runtime import review

# ``conftest.no_host_agent_spawn`` replaces this with a refusing stub, because a test
# that reaches it *unstubbed* turns a stub prompt loose in the operator's real
# checkout. These tests are about that very function and stub ``Popen`` underneath it
# instead, so they hold the real callable - captured at import, before the autouse
# fixture swaps the module attribute.
_real_spawn = review.spawn


@pytest.fixture
def popen_spy(monkeypatch):
    """Record every ``Popen`` call instead of starting a real process. Returns the
    call list."""
    calls: list[tuple[tuple, dict]] = []

    def fake_popen(*args, **kwargs):
        calls.append((args, kwargs))
        return object()

    monkeypatch.setattr(review.subprocess, "Popen", fake_popen)
    return calls


# ---- the contract ---------------------------------------------------------


def test_detached_launch_starts_its_own_session(popen_spy):
    review.popen_detached(["/bin/true"])
    (_args, kwargs) = popen_spy[0]
    assert kwargs["start_new_session"] is True


def test_detached_launch_inherits_no_stdio(popen_spy):
    review.popen_detached(["/bin/true"])
    (_args, kwargs) = popen_spy[0]
    assert kwargs["stdin"] == subprocess.DEVNULL
    assert kwargs["stdout"] == subprocess.DEVNULL
    assert kwargs["stderr"] == subprocess.DEVNULL


def test_detached_launch_passes_argv_without_a_shell(popen_spy):
    review.popen_detached(["/bin/echo", "hi there"])
    (args, kwargs) = popen_spy[0]
    assert args[0] == ["/bin/echo", "hi there"]
    assert kwargs["shell"] is False


def test_detached_launch_can_run_a_shell_template(popen_spy):
    review.popen_detached("run --flag /tmp/p", shell=True)
    (args, kwargs) = popen_spy[0]
    assert args[0] == "run --flag /tmp/p"
    assert kwargs["shell"] is True


def test_detached_launch_replaces_the_environment_when_given(popen_spy):
    review.popen_detached(["/bin/true"], env={"ONLY": "this"})
    (_args, kwargs) = popen_spy[0]
    assert kwargs["env"] == {"ONLY": "this"}


def test_detached_launch_inherits_the_environment_by_default(popen_spy):
    review.popen_detached(["/bin/true"])
    (_args, kwargs) = popen_spy[0]
    assert kwargs["env"] is None


# ---- a launch failure names the terminal ----------------------------------


def test_applet_spawner_reports_the_terminal_it_could_not_launch(monkeypatch, tmp_path):
    """``review.spawn`` names the terminal in its :class:`SpawnError`, so the
    wizard's status line says which emulator failed."""
    monkeypatch.setattr(review, "write_prompt", lambda prompt: str(tmp_path / "p.txt"))
    monkeypatch.setattr(review, "repo_path", lambda: str(tmp_path))

    def refuse(*args, **kwargs):
        raise OSError("no such file")

    monkeypatch.setattr(review, "popen_detached", refuse)
    term = review.default_terminal()

    with pytest.raises(review.SpawnError) as exc:
        _real_spawn("prompt", term)

    assert term.title in str(exc.value)


# ---- a launch that fails takes its staged prompt back ----------------------
#
# A prompt is a job's whole private brief, staged 0600 in the shared temp dir; a
# launch that never started an agent has no reader left for it.


@pytest.fixture
def staging(monkeypatch, tmp_path):
    """The temp dir prompts are staged in, and the launcher refusing to start."""
    import tempfile

    def refuse(*args, **kwargs):
        raise OSError("no such file")

    monkeypatch.setattr(tempfile, "tempdir", str(tmp_path / "tmp"))
    (tmp_path / "tmp").mkdir()
    monkeypatch.setattr(review, "repo_path", lambda: str(tmp_path))
    monkeypatch.setattr(review, "popen_detached", refuse)
    return tmp_path / "tmp"


def test_the_applet_spawner_takes_back_the_prompt_it_staged(staging):
    with pytest.raises(review.SpawnError):
        _real_spawn("prompt", review.default_terminal())
    assert list(staging.iterdir()) == []


def test_the_applet_spawner_leaves_a_callers_prompt_to_the_caller(staging):
    mine = staging / "run-prompt.txt"
    mine.write_text("prompt")
    with pytest.raises(review.SpawnError):
        _real_spawn("prompt", review.default_terminal(), prompt_file=str(mine))
    assert list(staging.iterdir()) == [mine]


# ---- the agent survives the user's own rc ---------------------------------
#
# The spawner runs the agent under the user's INTERACTIVE shell so a `claude` alias
# resolves — which also hands the user's rc a chance to take the process over before
# it reaches the `-c` command. The common "start every terminal inside tmux" snippet
# does exactly that: guarded on an empty `$TMUX`, it ends in `exec tmux new-session`.
# Under a bare `$SHELL -i -c` the exec wins, the agent never starts, and the window
# shows an empty shell — while the spawn reports success and the task leaves the
# queue. Opening the session ourselves satisfies that guard.


@pytest.fixture
def with_tmux(monkeypatch):
    """A machine with tmux installed, whatever the one running the suite has."""
    real_which = review.shutil.which
    monkeypatch.setattr(review.shutil, "which",
                        lambda n: "/usr/bin/tmux" if n == "tmux" else real_which(n))


def test_the_agent_runs_under_an_interactive_shell_inside_its_own_tmux_session(
    with_tmux, monkeypatch, tmp_path
):
    """The session is ours, and the interactive shell runs *inside* it — an rc that
    hands off to tmux finds ``$TMUX`` already set and runs on to the aliases."""
    import shlex

    monkeypatch.setattr(review, "repo_path", lambda: str(tmp_path))
    monkeypatch.setenv("DIPLOMAT_SHELL", "/usr/bin/zsh")

    argv = review.agent_argv("/tmp/p.txt", "/tmp/done")

    assert argv[:2] == ["tmux", "-L"]
    assert argv[3:6] == ["new-session", "-s", argv[2]]
    # `new-session` hands ONE command argument to its default-shell's `-c`; the
    # split is what that shell will do, so the whole command has to survive it intact.
    assert len(argv) == 7
    assert shlex.split(argv[6]) == [
        "env", "SHELL=/usr/bin/zsh", "DISABLE_AUTO_UPDATE=true", "/usr/bin/zsh", "-i", "-c",
        review.shell_command("/tmp/p.txt", "/tmp/done")
    ]


def test_a_named_session_is_the_runs_handle_on_its_own_window(
    with_tmux, monkeypatch, tmp_path
):
    """Without ``-s`` the only route back to the window is the tty the agent happens to
    be on — which a run whose pid was never adopted does not have. Named, the reaper
    computes the same name from the run id and closes the window with no tty at all.
    The server is labelled with the same name, so ``$TMUX`` in the agent's pane names
    the run's own server and not the operator's."""
    import shlex

    monkeypatch.setattr(review, "repo_path", lambda: str(tmp_path))
    monkeypatch.setenv("DIPLOMAT_SHELL", "/usr/bin/zsh")

    argv = review.agent_argv("/tmp/p.txt", "/tmp/done", session="diplomat-17-abc")

    assert argv[:6] == ["tmux", "-L", "diplomat-17-abc", "new-session", "-s", "diplomat-17-abc"]
    # The command is still ONE argument after the name, for the default-shell's `-c`.
    assert len(argv) == 7
    assert shlex.split(argv[6]) == [
        "env", "SHELL=/usr/bin/zsh", "DISABLE_AUTO_UPDATE=true", "/usr/bin/zsh", "-i", "-c",
        review.shell_command("/tmp/p.txt", "/tmp/done")
    ]


def test_a_window_nobody_has_to_find_again_gets_a_server_of_its_own_too(
        with_tmux, monkeypatch, tmp_path):
    """The provider-login wizard opens a window through the same seam and is not a run:
    nothing books it and nothing reaps it, so its name is one no run id produces. Its
    server is its own all the same, or its pane's ``$TMUX`` would name the operator's."""
    import re

    monkeypatch.setattr(review, "repo_path", lambda: str(tmp_path))
    monkeypatch.setenv("DIPLOMAT_SHELL", "/usr/bin/zsh")

    first, second = review.terminal_argv("echo hi"), review.terminal_argv("echo hi")
    name = first[2]
    assert re.fullmatch(r"diplomat-[0-9a-f]{8}", name), name
    assert first[:6] == ["tmux", "-L", name, "new-session", "-s", name]
    assert second[2] != name


def test_without_tmux_the_agent_runs_under_the_bare_interactive_shell(
    monkeypatch, tmp_path
):
    """No tmux is no session to open and no pane for :mod:`tmuxwatch` to read, so
    the shape that was there before stands rather than a broken `tmux` argv."""
    real_which = review.shutil.which
    monkeypatch.setattr(review.shutil, "which",
                        lambda n: None if n == "tmux" else real_which(n))
    monkeypatch.setattr(review, "repo_path", lambda: str(tmp_path))
    monkeypatch.setenv("DIPLOMAT_SHELL", "/usr/bin/zsh")

    assert review.agent_argv("/tmp/p.txt") == [
        "env", "SHELL=/usr/bin/zsh", "DISABLE_AUTO_UPDATE=true", "/usr/bin/zsh", "-i", "-c",
        review.shell_command("/tmp/p.txt")
    ]


def test_a_spawn_never_hands_the_new_session_the_spawners_own_pane(monkeypatch):
    """``tmux new-session`` refuses to nest, so a ``$TMUX`` inherited from whoever
    launched the applet would close the window on the spot."""
    monkeypatch.setenv("TMUX", "/tmp/tmux-1000/default,4321,7")
    monkeypatch.setenv("TMUX_PANE", "%7")
    monkeypatch.setenv("DIPLOMAT_KEEP_ME", "kept")

    env = review.spawn_env()

    assert "TMUX" not in env
    assert "TMUX_PANE" not in env
    # Everything else is passed through — this replaces the child's environment.
    assert env["DIPLOMAT_KEEP_ME"] == "kept"
    assert env["PATH"] == os.environ["PATH"]


def test_the_terminal_is_handed_the_session_argv_and_a_pane_free_env(
    with_tmux, popen_spy, monkeypatch, tmp_path
):
    """End of the wire: what the emulator is actually exec'd with."""
    monkeypatch.setattr(review, "write_prompt", lambda prompt: str(tmp_path / "p.txt"))
    monkeypatch.setattr(review, "repo_path", lambda: str(tmp_path))
    monkeypatch.setenv("TMUX", "/tmp/tmux-1000/default,4321,7")
    term = review.default_terminal()

    _real_spawn("prompt", term)

    (args, kwargs) = popen_spy[0]
    assert args[0][0] == term.exec_name
    tmux = args[0][len(term.prefix) + 1:]
    assert tmux[:2] == ["tmux", "-L"] and tmux[3] == "new-session"
    assert "TMUX" not in kwargs["env"]


# ---- headless: a detached session, and no window --------------------------


def test_the_headless_key_matches_the_macos_twin():
    from diplomat_runtime import appconfig

    assert appconfig.AGENT_HEADLESS == "agentHeadless"


def _hand_edit(value) -> None:
    from diplomat_runtime import appconfig

    appconfig.path().write_text(json.dumps({appconfig.AGENT_HEADLESS: value}),
                                encoding="utf-8")


@pytest.fixture
def spawn_paths(monkeypatch, tmp_path):
    monkeypatch.setattr(review, "repo_path", lambda: str(tmp_path))
    monkeypatch.setenv("DIPLOMAT_SHELL", "/usr/bin/zsh")
    return {"prompt_file": "/tmp/p.txt", "done_path": "/tmp/done", "pid_path": "/tmp/pid",
            "session": "diplomat-17-abc"}


def _windowed_command() -> str:
    return review.shell_command("/tmp/p.txt", "/tmp/done", "/tmp/pid")


def test_a_headless_spawn_opens_its_session_detached_with_no_terminal(
        with_tmux, popen_spy, spawn_paths, monkeypatch):
    """No emulator, a ``-d`` session on the server named after it, and the windowed
    command minus the shell that would keep the session up once the agent is gone."""
    _hand_edit(True)
    monkeypatch.setenv("TMUX", "/tmp/tmux-1000/default,4321,7")

    _real_spawn("prompt", review.default_terminal(), **spawn_paths)

    (args, kwargs) = popen_spy[0]
    argv = args[0]
    assert argv[:7] == ["tmux", "-L", "diplomat-17-abc", "new-session", "-d",
                        "-s", "diplomat-17-abc"]
    # On a server that ends nothing for want of a client.
    assert argv[8:] == [";", "set-option", "-t", "=diplomat-17-abc:", "destroy-unattached",
                        "off", ";", "set-option", "-s", "exit-unattached", "off"]
    *shell, command = shlex.split(argv[7])
    assert shell == ["env", "SHELL=/usr/bin/zsh", "DISABLE_AUTO_UPDATE=true", "/usr/bin/zsh",
                     "-i", "-c"]
    assert _windowed_command() == command + 'exec "$SHELL" -i'
    assert "TMUX" not in kwargs["env"]


@pytest.mark.parametrize("stored", ["absent", False, 1, "true"])
def test_a_spawn_not_asked_for_headless_opens_a_window(
        with_tmux, popen_spy, spawn_paths, stored):
    """``1`` and ``"true"`` are not a bool, and read as the default."""
    if stored != "absent":
        _hand_edit(stored)
    term = review.default_terminal()

    _real_spawn("prompt", term, **spawn_paths)

    assert review.detaches() is False
    assert popen_spy[0][0][0] == [
        term.exec_name, *term.prefix, "tmux", "-L", "diplomat-17-abc", "new-session",
        "-s", "diplomat-17-abc",
        f"env SHELL=/usr/bin/zsh DISABLE_AUTO_UPDATE=true /usr/bin/zsh -i -c "
        f"{shlex.quote(_windowed_command())}"]


def test_headless_without_tmux_opens_windowed(popen_spy, spawn_paths, monkeypatch):
    """The agent of a detached session is reached only through tmux."""
    real_which = review.shutil.which
    monkeypatch.setattr(review.shutil, "which",
                        lambda n: None if n == "tmux" else real_which(n))
    _hand_edit(True)
    term = review.default_terminal()

    _real_spawn("prompt", term, **spawn_paths)

    assert review.detaches() is False
    assert popen_spy[0][0][0] == [
        term.exec_name, *term.prefix, "env", "SHELL=/usr/bin/zsh", "DISABLE_AUTO_UPDATE=true",
        "/usr/bin/zsh", "-i", "-c", _windowed_command()]


def test_the_provider_login_opens_a_window_even_headless(with_tmux, popen_spy, spawn_paths):
    """A wizard a human has to type into."""
    _hand_edit(True)
    term = review.default_terminal()

    review.open_terminal("opencode auth login", term)

    argv = popen_spy[0][0][0]
    assert argv[:len(term.prefix) + 1] == [term.exec_name, *term.prefix]
    assert "-d" not in argv


def test_a_headless_launch_failure_names_tmux(with_tmux, spawn_paths, monkeypatch):
    def refuse(*args, **kwargs):
        raise OSError("no such file")

    monkeypatch.setattr(review, "popen_detached", refuse)
    _hand_edit(True)

    with pytest.raises(review.SpawnError) as exc:
        _real_spawn("prompt", review.default_terminal(), **spawn_paths)

    assert str(exc.value) == "failed to launch tmux: no such file"


# ---- headless, against the real tmux --------------------------------------


needs_tmux = pytest.mark.skipif(shutil.which("tmux") is None,
                                reason="no tmux on this machine")


def _tmux(server: str, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["tmux", "-L", server, *args],
                          capture_output=True, text=True, check=False)


def _until(done, what: str) -> None:
    for _ in range(200):
        if done():
            return
        time.sleep(0.05)
    pytest.fail(f"never {what}")


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


@pytest.fixture
def headless_spawn(monkeypatch, tmp_path):
    """Spawn headless for real, the agent being ``agent``. Returns the session name
    and the run's paths."""
    from diplomat_runtime import appconfig, runner, tmuxwatch

    monkeypatch.setattr(review, "repo_path", lambda: str(tmp_path))
    # A shell that sources none of the operator's rc, launched as an autostarted
    # applet is: with no TERM.
    monkeypatch.setenv("DIPLOMAT_SHELL", "/bin/sh")
    monkeypatch.delenv("TERM", raising=False)
    appconfig.set_bool(appconfig.AGENT_HEADLESS, True)

    def spawn(agent: str):
        monkeypatch.setattr(runner, "agent_command", lambda *a, **k: agent)
        name = tmuxwatch.session_name(f"{os.getpid()}-{uuid.uuid4().hex[:8]}")
        paths = {"prompt_file": tmp_path / "prompt.txt", "pid_path": tmp_path / "pid",
                 "done_path": tmp_path / "done"}
        paths["prompt_file"].write_text("prompt")
        _real_spawn("prompt", review.default_terminal(), session=name,
                    **{k: str(v) for k, v in paths.items()})
        return name, paths

    return spawn


@needs_tmux
def test_a_headless_agent_is_read_and_reaped_through_its_own_server(
        headless_spawn, no_host_window_closed):
    from diplomat_runtime import tmuxwatch

    kill_session, _ = no_host_window_closed
    name, paths = headless_spawn("echo stub-agent-ran; sleep 120")

    _until(lambda: paths["pid_path"].exists() and paths["pid_path"].read_text(),
           "wrote its pid")
    pid = int(paths["pid_path"].read_text())
    assert _alive(pid)
    # Its own server, holding this one session, which no client shows.
    assert _tmux(name, "list-sessions", "-F",
                 "#{session_name} #{session_attached}").stdout.split() == [name, "0"]
    assert _tmux(name, "list-clients").stdout == ""
    tty = _tmux(name, "list-panes", "-t", f"={name}", "-F", "#{pane_tty}").stdout.strip()
    agent_tty = subprocess.run(["ps", "-o", "tty=", "-p", str(pid)],
                               capture_output=True, text=True).stdout.strip()
    assert tty.removeprefix("/dev/") == agent_tty.removeprefix("/dev/")

    def shown():
        return [p.tail for p in tmuxwatch.dump_panes() or [] if p.server == name]

    _until(lambda: any("stub-agent-ran" in t for t in shown()), "showed the agent's output")
    short = tty.removeprefix("/dev/")
    assert "stub-agent-ran" in (tmuxwatch.pane_tails_for_ttys({short}) or {}).get(short, "")

    assert kill_session(name) is True
    assert _tmux(name, "has-session", "-t", f"={name}").returncode != 0
    _until(lambda: not _alive(pid), "ended the agent")


@needs_tmux
def test_a_headless_session_ends_with_its_agent(headless_spawn):
    """Not on a shell left behind: every finished run would keep a tmux server up."""
    from diplomat_runtime import tmuxwatch

    name, paths = headless_spawn("echo bye")

    _until(lambda: paths["done_path"].exists(), "wrote its exit code")
    assert paths["done_path"].read_text() == "0"
    _until(lambda: _tmux(name, "has-session").returncode != 0, "ended its server")
    assert name not in tmuxwatch._diplomat_servers()



@needs_tmux
def test_a_headless_agent_runs_past_oh_my_zsh_s_update_prompt(
        headless_spawn, monkeypatch, tmp_path):
    """oh-my-zsh in its default mode stops an interactive shell on a tty at its update
    prompt every 13 days, before the command and so before the pid file. The rc here
    asks the way oh-my-zsh decides to, and both of the spawn's interactive shells read
    it."""
    rc = tmp_path / "rc.sh"
    rc.write_text('[ "$DISABLE_AUTO_UPDATE" = true ] || '
                  "{ printf '[oh-my-zsh] Would you like to update? [Y/n] '; read answer; }\n")
    monkeypatch.setenv("ENV", str(rc))
    name, paths = headless_spawn("sleep 120")
    try:
        _until(lambda: paths["pid_path"].exists() and paths["pid_path"].read_text(),
               "wrote its pid")
    finally:
        _tmux(name, "kill-server")


@needs_tmux
def test_a_session_whose_shell_never_ran_the_command_is_read_for_why(
        headless_spawn, monkeypatch, tmp_path):
    """Any rc waiting on input, read off the session the run is retired with."""
    from diplomat_runtime import agentstate, tmuxwatch

    rc = tmp_path / "rc.sh"
    rc.write_text("printf 'Enter passphrase for key: '; read answer\n")
    monkeypatch.setenv("ENV", str(rc))
    name, paths = headless_spawn("sleep 120")
    try:
        _until(lambda: "passphrase" in tmuxwatch.session_screen(name), "showed the question")
        assert agentstate.screen_note(tmuxwatch.session_screen(name)) \
            == '; its screen showed "Enter passphrase for key:"'
        assert not paths["pid_path"].exists()
    finally:
        _tmux(name, "kill-server")
    assert tmuxwatch.session_screen(name) == "", "and nothing once the session is gone"


@needs_tmux
def test_a_headless_session_outlives_a_tmux_conf_that_ends_what_no_client_is_on(
        headless_spawn, monkeypatch, tmp_path, no_host_window_closed):
    """And ends once its run is over, nothing being attached to it."""
    from diplomat_runtime import tmuxwatch

    monkeypatch.setattr(tmuxwatch, "kill_session", no_host_window_closed[0])

    (tmp_path / ".tmux.conf").write_text("set -g destroy-unattached on\n"
                                         "set -s exit-unattached on\n")
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
    name, paths = headless_spawn("sleep 120")

    _until(lambda: paths["pid_path"].exists() and paths["pid_path"].read_text(),
           "wrote its pid")
    time.sleep(0.3)
    assert _tmux(name, "has-session", "-t", f"={name}").returncode == 0

    assert tmuxwatch.end_if_unattached(name) is True
    _until(lambda: _tmux(name, "has-session").returncode != 0, "ended its session")


@needs_tmux
def test_a_run_that_is_over_leaves_a_session_a_window_is_on(
        headless_spawn, monkeypatch, no_host_window_closed):
    """To whoever is at that window, after it goes too: they may have given its agent
    more to do."""
    from diplomat_runtime import tmuxwatch

    monkeypatch.setattr(tmuxwatch, "kill_session", no_host_window_closed[0])

    name, paths = headless_spawn("sleep 120")
    _until(lambda: paths["pid_path"].exists() and paths["pid_path"].read_text(),
           "wrote its pid")
    # A terminal for the client, as a window would give it.
    terminal, pane = pty.openpty()
    client = subprocess.Popen(["tmux", "-L", name, "attach-session", "-t", f"={name}"],
                              stdin=pane, stdout=pane, stderr=pane, start_new_session=True,
                              env={**os.environ, "TERM": "xterm-256color"})
    os.close(pane)
    try:
        _until(lambda: _tmux(name, "list-clients").stdout.strip(), "attached a client")
        assert tmuxwatch.end_if_unattached(name) is False
        assert _tmux(name, "has-session", "-t", f"={name}").returncode == 0
    finally:
        client.terminate()
        client.wait()
        os.close(terminal)
    _until(lambda: not _tmux(name, "list-clients").stdout.strip(), "detached its client")
    assert _tmux(name, "has-session", "-t", f"={name}").returncode == 0


@pytest.mark.parametrize("tmux", [pytest.param(True, marks=needs_tmux), False],
                         ids=["tmux-default-shell", "diplomat-shell"])
def test_the_agent_and_its_window_get_the_shell_they_run_under_as_shell(
        monkeypatch, tmp_path, tmux):
    """Not tmux's default-shell, which it sets as its panes' ``$SHELL``, nor the
    ``$SHELL`` that ``DIPLOMAT_SHELL`` overrides."""
    from diplomat_runtime import runner

    monkeypatch.setattr(review, "repo_path", lambda: str(tmp_path))
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("XDG_CONFIG_HOME", raising=False)
    monkeypatch.delenv("ENV", raising=False)
    if tmux:
        (tmp_path / ".tmux.conf").write_text("set -g default-shell /bin/bash\n")
        monkeypatch.setenv("SHELL", "/bin/sh")
        monkeypatch.delenv("DIPLOMAT_SHELL", raising=False)
    else:
        real_which = review.shutil.which
        monkeypatch.setattr(review.shutil, "which",
                            lambda n: None if n == "tmux" else real_which(n))
        monkeypatch.setenv("SHELL", "/bin/bash")
        monkeypatch.setenv("DIPLOMAT_SHELL", "/bin/sh")
    seen, done = tmp_path / "seen", tmp_path / "done"
    monkeypatch.setattr(runner, "agent_command",
                        lambda *a, **k: f'printf %s "$SHELL" > {seen}')
    name = f"diplomat-{uuid.uuid4().hex[:8]}"
    argv = review.agent_argv(str(tmp_path / "p.txt"), str(done), session=name)
    terminal, pane = pty.openpty()
    window = subprocess.Popen(argv, stdin=pane, stdout=pane, stderr=pane,
                              start_new_session=True,
                              env={**review.spawn_env(), "TERM": "xterm-256color"})
    os.close(pane)

    def left_in() -> str:
        pid = (_tmux(name, "list-panes", "-t", f"={name}", "-F", "#{pane_pid}").stdout.strip()
               if tmux else str(window.pid))
        return subprocess.run(["ps", "-o", "args=", "-p", pid],
                              capture_output=True, text=True).stdout.strip()

    try:
        _until(done.exists, "ran the agent")
        assert seen.read_text() == "/bin/sh"
        _until(lambda: left_in() and " -c " not in left_in(), "ended in a shell")
        assert left_in() == "/bin/sh -i"
    finally:
        if tmux:
            _tmux(name, "kill-server")
        window.kill()
        # Before the wait: an exiting shell blocks on output no one reads.
        os.close(terminal)
        window.wait()


@pytest.mark.parametrize("bash", [True, False], ids=["bash-on-path", "no-bash"])
def test_with_no_shell_set_the_agent_runs_under_the_bash_on_path_else_sh(
        monkeypatch, tmp_path, bash):
    """NixOS keeps bash off /bin."""
    shell = str(tmp_path / "bash") if bash else "/bin/sh"
    if bash:
        (tmp_path / "bash").write_text("#!/bin/sh\n")
        (tmp_path / "bash").chmod(0o755)
    monkeypatch.delenv("DIPLOMAT_SHELL", raising=False)
    monkeypatch.delenv("SHELL", raising=False)
    monkeypatch.setenv("PATH", str(tmp_path))

    assert review.terminal_argv("claude x") == [
        "env", f"SHELL={shell}", "DISABLE_AUTO_UPDATE=true", shell, "-i", "-c", "claude x"]


@pytest.mark.parametrize("state, network, untracked, ends", [
    ("finished", None, False, True),
    ("failed", None, False, True),
    ("merged", None, False, False),
    ("finished", "task-1", False, False),
    ("finished", None, True, False),
], ids=["finished", "failed", "merged", "network", "untracked"])
def test_a_run_that_is_over_ends_its_session_if_nothing_is_attached(
        monkeypatch, state, network, untracked, ends):
    """A merged run's agent may still be working; a network run and an untracked agent
    have no session of this applet's."""
    import types

    from diplomat_app.store import Store
    from diplomat_runtime import agentstate, tmuxwatch

    ended: list[str] = []
    monkeypatch.setattr(tmuxwatch, "end_if_unattached", ended.append)
    record = agentstate.RunRecord(run_id="r1", dispatched_at=0.0, network=network,
                                  untracked=untracked)
    tick = types.SimpleNamespace(
        reapable=[], close_on_retire=[], retirable=[record], now=0.0,
        states={"r1": types.SimpleNamespace(state=state, reason="test", spent=False,
                                            reported=False)})
    Store._retire_finished(Store(), tick)
    assert ended == ([tmuxwatch.session_name("r1")] if ends else [])


@pytest.mark.parametrize("reason, read", [
    ("its terminal never ran the command (no pid file 25s after dispatch)", True),
    ("an agent is up on PR #7; its runner reported the turn failed", False),
], ids=["never-ran", "turn-failed"])
def test_only_a_run_that_never_ran_has_its_screen_read(monkeypatch, reason, read):
    """A failed turn's screen is its agent's, which says nothing about a shell."""
    import types

    from diplomat_app.store import Store
    from diplomat_runtime import agentstate, tmuxwatch

    seen: list[str] = []
    monkeypatch.setattr(tmuxwatch, "end_if_unattached", lambda name: False)
    monkeypatch.setattr(tmuxwatch, "session_screen", lambda name: seen.append(name) or "")
    record = agentstate.RunRecord(run_id="r1", dispatched_at=0.0)
    tick = types.SimpleNamespace(
        reapable=[], close_on_retire=[], retirable=[record], now=0.0,
        states={"r1": types.SimpleNamespace(state="failed", reason=reason, spent=False,
                                            reported=False)})
    Store._retire_finished(Store(), tick)
    assert seen == ([tmuxwatch.session_name("r1")] if read else [])
