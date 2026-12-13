"""Followed artists with no Navidrome tracks, seeded by the owner.

The private seed file (DATA_DIR/followed-artists.json) is an array of
{"id": "ytartist:<browseId>", "name": ..., "artworkUrl": ...}. These artists
merge into the library snapshot's artists exactly like saved Navidrome
artists, except their ids must never be sent to Navidrome.
"""
from __future__ import annotations

import json
import re
import threading

from fastapi import HTTPException

from . import store

LOCK = threading.RLock()
PREFIX = "ytartist:"
_BROWSE_ID = re.compile(r"[A-Za-z0-9_-]+")


def is_remote_id(value) -> bool:
    return (isinstance(value, str) and value.startswith(PREFIX)
            and bool(_BROWSE_ID.fullmatch(value[len(PREFIX):])))


def normalise(entry) -> dict | None:
    if not isinstance(entry, dict) or not is_remote_id(entry.get("id")):
        return None
    name = entry.get("name")
    if not isinstance(name, str) or not name.strip():
        return None
    artist = {"id": entry["id"], "name": name.strip()}
    if isinstance(entry.get("artworkUrl"), str) and entry["artworkUrl"]:
        artist["artworkUrl"] = entry["artworkUrl"]
    return artist


def _path():
    return store._data_dir() / "followed-artists.json"


def load() -> list[dict]:
    """Seeded follows, deduped by id. A missing or malformed seed is empty."""
    try:
        entries = json.loads(_path().read_text())
    except (OSError, ValueError):
        return []
    if not isinstance(entries, list):
        return []
    seen, artists = set(), []
    for entry in entries:
        artist = normalise(entry)
        if artist and artist["id"] not in seen:
            seen.add(artist["id"])
            artists.append(artist)
    return artists


def save(artists) -> list[dict]:
    kept, seen = [], set()
    for entry in artists:
        artist = normalise(entry)
        if artist and artist["id"] not in seen:
            seen.add(artist["id"])
            kept.append(artist)
    path = _path()
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(kept))
    tmp.replace(path)
    return kept


def merge(artists) -> list:
    """Snapshot artists plus any seeded follows not already present."""
    known = {a.get("id") for a in artists if isinstance(a, dict)}
    return [*artists, *[a for a in load() if a["id"] not in known]]


def follow(entry) -> list[dict]:
    artist = normalise(entry)
    if not artist:
        raise HTTPException(400, "Invalid followed artist.")
    with LOCK:
        rest = [a for a in load() if a["id"] != artist["id"]]
        return save([*rest, artist])


def unfollow(artist_id) -> list[dict]:
    if not is_remote_id(artist_id):
        raise HTTPException(400, "Choose a followed artist.")
    with LOCK:
        return save([a for a in load() if a["id"] != artist_id])
