import json

import pytest
from fastapi import HTTPException

from zayfetch import followed_artists, labels, library

REMOTE = {"id": "ytartist:UCfake", "name": "Remote Artist",
          "artworkUrl": "https://example.invalid/art.jpg"}


@pytest.fixture
def seed(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    path = tmp_path / "followed-artists.json"

    def write(entries):
        path.write_text(json.dumps(entries))
    return write


def test_missing_or_malformed_seed_is_empty(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    assert followed_artists.load() == []
    (tmp_path / "followed-artists.json").write_text("not json")
    assert followed_artists.load() == []


def test_load_skips_invalid_and_duplicate_entries(seed):
    seed([REMOTE, REMOTE, {"id": "ytartist:", "name": "No id"},
          {"id": "navi-1", "name": "Navidrome"}, {"id": "ytartist:UCx", "name": " "}])
    assert followed_artists.load() == [REMOTE]


def test_merge_appends_remote_artists_once(seed):
    seed([REMOTE])
    saved = [{"id": "ar1", "name": "Saved Artist"}]
    assert followed_artists.merge(saved) == [saved[0], REMOTE]
    assert followed_artists.merge([REMOTE]) == [REMOTE]


def test_unfollow_persists_and_rejects_navidrome_ids(seed):
    seed([REMOTE, {"id": "ytartist:UCother", "name": "Other"}])
    assert [a["name"] for a in followed_artists.unfollow(REMOTE["id"])] == ["Other"]
    assert [a["name"] for a in followed_artists.load()] == ["Other"]
    with pytest.raises(HTTPException):
        followed_artists.unfollow("navi-1")


def test_follow_adds_and_replaces(seed):
    seed([])
    assert followed_artists.follow(REMOTE) == [REMOTE]
    assert followed_artists.follow({**REMOTE, "name": "Renamed"})[0]["name"] == "Renamed"
    with pytest.raises(HTTPException):
        followed_artists.follow({"id": "navi-1", "name": "Nope"})


def test_followed_artist_routes(seed, monkeypatch):
    from fastapi.testclient import TestClient

    from zayfetch import main

    monkeypatch.setattr(main, "TOKEN", "")
    seed([REMOTE])
    client = TestClient(main.app, raise_server_exceptions=False)
    assert client.get("/library/followed-artists").json() == {"artists": [REMOTE]}
    response = client.post("/library/followed-artists/unfollow", json={"id": REMOTE["id"]})
    assert response.status_code == 200
    assert response.json() == {"artists": []}
    assert followed_artists.load() == []


def test_snapshot_merges_before_hashing_revision(seed, monkeypatch):
    monkeypatch.setattr(labels, "inventory", lambda **_: ([], [], []))
    monkeypatch.setattr(library, "all_songs", lambda: [])
    seed([])
    empty = labels.snapshot()
    seed([REMOTE])
    followed = labels.snapshot()
    assert followed["artists"] == [REMOTE]
    assert followed["revision"] != empty["revision"]
