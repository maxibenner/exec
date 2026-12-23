//! Neutral references to session-managed files. Contents are read with shell tools.
use crate::{Error, Result};
use serde::{Deserialize, Serialize};

pub(crate) const MAX_MESSAGE_FILES: usize = 4;
pub const MAX_FILE_BYTES: usize = super::MAX_MESSAGE_IMAGE_BYTES;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct FileRef {
    pub id: String,
    pub name: String,
    pub path: String,
    pub byte_count: usize,
    pub sha256: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub media: Option<MediaMetadata>,
}

/// Derived once at upload. Never include free-form container tags in model context.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct MediaMetadata {
    pub duration_seconds: serde_json::Number,
    pub width: u32,
    pub height: u32,
    pub source_fps: serde_json::Number,
    pub has_audio: bool,
}
impl FileRef {
    pub fn validate(&self) -> Result<()> {
        if !super::valid_id(&self.id)
            || !valid_file_name(&self.name)
            || !self
                .path
                .strip_prefix("$SESSION/inputs/")
                .is_some_and(valid_file_name)
            || self.path.len() > 4096
            || self.path.contains('\0')
            || self.sha256.len() != 64
            || !self.sha256.bytes().all(|b| b.is_ascii_hexdigit())
        {
            return Err(Error::Invalid("Invalid file attachment."));
        }
        Ok(())
    }
}
pub fn valid_file_name(name: &str) -> bool {
    !name.is_empty()
        && name.len() <= 255
        && name != "."
        && name != ".."
        && !name.contains(['/', '\\'])
        && !name.chars().any(char::is_control)
}
/// Classify by final extension only, independently of native audio/image support.
pub fn is_video_name(name: &str) -> bool {
    const EXTENSIONS: &[&str] = &[
        "mp4", "m4v", "mov", "webm", "mkv", "avi", "mpg", "mpeg", "3gp", "ts", "mts", "m2ts",
        "ogv", "flv", "wmv",
    ];
    std::path::Path::new(name)
        .extension()
        .and_then(|ext| ext.to_str())
        .is_some_and(|ext| {
            EXTENSIONS
                .iter()
                .any(|video| ext.eq_ignore_ascii_case(video))
        })
}

pub(crate) fn validate_message_files(files: &[FileRef]) -> Result<()> {
    files.iter().try_for_each(FileRef::validate)?;
    let ids: std::collections::HashSet<_> = files.iter().map(|f| &f.id).collect();
    if ids.len() != files.len() {
        return Err(Error::Invalid("Duplicate file attachment."));
    }
    Ok(())
}
/// Resolve only the user's ordered selection, never all files of a matching type.
/// File validation/ownership is shared with ordinary attachments.
pub(crate) fn selected_audio_files<'a>(
    audio: &[String],
    files: &'a [FileRef],
) -> Result<Vec<&'a FileRef>> {
    if audio.len() > MAX_MESSAGE_FILES || audio.len() > files.len() {
        return Err(Error::Invalid("Select audio only from the attached files."));
    }
    let mut selected = Vec::with_capacity(audio.len());
    for (index, id) in audio.iter().enumerate() {
        if audio[..index].contains(id) {
            return Err(Error::Invalid("Duplicate audio selection."));
        }
        let file = files
            .iter()
            .find(|f| f.id == *id)
            .ok_or(Error::Invalid("Select audio only from the attached files."))?;
        if file.byte_count == 0 || super::audio_media_type(&file.name).is_none() {
            return Err(Error::Invalid(
                "Native audio requires a nonempty .mp3, .wav or .m4a file.",
            ));
        }
        selected.push(file);
    }
    Ok(selected)
}
pub(crate) fn file_context(text: &str, files: &[FileRef], audio: &[String]) -> String {
    if files.is_empty() {
        return text.into();
    }
    let attachments: Vec<_> = files
        .iter()
        .map(|f| {
            let mut v = serde_json::json!({"path":f.path,"bytes":f.byte_count});
            if let Some(index) = audio.iter().position(|id| id == &f.id) {
                v["audioIndex"] = index.into();
            }
            v
        })
        .collect();
    format!(
        "{text}\n\nAttachments: {}",
        serde_json::Value::Array(attachments)
    )
}

pub(crate) const NATIVE_MEDIA_LIMIT: &str = "Native audio and images must fit together within 32 MiB per request, with at most four audio files.";

pub(crate) fn input_media_budget(
    budget: super::MediaBudget,
    images: &[super::ImageRef],
    files: &[FileRef],
    audio: &[String],
) -> Result<super::MediaBudget> {
    let selected = selected_audio_files(audio, files)?;
    budget
        .including_audio(selected)
        .and_then(|b| b.including_images(images))
        .ok_or(Error::Invalid(NATIVE_MEDIA_LIMIT))
}

/// Never acknowledge a batch that would evict another unsent audio selection.
/// Preserve existing image-only batching behavior when there is no native audio.
pub(crate) fn validate_queued_media<'a>(
    queued: impl Iterator<Item = &'a super::Message> + Clone,
    images: &[super::ImageRef],
    files: &[FileRef],
    audio: &[String],
) -> Result<()> {
    if !audio.is_empty() || queued.clone().any(super::Message::has_audio) {
        let mut budget = input_media_budget(super::MediaBudget::default(), images, files, audio)?;
        for message in queued {
            if let super::Message::User {
                images,
                files,
                audio,
                ..
            } = message
            {
                budget = input_media_budget(budget, images, files, audio)?;
            }
        }
    }
    Ok(())
}

/// Shared bounds for normal turns and operation-bound queued input.
pub(crate) fn validate_message_input(
    text: &str,
    images: &[super::ImageRef],
    files: &[FileRef],
    audio: &[String],
    paste_ranges: &[super::PasteRange],
) -> Result<()> {
    validate_message_fields(text, images, files, audio, paste_ranges)?;
    Ok(())
}

/// Also used to restore pending input. Older versions allowed ordinary files
/// alongside a full image budget; do not invalidate those durable messages.
pub(crate) fn validate_message_fields(
    text: &str,
    images: &[super::ImageRef],
    files: &[FileRef],
    audio: &[String],
    paste_ranges: &[super::PasteRange],
) -> Result<()> {
    super::validate_paste_ranges(text, paste_ranges)?;
    validate_message_files(files)?;
    super::validate_message_images(images)?;
    if !audio.is_empty() {
        input_media_budget(super::MediaBudget::default(), images, files, audio)?;
    }
    if (text.trim().is_empty() && images.is_empty() && files.is_empty())
        || text.len() > 128 * 1024
        || text.contains('\0')
    {
        return Err(Error::Invalid(
            "Message must contain text or attachments within the input bounds.",
        ));
    }
    Ok(())
}
