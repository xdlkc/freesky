<div align="center">
  <h1>FreeSky</h1>
  <p>English | <a href="./README.zh-CN.md">简体中文</a></p>
  <p><strong>Agent-agnostic background Computer Use for macOS.</strong><br>Give any MCP client, coding agent, JS runtime, or shell script native macOS accessibility tree inspection, shadow-free multi-window screenshots, and non-intrusive background click and keyboard automation.</p>
  <p>
    <a href="#quickstart"><img src="https://img.shields.io/badge/macOS-14%2B-0ea5e9" alt="macOS 14+"></a>
    <a href="#components--verification"><img src="https://img.shields.io/badge/Swift-5-f05138" alt="Swift 5"></a>
    <a href="#connect-your-agent"><img src="https://img.shields.io/badge/MCP-stdio-10b981" alt="MCP stdio"></a>
    <a href="#sdk--skill"><img src="https://img.shields.io/badge/CLI%20%26%20JS%20SDK-ready-6366f1" alt="CLI & JS SDK"></a>
  </p>
</div>

FreeSky exposes Codex-compatible semantics (`list_apps`, `get_app_state`, `click`, `drag`, `scroll`, `type_text`, `press_key`, `paste`, `set_value`, `select_text`, `perform_secondary_action`) as one native Swift app with zero OpenAI binary dependencies. By default it admits every local agent running under your macOS user (`callers.mode = "open"`), while allowing opt-in allowlists and per-app interactive approval.

---

## Choose your path

| Path | Best for | Entry point | Guide |
| --- | --- | --- | --- |
| **MCP Server** | Claude Code, Cursor, Windsurf, Codex CLI, Antigravity, ZCode | `freesky mcp` | [Connect via MCP](#mcp-server) |
| **JS / TS SDK** | Node scripts and code-mode REPLs (`@oai/sky`-compatible) | `sdk/js/freesky.mjs` | [Use the JS SDK](#javascript-sdk) |
| **Native CLI** | Shell scripts, CI checks, and quick terminal control | `freesky <command>` | [CLI reference](#cli-reference) |
| **Menu Bar App** | One-click permissions, live activity status, `Esc` abort, policy toggles | `FreeSky.app` / `freesky ui` | [Quickstart](#quickstart) |

- **New here?** Follow [Quickstart](#quickstart) and run your first background Calculator check in under two minutes.
- **Teaching your agent?** Install the [Agent Skill](./skills/freesky/SKILL.md) so any skill-aware agent follows observe-act-verify best practices.

---

## Quickstart

Requires **macOS 14+** and Xcode Command Line Tools (`xcrun swiftc`).

```sh
scripts/build.sh       # Compiles build/FreeSky.app
scripts/install.sh     # Installs /Applications/FreeSky.app and links ~/.local/bin/freesky
freesky doctor         # Verifies permissions and readability
```

> [!NOTE]
> Installs to `/Applications/FreeSky.app` when writable, or `~/Applications/FreeSky.app` otherwise.

### Grant macOS permissions once

macOS checks Accessibility and Screen Recording against the **launching host app** (for example, your terminal or IDE). FreeSky isolates grants inside `/Applications/FreeSky.app`: when an unprivileged caller runs `freesky`, it hands off over a private local socket to `FreeSky.app`, so you only authorize **FreeSky** once.

1. Open **FreeSky** (`open -a FreeSky` or `freesky ui`), or run `freesky doctor --request-accessibility`.
2. In **System Settings > Privacy & Security > Accessibility** (called **Device Control and Data Access** on macOS 27), enable `FreeSky.app`.
3. In **System Settings > Privacy & Security > Screen & System Audio Recording**, enable `FreeSky.app` (optional, needed for screenshots).
4. Run `freesky doctor` and confirm `accessibility: true`, `screen_recording: true`, and `readable: true`.

### Your first result

Drive Calculator completely in the background without stealing focus from your terminal:

```sh
freesky state --app com.apple.calculator --no-screenshot --text
freesky type  --app com.apple.calculator --text "12+3="
freesky state --app com.apple.calculator --no-screenshot --text
```

You should see `15` in the display element while your terminal stays frontmost.

<details>
<summary>Keep permissions across rebuilds (persistent local signing certificate)</summary>

`scripts/build.sh` uses ad-hoc signing by default, so macOS resets TCC permissions after each rebuild. Create a local code-signing identity once and `.signing-identity` (git-ignored) will preserve your grants across rebuilds:

```sh
scripts/make-signing-identity.sh   # Creates "FreeSky Local Signing" in your login keychain
```

</details>

---

## Connect your agent

### MCP Server

FreeSky ships an out-of-the-box JSON-RPC 2.0 stdio server at:

```text
/Applications/FreeSky.app/Contents/MacOS/freesky mcp
```

Because `callers.mode` defaults to `"open"`, any MCP client running under your macOS user works immediately. You can also copy the config directly from the FreeSky menu bar app.

**Claude Code**

```sh
claude mcp add freesky -- /Applications/FreeSky.app/Contents/MacOS/freesky mcp
```

**Codex CLI**

```sh
codex mcp add freesky -- /Applications/FreeSky.app/Contents/MacOS/freesky mcp
```

**Cursor, Claude Desktop, Windsurf, Antigravity, and standard MCP clients**

```json
{
  "mcpServers": {
    "freesky": {
      "command": "/Applications/FreeSky.app/Contents/MacOS/freesky",
      "args": ["mcp"]
    }
  }
}
```

<details>
<summary>Client-specific config file paths and ZCode format</summary>

- **Claude Desktop**: `~/Library/Application Support/Claude/claude_desktop_config.json`
- **Cursor**: `~/.cursor/mcp.json` (or `.cursor/mcp.json`)
- **Windsurf**: `~/.codeium/windsurf/mcp_config.json`
- **Codex CLI (`~/.codex/config.toml`)**:
  ```toml
  [mcp_servers.freesky]
  command = "/Applications/FreeSky.app/Contents/MacOS/freesky"
  args = ["mcp"]
  ```
- **ZCode (`~/.zcode/cli/config.json`)**:
  ```json
  {
    "mcp": {
      "servers": {
        "freesky": {
          "type": "stdio",
          "command": "/Applications/FreeSky.app/Contents/MacOS/freesky",
          "args": ["mcp"]
        }
      }
    }
  }
  ```

</details>

#### Available MCP tools (11)

| Tool | Purpose | Key options |
| --- | --- | --- |
| `list_apps` | List apps (running first, with `id`, `display_name`, `is_running`) | `include_installed` (default `true`) |
| `get_app_state` | Read numbered AX tree (structural diff by default) + composite PNG + windows | `app`, `window_id`, `screenshot`, `launch`, `foreground`, `disable_diff`, `wait_for_settle` |
| `click` | Click element by index or screenshot pixels | `app`, `element_index`, `x`, `y`, `mouse_button`, `click_count`, `modifiers`, `key`, `duration`, `foreground`, `return_state` |
| `drag` | Drag from element center or `(from_x, from_y)` to `(to_x, to_y)` | `app`, `element_index`, `from_x`, `from_y`, `to_x`, `to_y`, `foreground`, `return_state` |
| `scroll` | Scroll at element, point, or window center | `app`, `direction` (`up`/`down`/`left`/`right`/`u`/`d`/`l`/`r`), `pages` (float), `lines`, `foreground`, `return_state` |
| `type_text` | Type text (layout-aware keystrokes, Unicode fallback) | `app`, `text`, `element_index`, `foreground`, `return_state` |
| `press_key` | Press xdotool / Codex key combo (e.g. `super+c`, `Control_L+a`) | `app`, `key`, `element_index`, `duration`, `foreground`, `return_state` |
| `paste` | Paste `text`, rendered Markdown (`md`), or `html`, then restore clipboard | `app`, `text`, `format`, `element_index`, `foreground`, `return_state` |
| `set_value` | Set field value directly; auto-submits search/address fields | `app`, `element_index`, `value`, `submit`, `return_state` |
| `select_text` | Select text or place cursor before/after match | `app`, `element_index`, `text`, `prefix`, `suffix`, `selection_type`, `return_state` |
| `perform_secondary_action` | Invoke non-default AX action listed in `Secondary Actions` (e.g. `AXShowMenu`) | `app`, `element_index`, `action`, `return_state` |

- `list_apps` and `get_app_state` set `annotations.readOnlyHint: true`.
- Every action tool accepts `return_state: true` to wait for UI settlement and append the updated diff and screenshot in one round trip (reporting `return_state_error` cleanly if an action closed the window).

---

### SDK & Skill

#### JavaScript SDK

Zero-dependency ESM client ([`sdk/js/freesky.mjs`](./sdk/js/freesky.mjs), [`sdk/js/freesky.d.ts`](./sdk/js/freesky.d.ts)) mirroring Codex's `@oai/sky` interface (`target: "mac"`):

```js
import { sky } from "./sdk/js/freesky.mjs";

const apps = await sky.list_apps();
const state = await sky.get_app_state({ app: "com.apple.calculator" });
await sky.type_text({ app: "com.apple.calculator", text: "12+3=", return_state: true });
await sky.close();
```

#### Agent Skill

Link [`skills/freesky/SKILL.md`](./skills/freesky/SKILL.md) into any skill-aware agent (`~/.agents/skills/`, `~/.claude/skills/`, `~/.codex/skills/`, etc.):

```sh
mkdir -p ~/.agents/skills/freesky
ln -sf "$(pwd)/skills/freesky/SKILL.md" ~/.agents/skills/freesky/SKILL.md
```

---

### CLI reference

Every command outputs single-line JSON (pass `--pretty` for indentation) and exits `1` with `{"ok": false, "error": {"code": ..., "message": ...}}` on failure. `<id>` matches bundle IDs, localized or English app names, or `.app` paths.

```sh
# Setup & diagnostics
freesky doctor [--request-accessibility] [--request-screen-recording] [--pretty]
freesky ui                                   # Launch menu bar status app (embedded worker)
freesky stop                                 # Stop background worker immediately
freesky config [--pretty]                    # Print config file path and parsed JSON
freesky callers                              # Inspect caller mode, allowlist, and ancestry chain
freesky callers mode open|allowlist          # Switch between open (all same-user) and allowlist
freesky callers allow|deny <bundle id|path>  # Edit caller allowlist
freesky apps approval prompt|none            # Toggle per-app interactive approval prompts

# Observation
freesky apps [--all]                         # List running apps (--all includes installed)
freesky state --app <id> [--window N] [--no-screenshot] [--no-launch] [--foreground] [--text] [--diff|--no-diff] [--settle]

# Actions (all support --app, --foreground, --pretty)
freesky click --app <id> [--index N | --x X --y Y] [--button left|right|middle] [--count 1-3] [--modifiers super] [--key K] [--duration S]
freesky drag --app <id> [--index N | --x X --y Y] --to-x X --to-y Y
freesky scroll --app <id> [--index N | --x X --y Y] --direction up|down|left|right [--pages N] [--lines N]
freesky type --app <id> --text "..." [--index N]
freesky press --app <id> --key super+c [--duration S] [--index N]
freesky paste --app <id> --text "..." [--format text|md|html] [--index N]
freesky set-value --app <id> --index N --value "..." [--submit|--no-submit]
freesky select-text --app <id> --index N --text "..." [--prefix ..] [--suffix ..] [--selection-type text|cursor_before|cursor_after]
freesky perform-action --app <id> --index N --action AXShowMenu

# Server & self-test
freesky mcp                                  # Run stdio MCP server
freesky selftest                             # Run permission-free unit test suite
freesky help | version
```

**Error codes:** `callerNotAllowed`, `appNotAllowed`, `appApprovalDenied`, `permissionsNotGranted`, `screenLocked`, `invalidApp`, `invalidArgument`, `snapshotRequired`, `staleElementIndex`, `actionFailed`, `foregroundUnavailable`, `pointCovered`, `focusNotSettled`, `userStoppedSession`, `userIntervened`, `accessibilityError`, `captureFailed`, `windowNotFound`, `noWindow`, `configurationInvalid`, `unknownCommand`, `workerUnavailable`, `internalError`.

---

## How it works

```mermaid
flowchart LR
  Agent["MCP Client / JS SDK"] -->|"stdio JSON-RPC"| Mcp["freesky mcp"]
  Script["CLI / Shell Script"] -->|"argv JSON"| Cli["freesky CLI"]
  Mcp --> Check["Caller & App Policy"]
  Cli --> Check
  Check -->|"Process has TCC grants"| Local["Execute directly"]
  Check -->|"Missing grants"| Worker["FreeSky.app Worker (0700 Unix socket)"]
  Menu["MenuBarApp (freesky ui)"] -->|"Embeds socket + live status"| Worker
```

- **Permission isolation & live upgrades**: Unprivileged hosts launch or connect to the signed `FreeSky.app` worker (or embedded `MenuBarApp` worker) over a private `0700` Unix socket validated with `getpeereid`. Idle standalone workers exit after 5 minutes, and live MCP sessions automatically detect rebuilt `/Applications/FreeSky.app` binaries and swap workers without dropping the session.
- **Background delivery without window popping**:
  - **Occluded in-process targeting**: Pointer actions hit-test via `AXApplication` (`element(at:)`) and post `CGEventPostToPid` + `CGEventSetWindowLocation` directly to occluded background windows without falsely triggering `pointCovered` (`pointCovered` is reserved for empty/non-AX coordinates under covering windows or off-Space windows).
  - **Continuous z-order protection**: Synthetic activation (`enforce()` + `settle()`) wraps WindowServer compositing in `CGSDisableUpdate` / `CGSReenableUpdate`, pairs with `WindowOrderingObserver` (SkyLight `808` + AX window/sheet/menu notifications + post-action z-order check) to keep the user's focused window on top via `AXRaise`, and skips redundant titlebar clicks across consecutive keyboard calls.
  - **Focus steal & menu protection**: `FocusStealPreventer` (`CPSGetKeyFocusProcess` / `CPSReleaseKeyFocusWithID`) protects the foreground app's keyboard focus, while background popup menu clicks / `AXShowMenu` install a per-PID mouse tap suppressing outside clicks from dismissing open menus.
  - **Cross-process panels**: Open/Save dialogs (`NSOpenPanel` / `NSSavePanel`) route pointer and keyboard events to the helper process rendering the control (`pointer_events_sent_to_other_process` / `keys_sent_to_other_process`).
- **Smart observation**:
  - **Menus, popovers, and multi-window capture**: Automatically merges open `AXMenu`, `AXSheet`, and `AXPopover` subtrees into the numbered tree, composites shadow-free multi-window PNGs (`SLSCopyAssociatedWindows`), and prints a compact `# windows:` header in `state --text` when an app has multiple windows.
  - **Token efficiency & stability**: Structural LCS diffing (`diff: true`) survives row insertions/deletions, `URLShortener` trims oversized URLs, `AXObserver`-based `wait_for_settle` debounces live UI changes, `AXScrollToVisible` brings offscreen targets into view, and first-time observations inject `<app_specific_instructions>` for common apps (iTerm2, Safari, Chrome, Arc, Slack, Notion, Music, Numbers, Clock, Spotify).
- **Non-intrusive guardrails**:
  - **Target-window cursor only**: Renders a subtle click-through glow strictly at the target window's layer (`order(.above, relativeTo: targetWindowId)`), completely invisible behind your active apps (never a floating blue border over your screen) and excluded from screenshots (`sharingType = .none`).
  - **Global `Esc` abort & takeover detection**: Press `Esc` anytime during an action to abort (`userStoppedSession`); manually click or type into a background-controlled app to pause automation (`userIntervened`) until the next `get_app_state`.

---

## Configuration & security

Config lives at `~/Library/Application Support/FreeSky/config.json` (`0700` directory, `0600` file), hot-reloaded on every request:

```json
{
  "callers": { "mode": "open", "allow": [] },
  "apps": {
    "deny": ["com.apple.loginwindow", "com.apple.SecurityAgent", "..."],
    "allow": [],
    "approval": "none",
    "approved": []
  },
  "limits": {
    "maxNodes": 6000, "maxChildren": 400, "maxDepth": 48,
    "maxLines": 800, "maxChars": 40000, "screenshotMaxEdge": 1280, "screenshotScale": 1.0
  },
  "input": {
    "foregroundFallback": false,
    "autosubmitSearchFields": true,
    "autoScrollToVisible": true,
    "waitForSettle": true
  },
  "ui": {
    "visualIndicator": true,
    "escToAbort": true,
    "detectUserIntervention": true
  }
}
```

- **Caller policy (`callers`)**: Defaults to `"open"` for any same-user process (enforced via `0700` socket dir + `getpeereid`). Switch to `"allowlist"` with `freesky callers mode allowlist` and allow specific app bundles or executables (never generic shells like `/bin/zsh` or `node`).
- **App policy & approvals (`apps`)**: Blocks login windows, `SecurityAgent`, `LocalAuthentication.UIAgent`, screen savers, Keychain, Apple Passwords, FreeSky itself, and major password managers before launch. Set `apps.approval` to `"prompt"` (`freesky apps approval prompt`) for interactive Allow-Session / Always-Allow / Deny dialogs.
- **Environment overrides**: `FREESKY_HOME`, `FREESKY_CONFIG`, and `FREESKY_BIN` (used by the JS SDK and test isolation).
- **Known boundaries**: Apps that ignore synthetic background events (some Electron/Qt/Java views) or live exclusively on another Space require `foreground: true`.

---

## Components & verification

| Path | Description |
| --- | --- |
| [`Sources/`](./Sources) | Native Swift CLI, stdio MCP server, AX/capture engine, background input/focus/WindowServer SPI, menu bar app, and target-window cursor |
| [`sdk/js/`](./sdk/js) | Zero-dependency `@oai/sky`-compatible JavaScript & TypeScript SDK |
| [`skills/freesky/SKILL.md`](./skills/freesky/SKILL.md) | Universal Agent Skill for MCP, JS SDK, and CLI workflows |
| [`Packaging/`](./Packaging) | `Info.plist` bundle manifest and procedural app icon generator |
| [`scripts/`](./scripts) | Build, install, code-signing identity, E2E, MCP, SDK, and focus-hold test scripts |
| [`tests/fixture/`](./tests/fixture) | Native AppKit fixture app used by the E2E verification suite |

```sh
scripts/build.sh                                      # Build build/FreeSky.app
build/FreeSky.app/Contents/MacOS/freesky selftest     # Permission-free unit tests
node --test tests/sdk.test.mjs                        # Test the SDK with a local JSON-RPC fixture
node scripts/verify-sdk.mjs                           # Verify JS SDK against installed FreeSky
scripts/verify-e2e.sh [--as-app] [--foreground] [--allow-permission-denial] [--oracle]
scripts/verify-hold.sh [--no-build] [--check]         # Focus-steal verification (requires 90s idle input)
```

### Acknowledgments

Accessibility reading, window matching, and ScreenCaptureKit patterns were inspired by [REA](https://github.com/morluto/rea) (MIT). Background event synthesis, synthetic activation/settle rules, cross-process panel routing, and focus-steal prevention were independently reimplemented in Swift based on behavioral analysis of macOS Computer Use without copying or depending on any third-party binaries.
