<div align="center">

<img src="resources/icons/cloudex.png" alt="Cloudex logo" width="84" />

# Cloudex

English | [中文](README-CN.md)

</div>

Cloudex connects your iPhone or iPad to the coding agents on your computer. Open a project, review a command before it runs, follow a long task, or revise an earlier question without changing the original conversation.

<p align="center">
  <img src="docs/design/screenshots/v13-home.png" width="30%" alt="Recent conversations and projects" />
  <img src="docs/design/screenshots/v13-agents.png" width="30%" alt="Subagent status inside a parent conversation" />
  <img src="docs/design/screenshots/v13-chat-dark.png" width="30%" alt="Conversation and controls in dark mode" />
</p>

[More screenshots](docs/design/native-glass.md) · [iOS build and test guide](apps/ios-native/README.md) · [Server and API](apps/server/README.md) · [Build 13 verification](docs/bugfix/2026-12-31.md)

## What you can do

- **Find work quickly.** Filter recent conversations by pending requests, activity, unread messages or drafts. Search across projects and keep separate pins for each host. On supported hosts, rename, archive and restore main conversations. On iPad, keep the list alongside a conversation or hide it for reading.
- **Catch up on replies.** On compatible Codex hosts, open **See All → Unread** to jump to the first unread reply. Long-press a conversation to mark it as read or unread. Opening it leaves the marker in place.
- **Return to a specific turn.** Search the conversation directory for a question or reply and jump to the matching text. Save bookmarks on your device. Tap the title for usage, goal status and budget, or copy a terminal resume command when available.
- **Follow agents.** Tap the subagent summary in the parent conversation. Tap a status count to filter the whole tree, or search by name, role or task. Each result shows its place in the tree and opens a read-only history. Subagents stay out of the main list.
- **Answer agent questions.** Each question in the parent conversation names the agent that asked it. Nonblocking questions leave the keyboard and your current draft in place. Tap an answer to select it and review it before submitting.
- **Send with context.** Choose from the host's models, reasoning levels, supported speeds and modes. Tap **Queue** to send a follow-up later or use the adjacent menu to steer the active turn. Check an uncertain approval without resubmitting it.
- **Revise a question.** Tap the pencil on an eligible Codex message, edit the text and keep or remove attachments. Sending creates a branch at that point. The original conversation and its draft stay intact. When the original is still listed, you can return to it from the branch. If delivery is uncertain, check history before sending again.
- **Pick up an interrupted edit.** If the host reconnects and closes an editor, reopen the original sent or queued message and choose **Restore Unsaved Edits**. This recovery option lasts for the current app session. With an updated host, you can compare another device’s changes to a queued message with your own before replacing it.
- **Review changes.** Browse project files and Git changes. Reveal hidden lines in batches and refresh if the working file changed. Attach a file or photo, dictate a draft, or share content from another app.
- **Switch computers.** During a conversation, Cloudex stays subscribed to the selected host. It checks other hosts when you open the host list or choose a share destination. Each result appears as it arrives.
- **Check progress at a glance.** The widget counts main conversations, including work in their subagents. Pending requests take priority. Tap a task in the widget or a result notification to reopen the current host’s main conversation. In Settings, Sync Status shows the route, the last host check, event subscriptions, Codex control and the history source separately.

## Start the controller

The controller runs on the computer that owns the sessions. For Codex, install and sign in to the CLI first. **Node.js 24 LTS** is recommended. The minimum is Node 22, but compressed `.jsonl.zst` history needs built-in Zstandard decompression (Node 22.15+, 23.8+ or 24+). Check `compressedHistory` on the authenticated health endpoint.

### macOS or Linux installer

Review [the installer](install-cloudex.sh) before running it. Use a regular user account with Git, npm and Node on its path.

```bash
curl -fsSL https://raw.githubusercontent.com/Pans0020/Cloudex/main/install-cloudex.sh -o install-cloudex.sh
bash install-cloudex.sh --check
bash install-cloudex.sh
```

The installer uses `~/.local/share/cloudex`, defaults to Codex, starts a background service and prints a QR code. It prefers Tailscale. On a host with an existing IP certificate and Nginx it can configure a separate HTTPS port, proxy and firewall rules as root. Otherwise it uses a LAN address. To supply an existing HTTPS proxy set `CLOUDEX_PUBLIC_URL=https://your-host`.

Running the installer again shows pairing details. To upgrade, let pending tasks finish, stop the installed service with `node apps/server/bin/cloudex.js stop` from the installation directory, then run the newly downloaded installer with `--update`. It accepts clean, fast-forward upgrades from `main` and the previous installer branch. Keep your original environment settings when restarting.

**Update the mobile app alongside the host.** The host checks the `requestKey` on every approval and answer to prevent a response from reaching a newer request with the same number. Older clients that omit this key receive HTTP 409. Upgrade the app and reopen the request, or respond on the computer that issued it.

### Existing checkout

```bash
npm ci
./start-cloudex.sh                  # macOS or Linux
# Windows PowerShell: .\start-cloudex.ps1
```

For background operation from this checkout use `npm run cli -- serve`. Use `npm run cli -- pair` to display the QR code, `npm run cli -- about` to inspect the controller and `npm run cli -- stop` to stop the background process. Run these commands from the same directory. A packaged installation provides the equivalent `cloudex` commands.

## Connect your device

1. Open [CloudexNative.xcodeproj](apps/ios-native/CloudexNative.xcodeproj) in Xcode. Use an iOS 17+ simulator or sign the app, share extension and widget with the same App Group. On a configured Mac, `scripts/ios-device.sh --install` builds and installs on a single paired device.
2. Scan the pairing code or enter the address and token. A phone needs the computer's LAN or Tailscale address, e.g. `http://<computer-ip>:8890`. Loopback points to the phone itself.
3. Select the host and open a conversation. The app displays its cached copy while checking for updates.

## Synchronization and privacy

- The default `cli-local` mode reads Codex session files under `$CODEX_HOME/sessions` (normally `~/.codex/sessions`). A read-only SQLite index is optional. The controller connects to the Codex app-server for live events and task control. Cloudex does not require ChatGPT remote-control pairing.
- Cloudex streams its own tasks over SSE. A separate Desktop or CLI writer must publish events or flush history before changes are visible. Opening a thread does not take ownership of its writer. Delivery and approval controls depend on the provider and the current turn.
- Keep the QR code and token private. Anyone with controller access can read accessible files and submit tasks. Prefer Tailscale or HTTPS. Plain LAN HTTP is unencrypted. The normal controller port is `8890`. Direct `npm run server` requires an explicit `AUTH_TOKEN` when listening beyond loopback. The CLI and startup scripts manage a persistent token.
- `FILE_ROOTS` **adds** browse locations to known project directories and Cloudex-managed attachments. Its default is the working directory, or the installation directory under the installer. It does not sandbox agent execution. Avoid setting it to the filesystem root. Earlier installations may still use a wider scope until restarted.
- The app keeps credentials in the device Keychain. Drafts, attachment references and cached history use local app storage. Uploaded pictures stay on the controller. Backgrounding disconnects the foreground stream. Local notifications and widgets cannot guarantee a continuously live view.

## Configuration

| Variable | Default | Description |
| --- | --- | --- |
| `PORT` | `8890` | Listening port |
| `HOST` | `0.0.0.0` | Listening address |
| `AUTH_TOKEN` | Generated by CLI | API bearer token required for non-loopback listeners |
| `CODEX_BIN` | auto-detected | Path to the Codex CLI executable |
| `CODEX_HOME` | `~/.codex` | Codex configuration and history directory |
| `CLOUDEX_HISTORY_SOURCE` | `cli-local` | Use `api-only` to read history through app-server |
| `CLOUDEX_AGENT_PROVIDER` | Auto-detected, installer uses `codex` | `codex`, `qwen`, `claude`, `both` (Codex + Qwen), `codex-claude`, `qwen-claude` or `all` |
| `QWEN_BIN` | `qwen` on `PATH` | Path to the Qwen Code executable |
| `QWEN_MODELS` | unset | Comma-separated Qwen model IDs |
| `QWEN_DEFAULT_MODEL` | first `QWEN_MODELS` entry | Default model for new Qwen sessions |
| `QWEN_COMMAND_ARGS` | `--output-format stream-json --prompt` | Headless Qwen arguments |
| `QWEN_RESUME_ARGS` | `-r {sessionId}` | Resume arguments. `{sessionId}` is replaced with the Qwen session ID |
| `QWEN_APPROVAL_MODE` | unset | Optional Qwen `--approval-mode` |
| `CLAUDE_BIN` | `claude` on `PATH` | Path to the Claude Code executable |
| `CLAUDE_MODELS` | unset | Comma-separated Claude model IDs |
| `CLAUDE_DEFAULT_MODEL` | unset | Default model for new Claude sessions |
| `CLAUDE_COMMAND_ARGS` | `--print --output-format stream-json --verbose` | Headless Claude arguments |
| `CLAUDE_RESUME_ARGS` | `--resume {sessionId}` | Resume arguments. `{sessionId}` is replaced with the Claude session ID |
| `FILE_ROOTS` | Working directory | Additional roots separated by `:` on Unix or `;` on Windows |
| `CLOUDEX_PUBLIC_URL` | auto-inferred | Fixed server URL shown in the QR code |
| `CLOUDEX_STATE_DIR` | `.cloudex-state` | State directory for the token, approval history, etc. |

## Development

- [apps/server](apps/server) contains the HTTP/SSE controller, CLI, local history reader and provider adapters. See [Server and API](apps/server/README.md) for paging, synchronization, approvals and event contracts.
- [apps/ios-native](apps/ios-native) contains the SwiftUI and UIKit client, share extension, widget and UI tests. See [build instructions](apps/ios-native/README.md).
- [packages/shared](packages/shared) holds basic URL builders. [resources](resources) contains icons and configuration samples.

```bash
npm ci
npm test
npm run cli -- --help
npm run pack:server
```
