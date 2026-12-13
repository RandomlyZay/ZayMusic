"""A streaming inbox. Source playlists stay intact, even after dismissal."""
from __future__ import annotations

import json
import re
from collections import defaultdict
from urllib.parse import urlencode

from fastapi import HTTPException

SOURCES = {"Listen (M)", "Listen (A)"}


def _recording(song):
    return tuple(" ".join(str(song.get(k) or "").casefold().split()) for k in ("artist", "title"))


def _preview(song):
    video = song["id"][3:]
    if not re.fullmatch(r"[a-zA-Z0-9_-]{11}", video):
        raise HTTPException(400, "Invalid preview.")
    title, artist = song.get("title"), song.get("artist") or ""
    duration = song.get("duration") or 0
    if (not isinstance(title, str) or not title.strip() or not isinstance(artist, str)
            or not isinstance(duration, (int, float)) or not 0 <= duration <= 86400):
        raise HTTPException(400, "Invalid song.")
    # Preserve playback metadata, never an arbitrary playback URL from a client.
    query = urlencode(dict(title=title, artist=artist, duration=duration))
    row = dict(id=song["id"], title=title, artist=artist, duration=duration,
               previewUrl=f"/api/fetch/preview/{video}?{query}")
    for key in ("artworkUrl", "album"):
        if isinstance(song.get(key), str):
            row[key] = song[key]
    if isinstance(song.get("track"), int):
        row["track"] = song["track"]
    return row


class Inbox:
    def __init__(self, labels, songs, saved, videos):
        self.songs = {s["id"]: s for s in songs}
        self.sources = dict.fromkeys(i for p in labels if p.get("name") in SOURCES for i in p["songIds"])
        self.streams = (self.sources.keys() & self.songs.keys()) - saved
        self.videos = {"yt:" + video: key for video, key in videos.items() if key in self.songs}
        self.recordings = defaultdict(list)
        for song in songs:
            if song["id"] in saved:
                self.recordings[_recording(song)].append(song.get("duration") or 0)

    def saved_recording(self, song):
        key = _recording(song)
        duration = song.get("duration") or 0
        return all(key) and any(not duration or not length or abs(length - duration) <= 2
                                for length in self.recordings.get(key, ()))

    def edit(self, db, song, included):
        key = song["id"]
        if included:
            key = self.videos.get(key, key)
            if key in self.streams:
                row = {"id": key}
            elif key.startswith("yt:"):
                row = _preview(song)
            else:
                raise HTTPException(409, "Song already saved or unavailable.")
            if self.saved_recording(self.songs.get(key, row)):
                raise HTTPException(409, "Song already saved.")
            db.execute("INSERT OR REPLACE INTO listen_later VALUES (?,?)", (key, json.dumps(row)))
        elif key in self.sources:
            db.execute("INSERT OR REPLACE INTO listen_later VALUES (?,NULL)", (key,))
        else:
            db.execute("DELETE FROM listen_later WHERE song=?", (key,))

    def snapshot(self, db):
        # A NULL override remembers a dismissal even across app reinstalls.
        items = []
        seen = set()
        for key, raw in db.execute("SELECT song,item FROM listen_later ORDER BY rowid DESC").fetchall():
            seen.add(key)
            if not raw:
                continue
            row = json.loads(raw)
            linked = self.videos.get(key, key)
            filed = linked in self.songs and linked not in self.streams
            if filed or self.saved_recording(self.songs.get(linked, row)):
                self.edit(db, row, False)
            elif linked == key and (key in self.streams or key.startswith("yt:")):
                items.append(row)
        for key in self.sources:
            if key in seen or key not in self.songs:
                continue
            if key not in self.streams or self.saved_recording(self.songs[key]):
                # A later removal from the library must not requeue a decision.
                db.execute("INSERT OR IGNORE INTO listen_later VALUES (?,NULL)", (key,))
            else:
                items.append({"id": key})
        return dict(streamOnlyIds=sorted(self.streams), items=items, videos=self.videos)
