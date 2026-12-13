"""Current playlist track ids from the Navidrome index, without HTTP.

A playlist screen needs the exact order and membership its owner just saw. One
read-only snapshot answers all of them at once. Anything unclear returns None
so the caller can fall back to the API: a fast wrong order is worse than a
slower correct one.
"""

from __future__ import annotations

import logging
import os
import sqlite3
from pathlib import Path

log = logging.getLogger("zayfetch.label_index")

# Well inside SQLite's host-parameter limit, so the statement count stays tied
# to tables rather than to the number of playlists asked about.
_BATCH = 900


def _batches(values: list[str]):
    for start in range(0, len(values), _BATCH):
        yield values[start:start + _BATCH]


def _requested(summaries: list[dict]) -> dict[str, int] | None:
    """Playlist id -> track count, from summary rows already authorized.

    Anything surprising in the caller's rows is uncertainty, not a guess: a
    duplicate, a dynamic playlist or a count we cannot check returns None.
    """
    if not isinstance(summaries, list):
        return None
    expected: dict[str, int] = {}
    for summary in summaries:
        if not isinstance(summary, dict):
            return None
        key, count = summary.get("id"), summary.get("songCount")
        if (not isinstance(key, str) or not key or type(count) is not int or count < 0
                or key in expected or summary.get("rules")):
            return None
        expected[key] = count
    return expected


def _connect() -> sqlite3.Connection:
    path = os.environ.get("NAVIDROME_INDEX")
    if not path:
        raise LookupError("NAVIDROME_INDEX is not set")
    return sqlite3.connect(Path(path).resolve().as_uri() + "?mode=ro", uri=True,
                           timeout=0.05, isolation_level=None)


def _snapshot(db: sqlite3.Connection, expected: dict[str, int]) -> dict[str, list[str]] | None:
    counts: dict[str, int] = {}
    tracks: dict[str, list[str]] = {key: [] for key in expected}
    for batch in _batches(list(expected)):
        marks = ",".join("?" * len(batch))
        for key, count, rules in db.execute(
                f"SELECT id, song_count, rules FROM playlist WHERE id IN ({marks})", batch):
            if key in counts or rules:
                return None
            counts[key] = count
        for key, media, missing in db.execute(
                "SELECT t.playlist_id, t.media_file_id, m.missing FROM playlist_tracks t"
                " LEFT JOIN media_file m ON m.id = t.media_file_id"
                f" WHERE t.playlist_id IN ({marks}) ORDER BY t.playlist_id, t.id", batch):
            if key not in tracks or not isinstance(media, str) or not media:
                return None
            if type(missing) is not int or missing != 0:
                return None
            tracks[key].append(media)
    if set(counts) != set(expected):
        return None
    result: dict[str, list[str]] = {}
    for key, count in expected.items():
        ids = tracks[key]
        if counts[key] != count or len(ids) != count:
            return None
        result[key] = ids
    return result


def entries(summaries: list[dict]) -> dict[str, list[str]] | None:
    """Ordered, duplicate-preserving track ids for each playlist in the index.

    ``summaries`` are Navidrome getPlaylists rows for this account, each with an
    ``id`` and ``songCount``. The result holds those playlists only, in list
    order, and nothing else. None means the index cannot be trusted for this
    request: no index, an incompatible schema, a stale or dynamic playlist, a
    count that disagrees, or media that is gone.
    """
    expected = _requested(summaries)
    if expected is None:
        log.info("playlist index lookup skipped: summaries are unclear")
        return None
    if not expected:
        return {}
    db = None
    try:
        db = _connect()
        db.execute("BEGIN")  # one snapshot across every query below
        result = _snapshot(db, expected)
        db.execute("ROLLBACK")
    except (LookupError, OSError, sqlite3.Error) as exc:
        log.info("playlist index unavailable: %s", exc)
        return None
    finally:
        if db is not None:
            db.close()
    if result is None:
        log.info("playlist index does not match the summaries")
    return result
