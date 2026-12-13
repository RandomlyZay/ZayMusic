"""Bounded automatic retries for new download failures, and removal of
the account playlist-import routes/reconciliation from main."""

import asyncio
import threading
from datetime import datetime, timezone

import pytest
from fastapi.testclient import TestClient

from zayfetch import importer, main, store


@pytest.fixture(autouse=True)
def isolated(tmp_path, monkeypatch):
    monkeypatch.setenv("DATA_DIR", str(tmp_path / "data"))
    monkeypatch.setenv("MUSIC_DIR", str(tmp_path))
    monkeypatch.setenv("STAGING_DIR", str(tmp_path / "staging"))
    monkeypatch.setattr(main, "MUSIC_DIR", tmp_path)
    monkeypatch.setattr(main, "TOKEN", "")
    monkeypatch.setattr(main, "ensure_worker", lambda: None)
    monkeypatch.setattr(importer, "navidrome_search_songs", lambda *a, **k: [])
    store._CONN = None
    yield
    if store._CONN is not None:
        store._CONN.close()
        store._CONN = None


def _retry_row(job_id):
    conn = store.get_conn()
    row = conn.execute(
        "SELECT attempt_count, retry_available_at FROM jobs WHERE id=?", (job_id,)
    ).fetchone()
    return dict(row)


def _force_due(job_id):
    conn = store.get_conn()
    conn.execute(
        "UPDATE jobs SET retry_available_at='2000-01-01T00:00:00+00:00' WHERE id=?",
        (job_id,),
    )
    conn.commit()


def _restart():
    if store._CONN is not None:
        store._CONN.close()
    store._CONN = None
    store.get_conn()


def _failing_download(monkeypatch, calls):
    monkeypatch.setattr(main.downloader, "cookies_file", lambda: "/tmp/cookies.txt")

    def fail(video_id, **kwargs):
        calls.append(video_id)
        raise main.DownloadError("transient unavailable")

    monkeypatch.setattr(main.downloader, "download", fail)


def test_new_failure_schedules_retry_keeps_targets_and_never_duplicates(monkeypatch):
    calls = []
    _failing_download(monkeypatch, calls)
    job = store.create_job("video001")
    store.add_job_targets(job.id, ["pl-a"])
    main.run_job(store.next_queued())

    failed = store.get_job(job.id)
    assert failed.status == "failed" and failed.stage == "retry_wait"
    assert failed.error == "transient unavailable"
    row = _retry_row(job.id)
    assert row["attempt_count"] == 1 and row["retry_available_at"] is not None
    assert datetime.fromisoformat(row["retry_available_at"]) > datetime.now(timezone.utc)
    # Not due yet: no immediate second download, and saving the same song
    # again reuses this pending job instead of queueing a duplicate.
    assert store.next_queued() is None
    assert store.create_job("video001").id == job.id
    assert len(store.list_jobs()) == 1
    assert [t["playlistId"] for t in store.list_job_targets()] == ["pl-a"]

    _force_due(job.id)
    claimed = store.next_queued()
    assert claimed.id == job.id and claimed.status == "running"
    assert _retry_row(job.id)["retry_available_at"] is None
    assert [t["playlistId"] for t in store.list_job_targets()] == ["pl-a"]
    assert calls == ["video001"]  # still only the one real attempt so far


def test_retries_are_bounded_then_the_job_stays_failed(monkeypatch):
    calls = []
    _failing_download(monkeypatch, calls)
    job = store.create_job("video001")
    for attempt in range(store.MAX_ATTEMPTS):
        claimed = store.next_queued()
        assert claimed is not None and claimed.id == job.id
        main.run_job(claimed)
        if attempt < store.MAX_ATTEMPTS - 1:
            assert store.get_job(job.id).stage == "retry_wait"
            _force_due(job.id)
    done = store.get_job(job.id)
    assert done.status == "failed" and done.stage == "failed"
    assert _retry_row(job.id) == {"attempt_count": store.MAX_ATTEMPTS,
                                   "retry_available_at": None}
    assert calls == ["video001"] * store.MAX_ATTEMPTS
    assert store.promote_due_retries() == 0
    assert store.next_queued() is None


def test_scheduled_retry_survives_restart(monkeypatch):
    calls = []
    _failing_download(monkeypatch, calls)
    job = store.create_job("video001")
    store.add_job_targets(job.id, ["pl-a"])
    main.run_job(store.next_queued())
    assert store.get_job(job.id).stage == "retry_wait"

    _restart()
    assert store.resume_interrupted_jobs() == 0
    pending = store.get_job(job.id)
    assert pending.status == "failed" and pending.stage == "retry_wait"
    assert store.next_queued() is None  # backoff still respected after restart

    _force_due(job.id)
    assert store.next_queued().id == job.id
    assert [t["playlistId"] for t in store.list_job_targets()] == ["pl-a"]


def test_legacy_failures_and_cancelled_jobs_are_never_resurrected(monkeypatch):
    legacy = store.create_job("legacy")
    store.update_job(legacy.id, status="failed", error="old failure")
    cancelled = store.create_job("cancelled")
    store.update_job(cancelled.id, status="cancelled", error="cancelled")
    # Even an explicit schedule attempt cannot revive either.
    assert store.schedule_retry(legacy.id, "boom").status == "failed"
    assert _retry_row(legacy.id)["attempt_count"] == 0
    assert store.schedule_retry(cancelled.id, "boom").status == "cancelled"

    # A retry-pending job that the user cancels loses its schedule.
    pending = store.create_job("pending")
    assert store.next_queued().id == pending.id
    scheduled = store.schedule_retry(pending.id, "boom")
    assert scheduled.stage == "retry_wait" and scheduled.error == "boom"
    assert store.cancel_job(pending.id).status == "cancelled"
    assert _retry_row(pending.id)["retry_available_at"] is None

    _restart()
    assert store.resume_interrupted_jobs() == 0
    assert store.promote_due_retries() == 0
    assert store.next_queued() is None
    assert store.get_job(legacy.id).status == "failed"
    assert store.get_job(cancelled.id).status == "cancelled"
    assert store.get_job(pending.id).status == "cancelled"


def test_legacy_schema_rows_stay_failed_after_upgrade(tmp_path):
    import sqlite3

    data_dir = tmp_path / "data"
    data_dir.mkdir(parents=True, exist_ok=True)
    old_schema = store.SCHEMA.replace(
        "  heartbeat_at TEXT,\n  attempt_count INTEGER NOT NULL DEFAULT 0,\n"
        "  retry_available_at TEXT\n",
        "  heartbeat_at TEXT\n",
    )
    assert "retry_available_at" not in old_schema
    conn = sqlite3.connect(data_dir / "jobs.db")
    conn.executescript(old_schema)
    conn.execute(
        "INSERT INTO jobs (id, status, videoId, error, requested_at, finished_at) "
        "VALUES ('legacy-failed', 'failed', 'video001', 'old', '2000-01-01T00:00:00+00:00', "
        "'2000-01-01T00:00:00+00:00')")
    conn.execute(
        "INSERT INTO jobs (id, status, videoId, error, requested_at, finished_at) "
        "VALUES ('legacy-cancelled', 'cancelled', 'video002', 'cancelled', "
        "'2000-01-01T00:00:00+00:00', '2000-01-01T00:00:00+00:00')")
    conn.commit()
    conn.close()

    assert store.get_job("legacy-failed").status == "failed"
    assert _retry_row("legacy-failed") == {"attempt_count": 0, "retry_available_at": None}
    assert store.resume_interrupted_jobs() == 0
    assert store.promote_due_retries() == 0
    assert store.next_queued() is None
    assert store.get_job("legacy-cancelled").status == "cancelled"


def test_cancelled_download_gets_no_retry(monkeypatch):
    monkeypatch.setattr(main.downloader, "cookies_file", lambda: "/tmp/cookies.txt")

    def cancel(video_id, **kwargs):
        raise main.DownloadError("cancelled")

    monkeypatch.setattr(main.downloader, "download", cancel)
    job = store.create_job("video001")
    main.run_job(store.next_queued())
    result = store.get_job(job.id)
    assert result.status == "cancelled"
    assert _retry_row(job.id)["retry_available_at"] is None
    assert store.promote_due_retries() == 0
    assert store.next_queued() is None


def test_manually_retried_job_gets_a_fresh_retry_budget(monkeypatch):
    calls = []
    _failing_download(monkeypatch, calls)
    job = store.create_job("video001")
    for _ in range(store.MAX_ATTEMPTS):
        main.run_job(store.next_queued())
        _force_due(job.id)
    assert store.get_job(job.id).stage == "failed"
    retried = store.retry_job(job.id)
    assert retried.status == "queued"
    assert _retry_row(job.id)["attempt_count"] == 0
    main.run_job(store.next_queued())
    assert store.get_job(job.id).stage == "retry_wait"
    assert _retry_row(job.id)["attempt_count"] == 1


def test_reconcile_loop_keeps_other_work_without_import_reconciliation(monkeypatch):
    calls = []
    done = threading.Event()

    def record(name):
        def fn(*args, **kwargs):
            calls.append(name)
            if name == "resolve":
                done.set()
        return fn

    monkeypatch.setattr(importer, "reconcile_imports", record("imports"))
    monkeypatch.setattr(main.library, "reconcile_album_saves", record("albums"))
    monkeypatch.setattr(importer, "reconcile_job_targets", record("job_targets"))
    monkeypatch.setattr(main.labels, "purge", record("purge"))
    monkeypatch.setattr(main.labels, "resolve_pending", record("resolve"))

    async def run():
        task = asyncio.create_task(main.reconcile_loop())
        try:
            await asyncio.to_thread(done.wait, 5)
        finally:
            task.cancel()
            await asyncio.gather(task, return_exceptions=True)

    asyncio.run(run())
    assert done.is_set()
    assert calls == ["albums", "job_targets", "purge", "resolve"]


def test_pasted_link_resolve_still_works(monkeypatch):
    monkeypatch.setattr(
        main.downloader, "extract_info",
        lambda url: {"id": "vid12345678", "title": "Song",
                     "channel": "Artist", "duration": 180},
    )
    response = TestClient(main.app).get(
        "/resolve", params={"url": "https://www.youtube.com/watch?v=vid12345678"})
    assert response.status_code == 200
    body = response.json()
    assert body["kind"] == "video"
    assert body["candidates"][0]["videoId"] == "vid12345678"
