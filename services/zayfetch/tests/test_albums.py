"""Album search expansion: album queries must surface playable tracks."""

import json
import types

from zayfetch import main
from zayfetch.models import Candidate


def test_album_candidates_skips_album_not_named_by_query(monkeypatch):
    """A song query must not expand a karaoke album that merely contains
    the song title — its boosted tracks would bury the exact song."""
    monkeypatch.setattr(
        main,
        "_search_metadata",
        lambda q, limit=5: main._SearchBundle(albums=[
            {"browseId": "MPREb_kar", "title": "Passionfruit (Karaoke Version)", "artist": "Release"},
        ]),
    )
    called = []
    monkeypatch.setattr(main, "_expand_album", lambda a: called.append(a) or [])
    assert main._album_candidates("Drake Passionfruit") == []
    assert called == []


def test_album_candidates_skips_wrong_artist_same_title(monkeypatch):
    """A knockoff album with a matching title but a different artist
    (e.g. "4 your Your Eyez Only" by Sadmethod) must not expand."""
    monkeypatch.setattr(
        main,
        "_search_metadata",
        lambda q, limit=5: main._SearchBundle(albums=[
            {"browseId": "MPREb_knock", "title": "4 your Your Eyez Only", "artist": "Sadmethod"},
        ]),
    )
    called = []
    monkeypatch.setattr(main, "_expand_album", lambda a: called.append(a) or [])
    assert main._album_candidates("J Cole 4 Your Eyez Only") == []
    assert called == []


def test_album_candidates_gates_on_weak_match(monkeypatch):
    monkeypatch.setattr(
        main,
        "_search_metadata",
        lambda q, limit=5: main._SearchBundle(albums=[
            {"browseId": "MPREb_xxx", "title": "Unrelated Record", "artist": "Someone Else"},
        ]),
    )
    called = []
    monkeypatch.setattr(main, "_expand_album", lambda a: called.append(a) or [])
    assert main._album_candidates("Drake Views") == []
    assert called == []


def test_album_candidates_expands_strong_match(monkeypatch):
    album = {"browseId": "MPREb_g9n", "title": "Views", "artist": "Drake"}
    monkeypatch.setattr(main, "_search_metadata", lambda q, limit=5: main._SearchBundle(albums=[album], top_artist="Drake"))
    fake = [Candidate(videoId="v1", source="ytmusic", title="9", channel="Drake", album="Views")]
    monkeypatch.setattr(main, "_expand_album", lambda a: fake)
    assert main._album_candidates("Drake Views") == fake


def _no_cache(monkeypatch):
    monkeypatch.setattr(main, "_album_cache", main.CatalogCache())


def _public_album(monkeypatch, info, calls=None):
    calls = calls if calls is not None else []

    def get_album(method, browse_id):
        calls.append((method, browse_id))
        return info

    monkeypatch.setattr(main.discovery, "_public_search", get_album)
    return calls


def _no_auth(monkeypatch):
    def unexpected(*args, **kwargs):
        raise AssertionError("authenticated get_album should not run")

    monkeypatch.setattr(main.discovery, "ytmusic_call", unexpected)


def _no_ytdlp(monkeypatch):
    def unexpected(*args, **kwargs):
        raise AssertionError("audio playlist fallback should not run")

    monkeypatch.setattr(main.subprocess, "run", unexpected)


def _playlist(monkeypatch, entries, calls=None):
    calls = calls if calls is not None else []

    def run(cmd, *args, **kwargs):
        calls.append(cmd)
        return types.SimpleNamespace(
            returncode=0, stdout=json.dumps({"entries": entries}), stderr="",
        )

    monkeypatch.setattr(main.subprocess, "run", run)
    monkeypatch.setattr(main.shutil, "which", lambda _: "/usr/bin/yt-dlp")
    return calls


def _direct_info():
    return {
        "audioPlaylistId": "OLAK_fake",
        "title": "Views",
        "artists": [{"name": "Drake"}],
        "year": 2016,
        "isExplicit": False,
        "thumbnails": [{"url": "https://img/album", "width": 300, "height": 300}],
        "tracks": [
            {
                "videoId": "track000001",
                "title": "Keep The Family Close",
                "artists": [{"name": "Drake"}],
                "album": "Views",
                "isAvailable": True,
                "isExplicit": True,
                "duration_seconds": 321,
                "thumbnails": [],
            },
            {
                "videoId": "track000002",
                "title": "9",
                "artists": [],
                "album": "Views",
                "isAvailable": True,
                "isExplicit": False,
                "duration": "4:47",
                "thumbnails": [],
            },
        ],
    }


def test_expand_album_parses_playlist(monkeypatch):
    _no_cache(monkeypatch)
    info = {
        "audioPlaylistId": "OLAK_fake",
        "title": "Views",
        "artists": [{"name": "Drake"}],
        "year": 2016,
        "isExplicit": True,
        "thumbnails": [],
        "tracks": [
            {"title": "Keep The Family Close", "isExplicit": True, "isAvailable": True},
            {"title": "9", "isExplicit": False, "isAvailable": True},
        ],
    }
    calls = _public_album(monkeypatch, info)
    _no_auth(monkeypatch)

    entries = [
        {"id": "abc123", "title": "Keep The Family Close", "channel": "Drake",
         "duration": 321, "thumbnails": []},
        {"id": None, "url": "https://www.youtube.com/watch?v=def456",
         "title": "9", "uploader": "Drake", "duration": 287, "thumbnails": []},
        {"title": "NoId", "channel": "Drake", "duration": 200, "thumbnails": []},
    ]
    playlist_calls = _playlist(monkeypatch, entries)

    cands = main._expand_album({"browseId": "MPREb_g9n", "title": "Views", "artist": "Drake"})
    assert len(cands) == 2
    assert all(c.source == "ytmusic" and c.album == "Views" for c in cands)
    assert cands[0].videoId == "abc123"
    assert cands[0].durationSec == 321.0
    assert cands[1].videoId == "def456"
    assert [c.track for c in cands] == [1, 2]
    # per-track explicit from YTM wins over the album flag
    assert cands[0].explicit is True
    assert cands[1].explicit is False
    assert calls == [("get_album", "MPREb_g9n")]
    assert len(playlist_calls) == 1


def test_expand_album_preserves_positions_when_entries_are_missing(monkeypatch):
    _no_cache(monkeypatch)
    _public_album(monkeypatch, {
        "audioPlaylistId": "OLAK_fake", "title": "Views", "artists": [],
    })
    _no_auth(monkeypatch)
    entries = [None, {"id": "second", "title": "Second"},
               {"id": "fourth", "title": "Fourth", "playlist_index": 4}]
    _playlist(monkeypatch, entries)
    cands = main._expand_album({"browseId": "MPREb_test"})
    assert [c.track for c in cands] == [2, 4]


def test_expand_album_keeps_playlist_ids(monkeypatch):
    """Expansion stays fast: playlist extraction only, no per-track probing.

    Premium-first: the connected account plays gated IDs directly, so the
    album view returns YTM's own track list untouched."""
    _no_cache(monkeypatch)
    _public_album(monkeypatch, {
        "audioPlaylistId": "OLAK_fake",
        "title": "Views",
        "artists": [{"name": "Drake"}],
        "year": 2016,
        "isExplicit": False,
        "thumbnails": [],
        "tracks": [
            {"title": "9", "isExplicit": False, "isAvailable": False},
        ],
    })
    _no_auth(monkeypatch)

    entries = [{"id": "gated1", "title": "9", "channel": "Drake", "duration": 287, "thumbnails": []}]
    _playlist(monkeypatch, entries)

    cands = main._expand_album({"browseId": "MPREb_g9n", "title": "Views", "artist": "Drake"})
    assert len(cands) == 1
    assert cands[0].videoId == "gated1"


def test_expand_album_uses_cache(monkeypatch):
    _no_cache(monkeypatch)
    calls = []
    _public_album(monkeypatch, {"audioPlaylistId": None, "title": "Views", "artists": []}, calls)
    _no_auth(monkeypatch)
    assert main._expand_album({"browseId": "MPREb_c", "title": "Views", "artist": "Drake"}) == []
    # Empty lookups are retried. A successful search expansion also serves
    # the album endpoint, and its candidates can be ranked without leaks.
    _public_album(monkeypatch, _direct_info(), calls)
    tracks = main._expand_album({"browseId": "MPREb_c"})
    tracks[0].score = 99
    assert main.get_album("MPREb_c").candidates[0].score == 0
    assert main._expand_album({"browseId": "MPREb_c"})[0].videoId == "track000001"
    assert calls == [("get_album", "MPREb_c")] * 2


def test_expand_album_no_playlist(monkeypatch):
    _no_cache(monkeypatch)
    _public_album(monkeypatch, {"title": "Views", "artists": [], "thumbnails": []})
    _no_auth(monkeypatch)
    assert main._expand_album({"browseId": "MPREb_x"}) == []


def test_search_response_includes_albums(monkeypatch):
    from fastapi.testclient import TestClient

    monkeypatch.setattr(main, "TOKEN", "")
    album = {"browseId": "MPREb_g9n", "title": "Views", "artist": "Drake",
             "year": 2016, "explicit": True, "thumbnails": []}
    monkeypatch.setattr(main, "_music_search", lambda q, count, **kw: main._SearchBundle(albums=[album], top_artist="Drake"))
    monkeypatch.setattr(main, "_search_ytmusic", lambda *args: [])
    # hermetic: suggestions must not hit the live network here
    from zayfetch import discovery
    monkeypatch.setattr(discovery, "ytm_suggestions", lambda q, limit=8: [])
    client = TestClient(main.app)
    body = client.get("/search", params={"q": "Drake Views", "limit": 5}).json()
    assert body["albums"][0]["title"] == "Views"
    assert body["albums"][0]["browseId"] == "MPREb_g9n"


def test_album_endpoint_returns_track_order(monkeypatch):
    from fastapi.testclient import TestClient

    _no_cache(monkeypatch)
    calls = _public_album(monkeypatch, {
        "title": "Views",
        "artists": [{"name": "Drake"}],
        "year": 2016,
        "isExplicit": False,
        "thumbnails": [],
    }, calls=[])
    _no_auth(monkeypatch)
    monkeypatch.setattr(main, "TOKEN", "")
    ordered = [
        Candidate(videoId="v1", source="ytmusic", title="Keep The Family Close",
                  channel="Drake", album="Views"),
        Candidate(videoId="v2", source="ytmusic", title="9",
                  channel="Drake", album="Views"),
    ]
    monkeypatch.setattr(main, "_album_tracks", lambda album, info: ordered)
    client = TestClient(main.app)
    body = client.get("/album", params={"browseId": "MPREb_g9n"}).json()
    assert body["album"]["title"] == "Views"
    # playlist order preserved, not score-sorted
    assert [c["videoId"] for c in body["candidates"]] == ["v1", "v2"]
    assert calls == [("get_album", "MPREb_g9n")]


def test_album_endpoint_returns_direct_tracks_without_playlist_fallback(monkeypatch):
    from fastapi.testclient import TestClient

    _no_cache(monkeypatch)
    calls = _public_album(monkeypatch, _direct_info(), calls=[])
    _no_auth(monkeypatch)
    _no_ytdlp(monkeypatch)
    monkeypatch.setattr(main, "TOKEN", "")
    client = TestClient(main.app)

    body = client.get("/album", params={"browseId": "MPREb_g9n"}).json()
    assert body["album"]["title"] == "Views"
    assert body["album"]["artist"] == "Drake"
    assert body["album"]["year"] == 2016
    assert [c["videoId"] for c in body["candidates"]] == ["track000001", "track000002"]
    assert [c["track"] for c in body["candidates"]] == [1, 2]
    assert [c["title"] for c in body["candidates"]] == ["Keep The Family Close", "9"]
    assert [c["channel"] for c in body["candidates"]] == ["Drake", "Drake"]
    assert [c["durationSec"] for c in body["candidates"]] == [321.0, 287.0]
    assert [c["explicit"] for c in body["candidates"]] == [True, False]
    assert all(c["source"] == "ytmusic" and c["album"] == "Views" for c in body["candidates"])
    assert all(c["badges"] == ["has-metadata"] for c in body["candidates"])
    assert all(c["thumbnails"][0]["url"] == "https://img/album" for c in body["candidates"])
    assert calls == [("get_album", "MPREb_g9n")]

    # Repeat opens are served from the bounded cache with no provider/fallback calls.
    repeat = client.get("/album", params={"browseId": "MPREb_g9n"}).json()
    assert repeat == body
    assert calls == [("get_album", "MPREb_g9n")]


def test_album_direct_output_matches_playlist_fallback(monkeypatch):
    _no_cache(monkeypatch)
    _no_auth(monkeypatch)
    _no_ytdlp(monkeypatch)
    _public_album(monkeypatch, _direct_info())
    direct = main._expand_album({"browseId": "MPREb_g9n"})
    direct_dump = [c.model_dump() for c in direct]

    _no_cache(monkeypatch)
    fallback_info = _direct_info()
    for track in fallback_info["tracks"]:
        track["videoId"] = None
    _public_album(monkeypatch, fallback_info)
    entries = [
        {"id": "track000001", "title": "Keep The Family Close", "channel": "Drake",
         "duration": 321, "thumbnails": []},
        {"id": "track000002", "title": "9", "channel": "Drake",
         "duration": 287, "thumbnails": []},
    ]
    playlist_calls = _playlist(monkeypatch, entries)
    fallback = main._expand_album({"browseId": "MPREb_g9n"})
    assert playlist_calls and len(playlist_calls) == 1
    assert [c.model_dump() for c in fallback] == direct_dump


def test_album_endpoint_restricted_tracks_fall_back_without_refetch(monkeypatch):
    from fastapi.testclient import TestClient

    _no_cache(monkeypatch)
    info = _direct_info()
    del info["tracks"][0]["videoId"]
    info["tracks"][1]["isAvailable"] = False
    calls = _public_album(monkeypatch, info, calls=[])
    _no_auth(monkeypatch)
    entries = [
        {"id": "gated000001", "title": "Keep The Family Close", "channel": "Drake",
         "duration": 321, "thumbnails": []},
        {"id": "gated000002", "title": "9", "channel": "Drake",
         "duration": 287, "thumbnails": []},
    ]
    playlist_calls = _playlist(monkeypatch, entries)
    monkeypatch.setattr(main, "TOKEN", "")
    client = TestClient(main.app)

    body = client.get("/album", params={"browseId": "MPREb_g9n"}).json()
    assert [c["videoId"] for c in body["candidates"]] == ["gated000001", "gated000002"]
    assert [c["track"] for c in body["candidates"]] == [1, 2]
    assert [c["explicit"] for c in body["candidates"]] == [True, False]
    assert calls == [("get_album", "MPREb_g9n")]
    assert len(playlist_calls) == 1


def test_expand_album_falls_back_when_direct_metadata_is_unsafe(monkeypatch):
    _no_cache(monkeypatch)
    _public_album(monkeypatch, {
        "audioPlaylistId": "OLAK_fake",
        "title": "Views",
        "artists": [{"name": "Drake"}],
        "tracks": [{"videoId": "track000001", "title": "", "isAvailable": True}],
    })
    _no_auth(monkeypatch)
    playlist_calls = _playlist(monkeypatch, [
        {"id": "gated000001", "title": "Keep The Family Close", "channel": "Drake", "duration": 321},
    ])
    cands = main._expand_album({"browseId": "MPREb_g9n"})
    assert [c.videoId for c in cands] == ["gated000001"]
    assert len(playlist_calls) == 1


def test_album_endpoint_uses_authenticated_fallback_when_public_fails(monkeypatch):
    from fastapi.testclient import TestClient

    _no_cache(monkeypatch)
    calls = []

    def public(method, browse_id):
        calls.append("public")
        raise RuntimeError("public catalog unavailable")

    def auth(method, browse_id):
        calls.append(("auth", method, browse_id))
        return _direct_info()

    monkeypatch.setattr(main.discovery, "_public_search", public)
    monkeypatch.setattr(main.discovery, "ytmusic_call", auth)
    _no_ytdlp(monkeypatch)
    monkeypatch.setattr(main, "TOKEN", "")
    client = TestClient(main.app)
    body = client.get("/album", params={"browseId": "MPREb_g9n"}).json()
    assert [c["videoId"] for c in body["candidates"]] == ["track000001", "track000002"]
    assert calls == ["public", ("auth", "get_album", "MPREb_g9n")]


def test_album_endpoint_does_not_cache_failures(monkeypatch):
    from fastapi.testclient import TestClient

    _no_cache(monkeypatch)
    fail = {"on": True}
    calls = []

    def public(method, browse_id):
        calls.append(("public", fail["on"]))
        if fail["on"]:
            raise RuntimeError("public catalog unavailable")
        return _direct_info()

    def auth(method, browse_id):
        calls.append(("auth", fail["on"]))
        if fail["on"]:
            raise RuntimeError("authenticated catalog unavailable")
        return _direct_info()

    monkeypatch.setattr(main.discovery, "_public_search", public)
    monkeypatch.setattr(main.discovery, "ytmusic_call", auth)
    _no_ytdlp(monkeypatch)
    monkeypatch.setattr(main, "TOKEN", "")
    client = TestClient(main.app)
    assert client.get("/album", params={"browseId": "MPREb_g9n"}).status_code == 502
    fail["on"] = False
    body = client.get("/album", params={"browseId": "MPREb_g9n"}).json()
    assert [c["videoId"] for c in body["candidates"]] == ["track000001", "track000002"]
    assert calls == [
        ("public", True), ("auth", True),
        ("public", False),
    ]


def test_album_endpoint_coalesces_concurrent_opens(monkeypatch):
    import threading
    from concurrent.futures import ThreadPoolExecutor

    _no_cache(monkeypatch)
    started, release = threading.Event(), threading.Event()
    calls = []

    def public(method, browse_id):
        calls.append((method, browse_id))
        started.set()
        assert release.wait(5)
        return _direct_info()

    monkeypatch.setattr(main.discovery, "_public_search", public)
    _no_auth(monkeypatch)
    _no_ytdlp(monkeypatch)
    with ThreadPoolExecutor(max_workers=2) as pool:
        first = pool.submit(main.get_album, "MPREb_co")
        try:
            assert started.wait(2)
            second = pool.submit(main.get_album, "MPREb_co")
        finally:
            release.set()
        one = first.result(timeout=5)
        two = second.result(timeout=5)
    assert one.model_dump() == two.model_dump()
    assert [c.videoId for c in one.candidates] == ["track000001", "track000002"]
    assert calls == [("get_album", "MPREb_co")]


def test_album_endpoint_rejects_bad_id(monkeypatch):
    from fastapi.testclient import TestClient

    monkeypatch.setattr(main, "TOKEN", "")
    client = TestClient(main.app)
    assert client.get("/album", params={"browseId": "!!!"}).status_code in (400, 422)


def test_resolve_playable_url_uses_primary(monkeypatch):
    monkeypatch.setattr(main, "_extract_preview_url", lambda vid: f"https://x/{vid}")
    assert main._resolve_playable_url("abc12345678") == "https://x/abc12345678"


def test_resolve_playable_url_asks_for_sign_in_without_cookies(monkeypatch, tmp_path):
    from fastapi import HTTPException

    import pytest

    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    monkeypatch.delenv("YTDLP_COOKIES_FILE", raising=False)
    monkeypatch.setattr(
        main, "_extract_preview_url", lambda vid: (_ for _ in ()).throw(HTTPException(status_code=502, detail="nope"))
    )
    with pytest.raises(HTTPException) as exc:
        main._resolve_playable_url("gated1234567", "Drake", "9")
    assert exc.value.status_code == 412
    assert "YouTube Music Premium" in str(exc.value.detail)


def test_resolve_playable_url_passes_through_with_cookies(monkeypatch, tmp_path):
    from fastapi import HTTPException

    import pytest

    cookies = tmp_path / "youtube.txt"
    cookies.write_text("# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tTRUE\t0\tSID\tx\n")
    monkeypatch.setenv("YTDLP_COOKIES_FILE", str(cookies))
    monkeypatch.setattr(
        main, "_extract_preview_url", lambda vid: (_ for _ in ()).throw(HTTPException(status_code=502, detail="nope"))
    )
    with pytest.raises(HTTPException) as exc:
        main._resolve_playable_url("gated1234567", "Drake", "9")
    assert exc.value.status_code == 502
