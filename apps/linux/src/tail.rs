//! Keep a measured end attached to one instance of one track. A pause keeps
//! the measurement. A seek moves the wakeup. A new stream cancels both.
use super::{audio_tail, glib, gst, Msg};
use gstreamer::prelude::*;
use relm4::Sender;
use std::sync::{
    atomic::{AtomicBool, Ordering},
    mpsc, Arc,
};
use std::time::Duration;

/// The audio pipeline can be rebuilt without changing the queue epoch.
/// Gapless handoffs can also change the queue without rebuilding the pipeline.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct Key {
    pub(super) stream: u64,
    pub(super) epoch: u64,
}

struct Request {
    key: Key,
    uri: String,
    length: f64,
    cancelled: Arc<AtomicBool>,
}

struct Track {
    key: Key,
    length: f64,
    cancelled: Arc<AtomicBool>,
    end: Option<f64>,
    alarm: Option<glib::Source>,
}

impl Track {
    fn disarm(&mut self) {
        if let Some(source) = self.alarm.take() {
            source.destroy();
        }
    }
}

impl Drop for Track {
    fn drop(&mut self) {
        self.cancelled.store(true, Ordering::SeqCst);
        self.disarm();
    }
}

pub(super) struct Tail {
    track: Option<Track>,
    jobs: mpsc::Sender<Request>,
    input: Sender<Msg>,
    origin: Option<reqwest::Url>,
}

impl Tail {
    pub(super) fn new(input: Sender<Msg>, server: &str) -> Self {
        let (jobs, receiver) = mpsc::channel::<Request>();
        let tx = input.clone();
        // Fast skips cannot create a backlog of active decoders or sockets.
        std::thread::spawn(move || {
            for request in receiver {
                let Request {
                    key,
                    uri,
                    length,
                    cancelled,
                } = request;
                if let Some(end) = audio_tail::measure(&uri, length, cancelled.clone()) {
                    if !cancelled.load(Ordering::SeqCst) {
                        tx.emit(Msg::MeasuredEnd(key, length, end));
                    }
                }
            }
        });
        Self {
            track: None,
            jobs,
            input,
            origin: reqwest::Url::parse(server).ok(),
        }
    }

    pub(super) fn source_length(&self, key: Key) -> Option<f64> {
        self.track
            .as_ref()
            .filter(|t| t.key == key)
            .map(|t| t.length)
    }

    pub(super) fn update(
        &mut self,
        key: Key,
        player: &gst::Element,
        length: f64,
        position: f64,
        playing: bool,
    ) -> f64 {
        if self
            .track
            .as_ref()
            .is_some_and(|t| t.key != key || (t.length - length).abs() >= 0.15)
        {
            self.track = None;
        }
        if self.track.is_none() && playing && length > 1. && length.is_finite() {
            if let Some(uri) = player.property::<Option<String>>("current-uri") {
                // Give a network stream its opening buffer first. Analyze
                // files immediately and only fetch ranges from this gateway.
                if !crate::audio_source::is_local(&uri)
                    && (position < 4. || !same_server(&uri, self.origin.as_ref()))
                {
                    return length;
                }
                let cancelled = Arc::new(AtomicBool::new(false));
                self.track = Some(Track {
                    key,
                    length,
                    cancelled: cancelled.clone(),
                    end: None,
                    alarm: None,
                });
                // Offline Opus already has its final length in the virtual
                // WAVE header. A second probe would trim the same track twice.
                if !crate::audio_source::prepared(&uri) {
                    let _ = self.jobs.send(Request {
                        key,
                        uri,
                        length,
                        cancelled,
                    });
                }
            }
        }
        self.schedule(position, playing);
        self.track
            .as_ref()
            .and_then(|t| t.end)
            .map_or(length, |end| end.min(length))
    }

    pub(super) fn measured(&mut self, key: Key, length: f64, end: f64, position: f64) -> bool {
        // A demuxer may have corrected the duration and replaced the
        // analysis while a result was already en route to the UI.
        let Some(track) = self
            .track
            .as_mut()
            .filter(|t| t.key == key && t.length == length)
        else {
            return false;
        };
        track.end = boundary(track.length, end, position);
        track.end.is_some()
    }

    pub(super) fn seek(&mut self, position: f64, playing: bool) {
        if let Some(track) = self.track.as_mut() {
            track.disarm();
        }
        self.schedule(position, playing);
    }

    fn schedule(&mut self, position: f64, playing: bool) {
        let Some(track) = self.track.as_mut() else {
            return;
        };
        let Some(end) = track.end else {
            return;
        };
        if !playing {
            track.disarm();
        } else if track.alarm.is_none() {
            let key = track.key;
            let input = self.input.clone();
            let delay =
                Duration::from_secs_f64((end - position).clamp(0.01, u32::MAX as f64 / 1000.0));
            let alarm = glib::timeout_source_new(
                delay,
                Some("ZayMusic playback end"),
                glib::Priority::DEFAULT,
                move || {
                    input.emit(Msg::CheckEnd(key));
                    glib::ControlFlow::Break
                },
            );
            alarm.attach(None);
            track.alarm = Some(alarm);
        }
    }

    /// Wakeups are a hint. Buffering or a seek can move the clock away from
    /// the expected boundary. Only the playing pipeline can establish time.
    pub(super) fn reached(&mut self, key: Key, position: f64, playing: bool) -> bool {
        let Some(track) = self.track.as_mut().filter(|t| t.key == key) else {
            return false;
        };
        track.disarm();
        if playing && track.end.is_some_and(|end| position >= end) {
            return true;
        }
        self.schedule(position, playing);
        false
    }
}

fn same_server(uri: &str, server: Option<&reqwest::Url>) -> bool {
    server.is_some_and(|base| {
        reqwest::Url::parse(uri).is_ok_and(|url| {
            matches!(url.scheme(), "https" | "http") && url.origin() == base.origin()
        })
    })
}

fn boundary(length: f64, end: f64, position: f64) -> Option<f64> {
    if !end.is_finite() || end <= 0. || !position.is_finite() {
        return None;
    }
    // A seek may have landed inside the measured silence during the read.
    let result = end.max(position + 0.1);
    (result < length).then_some(result)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn late_measurement_cannot_move_the_clock_backwards_or_extend_a_track() {
        assert_eq!(boundary(30., 23., 2.), Some(23.));
        assert_eq!(boundary(30., 23., 27.), Some(27.1));
        assert_eq!(boundary(30., 23., 29.95), None);
        assert_eq!(boundary(30., 31., 1.), None);
        assert_eq!(boundary(30., f64::NAN, 1.), None);
    }

    #[test]
    fn only_the_selected_gateway_can_receive_analysis_requests() {
        let base = reqwest::Url::parse("https://music.test:8445").unwrap();
        assert!(same_server(
            "https://music.test:8445/rest/stream?id=s",
            Some(&base)
        ));
        for other in [
            "https://music.test/rest/stream",
            "http://music.test:8445/",
            "https://elsewhere.test:8445/",
            "file:///tmp/song",
        ] {
            assert!(!same_server(other, Some(&base)));
        }
    }
}
