# Exec Remote for iOS

A thin SwiftUI client for accessing the Rust backend remotely. It contains no agent runtime, shell tools, provider credentials, or local conversation database.


## Simulator

1. Start the relay as described in [`relay/README.md`](../relay/README.md).
2. Build/open the current Mac app; configure **Settings → Remote Access** with `ws://127.0.0.1:8787` enabled.
3. On the Mac, create a pairing QR code and click **Copy to clipboard** beneath it. On the unpaired simulator, tap **Set Up Manually**, paste the invitation into the alert, and tap **Pair Device**. On a device with a camera, **Scan Pairing QR Code** opens the scanner. Manual entry uses the same invitation validation and connection flow as scanning on a physical device.

Launch without `--ui-fixture` to connect to the real backend. Use the isolated UI fixtures below for checks without network or Keychain access.

CLI simulator build:

```sh
cd iOS
xcodebuild -project ExecRemote.xcodeproj -scheme ExecRemote \
  -sdk iphonesimulator -configuration Debug -derivedDataPath .build build
```

Keep Xcode's default **Sign to Run Locally** simulator signing enabled. An unsigned simulator build can launch but cannot use its Keychain.

## Isolated UI checks

The `ExecRemote` scheme includes focused UI tests. Screenshot attachments include the native middle-row swipe state. Session controls are standalone SwiftUI buttons in a transparent bottom safe-area inset, with no toolbar or full-width bar background. 

Run from `iOS/` on an installed simulator (replace the device ID):

```sh
xcodebuild -project ExecRemote.xcodeproj -scheme ExecRemote \
  -configuration Debug -destination 'platform=iOS Simulator,id=SIMULATOR_ID' \
  -derivedDataPath .build -resultBundlePath .build/ui-checks.xcresult \
  -parallel-testing-enabled NO test
xcrun xcresulttool export attachments --path .build/ui-checks.xcresult \
  --output-path .build/ui-screenshots
```

The tests launch with `--ui-fixture`, using only synthetic sessions and delayed fake responses. This launch mode exists only in Debug simulator builds and injects a fake transport and in-memory credential storage, exercising the real foreground/recovery lifecycle without network or Keychain access. Local display preferences use a separate UserDefaults suite, reset on each fixture launch.

`SessionUITests` also uses `--offline-actions-fixture` for offline menu/form access, one fixed top pill across navigation and settings/creation sheets, disabled offline workspace selection, and message cancellation. `--folder-disconnect-fixture` disconnects during an already-open picker read to check its neutral offline message and retained valid choice. Pill checks sample its solid fill and transparent surroundings, count instances, and compare its frame before/after navigation and keyboard presentation. Recovery checks require unchanged controls, composer, and last-row scroll endpoints, not reclaimed bottom space. `--recovering-host-fixture` rejects the initial connection, delays the next automatic observer retry by 30 seconds for offline layout checks, then recovers without a menu action. Adding `--delayed-host-failure-fixture` delays that first failure by ten seconds so the composer can retain keyboard focus through both pill transitions. `--delayed-startup-fixture` starts without cached data and delays the first successful connection by ten seconds, checking pending startup without waiting away a banner flash and comparing root/sheet geometry after success. `--delete-fails` checks action-error dismissal by downward swipe, with taps, horizontal/upward drags and short drags leaving the notice intact. `--session-title-fixture` delays conversation reads by five seconds and returns snapshot titles different from the catalog. It checks titles while reads are pending, switching sessions before a read finishes, and cached reopening. These are pending/settled-state checks, not frame-by-frame measurements of navigation animations.

`SettingsUITests` uses `--settings-fixture` for shell cards with descriptive and blank titles. Additional flags cover an offline host (`--settings-offline`), delayed save acknowledgement (`--slow-settings-save`), a rejected first save followed by a background library edit (`--settings-save-fails`), and accepted saves whose subsequent read fails (`--settings-refresh-fails`). A second save would succeed after the simulated rejection, so an automatic retry would incorrectly dismiss the sheet and fail the draft-preservation check.

`TranscriptUITests` uses `--transcript-fixture --transcript-markdown` with `--ui-fixture` for interleaved paragraphs, a multiline fence, a deliberately wide aligned table, and literal user Markdown. Its block regression checks one selectable multiline code region and drags across the visible table row to fully reveal the last column without changing text geometry or the transcript's vertical position. Queries use the observable text regions because UIKit flattens the non-element block and horizontal scroll wrappers in the accessibility hierarchy; before/after `debugDescription` output records the hierarchy in the test log. Use `build-for-testing` instead of `test` to compile these checks without launching a simulator.

## Screenshot-free native transcript checks

`NativeTranscriptTests` is a hostless simulator unit-test target. It compiles only the native transcript and scroll state with the existing shared packages—not the app, store or credential code. Its synthetic grouped tools exercise disclosure anchoring, streaming, inset changes, collapse and follow-state transitions. Layer assertions verify all 15 accent dots remain exactly `#007AFF` in light/dark appearance even with a red ancestor tint. These tests use no UI automation or screenshot attachments:

```sh
cd iOS
xcodebuild -project ExecRemote.xcodeproj -scheme ExecRemote \
  -configuration Debug -destination 'platform=iOS Simulator,id=SIMULATOR_ID' \
  -derivedDataPath .build -only-testing:NativeTranscriptTests \
  -parallel-testing-enabled NO test
```

Store tests additionally use a manually released thinking-delay clock and fake change notifications for cancellation, response gaps, operation replacement, session switching, hidden streaming and suspension. Native tests drive the disclosure action and scroll-state input directly; physical touch/momentum, interactive keyboard dismissal and on-device Reduce Motion still need manual validation.

## Compose with attachments

Tap the **paperclip** left of the message field to choose files, select photos, or take a photo on a camera-equipped device. Picked items appear above the composer and can be removed before sending. You can send attachments without typing a message. The photo picker does not require full library access; the camera asks for permission on first use. Library and camera photos are resized to at most 8192 pixels (4096 when picking for a group of 15 or more photos) on their longest edge and sent as JPEGs without the original metadata. Files are sent as chosen.

Ordinary files use private on-disk drafts and stream to an updated host in acknowledged chunks. They do not consume the photo budget. A message can include up to 600 photos sharing 32 MiB in total (after JPEG encoding). With 15 or more photos, every photo must fit within 4096 × 4096 pixels, including earlier picks. If an earlier photo is too large, remove it and pick it again with the group. Upload starts on Send and requires a host that supports remote attachment uploads. Sent photos preview immediately from the composer bytes. After upload, those bytes go into the same host- and conversation-scoped cache as downloaded images, so the sender does not have to download them again. To open a chat directly on the simulator without pairing, launch with `--ui-fixture --open-composer-fixture`. You can check the menu and picker presentation in the simulator. Verify actual camera capture on an iPhone or iPad.

## Transcript artifacts

Tap the center download button on an attachment, generated image, or supported Markdown image to display it. These previews reuse cached bytes and do not download on scroll. If dimensions are unknown for a public HTTPS image, a placeholder uses a fallback ratio until download. Tap a displayed image to expand it from its thumbnail. Pinch or double-tap to zoom and drag to pan. At normal zoom, swipe down to shrink it back to the thumbnail, or use Close at any zoom level. Opening a preview does not download the image again. Long-press a displayed transcript image tile and choose **Save Image to Photos** or **Save Image to Files** to save the original without downloading again. Both are also available as VoiceOver actions. Only saving to Photos requests permission to add images; Exec Remote does not request access to read your library. If access is denied, use Files or enable Photos access for Exec Remote in Settings. The device cache (64 MiB total) is cleared for a deleted conversation or forgotten host; exported files are independent.

Published sites are live, not snapshots. The inline browser fits the page as it changes, so vertical swipes scroll the transcript. Eligible sites can request access to the phone’s microphone, camera, location and motion sensors. WebKit and iOS handle consent.

Online sites open at their HTTP or HTTPS URL on the device. Each local preview has its own temporary loopback HTTP origin. Its entry point and assets come from the paired host in bounded reads over the authenticated relay or direct connection. There is no host credential or native command bridge in the page.

The published directory is the unit of access. Scripts can read its files and send data over the network. Reopening loads the current site; changed or missing files affect what appears.

## Settings

Tap the gear on the sessions page to open Settings. **General** controls automatic session titles. **Default Model** and **System Prompt** have their own pages. Edits to shared settings require a connection.

**Remote Hosts** lists your saved hosts. Tap **+** and choose **Pair via QR Code** for the camera or **Set Up Manually** to paste an invitation. Back out of the scanner or cancel manual entry to stay on Remote Hosts. Tap a host to switch, or use its **…** menu to rename or forget it; forgetting requires confirmation.

**Host Type** defaults to **Automatic**. An updated host identifies itself on connection: the Mac app shows a monitor and a standalone backend shows a server rack, even when it runs on macOS. iOS remembers that icon offline. A host that hasn’t reported a type has a generic network icon. Choose **Mac** or **Server** in its **… → Host Type** menu to override the icon on this device without reconnecting.

**Apply** appears when the system prompt was edited. It dismisses immediately and sends one store-owned `PATCH /v1/library` in the background; failure reopens the preserved draft without retrying. The **×** closes unchanged settings without writing. Background library refreshes do not overwrite a dirty draft. An unchanged sheet can close offline; an unsaved prompt cannot be dismissed by swiping or applied while offline.

## Sessions and transcripts

New Session starts at **Choose workspace**. Tap **Create** without choosing a folder to use private session files only. The folder browser can start in a recent workspace, but browsing alone never assigns it. Workspace and Permissions open in the same navigation stack. When the draft is ready and the host is connected, tap the blue **Create** button to start the session.

Tapping the workspace or a subfolder immediately shows its name in the navigation bar and its full path in **Location**. If the starting folder is unknown, the title stays **Choose Folder** until the host identifies it. The **up one level** row returns to the enclosing page. Only the new listing fades in after the read succeeds (appearing immediately with Reduce Motion). Touch and hold **Location** to copy the full host path. After loading, **up one level** appears first among the navigation rows only when the host reports a valid parent. Back (including the edge swipe) retraces your steps without changing the draft.

Only **Choose** in the top-right applies a folder. It uses the last validated path while a new folder is pending or fails to load, and is disabled until the first successful read. A failed read offers **Try Again** and displays the last valid **Location**, if any. Browsing cannot start offline; an already-open picker shows **Connect to the host first.**, retains its last valid choice, and reloads on reconnection.

Use **Settings → Permissions** to set host defaults for new sessions. The new-session **Permissions** editor starts from those defaults. Choose **Off**, **Ask**, or **Allow** for each capability, or choose a preset. **Restore Defaults** resets the draft to the host defaults. A mixed row keeps its individual tool settings until you change it. To edit an existing idle session, tap the sliders in its title bar, make changes, and tap **Save**. Neither editor changes other sessions or the library. Allowing Terminal without further prompts requires confirmation.

When a tool asks for approval, **Allow once** applies only to the pending call. **Always deny** and **Allow for session** remember the decision for that session.

Session cards show a one-line title and grey spinner at the top, then workspace left/time right in the footer. Child sessions are smaller grey buttons inside their parent card, between its title and metadata. They are independently selectable, without their own status or delete action. Parent cards retain native swipe deletion. iOS user bubbles use a consistent width and fixed iMessage blue.

During a running turn, the blue transcript indicator shows **Reasoning** after a 500 ms response gap. Visible streaming prose suppresses it unless the host explicitly reports `responseGap` or `generatingToolArguments`. A pause or proposed tool name alone does not start the delay. An observed `activeToolCallID` shows its activity label immediately, even when the call has no transcript row. Calls that finish between host snapshots are not replayed as live activity. Approval, cancellation and terminal states suppress the indicator. A new **Reasoning** indicator fades in over 0.4 seconds; named activity does not wait for or restart that fade. The dots use fixed sRGB `#007AFF` and freeze under Reduce Motion. Resident hidden sessions track gaps without restarting the delay when reopened. Backgrounding or losing the connection cancels pending delays but keeps already-visible reasoning or tool activity with the resident chat. On return it shows immediately as the last known state; the next host snapshot updates or clears it. Nothing is persisted across process termination.

Each run of visible actions starts collapsed: **Ran 1 tool** for one action or **Ran N tools** for several. Open the badge to see the tool cards, then expand any card to inspect its details. Successful activity-only calls add neither a row nor a count. Published artifacts appear separately and end the preceding run. Failed, denied, interrupted, and unexecuted calls stay inside the run; their status is visible on the individual card, not on the badge. The badge appears when the first visible action finishes. While the next tool runs, its activity appears below the badge. The count changes only when that tool finishes.

Shell cards show the supplied description, or **Run shell command** if it is missing or blank. Expand the card to read the exact command, including line breaks, and its output. Approval prompts still show the command itself.

Assistant Markdown stays inside each virtualized message cell. Ordinary paragraphs share selectable TextKit regions; tables use natural-width columns at the existing Dynamic Type footnote size, with bold headers, Markdown alignment and horizontal scrolling rather than font shrinking. Fenced code uses one continuous rounded surface and one selectable multiline text view, scrolling horizontally for long lines. Native selection works within each text region/cell; its menu adds **Copy Code Block**, **Copy Table** (tab-separated), and **Copy Message** (the original Markdown) to copy across region boundaries. User and host-queued bubbles stay literal, except that explicit paste ranges display as inline **N pasted words** badges. Tap a badge to view the original paste; copying a selection expands every selected badge to its original text. Block scroll offsets survive updates while their message cell is resident, and reset on cell reuse.

Primary action buttons use blue glass backgrounds with white labels on supported iOS versions. A passive, icon-only **Host connection lost** badge appears only after a connection or synchronization failure, never merely during startup, a pending healthy reconnect or intentional scene suspension. Its failure state survives retries and unrelated action errors until authentication succeeds, the host is forgotten or a new host is paired. One transparent, scene-owned, non-key window at normal level + 1 keeps the red-tinted circular badge above all app pages and sheets, below system status/alert levels. This is app-only, not an overlay over other apps or iOS permission alerts. A native attachment outside the root navigation stack owns its lifetime, with cleanup on root teardown or scene disconnection. All touches pass through, keyboard focus stays in the primary window, and status-bar appearance remains delegated to the primary app hierarchy. The badge sits at the trailing edge, vertically aligned with the inline navigation titles. The host and session title bars reserve room for it whether connected or offline, so it never covers a title or changes scroll insets. VoiceOver still announces the connection failure. It slides down from the top and fades over 0.2 seconds, without animation under Reduce Motion. Normal reconnect is automatic while active and on return to the foreground; Settings → Remote Hosts manages pairing without a redundant Reconnect action. Forgetting and manual pairing remain available. Action failures remain separate red-tinted notices with selectable text. Tap the gray ×, swipe downward, or use the accessibility escape action to dismiss them. Tapping the message itself or dragging horizontally or upward does not dismiss it. Connection-only failures do not create action notices. These are in-app notices, not system completion notifications.

Menus and New Session remain available during reconnects and unrelated commands. Actual writes use separate creation, shared-library and conversation locks; acknowledgements release their locks before readback. Accepted operation IDs make Stop available without waiting for the sent bubble to reconcile. Duplicate/conflicting commands and cancelling operations remain guarded.

Send can retain **one unsent message** while disconnected, loading a session, or waiting for a preceding send acknowledgement. With a cached idle transcript it appears immediately as a blue user message; the composer’s cancel button returns it to the draft while still unsent. Active, dependent, and cold sends appear in the gray input queue. Placement is captured at tap time and kept through dispatch until a host read reconciles the row. The buffer expires silently after 30 seconds; expiry, cancellation, leaving the session, or backgrounding without a send-time grant removes the bubble and returns its text to the composer ahead of anything typed since. Before automatic dispatch, a fresh read validates the original session and operation. A changed/finished operation returns the message to the draft rather than converting steering into a new turn. Unknown intent never binds to an unobserved active operation. Once handed to the transport, a command is never automatically replayed, including after a lost acknowledgement; a failed send also returns its dependent unsent message to the draft.

The conversation header and grouped-list swipe actions use native automatic appearances, including the system top scroll-edge blur/fade. No custom swipe backgrounds or navigation-bar color overrides are applied. Only an immediate Send that starts a new turn and whose delivered row can be identified reserves response space and anchors the bubble eight points below the navigation bar. When queued input (including steering and offline sends) is delivered, the transcript keeps its reading position or continues following the bottom if already at latest. Streaming changes coalesce instead of jumping per layout. Reading history keeps its viewport and only an explicit downward scroll to the bottom resumes following. Expanding or collapsing a tool captures its header before the grouped cell is remeasured and enters reading mode. Streaming, keyboard/composer insets and automatic bottom clamping do not rearm following. On opening, the transcript is positioned without animated scrolling, then fades in over 0.2 seconds. Subsequent streaming, keyboard and disclosure updates do not restart that fade. Reduce Motion reveals content and aligns immediately.

## Foreground synchronization

After its initial read, the store consumes `RelayClient.changes()` rather than polling. The first notice on every subscription and every epoch change trigger a catalog/library and resident-conversation catchup, closing the read/subscribe race. Later notices refresh only changed revisions. Hidden sessions in the three-entry recent cache stay warm; unopened or evicted histories are not fetched. Opening a session still displays cached data immediately and refreshes it on activation. Equivalent in-flight history reads share one request; a newer notification can require an incremental follow-up, but does not discard the usable initial page. Initial and older pages contain up to 32 transcript entries. Older pages load only after a deliberate pull down at the absolute top, with a native refresh spinner; reaching the top or programmatic scrolling never fetches history. Each completed prepend preserves the reading position, and failures require another pull rather than an automatic retry. Transcript updates retain pagination, optimistic sends, deletion tombstones, and stale-read guards.

The authenticated tunnel advertises notification support in its `ready` handshake. The client subscribes once over the existing encrypted WebSocket; API replies and coalesced notifications share that connection. Notifications contain revisions, not transcript bodies.

Subscription failures, malformed notices/pages, API rejections, and stream termination use read-only reconnects with bounded backoff (up to 30 seconds), never fallback polling or command replay. Temporary scene inactivity (for example, Control Center) keeps the same connection and observer. Backgrounding stops observation and disconnects promptly when no user send is pending; foreground observation catches up without discarding cached sessions or drafts. Replacement observers await their predecessor and `stopChanges()` ownership release; asynchronous stream termination cannot disconnect a shared mutation. Histories skipped for pending DELETEs remain dirty without spinning, and a failed deletion catches up on the next unchanged heartbeat.

The relay admits 64 waiting commands plus one active request. Site reads wait separately, with one chunk pending per HTTP reader. Each preview services six connections at a time; additional connections wait. Cancelling a reader removes its queued read or drains the one accepted chunk. Commands are never replayed. File uploads have an idle deadline renewed by progress, and cancellation before the final chunk aborts the partial body. After successful notification opt-in, one generation-scoped timer closes a half-open connection after about 70 seconds without authenticated traffic (host heartbeats are 20 seconds). The usual 45-second deadline for active commands takes precedence over that timer.

## Last-send background handoff

The Send button captures its text and requests a short `UIApplication.beginBackgroundTask` assertion **before** scheduling asynchronous work. Locking/backgrounding can then give already-admitted input time to reach the host. One assertion covers the outstanding sends, including a dependent queued followup; it ends on acknowledgement/failure or OS expiration, never on completion of the model answer or a transcript download. Host-accepted operations continue independently; background teardown does not send a host Cancel command.

A queued message may make one initial attempt within its original 30-second deadline, after a fresh read validates its original target. An offline queue gets at most one background connection attempt, not a retry loop. Expiration or denied background time cancels unsent work and restores the draft ahead of newer text. Delivery that cannot be confirmed is marked uncertain and reconciled on foreground return, **never automatically resent**. An expired queue cannot resume hours later.

This is best effort, **not a delivery guarantee**: iOS may deny or expire time, terminate the app, or lose network access; the relay and host must be reachable and the host awake. There is no permanent background socket, background polling, push notification, or new background mode/entitlement. Reconnection uses the already-loaded pairing key in memory; Keychain accessibility remains `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`. Unsent drafts remain in memory, not a durable outbox surviving process termination.

## Verification

From `iOS/`, run `swift test --scratch-path .build/notification-store-checks` on macOS for isolated store checks (fake transport, manually advanced retry clock, and in-memory credentials; no user Keychain or model calls). Coverage includes idle/duplicate notices, changed-only and hidden-cache refreshes, eviction, initial/reconnect/epoch catchup, coalescing during reads, explicit unsupported fallback, bounded failure backoff, suspension/cancellation, pagination, in-flight sends/deletions, and no mutation replay. Handoff tests inject grants, expiration, held transport replies and clocks for inactive/background ownership, ACK-bound release, denied/expired time, queued validation/deadlines, foreground/stale-callback races, draft ordering and no replay. From `shared/ExecRemote/`, run `swift test` for shared transport/presentation checks. Build the app with the simulator command above.

For the focused send/queue and viewport checks, run from `iOS/`:

```sh
swift test --scratch-path .build/notification-store-checks --filter 'TranscriptScrollTests|QueuedInputTests|ActionReadinessTests'
```

The shared package also has an opt-in end-to-end test using actual Rust backend and relay processes. Build both binaries, then run from `shared/ExecRemote/`:

```sh
EXEC_TEST_BACKEND=/absolute/path/to/exec-agent \
EXEC_TEST_RELAY=/absolute/path/to/exec-relay swift test
```

The fixture uses temporary profiles, synthetic credentials, loopback sockets, and no provider requests or user Keychain access. It verifies pairing, push notifications interleaved with mutations, shared settings, and device revocation. Without the two binary paths, this integration test is skipped. Store/transport unit tests use fake clocks and transports to exercise cancellation, reconnect, bounded buffering, and missing-heartbeat recovery.

Simulator compilation and these isolated checks do not replace physical-device lifecycle/network testing.

On a paired phone, separately check brief Wi-Fi/cellular interruptions, locking/unlocking, and foreground/background transitions during connection and an active turn. Keep the host awake for these checks; a sleeping or offline host cannot serve requests.