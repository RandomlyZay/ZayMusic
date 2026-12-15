import pytest

from zayfetch import album_order, main


@pytest.fixture
def lookup(monkeypatch):
    monkeypatch.setattr(album_order, "_cache", album_order.CatalogCache())
    songs = [
        {"id": "a", "title": "Bitrate", "duration": 88},
        {"id": "b", "title": "Fusion Core", "duration": 153},
    ]
    album = {"name": "Forgotten Arcade", "artist": "Frizk", "song": songs}
    canonical = {"title": "Forgotten Arcade", "artists": [{"name": "Frizk"}], "tracks": [
        {"title": "Fusion Core", "duration": "2:34"},
        {"title": "Other song", "duration": "1:30"},
        {"title": "Bitrate", "duration": "1:29"},
    ]}
    calls = []

    def ytm(method, *args, **kwargs):
        calls.append(method)
        if method == "search":
            return [{"browseId": "release", **canonical}]
        return canonical

    monkeypatch.setattr(album_order, "_navidrome_get", lambda *a, **k: {"album": album})
    monkeypatch.setattr(album_order.discovery, "ytmusic_call", ytm)
    monkeypatch.setattr(album_order.discovery, "_public_search", ytm)
    return album, canonical, calls


def test_recovers_original_numbers_for_partial_album_and_caches_lookup(lookup):
    album, _, calls = lookup
    assert album_order.recover("local") == {"a": 3, "b": 1}
    assert album_order.recover("local") == {"a": 3, "b": 1}
    assert calls == ["search", "get_album"]
    assert "track" not in album["song"][0]


def test_tagged_album_needs_no_network(lookup):
    album, _, calls = lookup
    for n, song in enumerate(album["song"], 1):
        song["track"] = n
    assert album_order.recover("local") == {}
    assert calls == []


@pytest.mark.parametrize("change", ["artist", "title", "duration", "conflict", "disc", "duplicate"])
def test_does_not_guess_order_for_wrong_or_ambiguous_release(lookup, change):
    album, canonical, _ = lookup
    if change == "artist":
        canonical["artists"] = [{"name": "Cover band"}]
    elif change == "title":
        canonical["title"] += " (Deluxe)"
    elif change == "duration":
        canonical["tracks"][0]["duration"] = "3:30"
    elif change == "conflict":
        album["song"][0]["track"] = 1
    elif change == "disc":
        album["song"][0]["discNumber"] = 2
    else:
        canonical["tracks"].append(canonical["tracks"][0].copy())
    assert album_order.recover("local") == {}


def test_metadata_outage_does_not_break_album(lookup, monkeypatch):
    def unavailable(*a, **k):
        raise RuntimeError("offline")
    monkeypatch.setattr(album_order.discovery, "ytmusic_call", unavailable)
    assert album_order.recover("local") == {}


def test_endpoint_returns_order(lookup, monkeypatch):
    from fastapi.testclient import TestClient
    monkeypatch.setattr(main, "TOKEN", "")
    response = TestClient(main.app).get("/library/albums/local/order")
    assert response.status_code == 200
    assert response.json() == {"tracks": {"a": 3, "b": 1}}


def test_batch_returns_only_order_with_stable_unsorted_ids_and_skips_failures(lookup, monkeypatch):
    from fastapi.testclient import TestClient
    album, _, calls = lookup
    reads = []

    def get(endpoint, id):
        assert endpoint == "getAlbum"
        reads.append(id)
        if id == "missing":
            raise RuntimeError("album missing")
        return {"album": album}

    monkeypatch.setattr(main, "TOKEN", "")
    monkeypatch.setattr(album_order, "_navidrome_get", get)
    client = TestClient(main.app)
    response = client.post("/library/album-orders", json={"albumIds": ["local", "local", "missing", "dup"]})
    assert response.status_code == 200
    expected = {"tracks": {"a": 3, "b": 1}, "ids": ["a", "b"]}
    assert response.json() == {"albums": {"local": expected, "dup": expected}}
    assert sorted(reads) == ["dup", "local", "missing"]
    assert calls == ["search", "get_album"]
    assert "track" not in album["song"][0]
    assert album_order.recover("local") == expected["tracks"]
    assert calls == ["search", "get_album"]


def test_batch_keeps_navidrome_order_when_the_edition_is_ambiguous(lookup):
    _, canonical, _ = lookup
    canonical["tracks"].append(canonical["tracks"][0].copy())
    assert album_order.recover_batch(["one"]) == {"one": {"ids": ["a", "b"], "tracks": {}}}


@pytest.mark.parametrize("ids", [[], ["a"] * 33, [""], ["a" * 129], ["ok", {}]])
def test_batch_limits_work_before_provider_calls(lookup, ids, monkeypatch):
    from fastapi.testclient import TestClient
    monkeypatch.setattr(main, "TOKEN", "")
    response = TestClient(main.app).post("/library/album-orders", json={"albumIds": ids})
    assert response.status_code == 422
    assert lookup[2] == []


def test_redacted_public_titles_fall_back_to_complete_track_metadata(lookup, monkeypatch):
    _, canonical, calls = lookup

    def redacted(method, *args, **kwargs):
        calls.append("public-" + method)
        return {**canonical, "tracks": [{"title": "Unavailable", "isAvailable": False}]}

    monkeypatch.setattr(album_order.discovery, "_public_search", redacted)
    assert album_order.recover("local") == {"b": 1, "a": 3}
    assert calls == ["search", "public-get_album", "get_album"]
