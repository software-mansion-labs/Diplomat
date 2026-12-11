"""A render's fixture scratch directories go when its process does (#368)."""

from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path

import pytest

from diplomat_runtime import comms

pytest.importorskip("PySide6")

_LINUX_DIR = Path(__file__).resolve().parents[1]


@pytest.mark.skipif(not os.environ.get("DIPLOMAT_CORE_BIN"), reason="DIPLOMAT_CORE_BIN not set")
@pytest.mark.parametrize("mode", ["panel", "telemetry", "comms", "pipeline"])
def test_a_render_leaves_no_scratch_in_the_temp_dir(tmp_path, mode):
    home, tmp = tmp_path / "home", tmp_path / "tmp"
    home.mkdir()
    tmp.mkdir()
    out = tmp_path / f"{mode}.png"
    env = {k: v for k, v in os.environ.items()
           if k not in (comms.TOKEN_ENV, "DIPLOMAT_COMMS_DIR", "DIPLOMAT_CONFIG")}
    env.update(HOME=str(home), XDG_CONFIG_HOME=str(home / ".config"), TMPDIR=str(tmp),
               QT_QPA_PLATFORM="offscreen", DIPLOMAT_SELF_REPO="/nonexistent",
               DIPLOMAT_RENDER=mode, DIPLOMAT_RENDER_OUT=str(out),
               PYTHONPATH=os.pathsep.join([str(_LINUX_DIR),
                                           str(_LINUX_DIR.parents[1] / "diplomat-runtime")]))
    done = subprocess.run([sys.executable, "-m", "diplomat_app"], cwd=str(_LINUX_DIR),
                          env=env, capture_output=True, text=True, timeout=180)
    assert done.returncode == 0, done.stderr
    assert out.stat().st_size > 10_000
    assert sorted(n for n in os.listdir(tmp) if n.startswith("diplomat-render-")) == []
