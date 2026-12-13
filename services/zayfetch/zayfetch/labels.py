"""A label is a Navidrome playlist. Only an explicit detach can start retention.

Keep the original indexed during the undo window. A missing row in a sync,
an incomplete import or a failed scan must never schedule a file deletion.
"""
from __future__ import annotations

import hashlib
import json
import logging
import os
import httpx
import sqlite3
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path

from fastapi import HTTPException

from . import followed_artists, importer, iphone_audio, label_index, library, store, listen_later as later

log = logging.getLogger(__name__)
LOCK = threading.RLock()
RETENTION = 7 * 86400
_SCHEMA = """
CREATE TABLE IF NOT EXISTS trash (
    song TEXT PRIMARY KEY, title TEXT, artist TEXT, removed INTEGER, fingerprint TEXT,
    purged INTEGER DEFAULT 0
);
CREATE TABLE IF NOT EXISTS listen_later (song TEXT PRIMARY KEY, item TEXT);
CREATE TABLE IF NOT EXISTS listen_source (song TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS individual (song TEXT PRIMARY KEY);
CREATE TABLE IF NOT EXISTS pending (job TEXT PRIMARY KEY, single_save INTEGER, liked INTEGER);
CREATE TABLE IF NOT EXISTS excluded (label TEXT, song TEXT, PRIMARY KEY(label,song));
"""


@contextmanager
def database(*, keep_journal=False):
    root = store._data_dir()
    root.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(root / "labels.db", timeout=15)
    db.row_factory = sqlite3.Row
    try:
        if keep_journal:
            # The service keeps one idle connection, so a short-lived label
            # write doesn't have to checkpoint and recreate the WAL every tap.
            db.execute("PRAGMA journal_mode=WAL").fetchone()
        db.execute("PRAGMA synchronous=FULL")
        db.executescript(_SCHEMA)
        with db:
            yield db
    finally:
        db.close()


def _rows(body, key):
    values = body.get(key) or []
    return [values] if isinstance(values, dict) else values


def _label(row):
    value = importer._navidrome_get("getPlaylist", id=row["id"])["playlist"]
    songs = [s["id"] for s in _rows(value, "entry")]
    if value["id"] != row["id"] or len(songs) != int(row["songCount"]):
        raise HTTPException(409, "Labels changed. Refresh and retry.")
    return {**row, "songIds": songs}


def _playlists(*, indexed=False, target=None):
    playlists = importer._navidrome_get("getPlaylists")["playlists"]
    rows = _rows(playlists, "playlist")
    if target is not None:
        rows = [p for p in rows if p["id"] == target]
    # Only look up playlists Navidrome made visible to the current account.
    # Its API remains the fallback for a scan, unknown schema or smart list.
    if indexed and (entries := label_index.entries(rows)) is not None:
        return [{**row, "songIds": entries[row["id"]]} for row in rows]
    with ThreadPoolExecutor(max_workers=4) as pool:
        return list(pool.map(_label, rows))


def inventory(*, indexed=False):
    labels = _playlists(indexed=indexed)
    starred = importer._navidrome_get("getStarred2")["starred2"]
    return labels, _rows(starred, "album"), _rows(starred, "artist")


def _song_ids(command):
    ids = command.get("songIds")
    if not isinstance(ids, list) or not ids or not all(isinstance(key, str) and key for key in ids):
        raise HTTPException(400, "Choose songs.")
    return list(dict.fromkeys(ids))


def membership(command):
    """Return just the selected memberships. A slow picker never holds the write lock."""
    wanted = set(_song_ids(command))
    previews = command.get("previews", {})
    if not isinstance(previews, dict):
        raise HTTPException(400, "Invalid previews.")
    resolved, failed = {}, []
    for key, song in previews.items():
        if (key not in wanted or not key.startswith("yt:") or not isinstance(song, dict)
                or not all(isinstance(song.get(tag, ""), str) for tag in ("artist", "title"))):
            raise HTTPException(400, "Invalid preview.")
        job = store.label_job(key[3:], song.get("title", ""), song.get("artist", ""))
        if job is None:
            continue
        if job.status == "done":
            if linked := importer._job_song_id(job):
                resolved[key] = linked
                wanted.add(linked)
        elif job.status in ("failed", "cancelled") and job.stage != "retry_wait":
            failed.append(key)
    labels, albums, _ = inventory(indexed=True)
    result = []
    for label in _regular(labels):
        hits = wanted.intersection(label["songIds"])
        summary = {k: v for k, v in label.items() if k not in ("owner", "songIds")}
        result.append(dict(summary, contains=len(hits), matchedIds=sorted(hits)))
    answer = {"playlists": result, "savedAlbumIds": [a["id"] for a in albums]}
    if previews:
        answer.update(resolvedPreviews=resolved, failedPreviews=failed)
    return answer


def add_missing(command, jobs=()):
    """Check and append under the same lock, including a replay after a lost reply."""
    key = command.get("id")
    if command.get("op") != "addMissing" or not isinstance(key, str) or not key:
        raise HTTPException(400, "Choose a label.")
    ids = [] if jobs and command.get("songIds") == [] else _song_ids(command)
    with LOCK:
        rows = _regular(_playlists(indexed=True, target=key))
        if len(rows) != 1 or rows[0].get("readonly"):
            raise HTTPException(409, "Label is no longer editable.")
        if jobs:
            store.add_label_jobs(jobs)
        current = set(rows[0]["songIds"])
        missing = [song for song in ids if song not in current]
        if missing:
            attach({"endpoint": "updatePlaylist", "data": {"playlistId": key, "songIdToAdd": missing}})
        return {"added": len(missing), "queued": len(jobs)} if jobs else {"added": len(missing)}


def homes(labels, albums, songs):
    ids = {s for label in labels for s in label["songIds"]}
    saved = {a["id"] for a in albums}
    return ids | {s["id"] for s in songs if s.get("albumId") in saved}


def _regular(labels):
    return [p for p in labels if p.get("name") not in later.SOURCES]


def _listen_sources(db, labels):
    # Keep the original inbox order independently of visible labels. Include
    # legacy memberships during migration, even if only one label remains.
    sources = dict.fromkeys(row[0] for row in db.execute("SELECT song FROM listen_source ORDER BY rowid"))
    sources.update(dict.fromkeys(k for p in labels if p.get("name") in later.SOURCES for k in p["songIds"]))
    return sources.keys()


def set_listen_later(song, included):
    if (not isinstance(song, dict) or not isinstance(song.get("id"), str)
            or not song["id"] or type(included) is not bool):
        raise HTTPException(400, "Choose a song.")
    with LOCK:
        labels, albums, _ = inventory()
        songs = library.all_songs()
        saved = homes(_regular(labels), albums, songs)
        with database() as db:
            sources = _listen_sources(db, labels)
            active = saved | sources
            inbox = later.Inbox(sources, [s for s in songs if s["id"] in active], saved, store.song_videos())
            inbox.edit(db, song, included)
    return {"ok": True}


def snapshot(*, listen_later=True):
    # The paged catalog read can take much longer than a label edit. Get the
    # current homes afterwards so an edit during the read wins.
    songs = library.all_songs()
    with LOCK:
        labels, albums, artists = inventory(indexed=True)
        regular = _regular(labels)
        saved = homes(regular, albums, songs)
        with database() as db:
            sources = _listen_sources(db, labels)
            active = saved | sources
            # Undo by adding the original back to a label, or saving its album.
            removed = {r[0] for r in db.execute("SELECT song FROM trash")}
            db.executemany("DELETE FROM trash WHERE song=?", [(i,) for i in removed & active])
            singles = {r[0] for r in db.execute("SELECT song FROM individual")}
        removed -= active
        # Legacy clients download every row. Both clients see only real labels.
        if not listen_later:
            active = saved
        songs = [s for s in songs if s["id"] in active]
        labels = regular
        # Never send the server filesystem layout to the offline catalog.
        for song in songs:
            song.pop("path", None)
            if video := importer._video_id_from_comment(song.get("comment")):
                song["sourceVideoId"] = video
        for label in labels:
            label.pop("owner", None)
        data = dict(songs=songs, labels=labels, albums=albums, artists=artists,
                    removed=sorted(removed), singleIds=sorted(singles & active))
        # Followed artists without Navidrome tracks join the saved artists
        # before the revision hash, so a follow change re-syncs the snapshot.
        data["artists"] = followed_artists.merge(data["artists"])
        if listen_later:
            inbox = later.Inbox(sources, songs, saved, store.song_videos())
            with database() as db:
                data["listenLater"] = inbox.snapshot(db)
    # These only consume the completed snapshot. Let a waiting edit proceed.
    if history := library.listening_history(songs):
        data["listeningHistory"] = history
    data["revision"] = hashlib.sha256(json.dumps(data, sort_keys=True).encode()).hexdigest()
    return data


def excluded(label):
    with database() as db:
        return {r[0] for r in db.execute("SELECT song FROM excluded WHERE label=?", (label,))}


def remember(job, *, single=False, liked=False):
    if not single and not liked:
        return
    with database() as db:
        db.execute("""INSERT INTO pending VALUES(?,?,?) ON CONFLICT(job) DO UPDATE SET
                    single_save=max(single_save,excluded.single_save), liked=max(liked,excluded.liked)""",
                   (job, single, liked))


def resolve_pending():
    with database() as db:
        pending = db.execute("SELECT * FROM pending").fetchall()
    for row in pending:
        job = store.get_job(row["job"])
        if job is None or job.status != "done":
            continue
        song = importer._job_song_id(job)
        if not song:
            continue
        with LOCK, database() as db:
            if row["liked"]:
                # The label write must have actually landed before committing the heart.
                labels, albums, _ = inventory()
                track = importer._navidrome_get("getSong", id=song)["song"]
                if song not in homes(labels, albums, [track]):
                    continue
                importer._navidrome_post("star", id=song)
            if row["single_save"]:
                db.execute("INSERT OR IGNORE INTO individual VALUES(?)", (song,))
            db.execute("DELETE FROM pending WHERE job=?", (job.id,))


def indexed_file(song_id: str) -> Path:
    """Subsonic synthesizes a display path from tags. Only the media index
    knows the filename. A stale id must never fall back to a similar sibling.
    """
    uri = Path(os.environ["NAVIDROME_INDEX"]).resolve().as_uri() + "?mode=ro"
    db = sqlite3.connect(uri, uri=True, timeout=3)
    try:
        row = db.execute("SELECT path, size FROM media_file WHERE id=? AND missing=0", (song_id,)).fetchone()
        if not row or db.execute("SELECT count(*) FROM media_file WHERE path=? AND missing=0",
                                 (row[0],)).fetchone()[0] != 1:
            raise HTTPException(404, "Track unavailable. Refresh the library.")
    finally:
        db.close()
    root = Path(os.environ.get("MUSIC_DIR", "/music")).resolve()
    path = root / row[0]
    if (not path.is_relative_to(root) or path.resolve() != path or not path.is_file()
            or path.stat().st_size != row[1] or path.stat().st_nlink != 1):
        raise HTTPException(409, "Track is being updated. Retry shortly.")
    return path


def _fingerprint(path: Path):
    stat = path.stat()
    return json.dumps([str(path), stat.st_dev, stat.st_ino, stat.st_size, stat.st_mtime_ns])


def detach(command, resolve):
    """Verify the intended ids at their positions before touching the label."""
    with LOCK:
        key = command["id"]
        op = command["op"]
        selected = set(_song_ids(command)) if op == "removeSongs" else None
        if selected:
            # Another label or Listen Later already proves the song is safe.
            # Fetch the saved albums only for a possible last-home removal.
            labels, albums, songs = _playlists(indexed=True), [], []
        else:
            labels, albums, _ = inventory()
            songs = library.all_songs()
        if op == "unsaveAlbum":
            if not any(a["id"] == key for a in albums):
                raise HTTPException(409, "Album is no longer saved.")
            albums = [a for a in albums if a["id"] != key]
            leaving = {s["id"] for s in songs if s.get("albumId") == key}
            endpoint, params = "unstar", {"albumId": key}
        else:
            label = next((p for p in labels if p["id"] == key), None)
            if not label or label.get("readonly") or (selected and label.get("name") in later.SOURCES):
                raise HTTPException(409, "Label is no longer editable.")
            ids = label["songIds"]
            if op == "delete":
                labels.remove(label)
                leaving = set(ids)
                endpoint, params = "deletePlaylist", {"id": key}
            else:
                if selected:
                    positions = [i for i, song in enumerate(ids) if song in selected]
                    removed = [{"songId": ids[i], "index": i} for i in positions]
                    if not positions:
                        return {"removed": [], "removedIds": []}
                    expected = [ids[i] for i in positions]
                else:
                    positions, expected = command["positions"], command["expected"]
                if not positions or any(type(i) is not int or i < 0 or i >= len(ids) for i in positions) or (
                        [ids[i] for i in positions] != expected):
                    raise HTTPException(409, "Label changed. Refresh before removing songs.")
                leaving = set(expected)
                indexes = set(positions)
                label["songIds"] = [s for i, s in enumerate(ids) if i not in indexes]
                leaving.difference_update(label["songIds"])
                endpoint, params = "updatePlaylist", {"playlistId": key, "songIndexToRemove": sorted(indexes)}
        with database() as db:
            orphaned = leaving - homes(labels, albums, songs) - _listen_sources(db, labels)
        # A tap removes one song. Fetch metadata only for candidates that
        # have no remaining playlist or inbox membership to protect them.
        if selected and orphaned:
            albums = _rows(importer._navidrome_get("getStarred2")["starred2"], "album")
            for song_id in orphaned:
                track = importer._navidrome_get("getSong", id=song_id)["song"]
                if track.get("id") != song_id:
                    raise HTTPException(409, "Library is still updating. Retry shortly.")
                songs.append(track)
            orphaned -= homes([], albums, songs)
        by_id = {s["id"]: s for s in songs}
        now = int(time.time())
        records = []
        for song_id in orphaned:
            song = by_id.get(song_id)
            if not song:
                raise HTTPException(409, "Library is still updating. Retry shortly.")
            path = resolve(song_id)
            records.append((song_id, song["title"], song.get("artist", ""), now, _fingerprint(path)))
        with database() as db:
            if op != "unsaveAlbum":
                db.executemany("INSERT OR IGNORE INTO excluded VALUES (?,?)", [(key, s) for s in leaving])
            db.executemany("INSERT OR REPLACE INTO trash(song,title,artist,removed,fingerprint) VALUES (?,?,?,?,?)", records)
            importer._navidrome_post(endpoint, data=params)
        library._home_cache = None
        result = {"removedIds": sorted(orphaned)}
        if selected:
            result["removed"] = removed
        return result


def recently_deleted():
    with database() as db:
        return {"songs": [dict(row) for row in db.execute(
            "SELECT song AS id,title,artist,removed+? AS expires FROM trash WHERE purged=0 ORDER BY removed DESC",
            (RETENTION,))]}


def restore(song_id):
    with LOCK, database() as db:
        row = db.execute("SELECT * FROM trash WHERE song=? AND purged=0", (song_id,)).fetchone()
        if not row or row["removed"] + RETENTION <= time.time():
            raise HTTPException(409, "Song is no longer recoverable.")
        labels, albums, _ = inventory()
        song = importer._navidrome_get("getSong", id=song_id)["song"]
        if song_id not in homes(labels, albums, [song]):
            target = next((p for p in labels if p["name"] == "Unsorted" and not p.get("readonly")), None)
            if target:
                importer._navidrome_post("updatePlaylist", data={"playlistId":target["id"], "songIdToAdd":[song_id]})
            elif not importer.navidrome_create_playlist("Unsorted", [song_id]):
                raise HTTPException(502, "Could not restore song.")
        db.execute("DELETE FROM trash WHERE song=?", (song_id,))
        return {"ok": True}


def purge(resolve, rescan):
    """Verify each file and its current homes independently before expiry."""
    changed = False
    with LOCK, database() as db:
        due = db.execute("SELECT * FROM trash WHERE purged=0 AND removed<=?",
                         (int(time.time()) - RETENTION,)).fetchall()
        for row in due:
            try:
                key = row["song"]
                path = resolve(key)
                if _fingerprint(path) != row["fingerprint"]:
                    continue
                track = importer._navidrome_get("getSong", id=key)["song"]
                if track.get("id") != key:
                    continue
                labels, albums, _ = inventory()
                if key in homes(labels, albums, [track]) or key in _listen_sources(db, labels):
                    db.execute("DELETE FROM trash WHERE song=?", (key,))
                    continue
                iphone_audio.forget(path)
                if _fingerprint(resolve(key)) != row["fingerprint"]:
                    continue
                path.unlink()
                db.execute("UPDATE trash SET purged=1 WHERE song=?", (key,))
                db.execute("DELETE FROM individual WHERE song=?", (key,))
                db.commit()
                changed = True
            except (OSError, sqlite3.Error, HTTPException, importer.ImportError_, httpx.HTTPError, KeyError) as exc:
                log.warning("Deferred expiry of an unverified song (%s)", type(exc).__name__)
    if changed:
        rescan()


def attach(command):
    """Order saves and undo with detach, import reconciliation and final expiry."""
    endpoint = command.get("endpoint")
    data = command.get("data")
    if not isinstance(data, dict):
        raise HTTPException(400, "Invalid save")
    with LOCK:
        if endpoint == "star" and set(data) == {"albumId"}:
            return importer._navidrome_post("star", data=data)
        if endpoint == "updatePlaylist" and set(data) == {"playlistId", "songIdToAdd"}:
            songs = data["songIdToAdd"]
        elif endpoint == "createPlaylist" and set(data) in ({"name", "songId"}, {"playlistId", "songId"}):
            songs = data["songId"]
            if "playlistId" in data:
                before = importer.navidrome_playlist_song_ids(data["playlistId"])
                if before is None or not set(before).issubset(songs):
                    raise HTTPException(409, "Label changed. Refresh before moving songs.")
        else:
            raise HTTPException(400, "Invalid label edit")
        if not isinstance(songs, list) or not all(isinstance(s, str) and s for s in songs):
            raise HTTPException(400, "Invalid songs")
        response = importer._navidrome_post(endpoint, data=data)
        if songs:
            with database() as db:
                db.executemany("DELETE FROM trash WHERE song=?", [(s,) for s in songs])
        return response
