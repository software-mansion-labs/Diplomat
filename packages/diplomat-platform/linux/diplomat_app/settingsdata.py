"""The Settings screen as ``assets/settings.json`` has it: pages of blocks of rows, the
Store attribute each row id names, how a slider's value reads, and the search. Qt-free.
"""

from __future__ import annotations

import re
from collections.abc import Iterator
from dataclasses import dataclass, field
from functools import lru_cache

from diplomat_runtime import core

PLATFORM = "linux"

#: Ids whose Store attribute is not their plain snake_case: an acronym is one word.
ATTR_OVERRIDES = {
    "prAutofixCI": "pr_autofix_ci",
    "pipelinePRModel": "pipeline_pr_model",
    "pipelineMirrorGitHub": "pipeline_mirror_github",
    "pipelineMirrorGitLab": "pipeline_mirror_gitlab",
    "minFreeDiskGiB": "min_free_disk_gib",
}


def attr(setting_id: str) -> str:
    """The Store attribute a row's or a checks item's id names."""
    return ATTR_OVERRIDES.get(setting_id) or re.sub(r"(?<!^)(?=[A-Z])", "_", setting_id).lower()


@dataclass(frozen=True)
class Row:
    id: str
    title: str
    control: str
    help: str = ""
    more: str = ""
    nested: bool = False
    #: Bool settings that must all be on for the row to be live.
    enable_if: tuple[str, ...] = ()
    #: ``{"id", "equals" | "notEquals"}``: the row is drawn only then.
    show_if: dict | None = field(default=None, compare=False)
    keywords: tuple[str, ...] = ()
    #: ``(id, label)`` buttons after the control.
    actions: tuple[tuple[str, str], ...] = ()
    #: The control's own fields (options, range, format, placeholder, items, custom…).
    spec: dict = field(default_factory=dict, compare=False)

    @property
    def custom(self) -> str:
        return self.spec.get("custom", "")

    @property
    def items(self) -> list[tuple[str, str]]:
        """A checks row's ``(id, label)`` items."""
        return [(i["id"], i["label"]) for i in self.spec.get("items", [])]

    def shown(self, value_of) -> bool:
        """Whether ``show_if`` holds, ``value_of`` reading a setting by id."""
        if not self.show_if:
            return True
        value = value_of(self.show_if["id"])
        if "equals" in self.show_if:
            return value == self.show_if["equals"]
        return value != self.show_if["notEquals"]


@dataclass(frozen=True)
class Block:
    title: str
    footer: str
    rows: tuple[Row, ...]


@dataclass(frozen=True)
class Page:
    id: str
    title: str
    glyph: str
    blurb: str
    blocks: tuple[Block, ...]

    def rows(self) -> Iterator[Row]:
        for block in self.blocks:
            yield from block.rows


def _row(raw: dict) -> Row:
    enable_if = raw.get("enableIf", ())
    return Row(
        id=raw["id"], title=raw["title"], control=raw["control"], help=raw.get("help", ""),
        more=raw.get("more", ""), nested=bool(raw.get("nested")),
        enable_if=(enable_if,) if isinstance(enable_if, str) else tuple(enable_if),
        show_if=raw.get("showIf"), keywords=tuple(raw.get("keywords", ())),
        actions=tuple((a["id"], a["label"]) for a in raw.get("actions", ())), spec=raw)


def parse(doc: dict, platform: str = PLATFORM) -> tuple[Page, ...]:
    """``doc``'s pages as ``platform`` draws them: its own title, and only its rows."""
    return tuple(
        Page(id=p["id"], title=p.get(f"title{platform.capitalize()}") or p["title"],
             glyph=p[f"{platform}Glyph"], blurb=p["blurb"],
             blocks=tuple(Block(b.get("title", ""), b.get("footer", ""), tuple(
                 _row(r) for r in b["rows"] if platform in r.get("platforms", (platform,))))
                 for b in p["blocks"]))
        for p in doc["pages"])


@lru_cache(maxsize=1)
def pages() -> tuple[Page, ...]:
    return parse(core.settings())


def search(within: tuple[Page, ...], query: str) -> list[tuple[Page, list[Row]]]:
    """The pages with a row whose title, help, long text or keywords hold ``query``, or
    whose own title does, each with those rows. Case-insensitive."""
    q = query.strip().casefold()
    if not q:
        return []
    found = []
    for page in within:
        rows = [r for r in page.rows()
                if any(q in t.casefold() for t in (r.title, r.help, r.more, *r.keywords))]
        if rows or q in page.title.casefold():
            found.append((page, rows))
    return found


def _whole(n: float) -> str:
    return str(int(n)) if float(n).is_integer() else f"{n:.1f}"


#: The named slider formats; any other is a template holding ``{n}``.
FORMATS = ("percentFree", "gib", "usd", "minutes", "hours")


def slider_text(row: Row, n: float) -> str:
    """A slider's value as its ``format`` reads it. At the low end a one-word
    ``minLabel`` ("off", "never") stands for the number."""
    low_label = row.spec.get("minLabel", "")
    if n == row.spec["range"][0] and low_label.isalpha():
        return low_label
    fmt = row.spec.get("format", "{n}")
    if fmt == "percentFree":
        return f"{_whole(n)}% free"
    if fmt == "gib":
        return f"{_whole(n)} GB"
    if fmt == "usd":
        return f"${_whole(n)}"
    if fmt == "minutes":
        hours, minutes = divmod(int(n), 60)
        return " ".join(([f"{hours} h"] if hours else []) + ([f"{minutes} min"] if minutes else []))
    if fmt == "hours":
        return f"{int(n) // 24} d" if n >= 48 and int(n) % 24 == 0 else f"{_whole(n)} h"
    return fmt.replace("{n}", _whole(n))


def number_text(row: Row, n: int) -> str:
    return f"{n:,} {row.spec.get('unit', '')}".strip()


TOKEN = re.compile(r"\{(\w+)\}")


def tokens(text: str) -> set[str]:
    return set(TOKEN.findall(text))


def fill(text: str, values: dict[str, str]) -> str:
    """``text`` with each ``{token}`` replaced by its value."""
    return TOKEN.sub(lambda m: values.get(m[1], m[0]), text)