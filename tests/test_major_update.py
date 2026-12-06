"""
Pruebas unitarias para las funcionalidades del Host:
- Auto-arranque de Windows, accesos directos y lanzador (.bat / .lnk).
- Gestor de procesos 64-bit, tolerancia granular a AccessDenied/NoSuchProcess/ZombieProcess y protección de sistema.
- Escáner de aplicaciones tolerante a errores de permisos/archivos rotos.
- Desbloqueo seguro de Windows y detección de elevación UAC.
- Verificación de eliminación completa de Wake-on-LAN (WoL).
"""

import os
import sys
from pathlib import Path
from unittest.mock import MagicMock
import pytest

from host.core.autostart import (
    get_project_root,
    get_desktop_path,
    create_desktop_shortcut,
    is_autostart_enabled,
    enable_autostart,
    disable_autostart,
)
from host.core.discovery.app_scanner import scan_installed_apps
from host.core.discovery.process_manager import (
    list_running_apps,
    close_running_app,
    _collect_background_processes,
    AppCloseSecurityError,
    PROTECTED_PROCESS_NAMES,
)
from host.engine.handlers.unlock import (
    is_elevated_admin,
    relaunch_as_admin,
    set_unlock_pin,
    verify_unlock_pin,
    clear_unlock_pin,
    execute_unlock_pc,
    UnlockAuthenticationError,
)


def test_project_root_and_desktop_path():
    root = get_project_root()
    assert (root / "host").exists()
    assert (root / "requirements.txt").exists()

    desktop = get_desktop_path()
    assert desktop.exists() or sys.platform != "win32"


def test_create_desktop_shortcut():
    shortcut_path = create_desktop_shortcut()
    assert shortcut_path is not None
    assert Path(shortcut_path).exists()


def test_autostart_lifecycle():
    # Comprobar que las funciones de auto-arranque ejecutan de forma segura sin excepciones no controladas
    enabled_initial = is_autostart_enabled()
    assert isinstance(enabled_initial, bool)

    ok_enable = enable_autostart(minimized=True)
    assert isinstance(ok_enable, bool)

    ok_disable = disable_autostart()
    assert isinstance(ok_disable, bool)


def test_process_manager_listing():
    apps = list_running_apps()
    assert isinstance(apps, list)

    primary_apps = [a for a in apps if a.get("category") == "primary"]
    background_apps = [a for a in apps if a.get("category") == "background"]

    # En Windows interactivo deben encontrarse procesos de usuario
    if sys.platform == "win32":
        assert len(primary_apps) + len(background_apps) > 0

    for app in primary_apps:
        assert "pid" in app
        assert "name" in app
        assert "title" in app
        assert "hwnd" in app
        assert app["pid"] > 0
        assert app["name"].lower() not in PROTECTED_PROCESS_NAMES


def test_process_manager_tolerates_access_denied_and_no_such_process(monkeypatch):
    """
    Verifica que fallos de AccessDenied, NoSuchProcess, ZombieProcess o PermissionError
    en procesos individuales jamás aborten la enumeración del resto de procesos.
    """
    import psutil

    class BrokenAccessDeniedProc:
        pid = 2001

        def name(self):
            raise psutil.AccessDenied(pid=2001)

    class BrokenNoSuchProc:
        pid = 2002

        def name(self):
            raise psutil.NoSuchProcess(pid=2002)

    class BrokenZombieProc:
        pid = 2003

        def name(self):
            raise psutil.ZombieProcess(pid=2003)

    class ProtectedSystemProc:
        pid = 2004

        def name(self):
            return "svchost.exe"

    class HealthyUserProcWithRestrictedMetrics:
        pid = 2005

        def name(self):
            return "spotify.exe"

        def memory_info(self):
            raise psutil.AccessDenied(pid=2005)

        def cpu_percent(self, interval=None):
            assert interval is None, "cpu_percent jamás debe bloquear con interval != None"
            raise PermissionError("Access denied")

        def status(self):
            return "running"

    class HealthyUserProcFull:
        pid = 2006

        def name(self):
            return "discord.exe"

        def memory_info(self):
            m = MagicMock()
            m.rss = 150 * 1024 * 1024
            return m

        def cpu_percent(self, interval=None):
            assert interval is None
            return 1.5

        def status(self):
            return "running"

    fake_procs = [
        BrokenAccessDeniedProc(),
        BrokenNoSuchProc(),
        BrokenZombieProc(),
        ProtectedSystemProc(),
        HealthyUserProcWithRestrictedMetrics(),
        HealthyUserProcFull(),
    ]

    monkeypatch.setattr("host.core.discovery.process_manager.psutil.process_iter", lambda: iter(fake_procs))
    if sys.platform == "win32":
        # Simular misma sesión para los PIDs sintéticos de prueba
        monkeypatch.setattr(
            "host.core.discovery.process_manager.kernel32.ProcessIdToSessionId",
            lambda pid, sid_ptr: False,
        )

    bg = _collect_background_processes(my_pid=999999, primary_pids=set(), primary_names=set())
    names = {p["name"].lower() for p in bg}

    assert "svchost.exe" not in names
    assert "spotify.exe" in names
    assert "discord.exe" in names

    discord = next(p for p in bg if p["name"].lower() == "discord.exe")
    assert discord["memory_mb"] == 150.0
    assert discord["cpu_percent"] == 1.5


def test_app_scanner_tolerates_corrupt_or_missing_dirs(tmp_path: Path):
    """Verifica que scan_installed_apps ignore carpetas inexistentes y conserve los .lnk válidos."""
    valid_dir = tmp_path / "StartMenu"
    valid_dir.mkdir()
    (valid_dir / "Visual Studio Code.lnk").write_bytes(b"mock lnk")
    (valid_dir / "Uninstall Something.lnk").write_bytes(b"excluded")

    missing_dir = tmp_path / "DoesNotExist"
    apps = scan_installed_apps(custom_dirs=[valid_dir, missing_dir])

    assert len(apps) == 1
    assert apps[0]["name"] == "Visual Studio Code"


def test_process_manager_security_rejections():
    # Intento de cerrar PID de sistema o protegido
    with pytest.raises(AppCloseSecurityError):
        close_running_app(4)

    # Intento de cerrar el propio proceso del host
    with pytest.raises(AppCloseSecurityError):
        close_running_app(os.getpid())

    # Intento de cerrar PID 0
    with pytest.raises(AppCloseSecurityError):
        close_running_app(0)


def test_unlock_pin_lifecycle():
    clear_unlock_pin()
    assert not verify_unlock_pin("1234")

    set_unlock_pin("987654")
    assert verify_unlock_pin("987654")
    assert not verify_unlock_pin("000000")

    clear_unlock_pin()
    assert not verify_unlock_pin("987654")


def test_unlock_authentication_rejection():
    with pytest.raises(UnlockAuthenticationError):
        execute_unlock_pc("clave_incorrecta_de_prueba_invalida_999999")


def test_no_wol_references_remain_in_host():
    """Verifica que Wake-on-LAN haya sido retirado por completo del Host y Mobile."""
    root = get_project_root()
    assert not (root / "host" / "core" / "network" / "wol.py").exists()
    assert not (root / "mobile" / "lib" / "services" / "wol_service.dart").exists()

    for py_file in (root / "host").rglob("*.py"):
        content = py_file.read_text(encoding="utf-8", errors="ignore")
        assert "host.core.network.wol" not in content, f"Referencia WoL residual en {py_file}"
        assert "configure_windows_wol" not in content, f"Referencia WoL residual en {py_file}"
