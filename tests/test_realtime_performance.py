"""
Pruebas unitarias y de rendimiento en tiempo real para:
1. Ruta rápida de alta frecuencia para Touchpad (MOUSE_MOVE_RELATIVE / MOUSE_SCROLL)
   sin saturación de audit.log ni bloqueo por ACK, preservando Zero-Trust.
2. Captura de pantalla de altos FPS en screen.py (reutilización de mss.mss() por hilo,
   JPEG 4:2:0 subsampling=2 y caché acotada).
3. Cola acotada (bounded queue) y descarte de paquetes antiguos en audio_stream.py.
4. Purga O(1) amortizada en AntiReplayValidator bajo alto flujo de nonces.
"""

import base64
import json
import secrets
import time
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import MagicMock, patch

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
from host.engine.dispatcher import CommandDispatcher
from host.engine.handlers import audio_stream, screen
from host.transport.server import create_app


def _make_signed(priv, dev_id: str, cmd: CommandCatalog, payload: dict) -> dict:
    canon = {
        "device_id": dev_id,
        "timestamp_utc": int(time.time()),
        "nonce": secrets.token_hex(16),
        "command_id": cmd.value,
        "payload": payload,
    }
    return {**canon, "signature": sign_canonical(priv, canon)}


class TestTouchpadFastPathAndZeroTrust:
    """Verifica el despacho de alta frecuencia (>60 Hz) para MOUSE_MOVE_RELATIVE y MOUSE_SCROLL."""

    def test_high_freq_mouse_moves_bypass_disk_audit_and_ack_while_enforcing_zero_trust(self, tmp_path: Path):
        store = TrustedDeviceStore(vault_dir=tmp_path / "vault_perf")
        anti_replay = AntiReplayValidator(max_clock_skew_seconds=30, nonce_ttl_seconds=60)
        dispatcher = CommandDispatcher(store, anti_replay)
        pairing = PairingManager(store)
        rl = RateLimiter(max_rate_per_second=10.0, bucket_capacity=15.0)
        audit = AuditLogger(audit_dir=tmp_path / "audit_perf")

        priv, pub = generate_ed25519_keypair()
        pub_bytes = public_key_to_raw_bytes(pub)
        dev_id = compute_device_id(pub_bytes)
        store.register_device(dev_id, pub_bytes, label="Fast Touchpad")

        app = create_app(
            dispatcher=dispatcher,
            device_store=store,
            pairing_manager=pairing,
            rate_limiter=rl,
            audit_logger=audit,
            allow_loopback=True,
        )
        client = TestClient(app)

        with patch("host.engine.handlers.input_remote._dispatch_win32_inputs", return_value=1), \
             patch.object(audit, "log_event", wraps=audit.log_event) as spy_audit:
            with client.websocket_connect("/ws/control") as ws:
                # Enviar ráfaga de 40 micro-movimientos + 10 scrolls fire-and-forget
                for i in range(40):
                    ws.send_text(json.dumps(_make_signed(priv, dev_id, CommandCatalog.MOUSE_MOVE_RELATIVE, {"dx": 3, "dy": -2})))
                for i in range(10):
                    ws.send_text(json.dumps(_make_signed(priv, dev_id, CommandCatalog.MOUSE_SCROLL, {"delta_y": -120, "delta_x": 0})))

                # Luego enviar HOST_INFO y comprobar que la PRIMERA respuesta recibida es HOST_INFO
                # (confirmando que MOUSE_MOVE_RELATIVE / MOUSE_SCROLL no emitieron ACKs ni se bloquearon)
                ws.send_text(json.dumps(_make_signed(priv, dev_id, CommandCatalog.HOST_INFO, {})))
                resp = json.loads(ws.receive_text())
                assert resp["status"] == "SUCCESS"
                assert resp["command_id"] == "HOST_INFO"

                # Solo HOST_INFO debió escribirse al log de auditoría en disco (0 fsync por los 50 movimientos)
                assert spy_audit.call_count == 1
                assert spy_audit.call_args.kwargs.get("command_id") == "HOST_INFO"

                # Verificar que un paquete manipulado de MOUSE_MOVE_RELATIVE SÍ se rechaza y SÍ se audita
                tampered = _make_signed(priv, dev_id, CommandCatalog.MOUSE_MOVE_RELATIVE, {"dx": 5, "dy": 5})
                tampered["payload"] = {"dx": 100, "dy": 100}
                ws.send_text(json.dumps(tampered))
                bad_resp = json.loads(ws.receive_text())
                assert bad_resp["status"] == "REJECTED"
                assert spy_audit.call_count == 2


class TestScreenCaptureHighFpsOptimization:
    """Verifica la reutilización de mss.mss() por hilo y la codificación JPEG 4:2:0."""

    def test_thread_local_mss_reused_across_frames_and_closed_cleanly(self):
        screen.close_thread_mss()
        fake_raw = SimpleNamespace(
            size=(64, 36),
            bgra=bytes([20, 40, 80, 255] * (64 * 36)),
        )
        fake_sct = MagicMock()
        fake_sct.monitors = [
            {"left": 0, "top": 0, "width": 64, "height": 36},
            {"left": 0, "top": 0, "width": 64, "height": 36, "is_primary": True},
        ]
        fake_sct.grab.return_value = fake_raw

        with patch("mss.MSS", return_value=fake_sct) as mock_mss_ctor:
            res1 = screen.capture_screen_jpeg(max_width=640, max_height=360, quality=55, monitor_index=1)
            res2 = screen.capture_screen_jpeg(max_width=640, max_height=360, quality=55, monitor_index=1)

            # mss.mss() se instanció una sola vez y se reutilizó entre fotogramas
            assert mock_mss_ctor.call_count == 1
            assert fake_sct.grab.call_count == 2

            jpeg_bytes = base64.b64decode(res1["frame"])
            assert jpeg_bytes.startswith(b"\xff\xd8")
            assert res1["width"] == 64
            assert res1["height"] == 36
            assert res2["frame"] == res1["frame"]

        screen.close_thread_mss()
        fake_sct.close.assert_called_once()


class TestAudioStreamBoundedQueue:
    """Verifica el acotado estricto de cola y liberación limpia en AudioPlayerWorker."""

    def test_bounded_queue_drops_oldest_chunks_instead_of_accumulating_lag(self):
        worker = audio_stream.AudioPlayerWorker(
            max_queue_size=8,
            drop_threshold=4,
            max_chunk_age_seconds=0.16,
            start_thread=False,
        )
        try:
            # Bloque estándar de 20 ms @ 48 kHz = 960 frames * 2 bytes = 1920 bytes
            chunk_20ms = b"\x01\x02" * audio_stream.OPTIMAL_CHUNK_FRAMES
            for _ in range(12):
                worker.enqueue_chunk(chunk_20ms, sample_rate=audio_stream.DEFAULT_SAMPLE_RATE, channels=1)

            # La cola nunca debe crecer por encima del umbral de baja latencia (4 chunks ≈ 80 ms)
            assert worker.queue_size <= 4
            assert worker.dropped_chunks >= 8

            cleared = worker.clear_queue()
            assert cleared == 4
            assert worker.queue_size == 0
        finally:
            worker.stop()


class TestAntiReplayO1Performance:
    """Verifica la purga O(1) amortizada y acotado estricto de nonces en AntiReplayValidator."""

    def test_high_volume_nonces_bounded_and_expired_evicted(self):
        validator = AntiReplayValidator(
            max_clock_skew_seconds=30,
            nonce_ttl_seconds=60,
            max_cache_size=200,
        )
        base_t = 1_700_000_000.0
        for i in range(350):
            validator.record_and_verify_nonce(f"n_{i}", current_time=base_t + i * 0.01)

        assert validator.active_nonces_count <= 200
        # Avanzar el tiempo más allá del TTL -> todos los antiguos deben purgarse en O(1) amortizado
        validator.record_and_verify_nonce("fresh_nonce", current_time=base_t + 120.0)
        assert validator.active_nonces_count == 1
