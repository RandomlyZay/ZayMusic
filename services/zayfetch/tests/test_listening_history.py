"""One-time imported listening history: validation and Home ranking boost."""

import json
from datetime import datetime, timedelta, timezone

import pytest

from zayfetch import library

NOW = datetime(2026, 10, 8, tzinfo=timezone.utc)


def write_history(tmp_path, rows):
    (tmp_path / "listening-history.json").write_text(json.dumps(rows), encoding="utf-8")


@pytest.fixture
def data_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path))
    monkeypatch.setattr(library, "_home_cache", None)
    return tmp_path


def test_absent_or_malformed_history_is_empty(data_dir):
    songs = [{"id": "s1"}]
    assert library.listening_history(songs) == []
    (data_dir / "listening-history.json").write_text("{nope", encoding="utf-8")
    assert library.listening_history(songs) == []
    write_history(data_dir, {"id": "s1", "period": "Last week"})
    assert library.listening_history(songs) == []


def test_history_validates_filters_and_dedupes(data_dir):
    write_history(data_dir, [
        {"id": "s2", "period": " Last week ", "playCount": 99},
        {"id": "gone", "period": "November 2026"},
        {"id": "s2", "period": "November 2026"},
        {"id": "", "period": "Last week"},
        {"id": "s1"},
        {"id": "s1", "period": 3},
        "s1",
        {"id": "s1", "period": "October 2026"},
    ])
    assert library.listening_history([{"id": "s1"}, {"id": "s2"}]) == [
        {"id": "s2", "period": "Last week"},
        {"id": "s1", "period": "October 2026"},
    ]


def test_history_is_capped_at_200(data_dir):
    songs = [{"id": f"s{i}"} for i in range(205)]
    write_history(data_dir, [{"id": f"s{i}", "period": "Last week"} for i in range(205)])
    history = library.listening_history(songs)
    assert len(history) == 200
    assert history[0]["id"] == "s0" and history[-1]["id"] == "s199"


def played(days_ago):
    return (NOW - timedelta(days=days_ago)).isoformat().replace("+00:00", "Z")


def test_home_uses_archive_as_extra_play_without_mutating_counts(data_dir, monkeypatch):
    songs = [
        {"id": "a", "title": "A", "playCount": 2, "played": played(1)},
        {"id": "b", "title": "B", "playCount": 2, "played": played(40)},
        {"id": "c", "title": "C", "playCount": None, "played": None},
    ]
    write_history(data_dir, [{"id": "b", "period": "November 2026"},
                             {"id": "c", "period": "Last week"}])
    monkeypatch.setattr(library, "all_songs", lambda: [dict(s) for s in songs])
    monkeypatch.setattr(library, "_home_cache", None)
    top = library.home()["topSongs"]
    # b: 2 real + 1 archived beats a's 2; c enters on its archived play alone.
    assert [s["id"] for s in top] == ["b", "a", "c"]
    assert top[0]["playCount"] == 2 and top[2]["playCount"] is None
    assert top[2].get("played") is None  # no fabricated date for c


def test_unsaved_history_keeps_only_playable_metadata(data_dir):
    write_history(data_dir, [
        {"id": "yt:abcXYZ12345", "title": "A", "artist": "B", "duration": 90, "period": "June", "extra": 1},
        {"id": "yt:abcXYZ1234/", "title": "Bad", "period": "June"},
    ])
    assert library.listening_history([]) == [
        {"id": "yt:abcXYZ12345", "title": "A", "artist": "B", "duration": 90, "period": "June"}
    ]
