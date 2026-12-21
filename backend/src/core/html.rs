//! Private session files are identified by basename and immutable, call-owned versions.
use super::*;
use crate::{Error, Result};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

pub const MAX_SESSION_FILE_BYTES: usize = 256 * 1024;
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
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum IllustrationSourceKind {
    Text,
    Image,
    Script,
    Stream,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct IllustrationSource {
    pub name: String,
    pub kind: IllustrationSourceKind,
    pub source: String,
    pub sha256: Option<String>,
    pub refresh: bool,
}

/// The manifest lives only on the publishing call. Parsing never contacts a host
/// or consults the workspace: the reader must reject resolved private addresses
/// and walk workspace components without following symlinks at the time of use.
pub(crate) fn illustration_sources(call: &ToolCall) -> Result<Vec<IllustrationSource>> {
    parse_illustration_sources(&call.name, &call.arguments)
}

pub(crate) fn parse_illustration_sources(
    tool: &str,
    args: &Arguments,
) -> Result<Vec<IllustrationSource>> {
    let Some(value) = args.get("sources").filter(|v| !v.is_null()) else {
        return Ok(vec![]);
    };
    let items = value
        .as_array()
        .filter(|v| v.len() <= 12)
        .ok_or(Error::Invalid(
            "sources must be an array of at most 12 items.",
        ))?;
    if items.is_empty() {
        return Ok(vec![]);
    }
    let path = args.get("path").and_then(|v| v.as_str());
    if tool != "show_file" || !path.is_some_and(valid_html_name) {
        return Err(Error::Invalid(
            "Only an HTML show_file can declare live sources.",
        ));
    }
    let mut sources = Vec::with_capacity(items.len());
    for item in items {
        let invalid = || {
            Error::Invalid(
                "A source must have name, kind and source; sha256 and refresh are also accepted.",
            )
        };
        let fields = item
            .as_object()
            .filter(|o| {
                o.keys().all(|k| {
                    matches!(
                        k.as_str(),
                        "name" | "kind" | "source" | "sha256" | "refresh"
                    )
                })
            })
            .ok_or_else(invalid)?;
        let field = |key| {
            fields
                .get(key)
                .and_then(serde_json::Value::as_str)
                .ok_or_else(invalid)
        };
        let name = field("name")?;
        if name.len() > 32
            || !name.as_bytes().first().is_some_and(u8::is_ascii_alphabetic)
            || !name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
            || sources.iter().any(|s: &IllustrationSource| s.name == name)
        {
            return Err(Error::Invalid(
                "Source names must be unique and match [A-Za-z][A-Za-z0-9_-]{0,31}.",
            ));
        }
        let kind = match field("kind")? {
            "text" => IllustrationSourceKind::Text,
            "image" => IllustrationSourceKind::Image,
            "script" => IllustrationSourceKind::Script,
            "stream" => IllustrationSourceKind::Stream,
            _ => {
                return Err(Error::Invalid(
                    "Source kind must be text, image, script or stream.",
                ));
            }
        };
        let source = field("source")?;
        if let Some(id) = source.strip_prefix("asset:") {
            if kind != IllustrationSourceKind::Image
                || !valid_id(id)
                || fields.get("refresh").and_then(|v| v.as_bool()) != Some(false)
            {
                return Err(Error::Invalid(
                    "Conversation assets require kind image, asset:<UUID> and refresh:false.",
                ));
            }
        } else if !valid_illustration_source(source) {
            return Err(Error::Invalid(
                "Use a public HTTPS URL without credentials or fragment, or a safe relative workspace file.",
            ));
        }
        if kind == IllustrationSourceKind::Stream
            && (!source.starts_with("https://")
                || sources
                    .iter()
                    .any(|s| s.kind == IllustrationSourceKind::Stream))
        {
            return Err(Error::Invalid(
                "Declare at most one stream, at a fixed public HTTPS URL.",
            ));
        }
        if kind == IllustrationSourceKind::Script
            && !source.starts_with("https://")
            && !source.ends_with(".js")
        {
            return Err(Error::Invalid("Workspace scripts must be .js files."));
        }
        let sha256 = match fields.get("sha256") {
            None | Some(serde_json::Value::Null) => None,
            Some(serde_json::Value::String(pin))
                if kind == IllustrationSourceKind::Script && valid_session_file_revision(pin) =>
            {
                Some(pin.clone())
            }
            _ => {
                return Err(Error::Invalid(
                    "Only scripts may specify a sha256 pin of 64 lowercase hex digits.",
                ));
            }
        };
        let can_poll = matches!(
            kind,
            IllustrationSourceKind::Text | IllustrationSourceKind::Image
        );
        let refresh = match fields.get("refresh") {
            // Older manifests polled all text and images, but never libraries.
            None | Some(serde_json::Value::Null) => can_poll,
            Some(serde_json::Value::Bool(true)) if !can_poll => {
                return Err(Error::Invalid("Only text and image sources can refresh."));
            }
            Some(serde_json::Value::Bool(value)) => *value,
            _ => return Err(Error::Invalid("Source refresh must be a boolean.")),
        };
        sources.push(IllustrationSource {
            name: name.into(),
            kind,
            source: source.into(),
            sha256,
            refresh,
        });
    }
    Ok(sources)
}

fn valid_illustration_source(source: &str) -> bool {
    if source.len() > 2048 {
        return false;
    }
    if let Some(rest) = source.strip_prefix("https://") {
        // public_url strips fragments and the URL parser normalizes empty userinfo,
        // extra slashes and backslashes. Require an unambiguous original spelling.
        let authority = rest.split(['/', '?', '#']).next().unwrap_or_default();
        return !authority.is_empty()
            && !authority.contains('@')
            && !source.contains(['#', '\\'])
            && crate::content_fetch::public_url(source).is_ok();
    }
    source.split('/').all(|part| {
        if part.is_empty()
            || part.len() > 255
            || part.starts_with('.')
            || part.ends_with('.')
            || !part
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.'))
        {
            return false;
        }
        // Windows treats these as device names even with an extension.
        let stem = part
            .split('.')
            .next()
            .unwrap_or_default()
            .to_ascii_uppercase();
        !matches!(stem.as_str(), "AUX" | "CON" | "PRN" | "NUL")
            && !matches!(
                stem.as_bytes(),
                [b'C', b'O', b'M', b'1'..=b'9'] | [b'L', b'P', b'T', b'1'..=b'9']
            )
    })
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
        Self::from_history(&record.messages, &record.resources)
    }
    pub(super) fn from_history(messages: &[Message], resources: &[ResourceRef]) -> Result<Self> {
        let mut current = Self::default();
        let mut writes = HashMap::new();
        let files: HashMap<_, _> = resources
            .iter()
            .filter(|r| r.kind == ResourceKind::File && !r.call_id.is_empty())
            .map(|r| (r.id.as_str(), r.call_id.as_str()))
            .collect();
        for message in messages {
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

    fn source_call(tool: &str, path: &str, sources: Value) -> ToolCall {
        ToolCall {
            name: tool.into(),
            id: "show".into(),
            arguments: json!({"path":path,"sources":sources})
                .as_object()
                .unwrap()
                .clone(),
        }
    }

    #[test]
    fn live_sources_are_typed_fixed_and_exclusive_to_html_publications() {
        let chart = json!({"name":"Plot_2-dark","kind":"image","source":"https://example.org/a.png?size=2"});
        let data = json!({"name":"prices","kind":"text","source":"data/market.v2.json"});
        let items = json!([chart, data]);
        let parse = |v| illustration_sources(&source_call("show_file", "plot.html", v));
        assert_eq!(
            parse(items.clone()).unwrap(),
            [
                IllustrationSource {
                    name: "Plot_2-dark".into(),
                    kind: IllustrationSourceKind::Image,
                    source: "https://example.org/a.png?size=2".into(),
                    sha256: None,
                    refresh: true,
                },
                IllustrationSource {
                    name: "prices".into(),
                    kind: IllustrationSourceKind::Text,
                    source: "data/market.v2.json".into(),
                    sha256: None,
                    refresh: true,
                },
            ]
        );
        assert!(parse(Value::Null).unwrap().is_empty());
        assert!(parse(json!([])).unwrap().is_empty());
        for (tool, path) in [
            ("show_html", "plot.html"),
            ("create_illustration", "plot.html"),
            ("inspect_file", "plot.html"),
            ("show_file", "plot.svg"),
            ("show_file", "asset:abc"),
            ("show_file", "../plot.html"),
        ] {
            assert!(illustration_sources(&source_call(tool, path, items.clone())).is_err());
        }
        let numbered: Vec<_> = (0..13)
            .map(|i| json!({"name":format!("data{i}"),"kind":"text","source":"data.txt"}))
            .collect();
        assert_eq!(parse(json!(&numbered[..12])).unwrap().len(), 12);
        for malformed in [
            json!(numbered),
            json!([data, data]),
            chart.clone(),
            json!([null]),
            json!([["name", "text", "a.txt"]]),
            json!([{"name":"x","kind":"text"}]),
            json!([{"name":"x","kind":"text","source":"a.txt","url":"b.txt"}]),
        ] {
            assert!(parse(malformed.clone()).is_err(), "{malformed}");
        }
        for (key, bad) in [
            ("name", json!("")),
            ("name", json!("2x")),
            ("name", json!("x.y")),
            ("name", json!("café")),
            ("name", json!("x".repeat(33))),
            ("kind", json!("Text")),
            ("source", Value::Null),
        ] {
            let mut item = data.clone();
            item[key] = bad;
            assert!(parse(json!([item])).is_err(), "{item}");
        }
    }

    #[test]
    fn assets_are_static_images_only() {
        let asset = format!("asset:{}", new_id());
        let parse = |kind: &str, location: &str, refresh: bool| {
            illustration_sources(&source_call(
                "show_file",
                "plot.html",
                json!([{
                    "name":"photo", "kind":kind, "source":location, "refresh":refresh
                }]),
            ))
        };
        assert!(parse("image", &asset, false).is_ok());
        assert!(parse("image", &asset, true).is_err());
        assert!(parse("text", &asset, false).is_err());
        assert!(parse("image", "asset:../photo.png", false).is_err());
    }

    #[test]
    fn source_refresh_accepts_booleans_and_preserves_legacy_cadence() {
        let cadence = |item: &Value| {
            illustration_sources(&source_call("show_file", "plot.html", json!([item])))
                .map(|sources| sources[0].refresh)
        };
        for kind in ["text", "image", "script", "stream"] {
            let can_poll = matches!(kind, "text" | "image");
            let mut item =
                json!({"name":"input", "kind":kind, "source":"https://example.org/input"});
            assert_eq!(cadence(&item).unwrap(), can_poll);
            item["refresh"] = Value::Null;
            assert_eq!(cadence(&item).unwrap(), can_poll);
            item["refresh"] = json!(false);
            assert!(!cadence(&item).unwrap());
            item["refresh"] = json!(true);
            assert_eq!(cadence(&item).ok(), can_poll.then_some(true));
            for invalid in [json!("false"), json!(1)] {
                item["refresh"] = invalid;
                assert!(cadence(&item).is_err());
            }
        }
    }

    #[test]
    fn script_locations_and_pins_are_validated_without_reading_sources() {
        let parse =
            |entry| illustration_sources(&source_call("show_file", "plot.html", json!([entry])));
        let mut item = json!({"name":"chart","kind":"script","source":"vendor/chart.v2.js"});
        assert_eq!(parse(item.clone()).unwrap()[0].sha256, None);
        for path in [
            "vendor/chart.mjs",
            "vendor/chart.js.txt",
            "../chart.js",
            "https://user@example.com/lib",
            "https://example.com/lib#fragment",
        ] {
            item["source"] = json!(path);
            assert!(parse(item.clone()).is_err(), "{path}");
        }
        item["source"] = json!("https://example.org/bundle?v=2");
        let pin = "ab12".repeat(16);
        item["sha256"] = json!(pin);
        assert_eq!(parse(item.clone()).unwrap()[0].sha256.as_ref(), Some(&pin));
        for invalid in [
            json!(false),
            json!(123),
            json!(""),
            json!("f".repeat(63)),
            json!("f".repeat(65)),
            json!("A".repeat(64)),
            json!("g".repeat(64)),
        ] {
            item["sha256"] = invalid;
            assert!(parse(item.clone()).is_err(), "{item}");
        }
        for kind in ["script", "image", "text", "stream"] {
            item["kind"] = json!(kind);
            item["sha256"] = Value::Null; // Strict providers fill every optional field.
            assert_eq!(parse(item.clone()).unwrap()[0].sha256, None);
            item["sha256"] = json!(pin);
            assert_eq!(parse(item.clone()).is_ok(), kind == "script");
        }
    }

    #[test]
    fn stream_requires_one_fixed_public_endpoint() {
        let parse = |v| illustration_sources(&source_call("show_file", "plot.html", v));
        let mut item = json!({"name":"feed","kind":"stream","source":"https://example.org/events"});
        let mut second = item.clone();
        second["name"] = json!("other");
        assert!(parse(json!([item, second])).is_err());
        for path in [
            "events.txt",
            "http://example.org/",
            "https://example.org/#a",
            "https://user@example.org/",
            "https://127.0.0.1/",
        ] {
            item["source"] = json!(path);
            assert!(parse(json!([item])).is_err(), "{path}");
        }
    }

    #[test]
    fn live_source_locations_are_public_https_or_unambiguous_relative_files() {
        let url = "https://example.org/";
        let longest = format!("{url}{}", "a".repeat(2048 - url.len()));
        assert!(valid_illustration_source(&longest));
        assert!(valid_illustration_source("data/plot_2-a.png"));
        for bad in [
            "",
            "/etc/passwd",
            "../a",
            "dir/../a",
            "foo/./a",
            ".env",
            "dir/.git/config",
            "foo//a",
            "a/",
            "C:/a",
            "a\\b",
            "a\nb",
            "a\0b",
            "a b",
            "a#b",
            "a?b",
            "%2e%2e/a",
            "CON",
            "dir/lPt1.csv",
            "folder./a",
            "a.svg.",
            &"a".repeat(256),
            "file:///a",
            "http://example.org/a",
            "data:text/plain,x",
            "//example.org/a",
            "https:example.org",
            "https:////example.org",
            "https://example.org\\a",
            "https://user@example.org",
            "https://@example.org",
            "https://example.org/#",
            "https://example.org:8443",
            "https://127.0.0.1",
            "https://[::1]/a",
            "https://intranet.local/a",
            &format!("{}é", &longest[..2047]), // 2048 characters, 2049 UTF-8 bytes
        ] {
            assert!(!valid_illustration_source(bad), "accepted {bad:?}");
        }
    }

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
                // Publishing only records the manifest; even an absent script is valid here.
                json!({"path":first.name,"revision":revision,"title":"Plot","summary":"Updated", "sources":[
                    {"name":"series","kind":"text","source":"future.json","refresh":true},
                    {"name":"chart","kind":"script","source":"missing.js","refresh":false}
                ]})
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
