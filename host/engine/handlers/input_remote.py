"""
Manejador Zero-Trust de entrada remota para Trackpad y Teclado (Win32 SendInput).
Soporta:
- Movimiento relativo de ratón (MOUSE_MOVE_RELATIVE) acotado en [-500, 500].
- Scroll vertical/horizontal (MOUSE_SCROLL) con MOUSEEVENTF_WHEEL / MOUSEEVENTF_HWHEEL.
- Escritura Unicode completa (KEYBOARD_TYPE con KEYEVENTF_UNICODE) soportando ñ, acentos y símbolos.
- Teclas especiales y atajos bajo lista blanca estricta (KEYBOARD_KEY).
"""

import ctypes
from ctypes import wintypes
import logging
import math
import sys
import threading
import time
from typing import Any, Dict, List, Optional, Tuple

from host.engine.handlers.mouse import (
    _sync_input_desktop,
    _send_mouse_event,
    MOUSEEVENTF_LEFTDOWN,
    MOUSEEVENTF_LEFTUP,
    MOUSEEVENTF_RIGHTDOWN,
    MOUSEEVENTF_RIGHTUP,
    MOUSEEVENTF_MIDDLEDOWN,
    MOUSEEVENTF_MIDDLEUP,
)

logger = logging.getLogger("RemoteControler.InputRemote")

# Evitar 3 syscalls Win32 (OpenInputDesktop/SetThreadDesktop/CloseDesktop) en cada micro-movimiento a 120 Hz
_thread_desktop_sync = threading.local()
_DESKTOP_SYNC_INTERVAL_SEC = 1.0

INPUT_MOUSE = 0
INPUT_KEYBOARD = 1

MOUSEEVENTF_MOVE = 0x0001
MOUSEEVENTF_WHEEL = 0x0800
MOUSEEVENTF_HWHEEL = 0x01000

KEYEVENTF_KEYUP = 0x0002
KEYEVENTF_UNICODE = 0x0004

# Virtual-Key codes Win32 para lista blanca cerrada
VK_BACK = 0x08
VK_TAB = 0x09
VK_RETURN = 0x0D
VK_CONTROL = 0x11
VK_MENU = 0x12  # Alt
VK_ESCAPE = 0x1B
VK_SPACE = 0x20
VK_LEFT = 0x25
VK_UP = 0x26
VK_RIGHT = 0x27
VK_DOWN = 0x28
VK_DELETE = 0x2E
VK_LWIN = 0x5B
VK_A = 0x41
VK_C = 0x43
VK_D = 0x44
VK_V = 0x56
VK_Z = 0x5A

# Lista blanca cerrada de teclas especiales y combinaciones permitidas
ALLOWED_SPECIAL_KEYS: Dict[str, Tuple[int, ...]] = {
    "enter": (VK_RETURN,),
    "backspace": (VK_BACK,),
    "tab": (VK_TAB,),
    "escape": (VK_ESCAPE,),
    "space": (VK_SPACE,),
    "up": (VK_UP,),
    "down": (VK_DOWN,),
    "left": (VK_LEFT,),
    "right": (VK_RIGHT,),
    "delete": (VK_DELETE,),
    "copy": (VK_CONTROL, VK_C),
    "paste": (VK_CONTROL, VK_V),
    "undo": (VK_CONTROL, VK_Z),
    "select_all": (VK_CONTROL, VK_A),
    "win_d": (VK_LWIN, VK_D),
    "alt_tab": (VK_MENU, VK_TAB),
}


class InputRemoteError(Exception):
    """Error al inyectar eventos remotos de trackpad o teclado en Windows."""
    pass


class _MOUSEINPUT(ctypes.Structure):
    _fields_ = [
        ("dx", wintypes.LONG),
        ("dy", wintypes.LONG),
        ("mouseData", wintypes.DWORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ctypes.c_size_t),
    ]


class _KEYBDINPUT(ctypes.Structure):
    _fields_ = [
        ("wVk", wintypes.WORD),
        ("wScan", wintypes.WORD),
        ("dwFlags", wintypes.DWORD),
        ("time", wintypes.DWORD),
        ("dwExtraInfo", ctypes.c_size_t),
    ]


class _HARDWAREINPUT(ctypes.Structure):
    _fields_ = [
        ("uMsg", wintypes.DWORD),
        ("wParamL", wintypes.WORD),
        ("wParamH", wintypes.WORD),
    ]


class _INPUT_UNION(ctypes.Union):
    _fields_ = [
        ("mi", _MOUSEINPUT),
        ("ki", _KEYBDINPUT),
        ("hi", _HARDWAREINPUT),
    ]


class _INPUT(ctypes.Structure):
    _fields_ = [
        ("type", wintypes.DWORD),
        ("union", _INPUT_UNION),
    ]


def _dispatch_win32_inputs(inputs: List[_INPUT], force_desktop_sync: bool = False) -> int:
    """Envía un lote atómico de eventos _INPUT mediante user32.SendInput con ruta rápida de baja latencia."""
    if not inputs or sys.platform != "win32":
        return len(inputs)

    now = time.monotonic()
    last_sync = getattr(_thread_desktop_sync, "last_ts", 0.0)
    if force_desktop_sync or (now - last_sync) >= _DESKTOP_SYNC_INTERVAL_SEC:
        _sync_input_desktop()
        _thread_desktop_sync.last_ts = now

    u32 = ctypes.windll.user32
    arr = (_INPUT * len(inputs))(*inputs)
    sent = int(u32.SendInput(len(inputs), ctypes.byref(arr), ctypes.sizeof(_INPUT)))
    if sent == 0 and not force_desktop_sync:
        # Si cambió el escritorio activo (ej. UAC/Winlogon), resincronizar inmediatamente y reintentar 1 vez
        _sync_input_desktop()
        _thread_desktop_sync.last_ts = time.monotonic()
        sent = int(u32.SendInput(len(inputs), ctypes.byref(arr), ctypes.sizeof(_INPUT)))
    return sent


def _safe_clamped_int(value: Any, min_val: int, max_val: int) -> int:
    """Convierte deltas numéricos (int/float/None) de forma segura sin lanzar por NaN/Inf/None."""
    if value is None or isinstance(value, bool):
        return 0
    try:
        numeric = float(value)
        if not math.isfinite(numeric):
            return 0
        return max(min_val, min(max_val, int(round(numeric))))
    except (TypeError, ValueError, OverflowError):
        return 0


def execute_mouse_move_relative(
    dx: int = 0,
    dy: int = 0,
    button: Optional[str] = None,
) -> Dict[str, Any]:
    """Mueve el cursor de forma relativa acotado en [-500, 500] y opcionalmente hace clic en la posición actual."""
    clamped_dx = _safe_clamped_int(dx, -500, 500)
    clamped_dy = _safe_clamped_int(dy, -500, 500)
    btn = button.lower().strip() if isinstance(button, str) and button.strip() else None

    if btn is not None and btn not in ("left", "right", "middle", "double_left"):
        raise ValueError(f"Botón de ratón no permitido: '{button}'")

    if clamped_dx == 0 and clamped_dy == 0 and btn is None:
        return {"status": "success", "dx": 0, "dy": 0, "button": None}

    if sys.platform == "win32":
        if clamped_dx != 0 or clamped_dy != 0:
            inp = _INPUT()
            inp.type = INPUT_MOUSE
            inp.union.mi.dx = clamped_dx
            inp.union.mi.dy = clamped_dy
            inp.union.mi.mouseData = 0
            inp.union.mi.dwFlags = MOUSEEVENTF_MOVE
            inp.union.mi.time = 0
            inp.union.mi.dwExtraInfo = 0
            try:
                _dispatch_win32_inputs([inp])
            except Exception as e:
                raise InputRemoteError(f"Error en desplazamiento relativo de ratón: {e}") from e

        if btn is not None:
            try:
                _sync_input_desktop()
                if btn == "left":
                    _send_mouse_event(MOUSEEVENTF_LEFTDOWN, dx=0, dy=0)
                    _send_mouse_event(MOUSEEVENTF_LEFTUP, dx=0, dy=0)
                elif btn == "double_left":
                    _send_mouse_event(MOUSEEVENTF_LEFTDOWN, dx=0, dy=0)
                    _send_mouse_event(MOUSEEVENTF_LEFTUP, dx=0, dy=0)
                    time.sleep(0.015)
                    _send_mouse_event(MOUSEEVENTF_LEFTDOWN, dx=0, dy=0)
                    _send_mouse_event(MOUSEEVENTF_LEFTUP, dx=0, dy=0)
                elif btn == "right":
                    _send_mouse_event(MOUSEEVENTF_RIGHTDOWN, dx=0, dy=0)
                    _send_mouse_event(MOUSEEVENTF_RIGHTUP, dx=0, dy=0)
                elif btn == "middle":
                    _send_mouse_event(MOUSEEVENTF_MIDDLEDOWN, dx=0, dy=0)
                    _send_mouse_event(MOUSEEVENTF_MIDDLEUP, dx=0, dy=0)
            except Exception as e:
                raise InputRemoteError(f"Error al ejecutar clic '{btn}': {e}") from e

    return {"status": "success", "dx": clamped_dx, "dy": clamped_dy, "button": btn}


def execute_mouse_scroll(delta_y: int = 0, delta_x: int = 0) -> Dict[str, Any]:
    """Envía eventos de rueda vertical y/o horizontal acotados en [-2400, 2400]."""
    clamped_y = _safe_clamped_int(delta_y, -2400, 2400)
    clamped_x = _safe_clamped_int(delta_x, -2400, 2400)

    if clamped_y == 0 and clamped_x == 0:
        return {"status": "success", "delta_y": 0, "delta_x": 0}

    if sys.platform == "win32":
        events: List[_INPUT] = []
        if clamped_y != 0:
            inp_y = _INPUT()
            inp_y.type = INPUT_MOUSE
            inp_y.union.mi.dx = 0
            inp_y.union.mi.dy = 0
            # mouseData es DWORD (sin signo 32-bit); en Win32 los valores negativos van en complemento a 2
            inp_y.union.mi.mouseData = ctypes.c_uint32(clamped_y).value
            inp_y.union.mi.dwFlags = MOUSEEVENTF_WHEEL
            inp_y.union.mi.time = 0
            inp_y.union.mi.dwExtraInfo = 0
            events.append(inp_y)

        if clamped_x != 0:
            inp_x = _INPUT()
            inp_x.type = INPUT_MOUSE
            inp_x.union.mi.dx = 0
            inp_x.union.mi.dy = 0
            inp_x.union.mi.mouseData = ctypes.c_uint32(clamped_x).value
            inp_x.union.mi.dwFlags = MOUSEEVENTF_HWHEEL
            inp_x.union.mi.time = 0
            inp_x.union.mi.dwExtraInfo = 0
            events.append(inp_x)

        if events:
            try:
                _dispatch_win32_inputs(events)
            except Exception as e:
                raise InputRemoteError(f"Error al inyectar scroll de ratón: {e}") from e

    return {"status": "success", "delta_y": clamped_y, "delta_x": clamped_x}


def execute_keyboard_type(text: str) -> Dict[str, Any]:
    """
    Escribe texto Unicode arbitrario (máx 256 chars, sin caracteres de control peligrosos)
    mediante SendInput + KEYEVENTF_UNICODE soportando acentos, ñ y símbolos.
    """
    if not isinstance(text, str) or not text or len(text) > 256:
        raise ValueError("El texto debe tener entre 1 y 256 caracteres.")
    if any((ord(c) < 32 and c != "\t") or ord(c) == 127 for c in text):
        raise ValueError("El texto contiene caracteres de control no permitidos.")

    # Codificar en UTF-16LE para soportar correctamente BMP y pares sustitutos en Win32
    utf16_bytes = text.encode("utf-16-le")
    code_units = [
        int.from_bytes(utf16_bytes[i:i + 2], "little")
        for i in range(0, len(utf16_bytes), 2)
    ]

    if sys.platform == "win32":
        events: List[_INPUT] = []
        for unit in code_units:
            down = _INPUT()
            down.type = INPUT_KEYBOARD
            down.union.ki.wVk = 0
            down.union.ki.wScan = unit
            down.union.ki.dwFlags = KEYEVENTF_UNICODE
            down.union.ki.time = 0
            down.union.ki.dwExtraInfo = 0
            events.append(down)

            up = _INPUT()
            up.type = INPUT_KEYBOARD
            up.union.ki.wVk = 0
            up.union.ki.wScan = unit
            up.union.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP
            up.union.ki.time = 0
            up.union.ki.dwExtraInfo = 0
            events.append(up)

        try:
            _dispatch_win32_inputs(events)
        except Exception as e:
            raise InputRemoteError(f"Error escribiendo texto Unicode remoto: {e}") from e

    return {"status": "success", "chars_typed": len(text), "code_units": len(code_units)}


def execute_keyboard_key(key: str) -> Dict[str, Any]:
    """Inyecta una tecla especial o combinación validada contra la lista blanca ALLOWED_SPECIAL_KEYS."""
    clean_key = (key or "").strip().lower()
    if clean_key not in ALLOWED_SPECIAL_KEYS:
        raise ValueError(f"Tecla especial no autorizada por la lista blanca: '{key}'")

    vk_combo = ALLOWED_SPECIAL_KEYS[clean_key]

    if sys.platform == "win32":
        u32 = ctypes.windll.user32
        u32.MapVirtualKeyW.argtypes = [wintypes.UINT, wintypes.UINT]
        u32.MapVirtualKeyW.restype = wintypes.UINT
        events: List[_INPUT] = []
        # Pulsar todas las teclas en orden (ej. Ctrl -> C) con ScanCode real
        for vk in vk_combo:
            scan = int(u32.MapVirtualKeyW(int(vk), 0) or 0)
            down = _INPUT()
            down.type = INPUT_KEYBOARD
            down.union.ki.wVk = vk
            down.union.ki.wScan = scan
            down.union.ki.dwFlags = 0
            down.union.ki.time = 0
            down.union.ki.dwExtraInfo = 0
            events.append(down)

        # Soltar en orden inverso (ej. C -> Ctrl)
        for vk in reversed(vk_combo):
            scan = int(u32.MapVirtualKeyW(int(vk), 0) or 0)
            up = _INPUT()
            up.type = INPUT_KEYBOARD
            up.union.ki.wVk = vk
            up.union.ki.wScan = scan
            up.union.ki.dwFlags = KEYEVENTF_KEYUP
            up.union.ki.time = 0
            up.union.ki.dwExtraInfo = 0
            events.append(up)

        try:
            _dispatch_win32_inputs(events)
        except Exception as e:
            raise InputRemoteError(f"Error inyectando tecla especial '{clean_key}': {e}") from e

    return {"status": "success", "key": clean_key, "vk_codes": list(vk_combo)}
