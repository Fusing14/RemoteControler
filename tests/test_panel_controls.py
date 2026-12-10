"""Regression inventory for the local web panel before PR-07."""
from collections import Counter
from html.parser import HTMLParser
from pathlib import Path


class PanelControls(HTMLParser):
    def __init__(self):
        super().__init__()
        self.controls = []
        self.form = None

    def handle_starttag(self, tag, attrs):
        attributes = dict(attrs)
        if tag == "form":
            self.form = attributes["id"]
        if tag in {"button", "input", "select"}:
            self.controls.append(attributes.get("id") or attributes.get("data-tab") or self.form)


def test_all_original_controls_are_present_once():
    root = Path(__file__).resolve().parents[1] / "host/ui/web"
    panel = PanelControls()
    panel.feed((root / "index.html").read_text(encoding="utf-8"))
    counts = Counter(panel.controls)
    original = """
        status devices config logs
        btnRetryHeader btnOpenQr btnRetryBanner btnCheckHostUpdate
        btnCancelHostUpdate btnApplyHostUpdate btnRefreshDevices btnOpenQrDevices
        btnEmptyQr btnReloadConfig cfgNetworkMode cfgPort
        cfgAutoStart formNetwork btnAuthorizeDiscord cfgDiscordClientId
        cfgDiscordClientSecret cfgDiscordRedirectUri cfgDiscordHotkey cfgDiscordQuality
        cfgDiscordFps cfgDiscordStreamAudio formDiscord btnClearDiscord
        btnAuthorizeSpotify cfgSpotifyClientId cfgSpotifyClientSecret cfgSpotifyRedirectUri
        formSpotify btnClearSpotify chkAutoRefreshLogs btnRefreshLogs
        btnCloseQr btnRegenerateQr btnDoneQr
    """.split()
    assert all(counts[control] == 1 for control in original)
    assert all(count == 1 for count in counts.values())
