use super::{ILLUSTRATION_TOOL_NAME, SessionSettings, valid_id};
use crate::{Error, Result};
use serde::{Deserialize, Serialize};
use std::collections::HashSet;

/// Immutable provenance of a delegated session, including its owning tool call.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SessionParent {
    pub session_id: String,
    pub operation_id: String,
    pub tool_call_id: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SessionMetadata {
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub temporary: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent: Option<SessionParent>,
    /// Empty means every available tool is enabled. Retain names across tool availability changes.
    #[serde(default)]
    pub disabled_tools: Vec<String>,
    pub title: Option<String>,
    pub manually_named: bool,
    pub activity_at: u64,
}
impl SessionMetadata {
    pub fn validate(&self) -> Result<()> {
        validate_disabled_tools(&self.disabled_tools)?;
        if self.parent.as_ref().is_some_and(|parent| {
            !valid_id(&parent.session_id)
                || !valid_id(&parent.operation_id)
                || parent.tool_call_id.trim().is_empty()
                || parent.tool_call_id.len() > 512
                || parent.tool_call_id.chars().any(char::is_control)
        }) {
            return Err(Error::Invalid("Invalid parent session."));
        }
        if self.title.as_ref().is_some_and(|s| {
            s.trim().is_empty() || s.len() > 512 || s.chars().any(char::is_control)
        }) {
            return Err(Error::Invalid(
                "Session title must be a nonempty single line of at most 512 bytes.",
            ));
        }
        Ok(())
    }
    pub fn tool_enabled(&self, name: &str) -> bool {
        let permission = permission_name(name);
        !self
            .disabled_tools
            .iter()
            .any(|deny| permission_name(deny) == permission)
    }
    pub fn activity() -> u64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis()
            .min(u64::MAX as u128) as u64
    }
}

// Two executor names, one selectable permission. This same lookup guards both
// the schemas sent to providers and preparation of unsolicited tool calls.
fn permission_name(name: &str) -> &str {
    match name {
        "inspect_file" => "show_file",
        _ => name,
    }
}

fn has_permission(contains: &impl Fn(&str) -> bool, name: &str) -> bool {
    match permission_name(name) {
        "show_file" => contains("show_file") || contains("inspect_file"),
        name => contains(name),
    }
}

// The previous migration already retired HTML opt-outs to these file permissions.
// A retired write additionally denies create_illustration; neither current name aliases the other.
const HTML_TO_FILE: [(&str, &str); 4] = [
    ("write_html", "edit_file"),
    ("read_html", "read_file"),
    ("inspect_html", "show_file"),
    ("show_html", "show_file"),
];

/// Resolve each retirement against registered names, not transient runtime availability.
#[derive(Default, Clone, Copy)]
pub(crate) struct VisualPolicyMigration {
    show_visual: bool,
    retired_html: [bool; HTML_TO_FILE.len()],
}

impl VisualPolicyMigration {
    pub fn for_catalog(contains: impl Fn(&str) -> bool) -> Self {
        let has_successor = |old: &str, file: &str| {
            has_permission(&contains, file)
                || (old == "write_html" && contains(ILLUSTRATION_TOOL_NAME))
        };
        Self {
            show_visual: !contains("show_visual")
                && HTML_TO_FILE
                    .iter()
                    .any(|(old, new)| contains(old) || has_successor(old, new)),
            // A registered legacy executor still has its own schema and selection.
            retired_html: HTML_TO_FILE.map(|(old, new)| !contains(old) && has_successor(old, new)),
        }
    }

    pub fn for_tools(tools: &[std::sync::Arc<dyn super::Tool>]) -> Self {
        let names: std::collections::HashSet<_> =
            tools.iter().map(|t| t.definition().name).collect();
        Self::for_catalog(|name| names.contains(name))
    }

    fn file_successor(self, name: &str) -> Option<&'static str> {
        HTML_TO_FILE
            .into_iter()
            .zip(self.retired_html)
            .find_map(|((old, new), retired)| (retired && name == old).then_some(new))
    }

    fn retires(self, name: &str) -> bool {
        (self.show_visual && name == "show_visual") || self.file_successor(name).is_some()
    }

    pub fn apply_explicit(names: &mut Vec<String>, contains: impl Fn(&str) -> bool) -> Result<()> {
        let migration = Self::for_catalog(&contains);
        // Validate the client's names, not the extra denies introduced by migration.
        if names
            .iter()
            .any(|name| !has_permission(&contains, name) && !migration.retires(name))
        {
            return Err(Error::Invalid("Unknown disabled tool."));
        }
        migration.apply(names)?;
        Ok(())
    }

    pub fn needed(self, names: &[String]) -> bool {
        names
            .iter()
            .any(|name| self.retires(name) || permission_name(name) != name)
    }

    pub fn apply(self, names: &mut Vec<String>) -> Result<bool> {
        if !self.needed(names) {
            return Ok(false);
        }
        // Reject invalid input before collapsing any overlap with the successors.
        validate_disabled_tools(names)?;
        let visual = self.show_visual && names.iter().any(|name| name == "show_visual");
        if visual {
            // Preserve the whole family's opt-out, including currently absent tools.
            names.retain(|name| name != "show_visual");
            names.extend(HTML_TO_FILE.map(|(old, _)| old.to_owned()));
        }
        if visual || (self.retires("write_html") && names.iter().any(|name| name == "write_html")) {
            // Only a recognizable legacy opt-out fans out. Already-canonical edit_file
            // is indistinguishable from an intentional modern edit-only selection.
            names.push(ILLUSTRATION_TOOL_NAME.to_owned());
        }
        for name in names.iter_mut() {
            let canonical = self
                .file_successor(name)
                .unwrap_or_else(|| permission_name(name));
            if canonical != name {
                *name = canonical.to_owned();
            }
        }
        names.sort_unstable();
        names.dedup();
        Ok(true)
    }
}

fn validate_disabled_tools(disabled_tools: &[String]) -> Result<()> {
    let mut names = HashSet::new();
    const LIMIT: usize = 256;
    const EXPANDED_LIMIT: usize = LIMIT - 1 + HTML_TO_FILE.len();
    // A previous migration could retain four HTML names and three file permissions.
    const LEGACY_MAX: usize = LIMIT - 2 + HTML_TO_FILE.len() + 3;
    if disabled_tools.len() > LEGACY_MAX + 1
        || disabled_tools.iter().any(|name| {
            name.is_empty()
                || name.len() > 128
                || name.chars().any(|c| c.is_control() || c.is_whitespace())
                || !names.insert(name.as_str())
        })
    {
        return Err(Error::Invalid("Invalid disabled tools."));
    }
    // Count only: authoring can occupy the old write slot, alone or with edits.
    // In particular, re-enabling either writer after a full legacy expansion
    // must not force users to drop an unrelated deny to get back under the cap.
    if names.remove(ILLUSTRATION_TOOL_NAME) && !names.contains("write_html") {
        names.insert("edit_file");
    }
    if names.len() <= LIMIT {
        return Ok(());
    }
    let has = |name: &str| names.contains(name);
    // One slot could have held show_visual before expansion. Require its whole
    // family in some spelling; a shared preview permission covers both HTML denies.
    let full_family = HTML_TO_FILE
        .iter()
        .all(|(old, new)| has(old) || has_permission(&has, new));
    let other_names = names
        .iter()
        .filter(|name| {
            !HTML_TO_FILE
                .iter()
                .any(|(old, new)| *name == old || permission_name(name) == *new)
        })
        .count();
    // Switching catalogs with a separately denied custom show_visual can retain
    // generic names AND reintroduce HTML names. That case used two legacy slots.
    let fits = if names.len() <= EXPANDED_LIMIT {
        other_names < LIMIT
    } else {
        names.len() <= LEGACY_MAX && !has("show_visual") && other_names <= LIMIT - 2
    };
    if !full_family || !fits {
        return Err(Error::Invalid("Invalid disabled tools."));
    }
    Ok(())
}

pub(crate) const LIBRARY_LIMIT: usize = 1024 * 1024;

/// Library organization only. Descendants follow their root without separate membership.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SessionFolder {
    pub id: String,
    pub name: String,
    pub sessions: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct LibraryConfiguration {
    #[serde(default = "enabled")]
    pub automatic_titles: bool,
    pub default_model: Option<String>,
    /// Defaults for new top-level sessions only; retain unavailable tool names.
    #[serde(default = "default_disabled_tools")]
    pub default_disabled_tools: Vec<String>,
    pub settings: SessionSettings,
    pub order: Vec<String>,
    /// Both folder order and the order of roots within each folder are explicit.
    #[serde(default)]
    pub folders: Vec<SessionFolder>,
}
fn enabled() -> bool {
    true
}
fn default_disabled_tools() -> Vec<String> {
    vec!["shell".into()]
}
impl Default for LibraryConfiguration {
    fn default() -> Self {
        Self {
            automatic_titles: true,
            default_model: None,
            default_disabled_tools: default_disabled_tools(),
            settings: SessionSettings::default(),
            order: vec![],
            folders: vec![],
        }
    }
}
impl LibraryConfiguration {
    pub(crate) fn folder_members(&self) -> impl Iterator<Item = &String> {
        self.folders.iter().flat_map(|folder| &folder.sessions)
    }

    pub fn validate(&self) -> Result<()> {
        self.settings.validate()?;
        validate_disabled_tools(&self.default_disabled_tools)?;
        if self
            .default_model
            .as_ref()
            .is_some_and(|s| !valid_model_id(s))
            || self.order.len() > 10_000
            || self.folders.len() > 10_000
        {
            return Err(Error::Invalid("Invalid library configuration."));
        }
        let mut ids = HashSet::new();
        if self.order.iter().any(|id| !valid_id(id) || !ids.insert(id)) {
            return Err(Error::Invalid("Invalid conversation ordering."));
        }
        let mut folders = HashSet::new();
        for folder in &self.folders {
            if !valid_id(&folder.id)
                || !folders.insert(folder.id.to_ascii_lowercase())
                || folder.name.trim().is_empty()
                || folder.name.len() > 512
                || folder.name.chars().any(char::is_control)
            {
                return Err(Error::Invalid("Invalid session folder."));
            }
        }
        let mut members = HashSet::new();
        for id in self.folder_members() {
            if !valid_id(id) || !members.insert(id.to_ascii_lowercase()) || members.len() > 10_000 {
                return Err(Error::Invalid("Invalid session folder membership."));
            }
        }
        // Never accept a combination of settings, order and folders that cannot reopen.
        if serde_json::to_vec(self).map_err(|_| Error::Internal)?.len() > LIBRARY_LIMIT {
            return Err(Error::Invalid("Library configuration is too large."));
        }
        Ok(())
    }
}
pub fn valid_model_id(model: &str) -> bool {
    !model.trim().is_empty()
        && model.encode_utf16().count() <= 128
        && !model.chars().any(char::is_control)
}
