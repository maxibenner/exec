//! Metadata from the subscription catalog, not inferred from model names or other modalities.
use super::invalid;
use crate::{
    Result,
    core::{ChatEffort, ChatModel, valid_model_id},
};
use serde_json::Value;
use std::collections::HashSet;

// These Codex modes need client orchestration; neither is a literal Responses effort.
fn catalog_request_effort(level: &Value) -> Option<&str> {
    level
        .as_str()
        .filter(|id| !matches!(*id, "ultra" | "persistent"))
}

pub(super) fn parse(response: &Value) -> Result<Vec<ChatModel>> {
    let models = response["models"]
        .as_array()
        .filter(|a| a.len() <= 256)
        .ok_or_else(invalid)?;
    let mut result = Vec::new();
    for item in models {
        if item.get("visibility").is_some_and(|v| v != "list") {
            continue;
        }
        let id = item["slug"]
            .as_str()
            .filter(|id| valid_model_id(id))
            .ok_or_else(invalid)?
            .to_owned();
        let name = item["display_name"]
            .as_str()
            .unwrap_or(&id)
            .chars()
            .take(256)
            .collect();
        let percent = item["effective_context_window_percent"]
            .as_u64()
            .unwrap_or(100);
        let context_window = item["context_window"]
            .as_u64()
            .filter(|n| *n > 0 && *n <= 10_000_000 && (1..=100).contains(&percent))
            .map(|n| n * percent / 100);
        let default_effort =
            catalog_request_effort(&item["default_reasoning_level"]).map(str::to_owned);
        let mut efforts = Vec::new();
        let mut seen = HashSet::new();
        if let Some(levels) = item["supported_reasoning_levels"].as_array() {
            for level in levels.iter().take(32) {
                if let Some(id) = catalog_request_effort(&level["effort"])
                    .filter(|id| !id.is_empty() && id.len() <= 64 && seen.insert(id.to_string()))
                {
                    efforts.push(ChatEffort {
                        id: id.into(),
                        name: if id == "xhigh" {
                            "Extra High".into()
                        } else {
                            id.into()
                        },
                    });
                }
            }
        }
        let accepts = |modality: &str| {
            item["input_modalities"]
                .as_array()
                .is_some_and(|inputs| inputs.iter().any(|v| v == modality))
        };
        result.push(ChatModel {
            id,
            name,
            context_window,
            max_output_tokens: None,
            efforts,
            default_effort,
            provider: None,
            accepts_images: Some(accepts("image")),
            accepts_audio: Some(accepts("audio")),
        });
    }
    Ok(result)
}

pub(super) fn unique_model<'a>(models: &'a [ChatModel], slug: &str) -> Option<&'a ChatModel> {
    let mut matched = models.iter().filter(|m| m.id == slug);
    // Unknown, ambiguous and non-advertised capabilities cannot authorize an upload.
    let model = matched.next()?;
    matched.next().is_none().then_some(model)
}
pub(super) fn accepts_audio(models: &[ChatModel], slug: &str) -> bool {
    unique_model(models, slug).and_then(|m| m.accepts_audio) == Some(true)
}
pub(super) fn accepts_images(models: &[ChatModel], slug: &str) -> bool {
    unique_model(models, slug).and_then(|m| m.accepts_images) == Some(true)
}
