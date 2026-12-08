"""
Servidor asíncrono WebSocket y HTTP para RemoteControler Host.
Endurecido bajo arquitectura Zero-Trust:
- Restringido a la interfaz de Tailscale (100.64.0.0/10) o loopback en modo dev.
- Anti-CSWSH (Cross-Site WebSocket Hijacking - CWE-306): rechazo de cabeceras Origin de navegadores.
- Revalidación continua por trama y cierre inmediato (1008 Policy Violation) ante revocación en caliente.
- Límite de tamaño de payload (64 KB en WS y HTTP) y límite de clientes concurrentes contra DoS (CWE-400).
- Respuestas de error estandarizadas sin fuga de stack traces ni rutas del sistema (CWE-209).
"""

import asyncio
from contextlib import asynccontextmanager
import json
import logging
from pathlib import Path
from typing import Dict, Optional, Set, Tuple
from fastapi import FastAPI, WebSocket, WebSocketDisconnect, HTTPException, Request, status
from fastapi.responses import JSONResponse
from pydantic import BaseModel, ConfigDict, Field

from host.transport.network_utils import (
    StartupDiagnostic,
    StartupErrorKind,
    TailscaleUnavailableError,
    check_port_available,
    classify_startup_error,
    is_allowed_source_ip,
    resolve_server_bind_ip,
)
from host.core.security.tls_pinning import collect_host_san_ips
from host.engine.contracts.commands import CommandCatalog
from host.engine.contracts.envelope import SignedEnvelope
from host.engine.dispatcher import CommandDispatcher, ExecutionResult, ExecutionStatus
from host.engine.handlers.windows_notifications import (
    DEFAULT_POLL_INTERVAL_SECONDS,
    WindowsNotification,
    WindowsNotificationWatcher,
)
from host.core.storage.device_store import TrustedDeviceStore
from host.core.storage.pairing import PairingManager
from host.core.security.rate_limiter import RateLimiter
from host.core.audit.logger import AuditLogger, install_log_redaction_filter

install_log_redaction_filter()
logger = logging.getLogger("RemoteControler.Server")

MAX_WS_MESSAGE_SIZE = 65536     # Límite máximo de trama WebSocket (64 KB) contra DoS por memoria
MAX_HTTP_BODY_SIZE = 65536      # Límite máximo de cuerpo HTTP (64 KB) contra Payload Bomb (CWE-400)
MAX_CONCURRENT_WS_CLIENTS = 10  # Límite máximo de conexiones WebSocket simultáneas
WS_IDLE_TIMEOUT_SECONDS = 120.0 # Timeout de inactividad de socket


class PairRequestBody(BaseModel):
    """Cuerpo de la petición HTTP para emparejar un nuevo dispositivo."""
    model_config = ConfigDict(extra="forbid")

    pairing_token: str = Field(..., min_length=1, max_length=256, description="Token de desafío de un solo uso escaneado del QR")
    client_public_key_hex: str = Field(..., min_length=64, max_length=64, description="Clave pública Ed25519 del cliente (64 caracteres hex)")
    client_device_id: str = Field(..., min_length=64, max_length=64, description="Huella SHA-256 de la clave pública del cliente")
    label: str = Field(..., min_length=1, max_length=64, description="Etiqueta identificativa del dispositivo móvil")


def _is_unauthorized_browser_origin(origin: str | None) -> bool:
    """
    Detecta cabeceras Origin enviadas por navegadores web para prevenir
    Cross-Site WebSocket Hijacking (CSWSH - CWE-306) y CSRF local.
    """
    if not origin:
        return False
    cleaned = origin.strip().lower()
    if cleaned in ("null", "file://") or cleaned.startswith(("http://", "https://", "ws://", "wss://", "chrome-extension://", "moz-extension://")):
        return True
    return True


def prepare_tls_server_startup(
    device_store: TrustedDeviceStore,
    port: int = 8443,
    dev_mode: bool = False,
    explicit_bind_ip: Optional[str] = None,
) -> Tuple[str, Path, Path, str]:
    """
    Prepara de forma atómica y validada todos los prerequisitos de arranque del servidor wss://:
    1. Resuelve y valida la IP de enlace Zero-Trust (Tailscale 100.x.x.x o 127.0.0.1 en dev_mode).
    2. Comprueba que el puerto configurado no esté ocupado por otra instancia (WinError 10048 / EADDRINUSE).
    3. Valida/auto-recupera el certificado X.509 y la clave privada DPAPI verificando SSLContext.load_cert_chain.
    Retorna (bind_ip, cert_path, runtime_key_path, tls_fingerprint).
    """
    bind_ip = resolve_server_bind_ip(dev_mode=dev_mode, explicit_bind_ip=explicit_bind_ip)
    port_free, port_err = check_port_available(bind_ip, port)
    if not port_free and port_err is not None:
        raise port_err

    cert_path, key_path, tls_fp = device_store.prepare_tls_server_files(
        san_ips=collect_host_san_ips([bind_ip])
    )
    return bind_ip, cert_path, key_path, tls_fp


def create_app(
    dispatcher: CommandDispatcher,
    device_store: TrustedDeviceStore,
    pairing_manager: PairingManager,
    rate_limiter: RateLimiter,
    audit_logger: AuditLogger,
    allow_loopback: bool = False,
    max_concurrent_ws: int = MAX_CONCURRENT_WS_CLIENTS,
    ws_idle_timeout: float = WS_IDLE_TIMEOUT_SECONDS,
    notification_watcher: Optional[WindowsNotificationWatcher] = None,
    enable_notifications_push: bool = True,
    notification_poll_interval: float = DEFAULT_POLL_INTERVAL_SECONDS,
) -> FastAPI:
    """
    Factoría de la aplicación FastAPI / Starlette con hardening Zero-Trust.
    """
    active_websockets: Set[WebSocket] = set()
    device_websockets: Dict[str, Set[WebSocket]] = {}
    ws_send_locks: Dict[WebSocket, asyncio.Lock] = {}
    revoked_device_ids: Set[str] = set()

    watcher = notification_watcher or WindowsNotificationWatcher(
        poll_interval=notification_poll_interval,
    )

    async def _safe_ws_send_text(websocket: WebSocket, payload_text: str, timeout: float = 3.0) -> bool:
        lock = ws_send_locks.setdefault(websocket, asyncio.Lock())
        async with lock:
            try:
                await asyncio.wait_for(websocket.send_text(payload_text), timeout=timeout)
                return True
            except Exception:
                return False

    async def broadcast_pc_notification(notification: WindowsNotification) -> int:
        """
        Envía una notificación del PC como evento push autenticado (`type: "PC_NOTIFICATION"`)
        únicamente a clientes WebSocket cuya identidad Ed25519 siga siendo de confianza.
        No bloquea el event loop y jamás escribe el contenido de la notificación en logs.
        """
        targets: list[Tuple[str, WebSocket]] = []
        for dev_id, sockets in list(device_websockets.items()):
            if not sockets or dev_id in revoked_device_ids:
                continue
            if not device_store.is_device_trusted(dev_id):
                continue
            for ws in list(sockets):
                targets.append((dev_id, ws))

        if not targets:
            return 0

        payload_text = json.dumps(notification.to_push_event(), ensure_ascii=False)
        results = await asyncio.gather(
            *(_safe_ws_send_text(ws, payload_text, timeout=2.0) for _, ws in targets),
            return_exceptions=True,
        )
        return sum(1 for ok in results if ok is True)

    async def _notification_polling_loop() -> None:
        try:
            await asyncio.to_thread(watcher.initialize_baseline)
            while True:
                await asyncio.sleep(watcher.poll_interval)
                try:
                    new_items = await asyncio.to_thread(watcher.poll_new_notifications)
                except Exception as exc:
                    logger.debug("Error no crítico sondeando notificaciones de Windows: %s", type(exc).__name__)
                    continue
                if not new_items or not device_websockets:
                    continue
                for notif in new_items:
                    await broadcast_pc_notification(notif)
        except asyncio.CancelledError:
            raise

    @asynccontextmanager
    async def lifespan(_app: FastAPI):
        poll_task: Optional[asyncio.Task] = None
        if enable_notifications_push:
            poll_task = asyncio.create_task(_notification_polling_loop())
        try:
            yield
        finally:
            if poll_task is not None:
                poll_task.cancel()
                try:
                    await poll_task
                except asyncio.CancelledError:
                    logger.debug("Tarea de sondeo de notificaciones detenida limpiamente.")

    app = FastAPI(
        title="RemoteControler Daemon",
        docs_url=None,
        redoc_url=None,
        openapi_url=None,
        lifespan=lifespan,
    )
    app.state.notification_watcher = watcher
    app.state.broadcast_pc_notification = broadcast_pc_notification

    def _on_device_revoked(revoked_id: str) -> None:
        revoked_device_ids.add(revoked_id)
        sockets = list(device_websockets.get(revoked_id, set()))
        for ws in sockets:
            try:
                loop = asyncio.get_running_loop()
                loop.create_task(ws.close(code=status.WS_1008_POLICY_VIOLATION))
            except RuntimeError as loop_err:
                logger.debug("Sin event loop activo al cerrar WebSocket revocado: %s", loop_err)

    device_store.register_revocation_callback(_on_device_revoked)

    # Rate Limiter específico para streaming continuo (60 FPS pantalla + audio 20ms solo dispositivos autorizados)
    stream_rate_limiter = RateLimiter(
        max_rate_per_second=180.0,
        bucket_capacity=220.0,
        max_failures=rate_limiter.max_failures,
        base_ban_duration_seconds=rate_limiter.base_ban_duration,
    )

    # Cuota dedicada más holgada exclusivamente para eventos de puntero/scroll del Touchpad (~100-120 Hz + ráfagas)
    # manteniendo intacta la verificación criptográfica Ed25519/Anti-Replay y los límites estrictos del resto.
    pointer_rate_limiter = RateLimiter(
        max_rate_per_second=320.0,
        bucket_capacity=500.0,
        max_failures=rate_limiter.max_failures,
        base_ban_duration_seconds=rate_limiter.base_ban_duration,
    )

    POINTER_INPUT_COMMANDS = frozenset({
        CommandCatalog.MOUSE_MOVE_RELATIVE,
        CommandCatalog.MOUSE_SCROLL,
    })

    HIGH_FREQ_STREAM_COMMANDS = frozenset({
        CommandCatalog.MIC_AUDIO_CHUNK,
        CommandCatalog.MOUSE_MOVE_RELATIVE,
        CommandCatalog.MOUSE_SCROLL,
        CommandCatalog.AUDIO_SESSION_SET_VOLUME,
        CommandCatalog.SCREEN_FRAME,
        CommandCatalog.CAMERA_FRAME,
    })

    # Comandos de entrada continua fire-and-forget que no requieren respuesta WS en éxito
    FIRE_AND_FORGET_COMMANDS = frozenset({
        CommandCatalog.MOUSE_MOVE_RELATIVE,
        CommandCatalog.MOUSE_SCROLL,
    })

    # Solo los fallos criptográficos/de seguridad acumulan strikes hacia ban IP/dispositivo;
    # un error transitorio de ejecución Win32 (ej. ventana UAC) jamás debe banear ni desconectar el Touchpad.
    SECURITY_FAILURE_CODES = frozenset({
        "UNTRUSTED_DEVICE",
        "INVALID_SIGNATURE",
        "REPLAY_ATTACK",
        "REPLAY_DETECTED",
        "CLOCK_SKEW",
        "MALFORMED_PAYLOAD",
        "INVALID_PAYLOAD",
        "INVALID_ENVELOPE",
    })

    @app.middleware("http")
    async def zero_trust_http_middleware(request: Request, call_next):
        # 1. Mitigación CWE-400: rechazar cuerpos HTTP excesivos (> 64 KB)
        content_length = request.headers.get("content-length")
        if content_length:
            try:
                if int(content_length) > MAX_HTTP_BODY_SIZE:
                    return JSONResponse(
                        status_code=getattr(status, "HTTP_413_CONTENT_TOO_LARGE", 413),
                        content={"error": "Payload Too Large", "detail": "El cuerpo de la petición excede el límite de 64 KB."},
                    )
            except ValueError:
                return JSONResponse(
                    status_code=status.HTTP_400_BAD_REQUEST,
                    content={"error": "Bad Request", "detail": "Cabecera Content-Length inválida."},
                )

        # 2. Mitigación CWE-306: rechazar peticiones cross-origin desde navegadores hacia endpoints sensibles
        origin = request.headers.get("origin")
        if origin and _is_unauthorized_browser_origin(origin):
            return JSONResponse(
                status_code=status.HTTP_403_FORBIDDEN,
                content={"error": "Forbidden Origin", "detail": "Origen de navegador no autorizado."},
            )

        try:
            response = await call_next(request)
            response.headers["X-Content-Type-Options"] = "nosniff"
            response.headers["X-Frame-Options"] = "DENY"
            response.headers["Cache-Control"] = "no-store"
            if request.url.scheme == "https":
                response.headers["Strict-Transport-Security"] = "max-age=31536000"
            return response
        except Exception as exc:
            # Mitigación CWE-209: jamás filtrar stack traces ni rutas locales al cliente
            logger.error("Excepción no controlada en servidor HTTP: %s", exc)
            return JSONResponse(
                status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
                content={"error": "Internal Server Error", "detail": "Error interno del servidor."},
            )

    @app.get("/health")
    async def health_check(request: Request):
        client_ip = request.client.host if request.client else "UNKNOWN"
        if not is_allowed_source_ip(client_ip, allow_loopback=allow_loopback):
            raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="Acceso denegado a nivel de red.")
        return {
            "status": "OK",
            "service": "RemoteControler Host",
            "tls": request.url.scheme == "https",
        }

    @app.post("/pair")
    async def pair_device(body: PairRequestBody, request: Request):
        """
        Canjea un token de emparejamiento efímero para registrar la clave pública del móvil.
        Protegido contra fuerza bruta (Exponential Backoff + rotación QR), timing attacks y DoS.
        """
        client_ip = request.client.host if request.client else "UNKNOWN"
        logger.info(
            "Recibida petición POST /pair desde %s para dispositivo '%s' (Device ID: %s...)",
            client_ip, body.label, body.client_device_id[:12]
        )

        if not is_allowed_source_ip(client_ip, allow_loopback=allow_loopback):
            logger.warning(
                "Petición POST /pair rechazada: IP de origen '%s' fuera del rango permitido Tailscale (100.64.0.0/10).",
                client_ip
            )
            audit_logger.log_event(
                event_type="PAIR_ATTEMPT",
                result_status="NETWORK_FORBIDDEN",
                client_ip=client_ip
            )
            raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="Acceso de red no autorizado.")

        # Rate limiter check por IP y por device_id (bloqueo con Exponential Backoff)
        is_banned, remaining = rate_limiter.is_banned(client_ip)
        if is_banned:
            logger.warning("Petición POST /pair rechazada: IP %s bloqueada tras fallos reiterados (restan %.1fs)", client_ip, remaining)
            raise HTTPException(
                status_code=status.HTTP_429_TOO_MANY_REQUESTS,
                detail=f"IP temporalmente bloqueada tras fallos reiterados ({int(remaining)}s restantes)."
            )

        is_dev_banned, dev_rem = rate_limiter.is_banned(body.client_device_id)
        if is_dev_banned:
            raise HTTPException(
                status_code=status.HTTP_429_TOO_MANY_REQUESTS,
                detail=f"Dispositivo temporalmente bloqueado tras fallos reiterados ({int(dev_rem)}s restantes)."
            )

        if not rate_limiter.check_rate_limit(client_ip):
            logger.warning("Petición POST /pair rechazada: Rate limit excedido para IP %s", client_ip)
            raise HTTPException(status_code=status.HTTP_429_TOO_MANY_REQUESTS, detail="Tasa de peticiones excedida.")

        # Verificar y consumir token de un solo uso (con hmac.compare_digest en tiempo constante)
        is_token_valid = pairing_manager.verify_and_consume_token(body.pairing_token)
        if not is_token_valid:
            reason = pairing_manager.last_rejection_reason or "Token de emparejamiento inválido o expirado"
            logger.warning(
                "Petición POST /pair RECHAZADA para IP %s ('%s'): %s",
                client_ip, body.label, reason
            )
            rate_limiter.record_failure(client_ip)
            rate_limiter.record_failure(body.client_device_id)
            audit_logger.log_event(
                event_type="PAIR_ATTEMPT",
                result_status="INVALID_OR_EXPIRED_TOKEN",
                client_ip=client_ip,
                details={"reason": reason}
            )
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Token de emparejamiento inválido o expirado."
            )

        try:
            raw_pub_bytes = bytes.fromhex(body.client_public_key_hex)
            device_store.register_device(
                device_id=body.client_device_id,
                public_key_bytes=raw_pub_bytes,
                label=body.label
            )
            revoked_device_ids.discard(body.client_device_id)
            rate_limiter.record_success(client_ip)
            rate_limiter.record_success(body.client_device_id)
            logger.info(
                "¡ÉXITO! Dispositivo '%s' (%s) registrado y emparejado correctamente desde %s",
                body.label, body.client_device_id[:12], client_ip
            )
            audit_logger.log_event(
                event_type="PAIR_SUCCESS",
                result_status="REGISTERED",
                device_id=body.client_device_id,
                client_ip=client_ip,
                details={"label": body.label}
            )
            return {
                "status": "SUCCESS",
                "message": "Dispositivo emparejado y registrado exitosamente.",
                "host_device_id": device_store.get_host_device_id(),
                "cert_fingerprint": device_store.get_host_cert_fingerprint(),
            }
        except Exception as e:
            logger.error("Error al registrar dispositivo '%s': %s", body.label, e)
            raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="Datos de dispositivo inválidos.")

    @app.websocket("/ws/control")
    async def websocket_control_endpoint(websocket: WebSocket):
        """
        Canal de comunicación bidireccional en tiempo real para despacho de comandos.
        """
        client_ip = websocket.client.host if websocket.client else "UNKNOWN"

        # 1. Mitigación CSWSH (CWE-306): rechazar conexiones con cabecera Origin de navegador no autorizado
        origin = websocket.headers.get("origin")
        if origin and _is_unauthorized_browser_origin(origin):
            logger.warning("Conexión WebSocket rechazada por cabecera Origin no autorizada (%s) desde %s", origin, client_ip)
            audit_logger.log_event(
                event_type="WS_CONNECTION_REJECTED",
                result_status="CSWSH_ORIGIN_REJECTED",
                client_ip=client_ip,
                details={"origin": origin}
            )
            await websocket.close(code=status.WS_1008_POLICY_VIOLATION)
            return

        # 2. Filtro de IP a nivel de transporte (Zero-Trust)
        if not is_allowed_source_ip(client_ip, allow_loopback=allow_loopback):
            logger.warning("Conexión WebSocket rechazada desde IP no autorizada: %s", client_ip)
            audit_logger.log_event(
                event_type="WS_CONNECTION_REJECTED",
                result_status="IP_NOT_ALLOWED",
                client_ip=client_ip
            )
            await websocket.close(code=status.WS_1008_POLICY_VIOLATION)
            return

        # 3. Comprobar si la IP del cliente está en lista de castigo (Banned)
        is_banned, remaining = rate_limiter.is_banned(client_ip)
        if is_banned:
            logger.warning("Conexión WebSocket rechazada por IP suspendida: %s (restan %.1fs)", client_ip, remaining)
            audit_logger.log_event(
                event_type="WS_CONNECTION_REJECTED",
                result_status="IP_BANNED",
                client_ip=client_ip
            )
            await websocket.close(code=status.WS_1008_POLICY_VIOLATION)
            return

        # 4. Límite de clientes concurrentes contra agotamiento de hilos/descriptores (CWE-400)
        if len(active_websockets) >= max_concurrent_ws:
            logger.warning("Conexión WebSocket rechazada: límite de clientes simultáneos (%d) alcanzado", max_concurrent_ws)
            await websocket.close(code=status.WS_1013_TRY_AGAIN_LATER)
            return

        await websocket.accept()
        active_websockets.add(websocket)
        ws_send_locks[websocket] = asyncio.Lock()
        authenticated_device_id: str | None = None
        logger.info("Conexión WebSocket establecida desde: %s", client_ip)

        try:
            while True:
                try:
                    raw_text = await asyncio.wait_for(websocket.receive_text(), timeout=ws_idle_timeout)
                except asyncio.TimeoutError:
                    logger.info("Cerrando WebSocket inactivo desde %s tras %.0fs", client_ip, ws_idle_timeout)
                    await websocket.close(code=status.WS_1000_NORMAL_CLOSURE)
                    return

                # A. Protección Anti-DoS: Rechazo inmediato de mensajes de tamaño excesivo (>64 KB)
                if len(raw_text) > MAX_WS_MESSAGE_SIZE:
                    logger.warning(
                        "Mensaje WebSocket rechazado por exceder el tamaño máximo permitido (%d bytes) desde %s",
                        len(raw_text), client_ip
                    )
                    rate_limiter.record_failure(client_ip)
                    audit_logger.log_event(
                        event_type="PAYLOAD_OVERSIZE",
                        result_status="MESSAGE_TOO_LARGE",
                        client_ip=client_ip,
                        details={"length": len(raw_text)}
                    )
                    await _safe_ws_send_text(websocket, json.dumps({
                        "status": ExecutionStatus.REJECTED.value,
                        "message": "Mensaje excede el tamaño máximo permitido (64 KB).",
                        "error_code": "MESSAGE_TOO_LARGE"
                    }))
                    continue

                # Soporte de Heartbeat Ping/Pong ligero para medición de latencia y keep-alive
                if raw_text == '{"type":"PING"}' or raw_text == "PING":
                    if authenticated_device_id and not device_store.is_device_trusted(authenticated_device_id):
                        await websocket.close(code=status.WS_1008_POLICY_VIOLATION)
                        return
                    await _safe_ws_send_text(websocket, json.dumps({"type": "PONG", "timestamp_utc": int(asyncio.get_running_loop().time())}))
                    continue

                # B. Verificación de ban continuo por IP
                is_ip_banned, ip_remaining = rate_limiter.is_banned(client_ip)
                if is_ip_banned:
                    logger.warning("Conexión WebSocket cerrada: IP %s bloqueada tras fallos (restan %.1fs)", client_ip, ip_remaining)
                    await _safe_ws_send_text(websocket, json.dumps({
                        "status": ExecutionStatus.REJECTED.value,
                        "message": f"IP temporalmente bloqueada tras fallos reiterados ({int(ip_remaining)}s restantes).",
                        "error_code": "IP_BANNED"
                    }))
                    await websocket.close(code=status.WS_1008_POLICY_VIOLATION)
                    return

                # C. Parsear SignedEnvelope
                try:
                    envelope = SignedEnvelope.model_validate_json(raw_text)
                except Exception:
                    rate_limiter.record_failure(client_ip)
                    audit_logger.log_event(
                        event_type="MALFORMED_ENVELOPE",
                        result_status="SCHEMA_VALIDATION_ERROR",
                        client_ip=client_ip
                    )
                    await _safe_ws_send_text(websocket, json.dumps({
                        "status": ExecutionStatus.REJECTED.value,
                        "message": "Formato de SignedEnvelope inválido.",
                        "error_code": "INVALID_ENVELOPE"
                    }))
                    continue

                dev_id = envelope.device_id

                # C2. Revalidación de revocación en caliente (Hot Revocation -> cierre inmediato 1008)
                if (
                    dev_id in revoked_device_ids
                    or (authenticated_device_id is not None and not device_store.is_device_trusted(dev_id))
                ):
                    logger.warning("Dispositivo revocado en caliente (%s); cerrando WebSocket con 1008 Policy Violation", dev_id[:12])
                    audit_logger.log_event(
                        event_type="WS_REVOKED_TERMINATED",
                        result_status="DEVICE_REVOKED",
                        device_id=dev_id,
                        client_ip=client_ip
                    )
                    await _safe_ws_send_text(websocket, json.dumps({
                        "status": ExecutionStatus.REJECTED.value,
                        "message": "Dispositivo revocado por el administrador del Host.",
                        "error_code": "UNTRUSTED_DEVICE"
                    }))
                    await websocket.close(code=status.WS_1008_POLICY_VIOLATION)
                    return

                # D. Control de Tasa y Ban por device_id
                is_dev_banned, dev_remaining = rate_limiter.is_banned(dev_id)
                if is_dev_banned:
                    await _safe_ws_send_text(websocket, json.dumps({
                        "status": ExecutionStatus.REJECTED.value,
                        "message": f"Dispositivo temporalmente bloqueado tras fallos reiterados ({int(dev_remaining)}s restantes).",
                        "error_code": "DEVICE_BANNED"
                    }))
                    continue

                # E. Control de Tasa inteligente: cuota holgada de puntero/scroll y streaming solo para dispositivos autorizados
                is_pointer_cmd = envelope.command_id in POINTER_INPUT_COMMANDS
                is_high_freq_cmd = envelope.command_id in HIGH_FREQ_STREAM_COMMANDS
                is_trusted_device = device_store.is_device_trusted(dev_id)

                if is_pointer_cmd and is_trusted_device:
                    if not pointer_rate_limiter.check_rate_limit(dev_id):
                        # En fire-and-forget del Touchpad, descartar frame excedente sin cerrar ni saturar el WS
                        continue
                elif is_high_freq_cmd and is_trusted_device:
                    if not stream_rate_limiter.check_rate_limit(dev_id):
                        await _safe_ws_send_text(websocket, json.dumps({
                            "status": ExecutionStatus.REJECTED.value,
                            "message": "Tasa máxima de streaming/entrada excedida.",
                            "error_code": "RATE_LIMITED"
                        }))
                        continue
                else:
                    if not rate_limiter.check_rate_limit(client_ip) or not rate_limiter.check_rate_limit(dev_id):
                        await _safe_ws_send_text(websocket, json.dumps({
                            "status": ExecutionStatus.REJECTED.value,
                            "message": "Tasa máxima por dispositivo excedida.",
                            "error_code": "RATE_LIMITED"
                        }))
                        continue

                # F. Despacho Seguro en hilo de trabajo (evita bloquear el event loop asyncio en escaneos Win32/psutil)
                result: ExecutionResult = await asyncio.to_thread(dispatcher.dispatch_safe, envelope)

                # G. Registrar auditoría y penalizaciones inmediatas
                # Ruta rápida sin fsync a disco en éxitos de alta frecuencia (trackpad 120Hz, 60FPS, audio 20ms);
                # todos los rechazos/errores y todos los comandos discretos se auditan siempre en disco.
                if result.status == ExecutionStatus.SUCCESS:
                    authenticated_device_id = dev_id
                    device_websockets.setdefault(dev_id, set()).add(websocket)
                    rate_limiter.record_success(dev_id)
                    rate_limiter.record_success(client_ip)
                    if not is_high_freq_cmd:
                        audit_logger.log_event(
                            event_type="COMMAND_EXECUTED",
                            result_status="SUCCESS",
                            device_id=dev_id,
                            command_id=result.command_id,
                            client_ip=client_ip
                        )
                    # Evitar serializar y devolver ACKs innecesarios para micro-movimientos fire-and-forget
                    if envelope.command_id in FIRE_AND_FORGET_COMMANDS:
                        continue
                else:
                    if (result.error_code or "") in SECURITY_FAILURE_CODES:
                        rate_limiter.record_failure(dev_id)
                        rate_limiter.record_failure(client_ip)
                    audit_logger.log_event(
                        event_type="COMMAND_REJECTED",
                        result_status=result.error_code or "REJECTED",
                        device_id=dev_id,
                        command_id=result.command_id,
                        client_ip=client_ip,
                        details={"message": result.message}
                    )
                    # En comandos fire-and-forget de puntero con error transitorio no de seguridad, no saturar el WS
                    if is_pointer_cmd and (result.error_code or "") not in SECURITY_FAILURE_CODES:
                        continue

                # Enviar resultado al cliente
                await _safe_ws_send_text(websocket, result.model_dump_json())

        except WebSocketDisconnect:
            logger.info("Cliente WebSocket desconectado: %s", client_ip)
        except Exception as e:
            logger.error("Error inesperado en loop WebSocket: %s", e)
        finally:
            active_websockets.discard(websocket)
            ws_send_locks.pop(websocket, None)
            if authenticated_device_id and authenticated_device_id in device_websockets:
                device_websockets[authenticated_device_id].discard(websocket)
                if not device_websockets[authenticated_device_id]:
                    device_websockets.pop(authenticated_device_id, None)

    return app
