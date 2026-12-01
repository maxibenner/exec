use super::*;
use crate::check_cancel;
use tokio_util::sync::CancellationToken;

// Leave room for client re-encoding under CodingTools.decode's 32 KiB limit.
const MAX_ARGUMENT_BYTES: usize = 24 * 1024;
const MAX_TITLE_BYTES: usize = 160;
const MAX_SUMMARY_BYTES: usize = 2048;
const MIN_HEIGHT: u64 = 180;
const MAX_HEIGHT: u64 = 520;
const FIELDS: &[&str] = &[
    "title",
    "summary",
    "html",
    "css",
    "javascript",
    "preferred_height",
];

struct Visual;
struct PreparedVisual {
    summary: String,
    cancel: CancellationToken,
}

pub fn create_visual_tool() -> Arc<dyn Tool> {
    Arc::new(Visual)
}

#[async_trait]
impl Tool for Visual {
    fn definition(&self) -> ToolDefinition {
        ToolDefinition {
            name: "show_visual".into(),
            description: concat!(
                "Show a self-contained, local-only inline visual using data already available in the conversation. ",
                "Use semantic HTML and system theme colors via --exec-accent, --exec-label, --exec-secondary-label, ",
                "--exec-separator and --exec-series-1, --exec-series-2, --exec-series-3, --exec-series-4. ",
                "Do not access files, the network, or app assets. Use no libraries or CDNs and make no automatic requests. ",
                "JavaScript is only for local drawing or interaction; the backend does not execute it. ",
                "Keep the encoded JSON arguments within 24 KiB."
            ).into(),
            parameters: schema(serde_json::json!({
                "title": {"type":"string", "minLength":1, "maxLength":MAX_TITLE_BYTES, "description":"Short single-line title (at most 160 UTF-8 bytes)."},
                "summary": {"type":"string", "minLength":1, "maxLength":MAX_SUMMARY_BYTES, "description":"Plain-text fallback conveying the takeaway without the visual (at most 2048 UTF-8 bytes)."},
                "html": {"type":"string", "minLength":1, "maxLength":MAX_ARGUMENT_BYTES, "description":"Semantic HTML fragment, not a document. Inline SVG or canvas is supported."},
                "css": {"type":"string", "maxLength":MAX_ARGUMENT_BYTES, "description":"Local CSS rules, or an empty string."},
                "javascript": {"type":"string", "maxLength":MAX_ARGUMENT_BYTES, "description":"Local vanilla JavaScript, or an empty string."},
                "preferred_height": {"type":"integer", "minimum":MIN_HEIGHT, "maximum":MAX_HEIGHT, "description":"Preferred display height in points."}
            }), FIELDS),
        }
    }

    async fn prepare(
        &self,
        args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        Ok(Box::new(PreparedVisual {
            summary: validated_summary(&args)?,
            cancel: context.cancel,
        }))
    }
}

fn validated_summary(args: &Arguments) -> Result<String> {
    fields(args, FIELDS)?;
    integer(args, "preferred_height", MIN_HEIGHT, MAX_HEIGHT, None)?;
    let title = string(args, "title", MAX_TITLE_BYTES)?;
    if title.trim().is_empty()
        || title
            .chars()
            .any(|c| c.is_control() || matches!(c, '\u{2028}' | '\u{2029}'))
    {
        return Err(failure("title must be nonempty and single-line."));
    }
    let summary = string(args, "summary", MAX_SUMMARY_BYTES)?;
    if summary.trim().is_empty() {
        return Err(failure("summary must be nonempty text."));
    }
    if string(args, "html", MAX_ARGUMENT_BYTES)?.trim().is_empty() {
        return Err(failure("html must be a nonempty fragment."));
    }
    string(args, "css", MAX_ARGUMENT_BYTES)?;
    string(args, "javascript", MAX_ARGUMENT_BYTES)?;
    // Check the whole object (including JSON escapes), after bounding its individual fields.
    if serde_json::to_vec(args)?.len() > MAX_ARGUMENT_BYTES {
        return Err(failure("Encoded visual arguments must fit in 24 KiB."));
    }
    Ok(summary)
}

#[async_trait]
impl PreparedTool for PreparedVisual {
    fn approval(&self) -> Option<&str> {
        None
    }
    async fn execute(self: Box<Self>) -> Result<String> {
        check_cancel(&self.cancel)?;
        Ok(self.summary)
    }
    async fn execute_output(self: Box<Self>) -> Result<ToolOutput> {
        Ok(ToolOutput {
            text: self.execute().await?,
            details: Some(ToolDetails::Visual { version: 1 }),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn args() -> Arguments {
        json!({"title":"Sales", "summary":"Sales doubled.", "html":"<svg></svg>", "css":"", "javascript":"", "preferred_height":180})
            .as_object().unwrap().clone()
    }

    #[test]
    fn schema_requires_exactly_the_v1_fields() {
        let schema = Visual.definition().parameters;
        let required = [
            "title",
            "summary",
            "html",
            "css",
            "javascript",
            "preferred_height",
        ];
        assert_eq!(schema["type"], "object");
        assert_eq!(schema["additionalProperties"], false);
        assert_eq!(schema["required"], json!(required));
        let properties = schema["properties"].as_object().unwrap();
        assert_eq!(properties.len(), required.len());
        for name in &required[..5] {
            assert_eq!(properties[*name]["type"], "string");
        }
        let height = &properties["preferred_height"];
        assert_eq!(height["type"], "integer");
        assert_eq!(height["minimum"], 180);
        assert_eq!(height["maximum"], 520);
    }

    #[test]
    fn rejects_invalid_arguments_without_truncating_source() {
        let valid = args();
        assert_eq!(validated_summary(&valid).unwrap(), "Sales doubled.");
        for key in valid.keys() {
            let mut input = valid.clone();
            input.remove(key);
            assert!(validated_summary(&input).is_err(), "accepted missing {key}");
        }
        for (key, value) in [
            ("version", json!(1)),
            ("title", json!(" ")),
            ("title", json!("a\nb")),
            ("title", json!("é".repeat(81))),
            ("summary", json!("\n\t")),
            ("summary", json!("x".repeat(MAX_SUMMARY_BYTES + 1))),
            ("html", json!(" ")),
            ("css", json!(null)),
            ("javascript", json!("nul\0byte")),
            ("preferred_height", json!(179)),
            ("preferred_height", json!(521)),
            ("preferred_height", json!(240.5)),
            ("preferred_height", json!("240")),
        ] {
            let mut input = valid.clone();
            input.insert(key.into(), value);
            assert!(validated_summary(&input).is_err(), "accepted invalid {key}");
        }
    }

    #[test]
    fn total_limit_counts_keys_and_json_escaping() {
        let mut input = args();
        input.insert("preferred_height".into(), json!(520));
        let room = MAX_ARGUMENT_BYTES - serde_json::to_vec(&input).unwrap().len();
        input.insert("javascript".into(), json!("x".repeat(room)));
        assert!(validated_summary(&input).is_ok());
        // Same raw length, but the quote takes an extra byte on the wire.
        input.insert(
            "javascript".into(),
            json!(format!("{}\"", "x".repeat(room - 1))),
        );
        assert!(validated_summary(&input).is_err());
    }
}
