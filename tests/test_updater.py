"""
Pruebas unitarias exhaustivas para `host/core/updater.py`:
- Detección de `update_mode` (`git` / `archive` / `exe`) y comando seguro de reinicio (`-m host.main`).
- Comprobación con/sin actualización, fallback `git ls-remote` ante HTTP 403 rate limit y errores legibles.
- Bloqueo de árbol Git sucio (`UpdateDirtyTreeError`) sin sobrescritura destructiva ni fallback ZIP.
- Instalación de dependencias desde `requirements.txt` raíz usando lista de argumentos sin `shell=True`.
- Reemplazo atómico de `.exe` congelado con verificación obligatoria SHA-256.
"""

from __future__ import annotations

import hashlib
import io
import subprocess
import sys
import urllib.error
from pathlib import Path
from unittest.mock import patch

import pytest

from host.core.updater import (
    UpdateDirtyTreeError,
    UpdateNetworkError,
    UpdateRateLimitError,
    UpdateSecurityError,
    apply_frozen_exe_update,
    build_host_restart_command,
    check_for_host_update,
    detect_update_mode,
    perform_resilient_update,
    repair_and_update_git_repo,
)


def test_detect_update_mode_and_safe_restart_command(tmp_path: Path, monkeypatch):
    """Detecta correctamente git / archive / exe y construye comando de reinicio sin ModuleNotFoundError."""
    # 1. Sin .git -> archive
    monkeypatch.setattr(sys, "frozen", False, raising=False)
    assert detect_update_mode(tmp_path) == "archive"

    # 2. Con .git + git disponible -> git
    (tmp_path / ".git").mkdir()
    monkeypatch.setattr("host.core.updater._find_git_executable", lambda: "C:\\Program Files\\Git\\cmd\\git.exe")
    assert detect_update_mode(tmp_path) == "git"

    # Comando de reinicio en modo fuente usa `-m host.main`
    cmd_source = build_host_restart_command(tmp_path, argv=["gui", "--minimized"])
    assert cmd_source == [sys.executable, "-m", "host.main", "gui", "--minimized"]

    # 3. Modo frozen (.exe)
    monkeypatch.setattr(sys, "frozen", True, raising=False)
    assert detect_update_mode(tmp_path) == "exe"
    cmd_exe = build_host_restart_command(tmp_path, argv=["--minimized"])
    assert cmd_exe == [sys.executable, "--minimized"]


def test_check_for_host_update_available_uptodate_rate_limit_and_network(tmp_path: Path, monkeypatch):
    """Cubre actualización disponible, ya actualizado, rate limit HTTP 403 con fallback ls-remote y fallo de red."""
    monkeypatch.setattr(sys, "frozen", False, raising=False)
    (tmp_path / ".git").mkdir()
    monkeypatch.setattr("host.core.updater._find_git_executable", lambda: "git")
    monkeypatch.setattr("host.core.updater._get_local_git_commit", lambda _root: "1111111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")

    # 1. Actualización disponible
    def _fake_json_new(url: str, timeout_seconds: float = 10.0):
        if "/commits/" in url:
            return {"sha": "2222222bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", "commit": {"message": "feat: mejora updater"}}
        return {"tag_name": "v1.0.55", "body": "<b>Notas</b> seguras"}

    monkeypatch.setattr("host.core.updater._fetch_github_json", _fake_json_new)
    res_new = check_for_host_update(tmp_path, current_version="2.0.0")
    assert res_new["update_available"] is True
    assert res_new["update_mode"] == "git"
    assert res_new["current_version"] == "2.0.0 (1111111)"
    assert res_new["latest_version"] == "v1.0.55 (2222222)"
    assert "<b>" not in res_new["release_notes"]

    # 2. Ya actualizado (mismo SHA)
    def _fake_json_same(url: str, timeout_seconds: float = 10.0):
        if "/commits/" in url:
            return {"sha": "1111111aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "commit": {"message": "same"}}
        return {"tag_name": "v1.0.55", "body": ""}

    monkeypatch.setattr("host.core.updater._fetch_github_json", _fake_json_same)
    res_same = check_for_host_update(tmp_path, current_version="2.0.0")
    assert res_same["update_available"] is False
    assert res_same["update_mode"] == "git"

    # 3. Rate limit HTTP 403 en API REST -> fallback limpio a git ls-remote en modo git
    rate_err = urllib.error.HTTPError(
        url="https://api.github.com/repos/Fusing14/RemoteControler/commits/main",
        code=403,
        msg="rate limit exceeded",
        hdrs={"X-RateLimit-Remaining": "0"},
        fp=None,
    )
    monkeypatch.setattr("host.core.updater._fetch_github_json", lambda *_a, **_k: (_ for _ in ()).throw(rate_err))
    monkeypatch.setattr(
        "host.core.updater._get_remote_git_commit_via_ls_remote",
        lambda _root, branch="main": "3333333ccccccccccccccccccccccccccccccccc",
    )
    res_ls = check_for_host_update(tmp_path, current_version="2.0.0")
    assert res_ls["update_available"] is True
    assert res_ls["remote_commit"] == "3333333"

    # 4. Rate limit en modo archive (sin git) -> UpdateRateLimitError legible
    archive_dir = tmp_path / "archive_install"
    archive_dir.mkdir()
    with pytest.raises(UpdateRateLimitError) as rl_exc:
        check_for_host_update(archive_dir, current_version="2.0.0")
    assert "Límite de peticiones" in str(rl_exc.value)

    # 5. Error de red -> UpdateNetworkError legible
    net_err = urllib.error.URLError("DNS lookup failed")
    monkeypatch.setattr("host.core.updater._fetch_github_json", lambda *_a, **_k: (_ for _ in ()).throw(net_err))
    with pytest.raises(UpdateNetworkError) as net_raised:
        check_for_host_update(archive_dir, current_version="2.0.0")
    assert "Sin conexión con GitHub" in str(net_raised.value)


def test_dirty_git_tree_raises_clear_error_and_never_falls_back_to_zip(tmp_path: Path, monkeypatch):
    """Un árbol Git con cambios sin commitear debe abortar con UpdateDirtyTreeError y jamás caer al fallback ZIP."""
    (tmp_path / ".git").mkdir()
    monkeypatch.setattr("host.core.updater._find_git_executable", lambda: "git")

    def _fake_run(cmd, **_kwargs):
        if cmd[1:3] == ["rev-parse", "--is-inside-work-tree"]:
            return subprocess.CompletedProcess(cmd, 0, stdout="true\n", stderr="")
        if cmd[1] == "status":
            return subprocess.CompletedProcess(cmd, 0, stdout=" M host/ui/web_panel.py\n", stderr="")
        raise AssertionError(f"Comando inesperado: {cmd}")

    monkeypatch.setattr("host.core.updater.subprocess.run", _fake_run)
    with patch("host.core.updater.update_via_https_zip") as mock_zip:
        with pytest.raises(UpdateDirtyTreeError) as exc_info:
            perform_resilient_update(repo_root=tmp_path, install_dependencies=False)
        assert "cambios locales" in str(exc_info.value).lower()
        assert "git stash" in str(exc_info.value).lower()
        mock_zip.assert_not_called()


def test_git_ff_only_and_root_requirements_pip_install(tmp_path: Path, monkeypatch):
    """Usa `git pull --ff-only` y ejecuta `pip install -r requirements.txt` desde la raíz sin shell=True."""
    (tmp_path / ".git").mkdir()
    req_file = tmp_path / "requirements.txt"
    req_file.write_text("fastapi>=0.110.0\n", encoding="utf-8")
    monkeypatch.setattr("host.core.updater._find_git_executable", lambda: "git")

    recorded_cmds: list[list[str]] = []

    def _fake_run(cmd, **kwargs):
        assert kwargs.get("shell") is not True
        recorded_cmds.append(list(cmd))
        if cmd[0] == sys.executable:
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
        if cmd[1:3] == ["rev-parse", "--is-inside-work-tree"]:
            return subprocess.CompletedProcess(cmd, 0, stdout="true\n", stderr="")
        if cmd[1] == "status":
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
        if cmd[1:3] == ["remote", "get-url"]:
            return subprocess.CompletedProcess(cmd, 0, stdout="https://github.com/Fusing14/RemoteControler.git\n", stderr="")
        if cmd[1] == "fetch":
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")
        if cmd[1:3] == ["rev-parse", "HEAD"]:
            return subprocess.CompletedProcess(cmd, 0, stdout="aaaaaaa1111111\n", stderr="")
        if cmd[1:3] == ["rev-parse", "origin/main"]:
            return subprocess.CompletedProcess(cmd, 0, stdout="bbbbbbb2222222\n", stderr="")
        if cmd[1:3] == ["pull", "--ff-only"]:
            return subprocess.CompletedProcess(cmd, 0, stdout="Fast-forward\n", stderr="")
        raise AssertionError(f"Comando git inesperado: {cmd}")

    monkeypatch.setattr("host.core.updater.subprocess.run", _fake_run)
    res = perform_resilient_update(repo_root=tmp_path, install_dependencies=True)
    assert res["updated"] is True
    assert res["method"] == "git"
    assert res["update_mode"] == "git"
    assert any(cmd[1:3] == ["pull", "--ff-only"] for cmd in recorded_cmds)
    pip_cmds = [cmd for cmd in recorded_cmds if cmd[0] == sys.executable]
    assert len(pip_cmds) == 1
    assert pip_cmds[0][:5] == [sys.executable, "-m", "pip", "install", "-r"]
    assert Path(pip_cmds[0][5]).resolve() == req_file.resolve()


def test_apply_frozen_exe_update_verifies_sha256_and_replaces_atomically(tmp_path: Path, monkeypatch):
    """Valida SHA-256 antes de sustituir un `.exe` congelado y conserva backup `.old` en Windows."""
    target_exe = tmp_path / "SecureDeckHost.exe"
    target_exe.write_bytes(b"OLD_EXE_BINARY_V1")

    new_payload = b"NEW_EXE_BINARY_V2_VERIFIED"
    valid_sha256 = hashlib.sha256(new_payload).hexdigest()

    class _FakeResp:
        def __init__(self, data: bytes):
            self._buf = io.BytesIO(data)
        def read(self, size: int = -1) -> bytes:
            return self._buf.read(size)
        def __enter__(self):
            return self
        def __exit__(self, *_args):
            return False

    monkeypatch.setattr(
        "host.core.updater._open_validated_https_stream",
        lambda *_a, **_k: _FakeResp(new_payload),
    )

    # 1. SHA-256 incorrecto -> aborta sin tocar el ejecutable actual
    with pytest.raises(UpdateSecurityError):
        apply_frozen_exe_update(
            target_exe=target_exe,
            download_url="https://github.com/Fusing14/RemoteControler/releases/download/v2.1.0/SecureDeckHost.exe",
            expected_sha256="0" * 64,
        )
    assert target_exe.read_bytes() == b"OLD_EXE_BINARY_V1"

    # 2. SHA-256 válido -> reemplaza atómicamente y guarda .old
    res = apply_frozen_exe_update(
        target_exe=target_exe,
        download_url="https://github.com/Fusing14/RemoteControler/releases/download/v2.1.0/SecureDeckHost.exe",
        expected_sha256=valid_sha256,
    )
    assert res["updated"] is True
    assert res["update_mode"] == "exe"
    assert res["sha256"] == valid_sha256
    assert target_exe.read_bytes() == new_payload
    assert target_exe.with_name("SecureDeckHost.exe.old").read_bytes() == b"OLD_EXE_BINARY_V1"
