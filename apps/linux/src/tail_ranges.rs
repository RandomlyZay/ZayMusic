//! Head and tail of one remote media item, kept as pure in-memory buffers.
//! Bytes in the gap between them are unknown, so reads never invent them.
//! Mirrors apps/ios/ZayMusic/Logic/PlaybackRanges.swift and the range loading
//! in apps/ios/ZayMusic/PlaybackAudio.swift.

use std::io::Read;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

const PREFIX_SIZE: u64 = 96 * 1024;
const SUFFIX_MIN: u64 = 192 * 1024;
const SUFFIX_MAX: u64 = 1_536 * 1024;
const REQUEST_TIMEOUT: Duration = Duration::from_secs(10);

pub(super) struct PlaybackRanges {
    size: u64,
    prefix: Vec<u8>,
    suffix: Vec<u8>,
}

impl PlaybackRanges {
    fn from_parts(size: u64, prefix: Vec<u8>, suffix: Vec<u8>) -> Option<Self> {
        let prefix_len = u64::try_from(prefix.len()).ok()?;
        let suffix_len = u64::try_from(suffix.len()).ok()?;
        if size < prefix_len || size - prefix_len < suffix_len {
            return None;
        }
        Some(Self {
            size,
            prefix,
            suffix,
        })
    }

    /// Loads the prefix and suffix ranges of a remote item. Returns `None`
    /// on any malformed URL, HTTP, validation or cancellation failure.
    pub(super) fn load(uri: &str, duration: f64, cancelled: &AtomicBool) -> Option<Self> {
        let url = parse_media_url(uri)?;
        if is_cancelled(cancelled) {
            return None;
        }
        let client = reqwest::blocking::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .timeout(REQUEST_TIMEOUT)
            .build()
            .ok()?;
        let (prefix, size, tag) = read_range(&client, &url, 0, PREFIX_SIZE, None, cancelled)?;
        if size == u64::try_from(prefix.len()).ok()? {
            return Self::from_parts(size, prefix, Vec::new());
        }
        let length = suffix_size(size, duration);
        if length == 0 || is_cancelled(cancelled) {
            return None;
        }
        let start = size.checked_sub(length)?;
        let (suffix, total, _) =
            read_range(&client, &url, start, length, tag.as_deref(), cancelled)?;
        if size != total {
            return None;
        }
        Self::from_parts(size, prefix, suffix)
    }

    pub(super) fn size(&self) -> u64 {
        self.size
    }

    /// Reads requested bytes from the cached ranges, truncating at EOF.
    /// Returns `None` when any needed byte falls outside both ranges, and an
    /// empty vector at or past EOF.
    pub(super) fn bytes(&self, offset: u64, count: usize) -> Option<Vec<u8>> {
        if offset >= self.size {
            return Some(Vec::new());
        }
        let available = self.size - offset;
        let requested = u64::try_from(count).unwrap_or(u64::MAX);
        let take = requested.min(available);
        let end = offset.checked_add(take)?;
        let head_count = u64::try_from(self.prefix.len()).ok()?;
        let tail_start = self
            .size
            .checked_sub(u64::try_from(self.suffix.len()).ok()?)?;
        let mut next = offset;
        let mut result = Vec::new();
        if next < head_count {
            let stop = end.min(head_count);
            let lower = usize::try_from(next).ok()?;
            let upper = usize::try_from(stop).ok()?;
            result.extend_from_slice(self.prefix.get(lower..upper)?);
            next = stop;
        }
        if next < end {
            if next < tail_start {
                return None;
            }
            let lower = usize::try_from(next - tail_start).ok()?;
            let upper = usize::try_from(end - tail_start).ok()?;
            result.extend_from_slice(self.suffix.get(lower..upper)?);
        }
        Some(result)
    }
}

fn parse_media_url(uri: &str) -> Option<reqwest::Url> {
    let mut url = reqwest::Url::parse(uri).ok()?;
    if !matches!(url.scheme(), "http" | "https")
        || url.host_str().is_none_or(str::is_empty)
        || !url.username().is_empty()
        || url.password().is_some()
    {
        return None;
    }
    let last_segment = url.path().rsplit('/').next().unwrap_or_default();
    if last_segment
        .rsplit_once('.')
        .is_some_and(|(_, extension)| extension.eq_ignore_ascii_case("m3u8"))
    {
        return None;
    }
    url.set_fragment(None);
    Some(url)
}

fn read_range(
    client: &reqwest::blocking::Client,
    url: &reqwest::Url,
    start: u64,
    count: u64,
    validator: Option<&str>,
    cancelled: &AtomicBool,
) -> Option<(Vec<u8>, u64, Option<String>)> {
    if is_cancelled(cancelled) || count == 0 {
        return None;
    }
    let last = start.checked_add(count.checked_sub(1)?)?;
    let mut request = client
        .get(url.clone())
        .header(reqwest::header::RANGE, format!("bytes={start}-{last}"))
        .header(reqwest::header::ACCEPT_ENCODING, "identity");
    if let Some(validator) = validator {
        request = request.header(reqwest::header::IF_RANGE, validator);
    }
    let mut response = request.send().ok()?;
    if is_cancelled(cancelled) || response.status() != reqwest::StatusCode::PARTIAL_CONTENT {
        return None;
    }
    // Reject an ignored range before downloading the entire recording.
    let content_range = response
        .headers()
        .get(reqwest::header::CONTENT_RANGE)
        .and_then(|value| value.to_str().ok());
    let size = file_size(content_range, start, count)?;
    let tag = response
        .headers()
        .get(reqwest::header::ETAG)
        .and_then(|value| value.to_str().ok())
        .map(str::to_owned);
    if validator.is_some() && tag.as_deref() != validator {
        return None;
    }
    let expected = count.min(size.checked_sub(start)?);
    let expected_len = usize::try_from(expected).ok()?;
    let mut bytes = Vec::with_capacity(expected_len);
    let mut buffer = [0u8; 16 * 1024];
    loop {
        if is_cancelled(cancelled) {
            return None;
        }
        let remaining = expected_len - bytes.len();
        let max_read = remaining.saturating_add(1).min(buffer.len());
        let read = loop {
            match response.read(&mut buffer[..max_read]) {
                Ok(read) => break read,
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => return None,
            }
        };
        if read == 0 {
            break;
        }
        if read > remaining {
            return None;
        }
        bytes.extend_from_slice(&buffer[..read]);
    }
    if bytes.len() != expected_len {
        return None;
    }
    if is_cancelled(cancelled) {
        return None;
    }
    let strong_tag = tag.filter(|value| !value.starts_with("W/"));
    Some((bytes, size, strong_tag))
}

/// Parses an exact `bytes first-last/total` response for the request,
/// accepting a shorter response only when it ends at the item's EOF.
fn file_size(content_range: Option<&str>, offset: u64, count: u64) -> Option<u64> {
    let content_range = content_range?;
    if offset == u64::MAX || count == 0 {
        return None;
    }
    let mut fields = content_range.split(' ');
    let unit = fields.next()?;
    let specification = fields.next()?;
    if fields.next().is_some() || !unit.eq_ignore_ascii_case("bytes") {
        return None;
    }
    let (bounds, total) = specification.split_once('/')?;
    if total.contains('/') {
        return None;
    }
    let (first, last) = bounds.split_once('-')?;
    if last.contains('-') {
        return None;
    }
    let first = parse_digits(first)?;
    let last = parse_digits(last)?;
    let total = parse_digits(total)?;
    if first != offset || last < first || last >= total {
        return None;
    }
    let length = last - first + 1;
    if length != count.min(total - first) {
        return None;
    }
    Some(total)
}

/// Covers about 13 seconds at the item's average bitrate plus margin,
/// bounded between 192 KiB and 1.5 MiB and capped so it never overlaps
/// the prefix.
fn suffix_size(file_size: u64, duration: f64) -> u64 {
    let Some(available) = file_size
        .checked_sub(PREFIX_SIZE)
        .filter(|&value| value > 0)
    else {
        return 0;
    };
    let estimate = if duration.is_finite() && duration > 0.0 {
        (file_size as f64) / duration * 13.0 * 1.25
    } else {
        0.0
    };
    let requested = estimate
        .max(SUFFIX_MIN as f64)
        .min(SUFFIX_MAX as f64)
        .ceil() as u64;
    requested.min(available)
}

fn parse_digits(text: &str) -> Option<u64> {
    if text.is_empty() || !text.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    text.parse::<u64>().ok()
}

fn is_cancelled(cancelled: &AtomicBool) -> bool {
    cancelled.load(Ordering::Acquire)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn content_range_accepts_only_exact_formats() {
        assert_eq!(file_size(Some("bytes 0-99/1000"), 0, 100), Some(1000));
        assert_eq!(file_size(Some("bytes 900-999/1000"), 900, 100), Some(1000));
        assert_eq!(file_size(Some("bytes 0-9/10"), 0, 100), Some(10));
        assert_eq!(file_size(Some("bytes 0-0/1"), 0, 1), Some(1));
        assert_eq!(
            file_size(
                Some("bytes 18446744073709551614-18446744073709551614/18446744073709551615"),
                u64::MAX - 1,
                2
            ),
            Some(u64::MAX)
        );

        let malformed: [Option<&str>; 20] = [
            None,
            Some(""),
            Some("bytes */1000"),
            Some("bytes 0-99/*"),
            Some("bytes 0-99"),
            Some("bytes -1-99/1000"),
            Some("bytes 100-0/1000"),
            Some("bytes 0-1000/1000"),
            Some("bytes 0-99/0"),
            Some("items 0-99/1000"),
            Some("bytes 0-99/1000, 1-2/3"),
            Some("bytes 0-99/1000 "),
            Some("bytes  0-99/1000"),
            Some("bytes 0-98/1000"),
            Some("bytes 1-100/1000"),
            Some("bytes 0-100/1000"),
            Some("bytes 0-99/1000/1"),
            Some("bytes 0-9-9/1000"),
            Some("bytes 0-99999999999999999999/1000"),
            Some("bytes 0-99/99999999999999999999"),
        ];
        for range in malformed {
            assert_eq!(file_size(range, 0, 100), None, "{range:?}");
        }
        assert_eq!(file_size(Some("bytes 0-99/1000"), u64::MAX, 100), None);
        assert_eq!(file_size(Some("bytes 0-99/1000"), 0, 0), None);
        assert_eq!(file_size(Some("bytes 0-0/1"), 1, 1), None);
    }

    #[test]
    fn bytes_read_known_ranges_and_refuse_the_gap() {
        let prefix: Vec<u8> = (0..100).collect();
        let suffix: Vec<u8> = (0..50).map(|value| 200 + value % 55).collect();
        let ranges = PlaybackRanges::from_parts(10_000, prefix.clone(), suffix.clone()).unwrap();

        assert_eq!(ranges.bytes(0, 5), Some(prefix[0..5].to_vec()));
        assert_eq!(ranges.bytes(95, 5), Some(prefix[95..100].to_vec()));
        assert_eq!(ranges.bytes(9950, 50), Some(suffix.clone()));
        assert_eq!(ranges.bytes(9998, 100), Some(suffix[48..50].to_vec()));
        assert_eq!(ranges.bytes(0, 0), Some(Vec::new()));
        assert_eq!(ranges.bytes(10_000, 10), Some(Vec::new()));
        assert_eq!(ranges.bytes(u64::MAX, usize::MAX), Some(Vec::new()));

        assert_eq!(ranges.bytes(98, 52), None);
        assert_eq!(ranges.bytes(100, 1), None);
        assert_eq!(ranges.bytes(9900, 10), None);
        assert_eq!(ranges.bytes(50, 100_000), None);
    }

    #[test]
    fn adjacent_small_item_is_seamless_and_validates_sizes() {
        let whole: Vec<u8> = (0..200).map(|value| (value % 251) as u8).collect();
        let ranges =
            PlaybackRanges::from_parts(200, whole[0..100].to_vec(), whole[100..200].to_vec())
                .unwrap();

        assert_eq!(ranges.size(), 200);
        assert_eq!(ranges.bytes(0, 200), Some(whole.clone()));
        assert_eq!(ranges.bytes(37, 150), Some(whole[37..187].to_vec()));
        assert_eq!(ranges.bytes(0, 1000), Some(whole.clone()));
        assert_eq!(ranges.bytes(100, 100), Some(whole[100..200].to_vec()));
        assert_eq!(ranges.bytes(200, 1), Some(Vec::new()));

        assert!(PlaybackRanges::from_parts(100, whole[0..101].to_vec(), Vec::new()).is_none());
        assert!(PlaybackRanges::from_parts(100, Vec::new(), whole[0..101].to_vec()).is_none());
        assert!(
            PlaybackRanges::from_parts(100, whole[0..60].to_vec(), whole[0..41].to_vec()).is_none()
        );
        assert!(
            PlaybackRanges::from_parts(100, whole[0..60].to_vec(), whole[0..40].to_vec()).is_some()
        );
        assert!(PlaybackRanges::from_parts(0, Vec::new(), Vec::new()).is_some());
    }

    #[test]
    fn suffix_size_is_bounded_and_never_overlaps_prefix() {
        let minimum = 192 * 1024;
        let maximum = 1_536 * 1024;
        assert_eq!(suffix_size(1_000_000, 3600.0), minimum);
        assert_eq!(suffix_size(100_000_000, 10.0), maximum);
        assert_eq!(suffix_size(4_000_000, 300.0), 216_667);

        assert_eq!(suffix_size(300_000, 1.0), 300_000 - PREFIX_SIZE);
        assert_eq!(suffix_size(PREFIX_SIZE, 30.0), 0);
        assert_eq!(suffix_size(50_000, 30.0), 0);
        assert_eq!(suffix_size(PREFIX_SIZE + 1, 30.0), 1);
        assert_eq!(suffix_size(0, 30.0), 0);

        for duration in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY, 0.0, -1.0] {
            assert_eq!(suffix_size(1_000_000, duration), minimum);
        }
        assert_eq!(suffix_size(u64::MAX, f64::from_bits(1)), maximum);
    }

    #[test]
    fn media_url_rejects_unsafe_forms() {
        assert!(parse_media_url("https://example.com/song.flac").is_some());
        assert!(parse_media_url("http://example.com/song.flac").is_some());
        assert!(parse_media_url("ftp://example.com/song.flac").is_none());
        assert!(parse_media_url("https://user@example.com/song.flac").is_none());
        assert!(parse_media_url("https://user:pass@example.com/song.flac").is_none());
        assert!(parse_media_url("https://example.com/song.m3u8").is_none());
        assert!(parse_media_url("https://example.com/song.M3U8?token=1").is_none());
        assert!(parse_media_url("file:///tmp/song.flac").is_none());
        assert!(parse_media_url("not a url").is_none());
    }

    #[test]
    fn cancelled_flag_stops_before_network() {
        let cancelled = AtomicBool::new(true);
        assert!(
            PlaybackRanges::load("https://example.invalid/song.flac", 30.0, &cancelled).is_none()
        );
    }
}
