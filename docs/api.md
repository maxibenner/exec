# Agent HTTP service — API v1

The HTTP API owns session configuration and deletion. New conversations inherit capability permissions from the library unless overridden. The service owns the manager, provider, tools, approvals and JSON persistence; clients never run another agent loop. The Swift app launches the bundled backend and consumes this API.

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
  sessions/<conversation-id>/  private working directory per session
    inputs/                 ordinary uploads, named for their originals
    images/                 native image attachments, generations and captures
    logs/                   combined shell output
    delegates/              full child results retained by the parent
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
The chat runner does not silently resend a rejected or incomplete inference. For expected
provider error envelopes, it keeps safe message, status, code, parameter and request ID
fields when available. It does not forward arbitrary response bodies, headers, credentials,
account details or login links. Without a usable message it reports the status or phase.
Local tool failures carry the operation, path and cause back to the next model decision.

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

Except for streamed file uploads, bodies require `Content-Type: application/json` and reject unknown fields. Request bodies are bounded to 12 MiB by default (48 MiB for file- and image-upload JSON), text to 128 Ki UTF-16 code units with an additional 128 KiB UTF-8 turn bound, model IDs to 128 code units, and workspace paths to 4,096 code units. Workspaces must be existing absolute directories and are canonicalized. Approval/cancellation IDs are UUIDs. Errors are an HTTP status plus `{"error":"safe message"}`, never raw provider exceptions. Exact diagnostic wording is not a machine-readable error code; oversized/interrupted bodies can also reset the connection.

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
| GET | `/v1/conversations` | Non-temporary summaries, omitting `messages`, `approval`, `responseGap`, and `generatingToolArguments` |
| POST | `/v1/conversations` | `{model,workspace,settings?,disabledTools?:[string],askTools?:[string],temporary?:boolean}` → `201 ConversationSnapshot`, after durable creation |
| PATCH | `/v1/conversations/:id` | `{disabledTools?:[string],askTools?:[string]}` → `200 ConversationSnapshot`, after durable live replacement |
| PUT | `/v1/conversations/:id/settings` | `{systemPrompt,autoApprove}` → `200 ConversationSnapshot`, after durable idle-only replacement |
| PUT | `/v1/conversations/:id/auto-approve` | `{"autoApprove":boolean}` → `200 {"autoApprove":boolean}`; authenticated local only, works during a turn |
| GET | `/v1/conversations/:id` | `ConversationSnapshot` |
| GET | `/v1/conversations/:id/sync` | Latest ≤32 entries (8 MiB message target, at least one entry if available), older `?before=messageID`, or incremental `?after=messageID&prefix=proof` → `{snapshot,offset,total,reset,prefix}` |
| PUT | `/v1/conversations/:id/title` | `{title}` → saved idle snapshot |
| PUT | `/v1/conversations/:id/model` | `{model}` → saved idle snapshot |
| PUT | `/v1/conversations/:id/workspace` | `{workspace}` → saved snapshot; available during active turns |
| POST | `/v1/conversations/:id/clear` | `{}` → `200 ConversationSnapshot`, after cancellation, settlement and durable context/transcript reset in the same session |
| POST | `/v1/conversations/:id/fork` | `{model?,systemPrompt?,effort?,searchModel?,disabledTools?,askTools?,investigation?:{quote,query,answer} or {quote,query,temporary:true}}` → `201` independent saved snapshot, including during an active turn |
| DELETE | `/v1/conversations/:id` | No body → `200 {deleted:true}` after cancelling and settling active work, then durably deleting the session and descendants; conflicting mutations return 409 |
| GET | `/v1/conversations/:id/events` | Live NDJSON |
| POST | `/v1/conversations/:id/turns` | `{text,images?,files?:[assetID],audio?:[assetID],pasteRanges?}` → `202 {operationID,messageID}` for the newly submitted user message |
| POST | `/v1/conversations/:id/investigate` | `{quote,query}` → `200 {answer,referencedResults?:[resultMessageID]}`; [authenticated local, read-only research](../backend/INVESTIGATE.md), without a transcript or queue entry |
| POST | `/v1/conversations/:id/steer` | `{operationID,text,images?,files?:[assetID],audio?:[assetID],pasteRanges?}` → `202 {operationID,messageID}` |
| POST | `/v1/conversations/:id/cancel-input` | `{operationID,messageID}` → `200 {messageID}` after checkpointing the removal |
| POST | `/v1/conversations/:id/cancel` | `{operationID}` → `202 {accepted:true,operationID}` |
| POST | `/v1/conversations/:id/approvals` | `{operationID,approvalID,approved:boolean,remember?:boolean}` → `{resolved:true}` |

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

Image uploads are fully decoded and validated (PNG/JPEG, nonempty, at most 32 MiB, bounded dimensions/allocation) before reserving or checkpointing a resource. Invalid data or names return 400 without changing the conversation or creating assets. Admission and validation use bounded concurrency. Ordinary uploads stream to disk. A failed acknowledgment does not prove that no file was created: inspect state before resubmitting.

Missing conversations return 404; catalog reservations (including pending deletion), busy/storage-blocked submissions and stale approvals/cancellations return 409, not 404. Read-only snapshots, sync and events remain available during reservations until actual removal. A closed/stopping service returns 503; unexpected internal/storage failures return 500 unless a route explicitly reports a storage-recovery conflict. Invalid requests return 400. Approval decisions are single use, including races. Cancellation acceptance is not cleanup completion; the acknowledgement echoes the exact operation accepted for cancellation.

A snapshot has `id`, `model`, `workspace`, `canChangeWorkspace`, `configuration`, `messages`, `pendingInput`, `metadata`, `usage`, `contextUsage`, `resources`, `operation`, `approval`, optional `responseGap`, `generatingToolArguments`, `activeToolCallID`, optional `activeToolName` and `activeToolMode`, and `storageError`. `activeToolName` is omitted when no tool is executing. `activeToolMode` is only included for an executing `show_file` with an explicit `show` or `inspect` mode so clients can label calls outside the loaded page. Operation states are `running`, `awaiting_approval`, `cancelling`, `completed`, `failed`, `interrupted`. Messages retain the original user/assistant/tool tagged JSON shapes, assistant completion status, finalized calls and paired tool outcomes. Rust declarations are in [`backend/src/core/types.rs`](../backend/src/core/types.rs); command validation is in [`backend/src/service.rs`](../backend/src/service.rs).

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
model and auto approval), and metadata (title, manual naming, parent provenance and
selection) are preserved; `metadata.activityAt` is refreshed. The workspace remains editable after clearing.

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

Clear resets context and withdraws publications. It does **not** remove files from the
session directory or workspace. A subsequent fork copies the directory, even after clear.
Deleting the session removes its own directory, never the selected workspace.
Observers receive a full `snapshot` frame after settlement. `/sync` with an old `after`
anchor returns `reset:true`, `offset:0`, `total:0`, `prefix:null`, and the empty snapshot
when cleared, including repeated requests with the same cursor. Clients must replace,
not append, on reset. A stale `before` anchor returns 409; refresh from `/sync` instead.
A new transcript with the old message count still resets an old cursor because message
IDs differ.

Fork copies the session directory, including non-transcript files and subdirectories,
into a new independent directory. The working project remains shared, not copied. The
fork has its own ID, title and lifetime. It inherits settings, tool selection and settled
history. An active fork omits unfinished work, pending input and opaque continuation
state. An ordinary fork does not start inference or replay a command. A running tool stays with the source;
the next tool waits until the copy completes. Session files are copied as they exist
during the fork, so an active command's log may be partial. Conflicting uploads or
settings changes can still return 409. Copying runs on a background worker and uses
copy-on-write clones where supported on macOS. A copy failure is not a successful fork.

With `{}`, a fork inherits the source's current settings, not the library defaults.
To apply pending edits on the first save of the fork, supply only the changed fields:
`model` and `systemPrompt` are strings, `disabledTools` and `askTools` are lists of tool names, and
`effort` and `searchModel` each accept a string or `null` to clear. Omitted fields keep
their source values at the time of the fork. Auto mode always inherits the live policy;
it is not an override. A model override clears the copied token usage. No override
changes the source turn or consumes edits queued there.

To start a [temporary investigation](../backend/INVESTIGATE.md#temporary-investigation-chats),
include `investigation: {quote, query, temporary: true}`. The fork is hidden from the
catalog. It starts one read-only investigation and returns its snapshot without waiting
for the answer. Use `/promote` on **the fork ID** to keep it, running or complete, or
`DELETE /v1/conversations/:id/temporary` to discard it. Both investigation forms require
an authenticated loopback connection and the same quote and query limits.

To import a completed investigation, include `investigation: {quote, query, answer}` alongside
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

This legacy mode only controls sessions without `metadata.askTools`. It takes effect after the save succeeds. Each prepared tool call reads the mode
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
Without a workspace the working directory is `$SESSION`. File tools, site publication and
an explicitly enabled Shell can still run there. There is no project guide or `$WORKSPACE`.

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
On macOS, `/workspace` opens a native folder picker for the current conversation.
The folder must be an existing absolute directory on the host. The server canonicalizes
it and reloads the root `AGENTS.md` before publishing a durable change. The conversation,
history, queue, and session directory stay intact. The next model request sees the new
folder and instructions. Reselecting the same folder refreshes its instructions.

A running action keeps its original folder. Changing folders invalidates outstanding
approvals and skips unstarted calls from a response prepared for the previous folder.
Remembered grants in `metadata.rememberedGrants` revert to Ask; explicit settings and
Always deny remain. Older checkpoints that cannot distinguish remembered file access
from an explicit Allow conservatively require new file access decisions on the first move.

`canChangeWorkspace` is advisory. Active turns do not prevent a change. Concurrent
client writes queue per session; a conflicting reset, deletion, or submission may still
return 409. Invalid folders return 400, unknown sessions 404. Never replay a request whose
outcome is uncertain; read the current snapshot instead.

Snapshots include `configuration: {settings, instructionsFrozen, workspaceInstructions}`.
The manager reads a regular UTF-8 `AGENTS.md` from the workspace root at turn boundaries,
not at session creation. Missing files are optional. A guide over the inline instruction
budget is identified by path with an omission notice instead of blocking the turn. Symlinks,
nonregular files and invalid inline text are rejected. `instructionsFrozen` records first
acceptance for compatibility, not workspace eligibility. The system prompt can be changed while idle.

Settings mutations publish full snapshot frames after settlement, including storage-error
snapshots on failed acknowledgements. A disconnected caller does not abort a settings write.
Prompts and project instructions are visible to authorized clients and the selected
provider. Auto mode does not sandbox tools or grant desktop access or OS permissions.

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

Settings → Permissions sets defaults for new sessions. Session menus edit only that conversation.

| Capability | Tools | Default |
| --- | --- | --- |
| Read files | `list_files`, `read_file`, `search_text`, local `inspect_media` | Allow |
| Edit files | `edit_file` | Ask |
| Browse the web | `web_search`, `fetch_content`, remote sources | Allow |
| Live previews | `show_file` in show or inspect mode | Ask |
| Generate images | `generate_image` | Ask |
| Screen recording | `take_screenshot` including listing windows | Ask |
| Terminal | `shell` | Off |

`annotate_screen` requires a connected display but never a capture grant. It cannot read the screen. `delegate` and `wait` are not shown in the menu.

- Library defaults use `defaultDisabledTools` and `defaultAskTools`. Creation and forks accept `disabledTools` and `askTools`. Both are arrays of tool names. Session snapshots return these under `metadata`. The legacy `inspect_file` name maps to `show_file`.
- PATCH the session with either or both lists even during an active turn. Each supplied list replaces its previous value, including `[]`. Disabled takes priority over Ask. A tool not listed is allowed if available. Policy does not grant OS permission, install a tool or connect a provider. Delegated children inherit permissions; forks start with a copy.
- Legacy sessions without `askTools` use `settings.autoApprove`. For old clients, explicitly supplying creation `settings` without `askTools` also selects legacy behavior. New clients sending `settings` should send `askTools` too.
- A call can require multiple permissions. For example, using a local image as a reference requires file access as well as generation. Remote sources require web access. If any required permission is Off the action is blocked. Ask permissions are combined into one prompt. If reading would itself require approval, review occurs before preparation, so no file diff is available yet.
- POST the exact `operationID` and `approvalID` with `approved:true,remember:false` for **Allow once**, `true,true` for **Allow for session**, or `false,true` for **Always deny**. A remembered decision changes the requested Ask permissions to Allow or Off in this session, including for later calls in the same batch. The approval ID remains single-use. Older clients may omit `remember` for legacy behavior.
- Permissions are not a sandbox. Terminal commands run with host OS permissions. Live pages can execute scripts, read the served folder and contact external servers.

On macOS and iOS, permission edits apply to future tool decisions during an active turn.
They do not grant an outstanding request or interrupt a tool that already started.
The next model request sees the current selection. Save failures are reconciled by reading,
not by replaying the write.

During execution the chat indicator shows the current action. Shell activity uses the
call’s description, or “Running shell command” when omitted. A provider response gap
or a tool draft can return the indicator to **Reasoning** after the normal delay.

Each run of visible actions starts behind a collapsed badge: **Ran 1 tool** for one action or **Ran N tools** for several. Open the badge to see the tool cards, then expand a card to inspect its result. Failed, denied, interrupted, and unexecuted calls stay inside the run, without a warning icon on the badge. Successful activity-only calls remain hidden. Published outputs appear separately and end the preceding run; their publishing calls are not counted again. The badge appears as soon as the first visible action finishes. It stays above the live activity indicator and counts each subsequent action only when its result is final. This is display-only: stored calls, results, approvals, and provider context are unchanged.

## Session files and live sites

Exec gives the model the absolute working and session directories. A local `path` can
be relative to the working directory or use `$SESSION/` or `$WORKSPACE/`. Keep generated
work under `$SESSION` when it should follow the session across forks and profile moves.
Use `$WORKSPACE` for edits to a shared project. With Shell off, access stays inside the
session and any enabled workspace. Parent traversal and symlinks are not shortcuts out.

| Tool | Example and continuation |
|---|---|
| `read_file` | `{"path":"$SESSION/logs/build.log","offset":100000,"length":4096}`. Continue at `next_offset` until `eof`. Use `encoding:"base64"` for binary data or `start_line` and `end_line` for inclusive one-based lines. |
| `list_files` | `{"path":"$SESSION"}`. Pass `next_cursor` back as `cursor` for the next sorted page. |
| `search_text` | `{"path":"src","query":"render"}`. Searches a file or directory tree, including hidden names. Returns offsets, continuation and skipped-path information. |
| `edit_file` | `{"path":"$SESSION/deck/index.html","new_text":"<script type=module src='./app.js'></script>"}`. Creates parents. To modify existing bytes, specify a unique `old_text` or a zero-based `offset` with optional `delete_bytes`. Use `source_path` instead of `new_text` to stream from another file. |

Edits check for conflicting changes at commit. If the review does not fit inline,
the preview points to a complete `.review-<id>.diff` under `$SESSION` for paged reading.
No digest is required. Manual approval remains single-use.

### Inline illustration styles

New sessions include `$SESSION/exec.css`. It provides system typography, adaptive light and
dark colors, `--exec-accent`, `--exec-label`, `--exec-secondary-label`, `--exec-separator`,
`--exec-series-1` through `--exec-series-4`, `.exec-card` and accessible defaults for
controls and tables. It is an ordinary editable file, not injected into every page.

For local files, the macOS viewer and inspector supply `--exec-native-accent` on the
root of the main document. The viewer updates it when the system accent changes.
Use `var(--exec-accent)` for styling or override that variable for a custom theme.
Direct web URLs and off-site navigations do not receive the native value.

Link it from a sibling page with `<link rel="stylesheet" href="./exec.css">`. For a
site in a subfolder, copy `exec.css` into the published folder instead of widening the
site root. Forks preserve custom styles. Reopening does not overwrite or restore the file.

### Publish or inspect

```json
{"mode":"show","path":"$SESSION/deck/index.html"}
```

Use `show_file` with `mode:"show"` to publish or `mode:"inspect"` to privately sample the same
live target in a packaged macOS build. Legacy calls without a mode publish. A directory selects `index.html`.
A local `root` may name an enclosing directory when the project shares resources across
folders. `show_file` also accepts `preferred_height`, an initial viewport hint. No title,
summary, revision, source manifest, injected event listeners or separate draft tool is needed.

**Publish a dedicated folder.** Its files are readable by the page, including any scripts
it loads. Scripts may send that data over the network. The default root is the entry’s
parent, not a list of referenced assets. A read-only loopback origin serves regular files
without following symlinks, with MIME types, GET, HEAD and byte ranges. It has no agent
credentials, admin routes or native command bridge. The browser requests dependencies
as needed. CSS, fonts, modules, workers, `fetch` and media use WebKit rules.
For an HTTP(S) URL omit `root`; WebKit navigates directly, including normal redirects.
Ordinary links navigate inline. User-initiated HTTP(S) links that request a new
window (including `target="_blank"` and click-triggered `window.open`) open externally.
Eligible pages, including loopback sites, can request microphone, camera and location
access. WebKit and the OS handle consent. Publishing a page never grants access.

The viewer fits the document as it changes. Vertical scrolling stays with the transcript.
For predictable sizing, let content determine page height rather than using `100vh`.
On the Mac, click the filename in the header to open the local file in its default app.
Executable files and launchers open in a text editor instead.

The transcript stores `details:{type:"site",path,root,preferredHeight}`, not the document.
A mounted browser is not discarded when its row scrolls away or the app loses focus.
Reopening reads current content; moved or deleted files can fail. Save a separate
directory if an earlier version needs to survive edits.

- Desktop: `POST /v1/conversations/:id/site` with `{"messageId":"…"}` returns `{url}`
  for a completed local publication. Resolve again after backend restart. The origin is
  separate from the authenticated control API and revoked with publication authority.
- Paired: the phone serves its own loopback origin. Authenticated
  `POST /v1/conversations/:id/site-read` takes `{messageId,path,offset,length}`. Use `null` for
  the entry path. Each response is one JSON metadata line (`size`, `mime`, `path`), LF,
  then up to 256 KiB of raw bytes. This is a chunk size, not a file limit. Device requests
  use the published root, not arbitrary paths on the Mac.
- Inspection: the bundled Mac helper loads the live page, including scripts and network
  requests. Optional `width` and `height` set the viewport in CSS pixels. Text, layout,
  resource errors and sampled local HTTP failures are observations, not proof the entire
  page works. The screenshot is transient model input, not a chat publication.

## Wait tool

The service registers `wait` independently of `--workspace-tools`. Its required arguments are:

```json
{"duration_seconds":60,"description":"Waiting for CI checks","wake_prompt":"Check the existing CI run. If still pending, wait again."}
```

`duration_seconds` is an integer from 1 to 86,400. `description` is nonempty single-line display metadata, at most 160 UTF-8 bytes. `wake_prompt` is nonempty text, at most 4,096 UTF-8 bytes. Unknown fields and NUL bytes are rejected. The wait itself needs no approval; subsequent actions retain their usual validation and approval rules.

The call pauses the current operation and must be the only tool call in its response.
Expiry returns `{"elapsed_seconds":60,"wake_prompt":"..."}` as ordinary tool output.
A further wait requires another decision. Stop cancels the wait; restarting the service
does not resume it.

While waiting, `operation.state` remains `running`, `activeToolCallID` identifies the call, and `activeToolName` is `wait`. The latter is derived metadata, also included in catalog summaries; older clients may ignore it. Stop, deletion, and shutdown cancel the timer and await settlement. Restart marks unfinished waits interrupted, without resuming timers or inference. New steering input queues for the next model decision rather than waking early. Disconnecting an observer or closing a session window does not cancel backend work.

## Approval without a connected client

When consent is needed, an action remains `awaiting_approval` until an explicit matching approval/denial or cancellation. There is no automatic expiry or requirement for a client to stay connected. Reconnecting obtains the same pending approval. Service shutdown interrupts pending work; restart clears approvals and never grants or replays them.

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

`responseGap` signals explicit non-visible response work. `generatingToolArguments`
means the provider started a function call or streamed argument bytes. These transient
display hints expose neither partial arguments nor executable calls. Omission means
false. Resumed visible output, cancellation or finalization clears the hint.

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
input is observable in `pendingInput`, checkpointed by the runner while
streaming, awaiting approval or executing, and incorporated only after all finalized calls
have outcomes. The `input` event contains `messageID`; later message events reconcile the
same ID when incorporated. Steering does not cancel an action whose preparation has
started, approve a pending action or revoke an existing approval. The runner checks for
new input before each subsequent call. It closes the rest of that batch in order as not
executed and delivers the results and new input together at the next decision. Use Stop
to interrupt running work.

Like turn submission, 202 is in-memory acceptance, not a durable receipt. A crash before
its checkpoint can lose newly accepted input. Checkpointed pending input survives restart
but never starts inference itself; the next explicit turn incorporates it before new input.
Cancellation can retain pending input for that next explicit turn.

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
  instructions. They do **not** inherit its transcript, opaque provider state, attachments,
  or transient native screen-access grants. Put necessary context in `task` (nonempty,
  at most 16 KiB). Workspace files are shared, not sandboxed or worktree-isolated.
- A single task or each entry in `tasks` may include `"attachments":["$SESSION/inputs/photo.png"]`.
  Only those files are copied into that child's `inputs/` and attached to its first message.
  To return files, the child writes them directly into its own `$SESSION/outbox/`.
  On success the parent gets copies in `$SESSION/inputs/` before child cleanup. The
  result lists their actual paths, including any suffixes added to avoid overwriting files.
  Each direction allows up to four regular files per child, with no transfer size cap. Symlinks
  and directory transfers are rejected. Images travel as files, not automatic model inputs.
- The child uses ordinary tools and the inherited approval policy. Approvals remain on
  the child's session and are resolved through its existing approval endpoint. The parent
  waits without requiring a frontend to remain attached. Child sessions do not expose
  `delegate`. Each child has its own session directory and cancellation state.
- Each task is nonempty and at most 16 KiB; batches contain one to sixteen task objects.
  Every task requires a nonempty, single-line `title` of at most 60 characters, with no
  control characters. All tasks and titles are validated before any children are created.
  The entire batch reserves against a sixteen-child **parent user-turn** limit before any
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
  separately. Full answers are written to `$SESSION/delegates/<child-id>.txt` in the
  parent session before child cleanup. The bounded combined result includes excerpts
  and paths to the full answers.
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
  the parent for inspection. Each session owns its directory; an independent fork of a
  child is a top-level session outside the deletion cascade.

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
Renames are live; model changes are checkpointed while idle. Forks preserve
transcript IDs and frozen instructions in an independent conversation; they never resume
work or mutate the source. Forking does not wait for an active turn: the backend snapshots
under the conversation lock, omits streaming assistant output and queued input, and keeps
completed tool results with their matching calls. Calls without results are omitted rather
than resumed or replayed. The fork has no live operation or approval; an active source
operation is marked interrupted in the copy. Opaque provider context and usage are cleared
for active forks so continuation is rebuilt from the retained transcript. Existing failed
or interrupted transcript entries remain unchanged. Forks copy files. They do not inherit
live processes, browser instances or transient native permissions.

`GET /v1/library` returns `automaticTitles`, `defaultModel` (nullable), `defaultDisabledTools`, optional `defaultAskTools`,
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
`GET /v1/library` waits behind an accepted library write instead of returning the old configuration.
A fresh successful GET can resolve a lost client acknowledgement only after settlement; a
GET started before the write cannot. A failed storage acknowledgement leaves reads at 500
until profile reload, even if the file was committed. Neither pending nor failed reads clear
client write uncertainty. Existing conversations can still execute independently.
Detaching is not cancellation and is not authorization to resubmit. A failed creation/fork
acknowledgement may follow a committed write; its session remains catalogued but closed to
new work until explicit deletion or reload.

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

Deletion is coordinated with the durable conversation record. The manager records deletion
intent for the session, stops its work, and removes its own `sessions/<id>` tree without
following symlinks to external data. An independent fork is never a reason to retain or
remove files in another session. If cleanup or acknowledgment fails, inspect the catalog
before explicitly repeating DELETE. Do not remove pending deletion records by hand.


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

The model tool `fetch_content` takes `{url,path?,extract_text?}`. It streams the complete
public HTTPS response to a new session file and returns its path. An optional destination
is relative to `$SESSION`. When possible, a bounded text preview accompanies the download;
set `extract_text:false` to omit it. A binary response is still a usable file. The separate
`POST /v1/fetch` text-preview API accepts `{url}` and returns `{url,contentType,text,truncated}`.

The downloader validates public destinations and TLS, pins resolved addresses and does not
send provider credentials or browser cookies. Treat all downloaded content as untrusted.
Browser navigation under Show File is separate and uses the browser's own networking rules.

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
provider state or measurements. New records use version 13. The runner does not repeat
an incomplete or rejected model decision or replay a completed tool call. Ordinary work
continues until a final answer, failure or Stop. An embedder may set a decision budget;
the last decision then has no tools so it can answer without leaving an unobserved action.
Tests use fake transports, not live model accounts.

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

`shell` runs noninteractive Bash with the backend user’s normal OS permissions. It is not
a sandbox. It is disabled by default, independently of automatic approval. When enabled,
Allow needs no per-command approval. Ask reviews the proposed command.

The working directory is the selected `$WORKSPACE`, otherwise `$SESSION`. The command
receives development paths and locale settings, not the agent’s provider or service tokens.
Use session inputs directly by path. No per-command attachment staging or file IDs are needed.

`shell({command,description?,timeout_seconds?})` has no default timeout. Stop or an explicit
timeout interrupts the active group. Background descendants may outlive the invoking Bash;
Exec tracks their process groups for session deletion and shutdown. Shell results include
an exit status, excerpt and `$SESSION/logs/<id>.log` path. Standard output and standard
error go to that file, not a fixed-size transcript field. Use `read_file`, `search_text` or
another command to inspect it without repeating the original command.

## Typed tool details

Tool transcript messages may include `details` on completed outcomes only:
- `{type:"edit",path,diff,truncated}`: applied edit and a bounded contextual unified diff.
- `{type:"search",result:{query,answer,sources}}`: source-bearing search evidence.
- `{type:"site",path,root,preferredHeight}`: a live publication. Online sites have no local root.

Pending edit approvals expose the same edit preview in `approval.details`; this is a
proposal, not evidence of execution. Denied, failed, interrupted and not-executed results
have no applied details. Truncated diffs are labeled; the prepared change and commit-time
conflict checks, not the preview, govern execution. Typed details are presentation data;
provider context sees neutral tool text/outcomes, not frontend rendering structures. Legacy text-only executors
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

Summary requests contain a short summary-only instruction and the selected history, not
the entire interactive prompt and tool catalog. They budget rolling summaries and output
separately from the next interactive request. Oversized text histories
are serialized as untrusted fragments and summarized sequentially, with at most 32 inferences
and no retries or silent truncation. An intermediate failure commits no partial summary.
Oversized image-bearing prefixes or histories exceeding these bounds fail explicitly.
These budgets are not exact provider tokenization guarantees.
Compaction loads media only from the selected prefix, not from already summarized history
or the retained suffix. Text-summary compaction does not accept native audio input.

Text summaries are nonempty and at most 32 KiB. A complete terminal response is required;
tool calls, continuation requests, incomplete streams, and invalid output fail compaction.
Summary-inference metadata and usage never overwrite live provider state. Both strategies
are lossy. Summaries enter subsequent requests as untrusted historical context, never as
system instructions. The runner computes the next request's tool offer independently.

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

Stream the original bytes with `POST /v1/conversations/:id/files?name=<percent-encoded-name>`
and `Content-Type: application/octet-stream`. The authenticated agent returns `201 FileRef`
with `{id,name,path,byteCount,sha256,media?}`. A small inline JSON input `{name,base64}` is
also accepted. Use the streaming route for arbitrary files. The paired client uses
acknowledged chunks. Import does not run OCR, media probes, or provider inference.

Uploads become ordinary files under `$SESSION/inputs/`. Duplicate filenames receive unique
paths instead of overwriting one another. Use the returned path. The file stays in the
session through restarts and clear. Fork copies it and delete removes it with the session.

Turn and steering requests accept `files:[id]` with upload receipts scoped to that session.
File-only messages are valid. Receipts are for client submission, **not** tool arguments.
The model gets paths rather than encoded bodies or a staging manual. There is no four-file
limit for ordinary inputs. Transport framing, disk space and the separate budgets for media
actually sent to a provider still matter. Do not automatically replay uncertain uploads.

### Media inspection

`inspect_media` takes `path` (session, workspace or public HTTPS). For still images,
specify just that path. For standalone audio and video, specify `start` and exclusive
`end` in seconds. Only video requires `modalities`:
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

Put images in their own Markdown paragraph. Use a session or workspace path, or a public
HTTPS URL without credentials. Percent-encode spaces or use angle brackets around the path.

```markdown
![Chart]($SESSION/reports/chart.png) ![Project plot](figures/plot%20final.png)

![Example](https://example.com/example.jpg)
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
On iOS the user can request a supported Markdown image explicitly. Direct reads do not
send pixels to the model. Changed or missing files can affect later loads. The Mac
`POST /v1/conversations/:id/markdown-image` route requires local bearer access. Paired
reads must match a reference in the conversation. Both use the same byte reader. Local
paths must stay in the session or enabled workspace; HTTPS and image decoding limits apply.

### Image storage and generation

Native images live under `PROFILE/sessions/<id>/images/`. Image metadata identifies
provider-bound inputs and allows clients to hydrate a transcript without embedding
image bodies. A fork owns its own copy. Refer to the file by path in tools.

`generate_image` accepts `{prompt,transparent_background,input_images?}`. Omit the list
for text-only generation. Otherwise supply ordered PNG/JPEG paths or public HTTPS URLs.
Describe the role of each image in the prompt. The selected adapter determines its input
count; the OpenAI adapter supports up to five. Decoding and provider budgets still apply,
including 32 megapixels per input and 32 MiB combined. Validation failures do not silently
fall back to text-only generation. A remote source is not downloaded before approval.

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
failure or interruption. Every successful edit saves a **new image file**;
original sources remain unchanged. Completed image results have
`details:{type:"image",image:ImageRef,origin:"generated"|"screenshot"}`.
The transcript displays a successful `generate_image` result directly. The assistant should
not repeat it in Markdown unless the user asks for an embed or to see the image again.
Use a file copy, not another generation, to save an existing image elsewhere.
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

Capture preparation binds the exact frontend/action without requesting OS access. Screen recording follows the same Off/Ask/Allow policy as other capabilities. Allow once does not grant access to future captures. The runner checkpoints intent before sending the request. The adapter requests OS permission on first authorized use if needed.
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

