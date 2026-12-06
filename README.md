# FreeSky

让本机的**任意 agent**（Claude Code、Cursor、Windsurf、Codex、Antigravity、Claude Desktop、ZCode 以及任意自定义脚本）都能像 Codex 的 Computer Use 那样操作 macOS 应用：读辅助功能树、给窗口截图、后台或前台点击与输入。一个原生 Swift 应用，同时提供 **MCP（stdio）服务端**、**命令行 CLI** 和 **菜单栏状态 App** 三种入口。

接口语义对齐 Codex（工具名、参数、错误码），但实现完全独立：不依赖 OpenAI 的任何二进制，也不修改它们。默认对本机当前用户的任意 agent 开放（`callers.mode = "open"`），同时也支持按需切回白名单模式。

## 它怎么工作

```
任意 MCP Agent ──MCP stdio──▶ freesky mcp ──┐
脚本 / CLI     ──命令行────▶ freesky <命令> ─┴─▶ 调用方策略 → App 策略 ┬─▶ 本进程有权限：直接执行
                                                                     └─▶ 没有：转交给 FreeSky 独立实例
双击 FreeSky.app / freesky ui ──▶ 统一菜单栏 App（内置独立实例 + 实时被控状态 + Esc 中断 + 策略/审批/指示开关）
```

macOS 判定隐私权限时，看的是**启动这个程序的宿主 App**（终端启动按终端判，IDE 启动按 IDE 判）。FreeSky 绕开了这一点：当本进程缺少权限时，它会通过 LaunchServices 把自己当作独立 App（`FreeSky.app`）在后台启动一个独立实例，macOS 按 **FreeSky 自己的授权**来判它，再将请求转交过去。因此你只需给 **FreeSky** 授权一次，任何 agent 宿主或终端都无需单独授权。若已打开 FreeSky 菜单栏 App，它会直接内嵌承载该独立实例，点击 `FreeSky.app` 不会与无头 CLI / `freesky mcp` 冲突。

独立实例按需启动，闲置 5 分钟自动退出（内嵌在菜单栏 App 时随菜单栏常驻），不安装常驻系统服务；需要立刻结束时运行 `freesky stop`（或在菜单栏点击停止）。它仅通过本人专用的本地 Unix 套接字（`0700` 目录 + `getpeereid` 同用户校验）接收请求，并在每次请求时热加载 `config.json`。更新并重装 FreeSky 之后，正在运行的 MCP 会话会自动检测新构建并切换到新版独立实例，无需重启会话。

- **观察（`get_app_state`）**：
  - 返回带编号的辅助功能文本（自动合并当前打开的弹出菜单 `AXMenu`、Sheet 与 Popover，可直接按 `element_index` 点击）、去除了窗口阴影的**多窗合成截图**（自动叠加附着在主窗上的 popover / sheet / 弹出菜单）和窗口列表；CLI 使用 `state --text` 时若应用有多个窗口，会自动在首行附带紧凑的 `# windows: [id] "标题" (active), …` 摘要。
  - **结构化 AX 树增量 Diff 与 URL 压缩**：MCP 模式下对同一窗口的连续观察默认按结构身份计算紧凑差异（`~` 修改、`+` 新增、`- [N..M]` 移除区间，结果含 `diff: true`），插入行不会导致整树失配；超长 URL 会自动渐进压缩以节省上下文 Token；传 `disable_diff: true`（或 CLI 默认 / `--no-diff`）可获取完整树。
  - **事件驱动 UI 稳定等待**：`return_state: true` 或传 `wait_for_settle: true`（CLI `--settle`）时通过 `AXObserver` 监听界面变更通知并去抖等待收敛（不可用时平滑回退到指纹/忙碌检测）。
  - **应用专属提示（`<app_specific_instructions>`）**：在会话中首次观察常见应用（如 iTerm2、Safari、Chrome、Arc、Slack、Notion、Apple Music、Numbers、Clock、Spotify）时自动附带精炼操作提示。
  - 编号来自当次观察，按下标操作时会核对元素签名（含 `AXDescription`），界面变化时返回 `staleElementIndex` 提示重新观察。
- **动作**：
  - 按下标或截图坐标点击（支持 `--key`/`key` 按住修饰键或任意键、`--duration`/`duration` 长按、`l`/`r`/`m` 简写；按下标点击时自动通过点击点命中校验选出可点击坐标；显式传 `--foreground` 即使走 `AXPress` 也会先切前台）、拖拽、滚动（支持浮点页数如 `0.5` 及 `u`/`d`/`l`/`r` 简写）、输入文字、按键（完整支持 xdotool 与 Codex/X11 键名如 `Control_L+a`、`Super_L+d` 及 `duration` 长按）、粘贴（串行防并发冲突，支持 `text` / `md` Markdown 富文本 / `html` 并完整恢复剪贴板）、直接设值（写入前自动聚焦，搜索框与浏览器地址栏默认自动提交并等待界面稳定，可用 `submit: false` / `--no-submit` 关闭）、按前缀/后缀精确选中文本（必要时先滚入可见）、调用次级辅助功能动作（含 `AXShowMenu`）。
  - **视口外元素自动滚入可见**：按下标操作位于滚动区视口外的元素时，自动调用 `AXScrollToVisible` / `AXScrollToShowDescendant` 并按容器区域轮询确认滚入可见后再定位（可由 `input.autoScrollToVisible` 控制）。
- **读不到树时**：对 Electron/Chromium/Spotify/Excel/Arc/Dia 等延迟建树的应用，FreeSky 会自动触发 `AXManualAccessibility` 与 `AXEnhancedUserInterface`；仍读不到时返回窗口列表、AX 错误详情并建议传 `foreground: true`。
- **后台投递不抢焦点、不弹窗**：
  - 能用辅助功能动作（`AXPress`、直接设值、设焦点）的直接执行，App 在后台即生效。
  - **支持被遮挡后台窗口投递**：后台点击/拖拽/滚动通过 `AXApplication` 命中目标进程内元素时，即使目标窗口位于用户当前窗口之后，也会直接向目标进程与窗口投递事件，不再误报 `pointCovered`；仅当坐标无对应进程内 AX 元素且窗口被其他应用遮挡（或最小化/在另一空间）时才拒绝并返回 `pointCovered`（注明 `covering_app`）。
  - **持续 Z-Order 守护与无闪烁合成激活**：在后台保持激活期间，通过 `CGSDisableUpdate` / `CGSReenableUpdate` 瞬时冻结窗口合成并配合持续运行的 `WindowOrderingObserver`（监听窗口层级变动与新弹窗/菜单创建），立即用 `AXRaise` 将用户前台窗口保持在最前，防止后台目标窗口在键盘或点击操作期间弹到前台。
  - **后台弹出菜单防关闭抑制**：后台点击弹出菜单按钮或调用 `AXShowMenu` 后自动安装按 PID 过滤的事件抑制，避免用户在其他 App 的鼠标操作意外关闭已打开的后台菜单。
  - **跨进程内容**（例如系统“打开/存储”面板）：按键与指针事件都会自动路由给实际绘制控件的宿主进程（结果含 `keys_sent_to_other_process` / `pointer_events_sent_to_other_process`）。
  - **焦点与防抢焦点**：按 Codex 规则在需要时向目标 App 发送合成激活状态并按会话保持（`focus: "active" | "held"`），同时通过 `FocusStealPreventer` 防止后台操作期间意外抢走用户的键盘焦点；点击前等待前台窗口与手势安定（超限报 `focusNotSettled`）。
- **安全护栏与非侵入式光标反馈**：
  - **对齐 Codex 的目标窗口级光标指示**：彻底取消会遮挡用户前台 App 的浮动蓝色边框；仅在操作预检通过且目标窗口位于当前空间时，在目标窗口自身层级（`order(.above, relativeTo: targetWindowId)`）展示点击穿透、不进入截图的柔和光标微光——当目标窗口被用户当前应用遮挡时完全不可见，绝不打扰用户工作。
  - **全局 `Esc` 紧急中断与用户干预检测**：操作期间按 `Esc` 立即中止动作并释放焦点，返回 `userStoppedSession`；若用户在后台受控期间手动点击/键入目标 App，经防抖确认后自动让出控制并返回 `userIntervened`（下次 `get_app_state` 恢复）。
  - **逐 App 交互式审批**：通过 `freesky apps approval prompt` 或菜单栏开启后，首次控制任意 App 时弹出“允许本次会话 / 始终允许 / 拒绝”确认框（始终允许写入 `apps.approved`，不影响 `apps.allow`；拒绝返回 `appApprovalDenied`）。
- **前台模式（`foreground: true`）**：对不响应后台事件的应用可显式传 `foreground: true`（或在配置中设 `input.foregroundFallback: true`）。切到前台并确认落点属于目标 App 后再发事件；被其他 App 抢走前台时立即停止并报 `foregroundUnavailable`。

## 安装

需要 macOS 14 或更新版本，以及 Xcode Command Line Tools（`xcrun swiftc`）。安装到 `/Applications` 需要写权限；无权限时自动安装到 `~/Applications`。

```sh
scripts/build.sh       # 编译生成 build/FreeSky.app
scripts/install.sh     # 安装到 /Applications/FreeSky.app，并链接 ~/.local/bin/freesky
freesky doctor         # 检查权限与环境
```

**免去每次重编译后重新授权**：`build.sh` 默认使用 ad-hoc 签名，重编译后签名变化会导致 macOS 重置权限。创建一个固定的本机代码签名证书即可在重编译/重装后保留授权：

```sh
scripts/make-signing-identity.sh   # 在登录钥匙串创建 "FreeSky Local Signing" 证书并记录到 .signing-identity
```

## 第一次使用

macOS 的两项隐私权限必须由用户亲手开启：

1. **打开 FreeSky 菜单栏 App**（双击 `/Applications/FreeSky.app` 或运行 `freesky ui`），或运行 `freesky doctor --request-accessibility`。
2. 在 **系统设置 › 隐私与安全性 › 辅助功能**（macOS 27 中称为 **设备控制和数据访问**）中点击 `+`，添加并勾选 `FreeSky.app`。
3. 在 **系统设置 › 隐私与安全性 › 录屏与系统录音** 中添加并勾选 `FreeSky.app`（不开启也能用，但没有截图）。
4. 运行 `freesky doctor` 确认 `accessibility: true`、`screen_recording: true` 且 `readable: true`。

## 接入任意 Agent（MCP）

FreeSky 的 MCP 服务命令统一为：

```
/Applications/FreeSky.app/Contents/MacOS/freesky mcp
```

默认 `callers.mode` 为 `"open"`，配好即用，不限制任何 agent。也可在菜单栏 App 中一键复制 MCP 配置。

### Claude Code

```sh
claude mcp add freesky -- /Applications/FreeSky.app/Contents/MacOS/freesky mcp
```

### Claude Desktop

写入 `~/Library/Application Support/Claude/claude_desktop_config.json`：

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

### Cursor

写入 `~/.cursor/mcp.json`（或项目 `.cursor/mcp.json`）：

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

### Windsurf

写入 `~/.codeium/windsurf/mcp_config.json`：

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

### Codex CLI

```sh
codex mcp add freesky -- /Applications/FreeSky.app/Contents/MacOS/freesky mcp
```

或写入 `~/.codex/config.toml`：

```toml
[mcp_servers.freesky]
command = "/Applications/FreeSky.app/Contents/MacOS/freesky"
args = ["mcp"]
```

### Antigravity / 通用 MCP 客户端

在 MCP 配置文件中添加标准 stdio server：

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

### ZCode

写入 `~/.zcode/cli/config.json`：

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

### 提供的 MCP 工具

`list_apps`、`get_app_state`、`click`、`drag`、`scroll`、`type_text`、`press_key`、`paste`、`set_value`、`select_text`、`perform_secondary_action`。

- 所有动作工具均支持 `return_state: true`，在动作完成后自动等待 UI 稳定（`wait_for_settle: true`）并附带最新界面增量 Diff 与多窗合成截图，省去一次往返（若动作导致窗口关闭，会附带 `return_state_error` 而不会误报动作失败）。
- `list_apps` 默认列出所有应用（运行中排在最前，含 `display_name` 与 `is_running`，可传 `include_installed: false` 仅看运行中 App）。
- `list_apps` 和 `get_app_state` 声明了 MCP `annotations.readOnlyHint: true`，方便支持只读自动放行的 agent 客户端免确认观察界面。

### Agent Skill 与 `@oai/sky` 兼容 JS SDK

仓库还自带了通用 **Agent Skill** 和零依赖的 **JavaScript SDK**（参考 Codex 的 `node_repl + @oai/sky` 模式，适合在支持代码执行的 agent 里一次性串联多步操作）：

- **安装通用 Skill**（`skills/freesky/SKILL.md`，适用于 Claude Code、Codex、Cursor、Antigravity 等）：
  ```sh
  mkdir -p ~/.agents/skills/freesky
  ln -sf "$(pwd)/skills/freesky/SKILL.md" ~/.agents/skills/freesky/SKILL.md
  ```
- **JS / TypeScript SDK**（`sdk/js/freesky.mjs` + `sdk/js/freesky.d.ts`，底层拉起 `freesky mcp`）：
  ```js
  import { sky } from "./sdk/js/freesky.mjs";

  const apps = await sky.list_apps();
  const state = await sky.get_app_state({ app: "com.apple.calculator" });
  await sky.type_text({ app: "com.apple.calculator", text: "12+3=", return_state: true });
  await sky.close();
  ```

## 命令行（CLI）

任何脚本、Shell、Python/Node agent 都可以直接调用 CLI：

```sh
# 诊断与管理
freesky doctor [--request-accessibility] [--request-screen-recording] [--pretty]
freesky ui                                   # 启动菜单栏状态面板
freesky stop                                 # 立刻结束后台独立实例
freesky config [--pretty]                    # 查看配置文件路径与内容
freesky callers                              # 查看当前调用方策略与进程链
freesky callers mode open|allowlist          # 切换开放模式 / 白名单模式
freesky callers allow|deny <bundle id|路径>   # 在白名单模式下增删放行项
freesky apps approval prompt|none            # 开启 / 关闭逐 App 交互式审批弹窗

# 观察
freesky apps [--all]                         # 运行中的 App（--all 含全部已安装 App）
freesky state --app <id> [--window N] [--no-screenshot] [--no-launch] [--foreground] [--text] [--diff|--no-diff] [--settle]

# 操作（均需 --app，可选 --foreground / --pretty）
freesky click --app <id> [--index N | --x X --y Y] [--button left|right|middle] [--count 1-3] [--modifiers super] [--key K] [--duration S]
freesky drag --app <id> [--index N | --x X --y Y] --to-x X --to-y Y
freesky scroll --app <id> [--index N | --x X --y Y] --direction up|down|left|right [--pages N] [--lines N]
freesky type --app <id> --text "..." [--index N]
freesky press --app <id> --key super+c [--duration S] [--index N]
freesky paste --app <id> --text "..." [--format text|md|html] [--index N]
freesky set-value --app <id> --index N --value "..." [--submit|--no-submit]
freesky select-text --app <id> --index N --text "..." [--prefix ..] [--suffix ..] [--selection-type text|cursor_before|cursor_after]
freesky perform-action --app <id> --index N --action AXShowMenu

# 服务端与测试
freesky mcp                                  # 启动 MCP stdio 服务端
freesky selftest                             # 运行不依赖系统权限的自测
freesky help | version
```

`<id>` 可填 bundle identifier、本地化 App 名、英文原名（如 `"系统设置"` 或 `"System Settings"`）或 `.app` 路径。所有命令输出单行 JSON（加 `--pretty` 格式化），失败退出码为 `1` 并返回 `{"ok": false, "error": {"code": ..., "message": ...}}`。

错误码：`callerNotAllowed`、`appNotAllowed`、`appApprovalDenied`、`permissionsNotGranted`（`permission` 区分 `accessibility` / `screen_recording`）、`screenLocked`、`invalidApp`、`invalidArgument`、`snapshotRequired`、`staleElementIndex`、`actionFailed`、`foregroundUnavailable`、`pointCovered`、`focusNotSettled`、`userStoppedSession`、`userIntervened`、`accessibilityError`、`captureFailed`、`windowNotFound`、`noWindow`、`configurationInvalid`、`unknownCommand`、`workerUnavailable`、`internalError`。

## 安全模型与配置

配置文件位于 `~/Library/Application Support/FreeSky/config.json`（目录权限 `0700`，文件权限 `0600`），首次运行自动生成：

```json
{
  "callers": { "mode": "open", "allow": [] },
  "apps": {
    "deny": ["com.apple.loginwindow", "com.apple.SecurityAgent", "…"],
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

- **调用方策略（`callers`）**：
  - 默认 `mode: "open"`，允许当前 macOS 用户的任意 agent 与脚本调用（后台套接字通过 `0700` 目录权限与 `getpeereid` 仅限同一用户连接）。
  - 如需限制只允许特定宿主调用，运行 `freesky callers mode allowlist` 并用 `freesky callers allow <bundle id 或可执行文件路径>` 添加（或在菜单栏 App 中切换）。注意：不要把 `/bin/zsh`、`node` 这类通用解释器加入白名单。
- **App 策略与逐 App 审批（`apps`）**：
  - 默认拒绝登录窗口、`SecurityAgent`、`LocalAuthentication.UIAgent`、屏保、钥匙串、Apple Passwords、FreeSky 自身以及常见密码管理器（1Password、Bitwarden、Proton 等），且在启动目标 App **之前**即拦截。
  - `apps.allow` 非空时仅允许操作列出的 App。
  - 将 `apps.approval` 设为 `"prompt"`（或执行 `freesky apps approval prompt`）可开启逐 App 交互式审批弹窗；用户点击“始终允许”会写入 `apps.approved`，不会把 `apps.allow` 变成严格白名单。
- **隐私边界**：不读取任何第三方 agent 的会话记录，不上传任何数据，所有截图、快照与临时活动状态保存在本机 `0700` 目录内并自动清理旧缓存。
- 环境变量 `FREESKY_HOME`、`FREESKY_CONFIG` 可覆盖配置与缓存路径（测试脚本用它们做隔离）。

## 已知限制

- **部分非原生工具包 App**（部分 Electron/Chromium、Qt、Java 应用）或自定义视图可能忽略后台事件，此时传 `foreground: true`（或启用 `input.foregroundFallback: true`）即可切到前台操作。
- **前台模式要求目标 App 能留在前台**：若有全局常驻浮层/截图工具抢占前台，切前台会报 `foregroundUnavailable` 而不发送任何事件。
- **位于其他空间（Space）的窗口**：当目标 App 的窗口全在未显示的全屏空间或另一桌面时，辅助功能可能读不到窗口，可传 `foreground: true` 切出后再观察。
- **不响应 `AXScrollToVisible` 的自定义滚动视图**：若目标 App 的自定义列表未实现 `AXScrollToVisible` / `AXScrollToShowDescendant`，自动滚动仍可能报 `actionFailed`，此时请先 `scroll` 再重新 `get_app_state`。

## 开发与验证

```sh
scripts/build.sh                                      # 编译 build/FreeSky.app
build/FreeSky.app/Contents/MacOS/freesky selftest     # 运行免权限单元测试
node scripts/verify-sdk.mjs                           # 验证 @oai/sky 兼容 JS SDK（连接已安装 FreeSky）
scripts/verify-e2e.sh [--as-app] [--foreground] [--allow-permission-denial] [--oracle]
scripts/verify-hold.sh [--no-build] [--check]         # 针对 WindowServer 的防抢焦点实测（需键鼠空闲 90s）
```

源码结构（`Sources/`）：

- `main.swift`：进程入口、AX 超时初始化、无头/GUI 启动路由（不污染 LaunchServices）、后台队列 `SIGTERM`/`SIGINT` 优雅退出
- `MenuBarApp.swift`：统一菜单栏 App（内嵌 Worker、实时被控状态、Esc 一键中断、权限/策略/审批/浮层开关、复制 MCP 配置）
- `Overlay.swift`：点击穿透且不进截图的目标窗口级光标微光指示（严格按目标窗口层级定位，无全局浮动边框）
- `Approval.swift`：逐 App 交互式审批弹窗（`Allow This Session` / `Always Allow` / `Deny`）
- `Cli.swift`、`Mcp.swift`：CLI（含多窗 `--text` 摘要头）与 MCP（stdio JSON-RPC 2.0，含 `<app_specific_instructions>`）两个入口，共用 `Commands.swift`
- `Commands.swift`：所有观察与动作命令的编排、开放菜单/Popover 合并、事件驱动 UI 稳定等待、自动滚入视口、应用专属提示、策略与审批校验及 `doctor` 诊断
- `Worker.swift`：独立实例与内嵌 Worker IPC（`freesky serve` / `startEmbedded`）、Unix 套接字、`flock` 启动锁与自动热升级
- `Callers.swift`：祖先进程链解析与调用方白名单匹配
- `Input.swift`、`AppFocus.swift`、`SynthesizedEvent.swift`、`Pointer.swift`、`KeyTranslation.swift`：后台/前台事件合成（含遮挡后台窗口的进程内 AX 投递）、`CGSDisableUpdate` 无闪烁合成激活、持续 `WindowOrderingObserver` 层级守护、Codex/X11 键名与长按、串行 Markdown 粘贴、键盘布局映射、跨进程路由、菜单防关闭事件抑制、防抢焦点（`FocusStealPreventer`）及全局 `Esc` 中断/用户干预守护（`SessionGuard`）
- `Ax.swift`、`Apps.swift`、`TextRenderer.swift`、`Snapshot.swift`、`Capture.swift`：辅助功能树遍历（含开放菜单/Sheet/Popover）、点击点命中校验、自动滚入视口、`AXObserver` 事件驱动稳定等待、窗口层级与空间检查、结构化增量 Diff 与 URL 压缩渲染、元素签名解析与 ScreenCaptureKit 多窗合成截图
- `Model.swift`：配置模型（含 `UiConfig`、`ActivityState`）、`ErrorCode`、私有目录权限与错误定义
- `SelfTest.swift`、`SelfTestParts.swift`：免权限单元测试套件
- `Packaging/`：`Info.plist` 与构建期图标生成器 `Icon.swift`

## 来源

辅助功能读取、窗口匹配与 ScreenCaptureKit 截图的思路参考了 [REA](https://github.com/morluto/rea)（MIT）；后台事件投递、合成激活保持、`WindowOrderingObserver` / `CGSDisableUpdate` 防弹窗、跨进程路由（存储面板等）、目标窗口级光标指示以及防抢焦点规则参考了对 Codex Computer Use 的公开行为分析并完全独立用 Swift 重新实现，不依赖或复制任何 OpenAI 二进制与代码。
