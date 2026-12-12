"""AAC renditions for AVFoundation. Originals and library tags never change."""

from __future__ import annotations

import hashlib
import os
import subprocess
import tempfile
import threading
import time
from pathlib import Path

from fastapi import HTTPException
from fastapi.responses import FileResponse

# Cache only derived audio in the container's temporary filesystem. A cache hit
# always goes through a fresh authorized lookup of the original file first.
_CACHE = Path(tempfile.gettempdir()) / "zay-iphone-aac"
_MAX_BYTES = 2 * 1024**3
_MAX_AGE = 24 * 3600
_LOCKS = tuple(threading.Lock() for _ in range(64))
_ENCODERS = threading.BoundedSemaphore(2)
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
    """Called before the original's 30-day retention window expires."""
    key = _cache_key(source)
    with _LOCKS[int(key[:2], 16) % len(_LOCKS)], _CACHE_LOCK:
        (_CACHE / f"{key}.m4a").unlink(missing_ok=True)


def _trim(now: float) -> None:
    entries = []
    size = 0
    for path in _CACHE.glob("*.m4a"):
        stat = path.stat()
        size += stat.st_size
        if path not in _READERS:
            entries.append((stat.st_mtime, stat.st_size, path))
    for accessed, count, path in sorted(entries):
        if size <= _MAX_BYTES and accessed >= now - _MAX_AGE:
            break
        path.unlink(missing_ok=True)
        size -= count


def _cache_key(source: Path) -> str:
    stat = source.stat()
    fingerprint = (str(source), stat.st_ino, stat.st_size, stat.st_mtime_ns, stat.st_ctime_ns)
    return hashlib.sha256(repr(fingerprint).encode()).hexdigest()


def _encode(source: Path, target: Path) -> None:
    # No pictures, subtitles or metadata in the phone copy. Cover art and
    # tags come from the catalog and needn't be duplicated for every track.
    with _ENCODERS, tempfile.NamedTemporaryFile(dir=_CACHE, suffix=".partial") as partial:
        subprocess.run([
            "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
            "-threads", "1", "-i", str(source), "-map", "0:a:0",
            "-map_metadata", "-1", "-map_chapters", "-1", "-vn",
            "-c:a", "aac", "-profile:a", "aac_low", "-ac", "2", "-b:a", "192k",
            "-threads", "1", "-movflags", "+faststart", "-f", "ipod", partial.name,
        ], check=True, timeout=240, capture_output=True)
        if not os.fstat(partial.fileno()).st_size or _cache_key(source) != target.stem:
            raise OSError("Audio source changed")
        # Publish the complete rendition atomically. Removing the temporary
        # link on close leaves the cached file in place.
        with _CACHE_LOCK:
            os.link(partial.name, target)


def rendition(source: Path) -> FileResponse:
    """Called on a worker thread. Concurrent range probes share one encode."""
    try:
        _CACHE.mkdir(mode=0o700, exist_ok=True)
        key = _cache_key(source)
        target = _CACHE / f"{key}.m4a"
        with _LOCKS[int(key[:2], 16) % len(_LOCKS)]:
            with _CACHE_LOCK:
                _READERS[target] = _READERS.get(target, 0) + 1
            try:
                if not target.exists():
                    _encode(source, target)
                    with _CACHE_LOCK:
                        _trim(time.time())
                return _AudioFile(target, media_type="audio/mp4", headers={"Cache-Control": "private, no-store"})
            except BaseException:
                _release(target)
                raise
    except (OSError, subprocess.SubprocessError) as exc:
        raise HTTPException(503, "Couldn't prepare this song. Try again.") from exc
