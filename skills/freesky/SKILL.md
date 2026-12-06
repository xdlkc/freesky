---
name: freesky
description: Control native macOS desktop applications through FreeSky (MCP tools, @oai/sky-compatible JS SDK, or CLI) for tasks requiring UI observation, accessibility tree interaction, or mouse/keyboard synthesis. Prefer purpose-built APIs or CLIs when available; use FreeSky when an app's UI must be read or operated.
---

# FreeSky (macOS Computer Use)

Use FreeSky to observe and operate any macOS app in the background (without stealing the user's active focus) or in the foreground when an app ignores background events.

Prefer a dedicated API, CLI, or skill when one already handles the task; use FreeSky for desktop app workflows that lack a programmatic interface.

## Ways to Invoke FreeSky

1. **MCP Server (`freesky mcp`)**: Call the 11 standard MCP tools directly (`list_apps`, `get_app_state`, `click`, `drag`, `scroll`, `type_text`, `press_key`, `paste`, `set_value`, `select_text`, `perform_secondary_action`).
2. **JavaScript SDK (`sdk/js/freesky.mjs`)**: Drop-in ESM client matching Codex's `@oai/sky` surface (`sky.target === "mac"`), ideal inside Node/JS code-mode REPLs so multi-step read/act loops run in a single script:
   ```js
   import { sky } from "/path/to/freesky/sdk/js/freesky.mjs";
   // or: globalThis.sky = (await import("freesky-sdk")).sky;
   ```
   Call `await sky.close()` when shutting down a standalone script.
3. **CLI (`freesky <command>`)**: JSON-output shell interface (`apps`, `state`, `click`, `drag`, `scroll`, `type`, `press`, `paste`, `set-value`, `select-text`, `perform-action`, `doctor`).

## Core Workflow: Observe -> Act -> Verify

1. **Discover apps** with `list_apps` (returns running apps first, then installed apps, with `id` / `display_name` / `is_running`).
2. **Observe first** with `get_app_state({ app, ... })`:
   - Reads the accessibility (AX) tree with numbered `element_index` handles (`[0]`, `[1]`, ...), **including any open popup menus (`AXMenu`), sheets, and popovers** so menu items can be clicked directly by `element_index`, captures a shadow-free multi-window composite PNG screenshot (including attached sheets/popovers), and lists the app's other windows (`window_id`).
   - In CLI `--text` mode (`freesky state --app <id> --text`), when the app has multiple windows, a compact `# windows: [id] "Title" (active), …` header is printed at the top so secondary dialogs/settings windows are never missed.
   - First observation of common apps (iTerm2, Safari, Chrome, Arc, Slack, Notion, Apple Music, Numbers, Clock, Spotify) automatically injects concise `<app_specific_instructions>`.
   - Subsequent MCP/SDK `get_app_state` calls on the same window default to **structural AX diffs** (`~` changed, `+` added, `- [N..M]` removed) with automatic long-URL shortening to save tokens. Pass `disable_diff: true` (CLI default) whenever you need the full tree again.
   - Pass `wait_for_settle: true` after triggering navigation or loading (event-driven via `AXObserver`), or pass `return_state: true` on any action tool to automatically settle and receive the updated diff + screenshot in one round trip.
3. **Use fresh indices only**: `element_index` is bound to the latest `get_app_state` snapshot for that window and verified against the live AX signature. If `staleElementIndex` occurs, call `get_app_state` again.
4. **Prefer accessibility actions before coordinates**:
   - Use `element_index` on `click`, `set_value`, `select_text`, `perform_secondary_action`, and to focus inputs for `type_text` / `press_key` / `paste`. Indexed clicks automatically scroll offscreen elements into view and hit-test for a clickable point.
   - Use screenshot `x`, `y` pixels (top-left origin) on `click`, `drag`, or `scroll` only when a target has no usable `element_index` (e.g., canvas/web custom controls).
5. **Stay in the background by default**:
   - Leave `foreground: false` (default) so you do not steal the user's cursor or active app. FreeSky delivers in-process AX pointer actions even when the target window is occluded behind the user's active window, keeps target windows behind the user's app via `WindowOrderingObserver` + `CGSDisableUpdate`, and renders its optional cursor indicator strictly at the target window's z-order (never a floating border over user apps).
   - If an app returns an empty AX tree in the background or ignores background events (some Electron/Qt/Java apps or custom popups), retry with `foreground: true`.
6. **Choose the right text input method**:
   - `set_value`: fastest for setting a whole text field or multiline content without typing; focuses the field automatically and auto-submits search fields & browser address bars (with settle wait) unless `submit: false`.
   - `paste`: best for long, formatted, or Markdown (`format: "md"` renders rich RTF/HTML) or `"html"` content; serialized cleanly and preserves/restores the user's clipboard.
   - `type_text`: best for realistic key-by-key typing in the focused control (newlines press Return).
   - `press_key`: supports xdotool and Codex key names (`"Return"`, `"Tab"`, `"Escape"`, `"super+c"`, `"Control_L+a"`, `"Super_L+d"`, `"super + c"`) and `duration` (hold seconds).
   - `select_text`: auto-scrolls offscreen fields into view; use `prefix` and/or `suffix` to disambiguate repeated words; `selection_type` can be `"text"`, `"cursor_before"`, or `"cursor_after"`.
   - `perform_secondary_action`: only call action names listed in an element's `Secondary Actions` (such as `"AXShowMenu"`, which automatically suppresses background menu dismissal so you can observe and click menu items via `get_app_state`).

## Tool Surface (MCP & JS SDK)

- `list_apps({ include_installed?: boolean })` (default `true`)
- `get_app_state({ app, window_id?, screenshot?: boolean, launch?: boolean, foreground?: boolean, disable_diff?: boolean, wait_for_settle?: boolean })`
- `click({ app, element_index?, x?, y?, mouse_button?: "left"|"right"|"middle"|"l"|"r"|"m", click_count?: 1|2|3, modifiers?, key?, duration?, foreground?, return_state? })`
- `drag({ app, element_index?, from_x?, from_y?, to_x, to_y, foreground?, return_state? })`
- `scroll({ app, element_index?, x?, y?, direction: "up"|"down"|"left"|"right"|"u"|"d"|"l"|"r", pages?: number, lines?: number, foreground?, return_state? })`
- `type_text({ app, text, element_index?, foreground?, return_state? })`
- `press_key({ app, key, element_index?, duration?, foreground?, return_state? })`
- `paste({ app, text, format?: "text"|"md"|"html", element_index?, foreground?, return_state? })`
- `set_value({ app, element_index, value, submit?: boolean, return_state? })`
- `select_text({ app, element_index, text, prefix?, suffix?, selection_type?: "text"|"cursor_before"|"cursor_after", return_state? })`
- `perform_secondary_action({ app, element_index, action, return_state? })`

## Error Recovery & Guardrails

- `permissionsNotGranted`: Run `freesky doctor` (or open `FreeSky.app`) and ask the user to grant Accessibility / Screen Recording to `FreeSky.app`.
- `appNotAllowed`: Security-sensitive apps (LoginWindow, Keychain, Apple Passwords, password managers) are blocked by policy; do not try to bypass them.
- `appApprovalDenied`: Per-app prompt mode is enabled and the user denied (or no GUI prompt was open). Ask the user before retrying.
- `pointCovered`: In background mode, no in-process AX element was found at those `(x, y)` pixels and another window covers the point (or the window is minimized / on another Space). Use `element_index`, observe/wait, or ask before switching to `foreground: true`.
- `foregroundUnavailable`: Another window owns the foreground or covers the point during foreground delivery; report the `covering_app` instead of looping blindly.
- `userStoppedSession` / `userIntervened`: The user pressed `Esc` to abort or took manual control of the target app. Stop acting immediately, check with the user, and call `get_app_state` before resuming only if requested.
- Never submit purchases, transfers, destructive deletions, or credential changes without explicit user confirmation.
