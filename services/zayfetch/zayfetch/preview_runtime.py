"""Reuse yt-dlp's bundled player runtime between preview requests.

The pinned yt-dlp provider normally launches Deno and parses several MB of
the same player for every track. Keep one permissionless Deno process for
one exact player and solver version. Only the library's per-video inputs
go over the pipe. On incompatibility or failure use the original provider.
"""

from __future__ import annotations

import atexit
import hashlib
import json
import logging
import os
import select
import shutil
import subprocess
import tempfile
import threading
import time

log = logging.getLogger(__name__)

# The bundled provider constructs a self-contained JS program ending in a
# single JSON call. Only accept that exact interface. Its library and runtime
# code come from the locked dependency, never from the media request.
_CALL = "console.log(JSON.stringify(jsc.default("
_LOOP = r"""
let prepared;
let pending = "";
console.log("ready");
for await (const chunk of Deno.stdin.readable.pipeThrough(new TextDecoderStream())) {
    pending += chunk;
    if (!pending.endsWith("\n")) continue;
    const requests = JSON.parse(pending);
    pending = "";
    const result = jsc.default(prepared
        ? {type: "preprocessed", preprocessed_player: prepared, requests}
        : {type: "player", player, requests, output_preprocessed: true});
    prepared = result.preprocessed_player || prepared;
    delete result.preprocessed_player;
    console.log(JSON.stringify(result));
}
"""


def _read_line(stream, timeout=5):
    deadline = time.monotonic() + timeout
    data = bytearray()
    while len(data) < 64 * 1024:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([stream], [], [], remaining)[0]:
            raise TimeoutError("Player runtime timed out")
        chunk = os.read(stream.fileno(), 8192)
        if not chunk:
            raise EOFError("Player runtime stopped")
        data.extend(chunk)
        if data.endswith(b"\n"):
            return data.strip().decode("utf-8")
    raise ValueError("Unexpected player response size")


class PlayerRuntime:
    def __init__(self):
        self._lock = threading.Lock()
        self._process = None
        self._version = None

    def _stop(self):
        proc, self._process = self._process, None
        self._version = None
        if proc is not None:
            proc.kill()
            proc.wait()
            proc.stdin.close()
            proc.stdout.close()

    def close(self):
        with self._lock:
            self._stop()

    def _start(self, library: str, player: str):
        deno = shutil.which("deno")
        if not deno:
            raise FileNotFoundError("Deno is unavailable")
        # No environment, network, subprocess or filesystem permissions.
        # JSON-quote the player exactly as data, as the original provider does.
        with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf8") as script:
            script.write(library)
            script.write("\nconst player = " + json.dumps(player) + ";\n")
            script.write(_LOOP)
            script.flush()
            self._process = subprocess.Popen(
                [deno, "run", "--no-prompt", "--no-lock", "--no-config", "--no-remote",
                 "--no-npm", "--cached-only", "--no-code-cache", script.name],
                env={"DENO_NO_UPDATE_CHECK": "1"}, bufsize=0,
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            )
            if _read_line(self._process.stdout) != "ready":
                raise ValueError("Player did not initialize")

    def run(self, library, player, requests):
        payload = (json.dumps(requests) + "\n").encode()
        # One atomic write per request. Fall back for an unusually large batch.
        if len(payload) > select.PIPE_BUF:
            raise ValueError("Large request")
        version = hashlib.sha256(library.encode() + b"\0" + player.encode()).digest()
        with self._lock:
            try:
                if version != self._version:
                    self._stop()
                    self._start(library, player)
                    self._version = version
                proc = self._process
                if proc.stdin.write(payload) != len(payload):
                    raise OSError("Short write to player")
                result = _read_line(proc.stdout)
                reply = json.loads(result)
                if reply["type"] == "error" or len(reply["responses"]) != len(requests):
                    raise ValueError("Invalid player response")
                return result
            except BaseException:
                self._stop()
                raise


_runtime = PlayerRuntime()
atexit.register(_runtime.close)


def install(extractor):
    """Limit the optimization to this preview extractor's Deno provider."""
    provider = next((p for p in extractor._jsc_director.providers.values()
                     if p.PROVIDER_NAME == "deno"), None)
    if provider is None:
        return
    original = provider._run_js_runtime
    template = provider._construct_stdin("", False, [])
    library, marker, _ = template.rpartition(_CALL)
    if not library or not marker:
        return
    head = library + marker

    def execute(program):
        text = program.rstrip()
        if text.startswith(head) and text.endswith(")));"):
            try:
                params = json.loads(text[len(head):-4])
                if params.get("type") == "player" and params.get("output_preprocessed"):
                    return _runtime.run(library, params["player"], params["requests"])
            except Exception as exc:
                log.info("Using single-use player (%s)", type(exc).__name__)
        return original(program)

    provider._run_js_runtime = execute
