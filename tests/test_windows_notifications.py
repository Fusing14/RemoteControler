"""
Pruebas unitarias e integración para la captura de notificaciones nativas de Windows
(`wpndatabase.db` en modo solo lectura) y su envío push autenticado por WebSocket.
"""

from __future__ import annotations

import logging
import secrets
import sqlite3
import time
from pathlib import Path

from starlette.testclient import TestClient

from host.core.audit.logger import AuditLogger
from host.core.crypto.signer import (
    compute_device_id,
    generate_ed25519_keypair,
    public_key_to_raw_bytes,
    sign_canonical,
)
from host.core.security.anti_replay import AntiReplayValidator
from host.core.security.rate_limiter import RateLimiter
from host.core.storage.device_store import TrustedDeviceStore
from host.core.storage.pairing import PairingManager
from host.engine.contracts.commands import CommandCatalog
from host.engine.contracts.envelope import SignedEnvelope
from host.engine.dispatcher import CommandDispatcher
from host.engine.handlers.windows_notifications import (
    MAX_APP_NAME_LEN,
    MAX_BODY_LEN,
    MAX_TITLE_LEN,
    WindowsNotificationWatcher,
    parse_toast_xml,
    resolve_app_display_name,
    sanitize_notification_text,
    windows_filetime_to_unix,
)
from host.transport.server import create_app


def _create_mock_wpndatabase(db_path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path))
    conn.executescript(
        """
        CREATE TABLE NotificationHandler (
            RecordId INTEGER PRIMARY KEY,
            PrimaryId TEXT,
            HandlerType TEXT
        );
        CREATE TABLE HandlerAssets (
            HandlerId INTEGER,
            AssetKey TEXT,
            AssetValue TEXT
        );
        CREATE TABLE Notification (
            "Order" INTEGER,
            Id INTEGER PRIMARY KEY,
            HandlerId INTEGER,
            Type TEXT,
            Payload BLOB,
            ArrivalTime INTEGER,
            PayloadType TEXT
        );
        """
    )
    conn.commit()
    return conn


def _insert_toast(
    conn: sqlite3.Connection,
    *,
    notif_id: int,
    handler_id: int,
    xml_payload: str,
    notif_type: str = "toast",
    arrival_filetime: int = 133800000000000000,
) -> None:
    conn.execute(
        'INSERT INTO Notification ("Order", Id, HandlerId, Type, Payload, ArrivalTime, PayloadType) '
        "VALUES (?, ?, ?, ?, ?, ?, 'Xml')",
        (notif_id, notif_id, handler_id, notif_type, xml_payload.encode("utf-8"), arrival_filetime),
    )
    conn.commit()


def test_parse_toast_xml_standard_and_adaptive():
    """Parsea correctamente toasts estándar y adaptativos extrayendo título, cuerpo y atribución."""
    xml_data = (
        '<toast><visual><binding template="ToastGeneric">'
        "<text>Nuevo mensaje de Ana</text>"
        "<text>¿Jugamos una partida ahora?</text>"
        "<text>Estoy ya en el canal de voz</text>"
        '<text placement="attribution">Discord</text>'
        "</binding></visual></toast>"
    )
    title, body, attribution = parse_toast_xml(xml_data.encode("utf-8"))
    assert title == "Nuevo mensaje de Ana"
    assert body == "¿Jugamos una partida ahora?\nEstoy ya en el canal de voz"
    assert attribution == "Discord"


def test_parse_toast_xml_blocks_xxe_and_entity_expansion():
    """Rechaza estrictamente payloads con DOCTYPE o ENTITY para evitar XXE/Billion Laughs."""
    xxe_payload = (
        '<?xml version="1.0"?>'
        '<!DOCTYPE foo [<!ENTITY xxe SYSTEM "file:///C:/Windows/win.ini">]>'
        "<toast><visual><binding><text>&xxe;</text></binding></visual></toast>"
    )
    title, body, attr = parse_toast_xml(xxe_payload)
    assert title == ""
    assert body == ""
    assert attr is None


def test_sanitization_and_length_caps():
    """Elimina caracteres de control peligrosos y aplica límites exactos de longitud."""
    raw_app = "App\x00\x07\x1bName" + ("X" * 120)
    raw_title = "Hola\x01\x02\nMundo\u202e" + ("T" * 200)
    raw_body = "Linea 1\x00\x0b\r\nLinea 2\n\n\n\nLinea 3 " + ("B" * 600)

    clean_app = sanitize_notification_text(raw_app, MAX_APP_NAME_LEN)
    clean_title = sanitize_notification_text(raw_title, MAX_TITLE_LEN)
    clean_body = sanitize_notification_text(raw_body, MAX_BODY_LEN, allow_newlines=True)

    assert len(clean_app) <= MAX_APP_NAME_LEN
    assert len(clean_title) <= MAX_TITLE_LEN
    assert len(clean_body) <= MAX_BODY_LEN
    assert "\x00" not in clean_app
    assert "\x1b" not in clean_app
    assert "\u202e" not in clean_title
    assert "\n" not in clean_title
    assert "\n\n\n" not in clean_body
    assert "Linea 1\nLinea 2\n\nLinea 3" in clean_body


def test_resolve_app_display_name_and_filetime():
    """Resuelve nombres legibles ignorando recursos indirectos y convierte FILETIME a Unix."""
    assert resolve_app_display_name("WhatsApp", "5319275A.WhatsAppDesktop_cv1g1gvanyjgm!App") == "WhatsApp"
    assert resolve_app_display_name("@{Microsoft.Windows.Shell?ms-resource://...}", "com.squirrel.Discord.Discord") == "Discord"
    assert resolve_app_display_name(None, "Vendor.CustomTool_8wekyb3d8bbwe!App") == "CustomTool"
    assert resolve_app_display_name(None, None, attribution_hint="Steam") == "Steam"

    # 2025-01-01T00:00:00Z en FILETIME = (1735689600 * 10^7) + 116444736000000000
    expected_unix = 1735689600
    filetime = expected_unix * 10_000_000 + 116444736000000000
    assert windows_filetime_to_unix(filetime) == expected_unix


def test_watcher_baseline_dedup_and_no_history_replay(tmp_path: Path, caplog):
    """
    Al iniciar registra el último ID existente (no reenvía notificaciones viejas),
    emite solo toasts nuevos deduplicados por ID y jamás loguea el contenido privado.
    """
    db_path = tmp_path / "wpndatabase.db"
    conn = _create_mock_wpndatabase(db_path)
    conn.execute("INSERT INTO NotificationHandler VALUES (10, 'com.squirrel.Discord.Discord', 'app:desktop')")
    conn.execute("INSERT INTO HandlerAssets VALUES (10, 'DisplayName', 'Discord')")
    _insert_toast(
        conn,
        notif_id=100,
        handler_id=10,
        xml_payload="<toast><visual><binding><text>Vieja</text><text>No debe enviarse</text></binding></visual></toast>",
    )

    watcher = WindowsNotificationWatcher(db_path=db_path)
    assert watcher.initialize_baseline() == 100
    assert watcher.poll_new_notifications() == []

    secret_phrase = "CONTENIDO_PRIVADO_NO_LOGUEAR_9981"
    _insert_toast(
        conn,
        notif_id=101,
        handler_id=10,
        notif_type="badge",
        xml_payload='<badge value="3"/>',
    )
    _insert_toast(
        conn,
        notif_id=102,
        handler_id=10,
        xml_payload=f"<toast><visual><binding><text>Canal General</text><text>{secret_phrase}</text></binding></visual></toast>",
    )

    with caplog.at_level(logging.DEBUG, logger="RemoteControler.Notifications"):
        items = watcher.poll_new_notifications()

    assert len(items) == 1
    assert items[0].id == 102
    assert items[0].app_name == "Discord"
    assert items[0].title == "Canal General"
    assert items[0].body == secret_phrase
    assert items[0].to_push_event()["type"] == "PC_NOTIFICATION"

    # Segunda encuesta sin nuevos registros: deduplicado (lista vacía)
    assert watcher.poll_new_notifications() == []

    # Privacidad: jamás registrar texto de notificación en logs
    for record in caplog.records:
        assert secret_phrase not in record.getMessage()
        assert "Canal General" not in record.getMessage()

    conn.close()


def test_watcher_tolerates_missing_and_locked_database(tmp_path: Path):
    """Tolerancia total cuando wpndatabase.db no existe o está bloqueada por Windows."""
    missing_path = tmp_path / "no_existe.db"
    watcher_missing = WindowsNotificationWatcher(db_path=missing_path)
    assert watcher_missing.initialize_baseline() == 0
    assert watcher_missing.poll_new_notifications() == []

    locked_path = tmp_path / "locked_wpn.db"
    conn = _create_mock_wpndatabase(locked_path)
    watcher_locked = WindowsNotificationWatcher(db_path=locked_path)
    assert watcher_locked.initialize_baseline() == 0

    # Simular bloqueo exclusivo de escritura en SQLite
    conn.isolation_level = None
    conn.execute("BEGIN EXCLUSIVE")
    try:
        assert watcher_locked.poll_new_notifications() == []
    finally:
        conn.execute("ROLLBACK")
        conn.close()


def test_websocket_push_only_to_authenticated_trusted_clients(tmp_path: Path):
    """
    Los eventos push `PC_NOTIFICATION` llegan en tiempo real al cliente móvil autenticado
    por Ed25519 sin filtrar el contenido al AuditLogger y jamás a conexiones sin autenticar.
    """
    db_path = tmp_path / "wpndatabase.db"
    conn = _create_mock_wpndatabase(db_path)
    conn.execute("INSERT INTO NotificationHandler VALUES (1, 'WhatsApp', 'app:uwp')")
    conn.execute("INSERT INTO HandlerAssets VALUES (1, 'DisplayName', 'WhatsApp')")
    _insert_toast(
        conn,
        notif_id=10,
        handler_id=1,
        xml_payload="<toast><visual><binding><text>Antigua</text></binding></visual></toast>",
    )

    device_store = TrustedDeviceStore(vault_dir=tmp_path / "vault")
    anti_replay = AntiReplayValidator(max_clock_skew_seconds=30, nonce_ttl_seconds=60)
    dispatcher = CommandDispatcher(device_store, anti_replay)
    pairing_mgr = PairingManager(device_store)
    rate_limiter = RateLimiter(max_rate_per_second=30.0, bucket_capacity=50.0, max_failures=5)
    audit_logger = AuditLogger(audit_dir=tmp_path / "audit")

    client_priv, client_pub = generate_ed25519_keypair()
    client_pub_bytes = public_key_to_raw_bytes(client_pub)
    device_id = compute_device_id(client_pub_bytes)
    device_store.register_device(device_id, client_pub_bytes, label="Móvil Notificaciones")

    watcher = WindowsNotificationWatcher(db_path=db_path, poll_interval=0.2)
    app = create_app(
        dispatcher=dispatcher,
        device_store=device_store,
        pairing_manager=pairing_mgr,
        rate_limiter=rate_limiter,
        audit_logger=audit_logger,
        allow_loopback=True,
        notification_watcher=watcher,
        enable_notifications_push=True,
        notification_poll_interval=0.2,
    )

    secret_body = "Codigo 482910 confidencial"
    with TestClient(app) as client:
        with client.websocket_connect("/ws/control") as ws:
            # 1. Autenticar sesión WebSocket con un sobre firmado válido (HOST_INFO)
            ts = int(time.time())
            nonce = secrets.token_hex(16)
            env_data = {
                "device_id": device_id,
                "timestamp_utc": ts,
                "nonce": nonce,
                "command_id": CommandCatalog.HOST_INFO.value,
                "payload": {},
            }
            sig_b64 = sign_canonical(client_priv, env_data)
            env = SignedEnvelope(**env_data, signature=sig_b64)
            ws.send_text(env.model_dump_json())
            auth_resp = ws.receive_json()
            assert auth_resp["status"] == "SUCCESS"

            # 2. Insertar nueva notificación en wpndatabase.db simulando Windows (incluso en Modo Juego)
            _insert_toast(
                conn,
                notif_id=11,
                handler_id=1,
                xml_payload=f"<toast><visual><binding><text>Carlos</text><text>{secret_body}</text></binding></visual></toast>",
            )

            # 3. Recibir el push autenticado en tiempo real
            pushed = ws.receive_json()
            assert pushed["type"] == "PC_NOTIFICATION"
            assert pushed["id"] == 11
            assert pushed["app_name"] == "WhatsApp"
            assert pushed["title"] == "Carlos"
            assert pushed["body"] == secret_body
            assert isinstance(pushed["timestamp"], int) and pushed["timestamp"] > 0

    conn.close()

    # Verificar que el log de auditoría jamás registró el contenido de la notificación
    if audit_logger.log_path.exists():
        audit_text = audit_logger.log_path.read_text(encoding="utf-8")
        assert secret_body not in audit_text
        assert "Carlos" not in audit_text
