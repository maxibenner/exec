use base64::{Engine, engine::general_purpose::STANDARD};
use exec_agent::{
    core::{AudioReader, FileRef, MAX_FILE_BYTES, audio_media_type, new_id},
    files::SessionAudio,
};
use std::{fs, os::unix::fs::PermissionsExt, sync::Arc};

// Offline FFmpeg fixtures: 20 ms of 8 kHz mono silence (PCM16, Layer III, AAC).
// The MP4 has AAC first, followed by a single 16x16 black MPEG-4 video frame.
// Tests use no encoders, external files, providers or credentials at runtime.
const WAV: &[u8] = include_bytes!("fixtures/audio/silence.wav");
const MP3: &[u8] = include_bytes!("fixtures/audio/silence.mp3");
const M4A: &[u8] = include_bytes!("fixtures/audio/silence.m4a");
const MIXED: &[u8] = include_bytes!("fixtures/audio/audio-then-video.mp4");

async fn setup() -> (tempfile::TempDir, Arc<SessionAudio>) {
    let temp = tempfile::tempdir().unwrap();
    let inputs = temp.path().join("inputs");
    fs::create_dir(&inputs).unwrap();
    fs::set_permissions(inputs, fs::Permissions::from_mode(0o700)).unwrap();
    let store = Arc::new(SessionAudio(temp.path().to_path_buf()));
    (temp, store)
}
async fn put(store: &SessionAudio, name: &str, bytes: &[u8]) -> FileRef {
    fs::write(store.0.join("inputs").join(name), bytes).unwrap();
    FileRef {
        id: new_id(),
        name: name.into(),
        path: format!("$SESSION/inputs/{name}"),
        byte_count: bytes.len(),
        sha256: exec_agent::tools::revision(bytes),
        media: None,
    }
}
#[tokio::test]
async fn native_audio_rejects_replaced_bytes_and_links() {
    let (_temp, store) = setup().await;
    let file = put(&store, "a.wav", WAV).await;
    let path = store.0.join("inputs/a.wav");
    fs::write(&path, MP3).unwrap();
    assert!(store.load_audio(&file).await.is_err());
    fs::remove_file(&path).unwrap();
    put(&store, "b.wav", WAV).await;
    std::os::unix::fs::symlink("b.wav", path).unwrap();
    assert!(store.load_audio(&file).await.is_err());
}
#[tokio::test]
async fn known_audio_round_trips_byte_for_byte_through_the_public_reader() {
    let (_temp, store) = setup().await;
    let reader: &dyn AudioReader = store.as_ref();
    let tagged = [b"ID3\x04\0\0\0\0\0\0", MP3].concat();
    // Not every occurrence of "vide" is a video track.
    let with_free_box = [M4A, b"\0\0\0\x0cfreevide"].concat();
    for (name, bytes, mime) in [
        ("voice.WaV", WAV, "audio/wav"),
        ("plain.MP3", MP3, "audio/mpeg"),
        ("tagged.mp3", tagged.as_slice(), "audio/mpeg"),
        ("memo.M4a", with_free_box.as_slice(), "audio/mp4"),
    ] {
        assert_eq!(audio_media_type(name), Some(mime));
        let input = reader
            .load_audio(&put(&store, name, bytes).await)
            .await
            .unwrap();
        assert_eq!(input.media_type, mime);
        assert!(STANDARD.decode(input.base64).unwrap() == bytes);
    }
    for name in [
        "no-extension",
        "voice.wav.mov",
        "video.MP4",
        "movie.M4V",
        "raw.aac",
        "song.flac",
    ] {
        assert!(audio_media_type(name).is_none());
    }
}

#[tokio::test]
async fn extensions_signatures_or_a_single_sound_track_are_not_enough() {
    let (_temp, store) = setup().await;
    let mut mislabeled_track = MIXED.to_vec();
    let handler = mislabeled_track
        .windows(4)
        .position(|s| s == b"vide")
        .unwrap();
    mislabeled_track[handler..handler + 4].copy_from_slice(b"soun"); // still has a video sample entry
    for (name, bytes) in [
        ("empty.wav", &[][..]),
        ("audio.mp4", M4A),
        ("wrong.wav", MP3),
        ("wrong.mp3", WAV),
        ("wrong.m4a", WAV),
        ("truncated.wav", &WAV[..WAV.len() - 1]),
        ("tag-only.mp3", b"ID3\x04\0\0\0\0\0\0"),
        ("truncated.mp3", &MP3[..MP3.len() - 1]),
        ("truncated.m4a", &M4A[..M4A.len() - 1]),
        ("mixed.m4a", MIXED),
        ("misdeclared.m4a", mislabeled_track.as_slice()),
    ] {
        // Ordinary file uploads still accept arbitrary binary data; the audio boundary rejects it.
        let file = put(&store, name, bytes).await;
        assert!(store.load_audio(&file).await.is_err(), "{name}");
    }
}

#[tokio::test]
async fn duration_and_binary_byte_bounds_are_independent() {
    let (_temp, store) = setup().await;
    // Exactly twenty minutes of low-rate PCM, then one additional sample. Set both
    // rates and chunk sizes consistently so only the duration check distinguishes them.
    for samples in [12000u32, 12001] {
        let mut bytes = WAV[..44].to_vec();
        bytes[4..8].copy_from_slice(&(36 + samples * 2).to_le_bytes());
        bytes[24..28].copy_from_slice(&10u32.to_le_bytes());
        bytes[28..32].copy_from_slice(&20u32.to_le_bytes());
        bytes[40..44].copy_from_slice(&(samples * 2).to_le_bytes());
        bytes.resize(44 + samples as usize * 2, 0);
        let file = put(&store, "timed.wav", &bytes).await;
        assert_eq!(store.load_audio(&file).await.is_ok(), samples == 12000);
    }
    // Three 576-sample frames per fixture at 8 kHz: 5555 copies fit; 5556 exceed twenty minutes.
    for copies in [5555, 5556] {
        let mp3 = put(&store, "timed.mp3", &MP3.repeat(copies)).await;
        assert_eq!(store.load_audio(&mp3).await.is_ok(), copies == 5555);
    }
    for kind in [b"mvhd", b"mdhd"] {
        let mut bytes = M4A.to_vec();
        let header = bytes.windows(4).position(|s| s == kind).unwrap() + 4;
        let scale = u32::from_be_bytes(bytes[header + 12..header + 16].try_into().unwrap());
        bytes[header + 16..header + 20].copy_from_slice(&(scale * 1200 + 1).to_be_bytes());
        let file = put(&store, "long.m4a", &bytes).await;
        assert!(store.load_audio(&file).await.is_err());
    }
    // A legal padding chunk makes the file fill the shared byte budget without extending playback.
    let mut padded = WAV.to_vec();
    padded[4..8].copy_from_slice(&((MAX_FILE_BYTES - 8) as u32).to_le_bytes());
    let pad = (MAX_FILE_BYTES - padded.len() - 8) as u32;
    padded.extend(b"JUNK");
    padded.extend(pad.to_le_bytes());
    padded.resize(MAX_FILE_BYTES, 0);
    let mut file = put(&store, "limit.wav", &padded).await;
    assert!(store.load_audio(&file).await.is_ok());
    file.byte_count += 1;
    assert!(store.load_audio(&file).await.is_err());
}
