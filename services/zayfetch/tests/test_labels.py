from copy import deepcopy

import pytest
from fastapi import HTTPException

from zayfetch import labels, importer, library


@pytest.fixture
def music(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    song = dict(id="t", albumId="a", title="Recording", artist="Singer", starred="2026", path="track.opus")
    audio = tmp_path / song["path"]
    audio.write_bytes(b"original")
    state = dict(labels=[dict(id="p", name="Unsorted", songIds=["t"])], albums=[], scanned=False)
    monkeypatch.setattr(labels, "inventory", lambda **_: (deepcopy(state["labels"]), deepcopy(state["albums"]), []))
    monkeypatch.setattr(library, "all_songs", lambda: [song.copy()])
    monkeypatch.setattr(importer, "_navidrome_get", lambda *a, **kw: {"song":song.copy()})

    def post(endpoint, data):
        if endpoint == "deletePlaylist":
            state["labels"].clear()
        elif endpoint == "unstar":
            state["albums"].clear()
        elif "songIdToAdd" in data:
            state["labels"][0]["songIds"].extend(data["songIdToAdd"])
        else:
            state["labels"][0]["songIds"].clear()
    monkeypatch.setattr(importer, "_navidrome_post", post)
    return state, audio, lambda key: audio


def remove(resolve):
    return labels.detach(dict(op="remove",id="p",positions=[0],expected=["t"]), resolve)


def expire():
    with labels.database() as db:
        db.execute("UPDATE trash SET removed=removed-?", (labels.RETENTION+1,))


def test_label_journal_preserves_existing_rows_isolation_and_rollback(music):
    labels.remember("previous", single=True)
    with labels.database(keep_journal=True) as reader:
        with pytest.raises(RuntimeError):
            with labels.database() as writer:
                assert writer.execute("PRAGMA journal_mode").fetchone()[0] == "wal"
                assert writer.execute("PRAGMA synchronous").fetchone()[0] == 2
                writer.execute("DELETE FROM pending")
                assert reader.execute("SELECT job FROM pending").fetchone()[0] == "previous"
                raise RuntimeError("label write failed")
        labels.remember("new", liked=True)
        assert not reader.in_transaction
    with labels.database(keep_journal=True) as reopened:
        assert {r[0] for r in reopened.execute("SELECT job FROM pending")} == {"previous", "new"}
        assert reopened.execute("PRAGMA quick_check").fetchone()[0] == "ok"


def test_last_home_even_when_liked_and_manual_restore(music):
    state, audio, resolve = music
    assert remove(resolve)["removedIds"] == ["t"]
    assert labels.snapshot()["songs"] == []
    assert labels.snapshot()["removed"] == ["t"]
    assert labels.excluded("p") == {"t"}
    assert labels.recently_deleted()["songs"][0]["title"] == "Recording"
    labels.purge(resolve, lambda: pytest.fail("too early"))
    assert audio.exists()
    labels.restore("t")
    assert labels.snapshot()["removed"] == []
    assert len(labels.snapshot()["songs"]) == 1
    assert labels.recently_deleted() == {"songs":[]}


def test_album_protects_track_until_unsaved(music):
    state, audio, resolve = music
    state["albums"] = [{"id":"a"}]
    assert remove(resolve)["removedIds"] == []
    assert len(labels.snapshot()["songs"]) == 1
    assert labels.detach(dict(op="unsaveAlbum", id="a"),resolve)["removedIds"] == ["t"]


def test_other_label_and_order_survive(music):
    state, audio, resolve = music
    state["labels"].append(dict(id="q", songIds=["t","t"]))
    assert remove(resolve)["removedIds"] == []
    assert labels.snapshot()["labels"][1]["songIds"] == ["t","t"]


def test_no_retention_without_explicit_removal_or_on_stale_indices(music):
    state, audio, resolve = music
    state["labels"].clear()
    assert labels.snapshot()["removed"] == []
    with pytest.raises(HTTPException):
        remove(resolve)
    state["labels"] = [dict(id="p",songIds=["someone-else"])]
    with pytest.raises(HTTPException):
        remove(resolve)
    assert not labels.recently_deleted()["songs"]


@pytest.mark.parametrize("change",["replaced","refiled","same"])
def test_after_retention_verify_membership_and_original(music, change):
    state, audio, resolve = music
    remove(resolve)
    expire()
    if change == "replaced":
        audio.write_bytes(b"different audio")
    if change == "refiled":
        state["labels"][0]["songIds"].append("t")
    labels.purge(resolve, lambda: state.update(scanned=True))
    assert state["scanned"] == (change == "same")
    assert audio.exists() == (change != "same")
    if change == "same":
        assert labels.snapshot()["removed"] == ["t"]
        assert not labels.recently_deleted()["songs"]


def test_import_does_not_restore_removed_tracks(music, monkeypatch):
    state, _, resolve = music
    remove(resolve)
    monkeypatch.setattr(importer.store, "get_import", lambda _: {"playlistId":"p"})
    monkeypatch.setattr(importer.store, "list_import_items", lambda _: [
        {"status":"done", "songId":"t"}, {"status":"done", "songId":"new"}])
    monkeypatch.setattr(importer, "navidrome_playlist_song_ids", lambda _: [])
    monkeypatch.setattr(importer, "navidrome_replace_playlist_songs", lambda key, entries: state.update(new=entries))
    importer._sync_playlist("import", recreate=True)
    assert state["new"] == ["new"]


def test_server_error_rolls_back_retention(music, monkeypatch):
    def fail(*a, **kw):
        raise importer.ImportError_("Unavailable")
    monkeypatch.setattr(importer, "_navidrome_post", fail)
    with pytest.raises(importer.ImportError_):
        remove(music[2])
    assert not labels.recently_deleted()["songs"]
    assert not labels.excluded("p")


def test_indexed_path_never_uses_a_neighboring_track(tmp_path, monkeypatch):
    import sqlite3
    monkeypatch.setenv("NAVIDROME_INDEX", str(tmp_path / "index.db"))
    monkeypatch.setenv("MUSIC_DIR", str(tmp_path))
    with sqlite3.connect(tmp_path / "index.db") as db:
        db.execute("CREATE TABLE media_file(id,path,size,missing)")
        db.executemany("INSERT INTO media_file VALUES(?,?,1,0)", [
            ("absent","01 - Song.opus"), ("real","02 - Song.opus"), ("link","03 - Song.opus")])
    track = tmp_path / "02 - Song.opus"
    track.write_bytes(b"b")
    (tmp_path / "03 - Song.opus").symlink_to(track)
    assert labels.indexed_file("real") == track
    for item in ("absent", "link"):
        with pytest.raises(HTTPException):
            labels.indexed_file(item)


def test_legacy_sync_excludes_only_listen_sources_and_never_retires_audio(music):
    state, _, _ = music
    state["labels"][0]["name"] = "Listen (M)"
    state["labels"].append(dict(id="q", name="Listen (A)", songIds=["t"]))
    legacy = labels.snapshot(listen_later=False)
    assert legacy["songs"] == legacy["labels"] == legacy["removed"] == []
    assert labels.snapshot()["labels"] == []
    state["labels"].append(dict(id="r", name="Main", songIds=["t"]))
    assert len(labels.snapshot(listen_later=False)["songs"]) == 1
    state["labels"].pop()
    state["albums"] = [{"id":"a"}]
    assert len(labels.snapshot(listen_later=False)["songs"]) == 1


def test_existing_removal_expires_at_seven_days(music, monkeypatch):
    _, audio, resolve = music
    remove(resolve)
    with labels.database() as db:
        removed = db.execute("SELECT removed FROM trash WHERE song='t'").fetchone()[0]
    deadline = removed + 7 * 86400
    assert labels.recently_deleted()["songs"][0]["expires"] == deadline
    monkeypatch.setattr(labels.time, "time", lambda: deadline - 1)
    labels.purge(resolve, lambda: pytest.fail("too early"))
    assert audio.exists()
    monkeypatch.setattr(labels.time, "time", lambda: deadline)
    labels.purge(resolve, lambda: None)
    assert not audio.exists()
