"""The "+" flow saves a download job with playlist targets: those songs must
end up in the chosen playlist once the download lands."""

from fastapi.testclient import TestClient
import pytest

from zayfetch import main, store, importer
from zayfetch.models import Overrides, JobResult


@pytest.fixture(autouse=True)
def isolated(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path / "data"))
    monkeypatch.setenv("MUSIC_DIR", str(tmp_path))
    monkeypatch.setenv("STAGING_DIR", str(tmp_path / "staging"))
    monkeypatch.setattr(main, "MUSIC_DIR", tmp_path)
    monkeypatch.setattr(main, "TOKEN", "")
    monkeypatch.setattr(main, "ensure_worker", lambda: None)
    monkeypatch.setattr(main.downloader, "cookies_file", lambda: "/dev/null")
    store._CONN = None
    yield
    if store._CONN is not None:
        store._CONN.close()
        store._CONN = None


def _posts(monkeypatch, playlists: dict[str, list[str] | None]) -> list[tuple]:
    """Stub Navidrome playlist reads/writes; returns recorded playlist writes."""
    writes: list[tuple] = []
    monkeypatch.setattr(importer, "_navidrome_post", lambda endpoint, data=None, **k: writes.append((endpoint, data)))
    monkeypatch.setattr(importer, "navidrome_playlist_song_ids", lambda pid: playlists.get(pid))
    return writes


def test_create_job_records_playlist_targets():
    client = TestClient(main.app)
    body = {"videoId": "video001", "playlistIds": ["pl-a", "bad id!", "pl-b"]}
    response = client.post("/jobs", json=body)
    assert response.status_code == 200
    job_id = response.json()["job"]["id"]
    targets = store.list_job_targets()
    assert {t["playlistId"] for t in targets} == {"pl-a", "pl-b"}
    assert all(t["jobStatus"] == "queued" for t in targets)
    assert job_id == targets[0]["jobId"]


def test_single_label_save_wakes_worker_and_defers_lookup_to_download(monkeypatch):
    import asyncio

    ready = asyncio.Event()
    monkeypatch.setattr(main, "_jobs_ready", ready)
    monkeypatch.setattr(main, "_existing_download_result", lambda *_: pytest.fail("preflight on tap"))
    body = {"videoId": "video001", "playlistIds": ["pl-a"], "singleSave": True,
            "overrides": {"title": "Song", "artist": "Artist"}}
    reply = TestClient(main.app).post("/jobs", json=body)
    assert reply.status_code == 200 and ready.is_set()
    job = store.get_job(reply.json()["job"]["id"])
    assert job.status == "queued"
    assert store.list_job_targets()[0]["jobId"] == job.id
    with main.labels.database() as db:
        assert db.execute("SELECT single_save FROM pending WHERE job=?", (job.id,)).fetchone()[0] == 1
    monkeypatch.setattr(main, "_existing_download_result", lambda *a, **kw: JobResult(songId="song"))
    monkeypatch.setattr(main.downloader, "download", lambda *a, **kw: pytest.fail("duplicate download"))
    main.run_job(job)
    assert store.get_job(job.id).stage == "existing"


def test_single_label_target_and_job_are_atomic(monkeypatch):
    def unavailable(*args):
        raise RuntimeError("unavailable")

    monkeypatch.setattr(store, "_add_targets", unavailable)
    with pytest.raises(RuntimeError):
        store.create_job("video001", targets=["label"])
    assert not store.list_jobs() and not store.list_job_targets()


def test_disconnected_batch_reuses_jobs_but_refuses_new_downloads(monkeypatch):
    monkeypatch.setattr(main.downloader, "cookies_file", lambda: "")
    monkeypatch.setattr(main.discovery, "oauth_connected", lambda: False)
    monkeypatch.setattr(main.labels, "_playlists", lambda **kw: [{"id": "pl", "songIds": []}])
    monkeypatch.setattr(main, "_existing_download_result", lambda *_: None)
    job = store.create_job("video001")
    client = TestClient(main.app)
    body = {"op": "addMissing", "id": "pl", "songIds": [], "jobs": [
        {"videoId": "video001", "playlistIds": ["pl"], "overrides": {}},
        {"videoId": "video002", "playlistIds": ["pl"], "overrides": {}},
    ]}
    assert client.post("/library/label", json=body).status_code == 412
    assert not store.list_job_targets()
    body["jobs"].pop()
    assert client.post("/library/label", json=body).json() == {"added": 0, "queued": 1}
    assert [target["jobId"] for target in store.list_job_targets()] == [job.id]


def test_reusable_job_gains_new_targets():
    client = TestClient(main.app)
    body = {"videoId": "video001", "overrides": {"title": "Song", "artist": "Artist"}}
    first = client.post("/jobs", json={**body, "playlistIds": ["pl-a"]})
    second = client.post("/jobs", json={**body, "playlistIds": ["pl-b"]})
    assert first.status_code == second.status_code == 200
    assert first.json()["job"]["id"] == second.json()["job"]["id"]
    assert {t["playlistId"] for t in store.list_job_targets()} == {"pl-a", "pl-b"}


def test_done_job_with_song_id_adds_to_playlist(monkeypatch):
    job = store.create_job("video001", overrides=Overrides(title="Song", artist="Artist"))
    store.add_job_targets(job.id, ["pl-a"])
    store.update_job(job.id, status="done", result=JobResult(path="x.opus", songId="song-1", title="Song", artist="Artist"))
    posts = _posts(monkeypatch, {"pl-a": []})
    importer.reconcile_job_targets()
    assert posts == [("updatePlaylist", {"playlistId": "pl-a", "songIdToAdd": ["song-1"]})]
    assert store.list_job_targets() == []
    # Redundant runs stay redundant: the target is gone.
    importer.reconcile_job_targets()
    assert posts == [("updatePlaylist", {"playlistId": "pl-a", "songIdToAdd": ["song-1"]})]


def test_song_already_in_playlist_is_dropped_without_write(monkeypatch):
    job = store.create_job("video001", overrides=Overrides(title="Song", artist="Artist"))
    store.add_job_targets(job.id, ["pl-a"])
    store.update_job(job.id, status="done", result=JobResult(path="x.opus", songId="song-1"))
    _posts(monkeypatch, {"pl-a": ["song-1"]})
    importer.reconcile_job_targets()
    assert store.list_job_targets() == []


def test_missing_playlist_drops_target(monkeypatch):
    job = store.create_job("video001", overrides=Overrides(title="Song", artist="Artist"))
    store.add_job_targets(job.id, ["pl-a"])
    store.update_job(job.id, status="done", result=JobResult(path="x.opus", songId="song-1"))
    posts = _posts(monkeypatch, {"pl-a": None})
    importer.reconcile_job_targets()
    assert posts == []
    assert store.list_job_targets() == []


def test_fresh_download_resolves_song_id_from_library(monkeypatch):
    job = store.create_job("video001", overrides=Overrides(title="Song", artist="Artist"))
    store.add_job_targets(job.id, ["pl-a"])
    store.update_job(job.id, status="done", result=JobResult(path="x.opus", title="Song", artist="Artist"))
    monkeypatch.setattr(importer, "navidrome_search_songs", lambda *a, **k: [
        {"id": "song-9", "title": "Song", "artist": "Artist"}
    ])
    posts = _posts(monkeypatch, {"pl-a": []})
    importer.reconcile_job_targets()
    assert posts == [("updatePlaylist", {"playlistId": "pl-a", "songIdToAdd": ["song-9"]})]
    assert store.list_job_targets() == []


def test_queued_and_failed_jobs_wait_without_writes(monkeypatch):
    queued = store.create_job("video001", overrides=Overrides(title="Song", artist="Artist"))
    store.add_job_targets(queued.id, ["pl-a"])
    failed = store.create_job("video002", overrides=Overrides(title="Other", artist="Artist"))
    store.add_job_targets(failed.id, ["pl-a"])
    posts = _posts(monkeypatch, {"pl-a": []})
    importer.reconcile_job_targets()
    assert posts == []
    assert {t["jobStatus"] for t in store.list_job_targets()} == {"queued"}


def test_library_timeout_never_discards_finished_job_target(monkeypatch):
    import httpx

    job = store.create_job("video001")
    store.add_job_targets(job.id, ["label"])
    store.update_job(job.id, status="done", result=JobResult(path="track.opus", songId="song"))
    with monkeypatch.context() as outage:
        def transient(*args, **kwargs):
            raise httpx.ReadTimeout("timeout")
        outage.setattr(importer, "_navidrome_get", transient)
        importer.reconcile_job_targets()
        assert len(store.list_job_targets()) == 1
    posts = _posts(monkeypatch, {"label": []})
    importer.reconcile_job_targets()
    assert posts == [("updatePlaylist", {"playlistId": "label", "songIdToAdd": ["song"]})]
    assert not store.list_job_targets()


def _finished(video: str, song: str, playlists: list[str]) -> None:
    job = store.create_job(video, overrides=Overrides(title="Song", artist="Artist"))
    store.add_job_targets(job.id, playlists)
    store.update_job(job.id, status="done",
                     result=JobResult(path=f"{song}.opus", songId=song))


def test_completed_targets_group_into_one_write_per_label(monkeypatch):
    _finished("video001", "song-1", ["pl-a"])
    _finished("video002", "song-2", ["pl-a", "pl-b"])
    _finished("video003", "song-1", ["pl-a"])
    posts = _posts(monkeypatch, {"pl-a": [], "pl-b": []})
    importer.reconcile_job_targets()
    # One read and one append per label; the shared song appears once.
    assert sorted(posts, key=lambda post: post[1]["playlistId"]) == [
        ("updatePlaylist", {"playlistId": "pl-a", "songIdToAdd": ["song-1", "song-2"]}),
        ("updatePlaylist", {"playlistId": "pl-b", "songIdToAdd": ["song-2"]}),
    ]
    assert len(posts) == 2
    assert store.list_job_targets() == []


def test_one_failing_label_keeps_its_targets_and_does_not_block_others(monkeypatch):
    _finished("video001", "song-1", ["pl-broken"])
    _finished("video002", "song-2", ["pl-good"])
    playlists = {"pl-good": [], "pl-broken": []}
    posts = _posts(monkeypatch, playlists)
    healthy = importer._navidrome_post

    def post(endpoint, data=None, **kwargs):
        if data and data.get("playlistId") == "pl-broken":
            raise importer.ImportError_("Unavailable")
        return healthy(endpoint, data=data, **kwargs)

    monkeypatch.setattr(importer, "_navidrome_post", post)
    importer.reconcile_job_targets()
    assert posts == [("updatePlaylist", {"playlistId": "pl-good", "songIdToAdd": ["song-2"]})]
    assert [t["playlistId"] for t in store.list_job_targets()] == ["pl-broken"]
    # The failed label retries cleanly on the next pass.
    monkeypatch.setattr(importer, "_navidrome_post", healthy)
    importer.reconcile_job_targets()
    assert posts[-1] == ("updatePlaylist", {"playlistId": "pl-broken", "songIdToAdd": ["song-1"]})
    assert store.list_job_targets() == []


async def test_finished_target_wakes_only_the_playlist_pass(monkeypatch):
    import asyncio
    from zayfetch import main

    calls = []
    loop = asyncio.get_running_loop()
    finished = asyncio.Event()
    monkeypatch.setattr(main, "_targets_ready", asyncio.Event())

    def reconcile():
        calls.append("targets")
        if calls.count("targets") == 2:
            loop.call_soon_threadsafe(finished.set)

    def resolve():
        calls.append("resolve")
        # A target arrived while a periodic pass was in progress.
        loop.call_soon_threadsafe(main._targets_ready.set)

    monkeypatch.setattr(main.library, "reconcile_album_saves", lambda: calls.append("albums"))
    monkeypatch.setattr(main.importer, "reconcile_job_targets", reconcile)
    monkeypatch.setattr(main.labels, "purge", lambda *_: calls.append("purge"))
    monkeypatch.setattr(main.labels, "resolve_pending", resolve)
    task = asyncio.create_task(main.reconcile_loop())
    try:
        await asyncio.wait_for(finished.wait(), timeout=2)
    finally:
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)
    assert calls == ["albums", "targets", "purge", "resolve", "targets"]


def test_single_membership_post_resolves_previews_and_confirms_actual_label(monkeypatch):
    labels = [{"id": "p", "name": "Regular", "songIds": ["a"]}]
    monkeypatch.setattr(main.labels, "inventory", lambda **kw: (labels, [], []))
    job = store.create_job("other001", overrides=Overrides(title="Song", artist="Artist"))
    store.update_job(job.id, status="done", result=JobResult(path="x.opus", songId="b"))
    failed = store.create_job("video002")
    store.update_job(failed.id, status="failed", stage="failed")
    retry = store.create_job("video003")
    store.schedule_retry(retry.id, "recoverable")
    client = TestClient(main.app)
    params = {"songIds": ["a", "yt:video001", "yt:video002", "yt:video003"], "previews": {
        "yt:video001": {"title": " SONG ", "artist": "Artist"}, "yt:video002": {}, "yt:video003": {},
    }}
    read = lambda: client.post("/library/label-membership", json=params).json()
    reply = read()
    assert reply["resolvedPreviews"] == {"yt:video001": "b"}
    assert reply["failedPreviews"] == ["yt:video002"]
    assert reply["playlists"][0]["matchedIds"] == ["a"]
    labels[0]["songIds"].append("b")
    assert read()["playlists"][0]["matchedIds"] == ["a", "b"]


def test_bulk_save_persists_jobs_and_targets_in_one_request(monkeypatch):
    label = {"id": "pl", "songIds": ["existing"]}
    monkeypatch.setattr(main.labels, "_playlists", lambda **kw: [label])
    monkeypatch.setattr(main, "_existing_download_result", lambda *_: pytest.fail("library preflight on tap"))
    writes = []

    def attach(command):
        ids = command["data"]["songIdToAdd"]
        writes.append(ids)
        label["songIds"].extend(ids)

    monkeypatch.setattr(main.labels, "attach", attach)
    client = TestClient(main.app)
    body = {"op": "addMissing", "id": "pl", "songIds": ["existing", "new"], "jobs": [
        {"videoId": "video001", "playlistIds": ["pl", "previous"], "overrides": {"title": "First", "track": 1}},
        {"videoId": "video002", "playlistIds": ["pl"], "overrides": {"title": "Second", "track": 2}},
    ]}
    assert client.post("/library/label", json=body).json() == {"added": 1, "queued": 2}
    assert client.post("/library/label", json=body).json() == {"added": 0, "queued": 2}
    assert writes == [["new"]]
    jobs = store.list_jobs()
    assert sorted((job.videoId, job.overrides.track) for job in jobs) == [("video001", 1), ("video002", 2)]
    assert sorted(t["playlistId"] for t in store.list_job_targets()) == ["pl", "pl", "previous"]
    assert client.post("/library/label", json={**body, "songIds": []}).json() == {"added": 0, "queued": 2}


def test_bulk_save_rejects_invalid_member_before_queuing_anyone(monkeypatch):
    monkeypatch.setattr(main.labels, "_playlists", lambda **kw: pytest.fail("invalid request read library"))
    body = {"op": "addMissing", "id": "pl", "songIds": [], "jobs": [
        {"videoId": "video001", "playlistIds": ["pl"], "overrides": {}},
        {"videoId": "bad id", "playlistIds": ["pl"], "overrides": {}},
    ]}
    assert TestClient(main.app).post("/library/label", json=body).status_code == 400
    assert not store.list_jobs() and not store.list_job_targets()


def test_bulk_save_rolls_back_targets_if_any_job_fails(monkeypatch):
    ensure = store._ensure_job

    def fail_second(conn, video, *args):
        if video == "video002":
            raise RuntimeError("stop")
        return ensure(conn, video, *args)

    monkeypatch.setattr(store, "_ensure_job", fail_second)
    jobs = [main.LabelJob(videoId=key, playlistIds=["pl"], overrides=Overrides())
            for key in ("video001", "video002")]
    with pytest.raises(RuntimeError):
        store.add_label_jobs(jobs)
    assert not store.list_jobs() and not store.list_job_targets()
