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
        return main._SearchBundle(candidates=[Candidate(videoId="track-1", source="ytmusic", title=query, channel="Artist")])

    def videos(query, count, kind):
        calls.append(kind)
        return []

    def search_metadata(query, limit=5):
        calls.append("search_metadata")
        return main._SearchBundle()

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
    monkeypatch.setattr(main, "_search_providers", lambda *a: main._SearchBundle(candidates=hits))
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
    mixed_calls = []

    def slow(*args):
        assert release.wait(5)
        return []

    monkeypatch.setattr(main, "_search_ytmusic", lambda q, n, kind="songs": [original] if kind == "songs" else slow())
    def mixed(q):
        mixed_calls.append(q)
        assert release.wait(5)
        return main._SearchBundle(
            artists=[main.ArtistResult(browseId="UClove", name="Love")],
            search_order=[main.SearchOrderItem(type="artist", id="UClove")])

    monkeypatch.setattr(main, "_search_metadata", mixed)
    monkeypatch.setattr(main.discovery, "ytm_suggestions", slow)
    with ThreadPoolExecutor() as pool:
        request = pool.submit(main.search, "Love", 50, "all")
        try:
            partial = request.result(timeout=2)
            assert partial.candidates[0].title == "Love"
            assert partial.searchOrderPending and not partial.searchOrder
            assert original.score == 0
        finally:
            release.set()
    complete = main.search("Love", 50, "all")
    assert not complete.searchOrderPending
    assert complete.searchOrder[0].id == "UClove"
    assert mixed_calls == ["Love"]


def test_album_expansion_reuses_metadata(monkeypatch):
    calls = []
    album = {"title": "Views", "artist": "Drake", "browseId": "album"}
    monkeypatch.setattr(main, "_search_metadata", lambda q: main._SearchBundle(albums=calls.append(q) or [album], top_artist="Drake"))
    monkeypatch.setattr(main, "_search_ytmusic", lambda *args: [])
    monkeypatch.setattr(main, "_expand_album", lambda a: [
        Candidate(videoId="song", source="ytmusic", title="One Dance", channel="Drake")
    ])
    result = main._music_search("Drake Views", 20)
    assert result.candidates[0].title == "One Dance"
    assert result.albums == [album]
    assert calls == ["Drake Views"]


def _mock_search_jobs(monkeypatch, songs, videos, mixed):
    def lookup(fn, *args, **kwargs):
        if fn is main._search_metadata:
            return mixed
        if fn is main._search_ytmusic:
            return videos if args[-1] == "videos" else songs
        assert fn is main._album_candidates
        expanded = Future()
        expanded.set_result([])
        return expanded

    monkeypatch.setattr(search_jobs, "lookup", lookup)


def test_cold_music_match_arriving_during_video_wait_is_returned(monkeypatch):
    songs, youtube, meta = Future(), Future(), Future()
    meta.set_result(main._SearchBundle())
    _mock_search_jobs(monkeypatch, songs, youtube, meta)
    real_result = search_jobs.result
    monkeypatch.setattr(search_jobs, "result", lambda job, timeout, default: real_result(job, 0, default))

    def complete_music(pending, **kw):
        assert songs in pending and youtube in pending
        songs.set_result([Candidate(videoId="track", source="ytmusic", title="Love", channel="Musiq Soulchild")])

    monkeypatch.setattr(main, "wait", complete_music)
    hits = main._music_search("Love Musiq Soulchild", 20, include_videos=True).candidates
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
    meta.set_result(main._SearchBundle())
    _mock_search_jobs(monkeypatch, songs, youtube, meta)
    waits = []

    def complete_youtube(pending, *, timeout, return_when):
        assert pending == [youtube]
        waits.append(timeout)
        youtube.set_result([Candidate(videoId="upload", source="youtube", title="Midnight parody", channel="Fan")])

    monkeypatch.setattr(main, "wait", complete_youtube)
    hits = main._music_search("midnight parody", 20, include_videos=True).candidates
    assert len(waits) == 1 and 1 < waits[0] <= 5
    assert [c.videoId for c in hits] == ["song", "upload"]


def test_partial_result_survives_video_timeout(monkeypatch):
    from types import SimpleNamespace

    songs, youtube, meta = Future(), Future(), Future()
    songs.set_result([Candidate(videoId="song", source="ytmusic", title="Midnight", channel="Artist")])
    meta.set_result(main._SearchBundle())
    _mock_search_jobs(monkeypatch, songs, youtube, meta)
    times = iter([100, 102, 105])
    monkeypatch.setattr(main, "time", SimpleNamespace(monotonic=lambda: next(times)))
    waits = []
    monkeypatch.setattr(main, "wait", lambda pending, **kw: waits.append(kw["timeout"]))
    hits = main._music_search("midnight parody", 20, include_videos=True).candidates
    assert waits == [3]
    assert hits == songs.result() and not youtube.done()


def _client(monkeypatch):
    monkeypatch.setattr(main, "TOKEN", "")
    monkeypatch.setattr(main.discovery, "ytm_suggestions", lambda *args: [])
    monkeypatch.setattr(main.discovery, "lastfm_correction", lambda *args: None)
    return TestClient(main.app)


def test_mixed_search_reports_ytm_artists_order_and_keeps_richer_song(monkeypatch):
    def search(method, query, *, limit, filter=None):
        assert method == "search"
        if filter == "songs":
            return [{
                "videoId": "mixedsong",
                "title": "Midnight",
                "artists": [{"name": "Artist", "id": "UCartist"}],
                "album": {"name": "Record", "id": "MPREb_record"},
                "duration": "3:20",
                "views": "1M",
                "isExplicit": True,
                "thumbnails": [{"url": "https://thumb/filtered", "width": 120, "height": 90}],
            }]
        if filter in ("videos", "albums"):
            return []
        return [
            {"resultType": "artist", "artists": [{"name": "Artist", "id": "UCartist"}],
             "thumbnails": [{"url": "https://thumb/artist", "width": 200, "height": 200}]},
            {"resultType": "video", "videoId": "mixedsong", "title": "Midnight (Video)",
             "artists": [{"name": "Vevo"}], "duration": "3:21", "views": "5M",
             "thumbnails": [{"url": "https://thumb/video", "width": 120, "height": 90}]},
            {"resultType": "playlist", "browseId": "VLPLlist", "title": "Playlist"},
            {"resultType": "album", "browseId": "MPREb_main", "title": "Main Album",
             "artists": [{"name": "Artist"}], "year": 2024, "isExplicit": False,
             "thumbnails": [{"url": "https://thumb/album", "width": 300, "height": 300}]},
            {"resultType": "video", "videoId": "mixedtop", "title": "Artist - Midnight",
             "artists": [{"name": "Uploader"}], "duration": "1:17", "views": "303K"},
            {"resultType": "artist", "artist": "Second Artist", "browseId": "UCsecond",
             "thumbnails": []},
            {"resultType": "artist", "artist": "Duplicate Artist", "browseId": "UCartist",
             "thumbnails": [{"url": "https://thumb/duplicate"}]},
            {"resultType": "video", "videoId": "hidden", "title": "Gone", "isAvailable": False},
            {"resultType": "album", "title": "No ID Album"},
            {"resultType": "artist", "browseId": "invalid-no-name"},
            {"resultType": "song", "title": "No ID Song"},
            {"resultType": "video", "videoId": "mixedtop", "title": "Duplicate"},
        ]

    monkeypatch.setattr(main.discovery, "ytmusic_call", search)
    body = _client(monkeypatch).get(
        "/search", params={"q": "ZayProbeMixed", "source": "all", "limit": 20}
    ).json()

    assert body["searchOrder"] == [
        {"type": "artist", "id": "UCartist"},
        {"type": "song", "id": "mixedsong"},
        {"type": "album", "id": "MPREb_main"},
        {"type": "song", "id": "mixedtop"},
        {"type": "artist", "id": "UCsecond"},
    ]
    assert body["artists"] == [
        {"browseId": "UCartist", "name": "Artist",
         "thumbnails": [{"url": "https://thumb/artist", "width": 200, "height": 200}]},
        {"browseId": "UCsecond", "name": "Second Artist", "thumbnails": []},
    ]
    assert body["albums"][0]["browseId"] == "MPREb_main"
    assert body["albums"][0]["year"] == 2024
    rows = {row["videoId"]: row for row in body["candidates"]}
    assert set(rows) == {"mixedsong", "mixedtop"}
    assert rows["mixedsong"]["source"] == "ytmusic"
    assert rows["mixedsong"]["title"] == "Midnight"
    assert rows["mixedsong"]["album"] == "Record"
    assert rows["mixedsong"]["explicit"] is True
    assert rows["mixedsong"]["thumbnails"][0]["url"] == "https://thumb/filtered"
    assert rows["mixedtop"]["source"] == "youtube"
    assert rows["mixedtop"]["title"] == "Artist - Midnight"
    assert rows["mixedtop"]["durationSec"] == 77
    assert rows["mixedtop"]["views"] == 303_000


def test_late_album_enrichment_does_not_block_mixed_metadata(monkeypatch):
    started, release, finished = threading.Event(), threading.Event(), threading.Event()

    def search(method, query, *, limit, filter=None):
        if filter == "albums":
            started.set()
            assert release.wait(5)
            finished.set()
            return [{"browseId": "MPREb_late", "title": "Late Album",
                     "artists": [{"name": "Ranked Artist"}], "year": 2025}]
        if filter in ("songs", "videos"):
            return []
        return [
            {"resultType": "artist", "artists": [{"name": "Ranked Artist", "id": "UCrank"}],
             "thumbnails": [{"url": "https://thumb/rank", "width": 100, "height": 100}]},
            {"resultType": "album", "browseId": "MPREb_first", "title": "First Album",
             "artists": [{"name": "Ranked Artist"}], "year": 2024},
        ]

    monkeypatch.setattr(main.discovery, "ytmusic_call", search)
    client = _client(monkeypatch)
    with ThreadPoolExecutor() as pool:
        response = pool.submit(client.get, "/search", params={"q": "ZayProbeLate", "source": "all"})
        try:
            assert started.wait(2)
            first = response.result(timeout=2).json()
            assert first["artists"][0]["browseId"] == "UCrank"
            assert first["searchOrder"] == [
                {"type": "artist", "id": "UCrank"},
                {"type": "album", "id": "MPREb_first"},
            ]
            assert [a["browseId"] for a in first["albums"]] == ["MPREb_first"]
        finally:
            release.set()
    assert finished.wait(2)
    second = client.get("/search", params={"q": "ZayProbeLate", "source": "all"}).json()
    assert [a["browseId"] for a in second["albums"]] == ["MPREb_first", "MPREb_late"]
    assert second["searchOrder"] == first["searchOrder"]


def test_unfiltered_top_song_missing_from_filtered_results_is_a_candidate(monkeypatch):
    def search(method, query, *, limit, filter=None):
        if filter == "songs":
            return [{"videoId": "other1", "title": "Other Song",
                     "artists": [{"name": "Other"}], "duration": "2:00"}]
        if filter in ("videos", "albums"):
            return []
        return [
            {"resultType": "song", "videoId": "topsong", "title": "Top Hit",
             "artists": [{"name": "Star", "id": "UCstar"}],
             "album": {"name": "Top Album", "id": "MPREb_top"},
             "duration": "3:01", "views": "2M", "isExplicit": False,
             "thumbnails": [{"url": "https://thumb/top", "width": 544, "height": 544}]},
            {"resultType": "video", "videoId": "topvid", "title": "Top Video",
             "artists": [{"name": "Uploader"}], "duration": "0:45", "views": "10K"},
        ]

    monkeypatch.setattr(main.discovery, "ytmusic_call", search)
    body = _client(monkeypatch).get(
        "/search", params={"q": "ZayProbeTop", "source": "all", "limit": 10}
    ).json()
    rows = {row["videoId"]: row for row in body["candidates"]}
    assert {"topsong", "topvid", "other1"} <= set(rows)
    assert rows["topsong"]["title"] == "Top Hit"
    assert rows["topsong"]["channel"] == "Star"
    assert rows["topsong"]["album"] == "Top Album"
    assert rows["topsong"]["views"] == 2_000_000
    assert body["searchOrder"] == [
        {"type": "song", "id": "topsong"},
        {"type": "song", "id": "topvid"},
    ]


def test_other_search_sources_do_not_expose_mixed_fields(monkeypatch):
    def search(method, query, *, limit, filter=None):
        if filter == "songs":
            return [{"videoId": "legacysong", "title": "Legacy", "artists": [{"name": "Artist"}]}]
        if filter == "videos":
            return [{"videoId": "legacyvid", "title": "Legacy Video",
                     "artists": [{"name": "Uploader"}]}]
        if filter == "albums":
            return []
        return [
            {"resultType": "artist", "artists": [{"name": "Artist", "id": "UClegacy"}]},
            {"resultType": "album", "browseId": "MPREb_legacy", "title": "Legacy Album",
             "artists": [{"name": "Artist"}]},
        ]

    monkeypatch.setattr(main.discovery, "ytmusic_call", search)
    client = _client(monkeypatch)
    music = client.get("/search", params={"q": "ZayProbeLegacy", "source": "music"}).json()
    assert music["candidates"][0]["videoId"] == "legacysong"
    assert music["artists"] == [] and music["searchOrder"] == []
    youtube = client.get("/search", params={"q": "ZayProbeLegacy", "source": "youtube"}).json()
    assert youtube["candidates"][0]["videoId"] == "legacyvid"
    assert youtube["artists"] == [] and youtube["searchOrder"] == []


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
        rows = main._search_providers("midnight parody", 50, source).candidates
        assert [c.videoId for c in rows] == ["upload"]
    assert main._search_yt_dlp not in calls


def test_mixed_order_respects_limits_and_keeps_provider_top_song(monkeypatch):
    def search(method, query, *, limit, filter=None):
        if filter == "songs":
            return [{"videoId": "scored", "title": query, "artists": [{"name": "Artist"}]}]
        if filter:
            return []
        return [
            {"resultType": "song", "videoId": "featured", "title": "Featured"},
            {"resultType": "song", "videoId": "other", "title": "Another"},
            *[{"resultType": "album", "title": f"Record {i}", "browseId": f"album{i}"} for i in range(8)],
        ]

    monkeypatch.setattr(main.discovery, "ytmusic_call", search)
    data = _client(monkeypatch).get("/search", params={"q": "Other query", "limit": 1}).json()
    assert [c["videoId"] for c in data["candidates"]] == ["featured"]
    assert [item["id"] for item in data["searchOrder"]] == ["featured", *[a["browseId"] for a in data["albums"]]]
    assert len(data["albums"]) == 6


def test_artist_alone_is_a_result_when_both_filtered_tabs_stall(monkeypatch):
    release = threading.Event()

    def search(method, query, *, limit, filter=None):
        if not filter:
            return [{"resultType": "artist", "artists": [{"name": "ZaySolo", "id": "UCsolo"}]}]
        if filter != "albums":
            assert release.wait(5)
        return []

    monkeypatch.setattr(main.discovery, "ytmusic_call", search)
    client = _client(monkeypatch)
    with ThreadPoolExecutor() as pool:
        result = pool.submit(client.get, "/search", params={"q": "ZaySolo"})
        try:
            data = result.result(timeout=2).json()
            assert data["artists"][0]["name"] == "ZaySolo"
            assert data["searchOrder"] == [{"type": "artist", "id": "UCsolo"}]
            assert not data["candidates"]
        finally:
            release.set()


def test_malformed_cards_do_not_erase_the_featured_artist_or_following_album(monkeypatch):
    def search(method, query, *, limit, filter=None):
        if filter:
            return []
        return [
            {"resultType": "artist", "artist": {"bad": "format"}, "browseId": "bad"},
            {"resultType": "artist", "artist": "Wrong", "browseId": "bad/id"},
            {"resultType": "artist", "category": "Top result",
             "artists": [{"name": "Featured", "id": "UCfeatured"}]},
            {"resultType": "song", "videoId": "firstsong", "title": "Featured Song"},
            {"resultType": "album", "browseId": "bad", "title": None},
            {"resultType": "artist", "artists": {"id": "bad"}},
            {"resultType": "album", "browseId": "record", "title": "Record", "year": "unknown",
             "thumbnails": [{"url": "cover", "width": None}]},
            {"resultType": "song", "videoId": "unrelated", "title": "Separate Song"},
        ]

    monkeypatch.setattr(main.discovery, "ytmusic_call", search)
    body = _client(monkeypatch).get("/search", params={"q": "Malformed cards"}).json()
    assert [r["id"] for r in body["searchOrder"]] == ["UCfeatured", "firstsong", "record", "unrelated"]
    assert body["albums"][0]["title"] == "Record" and body["albums"][0]["year"] is None
    assert {c["videoId"]: c["channel"] for c in body["candidates"]} == {
        "firstsong": "Featured", "unrelated": "",
    }


def test_search_keeps_the_public_artist_credits_on_a_collaboration(monkeypatch):
    primary, guest = "UC" + "P" * 22, "UC" + "G" * 22

    def search(method, query, *, limit, filter=None):
        if filter:
            return []
        return [{"resultType": "song", "videoId": "together", "title": "Together",
                 "artists": [{"name": "Lead", "id": primary}, {"name": "Guest", "id": guest},
                             None, {"id": primary}, {"id": "wrong"}, {"id": 1}]}]

    monkeypatch.setattr(main.discovery, "ytmusic_call", search)
    body = _client(monkeypatch).get("/search", params={"q": "Collaboration test"}).json()
    song = body["candidates"][0]
    assert song["channel"] == "Lead"
    assert song["artistBrowseIds"] == [primary, guest]


def test_repeat_query_recovers_mixed_order_after_temporary_provider_error(monkeypatch):
    attempts = 0

    def search(method, query, *, limit, filter=None):
        if filter == "songs":
            return [{"videoId": "song", "title": query}]
        if filter:
            return []
        nonlocal attempts
        attempts += 1
        if attempts == 1:
            raise TimeoutError
        return [{"resultType": "artist", "artist": query, "browseId": "UCretry"}]

    monkeypatch.setattr(main.discovery, "ytmusic_call", search)
    client = _client(monkeypatch)
    params = {"q": "Transient failure"}
    first = client.get("/search", params=params).json()
    assert first["candidates"][0]["videoId"] == "song" and not first["searchOrder"]
    assert first["searchOrderPending"]
    second = client.get("/search", params=params).json()
    assert second["searchOrder"] == [{"type": "artist", "id": "UCretry"}]
    assert not second["searchOrderPending"]


def test_cold_mixed_album_can_arrive_after_a_fast_filtered_song(monkeypatch):
    from types import SimpleNamespace

    # A reused connection supplied the Songs tab after 0.45s, while the mixed
    # search needed its own visitor setup. Advance a fake clock on Future reads.
    query = "Random Access Memories"
    album = {"browseId": "MPRErecord", "title": query, "artist": "Daft Punk"}
    song = Candidate(videoId="titletrack", title=query, channel="Other", source="ytmusic")
    now = 0.0
    songs, videos, mixed = Future(), Future(), Future()
    videos.set_result([])
    ready = {
        songs: (0.45, [song]),
        mixed: (1.5, main._SearchBundle(albums=[album], search_order=[
            main.SearchOrderItem(type="album", id="MPRErecord")])),
    }
    _mock_search_jobs(monkeypatch, songs, videos, mixed)
    original = search_jobs.result

    def read(job, timeout, default):
        nonlocal now
        if not job.done():
            when, value = ready[job]
            now = min(when, now + timeout)
            if now >= when:
                job.set_result(value)
        return original(job, 0, default)

    monkeypatch.setattr(main, "time", SimpleNamespace(monotonic=lambda: now))
    monkeypatch.setattr(search_jobs, "result", read)
    result = main._music_search(query, 20, include_videos=True)
    assert [ref.id for ref in result.search_order] == ["MPRErecord"]
    assert result.albums == [album] and result.candidates == [song]


def test_only_an_exact_top_artist_prefetches_an_overview(monkeypatch):
    key = "UC" + "c" * 22

    def search(method, query, *, limit, filter=None):
        if filter:
            return []
        artist = {"resultType": "artist", "artists": [{"name": "Zay Artist", "id": key}]}
        if query == "zay artist":
            return [{"resultType": "song", "videoId": "leadingSong", "title": "Top Track"}, artist]
        return [artist]

    calls = []
    monkeypatch.setattr(main.discovery, "ytmusic_call", search)
    monkeypatch.setattr(main.artists, "prefetch", lambda artist, _: calls.append(artist))
    client = _client(monkeypatch)
    for query in ["Zay Arti", "zay artist", "Different name"]:
        assert client.get("/search", params={"q": query}).status_code == 200
    assert not calls
    # Use a distinct search job even when provider requests are shared by case.
    assert client.get("/search", params={"q": '"Zay Artist"'}).status_code == 200
    assert calls == [key]
