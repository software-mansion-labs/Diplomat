"""The editors of Settings' ``custom`` rows, keyed by the row's ``custom`` name, and the
text styles every row shares. Each is built once and updated in place by ``refresh``;
one whose row has a status line answers it from ``status``.
"""

from __future__ import annotations

import dataclasses
import math
import os
import time
from collections.abc import Callable

from PySide6.QtCore import Qt, QTime, QTimer, QUrl, Signal
from PySide6.QtGui import QColor, QDesktopServices, QFont, QGuiApplication, QPalette
from PySide6.QtWidgets import (
    QApplication,
    QComboBox,
    QGridLayout,
    QHBoxLayout,
    QLabel,
    QLineEdit,
    QPushButton,
    QTimeEdit,
    QToolButton,
    QVBoxLayout,
    QWidget,
)

from diplomat_runtime import autofix, claudeaccounts, comms, pipeline, review
from diplomat_runtime.prref import root_label

from .devicesview import allocator_installer, allocator_summary
from .settingsbind import BAD, NORMAL, WARN, Line, refused, root_problem
from .settingsdata import Row
from .store import Store, tools
from .widgets import ElidedLabel, GlyphLabel, SegmentedControl, SwitchToggle

# MARK: text styles


#: Primary text, as a tone.
PRIMARY = "primary"


def dark(widget: QWidget) -> bool:
    return widget.palette().color(QPalette.ColorRole.Window).lightness() < 128


def ink(widget: QWidget, tone: str = NORMAL) -> QColor:
    """Primary or secondary text, or a warning's orange or a problem's red, legible on
    the widget's palette."""
    if tone == WARN:
        return QColor("#FF9F0A" if dark(widget) else "#B25500")
    if tone == BAD:
        return QColor("#FF6961" if dark(widget) else "#C81E1E")
    # The application's, not the widget's: :func:`paint` has set that to the last tone.
    color = QColor(QApplication.palette(widget).color(QPalette.ColorRole.WindowText))
    if tone != PRIMARY:
        color.setAlphaF(0.62)
    return color


def tone_color(widget: QWidget, tone: str = NORMAL) -> str:
    """:func:`ink` as a colour name, for the widgets that take one."""
    return ink(widget, tone).name(QColor.NameFormat.HexArgb)


def paint(widget: QWidget, tone: str = NORMAL) -> None:
    """Colour ``widget``'s text in ``tone``, fainter while it is disabled."""
    palette = widget.palette()
    color = ink(widget, tone)
    faint = QColor(color)
    faint.setAlphaF(color.alphaF() * 0.4)
    for group, shade in ((QPalette.ColorGroup.Active, color),
                         (QPalette.ColorGroup.Inactive, color),
                         (QPalette.ColorGroup.Disabled, faint)):
        palette.setColor(group, QPalette.ColorRole.WindowText, shade)
    widget.setPalette(palette)


def sized(widget: QWidget, px: int, *, bold: bool = False) -> None:
    font = widget.font()
    font.setPixelSize(px)
    font.setWeight(QFont.Weight.DemiBold if bold else QFont.Weight.Normal)
    widget.setFont(font)


def accent(widget: QWidget) -> str:
    return widget.palette().color(QPalette.ColorRole.Highlight).name()


def text_label(text: str = "", size: int = 12, *, tone: str = NORMAL,
               wrap: bool = True, bold: bool = False) -> QLabel:
    label = QLabel(text)
    label.setTextFormat(Qt.TextFormat.PlainText)
    label.setWordWrap(wrap)
    sized(label, size, bold=bold)
    paint(label, tone)
    return label


class StatusLabel(QLabel):
    """A live status line: secondary text, orange for a warning, red for a problem."""

    def __init__(self) -> None:
        super().__init__()
        self.setTextFormat(Qt.TextFormat.PlainText)
        # An error is selectable, to paste into a report.
        self.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
        self.setWordWrap(True)
        sized(self, 12)
        self.tone = NORMAL
        self.hide()

    def set_line(self, line: Line | None) -> None:
        if line is None or not line.text:
            self.clear()
            self.hide()
            return
        self.tone = line.tone
        self.setText(line.text)
        paint(self, line.tone)
        self.show()


def icon_button(glyph: str, tip: str, name: str) -> QToolButton:
    button = QToolButton()
    button.setText(glyph)
    button.setAutoRaise(True)
    button.setToolTip(tip)
    button.setAccessibleName(name)
    sized(button, 13)
    return button


def _clear(layout) -> None:
    while (item := layout.takeAt(0)) is not None:
        if item.widget() is not None:
            item.widget().deleteLater()
        elif item.layout() is not None:
            _clear(item.layout())


# MARK: the editor


class Editor(QWidget):
    """A custom row's control. ``view`` is the screen: its store, its notes, and the
    dialogs a test stands in for."""

    #: Drawn under the row's title across its width, rather than beside it.
    spans = False

    def __init__(self, view, row: Row) -> None:
        super().__init__()
        self.view = view
        self.store: Store = view.store
        self.row = row

    def refresh(self) -> None:
        """Show the store's state; never disturb a field being typed in."""

    def status(self) -> Line | None:
        return None

    def opened(self) -> None:
        """Settings was opened, or this row came back from hidden."""

    def save(self, write: Callable[[], None]) -> bool:
        """Run a write to the shared config; a refused one is the row's note."""
        try:
            write()
        except OSError as exc:
            self.view.note(self.row.id, Line(refused(exc), BAD))
            return False
        self.view.note(self.row.id, None)
        return True


def _path_row(name: str, problem: str, path: str, buttons: list[QWidget]) -> QWidget:
    """A listed checkout: what it is named by, or what is wrong with it, over its path."""
    host = QWidget()
    line = QHBoxLayout(host)
    line.setContentsMargins(0, 0, 0, 0)
    line.setSpacing(6)
    text = QVBoxLayout()
    text.setSpacing(1)
    text.addWidget(text_label(problem or name, 13, tone=WARN if problem else PRIMARY,
                              wrap=False))
    where = ElidedLabel(path, 12, tone_color(host))
    where.setToolTip(path)
    text.addWidget(where)
    line.addLayout(text, 1)
    for button in buttons:
        line.addWidget(button, 0, Qt.AlignmentFlag.AlignVCenter)
    return host


# MARK: General


class UpdateTime(Editor):
    """The daily update's time, written a moment after the last change: each write
    reinstalls the timer."""

    def __init__(self, view, row: Row) -> None:
        super().__init__(view, row)
        line = QHBoxLayout(self)
        line.setContentsMargins(0, 0, 0, 0)
        self.time = QTimeEdit()
        self.time.setDisplayFormat("HH:mm")
        self.time.setAccessibleName(row.title)
        line.addWidget(self.time)
        self._settle = QTimer(self)
        self._settle.setSingleShot(True)
        self._settle.setInterval(700)
        self._settle.timeout.connect(self._write)
        self.time.timeChanged.connect(lambda _t: self._settle.start())
        self.refresh()

    def _write(self) -> None:
        t = self.time.time()
        self.store.auto_update_hour = t.hour()
        self.store.auto_update_minute = t.minute()

    def refresh(self) -> None:
        if self.time.hasFocus() or self._settle.isActive():
            return
        blocked = self.time.blockSignals(True)
        self.time.setTime(QTime(self.store.auto_update_hour, self.store.auto_update_minute))
        self.time.blockSignals(blocked)


class UpdateStatus(Editor):
    """Update now, check again, and copy a failure's text."""

    def __init__(self, view, row: Row) -> None:
        super().__init__(view, row)
        line = QHBoxLayout(self)
        line.setContentsMargins(0, 0, 0, 0)
        line.setSpacing(6)
        self.copy = QPushButton("Copy error")
        self.copy.clicked.connect(lambda: QGuiApplication.clipboard().setText(
            (self.store.update_state or {}).get("error") or ""))
        self.update_btn = QPushButton("Update")
        self.update_btn.clicked.connect(self.store.update_applet_async)
        self.recheck = icon_button("⟲", "Check for updates again", "Check for updates again")
        self.recheck.clicked.connect(self.store.refresh_update_status_async)
        for w in (self.copy, self.update_btn, self.recheck):
            line.addWidget(w)
        self.refresh()

    def _state(self) -> dict:
        return self.store.update_state or {"phase": "checking"}

    def refresh(self) -> None:
        s = self._state()
        self.copy.setVisible(bool(s.get("error")))
        self.update_btn.setEnabled(s.get("phase") not in ("checking", "updating", "restarting"))

    def status(self) -> Line:
        s = self._state()
        phase = s.get("phase")
        if phase == "checking":
            return Line("Comparing with origin…")
        if phase == "updating":
            return Line(s.get("step") or "Updating…")
        if phase == "restarting":
            return Line(f"Relaunched at {s.get('commit')}; this window is handing over")
        if phase == "error":
            return Line(s.get("error") or "unknown error", BAD)
        if s.get("error"):
            return Line(s["error"], WARN)
        behind, ahead = s.get("behind") or 0, s.get("ahead") or 0
        where = f"{s.get('commit')} on {s.get('branch')}"
        if not (ahead or behind):
            return Line(f"Up to date · {where}")
        said = (f"{behind} behind" if behind else "Nothing to pull") + \
            f" · {where} · upstream {s.get('upstream')}"
        if ahead:
            # A diverged checkout still updates, through a merge rather than a discard.
            said += f" · {ahead} local ahead" + (" (will merge)" if behind else "")
        return Line(said)


# MARK: Agents


def account_status(reading: claudeaccounts.Reading | None, now: float) -> str:
    """What an account row says its probe read: ``62% left · resets in 14h``."""
    if reading is None:
        return "no reading"
    text = f"{100 * reading.week_left:.0f}% left"
    if reading.resets_at is not None:
        hours = max(1, math.ceil((reading.resets_at - now) / 3600))
        text += f" · resets in {hours}h" if hours <= 48 else f" · resets in {round(hours / 24)}d"
    return text


def _account_id(entry: dict) -> str | None:
    parsed = claudeaccounts.parse([entry])
    return parsed[0].id if parsed else None


class ClaudeAccounts(Editor):
    spans = True
    # What the quota probe read of each account, by id; which ids are signed in; which
    # are set up.
    _readings_arrived = Signal(object, object, object)

    def __init__(self, view, row: Row) -> None:
        super().__init__(view, row)
        col = QVBoxLayout(self)
        col.setContentsMargins(0, 0, 0, 0)
        col.setSpacing(8)
        self._list = QVBoxLayout()
        self._list.setSpacing(8)
        col.addLayout(self._list)
        add = QPushButton("Add…")
        add.setToolTip("Pick a Claude Code config folder you signed in under")
        add.clicked.connect(self._add)
        col.addWidget(add, 0, Qt.AlignmentFlag.AlignLeft)
        self._readings: dict = {}
        self._signed_in: set[str] | None = None
        self._set_up: set[str] | None = None
        self._lines: list[tuple[QLabel, str, str]] = []
        self._built: list[str] | None = None
        self._readings_arrived.connect(self._on_readings)
        self._rebuild()
        self._probe()

    def opened(self) -> None:
        self._probe()

    def _set(self, entries: list[dict]) -> None:
        self.save(lambda: setattr(self.store, "claude_accounts", entries))
        self._rebuild()
        self._probe()
        self.view.refresh()

    def _add(self) -> None:
        chosen = self.view.pick_account_dir("Add a Claude Code account",
                                            os.path.expanduser("~"))
        # None listed stands for the default folder, which the first pick joins.
        entries = self.store.claude_accounts or [{"name": "", "dir": "~/.claude"}]
        if chosen and _account_id({"dir": chosen}) not in map(_account_id, entries):
            self._set([*entries, {"name": "", "dir": chosen}])

    def _choose(self, index: int) -> None:
        entries = self.store.claude_accounts
        chosen = self.view.pick_account_dir("Choose the account's folder",
                                            os.path.expanduser(entries[index]["dir"]))
        if chosen:
            entries[index]["dir"] = chosen
            self._set(entries)

    def _rename(self, index: int, name: str) -> None:
        entries = self.store.claude_accounts
        if index < len(entries) and entries[index]["name"] != name.strip():
            entries[index]["name"] = name.strip()
            self.save(lambda: setattr(self.store, "claude_accounts", entries))

    def _remove(self, index: int) -> None:
        entries = self.store.claude_accounts
        del entries[index]
        self._set(entries)

    def _raise(self, index: int) -> None:
        entries = self.store.claude_accounts
        entries[index - 1], entries[index] = entries[index], entries[index - 1]
        self._set(entries)

    def _editing(self) -> bool:
        return any(isinstance(w, QLineEdit) and w.hasFocus()
                   for w in self.findChildren(QLineEdit))

    def refresh(self) -> None:
        if [e["dir"] for e in self.store.claude_accounts] != self._built and not self._editing():
            self._rebuild()
        self._show_readings()

    def _rebuild(self) -> None:
        _clear(self._list)
        entries = self.store.claude_accounts
        self._built = [e["dir"] for e in entries]
        self._lines = []
        for i, entry in enumerate(entries):
            self._list.addWidget(self._account_row(i, entry))
        self._show_readings()

    def _account_row(self, index: int, entry: dict) -> QWidget:
        host = QWidget()
        line = QHBoxLayout(host)
        line.setContentsMargins(0, 0, 0, 0)
        line.setSpacing(8)
        where = os.path.expanduser(entry["dir"])
        name = QLineEdit(entry["name"])
        name.setPlaceholderText(os.path.basename(os.path.normpath(where)))
        name.setAccessibleName(f"Name: {entry['dir']}")
        name.setFixedWidth(130)
        name.editingFinished.connect(lambda i=index, f=name: self._rename(i, f.text()))
        line.addWidget(name)
        text = QVBoxLayout()
        text.setSpacing(1)
        path = ElidedLabel(entry["dir"], 12, tone_color(host))
        path.setToolTip(entry["dir"])
        text.addWidget(path)
        status = text_label("", 12, wrap=False)
        text.addWidget(status)
        line.addLayout(text, 1)
        choose = QPushButton("Choose…")
        choose.setAccessibleName(f"Pick another folder for this account: {entry['dir']}")
        choose.clicked.connect(lambda _=False, i=index: self._choose(i))
        up = icon_button("↑", "Move up: the order In order uses them in",
                         f"Move up: {entry['dir']}")
        up.setEnabled(index > 0)
        up.clicked.connect(lambda _=False, i=index: self._raise(i))
        remove = icon_button("✕", "Stop using this account",
                             f"Stop using this account: {entry['dir']}")
        remove.clicked.connect(lambda _=False, i=index: self._remove(i))
        for button in (choose, up, remove):
            line.addWidget(button)
        problem = "" if os.path.isdir(where) else "Folder not found"
        self._lines.append((status, _account_id(entry) or "", problem))
        return host

    def _probe(self) -> None:
        """Ask the quota probe about every account off the UI thread; it answers from
        its cache when it has asked lately."""
        if not self.store.claude_accounts:
            return

        def ask() -> None:
            from diplomat_runtime import quota

            try:
                answer = quota.readings()
                listed = claudeaccounts.configured()
                signed = {a.id for a in listed if quota.signed_in(a)}
                set_up = {a.id for a in listed if claudeaccounts.is_set_up(a)}
            except Exception:  # noqa: BLE001 - a probe failure is "no reading"
                answer, signed, set_up = {}, None, None
            self._readings_arrived.emit(answer, signed, set_up)

        self.store.start_background(ask, name="account-readings")

    def _on_readings(self, readings: object, signed: object, set_up: object) -> None:
        self._readings = readings if isinstance(readings, dict) else {}
        self._signed_in = signed if isinstance(signed, set) else None
        self._set_up = set_up if isinstance(set_up, set) else None
        self._show_readings()

    def _show_readings(self) -> None:
        now = time.time()
        for label, account_id, problem in self._lines:
            if problem:
                text, tone = problem, WARN
            elif self._signed_in is not None and account_id not in self._signed_in:
                text, tone = "Not signed in", WARN
            elif self._set_up is not None and account_id not in self._set_up:
                text, tone = "Not set up: run claude with it once", WARN
            else:
                text, tone = account_status(self._readings.get(account_id), now), NORMAL
            label.setText(text)
            paint(label, tone)


class AgentToken(Editor):
    """gh's own login, or a token file the spawned shell reads as ``GH_TOKEN``."""

    spans = True
    _GH, _FILE = "gh", "file"

    def __init__(self, view, row: Row) -> None:
        super().__init__(view, row)
        col = QVBoxLayout(self)
        col.setContentsMargins(0, 0, 0, 0)
        col.setSpacing(8)
        self.source = SegmentedControl([("Your gh login", self._GH),
                                        ("A token file", self._FILE)], tint=accent(self),
                                       font_px=12)
        self.source.changed.connect(self._on_source)
        col.addWidget(self.source, 0, Qt.AlignmentFlag.AlignLeft)
        self._file_row = QWidget()
        line = QHBoxLayout(self._file_row)
        line.setContentsMargins(0, 0, 0, 0)
        line.setSpacing(6)
        self.path = QLineEdit(self.store.agent_token_file)
        self.path.setPlaceholderText("/home/you/.config/diplomat/agent-token")
        self.path.setAccessibleName("Token file")
        self.path.setClearButtonEnabled(True)
        self.path.textChanged.connect(self._on_path)
        line.addWidget(self.path, 1)
        choose = QPushButton("Choose…")
        choose.clicked.connect(self._choose)
        line.addWidget(choose)
        col.addWidget(self._file_row)
        self._file = bool(self.store.agent_token_file)
        self.refresh()

    def _on_source(self, key: object) -> None:
        self._file = key == self._FILE
        if not self._file:
            self.path.clear()
        self.refresh()
        self.view.refresh_row(self.row.id)
        if self._file:
            self.path.setFocus()

    def _on_path(self, text: str) -> None:
        self.save(lambda: setattr(self.store, "agent_token_file", text))
        self.view.refresh_row(self.row.id)

    def _choose(self) -> None:
        start = os.path.dirname(os.path.expanduser(self.path.text())) or os.path.expanduser("~")
        chosen = self.view.pick_file("Choose the token file", start)
        if chosen:
            self.path.setText(chosen)

    def refresh(self) -> None:
        stored = self.store.agent_token_file
        if stored:
            self._file = True
        if not self.path.hasFocus() and self.path.text() != stored and (stored or not self._file):
            blocked = self.path.blockSignals(True)
            self.path.setText(stored)
            self.path.blockSignals(blocked)
        self.source.set_value(self._FILE if self._file else self._GH)
        self._file_row.setVisible(self._file)

    def status(self) -> Line | None:
        if not self._file:
            return None
        if not self.store.agent_token_file:
            return Line("Name the file. Until then agents use your gh login.")
        try:
            review.check_token("linux")
        except review.SpawnError as exc:
            return Line(f"Agents start nothing until this reads: {exc}", BAD)
        return Line("Agents read GH_TOKEN from it")


# MARK: Repositories


class RepoRoots(Editor):
    spans = True

    def __init__(self, view, row: Row) -> None:
        super().__init__(view, row)
        col = QVBoxLayout(self)
        col.setContentsMargins(0, 0, 0, 0)
        col.setSpacing(8)
        self._list = QVBoxLayout()
        self._list.setSpacing(8)
        col.addLayout(self._list)
        add = QPushButton("Add…")
        add.setToolTip("Pick another checkout Diplomat works on")
        add.clicked.connect(self._add)
        col.addWidget(add, 0, Qt.AlignmentFlag.AlignLeft)
        self._problems = 0
        self.store.local_repos_changed.connect(self._rebuild)
        self._rebuild()

    def _set(self, paths: list[str]) -> None:
        self.save(lambda: setattr(self.store, "repo_root_paths", paths))
        self._rebuild()
        self.view.refresh()

    def _add(self) -> None:
        chosen = self.view.pick_directory("Add a repo", os.path.dirname(review.repo_path()))
        # None listed stands for the default root, which the first pick joins.
        paths = self.store.repo_root_paths or [review.default_repo_path()]
        if chosen and chosen not in paths:
            self._set([*paths, chosen])

    def _choose(self, index: int) -> None:
        paths = self.store.repo_root_paths
        chosen = self.view.pick_directory("Choose the repo's checkout",
                                          os.path.expanduser(paths[index]))
        if chosen:
            paths[index] = chosen
            self._set(paths)

    def _remove(self, index: int) -> None:
        paths = self.store.repo_root_paths
        del paths[index]
        self._set(paths)

    def _raise(self, index: int) -> None:
        paths = self.store.repo_root_paths
        paths[index - 1], paths[index] = paths[index], paths[index - 1]
        self._set(paths)

    def _rebuild(self) -> None:
        """A line per picked root, primary first, named by the repo it resolved to or by
        what is wrong with it."""
        _clear(self._list)
        paths = self.store.repo_root_paths
        shadowed = bool(os.environ.get("DIPLOMAT_REPO"))
        # A guessed root is a stand-in, not a resolved checkout.
        resolved = {} if review.roots_guessed() else {r.path: r for r in review.repo_roots()}
        self._problems = 0
        for i, path in enumerate(paths):
            root = None if shadowed else resolved.get(os.path.expanduser(path))
            problem = "" if shadowed else root_problem(path, root)
            self._problems += bool(problem)
            name = root_label(root, list(resolved.values())) if root else path
            choose = QPushButton("Choose…")
            choose.setAccessibleName(f"Pick another checkout for this repo: {path}")
            choose.clicked.connect(lambda _=False, i=i: self._choose(i))
            up = icon_button("↑", "Move up: the first is where an agent starts when its "
                                  "task names no repo", f"Move up: {path}")
            up.setEnabled(i > 0)
            up.clicked.connect(lambda _=False, i=i: self._raise(i))
            remove = icon_button("✕", "Stop working on this repo",
                                 f"Stop working on this repo: {path}")
            remove.clicked.connect(lambda _=False, i=i: self._remove(i))
            self._list.addWidget(_path_row(name, problem, path, [choose, up, remove]))

    def status(self) -> Line | None:
        primary = review.repo_path()
        if os.environ.get("DIPLOMAT_REPO"):
            return Line(f"DIPLOMAT_REPO is set in this app's environment, so agents run in "
                        f"{primary} alone, whatever this list says. Unset it to use the list "
                        "again.", WARN)
        if self._problems:
            return Line("A repo above is not a checkout Diplomat can work in: fix or remove it.",
                        WARN)
        if not os.path.exists(os.path.join(primary, ".git")):
            root = review.repo_roots()[0]
            return Line(f"No git checkout at {primary}, so an agent would start in your home "
                        f"folder instead. Add the clone of {root.owner}/{root.repo}.", WARN)
        if not self.store.repo_root_paths:
            return Line(f"None listed, so agents work in {primary}")
        return None


class OtherRepos(Editor):
    spans = True

    def __init__(self, view, row: Row) -> None:
        super().__init__(view, row)
        col = QVBoxLayout(self)
        col.setContentsMargins(0, 0, 0, 0)
        col.setSpacing(8)
        self._list = QVBoxLayout()
        self._list.setSpacing(8)
        col.addLayout(self._list)
        add = QPushButton("Add…")
        add.setToolTip("Pick another checkout a pasted link may name")
        add.clicked.connect(self._add)
        col.addWidget(add, 0, Qt.AlignmentFlag.AlignLeft)
        self.store.local_repos_changed.connect(self._rebuild)
        self._rebuild()

    def _add(self) -> None:
        chosen = self.view.pick_directory("Choose another checkout",
                                          os.path.dirname(review.repo_path()))
        if chosen and chosen not in self.store.other_repo_paths:
            self.store.other_repo_paths = [*self.store.other_repo_paths, chosen]

    def _remove(self, path: str) -> None:
        self.store.other_repo_paths = [p for p in self.store.other_repo_paths if p != path]

    def _rebuild(self) -> None:
        """A line per listed checkout: the repo it is named by, or a warning where it
        answers for no GitHub or GitLab repo at all."""
        _clear(self._list)
        for checkout in self.store.local_checkouts:
            problem = ""
            if not checkout.slug:
                missing = not os.path.isdir(os.path.expanduser(checkout.path))
                problem = "Folder not found" if missing else "No GitHub or GitLab remote"
            remove = icon_button("✕", "Stop accepting links to this checkout",
                                 f"Remove {checkout.path}")
            remove.clicked.connect(lambda _=False, p=checkout.path: self._remove(p))
            self._list.addWidget(_path_row(checkout.slug, problem, checkout.path, [remove]))


# MARK: Reviews


class PerAuthorDepth(Editor):
    """Rows addressed by index, all rebuilt on an add or a remove: nothing else tells two
    rows naming one login apart."""

    spans = True

    def __init__(self, view, row: Row) -> None:
        super().__init__(view, row)
        col = QVBoxLayout(self)
        col.setContentsMargins(0, 0, 0, 0)
        col.setSpacing(8)
        self._list = QVBoxLayout()
        self._list.setSpacing(6)
        col.addLayout(self._list)
        buttons = QHBoxLayout()
        buttons.setSpacing(8)
        self.add = QPushButton("Add author")
        self.add.clicked.connect(lambda: self._add(""))
        self.add_me = QPushButton("Add me")
        self.add_me.clicked.connect(lambda: self._add(None))
        buttons.addWidget(self.add)
        buttons.addWidget(self.add_me)
        buttons.addStretch(1)
        col.addLayout(buttons)
        self._me: QLabel | None = None
        self._rebuild()

    def _set(self, i: int, **change: str) -> None:
        rows = self.store.auto_review_overrides
        rows[i] = dataclasses.replace(rows[i], **change)
        self.store.auto_review_overrides = rows

    def _add(self, login: str | None) -> None:
        self.store.auto_review_overrides = [*self.store.auto_review_overrides,
                                            autofix.AutoReviewOverride(login, "max")]
        self._rebuild()

    def _remove(self, i: int) -> None:
        rows = self.store.auto_review_overrides
        del rows[i]
        self.store.auto_review_overrides = rows
        self._rebuild()

    def _me_text(self) -> str:
        me = self.store.effective_me
        return f"Me (@{me})" if me else "Me"

    def _rebuild(self) -> None:
        _clear(self._list)
        self._me = None
        rows = self.store.auto_review_overrides
        self.add_me.setVisible(all(r.login is not None for r in rows))
        for i, r in enumerate(rows):
            line = QHBoxLayout()
            line.setSpacing(8)
            if r.login is None:
                self._me = text_label(self._me_text(), 13, tone=PRIMARY, wrap=False)
                line.addWidget(self._me, 1)
            else:
                login = QLineEdit(r.login)
                login.setPlaceholderText("login")
                login.setAccessibleName("Author's login")
                login.textChanged.connect(lambda text, i=i: self._set(i, login=text))
                line.addWidget(login, 1)
            depth = QComboBox()
            depth.setAccessibleName("Depth for this author")
            ids = review.depth_ids()
            for depth_id in ids:
                depth.addItem(depth_id.capitalize(), depth_id)
            depth.setCurrentIndex(ids.index(r.depth) if r.depth in ids else -1)
            depth.currentIndexChanged.connect(lambda n, i=i: self._set(i, depth=ids[n]))
            line.addWidget(depth)
            remove = icon_button("✕", "Remove this row", "Remove this row")
            remove.clicked.connect(lambda _=False, i=i: self._remove(i))
            line.addWidget(remove)
            self._list.addLayout(line)

    def refresh(self) -> None:
        if self._me is not None:
            self._me.setText(self._me_text())


# MARK: Pipeline


class PipelineRepos(Editor):
    """A switch per repo, named as its limits are."""

    spans = True

    def __init__(self, view, row: Row) -> None:
        super().__init__(view, row)
        self._grid = QGridLayout(self)
        self._grid.setContentsMargins(0, 0, 0, 0)
        self._grid.setHorizontalSpacing(12)
        self._grid.setVerticalSpacing(8)
        self._grid.setColumnStretch(0, 1)
        self.switches: dict[str, SwitchToggle] = {}
        self._syncing = False
        self.store.local_repos_changed.connect(self._rebuild)
        self._rebuild()

    def _rebuild(self) -> None:
        _clear(self._grid)
        self.switches = {}
        roots = review.repo_roots()
        for i, r in enumerate(roots):
            named = root_label(r, roots)
            self._grid.addWidget(text_label(named, 13, tone=PRIMARY, wrap=False), i, 0)
            switch = SwitchToggle(accent(self))
            switch.setAccessibleName(named)
            switch.setChecked(self.store.pipeline_on(r.key))
            switch.toggled.connect(lambda on, key=r.key: self._on(key, on))
            self._grid.addWidget(switch, i, 1)
            self.switches[r.key] = switch

    def _on(self, key: str, on: bool) -> None:
        """A repo switched on syncs at once, as a switch turned on does."""
        if self._syncing:
            return
        self.store.set_pipeline_root(key, on)
        if on:
            self.store.run_pipeline_sync_async()

    def refresh(self) -> None:
        # Not blockSignals: the knob moves on the switch's own toggled.
        self._syncing = True
        for key, switch in self.switches.items():
            switch.setChecked(self.store.pipeline_on(key))
        self._syncing = False


class PipelineLimits(Editor):
    """Each repo's Complexity and Risk limit and, on GitHub, its runs' Depth."""

    spans = True
    DIMS = (("complexity", "Complexity"), ("risk", "Risk"))

    def __init__(self, view, row: Row) -> None:
        super().__init__(view, row)
        self._grid = QGridLayout(self)
        self._grid.setContentsMargins(0, 0, 0, 0)
        self._grid.setHorizontalSpacing(12)
        self._grid.setVerticalSpacing(6)
        self._grid.setColumnStretch(0, 1)
        self.limits: dict[str, dict[str, QComboBox]] = {}
        self.depths: dict[str, QComboBox] = {}
        self.store.local_repos_changed.connect(self._rebuild)
        self._rebuild()

    def _combo(self, values: list[str], name: str) -> QComboBox:
        combo = QComboBox()
        combo.setAccessibleName(name)
        for value in values:
            combo.addItem(value.capitalize(), value)
        return combo

    def _rebuild(self) -> None:
        _clear(self._grid)
        self.limits, self.depths = {}, {}
        for column, title in enumerate(("Complexity", "Risk", "Depth"), 1):
            self._grid.addWidget(text_label(title, 12, wrap=False), 0, column)
        roots = review.repo_roots()
        for i, r in enumerate(roots, 1):
            named = root_label(r, roots)
            self._grid.addWidget(text_label(named, 13, tone=PRIMARY, wrap=False), i, 0)
            combos = {}
            for column, (dim, title) in enumerate(self.DIMS, 1):
                combo = self._combo(list(pipeline.LEVELS), f"{named} {title.lower()} limit")
                combo.currentIndexChanged.connect(
                    lambda _n, root=r, named=named: self._on_limit(root.key, named))
                self._grid.addWidget(combo, i, column)
                combos[dim] = combo
            self.limits[r.key] = combos
            if not r.is_gitlab:
                depth = self._combo(review.depth_ids(), f"{named} depth")
                depth.currentIndexChanged.connect(
                    lambda n, key=r.key, box=depth: self.store.set_pipeline_depth(
                        key, box.itemData(n)))
                self._grid.addWidget(depth, i, 3)
                self.depths[r.key] = depth
        self.refresh()

    @staticmethod
    def _show(combo: QComboBox, value: str) -> None:
        blocked = combo.blockSignals(True)
        combo.setCurrentIndex(max(0, combo.findData(value)))
        combo.blockSignals(blocked)

    def refresh(self) -> None:
        limits = self.store.pipeline_limits
        for key, combos in self.limits.items():
            limit = pipeline.limit(limits.get(key))
            for dim, combo in combos.items():
                self._show(combo, limit[dim])
        for key, combo in self.depths.items():
            self._show(combo, self.store.pipeline_depth(key))

    def _on_limit(self, key: str, named: str) -> None:
        """A raise acts at once, not a sync period later. Risk goes to high only once
        the screen's ``confirm_high_risk`` says yes."""
        combos = self.limits[key]
        limit = {dim: combo.currentData() for dim, combo in combos.items()}
        stored = pipeline.limit(self.store.pipeline_limits.get(key))
        if limit["risk"] == "high" != stored["risk"] and not self.view.confirm_high_risk(named):
            self._show(combos["risk"], stored["risk"])
            return
        self.store.set_pipeline_limit(key, limit)
        self.store.run_pipeline_sync_async()


class LinearLogin(Editor):
    """Sign in through Linear's MCP server, or with an API key, or sign out; each off
    the UI thread, its answer drawn as the row's status."""

    # A sign-in's or sign-out's answer: (what failed, why Linear did not revoke the
    # login, linear-whoami's answer after).
    _answered = Signal(str, str, object)
    # Linear's consent page, as the sign-in's core hands it over.
    _page_arrived = Signal(str)

    def __init__(self, view, row: Row) -> None:
        super().__init__(view, row)
        line = QHBoxLayout(self)
        line.setContentsMargins(0, 0, 0, 0)
        line.setSpacing(6)
        self.key = QLineEdit()
        self.key.setEchoMode(QLineEdit.EchoMode.Password)
        self.key.setPlaceholderText("Personal API key")
        self.key.setAccessibleName("Linear API key")
        self.key.setFixedWidth(200)
        self.key_save = QPushButton("Save")
        self.key_save.clicked.connect(self._on_key_save)
        self.key.returnPressed.connect(self.key_save.click)
        self.key_cancel = QPushButton("Cancel")
        self.key_cancel.clicked.connect(lambda: self._show_key(False))
        self.copy = QPushButton("Copy link")
        self.copy.clicked.connect(lambda: QGuiApplication.clipboard().setText(self._page[0]))
        self.button = QPushButton()
        self.button.clicked.connect(self._on_button)
        self.key_button = QPushButton("Use API key…")
        self.key_button.clicked.connect(lambda: self._show_key(True))
        for w in (self.key, self.key_save, self.key_cancel, self.copy, self.button,
                  self.key_button):
            line.addWidget(w)
        # linear-whoami's last answer; the last action's failure or warning; the sign-in's
        # consent page and whether it opened; whether the key line is open, and its key
        # being checked.
        self.me = pipeline.linear_whoami()
        self._note: Line | None = None
        self._page: tuple[str, bool] | None = None
        self.signing_in = self._cancelled = False
        self.key_shown = self.checking_key = False
        self._answered.connect(self._on_answered)
        self._page_arrived.connect(self._on_page)
        self.store.pipeline_sync_applied.connect(self._on_sync_applied)
        self.refresh()

    def _on_button(self) -> None:
        """Sign in…, Cancel or Sign out, as the button reads."""
        if self.signing_in:
            self._cancelled = True
            self.button.setEnabled(False)
            self._redraw()
            self.store.stop_linear_login()
            return
        signing_in = self.me is None
        self.signing_in = signing_in
        self._note = None
        # Live as Cancel; a sign-out cannot be cancelled.
        self.button.setEnabled(signing_in)
        self._redraw()

        def work() -> tuple[str, str]:
            if signing_in:
                return self.store.linear_login(lambda: self._cancelled,
                                               self._page_arrived.emit)[1], ""
            ok, text = pipeline.linear_logout()
            return ("", text) if ok else (text, "")

        self._act(work, "linear-login" if signing_in else "linear-logout")

    def _show_key(self, shown: bool) -> None:
        """Use API key… opens the key line, its Cancel closes it."""
        self.key_shown = shown
        self.key.clear()
        self._note = None
        self._redraw()
        if shown:
            self.key.setFocus()

    def _on_key_save(self) -> None:
        key = self.key.text()
        self.checking_key = True
        self._note = None
        self._redraw()
        self._act(lambda: (pipeline.linear_login_key(key)[1], ""), "linear-login-key")

    def _act(self, work: Callable[[], tuple[str, str]], name: str) -> None:
        def ask() -> None:
            # Always answer: the answer is what re-enables the row.
            try:
                error, warning = work()
            except Exception as exc:  # noqa: BLE001
                error, warning = str(exc) or type(exc).__name__, ""
            self._answered.emit(error, warning, pipeline.linear_whoami())

        self.store.start_background(ask, name=name)

    def _on_page(self, url: str) -> None:
        # A Cancel can land before the page does.
        if not self._cancelled:
            self._page = (url, QDesktopServices.openUrl(QUrl(url)))
            self._redraw()

    def _on_answered(self, error: str, warning: str, me: object) -> None:
        me = me if isinstance(me, dict) else None
        # Saved is what counts: a core killed after saving answers an error.
        signed_in = (self.signing_in or self.checking_key) and me is not None
        if self._cancelled:
            error = ""
        self.signing_in = self._cancelled = self.checking_key = False
        if me is not None:
            self.key_shown = False
            self.key.clear()
        self._page = None
        self.me = me
        self._note = (Line(error, BAD) if error
                      else Line(f"Signed out, but {warning}", WARN) if warning else None)
        self.button.setEnabled(True)
        self._redraw()
        if signed_in:
            self.store.run_pipeline_sync_async()

    def _on_sync_applied(self) -> None:
        # A sync forgets a login it can no longer refresh. An action under way reads it
        # once answered.
        if not self.signing_in and not self.checking_key and self.button.isEnabled():
            self.me = pipeline.linear_whoami()
            self._redraw()

    def _redraw(self) -> None:
        self.refresh()
        self.view.refresh_row(self.row.id)

    def refresh(self) -> None:
        keying = self.key_shown
        self.button.setText("Cancel" if self.signing_in
                            else "Sign in…" if self.me is None else "Sign out")
        self.button.setVisible(not keying)
        self.key_button.setVisible(self.me is None and not keying and not self.signing_in)
        for w in (self.key, self.key_save, self.key_cancel):
            w.setVisible(keying)
            w.setEnabled(not self.checking_key)
        self.copy.setVisible(self.signing_in)
        self.copy.setEnabled(self._page is not None and not self._cancelled)

    def status(self) -> Line:
        if self.signing_in:
            return Line("Waiting for the browser…" if self._page is None or self._page[1]
                        else "No browser opened: Copy link and paste it into one")
        if self.checking_key:
            return Line("Checking the key with Linear…")
        if self._note:
            return self._note
        if os.environ.get(pipeline.TOKEN_ENV):
            return Line(f"${pipeline.TOKEN_ENV}, which wins over the login")
        if self.me is not None:
            how = ("with an API key" if self.me.get("method") == "key"
                   else "through Linear's MCP server")
            return Line(f"Signed in as {self.me['user']} ({self.me['organization']}) {how}")
        # A problem only once a team needs it.
        teams, _ = pipeline.parse_linear_teams(self.store.pipeline_linear_teams_raw)
        return Line("Not signed in", BAD if teams else NORMAL)


# MARK: Slack


class SlackLogin(Editor):
    """Test asks Slack who Claude Code's Slack login is."""

    # The answer: (identity dict or None, error text).
    _tested = Signal(object, str)

    def __init__(self, view, row: Row) -> None:
        super().__init__(view, row)
        line = QHBoxLayout(self)
        line.setContentsMargins(0, 0, 0, 0)
        self.test = QPushButton("Test")
        self.test.setToolTip("Ask Slack who Claude Code's Slack login is")
        self.test.clicked.connect(self._on_test)
        line.addWidget(self.test)
        self._result: Line | None = None
        self._tested.connect(self._on_tested)

    def _on_test(self) -> None:
        self.test.setEnabled(False)
        self._result = Line("Asking Slack…")
        self.view.refresh_row(self.row.id)

        def ask() -> None:
            # Always answer: the answer is what re-enables the button.
            try:
                answer = comms.auth()
            except Exception as exc:  # noqa: BLE001
                answer = (None, str(exc) or type(exc).__name__)
            self._tested.emit(*answer)

        self.store.start_background(ask, name="comms-test")

    def _on_tested(self, me: object, error: str) -> None:
        self.test.setEnabled(True)
        self._result = (Line(f"✓ @{me.get('handle', '')} in "
                             f"{me.get('team') or me.get('teamID', '')}")
                        if isinstance(me, dict) else Line(f"✗ {error}", BAD))
        self.view.refresh_row(self.row.id)

    def status(self) -> Line | None:
        lines = [self._result] if self._result is not None else []
        if os.environ.get(comms.TOKEN_ENV):
            lines.append(Line(f"${comms.TOKEN_ENV}, which wins over Claude Code's login"))
        if not lines:
            return None
        return Line("\n".join(line.text for line in lines), lines[0].tone)


# MARK: Devices


class Allocator(Editor):
    """Install, update or reinstall the device allocator, uninstall it, check again."""

    MARKS = (("mcpRegistered", "MCP server"), ("skillInstalled", "skill"),
             ("ruleInstalled", "rule"), ("claudeMdInjected", "CLAUDE.md"))

    def __init__(self, view, row: Row) -> None:
        super().__init__(view, row)
        self._installer = allocator_installer(self.store)
        line = QHBoxLayout(self)
        line.setContentsMargins(0, 0, 0, 0)
        line.setSpacing(6)
        self.install = QPushButton("Install")
        self.install.clicked.connect(self._installer.install)
        self.uninstall = QPushButton("Uninstall")
        self.uninstall.clicked.connect(self._installer.uninstall)
        self.recheck = icon_button("⟲", "Check the install again", "Check the install again")
        self.recheck.clicked.connect(self._installer.recheck)
        for w in (self.install, self.uninstall, self.recheck):
            line.addWidget(w)
        self.refresh()

    def opened(self) -> None:
        self.store.refresh_allocator_install_async()

    def refresh(self) -> None:
        s = self.store.allocator_install
        installed, outdated = bool(s and s.get("installed")), bool(s and s.get("outdated"))
        self.install.setText("Update" if outdated else "Reinstall" if installed else "Install")
        self.uninstall.setVisible(installed)
        idle = not self._installer.busy()
        self.install.setEnabled(self._installer.ready() and idle)
        self.uninstall.setEnabled(idle)
        self.recheck.setEnabled(idle)

    def status(self) -> Line:
        summary, tint = allocator_summary()
        if tint is not None:
            return Line(summary.removeprefix("⚠ "), WARN)
        s = self.store.allocator_install
        if s is None:
            return Line("Checking the install…")
        if not s.get("installed"):
            return Line("Not installed")
        version = s.get("version") or "?"
        drift = [str(d) for d in s.get("drift") or []]
        said = [f"v{version} is out of date" + (f": {', '.join(drift)}" if drift else "")
                if s.get("outdated") else f"Installed · v{version}"]
        missing = [label for key, label in self.MARKS if not s.get(key)]
        if missing:
            said.append(f"missing its {', '.join(missing)}")
        if s.get("daemonRunning"):
            said.append("daemon running")
        return Line(" · ".join(said), WARN if s.get("outdated") or missing else NORMAL)


# MARK: Panel


class Tools(Editor):
    """Each tool card: shown or hidden, and its tint."""

    spans = True

    def __init__(self, view, row: Row) -> None:
        super().__init__(view, row)
        col = QVBoxLayout(self)
        col.setContentsMargins(0, 0, 0, 0)
        col.setSpacing(10)
        self.switches: dict[str, SwitchToggle] = {}
        self._syncing = False
        self.wells: dict[str, QPushButton] = {}
        self._titles: dict[str, QLabel] = {}
        for tool in tools():
            col.addWidget(self._tool_row(tool))
        self.refresh()

    def _tool_row(self, tool) -> QWidget:
        host = QWidget()
        line = QHBoxLayout(host)
        line.setContentsMargins(0, 0, 0, 0)
        line.setSpacing(10)
        line.addWidget(GlyphLabel(tool.glyph, 18, tone_color(host)))
        text = QVBoxLayout()
        text.setSpacing(1)
        title = text_label(tool.title, 13, tone=PRIMARY, wrap=False)
        text.addWidget(title)
        text.addWidget(text_label(tool.subtitle, 12, wrap=False))
        line.addLayout(text, 1)
        well = QPushButton()
        well.setFixedSize(34, 18)
        well.setToolTip(f"Tint for {tool.title}")
        well.setAccessibleName(f"Tint for {tool.title}")
        well.clicked.connect(lambda _=False, t=tool: self._pick(t.id, t.title))
        line.addWidget(well)
        switch = SwitchToggle(accent(host))
        switch.setAccessibleName(f"Show {tool.title}")
        switch.toggled.connect(lambda on, tid=tool.id: self._show(tid, on))
        line.addWidget(switch)
        self.switches[tool.id], self.wells[tool.id], self._titles[tool.id] = switch, well, title
        return host

    def _show(self, tool_id: str, on: bool) -> None:
        if self._syncing:
            return
        self.store.set_tool(tool_id, on)
        self.view.refresh()

    def _pick(self, tool_id: str, title: str) -> None:
        chosen = self.view.pick_color(QColor(self.store.tint(tool_id)), f"Tint for {title}")
        if chosen.isValid():
            self.store.set_tint(chosen.name(QColor.NameFormat.HexRgb).upper(), tool_id)
            self.refresh()

    def refresh(self) -> None:
        hidden = self.store.hidden_tools
        self._syncing = True
        for tool_id, switch in self.switches.items():
            switch.setChecked(tool_id not in hidden)
            self.wells[tool_id].setStyleSheet(
                f"QPushButton {{ background-color: {self.store.tint(tool_id)};"
                " border-radius: 4px; border: 1px solid rgba(128,128,128,0.5); }")
            paint(self._titles[tool_id], NORMAL if tool_id in hidden else PRIMARY)
        self._syncing = False


#: The editor each ``custom`` name draws.
EDITORS: dict[str, type[Editor]] = {
    "updateTime": UpdateTime,
    "update": UpdateStatus,
    "claudeAccounts": ClaudeAccounts,
    "agentToken": AgentToken,
    "repoRoots": RepoRoots,
    "otherRepos": OtherRepos,
    "perAuthorDepth": PerAuthorDepth,
    "pipelineRepos": PipelineRepos,
    "pipelineLimits": PipelineLimits,
    "linearLogin": LinearLogin,
    "slackLogin": SlackLogin,
    "allocator": Allocator,
    "tools": Tools,
}
