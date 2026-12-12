"""Signed-out Music can coexist with a working YouTube Data API session."""

from concurrent.futures import ThreadPoolExecutor
from types import SimpleNamespace

import httpx
import pytest
from ytmusicapi.auth.oauth import OAuthCredentials
from ytmusicapi.auth.types import AuthType

from zayfetch import discovery, downloader, importer, store


@pytest.fixture(autouse=True)
def isolated(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    monkeypatch.setenv("YTM_OAUTH_CLIENT_ID", "fixture")
    monkeypatch.setenv("YTM_OAUTH_CLIENT_SECRET", "fixture")
    discovery.clear_cache()
    yield
    discovery.clear_cache()


def _expired():
    downloader.write_oauth_token({
        "token_type": "Bearer", "scope": "fixture", "expires_at": 1, "expires_in": 3600,
        "access_token": "old", "refresh_token": "original",
    })


def test_refresh_once_across_simultaneous_calls_and_preserve_rotation(monkeypatch):
    _expired()
    calls = []

    def renew(self, value):
        calls.append(value)
        result = {"access_token": "renewed", "expires_in": 3600}
        if len(calls) == 1:
            result["refresh_token"] = "rotated"
        return result

    monkeypatch.setattr(OAuthCredentials, "refresh_token", renew)
    with ThreadPoolExecutor(max_workers=5) as workers:
        results = list(workers.map(lambda _: discovery._oauth_client(), range(10)))
    assert len(calls) == 1
    assert all(c._token.as_auth() == "Bearer renewed" for c in results)
    # A concurrent 401 on the previous session must not rotate twice.
    discovery._oauth_client(rejected="Bearer old")
    assert len(calls) == 1
    assert discovery.refresh_oauth() and discovery.refresh_oauth()
    assert calls == ["original", "rotated", "rotated"]
    assert downloader.oauth_path().stat().st_mode & 0o777 == 0o600


def test_bad_refresh_does_not_overwrite_persisted_session(monkeypatch):
    _expired()
    before = downloader.oauth_path().stat()
    monkeypatch.setattr(OAuthCredentials, "refresh_token", lambda *args: {"error": "invalid_grant"})
    assert not discovery.refresh_oauth()
    after = downloader.oauth_path().stat()
    assert (before.st_ino, before.st_mtime_ns) == (after.st_ino, after.st_mtime_ns)


def _missing(*args, **kwargs):
    raise ValueError("Account unavailable")


def _clients(monkeypatch, handler):
    oauth = SimpleNamespace(
        auth_type=AuthType.OAUTH_CUSTOM_CLIENT, _token=SimpleNamespace(as_auth=lambda: "Bearer fixture"),
        get_library_playlists=_missing, get_playlist=_missing,
    )
    signed_out = SimpleNamespace(
        auth_type=AuthType.BROWSER, get_library_playlists=lambda **kw: [],
        get_account_info=_missing, get_playlist=_missing,
    )
    monkeypatch.setattr(discovery, "_ytmusic_clients", lambda: iter([oauth, signed_out]))
    monkeypatch.setattr(discovery, "oauth_connected", lambda: True)
    monkeypatch.setattr(downloader, "cookies_file", lambda: "")
    client = httpx.Client
    monkeypatch.setattr(httpx, "Client", lambda **kw: client(transport=httpx.MockTransport(handler), **kw))


def _collection(key):
    return {"id": key, "snippet": {"title": key}, "contentDetails": {"itemCount": 2}}


def _item(key):
    return {"contentDetails": {"videoId": key}}


def _video(key, category="10"):
    return {"id": key, "snippet": {"title": key, "channelTitle": "Test Artist - Topic", "categoryId": category},
            "contentDetails": {"duration": "PT3M12S"}}


def test_oauth_only_library_includes_likes_and_known_imports_filters_nonmusic(monkeypatch):
    monkeypatch.setattr(store, "list_imports", lambda: [{"ytmPlaylistId": "existing"}])

    def handler(request):
        assert request.url.host == "www.googleapis.com"
        assert request.headers["Authorization"] == "Bearer fixture"
        assert "Cookie" not in request.headers
        query = request.url.params
        if request.url.path.endswith("/playlists"):
            if query.get("mine") == "true":
                return httpx.Response(200, json={"items": [_collection(i) for i in ["existing", "music", "other"]]})
            assert query["id"] == "LM"
            return httpx.Response(200, json={"items": [_collection("LM")]})
        if request.url.path.endswith("/playlistItems"):
            return httpx.Response(200, json={"items": [_item(query["playlistId"])]})
        key = query["id"]
        return httpx.Response(200, json={"items": [_video(key, "10" if key == "music" else "20")]})

    _clients(monkeypatch, handler)
    assert [p.playlistId for p in importer.list_library_playlists()] == ["existing", "music", "LM"]


def test_tracks_follow_original_order_across_pages_and_skip_unavailable(monkeypatch):
    def handler(request):
        query = request.url.params
        if request.url.path.endswith("/playlists"):
            return httpx.Response(200, json={"items": [_collection("music")]})
        if request.url.path.endswith("/playlistItems"):
            if "pageToken" not in query:
                return httpx.Response(200, json={"items": [_item("a"), _item("b"), _item("private")],
                                                 "nextPageToken": "next"})
            assert query["pageToken"] == "next"
            return httpx.Response(200, json={"items": [_item("c")]})
        keys = reversed(query["id"].split(","))
        return httpx.Response(200, json={"items": [_video(k) for k in keys if k != "private"]})

    _clients(monkeypatch, handler)
    title, tracks = importer.get_playlist_tracks("music")
    assert title == "music"
    assert [t.videoId for t in tracks] == ["a", "b", "c"]
    assert [t.position for t in tracks] == [0, 1, 2]
    assert all(t.durationSec == 192 and t.artist == "Test Artist" for t in tracks)


def test_logged_out_music_is_not_an_empty_library(monkeypatch):
    signed_out = SimpleNamespace(auth_type=AuthType.BROWSER, get_library_playlists=lambda **kw: [],
                                 get_account_info=_missing)
    monkeypatch.setattr(discovery, "_ytmusic_clients", lambda: iter([signed_out]))
    monkeypatch.setattr(downloader, "cookies_file", lambda: "fixture")
    with pytest.raises(importer.ImportError_, match="Reconnect"):
        importer.list_library_playlists()
    signed_out.get_account_info = lambda: {"accountName": "Fixture"}
    assert importer.list_library_playlists() == []


def test_bad_continuation_fails_the_whole_import(monkeypatch):
    def handler(request):
        if request.url.path.endswith("/playlists"):
            return httpx.Response(200, json={"items": [_collection("music")]})
        return httpx.Response(200, json={"items": [], "nextPageToken": "loop"})

    _clients(monkeypatch, handler)
    with pytest.raises(importer.ImportError_, match="Could not read"):
        importer.get_playlist_tracks("music")


def test_rejected_access_refreshes_and_retries_only_once(monkeypatch):
    attempts = []

    def handler(request):
        attempts.append(request.headers["Authorization"])
        return httpx.Response(401)

    def refresh(*, rejected):
        assert rejected == "Bearer fixture"
        return SimpleNamespace(_token=SimpleNamespace(as_auth=lambda: "Bearer replacement"))

    _clients(monkeypatch, handler)
    monkeypatch.setattr(discovery, "_oauth_client", refresh)
    with pytest.raises(importer.ImportError_, match="Could not read"):
        importer.get_playlist_tracks("music")
    assert attempts == ["Bearer fixture", "Bearer replacement"]


def test_valid_music_response_can_still_omit_owned_tracks(monkeypatch):
    def handler(request):
        if request.url.path.endswith("/playlists"):
            return httpx.Response(200, json={"items": [_collection("music")]})
        if request.url.path.endswith("/playlistItems"):
            return httpx.Response(200, json={"items": [_item("a"), _item("b")]})
        return httpx.Response(200, json={"items": [_video("a"), _video("b")]})

    _clients(monkeypatch, handler)
    oauth = next(discovery._ytmusic_clients())
    oauth.get_playlist = lambda *a, **kw: {"tracks": [{"videoId": "b", "title": "Album title"}]}
    _, tracks = importer.get_playlist_tracks("music")
    assert [(t.videoId, t.title) for t in tracks] == [("a", "a"), ("b", "Album title")]
