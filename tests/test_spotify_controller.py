"""
Pruebas unitarias y de seguridad Zero-Trust para el controlador de Spotify
(`SPOTIFY_STATUS`, `SPOTIFY_ACTION`, OAuth2+DPAPI, cola, caché de letras LRCLIB,
fallback multimedia Win32 y modal Tkinter en `host/ui/gui.py`).
"""

import gzip
import json
import secrets
import socket
import threading
import time
import urllib.parse
import urllib.request
from pathlib import Path
from unittest.mock import MagicMock, patch

import pytest

from host.core.audit.logger import redact_sensitive_dict, redact_sensitive_text
from host.core.crypto.signer import (
    compute_device_id,
    generate_ed25519_keypair,
    public_key_to_raw_bytes,
    sign_canonical,
)
from host.core.security.anti_replay import AntiReplayValidator
from host.core.storage.device_store import TrustedDeviceStore
from host.engine.contracts.commands import CommandCatalog, SpotifyActionPayload
from host.engine.contracts.envelope import SignedEnvelope
from host.engine.dispatcher import CommandDispatcher, ExecutionStatus
from host.engine.handlers import media, spotify_controller


class TestSpotifyContractsAndWhitelist:
    """Verifica el esquema Pydantic y la lista blanca cerrada de `SPOTIFY_ACTION`."""

    def test_allowed_spotify_actions_accepted(self):
        for act in (
            "play_pause",
            "next",
            "previous",
            "toggle_shuffle",
            "cycle_repeat",
            "toggle_like",
        ):
            p = SpotifyActionPayload(action=act)
            assert p.action == act

        p_seek = SpotifyActionPayload(action="seek", position_ms=42500)
        assert p_seek.position_ms == 42500

        p_vol = SpotifyActionPayload(action="set_volume", volume_percent=75)
        assert p_vol.volume_percent == 75

    def test_invalid_action_and_out_of_range_values_rejected(self):
        with pytest.raises(Exception):
            SpotifyActionPayload(action="exec_cmd")
        with pytest.raises(Exception):
            SpotifyActionPayload(action="seek")  # falta position_ms
        with pytest.raises(Exception):
            SpotifyActionPayload(action="seek", position_ms=-1)
        with pytest.raises(Exception):
            SpotifyActionPayload(action="set_volume")  # falta volume_percent
        with pytest.raises(Exception):
            SpotifyActionPayload(action="set_volume", volume_percent=101)
        with pytest.raises(Exception):
            SpotifyActionPayload(action="set_volume", volume_percent=-5)
        with pytest.raises(Exception):
            SpotifyActionPayload(action="next", volume_percent=50)
        with pytest.raises(Exception):
            SpotifyActionPayload(action="play_pause", extra_field="forbidden")

    def test_execute_spotify_action_rejects_unlisted_and_invalid_ranges(self):
        with pytest.raises(ValueError):
            spotify_controller.execute_spotify_action("rm_rf")
        with pytest.raises(ValueError):
            spotify_controller.execute_spotify_action("seek", position_ms=-10)
        with pytest.raises(ValueError):
            spotify_controller.execute_spotify_action("set_volume", volume_percent=150)
        with pytest.raises(ValueError):
            spotify_controller.execute_spotify_action("set_volume", volume_percent=True)


class TestSpotifyDpapiAndRedaction:
    """Verifica cifrado DPAPI, borrado seguro y redacción de secretos Spotify en logs."""

    def test_dpapi_credentials_roundtrip_and_audit_redaction(self, tmp_path: Path):
        isolated_file = tmp_path / "spotify_api.dat"
        with patch.object(spotify_controller, "get_spotify_config_path", return_value=isolated_file):
            assert spotify_controller.has_spotify_credentials() is False

            spotify_controller.set_spotify_credentials(
                client_id="sp_client_id_123",
                client_secret="sp_super_secret_999",
                redirect_uri="http://127.0.0.1:8888/callback",
                access_token="BQD_spotify_access_secret_tok",
                refresh_token="AQB_spotify_refresh_secret_tok",
                expires_at=time.time() + 3600,
            )
            assert isolated_file.exists()
            raw_bytes = isolated_file.read_bytes()
            assert b"sp_super_secret_999" not in raw_bytes
            assert b"BQD_spotify_access_secret_tok" not in raw_bytes
            assert b"AQB_spotify_refresh_secret_tok" not in raw_bytes
            assert spotify_controller.has_spotify_credentials() is True

            creds = spotify_controller.get_spotify_credentials()
            assert creds is not None
            assert creds["client_id"] == "sp_client_id_123"
            assert creds["client_secret"] == "sp_super_secret_999"
            assert creds["access_token"] == "BQD_spotify_access_secret_tok"
            assert creds["refresh_token"] == "AQB_spotify_refresh_secret_tok"

            # Verificar redacción completa en host/core/audit/logger.py
            redacted = redact_sensitive_dict(creds)
            assert redacted["client_secret"] == "***REDACTED***"
            assert redacted["access_token"] == "***REDACTED***"
            assert redacted["refresh_token"] == "***REDACTED***"

            log_line = (
                "Authorization: Bearer BQD_spotify_access_secret_tok "
                "spotify_refresh_token=AQB_spotify_refresh_secret_tok"
            )
            redacted_txt = redact_sensitive_text(log_line)
            assert "BQD_spotify_access_secret_tok" not in redacted_txt
            assert "AQB_spotify_refresh_secret_tok" not in redacted_txt
            assert "***REDACTED***" in redacted_txt

            spotify_controller.clear_spotify_credentials()
            assert not isolated_file.exists()
            assert spotify_controller.get_spotify_credentials() is None

    def test_redirect_uri_rejects_non_loopback_hosts(self, tmp_path: Path):
        isolated_file = tmp_path / "spotify_bad.dat"
        with patch.object(spotify_controller, "get_spotify_config_path", return_value=isolated_file):
            with pytest.raises(ValueError):
                spotify_controller.set_spotify_credentials(
                    client_id="cid",
                    redirect_uri="https://evil.example.com/callback",
                )


class TestSpotifyStatusQueueLyricsAndFallback:
    """Verifica parseo de `SPOTIFY_STATUS`, cola, caché de letras LRCLIB y fallback multimedia."""

    def test_parse_status_queue_capped_and_lrc_lyrics_cached(self):
        spotify_controller.clear_lyrics_cache()

        raw_player = {
            "is_playing": True,
            "progress_ms": 62500,
            "shuffle_state": True,
            "repeat_state": "context",
            "device": {"name": "PC Escritorio", "volume_percent": 68},
            "item": {
                "id": "track_abc_1",
                "name": "Blinding Lights",
                "duration_ms": 200040,
                "artists": [{"name": "The Weeknd"}],
                "album": {
                    "name": "After Hours",
                    "images": [
                        {"url": "https://i.scdn.co/image/large.jpg", "width": 640},
                        {"url": "https://i.scdn.co/image/small.jpg", "width": 64},
                    ],
                },
            },
        }
        raw_queue = {
            "queue": [
                {
                    "id": f"q_{i}",
                    "name": f"Song {i}",
                    "duration_ms": 180000 + i * 1000,
                    "artists": [{"name": f"Artist {i}"}],
                    "album": {
                        "name": f"Album {i}",
                        "images": [{"url": f"https://i.scdn.co/image/q_{i}.jpg"}],
                    },
                }
                for i in range(20)
            ]
        }
        fake_lrclib = {
            "syncedLyrics": "[00:12.50] First line\n[01:02.00] Second active line\n[01:30.00] Third line",
            "plainLyrics": "First line\nSecond active line\nThird line",
            "instrumental": False,
        }

        def fake_api(method, endpoint_path, query=None, json_body=None, timeout_seconds=2.5):
            if endpoint_path == "/me/player":
                return True, raw_player, 200
            if endpoint_path == "/me/player/queue":
                return True, raw_queue, 200
            if endpoint_path == "/me/tracks/contains":
                return True, [True], 200
            return False, None, 404

        fake_creds = {
            "client_id": "cid",
            "client_secret": "sec",
            "access_token": "tok",
            "refresh_token": "ref",
            "expires_at": time.time() + 3600,
        }

        with patch.object(spotify_controller, "is_spotify_process_running", return_value=True), \
             patch.object(spotify_controller, "get_spotify_credentials", return_value=fake_creds), \
             patch.object(spotify_controller, "_spotify_api_call_with_refresh", side_effect=fake_api), \
             patch.object(spotify_controller, "_lrclib_fetch_raw", return_value=fake_lrclib) as mock_lrc:
            status1 = spotify_controller.get_spotify_status()
            status2 = spotify_controller.get_spotify_status()

            assert status1["connected"] is True
            assert status1["basic_mode"] is False
            assert status1["is_playing"] is True
            assert status1["track_id"] == "track_abc_1"
            assert status1["title"] == "Blinding Lights"
            assert status1["artist"] == "The Weeknd"
            assert status1["album_art_url"] == "https://i.scdn.co/image/large.jpg"
            assert status1["volume_percent"] == 68
            assert status1["device_name"] == "PC Escritorio"
            assert status1["is_liked"] is True
            assert len(status1["queue"]) == 15
            assert status1["queue"][0]["title"] == "Song 0"
            assert status1["queue"][14]["title"] == "Song 14"
            assert status1["lyrics"]["available"] is True
            assert status1["lyrics"]["synced"] is True
            assert len(status1["lyrics"]["lines"]) == 3
            assert status1["lyrics"]["lines"][1]["time_ms"] == 62000

            # La segunda llamada debe reutilizar la caché en memoria sin repetir petición LRCLIB
            assert status2["lyrics"]["available"] is True
            mock_lrc.assert_called_once()

        spotify_controller.clear_lyrics_cache()

    def test_lrc_multi_timestamp_and_offset_and_full_automatic_queue(self):
        lrc = (
            "[ti:Test]\n"
            "[offset:200]\n"
            "[01:00.00][00:10.50] Estribillo repetido\n"
            "[00:30.250] Verso intermedio\n"
        )
        lines = spotify_controller.parse_lrc_lyrics(lrc)
        assert len(lines) == 3
        assert [line["time_ms"] for line in lines] == [10700, 30450, 60200]
        assert lines[0]["text"] == "Estribillo repetido"
        assert lines[2]["text"] == "Estribillo repetido"

        # Cola mixta: manual + playlist automática sin imágenes + episodio + wrapped track
        mixed_queue = {
            "queue": [
                {
                    "id": "manual_1",
                    "name": "Manual Track",
                    "artists": [{"name": "Artist M"}],
                    "album": {"name": "Album M", "images": [{"url": "https://i.scdn.co/image/m.jpg"}]},
                    "duration_ms": 180000,
                },
                {
                    "id": "auto_no_img",
                    "name": "Auto Playlist Track",
                    "artists": [{"name": "Artist A"}],
                    "album": {"name": "No Images Album"},
                    "duration_ms": 210000,
                },
                {
                    "id": None,
                    "name": "Local Or Radio Track",
                    "artists": [{"name": "Radio Artist"}],
                    "duration_ms": 195000,
                },
                {
                    "track": {
                        "id": "wrapped_1",
                        "name": "Wrapped Track",
                        "artists": [{"name": "Wrapped Artist"}],
                        "duration_ms": 170000,
                    }
                },
            ]
        }
        parsed_q = spotify_controller.parse_spotify_queue(mixed_queue, max_items=15)
        assert len(parsed_q) == 4
        assert [q["title"] for q in parsed_q] == [
            "Manual Track",
            "Auto Playlist Track",
            "Local Or Radio Track",
            "Wrapped Track",
        ]
        assert parsed_q[1]["album_art_url"] is None

    def test_toggle_like_and_missing_scope_graceful_null(self):
        spotify_controller.clear_lyrics_cache()
        fake_creds = {
            "client_id": "cid",
            "client_secret": "sec",
            "access_token": "tok",
            "refresh_token": "ref",
            "expires_at": time.time() + 3600,
        }
        # 1. Si el token antiguo no tiene user-library-read (403) -> devuelve None sin fallar
        with patch.object(
            spotify_controller,
            "_spotify_api_call_with_refresh",
            return_value=(False, None, 403),
        ):
            assert spotify_controller.fetch_track_liked_cached("trk_old_scope") is None

        # 2. toggle_like alterna PUT (guardar) -> DELETE (quitar) y actualiza caché
        spotify_controller.clear_lyrics_cache()
        calls = []

        def fake_like_api(method, endpoint_path, query=None, json_body=None, timeout_seconds=3.0):
            calls.append((method, endpoint_path, query))
            if endpoint_path == "/me/player":
                return True, {"item": {"id": "trk_fav_1", "name": "Fav Song"}}, 200
            if endpoint_path == "/me/tracks/contains":
                return True, [False], 200
            if endpoint_path == "/me/tracks" and method in ("PUT", "DELETE"):
                return True, None, 200
            return False, None, 404

        with patch.object(spotify_controller, "get_spotify_credentials", return_value=fake_creds), \
             patch.object(spotify_controller, "_spotify_api_call_with_refresh", side_effect=fake_like_api):
            res_add = spotify_controller.execute_spotify_action("toggle_like")
            assert res_add["is_liked"] is True
            assert ("PUT", "/me/tracks", {"ids": "trk_fav_1"}) in calls

            res_rem = spotify_controller.execute_spotify_action("toggle_like")
            assert res_rem["is_liked"] is False
            assert ("DELETE", "/me/tracks", {"ids": "trk_fav_1"}) in calls

        # Verificar scopes OAuth2 de biblioteca incluidos
        assert "user-library-read" in spotify_controller.SPOTIFY_SCOPES
        assert "user-library-modify" in spotify_controller.SPOTIFY_SCOPES
        spotify_controller.clear_lyrics_cache()

    def test_lyrics_failure_never_blocks_status(self):
        spotify_controller.clear_lyrics_cache()
        with patch.object(spotify_controller, "_lrclib_fetch_raw", side_effect=TimeoutError("timeout")):
            res = spotify_controller.fetch_lyrics_cached(
                track_id="track_fail_1",
                title="Unknown",
                artist="Nobody",
            )
            assert res["available"] is False
            assert res["lines"] == []
            assert res["plain"] == ""
        spotify_controller.clear_lyrics_cache()

    def test_gzip_204_and_partial_subrequest_failures_resilience(self):
        """Verifica descompresión gzip, respuestas 204 vacías y aislamiento de fallos en queue/lyrics/is_liked."""
        spotify_controller.clear_lyrics_cache()

        # 1. Respuesta gzip-comprimida en _spotify_api_request
        payload_bytes = gzip.compress(json.dumps({"is_playing": True, "progress_ms": 1234}).encode("utf-8"))

        class _FakeResp:
            def __init__(self, status: int, body: bytes, headers: dict):
                self.status = status
                self._body = body
                self.headers = headers

            def read(self):
                return self._body

            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

        with patch.object(
            spotify_controller.urllib.request,
            "urlopen",
            return_value=_FakeResp(200, payload_bytes, {"Content-Encoding": "gzip"}),
        ):
            parsed = spotify_controller._spotify_api_request("GET", "/me/player", access_token="tok_gz")
            assert isinstance(parsed, dict)
            assert parsed["is_playing"] is True
            assert parsed["progress_ms"] == 1234

        # 2. Respuesta 204 No Content vacía NO debe lanzar JSONDecodeError
        with patch.object(
            spotify_controller.urllib.request,
            "urlopen",
            return_value=_FakeResp(204, b"", {}),
        ):
            parsed_204 = spotify_controller._spotify_api_request("GET", "/me/player", access_token="tok_204")
            assert parsed_204 is None

        # 3. 403 en /me/tracks/contains + fallo en queue + timeout en LRCLIB NO abortan SPOTIFY_STATUS
        raw_player = {
            "is_playing": True,
            "progress_ms": 30000,
            "shuffle_state": False,
            "repeat_state": "off",
            "device": {"name": "PC", "volume_percent": 50},
            "item": {
                "id": "trk_resilient_1",
                "name": "Resilient Track",
                "duration_ms": 180000,
                "artists": [{"name": "Resilient Artist"}],
                "album": {"name": "Album", "images": []},
            },
        }

        def fake_partial_api(method, endpoint_path, query=None, json_body=None, timeout_seconds=2.5):
            if endpoint_path == "/me/player":
                return True, raw_player, 200
            if endpoint_path == "/me/player/queue":
                raise RuntimeError("Queue network timeout")
            if endpoint_path == "/me/tracks/contains":
                return False, None, 403
            return False, None, 404

        fake_creds = {
            "client_id": "cid",
            "client_secret": "sec",
            "access_token": "tok",
            "refresh_token": "ref",
            "expires_at": time.time() + 3600,
        }

        with patch.object(spotify_controller, "is_spotify_process_running", return_value=True), \
             patch.object(spotify_controller, "get_spotify_credentials", return_value=fake_creds), \
             patch.object(spotify_controller, "_spotify_api_call_with_refresh", side_effect=fake_partial_api), \
             patch.object(spotify_controller, "_lrclib_fetch_raw", side_effect=TimeoutError("LRCLIB down")):
            st = spotify_controller.get_spotify_status()
            assert st["connected"] is True
            assert st["has_active_track"] is True
            assert st["title"] == "Resilient Track"
            assert st["is_liked"] is None
            assert st["queue"] == []
            assert st["lyrics"]["available"] is False

        # 4. Error HTTP real en /me/player devuelve diagnóstico explícito (ej. HTTP 429)
        with patch.object(spotify_controller, "is_spotify_process_running", return_value=True), \
             patch.object(spotify_controller, "get_spotify_credentials", return_value=fake_creds), \
             patch.object(
                 spotify_controller,
                 "_spotify_api_call_with_refresh",
                 return_value=(False, None, 429),
             ):
            st_429 = spotify_controller.get_spotify_status()
            assert st_429["connected"] is False
            assert "429" in (st_429.get("setup_hint") or "")

        spotify_controller.clear_lyrics_cache()

    def test_queue_failure_never_caches_empty_and_next_poll_recovers(self):
        """Si /me/player/queue falla (429/timeout), NO se cachea [] y el siguiente poll recupera la cola."""
        spotify_controller.clear_lyrics_cache()
        raw_player = {
            "is_playing": True,
            "progress_ms": 12000,
            "shuffle_state": False,
            "repeat_state": "off",
            "device": {"name": "PC", "volume_percent": 60},
            "item": {
                "id": "trk_q_retry_1",
                "name": "Current Song",
                "duration_ms": 200000,
                "artists": [{"name": "Current Artist"}],
                "album": {"name": "Current Album", "images": []},
            },
        }
        valid_queue_resp = {
            "currently_playing": raw_player["item"],
            "queue": [
                {"id": "q_next_1", "name": "Next Track A", "artists": [{"name": "Artist A"}], "duration_ms": 180000},
                {"item": {"name": "Next Track B", "duration_ms": 190000}},
            ],
        }
        queue_attempts = {"count": 0}

        def fake_api(method, endpoint_path, query=None, json_body=None, timeout_seconds=3.0):
            if endpoint_path == "/me/player":
                return True, raw_player, 200
            if endpoint_path == "/me/player/queue":
                queue_attempts["count"] += 1
                if queue_attempts["count"] == 1:
                    return False, None, 429  # Primer intento falla por 429
                return True, valid_queue_resp, 200
            if endpoint_path == "/me/tracks/contains":
                return True, [True], 200
            if endpoint_path == "/me/player/next" and method == "POST":
                return True, None, 204
            return False, None, 404

        fake_creds = {
            "client_id": "cid",
            "client_secret": "sec",
            "access_token": "tok",
            "refresh_token": "ref",
            "expires_at": time.time() + 3600,
        }

        with patch.object(spotify_controller, "is_spotify_process_running", return_value=True), \
             patch.object(spotify_controller, "get_spotify_credentials", return_value=fake_creds), \
             patch.object(spotify_controller, "_spotify_api_call_with_refresh", side_effect=fake_api), \
             patch.object(spotify_controller, "_lrclib_fetch_raw", return_value=None):
            # Poll 1: /queue devuelve 429 -> devuelve [] pero NO cachea vacío
            st1 = spotify_controller.get_spotify_status()
            assert st1["connected"] is True
            assert st1["queue"] == []
            assert queue_attempts["count"] == 1

            # Poll 2: vuelve a intentar /queue y recupera las 2 canciones
            st2 = spotify_controller.get_spotify_status()
            assert len(st2["queue"]) == 2
            assert [q["title"] for q in st2["queue"]] == ["Next Track A", "Next Track B"]
            assert queue_attempts["count"] == 2

            # Poll 3 (dentro de TTL): reutiliza caché de cola sin volver a golpear /queue
            st3 = spotify_controller.get_spotify_status()
            assert len(st3["queue"]) == 2
            assert queue_attempts["count"] == 2

            # Ejecutar 'next' invalida la caché de cola para recargarla en el siguiente poll
            spotify_controller.execute_spotify_action("next")
            st4 = spotify_controller.get_spotify_status()
            assert len(st4["queue"]) == 2
            assert queue_attempts["count"] == 3

        # Verificar también parse_spotify_queue con lista directa sin envoltorio dict
        direct_list = spotify_controller.parse_spotify_queue(
            [{"name": "Direct Track", "duration_ms": 150000}]
        )
        assert len(direct_list) == 1
        assert direct_list[0]["title"] == "Direct Track"
        assert direct_list[0]["artist"] == "Artista desconocido"
        spotify_controller.clear_lyrics_cache()

    def test_basic_fallback_without_credentials_uses_win32_media_keys(self):
        with patch.object(spotify_controller, "is_spotify_process_running", return_value=True), \
             patch.object(spotify_controller, "get_spotify_credentials", return_value=None), \
             patch.object(spotify_controller, "send_virtual_key") as mock_vk:
            st = spotify_controller.get_spotify_status()
            assert st["connected"] is False
            assert st["configured"] is False
            assert st["basic_mode"] is True
            assert st["setup_hint"] is not None

            r1 = spotify_controller.execute_spotify_action("play_pause")
            r2 = spotify_controller.execute_spotify_action("next")
            r3 = spotify_controller.execute_spotify_action("previous")
            assert r1["mode"] == "basic_fallback"
            assert r2["mode"] == "basic_fallback"
            assert r3["mode"] == "basic_fallback"
            assert [c.args[0] for c in mock_vk.call_args_list] == [
                media.VK_MEDIA_PLAY_PAUSE,
                media.VK_MEDIA_NEXT_TRACK,
                media.VK_MEDIA_PREV_TRACK,
            ]

            with pytest.raises(spotify_controller.SpotifyControllerError):
                spotify_controller.execute_spotify_action("toggle_shuffle")
            with pytest.raises(spotify_controller.SpotifyControllerError):
                spotify_controller.execute_spotify_action("set_volume", volume_percent=50)

    def test_oauth2_local_callback_flow(self, tmp_path: Path):
        isolated_file = tmp_path / "spotify_oauth_live.dat"
        # Elegir un puerto libre en 127.0.0.1
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            s.bind(("127.0.0.1", 0))
            free_port = s.getsockname()[1]

        redirect_uri = f"http://127.0.0.1:{free_port}/callback"
        captured_url = {}

        def fake_open(url: str):
            captured_url["url"] = url
            parsed = urllib.parse.urlparse(url)
            state_val = urllib.parse.parse_qs(parsed.query)["state"][0]

            def _hit_callback():
                time.sleep(0.08)
                cb = f"{redirect_uri}?code=test_auth_code_99&state={urllib.parse.quote(state_val)}"
                with urllib.request.urlopen(cb, timeout=3.0) as resp:
                    assert resp.status == 200

            threading.Thread(target=_hit_callback, daemon=True).start()
            return True

        with patch.object(spotify_controller, "get_spotify_config_path", return_value=isolated_file), \
             patch.object(spotify_controller.webbrowser, "open", side_effect=fake_open), \
             patch.object(
                 spotify_controller,
                 "exchange_spotify_oauth2_code",
                 return_value={
                     "access_token": "live_sp_acc",
                     "refresh_token": "live_sp_ref",
                     "expires_at": time.time() + 3600,
                 },
             ), \
             patch.object(
                 spotify_controller,
                 "_spotify_api_request",
                 return_value={"display_name": "TestUser DJ"},
             ):
            res = spotify_controller.authorize_spotify_oauth2(
                client_id="sp_cid",
                client_secret="sp_csec",
                redirect_uri=redirect_uri,
                timeout_seconds=10.0,
                open_browser=True,
            )
            assert res["authorized"] is True
            assert res["display_name"] == "TestUser DJ"
            saved = spotify_controller.get_spotify_credentials()
            assert saved is not None
            assert saved["access_token"] == "live_sp_acc"
            assert saved["refresh_token"] == "live_sp_ref"


class TestSpotifyDispatcherIntegration:
    """Verifica el enrutamiento Zero-Trust de `SPOTIFY_STATUS` y `SPOTIFY_ACTION` en CommandDispatcher."""

    @staticmethod
    def _build_env_helper(tmp_path: Path):
        store = TrustedDeviceStore(vault_dir=tmp_path / "vault_spotify")
        anti_replay = AntiReplayValidator(max_clock_skew_seconds=30, nonce_ttl_seconds=60)
        dispatcher = CommandDispatcher(store, anti_replay)
        priv, pub = generate_ed25519_keypair()
        pub_bytes = public_key_to_raw_bytes(pub)
        dev_id = compute_device_id(pub_bytes)
        store.register_device(dev_id, pub_bytes, label="Test Mobile")

        def make_env(cmd: CommandCatalog, payload: dict) -> SignedEnvelope:
            canon = {
                "device_id": dev_id,
                "timestamp_utc": int(time.time()),
                "nonce": secrets.token_hex(16),
                "command_id": cmd.value,
                "payload": payload,
            }
            sig = sign_canonical(priv, canon)
            return SignedEnvelope.model_validate({**canon, "signature": sig})

        return dispatcher, make_env

    def test_dispatcher_routes_spotify_status_and_action(self, tmp_path: Path):
        dispatcher, make_env = self._build_env_helper(tmp_path)
        env_status = make_env(CommandCatalog.SPOTIFY_STATUS, {})
        fake_status = spotify_controller.parse_spotify_player_payload(
            raw_player=None, configured=False, connected=False
        )
        with patch("host.engine.dispatcher.get_spotify_status", return_value=fake_status):
            resp = dispatcher.dispatch_safe(env_status)
            assert resp.status == ExecutionStatus.SUCCESS
            assert resp.data["basic_mode"] is True

        env_bad = make_env(CommandCatalog.SPOTIFY_ACTION, {"action": "inject_shell"})
        resp_bad = dispatcher.dispatch_safe(env_bad)
        assert resp_bad.status != ExecutionStatus.SUCCESS

        env_seek = make_env(CommandCatalog.SPOTIFY_ACTION, {"action": "seek", "position_ms": 15000})
        with patch(
            "host.engine.dispatcher.execute_spotify_action",
            return_value={"status": "success", "action": "seek", "position_ms": 15000},
        ):
            resp_seek = dispatcher.dispatch_safe(env_seek)
            assert resp_seek.status == ExecutionStatus.SUCCESS
            assert resp_seek.data["position_ms"] == 15000


class TestSpotifyGuiModal:
    """Verifica el renderizado real en Tkinter del modal 'Configurar Spotify' en host/ui/gui.py."""

    def test_spotify_dialog_renders_all_fields_and_buttons(self):
        import tkinter as tk
        from host.ui import gui

        try:
            root = tk.Tk()
        except tk.TclError:
            pytest.skip("Tkinter display no disponible en este entorno headless.")

        root.withdraw()
        try:
            with patch.object(gui.HostDashboardApp, "_start_server", return_value=None), \
                 patch.object(gui.HostDashboardApp, "_update_discord_status_label", return_value=None), \
                 patch.object(gui.HostDashboardApp, "_update_spotify_status_label", return_value=None), \
                 patch.object(gui, "get_spotify_credentials", return_value=None), \
                 patch.object(gui, "has_spotify_credentials", return_value=False):
                app = gui.HostDashboardApp(root, minimized=False, dev_mode=True)
                root.update_idletasks()
                assert hasattr(app, "lbl_spotify_status")

                dlg = app._show_spotify_dialog()
                assert dlg is not None
                dlg.update_idletasks()

                entries = []
                buttons = []

                def _walk(widget):
                    for child in widget.winfo_children():
                        if isinstance(child, tk.Entry):
                            entries.append((child.get(), child.cget("show")))
                        elif isinstance(child, tk.Button):
                            buttons.append(child.cget("text"))
                        _walk(child)

                _walk(dlg)
                assert len(entries) == 3
                assert entries[1][1] == "*"
                assert entries[2][0] == spotify_controller.SPOTIFY_DEFAULT_REDIRECT_URI
                for required_btn in (
                    "Ver",
                    "Guardar",
                    "Autorizar con Spotify",
                    "Eliminar credenciales",
                    "Cerrar",
                ):
                    assert required_btn in buttons
                dlg.destroy()
        finally:
            root.destroy()
