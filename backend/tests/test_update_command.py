import sys
from types import SimpleNamespace

import pytest

import horus_cli.cli as cli


def _ok(*args, **kwargs):
    return SimpleNamespace(returncode=0, stderr="")


def _record(calls):
    def _run(cmd, **kw):
        calls.append(cmd)
        return SimpleNamespace(returncode=0, stderr="")
    return _run


def _force_editable_inner(monkeypatch, tmp_path):
    """Corre el cuerpo real de update(): sin detach de Windows y como editable."""
    monkeypatch.setenv("HORUS_UPDATE_INNER", "1")
    monkeypatch.setattr(cli, "_editable_project_root", lambda: tmp_path)


def test_update_pulls_and_reinstalls(monkeypatch, capsys, tmp_path):
    _force_editable_inner(monkeypatch, tmp_path)
    calls = []
    monkeypatch.setattr(cli.subprocess, "run", _record(calls))
    monkeypatch.setattr(cli, "version", lambda: None)

    cli.update()

    assert calls[0] == ["git", "pull", "--ff-only"]
    pip_call = calls[1]
    assert pip_call[0] == sys.executable
    assert "-m" in pip_call and "install" in pip_call and "-e" in pip_call
    out = capsys.readouterr().out
    assert "Update complete" in out


def test_update_continues_when_git_pull_fails(monkeypatch, capsys, tmp_path):
    _force_editable_inner(monkeypatch, tmp_path)
    calls = []

    def _pull_fails(cmd, **kw):
        calls.append(cmd)
        if cmd == ["git", "pull", "--ff-only"]:
            return SimpleNamespace(returncode=1, stderr="diverged")
        return SimpleNamespace(returncode=0, stderr="")

    monkeypatch.setattr(cli.subprocess, "run", _pull_fails)
    monkeypatch.setattr(cli, "version", lambda: None)

    cli.update()

    assert len(calls) == 2, "pip reinstall must still run after a failed pull"
    out = capsys.readouterr().out
    assert "Update complete" in out


def test_update_fails_hard_when_reinstall_fails(monkeypatch, tmp_path):
    _force_editable_inner(monkeypatch, tmp_path)
    calls = []

    def _install_fails(cmd, **kw):
        calls.append(cmd)
        if "install" in cmd:
            return SimpleNamespace(returncode=1, stderr="boom")
        return SimpleNamespace(returncode=0, stderr="")

    monkeypatch.setattr(cli.subprocess, "run", _install_fails)

    with pytest.raises(SystemExit):
        cli.update()


def test_update_packaged_reinstalls_from_github_without_pull(monkeypatch, capsys):
    """Sin clon editable: pip reinstala desde GitHub @master, sin git pull."""
    monkeypatch.setenv("HORUS_UPDATE_INNER", "1")
    monkeypatch.setattr(cli, "_editable_project_root", lambda: None)
    calls = []
    monkeypatch.setattr(cli.subprocess, "run", _record(calls))
    monkeypatch.setattr(cli, "version", lambda: None)

    cli.update()

    assert len(calls) == 1
    pip_call = calls[0]
    assert "install" in pip_call
    assert "--force-reinstall" in pip_call
    assert any("git+https://github.com/x-aolivares/horus-devtool.git@master" in part for part in pip_call)
    assert not any(cmd[:2] == ["git", "pull"] for cmd in calls)
    assert "Update complete" in capsys.readouterr().out


def test_update_windows_exe_auto_backgrounds(monkeypatch, tmp_path, capsys):
    """En Windows, ejecutado como .exe, se auto-delega a background (libera lock)."""
    monkeypatch.delenv("HORUS_UPDATE_INNER", raising=False)
    monkeypatch.setattr(sys, "platform", "win32")
    monkeypatch.setattr(sys, "argv", ["C:/Users/a/.odin/tools/python/Scripts/horus.exe", "update"])
    monkeypatch.setattr(cli.Path, "home", staticmethod(lambda: tmp_path))

    popen_calls = []

    class FakePopen:
        def __init__(self, cmd, **kw):
            popen_calls.append((cmd, kw))

    monkeypatch.setattr(cli.subprocess, "Popen", FakePopen)
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: (_ for _ in ()).throw(AssertionError("no debe correr pip en foreground")))
    monkeypatch.setattr(
        "horus_library.adapters.processes.detached_popen_kwargs",
        lambda: {"creationflags": 0},
    )

    cli.update()

    assert len(popen_calls) == 1
    cmd, kw = popen_calls[0]
    assert cmd[:3] == [sys.executable, "-m", "horus_cli.cli"]
    assert "update" in cmd
    assert kw["env"]["HORUS_UPDATE_INNER"] == "1"
    out = capsys.readouterr().out
    assert "segundo plano" in out.lower()
    assert "horus.exe" in out.lower()


def test_update_windows_msys_shim_auto_backgrounds(monkeypatch, tmp_path, capsys):
    """En Windows/MSYS2 el shim puede llamarse 'horus' (sin .exe): también debe delegar."""
    monkeypatch.delenv("HORUS_UPDATE_INNER", raising=False)
    monkeypatch.setattr(sys, "platform", "win32")
    monkeypatch.setattr(sys, "argv", ["/c/Users/a/.odin/tools/python/Scripts/horus", "update"])
    monkeypatch.setattr(cli.Path, "home", staticmethod(lambda: tmp_path))

    popen_calls = []

    class FakePopen:
        def __init__(self, cmd, **kw):
            popen_calls.append((cmd, kw))

    monkeypatch.setattr(cli.subprocess, "Popen", FakePopen)
    monkeypatch.setattr(cli.subprocess, "run", lambda *a, **k: (_ for _ in ()).throw(AssertionError("no debe correr pip en foreground")))
    monkeypatch.setattr(
        "horus_library.adapters.processes.detached_popen_kwargs",
        lambda: {"creationflags": 0},
    )

    cli.update()

    assert len(popen_calls) == 1
    assert popen_calls[0][1]["env"]["HORUS_UPDATE_INNER"] == "1"
