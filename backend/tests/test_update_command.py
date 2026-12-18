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
