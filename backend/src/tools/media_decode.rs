//! Decode only the already-open regular file. Never pass a media path to FFmpeg.
use super::failure;
use crate::{Error, Result, check_cancel, core::MAX_MESSAGE_IMAGE_BYTES};
use serde_json::Value;
use std::{env, fs::File, io::Seek, os::unix::fs::PermissionsExt, path::PathBuf, process::Stdio};
use tokio::{
    io::{AsyncBufReadExt, AsyncRead, AsyncReadExt, BufReader},
    process::{ChildStderr, ChildStdout, Command},
};
use tokio_util::sync::CancellationToken;

// Only self-contained demuxers. In particular, no playlists, concat scripts or
// image sequences. Even for containers with external references, neither file:
// nor any network protocol is available to the demuxer.
const FORMATS: &str = "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,avi,asf,flv,mpeg,mpegts,mxf,ogg,gif,mp3,flac,wav,aiff,aac,ac3,eac3,amr,caf,au,wv,ape,tta";
const UNAVAILABLE: &str = "Media inspection requires FFmpeg and ffprobe with fd: support.";
const INVALID: &str = "Cannot read this media. Use a self-contained audio or video file and an FFmpeg build with fd: support.";
const TOO_LARGE: &str = "Extracted frames and audio exceed 32 MiB combined. Shorten the time range, lower the frame rate, or omit audio.";

#[derive(Debug)]
pub(super) struct Info {
    pub duration: f64,
    pub width: u32,
    pub height: u32,
    pub fps: f64,
    pub has_audio: bool,
}

#[derive(Debug)]
pub(super) struct Decoded {
    pub frames: Vec<(f64, Vec<u8>)>,
    pub audio: Option<Vec<u8>>,
}

fn binary(name: &str) -> Option<PathBuf> {
    let path = env::var_os("PATH").unwrap_or_default();
    env::split_paths(&path)
        .filter(|dir| dir.is_absolute())
        .chain(["/opt/homebrew/bin", "/usr/local/bin"].map(PathBuf::from))
        .map(|dir| dir.join(name))
        .find(|path| {
            path.metadata()
                .is_ok_and(|m| m.is_file() && m.permissions().mode() & 0o111 != 0)
        })
}

pub(super) fn available() -> bool {
    binary("ffmpeg").is_some() && binary("ffprobe").is_some()
}

fn command(name: &str) -> Result<Command> {
    let mut cmd = Command::new(binary(name).ok_or_else(|| failure(UNAVAILABLE))?);
    cmd.env_clear()
        .current_dir("/")
        .stdout(Stdio::piped())
        .stderr(Stdio::null()) // Diagnostics can contain arbitrary input metadata.
        .kill_on_drop(true)
        .args(["-v", "error"])
        .args(["-protocol_whitelist", "fd", "-format_whitelist", FORMATS])
        // Limit decoder parallelism and single allocations (256 MiB), not
        // the number of frames or samples that can pass through the pipeline.
        .args(["-threads", "1", "-max_alloc", "268435456"]);
    Ok(cmd)
}

async fn run<T, F: Future<Output = Result<T>>>(
    mut cmd: Command,
    file: &File,
    cancel: &CancellationToken,
    read: impl FnOnce(ChildStdout, Option<ChildStderr>) -> F,
) -> Result<T> {
    check_cancel(cancel)?;
    if !file.metadata().is_ok_and(|m| m.is_file()) {
        return Err(failure("Media input must be a regular file."));
    }
    // fd: defaults to stdin and preserves seekability. Duplicates share the
    // cursor, so rewind for each pass and never run two passes in parallel.
    let mut input = file.try_clone().map_err(|_| failure(INVALID))?;
    input.rewind().map_err(|_| failure(INVALID))?;
    let mut child = cmd.stdin(input).spawn().map_err(|_| failure(UNAVAILABLE))?;
    let out = child.stdout.take().ok_or(Error::Internal)?;
    let result = tokio::select! { biased;
        _ = cancel.cancelled() => Err(Error::Cancelled),
        result = async {
            let data = read(out,child.stderr.take()).await?;
            if !child.wait().await.is_ok_and(|s| s.success()) {
                return Err(failure(INVALID));
            }
            Ok(data)
        } => result,
    };
    if result.is_err() {
        let _ = child.kill().await;
    }
    result
}

async fn bounded(out: impl AsyncRead + Unpin, limit: usize, overflow: &str) -> Result<Vec<u8>> {
    let mut data = Vec::new();
    out.take(limit as u64 + 1)
        .read_to_end(&mut data)
        .await
        .map_err(|_| failure(INVALID))?;
    if data.len() > limit {
        return Err(failure(overflow));
    }
    Ok(data)
}

fn positive(value: &Value) -> Option<f64> {
    let text = value.as_str()?;
    let (n, d) = text.split_once('/').unwrap_or((text, "1"));
    let number = n.parse::<f64>().ok()? / d.parse::<f64>().ok()?;
    (number.is_finite() && number > 0.0).then_some(number)
}

pub(super) async fn probe(file: &File, cancel: &CancellationToken) -> Result<Info> {
    check_cancel(cancel)?;
    let mut cmd = command("ffprobe")?;
    cmd.args([
        "-show_entries",
        "format=duration:stream=codec_type,width,height,duration,avg_frame_rate,r_frame_rate:stream_disposition=attached_pic,timed_thumbnails,still_image",
        "-of", "json", "-i", "fd:",
    ]);
    let data = run(cmd, file, cancel, |out, _| {
        bounded(out, 1024 * 1024, INVALID)
    })
    .await?;
    let metadata: Value = serde_json::from_slice(&data).map_err(|_| failure(INVALID))?;
    let streams = metadata["streams"]
        .as_array()
        .ok_or_else(|| failure(INVALID))?;
    // Match FFmpeg's 0:V:0 (uppercase V excludes artwork and thumbnails).
    let video = streams.iter().find(|s| {
        s["codec_type"] == "video"
            && ["attached_pic", "timed_thumbnails", "still_image"]
                .iter()
                .all(|flag| s["disposition"][*flag] != 1)
    });
    let audio = streams.iter().find(|s| s["codec_type"] == "audio");
    if video.is_none() && audio.is_none() {
        return Err(failure(INVALID));
    }
    let duration = positive(&metadata["format"]["duration"])
        .or_else(|| {
            video
                .into_iter()
                .chain(audio)
                .filter_map(|s| positive(&s["duration"]))
                .reduce(f64::max)
        })
        .ok_or_else(|| failure("Cannot determine media duration."))?;
    let (width, height, fps) = if let Some(video) = video {
        let dimension = |key: &str| {
            video[key]
                .as_u64()
                .and_then(|n| u32::try_from(n).ok())
                .filter(|&n| n > 0)
                .ok_or_else(|| failure(INVALID))
        };
        let fps = positive(&video["avg_frame_rate"]).or_else(|| positive(&video["r_frame_rate"]));
        (
            dimension("width")?,
            dimension("height")?,
            fps.unwrap_or(0.0),
        )
    } else {
        (0, 0, 0.0)
    };
    Ok(Info {
        duration,
        width,
        height,
        fps,
        has_audio: audio.is_some(),
    })
}

pub(super) async fn extract(
    file: &File,
    info: &Info,
    start: f64,
    end: f64,
    fps: Option<f64>,
    audio: bool,
    cancel: &CancellationToken,
) -> Result<Decoded> {
    check_cancel(cancel)?;
    if !start.is_finite()
        || start < 0.0
        || !end.is_finite()
        || end <= start
        || fps.is_some_and(|rate| !rate.is_finite() || rate <= 0.0)
    {
        return Err(failure(
            "Specify a valid time range and positive frame rate.",
        ));
    }
    let clip = || -> Result<Command> {
        let mut cmd = command("ffmpeg")?;
        cmd.args(["-nostdin", "-xerror", "-filter_threads", "1", "-ss"])
            .arg(format!("{start:.6}"))
            .args(["-i", "fd:", "-t"])
            .arg(format!("{:.6}", end - start))
            .args(["-map_metadata", "-1", "-map_chapters", "-1"]);
        Ok(cmd)
    };
    let audio = if audio && info.has_audio {
        let mut cmd = clip()?;
        cmd.args([
            "-map",
            "0:a:0",
            "-ac",
            "1",
            "-ar",
            "24000",
            "-c:a",
            "pcm_s16le",
        ])
        .args(["-fflags", "+bitexact", "-f", "wav", "pipe:1"]);
        let mut wav = run(cmd, file, cancel, |out, _| {
            bounded(out, MAX_MESSAGE_IMAGE_BYTES, TOO_LARGE)
        })
        .await?;
        // Bitexact PCM has no metadata chunks. A nonseekable output leaves both
        // RIFF lengths unknown; finalize them for readers that require sizes.
        if wav.len() <= 44 || &wav[..4] != b"RIFF" || &wav[36..40] != b"data" {
            return Err(failure(INVALID));
        }
        let len = wav.len() as u32;
        wav[4..8].copy_from_slice(&(len - 8).to_le_bytes());
        wav[40..44].copy_from_slice(&(len - 44).to_le_bytes());
        Some(wav)
    } else {
        None
    };
    let frames = if let Some(rate) = fps.filter(|_| info.width != 0) {
        let remaining = MAX_MESSAGE_IMAGE_BYTES - audio.as_ref().map_or(0, Vec::len);
        let mut cmd = clip()?;
        // Select the first source frame in each interval. Unlike the fps filter,
        // select never duplicates frames during variable-rate gaps. Use the muxer's
        // actual timestamps rather than labeling frames with an ideal sampling grid.
        let filter = format!(
            "select='isnan(prev_selected_t)+gt(floor(t*{rate}+0.000001),floor(prev_selected_t*{rate}+0.000001))',scale='min(iw,1280)':'min(ih,1280)':force_original_aspect_ratio=decrease:out_range=full"
        );
        cmd.stderr(Stdio::piped())
            .args([
                "-v",
                "quiet",
                "-map",
                "0:V:0",
                "-vf",
                &filter,
                "-fps_mode",
                "passthrough",
            ])
            .args(["-threads", "1", "-c:v", "mjpeg", "-pix_fmt", "yuvj420p"])
            .args([
                "-enc_time_base",
                "1:1000000",
                "-stats_mux_pre",
                "pipe:2",
                "-stats_mux_pre_fmt",
                "{pts}",
            ])
            .args(["-q:v", "4", "-f", "mpjpeg", "pipe:1"]);
        run(cmd, file, cancel, |out, times| async move {
            let times = times.ok_or(Error::Internal)?;
            let (images, timestamps) = tokio::try_join!(
                read_frames(out, remaining),
                bounded(times, MAX_MESSAGE_IMAGE_BYTES, TOO_LARGE)
            )?;
            let mut timestamps = std::str::from_utf8(&timestamps)
                .map_err(|_| failure(INVALID))?
                .lines();
            let mut frames = Vec::with_capacity(images.len());
            for image in images {
                let micros = timestamps
                    .next()
                    .and_then(|line| line.parse::<u64>().ok())
                    .ok_or_else(|| failure(INVALID))?;
                let time = start + micros as f64 / 1e6;
                if time < end {
                    frames.push((time, image));
                }
            }
            if timestamps.next().is_some() {
                return Err(failure(INVALID));
            }
            Ok(frames)
        })
        .await?
    } else {
        Vec::new()
    };
    Ok(Decoded { frames, audio })
}

// FFmpeg's multipart muxer supplies exact JPEG lengths. Charge only payload
// bytes, before allocating each image; never buffer the entire multipart body.
async fn read_frames(out: impl AsyncRead + Unpin, mut remaining: usize) -> Result<Vec<Vec<u8>>> {
    let mut reader = BufReader::new(out);
    let mut frames = Vec::new();
    let mut line = String::new();
    loop {
        line.clear();
        let n = (&mut reader)
            .take(128)
            .read_line(&mut line)
            .await
            .map_err(|_| failure(INVALID))?;
        if n == 0 {
            return Ok(frames);
        }
        if n == 128 {
            return Err(failure(INVALID));
        }
        let Some(length) = line.strip_prefix("Content-length: ") else {
            continue;
        };
        let len = length
            .trim()
            .parse::<usize>()
            .ok()
            .filter(|&n| n >= 4)
            .ok_or_else(|| failure(INVALID))?;
        remaining = remaining
            .checked_sub(len)
            .ok_or_else(|| failure(TOO_LARGE))?;
        let mut separator = [0; 2];
        reader
            .read_exact(&mut separator)
            .await
            .map_err(|_| failure(INVALID))?;
        let mut jpeg = vec![0; len];
        reader
            .read_exact(&mut jpeg)
            .await
            .map_err(|_| failure(INVALID))?;
        if separator != *b"\r\n" || !jpeg.starts_with(b"\xff\xd8") || !jpeg.ends_with(b"\xff\xd9") {
            return Err(failure(INVALID));
        }
        frames.push(jpeg);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    // MP4 with a trailing moov atom exercises seeking, including across passes.
    async fn fixture(video: &str, options: &[&str]) -> File {
        let file = tempfile::tempfile().unwrap();
        let status = Command::new(binary("ffmpeg").unwrap())
            .args([
                "-nostdin",
                "-v",
                "error",
                "-f",
                "lavfi",
                "-i",
                "sine=duration=2",
            ])
            .args(["-f", "lavfi", "-i", video])
            .args(options)
            .args(["-c:a", "aac", "-f", "mp4", "-y", "fd:"])
            .stdout(file.try_clone().unwrap())
            .status()
            .await
            .unwrap();
        assert!(status.success());
        file
    }

    #[tokio::test]
    async fn seek_and_sample_clip() {
        if !available() {
            return;
        }
        let file = fixture(
            "testsrc2=size=1600x900:rate=8:duration=2",
            &["-c:v", "mpeg4"],
        )
        .await;
        let cancel = CancellationToken::new();
        let root = tempfile::tempdir().unwrap();
        let store = crate::files::FileStore::open(root.path().join("files"))
            .await
            .unwrap();
        let mut bytes = Vec::new();
        (&file).rewind().unwrap();
        std::io::Read::read_to_end(&mut &file, &mut bytes).unwrap();
        let reference = store
            .put(
                crate::core::new_id(),
                crate::core::new_id(),
                "movie.mp4".into(),
                bytes,
            )
            .await
            .unwrap();
        let reference = store
            .resolve(vec![reference.id])
            .await
            .unwrap()
            .pop()
            .unwrap();
        let meta = reference.media.as_ref().unwrap();
        assert_eq!((meta.width, meta.height, meta.has_audio), (1600, 900, true));
        let file = store.open_attachment(&reference, &cancel).unwrap();
        let info = probe(&file, &cancel).await.unwrap();
        assert_eq!((info.width, info.height, info.fps), (1600, 900, 8.0));
        assert!(info.has_audio && (info.duration - 2.0).abs() < 0.05);
        let decoded = extract(&file, &info, 0.25, 1.5, Some(2.0), true, &cancel)
            .await
            .unwrap();
        assert_eq!(decoded.frames.len(), 3);
        for (index, (time, jpeg)) in decoded.frames.iter().enumerate() {
            assert_eq!(*time, 0.25 + index as f64 * 0.5);
            let image =
                image::load_from_memory_with_format(jpeg, image::ImageFormat::Jpeg).unwrap();
            assert_eq!((image.width(), image.height()), (1280, 720));
        }
        let uneven = extract(&file, &info, 0., 1., Some(3.), false, &cancel)
            .await
            .unwrap();
        assert_eq!(
            uneven.frames.iter().map(|f| f.0).collect::<Vec<_>>(),
            [0., 0.375, 0.75]
        );
        let wav = decoded.audio.unwrap();
        assert_eq!(&wav[22..24], &1u16.to_le_bytes());
        assert_eq!(&wav[24..28], &24000u32.to_le_bytes());
        assert_eq!(&wav[40..44], &60000u32.to_le_bytes());
        assert_eq!(wav.len(), 60044);
    }

    #[tokio::test]
    async fn artwork_is_not_a_video_track() {
        if !available() {
            return;
        }
        let file = fixture(
            "color=s=64x64:r=1:d=1",
            &["-c:v", "mjpeg", "-disposition:v", "attached_pic"],
        )
        .await;
        let cancel = CancellationToken::new();
        let info = probe(&file, &cancel).await.unwrap();
        assert!(info.has_audio);
        assert_eq!((info.width, info.height, info.fps), (0, 0, 0.0));
        let decoded = extract(&file, &info, 0.0, 0.5, Some(1.0), true, &cancel)
            .await
            .unwrap();
        assert!(decoded.frames.is_empty() && decoded.audio.is_some());
    }

    #[tokio::test]
    async fn reject_playlists_and_preserve_cancellation() {
        let mut file = tempfile::tempfile().unwrap();
        file.write_all(b"ffconcat version 1.0\nfile 'other.wav'\n")
            .unwrap();
        let cancel = CancellationToken::new();
        if available() {
            assert!(matches!(probe(&file, &cancel).await, Err(Error::Tool(_))));
        }
        cancel.cancel();
        assert_eq!(probe(&file, &cancel).await.unwrap_err(), Error::Cancelled);
    }

    #[tokio::test]
    async fn charge_each_jpeg_against_remaining_bytes_without_truncating() {
        let part = b"--ffmpeg\r\nContent-type: image/jpeg\r\nContent-length: 4\r\n\r\n\xff\xd8\xff\xd9\r\n";
        let body = part.repeat(2);
        assert_eq!(read_frames(body.as_slice(), 8).await.unwrap().len(), 2);
        assert_eq!(
            read_frames(body.as_slice(), 7).await.unwrap_err(),
            failure(TOO_LARGE)
        );
    }
}
