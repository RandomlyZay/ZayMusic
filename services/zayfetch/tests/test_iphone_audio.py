"""Interactive audio and complete offline renditions of the same library track."""

import subprocess
from concurrent.futures import ThreadPoolExecutor

import pytest
from fastapi.testclient import TestClient

from zayfetch import iphone_audio, main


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
