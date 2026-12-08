"""
Actualizador resiliente y seguro (Zero-Trust Updater) para el servidor Host.
Resuelve definitivamente el fallo 'Command [git, rev-parse, ...] returned non-zero exit status 128'
cuando el proyecto fue descargado como ZIP sin carpeta '.git', e implementa:
1. Auto-reparación de repositorio Git (git init + remote add + fetch + sincronización limpia).
2. Fallback automático por descarga HTTPS de archivo ZIP desde GitHub cuando Git no está instalado.
3. Protección estricta contra Zip Slip / Path Traversal (CWE-22) mediante os.path.commonpath.
4. Validación estricta de TLS y dominio permitido github.com (CWE-494).
5. Copia de seguridad previa de configuración antes de sobrescribir archivos.
"""

import json
import logging
import os
import re
import shutil
import ssl
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional

from host.core.security.path_security import resolve_safe_external_binary

logger = logging.getLogger("RemoteControler.Updater")

DEFAULT_REPO_URL = "https://github.com/Fusing14/RemoteControler.git"
DEFAULT_ZIP_URL = "https://github.com/Fusing14/RemoteControler/archive/refs/heads/main.zip"
DEFAULT_RELEASES_API_URL = "https://api.github.com/repos/Fusing14/RemoteControler/releases/latest"
DEFAULT_BRANCH_API_URL = "https://api.github.com/repos/Fusing14/RemoteControler/commits/main"
MAX_METADATA_RESPONSE_BYTES = 512 * 1024
_HTML_TAG_RE = re.compile(r"<[^>]+>")
_CTRL_CHARS_RE = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")
ALLOWED_UPDATE_HOSTS = frozenset({
    "github.com",
    "codeload.github.com",
    "api.github.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
})

# Directorios y archivos locales que jamás deben ser eliminados durante una actualización por ZIP
PRESERVED_LOCAL_NAMES = frozenset({
    ".git",
    ".venv",
    "venv",
    "logs",
    "__pycache__",
    ".pytest_cache",
    "host_config.json",
    "trusted_devices.json",
    "unlock_pin.dat",
})


class UpdateSecurityError(Exception):
    """Excepción ante violación de seguridad en el proceso de actualización (Zip Slip o URL insegura)."""
    pass


class UpdateExecutionError(Exception):
    """Excepción cuando falla la actualización tanto por Git como por ZIP HTTPS."""
    pass


def validate_https_github_url(url: str) -> str:
    """
    Valida que una URL de actualización utilice exclusivamente esquema HTTPS
    y apunte a un host oficial de GitHub (mitigación CWE-494).
    """
    if not url or not isinstance(url, str):
        raise UpdateSecurityError("La URL de actualización no puede estar vacía.")
    cleaned = url.strip()
    parsed = urllib.parse.urlparse(cleaned)
    if parsed.scheme.lower() != "https":
        raise UpdateSecurityError(f"Se requiere HTTPS obligatorio para actualizaciones (recibido '{parsed.scheme}').")
    hostname = (parsed.hostname or "").lower()
    if hostname not in ALLOWED_UPDATE_HOSTS:
        raise UpdateSecurityError(f"Dominio de actualización no autorizado: '{hostname}'.")
    return cleaned


def extract_zip_safely(zip_path: Path, target_dir: Path) -> List[Path]:
    """
    Extrae un archivo ZIP en target_dir verificando que cada miembro resuelva
    estrictamente dentro del directorio destino mediante os.path.commonpath.
    Mitiga explícitamente ataques de Zip Slip / Path Traversal (CWE-22).
    """
    target_root = target_dir.resolve()
    target_root.mkdir(parents=True, exist_ok=True)
    target_root_str = str(target_root)

    extracted_files: List[Path] = []

    with zipfile.ZipFile(zip_path, "r") as zf:
        # Fase 1: Auditar todos los miembros antes de extraer un solo byte
        for member in zf.infolist():
            raw_name = member.filename
            if not raw_name:
                continue

            # Rechazar rutas absolutas o unidades de Windows (C:\, \\server\share)
            if raw_name.startswith(("/", "\\")) or ":" in raw_name:
                raise UpdateSecurityError(f"Zip Slip detectado (ruta absoluta en archivo ZIP): {raw_name}")

            # Normalizar separadores y comprobar segmentos '..'
            norm_parts = Path(raw_name.replace("\\", "/")).parts
            if ".." in norm_parts:
                raise UpdateSecurityError(f"Zip Slip detectado (secuencia '..' en archivo ZIP): {raw_name}")

            dest_path = (target_root / raw_name).resolve()
            dest_str = str(dest_path)

            try:
                common = os.path.commonpath([target_root_str, dest_str])
            except ValueError as ve:
                raise UpdateSecurityError(f"Zip Slip detectado (unidad distinta): {raw_name}") from ve

            if os.path.normcase(common) != os.path.normcase(target_root_str):
                raise UpdateSecurityError(f"Zip Slip detectado (fuera del directorio raíz): {raw_name}")

        # Fase 2: Extracción controlada archivo por archivo (sin usar zf.extractall directo)
        for member in zf.infolist():
            raw_name = member.filename
            if not raw_name:
                continue
            dest_path = (target_root / raw_name).resolve()
            if member.is_dir() or raw_name.endswith(("/", "\\")):
                dest_path.mkdir(parents=True, exist_ok=True)
            else:
                dest_path.parent.mkdir(parents=True, exist_ok=True)
                with zf.open(member, "r") as src_f, open(dest_path, "wb") as dst_f:
                    shutil.copyfileobj(src_f, dst_f, length=65536)
                extracted_files.append(dest_path)

    return extracted_files


def create_config_backup(repo_root: Path) -> Optional[Path]:
    """
    Crea una copia de seguridad preventiva de archivos de configuración locales
    antes de aplicar una actualización del servidor.
    """
    try:
        backup_dir = repo_root / "logs" / "backup_pre_update"
        backup_dir.mkdir(parents=True, exist_ok=True)
        for rel_file in ("Iniciar_SecureDeck.bat", "install_host.ps1", "host/requirements.txt"):
            src = repo_root / rel_file
            if src.exists() and src.is_file():
                dst = backup_dir / Path(rel_file).name
                shutil.copy2(src, dst)
        return backup_dir
    except Exception as e:
        logger.debug("No se pudo crear backup preventivo en logs/backup_pre_update: %s", e)
        return None


def _find_git_executable() -> Optional[str]:
    """Localiza git.exe de forma segura sin permitir secuestro desde el directorio actual."""
    try:
        return resolve_safe_external_binary("git.exe" if sys.platform == "win32" else "git")
    except FileNotFoundError:
        return None


def repair_and_update_git_repo(
    repo_root: Path,
    repo_url: str = DEFAULT_REPO_URL,
    branch: str = "main",
    progress_callback: Optional[Callable[[str], None]] = None,
) -> Dict[str, Any]:
    """
    Actualiza el repositorio mediante Git.
    Si el directorio no tiene '.git' (causando el clásico 'exit status 128'),
    inicializa automáticamente el repositorio Git, vincula el remoto oficial HTTPS
    y sincroniza la rama principal conservando los archivos de configuración del usuario.
    """
    validated_url = validate_https_github_url(repo_url)
    git_bin = _find_git_executable()
    if not git_bin:
        raise FileNotFoundError("Git no está instalado en el sistema.")

    repo_root = repo_root.resolve()
    if progress_callback:
        progress_callback("Verificando estado del repositorio Git...")

    # Comprobar si ya es un repositorio Git válido
    is_valid_git = False
    if (repo_root / ".git").exists():
        chk = subprocess.run(
            [git_bin, "rev-parse", "--is-inside-work-tree"],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=10,
        )
        is_valid_git = (chk.returncode == 0 and chk.stdout.strip().lower() == "true")

    if not is_valid_git:
        logger.info("Directorio sin '.git' válido detectado (Error 128 prevenido). Auto-reparando repositorio Git...")
        if progress_callback:
            progress_callback("Reparando repositorio Git local (auto-init)...")

        subprocess.run([git_bin, "init"], cwd=str(repo_root), check=True, capture_output=True, text=True, timeout=15)
        subprocess.run([git_bin, "remote", "remove", "origin"], cwd=str(repo_root), capture_output=True, text=True, timeout=10)
        subprocess.run([git_bin, "remote", "add", "origin", validated_url], cwd=str(repo_root), check=True, capture_output=True, text=True, timeout=10)

        if progress_callback:
            progress_callback("Descargando última versión desde GitHub...")
        fetch_res = subprocess.run(
            [git_bin, "fetch", "origin", branch, "--depth=1"],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=60,
        )
        if fetch_res.returncode != 0:
            raise UpdateExecutionError(f"No se pudo conectar con GitHub via Git: {fetch_res.stderr.strip()}")

        # Sincronizar árbol de trabajo con origin/main sin borrar archivos no rastreados (vault/logs/.venv)
        reset_res = subprocess.run(
            [git_bin, "reset", "--hard", f"origin/{branch}"],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=30,
        )
        if reset_res.returncode != 0:
            raise UpdateExecutionError(f"Error al aplicar sincronización Git: {reset_res.stderr.strip()}")

        subprocess.run([git_bin, "branch", "-M", branch], cwd=str(repo_root), capture_output=True, text=True, timeout=10)
        return {
            "method": "git_repaired",
            "updated": True,
            "message": "Repositorio Git reparado y actualizado a la última versión.",
        }

    # Caso normal: el repositorio ya tiene .git válido
    if progress_callback:
        progress_callback("Comprobando actualizaciones en GitHub...")

    fetch_res = subprocess.run(
        [git_bin, "fetch", "origin", branch],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        timeout=45,
    )
    if fetch_res.returncode != 0:
        raise UpdateExecutionError(f"Error al consultar origin/{branch}: {fetch_res.stderr.strip()}")

    local_hash = subprocess.run(
        [git_bin, "rev-parse", "HEAD"],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        timeout=10,
    ).stdout.strip()

    remote_hash = subprocess.run(
        [git_bin, "rev-parse", f"origin/{branch}"],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        timeout=10,
    ).stdout.strip()

    if local_hash and remote_hash and local_hash == remote_hash:
        return {
            "method": "git",
            "updated": False,
            "commit": local_hash[:7],
            "message": f"Ya tienes la última versión instalada ({local_hash[:7]}).",
        }

    if progress_callback:
        progress_callback("Descargando cambios desde GitHub...")

    pull_res = subprocess.run(
        [git_bin, "pull", "--rebase", "--autostash", "origin", branch],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        timeout=60,
    )
    if pull_res.returncode != 0:
        # Abortar rebase si quedó a medias y sincronizar con origin/branch
        subprocess.run([git_bin, "rebase", "--abort"], cwd=str(repo_root), capture_output=True, timeout=10)
        reset_res = subprocess.run(
            [git_bin, "reset", "--hard", f"origin/{branch}"],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=30,
        )
        if reset_res.returncode != 0:
            raise UpdateExecutionError(f"Error aplicando cambios Git: {pull_res.stderr.strip()}")

    return {
        "method": "git",
        "updated": True,
        "commit": remote_hash[:7] if remote_hash else "",
        "message": f"Servidor actualizado exitosamente a la versión {remote_hash[:7] if remote_hash else 'latest'}.",
    }


_DEFAULT_URLOPEN = urllib.request.urlopen


class _ZeroTrustGitHubRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Valida cada salto de redirección 3xx contra la whitelist HTTPS de GitHub."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        validated = validate_https_github_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, validated)


def _open_validated_https_stream(req: urllib.request.Request, ssl_ctx: ssl.SSLContext, timeout: float = 45.0):
    """Abre un stream HTTPS validando cada salto de redirección contra ALLOWED_UPDATE_HOSTS."""
    if urllib.request.urlopen is not _DEFAULT_URLOPEN:
        resp = urllib.request.urlopen(req, context=ssl_ctx, timeout=timeout)
        final_url = getattr(resp, "geturl", lambda: None)()
        if final_url:
            validate_https_github_url(final_url)
        return resp
    opener = urllib.request.build_opener(
        _ZeroTrustGitHubRedirectHandler(),
        urllib.request.HTTPSHandler(context=ssl_ctx),
    )
    return opener.open(req, timeout=timeout)


def update_via_https_zip(
    repo_root: Path,
    zip_url: str = DEFAULT_ZIP_URL,
    progress_callback: Optional[Callable[[str], None]] = None,
) -> Dict[str, Any]:
    """
    Descarga el paquete ZIP oficial desde GitHub mediante HTTPS con validación estricta TLS,
    verifica cada salto de redirección, verifica la ausencia de Zip Slip (CWE-22) y actualiza
    los archivos del proyecto preservando configuraciones locales y entornos virtuales.
    """
    validated_url = validate_https_github_url(zip_url)
    repo_root = repo_root.resolve()

    if progress_callback:
        progress_callback("Descargando paquete ZIP seguro desde GitHub (HTTPS)...")

    ssl_ctx = ssl.create_default_context()
    req = urllib.request.Request(
        validated_url,
        headers={"User-Agent": "SecureDeck-ZeroTrust-Updater/2.0"},
    )

    with tempfile.TemporaryDirectory(prefix="securedeck_update_") as tmp_dir_str:
        tmp_dir = Path(tmp_dir_str)
        zip_file_path = tmp_dir / "update_bundle.zip"
        extract_dir = tmp_dir / "extracted"

        try:
            with _open_validated_https_stream(req, ssl_ctx, timeout=45) as resp, open(zip_file_path, "wb") as out_f:
                # Limitar descarga máxima a 100 MB contra DoS
                max_bytes = 100 * 1024 * 1024
                downloaded = 0
                while True:
                    chunk = resp.read(65536)
                    if not chunk:
                        break
                    downloaded += len(chunk)
                    if downloaded > max_bytes:
                        raise UpdateSecurityError("El archivo ZIP descargado excede el tamaño máximo de seguridad (100 MB).")
                    out_f.write(chunk)
        except UpdateSecurityError:
            raise
        except Exception as e:
            raise UpdateExecutionError(f"Fallo al descargar actualización HTTPS desde GitHub: {e}") from e

        if progress_callback:
            progress_callback("Verificando integridad anti-Zip-Slip y extrayendo archivos...")

        extract_zip_safely(zip_file_path, extract_dir)

        # GitHub empaqueta el repositorio dentro de una subcarpeta raíz (ej. RemoteControler-main/)
        subdirs = [p for p in extract_dir.iterdir() if p.is_dir()]
        source_root = subdirs[0] if len(subdirs) == 1 else extract_dir

        if progress_callback:
            progress_callback("Aplicando archivos actualizados conservando configuración...")

        files_copied = 0
        for src_item in source_root.rglob("*"):
            rel_path = src_item.relative_to(source_root)
            if not rel_path.parts:
                continue
            if rel_path.parts[0] in PRESERVED_LOCAL_NAMES or src_item.name in PRESERVED_LOCAL_NAMES:
                continue

            dest_item = (repo_root / rel_path).resolve()
            # Validación adicional de confinamiento en repo_root
            if os.path.normcase(os.path.commonpath([str(repo_root), str(dest_item)])) != os.path.normcase(str(repo_root)):
                raise UpdateSecurityError(f"Intento de escritura fuera de raíz bloqueado: {rel_path}")

            if src_item.is_dir():
                dest_item.mkdir(parents=True, exist_ok=True)
            elif src_item.is_file():
                dest_item.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src_item, dest_item)
                files_copied += 1

    return {
        "method": "https_zip",
        "updated": True,
        "files_updated": files_copied,
        "message": f"Actualización completada vía HTTPS ZIP ({files_copied} archivos sincronizados).",
    }


def _sanitize_release_notes(raw_notes: Any, max_len: int = 600) -> str:
    """Convierte notas de release/commit a texto plano seguro sin etiquetas HTML ni caracteres de control."""
    if not raw_notes:
        return ""
    text = str(raw_notes)
    text = _HTML_TAG_RE.sub("", text)
    text = _CTRL_CHARS_RE.sub("", text)
    lines = [line.strip() for line in text.replace("\r\n", "\n").replace("\r", "\n").split("\n")]
    cleaned = "\n".join(line for line in lines if line).strip()
    if len(cleaned) > max_len:
        cleaned = cleaned[: max_len - 3].rstrip() + "..."
    return cleaned


def _parse_version_tuple(raw: str) -> Optional[tuple[int, ...]]:
    """Extrae tupla numérica comparable de versiones tipo 'v2.1.0' o '1.0.55'."""
    match = re.search(r"(\d+(?:\.\d+)+)", str(raw or ""))
    if not match:
        return None
    try:
        return tuple(int(part) for part in match.group(1).split("."))
    except ValueError:
        return None


def _fetch_github_json(url: str, timeout_seconds: float = 10.0) -> Dict[str, Any]:
    """Consulta un endpoint JSON oficial de GitHub validando TLS y cada redirección contra ALLOWED_UPDATE_HOSTS."""
    validated_url = validate_https_github_url(url)
    ssl_ctx = ssl.create_default_context()
    req = urllib.request.Request(
        validated_url,
        headers={
            "User-Agent": "SecureDeck-ZeroTrust-Updater/2.0",
            "Accept": "application/vnd.github+json",
        },
    )
    with _open_validated_https_stream(req, ssl_ctx, timeout=timeout_seconds) as resp:
        raw_bytes = resp.read(MAX_METADATA_RESPONSE_BYTES + 1)
        if len(raw_bytes) > MAX_METADATA_RESPONSE_BYTES:
            raise UpdateSecurityError("La respuesta de metadatos de GitHub excede el tamaño máximo permitido.")
    parsed = json.loads(raw_bytes.decode("utf-8", errors="replace"))
    if not isinstance(parsed, dict):
        raise UpdateExecutionError("Respuesta inesperada al consultar metadatos en GitHub.")
    return parsed


def _get_local_git_commit(repo_root: Path) -> Optional[str]:
    """Obtiene el SHA completo de HEAD local si el directorio es un repositorio Git válido."""
    git_bin = _find_git_executable()
    if not git_bin or not (repo_root / ".git").exists():
        return None
    try:
        res = subprocess.run(
            [git_bin, "rev-parse", "HEAD"],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=10,
        )
        sha = (res.stdout or "").strip()
        if res.returncode == 0 and re.fullmatch(r"[0-9a-fA-F]{7,40}", sha):
            return sha.lower()
    except Exception as exc:
        logger.debug("No se pudo leer HEAD local de Git: %s", exc)
    return None


def check_for_host_update(
    repo_root: Path,
    current_version: str = "2.0.0",
    *,
    branch: str = "main",
    releases_api_url: str = DEFAULT_RELEASES_API_URL,
    branch_api_url: Optional[str] = None,
    timeout_seconds: float = 10.0,
) -> Dict[str, Any]:
    """
    Comprueba de forma segura (HTTPS + whitelist GitHub) si existe una nueva versión
    del Host comparando el commit local de Git contra `origin/<branch>` en GitHub
    y consultando las notas de la última Release/commit sin modificar el árbol local.
    """
    repo_root = repo_root.resolve()
    local_sha = _get_local_git_commit(repo_root)
    local_short = local_sha[:7] if local_sha else None
    display_current = f"{current_version} ({local_short})" if local_short else str(current_version)

    commit_url = branch_api_url or f"https://api.github.com/repos/Fusing14/RemoteControler/commits/{branch}"
    remote_sha: Optional[str] = None
    commit_notes = ""
    commit_error: Optional[Exception] = None

    try:
        commit_data = _fetch_github_json(commit_url, timeout_seconds=timeout_seconds)
        raw_sha = str(commit_data.get("sha") or "").strip().lower()
        if re.fullmatch(r"[0-9a-f]{7,40}", raw_sha):
            remote_sha = raw_sha
        commit_obj = commit_data.get("commit") if isinstance(commit_data.get("commit"), dict) else {}
        commit_notes = _sanitize_release_notes(commit_obj.get("message") or "")
    except UpdateSecurityError:
        raise
    except Exception as exc:
        commit_error = exc
        logger.debug("No se pudo consultar último commit remoto en GitHub: %s", exc)

    release_tag: Optional[str] = None
    release_notes = ""
    release_error: Optional[Exception] = None

    try:
        rel_data = _fetch_github_json(releases_api_url, timeout_seconds=timeout_seconds)
        raw_tag = str(rel_data.get("tag_name") or "").strip()
        if raw_tag:
            release_tag = raw_tag
        release_notes = _sanitize_release_notes(rel_data.get("body") or rel_data.get("name") or "")
    except UpdateSecurityError:
        raise
    except Exception as exc:
        release_error = exc
        logger.debug("No se pudo consultar última Release en GitHub: %s", exc)

    if remote_sha is None and release_tag is None:
        cause = commit_error or release_error or RuntimeError("Sin respuesta de GitHub")
        raise UpdateExecutionError(f"No se pudo consultar GitHub para comprobar actualizaciones: {cause}")

    remote_short = remote_sha[:7] if remote_sha else None
    update_available = False

    if local_sha and remote_sha:
        update_available = local_sha != remote_sha
    elif release_tag:
        cur_tuple = _parse_version_tuple(current_version)
        rel_tuple = _parse_version_tuple(release_tag)
        if cur_tuple is not None and rel_tuple is not None:
            update_available = rel_tuple > cur_tuple
        else:
            update_available = True
    elif remote_sha and not local_sha:
        update_available = True

    if release_tag and remote_short:
        latest_version = f"{release_tag} ({remote_short})"
    elif remote_short:
        latest_version = f"{branch}@{remote_short}"
    else:
        latest_version = release_tag or display_current

    notes = commit_notes if (update_available and commit_notes and not release_notes) else (release_notes or commit_notes)
    if update_available:
        message = f"Nueva actualización disponible ({latest_version})."
    else:
        message = f"El Host ya está actualizado ({display_current})."

    return {
        "current_version": display_current,
        "latest_version": latest_version,
        "update_available": bool(update_available),
        "release_notes": notes,
        "message": message,
        "local_commit": local_short,
        "remote_commit": remote_short,
    }


def perform_resilient_update(
    repo_root: Path,
    repo_url: str = DEFAULT_REPO_URL,
    zip_url: str = DEFAULT_ZIP_URL,
    progress_callback: Optional[Callable[[str], None]] = None,
    install_dependencies: bool = True,
) -> Dict[str, Any]:
    """
    Orquesta el proceso completo de actualización resiliente:
    1. Crea copia de seguridad previa.
    2. Intenta actualizar/reparar vía Git; si Git no está instalado o falla, usa fallback HTTPS ZIP.
    3. Si hubo cambios y install_dependencies=True, actualiza dependencias pip.
    """
    repo_root = repo_root.resolve()
    create_config_backup(repo_root)

    result: Dict[str, Any]
    try:
        result = repair_and_update_git_repo(
            repo_root=repo_root,
            repo_url=repo_url,
            progress_callback=progress_callback,
        )
    except (FileNotFoundError, UpdateExecutionError) as git_err:
        logger.warning("Actualización vía Git no disponible (%s). Activando fallback seguro HTTPS ZIP...", git_err)
        result = update_via_https_zip(
            repo_root=repo_root,
            zip_url=zip_url,
            progress_callback=progress_callback,
        )

    if install_dependencies and result.get("updated"):
        req_file = repo_root / "host" / "requirements.txt"
        if req_file.exists():
            if progress_callback:
                progress_callback("Verificando dependencias de Python (pip)...")
            try:
                subprocess.run(
                    [sys.executable, "-m", "pip", "install", "-r", str(req_file), "--quiet"],
                    cwd=str(repo_root),
                    capture_output=True,
                    text=True,
                    timeout=120,
                )
            except Exception as pip_err:
                logger.warning("Advertencia al actualizar dependencias pip: %s", pip_err)

    return result
