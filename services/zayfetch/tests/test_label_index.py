import sqlite3
from pathlib import Path

import pytest

from zayfetch import label_index

# The columns Navidrome actually has, including the ones this module must not
# read: owner scoping stays with the caller's authorized summaries.
SCHEMA = """
CREATE TABLE playlist(
    id varchar primary key, name varchar, song_count integer, rules varchar,
    updated_at datetime, owner_id varchar);
CREATE TABLE playlist_tracks(id integer primary key, playlist_id varchar, media_file_id varchar);
CREATE UNIQUE INDEX playlist_tracks_pos ON playlist_tracks(playlist_id, id);
CREATE TABLE media_file(id varchar primary key, path varchar, missing integer);
"""


def index(tmp_path, monkeypatch, playlists, *, counts=None, rules=None,
          missing=(), dangling=()):
    """A Navidrome-shaped index: playlist id -> media ids in list order."""
    path = tmp_path / "navidrome.db"
    db = sqlite3.connect(path)
    db.executescript(SCHEMA)
    for key, ids in playlists.items():
        db.execute("INSERT INTO playlist VALUES(?,?,?,?,?,?)",
                   (key, key, (counts or {}).get(key, len(ids)), (rules or {}).get(key),
                    "2026-12-13 10:00:00", "owner"))
        for media in ids:
            db.execute("INSERT OR IGNORE INTO media_file VALUES(?,?,?)",
                       (media, media, 1 if media in missing else 0))
            db.execute("INSERT INTO playlist_tracks(playlist_id, media_file_id) VALUES(?,?)",
                       (key, media))
    for key, media in dangling:
        db.execute("INSERT INTO playlist_tracks(playlist_id, media_file_id) VALUES(?,?)",
                   (key, media))
    db.commit()
    db.close()
    monkeypatch.setenv("NAVIDROME_INDEX", str(path))
    return path


def summaries(*rows):
    return [dict(id=key, songCount=count) for key, count in rows]


def counted(monkeypatch, path):
    """Record every statement the module sends to the index."""
    calls = []

    def connect():
        uri = Path(path).resolve().as_uri() + "?mode=ro"
        db = sqlite3.connect(uri, uri=True, timeout=3, isolation_level=None)
        db.set_trace_callback(calls.append)
        return db

    monkeypatch.setattr(label_index, "_connect", connect)
    return calls


def selects(calls):
    return [sql for sql in calls if sql.lstrip().upper().startswith("SELECT")]


def test_order_duplicates_and_empty_playlists(tmp_path, monkeypatch):
    index(tmp_path, monkeypatch, {"p1": ["a", "b", "a"], "p2": [], "p3": ["c"]})
    assert label_index.entries(summaries(("p1", 3), ("p2", 0), ("p3", 1))) == {
        "p1": ["a", "b", "a"], "p2": [], "p3": ["c"]}


@pytest.mark.parametrize("scene", ["stale_index_count", "stale_summary", "index_ahead"])
def test_count_disagreement_is_unavailable(tmp_path, monkeypatch, scene):
    rows, counts, summary = {
        "stale_index_count": (["a", "b"], {"p": 1}, 1),
        "stale_summary": (["a", "b"], None, 3),
        "index_ahead": (["a", "b"], {"p": 3}, 3),
    }[scene]
    index(tmp_path, monkeypatch, {"p": rows}, counts=counts)
    assert label_index.entries(summaries(("p", summary))) is None


@pytest.mark.parametrize("scene", ["missing", "absent_row"])
def test_unavailable_media_is_never_returned(tmp_path, monkeypatch, scene):
    if scene == "missing":
        index(tmp_path, monkeypatch, {"p": ["a", "b"]}, missing={"b"})
        rows = summaries(("p", 2))
    else:
        index(tmp_path, monkeypatch, {"p": ["a", "b"]}, counts={"p": 3},
              dangling=[("p", "ghost")])
        rows = summaries(("p", 3))
    assert label_index.entries(rows) is None


@pytest.mark.parametrize("where", ["index", "summary"])
def test_dynamic_playlists_are_unavailable(tmp_path, monkeypatch, where):
    rule = '{"all":[{"field":"loved","operator":"is","value":"true"}]}'
    index(tmp_path, monkeypatch, {"p": ["a"]}, rules={"p": rule} if where == "index" else None)
    row = dict(id="p", songCount=1)
    if where == "summary":
        row["rules"] = rule
    assert label_index.entries([row]) is None


def test_unknown_playlist_and_duplicate_summaries_are_unavailable(tmp_path, monkeypatch):
    index(tmp_path, monkeypatch, {"p": ["a"]})
    assert label_index.entries(summaries(("p", 1), ("gone", 0))) is None
    assert label_index.entries(summaries(("p", 1), ("p", 1))) is None


def test_unusable_index_is_unavailable(tmp_path, monkeypatch):
    monkeypatch.delenv("NAVIDROME_INDEX", raising=False)
    assert label_index.entries(summaries(("p", 0))) is None
    monkeypatch.setenv("NAVIDROME_INDEX", str(tmp_path / "absent.db"))
    assert label_index.entries(summaries(("p", 0))) is None
    path = tmp_path / "old.db"
    db = sqlite3.connect(path)
    db.executescript("CREATE TABLE playlist("
                     "id varchar primary key, name varchar, song_count integer, rules varchar);")
    db.commit()
    db.close()
    monkeypatch.setenv("NAVIDROME_INDEX", str(path))
    assert label_index.entries(summaries(("p", 0))) is None


def test_incompatible_media_schema_is_unavailable(tmp_path, monkeypatch):
    path = tmp_path / "old.db"
    db = sqlite3.connect(path)
    db.executescript(
        "CREATE TABLE playlist("
        "id varchar primary key, name varchar, song_count integer, rules varchar);"
        "CREATE TABLE playlist_tracks("
        "id integer primary key, playlist_id varchar, media_file_id varchar);"
        "CREATE TABLE media_file(id varchar primary key, path varchar);")
    db.commit()
    db.close()
    monkeypatch.setenv("NAVIDROME_INDEX", str(path))
    assert label_index.entries(summaries(("p", 0))) is None


@pytest.mark.parametrize("rows", [
    None, "p", [None], [{}], [dict(id="p")], [dict(id="p", songCount="1")],
    [dict(id="p", songCount=True)], [dict(id="p", songCount=-1)], [dict(id="", songCount=0)],
])
def test_unclear_summaries_are_unavailable(monkeypatch, rows):
    monkeypatch.delenv("NAVIDROME_INDEX", raising=False)
    assert label_index.entries(rows) is None


def test_no_playlists_needs_no_index(tmp_path, monkeypatch):
    monkeypatch.setenv("NAVIDROME_INDEX", str(tmp_path / "absent.db"))
    assert label_index.entries([]) == {}


def test_only_requested_playlists_are_returned(tmp_path, monkeypatch):
    index(tmp_path, monkeypatch, {"p": ["a"], "other-owner": ["b"]})
    assert label_index.entries(summaries(("p", 1))) == {"p": ["a"]}


def test_readonly_summaries_are_read_like_any_other(tmp_path, monkeypatch):
    index(tmp_path, monkeypatch, {"p": ["a"]})
    row = dict(id="p", songCount=1, readonly=True, name="Imported", rules=None)
    assert label_index.entries([row]) == {"p": ["a"]}


def test_index_is_read_in_one_untouched_snapshot(tmp_path, monkeypatch):
    path = index(tmp_path, monkeypatch, {"p": ["a"]})
    before, mtime = path.read_bytes(), path.stat().st_mtime_ns
    calls = counted(monkeypatch, path)
    assert label_index.entries(summaries(("p", 1))) == {"p": ["a"]}
    assert [sql for sql in calls if sql in ("BEGIN", "ROLLBACK")] == ["BEGIN", "ROLLBACK"]
    assert path.read_bytes() == before
    assert path.stat().st_mtime_ns == mtime
    assert not list(tmp_path.glob("navidrome.db-*"))


def test_each_call_returns_fresh_ids(tmp_path, monkeypatch):
    index(tmp_path, monkeypatch, {"p": ["a"]})
    first = label_index.entries(summaries(("p", 1)))
    first["p"].append("injected")
    assert label_index.entries(summaries(("p", 1))) == {"p": ["a"]}


def test_statement_count_does_not_follow_playlist_count(tmp_path, monkeypatch):
    playlists = {f"p{n}": [f"t{n}-{i}" for i in range(3)] for n in range(30)}
    path = index(tmp_path, monkeypatch, playlists)
    calls = counted(monkeypatch, path)
    assert label_index.entries(summaries(*((key, 3) for key in playlists))) == playlists
    assert len(selects(calls)) == 2
    assert [sql for sql in calls if sql in ("BEGIN", "ROLLBACK")] == ["BEGIN", "ROLLBACK"]


def test_playlists_past_one_batch_keep_the_same_snapshot(tmp_path, monkeypatch):
    playlists = {f"p{n}": [f"t{n}"] for n in range(label_index._BATCH + 1)}
    path = index(tmp_path, monkeypatch, playlists)
    calls = counted(monkeypatch, path)
    assert label_index.entries(summaries(*((key, 1) for key in playlists))) == playlists
    assert len(selects(calls)) == 4
    assert calls.count("BEGIN") == 1
