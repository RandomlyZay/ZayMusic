//! Search loading and mixed-result ranking for the desktop app.
//!
//! The retrieval flow mirrors `Logic/SearchLogic.swift`: library matches and the last
//! saved provider page appear immediately, live results replace them when they arrive,
//! and a provisional provider order is retried once for the final one.
use crate::Msg;
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    sync::{mpsc, Arc},
};
use unicode_normalization::UnicodeNormalization;
use zay_core::NativeCore;

const SEARCH_ERROR: &str = "Couldn't search online. Check your connection.";
const LIBRARY_ERROR: &str = "Couldn't search your library. Check your connection and retry.";

pub(super) fn normalize_text(text: &str) -> String {
    text.nfd()
        .filter(|c| !('\u{0300}'..='\u{036f}').contains(c))
        .collect::<String>()
        .to_lowercase()
        .split(|c: char| !c.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}

fn normalized(value: Option<&Value>) -> String {
    normalize_text(value.and_then(Value::as_str).unwrap_or(""))
}

fn row_title(row: &Value) -> String {
    for key in ["title", "name", "value"] {
        if let Some(text) = row[key].as_str() {
            return text.to_owned();
        }
    }
    "Untitled".into()
}

fn present(value: &Value) -> bool {
    !(value.is_null() || value.as_str().is_some_and(str::is_empty))
}

fn is_song_row(row: &Value) -> bool {
    row["browseKind"]
        .as_str()
        .is_none_or(|kind| kind == "songs")
}

fn is_library_song(row: &Value) -> bool {
    is_song_row(row)
        && row["id"]
            .as_str()
            .is_some_and(|id| !id.is_empty() && !id.starts_with("yt:"))
}

fn is_youtube_video_id(value: &str) -> bool {
    value.len() == 11
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn percent_decode(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' && index + 2 < bytes.len() {
            let hex = |b: u8| match b {
                b'0'..=b'9' => Some(b - b'0'),
                b'a'..=b'f' => Some(b - b'a' + 10),
                b'A'..=b'F' => Some(b - b'A' + 10),
                _ => None,
            };
            if let (Some(hi), Some(lo)) = (hex(bytes[index + 1]), hex(bytes[index + 2])) {
                out.push(hi * 16 + lo);
                index += 3;
                continue;
            }
        }
        out.push(bytes[index]);
        index += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// A pasted YouTube address is resolved by the core instead of searched as text.
/// Kept in parity with `isYouTubeLink` in `Logic/SearchLogic.swift`.
fn is_youtube_link(text: &str) -> bool {
    let trimmed = text.trim();
    if trimmed.is_empty() || trimmed.contains(' ') {
        return false;
    }
    let candidate = if trimmed.to_lowercase().starts_with("http") {
        trimmed.to_owned()
    } else {
        format!("https://{trimmed}")
    };
    let Some((_, rest)) = candidate.split_once("://") else {
        return false;
    };
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let authority = &rest[..end];
    let host_port = authority
        .rsplit_once('@')
        .map_or(authority, |(_, host)| host);
    let host = if let Some(after) = host_port.strip_prefix('[') {
        match after.split_once(']') {
            Some((host, _)) => host,
            None => return false,
        }
    } else {
        host_port.split(':').next().unwrap_or("")
    }
    .to_lowercase();
    if host.is_empty() {
        return false;
    }
    let mut bare = host;
    for prefix in ["www.", "m.", "music."] {
        let stripped = bare.strip_prefix(prefix).map(str::to_owned);
        if let Some(stripped) = stripped {
            bare = stripped;
            break;
        }
    }
    if bare != "youtube.com" && bare != "youtu.be" {
        return false;
    }
    let after_authority = &rest[end..];
    let without_fragment = after_authority.split('#').next().unwrap_or("");
    let (path, query) = match without_fragment.split_once('?') {
        Some((path, query)) => (path, query),
        None => (without_fragment, ""),
    };
    if bare == "youtu.be" {
        return path.chars().count() > 1;
    }
    for pair in query.split('&').filter(|pair| !pair.is_empty()) {
        let (name, value) = pair.split_once('=').unwrap_or((pair, ""));
        let name = percent_decode(name);
        let value = percent_decode(value);
        if (name == "v" || name == "list") && !value.is_empty() {
            return true;
        }
    }
    let path = path.to_lowercase();
    path.starts_with("/shorts/") || path.starts_with("/live/") || path.starts_with("/browse/")
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
enum Group {
    Songs,
    Albums,
    Artists,
}

impl Group {
    fn title(self) -> &'static str {
        match self {
            Group::Songs => "Songs",
            Group::Albums => "Albums",
            Group::Artists => "Artists",
        }
    }
}

struct Hit {
    row: Value,
    group: Group,
    rank: Option<usize>,
    relevance: u8,
}

/// Merge library rows with provider rows using the provider's mixed order when present.
/// Library rows stay first in the input so a saved recording, followed artist or saved
/// album takes the matching provider row's place instead of being repeated.
fn music_results(input: &[Value], query: &str) -> (Vec<Value>, Vec<Value>) {
    let term = normalize_text(query);
    let mut saved: HashMap<(String, String), Vec<(usize, f64)>> = HashMap::new();
    let mut saved_videos: HashMap<String, usize> = HashMap::new();
    let mut artists: HashMap<String, usize> = HashMap::new();
    let mut hits: Vec<Hit> = Vec::new();
    for row in input {
        let title = normalize_text(&row_title(row));
        let artist = normalized(row.get("artist"));
        let rank = row["searchRank"]
            .as_i64()
            .filter(|rank| *rank >= 0)
            .map(|rank| rank as usize);
        let group;
        let mut duplicate = None;
        match row["browseKind"].as_str().unwrap_or("") {
            "albums" | "newAlbums" => group = Group::Albums,
            "artists" => {
                group = Group::Artists;
                if let Some(id) = row["id"].as_str().filter(|id| !id.is_empty()) {
                    duplicate = artists.get(id).copied();
                    if duplicate.is_none() {
                        artists.insert(id.to_owned(), hits.len());
                    }
                }
            }
            _ => {
                if !is_song_row(row) {
                    continue;
                }
                group = Group::Songs;
                let length = row["duration"].as_f64().unwrap_or(0.0);
                if is_library_song(row) {
                    if let Some(video) = row["sourceVideoId"]
                        .as_str()
                        .filter(|video| is_youtube_video_id(video))
                    {
                        let id = format!("yt:{video}");
                        saved_videos.entry(id).or_insert(hits.len());
                    } else if length > 0.0 && !artist.is_empty() && !title.is_empty() {
                        saved
                            .entry((artist.clone(), title.clone()))
                            .or_default()
                            .push((hits.len(), length));
                    }
                } else {
                    if let Some(index) = row["id"]
                        .as_str()
                        .and_then(|id| saved_videos.get(id))
                        .copied()
                    {
                        duplicate = Some(index);
                    }
                    if duplicate.is_none()
                        && length > 0.0
                        && !artist.is_empty()
                        && !title.is_empty()
                    {
                        duplicate =
                            saved
                                .get(&(artist.clone(), title.clone()))
                                .and_then(|entries| {
                                    entries
                                        .iter()
                                        .find(|(_, saved_length)| {
                                            (*saved_length - length).abs() <= 2.0
                                        })
                                        .map(|(index, _)| *index)
                                });
                    }
                }
            }
        }
        if let Some(index) = duplicate {
            if let Some(rank) = rank {
                hits[index].rank = Some(hits[index].rank.map_or(rank, |old| old.min(rank)));
            }
            if group == Group::Artists
                && !present(&hits[index].row["artworkUrl"])
                && present(&row["artworkUrl"])
            {
                hits[index].row["artworkUrl"] = row["artworkUrl"].clone();
            }
            continue;
        }
        let by_artist = format!("{artist} {title}");
        let relevance = if group == Group::Albums && row["pinned"].as_bool() == Some(true) {
            0
        } else if title == term || by_artist == term || format!("{title} {artist}") == term {
            1
        } else if title.starts_with(&term) {
            2
        } else if by_artist.starts_with(&term) {
            3
        } else {
            4
        };
        hits.push(Hit {
            row: row.clone(),
            group,
            rank,
            relevance,
        });
    }

    let mut rows = Vec::new();
    let mut sections = Vec::new();
    let mut append = |title: &str, indices: &[usize]| {
        if indices.is_empty() {
            return;
        }
        sections.push(json!({"title":title,"start":rows.len(),"count":indices.len()}));
        for &index in indices {
            rows.push(hits[index].row.clone());
        }
    };
    let mut ranked: Vec<(usize, usize)> = hits
        .iter()
        .enumerate()
        .filter_map(|(index, hit)| hit.rank.map(|rank| (rank, index)))
        .collect();
    ranked.sort_by_key(|(rank, _)| *rank);
    let mixed: Vec<usize> = ranked.into_iter().map(|(_, index)| index).collect();
    append("", &mixed);

    let mut remaining: Vec<usize> = hits
        .iter()
        .enumerate()
        .filter_map(|(index, hit)| hit.rank.is_none().then_some(index))
        .collect();
    remaining.sort_by_key(|&index| hits[index].relevance);
    let mut shown = HashSet::new();
    for &index in &remaining {
        let group = hits[index].group;
        if shown.insert(group) {
            let group_indices: Vec<usize> = remaining
                .iter()
                .copied()
                .filter(|&other| hits[other].group == group)
                .collect();
            append(group.title(), &group_indices);
        }
    }
    (rows, sections)
}

/// Progressive search state: library rows and saved provider rows merge without ever
/// letting an older cache replace a live reply.
struct SearchProgress {
    library: Option<Value>,
    online: Option<Value>,
    order_pending: bool,
}

impl SearchProgress {
    fn new() -> Self {
        Self {
            library: None,
            online: None,
            order_pending: false,
        }
    }

    fn receive(&mut self, value: Value, local: bool) {
        if local {
            self.library = Some(value);
            return;
        }
        self.order_pending = value["extra"]["searchOrderPending"].as_bool() == Some(true);
        // A provisional result must not displace an already complete order.
        if !self.order_pending || self.online.is_none() {
            self.online = Some(value);
        }
    }

    /// Collect a late mixed result once. Keep the visible rows if the provider is still
    /// unavailable, and never repeat a complete or legacy response.
    fn finish_order(
        &mut self,
        query: &str,
        mut read: impl FnMut() -> Option<String>,
    ) -> Option<Value> {
        if !self.order_pending {
            return None;
        }
        self.order_pending = false;
        let text = read()?;
        let page: Value = serde_json::from_str(&text).ok()?;
        let rows = page["rows"].as_array()?;
        if rows.is_empty()
            || page["extra"]["searchOrderPending"].as_bool() == Some(true)
            || page["offline"].as_bool() == Some(true)
        {
            return None;
        }
        self.online = Some(page);
        Some(self.snapshot(query))
    }

    /// A saved page can arrive after the provider response on a warm server.
    /// Never let that older order replace live results, even an empty result.
    fn receive_cached(&mut self, value: &Value) -> bool {
        if !(self.online.is_none() || self.order_pending) {
            return false;
        }
        if !value["rows"]
            .as_array()
            .is_some_and(|rows| !rows.is_empty())
        {
            return false;
        }
        self.online = Some(value.clone());
        true
    }

    /// A library edit replaces saved matches in place without briefly hiding artist
    /// and album results or repeating the provider search.
    fn refresh_library(
        query: &str,
        cached: Option<&str>,
        library: impl FnOnce() -> Option<String>,
    ) -> Option<Value> {
        let cached = cached?;
        let page: Value = serde_json::from_str(cached).ok()?;
        if !page["rows"]
            .as_array()
            .is_some_and(|rows| rows.iter().all(Value::is_object))
        {
            return None;
        }
        let local_text = library()?;
        let local: Value = serde_json::from_str(&local_text).unwrap_or_else(|_| json!({}));
        let mut results = SearchProgress::new();
        results.receive(page, false);
        results.receive(local, true);
        Some(results.snapshot(query))
    }

    fn snapshot(&self, query: &str) -> Value {
        let mut input = self
            .library
            .as_ref()
            .and_then(|value| value["rows"].as_array())
            .cloned()
            .unwrap_or_default();
        if let Some(other) = self
            .online
            .as_ref()
            .and_then(|value| value["rows"].as_array())
        {
            input.extend(other.iter().cloned());
        }
        let (rows, sections) = music_results(&input, query);
        let mut extra = self
            .online
            .as_ref()
            .and_then(|value| value["extra"].as_object())
            .cloned()
            .unwrap_or_default();
        extra.insert("sections".into(), Value::Array(sections));
        let offline = self
            .online
            .as_ref()
            .or(self.library.as_ref())
            .and_then(|value| value["offline"].as_bool())
            .unwrap_or(false);
        json!({"rows":rows,"extra":Value::Object(extra),"offline":offline})
    }
}

/// The server has two speculative workers. Stop scanning as soon as both have a distinct
/// preview song, even when the source is a large playlist or album.
fn preview_warm_ids(rows: &[Value]) -> Vec<String> {
    let mut ids: Vec<String> = Vec::new();
    for row in rows {
        let Some(id) = row["id"]
            .as_str()
            .filter(|id| id.starts_with("yt:") && id.chars().count() > 3)
        else {
            continue;
        };
        if !is_song_row(row) || ids.iter().any(|existing| existing == id) {
            continue;
        }
        ids.push(id.to_owned());
        if ids.len() == 2 {
            break;
        }
    }
    ids
}

fn warm_previews(core: &Arc<NativeCore>, rows: &[Value]) {
    let ids = preview_warm_ids(rows);
    if ids.is_empty() {
        return;
    }
    let videos: Vec<String> = ids
        .into_iter()
        .filter_map(|id| {
            let video = id.strip_prefix("yt:")?.to_owned();
            let saved = core.setting(format!("library.video.{video}"), None).ok();
            (saved.as_deref() == Some("null")).then_some(video)
        })
        .collect();
    if videos.is_empty() {
        return;
    }
    let _ = core.api(
        "fetch".into(),
        "preview/warm".into(),
        "POST".into(),
        json!({"videoIds": videos}).to_string(),
    );
}

fn parse_page(text: &str) -> Result<Value, ()> {
    serde_json::from_str(text).map_err(|_| ())
}

/// Wrap a ranked snapshot with the same top-level fields as a catalog browse page.
fn ranked_page(mut snapshot: Value, pending: bool) -> Value {
    if !snapshot.is_object() {
        snapshot = json!({});
    }
    snapshot["title"] = json!("Search");
    snapshot["kind"] = json!("songs");
    if !snapshot["extra"].is_object() {
        snapshot["extra"] = json!({});
    }
    if pending {
        snapshot["extra"]["pending"] = json!(true);
    }
    snapshot
}

/// Keep the browse page shape, preserving raw provider extras such as resolved link
/// details, corrections and suggestions.
fn raw_page(mut page: Value, pending: bool) -> Value {
    if !page.is_object() {
        page = json!({});
    }
    page["title"] = json!("Search");
    if page["kind"].as_str().is_none() {
        page["kind"] = json!("songs");
    }
    if !page["offline"].is_boolean() {
        page["offline"] = json!(false);
    }
    if !page["extra"].is_object() {
        page["extra"] = json!({});
    }
    if pending {
        page["extra"]["pending"] = json!(true);
    }
    page
}

fn rows_of(data: &Value) -> Vec<Value> {
    data["rows"].as_array().cloned().unwrap_or_default()
}

#[derive(Clone, Copy)]
enum Source {
    Library,
    Saved,
    Live,
}

/// Load one search on a worker thread. Emits interim `Msg::Loaded` updates with
/// `extra.pending = true`, then a final `Msg::Loaded` without it. `Msg::LoadError` is
/// sent only when neither local, cached nor live source produced a page.
pub(super) fn load(
    core: Arc<NativeCore>,
    tx: relm4::Sender<Msg>,
    request: u64,
    query: String,
    filter: String,
) {
    let query = query.trim().to_owned();
    if is_youtube_link(&query) {
        match core.browse("Omnibar".into(), query.clone()) {
            Ok(text) => {
                let data = raw_page(parse_page(&text).unwrap_or_else(|_| json!({})), false);
                let rows = rows_of(&data);
                tx.emit(Msg::Loaded(request, "Search".to_string(), data));
                warm_previews(&core, &rows);
            }
            Err(_) => {
                tx.emit(Msg::LoadError(request, SEARCH_ERROR.to_string()));
            }
        }
        return;
    }
    if query.is_empty() {
        let page = match filter.as_str() {
            "library" => "Search",
            "youtube" => "New music",
            _ => "Omnibar",
        };
        match core.browse(page.into(), query) {
            Ok(text) => {
                let data = raw_page(parse_page(&text).unwrap_or_else(|_| json!({})), false);
                let rows = rows_of(&data);
                tx.emit(Msg::Loaded(request, "Search".to_string(), data));
                warm_previews(&core, &rows);
            }
            Err(_) => {
                tx.emit(Msg::LoadError(request, SEARCH_ERROR.to_string()));
            }
        }
        return;
    }
    match filter.as_str() {
        "library" => load_library(core, tx, request, query),
        "youtube" => load_youtube(core, tx, request, query),
        _ => load_all(core, tx, request, query),
    }
}

pub(super) fn refresh(
    core: Arc<NativeCore>,
    tx: relm4::Sender<Msg>,
    request: u64,
    query: String,
    filter: String,
    offline: bool,
) {
    if filter == "youtube" || is_youtube_link(&query) {
        return;
    }
    let cached = if filter == "library" {
        Some(r#"{"rows":[]}"#.to_owned())
    } else {
        core.cached_page("New music".into(), query.clone()).ok()
    };
    if let Some(mut data) = SearchProgress::refresh_library(&query, cached.as_deref(), || {
        core.browse("Search".into(), query.clone()).ok()
    }) {
        data["offline"] = json!(offline);
        tx.emit(Msg::Loaded(
            request,
            "Search".into(),
            ranked_page(data, false),
        ));
    }
}

fn load_library(core: Arc<NativeCore>, tx: relm4::Sender<Msg>, request: u64, query: String) {
    match core.browse("Search".into(), query.clone()) {
        Ok(text) => {
            let mut progress = SearchProgress::new();
            progress.receive(parse_page(&text).unwrap_or_else(|_| json!({})), true);
            let data = ranked_page(progress.snapshot(&query), false);
            let rows = rows_of(&data);
            tx.emit(Msg::Loaded(request, "Search".to_string(), data));
            warm_previews(&core, &rows);
        }
        Err(_) => {
            tx.emit(Msg::LoadError(request, LIBRARY_ERROR.to_string()));
        }
    }
}

/// Fetch-only results keep the provider's row and section order. A saved complete
/// provider page is shown while the live response loads, and a provisional order is
/// retried once for the final one.
fn load_youtube(core: Arc<NativeCore>, tx: relm4::Sender<Msg>, request: u64, query: String) {
    let cached = core
        .cached_page("New music".into(), query.clone())
        .ok()
        .and_then(|text| parse_page(&text).ok())
        .filter(|page| page["rows"].as_array().is_some_and(|rows| !rows.is_empty()))
        .map(|page| raw_page(page, true));
    if let Some(page) = cached.as_ref() {
        tx.emit(Msg::Loaded(request, "Search".to_string(), page.clone()));
    }
    let live = match core.browse("New music".into(), query.clone()) {
        Ok(text) => parse_page(&text).unwrap_or_else(|_| json!({})),
        Err(_) => {
            if let Some(mut page) = cached.clone() {
                page["offline"] = json!(true);
                if let Some(extra) = page["extra"].as_object_mut() {
                    extra.remove("pending");
                }
                let rows = rows_of(&page);
                tx.emit(Msg::Loaded(request, "Search".to_string(), page));
                warm_previews(&core, &rows);
            } else {
                tx.emit(Msg::LoadError(request, SEARCH_ERROR.to_string()));
            }
            return;
        }
    };
    let pending = live["extra"]["searchOrderPending"].as_bool() == Some(true);
    if !pending {
        let data = raw_page(live, false);
        let rows = rows_of(&data);
        tx.emit(Msg::Loaded(request, "Search".to_string(), data));
        warm_previews(&core, &rows);
        return;
    }
    // A provisional live page must not displace a complete saved order.
    let keep_cached = cached.is_some();
    if !keep_cached {
        tx.emit(Msg::Loaded(
            request,
            "Search".to_string(),
            raw_page(live.clone(), true),
        ));
    }
    let retry = core
        .browse("New music".into(), query)
        .ok()
        .and_then(|text| parse_page(&text).ok())
        .filter(|page| {
            page["rows"].as_array().is_some_and(|rows| !rows.is_empty())
                && page["extra"]["searchOrderPending"].as_bool() != Some(true)
                && page["offline"].as_bool() != Some(true)
        });
    let mut data = match retry {
        Some(page) => raw_page(page, false),
        None if keep_cached => cached.unwrap(),
        None => raw_page(live, false),
    };
    if let Some(extra) = data["extra"].as_object_mut() {
        extra.remove("pending");
    }
    let rows = rows_of(&data);
    tx.emit(Msg::Loaded(request, "Search".to_string(), data));
    warm_previews(&core, &rows);
}

fn load_all(core: Arc<NativeCore>, tx: relm4::Sender<Msg>, request: u64, query: String) {
    let mut failed = false;
    let mut warm_rows: Vec<Value> = Vec::new();
    std::thread::scope(|scope| {
        let (sender, receiver) = mpsc::channel::<(Source, Result<Value, ()>)>();
        {
            let s = sender.clone();
            let core = core.clone();
            let query = query.clone();
            scope.spawn(move || {
                let result = core
                    .browse("Search".into(), query)
                    .map_err(|_| ())
                    .and_then(|text| parse_page(&text));
                let _ = s.send((Source::Library, result));
            });
        }
        {
            let s = sender.clone();
            let core = core.clone();
            let query = query.clone();
            scope.spawn(move || {
                let result = core
                    .cached_page("New music".into(), query)
                    .map_err(|_| ())
                    .and_then(|text| parse_page(&text));
                let _ = s.send((Source::Saved, result));
            });
        }
        {
            let s = sender.clone();
            let core = core.clone();
            let query = query.clone();
            scope.spawn(move || {
                let result = core
                    .browse("New music".into(), query)
                    .map_err(|_| ())
                    .and_then(|text| parse_page(&text));
                let _ = s.send((Source::Live, result));
            });
        }
        drop(sender);
        let mut progress = SearchProgress::new();
        let mut done = 0usize;
        let mut final_emitted = false;
        for (source, result) in receiver {
            done += 1;
            let accepted = match (source, result) {
                (Source::Library, Ok(value)) => {
                    progress.receive(value, true);
                    true
                }
                (Source::Saved, Ok(value)) => progress.receive_cached(&value),
                (Source::Live, Ok(value)) => {
                    progress.receive(value, false);
                    true
                }
                _ => false,
            };
            if accepted {
                let finished = done == 3 && !progress.order_pending;
                let data = ranked_page(progress.snapshot(&query), !finished);
                if finished {
                    final_emitted = true;
                    warm_rows = rows_of(&data);
                }
                tx.emit(Msg::Loaded(request, "Search".to_string(), data));
            }
        }
        if !final_emitted {
            if progress.order_pending {
                let completed = progress.finish_order(&query, || {
                    core.browse("New music".into(), query.clone()).ok()
                });
                let snapshot = completed.unwrap_or_else(|| progress.snapshot(&query));
                let data = ranked_page(snapshot, false);
                warm_rows = rows_of(&data);
                tx.emit(Msg::Loaded(request, "Search".to_string(), data));
            } else if progress.library.is_none() && progress.online.is_none() {
                tx.emit(Msg::LoadError(request, SEARCH_ERROR.to_string()));
                failed = true;
            } else {
                let data = ranked_page(progress.snapshot(&query), false);
                warm_rows = rows_of(&data);
                tx.emit(Msg::Loaded(request, "Search".to_string(), data));
            }
        }
    });
    if !failed {
        warm_previews(&core, &warm_rows);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn ids(rows: &Value) -> Vec<String> {
        rows.as_array()
            .unwrap()
            .iter()
            .filter_map(|row| row["id"].as_str().map(str::to_owned))
            .collect()
    }

    #[test]
    fn youtube_links_match_search_logic() {
        for link in [
            "https://www.youtube.com/watch?v=abc123",
            "youtu.be/abc123",
            "youtube.com/shorts/xyz",
            "https://music.youtube.com/playlist?list=PL1",
            "https://www.youtube.com/playlist?list=PL2",
            "https://music.youtube.com/browse/MPRE1",
            " youtube.com/watch?v=abc ",
        ] {
            assert!(is_youtube_link(link), "{link}");
        }
        for text in [
            "",
            "   ",
            "Daft Punk",
            "youtube.com/feed/trending",
            "https://www.youtube.com/watch?v=",
            "https://example.invalid/watch?v=abc",
            "https://www.youtube.com",
            "mailto:someone@example.invalid",
        ] {
            assert!(!is_youtube_link(text), "{text}");
        }
    }

    #[test]
    fn preview_warm_ids_are_bounded_distinct_and_song_only() {
        let rows = vec![
            json!({"id":"saved"}),
            json!({"id":"yt:first"}),
            json!({"id":"yt:first"}),
            json!({"id":"yt:"}),
            json!({"id":"yt:album","browseKind":"albums"}),
            json!({"id":"yt:second"}),
            json!({"id":"yt:third"}),
        ];
        assert_eq!(preview_warm_ids(&rows), ["yt:first", "yt:second"]);
        assert!(preview_warm_ids(&[
            json!({"id":"saved"}),
            json!({"id":"yt:album","browseKind":"albums"})
        ])
        .is_empty());
        assert!(preview_warm_ids(&[]).is_empty());
    }

    #[test]
    fn saved_recording_uses_source_video_id_and_keeps_distinct_video() {
        let album_id = "album123456";
        let video_id = "video123456";
        let saved = json!({"id":"saved","title":"Huis Clos","artist":"MEMODEMO",
                           "duration":199,"sourceVideoId":album_id,"suffix":"m4a"});
        let video = json!({"id":format!("yt:{video_id}"),"title":"Huis Clos","artist":"MEMODEMO",
                           "duration":200,"searchRank":0});
        let album = json!({"id":format!("yt:{album_id}"),"title":"Huis Clos","artist":"MEMODEMO",
                           "duration":200,"searchRank":1});
        for local_first in [true, false] {
            let mut progress = SearchProgress::new();
            let local = json!({"rows":[saved.clone()]});
            let online = json!({"rows":[video.clone(), album.clone()]});
            if local_first {
                progress.receive(local, true);
                progress.receive(online, false);
            } else {
                progress.receive(online, false);
                progress.receive(local, true);
            }
            let snapshot = progress.snapshot("Huis Clos MEMODEMO");
            assert_eq!(
                ids(&snapshot["rows"]),
                [format!("yt:{video_id}"), "saved".to_string()]
            );
            let rows = snapshot["rows"].as_array().unwrap();
            assert_eq!(rows.last().unwrap()["sourceVideoId"], album_id);
            assert_eq!(rows.last().unwrap()["suffix"], "m4a");
        }
        let video = json!({"id":format!("yt:{video_id}"),"title":"Huis Clos","artist":"MEMODEMO",
                           "duration":200,"searchRank":1});
        let album = json!({"id":format!("yt:{album_id}"),"title":"Huis Clos","artist":"MEMODEMO",
                           "duration":200,"searchRank":0});
        let (rows, _) = music_results(&[saved, video, album], "Huis Clos MEMODEMO");
        assert_eq!(
            ids(&Value::Array(rows)),
            ["saved".to_string(), format!("yt:{video_id}")]
        );
    }

    #[test]
    fn duration_fallback_dedups_only_within_two_seconds() {
        let saved = json!({"id":"saved","title":"Love","artist":"Musiq","duration":304});
        let matching = json!({"id":"yt:match","title":"Love","artist":"Musiq",
                              "duration":305,"searchRank":0});
        let live = json!({"id":"yt:live","title":"Love (Live)","artist":"Musiq",
                          "duration":346,"searchRank":1});
        let mut progress = SearchProgress::new();
        progress.receive(json!({"rows":[matching, live]}), false);
        progress.receive(json!({"rows":[saved]}), true);
        let snapshot = progress.snapshot("Love");
        assert_eq!(ids(&snapshot["rows"]), ["saved", "yt:live"]);
    }

    #[test]
    fn unified_results_prefer_exact_songs_and_keep_different_versions() {
        let rows = vec![
            json!({"id":"library","title":"Love (Live)","artist":"Musiq Soulchild","duration":303}),
            json!({"id":"al","title":"Love","browseKind":"albums"}),
            json!({"id":"yt:studio","title":"Love","artist":"Musiq Soulchild","duration":305}),
            json!({"id":"yt:live","title":"Love (Live)","artist":"Musiq Soulchild","duration":304}),
            json!({"id":"yt:other","title":"Love (Live)","artist":"Musiq Soulchild","duration":240}),
        ];
        let (rows, sections) = music_results(&rows, "love musiq soulchild");
        assert_eq!(
            ids(&Value::Array(rows)),
            ["yt:studio", "library", "yt:other", "al"]
        );
        let starts: Vec<u64> = sections
            .iter()
            .map(|section| section["start"].as_u64().unwrap())
            .collect();
        assert_eq!(starts, [0, 3]);
    }

    #[test]
    fn mixed_ranking_survives_the_merge_and_dedups_saved_recording() {
        let local = json!({"rows":[
            {"id":"saved","title":"Around the World","artist":"Daft Punk","duration":429},
            {"id":"another","title":"Daft Punk","artist":"Pentatonix"}
        ]});
        let online = json!({"rows":[
            {"id":"yt:other","title":"One More Time","artist":"Daft Punk","searchRank":3},
            {"id":"yt:match","title":"Around the World","artist":"Daft Punk",
             "duration":430,"searchRank":1},
            {"id":"yt:extra","title":"Something About Us","artist":"Daft Punk"},
            {"id":"release","title":"Discovery","browseKind":"newAlbums","searchRank":2},
            {"id":"ytartist:duo","title":"Daft Punk","browseKind":"artists","searchRank":0}
        ]});
        for local_first in [true, false] {
            let mut progress = SearchProgress::new();
            if local_first {
                progress.receive(local.clone(), true);
                progress.receive(online.clone(), false);
            } else {
                progress.receive(online.clone(), false);
                progress.receive(local.clone(), true);
            }
            let snapshot = progress.snapshot("Daft Punk");
            let expected = [
                "ytartist:duo",
                "saved",
                "release",
                "yt:other",
                "another",
                "yt:extra",
            ];
            assert_eq!(ids(&snapshot["rows"]), expected);
            let sections = snapshot["extra"]["sections"].as_array().unwrap();
            assert_eq!(sections[0]["title"], "");
            assert_eq!(sections[0]["start"], 0);
            assert_eq!(sections[0]["count"], 4);
            assert_eq!(
                preview_warm_ids(snapshot["rows"].as_array().unwrap()),
                ["yt:other", "yt:extra"]
            );
        }
    }

    #[test]
    fn late_mixed_order_retries_once_and_keeps_saved_artist() {
        let partial = json!({
            "extra":{"searchOrderPending":true},
            "rows":[{"id":"yt:one","title":"One"}]
        });
        let artist = json!({
            "id":"ytartist:artist","name":"Artist",
            "browseKind":"artists","searchRank":0
        });
        let ranked = json!({
            "rows":[artist, {"id":"yt:one","title":"One","searchRank":1}]
        });
        for saved_first in [true, false] {
            let mut progress = SearchProgress::new();
            if saved_first {
                assert!(progress.receive_cached(&ranked));
            }
            progress.receive(partial.clone(), false);
            assert!(progress.order_pending);
            let visible = progress.snapshot("Artist");
            assert_eq!(
                ids(&visible["rows"]).first().map(String::as_str),
                Some(if saved_first {
                    "ytartist:artist"
                } else {
                    "yt:one"
                })
            );
            if !saved_first {
                assert!(progress.receive_cached(&ranked));
            }
            progress.receive(json!({"rows":[{"id":"local","title":"Saved track"}]}), true);
            let finished = progress
                .finish_order("Artist", || Some(ranked.to_string()))
                .expect("late complete order");
            assert_eq!(
                ids(&finished["rows"]),
                ["ytartist:artist", "yt:one", "local"]
            );
            let mut called = false;
            assert!(progress
                .finish_order("Artist", || {
                    called = true;
                    Some(ranked.to_string())
                })
                .is_none());
            assert!(!called);
        }
        let mut stalled = SearchProgress::new();
        stalled.receive(partial.clone(), false);
        assert!(stalled
            .finish_order("Artist", || Some(partial.to_string()))
            .is_none());
        let mut called = false;
        assert!(stalled
            .finish_order("Artist", || {
                called = true;
                Some(partial.to_string())
            })
            .is_none());
        assert!(!called);
        assert_eq!(
            ids(&stalled.snapshot("Artist")["rows"])
                .first()
                .map(String::as_str),
            Some("yt:one")
        );
    }

    #[test]
    fn cached_order_appears_first_and_never_replaces_newer_results() {
        let cached = json!({"rows":[{"id":"yt:old","title":"Old"}]});
        let mut progress = SearchProgress::new();
        assert!(!progress.receive_cached(&json!({})));
        assert!(progress.receive_cached(&cached));
        let snapshot = progress.snapshot("Old");
        assert_eq!(
            ids(&snapshot["rows"]).first().map(String::as_str),
            Some("yt:old")
        );
        progress.receive(json!({"rows":[]}), false);
        assert!(!progress.receive_cached(&cached));
        assert!(progress.snapshot("Old")["rows"]
            .as_array()
            .unwrap()
            .is_empty());
    }

    #[test]
    fn refreshing_after_a_save_keeps_cached_ranks_and_replaces_recording() {
        let reads = std::cell::Cell::new(0);
        assert!(SearchProgress::refresh_library("Musiq", Some("null"), || {
            reads.set(reads.get() + 1);
            Some(json!({}).to_string())
        })
        .is_none());
        assert_eq!(reads.get(), 0);
        let cached = json!({
            "rows":[
                {"id":"ytartist:one","title":"Musiq","browseKind":"artists","searchRank":0},
                {"id":"yt:a","title":"Love","artist":"Musiq","duration":304,"searchRank":1},
                {"id":"record","title":"Album","browseKind":"newAlbums","searchRank":2}
            ],
            "extra":{"correction":"Musiq Soulchild"}
        })
        .to_string();
        let merged = SearchProgress::refresh_library("Musiq", Some(cached.as_str()), || {
            reads.set(reads.get() + 1);
            Some(
                json!({"rows":[{"id":"local","title":"Love","artist":"Musiq","duration":304}]})
                    .to_string(),
            )
        })
        .expect("merged library refresh");
        assert_eq!(reads.get(), 1);
        assert_eq!(ids(&merged["rows"]), ["ytartist:one", "local", "record"]);
        assert_eq!(merged["extra"]["correction"], "Musiq Soulchild");
    }

    #[test]
    fn progressive_search_prefers_saved_recording_in_either_order() {
        let local = json!({"rows":[{"id":"saved","title":"Love","artist":"Musiq","duration":304}]});
        let remote = json!({
            "rows":[
                {"id":"yt:match","title":"Love","artist":"Musiq","duration":304},
                {"id":"yt:live","title":"Love (Live)","artist":"Musiq","duration":346}
            ],
            "extra":{"correction":"Love Musiq"}
        });
        for local_first in [true, false] {
            let mut progress = SearchProgress::new();
            if local_first {
                progress.receive(local.clone(), true);
            } else {
                progress.receive(remote.clone(), false);
            }
            let initial = progress.snapshot("Love");
            assert_eq!(
                ids(&initial["rows"]),
                if local_first {
                    vec!["saved".to_string()]
                } else {
                    vec!["yt:match".to_string(), "yt:live".to_string()]
                }
            );
            if local_first {
                progress.receive(remote.clone(), false);
            } else {
                progress.receive(local.clone(), true);
            }
            let merged = progress.snapshot("Love");
            assert_eq!(ids(&merged["rows"]), ["saved", "yt:live"]);
            assert_eq!(merged["extra"]["correction"], "Love Musiq");
        }
    }

    #[test]
    fn followed_artist_appears_once_at_its_online_rank() {
        let rows = vec![
            json!({"id":"ytartist:one","name":"A","browseKind":"artists","starred":"saved"}),
            json!({"id":"yt:track","title":"A","searchRank":1}),
            json!({"id":"ytartist:one","title":"A","browseKind":"artists","searchRank":0}),
            json!({"id":"ytartist:two","title":"A","browseKind":"artists","searchRank":2}),
        ];
        let (rows, _) = music_results(&rows, "A");
        let value = Value::Array(rows);
        assert_eq!(ids(&value), ["ytartist:one", "yt:track", "ytartist:two"]);
        assert_eq!(value[0]["starred"], "saved");
    }

    #[test]
    fn offline_search_keeps_library_matches() {
        let mut progress = SearchProgress::new();
        progress.receive(
            json!({"offline":true,"rows":[
                {"id":"song","title":"The Sweet Escape","artist":"Gwen Stefani"},
                {"id":"album","title":"Love. Angel. Music. Baby.","browseKind":"albums"}
            ]}),
            true,
        );
        let snapshot = progress.snapshot("love angel music baby");
        assert_eq!(snapshot["offline"], true);
        assert_eq!(
            ids(&snapshot["rows"]).first().map(String::as_str),
            Some("album")
        );
        assert_eq!(snapshot["rows"].as_array().unwrap().len(), 2);
        let (rows, sections) = music_results(&[], "missing");
        assert!(rows.is_empty());
        assert!(sections.is_empty());
    }
}
