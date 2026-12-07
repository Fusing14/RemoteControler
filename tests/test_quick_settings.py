"""
Pruebas unitarias y de seguridad Zero-Trust para el Centro de Control (Win + A):
`QUICK_SETTINGS_STATUS`, `QUICK_SETTINGS_SET`, lista blanca estricta Pydantic,
codificación/decodificación de Luz Nocturna (CloudStore), brillo (WMI/DDC) y Dispatcher.
"""

import secrets
import time
from pathlib import Path
from unittest.mock import patch

import pytest
from pydantic import ValidationError

from host.core.crypto.signer import (
    compute_device_id,
    generate_ed25519_keypair,
    public_key_to_raw_bytes,
    sign_canonical,
)
from host.core.security.anti_replay import AntiReplayValidator
from host.core.storage.device_store import TrustedDeviceStore
from host.engine.contracts.commands import (
    CommandCatalog,
    QuickSettingsSetPayload,
)
from host.engine.contracts.envelope import SignedEnvelope
from host.engine.dispatcher import CommandDispatcher, ExecutionStatus
from host.engine.handlers import quick_settings


class TestQuickSettingsContracts:
    """Verifica el esquema Pydantic y la lista blanca cerrada de `QUICK_SETTINGS_SET`."""

    def test_allowed_settings_and_valid_values(self):
        p_bt = QuickSettingsSetPayload(setting="bluetooth", enabled=True)
        assert p_bt.setting == "bluetooth"
        assert p_bt.enabled is True

        p_wifi = QuickSettingsSetPayload(setting="wifi", enabled=False)
        assert p_wifi.setting == "wifi"
        assert p_wifi.enabled is False

        p_nl = QuickSettingsSetPayload(setting="night_light", enabled=True)
        assert p_nl.setting == "night_light"
        assert p_nl.enabled is True

        p_br = QuickSettingsSetPayload(setting="brightness", value=75)
        assert p_br.setting == "brightness"
        assert p_br.value == 75

    def test_invalid_setting_and_out_of_range_values_rejected(self):
        with pytest.raises(ValidationError):
            QuickSettingsSetPayload(setting="airplane_exec", enabled=True)
        with pytest.raises(ValidationError):
            QuickSettingsSetPayload(setting="brightness", value=101)
        with pytest.raises(ValidationError):
            QuickSettingsSetPayload(setting="brightness", value=-1)
        with pytest.raises(ValidationError):
            QuickSettingsSetPayload(setting="brightness", enabled=True)
        with pytest.raises(ValidationError):
            QuickSettingsSetPayload(setting="wifi", value=1)
        with pytest.raises(ValidationError):
            QuickSettingsSetPayload(setting="wifi")
        with pytest.raises(ValidationError):
            QuickSettingsSetPayload(setting="wifi", enabled=True, extra_field="forbidden")


class TestQuickSettingsHandlers:
    """Verifica lógica interna de Luz Nocturna, brillo, radios y estado agregado."""

    def test_night_light_cloudstore_blob_roundtrip(self):
        # Construir un blob realista en estado OFF (marcador 0x13 en offset 18, sin 0x10 0x00)
        base_off = bytearray(41)
        base_off[18] = 0x13
        base_off[22] = 0x43
        base_off[23] = 0x42
        assert quick_settings._decode_night_light_enabled(bytes(base_off)) is False

        toggled_on = quick_settings._encode_night_light_blob(bytes(base_off), True)
        assert quick_settings._decode_night_light_enabled(toggled_on) is True

        toggled_off = quick_settings._encode_night_light_blob(toggled_on, False)
        assert quick_settings._decode_night_light_enabled(toggled_off) is False

    def test_get_quick_settings_status_aggregates_all_subsystems(self):
        with patch.object(
            quick_settings,
            "get_radios_state",
            return_value=(
                {"available": True, "enabled": True, "ssid": "MiFibra5G"},
                {"available": True, "enabled": False},
            ),
        ), patch.object(
            quick_settings,
            "get_brightness_state",
            return_value={"available": True, "level": 64, "method": "wmi"},
        ), patch.object(
            quick_settings,
            "get_night_light_state",
            return_value={"available": True, "enabled": True},
        ), patch.object(
            quick_settings,
            "_get_audio_summary",
            return_value={"volume_percent": 80, "volume_muted": False, "output_device": "Altavoces"},
        ):
            st = quick_settings.get_quick_settings_status()
            assert st["wifi"]["enabled"] is True
            assert st["wifi"]["ssid"] == "MiFibra5G"
            assert st["bluetooth"]["available"] is True
            assert st["bluetooth"]["enabled"] is False
            assert st["brightness"]["available"] is True
            assert st["brightness"]["level"] == 64
            assert st["night_light"]["enabled"] is True
            assert st["volume_percent"] == 80
            assert st["output_device"] == "Altavoces"

    def test_execute_quick_setting_brightness_fallback_and_errors(self):
        # 1. WMI falla pero DDC/CI tiene éxito
        with patch.object(quick_settings, "_set_wmi_brightness", return_value=False), \
             patch.object(quick_settings, "_set_ddcci_brightness", return_value=True):
            res = quick_settings.execute_quick_setting("brightness", value=45)
            assert res["setting"] == "brightness"
            assert res["brightness"]["level"] == 45
            assert res["brightness"]["method"] == "ddcci"

        # 2. Ambos fallan -> QuickSettingsError limpia
        with patch.object(quick_settings, "_set_wmi_brightness", return_value=False), \
             patch.object(quick_settings, "_set_ddcci_brightness", return_value=False):
            with pytest.raises(quick_settings.QuickSettingsError):
                quick_settings.execute_quick_setting("brightness", value=50)

        # 3. Setting fuera de lista blanca -> ValueError
        with pytest.raises(ValueError):
            quick_settings.execute_quick_setting("cmd_exec", enabled=True)


class TestQuickSettingsDispatcherIntegration:
    """Verifica el enrutamiento Zero-Trust de QUICK_SETTINGS_* en CommandDispatcher."""

    @staticmethod
    def _build_env(tmp_path: Path):
        store = TrustedDeviceStore(vault_dir=tmp_path / "vault_qs")
        anti_replay = AntiReplayValidator(max_clock_skew_seconds=30, nonce_ttl_seconds=60)
        dispatcher = CommandDispatcher(store, anti_replay)
        priv, pub = generate_ed25519_keypair()
        pub_bytes = public_key_to_raw_bytes(pub)
        dev_id = compute_device_id(pub_bytes)
        store.register_device(dev_id, pub_bytes, label="Test Phone QS")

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

    def test_dispatcher_routes_quick_settings_status_and_set(self, tmp_path: Path):
        dispatcher, make_env = self._build_env(tmp_path)

        fake_status = {
            "wifi": {"available": True, "enabled": True, "ssid": "HomeWiFi"},
            "bluetooth": {"available": False, "enabled": False},
            "brightness": {"available": True, "level": 70, "method": "wmi"},
            "night_light": {"available": True, "enabled": False},
            "volume_percent": 55,
            "volume_muted": False,
            "output_device": "Auriculares",
        }
        with patch("host.engine.dispatcher.get_quick_settings_status", return_value=fake_status):
            resp = dispatcher.dispatch_safe(make_env(CommandCatalog.QUICK_SETTINGS_STATUS, {}))
            assert resp.status == ExecutionStatus.SUCCESS
            assert resp.data["brightness"]["level"] == 70

        with patch(
            "host.engine.dispatcher.execute_quick_setting",
            return_value={"status": "success", "setting": "night_light", "night_light": {"available": True, "enabled": True}},
        ):
            resp_set = dispatcher.dispatch_safe(
                make_env(CommandCatalog.QUICK_SETTINGS_SET, {"setting": "night_light", "enabled": True})
            )
            assert resp_set.status == ExecutionStatus.SUCCESS
            assert resp_set.data["night_light"]["enabled"] is True

        # Payload inválido rechazado por Pydantic antes de llegar al handler
        resp_bad = dispatcher.dispatch_safe(
            make_env(CommandCatalog.QUICK_SETTINGS_SET, {"setting": "format_c", "enabled": True})
        )
        assert resp_bad.status != ExecutionStatus.SUCCESS
