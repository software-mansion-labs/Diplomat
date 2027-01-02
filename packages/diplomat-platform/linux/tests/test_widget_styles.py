"""`widgets.muted` - the one definition of the panel's secondary-text style.

Labels across the panel and the wizards take their stylesheet from this builder.
Neither property is visible in a snapshot on macOS (Qt resolves the generic `monospace`
family to the default face there), so they are pinned here instead. So is what the
offscreen platform's light palette hides: that text reads on a desktop's own theme.
"""

from __future__ import annotations

import pytest

from PySide6.QtGui import QColor, QPalette
from PySide6.QtWidgets import QApplication, QLabel

from diplomat_app.widgets import DIM, RunningTaskRow, _elided_label, card_host, muted


def _declarations(css: str) -> dict[str, str]:
    """Parse a stylesheet fragment into {property: value}, rejecting duplicates."""
    out: dict[str, str] = {}
    for chunk in css.split(";"):
        if not chunk.strip():
            continue
        prop, _, value = chunk.partition(":")
        prop = prop.strip()
        assert prop not in out, f"duplicate declaration for {prop!r} in {css!r}"
        out[prop] = value.strip()
    return out


def test_the_default_is_ten_pixel_dimmed_text():
    assert _declarations(muted()) == {"color": DIM, "font-size": "10px"}


@pytest.mark.parametrize("size", [8, 9, 10, 11])
def test_the_size_is_honoured(size):
    assert _declarations(muted(size))["font-size"] == f"{size}px"


def test_mono_selects_the_monospace_family():
    """Used for anything column-aligned (counts, timings). Without it the
    columns wobble on Linux, where the generic family does resolve to a real face."""
    assert _declarations(muted(9, mono=True)) == {
        "color": DIM, "font-family": "monospace", "font-size": "9px"}


def test_bold_thickens_without_changing_the_dimming():
    assert _declarations(muted(9, bold=True)) == {
        "color": DIM, "font-weight": "700", "font-size": "9px"}


def test_the_plain_style_carries_neither_flag():
    """A flag that leaked into the default would thicken or re-face every caption."""
    plain = _declarations(muted())
    assert "font-family" not in plain
    assert "font-weight" not in plain


@pytest.mark.parametrize("css", [muted(), muted(11), muted(9, mono=True),
                                 muted(9, bold=True)])
def test_the_result_is_terminated_so_callers_can_append(css):
    """The panel's telemetry empty-state, the audit wizard's blurb and the letter-spaced
    section titles each append their own declarations to this string. A missing final
    `;` would silently merge into the appended property and drop both."""
    assert css.endswith(";")
    appended = _declarations(css + " padding: 24px 8px;")
    assert appended["padding"] == "24px 8px"
    assert appended["color"] == DIM


#: What Qt's gtk3 platform theme hands the app under Adwaita, dark and light.
THEMES = {
    "dark": {"Window": "#323232", "WindowText": "#ffffff", "Text": "#ffffff",
             "PlaceholderText": "#9b9b9b", "Mid": "#383838", "Dark": "#2c2c2c"},
    "light": {"Window": "#f6f5f4", "WindowText": "#2e3436", "Text": "#2e3436",
              "PlaceholderText": "#80807e", "Mid": "#c0bfbd", "Dark": "#9a9996"},
}


@pytest.fixture(params=THEMES)
def themed(request):
    app = QApplication.instance() or QApplication([])
    before, palette = app.palette(), QPalette()
    for role, color in THEMES[request.param].items():
        palette.setColor(getattr(QPalette.ColorRole, role), QColor(color))
    app.setPalette(palette)
    yield QColor(THEMES[request.param]["Window"])
    app.setPalette(before)


def _contrast(a: QColor, b: QColor) -> float:
    """The WCAG contrast ratio, 1 (the same) to 21 (black on white)."""
    def luminance(c: QColor) -> float:
        parts = [v / 12.92 if v <= 0.03928 else ((v + 0.055) / 1.055) ** 2.4
                 for v in (c.redF(), c.greenF(), c.blueF())]
        return 0.2126 * parts[0] + 0.7152 * parts[1] + 0.0722 * parts[2]
    hi, lo = sorted((luminance(a), luminance(b)), reverse=True)
    return (hi + 0.05) / (lo + 0.05)


def _pen(label: QLabel) -> QColor:
    label.ensurePolished()
    return label.palette().color(QPalette.ColorRole.WindowText)


def test_secondary_text_reads_on_the_desktops_theme(themed):
    caption = QLabel("caption")
    caption.setStyleSheet(muted())
    assert _contrast(_pen(caption), themed) > 3
    assert _contrast(_elided_label("subtitle")._color, themed) > 3


def test_a_task_rows_label_is_the_themes_text_colour(themed):
    row = RunningTaskRow(label="Review", detail="running", glyph="x", hex_color="#0A84FF",
                         tracked=True)
    label = next(w for w in row.findChildren(QLabel) if getattr(w, "_full", "") == "Review")
    assert _contrast(label._color, themed) > 7


def test_a_cards_fill_is_painted_once_not_again_behind_its_labels(themed):
    host, col = card_host(fill="rgba(255,0,0,0.5)", padding=10)
    label = QLabel("")
    label.setFixedSize(40, 40)
    col.addWidget(label)
    host.resize(host.sizeHint())
    image = host.grab().toImage()
    ratio = image.devicePixelRatio()
    assert image.pixelColor(int(30 * ratio), int(30 * ratio)) == image.pixelColor(
        int(5 * ratio), int(30 * ratio))
