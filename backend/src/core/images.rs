//! Native image references. Model-facing text uses portable session paths.
use crate::{Error, Result};
use async_trait::async_trait;
use serde::{Deserialize, Serialize};

// Separate chat attachment limits from tool input/output limits.
pub(crate) const MAX_MESSAGE_IMAGE_BYTES: usize = 32 * 1024 * 1024;
pub(crate) const MAX_INLINE_REQUEST_BYTES: usize = 48 * 1024 * 1024;
const MAX_MESSAGE_IMAGES: usize = 600;
pub(crate) const MAX_MESSAGE_IMAGE_SIDE: u32 = 8192;

// Audio and images share one decoded-byte budget. Track the largest image side
// across groups as well: adding an older group can lower the
// dimension limit for images already selected. Never evict a newer group.
#[derive(Default, Clone, Copy)]
pub(crate) struct MediaBudget {
    image_count: usize,
    attached_images: usize,
    audio_count: usize,
    bytes: usize,
    side: u32,
}
impl MediaBudget {
    pub(crate) fn including_audio<'a>(
        mut self,
        files: impl IntoIterator<Item = &'a super::FileRef>,
    ) -> Option<Self> {
        for file in files {
            self = self.including_clip(file.byte_count)?;
        }
        Some(self)
    }
    pub(crate) fn including_clip(mut self, bytes: usize) -> Option<Self> {
        self.audio_count = self.audio_count.checked_add(1)?;
        self.bytes = self.bytes.checked_add(bytes)?;
        (self.audio_count <= super::MAX_MESSAGE_FILES && self.bytes <= MAX_MESSAGE_IMAGE_BYTES)
            .then_some(self)
    }
    pub(crate) fn including_images(mut self, images: &[ImageRef]) -> Option<Self> {
        for image in images {
            // The chat attachment count is not a sampling limit for inspect_media.
            if self.attached_images >= MAX_MESSAGE_IMAGES {
                return None;
            }
            self.attached_images += 1;
            self = self.including_frame(image.byte_count, image.width.max(image.height))?;
        }
        Some(self)
    }
    pub(crate) fn including_frame(mut self, bytes: usize, side: u32) -> Option<Self> {
        self.image_count = self.image_count.checked_add(1)?;
        self.bytes = self.bytes.checked_add(bytes)?;
        self.side = self.side.max(side);
        let side_limit = if self.image_count >= 15 {
            4096
        } else {
            MAX_MESSAGE_IMAGE_SIDE
        };
        (self.bytes <= MAX_MESSAGE_IMAGE_BYTES && self.side <= side_limit).then_some(self)
    }
}

pub(crate) fn validate_message_images(images: &[ImageRef]) -> Result<()> {
    if MediaBudget::default().including_images(images).is_none() {
        return Err(Error::Invalid(
            "Attach up to 600 images totaling at most 32 MiB; maximum side is 8192 pixels, or 4096 for 15 or more images.",
        ));
    }
    images.iter().try_for_each(ImageRef::validate)
}

pub(crate) const MAX_TOOL_IMAGE_PIXELS: u64 = 32_000_000;
pub(crate) const MAX_IMAGE_BYTES: usize = 8 * 1024 * 1024;
pub(crate) const IMPORTED_IMAGE_ORIGIN: &str = "imported";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ImageRef {
    pub id: String,
    pub name: String,
    pub media_type: String,
    pub width: u32,
    pub height: u32,
    pub byte_count: usize,
    pub sha256: String,
}
impl ImageRef {
    pub fn session_path(&self) -> String {
        let ext = if self.media_type == "image/jpeg" {
            "jpg"
        } else {
            "png"
        };
        format!("$SESSION/images/{}.{ext}", self.id)
    }

    pub fn validate(&self) -> Result<()> {
        if !super::valid_id(&self.id)
            || self.name.is_empty()
            || self.name.len() > 256
            || self.name.chars().any(char::is_control)
            || !["image/png", "image/jpeg"].contains(&self.media_type.as_str())
            || self.width == 0
            || self.height == 0
            || self.width > MAX_MESSAGE_IMAGE_SIDE
            || self.height > MAX_MESSAGE_IMAGE_SIDE
            || self.byte_count == 0
            || self.byte_count > MAX_MESSAGE_IMAGE_BYTES
            || self.sha256.len() != 64
            || !self.sha256.bytes().all(|b| b.is_ascii_hexdigit())
        {
            return Err(Error::Invalid("Invalid image reference."));
        }
        Ok(())
    }
}
#[derive(Clone)]
pub struct ImageInput {
    pub media_type: String,
    pub base64: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ImageData {
    pub image: ImageRef,
    pub base64: String,
}
#[async_trait]
pub trait ImageReader: Send + Sync {
    async fn load(&self, image: &ImageRef) -> Result<ImageInput>;
}
#[derive(Clone)]
pub struct GeneratedImage {
    pub bytes: Vec<u8>,
}
/// Decoded bytes per edit request (and therefore per input), independent of tool outputs.
pub const MAX_IMAGE_GENERATION_INPUT_BYTES: usize = MAX_MESSAGE_IMAGE_BYTES;

/// Encoded inputs are transient: never serialize or log this request as tool arguments.
#[derive(Clone)]
pub struct ImageGeneration {
    pub prompt: String,
    pub transparent_background: bool,
    pub input_images: Vec<ImageInput>,
}
impl ImageGeneration {
    pub fn validate(&self) -> Result<()> {
        if self.prompt.trim().is_empty()
            || self.prompt.len() > 16 * 1024
            || self.prompt.contains('\0')
        {
            return Err(Error::Invalid(
                "Image prompt must be nonempty and at most 16 KiB.",
            ));
        }
        let mut total_bytes = 0usize;
        for image in &self.input_images {
            let encoded = image.base64.as_bytes();
            if !["image/png", "image/jpeg"].contains(&image.media_type.as_str())
                || encoded.is_empty()
                || !encoded.len().is_multiple_of(4)
            {
                return Err(Error::Invalid("Invalid image generation input."));
            }
            // Provider inputs use padded standard base64. Count each input's padding
            // separately: the limit applies to file bytes, not data URL lengths.
            let padding = if encoded.ends_with(b"==") {
                2
            } else {
                usize::from(encoded.ends_with(b"="))
            };
            let bytes = encoded.len() / 4 * 3 - padding;
            if bytes > MAX_IMAGE_GENERATION_INPUT_BYTES {
                return Err(Error::Invalid(
                    "Each image generation input must be at most 32 MiB.",
                ));
            }
            total_bytes = total_bytes.saturating_add(bytes);
            if total_bytes > MAX_IMAGE_GENERATION_INPUT_BYTES {
                return Err(Error::Invalid(
                    "Image generation inputs exceed 32 MiB combined.",
                ));
            }
        }
        Ok(())
    }
}

pub(crate) fn image_context(text: &str, images: &[ImageRef]) -> String {
    if images.is_empty() {
        return text.into();
    }
    let paths: Vec<_> = images
        .iter()
        .map(|image| serde_json::json!({"name": image.name, "path": image.session_path()}))
        .collect();
    format!(
        "{text}\n\nImages in order: {}",
        serde_json::Value::Array(paths)
    )
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WindowInfo {
    pub id: u32,
    pub title: String,
}

#[cfg(test)]
mod message_limits {
    use super::*;

    #[test]
    fn model_gets_portable_paths_in_display_order_without_changing_the_wire_format() {
        let image = ImageRef {
            id: crate::core::new_id(),
            name: "plan.png".into(),
            media_type: "image/png".into(),
            width: 2,
            height: 3,
            byte_count: 70,
            sha256: "a".repeat(64),
        };
        let photo = ImageRef {
            id: crate::core::new_id(),
            name: "photo.jpg".into(),
            media_type: "image/jpeg".into(),
            ..image.clone()
        };
        let text = image_context("Edit", &[image.clone(), photo.clone()]);
        assert!(
            text.find(&format!("$SESSION/images/{}.png", image.id))
                .unwrap()
                < text
                    .find(&format!("$SESSION/images/{}.jpg", photo.id))
                    .unwrap()
        );
        assert!(!text.contains(&image.sha256));
        assert!(!text.contains("generate_image"));
        assert!(serde_json::to_value(image).unwrap().get("path").is_none());
    }

    #[test]
    fn batch_boundaries_and_cross_message_dimension_limit() {
        let mut image = ImageRef {
            id: crate::core::new_id(),
            name: "input.png".into(),
            media_type: "image/png".into(),
            width: 8192,
            height: 8192,
            byte_count: 32 * 1024 * 1024,
            sha256: "a".repeat(64),
        };
        assert!(validate_message_images(std::slice::from_ref(&image)).is_ok());
        image.byte_count += 1;
        assert!(validate_message_images(std::slice::from_ref(&image)).is_err());
        image.byte_count = 1;
        let fourteen = MediaBudget::default()
            .including_images(&vec![image.clone(); 14])
            .unwrap();
        image.width = 4096;
        image.height = 4096;
        assert!(
            fourteen
                .including_images(std::slice::from_ref(&image))
                .is_none()
        );
        assert!(validate_message_images(&vec![image.clone(); 600]).is_ok());
        assert!(validate_message_images(&vec![image; 601]).is_err());
    }
}
