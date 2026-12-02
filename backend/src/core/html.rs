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

/// The call determines the permitted result type as well as the basename.
#[derive(PartialEq, Eq)]
enum WriteTarget<'a> {
    SessionFile(&'a str),
    LegacyHtmlDraft(&'a str),
}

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
                            "edit_file" if arg("scope") == Some("session") => arg("path")
                                .filter(|p| valid_session_file_name(p))
                                .map(WriteTarget::SessionFile),
                            ILLUSTRATION_TOOL_NAME => arg("path")
                                .filter(|p| valid_html_name(p))
                                .map(WriteTarget::SessionFile),
                            "write_html" => arg("name")
                                .filter(|n| valid_html_name(n))
                                .map(WriteTarget::LegacyHtmlDraft),
                            _ => None,
                        };
                        if let Some(target) = target {
                            writes.insert(call.id.as_str(), target);
                        }
                    }
                }
                Message::Tool {
                    call_id,
                    outcome: ToolOutcome::Completed,
                    details: Some(details),
                    ..
                } => {
                    let (target, file) = match details {
                        ToolDetails::SessionFile { file } => {
                            (WriteTarget::SessionFile(file.name.as_str()), file)
                        }
                        ToolDetails::HtmlDraft { draft } => {
                            (WriteTarget::LegacyHtmlDraft(draft.name.as_str()), draft)
                        }
                        _ => continue,
                    };
                    if files.get(file.file_id.as_str()).copied() != Some(call_id.as_str())
                        || writes.remove(call_id.as_str()) != Some(target)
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
    use serde_json::{Value, json};

    fn write_fixture(tool: &str, arguments: Value, file: &SessionFileRef) -> Value {
        json!({
            "version": 12, "id": new_id(), "model": "fake", "workspace": "/tmp", "maxSteps": 8,
            "configuration": ConversationConfiguration::legacy(),
            "operation": {"id":new_id(), "state":"completed"}, "executingToolID":null,
            "resources":[{"id":file.file_id, "kind":"file", "callID":"edit"}],
            "messages":[
                {"role":"user", "id":new_id(), "text":"edit"},
                {"role":"assistant", "id":new_id(), "text":"", "status":"completed", "calls":[{
                    "name":tool, "id":"edit", "arguments":arguments
                }]},
                {"role":"tool", "id":new_id(), "callID":"edit", "text":"saved", "outcome":"completed",
                 "details":ToolDetails::SessionFile { file: file.clone() }}
            ]
        })
    }
    fn record(value: Value) -> ConversationRecord {
        serde_json::from_value(value).unwrap()
    }

    #[test]
    fn only_a_completed_matching_session_edit_confers_authority() {
        let file = SessionFileRef {
            name: "README".into(),
            revision: "a".repeat(64),
            file_id: new_id(),
        };
        let fixture = write_fixture(
            "edit_file",
            json!({"scope":"session", "path":"README"}),
            &file,
        );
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

    fn illustration_fixture(html: &str) -> (Value, SessionFileRef) {
        let file = SessionFileRef {
            name: "plot.html".into(),
            revision: crate::tools::revision(html.as_bytes()),
            file_id: new_id(),
        };
        let args = json!({"path": file.name, "expected_revision":"new", "html":html});
        (write_fixture("create_illustration", args, &file), file)
    }

    #[test]
    fn illustration_authority_requires_a_completed_matching_call_path_revision_and_reservation() {
        let (fixture, file) = illustration_fixture("<p>First</p>");
        let restored = record(fixture.clone()).recover().unwrap();
        assert_eq!(
            SessionFiles::from_record(&restored)
                .unwrap()
                .current(&file.name),
            Some(&file)
        );
        for (pointer, value) in [
            ("/messages/1/calls/0/name", json!("read_file")),
            ("/messages/1/calls/0/arguments/path", json!("other.html")),
            (
                "/messages/1/calls/0/arguments/expected_revision",
                json!("b".repeat(64)),
            ),
            (
                "/messages/1/calls/0/arguments/html",
                json!("<p>Different</p>"),
            ),
            ("/messages/2/details/type", json!("html_draft")),
            ("/messages/2/details", json!({"type":"visual", "version":1})),
            ("/messages/2/outcome", json!("failed")),
            ("/resources/0/kind", json!("image")),
            ("/resources/0/callID", json!("")),
            ("/resources/0/id", json!(new_id())),
        ] {
            let mut forged = fixture.clone();
            *forged.pointer_mut(pointer).unwrap() = value;
            assert!(
                record(forged).recover().is_err(),
                "accepted change at {pointer}"
            );
        }
        for path in ["plot.svg", "plot.HTML", "../plot.html"] {
            let mut forged = fixture.clone();
            forged["messages"][1]["calls"][0]["arguments"]["path"] = json!(path);
            forged["messages"][2]["details"]["name"] = json!(path);
            assert!(record(forged).recover().is_err());
        }
        let mut interrupted = fixture;
        interrupted["messages"][2]["outcome"] = json!("interrupted");
        interrupted["messages"][2]["details"] = Value::Null;
        let recovered = record(interrupted).recover().unwrap();
        assert!(
            SessionFiles::from_record(&recovered)
                .unwrap()
                .current(&file.name)
                .is_none()
        );
    }

    #[tokio::test]
    async fn illustration_replacement_and_publication_use_the_exact_restored_revision() {
        use crate::{
            files::FileStore,
            images::ImageStore,
            tools::{create_illustration_tool, create_show_file_tool},
        };
        let temp = tempfile::tempdir().unwrap();
        let store = FileStore::open(temp.path().join("files")).await.unwrap();
        let before = "<p>First</p>";
        let (fixture, first) = illustration_fixture(before);
        let mut restored = record(fixture).recover().unwrap();
        store
            .put(
                restored.id.clone(),
                first.file_id.clone(),
                first.name.clone(),
                before.as_bytes().into(),
            )
            .await
            .unwrap();
        let mut ctx = ToolContext::idle(
            restored.id.clone(),
            "fake".into(),
            None,
            String::new(),
            None,
        );
        ctx.session_files = SessionFiles::from_record(&restored).unwrap();
        ctx.call_id = "replace".into();
        let tool = create_illustration_tool(store.clone());
        let after = "<!doctype html><title>Updated</title><p>Second</p>\n";
        let arguments = |expected: &str| {
            json!({"path":first.name, "expected_revision":expected, "html":after})
                .as_object()
                .unwrap()
                .clone()
        };
        for stale in ["new", &"0".repeat(64)] {
            assert!(tool.prepare(arguments(stale), ctx.clone()).await.is_err());
        }
        let call = ToolCall {
            id: ctx.call_id.clone(),
            name: "create_illustration".into(),
            arguments: arguments(&first.revision),
        };
        let action = tool
            .prepare(call.arguments.clone(), ctx.clone())
            .await
            .unwrap();
        assert!(action.approval().unwrap().contains(&first.revision));
        restored.resources.extend(action.resources());
        let output = action.execute_output().await.unwrap();
        let Some(ToolDetails::SessionFile { file: second }) = &output.details else {
            panic!("expected a private replacement")
        };
        let latest = crate::tools::revision(after.as_bytes());
        assert_ne!(second.file_id, first.file_id);
        assert_eq!(second.revision, latest);
        restored.messages.extend([
            Message::Assistant {
                id: new_id(),
                text: String::new(),
                status: MessageStatus::Completed,
                calls: vec![call],
            },
            Message::Tool {
                id: new_id(),
                call_id: ctx.call_id.clone(),
                outcome: ToolOutcome::Completed,
                text: output.text,
                details: output.details,
            },
        ]);
        ctx.session_files = SessionFiles::from_record(&restored.recover().unwrap()).unwrap();
        let images = ImageStore::open(temp.path().join("images")).await.unwrap();
        let publisher = create_show_file_tool(store.clone(), images);
        let show = |revision: &str| {
            publisher.prepare(
                json!({"path":first.name,"revision":revision,"title":"Plot","summary":"Updated"})
                    .as_object()
                    .unwrap()
                    .clone(),
                ctx.clone(),
            )
        };
        assert!(show(&first.revision).await.is_err());
        let published = show(&latest).await.unwrap().execute_output().await.unwrap();
        assert!(
            matches!(published.details, Some(ToolDetails::Html { source, revision, .. }) if source == after && revision == latest)
        );
        assert_eq!(store.load_session_file(first).await.unwrap(), before);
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
