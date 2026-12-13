"""The same encoded bytes must reach AVFoundation through cold and prepared paths."""

import asyncio

import httpx
import pytest

from zayfetch import main, preview_audio


@pytest.fixture
async def route(monkeypatch):
    monkeypatch.setattr(main, "TOKEN", "")
    monkeypatch.setattr(main, "_resolve_playable_url", lambda *args: "https://audio.example/file")
    monkeypatch.setattr(preview_audio, "PREFIX", 8)
    monkeypatch.setattr(main, "_AUDIO_CHUNK", 10)
    data = b"abcdefghijklmnopqrstuvwx"
    ranges = []

    def serve(request):
        ranges.append(request.headers["Range"])
        start, end = map(int, ranges[-1][6:].split("-"))
        end = min(end, len(data) - 1)
        return httpx.Response(206, headers={
            "content-type": "audio/mp4", "content-range": f"bytes {start}-{end}/{len(data)}",
        }, content=data[start:end + 1])

    starts = preview_audio.AudioStarts(httpx.AsyncClient(transport=httpx.MockTransport(serve)))
    monkeypatch.setattr(main, "_audio_starts", starts)
    async with httpx.AsyncClient(transport=httpx.ASGITransport(app=main.app), base_url="https://app") as client:
        try:
            yield client, data, ranges
        finally:
            await starts.close()


async def test_probe_play_and_seek_use_one_opening_request(route):
    client, data, ranges = route
    path = "/preview/test1234567"
    for a, b in [(0, 1), (0, 7), (1, 3), (2, 7)]:
        result = await client.get(path, headers={"Range": f"bytes={a}-{b}"})
        assert result.status_code == 206
        assert result.content == data[a:b + 1]
        assert result.headers["content-range"] == f"bytes {a}-{b}/{len(data)}"
        assert int(result.headers["content-length"]) == len(result.content)
    assert (await client.head(path)).headers["content-length"] == str(len(data))
    assert ranges == ["bytes=0-7"]
    stream = await client.get(path)
    assert stream.status_code == 200 and stream.content == data
    assert "content-range" not in stream.headers
    assert ranges == ["bytes=0-7", "bytes=8-17", "bytes=18-23"]
    assert (await client.get(path, headers={"Range": "bytes=6-11"})).content == data[6:12]


async def test_warming_shares_first_bytes_and_does_not_mix_urls(route, monkeypatch):
    client, data, ranges = route
    starts = main._audio_starts
    monkeypatch.setattr(main.previews, "_extract", lambda vid: "https://audio.example/file")
    monkeypatch.setattr(main.previews, "_cache", main.previews.OrderedDict())
    assert (await client.post("/preview/warm", json={"videoIds": ["warm1234567"]})).json() == {"started": 1}
    await asyncio.to_thread(main.previews.audio_url, "warm1234567")
    response = await client.get("/preview/warm1234567", headers={"Range": "bytes=0-1"})
    assert response.content == data[:2] and ranges == ["bytes=0-7"]
    assert await starts.opening("https://audio.example/fresh", {"Range": "bytes=0-7"}) is None
    starts.cache["https://audio.example/file"].expires = 0
    assert await starts.opening("https://audio.example/file", {"Range": "bytes=0-7"}) is None


@pytest.mark.parametrize(("code", "mime", "span", "data"), [
    (403, "text/html", "", b""),
    (200, "audio/mp4", "", b"0123"),
    (206, "audio/mp4", "bytes 1-4/10", b"0123"),
    (206, "audio/mp4", "bytes 0-3/10", b"01"),
    (206, "audio/mp4", "bytes 0-3/10", b"01234"),
    (206, "text/html", "bytes 0-3/10", b"oops"),
])
async def test_unexpected_responses_fall_back_to_normal_stream(monkeypatch, code, mime, span, data):
    monkeypatch.setattr(preview_audio, "PREFIX", 4)
    transport = httpx.MockTransport(lambda _: httpx.Response(
        code, headers={"Content-Range": span, "Content-Type": mime}, content=data))
    starts = preview_audio.AudioStarts(httpx.AsyncClient(transport=transport))
    try:
        assert await starts.opening("https://audio.example/file", {"Range": "bytes=0-1"}) is None
        assert not starts.cache and not starts.pending
    finally:
        await starts.close()


async def test_cancelled_probe_cannot_cancel_playback(monkeypatch):
    started, release = asyncio.Event(), asyncio.Event()
    calls = []

    async def serve(request):
        calls.append(request.headers["Range"])
        started.set()
        await release.wait()
        return httpx.Response(206, headers={"content-type": "audio/mp4", "content-range": "bytes 0-2/3"},
                              content=b"abc")

    starts = preview_audio.AudioStarts(httpx.AsyncClient(transport=httpx.MockTransport(serve)))
    try:
        url = "https://audio.example/file"
        probe = asyncio.create_task(starts.opening(url, {"Range": "bytes=0-1"}))
        await asyncio.wait_for(started.wait(), timeout=2)
        probe.cancel()
        with pytest.raises(asyncio.CancelledError):
            await probe
        release.set()
        result = await starts.opening(url, {"Range": "bytes=0-2"})
        assert result.content == b"abc" and len(calls) == 1
    finally:
        await starts.close()
