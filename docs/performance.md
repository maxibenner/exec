# Local performance measurements

Run scripts from `macOS/`. These tools do not make model calls or read credentials.
No third-party profiler installation is required.

## Checkpoint writes and streaming CPU: before and after

### Same recovery points, fewer writes

A real Rust conversation turn appended one 4 KiB fake reply to an existing APFS
record. Each save still produces a complete JSON file: eligible private macOS
records of at least 256 KiB are cloned into a stage and only changed 16 KiB blocks
are written. Validation, file sync, atomic rename and directory sync are unchanged.
Small records and filesystems without cloning keep the full writer; there is no
journal, migration or startup replay. Permission or identity uncertainty is not a
reason to retry a partially attempted save.

| History and delivery | Checkpoints (both) | Process disk writes before → after |
|---|---:|---:|
| 32 messages, burst / paced | 6 / 9 | 147,456 / 221,184 B, unchanged |
| 2,000 messages, burst | 6 | 7,249,920 → 1,261,568 B (−83%) |
| 2,000 messages, 50 ms/chunk | 9 | 10,870,784 → 1,298,432 B (−88%) |

The paced turn still committed **10.83 MB of logical JSON**, and took 3.50 s before
vs 3.54 s after. This is a write-volume improvement, not a latency claim: full
serialization and comparison still do work, and an edit that shifts most of the
JSON can still dirty most blocks. `ri_diskio_byteswritten` is the macOS
charge to the test process during the turn, not physical NAND traffic or SSD wear.
Seeding was excluded; the persisted final text and operation were read back.

### Streamed Markdown in a long, tool-heavy chat

On the same M1 on AC, two optimized builds ran the same notification fixture in
before/after/after/before order (`d39798c` vs `b4382bf`). Each fresh 1000 × 760 pt
window contained 2,000 messages and 500 completed tool pairs. An in-memory server
sent 40 formatted tail updates at 200 ms intervals while following, then 40 while
reading history. The production `/v1/changes` reader, `/sync` decoding, `ChatStore`,
SwiftUI observation and native transcript all ran. This is **not** the older
renderer-only benchmark below. Ranges span two trials per build; 100% CPU = one core.

| View during 40 updates | App CPU before → after | Task energy before → after | Retired instructions before → after |
|---|---:|---:|---:|
| Following the reply | 20.3–20.6% → 15.3–15.7% | 0.906–0.920 → 0.533–0.548 J | 6.86–6.88 → 4.41–4.42 billion |
| Reading earlier messages | 14.3–14.5% → 8.0–8.2% | 0.555–0.568 → 0.240–0.255 J | 4.85–4.87 → 2.46 billion |

A second alternating-order comparison after integrating concurrent UI changes
(`6d3f204` vs `3a7b1d0`) again used **36% fewer instructions following, 50% fewer
reading history**. Following averaged 8.84% → 6.06% CPU and 2.03 → 1.36 J; reading
history averaged 7.47% → 2.93% and 1.18 → 0.71 J. Absolute CPU and task energy
varied substantially between measurement windows despite almost identical work
counts. In the 32-message visible control, instructions fell only 3.5%, and CPU
did **not** improve consistently. The clear win is avoiding work on long histories.

Each phase delivered all 40 suffixes. The visible bottom gap and offscreen reading
drift were both 0 pt; returning to the bottom displayed the final text. A 32-row
control checks the visible phase only: its tail can remain mounted in overscan.
Task energy excludes the helper, display, WindowServer and remote provider; these
numbers are not a battery-life estimate.

The native store reuses rows only for a verified change to the terminal assistant
text against the exact previously rendered version. Other changes, including tool
state, queue changes and image hydration, still get a full projection. The view
also avoids copying history payloads into a second row array and reuses TextKit
layout when the measured width matches. In the separate no-view full-vs-reuse
comparison, the 2,000-row tool fixture's native projection averaged **3.54–3.56 →
0.22–0.23 ms/update**; p95 including suffix merge and grouping was **4.85–4.87 →
1.33–1.37 ms**. Neither figure is a frame time. Visible Markdown still costs CPU.

To reproduce, use `BENCH_MODE=notified BENCH_COUNTS="32 2000" ./scripts/benchmark-transcript.sh`
from `macOS/`. The `projection` mode and Rust `turn_cost` commands are listed below.

## Energy and latency baseline: macOS client and Rust helper

The following measurements and implementation notes describe the earlier,
pre-optimization build, not the current checkpoint writer or native streaming path.

Measured on an 8-core Apple M1, 16 GiB, macOS 27.3 (26C5035r), on AC power.
Production sources `651ff5f`; optimized Swift 6.4.2 and Rust 1.100.1 builds.
The installed app observation below is identified separately. These are local
measurements, not budgets, estimates of cloud compute, or battery-life predictions.

### Native transcript

Two fresh processes per history size, ordered short/long/long/short. Production
virtual transcript, 1000 × 760 pt viewport, alternating user text and assistant
Markdown with fenced code. Tables show the range of the two trials, not a
confidence interval. CPU 100% is one core. Power is average **task** mW during
that phase; energy in joules is often better for comparing a fixed amount of work.

| Workload | 32 messages: CPU / task mW | 2,000 messages: CPU / task mW |
|---|---:|---:|
| Nearby scroll, 120 × 60 pt | 23–24% / 192–215 | 23% / 209–223 |
| Distant history sweep, 240 positions | 27% / 271–302 | 94% / 2,415–2,435 |
| Resize through 60 widths | 31–33% / 442–506 | 32–33% / 467–489 |
| Follow 80 tail updates, 200 ms requested spacing | 14.8% / 61–62 | 17.7–18.4% / 99–103 |
| Read earlier history during 40 tail updates | 1.7–1.9% / 1.0–1.1 | 7.0–7.4% / 21–24 |

- Nearby scrolling was insensitive to history size in this fixture. Distant scrolling
  was not: **1.36–1.45 J in 4.8–5.0 s vs 14.80–14.81 J in 6.1 s**. The normalized sweep
  crosses far more distinct cold rows in a long history; this is not a same-distance
  gesture or an FPS measurement. A separate 3 s stack sample during the long sweep
  showed `TranscriptScrollView.refresh`, SwiftUI row fitting/layout, Markdown
  construction and TextKit layout. The sampled trial is excluded from all numbers.
- Visible streaming cost **13 mJ/update** for 32 messages and **21–22 mJ/update**
  for 2,000, including the scheduled gaps and settling. The offscreen-tail phase
  used shorter appended strings, so it is not a pure visibility A/B. Bottom gap
  and reading offset drift were both 0 pt in all four virtual trials.
- Process physical footprint at mount was 51–54 MiB; after traversing history it
  was 96 MiB (short) and 113–116 MiB (long). Lifetime peak RSS was 108 vs 131–133
  MiB by trial end. Footprint and RSS are different counters; neither is a leak test.
- The isolated working indicator was visibly animating (15 active animations,
  changed presentation opacity, zero new starts). All four settled ~10 s animated
  phases across two processes used **<0.01% app CPU**. The first hidden-to-animated
  transition, including 2 s settling, cost 38–73 ms CPU and raised end footprint
  by about 12 MiB. This is **not** an estimate of GPU/WindowServer power or other
  native spinners.

**Before layout:** a separate warmed, no-view benchmark changes just one terminal
message, 80 times per case. It measures the typed suffix merge, image-reference and
message projection, and collapsed tool-run grouping, not transport, JSON decoding or
frame presentation. Median wall ms/update, two trials:

| History | Text only | One completed `read_file` plan/result pair per four messages |
|---|---:|---:|
| 32 messages | 0.024–0.025 | 0.074–0.075 |
| 400 messages | 0.254–0.258 | 0.853–0.858 |
| 2,000 messages | 1.23 | 4.11–4.32 (p95 4.29–4.43) |

At 2,000 messages with tools, mean merge time was 0.09–0.10 ms, native message
projection 2.85–2.95 ms, and grouping 1.06–1.10 ms. Unchanged pages took the
no-projection path. A small wire response does **not** imply a small main-thread
update: `ChatStore.apply` rebuilds rows via `AgentSnapshot.transcript`, and
`TranscriptItem.project` groups them again for display.

### Local transport, storage and sleep

- **Reads:** a fresh release helper and production Swift HTTP reader, one disposable
  conversation, 512 ASCII bytes/message. Cold means a new reader/proof cache, not
  flushed OS disk caches. With 32 messages, backfill took 1 request, 20,062 response
  bytes and 10–11 ms; with 2,000, **63 sequential requests, 1,254,638 bytes and
  43–95 ms** before the full native snapshot was available. These are loopback
  times, not first-paint or remote RTT. Fifty forced warm reads of the 2,000-message
  fixture returned only 73,550 bytes **total** (about 1.47 kB/read).
- **Idle:** one loaded 2,000-message reader stayed subscribed over a heartbeat:
  **0 `/sync` reads in 23.1 s**; client/helper used 0.98/0.42 ms CPU respectively.
  Injecting only the legacy `/changes` 404 gave 10 reads in 22.7 s (17.36/2.43 ms
  CPU). Each reader then observed a deliberate title change. Counts are successful
  request/response reads, not bytes or wakes from the long-lived notification socket.
  The full app also has a catalog observer and native channel; this is not a claim
  that the entire idle app makes zero requests or consumes zero power.
- **Writes during a turn:** the real conversation runner and `JsonConversationStore`,
  one fake provider response (4 KiB in 64 identical-size text chunks), no tools or
  title inference. On 2,000 messages the burst committed **6 records / 7.22 MB**;
  at 50 ms/chunk it committed **9 / 10.83 MB in 3.58 s**. On 32 messages the same
  cases committed 0.128 and 0.196 MB. Measured from the committed file at each save,
  excluding seeding and diagnostic logs; verified the reloaded final text and operation.
  These are logical record bytes, **not SSD wear or measured drive energy**.
  `Conversation::respond` checkpoints the first text delta and then roughly once
  per second of continuing deltas, in addition to the operation-boundary checkpoints.
- **Metadata:** eight sequential title changes on the long fixture returned 9.61 MB
  of HTTP response bodies and charged 9.63 MB of disk writes to the helper; on the
  short fixture both totals were about 0.16 MB. `PUT /title` returns a full snapshot;
  the macOS catalog client decodes then discards it. These are explicit mutations,
  not periodic idle work. Never skip durability barriers to improve this number.
- **Installed app, different workload:** a counters-only observation of Exec 0.1.22
  (25) and its child during an active investigation, three consecutive 10 s intervals:
  app **4.15% CPU, 25.4 mW**, ~140 MiB footprint; helper **0.17%, 0.65 mW**, ~32 MiB.
  App power ranged from 3.7 to 57.8 mW by interval. This was not a controlled idle
  baseline; other sessions, window state, and child commands were not held constant.
- **Sleep:** `pmset -g assertions` showed two `PreventUserIdleSystemSleep` assertions
  owned by that app. `SessionSleepPrevention` intentionally takes an independent
  assertion per busy resident session, including waits/awaiting approval; no display
  sleep assertion is requested there. Preventing an otherwise sleeping Mac from
  sleeping can matter more than the process CPU counters suggest. No unattended
  battery-discharge or forced-sleep experiment was performed.

### Reproduce and interpret

```sh
# In macOS/. Numeric PIDs from Activity Monitor; verify exec-agent's PPID is the app.
./scripts/profile-process-cost.sh 10 3 APP_PID HELPER_PID
# Fresh visible native windows; no focus/keyboard input needed.
BENCH_MODE=virtual BENCH_COUNTS="32 2000" BENCH_STREAM_MS=200 ./scripts/benchmark-transcript.sh
BENCH_MODE=projection BENCH_COUNTS="32 400 2000" ./scripts/benchmark-transcript.sh
./scripts/profile-indicator.sh
# Starts only its own helper (private temporary profile, random loopback port,
# ephemeral token, no workspace tools/ambient provider credentials). Never attaches to Exec.
./scripts/benchmark-helper.sh 32
.build/helper-cost 2000 --idle
# In backend/. Opt-in; creates and syncs temporary files, then removes them.
CARGO_PROFILE_RELEASE_STRIP=none cargo test --locked --release --test turn_cost -- --ignored --nocapture
```

`ProcessCost.swift` differences `proc_pid_rusage` counters at phase boundaries:
`ri_energy_nj` (OS-attributed task energy), user/system **Mach ticks** converted
with `mach_timebase_info`, interrupt/package-idle wakeups, disk bytes written and
end physical footprint. It checks process identity across samples. On this M1,
a busy control reported 0.63453 CPU seconds vs 0.634527 from `getrusage`.
Missing energy is `NA`; zero or short-interval deltas may be below accounting
resolution. Don't add Activity Monitor's unitless Energy Impact to watts. No
sudo, sampling thread inside the live app, screen capture, profile inspection,
model call or upload is needed. The measured processes do not include external
tools, WebKit services, WindowServer, display, Wi-Fi, or remote inference.

**Priorities:** (1) For unattended drain, measure assertion-held minutes on battery,
not just CPU; changing wait/sleep behavior would be a product decision. (2) For
interactive work, target cold row mounting/fitting on jumps and reuse of the
unchanged native prefix on streamed updates. Verify anchors, tool pairing and
selection, not just timing. (3) For long-running tool sessions, investigate compact
metadata acknowledgements and incremental durable storage, preserving input/intent
and terminal-state recovery guarantees. Healthy idle polling and steady-state
indicator *app CPU* are poor first targets on this evidence.

For **whole-machine** evidence, run from Terminal outside an active Exec turn.
On the same unplugged Mac hold brightness, display/refresh rate, Low Power Mode,
other apps and window visibility fixed. Alternate equal-length idle and target
phases, then repeat in reverse order. Record assertion state and compare both
processes alongside a system baseline. If using Instruments Energy Log or a
locally authorized `powermetrics -s cpu_power,gpu_power,battery -i 1000 -n 120`
(where the samplers are supported), SoC power is shared and the battery gauge is
coarse; no subtraction can attribute every joule to one app. Use longer intervals
for discharge. No administrator access or personal transcript is needed to share
workload labels and aggregate readings. iOS/tunnel, rich WebKit/image workloads,
real provider latency, compositor frame rate and battery life remain unmeasured.

## Composer scene checks

```sh
./scripts/probe-composer-scene.sh --screen=0 --speed=slow --sidebar=hidden --forks=3
.build/composer-scene-probe --screen=1 --speed=fast --sidebar=visible --forks=3
.build/composer-scene-probe --screen=0 --move-to=1 --speed=slow --forks=3
```

This opens a real SwiftUI `Window` scene with production chat views and commands,
synthetic completed transcripts, a fake transport and isolated preferences. It does
not use accounts, Keychain, live inference or screen capture. It activates test UI;
avoid typing/clicking during the run. Use only attached display indices. Each command
is a separate case, not an automatic retry; the default smoke runs in `test.sh`.

Successive forks check caret/editability, posted keyboard input, click recovery,
selection/replacement/deletion, and sidebar/focus requests. The probe never forces
post-fork focus or activation. It validates event delivery separately: a posted key's
window number alone does not guarantee routing when another window is key.

The scene is essential. The original fork defect passes an `NSHostingView`/`NSWindow`
fixture but fails here: observation's `willSet` synchronously flushes pending SwiftUI
work before `navigating` becomes false. The incoming editor can therefore mount
noneditable and miss the enabling update. Navigation completion now publishes
focus/window presentation only after clearing navigation state. Retain this scene
regression rather than replacing it with direct `insertText` or forced responder tests.
Physical input gestures and live backend timing still require manual verification.

## Visual alternatives

Run `./scripts/preview-indicators.sh` to open ten numbered animation experiments,
each at actual size and 3× magnification. Closing the window exits the preview.
It has no account access and does not modify the app's selected design. It uses a
separate SwiftUI Canvas renderer for experimentation, not the production AppKit
renderer; do not use this ten-animation window for performance comparisons.

From `macOS/`, run `./scripts/preview-letter-wave.sh` for the standalone native
tool-label gallery. Compare ten animated styles with the current Letter Wave
reference, using the same sample tool and 40-point footer. Click a style to
show the production reasoning dots after one cycle; click again to return.
No tool calls are executed and the live transcript is unchanged.

## Sidebar animation checks

```sh
./scripts/probe-sidebar.sh --check --verify-detectors --output .build/sidebar-motion.json
.build/sidebar-animation-probe --check --reduce-motion --output .build/sidebar-reduced.json
.build/sidebar-animation-probe --check --dark --narrow --output .build/sidebar-dark-narrow.json
```

The normal `./scripts/test.sh` run includes motion and Reduce Motion workloads plus
`--empty-lifecycle --parent-echo --hidden-updates --cycle-sidebar`:

- `--empty-lifecycle` deletes the last row, creates the first and second conversations,
  reorders the pair, and deletes the selected conversation through production APIs.
- `--parent-echo` updates metadata 40 ms into parent insertion/removal.
- `--hidden-updates` changes parent order/count and children while collapsed, then
  checks the revealed catalog before the measured phases.
- `--cycle-sidebar` collapses/reveals the native sidebar before each measured phase.
  `--reveal-sidebar` additionally starts with the sidebar closed.

Reports record these options and the hidden-catalog reveal endpoint. These visibility
checks do not assert row fades while collapsed or sample the sidebar's own slide animation.
`--verify-detectors` checks a deliberately snapped copy of the sampled report: correct
endpoints and native animation keys must not pass without intermediate movement and fading.
Additional controls reject an isolated opacity jump despite several intermediate values,
sampling gaps and ambiguous markers. These are regression checks on sampled geometry,
not proof of GPU frame cadence or physical drag smoothness.

Opens an isolated window containing the production sidebar, split view and chat detail,
including composer focus restoration. A fake transport and temporary preferences supply
synthetic sessions; no service, Keychain, real profile or model is accessed. Keep the
window visible while sampling. `--simple-detail` removes the chat detail for comparison.

The build script adds transparent, noninteractive geometry markers to a generated copy
of `SessionSidebar` under `.build/`. Production source is not instrumented. It also injects
an explicit Reduce Motion policy into that copy; it never changes system preferences.

The probe samples presentation-layer positions, sizes and inherited opacity roughly every
10 ms through parent/child insertion, removal and reordering, persistence echoes and rollback,
rapid child removal/reinsertion, metadata-only updates and offscreen row recycling. `--check`
requires intermediate motion/fades, correct final row counts and visible content, stable table
identity, no native selection, and preserved composer focus during child updates. It flags
abrupt sampled motion even when final geometry is correct. Reduce Motion requires no
intermediate motion. Reports contain synthetic geometry only; no screenshots are captured.
The script fails if instrumentation hooks drift, measures the allocated group height (not
just its natural content), and records source hashes beside the binary.

Only layers attached to the hosting view's layer tree contribute window geometry.
AppKit can leave fitting-size/recycled views in the native view tree with detached
layers: converting those to global coordinates produces spurious row-local jumps
and duplicate identities. Reports retain excluded keys as `detachedMarkers`; the
attachment control checks both exclusion and detection of genuinely attached duplicates.
This corrects measurement artifacts, not production row animation behavior.

For repeated insert/remove bursts, use `--stress-cycles 10 --stress-parents 100`
with optional `--stress-kind children|parents|mixed`, `--stress-batch 3`,
`--stress-interval-ms 80`, `--stress-noise`, or `--stress-reuse-ids`.
`PROBE_OPTIMIZE=1 ./scripts/probe-sidebar.sh ...` builds an optimized probe.
Stress reports retain mutation timestamps and flag undersampled or ambiguous fades;
presentation-layer opacity does not prove visible text fading or GPU frame cadence.

### Unresolved native row interruptions

Ordinary create/delete/reorder checks do not establish animation continuity when
another update interrupts an entering row. Production rendering is unchanged; the
following cases still fail `--check` on macOS 27.3 (26C5035r):

```sh
# Minimal fixed-height List: remove a parent before its insertion completes.
.build/sidebar-animation-probe --check --in-place --simple-detail --native-list-control \
  --stress-cycles 3 --stress-parents 5 --stress-kind parents --stress-batch 1 \
  --stress-interval-ms 40 --trace-owners --output .build/sidebar-reversal.json
# Production readers: deliver an auto-title while the new session row is entering.
.build/sidebar-animation-probe --check --in-place --simple-detail --trace-owners \
  --fresh-title --fresh-title-events --output .build/sidebar-fresh-title.json
```

Native view/layer identity and animation endpoint traces isolate two mechanisms:

- **Insertion/removal reversal:** the same row moves to a different native animation
  clip. Removal starts from opacity 1 and full row height instead of the current
  insertion presentation. The fixed-height List control reproduces this without
  composer, transcript, child transitions or the production family-height modifier.
- **Entering-row height changes:** a wrapping title or width change moves the same
  row out of its insertion clip early, losing the remaining fade/movement. A minimal
  natural-height List reproduces this too. Fresh-session titles delivered through
  both polling and change notifications reproduce it; activity-only refreshes and
  changing a different retained row's title did not in the controlled cases.

The reversal also reproduces on the physical 2× display; mixed display scale is not
a necessary cause. Programmatic cross-display movement and catalog reordering passed
sampled geometry checks; this does not validate physical dragging or live resizing.
Reinserting an ID during removal can produce two attached row instances: those samples
remain ambiguous, not evidence of smooth motion. Native hidden-catalog tests can also
emit an unresolved AppKit reentrant-table-delegate warning.

Animating title metadata or changing easing did not repair the interruptions.
Reserving two title lines avoids the height-change trigger but increases single-line
row height and does not fix reversal; no such presentation tradeoff is applied.
A production repair remains open. Do not hide these failures by weakening detectors,
delaying catalog changes, or patching private AppKit classes.

Useful isolation options:

- `--in-place`: order the synthetic window without activation; not a focus test.
- `--screen 0` / `--screen 1`: select an attached physical display. Startup prints
  screen frames/scales; per-hop scale is not recorded in animation samples.
- `--trace-owners`: include process-local row/view/layer identities and animation
  keys/endpoints. The checker rejects loss of an unfinished insertion owner even
  across a detached sample; it does not prove composited pixel continuity there.
- `--native-list-control`: fixed-height List control; add `--native-natural-height`
  for wrapping rows or `--native-animated-metadata` for animated metadata updates.
- `--stress-retarget metadata|title|title-inserted|title-retained|resize|screen|reorder`:
  apply an independent update 40 ms after each mutation. Use a 500 ms stress interval
  to separate it from rapid reversal. `title-inserted` targets the entering parent;
  `title-retained` targets a different row. Resize uses the native split divider.
- `--fresh-title`: create/delete three conversations through production navigation
  with a temporary workspace. Schedule a synthetic auto-title 40 ms after first row
  observation, then let normal readers deliver it. Add `--fresh-title-events` for
  the in-memory change-notification stream rather than legacy polling. Reports keep
  response evidence and title observation times; no inference occurs. This models
  timing overlap, not the real service's frequency or latency.

Keep raw reports under `.build/`, not source control. Owner tracing increases sampling
work, so inspect sample gaps as well as detector results. Actual native dragging,
updates during dragging, GPU cadence and composited pixel behavior remain manual checks.

### Polling and transcript contention

The default phases use empty transcripts and explicit catalog refreshes. They do not
establish reliability while loading or streaming conversations. Use the polling workload
for the **legacy fallback** two-second catalog loop, 200 ms active transcript readers, 32-message
backfill, streaming suffix updates, and title wrapping during child insertion/removal:

```sh
PROBE_OPTIMIZE=1 ./scripts/probe-sidebar.sh --polling-cycles 5 \
  --polling-messages 1000 --polling-append --check --output .build/sidebar-polling.json
.build/sidebar-animation-probe --polling-cycles 4 --polling-messages 1000 \
  --polling-append --polling-navigate --check --output .build/sidebar-navigation.json
```

`--polling-append` adds messages while children change, rather than only editing the tail.
`--polling-navigate` switches between two conversations (cold first, then resident).
Compare with `--simple-detail` to isolate transcript rendering from data synchronization,
and `--reduce-motion` for immediate-layout behavior. Polling replaces the default phases
and cannot be combined with stress mode. All data remains synthetic; unexpected transport
routes fail closed. Reports include actual catalog/sync response evidence, not just intended
fixture mutations. Initial creation uses an isolated workspace, never a native picker.

A gap of 60 ms or more during a fade makes continuity **inconclusive** and fails `--check`,
even if some intermediate opacity values were seen. Presentation samples can lag during a
main-thread stall and catch up on the next tick; that adjacent jump is not proof of a visible
snap. Multiple children jumping together are correlated evidence, not independent failures.
Do not treat sampling failures, ambiguous duplicate markers, or missed workload overlaps as
passes. Stack sampling adds overhead: use a separate profiling run, not its animation verdict.

Known remaining limits: very long cold/resident transcript remounts and rapid 100-parent
navigation/reversal stress can still exceed this sampling budget. Native view attachment,
SwiftUI fitting-size layout, and TextKit measurement remain main-thread work. The loaded
append-only case is improved by preserving historical estimates; that is not proof that
navigation or arbitrary live workloads are hitch-free. Also, a child created and deleted
between catalog polls has no observed insertion state to animate. Pixel-level animation,
physical interactions, and actual service timing still need interactive validation.

### Implementation choices

The sidebar keeps SwiftUI `List`, which is already backed by a native table here. Stable
family IDs, native dragging, library-owned grey selection, and composer first-responder
ownership are preserved. Height corrections at the same width retarget the animation;
initial measurement and width changes stay immediate. Catalog grouping uses one ordered
snapshot, and transcript insertion reuses retained height estimates instead of scanning
all unmeasured Markdown again.

A grouped `NSTableView` remains a possible fallback, not an automatic simplification.
The earlier experiment (`a49b2de`, reverted by `d5443b1`) required custom layout and event
routing and was rolled back to restore layout/dragging. A replacement must independently
verify grey selection while composing, family dragging, child activation, menus,
accessibility, shortcuts and Reduce Motion. `NSOutlineView` gives native child rows but
requires extra work to preserve today's family footer/background and root-only dragging.
Do not replace the container solely to make an isolated probe pass.

Relevant Apple guidance: [transaction/animation mechanics](https://developer.apple.com/videos/play/wwdc2023/10156/),
[SwiftUI update and list performance](https://developer.apple.com/videos/play/wwdc2023/10160/),
and [AppKit/SwiftUI sizing](https://developer.apple.com/videos/play/wwdc2022/10074/).
These explain mechanisms and measurement priorities, not a diagnosis of this particular app.

The lifecycle probe checks navigation, native editor ownership, and automatic child
cleanup using the same isolated transport as the regression tests:

```sh
./scripts/probe-sidebar-lifecycle.sh --catalog-first
.build/lifecycle-probe/run --completed
```

The probe invokes navigation APIs on production views; physical mouse/keyboard
interaction remains a manual check. `--catalog-first` observes catalog removal before
the child's next read fails; the default observes read failure first. `--completed`
starts with a settled child instead of a running child. `--checks` runs the focused
lifecycle regressions.
Each invocation is a distinct case; failed runs are never automatically retried.

Analyze an existing report with:

```sh
.build/sidebar-animation-probe --analyze-report .build/sidebar-motion.json --check
```

These checks do **not** synthesize a physical drag, measure frame rate/GPU costs, or prove
behavior on another macOS version. Manually check native dragging (including groups with
children), selection, context menus and resizing before release. The normal regression suite
separately checks stable row identity, final sizing and synchronous reorder persistence.

## Indicator comparison

```sh
./scripts/profile-indicator.sh
```

Builds an optimized, isolated SwiftUI host around the production indicator. The small
window floats above other windows to keep samples visible. It measures hidden,
animated, frozen, and animated-again phases, 10 seconds each after 2 seconds of settling.
Output includes whole-process CPU, active layer animations, and animation starts during
measurement. Expect 15 active animations while visible and animated, zero when frozen.
CPU 100% means one core. The frozen view uses production Reduce Motion rendering without
changing OS settings. If macOS Reduce Motion is enabled, animated phases also remain
static; check the active-animation count and visibility before interpreting results.

This is not a full Exec session: it excludes transcript layout, tools, streaming,
providers, and WindowServer/GPU work. Startup and instrumentation overhead can affect
results. Compare repeated phases rather than attributing every change to the animation.
Core Animation replaces the old timer/draw probes: there is no per-frame application
callback. The app precomputes and caches opacity curves at 30 samples/second over their
shared ~419-second period, preserving the independent-neuron pattern without a loop seam.
This trades some startup/memory work for reduced steady-state app CPU; the compositor
still does work. System-wide energy/GPU costs are not established by this benchmark.

## Whole-session CPU and memory

Find the running app PID in Activity Monitor, or with `pgrep -x Exec`, then:

```sh
./scripts/profile-session.sh PID 30
./scripts/profile-session.sh PID 30 --sample
```

The second form additionally captures a 10-second native stack sample (or the shorter
requested duration). It adds overhead; first measure without sampling. Reports go to
a private temporary directory printed by the script, not the repository. The first
`top` sample lacks an interval baseline and should be ignored. CPU, memory, thread
count and accumulated CPU time cover the target process only, not tools/child processes,
WindowServer, or the GPU. `top` also includes system-wide summary statistics.

For meaningful comparisons, measure the same app build and window arrangement during:
idle; a tool waiting on `sleep`; response streaming; and transcript scrolling. Avoid
comparing a cold launch with a warmed-up session. These reports are process-wide, not
attributed to a particular chat when multiple sessions are running. No automatic
inference, tool execution, or retry is performed by the profiling scripts.

## Instruments probes

The app has opt-in **Indicator animations started** and **Indicator animations stopped**
events in the `Exec` Points of Interest log. They record layer counts only—no user content.
They are disabled unless the process starts with `EXEC_PROFILE_INDICATOR=1`.

For a profiling run, quit Exec normally first, then launch the built executable:

```sh
EXEC_PROFILE_INDICATOR=1 ./dist/Exec.app/Contents/MacOS/Exec
```

Attach Instruments Time Profiler and Points of Interest to that process. The normal
app may perform its usual startup/account operations; unlike the standalone benchmark,
this is not an isolated test. Do not launch a second instance against the same stores.
Turning probes on requires a new process; merely rebuilding does not affect a running app.
Stack samples can include local paths, process metadata, and symbols. Review them before
sharing. No report is uploaded automatically.

## Transcript container benchmark

```sh
./scripts/benchmark-transcript.sh
BENCH_COUNTS="100 400" ./scripts/benchmark-transcript.sh
```

Compiles the production message renderer with a test-only lazy-container alternative.
Each mode/trial runs in a fresh process. Measures nearby scrolling, history jumps,
resizing and bottom/offscreen streaming with synthetic messages. It does not read
profiles or call providers. Raw measurements are printed, not committed.

The lazy alternative is an experiment, not a production renderer. Results do not
establish real gesture smoothness, GPU/energy use, selection correctness, or behavior
with large tool cards/images. Compare repeated trials on the same machine and build;
do not treat historical measurements as current performance guarantees.

## Transcript streaming motion probe

```sh
./scripts/probe-transcript-streaming.sh .build/transcript-streaming-results
.build/transcript-streaming-probe --reduce-motion .build/transcript-streaming-reduced
```

Opens one isolated native transcript at a time with synthetic long Markdown/text,
never a profile, provider, Keychain or account. Runs light/dark × 430/900pt ×
fast/slow/bursty cases. The script injects only a test-local Reduce Motion policy
into a generated transcript copy; it does not change system preferences.

Reports include actual presentation-layer offsets and converted native positions,
logical scroll positions, current-offset overlap checks, same-frame coalescing,
upward direction/settling, bounded offset, overscan geometry, completed-tool disclosure opacity,
passive/rejected hit-test stability, pre-delivery press/drag/context-menu rebasing,
manual pause/resume (including the 2pt opt-out),
resize/insets, Reduce Motion changes, history geometry and remount/navigation.
Interaction checks compare actual displayed link glyphs with the native character
and hit view at the same window point, including the old incorrect character,
unpainted pending growth, selection notifications and a displayed native button.
They also verify the next committed presentation anchor, reader opt-out and safe
range clamping. Only this diagnostic interaction phase freezes a sampled layer's
clock; overlap, settling and status-only completion run on the normal clock.
Completion checks retain the original animation start/from/duration/deadline with
a nonzero presentation offset, while final Markdown corrections settle immediately.
Synthetic events pass through the app's local monitors and stop at the probe window
before opening links/menus; no system events are posted. `--smoke` runs the first
matrix case for targeted diagnosis.
A separate first-paint phase compares **every alpha pixel** in streamed TextKit
output against an ordinary native text-view/layout-manager reference, including
partial final text and an unfinished code fence. PNGs are offscreen TextKit renders,
not desktop/window screenshots. Bitmap work is separate from motion sampling so
rasterization does not consume the animation being measured. JSON/PNG outputs and
build products remain under `.build/`; no reports are committed.

Following still pins synchronously. Only actual incoming growth receives a single
180ms ease-out document-layer translation, incorporating the current presentation
offset. Arrivals before paint coalesce. The compensation is capped at 72pt; larger
bursts snap the excess, and sustained arrivals can retain a bounded visual offset.
There is no text fade, reveal queue or Markdown cross-dissolve. Passive hit testing
has no motion side effects. Reader presses/drags/menu gestures inside the transcript
rebase the displayed compensation into native scrolling before target delivery,
then opt out of following and retain a reading anchor. The presentation viewport,
not queued compensation/model geometry, is used even before paint. Native selection
notifications and keyboard/wheel/scroller input use the same rebase. The new origin
is clamped to the valid scroll range; preservation is necessarily limited at a
boundary or when content itself reflows. Reduce Motion and detach still cancel
immediately. Geometry-preserving status-only completion finishes existing motion
without restarting; changed Markdown structure/styles and layout corrections settle.
Completed tool disclosures paint immediately; the separate 200ms send anchor is unchanged.

The fixture is deterministic; compositor sampling cadence is not. These checks do
not establish physical gesture feel, live provider pacing, GPU frame rate or final
composited pixel/clipping correctness. Overscan geometry and full TextKit pixels
are checked separately; manual inspection of the final composited viewport,
physical selection/link/menu gestures, VoiceOver actions and arbitrary bursty
streams remains necessary. Programmatic selection exercises the shared native
notification path, not end-to-end assistive-technology interaction.
