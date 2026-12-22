# Agent HTTP service — API v1

The HTTP API owns session configuration and deletion. New conversations default to auto-approval; clients requiring individual approvals must explicitly request manual mode. The service owns the manager, provider, tools, approvals and JSON persistence; clients never run another agent loop. The Swift app launches the bundled backend and consumes this API.

## Standalone startup and credentials

From `backend/`, run `cargo build --locked --release`, then:

```sh
# Provision a transport token once (or inject it through your service manager).
export EXEC_AGENT_TOKEN="$(openssl rand -hex 32)"
# Separately provision provider credentials through the API or private JSON.
./target/release/exec-agent
./target/release/exec-agent --profile /absolute/profile --credentials /private/credentials.json --workspace-tools
```

Initial credentials are loaded at startup; API-managed JSON credentials can then change live:

1. `DEEPSEEK_API_KEY`, if present, overrides its DeepSeek JSON entry. Empty/invalid values fail closed.
2. `--credentials PATH`, otherwise `PROFILE/credentials.json` (default `~/.exec-agent/credentials.json`).

The file can contain `{"deepseek":{"apiKey":"YOUR_DEEPSEEK_API_KEY"},"openai":{...}}`, or `{}` when disconnected. The OpenAI entry is provider-owned; see browser authentication below. Both adapters serialize document updates and preserve the other provider’s fields. An absent file also means disconnected and does not prevent history access. Provision it privately using a secure editor or secret tool; never commit a real key. The loader requires an owned regular file with no group/other permissions (`0600`), refuses final-component symlinks, bounds the shared document to 1 MiB, and never repairs insecure permissions. API writes use private same-directory staging, file sync, atomic rename and directory sync. This is plaintext storage, not encryption or Keychain. There is no `.env` parser, implicit sign-in, credential CLI argument, or automatic external-file reload.

Keep profiles and credential files **outside all model workspaces** so built-in file tools do not expose them. Approved shell commands use the backend process's OS permissions and can access files outside the workspace; see [Shell filesystem access](#shell-filesystem-access). Environment or external-file changes require restart. API JSON changes take effect without restart. Startup performs no model discovery or inference. SIGINT/SIGTERM take the cancellation/checkpoint/close path; repeated signals do not forcibly abandon tools.

## Token files, containers and local administration

`exec-agent-admin` administers the local service at `127.0.0.1` using
`EXEC_AGENT_PORT` (default `8765`). It uses the **same token resolver** as the server:

- Set either `EXEC_AGENT_TOKEN` (64 hex characters) or `EXEC_AGENT_TOKEN_FILE`
  (an absolute path), never both. Even an empty explicit setting is an error; it
  does not unset that source or enable fallback.
- `EXEC_AGENT_DEFAULT_TOKEN_FILE` supplies a fallback **location**, used only when
  neither explicit source is set. Invalid explicit values never fall back.
- `exec-agent-admin init-token` validates the selected token or creates a missing
  selected file privately, once, without output. It never repairs permissions or
  rotates existing credentials. The file must be owned, regular, private (`0600`),
  and not a final-component symlink; creation requires an owned private parent.
  Server startup, health and other admin commands only read provisioned tokens.

The Docker image sets `EXEC_AGENT_DEFAULT_TOKEN_FILE=/var/lib/exec/profile/admin-token`,
not an explicit file source. Its entrypoint runs `init-token`, then the server with
workspace tools enabled. Both `docker exec` administration and health checks resolve
credentials independently using that same image/container environment—not a PID 1
shell workaround. A valid injected `EXEC_AGENT_TOKEN` takes precedence without
reading or changing the default file. To select a different file, set
`EXEC_AGENT_TOKEN_FILE` and leave `EXEC_AGENT_TOKEN` unset (not empty).

From the repository root, the supplied `compose.yaml` persists the private profile
and workspaces in separate volumes and exposes only the relay's TLS reverse proxy.
Relay registration is open to any backend when `EXEC_RELAY_ALLOWED_ROUTES` is unset,
empty or whitespace-only; host-token validation, device pairing and encryption
remain required. For this default mode, set `EXEC_RELAY_DOMAIN` and run
`docker compose up -d --build`, then configure remote access using the admin commands
below. A nonempty allowlist restricts registration to its route hashes.

To configure a restricted relay before any backend can register, bootstrap the
private agent first, bypassing the agent → proxy → relay startup dependencies:

```sh
export EXEC_RELAY_DOMAIN="relay.example.com" # Your public relay DNS hostname.
docker compose up -d --build --no-deps --wait agent
docker compose exec -T agent exec-agent-admin health
docker compose exec -T agent exec-agent-admin providers list
docker compose exec -T agent exec-agent-admin remote configure --relay "wss://$EXEC_RELAY_DOMAIN"
# In a private interactive terminal, with stdin/stdout attached (no -T or pipe):
docker compose exec agent exec-agent-admin remote invite
```

`remote configure` enables access by default; there is no `--enable` flag. Configure
it **before** inviting. No running relay is needed to issue an invitation; the
connection may report `connecting` / `relayNotFound` until the relay is available.
From the invitation displayed locally, copy **only `route`**, the 64-character
lowercase SHA-256 hash of the host registration token. Do not pipe `remote invite`
to `jq`, redirect it, or run it in recorded terminals/CI: its JSON includes the
single-use invitation secret, and the CLI deliberately requires interactive
stdin/stdout. Never print/copy `remote.json` or the private host registration token.

```sh
export EXEC_RELAY_ALLOWED_ROUTES="<64-character lowercase route hash>"
# Daemon-free validation; only the public hostname and route hashes are rendered.
docker compose config --quiet
docker compose up -d --build relay proxy
docker compose exec -T agent exec-agent-admin remote status
# When ready to pair, generate a fresh invitation if the first expired (five minutes):
docker compose exec agent exec-agent-admin remote invite
```

For multiple agents, use comma-separated route hashes (at most 64). Malformed
nonempty lists fail startup; clearing the entire list reopens registration. Persist
the hostname and optional route allowlist in deployment configuration, **never**
the host token or invitation secret in Compose environment, files, logs or command
arguments.
After changing the allowlist, use `docker compose up -d --force-recreate relay`;
`docker compose restart` alone does not replace container environment. The agent
reconnects its transport without replaying API commands. Public DNS/TLS and the
container deployment still need verification on the target host. See
[relay admission](../relay/README.md#production-host-admission).

Keep transport/provider secrets out of command arguments and source control.
The local admin CLI does not run chat, inference or model-discovery commands.
Run `exec-agent-admin --help` for provider and remote administration commands.

### Device login interruption and uncertain commands

`exec-agent-admin providers connect openai --device-code` requires interactive
terminal stdin/stdout. It launches no browser and prints challenge material only
on that terminal. Ctrl-C/SIGTERM/SIGHUP requests cancellation of the **same attempt
ID once**; additional signals do not resend or abandon cleanup. A cancellation
acknowledgement is not settlement. The CLI observes for up to five seconds after
that request finishes, even if the cancellation POST failed or lost its response.

Only an observed terminal state for that attempt can establish settlement.
Completion can win the cancellation race: the CLI then reports `state:completed`
and `connected:true`, not interruption. Observed failed/interrupted states are
reported as such. `providers cancel-login ATTEMPT_ID` also includes the observed
terminal `state` in its JSON; `cancellationRequested:true` means the one request
was attempted, **not** that it was accepted or prevented credential persistence.
Cancellation POST errors are reported even if observation subsequently settles.

A lost/invalid login acknowledgement, observation error, changed/missing attempt,
or settlement timeout reports an **unknown outcome** and fails the command.
The attempt may still be active, or credentials may already have been saved.
Before starting another login, run:

```sh
exec-agent-admin providers login-status
exec-agent-admin providers status
```

If cancellation is still needed, use only the exact active ID from `login-status`;
do not blindly replay login or cancellation. HTTP/validation/output failures in
other mutating commands can likewise occur after effects: inspect provider or
remote status before deciding what to do next. The CLI does not retry mutations,
provider authentication or inference.

## Embedded startup

`service::start_persistent_service(profile, provider, workspace_tools, address, access)` accepts an absolute profile path, `Arc<dyn ChatProvider>`, an explicit tool opt-in, a `SocketAddr`, and an explicit `HttpAccess` policy. The execution runtime itself does not depend on HTTP authentication. `providers::credentials::configured_deepseek_provider` provides the same JSON/environment setup; alternatively construct `DeepSeekProvider` with a host-owned async `CredentialSource`.

```rust,ignore
let service = exec_agent::service::start_persistent_service(
    absolute_profile_path, configured_provider, false, "127.0.0.1:8765".parse()?,
    exec_agent::service::HttpAccess::bearer(&api_token, None)?,
).await?;
// Host owns signal handling/lifetime. Wait for explicit shutdown, then:
service.close().await?;
```

`Service::close` consumes ownership, making duplicate closes impossible in safe Rust. Dropping the handle requests shutdown, but explicit `close().await` is needed to confirm completion. Opening restores records but never resumes inference or actions. Tools apply to new and restored conversations; their execution follows the persisted session policy. New sessions default to auto mode. Manual single-action grants are never restored; restart never resumes an operation, regardless of policy.

```
profile/                    owned private directory, mode 0700
  credentials.json          optional private JSON-backed plaintext credentials, mode 0600
  metadata.json             optional account-scoped model/usage/balance cache, mode 0600
  images/                   immutable UUID.png / UUID.jpg assets, mode 0700/0600
  shell-logs/               retained shell output, mode 0700/0600
  conversations/
    .lock/                  exclusive store ownership
    <conversation-id>.json  versioned durable record, mode 0600
    <conversation-id>/     session-owned diagnostics directory, mode 0700
      diagnostics.jsonl    current diagnostic JSONL, mode 0600, at most 1 MiB
      diagnostics.previous.jsonl  optional previous diagnostic JSONL, same limit/mode
```

Transcripts remain flat `<conversation-id>.json` files; there is no transcript migration.
Diagnostic records contain only timestamps, UUID conversation/operation/message IDs,
allowlisted lifecycle events and typed failure categories/statuses—not prompts, responses,
tool arguments, raw errors, credentials or account details. Appends are best-effort,
serialized with session saves/deletion, and retained across restart. Before an append
would exceed 1 MiB, the current log replaces the previous log; at most two diagnostic
files are retained per session. These logs are troubleshooting aids, not a complete audit
trail or durable operation receipts. Writes require an existing session record and never
recreate deleted sessions. Session deletion removes both diagnostic files and their
folder before removing the transcript, including for unreadable transcripts and old
sessions without a diagnostic folder. Unsafe targets or unexpected folder contents
are refused rather than followed or recursively removed.

Provider failures retain their existing `reason` and may add a typed `detail`:

- `{"kind":"http_status","status":503}` records the actual HTTP status. A successful
  HTTP status can accompany a failure that occurred while processing the stream.
- `{"kind":"transport","phase":"send","cause":"connect","network":{"io_kind":"connection_refused","os_error":61}}`
  records the transport phase (`setup`, `send`, or `body`), broad cause (`timeout`,
  `connect`, `request`, `body`, `decode`, or `other`), and any available typed network
  details. `network` can include a protocol failure, an I/O kind, or a platform-specific
  OS error number. Not every transport error exposes a more specific cause.
- `{"kind":"response_event","event":"response.failed","code":"server_error","status":200}`
  identifies an OpenAI terminal stream error or incomplete response. Only known codes
  are retained. Unknown codes become `unrecognized`; missing codes are omitted.

OpenAI Responses requests carry an Exec-generated `client_request_id` (the
`x-client-request-id` sent to OpenAI), which is kept with the failure when available.
Each response attempt gets its own request ID, while automatic retries share the same
message ID. The user sees an operation error only if the retry also fails. Older records
remain readable. Diagnostics never copy provider headers, URLs, credentials, response
bodies, or free-form exception messages.

Insecure/symlinked profile directories are refused, never silently made private.

## Backend launcher

The `exec-agent` executable only hosts the backend; use the separate local-only
`exec-agent-admin` for administration, not chat/list/watch. Server options are `--profile PATH`, `--credentials PATH`,
`--workspace-tools`, `--host IP`, `--port PORT`, and the deliberate `--insecure-no-auth` opt-out.
The default profile is `~/.exec-agent`, and the default bind is **`127.0.0.1:8765`**.
`EXEC_AGENT_HOST` and `EXEC_AGENT_PORT` also configure binding; explicit flags take precedence.
Hosts must be numeric IP addresses. Loopback IPv4/IPv6, a specific interface, or a wildcard
are supported. Network exposure requires an explicit bind; IPv6 wildcard behavior is OS-dependent.
Invalid configuration fails startup, never falls back or selects another server.

The bundled macOS app always launches its helper at `127.0.0.1:8765` with fresh,
separate API/native credentials. It ignores standalone endpoint and token overrides,
strips inherited provider credential overrides, and cannot attach to an external service.
An occupied port fails startup rather than selecting another listener. See
[architecture.md](architecture.md) for frontend ownership and capability boundaries.

After binding and initialization, the standalone child writes only `ready\n`; this
authenticates neither a server nor a caller, and clients still must authenticate.
There is no port scanning, endpoint discovery, or fallback server. SIGINT/SIGTERM
cancel and await work, checkpoint, release the listener and close the store.

## HTTP API v1: authentication and deployment

One HTTP/1.1 TCP server dispatches directly to the existing manager/runtime. There is no
Unix-socket alternative, proxy API or second runner. The local admin CLI uses this API.

- **Default authentication:** provision 32 cryptographically random bytes encoded as
  **64 hex characters** through `EXEC_AGENT_TOKEN` or a private token file (see above).
  Standalone startup without a valid token fails closed.
  Send `Authorization: Bearer <token>` on **every** request, including health, reads and NDJSON
  subscriptions. Missing/wrong/ambiguous credentials return 401 with `WWW-Authenticate: Bearer`,
  before parsing bodies or calling the manager. Authentication failures close the connection.
- **Scope:** this is one shared **administrator** credential, not individual user accounts,
  tenant isolation, per-client scopes or provider credentials. Every holder can read/control
  conversations, manage provider settings and enable/use host tools. Generate once, provision
  through a trusted channel, keep it out of URLs/source/logs, and restart the service and update
  clients to rotate it. Restart closes old streams; work is not replayed.
- **Encryption:** the backend serves HTTP, not TLS. For non-loopback use, protect traffic with
  HTTPS termination or an encrypted tunnel/VPN. Restrict direct access to the backend listener;
  a normal LAN is not automatically trusted. Provider credentials, tokens and conversation
  data otherwise travel in plaintext. The current Swift app connects only to its bundled
  loopback helper; other frontends must provide their own protected remote transport.
- **Externally enforced access:** `--insecure-no-auth` explicitly disables the API token check
  for a protected proxy/VPN deployment. It cannot be combined with `EXEC_AGENT_TOKEN`. Bind
  behind that boundary and firewall the direct port so callers cannot bypass it. This flag
  never enables native screen capabilities. There is no implicit unauthenticated mode.
- **Browser clients:** no cookies or CORS. Requests with Origin/Fetch-Metadata headers are
  rejected even when authenticated. A browser frontend requires a separate deliberate origin
  and credential design; never embed the administrator token in publicly served JavaScript.
- **Proxy configuration:** preserve Authorization, avoid logging credentials/bodies, disable
  upstream retries for commands, and disable buffering for `/events` NDJSON responses. Keep
  observer connections open while idle. A proxy is deployment infrastructure, not a second API.

```sh
# Authenticated local server (do not regenerate this token for each client):
export EXEC_AGENT_TOKEN="$(openssl rand -hex 32)"
./target/release/exec-agent --profile /absolute/private/profile --workspace-tools

# Authenticate without putting the expanded token in curl's command-line arguments:
curl --config - <<EOF
url = "http://127.0.0.1:8765/v1/health"
header = "Authorization: Bearer $EXEC_AGENT_TOKEN"
EOF

# Explicit network bind; supply TLS/tunnel protection and restrict access separately:
./target/release/exec-agent --host 0.0.0.0 --port 8765
```

Tools and workspace paths belong to the **backend host**, not the connecting client.
OpenAI browser auth still uses a callback on the backend's loopback port 1455; authenticate
on that host or explicitly tunnel that callback to the browser machine. Changing the API
transport does not turn provider OAuth into a remote callback service. Native capture belongs
to an explicitly authorized frontend's machine, not automatically the backend host.

Bodies require `Content-Type: application/json` and reject unknown fields. Request bodies are bounded to 12 MiB by default (48 MiB for file- and image-upload JSON), text to 128 Ki UTF-16 code units with an additional 128 KiB UTF-8 turn bound, model IDs to 128 code units, and workspace paths to 4,096 code units. Workspaces must be existing absolute directories and are canonicalized. Approval/cancellation IDs are UUIDs. Errors are an HTTP status plus `{"error":"safe message"}`, never raw provider exceptions. Exact diagnostic wording is not a machine-readable error code; oversized/interrupted bodies can also reset the connection.

Proven pre-effect service gates (authorization/allowlist, admission, routing and request-body/field validation) may add `"delivery":"rejected"` to that same error object. This optional field proves only that **this request** had no effects; it does not imply an earlier request settled. Runtime errors omit it, even when their status is 400, 409 or 503: cancellation or durable/provider work may already have happened. In particular, 500 and storage-recovery 409 responses are not definite rejection evidence. Missing, malformed, unknown or legacy delivery metadata is an **uncertain outcome**, not permission to resubmit. Safe diagnostic messages remain actionable but must not be parsed for delivery evidence.

Model discovery, balance and usage reads return 503 when the manager is closed, including when it closes while a provider read is pending. Account mutation conflicts remain distinct from closure.

Provider removal checks running work atomically. Bodyless DELETE and `{stopRunning:false}` return
`409 {"error":"…","code":"provider_in_use","delivery":"rejected"}` if relevant sessions are active,
without cancellation or credential changes. Clients must obtain explicit confirmation before a new
DELETE with `{stopRunning:true}`: it stops **all** sessions using that provider, including other windows,
nonresident sessions and remote clients. Idle removal does not require confirmation. Relevant work
includes the session model, enabled configured web-search provider, and image generation executing or
awaiting approval. Accepted removal owns cancellation, tool/provider cleanup and final session persistence
before credential deletion, even if the caller disconnects. A failed final checkpoint prevents credential
deletion and requires storage recovery; no write is replayed. Session records and transcripts remain
available; a different provider/model can be selected once idle. Affected child records are retained when
delegation settles during removal. Unrelated providers' running sessions are not cancelled.

Account changes are serialized: another credential write or sign-in returns 409 until the first settles.
Adding a disconnected provider by API key or browser/device sign-in does not reserve, cancel, or wait for
conversations. Other providers' sessions can continue and accept new turns while sign-in is pending.
Changing an existing credential through the API still requires idle sessions; in macOS Settings you must
remove the provider and add it again. During removal, new manager submissions remain blocked and the
registry waits for existing target-provider requests before deleting credentials. No inference, token
exchange or uncertain removal is retried. A failed response may follow cancellation or even local
disconnection: inspect state rather than resubmitting. Provider
administration is still excluded from the iOS remote allowlist; iOS observes interrupted sessions through
the existing sync contract and can select a remaining model. This is one administrator/profile boundary,
not new per-client tenant isolation.

The server bounds TCP connections to 64 and separately admits at most 64 non-GET command handlers across HTTP and remote transport, including body reads. Excess commands return 503 before body parsing or effects; there is no admission wait queue. A tracked handler owns its admission permit until it finishes, even after the caller disconnects. Incomplete body reads are cancelled on disconnect/shutdown, but accepted mutations are never aborted to free capacity. GET reads remain outside the command budget. Shutdown waits for accepted writes; stalled storage can therefore delay shutdown indefinitely. A lost response is not permission to retry a mutation automatically.

| Method | Path | Body / response |
|---|---|---|
| GET | `/v1/health` | `{version:1, toolsEnabled:boolean}` |
| GET | `/v1/providers` | Provider status array; no secrets or account identifiers |
| PUT | `/v1/providers/:id` | `{apiKey}` → provider statuses after private JSON save |
| DELETE | `/v1/providers/:id` | Optional `{stopRunning:false}`; confirmed `{stopRunning:true}` cancels affected sessions before disconnect → statuses |
| GET | `/v1/library` | Shared defaults, conversation order and [session folders](#session-folders) |
| PATCH | `/v1/library` | Update supplied fields only → saved configuration |
| PUT | `/v1/library` | Replace the full library configuration → saved configuration |
| GET | `/v1/models` | Neutral model array: `id`, `name`, optional `contextWindow`, `maxOutputTokens`, `acceptsImages`, `acceptsAudio` and [effort metadata](#effort-provider-context-and-token-usage) |
| POST | `/v1/tools/availability` | `{names:[string],conversationID?:string,captureFrontendID?:string|null,model:string,searchModel?:string|null}` → object keyed by requested names, each `{available:boolean,reason?:string}` |
| GET | `/v1/conversations` | Non-temporary summaries, omitting `messages`, `approval`, `responseGap`, `generatingToolArguments`, and `generatingIllustration` |
| POST | `/v1/conversations` | `{model,workspace,settings?,disabledTools?:[string],temporary?:boolean}` → `201 ConversationSnapshot`, after durable creation |
| PATCH | `/v1/conversations/:id` | `{disabledTools:[string]}` → `200 ConversationSnapshot`, after durable idle-only replacement |
| PUT | `/v1/conversations/:id/settings` | `{systemPrompt,autoApprove}` → `200 ConversationSnapshot`, after durable idle-only replacement |
| PUT | `/v1/conversations/:id/auto-approve` | `{"autoApprove":boolean}` → `200 {"autoApprove":boolean}`; authenticated local only, works during a turn |
| GET | `/v1/conversations/:id` | `ConversationSnapshot` |
| GET | `/v1/conversations/:id/sync` | Latest 32 entries, older `?before=messageID`, or incremental `?after=messageID&prefix=proof` → `{snapshot,offset,total,reset,prefix}` |
| PUT | `/v1/conversations/:id/title` | `{title}` → saved idle snapshot |
| PUT | `/v1/conversations/:id/model` | `{model}` → saved idle snapshot |
| PUT | `/v1/conversations/:id/workspace` | `{workspace}` → saved idle snapshot, only before the first accepted turn; otherwise 409 |
| POST | `/v1/conversations/:id/clear` | `{}` → `200 ConversationSnapshot`, after cancellation, settlement and durable context/transcript reset in the same session |
| POST | `/v1/conversations/:id/fork` | `{model?,systemPrompt?,effort?,searchModel?,disabledTools?,investigation?:{quote,query,answer}}` → `201` independent saved snapshot, including during an active turn |
| DELETE | `/v1/conversations/:id` | No body → `200 {deleted:true}` after cancelling and settling active work, then durably deleting the session and descendants; conflicting mutations return 409 |
| GET | `/v1/conversations/:id/events` | Live NDJSON |
| POST | `/v1/conversations/:id/turns` | `{text,images?,files?:[assetID],audio?:[assetID],pasteRanges?}` → `202 {operationID,messageID}` for the newly submitted user message |
| POST | `/v1/conversations/:id/investigate` | `{quote,query}` → `200 {answer,referencedResults?:[resultMessageID]}`; [authenticated local, read-only research](../backend/INVESTIGATE.md), without a transcript or queue entry |
| POST | `/v1/conversations/:id/steer` | `{operationID,text,images?,files?:[assetID],audio?:[assetID],pasteRanges?}` → `202 {operationID,messageID}` |
| POST | `/v1/conversations/:id/cancel-input` | `{operationID,messageID}` → `200 {messageID}` after checkpointing the removal |
| POST | `/v1/conversations/:id/cancel` | `{operationID}` → `202 {accepted:true,operationID}` |
| POST | `/v1/conversations/:id/approvals` | `{operationID,approvalID,approved:boolean}` → `{resolved:true}` |

`pasteRanges` is optional display metadata on user messages, including `pendingInput`.
Each `{start,length}` marks a compact paste by UTF-8 byte offset and byte count in `text`.
Ranges must be sorted, nonoverlapping, nonempty, and start and end on Unicode scalar
boundaries. Clients without badge support display `text` unchanged. The model receives
the expanded text, not the ranges or badge labels.

Sync's initial, older and reset pages contain at most 32 stored transcript entries,
including user, assistant and tool-result entries. Incremental responses include the
overlap message and all subsequent entries, so may exceed 32; the separate 64-ID
`after` lookup window is unchanged. Prefix proofs and offsets do not depend on page
size. Clients must honor `reset`, preserve the overlap, and stop requesting older pages
when `offset` is zero. The iOS client fetches older pages only on an explicit pull down
at the top, not merely when scrolling near it.

[Images](#image-assets-inputs-and-generation) and [files](#local-file-attachments) can be uploaded during an active turn. `/steer` accepts the same attachments and limits as `/turns`, with the original `operationID`. Input is incorporated at the next safe runner boundary, not added to an in-flight provider request. If the operation finishes or is cancelled during upload, a rejected steer must not be retried as a new turn. Checkpointed pending attachments survive cancellation/restart without resuming inference.

`/cancel-input` is available to local and paired clients. It accepts exactly two UUID
strings, `operationID` and `messageID` (malformed bodies or IDs return 400). It removes
only the matching message from `pendingInput`, including retained input for a terminal
operation. An operation mismatch or an input that is absent, already removed, or already
promoted into the transcript returns 409. The removal is checkpointed and published in a
snapshot before success is acknowledged. It does not stop the operation, resolve approvals,
change the transcript, or release conversation-owned attachments.

Image uploads are fully decoded and validated (PNG/JPEG, nonempty, at most 32 MiB, bounded dimensions/allocation) before reserving or checkpointing a resource. Invalid data or names return 400 without changing the conversation or creating assets. Upload admission is limited to two concurrent image requests before buffering their bodies (503 when full). Image preparation admits at most two validation workers and returns 409 instead of queueing excess work. File upload names, size and complete references are also validated before ownership is checkpointed. Once a prepared upload crosses the write boundary, a storage failure returns 500 and retains its reserved reference: a failed response does not prove that publication did not occur. Inspect state rather than automatically resubmitting the upload.

Missing conversations return 404; catalog reservations (including pending deletion), busy/storage-blocked submissions and stale approvals/cancellations return 409, not 404. Read-only snapshots, sync and events remain available during reservations until actual removal. A closed/stopping service returns 503; unexpected internal/storage failures return 500 unless a route explicitly reports a storage-recovery conflict. Invalid requests return 400. Approval decisions are single use, including races. Cancellation acceptance is not cleanup completion; the acknowledgement echoes the exact operation accepted for cancellation.

A snapshot has `id`, `model`, `workspace`, `canChangeWorkspace`, `configuration`, `messages`, `pendingInput`, `metadata`, `usage`, `contextUsage`, `resources`, `operation`, `approval`, optional `responseGap`, `generatingToolArguments` and `generatingIllustration`, `activeToolCallID`, optional `activeToolName`, and `storageError`. Nullable fields are serialized explicitly as null, except `activeToolName`, which is omitted when no tool is executing. Operation states are `running`, `awaiting_approval`, `cancelling`, `completed`, `failed`, `interrupted`. Messages retain the original user/assistant/tool tagged JSON shapes, assistant completion status, finalized calls and paired tool outcomes. Rust declarations are in [`backend/src/core/types.rs`](../backend/src/core/types.rs); command validation is in [`backend/src/service.rs`](../backend/src/service.rs).

`GET /v1/models` may partially refresh provider metadata before another provider stalls or fails. Discovery invalidates the catalog and all conversation revisions on completion, failure, disconnect or its 120-second timeout, including conversations created during discovery. Clients must re-read provider-derived snapshots after that invalidation; a failed discovery response does not imply the caches were unchanged. Discovery is not automatically retried.

**Turn acceptance is in-memory, not a durable receipt.** A 202 can precede the input checkpoint; a lost response can happen after effects. No idempotent replay mechanism is advertised. Terminal success is published only after its final checkpoint succeeds. Intermediate snapshots/events are not durability receipts.

## Clear and fork

`POST /v1/conversations/:id/clear` requires the JSON body `{}` and returns
`200 ConversationSnapshot` only after the cleared record is saved. It keeps the same
session ID; it does not submit `/clear` as a turn, call a provider, replay input/tools,
create a session, or delete child sessions. The encrypted remote route also permits it.

The returned snapshot has `messages:[]`, `pendingInput:[]`, `resources:[]`, and null
`operation`, `approval`, `activeToolCallID`, `usage`, `contextUsage`, and `storageError`.
Opaque provider continuation state and persisted tool-execution state are cleared too.
`model`, `workspace`, the entire `configuration` (system prompt, reasoning effort, search
model, auto approval, and frozen project instructions), and metadata (title, manual naming,
parent provenance, and disabled tools) are preserved; `metadata.activityAt` is refreshed.
Frozen instructions stay frozen even with an empty transcript: clearing a used session
never unlocks its workspace or reloads AGENTS.md. An unused, unfrozen session can still
change workspace, as reported by advisory `canChangeWorkspace`.

Clear immediately cancels active work in the session and its descendants, then waits for
runners and tool cleanup to settle before saving the empty context. Descendants retain
their own transcripts; they are reserved through the reset so no new child work can cross
its durable publication. A child still owned by an active parent delegation cannot be
cleared directly, even if that child has finished its own operation; clear its parent instead.
An upload/settings/catalog mutation underway also conflicts. These conflicts return
`409 {"error":"Conversation is busy."}` without cancelling work or changing context.
Missing sessions return 404; invalid bodies/IDs return 400. A storage-blocked session or
failed clear save returns `409 {"error":"Conversation requires storage recovery."}`; the
previous (possibly now interrupted) transcript remains published with `storageError` set,
and subsequent work/writes are blocked. Accepted cancellation, settlement and the clear
save finish if the caller disconnects; do not automatically retry an uncertain command.

Clear removes usable resource references from the snapshot, but retains a private, durable
cleanup ledger in the session record. It does **not** immediately remove attachment,
image, shell-log, or workspace files. Deleting the session later cleans up ledger assets
only when no surviving session/fork owns them; unreadable records defer cleanup. A fork
made after clear does not inherit that hidden cleanup ledger.
Observers receive a full `snapshot` frame after settlement. `/sync` with an old `after`
anchor returns `reset:true`, `offset:0`, `total:0`, `prefix:null`, and the empty snapshot
when cleared, including repeated requests with the same cursor. Clients must replace,
not append, on reset. A stale `before` anchor returns 409; refresh from `/sync` instead.
A new transcript with the old message count still resets an old cursor because message
IDs differ.

Fork remains independent: an idle fork copies transcript, provider context, usage,
configuration, settings, tool selection, workspace, and resource references, without
inference or replay. It gets a new ID and fork title and is not owned by the source's
parent delegation. Active forks omit pending input and unfinished work, and discard
opaque provider state that could reference omitted calls; they do not resume that work.

With `{}`, a fork inherits the source's current settings, not the library defaults.
To apply pending edits on the first save of the fork, supply only the changed fields:
`model` and `systemPrompt` are strings, `disabledTools` is a list of tool names, and
`effort` and `searchModel` each accept a string or `null` to clear. Omitted fields keep
their source values at the time of the fork. Auto mode always inherits the live policy;
it is not an override. A model override clears the copied token usage. No override
changes the source turn or consumes edits queued there.

To continue an investigation, include `investigation: {quote, query, answer}` alongside
any ordinary fork overrides. The member requires a loopback TCP peer and API bearer
authentication, just like `/investigate`; forwarded headers do not establish locality.
The object is optional but cannot be `null`. Its three strings must be nonblank and
NUL-free, with UTF-8 limits of 16 KiB for `quote`, 4 KiB for `query`, and 32 KiB for
`answer`. Invalid fields return 400; valid continuation payloads outside the local
boundary are rejected (401 for missing or invalid required bearer credentials, otherwise 403).

The first durable fork save includes the usual fork history plus two new messages:
a user message containing the selected text and question, and a completed assistant
message containing the answer. The source remains unchanged. This starts no inference
or tool work; the next ordinary `/turns` call can continue from the exchange. Send only
the answer text, not `referencedResults` or provider state: earlier result cards are
already in the inherited history. See [Investigate](../backend/INVESTIGATE.md#continue-in-a-fork).

## Settings and instructions

Optional creation `settings` is `{systemPrompt:string,autoApprove:boolean}`; when omitted,
its default is `{systemPrompt:"",autoApprove:true}`. Both fields are required when supplying
settings. Full settings replacement is idle-only (409 while working or updating).

`PUT /v1/conversations/:id/auto-approve` sets only that conversation's Auto mode. It
requires `application/json` with exactly one boolean `autoApprove` field, and returns
`200` with the saved flag. It uses the authenticated local API and is not available over
remote access. It does not change library defaults or other settings.

The new mode takes effect after the save succeeds. Each prepared tool call reads the mode
at its own authorization decision, including later calls in the same batch. An approval
already required by that decision remains manual: resolve it once with the exact
`operationID` and `approvalID`. Calls already authorized are not interrupted or prompted
again. Explicit approval decisions and cancellation are still accepted during the save.

Conflicting conversation mutations return `409`. An accepted save finishes even if the
caller disconnects. If saving fails, the endpoint returns `500`, keeps the previous mode
in memory, and reports `storageError` in snapshots, blocking further work until storage
recovery. Inspect state rather than automatically retrying an uncertain write.

`POST /v1/conversations` requires the `workspace` key. Send an absolute directory path
or explicit `null` for a session without a host folder. An empty string is invalid.
Snapshots, summaries and approvals report `workspace: null` for these sessions.
Private files remain available with `scope: "session"` when permitted. Shell, workspace
file access, local rendering sources and project `AGENTS.md` loading are unavailable.

For a Finder quick session, include `"temporary":true` in the create body (default
`false`). Snapshots report `metadata.temporary:true` only for temporary sessions.
They and their delegated children stay out of `GET /v1/conversations` and skip both
fallback and model-generated titles. Tool permissions, approvals, snapshots and
`/sync` by ID work as usual. A fork inherits the flag but has its own lifetime.

Use `POST /v1/conversations/:id/promote` with `{}` to save a top-level Quick
Session to history, even while a turn is running or awaiting approval. Promotion
keeps the existing operation and does not replay input or restart inference. The returned snapshot keeps the same ID, messages, settings and
resources. Repeating this action does not duplicate the conversation. The Mac app
moves the local composer with it; promoting does not send or upload unsent input.

Use `DELETE /v1/conversations/:id/temporary` to discard a Quick Session on dismissal.
It rejects an already promoted session (409), even if the promotion reply was lost.
The ordinary `DELETE /v1/conversations/:id` still deletes permanent chats. Temporary
means hidden from history, not memory-only or access-controlled: checkpoints and
assets are written normally. On restart the backend deletes leftover temporary roots
and their children through the same deletion path. Existing pending deletions still
require [explicit recovery](#deletion-recovery).

`PUT /v1/conversations/:id/workspace` can attach or replace a folder, not clear it.
Workspace replacement uses the same absolute, existing-directory validation and
canonicalization as creation. It is checkpointed before publication and remains available
after reloading an unused session. The first accepted turn locks the workspace, even if
that turn subsequently fails or is cancelled; forks with existing history and legacy
sessions with frozen instructions stay locked. Failed turn validation before acceptance
does not lock it. A concurrent workspace change and send cannot mix folders with stale
project instructions: one may return 409 before acceptance. No operation is retried.
The endpoint is also available over the encrypted remote route; existing frontend flows
remain compatible and need not expose it.

Clients (including Swift) can use snapshot `canChangeWorkspace` to enable workspace
selection. It is false if instructions are frozen, messages or pending input exist, any
operation has been accepted (including failed/interrupted operations), or the conversation
is currently working, updating, closed, or storage-blocked. This field is advisory, not a
reservation: the PUT rechecks eligibility atomically and may return 409 after a concurrent
send or update. Successful PUT returns `200 ConversationSnapshot`; invalid paths/bodies
return 400, unknown conversations return 404, and busy or permanently locked conversations
return 409. Existing clients can conservatively check `configuration.instructionsFrozen`,
`messages`, `pendingInput`, `operation`, and `storageError`; collection summaries omit
`messages`, so prefer `canChangeWorkspace` rather than inferring eligibility from a summary.

Snapshots include `configuration: {settings, instructionsFrozen, workspaceInstructions}`.
The nullable workspace instructions are loaded by the manager from root AGENTS.md at the
first accepted turn, not at session creation. Missing AGENTS.md is frozen as null. Invalid,
linked, nonregular, oversized or non-UTF-8 files reject the turn before acceptance. Each
instruction source is limited to 64 KiB and cannot contain NUL bytes. Instructions are saved
before inference, reused across turns/restart, and never inserted as user transcript rows.
The system prompt can be changed while idle; the project's frozen snapshot is not reloaded.

Settings mutations publish full snapshot frames after settlement, including storage-error
snapshots on failed acknowledgements. A disconnected caller does not abort a settings write.
The API has no client authentication; prompts/project instructions are exposed to reachable HTTP
clients and the selected provider. Auto mode does not sandbox tools or enable any future
desktop capture capability/OS permission.

## Runtime tool availability

`POST /v1/tools/availability` is an authenticated, read-only local preview. Send
`Content-Type: application/json` and the normal API bearer credential, not the native
credential. It shares the bounded non-GET handler budget but performs no mutation.
Paired encrypted devices may call this read-only endpoint; native registration, permissions and capture replies remain forbidden to remote devices.

```json
{"names":["web_search","generate_image","take_screenshot","delegate"],"conversationID":"00000000-0000-4000-8000-000000000001","model":"deepseek/deepseek-chat","searchModel":null}
```

The response is `200 application/json`, with exactly the requested names as keys:

```json
{
  "web_search":{"available":true},
  "generate_image":{"available":false,"reason":"Connect an image provider."},
  "take_screenshot":{"available":false,"reason":"Screen access is not enabled for this session."},
  "delegate":{"available":true}
}
```

- `names` is required: at most 128 unique names, each 1–128 ASCII bytes using
  `[A-Za-z0-9_-]`, the provider tool-name syntax. An empty array returns `{}`.
  A syntactically valid unknown name is not an error; it returns
  `{"available":false,"reason":"Not provided by this backend."}`.
- `model` is required; `""` means no model selected. Otherwise it uses the existing
  model-ID validation: nonblank, at most 128 UTF-16 code units, no control characters.
  `searchModel` may be omitted or null to use `model`; a supplied string must pass
  the same nonempty model-ID validation. No model catalog is fetched or required.
- Optional `conversationID` must be a valid conversation UUID; explicit null is invalid.
  A missing session returns 404. Malformed fields, duplicate/invalid names, oversized
  arrays and unknown request fields return 400. The preview remains readable during work or
  catalog reservations, until actual removal; a closed/stopping service returns 503.
- Optional `captureFrontendID` is a string UUID identifying the client's specific capture
  frontend for metadata preview only. Omit it when absent; explicit null is also treated as
  absent. Malformed UUIDs and non-string/non-null values return 400. Native clients supply
  their own `AgentDesktop.frontendID` for both default and session previews when connected;
  this is not native authorization, a binding request or an approval grant.
- With a conversation ID, the query uses that session's actual executable tools,
  including child restrictions (no delegate, image generation or screenshot executor).
  Without an ID, it uses normal top-level backend composition, including delegation,
  without creating a session. Supplied `model`/`searchModel` always preview the client's
  effective settings, rather than silently using saved/default settings.
- Availability is independent of `disabledTools` and `defaultDisabledTools`: available
  means runtime capability, not selected, approved or guaranteed to succeed. Library,
  snapshot and saved selection schemas and deny-list validation are unchanged.
- Image generation checks only the separately connected image provider, never the chat
  model's vision support. Web search checks only the selected search-model route (or
  chat-model route when no search override is supplied), its support and local connection
  state. Fixed search reasons are `Select a model.`,
  `Search is not supported by the selected provider.` and
  `Connect the selected search provider.`; no alternate route is selected automatically.
- Screenshot previews follow the existing live session binding when present, regardless of
  `captureFrontendID`. A closed existing binding stays unavailable; another adapter is never
  silently substituted. For an unbound session, an explicitly supplied live frontend reports
  prospective readiness because the app binds it before the next ordinary turn, not during
  preview. Without that ID the unbound session remains unavailable. No executor (including
  a child's removed screenshot executor) always means `Not provided by this backend.`.
- Without a session, screenshots check the specific `captureFrontendID` when supplied; a
  missing/disconnected specified frontend is unavailable even if another is live. Only when
  the frontend ID is absent does the defaults preview retain the any-live-frontend rule.
  Native reasons remain `Screen access is not enabled for this session.` or
  `Capture frontend disconnected.`. OS permission and first-use consent are deliberately
  not availability gates: an authorized first tool call must still reach the permission flow.
- Remote-device previews cannot supply a non-null `captureFrontendID` (400). Their capture
  readiness is derived from the authenticated transport, not a client JSON flag: an existing
  binding wins; otherwise exactly one live frontend must explicitly accept remote conversations.
  Zero, local-only, or ambiguous eligible frontends are unavailable. The preview never performs
  the binding or emits a native binding event.
- This query does not persist records, load images, discover models, authenticate providers,
  obtain/refresh tokens, invoke models, register/select/bind capture, grant consent, request
  OS access or execute tools. It adds no persisted availability status. Actual runtime
  `ToolContext`s always leave the preview frontend unset: runtime catalog filtering and
  execution still require a bound live frontend, and preparation rechecks that binding.
  The result is a point-in-time preview, not a guarantee that capture will succeed.

Clients should refresh when their effective model/search model, session or capture frontend
changes and on existing `/v1/changes` catalog invalidations while the settings/selector is open.
Provider changes already invalidate that catalog; native registration, binding/revocation
and disconnect now do too. Invalidation is published after native locks are released.
Unavailable tool labels are strongly dimmed without reason text or hints. Global default
checkboxes remain editable. Session-specific and iOS new-session checkboxes are disabled
while unavailable (or unknown), preserving their inherited/saved checked state. Availability
never rewrites selection. Clients retain successful same-context results during revalidation
and transient failures, publish only changed results, and reject late replies from a different
model/session/frontend/backend. Tool selection writes must not clear the availability display.

## Per-session tool selection

Snapshots and catalog metadata include `metadata.disabledTools:[string]`, defaulting to
`[]`. Older saved sessions and clients' snapshots may omit the field; absence means no
tools are disabled. This is session policy, not a shared library default or approval mode.

- Library configuration includes `defaultDisabledTools:[string]`, initially `["shell"]`
  (also when absent from older libraries). `PATCH /v1/library` updates these defaults for
  future sessions only; existing sessions retain their saved selection. Explicit `[]`
  enables all tools by default. Defaults retain names of temporarily unavailable tools.
- Creation accepts optional top-level `disabledTools`; omission inherits the library
  defaults, while `[]` explicitly enables every otherwise available tool. The selection
  is copied and persisted with the new conversation; `null` is invalid.
- `PATCH /v1/conversations/:id` requires `{disabledTools:[string]}` and replaces the whole
  set, rather than adding/removing individual names. Send `[]` to re-enable all tools.
  Success returns the saved snapshot. Updates are idle-only; active operations or a
  blocked storage state return 409. Unknown names and duplicate entries return 400.
- Model and compaction requests include only the currently enabled tool definitions, in
  stable name order: session selection intersected with runtime capabilities. The core
  selects the definitions and trusted availability instruction from the same capability
  snapshot for every request; adapters do not implement separate filters or provider-native
  allowlists. All disabled/unavailable tools may yield an empty offered catalog.
- Historical tool calls, results and opaque provider context remain intact when definitions
  are removed or re-enabled. A catalog change never replays previous executions or resets
  conversation state. The tool-safety instruction prefix stays unchanged. Changing offered
  definitions can reduce provider prompt-cache reuse and increase input processing cost or
  latency; cache hits and the extent/duration of a miss depend on the provider.
- Trusted, provider-neutral runtime availability instructions specify the effective enabled
  set (session selection intersected with runtime capabilities). Adapters encode these as
  application instructions: OpenAI `developer`, DeepSeek `system`, never fake user messages
  or unpaired tool results. They are absent from API transcripts, snapshots and UI events.
- The runner checkpoints initial availability and subsequent net changes at model-request
  boundaries, including compaction. Idle PATCH calls only save selection metadata; repeated
  changes coalesce at the next request, and toggling back adds no history entry. Unchanged
  requests reuse the same policy IDs and context prefix. A client may keep a desired set
  locally during active work, then PATCH once idle before its next submission; the backend
  does not queue active-turn selection mutations.
- Disabled tools are rejected before preparation, approval or execution if called anyway;
  runtime capability checks also run again before preparation. Re-enabling affects subsequent
  work; it does not replay denied, interrupted or failed calls. An uncertain write must not
  be retried automatically.
- Sub-agents inherit their parent's selection and cannot change it (PATCH returns 400).
  Forks copy the selection but can change it independently. Both survive save/reload.
  New macOS conversations copy the defaults from Settings → Tools, initially all enabled
  except Shell. Later per-session edits affect only that session.

The macOS selector stays editable during generation, approvals, cancellation and configuration
saves. Checkboxes reflect the latest local choice immediately, with no pending badge or queue
indicator. The existing configuration drain saves only the final desired set once the active
operation settles, before the next command or turn. Streaming snapshots do not overwrite local
choices; toggling back to the saved set requires no write. The current operation (including
steered input and delegated work) keeps its original selection. Save failures remain visible
and block further writes until reconciliation, rather than silently retrying.

Availability history lives separately from the visible transcript in version-11 checkpoints;
versions 1–10 remain readable. Each update has a stable ID and a validated transcript anchor
outside tool-call/result batches. Restore preserves existing updates and records any changed
capabilities at the next request; legacy sessions initialize there without rewriting prior
history. Tool-free conversations with no previous availability need no policy entry.
Children initialize from their inherited selection and their own catalog/capabilities.
Forks copy availability history; clear removes it while retaining `disabledTools`, so the next
request initializes fresh policy. OpenAI compaction explicitly replays the latest covered
availability instruction alongside the opaque summary, then subsequent updates; policy is
not delegated to summary text. These changes facilitate prefix caching but do not guarantee
provider cache hits, particularly across catalog/model/configuration changes.

The bundled app's tool names are `list_files`, `read_file`, `search_text`, `edit_file`,
`shell`, `web_search`, `fetch_content`, `generate_image`, `create_illustration`, `inspect_file`, `inspect_media`, `show_file`, `take_screenshot`,
`delegate`, and `wait`.
Names are exact and case-sensitive; a custom backend accepts only its registered tools.
Enabling a tool does not install it, connect a provider, bypass approval, or grant screen
access. Screenshot use still requires a bound native adapter and OS permission. Tool
selection is not an OS sandbox: for example, leaving `shell` enabled still permits approved
shell file operations even if `edit_file` is disabled.

### Quick guide

In the macOS app, choose tools at any time; changes made during work apply to the next turn.
Direct API clients update selection while idle. To keep browsing available but disable shell
commands and direct edits, create with
`{"model":"deepseek/test","workspace":"/absolute/workspace","disabledTools":["shell","edit_file"]}`
(using an available model and existing workspace). Later PATCH that conversation with
`{"disabledTools":["edit_file"]}` to restore shell, or `{"disabledTools":[]}` to restore all
tools. Read `metadata.disabledTools` from the returned snapshot to display the saved choice.
Auto/manual approval remains a separate setting.

During tool execution, the chat indicator shows the current action instead of inserting a log entry for each call. Shell activity uses the call’s description, or “Running shell command” if none was supplied. If the provider signals a break after commentary or starts drafting a tool, **Reasoning** can reappear after the usual 500 ms delay. A recognized **Create Illustration** call uses **Creating illustration** while the draft is being written, without restarting an already visible indicator. Silence alone does not trigger it.

Each run of visible actions starts behind a collapsed badge: **Ran 1 tool** for one action or **Ran N tools** for several. Open the badge to see the tool cards, then expand a card to inspect its result. Failed, denied, interrupted, and unexecuted calls stay inside the run, without a warning icon on the badge. Successful activity-only calls remain hidden. Published outputs appear separately and end the preceding run; their publishing calls are not counted again. The badge appears as soon as the first visible action finishes. It stays above the live activity indicator and counts each subsequent action only when its result is final. This is display-only: stored calls, results, approvals, and provider context are unchanged.

## Session files: create an illustration, edit, inspect, and show

`edit_file` and `read_file` accept `scope: "workspace" | "session"`. Omitting scope or sending `null` retains workspace behavior. Session scope addresses a private, conversation-owned UTF-8 file (up to 256 KiB) by a single ASCII basename, not an arbitrary path into the profile. It works even when workspace tools are off. Scope never falls back to the other location. Workspace `read_file` streams ranges from UTF-8 files up to 256 MiB and returns the full-file revision. Each call still returns at most 400 lines and 32 KiB; the 1 MiB edit and search file limits are unchanged. Editing uses the same approval policy and unique exact replacement as a workspace edit. For example:

```json
{"scope":"session","path":"bindings.html","expected_revision":"new","old_text":"","new_text":"<!doctype html><h1>Bookbinding</h1>"}
```

Subsequent edits supply the returned SHA-256 revision and a unique `old_text`. `read_file` with `scope:"session"` and the usual line range returns the current text and revision. Forks inherit the versions in their copied history and can edit independently; clearing or deleting a session releases its ownership. An edit does not publish the file.

**Create Illustration** (under **Modify**) and **Show File** (under **Inspect**) are independent switches in the macOS session menu and **Settings → Tools**. Global defaults apply to new sessions; existing sessions retain their selection. You can draft without permission to publish, or publish an existing file without permission to draft. **Show File** also controls `inspect_file`, which has no separate toggle. General file editing remains a separate permission.

`create_illustration(path, expected_revision, html)` saves a complete, nonblank HTML document (up to 256 KiB of UTF-8) as a private session file. Use a single `.html` basename and `"new"` for a new file or the exact current SHA-256 to replace one. Manual mode requires approval. The result gives the path and revision, not a publication. The authoring tool supplies the native styling guidance when the model creates the drawing; the publishing tool does not.

The macOS system accent (`var(--exec-accent)`) is the default recommendation for interactive marks and selections, not a required palette. HTML that uses the variable follows accent changes in place; a prompt can request other colors or styling, and authored overrides keep their colors.

In the bundled catalog, old `inspect_html` or `show_html` opt-outs migrate to **Show File**, `read_html` to **Read File**, and `write_html` to both **Edit File** and **Create Illustration**. A legacy `show_visual` opt-out covers all four. An already-migrated `edit_file` setting remains edit-only; its original spelling is no longer available. Old publications remain readable.

The publication `path` is always a conversation-owned file or image, not a URL or workspace path. Use the exact session file `revision`, or the `sha256` from the owned image’s metadata.

- **`inspect_file(path, revision, width?, height?)`** inspects without publishing. For PNG/JPEG the model gets image metadata and, if it supports vision, the original pixels. For HTML/SVG the packaged macOS helper samples its own offline WebKit view and returns text, layout dimensions, observed error/policy-event counts and a viewport image for vision models. Width is 240–1,440 CSS pixels (default 640), height is 180–2,160 CSS pixels (default 360). There is no desktop or window capture. Turning off Show File stops private inspection pixels from being attached to later requests; it cannot retract content previously sent to a provider.
- **`show_file(path, revision, title, summary, preferred_height?, sources?)`** publishes that immutable revision directly in the macOS transcript, not as executable Markdown. `summary` is the recorded plain-text takeaway and accessibility description, not a visual placeholder. `preferred_height` is 180–520 points (default 320). Later edits cannot alter a publication. Managed raster images reuse the original asset; SVG is rendered as an image, not active markup.

HTML runs in a nonpersistent WebKit view **without direct file, network, or native tool access**. The viewer and private inspector apply Exec’s stylesheet before authored scripts run. Unpainted areas let the chat show through. Show File does not round published content’s corners. For HTML and SVG, with or without sources, `preferred_height` is an initial estimate. The row fits the document at the transcript width and resizes when content changes, between 48 and 32,768 points. Wheel and trackpad gestures scroll the transcript even at that ceiling; content beyond it is not given a taller row. Private inspection still uses the requested viewport above.

### Libraries, images and live data in HTML illustrations (macOS)

Write an offline fallback in `create_illustration`. To opt in to external inputs, declare up to 12 sources on the HTML publication’s `show_file.sources`. Omitted, `null` or `[]` keeps it offline. Each entry has a unique ASCII `name`, a `kind`, a fixed `source` and an explicit `refresh`:

| `kind` | What the viewer delivers | When it reads |
|---|---|---|
| `text`, `image` | UTF-8 plain text/CSV/JSON (4 MiB), or a PNG/JPEG data URL (64 MiB of image bytes) | `refresh:false` loads a static asset once per mount. `refresh:true` reads initially and about every 30 seconds while eligible. |
| `script` | A classic UMD/IIFE library (up to 4 MiB); workspace `.js` or HTTPS `application/javascript` / `text/javascript` | `refresh:false` only. Libraries normally load once per mount and are inserted in declaration order. |
| `stream` | A string for each complete SSE `data` message | `refresh:false` only: one open feed, not polling. At most one stream per publication; it must be public HTTPS `text/event-stream`. Omit `sha256`. |

To display a user attachment or generated PNG/JPEG without a workspace, use `<img data-exec-source="photo">` and declare `{"name":"photo","kind":"image","source":"asset:<UUID>","refresh":false}`. Use the ID of an image already available in this conversation. The viewer requires `show_file`, not `read_file` or `fetch_content`. The image is delivered as a data URL visible to all scripts in the document; direct `src="asset:..."` references do not work.

Older manifests with omitted or `null` `refresh` still poll text and images, never scripts. For text and images, `exec-source` supplies `detail:{name,kind,value}`; `value` is `null` on read failure. `<pre data-exec-source="notes"></pre>` and `<img data-exec-source="photo" alt="Survey site">` need no listener. For libraries, listen for `exec-library` on `window` with `detail:{name,available}` and check the expected global: insertion does not guarantee successful execution. Only scripts accept an optional `sha256` pin (64 lowercase hex characters). A pin verifies bytes, not safety; an unpinned library can change even at a versioned URL.

**Dashboard example.** Declare the fixed feed in `show_file` and install the matching listener in the published HTML. An upstream `data: 18.6 °C` followed by a blank line updates the temperature without waiting for a refresh:

```json
{"sources":[{"name":"temperature","kind":"stream","source":"https://example.org/station/events","refresh":false}]}
```

```html
<output id="temperature">No station reading available.</output>
<script>
window.addEventListener('exec-source', ({detail: {name, kind, value}}) => {
  if (name === 'temperature' && kind === 'stream')
    document.querySelector('#temperature').textContent = value ?? 'Station feed unavailable.';
});
</script>
```

**Access and privacy.** Only the authenticated loopback desktop can use these read-only POSTs. Both accept only the completed `show_file` **result message UUID** and declared name, e.g. `{"publicationID":"<result UUID>","name":"temperature"}`:

- `POST /v1/conversations/{id}/illustration-source` returns one `{"value":"…"}` for text, an image or a script.
- `POST /v1/conversations/{id}/illustration-stream` opens one upstream GET and returns NDJSON `{"value":"…"}` records for the declared stream. The page receives named messages only; there is no `WebSocket`, `EventSource` or `fetch` bridge, or way to supply a URL, headers or request body upstream.

The backend verifies the publication and current **Show File** permission. HTTPS also requires **Fetch Content** and a fixed public URL on port 443; no redirects, proxies, cookies or credentials. Only non-stream sources can use a workspace-relative path; this requires workspace tools and **Read File** (no absolute paths, hidden components, traversal or symlinks). Authoring, publishing and private inspection do not read sources. A paired iOS client can request a declared image only: `POST /v1/conversations/{id}/illustration-image` takes `{publicationID,name}` and returns one validated PNG or JPEG as a data URL in `value`. Visible interactive illustrations load missing images automatically and reuse the conversation cache; the mobile endpoint cannot read text, scripts or streams. There are no per-read approval prompts. Disable the relevant permission before viewing to prevent reads; revocation cannot undo a disclosure. The server sees the URL (including path and query), IP and timing. Keep secrets out of URLs. Every script can read and display delivered workspace data; the reader does not send values to the model or append them to history.

**Stream limits and endings.** The host admits two concurrent streams (503 when full) and rechecks permission while open. Per request: 10 s to open, 45 s without a data message, 2 MiB total, 8 KiB per line, 16 KiB per event, at most 1,024 messages and 8 messages per second. Only complete UTF-8 `data` messages are forwarded; SSE comments, IDs and retry hints are not. The Mac serializes delivery to the page and retains the newest 16 pending samples if a slow dashboard falls behind. Use it for current readings, not a lossless event log.

- Clean upstream EOF discards any unfinished message and sends `{"control":"end"}`. The viewer keeps the last value (or fallback) and does not reconnect during that visibility period.
- At 299 s, just before the 300 s hard deadline, a healthy lease can end with `{"control":"renew"}`. If the viewer received a value on that lease and is still eligible, it opens a newly authorized POST. Neither control record is a page event.
- A limit, timeout, malformed stream or transport failure is not a renewal. A genuine failure while visible delivers `value:null`; no retry loop runs. A new visibility period can open a fresh stream.

**Presentation lifecycle.** A verified publication with sources runs only while its row is exposed in the focused macOS transcript session and window, with the app active. Reads also require its **native read footprint** to be exposed. For that check the transcript uses the reader’s scroll anchor or bottom pin, counting every source-backed row at its published `preferred_height`, not its measured DOM height. A library can enlarge a chart for display, but cannot enlarge its read footprint or shift the footprint of a neighbouring publication. A visible chart can therefore keep displaying the last value while polling and streaming are stopped.

For HTML with declared image sources, each new guest stays blank while its initial images are pending. It reveals the illustration after those results arrive and the page has had a chance to draw them, or lets the page show its own fallback if an image is unavailable. Later refreshes update the visible illustration in place. Text and stream sources do not hold up the first paint.

When the row is offscreen or loses focus, the viewer cancels reads, closes the feed and discards the guest page without synthesizing source errors. When the same mounted slot becomes visible again, it rebuilds the page and replays the last native value for each source, including loaded libraries without refetching them. JavaScript-local state resets; a recycled row is a new mount and can load its sources anew when eligible.

## Wait tool

The service registers `wait` independently of `--workspace-tools`. Its required arguments are:

```json
{"duration_seconds":60,"description":"Waiting for CI checks","wake_prompt":"Check the existing CI run. If still pending, wait again."}
```

`duration_seconds` is an integer from 1 to 86,400. `description` is nonempty single-line display metadata, at most 160 UTF-8 bytes. `wake_prompt` is nonempty text, at most 4,096 UTF-8 bytes. Unknown fields and NUL bytes are rejected. The wait itself needs no approval; subsequent actions retain their usual validation and approval rules.

The call pauses the current operation and must be the only tool call in its response, with a model step remaining for continuation. Mixed batches and last-step waits fail before execution. Expiry returns `{"elapsed_seconds":60,"wake_prompt":"..."}` as ordinary tool output; the runner continues in the same operation. Rechecking may lead to another one-shot wait, subject to the normal step limit, never an unbounded recurring schedule. The prompt does not grant authorization or permit automatic retries of failed/interrupted actions.

While waiting, `operation.state` remains `running`, `activeToolCallID` identifies the call, and `activeToolName` is `wait`. The latter is derived metadata, also included in catalog summaries; older clients may ignore it. Stop, deletion, and shutdown cancel the timer and await settlement. Restart marks unfinished waits interrupted, without resuming timers or inference. New steering input queues for the next model decision rather than waking early. Disconnecting an observer or closing a session window does not cancel backend work.

## Approval without a connected client

In manual mode, an action remains `awaiting_approval` until an explicit matching approval/denial or cancellation. There is no automatic expiry or requirement for a client to stay connected. Reconnecting obtains the same pending approval. Service shutdown interrupts pending work; restart clears approvals and never grants or replays them.

## Streaming contract

`Content-Type: application/x-ndjson`. Each UTF-8 line is a JSON object, **not SSE**:

1. Initial frame: `{type:"snapshot", snapshot:ConversationSnapshot}`.
2. Later frames: `{type:"runtime", event:RuntimeEvent, snapshot?:ConversationSnapshot}`. Settings settlement may also emit `{type:"snapshot", snapshot:ConversationSnapshot}` without an operation ID.
3. Text events have `type:"text"`, `messageID`, `delta`. Append only the delta.
4. Every non-text event carries a complete snapshot. Replace/reconcile, not append the transcript again.

Runtime events always contain `conversationID` and `operationID`:

| Type | Additional fields |
|---|---|
| `operation` | `state` |
| `message` | `messageID` |
| `text` | `messageID`, `delta` |
| `approval` | `approvalID` (null when withdrawn/resolved) |
| `tool_started` | `callID` |
| `tool_finished` | `callID`, `messageID`, `outcome` |

`responseGap` means the provider explicitly reported a break in visible output. OpenAI Responses signals this when an assistant commentary item completes or a reasoning item starts. `generatingToolArguments` means the provider started a function-call item or streamed argument bytes. The additional `generatingIllustration` flag identifies drafting an offered `create_illustration` call; other or unidentified calls stay generic.

These display flags are present only while true on live transcript snapshots. Treat omission as false, including on older hosts. They carry no reasoning text, partial arguments, call ID or executable call. The phase clears on resumed visible text, retry, cancellation or response finalization; it is never restored from disk. A phase transition refreshes the existing assistant message, including for clients reading a paged transcript.

`activeToolCallID` identifies live executor ownership, including cancellation cleanup. It is null while preparing, awaiting approval, saving intent, and after settlement. Resolve a non-null ID against finalized assistant calls. Null does not imply the whole operation is idle. This field is never restored from durable intent.

`tool_started` means the executor was entered after approval and successful intent checkpoint, not that effects succeeded. Every finalized call receives one `tool_finished` result event, including denial, preparation failure, interruption, and non-execution. Terminal outcomes are `completed`, `denied`, `failed`, `interrupted`, `not_executed`. Delegation may also persist a nonterminal `running` tool message (see [incremental delegation presentation](#incremental-delegation-presentation-contract)); it emits only `message` updates until settlement. Calls that never enter their executor have no start event. Message events still accompany tool results; reconcile by message ID. Abrupt exit can prevent delivery; reconnect/recovery uses snapshots, not replay.

Tool events are not durable acknowledgments. A result may precede its checkpoint. A completed tool result remains completed if cancellation arrives after publication; cancellation at the executor/result handoff is conservatively interrupted with possible effects.

Subscription and initial snapshot have no update gap. There is no replay cursor, heartbeat or automatic reconnection. Streams stay open after terminal operations to observe later turns. Slow observers are disconnected rather than blocking inference: queues are bounded to 5 MiB (one larger snapshot is permitted). Clients bound responses/frames to 32 MiB. Reconnect explicitly after interruption; never resubmit automatically. The macOS and iOS conversation views use incremental `/sync` reads instead of this event stream; native screenshot requests still use their separate authorized channel.

```sh
curl http://127.0.0.1:8765/v1/health
curl --no-buffer http://127.0.0.1:8765/v1/conversations/CONVERSATION_ID/events
```

## Shutdown and recovery

`service.close().await` stops accepting connections, disconnects observers/partial requests, settles catalog mutations, cancels runs, awaits cooperative provider/tool cleanup and final checkpoints, then closes the manager/store. Noncooperative adapters can delay shutdown. Normal shutdown releases the TCP listener and removes the store lock. Forced termination is not a clean tool shutdown.

Crash recovery never resumes work or steals ownership. Verify the old host and its tool processes have stopped, then explicitly remove only the stale `conversations/.lock` for that profile. See [architecture.md](architecture.md#storage-and-recovery) for interrupted intent, missing results and possible side effects.

Tests cover these contracts with fake providers/transports and real network-bound TCP connections/subprocesses. Live OpenAI/DeepSeek, Linux deployment, browser OAuth, native OS permission behavior and Swift UI integration are not claimed verified.

## Context after failure or interruption

Failed and interrupted assistant replies remain in provider context, including partial
text or a notice when no text was returned. A runtime annotation marks them as incomplete
and states that no tool calls from that response executed. Unfinalized calls are never
replayed. Finalized calls retain their paired results, including failed, denied,
interrupted and unexecuted outcomes. Streaming output, running tool progress and
transcript-only compaction activity remain excluded. Stable context IDs, recovery and
compaction use the same projection; saved transcript text and status are unchanged.
Nothing resumes or retries automatically after failure or cancellation.

## Steering

Steering targets an exact active operation; stale, cancelling or settling operations
return 409. Ordinary turn submission still rejects a busy conversation. Accepted steering
input is observable in `pendingInput` (up to 32 messages), checkpointed by the runner while
streaming, awaiting approval or executing, and incorporated only after all finalized calls
have outcomes. The `input` event contains `messageID`; later message events reconcile the
same ID when incorporated. Steering is additive: the in-flight provider response and its
tool-call batch finish normally, including preparation, pending approvals and execution.
New input neither withdraws approval nor supersedes calls already requested by that response.
The model receives the results and queued input together at its next decision. Use explicit
denial or cancellation to stop an action; steering does not grant approval or cancel work.

Like turn submission, 202 is in-memory acceptance, not a durable receipt. A crash before
its checkpoint can lose newly accepted input. Checkpointed pending input survives restart
but never starts inference itself; the next explicit turn incorporates it before new input.
Cancellation or step-limit failure can retain pending input for that next explicit turn.
Version-3 checkpoints retain pending input; older versions are read conservatively.

## Sub-agent delegation

Top-level sessions created through the session API, restored sessions, and explicit forks
expose `delegate({"task":"...", "title":"Parser review"})` for one child or
`delegate({"tasks":[{"task":"first independent task", "title":"Parser review"}, {"task":"second independent task", "title":"Test review"}]})` for concurrent
children. Supply exactly one form. The tool waits for all children and returns results in
task order; ordinary tool calls remain sequential. This reuses the existing agent runtime:

- The manager persists a normal child conversation before inference. Its optional
  `metadata.parent` is `{sessionId, operationId, toolCallId}`, identifying the managing
  session and the exact delegation call. Top-level sessions omit `parent`; clients must
  tolerate its absence. The explicit `title` supplies the child's initial title; `task` supplies its first user message.
- Children inherit the parent's model, workspace, settings and frozen workspace
  instructions. They do **not** copy its transcript, opaque provider state, attachments,
  or transient native screen-access grants. Put necessary context in `task` (nonempty,
  at most 16 KiB). Workspace files are shared, not sandboxed or worktree-isolated.
- The child uses ordinary tools and the inherited approval policy. Approvals remain on
  the child's session and are resolved through its existing approval endpoint. The parent
  waits without requiring a frontend to remain attached. Child sessions do not expose
  `delegate`. Each session has an independent 128-model-step budget; child steps do not
  consume the parent or sibling budgets.
- Each task is nonempty and at most 16 KiB; batches contain one to eight task objects.
  Every task requires a nonempty, single-line `title` of at most 60 characters, with no
  control characters. All tasks and titles are validated before any children are created.
  The entire batch reserves against an eight-child **parent user-turn** limit before any
  child starts. Cleanup and compaction do not refund reservations. Queued steering input
  resets this budget only when consumed at the safe boundary after previous executors
  settle, even though the operation ID stays unchanged. Coalesced inputs share one budget;
  replay protection remains operation-wide. Avoid conflicting writes to shared files.
- Each settled child's bounded result is checkpointed in the parent's running tool message,
  then that child is deleted immediately, without waiting for its siblings. This includes
  child failures and user cancellations. Failed checkpoints retain the child
  and the in-memory result for inspection, block further saves/work on the parent, and
  never trigger cleanup or retries. Failed deletion retains the saved result and any
  session not actually removed; cleanup is not retried by the final-result hook. Automatic
  cleanup also never retries a failed explicit deletion of the same child.
- The tool continues owning all remaining executors and returns **one combined result to
  the parent model only after all children and their checkpoint/cleanup attempts settle**.
  Results stay in original task order. A failed child never retries or cancels siblings;
  single-child failure retains a failed tool outcome. Batch results report each child
  separately. Combined text is at most 32 KiB UTF-8, including task headings, child IDs,
  truncation markers and terminal notices, divided fairly among children.
- Stopping the parent cancels unfinished children and waits for executor cleanup,
  result checkpoints and child deletion. Completed answers remain saved; cancelled
  children are removed only after their interrupted results are saved in the parent.
  Cancellation during batch creation stops further creation and cleans up acknowledged
  children without starting their inference. Storage failures retain affected sessions
  for recovery, as above. Restart retains partial results and any remaining children,
  marks unfinished operations interrupted and resumes neither inference nor cleanup.
  Active forks omit running partial tool messages and their unresolved calls, never
  turning them into completed context. New turns/compaction on a child are blocked while
  its managing operation is active; approval, steering and cancellation still use the
  child's own IDs.
- Deleting a running child cancels its operation and waits for executor cleanup; its
  parent receives a `cancelled by user` tool result and continues without retrying.
  Deleting a parent cancels the entire family and deletes its sub-agents in the same
  request, children first. Deletion remains pending until tool cleanup has settled.
  Storage failures stop the cascade without retrying, retaining
  the parent for inspection. Managed files, images and shell logs use the existing
  reference checks: assets referenced by independent sessions/forks are preserved,
  and unreadable records conservatively block asset cleanup. Explicitly forking a
  child creates an independent top-level session, outside the deletion cascade.

Children appear in ordinary catalog/snapshot endpoints while retained. Delegation tool
cards show task inputs and results, not links to child sessions. macOS provides compact,
single-line, undated child rows beneath the parent title, followed by its shortcut,
workspace and date line. Child rows span the group width, share the parent's horizontal
padding, and use the footer's font size. Native row height grows and shrinks with the
children without replacing the parent row. Clicking a child opens its transcript and
composer; steering uses the child's active operation, including while awaiting approval,
and never starts a competing turn. Child rows show approval/attention indicators but
no spinners or arrows, and are not standalone sessions or keyboard-shortcut entries.
There is no Sub-agents menu
or parent-navigation button. Children disappear after their results are saved; the
parent's saved tool result remains. Explicit child deletion returns selection to its
parent without disabling/dimming the sidebar. Explicit macOS deletion of a running
session, or a parent with running children, requires native confirmation with Cancel
as the default; idle deletion and automatic cleanup do not prompt. Local unsent drafts
are preserved if automatic cleanup occurs while the user is composing.
Version-9 records persist the parent relationship. Version-10 records add delegation
progress; versions 1–9 remain readable. Partial publication requires at least version 10
and never downgrades version-11 availability history. Low-level embedders using
`AgentManager::create` retain control over
their explicit tool list; `create_session` and `fork` require an `Arc<AgentManager>` to
install delegation safely.

### Incremental delegation presentation contract

Reuse the existing tool message, not an extra transcript row or provider message:

```json
{
  "role": "tool",
  "id": "stable-message-uuid",
  "callID": "original-delegate-call-id",
  "outcome": "running",
  "text": "Task 2\nChild session: child-uuid\n\nBounded answer",
  "details": {
    "type": "delegation",
    "total": 2,
    "results": [{
      "taskIndex": 1,
      "sessionId": "child-uuid",
      "outcome": "completed",
      "text": "Task 2\nChild session: child-uuid\n\nBounded answer"
    }]
  }
}
```

`taskIndex` is zero-based original input order. `results` contains only settled children,
ordered by that index, with child outcomes `completed`, `failed` or `interrupted`.
`text` is ready for the existing result body: ordered sections joined by blank lines.
The first settled child creates this message; subsequent children and final settlement
replace it using the same `id` and `callID`. There is no empty placeholder. The existing
`message` event carries each checkpointed update; `activeToolCallID` stays on the delegate
through execution/cleanup. **`running` is not a terminal tool outcome**: no
`tool_finished` event or provider-visible tool result is produced for partial updates.
At final settlement the message receives the ordinary terminal outcome and one
`tool_finished` event; its details survive failure/cancellation/recovery.

Snapshots and `/sync` include the same message. The sync cursor already includes the
mutable tail message, so clients reconcile by ID rather than append another result.
Intermediate reads can see an unacknowledged checkpoint; `storageError` marks a failed
save, and no child is automatically deleted until its own result's save succeeds.
The sum of child `text` fields plus separators fits the same output budget (not 32 KiB
per child); envelope/structured metadata is additional bounded overhead.

For `shared/ExecTranscript`, map the message's `text` and `outcome` to
`ToolDisplayResult(text:outcome:)` for the original delegate call and retain the active
execution state from `activeToolCallID`. `ToolPresentation` already shows delegate inputs
and `result.text` in the result body. Decode the new `delegation` details and `running`
outcome without treating result presence alone as completion; no card layout change is
required. The backend does not synthesize progress hints or unfinished-child text.

Read-only catalog access (`AgentManager::snapshot` / `observe`, HTTP snapshot, `/sync`,
`/events`) remains available during child deletion reservations, until actual catalog
removal. The mutation-capable `get` handle and all mutation reservations stay guarded.
After removal, new reads return 404; a failed deletion leaves the session inspectable.

Sub-agents cannot use `generate_image` or `take_screenshot`: definitions and executors
are removed from new and restored children. Delegation returns text, not image ownership.
Generate or capture managed images in the parent conversation.

## Session library

`metadata` contains `title` (nullable before first input), `manuallyNamed` and `activityAt`
(Unix milliseconds). The first prompt supplies a fallback title; manual names are retained.
Rename/model changes are idle-only and checkpointed before publication. Forks preserve
transcript IDs and frozen instructions in an independent conversation; they never resume
work or mutate the source. Forking does not wait for an active turn: the backend snapshots
under the conversation lock, omits streaming assistant output and queued input, and keeps
completed tool results with their matching calls. Calls without results are omitted rather
than resumed or replayed. The fork has no live operation or approval; an active source
operation is marked interrupted in the copy. Opaque provider context and usage are cleared
for active forks so continuation is rebuilt from the retained transcript. Existing failed
or interrupted transcript entries remain unchanged. Shell/image resource references are
shared until the last referencing fork is deleted; transient native permissions are never forked.

`GET /v1/library` returns `automaticTitles`, `defaultModel` (nullable), `defaultDisabledTools`,
new-session `settings`, `order` (up to 10,000 unique conversation UUIDs) and `folders`.
`PATCH` updates only supplied fields (including individual `settings` fields); `PUT` replaces
the configuration. Omitted creation model/settings use library defaults; workspace remains
explicit. Order IDs missing from the catalog are harmless and ignored. Unlisted sessions
follow in stable ID order.

`library.json` is atomically saved in the private conversation store. Failed library writes
block library edits and creation from defaults until reload. Existing conversations can
still run. Corrupt library data fails startup rather than silently resetting preferences.
Clients retain their own selected session, drafts, windows and scroll state.

Accepted library updates/patches, session creation, forks and deletions own their settlement
and publication even if an embedded caller drops its future (or an HTTP client disconnects).
`GET /v1/library` returns 409 while a library write is pending, never the old configuration.
A fresh successful GET can resolve a lost client acknowledgement only after settlement; a
GET started before the write cannot. A failed storage acknowledgement leaves reads at 500
until profile reload, even if the file was committed. Neither pending nor failed reads clear
client write uncertainty. Existing conversations can still execute independently.
Detaching is not cancellation and is not authorization to resubmit. A failed creation/fork
acknowledgement may follow a committed write; its session remains catalogued but closed to
new work until explicit deletion or reload, preserving potentially shared asset ownership.

### Session folders

Folders are flat library metadata, not filesystem directories. To create, rename, reorder
or remove folders, send the complete desired `folders` array in `PATCH /v1/library`:

```json
{
  "folders": [
    {
      "id": "cbfb5282-361d-46df-b752-04a299da94be",
      "name": "Work",
      "sessions": ["c9ba339c-37bc-4113-af8c-a258e9c6ebda"]
    },
    {"id": "6fcac9ea-30a8-4597-b691-a3cbffd17191", "name": "Later", "sessions": []}
  ]
}
```

- Array order is the manual folder order. Each `sessions` array lists root session IDs in
  manual order within that folder. Neither array changes the global conversation `order`.
- Supply a unique UUID per folder and a nonblank name of at most 512 UTF-8 bytes without
  control characters. Empty folders are valid. The library allows up to 10,000 folders and
  10,000 memberships total, subject to a 1 MiB limit on the serialized configuration.
- A root may appear at most once across all folders. To move it, remove it from one list
  and insert it in the other in the same request. Use existing root IDs exactly as returned
  by the catalog. Subagents follow their parent via `metadata.parent` and cannot be listed
  separately. Invalid assignments reject the entire update.
- Removing a folder preserves its sessions. Deleting a root removes its membership but
  keeps the folder, even when empty. On restart, missing transcripts are filtered out;
  unreadable transcripts retain their grouping for repair.
- `PATCH` without `folders` preserves them. `{"folders":[]}` clears all folders. Older
  saved libraries and full `PUT` requests that omit `folders` default to an empty array.

### Deletion recovery

Before removing a transcript, the manager saves a private `conversations/.<id>.deleting`
manifest containing only that session's known asset ownership and parent ID. The manifest
survives until assets are removed or have another durable owner. Neither restart nor a
failed acknowledgement automatically retries deletion. In particular, an explicit retry of
DELETE can confirm an already-missing transcript **only** with owned deletion intent;
ordinary missing records are not silently accepted.

If asset storage is unavailable, another record is unreadable, a possible owner has an
unacknowledged creation/fork write, or cleanup fails, the manifest remains recoverable.
Uncertain in-memory ownership alone cannot retire durable cleanup intent. Pending cleanup
IDs whose transcripts are gone appear in the existing
`unreadable:true` catalog entries and reject ordinary reads/work. Inspect the profile, repair
or explicitly delete blocking unreadable records, then explicitly DELETE the pending ID
again. Deleting a parent also includes pending child manifests after restart. Do not delete
manifests to dismiss these entries: doing so discards cleanup ownership. Corrupt or unsafe
manifests fail startup without overwriting them. Explicit recovery tolerates partially
committed asset unlinks, but never sweeps unreferenced assets, follows unsafe links, or
guesses ownership from corrupt transcripts.


## Credential lifecycle

Missing credentials do not prevent startup, browsing, renaming, forking or deleting saved
conversations. Inference/discovery fail safely before transport without a configured key.
DeepSeek API-key onboarding is an explicit local credential write, not a live validation
request. `connected` means a credential is configured, not that the service verified it.
Statuses contain `id`, `name`, `connected`, `source` (`json` or `environment`), `manageable`
and `blocked`. Environment credentials override JSON and cannot be changed through the API.

The manager checks provider status before admitting a credential write during active work: a blocked,
externally managed, or unknown account is not a new connection. Credential writes
remain owned after client disconnect. Failed write acknowledgements block that credential
source until reload; no retry or permission repair is performed. Requests containing keys
must never be logged. Keys never appear in snapshots, events, provider statuses or errors.

## Unreadable conversations

Conversation summaries include `{id,unreadable:true,title:"Unreadable conversation"}` for
corrupt, unsupported or oversized owned regular records. They are never loaded as runnable
context or overwritten. GET/turn/configuration requests for those IDs return 409. Explicit
DELETE removes the retained file durably. Valid conversations remain usable. Symlinks,
special files, unknown JSON filenames, changing file identities or lost/foreign ownership
remain whole-store integrity failures. Library metadata corruption also fails startup.

## Provider services

`POST /v1/search` accepts `{model,query}` and returns `{query,answer,sources:[{title,url}]}`.
The standalone registry also registers `web_search` as a runner tool, independently
of workspace file/shell opt-in. Queries are public single-line text (DeepSeek: at most 128
characters); results contain up to ten unique credential-free HTTPS source URLs and bounded
excerpts. Sources and excerpts remain untrusted evidence. This is not URL fetching and
executes no JavaScript. Search consumes provider service access and is never retried.

`GET /v1/providers/deepseek/balance` returns `{amount,currency}` arrays, keeping exact decimal
amounts as strings rather than floating point. These services use bounded JSON bodies,
provider deadlines and explicit cancellation. Read-only results started before a credential
change are rejected instead of being presented under the new account. They do not mutate
conversation context unless invoked as a runner tool. `toolsEnabled` in health describes
workspace file/shell tools only; search, fetch, image generation and optional native capture are independent.

Live provider compatibility is unverified;
tests use synthetic credentials and fake transports, not the live service.

## Public content fetching

`POST /v1/fetch` accepts `{url}` and returns `{url,contentType,text,truncated}`. The same
operation is registered as `fetch_content` in the standalone runner. No provider credentials, website credentials, cookies or ambient proxies are
used. Public HTTPS port 443 only; all resolved addresses must be public, and the HTTP client
is pinned to those addresses while retaining ordinary TLS hostname/certificate validation.
The connected peer must match a validated address. This improves on Swift's DNS preflight,
which resolved the hostname again at connection time.

At most three redirects are followed with fresh URL/DNS validation. Ordinary HTTP redirects
are upgraded to HTTPS before requesting them; nonstandard ports and credential-bearing URLs
are rejected. There is a 30-second overall deadline, 1 MiB download bound, and 24,000-byte
UTF-8 output bound. HTML is parsed by scraper/html5ever; script/style/template/head content
is excluded. Plain text, JSON, XML and HTML are supported when UTF-8; invalid encodings,
binary/PDF content, oversized bodies and empty extracted content fail explicitly. No
JavaScript execution, browser sessions, login or automatic retries. Returned text is
untrusted evidence, never a generated summary. Tests use fake DNS/transports; no live
website compatibility or hostile-network sandbox guarantee is claimed.

## Effort, provider context and token usage

Session settings accept optional `effort`: null means the provider/model default. DeepSeek
supports explicit `none` (thinking disabled), `low`, `high`, `max` (thinking enabled).
Unknown DeepSeek effort IDs fail before transport; actual model availability is still
provider-dependent. `effort ID LEVEL` or `effort ID default` updates an idle session.
Models may advertise `efforts:[{id,name}]` and `defaultEffort`. OpenAI reads them from
that account's visible Codex catalog (`client_version=0.177.3`), excluding `ultra` and
`persistent` from both: these are Codex modes, not Responses request efforts.

`acceptsImages` and `acceptsAudio` are independent, optional input capabilities for the
selected model and account. OpenAI derives them from `input_modalities`, not the model
name or its output formats. Unsupported user image input fails before inference; see
[native audio input](#native-audio-input) for file delivery.

Successful responses may publish `usage:{inputTokens,outputTokens,totalTokens}` in snapshots.
Counts are optional provider measurements, not estimates or attributable account cost.
Usage is cleared for a new response/model selection rather than presenting stale values.
Snapshots additionally expose nullable `contextUsage:{tokens,limit}` from provider measurements and model metadata; clients may calculate a display percentage. See runner-owned compaction below.

Opaque per-conversation provider state is stored in version-4 checkpoints, never in API
snapshots or user/model transcript text. DeepSeek retains reasoning only as needed to echo
completed assistant tool calls in later requests. Reasoning streams are bounded at 4 MiB;
combined opaque state is bounded at 8 MiB. Partial/failed streams cannot commit staged
provider state or measurements. Versions 1–13 remain readable. New records start at version 9
and upgrade as needed for delegation progress (10), runtime tool availability (11), cleanup
after clearing a session (12), or native audio selections (13).
Thinking and non-thinking responses still require supported completion and `[DONE]`. The
chat runner retries an invalid or incomplete response once using the same request, without
committing partial output or rerunning prior tools. Separately, the OpenAI Responses and
DeepSeek chat transports silently retry connection establishment up to twice before any
request is sent. Cancellation and the original deadline still apply. HTTP errors, lost
responses and broken response bodies are not grounds for reconnecting; the provider may
already have processed the request. Token exchanges are never retried. Mock transport
tests do not verify live model effort availability or service compatibility.

## Provider routing

Standalone composition uses a provider registry. Discovered IDs are qualified (for example
`deepseek/deepseek-chat`) and include optional `provider` metadata; clients should treat model
IDs as opaque values. Existing unqualified DeepSeek IDs remain aliases for the configured
default provider. Credential and balance routes continue to use provider IDs such as
`deepseek`, not model IDs.

The registry owns per-provider opaque context envelopes. Switching models/providers is
idle-only; each provider receives only its own saved state while generic completed history
remains conversation-owned. No mutable response context is shared across conversations.
Embedding can register additional ChatProvider implementations; the standalone service
registers DeepSeek and OpenAI subscription adapters. Concrete wire models remain inside their adapters.

Discovery keeps last-successful catalogs in memory and private JSON, falls back with explicit warnings on
refresh failure, and invalidates cached data around credential changes. Read
`GET /v1/model-warnings` after discovery to inspect safe diagnostics; no provider bodies or
account identifiers are exposed. Disconnected providers are excluded. Account-scoped model/account metadata is persisted privately in `metadata.json` and restored conservatively as stale. Unreadable/insecure optional caches are not repaired and do not block history. Discovery does not retry automatically.

## Shell filesystem access

Approved Bash commands start in the selected workspace and run with the
backend process's normal OS or container permissions on macOS and Linux.
Exec does not apply its own filesystem or network sandbox. Workspace selection
is a starting directory for the shell, not a read or write boundary. The shell
starts without user startup scripts and uses a cleared environment with a fixed
`PATH` and the normal `HOME` and `TMPDIR` values. On macOS, a call that selects
attachments uses temporary staging as `TMPDIR` for that call.

The built-in read, list, search, and edit tools still stay in the selected
workspace. Shell approval behavior is unchanged.

## Retained shell logs and resource references

Managed workspace shells retain combined output in private `PROFILE/shell-logs/UUID.log`
files (0600, parent 0700), up to 64 MiB per invocation. Output is still drained after the
retention limit; truncation/write/drain failure is reported as a partial log, never a full
one. A truncated tool result points to the retained file for a separate inspection rather
than repeating the command. Managed logs are available through the authenticated log API.
`description` is optional shell-call display metadata; it
never changes the exact command or authorization. Embedders using `create_workspace_tools`
without a log store keep bounded output only; standalone workspace tools use managed logs.

Snapshots/checkpoints expose `resources:[{id,callID,kind:"shell_log"}]`. The runner reserves
these references with execution intent before effects. A reference does not prove a file
exists or the command started: cancellation/recovery may leave only a reservation.
`POST /v1/logs/:id` with `{offset,maxBytes}` reads up to 32,768 bytes and returns
`{text,offset,nextOffset,totalBytes,endOfFile}`. Offsets count raw bytes; text is UTF-8-lossy
when a boundary splits a character. EOF is a point-in-time file observation, not proof that
an active command or output capture completed. Unreferenced IDs return 404. Log output remains untrusted data.

Forks retain shared references. Deleting a conversation durably removes its checkpoint,
then removes logs only when no remaining conversation references them. Fork creation is
excluded from deletion cleanup until its record settles. Unreadable sessions cause
conservative retention because their references cannot be proven absent. Cleanup failures
can occur after deletion took effect; inspect state, never automatically repeat deletion.
Abrupt crashes can leave orphan files; they are not automatically promoted or replayed.
Version-5 records retain resource references; earlier record versions remain readable.

## Typed tool details

Tool transcript messages may include `details` on completed outcomes only:
- `{type:"edit",path,diff,truncated}`: applied edit and a bounded contextual unified diff.
- `{type:"search",result:{query,answer,sources}}`: source-bearing search evidence.
- `{type:"page",content:{url,contentType,text,truncated}}`: directly fetched page text.

Pending edit approvals expose the same edit preview in `approval.details`; this is a
proposal, not evidence of execution. Denied, failed, interrupted and not-executed results
have no applied details. Diff previews over 64 KiB are explicitly truncated and must not
be treated as complete patches. The exact prepared replacement/revision remains the
authority for execution. Typed details are presentation data: provider context still sees
neutral tool text/outcomes, not frontend rendering structures. Legacy text-only executors
remain usable; richer executors produce text and typed details in one execution, never
repeat a tool merely to obtain presentation metadata.

## Search-model selection

Session/new-session-default settings accept optional `searchModel` (null follows the chat
model). `search-model ID MODEL` or `search-model ID default` updates an idle session. The
runner supplies this configuration to the search tool; the model cannot silently choose
a different provider through tool arguments. The provider registry routes qualified search
models independently of the main chat model. An explicit cross-provider choice sends public
search queries to that selected provider, so frontends must present the selected search
model/provider accurately. There is no implicit cross-provider fallback on failure.

`configure` updates prompt/approval policy while preserving effort/search selection.
Version-6 records persist this setting; versions 1–5 remain readable with no search override.

## OpenAI subscription authentication

Standalone startup registers `openai` alongside `deepseek`. OpenAI is ChatGPT/Codex
subscription access, not public API-key authentication. An absent OpenAI entry is disconnected
and never prevents local history access. `OPENAI_SESSION_JSON`, when explicitly supplied,
overrides only the OpenAI JSON entry and remains externally managed: expired environment
sessions cannot be rotated or disconnected through the API. Malformed credentials fail
closed; the service never repairs an insecure credential file.

| Method | Path | Contract |
|---|---|---|
| POST | `/v1/providers/openai/connect` | `{}` → `202 {attempt,authorizationUrl}` |
| GET | `/v1/connection-attempt` | Nullable `{id,provider,state,error}`; never includes the authorization URL |
| POST | `/v1/connection-attempt/cancel` | `{operationID:attemptID}` → `202 {accepted:true}` |
| DELETE | `/v1/providers/openai` | Local disconnect after one remote revocation attempt; failed revocation may follow successful local removal |

The manager owns one connection attempt, excludes account changes/new turns during it,
and keeps history readable. Attempt states are `running`, `completed`, `failed`, and
`interrupted`. Authentication continues independently of a dropped HTTP caller; an explicit
cancel targets its exact attempt. Shutdown cancels the attempt and awaits its settlement.
The challenge URL is returned only to the initiating HTTP client, never logged or
included in provider status. Do not log this response. Swift opens the system browser
without printing the URL. The auth status and cancellation HTTP endpoints observe/control it.
DeepSeek keys are configured through the provider HTTP endpoint or private startup credentials.

OpenAI authentication uses random state/nonce, S256 PKCE, an IPv4 loopback-only callback on
port 1455 at `/auth/callback`, bounded HTTP parsing, exact Host/state validation, unique query
fields and a five-minute callback deadline. No public OAuth callback or remote login proxy
is provided. Identity acceptance requires RS256 verification against the fixed OpenAI JWKS
origin, exact issuer, audience/authorized-party, expiration/not-before, nonce and subject.
The access-token account claim is read only for routing after an authenticated HTTPS token
exchange; locally decoded JWT claims are not treated as proof of authorization.

The provider-owned JSON session has `accessToken`, `refreshToken`, `accountId`, `subject`,
`expiresAt` (Unix seconds), and `requiresReconnect`. Never expose it in UI, logs, tools or
conversation state. Credential updates serialize across both providers and preserve the
other entry. Refresh is single-flight across conversations. Before sending a rotating
exchange, persist `requiresReconnect:true`; only after a valid replacement is durably saved
may credentials be released. A lost response, changed account, invalid replacement or failed
save leaves the session blocked. Restart cannot reuse that consumed token. Cancellation of
one inference detaches from refresh; shutdown waits for rotation/persistence to settle.
There is no automatic token-exchange retry. Reconnect explicitly after inspecting status.

OpenAI Responses requests disable storage, request encrypted reasoning, use strict tool
schemas and preserve complete output in provider-owned per-conversation state. Deltas are
provisional: terminal text snapshots replace them, and calls/state/usage become valid only
on terminal success. Completed output items omitted from terminal output are retained;
failed/incomplete responses release no calls. Opaque context is account-bound and checked
against completed transcript text/calls. The runner does not interpret Responses JSON.
Redirects, cookies, ambient proxies and retries are disabled. JSON account/auth requests
have a 30-second deadline; image responses and complete Responses streams have a 600-second
bound (Responses headers: 120 seconds). SSE output is bounded to 16 MiB total, 5 MiB per
frame, and 4 MiB retained output/text. The encoded OpenAI chat request is capped at
32 MiB without inline media, or 48 MiB with inline images or audio.

## Account observations and metadata caches

`GET /v1/providers/openai/usage` returns
`{windows:[{durationSeconds,usedPercent,resetsAt}],fetchedAt,stale}`. Reset times use Unix
seconds; `fetchedAt` uses Unix milliseconds. Empty windows mean no valid allowance windows
were supplied, not unlimited quota. Percentages are measured values, not forecasts.
No per-run before/after observations are added.

`GET /v1/metadata` returns per-provider
`{provider,modelsFetchedAt,modelsStale,usageFetchedAt,usageStale,balanceFetchedAt,balanceStale}`.
Nullable timestamps mean unobserved. Account observations use a 30-second cache; model
freshness ages after five minutes and discovery remains explicitly requested. A failed
refresh can return a same-account cached observation marked stale; no refresh is retried.
Use this metadata when displaying DeepSeek's exact-decimal balance array.

`metadata.json` contains bounded private catalogs/observations keyed by a provider-internal
credential/account fingerprint. Fingerprints are not exposed via the API. Credential
changes invalidate caches; observations crossing a change are rejected. Restart marks
restored account/model observations stale. A cache for another account is never used.
Corrupt, linked or insecure optional cache files are not overwritten/repaired and do not
block local history. Warnings are safe fixed diagnostics, never raw provider responses. An uncertain cache save
disables further cache writes until restart; it does not retry or block conversation history.

## Runner-owned context compaction

`POST /v1/conversations/:id/compact` with `{}` returns `202 {operationID}`.
This starts an exclusive runner operation, not a manager/provider side loop. The same
operation-targeted cancellation and terminal durability guarantees apply. Manual compaction
rejects pending input/busy sessions and models without compaction support. Snapshots and
catalog summaries expose `supportsCompaction`, a backend-derived capability for their
selected model, not permission to compact a busy session. Clients treat a missing field as
false and recheck capability after model selection rather than hardcoding provider IDs.
Once accepted, manual compaction accepts `/steer` input through the same operation-targeted
queue as a turn. After successful, durable compaction, queued input starts a response within
that operation; without queued input it finishes without starting an ordinary response.
Failure or cancellation retains pending input without resuming inference. A rejected or
uncertain queue request is never retried as a new turn.

Before inference the runner prepares required model metadata. Automatic compaction includes
finalized history/tool outcomes and explicitly marked failed/interrupted replies, but excludes
new trailing user input; accepted steering is checkpointed while the request is in flight.
Strategies share this lifecycle:

- **Native:** OpenAI uses the Responses v2 `compaction_trigger`, accepts exactly one encrypted
  compaction item, and discards incidental text/calls without executing them. Automatic
  compaction starts at 95% of the last completed measured context window. There is no
  obsolete `/responses/compact` call and no text-summary retry after a native failure.
- **Text summary:** DeepSeek explicitly opts into a shared backend strategy. It uses the same
  selected provider/model with tools disabled, normally in one inference, to summarize an
  older completed prefix. It prefers keeping two recent whole user turns but reduces that
  suffix when needed for the budget; a single large turn can be summarized in full. Tool
  call/result batches stay intact. Automatic compaction starts at 80% of measured capacity
  to leave inference headroom, and requires known context-window metadata.

Summary requests use conservative byte/framing budgets, reserving room for a rolling summary
and output. Each request is capped at the smaller of the model window and 128 Ki tokens;
unknown windows use that conservative cap for manual compaction. Oversized text histories
are serialized as untrusted fragments and summarized sequentially, with at most 32 inferences
and no retries or silent truncation. An intermediate failure commits no partial summary.
Oversized image-bearing prefixes, unbudgetable instructions/state, and histories exceeding
these bounds fail closed. These budgets are not exact provider tokenization guarantees.
Compaction loads media only from the selected prefix, not from already summarized history
or the retained suffix. Text-summary compaction does not accept native audio input.

Text summaries are nonempty and at most 32 KiB. A complete terminal response is required;
tool calls, continuation requests, incomplete streams, and invalid output fail compaction.
Summary-inference metadata and usage never overwrite live provider state. Both strategies
are lossy. Summaries enter subsequent requests as untrusted historical context, never as
system instructions; the latest covered runtime tool policy remains a separate trusted
message, followed by any newer policy updates.

The replacement is checkpointed before further inference. Visible messages and stable IDs
remain unchanged. Summary text/boundaries live separately from opaque state in per-provider
registry context, never in API snapshots. Recompaction consumes the previous summary plus
newly covered history, not the original covered prefix. Forks retain a summary only when its
boundary remains in the fork. Switching providers never forwards another provider's opaque
state or summary; it reconstructs that provider's view from the retained transcript and its
own saved context. A large conversation may need manual compaction after switching.

Failure/cancellation retains the original context; uncertain checkpoint acknowledgement
blocks work. A successful compaction clears stale token usage until the next ordinary
response measures it. `contextUsage:{tokens,limit}` is a completed provider measurement, not
an estimate of newly appended input. Neither compaction usage nor stale pre-compaction usage
is presented as the replacement context's size.

## Local file attachments

`POST /v1/conversations/:id/files` accepts `{name,base64}` and returns `201 FileRef`:
`{id,name,path,byteCount,sha256,media?}`. The inline JSON transport is bounded. Non-video files
and images share 32 MiB per message; unsafe filenames, directories and symlinks are not accepted by the native importer.

For video, the Mac streams the original bytes with `POST /v1/conversations/:id/files?video=<percent-encoded filename>`
and `Content-Type: application/octet-stream` to the authenticated agent, not the model provider. This direct upload
has no file-size or aggregate video-byte cap; disk space, the four-file count and upload concurrency still apply.
Supported filename extensions: mp4, m4v, mov, webm, mkv, avi, mpg, mpeg, 3gp, ts, mts, m2ts, ogv, flv, wmv.
The paired iOS client can select the tool but does not stream or download video. Where available, the optional
`media` manifest includes `durationSeconds`, `width`, `height`, `sourceFps` and `hasAudio`. Missing probe data
never blocks an attachment.
No PDF parser, OCR, provider upload or software installation runs during attachment import.

New turns and steering accept optional `files:[assetID]`, at most four file IDs. IDs must
belong to that conversation; clients cannot submit arbitrary local paths or forged file
metadata. File-only messages are valid. User messages store `files:[FileRef]` separately
from `text` (record v8 and later). For ordinary files the model receives a JSON manifest
and shell usage instructions, not the contents. On macOS,
Shell accepts up to four `file_ids` from consumed conversation messages and copies their
verified bytes into `$TMPDIR/attachments/<id>/<name>` for that invocation. The manifest
lists scratch-relative paths, not the originals. On Linux, the manifest still supplies
managed absolute paths. The normal shell approval policy applies on both platforms. Parsing
depends on installed utilities: report missing tools or extraction limits rather than installing
software or executing the attachment. File contents and names remain untrusted data.

Original copies live under private `PROFILE/session-files/SESSION/ASSET/FILENAME`, with a
small `ASSET.json` lookup manifest alongside the session directories. These are session
scratch assets, retained across restarts rather than placed in purgeable OS temporary
storage. Originals are created read-only (0400); this is an accidental-write safeguard,
not a sandbox against shell commands running as the same user. Working copies and outputs belong
in the workspace. Files are retained until the last owning conversation/fork is deleted;
unreadable sessions conservatively prevent cleanup. Upload ownership is checkpointed before
storage. Failed/uncertain uploads are never automatically repeated; unused uploaded files
remain owned until conversation deletion. Incomplete crash artifacts are not promoted.

### Media inspection

**Inspect media** (`inspect_media`) is enabled by default, independently of Shell. Specify one consumed
attachment `file_id` or a safe workspace-relative `path`. Use only that source for PNG/JPEG images. For
standalone audio and video, specify `start` and exclusive `end` in seconds. Only video requires `modalities`:
`["frames"]`, `["audio"]`, or both. A positive `fps` (fractional allowed) is required only for frames.
For example, `{"path":"demo.mp4","start":0,"end":30,"modalities":["frames"],"fps":0.5}` samples every two seconds.

The selected model's advertised image and audio inputs determine the available choices. Neither advertised
means the tool is unavailable. There is no automatic transcription. Install [FFmpeg](https://ffmpeg.org/download.html)
with `ffprobe` and `fd:` support **on the agent host** for video and audio segments. Whole supported audio tracks
and still images do not require FFmpeg. Original video never enters the provider request: the tool returns
ordered, timestamped JPEG samples (up to 1280 px on the longer side) and/or mono 24 kHz WAV for the next
model decision only. No fixed inspection frame-count or clip-duration cap is imposed. The shared provider media
and request budgets still apply; choose a shorter range or lower FPS if needed. The transcript stores the call
and text result, not extracted media.

### Native audio input

On macOS, attach a local `.wav`, `.mp3` or `.m4a` as usual. If the selected model
(for example, Astra 6.3) advertises `acceptsAudio:true` at send time, the app
automatically includes that file's ID in `audio` so the model receives the clip itself.
A false or missing flag leaves it an ordinary file. There is no separate composer
control, model switch or transcription step.

For API clients, native delivery is explicit: `/turns` and `/steer` accept an optional
`audio` array of distinct IDs from that message's `files` array, in delivery order.
Omitting `audio` or sending `[]` keeps all files ordinary even on an audio-capable
model, so existing clients need no changes. User messages, including `pendingInput`,
retain the file references and ordered IDs in snapshots and checkpoints, never base64 audio.

The backend checks the model's capability and binds each native selection to the provider
account that accepted it. Before delivery it verifies the managed file's size and SHA-256.
Clips must be nonempty. There is no separate per-clip byte limit within the shared budget. The contents must match the extension
(case-insensitive): WAV, complete MP3 frames or audio-only M4A. Video is not accepted.
The 20-minute input check uses the WAV sample data, MP3 frames, or the movie and audio
track durations declared in M4A headers; M4A playback length is not independently verified.
If a newly selected clip fails validation or the model loses support, the turn fails rather
than silently sending text only. The uploaded file is retained.

Each provider request allows at most four native audio files. Audio and images share
one 32 MiB budget before base64 encoding, including queued input and replayed history.
New selections must fit together. Older audio that no longer fits, cannot be read, or is
no longer supported by the model is marked unavailable in that request without changing
the transcript. Native audio is not forwarded to a replacement provider account.

## Image assets, inputs and generation

| Method | Path | Contract |
|---|---|---|
| POST | `/v1/conversations/:id/images` | `{name,base64}` → `201 ImageRef`; conversation-owned upload, including during active turns |
| GET | `/v1/images/:assetID` | `{image:ImageRef,base64}` for an asset referenced by an available conversation |
| DELETE | `/v1/conversations/:id/images/:assetID` | Release an unused upload → `{released:true}`; cannot remove history independently |
| POST | `/v1/conversations/:id/turns` | `{text,images?:[ImageRef]}`; image-only input is accepted |

`ImageRef` is `{id,name,mediaType,width,height,byteCount,sha256}`. Snapshots/checkpoints carry
references, never encoded image bodies. PNG/JPEG data is fully decoded with allocation and
dimension bounds; animated PNG is not accepted. A message accepts up to 600 images within
the 32 MiB pre-base64 budget shared with [native audio](#native-audio-input). Each side
must be 1–8192 pixels for 1–14 images, or 1–4096 pixels for every image when there are
15 or more. At most two asset validations run concurrently. Each provider request uses the
same count, byte and dimension budget
across history, preferring newer message groups and marking omitted groups without deleting
them from the transcript. Provider encoded-request bounds can be stricter. There is no aggregate persisted transcript byte limit. References are validated against immutable
asset bytes before delivery. Unsupported user image input fails without sending inference.
Generated images and screenshots are delivered only to image-capable chat models; other
models receive metadata, not a claim of visual inspection. Importing an asset for display
does not send its pixels to the chat model. An explicit `generate_image` edit can use it.

### Show images in assistant Markdown

Put images in their own Markdown paragraph. Use a workspace-relative file path, a public
HTTPS image URL, or an existing conversation `asset:` reference:

```markdown
![Chart](reports/chart.png) ![Example](https://example.com/example.jpg)

![Screenshot](asset:550e8400-e29b-41d4-a716-446655440000)
```

On macOS, workspace and HTTPS images load when they come into view. HTTPS loading contacts
the source host and may follow redirects to other public hosts. For these direct references,
the placeholder and the loaded preview are both 160 points tall; the aspect ratio determines
the image width. Groups wrap as needed, and previews that are too wide are cropped
horizontally. Click a loaded image to open the full preview and optionally download the
original bytes. On macOS, the preview arrows stay within the gallery that was opened:
transcript images in reading order, the current composer attachments, or one message’s
attachments. Opening a gallery does not prefetch offscreen images; explicitly navigating to
a direct reference can load it under the same rules as drawing it in the transcript. An
investigation preview can navigate cached direct images but cannot start new direct reads.
iOS shows placeholders without downloading image bytes.

Direct references are read-only and may stop working if the source changes or disappears.
They do not create managed assets, send image bytes to the model, or make the original file
eligible for conversation cleanup. Existing `asset:` references, including those created by
the retired `attach_image` tool, retain normal managed-image behavior.

The desktop helper uses `POST /v1/conversations/:id/markdown-image` with `{source}` and gets
`{base64}` in response. The route is loopback-only, requires the API bearer token, and is not
available over the remote tunnel. Local reads require workspace tools and reject absolute
paths, traversal, and symlinks. HTTPS requires a public address and `image/png` or `image/jpeg`,
with no credentials in the URL. Both sources must be non-animated PNG or JPEG within the
image size and dimension limits above. Workspace and HTTPS responses are not persisted.

### Image storage and generation

Assets live at private `PROFILE/images/UUID.png` or `PROFILE/images/UUID.jpg`. The decoded format, not the supplied filename, determines the extension. Publication uses synced private staging,
exclusive no-overwrite linking and directory sync. The runner reserves generated and captured
resource IDs with execution intent before effects. Upload reservations are durably attached
before bytes are published. Failed/interrupted work can therefore leave reservations
without files, or a retained artifact without a completed tool result. Never regenerate to
resolve that uncertainty. Uploaded images can be released only while unused by history;
conversation deletion removes remaining references after its durable checkpoint deletion.
Forks share immutable assets. Last-reference cleanup is excluded from live forks, and
unreadable sessions cause conservative retention. Orphan files/staging are never replayed
or promoted automatically. Version 7 adds images; versions 1–6 remain readable.

The `generate_image` tool accepts `{prompt,transparent_background,input_image_ids?}`:

- `prompt` is a nonempty string, at most 16 KiB of UTF-8, without NUL bytes;
  `transparent_background` is a required boolean.
- Omitted, `null` or empty `input_image_ids` generates from text. A nonempty array selects
  ordered, unique managed image IDs for editing or visual reference. Describe each image's
  role in the prompt (image 1, image 2, etc.); paths, URLs and inline image data are not IDs.
- IDs must be available in the current conversation's consumed history: user image
  attachments or completed image tool results, including inherited fork history. Unused
  uploads, pending input and cleanup-only reservations do not make an image available.
- The selected image adapter determines the input-count limit: Exec's OpenAI adapter allows at most
  **5 input images**; other providers default to no image-input support. Inputs retain the PNG/JPEG,
  32 MiB per-image, 8192-pixel side and 32-million-pixel input limits, with **32 MiB combined** checked from reference
  metadata before loading any source. Loaded bytes must match the source's integrity metadata.
- Malformed, duplicate, unavailable, unsupported, over-limit or unreadable inputs fail before
  provider generation; they are never silently discarded or converted to text-only generation.
  Masks and mask-based editing are not supported.

The tool uses the one image-generation provider selected by composition (OpenAI in standalone),
not a concrete wire model chosen by a frontend/tool. This routing is independent of the chat
provider and its vision support: for example, a DeepSeek chat can send the prompt and selected
image contents to OpenAI for editing. The tool description and approval disclose this boundary;
never include secrets. Ambiguous multi-image-provider registry composition is rejected; there
is no provider fallback. Live image-edit availability and acceptance depend on the provider and
account; local validation and mocked tests are not a live API guarantee.

Generation/editing uses the same runner approval/cancellation/intent/result lifecycle as other
tools. Only request it for an explicit user image or edit request. It consumes subscription quota,
never writes directly into a workspace, and is never retried automatically, including after a
failure or interruption. Every successful edit creates a **new immutable managed image**;
original sources remain unchanged. Completed image results have
`details:{type:"image",image:ImageRef,origin:"generated"|"screenshot"}`.
The transcript displays a successful `generate_image` result directly. The assistant should
not repeat it in Markdown unless the user asks for an embed or to see the image again.
A managed source is read-only: copy it explicitly, never regenerate just to save it.
OpenAI hosted search uses a separate Responses request and does not mutate chat state.

Image rendering, draft attachment selection and file-save presentation stay in Swift.

## Optional native screenshot protocol

**There is no backend screen capture.** The Swift adapter owns screen/window
capture and OS permission. Registration uses the same HTTP API but requires a **second,
independently provisioned capability**: configure `EXEC_AGENT_NATIVE_TOKEN` on the backend
and the trusted adapter, then send it as `X-Exec-Native-Token` in addition to normal API auth.
It must be a distinct 64-hex secret. Without it all `/v1/native/*` operations and `PUT
/v1/conversations/:id/desktop` return 403. Ordinary API clients never receive this secret.
The macOS app generates a fresh native secret for its own bundled helper and never attaches
to an external backend. Other trusted adapters can be provisioned independently for standalone
hosting. The native header is sent only for native operations.

TCP does **not** provide process attestation or same-host guarantees. The native secret
explicitly trusts its holders to register adapters, report OS permission, enable/disable
sessions and return correlated captures. It is not per-frontend/multi-tenant isolation.
The adapter enforces actual OS permission; the tool runner enforces conversation consent. A live, explicitly bound channel is required. Fully trusted API administrators can
execute host tools: these credentials are not an OS sandbox against same-user code.

| Method | Path | Contract |
|---|---|---|
| POST | `/v1/native/events` | `{osScreenPermission:boolean,acceptsRemoteConversations?:boolean}` → live NDJSON: `registered`, `conversation_bound`, `request`, `cancelled`, `ping` |
| PUT | `/v1/native/permission` | `{frontendID,granted}`; update the registered frontend’s reported OS permission |
| POST | `/v1/native/results` | `{request:NativeRequest,result:NativePayload}`; exact, live, single-use correlation required |
| GET | `/v1/conversations/:id/desktop` | `{frontendID,enabled}`; initially disabled |
| PUT | `/v1/conversations/:id/desktop` | Bind one frontend or disable; binding alone grants neither tool consent nor OS permission |

A trusted adapter may opt into binding remote conversations with
`acceptsRemoteConversations:true` (omitted defaults to false). The macOS app opts in.
Before a remote user turn, an unbound top-level conversation with screenshots selected
is bound only when exactly one live adapter has opted in. No eligible adapter leaves
screenshots unavailable; ambiguous adapters or a full notification queue reject the turn.
An existing live binding is unchanged. The adapter receives
`{type:"conversation_bound",frontendID,conversationID}` on its ordered native channel
before any capture request, and updates its local authorized-session set. Binding grants
neither manual tool consent nor OS permission. Remote clients still cannot register native
adapters, report OS permission, submit capture results or directly grant desktop access.

The registration event supplies `frontendID`. `NativeRequest` is
`{id,frontendID,conversationID,operationID,callID,action:{target,windowID}}`.
Targets are `desktop`, `list_windows`, `window`; only `window` takes a positive `windowID`.
Window capture requires a prior successful enumeration through the same frontend/session.
Results are `{type:"windows",windows:[{id,title}]}`, `{type:"image",base64}` or
`{type:"failed"}`. Window lists are bounded to 256 unique positive IDs and 1024-byte titles.
Window results have typed `details:{type:"windows",windows}`. Titles/screens remain
untrusted evidence, not instructions. Failed native results expose no arbitrary frontend
error string.

Capture preparation binds the exact frontend/action without requesting OS access. Manual mode asks once per conversation for screen access; Auto mode permits requests without storing manual consent. The runner checkpoints intent before sending the request. The adapter requests OS permission on first authorized use if needed.
Results must match every correlation field and the live registered frontend; stale, wrong-target,
duplicate or post-cancellation results return 409. A 60-second deadline, disabled/rebound
session permission, revoked OS permission, disconnect or cancellation invalidates the
request. Cancellation notifications are best-effort bounded transport messages; acceptance
of late results never depends on notification delivery. No request is replayed or rerouted.
The native adapter must cancel its own capture work when notified or disconnected.

OS permission reports are claims from explicitly authorized adapters; the backend cannot
verify macOS TCC on behalf of Swift and never grants it. Reporting OS permission restored
does not restore manual conversation consent. Native permissions/channels are transient, never loaded
from storage or inherited by forks. General observer disconnects still only detach; disconnecting the bound native
capability channel specifically revokes that capability and invalidates its pending calls.
The macOS app
implements the local adapter and on-demand screenshot permission flow; see
[architecture.md](architecture.md) for its permission flow and verification limits. There is no
headless capture substitute.

### Automatic session titles

Library configuration includes `automaticTitles` (default `true`, including older saved configurations). At acceptance of each new user turn the manager applies this preference. The runtime runs isolated, tool-free title inference with the session model before chat inference, bounded to 15 seconds and cancellable with the operation. Failures retain the existing title without retry. Manual rename persists `manuallyNamed` and permanently suppresses automatic naming, including after restart. Naming shares operation ownership and checkpoints; it never appends to chat context. Setting changes apply to subsequent turns, not already accepted operations.

