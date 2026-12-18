"""The process-scan / reap primitives under the tray's newest-wins singleton.

The singleton reaps by sending SIGTERM and then SIGKILL to pids
:mod:`diplomat_app.procscan` inferred from ``/proc``. The guards that decide *who*
can become a victim matter as much as the escalation itself:

* never this process,
* never a process owned by another uid,
* never an entry that can't be read (the safe direction - "not mine").

A guard that goes missing force-kills an unrelated process of the same user, and
nothing else in the suite would notice: the singleton's own tests stub the scan out to
exercise its identity matchers; these exercise the scan itself.
"""

from __future__ import annotations

import os
import shutil
import signal
import subprocess
import sys

import pytest

from diplomat_app import procscan


# ---- module_arg: the ``python -m <module>`` extractor ---------------------


def test_module_arg_reads_the_module_after_dash_m():
    assert procscan.module_arg(["python3", "-m", "diplomat_app"]) == "diplomat_app"
    assert procscan.module_arg(["/usr/bin/python3.14", "-m", "a.b", "--x"]) == "a.b"


def test_module_arg_is_none_without_a_usable_module():
    assert procscan.module_arg(["python3", "script.py"]) is None  # no -m at all
    assert procscan.module_arg(["python3", "-m"]) is None  # -m with nothing after
    assert procscan.module_arg([]) is None


# ---- scan_own_pids: who may become a victim ------------------------------


def _fake_proc(monkeypatch, *, entries, uid_of, my_uid=1000, my_pid=4242):
    """Stand in a synthetic ``/proc`` (the real one is Linux-only, and the test
    box is macOS). ``uid_of`` maps pid -> owning uid; a pid absent from it has an
    unreadable ``/proc`` entry and raises, as a process exiting mid-scan does.

    ``procscan.os`` *is* the stdlib ``os``, so the stubs must delegate anything
    outside ``/proc`` to the real call — pytest itself stats files throughout the
    test, and a stub that swallowed those would break the run rather than the
    assertion.
    """
    real_listdir, real_stat = os.listdir, os.stat
    monkeypatch.setattr(procscan.os, "getpid", lambda: my_pid)
    monkeypatch.setattr(procscan.os, "getuid", lambda: my_uid)

    def listdir(path=".", *args, **kwargs):
        if path == "/proc":
            return [str(e) for e in entries]
        return real_listdir(path, *args, **kwargs)

    def stat(path, *args, **kwargs):
        prefix = "/proc/"
        if not isinstance(path, str) or not path.startswith(prefix):
            return real_stat(path, *args, **kwargs)
        pid = int(path[len(prefix):])
        if pid not in uid_of:
            raise OSError("no such process")
        return os.stat_result((0, 0, 0, 0, uid_of[pid], 0, 0, 0, 0, 0))

    monkeypatch.setattr(procscan.os, "listdir", listdir)
    monkeypatch.setattr(procscan.os, "stat", stat)


def test_scan_finds_matching_same_uid_pids(monkeypatch):
    _fake_proc(monkeypatch, entries=[10, 11, 12],
               uid_of={10: 1000, 11: 1000, 12: 1000})
    assert procscan.scan_own_pids(lambda pid: pid != 11) == {10, 12}


def test_scan_never_returns_this_process(monkeypatch):
    """Self-exclusion: a starting instance that reaped itself would SIGKILL the
    very process doing the reaping."""
    _fake_proc(monkeypatch, entries=[10, 4242], uid_of={10: 1000, 4242: 1000})
    assert procscan.scan_own_pids(lambda pid: True) == {10}


def test_scan_skips_other_uids(monkeypatch):
    """Another user's process may share our argv (a second account running the
    same applet); signalling it is not ours to do."""
    _fake_proc(monkeypatch, entries=[10, 11], uid_of={10: 1000, 11: 1001})
    assert procscan.scan_own_pids(lambda pid: True) == {10}


def test_scan_skips_unreadable_entries(monkeypatch):
    """A pid that vanished between listdir and stat is skipped, not guessed at."""
    # 11 is absent from uid_of, so its stat raises.
    _fake_proc(monkeypatch, entries=[10, 11], uid_of={10: 1000})
    assert procscan.scan_own_pids(lambda pid: True) == {10}


def test_scan_ignores_non_numeric_proc_entries(monkeypatch):
    """``/proc`` holds ``self``, ``cpuinfo``, ``net``… — only pid dirs are pids."""
    _fake_proc(monkeypatch, entries=["self", "cpuinfo", 10, "net"],
               uid_of={10: 1000})
    assert procscan.scan_own_pids(lambda pid: True) == {10}


def test_scan_returns_nothing_without_proc(monkeypatch):
    """No ``/proc`` (macOS, a stripped container): reap nobody rather than raise."""
    real_listdir = os.listdir

    def listdir(path=".", *args, **kwargs):
        if path == "/proc":
            raise OSError("no /proc here")
        return real_listdir(path, *args, **kwargs)

    monkeypatch.setattr(procscan.os, "listdir", listdir)
    assert procscan.scan_own_pids(lambda pid: True) == set()


# ---- terminate: the SIGTERM -> grace -> SIGKILL escalation ----------------


def test_terminate_sigterms_every_pid(monkeypatch):
    sent: list[tuple[int, int]] = []
    monkeypatch.setattr(procscan, "alive", lambda pid: False)
    monkeypatch.setattr(procscan.os, "kill", lambda pid, sig: sent.append((pid, sig)))

    procscan.terminate({1, 2})

    assert sorted(sent) == [(1, signal.SIGTERM), (2, signal.SIGTERM)]


def test_terminate_escalates_only_the_survivor(monkeypatch):
    """One wedged pid is force-killed; the one that honoured SIGTERM is not
    signalled twice."""
    sent: list[tuple[int, int]] = []
    monkeypatch.setattr(procscan, "alive", lambda pid: pid == 2)  # 2 never dies
    monkeypatch.setattr(procscan.time, "sleep", lambda _s: None)
    monkeypatch.setattr(procscan.os, "kill", lambda pid, sig: sent.append((pid, sig)))

    procscan.terminate({1, 2})

    assert (2, signal.SIGKILL) in sent
    assert (1, signal.SIGKILL) not in sent


def test_terminate_waits_before_escalating(monkeypatch):
    """The grace really is bounded polling, not a single check: a pid that exits
    part-way through the window is never SIGKILLed."""
    sent: list[tuple[int, int]] = []
    polls = {"n": 0}

    def alive(pid):
        polls["n"] += 1
        return polls["n"] < 3  # dies on the third poll, inside the window

    monkeypatch.setattr(procscan, "alive", alive)
    monkeypatch.setattr(procscan.time, "sleep", lambda _s: None)
    monkeypatch.setattr(procscan.os, "kill", lambda pid, sig: sent.append((pid, sig)))

    procscan.terminate({7})

    assert polls["n"] == 3
    assert not any(sig == signal.SIGKILL for _pid, sig in sent)


def test_terminate_does_not_mutate_the_caller_set(monkeypatch):
    """A caller may go on to report the pids it targeted - its set must still hold
    every one of them."""
    targeted = {1, 2, 3}
    monkeypatch.setattr(procscan, "alive", lambda pid: False)
    monkeypatch.setattr(procscan.os, "kill", lambda pid, sig: None)

    procscan.terminate(targeted)

    assert targeted == {1, 2, 3}


def test_terminate_survives_a_pid_that_is_already_gone(monkeypatch):
    """A pid that exits between the scan and the signal makes ``kill`` raise; the
    reap must carry on to the remaining victims rather than abort."""
    sent: list[tuple[int, int]] = []

    def kill(pid, sig):
        if pid == 1:
            raise OSError("no such process")
        sent.append((pid, sig))

    monkeypatch.setattr(procscan, "alive", lambda pid: False)
    monkeypatch.setattr(procscan.os, "kill", kill)

    procscan.terminate({1, 2})

    assert sent == [(2, signal.SIGTERM)]


# ---- start_time: what orders two instances by age -------------------------


def _stat_files(monkeypatch, tmp_path, stats: dict[int, bytes]):
    """Serve ``/proc/<pid>/stat`` from ``tmp_path``; a pid absent from ``stats``
    has no entry, as one that exited does."""
    for pid, raw in stats.items():
        (tmp_path / "proc" / str(pid)).mkdir(parents=True)
        (tmp_path / "proc" / str(pid) / "stat").write_bytes(raw)
    monkeypatch.setattr(procscan, "Path",
                        lambda p: tmp_path / str(p).lstrip("/"))


def _stat_line(comm: bytes, starttime: int) -> bytes:
    # Fields 3-21 are filler; starttime is field 22, and two more follow it.
    return (b"4242 (" + comm + b") S " + b" ".join([b"1"] * 18)
            + b" %d 123456 789\n" % starttime)


def test_start_time_reads_field_22(monkeypatch, tmp_path):
    _stat_files(monkeypatch, tmp_path, {4242: _stat_line(b"python3", 98765)})
    assert procscan.start_time(4242) == 98765


def test_start_time_counts_fields_after_the_last_paren(monkeypatch, tmp_path):
    """``comm`` is whatever the process named itself: spaces and a ``)`` inside it
    must not shift the field count."""
    _stat_files(monkeypatch, tmp_path, {4242: _stat_line(b"a) b (c d", 55555)})
    assert procscan.start_time(4242) == 55555


@pytest.mark.parametrize("raw", [b"", b"4242 python3 S 1 2", b"4242 (x) S 1 2\n"])
def test_start_time_is_zero_when_malformed(monkeypatch, tmp_path, raw):
    _stat_files(monkeypatch, tmp_path, {4242: raw})
    assert procscan.start_time(4242) == 0


def test_start_time_is_zero_when_unreadable(monkeypatch, tmp_path):
    _stat_files(monkeypatch, tmp_path, {})
    assert procscan.start_time(4242) == 0


@pytest.mark.skipif(not os.path.exists("/proc/self/stat"), reason="reads the real /proc")
def test_start_time_matches_the_kernel_clock():
    """Against the real ``/proc``: a child spawned now started at about the current
    uptime, which no neighbouring field of ``stat`` reads as."""
    child = subprocess.Popen(["sleep", "5"])
    try:
        with open("/proc/uptime") as f:
            uptime = float(f.read().split()[0])
        tick = os.sysconf("SC_CLK_TCK")
        started = procscan.start_time(child.pid)
        assert abs(started - uptime * tick) < 2 * tick
        assert started >= procscan.start_time(os.getpid())
    finally:
        child.kill()
        child.wait()


# ---- memory_table: what each process holds, for the memory guard -----------

# A node worker: most of what it has resident is the node binary's file pages, which
# every other worker maps too.
_STATUS = ("Name:\tnode\nVmPeak:\t 9999999 kB\nVmRSS:\t  204800 kB\nRssAnon:\t   51200 kB\n"
           "RssFile:\t  153600 kB\nVmSwap:\t    1024 kB\n")


def test_memory_entry_is_the_parent_the_session_and_anonymous_memory_held_or_swapped():
    stat = b"4242 (a) b (c d) S 77 4242 4300 0 -1\n"
    assert procscan.memory_entry(stat, _STATUS) == (77, 4300, (51200 + 1024) << 10)


def test_without_rss_anon_the_resident_size_stands_in():
    """A kernel before 4.5."""
    status = "Name:\tnode\nVmRSS:\t  204800 kB\nVmSwap:\t    1024 kB\n"
    assert procscan.memory_entry(b"10 (node) S 1 10 10 0\n", status) == (
        1, 10, (204800 + 1024) << 10)


def test_a_kernel_thread_holds_nothing():
    assert procscan.memory_entry(b"2 (kthreadd) S 0 0 0\n", "Name:\tkthreadd\n") == (0, 0, 0)


def test_the_table_leaves_out_what_exited_mid_scan_and_what_is_no_pid(monkeypatch, tmp_path):
    proc = tmp_path / "proc"
    for pid, stat in ((10, b"10 (sh) S 1 10 10\n"), (11, b"11 (gone) S 10 1 1\n"),
                      (12, b"12 python3 S 10\n")):
        (proc / str(pid)).mkdir(parents=True)
        (proc / str(pid) / "stat").write_bytes(stat)
        if pid != 11:
            (proc / str(pid) / "status").write_text(_STATUS)
    (proc / "self").mkdir()
    listdir = os.listdir
    monkeypatch.setattr(procscan.os, "listdir",
                        lambda p: listdir(tmp_path / str(p).lstrip("/")))
    monkeypatch.setattr(procscan, "Path", lambda p: tmp_path / str(p).lstrip("/"))
    assert procscan.memory_table() == {10: (1, 10, (51200 + 1024) << 10)}


def test_the_table_is_empty_without_proc(monkeypatch):
    def missing(path):
        raise FileNotFoundError(path)

    monkeypatch.setattr(procscan.os, "listdir", missing)
    assert procscan.memory_table() == {}


@pytest.mark.skipif(not os.path.exists("/proc/self/status"), reason="reads the real /proc")
def test_the_table_reads_this_process_from_the_real_proc():
    ppid, sid, held = procscan.memory_table()[os.getpid()]
    assert (ppid, sid) == (os.getppid(), os.getsid(0))
    assert held > 10 << 20  # a Python with Qt loaded


@pytest.mark.parametrize("environ, session", [
    (b"A=1\0OPENCODE_SESSION_ID=ses_diplomat_x\0B=2\0", "ses_diplomat_x"),
    (b"OPENCODE_SESSION_ID_OLD=ses_a\0XOPENCODE_SESSION_ID=ses_b\0", ""),
    (b"", ""),
])
def test_the_opencode_session_is_read_off_the_environment(monkeypatch, environ, session):
    monkeypatch.setattr(procscan, "environ_bytes", lambda pid: environ)
    assert procscan.opencode_session(10) == session


@pytest.mark.skipif(not os.path.exists("/proc/self/environ"), reason="reads the real /proc")
def test_a_childs_opencode_session_is_read_from_the_real_proc():
    child = subprocess.Popen([sys.executable, "-c", "print(flush=True); input()"],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             env={**os.environ, "OPENCODE_SESSION_ID": "ses_diplomat_x"})
    child.stdout.readline()  # just past exec, /proc lists an empty environment
    try:
        assert procscan.opencode_session(child.pid) == "ses_diplomat_x"
        assert procscan.opencode_session(os.getpid()) == os.environ.get(
            "OPENCODE_SESSION_ID", "")
    finally:
        child.kill()
        child.communicate()


@pytest.mark.skipif(not os.path.exists("/proc/self/exe"), reason="reads the real /proc")
@pytest.mark.parametrize("name, opencode", [
    ("opencode-pty", True), ("OpenCode", True), ("opencode/sleep", False), ("sleep", False)])
def test_an_opencode_process_is_told_by_its_executables_file_name(tmp_path, name, opencode):
    exe = tmp_path / name
    exe.parent.mkdir(exist_ok=True)
    shutil.copy("/bin/sleep", exe)
    child = subprocess.Popen([str(exe), "30"])
    try:
        assert procscan.is_opencode(child.pid) is opencode
    finally:
        child.kill()
        child.wait()


def test_a_pid_whose_executable_cannot_be_read_is_not_opencode():
    assert procscan.is_opencode(-1) is False
