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

## Inference boundary

The server snapshots the parent at request time, not at the location of the
quote. The request keeps the parent's model, reasoning effort, configured system
prompt, workspace and already-frozen project instructions. It uses the same
stable message IDs, incomplete-reply markers, adapter-owned compacted context
and image policy as a turn. It does not open or freeze a new instructions file.
Streaming replies, unfinished tool batches, compaction activity rows and queued
steering are not replayed. A trusted empty tool list supersedes historical
availability; the quote and query are user data, not system instructions.

Investigate never starts an agent operation or waits for the parent to finish.
It neither executes tools nor changes the transcript, queue, usage, checkpoints
or session diagnostics. Only a nonempty terminal text answer is returned. Tool
calls, nonfinal responses, stream failures and oversized output fail without a
partial answer, continuation or automatic inference retry.

Two requests can be admitted per service, independently of turn writes; excess
requests receive 503 without queueing. Body reads have a 15-second deadline;
model preparation, image loading and inference share a 60-second deadline
(504). Disconnect, shutdown, conversation reset/disposal or an account change
can cancel a request without cancelling the parent. Cancellation does not undo
a request already received by the provider.
