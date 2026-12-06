"""
Pruebas unitarias y de seguridad Zero-Trust para la integración con Discord RPC / Local IPC
(`DISCORD_STATUS` y `DISCORD_ACTION`).
"""

import secrets
import time
from pathlib import Path
from unittest.mock import patch

import pytest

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
                            "user": {"id": "u1", "username": "Marco"},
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
            assert status["participants"][0]["name"] == "Marco"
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
