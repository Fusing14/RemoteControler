"""
Módulo de autodetección y lanzamiento seguro de aplicaciones instaladas en Windows.
Escanea accesos directos (.lnk) en el Menú Inicio de usuario y sistema, además de
aplicaciones de Microsoft Store / UWP (como Spotify, WhatsApp, etc.) mediante Get-StartApps.
Tolera errores de codificación (UnicodeDecodeError), accesos directos rotos
y carpetas sin permisos de lectura sin abortar el escaneo completo.
"""

import hashlib
import json
import logging
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional

from host.core.security.path_security import resolve_system_binary

logger = logging.getLogger("RemoteControler.AppScanner")

# Palabras clave excluidas para filtrar desinstaladores y documentación
EXCLUDED_KEYWORDS = (
    "uninstall",
    "desinstal",
    "remove",
    "help",
    "ayuda",
    "documentation",
    "documentaci",
    "readme",
    "leeme",
    "license",
    "licencia",
    "configur",
    "settings",
    "update",
    "actualiz",
    "installer",
    "setup",
    "repair",
    "reparar",
    "crash",
    "report",
)

SHELL_APPS_PREFIX = "shell:AppsFolder\\"
_SAFE_AUMID_RE = re.compile(r"^[a-zA-Z0-9_.!{}\-\\: ()]+$")
_FORBIDDEN_PATH_CHARS = ("\r", "\n", "\0", "|", ";", "&", "`", "$")


def get_start_menu_directories() -> List[Path]:
    """Retorna las rutas a los directorios del Menú Inicio en Windows."""
    dirs: List[Path] = []
    if sys.platform != "win32":
        return dirs

    appdata = os.environ.get("APPDATA")
    if appdata:
        try:
            user_programs = Path(appdata) / "Microsoft" / "Windows" / "Start Menu" / "Programs"
            if user_programs.exists() and user_programs.is_dir():
                dirs.append(user_programs)
        except OSError as e:
            logger.debug("No se pudo acceder al Menú Inicio de usuario: %s", e)

    progdata = os.environ.get("ProgramData") or os.environ.get("ALLUSERSPROFILE")
    if progdata:
        try:
            sys_programs = Path(progdata) / "Microsoft" / "Windows" / "Start Menu" / "Programs"
            if sys_programs.exists() and sys_programs.is_dir():
                dirs.append(sys_programs)
        except OSError as e:
            logger.debug("No se pudo acceder al Menú Inicio del sistema: %s", e)

    return dirs


def _generate_app_id(target_str: str) -> str:
    """Genera un identificador alfanumérico seguro para la aplicación basado en su ruta o AUMID."""
    norm = str(target_str).strip().lower()
    return hashlib.sha256(norm.encode("utf-8", errors="replace")).hexdigest()[:16]


def is_app_excluded(name: str) -> bool:
    """Determina si el nombre de la aplicación corresponde a un desinstalador o documentación."""
    lower = (name or "").lower()
    for kw in EXCLUDED_KEYWORDS:
        if kw in lower:
            return True
    return False


def is_valid_shell_appsfolder_target(raw_target: str) -> bool:
    """Valida estrictamente un destino UWP/Store con formato shell:AppsFolder\\<AUMID>."""
    trimmed = (raw_target or "").strip()
    if not trimmed.lower().startswith(SHELL_APPS_PREFIX.lower()):
        return False
    aumid = trimmed[len(SHELL_APPS_PREFIX):].strip()
    if not aumid or len(aumid) > 260:
        return False
    if ".." in aumid or aumid.startswith("\\\\") or any(c in aumid for c in _FORBIDDEN_PATH_CHARS):
        return False
    return bool(_SAFE_AUMID_RE.match(aumid))


def scan_uwp_start_apps() -> List[Dict[str, Any]]:
    """
    Descubre aplicaciones UWP / Microsoft Store (como Spotify, WhatsApp, etc.)
    mediante Get-StartApps en PowerShell sin shell=True.
    """
    if sys.platform != "win32":
        return []

    results: List[Dict[str, Any]] = []
    try:
        ps_bin = resolve_system_binary("powershell.exe")
        ps_cmd = (
            "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; "
            "Get-StartApps | Select-Object Name, AppID | ConvertTo-Json -Compress"
        )
        proc = subprocess.run(
            [ps_bin, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", ps_cmd],
            capture_output=True,
            timeout=6,
        )
        if proc.returncode != 0 or not proc.stdout:
            return []

        raw_text = proc.stdout.decode("utf-8", errors="replace").strip()
        if not raw_text:
            return []

        parsed = json.loads(raw_text)
        items = parsed if isinstance(parsed, list) else ([parsed] if isinstance(parsed, dict) else [])

        for entry in items:
            if not isinstance(entry, dict):
                continue
            name = str(entry.get("Name") or "").strip()
            aumid = str(entry.get("AppID") or "").strip()
            if not name or not aumid or is_app_excluded(name):
                continue

            # Ignorar accesos de archivos .msc o URLs arbitrarias en Get-StartApps
            if aumid.lower().endswith(".msc") or aumid.lower().startswith(("http://", "https://")):
                continue

            target_path = f"{SHELL_APPS_PREFIX}{aumid}"
            if not is_valid_shell_appsfolder_target(target_path):
                continue

            results.append({
                "app_id": _generate_app_id(target_path),
                "name": name,
                "target_path": target_path,
                "is_uwp": "!" in aumid,
            })
    except Exception as e:
        logger.debug("No se pudieron escanear aplicaciones UWP con Get-StartApps: %s", e)

    return results


def scan_installed_apps(custom_dirs: Optional[List[Path | str]] = None) -> List[Dict[str, Any]]:
    """
    Escanea las aplicaciones instaladas en el Menú Inicio de Windows y Microsoft Store / UWP.
    Usa os.walk con manejo granular de errores por archivo y subdirectorio para tolerar
    permisos restringidos, accesos directos rotos o nombres con codificación inválida.
    Retorna una lista ordenada de diccionarios:
    [{"app_id": str, "name": str, "target_path": str}]
    """
    search_dirs: List[Path] = []
    if custom_dirs is not None:
        for d in custom_dirs:
            try:
                p = Path(d)
                if p.exists() and p.is_dir():
                    search_dirs.append(p)
            except (OSError, UnicodeError) as e:
                logger.debug("Directorio personalizado omitido (%s): %s", d, e)
    else:
        search_dirs = get_start_menu_directories()

    discovered_apps: Dict[str, Dict[str, Any]] = {}

    def _on_walk_error(err: OSError) -> None:
        logger.debug("Subdirectorio inaccesible durante escaneo de aplicaciones: %s", err)

    # 1. Escanear accesos directos tradicionales (.lnk y .appref-ms) en el Menú Inicio
    for base_dir in search_dirs:
        try:
            for root_str, _dirs, files in os.walk(str(base_dir), onerror=_on_walk_error):
                for fname in files:
                    try:
                        if not isinstance(fname, str):
                            continue
                        lower_fname = fname.lower()
                        if not (lower_fname.endswith(".lnk") or lower_fname.endswith(".appref-ms")):
                            continue

                        item = Path(root_str) / fname
                        name = item.stem.strip()
                        if not name or is_app_excluded(name):
                            continue

                        norm_key = name.lower()
                        if norm_key in discovered_apps:
                            continue

                        try:
                            resolved_str = str(item.resolve(strict=False))
                            if not os.path.isfile(resolved_str):
                                continue
                        except (OSError, RuntimeError, UnicodeError) as e:
                            logger.debug("Acceso directo roto u omitido (%s): %s", item, e)
                            continue

                        app_id = _generate_app_id(resolved_str)
                        discovered_apps[norm_key] = {
                            "app_id": app_id,
                            "name": name,
                            "target_path": resolved_str,
                        }
                    except (PermissionError, OSError, UnicodeDecodeError, UnicodeError) as e:
                        logger.debug("Error procesando entrada '%s': %s", fname, e)
                        continue
        except (PermissionError, OSError, UnicodeDecodeError, UnicodeError) as e:
            logger.warning("Error explorando directorio de inicio %s: %s", base_dir, e)
        except Exception as e:
            logger.warning("Error inesperado explorando directorio de inicio %s: %s", base_dir, e)

    # 2. Complementar con aplicaciones Microsoft Store / UWP (Spotify, WhatsApp, etc.)
    if custom_dirs is None:
        for uwp_app in scan_uwp_start_apps():
            norm_key = uwp_app["name"].lower()
            if norm_key not in discovered_apps:
                discovered_apps[norm_key] = {
                    "app_id": uwp_app["app_id"],
                    "name": uwp_app["name"],
                    "target_path": uwp_app["target_path"],
                }

    # Ordenar alfabéticamente por nombre
    apps_list = sorted(discovered_apps.values(), key=lambda a: a["name"].lower())
    logger.info("Escáner de aplicaciones completado: %d aplicaciones encontradas.", len(apps_list))
    return apps_list


def launch_system_app(target_path: Optional[str] = None, app_id: Optional[str] = None) -> bool:
    """
    Lanza de forma segura una aplicación del sistema (Win32 .lnk/.exe/.appref-ms o UWP shell:AppsFolder\\...).
    Mitiga CWE-78 y CWE-22 rechazando rutas UNC, Path Traversal ('..'), shell=True y metacaracteres.
    """
    resolved_path: Optional[str] = target_path.strip() if isinstance(target_path, str) else target_path

    if not resolved_path and app_id:
        apps = scan_installed_apps()
        clean_id = str(app_id).strip().lower()
        found = next(
            (a for a in apps if a["app_id"].lower() == clean_id or a["name"].lower() == clean_id),
            None,
        )
        if found:
            resolved_path = found["target_path"]

    if not resolved_path:
        raise ValueError("No se especificó una aplicación válida para iniciar.")

    raw_str = str(resolved_path).strip()
    if ".." in raw_str or raw_str.startswith("\\\\") or any(c in raw_str for c in _FORBIDDEN_PATH_CHARS):
        raise ValueError("Ruta de aplicación rechazada por política de seguridad Zero-Trust.")

    # Caso A: Aplicación UWP / Microsoft Store (shell:AppsFolder\<AUMID>)
    if raw_str.lower().startswith(SHELL_APPS_PREFIX.lower()):
        if not is_valid_shell_appsfolder_target(raw_str):
            raise ValueError("Identificador UWP shell:AppsFolder rechazado por política de seguridad Zero-Trust.")
        canonical_shell_target = SHELL_APPS_PREFIX + raw_str[len(SHELL_APPS_PREFIX):].strip()
        if sys.platform == "win32":
            try:
                os.startfile(canonical_shell_target)
                logger.info("Aplicación UWP/Store iniciada exitosamente: %s", canonical_shell_target)
                return True
            except Exception:
                try:
                    explorer_bin = resolve_system_binary("explorer.exe")
                    subprocess.Popen([explorer_bin, canonical_shell_target])
                    logger.info("Aplicación UWP/Store iniciada vía explorer.exe: %s", canonical_shell_target)
                    return True
                except Exception as e:
                    logger.error("Error al iniciar aplicación UWP: %s", e)
                    raise RuntimeError(f"Fallo al ejecutar aplicación UWP: {e}") from e
        else:
            logger.info("Entorno no-Windows; lanzamiento UWP simulado (%s).", canonical_shell_target)
            return True

    # Caso B: Archivo local tradicional (.lnk, .exe, .appref-ms)
    path_obj = Path(raw_str)
    try:
        exists_file = path_obj.exists() and path_obj.is_file()
    except OSError as e:
        raise FileNotFoundError(f"No se pudo acceder a la ruta de aplicación: {resolved_path}") from e

    if not exists_file:
        # Fallback seguro: si target_path quedó obsoleto pero tenemos app_id, reintentar resolverlo del catálogo
        if app_id:
            apps = scan_installed_apps()
            clean_id = str(app_id).strip().lower()
            found = next(
                (a for a in apps if a["app_id"].lower() == clean_id or a["name"].lower() == clean_id),
                None,
            )
            if found:
                if str(found["target_path"]).lower().startswith(SHELL_APPS_PREFIX.lower()):
                    return launch_system_app(target_path=found["target_path"], app_id=None)
                if Path(found["target_path"]).is_file():
                    path_obj = Path(found["target_path"])
                else:
                    raise FileNotFoundError(f"La aplicación solicitada no existe en disco: {resolved_path}")
            else:
                raise FileNotFoundError(f"La aplicación solicitada no existe en disco: {resolved_path}")
        else:
            raise FileNotFoundError(f"La aplicación solicitada no existe en disco: {resolved_path}")

    ext = path_obj.suffix.lower()
    if ext not in (".lnk", ".exe", ".appref-ms"):
        raise ValueError(f"Extensión no permitida para ejecución segura: {ext}")

    if sys.platform == "win32":
        try:
            os.startfile(str(path_obj.resolve()))
            logger.info("Aplicación iniciada exitosamente: %s", path_obj.name)
            return True
        except Exception as e:
            logger.error("Error al iniciar aplicación con os.startfile: %s", e)
            raise RuntimeError(f"Fallo al ejecutar la aplicación: {e}") from e
    else:
        logger.info("Entorno no-Windows; lanzamiento de aplicación simulado (%s).", path_obj.name)
        return True
