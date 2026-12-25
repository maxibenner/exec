use super::{SessionSettings, valid_id};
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
    /// None preserves legacy autoApprove; an explicit empty list asks for no tools.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub ask_tools: Option<Vec<String>>,
    /// Allow-for-session decisions, distinct from deliberately configured Allow.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remembered_grants: Option<Vec<String>>,
    pub title: Option<String>,
    pub manually_named: bool,
    pub activity_at: u64,
}
impl SessionMetadata {
    pub fn validate(&self) -> Result<()> {
        validate_tool_names(&self.disabled_tools)?;
        if let Some(names) = &self.remembered_grants {
            validate_tool_names(names)?;
        }
        if let Some(names) = &self.ask_tools {
            validate_tool_names(names)?;
        }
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
    /// Only explicit selections must match the current catalog. Inherited and
    /// persisted lists retain permissions for temporarily unavailable tools.
    pub(crate) fn apply_tool_selection(
        &mut self,
        mut disabled_tools: Option<Vec<String>>,
        mut ask_tools: Option<Vec<String>>,
        contains: impl Fn(&str) -> bool,
    ) -> Result<()> {
        for names in disabled_tools.iter_mut().chain(ask_tools.iter_mut()) {
            normalize_permissions(names, &contains)?;
        }
        if let Some(names) = disabled_tools {
            self.disabled_tools = names;
        }
        if let Some(names) = ask_tools {
            self.ask_tools = Some(names);
        }
        self.prune_grants();
        Ok(())
    }
    pub fn tool_enabled(&self, name: &str) -> bool {
        if name == "annotate_screen" {
            return true;
        }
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

// Legacy inspection and publication share a permission. This lookup guards both
// the schemas sent to providers and preparation of unsolicited tool calls.
pub(crate) fn permission_name(name: &str) -> &str {
    match name {
        "inspect_file" => "show_file",
        _ => name,
    }
}

fn has_permission(contains: &impl Fn(&str) -> bool, name: &str) -> bool {
    match permission_name(name) {
        "show_file" => contains("show_file") || contains("inspect_file"),
        // These executors are optional in a persistent service. The same client
        // policy must round-trip on hosts without workspace or provider support.
        "shell" | "web_search" | "generate_image" => true,
        name => contains(name),
    }
}

fn normalize_permissions(names: &mut Vec<String>, contains: impl Fn(&str) -> bool) -> Result<()> {
    validate_tool_names(names)?;
    if names.iter().any(|name| !has_permission(&contains, name)) {
        return Err(Error::Invalid("Unknown tool permission."));
    }
    canonicalize_permissions(names);
    names.sort_unstable();
    Ok(())
}
// Exact duplicates are invalid, but the two preview names are aliases.
// Preserve library order when collapsing them.
fn canonicalize_permissions(names: &mut Vec<String>) {
    let mut preview = false;
    names.retain_mut(|name| {
        if permission_name(name) != "show_file" {
            return true;
        }
        if preview {
            return false;
        }
        preview = true;
        *name = "show_file".into();
        true
    });
}
fn validate_tool_names(names: &[String]) -> Result<()> {
    let mut seen = HashSet::new();
    if names.len() > 256
        || names.iter().any(|name| {
            name.is_empty()
                || name.len() > 128
                || name.chars().any(|c| c.is_control() || c.is_whitespace())
                || !seen.insert(name)
        })
    {
        return Err(Error::Invalid("Invalid tool permissions."));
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
    /// Missing from older libraries: continue using their autoApprove setting.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_ask_tools: Option<Vec<String>>,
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
            default_ask_tools: Some(vec![
                "edit_file".into(),
                "show_file".into(),
                "generate_image".into(),
                "take_screenshot".into(),
            ]),
            settings: SessionSettings::default(),
            order: vec![],
            folders: vec![],
        }
    }
}
impl LibraryConfiguration {
    pub(crate) fn normalize_tool_defaults(&mut self) {
        canonicalize_permissions(&mut self.default_disabled_tools);
        if let Some(names) = &mut self.default_ask_tools {
            canonicalize_permissions(names);
        }
    }

    pub(crate) fn folder_members(&self) -> impl Iterator<Item = &String> {
        self.folders.iter().flat_map(|folder| &folder.sessions)
    }

    pub fn validate(&self) -> Result<()> {
        self.settings.validate()?;
        validate_tool_names(&self.default_disabled_tools)?;
        if let Some(names) = &self.default_ask_tools {
            validate_tool_names(names)?;
        }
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
