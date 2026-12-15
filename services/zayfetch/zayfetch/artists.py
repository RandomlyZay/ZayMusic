"""YouTube Music artist pages opened by raw channel ID.

The overview is one public ``get_artist`` browse. The full page adds every
album and single/EP through ``get_artist_albums`` with each shelf's own
browseId and params. Lookups never use the connected account, so nothing
here can subscribe, save or expose account fields.
"""

from __future__ import annotations

import logging
import re
import threading
import time
from concurrent.futures import Future, ThreadPoolExecutor, wait
from dataclasses import dataclass, field
from typing import Any, Callable

from . import discovery
from .catalog_cache import CatalogCache
from .models import ArtistRelease, ArtistResponse, Candidate, catalog_thumbnails

log = logging.getLogger("zayfetch.artists")

ARTIST_ID = re.compile(r"UC[A-Za-z0-9_-]{22}")
_RELEASE_ID = re.compile(r"[A-Za-z0-9_-]+")
_SHELVES = ("albums", "singles")

OVERVIEW_TTL = 600.0
FULL_TTL = 1800.0
PARTIAL_TTL = 0.0  # a partial page is retried, never cached
SHELF_DEADLINE = 12.0
POPULAR_DEADLINE = 2.0
POPULAR_LIMIT = 50
MAX_ENTRIES = 64
MAX_WARMING = 4

ToCandidate = Callable[[dict], Candidate]


def valid_id(browse_id: str) -> bool:
    return isinstance(browse_id, str) and ARTIST_ID.fullmatch(browse_id) is not None


def _lookup(method: str, *args, **kwargs):
    """Public, account-free lookups on the calling worker's own client."""
    try:
        return discovery._public_search(method, *args, **kwargs)
    except Exception:
        # A broken pooled connection must not poison this worker's next call.
        discovery._catalog.client = None
        raise


@dataclass
class _Overview:
    page: ArtistResponse
    # kind -> (shelf browseId, params) for shelves with more pages.
    shelves: dict[str, tuple[str, str]] = field(default_factory=dict)
    playlist: str | None = None


_overviews = CatalogCache[_Overview](MAX_ENTRIES)
_fulls = CatalogCache[ArtistResponse](MAX_ENTRIES)
# Two warming artists can use four shelf workers. Leave a pair for a foreground
# open, and never let a slow optional playlist displace an album or single.
_shelf_pool = ThreadPoolExecutor(max_workers=6, thread_name_prefix="artist-shelf")
_songs_pool = ThreadPoolExecutor(max_workers=2, thread_name_prefix="artist-songs")
_warm_pool = ThreadPoolExecutor(max_workers=2, thread_name_prefix="artist-warm")
_warming: dict[str, Future] = {}
_warming_lock = threading.Lock()
_expanding: dict[tuple[str, ...], Future] = {}
_expanding_lock = threading.Lock()


def _release(row: Any, artist: str) -> ArtistRelease | None:
    if not isinstance(row, dict):
        return None
    key, title = row.get("browseId"), row.get("title")
    if not isinstance(key, str) or not _RELEASE_ID.fullmatch(key):
        return None
    if not isinstance(title, str) or not title.strip():
        return None
    year = str(row.get("year"))
    explicit = row.get("isExplicit")
    return ArtistRelease(
        browseId=key,
        title=title.strip(),
        artist=artist,
        releaseType=row.get("type") if isinstance(row.get("type"), str) else None,
        year=int(year) if year.isdecimal() and len(year) == 4 else None,
        explicit=explicit if isinstance(explicit, bool) else None,
        thumbnails=catalog_thumbnails(row),
    )


def _releases(rows: Any, artist: str) -> list[ArtistRelease]:
    out: dict[str, ArtistRelease] = {}
    for row in rows if isinstance(rows, list) else []:
        album = _release(row, artist)
        if album and album.browseId not in out:
            out[album.browseId] = album
    return list(out.values())


def _tracks(rows: Any, to_candidate: ToCandidate) -> list[Candidate]:
    out: dict[str, Candidate] = {}
    for row in rows if isinstance(rows, list) else []:
        if not isinstance(row, dict) or row.get("isAvailable") is False:
            continue
        key = row.get("videoId")
        if not isinstance(key, str) or not _RELEASE_ID.fullmatch(key) or key in out:
            continue
        try:
            song = to_candidate(row)
        except Exception:
            continue
        if song.title.strip():
            out[key] = song
            if len(out) == POPULAR_LIMIT:
                break
    return list(out.values())


def _shelf(info: dict, kind: str) -> dict:
    shelf = info.get(kind)
    return shelf if isinstance(shelf, dict) else {}


def _load_overview(browse_id: str, to_candidate: ToCandidate) -> _Overview:
    try:
        info = _lookup("get_artist", browse_id)
    except Exception:
        # One retry on a fresh client covers a stale pooled connection.
        info = _lookup("get_artist", browse_id)
    if not isinstance(info, dict):
        raise ValueError("Unavailable artist")
    name = info.get("name") if isinstance(info.get("name"), str) else ""
    listeners = info.get("monthlyListeners")
    shelves = {}
    for kind in _SHELVES:
        shelf = _shelf(info, kind)
        key, params = shelf.get("browseId"), shelf.get("params")
        if isinstance(key, str) and key and isinstance(params, str) and params:
            shelves[kind] = (key, params)
    playlist = _shelf(info, "songs").get("browseId")
    if not isinstance(playlist, str) or not _RELEASE_ID.fullmatch(playlist):
        playlist = None
    page = ArtistResponse(
        browseId=browse_id,
        name=name.strip(),
        thumbnails=catalog_thumbnails(info),
        monthlyListeners=listeners.strip() if isinstance(listeners, str) and listeners.strip() else None,
        candidates=_tracks(_shelf(info, "songs").get("results"), to_candidate),
        albums=_releases(_shelf(info, "albums").get("results"), name.strip()),
        singles=_releases(_shelf(info, "singles").get("results"), name.strip()),
        hasMore=bool(shelves or playlist),
    )
    return _Overview(page=page, shelves=shelves, playlist=playlist)


def _overview(browse_id: str, to_candidate: ToCandidate) -> tuple[_Overview, bool]:
    return _overviews.get(browse_id, lambda: _load_overview(browse_id, to_candidate),
                          lambda _: OVERVIEW_TTL)


def overview(browse_id: str, to_candidate: ToCandidate) -> ArtistResponse:
    """The initial artist page from a single browse. Never waits on expansions."""
    # A warm return visit takes just one app request and never shrinks the
    # visible shelves to the first few releases while a second request runs.
    ready = _fulls.peek(browse_id)
    if ready is not None:
        return ready.model_copy(deep=True)
    found, _ = _overview(browse_id, to_candidate)
    if found.page.hasMore:
        _warm(browse_id, to_candidate)
    return found.page.model_copy(deep=True)


def prefetch(browse_id: str, to_candidate: ToCandidate) -> None:
    """Prepare just the overview of an exact top artist hit, without delaying search."""
    if valid_id(browse_id) and _fulls.peek(browse_id) is None and _overviews.peek(browse_id) is None:
        _warm(browse_id, to_candidate, preview=True)


def _warm(browse_id: str, to_candidate: ToCandidate, *, preview: bool = False) -> None:
    with _warming_lock:
        if browse_id in _warming or len(_warming) >= MAX_WARMING:
            return
        job = _warming[browse_id] = _warm_pool.submit(_warm_page, browse_id, to_candidate, preview)

    def done(_: Future) -> None:
        with _warming_lock:
            _warming.pop(browse_id, None)

    job.add_done_callback(done)


def _warm_page(browse_id: str, to_candidate: ToCandidate, preview: bool) -> None:
    try:
        if preview:
            _overview(browse_id, to_candidate)
        else:
            full(browse_id, to_candidate)
    except Exception as exc:
        log.info("artist warm-up failed: %s", type(exc).__name__)


def _expand(method: str, *args: str) -> Future:
    """Reuse a slow in-flight browse even if its first caller has timed out."""
    key = (method, *args)
    pool, limit = (_songs_pool, POPULAR_LIMIT) if method == "get_playlist" else (_shelf_pool, None)
    with _expanding_lock:
        if (job := _expanding.get(key)) is not None and not job.done():
            return job
        job = _expanding[key] = pool.submit(_lookup, method, *args, limit=limit)

    def done(finished: Future) -> None:
        with _expanding_lock:
            if _expanding.get(key) is finished:
                del _expanding[key]

    job.add_done_callback(done)
    return job


def _load_full(browse_id: str, to_candidate: ToCandidate) -> ArtistResponse:
    base, _ = _overview(browse_id, to_candidate)
    page = base.page.model_copy(deep=True)
    start = time.monotonic()
    jobs = {kind: _expand("get_artist_albums", key, params)
            for kind, (key, params) in base.shelves.items()}
    songs = _expand("get_playlist", base.playlist) if base.playlist else None
    _, pending = wait(jobs.values(), timeout=SHELF_DEADLINE)
    for job in pending:
        job.cancel()  # Drop queued work. Running requests have a transport timeout.
    more = False
    for kind, job in jobs.items():
        initial: list[ArtistRelease] = getattr(page, kind)
        if job in pending or job.cancelled() or job.exception() is not None:
            more = True
            log.info("artist %s shelf unavailable: %s", kind,
                     "timeout" if job in pending or job.cancelled() else type(job.exception()).__name__)
            continue
        complete = _releases(job.result(), page.name)
        if not complete:
            # A shelf with a "more" link should contain releases. An empty
            # or malformed response must not replace a larger cached shelf.
            more = True
            continue
        seen = {album.browseId for album in complete}
        # Provider order first; keep any initial row the full list omitted.
        setattr(page, kind, complete + [album for album in initial if album.browseId not in seen])
    if songs is not None:
        # Album and single expansion has priority over optional extra tracks.
        # Keep the artist's visible top five in place and add durations from
        # the longer playlist. A slow playlist never fails the release list.
        try:
            playlist = songs.result(timeout=max(0, POPULAR_DEADLINE - (time.monotonic() - start)))
            tracks = _tracks(playlist.get("tracks"), to_candidate)
            ordered = {item.videoId: item for item in page.candidates}
            ordered.update((item.videoId, item) for item in tracks)
            page.candidates = list(ordered.values())[:POPULAR_LIMIT]
        except Exception as exc:
            songs.cancel()
            log.info("artist songs unavailable: %s", type(exc).__name__)
    page.hasMore = more
    return page


def full(browse_id: str, to_candidate: ToCandidate) -> ArtistResponse:
    """The overview plus every album and single/EP. A failed shelf keeps its
    initial rows and reports ``hasMore`` so the client can retry."""
    page, _ = _fulls.get(browse_id, lambda: _load_full(browse_id, to_candidate),
                         lambda value: PARTIAL_TTL if value.hasMore else FULL_TTL)
    return page.model_copy(deep=True)


def reset() -> None:
    """Forget cached pages (tests)."""
    _overviews.clear()
    _fulls.clear()
