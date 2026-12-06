"""
Pruebas unitarias exhaustivas para las nuevas capacidades del Host:
- TAREA 2: Descubrimiento y lanzamiento seguro de apps Microsoft Store / UWP (Spotify, WhatsApp).
- TAREA 3: Validación Zero-Trust de OPEN_URL (http/https válidos y rechazo de file://, javascript:, cmd:, ms-msdt:).
- TAREA 4: Mezclador de Audio por App (AUDIO_SESSIONS_LIST / AUDIO_SESSION_SET_VOLUME con COM CoInitialize/CoUninitialize).
- TAREA 5: Trackpad y Teclado Remoto (MOUSE_MOVE_RELATIVE, MOUSE_SCROLL, KEYBOARD_TYPE Unicode ñ/acentos, KEYBOARD_KEY allowlist).
- TAREA 6: Monitor de Rendimiento en Vivo (SYSTEM_STATS con fallback seguro sin sensor de GPU).
"""

import json
import secrets
import sys
import time
from pathlib import Path
from unittest.mock import MagicMock

import pytest
from pydantic import ValidationError

from host.core.crypto.signer import (
    compute_device_id,
    generate_ed25519_keypair,
    public_key_to_raw_bytes,
    sign_canonical,
)
from host.core.discovery.app_scanner import (
    is_valid_shell_appsfolder_target,
    launch_system_app,
    scan_uwp_start_apps,
)
from host.core.discovery.system_monitor import get_system_stats
from host.core.security.anti_replay import AntiReplayValidator
from host.core.storage.device_store import TrustedDeviceStore
from host.engine.contracts.commands import (
    AppLaunchPayload,
    AppPlatform,
    AudioSessionSetVolumePayload,
    CommandCatalog,
    KeyboardKeyPayload,
    KeyboardTypePayload,
    MouseMoveRelativePayload,
    MouseScrollPayload,
    OpenUrlPayload,
)
from host.engine.contracts.envelope import SignedEnvelope
from host.engine.dispatcher import CommandDispatcher, ExecutionStatus
from host.engine.handlers.audio_mixer import (
    format_friendly_app_name,
    list_audio_sessions,
    set_audio_session_volume,
)
from host.engine.handlers.input_remote import (
    ALLOWED_SPECIAL_KEYS,
    execute_keyboard_key,
    execute_keyboard_type,
    execute_mouse_move_relative,
    execute_mouse_scroll,
)


@pytest.fixture
def signed_dispatcher_env(tmp_path: Path):
    store = TrustedDeviceStore(vault_dir=tmp_path / "vault_new_screens")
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

    return {"dispatcher": dispatcher, "make_env": make_env}


# =====================================================================
# TAREA 2: Spotify / Microsoft Store / UWP
# =====================================================================

def test_uwp_spotify_discovery_validation_and_launch(monkeypatch):
    """Descubre Spotify/WhatsApp UWP vía Get-StartApps y los lanza de forma segura."""
    fake_json = json.dumps([
        {"Name": "Spotify", "AppID": "SpotifyAB.SpotifyMusic_zpdnekdrzrea0!Spotify"},
        {"Name": "WhatsApp", "AppID": "5319275A.WhatsAppDesktop_cv1g1gvanyjgm!App"},
        {"Name": "Uninstall Tool", "AppID": "Bad.Uninstall!App"},
    ]).encode("utf-8")

    monkeypatch.setattr("host.core.discovery.app_scanner.sys.platform", "win32")
    monkeypatch.setattr(
        "host.core.discovery.app_scanner.subprocess.run",
        lambda *args, **kwargs: MagicMock(returncode=0, stdout=fake_json),
    )

    uwp_apps = scan_uwp_start_apps()
    names = {a["name"] for a in uwp_apps}
    assert "Spotify" in names
    assert "WhatsApp" in names
    assert "Uninstall Tool" not in names

    spotify = next(a for a in uwp_apps if a["name"] == "Spotify")
    assert spotify["target_path"] == r"shell:AppsFolder\SpotifyAB.SpotifyMusic_zpdnekdrzrea0!Spotify"
    assert is_valid_shell_appsfolder_target(spotify["target_path"]) is True

    # Validar contrato AppLaunchPayload con Spotify UWP
    payload = AppLaunchPayload(
        platform=AppPlatform.SYSTEM,
        app_id=spotify["app_id"],
        target_path=spotify["target_path"],
    )
    assert payload.target_path == spotify["target_path"]

    # Rechazar metacaracteres peligrosos en UWP / rutas
    assert is_valid_shell_appsfolder_target(r"shell:AppsFolder\Spotify;calc.exe") is False
    assert is_valid_shell_appsfolder_target(r"shell:AppsFolder\..\evil") is False
    with pytest.raises(ValidationError):
        AppLaunchPayload(platform=AppPlatform.SYSTEM, target_path=r"C:\app.exe $env:USERNAME")

    # Simular lanzamiento seguro con os.startfile
    launched_targets = []
    monkeypatch.setattr("os.startfile", lambda target: launched_targets.append(target), raising=False)
    assert launch_system_app(target_path=spotify["target_path"]) is True
    assert launched_targets == [spotify["target_path"]]


# =====================================================================
# TAREA 3: OPEN_URL Zero-Trust
# =====================================================================

def test_open_url_valid_and_zero_trust_rejections():
    """Acepta http/https y rechaza file://, javascript:, cmd:, ms-msdt:, espacios y control chars."""
    p1 = OpenUrlPayload(url="youtube.com")
    assert p1.url == "https://youtube.com"

    p2 = OpenUrlPayload(url="https://github.com/Fusing14/RemoteControler")
    assert p2.url == "https://github.com/Fusing14/RemoteControler"

    p3 = OpenUrlPayload(url="http://localhost:8080/status")
    assert p3.url == "http://localhost:8080/status"

    forbidden_urls = [
        "file:///C:/Windows/System32/cmd.exe",
        "javascript:alert(1)",
        "cmd:/c calc.exe",
        "ms-msdt:/id PCWDiagnostic",
        "data:text/html,<script>alert(1)</script>",
        "https://example.com/path with spaces",
        "https://example.com/\r\nX-Injected: 1",
        "https://example.com/" + "a" * 2100,
    ]
    for bad in forbidden_urls:
        with pytest.raises(ValidationError, match="."):
            OpenUrlPayload(url=bad)


# =====================================================================
# TAREA 4: Mezclador de Volumen por Aplicación (pycaw + COM)
# =====================================================================

def test_audio_mixer_list_and_set_volume_with_mocked_pycaw(monkeypatch, signed_dispatcher_env):
    """Verifica AUDIO_SESSIONS_LIST y AUDIO_SESSION_SET_VOLUME con pycaw mockeado y COM seguro."""
    com_calls = []

    class FakeComtypes:
        CLSCTX_ALL = 23

        @staticmethod
        def CoInitialize():
            com_calls.append("init")

        @staticmethod
        def CoUninitialize():
            com_calls.append("uninit")

    class FakeSimpleVol:
        def __init__(self, vol: float, muted: bool):
            self.vol = vol
            self.muted = muted

        def GetMasterVolume(self):
            return self.vol

        def SetMasterVolume(self, v, _ctx):
            self.vol = v

        def GetMute(self):
            return int(self.muted)

        def SetMute(self, m, _ctx):
            self.muted = bool(m)

    class FakeMasterEndpoint:
        def __init__(self):
            self.vol = 0.8
            self.muted = False

        def GetMasterVolumeLevelScalar(self):
            return self.vol

        def SetMasterVolumeLevelScalar(self, v, _ctx):
            self.vol = v

        def GetMute(self):
            return int(self.muted)

        def SetMute(self, m, _ctx):
            self.muted = bool(m)

    master_ep = FakeMasterEndpoint()
    spotify_vol = FakeSimpleVol(0.55, False)
    chrome_vol = FakeSimpleVol(0.90, True)

    fake_spotify_session = MagicMock()
    fake_spotify_session.Process = MagicMock(pid=4242)
    fake_spotify_session.Process.name.return_value = "Spotify.exe"
    fake_spotify_session.SimpleAudioVolume = spotify_vol

    fake_chrome_session = MagicMock()
    fake_chrome_session.Process = MagicMock(pid=5151)
    fake_chrome_session.Process.name.return_value = "chrome.exe"
    fake_chrome_session.SimpleAudioVolume = chrome_vol

    class FakeAudioUtilities:
        @staticmethod
        def GetSpeakers():
            dev = MagicMock()
            dev.EndpointVolume = master_ep
            return dev

        @staticmethod
        def GetAllSessions():
            return [fake_spotify_session, fake_chrome_session]

    monkeypatch.setattr("host.engine.handlers.audio_mixer.sys.platform", "win32")
    monkeypatch.setattr("host.engine.handlers.audio_mixer.comtypes", FakeComtypes)
    monkeypatch.setattr("host.engine.handlers.audio_mixer.AudioUtilities", FakeAudioUtilities)
    monkeypatch.setattr("host.engine.handlers.audio_mixer.IAudioEndpointVolume", object)

    assert format_friendly_app_name("spotify.exe") == "Spotify"
    assert format_friendly_app_name("chrome.exe") == "Google Chrome"

    # 1. Listar sesiones vía dispatcher
    dispatcher = signed_dispatcher_env["dispatcher"]
    env_list = signed_dispatcher_env["make_env"](CommandCatalog.AUDIO_SESSIONS_LIST, {})
    res_list = dispatcher.dispatch(env_list)
    assert res_list.status == ExecutionStatus.SUCCESS
    assert res_list.data["available"] is True
    assert res_list.data["master_volume"] == 0.8
    assert len(res_list.data["sessions"]) == 2
    assert com_calls == ["init", "uninit"]

    # 2. Ajustar volumen de Spotify vía dispatcher
    env_set = signed_dispatcher_env["make_env"](
        CommandCatalog.AUDIO_SESSION_SET_VOLUME,
        {"pid": 4242, "name": "Spotify.exe", "volume": 0.35, "mute": False},
    )
    res_set = dispatcher.dispatch(env_set)
    assert res_set.status == ExecutionStatus.SUCCESS
    assert spotify_vol.vol == pytest.approx(0.35, abs=0.01)

    # 3. Ajustar volumen maestro
    res_master = set_audio_session_volume(is_master=True, volume=0.45, mute=True)
    assert res_master["updated"] is True
    assert master_ep.vol == pytest.approx(0.45, abs=0.01)
    assert master_ep.muted is True

    # 4. Validación estricta de rangos en Pydantic
    with pytest.raises(ValidationError):
        AudioSessionSetVolumePayload(is_master=True, volume=1.5)
    with pytest.raises(ValidationError):
        AudioSessionSetVolumePayload(is_master=True, volume=-0.1)
    with pytest.raises(ValidationError):
        AudioSessionSetVolumePayload(is_master=False)  # Sin pid ni name


# =====================================================================
# TAREA 5: Trackpad y Teclado Remoto
# =====================================================================

def test_input_remote_handlers_and_unicode_and_allowlist(monkeypatch, signed_dispatcher_env):
    """Verifica MOUSE_MOVE_RELATIVE, MOUSE_SCROLL, KEYBOARD_TYPE Unicode y allowlist de KEYBOARD_KEY."""
    dispatched_batches = []
    monkeypatch.setattr(
        "host.engine.handlers.input_remote._dispatch_win32_inputs",
        lambda batch: (dispatched_batches.append(batch), len(batch))[1],
    )
    monkeypatch.setattr("host.engine.handlers.input_remote._send_mouse_event", lambda *a, **k: None)
    monkeypatch.setattr("host.engine.handlers.input_remote._sync_input_desktop", lambda: True)

    dispatcher = signed_dispatcher_env["dispatcher"]

    # 1. Movimiento relativo + clic opcional
    env_move = signed_dispatcher_env["make_env"](
        CommandCatalog.MOUSE_MOVE_RELATIVE,
        {"dx": 25, "dy": -15, "button": "left"},
    )
    res_move = dispatcher.dispatch(env_move)
    assert res_move.status == ExecutionStatus.SUCCESS
    assert res_move.data["dx"] == 25
    assert res_move.data["dy"] == -15
    assert res_move.data["button"] == "left"

    # 2. Scroll vertical y horizontal
    env_scroll = signed_dispatcher_env["make_env"](
        CommandCatalog.MOUSE_SCROLL,
        {"delta_y": -120, "delta_x": 60},
    )
    res_scroll = dispatcher.dispatch(env_scroll)
    assert res_scroll.status == ExecutionStatus.SUCCESS
    assert res_scroll.data["delta_y"] == -120

    # 3. Escritura Unicode con ñ, acentos y €
    sample_text = "¡Hola España! áéíóú Ñ € 123"
    env_type = signed_dispatcher_env["make_env"](
        CommandCatalog.KEYBOARD_TYPE,
        {"text": sample_text},
    )
    res_type = dispatcher.dispatch(env_type)
    assert res_type.status == ExecutionStatus.SUCCESS
    assert res_type.data["chars_typed"] == len(sample_text)

    # 4. Teclas especiales permitidas
    for allowed_key in ("enter", "backspace", "copy", "paste", "win_d", "alt_tab"):
        env_key = signed_dispatcher_env["make_env"](
            CommandCatalog.KEYBOARD_KEY,
            {"key": allowed_key},
        )
        res_key = dispatcher.dispatch(env_key)
        assert res_key.status == ExecutionStatus.SUCCESS
        assert res_key.data["key"] == allowed_key

    # 5. Validaciones Zero-Trust (rangos y allowlist)
    with pytest.raises(ValidationError):
        MouseMoveRelativePayload(dx=999, dy=0)
    with pytest.raises(ValidationError):
        MouseScrollPayload(delta_y=9999)
    with pytest.raises(ValidationError):
        KeyboardTypePayload(text="a" * 300)
    with pytest.raises(ValidationError):
        KeyboardTypePayload(text="bad\x00char")
    with pytest.raises(ValidationError):
        KeyboardKeyPayload(key="win_r")  # Prohibido abrir diálogo Ejecutar
    with pytest.raises(ValueError):
        execute_keyboard_key("ctrl_alt_del")


# =====================================================================
# TAREA 6: Monitor de Rendimiento en Vivo (SYSTEM_STATS)
# =====================================================================

def test_system_stats_complete_and_gpu_null_fallback(monkeypatch, signed_dispatcher_env):
    """Verifica formato completo de SYSTEM_STATS y fallback null seguro cuando no hay sensor GPU."""
    monkeypatch.setattr("host.core.discovery.system_monitor._probe_nvidia_gpu", lambda: None)
    monkeypatch.setattr(
        "host.core.discovery.system_monitor._probe_windows_generic_gpu",
        lambda: {
            "name": None,
            "usage_percent": None,
            "temp_c": None,
            "vram_used_mb": None,
            "vram_total_mb": None,
        },
    )

    dispatcher = signed_dispatcher_env["dispatcher"]
    env_stats = signed_dispatcher_env["make_env"](CommandCatalog.SYSTEM_STATS, {})
    res = dispatcher.dispatch(env_stats)

    assert res.status == ExecutionStatus.SUCCESS
    data = res.data
    assert "cpu" in data and 0.0 <= data["cpu"]["percent"] <= 100.0
    assert data["cpu"]["cores_logical"] >= 1
    assert "ram" in data and data["ram"]["total_gb"] > 0
    assert "gpu" in data and data["gpu"]["usage_percent"] is None
    assert data["gpu"]["temp_c"] is None
    assert "disk" in data and data["disk"]["total_gb"] > 0
    assert "network" in data and data["network"]["upload_kbps"] >= 0.0
    assert data["network"]["download_kbps"] >= 0.0
    assert isinstance(data["uptime_seconds"], int) and data["uptime_seconds"] >= 0
