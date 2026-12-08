"""
Captura segura de notificaciones nativas de Windows para RemoteControler Host.

Diseño Zero-Trust y privacidad:
- Lee la base de datos del Centro de Notificaciones de Windows (`wpndatabase.db`)
  exclusivamente en modo SOLO LECTURA (`file:...?mode=ro` + `PRAGMA query_only = ON`)
  con timeout corto y tolerancia total a bloqueos transitorios (`OperationalError`).
- Funciona incluso con Modo Juego / Asistente de concentración activos en Windows,
  ya que Windows persiste los toasts en `wpndatabase.db` aunque suprima el popup visual.
- Parsea XML de toasts de forma segura (usa `defusedxml` si está disponible y bloquea
  estrictamente declaraciones `<!DOCTYPE` / `<!ENTITY` antes de parsear).
- Sanitiza y acota longitudes (`app_name <= 80`, `title <= 160`, `body <= 500`)
  eliminando caracteres de control.
- Privacidad estricta: JAMÁS registra en logs el contenido, título, cuerpo ni nombre
  de aplicación de las notificaciones.
"""

from __future__ import annotations

import logging
import os
import re
import sqlite3
import threading
import time
import unicodedata
from collections import deque
from dataclasses import dataclass
from pathlib import Path
from typing import Deque, Dict, List, Optional, Set, Tuple
import xml.etree.ElementTree as StdET

try:
    from defusedxml import ElementTree as SafeET  # type: ignore[import-not-found]
except ImportError:
    SafeET = StdET  # Protección adicional explícita anti-DOCTYPE/ENTITY en parse_toast_xml

logger = logging.getLogger("RemoteControler.Notifications")

MAX_APP_NAME_LEN = 80
MAX_TITLE_LEN = 160
MAX_BODY_LEN = 500
MAX_XML_PAYLOAD_BYTES = 65536
DEFAULT_POLL_INTERVAL_SECONDS = 0.8
SQLITE_TIMEOUT_SECONDS = 0.35
SQLITE_BUSY_TIMEOUT_MS = 350

# Diferencia entre época Windows FILETIME (1601-01-01) y época Unix (1970-01-01) en ticks de 100ns
_WINDOWS_EPOCH_DIFF_100NS = 116444736000000000
_UNSAFE_XML_DECL_RE = re.compile(r"<!\s*(DOCTYPE|ENTITY)\b", re.IGNORECASE)
_MULTI_SPACE_RE = re.compile(r"[ \t]+")
_EXCESS_NEWLINES_RE = re.compile(r"\n{3,}")

_KNOWN_APP_NAMES: Dict[str, str] = {
    "discord": "Discord",
    "whatsapp": "WhatsApp",
    "spotify": "Spotify",
    "telegram": "Telegram",
    "chrome": "Google Chrome",
    "msedge": "Microsoft Edge",
    "firefox": "Firefox",
    "steam": "Steam",
    "outlook": "Outlook",
    "teams": "Microsoft Teams",
    "msteams": "Microsoft Teams",
    "slack": "Slack",
    "visualstudiocode": "VS Code",
    "vscode": "VS Code",
    "phonelink": "Enlace Móvil",
    "yourphone": "Enlace Móvil",
    "windows.defender": "Seguridad de Windows",
    "securityhealth": "Seguridad de Windows",
    "epicgameslauncher": "Epic Games",
    "riotclient": "Riot Client",
    "battle.net": "Battle.net",
    "obs64": "OBS Studio",
    "gmail": "Gmail",
    "instagram": "Instagram",
    "tiktok": "TikTok",
    "xbox": "Xbox",
    "microsoft.windowsstore": "Microsoft Store",
    "windows.system.explorer": "Explorador de Windows",
}


@dataclass(frozen=True)
class WindowsNotification:
    """Notificación sanitizada lista para emitirse por túnel autenticado wss://."""

    id: int
    app_name: str
    title: str
    body: str
    timestamp: int

    def to_push_event(self) -> Dict[str, object]:
        return {
            "type": "PC_NOTIFICATION",
            "id": self.id,
            "app_name": self.app_name,
            "title": self.title,
            "body": self.body,
            "timestamp": self.timestamp,
        }


def get_default_wpndatabase_path() -> Path:
    """Devuelve la ruta estándar de `wpndatabase.db` para el usuario actual de Windows."""
    local_app_data = os.environ.get("LOCALAPPDATA")
    if local_app_data:
        return Path(local_app_data) / "Microsoft" / "Windows" / "Notifications" / "wpndatabase.db"
    return Path.home() / "AppData" / "Local" / "Microsoft" / "Windows" / "Notifications" / "wpndatabase.db"


def sanitize_notification_text(
    raw: Optional[str],
    max_length: int,
    *,
    allow_newlines: bool = False,
) -> str:
    """
    Elimina caracteres de control peligrosos (ASCII C0/C1 y controles Unicode Cc/Cf),
    normaliza espacios y acota estrictamente la longitud a `max_length`.
    """
    if not raw or max_length <= 0:
        return ""

    text = str(raw).replace("\ufeff", "").replace("\r\n", "\n").replace("\r", "\n")
    cleaned_chars: List[str] = []
    for ch in text:
        if ch == "\n":
            cleaned_chars.append("\n" if allow_newlines else " ")
            continue
        if ch == "\t":
            cleaned_chars.append(" ")
            continue
        code = ord(ch)
        if code < 0x20 or code == 0x7F:
            continue
        category = unicodedata.category(ch)
        if category in ("Cc", "Cf"):
            continue
        cleaned_chars.append(ch)

    cleaned = "".join(cleaned_chars)
    if allow_newlines:
        lines = [_MULTI_SPACE_RE.sub(" ", line).strip() for line in cleaned.split("\n")]
        cleaned = "\n".join(lines).strip()
        cleaned = _EXCESS_NEWLINES_RE.sub("\n\n", cleaned)
    else:
        cleaned = _MULTI_SPACE_RE.sub(" ", cleaned).strip()

    if len(cleaned) <= max_length:
        return cleaned
    if max_length == 1:
        return cleaned[:1]
    return cleaned[: max_length - 1].rstrip() + "…"


def windows_filetime_to_unix(raw_time: Optional[int], fallback_now: Optional[int] = None) -> int:
    """
    Convierte Windows FILETIME (ticks de 100 ns desde 1601-01-01 UTC) a timestamp Unix UTC (segundos).
    También tolera timestamps ya expresados en segundos o milisegundos Unix.
    """
    now_ts = int(fallback_now if fallback_now is not None else time.time())
    if raw_time is None:
        return now_ts
    try:
        value = int(raw_time)
    except (TypeError, ValueError):
        return now_ts

    if value <= 0:
        return now_ts
    if value >= _WINDOWS_EPOCH_DIFF_100NS:
        unix_sec = (value - _WINDOWS_EPOCH_DIFF_100NS) // 10_000_000
        return unix_sec if unix_sec > 0 else now_ts
    if value >= 1_000_000_000_000:
        return value // 1000
    return value


def _local_tag_name(tag: str) -> str:
    if "}" in tag:
        return tag.rsplit("}", 1)[-1].lower()
    return tag.lower()


def parse_toast_xml(payload: object) -> Tuple[str, str, Optional[str]]:
    """
    Parsea de forma segura el XML de una notificación Toast de Windows.
    Retorna `(title, body, attribution_hint)` ya sanitizados y truncados.
    Rechaza payloads excesivos o con declaraciones `<!DOCTYPE`/`<!ENTITY`.
    """
    if payload is None:
        return "", "", None

    if isinstance(payload, memoryview):
        raw_bytes = payload.tobytes()
    elif isinstance(payload, (bytes, bytearray)):
        raw_bytes = bytes(payload)
    elif isinstance(payload, str):
        raw_bytes = payload.encode("utf-8", errors="replace")
    else:
        return "", "", None

    if not raw_bytes or len(raw_bytes) > MAX_XML_PAYLOAD_BYTES:
        return "", "", None

    xml_text = raw_bytes.decode("utf-8", errors="replace").replace("\x00", "").lstrip("\ufeff").strip()
    if not xml_text:
        return "", "", None

    # Defensa estricta anti-XXE y anti-Billion-Laughs independiente del parser
    if _UNSAFE_XML_DECL_RE.search(xml_text):
        return "", "", None

    try:
        root = SafeET.fromstring(xml_text)
    except Exception:
        return "", "", None

    text_lines: List[str] = []
    attribution: Optional[str] = None
    header_title: Optional[str] = None

    for elem in root.iter():
        tag = _local_tag_name(elem.tag)
        if tag == "header" and not header_title:
            raw_header = elem.attrib.get("title")
            if raw_header:
                sanitized_header = sanitize_notification_text(raw_header, MAX_APP_NAME_LEN)
                if sanitized_header:
                    header_title = sanitized_header
        elif tag == "text":
            full_text = "".join(elem.itertext())
            placement = (elem.attrib.get("placement") or "").strip().lower()
            if placement == "attribution":
                if not attribution:
                    attr_clean = sanitize_notification_text(full_text, MAX_APP_NAME_LEN)
                    if attr_clean:
                        attribution = attr_clean
                continue
            cleaned_line = sanitize_notification_text(full_text, MAX_BODY_LEN, allow_newlines=True)
            if cleaned_line:
                text_lines.append(cleaned_line)

    if not text_lines:
        return "", "", attribution or header_title

    title = sanitize_notification_text(text_lines[0], MAX_TITLE_LEN, allow_newlines=False)
    body = sanitize_notification_text("\n".join(text_lines[1:]), MAX_BODY_LEN, allow_newlines=True)
    return title, body, attribution or header_title


def resolve_app_display_name(
    asset_display_name: Optional[str],
    primary_id: Optional[str],
    attribution_hint: Optional[str] = None,
) -> str:
    """
    Resuelve un nombre legible y sanitizado de la aplicación emisora de la notificación.
    Ignora referencias indirectas de recursos de Windows (`@{...}`, `ms-resource:...`).
    """
    if asset_display_name:
        candidate = sanitize_notification_text(asset_display_name, MAX_APP_NAME_LEN)
        lowered = candidate.lower()
        if candidate and not candidate.startswith("@{") and not lowered.startswith("ms-resource:"):
            return candidate

    if attribution_hint:
        hint = sanitize_notification_text(attribution_hint, MAX_APP_NAME_LEN)
        if hint:
            return hint

    if primary_id:
        raw_pid = sanitize_notification_text(primary_id, 260)
        lowered_pid = raw_pid.lower()
        for key, friendly in _KNOWN_APP_NAMES.items():
            if key in lowered_pid:
                return friendly

        # Limpiar rutas o AUMIDs tipo "Vendor.AppName_8wekyb3d8bbwe!App" o "C:\...\App.exe"
        segment = raw_pid.split("!")[0]
        if "\\" in segment or "/" in segment:
            segment = segment.replace("/", "\\").rsplit("\\", 1)[-1]
        if "_" in segment:
            base, suffix = segment.rsplit("_", 1)
            if len(suffix) >= 8 and suffix.isalnum():
                segment = base
        if segment.lower().endswith(".exe"):
            segment = segment[:-4]
        if "." in segment:
            parts = [p for p in segment.split(".") if p and p.lower() not in ("com", "org", "net", "app", "microsoft", "windows", "squirrel")]
            if parts:
                segment = parts[-1]
        segment = segment.replace("_", " ").replace("-", " ").strip()
        cleaned = sanitize_notification_text(segment, MAX_APP_NAME_LEN)
        if cleaned:
            return cleaned

    return "Windows"


class WindowsNotificationWatcher:
    """
    Observador de notificaciones de Windows sobre `wpndatabase.db` en modo estrictamente solo lectura.
    - Al inicializar registra el último `Id` existente para no reenviar notificaciones antiguas.
    - Deduplica notificaciones por `Id` y tolera bloqueos o ausencia de la BD sin lanzar errores.
    """

    def __init__(
        self,
        db_path: Optional[Path] = None,
        *,
        poll_interval: float = DEFAULT_POLL_INTERVAL_SECONDS,
        max_seen_ids: int = 2048,
        batch_limit: int = 50,
    ) -> None:
        self.db_path = Path(db_path) if db_path is not None else get_default_wpndatabase_path()
        self.poll_interval = max(0.2, float(poll_interval))
        self.max_seen_ids = max(64, int(max_seen_ids))
        self.batch_limit = max(1, min(200, int(batch_limit)))

        self._lock = threading.Lock()
        self._baseline_acquired = False
        self._last_seen_id = 0
        self._seen_ids_order: Deque[int] = deque()
        self._seen_ids_set: Set[int] = set()

    @property
    def last_seen_id(self) -> int:
        with self._lock:
            return self._last_seen_id

    @property
    def baseline_acquired(self) -> bool:
        with self._lock:
            return self._baseline_acquired

    def _open_readonly_connection(self) -> Optional[sqlite3.Connection]:
        if not self.db_path.exists() or not self.db_path.is_file():
            return None
        uri = f"{self.db_path.resolve().as_uri()}?mode=ro"
        conn = sqlite3.connect(
            uri,
            uri=True,
            timeout=SQLITE_TIMEOUT_SECONDS,
            check_same_thread=False,
        )
        try:
            conn.execute("PRAGMA query_only = ON")
            conn.execute(f"PRAGMA busy_timeout = {SQLITE_BUSY_TIMEOUT_MS}")
        except sqlite3.Error:
            # Algunos builds restringidos pueden rechazar PRAGMA; la conexión ya está en mode=ro
            logger.debug("No se pudieron aplicar PRAGMAs auxiliares en lectura de notificaciones.")
        return conn

    def _remember_seen_id(self, notif_id: int) -> bool:
        """Registra un ID ya procesado. Retorna False si ya existía (duplicado)."""
        if notif_id in self._seen_ids_set:
            return False
        self._seen_ids_set.add(notif_id)
        self._seen_ids_order.append(notif_id)
        while len(self._seen_ids_order) > self.max_seen_ids:
            evicted = self._seen_ids_order.popleft()
            self._seen_ids_set.discard(evicted)
        return True

    def initialize_baseline(self) -> int:
        """
        Registra el `MAX(Id)` actual de la base de datos para emitir únicamente notificaciones
        nuevas a partir de este momento. Nunca reenvía notificaciones históricas.
        """
        if not self.db_path.exists():
            with self._lock:
                self._baseline_acquired = True
                self._last_seen_id = 0
            return 0

        conn: Optional[sqlite3.Connection] = None
        try:
            conn = self._open_readonly_connection()
            if conn is None:
                return self.last_seen_id
            cur = conn.cursor()
            row = cur.execute("SELECT COALESCE(MAX(Id), 0) FROM Notification").fetchone()
            max_id = int(row[0]) if row and row[0] is not None else 0
            with self._lock:
                self._last_seen_id = max(self._last_seen_id, max_id)
                self._baseline_acquired = True
            return self.last_seen_id
        except (sqlite3.OperationalError, sqlite3.DatabaseError, OSError):
            logger.debug("BD de notificaciones de Windows temporalmente bloqueada o no disponible al inicializar.")
            return self.last_seen_id
        finally:
            if conn is not None:
                try:
                    conn.close()
                except sqlite3.Error:
                    logger.debug("Error menor cerrando conexión SQLite de notificaciones.")

    def _fetch_rows_since(self, conn: sqlite3.Connection, since_id: int) -> List[Tuple[object, ...]]:
        cur = conn.cursor()
        tables = {
            str(r[0])
            for r in cur.execute("SELECT name FROM sqlite_master WHERE type = 'table'").fetchall()
            if r and r[0]
        }
        if "Notification" not in tables:
            return []

        has_handler = "NotificationHandler" in tables
        has_assets = "HandlerAssets" in tables

        if has_handler and has_assets:
            query = (
                "SELECT n.Id, n.Payload, n.ArrivalTime, h.PrimaryId, "
                "(SELECT ha.AssetValue FROM HandlerAssets ha "
                " WHERE ha.HandlerId = n.HandlerId AND ha.AssetKey = 'DisplayName' LIMIT 1) "
                "FROM Notification n "
                "LEFT JOIN NotificationHandler h ON h.RecordId = n.HandlerId "
                "WHERE n.Id > ? AND LOWER(COALESCE(n.Type, '')) = 'toast' "
                "ORDER BY n.Id ASC LIMIT ?"
            )
            return list(cur.execute(query, (since_id, self.batch_limit)).fetchall())

        if has_handler:
            query = (
                "SELECT n.Id, n.Payload, n.ArrivalTime, h.PrimaryId, NULL "
                "FROM Notification n "
                "LEFT JOIN NotificationHandler h ON h.RecordId = n.HandlerId "
                "WHERE n.Id > ? AND LOWER(COALESCE(n.Type, '')) = 'toast' "
                "ORDER BY n.Id ASC LIMIT ?"
            )
            return list(cur.execute(query, (since_id, self.batch_limit)).fetchall())

        query = (
            "SELECT n.Id, n.Payload, n.ArrivalTime, NULL, NULL "
            "FROM Notification n "
            "WHERE n.Id > ? AND LOWER(COALESCE(n.Type, '')) = 'toast' "
            "ORDER BY n.Id ASC LIMIT ?"
        )
        return list(cur.execute(query, (since_id, self.batch_limit)).fetchall())

    def poll_new_notifications(self) -> List[WindowsNotification]:
        """
        Consulta de forma no bloqueante (solo lectura) nuevas notificaciones toast
        posteriores al último `Id` procesado. Retorna lista vacía si no hay cambios
        o si la base de datos está bloqueada/inexistente.
        """
        if not self.baseline_acquired:
            self.initialize_baseline()
            if not self.baseline_acquired:
                return []

        since_id = self.last_seen_id
        conn: Optional[sqlite3.Connection] = None
        try:
            conn = self._open_readonly_connection()
            if conn is None:
                return []
            rows = self._fetch_rows_since(conn, since_id)
        except (sqlite3.OperationalError, sqlite3.DatabaseError, OSError):
            logger.debug("Lectura de notificaciones omitida por bloqueo transitorio o BD no accesible.")
            return []
        finally:
            if conn is not None:
                try:
                    conn.close()
                except sqlite3.Error:
                    logger.debug("Error menor cerrando conexión SQLite de notificaciones.")

        if not rows:
            return []

        results: List[WindowsNotification] = []
        now_ts = int(time.time())

        with self._lock:
            for row in rows:
                try:
                    notif_id = int(row[0])
                except (TypeError, ValueError):
                    continue

                if notif_id > self._last_seen_id:
                    self._last_seen_id = notif_id

                if not self._remember_seen_id(notif_id):
                    continue

                raw_payload = row[1]
                raw_arrival = row[2]
                raw_primary_id = str(row[3]) if row[3] is not None else None
                raw_display_name = str(row[4]) if row[4] is not None else None

                title, body, attribution_hint = parse_toast_xml(raw_payload)
                if not title and not body:
                    continue

                app_name = resolve_app_display_name(
                    raw_display_name,
                    raw_primary_id,
                    attribution_hint=attribution_hint,
                )
                ts = windows_filetime_to_unix(
                    raw_arrival if isinstance(raw_arrival, int) else None,
                    fallback_now=now_ts,
                )
                results.append(
                    WindowsNotification(
                        id=notif_id,
                        app_name=app_name,
                        title=title,
                        body=body,
                        timestamp=ts,
                    )
                )

        return results
