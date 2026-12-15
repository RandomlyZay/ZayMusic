"""Artist radio: public YTM artist station with normal autoplay fallback."""

from collections import Counter

import pytest
from fastapi.testclient import TestClient

from zayfetch import artists, discovery, main

ARTIST = "UC" + "a" * 22
RADIO = "RDstation123"
SEED = "seed0000001"


def _info(radio=RADIO):
    info = {"name": "Artist", "songs": {"results": []}}
    if radio is not None:
        info["radioId"] = radio
    return info


def _track(key, title, **extra):
    return {
        "videoId": key,
        "title": title,
        "artists": [{"name": "Artist"}],
        "length": "3:07",
        "thumbnail": [{"url": f"https://img/{key}", "width": 120, "height": 120}],
        "album": {"name": "Record"},
        **extra,
    }


class FakeProvider:
    def __init__(self):
        self.info = _info()
        self.matches = []
        self.watch = []
        self.error = None
        self.calls = Counter()
        self.args = []

    def __call__(self, method, *args, **kwargs):
        self.calls[method] += 1
        self.args.append((method, args, kwargs))
        if method == "search":
            return self.matches
        if method == "get_artist":
            return self.info
        if method == "get_watch_playlist":
            if self.error is not None:
                raise self.error
            if callable(self.watch):
                return self.watch()
            return {"tracks": self.watch}
        raise AssertionError(f"unexpected provider call {method}")


@pytest.fixture
def provider(monkeypatch):
    fake = FakeProvider()
    monkeypatch.setattr(discovery, "_public_search", fake)
    monkeypatch.setattr(main, "TOKEN", "")
    artists.reset()
    yield fake
    artists.reset()


def _client():
    return TestClient(main.app)


def test_artist_station_contract_order_filtering_and_no_extra_lookup(provider, monkeypatch):
    provider.watch = [
        _track("good0000001", "First", length="3:07"),
        {"videoId": "good0000002", "title": "Second", "artists": [{"name": "Artist"}],
         "length": "4:05", "thumbnail": [{"url": "https://img/second", "width": 60, "height": 60}],
         "album": {"name": "Second Album"}},
        {"videoId": "gone0000002", "title": "Gone", "isAvailable": False},
        {"videoId": "bad id", "title": "Bad id"},
        {"videoId": "control001", "title": "Bad\x00title"},
        {"videoId": "good0000001", "title": "Duplicate"},
        {"videoId": SEED, "title": "Seed", "artists": [{"name": "Artist"}]},
        {"videoId": "owned000002", "title": "Owned", "artists": [{"name": "Artist"}]},
        "junk",
        _track("good0000003", "Third", length="1:02:03", album="Third Album"),
    ]

    def extra(*args, **kwargs):
        raise AssertionError("station must not try extra lookups")

    monkeypatch.setattr(main.library, "known_recordings", lambda: {("artist", "owned")})
    for name in ("_search_ytmusic", "_search_yt_dlp"):
        monkeypatch.setattr(main, name, extra)
    for name in ("ytm_radio", "lastfm_similar", "lastfm_artist_top"):
        monkeypatch.setattr(discovery, name, extra)

    body = _client().get("/radio", params={
        "artistBrowseId": ARTIST, "videoId": SEED, "artist": "Artist", "title": "Seed",
        "limit": 10, "excludeLibrary": True,
    }).json()

    assert [c["videoId"] for c in body["candidates"]] == [
        "good0000001", "good0000002", "good0000003",
    ]
    assert body["sources"] == ["ytm-artist-radio"]
    first, second, third = body["candidates"]
    assert first["title"] == "First" and first["channel"] == "Artist"
    assert first["durationSec"] == 187 and first["album"] == "Record"
    assert first["thumbnails"] == [{"url": "https://img/good0000001", "width": 120, "height": 120}]
    assert second["durationSec"] == 245 and second["thumbnails"][0]["url"] == "https://img/second"
    assert third["durationSec"] == 3723 and third["album"] == "Third Album"
    assert provider.calls == Counter({"get_artist": 1, "get_watch_playlist": 1})
    watch = [call for call in provider.args if call[0] == "get_watch_playlist"]
    assert watch == [("get_watch_playlist", (), {"playlistId": RADIO, "limit": 35})]


@pytest.mark.parametrize("mode", ["error", "unusable", "missing"])
def test_station_failure_or_unusable_falls_back_to_normal_seed_radio(provider, monkeypatch, mode):
    if mode == "error":
        provider.error = RuntimeError("provider down")
        provider.watch = [_track("station0001", "Station")]
    elif mode == "unusable":
        provider.watch = [
            {"videoId": "gone0000002", "title": "Gone", "isAvailable": False},
            {"videoId": "bad id", "title": "Bad id"},
            "junk",
        ]
    else:
        provider.info = _info(radio=None)
    requested = []

    def station_radio(video_id, limit):
        requested.append((video_id, limit))
        return [discovery.RadioTrack(videoId="fallback001", title="Fallback", artist="Artist")]

    monkeypatch.setattr(discovery, "ytm_radio", station_radio)
    body = _client().get("/radio", params={
        "artistBrowseId": ARTIST, "videoId": SEED, "artist": "Artist", "title": "Seed",
        "limit": 1,
    }).json()

    assert requested == [(SEED, 2)]
    assert [c["videoId"] for c in body["candidates"]] == ["fallback001"]
    assert body["sources"] == ["ytm-radio"]
    assert provider.calls["get_artist"] == 1
    assert provider.calls["get_watch_playlist"] == (0 if mode == "missing" else 1)


def test_cached_artist_overview_reuses_radio_id_but_fetches_fresh_station(provider):
    tracks = iter([
        [_track("fresh000001", "One")],
        [_track("fresh000002", "Two")],
    ])
    provider.watch = lambda: {"tracks": next(tracks)}

    first = _client().get("/radio", params={"artistBrowseId": ARTIST, "limit": 5}).json()
    second = _client().get("/radio", params={"artistBrowseId": ARTIST, "limit": 5}).json()
    assert [c["videoId"] for c in first["candidates"]] == ["fresh000001"]
    assert [c["videoId"] for c in second["candidates"]] == ["fresh000002"]
    assert provider.calls == Counter({"get_artist": 1, "get_watch_playlist": 2})

    page = artists.overview(ARTIST, main._ytmusic_candidate)
    assert "radioId" not in page.model_dump()
    assert provider.calls == Counter({"get_artist": 1, "get_watch_playlist": 2})


def test_invalid_artist_browse_id_is_rejected_and_missing_keeps_autoplay(provider, monkeypatch):
    bad = _client().get("/radio", params={"artistBrowseId": "not-an-artist"})
    assert bad.status_code == 400 and bad.json() == {"detail": "invalid artist id"}
    assert not provider.calls

    requested = []

    def station_radio(video_id, limit):
        requested.append((video_id, limit))
        return [discovery.RadioTrack(videoId="normal00001", title="Normal", artist="Artist")]

    monkeypatch.setattr(discovery, "ytm_radio", station_radio)
    body = _client().get("/radio", params={"videoId": SEED, "limit": 1}).json()
    assert requested == [(SEED, 2)]
    assert [c["videoId"] for c in body["candidates"]] == ["normal00001"]
    assert body["sources"] == ["ytm-radio"]
    assert not provider.calls


def test_artist_radio_public_lookup_failure_resets_connection(provider, monkeypatch):
    provider.error = RuntimeError("provider down")
    monkeypatch.setattr(discovery._catalog, "client", object(), raising=False)
    with pytest.raises(RuntimeError):
        artists.artist_radio(ARTIST, main._ytmusic_candidate)
    assert discovery._catalog.client is None
    assert provider.calls == Counter({"get_artist": 1, "get_watch_playlist": 1})


def test_local_station_uses_only_matching_artist_and_excludes_seed_before_limit(provider):
    provider.matches = [
        {"artist": "The Rivers Band", "browseId": "UC" + "b" * 22, "radioId": "RDwrong"},
        {"artist": "THE RIVERS", "browseId": ARTIST, "radioId": RADIO},
    ]
    provider.watch = [
        _track(SEED, "Seed"), _track("short", "Unplayable"),
        _track("fresh000001", "One"), _track("fresh000002", "Two"),
    ]
    for name in (" The Rivers ", "the rivers"):
        body = _client().get("/radio", params={
            "stationArtist": name, "artist": "Featured act", "videoId": SEED, "limit": 1,
        }).json()
        assert [c["videoId"] for c in body["candidates"]] == ["fresh000001"]
        assert body["sources"] == ["ytm-artist-radio"]
    assert provider.calls == Counter({"search": 1, "get_watch_playlist": 2})
    assert provider.args[0] == ("search", ("The Rivers",), {"filter": "artists", "limit": 5})
    assert all(args[2]["playlistId"] == RADIO for args in provider.args[1:])


@pytest.mark.parametrize("ambiguous", [True, False])
def test_ambiguous_or_partial_name_uses_the_known_song_instead(provider, monkeypatch, ambiguous):
    provider.matches = [
        {"artist": "The Rivers Band", "browseId": ARTIST, "radioId": "RDwrong"},
    ]
    if ambiguous:
        provider.matches += [
            {"artist": "The Rivers", "browseId": "UC" + letter * 22, "radioId": "RD" + letter}
            for letter in ("a", "b")
        ]
    calls = []

    def song_radio(video_id, limit):
        calls.append(video_id)
        return [discovery.RadioTrack(videoId="fallback001", title="Real", artist="Artist")]

    monkeypatch.setattr(discovery, "ytm_radio", song_radio)
    body = _client().get("/radio", params={"stationArtist": "The Rivers", "videoId": SEED, "limit": 1}).json()
    assert calls == [SEED] and body["sources"] == ["ytm-radio"]
    assert provider.calls == Counter({"search": 1})
