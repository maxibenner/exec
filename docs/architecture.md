# Architecture

Exec has one authoritative Rust execution engine and a thin native Swift client. The backend is a library plus an HTTP-service executable, not a CLI client or a wrapper around an agent framework.

## Source boundaries

| Location | Responsibility |
|---|---|
| `backend/src/core/` | Provider-neutral contracts, conversation loop, events, settings, context and record validation |
| `backend/src/manager.rs` | Concurrent conversation lifecycle and durable catalog ownership |
| `backend/src/providers/` | Provider wire formats, authentication, discovery, account services and opaque context |
| `backend/src/tools/` | Exact action preparation, approval descriptions, validation and execution |
| `backend/src/storage.rs` | Private single-owner profiles and atomic checkpoints |
| `backend/src/files.rs`, `images.rs`, `tools/shell.rs` | Session directories, streamed uploads, provider image decoding and log files |
| `backend/src/service/site/` | Read-only static origins and paired range delivery |
| `backend/src/native.rs` | Optional frontend capability broker, never headless capture |
| `backend/src/service.rs`, `service_auth.rs` | HTTP/NDJSON boundary, authentication and composition |
| `backend/src/main.rs` | Standalone launcher and signal-driven shutdown |
| `macOS/Sources/Exec/Application/` | App entry point, startup and window/session lifecycle |
| `macOS/Sources/Exec/Backend/` | Helper lifecycle, HTTP transport and DTO-to-presentation mapping |
| `macOS/Sources/Exec/Core/` | Provider-neutral frontend models and presentation contracts |
| `macOS/Sources/Exec/Features/` | Chat, sessions, settings, transcript and updates |
| `macOS/Sources/Exec/UI/` | Shared rendering, colors and window geometry |
| `macOS/Sources/Exec/Platform/` | Native screen capture |

These folders organize existing modules; they do not introduce additional packages, runtimes, services or dependencies. Prefer small explicit interfaces and composition. Add plugin infrastructure only for a concrete requirement.

## Ownership and safety invariants

- Rust owns inference, tools, approvals, provider credentials, settings, instructions, titles, history, forks, deletion, assets, checkpoints and recovery. Clients own presentation state, not competing execution state or durable transcripts.
- The runtime depends on `ChatProvider`, not provider wire formats. It remains usable without HTTP through `exec_agent::manager::AgentManager` and `core::ConversationOptions`.
- Independent conversations can run concurrently. Within one conversation, steering queues input for the next decision. The runner rechecks it between sequential calls. Stop interrupts active work.
- `ProviderEvent::Continue` marks an intermediate response even without tool calls. The runner checkpoints it and continues in the same operation. The default has no arbitrary decision cutoff; a configured budget reserves an answer-only decision.
- Sub-agents are ordinary conversations with immutable parent/session-operation/tool-call provenance. Blocking delegation reuses the runner, persistence, approvals and cancellation; children start with fresh context, cannot recursively delegate, and share the parent workspace without filesystem isolation.
- Tools prepare exact actions without effects. Manual approval is single-use and identifies the conversation, operation and action. Persisted auto mode still validates, checkpoints intent and honors cancellation. Auto mode permits screenshot requests but cannot bypass native OS permission.
- Capability and session selection determine the exact schemas offered to inference. Calls must belong to that offer and still be enabled when prepared. New requests do not repeat tool names in a second policy prompt.
- Cancellation retains ownership until provider/tool cleanup and final persistence settle. It cannot undo effects. Dropping an observer or completion receiver only detaches; embedders must explicitly cancel, await settlement, and close the manager.
- A failed provider decision remains failed. Preserve safe rejection details without resending the same inference, copying raw errors or replaying effects.
- Failed/interrupted assistant output remains in provider context with an explicit incomplete-response annotation, never as a successful reply or executable partial calls. Streaming output stays out of context. Finalized tool calls receive outcomes, including denial, failure, interruption and non-execution. Execution begins only after the complete provider response validates.
- Checkpoint input before inference and intent before effects; publish terminal success only after saving it. Recovery marks unfinished work interrupted and never replays it. Corrupt records are preserved; uncertain ownership and failed writes fail closed.
- Commands, events, settlement and durability are distinct guarantees. An accepted command or observed tool result is not itself a durable receipt.
- Reconnect with a current snapshot and live events, not command replay. Slow observers are disconnected rather than blocking execution. A lost native channel revokes its capability and invalidates correlated results.
- Bound active work and transport frames, not total file size or site dependencies. Tools share a per-session directory and optional workspace. [Shell](api.md#shell-filesystem-access) runs with the host user’s OS permissions and is off by default.

## Runtime tool capability previews

Core `RuntimeToolAvailability` is the canonical local status: `available` and an optional
owned, fixed short `reason`. Builtins implement `Tool::availability(&ToolContext)`; the
existing `Tool::available` boolean wrapper remains the central schema filter and execution
guard. Capability does not incorporate saved disabled-tool selection or approval policy.
Image generation depends only on the independent image-provider connection. Search uses
a provider-neutral local availability method; the provider registry owns selected-route
resolution and connection/disconnect gating, without discovery, authentication or fallback.

Authenticated `POST /v1/tools/availability` previews requested names against supplied
client-effective model/search-model settings and optional `captureFrontendID` metadata
(a validated string UUID; omitted or null means absent). Session queries inspect that
conversation's actual executors, preserving child executor removal; default queries reuse
the manager's normal composition including delegation. Missing executors have a fixed
unavailable status. An idle `ToolContext` has empty operation/call IDs, no images, a fresh
cancellation token and an optional preview-only `CapturePreview` (a specific local frontend or remote readiness). Actual runtime
contexts and execution fixtures leave it `None`; it is never saved as session state.
No fabricated conversation, persistence or provider request is needed. Library/snapshot
schemas and deny-list validation are unchanged. See the [API contract](api.md#runtime-tool-availability).

Native capture previews prefer an existing session binding, including an unavailable closed
binding, over any supplied frontend ID. An unbound session can report prospective readiness
for an explicitly supplied live frontend: the app will bind its own adapter before the next
ordinary turn, not earlier. Defaults with a supplied ID check only that adapter; without an
ID they retain the any-live-frontend rule. No other live adapter substitutes for a missing or
disconnected specified frontend or a closed existing binding. Runtime contexts with no
preview ID still require a bound live frontend. Previews never register, select/bind, check
OS access, grant consent or request capture; first-use permission remains on the normal
approved tool path. Child sessions still lack the screenshot executor entirely. Native
clients supply their own `AgentDesktop.frontendID` for both default and session previews,
without changing native-auth routes or remote binding. Paired iOS clients can access only
the read-only availability endpoint; their transport selects remote readiness, requiring
exactly one live, opted-in adapter when unbound. They cannot supply a local frontend ID.
This derives eligibility from the same opt-in rules as remote turn binding, with no binding,
consent or OS permission side effects.

The manager attaches the existing `ChangeHub` weakly to `NativeHub`; registration,
binding/revocation and disconnect publish catalog invalidations only after native locks are
released. Clients refresh open selectors on those existing hints and effective-setting/frontend
changes, without polling or storing runtime capability as selection state. Backend reason
strings remain available even when the UI does not display descriptions.

## Native frontend

Swift retains the virtualized native transcript, Markdown/diff/image/tool presentation, composer, sidebar, detached windows, selection and scroll state. It also owns unsent drafts, attachment normalization, local window/selection preferences, Finder/Terminal actions and Sparkle updates. Snapshot reconciliation preserves message identity. Like iOS, macOS uses the shared incremental `/sync` cursor and prefix-proof contract rather than subscribing to full-history conversation events. It backfills older pages before publication to retain complete transcript navigation and tool-call/result pairing. A shared `/v1/changes` connection invalidates the catalog or individual transcripts; the macOS reader fetches a changed suffix on notification. Only an unsupported changes endpoint (404/405) selects legacy transcript polling every 200 ms while active or every two seconds while idle. Unchanged snapshots do not trigger UI reconciliation; cancellation and mutations remain explicit, single-submit operations.

For a proved suffix that changes only the terminal assistant text, macOS can reuse the native rows from the exact previous reader version. Resets, skipped versions, tool or queue changes, and image-bearing projections take the full path; matching message IDs alone is not proof of unchanged history.

The app always launches its own bundled helper at `127.0.0.1:8765`, with separate ephemeral API and native credentials passed through the child environment. It strips standalone endpoint/token overrides and ambient provider credentials. There is no external-backend selection, port fallback or automatic attachment to an existing listener. Quit awaits owned-helper cancellation, child reaping and checkpoint completion; it does not force-kill the helper.

Standalone hosting remains configurable for other trusted clients. The API token is a shared administrator credential, not per-user scopes. The Rust listener is HTTP-only: remote use requires HTTPS termination or an encrypted restricted tunnel, without upstream mutation retries or NDJSON buffering. Browser Origin/Fetch-Metadata requests are rejected. See the [API guide](api.md) for configuration and recovery.

### Live sites and session files

Each session owns `sessions/<id>/`, including inputs, generated images, logs and delegation results. Fork copies the tree. Clear resets history and publications but keeps the files. Delete removes the tree without following external links. The workspace stays shared. The transcript carries paths and display metadata, not copies of entire sites.

`show_file` opens a top-level, nonpersistent WebKit view. A local publication has a dedicated read-only origin, separate from the agent API. The paired client terminates HTTP on-device and requests authorized ranges over its encrypted connection. Inspection uses the same local serving path or navigates to the real online URL. Scripts can read the published directory and send data over the network. See [Session files and live sites](api.md#session-files-and-live-sites).

### Storage and recovery

The app profile is `~/Library/Application Support/Exec/Agent/`. Rust owns its private **plaintext** credentials, conversations, images, logs and caches. No legacy Swift data or Keychain entries are migrated or removed. Never share an active profile or downgrade its writer.

Each committed conversation is a standalone JSON record. On macOS, eligible large private records are staged with a filesystem clone and changed-block writes; small or ineligible records and unsupported filesystems use the full writer. Neither path edits the live file, omits a durability barrier, or changes recovery.

Normal shutdown releases the listener and store lock. After a crash, verify that the old backend **and its tool processes** have stopped before removing only that profile's stale `conversations/.lock`. Never steal a lock by PID/age, promote orphan staging files or replay interrupted work. A crash may leave orphan tool processes; restart does not terminate them.

### Waiting

`wait` pauses one operation until expiry or cancellation. It must be the only tool call in its response. The wake prompt returns as ordinary tool output; it does not authorize actions or create a persistent scheduler.

The existing single-operation and sequential-tool invariants guarantee at most one live wait per session. Snapshots derive `activeToolName` from live tool ownership, including in catalog summaries; there is no separate wait registry, persisted deadline, or frontend timer. The operation stays `running`. macOS retains the pending tool spinner and displays a green stopwatch in its session row. Waiting counts as active for Stop, deletion confirmation, and quit. Cancellation, deletion, and helper shutdown interrupt waits and await settlement; restart never re-arms them. Steering queues normally and does not wake a timer early. This is not an OS wake scheduler and cannot promise checks while the machine is forcibly asleep or Exec is closed.

### Screenshots

Capture requires a separately authenticated live native channel and macOS Screen Recording permission. The macOS app binds its local adapter before sending a local turn, without prompting for OS access. It also explicitly opts into remote-conversation binding: before a remote turn with screenshots selected, the backend binds an unbound top-level chat to the sole opted-in live adapter and notifies it on the ordered native channel before any capture request. Remote clients cannot grant native capabilities themselves. Manual mode asks for screen access on the first screenshot tool call per conversation; later calls reuse that consent. Auto mode allows requests without a chat prompt and does not create manual consent. An authorized request triggers the native OS permission dialog if needed. Window capture requires prior enumeration through the same session/channel. Swift echoes exact correlation fields; cancellation, revocation and disconnect invalidate late results. Grants are transient and not inherited by forks; manual consent is never restored automatically. The backend does not capture screens itself.

## Current behavior and limitations

- Automatic titles are backend-owned and enabled by default. Manual names are never replaced; title inference is bounded, isolated from history and never retried.
- On macOS, pending model and reasoning changes coalesce and apply once idle. Forks can start immediately with those choices. Live permission edits govern future tool decisions without implicitly granting pending approvals.
- `/workspace` opens a macOS folder picker in the current window. Changing folders reloads root instructions, expires approvals and leaves running tools in the original folder. The next provider request uses the new folder. The backend preserves history and the session directory.
- Catalog changes serialize independently from chat controls. A fork or rename does not prevent typing, approvals or Stop in other windows. Both clients buffer distinct sends and dispatch in order without replaying uncertain deliveries.
- Steering is queued at an operation boundary. It is neither approval nor a replacement for Stop.
- OpenAI Responses maps the last message's documented `phase: commentary` to intermediate completion and `final_answer` to final output, preserving original items/phases in opaque replay context. Item/delta events alone never complete a response. Missing/null phase retains legacy completion behavior; unknown phases fail closed. Undocumented channel fields and progress-like wording are not completion signals. If a provider omits the distinction or labels progress as final, Exec cannot reliably detect it and does not invent a continuation. See the [Responses reference](https://developers.openai.com/api/reference/resources/responses/methods/create).
- Sending captures the draft and frees the composer. Uncertain acceptance restores unsent text and reconciles state without resubmission; inspect history before explicitly resending.
- Account allowance refreshes only when Settings opens. No per-turn quota attribution is invented.
- Manual/automatic compaction is backend-owned: OpenAI keeps its native strategy, while DeepSeek opts into shared text summarization. Snapshots report model capability; the frontend does not infer it from provider IDs or token counts. Both strategies preserve the transcript and share operation/checkpoint/cancellation handling. Native failures never trigger summary retries. Compaction activity uses ordinary assistant/tool rows.
- History remains readable without credentials. There is no cache-only model catalog endpoint for identical offline picker startup behavior.
- A model is required to create a durable session. A workspace/draft without a model remains local, not a fabricated persisted conversation.

## Verification boundaries

Automated tests use fake providers/transports, isolated profiles, synthetic credentials, local HTTP connections and real subprocesses. They cover authentication, native capability boundaries, approvals, cancellation, context integrity, persistence/recovery and native rendering regressions. They do not access the user's Keychain, call live models, open browser sign-in or capture the screen.

Historical one-off OpenAI/DeepSeek streaming and synthetic-image checks are not continuous live-service guarantees. Interactive OAuth/token rotation, full multi-window UX, physical Screen Recording permission changes, actual remote proxy/VPN deployment, Linux production deployment, notarization/update distribution, Intel/universal builds and machine power-loss durability require separate verification. Mocks do not verify live providers or OS permission UX.

Tool selectors keep last-successful, context-scoped availability during refreshes and
transient failures and suppress identical publications. New context reads cannot reuse old
model/session/frontend/backend results. Neither client displays availability reasons or hints.
macOS global defaults remain editable; macOS session and iOS new-session controls disable
unavailable/unknown checkboxes while preserving their stored/inherited checks. Capability
updates do not mutate tool selection.
