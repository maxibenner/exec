//! Native media is resolved for one effective provider request, never for a checkpoint.
use super::*;

pub(crate) const UNSUPPORTED_AUDIO: &str = "The selected model does not accept native audio input.";

struct AudioGroup {
    files: Vec<FileRef>,
    account: Option<String>,
    // New input must reach its first decision intact. Old audio is best-effort context.
    required: bool,
}

pub(super) struct ReplayMedia {
    pub(super) inspections: Inspections,
    images: HashMap<String, Vec<ImageRef>>,
    audio: HashMap<String, AudioGroup>,
}

impl ReplayMedia {
    pub(super) fn snapshot(
        record: &ConversationRecord,
        end: usize,
        new_from: usize,
    ) -> Result<Self> {
        let mut audio = HashMap::new();
        for (i, message) in record.messages[..end].iter().enumerate() {
            if let Message::User {
                id,
                files,
                audio: selection,
                audio_account,
                ..
            } = message
                && !selection.is_empty()
            {
                let files = selected_audio_files(selection, files)?
                    .into_iter()
                    .cloned()
                    .collect();
                audio.insert(
                    id.clone(),
                    AudioGroup {
                        files,
                        account: audio_account.clone(),
                        required: i >= new_from,
                    },
                );
            }
        }
        Ok(Self {
            inspections: Inspections::default(),
            images: record.provider_images(end),
            audio,
        })
    }
}

/// Bind an asynchronous capability lookup to the model and operation it inspected.
/// No state lock is held during lookup; acceptance checks the model again under lock.
pub(crate) struct AudioTarget {
    pub(super) account: Option<String>,
    model: String,
    epoch: CancellationToken,
    caller: CancellationToken,
}
impl Conversation {
    pub(crate) fn audio_target(
        &self,
        operation: Option<&str>,
        selection: &[String],
        caller: &CancellationToken,
    ) -> Result<Option<AudioTarget>> {
        let s = self.state();
        // A new turn also promotes input retained after an interrupted operation.
        let promotes_audio =
            operation.is_none() && s.record.pending_input.iter().any(Message::has_audio);
        if selection.is_empty() && !promotes_audio {
            return Ok(None);
        }
        if s.storage_error.is_some() {
            return Err(Error::Storage);
        }
        if s.disposed || s.updating {
            return Err(Error::Busy);
        }
        let epoch = match operation {
            Some(id) if s.record.operation.as_ref().is_some_and(|op| op.id == id) => s
                .active
                .as_ref()
                .filter(|a| !a.finishing && !a.cancel.is_cancelled())
                .ok_or(Error::Busy)?
                .cancel
                .clone(),
            None if s.active.is_none() => s.investigation_epoch.clone(),
            _ => return Err(Error::Busy),
        };
        Ok(Some(AudioTarget {
            model: s.record.model.clone(),
            account: self.provider.audio_account(&s.record.model),
            epoch,
            caller: caller.clone(),
        }))
    }

    pub(crate) async fn check_audio_target(&self, target: &AudioTarget) -> Result<()> {
        let cancel = target.caller.child_token();
        let _guard = cancel.clone().drop_guard();
        let grant = tokio::select! { biased;
            _ = target.epoch.cancelled() => return Err(Error::Busy),
            _ = cancel.cancelled() => return Err(Error::Cancelled),
            result = self.provider.audio_grant(&target.model, cancel.clone()) => result?,
        };
        let grant = grant.ok_or(Error::Invalid(UNSUPPORTED_AUDIO))?;
        if target.account.as_ref() != Some(&grant) {
            return Err(Error::Busy);
        }
        if self.audio.lock().unwrap().is_none() {
            return Err(Error::Invalid("Audio storage is unavailable."));
        }
        Ok(())
    }

    async fn accepts_audio(&self, request: &ProviderRequest) -> Result<bool> {
        let Some(grant) = self
            .provider
            .audio_grant(&request.model, request.cancel.clone())
            .await?
        else {
            return Ok(false);
        };
        if self.provider.audio_account(&request.model).as_ref() != Some(&grant) {
            return Err(Error::Invalid(AUDIO_ACCOUNT_MISMATCH));
        }
        Ok(true)
    }

    pub(super) fn validate_audio_admission(
        s: &State,
        images: &[ImageRef],
        files: &[FileRef],
        selection: &[String],
        target: Option<&AudioTarget>,
    ) -> Result<()> {
        if let Some(target) = target {
            check_cancel(&target.caller)?;
            if target.model != s.record.model || target.epoch.is_cancelled() {
                return Err(Error::Busy);
            }
        } else if !selection.is_empty() {
            return Err(Error::Invalid(UNSUPPORTED_AUDIO));
        } else if s.active.is_none() && s.record.pending_input.iter().any(Message::has_audio) {
            // A file-only submit can race another turn leaving audio in the queue
            // during file resolution. Do not promote it without model preflight.
            return Err(Error::Busy);
        }
        // Multiple steers can arrive before the first request or during compaction.
        // Don't acknowledge a combination which cannot fit, or evict an unsent selection.
        let from = s
            .active
            .as_ref()
            .map_or(s.record.messages.len(), |a| a.unrequested_from);
        let queued = s.record.messages[from..]
            .iter()
            .chain(&s.record.pending_input);
        if let Some(target) = target
            && queued.clone().any(|message| {
                matches!(message, Message::User { audio, audio_account, .. }
                if !audio.is_empty() && audio_account != &target.account)
            })
        {
            return Err(Error::Invalid(AUDIO_ACCOUNT_MISMATCH));
        }
        validate_queued_media(queued, images, files, selection)
    }

    pub(super) async fn resolve_media(
        &self,
        request: &mut ProviderRequest,
        media: &ReplayMedia,
        compaction: bool,
    ) -> Result<Vec<usize>> {
        let cancel = request.cancel.clone();
        let indices = tokio::select! { biased;
            _ = cancel.cancelled() => return Err(Error::Cancelled),
            result = self.prepare_media(request, media, compaction) => result?,
        };
        check_cancel(&cancel)?;
        request.audio_admissions.clear();
        let inspections = &media.inspections;
        if !request.audio.is_empty() || !inspections.results.is_empty() {
            let account = self.provider.audio_account(&request.model);
            for &index in &indices {
                let id = &request.message_ids[index];
                let (expected, required) = if inspections.results.contains_key(id) {
                    if !request.audio.contains_key(&index) && !request.images.contains_key(&index) {
                        continue;
                    }
                    (&inspections.account, false)
                } else if request.audio.contains_key(&index) {
                    let group = media.audio.get(id).ok_or(Error::Internal)?;
                    (&group.account, group.required)
                } else {
                    continue;
                };
                let Some(account) = account
                    .as_ref()
                    .filter(|stamp| expected.as_ref() == Some(*stamp))
                else {
                    return Err(Error::Invalid(AUDIO_ACCOUNT_MISMATCH));
                };
                request.audio_admissions.insert(
                    id.clone(),
                    AudioAdmission {
                        account: account.clone(),
                        required,
                    },
                );
            }
        }
        Ok(indices)
    }

    async fn prepare_media(
        &self,
        request: &mut ProviderRequest,
        media: &ReplayMedia,
        compaction: bool,
    ) -> Result<Vec<usize>> {
        // Investigations only append rows. Reuse an
        // immutable image group only if this request selects its index again.
        let mut previous_images = std::mem::take(&mut request.images);
        let indices = if compaction {
            self.provider.compaction_image_context_indices(request)?
        } else {
            self.provider.image_context_indices(request)?
        };
        // The indices are into the original request, including runtime policy rows.
        if indices
            .last()
            .is_some_and(|&i| i >= request.message_ids.len())
            || indices.windows(2).any(|p| p[0] >= p[1])
        {
            return Err(Error::Internal);
        }
        let inspections = &media.inspections;
        if media.images.is_empty() && media.audio.is_empty() && inspections.results.is_empty() {
            return Ok(indices);
        }
        let has_audio = |i: &usize| media.audio.get(&request.message_ids[*i]);
        let needed = media.audio.values().filter(|g| g.required).count();
        let mut visible = indices.iter().filter_map(has_audio).peekable();
        let has_visible_audio = visible.peek().is_some();
        if visible.filter(|g| g.required).count() != needed {
            return Err(Error::Invalid(
                "Newly selected audio is missing from the model request.",
            ));
        }
        let inspect = !inspections.results.is_empty()
            && request.tools.iter().any(|tool| {
                matches!(
                    tool.name.as_str(),
                    INSPECT_MEDIA | "show_file" | "inspect_file"
                )
            })
            && inspections
                .account
                .as_ref()
                .is_some_and(|stamp| !stamp.is_empty())
            && inspections.account == self.provider.audio_account(&request.model);
        let visible_results = indices
            .iter()
            .filter_map(|&i| inspections.results.get(&request.message_ids[i]));
        let tool_audio = inspect && visible_results.clone().any(|result| result.has_audio());
        let tool_images = inspect
            && visible_results.clone().any(|result| result.has_images())
            && self
                .provider
                .accepts_images(&request.model, request.cancel.clone())
                .await?;
        let supported = (has_visible_audio || tool_audio) && self.accepts_audio(request).await?;
        if !supported && needed > 0 {
            return Err(Error::Invalid(UNSUPPORTED_AUDIO));
        }

        let mut budget = MediaBudget::default();
        let mut selected = Vec::new();
        // Plan newest first, before any reads. Count the joint decoded size of audio
        // and images so older media cannot crowd new files out of the transport body.
        for &index in indices.iter().rev() {
            let id = &request.message_ids[index];
            if let Some(result) = inspections.results.get(id) {
                result.attach(
                    request,
                    index,
                    &mut budget,
                    tool_audio && supported,
                    tool_images,
                )?;
                continue;
            }
            let mut images = media.images.get(id).map_or(&[][..], Vec::as_slice);
            let group = media.audio.get(id);
            let files = if let Some(group) = group {
                if supported {
                    group.files.as_slice()
                } else {
                    notice(request, index, AUDIO_UNAVAILABLE)?;
                    &[]
                }
            } else {
                &[]
            };
            if !images.is_empty()
                && !self
                    .provider
                    .accepts_images(&request.model, request.cancel.clone())
                    .await?
            {
                if !matches!(request.messages[index], ContextMessage::Tool { .. }) {
                    return Err(Error::Invalid(
                        "The selected model does not accept image input.",
                    ));
                }
                notice(
                    request,
                    index,
                    "\n[Image contents are unavailable to this model. Do not claim to have inspected them.]",
                )?;
                images = &[];
            }
            if files.is_empty() && images.is_empty() {
                continue;
            }
            let required = group.is_some_and(|g| g.required);
            if let Some(next) = budget
                .including_audio(files)
                .and_then(|b| b.including_images(images))
            {
                budget = next;
                selected.push((index, files, images, required));
            } else {
                if required {
                    return Err(Error::Invalid(NATIVE_MEDIA_LIMIT));
                }
                if !files.is_empty() {
                    notice(
                        request,
                        index,
                        "\n[Older audio contents omitted from this request. Do not claim to have heard them.]",
                    )?;
                }
                if !images.is_empty() {
                    notice(
                        request,
                        index,
                        "\n[Older image contents omitted from this request. Do not claim to have inspected them.]",
                    )?;
                }
            }
        }
        let image_reader = self.images.lock().unwrap().clone();
        let audio_reader = self.audio.lock().unwrap().clone();
        for (index, files, images, required) in selected.into_iter().rev() {
            if !images.is_empty() {
                let inputs = if let Some(inputs) = previous_images.remove(&index) {
                    inputs
                } else {
                    let reader = image_reader
                        .as_ref()
                        .ok_or(Error::Invalid("Image storage is unavailable."))?;
                    let mut inputs = Vec::with_capacity(images.len());
                    for image in images {
                        check_cancel(&request.cancel)?;
                        inputs.push(reader.load(image).await?);
                    }
                    inputs
                };
                request.images.insert(index, inputs);
            }
            if !files.is_empty() {
                match load_audio_group(audio_reader.as_deref(), files, &request.cancel).await {
                    Ok(inputs) => {
                        request.audio.insert(index, inputs);
                    }
                    Err(Error::Cancelled) => return Err(Error::Cancelled),
                    Err(err) if required => return Err(err),
                    Err(_) => notice(request, index, AUDIO_UNAVAILABLE)?,
                }
            }
        }
        // A catalog can be refreshed during I/O. Never send bytes on a stale grant.
        if !request.audio.is_empty() && !self.accepts_audio(request).await? {
            if needed > 0 {
                return Err(Error::Invalid(UNSUPPORTED_AUDIO));
            }
            for (index, _) in std::mem::take(&mut request.audio) {
                notice(request, index, AUDIO_UNAVAILABLE)?;
            }
        }
        Ok(indices)
    }
}

// The message labels clips in selection order. Never send a partial, mislabeled group.
async fn load_audio_group(
    reader: Option<&dyn AudioReader>,
    files: &[FileRef],
    cancel: &CancellationToken,
) -> Result<Vec<AudioInput>> {
    let reader = reader.ok_or(Error::Invalid("Audio storage is unavailable."))?;
    let mut inputs = Vec::with_capacity(files.len());
    for file in files {
        check_cancel(cancel)?;
        let input = reader.load_audio(file).await?;
        if input.base64.len() != file.byte_count.div_ceil(3) * 4
            || Some(input.media_type.as_str()) != audio_media_type(&file.name)
        {
            return Err(Error::Invalid(
                "Audio input does not match the managed file.",
            ));
        }
        inputs.push(input);
    }
    Ok(inputs)
}

fn notice(request: &mut ProviderRequest, index: usize, notice: &str) -> Result<()> {
    match request.messages.get_mut(index) {
        Some(ContextMessage::User { text } | ContextMessage::Tool { text, .. }) => {
            text.push_str(notice);
            Ok(())
        }
        _ => Err(Error::Internal),
    }
}
