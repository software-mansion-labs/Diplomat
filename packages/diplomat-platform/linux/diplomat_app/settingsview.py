"""Settings: a sidebar of pages under a search field, and the selected page or the
search's matches. Drawn from ``assets/settings.json`` (:mod:`settingsdata`), bound to the
Store by :mod:`settingsbind`, custom rows by :mod:`settingscustom`.

Built once and updated in place: a store refresh lands every few seconds, and a field
rebuilt under the cursor would lose what is being typed into it.
"""

from __future__ import annotations

import html
import re
from collections.abc import Callable

from PySide6.QtCore import QDir, QSize, Qt, QTimer, Signal
from PySide6.QtGui import QColor, QFontMetrics, QIcon, QPalette
from PySide6.QtWidgets import (
    QCheckBox,
    QColorDialog,
    QComboBox,
    QFileDialog,
    QFrame,
    QGridLayout,
    QHBoxLayout,
    QLabel,
    QLineEdit,
    QListWidget,
    QListWidgetItem,
    QMessageBox,
    QPushButton,
    QScrollArea,
    QSizePolicy,
    QSlider,
    QSpinBox,
    QStackedWidget,
    QToolButton,
    QVBoxLayout,
    QWidget,
)
from . import settingsbind as bind
from . import settingsdata
from .settingsbind import BAD, Line
from .settingscustom import (
    EDITORS,
    PRIMARY,
    Editor,
    StatusLabel,
    accent,
    paint,
    sized,
    text_label,
    tone_color,
)
from .settingsdata import Block, Page, Row
from .store import Store
from .widgets import SegmentedControl, SwitchToggle, glyph_icon

#: The widest a page's column grows: a label and its control read badly far apart.
COLUMN = 680
SIDEBAR = 210
#: Text past this width is a field of its own under the title.
FIELD = 260
#: Indent of a nested row under the one it depends on.
NEST = 22
#: A segmented choice of more than this many options is drawn as a menu.
SEGMENTS = 4


def _yes(_store: Store) -> bool:
    return True


class Slider(QWidget):
    """A slider over a row's range in its steps, with the value as text beside it and
    what the ends mean under it."""

    changed = Signal(int)

    def __init__(self, row: Row) -> None:
        super().__init__()
        self.row = row
        self.lo, hi = row.spec["range"]
        self.step = row.spec.get("step", 1)
        grid = QGridLayout(self)
        grid.setContentsMargins(0, 0, 0, 0)
        grid.setHorizontalSpacing(12)
        grid.setVerticalSpacing(0)
        self.slider = QSlider(Qt.Orientation.Horizontal)
        self.slider.setRange(0, (hi - self.lo) // self.step)
        self.slider.setFixedWidth(200)
        self.slider.setAccessibleName(row.title)
        self.label = text_label("", 13, tone=PRIMARY, wrap=False)
        self.label.setAlignment(Qt.AlignmentFlag.AlignRight | Qt.AlignmentFlag.AlignVCenter)
        metrics = QFontMetrics(self.label.font())
        self.label.setMinimumWidth(max(
            metrics.horizontalAdvance(settingsdata.slider_text(row, self.lo + i * self.step))
            for i in range(self.slider.maximum() + 1)))
        grid.addWidget(self.label, 0, 0)
        grid.addWidget(self.slider, 0, 1)
        ends = QHBoxLayout()
        ends.setContentsMargins(0, 0, 0, 0)
        for text in (row.spec.get("minLabel", ""), None, row.spec.get("maxLabel", "")):
            if text is None:
                ends.addStretch(1)
            else:
                ends.addWidget(text_label(text, 11, wrap=False))
        grid.addLayout(ends, 1, 1)
        self.slider.valueChanged.connect(self._on_moved)

    def _on_moved(self, position: int) -> None:
        value = self.lo + position * self.step
        self.label.setText(settingsdata.slider_text(self.row, value))
        self.changed.emit(value)

    def set_value(self, value: float) -> None:
        position = min(self.slider.maximum(), max(0, round((value - self.lo) / self.step)))
        blocked = self.slider.blockSignals(True)
        self.slider.setValue(position)
        self.slider.blockSignals(blocked)
        # The stored value, which a hand-edited config may hold between two steps.
        self.label.setText(settingsdata.slider_text(self.row, value))

    def value(self) -> int:
        return self.lo + self.slider.value() * self.step

    def minimum(self) -> int:
        return self.lo

    def maximum(self) -> int:
        return self.lo + self.slider.maximum() * self.step


class RowView(QWidget):
    """One setting: its title, help and on-demand long text on the left, its control on
    the right or under them, and its live status."""

    def __init__(self, view: SettingsView, row: Row) -> None:
        super().__init__()
        self.view, self.row, self.store = view, row, view.store
        self.editor: Editor | None = None
        self.note: Line | None = None
        self._drawn: bool | None = None
        self._syncing = False
        self._values: list = []
        body = QVBoxLayout(self)
        body.setContentsMargins(14 + (NEST if row.nested else 0), 11, 14, 11)
        body.setSpacing(8)
        self._top = QHBoxLayout()
        self._top.setSpacing(20)
        text = QVBoxLayout()
        text.setSpacing(3)
        head = QHBoxLayout()
        head.setSpacing(4)
        self.title = text_label(row.title, 13, tone=PRIMARY, wrap=False)
        head.addWidget(self.title, 0)
        self.info: QToolButton | None = None
        if row.more:
            self.info = QToolButton()
            self.info.setText("ⓘ")
            self.info.setCheckable(True)
            self.info.setAutoRaise(True)
            self.info.setToolTip("More about this setting")
            self.info.setAccessibleName(f"More about {row.title}")
            self.info.toggled.connect(self.set_more_open)
            head.addWidget(self.info, 0, Qt.AlignmentFlag.AlignVCenter)
        head.addStretch(1)
        text.addLayout(head)
        if row.help:
            text.addWidget(text_label(row.help, 12))
        self.more = text_label("", 12)
        self.more.setContentsMargins(10, 2, 0, 2)
        self.more.hide()
        text.addWidget(self.more)
        self.note_line = StatusLabel()
        self.status_line = StatusLabel()

        self.control = self._build_control()
        self.spans = self.editor.spans if self.editor else self._text_spans()
        if row.control == "text" and not self.spans:
            self.input.setFixedWidth(FIELD)
        self._top.addLayout(text, 1)
        if self.spans:
            body.addLayout(self._top)
            body.addWidget(self.control)
            body.addWidget(self.note_line)
            body.addWidget(self.status_line)
        else:
            text.addWidget(self.note_line)
            text.addWidget(self.status_line)
            self._top.addWidget(self.control, 0, Qt.AlignmentFlag.AlignVCenter)
            body.addLayout(self._top)

    # MARK: building

    def _text_spans(self) -> bool:
        if self.row.control != "text":
            return False
        metrics = QFontMetrics(self.control.font())
        widest = max(metrics.horizontalAdvance(bind.fill(self.store, t)) for t in
                     (self.row.spec.get("placeholder", ""), str(bind.read(self.store,
                                                                         self.row.id))))
        return widest > FIELD - 30

    def _write(self, setting_id: str, value) -> None:
        if not self._syncing:
            self.view.write(self.row, setting_id, value)

    def _build_control(self) -> QWidget:
        row, kind = self.row, self.row.control
        if kind == "custom":
            self.editor = EDITORS[row.custom](self.view, row)
            return self.editor
        if kind == "toggle":
            switch = SwitchToggle(accent(self))
            switch.setAccessibleName(row.title)
            switch.toggled.connect(lambda on: self._write(row.id, on))
            return self._with_actions(switch)
        if kind in ("segmented", "menu"):
            opts = bind.options(self.store, row)
            self._values = [value for value, _label, _on in opts]
            if kind == "segmented" and len(opts) <= SEGMENTS:
                picker = SegmentedControl([(label, value) for value, label, _ in opts],
                                          tint=accent(self), font_px=12)
                picker.setAccessibleName(row.title)
                picker.changed.connect(lambda value: self._write(row.id, value))
                return self._with_actions(picker)
            combo = QComboBox()
            combo.setAccessibleName(row.title)
            for value, label, enabled in opts:
                combo.addItem(label)
                if not enabled:
                    item = combo.model().item(combo.count() - 1)
                    item.setEnabled(False)
                    item.setToolTip("Not installed on this machine")
            combo.currentIndexChanged.connect(
                lambda i: i >= 0 and self._write(row.id, self._values[i]))
            return self._with_actions(combo)
        if kind == "slider":
            slider = Slider(row)
            slider.changed.connect(lambda value: self._write(row.id, value))
            return self._with_actions(slider)
        if kind == "number":
            lo, hi = row.spec["range"]
            spin = QSpinBox()
            spin.setRange(lo, hi)
            spin.setSingleStep(row.spec.get("step", 1))
            spin.setGroupSeparatorShown(True)
            spin.setKeyboardTracking(False)
            if row.spec.get("unit"):
                spin.setSuffix(f" {row.spec['unit']}")
            spin.setAccessibleName(row.title)
            spin.setMinimumWidth(130)
            spin.valueChanged.connect(lambda value: self._write(row.id, value))
            return self._with_actions(spin)
        if kind == "text":
            field = QLineEdit()
            field.setClearButtonEnabled(True)
            field.setAccessibleName(row.title)
            field.textChanged.connect(lambda text: self._write(row.id, text))
            return self._with_actions(field)
        if kind == "checks":
            host = QWidget()
            line = QHBoxLayout(host)
            line.setContentsMargins(0, 0, 0, 0)
            line.setSpacing(14)
            self.checks: dict[str, QCheckBox] = {}
            for item_id, label in row.items:
                box = QCheckBox(label)
                box.toggled.connect(lambda on, i=item_id: self._write(i, on))
                line.addWidget(box)
                self.checks[item_id] = box
            return self._with_actions(host)
        raise ValueError(f"settings.json: {row.id} has no control {kind!r}")

    def _with_actions(self, control: QWidget) -> QWidget:
        self.input = control
        if not self.row.actions:
            return control
        host = QWidget()
        line = QHBoxLayout(host)
        line.setContentsMargins(0, 0, 0, 0)
        line.setSpacing(8)
        line.addWidget(control, 1)
        for action_id, label in self.row.actions:
            button = QPushButton(label)
            button.clicked.connect(lambda _=False, a=action_id: self._act(a))
            line.addWidget(button)
        return host

    def _act(self, action_id: str) -> None:
        error = bind.ACTIONS[action_id](self.store)
        self.note = Line(error, bind.WARN) if error else None
        self.refresh()

    # MARK: state

    def set_more_open(self, shown: bool) -> None:
        if self.info is not None and self.info.isChecked() != shown:
            self.info.setChecked(shown)
            return
        if shown:
            self.more.setText(bind.fill(self.store, self.row.more))
        self.more.setVisible(shown)
        if not self.spans:
            self._top.setAlignment(self.control, Qt.AlignmentFlag.AlignTop if shown
                                   else Qt.AlignmentFlag.AlignVCenter)

    def shown(self) -> bool:
        return (self.row.shown(lambda i: bind.read(self.store, i))
                and bind.SHOW.get(self.row.id, _yes)(self.store))

    def live(self) -> bool:
        return (all(bind.read(self.store, i) for i in self.row.enable_if)
                and bind.ENABLE.get(self.row.id, _yes)(self.store))

    def status(self) -> Line | None:
        if self.editor is not None:
            return self.editor.status()
        line = bind.STATUS.get(self.row.id)
        return line(self.store) if line else None

    def refresh(self) -> bool:
        """Show the store's state; returns whether the row is drawn."""
        shown = self.shown()
        self.setVisible(shown)
        back, self._drawn = self._drawn is False and shown, shown
        if not shown:
            return False
        if back and self.editor is not None:
            # What it read while hidden (accounts under another runner) may be stale.
            self.editor.opened()
        live = self.live()
        self.setEnabled(live)
        self._syncing = True
        try:
            if self.editor is not None:
                self.editor.refresh()
            else:
                self._show_value()
        finally:
            self._syncing = False
        self.note_line.set_line(self.note)
        self.status_line.set_line(self.status())
        return True

    def _show_value(self) -> None:
        row, kind, control = self.row, self.row.control, self.input
        if kind == "checks":
            for item_id, box in self.checks.items():
                box.setChecked(bool(bind.read(self.store, item_id)))
            return
        value = bind.read(self.store, row.id)
        if kind == "toggle":
            control.setChecked(bool(value))
        elif isinstance(control, SegmentedControl):
            control.set_value(value)
        elif isinstance(control, QComboBox):
            if value in self._values:
                control.setCurrentIndex(self._values.index(value))
            else:
                control.setCurrentIndex(-1)
                control.setPlaceholderText(str(value))
        elif kind == "slider":
            control.set_value(value)
        elif kind == "number":
            if not control.hasFocus():
                control.setValue(int(value))
        elif kind == "text":
            control.setPlaceholderText(bind.fill(self.store, row.spec.get("placeholder", "")))
            if not control.hasFocus() and control.text() != value:
                control.setText(value)


class BlockView(QWidget):
    """A block: its title, its rows in one grouped section, and its footer."""

    def __init__(self, view: SettingsView, block: Block) -> None:
        super().__init__()
        col = QVBoxLayout(self)
        col.setContentsMargins(0, 0, 0, 0)
        col.setSpacing(7)
        if block.title:
            title = text_label(block.title, 13, tone=PRIMARY, wrap=False, bold=True)
            title.setContentsMargins(14, 0, 0, 0)
            col.addWidget(title)
        box = QFrame()
        box.setObjectName("group")
        box.setStyleSheet("QFrame#group { background-color: rgba(128, 128, 128, 0.08);"
                          " border: 1px solid rgba(128, 128, 128, 0.2); border-radius: 9px; }")
        rows = QVBoxLayout(box)
        rows.setContentsMargins(0, 2, 0, 2)
        rows.setSpacing(0)
        self.rows: list[tuple[QWidget | None, RowView]] = []
        for i, row in enumerate(block.rows):
            rule = None
            if i:
                rule = QFrame()
                rule.setFixedHeight(1)
                rule.setStyleSheet("background-color: rgba(128, 128, 128, 0.22);"
                                   " margin-left: 14px; margin-right: 14px;")
                rows.addWidget(rule)
            view_row = RowView(view, row)
            rows.addWidget(view_row)
            self.rows.append((rule, view_row))
        col.addWidget(box)
        if block.footer:
            footer = text_label(block.footer, 12)
            footer.setContentsMargins(14, 0, 14, 0)
            col.addWidget(footer)

    def refresh(self) -> None:
        drawn = False
        for rule, row in self.rows:
            shown = row.refresh()
            if rule is not None:
                rule.setVisible(shown and drawn)
            drawn = drawn or shown
        self.setVisible(drawn)


def _column(scroll: QScrollArea) -> QVBoxLayout:
    """``scroll`` made a pane whose content keeps to a centred column; the column's layout."""
    scroll.setWidgetResizable(True)
    scroll.setFrameShape(QFrame.Shape.NoFrame)
    scroll.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
    content = QWidget()
    outer = QHBoxLayout(content)
    outer.setContentsMargins(24, 0, 24, 0)
    outer.addStretch(1)
    column = QWidget()
    column.setMaximumWidth(COLUMN)
    column.setSizePolicy(QSizePolicy.Policy.Expanding, QSizePolicy.Policy.Preferred)
    outer.addWidget(column, 100)
    outer.addStretch(1)
    col = QVBoxLayout(column)
    col.setContentsMargins(0, 22, 0, 32)
    col.setSpacing(24)
    scroll.setWidget(content)
    return col


def _header(title: str, blurb: str) -> tuple[QWidget, StatusLabel]:
    host = QWidget()
    col = QVBoxLayout(host)
    col.setContentsMargins(14, 0, 14, 0)
    col.setSpacing(4)
    big = text_label(title, 22, tone=PRIMARY, wrap=False, bold=True)
    col.addWidget(big)
    col.addWidget(text_label(blurb, 13))
    state = StatusLabel()
    col.addWidget(state)
    return host, state


class PageView(QScrollArea):
    def __init__(self, view: SettingsView, page: Page) -> None:
        super().__init__()
        self.page = page
        col = _column(self)
        header, self.state = _header(page.title, page.blurb)
        col.addWidget(header)
        self.blocks = [BlockView(view, block) for block in page.blocks]
        for block in self.blocks:
            col.addWidget(block)
        col.addStretch(1)
        self._store = view.store

    def refresh(self) -> None:
        state = bind.PAGE_STATE.get(self.page.id)
        self.state.set_line(state(self._store) if state else None)
        for block in self.blocks:
            block.refresh()


def _marked(text: str, query: str) -> str:
    """``text`` as rich text, each case-insensitive match of ``query`` in bold."""
    if not query:
        return html.escape(text)
    parts = re.split(f"({re.escape(query)})", text, flags=re.IGNORECASE)
    return "".join(f"<b>{html.escape(p)}</b>" if i % 2 else html.escape(p)
                   for i, p in enumerate(parts))


class ResultRow(QFrame):
    """A search match: its title, the words it matched in, its value; a click opens its
    page."""

    def __init__(self, title: str, line: str, value: str, query: str,
                 open_: Callable[[], None]) -> None:
        super().__init__()
        self._open = open_
        self.setCursor(Qt.CursorShape.PointingHandCursor)
        self.setAccessibleName(title)
        row = QHBoxLayout(self)
        row.setContentsMargins(14, 10, 14, 10)
        row.setSpacing(16)
        text = QVBoxLayout()
        text.setSpacing(3)
        head = QLabel(_marked(title, query))
        head.setTextFormat(Qt.TextFormat.RichText)
        sized(head, 13)
        paint(head, PRIMARY)
        text.addWidget(head)
        if line:
            sub = QLabel(_marked(line, query))
            sub.setTextFormat(Qt.TextFormat.RichText)
            sub.setWordWrap(True)
            sized(sub, 12)
            paint(sub)
            text.addWidget(sub)
        row.addLayout(text, 1)
        if value:
            row.addWidget(text_label(value, 13, wrap=False), 0, Qt.AlignmentFlag.AlignVCenter)
        row.addWidget(text_label("›", 15, wrap=False), 0, Qt.AlignmentFlag.AlignVCenter)

    def mouseReleaseEvent(self, event) -> None:  # noqa: N802
        if event.button() == Qt.MouseButton.LeftButton and self.rect().contains(event.position().toPoint()):
            self._open()
        super().mouseReleaseEvent(event)


def _snippet(row: Row, query: str, more: str) -> str:
    """The line under a match: its help, or the sentence of its long text (``more``, its
    tokens filled) that matched, or for a match by keyword alone, that it is related."""
    q = query.casefold()
    if q in row.help.casefold() or q in row.title.casefold():
        return row.help
    at = more.casefold().find(q)
    if at >= 0:
        # Sentences end at ". ", not ".": a path or file name in one has dots of its own.
        start = more.rfind(". ", 0, at) + 1
        end = more.find(". ", at + len(q))
        return more[start:len(more) if end < 0 else end + 1].strip()
    return row.help or f"Related to “{query}”"


class SettingsView(QWidget):
    done = Signal()

    def __init__(self, store: Store) -> None:
        super().__init__()
        self.store = store
        self.pages = settingsdata.pages()
        self.page_id = self.pages[0].id

        root = QHBoxLayout(self)
        root.setContentsMargins(0, 0, 0, 0)
        root.setSpacing(0)
        root.addWidget(self._sidebar())
        rule = QFrame()
        rule.setFixedWidth(1)
        rule.setStyleSheet("background-color: rgba(128, 128, 128, 0.25);")
        root.addWidget(rule)

        self.stack = QStackedWidget()
        self.page_views: dict[str, PageView] = {}
        self.rows: dict[str, RowView] = {}
        for page in self.pages:
            view = PageView(self, page)
            self.page_views[page.id] = view
            self.stack.addWidget(view)
            for block in view.blocks:
                for _rule, row in block.rows:
                    self.rows[row.row.id] = row
        self.results = QScrollArea()
        self._results = _column(self.results)
        self.stack.addWidget(self.results)
        root.addWidget(self.stack, 1)

        for signal in (store.changed, store.autofix_changed, store.apiwatch_changed,
                       store.comms_changed, store.network_changed, store.pipeline_changed,
                       store.allocator_changed, store.update_changed, store.startup_changed,
                       store.cadences_changed, store.local_repos_changed):
            signal.connect(self.refresh)
        self.select(self.page_id)
        store.refresh_allocator_install_async()
        store.refresh_update_status_async()

    # MARK: sidebar

    def _sidebar(self) -> QWidget:
        host = QWidget()
        host.setFixedWidth(SIDEBAR)
        col = QVBoxLayout(host)
        col.setContentsMargins(10, 12, 10, 12)
        col.setSpacing(8)
        self.search = QLineEdit()
        self.search.setPlaceholderText("Search")
        self.search.setClearButtonEnabled(True)
        self.search.setAccessibleName("Search settings")
        self.search.addAction(glyph_icon("⌕", 16, tone_color(host)),
                              QLineEdit.ActionPosition.LeadingPosition)
        sized(self.search, 13)
        self.search.textChanged.connect(self._on_search)
        col.addWidget(self.search)

        self.sidebar = QListWidget()
        self.sidebar.setFrameShape(QFrame.Shape.NoFrame)
        self.sidebar.setIconSize(QSize(16, 16))
        self.sidebar.setHorizontalScrollBarPolicy(Qt.ScrollBarPolicy.ScrollBarAlwaysOff)
        self.sidebar.setStyleSheet(
            "QListWidget { background: transparent; font-size: 13px; outline: none; }"
            " QListWidget::item { padding: 5px 4px; border-radius: 6px; }"
            " QListWidget::item:selected { background-color: palette(highlight);"
            " color: palette(highlighted-text); }")
        ink = tone_color(host)
        on_accent = host.palette().color(QPalette.ColorRole.HighlightedText).name()
        for page in self.pages:
            icon = QIcon()
            icon.addPixmap(glyph_icon(page.glyph, 16, ink).pixmap(16, 16))
            icon.addPixmap(glyph_icon(page.glyph, 16, on_accent).pixmap(16, 16),
                           QIcon.Mode.Selected)
            item = QListWidgetItem(icon, page.title)
            item.setData(Qt.ItemDataRole.UserRole, page.id)
            self.sidebar.addItem(item)
        self.sidebar.currentItemChanged.connect(self._on_sidebar)
        col.addWidget(self.sidebar, 1)

        done = QPushButton("Done")
        done.clicked.connect(self.done.emit)
        col.addWidget(done)
        return host

    def _item(self, page_id: str) -> QListWidgetItem:
        return next(self.sidebar.item(i) for i in range(self.sidebar.count())
                    if self.sidebar.item(i).data(Qt.ItemDataRole.UserRole) == page_id)

    def _on_sidebar(self, item: QListWidgetItem | None, _previous) -> None:
        if item is None:
            return
        if self.search.text().strip():
            blocked = self.search.blockSignals(True)
            self.search.clear()
            self.search.blockSignals(blocked)
            self._show_all_pages()
        self.page_id = item.data(Qt.ItemDataRole.UserRole)
        self.stack.setCurrentWidget(self.page_views[self.page_id])
        self.refresh()

    def select(self, page_id: str) -> None:
        """Open ``page_id``'s page."""
        self.sidebar.setCurrentItem(self._item(page_id))
        self._on_sidebar(self._item(page_id), None)

    # MARK: search

    def _show_all_pages(self) -> None:
        for i in range(self.sidebar.count()):
            self.sidebar.item(i).setHidden(False)

    def _on_search(self, query: str) -> None:
        if not query.strip():
            self._show_all_pages()
            self.select(self.page_id)
            return
        found = self._matches(query.strip())
        pages = {page.id for page, _rows in found}
        blocked = self.sidebar.blockSignals(True)
        self.sidebar.setCurrentItem(None)
        for i in range(self.sidebar.count()):
            item = self.sidebar.item(i)
            item.setHidden(item.data(Qt.ItemDataRole.UserRole) not in pages)
        self.sidebar.blockSignals(blocked)
        self._draw_results(query.strip(), found)
        self.stack.setCurrentWidget(self.results)

    def _matches(self, query: str) -> list[tuple[Page, list[Row]]]:
        """Pages with a match among the rows drawn now, with those rows."""
        found = []
        for page, rows in settingsdata.search(self.pages, query):
            rows = [r for r in rows if self.rows[r.id].shown()]
            if rows or query.casefold() in page.title.casefold():
                found.append((page, rows))
        return found

    def _draw_results(self, query: str, found: list[tuple[Page, list[Row]]]) -> None:
        col = self._results
        while (item := col.takeAt(0)) is not None:
            if item.widget() is not None:
                item.widget().deleteLater()
        count = sum(len(rows) for _page, rows in found)
        pages = bind.plural(len(found), "page")
        blurb = (f"No settings match “{query}”." if not found else
                 f"{bind.plural(count, 'setting')} on {pages} match “{query}”." if count else
                 f"{pages} {'matches' if len(found) == 1 else 'match'} “{query}”.")
        header, _state = _header("Search", blurb)
        col.addWidget(header)
        for page, rows in found:
            block = QWidget()
            block_col = QVBoxLayout(block)
            block_col.setContentsMargins(0, 0, 0, 0)
            block_col.setSpacing(7)
            title = text_label(page.title, 13, tone=PRIMARY, wrap=False, bold=True)
            title.setContentsMargins(14, 0, 0, 0)
            block_col.addWidget(title)
            box = QFrame()
            box.setObjectName("group")
            box.setStyleSheet("QFrame#group { background-color: rgba(128, 128, 128, 0.08);"
                              " border: 1px solid rgba(128, 128, 128, 0.2);"
                              " border-radius: 9px; }")
            lines = QVBoxLayout(box)
            lines.setContentsMargins(0, 2, 0, 2)
            lines.setSpacing(0)
            entries = [(r.title, _snippet(r, query, bind.fill(self.store, r.more)),
                        bind.value_text(self.store, r),
                        lambda p=page.id, r=r: self.open(p, r.id, query)) for r in rows]
            if not rows:
                entries = [(page.title, page.blurb, "", lambda p=page.id: self.open(p))]
            for i, (name, line, value, open_) in enumerate(entries):
                if i:
                    rule = QFrame()
                    rule.setFixedHeight(1)
                    rule.setStyleSheet("background-color: rgba(128, 128, 128, 0.22);"
                                       " margin-left: 14px; margin-right: 14px;")
                    lines.addWidget(rule)
                lines.addWidget(ResultRow(name, line, value, query, open_))
            block_col.addWidget(box)
            col.addWidget(block)
        col.addStretch(1)

    def open(self, page_id: str, row_id: str | None = None, query: str = "") -> None:
        """Leave the search for ``page_id``, at ``row_id`` with its long text open when
        that is where ``query`` matched."""
        self.select(page_id)
        if row_id is None:
            return
        row = self.rows[row_id]
        q = query.casefold()
        if q and q in row.row.more.casefold() and not any(
                q in t.casefold() for t in (row.row.title, row.row.help)):
            row.set_more_open(True)
        scroll = self.page_views[page_id]
        QTimer.singleShot(0, self, lambda: scroll.ensureWidgetVisible(row, 0, 60))

    # MARK: updates

    def refresh(self) -> None:
        """Redraw what is on screen from the store."""
        if self.stack.currentWidget() is not self.results:
            self.page_views[self.page_id].refresh()
        elif self.isVisible():
            # Every match is rebuilt: not for a hidden screen, which opened() redraws.
            self._on_search(self.search.text())

    def refresh_row(self, row_id: str) -> None:
        self.rows[row_id].refresh()

    def note(self, row_id: str, line: Line | None) -> None:
        """A note under ``row_id`` until its next save: a write the disk refused."""
        self.rows[row_id].note = line
        self.refresh_row(row_id)

    def write(self, row: Row, setting_id: str, value) -> None:
        error = bind.write(self.store, setting_id, value)
        self.rows[row.id].note = Line(error, BAD) if error else None
        self.refresh()

    def opened(self) -> None:
        """The screen came up: read what may have changed without a signal."""
        bind.forget_probes()
        self.store.refresh_startup_async()
        for row in self.rows.values():
            if row.editor is not None:
                row.editor.opened()
        if self.stack.currentWidget() is self.results:
            self._on_search(self.search.text())
        else:
            self.refresh()

    def row(self, row_id: str) -> RowView:
        return self.rows[row_id]

    # MARK: dialogs, which tests stand in for

    def confirm_high_risk(self, named: str) -> bool:
        """Twin of ``HighRiskLimit.ask``."""
        box = QMessageBox(self)
        box.setWindowTitle("Are you sure?")
        box.setText("Are you sure?")
        box.setInformativeText(
            f"{named}'s fast track will take high-risk items and merge them with no human "
            "review. A PR its diff floor holds at high risk, such as one touching CI, "
            "dependencies or secrets, still needs a takeover.")
        box.setIcon(QMessageBox.Icon.Warning)
        box.setStandardButtons(QMessageBox.StandardButton.Cancel
                               | QMessageBox.StandardButton.Yes)
        box.setDefaultButton(QMessageBox.StandardButton.Cancel)
        box.button(QMessageBox.StandardButton.Yes).setText("Allow high risk")
        return box.exec() == QMessageBox.StandardButton.Yes

    def pick_directory(self, title: str, start: str) -> str:
        return QFileDialog.getExistingDirectory(self, title, start)

    def pick_account_dir(self, title: str, start: str) -> str:
        """A folder picker that shows dot-folders, where Claude Code's live."""
        dialog = QFileDialog(self, title, start)
        dialog.setFileMode(QFileDialog.FileMode.Directory)
        dialog.setOptions(QFileDialog.Option.ShowDirsOnly
                          | QFileDialog.Option.DontUseNativeDialog)
        dialog.setFilter(QDir.Filter.AllDirs | QDir.Filter.Hidden | QDir.Filter.NoDotAndDotDot)
        return dialog.selectedFiles()[0] if dialog.exec() and dialog.selectedFiles() else ""

    def pick_file(self, title: str, start: str) -> str:
        return QFileDialog.getOpenFileName(self, title, start)[0]

    def pick_color(self, initial: QColor, title: str) -> QColor:
        return QColorDialog.getColor(initial, self, title)