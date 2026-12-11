//! Account slots use the same private document and locking as legacy credentials.
use super::private_json::PrivateJson;
use crate::{Error, Result};
use serde_json::{Value, json};
use std::sync::{Arc, Mutex};
use tokio_util::sync::CancellationToken;

#[derive(Clone)]
pub(super) struct AccountSlot {
    pub file: PrivateJson,
    pub id: String,
    initial_name: Arc<Mutex<Option<String>>>,
}

pub(super) fn account_kind(id: &str) -> Option<&str> {
    let (kind, suffix) = id.split_once('-')?;
    (matches!(kind, "deepseek" | "openai")
        && suffix.len() == 23
        && suffix
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)))
    .then_some(kind)
}

impl AccountSlot {
    pub fn new(file: PrivateJson, id: &str, initial_name: Option<String>) -> Self {
        Self {
            file,
            id: id.into(),
            initial_name: Arc::new(Mutex::new(initial_name)),
        }
    }

    pub fn credential(&self, mut entry: Value) -> Option<Value> {
        if let Some(object) = entry.as_object_mut() {
            if object.remove("displayName").is_some() && object.is_empty() {
                return None;
            }
        }
        Some(entry)
    }

    pub async fn save(&self, credential: Option<Value>) -> Result<()> {
        self.save_if_active(credential, None).await
    }

    pub async fn save_if_active(
        &self,
        credential: Option<Value>,
        cancel: Option<CancellationToken>,
    ) -> Result<()> {
        let initial_name = self.initial_name.lock().unwrap().clone();
        let extra = account_kind(&self.id).is_some();
        self.file
            .modify(self.id.clone(), move |entry| {
                // Sign-in can be cancelled while waiting for the shared document lock.
                // Once admitted here, finish the durable transaction before settling.
                if let Some(cancel) = cancel {
                    crate::check_cancel(&cancel)?;
                }
                if credential.is_some() && extra && entry.is_some() == initial_name.is_some() {
                    return Err(Error::Invalid(
                        "Provider account storage has changed. Restart before retrying.",
                    ));
                }
                let name = entry
                    .as_ref()
                    .and_then(|v| v.get("displayName"))
                    .cloned()
                    .or_else(|| initial_name.map(Value::String));
                Ok(match (credential, name) {
                    (Some(mut value), Some(name)) => {
                        value["displayName"] = name;
                        Some(value)
                    }
                    (Some(value), None) => Some(value),
                    // Default slots remain available after disconnect, including their labels.
                    (None, Some(name)) if !extra => Some(json!({"displayName":name})),
                    (None, _) => None,
                })
            })
            .await?;
        self.initial_name.lock().unwrap().take();
        Ok(())
    }

    pub async fn rename(&self, name: String) -> Result<()> {
        let extra = account_kind(&self.id).is_some();
        self.file
            .modify(self.id.clone(), move |entry| {
                let mut entry = match entry {
                    Some(Value::Object(entry)) => entry,
                    None if !extra => Default::default(),
                    _ => return Err(Error::Invalid("Provider account is no longer available.")),
                };
                entry.insert("displayName".into(), Value::String(name));
                Ok(Some(Value::Object(entry)))
            })
            .await
    }
}
