"""One-way YouTube Music → ZayMusic playlist import.

The connected YouTube Music account is already the acquisition path, so its
library playlists come straight from the same session (``ytmusicapi`` browser
auth built from the stored cookies). Importing mirrors one YTM playlist into a
Navidrome playlist:

- tracks already in the library are linked by metadata match,
- the rest are queued as acquisition jobs (Premium-first, like any download),
- a reconciler adds tracks to the playlist as downloads land, in YTM order.

One-way and additive by design: ZayMusic never writes back to YouTube Music,
and a sync only adds missing songs, respecting explicit label removals.
"""

from __future__ import annotations

import hashlib
import logging
import os
import re
import secrets
import sqlite3
import threading
from pathlib import Path
from datetime import datetime, timedelta, timezone

import httpx

from . import discovery, downloader, store
from .models import (
    FetchJob,
    ImportItem,
    ImportTrack,
    Overrides,
    PlaylistImport,
    Thumbnail,
    YouTubePlaylist,
)

log = logging.getLogger("zayfetch.importer")

_COOKIES_REQUIRED_MESSAGE = downloader.COOKIES_REQUIRED_MESSAGE
_BROWSER_UA = "ZayMusic/0.1 (+https://github.com/zaymusic)"


class ImportError_(RuntimeError):
    """Import could not be started/completed; message is user-facing."""


class _NotFound(ImportError_):
    """An explicit Subsonic missing-resource response, never a transport failure."""


# ---------------------------------------------------------------------------
# Navidrome (Subsonic) client
# ---------------------------------------------------------------------------


def _navidrome_config() -> tuple[str, str, str]:
    url = os.environ.get("NAVIDROME_URL", "http://navidrome:4533").rstrip("/")
    user = os.environ.get("NAVIDROME_USER", "admin")
    password = os.environ.get("NAVIDROME_PASS", "")
    return url, user, password


def _subsonic_params(**extra: str) -> dict[str, str]:
    url, user, password = _navidrome_config()
    del url
    salt = secrets.token_hex(16)
    params = {
        "u": user,
        "t": hashlib.md5((password + salt).encode()).hexdigest(),
        "s": salt,
        "v": "1.16.1",
        "c": "ZayFetch",
        "f": "json",
    }
    params.update(extra)
    return params


def _unwrap(response: httpx.Response) -> dict:
    response.raise_for_status()
    body = response.json().get("subsonic-response", {})
    if body.get("status") != "ok":
        error = body.get("error", {})
        failure = _NotFound if str(error.get("code")) == "70" else ImportError_
        raise failure(error.get("message") or "Navidrome request failed")
    return body


# Share connections across reads and writes. A tap often does both.
_navidrome = httpx.Client(timeout=20, headers={"User-Agent": _BROWSER_UA})


def _navidrome_get(endpoint: str, **params: str) -> dict:
    url, _, _ = _navidrome_config()
    return _unwrap(_navidrome.get(f"{url}/rest/{endpoint}", params=_subsonic_params(**params)))


def _navidrome_post(endpoint: str, data: dict | None = None, **params: str) -> dict:
    url, _, _ = _navidrome_config()
    return _unwrap(_navidrome.post(f"{url}/rest/{endpoint}", params=_subsonic_params(**params),
                                  data=data or {}, timeout=30))


def navidrome_search_songs(query: str, count: int = 20) -> list[dict]:
    body = _navidrome_get("search3", query=query, songCount=str(count),
                          artistCount="0", albumCount="0")
    songs = (body.get("searchResult3") or {}).get("song") or []
    if isinstance(songs, dict):
        songs = [songs]
    return [s for s in songs if isinstance(s, dict)]


def navidrome_create_playlist(name: str, song_ids: list[str], *, import_id: str = "") -> str | None:
    if import_id:
        # A lost POST response is ambiguous. A unique, temporary name lets
        # a retry recover that exact label without touching a namesake.
        name = f"ZayMusic import {import_id}"
        playlists = _navidrome_get("getPlaylists")["playlists"].get("playlist") or []
        if isinstance(playlists, dict):
            playlists = [playlists]
        matches = [p["id"] for p in playlists if p["name"] == name]
        if len(matches) > 1:
            raise ImportError_("Could not identify the imported label.")
        if matches:
            return matches[0]
    body = _navidrome_post("createPlaylist", data={"name": name, "songId": song_ids})
    return (body.get("playlist") or {}).get("id")


def navidrome_replace_playlist_songs(playlist_id: str, song_ids: list[str]) -> None:
    """Rewrite a playlist's songs in place; the playlist id is preserved."""
    _navidrome_post("createPlaylist", data={"playlistId": playlist_id, "songId": song_ids})


def navidrome_playlist_song_ids(playlist_id: str) -> list[str] | None:
    """Ordered song ids, or None when the playlist no longer exists."""
    try:
        body = _navidrome_get("getPlaylist", id=playlist_id)
    except _NotFound:
        return None
    playlist = body.get("playlist") or {}
    entries = playlist.get("entry") or []
    if isinstance(entries, dict):
        entries = [entries]
    ids = [e["id"] for e in entries if isinstance(e, dict) and e.get("id")]
    if (playlist.get("id") != playlist_id or len(ids) != len(entries)
            or str(playlist.get("songCount")) != str(len(ids))):
        # A partial read must never become the basis of a replace-all write.
        raise ImportError_("Label contents are incomplete. Try again.")
    provisional = re.fullmatch(r"ZayMusic import ([a-f0-9]{12})", playlist.get("name") or "")
    if provisional:
        record = store.get_import(provisional[1])
        if record and record["playlistId"] == playlist_id:
            _navidrome_post("updatePlaylist", data={"playlistId": playlist_id, "name": record["name"]})
    return ids


# ---------------------------------------------------------------------------
# YouTube Music library
# ---------------------------------------------------------------------------


def _thumbnail_list(raw: list | None) -> list[Thumbnail]:
    out: list[Thumbnail] = []
    for t in raw or []:
        if isinstance(t, dict) and t.get("url"):
            out.append(Thumbnail(url=t.get("url", ""), width=t.get("width", 0), height=t.get("height", 0)))
    return out


def _artist_name(track: dict) -> str:
    artists = track.get("artists") or []
    if artists and isinstance(artists[0], dict):
        return str(artists[0].get("name") or "")
    return str(track.get("artist") or "")


def _album_name(track: dict) -> str:
    album = track.get("album")
    if isinstance(album, dict):
        return str(album.get("name") or "")
    return str(album or "")


def list_library_playlists() -> list[YouTubePlaylist]:
    """The connected account's YT Music library playlists (newest first)."""
    if not (downloader.cookies_file() or discovery.oauth_connected()):
        raise ImportError_(_COOKIES_REQUIRED_MESSAGE)
    try:
        raw = discovery.ytmusic_call("get_library_playlists", limit=None) or []
    except Exception as exc:  # noqa: BLE001 - surface an actionable message
        log.warning("could not list YT Music playlists: %s", type(exc).__name__)
        raise ImportError_("Could not read your YouTube Music playlists. Reconnect the account in Settings.") from exc
    out: list[YouTubePlaylist] = []
    for p in raw:
        if not isinstance(p, dict):
            continue
        playlist_id = str(p.get("playlistId") or "")
        if not playlist_id:
            continue
        out.append(YouTubePlaylist(
            playlistId=playlist_id,
            title=str(p.get("title") or "Untitled playlist"),
            count=_to_int(p.get("count")),
            owned=p.get("owned") if isinstance(p.get("owned"), bool) else None,
            thumbnails=_thumbnail_list(p.get("thumbnails")),
        ))
    return out


def _to_int(value: object) -> int:
    """YTM reports counts as formatted strings ("1,160")."""
    if isinstance(value, (int, float)):
        return int(value)
    try:
        return int(str(value or "0").replace(",", "").strip())
    except ValueError:
        return 0


def get_playlist_tracks(playlist_id: str) -> tuple[str, list[ImportTrack]]:
    """Title + ordered tracks for one YT Music playlist."""
    if not (downloader.cookies_file() or discovery.oauth_connected()):
        raise ImportError_(_COOKIES_REQUIRED_MESSAGE)
    try:
        # ytmusicapi stops at 100 tracks by default; limit=None reads them all.
        info = discovery.ytmusic_call("get_playlist", playlist_id, limit=None) or {}
    except Exception as exc:  # noqa: BLE001
        log.warning("could not read YT Music playlist: %s", type(exc).__name__)
        raise ImportError_("Could not read that YouTube Music playlist.") from exc
    title = str(info.get("title") or "Imported from YouTube Music")
    tracks: list[ImportTrack] = []
    position = 0
    for t in info.get("tracks") or []:
        if not isinstance(t, dict):
            continue
        video_id = str(t.get("videoId") or "")
        if not video_id:
            continue
        duration = t.get("duration_seconds")
        if duration in (None, ""):
            duration = _parse_duration(t.get("duration"))
        tracks.append(ImportTrack(
            videoId=video_id,
            title=str(t.get("title") or "Unknown title"),
            artist=_artist_name(t),
            album=_album_name(t),
            durationSec=_to_float(duration),
            position=position,
            thumbnails=_thumbnail_list(t.get("thumbnails")),
        ))
        position += 1
    return title, tracks


def _parse_duration(value: object) -> float:
    if isinstance(value, (int, float)):
        return float(value)
    if isinstance(value, str) and value:
        try:
            parts = [int(x) for x in value.split(":")]
        except ValueError:
            return 0.0
        return float(sum(p * (60 ** (len(parts) - i - 1)) for i, p in enumerate(parts)))
    return 0.0


def _to_float(value: object) -> float:
    try:
        return float(value or 0)
    except (TypeError, ValueError):
        return 0.0


def _parse_time(value: object) -> datetime | None:
    if not value:
        return None
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00"))
    except ValueError:
        return None


# ---------------------------------------------------------------------------
# Matching library songs to YT Music tracks
# ---------------------------------------------------------------------------

_NON_ALNUM = re.compile(r"[^a-z0-9]+")


def _normalize(text: str) -> str:
    return _NON_ALNUM.sub(" ", (text or "").casefold()).strip()


def _video_id_from_comment(comment: object) -> str:
    """yt-dlp embeds the source URL in the comment tag; recover the video id."""
    m = re.search(r"(?:v=|youtu\.be/|shorts/)([A-Za-z0-9_-]{6,64})", str(comment or ""))
    return m.group(1) if m else ""


def video_id_for_library_song(song_id: str) -> str:
    """Exact source video for any downloaded library song, from its comment tag."""
    if not song_id:
        return ""
    try:
        song = _navidrome_get("getSong", id=str(song_id)).get("song") or {}
    except (ImportError_, httpx.HTTPError) as exc:
        log.info("getSong failed for %r: %s", song_id, exc)
        return ""
    return _video_id_from_comment(song.get("comment"))


def find_library_song(track: ImportTrack) -> str | None:
    """Navidrome song id for a track that is already in the library, if any.

    Matches on normalized title + artist, with duration as a sanity
    check, and accepts a candidate outright when its embedded source comment
    carries the same YouTube video id."""
    quark = " ".join(part for part in (track.artist, track.title) if part).strip()
    if not quark:
        return None
    try:
        candidates = navidrome_search_songs(quark, count=25)
    except (ImportError_, httpx.HTTPError) as exc:
        log.info("library search failed for %r: %s", quark, exc)
        return None
    if not candidates:
        return None

    identity = store.song_identity(track.title, track.artist)
    for song in candidates:
        song_id = song.get("id")
        if not song_id:
            continue
        if track.videoId and _video_id_from_comment(song.get("comment")) == track.videoId:
            return str(song_id)
        # Token-set fuzzy matching treats "Song" and "Song (Live)" as equal.
        # Only collapse actual identity matches, not alternate recordings.
        if not identity or identity != store.song_identity(song.get("title"), song.get("artist")):
            continue
        # A grossly different runtime is a different recording (live, remix,
        # sped-up upload), even when the title/artist match.
        try:
            got_duration = float(song.get("duration") or 0)
        except (TypeError, ValueError):
            got_duration = 0.0
        if track.durationSec and got_duration and abs(track.durationSec - got_duration) > 25:
            continue
        return str(song_id)
    return None


# ---------------------------------------------------------------------------
# Import lifecycle
# ---------------------------------------------------------------------------


def _now() -> str:
    return datetime.now(timezone.utc).isoformat()


def build_import_model(import_row: dict) -> PlaylistImport:
    items = [ImportItem(**item) for item in store.list_import_items(import_row["id"])]
    return PlaylistImport(
        id=import_row["id"],
        ytmPlaylistId=import_row["ytmPlaylistId"],
        name=import_row["name"],
        playlistId=import_row["playlistId"],
        createdAt=import_row["createdAt"],
        updatedAt=import_row["updatedAt"],
        total=len(items),
        done=sum(1 for i in items if i.status == "done"),
        pending=sum(1 for i in items if i.status in ("pending", "downloading")),
        failed=sum(1 for i in items if i.status == "failed"),
        items=items,
    )


def list_imports() -> list[PlaylistImport]:
    return [build_import_model(row) for row in store.list_imports()]


# Serialize only one source's import, pull, reconcile and removal. In
# particular, never hold the label/retention lock during network discovery.
_IMPORT_LOCKS = tuple(threading.RLock() for _ in range(128))


def _source_lock(source: str):
    return _IMPORT_LOCKS[hash(source) % len(_IMPORT_LOCKS)]


def _require_import(import_id: str) -> dict:
    row = store.get_import(import_id)
    if row is None:
        raise ImportError_("That import no longer exists")
    return row


def create_import(playlist_id: str) -> PlaylistImport:
    """Reserve the local row before any remote creation, including retries."""
    if not downloader.cookies_file() and not discovery.oauth_connected():
        raise ImportError_(_COOKIES_REQUIRED_MESSAGE)
    with _source_lock(playlist_id):
        title, tracks = get_playlist_tracks(playlist_id)
        existing = store.get_import_by_ytm(playlist_id)
        row = existing or store.create_import(ytm_playlist_id=playlist_id, name=title)
        _seed_items(row["id"], tracks)
        return _sync_import(row["id"], recreate=existing is not None)


def _seed_items(import_id: str, tracks: list[ImportTrack]) -> None:
    """An explicit pull also retries failed items."""
    store.seed_import_items(import_id, tracks)


def sync_import(import_id: str, *, recreate: bool = False) -> PlaylistImport:
    with _source_lock(_require_import(import_id)["ytmPlaylistId"]):
        return _sync_import(import_id, recreate=recreate)


def _sync_import(import_id: str, *, recreate: bool = False) -> PlaylistImport:
    """Do network lookups before the transaction. Running or unchanged
    downloads don't write SQLite or hold up other labels."""
    row = _require_import(import_id)
    updates, queued = {}, {}
    for item in build_import_model(row).items:
        if item.status in ("done", "skipped"):
            continue
        job = store.get_job(item.jobId) if item.jobId else None
        if item.status == "failed":
            if job is None or job.status in ("failed", "cancelled"):
                job = store.find_reusable_job(item.videoId, Overrides(title=item.title, artist=item.artist))
            if job is None:
                continue
        if job is not None and job.status in ("queued", "running"):
            if item.status != "downloading" or item.jobId != job.id:
                updates[item.videoId] = ("downloading", None, job.id, None)
            continue
        if job is not None and job.status in ("failed", "cancelled"):
            updates[item.videoId] = ("failed", None, job.id, job.error or "download failed")
            continue
        song_id = (_indexed_result(job) if job else None) or find_library_song(item)
        if song_id:
            updates[item.videoId] = ("done", song_id, job.id if job else None, None)
        elif job is None:
            queued[item.videoId] = Overrides(title=item.title or None, artist=item.artist or None,
                                              album=item.album or None)
        elif item.status != "downloading" or item.jobId != job.id:
            updates[item.videoId] = ("downloading", None, job.id, None)
    store.apply_import_updates(import_id, updates, queued)
    row = _require_import(import_id)
    if row["syncPending"] or not row["playlistId"] or recreate:
        from . import labels
        if not row["syncPending"]:
            store.update_import(import_id, sync_pending=True)
        try:
            with labels.LOCK:
                _sync_playlist(import_id, recreate=recreate)
        except (ImportError_, httpx.HTTPError, ValueError) as exc:
            log.info("Label sync deferred (%s)", type(exc).__name__)
        else:
            store.update_import(import_id, sync_pending=False)
    return build_import_model(_require_import(import_id))


def merge_missing(current: list[str], ordered: list[str]) -> list[str]:
    """``current`` plus every song of ``ordered`` it lacks, never removing any.

    A missing song lands right after the nearest earlier YTM song already in
    the playlist (or before the nearest later one), so imports fill in YTM
    order while songs added locally keep their place."""
    result = list(current)
    present = set(result)
    for idx, song_id in enumerate(ordered):
        if song_id in present:
            continue
        insert_at = None
        for prev in reversed(ordered[:idx]):
            if prev in present:
                insert_at = result.index(prev) + 1
                break
        if insert_at is None:
            for nxt in ordered[idx + 1:]:
                if nxt in present:
                    insert_at = result.index(nxt)
                    break
        result.insert(len(result) if insert_at is None else insert_at, song_id)
        present.add(song_id)
    return result


def _sync_playlist(import_id: str, *, recreate: bool = False) -> None:
    """Add resolved tracks the local playlist lacks. Never removes anything.

    A playlist deleted from the library is only recreated by an explicit pull
    (``recreate``); the background reconciler leaves it gone."""
    row = store.get_import(import_id)
    if row is None:
        return
    items = store.list_import_items(import_id)
    from . import labels
    playlist_id = row.get("playlistId")
    omitted = labels.excluded(playlist_id) if playlist_id else set()
    excluded_sources = store.import_exclusions(row["ytmPlaylistId"]) if row.get("ytmPlaylistId") else set()
    ordered = [str(i["songId"]) for i in items if i["status"] == "done"
               and i["songId"] and i["songId"] not in omitted and i.get("videoId") not in excluded_sources]

    current = navidrome_playlist_song_ids(playlist_id) if playlist_id else None
    if current is None:
        if playlist_id and not recreate:
            return
        store.preserve_import_exclusions(row, omitted)
        playlist_id = navidrome_create_playlist(row["name"], ordered, import_id=import_id)
        if not playlist_id:
            raise ImportError_("Could not confirm label creation.")
        # Keep the id before renaming so a lost rename response cannot cause
        # another create. The next read will retry only an unfinished rename.
        store.update_import(import_id, navidrome_playlist_id=playlist_id)
        current = navidrome_playlist_song_ids(playlist_id)
        if current is None:
            raise ImportError_("Created label is not available yet.")
    merged = merge_missing(current, ordered)
    if merged != current:
        navidrome_replace_playlist_songs(playlist_id, merged)


def reconcile_imports() -> None:
    """Advance every import whose downloads have landed. Never raises."""
    try:
        rows = store.list_imports()
    except Exception as exc:  # noqa: BLE001
        log.info("could not list imports: %s", exc)
        return
    for row in rows:
        try:
            model = build_import_model(row)
            if not row.get("syncPending") and row.get("playlistId") and not model.pending:
                continue
            lock = _source_lock(row["ytmPlaylistId"])
            if lock.acquire(blocking=False):
                try:
                    _sync_import(row["id"])
                finally:
                    lock.release()
        except Exception as exc:  # noqa: BLE001 - a bad import must not kill the loop
            log.info("reconcile failed for import %s: %s", row.get("id"), exc)


def pull_import(import_id: str) -> PlaylistImport:
    """Re-read the YTM playlist and add whatever the local copy is missing."""
    source = _require_import(import_id)["ytmPlaylistId"]
    with _source_lock(source):
        _require_import(import_id)
        _, tracks = get_playlist_tracks(source)
        _seed_items(import_id, tracks)
        return _sync_import(import_id, recreate=True)


def remove_import(import_id: str) -> None:
    """Retire a live label via the same verified path as an ordinary deletion."""
    from . import labels
    source = _require_import(import_id)["ytmPlaylistId"]
    with _source_lock(source), labels.LOCK:
        row = _require_import(import_id)
        label = row.get("playlistId")
        if label:
            # The iPhone may already have deleted this label via /library/detach.
            if navidrome_playlist_song_ids(label) is not None:
                labels.detach({"op": "delete", "id": label}, labels.indexed_file)
            store.preserve_import_exclusions(row, labels.excluded(label))
        store.delete_import(import_id)


# ---------------------------------------------------------------------------
# Job playlist targets (the "+" button on a song picks where it lands)
# ---------------------------------------------------------------------------

# A download finished but the song never showed up in the library within this
# window: give up on the playlist add, exactly like stale album saves.
JOB_TARGET_EXPIRY = timedelta(days=3)


def _indexed_result(job: FetchJob) -> str | None:
    """The downloaded path remains reliable when tagging changed the artist or title."""
    if not job.result:
        return None
    if job.result.songId:
        return job.result.songId
    index = os.environ.get("NAVIDROME_INDEX")
    if not index or not job.result.path:
        return None
    db = sqlite3.connect(Path(index).as_uri() + "?mode=ro", uri=True, timeout=3)
    try:
        found = db.execute("SELECT id FROM media_file WHERE path=? AND missing=0 LIMIT 2",
                           (job.result.path,)).fetchall()
        return found[0][0] if len(found) == 1 else None
    finally:
        db.close()


def _job_song_id(job: FetchJob) -> str | None:
    """Navidrome song id for a finished download: the recorded id, or a lookup."""
    if linked := _indexed_result(job):
        return linked
    overrides = job.overrides
    if not overrides or not overrides.title:
        return None
    track = ImportTrack(videoId=job.videoId, title=overrides.title, artist=overrides.artist or "")
    return find_library_song(track)


def _drop_target(row: dict) -> None:
    store.delete_job_target(row["jobId"], row["playlistId"])


def reconcile_job_targets() -> None:
    """Add finished downloads to the playlists chosen when they were saved.

    Pending targets wait for scans to index the song (or for a retry to
    succeed); targets whose playlist vanished, whose song is already there,
    or that go unresolved too long are dropped. Never raises."""
    try:
        targets = store.list_job_targets()
    except Exception as exc:  # noqa: BLE001
        log.info("could not list job playlist targets: %s", exc)
        return
    now = datetime.now(timezone.utc)
    from . import labels

    ready: dict[str, list[tuple[dict, str]]] = {}
    songs: dict[str, str | None] = {}
    for row in targets:
        job_id = row["jobId"]
        try:
            job = store.get_job(job_id)
            if job is None:
                _drop_target(row)
                continue
            if job.status in ("queued", "running"):
                continue
            created = _parse_time(row["createdAt"])
            if created and now - created > JOB_TARGET_EXPIRY:
                log.info("giving up on playlist target %s → %s", job_id, row["playlistId"])
                _drop_target(row)
                continue
            if job.status != "done":
                continue  # failed/cancelled: a retry can still complete this
            song_id = songs.get(job_id) if job_id in songs else None
            if song_id is None and job_id not in songs:
                song_id = _job_song_id(job)
                songs[job_id] = song_id
            if not song_id:
                continue
            ready.setdefault(row["playlistId"], []).append((row, song_id))
        except (ImportError_, httpx.HTTPError) as exc:
            log.info("playlist target %s → %s not applied yet: %s", job_id, row["playlistId"], exc)
        except Exception as exc:  # noqa: BLE001 - one bad target must not stop the rest
            log.info("reconcile failed for job target %s → %s: %s", job_id, row["playlistId"], exc)

    # Use one read and one append per label. Serialize the check and append
    # with interactive edits so a simultaneous save cannot add a duplicate.
    for playlist_id, group in ready.items():
        try:
            with labels.LOCK:
                current = navidrome_playlist_song_ids(playlist_id)
                if current is not None:
                    existing = set(current)
                    missing = list(dict.fromkeys(song for _, song in group if song not in existing))
                    if missing:
                        _navidrome_post("updatePlaylist", data={"playlistId": playlist_id, "songIdToAdd": missing})
                for row, _ in group:
                    _drop_target(row)
        except Exception as exc:  # one failed label must not hold up the others
            log.info("Could not file completed tracks (%s)", type(exc).__name__)
