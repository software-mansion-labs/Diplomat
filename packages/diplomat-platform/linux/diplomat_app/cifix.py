"""Fix-CI config + prompt builder: the PR auto-fix monitor's job for one of my PRs whose
CI fails checks its base branch does not.

The prompt text comes from the shared ``assets/ci.json``; the *assembly* lives in Swift
(DiplomatCore/CIFix.swift) and is reached by shelling out to the ``diplomat-core`` CLI.
"""

from __future__ import annotations

from dataclasses import dataclass

from diplomat_runtime import promptcore
from diplomat_runtime.configbase import listed_payload
from diplomat_runtime.prref import LocalRepo


@dataclass(frozen=True)
class CIFixConfig:
    """Twin of ``CIFixConfig``."""

    specific_pr: str
    # The failing checks' keys (:class:`autofix.CICheck`) the monitor read.
    checks: tuple[str, ...] = ()
    # The repo the PR is in; None = the configured repo.
    home: LocalRepo | None = None

    def prompt_payload(self) -> dict:
        """The inputs the prompt is assembled from, as ``diplomat-core`` reads them."""
        return {
            "kind": "ci",
            "specificPR": self.specific_pr,
            "checks": list(self.checks),
            **listed_payload((), self.home),
        }

    def build_prompt(self) -> str:
        return promptcore.build_prompt(self.prompt_payload())
