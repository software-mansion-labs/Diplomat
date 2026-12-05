"""``SlackAPI.curl``'s doc says what needs ``curl`` installed, so it must match who calls it."""

from __future__ import annotations

from pathlib import Path

from test_core_adoption import _NONCODE

PACKAGES = Path(__file__).resolve().parents[3]
CORE = PACKAGES / "diplomat-core" / "Sources" / "DiplomatCore"


def test_the_curl_transports_doc_names_linear_on_every_platform():
    sources = [*CORE.glob("*.swift"),
               *(PACKAGES / "diplomat-platform" / "macos" / "Sources").rglob("*.swift")]
    callers = sorted(p.name for p in sources
                     if "SlackAPI.curl" in _NONCODE.sub(" ", p.read_text(encoding="utf-8")))
    # Linear's login (core and macOS app) and the sync's Linear reads; Comms goes through `live`.
    assert callers == ["LinearLogin.swift", "PipelineMonitor.swift", "PipelineTick.swift"]

    text = (CORE / "SlackAPI.swift").read_text(encoding="utf-8")
    lines = text[:text.index("    public static func curl(")].splitlines()
    doc: list[str] = []
    while lines[-1].lstrip().startswith("///"):
        doc.insert(0, lines.pop().lstrip()[3:].strip())
    assert " ".join(doc).split(". ")[0] == (
        "Through `curl`, which Linear needs on every platform and Comms (via `live`) only off Darwin")
