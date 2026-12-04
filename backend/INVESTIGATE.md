# Investigate

`POST /v1/conversations/{id}/investigate` takes `application/json` and returns a
single non-streaming, non-cacheable JSON response:

```json
{"quote":"the selected passage","query":"Why does this matter?"}
```

```json
{"answer":"…"}
```

Only those two string fields are accepted. Both must contain non-whitespace
text and no NUL. Limits are 16 KiB for the quote, 4 KiB for the query (UTF-8),
128 KiB for the encoded body, and 32 KiB for the answer. The route requires a
loopback TCP peer and API bearer authentication. It is not a browser or paired
remote-device capability; forwarded headers do not establish locality.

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
