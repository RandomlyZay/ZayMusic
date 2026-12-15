"""Artist pages by raw channel ID: overview, full releases, caching."""

import threading
from collections import Counter

import pytest
from fastapi.testclient import TestClient

from zayfetch import artists, main

ARTIST = "UC" + "a" * 22
SHELF = "UC" + "s" * 22


def _album(key, title, year="2001", **extra):
    return {"browseId": key, "title": title, "year": year,
            "thumbnails": [{"url": f"https://img/{key}", "width": 60, "height": 60}], **extra}


def _info(**overrides):
    info = {
        "name": "Daft Punk",
        "monthlyListeners": "71.8M",
        "subscribed": True,
        "channelId": "UC-private-subscription-id",
        "thumbnails": [{"url": "https://img/artist", "width": 540, "height": 540}, {"width": 1}],
        "songs": {"browseId": "VLsongs", "results": [
            {"videoId": "song0000001", "title": "One More Time", "artists": [{"name": "Daft Punk"}],
             "album": {"name": "Discovery"}, "isExplicit": False},
            {"videoId": "song0000002", "title": "Gone", "isAvailable": False},
            {"title": "No video"},
            {"videoId": "song0000001", "title": "Duplicate"},
            "junk",
            {"videoId": "song0000003", "title": "Around the World", "artists": [{"name": "Daft Punk"}]},
        ]},
        "albums": {"browseId": SHELF, "params": "albums-params", "results": [
            _album("MPREb_disc", "Discovery"),
            _album("MPREb_ram", "Random Access Memories", year="2013", isExplicit=False),
            {"browseId": "bad id", "title": "Rejected"},
            {"browseId": "MPREb_untitled", "title": "  "},
        ]},
        "singles": {"browseId": SHELF, "params": "singles-params", "results": [
            _album("MPREb_get", "Get Lucky", year="Single"),
        ]},
    }
    info.update(overrides)
    return info


class FakeProvider:
    def __init__(self, info=None, shelves=None, fail=()):
        self.info = info if info is not None else _info()
        self.shelves = shelves if shelves is not None else {
            "albums-params": [_album("MPREb_home", "Homework", "1997"), _album("MPREb_disc", "Discovery"),
                              _album("MPREb_ram", "Random Access Memories", "2013"),
                              _album("MPREb_hu", "Human After All", "2005")],
            "singles-params": [_album("MPREb_get", "Get Lucky", "2013"), _album("MPREb_ins", "Instant Crush", "2013", type="EP")],
        }
        self.tracks = []
        self.fail = set(fail)
        self.calls = Counter()
        self.args = []
        self.lock = threading.Lock()
        self.gate = None

    def __call__(self, method, *args, **kwargs):
        with self.lock:
            self.calls[method] += 1
            self.args.append((method, args, kwargs))
        if self.gate is not None:
            self.gate.wait(5)
        if method in self.fail or (args[1:] and args[1] in self.fail):
            raise RuntimeError("provider down")
        if method == "get_artist":
            return self.info
        if method == "get_playlist":
            return {"tracks": self.tracks}
        if method == "get_artist_albums":
            return self.shelves[args[1]]
        raise AssertionError(method)


@pytest.fixture
def provider(monkeypatch):
    fake = FakeProvider()
    monkeypatch.setattr(artists, "_lookup", fake)
    artists.reset()
    yield fake
    _settle()
    artists.reset()


def _settle():
    for job in list(artists._warming.values()):
        job.result(timeout=5)


def _overview():
    return artists.overview(ARTIST, main._ytmusic_candidate)


def test_overview_is_one_browse_with_playable_tracks_and_release_shelves(provider, monkeypatch):
    monkeypatch.setattr(artists, "_warm", lambda *a: None)
    page = artists.overview(ARTIST, main._ytmusic_candidate)
    assert provider.calls == Counter({"get_artist": 1})
    assert page.browseId == ARTIST and page.name == "Daft Punk"
    assert page.monthlyListeners == "71.8M"
    assert [t.url for t in page.thumbnails] == ["https://img/artist"]
    assert [c.videoId for c in page.candidates] == ["song0000001", "song0000003"]
    assert page.candidates[0].album == "Discovery" and page.candidates[0].channel == "Daft Punk"
    assert [a.browseId for a in page.albums] == ["MPREb_disc", "MPREb_ram"]
    assert page.albums[1].year == 2013 and page.albums[1].explicit is False
    assert all(a.artist == "Daft Punk" for a in page.albums + page.singles)
    assert page.singles[0].year is None
    assert page.hasMore is True
    body = page.model_dump()
    assert "subscribed" not in body and "channelId" not in body


def test_overview_warms_full_once_in_background(provider):
    artists.overview(ARTIST, main._ytmusic_candidate)
    _settle()
    warm = artists.overview(ARTIST, main._ytmusic_candidate)
    page = artists.full(ARTIST, main._ytmusic_candidate)
    assert not warm.hasMore and warm == page
    assert provider.calls == Counter({"get_artist": 1, "get_artist_albums": 2, "get_playlist": 1})
    assert len(page.albums) == 4


def test_full_expands_each_shelf_with_its_own_params_in_provider_order(provider, monkeypatch):
    monkeypatch.setattr(artists, "_warm", lambda *a: None)
    page = artists.full(ARTIST, main._ytmusic_candidate)
    expansions = sorted((a, k) for m, a, k in provider.args if m == "get_artist_albums")
    assert expansions == [((SHELF, "albums-params"), {"limit": None}),
                          ((SHELF, "singles-params"), {"limit": None})]
    assert [a.title for a in page.albums] == ["Homework", "Discovery", "Random Access Memories",
                                              "Human After All"]
    assert [a.browseId for a in page.singles] == ["MPREb_get", "MPREb_ins"]
    assert page.singles[0].year == 2013
    assert page.singles[1].releaseType == "EP"
    assert [c.videoId for c in page.candidates] == ["song0000001", "song0000003"]
    assert page.hasMore is False
    artists.full(ARTIST, main._ytmusic_candidate)
    assert provider.calls == Counter({"get_artist": 1, "get_artist_albums": 2, "get_playlist": 1})


def test_full_keeps_initial_rows_the_expansion_omitted(provider, monkeypatch):
    monkeypatch.setattr(artists, "_warm", lambda *a: None)
    provider.shelves["albums-params"] = [_album("MPREb_home", "Homework", "1997")]
    page = artists.full(ARTIST, main._ytmusic_candidate)
    assert [a.browseId for a in page.albums] == ["MPREb_home", "MPREb_disc", "MPREb_ram"]


def test_failed_shelf_returns_available_rows_and_is_retried(provider, monkeypatch):
    monkeypatch.setattr(artists, "_warm", lambda *a: None)
    provider.fail = {"singles-params"}
    page = artists.full(ARTIST, main._ytmusic_candidate)
    assert page.hasMore is True
    assert len(page.albums) == 4
    assert [a.browseId for a in page.singles] == ["MPREb_get"]
    provider.fail = set()
    page = artists.full(ARTIST, main._ytmusic_candidate)
    assert page.hasMore is False and len(page.singles) == 2
    assert provider.calls == Counter({"get_artist": 1, "get_artist_albums": 4, "get_playlist": 2})


def test_shelves_without_params_are_trusted_as_complete(provider, monkeypatch):
    monkeypatch.setattr(artists, "_warm", lambda *a: None)
    provider.info = _info(albums={"results": [_album("MPREb_disc", "Discovery")]}, singles=None, songs=None)
    page = artists.overview(ARTIST, main._ytmusic_candidate)
    assert page.hasMore is False and page.singles == []
    page = artists.full(ARTIST, main._ytmusic_candidate)
    assert page.hasMore is False and [a.title for a in page.albums] == ["Discovery"]
    assert provider.calls == Counter({"get_artist": 1})


def test_sparse_artist_metadata_is_tolerated(provider, monkeypatch):
    monkeypatch.setattr(artists, "_warm", lambda *a: None)
    provider.info = {"name": None, "monthlyListeners": "", "thumbnails": None, "songs": {"browseId": None}}
    page = artists.overview(ARTIST, main._ytmusic_candidate)
    assert page.name == "" and page.monthlyListeners is None and page.thumbnails == []
    assert page.candidates == [] and page.albums == [] and page.hasMore is False


def test_concurrent_overviews_share_one_browse(provider, monkeypatch):
    monkeypatch.setattr(artists, "_warm", lambda *a: None)
    provider.gate = threading.Event()
    pages = []
    threads = [threading.Thread(target=lambda: pages.append(_overview())) for _ in range(4)]
    for t in threads:
        t.start()
    while provider.calls["get_artist"] == 0:
        threading.Event().wait(0.01)
    provider.gate.set()
    for t in threads:
        t.join(5)
    assert len(pages) == 4 and provider.calls == Counter({"get_artist": 1})


def test_failed_overview_is_not_cached(provider, monkeypatch):
    monkeypatch.setattr(artists, "_warm", lambda *a: None)
    provider.fail = {"get_artist"}
    with pytest.raises(RuntimeError):
        artists.overview(ARTIST, main._ytmusic_candidate)
    assert provider.calls["get_artist"] == 2  # one retry on a fresh client
    provider.fail = set()
    assert artists.overview(ARTIST, main._ytmusic_candidate).name == "Daft Punk"


def test_cache_is_bounded(provider, monkeypatch):
    monkeypatch.setattr(artists, "_warm", lambda *a: None)
    for n in range(artists.MAX_ENTRIES + 5):
        artists.overview("UC" + f"{n:022d}", main._ytmusic_candidate)
    assert len(artists._overviews._rows) == artists.MAX_ENTRIES


def test_endpoint_validates_ids_and_hides_provider_errors(provider, monkeypatch):
    monkeypatch.setattr(main, "TOKEN", "")
    monkeypatch.setattr(artists, "_warm", lambda *a: None)
    client = TestClient(main.app)
    assert client.get("/artist", params={"browseId": "MPREb_disc" + "x" * 14}).status_code == 400
    assert client.get("/artist", params={"browseId": "UC123"}).status_code == 422
    ok = client.get("/artist", params={"browseId": ARTIST}).json()
    assert set(ok) == {"browseId", "name", "thumbnails", "monthlyListeners", "candidates",
                       "albums", "singles", "hasMore", "popularPending"}
    assert ok["hasMore"] is True and len(ok["albums"]) == 2
    full = client.get("/artist", params={"browseId": ARTIST, "full": "true"}).json()
    assert len(full["albums"]) == 4 and full["hasMore"] is False
    artists.reset()
    provider.fail = {"get_artist"}
    failed = client.get("/artist", params={"browseId": ARTIST})
    assert failed.status_code == 502 and failed.json() == {"detail": "Could not load this artist"}


def test_expand_popular_keeps_first_screen_order_and_enriches_durations(provider):
    provider.tracks = [
        {"videoId": "song0000003", "title": "Around the World", "duration_seconds": 429},
        {"videoId": "song0000001", "title": "One More Time", "duration_seconds": 320},
        {"videoId": "song0000008", "title": "Unavailable", "isAvailable": False},
        *[{"videoId": f"other{n:06}", "title": f"Track {n}"} for n in range(140)],
    ]
    page = artists.full(ARTIST, main._ytmusic_candidate)
    assert len(page.candidates) == artists.POPULAR_LIMIT
    assert [song.videoId for song in page.candidates[:3]] == ["song0000001", "song0000003", "other000000"]
    assert [song.durationSec for song in page.candidates[:2]] == [320, 429]
    assert page.candidates[0].channel == "Daft Punk"
    assert page.candidates[0].album == "Discovery"
    assert provider.calls["get_playlist"] == 1
    assert page.hasMore is False


def test_unavailable_popular_playlist_still_returns_all_releases(provider):
    provider.fail = {"get_playlist"}
    page = artists.full(ARTIST, main._ytmusic_candidate)
    assert len(page.albums) == 4 and len(page.singles) == 2 and not page.hasMore
    assert len(page.candidates) == 2


def test_late_songs_fill_the_cached_page_without_delaying_or_refetching_releases(monkeypatch, provider):
    started, release = threading.Event(), threading.Event()
    provider.tracks = [{"videoId": "song0000004", "title": "Late track", "duration_seconds": 211}]

    def lookup(method, *args, **kwargs):
        if method == "get_playlist":
            started.set()
            assert release.wait(5)
        return provider(method, *args, **kwargs)

    monkeypatch.setattr(artists, "_lookup", lookup)
    monkeypatch.setattr(artists, "POPULAR_GRACE", 0)
    monkeypatch.setattr(main, "TOKEN", "")
    client = TestClient(main.app)
    params = {"browseId": ARTIST, "full": True}
    try:
        page = client.get("/artist", params=params).json()
        assert started.wait(2)
        assert len(page["albums"]) == 4 and len(page["singles"]) == 2
        assert not page["hasMore"] and page["popularPending"]
        assert len(page["candidates"]) == 2
        assert _overview().hasMore
    finally:
        release.set()
    ready = client.get("/artist", params={**params, "waitForSongs": True}).json()
    assert not ready["popularPending"] and not ready["hasMore"]
    assert ready["candidates"][-1]["videoId"] == "song0000004"
    assert ready["albums"] == page["albums"] and ready["singles"] == page["singles"]
    assert _overview().model_dump() == ready
    assert provider.calls == Counter({"get_artist": 1, "get_artist_albums": 2, "get_playlist": 1})


def test_malformed_full_shelf_keeps_preview_and_retries(provider):
    provider.shelves["singles-params"] = None
    page = artists.full(ARTIST, main._ytmusic_candidate)
    assert len(page.albums) == 4 and len(page.singles) == 1 and page.hasMore
    provider.shelves["singles-params"] = [_album("MPREb_other", "Other")]
    recovered = artists.full(ARTIST, main._ytmusic_candidate)
    assert len(recovered.singles) == 2 and not recovered.hasMore


def test_prefetch_is_nonblocking_and_only_expands_when_opened(provider):
    provider.gate = threading.Event()
    try:
        artists.prefetch(ARTIST, main._ytmusic_candidate)
        artists.prefetch(ARTIST, main._ytmusic_candidate)
        assert len(artists._warming) == 1
    finally:
        provider.gate.set()
    _settle()
    assert provider.calls == Counter({"get_artist": 1})
    artists.prefetch(ARTIST, main._ytmusic_candidate)
    assert not artists._warming
    assert _overview().hasMore
    _settle()
    assert not _overview().hasMore
    assert provider.calls == Counter({"get_artist": 1, "get_artist_albums": 2, "get_playlist": 1})


def test_slow_expansions_are_shared_across_retries_and_leave_room_for_another_artist(monkeypatch, provider):
    blocked = ["UC" + letter * 22 for letter in "xy"]
    started = threading.Event()
    release = threading.Event()
    seen = Counter()
    lock = threading.Lock()

    def lookup(method, key, *args, **kwargs):
        if method == "get_artist":
            info = _info(songs=None)
            for kind in ("albums", "singles"):
                info[kind]["browseId"] = key
            return info
        if key in blocked:
            with lock:
                seen[key] += 1
                if sum(seen.values()) >= 4:
                    started.set()
            release.wait(5)
        return provider(method, key, *args, **kwargs)

    monkeypatch.setattr(artists, "_lookup", lookup)
    monkeypatch.setattr(artists, "SHELF_DEADLINE", 0.1)
    try:
        for key in blocked:
            assert artists.full(key, main._ytmusic_candidate).hasMore
        assert started.wait(2)
        assert artists.full(blocked[0], main._ytmusic_candidate).hasMore
        assert not artists.full(ARTIST, main._ytmusic_candidate).hasMore
        assert seen == {key: 2 for key in blocked}
    finally:
        release.set()
        with artists._expanding_lock:
            jobs = list(artists._expanding.values())
        for job in jobs:
            job.result(timeout=5)


def test_shelf_timeout_cancels_queued_provider_calls(monkeypatch, provider):
    from concurrent.futures import ThreadPoolExecutor
    gate = threading.Event()
    with ThreadPoolExecutor(max_workers=1) as pool:
        holding = pool.submit(gate.wait, 5)
        monkeypatch.setattr(artists, "_shelf_pool", pool)
        monkeypatch.setattr(artists, "_songs_pool", pool)
        monkeypatch.setattr(artists, "SHELF_DEADLINE", 0)
        monkeypatch.setattr(artists, "POPULAR_DEADLINE", 0)
        try:
            page = artists.full(ARTIST, main._ytmusic_candidate)
            assert page.hasMore and page.albums and page.singles
        finally:
            gate.set()
            holding.result(timeout=5)
    assert provider.calls == {"get_artist": 1}
