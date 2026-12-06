r"""
Manejador de integración con Discord Local IPC / RPC en Windows (\\.\pipe\discord-ipc-0..9).
Permite consultar estado de voz en tiempo real (mute, deaf, canal actual, participantes
y llamadas entrantes) y ejecutar acciones validadas por lista blanca cerrada:
- toggle_mute
- toggle_deaf
- disconnect
- accept_call
- reject_call

Incluye almacenamiento cifrado con Windows DPAPI para credenciales RPC opcionales
y un fallback limpio cuando Discord está abierto pero RPC aún no se ha enlazado,
sin usar jamás shell=True ni bloquear el event loop.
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
from typing import Any, Dict, List, Optional, Tuple

import psutil

from host.core.storage.dpapi import protect_bytes, unprotect_bytes
from host.core.security.path_security import enforce_restrictive_acls
from host.engine.handlers.mouse import _sync_input_desktop

logger = logging.getLogger("RemoteControler.DiscordRPC")

DISCORD_DPAPI_ENTROPY = b"RemoteControler::DiscordRPC::v1"
DISCORD_PROCESS_NAMES = {"discord.exe", "discordptb.exe", "discordcanary.exe"}

ALLOWED_DISCORD_ACTIONS = {
    "toggle_mute",
    "toggle_deaf",
    "disconnect",
    "accept_call",
    "reject_call",
}

# Opcodes del protocolo binario Discord Local IPC
IPC_OP_HANDSHAKE = 0
IPC_OP_FRAME = 1
IPC_OP_CLOSE = 2
IPC_OP_PING = 3
IPC_OP_PONG = 4

# Estado local en memoria para modo fallback y seguimiento ligero
_state_lock = threading.Lock()
_fallback_muted: bool = False
_fallback_deafened: bool = False
_cached_incoming_call: Dict[str, Any] = {
    "active": False,
    "caller_name": None,
    "channel_id": None,
}


class DiscordRpcError(Exception):
    """Error controlado en operaciones de integración con Discord."""
    pass


def get_discord_config_path() -> Path:
    """Ruta protegida en el vault del usuario para credenciales opcionales de Discord RPC."""
    appdata = os.environ.get("LOCALAPPDATA") or os.environ.get("APPDATA")
    base = Path(appdata) / "RemoteControler" / "vault" if appdata else Path.home() / ".remotecontroler" / "vault"
    return base / "discord_rpc.dat"


def set_discord_rpc_credentials(
    client_id: str,
    client_secret: Optional[str] = None,
    access_token: Optional[str] = None,
) -> bool:
    """Guarda cifradas con Windows DPAPI las credenciales RPC de Discord."""
    clean_id = (client_id or "").strip()
    if not clean_id:
        raise ValueError("client_id no puede estar vacío.")

    payload = {
        "client_id": clean_id,
        "client_secret": (client_secret or "").strip() or None,
        "access_token": (access_token or "").strip() or None,
    }
    raw = json.dumps(payload).encode("utf-8")
    encrypted = protect_bytes(raw, optional_entropy=DISCORD_DPAPI_ENTROPY)

    cfg_path = get_discord_config_path()
    cfg_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = cfg_path.with_suffix(".tmp")
    tmp_path.write_bytes(encrypted)
    tmp_path.replace(cfg_path)
    enforce_restrictive_acls(cfg_path)
    return True


def get_discord_rpc_credentials() -> Optional[Dict[str, Optional[str]]]:
    """Recupera las credenciales RPC de Discord descifradas con DPAPI (o None si no configuradas)."""
    cfg_path = get_discord_config_path()
    if not cfg_path.exists():
        return None
    try:
        encrypted = cfg_path.read_bytes()
        decrypted = unprotect_bytes(encrypted, optional_entropy=DISCORD_DPAPI_ENTROPY)
        data = json.loads(decrypted.decode("utf-8"))
        if isinstance(data, dict) and data.get("client_id"):
            return {
                "client_id": str(data["client_id"]).strip(),
                "client_secret": data.get("client_secret"),
                "access_token": data.get("access_token"),
            }
    except Exception as e:
        logger.debug("No se pudieron leer credenciales DPAPI de Discord RPC: %s", e)
    return None


def has_discord_rpc_credentials() -> bool:
    """Indica si el usuario configuró credenciales locales de Discord RPC."""
    return get_discord_rpc_credentials() is not None


def clear_discord_rpc_credentials() -> None:
    """Elimina de forma segura el archivo de credenciales Discord RPC."""
    cfg_path = get_discord_config_path()
    if cfg_path.exists():
        try:
            cfg_path.unlink(missing_ok=True)
        except OSError:
            pass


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
    except Exception:
        pass
    return False


def parse_voice_channel_payload(channel_data: Optional[Dict[str, Any]]) -> Dict[str, Any]:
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

    channel_id = str(channel_data.get("id"))
    channel_name = str(channel_data.get("name") or "Llamada de voz").strip()
    raw_states = channel_data.get("voice_states") or []

    participants: List[Dict[str, Any]] = []
    if isinstance(raw_states, list):
        for entry in raw_states:
            if not isinstance(entry, dict):
                continue
            user = entry.get("user") if isinstance(entry.get("user"), dict) else {}
            vs = entry.get("voice_state") if isinstance(entry.get("voice_state"), dict) else {}

            display_name = (
                entry.get("nick")
                or user.get("global_name")
                or user.get("username")
                or "Usuario"
            )
            uid = str(user.get("id") or display_name)
            is_muted = bool(vs.get("mute") or vs.get("self_mute") or entry.get("mute"))
            is_deaf = bool(vs.get("deaf") or vs.get("self_deaf") or entry.get("deaf"))
            is_speaking = bool(entry.get("speaking", False)) and not is_muted

            participants.append({
                "id": uid,
                "name": str(display_name).strip(),
                "speaking": is_speaking,
                "muted": is_muted,
                "deafened": is_deaf,
            })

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
    con un canal o llamante identificable.
    """
    if not isinstance(raw_call, dict):
        return {"active": False, "caller_name": None, "channel_id": None}

    is_ringing = bool(raw_call.get("active") or raw_call.get("ringing"))
    channel_id = raw_call.get("channel_id")
    caller_name = raw_call.get("caller_name")

    if not caller_name and isinstance(raw_call.get("caller"), dict):
        c = raw_call["caller"]
        caller_name = c.get("global_name") or c.get("username")

    if not is_ringing or (not channel_id and not caller_name):
        return {"active": False, "caller_name": None, "channel_id": None}

    return {
        "active": True,
        "caller_name": str(caller_name or "Llamada entrante").strip(),
        "channel_id": str(channel_id) if channel_id is not None else None,
    }


def _pack_ipc_frame(opcode: int, payload: Dict[str, Any]) -> bytes:
    """Empaqueta una trama binaria estándar de Discord Local IPC."""
    body = json.dumps(payload).encode("utf-8")
    return struct.pack("<II", int(opcode), len(body)) + body


def _open_discord_pipe_win32(timeout_seconds: float = 1.2) -> Optional[int]:
    """
    Intenta abrir una tubería nombrada de Discord (\\\\.\\pipe\\discord-ipc-0..9)
    en Windows con timeout corto sin bloquear.
    """
    if sys.platform != "win32":
        return None

    kernel32 = ctypes.windll.kernel32
    GENERIC_READ = 0x80000000
    GENERIC_WRITE = 0x40000000
    OPEN_EXISTING = 3
    INVALID_HANDLE_VALUE = ctypes.c_void_p(-1).value
    timeout_ms = max(200, int(timeout_seconds * 1000))

    kernel32.CreateFileW.argtypes = [
        wintypes.LPCWSTR,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.LPVOID,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.HANDLE,
    ]
    kernel32.CreateFileW.restype = wintypes.HANDLE

    for idx in range(10):
        pipe_name = f"\\\\.\\pipe\\discord-ipc-{idx}"
        try:
            # WaitNamedPipeW verifica disponibilidad rápidamente sin bloquear
            kernel32.WaitNamedPipeW(pipe_name, min(timeout_ms, 250))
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


def _pipe_write_and_read_win32(handle: int, opcode: int, payload: Dict[str, Any], timeout_seconds: float = 1.2) -> Optional[Dict[str, Any]]:
    """Escribe un frame IPC en el handle del pipe y lee la respuesta con timeout acotado."""
    if sys.platform != "win32":
        return None

    kernel32 = ctypes.windll.kernel32
    frame = _pack_ipc_frame(opcode, payload)
    written = wintypes.DWORD(0)

    ok_w = kernel32.WriteFile(
        wintypes.HANDLE(handle),
        frame,
        len(frame),
        ctypes.byref(written),
        None,
    )
    if not ok_w:
        return None

    # Esperar datos disponibles con PeekNamedPipe antes de leer (evita bloqueos indefinidos)
    deadline = time.monotonic() + timeout_seconds
    avail = wintypes.DWORD(0)
    while time.monotonic() < deadline:
        ok_p = kernel32.PeekNamedPipe(
            wintypes.HANDLE(handle),
            None,
            0,
            None,
            ctypes.byref(avail),
            None,
        )
        if not ok_p:
            return None
        if avail.value >= 8:
            break
        time.sleep(0.02)

    if avail.value < 8:
        return None

    header_buf = ctypes.create_string_buffer(8)
    read_hdr = wintypes.DWORD(0)
    if not kernel32.ReadFile(wintypes.HANDLE(handle), header_buf, 8, ctypes.byref(read_hdr), None) or read_hdr.value < 8:
        return None

    _resp_op, resp_len = struct.unpack("<II", header_buf.raw[:8])
    if resp_len <= 0 or resp_len > 524288:
        return None

    body_buf = ctypes.create_string_buffer(resp_len)
    read_body = wintypes.DWORD(0)
    if not kernel32.ReadFile(wintypes.HANDLE(handle), body_buf, resp_len, ctypes.byref(read_body), None):
        return None

    try:
        return json.loads(body_buf.raw[: read_body.value].decode("utf-8", errors="replace"))
    except Exception:
        return None


def _close_pipe_win32(handle: int) -> None:
    if sys.platform == "win32" and handle:
        try:
            ctypes.windll.kernel32.CloseHandle(wintypes.HANDLE(handle))
        except Exception:
            pass


def _rpc_session_exchange(
    creds: Dict[str, Optional[str]],
    commands: List[Tuple[str, Dict[str, Any]]],
    timeout_seconds: float = 1.5,
) -> Optional[List[Optional[Dict[str, Any]]]]:
    """
    Abre una sesión efímera contra Discord Local IPC, realiza Handshake + AUTHENTICATE
    (si hay access_token) y ejecuta la secuencia de comandos RPC solicitada.
    """
    handle = _open_discord_pipe_win32(timeout_seconds=min(timeout_seconds, 1.0))
    if not handle:
        return None

    try:
        hs = _pipe_write_and_read_win32(
            handle,
            IPC_OP_HANDSHAKE,
            {"v": 1, "client_id": creds["client_id"]},
            timeout_seconds=timeout_seconds,
        )
        if not isinstance(hs, dict):
            return None

        token = creds.get("access_token")
        if token:
            auth_resp = _pipe_write_and_read_win32(
                handle,
                IPC_OP_FRAME,
                {
                    "cmd": "AUTHENTICATE",
                    "args": {"access_token": token},
                    "nonce": secrets.token_hex(8),
                },
                timeout_seconds=timeout_seconds,
            )
            if not isinstance(auth_resp, dict) or auth_resp.get("evt") == "ERROR":
                return None

        results: List[Optional[Dict[str, Any]]] = []
        for cmd_name, args in commands:
            resp = _pipe_write_and_read_win32(
                handle,
                IPC_OP_FRAME,
                {
                    "cmd": cmd_name,
                    "args": args,
                    "nonce": secrets.token_hex(8),
                },
                timeout_seconds=timeout_seconds,
            )
            results.append(resp)
        return results
    except Exception as e:
        logger.debug("Error en intercambio Discord IPC: %s", e)
        return None
    finally:
        _close_pipe_win32(handle)


def _send_discord_fallback_hotkey(vk_codes: Tuple[int, ...]) -> None:
    """
    Fallback seguro vía Win32 SendInput (Ctrl+Shift+M / Ctrl+Shift+D) cuando Discord
    está abierto pero el usuario aún no ha enlazado el token RPC de Discord Developers.
    """
    if sys.platform != "win32":
        return

    from host.engine.handlers.input_remote import (
        INPUT_KEYBOARD,
        KEYEVENTF_KEYUP,
        _INPUT,
        _dispatch_win32_inputs,
    )

    events: List[_INPUT] = []
    for vk in vk_codes:
        down = _INPUT()
        down.type = INPUT_KEYBOARD
        down.union.ki.wVk = vk
        down.union.ki.wScan = 0
        down.union.ki.dwFlags = 0
        down.union.ki.time = 0
        down.union.ki.dwExtraInfo = 0
        events.append(down)

    for vk in reversed(vk_codes):
        up = _INPUT()
        up.type = INPUT_KEYBOARD
        up.union.ki.wVk = vk
        up.union.ki.wScan = 0
        up.union.ki.dwFlags = KEYEVENTF_KEYUP
        up.union.ki.time = 0
        up.union.ki.dwExtraInfo = 0
        events.append(up)

    _sync_input_desktop()
    _dispatch_win32_inputs(events)


def get_discord_status() -> Dict[str, Any]:
    """
    Obtiene el estado en tiempo real de Discord:
    - discord_running, rpc_connected, rpc_configured
    - mute, deaf
    - in_voice_channel, channel_name, channel_id, participants
    - incoming_call ({active, caller_name, channel_id})
    """
    discord_running = is_discord_process_running()
    creds = get_discord_rpc_credentials()
    rpc_configured = bool(creds and creds.get("client_id"))

    with _state_lock:
        incoming = parse_incoming_call_payload(_cached_incoming_call)
        fb_mute = _fallback_muted
        fb_deaf = _fallback_deafened

    if not discord_running:
        return {
            "discord_running": False,
            "rpc_connected": False,
            "rpc_configured": rpc_configured,
            "mute": False,
            "deaf": False,
            "in_voice_channel": False,
            "channel_name": None,
            "channel_id": None,
            "participants": [],
            "incoming_call": {"active": False, "caller_name": None, "channel_id": None},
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
                ch_data = ch_resp.get("data") if isinstance(ch_resp, dict) and isinstance(ch_resp.get("data"), dict) else None
                parsed_channel = parse_voice_channel_payload(ch_data)

                # Detectar si el propio payload de canal indica una llamada entrante sonando
                if isinstance(ch_data, dict) and ch_data.get("ringing"):
                    incoming = parse_incoming_call_payload({
                        "active": True,
                        "caller_name": ch_data.get("name"),
                        "channel_id": ch_data.get("id"),
                    })

                return {
                    "discord_running": True,
                    "rpc_connected": True,
                    "rpc_configured": True,
                    "mute": bool(vs_data.get("mute", False)),
                    "deaf": bool(vs_data.get("deaf", False)),
                    "in_voice_channel": parsed_channel["in_voice_channel"],
                    "channel_name": parsed_channel["channel_name"],
                    "channel_id": parsed_channel["channel_id"],
                    "participants": parsed_channel["participants"],
                    "incoming_call": incoming,
                    "setup_hint": None,
                }

    # Fallback limpio: Discord está abierto pero sin enlace RPC activo todavía
    return {
        "discord_running": True,
        "rpc_connected": False,
        "rpc_configured": rpc_configured,
        "mute": fb_mute,
        "deaf": fb_deaf,
        "in_voice_channel": False,
        "channel_name": None,
        "channel_id": None,
        "participants": [],
        "incoming_call": incoming,
        "setup_hint": (
            "Modo rápido activo (atajos globales Ctrl+Shift+M / Ctrl+Shift+D). "
            "Para ver participantes y colgar llamadas en vivo, enlaza tu Client ID de Discord Developers en el Host."
        ),
    }


def execute_discord_action(action: str, channel_id: Optional[str] = None) -> Dict[str, Any]:
    """
    Ejecuta una acción de Discord validada contra ALLOWED_DISCORD_ACTIONS:
    - toggle_mute, toggle_deaf, disconnect, accept_call, reject_call
    """
    global _fallback_muted, _fallback_deafened, _cached_incoming_call

    clean_action = (action or "").strip().lower()
    if clean_action not in ALLOWED_DISCORD_ACTIONS:
        raise ValueError(f"Acción de Discord no permitida por la lista blanca: '{action}'")

    discord_running = is_discord_process_running()
    if not discord_running:
        raise DiscordRpcError("Discord no está abierto actualmente en el PC.")

    creds = get_discord_rpc_credentials()

    # 1. Ruta nativa Discord Local IPC / RPC
    if creds and creds.get("client_id"):
        if clean_action in ("toggle_mute", "toggle_deaf"):
            cur = _rpc_session_exchange(creds, [("GET_VOICE_SETTINGS", {})], timeout_seconds=1.5)
            if cur and isinstance(cur[0], dict) and cur[0].get("evt") != "ERROR":
                vs_data = cur[0].get("data") if isinstance(cur[0].get("data"), dict) else {}
                new_mute = not bool(vs_data.get("mute", False)) if clean_action == "toggle_mute" else bool(vs_data.get("mute", False))
                new_deaf = not bool(vs_data.get("deaf", False)) if clean_action == "toggle_deaf" else bool(vs_data.get("deaf", False))
                upd = _rpc_session_exchange(
                    creds,
                    [("SET_VOICE_SETTINGS", {"mute": new_mute, "deaf": new_deaf})],
                    timeout_seconds=1.5,
                )
                if upd and isinstance(upd[0], dict) and upd[0].get("evt") != "ERROR":
                    return {
                        "status": "success",
                        "mode": "rpc",
                        "action": clean_action,
                        "mute": new_mute,
                        "deaf": new_deaf,
                    }

        elif clean_action == "disconnect":
            upd = _rpc_session_exchange(
                creds,
                [("SELECT_VOICE_CHANNEL", {"channel_id": None})],
                timeout_seconds=1.5,
            )
            if upd and isinstance(upd[0], dict) and upd[0].get("evt") != "ERROR":
                return {
                    "status": "success",
                    "mode": "rpc",
                    "action": clean_action,
                    "disconnected": True,
                }

        elif clean_action == "accept_call":
            target_channel = channel_id or _cached_incoming_call.get("channel_id")
            if not target_channel:
                raise DiscordRpcError("No hay ninguna llamada entrante activa para aceptar.")
            upd = _rpc_session_exchange(
                creds,
                [("SELECT_VOICE_CHANNEL", {"channel_id": str(target_channel), "force": True})],
                timeout_seconds=1.5,
            )
            with _state_lock:
                _cached_incoming_call = {"active": False, "caller_name": None, "channel_id": None}
            if upd and isinstance(upd[0], dict) and upd[0].get("evt") != "ERROR":
                return {
                    "status": "success",
                    "mode": "rpc",
                    "action": clean_action,
                    "channel_id": str(target_channel),
                }

        elif clean_action == "reject_call":
            with _state_lock:
                _cached_incoming_call = {"active": False, "caller_name": None, "channel_id": None}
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

    # 2. Fallback limpio sin RPC enlazado (atajos estándar Ctrl+Shift+M y Ctrl+Shift+D)
    VK_CONTROL = 0x11
    VK_SHIFT = 0x10
    VK_M = 0x4D
    VK_D = 0x44

    if clean_action == "toggle_mute":
        _send_discord_fallback_hotkey((VK_CONTROL, VK_SHIFT, VK_M))
        with _state_lock:
            _fallback_muted = not _fallback_muted
            cur_mute, cur_deaf = _fallback_muted, _fallback_deafened
        return {
            "status": "success",
            "mode": "fallback_hotkey",
            "action": clean_action,
            "mute": cur_mute,
            "deaf": cur_deaf,
        }

    if clean_action == "toggle_deaf":
        _send_discord_fallback_hotkey((VK_CONTROL, VK_SHIFT, VK_D))
        with _state_lock:
            _fallback_deafened = not _fallback_deafened
            cur_mute, cur_deaf = _fallback_muted, _fallback_deafened
        return {
            "status": "success",
            "mode": "fallback_hotkey",
            "action": clean_action,
            "mute": cur_mute,
            "deaf": cur_deaf,
        }

    raise DiscordRpcError(
        f"La acción '{clean_action}' requiere enlace RPC de Discord configurado en el Host."
    )
