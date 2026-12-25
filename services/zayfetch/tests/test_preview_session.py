"""The prepared preview path must preserve identity, quality and the normal fallback."""

import json
import shutil
import time
from types import SimpleNamespace

import pytest

from zayfetch import preview, preview_runtime, preview_session


class Extractor:
    def __init__(self):
        self.counters = []
        self.actual = None

    def initialize(self):
        pass

    def _download_webpage(self, *_):
        return "general landing"

    def extract_ytcfg(self, *_):
        return {"web": 1}

    def extract_yt_initial_data(self, *args, **kwargs):
        return {}

    def _is_premium_subscriber(self, initial):
        return True

    def _download_ytcfg(self, client, *_):
        return {"name": client}

    def _extract_player_url(self, config):
        return "player.js"

    def _load_player(self, **kwargs):
        return "player"

    def _get_requested_clients(self, address, args, premium):
        assert premium
        return ["web_music"]

    def _extract_player_responses(self, clients, video_id, page, client, web, premium):
        assert page == "general landing" and web == {"web": 1}
        web.clear()
        self.counters.append(video_id)
        return [{"videoDetails": {"videoId": self.actual or video_id, "title": "test", "lengthSeconds": "32"}}], {}

    _webpage_client = "web"
    _jsc_director = SimpleNamespace(providers={})

    def _list_formats(self, video_id, micro, details, responses, players, duration):
        assert duration == 32
        return None, None, [{"url": "https://audio.example/" + video_id}], {}


class Player:
    def __init__(self):
        self.extractor = Extractor()
        self.ext = "m4a"
        self.closed = False

    def close(self):
        self.closed = True

    def get_info_extractor(self, name):
        assert name == "Youtube"
        return self.extractor

    def process_video_result(self, value, download):
        assert not download
        return dict(id=value["id"], ext=self.ext, url=value["formats"][0]["url"])


@pytest.fixture
def prepared(monkeypatch):
    stamp = [(1, 1)]
    monkeypatch.setattr(preview_session, "_stamp", lambda: stamp[0])
    monkeypatch.setattr(preview_session, "_setup", None)
    monkeypatch.setattr(preview_session, "_preparing", None)
    monkeypatch.setattr(preview, "_player", Player)
    return stamp


def test_prepare_reuses_client_but_never_a_track_or_old_session(prepared):
    player = Player()
    preview_session.prepare(lambda: player)
    setup = preview_session.current()
    assert preview.prepared_url("a") == "https://audio.example/a"
    assert preview.prepared_url("b") == "https://audio.example/b"
    assert player.extractor.counters == ["a", "b"]
    prepared[0] = (1, 2)
    assert preview_session.current() is None
    assert preview.prepared_url("c") == "https://audio.example/c"
    assert preview_session.current() is not setup
    assert player.extractor.counters == ["a", "b"]
    prepared[0] = None
    assert preview.prepared_url("d") is None


def test_refresh_during_preparation_gets_one_retry(prepared):
    players = []

    def factory():
        if not players:
            prepared[0] = (2, 1)
        players.append(Player())
        return players[-1]

    preview_session.prepare(factory)
    assert len(players) == 4
    assert preview_session.current().stamp == (2, 1)
    assert preview.prepared_url("a")
    assert not players[0].extractor.counters


def test_replaced_sessions_close_every_client(prepared):
    players = []

    def factory():
        players.append(Player())
        return players[-1]

    preview_session.prepare(factory)
    setup = preview_session.current()
    busy = setup.idle.get_nowait()
    prepared[0] = (1, 2)
    preview_session.prepare(factory)
    assert [p.closed for p in players if p is not busy] == [True, False, False]
    assert not busy.closed
    setup.release(busy)
    assert busy.closed

    def broken():
        player = factory()
        player.extractor._extract_player_url = lambda config: None
        return player

    prepared[0] = (1, 3)
    preview_session.prepare(broken)
    assert [p.closed for p in players[-2:]] == [True, True]


def test_reject_wrong_song_and_non_aac_then_fall_back(prepared, monkeypatch):
    player = Player()
    preview_session.prepare(lambda: player)
    player.extractor.actual = "wrong"
    assert preview.prepared_url("wanted") is None
    player.extractor.actual = None
    player.ext = "webm"
    assert preview.prepared_url("wanted") is None
    fallback = SimpleNamespace(extract_info=lambda *a, **k: {"url": "https://audio.example/ordinary"})
    monkeypatch.setattr(preview, "_ydl", lambda *a, **k: fallback)
    assert preview._extract_in_process("wanted", with_cookies=True) == "https://audio.example/ordinary"
    preview_session.current().deadline = time.monotonic() - 1
    assert preview_session.current() is None


def test_rejected_url_uses_full_extraction_once(prepared, monkeypatch):
    monkeypatch.setattr(preview, "_rejected", preview.OrderedDict())
    monkeypatch.setattr(preview, "_cache", preview.OrderedDict())
    fallback = SimpleNamespace(extract_info=lambda *a, **k: {"url": "https://audio.example/ordinary"})
    monkeypatch.setattr(preview, "_ydl", lambda *a, **k: fallback)
    url = preview.audio_url("a")
    preview.discard_url(url)
    assert preview.audio_url("a") == "https://audio.example/ordinary"
    assert "a" not in preview._rejected


def test_unexpected_player_interface_uses_original_provider(monkeypatch):
    calls = []
    head = "library" + preview_runtime._CALL
    provider = SimpleNamespace(PROVIDER_NAME="deno",
                               _construct_stdin=lambda *_: head + "{})));",
                               _run_js_runtime=lambda program: calls.append(program) or "original")
    preview_runtime.install(SimpleNamespace(_jsc_director=SimpleNamespace(providers={"deno": provider})))
    monkeypatch.setattr(preview_runtime._runtime, "run", lambda *_: pytest.fail("unexpected call"))
    for program in ("no known prefix", head + "broken)));", head + "{})));"):
        assert provider._run_js_runtime(program) == "original"
    assert len(calls) == 3


@pytest.mark.skipif(not shutil.which("deno"), reason="Deno runs in the service image")
def test_real_runtime_reuses_only_the_same_program_and_recovers():
    library = """
    const jsc = {default: input => ({
       type: "result",
       preprocessed_player: input.player || input.preprocessed_player,
       responses: input.requests.map(x => [input.player || input.preprocessed_player, x])
    })};
    """
    runtime = preview_runtime.PlayerRuntime()
    try:
        def run(version, arg):
            return json.loads(runtime.run(library, version, [arg]))["responses"]
        assert run("one", "a") == [["one", "a"]]
        first = runtime._process
        assert run("one", "b") == [["one", "b"]]
        assert runtime._process is first
        assert run("two", "c") == [["two", "c"]]
        assert first.poll() is not None
        with pytest.raises(ValueError):
            runtime.run('const jsc={default:()=>({type:"error"})};', "two", [0])
        assert runtime._process is None
        assert run("two", "d") == [["two", "d"]]
    finally:
        runtime.close()
