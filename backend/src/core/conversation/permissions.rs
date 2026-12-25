//! Selection is stored by executor name for compatibility. Decisions apply to
//! the requested capabilities, never to unrelated or previously disabled tools.
use super::*;

const READ: &[&str] = &["list_files", "read_file", "search_text", "inspect_media"];
const WEB: &[&str] = &["web_search", "fetch_content"];
const LEGACY_MANUAL: &[&str] = &["edit_file", "shell", "take_screenshot", "generate_image"];

fn group(name: &str) -> &str {
    match permission_name(name) {
        n if READ.contains(&n) => "read_file",
        n if WEB.contains(&n) => "fetch_content",
        n => n,
    }
}

fn label(name: &str) -> &str {
    match group(name) {
        "read_file" => "Read files",
        "fetch_content" => "Browse the web",
        "edit_file" => "Edit files",
        "show_file" => "Live previews",
        "generate_image" => "Generate images",
        "take_screenshot" => "Screen recording",
        "shell" => "Terminal",
        _ => name,
    }
}

impl SessionMetadata {
    pub(super) fn same_tool_selection(&self, other: &Self) -> bool {
        self.disabled_tools == other.disabled_tools && self.ask_tools == other.ask_tools
    }

    pub(super) fn unrestricted_shell(&self) -> bool {
        self.tool_enabled("shell") && !self.asks("shell")
    }

    pub(crate) fn asks(&self, name: &str) -> bool {
        self.ask_tools
            .as_ref()
            .is_some_and(|tools| tools.iter().any(|t| permission_name(t) == name))
    }

    pub(super) fn remember(&mut self, requested: &[String], approved: bool) {
        let asks = self
            .ask_tools
            .get_or_insert_with(|| LEGACY_MANUAL.iter().map(|s| s.to_string()).collect());
        let mut selected = requested.to_vec();
        // Group only other Ask entries, preserving mixed legacy selections.
        for name in asks.iter() {
            if requested.iter().any(|n| group(n) == group(name)) {
                selected.push(permission_name(name).to_owned());
            }
        }
        asks.retain(|n| !selected.iter().any(|s| s == permission_name(n)));
        if approved {
            let grants = self.remembered_grants.get_or_insert_default();
            grants.extend(selected);
            grants.sort_unstable();
            grants.dedup();
        } else {
            self.disabled_tools.extend(selected);
            self.disabled_tools.sort_unstable();
            self.disabled_tools.dedup();
            self.prune_grants();
        }
    }

    pub(crate) fn prune_grants(&mut self) {
        let Some(mut grants) = self.remembered_grants.take() else {
            return;
        };
        grants.retain(|name| self.tool_enabled(name) && !self.asks(name));
        self.remembered_grants = Some(grants);
    }

    pub(super) fn expire_workspace_approvals(&mut self) {
        let grants = self.remembered_grants.get_or_insert_default();
        if grants.is_empty() {
            return;
        }
        let asks = self.ask_tools.get_or_insert_with(Vec::new);
        asks.append(grants);
        asks.sort_unstable();
        asks.dedup();
    }
}

#[derive(Default)]
pub(super) struct Access {
    pub requested: Vec<String>,
    pub before_prepare: bool,
}

impl Access {
    pub fn for_call(metadata: &SessionMetadata, call: &ToolCall) -> Option<Self> {
        let mut access = Self::default();
        let mut require = |name: &str| {
            if !metadata.tool_enabled(name) {
                return None;
            }
            if metadata.asks(name) && !access.requested.iter().any(|n| n == name) {
                access.requested.push(name.to_owned());
            }
            Some(())
        };
        let name = permission_name(&call.name);
        if name == "annotate_screen" {
            return Some(access);
        }
        let source = |path: &str| {
            if path.contains("://") {
                "fetch_content"
            } else {
                "read_file"
            }
        };
        let args = &call.arguments;
        match name {
            "inspect_media"
                if args
                    .get("path")
                    .and_then(|v| v.as_str())
                    .is_some_and(|p| p.contains("://")) =>
            {
                require("fetch_content")?
            }
            "show_file" => {
                require(name)?;
                if let Some(path) = args.get("path").and_then(|v| v.as_str()) {
                    require(source(path))?;
                }
            }
            "generate_image" => {
                require(name)?;
                if let Some(images) = args.get("input_images").and_then(|v| v.as_array()) {
                    for path in images.iter().filter_map(|v| v.as_str()) {
                        require(source(path))?;
                    }
                }
            }
            "edit_file" => {
                require(name)?;
                require("read_file")?;
            }
            _ => require(name)?,
        }
        // Preparing edits and local image references can itself read private
        // bytes. In that case review the arguments before opening any file.
        access.before_prepare = access.requested.iter().any(|n| READ.contains(&n.as_str()));
        Some(access)
    }

    // A previous prompt cannot authorize a different, newly required capability.
    pub fn covers(&self, metadata: &SessionMetadata, call: &ToolCall) -> bool {
        Self::for_call(metadata, call)
            .is_some_and(|current| current.requested.iter().all(|n| self.requested.contains(n)))
    }

    pub fn description(&self, call: &ToolCall, prepared: Option<&str>) -> String {
        let names = self
            .requested
            .iter()
            .map(|n| label(n))
            .collect::<Vec<_>>()
            .join(", ");
        let action = prepared.map(str::to_owned).unwrap_or_else(|| {
            format!(
                "{} {}",
                call.name,
                serde_json::Value::Object(call.arguments.clone())
            )
        });
        let warning = match call.name.as_str() {
            "show_file" => "\nScripts may read the preview folder and contact external servers.",
            "generate_image" if prepared.is_none() => {
                "\nSends reference images to the image provider and uses its quota."
            }
            _ => "",
        };
        format!("{names}{warning}\n\n{action}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn secondary_permissions_follow_the_actual_source_before_preparation() {
        let mut policy = SessionMetadata {
            ask_tools: Some(vec![
                "generate_image".into(),
                "read_file".into(),
                "fetch_content".into(),
            ]),
            ..Default::default()
        };
        let call = |name: &str, args: serde_json::Value| ToolCall {
            id: "test".into(),
            name: name.into(),
            arguments: args.as_object().unwrap().clone(),
        };
        let edit = call(
            "generate_image",
            json!({"input_images":["local.png", "https://example.org/ref.png", "local.png"]}),
        );
        let access = Access::for_call(&policy, &edit).unwrap();
        assert_eq!(
            access.requested,
            ["generate_image", "read_file", "fetch_content"]
        );
        assert!(access.before_prepare);
        policy.disabled_tools.push("fetch_content".into());
        assert!(Access::for_call(&policy, &edit).is_none());
        for name in ["inspect_media", "show_file"] {
            assert!(
                Access::for_call(&policy, &call(name, json!({"path":"https://example.org"})))
                    .is_none()
            );
            assert!(Access::for_call(&policy, &call(name, json!({"path":"local.png"}))).is_some());
        }
    }
}
