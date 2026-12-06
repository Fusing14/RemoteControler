"""
Mezclador de volumen por aplicación (Windows Core Audio API / WASAPI vía pycaw + comtypes).
Envuelve cada invocación en comtypes.CoInitialize() / CoUninitialize() para operar de forma
segura en hilos de trabajo (asyncio.to_thread).
"""

from contextlib import contextmanager
import logging
import sys
from typing import Any, Dict, List, Optional

logger = logging.getLogger("RemoteControler.AudioMixer")

try:
    import comtypes  # type: ignore
except ImportError:
    comtypes = None  # type: ignore

try:
    from pycaw.pycaw import AudioUtilities, IAudioEndpointVolume  # type: ignore
except ImportError:
    AudioUtilities = None  # type: ignore
    IAudioEndpointVolume = None  # type: ignore


class AudioMixerError(Exception):
    """Error al consultar o modificar sesiones de audio del sistema."""
    pass


# Mapa de nombres amigables para ejecutables comunes
_FRIENDLY_NAME_MAP = {
    "chrome.exe": "Google Chrome",
    "msedge.exe": "Microsoft Edge",
    "firefox.exe": "Mozilla Firefox",
    "brave.exe": "Brave",
    "opera.exe": "Opera",
    "spotify.exe": "Spotify",
    "discord.exe": "Discord",
    "vlc.exe": "VLC Media Player",
    "steam.exe": "Steam",
    "steamwebhelper.exe": "Steam",
    "whatsapp.exe": "WhatsApp",
    "telegram.exe": "Telegram",
    "code.exe": "VS Code",
    "obs64.exe": "OBS Studio",
}


def format_friendly_app_name(exe_name: str) -> str:
    """Convierte un nombre de ejecutable (ej. 'spotify.exe') en un nombre limpio para el usuario."""
    clean = (exe_name or "").strip()
    if not clean:
        return "Aplicación"
    lower = clean.lower()
    if lower in _FRIENDLY_NAME_MAP:
        return _FRIENDLY_NAME_MAP[lower]
    base = clean[:-4] if lower.endswith(".exe") else clean
    if not base:
        return "Aplicación"
    return base[0].upper() + base[1:]


@contextmanager
def _com_initialized():
    """Inicializa y libera COM de forma segura en el hilo actual (crítico en asyncio.to_thread)."""
    initialized = False
    if comtypes is not None and sys.platform == "win32":
        try:
            comtypes.CoInitialize()
            initialized = True
        except Exception as e:
            logger.debug("Aviso en comtypes.CoInitialize(): %s", e)
    try:
        yield
    finally:
        if initialized and comtypes is not None:
            try:
                comtypes.CoUninitialize()
            except Exception as e:
                logger.debug("Aviso en comtypes.CoUninitialize(): %s", e)


def _get_master_volume_interface():
    """Obtiene la interfaz IAudioEndpointVolume del dispositivo de salida predeterminado."""
    if AudioUtilities is None or IAudioEndpointVolume is None:
        return None
    try:
        devices = AudioUtilities.GetSpeakers()
        if devices is None:
            return None
        # Compatibilidad con pycaw antiguo (Activate) y pycaw moderno (EndpointVolume)
        if hasattr(devices, "EndpointVolume") and devices.EndpointVolume is not None:
            return devices.EndpointVolume
        if hasattr(devices, "Activate"):
            from ctypes import POINTER, cast
            clsctx_all = getattr(comtypes, "CLSCTX_ALL", 23) if comtypes is not None else 23
            interface = devices.Activate(IAudioEndpointVolume._iid_, clsctx_all, None)
            return cast(interface, POINTER(IAudioEndpointVolume))
    except Exception as e:
        logger.debug("No se pudo obtener interfaz de volumen maestro: %s", e)
    return None


def list_audio_sessions() -> Dict[str, Any]:
    """
    Lista las sesiones de audio activas por aplicación junto con el volumen maestro del sistema.
    Retorna un diccionario estructurado seguro incluso si pycaw no está instalado.
    """
    if sys.platform != "win32":
        return {
            "available": True,
            "master_volume": 0.75,
            "master_muted": False,
            "sessions": [
                {"pid": 2001, "name": "spotify.exe", "display_name": "Spotify", "volume": 0.65, "muted": False},
                {"pid": 2002, "name": "chrome.exe", "display_name": "Google Chrome", "volume": 0.85, "muted": False},
            ],
        }

    if AudioUtilities is None:
        return {
            "available": False,
            "message": "pycaw/comtypes no está instalado en el Host. Ejecuta 'pip install pycaw comtypes' o install_host.ps1.",
            "master_volume": 1.0,
            "master_muted": False,
            "sessions": [],
        }

    with _com_initialized():
        master_vol = 1.0
        master_muted = False

        master_iface = _get_master_volume_interface()
        if master_iface is not None:
            try:
                master_vol = round(max(0.0, min(1.0, float(master_iface.GetMasterVolumeLevelScalar()))), 3)
            except Exception as e:
                logger.debug("Error leyendo volumen maestro: %s", e)
            try:
                master_muted = bool(master_iface.GetMute())
            except Exception as e:
                logger.debug("Error leyendo estado mute maestro: %s", e)

        sessions_by_key: Dict[str, Dict[str, Any]] = {}
        try:
            raw_sessions = AudioUtilities.GetAllSessions() or []
        except Exception as e:
            logger.warning("Error consultando AudioUtilities.GetAllSessions(): %s", e)
            raise AudioMixerError(f"No se pudieron enumerar las sesiones de audio: {e}") from e

        for session in raw_sessions:
            try:
                proc = getattr(session, "Process", None)
                if proc is None:
                    continue
                pid = int(getattr(proc, "pid", 0) or 0)
                if pid <= 0:
                    continue
                try:
                    exe_name = str(proc.name() or "").strip()
                except Exception:
                    continue
                if not exe_name:
                    continue

                vol_ctrl = getattr(session, "SimpleAudioVolume", None)
                if vol_ctrl is None:
                    continue

                vol_level = round(max(0.0, min(1.0, float(vol_ctrl.GetMasterVolume()))), 3)
                is_muted = bool(vol_ctrl.GetMute())
                display_name = format_friendly_app_name(exe_name)

                # Deduplicar sesiones múltiples del mismo ejecutable (ej. pestañas de Chrome)
                key = exe_name.lower()
                if key not in sessions_by_key:
                    sessions_by_key[key] = {
                        "pid": pid,
                        "name": exe_name,
                        "display_name": display_name,
                        "volume": vol_level,
                        "muted": is_muted,
                    }
            except Exception as ex:
                logger.debug("Sesión de audio omitida por excepción individual: %s", ex)
                continue

        sessions = sorted(sessions_by_key.values(), key=lambda s: s["display_name"].lower())
        return {
            "available": True,
            "master_volume": master_vol,
            "master_muted": master_muted,
            "sessions": sessions,
        }


def set_audio_session_volume(
    pid: Optional[int] = None,
    name: Optional[str] = None,
    is_master: bool = False,
    volume: Optional[float] = None,
    mute: Optional[bool] = None,
) -> Dict[str, Any]:
    """
    Ajusta el volumen (0.0..1.0) y/o estado de silencio de una app específica o del volumen maestro.
    """
    if volume is not None:
        if not (0.0 <= float(volume) <= 1.0):
            raise ValueError("El volumen debe estar en el rango [0.0, 1.0].")
        volume = round(float(volume), 3)

    if sys.platform != "win32":
        return {
            "updated": True,
            "is_master": is_master,
            "pid": pid,
            "name": name,
            "volume": volume,
            "muted": mute,
        }

    if AudioUtilities is None:
        raise AudioMixerError(
            "pycaw/comtypes no está instalado en el Host. Instala las dependencias con install_host.ps1."
        )

    with _com_initialized():
        if is_master:
            master_iface = _get_master_volume_interface()
            if master_iface is None:
                raise AudioMixerError("No se encontró el dispositivo de salida de audio maestro.")
            try:
                if volume is not None:
                    master_iface.SetMasterVolumeLevelScalar(float(volume), None)
                if mute is not None:
                    master_iface.SetMute(int(bool(mute)), None)
                current_vol = round(max(0.0, min(1.0, float(master_iface.GetMasterVolumeLevelScalar()))), 3)
                current_mute = bool(master_iface.GetMute())
                return {
                    "updated": True,
                    "is_master": True,
                    "volume": current_vol,
                    "muted": current_mute,
                }
            except Exception as e:
                raise AudioMixerError(f"Error al ajustar el volumen maestro: {e}") from e

        target_name = (name or "").strip().lower()
        try:
            raw_sessions = AudioUtilities.GetAllSessions() or []
        except Exception as e:
            raise AudioMixerError(f"No se pudieron obtener sesiones de audio: {e}") from e

        matched_count = 0
        final_vol = volume
        final_mute = mute

        for session in raw_sessions:
            try:
                proc = getattr(session, "Process", None)
                if proc is None:
                    continue
                s_pid = int(getattr(proc, "pid", 0) or 0)
                try:
                    s_name = str(proc.name() or "").strip().lower()
                except Exception:
                    s_name = ""

                # Coincidencia por nombre (afecta a todos los subprocesos de la misma app, ej. Chrome) o por PID
                matches = False
                if target_name and s_name == target_name:
                    matches = True
                elif pid is not None and s_pid == pid:
                    matches = True

                if not matches:
                    continue

                vol_ctrl = getattr(session, "SimpleAudioVolume", None)
                if vol_ctrl is None:
                    continue

                if volume is not None:
                    vol_ctrl.SetMasterVolume(float(volume), None)
                if mute is not None:
                    vol_ctrl.SetMute(int(bool(mute)), None)

                final_vol = round(max(0.0, min(1.0, float(vol_ctrl.GetMasterVolume()))), 3)
                final_mute = bool(vol_ctrl.GetMute())
                matched_count += 1
            except Exception as ex:
                logger.debug("Error modificando sesión individual: %s", ex)
                continue

        if matched_count == 0:
            raise AudioMixerError("No se encontró ninguna sesión de audio activa para la aplicación indicada.")

        return {
            "updated": True,
            "is_master": False,
            "pid": pid,
            "name": name,
            "matched_sessions": matched_count,
            "volume": final_vol,
            "muted": final_mute,
        }
