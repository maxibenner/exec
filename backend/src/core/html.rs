//! HTML drafts have opaque, call-owned file references, never attachment paths.
use super::*;
use crate::{Error, Result};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

pub const MAX_HTML_BYTES: usize = 24 * 1024;
pub(crate) fn valid_html_name(name: &str) -> bool {
    name.len() <= 255
        && name.strip_suffix(".html").is_some_and(|stem| {
            stem.as_bytes()
                .first()
                .is_some_and(u8::is_ascii_alphanumeric)
                && stem
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
        })
}
pub(crate) fn valid_html_revision(revision: &str) -> bool {
    revision.len() == 64
        && revision
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HtmlDraftRef {
    pub name: String,
    pub revision: String,
    pub file_id: String,
}

/// Constructed only from consumed history and the current (not cleanup) ownership ledger.
#[derive(Default, Clone)]
pub struct HtmlDrafts(HashMap<String, HtmlDraftRef>);
impl HtmlDrafts {
    pub(crate) fn current(&self, name: &str) -> Option<&HtmlDraftRef> {
        self.0.get(name)
    }
    pub(super) fn from_record(record: &ConversationRecord) -> Result<Self> {
        let mut current = Self::default();
        let mut writes = HashMap::new();
        let files: HashMap<_, _> = record
            .resources
            .iter()
            .filter(|r| r.kind == ResourceKind::File && !r.call_id.is_empty())
            .map(|r| (r.id.as_str(), r.call_id.as_str()))
            .collect();
        for message in &record.messages {
            match message {
                Message::Assistant {
                    calls,
                    status: MessageStatus::Completed,
                    ..
                } => {
                    for call in calls.iter().filter(|c| c.name == "write_html") {
                        writes.insert(
                            call.id.as_str(),
                            call.arguments.get("name").and_then(|v| v.as_str()),
                        );
                    }
                }
                Message::Tool {
                    call_id,
                    outcome: ToolOutcome::Completed,
                    details: Some(ToolDetails::HtmlDraft { draft }),
                    ..
                } => {
                    if files.get(draft.file_id.as_str()).copied() != Some(call_id.as_str())
                        || writes.remove(call_id.as_str()).flatten() != Some(draft.name.as_str())
                        || !valid_html_name(&draft.name)
                        || !valid_html_revision(&draft.revision)
                        || !valid_id(&draft.file_id)
                    {
                        return Err(Error::Invalid("Invalid HTML draft reference."));
                    }
                    current.0.insert(draft.name.clone(), draft.clone());
                }
                _ => {}
            }
        }
        Ok(current)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn name_is_a_safe_basename_not_a_path_or_url() {
        assert!(valid_html_name("plot.v2-dark_1.html"));
        for name in [
            ".html",
            ".hidden.html",
            "../a.html",
            "/a.html",
            "a/b.html",
            "a\\b.html",
            "a%2fb.html",
            "https://a.html",
            "a\n.html",
            "name.xhtml",
            "a.HTML",
        ] {
            assert!(!valid_html_name(name), "{name:?}");
        }
    }
}
