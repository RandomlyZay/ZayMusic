//! One complete library read feeds the sidebar, label picker and offline worker.
//! An empty list is meaningful only inside a validated snapshot. A failed
//! refresh must leave every previously downloaded file and page available.
use super::{json, parse, App, Msg, NativeCore, Value};
use std::{
    collections::{HashMap, HashSet},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
};

const CACHE: &str = "desktop.library.v1";

#[derive(Debug, Clone)]
pub(super) struct Snapshot {
    pub data: Arc<Value>,
    index: HashMap<String, usize>,
    streams: HashSet<String>,
    later: Vec<Value>,
    later_ids: HashSet<String>,
    recordings: HashMap<(String, String), Vec<usize>>,
    members: HashMap<String, HashSet<String>>,
    likes: Vec<usize>,
    albums: HashSet<String>,
}

fn key(row: &Value) -> Option<&str> {
    row["id"].as_str().filter(|id| !id.is_empty())
}

fn recording_key(song: &Value) -> Option<(String, String)> {
    let part = |name: &str| {
        let value = song[name]
            .as_str()?
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ")
            .to_lowercase();
        (!value.is_empty()).then_some(value)
    };
    Some((part("title")?, part("artist")?))
}

impl Snapshot {
    pub(super) fn new(data: Value) -> Option<Self> {
        data["revision"].as_str().filter(|s| !s.is_empty())?;
        let mut index = HashMap::new();
        let rows = data["songs"].as_array()?;
        for (pos, song) in rows.iter().enumerate() {
            let id = key(song)?;
            if id.starts_with("yt:") || index.insert(id.to_string(), pos).is_some() {
                return None;
            }
        }
        for id in data["removed"].as_array()? {
            let id = id.as_str()?;
            if index.contains_key(id) || id.is_empty() {
                return None;
            }
        }
        let inbox = &data["listenLater"];
        inbox["videos"].as_object()?;
        let mut streams = HashSet::new();
        for id in inbox["streamOnlyIds"].as_array()? {
            let id = id.as_str()?;
            if !index.contains_key(id) {
                return None;
            }
            streams.insert(id.to_owned());
        }
        let mut later = Vec::new();
        let mut seen = HashSet::new();
        for item in inbox["items"].as_array()? {
            let id = key(item)?;
            if !seen.insert(id.to_owned()) {
                continue;
            }
            if streams.contains(id) {
                later.push(rows[*index.get(id)?].clone());
            } else if id.starts_with("yt:") {
                later.push(item.clone());
            } else {
                return None;
            }
        }
        let mut albums = HashSet::new();
        for item in data["albums"].as_array()? {
            albums.insert(key(item)?.to_owned());
        }
        let mut members = HashMap::new();
        for label in data["labels"].as_array()? {
            let mut counted = HashSet::new();
            for id in label["songIds"].as_array()? {
                let id = id.as_str()?;
                if !index.contains_key(id) || streams.contains(id) {
                    return None;
                }
                counted.insert(id.to_owned());
            }
            if members.insert(key(label)?.to_owned(), counted).is_some() {
                return None;
            }
        }
        // Compute indexes on the sync thread once. Opening a queue or a
        // label picker can ask about hundreds of recordings in one frame.
        let mut recordings: HashMap<_, Vec<usize>> = HashMap::new();
        let mut likes = vec![];
        for (pos, song) in rows.iter().enumerate() {
            if streams.contains(key(song)?) {
                continue;
            }
            if let Some(key) = recording_key(song) {
                recordings.entry(key).or_default().push(pos);
            }
            if song["starred"].as_str().is_some_and(|s| !s.is_empty()) {
                likes.push(pos);
            }
        }
        likes.sort_by(|a, b| {
            rows[*b]["starred"]
                .as_str()
                .cmp(&rows[*a]["starred"].as_str())
        });
        Some(Self {
            later_ids: seen,
            members,
            recordings,
            likes,
            data: Arc::new(data),
            index,
            streams,
            later,
            albums,
        })
    }
    pub(super) fn track(&self, id: &str) -> Option<&Value> {
        self.index.get(id).map(|&i| &self.data["songs"][i])
    }
    fn canonical_id<'a>(&'a self, id: &'a str) -> &'a str {
        self.data["listenLater"]["videos"][id]
            .as_str()
            .unwrap_or(id)
    }
    pub(super) fn saved<'a>(&'a self, row: &Value) -> Option<&'a Value> {
        let id = self.canonical_id(key(row)?);
        if self.streams.contains(id) {
            return None;
        }
        if !id.starts_with("yt:") {
            return self.track(id);
        }
        // A recording without a known upload can be matched only if unique.
        let mut candidates = self.matching_recordings(row);
        let first = candidates.next()?;
        candidates.next().is_none().then_some(first)
    }
    fn matching_recordings<'a>(&'a self, row: &Value) -> impl Iterator<Item = &'a Value> {
        let duration = row["duration"].as_f64().unwrap_or(0.);
        recording_key(row)
            .and_then(|key| self.recordings.get(&key))
            .into_iter()
            .flatten()
            .map(|&pos| &self.data["songs"][pos])
            .filter(move |song| {
                duration > 0.
                    && song["duration"]
                        .as_f64()
                        .is_some_and(|n| n > 0. && (duration - n).abs() <= 2.)
            })
    }
    pub(super) fn album_saved(&self, row: &Value) -> bool {
        self.albums.contains(row["albumId"].as_str().unwrap_or(""))
    }
    pub(super) fn labels_for<'a>(&'a self, row: &'a Value) -> impl Iterator<Item = &'a str> {
        let song = key(row).unwrap_or_default();
        self.members
            .iter()
            .filter_map(move |(id, members)| members.contains(song).then_some(id.as_str()))
    }
    pub(super) fn in_inbox(&self, row: &Value) -> bool {
        let id = self.canonical_id(key(row).unwrap_or(""));
        self.later_ids.contains(id)
    }
    pub(super) fn can_add_later(&self, row: &Value) -> bool {
        let id = self.canonical_id(key(row).unwrap_or(""));
        (self.streams.contains(id) || id.starts_with("yt:"))
            && !self.in_inbox(row)
            && self.matching_recordings(row).next().is_none()
    }
    pub(super) fn label_tracks(&self, id: &str) -> Vec<Value> {
        self.data["labels"]
            .as_array()
            .into_iter()
            .flatten()
            .find(|row| row["id"] == id)
            .and_then(|label| label["songIds"].as_array())
            .into_iter()
            .flatten()
            .enumerate()
            .filter_map(|(pos, id_value)| {
                let mut song = self.track(id_value.as_str()?)?.clone();
                song["playlistId"] = json!(id);
                song["playlistIndex"] = json!(pos);
                Some(song)
            })
            .collect()
    }
    pub(super) fn contains(&self, label: &str, song: &str) -> bool {
        self.members
            .get(label)
            .is_some_and(|ids| ids.contains(song))
    }
    pub(super) fn liked_count(&self) -> usize {
        self.likes.len()
    }
    pub(super) fn liked(&self) -> Vec<Value> {
        self.likes
            .iter()
            .map(|&i| self.data["songs"][i].clone())
            .collect()
    }
}

#[derive(Default)]
pub(super) struct Library {
    pub snapshot: Option<Snapshot>,
    pub offline: bool,
    pub likes: HashMap<String, bool>,
    version: Arc<AtomicU64>,
    fetching: bool,
    again: bool,
    follow_up: Vec<u64>,
}

impl Library {
    pub(super) fn later(&self) -> &[Value] {
        self.snapshot.as_ref().map_or(&[], |s| s.later.as_slice())
    }
    pub(super) fn saved<'a>(&'a self, song: &'a Value) -> Option<&'a Value> {
        match &self.snapshot {
            Some(s) => s.saved(song),
            None => super::ui::is_library_song(song).then_some(song),
        }
    }
    pub(super) fn invalidate(&mut self, now: u64) {
        self.version.fetch_add(1, Ordering::SeqCst);
        self.follow_up = [2, 10, 30, 90].map(|delay| now + delay).to_vec();
    }
}

fn fetch(
    core: &NativeCore,
    revision: &str,
    version: &AtomicU64,
    id: u64,
) -> Result<Option<Snapshot>, String> {
    let mut params = json!({"listenLater":"true"});
    if !revision.is_empty() {
        params["revision"] = json!(revision);
    }
    let text = core
        .api(
            "fetch".into(),
            "library/sync".into(),
            "GET".into(),
            params.to_string(),
        )
        .map_err(|_| "Couldn’t reach your library")?;
    let data = parse(&text);
    if data["unchanged"] == true && !revision.is_empty() && data["revision"] == revision {
        return Ok(None);
    }
    let snapshot = Snapshot::new(data).ok_or("Library is being updated")?;
    if version.load(Ordering::SeqCst) != id {
        return Ok(None);
    }
    core.cache_library_if_current(text, Some(CACHE), || version.load(Ordering::SeqCst) == id)
        .map_err(|_| "Couldn’t update the offline library")?;
    Ok(Some(snapshot))
}

impl App {
    pub(super) fn restore_library(&mut self) {
        let core = self.core.clone();
        let tx = self.input.clone();
        std::thread::spawn(move || {
            if let Some(saved) = core
                .setting(CACHE.into(), None)
                .ok()
                .and_then(|text| Snapshot::new(parse(&text)))
            {
                tx.emit(Msg::CachedLibrary(saved));
            }
        });
        self.build_sidebar();
    }
    pub(super) fn cached_library(&mut self, snapshot: Snapshot) {
        if self.library.snapshot.is_none() && self.library.version.load(Ordering::SeqCst) == 0 {
            self.downloads.restore(snapshot.data.clone());
            self.library.snapshot = Some(snapshot);
            self.library_updated();
        }
    }
    pub(super) fn refresh_library(&mut self) {
        if self.library.fetching {
            self.library.again = true;
            return;
        }
        self.library.fetching = true;
        let version = self.library.version.clone();
        let id = version.load(Ordering::SeqCst);
        let revision = self
            .library
            .snapshot
            .as_ref()
            .and_then(|s| s.data["revision"].as_str())
            .unwrap_or("")
            .to_owned();
        let core = self.core.clone();
        let tx = self.input.clone();
        std::thread::spawn(move || tx.emit(Msg::Synced(id, fetch(&core, &revision, &version, id))));
    }
    pub(super) fn synced(&mut self, id: u64, result: Result<Option<Snapshot>, String>) {
        self.library.fetching = false;
        if id == self.library.version.load(Ordering::SeqCst) {
            let was_offline = self.library.offline;
            self.library.offline = result.is_err();
            if let Ok(Some(snapshot)) = result {
                self.library.likes.clear();
                self.edits.reconcile(&snapshot, &self.core);
                self.library.snapshot = Some(snapshot);
                self.library_updated();
            } else if self.library.offline != was_offline {
                self.build_sidebar();
                if was_offline {
                    self.reload();
                } else if !self.loading && self.page == "Home" {
                    self.render(true);
                }
            }
            if self.library.offline {
                self.downloads.disconnected();
            } else {
                if let Some(snapshot) = &self.library.snapshot {
                    self.downloads.update(snapshot.data.clone());
                }
                if was_offline {
                    self.downloads.retry();
                    self.drain_edits();
                }
            }
        } else {
            self.library.again = true;
        }
        if std::mem::take(&mut self.library.again) {
            self.refresh_library();
        }
    }
    pub(super) fn library_updated(&mut self) {
        let mut playlists: Vec<Value> = self
            .library
            .snapshot
            .as_ref()
            .map(|s| {
                s.data["labels"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(|label| {
                        let mut row = label.clone();
                        let ids = row.as_object_mut().and_then(|o| o.remove("songIds"));
                        if let Some(n) = ids.and_then(|v| v.as_array().map(Vec::len)) {
                            row["songCount"] = json!(n);
                        }
                        row["kind"] = json!("playlists");
                        row["browseKind"] = json!("playlists");
                        row
                    })
                    .collect()
            })
            .unwrap_or_default();
        self.edits.decorate(&mut playlists);
        for label in &mut playlists {
            if let Some(id) = label["id"].as_str().filter(|id| self.edits.affects(id)) {
                label["songCount"] = json!(self.label_tracks(id).len());
            }
        }
        self.playlists = playlists;
        self.build_sidebar();
        self.refresh_local_page();
        if !self.current_id.is_empty() && self.starred != self.is_liked(&self.current) {
            self.refresh_now(true);
        }
    }
    pub(super) fn library_tick(&mut self) {
        let due = self.library.follow_up.iter().any(|&time| time <= self.tick);
        self.library.follow_up.retain(|&time| time > self.tick);
        if due
            || self
                .tick
                .is_multiple_of(if self.library.offline { 15 } else { 120 })
        {
            self.refresh_library();
        }
        self.drain_edits();
    }
    pub(super) fn sync_progress(&mut self, progress: super::offline::Progress) {
        if self.progress == progress {
            return;
        }
        // New ready songs refresh the rows via DownloadsChanged. Status
        // changes without a transfer only need to update the header.
        let update_status =
            self.progress.paused != progress.paused || self.progress.ready == progress.ready;
        self.progress = progress;
        self.sidebar.update_downloads(&self.progress);
        if self.page == "Downloads" && update_status {
            self.render(true);
        }
    }
    pub(super) fn downloads_changed(&mut self, ready: HashSet<String>) {
        if self.track_status.borrow().downloaded != ready {
            self.track_status.borrow_mut().downloaded = ready;
            if self.page == "Downloads" {
                self.reload();
            } else {
                self.refresh_download_icons();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture() -> Value {
        json!({"revision":"one","labels":[{"id":"a","songIds":["1","1"]},{"id":"b","songIds":["2"]}],
        "albums":[{"id":"record"}],"songs":[{"id":"1"},{"id":"2","albumId":"record"},{"id":"3","title":"Unfiled"}],
        "removed":["old"],"listenLater":{"streamOnlyIds":["3"],"items":[{"id":"3"},{"id":"3"}],"videos":{"yt:other":"3"}}})
    }
    #[test]
    fn incomplete_or_contradictory_sync_cannot_retire_downloads() {
        for (field, bad) in [
            ("songs", json!([{"id":"1"}])),
            ("removed", json!(["1"])),
            ("removed", Value::Null),
            ("labels", json!([{"id":"a","songIds":["3"]}])),
            (
                "listenLater",
                json!({"streamOnlyIds":["missing"],"items":[],"videos":{}}),
            ),
        ] {
            let mut data = fixture();
            data[field] = bad;
            assert!(Snapshot::new(data).is_none(), "{field}");
        }
    }
    #[test]
    fn ambiguous_preview_never_chooses_a_saved_copy_or_duplicates_it_in_the_inbox() {
        let mut data = fixture();
        let preview = json!({"id":"yt:preview","artist":"INÉS VERANO","title":" Paper   Boats ","duration":204});
        data["songs"][0] =
            json!({"id":"1","artist":"Inés Verano","title":"Paper Boats","duration":202});
        let single = Snapshot::new(data.clone()).unwrap();
        assert_eq!(single.saved(&preview).unwrap()["id"], "1");
        data["songs"][1] =
            json!({"id":"2","artist":"Inés Verano","title":"Paper Boats","duration":206});
        let ambiguous = Snapshot::new(data.clone()).unwrap();
        assert!(ambiguous.saved(&preview).is_none());
        assert!(!ambiguous.can_add_later(&preview));
        data["listenLater"]["videos"]["yt:preview"] = json!("2");
        let exact = Snapshot::new(data).unwrap();
        assert_eq!(exact.saved(&preview).unwrap()["id"], "2");
    }
    #[test]
    fn album_is_a_home_but_duplicate_label_entries_and_inbox_are_not() {
        let s = Snapshot::new(fixture()).unwrap();
        assert_eq!(s.labels_for(s.track("1").unwrap()).count(), 1);
        assert!(s.album_saved(s.track("2").unwrap()));
        assert_eq!(s.later.len(), 1);
        assert!(s.in_inbox(&json!({"id":"yt:other"})));
        assert!(s.saved(s.track("3").unwrap()).is_none());
        assert_eq!(s.label_tracks("a")[1]["playlistIndex"], 1);
    }
}
