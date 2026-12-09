"""The Comms screen — what the Slack watcher has seen, and what came of it.

Draws the folded Comms log (``Store.comms_items``, from ``diplomat-core comms-feed``)
as **Conversations** (one row per Slack channel, the newest ping's first, each opening
into a replica of its chat with every triage under the messages it read) and **Jobs**
(every ping that queued work, and how far it has got). The macOS twin ``CommsView.swift``
draws the same fold.

What a row and its replica show is worked out apart from the widgets
(:func:`conversations`, :func:`replica`), and each kind of replica line is drawn by its
own builder (``ConversationRow.BUILDERS``).
"""

from __future__ import annotations

from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

from PySide6.QtCore import Qt, QUrl, Signal
from PySide6.QtGui import QDesktopServices, QFont, QFontMetrics, QPalette
from PySide6.QtWidgets import (
    QApplication,
    QFrame,
    QHBoxLayout,
    QLabel,
    QPushButton,
    QSizePolicy,
    QVBoxLayout,
    QWidget,
)

from diplomat_runtime import comms
from diplomat_runtime.models import Fmt
from . import bans, glyphs
from .store import Store
from .widgets import ElidedLabel, GlyphLabel, muted, plain_tooltip, tint_bg

#: assets/audit-categories.json → comms.colorHex.
TINT = "#007AFF"
_RED, _GREEN, _ORANGE, _GREY = "#FF3B30", "#34C759", "#FF9500", glyphs.MUTED


def _text_color() -> str:
    """ElidedLabel paints with an explicit pen, which the theme does not reach."""
    return QApplication.palette().color(QPalette.ColorRole.WindowText).name()


def _secondary(size: int) -> str:
    """Quieter than the text, yet readable on a row's tint, which ``muted`` is not."""
    return f"color: {tint_bg(_text_color(), 0.6)}; font-size: {size}px;"


def _card() -> tuple[QFrame, QVBoxLayout]:
    """Not ``widgets.card_host``: its unscoped stylesheet paints the fill behind every
    label inside too, and these cards hold rows with fills of their own."""
    host = QFrame()
    host.setObjectName("commsCard")
    host.setStyleSheet("#commsCard { background-color: rgba(128,128,128,0.07);"
                       " border-radius: 8px; }")
    col = QVBoxLayout(host)
    col.setContentsMargins(8, 8, 8, 8)
    col.setSpacing(6)
    return host, col


_REASON_WORD = {"dm": "DM", "mention": "@mention", "thread": "thread reply"}
_ACTION_WORD = {"review": "review", "fix_issue": "fix issue", "bump": "bump",
                "investigate": "investigate", "injection": "injection", "none": "no action"}

#: The newest conversations listed, and the newest pings an opened one replays.
MAX_CONVERSATIONS = 30
MAX_MESSAGES = 50

WAITING = "waiting for the next poll's triage"
NOT_ACTED = "not acted on yet"


def ban_mark(item: dict) -> str | None:
    """The red chip on a ping: ``INJECTION · BANNED`` for the one that got its sender
    banned or found them banned already, ``BANNED SENDER`` for one a banned sender sent,
    and ``BANNED`` for an ask whose run a ban stopped."""
    decision = item.get("decision") or {}
    outcome = str(item.get("outcome") or "")
    if decision.get("action") == "injection" and (
            outcome.startswith(Store.COMMS_BANNED_OUTCOME_PREFIX)
            or outcome.endswith(Store.COMMS_ALREADY_BANNED_SUFFIX)):
        return "INJECTION · BANNED"
    if comms.from_banned_sender(decision) or outcome == Store.COMMS_SENDER_BANNED_OUTCOME:
        return "BANNED SENDER"
    if Store.comms_stopped_by_ban(item):
        return "BANNED"
    return None


# MARK: - what a row and its replica show


def _sent(item: dict) -> tuple[int, str]:
    """Where a ping sits in its chat: its Slack ts, then its id."""
    message = item.get("message") or {}
    return comms.ts_number(message.get("ts")), str(message.get("id", ""))


def sent_at(item: dict) -> datetime | None:
    """When Slack says the message was sent; when the tick took it, for a ts it cannot
    read."""
    n = _sent(item)[0]
    if n:
        return datetime.fromtimestamp(n // 1_000_000, timezone.utc)
    return comms.parse_iso(str(item.get("at") or ""))


def _today(now: datetime | None) -> date:
    return (now or datetime.now(timezone.utc)).astimezone().date()


def day_text(day: date, now: datetime | None = None) -> str:
    """Twin of ``CommsClock.day``: "Today", "Yesterday", "Mon 7 Dec"."""
    today = _today(now)
    if day == today:
        return "Today"
    if day == today - timedelta(days=1):
        return "Yesterday"
    return f"{day:%a} {day.day} {day:%b}"


def short_time(when: datetime | None, now: datetime | None = None) -> str:
    """Twin of ``CommsClock.short``: a clock today, the day before."""
    if when is None or when.astimezone().date() == _today(now):
        return Fmt.clock(when)
    return day_text(when.astimezone().date(), now)


def awaiting_triage(item: dict) -> bool:
    """No triage has answered it yet: a ping the fold marks ``triagedWith`` another is
    answered by that one's decision."""
    return not item.get("decision") and not item.get("triagedWith")


def readable(text: str, me: dict | None) -> str:
    """``<@me>`` as ``@handle``."""
    uid, handle = str((me or {}).get("userID") or ""), str((me or {}).get("handle") or "")
    return text.replace(f"<@{uid}>", f"@{handle}") if uid else text


@dataclass
class Conversation:
    """One Slack channel's pings, a DM's or a channel's with its threads, oldest first.
    The rows an ask for several targets adds (``comms.is_extra_target``) are not pings of
    their own: ``extras`` holds them by the id of their message."""

    channel: str
    pings: list[dict]
    extras: dict[str, list[dict]]

    @property
    def newest(self) -> dict:
        return self.pings[-1]

    @property
    def is_dm(self) -> bool:
        return bool((self.newest.get("message") or {}).get("isDM"))

    @property
    def senders(self) -> list[str]:
        """Who wrote its pings, in the order they first did."""
        return list(dict.fromkeys(Store.comms_sender(p["message"]) for p in self.pings))

    @property
    def title(self) -> str:
        """A DM's person, a group DM's people (as far as its pings show them, past three
        counted), or ``#channel``."""
        if not self.is_dm:
            return Store.comms_place(self.newest["message"])
        people = self.senders
        return ", ".join(people[:3]) + (f" +{len(people) - 3}" if len(people) > 3 else "")

    @property
    def names_sender(self) -> bool:
        """Whether the row names who wrote its newest message."""
        return not self.is_dm or len(self.senders) > 1

    @property
    def triage(self) -> dict | None:
        """The ping holding its newest triage: its newest ping, or the one that ping was
        triaged with."""
        newest = self.newest
        if newest.get("decision"):
            return newest
        held = newest.get("triagedWith")
        return next((p for p in self.pings if p["message"].get("id") == held), None)

    @property
    def banned(self) -> bool:
        rows = self.pings + [x for xs in self.extras.values() for x in xs]
        return any(ban_mark(i) for i in rows)


def conversations(items: list[dict]) -> list[Conversation]:
    """Every channel of ``items`` (the feed), the one with the newest ping first."""
    pings: dict[str, list[dict]] = {}
    extras: dict[str, dict[str, list[dict]]] = {}
    for item in items:
        message = item.get("message") or {}
        channel = str(message.get("channelID") or "")
        if comms.is_extra_target(message):
            base = str(message.get("id", "")).split("#", 1)[0]
            extras.setdefault(channel, {}).setdefault(base, []).append(item)
        else:
            pings.setdefault(channel, []).append(item)
    out = [Conversation(c, sorted(ps, key=_sent), extras.get(c, {}))
           for c, ps in pings.items()]
    return sorted(out, key=lambda c: _sent(c.newest), reverse=True)


def replica(conv: Conversation,
            now: datetime | None = None) -> list[tuple[str, dict | None, bool]]:
    """The opened row, line by line: ``(kind, item, show_sender)``. Each of the newest
    :data:`MAX_MESSAGES` pings is a ``message``, its sender named when it differs from
    the one before or a ``day`` line comes first: before the first message of a day other
    than today's, and of each day after it. A ping holding a decision has its ``triage``
    line, and a ``target`` line per extra target, after the newest message that decision
    answers (an injection's group can hold messages newer than its own); a run of pings no
    triage has answered yet ends in one ``waiting`` line."""
    shown = conv.pings[-MAX_MESSAGES:]
    holders = {p["message"].get("id"): p for p in conv.pings if p.get("decision")}
    # By id(): the newest shown ping each holder answers, then the holder after each.
    newest_read: dict[int, tuple[dict, dict]] = {}
    for item in shown:
        holder = item if item.get("decision") else holders.get(item.get("triagedWith"))
        if holder is not None:
            newest_read[id(holder)] = (holder, item)
    triage_after = {id(item): holder for holder, item in newest_read.values()}
    out: list[tuple[str, dict | None, bool]] = []
    before, before_day = None, _today(now)
    for i, item in enumerate(shown):
        message = item["message"]
        sender = Store.comms_sender(message)
        when = sent_at(item)
        day = when.astimezone().date() if when else before_day
        new_day = day != before_day
        if new_day:
            out.append(("day", item, False))
        out.append(("message", item, new_day or sender != before))
        before, before_day = sender, day
        holder = triage_after.get(id(item))
        if holder is not None:
            out.append(("triage", holder, False))
            out += [("target", x, False)
                    for x in conv.extras.get(str(holder["message"].get("id")), [])]
        if awaiting_triage(item) and (i + 1 == len(shown)
                                       or not awaiting_triage(shown[i + 1])):
            out.append(("waiting", None, False))
    return out


def triage_text(item: dict) -> str:
    """What a triage line says beside its pill: the quoted words of an injection, why a
    banned sender's message was not triaged, or the summary."""
    d = item.get("decision") or {}
    if d.get("action") == "injection":
        return f"“{d.get('evidence', '')}” - {d.get('reason', '')}"
    if comms.from_banned_sender(d):
        return str(d.get("reason") or "")
    return str(d.get("summary") or d.get("reason") or "")


def reason_chips(message: dict) -> list[str]:
    out = []
    for r in message.get("reasons") or []:
        if r == "keyword":
            out.append(f"keyword:{message.get('keyword') or ''}")
        else:
            out.append(_REASON_WORD.get(r, r))
    return out


# MARK: - widgets


def _clear(layout) -> None:
    while layout.count():
        item = layout.takeAt(0)
        w = item.widget()
        if w is not None:
            # Hidden first: a show its layout queued this turn would open it as a window of its own.
            w.hide()
            w.setParent(None)
            w.deleteLater()
        elif item.layout() is not None:
            _clear(item.layout())


def _plain(text: str) -> QLabel:
    """Never markup: the text comes from Slack, directly or through a triage of it."""
    label = QLabel(text)
    label.setTextFormat(Qt.TextFormat.PlainText)
    return label


def _wrapped(text: str, style: str, *, selectable: bool = False) -> QLabel:
    label = _plain(text)
    label.setWordWrap(True)
    label.setStyleSheet(style)
    if selectable:
        label.setTextInteractionFlags(Qt.TextInteractionFlag.TextSelectableByMouse)
    return label


def _chip(text: str, tint: str) -> QLabel:
    chip = _plain(text)
    chip.setStyleSheet(
        f"color: {tint}; background-color: {tint_bg(tint, 0.15)}; border-radius: 5px;"
        " padding: 1px 5px; font-size: 8px; font-weight: 700;"
    )
    return chip


def _clock(iso: str | None) -> str:
    when = comms.parse_iso(iso or "")
    return Fmt.clock(when) if when else "—"


def report_path(item: dict) -> Path | None:
    key = str(item.get("queueKey") or "")
    if not key.startswith("investigate:"):
        return None
    path = comms.reports_dir() / f"{key.split(':', 1)[1]}.md"
    return path if path.is_file() else None


def job_status(item: dict, waiting: set[str]) -> str:
    """``not queued``: the ask left the queue without starting (cancelled, retired by
    its PR closing, or dispatched to a terminal that never ran it)."""
    if item.get("finishedAt"):
        return "done"
    if item.get("startedAt") and not comms.never_started(item):
        return "running"
    return "queued" if item.get("queueKey") in waiting else "not queued"


def action_chip(decision: dict | None) -> tuple[str, str]:
    """The triage's pill on a ping: its word (and number, as ``CommsSettings.ref``
    writes it) and tint."""
    if not decision:
        return "AWAITING TRIAGE", _GREY
    if comms.from_banned_sender(decision):
        return "BANNED SENDER", _RED
    action = str(decision.get("action", "none"))
    word = _ACTION_WORD.get(action, action)
    if decision.get("number"):
        repo = str(((decision.get("targets") or [{}])[0] or {}).get("repo") or "")
        word += f" {repo.rpartition('/')[2]}#{decision['number']}"
    return word.upper(), {"none": _GREY, "injection": _RED}.get(action, _GREEN)


def every(secs: float) -> str:
    """The poll period as the status line says it: ``5m``, ``1h``, ``90s``."""
    s = int(secs)
    return Fmt.duration(s) if s >= 60 and s % 60 == 0 else f"{s}s"


def _flat(text: str) -> str:
    return " ".join(str(text).split())


def _small_button(text: str, on_click) -> QPushButton:
    btn = QPushButton(text)
    btn.setCursor(Qt.CursorShape.PointingHandCursor)
    btn.setStyleSheet("font-size: 9px; padding: 1px 6px;")
    btn.clicked.connect(lambda _=False: on_click())
    return btn


def _clock_label(text: str) -> QLabel:
    label = QLabel(text)
    label.setStyleSheet(muted(9, mono=True))
    return label


#: The title's widest, past which it is elided (whole in the tooltip).
_TITLE_PX = 180
_INDENT = 14
_TRIAGE_FILL = "rgba(128,128,128,0.09)"


class _Line(QWidget):
    clicked = Signal()

    def mouseReleaseEvent(self, event) -> None:  # noqa: N802
        if event.button() == Qt.MouseButton.LeftButton:
            self.clicked.emit()
        super().mouseReleaseEvent(event)


class ConversationRow(QFrame):
    """One line: unread dot, who or where, the unread count, the newest triage's pill,
    the newest message cut to fit and its time. A click on that line opens or closes the
    chat under it (:func:`replica`); a click in the chat only selects its text."""

    #: (channel id, now expanded)
    toggled = Signal(str, bool)

    def __init__(self, conv: Conversation, *, unread: int, me: dict | None = None,
                 expanded: bool = False) -> None:
        super().__init__()
        self.conv = conv
        self.unread = unread
        self.me = me
        self.details: QWidget | None = None
        self.setObjectName("conversationRow")
        fill = tint_bg(TINT, 0.12) if unread else "rgba(128,128,128,0.05)"
        edge = _RED if conv.banned else TINT if unread else "transparent"
        self.setStyleSheet(
            f"#conversationRow {{ background-color: {fill}; border-radius: 6px;"
            f" border-left: 3px solid {edge}; }}"
        )
        self._col = QVBoxLayout(self)
        self._col.setContentsMargins(6, 3, 6, 3)
        self._col.setSpacing(4)
        self.line = self._build_line()
        self.line.clicked.connect(self._toggle)
        self._col.addWidget(self.line)
        if expanded:
            self.set_expanded(True)

    def _build_line(self) -> _Line:
        conv, newest = self.conv, self.conv.newest
        message = newest["message"]
        host = _Line()
        host.setCursor(Qt.CursorShape.PointingHandCursor)
        line = QHBoxLayout(host)
        line.setContentsMargins(0, 0, 0, 0)
        line.setSpacing(6)
        self.dot = QLabel("●" if self.unread else "")
        self.dot.setFixedWidth(8)
        self.dot.setStyleSheet(f"color: {TINT}; font-size: 8px;")
        line.addWidget(self.dot)
        font = QFont()
        font.setPixelSize(10)
        font.setBold(True)
        self.title = _plain(QFontMetrics(font).elidedText(
            conv.title, Qt.TextElideMode.ElideRight, _TITLE_PX))
        self.title.setFont(font)
        self.title.setToolTip(plain_tooltip(conv.title))
        line.addWidget(self.title)
        if self.unread:
            line.addWidget(_chip(str(self.unread), TINT))
        triage = conv.triage
        decision = (triage or {}).get("decision")
        if triage is not None:
            line.addWidget(_chip(*action_chip(decision)))
        elif awaiting_triage(newest):
            line.addWidget(_chip(*action_chip(None)))
        # A banned sender's untriaged message says it in its pill already.
        if conv.banned and not comms.from_banned_sender(decision):
            line.addWidget(_chip(f"{glyphs.G_BAN} BANNED", _RED))
        text = _flat(readable(str(message.get("text", "")), self.me))
        if conv.names_sender:
            text = f"{Store.comms_sender(message)}: {text}"
        self.text = ElidedLabel(text, 10, _text_color())
        line.addWidget(self.text, 1)
        line.addWidget(_clock_label(short_time(sent_at(newest))))
        return host

    @property
    def expanded(self) -> bool:
        return self.details is not None and not self.details.isHidden()

    def set_expanded(self, on: bool) -> None:
        """Built on the first open: a conversation replays up to :data:`MAX_MESSAGES`."""
        if on and self.details is None:
            self.details = self._build_details()
            self._col.addWidget(self.details)
        if self.details is not None:
            self.details.setVisible(on)

    def _toggle(self) -> None:
        self.set_expanded(not self.expanded)
        self.toggled.emit(self.conv.channel, self.expanded)

    def _build_details(self) -> QWidget:
        host = QWidget()
        col = QVBoxLayout(host)
        col.setContentsMargins(_INDENT, 2, 0, 2)
        col.setSpacing(3)
        for kind, item, show_sender in replica(self.conv):
            col.addWidget(self.BUILDERS[kind](self, item, show_sender))
        return host

    def _message(self, item: dict, show_sender: bool) -> QWidget:
        message = item["message"]
        host = QWidget()
        col = QVBoxLayout(host)
        col.setContentsMargins(0, 4 if show_sender else 0, 0, 0)
        col.setSpacing(1)
        if show_sender:
            who = _plain(Store.comms_sender(message))
            who.setStyleSheet("font-weight: 700; font-size: 10px;")
            col.addWidget(who)
        line = QHBoxLayout()
        line.setSpacing(6)
        line.addWidget(_wrapped(readable(str(message.get("text", "")), self.me),
                                "font-size: 10px;", selectable=True), 1)
        chips = [c for c in reason_chips(message) if c not in ("DM", _REASON_WORD["thread"])]
        if message.get("threadTS"):
            chips.insert(0, _REASON_WORD["thread"])
        for chip in chips:
            line.addWidget(_chip(chip, TINT), 0, Qt.AlignmentFlag.AlignTop)
        line.addWidget(_clock_label(Fmt.clock(sent_at(item))), 0, Qt.AlignmentFlag.AlignTop)
        col.addLayout(line)
        return host

    def _triage(self, item: dict, _show_sender: bool) -> QWidget:
        """A ban of the sender says itself in place of the pill; a ban that stopped the
        asked-for run sits beside it."""
        host, line = self._triage_host()
        mark = ban_mark(item)
        if mark in (None, "BANNED"):
            line.addWidget(_chip(*action_chip(item.get("decision"))), 0,
                           Qt.AlignmentFlag.AlignTop)
        if mark:
            line.addWidget(_chip(f"{glyphs.G_BAN} {mark}", _RED), 0, Qt.AlignmentFlag.AlignTop)
        words = QVBoxLayout()
        words.setSpacing(1)
        said = triage_text(item)
        if said:
            words.addWidget(_wrapped(said, "font-size: 9px;", selectable=True))
        words.addWidget(_wrapped(f"→ {item.get('outcome') or NOT_ACTED}", _secondary(9)))
        line.addLayout(words, 1)
        url = str(item["message"].get("permalink") or "")
        if url:
            line.addWidget(_small_button(
                "Open in Slack", lambda: QDesktopServices.openUrl(QUrl(url))),
                0, Qt.AlignmentFlag.AlignTop)
        return host

    def _target(self, item: dict, _show_sender: bool) -> QWidget:
        host, line = self._triage_host()
        line.addWidget(_chip(*action_chip(item.get("decision"))), 0, Qt.AlignmentFlag.AlignTop)
        line.addWidget(_wrapped(f"→ {item.get('outcome') or NOT_ACTED}", _secondary(9)), 1)
        return host

    def _day(self, item: dict, _show_sender: bool) -> QWidget:
        host = QWidget()
        line = QHBoxLayout(host)
        line.setContentsMargins(0, 4, 0, 0)
        line.setSpacing(6)
        label = _plain(day_text(sent_at(item).astimezone().date()))
        label.setStyleSheet(_secondary(9) + " font-weight: 700;")
        line.addWidget(label)
        rule = QFrame()
        rule.setFrameShape(QFrame.Shape.HLine)
        rule.setStyleSheet("color: rgba(128,128,128,0.25);")
        line.addWidget(rule, 1)
        return host

    def _waiting(self, _item: None, _show_sender: bool) -> QWidget:
        label = _plain(WAITING)
        label.setStyleSheet(_secondary(9) + " font-style: italic;")
        return label

    @staticmethod
    def _triage_host() -> tuple[QFrame, QHBoxLayout]:
        host = QFrame()
        host.setObjectName("triageLine")
        host.setStyleSheet(f"#triageLine {{ background-color: {_TRIAGE_FILL};"
                           " border-radius: 4px; }")
        line = QHBoxLayout(host)
        line.setContentsMargins(6, 2, 4, 2)
        line.setSpacing(6)
        return host, line

    BUILDERS = {"day": _day, "message": _message, "triage": _triage, "target": _target,
                "waiting": _waiting}


class JobRow(QFrame):
    """One line: the job, its latest time (every time in the tooltip), the report of an
    investigation, and its status."""

    _STATUS_TINT = {"done": _GREEN, "running": glyphs.AGENT_LIVE, "queued": _ORANGE,
                    "not queued": _GREY}

    def __init__(self, item: dict, status: str) -> None:
        super().__init__()
        self.setObjectName("jobRow")
        self.setStyleSheet("#jobRow { background-color: rgba(128,128,128,0.05);"
                           " border-radius: 6px; }")
        line = QHBoxLayout(self)
        line.setContentsMargins(8, 3, 8, 3)
        line.setSpacing(6)
        self.label = ElidedLabel(str(item.get("label") or item.get("queueKey") or ""),
                                 10, _text_color())
        line.addWidget(self.label, 1)

        times = [f"asked {_clock(item.get('at'))}"]
        if item.get("startedAt"):
            times.append(f"started {_clock(item['startedAt'])}")
        if item.get("finishedAt"):
            times.append(f"done {_clock(item['finishedAt'])}")
        self.when = QLabel(times[-1])
        self.when.setStyleSheet(muted(9, mono=True))
        self.setToolTip(" · ".join(times))
        line.addWidget(self.when)
        report = report_path(item)
        if report is not None:
            line.addWidget(_small_button(
                "Report",
                lambda p=str(report): QDesktopServices.openUrl(QUrl.fromLocalFile(p))))
        line.addWidget(_chip(status.upper(), self._STATUS_TINT.get(status, _GREY)))


class BannedSenderRow(QFrame):
    """One line per banned Slack sender: who, where, when, and the words that did it,
    cut to fit (whole in the tooltip)."""

    def __init__(self, ban: bans.BannedAuthor) -> None:
        super().__init__()
        line = QHBoxLayout(self)
        line.setContentsMargins(0, 0, 0, 0)
        line.setSpacing(6)
        line.addWidget(GlyphLabel(glyphs.G_BAN, 14, _RED, font_px=12))
        who = _plain(ban.name)
        who.setStyleSheet("font-weight: 700; font-size: 10px;")
        who.setToolTip(plain_tooltip(str(ban.slack_id)))
        line.addWidget(who)
        if ban.place:
            place = _plain(ban.place)
            place.setStyleSheet(muted(9))
            line.addWidget(place)
        when = _plain(bans.when_text(ban))
        when.setStyleSheet(muted(9))
        line.addWidget(when)
        why = ban.evidence or ban.reason or ""
        self.quote = ElidedLabel(f"“{_flat(why)}”" if ban.evidence else _flat(why), 9,
                                 _text_color())
        if why:
            self.quote.setToolTip(plain_tooltip(why))
        line.addWidget(self.quote, 1)
        url = bans.place_url(ban)
        if url:
            line.addWidget(_small_button(
                "Open in Slack", lambda u=url: QDesktopServices.openUrl(QUrl(u))))


class CommsView(QWidget):
    done = Signal()

    def __init__(self, store: Store) -> None:
        super().__init__()
        self.store = store
        self.setStyleSheet("CommsView { background: transparent; }")
        #: `commsSeenAt` as of opening, which decides the rows drawn as new: opening
        #: moves the setting itself.
        self._seen_before = store.comms_seen_at
        #: Channel ids; survive the rebuild every store signal causes, and each opening
        #: starts closed.
        self._expanded: set[str] = set()

        col = QVBoxLayout(self)
        col.setContentsMargins(0, 0, 0, 0)
        col.setSpacing(8)
        col.addLayout(self._build_header())

        self.status = _plain("")
        self.status.setStyleSheet(muted(10))
        self.status.setWordWrap(True)
        col.addWidget(self.status)

        self.error_banner = _plain("")
        self.error_banner.setWordWrap(True)
        self.error_banner.setStyleSheet(
            f"background-color: {tint_bg(_RED, 0.85)}; color: white; border-radius: 6px;"
            " padding: 6px; font-size: 10px;"
        )
        col.addWidget(self.error_banner)

        self.bans_host, self.bans_col = _card()
        self.bans_host.setStyleSheet(
            f"#commsCard {{ background-color: {tint_bg(_RED, 0.07)}; border-radius: 8px; }}")
        col.addWidget(self.bans_host)

        self.empty = self._build_empty()
        col.addWidget(self.empty)

        self.body = QWidget()
        body = QHBoxLayout(self.body)
        body.setContentsMargins(0, 0, 0, 0)
        body.setSpacing(12)
        self.conversations_host, self.conversations_col = _card()
        self.jobs_host, self.jobs_col = _card()
        for host in (self.conversations_host, self.jobs_host):
            host.setSizePolicy(QSizePolicy.Policy.Expanding, QSizePolicy.Policy.Maximum)
        left = QVBoxLayout()
        left.addWidget(self.conversations_host)
        left.addStretch(1)
        right = QVBoxLayout()
        right.addWidget(self.jobs_host)
        right.addStretch(1)
        body.addLayout(left, 3)
        body.addLayout(right, 2)
        col.addWidget(self.body)
        col.addStretch(1)

        store.comms_changed.connect(self.rebuild)
        store.tasks_changed.connect(self.rebuild)
        # The ban list is re-read with the activity feed.
        store.activity_changed.connect(self.rebuild)
        self.rebuild()

    def _build_header(self) -> QHBoxLayout:
        row = QHBoxLayout()
        row.setContentsMargins(2, 0, 2, 0)
        row.setSpacing(6)
        row.addWidget(GlyphLabel(glyphs.G_COMMS, 16, TINT, font_px=14))
        title = QLabel("Comms")
        title.setStyleSheet("font-weight: 700; font-size: 13px;")
        row.addWidget(title)
        row.addStretch(1)
        self.poll_btn = QPushButton("Poll now")
        self.poll_btn.setToolTip("Ask Slack for new pings now rather than at the next tick")
        self.poll_btn.clicked.connect(self.store.run_comms_poll_async)
        row.addWidget(self.poll_btn)
        done = QPushButton("Done")
        done.setStyleSheet("font-weight: 700;")
        done.clicked.connect(self.done.emit)
        row.addWidget(done)
        return row

    def _build_empty(self) -> QWidget:
        """Until a tick says who the login is. It holds the error, so the banner does
        not say it twice."""
        host, col = _card()
        col.setContentsMargins(14, 14, 14, 14)
        col.setSpacing(8)
        head = QLabel("Comms reads Slack as you, through Claude Code's Slack login")
        head.setWordWrap(True)
        head.setStyleSheet("font-weight: 700; font-size: 12px;")
        col.addWidget(head)
        self.empty_error = _plain("")
        self.empty_error.setWordWrap(True)
        self.empty_error.setStyleSheet(f"color: {_RED}; font-size: 10px;")
        col.addWidget(self.empty_error)
        return host

    def open(self) -> None:
        self._seen_before = self.store.comms_seen_at
        self._expanded.clear()
        self.store.mark_comms_seen()
        self.rebuild()

    # MARK: rebuild

    def _status_text(self) -> str:
        st = self.store
        if not st.comms_enabled:
            return "Off — turn Comms on in Settings to watch Slack."
        me = st.comms_identity or {}
        if me.get("handle"):
            text = f"Watching as @{me['handle']} in {me.get('teamID', '')}"
        else:
            text = "Watching Slack"
        when = st.comms_last_poll
        text += f" · last poll {Fmt.clock(when)}" if when else " · waiting for the first poll"
        return text + f" · every {every(comms.poll_secs())}"

    def rebuild(self) -> None:
        known = self.store.comms_identity is not None
        items = self.store.comms_items
        empty = not known and not items
        self.empty.setVisible(empty)
        self.status.setText(self._status_text())
        error = self.store.comms_error
        self.empty_error.setVisible(bool(error))
        self.empty_error.setText(error or "")
        self.error_banner.setVisible(bool(error) and not empty)
        self.error_banner.setText(f"⚠ {error}" if error else "")
        self.body.setVisible(not empty)
        seen = comms.parse_iso(self._seen_before)

        senders = sorted((b for b in self.store.banned_authors if b.is_slack),
                         key=lambda b: b.at or "", reverse=True)
        _clear(self.bans_col)
        self.bans_host.setVisible(bool(senders))
        if senders:
            head = self._section_head("BANNED SENDERS", len(senders))
            note = QLabel("prompt injection: never triaged · un-ban in the panel's "
                          "Banned list")
            note.setStyleSheet(muted(9))
            head.addWidget(note)
            self.bans_col.addLayout(head)
            for b in senders:
                self.bans_col.addWidget(BannedSenderRow(b))

        _clear(self.conversations_col)
        convs = conversations(items)

        def is_unread(item: dict) -> bool:
            at = comms.parse_iso(str(item.get("at", "")))
            return seen is None or (at is not None and at > seen)

        unread = {c.channel: sum(map(is_unread, c.pings)) for c in convs}
        new = sum(unread.values())
        self.conversations_col.addLayout(self._section_head(
            "CONVERSATIONS", len(convs), f"{new} new" if new else None))
        if not convs:
            none = QLabel("No pings yet. A DM, an @-mention, a keyword or a reply in a "
                          "thread you posted in lands here.")
            none.setStyleSheet(muted(10))
            none.setWordWrap(True)
            self.conversations_col.addWidget(none)
        for conv in convs[:MAX_CONVERSATIONS]:
            row = ConversationRow(conv, unread=unread[conv.channel],
                                  me=self.store.comms_identity,
                                  expanded=conv.channel in self._expanded)
            row.toggled.connect(self._note_expanded)
            self.conversations_col.addWidget(row)

        jobs = [i for i in items if i.get("queueKey")]
        waiting = ({t.id for t in self.store.queued_tasks}
                   | {t.id for t in self.store.starting_tasks})
        _clear(self.jobs_col)
        self.jobs_col.addLayout(self._section_head("JOBS", len(jobs)))
        if not jobs:
            none = QLabel("Nothing queued from Slack yet.")
            none.setStyleSheet(muted(10))
            self.jobs_col.addWidget(none)
        for item in jobs:
            self.jobs_col.addWidget(JobRow(item, job_status(item, waiting)))

    def _note_expanded(self, channel: str, on: bool) -> None:
        (self._expanded.add if on else self._expanded.discard)(channel)

    @staticmethod
    def _section_head(title: str, count: int, caption: str | None = None) -> QHBoxLayout:
        row = QHBoxLayout()
        t = QLabel(title)
        t.setStyleSheet(muted(10, bold=True))
        row.addWidget(t)
        c = QLabel(str(count))
        c.setStyleSheet(muted(10, mono=True))
        row.addWidget(c)
        if caption:
            new = QLabel(caption)
            new.setStyleSheet(f"color: {TINT}; font-size: 10px; font-weight: 700;")
            row.addWidget(new)
        row.addStretch(1)
        return row
