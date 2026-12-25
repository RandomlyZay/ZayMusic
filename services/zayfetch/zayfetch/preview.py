"""Direct audio URLs for new-music playback.

Extraction is the slow part of playing a track that isn't in the library
(several seconds of YouTube round trips), so this module:

- caches each googlevideo URL for as long as YouTube says it is valid
  (its ``expire=`` parameter), not a fixed few minutes;
- shares one extraction between every caller asking for the same video
  (the player and a warm-up request racing each other cost one extraction);
- runs yt-dlp in-process with one long-lived ``YoutubeDL`` per worker
  thread, skipping interpreter start-up and reusing the player-JS cache,
  falling back to the CLI on unexpected errors;
- lets the client warm the next queue items in the background.
"""

from __future__ import annotations

import logging
import os
import re
import subprocess
import threading
import time
from collections import OrderedDict
from concurrent.futures import Future, ThreadPoolExecutor
from typing import Any

from . import downloader, preview_session

log = logging.getLogger("zayfetch.preview")

CACHE_MAX = 1024
# googlevideo URLs live ~6 h; without an expire hint assume a safe 5 h.
FALLBACK_TTL = 5 * 3600
# Stop serving a URL this long before YouTube's expiry so a long track
# never runs out mid-stream.
EXPIRY_MARGIN = 600
WARM_WORKERS = 2
# AVFoundation needs a directly seekable AAC stream. A WebM stream or
# manifest here gives a misleading successful response and silence on iPhone.
FORMAT = "bestaudio[ext=m4a][protocol=https]"

_cache: OrderedDict[str, tuple[float, str]] = OrderedDict()
_inflight: dict[str, Future[str]] = {}
# If the CDN refused an extracted URL, use ordinary full extraction once.
_rejected: OrderedDict[str, None] = OrderedDict()
# Keep the upload identity independent of the CDN URL, which can expire or
# be revoked midway through a play. Scope it to the exact requested track.
type Track = tuple[str, str, str, float | None]
_sources: OrderedDict[Track, tuple[float, str]] = OrderedDict()
_SOURCE_TTL = 24 * 3600
_lock = threading.Lock()
_warm_slots = threading.BoundedSemaphore(WARM_WORKERS)
_warm_pool = ThreadPoolExecutor(max_workers=WARM_WORKERS, thread_name_prefix="preview-warm")
_local = threading.local()
_plugin_lock = threading.Lock()


class Unavailable(Exception):
    """No playable audio URL could be extracted for the video."""


def url_ttl(url: str, now: float | None = None) -> float:
    """Seconds this URL can still be handed out (0 = don't cache)."""
    m = re.search(r"[?&/]expire[=/](\d+)", url)
    if not m:
        return FALLBACK_TTL
    remaining = int(m.group(1)) - (now if now is not None else time.time()) - EXPIRY_MARGIN
    return max(0.0, remaining)


def cached(video_id: str) -> str | None:
    with _lock:
        return _cached_locked(video_id)


def _cached_locked(video_id: str) -> str | None:
    hit = _cache.get(video_id)
    if not hit:
        return None
    if hit[0] <= time.monotonic():
        _cache.pop(video_id, None)
        return None
    _cache.move_to_end(video_id)
    return hit[1]


def _store(video_id: str, url: str) -> None:
    ttl = url_ttl(url)
    if ttl <= 0:
        return
    with _lock:
        _cache[video_id] = (time.monotonic() + ttl, url)
        _cache.move_to_end(video_id)
        while len(_cache) > CACHE_MAX:
            _cache.popitem(last=False)


def pinned_source(track: Track) -> str:
    with _lock:
        entry = _sources.get(track)
        if entry and entry[0] > time.monotonic():
            _sources.move_to_end(track)
            return entry[1]
        _sources.pop(track, None)
        return track[0]


def pin_source(track: Track, source: str) -> None:
    """Subsequent HEAD and byte ranges must stay in the same encoded file."""
    with _lock:
        if source == track[0]:
            _sources.pop(track, None)
        else:
            _sources[track] = (time.monotonic() + _SOURCE_TTL, source)
            _sources.move_to_end(track)
            while len(_sources) > CACHE_MAX:
                _sources.popitem(last=False)


def discard_url(url: str) -> None:
    """Forget a rejected CDN URL without losing the upload identity or racing a refresh."""
    with _lock:
        for key, (_, cached_url) in list(_cache.items()):
            if cached_url == url:
                del _cache[key]
                _rejected[key] = None
                while len(_rejected) > CACHE_MAX:
                    _rejected.popitem(last=False)


def _claim(video_id: str) -> tuple[Future[str], bool]:
    """The shared future for this video, and whether the caller must run it."""
    with _lock:
        hit = _cached_locked(video_id)
        if hit:
            done: Future[str] = Future()
            done.set_result(hit)
            return done, False
        pending = _inflight.get(video_id)
        if pending:
            return pending, False
        fut: Future[str] = Future()
        _inflight[video_id] = fut
        return fut, True


def _run(video_id: str, fut: Future[str]) -> None:
    started = time.monotonic()
    try:
        url = _extract(video_id)
        _store(video_id, url)
        fut.set_result(url)
        log.info("preview: extract_ms=%d", (time.monotonic() - started) * 1000)
    except BaseException as e:  # noqa: BLE001 — waiters must always be released
        log.info("preview extraction failed after %d ms (%s)",
                 (time.monotonic() - started) * 1000, type(e).__name__)
        fut.set_exception(e if isinstance(e, Exception) else Unavailable(str(e)))
    finally:
        with _lock:
            if _inflight.get(video_id) is fut:
                _inflight.pop(video_id, None)


def audio_url(video_id: str) -> str:
    """Playable googlevideo URL, raising ``Unavailable`` on failure.

    Blocks the calling thread; a concurrent request for the same video
    waits on the same extraction instead of starting another."""
    fut, owner = _claim(video_id)
    if owner:
        _run(video_id, fut)
    return fut.result()


def warm(video_ids: list[str], *, on_ready=None) -> int:
    """Start background extraction for videos not already cached/in flight."""
    def ready(done):
        if not done.cancelled() and done.exception() is None:
            on_ready(done.result())

    started = 0
    for vid in video_ids:
        # Never let speculative work reserve a track behind a queue. A tap
        # must be able to extract it immediately when both workers are busy.
        if not _warm_slots.acquire(blocking=False):
            break
        fut, owner = _claim(vid)
        if on_ready:
            fut.add_done_callback(ready)
        if not owner:
            _warm_slots.release()
            continue
        try:
            task = _warm_pool.submit(_run, vid, fut)
        except RuntimeError as exc:
            _warm_slots.release()
            with _lock:
                _inflight.pop(vid, None)
            fut.set_exception(exc)
            break
        task.add_done_callback(lambda _: _warm_slots.release())
        started += 1
    return started


def _extract(video_id: str) -> str:
    url = extract_once(video_id, with_cookies=True)
    if url is None:
        raise Unavailable("Audio is unavailable for this track")
    return url


def extract_once(video_id: str, *, with_cookies: bool) -> str | None:
    """One extraction attempt; in-process first, the CLI if that breaks."""
    try:
        return _extract_in_process(video_id, with_cookies=with_cookies)
    except _NoAudio:
        return None
    except Exception as e:  # noqa: BLE001 — any embedding problem falls back to the CLI
        log.warning("preview extraction unavailable (%s); using the CLI", type(e).__name__)
        return _extract_cli(video_id, with_cookies=with_cookies)


class _NoAudio(Exception):
    """yt-dlp ran fine but this video has no usable audio format."""


def _ydl_options(with_cookies: bool) -> dict[str, Any]:
    """In-process equivalent of ``downloader.ytdlp_cmd`` for URL extraction."""
    # The Music client exposes directly seekable AAC. Avoid fetching
    # manifests and a second player response on the first play.
    youtube = {"player_client": ["web_music"], "skip": ["dash", "hls", "translated_subs"]}
    opts: dict[str, Any] = {
        "quiet": True,
        "no_warnings": True,
        "noplaylist": True,
        "format": FORMAT,
        "skip_download": True,
        "socket_timeout": 8,
        "retries": 1,
        "extractor_retries": 1,
        "extractor_args": {"youtube": youtube},
    }
    cookies = downloader.cookies_file() if with_cookies else ""
    if cookies:
        opts["cookiefile"] = cookies
        if downloader.POT_PROVIDER_URL:
            opts["extractor_args"]["youtubepot-bgutilhttp"] = {"base_url": [downloader.POT_PROVIDER_URL]}
    try:
        import curl_cffi  # noqa: F401
        from yt_dlp.networking.impersonate import ImpersonateTarget

        opts["impersonate"] = ImpersonateTarget.from_str("chrome")
    except ImportError:
        pass
    return opts


def _ydl(with_cookies: bool, *, search: bool = False, fallback: bool = False):
    """This thread's YoutubeDL, rebuilt whenever the cookies file changes."""
    cookies = downloader.cookies_file() if with_cookies else ""
    try:
        stamp = os.stat(cookies).st_mtime_ns if cookies else 0
    except OSError:
        stamp = 0
    key = (with_cookies, cookies, stamp)
    slot = (with_cookies, search, fallback)
    instances = getattr(_local, "instances", None) or {}
    _local.instances = instances
    current = instances.get(slot)
    if current and current[0] == key:
        return current[1]
    # First initialization registers process-global format providers.
    options = _ydl_options(with_cookies)
    if search or fallback:
        clients = list(downloader.AUDIO_CLIENTS)
        options["extractor_args"]["youtube"] = {
            "player_client": clients if search else [c for c in clients if c != "web_music"]
        }
    if search:
        options.update(extract_flat=True, noplaylist=False, socket_timeout=4,
                       retries=0, extractor_retries=0)
    ydl = _new_ydl(options)
    if current:
        current[1].close()
    instances[slot] = (key, ydl)
    return ydl


def _new_ydl(options):
    import yt_dlp

    with _plugin_lock:
        ydl = yt_dlp.YoutubeDL(options)
    # yt-dlp initializes its cookie jar lazily. Materialize it before
    # suppressing write-back to the session manager's file.
    _ = ydl.cookiejar
    ydl.params["cookiefile"] = None
    return ydl


def search_videos(query: str, limit: int) -> list[dict]:
    """Reuse a flat-playlist extractor, isolated from full audio resolution."""
    ydl = _ydl(with_cookies=True, search=True)
    data = ydl.extract_info(f"ytsearch{limit}:{query}", download=False)
    return (data or {}).get("entries") or []


def _player():
    options = _ydl_options(True)
    if not options.get("cookiefile"):
        raise Unavailable("Music session changed")
    return _new_ydl(options)


def prepare_session(*, timeout=None):
    preview_session.prepare(_player, timeout=timeout)


def prepared_url(video_id: str) -> str | None:
    try:
        for _ in range(2):
            setup = preview_session.current()
            if not setup:
                # Join a concurrent boot or session refresh. A fresh process
                # needs a few seconds to initialize the player. Falling back
                # too early would start a second, full extraction in parallel.
                preview_session.prepare(_player, timeout=5)
                setup = preview_session.current()
                if not setup:
                    return None
            url = setup.resolve(video_id, _player)
            if preview_session.current() is setup:
                return url
    except Exception as exc:
        log.info("Retrying with regular preview extractor (%s)", type(exc).__name__)
    return None


def _extract_in_process(video_id: str, *, with_cookies: bool) -> str:
    from yt_dlp.utils import DownloadError as YtdlpDownloadError

    with _lock:
        retry = video_id in _rejected
        _rejected.pop(video_id, None)
    if with_cookies and not retry and (url := prepared_url(video_id)):
        return url
    for fallback in (False, True):
        ydl = _ydl(with_cookies, fallback=fallback)
        try:
            info = ydl.extract_info(f"https://www.youtube.com/watch?v={video_id}", download=False)
        except YtdlpDownloadError:
            continue
        url = (info or {}).get("url") or ""
        if url.startswith("https://"):
            return url
    raise _NoAudio("no direct audio URL")


def _extract_cli(video_id: str, *, with_cookies: bool) -> str | None:
    try:
        result = subprocess.run(
            downloader.ytdlp_cmd("--no-playlist", "--extractor-args",
                                 f"youtube:player_client={','.join(downloader.AUDIO_CLIENTS)}",
                                 "-f", FORMAT, "-g",
                                 f"https://www.youtube.com/watch?v={video_id}",
                                 with_cookies=with_cookies),
            capture_output=True, text=True, timeout=20,
        )
    except (OSError, subprocess.TimeoutExpired) as e:
        log.info("preview extraction failed for %s: %s", video_id, e)
        return None
    if result.returncode != 0 or not result.stdout.strip():
        return None
    url = result.stdout.strip().splitlines()[0]
    return url if url.startswith("https://") else None
