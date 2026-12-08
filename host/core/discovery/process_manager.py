"""
Gestor de procesos y aplicaciones activas en Windows (Running Apps Manager).
Permite enumerar las ventanas visibles de aplicaciones de usuario en el escritorio
(incluyendo aplicaciones UWP alojadas en ApplicationFrameHost.exe) y cerrarlas de forma
ordenada (WM_CLOSE) o forzada (TerminateProcess/taskkill).
Incluye manejo granular de excepciones por proceso (NoSuchProcess, AccessDenied,
ZombieProcess, OSError, PermissionError) y protecciones estrictas contra el cierre
accidental de procesos críticos del sistema.
"""

import ctypes
from ctypes import wintypes
import logging
import os
import subprocess
import sys
import time
from typing import List, Dict, Any, Tuple

from host.core.security.path_security import resolve_system_binary

logger = logging.getLogger("RemoteControler.ProcessManager")

# Procesos críticos del sistema operativo o componentes del núcleo que nunca deben cerrarse
PROTECTED_PROCESS_NAMES = {
    "system",
    "system idle process",
    "idle",
    "registry",
    "memory compression",
    "explorer.exe",
    "csrss.exe",
    "wininit.exe",
    "winlogon.exe",
    "svchost.exe",
    "lsass.exe",
    "lsaiso.exe",
    "smss.exe",
    "services.exe",
    "dwm.exe",
    "spoolsv.exe",
    "sihost.exe",
    "fontdrvhost.exe",
    "conhost.exe",
    "audiodg.exe",
    "ctfmon.exe",
    "taskhostw.exe",
    "dllhost.exe",
    "runtimebroker.exe",
    "searchindexer.exe",
    "wmiprvse.exe",
    "msmpeng.exe",
    "nissrv.exe",
    "smartscreen.exe",
    "securityhealthservice.exe",
    "securityhealthsystray.exe",
    "dashost.exe",
    "wuauclt.exe",
    "trustedinstaller.exe",
    "tiworker.exe",
}

# Procesos o ventanas internas de Windows a ignorar en el listado de aplicaciones de usuario
IGNORED_WINDOW_NAMES = {
    "textinputhost.exe",
    "shellexperiencehost.exe",
    "searchhost.exe",
    "searchapp.exe",
    "startmenuexperiencehost.exe",
    "lockapp.exe",
    "systemsettings.exe",
    "widgets.exe",
    "widgetservice.exe",
    "gamebar.exe",
    "gamebarpresencewriter.exe",
}

IGNORED_WINDOW_TITLES = {
    "program manager",
    "start",
    "inicio",
    "msctfime ui",
    "default ime",
    "cortana",
    "windows input experience",
    "microsoft text input application",
    "windows shell experience host",
}


class AppCloseError(Exception):
    """Error al intentar cerrar un proceso."""
    pass


class AppCloseSecurityError(AppCloseError):
    """Error cuando se intenta cerrar un proceso crítico o no autorizado."""
    pass


try:
    import psutil
except ImportError:
    psutil = None

TH32CS_SNAPPROCESS = 0x00000002


if sys.platform == "win32":
    class RECT(ctypes.Structure):
        _fields_ = [
            ("left", wintypes.LONG),
            ("top", wintypes.LONG),
            ("right", wintypes.LONG),
            ("bottom", wintypes.LONG),
        ]

    class PROCESSENTRY32(ctypes.Structure):
        _fields_ = [
            ("dwSize", wintypes.DWORD),
            ("cntUsage", wintypes.DWORD),
            ("th32ProcessID", wintypes.DWORD),
            ("th32DefaultHeapID", ctypes.c_size_t),
            ("th32ModuleID", wintypes.DWORD),
            ("cntThreads", wintypes.DWORD),
            ("th32ParentProcessID", wintypes.DWORD),
            ("pcPriClassBase", wintypes.LONG),
            ("dwFlags", wintypes.DWORD),
            ("szExeFile", ctypes.c_wchar * 260),
        ]

    user32 = ctypes.windll.user32
    kernel32 = ctypes.windll.kernel32
    dwmapi = ctypes.windll.dwmapi

    # Prototipos 64-bit seguros para evitar truncamiento de punteros HWND/HANDLE
    user32.IsWindowVisible.argtypes = [wintypes.HWND]
    user32.IsWindowVisible.restype = wintypes.BOOL

    user32.GetWindowTextLengthW.argtypes = [wintypes.HWND]
    user32.GetWindowTextLengthW.restype = ctypes.c_int

    user32.GetWindowTextW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
    user32.GetWindowTextW.restype = ctypes.c_int

    if hasattr(user32, "GetWindowLongPtrW"):
        user32.GetWindowLongPtrW.argtypes = [wintypes.HWND, ctypes.c_int]
        user32.GetWindowLongPtrW.restype = ctypes.c_ssize_t
        _get_window_long = user32.GetWindowLongPtrW
    else:
        user32.GetWindowLongW.argtypes = [wintypes.HWND, ctypes.c_int]
        user32.GetWindowLongW.restype = wintypes.LONG
        _get_window_long = user32.GetWindowLongW

    user32.GetWindow.argtypes = [wintypes.HWND, wintypes.UINT]
    user32.GetWindow.restype = wintypes.HWND

    user32.GetWindowRect.argtypes = [wintypes.HWND, ctypes.POINTER(RECT)]
    user32.GetWindowRect.restype = wintypes.BOOL

    user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
    user32.GetWindowThreadProcessId.restype = wintypes.DWORD

    user32.GetForegroundWindow.argtypes = []
    user32.GetForegroundWindow.restype = wintypes.HWND

    user32.OpenInputDesktop.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    user32.OpenInputDesktop.restype = wintypes.HANDLE

    user32.OpenDesktopW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    user32.OpenDesktopW.restype = wintypes.HANDLE

    user32.GetThreadDesktop.argtypes = [wintypes.DWORD]
    user32.GetThreadDesktop.restype = wintypes.HANDLE

    user32.CloseDesktop.argtypes = [wintypes.HANDLE]
    user32.CloseDesktop.restype = wintypes.BOOL

    user32.PostMessageW.argtypes = [wintypes.HWND, wintypes.UINT, wintypes.WPARAM, wintypes.LPARAM]
    user32.PostMessageW.restype = wintypes.BOOL

    WNDENUMPROC = ctypes.WINFUNCTYPE(wintypes.BOOL, wintypes.HWND, wintypes.LPARAM)
    user32.EnumWindows.argtypes = [WNDENUMPROC, wintypes.LPARAM]
    user32.EnumWindows.restype = wintypes.BOOL

    user32.EnumDesktopWindows.argtypes = [wintypes.HANDLE, WNDENUMPROC, wintypes.LPARAM]
    user32.EnumDesktopWindows.restype = wintypes.BOOL

    user32.EnumChildWindows.argtypes = [wintypes.HWND, WNDENUMPROC, wintypes.LPARAM]
    user32.EnumChildWindows.restype = wintypes.BOOL

    kernel32.OpenProcess.argtypes = [wintypes.DWORD, wintypes.BOOL, wintypes.DWORD]
    kernel32.OpenProcess.restype = wintypes.HANDLE

    kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
    kernel32.CloseHandle.restype = wintypes.BOOL

    kernel32.TerminateProcess.argtypes = [wintypes.HANDLE, wintypes.UINT]
    kernel32.TerminateProcess.restype = wintypes.BOOL

    kernel32.ProcessIdToSessionId.argtypes = [wintypes.DWORD, ctypes.POINTER(wintypes.DWORD)]
    kernel32.ProcessIdToSessionId.restype = wintypes.BOOL

    kernel32.QueryFullProcessImageNameW.argtypes = [
        wintypes.HANDLE,
        wintypes.DWORD,
        wintypes.LPWSTR,
        ctypes.POINTER(wintypes.DWORD),
    ]
    kernel32.QueryFullProcessImageNameW.restype = wintypes.BOOL

    dwmapi.DwmGetWindowAttribute.argtypes = [wintypes.HWND, wintypes.DWORD, wintypes.LPCVOID, wintypes.DWORD]
    dwmapi.DwmGetWindowAttribute.restype = ctypes.HRESULT
else:
    RECT = None  # type: ignore
    PROCESSENTRY32 = None  # type: ignore
    _get_window_long = None  # type: ignore


def _is_system_or_ignored_process(name: str) -> bool:
    """Comprueba si un nombre de proceso pertenece al kernel o componentes internos de Windows."""
    lower = (name or "").strip().lower()
    if not lower:
        return True
    return lower in PROTECTED_PROCESS_NAMES or lower in IGNORED_WINDOW_NAMES


def _safe_read_process_metrics(pid: int) -> Dict[str, Any]:
    """
    Lee atributos opcionales de telemetría (memoria MB, CPU sin bloqueo, estado)
    de forma ultra rápida y tolerante a fallos por proceso individual.
    Nunca llama a cpu_percent con intervalo bloqueante.
    """
    metrics: Dict[str, Any] = {
        "memory_mb": 0.0,
        "cpu_percent": 0.0,
        "status": "running",
    }
    if psutil is None or pid <= 4:
        return metrics

    try:
        proc = psutil.Process(pid)
    except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError, PermissionError):
        return metrics
    except Exception:
        return metrics

    try:
        mem = proc.memory_info()
        if mem and getattr(mem, "rss", None) is not None:
            metrics["memory_mb"] = round(float(mem.rss) / (1024 * 1024), 1)
    except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError, PermissionError) as _exc:

        logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)
    except Exception as _exc:

        logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)

    try:
        # interval=None retorna instantáneamente sin bloquear el hilo
        cpu = proc.cpu_percent(interval=None)
        if cpu is not None:
            metrics["cpu_percent"] = round(float(cpu), 1)
    except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError, PermissionError) as _exc:

        logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)
    except Exception as _exc:

        logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)

    try:
        st = proc.status()
        if st:
            metrics["status"] = str(st)
    except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError, PermissionError) as _exc:

        logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)
    except Exception as _exc:

        logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)

    return metrics


def get_process_name_by_pid(pid: int) -> str:
    """Obtiene el nombre del ejecutable a partir de su Process ID con manejo granular de errores."""
    if pid <= 0:
        return "System Idle Process"
    if pid == 4:
        return "System"

    if sys.platform != "win32":
        return "mock_app.exe"

    if psutil is not None:
        try:
            p = psutil.Process(pid)
            name = p.name()
            if name:
                return str(name)
        except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError, PermissionError) as _exc:

            logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)
        except Exception as _exc:

            logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)

    try:
        h_proc = kernel32.OpenProcess(0x1000, False, pid)
        if not h_proc:
            return "Unknown"
        try:
            buf = ctypes.create_unicode_buffer(512)
            size = wintypes.DWORD(512)
            if kernel32.QueryFullProcessImageNameW(h_proc, 0, buf, ctypes.byref(size)):
                return os.path.basename(buf.value)
            return "Unknown"
        finally:
            kernel32.CloseHandle(h_proc)
    except Exception:
        return "Unknown"


def _resolve_uwp_child_process(hwnd: int, host_pid: int) -> Tuple[int, str]:
    """
    Para aplicaciones UWP alojadas dentro de ApplicationFrameHost.exe, inspecciona
    las ventanas hijas para encontrar el PID y ejecutable real de la app UWP.
    """
    if sys.platform != "win32":
        return host_pid, "ApplicationFrameHost.exe"

    found_pid = host_pid
    found_name = "ApplicationFrameHost.exe"

    def child_cb(child_hwnd: int, lParam: int) -> bool:
        nonlocal found_pid, found_name
        try:
            c_pid = wintypes.DWORD()
            user32.GetWindowThreadProcessId(child_hwnd, ctypes.byref(c_pid))
            if c_pid.value > 4 and c_pid.value != host_pid:
                c_name = get_process_name_by_pid(int(c_pid.value))
                if c_name and c_name != "Unknown" and c_name.lower() != "applicationframehost.exe":
                    found_pid = int(c_pid.value)
                    found_name = c_name
                    return False  # Encontrado, detener enumeración
        except Exception as _exc:

            logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)
        return True

    try:
        user32.EnumChildWindows(hwnd, WNDENUMPROC(child_cb), 0)
    except Exception as _exc:

        logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)

    return found_pid, found_name


def _collect_background_processes(
    my_pid: int,
    primary_pids: set[int],
    primary_names: set[str],
) -> List[Dict[str, Any]]:
    """
    Recolecta procesos de usuario en segundo plano con manejo granular por proceso.
    Un fallo de AccessDenied / NoSuchProcess / ZombieProcess / OSError en un proceso
    jamás aborta ni interrumpe la enumeración del resto.
    """
    background_apps: List[Dict[str, Any]] = []

    if psutil is not None:
        try:
            proc_iterator = psutil.process_iter()
            while True:
                try:
                    proc = next(proc_iterator)
                except StopIteration:
                    break
                except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError, PermissionError):
                    continue
                except Exception as ex:
                    logger.debug("Error iterando siguiente proceso en psutil: %s", ex)
                    continue

                try:
                    p_id = int(proc.pid)
                    if p_id <= 4 or p_id == my_pid or p_id in primary_pids:
                        continue

                    try:
                        exe_name = str(proc.name() or "").strip()
                    except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError, PermissionError):
                        continue

                    if not exe_name:
                        continue

                    lower_name = exe_name.lower()
                    if _is_system_or_ignored_process(lower_name) or lower_name in primary_names:
                        continue

                    # Filtrar procesos de Session 0 (servicios de sistema) en Windows
                    if sys.platform == "win32":
                        try:
                            my_sid = wintypes.DWORD()
                            proc_sid = wintypes.DWORD()
                            if kernel32.ProcessIdToSessionId(my_pid, ctypes.byref(my_sid)):
                                if kernel32.ProcessIdToSessionId(p_id, ctypes.byref(proc_sid)):
                                    if proc_sid.value == 0 and my_sid.value != 0:
                                        continue
                                    if proc_sid.value != my_sid.value:
                                        continue
                        except Exception as _exc:

                            logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)

                    # Leer atributos de telemetría con protección granular
                    memory_mb = 0.0
                    cpu_pct = 0.0
                    proc_status = "running"

                    try:
                        mem = proc.memory_info()
                        if mem and getattr(mem, "rss", None) is not None:
                            memory_mb = round(float(mem.rss) / (1024 * 1024), 1)
                    except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError, PermissionError) as _exc:

                        logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)

                    try:
                        cpu = proc.cpu_percent(interval=None)
                        if cpu is not None:
                            cpu_pct = round(float(cpu), 1)
                    except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError, PermissionError) as _exc:

                        logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)

                    try:
                        st = proc.status()
                        if st:
                            proc_status = str(st)
                    except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError, PermissionError) as _exc:

                        logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)

                    background_apps.append({
                        "pid": p_id,
                        "name": exe_name,
                        "title": exe_name,
                        "hwnd": 0,
                        "category": "background",
                        "is_foreground": False,
                        "memory_mb": memory_mb,
                        "cpu_percent": cpu_pct,
                        "status": proc_status,
                    })
                except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError, PermissionError):
                    continue
                except Exception as ex:
                    logger.debug("Error leyendo proceso individual: %s", ex)
                    continue
        except Exception as ex:
            logger.warning("Error general inicializando psutil.process_iter: %s", ex)
    elif sys.platform == "win32":
        # Fallback nativo Win32 Toolhelp32
        try:
            my_sid = wintypes.DWORD()
            kernel32.ProcessIdToSessionId(my_pid, ctypes.byref(my_sid))
            h_snap = kernel32.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
            if h_snap and h_snap != -1:
                try:
                    pe = PROCESSENTRY32()
                    pe.dwSize = ctypes.sizeof(PROCESSENTRY32)
                    if kernel32.Process32FirstW(h_snap, ctypes.byref(pe)):
                        while True:
                            p_id = int(pe.th32ProcessID)
                            exe_name = str(pe.szExeFile).strip()
                            lower_name = exe_name.lower()

                            if (
                                p_id > 4
                                and p_id != my_pid
                                and not _is_system_or_ignored_process(lower_name)
                                and p_id not in primary_pids
                                and lower_name not in primary_names
                            ):
                                proc_sid = wintypes.DWORD()
                                if kernel32.ProcessIdToSessionId(p_id, ctypes.byref(proc_sid)):
                                    if proc_sid.value == my_sid.value:
                                        background_apps.append({
                                            "pid": p_id,
                                            "name": exe_name,
                                            "title": exe_name,
                                            "hwnd": 0,
                                            "category": "background",
                                            "is_foreground": False,
                                            "memory_mb": 0.0,
                                            "cpu_percent": 0.0,
                                            "status": "running",
                                        })

                            if not kernel32.Process32NextW(h_snap, ctypes.byref(pe)):
                                break
                finally:
                    kernel32.CloseHandle(h_snap)
        except Exception as ex:
            logger.debug("Error en fallback Toolhelp32: %s", ex)

    by_bg_name: Dict[str, Dict[str, Any]] = {}
    for bg_app in background_apps:
        k = bg_app["name"].lower()
        if k not in by_bg_name:
            by_bg_name[k] = bg_app
        else:
            # Conservar el proceso con mayor consumo de memoria como representante
            if bg_app.get("memory_mb", 0.0) > by_bg_name[k].get("memory_mb", 0.0):
                by_bg_name[k] = bg_app

    deduped = list(by_bg_name.values())
    deduped.sort(key=lambda a: a["name"].lower())
    return deduped


def list_running_apps() -> List[Dict[str, Any]]:
    """
    Enumera las aplicaciones en ejecución clasificadas en:
    1. 'primary': Ventanas principales interactivas en la barra de tareas (GW_OWNER == 0, visibles,
       no-cloaked, dimensiones válidas), resolviendo apps UWP (ApplicationFrameHost.exe) a su
       título y proceso real. Ordena la ventana en primer plano primero.
    2. 'background': Procesos secundarios de usuario en la misma sesión de Windows (sin ventana
       interactiva), protegidos contra AccessDenied/NoSuchProcess/ZombieProcess.
    """
    if sys.platform != "win32":
        return [
            {"pid": 1234, "name": "Code.exe", "title": "VS Code - RemoteControler", "hwnd": 1001, "category": "primary", "is_foreground": True, "memory_mb": 240.0, "cpu_percent": 1.2, "status": "running"},
            {"pid": 5678, "name": "chrome.exe", "title": "Google Chrome", "hwnd": 1002, "category": "primary", "is_foreground": False, "memory_mb": 512.0, "cpu_percent": 2.4, "status": "running"},
            {"pid": 9012, "name": "spotify.exe", "title": "Spotify Free", "hwnd": 0, "category": "background", "is_foreground": False, "memory_mb": 128.0, "cpu_percent": 0.1, "status": "running"},
            {"pid": 3456, "name": "discord.exe", "title": "Discord Background", "hwnd": 0, "category": "background", "is_foreground": False, "memory_mb": 190.0, "cpu_percent": 0.3, "status": "running"},
        ]

    fg_hwnd = 0
    try:
        fg_hwnd = int(user32.GetForegroundWindow() or 0)
    except Exception:
        fg_hwnd = 0

    my_pid = os.getpid()
    raw_apps: List[Dict[str, Any]] = []

    def enum_cb(hwnd: int, lParam: int) -> bool:
        try:
            if not user32.IsWindowVisible(hwnd):
                return True

            length = user32.GetWindowTextLengthW(hwnd)
            if length <= 0:
                return True

            buff = ctypes.create_unicode_buffer(length + 1)
            user32.GetWindowTextW(hwnd, buff, length + 1)
            title = buff.value.strip()
            if not title:
                return True

            lower_title = title.lower()
            if lower_title in IGNORED_WINDOW_TITLES:
                return True
            if "overlay" in lower_title or "remotecontroler" in lower_title:
                return True

            # Filtrar ventanas UWP 'cloaked' (suspendidas/ocultas en Windows 10/11)
            DWMWA_CLOAKED = 14
            cloaked = wintypes.DWORD(0)
            try:
                dwmapi.DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, ctypes.byref(cloaked), ctypes.sizeof(cloaked))
                if cloaked.value != 0:
                    return True
            except Exception as _exc:

                logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)

            # Filtrar tooltips, barras flotantes y overlays transparentes
            GWL_EXSTYLE = -20
            WS_EX_TOOLWINDOW = 0x00000080
            WS_EX_APPWINDOW = 0x00040000
            WS_EX_TRANSPARENT = 0x00000020
            ex_style = int(_get_window_long(hwnd, GWL_EXSTYLE))
            if (ex_style & WS_EX_TOOLWINDOW) and not (ex_style & WS_EX_APPWINDOW):
                return True
            if ex_style & WS_EX_TRANSPARENT:
                return True

            # Comprobar ventana propietaria (GW_OWNER = 4)
            GW_OWNER = 4
            owner = user32.GetWindow(hwnd, GW_OWNER)
            if bool(owner) and not (ex_style & WS_EX_APPWINDOW):
                return True

            # Comprobar dimensiones mínimas de ventana (> 50x50 px para ignorar elementos ocultos)
            rect = RECT()
            if user32.GetWindowRect(hwnd, ctypes.byref(rect)):
                width = rect.right - rect.left
                height = rect.bottom - rect.top
                if width <= 50 or height <= 50:
                    return True

            pid_dword = wintypes.DWORD()
            user32.GetWindowThreadProcessId(hwnd, ctypes.byref(pid_dword))
            real_pid = int(pid_dword.value)
            if real_pid <= 4 or real_pid == my_pid:
                return True

            name = get_process_name_by_pid(real_pid)
            if not name or name == "Unknown":
                return True

            # Soporte específico para apps UWP (ApplicationFrameHost.exe):
            # resolver el proceso hijo real y conservar el título visible de la ventana
            is_uwp = False
            if name.lower() == "applicationframehost.exe":
                is_uwp = True
                child_pid, child_name = _resolve_uwp_child_process(hwnd, real_pid)
                real_pid = child_pid
                if child_name and child_name.lower() != "applicationframehost.exe":
                    name = child_name
                else:
                    # Usar el título real de la ventana como identificador legible en lugar de ApplicationFrameHost.exe
                    name = title

            if _is_system_or_ignored_process(name):
                return True

            metrics = _safe_read_process_metrics(real_pid)
            is_fg = bool(int(hwnd) == fg_hwnd)

            raw_apps.append({
                "pid": real_pid,
                "name": name,
                "title": title,
                "hwnd": int(hwnd),
                "category": "primary",
                "is_foreground": is_fg,
                "is_uwp": is_uwp,
                "memory_mb": metrics["memory_mb"],
                "cpu_percent": metrics["cpu_percent"],
                "status": metrics["status"],
            })
        except Exception as ex:
            logger.debug("Error procesando ventana %s: %s", hwnd, ex)

        return True

    cb_func = WNDENUMPROC(enum_cb)

    # 1. Enumerar ventanas directamente en el escritorio actual mediante EnumWindows
    try:
        user32.EnumWindows(cb_func, 0)
    except Exception as ex:
        logger.debug("Fallo al enumerar ventanas con EnumWindows: %s", ex)

    # 2. Fallback a EnumDesktopWindows sobre el escritorio interactivo si EnumWindows no halló nada
    if not raw_apps:
        h_desk = None
        should_close_desk = False
        try:
            h_desk = user32.OpenInputDesktop(0, False, 0x0100)
            if h_desk:
                should_close_desk = True
            else:
                h_desk = user32.OpenDesktopW("Default", 0, False, 0x0100)
                if h_desk:
                    should_close_desk = True
                else:
                    h_desk = user32.GetThreadDesktop(kernel32.GetCurrentThreadId())
            if h_desk:
                user32.EnumDesktopWindows(h_desk, cb_func, 0)
        except Exception as ex:
            logger.debug("Fallo al enumerar ventanas con EnumDesktopWindows: %s", ex)
        finally:
            if h_desk and should_close_desk:
                try:
                    user32.CloseDesktop(h_desk)
                except Exception as _exc:

                    logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)

    # Deduplicar estrictamente por nombre de ejecutable (o título real si es UWP)
    # manteniendo la ventana en primer plano o la que tenga el título más descriptivo
    by_key: Dict[str, Dict[str, Any]] = {}
    for app in raw_apps:
        key = app["name"].lower()
        if key not in by_key:
            by_key[key] = app
        else:
            if app.get("is_foreground") or (
                not by_key[key].get("is_foreground")
                and len(app["title"]) > len(by_key[key]["title"])
            ):
                by_key[key] = app

    primary_apps = list(by_key.values())
    primary_apps.sort(key=lambda a: (not a.get("is_foreground", False), a["name"].lower()))
    primary_pids = {int(a["pid"]) for a in primary_apps}
    primary_names = {a["name"].lower() for a in primary_apps}

    background_apps = _collect_background_processes(
        my_pid=my_pid,
        primary_pids=primary_pids,
        primary_names=primary_names,
    )

    return primary_apps + background_apps


def close_running_app(pid: int, force: bool = False) -> Dict[str, Any]:
    """
    Cierra una aplicación activa por su Process ID (PID).
    Protege ante el cierre del propio host, proceso padre, procesos críticos del núcleo
    o procesos pertenecientes a la sesión del sistema (Session 0).
    """
    if not isinstance(pid, int) or pid <= 0 or pid == 4:
        raise AppCloseSecurityError("Operación denegada: Proceso protegido del sistema operativo.")

    current_pid = os.getpid()
    if pid == current_pid:
        raise AppCloseSecurityError("Operación denegada: No es posible cerrar el proceso del propio servidor Host.")

    parent_pid = os.getppid() if hasattr(os, "getppid") else None
    if parent_pid is not None and pid == parent_pid:
        raise AppCloseSecurityError("Operación denegada: No es posible cerrar el proceso padre del servidor Host.")

    proc_name = get_process_name_by_pid(pid)
    if proc_name.lower() in PROTECTED_PROCESS_NAMES:
        raise AppCloseSecurityError(f"Operación denegada: El proceso '{proc_name}' es crítico para el sistema.")

    if sys.platform != "win32":
        return {"pid": pid, "name": proc_name, "closed": True, "force": force}

    WM_CLOSE = 0x0010

    # Comprobar pertenencia de sesión en Windows
    my_sid = wintypes.DWORD()
    proc_sid = wintypes.DWORD()
    if kernel32.ProcessIdToSessionId(current_pid, ctypes.byref(my_sid)):
        if kernel32.ProcessIdToSessionId(pid, ctypes.byref(proc_sid)):
            if proc_sid.value == 0 and my_sid.value != 0:
                raise AppCloseSecurityError("Operación denegada: El proceso pertenece a la sesión de servicios del sistema (Session 0).")
            if proc_sid.value != my_sid.value:
                raise AppCloseSecurityError("Operación denegada: El proceso pertenece a otra sesión de usuario.")

    if not force:
        # 1. Cierre elegante: enviar mensaje WM_CLOSE a todas las ventanas asociadas
        hwnds_to_close: List[int] = []

        def find_windows_cb(hwnd: int, lParam: int) -> bool:
            try:
                w_pid = wintypes.DWORD()
                user32.GetWindowThreadProcessId(hwnd, ctypes.byref(w_pid))
                if int(w_pid.value) == pid:
                    hwnds_to_close.append(int(hwnd))
            except Exception as _exc:

                logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)
            return True

        try:
            user32.EnumWindows(WNDENUMPROC(find_windows_cb), 0)
        except Exception as ex:
            logger.debug("Error buscando ventanas de PID %d: %s", pid, ex)

        for hwnd in hwnds_to_close:
            try:
                user32.PostMessageW(hwnd, WM_CLOSE, 0, 0)
            except Exception as _exc:

                logger.debug("Excepción controlada en process_manager: %s", type(_exc).__name__)

        # Esperar brevemente a que el proceso termine por las buenas
        time.sleep(0.3)

        # Comprobar si aún sigue vivo
        h_proc = kernel32.OpenProcess(0x1000, False, pid)
        if not h_proc:
            return {"pid": pid, "name": proc_name, "closed": True, "force": False}
        kernel32.CloseHandle(h_proc)

        # Enviar taskkill sin /F como segundo intento limpio si tenía ventanas ocultas
        try:
            taskkill_bin = resolve_system_binary("taskkill.exe")
            subprocess.run([taskkill_bin, "/PID", str(pid)], capture_output=True, text=True, timeout=3)
        except Exception as e:
            logger.debug("taskkill suave devolvió: %s", e)

        return {"pid": pid, "name": proc_name, "closed": True, "force": False}

    else:
        # 2. Cierre forzado: TerminateProcess / taskkill /F
        h_proc = kernel32.OpenProcess(0x0001, False, pid)  # PROCESS_TERMINATE = 0x0001
        terminated = False
        if h_proc:
            try:
                res = kernel32.TerminateProcess(h_proc, 1)
                terminated = bool(res)
            finally:
                kernel32.CloseHandle(h_proc)

        if not terminated:
            try:
                taskkill_bin = resolve_system_binary("taskkill.exe")
                res = subprocess.run([taskkill_bin, "/F", "/PID", str(pid)], capture_output=True, text=True, timeout=3)
                stderr_lower = (res.stderr or "").lower()
                if res.returncode != 0 and "no encontrado" not in stderr_lower and "not found" not in stderr_lower:
                    raise AppCloseError(f"Fallo al forzar el cierre del proceso PID {pid}.")
            except AppCloseError:
                raise
            except Exception as e:
                raise AppCloseError("Error interno al terminar el proceso solicitado.") from e

        return {"pid": pid, "name": proc_name, "closed": True, "force": True}
