use crate::{err, model::Song, Result};
use rand::{seq::SliceRandom, RngExt};
use serde::{Deserialize, Serialize};
use serde_json::Value;
#[derive(Debug, Clone, Copy, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Repeat {
    #[default]
    Off,
    All,
    One,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", tag = "mode")]
pub enum ArtistPlayback {
    Radio { seeds: Vec<Song> },
    LibraryShuffle,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Queue {
    pub queue: Vec<Song>,
    pub secondary_queue: Vec<Song>,
    pub active_song: Option<Song>,
    pub index: isize,
    pub history: Vec<Song>,
    pub shuffle: bool,
    pub repeat: Repeat,
    pub shuffle_order: Vec<usize>,
    pub shuffle_pos: isize,
    pub sprinkled: Option<String>,
    pub context: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub artist_playback: Option<ArtistPlayback>,
}
/// A future transition, without copying the queue, song metadata or history.
/// A shuffled wrap keeps its permutation so playback matches the preview.
pub(crate) enum Advance {
    Repeat,
    Priority,
    Main {
        index: usize,
        shuffle_pos: isize,
        reshuffle: Option<Vec<usize>>,
    },
}

impl Default for Queue {
    fn default() -> Self {
        Self {
            queue: vec![],
            secondary_queue: vec![],
            active_song: None,
            index: -1,
            history: vec![],
            shuffle: false,
            repeat: Repeat::Off,
            shuffle_order: vec![],
            shuffle_pos: -1,
            sprinkled: None,
            context: None,
            artist_playback: None,
        }
    }
}
impl Queue {
    pub fn current(&self) -> Option<&Song> {
        self.active_song.as_ref().or_else(|| {
            usize::try_from(self.index)
                .ok()
                .and_then(|i| self.queue.get(i))
        })
    }
    pub fn set(&mut self, songs: Vec<Song>, start: usize) {
        self.index = if songs.is_empty() {
            -1
        } else {
            start.min(songs.len() - 1) as isize
        };
        self.queue = songs;
        self.sprinkled = None;
        self.context = None;
        self.artist_playback = None;
        self.secondary_queue.clear();
        self.active_song = None;
        self.history.clear();
        if self.shuffle {
            self.rebuild();
        } else {
            self.shuffle_order.clear();
            self.shuffle_pos = -1;
        }
    }
    pub fn remaining(&self) -> usize {
        self.secondary_queue.len()
            + if self.shuffle {
                (self.shuffle_order.len() as isize - self.shuffle_pos - 1).max(0) as usize
            } else {
                (self.queue.len() as isize - self.index - 1).max(0) as usize
            }
    }
    pub fn jump(&mut self, i: usize) {
        if i >= self.queue.len() {
            return;
        }
        if let Some(song) = self.current().cloned() {
            self.history.push(song);
        }
        self.index = i as isize;
        self.active_song = None;
        self.shuffle_pos = self
            .shuffle_order
            .iter()
            .position(|n| *n == i)
            .map(|p| p as isize)
            .unwrap_or(-1);
    }
    pub fn set_woven(&mut self, songs: Vec<Song>, fresh: Vec<Song>, dense: bool) {
        self.shuffle = false;
        let has_fresh = !fresh.is_empty();
        self.set(weave(songs, fresh, dense), 0);
        self.shuffle = true;
        self.shuffle_order = (0..self.queue.len()).collect();
        self.shuffle_pos = if self.queue.is_empty() { -1 } else { 0 };
        self.sprinkled = has_fresh.then(|| if dense { "dense" } else { "sparse" }.into());
    }
    fn shuffled(&self, current: isize) -> Vec<usize> {
        let mut order: Vec<_> = (0..self.queue.len()).collect();
        order.shuffle(&mut rand::rng());
        if let Some(p) = order.iter().position(|i| *i as isize == current) {
            order.swap(0, p);
        }
        order
    }
    pub fn rebuild(&mut self) {
        self.shuffle_order = self.shuffled(self.index);
        self.shuffle_pos = if (0..self.queue.len() as isize).contains(&self.index) {
            0
        } else {
            -1
        };
    }
    pub fn toggle_shuffle(&mut self) {
        self.sprinkled = None;
        self.shuffle = !self.shuffle;
        if self.shuffle {
            self.rebuild();
        } else {
            self.shuffle_order.clear();
            self.shuffle_pos = -1;
        }
    }
    /// Between queue edits, advancing through a saved main order is deterministic.
    /// Priority playback, repeat-one, and crossing a shuffle wrap require a full save.
    pub(crate) fn linear_position(&self) -> Option<usize> {
        if self.active_song.is_some()
            || !self.secondary_queue.is_empty()
            || self.repeat == Repeat::One
        {
            return None;
        }
        let index = usize::try_from(self.index)
            .ok()
            .filter(|i| *i < self.queue.len())?;
        if self.shuffle {
            let pos = usize::try_from(self.shuffle_pos).ok()?;
            (self.shuffle_order.len() == self.queue.len()
                && self.shuffle_order.get(pos) == Some(&index))
            .then_some(pos)
        } else {
            Some(index)
        }
    }

    /// Replay only steps inside the saved order. A missing, corrupt, or stale
    /// cursor leaves the last complete queue intact.
    pub(crate) fn restore_cursor(&mut self, position: usize, id: &str) {
        let Some(start) = self.linear_position() else {
            return;
        };
        if position <= start || position >= self.queue.len() {
            return;
        }
        let index = if self.shuffle {
            self.shuffle_order[position]
        } else {
            position
        };
        if self.queue.get(index).is_none_or(|song| song.id != id) {
            return;
        }
        for _ in start..position {
            self.advance();
        }
    }

    fn next_step(&self, plan: &[Advance]) -> Option<Advance> {
        if self.queue.is_empty() && self.secondary_queue.is_empty() {
            return None;
        }
        if self.repeat == Repeat::One {
            return self.current().map(|_| Advance::Repeat);
        }
        // Priority items always form a prefix of the plan.
        if plan.len() < self.secondary_queue.len() {
            return Some(Advance::Priority);
        }
        if self.queue.is_empty() {
            return None;
        }
        let (current, pos) = match plan.last() {
            Some(Advance::Main {
                index, shuffle_pos, ..
            }) => (*index as isize, *shuffle_pos),
            _ => (self.index, self.shuffle_pos),
        };
        if self.shuffle && self.shuffle_order.len() == self.queue.len() {
            let mut next = pos + 1;
            let mut reshuffle = None;
            if next as usize >= self.queue.len() {
                if self.repeat != Repeat::All {
                    return None;
                }
                reshuffle = Some(self.shuffled(current));
                next = 0;
            }
            let order = reshuffle
                .as_ref()
                .or_else(|| {
                    plan.iter().rev().find_map(|step| match step {
                        Advance::Main { reshuffle, .. } => reshuffle.as_ref(),
                        _ => None,
                    })
                })
                .unwrap_or(&self.shuffle_order);
            let index = *order.get(next as usize)?;
            Some(Advance::Main {
                index,
                shuffle_pos: next,
                reshuffle,
            })
        } else {
            let mut index = (current + 1) as usize;
            if index >= self.queue.len() {
                if self.repeat != Repeat::All {
                    return None;
                }
                index = 0;
            }
            Some(Advance::Main {
                index,
                shuffle_pos: pos,
                reshuffle: None,
            })
        }
    }

    pub(crate) fn upcoming<'a>(&'a self, plan: &mut Vec<Advance>) -> Vec<&'a Song> {
        while plan.len() < 3 {
            let Some(step) = self.next_step(plan) else {
                break;
            };
            plan.push(step);
        }
        plan.iter()
            .enumerate()
            .filter_map(|(i, step)| match step {
                Advance::Repeat => self.current(),
                Advance::Priority => self.secondary_queue.get(i),
                Advance::Main { index, .. } => self.queue.get(*index),
            })
            .collect()
    }

    pub(crate) fn apply_advance(&mut self, step: Advance) {
        if matches!(step, Advance::Repeat) {
            return;
        }
        let previous = self.current().cloned();
        self.history.extend(previous);
        match step {
            Advance::Priority => self.active_song = Some(self.secondary_queue.remove(0)),
            Advance::Main {
                index,
                shuffle_pos,
                reshuffle,
            } => {
                self.index = index as isize;
                self.shuffle_pos = shuffle_pos;
                self.active_song = None;
                if let Some(order) = reshuffle {
                    self.shuffle_order = order;
                }
            }
            Advance::Repeat => {}
        }
    }

    pub fn advance(&mut self) -> bool {
        let Some(next) = self.next_step(&[]) else {
            return false;
        };
        self.apply_advance(next);
        true
    }
    pub fn previous(&mut self) {
        if let Some(last) = self.history.pop() {
            if let Some(active) = self.active_song.take() {
                if !self.queue.iter().any(|s| s.id == active.id) {
                    self.secondary_queue.retain(|s| s.id != active.id);
                    self.secondary_queue.insert(0, active);
                }
            }
            self.secondary_queue.retain(|s| s.id != last.id);
            if let Some(i) = self.queue.iter().position(|s| s.id == last.id) {
                self.index = i as isize;
                if let Some(p) = self.shuffle_order.iter().position(|v| *v == i) {
                    self.shuffle_pos = p as isize;
                }
            } else {
                self.active_song = Some(last);
            }
        } else if !self.queue.is_empty() {
            self.index = (self.index - if self.shuffle { 0 } else { 1 }).max(0);
        }
    }
    pub fn append(&mut self, songs: Vec<Song>) {
        self.secondary_queue
            .retain(|s| !songs.iter().any(|n| n.id == s.id));
        let old = self.queue.len();
        self.queue.extend(songs);
        if self.shuffle {
            self.shuffle_order.extend(old..self.queue.len());
        }
        if self.index < 0
            && self.active_song.is_none()
            && self.secondary_queue.is_empty()
            && !self.queue.is_empty()
        {
            self.index = 0;
            if let Some(position) = self.shuffle_order.iter().position(|index| *index == 0) {
                self.shuffle_pos = position as isize;
            }
        }
    }
    pub fn priority(&mut self, songs: Vec<Song>, last: bool) {
        let mut unique: Vec<Song> = vec![];
        for s in songs {
            if let Some(i) = unique.iter().position(|v| v.id == s.id) {
                unique[i] = s;
            } else {
                unique.push(s);
            }
        }
        let keep: Vec<usize> = (0..self.queue.len())
            .filter(|i| !unique.iter().any(|s| s.id == self.queue[*i].id))
            .collect();
        let playing = self.current().cloned();
        if self.active_song.is_none()
            && playing
                .as_ref()
                .is_some_and(|s| unique.iter().any(|n| n.id == s.id))
        {
            self.active_song = playing;
        }
        let old = self.index;
        self.index = keep.iter().filter(|i| **i as isize <= old).count() as isize - 1;
        self.shuffle_pos = self
            .shuffle_order
            .iter()
            .take((self.shuffle_pos + 1).max(0) as usize)
            .filter(|i| keep.contains(i))
            .count() as isize
            - 1;
        self.shuffle_order = self
            .shuffle_order
            .iter()
            .filter_map(|i| keep.iter().position(|v| v == i))
            .collect();
        self.queue = keep.iter().map(|i| self.queue[*i].clone()).collect();
        self.secondary_queue
            .retain(|s| !unique.iter().any(|n| n.id == s.id));
        if last {
            self.secondary_queue.extend(unique);
        } else {
            unique.append(&mut self.secondary_queue);
            self.secondary_queue = unique;
        }
    }
    /// Mix songs in with everything already in Next in queue.
    pub fn shuffle_in(&mut self, songs: Vec<Song>) {
        self.priority(songs, true);
        self.secondary_queue.shuffle(&mut rand::rng());
    }
    pub fn jump_secondary(&mut self, i: usize) {
        if i < self.secondary_queue.len() {
            if let Some(s) = self.current().cloned() {
                self.history.push(s);
            }
            self.active_song = Some(self.secondary_queue.remove(i));
        }
    }
    pub fn remove(&mut self, i: usize) {
        if i >= self.queue.len() {
            return;
        }
        let removed_current_index = i as isize == self.index;
        self.queue.remove(i);
        if (i as isize) < self.index {
            self.index -= 1;
        } else if i as isize == self.index {
            self.index = self.index.min(self.queue.len() as isize - 1);
        }
        if let Some(pos) = self.shuffle_order.iter().position(|v| *v == i) {
            self.shuffle_order.remove(pos);
            if pos as isize <= self.shuffle_pos {
                self.shuffle_pos -= 1;
            }
        }
        for index in &mut self.shuffle_order {
            if *index > i {
                *index -= 1;
            }
        }
        if self.shuffle && removed_current_index {
            if let Some(pos) = self
                .shuffle_order
                .iter()
                .position(|index| *index as isize == self.index)
            {
                self.shuffle_pos = pos as isize;
            }
        }
    }
    pub fn move_song(&mut self, from: usize, to: usize) {
        if from >= self.queue.len() || to >= self.queue.len() {
            return;
        }
        let remap = |i: usize| {
            if i == from {
                to
            } else if from < to && i > from && i <= to {
                i - 1
            } else if from > to && i >= to && i < from {
                i + 1
            } else {
                i
            }
        };
        let s = self.queue.remove(from);
        self.queue.insert(to, s);
        if self.index >= 0 {
            self.index = remap(self.index as usize) as isize;
        }
        self.shuffle_order = self.shuffle_order.iter().map(|i| remap(*i)).collect();
    }
    pub(crate) fn upcoming_indices(&self) -> Vec<usize> {
        if self.shuffle {
            self.shuffle_order
                .iter()
                .skip((self.shuffle_pos + 1).max(0) as usize)
                .copied()
                .collect()
        } else {
            ((self.index + 1).max(0) as usize..self.queue.len()).collect()
        }
    }

    pub(crate) fn clear_main(&mut self) {
        let upcoming = self.upcoming_indices();
        if !self.shuffle {
            self.queue.truncate((self.index + 1).max(0) as usize);
            return;
        }

        let mut keep = vec![true; self.queue.len()];
        for index in upcoming {
            keep[index] = false;
        }
        let mut remap = vec![0; keep.len()];
        let mut next = 0;
        for (index, retain) in keep.iter().enumerate() {
            remap[index] = next;
            next += usize::from(*retain);
        }
        let mut index = 0;
        self.queue.retain(|_| {
            let retain = keep[index];
            index += 1;
            retain
        });
        self.shuffle_order.retain(|index| keep[*index]);
        self.shuffle_pos = self.shuffle_pos.min(self.shuffle_order.len() as isize - 1);
        self.shuffle_order
            .iter_mut()
            .for_each(|index| *index = remap[*index]);
        if let Ok(index) = usize::try_from(self.index) {
            self.index = remap
                .get(index)
                .map_or(-1, |next| *next as isize - isize::from(!keep[index]));
        }
    }

    pub(crate) fn move_item(
        &mut self,
        from_lane: Lane,
        from: usize,
        to_lane: Lane,
        to: usize,
    ) -> Result<()> {
        let upcoming = self.upcoming_indices();
        let from_pos = match from_lane {
            Lane::Priority => (from < self.secondary_queue.len()).then_some(from),
            Lane::Main => upcoming.iter().position(|index| *index == from),
        }
        .ok_or_else(|| err("Queue changed. Refresh it before editing."))?;
        let destination_len = match to_lane {
            Lane::Priority => self.secondary_queue.len(),
            Lane::Main => upcoming.len(),
        } - usize::from(from_lane == to_lane);
        if to > destination_len {
            return Err(err("Invalid queue position"));
        }
        if from_lane == Lane::Main && to_lane == Lane::Main {
            if self.shuffle {
                let start = (self.shuffle_pos + 1).max(0) as usize;
                self.shuffle_order.remove(start + from_pos);
                self.shuffle_order.insert(start + to, from);
            } else {
                let start = (self.index + 1).max(0) as usize;
                self.move_song(from, start + to);
            }
            return Ok(());
        }
        let song = match from_lane {
            Lane::Priority => self.secondary_queue.remove(from),
            Lane::Main => {
                let song = self.queue[from].clone();
                let cursor = self.shuffle_pos;
                self.remove(from);
                // The row is upcoming, even if the physical index was a priority track's anchor.
                self.shuffle_pos = cursor;
                song
            }
        };
        self.restore(song, to_lane, to)
    }

    pub(crate) fn restore(&mut self, song: Song, lane: Lane, to: usize) -> Result<()> {
        if song.id.is_empty() {
            return Err(err("Invalid queue song"));
        }
        match lane {
            Lane::Priority if to <= self.secondary_queue.len() => {
                self.secondary_queue.insert(to, song)
            }
            Lane::Main if to <= self.upcoming_indices().len() => {
                if self.shuffle {
                    let index = self.queue.len();
                    self.queue.push(song);
                    let start =
                        ((self.shuffle_pos + 1).max(0) as usize).min(self.shuffle_order.len());
                    self.shuffle_order.insert(start + to, index);
                    self.shuffle_pos = start as isize - 1;
                } else {
                    let start = ((self.index + 1).max(0) as usize).min(self.queue.len());
                    self.queue.insert(start + to, song);
                }
            }
            _ => return Err(err("Invalid queue position")),
        }
        Ok(())
    }
}

#[derive(Clone, Copy, PartialEq)]
pub(crate) enum Lane {
    Priority,
    Main,
}

pub(crate) fn lane(value: &Value) -> Result<Lane> {
    match value.as_str() {
        Some("priority") => Ok(Lane::Priority),
        Some("main") => Ok(Lane::Main),
        _ => Err(err("Invalid queue lane")),
    }
}

pub(crate) fn position(value: &Value) -> Result<usize> {
    value
        .as_u64()
        .and_then(|n| usize::try_from(n).ok())
        .ok_or_else(|| err("Invalid queue position"))
}

pub(crate) fn play_context(mut value: Value) -> Result<Option<Value>> {
    // Only an explicit song-radio request creates a station. A normal play
    // action can pass back the source shown in the player.
    if value["kind"] == "songRadio" {
        return Ok(None);
    }
    // Opening the artist from the player can feed the displayed context back
    // into a normal Play action. Only the two explicit starts select a mode.
    if let Some(object) = value.as_object_mut() {
        object.remove("artistMode");
    }
    if value.is_null() || value.as_object().is_some_and(|context| context.is_empty()) {
        return Ok(None);
    }
    if !value.is_object() {
        return Err(err("Invalid play context"));
    }
    Ok(Some(value))
}
/// Labels and Liked Songs play shuffled by default: Play, Play next and Add to queue.
pub fn shuffles_by_default(context: &Value) -> bool {
    matches!(context["kind"].as_str(), Some("playlists" | "liked"))
}
pub fn weave(mut songs: Vec<Song>, fresh: Vec<Song>, dense: bool) -> Vec<Song> {
    let mut rng = rand::rng();
    songs.shuffle(&mut rng);
    let (min, max) = if dense { (2, 4) } else { (5, 9) };
    let mut gap = rng.random_range(min..=max);
    let mut out = vec![];
    let mut f = fresh.into_iter();
    for s in songs {
        out.push(s);
        gap -= 1;
        if gap == 0 {
            if let Some(s) = f.next() {
                out.push(s);
            }
            gap = rng.random_range(min..=max);
        }
    }
    out
}
