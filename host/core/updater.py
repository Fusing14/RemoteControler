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

import hashlib
import hmac
import json
import logging
import os
import re
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import time
import urllib.error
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


class UpdateDirtyTreeError(UpdateExecutionError):
    """El repositorio Git local tiene cambios sin commitear que impiden un fast-forward seguro."""
    pass


class UpdateNetworkError(UpdateExecutionError):
    """Error de red, DNS o timeout al conectar con GitHub."""
    pass


class UpdateRateLimitError(UpdateExecutionError):
    """Límite de peticiones de la API de GitHub excedido temporalmente."""
    pass


class UpdatePermissionError(UpdateExecutionError):
    """Permisos insuficientes o archivo bloqueado en disco durante la actualización."""
    pass


def _windows_no_window_flags() -> int:
    """Evita parpadeos de consolas cmd/git/pip en segundo plano en Windows."""
    if sys.platform == "win32":
        return int(getattr(subprocess, "CREATE_NO_WINDOW", 0))
    return 0


def _git_subprocess_env() -> Dict[str, str]:
    """Desactiva prompts interactivos de credenciales para impedir bloqueos en segundo plano."""
    env = os.environ.copy()
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GCM_INTERACTIVE"] = "never"
    return env


def _resolve_requirements_file(repo_root: Path) -> Optional[Path]:
    """Localiza el archivo real de dependencias Python (`requirements.txt` en raíz o `host/`)."""
    for candidate in (repo_root / "requirements.txt", repo_root / "host" / "requirements.txt"):
        if candidate.is_file():
            return candidate
    return None


def detect_update_mode(repo_root: Path) -> str:
    """Determina el modo real de actualización del Host: 'exe', 'git' o 'archive'."""
    if bool(getattr(sys, "frozen", False)):
        return "exe"
    resolved = repo_root.resolve()
    if (resolved / ".git").exists() and _find_git_executable() is not None:
        return "git"
    return "archive"


def build_host_restart_command(repo_root: Path, argv: Optional[List[str]] = None) -> List[str]:
    """
    Construye una lista segura de argumentos (sin `shell=True`) para relanzar el Host
    conservando los flags CLI originales sin fallar con `ModuleNotFoundError: host`.
    """
    args = list(sys.argv[1:] if argv is None else argv)
    if bool(getattr(sys, "frozen", False)):
        return [sys.executable] + args
    return [sys.executable, "-m", "host.main"] + args


def _translate_git_error(stderr_text: str, action: str) -> UpdateExecutionError:
    """Convierte errores crípticos de git en mensajes claros y accionables en español."""
    raw = (stderr_text or "").strip()
    low = raw.lower()
    if any(tok in low for tok in ("could not resolve host", "unable to access", "failed to connect", "timed out", "connection reset")):
        return UpdateNetworkError(
            f"No se pudo conectar con GitHub al {action}. Comprueba tu conexión a Internet y vuelve a intentarlo."
        )
    if any(tok in low for tok in ("permission denied", "access is denied", "unable to unlink", "could not lock")):
        return UpdatePermissionError(
            f"Permisos insuficientes o archivo bloqueado al {action}. Cierra otros procesos que usen la carpeta o ejecuta como Administrador."
        )
    if "not possible to fast-forward" in low or "divergent branches" in low:
        return UpdateDirtyTreeError(
            "La rama local diverge de origin/main. Sincroniza o respalda tus commits locales antes de actualizar automáticamente."
        )
    if "rate limit" in low or "429" in low:
        return UpdateRateLimitError(
            "GitHub limitó temporalmente las peticiones desde tu IP. Espera unos minutos y reintenta."
        )
    detail = raw.splitlines()[0][:200] if raw else "Error desconocido de Git."
    return UpdateExecutionError(f"Error al {action}: {detail}")


def _translate_http_error(exc: Exception, context: str) -> UpdateExecutionError:
    """Convierte errores HTTP/urllib/socket en mensajes claros y accionables."""
    if isinstance(exc, UpdateSecurityError):
        raise exc
    if isinstance(exc, urllib.error.HTTPError):
        headers = exc.headers or {}
        remaining = str(headers.get("X-RateLimit-Remaining", "")).strip()
        if exc.code == 429 or (exc.code == 403 and (remaining == "0" or "rate limit" in str(exc).lower())):
            reset_raw = str(headers.get("X-RateLimit-Reset", "")).strip()
            extra = ""
            if reset_raw.isdigit():
                mins = max(1, int((int(reset_raw) - time.time() + 59) // 60))
                extra = f" Inténtalo de nuevo en ~{mins} min."
            return UpdateRateLimitError(
                f"Límite de peticiones de la API de GitHub alcanzado al {context}.{extra}"
            )
        if exc.code == 404:
            return UpdateExecutionError(f"Recurso de actualización no encontrado en GitHub (HTTP 404) al {context}.")
        return UpdateExecutionError(f"GitHub devolvió HTTP {exc.code} al {context}. Inténtalo más tarde.")
    if isinstance(exc, (urllib.error.URLError, TimeoutError, socket.timeout, socket.gaierror)):
        return UpdateNetworkError(
            f"Sin conexión con GitHub al {context}. Verifica tu red o firewall y vuelve a intentarlo."
        )
    if isinstance(exc, PermissionError):
        return UpdatePermissionError(
            f"Permisos insuficientes o archivo bloqueado al {context}. Ejecuta SecureDeck como Administrador si está en una carpeta protegida."
        )
    return UpdateExecutionError(f"Fallo al {context}: {exc}")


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
        for rel_file in ("Iniciar_SecureDeck.bat", "install_host.ps1", "requirements.txt", "host/requirements.txt"):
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
    git_env = _git_subprocess_env()
    win_flags = _windows_no_window_flags()
    is_valid_git = False
    if (repo_root / ".git").exists():
        chk = subprocess.run(
            [git_bin, "rev-parse", "--is-inside-work-tree"],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=10,
            env=git_env,
            creationflags=win_flags,
        )
        is_valid_git = (chk.returncode == 0 and chk.stdout.strip().lower() == "true")

    if not is_valid_git:
        logger.info("Directorio sin '.git' válido detectado (Error 128 prevenido). Auto-reparando repositorio Git...")
        if progress_callback:
            progress_callback("Reparando repositorio Git local (auto-init)...")

        subprocess.run([git_bin, "init"], cwd=str(repo_root), check=True, capture_output=True, text=True, timeout=15, env=git_env, creationflags=win_flags)
        subprocess.run([git_bin, "remote", "remove", "origin"], cwd=str(repo_root), capture_output=True, text=True, timeout=10, env=git_env, creationflags=win_flags)
        subprocess.run([git_bin, "remote", "add", "origin", validated_url], cwd=str(repo_root), check=True, capture_output=True, text=True, timeout=10, env=git_env, creationflags=win_flags)

        if progress_callback:
            progress_callback("Descargando última versión desde GitHub...")
        try:
            fetch_res = subprocess.run(
                [git_bin, "fetch", "origin", branch, "--depth=1"],
                cwd=str(repo_root),
                capture_output=True,
                text=True,
                timeout=60,
                env=git_env,
                creationflags=win_flags,
            )
        except subprocess.TimeoutExpired as exc:
            raise UpdateNetworkError("Tiempo de espera agotado al descargar la actualización desde GitHub.") from exc
        if fetch_res.returncode != 0:
            raise _translate_git_error(fetch_res.stderr, "descargar desde GitHub")

        # Sincronizar árbol de trabajo con origin/main sin borrar archivos no rastreados (vault/logs/.venv)
        reset_res = subprocess.run(
            [git_bin, "reset", "--hard", f"origin/{branch}"],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=30,
            env=git_env,
            creationflags=win_flags,
        )
        if reset_res.returncode != 0:
            raise _translate_git_error(reset_res.stderr, "aplicar sincronización Git")

        subprocess.run([git_bin, "branch", "-M", branch], cwd=str(repo_root), capture_output=True, text=True, timeout=10, env=git_env, creationflags=win_flags)
        return {
            "method": "git_repaired",
            "update_mode": "git",
            "updated": True,
            "message": "Repositorio Git reparado y actualizado a la última versión.",
        }

    # Caso normal: el repositorio ya tiene .git válido
    # 1. Verificar que el árbol de trabajo esté limpio de cambios trackeados sin commitear
    status_res = subprocess.run(
        [git_bin, "status", "--porcelain", "--untracked-files=no"],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        timeout=10,
        env=git_env,
        creationflags=win_flags,
    )
    dirty_lines = [line.strip() for line in (status_res.stdout or "").splitlines() if line.strip()]
    if dirty_lines:
        sample = ", ".join(dirty_lines[:3])
        extra = f" (+{len(dirty_lines) - 3} más)" if len(dirty_lines) > 3 else ""
        raise UpdateDirtyTreeError(
            f"Hay cambios locales sin guardar en el repositorio ({sample}{extra}). "
            "Haz commit o ejecuta 'git stash' antes de actualizar para no perder tus cambios."
        )

    # 2. Validar que el remoto origin sea HTTPS GitHub oficial
    origin_url_res = subprocess.run(
        [git_bin, "remote", "get-url", "origin"],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        timeout=10,
        env=git_env,
        creationflags=win_flags,
    )
    origin_url = (origin_url_res.stdout or "").strip()
    if origin_url:
        validate_https_github_url(origin_url)

    if progress_callback:
        progress_callback("Comprobando actualizaciones en GitHub...")

    try:
        fetch_res = subprocess.run(
            [git_bin, "fetch", "origin", branch],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=45,
            env=git_env,
            creationflags=win_flags,
        )
    except subprocess.TimeoutExpired as exc:
        raise UpdateNetworkError("Tiempo de espera agotado al consultar actualizaciones en GitHub.") from exc
    if fetch_res.returncode != 0:
        raise _translate_git_error(fetch_res.stderr, f"consultar origin/{branch}")

    local_hash = subprocess.run(
        [git_bin, "rev-parse", "HEAD"],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        timeout=10,
        env=git_env,
        creationflags=win_flags,
    ).stdout.strip()

    remote_hash = subprocess.run(
        [git_bin, "rev-parse", f"origin/{branch}"],
        cwd=str(repo_root),
        capture_output=True,
        text=True,
        timeout=10,
        env=git_env,
        creationflags=win_flags,
    ).stdout.strip()

    if local_hash and remote_hash and local_hash == remote_hash:
        return {
            "method": "git",
            "update_mode": "git",
            "updated": False,
            "commit": local_hash[:7],
            "message": f"Ya tienes la última versión instalada ({local_hash[:7]}).",
        }

    if progress_callback:
        progress_callback("Aplicando actualización rápida (git pull --ff-only)...")

    try:
        pull_res = subprocess.run(
            [git_bin, "pull", "--ff-only", "origin", branch],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=60,
            env=git_env,
            creationflags=win_flags,
        )
    except subprocess.TimeoutExpired as exc:
        raise UpdateNetworkError("Tiempo de espera agotado al descargar los cambios desde GitHub.") from exc
    if pull_res.returncode != 0:
        raise _translate_git_error(pull_res.stderr, "aplicar git pull --ff-only")

    return {
        "method": "git",
        "update_mode": "git",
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
            raise _translate_http_error(e, "descargar el paquete ZIP desde GitHub") from e

        if progress_callback:
            progress_callback("Verificando integridad anti-Zip-Slip y extrayendo archivos...")

        extract_zip_safely(zip_file_path, extract_dir)

        # GitHub empaqueta el repositorio dentro de una subcarpeta raíz (ej. RemoteControler-main/)
        subdirs = [p for p in extract_dir.iterdir() if p.is_dir()]
        source_root = subdirs[0] if len(subdirs) == 1 else extract_dir

        if progress_callback:
            progress_callback("Aplicando archivos actualizados conservando configuración...")

        files_copied = 0
        try:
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
        except PermissionError as perm_err:
            raise UpdatePermissionError(
                "No se pudieron sobrescribir los archivos por falta de permisos o bloqueo en Windows. "
                "Ejecuta el Host como Administrador o cierra procesos bloqueando la carpeta."
            ) from perm_err

    return {
        "method": "https_zip",
        "update_mode": "archive",
        "updated": True,
        "files_updated": files_copied,
        "message": f"Actualización completada vía HTTPS ZIP ({files_copied} archivos sincronizados).",
    }


def apply_frozen_exe_update(
    target_exe: Path,
    download_url: str,
    expected_sha256: str,
    timeout_seconds: float = 60.0,
) -> Dict[str, Any]:
    """
    Descarga y verifica un ejecutable `.exe` oficial mediante SHA-256 en tiempo constante
    y realiza reemplazo atómico compatible con archivos en ejecución en Windows
    (renombrando el binario en uso a `.old` y sustituyéndolo con `os.replace`).
    """
    validated_url = validate_https_github_url(download_url)
    clean_hash = (expected_sha256 or "").strip().lower()
    if not re.fullmatch(r"[0-9a-f]{64}", clean_hash):
        raise UpdateSecurityError("Huella SHA-256 esperada inválida para el ejecutable de actualización.")

    target_exe = target_exe.resolve()
    staged_exe = target_exe.with_name(f"{target_exe.name}.new")
    backup_exe = target_exe.with_name(f"{target_exe.name}.old")
    ssl_ctx = ssl.create_default_context()
    req = urllib.request.Request(
        validated_url,
        headers={"User-Agent": "SecureDeck-ZeroTrust-Updater/2.0"},
    )

    hasher = hashlib.sha256()
    max_bytes = 250 * 1024 * 1024
    downloaded = 0
    try:
        with _open_validated_https_stream(req, ssl_ctx, timeout=timeout_seconds) as resp, open(staged_exe, "wb") as out_f:
            while True:
                chunk = resp.read(65536)
                if not chunk:
                    break
                downloaded += len(chunk)
                if downloaded > max_bytes:
                    raise UpdateSecurityError("El ejecutable descargado excede el tamaño máximo de seguridad.")
                hasher.update(chunk)
                out_f.write(chunk)
    except UpdateSecurityError:
        staged_exe.unlink(missing_ok=True)
        raise
    except Exception as exc:
        staged_exe.unlink(missing_ok=True)
        raise _translate_http_error(exc, "descargar el ejecutable de actualización") from exc

    actual_hash = hasher.hexdigest().lower()
    if not hmac.compare_digest(actual_hash, clean_hash):
        staged_exe.unlink(missing_ok=True)
        raise UpdateSecurityError(
            "Verificación SHA-256 fallida para el ejecutable descargado. Actualización abortada."
        )

    try:
        if backup_exe.exists():
            backup_exe.unlink(missing_ok=True)
        if target_exe.exists():
            os.replace(target_exe, backup_exe)
        os.replace(staged_exe, target_exe)
    except PermissionError as perm_err:
        staged_exe.unlink(missing_ok=True)
        if backup_exe.exists() and not target_exe.exists():
            try:
                os.replace(backup_exe, target_exe)
            except OSError as rb_err:
                logger.warning("No se pudo restaurar el ejecutable anterior tras fallo de permisos: %s", rb_err)
        raise UpdatePermissionError(
            "No se pudo reemplazar el ejecutable en Windows por falta de permisos o bloqueo del sistema."
        ) from perm_err
    except OSError as os_err:
        staged_exe.unlink(missing_ok=True)
        if backup_exe.exists() and not target_exe.exists():
            try:
                os.replace(backup_exe, target_exe)
            except OSError as rb_err:
                logger.warning("No se pudo restaurar el ejecutable anterior tras fallo de E/S: %s", rb_err)
        raise UpdateExecutionError(f"Error reemplazando ejecutable en disco: {os_err}") from os_err

    return {
        "method": "exe_sha256",
        "update_mode": "exe",
        "updated": True,
        "sha256": actual_hash,
        "message": "Ejecutable verificado con SHA-256 y reemplazado atómicamente.",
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
            env=_git_subprocess_env(),
            creationflags=_windows_no_window_flags(),
        )
        sha = (res.stdout or "").strip()
        if res.returncode == 0 and re.fullmatch(r"[0-9a-fA-F]{7,40}", sha):
            return sha.lower()
    except Exception as exc:
        logger.debug("No se pudo leer HEAD local de Git: %s", exc)
    return None


def _get_remote_git_commit_via_ls_remote(repo_root: Path, branch: str = "main") -> Optional[str]:
    """
    Consulta el SHA remoto de `origin/<branch>` usando `git ls-remote` sin consumir cuota
    de la API REST de GitHub (útil cuando la API pública devuelve HTTP 403 rate limit).
    """
    git_bin = _find_git_executable()
    if not git_bin or not (repo_root / ".git").exists():
        return None
    try:
        res = subprocess.run(
            [git_bin, "ls-remote", "--heads", "origin", branch],
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=15,
            env=_git_subprocess_env(),
            creationflags=_windows_no_window_flags(),
        )
        if res.returncode == 0:
            first_line = (res.stdout or "").strip().splitlines()[0] if (res.stdout or "").strip() else ""
            sha = first_line.split()[0].strip().lower() if first_line else ""
            if re.fullmatch(r"[0-9a-f]{7,40}", sha):
                return sha
    except Exception as exc:
        logger.debug("Fallback git ls-remote no disponible: %s", exc)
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
    del Host, detectando `update_mode` (`git` / `archive` / `exe`), tolerando rate-limits
    con fallback a `git ls-remote` y sin modificar archivos locales.
    """
    repo_root = repo_root.resolve()
    update_mode = detect_update_mode(repo_root)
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
        commit_error = _translate_http_error(exc, "consultar la última versión en GitHub")
        logger.debug("No se pudo consultar último commit remoto en GitHub: %s", commit_error)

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
        release_error = _translate_http_error(exc, "consultar la última Release en GitHub")
        logger.debug("No se pudo consultar última Release en GitHub: %s", release_error)

    # Si la API REST falló (ej. rate limit 403), intentar fallback ligero vía `git ls-remote`
    if remote_sha is None and update_mode == "git":
        remote_sha = _get_remote_git_commit_via_ls_remote(repo_root, branch=branch)

    if remote_sha is None and release_tag is None:
        cause = commit_error or release_error
        if isinstance(cause, UpdateExecutionError):
            raise cause
        raise UpdateNetworkError("No se pudo consultar GitHub para comprobar actualizaciones. Verifica tu conexión.")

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
        message = f"Nueva actualización disponible ({latest_version}) [modo {update_mode}]."
    else:
        message = f"El Host ya está actualizado ({display_current}) [modo {update_mode}]."

    return {
        "current_version": display_current,
        "latest_version": latest_version,
        "update_available": bool(update_available),
        "update_mode": update_mode,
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
    2. Actualiza mediante Git (`git fetch` + árbol limpio + `git pull --ff-only`).
       Solo recurre al fallback seguro HTTPS ZIP si Git no está instalado o el directorio no es un repo Git
       (jamás sobrescribe silenciosamente un árbol sucio ni oculta errores de red/permisos/rate-limit).
    3. Si hubo cambios y install_dependencies=True, instala dependencias desde el `requirements.txt` real.
    """
    repo_root = repo_root.resolve()
    create_config_backup(repo_root)

    result: Dict[str, Any]
    has_git_dir = (repo_root / ".git").exists()
    try:
        result = repair_and_update_git_repo(
            repo_root=repo_root,
            repo_url=repo_url,
            progress_callback=progress_callback,
        )
    except (
        UpdateSecurityError,
        UpdateDirtyTreeError,
        UpdateNetworkError,
        UpdateRateLimitError,
        UpdatePermissionError,
    ):
        raise
    except FileNotFoundError as git_missing:
        logger.warning("Git no instalado (%s). Activando fallback seguro HTTPS ZIP...", git_missing)
        result = update_via_https_zip(
            repo_root=repo_root,
            zip_url=zip_url,
            progress_callback=progress_callback,
        )
    except UpdateExecutionError as git_err:
        if has_git_dir:
            raise
        logger.warning("Auto-reparación Git no disponible sin '.git' (%s). Activando fallback seguro HTTPS ZIP...", git_err)
        result = update_via_https_zip(
            repo_root=repo_root,
            zip_url=zip_url,
            progress_callback=progress_callback,
        )

    if install_dependencies and result.get("updated"):
        req_file = _resolve_requirements_file(repo_root)
        if req_file is not None:
            if progress_callback:
                progress_callback("Verificando dependencias de Python (pip)...")
            try:
                pip_res = subprocess.run(
                    [sys.executable, "-m", "pip", "install", "-r", str(req_file), "--quiet"],
                    cwd=str(repo_root),
                    capture_output=True,
                    text=True,
                    timeout=180,
                    creationflags=_windows_no_window_flags(),
                )
                if pip_res.returncode != 0:
                    logger.warning(
                        "pip install terminó con código %s: %s",
                        pip_res.returncode,
                        (pip_res.stderr or "").strip()[:240],
                    )
            except Exception as pip_err:
                logger.warning("Advertencia al actualizar dependencias pip: %s", pip_err)

    return result
