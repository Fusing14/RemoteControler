"""
Monitor de rendimiento del sistema en tiempo real (CPU, RAM, GPU, Disco, Red y Uptime).
Ejecución no bloqueante diseñada para invocarse vía asyncio.to_thread sin usar jamás shell=True.
Tolera la ausencia de sensores de GPU o temperatura devolviendo null limpio sin errores.
"""

import logging
import os
import shutil
import subprocess
import sys
import threading
import time
from typing import Any, Dict, Optional

import psutil

logger = logging.getLogger("RemoteControler.SystemMonitor")

_net_lock = threading.Lock()
_last_net_bytes_sent: Optional[int] = None
_last_net_bytes_recv: Optional[int] = None
_last_net_ts: Optional[float] = None

_gpu_lock = threading.Lock()
_gpu_cache_name: Optional[str] = None
_gpu_name_probed: bool = False
_nvidia_smi_missing: bool = False
_last_wmi_gpu_poll: float = 0.0
_last_wmi_gpu_usage: Optional[float] = None


class SystemMonitorError(Exception):
    """Error al recolectar métricas del sistema."""
    pass


def _read_cpu_temperature() -> Optional[float]:
    """Intenta leer temperatura de CPU si el SO la expone mediante psutil."""
    try:
        if hasattr(psutil, "sensors_temperatures"):
            temps = psutil.sensors_temperatures()
            if temps:
                for key in ("coretemp", "k10temp", "cpu_thermal", "acpitz"):
                    entries = temps.get(key)
                    if entries:
                        val = getattr(entries[0], "current", None)
                        if val is not None and val > 0:
                            return round(float(val), 1)
                for entries in temps.values():
                    if entries:
                        val = getattr(entries[0], "current", None)
                        if val is not None and val > 0:
                            return round(float(val), 1)
    except Exception as _exc:

        logger.debug("Excepción controlada en system_monitor: %s", type(_exc).__name__)
    return None


def _probe_nvidia_gpu() -> Optional[Dict[str, Any]]:
    """Consulta métricas GPU vía nvidia-smi si está disponible en el sistema (sin shell=True)."""
    global _nvidia_smi_missing
    if _nvidia_smi_missing:
        return None

    smi_path = shutil.which("nvidia-smi")
    if not smi_path:
        _nvidia_smi_missing = True
        return None

    try:
        proc = subprocess.run(
            [
                smi_path,
                "--query-gpu=name,utilization.gpu,temperature.gpu,memory.used,memory.total",
                "--format=csv,noheader,nounits",
            ],
            capture_output=True,
            text=True,
            timeout=1.5,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        if proc.returncode != 0 or not proc.stdout.strip():
            return None

        first_line = proc.stdout.strip().splitlines()[0]
        parts = [p.strip() for p in first_line.split(",")]
        if len(parts) < 5:
            return None

        def _parse_num(s: str) -> Optional[float]:
            try:
                return round(float(s), 1)
            except (ValueError, TypeError):
                return None

        return {
            "name": parts[0] or None,
            "usage_percent": _parse_num(parts[1]),
            "temp_c": _parse_num(parts[2]),
            "vram_used_mb": _parse_num(parts[3]),
            "vram_total_mb": _parse_num(parts[4]),
        }
    except Exception as e:
        logger.debug("Consulta nvidia-smi no disponible: %s", e)
        return None


def _probe_windows_generic_gpu() -> Dict[str, Any]:
    """
    Fallback multi-fabricante (AMD / Intel / genérica) en Windows usando contadores
    de rendimiento y Win32_VideoController sin shell=True y con caché de enfriamiento.
    """
    global _gpu_cache_name, _gpu_name_probed, _last_wmi_gpu_poll, _last_wmi_gpu_usage

    if sys.platform != "win32":
        return {
            "name": None,
            "usage_percent": None,
            "temp_c": None,
            "vram_used_mb": None,
            "vram_total_mb": None,
        }

    now = time.monotonic()
    need_name_probe = False
    with _gpu_lock:
        # Limitar consultas PowerShell a 1 vez cada 4 segundos para mantener CPU mínima
        if _gpu_name_probed and (now - _last_wmi_gpu_poll) < 4.0:
            return {
                "name": _gpu_cache_name,
                "usage_percent": _last_wmi_gpu_usage,
                "temp_c": None,
                "vram_used_mb": None,
                "vram_total_mb": None,
            }
        _last_wmi_gpu_poll = now
        if not _gpu_name_probed:
            _gpu_name_probed = True
            need_name_probe = True

    no_window = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    probed_name: Optional[str] = None
    probed_usage: Optional[float] = None
    try:
        from host.core.security.path_security import resolve_system_binary
        ps_bin = resolve_system_binary("powershell.exe")

        if need_name_probe:
            try:
                res_name = subprocess.run(
                    [
                        ps_bin,
                        "-NoProfile",
                        "-NonInteractive",
                        "-Command",
                        "(Get-CimInstance Win32_VideoController | Select-Object -First 1 -ExpandProperty Name)",
                    ],
                    capture_output=True,
                    text=True,
                    timeout=1.8,
                    creationflags=no_window,
                )
                if res_name.returncode == 0 and res_name.stdout.strip():
                    probed_name = res_name.stdout.strip().splitlines()[0].strip()
            except Exception as _exc:

                logger.debug("Excepción controlada en system_monitor: %s", type(_exc).__name__)

        try:
            res_usage = subprocess.run(
                [
                    ps_bin,
                    "-NoProfile",
                    "-NonInteractive",
                    "-Command",
                    "$s = (Get-Counter '\\GPU Engine(*engtype_3D)\\Utilization Percentage' -ErrorAction SilentlyContinue).CounterSamples; if ($s) { [math]::Round(($s | Measure-Object CookedValue -Sum).Sum, 1) }",
                ],
                capture_output=True,
                text=True,
                timeout=1.8,
                creationflags=no_window,
            )
            if res_usage.returncode == 0 and res_usage.stdout.strip():
                raw_val = res_usage.stdout.strip().replace(",", ".")
                val = max(0.0, min(100.0, float(raw_val)))
                probed_usage = round(val, 1)
        except Exception as _exc:

            logger.debug("Excepción controlada en system_monitor: %s", type(_exc).__name__)
    except Exception as _exc:

        logger.debug("Excepción controlada en system_monitor: %s", type(_exc).__name__)

    with _gpu_lock:
        if probed_name is not None:
            _gpu_cache_name = probed_name
        if probed_usage is not None:
            _last_wmi_gpu_usage = probed_usage
        cached_name = _gpu_cache_name
        cached_usage = _last_wmi_gpu_usage

    return {
        "name": cached_name,
        "usage_percent": cached_usage,
        "temp_c": None,
        "vram_used_mb": None,
        "vram_total_mb": None,
    }


def _get_gpu_stats() -> Dict[str, Any]:
    """Obtiene métricas GPU probando primero NVIDIA y luego contadores genéricos Windows."""
    nv = _probe_nvidia_gpu()
    if nv is not None:
        return nv
    return _probe_windows_generic_gpu()


def _compute_network_speeds() -> Dict[str, float]:
    """Calcula velocidades actuales de subida y bajada (KB/s) por delta entre lecturas."""
    global _last_net_bytes_sent, _last_net_bytes_recv, _last_net_ts

    try:
        counters = psutil.net_io_counters()
        now = time.monotonic()
        if counters is None:
            return {"upload_kbps": 0.0, "download_kbps": 0.0}

        with _net_lock:
            if (
                _last_net_ts is None
                or _last_net_bytes_sent is None
                or _last_net_bytes_recv is None
            ):
                _last_net_ts = now
                _last_net_bytes_sent = int(counters.bytes_sent)
                _last_net_bytes_recv = int(counters.bytes_recv)
                return {"upload_kbps": 0.0, "download_kbps": 0.0}

            dt = max(0.05, now - _last_net_ts)
            sent_delta = max(0, int(counters.bytes_sent) - _last_net_bytes_sent)
            recv_delta = max(0, int(counters.bytes_recv) - _last_net_bytes_recv)

            _last_net_ts = now
            _last_net_bytes_sent = int(counters.bytes_sent)
            _last_net_bytes_recv = int(counters.bytes_recv)

            upload_kbps = round((sent_delta / 1024.0) / dt, 1)
            download_kbps = round((recv_delta / 1024.0) / dt, 1)
            return {"upload_kbps": upload_kbps, "download_kbps": download_kbps}
    except Exception as e:
        logger.debug("Error calculando velocidad de red: %s", e)
        return {"upload_kbps": 0.0, "download_kbps": 0.0}


def get_system_stats() -> Dict[str, Any]:
    """
    Recolecta métricas de rendimiento en tiempo real sin bloquear el servidor:
    - CPU (uso %, frecuencia MHz, núcleos físicos/lógicos, temperatura si disponible)
    - RAM (usada GB, total GB, porcentaje %)
    - GPU (nombre, uso %, temperatura °C, VRAM MB — null limpio si no disponible)
    - Disco principal (usado GB, libre GB, total GB, porcentaje %)
    - Red (subida y bajada KB/s)
    - Uptime en segundos
    """
    # 1. CPU (interval=None nunca bloquea)
    try:
        cpu_percent = round(float(psutil.cpu_percent(interval=None)), 1)
    except Exception:
        cpu_percent = 0.0

    cpu_freq_mhz: Optional[float] = None
    try:
        freq = psutil.cpu_freq()
        if freq and freq.current:
            cpu_freq_mhz = round(float(freq.current), 0)
    except Exception as _exc:

        logger.debug("Excepción controlada en system_monitor: %s", type(_exc).__name__)

    cpu_cores_logical = psutil.cpu_count(logical=True) or 1
    cpu_cores_physical = psutil.cpu_count(logical=False) or cpu_cores_logical
    cpu_temp_c = _read_cpu_temperature()

    # 2. RAM
    try:
        vm = psutil.virtual_memory()
        ram_total_gb = round(float(vm.total) / (1024 ** 3), 2)
        ram_used_gb = round(float(vm.used) / (1024 ** 3), 2)
        ram_percent = round(float(vm.percent), 1)
    except Exception:
        ram_total_gb = 0.0
        ram_used_gb = 0.0
        ram_percent = 0.0

    # 3. GPU (multi-fabricante con fallback seguro)
    gpu_stats = _get_gpu_stats()

    # 4. Disco principal
    drive = os.environ.get("SystemDrive", "C:") + "\\" if sys.platform == "win32" else "/"
    try:
        du = psutil.disk_usage(drive)
        disk_total_gb = round(float(du.total) / (1024 ** 3), 1)
        disk_used_gb = round(float(du.used) / (1024 ** 3), 1)
        disk_free_gb = round(float(du.free) / (1024 ** 3), 1)
        disk_percent = round(float(du.percent), 1)
    except Exception:
        disk_total_gb = 0.0
        disk_used_gb = 0.0
        disk_free_gb = 0.0
        disk_percent = 0.0

    # 5. Red
    net_speeds = _compute_network_speeds()

    # 6. Uptime
    try:
        uptime_seconds = max(0, int(time.time() - psutil.boot_time()))
    except Exception:
        uptime_seconds = 0

    return {
        "cpu": {
            "percent": cpu_percent,
            "freq_mhz": cpu_freq_mhz,
            "cores_physical": int(cpu_cores_physical),
            "cores_logical": int(cpu_cores_logical),
            "temp_c": cpu_temp_c,
        },
        "ram": {
            "used_gb": ram_used_gb,
            "total_gb": ram_total_gb,
            "percent": ram_percent,
        },
        "gpu": gpu_stats,
        "disk": {
            "drive": drive,
            "used_gb": disk_used_gb,
            "free_gb": disk_free_gb,
            "total_gb": disk_total_gb,
            "percent": disk_percent,
        },
        "network": net_speeds,
        "uptime_seconds": uptime_seconds,
    }
