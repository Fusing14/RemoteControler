"""
Pruebas unitarias y de seguridad Zero-Trust para la integración con Discord RPC / Local IPC
(`DISCORD_STATUS` y `DISCORD_ACTION`).
"""

import json
import secrets
import struct
import time
from pathlib import Path
from unittest.mock import patch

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
from host.engine.contracts.commands import CommandCatalog, DiscordActionPayload
from host.engine.contracts.envelope import SignedEnvelope
from host.engine.dispatcher import CommandDispatcher, ExecutionStatus
from host.engine.handlers import discord_rpc


class TestDiscordContractsAndWhitelist:
    """Verifica el esquema Pydantic y la lista blanca cerrada de acciones de Discord."""

    def test_allowed_discord_actions_accepted(self):
        for action in ("toggle_mute", "toggle_deaf", "disconnect", "accept_call", "reject_call"):
            payload = DiscordActionPayload(action=action)
            assert payload.action == action

    def test_invalid_discord_action_rejected_by_contract(self):
        with pytest.raises(Exception):
            DiscordActionPayload(action="exec_shell")

    def test_execute_discord_action_rejects_non_whitelisted_action(self):
        with pytest.raises(ValueError):
            discord_rpc.execute_discord_action("drop_database")


class TestDiscordParsers:
    """Verifica el parseo de canal de voz, participantes y la regla estricta de llamada entrante."""

    def test_parse_voice_channel_empty_or_none(self):
        res = discord_rpc.parse_voice_channel_payload(None)
        assert res["in_voice_channel"] is False
        assert res["channel_name"] is None
        assert res["participants"] == []

    def test_parse_voice_channel_participants_sorted_with_speaking_first(self):
        raw = {
            "id": "99887766",
            "name": "Escuadra Alpha",
            "voice_states": [
                {
                    "nick": "Carlos",
                    "user": {"id": "1", "username": "carlos99"},
                    "voice_state": {"self_mute": True, "self_deaf": False},
                    "speaking": True,  # Si está muteado no puede marcarse speaking=True
                },
                {
                    "user": {"id": "2", "global_name": "Elena", "username": "elena"},
                    "voice_state": {"self_mute": False, "self_deaf": False},
                    "speaking": True,
                },
                {
                    "user": {"id": "3", "username": "Alex"},
                    "voice_state": {"self_mute": False, "self_deaf": True},
                    "speaking": False,
                },
            ],
        }
        res = discord_rpc.parse_voice_channel_payload(raw)
        assert res["in_voice_channel"] is True
        assert res["channel_id"] == "99887766"
        assert res["channel_name"] == "Escuadra Alpha"
        assert len(res["participants"]) == 3
        # Elena hablando aparece primero
        assert res["participants"][0]["name"] == "Elena"
        assert res["participants"][0]["speaking"] is True
        # Carlos muteado NO aparece hablando
        carlos = next(p for p in res["participants"] if p["name"] == "Carlos")
        assert carlos["muted"] is True
        assert carlos["speaking"] is False
        # Alex ensordecido
        alex = next(p for p in res["participants"] if p["name"] == "Alex")
        assert alex["deafened"] is True

    def test_incoming_call_strict_inactive_by_default(self):
        assert discord_rpc.parse_incoming_call_payload(None)["active"] is False
        assert discord_rpc.parse_incoming_call_payload({})["active"] is False
        assert discord_rpc.parse_incoming_call_payload({"active": False, "caller_name": "Ana"})["active"] is False
        # Incluso si active=True pero sin caller ni channel_id -> inactivo
        assert discord_rpc.parse_incoming_call_payload({"active": True})["active"] is False

    def test_incoming_call_active_only_when_ringing_with_caller(self):
        res = discord_rpc.parse_incoming_call_payload({
            "active": True,
            "caller_name": "María",
            "channel_id": "554433",
        })
        assert res["active"] is True
        assert res["caller_name"] == "María"
        assert res["channel_id"] == "554433"


class TestDiscordStatusAndFallback:
    """Verifica el comportamiento seguro cuando Discord está cerrado o sin RPC."""

    def test_status_when_discord_not_running_never_crashes(self):
        with patch.object(discord_rpc, "is_discord_process_running", return_value=False), \
             patch.object(discord_rpc, "get_discord_rpc_credentials", return_value=None):
            status = discord_rpc.get_discord_status()
            assert status["discord_running"] is False
            assert status["rpc_connected"] is False
            assert status["in_voice_channel"] is False
            assert status["incoming_call"]["active"] is False
            assert status["participants"] == []

    def test_status_when_discord_running_without_rpc_returns_clean_hint(self):
        with patch.object(discord_rpc, "is_discord_process_running", return_value=True), \
             patch.object(discord_rpc, "get_discord_rpc_credentials", return_value=None):
            status = discord_rpc.get_discord_status()
            assert status["discord_running"] is True
            assert status["rpc_connected"] is False
            assert status["rpc_configured"] is False
            assert status["incoming_call"]["active"] is False
            assert status["setup_hint"] is not None

    def test_action_toggle_mute_fallback_when_no_rpc(self):
        with patch.object(discord_rpc, "is_discord_process_running", return_value=True), \
             patch.object(discord_rpc, "get_discord_rpc_credentials", return_value=None), \
             patch.object(discord_rpc, "_send_discord_fallback_hotkey") as mock_hotkey:
            res = discord_rpc.execute_discord_action("toggle_mute")
            assert res["status"] == "success"
            assert res["mode"] == "fallback_hotkey"
            mock_hotkey.assert_called_once()

    def test_action_when_discord_closed_raises_controlled_error(self):
        with patch.object(discord_rpc, "is_discord_process_running", return_value=False):
            with pytest.raises(discord_rpc.DiscordRpcError):
                discord_rpc.execute_discord_action("toggle_mute")

    def test_status_with_mocked_rpc_session_live_data(self):
        fake_creds = {"client_id": "1234567890", "client_secret": None, "access_token": "tok"}
        fake_responses = [
            {"data": {"mute": True, "deaf": False}},
            {
                "data": {
                    "id": "chan-1",
                    "name": "Sala General",
                    "voice_states": [
                        {
                            "user": {"id": "u1", "username": "TestUser"},
                            "voice_state": {"self_mute": False, "self_deaf": False},
                            "speaking": True,
                        }
                    ],
                }
            },
        ]
        with patch.object(discord_rpc, "is_discord_process_running", return_value=True), \
             patch.object(discord_rpc, "get_discord_rpc_credentials", return_value=fake_creds), \
             patch.object(discord_rpc, "_rpc_session_exchange", return_value=fake_responses):
            status = discord_rpc.get_discord_status()
            assert status["discord_running"] is True
            assert status["rpc_connected"] is True
            assert status["mute"] is True
            assert status["deaf"] is False
            assert status["in_voice_channel"] is True
            assert status["channel_name"] == "Sala General"
            assert len(status["participants"]) == 1
            assert status["participants"][0]["name"] == "TestUser"
            assert status["participants"][0]["speaking"] is True
            assert status["incoming_call"]["active"] is False


class TestDiscordDpapiCredentials:
    """Verifica cifrado/descifrado y borrado seguro de credenciales RPC en ruta aislada."""

    def test_dpapi_credentials_roundtrip(self, tmp_path):
        isolated_file = tmp_path / "discord_rpc.dat"
        with patch.object(discord_rpc, "get_discord_config_path", return_value=isolated_file):
            assert discord_rpc.has_discord_rpc_credentials() is False
            discord_rpc.set_discord_rpc_credentials(
                client_id="9876543210",
                client_secret="sec_abc",
                access_token="tok_xyz",
            )
            assert isolated_file.exists()
            # El archivo en disco NO contiene el texto plano del secreto
            raw_bytes = isolated_file.read_bytes()
            assert b"tok_xyz" not in raw_bytes
            assert discord_rpc.has_discord_rpc_credentials() is True

            creds = discord_rpc.get_discord_rpc_credentials()
            assert creds is not None
            assert creds["client_id"] == "9876543210"
            assert creds["client_secret"] == "sec_abc"
            assert creds["access_token"] == "tok_xyz"

            discord_rpc.clear_discord_rpc_credentials()
            assert not isolated_file.exists()
            assert discord_rpc.get_discord_rpc_credentials() is None


class TestDiscordDispatcherIntegration:
    """Verifica el enrutamiento Zero-Trust de DISCORD_STATUS y DISCORD_ACTION en CommandDispatcher."""

    @staticmethod
    def _build_env_helper(tmp_path: Path):
        store = TrustedDeviceStore(vault_dir=tmp_path / "vault_discord")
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

    def test_dispatcher_routes_discord_status(self, tmp_path: Path):
        dispatcher, make_env = self._build_env_helper(tmp_path)
        env = make_env(CommandCatalog.DISCORD_STATUS, {})
        fake_status = {
            "discord_running": True,
            "rpc_connected": False,
            "rpc_configured": False,
            "mute": False,
            "deaf": False,
            "in_voice_channel": False,
            "channel_id": None,
            "channel_name": None,
            "participants": [],
            "incoming_call": {"active": False, "caller_name": None, "channel_id": None},
            "setup_hint": "Modo atajos.",
        }
        with patch("host.engine.dispatcher.get_discord_status", return_value=fake_status):
            resp = dispatcher.dispatch_safe(env)
            assert resp.status == ExecutionStatus.SUCCESS
            assert resp.data["discord_running"] is True
            assert resp.data["incoming_call"]["active"] is False

    def test_dispatcher_rejects_unlisted_discord_action(self, tmp_path: Path):
        dispatcher, make_env = self._build_env_helper(tmp_path)
        env = make_env(CommandCatalog.DISCORD_ACTION, {"action": "unauthorized_op"})
        resp = dispatcher.dispatch_safe(env)
        assert resp.status != ExecutionStatus.SUCCESS


class TestDiscordIpcFramingOAuthEventsAndActions:
    """Cobertura exhaustiva de framing IPC, OAuth2/DPAPI, eventos en vivo y acciones RPC."""

    def test_ipc_binary_frame_pack_and_unpack(self):
        payload = {"v": 1, "client_id": "123456"}
        frame = discord_rpc._pack_ipc_frame(discord_rpc.IPC_OP_HANDSHAKE, payload)
        op, length = discord_rpc._unpack_ipc_header(frame[:8])
        assert op == discord_rpc.IPC_OP_HANDSHAKE
        assert length == len(frame) - 8
        assert json.loads(frame[8:].decode("utf-8")) == payload

        with pytest.raises(discord_rpc.DiscordRpcError):
            discord_rpc._unpack_ipc_header(b"\x00\x01\x02")

    def test_dpapi_credentials_with_refresh_token_and_log_redaction(self, tmp_path):
        isolated_file = tmp_path / "discord_rpc_oauth.dat"
        with patch.object(discord_rpc, "get_discord_config_path", return_value=isolated_file):
            discord_rpc.set_discord_rpc_credentials(
                client_id="11223344",
                client_secret="super_secret_val",
                access_token="access_tok_123",
                refresh_token="refresh_tok_456",
                expires_at=time.time() + 3600,
            )
            raw = isolated_file.read_bytes()
            assert b"super_secret_val" not in raw
            assert b"access_tok_123" not in raw
            assert b"refresh_tok_456" not in raw

            creds = discord_rpc.get_discord_rpc_credentials()
            assert creds is not None
            assert creds["refresh_token"] == "refresh_tok_456"
            assert creds["expires_at"] is not None

            # Verificar redacción de secretos Discord en logs
            redacted = redact_sensitive_dict(creds)
            assert redacted["client_secret"] == "***REDACTED***"
            assert redacted["access_token"] == "***REDACTED***"
            assert redacted["refresh_token"] == "***REDACTED***"
            assert "***REDACTED***" in redact_sensitive_text("access_token=abc123 refresh_token=def456")

    def test_authorize_discord_rpc_full_oauth2_flow(self, tmp_path):
        isolated_file = tmp_path / "discord_rpc_auth.dat"
        sent_frames = []

        def fake_write_all(_handle, data):
            op, length = struct.unpack("<II", data[:8])
            sent_frames.append((op, json.loads(data[8:8 + length].decode("utf-8"))))
            return True

        def fake_write_and_read(_handle, opcode, payload, timeout_seconds=1.5):
            if opcode == discord_rpc.IPC_OP_HANDSHAKE:
                return {"cmd": "DISPATCH", "evt": "READY", "data": {"v": 1}}
            if payload.get("cmd") == "AUTHENTICATE":
                return {"cmd": "AUTHENTICATE", "data": {"user": {"id": "42", "global_name": "TestUser"}}}
            return None

        def fake_read_frame(_handle, timeout_seconds=1.5):
            # Responder al AUTHORIZE usando el mismo nonce enviado
            auth_nonce = next(f[1]["nonce"] for f in sent_frames if f[1].get("cmd") == "AUTHORIZE")
            return discord_rpc.IPC_OP_FRAME, {
                "cmd": "AUTHORIZE",
                "nonce": auth_nonce,
                "data": {"code": "oauth_code_xyz"},
            }

        with patch.object(discord_rpc, "get_discord_config_path", return_value=isolated_file), \
             patch.object(discord_rpc, "is_discord_process_running", return_value=True), \
             patch.object(discord_rpc, "_open_discord_pipe_win32", return_value=999), \
             patch.object(discord_rpc, "_close_pipe_win32"), \
             patch.object(discord_rpc, "_pipe_write_all_win32", side_effect=fake_write_all), \
             patch.object(discord_rpc, "_pipe_write_and_read_win32", side_effect=fake_write_and_read), \
             patch.object(discord_rpc, "_pipe_read_frame_win32", side_effect=fake_read_frame), \
             patch.object(
                 discord_rpc,
                 "exchange_oauth2_code",
                 return_value={
                     "access_token": "live_acc_tok",
                     "refresh_token": "live_ref_tok",
                     "expires_at": time.time() + 7200,
                 },
             ) as mock_exchange:
            res = discord_rpc.authorize_discord_rpc(
                client_id="555000111",
                client_secret="my_secret",
                timeout_seconds=10.0,
            )
            assert res["authorized"] is True
            assert res["username"] == "TestUser"
            mock_exchange.assert_called_once()
            # Verificar que AUTHORIZE pidió los 3 scopes requeridos
            auth_frame = next(f[1] for f in sent_frames if f[1].get("cmd") == "AUTHORIZE")
            assert set(auth_frame["args"]["scopes"]) == {"rpc", "rpc.voice.read", "rpc.voice.write"}

            saved = discord_rpc.get_discord_rpc_credentials()
            assert saved is not None
            assert saved["access_token"] == "live_acc_tok"
            assert saved["refresh_token"] == "live_ref_tok"

    def test_live_events_speaking_voice_states_and_incoming_call_notifications(self):
        client = discord_rpc.DiscordRpcClient()
        try:
            # 1. VOICE_STATE_CREATE + SPEAKING_START -> usuario aparece hablando
            client._handle_event_locked({
                "cmd": "DISPATCH",
                "evt": "VOICE_STATE_CREATE",
                "data": {
                    "user": {"id": "u10", "global_name": "Lucía"},
                    "voice_state": {"self_mute": False, "self_deaf": False},
                },
            })
            client._handle_event_locked({
                "cmd": "DISPATCH",
                "evt": "SPEAKING_START",
                "data": {"user_id": "u10"},
            })
            assert "u10" in client.get_speaking_user_ids()
            parsed = discord_rpc.parse_voice_channel_payload(
                {
                    "id": "ch-55",
                    "name": "Duo",
                    "voice_states": [
                        {
                            "user": {"id": "u10", "global_name": "Lucía"},
                            "voice_state": {"self_mute": False, "self_deaf": False},
                        }
                    ],
                },
                speaking_user_ids=client.get_speaking_user_ids(),
            )
            assert parsed["participants"][0]["speaking"] is True

            # 2. SPEAKING_STOP -> deja de hablar
            client._handle_event_locked({
                "cmd": "DISPATCH",
                "evt": "SPEAKING_STOP",
                "data": {"user_id": "u10"},
            })
            assert "u10" not in client.get_speaking_user_ids()

            # 3. NOTIFICATION_CREATE normal (mensaje de texto) NO debe activar llamada entrante
            with discord_rpc._state_lock:
                discord_rpc._cached_incoming_call = {"active": False, "caller_name": None, "channel_id": None, "updated_at": 0.0}
            client._handle_event_locked({
                "cmd": "DISPATCH",
                "evt": "NOTIFICATION_CREATE",
                "data": {
                    "channel_id": "dm-1",
                    "title": "Pedro",
                    "body": "Hola, ¿jugamos?",
                    "message": {"type": 0, "content": "Hola, ¿jugamos?"},
                },
            })
            assert discord_rpc.parse_incoming_call_payload(discord_rpc._cached_incoming_call)["active"] is False

            # 4. NOTIFICATION_CREATE de llamada real (message type 3 / calling) SÍ activa llamada entrante
            client._handle_event_locked({
                "cmd": "DISPATCH",
                "evt": "NOTIFICATION_CREATE",
                "data": {
                    "channel_id": "dm-call-77",
                    "title": "Sofía",
                    "body": "Incoming call",
                    "message": {"type": 3},
                },
            })
            inc = discord_rpc.parse_incoming_call_payload(discord_rpc._cached_incoming_call)
            assert inc["active"] is True
            assert inc["caller_name"] == "Sofía"
            assert inc["channel_id"] == "dm-call-77"
        finally:
            with discord_rpc._state_lock:
                discord_rpc._cached_incoming_call = {"active": False, "caller_name": None, "channel_id": None, "updated_at": 0.0}

    def test_rpc_actions_mute_deaf_disconnect_and_strict_call_guards(self):
        fake_creds = {"client_id": "123", "client_secret": "sec", "access_token": "tok"}
        captured_cmds = []

        def fake_exchange(_creds, commands, timeout_seconds=1.5):
            captured_cmds.extend(commands)
            cmd, args = commands[0]
            if cmd == "GET_VOICE_SETTINGS":
                return [{"data": {"mute": True, "deaf": True}}]
            if cmd == "SET_VOICE_SETTINGS":
                return [{"data": {"mute": args.get("mute", False), "deaf": args.get("deaf", False)}}]
            if cmd == "SELECT_VOICE_CHANNEL":
                return [{"data": {"id": args.get("channel_id")}}]
            return [None]

        with patch.object(discord_rpc, "is_discord_process_running", return_value=True), \
             patch.object(discord_rpc, "get_discord_rpc_credentials", return_value=fake_creds), \
             patch.object(discord_rpc, "_rpc_session_exchange", side_effect=fake_exchange):
            # Desmutear estando ensordecido envía mute=False y deaf=False (sin re-ensordecer)
            res_mute = discord_rpc.execute_discord_action("toggle_mute")
            assert res_mute["mode"] == "rpc"
            assert res_mute["mute"] is False
            assert res_mute["deaf"] is False

            # Colgar envía SELECT_VOICE_CHANNEL con channel_id=None
            res_disc = discord_rpc.execute_discord_action("disconnect")
            assert res_disc["disconnected"] is True
            assert ("SELECT_VOICE_CHANNEL", {"channel_id": None}) in captured_cmds

            # accept_call y reject_call SIN llamada entrante activa deben rechazarse estrictamente
            with discord_rpc._state_lock:
                discord_rpc._cached_incoming_call = {"active": False, "caller_name": None, "channel_id": None, "updated_at": 0.0}
            with pytest.raises(discord_rpc.DiscordRpcError):
                discord_rpc.execute_discord_action("accept_call", channel_id="dm-99")
            with pytest.raises(discord_rpc.DiscordRpcError):
                discord_rpc.execute_discord_action("reject_call")

            # Con llamada entrante activa SÍ permite aceptar y limpia el estado
            with discord_rpc._state_lock:
                discord_rpc._cached_incoming_call = {
                    "active": True,
                    "caller_name": "Elena",
                    "channel_id": "dm-88",
                    "updated_at": time.monotonic(),
                }
            res_acc = discord_rpc.execute_discord_action("accept_call")
            assert res_acc["channel_id"] == "dm-88"
            assert discord_rpc.parse_incoming_call_payload(discord_rpc._cached_incoming_call)["active"] is False

    def test_fallback_toggle_deaf_also_mutes_and_informs_basic_mode(self):
        with discord_rpc._state_lock:
            discord_rpc._fallback_muted = False
            discord_rpc._fallback_deafened = False
        with patch.object(discord_rpc, "is_discord_process_running", return_value=True), \
             patch.object(discord_rpc, "get_discord_rpc_credentials", return_value=None), \
             patch.object(discord_rpc, "_send_discord_fallback_hotkey") as mock_hk:
            res = discord_rpc.execute_discord_action("toggle_deaf")
            assert res["mode"] == "fallback_hotkey"
            assert res["deaf"] is True
            assert res["mute"] is True
            assert "Modo básico" in res["message"]
            mock_hk.assert_called_once()
        with discord_rpc._state_lock:
            discord_rpc._fallback_muted = False
            discord_rpc._fallback_deafened = False


class TestDiscordGuiModal:
    """Verifica que el diálogo modal de Discord RPC en host/ui/gui.py renderiza todos sus controles."""

    def test_discord_rpc_dialog_renders_all_fields_and_buttons(self):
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
                 patch.object(gui, "get_discord_rpc_credentials", return_value=None), \
                 patch.object(gui, "has_discord_rpc_credentials", return_value=False):
                app = gui.HostDashboardApp(root, minimized=False, dev_mode=True)
                root.update_idletasks()
                assert app.btn_update.master.winfo_reqwidth() <= 720

                dlg = app._show_discord_rpc_dialog()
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
                assert len(entries) == 4
                assert entries[1][1] == "*"
                assert entries[2][0] == discord_rpc.DISCORD_DEFAULT_REDIRECT_URI
                assert entries[3][0] == discord_rpc.DEFAULT_STREAM_HOTKEY
                for required_btn in ("Ver", "Guardar", "Autorizar con Discord", "Eliminar credenciales", "Cerrar"):
                    assert required_btn in buttons
                dlg.destroy()
        finally:
            root.destroy()


class TestDiscordScreenShareAndStreamConfig:
    """Pruebas unitarias de Go Live (toggle_stream), focus_discord, stream_config y validación estricta."""

    def test_validate_and_parse_stream_hotkey_whitelist(self):
        norm, vks = discord_rpc.validate_and_parse_stream_hotkey("  Shift + Ctrl + F9 ")
        assert norm == "ctrl+shift+f9"
        assert vks == (0xA2, 0xA0, 0x78)

        norm2, vks2 = discord_rpc.validate_and_parse_stream_hotkey("alt+s")
        assert norm2 == "alt+s"
        assert vks2 == (0xA4, 0x53)

        # Combos inválidos, comandos shell o teclas fuera de lista blanca deben rechazarse
        for bad in (
            "",
            "f9",
            "ctrl+ctrl+f9",
            "ctrl+f13",
            "win+f9",
            "ctrl+shift+f9; calc.exe",
            "f9+ctrl",
            "ctrl+shift+a+b",
        ):
            with pytest.raises(ValueError):
                discord_rpc.validate_and_parse_stream_hotkey(bad)

    def test_set_stream_config_persistence_and_pydantic_validation(self, tmp_path):
        from pydantic import ValidationError
        from host.engine.contracts.commands import DiscordActionPayload

        cfg_file = tmp_path / "discord_stream_config.json"
        with patch.object(discord_rpc, "get_discord_stream_config_path", return_value=cfg_file):
            # Valores por defecto
            initial = discord_rpc.get_discord_stream_config()
            assert initial == {
                "stream_hotkey": "ctrl+shift+f9",
                "preferred_quality": "1080p",
                "preferred_fps": 60,
                "stream_audio": True,
            }

            # Guardar configuración válida incluso con Discord cerrado
            res = discord_rpc.execute_discord_action(
                action="set_stream_config",
                stream_hotkey="Alt+F10",
                preferred_quality="source",
                preferred_fps=30,
                stream_audio=False,
            )
            assert res["status"] == "success"
            assert res["stream_config"] == {
                "stream_hotkey": "alt+f10",
                "preferred_quality": "source",
                "preferred_fps": 30,
                "stream_audio": False,
            }
            assert cfg_file.exists()
            assert discord_rpc.get_discord_stream_config() == res["stream_config"]

        # Validación Pydantic estricta (extra="forbid" y whitelists cerradas)
        valid_payload = DiscordActionPayload(
            action="set_stream_config",
            stream_hotkey="ctrl+shift+f10",
            preferred_quality="720p",
            preferred_fps=15,
            stream_audio=True,
        )
        assert valid_payload.preferred_fps == 15

        with pytest.raises(ValidationError):
            DiscordActionPayload(action="set_stream_config")  # sin campos

        with pytest.raises(ValidationError):
            DiscordActionPayload(action="set_stream_config", preferred_quality="4k")

        with pytest.raises(ValidationError):
            DiscordActionPayload(action="set_stream_config", preferred_fps=120)

        with pytest.raises(ValidationError):
            DiscordActionPayload(action="set_stream_config", stream_hotkey="rm -rf /")

        with pytest.raises(ValidationError):
            DiscordActionPayload(action="toggle_mute", target_pid=1234)

        with pytest.raises(ValidationError):
            DiscordActionPayload(action="toggle_stream", unknown_extra="nope")  # type: ignore[call-arg]

    def test_toggle_stream_focuses_target_waits_120ms_and_sends_hotkey(self, tmp_path):
        cfg_file = tmp_path / "discord_stream_config.json"
        call_order = []

        def fake_focus(target_pid=None, window_title=None):
            call_order.append(("focus", target_pid, window_title))
            return {"hwnd": 9001, "pid": target_pid or 4242, "title": "Valorant"}

        def fake_sleep(seconds):
            call_order.append(("sleep", round(seconds, 3)))

        def fake_send_raw(vks):
            call_order.append(("send_raw", vks))

        with patch.object(discord_rpc, "get_discord_stream_config_path", return_value=cfg_file), \
             patch.object(discord_rpc, "is_discord_process_running", return_value=True), \
             patch.object(discord_rpc, "_focus_target_window_win32", side_effect=fake_focus), \
             patch.object(discord_rpc.time, "sleep", side_effect=fake_sleep), \
             patch.object(discord_rpc, "_send_raw_hotkey_win32", side_effect=fake_send_raw):
            res = discord_rpc.execute_discord_action("toggle_stream", target_pid=4242, window_title="Valorant")
            assert res["status"] == "success"
            assert res["target_pid"] == 4242
            assert res["target_title"] == "Valorant"
            assert call_order == [
                ("focus", 4242, "Valorant"),
                ("sleep", 0.12),
                ("send_raw", (0xA2, 0xA0, 0x78)),
            ]

            # Sin ventana destino -> envía directamente sobre la ventana activa sin esperar ni reenfocar
            call_order.clear()
            res_active = discord_rpc.execute_discord_action("toggle_stream")
            assert res_active["target_pid"] is None
            assert res_active["target_title"] == "Ventana activa actual"
            assert call_order == [("send_raw", (0xA2, 0xA0, 0x78))]

    def test_focus_discord_and_status_includes_stream_config_and_windows(self, tmp_path):
        cfg_file = tmp_path / "discord_stream_config.json"
        sample_windows = [
            {"pid": 1111, "title": "Visual Studio Code", "process_name": "Code.exe"},
            {"pid": 2222, "title": "Google Chrome", "process_name": "chrome.exe"},
        ]

        with patch.object(discord_rpc, "get_discord_stream_config_path", return_value=cfg_file), \
             patch.object(discord_rpc, "is_discord_process_running", return_value=True), \
             patch.object(discord_rpc, "get_discord_rpc_credentials", return_value=None), \
             patch.object(discord_rpc, "list_streamable_windows", return_value=sample_windows):
            status = discord_rpc.get_discord_status()
            assert status["stream_config"]["stream_hotkey"] == "ctrl+shift+f9"
            assert status["stream_windows"] == sample_windows
            assert status["noise_suppression"] is True
            assert status["echo_cancellation"] is True

        # focus_discord cuando Discord no tiene ventana visible (bandeja) devuelve error controlado
        with patch.object(discord_rpc, "is_discord_process_running", return_value=True), \
             patch.object(discord_rpc, "_find_discord_window_hwnd", return_value=None):
            with pytest.raises(discord_rpc.DiscordRpcError):
                discord_rpc.execute_discord_action("focus_discord")

        # toggle_noise_suppression y toggle_echo_cancellation por RPC
        captured_cmds = []

        def fake_rpc_exchange(creds, commands, timeout_seconds=1.5):
            captured_cmds.extend(commands)
            out = []
            for cmd, args in commands:
                if cmd == "GET_VOICE_SETTINGS":
                    out.append({"cmd": cmd, "evt": None, "data": {"noise_suppression": True, "echo_cancellation": False}})
                elif cmd == "SET_VOICE_SETTINGS":
                    out.append({"cmd": cmd, "evt": None, "data": {
                        "noise_suppression": args.get("noise_suppression", True),
                        "echo_cancellation": args.get("echo_cancellation", False),
                    }})
            return out

        with patch.object(discord_rpc, "is_discord_process_running", return_value=True), \
             patch.object(discord_rpc, "get_discord_rpc_credentials", return_value={"client_id": "123"}), \
             patch.object(discord_rpc, "_rpc_session_exchange", side_effect=fake_rpc_exchange):
            res_ns = discord_rpc.execute_discord_action("toggle_noise_suppression")
            assert res_ns["noise_suppression"] is False
            assert ("SET_VOICE_SETTINGS", {"noise_suppression": False}) in captured_cmds

            res_ec = discord_rpc.execute_discord_action("toggle_echo_cancellation")
            assert res_ec["echo_cancellation"] is True
            assert ("SET_VOICE_SETTINGS", {"echo_cancellation": True}) in captured_cmds

    def test_send_raw_hotkey_releases_all_keys_in_reverse_order_even_on_error(self):
        from host.engine.handlers import input_remote

        batches = []
        sleeps = []

        def fake_dispatch(inputs, force_desktop_sync=False):
            batches.append([
                (int(i.union.ki.wVk), int(i.union.ki.wScan), int(i.union.ki.dwFlags))
                for i in inputs
            ])
            return len(inputs)

        with patch.object(discord_rpc.sys, "platform", "win32"), \
             patch.object(discord_rpc, "_sync_input_desktop"), \
             patch.object(input_remote, "_dispatch_win32_inputs", side_effect=fake_dispatch), \
             patch.object(discord_rpc.time, "sleep", side_effect=lambda s: sleeps.append(s)):
            discord_rpc._send_raw_hotkey_win32((0xA2, 0xA0, 0x78))

        assert len(batches) == 2
        assert len(sleeps) == 1 and 0.025 <= sleeps[0] <= 0.08
        # Primer lote: KEY_DOWN en orden directo (Ctrl, Shift, F9)
        assert [vk for vk, _scan, flags in batches[0] if flags == 0] == [0xA2, 0xA0, 0x78]
        # Segundo lote: KEY_UP en orden inverso (F9, Shift, Ctrl)
        assert [
            vk for vk, _scan, flags in batches[1]
            if flags == input_remote.KEYEVENTF_KEYUP
        ] == [0x78, 0xA0, 0xA2]

        # Incluso si ocurre una excepción durante la pausa, finally SIEMPRE libera las teclas en orden inverso
        batches.clear()
        with patch.object(discord_rpc.sys, "platform", "win32"), \
             patch.object(discord_rpc, "_sync_input_desktop"), \
             patch.object(input_remote, "_dispatch_win32_inputs", side_effect=fake_dispatch), \
             patch.object(discord_rpc.time, "sleep", side_effect=RuntimeError("interrupted")):
            with pytest.raises(RuntimeError):
                discord_rpc._send_raw_hotkey_win32((0xA2, 0xA0, 0x78))

        assert len(batches) == 2
        assert [
            vk for vk, _scan, flags in batches[1]
            if flags == input_remote.KEYEVENTF_KEYUP
        ] == [0x78, 0xA0, 0xA2]

    def test_list_streamable_windows_failure_does_not_break_discord_status(self):
        fake_creds = {"client_id": "1234567890", "client_secret": None, "access_token": "tok"}
        fake_responses = [
            {"data": {"mute": True, "deaf": False, "noise_suppression": True, "echo_cancellation": True}},
            {"data": {"id": "chan-9", "name": "Squad", "voice_states": []}},
        ]
        with patch.object(discord_rpc, "is_discord_process_running", return_value=True), \
             patch.object(discord_rpc, "get_discord_rpc_credentials", return_value=fake_creds), \
             patch.object(discord_rpc, "_rpc_session_exchange", return_value=fake_responses), \
             patch.object(discord_rpc, "list_streamable_windows", side_effect=RuntimeError("Win32 EnumWindows failed")):
            status = discord_rpc.get_discord_status()
            assert status["discord_running"] is True
            assert status["rpc_connected"] is True
            assert status["mute"] is True
            assert status["in_voice_channel"] is True
            assert status["channel_name"] == "Squad"
            assert status["stream_windows"] == []

    def test_toggle_stream_graceful_when_closed_or_not_in_voice_and_nonblocking_rpc_lock(self, tmp_path):
        import threading

        cfg_file = tmp_path / "discord_stream_config.json"

        # 1. Discord cerrado -> respuesta limpia sin excepción
        with patch.object(discord_rpc, "get_discord_stream_config_path", return_value=cfg_file), \
             patch.object(discord_rpc, "is_discord_process_running", return_value=False):
            res_closed = discord_rpc.execute_discord_action("toggle_stream")
            assert res_closed["ok"] is False
            assert res_closed["stream_triggered"] is False
            assert "Discord no está abierto" in res_closed["message"]

        # 2. RPC conectado pero fuera de canal de voz -> respuesta limpia sin enviar atajo ni excepción
        prev_conn = discord_rpc._rpc_client.rpc_connected_snapshot
        prev_voice = discord_rpc._rpc_client.in_voice_channel_snapshot
        try:
            discord_rpc._rpc_client.rpc_connected_snapshot = True
            discord_rpc._rpc_client.in_voice_channel_snapshot = False
            with patch.object(discord_rpc, "get_discord_stream_config_path", return_value=cfg_file), \
                 patch.object(discord_rpc, "is_discord_process_running", return_value=True), \
                 patch.object(discord_rpc, "_send_raw_hotkey_win32") as mock_send:
                res_no_voice = discord_rpc.execute_discord_action("toggle_stream")
                assert res_no_voice["ok"] is False
                assert res_no_voice["stream_triggered"] is False
                assert "canal de voz" in res_no_voice["message"]
                mock_send.assert_not_called()

            # 3. Con RPC en voz y _rpc_client._lock retenido en otro hilo -> toggle_stream NO se bloquea
            discord_rpc._rpc_client.in_voice_channel_snapshot = True
            lock_held = threading.Event()
            release_lock = threading.Event()

            def hold_rpc_lock():
                with discord_rpc._rpc_client._lock:
                    lock_held.set()
                    release_lock.wait(timeout=3.0)

            holder = threading.Thread(target=hold_rpc_lock, daemon=True)
            holder.start()
            assert lock_held.wait(timeout=1.0)
            try:
                with patch.object(discord_rpc, "get_discord_stream_config_path", return_value=cfg_file), \
                     patch.object(discord_rpc, "is_discord_process_running", return_value=True), \
                     patch.object(discord_rpc, "_send_raw_hotkey_win32") as mock_send:
                    res_ok = discord_rpc.execute_discord_action("toggle_stream")
                    assert res_ok["ok"] is True
                    assert res_ok["stream_triggered"] is True
                    mock_send.assert_called_once()
            finally:
                release_lock.set()
                holder.join(timeout=1.0)
        finally:
            discord_rpc._rpc_client.rpc_connected_snapshot = prev_conn
            discord_rpc._rpc_client.in_voice_channel_snapshot = prev_voice
