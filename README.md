<p align="center">
  <img src="docs/assets/icon.png" alt="Exec app icon" width="80" height="80">
</p>

# Exec

A minimal, cross-platform backend (agent runner and manager), and a swift frontend for macOS and iOS. The current macOS frontend comes bundled with a managed backend process.

Current supported providers are OpenAI via subscriptions and DeepSeek via API key.

## Philosophy

Exec is meant to be a lean, day-to-day, independent, cross-platform agent harness. Run it on your personal computer, or on a server as an always-on assistant.
The frontend is purposefully kept minimal to slot comfortable into existing workflows. For example, Exec does not contain a voice dictation mode, but it can easily be used with tools like [Handy](https://handy.computer). It also does not include a native file viewer, but it does include / commands to open the current workspace in either the Finder or Terminal to easily check e.g. `git status` there.

![Exec in dark mode comparing Robert Zünd’s oak forest paintings, with the Landscape Studies folder in the sidebar and a color palette in the chat](docs/assets/exec-oak-forest-6aeb983f.png)

## Get started

[Download for MacOS](https://github.com/maxibenner/exec/releases/latest/download/Exec-macOS-arm64.dmg)

or build from source. Use Xcode 26 or later and Rust/Cargo 1.93 or later.

```sh
cd macOS
./scripts/build-app.sh
```

On macOS, attach a WAV, MP3 or M4A as usual: Exec [sends the clip as audio](docs/api.md#native-audio-input) when the selected model advertises support and otherwise treats it as an ordinary file.

Each conversation has a [session directory](docs/api.md#session-files-and-live-sites). Drop files there or build a site in a dedicated subfolder. Open its `index.html` inline to use relative assets, JavaScript and normal browser requests. The page is live: reloading reads current files. Scripts can read the published folder and send data over the network. Fork copies session files; deleting a session leaves its workspace alone.

## Remote access

The optional [relay](relay/README.md) and [minimal iOS client](iOS/README.md) let a paired phone control the same headless agent while the Mac app remains open. Configure **Settings → Remote Access** and scan the QR-code. The relay has a Dockerfile for deployment behind your own TLS reverse proxy.

## Deploy to a server

Exec uses a headless rust backend that [can be run in a docker container](backend/README.md). Once running, you can connect to it e.g. through the iOS client.

## Permissions

Use the sliders in chat to set **Off**, **Ask**, or **Allow** for each capability. Settings → Permissions changes the defaults for new sessions. With **Ask**, choose **Allow once**, **Allow for session**, or **Always deny**. The last two change only the current session.

The default configuration allows reading files and browsing the web. It asks before edits, live previews, image generation, and screen recording. Terminal starts off. Screen annotations never grant access to screen contents. See [permission details](docs/api.md#per-session-tool-selection).

## Keyboard controls

| Action                          | Shortcut            |
| ------------------------------- | ------------------- |
| New session with workspace      | ⌘T                  |
| Change current workspace        | `/workspace`        |
| New session without workspace   | ⌘⇧T                 |
| Create folder                   | ⌘⇧N                 |
| Switch standalone sessions      | ⌘1 - ⌘9             |
| Detach conversation             | ⌘D                  |
| Move detached conversation back | ⌘W                  |
| Delete conversation             | ⌘⇧Delete            |
| Previous sent message           | ⌘↑                  |
| Next sent message               | ⌘↓                  |
| Interrupt turn                  | Esc              |

Slash commands: `/model`, `/reasoning`, `/compact`, `/fork`, `/clear`, `/finder`, `/terminal`.

## Development

Open `macOS/Package.swift` in Xcode, or run from `macOS/`:

```sh
./scripts/test.sh
./scripts/build-app.sh
```