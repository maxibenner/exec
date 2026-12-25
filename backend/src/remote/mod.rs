mod crypto;
mod direct;
mod tunnel;
use crate::{Error, Result, core::valid_id};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::Arc,
    time::{SystemTime, UNIX_EPOCH},
};
use tokio::sync::{Mutex, Semaphore, watch};

const MAX_CLIENTS: usize = 4;

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Device {
    id: String,
    name: String,
    public_key: String,
}
#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Configuration {
    private_key: String,
    host_token: String,
    relay: String,
    enabled: bool,
    local_development: bool,
    devices: Vec<Device>,
}
struct Invitation {
    secret: String,
    expires: u64,
}
#[derive(Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
enum ConnectionStatus {
    Disconnected,
    Connecting,
    Connected,
    RelayNotFound,
}
struct State {
    config: Configuration,
    invitation: Option<Invitation>,
    connection: ConnectionStatus,
}
pub(crate) struct RemoteAccess {
    path: PathBuf,
    state: Mutex<State>,
    // Only relay configuration changes invalidate the shared host transport.
    revision: watch::Sender<u64>,
    authorization_revision: watch::Sender<u64>,
    // Socket tasks only await these transactions; dropping that waiter cannot
    // release the state lock while its blocking atomic write is still running.
    transactions: tokio_util::task::TaskTracker,
    // Disconnected hellos must not accumulate tasks behind a stalled write.
    authorization_slots: Arc<Semaphore>,
    // Accepted uploads can outlive a disconnected session.
    upload_slots: Arc<Semaphore>,
    #[cfg(test)]
    write_pause: std::sync::Mutex<Option<Arc<WritePause>>>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct Configure {
    relay: String,
    enabled: bool,
    local_development: bool,
}
fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
fn random() -> String {
    let mut bytes = [0u8; 32];
    rand::rngs::OsRng.fill_bytes(&mut bytes);
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}
fn route(token: &str) -> String {
    format!("{:x}", Sha256::digest(token.as_bytes()))
}
fn validate_device_name(name: &str) -> Result<()> {
    if name.is_empty() || name.len() > 80 || name.chars().any(char::is_control) {
        return Err(Error::Invalid("Invalid device name."));
    }
    Ok(())
}
pub(crate) fn validate_relay(value: &str, local: bool) -> Result<()> {
    let url =
        reqwest::Url::parse(value).map_err(|_| Error::Invalid("Enter a relay WebSocket URL."))?;
    if url.host_str().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || url.path() != "/"
    {
        return Err(Error::Invalid(
            "Relay URL must contain only a scheme, host and optional port.",
        ));
    }
    let private_host = url.host_str().is_some_and(|h| {
        h == "localhost"
            || h.parse::<std::net::IpAddr>().is_ok_and(|ip| match ip {
                std::net::IpAddr::V4(ip) => ip.is_loopback() || ip.is_private(),
                std::net::IpAddr::V6(ip) => ip.is_loopback() || ip.is_unique_local(),
            })
    });
    if url.scheme() != "wss" && !(local && url.scheme() == "ws" && private_host) {
        return Err(Error::Invalid(
            "Use wss://, or explicitly enable local development for a private-network ws:// relay.",
        ));
    }
    Ok(())
}
impl RemoteAccess {
    pub(crate) async fn load(profile: &Path) -> Result<Arc<Self>> {
        let path = profile.join("remote.json");
        let config = match std::fs::symlink_metadata(&path) {
            Ok(metadata) => {
                // SAFETY: getuid has no preconditions.
                if !metadata.is_file()
                    || metadata.uid() != unsafe { libc::getuid() }
                    || metadata.mode() & 0o077 != 0
                    || metadata.len() > 65536
                {
                    return Err(Error::Storage);
                }
                let config: Configuration =
                    serde_json::from_slice(&std::fs::read(&path)?).map_err(|_| Error::Storage)?;
                crypto::public_key(&config.private_key)?;
                if !config.relay.is_empty() {
                    validate_relay(&config.relay, config.local_development)?;
                }
                config
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                let (private_key, _) = crypto::keypair();
                Configuration {
                    private_key,
                    host_token: random(),
                    relay: String::new(),
                    enabled: false,
                    local_development: false,
                    devices: vec![],
                }
            }
            Err(e) => return Err(e.into()),
        };
        let (revision, _) = watch::channel(0);
        let (authorization_revision, _) = watch::channel(0);
        Ok(Arc::new(Self {
            path,
            state: Mutex::new(State {
                config,
                invitation: None,
                connection: ConnectionStatus::Disconnected,
            }),
            revision,
            authorization_revision,
            transactions: tokio_util::task::TaskTracker::new(),
            authorization_slots: Arc::new(Semaphore::new(MAX_CLIENTS)),
            upload_slots: Arc::new(Semaphore::new(MAX_CLIENTS)),
            #[cfg(test)]
            write_pause: std::sync::Mutex::new(None),
        }))
    }
    async fn persist(&self, config: &Configuration) -> Result<()> {
        let path = self.path.clone();
        let data = serde_json::to_vec(config).map_err(|_| Error::Storage)?;
        #[cfg(test)]
        let pause = self.write_pause.lock().unwrap().take();
        tokio::task::spawn_blocking(move || -> Result<()> {
            use std::io::Write;
            let temporary = path.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
            let result = (|| {
                let mut file = std::fs::OpenOptions::new()
                    .write(true)
                    .create_new(true)
                    .mode(0o600)
                    .open(&temporary)?;
                file.write_all(&data)?;
                file.sync_all()?;
                #[cfg(test)]
                if let Some(pause) = pause {
                    pause.wait();
                }
                std::fs::rename(&temporary, &path)?;
                std::fs::File::open(path.parent().ok_or(Error::Storage)?)?.sync_all()?;
                Ok(())
            })();
            if result.is_err() {
                let _ = std::fs::remove_file(&temporary);
            }
            result
        })
        .await
        .map_err(|_| Error::Storage)?
    }
    pub(crate) async fn status(&self) -> Value {
        let state = self.state.lock().await;
        json!({"enabled":state.config.enabled,"relay":state.config.relay,"localDevelopment":state.config.local_development,
            "connected":state.config.enabled && state.connection == ConnectionStatus::Connected,
            "connectionStatus":if state.config.enabled { state.connection } else { ConnectionStatus::Disconnected },
            "invitationActive":state.config.enabled && state.invitation.as_ref().is_some_and(|invitation| invitation.expires > now()),
            "devices":state.config.devices.iter().map(|d| json!({"id":d.id,"name":d.name})).collect::<Vec<_>>()})
    }
    pub(crate) async fn configure(self: &Arc<Self>, input: Configure) -> Result<()> {
        if input.enabled || !input.relay.is_empty() {
            validate_relay(&input.relay, input.local_development)?;
        }
        let remote = self.clone();
        self.transactions
            .spawn(async move {
                let mut state = remote.state.lock().await;
                let mut config = state.config.clone();
                config.relay = input.relay.trim_end_matches('/').to_owned();
                config.enabled = input.enabled;
                config.local_development = input.local_development;
                remote.persist(&config).await?;
                state.connection = if config.enabled {
                    ConnectionStatus::Connecting
                } else {
                    ConnectionStatus::Disconnected
                };
                state.config = config;
                state.invitation = None;
                remote.revision.send_modify(|r| *r += 1);
                remote.authorization_revision.send_modify(|r| *r += 1);
                Ok(())
            })
            .await
            .map_err(|_| Error::Storage)?
    }
    pub(crate) async fn invite(&self) -> Result<Value> {
        let mut state = self.state.lock().await;
        if !state.config.enabled {
            return Err(Error::Invalid("Enable remote access first."));
        }
        let secret = random();
        let expires = now() + 300;
        let value = json!({"version":1,"relay":state.config.relay,"route":route(&state.config.host_token),
            "hostKey":crypto::public_key(&state.config.private_key)?,"secret":secret,"expires":expires,"localDevelopment":state.config.local_development});
        state.invitation = Some(Invitation { secret, expires });
        Ok(value)
    }
    pub(crate) async fn revoke(self: &Arc<Self>, id: &str) -> Result<()> {
        let remote = self.clone();
        let id = id.to_owned();
        self.transactions
            .spawn(async move {
                let mut state = remote.state.lock().await;
                let mut config = state.config.clone();
                config.devices.retain(|d| d.id != id);
                remote.persist(&config).await?;
                state.config = config;
                remote.authorization_revision.send_modify(|r| *r += 1);
                Ok(())
            })
            .await
            .map_err(|_| Error::Storage)?
    }
    async fn authorize_device(
        self: &Arc<Self>,
        public: &str,
        invitation: Option<&str>,
        name: &str,
    ) -> Result<String> {
        // Admit before spawning or waiting for state. The transaction, not its
        // socket waiter, owns capacity until validation/persistence has settled.
        let permit = self
            .authorization_slots
            .clone()
            .try_acquire_owned()
            .map_err(|_| Error::Busy)?;
        let remote = self.clone();
        let public = public.to_owned();
        let invitation = invitation.map(str::to_owned);
        let name = name.to_owned();
        self.transactions
            .spawn(async move {
                let _permit = permit;
                remote
                    .accept_device(&public, invitation.as_deref(), &name)
                    .await
            })
            .await
            .map_err(|_| Error::Storage)?
    }
    async fn accept_device(
        &self,
        public: &str,
        invitation: Option<&str>,
        name: &str,
    ) -> Result<String> {
        // This tracked task owns validation, invitation consumption, the write,
        // and memory settlement under one lock, independent of socket lifetime.
        let mut state = self.state.lock().await;
        if !state.config.enabled {
            return Err(Error::Invalid("Remote access is disabled."));
        }
        if let Some(index) = state
            .config
            .devices
            .iter()
            .position(|d| d.public_key == public)
        {
            let device = &state.config.devices[index];
            let id = device.id.clone();
            if device.name != name {
                validate_device_name(name)?;
                let mut config = state.config.clone();
                config.devices[index].name = name.into();
                self.persist(&config).await?;
                state.config = config;
            }
            return Ok(id);
        }
        let invitation = invitation.ok_or(Error::Invalid("Pair this device again."))?;
        let valid = state.invitation.as_ref().is_some_and(|i| {
            i.expires > now() && {
                let key = ring::hmac::Key::new(ring::hmac::HMAC_SHA256, i.secret.as_bytes());
                let tag = ring::hmac::sign(&key, b"pair");
                ring::hmac::verify(
                    &ring::hmac::Key::new(ring::hmac::HMAC_SHA256, invitation.as_bytes()),
                    b"pair",
                    tag.as_ref(),
                )
                .is_ok()
            }
        });
        if !valid || state.config.devices.len() >= 8 {
            return Err(Error::Invalid("Pairing invitation expired or unavailable."));
        }
        validate_device_name(name)?;
        let id = uuid::Uuid::new_v4().to_string();
        let mut config = state.config.clone();
        config.devices.push(Device {
            id: id.clone(),
            name: name.into(),
            public_key: public.into(),
        });
        // Consume before saving: a storage failure must not make an invitation reusable.
        state.invitation = None;
        self.persist(&config).await?;
        state.config = config;
        Ok(id)
    }
    async fn device_exists(&self, id: &str) -> bool {
        let state = self.state.lock().await;
        state.config.enabled && state.config.devices.iter().any(|d| d.id == id)
    }
}

/// Deliberate, fixed remote-client capability set. New API routes are denied by default.
fn upload_route(method: &str, path: &str) -> bool {
    method == "POST"
        && matches!(
            path.split('/').collect::<Vec<_>>().as_slice(),
            ["", "v1", "conversations", cid, "files" | "images"] if valid_id(cid)
        )
}

pub(crate) fn permits(method: &str, path: &str) -> bool {
    // Only the tunnel's streamed POST /files generates this canonical query.
    // Never accept a query or escapes on a site route or in the route itself.
    if let Some((route, encoded)) = path.split_once("?name=") {
        return upload_route(method, route)
            && route.ends_with("/files")
            && !encoded.is_empty()
            && encoded.len().is_multiple_of(3)
            && encoded.as_bytes().chunks_exact(3).all(|triple| {
                triple[0] == b'%' && triple[1].is_ascii_hexdigit() && triple[2].is_ascii_hexdigit()
            });
    }
    if path.contains('%') {
        return false;
    }
    if method == "GET"
        && let Some((route, query)) = path.split_once('?')
    {
        let Some(id) = route
            .strip_prefix("/v1/conversations/")
            .and_then(|tail| tail.strip_suffix("/sync"))
        else {
            return false;
        };
        if !valid_id(id) {
            return false;
        }
        let anchor = query.strip_prefix("before=").or_else(|| {
            query.strip_prefix("after=").and_then(|tail| {
                tail.split_once("&prefix=").and_then(|(id, proof)| {
                    (proof.len() == 64 && proof.bytes().all(|byte| byte.is_ascii_hexdigit()))
                        .then_some(id)
                })
            })
        });
        return anchor.is_some_and(valid_id);
    }
    if path.contains('?') {
        return false;
    }
    if method == "GET"
        && matches!(
            path,
            "/v1/health" | "/v1/models" | "/v1/library" | "/v1/conversations"
        )
    {
        return true;
    }
    if method == "PATCH" {
        return path == "/v1/library"
            || path
                .strip_prefix("/v1/conversations/")
                .is_some_and(valid_id);
    }
    if method == "POST"
        && matches!(
            path,
            "/v1/conversations" | "/v1/workspaces/browse" | "/v1/tools/availability"
        )
    {
        return true;
    }
    if upload_route(method, path) {
        return true;
    }
    let parts: Vec<_> = path.split('/').collect();
    if let ["", "v1", "conversations", cid, "images", image_id] = parts.as_slice() {
        return method == "GET" && valid_id(cid) && valid_id(image_id);
    }
    if let [
        "",
        "v1",
        "conversations",
        cid,
        "message-image" | "site-read",
    ] = parts.as_slice()
    {
        return method == "POST" && valid_id(cid);
    }
    if parts.len() < 4
        || parts[1] != "v1"
        || parts[2] != "conversations"
        || uuid::Uuid::parse_str(parts[3]).is_err()
    {
        return false;
    }
    if parts.len() == 4 {
        return method == "GET" || method == "DELETE";
    }
    parts.len() == 5
        && match method {
            "GET" => parts[4] == "sync",
            "POST" => matches!(
                parts[4],
                "turns" | "steer" | "cancel-input" | "cancel" | "approvals" | "clear"
            ),
            "PUT" => matches!(parts[4], "settings" | "model" | "title" | "workspace"),
            _ => false,
        }
}

#[cfg(test)]
#[derive(Default)]
struct WritePause {
    entered: tokio::sync::Notify,
    released: std::sync::Mutex<bool>,
    ready: std::sync::Condvar,
}
#[cfg(test)]
impl WritePause {
    fn wait(&self) {
        self.entered.notify_one();
        let released = self.released.lock().unwrap();
        // A failed assertion must not leave the test runtime blocked forever.
        let (released, _) = self
            .ready
            .wait_timeout_while(released, std::time::Duration::from_secs(10), |released| {
                !*released
            })
            .unwrap();
        assert!(
            *released,
            "test did not release delayed configuration write"
        );
    }
    fn release(&self) {
        *self.released.lock().unwrap() = true;
        self.ready.notify_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    async fn wait_status(remote: &RemoteAccess, expected: &str) {
        tokio::time::timeout(std::time::Duration::from_secs(5), async {
            loop {
                if remote.status().await["connectionStatus"] == expected {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn relay_status_tracks_handshake_failure_and_disable() {
        let dir = tempfile::tempdir().unwrap();
        let remote = RemoteAccess::load(dir.path()).await.unwrap();
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let relay = format!("ws://{}", listener.local_addr().unwrap());
        remote
            .configure(Configure {
                relay: relay.clone(),
                enabled: true,
                local_development: true,
            })
            .await
            .unwrap();
        assert_eq!(remote.status().await["connectionStatus"], "connecting");
        let stop = tokio_util::sync::CancellationToken::new();
        let runner = tokio::spawn(remote.clone().run(std::sync::Weak::new(), stop.clone()));
        let (socket, _) = listener.accept().await.unwrap();
        let _socket = tokio_tungstenite::accept_async(socket).await.unwrap();
        wait_status(&remote, "connected").await;
        remote
            .configure(Configure {
                relay: relay.clone(),
                enabled: false,
                local_development: true,
            })
            .await
            .unwrap();
        assert_eq!(remote.status().await["connectionStatus"], "disconnected");
        assert_eq!(remote.status().await["connected"], false);
        drop(listener);
        remote
            .configure(Configure {
                relay,
                enabled: true,
                local_development: true,
            })
            .await
            .unwrap();
        wait_status(&remote, "relayNotFound").await;
        stop.cancel();
        runner.await.unwrap();
        assert_eq!(remote.status().await["connectionStatus"], "disconnected");
    }
    #[tokio::test]
    async fn pairing_is_single_use_persistent_and_revocable() {
        let dir = tempfile::tempdir().unwrap();
        let remote = RemoteAccess::load(dir.path()).await.unwrap();
        remote
            .configure(Configure {
                relay: "ws://127.0.0.1:8787".into(),
                enabled: true,
                local_development: true,
            })
            .await
            .unwrap();
        let invitation = remote.invite().await.unwrap();
        assert_eq!(remote.status().await["invitationActive"], true);
        let (_, public) = crypto::keypair();
        let (_, other) = crypto::keypair();
        assert!(matches!(
            remote.authorize_device(&public, Some("wrong"), "").await,
            Err(Error::Invalid("Pairing invitation expired or unavailable."))
        ));
        assert!(matches!(
            remote
                .authorize_device(&public, invitation["secret"].as_str(), "")
                .await,
            Err(Error::Invalid("Invalid device name."))
        ));
        assert_eq!(remote.status().await["invitationActive"], true);
        let id = remote
            .authorize_device(&public, invitation["secret"].as_str(), "Phone")
            .await
            .unwrap();
        assert_eq!(remote.status().await["invitationActive"], false);
        assert!(
            remote
                .authorize_device(&other, invitation["secret"].as_str(), "Other")
                .await
                .is_err()
        );
        let restored = RemoteAccess::load(dir.path()).await.unwrap();
        assert_eq!(
            restored
                .authorize_device(&public, None, "Phone")
                .await
                .unwrap(),
            id
        );
        restored.revoke(&id).await.unwrap();
        assert!(!restored.device_exists(&id).await);
        assert!(
            restored
                .authorize_device(&public, None, "Phone")
                .await
                .is_err()
        );
    }
    #[tokio::test]
    async fn reconnect_rejects_invalid_or_unpersisted_changes_but_needs_no_write_for_same_name() {
        let dir = tempfile::tempdir().unwrap();
        let remote = RemoteAccess::load(dir.path()).await.unwrap();
        remote
            .configure(Configure {
                relay: "ws://127.0.0.1:8787".into(),
                enabled: true,
                local_development: true,
            })
            .await
            .unwrap();
        let invitation = remote.invite().await.unwrap();
        let (_, public) = crypto::keypair();
        let id = remote
            .authorize_device(&public, invitation["secret"].as_str(), "Phone")
            .await
            .unwrap();
        let before = remote.status().await;
        // Make atomic replacement fail. Only a valid, changed name should need it.
        std::fs::remove_file(&remote.path).unwrap();
        std::fs::create_dir(&remote.path).unwrap();
        for invalid in ["", "Phone\n", &"é".repeat(41)] {
            assert!(matches!(
                remote.authorize_device(&public, None, invalid).await,
                Err(Error::Invalid("Invalid device name."))
            ));
        }
        assert!(
            remote
                .authorize_device(&public, None, "New phone")
                .await
                .is_err()
        );
        assert_eq!(remote.status().await, before);
        assert_eq!(
            remote
                .authorize_device(&public, None, "Phone")
                .await
                .unwrap(),
            id
        );
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
    }
    #[tokio::test]
    async fn failed_pairing_write_consumes_invitation_without_authorizing_device() {
        let dir = tempfile::tempdir().unwrap();
        let remote = RemoteAccess::load(dir.path()).await.unwrap();
        remote
            .configure(Configure {
                relay: "ws://127.0.0.1:8787".into(),
                enabled: true,
                local_development: true,
            })
            .await
            .unwrap();
        let invitation = remote.invite().await.unwrap();
        let (_, public) = crypto::keypair();
        // Force the atomic rename to fail without touching permissions or any
        // user's profile. The temporary write must be cleaned up and settled.
        std::fs::remove_file(&remote.path).unwrap();
        std::fs::create_dir(&remote.path).unwrap();
        assert!(
            remote
                .authorize_device(&public, invitation["secret"].as_str(), "fixture")
                .await
                .is_err()
        );
        assert_eq!(remote.status().await["invitationActive"], false);
        assert!(remote.state.lock().await.config.devices.is_empty());
        assert!(
            remote
                .authorize_device(&public, invitation["secret"].as_str(), "reused")
                .await
                .is_err()
        );
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 1);
    }
    #[test]
    fn rejects_admin_routes_and_plaintext_production() {
        for path in [
            "/v1/providers",
            "/v1/remote",
            "/v1/native/events",
            &format!("/v1/conversations/{}/investigate", crate::core::new_id()),
            "/v1/library?x=1",
        ] {
            assert!(!permits("POST", path));
        }
        // Provider removal (including confirmed cancellation) remains administrator-only.
        assert!(!permits("DELETE", "/v1/providers/openai"));
        assert!(!permits("DELETE", "/v1/providers/deepseek"));
        assert!(validate_relay("ws://example.com", true).is_err());
        assert!(validate_relay("ws://127.0.0.1:8787", false).is_err());
        assert!(validate_relay("wss://example.com", false).is_ok());
        assert!(validate_relay("wss://user:secret@example.com", false).is_err());
    }
    #[test]
    fn tool_selection_patches_are_scoped_to_the_library_or_one_session() {
        let id = crate::core::new_id();
        let route = format!("/v1/conversations/{id}");
        assert!(permits("PATCH", "/v1/library"));
        assert!(permits("PATCH", &route));
        assert!(!permits("PATCH", "/v1/conversations"));
        assert!(!permits("PATCH", &route.replace('-', "")));
        assert!(!permits("PATCH", &format!("{route}/settings")));
        assert!(!permits("PATCH", &format!("{route}?override=true")));
    }

    #[test]
    fn workspace_updates_are_scoped_to_the_existing_conversation() {
        let route = format!("/v1/conversations/{}/workspace", crate::core::new_id());
        assert!(permits("PUT", &route));
        assert!(!permits("POST", &route));
        assert!(!permits("PUT", &format!("{route}?override=true")));
        assert!(!permits("PUT", "/v1/conversations/not-an-id/workspace"));
    }

    #[test]
    fn clear_is_scoped_to_an_existing_conversation_route() {
        let route = format!("/v1/conversations/{}/clear", crate::core::new_id());
        assert!(permits("POST", &route));
        assert!(!permits("GET", &route));
        assert!(!permits("PUT", &route));
        assert!(!permits("POST", &format!("{route}?force=true")));
        assert!(!permits("POST", "/v1/conversations/not-an-id/clear"));
    }

    #[test]
    fn attachments_only_allow_exact_conversation_posts() {
        let cid = crate::core::new_id();
        for kind in ["files", "images"] {
            let route = format!("/v1/conversations/{cid}/{kind}");
            assert!(permits("POST", &route));
            for method in ["GET", "PUT", "DELETE", "PATCH", "HEAD"] {
                assert!(!permits(method, &route));
            }
            for invalid in [
                format!("/v1/{kind}"),
                route.replace(&cid, "bad"),
                route.replace(&cid, &cid.replace('-', "")),
                format!("{route}/"),
                format!("{route}/extra"),
                format!("{route}?raw=true"),
                format!("{route}%2f"),
            ] {
                assert!(!permits("POST", &invalid), "{invalid}");
            }
        }
    }

    #[test]
    fn image_download_only_permits_an_exact_scoped_get() {
        let cid = crate::core::new_id();
        let image = crate::core::new_id();
        let route = format!("/v1/conversations/{cid}/images/{image}");
        assert!(permits("GET", &route));
        for method in ["POST", "PUT", "HEAD", "DELETE", "PATCH"] {
            assert!(!permits(method, &route));
        }
        for invalid in [
            format!("/v1/images/{image}"),
            format!("/v1/conversations/bad/images/{image}"),
            format!("/v1/conversations/{cid}/images/{}", image.replace('-', "")),
            format!("{route}/"),
            format!("{route}/extra"),
            format!("{route}?raw=true"),
            route.replace("/images/", "/images%2F"),
        ] {
            assert!(!permits("GET", &invalid), "{invalid}");
        }
    }

    #[test]
    fn sync_queries_are_read_only_and_strictly_scoped() {
        let id = crate::core::new_id();
        let message = crate::core::new_id();
        let route = format!("/v1/conversations/{id}/sync");
        assert!(permits("GET", &route));
        assert!(permits("GET", &format!("{route}?before={message}")));
        assert!(permits(
            "GET",
            &format!("{route}?after={message}&prefix={}", "a".repeat(64))
        ));
        assert!(!permits("POST", &route));
        assert!(!permits(
            "GET",
            &format!("{route}?before={message}&other=x")
        ));
        assert!(!permits(
            "GET",
            &format!("{route}?after={message}&prefix=bad")
        ));
        assert!(!permits(
            "GET",
            &format!("/v1/conversations/{id}?before={message}")
        ));
    }
}
