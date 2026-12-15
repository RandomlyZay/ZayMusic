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
import unicodedata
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
POPULAR_GRACE = 0.15
POPULAR_DEADLINE = 4.0
POPULAR_LIMIT = 50
MAX_ENTRIES = 64
MAX_WARMING = 4
STATION_LIMIT = 35
_CONTROL = re.compile(r"[\x00-\x1f\x7f]")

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
    radio_id: str | None = None


@dataclass
class _Expanded:
    """Release data is ready even if its accompanying playlist is still running."""
    page: ArtistResponse
    late_songs: Future[list[Candidate]] | None = None

    def read(self, timeout: float = 0) -> ArtistResponse:
        page = self.page.model_copy(deep=True)
        if self.late_songs is not None:
            try:
                tracks = self.late_songs.result(timeout=timeout)
                page.candidates = [track.model_copy(deep=True) for track in tracks]
            except TimeoutError:
                page.popularPending = True
        return page


_overviews = CatalogCache[_Overview](MAX_ENTRIES)
_fulls = CatalogCache[_Expanded](MAX_ENTRIES)
_stations = CatalogCache[str | None](MAX_ENTRIES)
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


def _station_rows(rows: Any) -> list[dict]:
    """Normalize watch-playlist rows to the shape the shared song parser reads."""
    out: list[dict] = []
    for row in rows if isinstance(rows, list) else []:
        if not isinstance(row, dict) or row.get("isAvailable") is False:
            continue
        key = row.get("videoId")
        title = row.get("title")
        if not isinstance(key, str) or len(key) != 11 or not _RELEASE_ID.fullmatch(key):
            continue
        if not isinstance(title, str) or not title.strip() or _CONTROL.search(title):
            continue
        item = dict(row)
        if not isinstance(item.get("thumbnails"), list) and isinstance(item.get("thumbnail"), list):
            item["thumbnails"] = item["thumbnail"]
        item["duration_seconds"] = item.get("duration_seconds") or item.get("duration") or item.get("length") or 0
        if isinstance(item.get("album"), str):
            item["album"] = {"name": item["album"]}
        out.append(item)
    return out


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
    radio = info.get("radioId")
    if not isinstance(radio, str) or not _RELEASE_ID.fullmatch(radio):
        radio = None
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
    return _Overview(page=page, shelves=shelves, playlist=playlist, radio_id=radio)


def _overview(browse_id: str, to_candidate: ToCandidate) -> tuple[_Overview, bool]:
    return _overviews.get(browse_id, lambda: _load_overview(browse_id, to_candidate),
                          lambda _: OVERVIEW_TTL)


def overview(browse_id: str, to_candidate: ToCandidate) -> ArtistResponse:
    """The initial artist page from a single browse. Never waits on expansions."""
    # A warm return visit takes just one app request and never shrinks the
    # visible shelves to the first few releases while a second request runs.
    ready = _fulls.peek(browse_id)
    if ready is not None:
        page = ready.read()
        page.hasMore = page.hasMore or page.popularPending
        return page
    found, _ = _overview(browse_id, to_candidate)
    if found.page.hasMore:
        _warm(browse_id, to_candidate)
    return found.page.model_copy(deep=True)


def _station_key(name: str) -> str:
    return unicodedata.normalize("NFC", name.strip().casefold())


def _station_for_name(name: str) -> str | None:
    """Navidrome IDs are local. Only trust a unique, exact artist match."""
    key = _station_key(name)

    def find() -> str | None:
        results = _lookup("search", name, filter="artists", limit=5)
        matches = {}
        for row in results if isinstance(results, list) else []:
            if (isinstance(row, dict) and valid_id(row.get("browseId"))
                    and isinstance(row.get("artist"), str) and _station_key(row["artist"]) == key):
                matches[row["browseId"]] = row.get("radioId")
        if len(matches) != 1:
            return None
        radio = next(iter(matches.values()))
        return radio if isinstance(radio, str) and _RELEASE_ID.fullmatch(radio) else None

    return _stations.get(key, find, lambda found: OVERVIEW_TTL if found else 0)[0]


def artist_radio(browse_id: str, to_candidate: ToCandidate, *, name: str = "") -> list[Candidate]:
    """Keep the station identity warm, but ask for a fresh mix on every refill."""
    if valid_id(browse_id):
        overview, _ = _overview(browse_id, to_candidate)
        radio = overview.radio_id
    elif not browse_id and name.strip() and len(name) <= 256 and not _CONTROL.search(name):
        radio = _station_for_name(name.strip())
    else:
        return []
    if not radio:
        return []
    data = _lookup("get_watch_playlist", playlistId=radio, limit=STATION_LIMIT)
    if not isinstance(data, dict):
        return []
    tracks = _tracks(_station_rows(data.get("tracks")), to_candidate)
    return [track for track in tracks if not _CONTROL.search(track.channel)]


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


def _popular(first: list[Candidate], job: Future, to_candidate: ToCandidate) -> list[Candidate]:
    """Keep the visible top songs in place and fill in the playlist's durations."""
    try:
        tracks = _tracks(job.result().get("tracks"), to_candidate)
    except Exception as exc:
        log.info("artist songs unavailable: %s", type(exc).__name__)
        return first
    ordered = {item.videoId: item for item in first}
    for item in tracks:
        if prior := ordered.get(item.videoId):
            item.channel = item.channel or prior.channel
            item.artistBrowseIds = item.artistBrowseIds or prior.artistBrowseIds
            item.album = item.album or prior.album
            item.thumbnails = item.thumbnails or prior.thumbnails
            item.durationSec = item.durationSec or prior.durationSec
            if item.explicit is None:
                item.explicit = prior.explicit
        ordered[item.videoId] = item
    return list(ordered.values())[:POPULAR_LIMIT]


def _load_full(browse_id: str, to_candidate: ToCandidate) -> _Expanded:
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
    page.hasMore = more
    if songs is None:
        return _Expanded(page)
    # Do not hold finished shelves for the whole playlist timeout. A late
    # job fills only this cache entry, so it cannot replace a newer page.
    wait([songs], timeout=max(0, min(POPULAR_GRACE, POPULAR_DEADLINE - (time.monotonic() - start))))
    if songs.done():
        page.candidates = _popular(page.candidates, songs, to_candidate)
        return _Expanded(page)
    if time.monotonic() - start >= POPULAR_DEADLINE and songs.cancel():
        return _Expanded(page)
    late: Future[list[Candidate]] = Future()
    songs.add_done_callback(lambda done: late.set_result(_popular(page.candidates, done, to_candidate)))
    return _Expanded(page, late)


def full(browse_id: str, to_candidate: ToCandidate, *, wait_for_songs: bool = False) -> ArtistResponse:
    """The overview plus every album and single/EP. A failed shelf keeps its
    initial rows and reports ``hasMore`` so the client can retry."""
    started = time.monotonic()
    entry, _ = _fulls.get(browse_id, lambda: _load_full(browse_id, to_candidate),
                         lambda value: PARTIAL_TTL if value.page.hasMore else FULL_TTL)
    # A repeat read can collect the same running playlist, without redoing
    # the artist or release browses. Waiting never applies to an overview.
    remaining = max(0, POPULAR_DEADLINE - (time.monotonic() - started))
    return entry.read(remaining if wait_for_songs else 0)


def reset() -> None:
    """Forget cached pages (tests)."""
    _overviews.clear()
    _fulls.clear()
    _stations.clear()
