from unittest.mock import patch

import pytest
from pydantic import ValidationError

from host.engine.contracts.commands import SpotifyActionPayload
from host.engine.handlers import spotify_controller as spotify


URI = "spotify:track:" + "A" * 22
TRACK = {"type": "track", "name": "Fixture", "uri": URI}
DEVICE = {"id": "test-pc", "name": "Fixture", "type": "Computer", "is_active": True, "is_restricted": False}


@pytest.mark.parametrize("payload", [
    {"action": "play_queue_track"},
    {"action": "play_queue_track", "track_uri": "https://example.invalid"},
    {"action": "next", "track_uri": URI},
    {"action": "play_queue_track", "track_uri": URI, "device_id": "other"},
])
def test_reject_invalid_contract(payload):
    with pytest.raises(ValidationError):
        SpotifyActionPayload(**payload)


@pytest.mark.parametrize("change", [{"type": "episode"}, {"is_local": True},
                                    {"is_playable": False}, {"restrictions": {"reason": "market"}}])
def test_unsupported_items_remain_visible(change):
    assert spotify.parse_spotify_queue([{**TRACK, **change}])[0]["play_uri"] is None


@pytest.mark.parametrize("status", [204, 403, 404, 429, None])
def test_select_later_duplicate_or_report_failure_once(status):
    responses = [(True, {"devices": [DEVICE]}, 200),
                 (True, {"queue": [{**TRACK, "uri": URI.replace("A", "B")}, TRACK, TRACK]}, 200),
                 (status == 204, None, status)]
    with patch.object(spotify.socket, "gethostname", return_value="Fixture"), patch.object(
            spotify, "_spotify_api_call_with_refresh", side_effect=responses) as api:
        if status == 204:
            assert spotify._play_queue_track(URI)["status"] == "accepted"
        else:
            with pytest.raises(spotify.SpotifyControllerError):
                spotify._play_queue_track(URI)
        assert [c.args[0] for c in api.call_args_list] == ["GET", "GET", "PUT"]
        assert api.call_args.kwargs["json_body"] == {"uris": [URI]}
        assert api.call_args.kwargs["query"] == {"device_id": DEVICE["id"]}


@pytest.mark.parametrize("device,queue", [(None, [TRACK]), ({**DEVICE, "name": "Other"}, [TRACK]), (DEVICE, [])])
def test_wrong_device_or_stale_queue_never_writes(device, queue):
    with patch.object(spotify.socket, "gethostname", return_value="Fixture"), patch.object(
        spotify, "_spotify_api_call_with_refresh",
        side_effect=[(True, {"devices": [device]}, 200), (True, queue, 200)]
    ) as api, pytest.raises(spotify.SpotifyControllerError):
        spotify._play_queue_track(URI)
    assert all(call.args[0] == "GET" for call in api.call_args_list)

@pytest.mark.parametrize("data", [
    {"devices": [DEVICE, {**DEVICE, "id": "other", "name": "FIXTURE", "is_active": False}]},
    {"devices": [DEVICE, {**DEVICE, "name": "Other", "is_active": False}]},
    {"devices": [DEVICE, {**DEVICE, "id": "other", "name": "Other"}]},
    {"devices": [{**DEVICE, "is_restricted": True}]},
    {"devices": []}, {}, None,
])
def test_ambiguous_or_unavailable_inventory_blocks_playback(data):
    with patch.object(spotify.socket, "gethostname", return_value="Fixture"), patch.object(
            spotify, "_spotify_api_call_with_refresh", return_value=(True, data, 200)) as api:
        with pytest.raises(spotify.SpotifyControllerError):
            spotify._play_queue_track(URI)
    api.assert_called_once_with("GET", "/me/player/devices", timeout_seconds=2.0)
