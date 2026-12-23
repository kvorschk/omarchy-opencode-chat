# OpenCode Chat

An [Omarchy](https://omarchy.org) shell plugin: a chat panel that opens
top-right under the bar with `SUPER + ALT + O`, so you can talk to OpenCode
without leaving what you are doing. It talks to the running OpenCode background
service over its local HTTP API, so the chats are the same ones the TUI and
every other OpenCode client see — start a thread here, continue it in the
terminal, and back.

## Features

- **Chat**: the current session's transcript with replies streaming in, tool
  calls folded into one-line rows, and a "Thinking…" line while the model is
  reasoning. `Enter` sends; `Esc` hides the panel while a reply keeps going in
  the background.
- **Chats** (`Ctrl+K`): every session grouped by project, newest first, with
  search. Pick one to switch to it.
- **New chat** (`Ctrl+N`): pick a recent project directory (or `~/Work`) and a
  fresh session opens there ready for the first message.
- **Model** (`Ctrl+M`): the service's chat models, searchable, current one on
  top. Choosing one switches the open session and is remembered for new chats.
- **Permissions**: when the agent asks for approval, a card appears above the
  input with Allow once / Always / Deny. Pending requests are reloaded when a
  session is opened.
- **Dictation**: click the mic button to start and click it again to stop, or
  use your normal Superwhisper shortcut (`Alt+Space` toggle, hold `RightAlt`)
  while the panel is open. A finished dictation lands in the input box for you
  to check before pressing `Enter` — nothing is sent automatically.
  Superwhisper pastes into the focused field itself, which is the message box
  while the chat view is up; the plugin also reads the finished dictation so it
  lands there even when no paste happens, without adding it twice.

  Superwhisper cancels a running dictation when any other key is pressed, so
  stop it with the mic button or your Superwhisper shortcut — not by pressing a
  panel hotkey like `Ctrl+K`.

## Hotkeys

| Key | In the panel |
| --- | --- |
| `SUPER + ALT + O` | Open / hide the panel |
| `Enter` | Send the message |
| `Esc` | Back out of a list, or hide the panel in the chat view |
| `Ctrl+K` | Chats |
| `Ctrl+M` | Model picker |
| `Ctrl+N` | New chat |
| `Up` / `Down` / `Enter` | Move and pick in a list |
| Mic button | Start / stop dictation |

`SUPER + ALT + O` is the suggested binding; `SUPER + O` is Omarchy's "pop
window out" binding on a default install. Any chord works — it only has to call
`omarchy-shell shell toggle dorian.opencode-chat`, which is what
`{ panel = "dorian.opencode-chat" }` expands to.

## Requirements

- Omarchy with the Quickshell shell.
- OpenCode with its background service — running `opencode` (or any OpenCode
  client) starts it. The panel reads `~/.local/state/opencode/service.json`; if
  the service is not reachable it shows "OpenCode isn't reachable" with a Retry
  button, and reconnects by itself once the service is up.
- `curl` and `jq` (both ship with Omarchy).
- Superwhisper for the mic button; everything else works without it.

## Install

### Option A — git clone and the install script

```bash
git clone https://github.com/kvorschk/omarchy-opencode-chat.git ~/Work/opencode-chat
cd ~/Work/opencode-chat
./install.sh --bind
```

`install.sh` validates the plugin, copies the runtime files to
`~/.config/omarchy/plugins/dorian.opencode-chat/`, enables it (adding it to the
`plugins` list in `~/.config/omarchy/shell.json`) and, with `--bind`, adds the
`SUPER + ALT + O` binding to `~/.config/hypr/bindings.lua` and reloads
Hyprland. Without `--bind` it prints the line to add yourself.

### Option B — Omarchy's plugin manager

```bash
omarchy plugin add https://github.com/kvorschk/omarchy-opencode-chat.git --enable
```

This clones the plugin straight into `~/.config/omarchy/plugins/dorian.opencode-chat`
and enables it. If you leave `--enable` off, enable it afterwards with:

```bash
omarchy plugin enable dorian.opencode-chat
```

Then add the hotkey to `~/.config/hypr/bindings.lua` yourself:

```lua
o.bind("SUPER + ALT + O", "OpenCode chat", { panel = "dorian.opencode-chat" })
```

and run `hyprctl reload`. Updates with `omarchy plugin update dorian.opencode-chat`.

### Enabling checklist

Whichever route you take, these three things make the plugin active:

1. **Files** in `~/.config/omarchy/plugins/dorian.opencode-chat/`.
2. **Enabled**: `dorian.opencode-chat` is listed under `plugins` in
   `~/.config/omarchy/shell.json`. Check with:

   ```bash
   omarchy-shell shell listPlugins | jq '.[] | select(.id == "dorian.opencode-chat")'
   ```

   and look for `"enabled": true`.
3. **Hotkey** bound in `~/.config/hypr/bindings.lua` (see above), then
   `hyprctl reload` or log in again.

The plugin is `keepLoaded`: while the shell runs, it holds one Server-Sent
Events connection to OpenCode so replies keep arriving with the panel hidden.
When the panel is closed it starts no timers and runs no other processes. The
plugin loads on its own when the shell starts, so after a reboot it is there —
no extra step.

If a freshly installed copy isn't picked up after updating files by hand, run
`omarchy-restart-shell`: the running shell caches compiled QML.

## How it works

```
Panel.qml         overlay, state machine, API queue, event handling, dictation
ChatApi.js        pure helpers: API/SSE parsing, transcript and list rows
ActionButton.qml  small labelled pill button
scripts/api.sh    one HTTP call: curl against service.json, body on stdin
scripts/events.sh the SSE stream, reconnecting and re-reading service.json
i18n/en.json      strings
tests/            Node tests for ChatApi.js (node --test tests/)
install.sh        copy into the plugin folder, enable, optionally bind the hotkey
```

- REST calls go through one `api.sh` process at a time; the URL and password
  are read from OpenCode's state file per call and never appear in argv.
- `events.sh` streams `/api/event`. Text, reasoning, tool and permission events
  update the live item list; at each `session.step.ended` the persisted
  transcript is reloaded so nothing drifts, and at
  `session.execution.succeeded` the session list refreshes (title, model).
- Superwhisper is polled with `superwhisper status` only while the panel is
  open or a dictation is being finished; completed dictations are read with
  `superwhisper read`.
- The card sits in the top-right corner below the bar; a click outside it (or
  `Esc`) hides it.

## Development

The source of truth is this folder. The plugin runs from the copy in
`~/.config/omarchy/plugins/dorian.opencode-chat/`, and the running shell caches
compiled QML: a symlink into this folder was found to ignore edits until the
shell restarted, so after editing run:

```bash
./install.sh && omarchy-restart-shell
```

Run the pure-logic tests with `node --test tests/`, and validate the manifest
with `omarchy plugin validate .`.

## Known limits

- The input is single line, and replies are shown as plain text (no Markdown
  rendering).
- Model variants (reasoning effort) are not picked here; the service default
  is used when switching.
- Only the current session's live events are tracked; a session already
  running when you switch to it catches up at its next step boundary.
- File attachments and slash commands are not exposed in the panel yet.

## Credits

- **Ryan Wolfe** — the idea, requirements and decisions: top-right below the
  bar, review-then-send dictation, sessions grouped by project, Esc hiding
  without cancelling a reply; tested on a live Omarchy desktop.
- **DeepSeek V4.1 Flash 1214**, running in [OpenCode](https://opencode.ai) —
  design and implementation: the overlay UI, the OpenCode API bridge, the event
  stream handling and the Superwhisper integration.

The plugin follows the conventions of Omarchy's own shell plugins (`qs.Ui`,
theme tokens, `i18n/` catalogs).

## License

[MIT](LICENSE) © 2026 Ryan Wolfe.
