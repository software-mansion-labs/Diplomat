"""The operator's ``!Diplomat`` comments: which of a root's comments are commands no agent
took yet (the ones without the 👀 a queued command gets), and the ask they queue. Only the
forge's signed-in account commands the agents, and only in a comment nobody else edited: a
maintainer can edit anyone's comment on both forges. Twin of ``Commands.swift``, held to
the Swift smoke's verdicts by ``test_commands.py``.

The prompt text comes from ``assets/command.json``, plus ``gitlab.json`` for a GitLab
root; the assembly lives in Swift (``CommandConfig.buildPrompt``) and is reached through
the ``diplomat-core`` CLI.
"""

from __future__ import annotations

import unicodedata
from collections.abc import Sequence
from dataclasses import dataclass, field, replace
from datetime import datetime, timedelta, timezone

from . import promptcore
from .configbase import listed_payload
from .gh import GHError
from .prref import LocalRepo

#: How far before ``since`` a read starts again: clock skew, and a comment written while
#: the read before ran.
OVERLAP = timedelta(minutes=10)
#: The oldest a comment can be and still run, so how far back a root's first read goes,
#: while Settings sets none, and the range in days it may set.
LOOKBACK = timedelta(days=30)
LOOKBACK_DAYS_RANGE = range(1, 31)
#: GitHub's REST page size, which the reads ask for: a page this long may have more.
GITHUB_PAGE = 100
#: The most pages one read of a root follows on, each from the last one's ``held_at``; a
#: read still held after them resumes there on the next poll.
MAX_PAGES = 25
#: The most ids one ``commands-verify`` asks for: GraphQL's ``nodes(ids:)`` limit.
VERIFY_BATCH = 100

#: The queue verbs, two so that a GitLab merge request and an issue of one number, which
#: share an item key, are two asks.
PR_KIND = "command"
ISSUE_KIND = "command-issue"

_WORD = "!diplomat"


@dataclass(frozen=True)
class ForgeComment:
    """One comment a forge read returned. Twin of ``ForgeComment``; its JSON keys are
    the Swift field names."""

    #: GitHub's ``node_id``, or a GitLab note's gid as :func:`gitlab.commands` spells it.
    id: str
    url: str
    #: The PR / merge request / issue it is on.
    item_url: str
    number: int
    on_pr: bool
    author: str
    body: str
    #: ISO-8601 UTC with a ``Z``, so it compares with a window start as a string.
    created_at: str
    #: Who last edited it; "" for nobody, or for a REST row not yet verified.
    editor: str = ""
    #: An inline comment's file and line; "" / 0 otherwise.
    path: str = ""
    line: int = 0
    #: Whether the signed-in account put 👀 on it, the forge's record that an agent took
    #: it; False for a REST row not yet verified.
    reacted: bool = False

    def to_json(self) -> dict:
        return {"id": self.id, "url": self.url, "itemURL": self.item_url,
                "number": self.number, "onPR": self.on_pr, "author": self.author,
                "editor": self.editor, "body": self.body, "createdAt": self.created_at,
                "path": self.path, "line": self.line, "reacted": self.reacted}

    @staticmethod
    def from_json(obj: dict) -> ForgeComment:
        return ForgeComment(id=obj["id"], url=obj["url"], item_url=obj["itemURL"],
                            number=obj["number"], on_pr=obj["onPR"], author=obj["author"],
                            editor=obj["editor"], body=obj["body"],
                            created_at=obj["createdAt"], path=obj["path"], line=obj["line"],
                            reacted=obj["reacted"])


@dataclass(frozen=True)
class CommandMark:
    """How far one root's comments have been read. Twin of ``CommandMark``."""

    #: Where the next read starts, less :data:`OVERLAP`: :func:`iso`'s format.
    since: str
    #: The comments this machine queued, id -> ``created_at``, while a window can still
    #: return them, so one whose 👀 could not be added is not queued twice.
    seen: dict[str, str] = field(default_factory=dict)

    def to_json(self) -> dict:
        return {"since": self.since, "seen": dict(self.seen)}

    @staticmethod
    def from_json(obj: object) -> CommandMark | None:
        """A stored mark, or ``None`` for one that is not, as Swift's decode refuses it:
        that root reads as :data:`UNREAD`."""
        if not isinstance(obj, dict):
            return None
        since, seen = obj.get("since"), obj.get("seen")
        if not (isinstance(since, str) and isinstance(seen, dict)
                and all(isinstance(v, str) for v in seen.values())):
            return None
        return CommandMark(since, dict(seen))


#: The mark of a root not read yet: its first read goes back the whole lookback.
UNREAD = CommandMark("")


def iso(when: datetime) -> str:
    """``when`` in UTC as GitHub gives times and :mod:`gitlab` converts them, so times
    compare as strings."""
    return when.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _parse(at: str) -> datetime | None:
    try:
        when = datetime.fromisoformat(at.replace("Z", "+00:00"))
    except ValueError:
        return None
    return when if when.tzinfo is not None else None


def is_command(body: str) -> bool:
    """Starts, past leading whitespace, with ``!diplomat`` in any case, not followed by
    a letter, digit, ``_`` or ``-`` (general category L* or Nd, as ``Commands.isCommand``
    reads them): ``!Diplomatic`` is another word, and a quote of one or an agent's tagged
    comment is no command."""
    rest = body.lstrip(" \t\n\r")
    head = rest[:len(_WORD)]
    if not (head.isascii() and head.lower() == _WORD):
        return False
    after = rest[len(_WORD):len(_WORD) + 1]
    if not after:
        return True
    category = unicodedata.category(after)
    return not (category[0] == "L" or category == "Nd" or after in "_-")


def lookback_days(setting) -> int:
    """A setting of the lookback in days as the window takes it. Twin of
    ``Commands.lookbackDays``."""
    try:
        n = int(setting)
    except (TypeError, ValueError):
        return LOOKBACK.days
    return min(max(n, LOOKBACK_DAYS_RANGE[0]), LOOKBACK_DAYS_RANGE[-1])


def window_start(mark: CommandMark, now: datetime, days: int | None = None) -> str:
    """The ``since`` the forge is asked with: :data:`OVERLAP` before the mark, but no
    further back than ``days`` (:func:`lookback_days`). An unreadable mark,
    :data:`UNREAD`'s included, reads as the lookback."""
    floor = now - timedelta(days=lookback_days(days))
    since = _parse(mark.since)
    return iso(max(since - OVERLAP, floor) if since is not None else floor)


def _is_me(login: str, me: str) -> bool:
    """An empty ``me`` is no one: a deleted account's comment has no author either."""
    return bool(me) and login.lower() == me.lower()


def scan(comments: list[ForgeComment], me: str, mark: CommandMark,
         now: datetime, days: int | None = None) -> list[ForgeComment]:
    """The commands among ``comments`` to queue, oldest first (then by id), each once:
    authored by ``me`` and edited by nobody else, both case-insensitively, created in the
    window (an old comment edited into a command never counts), without 👀, and not
    ``seen``."""
    start = window_start(mark, now, days)
    taken: set[str] = set()
    out = []
    for c in comments:
        if (is_command(c.body) and _is_me(c.author, me)
                and (not c.editor or _is_me(c.editor, me)) and c.created_at >= start
                and not c.reacted and c.id not in mark.seen and c.id not in taken):
            taken.add(c.id)
            out.append(c)
    return sorted(out, key=lambda c: (c.created_at, c.id))


def advance(mark: CommandMark, taken: list[ForgeComment], now: datetime,
            held_at: str | None, deferred: Sequence[ForgeComment] = ()) -> CommandMark:
    """The mark after a read that began at ``now`` queued ``taken``: ``since`` is
    ``held_at`` for a read cut short by a full page, else ``now``, but no later than the
    oldest of ``deferred``, the commands left for a later read to offer again; ``seen``
    keeps only what a later window can still return."""
    since = min([held_at if held_at is not None else iso(now)]
                + [c.created_at for c in deferred])
    seen = {**mark.seen, **{c.id: c.created_at for c in taken}}
    parsed = _parse(since)
    floor = iso(parsed - OVERLAP) if parsed is not None else since
    return CommandMark(since, {k: v for k, v in seen.items() if v >= floor})


# MARK: - The forge reads


@dataclass(frozen=True)
class CommandPage:
    """One read of a root: its comments, and where the next read resumes when a page
    came back full (``None`` when none did). Twin of ``CommandRead.Page``."""

    comments: list[ForgeComment]
    held_at: str | None = None


def _str(value: object) -> str:
    return value if isinstance(value, str) else ""


def _rows(answer: object) -> list[dict]:
    if not isinstance(answer, list):
        raise GHError("a comment list was expected")
    return [r for r in answer if isinstance(r, dict)]


def read_github(issue_comments: object, review_comments: object, me: str) -> CommandPage:
    """The two decoded REST pages of a GitHub root (``issues/comments`` and
    ``pulls/comments``, each sorted by update, oldest first) as candidates: ``me``'s
    commands, their editor not yet known (:func:`read_verified`). Twin of
    ``CommandRead.github``."""
    issues, reviews = _rows(issue_comments), _rows(review_comments)

    def comment(row: dict, review: bool) -> ForgeComment | None:
        user = row.get("user")
        author = _str(user.get("login")) if isinstance(user, dict) else ""
        body = _str(row.get("body"))
        node, url = row.get("node_id"), row.get("html_url")
        if not (_is_me(author, me) and is_command(body)
                and isinstance(node, str) and isinstance(url, str)):
            return None
        item = url.split("#", 1)[0]
        last = ([p for p in item.split("/") if p] or [""])[-1]
        line = 0
        if review:
            line = next((n for n in (row.get("line"), row.get("original_line"))
                         if isinstance(n, int)), 0)
        return ForgeComment(id=node, url=url, item_url=item,
                            number=int(last) if last.isascii() and last.isdigit() else 0,
                            on_pr=review or "/pull/" in item, author=author, body=body,
                            created_at=_str(row.get("created_at")),
                            path=_str(row.get("path")) if review else "", line=line)

    held = [rows[-1].get("updated_at") for rows in (issues, reviews) if len(rows) >= GITHUB_PAGE]
    held = [at for at in held if isinstance(at, str)]
    return CommandPage([c for c in (comment(r, False) for r in issues) if c]
                       + [c for c in (comment(r, True) for r in reviews) if c],
                       min(held) if held else None)


def read_verified(candidates: list[ForgeComment], env: object) -> list[ForgeComment]:
    """``candidates`` with each one's ``author``, ``editor``, ``body`` and 👀 as the
    decoded ``commands-verify`` answer has them; one whose node is null or missing (deleted
    since) is dropped. Twin of ``CommandRead.verified``."""
    nodes = ((env.get("data") or {}).get("nodes")) if isinstance(env, dict) else None
    if not isinstance(nodes, list):
        raise GHError("the comments read again hold no nodes")
    by_id = {n["id"]: n for n in nodes if isinstance(n, dict) and isinstance(n.get("id"), str)}

    def login(user: object) -> str:
        return _str(user.get("login")) if isinstance(user, dict) else ""

    def reacted(groups: object) -> bool:
        return isinstance(groups, list) and any(
            isinstance(g, dict) and g.get("content") == "EYES"
            and g.get("viewerHasReacted") is True for g in groups)

    return [replace(c, author=login(node.get("author")), editor=login(node.get("editor")),
                    body=_str(node.get("body")), reacted=reacted(node.get("reactionGroups")))
            for c in candidates if (node := by_id.get(c.id)) is not None]


def read_decode(obj: dict) -> CommandPage:
    """The neutral JSON :func:`gitlab.commands` writes. Twin of ``CommandRead.decode``."""
    return CommandPage([ForgeComment.from_json(c) for c in obj["comments"]], obj.get("heldAt"))


def read_refusal(env: dict) -> str:
    """Why ``gitlab-commands-react`` added no 👀, from its payload's ``errors``; "" when it
    did. Twin of ``CommandRead.refusal``."""
    award = ((env or {}).get("data") or {}).get("awardEmojiAdd")
    if not isinstance(award, dict):
        return "GitLab answered no award"
    return "; ".join(str(e) for e in award.get("errors") or [])


# MARK: - The queued ask


@dataclass(frozen=True)
class CommandComment:
    """One comment of a :class:`CommandConfig`. Twin of ``CommandComment``."""

    url: str
    body: str
    created_at: str
    path: str = ""
    line: int = 0

    @staticmethod
    def of(c: ForgeComment) -> CommandComment:
        return CommandComment(c.url, c.body, c.created_at, c.path, c.line)

    def to_json(self) -> dict:
        return {"url": self.url, "body": self.body, "path": self.path, "line": self.line,
                "createdAt": self.created_at}

    @staticmethod
    def from_json(obj: dict) -> CommandComment:
        return CommandComment(obj["url"], obj["body"], obj["createdAt"], obj["path"],
                              obj["line"])


@dataclass(frozen=True)
class CommandConfig:
    """The ask the operator's ``!Diplomat`` comments on one PR or issue queue. Twin of
    ``CommandConfig``: :meth:`to_json` is its JSON, the ``RequestedWork.config`` and,
    with the root as ``home``, the ``build-prompt`` payload."""

    number: int
    on_pr: bool
    #: The PR / merge request / issue.
    url: str
    #: Oldest first: one agent handles every comment waiting on the item.
    comments: tuple[CommandComment, ...] = ()
    #: The root the item is in; ``None`` for ``assets/config.json``'s. Never in
    #: :meth:`to_json`.
    home: LocalRepo | None = None
    #: May post on, and resolve, threads others started (the root's switch). Never in
    #: :meth:`to_json`: set when the prompt is built.
    others_threads: bool = False

    @staticmethod
    def from_comment(c: ForgeComment) -> CommandConfig:
        """The ask of one comment."""
        return CommandConfig(c.number, c.on_pr, c.item_url, (CommandComment.of(c),))

    @property
    def verb(self) -> str:
        return PR_KIND if self.on_pr else ISSUE_KIND

    def adding(self, c: ForgeComment) -> CommandConfig:
        """This ask with ``c`` after its comments, unless it holds it already."""
        if any(x.url == c.url for x in self.comments):
            return self
        return replace(self, comments=(*self.comments, CommandComment.of(c)))

    def to_json(self) -> dict:
        return {"kind": self.verb, "number": self.number, "url": self.url,
                "comments": [c.to_json() for c in self.comments]}

    @staticmethod
    def from_json(obj: dict, home: LocalRepo | None = None) -> CommandConfig:
        """Raises ``ValueError`` for another kind's payload, ``KeyError`` for one missing
        a field; a missing ``comments`` reads as none."""
        kind = obj.get("kind")
        if kind not in (PR_KIND, ISSUE_KIND):
            raise ValueError(f"not a command: {kind}")
        return CommandConfig(obj["number"], kind == PR_KIND, obj["url"],
                             tuple(CommandComment.from_json(c) for c in obj.get("comments") or ()),
                             home)

    def prompt_payload(self) -> dict:
        """The inputs the prompt is assembled from, as ``diplomat-core`` reads them."""
        return {**self.to_json(), **listed_payload((), self.home),
                "othersThreads": self.others_threads}

    def build_prompt(self) -> str:
        return promptcore.build_prompt(self.prompt_payload())