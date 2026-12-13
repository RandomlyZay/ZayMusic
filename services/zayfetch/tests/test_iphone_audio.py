"""Interactive audio and complete offline renditions of the same library track."""

import json
import os
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor

import pytest
from fastapi.testclient import TestClient

from zayfetch import iphone_audio, main


def _probe(data: bytes) -> dict:
    return json.loads(subprocess.run([
        "ffprobe", "-v", "error", "-show_streams", "-show_format", "-show_chapters",
        "-of", "json", "pipe:0",
    ], input=data, check=True, capture_output=True).stdout)


def _packet_hashes(path) -> list[str]:
    """Per-packet payload hashes, so container timing can't mask a re-encode."""
    out = subprocess.run([
        "ffmpeg", "-v", "error", "-i", str(path), "-map", "0:a:0", "-c", "copy",
        "-f", "framemd5", "-",
    ], check=True, capture_output=True).stdout.decode()
    hashes = []
    for line in out.splitlines():
        if line.startswith("#"):
            continue
        # stream, dts, pts, duration, size, md5[, side data ...]
        hashes.append([field.strip() for field in line.split(",")][5])
    return hashes


@pytest.fixture
def library(tmp_path, monkeypatch):
    root = tmp_path / "music"
    root.mkdir()
    source = root / "original.opus"
    monkeypatch.setattr(main, "TOKEN", "")
    monkeypatch.setattr(main, "MUSIC_DIR", root)
    monkeypatch.setattr(main, "_navidrome_song_path", lambda song: f"{song}.opus")
    monkeypatch.setattr(iphone_audio, "_CACHE", tmp_path / "cache")
    return source


def test_real_opus_becomes_seekable_aac_without_changing_original(library, monkeypatch):
    subprocess.run([
        "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=duration=0.5",
        "-c:a", "libopus", str(library),
    ], check=True)
    original = library.read_bytes()
    calls = []
    encode = iphone_audio._encode

    def record(source, target):
        calls.append(target)
        encode(source, target)

    monkeypatch.setattr(iphone_audio, "_encode", record)
    client = TestClient(main.app)
    route = "/audio/original"
    with ThreadPoolExecutor(max_workers=3) as pool:
        responses = list(pool.map(lambda _: client.get(route, headers={"Range": "bytes=0-1"}), range(3)))
    assert len(calls) == 1
    head = client.head(route)
    assert head.status_code == 200 and not head.content
    assert head.headers["content-type"] == "audio/mp4"
    full = client.get(route)
    assert full.status_code == 200
    assert int(head.headers["content-length"]) == len(full.content)
    assert full.content[4:8] == b"ftyp"
    assert full.content.index(b"moov") < full.content.index(b"mdat")
    for response in responses:
        assert response.status_code == 206
        assert response.headers["content-range"] == f"bytes 0-1/{len(full.content)}"
        assert response.content == full.content[:2]
    codec = subprocess.run([
        "ffprobe", "-v", "error", "-show_entries", "stream=codec_name", "-of", "csv=p=0", "pipe:0",
    ], input=full.content, capture_output=True, check=True)
    assert codec.stdout.strip() == b"aac"
    assert library.read_bytes() == original
    assert not iphone_audio._READERS
    iphone_audio.forget(library)
    assert not calls[0].exists()


def test_broken_source_is_not_cached_and_recovers(library, monkeypatch):
    client = TestClient(main.app)
    library.write_bytes(b"not audio")
    assert client.get("/audio/original").status_code == 503
    assert not list(iphone_audio._CACHE.iterdir())
    assert not iphone_audio._READERS
    monkeypatch.setattr(iphone_audio, "_encode", lambda src, target: target.write_bytes(src.read_bytes()))
    for value in [b"v1", b"version2"]:
        library.write_bytes(value)
        assert client.get("/audio/original").content == value
    library.unlink()
    assert client.get("/audio/original").status_code == 404


def test_bounded_cache_evicts_old_copies_but_keeps_active_reader(library, monkeypatch):
    monkeypatch.setattr(iphone_audio, "_MAX_BYTES", 8)
    cache = iphone_audio._CACHE
    cache.mkdir()
    active = cache / "active.m4a"
    active.write_bytes(b"12345678")
    old = cache / "evict.m4a"
    old.write_bytes(b"older")
    monkeypatch.setattr(iphone_audio, "_READERS", {active: 1})
    iphone_audio._trim(0)
    assert active.exists() and not old.exists()


def test_trim_removes_stale_partials_but_keeps_fresh(library):
    # A killed encode leaves its .partial behind; encodes refresh mtime
    # while writing and time out at 240s, so only hour-old ones are stale.
    cache = iphone_audio._CACHE
    cache.mkdir()
    fresh = cache / "fresh.partial"
    fresh.write_bytes(b"in flight")
    stale = cache / "stale.partial"
    stale.write_bytes(b"abandoned")
    old = time.time() - 7200
    os.utime(stale, (old, old))
    iphone_audio._trim(time.time())
    assert fresh.exists() and not stale.exists()


def test_cold_play_and_seeking_bypass_full_download_queue(library, monkeypatch, tmp_path):
    import io
    from mutagen.id3 import ID3

    subprocess.run([
        "ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=duration=8.5:sample_rate=48000",
        "-c:a", "libopus", str(library),
    ], check=True)
    client = TestClient(main.app)
    route = "/listen/original/"
    # Simulate a saturated background pool without relying on execution speed.
    class Busy:
        def __enter__(self):
            pytest.fail("Playback tried to acquire a background slot")

        def __exit__(self, *args):
            pass

    monkeypatch.setattr(iphone_audio, "_ENCODERS", Busy())
    listing = client.get(route + "index.m3u8")
    assert listing.status_code == 200
    assert listing.headers["content-type"] == "application/vnd.apple.mpegurl"
    assert "#EXTINF:4.096000,\n0.aac\n#EXTINF:4.404000,\n1.aac\n#EXT-X-ENDLIST" in listing.text
    assert client.get(route + "2.aac").status_code == 404
    assert client.get(route + "-1.aac").status_code == 404
    # Seek to the end first. Each interval must decode in isolation and
    # have the exact start timestamp expected by the player.
    for index in (1, 0):
        part = client.get(route + f"{index}.aac")
        assert part.status_code == 200 and part.headers["content-type"] == "audio/aac"
        tag = ID3(io.BytesIO(part.content))
        stamp = tag.getall("PRIV")[0]
        assert stamp.owner == "com.apple.streaming.transportStreamTimestamp"
        assert int.from_bytes(stamp.data, "big") == index * 368640
        (tmp_path / f"{index}.aac").write_bytes(part.content)
    playlist = tmp_path / "index.m3u8"
    playlist.write_text(listing.text)
    pcm = subprocess.run(["ffmpeg", "-v", "error", "-xerror", "-i", str(playlist),
                          "-f", "s16le", "-ac", "1", "pipe:1"], check=True, capture_output=True)
    assert 8.5 * 48000 <= len(pcm.stdout) // 2 < 8.5 * 48000 + 1024
    assert not iphone_audio._CACHE.exists()
    # Legacy AVFoundation probes also have reserved capacity.
    assert client.get("/audio/original", headers={"Range": "bytes=0-1"}).status_code == 206
    assert client.get("/audio/original").status_code == 200
    library.unlink()
    assert client.get(route + "0.aac").status_code == 404


def test_stream_rejects_unreadable_audio(library):
    library.write_bytes(b"bad audio")
    assert TestClient(main.app).get("/listen/original/index.m3u8").status_code == 503


def test_original_route_remuxes_opus_packets_without_touching_source(library):
    subprocess.run([
        "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "sine=duration=0.75:sample_rate=48000",
        "-ac", "2", "-c:a", "libopus", str(library),
    ], check=True)
    original = library.read_bytes()
    response = TestClient(main.app).get("/audio/original/original.mp4")
    assert response.status_code == 200
    assert response.headers["content-type"] == "audio/mp4"
    assert response.content[4:8] == b"ftyp"
    assert response.content.index(b"moov") < response.content.index(b"mdat")
    media = _probe(response.content)
    assert [stream["codec_name"] for stream in media["streams"]] == ["opus"]
    assert media["chapters"] == []
    remuxed = library.with_suffix(".remux.mp4")
    remuxed.write_bytes(response.content)
    assert len(_packet_hashes(library)) > 20
    assert _packet_hashes(remuxed) == _packet_hashes(library)
    assert library.read_bytes() == original


def test_original_route_cold_range_and_head_match_full_body(library):
    subprocess.run([
        "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "sine=duration=0.6:sample_rate=48000",
        "-c:a", "libopus", str(library),
    ], check=True)
    original = library.read_bytes()
    client = TestClient(main.app)
    route = "/audio/original/original.mp4"
    first = client.get(route, headers={"Range": "bytes=0-1"})
    assert first.status_code == 206
    full = client.get(route)
    assert full.status_code == 200
    assert first.headers["content-range"] == f"bytes 0-1/{len(full.content)}"
    assert first.content == full.content[:2]
    head = client.head(route)
    assert head.status_code == 200 and not head.content
    assert head.headers["content-type"] == "audio/mp4"
    assert int(head.headers["content-length"]) == len(full.content)
    tail = client.get(route, headers={"Range": f"bytes={len(full.content) - 8}-"})
    assert tail.status_code == 206 and tail.content == full.content[-8:]
    assert library.read_bytes() == original


def test_alac_query_is_24_bit_at_source_rate_and_channels(library):
    subprocess.run([
        "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "sine=duration=0.5:sample_rate=48000",
        "-ac", "2", "-c:a", "libopus", str(library),
    ], check=True)
    body = TestClient(main.app).get("/audio/original/original.mp4?alac=true").content
    assert body[4:8] == b"ftyp" and body.index(b"moov") < body.index(b"mdat")
    media = _probe(body)
    assert len(media["streams"]) == 1
    stream = media["streams"][0]
    assert stream["codec_name"] == "alac"
    assert stream["sample_fmt"] == "s32p"
    assert stream["bits_per_raw_sample"] == "24"
    assert (stream["sample_rate"], stream["channels"]) == ("48000", 2)


def test_ogg_source_defaults_to_lossless_alac_keeping_rate_and_channels(library, monkeypatch):
    ogg = library.with_suffix(".ogg")
    subprocess.run([
        "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "sine=duration=0.5:sample_rate=44100",
        "-ac", "1", "-c:a", "libvorbis", str(ogg),
    ], check=True)
    monkeypatch.setattr(main, "_navidrome_song_path", lambda song: f"{song}.ogg")
    body = TestClient(main.app).get("/audio/original/original.mp4").content
    media = _probe(body)
    assert len(media["streams"]) == 1
    stream = media["streams"][0]
    assert stream["codec_name"] == "alac"
    assert stream["sample_fmt"] == "s32p"
    assert (stream["sample_rate"], stream["channels"]) == ("44100", 1)


def test_legacy_aac_and_original_profiles_coexist_on_one_source(library):
    subprocess.run([
        "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "sine=duration=0.5:sample_rate=48000",
        "-c:a", "libopus", str(library),
    ], check=True)
    original = library.read_bytes()
    client = TestClient(main.app)
    legacy = client.get("/audio/original")
    modern = client.get("/audio/original/original.mp4")
    lossless = client.get("/audio/original/original.mp4?alac=true")
    assert legacy.status_code == modern.status_code == lossless.status_code == 200
    assert [s["codec_name"] for s in _probe(legacy.content)["streams"]] == ["aac"]
    assert [s["codec_name"] for s in _probe(modern.content)["streams"]] == ["opus"]
    assert [s["codec_name"] for s in _probe(lossless.content)["streams"]] == ["alac"]
    assert len({legacy.content, modern.content, lossless.content}) == 3
    assert library.read_bytes() == original


def test_profiles_cache_separately_and_forget_clears_every_rendition(library):
    subprocess.run([
        "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "sine=duration=0.5:sample_rate=48000",
        "-c:a", "libopus", str(library),
    ], check=True)
    client = TestClient(main.app)
    cache = iphone_audio._CACHE
    urls = [
        "/audio/original",
        "/audio/original/original.mp4",
        "/audio/original/original.mp4?alac=true",
    ]
    for url in urls:
        assert client.get(url).status_code == 200
    entries = {path.name for path in cache.iterdir()}
    assert len(entries) == len(urls)
    assert not iphone_audio._READERS
    bodies = [client.get(url).content for url in urls]
    assert {path.name for path in cache.iterdir()} == entries
    iphone_audio.forget(library)
    assert not list(cache.iterdir())
    assert client.get(urls[1]).content == bodies[1]
    assert len(list(cache.iterdir())) == 1


def test_remux_is_rebuilt_after_source_change(library):
    client = TestClient(main.app)
    route = "/audio/original/original.mp4"
    subprocess.run([
        "ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "sine=duration=0.4:sample_rate=48000",
        "-c:a", "libopus", str(library),
    ], check=True)
    first = client.get(route).content
    subprocess.run([
        "ffmpeg", "-y", "-v", "error", "-f", "lavfi", "-i", "sine=duration=1.2:sample_rate=48000",
        "-c:a", "libopus", str(library),
    ], check=True)
    second = client.get(route).content
    remuxed = library.with_suffix(".latest.mp4")
    remuxed.write_bytes(second)
    assert first != second
    assert _packet_hashes(remuxed) == _packet_hashes(library)
