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
        if cfg!(target_os = "ios") {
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
        let entries = crate::search::search_entries(&snapshot);
        let mut db = self.db.lock().map_err(|_| err("Catalog unavailable"))?;
        let failure = |_| err("Could not store library");
        let tx = db.transaction().map_err(failure)?;
        crate::search::write_search_index(&tx, entries).map_err(failure)?;
        for id in list(&snapshot["removed"]) {
            tx.execute(
                "DELETE FROM recent_songs WHERE id=?1",
                [id.as_str().unwrap_or("")],
            )
            .map_err(failure)?;
        }
        pages.push(("library.removed".into(), snapshot["removed"].clone()));
        for (key, value) in pages {
            tx.execute(
                "INSERT OR REPLACE INTO kv VALUES(?1,?2)",
                [key, value.to_string()],
            )
            .map_err(failure)?;
        }
        tx.commit().map_err(failure)
    }
}
