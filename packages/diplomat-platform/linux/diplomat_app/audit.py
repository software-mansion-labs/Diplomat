"""Full-E2E-test config + prompt builder.

The prompt text (scope + action blocks) comes from the shared ``assets/audit.json``,
plus ``gitlab.json`` for a GitLab repo; the *assembly* order/conditions live in Swift
(DiplomatCore/Audit.swift) and are reached by shelling out to the ``diplomat-core``
CLI. The terminal spawner is shared with :mod:`review` (``review.spawn`` /
``review.resolved``).

Unlike the other three wizards there is no scope axis at all: the audit always
targets the whole repository. Two independent toggles gate the optional scope:

* ``fix_issues`` — also reproduce + fix the repo's OPEN BUG issues (never feature
  requests), in addition to auditing the existing code.
* ``open_prs`` — open a focused PR for every confirmed finding / fix. When off the
  run is a read-only audit that only reports its confirmed findings.
"""

from __future__ import annotations

from dataclasses import dataclass

from diplomat_runtime.configbase import RepoConfig, listed_payload
from diplomat_runtime.prref import LocalRepo


@dataclass
class AuditConfig(RepoConfig):
    fix_issues: bool = False
    open_prs: bool = False
    # The repo root a bare number targets; None = the configured repo.
    home: LocalRepo | None = None

    # target_repo is inherited from RepoConfig (shared with Conflict/Review configs).

    @property
    def is_valid(self) -> bool:
        """A whole-repo audit needs no user input, so it is always spawnable."""
        return True

    def prompt_payload(self) -> dict:
        return {
            "kind": "audit",
            "fixIssues": self.fix_issues,
            "openPRs": self.open_prs,
            **listed_payload((), self.home),
        }

    def build_prompt(self) -> str:
        # Single-sourced in Swift (DiplomatCore) via the diplomat-core CLI.
        from diplomat_runtime import promptcore

        return promptcore.build_prompt(self.prompt_payload())
