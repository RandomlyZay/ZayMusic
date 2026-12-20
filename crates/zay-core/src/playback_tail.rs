//! Frame-exact trailing silence detection for offline Opus and decoded streams.
//! Match the iPhone's PlaybackTail. A truncated or entirely quiet window
//! cannot establish a transition and never changes the end of playback.

const WINDOW: f64 = 10.0;
pub const QUIET: f32 = 0.00031623; // -70 dBFS peak, checked in every channel
const MIN_SILENCE: f64 = 0.8;
const RELEASE: f64 = 0.20;
pub const DURATION_TOLERANCE: f64 = 0.15;

#[derive(Debug)]
pub struct PlaybackTail {
    start_frame: i64,
    total_frames: i64,
    rate: f64,
    channels: usize,
    cursor: i64,
    last_sound: Option<i64>,
}

impl PlaybackTail {
    pub fn new(total_frames: i64, rate: f64, channels: usize) -> Option<Self> {
        if !rate.is_finite()
            || !(8_000.0..=192_000.0).contains(&rate)
            || !(1..=2).contains(&channels)
            || total_frames <= 0
        {
            return None;
        }
        let window = (rate * WINDOW) as i64;
        let start_frame = (total_frames - window).max(0);
        Some(Self {
            start_frame,
            total_frames,
            rate,
            channels,
            cursor: start_frame,
            last_sound: None,
        })
    }

    pub fn start_frame(&self) -> i64 {
        self.start_frame
    }

    pub fn total_frames(&self) -> i64 {
        self.total_frames
    }

    pub fn cursor(&self) -> i64 {
        self.cursor
    }

    pub fn rate(&self) -> f64 {
        self.rate
    }

    pub fn channels(&self) -> usize {
        self.channels
    }

    pub fn remaining(&self) -> i64 {
        self.total_frames - self.cursor
    }

    /// Interleaved, unscaled float samples, starting at the current cursor.
    pub fn append(&mut self, samples: &[f32]) -> bool {
        let frames = samples.len() / self.channels;
        if frames == 0
            || !samples.len().is_multiple_of(self.channels)
            || frames as i64 > self.remaining()
            || !samples.iter().all(|sample| sample.is_finite())
        {
            return false;
        }
        if let Some(index) = samples.iter().rposition(|sample| sample.abs() > QUIET) {
            self.last_sound = Some(self.cursor + (index / self.channels) as i64 + 1);
        }
        self.cursor += frames as i64;
        true
    }

    pub fn end_time(&self, item_duration: f64) -> Option<f64> {
        if !item_duration.is_finite() || self.remaining() != 0 {
            return None;
        }
        let last = self.last_sound?;
        let total_seconds = self.total_frames as f64 / self.rate;
        if !total_seconds.is_finite()
            || (item_duration - total_seconds).abs() >= DURATION_TOLERANCE
            || (self.total_frames - last) as f64 / self.rate < MIN_SILENCE
        {
            return None;
        }
        Some(last as f64 / self.rate + RELEASE)
    }
}
