//! Transient, provider-neutral audio input. Encoded contents must not be logged or persisted.
use super::FileRef;
use crate::{Error, Result};
use async_trait::async_trait;
use base64::{Engine, engine::general_purpose::STANDARD};
use std::path::Path;

#[derive(Clone)]
pub struct AudioInput {
    pub media_type: String,
    pub base64: String,
}

#[async_trait]
pub trait AudioReader: Send + Sync {
    /// Callers must select an attachment owned by the conversation.
    async fn load_audio(&self, file: &FileRef) -> Result<AudioInput>;
}

/// Classify a filename, not its contents. The storage reader verifies both.
pub fn audio_media_type(name: &str) -> Option<&'static str> {
    let extension = Path::new(name).extension()?.to_str()?;
    [
        ("wav", "audio/wav"),
        ("mp3", "audio/mpeg"),
        ("m4a", "audio/mp4"),
    ]
    .into_iter()
    .find_map(|(ext, mime)| extension.eq_ignore_ascii_case(ext).then_some(mime))
}

const MAX_AUDIO_SECONDS: u64 = 20 * 60;

impl AudioInput {
    /// Container preflight, not a decoder. Only encode after all checks succeed.
    pub(crate) fn from_verified_bytes(media_type: &'static str, bytes: &[u8]) -> Result<Self> {
        Self::validate_bytes(media_type, bytes)?;
        Ok(Self {
            media_type: media_type.into(),
            base64: STANDARD.encode(bytes),
        })
    }

    pub(crate) fn validate_bytes(media_type: &str, bytes: &[u8]) -> Result<()> {
        if bytes.is_empty() {
            return Err(Error::Invalid("Audio must be nonempty."));
        }
        Self::duration(media_type, bytes)
            .map(|_| ())
            .ok_or(Error::Invalid(
                "Invalid or unsupported audio, or duration exceeds 20 minutes.",
            ))
    }
    pub(crate) fn duration(media_type: &str, bytes: &[u8]) -> Option<f64> {
        match media_type {
            "audio/wav" => wave(bytes),
            "audio/mpeg" => mp3(bytes),
            "audio/mp4" => m4a(bytes),
            _ => None,
        }
    }
}

fn le16(b: &[u8], at: usize) -> Option<u16> {
    Some(u16::from_le_bytes(*b.get(at..)?.first_chunk()?))
}
fn le32(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_le_bytes(*b.get(at..)?.first_chunk()?))
}
fn be32(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_be_bytes(*b.get(at..)?.first_chunk()?))
}
fn be64(b: &[u8], at: usize) -> Option<u64> {
    Some(u64::from_be_bytes(*b.get(at..)?.first_chunk()?))
}

// Fixed-width WAVE: derive duration from whole sample frames, not a claimed duration.
fn wave(bytes: &[u8]) -> Option<f64> {
    let (riff, mut chunks) = bytes.split_first_chunk::<12>()?;
    if &riff[..4] != b"RIFF" || &riff[8..] != b"WAVE" || le32(riff, 4)? as usize != bytes.len() - 8
    {
        return None;
    }
    let (mut format, mut data_len) = (None, None);
    while !chunks.is_empty() {
        let (header, rest) = chunks.split_first_chunk::<8>()?;
        let len = le32(header, 4)? as usize;
        let (body, tail) = rest.split_at_checked(len)?;
        match &header[..4] {
            b"fmt " if format.is_none() => format = Some(body),
            b"data" if data_len.is_none() => data_len = Some(len),
            b"fmt " | b"data" => return None,
            _ => {}
        }
        // Some writers omit the pad byte after the very last odd-sized chunk.
        chunks = if tail.is_empty() {
            tail
        } else {
            tail.get(len % 2..)?
        };
    }
    let fmt = format?;
    let mut tag = le16(fmt, 0)?;
    if tag == 0xfffe {
        // WAVE_FORMAT_EXTENSIBLE, with a standard waveform subformat GUID.
        let extra = usize::from(le16(fmt, 16)?);
        if extra < 22
            || fmt.get(18..)?.len() < extra
            || fmt.get(26..40)? != [0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71]
        {
            return None;
        }
        tag = le16(fmt, 24)?;
    }
    let channels = u32::from(le16(fmt, 2)?);
    let rate = u64::from(le32(fmt, 4)?);
    let byte_rate = u64::from(le32(fmt, 8)?);
    let align = u32::from(le16(fmt, 12)?);
    let bits = le16(fmt, 14)?;
    let len = data_len? as u64;
    (matches!(
        (tag, bits),
        (1, 8 | 16 | 24 | 32) | (3, 32 | 64) | (6 | 7, 8)
    ) && channels != 0
        && rate != 0
        && align == channels * u32::from(bits / 8)
        && byte_rate == rate * u64::from(align)
        && len != 0
        && len.is_multiple_of(u64::from(align))
        && len <= MAX_AUDIO_SECONDS * byte_rate)
        .then_some(len as f64 / byte_rate as f64)
}

// Skip a bounded ID3v2 tag; an ID3 signature alone is not evidence of audio.
fn after_id3(bytes: &[u8]) -> Option<&[u8]> {
    if !bytes.starts_with(b"ID3") {
        return Some(bytes);
    }
    let (tag, rest) = bytes.split_first_chunk::<10>()?;
    let version = tag[3];
    if !(2..=4).contains(&version) || tag[4] == 0xff || tag[5] & (0xff >> version) != 0 {
        return None;
    }
    let size = tag[6..]
        .iter()
        .try_fold(0usize, |n, &b| (b < 128).then_some(n << 7 | usize::from(b)))?;
    let rest = rest.get(size..)?;
    if version == 4 && tag[5] & 0x10 != 0 {
        let (footer, rest) = rest.split_first_chunk::<10>()?;
        return (&footer[..3] == b"3DI" && footer[3..] == tag[3..]).then_some(rest);
    }
    Some(rest)
}

// Walk complete MPEG-1/2/2.5 Layer III frames. Counting samples also works for VBR;
// free-format frames have no usable length in their header and aren't accepted.
fn mp3(bytes: &[u8]) -> Option<f64> {
    const V1_KBPS: [usize; 15] = [
        0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320,
    ];
    const V2_KBPS: [usize; 15] = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160];
    let mut frames = after_id3(bytes)?;
    let mut samples = 0u64;
    let mut sample_rate = None;
    while !frames.is_empty() {
        if frames.len() == 128 && frames.starts_with(b"TAG") {
            break; // Optional trailing ID3v1 tag, only at a frame boundary.
        }
        let h = frames.first_chunk::<4>()?;
        // Eleven sync bits, Layer III, non-reserved emphasis.
        if h[0] != 0xff || h[1] & 0xe6 != 0xe2 || h[3] & 3 == 2 {
            return None;
        }
        let version = (h[1] >> 3) & 3;
        let divisor = match version {
            3 => 1,
            2 => 2,
            0 => 4,
            _ => return None,
        };
        let rate = [44100, 48000, 32000].get(usize::from(h[2] >> 2 & 3))? / divisor;
        let rates = if version == 3 { &V1_KBPS } else { &V2_KBPS };
        let kbps = *rates.get(usize::from(h[2] >> 4))?;
        if kbps == 0 || sample_rate.replace(rate).is_some_and(|r| r != rate) {
            return None;
        }
        let frame_len =
            (if version == 3 { 144000 } else { 72000 }) * kbps / rate + usize::from(h[2] >> 1 & 1);
        frames = frames.get(frame_len..)?;
        samples += if version == 3 { 1152 } else { 576 };
        if samples > rate as u64 * MAX_AUDIO_SECONDS {
            return None;
        }
    }
    (samples != 0).then_some(samples as f64 / sample_rate? as f64)
}

// Walk length-delimited ISO BMFF boxes only at known depths. Never search arbitrary
// metadata or sample bytes for a fourcc, or allocate based on a claimed box size.
fn take_box<'a>(boxes: &mut &'a [u8]) -> Option<(&'a [u8], &'a [u8])> {
    let (header, size) = match be32(boxes, 0)? {
        0 => (8, boxes.len()),
        1 => (16, usize::try_from(be64(boxes, 8)?).ok()?),
        n => (8, n as usize),
    };
    let (item, rest) = boxes.split_at_checked(size)?;
    let kind = item.get(4..8)?;
    let body = item.get(header..)?;
    *boxes = rest;
    Some((kind, body))
}

fn child_box<'a>(mut boxes: &'a [u8], wanted: &[u8; 4]) -> Option<&'a [u8]> {
    let mut found = None;
    while !boxes.is_empty() {
        let (kind, body) = take_box(&mut boxes)?;
        if kind == wanted && found.replace(body).is_some() {
            return None;
        }
    }
    found
}

// mvhd and mdhd share the same leading fields. These bound *declared* movie and
// media durations, not decoded sample timing. Unknown durations are not accepted.
fn check_mp4_time(header: &[u8]) -> Option<f64> {
    let (scale, ticks) = match *header.first()? {
        0 => {
            let ticks = be32(header, 16)?;
            if ticks == u32::MAX {
                return None;
            }
            (be32(header, 12)?, u64::from(ticks))
        }
        1 => (be32(header, 20)?, be64(header, 24)?),
        _ => return None,
    };
    (scale != 0 && ticks != 0 && ticks <= u64::from(scale) * MAX_AUDIO_SECONDS)
        .then_some(ticks as f64 / f64::from(scale))
}

fn audio_track(track: &[u8]) -> Option<()> {
    let media = child_box(track, b"mdia")?;
    if child_box(media, b"hdlr")?.get(8..12)? != b"soun" {
        return None;
    }
    check_mp4_time(child_box(media, b"mdhd")?)?;
    // Check actual sample descriptions too, not just the handler label. Do not
    // interpret codec payloads, resolve data references or unpack sample tables.
    let info = child_box(media, b"minf")?;
    let table = child_box(info, b"stbl")?;
    let descriptions = child_box(table, b"stsd")?;
    let count = be32(descriptions, 4)?;
    let mut entries = descriptions.get(8..)?;
    for _ in 0..count {
        let (codec, body) = take_box(&mut entries)?;
        if body.len() < 28
            || !matches!(
                codec,
                b"mp4a" | b"alac" | b"Opus" | b"fLaC" | b"ac-3" | b"ec-3" | b"ipcm" | b"fpcm"
            )
        {
            return None;
        }
    }
    (count != 0 && entries.is_empty()).then_some(())
}

fn m4a(mut boxes: &[u8]) -> Option<f64> {
    let (kind, file_type) = take_box(&mut boxes)?;
    let compatible = file_type.get(8..)?;
    let mp4_brand = |b: &[u8]| matches!(b, b"M4A " | b"isom" | b"mp41" | b"mp42" | b"iso2");
    if kind != b"ftyp"
        || !compatible.len().is_multiple_of(4)
        || !(mp4_brand(&file_type[..4]) || compatible.chunks_exact(4).any(mp4_brand))
    {
        return None;
    }
    let (mut movie, mut has_data) = (None, false);
    while !boxes.is_empty() {
        let (kind, body) = take_box(&mut boxes)?;
        match kind {
            b"moov" if movie.is_none() => movie = Some(body),
            b"mdat" => has_data |= !body.is_empty(),
            b"ftyp" | b"moov" | b"moof" => return None,
            _ => {}
        }
    }
    let mut movie = movie?;
    let duration = check_mp4_time(child_box(movie, b"mvhd")?)?;
    let mut has_track = false;
    while !movie.is_empty() {
        let (kind, body) = take_box(&mut movie)?;
        match kind {
            b"trak" => {
                audio_track(body)?;
                has_track = true;
            }
            // Fragmented media and compressed movie metadata need a different track walk.
            b"mvex" | b"cmov" => return None,
            _ => {}
        }
    }
    (has_data && has_track).then_some(duration)
}
