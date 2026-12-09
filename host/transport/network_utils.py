"""
Utilidades de red, validación estricta de interfaces Zero-Trust y diagnóstico de arranque TLS/puerto.
Principio: Prohibición absoluta de exposición pública y binding a 0.0.0.0.
"""

from dataclasses import dataclass
from enum import Enum
import errno
import ipaddress
import logging
import os
from pathlib import Path
import socket
import ssl
import time
from typing import Optional, Sequence, Tuple

import psutil

from host.core.audit.logger import redact_sensitive_text
from host.core.security.tls_pinning import TlsCertificateError

logger = logging.getLogger("RemoteControler.Network")

# Rango oficial Carrier-Grade NAT (CGNAT) utilizado por Tailscale (RFC 6598)
TAILSCALE_CGNAT_NETWORK = ipaddress.ip_network("100.64.0.0/10")

DEFAULT_WSS_PORT = 8443
FALLBACK_WSS_PORTS: Tuple[int, ...] = (8444, 8445, 8446, 8447)

# Procesos críticos del sistema o de terceros que JAMÁS deben terminarse
_TAILSCALE_PROCESS_NAMES = frozenset({
    "tailscaled",
    "tailscaled.exe",
    "tailscale",
    "tailscale.exe",
    "tailscale-ipn",
    "tailscale-ipn.exe",
})
_PROTECTED_SYSTEM_PROCESS_NAMES = frozenset({
    "system",
    "idle",
    "registry",
    "smss.exe",
    "csrss.exe",
    "wininit.exe",
    "winlogon.exe",
    "services.exe",
    "lsass.exe",
    "svchost.exe",
    "explorer.exe",
    "spoolsv.exe",
    "dwm.exe",
    "conhost.exe",
}) | _TAILSCALE_PROCESS_NAMES

_SECUREDECK_CMDLINE_MARKERS = (
    "host.main",
    "host\\main.py",
    "host/main.py",
    "iniciar_securedeck.bat",
    "securedeckhost.exe",
    "securedeck_host.exe",
)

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


@dataclass(frozen=True)
class PortOwnerInfo:
    """Metadatos no secretos del proceso que actualmente ocupa un puerto TCP."""

    pid: Optional[int]
    name: str
    exe: str
    cmdline: Tuple[str, ...]
    local_ip: str
    local_port: int
    is_own_securedeck: bool
    is_tailscale: bool


@dataclass(frozen=True)
class PortRecoveryResult:
    """Resultado de la secuencia de recuperación automática en 4 capas al arrancar el Host."""

    port: int
    preferred_port: int
    bind_ip: str
    strategy: str
    terminated_own_pids: Tuple[int, ...]
    conflict_owner: Optional[PortOwnerInfo]
    fallback_active: bool
    message: str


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
    Prioriza interfaces activas (`isup == True`) en 100.64.0.0/10 para evitar seleccionar
    adaptadores virtuales caídos o en transición durante un arranque frío de Windows.
    """
    try:
        adapters = psutil.net_if_addrs()
        try:
            stats = psutil.net_if_stats()
        except Exception as stats_exc:
            logger.debug("No se pudo consultar net_if_stats: %s", stats_exc)
            stats = {}

        fallback_addr: Optional[str] = None
        for iface_name, snics in adapters.items():
            iface_stat = stats.get(iface_name)
            iface_is_up = True if iface_stat is None else bool(getattr(iface_stat, "isup", True))
            for snic in snics:
                if snic.family == socket.AF_INET:
                    addr = snic.address
                    if is_tailscale_ip(addr):
                        if iface_is_up:
                            logger.info("Interfaz Tailscale activa detectada: %s con IP %s", iface_name, addr)
                            return addr
                        if fallback_addr is None:
                            fallback_addr = addr
        if fallback_addr is not None:
            logger.debug("Interfaz Tailscale detectada aún en transición: %s", fallback_addr)
            return fallback_addr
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


def is_tailscale_process(
    name: str = "",
    exe: str = "",
    cmdline: Sequence[str] = (),
) -> bool:
    """Identifica procesos de Tailscale (`tailscaled.exe`, `tailscale.exe`, etc.), estrictamente protegidos."""
    clean_name = (name or "").strip().lower()
    exe_base = Path(exe).name.lower() if exe else ""
    if clean_name in _TAILSCALE_PROCESS_NAMES or exe_base in _TAILSCALE_PROCESS_NAMES:
        return True
    if cmdline:
        first_base = Path(str(cmdline[0])).name.lower()
        if first_base in _TAILSCALE_PROCESS_NAMES:
            return True
    return False


def is_verified_securedeck_process(
    pid: Optional[int],
    name: str = "",
    exe: str = "",
    cmdline: Sequence[str] = (),
) -> bool:
    """
    Verificación estricta Zero-Trust para confirmar si un PID pertenece a OTRA instancia
    de nuestro propio Host SecureDeck.
    - Jamás retorna True para el proceso actual, PID <= 4, `tailscaled` ni procesos del sistema/terceros.
    - Exige coincidencia estricta de ejecutable Python/SecureDeck Y línea de comandos del Host.
    """
    if pid is None or pid <= 4 or pid == os.getpid():
        return False
    if is_tailscale_process(name=name, exe=exe, cmdline=cmdline):
        return False

    clean_name = (name or "").strip().lower()
    exe_base = Path(exe).name.lower() if exe else ""
    if clean_name in _PROTECTED_SYSTEM_PROCESS_NAMES or exe_base in _PROTECTED_SYSTEM_PROCESS_NAMES:
        return False

    if clean_name in ("securedeckhost.exe", "securedeck_host.exe", "securedeck.exe") or exe_base in (
        "securedeckhost.exe",
        "securedeck_host.exe",
        "securedeck.exe",
    ):
        return True

    is_python_runtime = (
        clean_name in ("python", "python.exe", "pythonw", "pythonw.exe", "python3", "python3.exe")
        or clean_name.startswith(("python3.", "pythonw3."))
        or exe_base in ("python", "python.exe", "pythonw", "pythonw.exe", "python3", "python3.exe")
        or exe_base.startswith(("python3.", "pythonw3."))
    )
    if not is_python_runtime:
        return False

    joined_cmd = " ".join(str(arg or "") for arg in cmdline).lower()
    return any(marker in joined_cmd for marker in _SECUREDECK_CMDLINE_MARKERS)


def inspect_port_owner(bind_ip: str, port: int) -> Optional[PortOwnerInfo]:
    """
    Inspecciona de forma segura qué proceso está escuchando en `(bind_ip, port)` (o comodín `0.0.0.0`/`::`).
    Nunca lanza excepciones ante procesos protegidos (`AccessDenied`) ni modifica nada.
    """
    target_port = int(port)
    clean_ip = (bind_ip or "").strip()
    matching_ips = {clean_ip, "0.0.0.0", "::", ""}

    try:
        conns = psutil.net_connections(kind="inet")
    except Exception as exc:
        logger.debug("No se pudieron enumerar conexiones TCP locales para puerto %s: %s", target_port, exc)
        return None

    for conn in conns:
        laddr = getattr(conn, "laddr", None)
        if not laddr:
            continue
        conn_ip = str(getattr(laddr, "ip", laddr[0]) or "").strip()
        conn_port = int(getattr(laddr, "port", laddr[1]))
        conn_status = str(getattr(conn, "status", "") or "").upper()
        if conn_port != target_port:
            continue
        if conn_status not in ("LISTEN", "NONE", ""):
            continue
        if conn_ip not in matching_ips:
            continue

        pid = getattr(conn, "pid", None)
        proc_name = "desconocido"
        proc_exe = ""
        proc_cmdline: Tuple[str, ...] = ()
        if pid is not None and pid > 0:
            try:
                proc = psutil.Process(pid)
                proc_name = str(proc.name() or "desconocido")
                try:
                    proc_exe = str(proc.exe() or "")
                except (psutil.AccessDenied, psutil.NoSuchProcess, psutil.ZombieProcess, OSError):
                    proc_exe = ""
                try:
                    proc_cmdline = tuple(str(x) for x in (proc.cmdline() or ()))
                except (psutil.AccessDenied, psutil.NoSuchProcess, psutil.ZombieProcess, OSError):
                    proc_cmdline = ()
            except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError):
                proc_name = f"PID-{pid}"

        is_ts = is_tailscale_process(name=proc_name, exe=proc_exe, cmdline=proc_cmdline)
        is_own = is_verified_securedeck_process(pid=pid, name=proc_name, exe=proc_exe, cmdline=proc_cmdline)
        return PortOwnerInfo(
            pid=pid,
            name=proc_name,
            exe=proc_exe,
            cmdline=proc_cmdline,
            local_ip=conn_ip,
            local_port=conn_port,
            is_own_securedeck=is_own,
            is_tailscale=is_ts,
        )

    return None


def terminate_verified_securedeck_process(
    owner: PortOwnerInfo,
    graceful_timeout: float = 2.5,
) -> bool:
    """
    Termina ordenadamente ÚNICAMENTE una instancia previa verificada de SecureDeck Host.
    Revalida estrictamente PID/ejecutable/cmdline antes de actuar; jamás toca procesos ajenos ni `tailscaled`.
    """
    if owner.is_tailscale or not owner.is_own_securedeck:
        logger.warning(
            "Veto Zero-Trust: se rechazó terminar proceso no perteneciente a SecureDeck (pid=%s, name=%s).",
            owner.pid,
            owner.name,
        )
        return False

    if not is_verified_securedeck_process(
        pid=owner.pid,
        name=owner.name,
        exe=owner.exe,
        cmdline=owner.cmdline,
    ):
        return False

    assert owner.pid is not None
    try:
        proc = psutil.Process(owner.pid)
        # Re-verificar identidad viva justo antes de terminar (defensa anti-reutilización de PID)
        live_name = str(proc.name() or "")
        try:
            live_exe = str(proc.exe() or "")
        except (psutil.AccessDenied, psutil.NoSuchProcess, psutil.ZombieProcess, OSError):
            live_exe = owner.exe
        try:
            live_cmd = tuple(str(x) for x in (proc.cmdline() or ()))
        except (psutil.AccessDenied, psutil.NoSuchProcess, psutil.ZombieProcess, OSError):
            live_cmd = owner.cmdline

        if not is_verified_securedeck_process(owner.pid, live_name, live_exe, live_cmd):
            logger.warning("Identidad viva del PID %s no coincide con SecureDeck; abortando terminación.", owner.pid)
            return False

        logger.info("Cerrando instancia previa verificada de SecureDeck (PID %s) que ocupaba el puerto %s.", owner.pid, owner.local_port)
        proc.terminate()
        try:
            proc.wait(timeout=max(0.2, float(graceful_timeout)))
            return True
        except psutil.TimeoutExpired:
            logger.info("Instancia previa de SecureDeck (PID %s) no respondió a terminate(); aplicando kill().", owner.pid)
            proc.kill()
            try:
                proc.wait(timeout=1.5)
            except psutil.TimeoutExpired:
                logger.warning("Instancia previa de SecureDeck (PID %s) tardó en finalizar tras kill().", owner.pid)
            return True
    except psutil.NoSuchProcess:
        return True
    except (psutil.AccessDenied, OSError) as exc:
        logger.warning("Sin permisos para cerrar instancia previa de SecureDeck (PID %s): %s", owner.pid, exc)
        return False


def resolve_startup_port_with_recovery(
    bind_ip: str,
    preferred_port: int = DEFAULT_WSS_PORT,
    *,
    fallback_ports: Sequence[int] = FALLBACK_WSS_PORTS,
    own_release_timeout: float = 5.0,
    cold_boot_retries: int = 3,
    cold_boot_delay: float = 0.75,
) -> PortRecoveryResult:
    """
    Secuencia 100% automática de recuperación en 4 capas al arrancar el servidor WebSocket:
    - Capa 1 (Instancia propia): si `preferred_port` está ocupado por otra instancia verificada de
      SecureDeck, la termina ordenadamente y espera hasta `own_release_timeout` (5s) a que libere el puerto.
    - Capa 2 (Choque con Tailscale): si el puerto está ocupado por `tailscaled` / Tailscale, JAMÁS lo mata;
      espera brevemente un posible arranque transitorio y salta limpiamente a un puerto de respaldo.
    - Capa 3 (Arranque frío de Windows): reintenta de forma controlada (`cold_boot_retries`) si el puerto
      está en transición temporal durante el inicio de Windows.
    - Capa 4 (Fallback automático `8444..8447`): si el puerto preferido sigue ocupado por un proceso
      externo/del sistema o Tailscale, selecciona automáticamente el primer puerto libre de respaldo.
    """
    req_port = int(preferred_port)
    free, first_err = check_port_available(bind_ip, req_port)
    if free:
        return PortRecoveryResult(
            port=req_port,
            preferred_port=req_port,
            bind_ip=bind_ip,
            strategy="direct",
            terminated_own_pids=(),
            conflict_owner=None,
            fallback_active=False,
            message=f"Puerto {req_port} disponible en {bind_ip}.",
        )

    # Si falló por interfaz no disponible (WinError 10049 / Tailscale caído), propagar para espera Tailscale
    if first_err is not None and _is_addr_not_available_error(first_err):
        raise first_err

    terminated_pids: list[int] = []
    owner = inspect_port_owner(bind_ip, req_port)

    # CAPA 1: Auto-recuperación de instancia propia verificada de SecureDeck
    if owner is not None and owner.is_own_securedeck:
        if terminate_verified_securedeck_process(owner):
            if owner.pid is not None:
                terminated_pids.append(owner.pid)
            deadline = time.monotonic() + max(0.1, float(own_release_timeout))
            while time.monotonic() < deadline:
                now_free, _ = check_port_available(bind_ip, req_port)
                if now_free:
                    return PortRecoveryResult(
                        port=req_port,
                        preferred_port=req_port,
                        bind_ip=bind_ip,
                        strategy="own_instance_recovered",
                        terminated_own_pids=tuple(terminated_pids),
                        conflict_owner=owner,
                        fallback_active=False,
                        message=(
                            f"Instancia previa de SecureDeck (PID {owner.pid}) cerrada ordenadamente; "
                            f"puerto {req_port} recuperado."
                        ),
                    )
                time.sleep(0.15)
        owner = inspect_port_owner(bind_ip, req_port) or owner

    # CAPA 2: Resolución de choque con Tailscale (JAMÁS matar tailscaled)
    if owner is not None and owner.is_tailscale:
        logger.warning(
            "Conflicto detectado con Tailscale (%s, PID %s) en %s:%s. "
            "Política Zero-Trust: jamás se terminará tailscaled; evaluando puerto de respaldo.",
            owner.name,
            owner.pid,
            bind_ip,
            req_port,
        )
        if cold_boot_delay > 0:
            time.sleep(min(0.5, float(cold_boot_delay)))
        now_free, _ = check_port_available(bind_ip, req_port)
        if now_free:
            return PortRecoveryResult(
                port=req_port,
                preferred_port=req_port,
                bind_ip=bind_ip,
                strategy="cold_boot_retry",
                terminated_own_pids=tuple(terminated_pids),
                conflict_owner=owner,
                fallback_active=False,
                message=f"Puerto {req_port} liberado tras breve espera de inicialización de Tailscale.",
            )
    else:
        # CAPA 3: Reintentos controlados durante arranque frío de Windows
        for attempt in range(max(0, int(cold_boot_retries))):
            if cold_boot_delay > 0:
                time.sleep(float(cold_boot_delay) * (attempt + 1))
            now_free, _ = check_port_available(bind_ip, req_port)
            if now_free:
                return PortRecoveryResult(
                    port=req_port,
                    preferred_port=req_port,
                    bind_ip=bind_ip,
                    strategy="cold_boot_retry",
                    terminated_own_pids=tuple(terminated_pids),
                    conflict_owner=owner,
                    fallback_active=False,
                    message=f"Puerto {req_port} disponible tras reintento #{attempt + 1} de arranque en frío.",
                )
            latest_owner = inspect_port_owner(bind_ip, req_port)
            if latest_owner is not None:
                owner = latest_owner
                if owner.is_own_securedeck and (owner.pid not in terminated_pids):
                    if terminate_verified_securedeck_process(owner):
                        if owner.pid is not None:
                            terminated_pids.append(owner.pid)
                        now_free, _ = check_port_available(bind_ip, req_port)
                        if now_free:
                            return PortRecoveryResult(
                                port=req_port,
                                preferred_port=req_port,
                                bind_ip=bind_ip,
                                strategy="own_instance_recovered",
                                terminated_own_pids=tuple(terminated_pids),
                                conflict_owner=owner,
                                fallback_active=False,
                                message=f"Instancia propia de SecureDeck (PID {owner.pid}) cerrada; puerto {req_port} recuperado.",
                            )
                if owner.is_tailscale:
                    break

    # CAPA 4: Fallback automático al primer puerto libre en 8444..8447 (sin tocar procesos ajenos)
    candidates = [int(p) for p in fallback_ports if int(p) != req_port]
    for candidate_port in candidates:
        cand_free, _ = check_port_available(bind_ip, candidate_port)
        if cand_free:
            strategy = "tailscale_conflict_fallback" if (owner and owner.is_tailscale) else "external_conflict_fallback"
            owner_desc = (
                f"{owner.name} (PID {owner.pid})"
                if owner is not None
                else "proceso externo/del sistema"
            )
            logger.warning(
                "Puerto %s ocupado por %s en %s. Activando fallback automático en puerto %s.",
                req_port,
                owner_desc,
                bind_ip,
                candidate_port,
            )
            return PortRecoveryResult(
                port=candidate_port,
                preferred_port=req_port,
                bind_ip=bind_ip,
                strategy=strategy,
                terminated_own_pids=tuple(terminated_pids),
                conflict_owner=owner,
                fallback_active=True,
                message=(
                    f"Puerto {req_port} ocupado por {owner_desc}; "
                    f"Host iniciado automáticamente en puerto de respaldo {candidate_port}."
                ),
            )

    if first_err is not None:
        raise first_err
    raise OSError(errno.EADDRINUSE, f"Puerto {req_port} y rango de respaldo {candidates} ocupados en {bind_ip}.")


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
