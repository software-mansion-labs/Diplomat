"""The cadence overrides ``DiplomatApp`` hands its QTimers, as int32 milliseconds."""

from __future__ import annotations

import pytest

from diplomat_app import app

#: (cadence, its override, default, floor)
CADENCES = [
    (app.auto_refresh_secs, "DIPLOMAT_REFRESH_SECS", 300.0, 5.0),
    (app.autofix_poll_secs, "DIPLOMAT_AUTOFIX_SECS", 180.0, 30.0),
    (app.telemetry_poll_secs, "DIPLOMAT_TELEMETRY_SECS", 8.0, 2.0),
    (app.apiwatch_poll_secs, "DIPLOMAT_APIWATCH_SECS", 20.0, 5.0),
]


@pytest.mark.parametrize("cadence, env, default, floor", CADENCES)
@pytest.mark.parametrize("raw", ["86400.5", "2147483.648", "1e9"])
def test_an_override_past_a_day_is_held_to_one(monkeypatch, cadence, env, default, floor, raw):
    monkeypatch.setenv(env, raw)
    assert cadence() == 86400.0


@pytest.mark.parametrize("cadence, env, default, floor", CADENCES)
@pytest.mark.parametrize("raw", ["inf", "-inf", "nan", "", "soon"])
def test_an_override_that_is_no_finite_number_takes_the_default(
        monkeypatch, cadence, env, default, floor, raw):
    monkeypatch.setenv(env, raw)
    assert cadence() == default


@pytest.mark.parametrize("cadence, env, default, floor", CADENCES)
def test_an_override_in_range_is_taken_and_one_under_the_floor_floored(
        monkeypatch, cadence, env, default, floor):
    monkeypatch.setenv(env, "3600")
    assert cadence() == 3600.0
    monkeypatch.setenv(env, "0.5")
    assert cadence() == floor
