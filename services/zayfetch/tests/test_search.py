"""Search sources can return independently for progressive results."""

import threading
from concurrent.futures import Future, ThreadPoolExecutor

from fastapi.testclient import TestClient

from zayfetch import main, search_jobs
from zayfetch.models import Candidate


def test_search_source_selects_one_provider(monkeypatch):
    monkeypatch.setattr(main, "TOKEN", "")
    calls = []

    def music_search(query, count):
        calls.append("music")
        return [Candidate(videoId="track-1", source="ytmusic", title=query, channel="Artist")], [], ""

    def videos(query, count, kind):
        calls.append(kind)
        return []

    def search_metadata(query, limit=5):
        calls.append("search_metadata")
        return [], [], ""

    monkeypatch.setattr(main, "_music_search", music_search)
    monkeypatch.setattr(main, "_search_ytmusic", videos)
    monkeypatch.setattr(main, "_search_metadata", search_metadata)
    # hermetic: suggestions must not hit the live network
    from zayfetch import discovery
    monkeypatch.setattr(discovery, "ytm_suggestions", lambda q, limit=8: [])
    client = TestClient(main.app)
    response = client.get("/search", params={"q": "Dreams", "source": "music", "limit": 50})
    assert response.status_code == 200
    assert response.json()["candidates"][0]["title"] == "Dreams"
    assert calls == ["music"]

    calls.clear()
    assert client.get("/search", params={"q": "Dreams", "source": "youtube"}).status_code == 200
    assert sorted(calls) == ["search_metadata", "videos"]


def test_exact_search_warms_only_the_first_recording(monkeypatch):
    monkeypatch.setattr(main, "TOKEN", "")
    hits = [Candidate(videoId=key, source="ytmusic", title="Love", channel="Musiq Soulchild")
            for key in ["primary1234", "second12345"]]
    monkeypatch.setattr(main, "_search_providers", lambda *a: (hits, [], ""))
    monkeypatch.setattr(main.discovery, "ytm_suggestions", lambda *a: [])
    monkeypatch.setattr(main.discovery, "lastfm_correction", lambda *a: None)
    calls = []
    monkeypatch.setattr(main.previews, "warm", calls.append)
    client = TestClient(main.app)
    for text in ["Lov", "Love Musiq Soulchild"]:
        assert client.get("/search", params={"q":text}).status_code == 200
    assert calls == [["primary1234"]]


def test_rapid_repeats_share_only_successful_lookups():
    started, release = threading.Event(), threading.Event()
    calls = []

    def lookup(query, limit):
        calls.append(limit)
        started.set()
        assert release.wait(5)
        return [query] if limit else []

    first = search_jobs.lookup(lookup, "Love", 50)
    try:
        assert started.wait(2)
        assert search_jobs.lookup(lookup, " LOVE ", 50) is first
    finally:
        release.set()
    assert first.result(timeout=2) == ["Love"]
    assert search_jobs.lookup(lookup, "love", 50) is first
    assert not search_jobs.lookup(lookup, "love", 0).result(timeout=2)
    assert not search_jobs.lookup(lookup, "love", 0).result(timeout=2)
    assert calls == [50, 0, 0]


def test_playable_match_does_not_wait_for_enrichment_or_videos(monkeypatch):
    release = threading.Event()
    original = Candidate(videoId="track", source="ytmusic", title="Love", channel="Musiq Soulchild")

    def slow(*args):
        assert release.wait(5)
        return []

    monkeypatch.setattr(main, "_search_ytmusic", lambda q, n, kind="songs": [original] if kind == "songs" else slow())
    monkeypatch.setattr(main, "_search_metadata", lambda q: ([], slow(q), ""))
    monkeypatch.setattr(main.discovery, "ytm_suggestions", slow)
    with ThreadPoolExecutor() as pool:
        request = pool.submit(main.search, "Love", 50, "all")
        try:
            assert request.result(timeout=2).candidates[0].title == "Love"
            assert original.score == 0
        finally:
            release.set()


def test_album_expansion_reuses_metadata(monkeypatch):
    calls = []
    album = {"title": "Views", "artist": "Drake", "browseId": "album"}
    monkeypatch.setattr(main, "_search_metadata", lambda q: ([], calls.append(q) or [album], "Drake"))
    monkeypatch.setattr(main, "_search_ytmusic", lambda *args: [])
    monkeypatch.setattr(main, "_expand_album", lambda a: [
        Candidate(videoId="song", source="ytmusic", title="One Dance", channel="Drake")
    ])
    songs, albums, _ = main._music_search("Drake Views", 20)
    assert songs[0].title == "One Dance"
    assert albums == [album]
    assert calls == ["Drake Views"]


def test_cold_music_match_arriving_during_video_wait_is_returned(monkeypatch):
    songs, youtube, meta = Future(), Future(), Future()
    meta.set_result(([], [], ""))
    jobs = {main._search_ytmusic: songs, main._search_metadata: meta}
    monkeypatch.setattr(search_jobs, "lookup", lambda fn, *args: jobs[fn])
    real_result = search_jobs.result
    monkeypatch.setattr(search_jobs, "result", lambda job, timeout, default: real_result(job, 0, default))

    def complete_music(pending, **kw):
        assert songs in pending and youtube in pending
        songs.set_result([Candidate(videoId="track", source="ytmusic", title="Love", channel="Musiq Soulchild")])

    monkeypatch.setattr(main, "wait", complete_music)
    hits, _, _ = main._music_search("Love Musiq Soulchild", 20, video_search=youtube)
    assert hits[0].title == "Love"
    assert not youtube.done()


def test_mixed_search_keeps_top_music_video_while_videos_tab_stalls(monkeypatch):
    release = threading.Event()

    def search(method, query, *, limit, filter=None):
        assert method == "search"
        if filter == "songs":
            return [{"videoId": "studio", "title": "Midnight (Sped Up)"}]
        if filter == "videos":
            assert release.wait(5)
            return []
        if filter == "albums":
            return []
        return [
            {"resultType": "video", "videoId": "upload", "title": "Artist - Midnight, funny and sped up",
             "artists": [{"name": "Uploader"}], "duration": "1:17", "views": "303K"},
            {"resultType": "video", "videoId": "hidden", "isAvailable": False},
            {"resultType": "video", "title": "Missing ID"},
        ]

    monkeypatch.setattr(main.discovery, "ytmusic_call", search)
    monkeypatch.setattr(main.discovery, "ytm_suggestions", lambda *args: [])

    with ThreadPoolExecutor() as pool:
        request = pool.submit(main.search, "midnight funny and sped up", 50, "all")
        try:
            rows = request.result(timeout=2).candidates
        finally:
            release.set()
    assert [c.videoId for c in rows] == ["upload", "studio"]
    assert rows[0].source == "youtube" and rows[0].channel == "Uploader"
    assert rows[0].durationSec == 77 and rows[0].views == 303_000


def test_partial_music_match_waits_for_videos_within_budget(monkeypatch):
    songs, youtube, meta = Future(), Future(), Future()
    songs.set_result([Candidate(videoId="song", source="ytmusic", title="Midnight", channel="Artist")])
    meta.set_result(([], [], ""))
    jobs = {main._search_ytmusic: songs, main._search_metadata: meta}
    monkeypatch.setattr(search_jobs, "lookup", lambda fn, *args: jobs[fn])
    waits = []

    def complete_youtube(pending, *, timeout, return_when):
        assert pending == [youtube]
        waits.append(timeout)
        youtube.set_result([Candidate(videoId="upload", source="youtube", title="Midnight parody", channel="Fan")])

    monkeypatch.setattr(main, "wait", complete_youtube)
    hits, _, _ = main._music_search("midnight parody", 20, video_search=youtube)
    assert len(waits) == 1 and 1 < waits[0] <= 5
    assert [c.videoId for c in hits] == ["song", "upload"]


def test_partial_result_survives_video_timeout(monkeypatch):
    from types import SimpleNamespace

    songs, youtube, meta = Future(), Future(), Future()
    songs.set_result([Candidate(videoId="song", source="ytmusic", title="Midnight", channel="Artist")])
    meta.set_result(([], [], ""))
    jobs = {main._search_ytmusic: songs, main._search_metadata: meta}
    monkeypatch.setattr(search_jobs, "lookup", lambda fn, *args: jobs[fn])
    times = iter([100, 102, 105])
    monkeypatch.setattr(main, "time", SimpleNamespace(monotonic=lambda: next(times)))
    waits = []
    monkeypatch.setattr(main, "wait", lambda pending, **kw: waits.append(kw["timeout"]))
    hits, _, _ = main._music_search("midnight parody", 20, video_search=youtube)
    assert waits == [3]
    assert hits == songs.result() and not youtube.done()


def test_text_search_uses_only_music_catalog_for_videos(monkeypatch):
    calls = []
    lookup = search_jobs.lookup

    def record(fn, *args, **kwargs):
        calls.append(fn)
        return lookup(fn, *args, **kwargs)

    def search(method, query, *, limit, filter=None):
        if filter == "videos":
            return [{"videoId": "upload", "title": "Midnight parody", "duration_seconds": 77}]
        return []

    monkeypatch.setattr(search_jobs, "lookup", record)
    monkeypatch.setattr(main.discovery, "ytmusic_call", search)
    for source in ("all", "youtube"):
        rows, _, _ = main._search_providers("midnight parody", 50, source)
        assert [c.videoId for c in rows] == ["upload"]
    assert main._search_yt_dlp not in calls
