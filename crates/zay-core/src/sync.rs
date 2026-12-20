//! Persist the same pages a live browse would return, including never-opened labels.
use crate::{catalog::list, err, NativeCore, Result};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

impl NativeCore {
    pub(crate) fn removed_ids(&self) -> Result<HashSet<String>> {
        let text = self.setting("library.removed".into(), None)?;
        if text == "null" {
            return Ok(HashSet::new());
        }
        serde_json::from_str(&text).map_err(|_| err("Cannot read removed songs"))
    }

    pub(crate) fn attach(&self, endpoint: &str, data: Value) -> Result<String> {
        if self.sync_labels {
            self.api(
                "fetch".into(),
                "library/attach".into(),
                "POST".into(),
                json!({"endpoint":endpoint,"data":data}).to_string(),
            )
        } else {
            self.api(
                "rest".into(),
                endpoint.into(),
                "POST".into(),
                data.to_string(),
            )
        }
    }

    pub(crate) fn detach(&self, command: Value) -> Result<Value> {
        let response = self.api(
            "fetch".into(),
            "library/detach".into(),
            "POST".into(),
            command.to_string(),
        )?;
        let value: Value =
            serde_json::from_str(&response).map_err(|_| err("Invalid removal response"))?;
        let mut removed = self.removed_ids()?;
        for id in list(&value["removedIds"]) {
            if let Some(s) = id.as_str() {
                removed.insert(s.to_owned());
            }
        }
        self.setting("library.removed".into(), Some(json!(removed).to_string()))?;
        Ok(value)
    }
}

#[uniffi::export]
impl NativeCore {
    pub fn cache_library(&self, snapshot_json: String) -> Result<()> {
        self.cache_library_if_current(snapshot_json, None, || true)
    }
}

impl NativeCore {
    /// Commit the full client snapshot and every derived page in one transaction.
    /// An edit that supersedes the read during indexing rolls back all of them.
    /// The predicate runs under the catalog lock and must not call back into the core.
    pub fn cache_library_if_current(
        &self,
        snapshot_json: String,
        snapshot_key: Option<&str>,
        current: impl Fn() -> bool,
    ) -> Result<()> {
        let snapshot: Value =
            serde_json::from_str(&snapshot_json).map_err(|_| err("Invalid library"))?;
        let mut pages = Vec::new();
        let mut tracks = HashMap::new();
        let mut albums: HashMap<&str, Vec<&Value>> = HashMap::new();
        let mut liked = vec![];
        for key in ["labels", "albums", "songs", "removed"] {
            if !snapshot[key].is_array() {
                return Err(err("Incomplete library"));
            }
        }
        for track in snapshot["songs"].as_array().unwrap() {
            let id = track["id"].as_str().ok_or_else(|| err("Missing song"))?;
            tracks.insert(id, track);
            if let Some(album) = track["albumId"].as_str() {
                albums.entry(album).or_default().push(track);
            }
            if track["starred"].is_string() {
                liked.push(track);
            }
        }
        liked.sort_by_key(|s| std::cmp::Reverse(s["starred"].as_str()));
        let mut items = vec![
            json!({"id":"liked","name":"Liked Songs","browseKind":"liked","songCount":liked.len()}),
        ];
        let mut labels = vec![];
        for (field, kind) in [
            ("labels", "playlists"),
            ("albums", "albums"),
            ("artists", "artists"),
        ] {
            for mut item in list(&snapshot[field]) {
                let id = item["id"]
                    .as_str()
                    .ok_or_else(|| err("Missing collection"))?
                    .to_owned();
                let ids = item.as_object_mut().unwrap().remove("songIds");
                item["browseKind"] = json!(kind);
                item["kind"] = json!(kind);
                item["addedAt"] = json!(crate::library::stamp(if kind == "playlists" {
                    &item["created"]
                } else {
                    &item["starred"]
                }));
                items.push(item.clone());
                let rows = match kind {
                    "playlists" => {
                        labels.push(item.clone());
                        let mut rows = vec![];
                        for (index, key) in ids
                            .as_ref()
                            .and_then(Value::as_array)
                            .ok_or_else(|| err("Missing label members"))?
                            .iter()
                            .enumerate()
                        {
                            let mut song = (*tracks
                                .get(key.as_str().unwrap_or(""))
                                .ok_or_else(|| err("Label changed during sync"))?)
                            .clone();
                            song["playlistId"] = json!(id);
                            song["playlistIndex"] = json!(index);
                            rows.push(song);
                        }
                        rows
                    }
                    "albums" => {
                        let mut songs = albums.remove(id.as_str()).unwrap_or_default();
                        songs.sort_by_key(|s| {
                            (
                                s["discNumber"].as_u64().filter(|n| *n > 0).unwrap_or(1),
                                s["track"].as_u64().filter(|n| *n > 0).unwrap_or(u64::MAX),
                            )
                        });
                        songs.into_iter().cloned().collect()
                    }
                    _ => continue,
                };
                pages.push((format!("collection:{}",json!([kind,id])),json!({"kind":"songs","title":item["name"],"context":item,"rows":rows,"offline":false})));
            }
        }
        for (page, kind, query, rows) in [
            ("Liked Songs", "songs", "", json!(liked)),
            ("Playlists", "playlists", "", json!(labels)),
            (
                "Library",
                "library",
                r#"{"filter":"all","sort":"recent","text":""}"#,
                json!(items),
            ),
            ("Library", "library", "", json!(items)),
        ] {
            pages.push((
                format!("browse:{}", json!([page, query])),
                json!({"title":page,"kind":kind,"rows":rows,"offline":false,"extra":{}}),
            ));
        }
        // One-time imported history: seed below existing local plays, in the
        // snapshot's (newest-first) order. Removed or unknown songs never seed.
        let removed: HashSet<String> = list(&snapshot["removed"])
            .iter()
            .filter_map(|id| id.as_str().map(str::to_owned))
            .collect();
        let mut seeds: Vec<(String, String)> = Vec::new();
        if snapshot["listeningHistory"].is_array() {
            let mut seen: HashSet<String> = HashSet::new();
            for entry in list(&snapshot["listeningHistory"]) {
                let id = entry
                    .as_str()
                    .or_else(|| entry["id"].as_str())
                    .filter(|id| !id.is_empty());
                let Some(id) = id.filter(|id| seen.insert((*id).to_owned())) else {
                    continue;
                };
                if removed.contains(id) {
                    continue;
                }
                if let Some(song) = tracks.get(id) {
                    seeds.push((id.to_owned(), song.to_string()));
                } else if let Some(video) = id.strip_prefix("yt:") {
                    if video.len() == 11
                        && video
                            .bytes()
                            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
                        && entry["title"].as_str().is_some_and(|t| !t.is_empty())
                    {
                        let song = crate::catalog::preview(&json!({
                            "videoId": video, "title": entry["title"], "channel": entry["artist"],
                            "durationSec": entry["duration"], "album": entry["album"],
                            "thumbnails": [{"url": format!("https://i.ytimg.com/vi/{video}/hqdefault.jpg")}]
                        }));
                        seeds.push((id.to_owned(), song.to_string()));
                    }
                }
            }
        }
        // Remote artists have no corresponding Navidrome artist row.
        let followed_artists = snapshot["artists"].is_array().then(|| {
            let mut seen: HashSet<String> = HashSet::new();
            json!(list(&snapshot["artists"])
                .into_iter()
                .filter(|item| {
                    item["id"]
                        .as_str()
                        .is_some_and(|id| id.starts_with("ytartist:") && seen.insert(id.to_owned()))
                })
                .collect::<Vec<_>>())
        });
        let entries = crate::search::search_entries(&snapshot);
        let mut db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let failure = |_| err("Could not store library");
        if !current() {
            return Ok(());
        }
        let tx = db.transaction().map_err(failure)?;
        // This complete snapshot replaces every label page. Forget retired
        // labels in Home shortcuts too, even when they were played recently.
        tx.execute(
            r#"DELETE FROM kv WHERE key LIKE 'collection:["playlists",%'"#,
            [],
        )
        .map_err(failure)?;
        let label_ids: Vec<_> = labels.iter().map(|label| &label["id"]).collect();
        tx.execute(
            "DELETE FROM kv WHERE key GLOB 'context:playlists:*' AND key NOT IN
             (SELECT 'context:playlists:' || value FROM json_each(?1))",
            [json!(label_ids).to_string()],
        )
        .map_err(failure)?;
        crate::search::write_search_index(&tx, entries).map_err(failure)?;
        crate::artist::index_artist_library(&tx, &snapshot).map_err(failure)?;
        // Only the embedded source URL proves an exact match. Legacy imports
        // can associate a video with a different recording of the same title.
        tx.execute("DELETE FROM kv WHERE key GLOB 'library.video.*'", [])
            .map_err(failure)?;
        for song in snapshot["songs"].as_array().unwrap() {
            if let Some(video) = song["sourceVideoId"].as_str() {
                if video.len() == 11 && !removed.contains(song["id"].as_str().unwrap_or("")) {
                    pages.push((
                        format!("library.video.{video}"),
                        json!({
                            "id": song["id"], "suffix": song["suffix"]
                        }),
                    ));
                }
            }
        }
        for id in list(&snapshot["removed"]) {
            tx.execute(
                "DELETE FROM recent_songs WHERE id=?1",
                [id.as_str().unwrap_or("")],
            )
            .map_err(failure)?;
        }
        if snapshot["listeningHistory"].is_array() && !seeds.is_empty() {
            let minimum: Option<i64> = tx
                .query_row("SELECT MIN(played_at) FROM recent_songs", [], |r| {
                    r.get::<_, Option<i64>>(0)
                })
                .map_err(failure)?;
            let sentinel = minimum.map(|m| m.saturating_sub(1)).unwrap_or(0);
            // Reverse insertion: equal stamps order by rowid DESC in
            // recent_songs(), so the first imported song stays first.
            // INSERT OR IGNORE never overwrites an existing local play or a
            // song seeded by an earlier sync.
            for (id, song) in seeds.iter().rev() {
                tx.execute(
                    "INSERT OR IGNORE INTO recent_songs(id,played_at,song) VALUES(?1,?2,?3)",
                    rusqlite::params![id, sentinel, song],
                )
                .map_err(failure)?;
            }
            tx.execute(
                "DELETE FROM recent_songs WHERE id NOT IN (SELECT id FROM recent_songs ORDER BY played_at DESC, rowid DESC LIMIT 50)",
                [],
            )
            .map_err(failure)?;
        }
        pages.push(("library.removed".into(), snapshot["removed"].clone()));
        if let Some(followed) = followed_artists {
            pages.push(("library.followedArtists".into(), followed));
        }
        for (key, value) in pages {
            tx.execute(
                "INSERT OR REPLACE INTO kv VALUES(?1,?2)",
                [key, value.to_string()],
            )
            .map_err(failure)?;
        }
        if let Some(key) = snapshot_key {
            tx.execute(
                "INSERT OR REPLACE INTO kv VALUES(?1,?2)",
                [key, &snapshot_json],
            )
            .map_err(failure)?;
        }
        if !current() {
            return Ok(());
        }
        tx.commit().map_err(failure)
    }
}
