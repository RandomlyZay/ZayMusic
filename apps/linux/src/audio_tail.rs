//! Optional off-main-thread analysis of the end of playback. This mirrors the
//! iPhone's PlaybackAudio/PlaybackTail: a short suffix is decoded independently
//! through EOF, and only a verified music-to-silence transition can shorten the
//! clock. Nothing ever reaches an audio device.
use gstreamer::{self as gst, prelude::*};
use std::sync::{
    atomic::{AtomicBool, Ordering},
    Arc, Mutex,
};
use std::time::{Duration, Instant};

const WINDOW: f64 = 10.0;
const QUIET: f32 = 0.00031623; // -70 dBFS peak, checked in every channel
const MIN_SILENCE: f64 = 0.8;
const RELEASE: f64 = 0.20;
const DURATION_TOLERANCE: f64 = 0.15;
const PREROLL_TIMEOUT: Duration = Duration::from_secs(10);
const PLAY_TIMEOUT: Duration = Duration::from_secs(20);

#[derive(Debug)]
struct Tail {
    start_frame: i64,
    total_frames: i64,
    rate: f64,
    channels: usize,
    cursor: i64,
    last_sound: Option<i64>,
}

impl Tail {
    fn new(total_frames: i64, rate: f64, channels: usize) -> Option<Self> {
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

    fn remaining(&self) -> i64 {
        self.total_frames - self.cursor
    }

    /// Interleaved, unscaled float samples, starting at the current cursor.
    fn append(&mut self, samples: &[f32]) -> bool {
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

    fn end_time(&self, item_duration: f64) -> Option<f64> {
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

fn verified_end(tail: &Tail, item_duration: f64, cancelled: &AtomicBool) -> Option<f64> {
    if cancelled.load(Ordering::Relaxed) {
        return None;
    }
    tail.end_time(item_duration)
}

/// An incomplete or corrupt suffix cannot establish trailing silence.
fn handoff(tail: &mut Tail, buffer: &gst::BufferRef, pad: &gst::Pad) -> Option<()> {
    // An AAC edit list can remove the encoder delay. Only stream time has
    // the same origin as the seek position and the player clock.
    let event = pad.sticky_event::<gst::event::Segment>(0)?;
    let segment = event.segment().downcast_ref::<gst::ClockTime>()?;
    let pts = segment.to_stream_time(buffer.pts()?)?.seconds_f64();
    if (pts * tail.rate - tail.cursor as f64).abs() > 1.01
        || (tail.cursor > tail.start_frame && buffer.flags().contains(gst::BufferFlags::DISCONT))
        || buffer.flags().intersects(
            gst::BufferFlags::CORRUPTED | gst::BufferFlags::GAP | gst::BufferFlags::DECODE_ONLY,
        )
    {
        return None;
    }
    let mapped = buffer.map_readable().ok()?;
    let bytes = mapped.as_slice();
    let frames = bytes.len() / (4 * tail.channels);
    let remaining = tail.remaining() as usize;
    if !bytes.len().is_multiple_of(4 * tail.channels) || frames > remaining + 1 {
        return None;
    }
    let samples: Vec<_> = bytes
        .as_chunks::<4>()
        .0
        .iter()
        .copied()
        .map(f32::from_le_bytes)
        .collect();
    // GStreamer rounds a segment's final partial buffer up by up to one
    // sample frame. Accept that padding only at the exact, quiet endpoint.
    if frames > remaining {
        let stop = pts + buffer.duration()?.seconds_f64();
        let (body, extra) = samples.split_at(remaining * tail.channels);
        if (stop * tail.rate - tail.total_frames as f64).abs() > 0.01
            || extra.iter().any(|v| !v.is_finite() || v.abs() > QUIET)
        {
            return None;
        }
        return tail.append(body).then_some(());
    }
    tail.append(&samples).then_some(())
}

struct PipelineGuard(gst::Element);

impl Drop for PipelineGuard {
    fn drop(&mut self) {
        let _ = self.0.set_state(gst::State::Null);
    }
}

enum Wait {
    Done,
    Failed,
}

fn wait_bus(bus: &gst::Bus, cancelled: &AtomicBool, deadline: Instant, preroll: bool) -> Wait {
    let types = [
        gst::MessageType::AsyncDone,
        gst::MessageType::Error,
        gst::MessageType::Eos,
    ];
    loop {
        if cancelled.load(Ordering::Relaxed) || Instant::now() >= deadline {
            return Wait::Failed;
        }
        let Some(message) = bus.timed_pop_filtered(gst::ClockTime::from_mseconds(50), &types)
        else {
            continue;
        };
        match message.view() {
            gst::MessageView::AsyncDone(_) if preroll => return Wait::Done,
            gst::MessageView::Eos(_) if !preroll => return Wait::Done,
            gst::MessageView::Error(_) | gst::MessageView::Eos(_) => return Wait::Failed,
            _ => {}
        }
    }
}

pub(super) fn measure(uri: &str, duration: f64, cancelled: Arc<AtomicBool>) -> Option<f64> {
    if cancelled.load(Ordering::Relaxed) || !duration.is_finite() || duration <= 1.0 {
        return None;
    }
    let player = gst::ElementFactory::make("playbin3").build().ok()?;
    let _guard = PipelineGuard(player.clone());
    player.set_property_from_str("flags", "audio");
    let sink_bin = gst::parse::bin_from_description(
        "audioconvert ! audio/x-raw,format=F32LE,layout=interleaved ! \
         fakesink name=tail-sink sync=false signal-handoffs=true",
        true,
    )
    .ok()?;
    let sink = sink_bin.by_name("tail-sink")?;
    player.set_property("audio-sink", &sink_bin);
    crate::tail_source::configure(&player, uri, duration, cancelled.clone())?;

    if player.set_state(gst::State::Paused).is_err() {
        return None;
    }
    let bus = player.bus()?;
    if !matches!(
        wait_bus(&bus, &cancelled, Instant::now() + PREROLL_TIMEOUT, true),
        Wait::Done
    ) {
        return None;
    }
    if cancelled.load(Ordering::Relaxed) {
        return None;
    }

    let caps = sink.static_pad("sink")?.current_caps()?;
    let structure = caps.structure(0)?;
    if structure.get::<String>("format").ok()? != "F32LE" {
        return None;
    }
    let rate = f64::from(structure.get::<i32>("rate").ok()?);
    let channels = structure.get::<i32>("channels").ok()?;
    if !(1..=2).contains(&channels) {
        return None;
    }
    let channels = channels as usize;
    let stream_duration = player
        .query_duration::<gst::ClockTime>()
        .map(|value| value.seconds_f64())?;
    if !stream_duration.is_finite()
        || stream_duration <= 1.0
        || (stream_duration - duration).abs() >= DURATION_TOLERANCE
    {
        return None;
    }
    let frames = stream_duration * rate;
    if !frames.is_finite() || frames < 1.0 || frames > i64::MAX as f64 {
        return None;
    }
    let total_frames = frames.round() as i64;
    let tail = Tail::new(total_frames, rate, channels)?;
    let seek_seconds = tail.start_frame as f64 / rate;
    let seek_ns = (seek_seconds * 1e9).round().max(0.0) as u64;
    if player
        .seek_simple(
            gst::SeekFlags::FLUSH | gst::SeekFlags::ACCURATE,
            gst::ClockTime::from_nseconds(seek_ns),
        )
        .is_err()
    {
        return None;
    }

    let state = Arc::new(Mutex::new(Some(tail)));
    let callback_state = state.clone();
    let callback_cancelled = cancelled.clone();
    sink.connect("handoff", false, move |values| {
        let mut probe = callback_state.lock().ok()?;
        let tail = probe.as_mut()?;
        if callback_cancelled.load(Ordering::Relaxed)
            || values
                .get(1)
                .and_then(|v| v.get::<gst::Buffer>().ok())
                .and_then(|buffer| {
                    handoff(
                        tail,
                        buffer.as_ref(),
                        &values.get(2)?.get::<gst::Pad>().ok()?,
                    )
                })
                .is_none()
        {
            *probe = None;
        }
        None
    });

    if player.set_state(gst::State::Playing).is_err() {
        return None;
    }
    if !matches!(
        wait_bus(&bus, &cancelled, Instant::now() + PLAY_TIMEOUT, false),
        Wait::Done
    ) {
        return None;
    }
    let probe = state.lock().ok()?;
    verified_end(probe.as_ref()?, duration, &cancelled)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scan(samples: &[f32], channels: usize, seconds: i64) -> Option<Tail> {
        let total = seconds.checked_mul(8_000)?;
        let mut tail = Tail::new(total, 8_000.0, channels)?;
        for chunk in samples.chunks(2048) {
            if !tail.append(chunk) {
                return None;
            }
        }
        Some(tail)
    }

    fn close(value: Option<f64>, expected: f64) -> bool {
        value.is_some_and(|value| (value - expected).abs() < 0.001)
    }

    #[test]
    fn trailing_silence_uses_the_right_channel_on_the_absolute_clock() {
        let mut samples = vec![0.0; 80_000 * 2];
        samples[112_000 - 1] = -0.5;
        let Some(tail) = scan(&samples, 2, 213) else {
            panic!("valid stereo fixture");
        };
        assert_eq!(tail.start_frame, 203 * 8_000);
        assert!(close(tail.end_time(213.0), 210.2));
    }

    #[test]
    fn quiet_fades_and_late_notes_survive() {
        let mut samples = vec![0.0; 80_000];
        samples[8_000] = 0.75;
        samples[56_000 - 1] = -0.0004;
        let fade = scan(&samples, 1, 10).and_then(|tail| tail.end_time(10.0));
        assert!(close(fade, 7.2));
        samples[79_999] = 0.005;
        let late = scan(&samples, 1, 10).and_then(|tail| tail.end_time(10.0));
        assert!(late.is_none());
    }

    #[test]
    fn short_gaps_silent_probes_and_duration_mismatch_stay_unshortened() {
        let mut samples = vec![0.0; 80_000];
        let silent = scan(&samples, 1, 10).and_then(|tail| tail.end_time(10.0));
        assert!(silent.is_none());
        samples[75_999] = 0.2;
        let short = scan(&samples, 1, 10).and_then(|tail| tail.end_time(10.0));
        assert!(short.is_none());
        samples[75_999] = 0.0;
        samples[15_999] = 0.2;
        let Some(tail) = scan(&samples, 1, 10) else {
            panic!("valid fixture");
        };
        assert!(tail.end_time(f64::NAN).is_none());
        assert!(tail.end_time(120.0).is_none());
        let truncated =
            scan(&samples[..samples.len() - 1], 1, 10).and_then(|tail| tail.end_time(10.0));
        assert!(truncated.is_none());
    }

    #[test]
    fn cancellation_refuses_a_verified_tail() {
        let mut samples = vec![0.0; 80_000];
        samples[15_999] = 0.2;
        let Some(tail) = scan(&samples, 1, 10) else {
            panic!("valid fixture");
        };
        let cancelled = AtomicBool::new(true);
        assert!(verified_end(&tail, 10.0, &cancelled).is_none());
        cancelled.store(false, Ordering::Relaxed);
        assert!(close(verified_end(&tail, 10.0, &cancelled), 2.2));
    }

    #[test]
    fn damaged_formats_and_samples_cannot_shorten_playback() {
        assert!(Tail::new(10, f64::INFINITY, 2).is_none());
        assert!(Tail::new(10, 7_999.0, 1).is_none());
        assert!(Tail::new(10, 192_001.0, 2).is_none());
        assert!(Tail::new(0, 48_000.0, 1).is_none());
        assert!(Tail::new(100, 48_000.0, 0).is_none());
        assert!(Tail::new(100, 48_000.0, 3).is_none());
        let Some(mut tail) = Tail::new(1, 48_000.0, 2) else {
            panic!("valid one-frame tail");
        };
        for bad in [
            &[][..],
            &[0.0][..],
            &[0.0, 0.0, 0.0, 0.0][..],
            &[f32::NAN, 0.0][..],
            &[0.0, f32::INFINITY][..],
        ] {
            assert!(!tail.append(bad));
        }
        assert!(tail.end_time(1.0).is_none());
    }
}
