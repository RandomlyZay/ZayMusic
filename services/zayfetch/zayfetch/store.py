"""SQLite job queue. One file, no ORM (§5)."""

from __future__ import annotations

import json
import os
import sqlite3
import threading
import unicodedata
import uuid
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

from .models import FetchJob, ImportTrack, JobResult, LabelJob, Overrides

_LOCK = threading.Lock()
_CONN: sqlite3.Connection | None = None

SCHEMA = """
CREATE TABLE IF NOT EXISTS jobs (
  id TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  videoId TEXT NOT NULL,
  identity_key TEXT,
  url TEXT,
  overrides_json TEXT,
  progress REAL NOT NULL DEFAULT 0,
  stage TEXT NOT NULL DEFAULT 'queued',
  error TEXT,
  requested_at TEXT NOT NULL,
  started_at TEXT,
  finished_at TEXT,
  result_json TEXT,
  heartbeat_at TEXT,
  attempt_count INTEGER NOT NULL DEFAULT 0,
  retry_available_at TEXT
);
CREATE INDEX IF NOT EXISTS idx_jobs_status ON jobs(status);
CREATE INDEX IF NOT EXISTS idx_jobs_requested ON jobs(requested_at DESC);

CREATE TABLE IF NOT EXISTS imports (
  id TEXT PRIMARY KEY,
  ytm_playlist_id TEXT NOT NULL,
  name TEXT NOT NULL,
  navidrome_playlist_id TEXT,
  sync_pending INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_imports_ytm ON imports(ytm_playlist_id);

CREATE TABLE IF NOT EXISTS import_items (
  id TEXT PRIMARY KEY,
  import_id TEXT NOT NULL,
  position INTEGER NOT NULL,
  video_id TEXT NOT NULL,
  title TEXT NOT NULL,
  artist TEXT NOT NULL DEFAULT '',
  album TEXT NOT NULL DEFAULT '',
  duration_sec REAL NOT NULL DEFAULT 0,
  song_id TEXT,
  status TEXT NOT NULL DEFAULT 'pending',
  job_id TEXT,
  error TEXT,
  updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_import_items_import ON import_items(import_id, position);
CREATE INDEX IF NOT EXISTS idx_import_items_video ON import_items(import_id, video_id);
CREATE TABLE IF NOT EXISTS import_exclusions (
  source TEXT NOT NULL,
  video_id TEXT NOT NULL,
  PRIMARY KEY (source, video_id)
);

CREATE TABLE IF NOT EXISTS album_saves (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  artist TEXT NOT NULL DEFAULT '',
  album_id TEXT,
  created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS job_playlist_targets (
  job_id TEXT NOT NULL,
  playlist_id TEXT NOT NULL,
  created_at TEXT NOT NULL,
  PRIMARY KEY (job_id, playlist_id)
);
"""


def _now() -> str:
    return datetime.now(timezone.utc).isoformat()


# Bounded automatic retries for *new* download failures: the initial try
# plus MAX_ATTEMPTS - 1 retries, each waiting longer than the last. The
# count and due time live on the job row, so a scheduled retry survives a
# restart; a manual retry (retry_job) resets both. Cancelled jobs are
# never scheduled, and rows that were already failed before the retry
# columns existed carry retry_available_at=NULL and stay failed forever
# unless the user retries them by hand.
MAX_ATTEMPTS = 4
RETRY_BASE_SECONDS = 30
RETRY_MAX_SECONDS = 1800


def retry_delay(attempts: int) -> float:
    """Backoff after `attempts` failed tries: 30s, 2m, 8m, ... capped."""
    if attempts < 1:
        return float(RETRY_BASE_SECONDS)
    return float(min(RETRY_MAX_SECONDS, RETRY_BASE_SECONDS * 4 ** (attempts - 1)))


def _data_dir() -> Path:
    return Path(os.environ.get("DATA_DIR", "/data"))


def _db_path() -> Path:
    return _data_dir() / "jobs.db"


def get_conn() -> sqlite3.Connection:
    global _CONN
    if _CONN is None:
        _data_dir().mkdir(parents=True, exist_ok=True)
        _CONN = sqlite3.connect(_db_path(), check_same_thread=False)
        _CONN.row_factory = sqlite3.Row
        _CONN.execute("PRAGMA journal_mode=WAL").fetchone()
        _CONN.executescript(SCHEMA)
        if not any(row["name"] == "sync_pending" for row in _CONN.execute("PRAGMA table_info(imports)")):
            _CONN.execute("ALTER TABLE imports ADD COLUMN sync_pending INTEGER NOT NULL DEFAULT 0")
        columns = {row["name"] for row in _CONN.execute("PRAGMA table_info(jobs)")}
        if "identity_key" not in columns:
            _CONN.execute("ALTER TABLE jobs ADD COLUMN identity_key TEXT")
            for row in _CONN.execute("SELECT id, overrides_json, result_json FROM jobs").fetchall():
                metadata = json.loads(row["overrides_json"] or row["result_json"] or "{}")
                _CONN.execute("UPDATE jobs SET identity_key=? WHERE id=?",
                              (song_identity(metadata.get("title"), metadata.get("artist")), row["id"]))
        # Automatic-retry columns. Pre-existing rows keep the defaults
        # (attempt_count=0, retry_available_at=NULL), which is exactly what
        # keeps legacy failures from ever being resurrected: only a failure
        # scheduled through schedule_retry() carries a retry time.
        if "attempt_count" not in columns:
            _CONN.execute("ALTER TABLE jobs ADD COLUMN attempt_count INTEGER NOT NULL DEFAULT 0")
        if "retry_available_at" not in columns:
            _CONN.execute("ALTER TABLE jobs ADD COLUMN retry_available_at TEXT")
        _CONN.execute("CREATE INDEX IF NOT EXISTS idx_jobs_retry ON jobs(status, retry_available_at)")
        _CONN.execute("CREATE INDEX IF NOT EXISTS idx_jobs_video ON jobs(videoId, status)")
        _CONN.execute("CREATE INDEX IF NOT EXISTS idx_jobs_identity ON jobs(identity_key, status)")
        _CONN.commit()
    return _CONN


def _row_to_job(row: sqlite3.Row) -> FetchJob:
    overrides = None
    if row["overrides_json"]:
        try:
            overrides = Overrides.model_validate(json.loads(row["overrides_json"]))
        except Exception:
            overrides = None
    result = None
    if row["result_json"]:
        try:
            result = JobResult.model_validate(json.loads(row["result_json"]))
        except Exception:
            result = None
    return FetchJob(
        id=row["id"],
        status=row["status"],
        videoId=row["videoId"],
        url=row["url"],
        requestedAt=row["requested_at"],
        startedAt=row["started_at"],
        finishedAt=row["finished_at"],
        progress=row["progress"],
        stage=row["stage"],
        error=row["error"],
        overrides=overrides,
        result=result,
    )


def song_identity(title: str | None, artist: str | None) -> str | None:
    """Conservative recording identity: keep version/remix/live qualifiers."""
    def normalize(value: str | None) -> str:
        return " ".join(unicodedata.normalize("NFKC", value or "").casefold().split())
    title, artist = normalize(title), normalize(artist)
    return json.dumps([title, artist], ensure_ascii=False) if title and artist else None


def _find_reusable_job(conn: sqlite3.Connection, video_id: str, overrides: Overrides | None,
                       *, exclude_id: str = "", completed_only: bool = False) -> FetchJob | None:
    identity = song_identity(overrides.title, overrides.artist) if overrides else None
    if completed_only:
        condition = "status IN ('done')"
    else:
        # A failed job with a scheduled retry is still the live attempt for
        # this recording: reusing it (instead of inserting a second row)
        # is what stops a re-save during the backoff from duplicating the
        # download, and keeps its playlist targets attached. Terminal
        # failures (retry_available_at IS NULL) are not reusable.
        condition = ("(status IN ('queued', 'running', 'done') "
                     "OR (status = 'failed' AND retry_available_at IS NOT NULL))")
    rows = conn.execute(
        f"SELECT * FROM jobs WHERE (videoId=? OR identity_key=?) AND id!=? AND {condition} "
        "ORDER BY CASE status WHEN 'running' THEN 0 WHEN 'queued' THEN 1 "
        "WHEN 'failed' THEN 2 ELSE 3 END, requested_at DESC",
        (video_id, identity, exclude_id),
    ).fetchall()
    for row in rows:
        job = _row_to_job(row)
        if job.status in ("queued", "running"):
            return job
        if job.status == "failed" and "retry_available_at" in row.keys() \
                and row["retry_available_at"] is not None:
            return job
        if job.result and job.result.path:
            root = Path(os.environ.get("MUSIC_DIR", "/music")).resolve()
            path = (root / job.result.path).resolve()
            if path.is_relative_to(root) and path.is_file():
                return job
    return None


def find_reusable_job(video_id: str, overrides: Overrides | None = None, *,
                      exclude_id: str = "", completed_only: bool = False) -> FetchJob | None:
    with _LOCK:
        return _find_reusable_job(get_conn(), video_id, overrides,
                                  exclude_id=exclude_id, completed_only=completed_only)


def create_job(videoId: str, url: str | None = None,
               overrides: Overrides | None = None, *, existing_result: JobResult | None = None,
               targets: list[str] | None = None) -> FetchJob:
    with _LOCK, get_conn() as conn:
        job_id = _ensure_job(conn, videoId, url, overrides, existing_result)
        if targets:
            _add_targets(conn, job_id, targets)
        return _row_to_job(conn.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone())


def _ensure_job(conn, videoId, url, overrides, existing_result=None) -> str:
    """Caller owns the lock and transaction, also used by batched imports."""
    reusable = _find_reusable_job(conn, videoId, overrides)
    if reusable:
        return reusable.id
    job_id = uuid.uuid4().hex[:12]
    identity = song_identity(overrides.title, overrides.artist) if overrides else None
    if not identity and existing_result:
        identity = song_identity(existing_result.title, existing_result.artist)
    now = _now()
    conn.execute(
        "INSERT INTO jobs (id, status, videoId, identity_key, url, overrides_json, progress, stage, "
        "requested_at, finished_at, result_json) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        (
            job_id,
            "done" if existing_result else "queued",
            videoId,
            identity,
            url,
            overrides.model_dump_json(exclude_none=True) if overrides else None,
            1 if existing_result else 0,
            "existing" if existing_result else "queued",
            now,
            now if existing_result else None,
            existing_result.model_dump_json() if existing_result else None,
        ),
    )
    return job_id


def get_job(job_id: str) -> FetchJob | None:
    with _LOCK:
        conn = get_conn()
        row = conn.execute("SELECT * FROM jobs WHERE id = ?", (job_id,)).fetchone()
    return _row_to_job(row) if row else None


def _add_targets(conn, job_id, playlist_ids):
    now = _now()
    conn.executemany(
        "INSERT OR IGNORE INTO job_playlist_targets (job_id, playlist_id, created_at) VALUES (?, ?, ?)",
        [(job_id, playlist_id, now) for playlist_id in playlist_ids],
    )


def add_job_targets(job_id: str, playlist_ids: list[str]) -> None:
    """Record that this job's song should end up in these playlists."""
    if playlist_ids:
        with _LOCK, get_conn() as conn:
            _add_targets(conn, job_id, playlist_ids)


def add_label_jobs(jobs: list[LabelJob]) -> None:
    """Persist every job and its targets together. The worker checks the
    library before downloading, including for a queued album of new songs."""
    with _LOCK, get_conn() as conn:
        for job in jobs:
            job_id = _ensure_job(conn, job.videoId, None, job.overrides)
            _add_targets(conn, job_id, job.playlistIds)


def list_job_targets() -> list[dict]:
    """Pending playlist targets joined with their job's status."""
    with _LOCK:
        conn = get_conn()
        rows = conn.execute(
            "SELECT t.job_id AS jobId, t.playlist_id AS playlistId, t.created_at AS createdAt, "
            "j.status AS jobStatus FROM job_playlist_targets t "
            "LEFT JOIN jobs j ON j.id = t.job_id ORDER BY t.created_at"
        ).fetchall()
    return [dict(row) for row in rows]


def delete_job_target(job_id: str, playlist_id: str) -> None:
    with _LOCK:
        conn = get_conn()
        conn.execute(
            "DELETE FROM job_playlist_targets WHERE job_id = ? AND playlist_id = ?",
            (job_id, playlist_id),
        )
        conn.commit()



def list_jobs(limit: int = 50) -> list[FetchJob]:
    with _LOCK:
        conn = get_conn()
        rows = conn.execute(
            # Keep all attempts for import references, but show each source once.
            "SELECT * FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY videoId ORDER BY "
            "CASE status WHEN 'running' THEN 0 WHEN 'queued' THEN 1 ELSE 2 END, "
            "COALESCE(finished_at, started_at, requested_at) DESC) AS attempt FROM jobs) "
            "WHERE attempt=1 ORDER BY CASE status WHEN 'running' THEN 0 WHEN 'queued' THEN 1 "
            "WHEN 'failed' THEN 2 ELSE 3 END, requested_at DESC LIMIT ?", (limit,)
        ).fetchall()
    return [_row_to_job(r) for r in rows]


def label_job(video_id: str, title: str, artist: str) -> FetchJob | None:
    """Resolve the selected preview with the same identity used by job reuse.

    A failed download of a different upload cannot fail this selection.
    A scheduled retry still owns its targets until it succeeds or gives up.
    """
    with _LOCK:
        row = get_conn().execute(
            """SELECT * FROM jobs WHERE videoId=? OR
               (identity_key=? AND (status IN ('running','queued','done') OR retry_available_at IS NOT NULL))
               ORDER BY CASE WHEN status IN ('running','queued') OR retry_available_at IS NOT NULL THEN 0
                             WHEN status='done' THEN 1 ELSE 2 END, requested_at DESC LIMIT 1""",
            (video_id, song_identity(title, artist)),
        ).fetchone()
    return _row_to_job(row) if row else None


def find_active_job(video_id: str) -> FetchJob | None:
    """Most recent queued/running job for a video, so imports never double-queue."""
    with _LOCK:
        conn = get_conn()
        row = conn.execute(
            "SELECT * FROM jobs WHERE videoId = ? AND (status IN ('queued', 'running') "
            "OR (status = 'failed' AND retry_available_at IS NOT NULL)) "
            "ORDER BY requested_at DESC LIMIT 1",
            (video_id,),
        ).fetchone()
    return _row_to_job(row) if row else None


def resume_interrupted_jobs() -> int:
    """Startup only. No previous worker survives a service restart."""
    with _LOCK, get_conn() as conn:
        return conn.execute(
            "UPDATE jobs SET status='queued', stage='queued', progress=0, error=NULL, "
            "started_at=NULL, finished_at=NULL, heartbeat_at=NULL, retry_available_at=NULL "
            "WHERE status='running'"
        ).rowcount


def schedule_retry(job_id: str, error: str, *, now: datetime | None = None) -> FetchJob | None:
    """Record one failed attempt; schedule the next one or finish for good.

    Only an in-progress job (queued/running) can be scheduled, so a
    cancelled, done, already-failed or legacy job is returned untouched
    and can never be resurrected here. The same row keeps its id, so
    pending playlist targets stay attached across every retry.
    """
    with _LOCK:
        conn = get_conn()
        row = conn.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
        if row is None:
            return None
        if row["status"] not in ("queued", "running") or error == "cancelled":
            return _row_to_job(row)
        attempts = int(row["attempt_count"] or 0) + 1
        moment = now or datetime.now(timezone.utc)
        if attempts >= MAX_ATTEMPTS:
            retry_at, stage = None, "failed"
        else:
            retry_at = (moment + timedelta(seconds=retry_delay(attempts))).isoformat()
            stage = "retry_wait"
        conn.execute(
            "UPDATE jobs SET status='failed', error=?, stage=?, attempt_count=?, "
            "retry_available_at=?, finished_at=? WHERE id=? AND status IN ('queued', 'running')",
            (error, stage, attempts, retry_at, moment.isoformat(), job_id),
        )
        conn.commit()
    return get_job(job_id)


def _promote_due_retries(conn: sqlite3.Connection, now: str) -> int:
    """Requeue failed jobs whose backoff has elapsed. Caller holds _LOCK.

    A due retry is dropped (schedule cleared, targets handed over) when
    another queued/running/finished job already covers the recording, so
    promotion can never start a duplicate download.
    """
    rows = conn.execute(
        "SELECT * FROM jobs WHERE status='failed' AND retry_available_at IS NOT NULL "
        "AND retry_available_at <= ? ORDER BY retry_available_at ASC, requested_at ASC",
        (now,),
    ).fetchall()
    promoted = 0
    for row in rows:
        reusable = _find_reusable_job(
            conn, row["videoId"], _row_to_job(row).overrides, exclude_id=row["id"])
        if reusable:
            conn.execute(
                "INSERT OR IGNORE INTO job_playlist_targets (job_id, playlist_id, created_at) "
                "SELECT ?, playlist_id, created_at FROM job_playlist_targets WHERE job_id=?",
                (reusable.id, row["id"]),
            )
            conn.execute("DELETE FROM job_playlist_targets WHERE job_id=?", (row["id"],))
            conn.execute(
                "UPDATE jobs SET retry_available_at=NULL WHERE id=? AND status='failed'",
                (row["id"],),
            )
            continue
        promoted += conn.execute(
            "UPDATE jobs SET status='queued', stage='queued', progress=0, error=NULL, "
            "started_at=NULL, finished_at=NULL, heartbeat_at=NULL, retry_available_at=NULL "
            "WHERE id=? AND status='failed' AND retry_available_at IS NOT NULL "
            "AND retry_available_at <= ?",
            (row["id"], now),
        ).rowcount
    return promoted


def promote_due_retries(*, now: datetime | None = None) -> int:
    """Public wrapper (startup/tests); next_queued promotes inline too."""
    moment = (now or datetime.now(timezone.utc)).isoformat()
    with _LOCK, get_conn() as conn:
        return _promote_due_retries(conn, moment)


def next_queued() -> FetchJob | None:
    """Atomically claim one recording, preferring explicit label saves to bulk imports."""
    now = _now()
    with _LOCK, get_conn() as conn:
        _promote_due_retries(conn, now)
        row = conn.execute("""
            UPDATE jobs SET status='running', started_at=?, heartbeat_at=?, retry_available_at=NULL
            WHERE id=(
                SELECT q.id FROM jobs q
                WHERE q.status='queued'
                AND (q.retry_available_at IS NULL OR q.retry_available_at <= ?)
                AND NOT EXISTS (
                    SELECT 1 FROM jobs r WHERE r.status='running'
                    AND (r.videoId=q.videoId OR r.identity_key=q.identity_key)
                )
                ORDER BY EXISTS (SELECT 1 FROM job_playlist_targets t WHERE t.job_id=q.id) DESC,
                         q.requested_at ASC, q.rowid ASC
                LIMIT 1
            )
            RETURNING *
        """, (now, now, now)).fetchone()
    return _row_to_job(row) if row else None


def update_job(
    job_id: str,
    *,
    status: str | None = None,
    progress: float | None = None,
    stage: str | None = None,
    error: str | None = None,
    result: JobResult | None = None,
    heartbeat: bool = False,
) -> FetchJob | None:
    sets: list[str] = []
    vals: list[Any] = []
    if status is not None:
        sets.append("status = ?")
        vals.append(status)
        # Any explicit transition is terminal/manual: never leave a stale
        # retry schedule behind for it to resurrect from. Scheduled
        # retries bypass update_job (see schedule_retry).
        sets.append("retry_available_at = NULL")
        if status in ("done", "failed", "cancelled"):
            sets.append("finished_at = ?")
            vals.append(_now())
    if progress is not None:
        sets.append("progress = ?")
        vals.append(max(0.0, min(1.0, progress)))
    if stage is not None:
        sets.append("stage = ?")
        vals.append(stage)
    if error is not None:
        sets.append("error = ?")
        vals.append(error)
    if result is not None:
        sets.append("result_json = ?")
        vals.append(result.model_dump_json())
        sets.append("identity_key = COALESCE(identity_key, ?)")
        vals.append(song_identity(result.title, result.artist))
    if heartbeat:
        sets.append("heartbeat_at = ?")
        vals.append(_now())
    if not sets:
        return get_job(job_id)
    vals.append(job_id)
    with _LOCK:
        conn = get_conn()
        conn.execute(f"UPDATE jobs SET {', '.join(sets)} WHERE id = ?", vals)
        conn.commit()
    return get_job(job_id)


def retry_job(job_id: str) -> FetchJob | None:
    with _LOCK:
        conn = get_conn()
        row = conn.execute("SELECT * FROM jobs WHERE id=?", (job_id,)).fetchone()
        job = _row_to_job(row) if row else None
        if not job or job.status not in ("failed", "cancelled"):
            return job
        reusable = _find_reusable_job(conn, job.videoId, job.overrides, exclude_id=job.id)
        if reusable:
            return reusable
        conn.execute(
            "UPDATE jobs SET status='queued', progress=0, stage='queued', error=NULL, "
            "started_at=NULL, finished_at=NULL, heartbeat_at=NULL, "
            "attempt_count=0, retry_available_at=NULL WHERE id=?",
            (job_id,),
        )
        conn.commit()
    return get_job(job_id)


def cancel_job(job_id: str) -> FetchJob | None:
    job = get_job(job_id)
    if not job:
        return None
    # A retry-pending job reads as "failed": cancelling it must also clear
    # its schedule (update_job does), or the retry would resurrect it.
    retry_pending = False
    if job.status == "failed":
        with _LOCK:
            row = get_conn().execute(
                "SELECT retry_available_at FROM jobs WHERE id=?", (job_id,)).fetchone()
            retry_pending = bool(row and row["retry_available_at"] is not None)
    if job.status in ("queued", "running") or retry_pending:
        update_job(job_id, status="cancelled", error="cancelled by user", stage="cancelled")
    return get_job(job_id)


def delete_job(job_id: str) -> bool:
    with _LOCK:
        conn = get_conn()
        cur = conn.execute("DELETE FROM jobs WHERE id = ?", (job_id,))
        conn.commit()
        return cur.rowcount > 0


def requeue_stale_heartbeats(max_age_sec: int = 60) -> int:
    """Mark running jobs with no heartbeat for max_age_sec as failed (§9.6)."""
    with _LOCK:
        conn = get_conn()
        cur = conn.execute(
            "UPDATE jobs SET status='failed', error='heartbeat timeout', finished_at=?, "
            "retry_available_at=NULL "
            "WHERE status='running' AND (heartbeat_at IS NULL OR "
            "julianday('now') - julianday(heartbeat_at) > ?)",
            (_now(), max_age_sec / 86400.0),
        )
        conn.commit()
        return cur.rowcount


# ---------------------------------------------------------------------------
# YouTube Music playlist imports
# ---------------------------------------------------------------------------


def _row_to_import(row: sqlite3.Row) -> dict[str, Any]:
    return {
        "id": row["id"],
        "ytmPlaylistId": row["ytm_playlist_id"],
        "name": row["name"],
        "playlistId": row["navidrome_playlist_id"],
        "syncPending": bool(row["sync_pending"]),
        "createdAt": row["created_at"],
        "updatedAt": row["updated_at"],
    }


def _row_to_import_item(row: sqlite3.Row) -> dict[str, Any]:
    return {
        "videoId": row["video_id"],
        "title": row["title"],
        "artist": row["artist"],
        "album": row["album"],
        "durationSec": row["duration_sec"],
        "position": row["position"],
        "status": row["status"],
        "songId": row["song_id"],
        "jobId": row["job_id"],
        "error": row["error"],
    }


def create_import(
    *, ytm_playlist_id: str, name: str, navidrome_playlist_id: str | None = None
) -> dict[str, Any]:
    import_id = uuid.uuid4().hex[:12]
    now = _now()
    with _LOCK:
        conn = get_conn()
        conn.execute(
            "INSERT INTO imports (id, ytm_playlist_id, name, navidrome_playlist_id, created_at, updated_at) "
            "VALUES (?, ?, ?, ?, ?, ?)",
            (import_id, ytm_playlist_id, name, navidrome_playlist_id, now, now),
        )
        conn.commit()
    return get_import(import_id)  # type: ignore[return-value]


def get_import(import_id: str) -> dict[str, Any] | None:
    with _LOCK:
        conn = get_conn()
        row = conn.execute("SELECT * FROM imports WHERE id = ?", (import_id,)).fetchone()
    return _row_to_import(row) if row else None


def get_import_by_ytm(ytm_playlist_id: str) -> dict[str, Any] | None:
    with _LOCK:
        conn = get_conn()
        row = conn.execute(
            "SELECT * FROM imports WHERE ytm_playlist_id = ?", (ytm_playlist_id,)
        ).fetchone()
    return _row_to_import(row) if row else None


def list_imports() -> list[dict[str, Any]]:
    with _LOCK:
        conn = get_conn()
        rows = conn.execute("SELECT * FROM imports ORDER BY created_at DESC").fetchall()
    return [_row_to_import(r) for r in rows]


def update_import(import_id: str, **fields: Any) -> dict[str, Any] | None:
    columns = {
        "name": "name",
        "navidrome_playlist_id": "navidrome_playlist_id",
        "playlistId": "navidrome_playlist_id",
        "sync_pending": "sync_pending",
    }
    with _LOCK:
        conn = get_conn()
        sets: list[str] = ["updated_at = ?"]
        vals: list[Any] = [_now()]
        for key, value in fields.items():
            column = columns.get(key)
            if column is None:
                continue
            sets.append(f"{column} = ?")
            vals.append(value)
        vals.append(import_id)
        conn.execute(f"UPDATE imports SET {', '.join(sets)} WHERE id = ?", vals)
        conn.commit()
    return get_import(import_id)


def delete_import(import_id: str) -> bool:
    with _LOCK:
        conn = get_conn()
        conn.execute("DELETE FROM import_items WHERE import_id = ?", (import_id,))
        cur = conn.execute("DELETE FROM imports WHERE id = ?", (import_id,))
        conn.commit()
        return cur.rowcount > 0


def preserve_import_exclusions(row: dict, song_ids: set[str]) -> None:
    """Keep deliberate removals when a label or its whole import is recreated."""
    if not song_ids:
        return
    with _LOCK, get_conn() as conn:
        removed = [(row["ytmPlaylistId"], video) for video, song in conn.execute(
            "SELECT video_id, song_id FROM import_items WHERE import_id=?", (row["id"],))
            if song in song_ids]
        conn.executemany("INSERT OR IGNORE INTO import_exclusions VALUES (?,?)", removed)


def import_exclusions(source: str) -> set[str]:
    with _LOCK:
        return {r[0] for r in get_conn().execute(
            "SELECT video_id FROM import_exclusions WHERE source=?", (source,))}


def seed_import_items(import_id: str, tracks: list[ImportTrack]) -> None:
    """One transaction for a complete pull, no transaction for a no-op."""
    known = {item["videoId"]: item for item in list_import_items(import_id)}
    row = get_import(import_id)
    if not row:
        return
    seen = import_exclusions(row["ytmPlaylistId"])
    additions, edits = [], []
    now = _now()
    for track in tracks:
        if track.videoId in seen:
            continue
        seen.add(track.videoId)
        item = known.get(track.videoId)
        if item is None:
            additions.append((uuid.uuid4().hex[:12], import_id, track.position, track.videoId,
                              track.title, track.artist, track.album, track.durationSec, now))
        elif item["position"] != track.position or item["status"] == "failed":
            retry = item["status"] == "failed"
            edits.append((track.position, "pending" if retry else item["status"],
                          None if retry else item["jobId"], None if retry else item["error"],
                          now, import_id, track.videoId))
    if not additions and not edits:
        return
    with _LOCK, get_conn() as conn:
        conn.executemany("INSERT INTO import_items "
                         "(id, import_id, position, video_id, title, artist, album, duration_sec, updated_at) "
                         "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", additions)
        conn.executemany("UPDATE import_items SET position=?, status=?, job_id=?, error=?, updated_at=? "
                         "WHERE import_id=? AND video_id=?", edits)
        conn.execute("UPDATE imports SET sync_pending=1, updated_at=? WHERE id=?", (now, import_id))


def apply_import_updates(import_id: str, updates: dict[str, tuple], queued: dict[str, Overrides]) -> None:
    """Commit item state and job ids together, never while resolving a network request."""
    if not updates and not queued:
        return
    now = _now()
    with _LOCK, get_conn() as conn:
        for video, overrides in queued.items():
            updates[video] = ("downloading", None, _ensure_job(conn, video, None, overrides), None)
        conn.executemany("UPDATE import_items SET status=?, song_id=?, job_id=?, error=?, updated_at=? "
                         "WHERE import_id=? AND video_id=?",
                         [(*value, now, import_id, video) for video, value in updates.items()])
        if any(value[0] == "done" for value in updates.values()):
            conn.execute("UPDATE imports SET sync_pending=1, updated_at=? WHERE id=?", (now, import_id))


def add_import_item(
    import_id: str,
    *,
    video_id: str,
    title: str,
    artist: str = "",
    album: str = "",
    duration_sec: float = 0.0,
    position: int = 0,
    status: str = "pending",
    song_id: str | None = None,
    job_id: str | None = None,
) -> None:
    with _LOCK:
        conn = get_conn()
        if conn.execute("SELECT 1 FROM import_items WHERE import_id=? AND video_id=?",
                        (import_id, video_id)).fetchone():
            return
        conn.execute(
            "INSERT INTO import_items (id, import_id, position, video_id, title, artist, album, "
            "duration_sec, song_id, status, job_id, updated_at) "
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            (
                uuid.uuid4().hex[:12],
                import_id,
                position,
                video_id,
                title,
                artist,
                album,
                duration_sec,
                song_id,
                status,
                job_id,
                _now(),
            ),
        )
        conn.commit()


def list_import_items(import_id: str) -> list[dict[str, Any]]:
    with _LOCK:
        conn = get_conn()
        rows = conn.execute(
            "SELECT * FROM (SELECT *, ROW_NUMBER() OVER (PARTITION BY video_id ORDER BY "
            "CASE status WHEN 'done' THEN 0 WHEN 'downloading' THEN 1 WHEN 'failed' THEN 2 ELSE 3 END, "
            "position ASC) AS duplicate FROM import_items WHERE import_id=?) "
            "WHERE duplicate=1 ORDER BY position ASC", (import_id,)
        ).fetchall()
    return [_row_to_import_item(r) for r in rows]


def song_videos() -> dict[str, str]:
    """Link previews to their indexed copies in one read, including single saves."""
    with _LOCK:
        rows = get_conn().execute("""
            SELECT video_id, song_id FROM import_items WHERE song_id IS NOT NULL
            UNION ALL
            SELECT videoId, json_extract(result_json, '$.songId') FROM jobs
            WHERE status='done' AND json_valid(result_json)
        """).fetchall()
    return {video: song for video, song in rows if video and song}


def video_for_song(song_id: str) -> str | None:
    """The exact YouTube video a library song came from, when it was imported."""
    if not song_id:
        return None
    with _LOCK:
        conn = get_conn()
        row = conn.execute(
            "SELECT video_id FROM import_items WHERE song_id = ? "
            "ORDER BY updated_at DESC LIMIT 1", (song_id,)
        ).fetchone()
    return row["video_id"] if row else None


def update_import_item(item_id: str, **fields: Any) -> None:
    columns = {
        "status": "status",
        "song_id": "song_id",
        "songId": "song_id",
        "job_id": "job_id",
        "jobId": "job_id",
        "error": "error",
    }
    sets: list[str] = ["updated_at = ?"]
    vals: list[Any] = [_now()]
    for key, value in fields.items():
        column = columns.get(key)
        if column is None:
            continue
        sets.append(f"{column} = ?")
        vals.append(value)
    with _LOCK:
        conn = get_conn()
        conn.execute(f"UPDATE import_items SET {', '.join(sets)} WHERE id = ?", [*vals, item_id])
        conn.commit()


def set_import_item_by_video(import_id: str, video_id: str, **fields: Any) -> None:
    columns = {
        "status": "status",
        "song_id": "song_id",
        "songId": "song_id",
        "job_id": "job_id",
        "jobId": "job_id",
        "error": "error",
        "position": "position",
    }
    with _LOCK:
        conn = get_conn()
        row = conn.execute(
            "SELECT id FROM import_items WHERE import_id = ? AND video_id = ?", (import_id, video_id)
        ).fetchone()
        if row is None:
            return
        item_id = row["id"]
        sets: list[str] = ["updated_at = ?"]
        vals: list[Any] = [_now()]
        for key, value in fields.items():
            column = columns.get(key)
            if column is None:
                continue
            sets.append(f"{column} = ?")
            vals.append(value)
        # Repair legacy duplicate records together; leaving one pending causes an
        # endless re-download loop on every reconciliation tick.
        conn.execute(f"UPDATE import_items SET {', '.join(sets)} WHERE import_id=? AND video_id=?",
                     [*vals, import_id, video_id])
        conn.commit()


# --- album saves: "save this YTM album" intents, starred once indexed ---


def create_album_save(title: str, artist: str) -> dict[str, Any]:
    with _LOCK:
        conn = get_conn()
        row = conn.execute(
            "SELECT * FROM album_saves WHERE title = ? AND artist = ? AND album_id IS NULL",
            (title, artist),
        ).fetchone()
        if row:
            return dict(row)
        save_id = uuid.uuid4().hex[:12]
        conn.execute(
            "INSERT INTO album_saves (id, title, artist, created_at) VALUES (?, ?, ?, ?)",
            (save_id, title, artist, _now()),
        )
        conn.commit()
        return dict(conn.execute("SELECT * FROM album_saves WHERE id = ?", (save_id,)).fetchone())


def pending_album_saves() -> list[dict[str, Any]]:
    with _LOCK:
        conn = get_conn()
        rows = conn.execute(
            "SELECT * FROM album_saves WHERE album_id IS NULL ORDER BY created_at"
        ).fetchall()
    return [dict(r) for r in rows]


def finish_album_save(save_id: str, album_id: str) -> None:
    with _LOCK:
        conn = get_conn()
        conn.execute("UPDATE album_saves SET album_id = ? WHERE id = ?", (album_id, save_id))
        conn.commit()


def delete_album_save(save_id: str) -> None:
    with _LOCK:
        conn = get_conn()
        conn.execute("DELETE FROM album_saves WHERE id = ?", (save_id,))
        conn.commit()
