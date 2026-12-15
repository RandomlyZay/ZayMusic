"""Read one page of YouTube Music's watch queue per native refill.

ytmusicapi.get_watch_playlist follows pages internally and drops the final
continuation. Use the same 'next' request and library parsers so the next
refill can resume that queue without fetching its whole history again.
"""
from collections import OrderedDict
import threading
import time

from . import artists

_MAX_CURSORS = 128
_LIFETIME = 12 * 60 * 60
_lock = threading.Lock()
_cursors: OrderedDict[tuple[str, str], tuple[float, str]] = OrderedDict()


def remember(seed: str, after: str, cursor: str) -> None:
    """Only the last delivered video ID crosses the API boundary."""
    with _lock:
        key = (seed, after)
        if not cursor:
            _cursors.pop(key, None)
            return
        _cursors[key] = (time.monotonic() + _LIFETIME, cursor)
        _cursors.move_to_end(key)
        while len(_cursors) > _MAX_CURSORS:
            _cursors.popitem(last=False)


def _cursor(seed: str, after: str) -> str:
    with _lock:
        key = (seed, after)
        entry = _cursors.get(key)
        if entry and entry[0] > time.monotonic():
            _cursors.move_to_end(key)
            return entry[1]
        _cursors.pop(key, None)
        return ""


def _next(seed: str, anchor: str, cursor: str) -> tuple[list[dict], str]:
    from ytmusicapi.continuations import get_continuation_params
    from ytmusicapi.navigation import TAB_CONTENT, nav
    from ytmusicapi.parsers.watch import parse_watch_playlist

    body = {
        "videoId": anchor, "playlistId": "RDAMVM" + seed, "params": "wAEB",
        "enablePersistentPlaylistPanel": True, "isAudioOnly": True,
        "tunerSettingValue": "AUTOMIX_SETTING_NORMAL",
    }
    data = artists._lookup("_send_request", "next", body, cursor)
    if cursor:
        panel = data["continuationContents"]["playlistPanelContinuation"]
    else:
        panel = nav(data, ["contents", "singleColumnMusicWatchNextResultsRenderer",
                           "tabbedRenderer", "watchNextTabbedResultsRenderer", *TAB_CONTENT,
                           "musicQueueRenderer", "content", "playlistPanelRenderer"])
    rows = parse_watch_playlist(panel["contents"])
    try:
        following = get_continuation_params(panel, "Radio") if panel.get("continuations") else ""
    except (KeyError, IndexError, TypeError):
        following = ""
    return rows, following if following != cursor else ""


def page(seed: str, after: str, limit: int) -> tuple[list[dict], str]:
    cursor = _cursor(seed, after) if after else ""
    # After a service restart the saved last video can still anchor the
    # original YTM playlist. Never change the playlist to that video's radio.
    anchor = seed if cursor else after or seed
    try:
        rows, following = _next(seed, anchor, cursor)
        if rows or not cursor:
            return rows, following
    except (LookupError, TypeError, ImportError, AttributeError):
        pass
    except Exception:
        if not cursor:
            raise
    # YTM may reject an expired continuation or return an empty panel.
    # Try the high-level API once on the original station. This also
    # covers changes to the renderer or ytmusicapi's internal helpers.
    if cursor:
        remember(seed, after, "")
    args = {"playlistId": "RDAMVM" + seed} if after else {}
    data = artists._lookup("get_watch_playlist", videoId=after or seed,
                           radio=True, limit=limit, **args)
    return data.get("tracks", []) if isinstance(data, dict) else [], ""
