"""
Manejador de integración con Spotify Web API y fallback multimedia seguro en Windows.
Soporta:
- Persistencia cifrada con Windows DPAPI (`client_id`, `client_secret`, `redirect_uri`,
  `access_token`, `refresh_token`, `expires_at`) con entropía dedicada y ACLs restrictivas.
- Flujo OAuth2 local mediante servidor HTTP temporal estrictamente en `127.0.0.1`
  con verificación CSRF (`state` en tiempo constante) y refresco automático silencioso del token.
- Consulta optimizada `SPOTIFY_STATUS` con pista actual, carátula, progreso, estado de
  reproducción/aleatorio/repetición/volumen, cola (`GET /v1/me/player/queue`, 12 pistas)
  y letras cacheadas por `track_id` desde `https://lrclib.net/api/get` con timeout corto.
- Acciones validadas por lista blanca cerrada (`SPOTIFY_ACTION`):
  `play_pause`, `next`, `previous`, `toggle_shuffle`, `cycle_repeat`, `seek`, `set_volume`.
- Fallback limpio mediante teclas multimedia Win32 (`VK_MEDIA_PLAY_PAUSE`,
  `VK_MEDIA_NEXT_TRACK`, `VK_MEDIA_PREV_TRACK`) sin `shell=True` cuando la API no está enlazada.
"""

import base64
from collections import OrderedDict
from concurrent.futures import ThreadPoolExecutor
import gzip
import hmac
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import logging
import os
from pathlib import Path
import re
import secrets
import socket
import threading
import time
from typing import Any, Dict, List, Optional, Tuple
import urllib.error
import urllib.parse
import urllib.request
import webbrowser
import zlib

import psutil

from host.core.security.path_security import enforce_restrictive_acls
from host.core.storage.dpapi import protect_bytes, unprotect_bytes
from host.engine.handlers.media import (
    VK_MEDIA_NEXT_TRACK,
    VK_MEDIA_PLAY_PAUSE,
    VK_MEDIA_PREV_TRACK,
    send_virtual_key,
)

logger = logging.getLogger("RemoteControler.Spotify")

SPOTIFY_DPAPI_ENTROPY = b"RemoteControler::SpotifyAPI::v1"
SPOTIFY_DEFAULT_REDIRECT_URI = "http://127.0.0.1:8888/callback"
SPOTIFY_ACCOUNTS_AUTH_URL = "https://accounts.spotify.com/authorize"
SPOTIFY_ACCOUNTS_TOKEN_URL = "https://accounts.spotify.com/api/token"
SPOTIFY_API_BASE_URL = "https://api.spotify.com/v1"
LRCLIB_API_URL = "https://lrclib.net/api/get"

SPOTIFY_SCOPES = (
    "user-read-playback-state",
    "user-modify-playback-state",
    "user-read-currently-playing",
    "user-library-read",
    "user-library-modify",
)

ALLOWED_SPOTIFY_ACTIONS = frozenset({
    "play_pause",
    "next",
    "previous",
    "toggle_shuffle",
    "cycle_repeat",
    "seek",
    "set_volume",
    "toggle_like",
    "play_queue_track",
})

SPOTIFY_PROCESS_NAMES = frozenset({"spotify.exe"})
MAX_QUEUE_ITEMS = 15
QUEUE_CACHE_TTL_SECONDS = 12.0
MAX_LYRICS_CACHE_SIZE = 128
MAX_LIKED_CACHE_SIZE = 256
LIKED_CACHE_TTL_SECONDS = 120.0
LYRICS_ERROR_CACHE_TTL_SECONDS = 60.0
TOKEN_REFRESH_MARGIN_SECONDS = 90.0

_LRC_TIMESTAMP_RE = re.compile(r"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]")
_LRC_OFFSET_RE = re.compile(r"^\[offset:\s*([+-]?\d+)\s*\]$", re.IGNORECASE)

_spotify_lock = threading.RLock()
_lyrics_cache: "OrderedDict[str, Tuple[float, Dict[str, Any]]]" = OrderedDict()
_liked_cache: "OrderedDict[str, Tuple[float, Optional[bool]]]" = OrderedDict()
_last_known_queue: Dict[str, Any] = {
    "track_id": None,
    "items": [],
    "fetched_at": 0.0,
}
_last_known_playback: Dict[str, Any] = {
    "track_id": None,
    "is_playing": False,
    "shuffle_state": False,
    "repeat_state": "off",
    "volume_percent": 50,
}


class SpotifyControllerError(Exception):
    """Error controlado en operaciones del controlador de Spotify."""


def _empty_lyrics() -> Dict[str, Any]:
    return {
        "available": False,
        "synced": False,
        "lines": [],
        "plain": "",
    }


def _validate_loopback_redirect_uri(redirect_uri: str) -> Tuple[str, int, str]:
    """Valida que la Redirect URI OAuth2 apunte exclusivamente a loopback local."""
    clean = (redirect_uri or SPOTIFY_DEFAULT_REDIRECT_URI).strip()
    parsed = urllib.parse.urlparse(clean)
    if parsed.scheme != "http":
        raise ValueError("La Redirect URI local de Spotify debe usar el esquema http://127.0.0.1:<puerto>/callback.")
    host = (parsed.hostname or "").lower()
    if host not in ("127.0.0.1", "localhost"):
        raise ValueError("La Redirect URI de Spotify solo puede apuntar a 127.0.0.1 o localhost.")
    port = parsed.port
    if port is None or not (1024 <= port <= 65535):
        raise ValueError("La Redirect URI de Spotify debe incluir un puerto local válido (1024-65535).")
    path = parsed.path or "/callback"
    return "127.0.0.1", port, path


def get_spotify_config_path() -> Path:
    """Ruta protegida en el vault del usuario para credenciales y tokens DPAPI de Spotify."""
    appdata = os.environ.get("LOCALAPPDATA") or os.environ.get("APPDATA")
    base = Path(appdata) / "RemoteControler" / "vault" if appdata else Path.home() / ".remotecontroler" / "vault"
    return base / "spotify_api.dat"


def set_spotify_credentials(
    client_id: str,
    client_secret: Optional[str] = None,
    redirect_uri: Optional[str] = None,
    access_token: Optional[str] = None,
    refresh_token: Optional[str] = None,
    expires_at: Optional[float] = None,
) -> bool:
    """Cifra con Windows DPAPI y guarda atómicamente las credenciales OAuth2 de Spotify."""
    clean_id = (client_id or "").strip()
    if not clean_id:
        raise ValueError("client_id de Spotify no puede estar vacío.")

    existing = get_spotify_credentials() or {}
    clean_redirect = (redirect_uri or existing.get("redirect_uri") or SPOTIFY_DEFAULT_REDIRECT_URI).strip()
    _validate_loopback_redirect_uri(clean_redirect)

    clean_secret = (client_secret or "").strip() or None
    clean_access = (access_token or "").strip() or None
    clean_refresh = (refresh_token or "").strip() or None

    # Conservar tokens existentes solo si el client_id no ha cambiado y no se pasaron nuevos
    if existing.get("client_id") == clean_id:
        if clean_secret is None and client_secret is None:
            clean_secret = existing.get("client_secret")
        if clean_access is None and access_token is None:
            clean_access = existing.get("access_token")
        if clean_refresh is None and refresh_token is None:
            clean_refresh = existing.get("refresh_token")
        if expires_at is None:
            expires_at = existing.get("expires_at")

    payload: Dict[str, Any] = {
        "client_id": clean_id,
        "client_secret": clean_secret,
        "redirect_uri": clean_redirect,
        "access_token": clean_access,
        "refresh_token": clean_refresh,
        "expires_at": float(expires_at) if expires_at is not None else None,
    }
    raw = json.dumps(payload).encode("utf-8")
    encrypted = protect_bytes(raw, optional_entropy=SPOTIFY_DPAPI_ENTROPY)

    cfg_path = get_spotify_config_path()
    cfg_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = cfg_path.with_suffix(".tmp")
    tmp_path.write_bytes(encrypted)
    tmp_path.replace(cfg_path)
    enforce_restrictive_acls(cfg_path)
    # Invalidar cachés en memoria para adoptar las credenciales/tokens recién guardados al instante
    reload_spotify_controller()
    return True


def get_spotify_credentials() -> Optional[Dict[str, Any]]:
    """Recupera las credenciales de Spotify descifradas desde DPAPI (o None si no existen)."""
    cfg_path = get_spotify_config_path()
    if not cfg_path.exists():
        return None
    try:
        encrypted = cfg_path.read_bytes()
        if not encrypted:
            return None
        decrypted = unprotect_bytes(encrypted, optional_entropy=SPOTIFY_DPAPI_ENTROPY)
        data = json.loads(decrypted.decode("utf-8"))
        if isinstance(data, dict) and data.get("client_id"):
            exp_raw = data.get("expires_at")
            exp_val = float(exp_raw) if isinstance(exp_raw, (int, float)) else None
            return {
                "client_id": str(data["client_id"]).strip(),
                "client_secret": (str(data["client_secret"]).strip() or None) if data.get("client_secret") else None,
                "redirect_uri": str(data.get("redirect_uri") or SPOTIFY_DEFAULT_REDIRECT_URI).strip(),
                "access_token": (str(data["access_token"]).strip() or None) if data.get("access_token") else None,
                "refresh_token": (str(data["refresh_token"]).strip() or None) if data.get("refresh_token") else None,
                "expires_at": exp_val,
            }
    except Exception as exc:
        logger.debug("No se pudieron leer credenciales DPAPI de Spotify: %s", exc)
    return None


def has_spotify_credentials() -> bool:
    """Indica si existen credenciales de Spotify almacenadas en DPAPI."""
    return get_spotify_credentials() is not None


def has_spotify_oauth_tokens() -> bool:
    """Indica si existen tokens OAuth2 reales de Spotify persistidos y legibles en DPAPI."""
    creds = get_spotify_credentials()
    return bool(creds and (creds.get("access_token") or creds.get("refresh_token")))


def reload_spotify_controller() -> bool:
    """
    Recarga en caliente el controlador de Spotify limpiando cachés de favoritos,
    cola, letras y estado previo de reproducción para que el servidor WebSocket
    use los nuevos tokens DPAPI inmediatamente sin reiniciar el Host.
    """
    with _spotify_lock:
        _lyrics_cache.clear()
        _liked_cache.clear()
        _last_known_queue["track_id"] = None
        _last_known_queue["items"] = []
        _last_known_queue["fetched_at"] = 0.0
        _last_known_playback["track_id"] = None
        _last_known_playback["is_playing"] = False
        _last_known_playback["shuffle_state"] = False
        _last_known_playback["repeat_state"] = "off"
        _last_known_playback["volume_percent"] = 50
    return has_spotify_oauth_tokens()


def clear_spotify_credentials() -> None:
    """Sobrescribe con ceros y elimina el archivo de credenciales DPAPI de Spotify."""
    clear_lyrics_cache()
    cfg_path = get_spotify_config_path()
    if cfg_path.exists():
        try:
            size = cfg_path.stat().st_size
            if size > 0:
                cfg_path.write_bytes(b"\x00" * size)
        except OSError as _exc:

            logger.debug("Excepción controlada en spotify_controller: %s", type(_exc).__name__)
        try:
            cfg_path.unlink(missing_ok=True)
        except OSError as _exc:

            logger.debug("Excepción controlada en spotify_controller: %s", type(_exc).__name__)


def invalidate_queue_cache() -> None:
    """Invalida la caché de cola en memoria para forzar recarga limpia en el siguiente poll."""
    with _spotify_lock:
        _last_known_queue["track_id"] = None
        _last_known_queue["items"] = []
        _last_known_queue["fetched_at"] = 0.0


def clear_lyrics_cache() -> None:
    """Limpia las cachés en memoria de letras, favoritos y cola."""
    with _spotify_lock:
        _lyrics_cache.clear()
        _liked_cache.clear()
        _last_known_queue["track_id"] = None
        _last_known_queue["items"] = []
        _last_known_queue["fetched_at"] = 0.0


def is_spotify_process_running() -> bool:
    """Detecta rápidamente si Spotify Desktop está ejecutándose en el PC."""
    try:
        for proc in psutil.process_iter(["name"]):
            try:
                name = str(proc.info.get("name") or "").strip().lower()
                if name in SPOTIFY_PROCESS_NAMES:
                    return True
            except (psutil.NoSuchProcess, psutil.AccessDenied, psutil.ZombieProcess, OSError):
                continue
    except Exception as _exc:

        logger.debug("Excepción controlada en spotify_controller: %s", type(_exc).__name__)
    return False


def build_spotify_authorize_url(
    client_id: str,
    redirect_uri: str = SPOTIFY_DEFAULT_REDIRECT_URI,
    state: Optional[str] = None,
) -> str:
    """Construye la URL oficial HTTPS de autorización OAuth2 de Spotify."""
    clean_id = (client_id or "").strip()
    if not clean_id:
        raise ValueError("client_id no puede estar vacío.")
    _validate_loopback_redirect_uri(redirect_uri)
    params = {
        "client_id": clean_id,
        "response_type": "code",
        "redirect_uri": redirect_uri.strip(),
        "scope": " ".join(SPOTIFY_SCOPES),
        "state": state or secrets.token_urlsafe(24),
        "show_dialog": "false",
    }
    return f"{SPOTIFY_ACCOUNTS_AUTH_URL}?{urllib.parse.urlencode(params)}"


def _spotify_token_request(
    client_id: str,
    client_secret: str,
    form_fields: Dict[str, str],
    timeout_seconds: float = 10.0,
) -> Dict[str, Any]:
    """Ejecuta una petición HTTPS controlada contra el endpoint OAuth2 oficial de Spotify."""
    parsed = urllib.parse.urlparse(SPOTIFY_ACCOUNTS_TOKEN_URL)
    if parsed.scheme != "https" or parsed.netloc != "accounts.spotify.com":
        raise SpotifyControllerError("Endpoint OAuth2 de Spotify inválido.")

    basic_raw = f"{client_id.strip()}:{client_secret.strip()}".encode("utf-8")
    basic_b64 = base64.b64encode(basic_raw).decode("ascii")
    encoded = urllib.parse.urlencode(form_fields).encode("utf-8")

    req = urllib.request.Request(
        SPOTIFY_ACCOUNTS_TOKEN_URL,
        data=encoded,
        headers={
            "Authorization": f"Basic {basic_b64}",
            "Content-Type": "application/x-www-form-urlencoded",
            "User-Agent": "SecureDeck-Host/1.0",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout_seconds) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            data = json.loads(raw)
            if not isinstance(data, dict) or not data.get("access_token"):
                raise SpotifyControllerError("Spotify OAuth2 no devolvió un access_token válido.")
            return data
    except urllib.error.HTTPError as exc:
        err_hint = ""
        try:
            err_raw = exc.read().decode("utf-8", errors="replace")
            err_json = json.loads(err_raw)
            if isinstance(err_json, dict):
                code_str = str(err_json.get("error") or "").strip()
                desc_str = str(err_json.get("error_description") or "").strip()
                parts = [p for p in (code_str, desc_str) if p]
                if parts:
                    err_hint = f" ({': '.join(parts)[:160]})"
        except Exception as parse_exc:
            logger.debug("No se pudo parsear cuerpo de error OAuth2 Spotify: %s", type(parse_exc).__name__)
        raise SpotifyControllerError(
            f"Spotify OAuth2 rechazó la solicitud (HTTP {exc.code}){err_hint}. "
            "Verifica Client ID, Client Secret y Redirect URI en Spotify Developer Dashboard."
        ) from exc
    except urllib.error.URLError as exc:
        raise SpotifyControllerError(f"No se pudo conectar con Spotify OAuth2: {exc.reason}") from exc
    except SpotifyControllerError:
        raise
    except Exception as exc:
        raise SpotifyControllerError(f"Error procesando respuesta OAuth2 de Spotify: {exc}") from exc


def exchange_spotify_oauth2_code(
    client_id: str,
    client_secret: str,
    code: str,
    redirect_uri: str = SPOTIFY_DEFAULT_REDIRECT_URI,
    timeout_seconds: float = 10.0,
) -> Dict[str, Any]:
    """Canjea un authorization code de Spotify por access_token y refresh_token."""
    data = _spotify_token_request(
        client_id=client_id,
        client_secret=client_secret,
        form_fields={
            "grant_type": "authorization_code",
            "code": code.strip(),
            "redirect_uri": (redirect_uri or SPOTIFY_DEFAULT_REDIRECT_URI).strip(),
        },
        timeout_seconds=timeout_seconds,
    )
    expires_in = float(data.get("expires_in") or 3600)
    return {
        "access_token": str(data["access_token"]).strip(),
        "refresh_token": str(data.get("refresh_token") or "").strip() or None,
        "expires_at": time.time() + max(60.0, expires_in - 60.0),
    }


def refresh_spotify_oauth2_token(
    client_id: str,
    client_secret: str,
    refresh_token: str,
    timeout_seconds: float = 10.0,
) -> Optional[Dict[str, Any]]:
    """Refresca silenciosamente el access_token de Spotify usando refresh_token."""
    if not client_id or not client_secret or not refresh_token:
        return None
    try:
        data = _spotify_token_request(
            client_id=client_id,
            client_secret=client_secret,
            form_fields={
                "grant_type": "refresh_token",
                "refresh_token": refresh_token.strip(),
            },
            timeout_seconds=timeout_seconds,
        )
        expires_in = float(data.get("expires_in") or 3600)
        return {
            "access_token": str(data["access_token"]).strip(),
            "refresh_token": str(data.get("refresh_token") or refresh_token).strip() or None,
            "expires_at": time.time() + max(60.0, expires_in - 60.0),
        }
    except Exception as exc:
        logger.warning("No se pudo refrescar silenciosamente el token de Spotify: %s", exc)
        return None


def _ensure_valid_access_token(
    creds: Optional[Dict[str, Any]],
    force_refresh: bool = False,
) -> Optional[str]:
    """Devuelve un access_token válido, refrescándolo y guardándolo en DPAPI si está próximo a caducar."""
    if not creds:
        return None
    access_token = creds.get("access_token")
    refresh_token = creds.get("refresh_token")
    client_id = creds.get("client_id")
    client_secret = creds.get("client_secret")
    expires_at = creds.get("expires_at")

    needs_refresh = force_refresh or not access_token
    if not needs_refresh and isinstance(expires_at, (int, float)):
        if time.time() >= (float(expires_at) - TOKEN_REFRESH_MARGIN_SECONDS):
            needs_refresh = True

    if needs_refresh and client_id and client_secret and refresh_token:
        with _spotify_lock:
            refreshed = refresh_spotify_oauth2_token(
                client_id=client_id,
                client_secret=client_secret,
                refresh_token=refresh_token,
                timeout_seconds=5.0,
            )
            if refreshed and refreshed.get("access_token"):
                set_spotify_credentials(
                    client_id=client_id,
                    client_secret=client_secret,
                    redirect_uri=creds.get("redirect_uri") or SPOTIFY_DEFAULT_REDIRECT_URI,
                    access_token=refreshed["access_token"],
                    refresh_token=refreshed.get("refresh_token") or refresh_token,
                    expires_at=refreshed.get("expires_at"),
                )
                return str(refreshed["access_token"])

    return str(access_token) if access_token else None


def authorize_spotify_oauth2(
    client_id: str,
    client_secret: str,
    redirect_uri: str = SPOTIFY_DEFAULT_REDIRECT_URI,
    timeout_seconds: float = 90.0,
    open_browser: bool = True,
) -> Dict[str, Any]:
    """
    Ejecuta el flujo OAuth2 completo levantando un servidor HTTP temporal en 127.0.0.1
    para capturar el `code` devuelto por Spotify tras la autorización en el navegador.
    """
    clean_id = (client_id or "").strip()
    clean_secret = (client_secret or "").strip()
    clean_redirect = (redirect_uri or SPOTIFY_DEFAULT_REDIRECT_URI).strip()
    if not clean_id or not clean_secret:
        raise SpotifyControllerError("Debes proporcionar Client ID y Client Secret de Spotify.")

    bind_host, bind_port, expected_path = _validate_loopback_redirect_uri(clean_redirect)
    expected_state = secrets.token_urlsafe(24)
    auth_url = build_spotify_authorize_url(
        client_id=clean_id,
        redirect_uri=clean_redirect,
        state=expected_state,
    )

    callback_event = threading.Event()
    callback_result: Dict[str, Optional[str]] = {"code": None, "error": None}

    class _SpotifyCallbackHandler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
            # Evitar imprimir URLs con ?code=... en stdout/stderr (CWE-532)
            return

        def do_GET(self) -> None:  # noqa: N802
            parsed = urllib.parse.urlparse(self.path)
            if parsed.path != expected_path:
                self.send_response(404)
                self.end_headers()
                return

            params = urllib.parse.parse_qs(parsed.query)
            recv_state = (params.get("state") or [""])[0]
            recv_error = (params.get("error") or [""])[0]
            recv_code = (params.get("code") or [""])[0]

            if not recv_state or not hmac.compare_digest(recv_state, expected_state):
                callback_result["error"] = "Estado OAuth2 inválido (posible CSRF)."
                status_code = 400
                html = "<html><body style='font-family:sans-serif;background:#090A0F;color:#F8FAFC;padding:32px;'><h2>Error de verificación OAuth2</h2><p>Puedes cerrar esta pestaña y reintentar desde RemoteControler Host.</p></body></html>"
            elif recv_error:
                callback_result["error"] = f"Autorización cancelada por el usuario ({recv_error})."
                status_code = 400
                html = "<html><body style='font-family:sans-serif;background:#090A0F;color:#F8FAFC;padding:32px;'><h2>Autorización cancelada</h2><p>Puedes cerrar esta pestaña.</p></body></html>"
            elif not recv_code:
                callback_result["error"] = "Spotify no devolvió ningún código de autorización."
                status_code = 400
                html = "<html><body style='font-family:sans-serif;background:#090A0F;color:#F8FAFC;padding:32px;'><h2>Código faltante</h2><p>Puedes cerrar esta pestaña.</p></body></html>"
            else:
                callback_result["code"] = recv_code
                status_code = 200
                html = "<html><body style='font-family:sans-serif;background:#090A0F;color:#10B981;padding:32px;'><h2>¡Spotify conectado con SecureDeck!</h2><p style='color:#CBD5E1;'>Tokens cifrados localmente en Windows DPAPI. Ya puedes cerrar esta pestaña.</p></body></html>"

            body = html.encode("utf-8")
            self.send_response(status_code)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
            callback_event.set()

    class _LoopbackHTTPServer(HTTPServer):
        allow_reuse_address = True

    class _LoopbackHTTPServerV6(HTTPServer):
        address_family = socket.AF_INET6
        allow_reuse_address = True

    servers: List[HTTPServer] = []
    try:
        httpd_v4 = _LoopbackHTTPServer((bind_host, bind_port), _SpotifyCallbackHandler)
        httpd_v4.timeout = 0.5
        servers.append(httpd_v4)
    except OSError as exc:
        raise SpotifyControllerError(
            f"No se pudo abrir el puerto local {bind_port} en 127.0.0.1 para recibir el callback OAuth2: {exc}. "
            "Comprueba que no haya otro proceso usando ese puerto."
        ) from exc

    # Si la Redirect URI usa 'localhost', escuchar también en IPv6 ::1 (en Windows 'localhost' suele resolver a ::1)
    parsed_redirect = urllib.parse.urlparse(clean_redirect)
    if (parsed_redirect.hostname or "").lower() == "localhost" and socket.has_ipv6:
        try:
            httpd_v6 = _LoopbackHTTPServerV6(("::1", bind_port), _SpotifyCallbackHandler)
            httpd_v6.timeout = 0.5
            servers.append(httpd_v6)
        except OSError as v6_exc:
            logger.debug("Listener auxiliar IPv6 ::1:%s para callback Spotify omitido: %s", bind_port, v6_exc)

    def _serve_until_done(srv: HTTPServer) -> None:
        deadline = time.monotonic() + max(5.0, timeout_seconds)
        while not callback_event.is_set() and time.monotonic() < deadline:
            try:
                srv.handle_request()
            except OSError:
                break

    server_threads = [
        threading.Thread(target=_serve_until_done, args=(srv,), daemon=True)
        for srv in servers
    ]
    for st in server_threads:
        st.start()
    try:
        if open_browser:
            webbrowser.open(auth_url)

        if not callback_event.wait(timeout=max(5.0, timeout_seconds)):
            raise SpotifyControllerError(
                f"Tiempo agotado esperando el callback OAuth2 de Spotify en {clean_redirect}. "
                "Asegúrate de haber configurado exactamente esa Redirect URI en Spotify Developer Dashboard."
            )
    finally:
        for srv in servers:
            try:
                srv.server_close()
            except Exception as _exc:
                logger.debug("Excepción controlada en spotify_controller: %s", type(_exc).__name__)
        for st in server_threads:
            st.join(timeout=1.5)

    if callback_result["error"]:
        raise SpotifyControllerError(callback_result["error"])

    code = callback_result["code"]
    if not code:
        raise SpotifyControllerError("No se recibió código OAuth2 de Spotify.")

    tokens = exchange_spotify_oauth2_code(
        client_id=clean_id,
        client_secret=clean_secret,
        code=code,
        redirect_uri=clean_redirect,
        timeout_seconds=10.0,
    )
    set_spotify_credentials(
        client_id=clean_id,
        client_secret=clean_secret,
        redirect_uri=clean_redirect,
        access_token=tokens["access_token"],
        refresh_token=tokens["refresh_token"],
        expires_at=tokens["expires_at"],
    )

    # Verificación real de persistencia DPAPI antes de declarar éxito
    persisted = get_spotify_credentials()
    if not persisted or not (persisted.get("access_token") or persisted.get("refresh_token")):
        raise SpotifyControllerError(
            "El intercambio OAuth2 de Spotify completó, pero no se pudo verificar la persistencia cifrada en DPAPI."
        )

    display_name = "Usuario Spotify"
    try:
        profile = _spotify_api_request("GET", "/me", access_token=tokens["access_token"], timeout_seconds=3.0)
        if isinstance(profile, dict) and profile.get("display_name"):
            display_name = str(profile["display_name"]).strip()
    except Exception as _exc:

        logger.debug("Excepción controlada en spotify_controller: %s", type(_exc).__name__)

    return {
        "authorized": True,
        "display_name": display_name,
    }


def _spotify_api_request(
    method: str,
    endpoint_path: str,
    access_token: str,
    query: Optional[Dict[str, Any]] = None,
    json_body: Optional[Dict[str, Any]] = None,
    timeout_seconds: float = 3.0,
) -> Any:
    """Ejecuta una llamada HTTPS controlada a la Web API oficial de Spotify (con soporte gzip)."""
    clean_path = endpoint_path if endpoint_path.startswith("/") else f"/{endpoint_path}"
    url = f"{SPOTIFY_API_BASE_URL}{clean_path}"
    if query:
        qs = urllib.parse.urlencode({k: v for k, v in query.items() if v is not None})
        if qs:
            url = f"{url}?{qs}"

    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "https" or parsed.netloc != "api.spotify.com":
        raise SpotifyControllerError("URL destino de Spotify API no permitida.")

    data_bytes = None
    headers = {
        "Authorization": f"Bearer {access_token}",
        "Accept": "application/json",
        "Accept-Encoding": "gzip",
        "User-Agent": "SecureDeck-Host/1.0",
    }
    if json_body is not None:
        data_bytes = json.dumps(json_body).encode("utf-8")
        headers["Content-Type"] = "application/json"
    elif method.upper() in ("POST", "PUT", "DELETE"):
        data_bytes = b""

    req = urllib.request.Request(
        url,
        data=data_bytes,
        headers=headers,
        method=method.upper(),
    )
    with urllib.request.urlopen(req, timeout=timeout_seconds) as resp:
        status_code = getattr(resp, "status", 200)
        if status_code == 204:
            return None
        raw_bytes = resp.read()
        if not raw_bytes:
            return None
        encoding = ""
        if hasattr(resp, "headers") and resp.headers is not None:
            encoding = str(resp.headers.get("Content-Encoding") or "").lower()
        is_gzip = ("gzip" in encoding) or (len(raw_bytes) >= 2 and raw_bytes[:2] == b"\x1f\x8b")
        if is_gzip:
            try:
                raw_bytes = gzip.decompress(raw_bytes)
            except (OSError, EOFError, zlib.error) as _exc:

                # Si la cabecera indicó gzip pero el cuerpo ya venía descomprimido, continuar seguro
                logger.debug("Excepción controlada en spotify_controller: %s", type(_exc).__name__)
        raw = raw_bytes.decode("utf-8", errors="replace").strip()
        if not raw:
            return None
        try:
            parsed_json = json.loads(raw)
        except (ValueError, json.JSONDecodeError) as exc:
            logger.debug("Respuesta no JSON de Spotify API (%s %s): %s", method, clean_path, exc)
            return None
        if isinstance(parsed_json, (dict, list)):
            return parsed_json
        return None


def _spotify_api_call_with_refresh(
    method: str,
    endpoint_path: str,
    query: Optional[Dict[str, Any]] = None,
    json_body: Optional[Dict[str, Any]] = None,
    timeout_seconds: float = 3.0,
) -> Tuple[bool, Any, Optional[int]]:
    """
    Ejecuta una llamada a Spotify Web API con refresco silencioso automático si caduca el token.
    Retorna `(ok, data, http_status)`.
    """
    creds = get_spotify_credentials()
    token = _ensure_valid_access_token(creds, force_refresh=False)
    if not token:
        return False, None, 401

    try:
        data = _spotify_api_request(
            method=method,
            endpoint_path=endpoint_path,
            access_token=token,
            query=query,
            json_body=json_body,
            timeout_seconds=timeout_seconds,
        )
        return True, data, 200
    except urllib.error.HTTPError as exc:
        if exc.code == 401 and creds and creds.get("refresh_token"):
            refreshed_token = _ensure_valid_access_token(creds, force_refresh=True)
            if refreshed_token:
                try:
                    data = _spotify_api_request(
                        method=method,
                        endpoint_path=endpoint_path,
                        access_token=refreshed_token,
                        query=query,
                        json_body=json_body,
                        timeout_seconds=timeout_seconds,
                    )
                    return True, data, 200
                except urllib.error.HTTPError as retry_exc:
                    logger.warning("Spotify API %s %s devolvió HTTP %s tras refresh", method, endpoint_path, retry_exc.code)
                    return False, None, retry_exc.code
                except Exception as retry_err:
                    logger.warning("Spotify API %s %s falló tras refresh: %s", method, endpoint_path, retry_err)
                    return False, None, None
        logger.debug("Spotify API %s %s devolvió HTTP %s", method, endpoint_path, exc.code)
        return False, None, exc.code
    except Exception as exc:
        logger.debug("Error de red en Spotify API %s %s: %s", method, endpoint_path, exc)
        return False, None, None


def _pick_album_art_url(album_obj: Any, prefer_small: bool = False) -> Optional[str]:
    if not isinstance(album_obj, dict):
        return None
    images = album_obj.get("images")
    if not isinstance(images, list) or not images:
        return None
    valid = [
        img for img in images
        if isinstance(img, dict) and isinstance(img.get("url"), str) and img["url"].startswith("https://")
    ]
    if not valid:
        return None
    if prefer_small:
        return str(valid[-1]["url"])
    return str(valid[0]["url"])


def _extract_artists_str(track_obj: Dict[str, Any]) -> str:
    artists = track_obj.get("artists")
    if isinstance(artists, list):
        names = [
            str(a.get("name") or "").strip()
            for a in artists
            if isinstance(a, dict) and str(a.get("name") or "").strip()
        ]
        if names:
            return ", ".join(names)
    show = track_obj.get("show")
    if isinstance(show, dict) and show.get("name"):
        return str(show["name"]).strip()
    return "Artista desconocido"


def parse_spotify_queue(
    raw_queue: Optional[Any],
    max_items: int = MAX_QUEUE_ITEMS,
) -> List[Dict[str, Any]]:
    """
    Normaliza la cola completa devuelta por `GET /v1/me/player/queue`, incluyendo tanto
    las canciones añadidas manualmente como las siguientes pistas automáticas de la
    playlist, álbum o radio, sin descartar pistas sin carátula ni episodios.
    """
    if isinstance(raw_queue, list):
        items = raw_queue
    elif isinstance(raw_queue, dict):
        raw_list = raw_queue.get("queue")
        if not isinstance(raw_list, list):
            raw_list = raw_queue.get("items")
        items = raw_list if isinstance(raw_list, list) else []
    else:
        return []

    if not items:
        return []

    limit = max(1, min(int(max_items), 20))
    result: List[Dict[str, Any]] = []
    for raw_entry in items:
        if len(result) >= limit:
            break
        if not isinstance(raw_entry, dict):
            continue
        # Soportar objetos track/episode directos y envoltorios {"track": {...}} o {"item": {...}}
        if isinstance(raw_entry.get("track"), dict) and not raw_entry.get("name"):
            entry = raw_entry["track"]
        elif isinstance(raw_entry.get("item"), dict) and not raw_entry.get("name"):
            entry = raw_entry["item"]
        else:
            entry = raw_entry
        title = str(entry.get("name") or "").strip()
        if not title:
            continue
        album_obj = entry.get("album") if isinstance(entry.get("album"), dict) else {}
        show_obj = entry.get("show") if isinstance(entry.get("show"), dict) else {}
        art_url = _pick_album_art_url(album_obj, prefer_small=True)
        if not art_url:
            art_url = _pick_album_art_url(entry, prefer_small=True)
        if not art_url and show_obj:
            art_url = _pick_album_art_url(show_obj, prefer_small=True)

        duration_raw = entry.get("duration_ms")
        duration_ms = (
            int(duration_raw)
            if isinstance(duration_raw, (int, float)) and duration_raw >= 0
            else 0
        )
        album_name = str(album_obj.get("name") or show_obj.get("name") or "").strip() or None

        uri = entry.get("uri")
        playable = (entry.get("type") == "track" and not entry.get("is_local")
                    and entry.get("is_playable") is not False and not entry.get("restrictions")
                    and isinstance(uri, str) and re.fullmatch(r"spotify:track:[A-Za-z0-9]{22}", uri))
        result.append({
            "play_uri": uri if playable else None,
            "track_id": str(entry.get("id") or "").strip() or None,
            "title": title,
            "artist": _extract_artists_str(entry),
            "album": album_name,
            "album_art_url": art_url,
            "duration_ms": duration_ms,
        })
    return result


def parse_lrc_lyrics(synced_lrc: str) -> List[Dict[str, Any]]:
    """
    Convierte letras sincronizadas LRC (`[mm:ss.xx]`, `[mm:ss.xxx]`, `[mm:ss:xx]` y
    múltiples marcas por línea `[00:12.50][01:02.00] estribillo`) a una lista ordenada
    ascendentemente por `time_ms`, respetando `[offset:...]` si está presente.
    """
    if not synced_lrc or not isinstance(synced_lrc, str):
        return []

    global_offset_ms = 0
    raw_lines = synced_lrc.splitlines()
    for raw_line in raw_lines:
        off_match = _LRC_OFFSET_RE.match(raw_line.strip())
        if off_match:
            try:
                global_offset_ms = int(off_match.group(1))
            except ValueError:
                global_offset_ms = 0
            break

    lines: List[Dict[str, Any]] = []
    for raw_line in raw_lines:
        line = raw_line.strip()
        if not line:
            continue
        matches = list(_LRC_TIMESTAMP_RE.finditer(line))
        if not matches:
            continue
        text = _LRC_TIMESTAMP_RE.sub("", line).strip()
        if not text:
            continue
        for match in matches:
            minutes = int(match.group(1))
            seconds = int(match.group(2))
            frac_str = match.group(3) or "0"
            millis = int(frac_str.ljust(3, "0")[:3])
            time_ms = max(0, (minutes * 60 + seconds) * 1000 + millis + global_offset_ms)
            lines.append({"time_ms": time_ms, "text": text})

    lines.sort(key=lambda item: item["time_ms"])
    return lines


def _lrclib_fetch_raw(
    title: str,
    artist: str,
    album: Optional[str] = None,
    duration_ms: Optional[int] = None,
    timeout_seconds: float = 2.5,
) -> Optional[Dict[str, Any]]:
    """Consulta de forma segura la API pública HTTPS de LRCLIB con timeout corto."""
    primary_artist = artist.split(",")[0].strip() if artist else ""
    params: Dict[str, Any] = {
        "track_name": title.strip(),
        "artist_name": primary_artist or artist.strip(),
    }
    if album and album.strip():
        params["album_name"] = album.strip()
    if duration_ms and duration_ms > 0:
        params["duration"] = max(1, int(round(duration_ms / 1000.0)))

    url = f"{LRCLIB_API_URL}?{urllib.parse.urlencode(params)}"
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "https" or parsed.netloc != "lrclib.net":
        return None

    req = urllib.request.Request(
        url,
        headers={
            "User-Agent": "SecureDeck-Host/2.0 (https://github.com/Fusing14/RemoteControler)",
            "Accept": "application/json",
        },
        method="GET",
    )
    with urllib.request.urlopen(req, timeout=max(0.5, min(timeout_seconds, 3.0))) as resp:
        raw = resp.read().decode("utf-8", errors="replace")
        data = json.loads(raw)
        return data if isinstance(data, dict) else None


def fetch_lyrics_cached(
    track_id: Optional[str],
    title: Optional[str],
    artist: Optional[str],
    album: Optional[str] = None,
    duration_ms: Optional[int] = None,
    timeout_seconds: float = 2.5,
) -> Dict[str, Any]:
    """
    Obtiene y cachea letras en memoria por `track_id` (sin repetir peticiones en cada polling).
    Nunca lanza excepciones ni bloquea la reproducción si LRCLIB falla o no existe letra.
    """
    clean_title = (title or "").strip()
    clean_artist = (artist or "").strip()
    if not clean_title or not clean_artist:
        return _empty_lyrics()

    cache_key = (track_id or "").strip() or f"{clean_artist.lower()}::{clean_title.lower()}"
    now = time.monotonic()

    with _spotify_lock:
        cached = _lyrics_cache.get(cache_key)
        if cached is not None:
            expires_at_mono, cached_payload = cached
            if expires_at_mono == 0.0 or now < expires_at_mono:
                _lyrics_cache.move_to_end(cache_key)
                return dict(cached_payload)
            del _lyrics_cache[cache_key]

    result = _empty_lyrics()
    cache_expires_mono = 0.0  # 0.0 = caché permanente por track_id

    try:
        raw = _lrclib_fetch_raw(
            title=clean_title,
            artist=clean_artist,
            album=album,
            duration_ms=duration_ms,
            timeout_seconds=timeout_seconds,
        )
        if isinstance(raw, dict):
            if raw.get("instrumental") is True:
                result = _empty_lyrics()
            else:
                synced_str = str(raw.get("syncedLyrics") or "").strip()
                plain_str = str(raw.get("plainLyrics") or "").strip()
                parsed_lines = parse_lrc_lyrics(synced_str) if synced_str else []
                if parsed_lines:
                    result = {
                        "available": True,
                        "synced": True,
                        "lines": parsed_lines,
                        "plain": plain_str or "\n".join(item["text"] for item in parsed_lines),
                    }
                elif plain_str:
                    result = {
                        "available": True,
                        "synced": False,
                        "lines": [],
                        "plain": plain_str,
                    }
    except urllib.error.HTTPError as exc:
        # 404 = letra inexistente (cachear por pista), otros códigos = TTL corto
        if exc.code != 404:
            cache_expires_mono = now + LYRICS_ERROR_CACHE_TTL_SECONDS
    except Exception:
        cache_expires_mono = now + LYRICS_ERROR_CACHE_TTL_SECONDS

    with _spotify_lock:
        _lyrics_cache[cache_key] = (cache_expires_mono, result)
        _lyrics_cache.move_to_end(cache_key)
        while len(_lyrics_cache) > MAX_LYRICS_CACHE_SIZE:
            _lyrics_cache.popitem(last=False)

    return dict(result)


def fetch_track_liked_cached(
    track_id: Optional[str],
    force_refresh: bool = False,
) -> Optional[bool]:
    """
    Consulta `GET /v1/me/tracks/contains?ids={track_id}` con caché en memoria por `track_id`.
    Si el token antiguo no dispone del scope `user-library-read` (HTTP 403/401) o falla,
    retorna `None` limpiamente sin interrumpir nunca el estado de reproducción.
    """
    clean_id = (track_id or "").strip()
    if not clean_id:
        return None
    now = time.monotonic()

    if not force_refresh:
        with _spotify_lock:
            cached = _liked_cache.get(clean_id)
            if cached is not None:
                exp_mono, val = cached
                if now < exp_mono:
                    _liked_cache.move_to_end(clean_id)
                    return val
                del _liked_cache[clean_id]

    ok, data, status_code = _spotify_api_call_with_refresh(
        method="GET",
        endpoint_path="/me/tracks/contains",
        query={"ids": clean_id},
        timeout_seconds=2.5,
    )
    liked_val: Optional[bool] = None
    if ok and isinstance(data, list) and len(data) > 0 and isinstance(data[0], bool):
        liked_val = bool(data[0])
    elif status_code in (401, 403):
        liked_val = None

    with _spotify_lock:
        _liked_cache[clean_id] = (now + LIKED_CACHE_TTL_SECONDS, liked_val)
        _liked_cache.move_to_end(clean_id)
        while len(_liked_cache) > MAX_LIKED_CACHE_SIZE:
            _liked_cache.popitem(last=False)
    return liked_val


def _set_track_liked_cache(track_id: str, liked: bool) -> None:
    clean_id = track_id.strip()
    if not clean_id:
        return
    with _spotify_lock:
        _liked_cache[clean_id] = (time.monotonic() + LIKED_CACHE_TTL_SECONDS, liked)
        _liked_cache.move_to_end(clean_id)
        while len(_liked_cache) > MAX_LIKED_CACHE_SIZE:
            _liked_cache.popitem(last=False)


def parse_spotify_player_payload(
    raw_player: Optional[Dict[str, Any]],
    raw_queue: Optional[Dict[str, Any]] = None,
    lyrics: Optional[Dict[str, Any]] = None,
    configured: bool = True,
    connected: bool = True,
    spotify_running: bool = True,
    setup_hint: Optional[str] = None,
    is_liked: Optional[bool] = None,
    fallback_queue: Optional[List[Dict[str, Any]]] = None,
) -> Dict[str, Any]:
    """Construye la respuesta unificada de `SPOTIFY_STATUS` a partir de Spotify Web API."""
    parsed_queue = (
        parse_spotify_queue(raw_queue, max_items=MAX_QUEUE_ITEMS)
        if raw_queue is not None
        else list(fallback_queue or [])
    )
    base: Dict[str, Any] = {
        "connected": connected,
        "configured": configured,
        "basic_mode": not connected,
        "spotify_running": spotify_running,
        "is_playing": False,
        "has_active_track": False,
        "track_id": None,
        "title": None,
        "artist": None,
        "album": None,
        "album_art_url": None,
        "progress_ms": 0,
        "duration_ms": 0,
        "shuffle_state": False,
        "repeat_state": "off",
        "volume_percent": 50,
        "device_name": None,
        "is_liked": is_liked,
        "queue": parsed_queue,
        "lyrics": lyrics if isinstance(lyrics, dict) else _empty_lyrics(),
        "setup_hint": setup_hint,
    }

    if not isinstance(raw_player, dict):
        return base

    item = raw_player.get("item") if isinstance(raw_player.get("item"), dict) else None
    device = raw_player.get("device") if isinstance(raw_player.get("device"), dict) else {}

    is_playing = bool(raw_player.get("is_playing", False))
    shuffle_state = bool(raw_player.get("shuffle_state", False))
    repeat_raw = str(raw_player.get("repeat_state") or "off").strip().lower()
    repeat_state = repeat_raw if repeat_raw in ("off", "context", "track") else "off"

    vol_raw = device.get("volume_percent")
    volume_percent = max(0, min(100, int(vol_raw))) if isinstance(vol_raw, (int, float)) else 50
    device_name = str(device.get("name") or "").strip() or None

    progress_raw = raw_player.get("progress_ms")
    progress_ms = max(0, int(progress_raw)) if isinstance(progress_raw, (int, float)) else 0

    base["is_playing"] = is_playing
    base["shuffle_state"] = shuffle_state
    base["repeat_state"] = repeat_state
    base["volume_percent"] = volume_percent
    base["device_name"] = device_name
    base["progress_ms"] = progress_ms

    if item is not None:
        album_obj = item.get("album") if isinstance(item.get("album"), dict) else {}
        duration_raw = item.get("duration_ms")
        duration_ms = max(0, int(duration_raw)) if isinstance(duration_raw, (int, float)) else 0
        art_url = _pick_album_art_url(album_obj, prefer_small=False)
        if not art_url and isinstance(item.get("images"), list):
            art_url = _pick_album_art_url(item, prefer_small=False)

        base["has_active_track"] = True
        base["track_id"] = str(item.get("id") or "").strip() or None
        base["title"] = str(item.get("name") or "").strip() or "Pista sin título"
        base["artist"] = _extract_artists_str(item)
        base["album"] = str(album_obj.get("name") or "").strip() or None
        base["album_art_url"] = art_url
        base["duration_ms"] = duration_ms
        if duration_ms > 0:
            base["progress_ms"] = min(progress_ms, duration_ms)

    with _spotify_lock:
        _last_known_playback["track_id"] = base["track_id"]
        _last_known_playback["is_playing"] = base["is_playing"]
        _last_known_playback["shuffle_state"] = base["shuffle_state"]
        _last_known_playback["repeat_state"] = base["repeat_state"]
        _last_known_playback["volume_percent"] = base["volume_percent"]

    return base


def get_spotify_status(*, include_lyrics: bool = False) -> Dict[str, Any]:
    """
    Obtiene en una sola respuesta optimizada el estado de reproducción de Spotify,
    cola de próximas canciones y letra cacheada por `track_id`.
    """
    spotify_running = is_spotify_process_running()
    creds = get_spotify_credentials()
    configured = creds is not None

    if not creds or not (creds.get("access_token") or creds.get("refresh_token")):
        hint = (
            "Modo básico activo (teclas multimedia). Falta configurar y autorizar Spotify en el Panel Web del Host "
            "(Configuración → Spotify → 'Autorizar / Conectar Spotify')."
            if not configured
            else "Credenciales de Spotify guardadas en DPAPI, pero falta completar OAuth2. "
                 "Pulsa 'Autorizar / Conectar Spotify' en el Panel Web del Host."
        )
        return parse_spotify_player_payload(
            raw_player=None,
            raw_queue=None,
            lyrics=_empty_lyrics(),
            configured=configured,
            connected=False,
            spotify_running=spotify_running,
            setup_hint=hint,
        )

    ok_player, raw_player, http_status = _spotify_api_call_with_refresh(
        method="GET",
        endpoint_path="/me/player",
        timeout_seconds=3.0,
    )
    if not ok_player:
        if http_status == 401:
            hint = "Sesión de Spotify expirada o revocada (HTTP 401). Vuelve a pulsar 'Autorizar con Spotify' en el Host."
        elif http_status == 403:
            hint = "Permisos insuficientes en Spotify API (HTTP 403). Reautoriza tu cuenta en RemoteControler Host."
        elif http_status == 429:
            hint = "Límite temporal de peticiones en Spotify API (HTTP 429). Reintentando automáticamente..."
        elif http_status is not None:
            hint = f"Spotify Web API devolvió HTTP {http_status}. Controles básicos disponibles."
        else:
            hint = "Sin respuesta de Spotify Web API (timeout o red del PC). Controles básicos disponibles."
        return parse_spotify_player_payload(
            raw_player=None,
            raw_queue=None,
            lyrics=_empty_lyrics(),
            configured=configured,
            connected=False,
            spotify_running=spotify_running,
            setup_hint=hint,
        )

    # 204 No Content: Spotify API conectado pero sin dispositivo/reproducción activa
    if raw_player is None or not isinstance(raw_player, dict):
        return parse_spotify_player_payload(
            raw_player=None,
            raw_queue=None,
            lyrics=_empty_lyrics(),
            configured=configured,
            connected=True,
            spotify_running=spotify_running,
            setup_hint="Spotify conectado. Inicia la reproducción en tu PC para ver la carátula, letra y cola.",
        )

    item = raw_player.get("item") if isinstance(raw_player.get("item"), dict) else None
    current_track_id = str(item.get("id") or "").strip() or None if item is not None else None
    album_obj = item.get("album") if (item is not None and isinstance(item.get("album"), dict)) else {}
    track_title = str(item.get("name") or "").strip() or None if item is not None else None
    track_artist = _extract_artists_str(item) if item is not None else None
    track_album = str(album_obj.get("name") or "").strip() or None
    track_duration_ms = (
        int(item["duration_ms"])
        if (item is not None and isinstance(item.get("duration_ms"), (int, float)))
        else None
    )
    can_check_liked = bool(current_track_id and item is not None and item.get("type", "track") == "track")

    # Reutilizar caché de cola reciente (solo si tuvo elementos reales y coincide la pista)
    # para evitar golpear `/me/player/queue` cada 1.8s y disparar HTTP 429 en Spotify.
    now_mono = time.monotonic()
    cached_queue_fresh: Optional[List[Dict[str, Any]]] = None
    with _spotify_lock:
        same_track_cache = (
            current_track_id is not None
            and _last_known_queue.get("track_id") == current_track_id
        )
        cached_items = list(_last_known_queue.get("items") or [])
        cached_at = float(_last_known_queue.get("fetched_at") or 0.0)
        if same_track_cache and cached_items and (now_mono - cached_at) < QUEUE_CACHE_TTL_SECONDS:
            cached_queue_fresh = cached_items

    # Ejecutar cola, letras y estado de favorito EN PARALELO con aislamiento total de errores
    # para evitar acumular latencias secuenciales y nunca abortar SPOTIFY_STATUS por fallos parciales.
    def _fetch_queue_safe() -> Tuple[bool, Any, Optional[int]]:
        if cached_queue_fresh is not None:
            return True, None, 200
        try:
            return _spotify_api_call_with_refresh(
                method="GET",
                endpoint_path="/me/player/queue",
                timeout_seconds=5.5,
            )
        except Exception as exc:
            logger.warning("Excepción consultando Spotify /me/player/queue (track_id=%s): %s", current_track_id, exc)
            return False, None, None

    def _fetch_lyrics_safe() -> Dict[str, Any]:
        if item is None:
            return _empty_lyrics()
        try:
            return fetch_lyrics_cached(
                track_id=current_track_id,
                title=track_title,
                artist=track_artist,
                album=track_album,
                duration_ms=track_duration_ms,
                timeout_seconds=2.5,
            )
        except Exception:
            return _empty_lyrics()

    def _fetch_liked_safe() -> Optional[bool]:
        if not can_check_liked:
            return None
        try:
            return fetch_track_liked_cached(current_track_id)
        except Exception:
            return None

    queue_payload: Optional[Any] = None
    queue_ok: bool = False
    queue_http_status: Optional[int] = None
    lyrics_payload: Dict[str, Any] = _empty_lyrics()
    is_liked: Optional[bool] = None

    with ThreadPoolExecutor(max_workers=3) as pool:
        fut_queue = pool.submit(_fetch_queue_safe)
        fut_lyrics = pool.submit(_fetch_lyrics_safe) if include_lyrics else None
        fut_liked = pool.submit(_fetch_liked_safe)

        try:
            queue_ok, raw_queue, queue_http_status = fut_queue.result(timeout=6.0)
            if queue_ok and isinstance(raw_queue, (dict, list)):
                queue_payload = raw_queue
        except Exception as exc:
            logger.warning("Timeout o fallo esperando Spotify /me/player/queue (track_id=%s): %s", current_track_id, exc)
            queue_payload = None
            queue_ok = False

        try:
            res_lyrics = fut_lyrics.result(timeout=3.0) if fut_lyrics is not None else None
            if isinstance(res_lyrics, dict):
                lyrics_payload = res_lyrics
        except Exception:
            lyrics_payload = _empty_lyrics()

        try:
            res_liked = fut_liked.result(timeout=3.0)
            if isinstance(res_liked, bool):
                is_liked = res_liked
        except Exception:
            is_liked = None

    fallback_queue: List[Dict[str, Any]] = []
    if cached_queue_fresh is not None:
        fallback_queue = cached_queue_fresh
        queue_payload = None
    elif queue_payload is not None:
        parsed_q = parse_spotify_queue(queue_payload, max_items=MAX_QUEUE_ITEMS)
        if parsed_q:
            with _spotify_lock:
                _last_known_queue["track_id"] = current_track_id
                _last_known_queue["items"] = parsed_q
                _last_known_queue["fetched_at"] = time.monotonic()
        else:
            # Diagnóstico seguro (sin tokens) cuando Spotify devuelve 0 elementos teniendo pista activa.
            # No cacheamos [] para que el siguiente poll reintente limpiamente.
            if current_track_id:
                payload_keys = list(queue_payload.keys()) if isinstance(queue_payload, dict) else f"list(len={len(queue_payload)})"
                logger.warning(
                    "Spotify GET /me/player/queue devolvió 0 elementos con pista activa (HTTP=%s, track_id=%s, estructura=%s).",
                    queue_http_status,
                    current_track_id,
                    payload_keys,
                )
            with _spotify_lock:
                if _last_known_queue.get("track_id") == current_track_id and _last_known_queue.get("items"):
                    fallback_queue = list(_last_known_queue.get("items") or [])
                    queue_payload = None
    else:
        # Error HTTP (ej. 429/403/5xx) o timeout: NUNCA cachear [] para permitir reintento en el siguiente poll
        if current_track_id and not queue_ok:
            logger.warning(
                "Spotify GET /me/player/queue falló (HTTP=%s, track_id=%s); no se cachea cola vacía.",
                queue_http_status,
                current_track_id,
            )
        with _spotify_lock:
            if _last_known_queue.get("track_id") == current_track_id:
                fallback_queue = list(_last_known_queue.get("items") or [])

    return parse_spotify_player_payload(
        raw_player=raw_player,
        raw_queue=queue_payload,
        lyrics=lyrics_payload,
        configured=configured,
        connected=True,
        spotify_running=spotify_running,
        setup_hint=None,
        is_liked=is_liked,
        fallback_queue=fallback_queue,
    )


def _cycle_next_repeat_state(current: str) -> str:
    order = ("off", "context", "track")
    clean = (current or "off").strip().lower()
    if clean not in order:
        return "context"
    return order[(order.index(clean) + 1) % len(order)]


def _execute_basic_media_fallback(action: str) -> Dict[str, Any]:
    """Ejecuta controles multimedia nativos Win32 sin `shell=True` en modo básico."""
    if action == "play_pause":
        send_virtual_key(VK_MEDIA_PLAY_PAUSE)
        with _spotify_lock:
            _last_known_playback["is_playing"] = not _last_known_playback["is_playing"]
            next_playing = _last_known_playback["is_playing"]
        return {
            "status": "success",
            "action": action,
            "mode": "basic_fallback",
            "is_playing": next_playing,
        }
    if action == "next":
        send_virtual_key(VK_MEDIA_NEXT_TRACK)
        return {"status": "success", "action": action, "mode": "basic_fallback"}
    if action == "previous":
        send_virtual_key(VK_MEDIA_PREV_TRACK)
        return {"status": "success", "action": action, "mode": "basic_fallback"}

    raise SpotifyControllerError(
        "Falta autorizar Spotify OAuth2 para ejecutar esta acción. "
        "Abre el Panel Web del Host (Configuración → Spotify) y pulsa 'Autorizar / Conectar Spotify'."
    )


def _play_queue_track(uri: str) -> Dict[str, Any]:
    ok, data, _ = _spotify_api_call_with_refresh("GET", "/me/player/devices", timeout_seconds=2.0)
    devices = data.get("devices") if ok and isinstance(data, dict) else None
    if not isinstance(devices, list) or not all(isinstance(d, dict) for d in devices):
        raise SpotifyControllerError("No se pudo verificar el dispositivo Spotify.")
    name = socket.gethostname().casefold()
    matches = [d for d in devices if str(d.get("name") or "").casefold() == name]
    if len(matches) != 1:
        raise SpotifyControllerError("El nombre de este PC debe identificar un único dispositivo Spotify.")
    device = matches[0]
    if (device.get("type") != "Computer" or device.get("is_active") is not True
            or device.get("is_restricted") is not False or not isinstance(device.get("id"), str)
            or not device["id"].strip() or sum(d.get("id") == device["id"] for d in devices) != 1
            or sum(d.get("is_active") is True for d in devices) != 1):
        raise SpotifyControllerError("Activa Spotify en este PC antes de reproducir una pista.")
    ok, queue, _ = _spotify_api_call_with_refresh("GET", "/me/player/queue", timeout_seconds=2.0)
    if not ok or not any(item["play_uri"] == uri for item in parse_spotify_queue(queue)):
        raise SpotifyControllerError("Cola no disponible o pista caducada. Actualiza Spotify.")
    ok, _, status = _spotify_api_call_with_refresh("PUT", "/me/player/play",
        query={"device_id": device["id"]}, json_body={"uris": [uri]}, timeout_seconds=2.5)
    if not ok:
        message = {401: "Autoriza Spotify.", 403: "Comprueba los permisos y Spotify Premium.",
                   404: "El dispositivo Spotify ya no está disponible.", 429: "Spotify ha limitado las solicitudes."}
        raise SpotifyControllerError(message.get(status, "No se pudo confirmar la reproducción."))
    invalidate_queue_cache()
    return {"action": "play_queue_track", "status": "accepted"}


def execute_spotify_action(
    action: str,
    position_ms: Optional[int] = None,
    volume_percent: Optional[int] = None,
    track_uri: Optional[str] = None,
) -> Dict[str, Any]:
    """
    Ejecuta una acción de Spotify validada estrictamente contra la lista blanca cerrada.
    Si Spotify API no está enlazado, permite play_pause, next y previous vía teclas Win32.
    """
    clean_action = (action or "").strip().lower()
    if clean_action not in ALLOWED_SPOTIFY_ACTIONS:
        raise ValueError(f"Acción de Spotify no autorizada: {action!r}")

    if clean_action == "seek":
        if position_ms is None or isinstance(position_ms, bool) or not isinstance(position_ms, int) or position_ms < 0:
            raise ValueError("position_ms debe ser un entero >= 0 para 'seek'.")
    if clean_action == "set_volume":
        if (
            volume_percent is None
            or isinstance(volume_percent, bool)
            or not isinstance(volume_percent, int)
            or not (0 <= volume_percent <= 100)
        ):
            raise ValueError("volume_percent debe ser un entero entre 0 y 100 para 'set_volume'.")

    creds = get_spotify_credentials()
    has_tokens = bool(creds and (creds.get("access_token") or creds.get("refresh_token")))
    if not has_tokens:
        return _execute_basic_media_fallback(clean_action)

    if clean_action == "play_queue_track":
        if not isinstance(track_uri, str) or not re.fullmatch(r"spotify:track:[A-Za-z0-9]{22}", track_uri):
            raise ValueError("URI de pista no válida.")
        return _play_queue_track(track_uri)

    # Ejecutar acción contra Spotify Web API
    if clean_action == "play_pause":
        ok_p, raw_p, status_p = _spotify_api_call_with_refresh("GET", "/me/player", timeout_seconds=2.0)
        if not ok_p and status_p == 401:
            return _execute_basic_media_fallback(clean_action)
        currently_playing = (
            bool(raw_p.get("is_playing"))
            if isinstance(raw_p, dict)
            else bool(_last_known_playback["is_playing"])
        )
        target_endpoint = "/me/player/pause" if currently_playing else "/me/player/play"
        ok_act, _, status_act = _spotify_api_call_with_refresh("PUT", target_endpoint, timeout_seconds=2.5)
        if not ok_act:
            if status_act == 404:
                return _execute_basic_media_fallback(clean_action)
            raise SpotifyControllerError(
                "No se pudo cambiar la reproducción en Spotify (comprueba que Spotify Premium/dispositivo esté activo)."
            )
        with _spotify_lock:
            _last_known_playback["is_playing"] = not currently_playing
        return {
            "status": "success",
            "action": clean_action,
            "mode": "spotify_api",
            "is_playing": not currently_playing,
        }

    if clean_action == "next":
        ok_act, _, status_act = _spotify_api_call_with_refresh("POST", "/me/player/next", timeout_seconds=2.5)
        if not ok_act:
            if status_act in (401, 404):
                return _execute_basic_media_fallback(clean_action)
            raise SpotifyControllerError("No se pudo avanzar a la siguiente canción en Spotify.")
        invalidate_queue_cache()
        return {"status": "success", "action": clean_action, "mode": "spotify_api"}

    if clean_action == "previous":
        ok_act, _, status_act = _spotify_api_call_with_refresh("POST", "/me/player/previous", timeout_seconds=2.5)
        if not ok_act:
            if status_act in (401, 404):
                return _execute_basic_media_fallback(clean_action)
            raise SpotifyControllerError("No se pudo volver a la canción anterior en Spotify.")
        invalidate_queue_cache()
        return {"status": "success", "action": clean_action, "mode": "spotify_api"}

    if clean_action == "toggle_shuffle":
        ok_p, raw_p, _ = _spotify_api_call_with_refresh("GET", "/me/player", timeout_seconds=2.0)
        curr_shuffle = (
            bool(raw_p.get("shuffle_state"))
            if isinstance(raw_p, dict)
            else bool(_last_known_playback["shuffle_state"])
        )
        next_shuffle = not curr_shuffle
        ok_act, _, _ = _spotify_api_call_with_refresh(
            "PUT",
            "/me/player/shuffle",
            query={"state": "true" if next_shuffle else "false"},
            timeout_seconds=2.5,
        )
        if not ok_act:
            raise SpotifyControllerError("No se pudo cambiar el modo aleatorio en Spotify.")
        with _spotify_lock:
            _last_known_playback["shuffle_state"] = next_shuffle
        invalidate_queue_cache()
        return {
            "status": "success",
            "action": clean_action,
            "mode": "spotify_api",
            "shuffle_state": next_shuffle,
        }

    if clean_action == "cycle_repeat":
        ok_p, raw_p, _ = _spotify_api_call_with_refresh("GET", "/me/player", timeout_seconds=2.0)
        curr_repeat = (
            str(raw_p.get("repeat_state") or "off")
            if isinstance(raw_p, dict)
            else str(_last_known_playback["repeat_state"])
        )
        next_repeat = _cycle_next_repeat_state(curr_repeat)
        ok_act, _, _ = _spotify_api_call_with_refresh(
            "PUT",
            "/me/player/repeat",
            query={"state": next_repeat},
            timeout_seconds=2.5,
        )
        if not ok_act:
            raise SpotifyControllerError("No se pudo cambiar el modo de repetición en Spotify.")
        with _spotify_lock:
            _last_known_playback["repeat_state"] = next_repeat
        invalidate_queue_cache()
        return {
            "status": "success",
            "action": clean_action,
            "mode": "spotify_api",
            "repeat_state": next_repeat,
        }

    if clean_action == "seek":
        assert position_ms is not None
        ok_act, _, _ = _spotify_api_call_with_refresh(
            "PUT",
            "/me/player/seek",
            query={"position_ms": position_ms},
            timeout_seconds=2.5,
        )
        if not ok_act:
            raise SpotifyControllerError("No se pudo mover la posición de la canción en Spotify.")
        return {
            "status": "success",
            "action": clean_action,
            "mode": "spotify_api",
            "position_ms": position_ms,
        }

    if clean_action == "toggle_like":
        ok_p, raw_p, _ = _spotify_api_call_with_refresh("GET", "/me/player", timeout_seconds=2.5)
        item = raw_p.get("item") if isinstance(raw_p, dict) and isinstance(raw_p.get("item"), dict) else None
        track_id = (
            str(item.get("id") or "").strip()
            if item is not None
            else str(_last_known_playback.get("track_id") or "").strip()
        )
        if not track_id:
            raise SpotifyControllerError("No hay ninguna canción activa en Spotify para guardar en Me gusta.")

        current_liked = fetch_track_liked_cached(track_id, force_refresh=False)
        target_liked = not bool(current_liked)
        method = "PUT" if target_liked else "DELETE"
        ok_act, _, status_act = _spotify_api_call_with_refresh(
            method=method,
            endpoint_path="/me/tracks",
            query={"ids": track_id},
            timeout_seconds=3.0,
        )
        if not ok_act:
            if status_act == 403:
                raise SpotifyControllerError(
                    "Vuelve a pulsar 'Autorizar con Spotify' en el Host para activar los permisos de Me gusta."
                )
            raise SpotifyControllerError("No se pudo actualizar favoritos (Me gusta) en Spotify.")

        _set_track_liked_cache(track_id, target_liked)
        return {
            "status": "success",
            "action": clean_action,
            "mode": "spotify_api",
            "track_id": track_id,
            "is_liked": target_liked,
        }

    # clean_action == "set_volume"
    assert volume_percent is not None
    ok_act, _, _ = _spotify_api_call_with_refresh(
        "PUT",
        "/me/player/volume",
        query={"volume_percent": volume_percent},
        timeout_seconds=2.5,
    )
    if not ok_act:
        raise SpotifyControllerError("No se pudo ajustar el volumen en Spotify.")
    with _spotify_lock:
        _last_known_playback["volume_percent"] = volume_percent
    return {
        "status": "success",
        "action": clean_action,
        "mode": "spotify_api",
        "volume_percent": volume_percent,
    }
