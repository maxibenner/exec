<p align="center">
  <img src="docs/assets/icon.png" alt="Exec app icon" width="80" height="80">
</p>

# Exec

A minimal, cross-platform backend (agent runner and manager), and a swift frontend for macOS and iOS. The current macOS frontend comes bundled with a managed backend process.

Current supported providers are OpenAI via subscriptions and DeepSeek via API key.

## Philosophy

Exec is meant to be a lean, day-to-day, independent, cross-platform agent harness. Run it on your personal computer, or on a server as an always-on assistant.
The frontend is purposefully kept minimal to slot comfortable into existing workflows. For example, Exec does not contain a voice dictation mode, but it can easily be used with tools like [Handy](https://handy.computer). It also does not include a native file viewer, but it does include / commands to open the current workspace in either the Finder or Terminal to easily check e.g. `git status` there.

![Exec in dark mode comparing Robert Zünd’s oak forest paintings, with the Landscape Studies folder in the sidebar and a color palette in the chat](docs/assets/exec-oak-forest-a1f45975.png)

## Get started

[Download for MacOS](https://github.com/maxibenner/exec/releases/latest/download/Exec-macOS-arm64.dmg)

or build from source. Use Xcode 26 or later and Rust/Cargo 1.93 or later.

```sh
cd macOS
./scripts/build-app.sh
```

On macOS, attach a WAV, MP3 or M4A as usual: Exec [sends the clip as audio](docs/api.md#native-audio-input) when the selected model advertises support and otherwise treats it as an ordinary file.

## Remote access

The optional [relay](relay/README.md) and [minimal iOS client](iOS/README.md) let a paired phone control the same headless agent while the Mac app remains open. Configure **Settings → Remote Access** and scan the QR-code. The relay has a Dockerfile for deployment behind your own TLS reverse proxy.

## Deploy to a server

Exec uses a headless rust backend that [can be run in a docker container](backend/README.md). Once running, you can connect to it e.g. through the iOS client.

In Finder, right-click a file and choose **Services → Ask Exec** (**Ask Exec Dev** in the development build). Exec opens a compact, untitled Quick Session with the containing folder as its workspace and the filename in an editable draft. The window expands after you send a message and stays out of the sidebar. Click **Continue in Exec** at any time to save the Quick Session in your history and open it in the main window. Running replies continue, and unsent text and attachments stay in the composer. If the main window is open, **⌘Q** closes only the focused Quick Session. Closing without continuing discards the chat, not edits to workspace files. Quick Sessions use temporary checkpoints on disk; see [cleanup behavior](docs/api.md#settings-and-instructions). You can also select multiple files from the same folder or one folder to use as the workspace. The service doesn't copy files or send a message. Workspace tools can access the whole folder, not just the selected files.

## Keyboard controls

Click **+** in the Mac sidebar to choose **Choose workspace** or **Without workspace**. Both options support private session files.

To organize sessions on Mac, right-click a session and choose **Create Folder with Session…**, or use **Sessions → Create Folder…**. Drag a session onto a folder to put it first, or drag between sessions in the same folder to reorder them. **Remove Folder and Keep Sessions** returns the sessions to the top level. Numbered shortcuts follow standalone sessions in sidebar order.

| Action                          | Shortcut            |
| ------------------------------- | ------------------- |
| Choose workspace                | ⌘T                  |
| New session without workspace   | ⌘⇧T                 |
| Create folder                   | ⌘⇧N                 |
| Switch standalone sessions      | ⌘1 - ⌘9             |
| Detach conversation             | ⌘D                  |
| Move detached conversation back | ⌘W                  |
| Delete conversation             | ⌘⇧Delete            |
| Previous sent message           | ⌘↑                  |
| Next sent message               | ⌘↓                  |
| Interrupt turn                  | Esc              |

Slash commands: `/model`, `/reasoning`, `/auto-approve`, `/compact`, `/fork`, `/clear`, `/finder`, `/terminal`.

## Development

Open `macOS/Package.swift` in Xcode, or run from `macOS/`:

```sh
./scripts/test.sh
./scripts/build-app.sh
```