"""The Settings screen: drawn from settings.json, bound to the Store by settingsbind.

A switch that stops writing through is loud - the knob springs back. A *number* that
stops writing through is silent: the slider sits where you dragged it, the setting keeps
its old value, and the only symptom is behaviour you can't explain. So each control's
two directions are pinned here - the store's value reaching the control, and the
control's reaching the store - along with the registry that ties the two together.
"""

from __future__ import annotations

import pytest

from diplomat_app.settingsview import SettingsView
from diplomat_app.store import Store

pytest.importorskip("PySide6")


@pytest.fixture
def app():
    from PySide6.QtWidgets import QApplication

    return QApplication.instance() or QApplication([])


@pytest.fixture
def make_view(app, monkeypatch):
    # Opening the real screen otherwise shells the allocator installer and starts
    # an update check; neither belongs in a test about one slider.
    monkeypatch.setattr(Store, "refresh_allocator_install_async", lambda self: None)
    monkeypatch.setattr(Store, "refresh_update_status_async", lambda self: None)
    built: list[SettingsView] = []

    def build(**settings) -> SettingsView:
        store = Store()
        store.auto_task_limit = 3
        for key, value in settings.items():
            setattr(store, key, value)
        view = SettingsView(store)
        built.append(view)
        return view

    yield build
    for view in built:
        view.deleteLater()


@pytest.fixture
def view(make_view):
    return make_view()


def _pipeline_view(make_view, monkeypatch, **settings):
    synced: list[bool] = []
    monkeypatch.setattr(Store, "run_pipeline_sync_async",
                        lambda self: synced.append(self.pipeline_enabled))
    monkeypatch.setattr(Store, "run_autofix_poll_async", lambda self: None)
    return make_view(**settings), synced
