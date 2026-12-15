"""Explicit YouTube Music song station seeded by one exact recording.

The station is only YTM's own watch-playlist radio for the resolved video:
no Last.fm, artist-top, yt-dlp or local reordering. A short or unavailable
station stays short/empty instead of falling back to another provider.
"""

from __future__ import annotations

import math
import re
from typing import Callable

from . import artists, importer, library, store, watch_queue
from .models import Candidate

SOURCE = "ytm-song-radio"
SEARCH_LIMIT = 5
MAX_PROVIDER_LIMIT = 50
SEARCH_DURATION_TOLERANCE = 5.0
_VIDEO_ID = re.compile(r"[A-Za-z0-9_-]{11}")
_CONTROL = re.compile(r"[\x00-\x1f\x7f]")
_OFFICIAL_AUDIO = re.compile(r"\s*[\[(]official audio[\])]\s*$", re.I)

ToCandidate = Callable[[dict], Candidate]


def _valid_video(value: object) -> bool:
    return isinstance(value, str) and _VIDEO_ID.fullmatch(value) is not None


def _recording_key(artist: object, title: object) -> tuple[str, str]:
    def norm(value: object) -> str:
        return re.sub(r"\s+", " ", str(value or "").casefold()).strip()

    return norm(artist), norm(title)


def _row_identity(row: dict) -> tuple[str, str] | None:
    title = row.get("title")
    if not isinstance(title, str) or not title.strip():
        return None
    artist = ""
    credits = row.get("artists")
    if isinstance(credits, list):
        for credit in credits:
            if (isinstance(credit, dict) and isinstance(credit.get("name"), str)
                    and credit["name"].strip()):
                artist = credit["name"]
                break
    if not artist:
        for field in ("artist", "channel"):
            value = row.get(field)
            if isinstance(value, str) and value.strip():
                artist = value
                break
    key = _recording_key(artist, title)
    return key if key[1] else None


def _canonical(text: object) -> str:
    return " ".join(re.findall(r"[^\W_]+", str(text or "").casefold()))


def _recording_name(text: object) -> str:
    return _canonical(_OFFICIAL_AUDIO.sub("", str(text or "")))


def _search_video_id(artist: object, title: object, duration: object,
                     to_candidate: ToCandidate) -> str:
    artist_text = artist.strip() if isinstance(artist, str) else ""
    title_text = title.strip() if isinstance(title, str) else ""
    if not artist_text or not title_text:
        return ""
    if _CONTROL.search(artist_text) or _CONTROL.search(title_text):
        return ""
    if len(artist_text) > 512 or len(title_text) > 512:
        return ""
    query = f"{artist_text} {title_text}".strip()
    try:
        rows = artists._lookup("search", query, filter="songs", limit=SEARCH_LIMIT)
    except Exception:
        return ""
    if not isinstance(rows, list):
        return ""

    try:
        wanted_duration = float(duration or 0)
    except (TypeError, ValueError):
        wanted_duration = 0.0
    use_duration = math.isfinite(wanted_duration) and wanted_duration > 0
    artist_name = _canonical(artist_text.removesuffix(" - Topic"))
    title_name = _recording_name(title_text)
    if not artist_name or not title_name:
        return ""

    matches: list[str] = []
    seen: set[str] = set()
    for row in artists._station_rows(rows):
        try:
            candidate = to_candidate(row)
        except Exception:
            continue
        if not _valid_video(candidate.videoId) or candidate.videoId in seen:
            continue
        channel_name = _canonical((candidate.channel or "").removesuffix(" - Topic"))
        if channel_name != artist_name:
            continue
        if _recording_name(candidate.title) != title_name:
            continue
        if use_duration:
            if not math.isfinite(candidate.durationSec) or candidate.durationSec <= 0:
                continue
            if abs(candidate.durationSec - wanted_duration) > SEARCH_DURATION_TOLERANCE:
                continue
        seen.add(candidate.videoId)
        matches.append(candidate.videoId)
        # Two distinct exact uploads are ambiguous: never guess a seed.
        if len(matches) > 1:
            return ""
    return matches[0] if matches else ""


def _resolve_video(video_id: object, song_id: object, artist: object, title: object,
                   duration: object, to_candidate: ToCandidate) -> str:
    if _valid_video(video_id):
        return str(video_id)
    local_id = song_id.strip() if isinstance(song_id, str) else ""
    if local_id and len(local_id) <= 256:
        for lookup in (store.video_for_song, importer.video_id_for_library_song):
            try:
                found = lookup(local_id)
            except Exception:
                found = None
            if _valid_video(found):
                return str(found)
    return _search_video_id(artist, title, duration, to_candidate)


def station(*, video_id: str = "", song_id: str = "", artist: str = "",
            title: str = "", duration_sec: float = 0, want: int = 30,
            exclude_library: bool = False, after: str = "",
            to_candidate: ToCandidate) -> list[Candidate]:
    """Ordered upcoming tracks for a song station, or [] without fallback."""
    want = max(1, min(int(want), 50))
    source_video = _resolve_video(video_id, song_id, artist, title, duration_sec,
                                  to_candidate)
    if not source_video:
        return []

    provider_limit = min(MAX_PROVIDER_LIMIT, want + 1)
    try:
        rows, cursor = watch_queue.page(source_video, after, provider_limit)
    except Exception:
        return []
    if not isinstance(rows, list):
        return []

    source_keys: set[tuple[str, str]] = set()
    if (isinstance(artist, str) and isinstance(title, str)
            and artist.strip() and title.strip()):
        source_keys.add(_recording_key(artist, title))
    for row in rows:
        if isinstance(row, dict) and row.get("videoId") == source_video:
            key = _row_identity(row)
            if key:
                source_keys.add(key)

    owned = library.known_recordings() if exclude_library else set()
    out: list[Candidate] = []
    seen_videos = {source_video, after}
    seen_recordings: set[tuple[str, str]] = set()
    for row in artists._station_rows(rows):
        try:
            candidate = to_candidate(row)
        except Exception:
            continue
        if not _valid_video(candidate.videoId) or candidate.videoId in seen_videos:
            continue
        if not isinstance(candidate.title, str) or not candidate.title.strip():
            continue
        if _CONTROL.search(candidate.title) or _CONTROL.search(candidate.channel or ""):
            continue
        key = _recording_key(candidate.channel, candidate.title)
        if not key[1] or key in source_keys or key in seen_recordings or key in owned:
            continue
        if len(out) == want:
            # A smaller client limit stopped inside this page. Resume from
            # its last track rather than skipping the rest of the page.
            cursor = ""
            break
        seen_videos.add(candidate.videoId)
        seen_recordings.add(key)
        out.append(candidate)
    if out:
        watch_queue.remember(source_video, out[-1].videoId, cursor)
    return out
