r"""
Manejador de integración con Discord Local IPC / RPC en Windows (\\.\pipe\discord-ipc-0..9).
Soporta:
- Sesión persistente sobre tubería nombrada con framing binario exacto (<II + UTF-8 JSON),
  prototipos Win32 de 64-bit, lecturas completas en bucle, respuesta automática a PING/PONG,
  cierre limpio de handles y reconexión automática si Discord se reinicia.
- Flujo OAuth2 / RPC real (HANDSHAKE -> AUTHORIZE -> intercambio de token -> AUTHENTICATE)
  con scopes `rpc`, `rpc.voice.read`, `rpc.voice.write`, persistencia cifrada en Windows DPAPI
  y refresco automático de `access_token` mediante `refresh_token`.
- Suscripción a eventos en tiempo real (`VOICE_SETTINGS_UPDATE`, `VOICE_CHANNEL_SELECT`,
  `VOICE_STATE_CREATE`, `VOICE_STATE_UPDATE`, `VOICE_STATE_DELETE`, `SPEAKING_START`,
  `SPEAKING_STOP`, `NOTIFICATION_CREATE`) para mostrar participantes, estado de habla
  y llamadas entrantes reales sin falsos positivos.
- Acciones validadas por lista blanca cerrada:
  `toggle_mute`, `toggle_deaf`, `disconnect`, `accept_call`, `reject_call`.
- Fallback robusto mediante Win32 SendInput con ScanCodes de hardware y enfoque seguro
  reversible cuando Discord está abierto sin RPC enlazado, sin usar jamás shell=True.
"""

import ctypes
from ctypes import wintypes
import json
import logging
import os
from pathlib import Path
import secrets
import struct
import sys
import threading
import time
from typing import Any, Dict, Iterable, List, Optional, Set, Tuple
import urllib.error
import urllib.parse
import urllib.request

import psutil

from host.core.storage.dpapi import protect_bytes, unprotect_bytes
from host.core.security.path_security import enforce_restrictive_acls
from host.engine.handlers.mouse import _sync_input_desktop

logger = logging.getLogger("RemoteControler.DiscordRPC")

DISCORD_DPAPI_ENTROPY = b"RemoteControler::DiscordRPC::v1"
DISCORD_PROCESS_NAMES = {"discord.exe", "discordptb.exe", "discordcanary.exe"}
DISCORD_OAUTH_TOKEN_URL = "https://discord.com/api/oauth2/token"
DISCORD_DEFAULT_REDIRECT_URI = "http://127.0.0.1"
DISCORD_RPC_SCOPES = ["rpc", "rpc.voice.read", "rpc.voice.write"]

ALLOWED_DISCORD_ACTIONS = {
    "toggle_mute",
    "toggle_deaf",
    "disconnect",
    "accept_call",
    "reject_call",
    "toggle_stream",
    "focus_discord",
    "set_stream_config",
    "toggle_noise_suppression",
    "toggle_echo_cancellation",
}

DEFAULT_STREAM_HOTKEY = "ctrl+shift+f9"
ALLOWED_STREAM_QUALITIES = ("720p", "1080p", "source")
ALLOWED_STREAM_FPS = (15, 30, 60)

# Lista blanca estricta de modificadores y teclas para atajos Go Live (Win32 VK codes)
STREAM_HOTKEY_MODIFIER_VKS: Dict[str, int] = {
    "ctrl": 0xA2,   # VK_LCONTROL
    "shift": 0xA0,  # VK_LSHIFT
    "alt": 0xA4,    # VK_LMENU
}

STREAM_HOTKEY_KEY_VKS: Dict[str, int] = {
    **{f"f{i}": 0x6F + i for i in range(1, 13)},                    # f1..f12
    **{chr(c): c - 32 for c in range(ord("a"), ord("z") + 1)},      # a..z
    **{str(d): 0x30 + d for d in range(0, 10)},                     # 0..9
}

_STREAM_EXCLUDED_PROCESSES = {
    "discord.exe",
    "discordptb.exe",
    "discordcanary.exe",
    "textinputhost.exe",
    "applicationframehost.exe",
    "shellexperiencehost.exe",
    "searchhost.exe",
    "searchapp.exe",
    "startmenuexperiencehost.exe",
    "lockapp.exe",
    "systemsettings.exe",
}

_STREAM_EXCLUDED_TITLES = {
    "program manager",
    "default ime",
    "msctfime ui",
    "windows input experience",
    "microsoft text input application",
    "configuración",
    "settings",
}

# Opcodes del protocolo binario Discord Local IPC
IPC_OP_HANDSHAKE = 0
IPC_OP_FRAME = 1
IPC_OP_CLOSE = 2
IPC_OP_PING = 3
IPC_OP_PONG = 4

MAX_IPC_FRAME_BYTES = 1048576  # 1 MiB límite defensivo contra frames malformados
INCOMING_CALL_TTL_SECONDS = 45.0
AUTH_FAILURE_BACKOFF_SECONDS = 3.0
STREAM_WINDOWS_CACHE_TTL_SECONDS = 2.5
HOTKEY_HOLD_SECONDS = 0.035

# Estado local en memoria para modo fallback y seguimiento de llamadas entrantes
_state_lock = threading.RLock()
_stream_windows_cache_lock = threading.Lock()
_stream_windows_cache: Dict[str, Any] = {
    "items": [],
    "fetched_at": 0.0,
}
_fallback_muted: bool = False
_fallback_deafened: bool = False
_cached_incoming_call: Dict[str, Any] = {
    "active": False,
    "caller_name": None,
    "channel_id": None,
    "updated_at": 0.0,
}

# Prototipos Win32 de 64-bit configurados una sola vez
_win32_configured = False
_win32_config_lock = threading.Lock()


class DiscordRpcError(Exception):
    """Error controlado en operaciones de integración con Discord."""
    pass


def _ensure_win32_pipe_prototypes() -> None:
    """Configura argtypes y restype de 64-bit en kernel32 para evitar truncamiento de HANDLE."""
    global _win32_configured
    if sys.platform != "win32" or _win32_configured:
        return
    with _win32_config_lock:
        if _win32_configured:
            return
        k32 = ctypes.windll.kernel32
        k32.WaitNamedPipeW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD]
        k32.WaitNamedPipeW.restype = wintypes.BOOL

        k32.CreateFileW.argtypes = [
            wintypes.LPCWSTR,
            wintypes.DWORD,
            wintypes.DWORD,
            wintypes.LPVOID,
            wintypes.DWORD,
            wintypes.DWORD,
            wintypes.HANDLE,
        ]
        k32.CreateFileW.restype = wintypes.HANDLE

        k32.WriteFile.argtypes = [
            wintypes.HANDLE,
            wintypes.LPCVOID,
            wintypes.DWORD,
            ctypes.POINTER(wintypes.DWORD),
            wintypes.LPVOID,
        ]
        k32.WriteFile.restype = wintypes.BOOL

        k32.ReadFile.argtypes = [
            wintypes.HANDLE,
            wintypes.LPVOID,
            wintypes.DWORD,
            ctypes.POINTER(wintypes.DWORD),
            wintypes.LPVOID,
        ]
        k32.ReadFile.restype = wintypes.BOOL

        k32.PeekNamedPipe.argtypes = [
            wintypes.HANDLE,
            wintypes.LPVOID,
            wintypes.DWORD,
            ctypes.POINTER(wintypes.DWORD),
            ctypes.POINTER(wintypes.DWORD),
            ctypes.POINTER(wintypes.DWORD),
        ]
        k32.PeekNamedPipe.restype = wintypes.BOOL

        k32.CloseHandle.argtypes = [wintypes.HANDLE]
        k32.CloseHandle.restype = wintypes.BOOL
        _win32_configured = True


def get_discord_config_path() -> Path:
    """Ruta protegida en el vault del usuario para credenciales opcionales de Discord RPC."""
    appdata = os.environ.get("LOCALAPPDATA") or os.environ.get("APPDATA")
    base = Path(appdata) / "RemoteControler" / "vault" if appdata else Path.home() / ".remotecontroler" / "vault"
    return base / "discord_rpc.dat"


def get_discord_stream_config_path() -> Path:
    """Ruta local segura para preferencias no secretas de transmisión Go Live de Discord."""
    return get_discord_config_path().parent / "discord_stream_config.json"


def validate_and_parse_stream_hotkey(hotkey: str) -> Tuple[str, Tuple[int, ...]]:
    """
    Valida un atajo Go Live contra la lista blanca cerrada de modificadores (ctrl, shift, alt)
    y teclas (f1..f12, a..z, 0..9). Devuelve (atajo_normalizado, tupla_vk_codes).
    """
    if not isinstance(hotkey, str):
        raise ValueError("El atajo de transmisión debe ser una cadena de texto.")
    cleaned = hotkey.strip().lower()
    if not cleaned or len(cleaned) > 32:
        raise ValueError("El atajo de transmisión está vacío o supera la longitud permitida.")
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in cleaned):
        raise ValueError("El atajo de transmisión contiene caracteres de control no permitidos.")

    parts = [p.strip() for p in cleaned.split("+")]
    if len(parts) < 2 or len(parts) > 4 or any(not p for p in parts):
        raise ValueError(
            "Atajo inválido. Usa al menos un modificador (ctrl, shift, alt) + una tecla (ej. ctrl+shift+f9)."
        )

    modifiers_seen: List[str] = []
    main_key: Optional[str] = None

    for token in parts:
        if token in STREAM_HOTKEY_MODIFIER_VKS:
            if main_key is not None:
                raise ValueError("Los modificadores deben ir antes de la tecla principal (ej. ctrl+shift+f9).")
            if token in modifiers_seen:
                raise ValueError(f"Modificador duplicado en el atajo: '{token}'.")
            modifiers_seen.append(token)
        elif token in STREAM_HOTKEY_KEY_VKS:
            if main_key is not None:
                raise ValueError("El atajo solo puede contener una tecla principal además de los modificadores.")
            main_key = token
        else:
            raise ValueError(
                f"Tecla o modificador no permitido en lista blanca: '{token}'. "
                "Solo se admiten ctrl, shift, alt + f1..f12, a..z o 0..9."
            )

    if not modifiers_seen or main_key is None:
        raise ValueError(
            "El atajo debe combinar al menos un modificador (ctrl, shift, alt) y una tecla válida (ej. ctrl+shift+f9)."
        )

    canonical_order = [m for m in ("ctrl", "shift", "alt") if m in modifiers_seen]
    normalized = "+".join([*canonical_order, main_key])
    vk_codes = tuple([*(STREAM_HOTKEY_MODIFIER_VKS[m] for m in canonical_order), STREAM_HOTKEY_KEY_VKS[main_key]])
    return normalized, vk_codes


def _default_stream_config() -> Dict[str, Any]:
    return {
        "stream_hotkey": DEFAULT_STREAM_HOTKEY,
        "preferred_quality": "1080p",
        "preferred_fps": 60,
        "stream_audio": True,
    }


def get_discord_stream_config() -> Dict[str, Any]:
    """Lee la configuración local de transmisión Go Live (valores por defecto seguros si no existe)."""
    cfg = _default_stream_config()
    path = get_discord_stream_config_path()
    if not path.exists():
        return cfg
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(raw, dict):
            return cfg
        if isinstance(raw.get("stream_hotkey"), str):
            try:
                norm_hk, _ = validate_and_parse_stream_hotkey(raw["stream_hotkey"])
                cfg["stream_hotkey"] = norm_hk
            except ValueError as _exc:

                logger.debug("Excepción controlada en discord_rpc: %s", type(_exc).__name__)
        if raw.get("preferred_quality") in ALLOWED_STREAM_QUALITIES:
            cfg["preferred_quality"] = str(raw["preferred_quality"])
        fps_val = raw.get("preferred_fps")
        if not isinstance(fps_val, bool) and fps_val in ALLOWED_STREAM_FPS:
            cfg["preferred_fps"] = int(fps_val)
        if isinstance(raw.get("stream_audio"), bool):
            cfg["stream_audio"] = bool(raw["stream_audio"])
    except Exception as exc:
        logger.warning(f"No se pudo leer configuración de transmisión de Discord: {exc}")
    return cfg


def set_discord_stream_config(
    stream_hotkey: Optional[str] = None,
    preferred_quality: Optional[str] = None,
    preferred_fps: Optional[int] = None,
    stream_audio: Optional[bool] = None,
) -> Dict[str, Any]:
    """Valida y persiste de forma atómica las preferencias no secretas de transmisión Go Live."""
    cfg = get_discord_stream_config()

    if stream_hotkey is not None:
        norm_hk, _ = validate_and_parse_stream_hotkey(stream_hotkey)
        cfg["stream_hotkey"] = norm_hk

    if preferred_quality is not None:
        clean_q = str(preferred_quality).strip().lower()
        if clean_q not in ALLOWED_STREAM_QUALITIES:
            raise ValueError(f"Calidad no permitida: '{preferred_quality}'. Usa 720p, 1080p o source.")
        cfg["preferred_quality"] = clean_q

    if preferred_fps is not None:
        if isinstance(preferred_fps, bool) or preferred_fps not in ALLOWED_STREAM_FPS:
            raise ValueError(f"FPS no permitidos: '{preferred_fps}'. Usa 15, 30 o 60.")
        cfg["preferred_fps"] = int(preferred_fps)

    if stream_audio is not None:
        if not isinstance(stream_audio, bool):
            raise ValueError("stream_audio debe ser booleano.")
        cfg["stream_audio"] = stream_audio

    path = get_discord_stream_config_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_suffix(".tmp")
    tmp_path.write_text(json.dumps(cfg, indent=2, ensure_ascii=False), encoding="utf-8")
    tmp_path.replace(path)
    enforce_restrictive_acls(path)
    return cfg


def set_discord_rpc_credentials(
    client_id: str,
    client_secret: Optional[str] = None,
    access_token: Optional[str] = None,
    refresh_token: Optional[str] = None,
    expires_at: Optional[float] = None,
    redirect_uri: Optional[str] = None,
) -> bool:
    """Guarda cifradas con Windows DPAPI las credenciales y tokens OAuth2 de Discord RPC."""
    clean_id = (client_id or "").strip()
    if not clean_id:
        raise ValueError("client_id no puede estar vacío.")

    existing = get_discord_rpc_credentials() or {}
    clean_secret = (client_secret or "").strip() or None
    clean_token = (access_token or "").strip() or None
    clean_refresh = (refresh_token or "").strip() or None
    clean_redirect = (redirect_uri or existing.get("redirect_uri") or DISCORD_DEFAULT_REDIRECT_URI).strip()

    # Si se actualizó client_id pero no se pasaron tokens nuevos, preservar solo si es el mismo client_id
    if existing.get("client_id") == clean_id:
        if clean_secret is None and client_secret is None:
            clean_secret = existing.get("client_secret")
        if clean_token is None and access_token is None:
            clean_token = existing.get("access_token")
        if clean_refresh is None and refresh_token is None:
            clean_refresh = existing.get("refresh_token")
        if expires_at is None:
            expires_at = existing.get("expires_at")

    payload: Dict[str, Any] = {
        "client_id": clean_id,
        "client_secret": clean_secret,
        "access_token": clean_token,
        "refresh_token": clean_refresh,
        "expires_at": float(expires_at) if expires_at is not None else None,
        "redirect_uri": clean_redirect or DISCORD_DEFAULT_REDIRECT_URI,
    }
    raw = json.dumps(payload).encode("utf-8")
    encrypted = protect_bytes(raw, optional_entropy=DISCORD_DPAPI_ENTROPY)

    cfg_path = get_discord_config_path()
    cfg_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = cfg_path.with_suffix(".tmp")
    tmp_path.write_bytes(encrypted)
    tmp_path.replace(cfg_path)
    enforce_restrictive_acls(cfg_path)

    # Reiniciar sesión RPC activa para que adopte las credenciales actualizadas de inmediato
    _rpc_client.reset_session()
    return True


def get_discord_rpc_credentials() -> Optional[Dict[str, Any]]:
    """Recupera las credenciales RPC de Discord descifradas con DPAPI (o None si no configuradas)."""
    cfg_path = get_discord_config_path()
    if not cfg_path.exists():
        return None
    try:
        encrypted = cfg_path.read_bytes()
        if not encrypted:
            return None
        decrypted = unprotect_bytes(encrypted, optional_entropy=DISCORD_DPAPI_ENTROPY)
        data = json.loads(decrypted.decode("utf-8"))
        if isinstance(data, dict) and data.get("client_id"):
            exp_raw = data.get("expires_at")
            exp_val: Optional[float] = None
            if isinstance(exp_raw, (int, float)):
                exp_val = float(exp_raw)
            return {
                "client_id": str(data["client_id"]).strip(),
                "client_secret": (str(data["client_secret"]).strip() or None) if data.get("client_secret") else None,
                "access_token": (str(data["access_token"]).strip() or None) if data.get("access_token") else None,
                "refresh_token": (str(data["refresh_token"]).strip() or None) if data.get("refresh_token") else None,
                "expires_at": exp_val,
                "redirect_uri": str(data.get("redirect_uri") or DISCORD_DEFAULT_REDIRECT_URI).strip(),
            }
    except Exception as e:
        logger.debug("No se pudieron leer credenciales DPAPI de Discord RPC: %s", e)
    return None


def has_discord_rpc_credentials() -> bool:
    """Indica si el usuario configuró credenciales locales de Discord RPC."""
    return get_discord_rpc_credentials() is not None


def has_discord_oauth_tokens() -> bool:
    """Indica si existen tokens OAuth2 reales de Discord persistidos y legibles en DPAPI."""
    creds = get_discord_rpc_credentials()
    return bool(creds and (creds.get("access_token") or creds.get("refresh_token")))


def reload_discord_rpc_client(prewarm: bool = True) -> bool:
    """
    Recarga en caliente la instancia singleton `_rpc_client` usada por el servidor WebSocket
    limpiando cualquier backoff de error previo y, si Discord está abierto con tokens válidos,
    pre-estableciendo la sesión IPC autenticada sin reiniciar el Host.
    """
    _rpc_client.reset_session()
    creds = get_discord_rpc_credentials()
    if not creds or not (creds.get("access_token") or creds.get("refresh_token")):
        return False
    if prewarm and is_discord_process_running():
        try:
            with _rpc_client._lock:
                return _rpc_client._ensure_connected_locked(creds, timeout_seconds=1.5)
        except Exception as exc:
            logger.debug("Precalentamiento best-effort de Discord RPC omitido: %s", exc)
            return False
    return True


def disconnect_discord_rpc() -> None:
    """Cierra limpiamente cualquier conexión IPC persistente activa con Discord."""
    _rpc_client.reset_session()


def clear_discord_rpc_credentials() -> None:
    """Sobrescribe y elimina de forma segura el archivo de credenciales Discord RPC."""
    _rpc_client.reset_session()
    cfg_path = get_discord_config_path()
    if cfg_path.exists():
        try:
            size = cfg_path.stat().st_size
            if size > 0:
                cfg_path.write_bytes(b"\x00" * size)
        except OSError as _exc:

            logger.debug("Excepción controlada en discord_rpc: %s", type(_exc).__name__)
        try:
            cfg_path.unlink(missing_ok=True)
        except OSError as _exc:

            logger.debug("Excepción controlada en discord_rpc: %s", type(_exc).__name__)


def is_discord_process_running() -> bool:
    """Detecta rápidamente si Discord está en ejecución sin lanzar excepciones por AccessDenied."""
    try:
        for proc in psutil.process_iter(["name"]):
            try:
                name = str(proc.info.get("name") or "").strip().lower()
                if name in DISCORD_PROCESS_NAMES:
                    return True
            except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError):
                continue
    except Exception as _exc:

        logger.debug("Excepción controlada en discord_rpc: %s", type(_exc).__name__)
    return False


def _extract_participant_entry(
    entry: Dict[str, Any],
    speaking_user_ids: Optional[Set[str]] = None,
) -> Optional[Dict[str, Any]]:
    """Normaliza un elemento de voice_states de Discord RPC a formato estable."""
    if not isinstance(entry, dict):
        return None
    user = entry.get("user") if isinstance(entry.get("user"), dict) else {}
    vs = entry.get("voice_state") if isinstance(entry.get("voice_state"), dict) else {}

    display_name = (
        entry.get("nick")
        or user.get("global_name")
        or user.get("username")
        or "Usuario"
    )
    uid = str(user.get("id") or entry.get("user_id") or display_name).strip()
    is_muted = bool(
        vs.get("mute")
        or vs.get("self_mute")
        or vs.get("suppress")
        or entry.get("mute")
    )
    is_deaf = bool(
        vs.get("deaf")
        or vs.get("self_deaf")
        or entry.get("deaf")
    )
    if is_deaf:
        is_muted = True

    is_speaking_flag = bool(entry.get("speaking", False))
    if speaking_user_ids and uid in speaking_user_ids:
        is_speaking_flag = True
    is_speaking = is_speaking_flag and not is_muted

    return {
        "id": uid,
        "name": str(display_name).strip() or "Usuario",
        "speaking": is_speaking,
        "muted": is_muted,
        "deafened": is_deaf,
    }


def parse_voice_channel_payload(
    channel_data: Optional[Dict[str, Any]],
    speaking_user_ids: Optional[Iterable[str]] = None,
) -> Dict[str, Any]:
    """
    Normaliza la respuesta de Discord RPC `GET_SELECTED_VOICE_CHANNEL` en una estructura
    limpia de canal + lista de participantes (con estado de habla, mute y ensordecido).
    """
    if not isinstance(channel_data, dict) or not channel_data.get("id"):
        return {
            "in_voice_channel": False,
            "channel_id": None,
            "channel_name": None,
            "participants": [],
        }

    speaking_set: Set[str] = {str(u) for u in speaking_user_ids} if speaking_user_ids else set()
    channel_id = str(channel_data.get("id"))
    raw_name = channel_data.get("name")
    channel_name = str(raw_name).strip() if raw_name else "Llamada de voz"
    raw_states = channel_data.get("voice_states") or []

    participants_by_id: Dict[str, Dict[str, Any]] = {}
    if isinstance(raw_states, list):
        for entry in raw_states:
            parsed = _extract_participant_entry(entry, speaking_user_ids=speaking_set)
            if parsed is not None:
                participants_by_id[parsed["id"]] = parsed

    participants = list(participants_by_id.values())
    participants.sort(key=lambda p: (not p["speaking"], p["name"].lower()))
    return {
        "in_voice_channel": True,
        "channel_id": channel_id,
        "channel_name": channel_name,
        "participants": participants,
    }


def parse_incoming_call_payload(raw_call: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    """
    Normaliza el estado de llamada entrante.
    Regla estricta: `active` SOLO es True cuando existe una llamada entrante activa real
    con un canal o llamante identificable y no ha caducado.
    """
    if not isinstance(raw_call, dict):
        return {"active": False, "caller_name": None, "channel_id": None}

    updated_at = raw_call.get("updated_at")
    if isinstance(updated_at, (int, float)) and updated_at > 0:
        if (time.monotonic() - float(updated_at)) > INCOMING_CALL_TTL_SECONDS:
            return {"active": False, "caller_name": None, "channel_id": None}

    is_ringing = bool(raw_call.get("active") or raw_call.get("ringing"))
    channel_id = raw_call.get("channel_id")
    caller_name = raw_call.get("caller_name")

    if not caller_name and isinstance(raw_call.get("caller"), dict):
        c = raw_call["caller"]
        caller_name = c.get("global_name") or c.get("username")

    clean_caller = str(caller_name).strip() if caller_name is not None else ""
    clean_ch = str(channel_id).strip() if channel_id is not None else ""

    if not is_ringing or (not clean_ch and not clean_caller):
        return {"active": False, "caller_name": None, "channel_id": None}

    return {
        "active": True,
        "caller_name": clean_caller or "Llamada entrante",
        "channel_id": clean_ch or None,
    }


def _pack_ipc_frame(opcode: int, payload: Dict[str, Any]) -> bytes:
    """Empaqueta una trama binaria estándar de Discord Local IPC (<II + UTF-8 JSON)."""
    body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    return struct.pack("<II", int(opcode), len(body)) + body


def _unpack_ipc_header(header_bytes: bytes) -> Tuple[int, int]:
    """Desempaqueta la cabecera binaria de 8 bytes de Discord Local IPC (<II)."""
    if len(header_bytes) != 8:
        raise DiscordRpcError("Cabecera IPC incompleta (se esperaban 8 bytes).")
    op, length = struct.unpack("<II", header_bytes)
    return int(op), int(length)


def _open_discord_pipe_win32(timeout_seconds: float = 1.0) -> Optional[int]:
    """
    Intenta abrir una tubería nombrada de Discord (\\\\.\\pipe\\discord-ipc-0..9)
    en Windows con timeout corto sin bloquear.
    """
    if sys.platform != "win32":
        return None

    _ensure_win32_pipe_prototypes()
    kernel32 = ctypes.windll.kernel32
    GENERIC_READ = 0x80000000
    GENERIC_WRITE = 0x40000000
    OPEN_EXISTING = 3
    INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value
    per_pipe_wait_ms = max(50, min(int(timeout_seconds * 1000), 200))

    for idx in range(10):
        pipe_name = f"\\\\.\\pipe\\discord-ipc-{idx}"
        try:
            kernel32.WaitNamedPipeW(pipe_name, per_pipe_wait_ms)
            handle = kernel32.CreateFileW(
                pipe_name,
                GENERIC_READ | GENERIC_WRITE,
                0,
                None,
                OPEN_EXISTING,
                0,
                None,
            )
            if handle and handle != INVALID_HANDLE_VALUE:
                return int(handle)
        except Exception:
            continue
    return None


def _pipe_write_all_win32(handle: int, data: bytes) -> bool:
    """Escribe todos los bytes del frame IPC en el handle de la tubería."""
    if sys.platform != "win32" or not handle:
        return False
    _ensure_win32_pipe_prototypes()
    kernel32 = ctypes.windll.kernel32
    view = memoryview(data)
    offset = 0
    total = len(data)
    while offset < total:
        chunk = bytes(view[offset:])
        written = wintypes.DWORD(0)
        ok = kernel32.WriteFile(
            wintypes.HANDLE(handle),
            chunk,
            len(chunk),
            ctypes.byref(written),
            None,
        )
        if not ok or written.value == 0:
            return False
        offset += int(written.value)
    return True


def _pipe_has_data_win32(handle: int) -> Tuple[bool, int]:
    """Comprueba de forma no bloqueante si hay datos disponibles en el pipe."""
    if sys.platform != "win32" or not handle:
        return False, 0
    _ensure_win32_pipe_prototypes()
    kernel32 = ctypes.windll.kernel32
    avail = wintypes.DWORD(0)
    ok = kernel32.PeekNamedPipe(
        wintypes.HANDLE(handle),
        None,
        0,
        None,
        ctypes.byref(avail),
        None,
    )
    if not ok:
        return False, -1
    return True, int(avail.value)


def _pipe_read_exact_win32(handle: int, num_bytes: int, deadline: float) -> Optional[bytes]:
    """Lee exactamente `num_bytes` del pipe manejando lecturas parciales y timeout estricto."""
    if sys.platform != "win32" or not handle or num_bytes <= 0:
        return None
    _ensure_win32_pipe_prototypes()
    kernel32 = ctypes.windll.kernel32
    chunks: List[bytes] = []
    remaining = num_bytes

    while remaining > 0:
        ok_peek, avail = _pipe_has_data_win32(handle)
        if not ok_peek:
            return None
        if avail <= 0:
            if time.monotonic() >= deadline:
                return None
            time.sleep(0.01)
            continue

        to_read = min(remaining, avail)
        buf = ctypes.create_string_buffer(to_read)
        read_now = wintypes.DWORD(0)
        ok_read = kernel32.ReadFile(
            wintypes.HANDLE(handle),
            buf,
            to_read,
            ctypes.byref(read_now),
            None,
        )
        if not ok_read or read_now.value == 0:
            return None
        chunks.append(buf.raw[: read_now.value])
        remaining -= int(read_now.value)

    return b"".join(chunks)


def _pipe_read_frame_win32(handle: int, timeout_seconds: float = 1.5) -> Optional[Tuple[int, Dict[str, Any]]]:
    """Lee una trama completa (opcode, payload_dict) del pipe respondiendo automáticamente a PING."""
    deadline = time.monotonic() + max(0.05, timeout_seconds)
    while time.monotonic() < deadline:
        hdr = _pipe_read_exact_win32(handle, 8, deadline)
        if hdr is None:
            return None
        resp_op, resp_len = _unpack_ipc_header(hdr)
        if resp_len <= 0 or resp_len > MAX_IPC_FRAME_BYTES:
            return None

        body = _pipe_read_exact_win32(handle, resp_len, deadline)
        if body is None:
            return None

        try:
            parsed = json.loads(body.decode("utf-8", errors="replace"))
        except Exception:
            return None

        if not isinstance(parsed, dict):
            return None

        if resp_op == IPC_OP_PING:
            _pipe_write_all_win32(handle, _pack_ipc_frame(IPC_OP_PONG, parsed))
            continue

        return resp_op, parsed
    return None


def _pipe_write_and_read_win32(
    handle: int,
    opcode: int,
    payload: Dict[str, Any],
    timeout_seconds: float = 1.5,
) -> Optional[Dict[str, Any]]:
    """Escribe un frame IPC en el handle del pipe y lee la respuesta con timeout acotado."""
    if sys.platform != "win32":
        return None
    if not _pipe_write_all_win32(handle, _pack_ipc_frame(opcode, payload)):
        return None
    res = _pipe_read_frame_win32(handle, timeout_seconds=timeout_seconds)
    if res is None:
        return None
    resp_op, data = res
    if resp_op == IPC_OP_CLOSE:
        return None
    return data


def _close_pipe_win32(handle: int, send_close_frame: bool = False) -> None:
    """Cierra limpiamente el handle de la tubería nombrada sin lanzar excepciones."""
    if sys.platform == "win32" and handle:
        _ensure_win32_pipe_prototypes()
        if send_close_frame:
            try:
                _pipe_write_all_win32(handle, _pack_ipc_frame(IPC_OP_CLOSE, {}))
            except Exception as _exc:

                logger.debug("Excepción controlada en discord_rpc: %s", type(_exc).__name__)
        try:
            ctypes.windll.kernel32.CloseHandle(wintypes.HANDLE(handle))
        except Exception as _exc:

            logger.debug("Excepción controlada en discord_rpc: %s", type(_exc).__name__)


def _oauth2_token_request(form_fields: Dict[str, str], timeout_seconds: float = 10.0) -> Dict[str, Any]:
    """Ejecuta una petición HTTPS controlada contra el endpoint OAuth2 oficial de Discord."""
    parsed = urllib.parse.urlparse(DISCORD_OAUTH_TOKEN_URL)
    if parsed.scheme != "https" or parsed.netloc != "discord.com":
        raise DiscordRpcError("Endpoint OAuth2 de Discord inválido.")

    encoded = urllib.parse.urlencode(form_fields).encode("utf-8")
    req = urllib.request.Request(
        DISCORD_OAUTH_TOKEN_URL,
        data=encoded,
        headers={
            "Content-Type": "application/x-www-form-urlencoded",
            "User-Agent": "SecureDeck-Host/1.0",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout_seconds) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            data = json.loads(raw)
            if not isinstance(data, dict) or not data.get("access_token"):
                raise DiscordRpcError("Discord OAuth2 no devolvió un access_token válido.")
            return data
    except urllib.error.HTTPError as e:
        err_hint = ""
        try:
            err_raw = e.read().decode("utf-8", errors="replace")
            err_json = json.loads(err_raw)
            if isinstance(err_json, dict):
                code_str = str(err_json.get("error") or "").strip()
                desc_str = str(err_json.get("error_description") or "").strip()
                parts = [p for p in (code_str, desc_str) if p]
                if parts:
                    err_hint = f" ({': '.join(parts)[:160]})"
        except Exception as parse_exc:
            logger.debug("No se pudo parsear cuerpo de error OAuth2 Discord: %s", type(parse_exc).__name__)
        raise DiscordRpcError(
            f"Discord OAuth2 rechazó la solicitud (HTTP {e.code}){err_hint}. "
            "Verifica Client ID, Client Secret y Redirect URI en Discord Developer Portal."
        ) from e
    except urllib.error.URLError as e:
        raise DiscordRpcError(f"No se pudo conectar con Discord OAuth2: {e.reason}") from e
    except DiscordRpcError:
        raise
    except Exception as e:
        raise DiscordRpcError(f"Error procesando respuesta OAuth2 de Discord: {e}") from e


def exchange_oauth2_code(
    client_id: str,
    client_secret: str,
    code: str,
    redirect_uri: str = DISCORD_DEFAULT_REDIRECT_URI,
    timeout_seconds: float = 10.0,
) -> Dict[str, Any]:
    """Canjea un authorization code obtenido por IPC AUTHORIZE por access_token + refresh_token."""
    data = _oauth2_token_request(
        {
            "client_id": client_id.strip(),
            "client_secret": client_secret.strip(),
            "grant_type": "authorization_code",
            "code": code.strip(),
            "redirect_uri": (redirect_uri or DISCORD_DEFAULT_REDIRECT_URI).strip(),
        },
        timeout_seconds=timeout_seconds,
    )
    expires_in = float(data.get("expires_in") or 604800)
    return {
        "access_token": str(data["access_token"]).strip(),
        "refresh_token": str(data.get("refresh_token") or "").strip() or None,
        "expires_at": time.time() + max(60.0, expires_in - 60.0),
    }


def refresh_oauth2_token(
    client_id: str,
    client_secret: str,
    refresh_token: str,
    timeout_seconds: float = 10.0,
) -> Optional[Dict[str, Any]]:
    """Refresca un access_token caducado sin pedir nueva autorización al usuario."""
    if not client_id or not client_secret or not refresh_token:
        return None
    try:
        data = _oauth2_token_request(
            {
                "client_id": client_id.strip(),
                "client_secret": client_secret.strip(),
                "grant_type": "refresh_token",
                "refresh_token": refresh_token.strip(),
            },
            timeout_seconds=timeout_seconds,
        )
        expires_in = float(data.get("expires_in") or 604800)
        return {
            "access_token": str(data["access_token"]).strip(),
            "refresh_token": str(data.get("refresh_token") or refresh_token).strip() or None,
            "expires_at": time.time() + max(60.0, expires_in - 60.0),
        }
    except Exception as e:
        logger.warning("No se pudo refrescar el token OAuth2 de Discord: %s", e)
        return None


def _is_incoming_call_notification(data: Dict[str, Any]) -> bool:
    """Determina estrictamente si una notificación IPC corresponde a una llamada entrante real."""
    if not isinstance(data, dict):
        return False
    channel_id = data.get("channel_id")
    if not channel_id:
        return False
    if data.get("ringing") is True or data.get("is_call") is True:
        return True
    msg = data.get("message") if isinstance(data.get("message"), dict) else {}
    # Discord message type 3 == CALL
    if msg.get("type") == 3:
        return True
    body_text = " ".join(
        str(x or "").lower()
        for x in (data.get("title"), data.get("body"), msg.get("content"))
    )
    call_keywords = ("calling", "incoming call", "llamada entrante", "te está llamando", "started a call", "inició una llamada")
    return any(kw in body_text for kw in call_keywords)


class DiscordRpcClient:
    """
    Cliente persistente y thread-safe de Discord Local IPC / RPC.
    Mantiene una conexión abierta sobre \\\\.\\pipe\\discord-ipc-0..9, suscribe eventos
    en vivo (SPEAKING_START/STOP, VOICE_STATE_*, VOICE_SETTINGS_UPDATE, VOICE_CHANNEL_SELECT,
    NOTIFICATION_CREATE) y reconecta automáticamente si Discord se reinicia.
    """

    def __init__(self) -> None:
        self._lock = threading.RLock()
        self._handle: Optional[int] = None
        self._connected_client_id: Optional[str] = None
        self._authenticated: bool = False
        self._last_error: Optional[str] = None
        self._last_auth_fail_ts: float = 0.0

        # Estado en vivo mantenido por eventos IPC
        self._mute: bool = False
        self._deaf: bool = False
        self._subscribed_channel_id: Optional[str] = None
        self._channel_name: Optional[str] = None
        self._voice_states: Dict[str, Dict[str, Any]] = {}
        self._speaking_users: Set[str] = set()
        # Instantánea sin bloqueo para comprobaciones rápidas en acciones Win32 locales (ej. Go Live)
        self.rpc_connected_snapshot: bool = False
        self.in_voice_channel_snapshot: bool = False

    @property
    def is_connected(self) -> bool:
        with self._lock:
            return self._handle is not None and self._authenticated

    @property
    def last_error(self) -> Optional[str]:
        with self._lock:
            return self._last_error

    def get_speaking_user_ids(self) -> Set[str]:
        with self._lock:
            return set(self._speaking_users)

    def reset_session(self) -> None:
        """Cierra la conexión activa y limpia el estado en caché (ej. tras cambio de credenciales)."""
        with self._lock:
            self._disconnect_locked(send_close=True)
            self._last_auth_fail_ts = 0.0
            self._last_error = None

    def _disconnect_locked(self, send_close: bool = False) -> None:
        if self._handle is not None:
            _close_pipe_win32(self._handle, send_close_frame=send_close)
            self._handle = None
        self._connected_client_id = None
        self._authenticated = False
        self._subscribed_channel_id = None
        self._channel_name = None
        self._voice_states.clear()
        self._speaking_users.clear()
        self.rpc_connected_snapshot = False
        self.in_voice_channel_snapshot = False

    def _handle_event_locked(self, frame: Dict[str, Any]) -> None:
        """Procesa un evento DISPATCH recibido por la tubería IPC de Discord."""
        global _cached_incoming_call
        evt = str(frame.get("evt") or "").upper()
        data = frame.get("data")
        if not isinstance(data, dict):
            return

        if evt == "VOICE_SETTINGS_UPDATE":
            self._mute = bool(data.get("mute", self._mute))
            self._deaf = bool(data.get("deaf", self._deaf))

        elif evt == "VOICE_CHANNEL_SELECT":
            new_ch = data.get("channel_id")
            new_ch_str = str(new_ch) if new_ch else None
            if new_ch_str != self._subscribed_channel_id:
                old_ch = self._subscribed_channel_id
                self._speaking_users.clear()
                self._voice_states.clear()
                if old_ch:
                    self._unsubscribe_channel_events_locked(old_ch)
                self._subscribed_channel_id = None
                self.in_voice_channel_snapshot = bool(new_ch_str)
                if new_ch_str:
                    with _state_lock:
                        _cached_incoming_call = {
                            "active": False,
                            "caller_name": None,
                            "channel_id": None,
                            "updated_at": 0.0,
                        }
                    self._subscribe_channel_events_locked(new_ch_str)
                else:
                    self._channel_name = None

        elif evt in ("VOICE_STATE_CREATE", "VOICE_STATE_UPDATE"):
            parsed = _extract_participant_entry(data, speaking_user_ids=self._speaking_users)
            if parsed is not None:
                if parsed["muted"]:
                    self._speaking_users.discard(parsed["id"])
                    parsed["speaking"] = False
                self._voice_states[parsed["id"]] = parsed

        elif evt == "VOICE_STATE_DELETE":
            user = data.get("user") if isinstance(data.get("user"), dict) else {}
            uid = str(user.get("id") or data.get("user_id") or "").strip()
            if uid:
                self._voice_states.pop(uid, None)
                self._speaking_users.discard(uid)

        elif evt == "SPEAKING_START":
            uid = str(data.get("user_id") or "").strip()
            if uid:
                self._speaking_users.add(uid)
                if uid in self._voice_states and not self._voice_states[uid].get("muted"):
                    self._voice_states[uid]["speaking"] = True

        elif evt == "SPEAKING_STOP":
            uid = str(data.get("user_id") or "").strip()
            if uid:
                self._speaking_users.discard(uid)
                if uid in self._voice_states:
                    self._voice_states[uid]["speaking"] = False

        elif evt == "NOTIFICATION_CREATE":
            if _is_incoming_call_notification(data):
                caller = data.get("title")
                if not caller and isinstance(data.get("message"), dict):
                    author = data["message"].get("author")
                    if isinstance(author, dict):
                        caller = author.get("global_name") or author.get("username")
                with _state_lock:
                    _cached_incoming_call = {
                        "active": True,
                        "caller_name": str(caller or "Llamada entrante").strip(),
                        "channel_id": str(data.get("channel_id")),
                        "updated_at": time.monotonic(),
                    }

    def _drain_events_locked(self, max_frames: int = 32) -> bool:
        """Drena eventos pendientes en el pipe sin bloquear. Retorna False si el pipe cayó."""
        if self._handle is None:
            return False
        for _ in range(max_frames):
            ok_peek, avail = _pipe_has_data_win32(self._handle)
            if not ok_peek:
                self._disconnect_locked(send_close=False)
                return False
            if avail < 8:
                return True
            frame_res = _pipe_read_frame_win32(self._handle, timeout_seconds=0.2)
            if frame_res is None:
                self._disconnect_locked(send_close=False)
                return False
            op, payload = frame_res
            if op == IPC_OP_CLOSE:
                self._disconnect_locked(send_close=False)
                return False
            self._handle_event_locked(payload)
        return True

    def _send_command_locked(
        self,
        cmd: str,
        args: Dict[str, Any],
        evt: Optional[str] = None,
        timeout_seconds: float = 1.5,
    ) -> Optional[Dict[str, Any]]:
        """Envía un comando IPC emparejando exactamente por `nonce` mientras procesa eventos."""
        if self._handle is None:
            return None

        nonce = secrets.token_hex(8)
        body: Dict[str, Any] = {
            "cmd": cmd,
            "args": args,
            "nonce": nonce,
        }
        if evt is not None:
            body["evt"] = evt

        if not _pipe_write_all_win32(self._handle, _pack_ipc_frame(IPC_OP_FRAME, body)):
            self._disconnect_locked(send_close=False)
            return None

        deadline = time.monotonic() + max(0.2, timeout_seconds)
        while time.monotonic() < deadline:
            remaining = max(0.05, deadline - time.monotonic())
            res = _pipe_read_frame_win32(self._handle, timeout_seconds=remaining)
            if res is None:
                # Si el pipe se cerró o venció el timeout
                ok_peek, _ = _pipe_has_data_win32(self._handle)
                if not ok_peek:
                    self._disconnect_locked(send_close=False)
                return None

            op, payload = res
            if op == IPC_OP_CLOSE:
                self._disconnect_locked(send_close=False)
                return None

            if payload.get("nonce") == nonce:
                return payload

            # Es un evento asíncrono recibido antes de nuestra respuesta
            self._handle_event_locked(payload)

        return None

    def _subscribe_base_events_locked(self) -> None:
        """Suscribe eventos globales de voz y notificaciones (best-effort sin romper sesión)."""
        for evt_name in ("VOICE_SETTINGS_UPDATE", "VOICE_CHANNEL_SELECT"):
            self._send_command_locked("SUBSCRIBE", {}, evt=evt_name, timeout_seconds=0.8)
        # NOTIFICATION_CREATE puede requerir scope adicional; intentamos sin fallar si Discord lo rechaza
        self._send_command_locked("SUBSCRIBE", {}, evt="NOTIFICATION_CREATE", timeout_seconds=0.6)

    def _subscribe_channel_events_locked(self, channel_id: str) -> None:
        """Suscribe eventos de participantes y habla para el canal de voz activo."""
        if not channel_id or self._handle is None:
            return
        self._subscribed_channel_id = channel_id
        for evt_name in (
            "VOICE_STATE_CREATE",
            "VOICE_STATE_UPDATE",
            "VOICE_STATE_DELETE",
            "SPEAKING_START",
            "SPEAKING_STOP",
        ):
            self._send_command_locked(
                "SUBSCRIBE",
                {"channel_id": channel_id},
                evt=evt_name,
                timeout_seconds=0.6,
            )

    def _unsubscribe_channel_events_locked(self, channel_id: str) -> None:
        """Cancela suscripciones del canal de voz anterior."""
        if not channel_id or self._handle is None:
            return
        for evt_name in (
            "VOICE_STATE_CREATE",
            "VOICE_STATE_UPDATE",
            "VOICE_STATE_DELETE",
            "SPEAKING_START",
            "SPEAKING_STOP",
        ):
            self._send_command_locked(
                "UNSUBSCRIBE",
                {"channel_id": channel_id},
                evt=evt_name,
                timeout_seconds=0.4,
            )

    def _ensure_connected_locked(
        self,
        creds: Dict[str, Any],
        timeout_seconds: float = 1.5,
    ) -> bool:
        """Garantiza conexión IPC activa y autenticada con refresco automático de token."""
        client_id = str(creds.get("client_id") or "").strip()
        if not client_id:
            self._last_error = "Falta Client ID de Discord RPC."
            return False

        # Si ya está conectado al mismo client_id, verificar salud drenando eventos
        if self._handle is not None and self._authenticated and self._connected_client_id == client_id:
            if self._drain_events_locked():
                return True

        # Evitar martillear el pipe si acaba de fallar la autenticación hace <3s
        if self._last_auth_fail_ts and (time.monotonic() - self._last_auth_fail_ts) < AUTH_FAILURE_BACKOFF_SECONDS:
            return False

        self._disconnect_locked(send_close=False)

        token = creds.get("access_token")
        refresh_tok = creds.get("refresh_token")
        client_secret = creds.get("client_secret")
        expires_at = creds.get("expires_at")

        # Refrescar silenciosamente si el token está caducado o ausente pero hay refresh_token
        needs_refresh = (
            (not token or (isinstance(expires_at, (int, float)) and time.time() >= float(expires_at)))
            and bool(refresh_tok)
            and bool(client_secret)
        )
        if needs_refresh and client_secret and refresh_tok:
            refreshed = refresh_oauth2_token(client_id, client_secret, refresh_tok)
            if refreshed and refreshed.get("access_token"):
                token = refreshed["access_token"]
                set_discord_rpc_credentials(
                    client_id=client_id,
                    client_secret=client_secret,
                    access_token=token,
                    refresh_token=refreshed.get("refresh_token") or refresh_tok,
                    expires_at=refreshed.get("expires_at"),
                    redirect_uri=creds.get("redirect_uri"),
                )

        if not token:
            self._last_error = "Falta autorizar el acceso RPC desde el panel del Host."
            self._last_auth_fail_ts = time.monotonic()
            return False

        handle = _open_discord_pipe_win32(timeout_seconds=min(timeout_seconds, 1.0))
        if not handle:
            self._last_error = "No se encontró ninguna tubería IPC de Discord activa."
            self._last_auth_fail_ts = time.monotonic()
            return False

        self._handle = handle
        hs = _pipe_write_and_read_win32(
            handle,
            IPC_OP_HANDSHAKE,
            {"v": 1, "client_id": client_id},
            timeout_seconds=timeout_seconds,
        )
        if not isinstance(hs, dict) or hs.get("evt") == "ERROR":
            self._last_error = "Handshake IPC rechazado por Discord (verifica tu Client ID)."
            self._disconnect_locked(send_close=False)
            self._last_auth_fail_ts = time.monotonic()
            return False

        auth_resp = self._send_command_locked(
            "AUTHENTICATE",
            {"access_token": token},
            timeout_seconds=timeout_seconds,
        )

        # Si el token caducó o fue revocado y tenemos refresh_token, refrescar y reintentar 1 vez
        if (not isinstance(auth_resp, dict) or auth_resp.get("evt") == "ERROR") and refresh_tok and client_secret:
            refreshed = refresh_oauth2_token(client_id, client_secret, refresh_tok)
            if refreshed and refreshed.get("access_token"):
                token = refreshed["access_token"]
                # Guardar sin recursión de reset_session
                raw_payload = {
                    "client_id": client_id,
                    "client_secret": client_secret,
                    "access_token": token,
                    "refresh_token": refreshed.get("refresh_token") or refresh_tok,
                    "expires_at": refreshed.get("expires_at"),
                    "redirect_uri": creds.get("redirect_uri") or DISCORD_DEFAULT_REDIRECT_URI,
                }
                try:
                    cfg_path = get_discord_config_path()
                    cfg_path.parent.mkdir(parents=True, exist_ok=True)
                    encrypted = protect_bytes(
                        json.dumps(raw_payload).encode("utf-8"),
                        optional_entropy=DISCORD_DPAPI_ENTROPY,
                    )
                    tmp_path = cfg_path.with_suffix(".tmp")
                    tmp_path.write_bytes(encrypted)
                    tmp_path.replace(cfg_path)
                    enforce_restrictive_acls(cfg_path)
                except Exception as e:
                    logger.debug("No se pudo persistir token refrescado: %s", e)

                if self._handle is None:
                    self._handle = _open_discord_pipe_win32(timeout_seconds=min(timeout_seconds, 1.0))
                    if self._handle:
                        _pipe_write_and_read_win32(
                            self._handle,
                            IPC_OP_HANDSHAKE,
                            {"v": 1, "client_id": client_id},
                            timeout_seconds=timeout_seconds,
                        )
                if self._handle is not None:
                    auth_resp = self._send_command_locked(
                        "AUTHENTICATE",
                        {"access_token": token},
                        timeout_seconds=timeout_seconds,
                    )

        if not isinstance(auth_resp, dict) or auth_resp.get("evt") == "ERROR":
            err_msg = ""
            if isinstance(auth_resp, dict) and isinstance(auth_resp.get("data"), dict):
                err_msg = str(auth_resp["data"].get("message") or "")
            self._last_error = f"Autenticación RPC fallida{': ' + err_msg if err_msg else ''}. Reautoriza Discord RPC en el Host."
            self._disconnect_locked(send_close=True)
            self._last_auth_fail_ts = time.monotonic()
            return False

        self._connected_client_id = client_id
        self._authenticated = True
        self.rpc_connected_snapshot = True
        self._last_error = None
        self._last_auth_fail_ts = 0.0
        self._subscribe_base_events_locked()
        return True

    def sync_channel_subscription(self, channel_id: Optional[str]) -> None:
        """Asegura que las suscripciones SPEAKING/VOICE_STATE coincidan con el canal activo."""
        with self._lock:
            clean_ch = str(channel_id) if channel_id else None
            self.in_voice_channel_snapshot = bool(clean_ch)
            if not self.is_connected:
                return
            if clean_ch == self._subscribed_channel_id:
                return
            if self._subscribed_channel_id:
                self._unsubscribe_channel_events_locked(self._subscribed_channel_id)
                self._subscribed_channel_id = None
                self._speaking_users.clear()
                self._voice_states.clear()
            if clean_ch:
                self._subscribe_channel_events_locked(clean_ch)

    def execute_commands(
        self,
        creds: Dict[str, Any],
        commands: List[Tuple[str, Dict[str, Any]]],
        timeout_seconds: float = 1.5,
    ) -> Optional[List[Optional[Dict[str, Any]]]]:
        """Ejecuta una lista de comandos sobre la sesión persistente, con 1 reintento automático."""
        with self._lock:
            for attempt in range(2):
                if not self._ensure_connected_locked(creds, timeout_seconds=timeout_seconds):
                    return None
                self._drain_events_locked()

                results: List[Optional[Dict[str, Any]]] = []
                pipe_dropped = False
                for cmd_name, args in commands:
                    resp = self._send_command_locked(
                        cmd_name,
                        args,
                        timeout_seconds=timeout_seconds,
                    )
                    if resp is None and self._handle is None:
                        pipe_dropped = True
                        break
                    results.append(resp)

                if not pipe_dropped:
                    return results

                # Si el pipe se rompió (ej. Discord reiniciado), reintentar una vez
                if attempt == 0:
                    self._last_auth_fail_ts = 0.0
                    continue
            return None


# Instancia singleton del cliente persistente de Discord RPC
_rpc_client = DiscordRpcClient()


def _rpc_session_exchange(
    creds: Dict[str, Any],
    commands: List[Tuple[str, Dict[str, Any]]],
    timeout_seconds: float = 1.5,
) -> Optional[List[Optional[Dict[str, Any]]]]:
    """
    Ejecuta comandos RPC sobre el cliente persistente de Discord Local IPC
    (con Handshake, AUTHENTICATE, refresco OAuth2 y reconexión automática).
    """
    return _rpc_client.execute_commands(
        creds=creds,
        commands=commands,
        timeout_seconds=timeout_seconds,
    )


def authorize_discord_rpc(
    client_id: str,
    client_secret: str,
    redirect_uri: str = DISCORD_DEFAULT_REDIRECT_URI,
    timeout_seconds: float = 45.0,
) -> Dict[str, Any]:
    """
    Ejecuta el flujo OAuth2 / RPC completo contra Discord Desktop:
    1. HANDSHAKE con `client_id`
    2. AUTHORIZE con scopes `rpc`, `rpc.voice.read`, `rpc.voice.write` (muestra diálogo nativo en Discord)
    3. Intercambio del `code` por `access_token` + `refresh_token` en Discord OAuth2
    4. AUTHENTICATE de verificación y persistencia cifrada en Windows DPAPI.
    """
    clean_id = (client_id or "").strip()
    clean_secret = (client_secret or "").strip()
    clean_redirect = (redirect_uri or DISCORD_DEFAULT_REDIRECT_URI).strip()

    if not clean_id:
        raise ValueError("Client ID no puede estar vacío.")
    if not clean_secret:
        raise ValueError("Client Secret es obligatorio para completar la autorización OAuth2.")
    if not is_discord_process_running():
        raise DiscordRpcError("Abre Discord en el PC antes de iniciar la autorización RPC.")

    _rpc_client.reset_session()
    handle = _open_discord_pipe_win32(timeout_seconds=1.5)
    if not handle:
        raise DiscordRpcError("No se pudo abrir la tubería IPC de Discord. Asegúrate de que Discord esté abierto.")

    try:
        hs = _pipe_write_and_read_win32(
            handle,
            IPC_OP_HANDSHAKE,
            {"v": 1, "client_id": clean_id},
            timeout_seconds=2.0,
        )
        if not isinstance(hs, dict) or hs.get("evt") == "ERROR":
            raise DiscordRpcError("Discord rechazó el Handshake IPC. Verifica que el Client ID sea correcto.")

        nonce = secrets.token_hex(8)
        auth_req = {
            "cmd": "AUTHORIZE",
            "args": {
                "client_id": clean_id,
                "scopes": list(DISCORD_RPC_SCOPES),
            },
            "nonce": nonce,
        }
        if not _pipe_write_all_win32(handle, _pack_ipc_frame(IPC_OP_FRAME, auth_req)):
            raise DiscordRpcError("No se pudo enviar la solicitud AUTHORIZE a Discord.")

        deadline = time.monotonic() + max(5.0, timeout_seconds)
        auth_resp: Optional[Dict[str, Any]] = None
        while time.monotonic() < deadline:
            res = _pipe_read_frame_win32(handle, timeout_seconds=max(0.2, deadline - time.monotonic()))
            if res is None:
                break
            op, payload = res
            if op == IPC_OP_CLOSE:
                break
            if payload.get("nonce") == nonce:
                auth_resp = payload
                break

        if not isinstance(auth_resp, dict):
            raise DiscordRpcError("Tiempo agotado esperando que aceptes la autorización en Discord.")
        if auth_resp.get("evt") == "ERROR":
            err_data = auth_resp.get("data") if isinstance(auth_resp.get("data"), dict) else {}
            raise DiscordRpcError(
                f"Autorización rechazada en Discord: {err_data.get('message') or 'Cancelado por el usuario.'}"
            )

        code = (auth_resp.get("data") or {}).get("code") if isinstance(auth_resp.get("data"), dict) else None
        if not code:
            raise DiscordRpcError("Discord no devolvió un código de autorización válido.")

        token_info = exchange_oauth2_code(
            client_id=clean_id,
            client_secret=clean_secret,
            code=str(code),
            redirect_uri=clean_redirect,
        )

        verify_resp = _pipe_write_and_read_win32(
            handle,
            IPC_OP_FRAME,
            {
                "cmd": "AUTHENTICATE",
                "args": {"access_token": token_info["access_token"]},
                "nonce": secrets.token_hex(8),
            },
            timeout_seconds=3.0,
        )
        if not isinstance(verify_resp, dict) or verify_resp.get("evt") == "ERROR":
            raise DiscordRpcError("El token OAuth2 obtenido no superó AUTHENTICATE en Discord.")

        set_discord_rpc_credentials(
            client_id=clean_id,
            client_secret=clean_secret,
            access_token=token_info["access_token"],
            refresh_token=token_info.get("refresh_token"),
            expires_at=token_info.get("expires_at"),
            redirect_uri=clean_redirect,
        )

        # Verificación real de persistencia en DPAPI antes de declarar éxito
        persisted = get_discord_rpc_credentials()
        if not persisted or not persisted.get("access_token"):
            raise DiscordRpcError(
                "El intercambio OAuth2 completó, pero no se pudo verificar la persistencia cifrada del token en DPAPI."
            )

        user_info = ((verify_resp.get("data") or {}).get("user") or {}) if isinstance(verify_resp.get("data"), dict) else {}
        username = user_info.get("global_name") or user_info.get("username") or "Usuario"
        return {
            "status": "success",
            "authorized": True,
            "username": str(username),
        }
    finally:
        _close_pipe_win32(handle, send_close_frame=True)


def _find_discord_window_hwnd() -> Optional[int]:
    """Busca el HWND principal visible de Discord en Windows (o None si está minimizado a bandeja)."""
    if sys.platform != "win32":
        return None
    discord_pids: Set[int] = set()
    try:
        for proc in psutil.process_iter(["pid", "name"]):
            try:
                name = str(proc.info.get("name") or "").strip().lower()
                if name in DISCORD_PROCESS_NAMES:
                    discord_pids.add(int(proc.info["pid"]))
            except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError):
                continue
    except Exception:
        return None

    if not discord_pids:
        return None

    user32 = ctypes.windll.user32
    WNDENUMPROC = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
    found_hwnd: List[int] = []

    def _enum_cb(hwnd: int, _lparam: int) -> bool:
        try:
            if not user32.IsWindowVisible(hwnd):
                return True
            pid = wintypes.DWORD(0)
            user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid))
            if int(pid.value) in discord_pids:
                length = user32.GetWindowTextLengthW(hwnd)
                if length > 0:
                    found_hwnd.append(int(hwnd))
                    return False
        except Exception as _exc:

            logger.debug("Excepción controlada en discord_rpc: %s", type(_exc).__name__)
        return True

    try:
        user32.EnumWindows(WNDENUMPROC(_enum_cb), 0)
    except Exception:
        return None

    return found_hwnd[0] if found_hwnd else None


def _send_raw_hotkey_win32(
    vk_codes: Tuple[int, ...],
    hold_seconds: float = HOTKEY_HOLD_SECONDS,
) -> None:
    """
    Envía una combinación de teclas mediante Win32 SendInput con hardware ScanCodes reales
    sobre la ventana actualmente enfocada, sin retener locks de RPC ni usar shell=True:
    1. Envía todos los KEY_DOWN (wVk + wScan).
    2. Espera 25-40 ms para que Windows y el hook global de Discord registren el acorde.
    3. En bloque `finally`, libera SIEMPRE todas las teclas en orden inverso (KEY_UP)
       para garantizar que Ctrl, Shift o Alt jamás queden pulsados en Windows.
    """
    if sys.platform != "win32" or not vk_codes:
        return

    from host.engine.handlers.input_remote import (
        INPUT_KEYBOARD,
        KEYEVENTF_KEYUP,
        _INPUT,
        _dispatch_win32_inputs,
    )

    user32 = ctypes.windll.user32
    user32.MapVirtualKeyW.argtypes = [wintypes.UINT, wintypes.UINT]
    user32.MapVirtualKeyW.restype = wintypes.UINT

    key_pairs: List[Tuple[int, int]] = [
        (int(vk), int(user32.MapVirtualKeyW(int(vk), 0) or 0))
        for vk in vk_codes
    ]

    down_events: List[_INPUT] = []
    for vk, scan in key_pairs:
        down = _INPUT()
        down.type = INPUT_KEYBOARD
        down.union.ki.wVk = vk
        down.union.ki.wScan = scan
        down.union.ki.dwFlags = 0
        down.union.ki.time = 0
        down.union.ki.dwExtraInfo = 0
        down_events.append(down)

    up_events: List[_INPUT] = []
    for vk, scan in reversed(key_pairs):
        up = _INPUT()
        up.type = INPUT_KEYBOARD
        up.union.ki.wVk = vk
        up.union.ki.wScan = scan
        up.union.ki.dwFlags = KEYEVENTF_KEYUP
        up.union.ki.time = 0
        up.union.ki.dwExtraInfo = 0
        up_events.append(up)

    _sync_input_desktop()
    try:
        _dispatch_win32_inputs(down_events)
        if hold_seconds > 0:
            time.sleep(max(0.025, min(float(hold_seconds), 0.08)))
    finally:
        # Liberar SIEMPRE todas las teclas en orden inverso para impedir modificadores atascados
        try:
            _dispatch_win32_inputs(up_events)
        except Exception as exc:
            logger.warning("Error liberando teclas en _send_raw_hotkey_win32: %s", exc)


def invalidate_stream_windows_cache() -> None:
    """Invalida la caché TTL de ventanas visibles de Go Live."""
    with _stream_windows_cache_lock:
        _stream_windows_cache["items"] = []
        _stream_windows_cache["fetched_at"] = 0.0


def _get_process_name_cached(pid: int, cache: Dict[int, str]) -> str:
    if pid in cache:
        return cache[pid]
    name = ""
    try:
        name = str(psutil.Process(pid).name() or "").strip()
    except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError):
        name = ""
    cache[pid] = name
    return name


def list_streamable_windows(
    max_items: int = 16,
    use_cache: bool = True,
) -> List[Dict[str, Any]]:
    """
    Devuelve una lista compacta y deduplicada por PID de ventanas de usuario visibles aptas
    para compartir en Discord Go Live: [{"pid": int, "title": str, "process_name": str}].
    Usa caché corta (2.5s) y captura cualquier fallo Win32 devolviendo [] para no romper DISCORD_STATUS.
    """
    if sys.platform != "win32":
        return []

    now = time.monotonic()
    if use_cache:
        with _stream_windows_cache_lock:
            cached_at = float(_stream_windows_cache.get("fetched_at") or 0.0)
            cached_items = _stream_windows_cache.get("items")
            if cached_at > 0.0 and (now - cached_at) < STREAM_WINDOWS_CACHE_TTL_SECONDS and isinstance(cached_items, list):
                return [dict(item) for item in cached_items[:max_items]]

    try:
        user32 = ctypes.windll.user32
        WNDENUMPROC = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
        GWL_EXSTYLE = -20
        WS_EX_TOOLWINDOW = 0x00000080

        user32.IsWindowVisible.argtypes = [wintypes.HWND]
        user32.IsWindowVisible.restype = wintypes.BOOL
        user32.GetWindowTextLengthW.argtypes = [wintypes.HWND]
        user32.GetWindowTextLengthW.restype = ctypes.c_int
        user32.GetWindowTextW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
        user32.GetWindowTextW.restype = ctypes.c_int
        user32.GetWindowLongW.argtypes = [wintypes.HWND, ctypes.c_int]
        user32.GetWindowLongW.restype = ctypes.c_long
        user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
        user32.GetWindowThreadProcessId.restype = wintypes.DWORD

        current_pid = os.getpid()
        proc_cache: Dict[int, str] = {}
        seen_pids: Set[int] = set()
        windows: List[Dict[str, Any]] = []

        def _enum_cb(hwnd: int, _lparam: int) -> bool:
            try:
                if len(windows) >= max_items:
                    return False
                if not user32.IsWindowVisible(hwnd):
                    return True
                ex_style = int(user32.GetWindowLongW(hwnd, GWL_EXSTYLE) or 0)
                if ex_style & WS_EX_TOOLWINDOW:
                    return True

                length = int(user32.GetWindowTextLengthW(hwnd) or 0)
                if length <= 0:
                    return True
                buf = ctypes.create_unicode_buffer(min(length + 1, 256))
                user32.GetWindowTextW(hwnd, buf, len(buf))
                title = buf.value.strip()
                if not title:
                    return True
                title_lower = title.lower()
                if title_lower in _STREAM_EXCLUDED_TITLES or title_lower.startswith("securedeck"):
                    return True

                pid_dw = wintypes.DWORD(0)
                user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid_dw))
                pid = int(pid_dw.value)
                if pid <= 0 or pid == current_pid or pid in seen_pids:
                    return True

                proc_name = _get_process_name_cached(pid, proc_cache)
                if proc_name.lower() in _STREAM_EXCLUDED_PROCESSES:
                    return True

                seen_pids.add(pid)
                windows.append({
                    "pid": pid,
                    "title": title[:80],
                    "process_name": proc_name or f"PID {pid}",
                })
            except Exception as _exc:

                logger.debug("Excepción controlada en discord_rpc: %s", type(_exc).__name__)
            return True

        user32.EnumWindows(WNDENUMPROC(_enum_cb), 0)
    except Exception as exc:
        logger.debug("Fallo controlado listando ventanas Go Live: %s", exc)
        return []

    if use_cache:
        with _stream_windows_cache_lock:
            _stream_windows_cache["items"] = [dict(item) for item in windows]
            _stream_windows_cache["fetched_at"] = time.monotonic()

    return windows


def _bring_window_to_foreground_win32(hwnd: int) -> bool:
    """
    Trae una ventana HWND a primer plano de forma segura sin colgar hilos:
    AllowSetForegroundWindow(ASFW_ANY) + ShowWindow(SW_RESTORE si minimizada) +
    BringWindowToTop + SetForegroundWindow.
    """
    if sys.platform != "win32" or not hwnd:
        return False

    user32 = ctypes.windll.user32
    SW_RESTORE = 9
    ASFW_ANY = 0xFFFFFFFF

    try:
        user32.AllowSetForegroundWindow.argtypes = [wintypes.DWORD]
        user32.AllowSetForegroundWindow.restype = wintypes.BOOL
        user32.AllowSetForegroundWindow(ASFW_ANY)
    except Exception as _exc:

        logger.debug("Excepción controlada en discord_rpc: %s", type(_exc).__name__)

    user32.IsIconic.argtypes = [wintypes.HWND]
    user32.IsIconic.restype = wintypes.BOOL
    user32.ShowWindow.argtypes = [wintypes.HWND, ctypes.c_int]
    user32.ShowWindow.restype = wintypes.BOOL
    user32.SetForegroundWindow.argtypes = [wintypes.HWND]
    user32.SetForegroundWindow.restype = wintypes.BOOL
    try:
        user32.BringWindowToTop.argtypes = [wintypes.HWND]
        user32.BringWindowToTop.restype = wintypes.BOOL
    except Exception as _exc:

        logger.debug("Excepción controlada en discord_rpc: %s", type(_exc).__name__)

    try:
        if user32.IsIconic(hwnd):
            user32.ShowWindow(hwnd, SW_RESTORE)
        try:
            user32.BringWindowToTop(hwnd)
        except Exception as _exc:

            logger.debug("Excepción controlada en discord_rpc: %s", type(_exc).__name__)
        return bool(user32.SetForegroundWindow(hwnd))
    except Exception:
        return False


def _focus_target_window_win32(
    target_pid: Optional[int] = None,
    window_title: Optional[str] = None,
) -> Optional[Dict[str, Any]]:
    """
    Localiza una ventana visible por PID y/o título y la trae a primer plano mediante
    AllowSetForegroundWindow + ShowWindow(SW_RESTORE) + SetForegroundWindow sin shell=True.
    """
    if sys.platform != "win32":
        return None

    clean_title_query = (window_title or "").strip().lower()
    if target_pid is None and not clean_title_query:
        return None

    user32 = ctypes.windll.user32
    WNDENUMPROC = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)

    user32.IsWindowVisible.argtypes = [wintypes.HWND]
    user32.IsWindowVisible.restype = wintypes.BOOL
    user32.GetWindowTextLengthW.argtypes = [wintypes.HWND]
    user32.GetWindowTextLengthW.restype = ctypes.c_int
    user32.GetWindowTextW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
    user32.GetWindowTextW.restype = ctypes.c_int
    user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
    user32.GetWindowThreadProcessId.restype = wintypes.DWORD

    best_match: List[Dict[str, Any]] = []

    def _enum_cb(hwnd: int, _lparam: int) -> bool:
        try:
            if not user32.IsWindowVisible(hwnd):
                return True
            pid_dw = wintypes.DWORD(0)
            user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid_dw))
            pid = int(pid_dw.value)
            if pid <= 0:
                return True

            length = int(user32.GetWindowTextLengthW(hwnd) or 0)
            if length <= 0:
                return True
            buf = ctypes.create_unicode_buffer(min(length + 1, 256))
            user32.GetWindowTextW(hwnd, buf, len(buf))
            title = buf.value.strip()
            if not title:
                return True
            title_lower = title.lower()

            if target_pid is not None and pid != target_pid:
                return True
            if clean_title_query and clean_title_query not in title_lower:
                return True

            best_match.append({"hwnd": int(hwnd), "pid": pid, "title": title[:80]})
            return False
        except Exception:
            return True

    try:
        user32.EnumWindows(WNDENUMPROC(_enum_cb), 0)
    except Exception:
        return None

    if not best_match:
        return None

    match = best_match[0]
    hwnd = match["hwnd"]
    focused = _bring_window_to_foreground_win32(hwnd)
    if not focused:
        logger.debug("SetForegroundWindow devolvió False para ventana destino (PID %s)", match["pid"])
    match["focused"] = focused
    return match


def focus_discord_window() -> Dict[str, Any]:
    """Trae la ventana principal de Discord a primer plano en Windows (restaurándola si está minimizada)."""
    if not is_discord_process_running():
        raise DiscordRpcError("Discord no está abierto actualmente en el PC.")

    hwnd = _find_discord_window_hwnd()
    if not hwnd:
        raise DiscordRpcError(
            "No se encontró una ventana visible de Discord (puede estar minimizado en la bandeja del sistema)."
        )

    if sys.platform == "win32":
        if not _bring_window_to_foreground_win32(hwnd):
            user32 = ctypes.windll.user32
            SW_RESTORE = 9
            try:
                user32.ShowWindow(hwnd, SW_RESTORE)
                user32.SetForegroundWindow(hwnd)
            except Exception as exc:
                raise DiscordRpcError(f"No se pudo enfocar la ventana de Discord: {exc}")

    return {
        "status": "success",
        "ok": True,
        "mode": "win32",
        "action": "focus_discord",
        "focused": True,
        "message": "Ventana de Discord abierta en primer plano en tu PC.",
    }


def _send_discord_fallback_hotkey(vk_codes: Tuple[int, ...]) -> None:
    """
    Fallback seguro vía Win32 SendInput con hardware ScanCodes (MapVirtualKeyW).
    Si Discord tiene una ventana visible en segundo plano (no minimizada), enfoca
    momentáneamente la ventana de Discord, envía el atajo con ScanCodes reales y
    restaura el foco a la ventana anterior. Si está minimizado a la bandeja, emite
    el atajo global directamente para los Global Keybinds de Discord.
    """
    if sys.platform != "win32":
        return

    user32 = ctypes.windll.user32
    user32.GetForegroundWindow.argtypes = []
    user32.GetForegroundWindow.restype = wintypes.HWND
    user32.SetForegroundWindow.argtypes = [wintypes.HWND]
    user32.SetForegroundWindow.restype = wintypes.BOOL
    user32.IsIconic.argtypes = [wintypes.HWND]
    user32.IsIconic.restype = wintypes.BOOL

    prev_hwnd = int(user32.GetForegroundWindow() or 0)
    discord_hwnd = _find_discord_window_hwnd()
    switched_focus = False

    if discord_hwnd and discord_hwnd != prev_hwnd and not user32.IsIconic(discord_hwnd):
        try:
            if user32.SetForegroundWindow(discord_hwnd):
                switched_focus = True
                time.sleep(0.05)
        except Exception:
            switched_focus = False

    try:
        _send_raw_hotkey_win32(vk_codes)
    finally:
        if switched_focus and prev_hwnd:
            time.sleep(0.04)
            try:
                user32.SetForegroundWindow(prev_hwnd)
            except Exception as _exc:

                logger.debug("Excepción controlada en discord_rpc: %s", type(_exc).__name__)


def get_discord_status() -> Dict[str, Any]:
    """
    Obtiene el estado en tiempo real de Discord:
    - discord_running, rpc_connected, rpc_configured
    - mute, deaf, noise_suppression, echo_cancellation
    - in_voice_channel, channel_name, channel_id, participants
    - incoming_call ({active, caller_name, channel_id})
    - stream_config ({stream_hotkey, preferred_quality, preferred_fps, stream_audio})
    - stream_windows ([{pid, title, process_name}])
    """
    global _cached_incoming_call

    discord_running = is_discord_process_running()
    creds = get_discord_rpc_credentials()
    rpc_configured = bool(creds and creds.get("client_id"))
    oauth_authorized = bool(creds and (creds.get("access_token") or creds.get("refresh_token")))
    stream_config = get_discord_stream_config()
    try:
        stream_windows = list_streamable_windows()
    except Exception as exc:
        logger.debug("Error aislado en list_streamable_windows durante DISCORD_STATUS: %s", exc)
        stream_windows = []

    with _state_lock:
        incoming = parse_incoming_call_payload(_cached_incoming_call)
        if not incoming["active"] and _cached_incoming_call.get("active"):
            _cached_incoming_call = {"active": False, "caller_name": None, "channel_id": None, "updated_at": 0.0}
        fb_mute = _fallback_muted
        fb_deaf = _fallback_deafened

    if not discord_running:
        _rpc_client.reset_session()
        return {
            "discord_running": False,
            "rpc_connected": False,
            "rpc_configured": rpc_configured,
            "oauth_authorized": oauth_authorized,
            "mute": False,
            "deaf": False,
            "noise_suppression": True,
            "echo_cancellation": True,
            "in_voice_channel": False,
            "channel_name": None,
            "channel_id": None,
            "participants": [],
            "incoming_call": {"active": False, "caller_name": None, "channel_id": None},
            "stream_config": stream_config,
            "stream_windows": stream_windows,
            "setup_hint": "Abre Discord en el PC para activar el controlador.",
        }

    # Intentar consulta real por Discord Local IPC cuando hay credenciales RPC configuradas
    if creds and creds.get("client_id"):
        responses = _rpc_session_exchange(
            creds,
            [
                ("GET_VOICE_SETTINGS", {}),
                ("GET_SELECTED_VOICE_CHANNEL", {}),
            ],
            timeout_seconds=1.5,
        )
        if responses and len(responses) == 2:
            vs_resp, ch_resp = responses[0], responses[1]
            vs_ok = isinstance(vs_resp, dict) and vs_resp.get("evt") != "ERROR"
            if vs_ok:
                vs_data = vs_resp.get("data") if isinstance(vs_resp.get("data"), dict) else {}
                ch_data = ch_resp.get("data") if isinstance(ch_resp, dict) and ch_resp.get("evt") != "ERROR" and isinstance(ch_resp.get("data"), dict) else None

                # Sincronizar suscripción a eventos SPEAKING_START/STOP y VOICE_STATE_* del canal activo
                active_ch_id = str(ch_data["id"]) if isinstance(ch_data, dict) and ch_data.get("id") else None
                _rpc_client.sync_channel_subscription(active_ch_id)

                parsed_channel = parse_voice_channel_payload(
                    ch_data,
                    speaking_user_ids=_rpc_client.get_speaking_user_ids(),
                )

                # Detectar si el propio payload de canal indica una llamada entrante sonando
                if isinstance(ch_data, dict) and ch_data.get("ringing"):
                    incoming = parse_incoming_call_payload({
                        "active": True,
                        "caller_name": ch_data.get("name"),
                        "channel_id": ch_data.get("id"),
                    })
                elif parsed_channel["in_voice_channel"]:
                    # Si ya está unido al canal de voz y no está sonando, limpiar banner de llamada entrante
                    incoming = {"active": False, "caller_name": None, "channel_id": None}

                return {
                    "discord_running": True,
                    "rpc_connected": True,
                    "rpc_configured": True,
                    "oauth_authorized": True,
                    "mute": bool(vs_data.get("mute", False)),
                    "deaf": bool(vs_data.get("deaf", False)),
                    "noise_suppression": bool(vs_data.get("noise_suppression", True)),
                    "echo_cancellation": bool(vs_data.get("echo_cancellation", True)),
                    "in_voice_channel": parsed_channel["in_voice_channel"],
                    "channel_name": parsed_channel["channel_name"],
                    "channel_id": parsed_channel["channel_id"],
                    "participants": parsed_channel["participants"],
                    "incoming_call": incoming,
                    "stream_config": stream_config,
                    "stream_windows": stream_windows,
                    "setup_hint": None,
                }

    # Fallback limpio: Discord está abierto pero sin enlace RPC activo todavía
    if rpc_configured and not oauth_authorized:
        hint = (
            "Falta autorizar Discord RPC. Abre el Panel Web del Host (Configuración → Discord) "
            "y pulsa 'Autorizar / Conectar Discord'."
        )
    elif rpc_configured:
        last_err = _rpc_client.last_error
        hint = (
            f"Modo básico activo (atajos). {last_err}"
            if last_err
            else "Modo básico activo (atajos). Pulsa 'Autorizar / Conectar Discord' en el Panel Web del Host para reconectar el enlace en vivo."
        )
    else:
        hint = (
            "Modo básico activo (atajos Ctrl+Shift+M / Ctrl+Shift+D). "
            "Para ver participantes, estado real y colgar llamadas, configura y autoriza Discord RPC en el Panel Web del Host."
        )

    return {
        "discord_running": True,
        "rpc_connected": False,
        "rpc_configured": rpc_configured,
        "oauth_authorized": oauth_authorized,
        "mute": fb_mute,
        "deaf": fb_deaf,
        "noise_suppression": True,
        "echo_cancellation": True,
        "in_voice_channel": False,
        "channel_name": None,
        "channel_id": None,
        "participants": [],
        "incoming_call": incoming,
        "stream_config": stream_config,
        "stream_windows": stream_windows,
        "setup_hint": hint,
    }


def execute_discord_action(
    action: str,
    channel_id: Optional[str] = None,
    target_pid: Optional[int] = None,
    window_title: Optional[str] = None,
    stream_hotkey: Optional[str] = None,
    preferred_quality: Optional[str] = None,
    preferred_fps: Optional[int] = None,
    stream_audio: Optional[bool] = None,
) -> Dict[str, Any]:
    """
    Ejecuta una acción de Discord validada contra ALLOWED_DISCORD_ACTIONS:
    - toggle_mute, toggle_deaf, disconnect, accept_call, reject_call
    - toggle_stream, focus_discord, set_stream_config
    - toggle_noise_suppression, toggle_echo_cancellation
    """
    global _fallback_muted, _fallback_deafened, _cached_incoming_call

    clean_action = (action or "").strip().lower()
    if clean_action not in ALLOWED_DISCORD_ACTIONS:
        raise ValueError(f"Acción de Discord no permitida por la lista blanca: '{action}'")

    # Preferencias locales de transmisión (se pueden guardar incluso con Discord cerrado)
    if clean_action == "set_stream_config":
        if all(x is None for x in (stream_hotkey, preferred_quality, preferred_fps, stream_audio)):
            raise ValueError("Debes indicar al menos un parámetro de configuración de transmisión.")
        updated_cfg = set_discord_stream_config(
            stream_hotkey=stream_hotkey,
            preferred_quality=preferred_quality,
            preferred_fps=preferred_fps,
            stream_audio=stream_audio,
        )
        return {
            "status": "success",
            "mode": "local_config",
            "action": clean_action,
            "stream_config": updated_cfg,
            "message": (
                f"Configuración guardada: {updated_cfg['preferred_quality']} • "
                f"{updated_cfg['preferred_fps']} FPS • {updated_cfg['stream_hotkey'].upper()}."
            ),
        }

    discord_running = is_discord_process_running()

    # toggle_stream es una operación Win32 local: nunca bloquea el lock RPC ni lanza
    # excepciones si Discord está cerrado o fuera de un canal de voz.
    if clean_action == "toggle_stream":
        if not discord_running:
            return {
                "status": "skipped",
                "ok": False,
                "mode": "stream_hotkey",
                "action": clean_action,
                "stream_triggered": False,
                "message": "Discord no está abierto en el PC. Ábrelo y únete a un canal de voz para compartir pantalla.",
            }

        if _rpc_client.rpc_connected_snapshot and not _rpc_client.in_voice_channel_snapshot:
            return {
                "status": "skipped",
                "ok": False,
                "mode": "stream_hotkey",
                "action": clean_action,
                "stream_triggered": False,
                "message": "No estás conectado a un canal de voz en Discord. Únete a un canal antes de compartir pantalla.",
            }

        cfg = get_discord_stream_config()
        norm_hotkey, vk_codes = validate_and_parse_stream_hotkey(cfg["stream_hotkey"])
        focused_target: Optional[Dict[str, Any]] = None
        if target_pid is not None or (window_title and window_title.strip()):
            focused_target = _focus_target_window_win32(
                target_pid=target_pid,
                window_title=window_title,
            )
            if focused_target is None:
                return {
                    "status": "skipped",
                    "ok": False,
                    "mode": "stream_hotkey",
                    "action": clean_action,
                    "stream_triggered": False,
                    "message": "La ventana seleccionada ya no está abierta. Elige otra fuente o usa 'Ventana activa actual'.",
                }
            time.sleep(0.12)

        _send_raw_hotkey_win32(vk_codes)
        target_label = focused_target["title"] if focused_target else "Ventana activa actual"
        return {
            "status": "success",
            "ok": True,
            "mode": "stream_hotkey",
            "action": clean_action,
            "stream_triggered": True,
            "stream_hotkey": norm_hotkey,
            "target_pid": focused_target["pid"] if focused_target else None,
            "target_title": target_label,
            "message": f"Atajo {norm_hotkey.upper()} enviado a {target_label}.",
        }

    if not discord_running:
        raise DiscordRpcError("Discord no está abierto actualmente en el PC.")

    if clean_action == "focus_discord":
        return focus_discord_window()

    creds = get_discord_rpc_credentials()

    # 1. Ruta nativa Discord Local IPC / RPC
    if creds and creds.get("client_id"):
        if clean_action in ("toggle_mute", "toggle_deaf"):
            cur = _rpc_session_exchange(creds, [("GET_VOICE_SETTINGS", {})], timeout_seconds=1.5)
            if cur and isinstance(cur[0], dict) and cur[0].get("evt") != "ERROR":
                vs_data = cur[0].get("data") if isinstance(cur[0].get("data"), dict) else {}
                cur_mute = bool(vs_data.get("mute", False))
                cur_deaf = bool(vs_data.get("deaf", False))

                # Enviar únicamente el campo modificado para respetar la lógica nativa de Discord
                # (ej. desmutear estando ensordecido desactiva deaf automáticamente;
                # ensordecer activa mute automáticamente)
                if clean_action == "toggle_mute":
                    target_mute = not cur_mute
                    rpc_args: Dict[str, Any] = {"mute": target_mute}
                    if not target_mute and cur_deaf:
                        rpc_args["deaf"] = False
                else:
                    target_deaf = not cur_deaf
                    rpc_args = {"deaf": target_deaf}

                upd = _rpc_session_exchange(
                    creds,
                    [("SET_VOICE_SETTINGS", rpc_args)],
                    timeout_seconds=1.5,
                )
                if upd and isinstance(upd[0], dict) and upd[0].get("evt") != "ERROR":
                    upd_data = upd[0].get("data") if isinstance(upd[0].get("data"), dict) else {}
                    final_mute = bool(upd_data.get("mute", rpc_args.get("mute", cur_mute)))
                    final_deaf = bool(upd_data.get("deaf", rpc_args.get("deaf", cur_deaf)))
                    return {
                        "status": "success",
                        "mode": "rpc",
                        "action": clean_action,
                        "mute": final_mute,
                        "deaf": final_deaf,
                    }

        elif clean_action in ("toggle_noise_suppression", "toggle_echo_cancellation"):
            field_name = "noise_suppression" if clean_action == "toggle_noise_suppression" else "echo_cancellation"
            cur = _rpc_session_exchange(creds, [("GET_VOICE_SETTINGS", {})], timeout_seconds=1.5)
            if cur and isinstance(cur[0], dict) and cur[0].get("evt") != "ERROR":
                vs_data = cur[0].get("data") if isinstance(cur[0].get("data"), dict) else {}
                cur_val = bool(vs_data.get(field_name, True))
                target_val = not cur_val
                upd = _rpc_session_exchange(
                    creds,
                    [("SET_VOICE_SETTINGS", {field_name: target_val})],
                    timeout_seconds=1.5,
                )
                if upd and isinstance(upd[0], dict) and upd[0].get("evt") != "ERROR":
                    upd_data = upd[0].get("data") if isinstance(upd[0].get("data"), dict) else {}
                    final_ns = bool(upd_data.get("noise_suppression", target_val if field_name == "noise_suppression" else vs_data.get("noise_suppression", True)))
                    final_ec = bool(upd_data.get("echo_cancellation", target_val if field_name == "echo_cancellation" else vs_data.get("echo_cancellation", True)))
                    label = "Supresión de ruido" if field_name == "noise_suppression" else "Cancelación de eco"
                    state_txt = "activada" if (final_ns if field_name == "noise_suppression" else final_ec) else "desactivada"
                    return {
                        "status": "success",
                        "mode": "rpc",
                        "action": clean_action,
                        "noise_suppression": final_ns,
                        "echo_cancellation": final_ec,
                        "message": f"{label} {state_txt} en Discord.",
                    }

        elif clean_action == "disconnect":
            upd = _rpc_session_exchange(
                creds,
                [("SELECT_VOICE_CHANNEL", {"channel_id": None})],
                timeout_seconds=1.5,
            )
            if upd and isinstance(upd[0], dict) and upd[0].get("evt") != "ERROR":
                _rpc_client.sync_channel_subscription(None)
                return {
                    "status": "success",
                    "mode": "rpc",
                    "action": clean_action,
                    "disconnected": True,
                    "in_voice_channel": False,
                }

        elif clean_action == "accept_call":
            with _state_lock:
                active_call = parse_incoming_call_payload(_cached_incoming_call)
            if not active_call["active"]:
                raise DiscordRpcError("No hay ninguna llamada entrante activa para aceptar.")
            target_channel = (channel_id or "").strip() or active_call.get("channel_id")
            if not target_channel:
                raise DiscordRpcError("La llamada entrante no contiene un canal válido para aceptar.")
            upd = _rpc_session_exchange(
                creds,
                [("SELECT_VOICE_CHANNEL", {"channel_id": str(target_channel), "force": True})],
                timeout_seconds=1.5,
            )
            if upd and isinstance(upd[0], dict) and upd[0].get("evt") != "ERROR":
                with _state_lock:
                    _cached_incoming_call = {"active": False, "caller_name": None, "channel_id": None, "updated_at": 0.0}
                _rpc_client.sync_channel_subscription(str(target_channel))
                return {
                    "status": "success",
                    "mode": "rpc",
                    "action": clean_action,
                    "channel_id": str(target_channel),
                }
            raise DiscordRpcError("No se pudo aceptar la llamada entrante por Discord RPC.")

        elif clean_action == "reject_call":
            with _state_lock:
                active_call = parse_incoming_call_payload(_cached_incoming_call)
            if not active_call["active"]:
                raise DiscordRpcError("No hay ninguna llamada entrante activa para rechazar.")
            with _state_lock:
                _cached_incoming_call = {"active": False, "caller_name": None, "channel_id": None, "updated_at": 0.0}
            _rpc_session_exchange(
                creds,
                [("SELECT_VOICE_CHANNEL", {"channel_id": None})],
                timeout_seconds=1.2,
            )
            return {
                "status": "success",
                "mode": "rpc",
                "action": clean_action,
                "rejected": True,
            }

    # 2. Fallback limpio sin RPC enlazado (atajos estándar Ctrl+Shift+M y Ctrl+Shift+D con ScanCodes reales)
    VK_LCONTROL = 0xA2
    VK_LSHIFT = 0xA0
    VK_M = 0x4D
    VK_D = 0x44

    if clean_action == "toggle_mute":
        _send_discord_fallback_hotkey((VK_LCONTROL, VK_LSHIFT, VK_M))
        with _state_lock:
            _fallback_muted = not _fallback_muted
            if not _fallback_muted and _fallback_deafened:
                _fallback_deafened = False
            cur_mute, cur_deaf = _fallback_muted, _fallback_deafened
        return {
            "status": "success",
            "mode": "fallback_hotkey",
            "action": clean_action,
            "mute": cur_mute,
            "deaf": cur_deaf,
            "message": "Modo básico (atajo Ctrl+Shift+M). Enlaza Discord RPC en el Host para sincronización total.",
        }

    if clean_action == "toggle_deaf":
        _send_discord_fallback_hotkey((VK_LCONTROL, VK_LSHIFT, VK_D))
        with _state_lock:
            _fallback_deafened = not _fallback_deafened
            if _fallback_deafened:
                _fallback_muted = True
            cur_mute, cur_deaf = _fallback_muted, _fallback_deafened
        return {
            "status": "success",
            "mode": "fallback_hotkey",
            "action": clean_action,
            "mute": cur_mute,
            "deaf": cur_deaf,
            "message": "Modo básico (atajo Ctrl+Shift+D). Enlaza Discord RPC en el Host para sincronización total.",
        }

    if not (creds and (creds.get("access_token") or creds.get("refresh_token"))):
        raise DiscordRpcError(
            f"Falta autorizar Discord RPC para ejecutar '{clean_action}'. "
            "Abre el Panel Web del Host (Configuración → Discord) y pulsa 'Autorizar / Conectar Discord'."
        )
    raise DiscordRpcError(
        f"La acción '{clean_action}' requiere una sesión IPC activa de Discord RPC. "
        "Verifica que Discord esté abierto o vuelve a autorizar Discord en el Panel Web del Host."
    )
