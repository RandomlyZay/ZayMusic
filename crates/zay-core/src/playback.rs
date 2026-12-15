//! Persisted playback position. UI/audio engines report clocks; restore is always paused.
use crate::{err, NativeCore, Result};
use serde_json::{json, Value};
use std::sync::atomic::Ordering;
#[uniffi::export]
impl NativeCore {
    pub fn save_playback_position(&self, epoch: u64, song_id: String, position: f64) -> Result<()> {
        if !position.is_finite() || position < 0. {
            return Ok(());
        }
        let queue = self.queue.lock().map_err(|_| err("Queue unavailable"))?;
        if epoch != self.playback_epoch.load(Ordering::SeqCst)
            || queue.current().is_none_or(|song| song.id != song_id)
        {
            return Ok(());
        }
        let value = json!({"id":song_id,"position":position});
        self.setting("playbackPosition".into(), Some(value.to_string()))?;
        *self
            .resume_position
            .lock()
            .map_err(|_| err("Playback unavailable"))? = value;
        Ok(())
    }
    pub fn playback_position(&self) -> Result<String> {
        Ok(self
            .resume_position
            .lock()
            .map_err(|_| err("Playback unavailable"))?
            .to_string())
    }
}
pub(crate) fn sanitize_error(detail: &str) -> String {
    let lower = detail.to_ascii_lowercase();
    if detail.chars().any(|c| c == '\t' || c == '\n' || c == '\r')
        || [
            "password=",
            "authorization:",
            "cookie:",
            "token=",
            "secret=",
        ]
        .iter()
        .any(|s| lower.contains(s))
    {
        return "The server rejected the request. Reconnect or retry.".into();
    }
    detail
        .split_whitespace()
        .map(|word| {
            let clean = word.trim_matches(|c: char| !c.is_alphanumeric() && c != '/' && c != ':');
            if word.contains("http://") || word.contains("https://") {
                "[server URL]"
            } else if word.contains('@')
                || (clean.len() >= 24
                    && clean
                        .chars()
                        .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_'))
            {
                "[redacted]"
            } else {
                word
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
        .chars()
        .take(300)
        .collect()
}

#[uniffi::export]
impl NativeCore {
    pub fn play_search(&self, song_json: String) -> Result<String> {
        let song: Value =
            serde_json::from_str(&song_json).map_err(|_| err("Invalid search result"))?;
        if song["id"].as_str().is_none_or(str::is_empty) {
            return Err(err("Choose a song"));
        }
        self.queue_command(
            json!({"op":"set","fromSearch":true,"shuffleMode":"off","context":{},"songs":[song]})
                .to_string(),
        )
    }
    pub fn play_rows(
        &self,
        songs_json: String,
        index: u32,
        context_json: String,
    ) -> Result<String> {
        let songs: Value =
            serde_json::from_str(&songs_json).map_err(|_| err("Invalid song list"))?;
        let context: Value =
            serde_json::from_str(&context_json).map_err(|_| err("Invalid context"))?;
        let mut command = json!({"op":"set","songs":songs,"index":index,"context":context});
        if ["albums", "newAlbums"].contains(&context["kind"].as_str().unwrap_or("")) {
            command["shuffleMode"] = json!("off");
        }
        self.queue_command(command.to_string())
    }
    pub fn play_collection(&self, songs_json: String, context_json: String) -> Result<String> {
        let context: Value =
            serde_json::from_str(&context_json).map_err(|_| err("Invalid context"))?;
        if ["playlists", "liked"].contains(&context["kind"].as_str().unwrap_or("")) {
            self.start_shuffle_in(songs_json, "off".into(), Some(context_json))?;
            self.queue_command("{}".into())
        } else {
            self.play_rows(songs_json, 0, context_json)
        }
    }
    pub fn play_context(&self, context_json: String) -> Result<String> {
        let context: Value =
            serde_json::from_str(&context_json).map_err(|_| err("Invalid context"))?;
        self.play_collection(self.context_songs(&context)?.to_string(), context_json)
    }

    /// Reserve the latest selection before the client encodes a long playlist.
    /// Pausing or skipping also supersedes any outstanding start request.
    pub fn begin_playback_request(&self) -> u64 {
        self.playback_request.fetch_add(1, Ordering::SeqCst) + 1
    }

    /// Accept a start only while it is current. A slow shortcut lookup must
    /// never replace a newer queue, even if its UI has already gone away.
    pub fn play_request(&self, request: u64, command: String) -> Result<String> {
        self.check_playback_request(Some(request))?;
        let mut v: Value = serde_json::from_str(&command).map_err(|_| err("Invalid selection"))?;
        let op = v["op"].as_str().unwrap_or_default();
        let automatic = match op {
            "songRadio" | "artistRadio" | "artistLibraryShuffle" => {
                return self.apply_queue_command(v, Some(request));
            }
            "tap" => false,
            "collection" | "shortcut" => true,
            "shuffle" => false,
            _ => return Err(err("Invalid selection")),
        };
        let shuffle = op == "shuffle"
            || (automatic && matches!(v["context"]["kind"].as_str(), Some("playlists" | "liked")));
        if op == "shortcut" {
            v["songs"] = self.context_songs(&v["context"])?;
        }
        if !shuffle {
            v["op"] = json!("tap");
            return self.apply_queue_command(v, Some(request));
        }

        let context = crate::queue::play_context(v["context"].take())?;
        let songs = crate::search::playable(v["songs"].take())?;
        let density = v["density"].as_str().unwrap_or("off");
        let result = self.shuffle_tracks(songs, density, context, Some(request))?;
        if result["applied"] != true {
            return Err(err("Playback selection changed"));
        }
        let mut snapshot: Value = serde_json::from_str(
            &self.apply_queue_command(json!({"view":"playback"}), Some(request))?,
        )
        .map_err(|_| err("Invalid playback state"))?;
        if snapshot["generation"] != result["generation"] {
            return Err(err("Playback selection changed"));
        }
        snapshot["warning"] = result["warning"].clone();
        Ok(snapshot.to_string())
    }
}

impl NativeCore {
    pub(crate) fn check_playback_request(&self, request: Option<u64>) -> Result<()> {
        if request.is_some_and(|n| n != self.playback_request.load(Ordering::SeqCst)) {
            return Err(err("Playback selection changed"));
        }
        Ok(())
    }

    fn context_songs(&self, context: &Value) -> Result<Value> {
        let id = context["id"].as_str().unwrap_or_default();
        let kind = context["kind"].as_str().unwrap_or_default();
        if kind == "artists" {
            return Ok(self.artist_catalog(id)?["songs"].take());
        }
        let page = if kind == "liked" {
            self.browse("Liked Songs".into(), String::new())?
        } else {
            self.open_collection(kind.to_owned(), id.to_owned())?
        };
        let mut page: Value = serde_json::from_str(&page).map_err(|_| err("Invalid collection"))?;
        Ok(page["rows"].take())
    }
}
