//! Input for the independent end-of-track decoder. For HTTP the decoder
//! sees only the verified ranges, never a second unrestricted media stream.
use crate::tail_ranges::PlaybackRanges;
use gstreamer::{self as gst, prelude::*};
use std::sync::{
    atomic::{AtomicBool, AtomicU64, Ordering},
    Arc,
};

pub(super) fn configure(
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
    let size = i64::try_from(ranges.size()).ok()?;
    player.connect("source-setup", false, move |args| {
        let source = args.get(1)?.get::<gst::Element>().ok()?;
        if source
            .factory()
            .is_none_or(|factory| factory.name() != "appsrc")
        {
            cancelled.store(true, Ordering::SeqCst);
            return None;
        }
        source.set_property_from_str("stream-type", "random-access");
        source.set_property("format", gst::Format::Bytes);
        source.set_property("size", size);
        let offset = Arc::new(AtomicU64::new(0));
        let cursor = offset.clone();
        source.connect("seek-data", false, move |args| {
            let Ok(pos) = args[1].get::<u64>() else {
                return Some(false.to_value());
            };
            cursor.store(pos, Ordering::SeqCst);
            Some((pos <= size as u64).to_value())
        });
        let ranges = ranges.clone();
        let cancelled = cancelled.clone();
        source.connect("need-data", false, move |args| {
            let source = args.first()?.get::<gst::Element>().ok()?;
            let requested = args.get(1)?.get::<u32>().ok()?;
            let pos = offset.load(Ordering::SeqCst);
            let bytes = ranges.bytes(pos, requested as usize);
            if bytes.is_none() {
                // A hole is an analysis failure, never a shortened recording.
                cancelled.store(true, Ordering::SeqCst);
            }
            if let Some(bytes) =
                bytes.filter(|b| !b.is_empty() && !cancelled.load(Ordering::SeqCst))
            {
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
        None
    });
    player.set_property("uri", "appsrc://");
    Some(())
}
