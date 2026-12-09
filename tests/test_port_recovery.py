"""
Pruebas unitarias para la recuperación 100% automática de puerto en 4 capas:
- Capa 1: Instancia previa verificada de SecureDeck en 8443 -> se termina ordenadamente y recupera 8443.
- Capa 2: Conflicto con Tailscale (`tailscaled.exe`) -> JAMÁS se mata y salta limpiamente a 8444..8447.
- Capa 3: Reintentos de arranque frío de Windows -> recupera 8443 si se libera transitoriamente.
- Capa 4: Proceso externo/sistema en 8443 -> JAMÁS se mata y arranca en primer puerto libre de 8444..8447
  actualizando estado, QR y log de auditoría HMAC.
- Cierre ordenado pre-apagado (`power.py`) antes de `InitiateSystemShutdownExW`.
"""

from __future__ import annotations

import errno
import json
import os
import sys
import time
from pathlib import Path
from unittest.mock import MagicMock, patch

import pytest

from host.core.audit.logger import AuditLogger
from host.core.storage.device_store import TrustedDeviceStore
from host.core.storage.host_config import HostConfig
from host.core.storage.pairing import PairingManager
from host.engine.contracts.commands import PowerAction, PowerPayload
from host.engine.handlers.power import (
    clear_pre_shutdown_hooks,
    execute_power_command,
    register_pre_shutdown_hook,
    unregister_pre_shutdown_hook,
)
from host.transport.network_utils import (
    PortOwnerInfo,
    is_tailscale_process,
    is_verified_securedeck_process,
    resolve_startup_port_with_recovery,
    terminate_verified_securedeck_process,
)
from host.ui.web_panel import HostServerController


def test_process_classification_enforces_strict_zero_trust_safety():
    """Solo identifica como propia una instancia externa de SecureDeck; jamás sistema, terceros ni tailscaled."""
    other_pid = os.getpid() + 5000

    # Instancia propia válida (Python + host.main)
    assert is_verified_securedeck_process(
        pid=other_pid,
        name="python.exe",
        exe=r"C:\Python312\python.exe",
        cmdline=(r"C:\Python312\python.exe", "-m", "host.main", "gui", "--minimized"),
    ) is True

    # Instancia propia válida (ruta script host\main.py)
    assert is_verified_securedeck_process(
        pid=other_pid,
        name="pythonw.exe",
        exe=r"C:\RemoteControler\.venv\Scripts\pythonw.exe",
        cmdline=(r"C:\RemoteControler\.venv\Scripts\pythonw.exe", r"C:\RemoteControler\host\main.py"),
    ) is True

    # NUNCA el propio PID actual ni PIDs del sistema (<= 4)
    assert is_verified_securedeck_process(
        pid=os.getpid(),
        name="python.exe",
        exe=r"C:\Python312\python.exe",
        cmdline=("python.exe", "-m", "host.main"),
    ) is False
    assert is_verified_securedeck_process(pid=4, name="System", exe="", cmdline=()) is False

    # NUNCA tailscaled ni procesos del sistema ni scripts Python ajenos
    assert is_tailscale_process(name="tailscaled.exe", exe=r"C:\Program Files\Tailscale\tailscaled.exe") is True
    assert is_verified_securedeck_process(
        pid=other_pid,
        name="tailscaled.exe",
        exe=r"C:\Program Files\Tailscale\tailscaled.exe",
        cmdline=("tailscaled.exe", "--state=tailscaled.state"),
    ) is False
    assert is_verified_securedeck_process(
        pid=other_pid,
        name="svchost.exe",
        exe=r"C:\Windows\System32\svchost.exe",
        cmdline=("svchost.exe", "-k", "netsvcs"),
    ) is False
    assert is_verified_securedeck_process(
        pid=other_pid,
        name="python.exe",
        exe=r"C:\Python312\python.exe",
        cmdline=("python.exe", "-m", "http.server", "8443"),
    ) is False


def test_layer1_own_instance_terminated_and_recovers_port_8443():
    """Capa 1: Puerto 8443 ocupado por instancia previa de SecureDeck -> se cierra ordenadamente y arranca en 8443."""
    stale_owner = PortOwnerInfo(
        pid=os.getpid() + 7777,
        name="python.exe",
        exe=r"C:\Python312\python.exe",
        cmdline=(r"C:\Python312\python.exe", "-m", "host.main", "--minimized"),
        local_ip="100.111.84.73",
        local_port=8443,
        is_own_securedeck=True,
        is_tailscale=False,
    )

    state = {"port_free": False}

    def _fake_check(bind_ip: str, port: int):
        if port == 8443 and not state["port_free"]:
            return False, OSError(errno.EADDRINUSE, "Address already in use")
        return True, None

    def _fake_terminate(owner: PortOwnerInfo, graceful_timeout: float = 2.5) -> bool:
        assert owner.pid == stale_owner.pid
        assert owner.is_own_securedeck is True
        state["port_free"] = True
        return True

    with patch("host.transport.network_utils.check_port_available", side_effect=_fake_check), \
         patch("host.transport.network_utils.inspect_port_owner", return_value=stale_owner), \
         patch("host.transport.network_utils.terminate_verified_securedeck_process", side_effect=_fake_terminate) as mock_term:
        res = resolve_startup_port_with_recovery(
            bind_ip="100.111.84.73",
            preferred_port=8443,
            own_release_timeout=1.0,
            cold_boot_retries=1,
            cold_boot_delay=0.0,
        )

    assert res.port == 8443
    assert res.strategy == "own_instance_recovered"
    assert res.fallback_active is False
    assert res.terminated_own_pids == (stale_owner.pid,)
    mock_term.assert_called_once()


def test_layer2_tailscale_conflict_never_kills_tailscaled_and_uses_fallback():
    """Capa 2: Conflicto con tailscaled.exe -> JAMÁS se termina tailscaled y arranca en puerto de respaldo 8444."""
    ts_owner = PortOwnerInfo(
        pid=os.getpid() + 8888,
        name="tailscaled.exe",
        exe=r"C:\Program Files\Tailscale\tailscaled.exe",
        cmdline=("tailscaled.exe",),
        local_ip="100.111.84.73",
        local_port=8443,
        is_own_securedeck=False,
        is_tailscale=True,
    )

    # Defensa en profundidad: intentar llamar directamente a terminate debe rechazarlo
    assert terminate_verified_securedeck_process(ts_owner) is False

    def _fake_check(_bind_ip: str, port: int):
        if port == 8443:
            return False, OSError(errno.EADDRINUSE, "Address already in use")
        return True, None

    with patch("host.transport.network_utils.check_port_available", side_effect=_fake_check), \
         patch("host.transport.network_utils.inspect_port_owner", return_value=ts_owner), \
         patch("host.transport.network_utils.terminate_verified_securedeck_process") as mock_term:
        res = resolve_startup_port_with_recovery(
            bind_ip="100.111.84.73",
            preferred_port=8443,
            cold_boot_retries=2,
            cold_boot_delay=0.0,
        )

    mock_term.assert_not_called()
    assert res.port == 8444
    assert res.fallback_active is True
    assert res.strategy == "tailscale_conflict_fallback"
    assert res.conflict_owner is not None
    assert res.conflict_owner.is_tailscale is True
    assert res.terminated_own_pids == ()


def test_layer3_cold_boot_retry_recovers_8443_when_transiently_busy():
    """Capa 3: Reintentos en arranque frío de Windows recuperan 8443 cuando se libera transitoriamente."""
    attempts = {"count": 0}

    def _fake_check(_bind_ip: str, port: int):
        if port == 8443:
            attempts["count"] += 1
            if attempts["count"] <= 2:
                return False, OSError(errno.EADDRINUSE, "Address already in use")
        return True, None

    with patch("host.transport.network_utils.check_port_available", side_effect=_fake_check), \
         patch("host.transport.network_utils.inspect_port_owner", return_value=None):
        res = resolve_startup_port_with_recovery(
            bind_ip="100.111.84.73",
            preferred_port=8443,
            cold_boot_retries=3,
            cold_boot_delay=0.0,
        )

    assert res.port == 8443
    assert res.strategy == "cold_boot_retry"
    assert res.fallback_active is False


def test_layer4_external_process_never_killed_and_falls_back_to_first_free_port():
    """Capa 4: Proceso externo en 8443 y 8444 ocupado -> NO mata el proceso y arranca automáticamente en 8445."""
    ext_owner = PortOwnerInfo(
        pid=os.getpid() + 9999,
        name="nginx.exe",
        exe=r"C:\nginx\nginx.exe",
        cmdline=("nginx.exe",),
        local_ip="0.0.0.0",
        local_port=8443,
        is_own_securedeck=False,
        is_tailscale=False,
    )

    def _fake_check(_bind_ip: str, port: int):
        if port in (8443, 8444):
            return False, OSError(errno.EADDRINUSE, "Address already in use")
        return True, None

    with patch("host.transport.network_utils.check_port_available", side_effect=_fake_check), \
         patch("host.transport.network_utils.inspect_port_owner", return_value=ext_owner), \
         patch("host.transport.network_utils.terminate_verified_securedeck_process") as mock_term:
        res = resolve_startup_port_with_recovery(
            bind_ip="100.111.84.73",
            preferred_port=8443,
            cold_boot_retries=1,
            cold_boot_delay=0.0,
        )

    mock_term.assert_not_called()
    assert res.port == 8445
    assert res.fallback_active is True
    assert res.strategy == "external_conflict_fallback"
    assert res.conflict_owner == ext_owner
    assert res.terminated_own_pids == ()


def test_host_server_controller_fallback_updates_status_qr_and_audit_log(tmp_path: Path):
    """Al caer en puerto 8444 por conflicto externo, actualiza /api/status, QR y registra PORT_FALLBACK_ACTIVATED."""
    cfg = HostConfig(config_file=tmp_path / "host_config.json")
    cfg.set("dev_mode", True)
    cfg.set("port", 8443)
    store = TrustedDeviceStore(vault_dir=tmp_path / "vault")
    pairing = PairingManager(store)
    audit = AuditLogger(audit_dir=tmp_path / "audit")

    controller = HostServerController(
        config=cfg,
        device_store=store,
        pairing_manager=pairing,
        audit_logger=audit,
        dev_mode=True,
        auto_start_wss=False,
    )

    ext_owner = PortOwnerInfo(
        pid=os.getpid() + 4321,
        name="docker-proxy.exe",
        exe=r"C:\Program Files\Docker\docker-proxy.exe",
        cmdline=("docker-proxy.exe",),
        local_ip="127.0.0.1",
        local_port=8443,
        is_own_securedeck=False,
        is_tailscale=False,
    )

    fake_cert = tmp_path / "cert.pem"
    fake_key = tmp_path / "key.pem"
    fake_cert.write_text("CERT", encoding="utf-8")
    fake_key.write_text("KEY", encoding="utf-8")

    class _FakeUvicornServer:
        def __init__(self, _cfg):
            self.should_exit = False

        def run(self):
            while not self.should_exit:
                time.sleep(0.02)

    def _fake_check(_bind_ip: str, port: int):
        if port == 8443:
            return False, OSError(errno.EADDRINUSE, "Address already in use")
        return True, None

    try:
        with patch("host.transport.network_utils.check_port_available", side_effect=_fake_check), \
             patch("host.transport.network_utils.inspect_port_owner", return_value=ext_owner), \
             patch("host.ui.web_panel.prepare_tls_server_startup", return_value=("127.0.0.1", fake_cert, fake_key, "a" * 64)), \
             patch("host.ui.web_panel.uvicorn.Server", _FakeUvicornServer):
            status_data = controller.start_server()

        assert status_data["server"]["is_running"] is True
        assert status_data["server"]["port"] == 8444
        assert status_data["server"]["configured_port"] == 8443
        assert status_data["server"]["fallback_active"] is True
        assert status_data["server"]["endpoint"] == "127.0.0.1:8444"
        assert status_data["server"]["port_conflict"]["process_name"] == "docker-proxy.exe"
        assert status_data["server"]["port_conflict"]["pid"] == ext_owner.pid

        qr_data = controller.generate_pairing_qr(ttl_seconds=120)
        assert qr_data["endpoint"] == "127.0.0.1:8444"

        logs_raw = json.dumps(controller.get_audit_logs(limit=50))
        assert "PORT_FALLBACK_ACTIVATED" in logs_raw
        assert "docker-proxy.exe" in logs_raw
    finally:
        controller.shutdown()


def test_power_shutdown_invokes_pre_shutdown_hooks_before_os_call(monkeypatch):
    """El apagado remoto desde la app ejecuta el cierre ordenado del Host antes de InitiateSystemShutdownExW."""
    if sys.platform != "win32":
        pytest.skip("Solo aplica a Win32")

    events: list[str] = []

    def _clean_close():
        events.append("pre_shutdown_hook")

    mock_advapi32 = MagicMock()

    def _fake_initiate(*_args, **_kwargs):
        events.append("initiate_system_shutdown")
        return 1

    mock_advapi32.InitiateSystemShutdownExW.side_effect = _fake_initiate

    clear_pre_shutdown_hooks()
    register_pre_shutdown_hook(_clean_close)
    try:
        monkeypatch.setattr("host.engine.handlers.power._acquire_shutdown_privilege", lambda: None)
        with patch("host.engine.handlers.power.ctypes.windll.advapi32", mock_advapi32):
            execute_power_command(PowerPayload(action=PowerAction.SHUTDOWN, force=False))
    finally:
        unregister_pre_shutdown_hook(_clean_close)

    assert events == ["pre_shutdown_hook", "initiate_system_shutdown"]
