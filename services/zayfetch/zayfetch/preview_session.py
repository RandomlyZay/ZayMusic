"""Prepare shared Music client state outside a tap.

Only the interactive path uses this adapter to the pinned yt-dlp version.
Every track still has its own authenticated player request and yt-dlp format
selection. On any incompatibility the caller uses ordinary extraction.
"""

from __future__ import annotations

import copy
import logging
import os
import threading
import time
from concurrent.futures import Future, ThreadPoolExecutor, wait
from dataclasses import dataclass, field
from queue import Empty, Full, LifoQueue

from . import downloader, preview_runtime

log = logging.getLogger(__name__)


@dataclass(eq=False, repr=False)
class Setup:
    stamp: tuple[int, int]
    deadline: float
    landing: str
    web: dict
    premium: bool
    music: dict
    player_url: str
    player: str
    # One active tap plus the two speculative workers. Never use a
    # YoutubeDL instance concurrently, or share one with search/downloads.
    idle: LifoQueue = field(default_factory=lambda: LifoQueue(3))
    retired: bool = False
    lock: threading.Lock = field(default_factory=threading.Lock)

    def install(self, ydl):
        ie = ydl.get_info_extractor("Youtube")
        ie.initialize()
        config = ie._download_ytcfg
        load = ie._load_player
        # Don't retain this pool through the extractors when a session rotates.
        music, url, player = self.music, self.player_url, self.player
        ie._download_ytcfg = lambda client, video_id: (
            copy.deepcopy(music) if client == "web_music" else config(client, video_id))
        ie._load_player = lambda video_id, player_url, **kw: (
            player if player_url == url else load(video_id, player_url, **kw))
        preview_runtime.install(ie)

    def resolve(self, video_id, factory):
        try:
            ydl = self.idle.get_nowait()
        except Empty:
            ydl = factory()
            try:
                self.install(ydl)
            except BaseException:
                ydl.close()
                raise
        try:
            return self._audio(ydl, video_id)
        finally:
            self.release(ydl)

    def release(self, ydl):
        with self.lock:
            if not self.retired:
                try:
                    self.idle.put_nowait(ydl)
                    return
                except Full:
                    pass
        ydl.close()

    def retire(self):
        """Close the clients. An impersonating client that is only dropped keeps its thread forever."""
        with self.lock:
            self.retired = True
        while True:
            try:
                self.idle.get_nowait().close()
            except Empty:
                return

    def _audio(self, ydl, video_id):
        # No watch-page metadata, comments, images or chapters are needed.
        # Reuse only the general landing page and its account context.
        ie = ydl.get_info_extractor("Youtube")
        clients = ie._get_requested_clients(f"https://www.youtube.com/watch?v={video_id}", {}, self.premium)
        responses, players = ie._extract_player_responses(
            clients, video_id, self.landing, ie._webpage_client, copy.deepcopy(self.web), self.premium)
        details = [p["videoDetails"] for p in responses if p.get("videoDetails")]
        if not details or any(d.get("videoId") != video_id or d.get("isLive") for d in details):
            return None
        micro = [p["microformat"]["playerMicroformatRenderer"] for p in responses
                 if (p.get("microformat") or {}).get("playerMicroformatRenderer")]
        _, _, formats, _ = ie._list_formats(
            video_id, micro, details, responses, players, int(details[0]["lengthSeconds"]))
        info = ydl.process_video_result(
            {"id": video_id, "title": details[0]["title"], "formats": formats}, download=False)
        if (info and info.get("id") == video_id and info.get("ext") == "m4a"
                and (info.get("url") or "").startswith("https://")):
            return info["url"]
        return None


_setup: Setup | None = None
_refresh_lock = threading.Lock()
_refresh = ThreadPoolExecutor(max_workers=2, thread_name_prefix="preview-setup")
_preparing: Future | None = None


def _stamp():
    path = downloader.cookies_file()
    if path:
        try:
            stat = os.stat(path)
            return stat.st_ino, stat.st_mtime_ns
        except OSError:
            pass
    return None


def current():
    value = _setup
    if value and time.monotonic() < value.deadline and value.stamp == _stamp():
        return value
    return None


def prepare(factory, *, timeout=None):
    """Coalesce boot, session refresh and a miss after a credential rotation."""
    global _preparing
    with _refresh_lock:
        if current() or not _stamp():
            return
        if _preparing is None or _preparing.done():
            _preparing = _refresh.submit(_prepare, factory)
        task = _preparing
    try:
        task.result(timeout)
    except TimeoutError:
        pass


def _music_config(factory):
    ydl = factory()
    ie = ydl.get_info_extractor("Youtube")
    ie.initialize()
    music = ie._download_ytcfg("web_music", None)
    url = ie._extract_player_url(music)
    if not music or not url:
        return None
    # This public, versioned script is the only resource that can outlive
    # the session. Never carry over an old login or its client configuration.
    previous = _setup
    player = (previous.player if previous and url == previous.player_url
              else ie._load_player(video_id=None, player_url=url, fatal=True))
    return ydl, music, url, player


def _replace(value):
    global _setup
    previous, _setup = _setup, value
    if previous:
        previous.retire()


def _prepare(factory):
    # A managed export can race the boot probe. In that case prepare once
    # more from the new session instead of leaving playback cold until a tick.
    for _ in range(2):
        stamp = _stamp()
        if not stamp:
            _replace(None)
            return
        clients = []
        config = None

        def client():
            clients.append(factory())
            return clients[-1]

        try:
            # Each independent site request has its own client. Both go into
            # the pool once the configuration is complete.
            config = _refresh.submit(_music_config, client)
            ydl = client()
            ie = ydl.get_info_extractor("Youtube")
            ie.initialize()
            landing = ie._download_webpage("https://www.youtube.com/", None)
            web = ie.extract_ytcfg(None, landing)
            premium = ie._is_premium_subscriber(ie.extract_yt_initial_data(None, landing, fatal=False))
            loaded = config.result()
            if not landing or not web or not loaded:
                return
            second, music, url, player = loaded
            if player and stamp == _stamp():
                value = Setup(stamp, time.monotonic() + 3600, landing, web, premium, music, url, player)
                for ready in (ydl, second):
                    value.install(ready)
                    value.idle.put_nowait(ready)
                clients.clear()
                _replace(value)
                return
        except Exception as exc:
            log.info("Preview preparation unavailable (%s)", type(exc).__name__)
            return
        finally:
            if config:
                wait([config])
            for unused in clients:
                unused.close()
