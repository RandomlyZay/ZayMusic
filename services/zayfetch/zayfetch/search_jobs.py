"""Bound in-flight catalog work and share lookups across overlapping searches."""

import logging
import threading
import time
from collections import deque
from concurrent.futures import CancelledError, Future, ThreadPoolExecutor

_pool = ThreadPoolExecutor(max_workers=12, thread_name_prefix="catalog")
_slow = ThreadPoolExecutor(max_workers=3, thread_name_prefix="catalog-extra")
_lock = threading.Lock()
_jobs: dict[tuple, tuple[float, Future]] = {}
_recent = {_pool: deque(maxlen=24), _slow: deque(maxlen=6)}


def lookup(fn, query: str, *args, slow: bool = False) -> Future:
    key = (fn, " ".join(query.casefold().split()), *args)
    now = time.monotonic()
    with _lock:
        if key in _jobs:
            expiry, job = _jobs[key]
            if not job.done() or (expiry > now and not job.cancelled()
                                  and not job.exception() and job.result()):
                return job
        if len(_jobs) >= 256:
            _jobs.pop(next(iter(_jobs)))
        executor = _slow if slow else _pool
        # Drop stale keystrokes that haven't started when a provider stalls.
        # Future.cancel leaves running (and completed) requests alone.
        recent = _recent[executor]
        if len(recent) == recent.maxlen:
            recent[0].cancel()
        job = executor.submit(fn, query, *args)
        recent.append(job)
        _jobs[key] = (now + 120, job)
        return job


def result(job: Future, timeout: float, default):
    """A late secondary result can be used by a repeat query."""
    try:
        return job.result(timeout=timeout)
    except (TimeoutError, CancelledError):
        pass
    except Exception as exc:
        logging.getLogger(__name__).info("Search lookup failed (%s)", type(exc).__name__)
    return default
