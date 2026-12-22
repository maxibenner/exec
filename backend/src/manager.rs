use crate::{
    Error, Result,
    core::*,
    storage::{ConversationStore, DeletionManifest},
};
use futures_util::FutureExt;
use std::panic::AssertUnwindSafe;
use std::{
    collections::{BTreeMap, HashSet},
    sync::{Arc, Mutex},
};
use tokio_util::sync::CancellationToken;

// An untagged struct variant requires an object (not positional fields).
#[derive(serde::Deserialize)]
#[serde(untagged, deny_unknown_fields, rename_all_fields = "camelCase")]
pub(crate) enum ForkOverrides {
    Fields {
        #[serde(default, deserialize_with = "present")]
        model: Option<String>,
        #[serde(default, deserialize_with = "present")]
        system_prompt: Option<String>,
        #[serde(default, deserialize_with = "present")]
        effort: Option<Option<String>>,
        #[serde(default, deserialize_with = "present")]
        search_model: Option<Option<String>>,
        #[serde(default, deserialize_with = "present")]
        disabled_tools: Option<Vec<String>>,
        #[serde(default, deserialize_with = "present")]
        investigation: Option<InvestigationExchange>,
    },
}
// Only omission defaults to None. A present null must be valid for T itself.
fn present<'de, T: serde::Deserialize<'de>, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> std::result::Result<Option<T>, D::Error> {
    T::deserialize(deserializer).map(Some)
}
impl ForkOverrides {
    pub(crate) fn has_investigation(&self) -> bool {
        matches!(
            self,
            Self::Fields {
                investigation: Some(_),
                ..
            }
        )
    }

    async fn apply(self, record: &mut ConversationRecord, tools: &[Arc<dyn Tool>]) -> Result<()> {
        let Self::Fields {
            model,
            system_prompt,
            effort,
            search_model,
            disabled_tools,
            investigation,
        } = self;
        if let Some(model) = model {
            if !valid_model_id(&model) {
                return Err(Error::Invalid("Invalid model."));
            }
            set_record_model(record, model);
        }
        let configuration = record
            .configuration
            .as_mut()
            .expect("validated configuration");
        let settings = &mut configuration.settings;
        if let Some(prompt) = system_prompt {
            settings.system_prompt = prompt;
        }
        if let Some(effort) = effort {
            settings.effort = effort;
        }
        if let Some(search_model) = search_model {
            settings.search_model = search_model;
        }
        if let Some(mut names) = disabled_tools {
            normalize_explicit_tools(&mut names, tools)?;
            record.metadata.disabled_tools = names;
        }
        if let Some(investigation) = investigation {
            investigation.validate()?;
            // On an empty source this is the fork's first accepted turn. Freeze
            // instructions as on ordinary submission, without touching the parent.
            if !configuration.instructions_frozen {
                configuration.workspace_instructions =
                    crate::workspace_instructions::load(record.workspace.clone()).await?;
                configuration.instructions_frozen = true;
            }
            investigation.append_to(record);
        }
        Ok(())
    }
}
fn normalize_explicit_tools(names: &mut Vec<String>, tools: &[Arc<dyn Tool>]) -> Result<()> {
    let available: HashSet<_> = tools.iter().map(|tool| tool.definition().name).collect();
    VisualPolicyMigration::apply_explicit(names, |name| available.contains(name))
}
fn set_record_model(record: &mut ConversationRecord, model: String) {
    record.model = model;
    record.usage = None;
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum CredentialEdit {
    Adding,
    Exclusive,
}

#[derive(Default)]
struct Catalog {
    native: Arc<crate::native::NativeHub>,
    conversations: BTreeMap<String, Arc<Conversation>>,
    mutating: HashSet<String>,
    closed: bool,
    library: LibraryConfiguration,
    library_policy_migration: VisualPolicyMigration,
    library_busy: bool,
    library_error: bool,
    // IDs that may still be on disk after restore pruning or a lost write acknowledgement.
    unconfirmed_folder_members: HashSet<String>,
    credential_edit: Option<CredentialEdit>,
    disconnecting_sessions: HashSet<String>,
    account_epoch: u64,
    investigation_epoch: tokio_util::sync::CancellationToken,
    connection_attempt: Option<ConnectionAttempt>,
    connection_cancel: Option<tokio_util::sync::CancellationToken>,
    unreadable: HashSet<String>,
    uncertain_creations: HashSet<String>,
    deletions: BTreeMap<String, DeletionManifest>,
    logs: Option<Arc<crate::shell_logs::ShellLogStore>>,
    forking: usize,
    images: Option<Arc<crate::images::ImageStore>>,
    files: Option<Arc<crate::files::FileStore>>,
}
fn named_account_id(kind: &str, expected: &str) -> Result<String> {
    if kind != expected {
        return Err(Error::Invalid(
            "Add named accounts using the base provider ID.",
        ));
    }
    let random = uuid::Uuid::new_v4().simple().to_string();
    Ok(format!("{kind}-{}", &random[..23]))
}
impl CredentialEdit {
    fn for_connection(statuses: &[ProviderConnection], id: &str) -> Self {
        // Missing status, external credentials, or a reconnect are not proof of a first add.
        if statuses
            .iter()
            .any(|c| c.id == id && !c.connected && !c.blocked && c.manageable)
        {
            Self::Adding
        } else {
            Self::Exclusive
        }
    }
}
impl Catalog {
    fn history(&self) -> impl Iterator<Item = &Arc<Conversation>> {
        self.conversations.values().filter(|c| !c.temporary())
    }
    fn may_have_folder_membership(&self, id: &str) -> bool {
        self.unconfirmed_folder_members.contains(id)
            || self.library.folder_members().any(|member| member == id)
    }
    fn blocks_sessions(&self) -> bool {
        self.credential_edit == Some(CredentialEdit::Exclusive)
    }
    fn set_credential_edit(&mut self, edit: Option<CredentialEdit>) {
        std::mem::take(&mut self.investigation_epoch).cancel();
        self.credential_edit = edit;
        self.account_epoch = self.account_epoch.wrapping_add(1);
    }
}
#[derive(Clone)]
pub struct AgentManager {
    pub(crate) media_upload_slots: Arc<tokio::sync::Semaphore>,
    changes: Arc<ChangeHub>,
    catalog: Arc<Mutex<Catalog>>,
    store: Option<Arc<dyn ConversationStore>>,
}
impl Default for AgentManager {
    fn default() -> Self {
        let changes = Arc::new(ChangeHub::default());
        let catalog = Catalog::default();
        catalog.native.attach_changes(&changes);
        Self {
            changes,
            catalog: Arc::new(Mutex::new(catalog)),
            store: None,
            media_upload_slots: Arc::new(tokio::sync::Semaphore::new(2)),
        }
    }
}
async fn canonical_workspace(workspace: String) -> Result<String> {
    if !std::path::Path::new(&workspace).is_absolute() {
        return Err(Error::Invalid("Workspace must be absolute."));
    }
    let workspace = tokio::fs::canonicalize(workspace)
        .await
        .map_err(|_| Error::Invalid("Workspace must be an existing directory."))?;
    if !tokio::fs::metadata(&workspace)
        .await
        .map_err(|_| Error::Invalid("Workspace must be an existing directory."))?
        .is_dir()
    {
        return Err(Error::Invalid("Workspace must be a directory."));
    }
    Ok(workspace.to_string_lossy().into_owned())
}
impl AgentManager {
    pub fn subscribe_changes(&self) -> tokio::sync::watch::Receiver<ChangeNotification> {
        self.changes.subscribe()
    }
    pub async fn open(
        store: Arc<dyn ConversationStore>,
        configure: impl Fn(&ConversationRecord) -> (Arc<dyn ChatProvider>, Vec<Arc<dyn Tool>>),
    ) -> Result<Arc<Self>> {
        Self::open_with_setup(store, configure, |_| {}).await
    }
    pub(crate) async fn open_with_setup(
        store: Arc<dyn ConversationStore>,
        configure: impl Fn(&ConversationRecord) -> (Arc<dyn ChatProvider>, Vec<Arc<dyn Tool>>),
        setup: impl FnOnce(&Self),
    ) -> Result<Arc<Self>> {
        let manager = Arc::new(Self {
            store: Some(store.clone()),
            ..Self::default()
        });
        let restore = async {
            let mut library = store.load_library().await?;
            let deletions: BTreeMap<_, _> = store
                .load_deletions()
                .await?
                .into_iter()
                .map(|manifest| (manifest.id.clone(), manifest))
                .collect();
            manager.catalog.lock().unwrap().deletions = deletions.clone();
            let catalog = store.load_catalog().await?;
            manager.catalog.lock().unwrap().unreadable = catalog.unreadable.into_iter().collect();
            for mut record in catalog.records {
                let (provider, tools) = configure(&record);
                let mut options = ConversationOptions::new(
                    provider,
                    record.model.clone(),
                    record.workspace.clone(),
                );
                options.tools = if record.metadata.parent.is_none() {
                    manager.delegation_tools(options.provider.clone(), tools)
                } else {
                    Self::child_tools(tools)
                };
                options.checkpoint = Some(store.clone());
                // Apply the current session budget to restored sessions as well.
                let budget_changed = record.max_steps != options.max_steps;
                record.max_steps = options.max_steps;
                let active = record.operation.as_ref().is_some_and(|o| o.state.active());
                let (conversation, policy_changed) =
                    Conversation::new_with_migration(options, Some(record))?;
                if deletions.contains_key(&conversation.id) {
                    // Recovery is explicit: never resume work or retry an uncertain deletion.
                    conversation.dispose()?;
                } else if active || budget_changed || policy_changed {
                    store.save(conversation.record()).await?;
                }
                conversation.attach_changes(&manager.changes);
                manager
                    .catalog
                    .lock()
                    .unwrap()
                    .conversations
                    .insert(conversation.id.clone(), conversation);
            }
            // A crash can separate transcript deletion from the library checkpoint.
            // Keep unreadable sessions in place so a repair restores their grouping.
            let mut catalog = manager.catalog.lock().unwrap();
            for folder in &mut library.folders {
                folder.sessions.retain(|id| {
                    let keep = catalog.unreadable.contains(id)
                        || catalog
                            .conversations
                            .get(id)
                            .is_some_and(|c| c.parent().is_none());
                    if !keep {
                        catalog.unconfirmed_folder_members.insert(id.clone());
                    }
                    keep
                });
            }
            catalog.library = library;
            Ok::<_, Error>(())
        }
        .await;
        if restore.is_err() {
            let _ = store.close().await;
            return Err(Error::Invalid(
                "Could not restore conversations. No work was resumed; inspect the profile before continuing.",
            ));
        }
        // Restore all owners and attach asset stores before normal cascade deletion.
        setup(&manager);
        let stale: Vec<_> = {
            let catalog = manager.catalog.lock().unwrap();
            catalog
                .conversations
                .values()
                .filter(|c| c.temporary() && c.parent().is_none())
                // Never automatically retry a pending deletion, even for a child.
                .filter(|c| {
                    catalog.deletions.is_empty()
                        || !Self::deletion_family(&catalog, &c.id)
                            .iter()
                            .any(|id| catalog.deletions.contains_key(id))
                })
                .map(|c| c.id.clone())
                .collect()
        };
        for id in stale {
            if manager.delete(&id).await.is_err() {
                eprintln!("Temporary session cleanup failed; inspect deletion recovery.");
            }
        }
        Ok(manager)
    }
    pub async fn create(&self, mut options: ConversationOptions) -> Result<Arc<Conversation>> {
        if options.metadata.parent.is_some() {
            options.tools = Self::child_tools(options.tools);
        }
        options.images = self
            .catalog
            .lock()
            .unwrap()
            .images
            .clone()
            .map(|s| s as Arc<dyn ImageReader>);
        if let Some(store) = &self.store {
            options.checkpoint = Some(store.clone());
        }
        if self.catalog.lock().unwrap().blocks_sessions() {
            return Err(Error::Busy);
        }
        let conversation = Conversation::new(options, None)?;
        self.insert_conversation(conversation).await
    }
    async fn insert_conversation(
        &self,
        conversation: Arc<Conversation>,
    ) -> Result<Arc<Conversation>> {
        {
            let mut c = self.catalog.lock().unwrap();
            if c.closed {
                return Err(Error::Invalid("Agent manager is closed."));
            }
            if c.blocks_sessions() {
                return Err(Error::Busy);
            }
            c.mutating.insert(conversation.id.clone());
        }
        let manager = self.clone();
        tokio::spawn(async move { manager.save_conversation(conversation).await })
            .await
            .map_err(|_| Error::Internal)?
    }
    /// Called only by an owned catalog task, including fork's resource reservation.
    async fn save_conversation(
        &self,
        conversation: Arc<Conversation>,
    ) -> Result<Arc<Conversation>> {
        let saved = AssertUnwindSafe(async {
            if let Some(store) = &self.store {
                store.save(conversation.record()).await?;
            }
            Ok::<_, Error>(())
        })
        .catch_unwind()
        .await
        .unwrap_or(Err(Error::Storage));
        let mut c = self.catalog.lock().unwrap();
        c.mutating.remove(&conversation.id);
        if saved.is_err() {
            // The write may have committed. Keep uncertain ownership visible and
            // closed to work until explicit deletion or a profile reopen.
            conversation.dispose()?;
            c.uncertain_creations.insert(conversation.id.clone());
        }
        // Attach under the same lock as insertion so even a concurrent attach_files
        // covers new sessions and forks finishing their first checkpoint.
        if let Some(files) = &c.files {
            conversation.attach_audio(files.clone());
        }
        conversation.attach_changes(&self.changes);
        c.conversations
            .insert(conversation.id.clone(), conversation.clone());
        saved?;
        Ok(conversation)
    }
    pub async fn fetch_content(
        &self,
        url: &str,
        cancel: tokio_util::sync::CancellationToken,
    ) -> Result<crate::content_fetch::FetchedContent> {
        if self.catalog.lock().unwrap().closed {
            return Err(Error::Invalid("Agent manager is closed."));
        }
        crate::content_fetch::ContentFetcher::default()
            .fetch(url, cancel)
            .await
    }
    // Account reads can cover multiple providers. Keep their stale-result fence
    // separate from admission of session work on an unrelated provider.
    fn provider_epoch(&self) -> Result<u64> {
        let catalog = self.catalog.lock().unwrap();
        if catalog.closed {
            return Err(Error::Closed);
        }
        if catalog.credential_edit.is_some() {
            return Err(Error::Busy);
        }
        Ok(catalog.account_epoch)
    }
    fn check_provider_epoch(&self, epoch: u64) -> Result<()> {
        let catalog = self.catalog.lock().unwrap();
        if catalog.closed {
            return Err(Error::Closed);
        }
        if catalog.credential_edit.is_some() || catalog.account_epoch != epoch {
            return Err(Error::Cancelled);
        }
        Ok(())
    }
    pub async fn discover_models(
        &self,
        provider: Arc<dyn ChatProvider>,
        cancel: tokio_util::sync::CancellationToken,
    ) -> Result<Vec<ChatModel>> {
        let epoch = self.provider_epoch()?;
        // A provider can update one cache and then suspend on another. The HTTP
        // caller may drop this future on disconnect or timeout without polling it
        // again, so invalidation must also happen when discovery is dropped.
        struct InvalidateMetadata<'a>(&'a ChangeHub);
        impl Drop for InvalidateMetadata<'_> {
            fn drop(&mut self) {
                self.0.provider_metadata_changed();
            }
        }
        let invalidation = InvalidateMetadata(&self.changes);
        let result = provider.models(cancel).await;
        drop(invalidation);
        self.check_provider_epoch(epoch)?;
        result
    }
    pub async fn search_web(
        &self,
        provider: Arc<dyn ChatProvider>,
        model: &str,
        query: String,
        cancel: tokio_util::sync::CancellationToken,
    ) -> Result<WebSearchResult> {
        search_query(&query)?;
        let epoch = self.provider_epoch()?;
        let result = provider.search_web(model, query, cancel).await?;
        self.check_provider_epoch(epoch)?;
        Ok(result)
    }
    pub async fn account_balances(
        &self,
        provider: Arc<dyn ChatProvider>,
        id: &str,
        cancel: tokio_util::sync::CancellationToken,
    ) -> Result<Vec<AccountBalance>> {
        let epoch = self.provider_epoch()?;
        let result = provider.account_balances(id, cancel).await?;
        self.check_provider_epoch(epoch)?;
        Ok(result)
    }
    pub async fn account_usage(
        &self,
        provider: Arc<dyn ChatProvider>,
        id: &str,
        cancel: tokio_util::sync::CancellationToken,
    ) -> Result<AccountUsage> {
        let epoch = self.provider_epoch()?;
        let result = provider.account_usage(id, cancel).await?;
        self.check_provider_epoch(epoch)?;
        Ok(result)
    }
    pub fn connection_attempt(&self) -> Option<ConnectionAttempt> {
        self.catalog.lock().unwrap().connection_attempt.clone()
    }
    pub fn cancel_connection(&self, id: &str) -> Result<()> {
        let c = self.catalog.lock().unwrap();
        if c.connection_attempt
            .as_ref()
            .is_none_or(|a| a.id != id || a.state != "running")
        {
            return Err(Error::Invalid("Connection attempt is no longer active."));
        }
        c.connection_cancel.as_ref().ok_or(Error::Busy)?.cancel();
        Ok(())
    }
    pub async fn connect(
        self: &Arc<Self>,
        provider: Arc<dyn ChatProvider>,
        id: &str,
    ) -> Result<ConnectionChallenge> {
        self.connect_with_method(provider, id, ConnectionMethod::Browser)
            .await
    }
    pub async fn connect_with_method(
        self: &Arc<Self>,
        provider: Arc<dyn ChatProvider>,
        id: &str,
        method: ConnectionMethod,
    ) -> Result<ConnectionChallenge> {
        self.connect_account(provider, id, method, None).await
    }
    pub async fn connect_account(
        self: &Arc<Self>,
        provider: Arc<dyn ChatProvider>,
        kind_or_id: &str,
        method: ConnectionMethod,
        display_name: Option<String>,
    ) -> Result<ConnectionChallenge> {
        let name = display_name
            .as_deref()
            .map(provider_display_name)
            .transpose()?;
        let id = if name.is_some() {
            named_account_id(kind_or_id, "openai")?
        } else {
            kind_or_id.to_owned()
        };
        let cancel = tokio_util::sync::CancellationToken::new();
        let attempt = ConnectionAttempt {
            id: new_id(),
            provider: id.clone(),
            state: "running".into(),
            error: None,
        };
        {
            let mut c = self.catalog.lock().unwrap();
            if c.closed || c.credential_edit.is_some() {
                return Err(Error::Busy);
            }
            let edit = if name.is_some() {
                CredentialEdit::Adding
            } else {
                CredentialEdit::for_connection(&provider.connections(), &id)
            };
            if edit == CredentialEdit::Exclusive
                && (!c.mutating.is_empty()
                    || c.forking > 0
                    || c.conversations.values().any(|c| c.busy()))
            {
                return Err(Error::Busy);
            }
            c.set_credential_edit(Some(edit));
            c.connection_attempt = Some(attempt.clone());
            c.connection_cancel = Some(cancel.clone());
        }
        let (challenge, receiver) = tokio::sync::oneshot::channel();
        let manager = self.clone();
        let kind = kind_or_id.to_owned();
        let startup_cancel = cancel.clone();
        tokio::spawn(async move {
            let result = AssertUnwindSafe(async {
                match name {
                    Some(name) => {
                        provider
                            .add_sign_in_account(
                                &kind,
                                &id,
                                name,
                                method,
                                challenge,
                                cancel.clone(),
                            )
                            .await
                    }
                    None => {
                        provider
                            .connect(&id, method, challenge, cancel.clone())
                            .await
                    }
                }
            })
            .catch_unwind()
            .await
            .unwrap_or(Err(Error::Internal));
            let mut c = manager.catalog.lock().unwrap();
            c.set_credential_edit(None);
            c.connection_cancel = None;
            if let Some(attempt) = &mut c.connection_attempt {
                attempt.state = if result.is_ok() {
                    "completed"
                } else if cancel.is_cancelled() {
                    "interrupted"
                } else {
                    "failed"
                }
                .into();
                attempt.error = result.err().map(|e| e.to_string());
            }
            manager.changes.provider_metadata_changed();
        });
        let startup_error = Error::Invalid(
            "Could not start provider authentication. Inspect connection-attempt status.",
        );
        let challenge = tokio::select! {
            biased;
            _ = startup_cancel.cancelled() => return Err(Error::Cancelled),
            started = tokio::time::timeout(std::time::Duration::from_secs(45), receiver) => {
                match started {
                    // Closure can precede asynchronous provider cleanup. It is a failure,
                    // not a cancellation request: preserve the provider's terminal result.
                    Ok(result) => result.map_err(|_| startup_error)?,
                    Err(_) => {
                        startup_cancel.cancel();
                        return Err(startup_error);
                    }
                }
            }
        };
        Ok(ConnectionChallenge {
            attempt,
            authorization_url: challenge.authorization_url,
            device_code: challenge.device_code,
        })
    }
    pub fn connections(&self, provider: &dyn ChatProvider) -> Vec<ProviderConnection> {
        provider.connections()
    }
    pub async fn add_key_account(
        self: &Arc<Self>,
        provider: Arc<dyn ChatProvider>,
        kind: &str,
        key: String,
        name: String,
    ) -> Result<Vec<ProviderConnection>> {
        let id = named_account_id(kind, "deepseek")?;
        let name = provider_display_name(&name)?;
        let kind = kind.to_owned();
        let adapter = provider.clone();
        self.edit_provider_accounts(provider, true, async move {
            adapter.add_key_account(&kind, &id, name, key).await
        })
        .await
    }
    pub async fn rename_provider(
        self: &Arc<Self>,
        provider: Arc<dyn ChatProvider>,
        id: &str,
        name: String,
    ) -> Result<Vec<ProviderConnection>> {
        let name = provider_display_name(&name)?;
        let id = id.to_owned();
        let adapter = provider.clone();
        self.edit_provider_accounts(provider, false, async move {
            adapter.rename_account(&id, name).await
        })
        .await
    }
    async fn edit_provider_accounts(
        self: &Arc<Self>,
        provider: Arc<dyn ChatProvider>,
        changes_credentials: bool,
        edit: impl std::future::Future<Output = Result<()>> + Send + 'static,
    ) -> Result<Vec<ProviderConnection>> {
        {
            let mut catalog = self.catalog.lock().unwrap();
            if catalog.closed {
                return Err(Error::Closed);
            }
            if catalog.credential_edit.is_some() {
                return Err(Error::Busy);
            }
            if changes_credentials {
                catalog.set_credential_edit(Some(CredentialEdit::Adding));
            } else {
                // Serialize labels with account creation/removal without changing the account epoch.
                catalog.credential_edit = Some(CredentialEdit::Adding);
            }
        }
        let manager = self.clone();
        tokio::spawn(async move {
            let result = AssertUnwindSafe(edit)
                .catch_unwind()
                .await
                .unwrap_or(Err(Error::Internal));
            let mut catalog = manager.catalog.lock().unwrap();
            if changes_credentials {
                catalog.set_credential_edit(None);
            } else {
                catalog.credential_edit = None;
            }
            if result.is_ok() || changes_credentials {
                manager.changes.provider_metadata_changed();
            }
            result?;
            Ok(provider.connections())
        })
        .await
        .map_err(|_| Error::Internal)?
    }
    pub async fn set_credential(
        self: &Arc<Self>,
        provider: Arc<dyn ChatProvider>,
        id: &str,
        credential: Option<String>,
    ) -> Result<Vec<ProviderConnection>> {
        self.change_credential(provider, id, credential, false)
            .await
    }
    pub async fn disconnect_provider(
        self: &Arc<Self>,
        provider: Arc<dyn ChatProvider>,
        id: &str,
        stop_running: bool,
    ) -> Result<Vec<ProviderConnection>> {
        self.change_credential(provider, id, None, stop_running)
            .await
    }
    async fn change_credential(
        self: &Arc<Self>,
        provider: Arc<dyn ChatProvider>,
        id: &str,
        credential: Option<String>,
        stop_running: bool,
    ) -> Result<Vec<ProviderConnection>> {
        let (affected, reservations, provider_reservation) = {
            let mut catalog = self.catalog.lock().unwrap();
            if catalog.closed {
                return Err(Error::Closed);
            }
            if catalog.credential_edit.is_some() {
                return Err(Error::Busy);
            }
            let connections = provider.connections();
            let removing = credential.is_none();
            let edit = if removing {
                CredentialEdit::Exclusive
            } else {
                CredentialEdit::for_connection(&connections, id)
            };
            if edit == CredentialEdit::Exclusive
                && (!catalog.mutating.is_empty()
                    || catalog.forking > 0
                    || (!removing && catalog.conversations.values().any(|c| c.busy())))
            {
                return Err(Error::Busy);
            }
            if removing && !connections.is_empty() {
                let connection = connections
                    .iter()
                    .find(|c| c.id == id)
                    .ok_or(Error::Invalid("Unknown provider."))?;
                if !connection.manageable {
                    return Err(Error::Invalid(
                        "Provider credentials are externally managed or blocked.",
                    ));
                }
            }
            let (affected, reservations): (Vec<_>, Vec<_>) = if edit == CredentialEdit::Adding {
                // No existing credential to invalidate, even if a saved session references this provider.
                (Vec::new(), Vec::new())
            } else {
                // Reserve before inspecting identity/activity, excluding submissions and
                // model changes through retained handles as well as manager entry points.
                let reserved = catalog
                    .conversations
                    .values()
                    .map(|c| Ok((c.clone(), c.reserve_delete()?)))
                    .collect::<Result<Vec<_>>>()?;
                reserved
                    .into_iter()
                    .filter(|(c, _)| c.uses_provider(id))
                    .unzip()
            };
            if !stop_running
                && affected
                    .iter()
                    .any(|c| c.snapshot().operation.is_some_and(|op| op.state.active()))
            {
                return Err(if removing {
                    Error::ProviderInUse
                } else {
                    Error::Busy
                });
            }
            let provider_reservation = removing
                .then(|| provider.reserve_disconnect(id))
                .transpose()?;
            catalog.disconnecting_sessions = affected.iter().map(|c| c.id.clone()).collect();
            catalog.set_credential_edit(Some(edit));
            if stop_running {
                for conversation in &affected {
                    if let Some(op) = conversation.snapshot().operation {
                        conversation.cancel(&op.id);
                    }
                }
            }
            (affected, reservations, provider_reservation)
        };
        let manager = self.clone();
        let id = id.to_owned();
        // The accepted transaction owns cleanup even if its HTTP caller detaches.
        tokio::spawn(async move {
            let result = AssertUnwindSafe(async {
                if credential.is_none() {
                    for conversation in &affected {
                        conversation.settle_active().await;
                    }
                }
                if affected
                    .iter()
                    .any(|c| c.snapshot().storage_error.is_some())
                {
                    return Err(Error::Storage);
                }
                provider.set_credential(&id, credential).await
            })
            .catch_unwind()
            .await
            .unwrap_or(Err(Error::Internal));
            {
                let mut catalog = manager.catalog.lock().unwrap();
                drop(provider_reservation);
                drop(reservations);
                catalog.disconnecting_sessions.clear();
                catalog.set_credential_edit(None);
                manager.changes.provider_metadata_changed();
            }
            result?;
            Ok(provider.connections())
        })
        .await
        .map_err(|_| Error::Internal)?
    }
    /// Unlike a restored record, library defaults have no catalog until the service
    /// supplies one. Use the same durable mutation boundary as subsequent PUT/PATCH.
    pub(crate) async fn configure_library_tools(&self, tools: &[Arc<dyn Tool>]) -> Result<()> {
        let migration = VisualPolicyMigration::for_tools(tools);
        let needed = {
            let mut catalog = self.catalog.lock().unwrap();
            if catalog.library_busy {
                return Err(Error::Busy);
            }
            catalog.library_policy_migration = migration;
            migration.needed(&catalog.library.default_disabled_tools)
        };
        if needed {
            self.modify_library(|current| Ok(current.clone())).await?;
        }
        Ok(())
    }

    pub fn library_configuration(&self) -> Result<LibraryConfiguration> {
        let c = self.catalog.lock().unwrap();
        if c.closed {
            return Err(Error::Closed);
        }
        if c.library_error {
            return Err(Error::Storage);
        }
        // Only a settled read can resolve a caller's lost write acknowledgement.
        if c.library_busy {
            return Err(Error::Busy);
        }
        Ok(c.library.clone())
    }
    pub async fn update_library(
        &self,
        library: LibraryConfiguration,
    ) -> Result<LibraryConfiguration> {
        self.modify_library(|_| Ok(library)).await
    }
    /// Apply only supplied fields against the latest configuration under the catalog lock.
    pub async fn patch_library(&self, patch: serde_json::Value) -> Result<LibraryConfiguration> {
        self.modify_library(|current| {
            let patch = patch
                .as_object()
                .ok_or(Error::Invalid("Expected a settings object."))?;
            let mut value = serde_json::to_value(current).map_err(|_| Error::Internal)?;
            for (key, replacement) in patch {
                match key.as_str() {
                    "automaticTitles"
                    | "defaultModel"
                    | "defaultDisabledTools"
                    | "order"
                    | "folders" => value[key] = replacement.clone(),
                    "settings" => {
                        let settings = replacement
                            .as_object()
                            .ok_or(Error::Invalid("Expected settings fields."))?;
                        for (key, replacement) in settings {
                            if !matches!(
                                key.as_str(),
                                "systemPrompt" | "autoApprove" | "effort" | "searchModel"
                            ) {
                                return Err(Error::Invalid("Unknown settings field."));
                            }
                            value["settings"][key] = replacement.clone();
                        }
                    }
                    _ => return Err(Error::Invalid("Unknown library field.")),
                }
            }
            serde_json::from_value(value).map_err(|_| Error::Invalid("Invalid settings value."))
        })
        .await
    }
    async fn modify_library(
        &self,
        change: impl FnOnce(&LibraryConfiguration) -> Result<LibraryConfiguration>,
    ) -> Result<LibraryConfiguration> {
        let mut library;
        {
            let mut c = self.catalog.lock().unwrap();
            if c.closed {
                return Err(Error::Invalid("Agent manager is closed."));
            }
            if c.library_error {
                return Err(Error::Storage);
            }
            if c.library_busy {
                return Err(Error::Busy);
            }
            library = change(&c.library)?;
            c.library_policy_migration
                .apply(&mut library.default_disabled_tools)?;
            library.validate()?;
            if library.folders != c.library.folders {
                let existing: HashSet<_> = c.library.folder_members().collect();
                for id in library.folder_members().filter(|id| !existing.contains(id)) {
                    if c.mutating.contains(id) {
                        return Err(Error::Busy);
                    }
                    if !c
                        .conversations
                        .get(id)
                        .is_some_and(|session| session.parent().is_none() && !session.disposed())
                    {
                        return Err(Error::Invalid(
                            "Folders can only contain existing root sessions.",
                        ));
                    }
                }
            }
            c.library_busy = true;
        }
        let manager = self.clone();
        tokio::spawn(async move { manager.persist_library(library).await })
            .await
            .map_err(|_| Error::Internal)?
    }

    /// Called by an owned task with the library write reserved under the catalog lock.
    async fn persist_library(&self, library: LibraryConfiguration) -> Result<LibraryConfiguration> {
        let saved = AssertUnwindSafe(async {
            if let Some(store) = &self.store {
                store.save_library(library.clone()).await?;
            }
            Ok::<_, Error>(())
        })
        .catch_unwind()
        .await
        .unwrap_or(Err(Error::Storage));
        let mut c = self.catalog.lock().unwrap();
        c.library_busy = false;
        if saved.is_err() {
            c.library_error = true;
            c.unconfirmed_folder_members
                .extend(library.folder_members().cloned());
        } else {
            c.unconfirmed_folder_members.clear();
            c.library = library.clone();
        }
        self.changes.catalog_changed();
        saved.map_err(|_| Error::Storage)?;
        Ok(library)
    }

    async fn remove_folder_member(&self, id: &str) -> Result<()> {
        // A write accepted before the delete reservation may still add this root.
        // Wait for settlement, then edit the latest library, never a stale snapshot.
        let mut changes = self.subscribe_changes();
        let library = loop {
            {
                let mut c = self.catalog.lock().unwrap();
                if !c.library_busy {
                    if !c.may_have_folder_membership(id) {
                        return Ok(());
                    }
                    if c.library_error {
                        return Err(Error::Storage);
                    }
                    let mut library = c.library.clone();
                    for folder in &mut library.folders {
                        folder.sessions.retain(|member| member != id);
                    }
                    c.library_busy = true;
                    break library;
                }
            }
            changes.changed().await.map_err(|_| Error::Internal)?;
        };
        self.persist_library(library).await?;
        Ok(())
    }
    fn child_tools(tools: Vec<Arc<dyn Tool>>) -> Vec<Arc<dyn Tool>> {
        // Delegation currently returns text, not durable managed-image ownership.
        // Remove executors as well as definitions; a hallucinated call cannot run.
        tools
            .into_iter()
            .filter(|tool| {
                !matches!(
                    tool.definition().name.as_str(),
                    "delegate" | "generate_image" | "take_screenshot" | "annotate_screen"
                )
            })
            .collect()
    }
    fn delegation_tools(
        self: &Arc<Self>,
        provider: Arc<dyn ChatProvider>,
        mut tools: Vec<Arc<dyn Tool>>,
    ) -> Vec<Arc<dyn Tool>> {
        tools.retain(|tool| tool.definition().name != "delegate");
        tools.push(crate::tools::create_delegate_tool(
            self,
            provider,
            tools.clone(),
        ));
        tools
    }

    /// Preview normal top-level composition without creating or persisting a session.
    pub fn default_tool_availability(
        self: &Arc<Self>,
        provider: Arc<dyn ChatProvider>,
        tools: Vec<Arc<dyn Tool>>,
        names: &[String],
        model: &str,
        search_model: Option<&str>,
        capture_preview: Option<CapturePreview>,
    ) -> Result<BTreeMap<String, RuntimeToolAvailability>> {
        if self.catalog.lock().unwrap().closed {
            return Err(Error::Closed);
        }
        let tools = self
            .delegation_tools(provider, tools)
            .into_iter()
            .map(|tool| (tool.definition().name, tool))
            .collect();
        let context = ToolContext::idle(
            String::new(),
            model.into(),
            search_model.map(str::to_owned),
            String::new(),
            capture_preview,
        );
        Ok(runtime_tool_availability(names, &tools, &context))
    }

    /// Read-only access remains available during work and catalog reservations.
    pub fn tool_availability(
        &self,
        id: &str,
        names: &[String],
        model: &str,
        search_model: Option<&str>,
        capture_preview: Option<CapturePreview>,
    ) -> Result<BTreeMap<String, RuntimeToolAvailability>> {
        let conversation = {
            let catalog = self.catalog.lock().unwrap();
            if catalog.closed {
                return Err(Error::Closed);
            }
            catalog
                .conversations
                .get(id)
                .cloned()
                .ok_or(Error::ConversationNotFound)?
        };
        Ok(conversation.tool_availability(names, model, search_model, capture_preview))
    }

    /// Only the executing parent tool can create a child. Persist its provenance
    /// before starting inference; never resume or recreate it after interruption.
    pub(crate) async fn create_children(
        &self,
        context: &ToolContext,
        titles: &[String],
        provider: Arc<dyn ChatProvider>,
        tools: Vec<Arc<dyn Tool>>,
    ) -> Result<Vec<(Arc<Conversation>, Option<String>)>> {
        let parent = {
            let catalog = self.catalog.lock().unwrap();
            if catalog.closed
                || catalog.blocks_sessions()
                || catalog.mutating.contains(&context.conversation_id)
            {
                return Err(Error::Busy);
            }
            catalog
                .conversations
                .get(&context.conversation_id)
                .ok_or(Error::Invalid("Parent conversation not found."))?
                .reserve_delegation(context, titles.len())?
        };
        let mut children = Vec::with_capacity(titles.len());
        for title in titles {
            if context.cancel.is_cancelled() {
                break;
            }
            let mut options = ConversationOptions::new(
                provider.clone(),
                parent.model.clone(),
                parent.workspace.clone(),
            );
            options.tools = Self::child_tools(tools.clone());
            options.settings = parent.configuration.settings.clone();
            options.metadata.temporary = parent.metadata.temporary;
            options.metadata.disabled_tools = parent.metadata.disabled_tools.clone();
            options.metadata.title = Some(title.clone());
            options.metadata.parent = Some(SessionParent {
                session_id: context.conversation_id.clone(),
                operation_id: context.operation_id.clone(),
                tool_call_id: context.call_id.clone(),
            });
            let child = self.create(options).await?;
            children.push((child, parent.configuration.workspace_instructions.clone()));
        }
        // Return every acknowledged child, even if cancellation stopped the batch
        // during creation. The delegate must checkpoint their results and remove them.
        if children.is_empty() {
            crate::check_cancel(&context.cancel)?;
        }
        Ok(children)
    }

    pub async fn create_session(
        self: &Arc<Self>,
        provider: Arc<dyn ChatProvider>,
        tools: Vec<Arc<dyn Tool>>,
        model: Option<String>,
        workspace: String,
        settings: Option<SessionSettings>,
        disabled_tools: Option<Vec<String>>,
    ) -> Result<Arc<Conversation>> {
        self.create_session_with_workspace(
            provider,
            tools,
            model,
            Some(workspace),
            settings,
            disabled_tools,
            false,
        )
        .await
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) async fn create_session_with_workspace(
        self: &Arc<Self>,
        provider: Arc<dyn ChatProvider>,
        tools: Vec<Arc<dyn Tool>>,
        model: Option<String>,
        workspace: Option<String>,
        settings: Option<SessionSettings>,
        mut disabled_tools: Option<Vec<String>>,
        temporary: bool,
    ) -> Result<Arc<Conversation>> {
        let defaults = self.library_configuration()?;
        let model = model.or(defaults.default_model).ok_or(Error::Invalid(
            "Select a model or configure a default model.",
        ))?;
        if !valid_model_id(&model) {
            return Err(Error::Invalid("Invalid model."));
        }
        let settings = settings.unwrap_or(defaults.settings);
        settings.validate()?;
        let workspace = match workspace {
            Some(path) => canonical_workspace(path).await?,
            None => String::new(),
        };
        let mut options = ConversationOptions::new(provider, model, workspace);
        options.tools = self.delegation_tools(options.provider.clone(), tools);
        options.settings = settings;
        // Explicit selections must match the current catalog. Inherited defaults, like
        // persisted session selections, retain names while tools are unavailable.
        if let Some(names) = &mut disabled_tools {
            normalize_explicit_tools(names, &options.tools)?;
        }
        options.metadata.temporary = temporary;
        options.metadata.disabled_tools = disabled_tools.unwrap_or(defaults.default_disabled_tools);
        self.create(options).await
    }
    pub async fn rename(&self, id: &str, title: String) -> Result<ConversationSnapshot> {
        self.get(id)?.rename(title).await
    }
    pub async fn select_model(&self, id: &str, model: String) -> Result<ConversationSnapshot> {
        if !valid_model_id(&model) {
            return Err(Error::Invalid("Invalid model."));
        }
        self.get(id)?
            .mutate_record(move |record| {
                set_record_model(record, model);
                Ok(())
            })
            .await
    }
    pub async fn select_workspace(
        &self,
        id: &str,
        workspace: String,
    ) -> Result<ConversationSnapshot> {
        let conversation = self.get(id)?;
        let workspace = canonical_workspace(workspace).await?;
        conversation
            .mutate_record(move |record| {
                if record.workspace_locked() {
                    return Err(Error::WorkspaceLocked);
                }
                record.workspace = workspace;
                record
                    .configuration
                    .as_mut()
                    .unwrap()
                    .workspace_instructions = None;
                record.provider_state = None;
                record.usage = None;
                Ok(())
            })
            .await
    }
    /// Cancel and settle the family before resetting context, preserving configuration
    /// and shared assets. Reservations also block already acquired handles.
    pub async fn clear(self: &Arc<Self>, id: &str) -> Result<ConversationSnapshot> {
        let (conversation, family, reservations) = {
            let catalog = self.catalog.lock().unwrap();
            if catalog.closed || catalog.blocks_sessions() {
                return Err(Error::Busy);
            }
            let conversation = catalog
                .conversations
                .get(id)
                .ok_or(Error::Invalid("Conversation not found."))?
                .clone();
            let ids = Self::deletion_family(&catalog, id);
            if ids.iter().any(|id| catalog.mutating.contains(id))
                || Self::delegation_owned(&catalog, &conversation)
            {
                return Err(Error::Busy);
            }
            let family: Vec<_> = ids
                .iter()
                .filter_map(|id| catalog.conversations.get(id).cloned())
                .collect();
            let reservations = family
                .iter()
                .map(|c| c.reserve_clear())
                .collect::<Result<Vec<_>>>()?;
            for session in &family {
                session.cancel_investigations();
                if let Some(op) = session.snapshot().operation {
                    session.cancel(&op.id);
                }
            }
            (conversation, family, reservations)
        };
        let manager = self.clone();
        // Own cancellation, settlement and persistence even if the caller disconnects.
        tokio::spawn(async move {
            for session in &family {
                session.settle_active().await;
            }
            let mut reservations = reservations;
            let task = {
                let catalog = manager.catalog.lock().unwrap();
                // Delegation creation already in flight may have inserted more children.
                // Parent settlement has awaited their executors; reserve survivors too.
                for id in Self::deletion_family(&catalog, &conversation.id) {
                    if !family.iter().any(|session| session.id == id)
                        && let Some(session) = catalog.conversations.get(&id)
                    {
                        reservations.push(session.reserve_idle()?);
                    }
                }
                conversation.start_clear(reservations)?
            };
            task.await.map_err(|_| Error::Internal)?
        })
        .await
        .map_err(|_| Error::Internal)?
    }
    pub async fn fork(
        self: &Arc<Self>,
        id: &str,
        provider: Arc<dyn ChatProvider>,
        tools: Vec<Arc<dyn Tool>>,
    ) -> Result<Arc<Conversation>> {
        self.fork_with_overrides(id, provider, tools, None).await
    }
    pub(crate) async fn fork_with_overrides(
        self: &Arc<Self>,
        id: &str,
        provider: Arc<dyn ChatProvider>,
        tools: Vec<Arc<dyn Tool>>,
        overrides: Option<ForkOverrides>,
    ) -> Result<Arc<Conversation>> {
        let mut record = {
            let mut catalog = self.catalog.lock().unwrap();
            if catalog.closed || catalog.blocks_sessions() || catalog.mutating.contains(id) {
                return Err(Error::Busy);
            }
            let record = catalog
                .conversations
                .get(id)
                .ok_or(Error::Invalid("Conversation not found."))?
                .fork_record()?;
            catalog.forking += 1;
            catalog.mutating.insert(record.id.clone());
            record
        };
        let manager = self.clone();
        tokio::spawn(async move {
            let fork_id = record.id.clone();
            let result = AssertUnwindSafe(async {
                let tools = manager.delegation_tools(provider.clone(), tools);
                if let Some(overrides) = overrides {
                    overrides.apply(&mut record, &tools).await?;
                }
                let mut options = ConversationOptions::new(
                    provider,
                    record.model.clone(),
                    record.workspace.clone(),
                );
                options.tools = tools;
                options.images = manager
                    .catalog
                    .lock()
                    .unwrap()
                    .images
                    .clone()
                    .map(|s| s as Arc<dyn ImageReader>);
                options.checkpoint = manager.store.clone().map(|s| s as Arc<dyn Checkpoint>);
                // Construction validates the merged settings and metadata before the first save.
                let conversation = Conversation::new(options, Some(record))?;
                manager.save_conversation(conversation).await
            })
            .catch_unwind()
            .await
            .unwrap_or(Err(Error::Internal));
            let mut catalog = manager.catalog.lock().unwrap();
            catalog.forking -= 1;
            catalog.mutating.remove(&fork_id);
            result
        })
        .await
        .map_err(|_| Error::Internal)?
    }

    /// Load project instructions only for the first accepted turn, then freeze them.
    /// The runner atomically accepts input and persists the snapshot before inference.
    pub async fn submit(&self, id: &str, text: String) -> Result<Submission> {
        self.submit_images(id, text, vec![]).await
    }
    pub async fn submit_images(
        &self,
        id: &str,
        text: String,
        images: Vec<ImageRef>,
    ) -> Result<Submission> {
        self.submit_attachments(id, text, images, vec![]).await
    }
    pub async fn submit_attachments(
        &self,
        id: &str,
        text: String,
        images: Vec<ImageRef>,
        file_ids: Vec<String>,
    ) -> Result<Submission> {
        self.submit_input(
            id,
            UserInput::new(text, images, file_ids),
            &CancellationToken::new(),
        )
        .await
    }
    pub(crate) async fn submit_input(
        &self,
        id: &str,
        input: UserInput<String>,
        cancel: &CancellationToken,
    ) -> Result<Submission> {
        if self.catalog.lock().unwrap().blocks_sessions() {
            return Err(Error::Busy);
        }
        let conversation = self.get(id)?;
        if conversation.busy() {
            return Err(Error::Busy);
        }
        self.check_delegation_owner(&conversation)?;
        let (input, target) = self
            .resolve_input(&conversation, input, None, cancel)
            .await?;
        let snapshot = conversation.snapshot();
        let instructions = if snapshot.configuration.instructions_frozen {
            None
        } else {
            crate::workspace_instructions::load(snapshot.workspace.clone()).await?
        };
        let catalog = self.catalog.lock().unwrap();
        if catalog.closed || catalog.blocks_sessions() {
            return Err(Error::Busy);
        }
        crate::check_cancel(cancel)?;
        conversation.submit_attachments_with_naming(
            input,
            instructions,
            !catalog.library_error && catalog.library.automatic_titles,
            Some(&snapshot.workspace),
            target.as_ref(),
        )
    }
    fn check_delegation_owner(&self, conversation: &Conversation) -> Result<()> {
        let catalog = self.catalog.lock().unwrap();
        if Self::delegation_owned(&catalog, conversation) {
            return Err(Error::Busy);
        }
        Ok(())
    }
    fn delegation_owned(catalog: &Catalog, conversation: &Conversation) -> bool {
        conversation.parent().is_some_and(|parent| {
            catalog
                .conversations
                .get(&parent.session_id)
                .is_some_and(|owner| {
                    owner
                        .snapshot()
                        .operation
                        .is_some_and(|op| op.id == parent.operation_id && op.state.active())
                })
        })
    }
    pub(crate) async fn investigate(
        &self,
        id: &str,
        quote: &str,
        query: &str,
        caller: tokio_util::sync::CancellationToken,
    ) -> Result<InvestigationAnswer> {
        let conversation = self.get(id)?;
        let account = {
            let catalog = self.catalog.lock().unwrap();
            if catalog.closed {
                return Err(Error::Closed);
            }
            if catalog.credential_edit.is_some() {
                return Err(Error::Busy);
            }
            catalog.investigation_epoch.clone()
        };
        tokio::select! { biased;
            _ = caller.cancelled() => Err(Error::Cancelled),
            result = conversation.investigate_with_references(quote, query, account) => result,
        }
    }
    pub fn compact(&self, id: &str) -> Result<Submission> {
        self.check_delegation_owner(self.get(id)?.as_ref())?;
        let catalog = self.catalog.lock().unwrap();
        if catalog.closed || catalog.blocks_sessions() {
            return Err(Error::Busy);
        }
        catalog
            .conversations
            .get(id)
            .ok_or(Error::Invalid("Conversation not found."))?
            .compact()
    }
    pub fn steer(&self, id: &str, operation_id: &str, text: String) -> Result<String> {
        self.steer_images(id, operation_id, text, vec![])
    }
    pub fn steer_images(
        &self,
        id: &str,
        operation_id: &str,
        text: String,
        images: Vec<ImageRef>,
    ) -> Result<String> {
        self.get(id)?.steer_images(operation_id, text, images)
    }
    pub async fn steer_attachments(
        &self,
        id: &str,
        operation_id: &str,
        text: String,
        images: Vec<ImageRef>,
        file_ids: Vec<String>,
    ) -> Result<String> {
        self.steer_input(
            id,
            operation_id,
            UserInput::new(text, images, file_ids),
            &CancellationToken::new(),
        )
        .await
    }
    pub(crate) async fn steer_input(
        &self,
        id: &str,
        operation_id: &str,
        input: UserInput<String>,
        cancel: &CancellationToken,
    ) -> Result<String> {
        let conversation = self.get(id)?;
        let (input, target) = self
            .resolve_input(&conversation, input, Some(operation_id), cancel)
            .await?;
        crate::check_cancel(cancel)?;
        self.get(id)?
            .steer_attachments(operation_id, input, target.as_ref())
    }
    pub async fn cancel_pending_input(
        &self,
        id: &str,
        operation_id: &str,
        message_id: &str,
    ) -> Result<bool> {
        self.get(id)?
            .cancel_pending_input(operation_id, message_id)
            .await
    }
    async fn resolve_input(
        &self,
        conversation: &Conversation,
        input: UserInput<String>,
        operation: Option<&str>,
        cancel: &CancellationToken,
    ) -> Result<(UserInput<FileRef>, Option<AudioTarget>)> {
        let target = conversation.audio_target(operation, &input.audio, cancel)?;
        let files = tokio::select! { biased;
            _ = cancel.cancelled() => return Err(Error::Cancelled),
            files = self.resolve_files(&conversation.id, input.files) => files?,
        };
        if let Some(target) = &target {
            validate_message_input(
                &input.text,
                &input.images,
                &files,
                &input.audio,
                &input.paste_ranges,
            )?;
            conversation.check_audio_target(target).await?;
        }
        Ok((
            UserInput {
                text: input.text,
                images: input.images,
                files,
                audio: input.audio,
                paste_ranges: input.paste_ranges,
            },
            target,
        ))
    }
    async fn resolve_files(&self, id: &str, ids: Vec<String>) -> Result<Vec<FileRef>> {
        if ids.is_empty() {
            return Ok(vec![]);
        }
        let resources = self.get(id)?.resources();
        if ids.len() > MAX_MESSAGE_FILES
            || ids.iter().any(|id| {
                !resources
                    .iter()
                    .any(|r| r.id == *id && r.kind == ResourceKind::File && r.call_id.is_empty())
            })
        {
            return Err(Error::Invalid("File is not owned by this conversation."));
        }
        let store = self
            .catalog
            .lock()
            .unwrap()
            .files
            .clone()
            .ok_or(Error::Invalid("File storage is unavailable."))?;
        store.resolve(ids).await
    }
    pub(crate) fn attach_files(&self, files: Arc<crate::files::FileStore>) {
        let mut catalog = self.catalog.lock().unwrap();
        for conversation in catalog.conversations.values() {
            conversation.attach_audio(files.clone());
        }
        catalog.files = Some(files);
    }
    fn file_upload_store(&self, id: &str) -> Result<Arc<crate::files::FileStore>> {
        self.get(id)?;
        let c = self.catalog.lock().unwrap();
        if c.closed || c.blocks_sessions() || c.mutating.contains(id) {
            return Err(Error::Busy);
        }
        c.files
            .clone()
            .ok_or(Error::Invalid("File storage is unavailable."))
    }
    pub async fn upload_file(
        self: &Arc<Self>,
        id: &str,
        name: String,
        bytes: Vec<u8>,
    ) -> Result<FileRef> {
        let files = self.file_upload_store(id)?;
        let asset_id = new_id();
        let prepared = files
            .prepare(id.to_owned(), asset_id.clone(), name, bytes)
            .await?;
        self.store_upload(id, asset_id, files, prepared).await
    }
    pub(crate) async fn upload_video(
        &self,
        id: &str,
        name: String,
        chunks: impl futures_util::Stream<Item = Result<bytes::Bytes>>,
    ) -> Result<FileRef> {
        let files = self.file_upload_store(id)?;
        let asset_id = new_id();
        let prepared = files
            .prepare_video(id.to_owned(), asset_id.clone(), name, chunks)
            .await?;
        self.store_upload(id, asset_id, files, prepared).await
    }
    async fn store_upload(
        &self,
        id: &str,
        asset_id: String,
        files: Arc<crate::files::FileStore>,
        prepared: crate::files::PreparedFile,
    ) -> Result<FileRef> {
        let conversation = self.get(id)?;
        let resource = ResourceRef {
            id: asset_id,
            call_id: String::new(),
            kind: ResourceKind::File,
        };
        conversation
            .store_resource(resource, async move { files.put_prepared(prepared).await })
            .await
    }
    pub async fn update_settings(
        &self,
        id: &str,
        settings: SessionSettings,
    ) -> Result<ConversationSnapshot> {
        self.get(id)?.update_settings(settings).await
    }
    pub async fn update_auto_approve(&self, id: &str, auto_approve: bool) -> Result<bool> {
        self.get(id)?.update_auto_approve(auto_approve).await
    }
    /// Read-only observers keep access during catalog reservations, until actual removal.
    /// Do not expose a Conversation handle here: get() remains mutation-guarded.
    pub fn snapshot(&self, id: &str) -> Result<ConversationSnapshot> {
        let catalog = self.catalog.lock().unwrap();
        if catalog.closed {
            return Err(Error::Closed);
        }
        Ok(catalog
            .conversations
            .get(id)
            .ok_or(Error::ConversationNotFound)?
            .snapshot())
    }
    pub(crate) fn conversation_workspace(&self, id: &str) -> Result<String> {
        let catalog = self.catalog.lock().unwrap();
        if catalog.closed {
            return Err(Error::Closed);
        }
        Ok(catalog
            .conversations
            .get(id)
            .ok_or(Error::ConversationNotFound)?
            .workspace())
    }
    pub fn sync(&self, id: &str, cursor: SyncCursor<'_>) -> Result<ConversationSync> {
        let catalog = self.catalog.lock().unwrap();
        if catalog.closed {
            return Err(Error::Closed);
        }
        catalog
            .conversations
            .get(id)
            .ok_or(Error::ConversationNotFound)?
            .sync(cursor)
    }
    pub fn observe(&self, id: &str) -> Result<(ConversationSnapshot, EventReceiver)> {
        let catalog = self.catalog.lock().unwrap();
        if catalog.closed {
            return Err(Error::Closed);
        }
        Ok(catalog
            .conversations
            .get(id)
            .ok_or(Error::ConversationNotFound)?
            .subscribe())
    }
    pub fn get(&self, id: &str) -> Result<Arc<Conversation>> {
        let c = self.catalog.lock().unwrap();
        if c.closed {
            return Err(Error::Closed);
        }
        if c.mutating.contains(id) {
            return Err(Error::Busy);
        }
        c.conversations
            .get(id)
            .cloned()
            .ok_or(Error::ConversationNotFound)
    }
    pub fn native(&self) -> Arc<crate::native::NativeHub> {
        self.catalog.lock().unwrap().native.clone()
    }
    pub(crate) fn attach_native(&self, native: Arc<crate::native::NativeHub>) {
        native.attach_changes(&self.changes);
        self.catalog.lock().unwrap().native = native;
    }
    pub(crate) fn bind_remote_desktop(&self, id: &str) -> Result<()> {
        let conversation = self.get(id)?;
        if conversation.busy() {
            return Err(Error::Busy);
        }
        let metadata = conversation.summary().metadata;
        if metadata.parent.is_none() && metadata.tool_enabled("take_screenshot") {
            self.native().bind_remote(id)?;
        }
        Ok(())
    }
    pub fn desktop_permission(&self, id: &str) -> Result<crate::native::DesktopPermission> {
        self.get(id)?;
        Ok(self.native().permission(id))
    }
    pub fn set_desktop_permission(
        &self,
        id: &str,
        permission: crate::native::DesktopPermission,
    ) -> Result<crate::native::DesktopPermission> {
        self.get(id)?;
        let native = self.native();
        native.set_permission(id, permission)?;
        Ok(native.permission(id))
    }
    pub(crate) fn attach_images(&self, images: Arc<crate::images::ImageStore>) {
        let mut c = self.catalog.lock().unwrap();
        for conversation in c.conversations.values() {
            conversation.attach_images(images.clone());
        }
        c.images = Some(images);
    }
    pub async fn upload_image(
        self: &Arc<Self>,
        id: &str,
        name: String,
        bytes: Vec<u8>,
    ) -> Result<ImageRef> {
        self.get(id)?;
        let images = {
            let c = self.catalog.lock().unwrap();
            if c.closed || c.blocks_sessions() || c.mutating.contains(id) {
                return Err(Error::Busy);
            }
            c.images
                .clone()
                .ok_or(Error::Invalid("Image storage is unavailable."))?
        };
        let asset_id = new_id();
        let prepared = images.prepare(asset_id.clone(), name, bytes).await?;
        let conversation = self.get(id)?;
        let resource = ResourceRef {
            id: asset_id,
            call_id: String::new(),
            kind: ResourceKind::Image,
        };
        // Validate before checkpointing ownership. Once storage starts, retain the
        // reservation on uncertain failures and keep deletion blocked until it settles.
        conversation
            .store_resource(resource, async move { images.put_prepared(prepared).await })
            .await
    }
    pub async fn release_image(self: &Arc<Self>, id: &str, asset: &str) -> Result<()> {
        if !valid_id(asset) {
            return Err(Error::Invalid("Invalid image ID."));
        }
        let conversation = self.get(id)?;
        {
            let mut c = self.catalog.lock().unwrap();
            if c.closed || c.forking > 0 || c.mutating.contains(id) || conversation.busy() {
                return Err(Error::Busy);
            }
            c.mutating.insert(id.into());
        }
        let manager = self.clone();
        let id = id.to_owned();
        let asset = asset.to_owned();
        tokio::spawn(async move{
            let remove=asset.clone();let result=async{conversation.mutate_record(move|record|{
                if record.messages.iter().chain(&record.pending_input).any(|message| {
                    message.images().iter().any(|i| i.id == remove) || matches!(message,
                        Message::Tool { details: Some(ToolDetails::ShownImage { image } | ToolDetails::FileInspection { image }), .. } if image.id == remove)
                }) {
                    return Err(Error::Invalid("Images in conversation history cannot be removed independently. Delete the conversation instead."));
                }
                let before=record.resources.len();record.resources.retain(|r|!(r.id==remove&&r.kind==ResourceKind::Image&&r.call_id.is_empty()));if before==record.resources.len(){return Err(Error::Invalid("Unused uploaded image not found."));}Ok(())
            }).await?;
            let images={let c=manager.catalog.lock().unwrap();if !c.unreadable.is_empty()||c.conversations.values().any(|conv|conv.owned_resources().iter().any(|r|r.id==asset)){None}else{c.images.clone()}};
            if let Some(images)=images{images.delete(vec![asset]).await?;}Ok(())}.await;
            manager.catalog.lock().unwrap().mutating.remove(&id);result
        }).await.map_err(|_|Error::Internal)?
    }
    pub async fn read_image(&self, id: &str) -> Result<ImageData> {
        let images = {
            let c = self.catalog.lock().unwrap();
            if c.closed
                || !c
                    .conversations
                    .values()
                    .any(|conv| conv.has_public_image(id))
            {
                return Err(Error::Invalid(
                    "Image is not referenced by an available conversation.",
                ));
            }
            c.images
                .clone()
                .ok_or(Error::Invalid("Image storage is unavailable."))?
        };
        images.read(id).await
    }
    pub(crate) fn attach_logs(&self, logs: Arc<crate::shell_logs::ShellLogStore>) {
        self.catalog.lock().unwrap().logs = Some(logs);
    }
    pub async fn read_log(
        &self,
        id: &str,
        offset: u64,
        max_bytes: usize,
    ) -> Result<crate::shell_logs::LogChunk> {
        let logs = {
            let catalog = self.catalog.lock().unwrap();
            if catalog.closed
                || !catalog.conversations.values().any(|c| {
                    c.resources()
                        .iter()
                        .any(|r| r.id == id && r.kind == ResourceKind::ShellLog)
                })
            {
                return Err(Error::Invalid(
                    "Log is not referenced by an available conversation.",
                ));
            }
            catalog
                .logs
                .clone()
                .ok_or(Error::Invalid("Shell log storage is unavailable."))?
        };
        logs.read(id, offset, max_bytes).await
    }
    pub fn unreadable_sessions(&self) -> Vec<String> {
        let catalog = self.catalog.lock().unwrap();
        let mut ids: Vec<_> = catalog
            .unreadable
            .iter()
            .chain(
                catalog
                    .deletions
                    .keys()
                    .filter(|id| !catalog.conversations.contains_key(*id)),
            )
            .cloned()
            .collect();
        ids.sort();
        ids.dedup();
        ids
    }
    pub fn summaries(&self) -> Result<Vec<ConversationSummary>> {
        let c = self.catalog.lock().unwrap();
        if c.closed {
            return Err(Error::Invalid("Agent manager is closed."));
        }
        let mut result: Vec<_> = c.history().map(|c| c.summary()).collect();
        result.sort_by_key(|s| {
            (
                c.library
                    .order
                    .iter()
                    .position(|id| id == &s.id)
                    .unwrap_or(usize::MAX),
                s.id.clone(),
            )
        });
        Ok(result)
    }
    pub fn list(&self) -> Result<Vec<ConversationSnapshot>> {
        let c = self.catalog.lock().unwrap();
        if c.closed {
            return Err(Error::Invalid("Agent manager is closed."));
        }
        let mut result: Vec<_> = c.history().map(|c| c.snapshot()).collect();
        result.sort_by_key(|s| {
            (
                c.library
                    .order
                    .iter()
                    .position(|id| id == &s.id)
                    .unwrap_or(usize::MAX),
                s.id.clone(),
            )
        });
        Ok(result)
    }
    fn deletion_family(catalog: &Catalog, id: &str) -> Vec<String> {
        let mut ids = vec![id.to_owned()];
        let mut seen = HashSet::from([id.to_owned()]);
        let mut index = 0;
        while index < ids.len() {
            let parent_id = ids[index].clone();
            for child in catalog.conversations.values() {
                if child.parent().is_some_and(|p| p.session_id == parent_id)
                    && seen.insert(child.id.clone())
                {
                    ids.push(child.id.clone());
                }
            }
            for manifest in catalog.deletions.values() {
                if manifest.parent_id.as_deref() == Some(&parent_id)
                    && seen.insert(manifest.id.clone())
                {
                    ids.push(manifest.id.clone());
                }
            }
            index += 1;
        }
        ids
    }
    pub async fn delete(&self, id: &str) -> Result<()> {
        self.delete_session(id, None, false).await
    }
    pub(crate) async fn discard_temporary(&self, id: &str) -> Result<()> {
        self.delete_session(id, None, true).await
    }
    pub(crate) async fn delete_returned_child(
        &self,
        id: &str,
        parent_id: &str,
        call_id: &str,
    ) -> Result<()> {
        self.delete_session(id, Some((parent_id, call_id)), false)
            .await
    }
    async fn delete_session(
        &self,
        id: &str,
        returned_child: Option<(&str, &str)>,
        temporary_only: bool,
    ) -> Result<()> {
        let (mut reserved, mut conversations) = {
            let mut catalog = self.catalog.lock().unwrap();
            // Provider removal preserves affected child records too. Their results
            // are already checkpointed by the parent; do not turn cleanup into failure.
            if returned_child.is_some() && catalog.disconnecting_sessions.contains(id) {
                return Ok(());
            }
            // Explicit deletion already owns cleanup, or has finished it.
            if returned_child.is_some()
                && (catalog.mutating.contains(id) || !catalog.conversations.contains_key(id))
            {
                return Ok(());
            }
            let ids = Self::deletion_family(&catalog, id);
            if catalog.closed
                || (catalog.blocks_sessions() && returned_child.is_none())
                || catalog.forking > 0
                || ids.iter().any(|id| catalog.mutating.contains(id))
            {
                return Err(Error::Busy);
            }
            if !catalog.conversations.contains_key(id)
                && !catalog.unreadable.contains(id)
                && !catalog.deletions.contains_key(id)
            {
                return Err(Error::Invalid("Conversation not found."));
            }
            // Do not unlink a transcript if its membership is already known to be unwritable.
            if catalog.library_error && catalog.may_have_folder_membership(id) {
                return Err(Error::Storage);
            }
            let mut conversations = Vec::new();
            for session_id in &ids {
                if let Some(conversation) = catalog.conversations.get(session_id) {
                    if conversation
                        .parent()
                        .is_some_and(|p| catalog.mutating.contains(&p.session_id))
                    {
                        return Err(Error::Busy);
                    }
                    if let Some((parent_id, call_id)) = returned_child {
                        // A failed deletion must never turn into an automatic delegate retry.
                        if conversation.disposed() || catalog.deletions.contains_key(session_id) {
                            return Err(Error::Storage);
                        }
                        let snapshot = conversation.snapshot();
                        if !snapshot
                            .metadata
                            .parent
                            .is_some_and(|p| p.session_id == parent_id && p.tool_call_id == call_id)
                            // A child cancelled during creation has no operation to settle.
                            || snapshot.operation.is_some_and(|op| op.state.active())
                        {
                            return Err(Error::Busy);
                        }
                    }
                    let reservation = conversation.reserve_delete()?;
                    // A promotion may have committed even if the client lost its reply.
                    // Check under the reservation, never before acquiring it.
                    if temporary_only && !conversation.temporary() {
                        return Err(Error::Busy);
                    }
                    conversations.push((conversation.clone(), reservation));
                }
            }
            let reserved: HashSet<_> = ids.into_iter().collect();
            catalog.mutating.extend(reserved.iter().cloned());
            for (conversation, _) in &conversations {
                conversation.cancel_investigations();
                if let Some(op) = conversation.snapshot().operation {
                    conversation.cancel(&op.id);
                }
            }
            (reserved, conversations)
        };
        let manager = self.clone();
        let id = id.to_owned();
        // Own cancellation, settlement, persistence, publication and reservation release.
        // Dropping an embedded caller's future only detaches its receipt.
        tokio::spawn(async move {
            let result = AssertUnwindSafe(async {
                for (conversation, _) in &conversations {
                    conversation.settle_active().await;
                }
                let sessions = {
                    let mut catalog = manager.catalog.lock().unwrap();
                    // Parent settlement awaited delegation executors, including a child
                    // whose creation was in flight when cancellation arrived.
                    let ids = Self::deletion_family(&catalog, &id);
                    for session_id in &ids {
                        if !reserved.contains(session_id) {
                            if catalog.mutating.contains(session_id) {
                                return Err(Error::Busy);
                            }
                            if let Some(conversation) = catalog.conversations.get(session_id) {
                                if conversation.busy() {
                                    return Err(Error::Busy);
                                }
                                conversations
                                    .push((conversation.clone(), conversation.reserve_delete()?));
                            }
                            reserved.insert(session_id.clone());
                            catalog.mutating.insert(session_id.clone());
                        }
                    }
                    for (_, reservation) in conversations.drain(..) {
                        reservation.dispose()?;
                    }
                    let mut sessions = Vec::with_capacity(ids.len());
                    // Leaves first: retain the parent for inspection on storage failure.
                    for session_id in ids.into_iter().rev() {
                        let manifest = if let Some(manifest) = catalog.deletions.get(&session_id) {
                            // Existing durable intent is immutable on an explicit retry.
                            manifest.clone()
                        } else {
                            let conversation = catalog.conversations.get(&session_id);
                            let mut resources =
                                conversation.map_or_else(Vec::new, |c| c.owned_resources());
                            for resource in &mut resources {
                                resource.call_id.clear();
                            }
                            DeletionManifest {
                                id: session_id.clone(),
                                parent_id: conversation
                                    .and_then(|c| c.parent())
                                    .map(|p| p.session_id),
                                resources,
                            }
                        };
                        catalog.deletions.insert(session_id, manifest.clone());
                        sessions.push(manifest);
                    }
                    sessions
                };
                for manifest in sessions {
                    manager.delete_reserved_session(manifest).await?;
                }
                Ok(())
            })
            .catch_unwind()
            .await
            .unwrap_or(Err(Error::Internal));
            // Includes reservations for children discovered after cancellation.
            drop(conversations);
            let mut catalog = manager.catalog.lock().unwrap();
            for id in reserved {
                catalog.mutating.remove(&id);
            }
            result
        })
        .await
        .map_err(|_| Error::Internal)?
    }
    async fn delete_reserved_session(&self, manifest: DeletionManifest) -> Result<()> {
        let id = &manifest.id;
        if let Some(store) = &self.store {
            store.prepare_delete(manifest.clone()).await?;
            // On an uncertain error keep both the disposed session and manifest.
            // Only another explicit delete may confirm a missing transcript.
            store.delete(id.clone()).await?;
        }
        if manifest.parent_id.is_none() {
            self.remove_folder_member(id).await?;
        }
        let cleanup = {
            let mut catalog = self.catalog.lock().unwrap();
            catalog.conversations.remove(id);
            catalog.uncertain_creations.remove(id);
            catalog.native.remove_session(id);
            catalog.unreadable.remove(id);
            self.changes.remove(id);
            let referenced: HashSet<_> = catalog
                .conversations
                .values()
                .flat_map(|c| c.owned_resources().into_iter().map(|r| r.id))
                .collect();
            if catalog.unreadable.is_empty() {
                let unreferenced: Vec<_> = manifest
                    .resources
                    .iter()
                    .filter(|r| !referenced.contains(&r.id))
                    .cloned()
                    .collect();
                // An unacknowledged fork may not exist on disk. Its references
                // protect assets in process, but cannot retire durable cleanup intent.
                let uncertain: HashSet<_> = catalog
                    .uncertain_creations
                    .iter()
                    .filter_map(|id| catalog.conversations.get(id))
                    .flat_map(|c| c.owned_resources().into_iter().map(|r| r.id))
                    .collect();
                let can_complete = manifest
                    .resources
                    .iter()
                    .all(|r| !uncertain.contains(&r.id));
                Some((
                    catalog.logs.clone(),
                    catalog.images.clone(),
                    catalog.files.clone(),
                    unreferenced,
                    can_complete,
                ))
            } else {
                None
            }
        };
        if let Some((logs, images, files, resources, can_complete)) = cleanup {
            if resources.iter().any(|r| match r.kind {
                ResourceKind::ShellLog => logs.is_none(),
                ResourceKind::Image => images.is_none(),
                ResourceKind::File => files.is_none(),
            }) {
                // Embedded managers may attach storage later. Never lose the manifest.
                return Ok(());
            }
            let logs_result = if let Some(logs) = logs {
                logs.delete(
                    resources
                        .iter()
                        .filter(|r| r.kind == ResourceKind::ShellLog)
                        .map(|r| r.id.clone())
                        .collect(),
                )
                .await
            } else {
                Ok(())
            };
            let file_result = if let Some(files) = files {
                files
                    .delete(
                        resources
                            .iter()
                            .filter(|r| r.kind == ResourceKind::File)
                            .map(|r| r.id.clone())
                            .collect(),
                    )
                    .await
            } else {
                Ok(())
            };
            let image_result = if let Some(images) = images {
                images
                    .delete(
                        resources
                            .into_iter()
                            .filter(|r| r.kind == ResourceKind::Image)
                            .map(|r| r.id)
                            .collect(),
                    )
                    .await
            } else {
                Ok(())
            };
            logs_result.and(image_result).and(file_result)?;
            if !can_complete {
                return Ok(());
            }
            if let Some(store) = &self.store {
                store.complete_delete(id.clone()).await?;
            }
            self.catalog.lock().unwrap().deletions.remove(id);
            self.changes.catalog_changed();
        }
        // Unreadable records retain unknown references. Keep the manifest for a
        // later explicit deletion after the user repairs/removes those records.
        Ok(())
    }
    pub async fn close(&self) -> Result<()> {
        {
            let mut c = self.catalog.lock().unwrap();
            if c.closed {
                return Err(Error::Invalid("Agent manager is closed."));
            }
            if c.forking > 0
                || c.credential_edit.is_some()
                || c.library_busy
                || !c.mutating.is_empty()
                || c.conversations.values().any(|c| c.busy())
            {
                return Err(Error::Invalid(
                    "Stop and await active conversations/catalog operations before closing the manager.",
                ));
            }
            // Holding the catalog lock excludes catalog operations. dispose also atomically excludes submissions through retained references.
            for conversation in c.conversations.values() {
                conversation.dispose()?;
            }
            c.closed = true;
        }
        if let Some(store) = &self.store {
            store.close().await?;
        }
        Ok(())
    }
    pub async fn cancel_and_wait(&self) -> Result<()> {
        {
            let mut c = self.catalog.lock().unwrap();
            std::mem::take(&mut c.investigation_epoch).cancel();
            if let Some(cancel) = &c.connection_cancel {
                cancel.cancel();
            }
        }
        while self.catalog.lock().unwrap().credential_edit.is_some() {
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }

        let conversations: Vec<_> = self
            .catalog
            .lock()
            .unwrap()
            .conversations
            .values()
            .cloned()
            .collect();
        for conversation in &conversations {
            if let Some(op) = conversation.snapshot().operation {
                conversation.cancel(&op.id);
            }
        }
        for conversation in conversations {
            let (_, mut events) = conversation.subscribe();
            while conversation.busy() {
                if events.recv().await.is_err() {
                    events = conversation.subscribe().1;
                }
            }
        }
        Ok(())
    }
}
