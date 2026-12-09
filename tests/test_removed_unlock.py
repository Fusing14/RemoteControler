"""Compatibility tests using in-process ASGI and inert collaborators."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import sys
import time
from unittest.mock import Mock

import pytest
from starlette.testclient import TestClient

from host import main
from host.core.crypto.signer import generate_ed25519_keypair, sign_canonical, public_key_to_raw_bytes, compute_device_id
from host.core.security.elevation import is_elevated_admin
from host.core.security.rate_limiter import RateLimiter
from host.core.storage.host_config import remove_legacy_unlock_files
from host.engine.contracts.commands import CommandCatalog
from host.transport.server import create_app
from host.ui.web_panel import create_web_panel_app


def test_removed_command_never_reaches_dispatch():
    key, public = generate_ed25519_keypair()
    envelope = dict(command_id="UNLOCK_PC", device_id=compute_device_id(public_key_to_raw_bytes(public)),
                    timestamp_utc=int(time.time()), nonce="01" * 16, payload={})
    envelope["signature"] = sign_canonical(key, envelope)
    dispatcher, store, audit = Mock(), Mock(), Mock()
    app = create_app(dispatcher, store, Mock(), RateLimiter(max_failures=50), audit,
                     allow_loopback=True, notification_watcher=Mock(), enable_notifications_push=False)

    def send(message):
        with TestClient(app).websocket_connect("/ws/control") as socket:
            socket.send_json(message)
            return socket.receive_json()

    messages = [envelope, envelope, {**envelope, "signature": ""}, {}]
    with ThreadPoolExecutor(max_workers=4) as pool:
        results = list(pool.map(send, messages))
    assert results == [dict(status="REJECTED", message="Formato de SignedEnvelope inválido.",
                            error_code="INVALID_ENVELOPE")] * len(messages)
    dispatcher.dispatch_safe.assert_not_called()
    store.get_device_public_key.assert_not_called()
    assert "UNLOCK_PC" not in {cmd.value for cmd in CommandCatalog}
    assert "SYS_POWER" in {cmd.value for cmd in CommandCatalog}


def test_removed_config_and_cli(monkeypatch, capsys):
    controller = Mock()
    client = TestClient(create_web_panel_app(controller, bound_port=8765, session_token="demo"),
                        base_url="http://127.0.0.1:8765")
    client.get("/?token=demo", follow_redirects=False)
    response = client.post("/api/config", json={"security": {"unlock_pin": "synthetic-only"}})
    assert response.status_code == 422
    assert "synthetic-only" not in response.text
    controller.update_config.assert_not_called()
    monkeypatch.setattr(sys, "argv", ["host", "set-pin", "synthetic-only"])
    with pytest.raises(SystemExit) as caught:
        main.main()
    assert caught.value.code == 2
    assert "synthetic-only" not in capsys.readouterr().err


def test_legacy_cleanup_is_selective(tmp_path):
    for name in ("unlock_pin.dat", "unlock_pin.tmp", "trusted_devices.json", "spotify.dat"):
        (tmp_path / name).write_bytes(b"synthetic")
    remove_legacy_unlock_files(tmp_path)
    remove_legacy_unlock_files(tmp_path)
    assert sorted(p.name for p in tmp_path.iterdir()) == ["spotify.dat", "trusted_devices.json"]


def test_cleanup_failure_is_sanitized(tmp_path, monkeypatch, caplog):
    def denied(self, **kwargs):
        raise PermissionError("synthetic-private-diagnostic")

    monkeypatch.setattr(Path, "unlink", denied)
    remove_legacy_unlock_files(tmp_path)
    assert "pendiente" in caplog.text
    assert "synthetic-private-diagnostic" not in caplog.text


def test_shared_elevation_query_is_still_available():
    assert isinstance(is_elevated_admin(), bool)
