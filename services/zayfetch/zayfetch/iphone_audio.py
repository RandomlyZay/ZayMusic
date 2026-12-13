"""AAC and original-quality renditions for AVFoundation. Originals never change."""

from __future__ import annotations

import hashlib
import io
import math
import os
import subprocess
import tempfile
import threading
import time
from functools import lru_cache
from pathlib import Path

import mutagen
from mutagen.id3 import ID3, PRIV

from fastapi import HTTPException
from fastapi.responses import FileResponse, Response

# Cache only derived audio in the container's temporary filesystem. A cache hit
# always goes through a fresh authorized lookup of the original file first.
_CACHE = Path(tempfile.gettempdir()) / "zay-iphone-aac"
_MAX_BYTES = 2 * 1024**3
_MAX_AGE = 24 * 3600
# Encodes time out at 240s and keep refreshing a partial's mtime while they
# write, so an hour-old partial cannot be in flight.
_PARTIAL_MAX_AGE = 3600
_LOCKS = tuple(threading.Lock() for _ in range(64))
_ENCODERS = threading.BoundedSemaphore(2)
_RANGE_ENCODERS = threading.BoundedSemaphore(2)
_SEGMENT_ENCODERS = threading.BoundedSemaphore(3)
_CACHE_LOCK = threading.Lock()
_READERS: dict[Path, int] = {}


class _AudioFile(FileResponse):
    """Pin cache files while Starlette is reading them, even for Range or HEAD."""

    async def __call__(self, scope, receive, send):
        try:
            await super().__call__(scope, receive, send)
        finally:
            _release(self.path)


def _release(path: Path) -> None:
    with _CACHE_LOCK:
        _READERS[path] -= 1
        if not _READERS[path]:
            del _READERS[path]


def forget(source: Path) -> None:
    """Called before the original's seven-day retention window expires."""
    key = _cache_key(source)
    with _LOCKS[int(key[:2], 16) % len(_LOCKS)], _CACHE_LOCK:
        for suffix in _SUFFIXES:
            (_CACHE / f"{key}{suffix}").unlink(missing_ok=True)


def _trim(now: float) -> None:
    # Scan without _CACHE_LOCK so a big cache cannot stall reader
    # registration or release; re-check _READERS under the lock per eviction.
    entries = []
    size = 0
    for pattern in ("*.m4a", "*.mp4"):
        for path in _CACHE.glob(pattern):
            try:
                stat = path.stat()
            except OSError:
                continue
            size += stat.st_size
            entries.append((stat.st_mtime, stat.st_size, path))
    for path in _CACHE.glob("*.partial"):
        try:
            stale = path.stat().st_mtime < now - _PARTIAL_MAX_AGE
        except OSError:
            continue
        if stale:
            path.unlink(missing_ok=True)
    for accessed, count, path in sorted(entries):
        if size <= _MAX_BYTES and accessed >= now - _MAX_AGE:
            break
        with _CACHE_LOCK:
            if path in _READERS:
                continue
            path.unlink(missing_ok=True)
        size -= count


def _cache_key(source: Path) -> str:
    stat = source.stat()
    fingerprint = (str(source), stat.st_ino, stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns)
    return hashlib.sha256(repr(fingerprint).encode()).hexdigest()


_SUFFIXES = (".m4a", ".original.mp4", ".alac.mp4")


def _encode(source: Path, target: Path) -> None:
    # Old clients keep their AAC route. For new clients preserve the Opus
    # packets, or encode decoded samples as 24-bit ALAC at the source rate.
    if target.name.endswith(".original.mp4"):
        codec = ["-c:a", "copy"]
    elif target.name.endswith(".alac.mp4"):
        codec = ["-c:a", "alac", "-sample_fmt", "s32p"]
    else:
        codec = ["-c:a", "aac", "-profile:a", "aac_low", "-ac", "2", "-b:a", "192k"]
    with tempfile.NamedTemporaryFile(dir=_CACHE, suffix=".partial") as partial:
        subprocess.run([
            "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
            "-threads", "1", "-i", str(source), "-map", "0:a:0",
            "-map_metadata", "-1", "-map_chapters", "-1", "-vn", *codec,
            "-threads", "1", "-movflags", "+faststart", "-f",
            "ipod" if target.suffix == ".m4a" else "mp4", partial.name,
        ], check=True, timeout=240, capture_output=True)
        if not os.fstat(partial.fileno()).st_size or _cache_key(source) != target.name.split(".")[0]:
            raise OSError("Audio source changed")
        with _CACHE_LOCK:
            os.link(partial.name, target)


def _serve(source: Path, suffix: str, *, interactive: bool) -> FileResponse:
    try:
        _CACHE.mkdir(mode=0o700, exist_ok=True)
        key = _cache_key(source)
        target = _CACHE / f"{key}{suffix}"
        with _CACHE_LOCK:
            _READERS[target] = _READERS.get(target, 0) + 1
        try:
            if not target.exists():
                # Older iPhones request byte ranges. Don't queue those behind
                # bulk downloads or hold a striped lock while waiting for a slot.
                slots = _RANGE_ENCODERS if interactive else _ENCODERS
                with slots, _LOCKS[int(key[:2], 16) % len(_LOCKS)]:
                    if not target.exists():
                        _encode(source, target)
                        _trim(time.time())
            return _AudioFile(target, media_type="audio/mp4", headers={"Cache-Control": "private, no-store"})
        except BaseException:
            _release(target)
            raise
    except (OSError, subprocess.SubprocessError) as exc:
        raise HTTPException(503, "Couldn't prepare this song. Try again.") from exc


def rendition(source: Path, *, interactive: bool = False) -> FileResponse:
    """Called on a worker thread. Concurrent range probes share one encode."""
    return _serve(source, ".m4a", interactive=interactive)


def original_rendition(source: Path, *, interactive: bool = False, alac: bool = False) -> FileResponse:
    suffix = ".alac.mp4" if alac or source.suffix.lower() != ".opus" else ".original.mp4"
    return _serve(source, suffix, interactive=interactive)


# Packed AAC HLS. Each segment contains an exact number of 1024-sample
# frames, so both its start sample and 90 kHz transport timestamp are exact.
_SEGMENT = 192 * 1024 / 48000
_PREROLL = 24 * 1024 / 48000


@lru_cache(maxsize=512)
def _duration(source: Path, fingerprint: str) -> float:
    audio = mutagen.File(source)
    length = audio.info.length if audio else 0
    if not 0 < length <= 24 * 3600:
        raise ValueError("Invalid recording duration")
    return length


def stream(source: Path, number: int | None = None) -> Response:
    """Prepare just the requested interval, including for a seek into a cold song."""
    try:
        length = _duration(source, _cache_key(source))
        # Fold a short tail into the preceding segment instead of advertising
        # a fragment too short to contain a complete AAC frame.
        count = max(1, math.ceil((length - 0.75) / _SEGMENT))
        if number is None:
            lines = ["#EXTM3U", "#EXT-X-VERSION:3", "#EXT-X-TARGETDURATION:5",
                     "#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-MEDIA-SEQUENCE:0"]
            for index in range(count):
                seconds = _SEGMENT if index + 1 < count else length - index * _SEGMENT
                lines.extend([f"#EXTINF:{seconds:.6f},", f"{index}.aac"])
            lines.append("#EXT-X-ENDLIST")
            return Response("\n".join(lines) + "\n", media_type="application/vnd.apple.mpegurl",
                            headers={"Cache-Control": "private, no-store"})
        if not 0 <= number < count:
            raise HTTPException(404, "No such audio segment")
        start = number * _SEGMENT
        # Warm the decoder and AAC encoder before each cut. Discard the
        # preroll and the AAC priming frame to avoid gaps between segments.
        offset = start - _PREROLL if number else 0
        duration = (_SEGMENT if number + 1 < count else length - start) + (start - offset)
        drop = 25 if number else 1
        with _SEGMENT_ENCODERS:
            data = subprocess.run([
                "ffmpeg", "-nostdin", "-v", "error", "-threads", "1",
                "-ss", f"{offset:.6f}", "-t", f"{duration:.6f}", "-i", str(source),
                "-map", "0:a:0", "-ar", "48000", "-ac", "2", "-c:a", "aac",
                "-aac_coder", "fast", "-b:a", "192k", "-threads", "1",
                "-bsf:a", rf"noise=drop=lt(n\,{drop})", "-f", "adts", "pipe:1",
            ], check=True, timeout=10, capture_output=True).stdout
        if not data:
            raise OSError("Missing audio segment")
        # Packed audio carries its start timestamp in an ID3 private frame.
        tag = ID3()
        tag.add(PRIV(owner="com.apple.streaming.transportStreamTimestamp",
                     data=round(start * 90000).to_bytes(8, "big")))
        output = io.BytesIO()
        tag.save(output, padding=lambda _: 0)
        return Response(output.getvalue() + data, media_type="audio/aac",
                        headers={"Cache-Control": "private, no-store"})
    except (OSError, ValueError, mutagen.MutagenError, subprocess.SubprocessError) as exc:
        raise HTTPException(503, "Couldn't stream this song. Try again.") from exc
