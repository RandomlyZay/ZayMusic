"""New-music playback forwards byte ranges and rejects invalid IDs."""

import httpx
from fastapi.testclient import TestClient

from zayfetch import main


def test_preview_rejects_invalid_id(monkeypatch):
    monkeypatch.setattr(main, "TOKEN", "")
    response = TestClient(main.app).get("/preview/invalid!")
    assert response.status_code == 400


def test_preview_streams_audio_range(monkeypatch):
    monkeypatch.setattr(main, "TOKEN", "")
    monkeypatch.setattr(main, "_resolve_playable_url", lambda *a: "https://audio.example/audio.m4a")
    requests = []

    def respond(request):
        requests.append(request)
        return httpx.Response(206, headers={
            "content-type": "audio/mp4", "content-range": "bytes 0-3/100",
            "accept-ranges": "bytes", "content-length": "4",
        }, content=b"test")

    original_client = httpx.AsyncClient
    monkeypatch.setattr(main.httpx, "AsyncClient", lambda **kwargs: original_client(
        transport=httpx.MockTransport(respond), **kwargs
    ))
    response = TestClient(main.app).get("/preview/test1234567", headers={"Range": "bytes=0-3"})
    assert response.status_code == 206
    assert response.content == b"test"
    assert response.headers["content-range"] == "bytes 0-3/100"
    assert requests[0].headers["range"] == "bytes=0-3"


def test_preview_and_warm_routes_use_the_resolver(monkeypatch):
    monkeypatch.setattr(main, "TOKEN", "")
    monkeypatch.setattr(main.previews, "audio_url", lambda vid: (_ for _ in ()).throw(main.previews.Unavailable("x")))
    warmed = []
    monkeypatch.setattr(main.previews, "warm", lambda ids: warmed.extend(ids) or len(ids))
    client = TestClient(main.app)
    monkeypatch.setattr(main.downloader, "cookies_file", lambda: "/tmp/cookies.txt")
    assert client.get("/preview/test1234567").status_code == 502
    response = client.post("/preview/warm", json={"videoIds": ["test1234567", "bad!"]})
    assert response.json() == {"started": 1}
    assert warmed == ["test1234567"]


def test_refreshes_expired_url_and_recovers_on_retry(monkeypatch):
    monkeypatch.setattr(main, "TOKEN", "")
    vid = "deadlink123"
    main.previews._store(vid, "https://audio.example/expired")
    monkeypatch.setattr(main.previews, "_extract", lambda _: "https://audio.example/fresh")
    attempts = []

    def respond(request):
        attempts.append((request.url.path, request.headers["range"]))
        if request.url.path == "/expired":
            return httpx.Response(403)
        return httpx.Response(206, headers={"content-type": "audio/mp4"}, content=b"ab")

    original = httpx.AsyncClient
    monkeypatch.setattr(main.httpx, "AsyncClient", lambda **kwargs: original(
        transport=httpx.MockTransport(respond), **kwargs
    ))
    response = TestClient(main.app).get(f"/preview/{vid}", headers={"Range": "bytes=0-1"})
    assert response.status_code == 206 and response.content == b"ab"
    assert attempts == [("/expired", "bytes=0-1"), ("/fresh", "bytes=0-1")]
    assert main.previews.cached(vid) == "https://audio.example/fresh"
    main.previews.discard_url("https://audio.example/fresh")


def test_retries_then_uses_only_the_same_recording_for_all_ranges(monkeypatch):
    monkeypatch.setattr(main, "TOKEN", "")
    monkeypatch.setattr(main.downloader, "cookies_file", lambda: "/fixture")
    monkeypatch.setattr(main.previews, "_sources", main.previews.OrderedDict())
    primary = "selected123"
    replacement = "newsource12"
    calls = []

    def extract(vid):
        calls.append(vid)
        if vid != replacement:
            raise main.previews.Unavailable()
        return "https://audio.example/alternate"

    def candidate(vid, title="Love", artist="Musiq Soulchild", seconds=305, explicit=False):
        return main.Candidate(title=title, channel=artist, videoId=vid,
                              source="ytmusic", durationSec=seconds, explicit=explicit)

    monkeypatch.setattr(main.previews, "_extract", extract)
    monkeypatch.setattr(main, "_search_ytmusic", lambda *_: [
        candidate(primary), candidate("wrongartist", artist="Cover Band"),
        candidate("liveversion", title="Love (Live)"), candidate("wronglength", seconds=315),
        candidate("explicitedt", explicit=True), candidate(replacement, seconds=304),
    ])
    original = httpx.AsyncClient
    mock = httpx.MockTransport(lambda _: httpx.Response(206, headers={"content-type": "audio/mp4"}, content=b"ok"))
    monkeypatch.setattr(main.httpx, "AsyncClient", lambda **kwargs: original(transport=mock, **kwargs))
    client = TestClient(main.app)
    for header in ("bytes=0-1", "bytes=2-3"):
        response = client.get(f"/preview/{primary}", params={"artist": "Musiq Soulchild", "title": "Love",
                              "duration": 305}, headers={"Range": header})
        assert response.status_code == 206
    assert calls == [primary, primary, replacement]
    # Even when a signed URL expires between probes, stay on the exact
    # alternate encoding. Switching at a byte offset would corrupt playback.
    main.previews.discard_url("https://audio.example/alternate")
    response = client.get(f"/preview/{primary}", params={"artist": "Musiq Soulchild", "title": "Love",
                          "duration": 305}, headers={"Range": "bytes=128-129"})
    assert response.status_code == 206
    assert calls == [primary, primary, replacement, replacement]
    main.previews.discard_url("https://audio.example/alternate")


def test_no_substitution_in_the_middle_of_a_stream(monkeypatch):
    monkeypatch.setattr(main, "TOKEN", "")
    monkeypatch.setattr(main.downloader, "cookies_file", lambda: "/fixture")
    calls = []

    def fail(vid):
        calls.append(vid)
        raise main.previews.Unavailable()

    monkeypatch.setattr(main.previews, "_extract", fail)
    monkeypatch.setattr(main, "_alternate_source", lambda *_: "otherupload")
    response = TestClient(main.app).get("/preview/primary1234?artist=Artist&title=Song&duration=200",
                                        headers={"Range": "bytes=1024-2048"})
    assert response.status_code == 502
    assert calls == ["primary1234", "primary1234"]


def test_preview_and_save_share_two_authenticated_audio_sources(monkeypatch, tmp_path):
    monkeypatch.setattr(main.downloader, "cookies_file", lambda: "/fixture")
    opts = main.previews._ydl_options(True)
    assert opts["extractor_args"]["youtube"]["player_client"] == ["web_music"]
    assert opts["extractor_args"]["youtube"]["skip"] == ["dash", "hls", "translated_subs"]
    assert opts["format"] == "bestaudio[ext=m4a][protocol=https]"
    command = main.downloader.build_cmd("example1234", tmp_path)
    assert "--cookies" in command
    assert command[command.index("--http-chunk-size") + 1] == "512K"
    assert "youtube:player_client=tv_downgraded,web_music" in command


def test_head_uses_the_same_metadata_as_playback_without_a_body(monkeypatch):
    monkeypatch.setattr(main, "TOKEN", "")
    monkeypatch.setattr(main, "_resolve_playable_url", lambda *_: "https://audio.example/sample")

    def respond(request):
        # The provider may reject direct HEAD; proxy a GET and close it before reading.
        assert request.method == "GET"
        return httpx.Response(200, headers={
            "content-type": "audio/mp4", "accept-ranges": "bytes", "content-length": "4",
        }, content=b"test")

    original = httpx.AsyncClient
    monkeypatch.setattr(main.httpx, "AsyncClient", lambda **kwargs: original(
        transport=httpx.MockTransport(respond), **kwargs
    ))
    response = TestClient(main.app).head("/preview/test1234567")
    assert response.status_code == 200 and not response.content
    assert response.headers["content-length"] == "4"
    assert response.headers["accept-ranges"] == "bytes"


def test_full_and_open_ended_audio_are_assembled_from_bounded_reads(monkeypatch):
    monkeypatch.setattr(main, "TOKEN", "")
    monkeypatch.setattr(main, "_AUDIO_CHUNK", 4)
    monkeypatch.setattr(main, "_resolve_playable_url", lambda *_: "https://audio.example/song")
    data = b"abcdefghijk"
    def respond(request):
        start, stop = map(int, request.headers["Range"][6:].split("-"))
        assert stop - start < 4
        stop = min(stop, len(data) - 1)
        return httpx.Response(206, headers={"Content-Type": "audio/mp4",
                              "Content-Range": f"bytes {start}-{stop}/{len(data)}"},
                              content=data[start:stop + 1])

    original = httpx.AsyncClient
    monkeypatch.setattr(main.httpx, "AsyncClient", lambda **kwargs: original(
        transport=httpx.MockTransport(respond), **kwargs))
    client = TestClient(main.app)
    url = "/preview/selected123"
    response = client.get(url)
    assert response.status_code == 200 and response.content == data
    assert "content-range" not in response.headers
    assert client.head(url).headers["content-length"] == "11"
    for raw, end in [("bytes=2-", 10), ("bytes=2-9", 9)]:
        response = client.get(url, headers={"Range": raw})
        assert response.status_code == 206 and response.content == data[2:end + 1]
        assert response.headers["content-range"] == f"bytes 2-{end}/11"


def test_warming_never_reserves_a_track_when_busy(monkeypatch):
    import threading
    preview = main.previews
    monkeypatch.setattr(preview, "_warm_slots", threading.BoundedSemaphore(0))
    assert preview.warm(["testbusy123"]) == 0
    assert "testbusy123" not in preview._inflight


def test_preview_falls_back_only_when_music_has_no_direct_audio(monkeypatch):
    from types import SimpleNamespace
    calls = []

    def ydl(cookies, *, fallback):
        calls.append(fallback)
        return SimpleNamespace(extract_info=lambda *a, **kw: {"url": "https://audio.example"} if fallback else {})

    monkeypatch.setattr(main.previews, "_ydl", ydl)
    assert main.previews._extract_in_process("testbusy123", with_cookies=True) == "https://audio.example"
    assert calls == [False, True]
