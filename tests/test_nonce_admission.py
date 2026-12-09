"""In-process admission tests. No network or native handlers."""
from concurrent.futures import ThreadPoolExecutor
from threading import Barrier, Lock
from unittest.mock import Mock, patch

import pytest

from host.core.crypto.exceptions import ClockSkewError, ReplayAttackDetectedError
from host.core.crypto.signer import generate_ed25519_keypair, compute_device_id, public_key_to_raw_bytes
from host.core.security.anti_replay import AntiReplayValidator, NonceCapacityError
from host.engine.contracts.commands import CommandCatalog
from host.engine.dispatcher import CommandDispatcher
from host.engine.handlers.media import MediaExecutionError
from tests.test_dispatcher import create_envelope


def identity():
    private, public = generate_ed25519_keypair()
    return dict(client_priv=private, public=public, device_id=compute_device_id(public_key_to_raw_bytes(public)))


def signed(user, nonce=None):
    return create_envelope(user, CommandCatalog.MEDIA, {"action": "VOLUME_MUTE"}, nonce=nonce)


@pytest.mark.parametrize("workers", [2, 8])
@pytest.mark.parametrize("distinct", [False, True])
def test_one_effect_per_admission(workers, distinct):
    user = identity()
    store = Mock()
    store.is_device_trusted.return_value = True
    store.get_device_public_key_object.return_value = user["public"]
    effects = 0
    lock = Lock()

    def inert_handler(payload):
        nonlocal effects
        with lock:
            effects += 1

    with patch("host.engine.dispatcher.execute_media_command", inert_handler), ThreadPoolExecutor(workers) as pool:
        for iteration in range(50):
            cache = AntiReplayValidator(max_cache_size=1)
            dispatcher = CommandDispatcher(store, cache)
            first = signed(user)
            requests = [signed(user) if distinct else first for _ in range(workers)]
            ready = Barrier(workers)

            def submit(envelope):
                ready.wait(timeout=10)
                return dispatcher.dispatch_safe(envelope).error_code

            results = list(pool.map(submit, requests))
            assert results.count(None) == 1
            assert results.count("RATE_LIMITED" if distinct else "REPLAY_DETECTED") == workers - 1
            assert effects == iteration + 1
            assert cache.active_nonces_count == 1


def test_window_inclusive_and_clock_recovery():
    cache = AntiReplayValidator(max_cache_size=1)
    cache.validate(130, "first", current_time=100)
    with pytest.raises(ReplayAttackDetectedError):
        cache.validate(130, "first", current_time=160)
    with pytest.raises(NonceCapacityError):
        cache.validate(160, "second", current_time=160)
    cache.validate(160, "second", current_time=160.01)
    with pytest.raises(ClockSkewError):
        cache.validate(130, "first", current_time=150)
    with pytest.raises(ClockSkewError):
        cache.validate(130, "first", current_time=161)
    assert cache.active_nonces_count == 1


def test_admission_rechecks_clock_after_signature():
    user = identity()
    envelope = signed(user)
    store = Mock()
    store.get_device_public_key_object.return_value = user["public"]
    cache = AntiReplayValidator()
    dispatcher = CommandDispatcher(store, cache)
    with patch("host.core.security.anti_replay.time", new=Mock()) as clock:
        clock.time.side_effect = [envelope.timestamp_utc, envelope.timestamp_utc + 31]
        with patch("host.engine.dispatcher.execute_media_command") as handler:
            assert dispatcher.dispatch_safe(envelope).error_code == "CLOCK_SKEW"
            handler.assert_not_called()
    assert cache.active_nonces_count == 0


def test_preconditions_and_failed_effect():
    user, other = identity(), identity()
    store = Mock()
    keys = {u["device_id"]: u["public"] for u in (user, other)}
    store.get_device_public_key_object.side_effect = keys.__getitem__
    cache = AntiReplayValidator()
    dispatcher = CommandDispatcher(store, cache)
    message = signed(user)
    store.is_device_trusted.return_value = False
    assert dispatcher.dispatch_safe(message).error_code == "UNTRUSTED_DEVICE"
    store.is_device_trusted.return_value = True
    invalid = message.model_copy(update={"signature": signed(other).signature})
    assert dispatcher.dispatch_safe(invalid).error_code == "INVALID_SIGNATURE"
    assert cache.active_nonces_count == 0
    with patch("host.engine.dispatcher.execute_media_command", side_effect=MediaExecutionError("fixture")) as handler:
        assert dispatcher.dispatch_safe(message).error_code == "WIN32_HANDLER_ERROR"
        assert dispatcher.dispatch_safe(signed(other, message.nonce)).error_code == "REPLAY_DETECTED"
        handler.assert_called_once()


def test_connections_share_the_validator():
    from starlette.testclient import TestClient
    from host.core.security.rate_limiter import RateLimiter
    from host.transport.server import create_app

    user = identity()
    store = Mock()
    store.get_device_public_key_object.return_value = user["public"]
    dispatcher = CommandDispatcher(store, AntiReplayValidator())
    app = create_app(dispatcher, store, Mock(), RateLimiter(), Mock(), allow_loopback=True,
                     enable_notifications_push=False, notification_watcher=Mock())
    message = signed(user).model_dump_json()
    with TestClient(app) as client, patch("host.engine.dispatcher.execute_media_command") as effect:
        with client.websocket_connect("/ws/control") as first, client.websocket_connect("/ws/control") as second:
            first.send_text(message)
            assert first.receive_json()["status"] == "SUCCESS"
            second.send_text(message)
            assert second.receive_json()["error_code"] == "REPLAY_DETECTED"
    effect.assert_called_once()


def test_admission_failure_never_invokes_handler():
    user = identity()
    store = Mock()
    store.get_device_public_key_object.return_value = user["public"]
    validator = Mock(spec=AntiReplayValidator)
    validator.validate.side_effect = NonceCapacityError()
    dispatcher = CommandDispatcher(store, validator)
    with patch("host.engine.dispatcher.execute_media_command") as effect:
        assert dispatcher.dispatch_safe(signed(user)).error_code == "RATE_LIMITED"
        effect.assert_not_called()


def test_expiry_recovers_one_slot_under_contention():
    cache = AntiReplayValidator(max_cache_size=2)
    cache.validate(100, "expired", current_time=100)
    cache.validate(120, "retained", current_time=120)
    ready = Barrier(8)

    def admit(i):
        ready.wait(timeout=10)
        try:
            cache.validate(161, str(i), current_time=161)
            return True
        except NonceCapacityError:
            return False

    with ThreadPoolExecutor(8) as pool:
        assert sum(pool.map(admit, range(8))) == 1
    with pytest.raises(ReplayAttackDetectedError):
        cache.validate(150, "retained", current_time=161)
    assert cache.active_nonces_count == 2
