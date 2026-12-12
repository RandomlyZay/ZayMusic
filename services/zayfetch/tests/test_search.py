"""Search sources can return independently for progressive results."""

import threading
from concurrent.futures import ThreadPoolExecutor

from fastapi.testclient import TestClient

from zayfetch import main, search_jobs
from zayfetch.models import Candidate


def test_search_source_selects_one_provider(monkeypatch):
    monkeypatch.setattr(main, "TOKEN", "")
    calls = []

    def music_search(query, count):
        calls.append("music")
        return [Candidate(videoId="track-1", source="ytmusic", title=query, channel="Artist")], [], ""

    def youtube(query, count):
        calls.append("youtube")
        return []

    def find_albums(query, limit=5):
        calls.append("find_albums")
        return [], ""

    monkeypatch.setattr(main, "_music_search", music_search)
    monkeypatch.setattr(main, "_search_yt_dlp", youtube)
    monkeypatch.setattr(main, "_find_albums", find_albums)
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
    # the youtube path computes the same artist signal so the frontend can
    # merge both responses by score
    assert sorted(calls) == ["find_albums", "youtube"]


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


def test_playable_match_does_not_wait_for_enrichment_or_plain_youtube(monkeypatch):
    release = threading.Event()
    original = Candidate(videoId="track", source="ytmusic", title="Love", channel="Musiq Soulchild")

    def slow(*args):
        assert release.wait(5)
        return []

    monkeypatch.setattr(main, "_search_ytmusic", lambda *args: [original])
    monkeypatch.setattr(main, "_search_yt_dlp", slow)
    monkeypatch.setattr(main, "_find_albums", lambda q: (slow(q), ""))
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
    monkeypatch.setattr(main, "_find_albums", lambda q: (calls.append(q) or [album], "Drake"))
    monkeypatch.setattr(main, "_search_ytmusic", lambda *args: [])
    monkeypatch.setattr(main, "_expand_album", lambda a: [
        Candidate(videoId="song", source="ytmusic", title="One Dance", channel="Drake")
    ])
    songs, albums, _ = main._music_search("Drake Views", 20)
    assert songs[0].title == "One Dance"
    assert albums == [album]
    assert calls == ["Drake Views"]


def test_cold_music_match_arriving_during_youtube_wait_is_returned(monkeypatch):
    from concurrent.futures import Future

    songs, youtube, meta = Future(), Future(), Future()
    meta.set_result(([], ""))
    jobs = {main._search_ytmusic: songs, main._find_albums: meta}
    monkeypatch.setattr(search_jobs, "lookup", lambda fn, *args: jobs[fn])
    real_result = search_jobs.result
    monkeypatch.setattr(search_jobs, "result", lambda job, timeout, default: real_result(job, 0, default))

    def complete_music(pending, **kw):
        assert songs in pending and youtube in pending
        songs.set_result([Candidate(videoId="track", source="ytmusic", title="Love", channel="Musiq Soulchild")])

    monkeypatch.setattr(main, "wait", complete_music)
    hits, _, _ = main._music_search("Love Musiq Soulchild", 20, youtube=youtube)
    assert hits[0].title == "Love"
    assert not youtube.done()
