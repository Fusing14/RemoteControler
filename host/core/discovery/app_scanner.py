"""
Módulo de autodetección y lanzamiento seguro de aplicaciones instaladas en Windows.
Escanea accesos directos (.lnk) en el Menú Inicio de usuario y sistema,
filtrando utilidades de desinstalación, documentación y componentes auxiliares.
Tolera errores de codificación (UnicodeDecodeError), accesos directos rotos
y carpetas sin permisos de lectura sin abortar el escaneo completo.
"""

import hashlib
import logging
import os
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional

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


def _generate_app_id(target_path: Path) -> str:
    """Genera un identificador alfanumérico seguro para la aplicación basado en su ruta."""
    try:
        path_str = str(target_path.resolve()).lower()
    except (OSError, RuntimeError):
        path_str = str(target_path).lower()
    return hashlib.sha256(path_str.encode("utf-8", errors="replace")).hexdigest()[:16]


def is_app_excluded(name: str) -> bool:
    """Determina si el nombre de la aplicación corresponde a un desinstalador o documentación."""
    lower = (name or "").lower()
    for kw in EXCLUDED_KEYWORDS:
        if kw in lower:
            return True
    return False


def scan_installed_apps(custom_dirs: Optional[List[Path | str]] = None) -> List[Dict[str, Any]]:
    """
    Escanea las aplicaciones instaladas en el Menú Inicio de Windows.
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

    for base_dir in search_dirs:
        try:
            for root_str, _dirs, files in os.walk(str(base_dir), onerror=_on_walk_error):
                for fname in files:
                    try:
                        if not isinstance(fname, str) or not fname.lower().endswith(".lnk"):
                            continue

                        item = Path(root_str) / fname
                        name = item.stem.strip()
                        if not name or is_app_excluded(name):
                            continue

                        norm_key = name.lower()
                        if norm_key in discovered_apps:
                            continue

                        # Verificar que el acceso directo sea legible y no esté roto
                        try:
                            resolved_str = str(item.resolve(strict=False))
                            if not os.path.isfile(resolved_str):
                                continue
                        except (OSError, RuntimeError, UnicodeError) as e:
                            logger.debug("Acceso directo roto u omitido (%s): %s", item, e)
                            continue

                        app_id = _generate_app_id(item)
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

    # Ordenar alfabéticamente por nombre
    apps_list = sorted(discovered_apps.values(), key=lambda a: a["name"].lower())
    logger.info("Escáner de aplicaciones completado: %d aplicaciones encontradas.", len(apps_list))
    return apps_list


def launch_system_app(target_path: Optional[str] = None, app_id: Optional[str] = None) -> bool:
    """
    Lanza de forma segura una aplicación del sistema usando os.startfile.
    Mitiga CWE-78 y CWE-22 rechazando rutas UNC, Path Traversal ('..') y extensiones no autorizadas.
    Si target_path no está disponible pero app_id sí, busca la aplicación instalada por app_id o nombre exacto.
    """
    resolved_path: Optional[str] = target_path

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
    if ".." in raw_str or raw_str.startswith("\\\\") or any(c in raw_str for c in ("\r", "\n", "\0", "|", ";", "&", "`")):
        raise ValueError("Ruta de aplicación rechazada por política de seguridad Zero-Trust.")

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
            if found and Path(found["target_path"]).is_file():
                path_obj = Path(found["target_path"])
            else:
                raise FileNotFoundError(f"La aplicación solicitada no existe en disco: {resolved_path}")
        else:
            raise FileNotFoundError(f"La aplicación solicitada no existe en disco: {resolved_path}")

    ext = path_obj.suffix.lower()
    if ext not in (".lnk", ".exe"):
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
