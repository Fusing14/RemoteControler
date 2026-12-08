"""
Utilidades de red, validación estricta de interfaces Zero-Trust y diagnóstico de arranque TLS/puerto.
Principio: Prohibición absoluta de exposición pública y binding a 0.0.0.0.
"""

from dataclasses import dataclass
from enum import Enum
import errno
import ipaddress
import logging
import socket
import ssl
from typing import Optional, Tuple

import psutil

from host.core.audit.logger import redact_sensitive_text
from host.core.security.tls_pinning import TlsCertificateError

logger = logging.getLogger("RemoteControler.Network")

# Rango oficial Carrier-Grade NAT (CGNAT) utilizado por Tailscale (RFC 6598)
TAILSCALE_CGNAT_NETWORK = ipaddress.ip_network("100.64.0.0/10")

_WINERROR_ADDR_IN_USE = 10048
_WINERROR_ADDR_NOT_AVAIL = 10049
_PORT_IN_USE_ERRNOS = frozenset({
    errno.EADDRINUSE,
    _WINERROR_ADDR_IN_USE,
    98,  # Linux EADDRINUSE
    48,  # macOS EADDRINUSE
})
_ADDR_NOT_AVAIL_ERRNOS = frozenset({
    errno.EADDRNOTAVAIL,
    _WINERROR_ADDR_NOT_AVAIL,
    99,  # Linux EADDRNOTAVAIL
    49,  # macOS EADDRNOTAVAIL
})


class SecurityConfigurationError(Exception):
    """Excepción lanzada cuando una configuración de red viola las políticas Zero-Trust."""


class TailscaleUnavailableError(SecurityConfigurationError):
    """Excepción lanzada cuando Tailscale no presenta ninguna interfaz activa en 100.64.0.0/10."""


class StartupErrorKind(str, Enum):
    """Clasificación normalizada de errores durante el arranque del servidor TLS/WSS."""

    PORT_IN_USE = "PORT_IN_USE"
    TAILSCALE_DISCONNECTED = "TAILSCALE_DISCONNECTED"
    TLS_ERROR = "TLS_ERROR"
    NETWORK_ERROR = "NETWORK_ERROR"


@dataclass(frozen=True)
class StartupDiagnostic:
    """Resultado clasificado de un error de arranque listo para mostrar en GUI y logs."""

    kind: StartupErrorKind
    short_label: str
    detail: str


def is_tailscale_ip(ip_str: str) -> bool:
    """Verifica si una dirección IP pertenece al rango CGNAT de Tailscale (100.64.0.0/10)."""
    try:
        ip = ipaddress.ip_address(ip_str.strip())
        return ip in TAILSCALE_CGNAT_NETWORK
    except ValueError:
        return False


def is_loopback_ip(ip_str: str) -> bool:
    """Verifica si una dirección IP es de loopback (127.0.0.1 o ::1)."""
    try:
        ip = ipaddress.ip_address(ip_str.strip())
        return ip.is_loopback
    except ValueError:
        return False


def is_allowed_source_ip(ip_str: str, allow_loopback: bool = True) -> bool:
    """
    Verifica si una IP de origen está autorizada a nivel de socket/transporte.
    Solo se permiten paquetes provenientes de la malla Tailscale o de localhost en modo desarrollo.
    """
    if is_tailscale_ip(ip_str):
        return True
    if allow_loopback and (ip_str == "testclient" or is_loopback_ip(ip_str)):
        return True
    return False


def get_tailscale_ip() -> Optional[str]:
    """
    Escanea las interfaces de red locales para detectar la IP asignada por Tailscale.
    Retorna la primera dirección IPv4 en el rango 100.64.0.0/10, o None si no se encuentra.
    """
    try:
        adapters = psutil.net_if_addrs()
        for iface_name, snics in adapters.items():
            for snic in snics:
                if snic.family == socket.AF_INET:
                    addr = snic.address
                    if is_tailscale_ip(addr):
                        logger.info("Interfaz Tailscale detectada: %s con IP %s", iface_name, addr)
                        return addr
    except Exception as e:
        logger.error("Error al enumerar interfaces de red: %s", e)

    return None


def validate_bind_address(bind_ip: str, allow_loopback: bool = False) -> str:
    """
    Valida la dirección IP a la que se enlazará el servidor daemon.

    Mitigación de Vectores de Ataque:
    1. Prohibición de 0.0.0.0: Impide exponer accidentalmente el daemon a LAN pública o Internet.
    2. Enlace Exclusivo a Tailscale: El socket solo escucha peticiones autenticadas de la malla WireGuard.
    """
    clean_ip = bind_ip.strip()

    # VETO ABSOLUTO de 0.0.0.0 o comodines universales
    if clean_ip in ("0.0.0.0", "::", "", "*"):
        raise SecurityConfigurationError(
            "PROHIBICIÓN ESTRICTA: El binding a 0.0.0.0 o comodines está terminantemente vetado por política Zero-Trust. "
            "El daemon solo puede escuchar en la IP privada de Tailscale o en 127.0.0.1 (modo dev)."
        )

    # Permitir Tailscale
    if is_tailscale_ip(clean_ip):
        return clean_ip

    # Permitir Loopback solo si fue concedido explícitamente
    if is_loopback_ip(clean_ip):
        if allow_loopback:
            logger.warning("ALERTA DE SEGURIDAD: Daemon enlazado a interfaz local (127.0.0.1) en modo desarrollo.")
            return clean_ip
        raise SecurityConfigurationError(
            "El enlace a localhost (127.0.0.1) requiere la activación explícita de allow_loopback=True."
        )

    # Cualquier otra IP (ej. LAN 192.168.x.x o WAN pública) se rechaza
    raise SecurityConfigurationError(
        f"IP de enlace no autorizada: '{clean_ip}'. "
        "Bajo la arquitectura Zero-Trust, el servidor solo puede operar sobre interfaces Tailscale (100.64.0.0/10)."
    )


def resolve_server_bind_ip(
    dev_mode: bool = False,
    explicit_bind_ip: Optional[str] = None,
) -> str:
    """
    Resuelve y valida la IP de enlace del servidor según la política Zero-Trust:
    - En modo Tailscale Zero-Trust (dev_mode=False), jamás hace fallback silencioso a 127.0.0.1;
      lanza TailscaleUnavailableError si no existe interfaz 100.64.0.0/10 activa.
    - En modo dev (dev_mode=True), usa 127.0.0.1 si no se indicó IP explícita.
    """
    if explicit_bind_ip and explicit_bind_ip.strip():
        return validate_bind_address(explicit_bind_ip, allow_loopback=dev_mode)

    if dev_mode:
        return validate_bind_address("127.0.0.1", allow_loopback=True)

    ts_ip = get_tailscale_ip()
    if not ts_ip:
        raise TailscaleUnavailableError("Tailscale desconectado (sin IP 100.x.x.x).")
    return validate_bind_address(ts_ip, allow_loopback=False)


def check_port_available(bind_ip: str, port: int) -> Tuple[bool, Optional[OSError]]:
    """
    Comprueba de forma no destructiva si el par (bind_ip, port) está libre para enlazar.
    Usa SO_EXCLUSIVEADDRUSE en Windows cuando está disponible para detectar fielmente
    otra instancia escuchando en el mismo puerto (WinError 10048 / EADDRINUSE).
    """
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        if hasattr(socket, "SO_EXCLUSIVEADDRUSE"):
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        sock.bind((bind_ip, int(port)))
        return True, None
    except OSError as exc:
        return False, exc
    finally:
        try:
            sock.close()
        except OSError as close_err:
            logger.debug("Error cerrando socket de verificación de puerto: %s", close_err)


def _iter_exception_chain(exc: BaseException):
    """Itera la cadena completa de excepciones (__cause__ y __context__) sin ciclos."""
    seen = set()
    cur: Optional[BaseException] = exc
    while cur is not None and id(cur) not in seen:
        seen.add(id(cur))
        yield cur
        cur = cur.__cause__ or cur.__context__


def is_port_in_use_error(exc: BaseException) -> bool:
    """Detecta de forma precisa errores de puerto ocupado (WinError 10048 / EADDRINUSE)."""
    for err in _iter_exception_chain(exc):
        if isinstance(err, OSError):
            winerr = getattr(err, "winerror", None)
            if winerr == _WINERROR_ADDR_IN_USE or err.errno in _PORT_IN_USE_ERRNOS:
                return True
        msg = str(err).lower()
        if "10048" in msg or "address already in use" in msg or "eaddrinuse" in msg:
            return True
    return False


def _is_addr_not_available_error(exc: BaseException) -> bool:
    """Detecta errores de interfaz/IP no disponible en el adaptador (WinError 10049 / EADDRNOTAVAIL)."""
    for err in _iter_exception_chain(exc):
        if isinstance(err, OSError):
            winerr = getattr(err, "winerror", None)
            if winerr == _WINERROR_ADDR_NOT_AVAIL or err.errno in _ADDR_NOT_AVAIL_ERRNOS:
                return True
        msg = str(err).lower()
        if "10049" in msg or "cannot assign requested address" in msg:
            return True
    return False


def classify_startup_error(exc: BaseException, port: int = 8443) -> StartupDiagnostic:
    """
    Clasifica errores de arranque del servidor TLS/WSS en diagnósticos claros y accionables
    para GUI y logs sin exponer jamás secretos ni trazas internas sensibles.
    """
    if is_port_in_use_error(exc):
        return StartupDiagnostic(
            kind=StartupErrorKind.PORT_IN_USE,
            short_label=f"Error TLS: Puerto {port} ocupado",
            detail=f"Puerto {port} ocupado por otra instancia de SecureDeck u otro servicio.",
        )

    for err in _iter_exception_chain(exc):
        if isinstance(err, TailscaleUnavailableError):
            return StartupDiagnostic(
                kind=StartupErrorKind.TAILSCALE_DISCONNECTED,
                short_label="Esperando red Tailscale...",
                detail="Tailscale desconectado (sin IP 100.x.x.x).",
            )

    if _is_addr_not_available_error(exc):
        return StartupDiagnostic(
            kind=StartupErrorKind.TAILSCALE_DISCONNECTED,
            short_label="Esperando red Tailscale...",
            detail="Tailscale desconectado o IP 100.x.x.x aún no asignada al adaptador.",
        )

    for err in _iter_exception_chain(exc):
        if isinstance(err, (ssl.SSLError, PermissionError, TlsCertificateError)):
            brief = redact_sensitive_text(str(err).strip())[:140] or err.__class__.__name__
            return StartupDiagnostic(
                kind=StartupErrorKind.TLS_ERROR,
                short_label="Error de permisos o certificado TLS",
                detail=f"Error de permisos o certificado TLS: {brief}",
            )

    msg_lower = str(exc).lower()
    if any(k in msg_lower for k in ("tailscale", "100.64.0.0/10", "allow_loopback")):
        return StartupDiagnostic(
            kind=StartupErrorKind.TAILSCALE_DISCONNECTED,
            short_label="Esperando red Tailscale...",
            detail="Tailscale desconectado (sin IP 100.x.x.x).",
        )

    if any(k in msg_lower for k in ("ssl", "tls", "cert", "pem", "dpapi", "crypt", "permis", "access is denied")):
        brief = redact_sensitive_text(str(exc).strip())[:140] or exc.__class__.__name__
        return StartupDiagnostic(
            kind=StartupErrorKind.TLS_ERROR,
            short_label="Error de permisos o certificado TLS",
            detail=f"Error de permisos o certificado TLS: {brief}",
        )

    brief = redact_sensitive_text(str(exc).strip())[:140] or exc.__class__.__name__
    return StartupDiagnostic(
        kind=StartupErrorKind.NETWORK_ERROR,
        short_label=f"Error al iniciar ({exc.__class__.__name__})",
        detail=f"No se pudo iniciar el servidor TLS: {brief}",
    )
