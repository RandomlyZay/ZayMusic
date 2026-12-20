#!/usr/bin/env python3
"""Private desktop captures using the installed library and the real gateway.

Run on mypc through buildbox. Only navigation is exercised. No test-server
controls, playback, tag/label commands, settings changes or report submission.
"""
from contextlib import closing
from pathlib import Path
from tempfile import TemporaryDirectory
import argparse
import fcntl
import json
import os
import re
import sqlite3
import subprocess
import sys
import time

from PIL import ImageGrab

WIDE = (1280, 840)
NARROW = (590, 540)
MINIMUM = (560, 400)


def readonly(path):
    return closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True))


def private_catalog(root):
    """Copy ready audio by reflink. Never hard-link files or copy the outbox."""
    source = Path.home() / ".local/share/zaymusic"
    with readonly(source / "catalog.sqlite") as db:
        record = db.execute("SELECT value FROM kv WHERE key='desktop.library.v1'").fetchone()
        if not record:
            raise RuntimeError("Sync the installed desktop library before capturing it.")
        snapshot = json.loads(record[0])
        files = db.execute("SELECT id, path, meta, bytes FROM downloads WHERE state='ready' ORDER BY rowid").fetchall()

    data = root / "data/zaymusic"
    audio = data / "audio"
    audio.mkdir(parents=True)
    ready = set()
    with closing(sqlite3.connect(data / "catalog.sqlite")) as db, db:
        # The normal startup migration fills in the remaining columns.
        db.execute("CREATE TABLE kv(key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        db.execute("CREATE TABLE downloads(id TEXT PRIMARY KEY, state TEXT NOT NULL, path TEXT NOT NULL, "
                   "meta TEXT NOT NULL, bytes INTEGER NOT NULL DEFAULT 0, error TEXT)")
        for track, path, meta, size in files:
            original = (source / path).resolve()
            if not original.is_relative_to((source / "audio").resolve()) or not original.is_file():
                continue
            copy = audio / original.name
            with original.open("rb") as src, copy.open("xb") as dest:
                fcntl.ioctl(dest.fileno(), fcntl.FICLONE, src.fileno())
            ready.add(track)
            db.execute("INSERT INTO downloads VALUES(?, 'ready', ?, ?, ?, NULL)",
                       (track, str(copy.relative_to(data)), meta, size))
        expected = {s["id"] for s in snapshot["songs"]} - set(snapshot["listenLater"]["streamOnlyIds"])
        if ready != expected:
            db.execute("INSERT INTO kv VALUES('downloads.paused', 'true')")
        # Stage a real label in the private queue, paused at its first offline song.
        label = max(snapshot["labels"], key=lambda l: len(l["songIds"]), default=None)
        songs = {s["id"]: s for s in snapshot["songs"] if s["id"] in ready}
        tracks = [songs[k] for k in label["songIds"] if k in songs] if label else []
        if tracks:
            queue = dict(queue=tracks, index=0, context=dict(kind="playlists", id=label["id"], name=label["name"]))
            db.execute("INSERT INTO kv VALUES('queue', ?)", (json.dumps(queue),))
    return data, tracks


def run(*args):
    return subprocess.check_output(list(map(str, args)), text=True, stderr=subprocess.DEVNULL).strip()


class Gallery:
    def __init__(self, binary, root, output):
        self.output = output
        self.marker = root / "state.json"
        self.data, self.tracks = private_catalog(root)
        config = root / "config/gtk-4.0"
        config.mkdir(parents=True)
        (config / "settings.ini").write_text("[Settings]\ngtk-enable-animations=false\ngtk-cursor-blink=false\n")
        self.log = root / "client.log"
        env = dict(os.environ, XDG_DATA_HOME=str(root / "data"), XDG_CONFIG_HOME=str(root / "config"),
                   XDG_CACHE_HOME=str(root / "cache"), XDG_STATE_HOME=str(root / "state"),
                   GDK_BACKEND="x11", GSK_RENDERER="cairo", GIO_USE_VFS="local", GTK_A11Y="none",
                   ZAY_SILENT="1", ZAY_UI_READY_FILE=str(self.marker))
        env.pop("ZAY_SERVER", None)
        with self.log.open("wb") as log:
            self.app = subprocess.Popen([binary], env=env, stdout=log, stderr=log)

    def state(self):
        if self.app.poll() is not None:
            raise RuntimeError("Desktop client exited during capture")
        state = json.loads(self.marker.read_bytes()) if self.marker.exists() else {}
        if state.get("playing") or state.get("writes"):
            raise RuntimeError("Playback or a pending edit interrupted the gallery")
        return state

    def wait(self, stage, check):
        end = time.monotonic() + 50
        while time.monotonic() < end:
            state = self.state()
            if check(state):
                return state
            time.sleep(.06)
        raise RuntimeError(f"Timed out during {stage}")

    def key(self, key):
        run("xdotool", "windowfocus", "--sync", self.window, "key", "--clearmodifiers", key)

    def resize(self, w, h):
        run("xdotool", "windowsize", "--sync", self.window, w, h)
        self.wait("resize", lambda s: abs(s.get("width", 0) - w) <= 12 and abs(s.get("height", 0) - h) <= 12)
        self.size = (w, h)

    def capture(self, name):
        run("xdotool", "mousemove", 2, 2)
        # Wait for remote artwork, text layout and scroll bars to settle.
        previous = None
        start = time.monotonic()
        while True:
            shot = ImageGrab.grab(bbox=(0, 0, *self.size), xdisplay=os.environ["DISPLAY"])
            pixels = shot.tobytes()
            elapsed = time.monotonic() - start
            if (elapsed > 1.25 and pixels == previous and not self.state().get("artPending")) or elapsed > 16:
                break
            previous = pixels
            time.sleep(.35)
        state = self.state()
        shot.save(self.output / f"{name}.png")
        print(name, *self.size, "rows", state["rows"], flush=True)

    def sizes(self, name):
        self.capture(name)
        self.resize(*NARROW)
        self.capture("narrow-" + name)
        self.resize(*MINIMUM)
        self.capture("minimum-" + name)
        self.resize(*WIDE)

    def sidebar(self, names, kind):
        # Never click arbitrary content with a matching name. A song can
        # share a title with a label, an artist or even a navigation item.
        def choices(state):
            return [c for c in state["controls"] if c["kind"] == kind and c["label"] in names
                    and not c["menu"] and 0 < c["x"] < 290 and 60 < c["y"] < WIDE[1] - 98
                    and (kind != "GtkLabel" or c["y"] > WIDE[1] - 156)
                    and (kind != "GtkListBoxRow" or 260 < c["y"] < WIDE[1] - 175)]
        state = self.wait("sidebar", choices)
        control = min(choices(state), key=lambda c: names.index(c["label"]))
        run("xdotool", "mousemove", "--window", self.window, round(control["x"]), round(control["y"]),
            "click", "1", "mousemove", 2, 2)
        return control["label"]

    def collection(self, rows, name):
        if not rows:
            return
        ordered = sorted(rows, key=lambda r: len(r.get("songIds", [])) or r.get("songCount") or 0, reverse=True)
        target = self.sidebar([r["name"] for r in ordered], "GtkListBoxRow")
        self.wait(name, lambda s: s["page"] == "Collection" and s["heading"] == target and not s["loading"])
        self.sizes(name)

    def track_menu(self, keyboard=False):
        """Focus a row without activating the song or any menu action."""
        if keyboard:
            self.key("shift+F10")
        else:
            run("xdotool", "mousemove", "--window", self.window, 700, 460, "click", "3")
        self.wait("track menu", lambda s: any(c["menu"] and c["label"] == "Edit labels"
                                              for c in s["controls"]))
        self.key("Escape")
        self.wait("dismiss menu", lambda s: not any(c["menu"] for c in s["controls"]))

    def queue(self):
        self.key("ctrl+j")
        self.wait("open queue", lambda s: s["queue"] and s["dialog"])
        self.sizes("queue")
        if len(self.tracks) > 11:
            for key, song in [("ctrl+End", self.tracks[-1]), ("ctrl+Home", self.tracks[1])]:
                self.key(key)
                def visible(state):
                    labels = {c["label"] for c in state["controls"] if 0 < c["y"] < WIDE[1] and not c["menu"]}
                    return "Autoplay" in labels and "Drag to reorder: " + song["title"] in labels
                self.wait("reach queue boundary", visible)
                if key == "ctrl+End":
                    self.capture("queue-end")
                    self.track_menu(keyboard=True)
        self.key("Escape")
        self.wait("dismiss queue", lambda s: not s["dialog"])

    def downloads(self):
        # The button's tooltip is a changing progress report, so locate
        # the label in the fixed sidebar footer.
        self.sidebar(["Downloads"], "GtkLabel")
        state = self.wait("downloads", lambda s: s["page"] == "Downloads" and not s["loading"])
        self.sizes("downloads")
        if state["rows"] <= 60:
            return
        with readonly(self.data / "catalog.sqlite") as db:
            names = [json.loads(r[0])["title"] for r in
                     db.execute("SELECT meta FROM downloads WHERE state='ready' ORDER BY rowid DESC")]
        if len(names) != state["rows"]:
            raise RuntimeError("Downloads changed during capture")
        self.track_menu()
        for key, index in [("ctrl+End", -1), ("ctrl+Home", 0)]:
            self.key(key)
            def reached(state):
                rows = sorted((c for c in state["controls"] if c["label"].startswith("Edit labels for ")
                               and c["x"] > 300 and 128 <= c["y"] <= 728), key=lambda c: c["y"])
                return rows and rows[index]["label"] == "Edit labels for " + names[index]
            self.wait("reach download boundary", reached)
            if index == -1:
                self.capture("downloads-end")
                self.track_menu(keyboard=True)
                if self.tracks:
                    self.key("ctrl+p")
                    self.wait("open player from list", lambda s: s["page"] == "Now Playing")
                    self.key("alt+Left")
                    self.wait("restore last song", lambda s: s["page"] == "Downloads"
                              and not s["loading"] and reached(s))
                    self.track_menu()

    def show(self):
        self.wait("library sync", lambda s: s.get("synced") and not s["loading"] and not s["offline"])
        self.window = run("xdotool", "search", "--onlyvisible", "--name", "^ZayMusic$").splitlines()[0]
        self.resize(*WIDE)
        with readonly(self.data / "catalog.sqlite") as db:
            snapshot = json.loads(db.execute("SELECT value FROM kv WHERE key='desktop.library.v1'").fetchone()[0])
        self.capture("home")
        self.resize(680, 590)
        self.capture("compact")
        self.resize(*NARROW)
        self.capture("narrow-home")
        self.resize(*MINIMUM)
        self.capture("minimum-home")
        if self.tracks:
            controls = self.state()["controls"]
            for label in ("Play", "Seek", "Queue (Ctrl+J)"):
                if not any(c["label"] == label and not c["menu"] and
                           0 <= c["y"] - c["h"] / 2 and c["y"] + c["h"] / 2 <= MINIMUM[1]
                           for c in controls):
                    raise RuntimeError(f"{label} outside the minimum window")
        self.key("ctrl+l")
        self.wait("compact library", lambda s: any(c["label"] == "Search your library"
                  and c["kind"] == "GtkToggleButton" for c in s["controls"]))
        self.capture("minimum-sidebar")
        self.key("ctrl+l")
        self.wait("dismiss compact library", lambda s: not any(c["label"] == "Search your library"
                  and c["kind"] == "GtkToggleButton" for c in s["controls"]))
        self.resize(*WIDE)
        for page, name in [("Liked Songs", "liked"), ("Listen Later", "later")]:
            self.sidebar([page], "GtkListBoxRow")
            self.wait(name, lambda s: s["page"] == page and not s["loading"])
            self.sizes(name)
        self.collection(snapshot["labels"], "label")
        self.queue()
        if self.tracks:
            self.key("ctrl+p")
            self.wait("now playing", lambda s: s["page"] == "Now Playing")
            self.sizes("player")
        self.downloads()
        for tab in ["Albums", "Artists"]:
            self.sidebar([tab], "GtkToggleButton")
            self.collection(snapshot[tab.lower()], tab[:-1].lower())
        term = next((a["name"] for a in snapshot["artists"] if re.fullmatch("[A-Za-z][a-zA-Z ]+", a["name"])), None)
        if term:
            self.key("ctrl+k")
            self.key("ctrl+a")
            run("xdotool", "type", "--clearmodifiers", "--delay", 16, term)
            self.key("Return")
            self.wait("search", lambda s: s["page"] == "Search" and s["query"] == term
                      and not s["pending"] and not s["loading"])
            self.sizes("search")

    def close(self):
        if self.app.poll() is None:
            if hasattr(self, "window") and self.marker.exists() and json.loads(self.marker.read_bytes()).get("dialog"):
                self.key("Escape")
            subprocess.run(["gdbus", "call", "--session", "--dest", "org.mpris.MediaPlayer2.zaymusic",
                            "--object-path", "/org/mpris/MediaPlayer2", "--method", "org.mpris.MediaPlayer2.Quit"],
                           capture_output=True, timeout=5)
            try:
                self.app.wait(timeout=8)
            except subprocess.TimeoutExpired:
                self.app.terminate()
                self.app.wait(timeout=8)
        log = self.log.read_text(errors="ignore")
        if self.app.returncode or re.search(r"CRITICAL|exceeds AdwApplicationWindow|Gtk-WARNING|panicked", log):
            raise RuntimeError("The desktop client exited abnormally or reported layout errors")


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "--private-display":
        with TemporaryDirectory(dir=Path.home() / ".cache") as temp:
            gallery = Gallery(sys.argv[2], Path(temp), Path(sys.argv[3]))
            try:
                gallery.show()
            finally:
                gallery.close()
        return
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path, help="new private directory for screenshots")
    parser.add_argument("--binary", type=Path, default=Path.home() / ".local/bin/zaymusic")
    args = parser.parse_args()
    os.umask(0o077)
    args.output.mkdir(mode=0o700, parents=True, exist_ok=False)
    subprocess.run(["xvfb-run", "-a", "-s", "-screen 0 1600x1050x24", "dbus-run-session", "--",
                    sys.executable, "-u", __file__, "--private-display", args.binary.resolve(), args.output.resolve()],
                   check=True)


if __name__ == "__main__":
    main()
