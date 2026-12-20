//! Offline audio. Keep the Ogg Opus file intact and expose a seekable,
//! 32-bit float stream to AVQueuePlayer and GStreamer. Only a page index and one decoded
//! packet stay in memory. Neither playback nor verification writes PCM to disk.
use crate::{err, playback_tail::PlaybackTail, CoreError, Result};
use ::opus::{packet, Channels, Decoder};
use ogg::{reading::PacketReader, Packet};
use std::{
    fs::File,
    io::{BufRead, BufReader, Seek, SeekFrom},
    path::Path,
    sync::{Arc, Mutex},
};

const RATE: u32 = 48_000;
const MAX_FRAMES: usize = 5_760; // 120 ms per Opus packet

// RFC 7845 §4.6 requires at least 80 ms. Use a full second so the
// predictor also settles on sustained tones after random access.
const PREROLL: u64 = RATE as u64;
const WAVE_HEADER: u64 = 58;
const READ_LIMIT: u32 = 128 * 1024;
type Reader = PacketReader<BufReader<File>>;

fn invalid() -> CoreError {
    err("Could not verify the original Opus audio.")
}

fn next(reader: &mut Reader) -> Result<Packet> {
    reader.read_packet_expected().map_err(|_| invalid())
}

struct Audio {
    reader: Reader,
    decoder: Decoder,
    channels: u16,
    skip: u64,
    // (first frame before pre-skip, byte offset) of independently readable pages.
    pages: Vec<(u64, u64)>,
    header: Vec<u8>,
    length: u64,
    // Coordinates and samples of the most recently decoded packet.
    start: u64,
    end: u64,
    samples: Vec<f32>,
}

impl Audio {
    fn open(path: &Path, verify: bool, expected_size: Option<u64>) -> Result<Self> {
        let file = File::open(path).map_err(|_| invalid())?;
        let size = file.metadata().map_err(|_| invalid())?.len();
        if expected_size.is_some_and(|n| n != size) {
            return Err(invalid());
        }
        // PacketReader verifies each Ogg page checksum, including multi-page art.
        let mut reader = PacketReader::new(BufReader::new(file));
        let head = next(&mut reader)?;
        let serial = head.stream_serial();
        let h = &head.data;
        if !head.first_in_stream()
            || !head.last_in_page()
            || h.len() < 19
            || !h.starts_with(b"OpusHead")
            || h[8] > 15
            || h[18] != 0
        {
            return Err(invalid());
        }
        let channels = match h[9] {
            1 => Channels::Mono,
            2 => Channels::Stereo,
            _ => return Err(invalid()),
        };
        let mut decoder = Decoder::new(RATE, channels).map_err(|_| invalid())?;
        let skip = u16::from_le_bytes([h[10], h[11]]) as u64;
        let gain = i16::from_le_bytes([h[16], h[17]]);
        decoder.set_gain(gain.into()).map_err(|_| invalid())?;
        let channels = h[9] as u16;
        let tags = next(&mut reader)?;
        if tags.stream_serial() != serial
            || !tags.last_in_page()
            || !tags.data.starts_with(b"OpusTags")
        {
            return Err(invalid());
        }
        drop(tags);
        let first = reader.get_mut().stream_position().map_err(|_| invalid())?;
        let mut pages = vec![(0, first)];
        let mut samples = vec![0.0; MAX_FRAMES * channels as usize];
        let mut frames = 0u64;
        let mut origin = None;
        let mut previous_page = 0;
        let audible = loop {
            let p = next(&mut reader)?;
            if p.stream_serial() != serial || p.data.is_empty() || p.data.len() > 61_440 {
                return Err(invalid());
            }
            // Fully decode the staged copy once before retiring any previous download.
            // Playback builds the same small seek index by reading packet durations.
            let count = if verify {
                decoder.decode_float(&p.data, &mut samples, false)
            } else {
                packet::get_nb_samples(&p.data, RATE)
            }
            .map_err(|_| invalid())?;
            if count == 0 || count > MAX_FRAMES {
                return Err(invalid());
            }
            frames += count as u64;
            if !p.last_in_page() {
                continue;
            }
            // Remuxed web sources can start at a nonzero granule. The final
            // granule trims encoder padding and is distinct from OpusHead pre-skip.
            let gp = p.absgp_page();
            let base = *origin.get_or_insert_with(|| gp.saturating_sub(frames));
            let through = gp.checked_sub(base).ok_or_else(invalid)?;
            if p.last_in_stream() {
                if through <= skip
                    || through < previous_page
                    || through > frames
                    || reader.get_mut().stream_position().map_err(|_| invalid())? != size
                {
                    return Err(invalid());
                }
                break through - skip;
            }
            if through != frames {
                return Err(invalid());
            }
            previous_page = frames;
            let file = reader.get_mut();
            let offset = file.stream_position().map_err(|_| invalid())?;
            // Don't jump into the middle of a packet spanning multiple pages.
            let peek = file.fill_buf().map_err(|_| invalid())?;
            if peek.len() >= 6 && peek.starts_with(b"OggS") && peek[5] & 1 == 0 {
                pages.push((frames, offset));
            }
        };
        let pcm_bytes = audible
            .checked_mul(u64::from(channels) * 4)
            .ok_or_else(invalid)?;
        let prefer_caf = path
            .file_name()
            .is_some_and(|n| n.as_encoded_bytes().ends_with(b".caf.zopus"));
        let header = playback_header(channels, pcm_bytes, prefer_caf)?;
        let length = header.len() as u64 + pcm_bytes;
        reader
            .seek_bytes(SeekFrom::Start(first))
            .map_err(|_| invalid())?;
        if verify {
            decoder.reset_state().map_err(|_| invalid())?;
        }
        Ok(Self {
            reader,
            decoder,
            channels,
            skip,
            pages,
            header,
            length,
            start: 0,
            end: 0,
            samples,
        })
    }

    fn load_frame(&mut self, frame: u64) -> Result<()> {
        if frame < self.start || frame > self.end + PREROLL {
            let seek_to = frame.saturating_sub(PREROLL);
            let index = self.pages.partition_point(|&(at, _)| at <= seek_to) - 1;
            let (start, offset) = self.pages[index];
            self.reader
                .seek_bytes(SeekFrom::Start(offset))
                .map_err(|_| invalid())?;
            self.decoder.reset_state().map_err(|_| invalid())?;
            self.start = start;
            self.end = start;
        }
        while frame >= self.end {
            let p = next(&mut self.reader)?;
            let count = self
                .decoder
                .decode_float(&p.data, &mut self.samples, false)
                .map_err(|_| invalid())?;
            if count == 0 {
                return Err(invalid());
            }
            self.start = self.end;
            self.end += count as u64;
        }
        Ok(())
    }

    fn read(&mut self, offset: u64, length: u32) -> Result<Vec<u8>> {
        if length > READ_LIMIT {
            return Err(err("Audio read is too large."));
        }
        let size = self.length.saturating_sub(offset).min(length as u64) as usize;
        if size == 0 {
            return Ok(Vec::new());
        }
        let mut out = Vec::with_capacity(size);
        let header_size = self.header.len() as u64;
        if offset < header_size {
            let n = (header_size - offset).min(size as u64) as usize;
            out.extend_from_slice(&self.header[offset as usize..][..n]);
        }
        let stride = u64::from(self.channels) * 4;
        let mut pos = offset.saturating_sub(header_size) + self.skip * stride;
        while out.len() < size {
            self.load_frame(pos / stride)?;
            let within = (pos - self.start * stride) as usize;
            let take = ((self.end * stride - pos) as usize).min(size - out.len());
            // AVFoundation can ask for a byte range starting inside a single sample.
            let mut skip = within % 4;
            let mut left = take;
            for sample in &self.samples[within / 4..(within + take).div_ceil(4)] {
                let n = left.min(4 - skip);
                out.extend_from_slice(&sample.to_le_bytes()[skip..skip + n]);
                left -= n;
                skip = 0;
            }
            pos += take as u64;
        }
        Ok(out)
    }

    /// Limit only the virtual WAVE stream. The player can then queue the next
    /// sample at the verified boundary without stopping its output device.
    fn apply_playback_end(&mut self) -> Result<()> {
        if !self.header.starts_with(b"RIFF") {
            return Err(invalid());
        }
        let stride = u64::from(self.channels) * 4;
        let frames = (self.length - WAVE_HEADER) / stride;
        if frames <= u64::from(RATE) {
            return Ok(());
        }
        let channels = usize::from(self.channels);
        let rate = f64::from(RATE);
        let mut tail = PlaybackTail::new(frames as i64, rate, channels).ok_or_else(invalid)?;
        while tail.remaining() > 0 {
            let at = self.skip + tail.cursor() as u64;
            self.load_frame(at)?;
            let first = (at - self.start) as usize * channels;
            let count = (self.end - at).min(tail.remaining() as u64) as usize * channels;
            if !tail.append(&self.samples[first..first + count]) {
                return Err(invalid());
            }
        }
        if let Some(end) = tail.end_time(frames as f64 / rate) {
            let length = WAVE_HEADER + (end * rate).round() as u64 * stride;
            self.header = wave_header(self.channels, length)?;
            self.length = length;
        }
        Ok(())
    }
}

/// Keep ordinary songs on the existing WAVE path. Very long mixes can fit
/// comfortably on disk as Opus but exceed RIFF's 32-bit decoded size. Use
/// Apple's 64-bit Core Audio Format for those same interleaved float samples.
fn playback_header(channels: u16, bytes: u64, prefer_caf: bool) -> Result<Vec<u8>> {
    if !prefer_caf && bytes <= u64::from(u32::MAX) - WAVE_HEADER {
        return wave_header(channels, WAVE_HEADER + bytes);
    }
    // Both the CAF chunk and AVFoundation's content length are signed 64-bit.
    if bytes > i64::MAX as u64 - 68 {
        return Err(invalid());
    }
    let mut h = Vec::with_capacity(68);
    h.extend(b"caff\0\x01\0\0desc");
    h.extend(32u64.to_be_bytes());
    h.extend(f64::from(RATE).to_be_bytes());
    h.extend(b"lpcm");
    h.extend(3u32.to_be_bytes()); // float, little-endian
    h.extend((u32::from(channels) * 4).to_be_bytes());
    h.extend(1u32.to_be_bytes()); // one frame per packet
    h.extend(u32::from(channels).to_be_bytes());
    h.extend(32u32.to_be_bytes());
    h.extend(b"data");
    h.extend((bytes + 4).to_be_bytes());
    h.extend(0u32.to_be_bytes()); // edit count
    debug_assert_eq!(h.len(), 68);
    Ok(h)
}

/// WAVE_FORMAT_IEEE_FLOAT with a fact chunk. libopus samples never pass
/// through an integer quantizer, a resampler, or a second lossy codec.
fn wave_header(channels: u16, length: u64) -> Result<Vec<u8>> {
    let length = u32::try_from(length).map_err(|_| invalid())?;
    let data = length - WAVE_HEADER as u32;
    let stride = channels * 4;
    let mut h = Vec::with_capacity(WAVE_HEADER as usize);
    h.extend(b"RIFF");
    h.extend((length - 8).to_le_bytes());
    h.extend(b"WAVEfmt ");
    h.extend(18u32.to_le_bytes());
    h.extend(3u16.to_le_bytes());
    h.extend(channels.to_le_bytes());
    h.extend(RATE.to_le_bytes());
    h.extend((RATE * u32::from(stride)).to_le_bytes());
    h.extend(stride.to_le_bytes());
    h.extend(32u16.to_le_bytes());
    h.extend(0u16.to_le_bytes());
    h.extend(b"fact");
    h.extend(4u32.to_le_bytes());
    h.extend((data / u32::from(stride)).to_le_bytes());
    h.extend(b"data");
    h.extend(data.to_le_bytes());
    debug_assert_eq!(h.len(), WAVE_HEADER as usize);
    Ok(h)
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum PlaybackFormat {
    Wave,
    Caf,
}

pub(crate) fn verify_download(
    path: &Path,
    expected_size: Option<u64>,
    duration: f64,
) -> Result<PlaybackFormat> {
    let audio = Audio::open(path, true, expected_size)?;
    let seconds = (audio.length - audio.header.len() as u64) as f64
        / (RATE as f64 * audio.channels as f64 * 4.);
    // The server reports whole seconds. An otherwise valid short file must
    // never replace a full-length download.
    if duration > 0. && (seconds - duration).abs() > 2. {
        return Err(invalid());
    }
    Ok(if audio.header.starts_with(b"caff") {
        PlaybackFormat::Caf
    } else {
        PlaybackFormat::Wave
    })
}

#[derive(uniffi::Object)]
pub struct OpusAudio {
    audio: Mutex<Audio>,
    length: u64,
}

impl OpusAudio {
    /// The GStreamer reader prepares the final length before preroll. The
    /// AVFoundation reader below still delivers the entire original stream.
    pub fn playback_wave(path: &Path) -> Result<Arc<Self>> {
        let mut audio = Audio::open(path, false, None)?;
        audio.apply_playback_end()?;
        Ok(Self::from_audio(audio))
    }

    fn from_audio(audio: Audio) -> Arc<Self> {
        Arc::new(Self {
            length: audio.length,
            audio: Mutex::new(audio),
        })
    }
}

#[uniffi::export]
impl OpusAudio {
    #[uniffi::constructor]
    pub fn new(path: String) -> Result<Arc<Self>> {
        let audio = Audio::open(Path::new(&path), false, None)?;
        Ok(Self::from_audio(audio))
    }

    pub fn content_length(&self) -> u64 {
        self.length
    }

    pub fn read(&self, offset: u64, length: u32) -> Result<Vec<u8>> {
        self.audio
            .lock()
            .map_err(|_| invalid())?
            .read(offset, length)
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use ::opus::{Application, Encoder};
    use ogg::writing::{PacketWriteEndInfo::*, PacketWriter};
    use std::path::PathBuf;

    pub(crate) fn fixture(stereo: bool, packets: usize) -> (Vec<u8>, Vec<u8>) {
        fixture_with_sound(stereo, packets, |_| true)
    }

    fn fixture_with_sound(
        stereo: bool,
        packets: usize,
        audible: impl Fn(usize) -> bool,
    ) -> (Vec<u8>, Vec<u8>) {
        let channels = if stereo {
            Channels::Stereo
        } else {
            Channels::Mono
        };
        let stride = if stereo { 2 } else { 1 };
        let mut enc = Encoder::new(RATE, channels, Application::Audio).unwrap();
        let mut dec = Decoder::new(RATE, channels).unwrap();
        let mut writer = PacketWriter::new(Vec::new());
        let mut head = b"OpusHead\x01\x02\x38\x01\x80\xbb\0\0\0\0\0".to_vec();
        head[9] = stride as u8;
        writer.write_packet(head, 1, EndPage, 0).unwrap();
        let mut tags = b"OpusTags\0\0\0\0\0\0\0\0".to_vec();
        if stereo {
            tags.resize(80_000, 0);
        } // comment packet spanning two pages
        writer.write_packet(tags, 1, EndPage, 0).unwrap();
        let mut pcm = Vec::new();
        for i in 0..packets {
            let mut input = (0..960 * stride)
                .map(|k| ((i * 960 * stride + k) as f32 * 0.047).sin() * 0.25)
                .collect::<Vec<_>>();
            if !audible(i) {
                input.fill(0.);
            }
            let mut bytes = vec![0; 4_096];
            let count = enc.encode_float(&input, &mut bytes).unwrap();
            bytes.truncate(count);
            let mut decoded = vec![0.0; 960 * stride];
            assert_eq!(dec.decode_float(&bytes, &mut decoded, false).unwrap(), 960);
            pcm.extend(decoded.iter().flat_map(|sample| sample.to_le_bytes()));
            let last = i + 1 == packets;
            let end = if last {
                EndStream
            } else if (i + 1) % 10 == 0 {
                EndPage
            } else {
                NormalPacket
            };
            // Mirrors a real library stream with a nonzero initial granule.
            let gp = 360 + (i as u64 + 1) * 960 - if last { 87 } else { 0 };
            writer.write_packet(bytes, 1, end, gp).unwrap();
        }
        let pcm = pcm[312 * stride * 4..pcm.len() - 87 * stride * 4].to_vec();
        (writer.into_inner(), pcm)
    }

    struct Temp(PathBuf);
    impl Temp {
        fn with(data: &[u8]) -> Self {
            let path =
                std::env::temp_dir().join(format!("zay-opus-{}.zopus", rand::random::<u64>()));
            std::fs::write(&path, data).unwrap();
            Self(path)
        }
    }
    impl Drop for Temp {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }

    #[test]
    fn reads_the_original_float_samples_with_gapless_trim_and_arbitrary_byte_boundaries() {
        for stereo in [false, true] {
            let (bytes, pcm) = fixture(stereo, 53);
            let file = Temp::with(&bytes);
            verify_download(&file.0, Some(bytes.len() as u64), 1.).unwrap();
            let audio = OpusAudio::new(file.0.to_string_lossy().into()).unwrap();
            let length = audio.content_length();
            assert_eq!(length, WAVE_HEADER + pcm.len() as u64);
            let mut wave = Vec::new();
            for chunk in [2, 5, 47, 7, 290, 16_387, 128 * 1024].into_iter().cycle() {
                if wave.len() as u64 >= length {
                    break;
                }
                wave.extend(audio.read(wave.len() as u64, chunk).unwrap());
            }
            assert_eq!(&wave[..4], b"RIFF");
            assert_eq!(&wave[8..16], b"WAVEfmt ");
            assert_eq!(&wave[20..24], &[3, 0, if stereo { 2 } else { 1 }, 0]);
            assert_eq!(&wave[50..54], b"data");
            assert_eq!(
                u32::from_le_bytes(wave[54..58].try_into().unwrap()) as usize,
                pcm.len()
            );
            assert!(wave[WAVE_HEADER as usize..] == pcm);
            assert!(audio.read(length, 20).unwrap().is_empty());
            assert!(audio.read(u64::MAX, 1).unwrap().is_empty());
            assert!(audio.read(0, READ_LIMIT + 1).is_err());
            // A request can come back to a partial sample after a probe near EOF.
            assert_eq!(audio.read(51, 4_009).unwrap(), wave[51..4060]);
            assert!(std::fs::read(&file.0).unwrap() == bytes);
        }
    }

    #[test]
    fn virtual_playback_wave_preserves_the_final_note_and_excludes_verified_silence() {
        let (bytes, pcm) = fixture_with_sound(true, 600, |i| i < 120 || (504..510).contains(&i));
        let file = Temp::with(&bytes);
        let audio = OpusAudio::playback_wave(&file.0).unwrap();
        // Count from an independent, full linear decode. The shared reader
        // instead seeks into the last ten seconds with one second of preroll.
        let last = pcm
            .as_chunks::<4>()
            .0
            .iter()
            .rposition(|&b| f32::from_le_bytes(b).abs() > crate::playback_tail::QUIET)
            .unwrap()
            / 2
            + 1;
        assert!(last > 10 * RATE as usize);
        let frames = last + RATE as usize / 5;
        let length = WAVE_HEADER + frames as u64 * 8;
        assert_eq!(audio.content_length(), length);
        let header = audio.read(0, WAVE_HEADER as u32).unwrap();
        let word = |i: usize| u32::from_le_bytes(header[i..i + 4].try_into().unwrap()) as u64;
        assert_eq!(word(4), length - 8);
        assert_eq!(word(46), frames as u64);
        assert_eq!(word(54), length - WAVE_HEADER);
        assert_eq!(audio.read(length - 19, 2048).unwrap().len(), 19);
        assert!(audio.read(length, 1).unwrap().is_empty());
        assert_eq!(audio.read(WAVE_HEADER, 1024).unwrap(), &pcm[..1024]);
        let full = OpusAudio::new(file.0.to_string_lossy().into()).unwrap();
        assert_eq!(full.content_length(), WAVE_HEADER + pcm.len() as u64);
        assert_eq!(std::fs::read(&file.0).unwrap(), bytes);
    }

    #[test]
    fn playback_wave_keeps_silent_music_and_short_pauses_at_their_exact_length() {
        for sounding_packets in [0, 85, 100] {
            let (bytes, pcm) = fixture_with_sound(false, 100, |i| i < sounding_packets);
            let file = Temp::with(&bytes);
            let audio = OpusAudio::playback_wave(&file.0).unwrap();
            assert_eq!(audio.content_length(), WAVE_HEADER + pcm.len() as u64);
            assert_eq!(audio.read(WAVE_HEADER, 4096).unwrap(), &pcm[..4096]);
        }
    }

    #[test]
    fn seeks_forward_and_backward_using_the_right_frame_after_an_unlink() {
        let (bytes, pcm) = fixture(true, 161);
        let file = Temp::with(&bytes);
        let audio = OpusAudio::new(file.0.to_string_lossy().into()).unwrap();
        std::fs::remove_file(&file.0).unwrap();
        for frame in [124_080, 26_001, 110_999, 0] {
            let at = frame * 8;
            let actual = audio.read(WAVE_HEADER + at as u64, 12_800).unwrap();
            let samples = |bytes: &[u8]| {
                bytes
                    .as_chunks::<4>()
                    .0
                    .iter()
                    .map(|&b| f32::from_le_bytes(b))
                    .collect::<Vec<_>>()
            };
            let expected = samples(&pcm[at..at + actual.len()]);
            let got = samples(&actual);
            let rms = (got
                .iter()
                .zip(expected)
                .map(|(&a, b)| (a - b).powi(2))
                .sum::<f32>()
                / got.len() as f32)
                .sqrt();
            assert!(rms < 0.002, "seek drift at frame {frame}: {rms}");
        }
    }

    #[test]
    fn long_mix_seeks_past_the_riff_limit_without_materializing_pcm() {
        // Six 20 ms silence frames per packet. The Ogg fixture is under 2 MB
        // and its 3h20m of decoded stereo audio span more than four GiB.
        const SILENCE: &[u8] = &[
            0xfb, 6, 255, 254, 255, 254, 255, 254, 255, 254, 255, 254, 255, 254,
        ];
        const PACKETS: u64 = 100_000;
        let mut writer = PacketWriter::new(Vec::new());
        writer
            .write_packet(
                b"OpusHead\x01\x02\x38\x01\x80\xbb\0\0\0\0\0".as_slice(),
                1,
                EndPage,
                0,
            )
            .unwrap();
        writer
            .write_packet(b"OpusTags\0\0\0\0\0\0\0\0".as_slice(), 1, EndPage, 0)
            .unwrap();
        for i in 1..=PACKETS {
            let end = if i == PACKETS {
                EndStream
            } else if i % 100 == 0 {
                EndPage
            } else {
                NormalPacket
            };
            writer.write_packet(SILENCE, 1, end, i * 5_760).unwrap();
        }
        let bytes = writer.into_inner();
        assert!(bytes.len() < 2_000_000);
        let file = Temp::with(&bytes);
        let audio = OpusAudio::new(file.0.to_string_lossy().into()).unwrap();
        let length = 68 + (PACKETS * 5_760 - 312) * 8;
        assert_eq!(audio.content_length(), length);
        let header = audio.read(0, 68).unwrap();
        assert_eq!(&header[..4], b"caff");
        assert_eq!(&header[28..32], b"lpcm");
        assert_eq!(
            u64::from_be_bytes(header[56..64].try_into().unwrap()),
            length - 64
        );
        assert_eq!(audio.read(1_u64 << 32, 4_096).unwrap().len(), 4_096);
        assert_eq!(audio.read(length - 19, 4_096).unwrap().len(), 19);
        assert_eq!(audio.read(0, 68).unwrap(), header);
        assert_eq!(audio.read(65, 35).unwrap().len(), 35);
    }

    #[test]
    fn caf_and_wave_expose_the_same_float_samples() {
        let (bytes, pcm) = fixture(true, 12);
        let file = Temp::with(&bytes);
        let caf = Temp(file.0.with_extension("caf.zopus"));
        std::fs::rename(&file.0, &caf.0).unwrap();
        assert_eq!(
            verify_download(&caf.0, None, 0.).unwrap(),
            PlaybackFormat::Caf
        );
        let audio = OpusAudio::new(caf.0.to_string_lossy().into()).unwrap();
        assert_eq!(audio.content_length(), 68 + pcm.len() as u64);
        assert!(audio.read(68, READ_LIMIT).unwrap() == pcm);
    }

    #[test]
    fn rejects_damage_missing_end_wrong_duration_and_wrong_format() {
        let (mut bytes, _) = fixture(false, 24);
        let size = bytes.len() as u64;
        let file = Temp::with(&bytes);
        assert!(verify_download(&file.0, Some(size + 1), 0.).is_err());
        assert!(verify_download(&file.0, Some(size), 100.).is_err());
        for bad in [
            b"ftypmp42".as_slice(),
            &bytes[..bytes.len() - 1],
            &bytes[..bytes.windows(4).rposition(|w| w == b"OggS").unwrap()],
        ] {
            std::fs::write(&file.0, bad).unwrap();
            assert!(verify_download(&file.0, None, 0.).is_err());
        }
        let mid = bytes.len() / 2;
        bytes[mid] ^= 1;
        std::fs::write(&file.0, &bytes).unwrap();
        assert!(verify_download(&file.0, Some(size), 0.).is_err());
    }
}
