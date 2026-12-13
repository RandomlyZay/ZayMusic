"""Share the opening audio bytes between a warm-up, the iOS probe and playback."""

from __future__ import annotations

import asyncio
import re
import time
from collections import OrderedDict
from dataclasses import dataclass

import httpx

PREFIX = 128 * 1024
MAX_TRACKS = 32  # at most 4 MiB of audio
AUDIO_TYPES = {"audio/mp4", "audio/x-m4a", "video/mp4"}


@dataclass
class Start:
    expires: float
    size: int
    mime: str
    data: bytes


class AudioStarts:
    """Owned by the service event loop. Always resolve the URL before lookup."""

    def __init__(self, client: httpx.AsyncClient):
        self.client = client
        self.loop = asyncio.get_running_loop()
        self.cache: OrderedDict[str, Start] = OrderedDict()
        self.pending: dict[str, asyncio.Task] = {}
        self.closed = False

    async def close(self):
        self.closed = True
        tasks = list(self.pending.values())
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        await self.client.aclose()

    def warm(self, url):
        # The extraction future can complete on a worker thread.
        if not self.closed and not self.loop.is_closed():
            self.loop.call_soon_threadsafe(self._start, url, 2)

    def _get(self, url):
        hit = self.cache.get(url)
        if hit and hit.expires > time.monotonic():
            self.cache.move_to_end(url)
            return hit
        self.cache.pop(url, None)
        return None

    def _start(self, url, limit):
        if not self.closed and not self._get(url) and url not in self.pending and len(self.pending) < limit:
            self.pending[url] = self.loop.create_task(self._fetch(url))

    async def _fetch(self, url):
        try:
            async with asyncio.timeout(2), self.client.stream(
                    "GET", url, headers={"Range": f"bytes=0-{PREFIX - 1}"}) as response:
                span = re.fullmatch(r"bytes 0-(\d+)/(\d+)", response.headers.get("content-range", ""))
                mime = response.headers.get("content-type", "").partition(";")[0].lower()
                if response.status_code != 206 or not span or mime not in AUDIO_TYPES:
                    return
                last, size = map(int, span.groups())
                if last + 1 != min(size, PREFIX):
                    return
                data = bytearray()
                async for chunk in response.aiter_bytes():
                    if len(data) + len(chunk) > last + 1:
                        return
                    data.extend(chunk)
                if len(data) == last + 1:
                    self.cache[url] = Start(time.monotonic() + 180, size, mime, bytes(data))
                    while len(self.cache) > MAX_TRACKS:
                        self.cache.popitem(last=False)
        except (OSError, TimeoutError, httpx.HTTPError):
            pass  # Always leave ordinary streaming available.
        finally:
            self.pending.pop(url, None)

    async def opening(self, url: str, headers: dict) -> httpx.Response | None:
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", headers.get("Range", ""))
        if not match:
            return None
        first, last = map(int, match.groups())
        if first >= PREFIX or first > last:
            return None
        if first == 0 and last <= 1:
            # AVFoundation's two-byte check is immediately followed by an
            # opening range. Fetch both in the same CDN request.
            self._start(url, 4)
        if task := self.pending.get(url):
            await asyncio.shield(task)
        hit = self._get(url)
        if not hit or first >= len(hit.data):
            return None
        # The streaming route continues an opening request from the next
        # byte. Later chunks must be returned exactly as requested.
        if first and last >= len(hit.data):
            return None
        end = min(last, len(hit.data) - 1)
        return httpx.Response(206, content=hit.data[first:end + 1], headers={
            "content-type": hit.mime, "accept-ranges": "bytes",
            "content-range": f"bytes {first}-{end}/{hit.size}",
        })
