"""Discovery helpers — radio graph + optional Last.fm signals.

- WHERE the bytes come from: YouTube Music watch-playlist radio
  (their similarity graph, no Premium needed for the track list).
- Optional (free key): Last.fm for spelling correction and
  "people who listen also listen".

Recommendations are best-effort. Account library reads report failures so a
signed-out response cannot look like a genuinely empty library.
"""

from __future__ import annotations

import logging
import os
import re
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field

import httpx

log = logging.getLogger("zayfetch.discovery")

_LASTFM_BASE = "https://ws.audioscrobbler.com/2.0/"
_UA = "ZayFetch/0.1.0 (+https://github.com/zaymusic)"
_BROWSER_UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/146.0.0.0 Safari/537.36"
)
_TIMEOUT = 8.0

_SEARCH_TTL = 300.0
_MAX_CACHE = 128

_cache: dict[str, tuple[float, object]] = {}
_cache_lock = threading.Lock()


def _cache_get(key: str) -> object | None:
    with _cache_lock:
        hit = _cache.get(key)
    if not hit:
        return None
    expiry, value = hit
    if expiry > time.monotonic():
        return value
    return None


def _cache_put(key: str, value: object, ttl: float = _SEARCH_TTL) -> None:
    with _cache_lock:
        if len(_cache) >= _MAX_CACHE:
            _cache.pop(next(iter(_cache)))
        _cache[key] = (time.monotonic() + ttl, value)


def clear_cache() -> None:
    """Test hook."""
    with _cache_lock:
        _cache.clear()


def _lastfm_key() -> str:
    return os.environ.get("LASTFM_API_KEY", "").strip()


# ---------------------------------------------------------------------------
# Last.fm correction + similar (optional key)
# ---------------------------------------------------------------------------


@dataclass
class SimilarTrack:
    artist: str
    title: str


def lastfm_correction(artist: str, title: str) -> dict | None:
    """Corrected artist/title via track.getInfo autocorrect. None when
    unknown or no key. Never raises."""
    try:
        key = _lastfm_key()
        if not key or not artist.strip() or not title.strip():
            return None
        cache_key = f"lfmcorr:{artist.casefold()}:{title.casefold()}"
        hit = _cache_get(cache_key)
        if isinstance(hit, dict):
            return hit
        try:
            resp = httpx.get(
                _LASTFM_BASE,
                params={
                    "method": "track.getInfo",
                    "artist": artist,
                    "track": title,
                    "api_key": key,
                    "format": "json",
                    "autocorrect": 1,
                },
                timeout=_TIMEOUT,
                headers={"User-Agent": _UA},
            )
        except httpx.HTTPError as e:
            log.info("last.fm correction failed: %s", e)
            return None
        if resp.status_code != 200:
            return None
        try:
            body = resp.json()
        except ValueError:
            return None
        track = body.get("track") if isinstance(body, dict) else None
        if not isinstance(track, dict):
            return None
        name = str(track.get("name") or "")
        art = track.get("artist") or {}
        aname = str(art.get("name") or "") if isinstance(art, dict) else ""
        if not name or not aname:
            return None
        if aname.casefold() == artist.casefold() and name.casefold() == title.casefold():
            return None
        out = {"artist": aname, "title": name}
        _cache_put(cache_key, out)
        return out
    except Exception as e:
        log.info("last.fm correction failed: %s", e)
        return None


def lastfm_similar(artist: str, title: str, limit: int = 10) -> list[SimilarTrack]:
    """Crowd-similar tracks ("people who listen also listen").
    Empty when unknown or no key. Never raises."""
    try:
        key = _lastfm_key()
        if not key or not artist.strip() or not title.strip():
            return []
        cache_key = f"lfmsim:{artist.casefold()}:{title.casefold()}:{limit}"
        hit = _cache_get(cache_key)
        if isinstance(hit, list):
            return hit
        try:
            resp = httpx.get(
                _LASTFM_BASE,
                params={
                    "method": "track.getSimilar",
                    "artist": artist,
                    "track": title,
                    "api_key": key,
                    "format": "json",
                    "autocorrect": 1,
                    "limit": limit,
                },
                timeout=_TIMEOUT,
                headers={"User-Agent": _UA},
            )
        except httpx.HTTPError as e:
            log.info("last.fm similar failed: %s", e)
            return []
        if resp.status_code != 200:
            return []
        try:
            body = resp.json()
        except ValueError:
            return []
        sim = body.get("similartracks") if isinstance(body, dict) else None
        tracks = sim.get("track") if isinstance(sim, dict) else None
        if isinstance(tracks, dict):
            tracks = [tracks]
        out: list[SimilarTrack] = []
        for t in tracks or []:
            if not isinstance(t, dict):
                continue
            name = str(t.get("name") or "")
            art = t.get("artist") or {}
            aname = str(art.get("name") or "") if isinstance(art, dict) else ""
            if name and aname:
                out.append(SimilarTrack(artist=aname, title=name))
            if len(out) >= limit:
                break
        _cache_put(cache_key, out)
        return out
    except Exception as e:
        log.info("last.fm similar failed: %s", e)
        return []


def lastfm_artist_top(artist: str, limit: int = 8) -> list[SimilarTrack]:
    """Top tracks for one artist (obscure fallback). Never raises."""
    try:
        key = _lastfm_key()
        if not key or not artist.strip():
            return []
        cache_key = f"lfmtop:{artist.casefold()}:{limit}"
        hit = _cache_get(cache_key)
        if isinstance(hit, list):
            return hit
        try:
            resp = httpx.get(
                _LASTFM_BASE,
                params={
                    "method": "artist.getTopTracks",
                    "artist": artist,
                    "api_key": key,
                    "format": "json",
                    "autocorrect": 1,
                    "limit": limit,
                },
                timeout=_TIMEOUT,
                headers={"User-Agent": _UA},
            )
        except httpx.HTTPError as e:
            log.info("last.fm top tracks failed: %s", e)
            return []
        if resp.status_code != 200:
            return []
        try:
            body = resp.json()
        except ValueError:
            return []
        top = body.get("toptracks") if isinstance(body, dict) else None
        tracks = top.get("track") if isinstance(top, dict) else None
        if isinstance(tracks, dict):
            tracks = [tracks]
        out: list[SimilarTrack] = []
        for t in tracks or []:
            if not isinstance(t, dict):
                continue
            name = str(t.get("name") or "")
            art = t.get("artist") or {}
            aname = str(art.get("name") or artist) if isinstance(art, dict) else artist
            if name and aname:
                out.append(SimilarTrack(artist=aname, title=name))
            if len(out) >= limit:
                break
        _cache_put(cache_key, out)
        return out
    except Exception as e:
        log.info("last.fm top tracks failed: %s", e)
        return []


# ---------------------------------------------------------------------------
# YTM suggestions + radio graph (no Premium needed for the track lists)
# ---------------------------------------------------------------------------


def _browser_auth() -> dict | None:
    """Browser-auth headers for ytmusicapi built from the stored cookies.

    Lets the app call YouTube Music's own API as the connected account, so
    suggestions, radio, album data, and the library come from Google's session
    instead of an anonymous visitor.

    The ``origin`` header is mandatory: for browser auth ytmusicapi recomputes
    ``SAPISIDHASH`` from ``"<sapisid> <origin>"``, so without it the hash is
    built with the literal string ``None`` and every account-scoped call is
    treated as signed out (empty library, silent fallback to anonymous)."""
    try:
        from ytmusicapi.auth.browser import get_authorization, sapisid_from_cookie

        from . import downloader

        cookies = downloader.read_cookies_dict()
        if not cookies:
            return None
        cookie = "; ".join(f"{k}={v}" for k, v in cookies.items())
        sapisid = sapisid_from_cookie(cookie)
        if not sapisid:
            return None
        return {
            "cookie": cookie,
            "authorization": get_authorization(sapisid),
            "x-goog-authuser": "0",
            "x-goog-visitor-id": cookies.get("VISITOR_INFO1_LIVE", ""),
            "origin": "https://music.youtube.com",
            "x-origin": "https://music.youtube.com",
            "user-agent": _BROWSER_UA,
        }
    except Exception as e:
        log.info("could not build YTM browser auth: %s", type(e).__name__)
        return None


# The service runs one uvicorn process with multiple request and worker
# threads. Device-flow writes and disconnects use the same lock as refresh.
OAUTH_LOCK = threading.RLock()


def oauth_connected() -> bool:
    from . import downloader

    return downloader.oauth_configured() and downloader.oauth_path().is_file()


def _oauth_client(*, force: bool = False, rejected: str | None = None):
    """Load and rotate through ytmusicapi, preserving refresh credentials.

    RefreshingToken normally refreshes on each client's first header read and
    overwrites the shared file in-place. Re-read under the lock, persist with
    atomic replacement, and hand the request a non-writing token snapshot.
    """
    from ytmusicapi import YTMusic
    from ytmusicapi.auth.oauth import OAuthCredentials, OAuthToken

    from . import downloader

    with OAUTH_LOCK:
        if not oauth_connected():
            raise RuntimeError("No connected YouTube account")
        credentials = OAuthCredentials(downloader.oauth_client_id(), downloader.oauth_client_secret())
        client = YTMusic(str(downloader.oauth_path()), oauth_credentials=credentials)
        current = getattr(client, "_token", None)
        if current is None:
            if force or rejected is not None:
                raise RuntimeError("No refreshable session")
            return client
        token = OAuthToken(**current.as_dict())
        # Another request may already have replaced the rejected credential.
        if force or token.is_expiring or (rejected is not None and token.as_auth() == rejected):
            fresh = credentials.refresh_token(token.refresh_token)
            if not fresh.get("access_token") or int(fresh.get("expires_in") or 0) <= 0:
                raise RuntimeError("YouTube session refresh failed")
            token.update(fresh)
            token.expires_in = int(fresh["expires_in"])
            if fresh.get("refresh_token"):
                token.refresh_token = fresh["refresh_token"]
            downloader.write_oauth_token(token.as_dict())
        client._token = token
        return client


def refresh_oauth() -> bool:
    """Explicit session check for deployment diagnostics. Never return account data."""
    try:
        _oauth_client(force=True)
        return True
    except Exception as exc:
        log.warning("YouTube session refresh failed (%s)", type(exc).__name__)
        return False


def _ytmusic_clients(authenticated: bool = True):
    """Candidate YTMusic clients, best first: OAuth, browser cookies, anonymous.

    Built lazily so a working OAuth client never pays for the others."""
    from ytmusicapi import YTMusic

    if authenticated:
        if oauth_connected():
            try:
                yield _oauth_client()
            except Exception as e:
                # A revoked refresh token must degrade to cookies, not raise.
                log.info("OAuth YTM client failed, falling back to cookies: %s", type(e).__name__)
        auth = _browser_auth()
        if auth:
            try:
                yield YTMusic(auth)
            except Exception as e:
                log.info("authenticated YTM client failed, using anonymous: %s", type(e).__name__)
    yield YTMusic()


def ytmusic_client(authenticated: bool = True):
    """A YTMusic client; bound to the connected account when possible.

    Preference order (§5.4): a self-renewing OAuth refresh token (API-only,
    never expires from cookie rotation), then the stored browser cookies,
    then anonymous."""
    return next(_ytmusic_clients(authenticated))


_catalog = threading.local()


def _public_search(method, *args, **kwargs):
    """Keep visitor setup and pooled HTTP connections on the owning worker.

    This client never holds account credentials and is only for public searches.
    """
    from ytmusicapi import YTMusic
    import requests

    if not getattr(_catalog, "client", None):
        class SearchSession(requests.Session):
            def request(self, *args, **kwargs):
                kwargs.setdefault("timeout", 3)
                return super().request(*args, **kwargs)

        _catalog.client = YTMusic(requests_session=SearchSession())
    return getattr(_catalog.client, method)(*args, **kwargs)


def album_info(browse_id: str) -> dict:
    """Use the warm public catalog client, then the signed-in fallback."""
    try:
        info = _public_search("get_album", browse_id)
        if isinstance(info, dict) and info:
            return info
    except Exception as e:
        log.info("public album lookup failed (%s), trying authenticated fallback", type(e).__name__)
    info = ytmusic_call("get_album", browse_id)
    if not isinstance(info, dict):
        raise ValueError("Invalid album response")
    return info


def ytmusic_call(method: str, *args, **kwargs):
    """Prefer Music's richer metadata. OAuth can fail on Music's browse
    endpoint while the same client still has access to YouTube Data API v3.
    Keep anonymous fallback for public search/radio, never an account listing.
    """
    from ytmusicapi.auth.types import AuthType

    # The public catalog needs neither account setup nor a fresh visitor
    # request for each keystroke. Keep signed-in fallbacks on failure.
    if method in {"search", "get_search_suggestions"} and not kwargs.get("scope"):
        try:
            value = _public_search(method, *args, **kwargs)
            if value or method == "get_search_suggestions":
                return value
        except Exception:
            _catalog.client = None

    error: Exception | None = None
    oauth = None
    music_playlist = None
    for client in _ytmusic_clients():
        auth = getattr(client, "auth_type", None)
        if auth == AuthType.OAUTH_CUSTOM_CLIENT:
            oauth = client
        if auth == AuthType.UNAUTHORIZED and method == "get_library_playlists":
            break
        try:
            value = getattr(client, method)(*args, **kwargs)
            if method == "get_library_playlists" and not value:
                # ytmusicapi silently maps the sign-in prompt to []. Check
                # that this session can actually read account-scoped data.
                if not isinstance(value, list) or not client.get_account_info().get("accountName"):
                    raise ValueError("Unavailable Music library")
            if method == "get_playlist":
                if not value:
                    raise ValueError("Unavailable Music playlist")
                if oauth is not None:
                    # Music may silently substitute uploads or omit rows. Read
                    # source IDs from the owner's paginated playlist as well.
                    music_playlist = value
                    break
            return value
        except Exception as exc:
            log.info("YTM %s failed (%s), trying the next client", method, type(exc).__name__)
            error = exc
    if oauth is not None and method in {"get_library_playlists", "get_playlist"}:
        # Only a first-party OAuth header, never music.youtube.com cookies.
        with httpx.Client(base_url="https://www.googleapis.com/youtube/v3/", timeout=_TIMEOUT,
                          follow_redirects=False, headers={"Authorization": oauth._token.as_auth()}) as api:
            if method == "get_library_playlists":
                from . import store

                known = {row["ytmPlaylistId"] for row in store.list_imports()}
                return _data_music_playlists(api, known)
            try:
                playlist = _data_playlist(api, args[0])
            except (httpx.HTTPError, ValueError):
                if music_playlist is None:
                    raise
                return music_playlist
            if music_playlist:
                rich = {t["videoId"]: t for t in music_playlist.get("tracks", [])
                        if isinstance(t, dict) and t.get("videoId")}
                seen = {t["videoId"] for t in playlist["tracks"]}
                playlist["tracks"] = [rich.get(t["videoId"], t) for t in playlist["tracks"]]
                # Music may still offer a playable edition for an unavailable upload.
                playlist["tracks"].extend(t for key, t in rich.items() if key not in seen)
            return playlist
    raise error or RuntimeError("No signed-in music client")


def _data_pages(api: httpx.Client, endpoint: str, **params):
    """Yield each complete page once. A broken continuation must not look
    like a shorter playlist and overwrite a listener's local order.
    """
    seen = set()
    while True:
        query = {"maxResults": 50, **params}
        try:
            response = api.get(endpoint, params=query)
        except httpx.TransportError:
            response = api.get(endpoint, params=query)
        if response.status_code == 401:
            previous = response.request.headers["Authorization"]
            oauth = _oauth_client(rejected=previous)
            api.headers["Authorization"] = oauth._token.as_auth()
            response = api.get(endpoint, params=query)
        elif response.status_code >= 500:
            response = api.get(endpoint, params=query)
        response.raise_for_status()
        data = response.json()
        if not isinstance(data.get("items"), list):
            raise ValueError("Missing playlist data")
        yield data["items"]
        token = data.get("nextPageToken")
        if not token:
            return
        if token in seen:
            raise ValueError("Repeated playlist continuation")
        seen.add(token)
        params["pageToken"] = token


def _data_videos(api: httpx.Client, entries: list[dict]) -> list[dict]:
    ids = [e["contentDetails"]["videoId"] for e in entries]
    if not ids:
        return []
    videos = {v["id"]: v for page in _data_pages(api, "videos", part="snippet,contentDetails",
                                                id=",".join(dict.fromkeys(ids))) for v in page}
    # videos.list omits inaccessible entries and can return a different order.
    return [videos[key] for key in ids if key in videos]


def _data_music_playlists(api: httpx.Client, known: set[str]) -> list[dict]:
    """Data API includes regular video collections. Preserve established
    music imports and sample the first 50 tracks for unfamiliar playlists.
    """
    owned = [p for page in _data_pages(api, "playlists", mine="true", part="snippet,contentDetails")
             for p in page]
    owned_ids = {p["id"] for p in owned}
    # Liked Music and saved playlists from another channel aren't in mine.
    extra = sorted((known | {"LM"}) - owned_ids)
    for start in range(0, len(extra), 50):
        for page in _data_pages(api, "playlists", id=",".join(extra[start:start + 50]),
                                part="snippet,contentDetails"):
            owned.extend(page)

    def is_music(row):
        key = row["id"]
        if key in known or key == "LM":
            return True
        cache_key = f"playlist-music:{key}:{row['contentDetails']['itemCount']}"
        cached = _cache_get(cache_key)
        if isinstance(cached, bool):
            return cached
        page = next(_data_pages(api, "playlistItems", part="contentDetails", playlistId=key))
        videos = _data_videos(api, page)
        music = sum(v["snippet"].get("categoryId") == "10" for v in videos)
        keep = music * 2 > len(videos)
        _cache_put(cache_key, keep)
        return keep

    result = []
    with ThreadPoolExecutor(max_workers=4) as pool:
        for row, keep in zip(owned, pool.map(is_music, owned)):
            if keep:
                snippet = row["snippet"]
                result.append({"playlistId": row["id"], "title": snippet["title"],
                               "count": row["contentDetails"]["itemCount"],
                               "owned": row["id"] in owned_ids,
                               "thumbnails": list(snippet.get("thumbnails", {}).values())})
    return result


def _data_playlist(api: httpx.Client, playlist_id: str) -> dict:
    from yt_dlp.utils import parse_duration

    found = next(_data_pages(api, "playlists", part="snippet", id=playlist_id))
    if not found or found[0]["id"] != playlist_id:
        raise ValueError("Playlist unavailable")
    tracks = []
    for page in _data_pages(api, "playlistItems", part="contentDetails", playlistId=playlist_id):
        for video in _data_videos(api, page):
            snippet = video["snippet"]
            tracks.append({"videoId": video["id"], "title": snippet["title"],
                           "artist": snippet.get("channelTitle", "").removesuffix(" - Topic"),
                           "duration_seconds": parse_duration(video["contentDetails"].get("duration")),
                           "thumbnails": list(snippet.get("thumbnails", {}).values())})
    return {"title": found[0]["snippet"]["title"], "tracks": tracks}


def ytm_suggestions(query: str, limit: int = 8) -> list[str]:
    """As-you-type suggestions from YTM. Never raises."""
    try:
        q = (query or "").strip()
        if not q:
            return []
        out = ytmusic_call("get_search_suggestions", q) or []
        seen: set[str] = set()
        clean: list[str] = []
        for s in out:
            text = s if isinstance(s, str) else str(s or "")
            text = text.strip()
            if text and text.casefold() not in seen:
                seen.add(text.casefold())
                clean.append(text)
            if len(clean) >= limit:
                break
        return clean
    except Exception as e:
        log.info("ytm suggestions failed for %r: %s", query, e)
        return []


@dataclass
class RadioTrack:
    videoId: str
    title: str
    artist: str
    thumbnails: list[dict] = field(default_factory=list)
    durationSec: float = 0.0


def ytm_radio(video_id: str, limit: int = 25) -> list[RadioTrack]:
    """YTM's own "what plays next" graph for one video.
    Uses the connected account when available. Never raises."""
    try:
        import re as _re

        if not _re.fullmatch(r"[A-Za-z0-9_-]{11}", video_id or ""):
            return []
        data = ytmusic_call("get_watch_playlist", videoId=video_id, radio=True, limit=limit) or {}
        tracks = data.get("tracks") or []
        out: list[RadioTrack] = []
        for t in tracks:
            if not isinstance(t, dict):
                continue
            vid = t.get("videoId") or ""
            if not vid or vid == video_id:
                continue
            title = str(t.get("title") or "")
            if not title:
                continue
            artists = t.get("artists") or []
            artist = artists[0].get("name", "") if artists and isinstance(artists[0], dict) else ""
            thumbs = [
                {"url": th.get("url", ""), "width": th.get("width", 0), "height": th.get("height", 0)}
            for th in (t.get("thumbnails") or t.get("thumbnail") or [])
                if isinstance(th, dict) and th.get("url")
            ]
            dur = t.get("lengthSeconds") or t.get("duration_seconds") or t.get("length") or 0
            if isinstance(dur, str):
                try:
                    parts = [int(x) for x in dur.split(":")]
                    dur = sum(p * (60 ** (len(parts) - i - 1)) for i, p in enumerate(parts))
                except Exception:
                    dur = 0
            try:
                dur = float(dur or 0)
            except (TypeError, ValueError):
                dur = 0.0
            out.append(RadioTrack(videoId=vid, title=title, artist=str(artist or ""), thumbnails=thumbs, durationSec=dur))
            if len(out) >= limit:
                break
        return out
    except Exception as e:
        log.info("ytm radio failed for %s: %s", video_id, e)
        return []


_ALNUM_RE = re.compile(r"[^a-z0-9]")


def _alnum(text: str) -> str:
    return _ALNUM_RE.sub("", (text or "").casefold())


def split_artist_title(query: str) -> tuple[str, str]:
    """Best-effort "Artist - Title" / "Title by Artist" parse for
    correction + similar lookups. Never raises."""
    try:
        q = (query or "").strip()
        for sep in (" - ", " – ", " — ", " | ", " : "):
            if sep in q:
                left, _, right = q.partition(sep)
                if left.strip() and right.strip():
                    return left.strip(), right.strip()
        m = re.match(r"(.+?)\s+by\s+(.+)", q, re.I)
        if m and m.group(1).strip() and m.group(2).strip():
            return m.group(2).strip(), m.group(1).strip()
        return "", q
    except Exception:
        return "", query or ""
