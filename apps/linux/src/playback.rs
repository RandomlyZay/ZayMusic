//! Playbin owns the audio clock. A queued URI is committed to the core only
//! on StreamStart, never when the demuxer first asks for the next file.
use super::{
    glib, gst, gtk, json, mpris, parse, songs, tail, ui, App, Bus, Msg, NativeCore, Value, PLAYBACK,
};
use gstreamer::prelude::*;
use relm4::{gtk::prelude::*, Sender};
use std::{
    collections::VecDeque,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Mutex,
    },
    time::Duration,
};

pub(super) struct Preload {
    epoch: u64,
    id: String,
}

fn invalidate_changed(pending: &mut VecDeque<Preload>, snapshot: &Value) -> bool {
    let epoch = snapshot["playbackEpoch"].as_u64().unwrap_or_default();
    let invalid = pending.iter().enumerate().any(|(index, plan)| {
        plan.epoch != epoch + index as u64 || snapshot["upcoming"][index]["id"] != plan.id
    });
    if invalid {
        pending.clear();
    }
    invalid
}

pub(super) struct Audio {
    pub player: gst::Element,
    pub watch: gst::bus::BusWatchGuard,
    pub started: Arc<AtomicBool>,
    pub pending: Arc<Mutex<VecDeque<Preload>>>,
    pub epoch: Arc<AtomicU64>,
}

pub(super) fn engine(core: &Arc<NativeCore>, input: &Sender<Msg>) -> Audio {
    let epoch = Arc::new(AtomicU64::new(0));
    gst::init().expect("GStreamer initialization");
    let player = gst::ElementFactory::make("playbin3")
        .build()
        .expect("playbin3 required");
    crate::audio_source::connect(&player);
    if std::env::var_os("ZAY_SILENT").is_some() {
        let sink = gst::ElementFactory::make("fakesink")
            .property("sync", true)
            .build()
            .unwrap();
        player.set_property("audio-sink", &sink);
    }
    let pending = Arc::new(Mutex::new(VecDeque::<Preload>::new()));
    let stream_started = Arc::new(AtomicBool::new(false));
    let next_core = core.clone();
    let next_pending = pending.clone();
    player.connect("about-to-finish", false, move |values| {
        if let Ok(player) = values[0].get::<gst::Element>() {
            let uri = {
                let mut pending = next_pending.lock().unwrap();
                next_core
                    .queue_command(PLAYBACK.into())
                    .ok()
                    .and_then(|snapshot| {
                        let value = parse(&snapshot);
                        let next = &value["upcoming"][pending.len()];
                        if next.is_null() {
                            return None;
                        }
                        let uri = next_core.media_url(next.to_string(), false).ok()?;
                        let epoch = value["playbackEpoch"].as_u64()? + pending.len() as u64;
                        pending.push_back(Preload {
                            epoch,
                            id: next["id"].as_str()?.into(),
                        });
                        Some(uri)
                    })
            };
            if let Some(uri) = uri {
                crate::audio_source::select(&player, &uri);
            }
        }
        None
    });
    let bus_core = core.clone();
    let bus_pending = pending.clone();
    let bus_started = stream_started.clone();

    let tx = input.clone();
    let stream_epoch = epoch.clone();
    let bus = player.bus().unwrap();
    bus.set_sync_handler(move |_, message| {
        if matches!(message.view(), gst::MessageView::StreamStart(_)) {
            if bus_started.swap(true, Ordering::SeqCst) {
                let mut pending = bus_pending.lock().unwrap();
                let expected = pending.pop_front();
                if let Some(expected) = expected {
                    let old = bus_core
                        .queue_command(PLAYBACK.into())
                        .map(|s| parse(&s))
                        .unwrap_or_default();
                    let advance = json!({
                        "op":"next","view":"playback","expectedPlaybackEpoch":expected.epoch,
                        "expectedNextId":expected.id
                    });
                    if old["playbackEpoch"] == expected.epoch
                        && old["upcoming"][0]["id"] == expected.id
                    {
                        let song = &old["current"];
                        let duration = song["duration"].as_f64().unwrap_or(0.);
                        let _ = bus_core.clone().playback_progress(
                            old["playbackEpoch"].as_u64().unwrap_or(0),
                            song["id"].as_str().unwrap_or("").into(),
                            duration,
                            duration,
                            true,
                        );
                    }
                    if bus_core.queue_command(advance.to_string()).is_err() {
                        pending.clear();
                        // Changing state on a streaming thread can deadlock playbin.
                        // Rebuild on GTK without advancing a replacement selection.
                        tx.emit(Msg::Bus(stream_epoch.load(Ordering::SeqCst), Bus::Rebuild));
                        return gst::BusSyncReply::Pass;
                    }
                }
            }
            tx.emit(Msg::Bus(stream_epoch.load(Ordering::SeqCst), Bus::Stream));
        }
        gst::BusSyncReply::Pass
    });
    // Errors, end of stream and preroll completion reach the UI thread as messages.
    let tx = input.clone();
    let bus_epoch = epoch.clone();
    let bus_watch = bus
        .add_watch_local(move |_, message| {
            let id = bus_epoch.load(Ordering::SeqCst);
            match message.view() {
                gst::MessageView::Error(error) => {
                    let offline = matches!(
                        error.error().kind::<gst::ResourceError>(),
                        Some(
                            gst::ResourceError::OpenRead
                                | gst::ResourceError::OpenReadWrite
                                | gst::ResourceError::NotFound
                                | gst::ResourceError::Read
                        )
                    );
                    tx.emit(Msg::Bus(id, Bus::Error { offline }));
                }
                gst::MessageView::Eos(_) => tx.emit(Msg::Bus(id, Bus::Eos)),
                gst::MessageView::AsyncDone(_) => tx.emit(Msg::Bus(id, Bus::Ready)),
                _ => {}
            }
            glib::ControlFlow::Continue
        })
        .expect("GStreamer bus watch");
    Audio {
        player,
        watch: bus_watch,
        started: stream_started,
        pending,
        epoch,
    }
}

#[derive(Default)]
pub(super) struct Retry {
    retried: bool,
    skipped: usize,
}
#[derive(Debug, PartialEq)]
enum Recovery {
    Retry,
    Skip,
    Stop,
}
impl Retry {
    fn failure(&mut self) -> Recovery {
        if !self.retried {
            self.retried = true;
            return Recovery::Retry;
        }
        // Same episode limit as iPhone. A whole unreachable server should
        // never drain the queue or loop under Repeat One.
        if self.skipped >= 3 {
            return Recovery::Stop;
        }
        self.skipped += 1;
        self.retried = false;
        Recovery::Skip
    }
}

impl App {
    fn snapshot(&self) -> Value {
        self.core
            .queue_command(PLAYBACK.into())
            .map(|s| parse(&s))
            .unwrap_or_default()
    }
    fn intent(&mut self) -> u64 {
        self.play_request = self.core.begin_playback_request();
        self.radio_inflight = false;
        self.resume_after_radio = false;
        self.retry = Retry::default();
        self.play_request
    }
    pub(super) fn start_request(&mut self, command: Value) {
        let request = self.intent();
        let core = self.core.clone();
        let tx = self.input.clone();
        std::thread::spawn(move || {
            let result = core
                .play_request(request, command.to_string())
                .map(|s| parse(&s))
                .map_err(|_| "Couldn’t start playback. Try again.".to_owned());
            tx.emit(Msg::PlayReady(request, result));
        });
    }
    pub(super) fn play_ready(&mut self, request: u64, result: Result<Value, String>) {
        if request != self.play_request {
            return;
        }
        let v = match result {
            Ok(v) => v,
            Err(e) => {
                self.error(&e);
                return;
            }
        };
        if v["emptyLibrary"] == true {
            self.toast("There are no saved songs by this artist.");
            return;
        }
        if let Some(warning) = v["warning"].as_str().filter(|w| !w.is_empty()) {
            self.toast(warning);
        }
        if v["context"]["kind"] == "songRadio"
            && v["current"]["id"] == self.current_id
            && !self.failed
        {
            if invalidate_changed(&mut self.pending.lock().unwrap(), &self.snapshot()) {
                self.save_position(self.clock());
                self.start(true);
                return;
            }
            self.refresh_now(false);
            self.save_position(self.clock());
            self.set_playing(true);
            self.request_radio();
        } else {
            self.start(true);
        }
        self.build_sidebar();
    }
    pub(super) fn play_rows(&mut self, rows: Vec<Value>, index: usize, context: Value) {
        if rows.get(index).is_none_or(|r| !ui::is_song(r)) {
            return;
        }
        self.start_request(json!({"op":"tap","songs":rows,"index":index,"context":context}));
    }
    pub(super) fn play_at(&mut self, index: usize) {
        let Some(item) = self.rows.get(index).cloned() else {
            return;
        };
        if self.selecting {
            if let Some(id) = item["id"].as_str() {
                self.input.emit(Msg::ToggleSelected(id.to_owned()));
            }
            return;
        }
        self.play_rows(self.rows.clone(), index, self.play_context());
    }
    pub(super) fn play_search(&mut self, song: Value) {
        self.remember_search();
        self.start_request(json!({"op":"tap","songs":[song],"fromSearch":true}));
    }
    pub(super) fn play_collection(&mut self) {
        if self.toggle_collection() {
            return;
        }
        if self.rows.is_empty() {
            return;
        }
        self.start_request(
            json!({"op":"collection","context":self.play_context(),"songs":self.rows}),
        );
    }
    pub(super) fn play_shortcut(&mut self, context: Value) {
        let id = context["id"].as_str().unwrap_or_default();
        let local = match context["kind"].as_str() {
            Some("liked") => self.library.snapshot.as_ref().map(|s| s.liked()),
            Some("playlists") => Some(self.label_tracks(id)),
            _ => None,
        };
        if let Some(rows) = local.filter(|rows| !rows.is_empty()) {
            self.start_request(json!({"op":"collection","context":context,"songs":rows}));
        } else {
            self.start_request(json!({"op":"shortcut","context":context}));
        }
    }
    pub(super) fn shuffle_list(&mut self, density: String) {
        self.start_request(json!({"op":"shuffle","density":density,"songs":self.rows,"context":self.play_context()}));
    }
    pub(super) fn artist_play(&mut self, op: &str) {
        let mut context = self.context.clone();
        context["kind"] = json!("artists");
        if matches!(op, "play" | "shuffle") {
            if op == "play" && self.toggle_collection() {
                return;
            }
            let mut all = songs(&self.extra["artistSongs"]);
            if all.is_empty() {
                all.clone_from(&self.rows);
            }
            if op == "shuffle" {
                self.start_request(
                    json!({"op":"shuffle","density":"off","context":context,"songs":all}),
                );
            } else if !all.is_empty() {
                self.play_rows(all, 0, context);
            } else {
                self.play_shortcut(context);
            }
        } else if op == "artistRadio" {
            let fallback = songs(&self.extra["artistSongs"]);
            let seeds = if self.rows.is_empty() {
                &fallback
            } else {
                &self.rows
            };
            self.start_request(json!({"op":op,"context":context,"songs":seeds.iter().take(10).collect::<Vec<_>>()}));
        } else if op == "artistLibraryShuffle" {
            self.start_request(json!({"op":op,"context":context}));
        }
    }
    pub(super) fn song_radio(&mut self, mut song: Value) {
        if let Some(obj) = song.as_object_mut() {
            for key in [
                "queueLane",
                "queueIndex",
                "playlistId",
                "playlistIndex",
                "viaRadio",
                "autoplay",
            ] {
                obj.remove(key);
            }
        }
        self.start_request(json!({"op":"songRadio","songs":[song],"context":{"kind":"songRadio","id":song["id"],"name":song["title"],"artist":song["artist"]}}));
    }
    fn clock(&self) -> f64 {
        if let Some(position) = self.pending_seek {
            return position;
        }
        self.player
            .query_position::<gst::ClockTime>()
            .map(|t| t.seconds_f64())
            .unwrap_or(self.position)
    }
    /// The core ignores reports from an older epoch or another song.
    fn save_position(&self, position: f64) {
        if self.current_id.is_empty() {
            return;
        }
        if let Ok(text) = self.core.queue_command(PLAYBACK.into()) {
            let _ = self.core.save_playback_position(
                parse(&text)["playbackEpoch"].as_u64().unwrap_or(0),
                self.current_id.clone(),
                position,
            );
        }
    }
    pub(super) fn seek_to(&mut self, seconds: f64) {
        let target = if self.duration > 0. {
            seconds.clamp(0., self.duration)
        } else {
            seconds.max(0.)
        };
        if self.pending_seek.is_some() {
            // Not prerolled yet: move the restore target instead.
            self.pending_seek = Some(target);
        } else {
            // KEY_UNIT snaps Ogg Opus to an earlier page. Repeated paused
            // restores would then overwrite the saved clock with that page.
            let time = gst::ClockTime::from_nseconds((target * 1e9).round() as u64);
            let seek = |flags| self.player.seek_simple(gst::SeekFlags::FLUSH | flags, time);
            if seek(gst::SeekFlags::ACCURATE).is_err() && seek(gst::SeekFlags::empty()).is_err() {
                return;
            }
        }
        self.position = target;
        self.tail
            .seek(target, self.wants_playback && self.pending_seek.is_none());
        self.save_position(target);
        mpris::seeked(target);
    }

    pub(super) fn seek_by(&mut self, offset: i64) {
        let target = self.clock() + offset as f64 / 1e6;
        if self.duration > 0. && target > self.duration {
            self.step(true);
        } else {
            self.seek_to(target);
        }
    }
    pub(super) fn set_position(&mut self, track: &str, position: i64) {
        let seconds = position as f64 / 1e6;
        if !self.current_id.is_empty()
            && track == mpris::track_path(&self.current_id)
            && seconds >= 0.
            && (self.duration <= 0. || seconds <= self.duration)
        {
            self.seek_to(seconds);
        }
    }
    pub(super) fn volume(&mut self, value: f64) {
        if !value.is_finite() {
            return;
        }
        self.volume = value.clamp(0., 1.);
        let _ = self.core.set_volume(self.volume);
        self.player.set_property("volume", self.volume);
        self.bar.volume.set_value(self.volume);
        mpris::notify(&self.core, &self.player);
    }
    pub(super) fn set_playing(&mut self, on: bool) {
        if !on {
            self.intent();
            let position = self.clock();
            if self.wants_playback && !self.failed {
                let _ = self.player.set_state(gst::State::Paused);
            }
            self.playing = false;
            self.wants_playback = false;
            self.save_position(position);
        } else if self.current_id.is_empty() {
            if !self.rows.is_empty() && self.kind == "songs" && self.page != "Home" {
                self.play_collection();
            }
            return;
        } else if !self.wants_playback || self.failed {
            self.intent();
            if self.failed || self.player.current_state() == gst::State::Null {
                self.start(true);
                return;
            }
            self.wants_playback = true;
            self.playing = true;
            let _ = self.player.set_state(gst::State::Playing);
            self.request_radio();
        }
        self.refresh_now(false);
    }
    pub(super) fn step(&mut self, next: bool) {
        self.intent();
        let direction = if next { "next" } else { "previous" };
        let Ok(text) = self.core.queue_command(
            json!({"op":direction,"position":self.clock(),"view":"playback"}).to_string(),
        ) else {
            return;
        };
        let reply = parse(&text);
        if reply["restart"] == true {
            self.seek_to(0.);
        } else if reply["continue"] == true {
            self.start(self.wants_playback);
        } else {
            self.finish_playing();
        }
    }
    pub(super) fn mode(&mut self, op: &str) {
        self.queue_command(json!({"op":op}));
    }
    pub(super) fn loop_mode(&mut self, mode: &str) {
        for _ in 0..3 {
            if self.repeat == mode {
                break;
            }
            self.mode("repeat");
        }
    }
    pub(super) fn queue_command(&mut self, mut command: Value) {
        let jump = command["restart"] == true;
        if jump {
            self.intent();
        }
        command["view"] = json!("playback");
        let mut pending = self.pending.lock().unwrap();
        let Ok(text) = self.core.queue_command(command.to_string()) else {
            drop(pending);
            self.error("The queue changed. Try again.");
            if self.queue_dialog.is_some() {
                self.render_queue();
            }
            return;
        };
        let snapshot = parse(&text);
        let rebuild = invalidate_changed(&mut pending, &snapshot);
        drop(pending);
        if jump || snapshot["current"]["id"].as_str().unwrap_or_default() != self.current_id {
            self.start(jump || self.wants_playback);
        } else if rebuild {
            self.save_position(self.clock());
            self.start(self.wants_playback);
        } else {
            self.refresh_now(false);
        }
        if self.queue_dialog.is_some() {
            self.render_queue();
        }
    }
    pub(super) fn autoplay(&mut self, on: bool) {
        if self.autoplay_enabled == on {
            return;
        }
        let mut pending = self.pending.lock().unwrap();
        let changed = self.core.set_autoplay(on).is_ok();
        let rebuild = changed && invalidate_changed(&mut pending, &self.snapshot());
        drop(pending);
        if changed {
            self.autoplay_enabled = on;
            if rebuild {
                self.save_position(self.clock());
                self.start(self.wants_playback);
            } else if on {
                self.request_radio();
            }
        } else {
            self.error("Couldn’t change Autoplay.");
        }
        if self.queue_dialog.is_some() {
            self.render_queue();
        }
    }
    fn request_radio(&mut self) {
        if !self.wants_playback || self.radio_inflight {
            return;
        }
        self.radio_inflight = true;
        let core = self.core.clone();
        let tx = self.input.clone();
        let intent = self.play_request;
        std::thread::spawn(move || {
            let extended = core.ensure_radio().unwrap_or(false);
            tx.emit(Msg::RadioDone(intent, extended));
            if extended {
                let _ = core.warm_upcoming();
            }
        });
    }
    pub(super) fn radio_done(&mut self, intent: u64, extended: bool) {
        if intent != self.play_request {
            return;
        }
        self.radio_inflight = false;
        if self.resume_after_radio && self.wants_playback {
            self.resume_after_radio = false;
            if self.advance() {
                self.start(true);
            } else {
                self.finish_playing();
            }
        } else {
            let was_error = self.last_radio_error.clone();
            self.refresh_now(false);
            if self.queue_dialog.is_some() && (extended || was_error != self.last_radio_error) {
                self.render_queue();
            }
        }
    }
    fn advance(&self) -> bool {
        self.core
            .queue_command(r#"{"op":"next","view":"playback"}"#.into())
            .ok()
            .is_some_and(|text| parse(&text)["continue"] == true)
    }
    pub(super) fn stop(&mut self) {
        self.intent();
        self.finish_playing();
    }
    fn finish_playing(&mut self) {
        self.wants_playback = false;
        self.playing = false;
        self.resume_after_radio = false;
        self.pending_seek = None;
        let _ = self.player.set_state(gst::State::Null);
        self.stream_epoch.fetch_add(1, Ordering::SeqCst);
        self.pending.lock().unwrap().clear();
        self.stream_started.store(false, Ordering::SeqCst);
        self.position = 0.;
        self.save_position(0.);
        self.refresh_now(false);
    }
    pub(super) fn start(&mut self, playing: bool) {
        let snapshot = self.snapshot();
        let song = &snapshot["current"];
        let _ = self.player.set_state(gst::State::Null);
        let stream = self.stream_epoch.fetch_add(1, Ordering::SeqCst) + 1;
        self.pending.lock().unwrap().clear();
        self.stream_started.store(false, Ordering::SeqCst);
        self.failed = false;
        self.resume_after_radio = false;
        self.position = 0.;
        self.wants_playback = playing && !song.is_null();
        self.playing = self.wants_playback;
        let resume = snapshot["resumePosition"].as_f64().unwrap_or(0.);
        self.pending_seek = (resume > 0.).then_some(resume);
        if song.is_null() {
            self.refresh_now(true);
            return;
        }
        // A corrupt local copy must not trap the one permitted retry on
        // the same bytes. Fetch the original recording (or preview) directly.
        let url = self.core.media_url(song.to_string(), self.retry.retried);
        let Ok(url) = url else {
            self.refresh_now(true);
            self.input
                .emit(Msg::Bus(stream, Bus::Error { offline: false }));
            return;
        };
        crate::audio_source::select(&self.player, &url);
        // Match the phone's original-level playback. Only explicit desktop
        // volume changes affect the signal, including across gapless handoffs.
        self.player.set_property("volume", self.volume);
        let state = if playing {
            gst::State::Playing
        } else {
            gst::State::Paused
        };
        if self.player.set_state(state).is_err() {
            self.input
                .emit(Msg::Bus(stream, Bus::Error { offline: false }));
        }
        self.refresh_now(false);
        if playing {
            self.request_radio();
            let core = self.core.clone();
            std::thread::spawn(move || {
                let _ = core.warm_upcoming();
            });
        }
    }
    pub(super) fn bus_event(&mut self, epoch: u64, event: Bus) {
        if self.stream_epoch.load(Ordering::SeqCst) != epoch {
            return;
        }
        match event {
            Bus::Rebuild => self.start(self.wants_playback),
            Bus::Stream => {
                self.refresh_now(false);
                if self.wants_playback {
                    self.request_radio();
                }
            }
            Bus::Ready => {
                if let Some(position) = self.pending_seek.take() {
                    self.seek_to(position);
                }
                self.refresh_now(false);
            }
            Bus::Error { offline } => {
                if self.failed {
                    return;
                }
                let local = self
                    .player
                    .property::<Option<String>>("current-uri")
                    .is_some_and(|s| crate::audio_source::is_local(&s));
                if self.position > 0. {
                    self.save_position(self.position);
                }
                let _ = self.player.set_state(gst::State::Null);
                self.stream_epoch.fetch_add(1, Ordering::SeqCst);
                self.failed = true;
                self.playing = false;
                self.pending_seek = None;
                if self.wants_playback {
                    match self.retry.failure() {
                        Recovery::Retry => {
                            let tx = self.input.clone();
                            let intent = self.play_request;
                            glib::timeout_add_local_once(Duration::from_millis(650), move || {
                                tx.emit(Msg::Retry(intent))
                            });
                        }
                        Recovery::Skip if self.advance() => {
                            self.start(true);
                            return;
                        }
                        _ => {
                            self.wants_playback = false;
                            self.error(ui::playback_failure(
                                offline || self.library.offline,
                                self.preview,
                                local,
                            ));
                        }
                    }
                }
                self.refresh_now(false);
            }
            Bus::Eos => self.finish_item(self.snapshot()),
        }
    }

    fn finish_item(&mut self, snapshot: Value) {
        let song = &snapshot["current"];
        if !self.wants_playback || song["id"] != self.current_id {
            return;
        }
        let Some(epoch) = snapshot["playbackEpoch"].as_u64() else {
            return;
        };
        let _ = self.core.clone().playback_progress(
            epoch,
            self.current_id.clone(),
            self.duration,
            self.duration,
            true,
        );
        self.retry = Retry::default();
        // A queued selection can finish loading while the decoder is
        // stopping. Commit only the item that actually reached its end.
        let next = json!({"op":"next","view":"playback","expectedPlaybackEpoch":epoch,
                          "expectedNextId":snapshot["upcoming"][0]["id"]});
        match self.core.queue_command(next.to_string()) {
            Ok(reply) if parse(&reply)["continue"] == true => self.start(true),
            Err(_) if self.snapshot()["playbackEpoch"] != epoch => self.start(self.wants_playback),
            _ => {
                if self.player.current_state() != gst::State::Null {
                    let _ = self.player.set_state(gst::State::Paused);
                }
                self.playing = false;
                self.resume_after_radio = true;
                self.request_radio();
            }
        }
    }
    pub(super) fn retry_playback(&mut self, id: u64) {
        if self.play_request == id && self.wants_playback && self.failed {
            self.start(true);
        }
    }
    fn tail_key(&self, snapshot: &Value) -> tail::Key {
        tail::Key {
            stream: self.stream_epoch.load(Ordering::SeqCst),
            epoch: snapshot["playbackEpoch"].as_u64().unwrap_or_default(),
        }
    }

    pub(super) fn measured_end(&mut self, key: tail::Key, length: f64, end: f64) {
        if self.tail.measured(key, length, end, self.clock()) {
            self.refresh_now(false);
        }
    }

    pub(super) fn check_end(&mut self, key: tail::Key) {
        let playing = self.wants_playback && self.player.current_state() == gst::State::Playing;
        if !self.tail.reached(key, self.clock(), playing) || self.tail_key(&self.snapshot()) != key
        {
            return;
        }
        // A decoder may already have selected the next URI. Stop that
        // pipeline before completing this item through the normal EOS path.
        let _ = self.player.set_state(gst::State::Null);
        self.stream_epoch.fetch_add(1, Ordering::SeqCst);
        self.pending.lock().unwrap().clear();
        self.stream_started.store(false, Ordering::SeqCst);
        let snapshot = self.snapshot();
        if snapshot["playbackEpoch"] == key.epoch {
            self.finish_item(snapshot);
        } else {
            // A real handoff won the race. Never advance twice.
            self.start(self.wants_playback);
        }
    }
    pub(super) fn playback_tick(&mut self) {
        if self.wants_playback && self.tick.is_multiple_of(5) {
            self.request_radio();
            if self.player.current_state() == gst::State::Playing {
                self.retry = Retry::default();
                self.save_position(self.clock());
            }
        }
        if !self.current_id.is_empty() {
            self.refresh_now(false);
        }
    }
    pub(super) fn refresh_now(&mut self, force: bool) {
        let v = self.snapshot();
        let current = &v["current"];
        self.shuffle = v["state"]["shuffle"] == true;
        self.repeat = v["state"]["repeat"].as_str().unwrap_or("off").into();
        let id = current["id"].as_str().unwrap_or("");
        let changed = force || self.current != *current || self.play_source != v["context"];
        if changed {
            if self.current_id != id {
                self.position = 0.;
            }
            self.play_source = v["context"].clone();
            self.title = current["title"].as_str().unwrap_or("").into();
            self.artist = current["artist"].as_str().unwrap_or("").into();
            self.starred = self.is_liked(current);
            self.preview = id.starts_with("yt:");
            self.current_id = id.to_owned();
            self.current = current.clone();
            self.track_status.borrow_mut().playing = id.to_owned();
            mark_playing(self.scroll.upcast_ref(), &format!("track:{id}"));
            if self.queue_dialog.is_some() {
                self.render_queue();
            }
            if self.page == "Now Playing" {
                self.render(false);
            }
        }
        self.last_radio_error = v["radioError"].as_str().unwrap_or("").to_owned();
        self.position = self.clock();
        let key = self.tail_key(&v);
        let reported = self
            .player
            .query_duration::<gst::ClockTime>()
            .map(|v| v.seconds_f64())
            .filter(|n| *n > 0.);
        // While playbin prepares a gapless successor, its duration query
        // can already refer to the next URI. Until StreamStart the clock,
        // measured end and seek bar must still belong to this recording.
        let length = if self
            .pending
            .lock()
            .unwrap()
            .front()
            .is_some_and(|p| p.epoch == key.epoch)
        {
            self.tail.source_length(key)
        } else {
            reported
        };
        self.duration = self.tail.update(
            key,
            &self.player,
            length.or(current["duration"].as_f64()).unwrap_or(0.),
            self.position,
            length.is_some()
                && self.playing
                && self.pending_seek.is_none()
                && self.player.current_state() == gst::State::Playing,
        );
        mpris::track_length(key.epoch, self.duration);
        if self.playing && self.player.current_state() == gst::State::Playing {
            let _ = self.core.clone().playback_progress(
                v["playbackEpoch"].as_u64().unwrap_or(0),
                self.current_id.clone(),
                self.position,
                self.duration,
                true,
            );
        }
        self.bar.sync(self, changed);
        self.sync_hero_play();
        for shortcut in self.shortcuts.borrow().iter() {
            shortcut.sync(self);
        }
        mpris::notify(&self.core, &self.player);
    }
}
/// Move the now-playing highlight without rebuilding the page.
fn mark_playing(widget: &gtk::Widget, name: &str) {
    let mut child = widget.first_child();
    while let Some(current) = child {
        if current.widget_name().starts_with("track:") {
            if current.widget_name() == name {
                current.add_css_class("now-playing");
            } else {
                current.remove_css_class("now-playing");
            }
        } else {
            mark_playing(&current, name);
        }
        child = current.next_sibling();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_rebuild_gapless_audio_when_the_preloaded_sequence_changed() {
        let mut plan = VecDeque::from([
            Preload {
                epoch: 7,
                id: "B".into(),
            },
            Preload {
                epoch: 8,
                id: "C".into(),
            },
        ]);
        let mut queue = json!({"playbackEpoch":7,"upcoming":[{"id":"B"},{"id":"C"},{"id":"D"}]});
        assert!(!invalidate_changed(&mut plan, &queue));
        queue["upcoming"][1]["id"] = json!("D");
        assert!(invalidate_changed(&mut plan, &queue));
        assert!(plan.is_empty());
        plan.push_back(Preload {
            epoch: 6,
            id: "B".into(),
        });
        assert!(invalidate_changed(&mut plan, &queue));
        assert!(!invalidate_changed(&mut plan, &queue));
    }
    #[test]
    fn broken_queue_retries_each_song_once_then_stops() {
        let mut r = Retry::default();
        for _ in 0..3 {
            assert_eq!(r.failure(), Recovery::Retry);
            assert_eq!(r.failure(), Recovery::Skip);
        }
        assert_eq!(r.failure(), Recovery::Retry);
        assert_eq!(r.failure(), Recovery::Stop);
    }
}
