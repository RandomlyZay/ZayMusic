#!/usr/bin/env python3
"""Operate real GTK buttons, menus, hotkeys and MPRIS against a disposable music server."""
from contextlib import contextmanager
from pathlib import Path
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
import urllib.request
import wave

from PIL import ImageGrab

ROOT = Path(sys.argv[1])
SNAPS = Path("build/native-screenshots")
BIN = os.environ["ZAY_LINUX_BINARY"]
APP_LOG = Path("build/native-desktop-app.log")
APP_LOG.write_text("")
MPRIS = ["gdbus", "call", "--session", "--dest", "org.mpris.MediaPlayer2.zaymusic",
         "--object-path", "/org/mpris/MediaPlayer2", "--method"]
PLAYER = "org.mpris.MediaPlayer2.Player"


def run(*args):
    return subprocess.check_output(list(map(str, args)), text=True).strip()


def wait_for(description, check, timeout=20):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            result = check()
            if result:
                return result
        except (FileNotFoundError, json.JSONDecodeError, sqlite3.OperationalError):
            pass
        time.sleep(.055)
    raise AssertionError(f"Timed out waiting for {description}")


@contextmanager
def fixture():
    path = ROOT / "origin"
    with open("build/native-desktop-fixture.log", "w") as log:
        server = subprocess.Popen([sys.executable, "scripts/native-fixture-server.py", "--port", "0",
                                   "--desktop-fixtures", "--ready-file", path], stdout=log, stderr=log)
        try:
            yield wait_for("fixture origin", lambda: path.read_text().strip())
        finally:
            server.terminate()
            server.wait(timeout=10)


def fixture_request(origin, settings=None):
    data = json.dumps(settings).encode() if settings is not None else None
    action = "config" if data else "state"
    req = urllib.request.Request(f"{origin}/api/fetch/__fixture/{action}", data,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as reply:
        return json.load(reply)


class Desktop:
    def __init__(self, profile, origin):
        self.profile = ROOT / profile
        self.profile.mkdir(exist_ok=True)
        self.marker = self.profile / "state.json"
        self.marker.unlink(missing_ok=True)
        self.db = None
        self.env = dict(os.environ, ZAY_SERVER=origin, XDG_DATA_HOME=str(self.profile),
                   ZAY_UI_READY_FILE=str(self.marker))
        with APP_LOG.open("a") as log:
            self.app = subprocess.Popen([BIN], env=self.env, stdout=log, stderr=log)
        self.window = None

    def __enter__(self):
        wait_for("first GTK frame", self.state)
        self.db, = self.profile.glob("zaymusic/servers/*/catalog.sqlite")
        self.window = run("xdotool", "search", "--onlyvisible", "--name", "^ZayMusic$").splitlines()[0]
        run("xdotool", "windowfocus", self.window)
        self.resize(1280, 840)
        run("gdbus", "wait", "--session", "--timeout=15", "org.mpris.MediaPlayer2.zaymusic")
        return self

    def __exit__(self, exc, *_):
        if exc and self.app.poll() is None:
            self.capture("failure")
            print("Last view", {k: v for k, v in self.state().items() if k != "controls"})
            print("Controls", list(dict.fromkeys(c['label'] for c in self.state()['controls']))[:85])
        if self.app.poll() is None:
            try:
                run(*MPRIS, "org.mpris.MediaPlayer2.Quit")
                self.app.wait(timeout=5)
            except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
                self.app.terminate()
                self.app.wait(timeout=10)
        if not exc:
            assert self.app.returncode == 0, f"App closed with {self.app.returncode}"

    def state(self):
        assert self.app.poll() is None, f"Desktop exited early ({self.app.returncode})"
        return json.loads(self.marker.read_text())

    def wait(self, **fields):
        def ready():
            s = self.state()
            return all(s.get(k) == v for k, v in fields.items())
        wait_for(str(fields), ready)

    def page(self, title, **fields):
        self.wait(page=title, loading=False, **fields)

    def setting(self, key):
        with sqlite3.connect(self.db) as db:
            row = db.execute("SELECT value FROM kv WHERE key=?", [key]).fetchone()
        return json.loads(row[0]) if row else None

    def resize(self, w, h):
        run("xdotool", "windowsize", "--sync", self.window, w, h)
        wait_for(f"resize to {w}x{h}", lambda: abs(self.state()["width"]-w) <= 12
                 and abs(self.state()["height"]-h) <= 12)
        self.width, self.height = w, h

    def key(self, key):
        run("xdotool", "windowfocus", "--sync", self.window)
        run("xdotool", "key", "--clearmodifiers", "--delay", 25, key)

    def type_text(self, text):
        run("xdotool", "type", "--clearmodifiers", "--delay", 12, text)

    def search(self, query):
        self.key("ctrl+k")
        self.key("ctrl+a")
        self.type_text(query)
        self.key("Return")
        self.page("Search", query=query, pending=False)

    def find(self, label, *, last=False, area=None, menu=False):
        rows = [r for r in self.state()["controls"] if r["label"] == label and r["menu"] == menu]
        if area:
            rows = [r for r in rows if area(r)]
        return rows[-1 if last else 0] if rows else None

    def control(self, label, **options):
        return wait_for(f"visible {label}", lambda: self.find(label, **options))

    def click(self, label, **options):
        control = self.control(label, **options)
        if os.environ.get("ZAY_TEST_TRACE"):
            print("Click", label, round(control["x"]), round(control["y"]), flush=True)
        run("xdotool", "mousemove", "--window", self.window, round(control["x"]), round(control["y"]),
            "click", "1", "mousemove", 2, 2)

    def drag_after(self, name, target):
        source = self.control("Drag to reorder: " + name)
        dest = self.control("Drag to reorder: " + target)
        x, y = round(source["x"]), round(source["y"])
        run("xdotool", "mousemove", "--window", self.window, x, y, "mousedown", 1)
        try:
            for step in range(1, 13):
                # Send motion events across the drag threshold and into the
                # lower half of the destination row, as a mouse would.
                offset = round(step * (dest["y"] + 14 - y) / 12)
                run("xdotool", "mousemove", "--window", self.window, x + 5*step, y + offset)
                time.sleep(.025)
        finally:
            run("xdotool", "mouseup", 1, "mousemove", 2, 2)

    def field(self, name, value):
        self.click(name, area=lambda c: c["kind"] == "AdwEntryRow")
        self.key("ctrl+a")
        self.type_text(value)

    def close_dialog(self):
        self.key("Escape")
        wait_for("dialog dismissal", lambda: not self.state().get("dialog"))

    def menu(self, button, choice, **options):
        self.click(button, **options)
        self.click(choice, menu=True)
        wait_for("menu dismissal", lambda: not self.find(choice, menu=True))

    def downloads(self):
        """The status dialog must leave the music, selection and scroll position alone."""
        before = self.state()
        assert not self.find("Downloads", area=lambda c: c["x"] < 300)
        self.menu("Main menu", "Downloads")
        self.wait(dialog=True, page=before["page"], rows=before["rows"])
        wait_for("download storage", lambda: any("free on this computer" in c["label"]
                 for c in self.state()["controls"]))
        assert not self.find("Find a download")
        assert abs(self.state()["scroll"] - before["scroll"]) < 1

    def capture(self, name):
        run("xdotool", "mousemove", 2, 2)
        # GTK's reveal and popover animations finish after the widget is mapped.
        time.sleep(.34)
        ImageGrab.grab(bbox=(0, 0, self.width, self.height),
                       xdisplay=os.environ["DISPLAY"]).save(SNAPS / f"linux-{name}.png")

    def narrow(self, name, *labels, size=(590, 540)):
        """Test the same page, including any open dialog, after a live resize."""
        old = self.width, self.height
        self.resize(*size)
        for label in labels:
            c = self.control(label)
            assert 0 <= c["x"] - c["w"] / 2 and c["x"] + c["w"] / 2 <= self.width, (label, c)
            assert 0 <= c["y"] - c["h"] / 2 and c["y"] + c["h"] / 2 <= self.height, (label, c)
            if name == "minimum-player" and label in ("Start Radio", "Edit labels"):
                assert c["y"] + c["h"] / 2 <= self.height - 108, (label, c)
        self.capture("narrow-" + name)
        self.resize(*old)

    def player(self, action, *args):
        return run(*MPRIS, f"{PLAYER}.{action}", *args)

    def prop(self, name):
        return run(*MPRIS, "org.freedesktop.DBus.Properties.Get", PLAYER, name)

    def set_prop(self, name, value):
        run(*MPRIS, "org.freedesktop.DBus.Properties.Set", PLAYER, name, f"<{value}>")

    def set_position(self, seconds):
        track = re.search(r"/io/zaymusic/track/[0-9a-f]+", self.prop("Metadata"))
        assert track
        self.player("SetPosition", track[0], int(seconds * 1_000_000))


def handoff():
    """A real GStreamer transition is easy to lose by applying next at preroll."""
    with Desktop("handoff", "http://127.0.0.1:9") as blank:
        profile = blank.db.parent
        assert "false" in blank.prop("CanGoNext")
        assert "false" in blank.prop("CanGoPrevious")
        assert "Stopped" in blank.prop("PlaybackStatus")
    rows = []
    for i, name in enumerate("ABC"):
        path = profile / "audio" / f"{name}.wav"
        with wave.open(str(path), "wb") as wav:
            wav.setparams((1, 2, 44100, 0, "NONE", "not compressed"))
            wav.writeframes(bytes(22050))
        rows.append({"id": name, "title": name, "suffix": "wav", "duration": .25,
                     "replayGain": {"trackGain": -6 * i}})
    with sqlite3.connect(profile / "catalog.sqlite") as db:
        db.execute("INSERT OR REPLACE INTO kv VALUES('queue',?)", [json.dumps({"queue": rows, "index": 0})])
        db.execute("INSERT OR REPLACE INTO kv VALUES('autoplay','false')")
        for row in rows:
            path = f"audio/{row['id']}.wav"
            db.execute("INSERT INTO downloads (id,state,path,meta,bytes,error) VALUES(?, 'ready', ?, ?, ?, NULL)",
                       [row['id'], path, json.dumps(row), (profile / path).stat().st_size])
    with Desktop("handoff", "http://127.0.0.1:9") as app:
        app.wait(playing=False, track="A")
        app.player("Play")
        app.wait(track="C", playing=False)
        # A linear advance persists a compact cursor rather than rewriting every track.
        assert app.setting("queueCursor") == [2, "C"]
        assert "false" in app.prop("CanGoNext")
        assert "true" in app.prop("CanGoPrevious")
        assert "Stopped" in app.prop("PlaybackStatus")
        with sqlite3.connect(app.db) as db:
            recent = [r[0] for r in db.execute("SELECT id FROM recent_songs ORDER BY played_at DESC")]
        assert recent == ["C", "B", "A"], recent
        app.wait(gain=1.0)
        app.set_prop("Volume", "0.5")
        app.wait(gain=0.5)
        assert "0.5" in app.prop("Volume")
    with Desktop("handoff", "http://127.0.0.1:9") as restored:
        restored.wait(track="C", playing=False, gain=0.5)
        restored.player("Previous")
        restored.wait(track="B")
        restored.player("Previous")
        restored.wait(track="A")
        assert "true" in restored.prop("CanGoNext")
        assert "false" in restored.prop("CanGoPrevious")
    print("Offline handoff, restored history, original levels and MPRIS volume passed.")


def playback_end(origin):
    """Exercise a real suffix decode, a seek and a transition for both input paths."""
    fixture_request(origin, {"reset": True})
    with Desktop("boundaries", origin) as blank:
        blank.page("Home", synced=True)
        profile = blank.db.parent
    offline = {"id": "fixture-offline-tail", "title": "Offline ending", "duration": 12, "suffix": "wav"}
    remote = {"id": "fixture-tail", "title": "Stream ending", "duration": 32, "suffix": "wav"}
    path = "audio/tail.wav"
    with wave.open(str(profile / path), "wb") as wav:
        wav.setparams((2, 2, 16000, 0, "NONE", "not compressed"))
        # A pause followed by a quiet final note in the right channel,
        # ending at 9s, then three full seconds of digital silence.
        wav.writeframes(bytes(4 * 64000) + b"\x00\x10\x00\x00" * 16000
                        + bytes(3 * 64000) + b"\x00\x00\x10\x00" * 16000 + bytes(3 * 64000))
    with sqlite3.connect(profile / "catalog.sqlite") as db:
        db.execute("INSERT OR REPLACE INTO kv VALUES('autoplay','false')")
        db.execute("INSERT OR REPLACE INTO kv VALUES('queue',?)",
                   [json.dumps({"queue": [offline, remote], "index": 0})])
        db.execute("INSERT INTO downloads (id,state,path,meta,bytes,error) VALUES(?, 'ready', ?, ?, ?, NULL)",
                   [offline["id"], path, json.dumps(offline), (profile / path).stat().st_size])
    with Desktop("boundaries", origin) as app:
        app.wait(track="Offline ending", playing=False)
        app.player("Play")
        wait_for("measured stereo boundary", lambda: abs(app.state()["duration"] - 9.2) < .005)
        assert "9200000" in app.prop("Metadata")
        app.player("Pause")
        app.wait(playing=False)
        app.set_position(8)
        wait_for("position inside final note", lambda: app.state()["position"] >= 8)
        app.player("Play")
        wait_for("offline boundary advance", lambda: app.state()["track"] == "Stream ending", timeout=3)
        wait_for("stream started", lambda: "Playing" in app.prop("PlaybackStatus"))
        app.set_position(5.5)
        wait_for("remote range boundary", lambda: abs(app.state()["duration"] - 28.2) < .005)
        assert "28200000" in app.prop("Metadata")
        app.set_position(27)
        wait_for("measured final stop", lambda: "Stopped" in app.prop("PlaybackStatus"), timeout=3)
        assert app.state()["track"] == "Stream ending"
        assert (profile / path).stat().st_size == 44 + 12 * 64000
    print("Verified offline and streamed playback boundaries, seek, MPRIS length and final stop passed.")


def opus_resume(_origin):
    """Check the trimmed length during preroll, real seeks and the next stream."""
    offline = "http://127.0.0.1:9"
    with Desktop("opus", offline) as blank:
        profile = blank.db.parent
    song = {"id": "resume", "title": "Offline Opus", "duration": 13, "suffix": "opus"}
    path = "audio/resume.opus"
    # 11 seconds of sound followed by 2 seconds of silence. Encoding can
    # leave a short decay. The final duration must be ready before Play.
    run("gst-launch-1.0", "-q", "concat", "name=join", "!", "audio/x-raw,rate=48000,channels=1",
        "!", "opusenc", "!", "oggmux", "!", "filesink", f"location={profile / path}",
        "audiotestsrc", "wave=sine", "volume=0.05", "num-buffers=550", "samplesperbuffer=960", "!", "join.",
        "audiotestsrc", "wave=silence", "num-buffers=100", "samplesperbuffer=960", "!", "join.")
    successor = {"id": "after", "title": "After Opus", "duration": 5, "suffix": "wav"}
    next_path = "audio/after.wav"
    with wave.open(str(profile / next_path), "wb") as wav:
        wav.setparams((1, 2, 48000, 0, "NONE", "not compressed"))
        wav.writeframes(bytes(5 * 2 * 48000))
    with sqlite3.connect(profile / "catalog.sqlite") as db:
        values = {"queue": {"queue": [song, successor], "index": 0}, "autoplay": False,
                  "playbackPosition": {"id": song["id"], "position": 7.375}}
        db.executemany("INSERT OR REPLACE INTO kv VALUES(?,?)", [(k, json.dumps(v)) for k, v in values.items()])
        for item, name in [(song, path), (successor, next_path)]:
            db.execute("INSERT INTO downloads (id,state,path,meta,bytes,error) VALUES(?, 'ready', ?, ?, ?, NULL)",
                       [item["id"], name, json.dumps(item), (profile / name).stat().st_size])

    def exact(app, seconds):
        def reached():
            actual = re.search(r"int64 (\d+)", app.prop("Position"))
            return actual and abs(int(actual[1]) / 1e6 - seconds) < .02
        wait_for(f"paused decoder at {seconds} seconds", reached, timeout=5)
        wait_for("desktop clock at decoder position", lambda: abs(app.state()["position"] - seconds) < .02)

    with Desktop("opus", offline) as app:
        app.wait(track="Offline Opus", playing=False)
        exact(app, 7.375)
        assert 11.18 < app.state()["duration"] < 11.35, app.state()["duration"]
        app.set_position(4.618)
        exact(app, 4.618)
    with Desktop("opus", offline) as app:
        app.wait(track="Offline Opus", playing=False)
        exact(app, 4.618)
        app.set_position(10.2)
        exact(app, 10.2)
        app.player("Play")
        wait_for("Opus to WAV at measured end", lambda: app.state()["track"] == "After Opus", timeout=2.5)
        app.wait(track="After Opus", playing=True, duration=5)
    print("Paused Opus seek, precise position after two relaunches and trimmed Opus to WAV passed.")


if __name__ == "__main__" and "--handoff" in sys.argv:
    handoff()


def report(app, origin):
    app.menu("Main menu", "Report a problem")
    app.control("Send")
    app.capture("report")
    app.narrow("report", "Send")
    app.type_text("Test the desktop player")
    fixture_request(origin, {"fail": ["agent-reports"]})
    app.click("Send")
    app.control("Couldn’t send. Try again.")
    app.capture("report-error")
    fixture_request(origin, {"fail": [], "hold": ["agent-reports"]})
    app.click("Send")
    app.control("Sending…")
    app.capture("report-sending")
    fixture_request(origin, {"hold": []})
    reports = wait_for("report POST", lambda: fixture_request(origin)["reports"])
    assert len(reports) == 1
    assert reports[0]["note"] == "Test the desktop player", repr(reports[0]["note"])
    assert reports[0]["has_screenshot"], "Report missing screenshot"
    app.capture("report-sent")
    app.wait(dialog=False)


def catalog(origin):
    fixture_request(origin, {"reset": True})

    def membership(name):
        return next((row["songIds"] for row in fixture_request(origin)["desktop"]["labels"]
                     if row["name"] == name), None)

    with Desktop("music", origin) as app:
        app.page("Home", synced=True, total=15, ready=15)
        app.control("Harbor Drive")
        app.control("Recently played")
        app.capture("home")
        app.click("Harbor Drive", area=lambda c: c["x"] < 300)
        app.page("Collection", heading="Harbor Drive", rows=4)
        app.click("Low Tide Radio")
        app.wait(track="Low Tide Radio", playing=True)
        wait_for("advancing GStreamer clock", lambda: app.state()["position"] > .05)
        assert "Playing" in app.prop("PlaybackStatus")
        assert "Low Tide Radio" in app.prop("Metadata")
        app.capture("label")
        app.narrow("label", "Queue (Ctrl+J)", "Pause Harbor Drive")
        app.click("Pause Harbor Drive")
        app.wait(playing=False)
        app.click("Play Harbor Drive")
        app.wait(playing=True, track="Low Tide Radio")
        app.player("Pause")
        app.wait(playing=False)
        app.player("Seek", "5000000")
        wait_for("MPRIS seek", lambda: app.state()["position"] > 4)
        app.player("Previous")
        wait_for("restart after 3 seconds", lambda: app.state()["position"] < 1)
        app.player("Play")
        app.wait(playing=True)
        app.key("ctrl+p")
        app.page("Now Playing")
        app.capture("player")
        app.narrow("player", "Start Radio", "Edit labels", "Go to artist", "Go to album")
        app.narrow("minimum-player", "Start Radio", "Edit labels", "Pause", "Seek", "Queue (Ctrl+J)",
                   size=(480, 400))
        app.key("alt+Left")
        app.page("Collection", heading="Harbor Drive")
        app.click("Options for Static Bloom")
        app.control("Play next", menu=True)
        app.capture("song-menu")
        app.click("Play next", menu=True)
        wait_for("priority queue", lambda: app.setting("queue")["secondaryQueue"])
        app.key("ctrl+j")
        app.wait(queue=True, dialog=True)
        app.control("Remove from queue: Static Bloom")
        queued_title = app.control("Static Bloom", last=True)
        assert queued_title["w"] >= 100, "Queue collapsed the song title into an ellipsis"
        app.capture("queue")
        app.narrow("queue", "Queue options for Static Bloom", "Remove from queue: Static Bloom", "Autoplay")
        app.click("Autoplay")
        app.wait(autoplay=False, focus="AdwSwitchRow")
        wait_for("disable Autoplay in the queue", lambda: app.setting("autoplay") is False)
        app.key("space")
        app.wait(autoplay=True)
        wait_for("enable Autoplay in the queue", lambda: app.setting("autoplay") is True)
        app.click("Queue options for Static Bloom")
        app.control("Edit labels", menu=True)
        app.control("Start Radio", menu=True)
        app.key("Escape")
        wait_for("dismiss queue menu", lambda: not app.find("Edit labels", menu=True))
        app.wait(queue=True)
        app.click("Remove from queue: Static Bloom")
        wait_for("priority removal", lambda: not app.setting("queue")["secondaryQueue"])
        app.click("Undo", last=True)
        wait_for("queue undo", lambda: app.setting("queue")["secondaryQueue"])
        app.click("Move down: Static Bloom")
        wait_for("moved from priority to context", lambda: not app.setting("queue")["secondaryQueue"])
        wait_for("updated lane heading", lambda: not app.find("Next in queue"))
        assert app.state()["track"] == "Low Tide Radio", "A reorder must not jump to the moved song"
        app.drag_after("Static Bloom", "Glasshouse Tides")
        wait_for("pointer reorder in the main lane", lambda:
                 [s["title"] for s in app.setting("queue")["queue"]][1:3] ==
                 ["Glasshouse Tides", "Static Bloom"])
        wait_for("reordered queue on screen", lambda:
                 app.control("Drag to reorder: Glasshouse Tides")["y"] <
                 app.control("Drag to reorder: Static Bloom")["y"])
        app.click("Play Glasshouse Tides by Marlowe & The Tide now")
        app.wait(playing=True, track="Glasshouse Tides", queue=True)
        app.close_dialog()
        app.menu("Options for Low Tide Radio", "Start Radio")
        wait_for("song radio", lambda: (app.setting("queue").get("context") or {}).get("kind") == "songRadio")
        app.key("ctrl+j")
        app.control("Radio", last=True)
        assert not app.find("Autoplay"), "Station playback manages its own suggestions"
        app.capture("song-radio")
        app.close_dialog()
        app.player("Pause")
        print("Playback, seek, Now Playing, priority queue, undo, move and song radio passed.")

        app.click("Mix")
        app.control("Combine labels")
        app.click("Harbor Drive", last=True)
        app.click("Kitchen Morning", last=True)
        app.capture("combine")
        app.click("Create mix")
        app.page("Mix", rows=1)
        app.click("Match any")
        app.page("Mix", rows=7)
        app.capture("mix")
        app.click("Listen Later", area=lambda c: c["x"] < 300)
        app.page("Listen Later", rows=3)
        app.capture("later")
        app.click("Edit labels for Harbor Static")
        app.control("Done")
        app.click("Empty Draft", last=True)
        wait_for("saved stream", lambda: membership("Empty Draft") == ["fixture-stream-1"])
        app.wait(rows=2, total=16, ready=16)
        app.capture("picker")
        app.narrow("picker", "Done")
        app.click("Done")
        app.wait(dialog=False)
        app.click("New label")
        app.control("Create")
        app.type_text("Long walks")
        app.key("Return")
        wait_for("new label", lambda: membership("Long walks") == [])
        app.page("Collection", heading="Long walks", rows=0)
        player = app.control("Now playing (Ctrl+P)")
        wait_for("new label visible above the player", lambda: app.find(
            "Long walks", area=lambda c: c["kind"] == "GtkListBoxRow" and c["x"] < 300
            and 240 < c["y"] and c["y"] + c["h"] / 2 < player["y"] - player["h"] / 2))
        app.capture("empty-label")
        app.menu("Collection options", "Rename label")
        app.control("Rename", last=True)
        app.key("ctrl+a")
        app.type_text("Morning walks")
        app.key("Return")
        wait_for("rename", lambda: membership("Morning walks") == [])
        app.wait(heading="Morning walks")
        app.menu("Collection options", "Delete label")
        app.control("Delete")
        app.click("Delete")
        wait_for("deleted label", lambda: membership("Morning walks") is None)
        print("Label intersection and union, Listen Later, automatic download and label CRUD passed.")

        # Shuffle into queue mixes a label into Next in queue and keeps what was waiting.
        def waiting():
            return [s["id"] for s in app.setting("queue")["secondaryQueue"]]
        before, label = waiting(), membership("Harbor Drive")
        app.click("Options for Harbor Drive", area=lambda c: c["x"] < 300)
        app.control("Shuffle into queue", menu=True)
        app.capture("label-menu")
        app.click("Shuffle into queue", menu=True)
        assert label, "Harbor Drive fixture has songs"
        wait_for("label shuffled into queue", lambda: set(waiting()) >= set(before) | set(label))
        assert len(waiting()) == len(set(waiting())), waiting()
        print("Shuffle into queue passed.")

        app.click("Albums")
        app.control("Lanterns on the Pier", area=lambda c: c["x"] < 300)
        app.click("Lanterns on the Pier", area=lambda c: c["x"] < 300)
        app.page("Collection", heading="Lanterns on the Pier")
        app.capture("album")
        app.menu("Options for Lanterns on the Pier", "Add to queue", area=lambda c: c["x"] < 300)
        wait_for("album queued from sidebar", lambda: len(app.setting("queue")["secondaryQueue"]) >= 2)
        app.click("Remove saved album")
        app.control("Remove this album?")
        app.click("Remove")
        app.wait(dialog=False)
        app.click("Undo", last=True)
        app.control("Saved album")
        app.control("Lanterns on the Pier", area=lambda c: c["x"] < 300)
        app.click("Artists")
        app.click("Marlowe & The Tide", area=lambda c: c["x"] < 300)
        app.page("Collection", heading="Marlowe & The Tide")
        app.control("Shuffle My Library")
        app.capture("saved-artist")
        app.click("Play Marlowe & The Tide")
        app.wait(playing=True, source="artists", artistMode=None)
        original = app.state()["track"]
        app.click("Pause Marlowe & The Tide")
        app.wait(playing=False, track=original)
        app.click("Play Marlowe & The Tide")
        app.wait(playing=True, track=original)
        app.click("Shuffle play")
        app.wait(playing=True, source="artists", artistMode=None, shuffle=True)
        app.click("Shuffle My Library")
        wait_for("library shuffle", lambda: "libraryShuffle" in str(app.setting("queue").get("artistPlayback")))
        # Library matches remain usable while online search is delayed.
        fixture_request(origin, {"hold": ["/api/fetch/search"]})
        try:
            app.key("ctrl+k")
            app.key("ctrl+a")
            app.type_text("Static Bloom")
            app.key("Return")
            app.page("Search", query="Static Bloom", pending=True)
            app.control("Static Bloom", area=lambda c: c["x"] > 320)
            app.capture("search-loading")
        finally:
            fixture_request(origin, {"hold": []})
        app.page("Search", query="Static Bloom", pending=False)
        app.search("Odette")
        app.control("Odette Voss", area=lambda c: c["x"] > 350 and c["y"] < 350)
        app.capture("search")
        app.click("Odette Voss", area=lambda c: c["x"] > 350 and c["y"] < 350)
        app.page("Collection", heading="Odette Voss")
        app.control("Artist Radio")
        app.wait(rows=6)
        app.capture("artist")
        app.click("Following")
        app.control("Unfollowed artist")
        app.control("Follow")
        app.capture("unfollowed-artist")
        app.click("Follow")
        app.control("Following artist")
        app.control("Following")
        wait_for("follow confirmation dismissed", lambda: not app.find("Following artist"))
        app.resize(590, 540)
        app.capture("narrow-artist")
        assert app.control("My songs")["x"] < 560
        app.resize(1280, 840)
        app.click("Artist Radio")
        wait_for("artist station", lambda: "radio" in str(app.setting("queue").get("artistPlayback")).lower())
        app.wait(playing=True, source="artists", artistMode="radio")
        run("xdotool", "mousemove", "--window", app.window, 745, 245,
            "click", "--repeat", 5, "--delay", 80, 5, "mousemove", 2, 2)
        albums = lambda c: 90 < c["y"] < 685
        app.control("See all", area=albums)
        app.capture("artist-releases")
        app.click("See all", area=albums)
        app.wait(dialog=True)
        app.click("Find releases")
        app.type_text("zzznomatch")
        app.control("No matching albums")
        app.capture("discography-empty")
        app.key("ctrl+a")
        app.type_text("Velvet")
        app.control("release:MPREodetteA1")
        app.capture("discography")
        app.click("release:MPREodetteA1")
        app.page("Collection", heading="Velvet Observatory", dialog=False)
        app.capture("release")
        app.key("alt+Left")
        app.page("Collection", heading="Odette Voss")
        app.key("alt+Left")
        app.page("Search", pending=False)
        app.click("Songs", area=lambda c: c["x"] > 320)
        app.wait(filter="songs")
        app.control("Velvet Observatory", area=lambda c: c["x"] > 320)
        app.capture("search-songs")
        app.search("qzvxnonexistent")
        app.control("No results")
        app.capture("no-results")
        app.search("Low Tide")
        app.control("Low Tide Radio", area=lambda c: c["x"] > 320 and c["y"] < 360)
        app.capture("search-recordings")
        app.narrow("search", "Top result", "Queue (Ctrl+J)")
        # The library and online releases have the same title but distinct durations.
        saved = lambda c: c["y"] > 320 and c["x"] > 800
        app.menu("Options for Low Tide Radio", "Unlike", area=saved)
        app.control("Removed from Liked Songs")
        app.menu("Options for Low Tide Radio", "Like", area=saved)
        app.control("Added to Liked Songs")
        app.click("Low Tide Radio", area=lambda c: c["x"] > 320 and c["y"] < 360)
        app.wait(playing=True, track="Low Tide Radio")
        app.player("Stop")
        app.wait(playing=False, position=0.0)
        assert "Stopped" in app.prop("PlaybackStatus")
        app.player("Play")
        app.wait(playing=True, track="Low Tide Radio")
        app.player("Pause")
        print("Saved album, local and online artists, artist playback and search passed.")

        app.click("Labels", area=lambda c: c["x"] < 300)
        app.wait(ready=16, total=16)
        assert not app.find("Available offline", area=lambda c: c["kind"] == "GtkImage")
        app.downloads()
        app.control("16 of 16 songs on this computer")
        app.capture("downloads")
        app.narrow("downloads", "Pause", size=(540, 960))
        app.click("Pause", area=lambda c: c["kind"] == "GtkButton" and c["y"] < app.height - 100)
        app.wait(paused=True)
        app.control("Resume")
        app.close_dialog()
        app.page("Search")
        report(app, origin)
        app.key("ctrl+h")
        app.page("Home")
        app.click("Shuffle Harbor Drive", area=lambda c: c["x"] > 320)
        app.wait(source="playlists", playing=True)
        app.control("Pause Harbor Drive")
        app.capture("home-player")
        app.click("Pause Harbor Drive")
        app.wait(playing=False)
        app.control("Resume Harbor Drive")
        app.resize(680, 590)
        app.capture("compact")
        assert not app.find("Your Library"), "Collapsed sidebar still visible"
        assert app.control("Queue (Ctrl+J)")["x"] < 680
        # The folded sidebar must not force the dock below the window.
        # Keep a focused search and the first result accessible when the
        # sidebar switches between pinned and scrolling controls.
        app.resize(480, 400)
        app.key("ctrl+l")

        def toggle(c):
            return c["kind"] == "GtkToggleButton" and c["x"] < 300

        def one_result():
            controls = app.state()["controls"]
            rows = [c for c in controls if c["kind"] == "GtkListBoxRow" and c["x"] < 340]
            return len(rows) == 1 and rows[0]["label"] == "Liked Songs"

        app.click("Search your library", area=toggle)
        app.wait(focus="GtkText")
        app.type_text("Liked Song")
        wait_for("only the matching pinned collection", one_result)
        for height in (400, 800, 400):
            if height != app.height:
                app.resize(480, height)
            app.wait(focus="GtkText")
            field = app.control("Search your library", area=lambda c: c["kind"] == "GtkSearchEntry")
            first = app.control("Liked Songs", area=lambda c: c["kind"] == "GtkListBoxRow")
            assert 0 < field["y"] < first["y"] < height - 134, (field, first)
            assert app.control("Seek")["y"] < height - 10
        app.type_text("s")
        app.capture("minimum-sidebar")
        assert one_result(), "Resizing replaced the filter text or hid the matching row"
        assert not app.find("No matches in this view")
        app.click("Search your library", area=toggle)
        app.key("ctrl+l")
        app.resize(1280, 840)
        app.click("Liked Songs", area=lambda c: c["x"] < 300)
        app.page("Liked Songs")
        app.capture("liked")
        print("Downloads, report delivery to the fixture, compact player and Liked Songs passed.")

    # Reuse the same catalog, discarding the test process and its connections.
    fixture_request(origin, {"fail": ["library/sync", "library/label", "home", "getAlbumList2"]})
    with Desktop("music", origin) as app:
        app.page("Home", synced=True, paused=True, playing=False, offline=True)
        app.click("Harbor Drive", area=lambda c: c["x"] < 300)
        app.page("Collection", rows=4)
        app.click("Glasshouse Tides")
        app.wait(track="Glasshouse Tides", playing=True)
        wait_for("offline clock", lambda: app.state()["position"] > .05)
        app.wait(ready=16, total=16)
        assert not app.find("Offline · Showing saved music")
        assert not app.find("Available offline", area=lambda c: c["kind"] == "GtkImage")
        app.capture("offline")
        app.click("Edit labels for Glasshouse Tides")
        app.control("Done")
        app.click("Kitchen Morning", last=True)
        app.click("Done")
        wait_for("durable label outbox", lambda: app.setting("desktop.labelEdits.v1")["pending"])
        assert "fixture-7" not in membership("Kitchen Morning")
    fixture_request(origin, {"fail": []})
    with Desktop("music", origin) as app:
        app.page("Home", synced=True, paused=True, playing=False)
        wait_for("label replay after relaunch", lambda: "fixture-7" in membership("Kitchen Morning"))
        app.downloads()
        app.control("Downloads paused")
        app.click("Resume")
        app.wait(paused=False)
        app.close_dialog()
    print("Offline play, persisted pause, durable label replay and resume passed.")


def editing(origin):
    fixture_request(origin, {"reset": True})

    def harbor():
        return next(row["songIds"] for row in fixture_request(origin)["desktop"]["labels"]
                    if row["id"] == "fixture-playlist")

    with Desktop("editor", origin) as app:
        app.page("Home", synced=True, total=15, ready=15)
        app.click("Harbor Drive", area=lambda c: c["x"] < 300)
        app.page("Collection", rows=4)
        before = harbor()
        app.key("ctrl+f")
        app.type_text("Glasshouse")
        app.page("Collection", rows=1, find="Glasshouse")
        app.key("ctrl+a")
        app.key("BackSpace")
        app.page("Collection", rows=4, find="")
        app.menu("Sort this list", "Title")
        app.wait(sort="title")
        app.click("Home")
        app.page("Home")
        app.click("Harbor Drive", area=lambda c: c["x"] < 300)
        app.page("Collection", rows=4, sort="title")
        app.menu("Collection options", "Edit order")
        app.wait(editingOrder=True)
        handles = [app.control("Drag to reorder: " + title) for title in ("Low Tide Radio", "Glasshouse Tides", "Static Bloom")]
        assert all(abs(c["x"] - handles[0]["x"]) < 1 and c["w"] == 44 for c in handles)
        app.capture("edit-order")
        app.drag_after("Low Tide Radio", "Glasshouse Tides")
        wait_for("label drag and drop", lambda: harbor() == [before[1], before[0], *before[2:]])
        wait_for("new label order on screen", lambda:
                 app.control("Glasshouse Tides")["y"] < app.control("Low Tide Radio")["y"])
        app.click("Move up in label: Low Tide Radio")
        wait_for("restore label via move button", lambda: harbor() == before)
        app.click("Done")
        app.wait(editingOrder=False, sort="title")
        app.menu("Sort this list", "Original order")
        app.wait(sort="")
        app.menu("Options for Glasshouse Tides", "Move up")
        wait_for("reorder label", lambda: harbor() == [before[1], before[0], *before[2:]])
        wait_for("top row after moving up", lambda:
                 app.control("Glasshouse Tides")["y"] < app.control("Low Tide Radio")["y"])
        app.menu("Options for Glasshouse Tides", "Move down")
        wait_for("restore order", lambda: harbor() == before)
        wait_for("second row after moving down", lambda:
                 app.control("Glasshouse Tides")["y"] > app.control("Low Tide Radio")["y"])
        app.menu("Options for Glasshouse Tides", "Remove from label")
        app.control("Remove this song from your library?")
        app.capture("remove-confirm")
        app.click("Cancel")
        app.wait(dialog=False, rows=4)
        assert harbor() == before
        app.menu("Options for Glasshouse Tides", "Remove from label")
        app.click("Remove")
        wait_for("remove last label", lambda: len(harbor()) == 3)
        app.wait(rows=3, total=14, ready=14)
        app.click("Undo", last=True)
        wait_for("restore exact position", lambda: harbor() == before)
        app.wait(rows=4, total=15, ready=15)

        app.menu("Options for Static Bloom", "Edit tags")
        app.control("Track number")
        app.capture("tags")
        app.narrow("tags", "Cancel", "Save")
        app.field("Track number", "1000")
        app.control("Enter a track number from 1 to 999")
        assert not app.control("Save")["sensitive"]
        app.capture("tags-invalid")
        app.click("Cancel")
        app.control("Discard changes?")
        app.capture("tags-discard")
        app.click("Keep editing")
        app.field("Track number", "3")
        app.field("Title", "Static Bloom (mix)")
        wait_for("validated tags", lambda: app.control("Save")["sensitive"])
        fixture_request(origin, {"fail": ["/tags", "updateSong"]})
        app.click("Save")
        app.control("Couldn’t save tags. Check your connection and try again.")
        app.wait(dialog=True)
        app.capture("tags-retry")
        fixture_request(origin, {"fail": []})
        app.click("Save")
        wait_for("single metadata submission", lambda: fixture_request(origin)["events"].count(
            "edit-tags:fixture-song-noor-2") == 1)
        app.wait(dialog=False)
        app.control("Static Bloom (mix)")
        app.capture("tags-saved")

        # Start with two confirmed labels. Hold the first detach in flight
        # and try to remove the other copy from its song menu. The original
        # snapshot alone would incorrectly treat the first label as a home.
        app.click("Edit labels for Glasshouse Tides")
        app.control("Done")
        app.click("Empty Draft", last=True)
        app.click("Done")
        wait_for("second label confirmed", lambda: any(
            label["name"] == "Empty Draft" and "fixture-7" in label["songIds"]
            for label in app.setting("desktop.library.v1")["labels"]))
        fixture_request(origin, {"hold": ["library/detach"]})
        try:
            app.click("Empty Draft", area=lambda c: c["x"] < 300)
            app.page("Collection", rows=1)
            app.click("Add all songs to labels")
            app.control("Label 1 song")
            app.click("Empty Draft", last=True)
            app.click("Done")
            app.wait(dialog=False, rows=1)
            assert not app.setting("desktop.labelEdits.v1")["pending"]
            app.menu("Options for Glasshouse Tides", "Remove from label")
            app.page("Collection", rows=0)
            app.click("Harbor Drive", area=lambda c: c["x"] < 300)
            app.page("Collection", rows=4)
            app.menu("Options for Glasshouse Tides", "Remove from label")
            app.control("Remove this song from your library?")
            app.click("Cancel")
            app.wait(dialog=False, rows=4)
            assert len(app.setting("desktop.labelEdits.v1")["pending"]) == 1
        finally:
            fixture_request(origin, {"hold": []})
        wait_for("first removal completed", lambda: not app.setting("desktop.labelEdits.v1")["pending"])
        assert harbor() == before
    print("Label order, overlapping removals, one-song bulk edits, original position undo and tag validation passed.")


def states(origin):
    fixture_request(origin, {"reset": True, "empty": True, "hold": ["/api/fetch/home", "library/sync"]})
    with Desktop("empty", origin) as app:
        app.wait(page="Home", synced=False, loading=True)
        app.capture("loading")
        fixture_request(origin, {"hold": []})
        app.page("Home", rows=0)
        app.control("Find something to play")
        app.capture("empty-home")
        app.click("Liked Songs", area=lambda c: c["x"] < 300)
        app.page("Liked Songs", rows=0)
        app.control("No liked songs yet")
        app.capture("empty-liked")
        app.downloads()
        app.control("Save music to listen offline")
        app.capture("empty-downloads")
        app.close_dialog()
        app.key("ctrl+j")
        app.wait(dialog=True, queue=True)
        app.control("Nothing queued")
        app.control("Autoplay")
        app.capture("empty-queue")
        app.click("Search music")
        app.page("Search", dialog=False)
        app.capture("empty-search")
    fixture_request(origin, {"reset": True, "fail": ["library/sync", "/api/fetch/home", "getAlbumList2"]})
    with Desktop("recovery", origin) as app:
        app.page("Home", offline=True)
        app.control("Try again")
        app.capture("connection-error")
        app.narrow("connection-error", "Try again")
        fixture_request(origin, {"fail": [], "hold": ["/rest/download"]})
        app.click("Try again")
        app.page("Home", synced=True, offline=False, ready=0, total=15)
        app.downloads()
        app.control("0 of 15 songs on this computer")
        app.capture("sync")
        # The launcher must raise the running instance without a second
        # catalog recovery sweeping partial files out from under it.
        partial = app.db.parent / "audio" / "cafefeed-123456.part"
        partial.write_bytes(b"in progress")
        subprocess.run([BIN], env=app.env, check=True, timeout=10, capture_output=True)
        assert partial.read_bytes() == b"in progress"
        partial.unlink()
        app.click("Pause")
        app.wait(paused=True)
        fixture_request(origin, {"hold": []})
        app.capture("sync-paused")
        app.wait(paused=True, ready=0)
        app.click("Resume")
        app.wait(paused=False, ready=15, total=15)
        app.control("15 of 15 songs on this computer")
        app.close_dialog()
        app.page("Home")
    print("Loading, empty views, Retry and pausing active downloads passed.")


if __name__ == "__main__" and "--handoff" not in sys.argv:
    with fixture() as origin:
        sections = {"--catalog": catalog, "--editing": editing, "--states": states,
                    "--end": playback_end, "--resume": opus_resume}
        if len(sys.argv) > 2:
            for arg in sys.argv[2:]:
                sections[arg](origin)
        else:
            for check in sections.values():
                check(origin)
            handoff()
    assert not re.search(r"CRITICAL|exceeds AdwApplicationWindow|Gtk-WARNING|panicked", APP_LOG.read_text()), APP_LOG
