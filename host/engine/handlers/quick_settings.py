"""
Manejador nativo del Centro de Control (estilo Win + A) para Windows.
Soporta sin `shell=True` ni `os.system()`:
- Brillo de pantalla: portátiles vía WMI (`WmiMonitorBrightnessMethods`) y monitores
  externos de sobremesa vía DDC/CI (`dxva2.dll` con prototipos Win32 de 64-bit).
- Radios Wi-Fi y Bluetooth vía WinRT (`Windows.Devices.Radios`) y SSID vía `netsh.exe`
  invocado por ruta absoluta de System32.
- Luz nocturna de Windows vía Registro (`winreg` sobre CloudStore `bluelightreductionstate`).
- Estado de volumen maestro y dispositivo de salida de audio activo.
"""

from concurrent.futures import ThreadPoolExecutor
import ctypes
from ctypes import wintypes
import json
import logging
import subprocess
import sys
from typing import Any, Dict, List, Optional, Tuple

from host.core.security.path_security import resolve_system_binary
from host.engine.handlers.audio_mixer import list_audio_sessions

logger = logging.getLogger("RemoteControler.QuickSettings")

ALLOWED_QUICK_SETTINGS = frozenset({
    "bluetooth",
    "wifi",
    "brightness",
    "night_light",
})

_NIGHT_LIGHT_SUBKEY = (
    r"Software\Microsoft\Windows\CurrentVersion\CloudStore\Store\DefaultAccount\Current"
    r"\default$windows.data.bluelightreduction.bluelightreductionstate"
    r"\windows.data.bluelightreduction.bluelightreductionstate"
)


class QuickSettingsError(Exception):
    """Error controlado en operaciones del Centro de Control (Win + A)."""


# =========================================================================
# 1. BRILLO NATIVO: WMI (Portátiles) + DDC/CI Win32 dxva2.dll (Sobremesa)
# =========================================================================

class _PHYSICAL_MONITOR(ctypes.Structure):
    _fields_ = [
        ("hPhysicalMonitor", wintypes.HANDLE),
        ("szPhysicalMonitorDescription", wintypes.WCHAR * 128),
    ]


def _get_hmonitors_win32() -> List[int]:
    """Enumera todos los HMONITOR activos en Windows con prototipos 64-bit."""
    if sys.platform != "win32":
        return []
    user32 = ctypes.windll.user32
    monitors: List[int] = []

    MONITORENUMPROC = ctypes.WINFUNCTYPE(
        wintypes.BOOL,
        wintypes.HMONITOR,
        wintypes.HDC,
        ctypes.POINTER(wintypes.RECT),
        wintypes.LPARAM,
    )
    user32.EnumDisplayMonitors.argtypes = [
        wintypes.HDC,
        ctypes.POINTER(wintypes.RECT),
        MONITORENUMPROC,
        wintypes.LPARAM,
    ]
    user32.EnumDisplayMonitors.restype = wintypes.BOOL

    def _callback(hmonitor, _hdc, _rect, _lparam):
        if hmonitor:
            monitors.append(int(hmonitor))
        return True

    user32.EnumDisplayMonitors(None, None, MONITORENUMPROC(_callback), 0)
    return monitors


def _configure_dxva2_prototypes():
    dxva2 = ctypes.windll.dxva2
    dxva2.GetNumberOfPhysicalMonitorsFromHMONITOR.argtypes = [
        wintypes.HMONITOR,
        ctypes.POINTER(wintypes.DWORD),
    ]
    dxva2.GetNumberOfPhysicalMonitorsFromHMONITOR.restype = wintypes.BOOL

    dxva2.GetPhysicalMonitorsFromHMONITOR.argtypes = [
        wintypes.HMONITOR,
        wintypes.DWORD,
        ctypes.POINTER(_PHYSICAL_MONITOR),
    ]
    dxva2.GetPhysicalMonitorsFromHMONITOR.restype = wintypes.BOOL

    dxva2.GetMonitorBrightness.argtypes = [
        wintypes.HANDLE,
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(wintypes.DWORD),
        ctypes.POINTER(wintypes.DWORD),
    ]
    dxva2.GetMonitorBrightness.restype = wintypes.BOOL

    dxva2.SetMonitorBrightness.argtypes = [
        wintypes.HANDLE,
        wintypes.DWORD,
    ]
    dxva2.SetMonitorBrightness.restype = wintypes.BOOL

    dxva2.DestroyPhysicalMonitors.argtypes = [
        wintypes.DWORD,
        ctypes.POINTER(_PHYSICAL_MONITOR),
    ]
    dxva2.DestroyPhysicalMonitors.restype = wintypes.BOOL
    return dxva2


def _get_ddcci_brightness() -> Optional[int]:
    """Lee el brillo (0..100) de monitores externos DDC/CI vía dxva2.dll."""
    if sys.platform != "win32":
        return None
    try:
        dxva2 = _configure_dxva2_prototypes()
        for hmon in _get_hmonitors_win32():
            count = wintypes.DWORD(0)
            if not dxva2.GetNumberOfPhysicalMonitorsFromHMONITOR(wintypes.HMONITOR(hmon), ctypes.byref(count)):
                continue
            if count.value <= 0:
                continue
            arr = (_PHYSICAL_MONITOR * count.value)()
            if not dxva2.GetPhysicalMonitorsFromHMONITOR(wintypes.HMONITOR(hmon), count.value, arr):
                continue
            try:
                for i in range(count.value):
                    min_b = wintypes.DWORD(0)
                    cur_b = wintypes.DWORD(0)
                    max_b = wintypes.DWORD(0)
                    if dxva2.GetMonitorBrightness(
                        arr[i].hPhysicalMonitor,
                        ctypes.byref(min_b),
                        ctypes.byref(cur_b),
                        ctypes.byref(max_b),
                    ):
                        span = int(max_b.value) - int(min_b.value)
                        if span > 0:
                            pct = round(((int(cur_b.value) - int(min_b.value)) / span) * 100.0)
                            return max(0, min(100, int(pct)))
                        return max(0, min(100, int(cur_b.value)))
            finally:
                dxva2.DestroyPhysicalMonitors(count.value, arr)
    except Exception as exc:
        logger.debug("DDC/CI GetMonitorBrightness no disponible: %s", exc)
    return None


def _set_ddcci_brightness(level: int) -> bool:
    """Ajusta el brillo (0..100) en monitores externos compatibles con DDC/CI."""
    if sys.platform != "win32":
        return False
    clamped = max(0, min(100, int(level)))
    updated_any = False
    try:
        dxva2 = _configure_dxva2_prototypes()
        for hmon in _get_hmonitors_win32():
            count = wintypes.DWORD(0)
            if not dxva2.GetNumberOfPhysicalMonitorsFromHMONITOR(wintypes.HMONITOR(hmon), ctypes.byref(count)):
                continue
            if count.value <= 0:
                continue
            arr = (_PHYSICAL_MONITOR * count.value)()
            if not dxva2.GetPhysicalMonitorsFromHMONITOR(wintypes.HMONITOR(hmon), count.value, arr):
                continue
            try:
                for i in range(count.value):
                    min_b = wintypes.DWORD(0)
                    cur_b = wintypes.DWORD(0)
                    max_b = wintypes.DWORD(0)
                    target = clamped
                    if dxva2.GetMonitorBrightness(
                        arr[i].hPhysicalMonitor,
                        ctypes.byref(min_b),
                        ctypes.byref(cur_b),
                        ctypes.byref(max_b),
                    ):
                        span = int(max_b.value) - int(min_b.value)
                        if span > 0:
                            target = int(min_b.value) + round((clamped / 100.0) * span)
                    if dxva2.SetMonitorBrightness(arr[i].hPhysicalMonitor, wintypes.DWORD(target)):
                        updated_any = True
            finally:
                dxva2.DestroyPhysicalMonitors(count.value, arr)
    except Exception as exc:
        logger.debug("DDC/CI SetMonitorBrightness falló: %s", exc)
    return updated_any


def _run_powershell_script(script: str, timeout_seconds: float = 4.0) -> Tuple[bool, str]:
    """Ejecuta un script estático de PowerShell sin shell=True usando ruta absoluta System32."""
    if sys.platform != "win32":
        return False, ""
    try:
        ps_exe = resolve_system_binary("powershell.exe")
        creation_flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
        proc = subprocess.run(
            [ps_exe, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", script],
            capture_output=True,
            text=True,
            timeout=timeout_seconds,
            shell=False,
            creationflags=creation_flags,
        )
        return proc.returncode == 0, (proc.stdout or "").strip()
    except Exception as exc:
        logger.debug("Error ejecutando PowerShell seguro: %s", exc)
        return False, ""


def _get_wmi_brightness() -> Optional[int]:
    """Lee el brillo (0..100) en portátiles Windows vía WMI."""
    script = (
        "$b = Get-CimInstance -Namespace root/WMI -ClassName WmiMonitorBrightness -ErrorAction SilentlyContinue "
        "| Select-Object -First 1 -ExpandProperty CurrentBrightness; "
        "if ($null -ne $b) { [int]$b }"
    )
    ok, out = _run_powershell_script(script, timeout_seconds=3.0)
    if ok and out.isdigit():
        return max(0, min(100, int(out)))
    return None


def _set_wmi_brightness(level: int) -> bool:
    """Ajusta el brillo (0..100) en portátiles Windows vía WmiMonitorBrightnessMethods."""
    clamped = max(0, min(100, int(level)))
    script = (
        "$m = Get-CimInstance -Namespace root/WMI -ClassName WmiMonitorBrightnessMethods -ErrorAction SilentlyContinue "
        "| Select-Object -First 1; "
        f"if ($null -ne $m) {{ Invoke-CimMethod -InputObject $m -MethodName WmiSetBrightness -Arguments @{{Timeout=1; Brightness=[byte]{clamped}}} | Out-Null; Write-Output 'OK' }}"
    )
    ok, out = _run_powershell_script(script, timeout_seconds=3.5)
    return ok and "OK" in out


def get_brightness_state() -> Dict[str, Any]:
    """Obtiene brillo disponible (WMI portátil primero, luego DDC/CI monitor externo)."""
    wmi_lvl = _get_wmi_brightness()
    if wmi_lvl is not None:
        return {"available": True, "level": wmi_lvl, "method": "wmi"}

    ddcci_lvl = _get_ddcci_brightness()
    if ddcci_lvl is not None:
        return {"available": True, "level": ddcci_lvl, "method": "ddcci"}

    return {"available": False, "level": 100, "method": None}


def set_brightness_level(level: int) -> Dict[str, Any]:
    """Establece el brillo (0..100) intentando WMI y DDC/CI."""
    clamped = max(0, min(100, int(level)))
    if _set_wmi_brightness(clamped):
        return {"available": True, "level": clamped, "method": "wmi"}
    if _set_ddcci_brightness(clamped):
        return {"available": True, "level": clamped, "method": "ddcci"}
    raise QuickSettingsError("Este monitor o PC no admite control de brillo por software (WMI / DDC/CI).")


# =========================================================================
# 2. RADIOS WINDOWS: WI-FI Y BLUETOOTH (WinRT + netsh SSID)
# =========================================================================

def _get_wifi_ssid() -> Optional[str]:
    """Obtiene el SSID de la red Wi-Fi conectada usando netsh.exe por ruta absoluta."""
    if sys.platform != "win32":
        return None
    try:
        netsh_exe = resolve_system_binary("netsh.exe")
        creation_flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
        proc = subprocess.run(
            [netsh_exe, "wlan", "show", "interfaces"],
            capture_output=True,
            text=True,
            timeout=2.5,
            shell=False,
            creationflags=creation_flags,
        )
        if proc.returncode != 0:
            return None
        for line in (proc.stdout or "").splitlines():
            stripped = line.strip()
            if stripped.upper().startswith("SSID") and not stripped.upper().startswith("BSSID"):
                parts = stripped.split(":", 1)
                if len(parts) == 2:
                    ssid = parts[1].strip()
                    if ssid:
                        return ssid
    except Exception as _exc:

        logger.debug("Excepción controlada en quick_settings: %s", type(_exc).__name__)
    return None


def get_radios_state() -> Tuple[Dict[str, Any], Dict[str, Any]]:
    """Consulta el estado de Wi-Fi y Bluetooth en una única llamada WinRT segura."""
    wifi_state: Dict[str, Any] = {"available": False, "enabled": False, "ssid": None}
    bt_state: Dict[str, Any] = {"available": False, "enabled": False}
    if sys.platform != "win32":
        return wifi_state, bt_state

    script = r"""
Add-Type -AssemblyName System.Runtime.WindowsRuntime
$asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
})[0]
function AwaitOp($WinRtTask, $ResultType) {
    $asTask = $asTaskGeneric.MakeGenericMethod($ResultType)
    $netTask = $asTask.Invoke($null, @($WinRtTask))
    $netTask.Wait(2500) | Out-Null
    $netTask.Result
}
[Windows.Devices.Radios.Radio,Windows.System.Devices,ContentType=WindowsRuntime] | Out-Null
$radios = AwaitOp ([Windows.Devices.Radios.Radio]::GetRadiosAsync()) ([System.Collections.Generic.IReadOnlyList[Windows.Devices.Radios.Radio]])
$res = @{ wifi_available=$false; wifi_enabled=$false; bt_available=$false; bt_enabled=$false }
foreach ($r in $radios) {
    if ($r.Kind -eq 'WiFi') {
        $res.wifi_available = $true
        $res.wifi_enabled = ($r.State -eq 'On')
    } elseif ($r.Kind -eq 'Bluetooth') {
        $res.bt_available = $true
        $res.bt_enabled = ($r.State -eq 'On')
    }
}
$res | ConvertTo-Json -Compress
"""
    ok, out = _run_powershell_script(script, timeout_seconds=4.5)
    if ok and out:
        try:
            # Tomar la última línea JSON por si PowerShell imprimió algún aviso previo
            json_line = [ln.strip() for ln in out.splitlines() if ln.strip().startswith("{")][-1]
            data = json.loads(json_line)
            wifi_state["available"] = bool(data.get("wifi_available", False))
            wifi_state["enabled"] = bool(data.get("wifi_enabled", False))
            bt_state["available"] = bool(data.get("bt_available", False))
            bt_state["enabled"] = bool(data.get("bt_enabled", False))
        except Exception as exc:
            logger.debug("No se pudo parsear respuesta WinRT de radios: %s", exc)

    if wifi_state["available"] and wifi_state["enabled"]:
        wifi_state["ssid"] = _get_wifi_ssid()

    return wifi_state, bt_state


def set_radio_state(kind: str, enabled: bool) -> Dict[str, Any]:
    """Activa o desactiva Wi-Fi o Bluetooth usando Windows.Devices.Radios (sin shell=True)."""
    kind_map = {"wifi": "WiFi", "bluetooth": "Bluetooth"}
    winrt_kind = kind_map.get(kind.strip().lower())
    if not winrt_kind:
        raise ValueError(f"Tipo de radio no permitido: {kind!r}")

    target_state = "On" if enabled else "Off"
    script = f"""
Add-Type -AssemblyName System.Runtime.WindowsRuntime
$asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {{
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
}})[0]
function AwaitOp($WinRtTask, $ResultType) {{
    $asTask = $asTaskGeneric.MakeGenericMethod($ResultType)
    $netTask = $asTask.Invoke($null, @($WinRtTask))
    $netTask.Wait(3000) | Out-Null
    $netTask.Result
}}
[Windows.Devices.Radios.Radio,Windows.System.Devices,ContentType=WindowsRuntime] | Out-Null
[Windows.Devices.Radios.RadioAccessStatus,Windows.System.Devices,ContentType=WindowsRuntime] | Out-Null
[Windows.Devices.Radios.RadioState,Windows.System.Devices,ContentType=WindowsRuntime] | Out-Null
$radios = AwaitOp ([Windows.Devices.Radios.Radio]::GetRadiosAsync()) ([System.Collections.Generic.IReadOnlyList[Windows.Devices.Radios.Radio]])
$target = $radios | Where-Object {{ $_.Kind -eq '{winrt_kind}' }} | Select-Object -First 1
if ($null -eq $target) {{
    Write-Output 'NO_HARDWARE'
    exit 0
}}
$res = AwaitOp ($target.SetStateAsync([Windows.Devices.Radios.RadioState]::{target_state})) ([Windows.Devices.Radios.RadioAccessStatus])
Write-Output ("STATUS:" + $res.ToString())
"""
    ok, out = _run_powershell_script(script, timeout_seconds=5.5)
    if "NO_HARDWARE" in out:
        raise QuickSettingsError(f"No se detectó adaptador de {winrt_kind} en este PC.")
    if ok and "STATUS:Allowed" in out:
        return {"available": True, "enabled": bool(enabled)}
    if "DeniedByUser" in out or "DeniedBySystem" in out:
        raise QuickSettingsError(
            f"Windows denegó el cambio de {winrt_kind}. Ejecuta RemoteControler Host como Administrador."
        )
    raise QuickSettingsError(f"No se pudo cambiar el estado de {winrt_kind} en Windows.")


# =========================================================================
# 3. LUZ NOCTURNA DE WINDOWS (CloudStore Registry - winreg)
# =========================================================================

def _decode_night_light_enabled(blob: bytes) -> bool:
    """Determina si la Luz Nocturna está activada en el blob binario CloudStore de Windows 10/11."""
    if not blob or len(blob) < 20:
        return False
    return len(blob) > 18 and blob[18] == 0x15


def _encode_night_light_blob(existing: bytes, enabled: bool) -> bytes:
    """Actualiza de forma segura el blob binario CloudStore para encender/apagar Luz Nocturna."""
    data = bytearray(existing)
    if len(data) < 25:
        raise QuickSettingsError("Estructura de registro de Luz Nocturna no reconocida.")

    currently_enabled = _decode_night_light_enabled(existing)
    if currently_enabled == enabled:
        return bytes(data)

    # Incrementar el timestamp interno (bytes 10..14) para que Windows aplique el cambio al instante
    for idx in range(10, 15):
        if data[idx] != 0xFF:
            data[idx] = (data[idx] + 1) & 0xFF
            break

    if enabled:
        # Insertar secuencia de activación (0x10 0x00) tras el byte 22 y fijar marcador 0x15 en [18]
        out = bytearray(len(data) + 2)
        out[0:22] = data[0:22]
        out[18] = 0x15
        out[22] = 0x10
        out[23] = 0x00
        out[24:] = data[22:]
        return bytes(out)
    else:
        # Eliminar los 2 bytes de estado activo y restaurar marcador 0x13 en [18]
        out = bytearray(len(data) - 2)
        out[0:22] = data[0:22]
        out[18] = 0x13
        out[22:] = data[24:]
        return bytes(out)


def get_night_light_state() -> Dict[str, Any]:
    """Lee el estado de la Luz Nocturna de Windows desde HKCU sin procesos externos."""
    if sys.platform != "win32":
        return {"available": False, "enabled": False}
    try:
        import winreg
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, _NIGHT_LIGHT_SUBKEY, 0, winreg.KEY_READ) as key:
            raw_val, _ = winreg.QueryValueEx(key, "Data")
            if isinstance(raw_val, (bytes, bytearray)) and len(raw_val) >= 20:
                return {"available": True, "enabled": _decode_night_light_enabled(bytes(raw_val))}
    except Exception as exc:
        logger.debug("Luz nocturna no disponible en el registro: %s", exc)
    return {"available": False, "enabled": False}


def set_night_light_state(enabled: bool) -> Dict[str, Any]:
    """Activa o desactiva la Luz Nocturna de Windows actualizando HKCU CloudStore."""
    if sys.platform != "win32":
        raise QuickSettingsError("La Luz Nocturna solo es compatible con Windows.")
    try:
        import winreg
        with winreg.OpenKey(
            winreg.HKEY_CURRENT_USER,
            _NIGHT_LIGHT_SUBKEY,
            0,
            winreg.KEY_READ | winreg.KEY_SET_VALUE,
        ) as key:
            raw_val, reg_type = winreg.QueryValueEx(key, "Data")
            if not isinstance(raw_val, (bytes, bytearray)):
                raise QuickSettingsError("Clave de Luz Nocturna inválida.")
            new_blob = _encode_night_light_blob(bytes(raw_val), enabled=bool(enabled))
            winreg.SetValueEx(key, "Data", 0, reg_type, new_blob)
            return {"available": True, "enabled": bool(enabled)}
    except QuickSettingsError:
        raise
    except Exception as exc:
        raise QuickSettingsError(f"No se pudo cambiar la Luz Nocturna en Windows: {exc}") from exc


# =========================================================================
# 4. AUDIO MAESTRO Y DISPOSITIVO DE SALIDA ACTIVO
# =========================================================================

def _get_audio_summary() -> Dict[str, Any]:
    """Obtiene volumen maestro, mute y nombre del dispositivo de salida de audio activo."""
    volume_percent = 50
    volume_muted = False
    output_device: Optional[str] = None

    try:
        mixer = list_audio_sessions()
        if isinstance(mixer, dict) and mixer.get("available"):
            master_vol = mixer.get("master_volume")
            if isinstance(master_vol, (int, float)):
                volume_percent = max(0, min(100, int(round(float(master_vol) * 100.0))))
            volume_muted = bool(mixer.get("master_muted", False))
    except Exception as _exc:

        logger.debug("Excepción controlada en quick_settings: %s", type(_exc).__name__)

    if sys.platform == "win32":
        try:
            from pycaw.pycaw import AudioUtilities  # type: ignore
            speakers = AudioUtilities.GetSpeakers()
            friendly = getattr(speakers, "FriendlyName", None)
            if isinstance(friendly, str) and friendly.strip():
                output_device = friendly.strip()
        except Exception as _exc:

            logger.debug("Excepción controlada en quick_settings: %s", type(_exc).__name__)

    return {
        "volume_percent": volume_percent,
        "volume_muted": volume_muted,
        "output_device": output_device,
    }


# =========================================================================
# 5. PUNTOS DE ENTRADA PÚBLICOS (`QUICK_SETTINGS_STATUS` / `SET`)
# =========================================================================

def get_quick_settings_status() -> Dict[str, Any]:
    """
    Devuelve en una sola llamada paralela el estado del Centro de Control (Win + A):
    Wi-Fi, Bluetooth, Brillo, Luz nocturna, volumen maestro y dispositivo de salida.
    """
    with ThreadPoolExecutor(max_workers=4) as pool:
        fut_radios = pool.submit(get_radios_state)
        fut_bright = pool.submit(get_brightness_state)
        fut_night = pool.submit(get_night_light_state)
        fut_audio = pool.submit(_get_audio_summary)

        try:
            wifi, bluetooth = fut_radios.result(timeout=5.0)
        except Exception:
            wifi = {"available": False, "enabled": False, "ssid": None}
            bluetooth = {"available": False, "enabled": False}

        try:
            brightness = fut_bright.result(timeout=4.0)
        except Exception:
            brightness = {"available": False, "level": 100, "method": None}

        try:
            night_light = fut_night.result(timeout=2.0)
        except Exception:
            night_light = {"available": False, "enabled": False}

        try:
            audio = fut_audio.result(timeout=3.0)
        except Exception:
            audio = {"volume_percent": 50, "volume_muted": False, "output_device": None}

    return {
        "bluetooth": bluetooth,
        "wifi": wifi,
        "brightness": brightness,
        "night_light": night_light,
        "volume_muted": bool(audio["volume_muted"]),
        "volume_percent": int(audio["volume_percent"]),
        "output_device": audio["output_device"],
    }


def execute_quick_setting(
    setting: str,
    enabled: Optional[bool] = None,
    value: Optional[int] = None,
) -> Dict[str, Any]:
    """Ejecuta un ajuste del Centro de Control validado estrictamente contra la lista blanca."""
    clean = (setting or "").strip().lower()
    if clean not in ALLOWED_QUICK_SETTINGS:
        raise ValueError(f"Ajuste rápido no autorizado: {setting!r}")

    if clean == "brightness":
        if value is None or isinstance(value, bool) or not isinstance(value, int) or not (0 <= value <= 100):
            raise ValueError("value debe ser un entero entre 0 y 100 para 'brightness'.")
        res = set_brightness_level(value)
        return {"status": "success", "setting": clean, "brightness": res}

    if enabled is None or not isinstance(enabled, bool):
        raise ValueError(f"enabled (bool) es obligatorio para '{clean}'.")

    if clean in ("wifi", "bluetooth"):
        res = set_radio_state(clean, enabled)
        return {"status": "success", "setting": clean, clean: res}

    # clean == "night_light"
    res = set_night_light_state(enabled)
    return {"status": "success", "setting": clean, "night_light": res}
