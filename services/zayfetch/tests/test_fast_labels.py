"""The iPhone's fast label routes: confirm one save, preview memberships and
remove songs without transferring or rewriting an entire playlist."""

from copy import deepcopy

import pytest
from fastapi import HTTPException

from zayfetch import importer, label_index, labels, library


def label(key, songs, name=None, **extra):
    return dict(id=key, name=name or key, songCount=len(songs), songIds=list(songs), **extra)


class Navidrome:
    """An in-memory Subsonic account: labels in list order, saved albums."""

    def __init__(self):
        self.playlists = [label("p", ["a", "b"])]
        self.albums = []
        self.album_of = {}
        self.gets = []
        self.posts = []

    def get(self, endpoint, **params):
        self.gets.append((endpoint, dict(params)))
        if endpoint == "getPlaylists":
            return {"playlists": {"playlist": [
                {k: v for k, v in p.items() if k != "songIds"} for p in self.playlists]}}
        if endpoint == "getStarred2":
            return {"starred2": {"album": deepcopy(self.albums), "artist": []}}
        if endpoint == "getPlaylist":
            for playlist in self.playlists:
                if playlist["id"] == params["id"]:
                    return {"playlist": {"id": playlist["id"], "songCount": len(playlist["songIds"]),
                                         "entry": [{"id": song} for song in playlist["songIds"]]}}
            raise LookupError("playlist is gone")
        if endpoint == "getSong":
            return {"song": {"id": params["id"], "title": f"Track {params['id']}",
                             "artist": "Singer", "albumId": self.album_of.get(params["id"], "other")}}
        raise AssertionError(endpoint)

    def post(self, endpoint, data=None, **params):
        self.posts.append((endpoint, deepcopy(data)))
        if endpoint == "updatePlaylist":
            for playlist in self.playlists:
                if playlist["id"] == data["playlistId"]:
                    playlist["songIds"].extend(data.get("songIdToAdd") or [])
                    playlist["songCount"] = len(playlist["songIds"])
        return {}


@pytest.fixture
def music(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path / "data"))
    monkeypatch.delenv("NAVIDROME_INDEX", raising=False)
    navidrome = Navidrome()
    monkeypatch.setattr(importer, "_navidrome_get", navidrome.get)
    monkeypatch.setattr(importer, "_navidrome_post", navidrome.post)
    # A fast label edit must never page the whole catalog.
    monkeypatch.setattr(library, "all_songs", lambda: pytest.fail("read every song"))

    def resolve(song_id):
        path = tmp_path / f"{song_id}.opus"
        path.write_bytes(b"audio")
        return path

    return navidrome, resolve


# --- POST /library/label ----------------------------------------------------


def test_add_missing_dedupes_writes_under_the_lock_and_replays(music, monkeypatch):
    navidrome, _ = music
    navidrome.playlists = [label("p", ["a", "b"])]
    write = navidrome.post
    locked = []

    def post(endpoint, data=None, **params):
        locked.append(labels.LOCK._is_owned())
        return write(endpoint, data=data, **params)

    monkeypatch.setattr(importer, "_navidrome_post", post)
    command = {"op": "addMissing", "id": "p", "songIds": ["b", "x", "x"]}
    assert labels.add_missing(command) == {"added": 1}
    assert navidrome.posts == [("updatePlaylist", {"playlistId": "p", "songIdToAdd": ["x"]})]
    assert locked == [True]
    assert navidrome.playlists[0]["songIds"] == ["a", "b", "x"]
    # A lost reply is safe to replay: the second save adds nothing.
    assert labels.add_missing(command) == {"added": 0}
    assert len(navidrome.posts) == 1


@pytest.mark.parametrize("playlist", ["readonly", "source", "missing"])
def test_add_missing_refuses_a_label_it_cannot_edit(music, playlist):
    navidrome, _ = music
    navidrome.playlists = {
        "readonly": [label("p", ["a"], readonly=True)],
        "source": [label("p", ["a"], name="Listen (M)")],
        "missing": [],
    }[playlist]
    command = {"op": "addMissing", "id": "p", "songIds": ["b"]}
    for current in (command, {**command, "op": "remove"}):
        with pytest.raises(HTTPException) as error:
            labels.add_missing(current)
        assert error.value.status_code in (400, 409)
    assert navidrome.posts == []


@pytest.mark.parametrize("songIds", [[], "a", ["a", 3], ["a", ""]])
def test_add_missing_refuses_invalid_song_ids(music, songIds):
    navidrome, _ = music
    with pytest.raises(HTTPException) as error:
        labels.add_missing({"op": "addMissing", "id": "p", "songIds": songIds})
    assert error.value.status_code == 400
    assert navidrome.posts == []


# --- POST /library/label-membership ----------------------------------------


def test_membership_returns_matches_and_saved_albums_only(music):
    navidrome, _ = music
    navidrome.playlists = [label("p", ["a", "b"], owner="someone-else"),
                           label("live", ["a"], name="Listen (M)")]
    navidrome.albums = [{"id": "saved"}]
    assert labels.membership({"songIds": ["a", "z", "a", "a"]}) == {
        "playlists": [dict(id="p", name="p", songCount=2, contains=1, matchedIds=["a"])],
        "savedAlbumIds": ["saved"],
    }


def test_membership_uses_one_indexed_read_and_falls_back(music, monkeypatch):
    navidrome, _ = music
    navidrome.playlists = [label("p", ["a", "b"]), label("q", ["c"])]
    monkeypatch.setattr(label_index, "entries",
                        lambda rows: {"p": ["a"], "q": ["c"]})
    fast = labels.membership({"songIds": ["a", "c"]})
    assert [endpoint for endpoint, _ in navidrome.gets] == ["getPlaylists", "getStarred2"]
    navidrome.gets.clear()
    monkeypatch.setattr(label_index, "entries", lambda rows: None)
    assert labels.membership({"songIds": ["a", "c"]}) == fast
    # Without a trustworthy index the per-playlist reads are the fallback.
    assert [endpoint for endpoint, _ in navidrome.gets] == [
        "getPlaylists", "getPlaylist", "getPlaylist", "getStarred2"]
    for playlist in fast["playlists"]:
        assert playlist.get("owner") is None and "songIds" not in playlist


def test_membership_refuses_an_empty_choice(music):
    navidrome, _ = music
    with pytest.raises(HTTPException) as error:
        labels.membership({"songIds": []})
    assert error.value.status_code == 400
    assert navidrome.gets == []


# --- POST /library/detach: removeSongs -------------------------------------


def test_remove_songs_returns_every_duplicate_position_and_the_orphan(music):
    navidrome, resolve = music
    navidrome.playlists = [label("p", ["a", "b", "a"])]
    assert labels.detach({"op": "removeSongs", "id": "p", "songIds": ["a", "a"]},
                         resolve) == {"removed": [{"songId": "a", "index": 0},
                                                  {"songId": "a", "index": 2}],
                                      "removedIds": ["a"]}
    assert navidrome.posts == [("updatePlaylist", {"playlistId": "p", "songIndexToRemove": [0, 2]})]
    assert labels.excluded("p") == {"a"}
    assert [song["id"] for song in labels.recently_deleted()["songs"]] == ["a"]


def test_remove_songs_that_are_absent_is_a_no_op(music):
    navidrome, resolve = music
    navidrome.playlists = [label("p", ["a", "b"])]
    assert labels.detach({"op": "removeSongs", "id": "p", "songIds": ["z"]},
                         resolve) == {"removed": [], "removedIds": []}
    assert navidrome.posts == []


@pytest.mark.parametrize("home", ["album", "other-label", "listen-later"])
def test_remove_songs_is_protected_by_any_remaining_home(music, home):
    navidrome, resolve = music
    navidrome.playlists = [label("p", ["a", "b"])]
    if home == "album":
        navidrome.album_of["a"] = "saved"
        navidrome.albums = [{"id": "saved"}]
    elif home == "other-label":
        navidrome.playlists.append(label("q", ["a"]))
    else:
        navidrome.playlists.append(label("live", ["a"], name="Listen (M)"))
    assert labels.detach({"op": "removeSongs", "id": "p", "songIds": ["a"]},
                         resolve)["removedIds"] == []
    if home != "album":
        assert not any(endpoint in ("getStarred2", "getSong") for endpoint, _ in navidrome.gets)
    # The song still leaves this label, it just keeps its file.
    assert navidrome.posts == [("updatePlaylist", {"playlistId": "p", "songIndexToRemove": [0]})]
    assert labels.recently_deleted() == {"songs": []}


def test_remove_songs_rolls_back_retention_when_the_write_fails(music, monkeypatch):
    navidrome, resolve = music
    navidrome.playlists = [label("p", ["a"])]

    def fail(endpoint, data=None, **params):
        raise importer.ImportError_("Unavailable")

    monkeypatch.setattr(importer, "_navidrome_post", fail)
    with pytest.raises(importer.ImportError_):
        labels.detach({"op": "removeSongs", "id": "p", "songIds": ["a"]}, resolve)
    assert labels.recently_deleted() == {"songs": []}
    assert labels.excluded("p") == set()


def test_remove_songs_refuses_invalid_and_stale_ids(music, monkeypatch):
    navidrome, resolve = music
    navidrome.playlists = [label("p", ["a", "b"])]
    for songIds in ([], "a", ["a", 3], ["a", ""]):
        with pytest.raises(HTTPException) as error:
            labels.detach({"op": "removeSongs", "id": "p", "songIds": songIds}, resolve)
        assert error.value.status_code == 400
    # The legacy position path reads the catalog; keep it empty here.
    monkeypatch.setattr(library, "all_songs", lambda: [])
    for positions, expected in (([5], ["a"]), ([0], ["b"]), ([0, 0], ["a"])):
        with pytest.raises(HTTPException) as error:
            labels.detach({"op": "remove", "id": "p", "positions": positions,
                           "expected": expected}, resolve)
        assert error.value.status_code == 409
    assert navidrome.posts == []


@pytest.mark.parametrize("playlist", ["readonly", "source"])
def test_remove_songs_refuses_readonly_and_source_labels(music, playlist):
    navidrome, resolve = music
    navidrome.playlists = {
        "readonly": [label("p", ["a"], readonly=True)],
        "source": [label("p", ["a"], name="Listen (A)")],
    }[playlist]
    with pytest.raises(HTTPException) as error:
        labels.detach({"op": "removeSongs", "id": "p", "songIds": ["a"]}, resolve)
    assert error.value.status_code == 409
    assert navidrome.posts == []
