"""ZayFetch FastAPI service (§8.3)."""

from __future__ import annotations

import asyncio
import logging
import os
import re
import shutil
import subprocess
import threading
import time
from concurrent.futures import FIRST_COMPLETED, Future, ThreadPoolExecutor, wait
from contextlib import asynccontextmanager
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

import httpx
from fastapi import Body, Depends, FastAPI, Header, HTTPException, Query, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse, Response, StreamingResponse
from pydantic import ValidationError
from starlette.concurrency import run_in_threadpool

from . import catalog, discovery, downloader, importer, loudness, mover, ranking, session, store, tagger
from . import album_order, artists, followed_artists, library, labels
from . import search_jobs
from . import iphone_audio, preview as previews, preview_audio
from .downloader import DownloadError, ytdlp_cmd
from .models import (
    Candidate,
    Correction,
    FetchJob,
    HealthResponse,
    JobResponse,
    JobResult,
    LabelJob,
    JobsResponse,
    MetadataCandidate,
    MetadataLookupResponse,
    OkResponse,
    Overrides,
    PreviewWarmRequest,
    AlbumSaveRequest,
    RadioResponse,
    ResolveResponse,
    SearchResponse,
    SongTagsRequest,
    SongTagsResponse,
    SuggestResponse,
    AlbumResponse,
    AlbumResult,
    ArtistResponse,
    ArtistResult,
    SearchOrderItem,
    Thumbnail,
)
from .ranking import album_score, is_album_intent, parse_views, rank

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s")
log = logging.getLogger("zayfetch")
# HTTP request lines can contain signed media URLs.
logging.getLogger("httpx").setLevel(logging.WARNING)


@asynccontextmanager
async def _lifespan(app):
    with labels.database(keep_journal=True):
        await _startup()
        try:
            yield
        finally:
            await _shutdown_audio()


app = FastAPI(title="ZayFetch", version="0.1.0", lifespan=_lifespan)

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_methods=["*"],
    allow_headers=["*"],
)

TOKEN = os.environ.get("ZAYFETCH_TOKEN", "")
MUSIC_DIR = Path(os.environ.get("MUSIC_DIR", "/music"))
NAVIDROME_URL = os.environ.get("NAVIDROME_URL", "http://navidrome:4533").rstrip("/")
NAVIDROME_USER = os.environ.get("NAVIDROME_USER", "admin")
NAVIDROME_PASS = os.environ.get("NAVIDROME_PASS", "")


def require_token(x_zay_token: str | None = Header(default=None)) -> None:
    if TOKEN and x_zay_token != TOKEN:
        raise HTTPException(status_code=401, detail="invalid token")


# ---------------------------------------------------------------------------
# worker (single loop, §9.6)
# ---------------------------------------------------------------------------

_cancel_flags: set[str] = set()
_worker_started = False
_jobs_ready = asyncio.Event()
_worker_lock = threading.Lock()


def _set_cancel(job_id: str) -> None:
    _cancel_flags.add(job_id)


def _clear_cancel(job_id: str) -> None:
    _cancel_flags.discard(job_id)


def _is_cancelled(job_id: str) -> bool:
    return job_id in _cancel_flags


def _probe_duration(path: Path) -> float:
    """Audio length via mutagen. 0.0 when unreadable. Never raises."""
    try:
        from mutagen import File as _MutagenFile

        audio = _MutagenFile(str(path))
        if audio is not None and getattr(audio, "info", None) is not None:
            return float(audio.info.length or 0)
    except Exception as e:
        log.info("duration probe failed for %s: %s", path.name, e)
    return 0.0


_repairs = ThreadPoolExecutor(max_workers=1, thread_name_prefix="metadata-repair")
_repair_available = threading.BoundedSemaphore()


def _optional_tags(title: str, artist: str, album: str, budget: float = 2.0) -> dict:
    """A slow external catalog cannot block saves or build a backlog."""
    from .musicbrainz_repair import repair_metadata

    if not _repair_available.acquire(blocking=False):
        return {}
    try:
        work = _repairs.submit(repair_metadata, title=title, artist=artist, album=album)
    except RuntimeError:
        _repair_available.release()
        return {}
    work.add_done_callback(lambda _: _repair_available.release())
    try:
        return work.result(timeout=budget)
    except TimeoutError:
        return {}


def run_job(job: FetchJob) -> None:
    """Synchronous pipeline for one job: download → tag → loudness → move → scan."""
    job_id = job.id
    _clear_cancel(job_id)
    staging = Path(os.environ.get("STAGING_DIR", "/data/staging"))
    job_dir = staging / job_id
    job_dir.mkdir(parents=True, exist_ok=True)
    cover: Path | None = None

    last_progress = 0.0

    def on_prog(p: float, stage: str) -> None:
        nonlocal last_progress
        if _is_cancelled(job_id):
            raise DownloadError("cancelled")
        now = time.monotonic()
        if now - last_progress < 0.5:
            return
        last_progress = now
        store.update_job(job_id, progress=p * 0.85, stage=stage, heartbeat=True)

    try:
        # Legacy queues can contain duplicate jobs. Recheck at execution time,
        # including files awaiting a Navidrome scan, before downloading again.
        existing = _existing_download_result(job.videoId, job.overrides, exclude_id=job.id)
        if existing:
            store.update_job(job_id, status="done", stage="existing", progress=1,
                             result=existing, heartbeat=True)
            return
        store.update_job(job_id, stage="download", progress=0.0, heartbeat=True)
        if not downloader.cookies_file() and not discovery.oauth_connected():
            raise DownloadError(downloader.COOKIES_REQUIRED_MESSAGE)

        def acquire(source_id: str) -> downloader.DownloadedMeta:
            return downloader.download(
                source_id,
                # Alternate inputs stay inside this job's cleanup boundary.
                staging=job_dir,
                on_progress=on_prog,
                cancel_check=lambda: _is_cancelled(job_id),
            )

        try:
            meta = acquire(job.videoId)
        except DownloadError as exc:
            if str(exc) == "cancelled" or _is_cancelled(job_id) or not job.overrides:
                raise
            # yt-dlp already retries the original download. Fail over only
            # when the provider confirms the original recording's duration.
            alternate = _alternate_source(job.videoId, job.overrides.artist or "",
                                          job.overrides.title or "", None)
            if not alternate:
                raise
            if _is_cancelled(job_id):
                raise DownloadError("cancelled") from exc
            meta = acquire(alternate)
        if not meta.path:
            raise DownloadError("no file produced")
        meta = downloader.normalize_for_library(meta)

        title = meta.title or job.videoId
        artist = meta.artist or ""
        album = meta.album or ""
        track = job.overrides.track if job.overrides else None
        year = job.overrides.year if job.overrides else None

        # Recover the common "Artist - Title" upload convention when yt-dlp
        # cannot provide artist metadata, and remove duplicate artist prefixes.
        if " - " in title:
            left, _, right = title.partition(" - ")
            if not artist:
                artist, title = left.strip(), right.strip()
            elif left.strip().casefold() == artist.strip().casefold():
                title = right.strip()

        # Random-uploader uploads ("J.Cole Change Official Audio" by "Kal")
        # carry no usable tags. MusicBrainz can often recover the real
        # artist/title/album — but never let it override explicit overrides
        # (e.g. album-view adds already know the record).
        ov = job.overrides
        if not (ov and ov.artist and (ov.album or album)):
            try:
                fixed = _optional_tags(title, artist, album)
                title = fixed.get("title", title)
                artist = fixed.get("artist", artist)
                album = fixed.get("album", album)
            except Exception as e:
                log.info("metadata repair skipped for job %s: %s", job_id, e)

        store.update_job(job_id, stage="tag", progress=0.88, heartbeat=True)
        tags = tagger.apply_tags(
            meta.path,
            title=title,
            artist=artist,
            album=album,
            track=track,
            year=year,
            overrides=job.overrides,
        )
        title = tags.get("title", title)
        artist = tags.get("artist", artist or "Unknown Artist")
        album = tags.get("album", album or "Unknown Album")

        if meta.thumbnail:
            cover = tagger.download_thumbnail(meta.thumbnail, job_dir)
            if cover:
                tagger.embed_cover(meta.path, cover)

        store.update_job(job_id, stage="loudness", progress=0.93, heartbeat=True)
        loudness.analyze_and_write(meta.path)

        if _is_cancelled(job_id):
            raise DownloadError("cancelled")

        store.update_job(job_id, stage="move", progress=0.96, heartbeat=True)
        dest = mover.move_to_library(
            meta.path,
            MUSIC_DIR,
            artist=artist,
            album=album,
            track=track,
            title=title,
            ext=meta.ext,
            cover_path=cover,
        )
        rel = str(dest.relative_to(MUSIC_DIR)) if dest.is_relative_to(MUSIC_DIR) else str(dest)

        store.update_job(job_id, stage="scan", progress=0.98, heartbeat=True)
        _start_navidrome_scan()

        result = {
            "path": rel,
            "title": title,
            "artist": artist,
            "album": album,
            "durationSec": meta.duration,
            "codec": meta.ext,
        }
        from .models import JobResult

        store.update_job(
            job_id,
            status="done",
            progress=1.0,
            stage="done",
            result=JobResult(**result),
            heartbeat=True,
        )
        log.info("job %s done → %s", job_id, rel)
    except DownloadError as e:
        if str(e) == "cancelled":
            # Cancelled is final: no automatic retry is ever scheduled.
            store.update_job(job_id, status="cancelled", error="cancelled", stage="cancelled")
            log.warning("job %s cancelled", job_id)
        else:
            scheduled = store.schedule_retry(job_id, str(e))
            suffix = " (retry scheduled)" if scheduled and scheduled.stage == "retry_wait" else ""
            log.warning("job %s failed: %s%s", job_id, e, suffix)
    except Exception as e:
        scheduled = store.schedule_retry(job_id, str(e)[:500])
        suffix = " (retry scheduled)" if scheduled and scheduled.stage == "retry_wait" else ""
        log.exception("job %s crashed%s", job_id, suffix)
    finally:
        _clear_cancel(job_id)
        # clean staging job dir (keep on failure for debug? plan says transient)
        try:
            if job_dir.exists() and shutil.rmtree:
                shutil.rmtree(job_dir, ignore_errors=True)
        except Exception:
            pass


def _start_navidrome_scan() -> None:
    import hashlib
    import secrets

    import httpx

    if not NAVIDROME_URL:
        return
    s = secrets.token_hex(16)
    t = hashlib.md5((NAVIDROME_PASS + s).encode()).hexdigest()
    params = {
        "u": NAVIDROME_USER,
        "t": t,
        "s": s,
        "v": "1.16.1",
        "c": "ZayFetch",
        "f": "json",
    }
    try:
        httpx.post(f"{NAVIDROME_URL}/rest/startScan", params=params, timeout=15)
    except Exception as e:
        log.warning("startScan failed (scan schedule will pick it up): %s", e)


def _navidrome_song_path(song_id: str) -> str:
    """Look up a song's library path through the authenticated Subsonic API."""
    import hashlib
    import secrets

    salt = secrets.token_hex(16)
    params = {
        "u": NAVIDROME_USER,
        "t": hashlib.md5((NAVIDROME_PASS + salt).encode()).hexdigest(),
        "s": salt,
        "v": "1.16.1",
        "c": "ZayFetch",
        "f": "json",
        "id": song_id,
    }
    try:
        response = httpx.get(f"{NAVIDROME_URL}/rest/getSong", params=params, timeout=10)
        response.raise_for_status()
        body = response.json().get("subsonic-response", {})
    except (httpx.HTTPError, ValueError) as exc:
        log.warning("Navidrome getSong failed for %s: %s", song_id, exc)
        raise HTTPException(status_code=502, detail="Could not look up this song") from exc

    if body.get("status") != "ok":
        error = body.get("error", {})
        if error.get("code") == 70:
            raise HTTPException(status_code=404, detail="Song not found")
        log.warning("Navidrome getSong failed for %s: %s", song_id, error.get("message"))
        raise HTTPException(status_code=502, detail="Could not look up this song")
    song = body.get("song") or {}
    path = song.get("path")
    if not isinstance(path, str) or not path:
        raise HTTPException(status_code=404, detail="Song has no library file")
    return path


def _track_file(song_id: str) -> Path:
    if os.environ.get("NAVIDROME_INDEX"):
        return labels.indexed_file(song_id)
    return _resolve_library_file(_navidrome_song_path(song_id))


def _resolve_library_file(song_path: str) -> Path:
    """Resolve a Navidrome path and refuse anything outside MUSIC_DIR."""
    root = MUSIC_DIR.resolve()
    path = Path(song_path)
    candidate = path if path.is_absolute() else root / path
    try:
        resolved = candidate.resolve(strict=True)
    except FileNotFoundError as exc:
        # Navidrome can disagree with the on-disk filename about the track
        # number: it synthesizes its path from the file's TAGS (e.g. a peer
        # file named "00 - Change.flac" whose stale TRACKNUMBER=93 shows up
        # as "93 - Change.flac"). Strip track prefixes from BOTH sides, so
        # either direction of mismatch still resolves the same recording.
        # Only recover that exact variant in the same validated album dir.
        try:
            parent = candidate.parent.resolve(strict=True)
        except (FileNotFoundError, OSError) as parent_exc:
            raise HTTPException(status_code=404, detail="Song file not found") from parent_exc
        if not parent.is_relative_to(root):
            raise HTTPException(status_code=400, detail="Song path is outside the music library")
        if not parent.is_dir():
            raise HTTPException(status_code=404, detail="Song file not found")

        def _bare(stem: str) -> str:
            return re.sub(r"^\d+\s*-\s*", "", stem, count=1).casefold()

        requested_stem = _bare(candidate.stem)
        requested_suffix = candidate.suffix.casefold()
        matches = [
            sibling
            for sibling in parent.iterdir()
            if sibling.is_file()
            and sibling.suffix.casefold() == requested_suffix
            and _bare(sibling.stem) == requested_stem
        ]
        if not matches:
            raise HTTPException(status_code=404, detail="Song file not found") from exc
        if len(matches) > 1:
            raise HTTPException(status_code=409, detail="Song file path is ambiguous")
        try:
            resolved = matches[0].resolve(strict=True)
        except (FileNotFoundError, OSError) as match_exc:
            raise HTTPException(status_code=404, detail="Song file not found") from match_exc
    except OSError as exc:
        raise HTTPException(status_code=404, detail="Song file not found") from exc
    if resolved == root or not resolved.is_relative_to(root):
        raise HTTPException(status_code=400, detail="Song path is outside the music library")
    if not resolved.is_file():
        raise HTTPException(status_code=400, detail="Song path is not a file")
    return resolved


def _existing_download_result(video_id: str, overrides: Overrides | None,
                              *, exclude_id: str = "") -> JobResult | None:
    completed = store.find_reusable_job(video_id, overrides, exclude_id=exclude_id, completed_only=True)
    if completed:
        return completed.result
    if not overrides or not overrides.title:
        return None
    track = importer.ImportTrack(videoId=video_id, title=overrides.title,
                                 artist=overrides.artist or "")
    song_id = importer.find_library_song(track)
    if not song_id:
        return None
    try:
        song = importer._navidrome_get("getSong", id=song_id).get("song") or {}
        path = labels.indexed_file(song_id) if os.environ.get("NAVIDROME_INDEX") else _resolve_library_file(str(song.get("path") or ""))
    except (importer.ImportError_, httpx.HTTPError, HTTPException):
        return None
    return JobResult(path=str(path.relative_to(MUSIC_DIR.resolve())), songId=song_id,
                     title=str(song.get("title") or overrides.title),
                     artist=str(song.get("artist") or overrides.artist or ""),
                     album=str(song.get("album") or overrides.album or ""),
                     durationSec=float(song.get("duration") or 0), codec=path.suffix.lstrip("."))


@app.get("/library/sync", dependencies=[Depends(require_token)])
def sync_library(revision: str = "", listenLater: bool = False):
    data = labels.snapshot(listen_later=listenLater)
    if data["revision"] == revision:
        return {"revision": revision, "unchanged": True}
    return data


@app.post("/library/listen-later", dependencies=[Depends(require_token)])
def update_listen_later(body: dict):
    return labels.set_listen_later(body.get("song"), body.get("included"))


@app.get("/library/followed-artists", dependencies=[Depends(require_token)])
def list_followed_artists():
    return {"artists": followed_artists.load()}


@app.post("/library/followed-artists", dependencies=[Depends(require_token)])
def follow_artist(body: dict):
    return {"artists": followed_artists.follow(body.get("artist") or body)}


@app.post("/library/followed-artists/unfollow", dependencies=[Depends(require_token)])
def unfollow_artist(body: dict):
    return {"artists": followed_artists.unfollow(body.get("id"))}


@app.get("/library/trash", dependencies=[Depends(require_token)])
def recently_deleted():
    return labels.recently_deleted()


@app.post("/library/restore", dependencies=[Depends(require_token)])
def restore_song(body: dict):
    return labels.restore(body.get("id"))


@app.post("/library/attach", dependencies=[Depends(require_token)])
def attach_songs(body: dict):
    return labels.attach(body)


@app.post("/library/label-membership", dependencies=[Depends(require_token)])
def label_membership(body: dict):
    return labels.membership(body)


@app.post("/library/label", dependencies=[Depends(require_token)])
async def save_label(body: dict):
    raw = body.get("jobs", [])
    if not isinstance(raw, list):
        raise HTTPException(400, "Invalid label jobs.")
    try:
        jobs = [LabelJob.model_validate(item) for item in raw]
    except ValidationError as exc:
        raise HTTPException(400, "Invalid label jobs.") from exc
    if jobs:
        if any(body.get("id") not in job.playlistIds for job in jobs):
            raise HTTPException(400, "Invalid label target.")
        if not downloader.cookies_file() and not discovery.oauth_connected():
            # A disconnected account may still file recordings it already has.
            # Only this case needs a library lookup before accepting the batch.
            for job in jobs:
                if (not store.find_reusable_job(job.videoId, job.overrides)
                        and not await run_in_threadpool(_existing_download_result, job.videoId, job.overrides)):
                    raise HTTPException(412, downloader.COOKIES_REQUIRED_MESSAGE)
    result = await run_in_threadpool(labels.add_missing, body, jobs)
    if jobs:
        ensure_worker()
        _jobs_ready.set()
        _targets_ready.set()  # includes already-finished jobs reused by the batch
    return result


@app.post("/library/detach", dependencies=[Depends(require_token)])
def detach_songs(body: dict):
    if (body.get("op") not in ("delete", "remove", "removeSongs", "unsaveAlbum")
            or not isinstance(body.get("id"), str) or not body["id"]):
        raise HTTPException(400, "Choose a label or saved album.")
    if body["op"] == "remove" and not (isinstance(body.get("positions"), list)
                                      and isinstance(body.get("expected"), list)):
        raise HTTPException(400, "Choose songs to remove.")
    return labels.detach(body, labels.indexed_file)


@app.delete("/music/{song_id}", response_model=OkResponse, dependencies=[Depends(require_token)])
def delete_music(song_id: str) -> OkResponse:
    """Permanently delete one library track and ask Navidrome to rescan."""
    if len(song_id) > 256:
        raise HTTPException(status_code=400, detail="invalid song id")
    path = _track_file(song_id)
    try:
        path.unlink()
    except OSError as exc:
        log.warning("Could not delete library file %s: %s", path, exc)
        raise HTTPException(status_code=500, detail="Could not delete song file") from exc
    _start_navidrome_scan()
    return OkResponse(ok=True)


@app.post("/music/{song_id}/tags", response_model=SongTagsResponse,
          dependencies=[Depends(require_token)])
def edit_music_tags(song_id: str, body: Any = Body(default=None)) -> SongTagsResponse:
    """Rewrite one library track's title/artist/album/track/year/genre.

    Only sent fields change (null or "" clears; the title cannot be
    cleared). The file is edited as a verified sibling copy and swapped in
    atomically, then Navidrome rescans. Navidrome may assign the song a new
    id after that rescan, because its track ids derive from these tags."""
    if len(song_id) > 256:
        raise HTTPException(status_code=400, detail="invalid song id")
    if not isinstance(body, dict):
        raise HTTPException(status_code=422, detail="Send the tag changes as a JSON object")
    try:
        request = SongTagsRequest.model_validate(body)
    except ValidationError as exc:
        raise HTTPException(status_code=422, detail=_tag_validation_detail(exc)) from exc
    path = _track_file(song_id)
    try:
        tags, changed = tagger.edit_song_tags(path, request.edits())
    except tagger.UnsupportedTagFormat as exc:
        raise HTTPException(status_code=415, detail=str(exc)) from exc
    except tagger.InvalidTagValue as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc
    except (tagger.TagEditError, OSError) as exc:
        log.warning("Could not edit song tags (%s)", type(exc).__name__)
        raise HTTPException(status_code=500, detail="Could not update song tags") from exc
    if changed:
        _start_navidrome_scan()
    return SongTagsResponse(id=song_id, changed=changed, **tags)


def _tag_validation_detail(exc: ValidationError) -> str:
    """One readable sentence for native clients, which show `detail` verbatim."""
    error = exc.errors(include_url=False, include_input=False)[0]
    if error.get("type") == "extra_forbidden":
        field = ".".join(str(part) for part in error.get("loc", ()))
        return f"{field} cannot be edited"
    message = str(error.get("msg") or "Invalid tag value")
    return message.removeprefix("Value error, ")


async def worker_loop() -> None:
    """Claim one job per lane. The store excludes recordings already in progress."""
    while True:
        try:
            # Clear before claiming so a save racing an empty read wakes us.
            _jobs_ready.clear()
            job = await asyncio.to_thread(store.next_queued)
            if job:
                await asyncio.to_thread(run_job, job)
                _targets_ready.set()
            else:
                try:
                    await asyncio.wait_for(_jobs_ready.wait(), timeout=0.75)
                except TimeoutError:
                    pass  # scheduled retries also need a periodic check
        except asyncio.CancelledError:
            break
        except Exception:
            log.exception("worker loop error")
            await asyncio.sleep(1)


def ensure_worker() -> None:
    global _worker_started
    with _worker_lock:
        if _worker_started:
            return
        _worker_started = True
        try:
            loop = asyncio.get_running_loop()
            for _ in range(max(1, min(4, int(os.getenv("ZAYFETCH_WORKERS", "1"))))):
                loop.create_task(worker_loop())
        except RuntimeError:
            # no running loop yet — started from lifespan
            pass


# ---------------------------------------------------------------------------
# Background reconciler: album saves, job playlist targets, label upkeep.
# (Account playlist-import reconciliation was removed with its API routes;
# stored import rows and their song/video mapping are left untouched.)
# ---------------------------------------------------------------------------

_reconciler_started = False
_reconciler_lock = threading.Lock()
_targets_ready = asyncio.Event()


async def reconcile_loop() -> None:
    """Wake for completed label targets, keeping other work on its regular cadence."""
    next_pass = 0
    while True:
        _targets_ready.clear()
        periodic = time.monotonic() >= next_pass
        try:
            if periodic:
                await asyncio.to_thread(library.reconcile_album_saves)
            await asyncio.to_thread(importer.reconcile_job_targets)
            if periodic:
                await asyncio.to_thread(labels.purge, labels.indexed_file, _start_navidrome_scan)
                await asyncio.to_thread(labels.resolve_pending)
        except asyncio.CancelledError:
            break
        except Exception:
            log.exception("reconcile loop error")
        if periodic:
            next_pass = time.monotonic() + 8
        try:
            await asyncio.wait_for(_targets_ready.wait(), timeout=max(0, next_pass - time.monotonic()))
        except TimeoutError:
            pass


def ensure_reconciler() -> None:
    global _reconciler_started
    with _reconciler_lock:
        if _reconciler_started:
            return
        _reconciler_started = True
        try:
            loop = asyncio.get_running_loop()
            loop.create_task(reconcile_loop())
        except RuntimeError:
            # no running loop yet — started from lifespan
            pass


# ---------------------------------------------------------------------------
# managed browser session keeper (§5.3)
# ---------------------------------------------------------------------------

_session_keeper_started = False
_session_keeper_lock = threading.Lock()


def _session_keeper_interval_minutes() -> int:
    raw = os.environ.get("YOUTUBE_SESSION_TOUCH_MINUTES", "30").strip()
    try:
        return int(raw)
    except ValueError:
        return 30


def _relogin_min_seconds() -> float:
    """Minimum spacing between automatic sign-in attempts."""
    raw = os.environ.get("YOUTUBE_RELOGIN_MIN_MINUTES", "60").strip()
    try:
        return max(5.0, float(raw) * 60)
    except ValueError:
        return 3600.0


def _maybe_relogin() -> None:
    """When the browser session ended, sign back in automatically.

    Throttled by YOUTUBE_RELOGIN_MIN_MINUTES; records the attempt in
    youtube.status.json so the UI can show what happened. Never raises."""
    try:
        stored = downloader.read_cookies_status()
        if not session.relogin_configured():
            return
        last = float(stored.get("lastReloginAt") or 0)
        if time.time() - last < _relogin_min_seconds():
            return
        log.info("browser session ended — attempting automatic Google sign-in")
        result = session.attempt_relogin()
        stored = downloader.read_cookies_status()
        stored["lastReloginAt"] = time.time()
        stored["lastReloginState"] = result
        downloader.write_cookies_status(stored)
        if result == "reconnected":
            _session_keeper_tick()
            _reverify_youtube(force=True)
        elif result == "needs_human":
            log.warning("automatic sign-in needs the human — open the remote browser")
        else:
            log.info("automatic sign-in did not complete (%s)", result)
    except Exception:
        log.exception("automatic relogin check failed")


_reverify_lock = threading.Lock()
_last_reverify = 0.0
REVERIFY_MIN_INTERVAL = 30.0


def _reverify_youtube(*, force: bool = False) -> dict:
    """Re-run the sign-in probe and store the result.

    The stored ``verified`` flag is a cache: after the managed browser is
    signed back in, the cookies on disk are good again but the flag still
    says otherwise until something re-probes. Throttled so a burst of
    requests costs one probe."""
    global _last_reverify
    with _reverify_lock:
        stored = downloader.read_cookies_status()
        if not force and time.monotonic() - _last_reverify < REVERIFY_MIN_INTERVAL:
            return stored
        _last_reverify = time.monotonic()
        if not downloader.cookies_file():
            return stored
        verified, premium, message = _probe_youtube_auth()
        stored = downloader.read_cookies_status()
        stored.update({"verified": verified, "premium": premium, "message": message,
                       "checkedAt": time.time()})
        downloader.write_cookies_status(stored)
        log.info("youtube status re-verified: verified=%s premium=%s", verified, premium)
        return stored


def _session_keeper_tick() -> str:
    """Export once, refresh the stored cookies + status. Never raises.

    Returns the browser state: connected / signed_out / disconnected."""
    text, state = session.sync_session()
    if text and state == "connected":
        downloader.write_netscape(text)
    stored = downloader.read_cookies_status()
    stored["browser"] = state
    if text and state == "connected":
        stored["lastSyncAt"] = time.time()
    downloader.write_cookies_status(stored)
    if text and state == "connected" and not stored.get("verified"):
        # Signed back in through the browser: the fresh cookies deserve a
        # fresh probe instead of the stale "rejected" verdict.
        _reverify_youtube()
    return state


async def session_keeper_loop() -> None:
    """Keep the browser active and sync Google's latest rotated cookies.

    A no-op (and disabled) when YOUTUBE_SESSION_TOUCH_MINUTES is 0; backs off
    to 120 minutes after consecutive failures. Never raises out of the loop."""
    interval = _session_keeper_interval_minutes()
    if interval <= 0:
        log.info("managed session keeper disabled (touch interval 0)")
        return
    failures = 0
    while True:
        try:
            await asyncio.to_thread(session.touch_session)
            state = await asyncio.to_thread(_session_keeper_tick)
            if state == "signed_out":
                await asyncio.to_thread(_maybe_relogin)
                state = await asyncio.to_thread(
                    lambda: str(downloader.read_cookies_status().get("browser") or state)
                )
            if state == "connected":
                await asyncio.to_thread(previews.prepare_session)
            if state == "disconnected":
                failures += 1
            else:
                failures = 0
                log.info("managed session synced (%s)", state)
        except asyncio.CancelledError:
            break
        except Exception:
            failures += 1
            log.exception("session keeper tick failed")
        await asyncio.sleep(120 * 60 if failures >= 2 else interval * 60)


def ensure_session_keeper() -> None:
    """Idempotent; exactly one loop. Skips entirely when browser mode is off."""
    global _session_keeper_started
    if not session.browser_enabled():
        return
    with _session_keeper_lock:
        if _session_keeper_started:
            return
        _session_keeper_started = True
        try:
            loop = asyncio.get_running_loop()
            loop.create_task(session_keeper_loop())
        except RuntimeError:
            # no running loop yet — started from lifespan
            pass


async def _startup() -> None:
    Path(os.environ.get("STAGING_DIR", "/data/staging")).mkdir(parents=True, exist_ok=True)
    MUSIC_DIR.mkdir(parents=True, exist_ok=True)
    store.get_conn()
    # This is a single-process service. Only a new process may reclaim a
    # running job. A long metadata lookup never starts a second download.
    store.resume_interrupted_jobs()
    global _audio_starts
    _audio_starts = preview_audio.AudioStarts(_audio_client())
    previews.prepare_session(timeout=0)
    ensure_worker()
    ensure_reconciler()
    _reprobe_youtube_status()
    ensure_session_keeper()


async def _shutdown_audio():
    global _audio_starts
    if _audio_starts:
        starts, _audio_starts = _audio_starts, None
        await starts.close()


def _reprobe_youtube_status() -> None:
    """Refresh the cached connection status in the background on boot.

    A cached 'could not be verified' can be stale after an upgrade (e.g.
    the PO Token provider arriving); re-probing here means Settings shows
    the truth without the user reconnecting. Never blocks startup."""
    if not downloader.cookies_file():
        return

    def run() -> None:
        try:
            verified, premium, message = _probe_youtube_auth()
            downloader.write_cookies_status({
                "verified": verified,
                "premium": premium,
                "message": message,
                "checkedAt": time.time(),
            })
            if verified:
                previews.prepare_session()
            log.info("youtube status refreshed: verified=%s premium=%s", verified, premium)
        except Exception as e:
            log.info("youtube status refresh failed: %s", e)

    threading.Thread(target=run, daemon=True).start()


# ---------------------------------------------------------------------------
# routes
# ---------------------------------------------------------------------------


@app.get("/healthz", response_model=HealthResponse)
def healthz() -> HealthResponse:
    return HealthResponse(ok=True, yt_dlp=downloader.ytdlp_version())


# ---------------------------------------------------------------------------
# YouTube Music connection (Premium-first acquisition)
# ---------------------------------------------------------------------------


def _youtube_status() -> dict:
    """Current connection state without a live probe."""
    path = downloader.cookies_path()
    configured = bool(downloader.cookies_file())
    stored = downloader.read_cookies_status()
    updated_at = None
    if configured:
        try:
            updated_at = path.stat().st_mtime
        except OSError:
            updated_at = None
    expiry = downloader.session_expiry_info()
    browser_state = stored.get("browser") if session.browser_enabled() else None
    return {
        "configured": configured,
        "verified": bool(stored.get("verified")) if configured else False,
        "premium": bool(stored.get("premium")) if configured else False,
        "message": str(stored.get("message") or "") if configured else "",
        "checkedAt": stored.get("checkedAt"),
        "updatedAt": updated_at,
        "browser": browser_state,
        "lastSyncAt": stored.get("lastSyncAt"),
        "selfRelogin": session.relogin_configured(),
        "lastReloginAt": stored.get("lastReloginAt"),
        "lastReloginState": stored.get("lastReloginState"),
        "expiresAt": expiry.get("expiresAt"),
        "expiresInDays": expiry.get("expiresInDays"),
        "oauth": {
            "configured": downloader.oauth_configured(),
            "connected": downloader.oauth_path().is_file(),
        },
    }


@app.get("/youtube/cookies", dependencies=[Depends(require_token)])
def youtube_cookies_status(verify: bool = Query(default=False)) -> dict:
    if verify and downloader.cookies_file():
        # "Check connection": re-run the real sign-in probe, not just the browser check.
        _reverify_youtube(force=True)
    status = _youtube_status()
    if session.browser_enabled():
        # Sign-in can change between keeper ticks. Check the live browser so
        # returning from noVNC does not leave the user with a stale warning.
        logged_in = session.browser_logged_in()
        status["browser"] = (
            "disconnected" if logged_in is None
            else "connected" if logged_in else "signed_out"
        )
    return status


@app.post("/youtube/cookies", dependencies=[Depends(require_token)])
async def youtube_cookies_save(request: Request) -> dict:
    """Store a cookies.txt and verify the account from this server.

    The probe runs yt-dlp against a known Premium-gated track, so the
    answer reflects the actual download path — not just cookie syntax."""
    body = await request.json()
    text = body.get("cookies") if isinstance(body, dict) else None
    if not isinstance(text, str) or len(text.strip()) < 16:
        raise HTTPException(status_code=400, detail="Paste the contents of a cookies.txt file")
    try:
        downloader.write_cookies(text)
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e)) from e
    verified, premium, message = await run_in_threadpool(_probe_youtube_auth)
    downloader.write_cookies_status({
        "verified": verified,
        "premium": premium,
        "message": message,
        "checkedAt": time.time(),
    })
    return _youtube_status()


@app.delete("/youtube/cookies", dependencies=[Depends(require_token)])
def youtube_cookies_delete() -> dict:
    removed = downloader.remove_cookies()
    return {"ok": True, "removed": removed}


# --- Google API OAuth (device flow; API-only, §5.4) ------------------------

OAUTH_NOT_CONFIGURED_MESSAGE = (
    "Google API sign-in is not configured. Set YTM_OAUTH_CLIENT_ID and "
    "YTM_OAUTH_CLIENT_SECRET (OAuth client type “TVs and Limited Input devices”)."
)


def _oauth_credentials():
    from ytmusicapi.auth.oauth import OAuthCredentials

    return OAuthCredentials(
        downloader.oauth_client_id(), downloader.oauth_client_secret()
    )


@app.post("/youtube/oauth/start", dependencies=[Depends(require_token)])
async def youtube_oauth_start() -> dict:
    """Begin a Google device-flow sign-in; returns the code the user enters."""
    if not downloader.oauth_configured():
        raise HTTPException(status_code=400, detail=OAUTH_NOT_CONFIGURED_MESSAGE)
    try:
        code = await run_in_threadpool(_oauth_credentials().get_code)
    except Exception as e:  # noqa: BLE001
        log.warning("oauth start failed: %s", e)
        raise HTTPException(
            status_code=502,
            detail="Could not start Google sign-in. Check the OAuth client settings.",
        ) from e
    device_code = str(code.get("device_code") or "")
    if not device_code:
        raise HTTPException(status_code=502, detail="Google did not return a device code.")
    downloader.write_device_code(device_code)
    return {
        "user_code": str(code.get("user_code") or ""),
        "verification_url": str(code.get("verification_url") or ""),
        "expires_in": int(code.get("expires_in") or 0),
    }


@app.post("/youtube/oauth/poll", dependencies=[Depends(require_token)])
async def youtube_oauth_poll() -> dict:
    """Finish a device-flow sign-in. Pending maps to ``{connected: false, pending: true}``."""
    if not downloader.oauth_configured():
        raise HTTPException(status_code=400, detail=OAUTH_NOT_CONFIGURED_MESSAGE)
    device_code = downloader.read_device_code()
    if not device_code:
        raise HTTPException(status_code=400, detail="No Google sign-in in progress. Start again.")
    try:
        token = await run_in_threadpool(_oauth_credentials().token_from_code, device_code)
    except Exception as e:  # noqa: BLE001
        log.warning("oauth poll failed: %s", type(e).__name__)
        raise HTTPException(
            status_code=502, detail="Could not check Google sign-in. Retry shortly."
        ) from e
    if not isinstance(token, dict):
        raise HTTPException(status_code=502, detail="Google returned an unexpected response.")
    error = str(token.get("error") or "")
    if error in ("authorization_pending", "slow_down"):
        return {"connected": False, "pending": True}
    if error:
        downloader.remove_device_code()
        raise HTTPException(
            status_code=400, detail="Google sign-in expired or was denied. Start again."
        )
    if not token.get("access_token") or not token.get("refresh_token"):
        raise HTTPException(status_code=502, detail="Google returned an incomplete token.")
    access_expires = int(token.get("expires_in") or 0)
    with discovery.OAUTH_LOCK:
        downloader.write_oauth_token({
            "scope": token.get("scope"),
            "token_type": token.get("token_type") or "Bearer",
            "access_token": token["access_token"],
            "refresh_token": token["refresh_token"],
            "expires_in": access_expires,
            "expires_at": int(time.time()) + access_expires,
        })
    downloader.remove_device_code()
    return {"connected": True}


@app.delete("/youtube/oauth", dependencies=[Depends(require_token)])
def youtube_oauth_delete() -> dict:
    with discovery.OAUTH_LOCK:
        removed = downloader.remove_oauth()
    return {"ok": True, "removed": removed}


@app.get("/metadata/lookup", response_model=MetadataLookupResponse,
         dependencies=[Depends(require_token)])
def metadata_lookup(
    q: str = Query(default=""),
    artist: str = Query(default=""),
    title: str = Query(default=""),
    limit: int = Query(8, ge=1, le=25),
) -> MetadataLookupResponse:
    """Canonical metadata candidates for manually fixing one song's tags.

    Deezer is not part of search any more; it exists for exactly this —
    open a song, ask for the real title/artist/album/year/artwork, apply
    one. Total: a catalog outage returns []."""
    query = q.strip() or " ".join(part for part in (artist.strip(), title.strip()) if part).strip()
    if not query:
        return MetadataLookupResponse()
    try:
        result = catalog.lookup(query, limit=limit * 2)
    except Exception as e:
        log.info("deezer metadata lookup failed for %r: %s", query, e)
        result = None
    if result is None:
        return MetadataLookupResponse()
    # Dedupe on folded title+artist.
    seen: set[tuple[str, str]] = set()
    tracks: list[catalog.CatalogTrack] = []
    for track in result.tracks:
        key = (
            re.sub(r"[^a-z0-9]", "", track.title.casefold()),
            re.sub(r"[^a-z0-9]", "", track.artist.casefold()),
        )
        if not key[0] or not key[1] or key in seen:
            continue
        seen.add(key)
        tracks.append(track)
    tracks = tracks[:limit]
    years: dict[int, int] = {}
    if result.album is not None and result.album.year:
        years[result.album.id] = result.album.year
    try:
        years |= catalog.album_years(
            [t.album_id for t in tracks if t.album_id and t.album_id not in years]
        )
    except Exception as e:  # noqa: BLE001 — years are optional enrichment
        log.info("deezer album years failed for %r: %s", query, e)
    return MetadataLookupResponse(candidates=[
        MetadataCandidate(
            source="deezer", title=track.title, artist=track.artist,
            album=track.album, year=years.get(track.album_id or 0),
            artwork=track.cover, durationSec=track.duration,
            explicit=track.explicit, isrc=track.isrc,
        )
        for track in tracks
    ])


@app.get("/search", response_model=SearchResponse, dependencies=[Depends(require_token)])
def search(q: str = Query(..., min_length=1), limit: int = Query(10, ge=1, le=50),
           source: str = Query("all", pattern="^(all|music|youtube)$")) -> SearchResponse:
    """Search songs, videos, albums and artists in YouTube Music."""
    count = max(limit, 20)
    suggest_f = search_jobs.lookup(discovery.ytm_suggestions, q, 8)
    aq, tq = discovery.split_artist_title(q)
    corr_f = search_jobs.lookup(discovery.lastfm_correction, aq, tq) if aq and tq else None
    outcome = _search_providers(q, count, source)
    album_out: list[AlbumResult] = []
    pinned_title = ""
    for a in outcome.albums[:6]:
        ar = AlbumResult(**a)
        ar.score = album_score(ar.title, ar.artist, q)
        if not pinned_title and is_album_intent(q, ar.title, ar.artist):
            ar.pinned = True
            pinned_title = ar.title
        album_out.append(ar)
    # rank mutates badges and scores. Never modify shared provider results.
    ranked = rank([c.model_copy() for c in outcome.candidates], query=q,
                  top_artist=outcome.top_artist, pinned_album=pinned_title)
    # de-dupe by videoId preserving best score
    seen: dict[str, Candidate] = {}
    for c in ranked:
        if c.videoId not in seen:
            seen[c.videoId] = c
    # Reserve space for the mixed hits before filling from the filtered tabs.
    # Keep the scored order for clients that only consume candidates.
    order = outcome.search_order if source == "all" else []
    preferred = [hit.id for hit in order if hit.type == "song" and hit.id in seen]
    keep = set(list(dict.fromkeys([*preferred, *seen]))[:limit])
    out = [song for key, song in seen.items() if key in keep]
    albums = {album.browseId for album in album_out}
    order = [hit for hit in order if hit.type == "artist"
             or (hit.type == "album" and hit.id in albums)
             or (hit.type == "song" and hit.id in keep)]
    # Prepare just one exact song match. Partial keystrokes, albums and
    # other results should not compete with actual playback.
    first = seen.get(order[0].id) if order and order[0].type == "song" else None
    if not order and out:
        first = out[0]
    if first and first.source == "ytmusic" and not pinned_title:
        terms = (first.title, f"{first.title} {first.channel}", f"{first.channel} {first.title}")
        if (len(q.strip()) >= 3 and re.fullmatch(r"[A-Za-z0-9_-]{11}", first.videoId)
                and any(ranking._normalize(q) == ranking._normalize(t) for t in terms)):
            _warm_previews([first.videoId])
    suggestions = search_jobs.result(suggest_f, 0, [])
    fixed = search_jobs.result(corr_f, 0, None) if corr_f else None
    correction = Correction(**fixed) if fixed else None
    return SearchResponse(
        candidates=out,
        albums=album_out,
        artists=outcome.artists if source == "all" else [],
        searchOrder=order,
        correction=correction,
        suggestions=suggestions,
    )


@app.get("/artist", response_model=ArtistResponse, dependencies=[Depends(require_token)])
def artist_page(browseId: str = Query(..., min_length=24, max_length=24),
                full: bool = Query(default=False)) -> ArtistResponse:
    """Open a YouTube Music artist by raw channel ID. ``full`` adds every
    album and single/EP; the overview returns after a single browse."""
    if not artists.valid_id(browseId):
        raise HTTPException(status_code=400, detail="invalid artist id")
    try:
        if full:
            return artists.full(browseId, _ytmusic_candidate)
        return artists.overview(browseId, _ytmusic_candidate)
    except Exception as e:
        log.warning("get_artist failed: %s", type(e).__name__)
        raise HTTPException(status_code=502, detail="Could not load this artist") from e


@app.get("/suggest", dependencies=[Depends(require_token)])
def suggest(q: str = Query(..., min_length=1)) -> SuggestResponse:
    """As-you-type resolve: YTM suggestions + Last.fm correction.
    Fast, total — never fails the omnibar."""
    sug_f = search_jobs.lookup(discovery.ytm_suggestions, q, 8)
    aq, tq = discovery.split_artist_title(q)
    corr_f = search_jobs.lookup(discovery.lastfm_correction, aq, tq) if aq and tq else None
    suggestions = search_jobs.result(sug_f, 1, [])
    fixed = search_jobs.result(corr_f, 0.05, None) if corr_f else None
    correction = Correction(**fixed) if fixed else None
    return SuggestResponse(suggestions=suggestions, correction=correction)


@app.get("/radio", response_model=RadioResponse, dependencies=[Depends(require_token)])
def radio(videoId: str = Query(default=""), songId: str = "", artist: str = Query(default=""),
          title: str = Query(default=""), durationSec: float = 0,
          limit: int = Query(20, ge=1, le=50), excludeLibrary: bool = False) -> RadioResponse:
    """Autoplay graph: YTM watch-playlist radio first (their similarity
    graph), Last.fm crowd-similar resolved to playable uploads second,
    artist top-tracks third. Never empty when anything is known.

    With excludeLibrary, candidates already owned as library songs are
    skipped so only new music is returned."""
    want = max(min(limit, 50), 1)
    owned = library.known_recordings() if excludeLibrary else set()
    out: list[Candidate] = []
    sources: list[str] = []
    seen: set[str] = {videoId} if videoId else set()
    recordings: set[tuple[str, str]] = set()
    if artist and title:
        recordings.add((artist.casefold().strip(), title.casefold().strip()))

    def add(c: Candidate) -> None:
        identity = (c.channel.casefold().strip(), c.title.casefold().strip())
        if c.videoId and c.videoId not in seen and identity not in recordings and identity not in owned:
            seen.add(c.videoId)
            recordings.add(identity)
            out.append(c)

    # Saved library tracks have Navidrome IDs rather than YouTube IDs.
    # Resolve their identity before asking for radio; otherwise autoplay
    # silently returns nothing on a free, keyless installation.
    if not re.fullmatch(r"[A-Za-z0-9_-]{11}", videoId or ""):
        # Seeds need the *exact* source video: radiating from a remix or
        # mirror search guess drifts into unrelated genres. Prefer the
        # recorded import mapping, then the video embedded in a downloaded
        # file's comment tag, and only search as a last resort.
        imported = ""
        if songId.strip():
            try:
                imported = store.video_for_song(songId.strip()) or ""
            except Exception as exc:  # noqa: BLE001
                log.info("radio seed library lookup failed for %r: %s", songId, exc)
            if not imported:
                try:
                    imported = importer.video_id_for_library_song(songId.strip())
                except Exception as exc:  # noqa: BLE001
                    log.info("radio seed comment lookup failed for %r: %s", songId, exc)
            if imported and not re.fullmatch(r"[A-Za-z0-9_-]{11}", imported):
                imported = ""
        if imported:
            videoId = imported
            seen.add(videoId)
        elif title.strip():
            query = f"{artist} {title}".strip()
            try:
                seeds = _search_ytmusic(query, 5)
                if not seeds:
                    seeds = _search_yt_dlp(query, 5)
                if seeds:
                    videoId = _pick_seed_video(seeds, artist, title, durationSec)
                    seen.add(videoId)
            except Exception as exc:
                log.info("radio seed lookup failed for %r: %s", query, exc)

    # Tier 1: YTM radio — the closest thing to "people who listen also listen".
    if re.fullmatch(r"[A-Za-z0-9_-]{11}", videoId or ""):
        for rt in discovery.ytm_radio(videoId, min(50, want * 2)):
            add(Candidate(
                videoId=rt.videoId, source="ytmusic", title=rt.title,
                channel=rt.artist or artist, durationSec=rt.durationSec,
                thumbnails=[Thumbnail(**th) for th in rt.thumbnails],
                badges=["has-metadata"],
            ))
        if out:
            sources.append("ytm-radio")

    # Tier 2: Last.fm crowd-similar, resolved to playable uploads.
    similar: list = []
    if len(out) < want and artist.strip() and title.strip():
        similar = discovery.lastfm_similar(artist, title, min(10, want))
    if similar:
        resolved = _resolve_similar(similar, want - len(out))
        for c in resolved:
            add(c)
        if resolved:
            sources.append("lastfm-similar")

    # Tier 3: artist top-tracks fallback (obscure songs with no graph).
    if len(out) < want and artist.strip():
        top = discovery.lastfm_artist_top(artist, min(8, want - len(out)))
        # don't re-add the seed song itself
        top = [t for t in top
               if not (t.title.casefold() == title.casefold()
                       and t.artist.casefold() == artist.casefold())]
        if top:
            resolved = _resolve_similar(top, want - len(out))
            for c in resolved:
                add(c)
            if resolved:
                sources.append("artist-top")

    return RadioResponse(candidates=out[:want], sources=sources)


def _pick_seed_video(candidates: list[Candidate], artist: str, title: str, duration: float) -> str:
    """Most faithful search hit for a seed song: same recording, right runtime.

    Radio seeded from the wrong upload (live, remix, cover, sped-up) derails
    the whole suggestions graph, so prefer exact artist/title identity and a
    duration within ±25s before trusting generic relevance ranking."""
    pool = [c for c in candidates if c.videoId]
    if not pool:
        return ""
    want = (artist.casefold().strip(), title.casefold().strip())
    if duration:
        close = [c for c in pool if c.durationSec and abs(c.durationSec - duration) <= 25]
        if close:
            pool = close
    if want[1]:
        same = [c for c in pool if (c.channel.casefold().strip(), c.title.casefold().strip()) == want]
        if same:
            pool = same
    ranked = rank(pool, query=f"{artist} {title}".strip())
    return ranked[0].videoId if ranked else ""


def _resolve_similar(similar: list, budget: int) -> list[Candidate]:
    """Resolve crowd-similar (artist, title) pairs to playable YT uploads.
    One bounded ytsearch per pair, in parallel. Total — misses just skip."""
    items = similar[:max(budget, 0)]
    if not items:
        return []

    def one(pair: Any) -> Candidate | None:
        try:
            q = f"{pair.artist} - {pair.title}"
            hits = _search_yt_dlp(q, 3)
            if not hits:
                hits = _search_ytmusic(q, 3)
            return hits[0] if hits else None
        except Exception as e:
            log.info("similar resolve failed for %s - %s: %s",
                     getattr(pair, "artist", ""), getattr(pair, "title", ""), e)
            return None

    with ThreadPoolExecutor(max_workers=min(5, len(items))) as pool:
        results = list(pool.map(one, items))
    return [c for c in results if c is not None]


def _search_providers(
    q: str, count: int, source: str
) -> _SearchBundle:
    """Keep the existing source selectors, all backed by YouTube Music."""
    if source == "music":
        return _music_search(q, count)
    if source == "youtube":
        cands_f = search_jobs.lookup(_search_ytmusic, q, count, "videos")
        meta_f = search_jobs.lookup(_search_metadata, q)
        cands = search_jobs.result(cands_f, 4, [])
        meta_value = search_jobs.result(meta_f, 0.1, _SearchBundle())
        return _SearchBundle(candidates=cands, top_artist=meta_value.top_artist)
    # Avoid serial pagination on every keystroke. The unfiltered search
    # also contributes featured videos that can differ from the Videos tab.
    return _music_search(q, min(20, count), include_videos=True)


def _iphone_source(song_id: str) -> Path:
    if len(song_id) > 256:
        raise HTTPException(400, "Invalid song id")
    path = _track_file(song_id)
    if path.suffix.lower() not in {".opus", ".ogg", ".oga", ".webm"}:
        raise HTTPException(415, "Use the original audio for this song")
    return path


@app.api_route("/audio/{song_id}", methods=["GET", "HEAD"], dependencies=[Depends(require_token)])
def iphone_rendition(song_id: str, request: Request) -> FileResponse:
    """Complete offline copy, also used for playback by previous builds."""
    interactive = request.method == "HEAD" or "range" in request.headers
    return iphone_audio.rendition(_iphone_source(song_id), interactive=interactive)


@app.api_route("/audio/{song_id}/original.mp4", methods=["GET", "HEAD"], dependencies=[Depends(require_token)])
def iphone_original(song_id: str, request: Request, alac: bool = Query(default=False)) -> FileResponse:
    """Original-quality MP4: verbatim Opus copy, or ALAC where a copy cannot
    be played (other eligible containers, or ?alac=true)."""
    interactive = request.method == "HEAD" or "range" in request.headers
    return iphone_audio.original_rendition(_iphone_source(song_id), interactive=interactive, alac=alac)


@app.get("/listen/{song_id}/index.m3u8", dependencies=[Depends(require_token)])
def iphone_playlist(song_id: str) -> Response:
    return iphone_audio.stream(_iphone_source(song_id))


@app.get("/listen/{song_id}/{number}.aac", dependencies=[Depends(require_token)])
def iphone_segment(song_id: str, number: int) -> Response:
    return iphone_audio.stream(_iphone_source(song_id), number)


_audio_starts: preview_audio.AudioStarts | None = None


def _warm_previews(ids):
    if _audio_starts:
        return previews.warm(ids, on_ready=_audio_starts.warm)
    return previews.warm(ids)


def _audio_client():
    return httpx.AsyncClient(timeout=httpx.Timeout(20, connect=6), follow_redirects=True,
                             headers={"User-Agent": _BROWSER_UA})


async def _preview_client():
    if _audio_starts:
        yield _audio_starts.client
    else:
        # Allow embedding the router without the service lifespan.
        async with _audio_client() as client:
            yield client


def _extract_preview_url(video_id: str) -> str:
    try:
        return previews.audio_url(video_id)
    except previews.Unavailable as e:
        raise HTTPException(status_code=502, detail="Audio is unavailable for this track") from e


def _resolve_playable_url(
    video_id: str,
    artist: str = "",
    title: str = "",
    expected_dur: float | None = None,
) -> str:
    """Extract a specific upload, distinguishing a missing connection."""
    try:
        return _extract_preview_url(video_id)
    except HTTPException:
        if not (downloader.cookies_file() or discovery.oauth_connected()):
            raise HTTPException(status_code=412, detail=downloader.COOKIES_REQUIRED_MESSAGE)
        raise


def _alternate_source(video_id: str, artist: str, title: str, duration: float | None) -> str | None:
    """Pick one alternate music-catalog upload, never a fuzzy cover or remix."""
    if not artist.strip() or not title.strip():
        return None
    candidates = _search_ytmusic(f"{artist} {title}", 25)
    selected = next((item for item in candidates if item.videoId == video_id), None)
    if selected:
        artist, title = selected.channel, selected.title
        duration = selected.durationSec or duration
    if not duration:
        return None
    for item in candidates:
        if (item.videoId != video_id and re.fullmatch(r"[A-Za-z0-9_-]{11}", item.videoId)
                and ranking.same_recording(item, artist, title, duration,
                                           explicit=selected.explicit if selected else None)):
            return item.videoId
    return None


async def _open_audio(client: httpx.AsyncClient, video_id: str, artist: str,
                      title: str, duration: float | None, headers: dict) -> httpx.Response:
    """Retry once with a fresh URL. Only an opening probe can change recordings."""
    track = (video_id, artist, title, duration)
    source = previews.pinned_source(track)
    opening = not headers or headers["Range"].lower().startswith("bytes=0-")
    # Keep a hard bound even if every resolution or CDN request fails.
    for attempt in range(3):
        if attempt == 2:
            if not opening or not duration:
                break
            if source == video_id:
                alternate = await run_in_threadpool(_alternate_source, video_id, artist, title, duration)
                if not alternate:
                    break
                source = alternate
            else:
                source = video_id

        url = None
        try:
            url = await run_in_threadpool(_resolve_playable_url, source, artist, title, duration)
            response = await _audio_starts.opening(url, headers) if _audio_starts else None
            if response is None:
                response = await client.send(client.build_request("GET", url, headers=headers), stream=True)
            if response.status_code == 416:
                await response.aclose()
                raise HTTPException(416, "Requested range unavailable")
            mime = response.headers.get("Content-Type", "").partition(";")[0].lower()
            if response.status_code in (200, 206) and mime in preview_audio.AUDIO_TYPES:
                if attempt == 2:
                    previews.pin_source(track, source)
                return response
            await response.aclose()
        except HTTPException as exc:
            if exc.status_code != 502:
                raise
        except (OSError, subprocess.TimeoutExpired, httpx.HTTPError) as exc:
            log.info("Audio transport failed (%s)", type(exc).__name__)
        if url:
            previews.discard_url(url)
    raise HTTPException(502, "Couldn't play this recording. Retry or choose another version.")


# Some media servers accept small probes but reject unbounded reads.
# Preserve the client-visible byte range while reading bounded chunks.
_AUDIO_CHUNK = 512 * 1024


def _audio_request(raw: str) -> tuple[dict, int | None, int | None]:
    match = re.fullmatch(r"bytes=(\d{1,18})-(\d{0,18})", raw or "bytes=0-", re.I)
    if not match:
        return {"Range": raw}, None, None
    start = int(match[1])
    end = int(match[2]) if match[2] else None
    limit = start + _AUDIO_CHUNK - 1
    return {"Range": f"bytes={start}-{min(limit, end) if end is not None else limit}"}, start, end


@app.api_route("/preview/{video_id}", methods=["GET", "HEAD"], dependencies=[Depends(require_token)])
async def preview(
    video_id: str,
    request: Request,
    client: httpx.AsyncClient = Depends(_preview_client),
    artist: str = Query(default="", max_length=512),
    title: str = Query(default="", max_length=512),
    duration: float | None = Query(default=None),
) -> StreamingResponse:
    """Stream AAC, preserving byte ranges. HEAD probes need no audio body."""
    if not re.fullmatch(r"[A-Za-z0-9_-]{11}", video_id):
        raise HTTPException(status_code=400, detail="invalid video id")
    raw = request.headers.get("range", "")
    headers, start, requested_end = _audio_request(raw)
    try:
        async with asyncio.timeout(45):
            upstream = await _open_audio(client, video_id, artist, title, duration, headers)
    except TimeoutError as exc:
        raise HTTPException(504, "Timed out loading audio. Try again.") from exc

    passthrough = {k.lower(): v for k, v in upstream.headers.items()
                   if k.lower() in ("content-type", "content-length", "content-range", "accept-ranges")}
    passthrough["cache-control"] = "private, no-store"
    status = upstream.status_code
    span = re.fullmatch(r"bytes (\d+)-(\d+)/(\d+)", passthrough.get("content-range", ""))
    last = end = 0
    if status == 206 and span and start is not None:
        first, last, size = map(int, span.groups())
        end = min(size - 1, requested_end if requested_end is not None else size - 1)
        if first != start or last < first or last > end:
            await upstream.aclose()
            raise HTTPException(502, "Unexpected audio range")
        passthrough["content-length"] = str(end - start + 1)
        passthrough["accept-ranges"] = "bytes"
        if raw:
            passthrough["content-range"] = f"bytes {start}-{end}/{size}"
        else:
            status = 200
            passthrough.pop("content-range")

    async def chunks():
        part = upstream
        cursor = last + 1
        try:
            if request.method == "HEAD":
                return
            while True:
                async for chunk in part.aiter_bytes():
                    yield chunk
                if cursor > end:
                    break
                await part.aclose()
                stop = min(cursor + _AUDIO_CHUNK - 1, end)
                part = await _open_audio(client, video_id, artist, title, duration,
                                         {"Range": f"bytes={cursor}-{stop}"})
                if part.status_code != 206 or part.headers.get("content-range") != f"bytes {cursor}-{stop}/{size}":
                    raise RuntimeError("Audio version or range changed during playback")
                cursor = stop + 1
        finally:
            await part.aclose()

    return StreamingResponse(chunks(), status_code=status, headers=passthrough)


@app.post("/preview/warm", dependencies=[Depends(require_token)])
def preview_warm(body: PreviewWarmRequest) -> dict[str, int]:
    """Start extracting upcoming tracks so pressing next is instant."""
    ids = [v for v in body.videoIds if re.fullmatch(r"[A-Za-z0-9_-]{11}", v)]
    return {"started": _warm_previews(ids)}


@app.get("/home", dependencies=[Depends(require_token)])
def home_sections(refresh: bool = Query(default=False)) -> dict[str, Any]:
    """Top songs and Rediscover, from Navidrome play counts (cached 10 min)."""
    try:
        return library.home(refresh=refresh)
    except (importer.ImportError_, httpx.HTTPError) as exc:
        raise HTTPException(status_code=502, detail="Could not read your library") from exc


@app.post("/album-saves", dependencies=[Depends(require_token)])
def album_save(body: AlbumSaveRequest) -> dict[str, Any]:
    """Save a YT Music album: star its Navidrome album once tracks are indexed."""
    row = library.save_album(body.title, body.artist)
    ensure_reconciler()
    return {"albumId": row.get("album_id")}


@app.get("/library/albums/{album_id}/order", dependencies=[Depends(require_token)])
def library_album_order(album_id: str) -> dict[str, Any]:
    try:
        return {"tracks": album_order.recover(album_id)}
    except (importer.ImportError_, httpx.HTTPError) as exc:
        raise HTTPException(status_code=502, detail="Could not read your album") from exc


@app.get("/resolve", response_model=ResolveResponse, dependencies=[Depends(require_token)])
def resolve(url: str = Query(...)) -> ResolveResponse:
    """Resolve a YouTube/YT Music URL to video or playlist candidates."""
    kind, cands, title = _resolve_url(url)
    return ResolveResponse(kind=kind, candidates=cands, title=title)


@app.get("/album", response_model=AlbumResponse, dependencies=[Depends(require_token)])
def get_album(browseId: str = Query(..., min_length=4, max_length=64)) -> AlbumResponse:
    """Open a YTM album (from /search albums) as an ordered tracklist."""
    if not re.fullmatch(r"[A-Za-z0-9_-]+", browseId):
        raise HTTPException(status_code=400, detail="invalid album id")
    return _open_album(browseId)


@app.post("/jobs", response_model=JobResponse, dependencies=[Depends(require_token)])
async def create_job(request: Request) -> JobResponse:
    body = await request.json()
    overrides = None
    if body.get("overrides"):
        overrides = Overrides.model_validate(body["overrides"])
    video_id = body.get("videoId") or ""
    url = body.get("url")
    if not video_id and url:
        # extract video id from url
        m = re.search(r"(?:v=|youtu\.be/|shorts/)([\w-]{6,})", url)
        if m:
            video_id = m.group(1)
    if not video_id:
        raise HTTPException(status_code=400, detail="videoId or url required")
    if not re.fullmatch(r"[A-Za-z0-9_-]{6,64}", video_id):
        raise HTTPException(status_code=400, detail="invalid YouTube video id")
    targets = [
        target
        for target in (body.get("playlistIds") or [])
        if isinstance(target, str) and re.fullmatch(r"[A-Za-z0-9_-]{1,64}", target)
    ]
    reusable = store.find_reusable_job(video_id, overrides)
    if reusable:
        if targets:
            store.add_job_targets(reusable.id, targets)
        labels.remember(reusable.id, single=bool(targets and body.get("singleSave")), liked=bool(body.get("likeOnSave")))
        if targets and reusable.status == "done":
            _targets_ready.set()
        return JobResponse(job=reusable)
    # A connected label save can acknowledge as soon as its job is durable.
    # run_job always checks the library before acquiring a new recording.
    connected = downloader.cookies_file() or discovery.oauth_connected()
    existing = None
    if not (targets and body.get("singleSave") and connected):
        existing = await run_in_threadpool(_existing_download_result, video_id, overrides)
    if not existing and not connected:
        raise HTTPException(status_code=412, detail=downloader.COOKIES_REQUIRED_MESSAGE)
    job = store.create_job(videoId=video_id, url=url, overrides=overrides, existing_result=existing,
                           targets=targets)
    labels.remember(job.id, single=bool(targets and body.get("singleSave")), liked=bool(body.get("likeOnSave")))
    if targets and job.status == "done":
        _targets_ready.set()
    ensure_worker()
    _jobs_ready.set()
    return JobResponse(job=job)


@app.get("/jobs", response_model=JobsResponse, dependencies=[Depends(require_token)])
def list_jobs(limit: int = Query(50, ge=1, le=200)) -> JobsResponse:
    return JobsResponse(jobs=store.list_jobs(limit))


@app.get("/jobs/{job_id}", response_model=JobResponse, dependencies=[Depends(require_token)])
def get_job(job_id: str) -> JobResponse:
    job = store.get_job(job_id)
    if not job:
        raise HTTPException(status_code=404, detail="job not found")
    return JobResponse(job=job)


@app.post("/jobs/{job_id}/retry", response_model=JobResponse, dependencies=[Depends(require_token)])
def retry_job(job_id: str) -> JobResponse:
    previous = store.get_job(job_id)
    if previous and previous.status in ("failed", "cancelled"):
        existing = _existing_download_result(previous.videoId, previous.overrides, exclude_id=previous.id)
        if existing:
            job = store.update_job(job_id, status="done", stage="existing", progress=1, result=existing)
            return JobResponse(job=job)
    job = store.retry_job(job_id)
    if not job:
        raise HTTPException(status_code=404, detail="job not found")
    ensure_worker()
    return JobResponse(job=job)


@app.post("/jobs/{job_id}/cancel", response_model=JobResponse, dependencies=[Depends(require_token)])
def cancel_job(job_id: str) -> JobResponse:
    _set_cancel(job_id)
    job = store.cancel_job(job_id)
    if not job:
        raise HTTPException(status_code=404, detail="job not found")
    return JobResponse(job=job)


@app.delete("/jobs/{job_id}", response_model=OkResponse, dependencies=[Depends(require_token)])
def delete_job(job_id: str) -> OkResponse:
    if not store.delete_job(job_id):
        raise HTTPException(status_code=404, detail="job not found")
    return OkResponse(ok=True)


# ---------------------------------------------------------------------------
# search / resolve internals
# ---------------------------------------------------------------------------


@dataclass
class _SearchBundle:
    candidates: list[Candidate] = field(default_factory=list)
    albums: list[dict] = field(default_factory=list)
    top_artist: str = ""
    artists: list[ArtistResult] = field(default_factory=list)
    search_order: list[SearchOrderItem] = field(default_factory=list)
    album_job: Future[list[dict]] | None = None

    def __bool__(self) -> bool:
        # search_jobs reuses successful lookups. Let a failed or empty mixed
        # search retry even if the separate Albums tab is still running.
        return bool(self.candidates or self.albums or self.artists)

    def all_albums(self) -> list[dict]:
        """The Albums tab may fill gaps, but never delay the mixed results."""
        if self.album_job is None:
            return self.albums
        seen = {album["browseId"] for album in self.albums}
        extra = search_jobs.result(self.album_job, 0, [])
        return self.albums + [a for a in extra if a["browseId"] not in seen]


def _music_search(query: str, limit: int, *, include_videos: bool = False) -> _SearchBundle:
    """Prefer the mixed order with tagged songs and matching videos as fallbacks."""
    started = time.monotonic()
    # Submit the primary lookup before the filtered tabs so it can reuse an
    # idle worker's warm connection while other workers start up.
    meta = search_jobs.lookup(_search_metadata, query)
    songs = search_jobs.lookup(_search_ytmusic, query, limit)
    video_search = search_jobs.lookup(_search_ytmusic, query, limit, "videos") if include_videos else None
    words = set(re.findall(r"\w+", query.casefold()))

    # Prefer tagged songs, but keep a slow Songs tab from blocking videos.
    search_jobs.result(songs, 1 if video_search else 3, [])
    jobs = (songs, meta, video_search) if video_search else (songs,)
    while True:
        # Snapshot pending jobs before reading results so a completion
        # between these steps can never leave us waiting on the wrong job.
        pending = [job for job in jobs if not job.done()]
        hits = search_jobs.result(songs, 0, [])
        videos = search_jobs.result(video_search, 0, []) if video_search else []
        if not pending or (hits and not video_search):
            break
        mixed = search_jobs.result(meta, 0, _SearchBundle()) if video_search else _SearchBundle()
        if mixed.search_order and mixed.search_order[0].type in ("artist", "album"):
            break
        candidates = hits + mixed.candidates + videos
        if any(words.issubset(re.findall(r"\w+", f"{c.title} {c.channel}".casefold()))
               for c in candidates):
            break
        if hits and any(is_album_intent(query, a["title"], a["artist"]) for a in mixed.albums):
            break
        # Both deadlines include the head start. A near match is usable
        # as a fallback, so don't make it wait out a cold-start timeout.
        remaining = started + (5 if candidates else 7) - time.monotonic()
        if remaining <= 0:
            break
        wait(pending, timeout=remaining, return_when=FIRST_COMPLETED)

    # A matching filtered song says nothing about the mixed result's readiness.
    # Give the primary lookup its own deadline, including the Songs head start.
    # If the other tabs were slow, never add a second wait to their timeout.
    if video_search:
        budget = max(0, started + 1.75 - time.monotonic()) if not meta.done() else 0
    else:
        budget = 0.15 if hits else 0.5
    mixed = search_jobs.result(meta, budget, _SearchBundle())
    albums = mixed.all_albums()
    # Include jobs that completed during the final metadata wait.
    timed_out = any(not job.done() or job.cancelled() for job in jobs)
    hits = search_jobs.result(songs, 0, [])
    if video_search:
        # Songs in the artist card often omit the artist and album. Use the
        # richer Songs-tab entry with the same video ID when it is available.
        known = {c.videoId for c in hits}
        other = mixed.candidates + search_jobs.result(video_search, 0, [])
        videos = [c for c in other if c.videoId not in known]
    if timed_out and not (hits or videos or albums or (video_search and mixed.artists)):
        raise HTTPException(503, "Search is taking too long. Try again.")
    if any(is_album_intent(query, a["title"], a["artist"]) for a in albums):
        expanded = search_jobs.lookup(_album_candidates, query, slow=True)
        hits = hits + search_jobs.result(expanded, 0.1, [])
    return _SearchBundle(candidates=hits + videos, albums=albums, top_artist=mixed.top_artist,
                         artists=mixed.artists, search_order=mixed.search_order)


def _album_candidates(query: str, max_albums: int = 2) -> list[Candidate]:
    """Expand top YTM album matches into playable track candidates.

    Songs-only YTM search never returns album tracks, and some albums
    (e.g. Drake's Views, J. Cole's 4 Your Eyez Only) are API-restricted
    (get_album tracks have no videoId). Their audio playlists still
    resolve via yt-dlp, so expand those into candidates tagged with the
    album name — ranking boosts album matches (§9.2).
    """
    try:
        from rapidfuzz import fuzz as _fuzz

        mixed = search_jobs.result(search_jobs.lookup(_search_metadata, query), 2, _SearchBundle())
        albums = mixed.all_albums()
        if not albums:
            return []
        import re as _re

        query_terms = set(_re.findall(r"\w+", query.casefold()))
        gated: list[dict] = []
        for a in albums:
            title = (a.get("title") or "").strip()
            if not title:
                continue
            # The album title itself must appear in the query (full or
            # word-wise). Without this, a song query like "Drake Passionfruit"
            # expands a karaoke album that merely contains the song title and
            # its boosted tracks bury the exact song match.
            title_terms = set(_re.findall(r"\w+", title.casefold()))
            if title.casefold() not in query.casefold() and not (
                title_terms and title_terms <= query_terms
            ):
                continue
            # Same for the album artist: otherwise a knockoff album with a
            # matching title ("4 your Your Eyez Only" by Sadmethod) wins over
            # the real record on Topic bonus alone.
            artist = (a.get("artist") or "").strip()
            if artist:
                artist_terms = set(_re.findall(r"\w+", artist.casefold()))
                if (
                    artist.casefold() not in query.casefold()
                    and not (artist_terms and artist_terms <= query_terms)
                    and _fuzz.WRatio(artist, query) < 70
                ):
                    continue
            if _fuzz.WRatio(query, f"{a['artist']} {a['title']}") < 55:
                continue
            gated.append(a)
        scored = sorted(
            gated,
            key=lambda a: _fuzz.WRatio(query, f"{a['artist']} {a['title']}"),
            reverse=True,
        )
        picked = scored[:max_albums]
        if not picked:
            return []
        with ThreadPoolExecutor(max_workers=max_albums) as pool:
            futs = [pool.submit(_expand_album, a) for a in picked]
            out: list[Candidate] = []
            for f in futs:
                try:
                    out.extend(f.result())
                except Exception as e:
                    log.warning("album expansion failed: %s", e)
            return out
    except Exception as e:
        log.warning("album candidate search failed: %s", e)
        return []


def _search_thumbnails(row: dict) -> list[Thumbnail]:
    images = row.get("thumbnails")
    if not isinstance(images, list):
        return []
    return [
        Thumbnail(url=t["url"], width=t["width"] if isinstance(t.get("width"), int) else 0,
                  height=t["height"] if isinstance(t.get("height"), int) else 0)
        for t in images if isinstance(t, dict) and isinstance(t.get("url"), str) and t["url"]
    ]


def _first_artist(row: dict) -> dict:
    artists = row.get("artists")
    if isinstance(artists, list) and artists and isinstance(artists[0], dict):
        return artists[0]
    return {}


def _album_entry(r: dict) -> dict | None:
    key, title = r.get("browseId"), r.get("title")
    if not isinstance(key, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", key):
        return None
    if not isinstance(title, str) or not title.strip():
        return None
    explicit = r.get("isExplicit")
    year = str(r.get("year"))
    artist = _first_artist(r).get("name")
    return {
        "browseId": key,
        "title": title.strip(),
        "artist": artist if isinstance(artist, str) else "",
        "year": int(year) if year.isdecimal() and len(year) == 4 else None,
        "explicit": explicit if isinstance(explicit, bool) else None,
        "thumbnails": _search_thumbnails(r),
    }


def _search_metadata(query: str, limit: int = 5) -> _SearchBundle:
    """Take the order from unfiltered search. Featured artists nest their ID and name."""
    bundle = _SearchBundle(album_job=search_jobs.lookup(_search_albums, query, limit, slow=True))
    try:
        results = discovery.ytmusic_call("search", query, limit=limit) or []
    except Exception as e:
        log.warning("ytmusicapi unfiltered search failed: %s", type(e).__name__)
        return bundle

    seen: set[tuple[str, str]] = set()
    featured = ""
    for r in results:
        if not isinstance(r, dict) or not r.get("isAvailable", True):
            continue
        result_type = r.get("resultType")
        # Only the consecutive tracks under the featured artist omit credits.
        if result_type != "song" or r.get("artists"):
            featured = ""
        kind = "song" if result_type == "video" else result_type
        if kind not in ("song", "album", "artist"):
            continue
        key = r.get("videoId") if kind == "song" else r.get("browseId")
        if kind == "artist":
            first = _first_artist(r)
            key = key or first.get("id")
            name = r.get("artist") or r.get("title") or first.get("name")
            if not isinstance(name, str) or not name.strip():
                continue
            name = name.strip()
        if not isinstance(key, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", key) or (kind, key) in seen:
            continue
        try:
            if kind == "song":
                song = _ytmusic_candidate(r, video=result_type == "video")
                if not song.title.strip():
                    continue
                song.channel = song.channel or featured
                bundle.candidates.append(song)
            elif kind == "album":
                album = _album_entry(r)
                if not album:
                    continue
                bundle.albums.append(album)
            else:
                bundle.artists.append(ArtistResult(browseId=key, name=name, thumbnails=_search_thumbnails(r)))
                if not bundle.search_order:
                    featured = name
                if not bundle.top_artist:
                    bundle.top_artist = name
        except (ValidationError, ValueError, TypeError, AttributeError):
            # A malformed optional card must not discard the remaining results.
            continue
        seen.add((kind, key))
        bundle.search_order.append(SearchOrderItem(type=kind, id=key))
    return bundle


def _search_albums(query: str, limit: int = 5) -> list[dict]:
    """Secondary albums-only enrichment; never on the response critical path."""
    albums: list[dict] = []
    seen: set[str] = set()
    try:
        results = discovery.ytmusic_call("search", query, filter="albums", limit=limit) or []
    except Exception as e:
        log.warning("ytmusicapi album search failed: %s", e)
        return []
    for r in results:
        if not isinstance(r, dict) or not r.get("isAvailable", True):
            continue
        album = _album_entry(r)
        if album and album["browseId"] not in seen:
            seen.add(album["browseId"])
            albums.append(album)
    return albums


# Expansion cache: browseId → (expires_at, tracks), plus full /album responses
# under an "open:" key so clearing this cache resets both views. Album
# tracklists barely change; never pay the catalog or playlist extraction twice
# in an hour. Only successful, non-empty results are cached.
_ALBUM_CACHE_TTL = 3600.0
_ALBUM_CACHE_MAX = 64
_ALBUM_OPEN_PREFIX = "open:"
_album_cache: dict[str, tuple[float, Any]] = {}
_album_cache_lock = threading.Lock()
_album_open_inflight: dict[str, Future] = {}


def _norm_title(t: str) -> str:
    return re.sub(r"\s+", " ", (t or "").casefold().strip())


def _row_thumbnails(row: dict) -> list[Thumbnail]:
    images = row.get("thumbnails")
    if not isinstance(images, list):
        return []
    out: list[Thumbnail] = []
    for image in images:
        if not isinstance(image, dict) or not isinstance(image.get("url"), str) or not image["url"]:
            continue
        width = image.get("width")
        height = image.get("height")
        out.append(Thumbnail(
            url=image["url"],
            width=width if isinstance(width, int) else 0,
            height=height if isinstance(height, int) else 0,
        ))
    return out


def _first_artist_name(row: dict, default: str = "") -> str:
    artists = row.get("artists")
    if isinstance(artists, list):
        for artist in artists:
            if isinstance(artist, dict):
                name = artist.get("name")
                if isinstance(name, str) and name.strip():
                    return name
            elif isinstance(artist, str) and artist.strip():
                return artist
    artist = row.get("artist")
    if isinstance(artist, str) and artist.strip():
        return artist
    return default


def _track_duration(track: dict) -> float:
    value = track.get("duration_seconds")
    if value is None:
        value = track.get("duration")
    if isinstance(value, bool):
        return 0.0
    if isinstance(value, str):
        value = value.strip()
        if not value:
            return 0.0
        if ":" in value:
            try:
                total = 0.0
                for part in value.split(":"):
                    total = total * 60 + float(part)
                return max(total, 0.0)
            except ValueError:
                return 0.0
        try:
            value = float(value)
        except ValueError:
            return 0.0
    try:
        return max(float(value or 0), 0.0)
    except (TypeError, ValueError):
        return 0.0


def _cache_album_tracks(browse_id: str, cands: list[Candidate]) -> None:
    with _album_cache_lock:
        if len(_album_cache) >= _ALBUM_CACHE_MAX:
            _album_cache.pop(next(iter(_album_cache)))
        _album_cache[browse_id] = (
            time.monotonic() + _ALBUM_CACHE_TTL,
            [c.model_copy() for c in cands],
        )


def _album_info(browse_id: str) -> dict:
    """Use the warm public catalog client, then the signed-in fallback."""
    try:
        info = discovery._public_search("get_album", browse_id)
        if isinstance(info, dict) and info:
            return info
    except Exception as e:
        log.info("public get_album failed for %s (%s), trying authenticated fallback",
                 browse_id, type(e).__name__)
    info = discovery.ytmusic_call("get_album", browse_id)
    if not isinstance(info, dict):
        raise ValueError("Invalid album response")
    return info


def _album_result(browse_id: str, info: dict) -> AlbumResult:
    explicit = info.get("isExplicit")
    return AlbumResult(
        browseId=browse_id,
        title=info.get("title") or "",
        artist=_first_artist_name(info),
        year=info.get("year"),
        explicit=explicit if isinstance(explicit, bool) else None,
        thumbnails=_row_thumbnails(info),
    )


def _direct_album_candidates(
    info: dict,
    album_title: str,
    album_artist: str,
    album_explicit: bool | None,
    album_thumbs: list[Thumbnail],
) -> list[Candidate] | None:
    """Return ordered tracks only when every track is safe to use directly.

    Any missing/unavailable ID or unusable metadata returns None so the caller
    falls back to the audio playlist without dropping tracks or inventing
    playability.
    """
    tracks = info.get("tracks")
    if not isinstance(tracks, list) or not tracks:
        return None
    out: list[Candidate] = []
    for position, track in enumerate(tracks, 1):
        if not isinstance(track, dict):
            return None
        video_id = track.get("videoId")
        if not isinstance(video_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", video_id):
            return None
        if track.get("isAvailable") is False:
            return None
        title = track.get("title")
        if not isinstance(title, str) or not title.strip():
            return None
        channel = _first_artist_name(track, album_artist)
        if not channel:
            return None
        explicit = track.get("isExplicit")
        out.append(Candidate(
            videoId=video_id,
            source="ytmusic",
            title=title,
            channel=channel,
            album=album_title,
            track=position,
            durationSec=_track_duration(track),
            views=parse_views(track.get("views")),
            thumbnails=_row_thumbnails(track) or album_thumbs,
            badges=["has-metadata"],
            explicit=explicit if isinstance(explicit, bool) else album_explicit,
        ))
    return out


def _build_album_response(browse_id: str) -> AlbumResponse:
    try:
        info = _album_info(browse_id)
    except Exception as e:
        log.warning("get_album failed for %s: %s", browse_id, e)
        raise HTTPException(status_code=502, detail="Could not load this album") from e
    album = _album_result(browse_id, info)
    # Playlist order, NOT score order — opening an album shows the record.
    cands = _expand_album({
        "browseId": browse_id,
        "title": album.title,
        "artist": album.artist,
        "_info": info,
    })
    if not cands:
        raise HTTPException(status_code=502, detail="No playable tracks found for this album")
    return AlbumResponse(album=album, candidates=cands)


def _open_album(browse_id: str) -> AlbumResponse:
    key = _ALBUM_OPEN_PREFIX + browse_id
    with _album_cache_lock:
        hit = _album_cache.get(key)
        if hit and hit[0] > time.monotonic() and isinstance(hit[1], AlbumResponse):
            return hit[1].model_copy(deep=True)
        inflight = _album_open_inflight.get(browse_id)
        if inflight is None:
            inflight = Future()
            _album_open_inflight[browse_id] = inflight
            leader = True
        else:
            leader = False
    if not leader:
        return inflight.result().model_copy(deep=True)
    try:
        response = _build_album_response(browse_id)
    except BaseException as exc:
        with _album_cache_lock:
            if _album_open_inflight.get(browse_id) is inflight:
                _album_open_inflight.pop(browse_id, None)
            inflight.set_exception(exc)
        raise
    with _album_cache_lock:
        if _album_open_inflight.get(browse_id) is inflight:
            _album_open_inflight.pop(browse_id, None)
        if len(_album_cache) >= _ALBUM_CACHE_MAX:
            _album_cache.pop(next(iter(_album_cache)))
        _album_cache[key] = (
            time.monotonic() + _ALBUM_CACHE_TTL,
            response.model_copy(deep=True),
        )
    inflight.set_result(response)
    return response.model_copy(deep=True)


_BROWSER_UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/146.0.0.0 Safari/537.36"
)


# Known Premium-gated ATV upload (Drake — Keep The Family Close). If the
# connected account can extract it, it has the Music Premium entitlement.
_PREMIUM_PROBE_VIDEO = "6kZqGhC6dQs"
# Public video used to prove cookies authenticate when the premium probe
# is inconclusive (probe video deleted/region-blocked).
_AUTH_PROBE_VIDEO = "dQw4w9WgXcQ"


def _run_yt_probe(video_id: str) -> tuple[bool, str]:
    """(ok, stderr) for a quiet extraction of one video with current cookies."""
    import subprocess

    # Let the existing boot probe also initialize the interactive player.
    # A miss falls through to the full probe and its diagnostic messages.
    if video_id == _PREMIUM_PROBE_VIDEO:
        previews.prepare_session()
        if previews.prepared_url(video_id):
            return True, ""
    try:
        r = subprocess.run(
            ytdlp_cmd("--no-playlist", "-f", "bestaudio", "--simulate", "-q",
                      f"https://www.youtube.com/watch?v={video_id}"),
            capture_output=True, text=True, timeout=90,
        )
        return r.returncode == 0, (r.stderr or "")
    except (OSError, subprocess.TimeoutExpired) as e:
        return False, str(e)


def _cookies_authenticated() -> bool:
    """True when YouTube treats the stored cookies as a signed-in session.

    The account page's page-config carries ``"LOGGED_IN": true`` only for
    authenticated requests — the same signal yt-dlp uses. Without this,
    invalid cookies and a free account are indistinguishable: both get
    the "Music Premium members only" error on gated tracks. Two attempts:
    YouTube serves consent variants at random, so a single miss proves
    nothing (real gated extractions keep working meanwhile)."""
    import time as _time

    import httpx

    jar = downloader.read_cookies_dict()
    if not jar:
        return False
    for attempt in range(3):
        try:
            with httpx.Client(timeout=15, follow_redirects=True,
                              headers={"User-Agent": _BROWSER_UA}) as client:
                resp = client.get("https://www.youtube.com/feed/you", cookies=jar)
            if resp.status_code == 200 and re.search(
                    r'"LOGGED_IN"\s*:\s*true', resp.text):
                return True
        except httpx.HTTPError as exc:
            log.info("auth-cookie check attempt %d failed: %s", attempt + 1, exc)
        if attempt < 2:
            _time.sleep(1.5)
    return False


def _probe_youtube_auth() -> tuple[bool, bool, str]:
    """(verified, premium, message) for the currently stored cookies.

    Verifies the session against YouTube itself, then runs yt-dlp against
    a known Premium-gated track, so the Settings page can state plainly
    whether the file authenticates and whether it carries Premium.

    Sign-in evidence comes from the live managed browser when available
    (what Google considers logged-in right now) and only from the page
    scrape for manual-cookie mode: the page check is consent-variant
    flaky while the gated extraction itself keeps working."""
    if session.browser_enabled():
        managed_login = session.browser_logged_in()
        if managed_login is None:
            # Browser unreachable — fall through to the page check.
            pass
        elif managed_login:
            return _premium_probe()
        else:
            return False, False, (
                "The managed browser signed out — a re-login will be attempted automatically.")
    if not _cookies_authenticated():
        return False, False, "YouTube rejected these cookies — export them again while signed in."
    return _premium_probe()


def _premium_probe() -> tuple[bool, bool, str]:
    ok, err = _run_yt_probe(_PREMIUM_PROBE_VIDEO)
    if ok:
        return True, True, "YouTube Music Premium connected"
    low = err.casefold()
    if "music premium" in low:
        return True, False, "Signed in, but this account has no YouTube Music Premium entitlement."
    if "unavailable" in low or "private" in low or "removed" in low:
        ok2, err2 = _run_yt_probe(_AUTH_PROBE_VIDEO)
        if ok2:
            return True, False, "Signed in (Premium entitlement could not be verified)."
        return False, False, (err2.strip().splitlines()[-1][:200] if err2.strip()
                              else "YouTube probe failed.")
    return True, False, "Signed in; Premium entitlement could not be verified right now."


def _expand_album(album: dict, info: dict | None = None) -> list[Candidate]:
    """Resolve one YTM album to ordered playable tracks.

    Use the get_album tracklist directly when it is complete and safe; otherwise
    fall back to the audio playlist without fetching the album again.
    """
    import json
    import subprocess

    browse_id = album["browseId"]
    with _album_cache_lock:
        hit = _album_cache.get(browse_id)
        if hit and hit[0] > time.monotonic() and isinstance(hit[1], list):
            return [c.model_copy() for c in hit[1]]

    if info is None:
        info = album.get("_info")
    if not isinstance(info, dict) or not info:
        info = _album_info(browse_id)
    album_title = info.get("title") or album.get("title") or ""
    album_artist = _first_artist_name(info) or album.get("artist") or ""
    explicit = info.get("isExplicit")
    album_explicit = explicit if isinstance(explicit, bool) else None
    album_thumbs = _row_thumbnails(info)
    direct = _direct_album_candidates(
        info, album_title, album_artist, album_explicit, album_thumbs,
    )
    if direct is not None:
        log.info("album expansion %r → %d tracks (direct)", album_title, len(direct))
        _cache_album_tracks(browse_id, direct)
        return [c.model_copy() for c in direct]

    playlist_id = info.get("audioPlaylistId")
    if not playlist_id:
        return []
    # Per-track explicit flags from YTM's own tracklist.
    track_explicit: dict[str, bool] = {}
    for t in info.get("tracks") or []:
        if not isinstance(t, dict):
            continue
        nt = _norm_title(t.get("title") or "")
        if not nt:
            continue
        if isinstance(t.get("isExplicit"), bool):
            track_explicit[nt] = t["isExplicit"]
    if shutil.which("yt-dlp") is None:
        return []
    cmd = [
        *ytdlp_cmd(),
        "--dump-single-json",
        "--flat-playlist",
        f"https://music.youtube.com/playlist?list={playlist_id}",
    ]
    out = subprocess.run(cmd, capture_output=True, text=True, timeout=45)
    if out.returncode != 0:
        log.warning("album playlist extract failed for %s: %s", album_title, out.stderr[-300:])
        return []
    data = json.loads(out.stdout)
    cands: list[Candidate] = []
    for position, e in enumerate(data.get("entries") or [], 1):
        if not e:
            continue
        vid = e.get("id")
        if not vid:
            url = e.get("url") or ""
            m = re.search(r"v=([\w-]{6,})", url)
            if m:
                vid = m.group(1)
        if not vid:
            continue
        title = e.get("title") or ""
        thumbs = [
            Thumbnail(url=t.get("url", ""), width=t.get("width", 0), height=t.get("height", 0))
            for t in (e.get("thumbnails") or [])
            if t.get("url")
        ] or album_thumbs
        try:
            duration = float(e.get("duration") or 0)
        except (TypeError, ValueError):
            duration = 0.0
        vc = e.get("view_count")
        cands.append(
            Candidate(
                videoId=vid,
                source="ytmusic",
                title=title,
                channel=e.get("channel") or e.get("uploader") or album_artist,
                album=album_title,
                track=e.get("playlist_index") or position,
                durationSec=duration,
                views=int(vc) if isinstance(vc, (int, float)) else None,
                thumbnails=thumbs,
                badges=["has-metadata"],
                explicit=track_explicit.get(_norm_title(title), album_explicit),
            )
        )
    log.info("album expansion %r → %d tracks", album_title, len(cands))
    if cands:
        _cache_album_tracks(browse_id, cands)
    return cands


def _ytmusic_candidate(r: dict, *, video: bool = False) -> Candidate:
    dur = r.get("duration_seconds") or r.get("duration") or 0
    if isinstance(dur, str):
        try:
            parts = [int(x) for x in dur.split(":")]
            dur = sum(p * (60 ** (len(parts) - i - 1)) for i, p in enumerate(parts))
        except Exception:
            dur = 0
    channel = _first_artist(r).get("name") or r.get("artist") or ""
    views = parse_views(r.get("views"))
    alb = r.get("album") or {}
    return Candidate(
        videoId=r["videoId"],
        source="youtube" if video else "ytmusic",
        title=r.get("title") or "",
        channel=channel or "",
        album=alb.get("name") or None,
        durationSec=float(dur or 0),
        views=views,
        thumbnails=_search_thumbnails(r),
        badges=[] if video else ["has-metadata"],
        explicit=r.get("isExplicit") if isinstance(r.get("isExplicit"), bool) else None,
    )


def _search_ytmusic(query: str, limit: int, kind: str = "songs") -> list[Candidate]:
    try:
        results = discovery.ytmusic_call("search", query, filter=kind, limit=limit)
        return [_ytmusic_candidate(r, video=kind == "videos") for r in results or []
                if r.get("videoId") and r.get("isAvailable", True)]
    except Exception as e:
        log.warning("ytmusicapi search failed: %s", e)
        return []


def _search_yt_dlp(query: str, limit: int) -> list[Candidate]:
    """Plain YouTube ytsearch — covers content YT Music misses (§3.4, §8.3)."""
    try:
        entries = previews.search_videos(query, limit)
        cands: list[Candidate] = []
        for e in entries:
            vid = e.get("id")
            if not vid:
                continue
            thumbs = [
                Thumbnail(url=t.get("url", ""), width=t.get("width", 0), height=t.get("height", 0))
                for t in (e.get("thumbnails") or [])
                if t.get("url")
            ]
            vc = e.get("view_count")
            cands.append(
                Candidate(
                    videoId=vid,
                    source="youtube",
                    title=e.get("title") or "",
                    channel=e.get("channel") or e.get("uploader") or "",
                    durationSec=float(e.get("duration") or 0),
                    views=int(vc) if isinstance(vc, (int, float)) else None,
                    thumbnails=thumbs,
                )
            )
        return cands
    except Exception as e:
        log.warning("yt-dlp search error: %s", e)
        return []


_YT_URL = re.compile(
    r"^https?://(?:www\.|m\.|music\.)?(?:youtube\.com|youtu\.be)/", re.I
)


def _resolve_url(url: str) -> tuple[str, list[Candidate], str | None]:
    if not _YT_URL.match(url):
        raise HTTPException(status_code=400, detail="not a YouTube URL")

    is_playlist = bool(re.search(r"[?&]list=|/playlist|/browse/", url))
    is_albumish = "/browse/" in url and "music.youtube.com" in url

    try:
        info = downloader.extract_info(url)
    except DownloadError as e:
        raise HTTPException(status_code=502, detail=str(e))

    # Single video
    if info.get("_type") != "playlist" and info.get("id") and not is_playlist:
        c = _info_to_candidate(info, source="youtube")
        return "video", [c], info.get("title")

    # Playlist / album
    entries = info.get("entries") or []
    title = info.get("title")
    kind = "album" if is_albumish else "playlist"
    cands = []
    for e in entries:
        if not e:
            continue
        if e.get("id") is None and e.get("url"):
            # sometimes flat entries only have url
            m = re.search(r"v=([\w-]+)", e.get("url", ""))
            if m:
                e = {**e, "id": m.group(1)}
        if not e.get("id"):
            continue
        cands.append(_info_to_candidate(e, source="youtube"))
    if not cands and info.get("id"):
        cands = [_info_to_candidate(info, source="youtube")]
        kind = "video"
    return kind, cands, title


def _info_to_candidate(info: dict, *, source: str) -> Candidate:
    thumbs_raw = info.get("thumbnails") or []
    thumbs = [
        Thumbnail(url=t.get("url", ""), width=t.get("width", 0), height=t.get("height", 0))
        for t in thumbs_raw
        if t.get("url")
    ]
    channel = (
        info.get("channel")
        or info.get("uploader")
        or (info.get("artist") or "")
        or ""
    )
    return Candidate(
        videoId=info.get("id") or "",
        source=source,  # type: ignore[arg-type]
        title=info.get("title") or "",
        channel=channel,
        durationSec=float(info.get("duration") or 0),
        thumbnails=thumbs,
        badges=[],
    )
