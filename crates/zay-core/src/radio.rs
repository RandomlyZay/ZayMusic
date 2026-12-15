//! Shared autoplay coordination. Network work never holds the queue mutex.
mod artist;
mod song;
use crate::{
    catalog, err,
    model::{self, Song},
    queue::{ArtistPlayback, Queue, Repeat},
    NativeCore, Result,
};
use rand::{seq::SliceRandom, RngExt};
use serde_json::{json, Value};
pub(crate) use song::song_selection;
use std::{
    sync::atomic::Ordering,
    time::{Duration, Instant},
};

#[derive(Clone)]
enum Station {
    BrowseId(String),
    LibraryArtist(String),
    Song { after: Option<String> },
}

impl Station {
    fn add_to(&self, query: &mut Value) {
        match self {
            Self::BrowseId(id) => query["artistBrowseId"] = json!(id),
            Self::LibraryArtist(name) => query["stationArtist"] = json!(name),
            Self::Song { after } => {
                query["songRadio"] = json!(true);
                if let Some(id) = after {
                    query["afterVideoId"] = json!(id);
                }
            }
        }
    }
}

#[derive(Default)]
pub(crate) struct RadioState {
    pub running: bool,
    pub error: String,
    pub(crate) generation: u64,
    epoch: u64,
    result: bool,
    attempted: Option<Instant>,
    waiters: usize,
}
fn can_extend(q: &Queue, autoplay: bool) -> bool {
    let enabled = match &q.artist_playback {
        Some(ArtistPlayback::Radio { .. }) => true,
        Some(ArtistPlayback::LibraryShuffle) => false,
        None => q.song_station().is_some() || autoplay,
    };
    enabled && q.repeat == Repeat::Off && q.sprinkled.is_none() && q.current().is_some()
}
#[uniffi::export]
impl NativeCore {
    pub fn set_autoplay(&self, enabled: bool) -> Result<()> {
        self.autoplay.store(enabled, Ordering::SeqCst);
        self.radio_epoch.fetch_add(1, Ordering::SeqCst);
        self.setting("autoplay".into(), Some(json!(enabled).to_string()))?;
        if !enabled {
            // Radio prefetch may already have filled the queue. Remove only future
            // recommendations, keeping the current song and all explicit requests.
            let mut q = self.queue.lock().map_err(|_| err("Queue unavailable"))?;
            let mut recommendations = q.upcoming_indices();
            recommendations.retain(|&i| q.queue.get(i).is_some_and(|song| song.via_radio));
            if !recommendations.is_empty() {
                recommendations.sort_unstable();
                for i in recommendations.into_iter().rev() {
                    q.remove(i);
                }
                self.prepared
                    .lock()
                    .map_err(|_| err("Playback plan unavailable"))?
                    .clear();
                self.queue_revision.fetch_add(1, Ordering::SeqCst);
                self.persist_native_queue(&q, false)?;
            }
        }
        self.notify("queue");
        Ok(())
    }
    /// Called off the UI thread on resume/advance or periodically near the queue end.
    /// Concurrent callers await the same request; stale responses never change a new queue.
    pub fn ensure_radio(&self) -> Result<bool> {
        let (seed, station, generation, epoch) = {
            let q = self.queue.lock().map_err(|_| err("Queue unavailable"))?;
            if !can_extend(&q, self.autoplay.load(Ordering::SeqCst)) || q.remaining() > 2 {
                return Ok(false);
            }
            let (seed, station) = match &q.artist_playback {
                Some(ArtistPlayback::Radio { seeds }) => (
                    seeds.first().cloned(),
                    Some(Station::from_artist(
                        q.context
                            .as_ref()
                            .ok_or_else(|| err("Missing artist station"))?,
                    )?),
                ),
                _ => match q.song_station() {
                    Some(context) => (
                        Some(song::seed(context)?),
                        Some(Station::Song {
                            after: context["afterVideoId"].as_str().map(str::to_owned),
                        }),
                    ),
                    None => (q.current().cloned(), None),
                },
            };
            (
                seed,
                station,
                self.generation.load(Ordering::SeqCst),
                self.radio_epoch.load(Ordering::SeqCst),
            )
        };
        let mut state = self.radio.lock().map_err(|_| err("Radio unavailable"))?;
        // An older HTTP call may still be in flight when a different
        // station starts. Only coalesce callers for this exact queue.
        if self.generation.load(Ordering::SeqCst) != generation
            || self.radio_epoch.load(Ordering::SeqCst) != epoch
        {
            return Ok(false);
        }
        if state.running && state.generation == generation && state.epoch == epoch {
            state.waiters += 1;
            self.radio_done.notify_all();
            while state.running && state.generation == generation && state.epoch == epoch {
                state = self
                    .radio_done
                    .wait(state)
                    .map_err(|_| err("Radio unavailable"))?;
            }
            state.waiters -= 1;
            return Ok(state.epoch == epoch
                && self.radio_epoch.load(Ordering::SeqCst) == epoch
                && state.generation == generation
                && state.result
                && self.generation.load(Ordering::SeqCst) == generation);
        }
        if state.generation == generation
            && state.epoch == epoch
            && !(station.is_some() && state.result)
            && state
                .attempted
                .is_some_and(|at| at.elapsed() < Duration::from_secs(10))
        {
            return Ok(false);
        }
        state.running = true;
        state.generation = generation;
        state.epoch = epoch;
        state.result = false;
        state.error.clear();
        state.attempted = Some(Instant::now());
        self.radio_done.notify_all();
        drop(state);
        let outcome = (|| -> Result<bool> {
            let mut target = station.clone();
            let mut skipped_page = false;
            loop {
                let batch = self.fetch_radio(
                    seed.as_ref(),
                    match station {
                        Some(Station::Song { .. }) => 50,
                        Some(_) => 30,
                        None => 15,
                    },
                    false,
                    target.as_ref(),
                )?;
                let mut q = self.queue.lock().map_err(|_| err("Queue unavailable"))?;
                if self.generation.load(Ordering::SeqCst) != generation
                    || self.radio_epoch.load(Ordering::SeqCst) != epoch
                    || !can_extend(&q, self.autoplay.load(Ordering::SeqCst))
                {
                    return Ok(false);
                }
                let existing = q
                    .queue
                    .iter()
                    .chain(&q.secondary_queue)
                    .chain(&q.active_song);
                let last = batch
                    .songs
                    .last()
                    .and_then(|s| s.id.strip_prefix("yt:"))
                    .map(str::to_owned);
                let mut fresh = if matches!(station, Some(Station::Song { .. })) {
                    // Keep distinct YTM titles such as "+" and "÷" intact.
                    // The fuzzy matching used for mixed providers strips punctuation.
                    model::unique_radio(existing, batch.songs, |s| s.trim().to_lowercase())
                } else {
                    model::fresh_radio(existing, batch.songs)
                };
                if let Some(Station::Song { after }) = &mut target {
                    // The provider may repeat earlier tracks across pages.
                    // Follow its last row even if we already played that row.
                    if fresh.is_empty() && !skipped_page && last.is_some() && *after != last {
                        *after = last;
                        skipped_page = true;
                        continue;
                    }
                    if !fresh.is_empty() {
                        if let Some(context) = &mut q.context {
                            context["afterVideoId"] = json!(last);
                        }
                    }
                }
                if fresh.is_empty()
                    && batch.from_artist
                    && seed.is_some()
                    && target.take().is_some()
                {
                    // A provider may repeat its entire first station page.
                    // Fall back once to the next artist seed's song radio.
                    continue;
                }
                if let Some(ArtistPlayback::Radio { seeds }) = &mut q.artist_playback {
                    // These tracks are explicit selections, even when we
                    // needed the seed fallback. Autoplay must not strip them.
                    for song in &mut fresh {
                        song.via_radio = false;
                    }
                    if seeds.len() > 1 {
                        seeds.rotate_left(1);
                    }
                }
                if fresh.is_empty() {
                    return Ok(false);
                }
                q.append(fresh);
                self.queue_revision.fetch_add(1, Ordering::SeqCst);
                self.prepared
                    .lock()
                    .map_err(|_| err("Playback plan unavailable"))?
                    .clear();
                self.persist_native_queue(&q, false)?;
                return Ok(true);
            }
        })();
        let mut state = self.radio.lock().map_err(|_| err("Radio unavailable"))?;
        if state.generation != generation || state.epoch != epoch {
            return Ok(false);
        }
        state.running = false;
        state.result = outcome.as_ref().copied().unwrap_or(false);
        if outcome.is_err() || (station.is_some() && !state.result) {
            state.error = "Recommendations unavailable; your queue is preserved.".into();
        }
        self.radio_done.notify_all();
        let changed = state.result;
        drop(state);
        self.notify("queue");
        Ok(changed)
    }
    /// Start a shown list shuffled, optionally weaving in not-yet-owned recommendations.
    pub fn start_shuffle(&self, songs_json: String, density: String) -> Result<String> {
        self.start_shuffle_in(songs_json, density, None)
    }

    /// Start a shuffle and persist the optional collection context with the queue.
    pub fn start_shuffle_in(
        &self,
        songs_json: String,
        density: String,
        context_json: Option<String>,
    ) -> Result<String> {
        let context = context_json
            .map(|text| serde_json::from_str(&text).map_err(|_| err("Invalid play context")))
            .transpose()?
            .unwrap_or(Value::Null);
        let context = crate::queue::play_context(context)?;
        let songs = crate::search::playable(
            serde_json::from_str(&songs_json).map_err(|_| err("Invalid songs"))?,
        )?;
        Ok(self
            .shuffle_tracks(songs, &density, context, None)?
            .to_string())
    }
}

impl NativeCore {
    pub(crate) fn shuffle_tracks(
        &self,
        songs: Vec<Song>,
        density: &str,
        context: Option<Value>,
        request: Option<u64>,
    ) -> Result<Value> {
        if songs.is_empty() {
            return Err(err("Nothing to shuffle"));
        }
        if !["off", "sparse", "dense"].contains(&density) {
            return Err(err("Invalid fresh-song density"));
        }
        let (generation, revision) = {
            let mut q = self.queue.lock().map_err(|_| err("Queue unavailable"))?;
            self.check_playback_request(request)?;
            if let Some(context) = &context {
                self.record_context(context.to_string())?;
            }
            let generation = self.generation.fetch_add(1, Ordering::SeqCst) + 1;
            q.shuffle = true;
            q.set(songs.clone(), rand::rng().random_range(0..songs.len()));
            q.context = context.clone();
            self.playback_epoch.fetch_add(1, Ordering::SeqCst);
            *self
                .resume_position
                .lock()
                .map_err(|_| err("Playback unavailable"))? = Value::Null;
            self.prepared
                .lock()
                .map_err(|_| err("Playback plan unavailable"))?
                .clear();
            self.persist_native_queue(&q, true)?;
            let revision = self.queue_revision.fetch_add(1, Ordering::SeqCst) + 1;
            (generation, revision)
        };
        self.notify("queue");
        if density == "off" {
            // Plain shuffle is complete. Saving the same queue again delays playback.
            return Ok(json!({"applied":true,"generation":generation,"warning":""}));
        }
        let mut warning = String::new();
        let mut fresh = vec![];
        {
            let divisor = if density == "dense" { 3 } else { 7 };
            let need = songs.len().div_ceil(divisor) + 2;
            let seed_count = need.div_ceil(40).clamp(1, 8);
            let mut seeds = songs.clone();
            seeds.shuffle(&mut rand::rng());
            for seed in seeds.iter().take(seed_count) {
                self.check_playback_request(request)?;
                if self.generation.load(Ordering::SeqCst) != generation {
                    return Ok(json!({"applied":false}));
                }
                match self.fetch_radio(Some(seed), 50, true, None) {
                    Ok(more) => fresh.extend(more.songs),
                    Err(_) => {
                        warning = "New songs unavailable. Playing your songs shuffled.".into()
                    }
                }
            }
            fresh = model::fresh_radio(&songs, fresh);
            fresh.shuffle(&mut rand::rng());
            fresh.truncate(need);
            if fresh.is_empty() && warning.is_empty() {
                warning = "No new songs arrived. Playing your songs shuffled.".into();
            }
        }
        {
            let mut q = self.queue.lock().map_err(|_| err("Queue unavailable"))?;
            self.check_playback_request(request)?;
            if self.generation.load(Ordering::SeqCst) != generation {
                return Ok(json!({"applied":false}));
            }
            if !fresh.is_empty() && self.queue_revision.load(Ordering::SeqCst) == revision {
                q.set_woven(songs, fresh, density == "dense");
                q.context = context;
                self.queue_revision.fetch_add(1, Ordering::SeqCst);
                self.playback_epoch.fetch_add(1, Ordering::SeqCst);
                *self
                    .resume_position
                    .lock()
                    .map_err(|_| err("Playback unavailable"))? = Value::Null;
                self.prepared
                    .lock()
                    .map_err(|_| err("Playback plan unavailable"))?
                    .clear();
                self.persist_native_queue(&q, true)?;
            }
        }
        self.notify("queue");
        Ok(json!({"applied":true,"generation":generation,"warning":warning}))
    }
}
struct RadioBatch {
    songs: Vec<Song>,
    from_artist: bool,
}

impl NativeCore {
    fn fetch_radio(
        &self,
        seed: Option<&Song>,
        limit: usize,
        exclude: bool,
        station: Option<&Station>,
    ) -> Result<RadioBatch> {
        let mut p = json!({"limit": limit});
        if let Some(station) = station {
            station.add_to(&mut p);
        }
        if let Some(seed) = seed {
            p["artist"] = json!(seed.artist);
            p["title"] = json!(seed.title);
            p["durationSec"] = json!(seed.duration.round());
            if let Some(id) = seed.id.strip_prefix("yt:") {
                p["videoId"] = json!(id);
            } else {
                p["songId"] = json!(seed.id);
            }
        }
        if exclude {
            p["excludeLibrary"] = json!(1);
        }
        let body: Value = serde_json::from_str(&self.api(
            "fetch".into(),
            "radio".into(),
            "GET".into(),
            p.to_string(),
        )?)
        .map_err(|_| err("Invalid recommendations"))?;
        let song_radio = matches!(station, Some(Station::Song { .. }));
        // An older server may ignore songRadio and return its normal mix
        // including third-party suggestions. Never pass those off as YTM.
        if song_radio && body["sources"] != json!(["ytm-song-radio"]) {
            return Err(err("Song radio unavailable"));
        }
        let from_artist = body["sources"]
            .as_array()
            .is_some_and(|sources| sources.iter().any(|s| s == "ytm-artist-radio"));
        let songs = catalog::list(&body["candidates"])
            .iter()
            .filter(|row| {
                !song_radio
                    || (row["videoId"].as_str().is_some_and(song::video_id)
                        && row["title"].as_str().is_some_and(|s| !s.trim().is_empty())
                        && row["isAvailable"] != false)
            })
            .map(|candidate| {
                let mut song: Song = serde_json::from_value(catalog::preview(candidate))
                    .map_err(|_| err("Invalid recommended song"))?;
                song.via_radio = !exclude && station.is_none();
                Ok(song)
            })
            .collect::<Result<Vec<_>>>()?;
        Ok(RadioBatch { songs, from_artist })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        io::{BufRead, BufReader, Write},
        net::TcpListener,
        sync::{mpsc, Arc},
        thread,
    };
    fn fixture() -> (
        Arc<NativeCore>,
        std::path::PathBuf,
        mpsc::Receiver<()>,
        mpsc::SyncSender<()>,
        thread::JoinHandle<()>,
    ) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let dir = std::env::temp_dir().join(format!("zay-radio-{}", rand::random::<u64>()));
        let core = NativeCore::new(
            format!("http://{}", listener.local_addr().unwrap()),
            dir.to_string_lossy().into(),
        )
        .unwrap();
        core.queue_command(
            json!({"op":"set","songs":[{"id":"seed","title":"Seed","artist":"Artist"}]})
                .to_string(),
        )
        .unwrap();
        let (started_tx, started) = mpsc::sync_channel(1);
        let (finish, finish_rx) = mpsc::sync_channel(1);
        let handle = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .unwrap();
            let mut reader = BufReader::new(stream.try_clone().unwrap());
            let mut first = String::new();
            reader.read_line(&mut first).unwrap();
            assert!(first.contains("/api/fetch/radio?"));
            loop {
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                if line == "\r\n" {
                    break;
                }
            }
            started_tx.send(()).unwrap();
            finish_rx.recv_timeout(Duration::from_secs(5)).unwrap();
            let body=json!({"candidates":[{"videoId":"fake-next","title":"New recording","channel":"Artist","durationSec":100}]}).to_string();
            write!(stream,"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",body.len()).unwrap();
        });
        (core, dir, started, finish, handle)
    }
    #[test]
    fn concurrent_radio_callers_share_one_request() {
        let (core, dir, started, finish, server) = fixture();
        let c = core.clone();
        let first = thread::spawn(move || c.ensure_radio().unwrap());
        started.recv_timeout(Duration::from_secs(5)).unwrap();
        let c = core.clone();
        let second = thread::spawn(move || c.ensure_radio().unwrap());
        let mut state = core.radio.lock().unwrap();
        while state.waiters == 0 {
            let (next, timeout) = core
                .radio_done
                .wait_timeout(state, Duration::from_secs(5))
                .unwrap();
            state = next;
            assert!(!timeout.timed_out());
        }
        drop(state);
        finish.send(()).unwrap();
        assert!(first.join().unwrap());
        assert!(second.join().unwrap());
        server.join().unwrap();
        let queue = core.queue.lock().unwrap();
        assert_eq!(queue.queue.len(), 2);
        assert_eq!(queue.queue[1].id, "yt:fake-next");
        drop(queue);
        assert!(
            !core.ensure_radio().unwrap(),
            "Refill cooldown avoids repeated requests"
        );
        drop(core);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn disabling_autoplay_discards_an_inflight_response() {
        let (core, dir, started, finish, server) = fixture();
        let c = core.clone();
        let work = thread::spawn(move || c.ensure_radio().unwrap());
        started.recv_timeout(Duration::from_secs(5)).unwrap();
        core.set_autoplay(false).unwrap();
        finish.send(()).unwrap();
        assert!(!work.join().unwrap());
        server.join().unwrap();
        assert_eq!(core.queue.lock().unwrap().queue.len(), 1);
        drop(core);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn starting_another_list_discards_old_radio() {
        let (core, dir, started, finish, server) = fixture();
        let c = core.clone();
        let work = thread::spawn(move || c.ensure_radio().unwrap());
        started.recv_timeout(Duration::from_secs(5)).unwrap();
        core.queue_command(
            json!({"op":"set","songs":[{"id":"album","title":"New album"}]}).to_string(),
        )
        .unwrap();
        finish.send(()).unwrap();
        assert!(!work.join().unwrap());
        server.join().unwrap();
        assert_eq!(core.queue.lock().unwrap().current().unwrap().id, "album");
        drop(core);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn repeat_and_sprinkle_and_full_queues_suppress_radio() {
        let dir =
            std::env::temp_dir().join(format!("zay-radio-suppress-{}", rand::random::<u64>()));
        let core =
            NativeCore::new("http://127.0.0.1:9".into(), dir.to_string_lossy().into()).unwrap();
        core.queue_command(json!({"op":"set","songs":[{"id":"seed","title":"Seed"}]}).to_string())
            .unwrap();
        for repeat in [Repeat::All, Repeat::One] {
            core.queue.lock().unwrap().repeat = repeat;
            assert!(!core.ensure_radio().unwrap());
            assert!(core.radio.lock().unwrap().attempted.is_none());
        }
        {
            let mut q = core.queue.lock().unwrap();
            q.repeat = Repeat::Off;
            q.sprinkled = Some("sparse".into());
        }
        assert!(!core.ensure_radio().unwrap());
        assert!(core.radio.lock().unwrap().attempted.is_none());
        {
            let mut q = core.queue.lock().unwrap();
            q.sprinkled = None;
            let tracks = (0..5)
                .map(|i| Song {
                    id: format!("s{i}"),
                    ..Default::default()
                })
                .collect();
            q.set(tracks, 0);
        }
        assert!(!core.ensure_radio().unwrap());
        assert!(core.radio.lock().unwrap().attempted.is_none());
        drop(core);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn slow_sprinkle_cannot_replace_a_new_album() {
        let (core, dir, started, finish, server) = fixture();
        let c = core.clone();
        let work = thread::spawn(move || {
            c.start_shuffle(
                json!([{"id":"seed","title":"Seed"}]).to_string(),
                "dense".into(),
            )
            .unwrap()
        });
        started.recv_timeout(Duration::from_secs(5)).unwrap();
        core.queue_command(
            json!({"op":"set","songs":[{"id":"album","title":"Album"}]}).to_string(),
        )
        .unwrap();
        finish.send(()).unwrap();
        let result: Value = serde_json::from_str(&work.join().unwrap()).unwrap();
        assert_eq!(result["applied"], false);
        server.join().unwrap();
        assert_eq!(core.queue.lock().unwrap().current().unwrap().id, "album");
        drop(core);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn weave_order_survives_native_queue_preparation() {
        let dir = std::env::temp_dir().join(format!("zay-weave-plan-{}", rand::random::<u64>()));
        let core =
            NativeCore::new("http://127.0.0.1:9".into(), dir.to_string_lossy().into()).unwrap();
        let mine: Vec<_> = (0..30)
            .map(|i| json!({"id":format!("mine{i}"),"title":format!("Mine {i}")}))
            .collect();
        let fresh: Vec<_> = (0..6)
            .map(|i| json!({"id":format!("fresh{i}"),"title":format!("Fresh {i}")}))
            .collect();
        let result: Value = serde_json::from_str(
            &core
                .queue_command(
                    json!({"op":"weave","songs":mine,"fresh":fresh,"dense":true}).to_string(),
                )
                .unwrap(),
        )
        .unwrap();
        let woven = result["state"]["queue"].as_array().unwrap();
        for (i, song) in woven.iter().enumerate() {
            let snapshot: Value =
                serde_json::from_str(&core.queue_command("{}".into()).unwrap()).unwrap();
            assert_eq!(snapshot["current"]["id"], song["id"]);
            if i + 1 < woven.len() {
                core.queue_command("{\"op\":\"next\"}".into()).unwrap();
            }
        }
        assert!(!core.ensure_radio().unwrap());
        drop(core);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn disabling_then_reenabling_still_discards_the_old_request() {
        let (core, dir, started, finish, server) = fixture();
        let c = core.clone();
        let work = thread::spawn(move || c.ensure_radio().unwrap());
        started.recv_timeout(Duration::from_secs(5)).unwrap();
        core.set_autoplay(false).unwrap();
        core.set_autoplay(true).unwrap();
        finish.send(()).unwrap();
        assert!(!work.join().unwrap());
        server.join().unwrap();
        assert_eq!(core.queue.lock().unwrap().queue.len(), 1);
        drop(core);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn failed_sprinkler_preserves_a_playable_plain_shuffle() {
        let dir =
            std::env::temp_dir().join(format!("zay-shuffle-fallback-{}", rand::random::<u64>()));
        let core =
            NativeCore::new("http://127.0.0.1:9".into(), dir.to_string_lossy().into()).unwrap();
        let result: Value = serde_json::from_str(
            &core
                .start_shuffle(
                    json!([{"id":"a","title":"A"},{"id":"b","title":"B"}]).to_string(),
                    "dense".into(),
                )
                .unwrap(),
        )
        .unwrap();
        assert_eq!(result["applied"], true);
        assert!(result["warning"].as_str().unwrap().contains("shuffled"));
        let queue = core.queue.lock().unwrap();
        assert!(queue.shuffle);
        assert!(queue.sprinkled.is_none());
        assert!(queue.current().is_some());
        assert_eq!(queue.queue.len(), 2);
        drop(queue);
        drop(core);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
