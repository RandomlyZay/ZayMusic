"""Song radio: YTM watch-playlist station for one exact seed, no fallback."""

from collections import Counter
import logging

import pytest
from fastapi.testclient import TestClient

from zayfetch import artists, discovery, main, watch_queue

ARTIST = "UC" + "a" * 22
SEED = "seed0000001"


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
        self.watch = []
        self.search = []
        self.watch_error = None
        self.search_error = None
        self.calls = Counter()
        self.args = []

    def __call__(self, method, *args, **kwargs):
        self.calls[method] += 1
        self.args.append((method, args, kwargs))
        if method == "get_watch_playlist":
            if self.watch_error is not None:
                raise self.watch_error
            return self.watch() if callable(self.watch) else {"tracks": self.watch}
        if method == "search":
            if self.search_error is not None:
                raise self.search_error
            return self.search
        raise AssertionError(f"unexpected provider call {method}")


@pytest.fixture
def provider(monkeypatch):
    # Exercise the high-level watch API when the panel format isn't
    # available. test_watch_queue covers raw YTM responses and pagination.
    def unsupported_renderer(*args):
        raise KeyError("unknown queue renderer")

    fake = FakeProvider()
    monkeypatch.setattr(watch_queue, "_next", unsupported_renderer)
    monkeypatch.setattr(discovery, "_public_search", fake)
    monkeypatch.setattr(discovery._catalog, "client", None, raising=False)
    monkeypatch.setattr(main, "TOKEN", "")
    artists.reset()
    yield fake
    artists.reset()


def _client():
    return TestClient(main.app)


def test_song_station_watch_args_order_filtering_and_metadata(provider, monkeypatch):
    provider.watch = [
        _track(SEED, "Seed", isExplicit=True),
        _track("same0000001", "Seed"),
        _track("good0000001", "First", length="3:07", isExplicit=True),
        {"videoId": "gone0000002", "title": "Gone", "isAvailable": False},
        {"videoId": "bad id", "title": "Bad id"},
        {"videoId": "shorttitle", "title": "Short id"},
        {"videoId": "notitle0001", "title": "   "},
        {"videoId": "control0001", "title": "Bad\x00title"},
        _track("good0000001", "Duplicate"),
        _track("dupe0000002", "First"),
        _track("good0000002", "Second", length="4:05", explicit=False,
               album={"name": "Second Album"}, isExplicit=False),
        _track("good0000003", "Third", length="1:02:03", album="Third Album"),
        "junk",
    ]

    def extra(*args, **kwargs):
        raise AssertionError("song radio must not use fallbacks or extra lookups")

    monkeypatch.setattr(main.store, "video_for_song", extra)
    monkeypatch.setattr(main.importer, "video_id_for_library_song", extra)
    monkeypatch.setattr(main, "_search_ytmusic", extra)
    monkeypatch.setattr(main, "_search_yt_dlp", extra)
    monkeypatch.setattr(artists, "artist_radio", extra)
    for name in ("ytm_radio", "lastfm_similar", "lastfm_artist_top"):
        monkeypatch.setattr(discovery, name, extra)

    response = _client().get("/radio", params={
        "songRadio": "true", "videoId": SEED, "artist": "Artist", "title": "Seed",
        "limit": 10,
    })
    assert response.status_code == 200
    body = response.json()
    assert [c["videoId"] for c in body["candidates"]] == [
        "good0000001", "good0000002", "good0000003",
    ]
    assert body["sources"] == ["ytm-song-radio"]
    first, second, third = body["candidates"]
    assert first["title"] == "First" and first["channel"] == "Artist"
    assert first["album"] == "Record" and first["durationSec"] == 187
    assert first["explicit"] is True
    assert first["thumbnails"] == [
        {"url": "https://img/good0000001", "width": 120, "height": 120},
    ]
    assert second["durationSec"] == 245 and second["explicit"] is False
    assert second["album"] == "Second Album"
    assert second["thumbnails"][0]["url"] == "https://img/good0000002"
    assert third["durationSec"] == 3723 and third["album"] == "Third Album"
    assert provider.calls == Counter({"get_watch_playlist": 1})
    assert provider.args == [(
        "get_watch_playlist", (),
        {"videoId": SEED, "radio": True, "limit": 11},
    )]


def test_song_station_returns_short_station_short_and_fills_want(provider):
    provider.watch = [
        _track("short000001", "Only"),
        _track("short000002", "Two"),
    ]
    body = _client().get("/radio", params={
        "songRadio": "true", "videoId": SEED, "limit": 30,
    }).json()
    assert [c["videoId"] for c in body["candidates"]] == ["short000001", "short000002"]
    assert body["sources"] == ["ytm-song-radio"]
    assert provider.args == [(
        "get_watch_playlist", (),
        {"videoId": SEED, "radio": True, "limit": 31},
    )]


@pytest.mark.parametrize("mode", ["error", "empty", "unusable", "malformed"])
def test_song_station_failure_or_unusable_returns_empty_without_fallback(provider, monkeypatch, mode):
    provider.watch = [
        _track("good0000001", "Good"),
    ]
    if mode == "error":
        provider.watch_error = RuntimeError("private-token-XYZ")
    elif mode == "empty":
        provider.watch = []
    elif mode == "unusable":
        provider.watch = [
            _track(SEED, "Seed"),
            {"videoId": "gone0000002", "title": "Gone", "isAvailable": False},
            {"videoId": "bad id", "title": "Bad id"},
            {"videoId": "notitle0001", "title": ""},
            "junk",
        ]
    else:
        provider.watch = lambda: {"tracks": "not-a-list"}

    def extra(*args, **kwargs):
        raise AssertionError("song radio must not fall back to another provider")

    monkeypatch.setattr(discovery, "ytm_radio", extra)
    monkeypatch.setattr(discovery, "lastfm_similar", extra)
    monkeypatch.setattr(discovery, "lastfm_artist_top", extra)
    monkeypatch.setattr(main, "_search_ytmusic", extra)
    monkeypatch.setattr(main, "_search_yt_dlp", extra)

    body = _client().get("/radio", params={
        "songRadio": "true", "videoId": SEED, "artist": "Artist", "title": "Seed",
        "limit": 5,
    }).json()
    assert body == {"candidates": [], "sources": []}
    assert provider.calls == Counter({"get_watch_playlist": 1})


def test_song_station_failure_does_not_log_seed_or_error(provider, caplog):
    caplog.set_level(logging.DEBUG)
    provider.watch_error = RuntimeError("private-token-XYZ")
    body = _client().get("/radio", params={
        "songRadio": "true", "videoId": SEED, "artist": "Artist",
        "title": "Private song title",
    }).json()
    assert body == {"candidates": [], "sources": []}
    assert "private-token-XYZ" not in caplog.text
    assert "Private song title" not in caplog.text
    assert SEED not in caplog.text


def test_saved_mapping_resolves_local_song_id_before_comment_and_search(provider, monkeypatch):
    provider.watch = [_track("good0000001", "Good")]

    def unexpected(*args, **kwargs):
        raise AssertionError("valid store mapping should win without another lookup")

    monkeypatch.setattr(main.store, "video_for_song", lambda song_id: "mapped00001")
    monkeypatch.setattr(main.importer, "video_id_for_library_song", unexpected)
    body = _client().get("/radio", params={
        "songRadio": "true", "songId": "song-1", "artist": "Artist",
        "title": "Owned song", "limit": 2,
    }).json()
    assert [c["videoId"] for c in body["candidates"]] == ["good0000001"]
    assert body["sources"] == ["ytm-song-radio"]
    assert provider.calls == Counter({"get_watch_playlist": 1})
    assert provider.args[0][2]["videoId"] == "mapped00001"


def test_embedded_comment_mapping_used_when_store_mapping_missing(provider, monkeypatch):
    provider.watch = [_track("good0000001", "Good")]
    monkeypatch.setattr(main.store, "video_for_song", lambda song_id: None)
    monkeypatch.setattr(main.importer, "video_id_for_library_song",
                        lambda song_id: "comment0001" if song_id == "song-2" else "")
    body = _client().get("/radio", params={
        "songRadio": "true", "songId": "song-2", "artist": "Artist",
        "title": "Owned song", "limit": 2,
    }).json()
    assert [c["videoId"] for c in body["candidates"]] == ["good0000001"]
    assert provider.calls == Counter({"get_watch_playlist": 1})
    assert provider.args[0][2]["videoId"] == "comment0001"


def test_valid_video_id_wins_over_mapping_and_search(provider, monkeypatch):
    provider.watch = [_track("good0000001", "Good")]

    def extra(*args, **kwargs):
        raise AssertionError("valid videoId must win without mapping or search")

    monkeypatch.setattr(main.store, "video_for_song", extra)
    monkeypatch.setattr(main.importer, "video_id_for_library_song", extra)
    body = _client().get("/radio", params={
        "songRadio": "true", "videoId": SEED, "songId": "song-1",
        "artist": "Artist", "title": "Seed", "limit": 2,
    }).json()
    assert [c["videoId"] for c in body["candidates"]] == ["good0000001"]
    assert provider.calls == Counter({"get_watch_playlist": 1})
    assert provider.args[0][2]["videoId"] == SEED


def test_mapping_failures_are_swallowed_before_reliable_search_match(provider, monkeypatch):
    def broken(*args, **kwargs):
        raise RuntimeError("lookup down")

    provider.search = [
        {"videoId": "remix000001", "title": "Song (Remix)", "duration_seconds": 180,
         "artists": [{"name": "Artist"}]},
        {"videoId": "exact000001", "title": "Song", "duration_seconds": 182,
         "artists": [{"name": "Artist"}], "album": {"name": "Record"},
         "thumbnail": [{"url": "https://img/exact", "width": 60, "height": 60}]},
    ]
    provider.watch = [
        _track(SEED, "Song"),
        _track("good0000001", "Good"),
    ]
    monkeypatch.setattr(main.store, "video_for_song", broken)
    monkeypatch.setattr(main.importer, "video_id_for_library_song", broken)
    body = _client().get("/radio", params={
        "songRadio": "true", "songId": "song-1", "artist": "Artist",
        "title": "Song", "durationSec": 180, "limit": 2,
    }).json()
    assert [c["videoId"] for c in body["candidates"]] == ["good0000001"]
    assert body["sources"] == ["ytm-song-radio"]
    assert provider.calls == Counter({"search": 1, "get_watch_playlist": 1})
    assert provider.args[0] == (
        "search", ("Artist Song",), {"filter": "songs", "limit": 5},
    )
    assert provider.args[1][2]["videoId"] == "exact000001"


@pytest.mark.parametrize("rows", [
    [{"videoId": "wrong000001", "title": "Different", "duration_seconds": 180,
      "artists": [{"name": "Artist"}]}],
    [{"videoId": "wrong000002", "title": "Song", "duration_seconds": 180,
      "artists": [{"name": "Someone Else"}]}],
    [{"videoId": "remix000001", "title": "Song (Remix)", "duration_seconds": 180,
      "artists": [{"name": "Artist"}]}],
    [{"videoId": "live0000001", "title": "Song (Live)", "duration_seconds": 180,
      "artists": [{"name": "Artist"}]}],
    [{"videoId": "wrongdur001", "title": "Song", "duration_seconds": 240,
      "artists": [{"name": "Artist"}]}],
    [{"videoId": "nodur000001", "title": "Song", "duration_seconds": 0,
      "artists": [{"name": "Artist"}]}],
    [
        {"videoId": "exact000001", "title": "Song", "duration_seconds": 180,
         "artists": [{"name": "Artist"}]},
        {"videoId": "exact000002", "title": "Song", "duration_seconds": 181,
         "artists": [{"name": "Artist"}]},
    ],
])
def test_search_matching_rejects_unrelated_ambiguous_or_mismatched_hits(provider, rows):
    provider.search = rows
    body = _client().get("/radio", params={
        "songRadio": "true", "videoId": "bad", "artist": "Artist", "title": "Song",
        "durationSec": 180, "limit": 5,
    }).json()
    assert body == {"candidates": [], "sources": []}
    assert provider.calls == Counter({"search": 1})


def test_search_matching_requires_artist_and_title_and_tolerates_search_failure(provider):
    provider.search_error = RuntimeError("search down")
    body = _client().get("/radio", params={
        "songRadio": "true", "videoId": "bad", "artist": "Artist", "title": "Song",
        "durationSec": 180,
    }).json()
    assert body == {"candidates": [], "sources": []}
    assert provider.calls == Counter({"search": 1})

    provider.calls.clear()
    provider.args.clear()
    body = _client().get("/radio", params={
        "songRadio": "true", "videoId": "bad", "title": "Song", "durationSec": 180,
    }).json()
    assert body == {"candidates": [], "sources": []}
    assert not provider.calls


def test_song_radio_excludes_library_when_requested(provider, monkeypatch):
    provider.watch = [
        _track("owned000001", "Owned"),
        _track("fresh000001", "Fresh"),
    ]
    monkeypatch.setattr(main.library, "known_recordings",
                        lambda: {("artist", "owned")})
    body = _client().get("/radio", params={
        "songRadio": "true", "videoId": SEED, "artist": "Artist", "title": "Seed",
        "limit": 5, "excludeLibrary": "true",
    }).json()
    assert [c["videoId"] for c in body["candidates"]] == ["fresh000001"]
    assert body["sources"] == ["ytm-song-radio"]


@pytest.mark.parametrize("params", [
    {"artistBrowseId": ARTIST},
    {"stationArtist": "Artist"},
])
def test_song_radio_rejects_mixing_explicit_artist_station_params(provider, params):
    response = _client().get("/radio", params={
        "songRadio": "true", "videoId": SEED, "artist": "Artist", "title": "Seed",
        **params,
    })
    assert response.status_code == 400
    assert not provider.calls
