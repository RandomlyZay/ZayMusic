//! GStreamer byte sources. For offline Opus we use the same seekable float
//! audio as the iPhone. Some remuxed Ogg files have a nonzero starting granule.
//! The stock demuxer can retain the pre-skip as extra frames between tracks.
//! Reads and indexing run on the streaming thread, never during URI selection.
use crate::tail_ranges::PlaybackRanges;
use gstreamer::{self as gst, prelude::*};
use std::{
    fs::File,
    os::unix::fs::FileExt,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering},
        Arc, OnceLock,
    },
};
use zay_core::OpusAudio;

const OFFLINE: &str = "appsrc://zaymusic/";
const BLOCK: u32 = 128 * 1024;

fn local_opus(uri: &str) -> Option<PathBuf> {
    let path = uri.strip_prefix(OFFLINE)?;
    let file = reqwest::Url::parse(&format!("file:///{path}")).ok()?;
    if file.query().is_some() || file.fragment().is_some() {
        return None;
    }
    let path = file.to_file_path().ok()?;
    path.extension()?
        .eq_ignore_ascii_case("opus")
        .then_some(path)
}

pub(super) fn prepared(uri: &str) -> bool {
    uri.starts_with(OFFLINE)
}

pub(super) fn is_local(uri: &str) -> bool {
    uri.starts_with("file:") || prepared(uri)
}

pub(super) fn select(player: &gst::Element, uri: &str) {
    if let Some(path) = uri.strip_prefix("file:///") {
        if path.ends_with(".opus") && gst::ElementFactory::find("appsrc").is_some() {
            player.set_property("uri", format!("{OFFLINE}{path}"));
            return;
        }
    }
    player.set_property("uri", uri);
}

enum Input {
    Wave(Arc<OpusAudio>),
    Original(File, u64),
    Ranges(Arc<PlaybackRanges>),
}

impl Input {
    fn local(path: &Path) -> Option<Self> {
        if let Ok(audio) = OpusAudio::playback_wave(path) {
            return Some(Self::Wave(audio));
        }
        // Leave long mixes beyond the WAVE size limit and unsupported
        // layouts to GStreamer's native demuxer.
        let file = File::open(path).ok()?;
        let meta = file.metadata().ok()?;
        (meta.is_file() && meta.len() > 0).then_some(Self::Original(file, meta.len()))
    }

    fn size(&self) -> u64 {
        match self {
            Self::Wave(audio) => audio.content_length(),
            Self::Original(_, size) => *size,
            Self::Ranges(ranges) => ranges.size(),
        }
    }

    fn read(&self, offset: u64, count: u32) -> Option<Vec<u8>> {
        match self {
            Self::Wave(audio) => audio.read(offset, count.min(BLOCK)).ok(),
            Self::Original(file, size) => {
                let n = u64::from(count.min(BLOCK)).min(size.saturating_sub(offset));
                let mut bytes = vec![0; n as usize];
                file.read_exact_at(&mut bytes, offset).ok()?;
                Some(bytes)
            }
            Self::Ranges(ranges) => ranges.bytes(offset, count as usize),
        }
    }
}

/// Keep the reader attached to one source. The current and preloaded items
/// can have different formats and service requests at the same time.
fn feed(
    source: &gst::Element,
    open: impl Fn() -> Option<Input> + Send + Sync + 'static,
    cancelled: Arc<AtomicBool>,
) {
    source.set_property_from_str("stream-type", "random-access");
    source.set_property("format", gst::Format::Bytes);
    let input = OnceLock::new();
    // source-setup can run on the main thread. Defer the index and final
    // decode until appsrc's first seek or read on its streaming thread.
    let reader = Arc::new(move |source: &gst::Element| {
        input
            .get_or_init(|| {
                let reader = open()?;
                source.set_property("size", i64::try_from(reader.size()).ok()?);
                Some(Arc::new(reader))
            })
            .clone()
    });
    let offset = Arc::new(AtomicU64::new(0));
    let cursor = offset.clone();
    let for_seek = reader.clone();
    source.connect("seek-data", false, move |args| {
        let ok = (|| {
            let pos = args.get(1)?.get::<u64>().ok()?;
            let source = args.first()?.get::<gst::Element>().ok()?;
            if pos > for_seek(&source)?.size() {
                return None;
            }
            cursor.store(pos, Ordering::SeqCst);
            Some(())
        })();
        Some(ok.is_some().to_value())
    });
    source.connect("need-data", false, move |args| {
        let source = args.first()?.get::<gst::Element>().ok()?;
        let requested = args.get(1)?.get::<u32>().ok()?;
        let pos = offset.load(Ordering::SeqCst);
        let bytes = reader(&source).and_then(|input| input.read(pos, requested));
        if bytes.is_none() && !cancelled.swap(true, Ordering::SeqCst) {
            // Never report a failed read as successful completion. For a
            // remote probe this also invalidates any partial measurement.
            gst::element_error!(source, gst::ResourceError::Read, ("Could not read audio"));
        }
        if let Some(bytes) = bytes.filter(|b| !b.is_empty() && !cancelled.load(Ordering::SeqCst)) {
            let next = pos + bytes.len() as u64;
            let mut buffer = gst::Buffer::from_mut_slice(bytes);
            if let Some(data) = buffer.get_mut() {
                data.set_offset(pos);
                data.set_offset_end(next);
            }
            offset.store(next, Ordering::SeqCst);
            let _ = source.emit_by_name::<gst::FlowReturn>("push-buffer", &[&buffer]);
        } else {
            let _ = source.emit_by_name::<gst::FlowReturn>("end-of-stream", &[]);
        }
        None
    });
}

pub(super) fn connect(player: &gst::Element) {
    player.connect("source-setup", false, |args| {
        let source = args.get(1)?.get::<gst::Element>().ok()?;
        if source.factory().is_none_or(|f| f.name() != "appsrc") {
            return None;
        }
        let uri = source.dynamic_cast_ref::<gst::URIHandler>()?.uri()?;
        let path = local_opus(&uri)?;
        feed(
            &source,
            move || Input::local(&path),
            Arc::new(AtomicBool::new(false)),
        );
        None
    });
}

pub(super) fn configure_probe(
    player: &gst::Element,
    uri: &str,
    duration: f64,
    cancelled: Arc<AtomicBool>,
) -> Option<()> {
    if uri.starts_with("file:") {
        player.set_property("uri", uri);
        return Some(());
    }
    gst::ElementFactory::find("appsrc")?;
    let ranges = Arc::new(PlaybackRanges::load(uri, duration, &cancelled)?);
    player.connect("source-setup", false, move |args| {
        let source = args.get(1)?.get::<gst::Element>().ok()?;
        if source.factory().is_none_or(|f| f.name() != "appsrc") {
            cancelled.store(true, Ordering::SeqCst);
            return None;
        }
        source.set_property("size", i64::try_from(ranges.size()).ok()?);
        let ranges = ranges.clone();
        feed(
            &source,
            move || Some(Input::Ranges(ranges.clone())),
            cancelled.clone(),
        );
        None
    });
    player.set_property("uri", "appsrc://");
    Some(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_local_opus_uses_the_virtual_wave_reader() {
        let path = Path::new("/home/space here/audio/É #1.opus");
        let url = reqwest::Url::from_file_path(path).unwrap();
        let internal = format!(
            "{OFFLINE}{}",
            url.as_str().strip_prefix("file:///").unwrap()
        );
        assert_eq!(local_opus(&internal).as_deref(), Some(path));
        assert!(is_local(&internal) && prepared(&internal));
        assert!(is_local(url.as_str()) && !prepared(url.as_str()));
        for uri in [
            "appsrc://",
            "appsrc://zaymusic/audio/a.mp3",
            "appsrc://zaymusic/audio/a.opus?name=b.opus",
            "appsrc://zaymusic/audio/a.opus#part",
            "https://music.test/file.opus",
            "file:///audio/a.opus",
        ] {
            assert!(local_opus(uri).is_none());
        }
    }

    #[test]
    fn original_byte_fallback_preserves_offsets_and_end_of_file() {
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("Cargo.toml");
        let data = std::fs::read(&path).unwrap();
        let source = Input::local(&path).unwrap();
        assert_eq!(source.size(), data.len() as u64);
        assert_eq!(source.read(7, 11).unwrap(), data[7..18]);
        assert_eq!(
            source.read(source.size() - 2, 32).unwrap(),
            data[data.len() - 2..]
        );
        assert!(source.read(source.size(), 4).unwrap().is_empty());
        assert_eq!(source.read(0, 5).unwrap(), data[..5]);
    }
}
