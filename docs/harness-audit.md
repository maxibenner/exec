# Exec harness audit: let the filesystem and browser do their jobs

Decision report · Exec `083b61ca` · Rust backend, bundled macOS app, paired iOS client and shared Swift code. This is a proposal, not a change to runtime behavior. Source links and measurements refer to that revision.

## Recommendation

**Replace the file and presentation paths. Keep the runner.** In a session where the user has enabled Shell and chosen automatic execution, let the agent work like a person at a terminal. Give it a real session directory, the selected workspace, and a way to open the result inline. No extra prompts, per-command warnings, asset registration (when a session gets forked, all session directory assets get copied into the new session directory, that way we can easily delete a session and all its contents without worrying about tracking for cleanup), or list of approved dependencies.

The most important rule: **limit how much work is in flight, not how much work can be done.** A large file should take longer to read. A long result should arrive in pages. The 101st image should wait for a free connection. None should make the task invalid.

I reproduced the issue with a tiny deck, **Shell enabled, Auto on**, and 13 one-word text files on disk. With 12 declared sources, publication completed. With 13, the same document failed **before any source was read**. The next model request got this instead of the reason:

> Action did not execute. Preparation failed or the operation was interrupted.

The provider, disk, browser and network weren't the limiting factors. Exec both imposed the limit and hid it. Raising 12 to 100 would leave the underlying design intact.

### Decisions worth making now

| Decision                                   | My choice                                                                                                                                                                                                                                                                                                                                                                     | What it costs                                                     |
| ------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------- |
| Patch the limits or replace the mechanism? | Replace the manifest with normal browser loading. Use paths for all file operations.                                                                                                                                                                                                                                                                                          | Change the backend and both clients together.                     |
| What does reopening a presentation mean?   | Reopen the **live file or URL**. If a durable copy matters, save the site in the session directory under a new name. This can be done by the model if needed but editing exisitng file is totally part of the functionality. By the way, lets stop the function that stops the html view while the app is out of focus or scrolled away, inline html should just stay active. | Reopening a changed or missing file is not a historical snapshot. |
| How much compatibility?                    | No backwards compatibility needed.                                                                                                                                                                                                                                                                                                                                            |                                                                   |
| How much to rewrite?                       | Replace the end-to-end file, preview and error flows. Keep native UI, provider integrations, cancellation, recovery and sync.                                                                                                                                                                                                                                                 |                                                                   |



## 1. What the simpler harness should feel like

An example, not today's API. `session/` and `workspace/` below stand for real directories. Exec gives their absolute paths to the model and exposes them to Shell as `$SESSION` and `$WORKSPACE`.

```text
workspace/                         session/
  data/June sales.csv                inputs/brief.pdf
  photos/                            deck/index.html
  src/                               deck/slides/001.webp … 150.webp
                                     deck/chart.js
                                     deck/style.css
                                     deck/data.json
                                     logs/build.log
```

1. The user drops a PDF. Its name and path appear once. The agent can open that path, pass it to a command, or reference it in an answer.
2. A command reads the CSV and photos and writes the deck. Large inputs never pass through model arguments or transcript JSON.
3. The agent opens `session/deck/index.html` inline by path. No second write, file ID, digest, manifest, required title, or summary. A browser loads what the document asks for, when it asks for it.
4. A broken image reports the failing URL and status. A failed build leaves an ordinary log that the agent can search without starting the build again.

```html
<link rel="stylesheet" href="./style.css">
<img loading="lazy" src="./slides/013.webp" alt="Slide 13">
<script type="module">
  import {draw} from './chart.js';
  draw(await (await fetch('./data.json')).json());
</script>
```

That should work unchanged inside and outside Exec. So should normal HTTPS references, subject to the browser's own rules. A folder with 150 images should be **one short tool call**, not 150 arguments.

## 2. Why presentations break

Today, the model writes a private document, passes its SHA-256 back to another tool, and recites a second description of the site's resources. Rust copies the HTML into a tool result. Swift verifies the result, opens an isolated frame, and the host injects data and scripts through custom events. The HTML bytes are frozen; the external inputs aren't. A successful publication doesn't mean the page loaded.

| Current behavior | Consequence and evidence |
|---|---|
| `show_file` accepts a session HTML/SVG basename or a managed image, not a workspace document or URL. Session documents are limited to 256 KiB. | A site the agent just built with Shell cannot simply be opened. [Writer and publisher](../backend/src/tools/html.rs#L128) · [Session naming](../backend/src/core/html.rs#L7) |
| **12 sources** is encoded in the tool schema, Rust parser, Mac decoder and paired projection. One stream, named inputs, specific suffixes, ASCII paths; even spaces, hidden components and Windows device names are rejected on Unix. | Changing just the schema cannot fix this. A client can discard the source list even after a backend change. [Schema](../backend/src/tools/html.rs#L212) · [Parser](../backend/src/core/html.rs#L63) · [Mac](../macOS/Sources/Exec/Backend/AgentTypes.swift#L270) · [Mac constant](../macOS/Sources/Exec/UI/Rendering/VisualWidget.swift#L11) · [Paired](../shared/ExecRemote/Sources/ExecRemote/RemoteTranscriptRow.swift#L200) |
| Local source delivery recognizes TXT, CSV, JSON, JS, PNG and JPEG. Text/scripts have 4 MiB ceilings; images 64 MiB. No ordinary stylesheet, font, video or module graph. Declared HTTPS sources can't redirect. | A CDN redirect, `theme.css` or `plot final.png` can break a presentation that works in a browser. [Local types](../backend/src/service/illustration_source.rs#L291) · [Budgets](../backend/src/content_fetch.rs#L100) · [Redirects](../backend/src/content_fetch.rs#L424) |
| On Mac, the page can't directly fetch, import external modules or start workers. Native code schedules reads, polls refreshable values every 30 seconds, and delivers `exec-source` / `exec-library`. The row stops growing at 32,768 points. | Exec has implemented a second, smaller web platform. [Document](../macOS/Sources/Exec/UI/Rendering/VisualWidgetDocument.swift#L21) · [Scheduler](../macOS/Sources/Exec/Features/Transcript/LiveIllustration.swift#L8) · [Height](../macOS/Sources/Exec/UI/Rendering/VisualWidgetSurface.swift#L231) |
| Inspection is offline and HTML rendering needs the packaged Mac helper. Paired iOS delivers declared images only, with a 2 MiB image check; interactive mode requires iOS 18.4+, with a read-only fallback. | A page can pass inspection yet fail in use, or work on Mac and lose its data or scripts on iPhone. [Inspector](../backend/src/tools/inspect_html.rs#L15) · [Paired projection](../shared/ExecRemote/Sources/ExecRemote/RemoteTranscriptRow.swift#L187) · [Mobile viewer](../iOS/ExecRemote/MobileIllustration.swift#L23) |
| Markdown has separate desktop and paired image routes. Mac direct-image state admits only 64 distinct sources until reset, independently of a 480 MiB cache budget. | The 65th tiny direct image can be unavailable even with memory to spare. [Cache](../macOS/Sources/Exec/Backend/DirectMarkdownImages.swift#L16) · [Desktop](../backend/src/service/markdown_image.rs#L37) · [Paired](../backend/src/service/message_image.rs#L7) |

### Replace it with a site, not a larger list

- **Local HTML:** serve the containing folder through a small, read-only static HTTP origin dedicated to that preview. Support ordinary relative URLs, MIME types, byte ranges and streaming. Let the caller choose a higher site root for a project that uses shared assets. No dependency enumeration, rewriting, `data-exec-source`, injected theme requirement, or host refresh protocol. A request queue limits simultaneous reads, not total references.
- **Online HTML:** navigate to its real URL. Use ordinary WebKit behavior for JavaScript, modules, media, fonts, requests, navigation and scrolling. Keep browser errors visible. Don't turn CORS, unavailable codecs or a site's embedding policy into an Exec policy. A top-level web view embedded in the native row avoids needing a second iframe. Use an expandable viewport for long documents.
- **Trust:** any script in a local page can read the served directory and send data over the network. The directory is the unit of publication, not the entire machine. A dedicated origin with no agent credentials or native command bridge lets this work without a prompt per file. Don't serve pages from the admin API origin. A remote website does not become a host shell.
- **Paired devices:** `localhost` on the phone isn't the Mac. Carry requests for the published directory over the existing authenticated connection, streaming bytes rather than base64 JSON. Terminate them at the viewer's local origin. Do not send a Mac host path to iOS and expect it to work. Verify range requests and cancellation over relay and direct transport.
- **Inspection:** use the same loading path as display when asking whether a page really works. Keep model-only inspection separate from publishing. A live check may contact a server; an offline parse must not claim it verified the live page.

This trades the custom source broker for ordinary browser behavior. It is not a promise that `file://` alone supports modules, `fetch`, workers or cross-origin reads. Prototype those with a real deck before deleting the old viewer.

## 3. File limits and the cost of pretending files are messages

### Where the agent gets stuck today

| Operation | Limit or mismatch | Replace with |
|---|---|---|
| Read | Regular UTF-8 only, **64 MiB**, 400 lines, 32 KiB returned. Even line 1 scans, validates and hashes the entire file. A single long line can yield only a truncation marker; an invalid byte far beyond the requested range can fail it. [Reader](../backend/src/tools/workspace.rs#L156) · [Formatter](../backend/src/tools/files.rs#L579) · [Regression tests](../backend/tests/tools.rs#L80) | Seekable byte ranges, line ranges where useful, a next offset, and an explicit end. Don't hash unrelated bytes just to read a prefix. |
| Search / list | Search uses the **1 MiB** whole-file reader, directory only, literal case-sensitive query, depth 16, 2,000 visited entries, 5 seconds, 100 matches. Hidden names, `dist` and `node_modules` are skipped. Listing takes up to 2,000 entries **before** sorting. Neither offers a next page. [Traversal](../backend/src/tools/files.rs#L655) · [Directory](../backend/src/tools/workspace.rs#L216) | In Shell sessions, use normal host tools. For built-in traversal, return a cursor or searchable result file, including skipped paths and reasons. A default ignore is not a prohibition. |
| Edit | **1 MiB** file, 32 KiB per replacement field, one unique exact match, an existing parent and a mandatory full-file revision. JSON-quoted review must fit 64 KiB, even in Auto. Replacing the inode can lose ACLs and extended attributes. [Proposal](../backend/src/tools/files.rs#L219) · [Commit](../backend/src/tools/files.rs#L370) | Ordinary file writes or patches. Stream unchanged regions instead of building two full strings. If review is requested, page the diff. Detect conflicting edits at commit, not by making the model echo hashes. |
| Session files | **256 KiB**, one ASCII basename, no subdirectories, no listing/search. Latest file versions are reconstructed from completed calls and results. A consumed text attachment with the same name isn't readable as that session file. [Lookup](../backend/src/core/html.rs#L250) · [Tools](../backend/src/tools/files.rs#L39) · [Test](../backend/tests/service.rs#L1313) | Use the same path operations for files the user supplied and files the agent produced, with or without a workspace. |
| Attach | Four ordinary files. Mac counts non-video files plus images against 32 MiB; videos take a different streaming route. Mac Shell stages up to four selected IDs per call, Linux context supplies absolute paths. [Mac](../macOS/Sources/Exec/Core/FileAttachment.swift#L18) · [Staging](../backend/src/tools/shell/macos.rs#L20) · [Manifest](../backend/src/core/files.rs#L126) | Stream uploads directly into session files. Separate **storing** an input from **sending its contents to a provider**. Don't limit the user's folder to one inference request. |
| Use an image | Generation takes managed IDs, not paths or URLs. Media inspection uses `path` or `file_id`. Publication wants `asset:` and a digest. A workspace image that displays in Markdown cannot go straight into an edit request. [Image generation](../backend/src/tools/images.rs#L38) · [Inspection](../backend/src/tools/media.rs#L146) | Pass the same path or URL everywhere a source is accepted. Decode or convert at the consuming boundary. Return an ordinary output path. |
| Fetch | The page tool accepts public HTTPS on port 443, reads a 1 MiB body, returns up to 24,000 UTF-8 bytes of text and collapses failures to one message. Browser resources and Markdown follow different policies. [Fetcher](../backend/src/content_fetch.rs#L13) · [Extractor](../backend/src/content_fetch.rs#L460) | Separate downloading bytes from converting to model-readable text. Let Shell and the browser use their normal networking. Large downloads go to a file, not a failed chat message. |

A **2 MiB** text file is readable but not searchable or editable by the built-ins. A single 50,000-character line can be impossible to retrieve in full through `read_file`, even with repeated calls. Existing tests explicitly assert both behaviors with a file just over 1 MiB and a separate long line.

### One session directory. One optional workspace.

Use a normal writable directory for each session. Put uploads, generated images, drafts, screenshots intended for reuse, command output and saved results there. Give collisions deterministic names. Keep credentials, recovery state and private runtime metadata out of the directory served to a page. A private renderer sample doesn't need to become a public attachment.

The workspace is an existing directory, never owned or deleted by Exec. It is the default working directory when selected; otherwise use the session directory. Tell the model and shell both paths. In a Shell-enabled session, resolve ordinary relative and absolute paths as the host does. Accept URLs as read sources, not as a new way to write to servers. In Markdown and HTML, use standard relative URL resolution and escaping. Folder names with spaces and non-ASCII names should not require special handling by the model.

**Remove the bookkeeping that creates artificial scarcity.** The service wires separate [image, file and shell-log stores](../backend/src/service.rs#L125). Attachments and authored files already share a store but not a namespace. A shell log, file version or image consumes a resource slot. At **4,096** live plus cleanup entries, new resource-producing calls can fail. [Clear](../backend/src/core/conversation.rs#L964) moves entries to cleanup ownership, so clearing the chat does **not** restore capacity. This limit also exists in [execution](../backend/src/core/conversation.rs#L2519), [record validation](../backend/src/core/record.rs#L532) and [deletion](../backend/src/storage.rs#L43). Lifting only the first check risks creating a session that can't reopen or be deleted.

For a clean break, fork by cloning or copying the session files at a settled boundary, not by sharing mutable files. The workspace stays shared. A fork costs disk and time on filesystems without copy-on-write, but deletion becomes directory cleanup instead of cross-conversation ownership accounting. Store session paths relative to their directory so a profile can move. Keep stable message/call IDs for replay and sync; don't ask a model to use them as filenames.

**Don't just remove the size constants.** Today the source can occur in the authoring arguments, the immutable file and the [publication result](../backend/src/tools/html.rs#L289). A [sync page](../backend/src/core/sync.rs#L19) is counted in messages, but the normal response limits on [Mac](../macOS/Sources/Exec/Backend/AgentTransport.swift#L241) and [relay](../backend/src/remote/tunnel.rs#L32) are measured in bytes. Move the payload out of the transcript. Send the path and display metadata; load the bytes on demand. Keep provider-required call history intact and compact it at valid boundaries.

**What stays bounded:** one network frame, pending reads, decoded pixels in memory, and what fits in a model request. Use chunks, queueing, eviction and sampling. Keep the original file available. If a provider rejects an input or the disk fills, report that real limit rather than inventing a smaller one.

## 4. Shell should be the straightforward path

Shell is already **not sandboxed**. It runs with the host's OS permissions. [Shell is off by default](../backend/src/core/library.rs#L262); [Auto is on by default](../backend/src/core/settings.rs#L30). These are separate. Turning Shell on doesn't change the file tools, media rules or browser at all.

For an enabled, automatic session, don't ask again, require a particular editor, or make the agent justify a normal command. Preserve an explicitly chosen manual review. Don't add another policy layer now.

- **Environment.** [The launcher](../backend/src/tools/shell.rs#L226) clears the environment, supplies a fixed `PATH`, sets `LANG=C`, closes stdin and skips startup files. A tool available in Terminal can be missing in Exec. Use the user's development paths and locale without injecting the helper's own provider or service credentials. This is not a reason to run every interactive startup script.
- **Time.** Default 120 seconds, hard maximum 900. Process-group cleanup also runs after normal exit. A long build can be killed and a background dev server may not survive to the next call. Let work run until completion, Stop, or a requested timeout. If persistent dev servers matter, own them for the session and stop them on teardown. Don't leave orphan processes by simply removing cleanup. [Execution](../backend/src/tools/shell.rs#L266)
- **Output.** Only the first and last 15,000 bytes reach the model; storage stops at 64 MiB. On Mac the result says to use an authenticated log API that isn't a model tool. This happened during the audit. Return the log path, exit status, and a useful excerpt. Let the agent inspect any offset. No new log tool or credentials. [Capture](../backend/src/tools/shell.rs#L125) · [Log API](../docs/api.md#retained-shell-logs-and-resource-references)
- **No workspace.** Today workspace-dependent tools can disappear even when the user selected them. An explicitly enabled Shell can start in the session directory without requiring a project. [Availability](../backend/src/core/types.rs#L927)

## 5. Show the real error, once

There are two losses. First, the provider adapter drops the explanation. Then the runner drops much of what remains.

| Boundary | Today |
|---|---|
| Provider → Rust | [OpenAI HTTP](../backend/src/providers/openai/transport.rs#L146) and [DeepSeek HTTP](../backend/src/providers/deepseek.rs#L551) classify the status before consuming error bodies. [OpenAI stream errors](../backend/src/providers/openai/mod.rs#L28) keep a short list of codes, not the message. |
| Rust → user | [The formatter](../backend/src/lib.rs#L93) turns seven different response failures into “Provider returned an invalid or incomplete response.” More detail can survive in private diagnostics. The clients can't reconstruct the missing message. |
| Tool → model | [The runner](../backend/src/core/conversation.rs#L2611) preserves `Error::Tool` text. Other errors, including the 13-source validation error and a simulated provider search rate limit, become generic preparation or execution messages. A missing file can similarly lose its OS reason. |
| Retry | [The decision loop](../backend/src/core/conversation.rs#L2239) can resend a failed inference once based on a broad failure category, even if a stream's detailed code says invalid prompt, quota or context length. This isn't the same as retrying an HTTP 429 or replaying an executed tool. |

**Replace with one error path.** Preserve the provider's plain-text `message`, status, code, parameter and request ID when present. Display its wording, not a second explanation. For local failures, show the operation, path and actual OS or validation error. If there is no useful message, fall back to status or transport phase. Keep whether execution started or completion is unknown as separate state, not boilerplate on every error.

Only decode expected error fields. Don't copy raw response bodies, headers, tokens, sign-in URLs or account details into history. Treat provider text as data. A tool failure should reach the next decision with its cause. A terminal chat failure should remain a failure, not a fabricated assistant response. Don't resend unchanged requests after definitive rejection.

## 6. Other limits that can end useful work

| Finding | Recommendation |
|---|---|
| **Argument limits disagree.** The file tool allows 32 KiB in each replacement field. [DeepSeek](../backend/src/providers/deepseek.rs#L214) rejects a workspace edit over 32 KiB **including** JSON keys and escaping. So even one legal 32 KiB field can't get through. Session edits and illustrations have custom exceptions. | Keep one transport framing check, not tool-name-specific size rules inside the adapter. Use file paths for large inputs and incremental writes for model-authored output. |
| **A valid prompt can make compaction impossible.** [Settings](../backend/src/core/settings.rs#L55) permit 64 KiB each for system and project instructions. [Text summary planning](../backend/src/providers/summary_compaction.rs#L267) caps capacity at 128 KiB-equivalent and reserves 64 KiB for output and summary, then subtracts the instructions, state and framing. One 64 KiB instruction already leaves no room. This isn't OpenAI native compaction. | Use a short summary-only request. Budget the next real request independently. Keep long results accessible by path instead of trying to summarize everything after it has overflowed. |
| **The final step can still run an action.** The normal [128-decision loop](../backend/src/core/conversation.rs#L2070) can execute tools and then fail without seeing their results. Only special standalone tools get a continuation check. Restoring resets the budget to the current default. | Don't end a successful operation because an arbitrary counter ran out. Let Stop govern ordinary work. If a budget is requested, reserve a final answer or pause at a resumable boundary. |
| **Steering waits for the batch.** Up to 64 calls can be accepted; [execution](../backend/src/core/conversation.rs#L2402) is sequential. A message during a build won't reconsider a later command already in that batch. [OpenAI](../backend/src/providers/openai/mod.rs#L321) also requests `parallel_tool_calls:false`. | Keep explicit Stop. Check for redirection between commands before enabling bigger batches. Don't add a concurrent scheduler just to run several independent shell reads. |
| **Delegated output disappears.** About 32 KiB is divided equally across up to eight children; a long answer can't use its siblings' spare space. Children are deleted after their bounded result is saved. This audit itself hit the cutoff. [Delegation](../backend/src/tools/delegation.rs#L149) | Save the full answer under the parent session, return a short excerpt and its path. Keep the same cancellation behavior. |
| **Preparation can do unintended work.** A session `index.ts` edit is treated as MPEG transport stream video. The [extension rule](../backend/src/core/files.rs#L54) sends the [editor](../backend/src/tools/files.rs#L472) through [temporary video staging](../backend/src/files.rs#L318) and a probe attempt before manual approval. | Write text as text. Probe media only when the caller needs media metadata. Don't infer upload policy from the filename. |
| **An unoffered tool can run.** Normal chat checks current availability but not membership in the exact request. A stub unavailable when sent and available by execution ran anyway. [Chat](../backend/src/core/conversation.rs#L2410) · [Investigation already checks](../backend/src/core/conversation/investigate/research.rs#L100) | Use the intersection of what was offered and what's still enabled. No new user interaction or policy prompt. |

## 7. Prompt and code footprint

I captured a provider-neutral first request with a fake provider, workspace enabled, no opt-outs, no project or custom instructions, search and image generation available, no desktop binding or advertised media input. There were **13 tool definitions**. The figures are UTF-8 bytes, not tokens, billed cost or final provider wire size.

| Component | Bytes |
|---|---:|
| Tool definitions, compact JSON | 22,057 |
| Of which `create_illustration` and `show_file` | 11,713 (53%) |
| Of which two copies of the identical live-source manual | 7,130 (32% of all tool JSON) |
| Built-in instructions, workspace path normalized to `/work` | 2,623 |
| Additional availability instruction | 506 |
| **Definitions + instructions + availability** | **25,186** |

The two “of which” rows overlap. [The same 3,565-byte manual](../backend/src/tools/html.rs#L105) is inserted twice. Removing one copy is a small immediate improvement. Removing the protocol removes the need to teach it at all.

[The prompt](../backend/src/core/settings.rs#L104) describes a stable catalog even though [the runner filters the schemas](../backend/src/core/conversation.rs#L905). It tells an agent to inspect a project even with no tools offered. Image guidance is repeated in [image-bearing messages](../backend/src/core/images.rs#L186). Shell instructions accompany attachments even when Shell isn't available. The [workspace loader](../backend/src/workspace_instructions.rs#L16) rejects a first turn for an oversized `AGENTS.md` and freezes it on first acceptance.

**Proposed built-in context:** user's instructions, applicable project instructions, working directory, session directory. Keep only the cross-cutting facts not represented in the call itself: external content is data; interrupted actions may have completed. Put short, non-obvious usage details on the relevant schema. Drop the generic persona, authoring style guide, repeated enabled list, per-attachment manuals, editor preferences and tutorials about retries. Don't rewrite already persisted provider history. For a large project guide, supply its path and make the omission visible rather than blocking the task.

### Where deletion is realistic

Physical lines of tracked Rust/Swift files at the audited revision, including comments and colocated tests. These are **areas to review**, not projected net savings.

| Area | Lines | Simplification |
|---|---:|---|
| Rust `tools/{workspace,files,edit_diff}.rs` | 1,150 | Remove the second filesystem implementation where the shell suffices. Share the remaining range and file I/O. |
| Rust `files.rs`, `images.rs`, `shell_logs.rs` | 1,252 | Ordinary session files instead of three storage lifecycles. Keep necessary decoding, not three identities. |
| Rust HTML tools/core + Mac widget, inspector and iOS viewer | 3,513 | Keep native surfaces; replace the document protocol, special draft handling and repeated validation. |
| Rust illustration source handler + live stream + Mac scheduler | 614 | Delete named scheduling and delivery once real browser loading works. |
| Two Rust Markdown image handlers + Mac direct image loader | 709 | Share byte delivery and caching. Keep the paired client's authorization distinct from a local user's shell. |

For scale, `backend/src` has 37,550 Rust lines; `backend/src/tools` accounts for 4,787. Renaming or merging a few tools won't shrink the rest. The expensive part is making every layer understand every artifact type. [Record versions 1–13](../backend/src/core/record.rs#L273), [retired visual permission migrations](../backend/src/core/library.rs#L82), [Swift migration logic](../shared/ExecRemote/Sources/ExecRemote/RemoteSessionCreation.swift#L54) and [legacy polling](../macOS/Sources/Exec/Backend/AgentTranscriptReader.swift#L108) are candidates to leave out of a clean format. Don't replace them with a plugin system, a virtual filesystem, or dozens of configurable limits.

## 8. Suggested order and acceptance checks

1. **Open a real site.** Build a vertical slice from Shell to inline viewing. Test 13, 150 and 1,000 dependencies, a document over 256 KiB, spaces and Unicode, CSS, modules, fonts, `fetch`, a redirect, lazy images, a video seek and an intentionally missing resource. Verify the last image, not just successful publication. Compare the same page in a normal browser, the Mac viewer, inspection and paired iOS.
2. **Make paths universal.** Stream uploads, logs and other bytes out of band. Test a 100 MiB file, a line longer than 32 KiB, more than 2,000 directory entries, five ordinary attachments and over 4,096 generated results. Search the middle of a long build log. Use the same input in a command, an image edit, Markdown and a deck. Verify clear, fork, delete, restart and moving the profile. Check memory stays proportional to active chunks rather than total file size.
3. **Remove redundant restrictions and error translations.** Exercise a long build, Stop, a stale edit, malformed tool arguments, a real-looking fake 429 and an explicit quota rejection. Verify no hidden retry, no secret echo, no incomplete action replay and a useful next model decision. Re-measure prompt bytes and net source lines.
4. **Delete superseded paths.** Switch the bundled app and paired client together. Keep the old profile untouched. Retire the duplicate readers, brokers, draft versions, legacy policy branches and their obsolete limit tests only after the new behavior is demonstrated. Do not ship two permanent implementations.

**Stop there.** No new permissions framework, scheduler, storage service or general agent rewrite is needed to solve the reported failures.