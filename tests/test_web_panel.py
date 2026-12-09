"""
Pruebas integrales de seguridad Zero-Trust y funcionalidad para el Panel Web Local
(`127.0.0.1`), la protección anti-DNS-Rebinding / CSRF, el aislamiento de secretos
y el icono de bandeja del sistema (`host/ui/tray.py`).
"""

from __future__ import annotations

import base64
import json
from pathlib import Path
from unittest.mock import patch

import pytest
from starlette.testclient import TestClient

from host.core.audit.logger import AuditLogger
from host.core.crypto.signer import (
    compute_device_id,
    generate_ed25519_keypair,
    public_key_to_raw_bytes,
    sign_canonical,
)
from host.core.security.anti_replay import AntiReplayValidator
from host.core.storage.device_store import TrustedDeviceStore
from host.core.storage.host_config import HostConfig
from host.core.storage.pairing import PairingManager
from host.core.updater import (
    UpdateDirtyTreeError,
    UpdateExecutionError,
    UpdateRateLimitError,
    UpdateSecurityError,
    _sanitize_release_notes,
    check_for_host_update,
)
from host.engine.contracts.commands import CommandCatalog
from host.engine.contracts.envelope import SignedEnvelope
from host.engine.dispatcher import CommandDispatcher, ExecutionStatus
from host.engine.handlers.discord_rpc import (
    DiscordRpcError,
    _rpc_client,
    set_discord_rpc_credentials,
)
from host.engine.handlers.spotify_controller import (
    SpotifyControllerError,
    set_spotify_credentials,
)
from host.ui.tray import HostTrayApplication, build_tray_icon_image
from host.ui.web_panel import (
    HostServerController,
    SESSION_COOKIE_NAME,
    create_web_panel_app,
    pick_available_loopback_port,
)


@pytest.fixture
def isolated_panel_env(tmp_path: Path, monkeypatch):
    """Entorno completamente aislado en directorio temporal para probar el Panel Web."""
    vault_dir = tmp_path / "vault"
    audit_dir = tmp_path / "audit"
    cfg_path = tmp_path / "host_config.json"

    discord_cfg_path = tmp_path / "discord_rpc.dat"
    discord_stream_path = tmp_path / "discord_stream.json"
    spotify_cfg_path = tmp_path / "spotify_creds.dat"
    pin_path = tmp_path / "unlock_pin.dat"

    monkeypatch.setattr("host.engine.handlers.discord_rpc.get_discord_config_path", lambda: discord_cfg_path)
    monkeypatch.setattr("host.engine.handlers.discord_rpc.get_discord_stream_config_path", lambda: discord_stream_path)
    monkeypatch.setattr("host.engine.handlers.spotify_controller.get_spotify_config_path", lambda: spotify_cfg_path)
    monkeypatch.setattr("host.engine.handlers.unlock.get_pin_file_path", lambda: pin_path)

    config = HostConfig(config_file=cfg_path)
    config.set("dev_mode", True)
    config.set("port", 8443)

    device_store = TrustedDeviceStore(vault_dir=vault_dir)
    pairing_mgr = PairingManager(device_store)
    audit_logger = AuditLogger(audit_dir=audit_dir)

    controller = HostServerController(
        config=config,
        device_store=device_store,
        pairing_manager=pairing_mgr,
        audit_logger=audit_logger,
        dev_mode=True,
        auto_start_wss=False,
    )

    bound_port = 8765
    token = "test_ephemeral_bootstrap_token_32bytes_ok"
    app = create_web_panel_app(
        controller,
        bound_port=bound_port,
        session_token=token,
    )
    client = TestClient(app, base_url=f"http://127.0.0.1:{bound_port}")

    yield {
        "app": app,
        "client": client,
        "controller": controller,
        "device_store": device_store,
        "audit_logger": audit_logger,
        "token": token,
        "bound_port": bound_port,
    }

    controller.shutdown()


def _authenticate_client(client: TestClient, token: str) -> None:
    """Ejecuta el handshake de token efímero -> redirección limpia + cookie HttpOnly; SameSite=Strict."""
    resp = client.get(f"/?token={token}", follow_redirects=False)
    assert resp.status_code == 302
    assert resp.headers["location"] == "/"

    set_cookie = resp.headers.get("set-cookie", "")
    assert f"{SESSION_COOKIE_NAME}=" in set_cookie
    assert "httponly" in set_cookie.lower()
    assert "samesite=strict" in set_cookie.lower()


def test_unauthenticated_requests_rejected_401(isolated_panel_env):
    """Todas las rutas /api/*, estáticos y raíz sin sesión válida deben devolver 401."""
    client: TestClient = isolated_panel_env["client"]

    assert client.get("/").status_code == 401
    assert client.get("/static/app.js").status_code == 401
    assert client.get("/api/status").status_code == 401
    assert client.get("/api/config").status_code == 401
    assert client.post("/api/config", json={}).status_code == 401
    assert client.get("/api/devices").status_code == 401
    assert client.post("/api/pairing/qr", json={}).status_code == 401
    assert client.post("/api/server/retry").status_code == 401
    assert client.post("/api/discord/authorize").status_code == 401
    assert client.post("/api/spotify/authorize").status_code == 401
    assert client.get("/api/update/check").status_code == 401
    assert client.post("/api/update/apply").status_code == 401
    assert client.get("/api/logs").status_code == 401

    # Token inválido en query param debe devolver 403 y no establecer cookie
    bad_resp = client.get("/?token=invalid_attacker_token", follow_redirects=False)
    assert bad_resp.status_code == 403
    assert SESSION_COOKIE_NAME not in bad_resp.headers.get("set-cookie", "")


def test_dns_rebinding_external_host_and_csrf_origin_rejected(isolated_panel_env):
    """Rechaza con 403 cualquier cabecera Host externa (DNS Rebinding) y Origin malicioso (CSRF)."""
    client: TestClient = isolated_panel_env["client"]
    token: str = isolated_panel_env["token"]
    _authenticate_client(client, token)

    for evil_host in ("evil.example.com:8765", "100.64.0.10:8765", "192.168.1.20:8765", "127.0.0.1:9999"):
        resp = client.get("/api/status", headers={"host": evil_host})
        assert resp.status_code == 403
        assert resp.json()["error"] == "Forbidden Host"

    # localhost:<port> sí está autorizado
    ok_local = client.get("/api/status", headers={"host": "localhost:8765"})
    assert ok_local.status_code == 200

    # Petición mutadora con Origin externo debe bloquearse (anti-CSRF)
    csrf_resp = client.post(
        "/api/server/retry",
        headers={"origin": "https://attacker.invalid"},
    )
    assert csrf_resp.status_code == 403
    assert csrf_resp.json()["error"] == "Forbidden Origin"


def test_ephemeral_token_sets_secure_cookie_and_serves_offline_assets(isolated_panel_env):
    """El token efímero emite cookie HttpOnly; SameSite=Strict, limpia URL y sirve la UI offline."""
    client: TestClient = isolated_panel_env["client"]
    token: str = isolated_panel_env["token"]

    _authenticate_client(client, token)

    index_resp = client.get("/")
    assert index_resp.status_code == 200
    assert "SecureDeck" in index_resp.text
    assert "default-src 'self'" in index_resp.headers.get("content-security-policy", "")
    assert index_resp.headers.get("x-frame-options") == "DENY"
    assert index_resp.headers.get("cache-control") == "no-store"

    assert client.get("/static/styles.css").status_code == 200
    assert client.get("/static/app.js").status_code == 200
    # Path traversal o archivo no whitelisted bloqueado
    assert client.get("/static/index.html").status_code == 404
    assert client.get("/static/..%2Fweb_panel.py").status_code == 404


def test_config_api_never_leaks_plaintext_secrets_and_persists_settings(isolated_panel_env):
    """
    `/api/config` jamás filtra tokens, client_secret ni PINs en texto plano;
    solo devuelve indicadores booleanos `configured: true/false`.
    """
    client: TestClient = isolated_panel_env["client"]
    token: str = isolated_panel_env["token"]
    audit_logger: AuditLogger = isolated_panel_env["audit_logger"]
    _authenticate_client(client, token)

    discord_secret = "DISCORD_SUPER_SECRET_VALUE_9911"
    spotify_secret = "SPOTIFY_SUPER_SECRET_VALUE_8822"
    unlock_pin = "847291"

    with patch("host.ui.web_panel.enable_autostart", return_value=True), \
         patch("host.ui.web_panel.disable_autostart", return_value=True), \
         patch("host.ui.web_panel.is_autostart_enabled", return_value=True):
        post_resp = client.post(
            "/api/config",
            json={
                "network": {"dev_mode": True, "port": 8443, "auto_start": True},
                "discord": {
                    "client_id": "123456789012345678",
                    "client_secret": discord_secret,
                    "stream_hotkey": "Ctrl+Shift+F10",
                    "preferred_quality": "1080p",
                    "preferred_fps": 60,
                    "stream_audio": True,
                },
                "spotify": {
                    "client_id": "spotify_client_id_test",
                    "client_secret": spotify_secret,
                },
                "security": {
                    "unlock_pin": unlock_pin,
                },
            },
        )
        assert post_resp.status_code == 200
        post_text = json.dumps(post_resp.json())
        assert discord_secret not in post_text
        assert spotify_secret not in post_text
        assert unlock_pin not in post_text

        get_resp = client.get("/api/config")
        assert get_resp.status_code == 200
        cfg = get_resp.json()
        raw_cfg = json.dumps(cfg)

        # Cero secretos filtrados
        assert discord_secret not in raw_cfg
        assert spotify_secret not in raw_cfg
        assert unlock_pin not in raw_cfg
        assert "123456789012345678" not in raw_cfg
        assert "spotify_client_id_test" not in raw_cfg

        # Solo flags booleanos y ajustes no secretos
        assert cfg["discord"]["configured"] is True
        assert cfg["discord"]["has_client_secret"] is True
        assert cfg["discord"]["stream_hotkey"] == "ctrl+shift+f10"
        assert cfg["spotify"]["configured"] is True
        assert cfg["spotify"]["has_client_secret"] is True
        assert cfg["security"]["unlock_pin_configured"] is True

    # Verificar extra="forbid" en POST /api/config
    extra_resp = client.post("/api/config", json={"unknown_section": {"foo": "bar"}})
    assert extra_resp.status_code == 422

    # Verificar que los logs de auditoría tampoco contienen secretos
    logs_resp = client.get("/api/logs?limit=100")
    assert logs_resp.status_code == 200
    logs_text = json.dumps(logs_resp.json())
    assert discord_secret not in logs_text
    assert spotify_secret not in logs_text
    assert unlock_pin not in logs_text
    assert audit_logger.log_path.exists()


def test_pairing_qr_and_devices_list_and_revoke(isolated_panel_env):
    """Genera QR PNG válido en base64, lista móviles vinculados y permite revocarlos."""
    client: TestClient = isolated_panel_env["client"]
    token: str = isolated_panel_env["token"]
    store: TrustedDeviceStore = isolated_panel_env["device_store"]
    _authenticate_client(client, token)

    # 1. Generar QR de emparejamiento
    qr_resp = client.post("/api/pairing/qr", json={"ttl_seconds": 180})
    assert qr_resp.status_code == 200
    qr_data = qr_resp.json()
    assert qr_data["endpoint"] == "127.0.0.1:8443"
    assert qr_data["ttl_seconds"] == 180
    assert qr_data["expires_at"] > 0
    png_bytes = base64.b64decode(qr_data["qr_png_base64"])
    assert png_bytes.startswith(b"\x89PNG\r\n\x1a\n")

    # 2. Registrar dispositivo móvil y verificar listado
    _, pub = generate_ed25519_keypair()
    pub_bytes = public_key_to_raw_bytes(pub)
    dev_id = compute_device_id(pub_bytes)
    store.register_device(dev_id, pub_bytes, label="Pixel 9 Pro")

    list_resp = client.get("/api/devices")
    assert list_resp.status_code == 200
    assert list_resp.json()["count"] == 1
    assert list_resp.json()["devices"][0]["device_id"] == dev_id
    assert list_resp.json()["devices"][0]["label"] == "Pixel 9 Pro"

    # 3. Revocar dispositivo y confirmar eliminación
    del_resp = client.delete(f"/api/devices/{dev_id}")
    assert del_resp.status_code == 200
    assert del_resp.json()["status"] == "REVOKED"
    assert not store.is_device_trusted(dev_id)

    # Revocación repetida -> 404; ID malformado -> 400
    assert client.delete(f"/api/devices/{dev_id}").status_code == 404
    assert client.delete("/api/devices/not-a-sha256").status_code == 400


def test_tray_icon_and_loopback_port_and_graceful_degradation(isolated_panel_env):
    """El icono de bandeja se renderiza con Pillow, el panel enlaza solo a 127.0.0.1 y degrada sin pystray."""
    img = build_tray_icon_image(64)
    assert img.size == (64, 64)
    assert img.mode == "RGBA"

    free_port = pick_available_loopback_port(0)
    assert 1024 <= free_port <= 65535

    controller: HostServerController = isolated_panel_env["controller"]
    opened_urls: list[str] = []
    tray_app = HostTrayApplication(
        controller=controller,
        web_port=free_port,
        open_browser_on_start=False,
        browser_opener=lambda url: opened_urls.append(url) or True,
    )
    assert tray_app.panel_server.host == "127.0.0.1"
    assert tray_app.authenticated_panel_url.startswith(f"http://127.0.0.1:{tray_app.panel_server.port}/?token=")
    assert tray_app.open_web_panel() is True
    assert len(opened_urls) == 1
    tray_app.request_exit()


def test_server_retry_reports_tailscale_waiting_without_crashing_panel(isolated_panel_env):
    """Aunque falle Tailscale, el Panel Web sigue respondiendo y `/api/server/retry` reporta el diagnóstico."""
    client: TestClient = isolated_panel_env["client"]
    token: str = isolated_panel_env["token"]
    controller: HostServerController = isolated_panel_env["controller"]
    _authenticate_client(client, token)

    controller.dev_mode = False
    with patch("host.transport.network_utils.get_tailscale_ip", return_value=None), \
         patch("host.ui.web_panel.get_tailscale_ip", return_value=None):
        retry_resp = client.post("/api/server/retry")
        assert retry_resp.status_code == 200
        body = retry_resp.json()
        assert body["server"]["state"] == "waiting_tailscale"
        assert body["server"]["waiting_for_tailscale"] is True
        assert body["server"]["error_kind"] == "TAILSCALE_DISCONNECTED"
        assert body["tailscale"]["connected"] is False

    controller.stop_server()


def test_web_panel_blocks_cross_site_fetch_foreign_referer_oversize_and_inline_styles(isolated_panel_env):
    """Bloquea Sec-Fetch-Site cross-site, Referer externo, cuerpos >64KB y evita estilos inline en 401/403."""
    client: TestClient = isolated_panel_env["client"]
    token: str = isolated_panel_env["token"]

    # Páginas 401/403 deben cumplir estrictamente CSP (sin atributos style inline)
    unauth_root = client.get("/")
    assert unauth_root.status_code == 401
    assert "style=" not in unauth_root.text
    bad_tok = client.get("/?token=invalid_token_xyz")
    assert bad_tok.status_code == 403
    assert "style=" not in bad_tok.text

    _authenticate_client(client, token)

    # Sec-Fetch-Site: cross-site en mutación -> 403
    r_sfs = client.post("/api/server/retry", headers={"Sec-Fetch-Site": "cross-site"})
    assert r_sfs.status_code == 403

    # Referer externo sin Origin -> 403
    r_ref = client.post("/api/server/retry", headers={"Referer": "https://evil.example/csrf.html"})
    assert r_ref.status_code == 403

    # Content-Length > 64 KB -> 413
    r_big = client.post("/api/config", content=b"{}", headers={"Content-Length": "70000"})
    assert r_big.status_code == 413


def test_discord_and_spotify_authorize_endpoints_zero_trust_and_flows(isolated_panel_env):
    """
    Verifica seguridad Zero-Trust (401/403 cross-site/Origin/Referer) y flujos completos
    de autorización OAuth/RPC para `POST /api/discord/authorize` y `POST /api/spotify/authorize`,
    sin filtrar jamás secretos ni tokens.
    """
    client: TestClient = isolated_panel_env["client"]
    token: str = isolated_panel_env["token"]

    # Sin sesión -> 401
    assert client.post("/api/discord/authorize").status_code == 401
    assert client.post("/api/spotify/authorize").status_code == 401

    _authenticate_client(client, token)

    # UI sirve los botones de autorización
    html = client.get("/").text
    assert "btnAuthorizeDiscord" in html
    assert "btnAuthorizeSpotify" in html
    assert "Autorizar / Conectar Discord" in html
    assert "Autorizar / Conectar Spotify" in html

    # Bloqueo anti-CSRF / cross-site en ambos endpoints
    for endpoint in ("/api/discord/authorize", "/api/spotify/authorize"):
        assert client.post(endpoint, headers={"Sec-Fetch-Site": "cross-site"}).status_code == 403
        assert client.post(endpoint, headers={"Origin": "https://evil.example"}).status_code == 403
        assert client.post(endpoint, headers={"Referer": "https://evil.example/page"}).status_code == 403
        assert client.post(endpoint, headers={"Host": "evil.example:8765"}).status_code == 403

    # 1. Sin credenciales guardadas -> respuesta legible sin llamar a helpers externos
    with patch("host.ui.web_panel.authorize_discord_rpc") as mock_dc_auth, \
         patch("host.ui.web_panel.authorize_spotify_oauth2") as mock_sp_auth:
        dc_missing = client.post("/api/discord/authorize")
        assert dc_missing.status_code == 200
        assert dc_missing.json()["ok"] is False
        assert "Client ID" in dc_missing.json()["message"]
        mock_dc_auth.assert_not_called()

        sp_missing = client.post("/api/spotify/authorize")
        assert sp_missing.status_code == 200
        assert sp_missing.json()["ok"] is False
        assert "Client ID" in sp_missing.json()["message"]
        mock_sp_auth.assert_not_called()

    # Guardar credenciales cifradas en DPAPI vía /api/config
    dc_secret = "DISCORD_AUTH_TEST_SECRET_7788"
    sp_secret = "SPOTIFY_AUTH_TEST_SECRET_9900"
    cfg_resp = client.post(
        "/api/config",
        json={
            "discord": {
                "client_id": "112233445566778899",
                "client_secret": dc_secret,
            },
            "spotify": {
                "client_id": "spotify_id_123456",
                "client_secret": sp_secret,
            },
        },
    )
    assert cfg_resp.status_code == 200

    # 2. Discord cerrado -> indica abrir Discord Desktop
    with patch("host.ui.web_panel.is_discord_process_running", return_value=False), \
         patch("host.ui.web_panel.authorize_discord_rpc") as mock_dc_auth:
        dc_closed = client.post("/api/discord/authorize")
        assert dc_closed.status_code == 200
        body = dc_closed.json()
        assert body["ok"] is False
        assert body["discord_running"] is False
        assert "Discord" in body["message"]
        mock_dc_auth.assert_not_called()

    # 3a. Si authorize_discord_rpc retorna sin persistir token en DPAPI -> debe responder ok: False
    with patch("host.ui.web_panel.is_discord_process_running", return_value=True), \
         patch(
             "host.ui.web_panel.authorize_discord_rpc",
             return_value={"status": "success", "authorized": True, "username": "MarcoDev"},
         ):
        dc_unpersisted = client.post("/api/discord/authorize")
        assert dc_unpersisted.status_code == 200
        assert dc_unpersisted.json()["ok"] is False
        assert dc_unpersisted.json()["oauth_authorized"] is False

    # 3b. Discord abierto y autorización exitosa con persistencia real en DPAPI -> cero secretos en respuesta/logs
    dc_access_tok = "dc_live_access_token_secret_9876"

    def _fake_dc_auth(client_id, client_secret, redirect_uri, timeout_seconds=45.0):
        set_discord_rpc_credentials(
            client_id=client_id,
            client_secret=client_secret,
            access_token=dc_access_tok,
            refresh_token="dc_live_refresh_token_secret_5432",
            redirect_uri=redirect_uri,
        )
        return {"status": "success", "authorized": True, "username": "MarcoDev"}

    with patch("host.ui.web_panel.is_discord_process_running", return_value=True), \
         patch("host.ui.web_panel.authorize_discord_rpc", side_effect=_fake_dc_auth) as mock_dc_auth, \
         patch("host.ui.web_panel.reload_discord_rpc_client", return_value=True) as mock_dc_reload:
        dc_ok = client.post("/api/discord/authorize")
        assert dc_ok.status_code == 200
        body = dc_ok.json()
        assert body["ok"] is True
        assert body["authorized"] is True
        assert body["oauth_authorized"] is True
        assert body["hot_reloaded"] is True
        assert body["username"] == "MarcoDev"
        assert dc_secret not in json.dumps(body)
        assert dc_access_tok not in json.dumps(body)
        mock_dc_auth.assert_called_once()
        mock_dc_reload.assert_called_once_with(prewarm=True)
        call_kwargs = mock_dc_auth.call_args.kwargs
        assert call_kwargs["client_id"] == "112233445566778899"
        assert call_kwargs["client_secret"] == dc_secret

    # 4. Discord error controlado (timeout / rechazo en ventana de Discord)
    with patch("host.ui.web_panel.is_discord_process_running", return_value=True), \
         patch(
             "host.ui.web_panel.authorize_discord_rpc",
             side_effect=DiscordRpcError("Tiempo agotado esperando confirmación."),
         ):
        dc_err = client.post("/api/discord/authorize")
        assert dc_err.status_code == 200
        body = dc_err.json()
        assert body["ok"] is False
        assert body["authorized"] is False
        assert "Discord" in body["message"]

    # 5a. Si authorize_spotify_oauth2 retorna sin persistir token en DPAPI -> debe responder ok: False
    with patch(
        "host.ui.web_panel.authorize_spotify_oauth2",
        return_value={"authorized": True, "display_name": "TestUser Spotify"},
    ):
        sp_unpersisted = client.post("/api/spotify/authorize")
        assert sp_unpersisted.status_code == 200
        assert sp_unpersisted.json()["ok"] is False
        assert sp_unpersisted.json()["oauth_authorized"] is False

    # 5b. Spotify autorización OAuth2 exitosa con persistencia real en DPAPI (open_browser=True)
    sp_access_tok = "sp_live_access_token_secret_4321"

    def _fake_sp_auth(client_id, client_secret, redirect_uri, timeout_seconds=90.0, open_browser=True):
        set_spotify_credentials(
            client_id=client_id,
            client_secret=client_secret,
            redirect_uri=redirect_uri,
            access_token=sp_access_tok,
            refresh_token="sp_live_refresh_token_secret_8765",
        )
        return {"authorized": True, "display_name": "TestUser Spotify"}

    with patch("host.ui.web_panel.authorize_spotify_oauth2", side_effect=_fake_sp_auth) as mock_sp_auth:
        sp_ok = client.post("/api/spotify/authorize")
        assert sp_ok.status_code == 200
        body = sp_ok.json()
        assert body["ok"] is True
        assert body["authorized"] is True
        assert body["oauth_authorized"] is True
        assert body["hot_reloaded"] is True
        assert body["display_name"] == "TestUser Spotify"
        assert sp_secret not in json.dumps(body)
        assert sp_access_tok not in json.dumps(body)
        mock_sp_auth.assert_called_once()
        call_kwargs = mock_sp_auth.call_args.kwargs
        assert call_kwargs["client_id"] == "spotify_id_123456"
        assert call_kwargs["client_secret"] == sp_secret
        assert call_kwargs["open_browser"] is True

    # 6. Spotify error controlado
    with patch(
        "host.ui.web_panel.authorize_spotify_oauth2",
        side_effect=SpotifyControllerError("Puerto 8888 ocupado."),
    ):
        sp_err = client.post("/api/spotify/authorize")
        assert sp_err.status_code == 200
        body = sp_err.json()
        assert body["ok"] is False
        assert "8888" in body["message"]

    # Verificar que los logs de auditoría nunca filtran secretos ni tokens
    logs_text = json.dumps(client.get("/api/logs?limit=100").json())
    assert dc_secret not in logs_text
    assert sp_secret not in logs_text
    assert dc_access_tok not in logs_text
    assert sp_access_tok not in logs_text
    assert "DISCORD_OAUTH_AUTHORIZED" in logs_text
    assert "SPOTIFY_OAUTH_AUTHORIZED" in logs_text


def test_host_update_check_apply_concurrency_and_zero_trust(isolated_panel_env, tmp_path: Path):
    """
    Verifica seguridad Zero-Trust (401/403 cross-site/Origin/Referer/Host), comprobación
    con/sin actualización, aplicación controlada con auditoría HMAC, protección anti-concurrencia
    (`_update_lock` -> 409) y sanitización de notas de release.
    """
    client: TestClient = isolated_panel_env["client"]
    token: str = isolated_panel_env["token"]
    controller: HostServerController = isolated_panel_env["controller"]

    # Sin sesión -> 401
    assert client.get("/api/update/check").status_code == 401
    assert client.post("/api/update/apply").status_code == 401

    _authenticate_client(client, token)

    # UI contiene la tarjeta y botones de actualización sin estilos inline
    html = client.get("/").text
    assert "cardHostUpdate" in html
    assert "btnCheckHostUpdate" in html
    assert "btnApplyHostUpdate" in html
    assert "Comprobar actualización" in html
    assert "Actualizar Host ahora" in html
    assert "style=" not in html

    # Protección Zero-Trust (DNS Rebinding / CSRF / cross-site)
    assert client.get("/api/update/check", headers={"Host": "evil.example:8765"}).status_code == 403
    assert client.post("/api/update/apply", headers={"Sec-Fetch-Site": "cross-site"}).status_code == 403
    assert client.post("/api/update/apply", headers={"Origin": "https://evil.example"}).status_code == 403
    assert client.post("/api/update/apply", headers={"Referer": "https://evil.example/csrf"}).status_code == 403
    assert client.post("/api/update/apply", headers={"Host": "evil.example:8765"}).status_code == 403

    # Sanitización de release notes y whitelist estricta en updater.py
    cleaned = _sanitize_release_notes("<b>Release 2.1</b>\x00\n<script>alert(1)</script>Mejora TLS")
    assert "<b>" not in cleaned
    assert "<script>" not in cleaned
    assert "\x00" not in cleaned
    assert "Release 2.1" in cleaned

    with pytest.raises(UpdateSecurityError):
        check_for_host_update(
            repo_root=tmp_path,
            current_version="2.0.0",
            branch_api_url="https://evil.example/commits/main",
        )

    # 1. GET /api/update/check -> actualización disponible (incluye update_mode)
    with patch(
        "host.ui.web_panel.check_for_host_update",
        return_value={
            "current_version": "2.0.0 (9c54ec5)",
            "latest_version": "v2.1.0 (abc1234)",
            "update_available": True,
            "update_mode": "git",
            "release_notes": "Mejoras de seguridad y estabilidad.",
            "message": "Nueva actualización disponible (v2.1.0).",
        },
    ):
        chk_avail = client.get("/api/update/check")
        assert chk_avail.status_code == 200
        body = chk_avail.json()
        assert body["ok"] is True
        assert body["update_available"] is True
        assert body["update_mode"] == "git"
        assert body["current_version"] == "2.0.0 (9c54ec5)"
        assert body["latest_version"] == "v2.1.0 (abc1234)"
        assert body["release_notes"] == "Mejoras de seguridad y estabilidad."

    # 2. GET /api/update/check -> ya actualizado
    with patch(
        "host.ui.web_panel.check_for_host_update",
        return_value={
            "current_version": "2.0.0 (9c54ec5)",
            "latest_version": "2.0.0 (9c54ec5)",
            "update_available": False,
            "release_notes": "",
            "message": "El Host ya está actualizado.",
        },
    ):
        chk_same = client.get("/api/update/check")
        assert chk_same.status_code == 200
        assert chk_same.json()["ok"] is True
        assert chk_same.json()["update_available"] is False

    # 3. GET /api/update/check -> error controlado de red/rate-limit
    with patch(
        "host.ui.web_panel.check_for_host_update",
        side_effect=UpdateRateLimitError("Límite de peticiones de la API de GitHub alcanzado."),
    ):
        chk_err = client.get("/api/update/check")
        assert chk_err.status_code == 200
        assert chk_err.json()["ok"] is False
        assert chk_err.json()["update_available"] is False
        assert chk_err.json()["update_mode"] in ("git", "archive", "exe")
        assert "GitHub" in chk_err.json()["message"]

    # 4. POST /api/update/apply -> sin restart_handler indica reinicio manual
    with patch(
        "host.ui.web_panel.perform_resilient_update",
        return_value={
            "method": "git",
            "update_mode": "git",
            "updated": True,
            "commit": "abc1234",
            "message": "Servidor actualizado exitosamente a la versión abc1234.",
        },
    ) as mock_apply:
        apply_ok = client.post("/api/update/apply")
        assert apply_ok.status_code == 200
        body = apply_ok.json()
        assert body["ok"] is True
        assert body["updated"] is True
        assert body["restart_required"] is True
        assert body["will_restart"] is False
        assert "Reinicia" in body["message"]
        mock_apply.assert_called_once()

    # 4b. POST /api/update/apply -> con restart_handler programa reinicio automático limpio
    restart_calls: list[bool] = []
    controller.set_restart_handler(lambda: restart_calls.append(True))
    try:
        with patch(
            "host.ui.web_panel.perform_resilient_update",
            return_value={
                "method": "git",
                "update_mode": "git",
                "updated": True,
                "commit": "def5678",
                "message": "Servidor actualizado exitosamente a la versión def5678.",
            },
        ):
            apply_auto = client.post("/api/update/apply")
            assert apply_auto.status_code == 200
            body = apply_auto.json()
            assert body["ok"] is True
            assert body["updated"] is True
            assert body["will_restart"] is True
            assert body["restart_required"] is False
            assert len(restart_calls) == 1
    finally:
        controller.set_restart_handler(None)

    # 5. POST /api/update/apply -> error controlado (árbol sucio / red) registra HOST_UPDATE_FAILED
    with patch(
        "host.ui.web_panel.perform_resilient_update",
        side_effect=UpdateDirtyTreeError("Hay cambios locales sin guardar en el repositorio."),
    ):
        apply_err = client.post("/api/update/apply")
        assert apply_err.status_code == 200
        body = apply_err.json()
        assert body["ok"] is False
        assert body["updated"] is False
        assert "cambios locales" in body["message"].lower()

    # 6. Protección anti-concurrencia (_update_lock ocupado -> HTTP 409)
    assert controller._update_lock.acquire(blocking=False) is True
    try:
        with patch("host.ui.web_panel.perform_resilient_update") as mock_blocked:
            busy_resp = client.post("/api/update/apply")
            assert busy_resp.status_code == 409
            busy_body = busy_resp.json()
            assert busy_body["ok"] is False
            assert busy_body["in_progress"] is True
            mock_blocked.assert_not_called()
    finally:
        controller._update_lock.release()

    # Verificar eventos de auditoría registrados
    logs_text = json.dumps(client.get("/api/logs?limit=100").json())
    assert "HOST_UPDATE_STARTED" in logs_text
    assert "HOST_UPDATE_APPLIED" in logs_text
    assert "HOST_UPDATE_FAILED" in logs_text


def test_oauth_hot_reload_end_to_end_mobile_commands_without_host_restart(isolated_panel_env):
    """
    Flujo completo de extremo a extremo sin reiniciar el Host:
    1. Estado inicial no autorizado -> `/api/status` y `/api/config` en `oauth_authorized: False`.
    2. Comandos del móvil (Discord y Spotify) a través de `CommandDispatcher` son rechazados
       con error claro indicando qué integración falta autorizar.
    3. Autorización vía `POST /api/discord/authorize` y `POST /api/spotify/authorize` persiste
       tokens en DPAPI y recarga en caliente los controladores en memoria.
    4. `/api/status` y `/api/config` pasan de inmediato a `oauth_authorized: True`.
    5. SIN reiniciar el Host, los mismos comandos del móvil se ejecutan con éxito al instante.
    """
    import secrets as _secrets
    import time as _time

    client: TestClient = isolated_panel_env["client"]
    token: str = isolated_panel_env["token"]
    device_store: TrustedDeviceStore = isolated_panel_env["device_store"]
    _authenticate_client(client, token)

    # Registrar teléfono de confianza y crear el CommandDispatcher que usa el servidor WebSocket
    priv_key, pub_key = generate_ed25519_keypair()
    pub_raw = public_key_to_raw_bytes(pub_key)
    device_id = compute_device_id(pub_raw)
    device_store.register_device(device_id, pub_raw, label="Pixel Test")
    dispatcher = CommandDispatcher(
        device_store,
        AntiReplayValidator(max_clock_skew_seconds=30, nonce_ttl_seconds=60),
    )

    def _dispatch_mobile_cmd(command_id: CommandCatalog, payload: dict):
        env_data = {
            "device_id": device_id,
            "timestamp_utc": int(_time.time()),
            "nonce": _secrets.token_hex(16),
            "command_id": command_id.value,
            "payload": payload,
        }
        sig = sign_canonical(priv_key, env_data)
        envelope = SignedEnvelope(**env_data, signature=sig)
        return dispatcher.dispatch_safe(envelope)

    # Guardar credenciales base (sin tokens OAuth aún) + probar actualización parcial sin reenviar client_id
    assert client.post(
        "/api/config",
        json={
            "discord": {"client_id": "998877665544332211", "client_secret": "dc_secret_e2e"},
            "spotify": {"client_id": "sp_client_e2e", "client_secret": "sp_secret_e2e"},
        },
    ).status_code == 200
    assert client.post(
        "/api/config",
        json={"spotify": {"redirect_uri": "http://127.0.0.1:8888/callback"}},
    ).status_code == 200

    # 1. Estado inicial: configurado pero NO autorizado OAuth
    st0 = client.get("/api/status").json()
    cfg0 = client.get("/api/config").json()
    assert st0["discord"]["oauth_authorized"] is False
    assert st0["spotify"]["oauth_authorized"] is False
    assert cfg0["discord"]["oauth_authorized"] is False
    assert cfg0["spotify"]["oauth_authorized"] is False

    # 2. Comandos móviles rechazados con mensaje claro antes de autorizar
    with patch("host.engine.handlers.discord_rpc.is_discord_process_running", return_value=True):
        dc_before = _dispatch_mobile_cmd(CommandCatalog.DISCORD_ACTION, {"action": "disconnect"})
        assert dc_before.status == ExecutionStatus.ERROR
        assert dc_before.error_code == "DISCORD_RPC_ERROR"
        assert "Discord" in dc_before.message

    sp_before = _dispatch_mobile_cmd(CommandCatalog.SPOTIFY_ACTION, {"action": "toggle_shuffle"})
    assert sp_before.status == ExecutionStatus.ERROR
    assert sp_before.error_code == "SPOTIFY_ERROR"
    assert "Spotify" in sp_before.message

    # 3. Autorizar Discord vía Panel Web (persistiendo token en DPAPI + hot-reload limpiando backoff)
    def _complete_dc_oauth(client_id, client_secret, redirect_uri, timeout_seconds=45.0):
        set_discord_rpc_credentials(
            client_id=client_id,
            client_secret=client_secret,
            access_token="dc_e2e_access_token",
            refresh_token="dc_e2e_refresh_token",
            expires_at=_time.time() + 3600,
            redirect_uri=redirect_uri,
        )
        return {"status": "success", "authorized": True, "username": "MarcoE2E"}

    with patch("host.ui.web_panel.is_discord_process_running", return_value=True), \
         patch("host.engine.handlers.discord_rpc.is_discord_process_running", return_value=True), \
         patch("host.ui.web_panel.authorize_discord_rpc", side_effect=_complete_dc_oauth), \
         patch.object(_rpc_client, "_ensure_connected_locked", return_value=True):
        dc_auth_resp = client.post("/api/discord/authorize")
        assert dc_auth_resp.status_code == 200
        assert dc_auth_resp.json()["ok"] is True
        assert dc_auth_resp.json()["oauth_authorized"] is True
        assert dc_auth_resp.json()["hot_reloaded"] is True
        assert _rpc_client._last_auth_fail_ts == 0.0

    # 4. Autorizar Spotify vía Panel Web (persistiendo token en DPAPI + hot-reload limpiando cachés)
    def _complete_sp_oauth(client_id, client_secret, redirect_uri, timeout_seconds=90.0, open_browser=True):
        set_spotify_credentials(
            client_id=client_id,
            client_secret=client_secret,
            redirect_uri=redirect_uri,
            access_token="sp_e2e_access_token",
            refresh_token="sp_e2e_refresh_token",
            expires_at=_time.time() + 3600,
        )
        return {"authorized": True, "display_name": "TestUser Spotify E2E"}

    with patch("host.ui.web_panel.authorize_spotify_oauth2", side_effect=_complete_sp_oauth):
        sp_auth_resp = client.post("/api/spotify/authorize")
        assert sp_auth_resp.status_code == 200
        assert sp_auth_resp.json()["ok"] is True
        assert sp_auth_resp.json()["oauth_authorized"] is True
        assert sp_auth_resp.json()["hot_reloaded"] is True

    # 5. `/api/status` y `/api/config` reflejan inmediatamente `oauth_authorized: True`
    st1 = client.get("/api/status").json()
    cfg1 = client.get("/api/config").json()
    assert st1["discord"]["oauth_authorized"] is True
    assert st1["spotify"]["oauth_authorized"] is True
    assert cfg1["discord"]["oauth_authorized"] is True
    assert cfg1["spotify"]["oauth_authorized"] is True

    # 6. SIN reiniciar el Host, los mismos comandos móviles ahora tienen éxito de inmediato
    with patch("host.engine.handlers.discord_rpc.is_discord_process_running", return_value=True), \
         patch("host.engine.handlers.discord_rpc._rpc_session_exchange", return_value=[{"evt": None, "data": {}}]):
        dc_after = _dispatch_mobile_cmd(CommandCatalog.DISCORD_ACTION, {"action": "disconnect"})
        assert dc_after.status == ExecutionStatus.SUCCESS
        assert dc_after.data["mode"] == "rpc"
        assert dc_after.data["disconnected"] is True

    def _fake_spotify_api(method, endpoint_path, access_token, query=None, json_body=None, timeout_seconds=3.0):
        assert access_token == "sp_e2e_access_token"
        if endpoint_path == "/me/player":
            return {"shuffle_state": False, "is_playing": True}
        if endpoint_path == "/me/player/shuffle":
            return None
        return {}

    with patch("host.engine.handlers.spotify_controller._spotify_api_request", side_effect=_fake_spotify_api):
        sp_after = _dispatch_mobile_cmd(CommandCatalog.SPOTIFY_ACTION, {"action": "toggle_shuffle"})
        assert sp_after.status == ExecutionStatus.SUCCESS
        assert sp_after.data["mode"] == "spotify_api"
        assert sp_after.data["shuffle_state"] is True
