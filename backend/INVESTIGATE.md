# Investigate

`POST /v1/conversations/{id}/investigate` takes `application/json` and returns a
single non-streaming, non-cacheable JSON response:

```json
{"quote":"the selected passage","query":"Why does this matter?"}
```

```json
{"answer":"…"}
```

Only `quote` and `query` are accepted in the request. Both must contain non-whitespace
text and no NUL. Limits are 16 KiB for the quote, 4 KiB for the query (UTF-8),
128 KiB for the encoded body, and 32 KiB for the answer. The route requires a
loopback TCP peer and API bearer authentication. It is not a browser or paired
remote-device capability; forwarded headers do not establish locality.

## Optional result cards

A response can also include `referencedResults`: up to four unique, persisted **tool
result message UUIDs** from this conversation (not call IDs). Render `answer` as
Markdown, then append the corresponding already-held cards in array order. Skip
unavailable cards; these IDs are not permission to load files, logs, resources,
other conversations or more history. The field is omitted when empty.

The side request can offer up to eight recent completed ordinary results of
`read_file`, `edit_file`, `shell`, `list_files`, `search_text`, `web_search` and
`fetch_content`. Only matching ordinary result types are considered; no private
inspection, visual/publication, media or delegation results. Both the plan and
result must be in the captured settled prefix and the adapter's visible context.
The bounded index gives only request-local handles, tool names and result positions;
it neither duplicates payloads nor exposes compacted history.

If cards are offered, the model may append an unindented final line outside code,
for example `Exec-Result-Refs: R2 R1`. The server removes that reserved metadata
line, resolves only offered handles, and deduplicates in first-mention order.
Unknown, malformed or excessive selections grant no cards; the Markdown body
stands alone. Nonterminal mentions and fenced examples remain answer text. With
no cards offered there is no index, footer instruction or footer interpretation.

## Temporary investigation chats

The macOS popup uses `POST /v1/conversations/{id}/fork` with the ordinary fork
overrides and this member instead of starting a separate `/investigate` request:

```json
{"investigation":{"quote":"the selected passage","query":"Why does this matter?","temporary":true}}
```

The same local authentication, question limits, research tools and two-request capacity
apply. The fork copies settled history and session files at submission, records the
selected text and question, and starts a private research operation. It returns `201`
with the hidden session snapshot without waiting for the answer. Observe this ID as
for any other chat. Only the final answer is appended. Completed temporary snapshots
can include `referencedResults` for the popup; those IDs are not persisted.

**Continue in new session** calls `POST /v1/conversations/{forkID}/promote` with `{}`.
This reveals the same chat, running or finished. It does not copy files again or
resend the question. Dismissing without continuing uses
`DELETE /v1/conversations/{forkID}/temporary`, which cancels any remaining work and removes
the hidden chat. Temporary chats use normal on-disk storage, not memory-only storage.

## Continue in a fork

Pass the original `quote` and `query` and the response's `answer` to the existing
`POST /v1/conversations/{id}/fork` route, optionally with its ordinary overrides:

```json
{"investigation":{"quote":"the selected passage","query":"Why does this matter?","answer":"…"}}
```

This member has the same authenticated loopback requirement and UTF-8 limits as
investigate (16/4/32 KiB), and accepts only those three nonblank, NUL-free strings.
The fork uses the source's standard fork history at the time of the fork, not a
snapshot from the earlier side request. The first save atomically appends the
selected text and question as a user message and the answer as a completed assistant
message, both with fresh IDs. There is no inference, tool replay, or change to the
source. Existing result cards remain in inherited history; do not send
`referencedResults`. The imported answer is plain model history, not saved provider
output. Send subsequent questions to the fork's normal `/turns` route.

## Inference boundary

For `/investigate`, the server snapshots the parent at request time, not at the location
of the quote. The request keeps the parent's model, reasoning effort, configured system
prompt, workspace and already-frozen project instructions. It uses the same
stable message IDs, incomplete-reply markers, adapter-owned compacted context
and image policy as a turn. It does not open or freeze a new instructions file.
Streaming replies, unfinished tool batches, compaction activity rows and queued
steering are not replayed. The quote, query and tool output are data, not
instructions.

For temporary chats the fork supplies the context and permissions, including any
explicit settings overrides. As with a completed exchange, a first question in an
empty fork freezes its project instructions.

Each request privately advertises only the researching session’s enabled, available executors
for `web_search`, `fetch_content`, `list_files`, `read_file` and `search_text`.
Their schemas and a trusted availability message supersede historical permissions.
These are the same executors as a turn: web search uses the configured search
model, and a session-only reader does not acquire workspace access. Session file
versions come from the captured settled prefix and the researching session’s ownership ledger.
No shell, edits, generation, delegation, waiting, desktop capture, private visual
inspection, publication (including live HTML sources), or unknown tools.

Calls are staged until the provider finishes the batch. An unoffered call rejects
the entire batch before preparation. Dispatch rechecks the current session’s selection
and runtime capability before preparation and execution. There is no popup
approval flow: an action requiring approval or reserving resources cannot run,
even in Auto mode. Changing the researching session’s tool selection cancels its in-flight investigation.

The standalone `/investigate` request never starts an agent operation or waits for the parent to finish.
It can make up to six model requests (also limited by the parent’s step limit)
and eight tool calls total, reserving the last step for an answer. Tool results
and opaque continuation state exist only for this investigation; they do not
become persisted cards or change the parent transcript, queue, usage, checkpoints
or diagnostics. Only a nonempty terminal answer is returned. Tool failures,
malformed batches, incomplete streams and exceeded bounds fail without a
partial answer or automatic retry.

Two research requests can be admitted per service across both routes; excess
requests receive 503 without queueing. Body reads have a 15-second deadline;
model preparation, image loading, tools and inference share a 60-second deadline
(504 for the standalone endpoint). Disconnect cancels a standalone request, not a saved fork.
Shutdown, conversation reset/disposal or an account change
can cancel a request without cancelling the parent. Cancellation does not undo
a read or external request that has already started.
