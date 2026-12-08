"""
Tests unitarios para el blindaje de arranque TLS, auto-recuperación de certificados,
clasificación de errores de red/puerto y reintento automático de Tailscale en el Host.
"""

import datetime
import errno
import socket
import ssl
import time
from pathlib import Path
from unittest.mock import patch

import pytest
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import NameOID

from host.core.security.tls_pinning import (
    TlsCertificateError,
    cleanup_uvicorn_ssl_key,
    ensure_host_tls_certificate,
    prepare_uvicorn_ssl_files,
    validate_tls_cert_and_key_bytes,
    verify_ssl_context_loads,
)
from host.core.storage.dpapi import protect_bytes
from host.transport.network_utils import (
    StartupErrorKind,
    TailscaleUnavailableError,
    check_port_available,
    classify_startup_error,
    resolve_server_bind_ip,
)


def _generate_custom_cert_pem(
    private_key: rsa.RSAPrivateKey,
    not_before: datetime.datetime,
    not_after: datetime.datetime,
) -> bytes:
    subject = issuer = x509.Name([
        x509.NameAttribute(NameOID.COMMON_NAME, "securedeck-test"),
    ])
    cert = (
        x509.CertificateBuilder()
        .subject_name(subject)
        .issuer_name(issuer)
        .public_key(private_key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(not_before)
        .not_valid_after(not_after)
        .sign(private_key, hashes.SHA256())
    )
    return cert.public_bytes(serialization.Encoding.PEM)


class TestTlsAutoRecoveryAndValidation:
    """Verifica validación previa de cert/clave y auto-recuperación atómica ante corrupción."""

    def test_corrupt_and_truncated_cert_auto_regenerates_and_loads_ssl_context(self, tmp_path: Path):
        cert_path = tmp_path / "host_tls_cert.pem"
        key_dpapi_path = tmp_path / "host_tls_key.dat"

        # Simular certificado truncado/corrupto y blob DPAPI vacío
        cert_path.write_bytes(b"-----BEGIN CERTIFICATE-----\nTRUNCATED_GARBAGE")
        key_dpapi_path.write_bytes(b"corrupt_key_blob")

        out_cert, out_key, fp = prepare_uvicorn_ssl_files(
            vault_dir=tmp_path,
            host_device_id="host_recover_01",
            san_ips=["127.0.0.1"],
        )
        try:
            assert out_cert == cert_path
            assert out_cert.is_file() and out_cert.stat().st_size > 100
            assert out_key.is_file() and out_key.stat().st_size > 100
            assert len(fp) == 64
            # Debe haberse respaldado el certificado corrupto antes de regenerar
            assert (tmp_path / "host_tls_cert.pem.corrupt.bak").exists()
            # El nuevo par debe cargar limpiamente en un SSLContext real
            ctx = verify_ssl_context_loads(out_cert, out_key)
            assert isinstance(ctx, ssl.SSLContext)
        finally:
            cleanup_uvicorn_ssl_key(out_key)

    def test_mismatched_cert_and_key_auto_regenerates(self, tmp_path: Path):
        key_a = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        key_b = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        now = datetime.datetime.now(datetime.timezone.utc)

        cert_a_pem = _generate_custom_cert_pem(
            key_a,
            now - datetime.timedelta(days=1),
            now + datetime.timedelta(days=365),
        )
        key_b_pem = key_b.private_bytes(
            encoding=serialization.Encoding.PEM,
            format=serialization.PrivateFormat.PKCS8,
            encryption_algorithm=serialization.NoEncryption(),
        )

        # Validación directa debe detectar el desajuste
        with pytest.raises(TlsCertificateError, match="no coinciden"):
            validate_tls_cert_and_key_bytes(cert_a_pem, key_b_pem)

        # Guardar par desajustado en disco -> ensure_host_tls_certificate debe auto-recuperar
        (tmp_path / "host_tls_cert.pem").write_bytes(cert_a_pem)
        (tmp_path / "host_tls_key.dat").write_bytes(protect_bytes(key_b_pem))

        out_cert, out_key, fp = prepare_uvicorn_ssl_files(
            vault_dir=tmp_path,
            host_device_id="host_mismatch_02",
            san_ips=["127.0.0.1"],
        )
        try:
            assert len(fp) == 64
            verify_ssl_context_loads(out_cert, out_key)
        finally:
            cleanup_uvicorn_ssl_key(out_key)

    def test_expired_certificate_auto_regenerates(self, tmp_path: Path):
        key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
        now = datetime.datetime.now(datetime.timezone.utc)
        expired_pem = _generate_custom_cert_pem(
            key,
            now - datetime.timedelta(days=100),
            now - datetime.timedelta(days=1),
        )
        key_pem = key.private_bytes(
            encoding=serialization.Encoding.PEM,
            format=serialization.PrivateFormat.PKCS8,
            encryption_algorithm=serialization.NoEncryption(),
        )
        (tmp_path / "host_tls_cert.pem").write_bytes(expired_pem)
        (tmp_path / "host_tls_key.dat").write_bytes(protect_bytes(key_pem))

        cert_path, der_bytes, fp = ensure_host_tls_certificate(
            vault_dir=tmp_path,
            host_device_id="host_expired_03",
            san_ips=["127.0.0.1"],
        )
        assert cert_path.exists()
        assert len(der_bytes) > 100
        assert len(fp) == 64
        new_cert = x509.load_pem_x509_certificate(cert_path.read_bytes())
        not_after = new_cert.not_valid_after_utc
        assert not_after > now + datetime.timedelta(days=365)

    def test_load_cert_chain_ssl_error_triggers_single_regeneration(self, tmp_path: Path):
        real_verify = verify_ssl_context_loads
        calls = {"count": 0}

        def flaky_verify(cert_p: Path, key_p: Path):
            calls["count"] += 1
            if calls["count"] == 1:
                raise ssl.SSLError("PEM lib: corrupt chain")
            return real_verify(cert_p, key_p)

        with patch("host.core.security.tls_pinning.verify_ssl_context_loads", side_effect=flaky_verify):
            cert_path, key_path, fp = prepare_uvicorn_ssl_files(
                vault_dir=tmp_path,
                host_device_id="host_flaky_04",
                san_ips=["127.0.0.1"],
            )
            try:
                assert calls["count"] == 2
                assert cert_path.exists()
                assert key_path.exists()
                assert len(fp) == 64
            finally:
                cleanup_uvicorn_ssl_key(key_path)


class TestStartupErrorClassificationAndPortCheck:
    """Verifica clasificación de puerto ocupado (EADDRINUSE), Tailscale desconectado y errores TLS."""

    def test_check_port_available_detects_occupied_port_and_classifies(self):
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            sock.bind(("127.0.0.1", 0))
            sock.listen(1)
            occupied_port = sock.getsockname()[1]

            is_free, port_err = check_port_available("127.0.0.1", occupied_port)
            assert is_free is False
            assert port_err is not None

            diag = classify_startup_error(port_err, port=occupied_port)
            assert diag.kind == StartupErrorKind.PORT_IN_USE
            assert str(occupied_port) in diag.short_label
            assert "ocupado" in diag.detail.lower()
        finally:
            sock.close()

    def test_classify_eaddrinuse_and_winerror_10048(self):
        err_posix = OSError(errno.EADDRINUSE, "Address already in use")
        diag1 = classify_startup_error(err_posix, port=8443)
        assert diag1.kind == StartupErrorKind.PORT_IN_USE
        assert diag1.short_label == "Error TLS: Puerto 8443 ocupado"

        err_win = OSError("[WinError 10048] Only one usage of each socket address is normally permitted")
        diag2 = classify_startup_error(err_win, port=8443)
        assert diag2.kind == StartupErrorKind.PORT_IN_USE
        assert "8443" in diag2.detail

    def test_tailscale_disconnected_never_falls_back_to_loopback(self):
        with patch("host.transport.network_utils.get_tailscale_ip", return_value=None):
            with pytest.raises(TailscaleUnavailableError) as exc_info:
                resolve_server_bind_ip(dev_mode=False)

        diag = classify_startup_error(exc_info.value, port=8443)
        assert diag.kind == StartupErrorKind.TAILSCALE_DISCONNECTED
        assert "Tailscale" in diag.short_label
        assert "100.x.x.x" in diag.detail

    def test_tls_and_permission_errors_redacted_and_classified(self):
        err = PermissionError("Access denied reading host_tls_key.dat (private_key=super_secret_123)")
        diag = classify_startup_error(err, port=8443)
        assert diag.kind == StartupErrorKind.TLS_ERROR
        assert "certificado TLS" in diag.short_label
        assert "super_secret_123" not in diag.detail


class TestGuiTailscaleRetryAndRecoveryButton:
    """Verifica espera/reintento automático de Tailscale y botón 'Reintentar inicio' en la GUI."""

    def test_gui_waits_for_tailscale_and_starts_automatically_when_ip_appears(self, tmp_path: Path):
        import tkinter as tk
        from host.ui import gui

        try:
            root = tk.Tk()
        except tk.TclError:
            pytest.skip("Tkinter display no disponible en este entorno headless.")

        root.withdraw()
        ts_state = {"ip": None}
        fake_cert = tmp_path / "cert.pem"
        fake_key = tmp_path / "key.pem"
        fake_cert.write_text("CERT", encoding="utf-8")
        fake_key.write_text("KEY", encoding="utf-8")

        class _FakeUvicornServer:
            def __init__(self, _cfg):
                self.should_exit = False
                self.started = True

            def run(self):
                while not self.should_exit:
                    time.sleep(0.02)

        try:
            with patch.object(gui, "get_tailscale_ip", side_effect=lambda: ts_state["ip"]), \
                 patch("host.transport.network_utils.get_tailscale_ip", side_effect=lambda: ts_state["ip"]), \
                 patch.object(gui.HostDashboardApp, "_update_discord_status_label", return_value=None), \
                 patch.object(gui.HostDashboardApp, "_update_spotify_status_label", return_value=None), \
                 patch.object(gui, "prepare_tls_server_startup", side_effect=lambda **kw: (
                     (lambda: (_ for _ in ()).throw(TailscaleUnavailableError("Tailscale desconectado (sin IP 100.x.x.x).")))()
                     if ts_state["ip"] is None
                     else (ts_state["ip"], fake_cert, fake_key, "a" * 64)
                 )), \
                 patch.object(gui.uvicorn, "Server", _FakeUvicornServer):
                app = gui.HostDashboardApp(root, minimized=False, dev_mode=False)
                root.update_idletasks()

                # 1. Sin Tailscale: NO cae en 127.0.0.1 ni muere en "Error TLS al iniciar"
                assert app.is_running is False
                assert app._waiting_for_tailscale is True
                assert app.server_ip is None
                assert "Esperando" in app.status_badge.cget("text")
                assert "Tailscale" in app.lbl_tls_status.cget("text")
                assert not app._startup_error_bar.winfo_ismapped()

                # 2. Tailscale se conecta -> sondeo asíncrono detecta 100.88.12.34 y arranca TLS limpiamente
                ts_state["ip"] = "100.88.12.34"
                app._probe_tailscale_async()
                deadline = time.monotonic() + 2.0
                while not app.is_running and time.monotonic() < deadline:
                    root.update()
                    time.sleep(0.02)

                assert app.is_running is True
                assert app._waiting_for_tailscale is False
                assert app.server_ip == "100.88.12.34"
                assert "Servidor TLS Activo" in app.status_badge.cget("text")
                assert "TLS Activo" in app.lbl_tls_status.cget("text")
                assert not app._startup_error_bar.winfo_ismapped()

                app._stop_server()
        finally:
            root.destroy()

    def test_gui_shows_port_occupied_error_and_retry_button_recovers(self, tmp_path: Path):
        import tkinter as tk
        from host.ui import gui

        try:
            root = tk.Tk()
        except tk.TclError:
            pytest.skip("Tkinter display no disponible en este entorno headless.")

        root.withdraw()
        fake_cert = tmp_path / "cert.pem"
        fake_key = tmp_path / "key.pem"
        fake_cert.write_text("CERT", encoding="utf-8")
        fake_key.write_text("KEY", encoding="utf-8")
        state = {"fail_port": True}

        def fake_prepare(**_kw):
            if state["fail_port"]:
                raise OSError(errno.EADDRINUSE, "Address already in use")
            return ("127.0.0.1", fake_cert, fake_key, "b" * 64)

        class _FakeUvicornServer:
            def __init__(self, _cfg):
                self.should_exit = False
                self.started = True

            def run(self):
                while not self.should_exit:
                    time.sleep(0.02)

        try:
            with patch.object(gui.HostDashboardApp, "_update_discord_status_label", return_value=None), \
                 patch.object(gui.HostDashboardApp, "_update_spotify_status_label", return_value=None), \
                 patch.object(gui, "prepare_tls_server_startup", side_effect=fake_prepare), \
                 patch.object(gui.uvicorn, "Server", _FakeUvicornServer):
                app = gui.HostDashboardApp(root, minimized=False, dev_mode=True)
                root.update()

                # 1. Error de puerto ocupado -> motivo real visible y botón "Reintentar inicio" visible
                assert app.is_running is False
                assert app._startup_error is not None
                assert app._startup_error.kind == StartupErrorKind.PORT_IN_USE
                assert "ocupado" in app.lbl_tls_status.cget("text").lower()
                assert app.btn_retry_start.cget("text") == "Reintentar inicio"
                assert app._startup_error_bar.winfo_manager() == "pack"

                # 2. Al liberar el puerto y pulsar "Reintentar inicio" -> arranca y oculta el botón
                state["fail_port"] = False
                app.btn_retry_start.invoke()
                root.update()

                assert app.is_running is True
                assert app._startup_error is None
                assert "TLS Activo" in app.lbl_tls_status.cget("text")
                assert app._startup_error_bar.winfo_manager() == ""

                app._stop_server()
        finally:
            root.destroy()
