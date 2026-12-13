"""Listen Later is a streaming inbox: it never homes a song, trashes audio or edits a source."""
from copy import deepcopy

import pytest
from fastapi import HTTPException

from zayfetch import labels, importer, library, store


@pytest.fixture
def music(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    song = dict(id="t", albumId="a", title="Recording", artist="Singer", duration=203, path="track.opus")
    audio = tmp_path / song["path"]
    audio.write_bytes(b"original")
    state = dict(
        labels=[dict(id="p", name="Main", songIds=[]),
                dict(id="m", name="Listen (M)", songIds=[]),
                dict(id="a", name="Listen (A)", songIds=[])],
        albums=[],
        songs=[song],
        posts=[],
    )
    monkeypatch.setattr(labels, "inventory",
                        lambda **_: (deepcopy(state["labels"]), deepcopy(state["albums"]), []))
    monkeypatch.setattr(library, "all_songs", lambda: deepcopy(state["songs"]))
    monkeypatch.setattr(importer, "_navidrome_get",
                        lambda endpoint, **params: {"song": deepcopy(next(
                            s for s in state["songs"] if endpoint == "getSong" and s["id"] == params["id"]))})
    monkeypatch.setattr(importer, "_navidrome_post",
                        lambda endpoint, **kw: state["posts"].append(endpoint))
    monkeypatch.setattr(store, "song_videos", lambda: {})
    return state, audio


def label(state, name):
    return next(p for p in state["labels"] if p["name"] == name)


def preview(**overrides):
    row = dict(id="yt:abcdefghijk", artist="Singer", title="Song", duration=203,
               candidate={"videoId": "abcdefghijk"})
    row.update(overrides)
    return row


def test_stream_only_songs_stay_in_the_snapshot_but_are_flagged(music):
    state, _ = music
    label(state, "Listen (M)")["songIds"] = ["t"]
    label(state, "Listen (A)")["songIds"] = ["t"]
    data = labels.snapshot()
    assert data["listenLater"]["streamOnlyIds"] == ["t"]
    assert data["listenLater"]["items"] == [{"id": "t"}]
    assert [s["id"] for s in data["songs"]] == ["t"]
    assert {p["id"]: p["songIds"] for p in data["labels"]} == {"p": []}


def test_two_streams_are_seeded_once_in_source_order(music):
    state, _ = music
    state["songs"].append(dict(id="u", albumId="b", title="Second", artist="Other", path="second.opus"))
    label(state, "Listen (M)")["songIds"] = ["u"]
    label(state, "Listen (A)")["songIds"] = ["t"]
    data = labels.snapshot()
    assert data["listenLater"]["streamOnlyIds"] == ["t", "u"]
    assert [row["id"] for row in data["listenLater"]["items"]] == ["u", "t"]


@pytest.mark.parametrize("home", ["playlist", "album"])
def test_a_real_home_always_wins_over_a_listen_source(music, home):
    state, _ = music
    label(state, "Listen (M)")["songIds"] = ["t"]
    if home == "playlist":
        label(state, "Main")["songIds"] = ["t"]
    else:
        state["albums"] = [{"id": "a"}]
    data = labels.snapshot()
    assert data["listenLater"]["streamOnlyIds"] == []
    assert data["listenLater"]["items"] == []
    assert label(state, "Listen (M)")["songIds"] == ["t"]
    assert [s["id"] for s in data["songs"]] == ["t"]


def test_dismiss_and_readd_never_starts_retention(music):
    state, audio = music
    label(state, "Listen (M)")["songIds"] = ["t"]
    labels.set_listen_later(state["songs"][0], False)
    assert labels.snapshot()["listenLater"]["items"] == []
    assert labels.snapshot()["listenLater"]["items"] == []
    assert labels.snapshot()["listenLater"]["streamOnlyIds"] == ["t"]
    labels.set_listen_later(state["songs"][0], True)
    assert labels.snapshot()["listenLater"]["items"] == [{"id": "t"}]
    assert labels.recently_deleted()["songs"] == []
    assert labels.excluded("m") == set()
    assert labels.excluded("p") == set()
    assert audio.read_bytes() == b"original"
    assert state["posts"] == []


@pytest.mark.parametrize("home", ["playlist", "album"])
def test_adding_a_saved_song_is_rejected(music, home):
    state, _ = music
    if home == "playlist":
        label(state, "Main")["songIds"] = ["t"]
    else:
        state["albums"] = [{"id": "a"}]
    with pytest.raises(HTTPException):
        labels.set_listen_later(state["songs"][0], True)
    assert labels.snapshot()["listenLater"]["items"] == []
    assert state["posts"] == []


def test_promoting_a_stream_to_a_playlist_drops_its_item(music):
    state, _ = music
    label(state, "Listen (M)")["songIds"] = ["t"]
    assert labels.snapshot()["listenLater"]["items"] == [{"id": "t"}]
    label(state, "Main")["songIds"] = ["t"]
    data = labels.snapshot()
    assert data["listenLater"]["streamOnlyIds"] == []
    assert data["listenLater"]["items"] == []


def test_preview_persists_until_dismissed(music):
    labels.set_listen_later(preview(), True)
    rows = labels.snapshot()["listenLater"]["items"]
    assert [row["id"] for row in rows] == ["yt:abcdefghijk"]
    assert (rows[0]["title"], rows[0]["artist"], rows[0]["duration"]) == ("Song", "Singer", 203)
    assert rows[0]["previewUrl"].startswith("/api/fetch/preview/abcdefghijk")
    assert labels.snapshot()["listenLater"]["items"] == rows
    labels.set_listen_later(preview(), False)
    assert labels.snapshot()["listenLater"]["items"] == []
    assert labels.snapshot()["listenLater"]["items"] == []
    labels.set_listen_later(preview(), True)
    assert [row["id"] for row in labels.snapshot()["listenLater"]["items"]] == ["yt:abcdefghijk"]


def test_preview_rejected_when_a_matching_recording_is_saved(music):
    state, _ = music
    state["songs"][0]["title"] = "Song"
    label(state, "Main")["songIds"] = ["t"]
    with pytest.raises(HTTPException):
        labels.set_listen_later(preview(id="yt:zzzzzzzzzzz", candidate={"videoId": "zzzzzzzzzzz"}), True)
    labels.set_listen_later(preview(id="yt:zzzzzzzzzzz", duration=260, candidate={"videoId": "zzzzzzzzzzz"}), True)
    assert [row["id"] for row in labels.snapshot()["listenLater"]["items"]] == ["yt:zzzzzzzzzzz"]


def test_preview_drops_from_the_inbox_once_its_recording_is_saved(music):
    state, _ = music
    labels.set_listen_later(preview(), True)
    assert len(labels.snapshot()["listenLater"]["items"]) == 1
    state["songs"].append(dict(id="n", albumId="a", title="Song", artist="Singer", duration=203))
    label(state, "Main")["songIds"] = ["n"]
    assert labels.snapshot()["listenLater"]["items"] == []
    assert labels.snapshot()["listenLater"]["items"] == []


def test_exact_video_link_survives_tag_edits(music, monkeypatch):
    state, _ = music
    labels.set_listen_later(preview(), True)
    monkeypatch.setattr(store, "song_videos", lambda: {"abcdefghijk": "t"})
    label(state, "Main")["songIds"] = ["t"]
    assert labels.snapshot()["listenLater"]["items"] == []
    with pytest.raises(HTTPException):
        labels.set_listen_later(preview(), True)
    label(state, "Main")["songIds"] = []
    assert labels.snapshot()["listenLater"]["items"] == []


def test_retiring_both_source_playlists_keeps_order_and_dismissals(music):
    state, _ = music
    state["songs"].extend(dict(id=k, title=k, artist="Artist") for k in ("u", "v"))
    label(state, "Listen (A)")["songIds"] = ["u", "v"]
    label(state, "Listen (M)")["songIds"] = ["t", "u"]
    labels.set_listen_later({"id": "v"}, False)
    before = labels.snapshot()
    with labels.database() as db:
        db.executemany("INSERT INTO listen_source VALUES(?)", [("t",), ("u",), ("v",)])
    for name in ("Listen (M)", "Listen (A)"):
        state["labels"].remove(label(state, name))
        assert labels.snapshot() == before
    assert labels.snapshot(listen_later=False)["songs"] == []
    assert [s["id"] for s in before["listenLater"]["items"]] == ["t", "u"]
    labels.set_listen_later({"id": "v"}, True)
    assert labels.snapshot()["listenLater"]["items"][0] == {"id": "v"}


def test_detaching_a_saved_inbox_track_keeps_its_stream_only_copy(music):
    state, _ = music
    state["labels"] = [dict(id="p", name="Main", songIds=["t"])]
    with labels.database() as db:
        db.execute("INSERT INTO listen_source VALUES('t')")
    assert labels.snapshot()["listenLater"]["streamOnlyIds"] == []
    result = labels.detach({"op": "delete", "id": "p"}, lambda _: pytest.fail("unexpected expiry"))
    assert result == {"removedIds": []}
    state["labels"].clear()
    later = labels.snapshot()["listenLater"]
    assert later["streamOnlyIds"] == ["t"]
    assert later["items"] == []
