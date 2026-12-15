"""Coalesce simultaneous public catalog reads and bound the stored responses."""

import threading
import time
from collections import OrderedDict
from concurrent.futures import Future
from typing import Callable


class CatalogCache[T]:
    """Bounded TTL cache whose concurrent misses share one computation."""

    def __init__(self, size: int = 64):
        self._size = size
        self._lock = threading.Lock()
        self._rows: OrderedDict[str, tuple[float, T]] = OrderedDict()
        self._pending: dict[str, Future[T]] = {}

    def peek(self, key: str) -> T | None:
        with self._lock:
            row = self._rows.get(key)
            if row and row[0] > time.monotonic():
                self._rows.move_to_end(key)
                return row[1]
            return None

    def get(self, key: str, compute: Callable[[], T], ttl: Callable[[T], float]) -> tuple[T, bool]:
        with self._lock:
            row = self._rows.get(key)
            if row and row[0] > time.monotonic():
                self._rows.move_to_end(key)
                return row[1], False
            self._rows.pop(key, None)
            pending = self._pending.get(key)
            owner = pending is None
            if owner:
                pending = self._pending[key] = Future()
        if not owner:
            return pending.result(), False
        try:
            value = compute()
            seconds = ttl(value)
        except BaseException as exc:
            with self._lock:
                self._pending.pop(key, None)
            pending.set_exception(exc)
            raise
        with self._lock:
            self._pending.pop(key, None)
            if seconds > 0:
                self._rows[key] = (time.monotonic() + seconds, value)
                while len(self._rows) > self._size:
                    self._rows.popitem(last=False)
        pending.set_result(value)
        return value, True

    def clear(self) -> None:
        with self._lock:
            self._rows.clear()
