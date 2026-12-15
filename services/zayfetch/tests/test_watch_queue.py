"""YTM queue continuation, restart and renderer compatibility tests."""

from collections import OrderedDict

import pytest
from fastapi.testclient import TestClient

from zayfetch import discovery, main, watch_queue

SEED = "seed0000001"
FIRST = "song0000001"
SECOND = "song0000002"
THIRD = "song0000003"


def _row(video, title):
    return {"playlistPanelVideoRenderer": {
        "videoId": video,
        "title": {"runs": [{"text": title}]},
        "lengthText": {"runs": [{"text": "3:07"}]},
        "longBylineText": {"runs": [{"text": "Band"}]},
        "menu": {"menuRenderer": {"items": []}},
    }}


def _panel(*rows, cursor="", continuation=False):
    data = {"contents": list(rows)}
    if cursor:
        data["continuations"] = [{"nextRadioContinuationData": {"continuation": cursor}}]
    if continuation:
        return {"continuationContents": {"playlistPanelContinuation": data}}
    path = ["contents", "singleColumnMusicWatchNextResultsRenderer", "tabbedRenderer",
            "watchNextTabbedResultsRenderer", "tabs", 0, "tabRenderer", "content",
            "musicQueueRenderer", "content", "playlistPanelRenderer"]
    for key in reversed(path):
        data = [data] if key == 0 else {key: data}
    return data


@pytest.fixture
def station(monkeypatch):
    calls = []
    replies = []

    def lookup(method, *args, **kwargs):
        calls.append((method, args, kwargs))
        result = replies.pop(0)
        if isinstance(result, Exception):
            raise result
        return result

    monkeypatch.setattr(discovery, "_public_search", lookup)
    monkeypatch.setattr(discovery._catalog, "client", None, raising=False)
    monkeypatch.setattr(watch_queue, "_cursors", OrderedDict())
    monkeypatch.setattr(main, "TOKEN", "")
    client = TestClient(main.app)

    def get(**params):
        return client.get("/radio", params={
            "songRadio": "true", "videoId": SEED, "limit": 50, **params,
        })

    return get, replies, calls


def _ids(response):
    assert response.status_code == 200
    body = response.json()
    assert body["sources"] == ["ytm-song-radio"]
    return [c["videoId"] for c in body["candidates"]]


def test_next_request_preserves_station_order_and_resumes_at_provider_continuation(station):
    get, replies, calls = station
    blocked = _row("song0000004", "Unavailable")
    blocked["playlistPanelVideoRenderer"]["unplayableText"] = {"runs": []}
    replies.extend([
        _panel(_row(SEED, "Seed"), _row(SECOND, "Zulu"), blocked, _row(FIRST, "Alpha"),
               cursor="fixture-page-two"),
        _panel(_row(FIRST, "Alpha"), _row(THIRD, "Mike"), continuation=True),
    ])
    first = get()
    assert _ids(first) == [SECOND, FIRST]
    assert "fixture-page-two" not in first.text
    assert first.json()["candidates"][0]["durationSec"] == 187
    assert first.json()["candidates"][0]["channel"] == "Band"
    assert _ids(get(afterVideoId=FIRST)) == [THIRD]
    assert [c[0] for c in calls] == ["_send_request", "_send_request"]
    for _, (endpoint, body, _), _ in calls:
        assert endpoint == "next"
        assert body["videoId"] == SEED
        assert body["playlistId"] == "RDAMVM" + SEED
        assert body["params"] == "wAEB"
        assert body["isAudioOnly"] is True
    assert calls[0][1][2] == ""
    assert "continuation=fixture-page-two" in calls[1][1][2]


def test_after_restart_or_short_response_reanchor_on_original_station(station):
    get, replies, calls = station
    replies.extend([
        _panel(_row(SECOND, "Zulu"), _row(FIRST, "Alpha"), cursor="past-both"),
        _panel(_row(SECOND, "Zulu"), _row(FIRST, "Alpha"), cursor="next"),
        _panel(_row(FIRST, "Alpha"), _row(THIRD, "Mike")),
    ])
    assert _ids(get(limit=1)) == [SECOND]
    assert _ids(get(afterVideoId=SECOND)) == [FIRST]
    assert watch_queue._cursor(SEED, FIRST)
    watch_queue._cursors.clear()
    assert _ids(get(afterVideoId=FIRST)) == [THIRD]
    assert [c[1][1]["videoId"] for c in calls] == [SEED, SECOND, FIRST]
    assert all(c[1][1]["playlistId"] == "RDAMVM" + SEED and not c[1][2] for c in calls)


@pytest.mark.parametrize("expired", [RuntimeError("expired"), {}, _panel(continuation=True)])
def test_expired_continuation_retries_only_the_same_ytm_station(station, expired):
    get, replies, calls = station
    watch_queue.remember(SEED, SECOND, "old")
    replies.extend([expired, {"tracks": [{"videoId": THIRD, "title": "Mike"}]}])
    assert _ids(get(afterVideoId=SECOND)) == [THIRD]
    assert calls[0][1][2] == "old"
    assert calls[1] == ("get_watch_playlist", (), {
        "videoId": SECOND, "playlistId": "RDAMVM" + SEED, "radio": True, "limit": 50,
    })
    assert len(calls) == 2
    assert not watch_queue._cursor(SEED, SECOND)


def test_unavailable_ytm_does_not_launch_a_second_request(station):
    get, replies, calls = station
    replies.append(RuntimeError("offline"))
    assert get().json() == {"candidates": [], "sources": []}
    assert len(calls) == 1


def test_continuation_is_bounded_expires_and_is_scoped_to_the_original_song(station, monkeypatch):
    monkeypatch.setattr(watch_queue, "_MAX_CURSORS", 2)
    watch_queue.remember(SEED, FIRST, "first")
    watch_queue.remember(SEED, SECOND, "second")
    assert not watch_queue._cursor(THIRD, FIRST)
    assert watch_queue._cursor(SEED, FIRST) == "first"
    watch_queue.remember(SEED, THIRD, "third")
    assert not watch_queue._cursor(SEED, SECOND)
    assert watch_queue._cursor(SEED, FIRST) == "first"
    monkeypatch.setattr(watch_queue, "_LIFETIME", -1)
    watch_queue.remember(SEED, FIRST, "expired")
    assert not watch_queue._cursor(SEED, FIRST)


def test_bad_or_misplaced_after_id_never_reaches_provider(station):
    get, _, calls = station
    assert get(afterVideoId="too-short").status_code == 400
    assert get(afterVideoId="bad id12345").status_code == 400
    assert get(afterVideoId=FIRST, songRadio="false").status_code == 400
    assert calls == []
