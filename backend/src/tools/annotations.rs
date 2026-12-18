use super::*;
use crate::native::{CaptureTarget, NativeAction, NativeHub, NativePayload};
use serde_json::{Value, json};

struct AnnotateScreen(Arc<NativeHub>);

pub(crate) fn create_annotation_tool(native: Arc<NativeHub>) -> Arc<dyn Tool> {
    Arc::new(AnnotateScreen(native))
}

fn replacement(mut args: Arguments) -> Result<NativeAction> {
    fields(&args, &["annotations"])?;
    let Some(Value::Array(items)) = args.remove("annotations") else {
        return Err(failure("Expected an annotations array."));
    };
    // Serde also accepts positional arrays for structs; require JSON objects here.
    if items.len() > 20 || !items.iter().all(Value::is_object) {
        return Err(failure("Expected at most 20 annotation objects."));
    }
    let action = NativeAction {
        target: CaptureTarget::Annotations,
        window_id: None,
        annotations: Some(
            serde_json::from_value(Value::Array(items))
                .map_err(|_| failure("Invalid annotation fields."))?,
        ),
    };
    action.validate()?;
    Ok(action)
}

#[async_trait]
impl Tool for AnnotateScreen {
    fn availability(&self, context: &ToolContext) -> RuntimeToolAvailability {
        self.0
            .capture_availability(&context.conversation_id, context.capture_preview.as_ref())
    }

    fn definition(&self) -> ToolDefinition {
        let coordinate = json!({"type":"number","minimum":0,"maximum":1000});
        ToolDefinition {
            name: "annotate_screen".into(),
            description: "Point out locations directly on the user's display using normalized coordinates on the desktop (or Quick Assist capture). Use when visual guidance helps. Send the complete replacement set (0 to 20 items). Outside interaction dismisses it; never retry a stale request. Coordinates are normalized from 0 to 1000 from the top left, increasing right and down. x,y is the first corner or start; x2,y2 is the opposite corner or endpoint (required but ignored for label and marker). Use an empty string for no text. Does not capture or read the screen.".into(),
            parameters: schema(json!({"annotations":{"type":"array","maxItems":20,"items":{
                "type":"object","additionalProperties":false,
                "required":["type","x","y","x2","y2","text"],
                "properties":{
                    "type":{"type":"string","enum":["rectangle","ellipse","arrow","line","label","marker","spotlight"]},
                    "x":coordinate,"y":coordinate,"x2":coordinate,"y2":coordinate,
                    "text":{"type":"string","maxLength":80}
                }
            }}}), &["annotations"]),
        }
    }

    async fn prepare(
        &self,
        args: Arguments,
        context: ToolContext,
    ) -> Result<Box<dyn PreparedTool>> {
        let action = replacement(args)?;
        let native = self.0.clone();
        let frontend = native.bound_frontend(&context.conversation_id)?;
        Ok(Box::new(Action {
            approval: None,
            details: None,
            resources: vec![],
            execute: Box::new(move || {
                Box::pin(async move {
                    match native.request(frontend, action, &context).await? {
                        NativePayload::Annotated => Ok("Annotations replaced.".into()),
                        NativePayload::Failed => {
                            Err(failure("The frontend could not apply the annotations."))
                        }
                        _ => Err(Error::Internal),
                    }
                })
            }),
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn annotation_replacement_is_strict_and_all_or_nothing() {
        let parse = |value: Value| replacement(value.as_object().unwrap().clone());
        let item = json!({"type":"arrow","x":0,"y":0.125,"x2":1000,"y2":500,"text":"é".repeat(80)});
        assert!(parse(json!({"annotations":[]})).is_ok());
        assert!(parse(json!({"annotations":vec![item.clone();20]})).is_ok());
        for invalid in [
            json!({}),
            json!({"annotations":null}),
            json!({"annotations":[],"captureID":"other"}),
            json!({"annotations":vec![item.clone();21]}),
        ] {
            assert!(parse(invalid).is_err());
        }
        for key in item.as_object().unwrap().keys() {
            let mut missing = item.clone();
            missing.as_object_mut().unwrap().remove(key);
            assert!(parse(json!({"annotations":[missing]})).is_err());
        }
        for (field, value) in [
            ("type", json!("circle")),
            ("x", json!(-0.1)),
            ("y", json!(1000.1)),
            ("x2", json!("1")),
            ("y2", json!(null)),
            ("text", json!("é".repeat(81))),
            ("extra", json!(true)),
        ] {
            let mut invalid = item.clone();
            invalid[field] = value;
            assert!(parse(json!({"annotations":[item,invalid]})).is_err());
        }
    }
}
