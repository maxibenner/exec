//! Private session files are identified by basename and immutable, call-owned versions.
use super::*;
use crate::{Error, Result};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

pub const MAX_SESSION_FILE_BYTES: usize = 24 * 1024;
pub const MAX_HTML_BYTES: usize = MAX_SESSION_FILE_BYTES;

pub fn valid_session_file_name(name: &str) -> bool {
    name.len() <= 255
        && name
            .as_bytes()
            .first()
            .is_some_and(u8::is_ascii_alphanumeric)
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
}
pub(crate) fn valid_html_name(name: &str) -> bool {
    valid_session_file_name(name) && name.ends_with(".html")
}
pub(crate) fn valid_session_file_revision(revision: &str) -> bool {
    revision.len() == 64
        && revision
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SessionFileRef {
    pub name: String,
    pub revision: String,
    pub file_id: String,
}

/// Historical name for the reference carried by a `write_html` result.
pub type HtmlDraftRef = SessionFileRef;

/// Constructed only from consumed history and the current (not cleanup) ownership ledger.
#[derive(Default, Clone)]
pub struct SessionFiles(HashMap<String, SessionFileRef>);
impl SessionFiles {
    pub fn current(&self, name: &str) -> Option<&SessionFileRef> {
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
                    for call in calls {
                        let arg = |key| call.arguments.get(key).and_then(serde_json::Value::as_str);
                        let target = match call.name.as_str() {
                            "edit_file" if arg("scope") == Some("session") => {
                                arg("path").filter(|p| valid_session_file_name(p))
                            }
                            "write_html" => arg("name").filter(|n| valid_html_name(n)),
                            _ => None,
                        };
                        if let Some(target) = target {
                            writes.insert(call.id.as_str(), (call.name.as_str(), target));
                        }
                    }
                }
                Message::Tool {
                    call_id,
                    outcome: ToolOutcome::Completed,
                    details: Some(details),
                    ..
                } => {
                    let (writer, file) = match details {
                        ToolDetails::SessionFile { file } => ("edit_file", file),
                        ToolDetails::HtmlDraft { draft } => ("write_html", draft),
                        _ => continue,
                    };
                    if files.get(file.file_id.as_str()).copied() != Some(call_id.as_str())
                        || writes.remove(call_id.as_str()) != Some((writer, file.name.as_str()))
                        || !valid_session_file_revision(&file.revision)
                        || !valid_id(&file.file_id)
                    {
                        return Err(Error::Invalid("Invalid session file reference."));
                    }
                    current.0.insert(file.name.clone(), file.clone());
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
    use serde_json::json;

    #[test]
    fn only_a_completed_matching_session_edit_confers_authority() {
        let file = SessionFileRef {
            name: "README".into(),
            revision: "a".repeat(64),
            file_id: new_id(),
        };
        let fixture = json!({
            "version": 12, "id": new_id(), "model": "fake", "workspace": "/tmp", "maxSteps": 8,
            "configuration": ConversationConfiguration::legacy(),
            "operation": {"id":new_id(), "state":"completed"}, "executingToolID":null,
            "resources":[{"id":file.file_id, "kind":"file", "callID":"edit"}],
            "messages":[
                {"role":"user", "id":new_id(), "text":"edit"},
                {"role":"assistant", "id":new_id(), "text":"", "status":"completed", "calls":[{
                    "name":"edit_file", "id":"edit", "arguments":{"scope":"session", "path":"README"}
                }]},
                {"role":"tool", "id":new_id(), "callID":"edit", "text":"saved", "outcome":"completed",
                 "details":ToolDetails::SessionFile { file: file.clone() }}
            ]
        });
        let record = |v| serde_json::from_value::<ConversationRecord>(v).unwrap();
        let valid = record(fixture.clone());
        valid.validate().unwrap();
        assert_eq!(
            SessionFiles::from_record(&valid).unwrap().current("README"),
            Some(&file)
        );

        for args in [
            json!({"scope":"workspace", "path":"README"}),
            json!({"path":"README"}),
            json!({"scope":null, "path":"README"}),
            json!({"scope":"session", "path":"other"}),
        ] {
            let mut forged = fixture.clone();
            forged["messages"][1]["calls"][0]["arguments"] = args;
            assert!(record(forged).validate().is_err());
        }
        let mut attachment = fixture.clone();
        attachment["resources"][0]["callID"] = json!("");
        assert!(record(attachment).validate().is_err());

        // The reservation is checkpointed before execution. Recovery may retain it for
        // deletion, but a crash before the durable result must not make its bytes readable.
        let mut crash = fixture;
        crash["messages"].as_array_mut().unwrap().pop();
        crash["operation"]["state"] = json!("running");
        crash["executingToolID"] = json!("edit");
        let recovered = record(crash).recover().unwrap();
        assert_eq!(recovered.resources.len(), 1);
        assert!(
            SessionFiles::from_record(&recovered)
                .unwrap()
                .current("README")
                .is_none()
        );
    }

    #[test]
    fn name_is_a_safe_basename_not_a_path_or_url() {
        for name in ["README", "0", "plot.v2-dark_1.html", "a.HTML", "config.yml"] {
            assert!(valid_session_file_name(name), "{name:?}");
        }
        assert!(valid_session_file_name(&"a".repeat(255)));
        assert!(!valid_session_file_name(&"a".repeat(256)));
        for name in [
            "",
            ".html",
            ".hidden.html",
            "../a.html",
            "/a.html",
            "a/b.html",
            "a\\b.html",
            "a%2fb.html",
            "https://a.html",
            "a\n.html",
            "a b",
            "aé",
            "-file",
            "_file",
        ] {
            assert!(!valid_session_file_name(name), "{name:?}");
        }
        assert!(valid_html_name("plot.v2-dark_1.html"));
        for name in [".html", "a/b.html", "name.xhtml", "a.HTML", "README"] {
            assert!(!valid_html_name(name), "{name:?}");
        }
    }
}
