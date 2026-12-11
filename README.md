<p align="center">
  <img src="docs/assets/icon.png" alt="Exec app icon" width="80" height="80">
</p>

# Exec

A minimal, cross-platform backend (agent runner and manager), and a swift frontend for macOS and iOS. The current macOS frontend comes bundled with a managed backend process.

Current supported providers are OpenAI via subscriptions and DeepSeek via API key.

## Philosophy

Exec is meant to be a lean, day-to-day, independent, cross-platform agent harness. Run it on your personal computer, or on a server as an always-on assistant.
The frontend is purposefully kept minimal to slot comfortable into existing workflows. For example, Exec does not contain a voice dictation mode, but it can easily be used with tools like [Handy](https://handy.computer). It also does not include a native file viewer, but it does include / commands to open the current workspace in either the Finder or Terminal to easily check e.g. `git status` there.

## Get started

[Download for MacOS](https://github.com/maxibenner/exec/releases/latest/download/Exec-macOS-arm64.dmg)

or build from source. Use Xcode 26 or later and Rust/Cargo 1.93 or later.

```sh
cd macOS
./scripts/build-app.sh
```

## Remote access

The optional [relay](relay/README.md) and [minimal iOS client](iOS/README.md) let a paired phone control the same headless agent while the Mac app remains open. Configure **Settings → Remote Access** and scan the QR-code. The relay has a Dockerfile for deployment behind your own TLS reverse proxy.

## Keyboard controls

| Action                          | Shortcut            |
| ------------------------------- | ------------------- |
| New conversation                | ⌘T                  |
| Switch conversations            | ⌘1 - ⌘9             |
| Detach conversation             | ⌘D                  |
| Move detached conversation back | ⌘W                  |
| Delete conversation             | ⌘⇧Delete            |
| Previous sent message           | ⌘↑                  |
| Next sent message               | ⌘↓                  |
| Interrupt turn                  | Esc              |

Slash commands: `/model`, `/reasoning`, `/auto-approve`, `/compact`, `/fork`, `/clear`, `/finder`, `/terminal`.

In the macOS composer, each text paste appears as an inline badge such as **300 pasted characters**. Type on either side or delete the badge as one item. Copying or sending it uses the original text, including line breaks.

On macOS, select a passage in the transcript, right-click, and choose **Investigate…** to ask a side question. It inherits the session’s model and reasoning settings without adding a turn. It can read files, list directories, search text, search the web and fetch pages only when those tools are enabled and available in the session. An answer can show a relevant earlier tool result as an expandable card. Close the answer to return to the transcript; click the tinted passage to reopen it without another model call. Where highlights overlap, clicking opens the newest answer at that point. Completed answers live in a local temporary cache, not the conversation history.

![Exec in dark mode comparing two oak forest paintings by Robert Zünd, with a tool-run badge, illustrated color palette, and reasoning indicator](docs/assets/exec-oak-forest-7b2cdda3.png)

## Development

Open `macOS/Package.swift` in Xcode, or run from `macOS/`:

```sh
./scripts/test.sh
./scripts/build-app.sh
```