"""
Panel Web Local Zero-Trust para RemoteControler / SecureDeck Host.

Arquitectura de seguridad estricta:
- Enlace exclusivo a `127.0.0.1` (jamás `0.0.0.0` ni Tailscale), completamente independiente
  del servidor principal `wss://` para garantizar diagnóstico y recuperación incluso si
  Tailscale está desconectado o falla el certificado TLS.
- Token efímero CSPRNG (`secrets.token_urlsafe(32)`) generado en cada arranque del Host.
  El acceso inicial `http://127.0.0.1:<puerto>/?token=...` valida el token en tiempo constante,
  emite una cookie `HttpOnly; SameSite=Strict` y redirige a `/` limpiando la URL.
- Protección anti-DNS Rebinding y anti-CSRF: valida estrictamente la cabecera `Host`
  (`127.0.0.1:<puerto>` o `localhost:<puerto>`), la IP de origen loopback y `Origin` en
  operaciones mutadoras.
- Cero fuga de secretos: `/api/config` nunca devuelve tokens, claves privadas, PINs ni
  client_secret en texto plano; únicamente indica si están configurados (`configured: true/false`).
"""

from __future__ import annotations

import asyncio
import base64
import hmac
import io
import json
import logging
import re
import secrets
import socket
import threading
import time
from collections import deque
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional
from urllib.parse import urlencode, urlparse

from fastapi import Depends, FastAPI, HTTPException, Request, status
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, RedirectResponse
from pydantic import BaseModel, ConfigDict, Field
import qrcode
import uvicorn

from host.core.audit.logger import (
    AuditLogger,
    install_log_redaction_filter,
    redact_sensitive_text,
)
from host.core.autostart import (
    disable_autostart,
    enable_autostart,
    is_autostart_enabled,
)
from host.core.security.anti_replay import AntiReplayValidator
from host.core.security.rate_limiter import RateLimiter
from host.core.security.tls_pinning import cleanup_uvicorn_ssl_key, collect_host_san_ips
from host.core.storage.device_store import TrustedDeviceStore
from host.core.storage.host_config import HostConfig
from host.core.storage.pairing import PairingManager
from host.core.updater import (
    UpdateExecutionError,
    UpdateSecurityError,
    check_for_host_update,
    detect_update_mode,
    perform_resilient_update,
)
from host.engine.dispatcher import CommandDispatcher
from host.engine.handlers.audio_stream import release_audio_stream
from host.engine.handlers.discord_rpc import (
    DEFAULT_STREAM_HOTKEY,
    DISCORD_DEFAULT_REDIRECT_URI,
    DiscordRpcError,
    authorize_discord_rpc,
    clear_discord_rpc_credentials,
    get_discord_rpc_credentials,
    get_discord_stream_config,
    has_discord_oauth_tokens,
    has_discord_rpc_credentials,
    is_discord_process_running,
    reload_discord_rpc_client,
    set_discord_rpc_credentials,
    set_discord_stream_config,
)
from host.engine.handlers.spotify_controller import (
    SPOTIFY_DEFAULT_REDIRECT_URI,
    SpotifyControllerError,
    authorize_spotify_oauth2,
    clear_spotify_credentials,
    get_spotify_credentials,
    has_spotify_credentials,
    has_spotify_oauth_tokens,
    is_spotify_process_running,
    reload_spotify_controller,
    set_spotify_credentials,
)
from host.engine.handlers.power import (
    register_pre_shutdown_hook,
    unregister_pre_shutdown_hook,
)
from host.engine.handlers.unlock import (
    clear_unlock_pin,
    has_unlock_pin,
    is_elevated_admin,
    set_unlock_pin,
)
from host.transport.network_utils import (
    PortRecoveryResult,
    StartupDiagnostic,
    TailscaleUnavailableError,
    classify_startup_error,
    get_tailscale_ip,
    resolve_server_bind_ip,
    resolve_startup_port_with_recovery,
)
from host.transport.server import create_app, prepare_tls_server_startup

install_log_redaction_filter()
logger = logging.getLogger("RemoteControler.WebPanel")

HOST_VERSION = "2.0.0"
DEFAULT_WEB_PANEL_PORT = 8765
MAX_PANEL_BODY_SIZE = 65536
SESSION_COOKIE_NAME = "sd_panel_session"
WEB_ASSETS_DIR = Path(__file__).resolve().parent / "web"
ALLOWED_STATIC_FILES = frozenset({"styles.css", "app.js"})
_DEVICE_ID_RE = re.compile(r"^[a-fA-F0-9]{64}$")

_CSP_HEADER = (
    "default-src 'self'; "
    "img-src 'self' data:; "
    "style-src 'self'; "
    "script-src 'self'; "
    "connect-src 'self'; "
    "frame-ancestors 'none'; "
    "base-uri 'none'; "
    "form-action 'self'"
)


# ==========================================
# Modelos Pydantic estrictos (extra="forbid")
# ==========================================

class NetworkConfigPatch(BaseModel):
    model_config = ConfigDict(extra="forbid")

    dev_mode: Optional[bool] = None
    port: Optional[int] = Field(default=None, ge=1024, le=65535)
    auto_start: Optional[bool] = None


class DiscordConfigPatch(BaseModel):
    model_config = ConfigDict(extra="forbid")

    client_id: Optional[str] = Field(default=None, max_length=128)
    client_secret: Optional[str] = Field(default=None, max_length=256)
    redirect_uri: Optional[str] = Field(default=None, max_length=256)
    clear_credentials: Optional[bool] = None
    stream_hotkey: Optional[str] = Field(default=None, max_length=64)
    preferred_quality: Optional[str] = Field(default=None, max_length=16)
    preferred_fps: Optional[int] = Field(default=None, ge=15, le=60)
    stream_audio: Optional[bool] = None


class SpotifyConfigPatch(BaseModel):
    model_config = ConfigDict(extra="forbid")

    client_id: Optional[str] = Field(default=None, max_length=128)
    client_secret: Optional[str] = Field(default=None, max_length=256)
    redirect_uri: Optional[str] = Field(default=None, max_length=256)
    clear_credentials: Optional[bool] = None


class SecurityConfigPatch(BaseModel):
    model_config = ConfigDict(extra="forbid")

    unlock_pin: Optional[str] = Field(default=None, min_length=4, max_length=64)
    clear_unlock_pin: Optional[bool] = None


class PanelConfigUpdateRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    network: Optional[NetworkConfigPatch] = None
    discord: Optional[DiscordConfigPatch] = None
    spotify: Optional[SpotifyConfigPatch] = None
    security: Optional[SecurityConfigPatch] = None


class PairingQrRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    ttl_seconds: int = Field(default=300, ge=30, le=900)


# ==========================================
# Utilidades de red loopback
# ==========================================

def pick_available_loopback_port(preferred_port: int = DEFAULT_WEB_PANEL_PORT) -> int:
    """
    Selecciona un puerto libre exclusivamente en `127.0.0.1`.
    Intenta primero `preferred_port` y, si está ocupado, solicita un puerto libre al SO.
    """
    candidates = [int(preferred_port), 0]
    last_err: Optional[OSError] = None
    for port in candidates:
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
            sock.bind(("127.0.0.1", port))
            assigned_port = int(sock.getsockname()[1])
            return assigned_port
        except OSError as exc:
            last_err = exc
        finally:
            try:
                sock.close()
            except OSError:
                logger.debug("Error menor cerrando socket de sondeo loopback.")
    raise RuntimeError(f"No se pudo reservar un puerto local en 127.0.0.1: {last_err}")


# ==========================================
# Controlador del runtime del servidor wss://
# ==========================================

class HostServerController:
    """
    Gestiona de forma thread-safe el ciclo de vida del servidor principal `wss://`
    independientemente de la interfaz de usuario (Panel Web o Tray).
    """

    TAILSCALE_RETRY_INTERVAL_SECONDS = 3.0

    def __init__(
        self,
        *,
        config: Optional[HostConfig] = None,
        device_store: Optional[TrustedDeviceStore] = None,
        pairing_manager: Optional[PairingManager] = None,
        audit_logger: Optional[AuditLogger] = None,
        dev_mode: Optional[bool] = None,
        auto_start_wss: bool = False,
    ) -> None:
        self.config = config or HostConfig()
        self.device_store = device_store or TrustedDeviceStore()
        self.pairing_manager = pairing_manager or PairingManager(self.device_store)
        self.audit_logger = audit_logger or AuditLogger()

        if dev_mode is None:
            self.dev_mode = bool(self.config.get("dev_mode", False))
        else:
            self.dev_mode = bool(dev_mode)
        self.configured_port = int(self.config.get("port", 8443))
        self.server_port = self.configured_port

        self._lock = threading.RLock()
        self._discord_auth_lock = threading.Lock()
        self._spotify_auth_lock = threading.Lock()
        self._update_lock = threading.Lock()
        self._repo_root = Path(__file__).resolve().parent.parent.parent
        self._restart_handler: Optional[Callable[[], None]] = None
        self._uvicorn_server: Optional[uvicorn.Server] = None
        self._server_thread: Optional[threading.Thread] = None
        self._tls_key_path: Optional[Path] = None
        self._tls_fingerprint: Optional[str] = None
        self._server_ip: Optional[str] = "127.0.0.1" if self.dev_mode else None
        self._port_recovery: Optional[PortRecoveryResult] = None
        self._is_running = False
        self._waiting_for_tailscale = False
        self._startup_error: Optional[StartupDiagnostic] = None
        self._started_at_utc: Optional[int] = None
        self._closing = False

        self._retry_stop_event = threading.Event()
        self._retry_thread: Optional[threading.Thread] = None
        register_pre_shutdown_hook(self.stop_server)

        if auto_start_wss:
            self.start_server()

    def start_server(self) -> Dict[str, Any]:
        """Intenta iniciar el servidor `wss://` con auto-recuperación TLS y espera Tailscale."""
        with self._lock:
            if self._closing:
                return self.get_status()
            if self._is_running and self._uvicorn_server is not None:
                return self.get_status()

            self._cancel_tailscale_retry_locked()
            self._startup_error = None
            self._waiting_for_tailscale = False
            self._port_recovery = None

            try:
                resolved_ip = resolve_server_bind_ip(
                    dev_mode=self.dev_mode,
                    explicit_bind_ip="127.0.0.1" if self.dev_mode else None,
                )
                recovery = resolve_startup_port_with_recovery(
                    bind_ip=resolved_ip,
                    preferred_port=self.configured_port,
                )
                self._port_recovery = recovery
                self.server_port = recovery.port

                if recovery.terminated_own_pids:
                    self.audit_logger.log_event(
                        event_type="OWN_INSTANCE_RECOVERED",
                        result_status="RECOVERED",
                        details={
                            "port": recovery.port,
                            "terminated_pids": list(recovery.terminated_own_pids),
                            "strategy": recovery.strategy,
                        },
                    )
                if recovery.fallback_active:
                    self.audit_logger.log_event(
                        event_type="PORT_FALLBACK_ACTIVATED",
                        result_status="FALLBACK",
                        details={
                            "requested_port": recovery.preferred_port,
                            "active_port": recovery.port,
                            "strategy": recovery.strategy,
                            "conflict_pid": recovery.conflict_owner.pid if recovery.conflict_owner else None,
                            "conflict_process": recovery.conflict_owner.name if recovery.conflict_owner else "unknown",
                            "is_tailscale_conflict": bool(recovery.conflict_owner and recovery.conflict_owner.is_tailscale),
                        },
                    )

                bind_addr, cert_path, key_path, tls_fp = prepare_tls_server_startup(
                    device_store=self.device_store,
                    port=self.server_port,
                    dev_mode=self.dev_mode,
                    explicit_bind_ip=resolved_ip,
                )
            except TailscaleUnavailableError as ts_err:
                self._enter_waiting_tailscale_locked(ts_err)
                return self.get_status()
            except Exception as exc:
                self._startup_error = classify_startup_error(exc, port=self.server_port)
                self._is_running = False
                logger.error(
                    "Error al iniciar servidor TLS (%s): %s",
                    self._startup_error.kind.value,
                    self._startup_error.detail,
                )
                return self.get_status()

            self._server_ip = bind_addr
            self._tls_key_path = key_path
            self._tls_fingerprint = tls_fp

            anti_replay = AntiReplayValidator(max_clock_skew_seconds=30, nonce_ttl_seconds=60)
            dispatcher = CommandDispatcher(self.device_store, anti_replay)
            rate_limiter = RateLimiter(max_rate_per_second=10.0, base_ban_duration_seconds=300.0)

            app = create_app(
                dispatcher=dispatcher,
                device_store=self.device_store,
                pairing_manager=self.pairing_manager,
                rate_limiter=rate_limiter,
                audit_logger=self.audit_logger,
                allow_loopback=self.dev_mode,
            )

            cfg = uvicorn.Config(
                app=app,
                host=bind_addr,
                port=self.server_port,
                ssl_certfile=str(cert_path),
                ssl_keyfile=str(key_path),
                log_level="warning",
            )
            server_instance = uvicorn.Server(cfg)
            self._uvicorn_server = server_instance
            self._is_running = True
            self._started_at_utc = int(time.time())

            def _run_uvicorn(active_server: uvicorn.Server = server_instance, active_key: Path = key_path) -> None:
                runtime_exc: Optional[BaseException] = None
                try:
                    active_server.run()
                except BaseException as ex:
                    if not isinstance(ex, SystemExit) or (ex.code not in (None, 0)):
                        runtime_exc = ex
                        logger.error("Error en ejecución de servidor wss://: %s", ex)
                finally:
                    cleanup_uvicorn_ssl_key(active_key)
                    with self._lock:
                        if self._uvicorn_server is active_server:
                            self._is_running = False
                            self._uvicorn_server = None
                            if runtime_exc is not None and not self._closing:
                                self._startup_error = classify_startup_error(
                                    runtime_exc,
                                    port=self.server_port,
                                )

            self._server_thread = threading.Thread(
                target=_run_uvicorn,
                name="SecureDeck-WSS-Server",
                daemon=True,
            )
            self._server_thread.start()

            self.audit_logger.log_event(
                event_type="DAEMON_STARTUP",
                result_status="INITIALIZED",
                details={
                    "bind_ip": bind_addr,
                    "port": self.server_port,
                    "dev_mode": self.dev_mode,
                    "tls_enabled": True,
                    "tls_fingerprint_prefix": tls_fp[:16],
                },
            )
            return self.get_status()

    def _enter_waiting_tailscale_locked(self, exc: Exception) -> None:
        self._is_running = False
        self._waiting_for_tailscale = True
        self._server_ip = None
        self._startup_error = classify_startup_error(exc, port=self.server_port)
        self._retry_stop_event.clear()

        def _tailscale_watch_loop() -> None:
            while not self._retry_stop_event.wait(self.TAILSCALE_RETRY_INTERVAL_SECONDS):
                with self._lock:
                    if self._closing or self.dev_mode or not self._waiting_for_tailscale:
                        return
                ts_ip = get_tailscale_ip()
                if ts_ip:
                    logger.info("Interfaz Tailscale detectada (%s). Iniciando servidor TLS...", ts_ip)
                    self.start_server()
                    return

        self._retry_thread = threading.Thread(
            target=_tailscale_watch_loop,
            name="SecureDeck-Tailscale-Watcher",
            daemon=True,
        )
        self._retry_thread.start()

    def _cancel_tailscale_retry_locked(self) -> None:
        self._retry_stop_event.set()
        self._waiting_for_tailscale = False

    def stop_server(self) -> None:
        """Detiene limpiamente el servidor `wss://` y libera recursos temporales."""
        with self._lock:
            self._cancel_tailscale_retry_locked()
            srv = self._uvicorn_server
            thread = self._server_thread
            key_path = self._tls_key_path
            self._uvicorn_server = None
            self._server_thread = None
            self._tls_key_path = None
            self._is_running = False

        if srv is not None:
            srv.should_exit = True
        if thread is not None and thread.is_alive() and thread is not threading.current_thread():
            thread.join(timeout=2.5)
        if key_path is not None:
            cleanup_uvicorn_ssl_key(key_path)
        try:
            release_audio_stream()
        except Exception as exc:
            logger.debug("Error no crítico liberando stream de audio: %s", exc)

    def shutdown(self) -> None:
        """Marca cierre definitivo del controlador y detiene todos los hilos."""
        unregister_pre_shutdown_hook(self.stop_server)
        with self._lock:
            self._closing = True
        self.stop_server()

    def retry_start(self) -> Dict[str, Any]:
        """Detiene cualquier instancia previa y relanza el arranque TLS."""
        self.stop_server()
        return self.start_server()

    def get_status(self) -> Dict[str, Any]:
        """Retorna el diagnóstico completo en tiempo real sin exponer secretos."""
        with self._lock:
            is_running = self._is_running
            waiting_ts = self._waiting_for_tailscale
            err = self._startup_error
            dev_mode = self.dev_mode
            port = self.server_port
            configured_port = self.configured_port
            recovery = self._port_recovery
            bind_ip = self._server_ip
            tls_fp = self._tls_fingerprint

        ts_ip = get_tailscale_ip()
        effective_ip = bind_ip or ("127.0.0.1" if dev_mode else ts_ip)
        endpoint = f"{effective_ip}:{port}" if effective_ip else None

        if is_running:
            srv_state = "running"
            status_label = "Servidor TLS Activo"
        elif waiting_ts:
            srv_state = "waiting_tailscale"
            status_label = "Esperando a Tailscale..."
        elif err is not None:
            srv_state = "error"
            status_label = err.short_label
        else:
            srv_state = "stopped"
            status_label = "Servidor Detenido"

        stream_cfg = get_discord_stream_config()
        discord_configured = has_discord_rpc_credentials()
        discord_oauth = has_discord_oauth_tokens()
        discord_running = is_discord_process_running()
        spotify_configured = has_spotify_credentials()
        spotify_oauth = has_spotify_oauth_tokens()
        spotify_running = is_spotify_process_running()

        return {
            "host_version": HOST_VERSION,
            "timestamp_utc": int(time.time()),
            "server": {
                "state": srv_state,
                "status_label": status_label,
                "is_running": is_running,
                "waiting_for_tailscale": waiting_ts,
                "network_mode": "dev_loopback" if dev_mode else "tailscale_zero_trust",
                "dev_mode": dev_mode,
                "bind_ip": effective_ip,
                "port": port,
                "configured_port": configured_port,
                "fallback_active": bool(recovery and recovery.fallback_active),
                "recovery_strategy": recovery.strategy if recovery is not None else None,
                "port_conflict": (
                    {
                        "pid": recovery.conflict_owner.pid,
                        "process_name": recovery.conflict_owner.name,
                        "is_tailscale": recovery.conflict_owner.is_tailscale,
                    }
                    if (recovery is not None and recovery.conflict_owner is not None and recovery.fallback_active)
                    else None
                ),
                "endpoint": endpoint,
                "tls_active": is_running,
                "tls_fingerprint_prefix": tls_fp[:16] if tls_fp else None,
                "error_kind": err.kind.value if err is not None else None,
                "error_title": err.short_label if err is not None else None,
                "error_detail": err.detail if err is not None else None,
            },
            "tailscale": {
                "connected": bool(ts_ip),
                "ip": ts_ip,
            },
            "discord": {
                "running": discord_running,
                "rpc_configured": discord_configured,
                "oauth_authorized": discord_oauth,
                "mode": "rpc_oauth" if discord_configured else "basic_fallback",
                "stream_hotkey": stream_cfg.get("stream_hotkey", DEFAULT_STREAM_HOTKEY),
                "preferred_quality": stream_cfg.get("preferred_quality", "1080p"),
                "preferred_fps": stream_cfg.get("preferred_fps", 60),
                "stream_audio": bool(stream_cfg.get("stream_audio", True)),
            },
            "spotify": {
                "running": spotify_running,
                "api_configured": spotify_configured,
                "oauth_authorized": spotify_oauth,
            },
            "permissions": {
                "is_admin": is_elevated_admin(),
                "autostart_enabled": is_autostart_enabled(),
                "unlock_pin_configured": has_unlock_pin(),
            },
            "devices_count": len(self.device_store.list_devices()),
        }

    def generate_pairing_qr(self, ttl_seconds: int = 300) -> Dict[str, Any]:
        """Genera un desafío efímero firmado + QR PNG en base64 para emparejar un teléfono."""
        with self._lock:
            dev_mode = self.dev_mode
            port = self.server_port
            bind_ip = self._server_ip

        target_ip = bind_ip or ("127.0.0.1" if dev_mode else get_tailscale_ip())
        if not target_ip:
            raise TailscaleUnavailableError(
                "No hay interfaz Tailscale (100.x.x.x) activa. Conecta Tailscale o activa el Modo Desarrollo Local."
            )

        endpoint = f"{target_ip}:{port}"
        tls_fp = self.device_store.get_host_cert_fingerprint(
            san_ips=collect_host_san_ips([target_ip])
        )
        challenge = self.pairing_manager.create_pairing_challenge(
            tailscale_endpoint=endpoint,
            ttl_seconds=ttl_seconds,
        )
        qr_payload = self.pairing_manager.get_qr_payload()

        qr = qrcode.QRCode(
            version=None,
            error_correction=qrcode.constants.ERROR_CORRECT_M,
            box_size=8,
            border=3,
        )
        qr.add_data(qr_payload)
        qr.make(fit=True)
        img = qr.make_image(fill_color="#090A0F", back_color="#FFFFFF")

        buf = io.BytesIO()
        img.save(buf, format="PNG")
        png_b64 = base64.b64encode(buf.getvalue()).decode("ascii")

        self.audit_logger.log_event(
            event_type="PAIR_QR_GENERATED",
            result_status="CREATED",
            details={"endpoint": endpoint, "ttl_seconds": ttl_seconds},
        )
        return {
            "qr_png_base64": png_b64,
            "endpoint": endpoint,
            "expires_at": challenge.expires_at,
            "ttl_seconds": ttl_seconds,
            "tls_fingerprint_prefix": (challenge.cert_fingerprint or tls_fp)[:16],
        }

    def list_devices(self) -> List[Dict[str, Any]]:
        """Devuelve la lista de dispositivos autorizados (sin secretos)."""
        return self.device_store.list_devices()

    def revoke_device(self, device_id: str) -> bool:
        """Revoca un dispositivo por su SHA-256 device_id."""
        clean_id = (device_id or "").strip().lower()
        if not _DEVICE_ID_RE.match(clean_id):
            raise ValueError("device_id inválido (debe ser SHA-256 de 64 caracteres hexadecimales).")
        revoked = self.device_store.revoke_device(clean_id)
        if revoked:
            self.audit_logger.log_event(
                event_type="DEVICE_REVOKED",
                result_status="REVOKED",
                device_id=clean_id,
                details={"source": "local_web_panel"},
            )
        return revoked

    def get_safe_config(self) -> Dict[str, Any]:
        """
        Retorna la configuración del Host SIN filtrar jamás ningún secreto en texto plano.
        Las credenciales solo reportan indicadores booleanos `configured: true/false`.
        """
        discord_creds = get_discord_rpc_credentials()
        spotify_creds = get_spotify_credentials()
        stream_cfg = get_discord_stream_config()

        return {
            "network": {
                "dev_mode": self.dev_mode,
                "network_mode": "dev_loopback" if self.dev_mode else "tailscale_zero_trust",
                "port": self.server_port,
                "auto_start": is_autostart_enabled(),
            },
            "discord": {
                "configured": bool(discord_creds and discord_creds.get("client_id")),
                "has_client_secret": bool(discord_creds and discord_creds.get("client_secret")),
                "has_oauth_tokens": bool(discord_creds and (discord_creds.get("access_token") or discord_creds.get("refresh_token"))),
                "oauth_authorized": bool(discord_creds and (discord_creds.get("access_token") or discord_creds.get("refresh_token"))),
                "redirect_uri": (
                    (discord_creds or {}).get("redirect_uri") or DISCORD_DEFAULT_REDIRECT_URI
                ),
                "stream_hotkey": stream_cfg.get("stream_hotkey", DEFAULT_STREAM_HOTKEY),
                "preferred_quality": stream_cfg.get("preferred_quality", "1080p"),
                "preferred_fps": int(stream_cfg.get("preferred_fps", 60)),
                "stream_audio": bool(stream_cfg.get("stream_audio", True)),
            },
            "spotify": {
                "configured": bool(spotify_creds and spotify_creds.get("client_id")),
                "has_client_secret": bool(spotify_creds and spotify_creds.get("client_secret")),
                "has_oauth_tokens": bool(spotify_creds and (spotify_creds.get("access_token") or spotify_creds.get("refresh_token"))),
                "oauth_authorized": bool(spotify_creds and (spotify_creds.get("access_token") or spotify_creds.get("refresh_token"))),
                "redirect_uri": (
                    (spotify_creds or {}).get("redirect_uri") or SPOTIFY_DEFAULT_REDIRECT_URI
                ),
            },
            "security": {
                "unlock_pin_configured": has_unlock_pin(),
                "is_admin": is_elevated_admin(),
            },
        }

    def update_config(self, patch: PanelConfigUpdateRequest) -> Dict[str, Any]:
        """Aplica cambios validados a la configuración del Host y reinicia `wss://` si cambia la red."""
        changed_sections: List[str] = []
        restart_needed = False

        if patch.network is not None:
            net = patch.network
            with self._lock:
                if net.dev_mode is not None and net.dev_mode != self.dev_mode:
                    self.dev_mode = bool(net.dev_mode)
                    self.config.set("dev_mode", self.dev_mode)
                    restart_needed = True
                    changed_sections.append("network.dev_mode")
                if net.port is not None and int(net.port) != self.configured_port:
                    self.configured_port = int(net.port)
                    self.server_port = self.configured_port
                    self.config.set("port", self.configured_port)
                    restart_needed = True
                    changed_sections.append("network.port")
            if net.auto_start is not None:
                if net.auto_start:
                    enable_autostart()
                else:
                    disable_autostart()
                self.config.set("auto_start", bool(net.auto_start))
                changed_sections.append("network.auto_start")

        if patch.discord is not None:
            dc = patch.discord
            if dc.clear_credentials:
                clear_discord_rpc_credentials()
                changed_sections.append("discord.credentials_cleared")
            else:
                existing_dc = get_discord_rpc_credentials() or {}
                eff_dc_id = (dc.client_id or "").strip() or str(existing_dc.get("client_id") or "").strip()
                has_dc_cred_update = bool(
                    (dc.client_id and dc.client_id.strip())
                    or (dc.client_secret and dc.client_secret.strip())
                    or (dc.redirect_uri and dc.redirect_uri.strip())
                )
                if has_dc_cred_update and eff_dc_id:
                    set_discord_rpc_credentials(
                        client_id=eff_dc_id,
                        client_secret=dc.client_secret.strip() if (dc.client_secret and dc.client_secret.strip()) else None,
                        redirect_uri=dc.redirect_uri.strip() if (dc.redirect_uri and dc.redirect_uri.strip()) else None,
                    )
                    changed_sections.append("discord.credentials")

            if any(
                v is not None
                for v in (dc.stream_hotkey, dc.preferred_quality, dc.preferred_fps, dc.stream_audio)
            ):
                set_discord_stream_config(
                    stream_hotkey=dc.stream_hotkey,
                    preferred_quality=dc.preferred_quality,
                    preferred_fps=dc.preferred_fps,
                    stream_audio=dc.stream_audio,
                )
                changed_sections.append("discord.stream_config")

        if patch.spotify is not None:
            sp = patch.spotify
            if sp.clear_credentials:
                clear_spotify_credentials()
                changed_sections.append("spotify.credentials_cleared")
            else:
                existing_sp = get_spotify_credentials() or {}
                eff_sp_id = (sp.client_id or "").strip() or str(existing_sp.get("client_id") or "").strip()
                has_sp_cred_update = bool(
                    (sp.client_id and sp.client_id.strip())
                    or (sp.client_secret and sp.client_secret.strip())
                    or (sp.redirect_uri and sp.redirect_uri.strip())
                )
                if has_sp_cred_update and eff_sp_id:
                    set_spotify_credentials(
                        client_id=eff_sp_id,
                        client_secret=sp.client_secret.strip() if (sp.client_secret and sp.client_secret.strip()) else None,
                        redirect_uri=sp.redirect_uri.strip() if (sp.redirect_uri and sp.redirect_uri.strip()) else None,
                    )
                    changed_sections.append("spotify.credentials")

        if patch.security is not None:
            sec = patch.security
            if sec.clear_unlock_pin:
                clear_unlock_pin()
                changed_sections.append("security.unlock_pin_cleared")
            elif sec.unlock_pin is not None:
                set_unlock_pin(sec.unlock_pin)
                changed_sections.append("security.unlock_pin")

        if changed_sections:
            self.audit_logger.log_event(
                event_type="PANEL_CONFIG_UPDATED",
                result_status="UPDATED",
                details={"sections": changed_sections},
            )

        if restart_needed and (self._is_running or self._waiting_for_tailscale or self._startup_error is not None):
            self.retry_start()

        return {
            "status": "OK",
            "updated_sections": changed_sections,
            "restarted_server": restart_needed,
            "config": self.get_safe_config(),
        }

    def authorize_discord(self) -> Dict[str, Any]:
        """
        Ejecuta el flujo de autorización RPC / OAuth2 de Discord usando las credenciales
        cifradas en DPAPI. Pensado para ejecutarse en hilo secundario (`asyncio.to_thread`)
        y nunca devolver tokens ni secretos.
        """
        if not self._discord_auth_lock.acquire(blocking=False):
            return {
                "ok": False,
                "authorized": False,
                "in_progress": True,
                "discord_running": is_discord_process_running(),
                "message": "Ya hay una autorización de Discord en curso. Acepta la solicitud en la ventana de Discord Desktop.",
            }
        try:
            creds = get_discord_rpc_credentials() or {}
            client_id = str(creds.get("client_id") or "").strip()
            client_secret = str(creds.get("client_secret") or "").strip()
            redirect_uri = str(creds.get("redirect_uri") or DISCORD_DEFAULT_REDIRECT_URI).strip()

            if not client_id or not client_secret:
                return {
                    "ok": False,
                    "authorized": False,
                    "discord_running": is_discord_process_running(),
                    "message": "Faltan Client ID o Client Secret de Discord. Guárdalos primero en la configuración y vuelve a intentarlo.",
                }

            if not is_discord_process_running():
                return {
                    "ok": False,
                    "authorized": False,
                    "discord_running": False,
                    "message": "Discord debe estar abierto en el PC para solicitar el permiso RPC. Abre Discord Desktop y vuelve a intentarlo.",
                }

            res = authorize_discord_rpc(
                client_id=client_id,
                client_secret=client_secret,
                redirect_uri=redirect_uri,
                timeout_seconds=45.0,
            )
            # Verificación real de persistencia en DPAPI antes de devolver ok: true
            if not has_discord_oauth_tokens():
                self.audit_logger.log_event(
                    event_type="DISCORD_OAUTH_AUTHORIZED",
                    result_status="FAILED",
                    details={"source": "local_web_panel", "reason": "token_not_persisted"},
                )
                return {
                    "ok": False,
                    "authorized": False,
                    "oauth_authorized": False,
                    "discord_running": is_discord_process_running(),
                    "message": (
                        "La autorización de Discord finalizó, pero el token OAuth2 no se persistió en DPAPI. "
                        "Revisa tus credenciales y vuelve a pulsar 'Autorizar / Conectar Discord'."
                    ),
                }

            # Recarga en caliente del cliente IPC usado por el servidor WebSocket (sin reiniciar Host)
            reloaded = reload_discord_rpc_client(prewarm=True)
            username = str((res or {}).get("username") or "Usuario")
            self.audit_logger.log_event(
                event_type="DISCORD_OAUTH_AUTHORIZED",
                result_status="AUTHORIZED",
                details={"source": "local_web_panel", "hot_reloaded": bool(reloaded)},
            )
            return {
                "ok": True,
                "authorized": True,
                "oauth_authorized": True,
                "hot_reloaded": bool(reloaded),
                "discord_running": True,
                "username": username,
                "message": (
                    f"Discord autorizado y conectado como {username}. "
                    "Tokens verificados en DPAPI y controlador recargado en vivo para el móvil."
                ),
            }
        except (DiscordRpcError, ValueError) as exc:
            safe_msg = redact_sensitive_text(str(exc))
            logger.warning("Autorización Discord RPC no completada: %s", safe_msg)
            self.audit_logger.log_event(
                event_type="DISCORD_OAUTH_AUTHORIZED",
                result_status="FAILED",
                details={"source": "local_web_panel", "reason": type(exc).__name__},
            )
            return {
                "ok": False,
                "authorized": False,
                "discord_running": is_discord_process_running(),
                "message": f"{safe_msg} Asegúrate de tener Discord abierto y aceptar el permiso en la ventana de Discord.",
            }
        except Exception as exc:
            logger.error("Error inesperado autorizando Discord RPC: %s", redact_sensitive_text(str(exc)))
            self.audit_logger.log_event(
                event_type="DISCORD_OAUTH_AUTHORIZED",
                result_status="ERROR",
                details={"source": "local_web_panel", "reason": type(exc).__name__},
            )
            return {
                "ok": False,
                "authorized": False,
                "discord_running": is_discord_process_running(),
                "message": "No se pudo completar la autorización de Discord RPC. Verifica que Discord esté abierto y tus credenciales.",
            }
        finally:
            self._discord_auth_lock.release()

    def authorize_spotify(self) -> Dict[str, Any]:
        """
        Ejecuta el flujo OAuth2 completo de Spotify usando las credenciales cifradas en DPAPI,
        abriendo el navegador oficial y esperando el callback en `127.0.0.1:8888/callback`
        sin bloquear el event loop de FastAPI ni exponer tokens.
        """
        if not self._spotify_auth_lock.acquire(blocking=False):
            return {
                "ok": False,
                "authorized": False,
                "in_progress": True,
                "message": "Ya hay una autorización OAuth2 de Spotify en curso. Completa el permiso en tu navegador.",
            }
        try:
            creds = get_spotify_credentials() or {}
            client_id = str(creds.get("client_id") or "").strip()
            client_secret = str(creds.get("client_secret") or "").strip()
            redirect_uri = str(creds.get("redirect_uri") or SPOTIFY_DEFAULT_REDIRECT_URI).strip()

            if not client_id or not client_secret:
                return {
                    "ok": False,
                    "authorized": False,
                    "message": "Faltan Client ID o Client Secret de Spotify. Guárdalos primero en la configuración y vuelve a intentarlo.",
                }

            res = authorize_spotify_oauth2(
                client_id=client_id,
                client_secret=client_secret,
                redirect_uri=redirect_uri,
                timeout_seconds=90.0,
                open_browser=True,
            )
            # Verificación real de persistencia en DPAPI antes de devolver ok: true
            if not has_spotify_oauth_tokens():
                self.audit_logger.log_event(
                    event_type="SPOTIFY_OAUTH_AUTHORIZED",
                    result_status="FAILED",
                    details={"source": "local_web_panel", "reason": "token_not_persisted"},
                )
                return {
                    "ok": False,
                    "authorized": False,
                    "oauth_authorized": False,
                    "message": (
                        "La autorización de Spotify finalizó, pero el token OAuth2 no se persistió en DPAPI. "
                        "Revisa tus credenciales y vuelve a pulsar 'Autorizar / Conectar Spotify'."
                    ),
                }

            # Recarga en caliente del controlador usado por el servidor WebSocket (sin reiniciar Host)
            reloaded = reload_spotify_controller()
            display_name = str((res or {}).get("display_name") or "Usuario Spotify")
            self.audit_logger.log_event(
                event_type="SPOTIFY_OAUTH_AUTHORIZED",
                result_status="AUTHORIZED",
                details={"source": "local_web_panel", "hot_reloaded": bool(reloaded)},
            )
            return {
                "ok": True,
                "authorized": True,
                "oauth_authorized": True,
                "hot_reloaded": bool(reloaded),
                "display_name": display_name,
                "message": (
                    f"Spotify autorizado y conectado como {display_name}. "
                    "Tokens verificados en DPAPI y controlador recargado en vivo para el móvil."
                ),
            }
        except (SpotifyControllerError, ValueError) as exc:
            safe_msg = redact_sensitive_text(str(exc))
            logger.warning("Autorización Spotify OAuth2 no completada: %s", safe_msg)
            self.audit_logger.log_event(
                event_type="SPOTIFY_OAUTH_AUTHORIZED",
                result_status="FAILED",
                details={"source": "local_web_panel", "reason": type(exc).__name__},
            )
            return {
                "ok": False,
                "authorized": False,
                "message": safe_msg,
            }
        except Exception as exc:
            logger.error("Error inesperado autorizando Spotify OAuth2: %s", redact_sensitive_text(str(exc)))
            self.audit_logger.log_event(
                event_type="SPOTIFY_OAUTH_AUTHORIZED",
                result_status="ERROR",
                details={"source": "local_web_panel", "reason": type(exc).__name__},
            )
            return {
                "ok": False,
                "authorized": False,
                "message": "No se pudo completar la autorización OAuth2 de Spotify. Verifica tus credenciales y el puerto local.",
            }
        finally:
            self._spotify_auth_lock.release()

    def set_restart_handler(self, handler: Optional[Callable[[], None]]) -> None:
        """Registra el callback de reinicio ordenado (cierre de `pystray`, panel web y `wss://`)."""
        with self._lock:
            self._restart_handler = handler

    def check_host_update(self) -> Dict[str, Any]:
        """
        Comprueba si existe una nueva versión del Host en GitHub sin bloquear el event loop
        ni modificar archivos locales.
        """
        detected_mode = detect_update_mode(self._repo_root)
        try:
            info = check_for_host_update(
                repo_root=self._repo_root,
                current_version=HOST_VERSION,
            )
            return {
                "ok": True,
                "current_version": str(info.get("current_version") or HOST_VERSION),
                "latest_version": str(info.get("latest_version") or HOST_VERSION),
                "update_available": bool(info.get("update_available", False)),
                "update_mode": str(info.get("update_mode") or detected_mode),
                "release_notes": str(info.get("release_notes") or ""),
                "message": redact_sensitive_text(str(info.get("message") or "Comprobación completada.")),
            }
        except (UpdateSecurityError, UpdateExecutionError) as exc:
            safe_msg = redact_sensitive_text(str(exc))
            logger.warning("Error comprobando actualizaciones del Host: %s", safe_msg)
            return {
                "ok": False,
                "current_version": HOST_VERSION,
                "latest_version": None,
                "update_available": False,
                "update_mode": detected_mode,
                "release_notes": "",
                "message": safe_msg,
            }
        except Exception as exc:
            safe_msg = redact_sensitive_text(str(exc))
            logger.error("Error inesperado comprobando actualizaciones del Host: %s", safe_msg)
            return {
                "ok": False,
                "current_version": HOST_VERSION,
                "latest_version": None,
                "update_available": False,
                "update_mode": detected_mode,
                "release_notes": "",
                "message": "No se pudo comprobar si hay actualizaciones disponibles en GitHub.",
            }

    def apply_host_update(self) -> Dict[str, Any]:
        """
        Aplica la actualización resiliente del Host protegida por `_update_lock` anti-concurrencia
        y auditoría HMAC-SHA256. Si existe un `restart_handler` registrado (p. ej. desde System Tray),
        programa un reinicio ordenado cerrando puertos antes de relanzar; si no, indica reinicio manual.
        """
        if not self._update_lock.acquire(blocking=False):
            return {
                "ok": False,
                "updated": False,
                "in_progress": True,
                "restart_required": False,
                "will_restart": False,
                "detail": "Ya hay una actualización del Host en curso.",
                "message": "Ya hay una actualización del Host en curso. Espera a que finalice.",
            }
        try:
            self.audit_logger.log_event(
                event_type="HOST_UPDATE_STARTED",
                result_status="STARTED",
                details={"source": "local_web_panel"},
            )
            res = perform_resilient_update(
                repo_root=self._repo_root,
                install_dependencies=True,
            )
            updated = bool((res or {}).get("updated", False))
            method = str((res or {}).get("method") or "unknown")
            update_mode = str((res or {}).get("update_mode") or detect_update_mode(self._repo_root))
            raw_msg = redact_sensitive_text(
                str((res or {}).get("message") or ("Host actualizado correctamente." if updated else "El Host ya está en la última versión."))
            )

            self.audit_logger.log_event(
                event_type="HOST_UPDATE_APPLIED",
                result_status="APPLIED" if updated else "UP_TO_DATE",
                details={"source": "local_web_panel", "method": method, "update_mode": update_mode, "updated": updated},
            )
            if updated:
                with self._lock:
                    restart_cb = self._restart_handler
                if restart_cb is not None:
                    try:
                        restart_cb()
                        return {
                            "ok": True,
                            "updated": True,
                            "in_progress": False,
                            "method": method,
                            "update_mode": update_mode,
                            "restart_required": False,
                            "will_restart": True,
                            "message": (
                                f"{raw_msg} SecureDeck Host cerrará sus servicios y se reiniciará "
                                "automáticamente en unos segundos."
                            ),
                        }
                    except Exception as restart_exc:
                        logger.warning("No se pudo programar el reinicio automático: %s", restart_exc)
                return {
                    "ok": True,
                    "updated": True,
                    "in_progress": False,
                    "method": method,
                    "update_mode": update_mode,
                    "restart_required": True,
                    "will_restart": False,
                    "message": (
                        f"{raw_msg} Reinicia SecureDeck Host manualmente desde la bandeja del sistema "
                        "para aplicar la nueva versión."
                    ),
                }
            return {
                "ok": True,
                "updated": False,
                "in_progress": False,
                "method": method,
                "update_mode": update_mode,
                "restart_required": False,
                "will_restart": False,
                "message": raw_msg,
            }
        except (UpdateSecurityError, UpdateExecutionError) as exc:
            safe_msg = redact_sensitive_text(str(exc))
            logger.error("Error aplicando actualización del Host: %s", safe_msg)
            self.audit_logger.log_event(
                event_type="HOST_UPDATE_FAILED",
                result_status="FAILED",
                details={"source": "local_web_panel", "reason": type(exc).__name__},
            )
            return {
                "ok": False,
                "updated": False,
                "in_progress": False,
                "restart_required": False,
                "will_restart": False,
                "message": f"Error al actualizar el Host: {safe_msg}",
            }
        except Exception as exc:
            safe_msg = redact_sensitive_text(str(exc))
            logger.error("Error inesperado aplicando actualización del Host: %s", safe_msg)
            self.audit_logger.log_event(
                event_type="HOST_UPDATE_FAILED",
                result_status="FAILED",
                details={"source": "local_web_panel", "reason": type(exc).__name__},
            )
            return {
                "ok": False,
                "updated": False,
                "in_progress": False,
                "restart_required": False,
                "will_restart": False,
                "message": "No se pudo completar la actualización del Host. Revisa los logs de auditoría.",
            }
        finally:
            self._update_lock.release()

    def get_audit_logs(self, limit: int = 100) -> Dict[str, Any]:
        """Devuelve las últimas `limit` líneas redactadas del archivo de auditoría."""
        capped = max(1, min(200, int(limit)))
        log_path = self.audit_logger.log_path
        lines: List[Dict[str, Any]] = []

        if log_path.exists():
            try:
                tail: deque[str] = deque(maxlen=capped)
                with open(log_path, "r", encoding="utf-8", errors="replace") as fh:
                    for raw_line in fh:
                        stripped = raw_line.strip()
                        if stripped:
                            tail.append(stripped)

                for raw in tail:
                    safe_raw = redact_sensitive_text(raw)
                    try:
                        parsed = json.loads(safe_raw)
                        if isinstance(parsed, dict):
                            lines.append(
                                {
                                    "timestamp_utc": parsed.get("timestamp_utc"),
                                    "event_type": str(parsed.get("event_type", "EVENT")),
                                    "result_status": str(parsed.get("result_status", "")),
                                    "client_ip": parsed.get("client_ip"),
                                    "command_id": parsed.get("command_id"),
                                    "device_id_prefix": (
                                        str(parsed["device_id"])[:12]
                                        if parsed.get("device_id")
                                        else None
                                    ),
                                    "raw": safe_raw,
                                }
                            )
                            continue
                    except json.JSONDecodeError:
                        logger.debug("Línea de auditoría no JSON devuelta como texto plano redactado.")
                    lines.append({"event_type": "LOG", "result_status": "", "raw": safe_raw})
            except OSError as exc:
                logger.warning("No se pudo leer el archivo de auditoría: %s", exc)

        return {
            "lines": lines,
            "count": len(lines),
            "log_file": log_path.name,
        }


# ==========================================
# Factoría FastAPI del Panel Web Local (127.0.0.1)
# ==========================================

def create_web_panel_app(
    controller: HostServerController,
    *,
    bound_port: int = DEFAULT_WEB_PANEL_PORT,
    session_token: Optional[str] = None,
    cookie_secret: Optional[str] = None,
) -> FastAPI:
    """
    Crea la aplicación FastAPI del Panel Web Local con hardening Zero-Trust:
    - Validación estricta de cabecera `Host` (`127.0.0.1:<port>` o `localhost:<port>`).
    - Validación de `Origin` en peticiones mutadoras contra CSRF.
    - Sesión autenticada por token efímero -> cookie `HttpOnly; SameSite=Strict`.
    - Cabeceras de seguridad CSP estricta, `X-Frame-Options: DENY` y `Cache-Control: no-store`.
    """
    bootstrap_token = session_token or secrets.token_urlsafe(32)
    cookie_token = cookie_secret or secrets.token_urlsafe(32)
    allowed_hosts = frozenset({
        f"127.0.0.1:{bound_port}",
        f"localhost:{bound_port}",
    })
    allowed_origins = frozenset({
        f"http://127.0.0.1:{bound_port}",
        f"http://localhost:{bound_port}",
    })

    app = FastAPI(
        title="SecureDeck Local Web Panel",
        docs_url=None,
        redoc_url=None,
        openapi_url=None,
    )
    app.state.controller = controller
    app.state.bound_port = bound_port
    app.state.bootstrap_token = bootstrap_token
    app.state.cookie_token = cookie_token

    def _has_valid_session_cookie(request: Request) -> bool:
        cookie_val = request.cookies.get(SESSION_COOKIE_NAME)
        if not cookie_val:
            return False
        return hmac.compare_digest(cookie_val.encode("utf-8"), cookie_token.encode("utf-8"))

    def _require_authenticated_session(request: Request) -> None:
        if not _has_valid_session_cookie(request):
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Sesión no autenticada. Abre el panel desde SecureDeck Host.",
            )

    @app.middleware("http")
    async def loopback_zero_trust_middleware(request: Request, call_next):
        # 1. Solo aceptar clientes loopback (127.0.0.1 / ::1 / testclient)
        client_host = request.client.host if request.client else ""
        if client_host not in ("127.0.0.1", "::1", "testclient"):
            return JSONResponse(
                status_code=status.HTTP_403_FORBIDDEN,
                content={"error": "Forbidden", "detail": "Acceso permitido únicamente desde 127.0.0.1."},
            )

        # 2. Protección estricta contra DNS Rebinding: cabecera Host debe coincidir exactamente
        host_header = (request.headers.get("host") or "").strip().lower()
        if host_header not in allowed_hosts:
            return JSONResponse(
                status_code=status.HTTP_403_FORBIDDEN,
                content={"error": "Forbidden Host", "detail": "Cabecera Host no autorizada."},
            )

        # 2b. Protección anti-DoS de cuerpo HTTP (> 64 KB)
        content_length = request.headers.get("content-length")
        if content_length:
            try:
                if int(content_length) > MAX_PANEL_BODY_SIZE:
                    return JSONResponse(
                        status_code=getattr(status, "HTTP_413_CONTENT_TOO_LARGE", 413),
                        content={"error": "Payload Too Large", "detail": "Cuerpo de petición excede el límite de 64 KB."},
                    )
            except ValueError:
                return JSONResponse(
                    status_code=status.HTTP_400_BAD_REQUEST,
                    content={"error": "Bad Request", "detail": "Cabecera Content-Length inválida."},
                )

        # 3. Protección anti-CSRF estricta en peticiones mutadoras (Origin, Sec-Fetch-Site y Referer)
        if request.method.upper() in ("POST", "PUT", "PATCH", "DELETE"):
            sec_fetch_site = (request.headers.get("sec-fetch-site") or "").strip().lower()
            if sec_fetch_site == "cross-site":
                return JSONResponse(
                    status_code=status.HTTP_403_FORBIDDEN,
                    content={"error": "Forbidden Origin", "detail": "Petición cross-site bloqueada."},
                )
            origin = (request.headers.get("origin") or "").strip().lower()
            if origin and origin not in allowed_origins:
                return JSONResponse(
                    status_code=status.HTTP_403_FORBIDDEN,
                    content={"error": "Forbidden Origin", "detail": "Origen no autorizado."},
                )
            if not origin:
                referer = (request.headers.get("referer") or "").strip()
                if referer:
                    parsed_ref = urlparse(referer)
                    ref_origin = f"{parsed_ref.scheme.lower()}://{parsed_ref.netloc.lower()}"
                    if ref_origin not in allowed_origins:
                        return JSONResponse(
                            status_code=status.HTTP_403_FORBIDDEN,
                            content={"error": "Forbidden Referer", "detail": "Referer no autorizado."},
                        )

        response = await call_next(request)
        response.headers["Content-Security-Policy"] = _CSP_HEADER
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["X-Frame-Options"] = "DENY"
        response.headers["Referrer-Policy"] = "no-referrer"
        response.headers["Cache-Control"] = "no-store"
        return response

    @app.get("/", response_class=HTMLResponse)
    async def panel_root(request: Request, token: Optional[str] = None):
        # Flujo de arranque autenticado: valida ?token=..., emite cookie HttpOnly; SameSite=Strict y limpia URL
        if token is not None:
            if hmac.compare_digest(token.encode("utf-8"), bootstrap_token.encode("utf-8")):
                redirect = RedirectResponse(url="/", status_code=status.HTTP_302_FOUND)
                redirect.set_cookie(
                    key=SESSION_COOKIE_NAME,
                    value=cookie_token,
                    httponly=True,
                    samesite="strict",
                    secure=False,
                    path="/",
                )
                return redirect
            return HTMLResponse(
                status_code=status.HTTP_403_FORBIDDEN,
                content=(
                    "<!doctype html><html lang='es'><head><meta charset='utf-8'>"
                    "<title>Token inválido</title></head><body><h2>Token inválido</h2>"
                    "<p>Abre el Panel Web desde el icono de SecureDeck en la bandeja del sistema.</p>"
                    "</body></html>"
                ),
            )

        if not _has_valid_session_cookie(request):
            return HTMLResponse(
                status_code=status.HTTP_401_UNAUTHORIZED,
                content=(
                    "<!doctype html><html lang='es'><head><meta charset='utf-8'>"
                    "<title>Sesión requerida</title></head><body><h2>Sesión requerida</h2>"
                    "<p>Abre el Panel Web desde el icono de SecureDeck en la bandeja del sistema.</p>"
                    "</body></html>"
                ),
            )

        index_file = WEB_ASSETS_DIR / "index.html"
        if not index_file.is_file():
            raise HTTPException(status_code=status.HTTP_500_INTERNAL_SERVER_ERROR, detail="Recursos web no encontrados.")
        return FileResponse(index_file, media_type="text/html; charset=utf-8")

    @app.get("/static/{filename}")
    async def panel_static(filename: str, _auth: None = Depends(_require_authenticated_session)):
        if filename not in ALLOWED_STATIC_FILES:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Recurso no encontrado.")
        target = WEB_ASSETS_DIR / filename
        if not target.is_file():
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Recurso no encontrado.")
        media_type = "text/css; charset=utf-8" if filename.endswith(".css") else "application/javascript; charset=utf-8"
        return FileResponse(target, media_type=media_type)

    @app.get("/api/status")
    async def api_status(_auth: None = Depends(_require_authenticated_session)):
        return controller.get_status()

    @app.post("/api/server/retry")
    async def api_server_retry(_auth: None = Depends(_require_authenticated_session)):
        return controller.retry_start()

    @app.post("/api/pairing/qr")
    async def api_pairing_qr(
        body: Optional[PairingQrRequest] = None,
        _auth: None = Depends(_require_authenticated_session),
    ):
        ttl = body.ttl_seconds if body is not None else 300
        try:
            return controller.generate_pairing_qr(ttl_seconds=ttl)
        except TailscaleUnavailableError as exc:
            raise HTTPException(status_code=status.HTTP_503_SERVICE_UNAVAILABLE, detail=str(exc))
        except Exception as exc:
            logger.error("Error generando QR de emparejamiento: %s", exc)
            raise HTTPException(status_code=status.HTTP_500_INTERNAL_SERVER_ERROR, detail="No se pudo generar el QR.")

    @app.get("/api/devices")
    async def api_devices_list(_auth: None = Depends(_require_authenticated_session)):
        devices = controller.list_devices()
        return {"devices": devices, "count": len(devices)}

    @app.delete("/api/devices/{device_id}")
    async def api_devices_revoke(
        device_id: str,
        _auth: None = Depends(_require_authenticated_session),
    ):
        try:
            revoked = controller.revoke_device(device_id)
        except ValueError as exc:
            raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail=str(exc))
        if not revoked:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Dispositivo no encontrado.")
        return {"status": "REVOKED", "device_id": device_id.strip().lower()}

    @app.get("/api/config")
    async def api_config_get(_auth: None = Depends(_require_authenticated_session)):
        return controller.get_safe_config()

    @app.post("/api/config")
    async def api_config_update(
        body: PanelConfigUpdateRequest,
        _auth: None = Depends(_require_authenticated_session),
    ):
        try:
            return controller.update_config(body)
        except ValueError as exc:
            raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail=str(exc))
        except Exception as exc:
            logger.error("Error actualizando configuración desde panel web: %s", exc)
            raise HTTPException(
                status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
                detail="No se pudo guardar la configuración.",
            )

    @app.post("/api/discord/authorize")
    async def api_discord_authorize(_auth: None = Depends(_require_authenticated_session)):
        return await asyncio.to_thread(controller.authorize_discord)

    @app.post("/api/spotify/authorize")
    async def api_spotify_authorize(_auth: None = Depends(_require_authenticated_session)):
        return await asyncio.to_thread(controller.authorize_spotify)

    @app.get("/api/update/check")
    async def api_update_check(_auth: None = Depends(_require_authenticated_session)):
        return await asyncio.to_thread(controller.check_host_update)

    @app.post("/api/update/apply")
    async def api_update_apply(_auth: None = Depends(_require_authenticated_session)):
        result = await asyncio.to_thread(controller.apply_host_update)
        if result.get("in_progress"):
            return JSONResponse(status_code=status.HTTP_409_CONFLICT, content=result)
        return result

    @app.get("/api/logs")
    async def api_logs(
        limit: int = 100,
        _auth: None = Depends(_require_authenticated_session),
    ):
        return controller.get_audit_logs(limit=limit)

    return app


class LocalWebPanelServer:
    """Servidor HTTP dedicado exclusivamente a `127.0.0.1` en un hilo en segundo plano."""

    def __init__(
        self,
        controller: HostServerController,
        *,
        preferred_port: int = DEFAULT_WEB_PANEL_PORT,
    ) -> None:
        self.controller = controller
        self.host = "127.0.0.1"
        self.port = pick_available_loopback_port(preferred_port)
        self.bootstrap_token = secrets.token_urlsafe(32)
        self.cookie_secret = secrets.token_urlsafe(32)
        self.app = create_web_panel_app(
            controller=controller,
            bound_port=self.port,
            session_token=self.bootstrap_token,
            cookie_secret=self.cookie_secret,
        )
        self._uvicorn_server: Optional[uvicorn.Server] = None
        self._thread: Optional[threading.Thread] = None

    @property
    def base_url(self) -> str:
        return f"http://{self.host}:{self.port}"

    @property
    def authenticated_url(self) -> str:
        query = urlencode({"token": self.bootstrap_token})
        return f"{self.base_url}/?{query}"

    def start(self) -> None:
        """Arranca Uvicorn estrictamente en `127.0.0.1:<port>` en un hilo daemon."""
        if self._thread is not None and self._thread.is_alive():
            return

        cfg = uvicorn.Config(
            app=self.app,
            host=self.host,
            port=self.port,
            log_level="warning",
        )
        server = uvicorn.Server(cfg)
        self._uvicorn_server = server

        def _serve() -> None:
            try:
                server.run()
            except Exception as exc:
                logger.error("Error en servidor del Panel Web Local: %s", exc)

        self._thread = threading.Thread(
            target=_serve,
            name="SecureDeck-WebPanel-127.0.0.1",
            daemon=True,
        )
        self._thread.start()
        self._wait_until_listening(timeout=3.0)
        logger.info("Panel Web Local Zero-Trust activo en %s", self.base_url)

    def _wait_until_listening(self, timeout: float = 3.0) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            try:
                sock.settimeout(0.15)
                if sock.connect_ex((self.host, self.port)) == 0:
                    return
            except OSError:
                logger.debug("Esperando apertura de puerto local del panel web...")
            finally:
                try:
                    sock.close()
                except OSError:
                    logger.debug("Error cerrando socket de espera del panel web.")
            time.sleep(0.05)

    def stop(self) -> None:
        """Detiene el servidor del Panel Web Local limpiamente."""
        srv = self._uvicorn_server
        thread = self._thread
        self._uvicorn_server = None
        self._thread = None
        if srv is not None:
            srv.should_exit = True
        if thread is not None and thread.is_alive() and thread is not threading.current_thread():
            thread.join(timeout=2.5)
