use crate::{err, model::Song, queue::Queue, search, Result};
use serde_json::{json, Value};

pub(super) fn video_id(id: &str) -> bool {
    id.len() == 11
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Install exactly the tapped recording. The compact playback context also
/// keeps its identity through queue edits and app restarts.
pub(crate) fn song_selection(context: &Value, rows: Value) -> Result<(Song, Value)> {
    if rows.as_array().is_none_or(|songs| songs.len() != 1) {
        return Err(err("Choose one song"));
    }
    let mut seed = search::playable(rows)?
        .pop()
        .ok_or_else(|| err("Choose a song"))?;
    if seed.id.trim().is_empty()
        || seed.id.strip_prefix("yt:").is_some_and(|id| !video_id(id))
        || context["kind"] != "songRadio"
        || context["id"] != seed.id
    {
        return Err(err("Invalid radio song"));
    }
    seed.via_radio = false;
    let title = seed.title.trim();
    let context = json!({
        "kind": "songRadio",
        "id": seed.id,
        "name": if title.is_empty() { "Untitled" } else { title },
        "artist": seed.artist,
        "duration": seed.duration
    });
    Ok((seed, context))
}

impl Queue {
    pub(super) fn song_station(&self) -> Option<&Value> {
        self.context.as_ref().filter(|c| c["kind"] == "songRadio")
    }
}

/// A refill always asks about the original track, even if the user jumped
/// ahead, moved the first row or manually queued a different artist.
pub(super) fn seed(context: &Value) -> Result<Song> {
    let id = context["id"]
        .as_str()
        .filter(|id| !id.is_empty())
        .ok_or_else(|| err("Missing radio song"))?;
    Ok(Song {
        id: id.to_owned(),
        title: context["name"].as_str().unwrap_or_default().to_owned(),
        artist: context["artist"].as_str().unwrap_or_default().to_owned(),
        duration: context["duration"].as_f64().unwrap_or(0.),
        ..Default::default()
    })
}
