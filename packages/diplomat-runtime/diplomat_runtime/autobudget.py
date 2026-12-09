"""Can this machine afford to start another automatic task right now?

The pure arithmetic is :func:`autofix.budget_decide` and the pieces it is fed;
this is the assembly — the telemetry ledger folded and priced, the live probe, and
the operator's knobs - for the applet's dispatch gate (``Store.dispatch_agent``).

**Which currency.** What an agent spends depends on what runs it, so the runner
picks the ceilings and the unit both sides of the comparison are in
(:func:`decide`): Claude Code, and so a Pipeline rating, draws on the Anthropic 7-day
rate-limit window, published only as a percentage; every other runner is billed in money by whichever
provider it is logged into. Neither reading substitutes for the other — a Hermes
task held against a Claude window is gated on a limit it never touches, and a
machine not logged into Claude Code at all would have no gate whatsoever.

Stdlib-only: the ledger is JSON, the probes are ``urllib``, and the knobs are the
shared config file.
"""

from __future__ import annotations

import time
from collections.abc import Iterable
from dataclasses import dataclass, replace

from . import autofix, claudeaccounts

#: How long one answer is reused. The probe behind it is already cached for ~a
#: minute (:data:`quota._TTL_SECS`, :data:`spend._TTL_SECS`), but the ledger fold and
#: the summarize pass are not, and a poll that finds eight units of owed work asks
#: this eight times in a row about a machine whose spend cannot have moved meanwhile.
_TTL_SECS = 20.0


@dataclass(frozen=True)
class Pick:
    """Which Claude Code account the next task runs on, and the gate's verdict.

    One answer for both, so the account the gate priced is the one the spawn uses."""

    #: Of the accounts signed in (every one, when none is), those set up (all of them,
    #: when none is): with the gate on, the first in strategy order that can afford a
    #: task; otherwise, or when none can, the first that is not empty; else the first.
    account: claudeaccounts.Account
    #: The first affordable account's verdict; when every one refuses, the refusal of
    #: the one with the most left.
    budget: autofix.Budget


#: (expiry, answer) of the money verdict - see :func:`decide`. The Claude Code
#: window's is :data:`_picks`'.
_cache: dict[bool, tuple[float, autofix.Budget]] = {}
#: (expiry, answer) per state of the gate switch and of the account list and strategy,
#: all of which move the account - see :func:`pick`.
_picks: dict[tuple, tuple[float, Pick]] = {}
#: What the last pick that probed priced a task at, for one that may not fold the ledger.
_week_cost: float | None = None


def _reset_cache() -> None:
    """Test hook: forget the cached answers."""
    global _week_cost

    _cache.clear()
    _picks.clear()
    _week_cost = None


def enabled() -> bool:
    """Whether the gate is switched on at all (Settings → PR AUTO-FIX)."""
    from . import appconfig

    return appconfig.auto_budget_gate()


def in_claude(job: autofix.AgentJob) -> bool:
    """Whether ``job`` is priced in the Claude Code window: a Pipeline rating always is."""
    from . import runner

    return job.kind == autofix.QUEUE_RATE_ACTION or runner.selected() == runner.CLAUDE


def decide(now: float | None = None, claude: bool | None = None) -> autofix.Budget:
    """The budget verdict for one more automatic task, from live evidence, in the
    Claude Code window when ``claude`` (a Pipeline rating's, whatever the runner;
    :func:`pick`'s account's) and by default in the selected runner's currency.

    Never raises. A probe that cannot answer, a ledger that will not parse and an
    unreadable config all degrade to the same place: no measurement, and
    :func:`autofix.budget_decide`'s fail-open.
    """
    from . import runner

    now = time.time() if now is None else now
    if claude is None:
        claude = runner.selected() == runner.CLAUDE
    if claude:
        return pick(now).budget
    cached = _cache.get(claude)
    if cached is not None and now < cached[0]:
        return cached[1]
    budget = _decide_money()
    _cache[claude] = (now + _TTL_SECS, budget)
    return budget


def pick(now: float | None = None, *, probe: bool = True) -> Pick:
    """The account the next Claude Code task runs on and the gate's verdict for it
    (:class:`Pick`), published for the core's own ``claude -p`` calls. Never raises.

    ``probe=False`` asks no network and folds no ledger: it takes the last pick, else
    one made from the readings the probe already holds (none read as unread) and the
    last price a probing pick put on a task, and leaves no pick behind for the gate,
    which probes."""
    now = time.time() if now is None else now
    gate = enabled()
    listed = claudeaccounts.configured()
    key = (gate, tuple(a.id for a in listed), claudeaccounts.strategy())
    cached = _picks.get(key)
    if cached is not None and now < cached[0]:
        return cached[1]
    chosen = _pick(gate, probe)
    if listed:
        claudeaccounts.publish(chosen.account)
    if probe:
        _picks[key] = (now + _TTL_SECS, chosen)
    return chosen


def account() -> claudeaccounts.Account:
    """The account a spawn runs on: :func:`pick`'s, where there is a choice to make.
    Probes nothing, as a spawn can be on the UI thread; the gate's pick is the one
    to hand where the gate decided it."""
    listed = claudeaccounts.configured()
    if len(listed) > 1:
        return pick(probe=False).account
    return (listed or claudeaccounts.all_accounts())[0]


def tokens_left(runners: Iterable[str] = (),
                accounts: Iterable[str | None] = ()) -> bool | None:
    """Do the accounts this machine's in-flight agents draw on still have room to
    spend, or ``None`` when no ceiling on any of them could be read?

    A cruder question than :func:`decide`, and deliberately not a call into it. That
    one asks whether one MORE task fits, and it fails OPEN — no measurement means
    affordable, because holding all automatic work back on a probe that went quiet is
    worse than starting one task too many. Its caller here wants the opposite
    degradation: this is the precondition on :data:`agentstate.RUN_DEADLINE`, which
    RETIRES runs, so a reading nobody could take must answer "I don't know" and not
    "plenty".

    ``runners`` is which agent CLI each run this reading is about was STARTED under
    (:func:`agentregistry.run_runner`), not the one the next spawn would use. The
    difference is the whole reason it is a parameter. An operator whose Anthropic
    window runs dry watches their agents park, and switching runner is exactly what a
    person does next — at which point the selected runner's funded balance reads
    "plenty" and arms the deadline against the very runs the exhausted window parked.
    Empty falls back to the selection, for a caller with no book to hand over and for a
    machine with nothing in flight; so does a run whose own record is missing, which is
    where the answer came from before there was one.

    ``accounts`` is the Claude Code account each such run was spawned on
    (:func:`agentregistry.claude_accounts_of`), ``None`` for one with no record and
    empty for none in flight: both read as the first account, the one every run used
    before there was a choice.

    Which ceilings there are is the currency split :func:`decide` makes — the Anthropic
    window for Claude Code, money for everything else — so two runs under different
    money runners ask about one balance, the one this machine is configured to spend.
    A ceiling this account does not have (an uncapped OpenRouter key) or that would not
    read is skipped rather than guessed; every one that did read has to be above zero,
    because whichever runs out first is the one that parks the agents.

    Never raises: every caller is a probe layer whose whole contract is that a failure
    to look is reported rather than thrown.
    """
    from . import quota, runner, spend

    readings: list[float | None] = []
    try:
        chosen = runner.selected()
        asked = {r or chosen for r in runners} or {chosen}
        if runner.CLAUDE in asked:
            known = claudeaccounts.all_accounts()
            by_id = {a.id: a for a in known}
            for wanted in {known[0].id if a is None else a for a in accounts} or {known[0].id}:
                # A run on an account since taken off the list still spends it.
                account = (by_id.get(wanted)
                           or claudeaccounts.parse([{"dir": wanted or "~/.claude"}])[0])
                got = quota.reading(account)
                readings.append(got.week_left if got is not None else None)
        if asked - {runner.CLAUDE}:
            balance = spend.balance()
            readings.extend((balance.key_left, balance.credit_left))
    except Exception:  # noqa: BLE001 — a probe failure is an unknown, never a raise
        return None
    known = [r for r in readings if r is not None]
    if not known:
        return None
    return all(r > 0 for r in known)


def _summary(usd_runner: str = ""):
    """The ledger, summarized the way the Telemetry screen summarizes it, with its
    money priced from ``usd_runner``'s bills alone.

    The screen's DEFAULT lookback, not its longest and not whatever range the
    operator last flipped it to: the gate is a background decision in another
    process, and the one thing that makes it auditable is that "Limit per task" as
    the screen opens is the figure it was priced from.
    ``steps``/``bin_count``/``bucket_hours`` are floors — the series, the histogram
    and the finished-work buckets are the screen's, and only the weekly
    distribution's moments are read here.
    """
    from . import telemetry

    model = telemetry.model()
    days = float(model["defaultRangeDays"])
    return telemetry.summarize(
        telemetry.load(), now=time.time(), days=days,
        steps=2, bin_count=1, z=float(model["confidence"]["z"]),
        bucket_hours=24 * days, usd_runner=usd_runner,
    ), int(model["minSample"])


def _pick(gate: bool, probe: bool = True) -> Pick:
    """The verdict for a machine spending the Anthropic 7-day rate-limit window, one
    per account, and the account the next task goes to.

    Priced the same way the Telemetry screen prices it: the ledger's
    finished-and-locally-run tasks, each as a share of the window, give a mean and a
    spread, and the upper prediction bound on those is what one more task is required
    to fit inside, on whichever account it runs.

    What is LEFT comes from the probe rather than from the ledger's last sample:
    samples are written every 15 minutes, and a gate reading one of those would let
    a quarter-hour of spending — several agents' worth — go unnoticed.
    """
    from . import appconfig, core, quota

    global _week_cost
    listed = claudeaccounts.configured()
    accounts = listed or claudeaccounts.all_accounts()
    try:
        readings = quota.readings(probe=probe)
    except Exception:  # noqa: BLE001 — a probe failure must never take a dispatch down
        readings = {}
    ordered = claudeaccounts.order(accounts, readings, claudeaccounts.strategy())
    if len(ordered) > 1:
        ordered = [a for a in ordered if quota.signed_in(a)] or ordered
        ordered = [a for a in ordered if claudeaccounts.is_set_up(a)] or ordered

    week_cost = _week_cost
    if probe:
        week_cost = None
        try:
            summary, min_sample = _summary()
            week_cost = _cost(
                summary, z=autofix.budget_z(appconfig.auto_budget_confidence()),
                min_sample=min_sample)
        except (core.CoreError, OSError, KeyError, IndexError, TypeError, ValueError):
            pass  # no price for a task — the floor answers instead
        _week_cost = week_cost

    floor = appconfig.auto_budget_floor_pct()
    verdicts: list[autofix.Budget] = []
    for account in ordered:
        got = readings.get(account.id)
        verdict = autofix.budget_decide(
            [(autofix.WINDOW_WEEK, None if got is None else 100.0 * got.week_left,
              week_cost)],
            floor=floor, unit=autofix.UNIT_PCT)
        if len(listed) > 1 and verdict.window:
            verdict = replace(verdict, account=account.name)
        verdicts.append(verdict)
    affordable = next((i for i, v in enumerate(verdicts) if v.affordable), None)
    budget = (verdicts[affordable] if affordable is not None
              else max(verdicts, key=lambda v: v.left))
    if gate and affordable is not None:
        account = ordered[affordable]
    else:
        account = next((a for a in ordered
                        if a.id not in readings or readings[a.id].week_left > 0), ordered[0])
    return Pick(account=account, budget=budget)


def _decide_money() -> autofix.Budget:
    """The verdict for a machine whose agents are billed in money.

    The same statistic in the other currency: the ledger's finished tasks, each at
    what the provider charged for it, set the bound for one more, and what is left is
    what the account has on each of its two ceilings (:mod:`spend`). Both are dollars
    already, so unlike the window above neither needs converting into the other's
    terms — and the same task cost gates both, since a dollar spent is a dollar off
    each of them.

    The key's own cap is listed first, so it is the one named when both bind
    equally: it is the ceiling that refills on its own, and naming it tells the
    operator to wait rather than to go and top the account up.

    **A ledger with no task billed under the selected runner decides nothing.** The
    reserve exists to hold work back while a machine that spends money has not yet
    been measured, and applying it to a machine that spends none — a runner pointed
    at a local model, or one Diplomat cannot price — would hold that machine's work
    against an account it never draws on, purely because a key for that account is
    on disk, or because another runner was billed here before. So the standing
    reserve engages only once this runner has actually been charged here; before
    that this is the same fail-open a silent probe gets, and the task cap is still in
    front of it.
    """
    from . import appconfig, core, runner, spend

    cost = None
    try:
        summary, min_sample = _summary(runner.selected())
        d = summary.per_task_usd
        if d.count == 0:
            return autofix.Budget(affordable=True, unit=autofix.UNIT_USD)
        cost = autofix.task_cost_bound(
            d.mean, d.sd, d.count,
            z=autofix.budget_z(appconfig.auto_budget_confidence()),
            min_sample=min_sample)
    except (core.CoreError, OSError, KeyError, IndexError, TypeError, ValueError):
        # A ledger that will not parse cannot show the evidence the reserve needs
        # either, so it lands where an unbilled machine does rather than on a floor
        # it was never shown to owe.
        return autofix.Budget(affordable=True, unit=autofix.UNIT_USD)

    try:
        balance = spend.balance()
    except Exception:  # noqa: BLE001 — a probe failure must never take a dispatch down
        balance = spend.Balance()

    return autofix.budget_decide(
        [(autofix.WINDOW_KEY, balance.key_left, cost),
         (autofix.WINDOW_CREDITS, balance.credit_left, cost)],
        floor=appconfig.auto_budget_reserve_usd(), unit=autofix.UNIT_USD)


def _cost(summary, *, z: float, min_sample: int) -> float | None:
    """The prediction bound for one more task, as a percentage of the 7-day window,
    from the distribution the Telemetry screen draws, or None where the ledger
    cannot price it."""
    week = summary.per_task_week
    return autofix.task_cost_bound(week.mean, week.sd, week.count, z=z,
                                   min_sample=min_sample)


#: What each ceiling is called in the one line the feed prints about it.
_CEILINGS = {
    autofix.WINDOW_WEEK: "7-day rate limit",
    autofix.WINDOW_KEY: "OpenRouter key limit",
    autofix.WINDOW_CREDITS: "OpenRouter credit balance",
}


def shortfall(budget: autofix.Budget) -> str:
    """Why a refusal refused, for the activity feed: which ceiling is short, by how
    much, and whether the figure it was held to was measured or is the standing
    floor.

    A clause rather than a sentence: the caller names what is being deferred."""
    from . import telemetry

    ceiling = _CEILINGS.get(budget.window, "limit")
    fmt = telemetry.money if budget.unit == autofix.UNIT_USD else telemetry.percent
    left, needed = fmt(budget.left), fmt(budget.needed)
    on = f" on {budget.account}" if budget.account else ""
    if budget.measured:
        return (f"{left} of the {ceiling} left{on}, under the {needed} a task "
                f"must fit inside")
    return (f"{left} of the {ceiling} left{on}, under the {needed} kept "
            f"in hand until the ledger can price a task")
