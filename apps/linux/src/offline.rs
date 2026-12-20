//! Background library audio downloads. Complete, validated library snapshots
//! decide what should be saved; the shared core owns transport tickets, atomic
//! file commits and catalog rows. This module only schedules bounded work and
//! reports progress, so the UI never waits on the network or catalog locks.
use crate::Msg;
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, Ordering},
        mpsc, Arc, Mutex,
    },
    thread,
    time::{Duration, Instant},
};
use zay_core::NativeCore;

const CONCURRENCY: usize = 2;
const RESERVE_BYTES: u64 = 1_000_000_000;
const LOW_SPACE_BYTES: u64 = RESERVE_BYTES / 2;
const RETRY_DELAYS: [Duration; 4] = [
    Duration::from_secs(2),
    Duration::from_secs(5),
    Duration::from_secs(15),
    Duration::from_secs(60),
];
const MAX_ATTEMPTS: usize = RETRY_DELAYS.len() + 1;
const NOTICE_INTERVAL: Duration = Duration::from_secs(1);
const PAUSE_KEY: &str = "downloads.paused";

#[derive(Clone, Debug, Default, PartialEq)]
pub(super) struct Progress {
    pub(super) total: usize,
    pub(super) ready: usize,
    pub(super) paused: bool,
    pub(super) status: String,
}

enum Event {
    Update(Arc<Value>, bool),
    Disconnected,
    Pause(bool),
    Retry,
    Done(String),
    Stop,
}

struct Job {
    id: String,
    transfer: zay_core::downloads::PendingDownload,
}

/// Non-blocking control surface for the download worker.
pub(super) struct Offline {
    events: mpsc::Sender<Event>,
}

impl Offline {
    pub(super) fn new(core: Arc<NativeCore>, data_dir: PathBuf, tx: relm4::Sender<Msg>) -> Self {
        let (events, receiver) = mpsc::channel();
        let sender = events.clone();
        thread::Builder::new()
            .name("zaymusic-offline".into())
            .spawn(move || run(core, data_dir, tx, sender, receiver))
            .expect("start offline download worker");
        Self { events }
    }

    /// Accept only a complete snapshot from the library coordinator. Nothing
    /// touches disk or the catalog on the calling (UI) thread.
    pub(super) fn update(&self, snapshot: Arc<Value>) {
        let _ = self.events.send(Event::Update(snapshot, true));
    }

    pub(super) fn restore(&self, snapshot: Arc<Value>) {
        let _ = self.events.send(Event::Update(snapshot, false));
    }
    pub(super) fn disconnected(&self) {
        let _ = self.events.send(Event::Disconnected);
    }
    pub(super) fn pause(&self, paused: bool) {
        let _ = self.events.send(Event::Pause(paused));
    }

    /// Reset the retry budget and try failed or interrupted songs again now.
    pub(super) fn retry(&self) {
        let _ = self.events.send(Event::Retry);
    }
}

impl Drop for Offline {
    fn drop(&mut self) {
        let _ = self.events.send(Event::Stop);
    }
}

fn run(
    core: Arc<NativeCore>,
    data_dir: PathBuf,
    tx: relm4::Sender<Msg>,
    sender: mpsc::Sender<Event>,
    receiver: mpsc::Receiver<Event>,
) {
    // Interrupted tickets from a prior process become retryable failures; ready
    // files that are still on disk stay ready and playable offline.
    let _ = core.recover_downloads("[]".into());
    let paused = core
        .setting(PAUSE_KEY.into(), None)
        .map(|text| parse_stored_pause(&text))
        .unwrap_or(false);
    let paused_flag = Arc::new(AtomicBool::new(paused));

    let (job_tx, job_rx) = mpsc::channel::<Job>();
    let job_rx = Arc::new(Mutex::new(job_rx));
    for index in 0..CONCURRENCY {
        let core = core.clone();
        let events = sender.clone();
        let jobs = job_rx.clone();
        let paused_flag = paused_flag.clone();
        thread::Builder::new()
            .name(format!("zaymusic-download-{index}"))
            .spawn(move || loop {
                let job = {
                    let guard = match jobs.lock() {
                        Ok(guard) => guard,
                        Err(poisoned) => poisoned.into_inner(),
                    };
                    match guard.recv() {
                        Ok(job) => job,
                        Err(_) => break,
                    }
                };
                let _ = core.run_download(job.transfer, &paused_flag);
                let _ = events.send(Event::Done(job.id));
            })
            .expect("start offline download thread");
    }
    drop(sender);

    let last_notice = Instant::now()
        .checked_sub(NOTICE_INTERVAL)
        .unwrap_or_else(Instant::now);
    let mut engine = Engine {
        core,
        data_dir,
        tx,
        events: receiver,
        job_tx,
        snapshot: None,
        paused,
        paused_flag,
        retries: RetryTracker::default(),
        in_flight: HashSet::new(),
        last_progress: None,
        last_notice,
        notice_pending: true,
        retry_now: false,
        online: false,
    };
    engine.reconcile(Instant::now());

    loop {
        let timeout = engine.next_timeout();
        let event = match timeout {
            Some(Duration::ZERO) => match engine.events.try_recv() {
                Ok(event) => Some(event),
                Err(mpsc::TryRecvError::Empty) => None,
                Err(mpsc::TryRecvError::Disconnected) => break,
            },
            Some(duration) => match engine.events.recv_timeout(duration) {
                Ok(event) => Some(event),
                Err(mpsc::RecvTimeoutError::Timeout) => None,
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
            },
            None => match engine.events.recv() {
                Ok(event) => Some(event),
                Err(_) => break,
            },
        };
        let mut stopping = false;
        if let Some(event) = event {
            if !engine.handle(event) {
                break;
            }
            // Coalesce bursts (for example two transfers finishing together or
            // a pause arriving behind a snapshot) before touching the catalog.
            while let Ok(next) = engine.events.try_recv() {
                if !engine.handle(next) {
                    stopping = true;
                    break;
                }
            }
        }
        if stopping {
            break;
        }
        engine.reconcile(Instant::now());
    }
}

struct Engine {
    core: Arc<NativeCore>,
    data_dir: PathBuf,
    tx: relm4::Sender<Msg>,
    events: mpsc::Receiver<Event>,
    job_tx: mpsc::Sender<Job>,
    snapshot: Option<Snapshot>,
    paused: bool,
    paused_flag: Arc<AtomicBool>,
    retries: RetryTracker,
    in_flight: HashSet<String>,
    last_progress: Option<Progress>,
    last_notice: Instant,
    notice_pending: bool,
    retry_now: bool,
    online: bool,
}

impl Engine {
    fn handle(&mut self, event: Event) -> bool {
        match event {
            Event::Disconnected => {
                self.online = false;
                true
            }
            Event::Update(value, online) => {
                if let Some(snapshot) = parse_snapshot(&value) {
                    self.online = online;
                    self.request_notice();
                    if self
                        .snapshot
                        .as_ref()
                        .is_none_or(|current| current.revision != snapshot.revision)
                    {
                        self.snapshot = Some(snapshot);
                    }
                }
                true
            }
            Event::Pause(paused) => {
                if self.paused != paused {
                    self.paused = paused;
                    self.paused_flag.store(paused, Ordering::Release);
                    let _ = self.core.setting(
                        PAUSE_KEY.into(),
                        Some(if paused { "true" } else { "false" }.into()),
                    );
                    if !paused {
                        self.retries.reset();
                        self.retry_now = true;
                    }
                    self.request_notice();
                }
                true
            }
            Event::Retry => {
                self.retries.reset();
                self.retry_now = true;
                self.request_notice();
                true
            }
            Event::Done(id) => {
                self.in_flight.remove(&id);
                self.request_notice();
                true
            }
            Event::Stop => {
                self.cancel_active();
                false
            }
        }
    }

    fn next_timeout(&self) -> Option<Duration> {
        let now = Instant::now();
        let mut deadline: Option<Instant> = None;
        let mut consider = |at: Instant| {
            deadline = Some(match deadline {
                Some(current) => current.min(at),
                None => at,
            });
        };
        if self.online && !self.paused {
            if let Some(due) = self.retries.next_due(now) {
                consider(due);
            }
        }
        if self.notice_pending {
            consider(self.last_notice + NOTICE_INTERVAL);
        }
        deadline.map(|at| at.saturating_duration_since(now))
    }

    fn reconcile(&mut self, now: Instant) {
        let snapshot = self.snapshot.take();
        let mut marks = if snapshot.is_some() || self.notice_pending {
            match self.read_marks() {
                Some(marks) => marks,
                None => {
                    self.snapshot = snapshot;
                    return;
                }
            }
        } else {
            HashMap::new()
        };
        let mut batch = Batch::default();

        if let Some(snapshot) = snapshot.as_ref() {
            // Only explicit server removals and stream-only IDs retire files.
            let obsolete = if self.online {
                snapshot.obsolete_ids(&marks)
            } else {
                Vec::new()
            };
            let mut retired = false;
            for id in obsolete {
                self.retries.forget(std::iter::once(id.clone()));
                if self.core.delete_download(id.clone()).is_ok() {
                    marks.remove(&id);
                    retired = true;
                }
            }
            if retired {
                self.request_notice();
            }

            let settled: Vec<String> = snapshot
                .tracks
                .iter()
                .filter(|track| {
                    marks
                        .get(&track.id)
                        .is_some_and(|mark| mark.state == "ready")
                })
                .map(|track| track.id.clone())
                .collect();
            self.retries.forget(settled);

            if !self.retry_now {
                let failed: Vec<String> = snapshot
                    .tracks
                    .iter()
                    .filter(|track| marks.get(&track.id).is_some_and(Mark::failed))
                    .map(|track| track.id.clone())
                    .collect();
                self.retries
                    .observe_failed(failed.iter().map(String::as_str), now);
            }

            let attempted = if self.retry_now {
                HashSet::new()
            } else {
                self.retries.blocked(now)
            };
            let free = free_space(&self.data_dir);
            batch = schedule(
                &snapshot.tracks,
                &marks,
                &self.in_flight,
                &attempted,
                free,
                self.paused || !self.online,
                CONCURRENCY,
            );

            if !self.paused && !batch.songs.is_empty() {
                let available = CONCURRENCY.saturating_sub(self.in_flight.len());
                let mut dispatched = 0;
                for track in batch.songs.iter().take(available) {
                    if self.in_flight.contains(&track.id) {
                        continue;
                    }
                    self.retries.record_attempt(&track.id, now);
                    let Ok(Some(transfer)) = self.core.prepare_download(track.song.to_string())
                    else {
                        continue;
                    };
                    self.in_flight.insert(track.id.clone());
                    let job = Job {
                        id: track.id.clone(),
                        transfer,
                    };
                    if self.job_tx.send(job).is_err() {
                        let _ = self.core.cancel_download(track.id.clone());
                        self.in_flight.remove(&track.id);
                        break;
                    }
                    dispatched += 1;
                }
                if dispatched > 0 {
                    self.request_notice();
                }
                self.retry_now = false;
            } else if !snapshot.tracks.is_empty() || self.retry_now {
                self.retry_now = false;
            }
        }

        let total = snapshot
            .as_ref()
            .map_or(0, |snapshot| snapshot.tracks.len());
        let retry_due = !self.paused && self.retries.next_due(now).is_some();
        let status = if !self.online && !self.paused && batch.ready < total {
            "Waiting for connection".into()
        } else {
            progress_status(snapshot.is_some(), total, &batch, self.paused, retry_due)
        };
        self.snapshot = snapshot;
        self.emit_progress(Progress {
            total,
            ready: batch.ready,
            paused: self.paused,
            status,
        });
        self.flush_notice(now, &marks);
    }

    fn read_marks(&self) -> Option<HashMap<String, Mark>> {
        let text = self.core.download_states("[]".into()).ok()?;
        parse_marks(&text)
    }

    fn cancel_active(&self) {
        let mut ids: HashSet<String> = self.in_flight.iter().cloned().collect();
        if let Some(marks) = self.read_marks() {
            for (id, mark) in marks {
                if mark.active() {
                    ids.insert(id);
                }
            }
        }
        let mut ids: Vec<String> = ids.into_iter().collect();
        ids.sort();
        for id in ids {
            let _ = self.core.cancel_download(id);
        }
    }

    fn request_notice(&mut self) {
        self.notice_pending = true;
    }

    fn flush_notice(&mut self, now: Instant, marks: &HashMap<String, Mark>) {
        if !self.notice_pending {
            return;
        }
        if now.saturating_duration_since(self.last_notice) >= NOTICE_INTERVAL {
            let ready = marks
                .iter()
                .filter(|(_, mark)| mark.ready())
                .map(|(id, _)| id.clone())
                .collect();
            self.tx.emit(Msg::DownloadsChanged(ready));
            self.last_notice = now;
            self.notice_pending = false;
        }
    }

    fn emit_progress(&mut self, progress: Progress) {
        if self.last_progress.as_ref() != Some(&progress) {
            self.last_progress = Some(progress.clone());
            self.tx.emit(Msg::SyncProgress(progress));
        }
    }
}

fn parse_stored_pause(value: &str) -> bool {
    matches!(value.trim(), "true" | "1" | "\"true\"")
}

fn free_space(path: &Path) -> u64 {
    use relm4::gtk::gio::{self, prelude::FileExt};
    let file = gio::File::for_path(path);
    let Ok(info) = file.query_filesystem_info("filesystem::free", gio::Cancellable::NONE) else {
        return 0;
    };
    if !info.has_attribute("filesystem::free") {
        return 0;
    }
    info.attribute_uint64("filesystem::free")
}

#[derive(Clone, Debug, Default, PartialEq)]
struct Mark {
    state: String,
    retained: bool,
}

impl Mark {
    fn ready(&self) -> bool {
        self.state == "ready" || self.retained
    }

    fn active(&self) -> bool {
        matches!(self.state.as_str(), "queued" | "downloading")
    }

    fn failed(&self) -> bool {
        self.state == "failed"
    }
}

fn parse_marks(text: &str) -> Option<HashMap<String, Mark>> {
    let value: Value = serde_json::from_str(text).ok()?;
    let object = value.as_object()?;
    let mut marks = HashMap::new();
    for (id, entry) in object {
        let Some(entry) = entry.as_object() else {
            continue;
        };
        let Some(state) = entry.get("state").and_then(Value::as_str) else {
            continue;
        };
        marks.insert(
            id.clone(),
            Mark {
                state: state.to_owned(),
                retained: entry
                    .get("retained")
                    .and_then(Value::as_bool)
                    .unwrap_or(false),
            },
        );
    }
    Some(marks)
}

#[derive(Clone, Debug)]
struct Track {
    id: String,
    song: Value,
    bytes: u64,
    liked: bool,
}

#[derive(Clone, Debug)]
struct Snapshot {
    tracks: Vec<Track>,
    removed: HashSet<String>,
    stream_only: HashSet<String>,
    revision: String,
}

impl Snapshot {
    /// IDs the server explicitly removed or keeps stream-only, limited to
    /// records that actually exist. Omission from `songs` is never retirement.
    fn obsolete_ids(&self, marks: &HashMap<String, Mark>) -> Vec<String> {
        let mut ids = Vec::new();
        for id in self.removed.iter().chain(self.stream_only.iter()) {
            if marks.contains_key(id) {
                ids.push(id.clone());
            }
        }
        ids.sort();
        ids
    }
}

fn present(value: Option<&Value>) -> bool {
    match value {
        None | Some(Value::Null) => false,
        Some(Value::String(text)) => !text.is_empty(),
        Some(_) => true,
    }
}

fn parse_snapshot(value: &Value) -> Option<Snapshot> {
    let object = value.as_object()?;
    let songs = object.get("songs")?.as_array()?;
    let removed_values = object.get("removed")?.as_array()?;
    let revision = object
        .get("revision")?
        .as_str()
        .filter(|revision| !revision.is_empty())?
        .to_owned();

    let mut removed = HashSet::new();
    for item in removed_values {
        let id = item.as_str()?;
        if id.is_empty() {
            return None;
        }
        removed.insert(id.to_owned());
    }

    let stream_only = match object.get("listenLater") {
        None => HashSet::new(),
        Some(later) => {
            let later = later.as_object()?;
            let ids = later.get("streamOnlyIds")?.as_array()?;
            let mut set = HashSet::new();
            for item in ids {
                set.insert(item.as_str()?.to_owned());
            }
            set
        }
    };

    let mut seen = HashSet::new();
    let mut streams = HashSet::new();
    let mut tracks = Vec::new();
    for song in songs {
        let song_object = song.as_object()?;
        let id = song_object.get("id")?.as_str()?;
        if id.is_empty() || id.starts_with("yt:") || !seen.insert(id.to_owned()) {
            return None;
        }
        if stream_only.contains(id) {
            streams.insert(id.to_owned());
            continue;
        }
        let duration = song
            .get("duration")
            .and_then(Value::as_f64)
            .unwrap_or(300.0);
        let seconds = if duration.is_finite() {
            duration.clamp(1.0, 86_400.0)
        } else {
            300.0
        };
        let estimate = (seconds * 25_000.0) as u64;
        let size = song
            .get("size")
            .and_then(|size| {
                size.as_u64().or_else(|| {
                    size.as_f64()
                        .filter(|size| size.is_finite() && *size >= 0.0)
                        .map(|size| size as u64)
                })
            })
            .unwrap_or(0);
        let opus = song
            .get("suffix")
            .and_then(Value::as_str)
            .is_some_and(|suffix| suffix.trim_start_matches('.').eq_ignore_ascii_case("opus"));
        let bytes = if opus && size > 0 {
            size
        } else {
            size.max(estimate)
        };
        let liked = present(song.get("starred"));
        tracks.push(Track {
            id: id.to_owned(),
            song: song.clone(),
            bytes,
            liked,
        });
    }

    // Every declared stream-only ID must exist in the complete song list, and
    // an explicit removal may never also be a live library song.
    if streams.len() != stream_only.len() || !removed.is_disjoint(&seen) {
        return None;
    }

    let mut liked = Vec::new();
    let mut rest = Vec::new();
    for track in tracks {
        if track.liked {
            liked.push(track);
        } else {
            rest.push(track);
        }
    }
    liked.extend(rest);
    Some(Snapshot {
        tracks: liked,
        removed,
        stream_only,
        revision,
    })
}

#[derive(Clone, Debug, Default)]
struct Batch {
    songs: Vec<Track>,
    storage_limited: bool,
    ready: usize,
    failed: usize,
    active: usize,
}

fn schedule(
    tracks: &[Track],
    marks: &HashMap<String, Mark>,
    in_flight: &HashSet<String>,
    attempted: &HashSet<String>,
    free: u64,
    paused: bool,
    limit: usize,
) -> Batch {
    let mut result = Batch::default();
    let mut budget = free.saturating_sub(RESERVE_BYTES) / 2;
    let mut candidates = Vec::new();

    for track in tracks {
        let mark = marks.get(&track.id);
        let ready = mark.is_some_and(Mark::ready);
        if ready {
            result.ready += 1;
        }
        let active = mark.is_some_and(Mark::active) || in_flight.contains(&track.id);
        if active {
            result.active += 1;
            budget = budget.saturating_sub(track.bytes);
            continue;
        }
        if ready {
            continue;
        }
        if attempted.contains(&track.id) {
            result.failed += 1;
            continue;
        }
        candidates.push(track);
    }
    if paused {
        return result;
    }

    for track in candidates {
        if result.songs.len() + result.active >= limit {
            break;
        }
        let fits = track.bytes <= budget;
        let allowed = track.liked || budget >= LOW_SPACE_BYTES;
        if !(allowed && fits) {
            result.storage_limited = true;
            continue;
        }
        result.songs.push(track.clone());
        budget -= track.bytes;
    }
    result
}

fn progress_status(
    has_snapshot: bool,
    total: usize,
    batch: &Batch,
    paused: bool,
    retry_due: bool,
) -> String {
    if paused {
        return "Downloads paused".into();
    }
    if !has_snapshot {
        return "Checking library…".into();
    }
    if batch.storage_limited {
        return "Low storage • Liked Songs first".into();
    }
    if batch.failed > 0 && batch.active == 0 && batch.songs.is_empty() {
        return if retry_due {
            "Waiting to retry".into()
        } else {
            "Retry failed downloads".into()
        };
    }
    if batch.active > 0 || !batch.songs.is_empty() || batch.ready < total {
        return "Syncing your library".into();
    }
    if total > 0 {
        "Available offline".into()
    } else {
        "Save music to listen offline".into()
    }
}

#[derive(Default, Debug)]
struct RetryTracker {
    attempts: HashMap<String, usize>,
    due: HashMap<String, Instant>,
}

fn retry_delay(attempt: usize) -> Option<Duration> {
    if (1..=RETRY_DELAYS.len()).contains(&attempt) {
        RETRY_DELAYS.get(attempt - 1).copied()
    } else {
        None
    }
}

impl RetryTracker {
    #[cfg(test)]
    fn attempt_count(&self, id: &str) -> usize {
        self.attempts.get(id).copied().unwrap_or(0)
    }

    fn is_exhausted(&self, id: &str) -> bool {
        self.attempts.get(id).copied().unwrap_or(0) >= MAX_ATTEMPTS
    }

    /// Songs that must not start yet: retry not due, or attempts exhausted.
    fn blocked(&self, now: Instant) -> HashSet<String> {
        self.attempts
            .keys()
            .filter(|id| self.is_exhausted(id) || self.due.get(*id).is_some_and(|due| *due > now))
            .cloned()
            .collect()
    }

    fn next_due(&self, now: Instant) -> Option<Instant> {
        self.attempts
            .keys()
            .filter_map(|id| {
                if self.is_exhausted(id) {
                    return None;
                }
                self.due.get(id).copied().filter(|due| *due > now)
            })
            .min()
    }

    fn record_attempt(&mut self, id: &str, now: Instant) {
        if id.is_empty() || self.is_exhausted(id) {
            return;
        }
        let attempt = self.attempts.get(id).copied().unwrap_or(0) + 1;
        self.attempts.insert(id.to_owned(), attempt);
        match retry_delay(attempt) {
            Some(delay) => {
                self.due.insert(id.to_owned(), now + delay);
            }
            None => {
                self.due.remove(id);
            }
        }
    }

    /// Schedule failures that were not started by this engine (startup
    /// interruption or an external manual transfer) once, without moving an
    /// already scheduled retry.
    fn observe_failed<'a>(&mut self, ids: impl IntoIterator<Item = &'a str>, now: Instant) {
        for id in ids {
            if !id.is_empty() && !self.attempts.contains_key(id) {
                self.record_attempt(id, now);
            }
        }
    }

    fn forget(&mut self, ids: impl IntoIterator<Item = String>) {
        for id in ids {
            self.attempts.remove(&id);
            self.due.remove(&id);
        }
    }

    fn reset(&mut self) {
        self.attempts.clear();
        self.due.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn snapshot(extra: Value) -> Value {
        let mut value = json!({
            "songs": [
                {"id": "plain", "duration": 200, "suffix": "mp3"},
                {"id": "liked", "duration": 200, "suffix": "mp3", "starred": "2024-01-01"},
                {"id": "other", "duration": 100, "suffix": "opus", "size": 100}
            ],
            "removed": ["gone"],
            "revision": "rev-1"
        });
        if let (Some(target), Some(extra)) = (value.as_object_mut(), extra.as_object()) {
            for (key, item) in extra {
                target.insert(key.clone(), item.clone());
            }
        }
        value
    }

    fn parsed_tracks(value: &Value) -> Vec<String> {
        parse_snapshot(value)
            .unwrap()
            .tracks
            .into_iter()
            .map(|track| track.id)
            .collect()
    }

    #[test]
    fn validates_complete_snapshots_and_rejects_damage() {
        let valid = snapshot(json!({}));
        let parsed = parse_snapshot(&valid).expect("complete snapshot");
        assert_eq!(parsed.revision, "rev-1");
        assert_eq!(
            parsed
                .tracks
                .iter()
                .map(|t| t.id.as_str())
                .collect::<Vec<_>>(),
            ["liked", "plain", "other"]
        );
        assert!(parsed.removed.contains("gone"));

        let invalid = [
            json!({}),
            json!({"songs": [], "removed": [], "revision": ""}),
            json!({"songs": [], "removed": [], "revision": 3}),
            json!({"songs": [], "removed": "gone", "revision": "r"}),
            json!({"songs": [{"id": ""}], "removed": [], "revision": "r"}),
            json!({"songs": [{"id": "a"}, {"id": "a"}], "removed": [], "revision": "r"}),
            json!({"songs": [{"id": "yt:video"}], "removed": [], "revision": "r"}),
            json!({"songs": [{"id": "a"}], "removed": ["a"], "revision": "r"}),
            json!({"songs": [{"id": "a"}], "removed": [""], "revision": "r"}),
            json!({"songs": [{"id": "a"}], "removed": [], "revision": "r", "listenLater": null}),
            json!({"songs": [{"id": "a"}], "removed": [], "revision": "r", "listenLater": {}}),
            json!({"songs": [{"id": "a"}], "removed": [], "revision": "r",
                   "listenLater": {"streamOnlyIds": ["a", "missing"]}}),
        ];
        for value in invalid {
            assert!(parse_snapshot(&value).is_none(), "accepted {value}");
        }
    }

    #[test]
    fn filters_streams_and_retires_only_explicit_ids() {
        let value = json!({
            "songs": [{"id": "a"}, {"id": "b"}, {"id": "c"}],
            "removed": ["d"],
            "revision": "r",
            "listenLater": {"streamOnlyIds": ["c"], "items": [], "videos": {}}
        });
        let parsed = parse_snapshot(&value).expect("stream filter snapshot");
        assert_eq!(
            parsed
                .tracks
                .iter()
                .map(|t| t.id.as_str())
                .collect::<Vec<_>>(),
            ["a", "b"]
        );
        let mut marks = HashMap::new();
        for id in ["a", "b", "c", "d", "unknown"] {
            marks.insert(
                id.into(),
                Mark {
                    state: "ready".into(),
                    retained: false,
                },
            );
        }
        assert_eq!(parsed.obsolete_ids(&marks), ["c", "d"]);
        marks.remove("d");
        assert_eq!(parsed.obsolete_ids(&marks), ["c"]);
        // Omission from songs never retires anything.
        assert!(parsed
            .obsolete_ids(&HashMap::from([(
                "not-listed".into(),
                Mark {
                    state: "ready".into(),
                    retained: false
                }
            )]))
            .is_empty());
    }

    #[test]
    fn sizes_follow_opus_original_and_conservative_estimates() {
        let mut value = snapshot(json!({}));
        value["songs"] = json!([
            {"id": "opus-known", "suffix": ".OPUS", "size": 500, "duration": 10},
            {"id": "mp3-estimate", "suffix": "mp3", "duration": 300},
            {"id": "huge", "suffix": "flac", "size": 9_000_000_000u64, "duration": 1},
            {"id": "clamped", "suffix": "mp3", "duration": 1_000_000}
        ]);
        let parsed = parse_snapshot(&value).unwrap();
        let sizes: HashMap<_, _> = parsed
            .tracks
            .iter()
            .map(|t| (t.id.as_str(), t.bytes))
            .collect();
        assert_eq!(sizes["opus-known"], 500);
        assert_eq!(sizes["mp3-estimate"], 7_500_000);
        assert_eq!(sizes["huge"], 9_000_000_000);
        assert_eq!(sizes["clamped"], 86_400 * 25_000);
    }

    fn track(id: &str, bytes: u64, liked: bool) -> Track {
        Track {
            id: id.into(),
            song: json!({"id": id}),
            bytes,
            liked,
        }
    }

    fn mark(state: &str) -> Mark {
        Mark {
            state: state.into(),
            retained: false,
        }
    }

    #[test]
    fn schedules_liked_first_with_concurrency_and_no_eviction() {
        // Snapshots arrive liked-first; keep that order through scheduling.
        let tracks = [
            track("liked-a", 10_000_000, true),
            track("liked-c", 10_000_000, true),
            track("plain-b", 10_000_000, false),
        ];
        let batch = schedule(
            &tracks,
            &HashMap::new(),
            &HashSet::new(),
            &HashSet::new(),
            4_000_000_000,
            false,
            2,
        );
        assert_eq!(
            batch
                .songs
                .iter()
                .map(|t| t.id.as_str())
                .collect::<Vec<_>>(),
            ["liked-a", "liked-c"]
        );
        assert_eq!((batch.ready, batch.failed, batch.active), (0, 0, 0));
        assert!(!batch.storage_limited);

        let marks = HashMap::from([
            ("liked-a".into(), mark("ready")),
            ("plain-b".into(), mark("downloading")),
            ("liked-c".into(), mark("downloading")),
        ]);
        let busy = schedule(
            &tracks,
            &marks,
            &HashSet::new(),
            &HashSet::new(),
            4_000_000_000,
            false,
            2,
        );
        assert!(busy.songs.is_empty());
        assert_eq!((busy.ready, busy.failed, busy.active), (1, 0, 2));

        // In-flight work counts immediately, before the catalog catches up.
        let in_flight = HashSet::from(["plain-b".to_string()]);
        let immediate = schedule(
            &tracks,
            &HashMap::new(),
            &in_flight,
            &HashSet::new(),
            4_000_000_000,
            false,
            2,
        );
        assert_eq!(immediate.active, 1);
        assert_eq!(
            immediate
                .songs
                .iter()
                .map(|t| t.id.as_str())
                .collect::<Vec<_>>(),
            ["liked-a"]
        );

        // A ready copy stays; a desired song omitted from the snapshot is not
        // considered and cannot evict anything.
        let retained_only = schedule(
            &tracks[..1],
            &marks,
            &HashSet::new(),
            &HashSet::new(),
            1,
            false,
            2,
        );
        assert_eq!(retained_only.ready, 1);
        assert!(retained_only.songs.is_empty());
        assert!(!retained_only.storage_limited);
    }

    #[test]
    fn low_space_prefers_likes_and_blocks_new_downloads() {
        let tracks = [
            track("liked", 100_000_000, true),
            track("plain", 100_000_000, false),
            track("extra", 100_000_000, false),
        ];
        let mut marks = HashMap::new();
        marks.insert("plain".into(), mark("ready"));
        let low = schedule(
            &tracks,
            &marks,
            &HashSet::new(),
            &HashSet::new(),
            1_300_000_000,
            false,
            2,
        );
        assert_eq!(
            low.songs.iter().map(|t| t.id.as_str()).collect::<Vec<_>>(),
            ["liked"]
        );
        assert_eq!(low.ready, 1);
        assert!(low.storage_limited);

        let full = schedule(
            &tracks,
            &HashMap::new(),
            &HashSet::new(),
            &HashSet::new(),
            850_000_000,
            false,
            2,
        );
        assert!(full.songs.is_empty());
        assert!(full.storage_limited);

        let big = [track("big", 3_000_000_000, true)];
        let over = schedule(
            &big,
            &HashMap::new(),
            &HashSet::new(),
            &HashSet::new(),
            4_000_000_000,
            false,
            2,
        );
        assert!(over.songs.is_empty());
        assert!(over.storage_limited);
    }

    #[test]
    fn paused_and_attempted_tracks_keep_counts_without_looping() {
        let tracks = [track("both", 1_000, true), track("plain", 1_000, false)];
        let mut marks = HashMap::new();
        marks.insert("both".into(), mark("ready"));
        marks.insert("plain".into(), mark("downloading"));
        let paused = schedule(
            &tracks,
            &marks,
            &HashSet::new(),
            &HashSet::new(),
            4_000_000_000,
            true,
            2,
        );
        assert!(paused.songs.is_empty());
        assert_eq!((paused.ready, paused.active, paused.failed), (1, 1, 0));
        assert!(!paused.storage_limited);

        let attempted = HashSet::from(["both".to_string(), "plain".to_string()]);
        let blocked = schedule(
            &tracks,
            &HashMap::new(),
            &HashSet::new(),
            &attempted,
            4_000_000_000,
            false,
            2,
        );
        assert!(blocked.songs.is_empty());
        assert_eq!(blocked.failed, 2);
        assert!(!blocked.storage_limited);
    }

    #[test]
    fn retries_back_off_exhaust_and_reset() {
        let start = Instant::now();
        assert_eq!(retry_delay(0), None);
        assert_eq!(retry_delay(1), Some(Duration::from_secs(2)));
        assert_eq!(retry_delay(4), Some(Duration::from_secs(60)));
        assert_eq!(retry_delay(5), None);

        let mut tracker = RetryTracker::default();
        tracker.record_attempt("a", start);
        assert_eq!(tracker.attempt_count("a"), 1);
        assert!(tracker.blocked(start).contains("a"));
        assert!(!tracker
            .blocked(start + Duration::from_secs(2))
            .contains("a"));
        assert_eq!(
            tracker.next_due(start),
            Some(start + Duration::from_secs(2))
        );
        assert_eq!(tracker.next_due(start + Duration::from_secs(2)), None);

        let mut now = start;
        for _ in 0..MAX_ATTEMPTS {
            tracker.record_attempt("a", now);
            assert!(tracker.blocked(now).contains("a"));
            now += Duration::from_secs(3_600);
        }
        assert_eq!(tracker.attempt_count("a"), MAX_ATTEMPTS);
        assert!(tracker.blocked(now).contains("a"));
        assert_eq!(tracker.next_due(now), None);
        tracker.record_attempt("a", now);
        assert_eq!(tracker.attempt_count("a"), MAX_ATTEMPTS);

        tracker.observe_failed(["b", "b"], start);
        assert_eq!(tracker.attempt_count("b"), 1);
        assert_eq!(
            tracker.next_due(start),
            Some(start + Duration::from_secs(2))
        );
        tracker.forget(["b".to_string()]);
        assert_eq!(tracker.attempt_count("b"), 0);
        assert!(!tracker.blocked(start).contains("b"));

        tracker.reset();
        assert!(tracker.blocked(start).is_empty());
        assert_eq!(tracker.next_due(start), None);
    }

    #[test]
    fn status_reflects_pause_storage_retry_and_offline_copy() {
        let empty = Batch::default();
        assert_eq!(
            progress_status(false, 0, &empty, false, false),
            "Checking library…"
        );
        assert_eq!(
            progress_status(false, 0, &empty, true, false),
            "Downloads paused"
        );
        assert_eq!(
            progress_status(true, 0, &empty, false, false),
            "Save music to listen offline"
        );

        let mut batch = Batch {
            ready: 2,
            ..Batch::default()
        };
        assert_eq!(
            progress_status(true, 2, &batch, false, false),
            "Available offline"
        );

        batch = Batch {
            storage_limited: true,
            ..Batch::default()
        };
        assert_eq!(
            progress_status(true, 2, &batch, false, false),
            "Low storage • Liked Songs first"
        );

        batch = Batch {
            failed: 1,
            ..Batch::default()
        };
        assert_eq!(
            progress_status(true, 2, &batch, false, true),
            "Waiting to retry"
        );
        assert_eq!(
            progress_status(true, 2, &batch, false, false),
            "Retry failed downloads"
        );

        batch = Batch {
            active: 1,
            ready: 1,
            ..Batch::default()
        };
        assert_eq!(
            progress_status(true, 2, &batch, false, false),
            "Syncing your library"
        );
    }

    #[test]
    fn marks_parse_defensively_and_pause_setting_accepts_saved_values() {
        let marks = parse_marks(
            &json!({
                "ready": {"state": "ready", "progress": 1.0},
                "moving": {"state": "downloading", "retained": true},
                "bad": "text"
            })
            .to_string(),
        )
        .unwrap();
        assert_eq!(marks.len(), 2);
        assert!(marks["ready"].ready());
        assert!(!marks["ready"].active());
        assert!(marks["moving"].active());
        assert!(marks["moving"].ready());
        assert!(parse_marks("[]").is_none());
        assert!(parse_marks("not json").is_none());

        assert!(parse_stored_pause("true"));
        assert!(parse_stored_pause("1"));
        assert!(parse_stored_pause("\"true\""));
        assert!(!parse_stored_pause("false"));
        assert!(!parse_stored_pause("null"));
    }

    #[test]
    fn parsed_snapshot_keeps_liked_order_and_rejects_mixed_removal() {
        let value = snapshot(json!({}));
        let parsed = parse_snapshot(&value).unwrap();
        let liked: Vec<_> = parsed.tracks.iter().map(|t| t.liked).collect();
        assert_eq!(liked, [true, false, false]);
        let ids = parsed_tracks(&value);
        assert_eq!(ids, ["liked", "plain", "other"]);

        let mut bad = value.clone();
        bad["removed"] = json!(["plain"]);
        assert!(parse_snapshot(&bad).is_none());
    }
}
