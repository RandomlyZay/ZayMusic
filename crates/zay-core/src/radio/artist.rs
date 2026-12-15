//! Explicit artist sessions belong to the queue, never the global Autoplay
//! preference or the artist's Home shortcut.
use crate::{err, model::Song, queue::ArtistPlayback, search, NativeCore, Result};
use rand::{seq::SliceRandom, RngExt};
use serde_json::{json, Value};
use std::collections::HashSet;

pub(super) enum Station {
    BrowseId(String),
    LibraryArtist(String),
}

impl Station {
    pub(super) fn from_context(context: &Value) -> Result<Self> {
        if let Some(browse_id) = context["id"]
            .as_str()
            .and_then(|id| id.strip_prefix("ytartist:"))
            .filter(|key| key.starts_with("UC") && key.len() == 24)
        {
            return Ok(Self::BrowseId(browse_id.to_owned()));
        }
        context["name"]
            .as_str()
            .filter(|name| !name.trim().is_empty())
            .map(|name| Self::LibraryArtist(name.to_owned()))
            .ok_or_else(|| err("Missing artist station"))
    }

    pub(super) fn add_to(&self, query: &mut Value) {
        match self {
            Self::BrowseId(id) => query["artistBrowseId"] = json!(id),
            Self::LibraryArtist(name) => query["stationArtist"] = json!(name),
        }
    }
}

pub(crate) struct ArtistSelection {
    pub playback: ArtistPlayback,
    pub songs: Vec<Song>,
    pub first: usize,
}

impl NativeCore {
    /// Prepare the selection before acquiring the playback lock. An empty
    /// library selection leaves the entire playing queue intact.
    pub(crate) fn artist_selection(
        &self,
        context: &Value,
        rows: Value,
        library: bool,
    ) -> Result<Option<ArtistSelection>> {
        let id = context["id"].as_str().unwrap_or_default();
        let name = context["name"].as_str().unwrap_or_default().trim();
        if context["kind"] != "artists" || id.trim().is_empty() || name.is_empty() {
            return Err(err("Choose an artist"));
        }
        if library {
            // Never trust the supplied page: it may contain only Popular or
            // consist entirely of online results, even for a followed artist.
            let songs = self.artist_library_tracks(id, name)?;
            if songs.is_empty() {
                return Ok(None);
            }
            return Ok(Some(ArtistSelection {
                playback: ArtistPlayback::LibraryShuffle,
                first: rand::rng().random_range(0..songs.len()),
                songs,
            }));
        }

        // Play one artist song immediately, then fill from the station in the
        // normal background priming path. Rotate among the artist's own songs
        // on later refills instead of drifting to the last recommended artist.
        let mut seen = HashSet::new();
        let mut seeds: Vec<_> = search::playable(rows)?
            .into_iter()
            .filter(|song| !song.id.trim().is_empty() && seen.insert(song.id.clone()))
            .take(10)
            .collect();
        if seeds.is_empty() {
            seeds = self
                .artist_library_tracks(id, name)?
                .into_iter()
                .take(10)
                .collect();
        }
        seeds.shuffle(&mut rand::rng());
        let songs = if let Some(first) = seeds.first() {
            vec![first.clone()]
        } else {
            // The portrait and controls are usable before Popular arrives.
            // Keep the old queue until the station actually has music.
            let station = Station::from_context(context)?;
            let batch = self.fetch_radio(None, 30, false, Some(&station))?;
            let songs = crate::model::fresh_radio(&[], batch.songs);
            if songs.is_empty() {
                return Err(err("Artist station unavailable"));
            }
            seeds = songs
                .iter()
                .filter(|s| s.artist.eq_ignore_ascii_case(name))
                .take(10)
                .cloned()
                .collect();
            songs
        };
        Ok(Some(ArtistSelection {
            songs,
            playback: ArtistPlayback::Radio { seeds },
            first: 0,
        }))
    }
}
