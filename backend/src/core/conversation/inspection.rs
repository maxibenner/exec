//! Owned by the runner between one tool batch and its next decision (including retry).
//! Never put these inputs in State: even a concurrent investigation must not see them.
use super::*;

pub(super) const INSPECT_MEDIA: &str = "inspect_media";

#[derive(Default)]
pub(super) struct Inspections {
    pub(super) account: Option<String>,
    pub(super) results: HashMap<String, Inspection>,
    budget: MediaBudget,
}

#[derive(Default)]
pub(super) struct Inspection {
    images: Vec<(ImageInput, usize, u32)>,
    audio: Vec<(AudioInput, usize)>,
    frame_count: usize,
    clip_count: usize,
}

impl Inspections {
    pub(super) fn new(account: Option<String>) -> Self {
        Self {
            account,
            ..Self::default()
        }
    }

    pub(super) async fn stage(
        &mut self,
        id: String,
        media: InspectionMedia,
        cancel: &CancellationToken,
    ) -> Result<()> {
        check_cancel(cancel)?;
        // Bound the *batch*, not just individual tools. Do container checks once,
        // off the async executor; re-budget on dispatch against newer user input.
        let mut budget = self.budget;
        let token = cancel.clone();
        let task = tokio::task::spawn_blocking(move || {
            let mut result = Inspection {
                frame_count: media.images.len(),
                clip_count: media.audio.len(),
                ..Default::default()
            };
            for clip in media.audio {
                check_cancel(&token)?;
                let Ok(bytes) =
                    crate::images::decode_base64_with_limit(&clip.base64, MAX_MESSAGE_IMAGE_BYTES)
                else {
                    break;
                };
                let Some(next) = budget.including_clip(bytes.len()) else {
                    break;
                };
                if AudioInput::validate_bytes(&clip.media_type, &bytes).is_err() {
                    break;
                }
                budget = next;
                result.audio.push((clip, bytes.len()));
            }
            for frame in media.images {
                check_cancel(&token)?;
                let Ok(bytes) =
                    crate::images::decode_base64_with_limit(&frame.base64, MAX_MESSAGE_IMAGE_BYTES)
                else {
                    break;
                };
                let format = match frame.media_type.as_str() {
                    "image/png" => image::ImageFormat::Png,
                    "image/jpeg" => image::ImageFormat::Jpeg,
                    _ => break,
                };
                let Ok((width, height)) =
                    image::ImageReader::with_format(std::io::Cursor::new(&bytes), format)
                        .into_dimensions()
                else {
                    break;
                };
                let side = width.max(height);
                let Some(next) = budget.including_frame(bytes.len(), side) else {
                    break;
                };
                budget = next;
                result.images.push((frame, bytes.len(), side));
            }
            Ok::<_, Error>((result, budget))
        });
        let (result, budget) = tokio::select! { biased;
            _ = cancel.cancelled() => return Err(Error::Cancelled),
            result = task => result.map_err(|_| Error::Internal)??,
        };
        self.budget = budget;
        self.results.insert(id, result);
        Ok(())
    }
}

impl Inspection {
    pub(super) fn has_audio(&self) -> bool {
        !self.audio.is_empty()
    }
    pub(super) fn has_images(&self) -> bool {
        !self.images.is_empty()
    }

    // Only send ordered prefixes, never shift timestamps/labels past a missing input.
    pub(super) fn attach(
        &self,
        request: &mut ProviderRequest,
        index: usize,
        budget: &mut MediaBudget,
        audio: bool,
        images: bool,
    ) -> Result<()> {
        let Some(ContextMessage::Tool {
            text,
            outcome: ToolOutcome::Completed,
            ..
        }) = request.messages.get_mut(index)
        else {
            return Err(Error::Internal);
        };
        let mut clips = Vec::new();
        let mut frames = Vec::new();
        if audio {
            for (input, bytes) in &self.audio {
                let Some(next) = budget.including_clip(*bytes) else {
                    break;
                };
                *budget = next;
                clips.push(input.clone());
            }
        }
        if images {
            for (input, bytes, side) in &self.images {
                let Some(next) = budget.including_frame(*bytes, *side) else {
                    break;
                };
                *budget = next;
                frames.push(input.clone());
            }
        }
        for (kind, sent, total, unavailable) in [
            (
                "audio clips",
                clips.len(),
                self.clip_count,
                !audio && self.has_audio(),
            ),
            (
                "image frames",
                frames.len(),
                self.frame_count,
                !images && self.has_images(),
            ),
        ] {
            if sent < total {
                let reason = if unavailable {
                    "unavailable to this model or account"
                } else {
                    "invalid media or request limit"
                };
                text.push_str(&format!(
                    "\n[Inspection {kind}: first {sent} of {total} attached; remainder omitted ({reason}). Do not claim to have inspected omitted content.]"
                ));
            }
        }
        if !frames.is_empty() {
            request.images.insert(index, frames);
        }
        if !clips.is_empty() {
            request.audio.insert(index, clips);
        }
        Ok(())
    }
}
