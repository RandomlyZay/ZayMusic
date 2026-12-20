mod art;
mod artist;
mod observer;
mod opus;
pub use observer::CoreObserver;
pub use opus::OpusAudio;
pub mod catalog;
pub mod downloads;
mod history;
mod library;
mod management;
pub mod model;
mod playback;
pub mod playback_tail;
pub mod playlists;
pub mod queue;
pub mod radio;
mod report;
pub mod search;
mod sync;
use model::Song;
use queue::Queue;
use rand::seq::SliceRandom;
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use std::{
    collections::VecDeque,
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, Condvar, Mutex,
    },
};
uniffi::setup_scaffolding!();
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum CoreError {
    #[error("{message}")]
    Failure { message: String },
}
type Result<T> = std::result::Result<T, CoreError>;
fn err(message: &str) -> CoreError {
    CoreError::Failure {
        message: message.into(),
    }
}
fn apply_track_order(songs: &mut [Value], tracks: &Value) {
    for song in songs {
        if song["track"].as_u64().unwrap_or(0) == 0 {
            if let Some(number) = song["id"]
                .as_str()
                .and_then(|id| tracks[id].as_u64())
                .filter(|n| *n > 0)
            {
                song["track"] = json!(number);
            }
        }
    }
}

#[derive(uniffi::Object)]
pub struct NativeCore {
    queue: Mutex<Queue>,
    prepared: Mutex<Vec<queue::Advance>>,
    observer: Mutex<Option<Arc<dyn CoreObserver>>>,
    download_event_at: Mutex<Option<std::time::Instant>>,
    queue_revision: AtomicU64,
    generation: AtomicU64,
    playback_epoch: AtomicU64,
    playback_request: AtomicU64,
    listening: Mutex<history::Listening>,
    radio_epoch: AtomicU64,
    autoplay: AtomicBool,
    user_volume: AtomicU64,
    oauth_flow: Mutex<Option<management::OAuthFlow>>,
    oauth_error: Mutex<String>,
    resume_position: Mutex<Value>,
    radio: Mutex<radio::RadioState>,
    radio_done: Condvar,
    db: Mutex<Connection>,
    artist_requests: Mutex<std::collections::HashMap<String, Arc<()>>>,
    download_commit: Mutex<()>,
    playlist_mutations: Mutex<()>,
    sync_labels: bool,
    art_misses: Mutex<std::collections::HashSet<String>>,
    requests: Mutex<VecDeque<Value>>,
    server_job_failures: AtomicU64,
    base: url::Url,
    http: reqwest::blocking::Client,
    root: PathBuf,
}
#[uniffi::export]
impl NativeCore {
    #[uniffi::constructor]
    pub fn new(server: String, directory: String) -> Result<Arc<Self>> {
        Self::open(server, directory, cfg!(target_os = "ios"))
    }
}

impl NativeCore {
    /// The desktop uses the same serialized label writes and seven-day removal
    /// policy as the phone. Other OpenSubsonic callers can still use new().
    pub fn with_labels(server: String, directory: String) -> Result<Arc<Self>> {
        Self::open(server, directory, true)
    }

    fn open(server: String, directory: String, sync_labels: bool) -> Result<Arc<Self>> {
        let base = url::Url::parse(&server).map_err(|_| err("Invalid server URL"))?;
        if !["http", "https"].contains(&base.scheme())
            || base.host_str().is_none()
            || !base.username().is_empty()
            || base.password().is_some()
        {
            return Err(err("Use an HTTP(S) server URL without credentials"));
        }
        let root = PathBuf::from(directory);
        std::fs::create_dir_all(root.join("audio"))
            .map_err(|_| err("Cannot create data directory"))?;
        let db = Connection::open(root.join("catalog.sqlite"))
            .map_err(|_| err("Cannot open catalog"))?;
        db.execute_batch("PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS kv(key TEXT PRIMARY KEY, value TEXT NOT NULL); CREATE TABLE IF NOT EXISTS downloads(id TEXT PRIMARY KEY, state TEXT NOT NULL, path TEXT NOT NULL, meta TEXT NOT NULL, bytes INTEGER NOT NULL DEFAULT 0, error TEXT);").map_err(|_| err("Cannot migrate catalog"))?;
        db.execute_batch("CREATE TABLE IF NOT EXISTS recent_songs(id TEXT PRIMARY KEY, played_at INTEGER NOT NULL, song TEXT NOT NULL);").map_err(|_| err("Cannot migrate listening history"))?;
        downloads::migrate(&db)?;
        downloads::clean_partial_files(&root)?;
        let mut queue: Queue = db
            .query_row("SELECT value FROM kv WHERE key='queue'", [], |r| {
                r.get::<_, String>(0)
            })
            .ok()
            .and_then(|v| serde_json::from_str(&v).ok())
            .unwrap_or_default();
        if let Ok(text) = db.query_row("SELECT value FROM kv WHERE key='queueCursor'", [], |row| {
            row.get::<_, String>(0)
        }) {
            if let Ok((position, id)) = serde_json::from_str::<(usize, String)>(&text) {
                queue.restore_cursor(position, &id);
            }
        }
        let resume_position = db
            .query_row(
                "SELECT value FROM kv WHERE key='playbackPosition'",
                [],
                |r| r.get::<_, String>(0),
            )
            .ok()
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .unwrap_or(Value::Null);
        let autoplay = db
            .query_row("SELECT value FROM kv WHERE key='autoplay'", [], |r| {
                r.get::<_, String>(0)
            })
            .ok()
            .and_then(|s| serde_json::from_str::<bool>(&s).ok())
            .unwrap_or(true);
        let volume = db
            .query_row("SELECT value FROM kv WHERE key='volume'", [], |r| {
                r.get::<_, String>(0)
            })
            .ok()
            .and_then(|s| s.parse::<f64>().ok())
            .filter(|v| v.is_finite())
            .unwrap_or(1.)
            .clamp(0., 1.);
        let http = reqwest::blocking::Client::builder()
            .connect_timeout(std::time::Duration::from_secs(5))
            .timeout(std::time::Duration::from_secs(60))
            .build()
            .map_err(|_| err("Cannot initialize network"))?;
        Ok(Arc::new(Self {
            queue: Mutex::new(queue),
            prepared: Mutex::new(Vec::new()),
            observer: Mutex::new(None),
            download_event_at: Mutex::new(None),
            queue_revision: AtomicU64::new(0),
            generation: AtomicU64::new(0),
            playback_epoch: AtomicU64::new(0),
            playback_request: AtomicU64::new(0),
            listening: Mutex::new(history::Listening::default()),
            radio_epoch: AtomicU64::new(0),
            autoplay: AtomicBool::new(autoplay),
            user_volume: AtomicU64::new(volume.to_bits()),
            oauth_flow: Mutex::new(None),
            oauth_error: Mutex::new(String::new()),
            resume_position: Mutex::new(resume_position),
            radio: Mutex::new(radio::RadioState::default()),
            radio_done: Condvar::new(),
            db: Mutex::new(db),
            artist_requests: Mutex::new(Default::default()),
            download_commit: Mutex::new(()),
            playlist_mutations: Mutex::new(()),
            sync_labels,
            art_misses: Mutex::new(Default::default()),
            requests: Mutex::new(VecDeque::new()),
            server_job_failures: AtomicU64::new(0),
            base,
            http,
            root,
        }))
    }
}

#[uniffi::export]
impl NativeCore {
    /// JSON is the stable FFI envelope; no credentials or raw network errors cross it.
    pub fn queue_command(&self, command: String) -> Result<String> {
        let v: Value = serde_json::from_str(&command).map_err(|_| err("Invalid queue command"))?;
        self.apply_queue_command(v, None)
    }
}

impl NativeCore {
    /// Every full save replaces the linear cursor atomically, including radio
    /// edits made outside queue_command. A new track also resets its position.
    fn persist_native_queue(&self, queue: &Queue, reset: bool) -> Result<()> {
        let encoded = serde_json::to_string(queue).map_err(|_| err("Cannot serialize queue"))?;
        let sql = if reset {
            "INSERT OR REPLACE INTO kv VALUES('queue',?1),('queueCursor','null'),('playbackPosition','null')"
        } else {
            "INSERT OR REPLACE INTO kv VALUES('queue',?1),('queueCursor','null')"
        };
        self.db
            .lock()
            .map_err(|_| err("Catalog unavailable"))?
            .execute(sql, [encoded])
            .map_err(|_| err("Cannot save queue"))?;
        Ok(())
    }

    fn apply_queue_command(&self, mut v: Value, request: Option<u64>) -> Result<String> {
        let rows = v.get_mut("songs").map(Value::take).unwrap_or_default();
        let index = |key: &str| v[key].as_u64().unwrap_or(0) as usize;
        let mut playing = true;
        let restart = v["op"] == "previous" && v["position"].as_f64().unwrap_or(0.) > 3.;
        // A tap sets exactly the same durable queue. The player only needs
        // this song and the modes until it asks to prime upcoming items.
        let library_shuffle = v["op"] == "artistLibraryShuffle";
        let artist_start = library_shuffle || v["op"] == "artistRadio";
        let song_radio = v["op"] == "songRadio";
        let explicit = artist_start || song_radio;
        let tap = v["op"] == "tap" || explicit;
        let op = if tap {
            "set"
        } else {
            v["op"].as_str().unwrap_or("snapshot")
        };
        // Convert a long list before taking the player lock. This keeps a
        // later tap, Pause or Next responsive during large selections.
        let selected = index("index");
        let mut selected = rows
            .as_array()
            .map(|rows| {
                rows.iter()
                    .take(selected)
                    .filter(|s| s["browseKind"].as_str().is_none_or(|kind| kind == "songs"))
                    .count()
            })
            .unwrap_or(selected);
        let mut artist_playback = None;
        let mut song_station = None;
        let songs = match op {
            "set" if song_radio => {
                let (song, context) = radio::song_selection(&v["context"], rows)?;
                song_station = Some(context);
                vec![song]
            }
            "set" if artist_start => {
                let Some(selection) =
                    self.artist_selection(&v["context"], rows, library_shuffle)?
                else {
                    self.check_playback_request(request)?;
                    return Ok(json!({"emptyLibrary": true}).to_string());
                };
                selected = selection.first;
                artist_playback = Some(selection.playback);
                selection.songs
            }
            "playNext" | "playLast" if queue::shuffles_by_default(&v["context"]) => {
                // Labels and Liked Songs play shuffled, so queueing one does too.
                let mut songs = search::playable(rows)?;
                songs.shuffle(&mut rand::rng());
                songs
            }
            "set" | "playNext" | "playLast" | "shuffleIn" | "append" | "weave" | "radio" => {
                search::playable(rows)?
            }
            _ => vec![],
        };
        if tap && (songs.is_empty() || songs.iter().any(|song| song.id.is_empty())) {
            return Err(err("Choose a song"));
        }
        let mut q = self.queue.lock().map_err(|_| err("Queue unavailable"))?;
        self.check_playback_request(request)?;
        let before = if op == "next" {
            q.linear_position()
        } else {
            None
        };
        let previous_id = q.current().map(|s| s.id.clone());
        let mut prepared = self
            .prepared
            .lock()
            .map_err(|_| err("Playback plan unavailable"))?;
        // A gapless decoder may have already queued a URI when a different
        // song or queue is selected. Validate both parts under the queue lock.
        if op == "next" {
            if let Some(epoch) = v["expectedPlaybackEpoch"].as_u64() {
                if self.playback_epoch.load(Ordering::SeqCst) != epoch
                    || q.upcoming(&mut prepared).first().map(|s| s.id.as_str())
                        != v["expectedNextId"].as_str()
                {
                    return Err(err("Playback selection changed"));
                }
            }
        }
        if ["set", "weave"].contains(&op) {
            self.generation.fetch_add(1, Ordering::SeqCst);
        }
        if op != "snapshot" && op != "next" {
            prepared.clear();
        }
        match op {
            "set" => {
                let context = if song_radio {
                    song_station
                } else {
                    queue::play_context(v["context"].clone())?
                };
                if explicit {
                    q.shuffle = library_shuffle;
                    q.repeat = queue::Repeat::Off;
                } else if v["shuffleMode"] == "off"
                    || (tap
                        && (v["fromSearch"] == true
                            || matches!(
                                v["context"]["kind"].as_str(),
                                Some("albums" | "newAlbums")
                            )))
                {
                    q.shuffle = false;
                }
                if let Some(context) = context.as_ref().filter(|_| !song_radio) {
                    self.record_context(context.to_string())?;
                }
                // Search replaces the previous listening context, never explicit requests.
                let queued = if !explicit && v["fromSearch"] == true {
                    q.repeat = queue::Repeat::Off;
                    std::mem::take(&mut q.secondary_queue)
                } else {
                    vec![]
                };
                q.set(songs, selected);
                q.secondary_queue = queued;
                q.context = context;
                q.artist_playback = artist_playback;
            }
            "next" => {
                if prepared.is_empty() {
                    playing = q.advance();
                } else {
                    q.apply_advance(prepared.remove(0));
                }
            }
            "previous" => {
                if !restart {
                    q.previous();
                } else {
                    *self
                        .resume_position
                        .lock()
                        .map_err(|_| err("Playback unavailable"))? = Value::Null;
                }
            }
            "shuffle" => q.toggle_shuffle(),
            "repeat" => {
                q.repeat = match q.repeat {
                    queue::Repeat::Off => queue::Repeat::All,
                    queue::Repeat::All => queue::Repeat::One,
                    queue::Repeat::One => queue::Repeat::Off,
                }
            }
            "playNext" => q.priority(songs, false),
            "playLast" => q.priority(songs, true),
            "shuffleIn" => q.shuffle_in(songs),
            "append" => q.append(songs),
            "jumpSecondary" => q.jump_secondary(index("index")),
            "jump" => q.jump(index("index")),
            "remove" => q.remove(index("index")),
            "move" => q.move_song(index("from"), index("to")),
            "clearSecondary" => q.secondary_queue.clear(),
            "clearMain" => {
                q.clear_main();
                self.radio_epoch.fetch_add(1, Ordering::SeqCst);
            }
            "moveItem" => q.move_item(
                queue::lane(&v["fromLane"])?,
                queue::position(&v["from"])?,
                queue::lane(&v["toLane"])?,
                queue::position(&v["to"])?,
            )?,
            "restore" => q.restore(
                serde_json::from_value(v["song"].clone()).map_err(|_| err("Invalid queue song"))?,
                queue::lane(&v["lane"])?,
                queue::position(&v["to"])?,
            )?,
            "updateMetadata" => {
                let id = v["id"].as_str().unwrap_or("");
                let update = |song: &mut Song| {
                    if song.id == id {
                        let mut value = json!(*song);
                        if let Some(patch) = v["edits"].as_object() {
                            for (key, item) in patch {
                                if [
                                    "title", "artist", "album", "track", "year", "genre", "starred",
                                ]
                                .contains(&key.as_str())
                                {
                                    value[key] = item.clone();
                                }
                            }
                        }
                        if let Ok(replacement) = serde_json::from_value(value) {
                            *song = replacement;
                        }
                    }
                };
                q.queue.iter_mut().for_each(&update);
                q.secondary_queue.iter_mut().for_each(&update);
                q.history.iter_mut().for_each(&update);
                if let Some(song) = q.active_song.as_mut() {
                    update(song);
                }
            }
            "moveUpcoming" => {
                let from = index("from");
                let direction = v["direction"].as_i64().unwrap_or(0).clamp(-1, 1) as isize;
                if q.shuffle {
                    if let Some(pos) = q.shuffle_order.iter().position(|i| *i == from) {
                        let target = pos as isize + direction;
                        if pos as isize > q.shuffle_pos
                            && target > q.shuffle_pos
                            && target >= 0
                            && (target as usize) < q.shuffle_order.len()
                        {
                            q.shuffle_order.swap(pos, target as usize);
                        }
                    }
                } else {
                    let target = from as isize + direction;
                    if from as isize > q.index && target > q.index && target >= 0 {
                        q.move_song(from, target as usize);
                    }
                }
            }
            "removeSecondary" => {
                let i = index("index");
                if i < q.secondary_queue.len() {
                    q.secondary_queue.remove(i);
                }
            }
            "moveSecondary" => {
                let f = index("from");
                let t = index("to");
                if f < q.secondary_queue.len() && t < q.secondary_queue.len() {
                    let s = q.secondary_queue.remove(f);
                    q.secondary_queue.insert(t, s);
                }
            }
            "weave" => {
                let fresh: Vec<Song> = serde_json::from_value(v["fresh"].clone())
                    .map_err(|_| err("Invalid recommendations"))?;
                let dense = v["dense"].as_bool().unwrap_or(false);
                q.set_woven(songs, fresh, dense);
            }
            "radio" => {
                let mut fresh = model::fresh_radio(&q.queue, songs);
                fresh.iter_mut().for_each(|song| song.via_radio = true);
                q.append(fresh);
            }
            "snapshot" => {}
            _ => return Err(err("Unknown queue command")),
        }
        if op != "snapshot" {
            self.queue_revision.fetch_add(1, Ordering::SeqCst);
            let changed_song = previous_id.as_deref() != q.current().map(|s| s.id.as_str());
            let new_epoch = (["set", "next", "previous", "jump", "jumpSecondary", "weave"]
                .contains(&op)
                && !restart)
                || changed_song;
            if new_epoch {
                self.playback_epoch.fetch_add(1, Ordering::SeqCst);
            }
            // Older clocks are stale even when turning the current song into
            // a station. Keep the saved position of that one recording.
            let reset = new_epoch && (!song_radio || changed_song);
            if reset {
                *self
                    .resume_position
                    .lock()
                    .map_err(|_| err("Playback unavailable"))? = Value::Null;
            }
            if restart || (op == "next" && (!playing || q.repeat == queue::Repeat::One)) {
                // Restarting or stopping at the end doesn't move the queue.
                self.setting("playbackPosition".into(), Some("null".into()))?;
            } else if let Some(position) = before
                .map(|pos| pos + 1)
                .filter(|pos| q.linear_position() == Some(*pos))
            {
                // The original queue already contains the entire remaining
                // sequence. Save just the position and verify its ID on launch.
                let cursor = json!([position, q.current().map(|song| &song.id)]).to_string();
                self.db.lock().map_err(|_| err("Catalog unavailable"))?
                    .execute("INSERT OR REPLACE INTO kv VALUES('queueCursor',?1),('playbackPosition','null')", [cursor])
                    .map_err(|_| err("Cannot save queue position"))?;
            } else {
                self.persist_native_queue(&q, reset)?;
            }
        }
        let upcoming = if tap {
            vec![]
        } else {
            q.upcoming(&mut prepared)
        };
        let radio = self.radio.lock().map_err(|_| err("Radio unavailable"))?;
        let resume = self
            .resume_position
            .lock()
            .map_err(|_| err("Playback unavailable"))?
            .clone();
        let resume_position = if q.current().is_some_and(|song| resume["id"] == song.id) {
            resume["position"].as_f64().unwrap_or(0.)
        } else {
            0.
        };
        let generation = self.generation.load(Ordering::SeqCst);
        let current_radio = radio.generation == generation;
        let mut result = json!({
            "context":q.context, "restart":restart, "resumePosition":resume_position,
            "canGoPrevious":!q.history.is_empty() || (!q.shuffle && q.index > 0),
            "playbackEpoch":self.playback_epoch.load(Ordering::SeqCst),
            "current":q.current(), "upcoming":upcoming, "volume":self.volume(),
            "gain":q.current().map(Song::gain).unwrap_or(1.0)*self.volume(),
            "continue":playing, "generation":generation,
            "autoplay":self.autoplay.load(Ordering::SeqCst),
            "radioLoading":radio.running && current_radio,
            "radioError":if current_radio { &radio.error } else { "" }
        });
        if let Some(mode) = &q.artist_playback {
            result["context"]["artistMode"] = json!(match mode {
                queue::ArtistPlayback::Radio { .. } => "radio",
                queue::ArtistPlayback::LibraryShuffle => "libraryShuffle",
            });
        }
        result["state"] = if tap || v["view"] == "playback" {
            json!({"shuffle":q.shuffle, "repeat":q.repeat})
        } else {
            serde_json::to_value(&*q).map_err(|_| err("Cannot serialize queue"))?
        };
        let result = result.to_string();
        drop(radio);
        drop(prepared);
        drop(q);
        if op != "snapshot" {
            self.notify("queue");
        }
        Ok(result)
    }
}

#[uniffi::export]
impl NativeCore {
    pub fn api(
        &self,
        service: String,
        endpoint: String,
        method: String,
        parameters: String,
    ) -> Result<String> {
        if !matches!(method.as_str(), "GET" | "POST" | "DELETE") {
            return Err(err("Invalid method"));
        }
        let mut url = self.endpoint(&service, &endpoint)?;
        let p: Value = serde_json::from_str(&parameters).map_err(|_| err("Invalid parameters"))?;
        let mut req;
        let display_path;
        if service == "rest" || method == "GET" {
            if let Some(obj) = p.as_object() {
                for (k, v) in obj {
                    let values = if let Some(a) = v.as_array() {
                        a.clone()
                    } else {
                        vec![v.clone()]
                    };
                    for value in values {
                        url.query_pairs_mut().append_pair(
                            k,
                            &value
                                .as_str()
                                .map(str::to_owned)
                                .unwrap_or_else(|| value.to_string()),
                        );
                    }
                }
            }
            let query = url.query().map(str::to_owned);
            req = match method.as_str() {
                "POST" if service == "rest" => {
                    let form = query.clone().unwrap_or_default();
                    url.set_query(None);
                    let origin = url.origin().ascii_serialization();
                    self.http
                        .post(url.clone())
                        .header(reqwest::header::ORIGIN, origin)
                        .header(
                            reqwest::header::CONTENT_TYPE,
                            "application/x-www-form-urlencoded",
                        )
                        .body(form)
                }
                "POST" => self.http.post(url.clone()),
                "DELETE" => self.http.delete(url.clone()),
                _ => self.http.get(url.clone()),
            };
            display_path = match query {
                Some(query) if !query.is_empty() => format!("{}?{query}", url.path()),
                _ => url.path().to_owned(),
            };
        } else {
            req = match method.as_str() {
                "POST" => self.http.post(url.clone()).json(&p),
                "DELETE" => self.http.delete(url.clone()).json(&p),
                _ => self.http.get(url.clone()),
            };
            display_path = url.path().to_owned();
        }
        if method != "GET" {
            req = req.header(
                reqwest::header::ORIGIN,
                self.base.origin().ascii_serialization(),
            );
        }
        let started = std::time::Instant::now();
        let res = req.send().map_err(|_| {
            self.record_request(
                &method,
                display_path.clone(),
                None,
                started,
                Some("Server unreachable".into()),
            );
            err("Server unreachable")
        })?;
        let status_code = res.status().as_u16();
        if !res.status().is_success() {
            let body = res.json::<Value>().unwrap_or(Value::Null);
            let detail = body["detail"]
                .as_str()
                .or(body["message"].as_str())
                .map(playback::sanitize_error)
                .unwrap_or_default();
            let message = if detail.is_empty() {
                format!("Server returned HTTP {status_code}")
            } else {
                format!("{detail} (HTTP {status_code})")
            };
            self.record_request(
                &method,
                display_path.clone(),
                Some(status_code),
                started,
                Some(message.clone()),
            );
            return Err(err(&message));
        }
        self.record_request(&method, display_path, Some(status_code), started, None);
        let mut body: Value = res.json().map_err(|_| err("Invalid server response"))?;
        if service == "rest" {
            body = body["subsonic-response"].clone();
            if body["status"] != "ok" {
                return Err(err("Library request failed"));
            }
        }
        if service == "rest" && endpoint == "getAlbum" {
            if let Some(songs) = body["album"]["song"].as_array_mut() {
                if songs.iter().any(|s| s["track"].as_u64().unwrap_or(0) == 0) {
                    let id = p["id"].as_str().unwrap_or("");
                    if let Ok(order) = self.api(
                        "fetch".into(),
                        format!(
                            "library/albums/{}/order",
                            url::form_urlencoded::byte_serialize(id.as_bytes()).collect::<String>()
                        ),
                        "GET".into(),
                        "{}".into(),
                    ) {
                        if let Ok(order) = serde_json::from_str::<Value>(&order) {
                            apply_track_order(songs, &order["tracks"]);
                        }
                    }
                }
                songs.sort_by_key(|s| {
                    (
                        s["discNumber"].as_u64().filter(|n| *n > 0).unwrap_or(1),
                        s["track"].as_u64().filter(|n| *n > 0).unwrap_or(u64::MAX),
                    )
                });
            }
        }
        if service == "rest"
            && matches!(
                endpoint.as_str(),
                "getStarred2" | "getAlbum" | "getSongsByGenre" | "getRandomSongs"
            )
        {
            let removed = self.removed_ids()?;
            for key in ["starred2", "album", "songList", "randomSongs"] {
                if let Some(rows) = body
                    .get_mut(key)
                    .and_then(|v| v.get_mut("song"))
                    .and_then(Value::as_array_mut)
                {
                    rows.retain(|song| !removed.contains(song["id"].as_str().unwrap_or("")));
                }
            }
        }
        Ok(body.to_string())
    }
    pub fn media_url(&self, song_json: String, download: bool) -> Result<String> {
        let mut s: Song = serde_json::from_str(&song_json).map_err(|_| err("Invalid song"))?;
        if !download {
            // A search or radio result may already be on this phone. Keep its
            // queue identity and use the original preview URL on forced retry.
            if let Some(video) = s.id.strip_prefix("yt:") {
                let cached = self.setting(format!("library.video.{video}"), None)?;
                if let Ok(saved) = serde_json::from_str::<Song>(&cached) {
                    if !saved.id.is_empty() && !self.removed_ids()?.contains(&saved.id) {
                        s = saved;
                    }
                }
            }
            let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
            if let Ok((saved, state)) = db.query_row(
                "SELECT path,state FROM downloads WHERE id=?1",
                [&s.id],
                |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
            ) {
                let path = self.root.join(&saved);
                // During a quality upgrade the old copy is still playable until
                // the new ticket commits, even after a failed or cancelled transfer.
                let playable =
                    state == "ready" || downloads::retained_bytes(&self.root, &saved).is_some();
                if playable && path.is_file() && !downloads::legacy_audio(&path.to_string_lossy()) {
                    return url::Url::from_file_path(path)
                        .map(String::from)
                        .map_err(|_| err("Invalid offline path"));
                }
            }
        }
        if downloads::needs_iphone_mp4(&s) {
            let id: String = url::form_urlencoded::byte_serialize(s.id.as_bytes()).collect();
            return self
                .endpoint("fetch", &format!("audio/{id}/original.mp4"))
                .map(String::from);
        }
        if let Some(preview) = s.preview_url {
            return self
                .base
                .join(&preview)
                .map(String::from)
                .map_err(|_| err("Invalid preview URL"));
        }
        let mut url = self.endpoint("rest", if download { "download" } else { "stream" })?;
        url.query_pairs_mut().append_pair("id", &s.id);
        if cfg!(target_os = "ios") && !download {
            url.query_pairs_mut().append_pair("format", "raw");
        }
        Ok(url.to_string())
    }
    pub fn setting(&self, key: String, value: Option<String>) -> Result<String> {
        let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        if let Some(value) = value {
            db.execute(
                "INSERT OR REPLACE INTO kv VALUES(?1,?2)",
                params![key, value],
            )
            .map_err(|_| err("Cannot save setting"))?;
        }
        Ok(db
            .query_row("SELECT value FROM kv WHERE key=?1", [key], |r| r.get(0))
            .unwrap_or("null".into()))
    }
}
impl NativeCore {
    fn endpoint(&self, service: &str, endpoint: &str) -> Result<url::Url> {
        if !["rest", "fetch"].contains(&service)
            || endpoint.split('/').any(|s| s == "..")
            || endpoint.contains(['?', '#', ':'])
            || endpoint.starts_with('/')
        {
            return Err(err("Invalid API endpoint"));
        }
        self.base
            .join(&format!(
                "/{}/{}",
                if service == "rest" {
                    "rest"
                } else {
                    "api/fetch"
                },
                endpoint
            ))
            .map_err(|_| err("Invalid API URL"))
    }
}
fn safe_id(id: &str) -> String {
    id.as_bytes().iter().map(|b| format!("{b:02x}")).collect()
}
