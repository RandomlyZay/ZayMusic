//! Mixed omnibar results and common playable-row filtering.
use crate::{
    catalog::{list, preview},
    err,
    model::Song,
    NativeCore, Result,
};
use serde_json::{json, Value};
use std::{
    cmp::Reverse,
    collections::{HashMap, HashSet},
};
use unicode_normalization::UnicodeNormalization;

fn normalize(s: &str) -> String {
    s.nfd()
        .filter(|c| !('\u{0300}'..='\u{036f}').contains(c))
        .collect::<String>()
        .to_lowercase()
        .split(|c: char| !c.is_alphanumeric())
        .filter(|word| !word.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}

fn names(row: &Value) -> (String, String) {
    let name = row["title"].as_str().or(row["name"].as_str()).unwrap_or("");
    let primary = normalize(name);
    let artist = normalize(row["artist"].as_str().unwrap_or(""));
    let combined = format!("{artist} {primary}").trim().to_owned();
    (primary, combined)
}

fn relevance(primary: &str, combined: &str, q: &str) -> usize {
    let artist = combined.strip_suffix(primary).unwrap_or("").trim_end();
    if combined == q
        || q.strip_prefix(primary)
            .is_some_and(|rest| !artist.is_empty() && rest.strip_prefix(' ') == Some(artist))
    {
        150
    } else if primary == q {
        125
    } else if primary.starts_with(q) {
        90
    } else if primary.contains(q) {
        65
    } else if combined.contains(q) {
        25
    } else {
        q.split_whitespace()
            .filter(|word| combined.contains(word))
            .count()
            .min(24)
    }
}

pub fn rank_library(rows: &mut [Value], query: &str) {
    let q = normalize(query);
    rows.sort_by_cached_key(|row| {
        let (primary, combined) = names(row);
        Reverse(relevance(&primary, &combined, &q))
    });
}

// Compute the keys before taking the catalog lock. Saved albums/artists carry
// richer metadata, but a song's unsaved album or artist should be findable too.
pub(crate) struct SearchEntry {
    kind: usize,
    id: String,
    primary: String,
    combined: String,
    body: String,
}

pub(crate) fn search_entries(snapshot: &Value) -> Vec<SearchEntry> {
    // Keep source playlists playable without presenting their unsaved tracks
    // or inferred albums and artists as "In your library".
    let streams: HashSet<_> = snapshot["listenLater"]["streamOnlyIds"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str)
        .collect();
    let mut entries = Vec::new();
    let mut seen = HashSet::new();
    let mut add = |kind: usize, row: &Value| {
        let Some(id) = row["id"].as_str().filter(|id| !id.is_empty()) else {
            return;
        };
        if !seen.insert((kind, id.to_owned())) {
            return;
        }
        let (primary, combined) = names(row);
        entries.push(SearchEntry {
            kind,
            id: id.into(),
            primary,
            combined,
            body: row.to_string(),
        });
    };
    for (kind, field) in ["songs", "albums", "artists"].iter().enumerate() {
        for row in snapshot[field].as_array().into_iter().flatten() {
            if kind != 0 || !streams.contains(row["id"].as_str().unwrap_or("")) {
                add(kind, row);
            }
        }
    }
    for song in snapshot["songs"].as_array().into_iter().flatten() {
        if streams.contains(song["id"].as_str().unwrap_or("")) {
            continue;
        }
        if song["album"].is_string() {
            add(
                1,
                &json!({"id":song["albumId"],"name":song["album"],"artist":song["artist"],
                            "artistId":song["artistId"],"coverArt":song["coverArt"]}),
            );
        }
        if song["artist"].is_string() {
            add(2, &json!({"id":song["artistId"],"name":song["artist"]}));
        }
    }
    entries
}

pub(crate) fn write_search_index(
    tx: &rusqlite::Transaction,
    entries: Vec<SearchEntry>,
) -> rusqlite::Result<()> {
    tx.execute_batch("CREATE TABLE IF NOT EXISTS library_search(
        kind INTEGER NOT NULL, id TEXT NOT NULL, name TEXT NOT NULL, terms TEXT NOT NULL, body TEXT NOT NULL
    ); DELETE FROM library_search;")?;
    let mut insert = tx.prepare("INSERT INTO library_search VALUES (?1,?2,?3,?4,?5)")?;
    for row in entries {
        insert.execute(rusqlite::params![
            row.kind,
            row.id,
            row.primary,
            row.combined,
            row.body
        ])?;
    }
    Ok(())
}

// Limit only interactive results, after ranking all matches. The Songs page
// and artist credits still enumerate the complete library.
const LIMITS: [usize; 3] = [50, 20, 20];
const FIELDS: [&str; 3] = ["song", "album", "artist"];

impl NativeCore {
    fn indexed_search(&self, query: &str) -> Result<Option<Value>> {
        let removed = self.removed_ids()?;
        let q = normalize(query).replace(" by ", " ");
        let words: Vec<_> = q.split_whitespace().collect();
        let longest = words
            .iter()
            .max_by_key(|word| word.len())
            .copied()
            .unwrap_or("");
        let mut hits: [Vec<_>; 3] = Default::default();
        let mut out = json!({"song":[],"album":[],"artist":[]});
        let db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let failure = |_| err("Invalid search index");
        if !db.table_exists(None, "library_search").map_err(failure)? {
            return Ok(None);
        }
        if words.is_empty() {
            return Ok(Some(out));
        }
        // Match against compact pre-folded text. Read full JSON only for winners.
        let mut sql = db
            .prepare("SELECT rowid,kind,id,name,terms FROM library_search WHERE instr(terms,?1)>0")
            .map_err(failure)?;
        let mut found = sql.query([longest]).map_err(failure)?;
        while let Some(row) = found.next().map_err(failure)? {
            let kind: usize = row.get(1).map_err(failure)?;
            let text = |i: usize| {
                row.get_ref(i)
                    .ok()
                    .and_then(|s| s.as_str().ok())
                    .unwrap_or("")
            };
            let terms = text(4);
            if kind >= hits.len()
                || (kind == 0 && removed.contains(text(2)))
                || !words.iter().all(|word| terms.contains(word))
            {
                continue;
            }
            hits[kind].push((
                Reverse(relevance(text(3), terms, &q)),
                row.get::<_, i64>(0).map_err(failure)?,
            ));
        }
        let mut read = db
            .prepare("SELECT body FROM library_search WHERE rowid=?1")
            .map_err(failure)?;
        for (i, mut rows) in hits.into_iter().enumerate() {
            rows.sort_unstable();
            for (_, id) in rows.into_iter().take(LIMITS[i]) {
                let body: String = read.query_row([id], |row| row.get(0)).map_err(failure)?;
                out[FIELDS[i]]
                    .as_array_mut()
                    .unwrap()
                    .push(serde_json::from_str(&body).map_err(|_| err("Invalid search result"))?);
            }
        }
        Ok(Some(out))
    }
}

fn search_ranks(value: &Value) -> HashMap<(&'static str, String), usize> {
    let mut ranks = HashMap::new();
    for (index, entry) in value.as_array().into_iter().flatten().enumerate() {
        let kind = match entry["type"].as_str() {
            Some("song") => "song",
            Some("artist") => "artist",
            Some("album") => "album",
            _ => continue,
        };
        let Some(id) = entry["id"].as_str().filter(|id| !id.is_empty()) else {
            continue;
        };
        ranks.entry((kind, id.to_owned())).or_insert(index);
    }
    ranks
}

fn search_rank(
    ranks: &HashMap<(&'static str, String), usize>,
    kind: &'static str,
    id: &str,
) -> Option<usize> {
    ranks.get(&(kind, id.to_owned())).copied()
}

fn online_artists(
    value: &Value,
    ranks: &HashMap<(&'static str, String), usize>,
    followed: &[Value],
) -> Vec<Value> {
    let mut rows = vec![];
    let mut seen = HashSet::new();
    for artist in value.as_array().into_iter().flatten() {
        let Some(browse) = artist["browseId"].as_str() else {
            continue;
        };
        let id = format!("ytartist:{browse}");
        if !crate::catalog::is_remote_artist(&id) || !seen.insert(id.clone()) {
            continue;
        }
        let Some(name) = artist["name"]
            .as_str()
            .map(str::trim)
            .filter(|name| !name.is_empty())
        else {
            continue;
        };
        let mut row = json!({
            "id": id,
            "browseId": browse,
            "name": name,
            "title": name,
            "browseKind": "artists",
            "remote": true,
            "artworkUrl": artist["thumbnails"]
                .as_array()
                .and_then(|thumbnails| thumbnails.last())
                .map(|thumbnail| thumbnail["url"].clone())
                .unwrap_or(Value::Null),
        });
        if let Some(rank) = search_rank(ranks, "artist", browse) {
            row["searchRank"] = json!(rank);
        }
        if let Some(saved) = followed
            .iter()
            .find(|candidate| candidate["id"].as_str() == Some(id.as_str()))
        {
            row["starred"] = if saved["starred"].is_null() {
                json!(true)
            } else {
                saved["starred"].clone()
            };
        }
        rows.push(row);
    }
    rows
}

pub(crate) fn playable(value: Value) -> Result<Vec<Song>> {
    let Value::Array(rows) = value else {
        return Err(err("Invalid song list"));
    };
    rows.into_iter()
        .filter(|s| s["browseKind"].as_str().is_none_or(|kind| kind == "songs"))
        .map(|s| serde_json::from_value(s).map_err(|_| err("Invalid song")))
        .collect()
}
impl NativeCore {
    /// Page each result type independently; a large library must not disappear after 500 songs.
    pub(crate) fn library_search(&self, query: &str, songs_only: bool) -> Result<Value> {
        self.server_search(query, songs_only, false)
    }
    fn server_search(&self, query: &str, songs_only: bool, first_page: bool) -> Result<Value> {
        const BATCH: usize = 40;
        let mut result = json!({"song":[],"album":[],"artist":[]});
        let mut offsets = [0usize; 3];
        let mut done = [false, songs_only, songs_only];
        let mut seen: [HashSet<String>; 3] = Default::default();
        while done.iter().any(|finished| !finished) {
            let text = self.api(
                "rest".into(),
                "search3".into(),
                "GET".into(),
                json!({
                    "query":query,
                    "songCount":if done[0]{0}else{BATCH},"songOffset":offsets[0],
                    "albumCount":if done[1]{0}else{BATCH},"albumOffset":offsets[1],
                    "artistCount":if done[2]{0}else{BATCH},"artistOffset":offsets[2]
                })
                .to_string(),
            )?;
            let value: Value =
                serde_json::from_str(&text).map_err(|_| err("Invalid search response"))?;
            for (i, field) in FIELDS.iter().enumerate() {
                if done[i] {
                    continue;
                }
                let batch = list(&value["searchResult3"][field]);
                let count = batch.len();
                let mut added = 0;
                for row in batch {
                    let key = row["id"]
                        .as_str()
                        .map(str::to_owned)
                        .unwrap_or_else(|| row.to_string());
                    if seen[i].insert(key) {
                        result[field].as_array_mut().unwrap().push(row);
                        added += 1;
                    }
                }
                offsets[i] += count;
                // Also tolerate a server that ignores offsets, without looping forever.
                done[i] = first_page || count < BATCH || added == 0;
            }
        }
        let removed = self.removed_ids()?;
        if let Some(songs) = result["song"].as_array_mut() {
            songs.retain(|song| !removed.contains(song["id"].as_str().unwrap_or("")));
        }
        Ok(result)
    }
    pub(crate) fn search_catalog(&self, page: &str, query: &str) -> Result<Value> {
        let interactive = matches!(page, "Search" | "Omnibar");
        let indexed = if interactive {
            self.indexed_search(query)?
        } else {
            None
        };
        let local = indexed.is_some();
        let mut rows = vec![];
        let mut sections = vec![];
        let mut extra = json!({});
        let mut successes = 0;
        let mut append = |title: &str, mut values: Vec<Value>, kind: &str| {
            if !local
                && matches!(title, "In your library" | "Albums" | "Artists")
                && ["songs", "albums", "artists"].contains(&kind)
            {
                rank_library(&mut values, query);
            }
            if values.is_empty() {
                return;
            }
            let id = match title {
                "In your library" => "librarySongs",
                "Albums" => "libraryAlbums",
                "Artists" => "libraryArtists",
                "New music" => "newSongs",
                "New albums" => "newAlbums",
                "New artists" => "newArtists",
                _ => "newAlbums",
            };
            sections.push(json!({"id":id,"title":title,"start":rows.len(),"count":values.len()}));
            for mut value in values {
                if kind != "songs" {
                    value["browseKind"] = json!(kind);
                    value["title"] = value["name"]
                        .as_str()
                        .or(value["title"].as_str())
                        .unwrap_or("")
                        .into();
                }
                rows.push(value);
            }
        };
        if page != "New music" {
            let library = indexed
                .map(Ok)
                .unwrap_or_else(|| self.server_search(query, page == "Songs", interactive));
            if let Ok(v) = library {
                successes += 1;
                append("In your library", list(&v["song"]), "songs");
                if page != "Songs" {
                    append("Albums", list(&v["album"]), "albums");
                    append("Artists", list(&v["artist"]), "artists");
                }
            }
        }
        if page != "Search" && page != "Songs" && !query.trim().is_empty() {
            if let Ok(text) = self.api(
                "fetch".into(),
                "search".into(),
                "GET".into(),
                json!({"q":query,"limit":50,"source":"all"}).to_string(),
            ) {
                let v: Value =
                    serde_json::from_str(&text).map_err(|_| err("Invalid search response"))?;
                successes += 1;
                // Candidates, albums and artists cross the bridge in rows; higher
                // ranked rows carry their first position in searchOrder.
                extra = json!({"correction":v["correction"],"suggestions":v["suggestions"]});
                let ranks = search_ranks(&v["searchOrder"]);
                let mut songs = vec![];
                for candidate in list(&v["candidates"]) {
                    let mut song = preview(&candidate);
                    if let Some(rank) = candidate["videoId"]
                        .as_str()
                        .filter(|id| !id.is_empty())
                        .and_then(|id| search_rank(&ranks, "song", id))
                    {
                        song["searchRank"] = json!(rank);
                    }
                    songs.push(song);
                }
                append("New music", songs, "songs");
                let albums = list(&v["albums"])
                    .into_iter()
                    .map(|mut a| {
                        a["id"] = a["browseId"].clone();
                        a["artworkUrl"] = a["thumbnails"]
                            .as_array()
                            .and_then(|t| t.last())
                            .map(|t| t["url"].clone())
                            .unwrap_or(Value::Null);
                        if let Some(rank) = a["browseId"]
                            .as_str()
                            .and_then(|id| search_rank(&ranks, "album", id))
                        {
                            a["searchRank"] = json!(rank);
                        }
                        a
                    })
                    .collect();
                append("New albums", albums, "newAlbums");
                let followed = self.followed_artists();
                let artists = online_artists(&v["artists"], &ranks, &followed);
                if !artists.is_empty() {
                    self.remember_remote_artists(&artists);
                }
                append("New artists", artists, "artists");
            }
        }
        if successes == 0 {
            return Err(err("Search unavailable"));
        }
        extra["sections"] = json!(sections);
        Ok(json!({"rows":rows,"extra":extra}))
    }
}

#[test]
fn listen_later_does_not_populate_library_search() {
    let entries = search_entries(&json!({
        "songs": [{"id":"later","albumId":"album","album":"Stream","artistId":"artist","artist":"New"},
                  {"id":"saved","title":"Saved"}],
        "listenLater":{"streamOnlyIds":["later"]}
    }));
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].id, "saved");
}
