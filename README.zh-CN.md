<div align="center">
  <h1>FreeSky</h1>
  <p><a href="./README.md">English</a> | 简体中文</p>
  <p><strong>不限制 Agent 的 macOS 后台 Computer Use 应用。</strong><br>让任意 MCP 客户端、编码 Agent、JS 运行时或 Shell 脚本都能读取辅助功能树、拍摄无阴影多窗截图，并在后台不抢焦点地完成点击与键鼠自动化。</p>
  <p>
    <a href="#快速开始"><img src="https://img.shields.io/badge/macOS-14%2B-0ea5e9" alt="macOS 14+"></a>
    <a href="#组件与验证"><img src="https://img.shields.io/badge/Swift-5-f05138" alt="Swift 5"></a>
    <a href="#接入任意-agent"><img src="https://img.shields.io/badge/MCP-stdio-10b981" alt="MCP stdio"></a>
    <a href="#sdk-与-skill"><img src="https://img.shields.io/badge/CLI%20%26%20JS%20SDK-ready-6366f1" alt="CLI & JS SDK"></a>
  </p>
</div>

FreeSky 以单一原生 Swift 应用提供对齐 Codex 语义的 11 个窗口操作能力（`list_apps`、`get_app_state`、`click`、`drag`、`scroll`、`type_text`、`press_key`、`paste`、`set_value`、`select_text`、`perform_secondary_action`），完全独立实现，不依赖任何 OpenAI 二进制。默认对当前 macOS 用户的全部本地 Agent 开放（`callers.mode = "open"`），同时支持按需切换白名单与逐 App 交互式审批。

---

## 选择使用方式

| 接入方式 | 适用场景 | 入口 | 文档 |
| --- | --- | --- | --- |
| **MCP 服务端** | Claude Code、Cursor、Windsurf、Codex CLI、Antigravity、ZCode | `freesky mcp` | [接入 MCP](#mcp-服务端) |
| **JS / TS SDK** | Node 脚本与 Code Mode REPL（兼容 `@oai/sky`） | `sdk/js/freesky.mjs` | [使用 JS SDK](#javascript-sdk) |
| **原生 CLI** | Shell 脚本、CI 验证与终端快速控制 | `freesky <command>` | [CLI 参考](#cli-参考) |
| **菜单栏 App** | 一键授权引导、实时被控状态、`Esc` 急停、策略开关 | `FreeSky.app` / `freesky ui` | [快速开始](#快速开始) |

- **首次使用？** 按 [快速开始](#快速开始) 编译安装后，两分钟内即可在后台驱动系统计算器。
- **想让 Agent 少走弯路？** 安装通用 [Agent Skill](./skills/freesky/SKILL.md)，引导模型遵守“观察—操作—验证”最佳实践。

---

## 快速开始

需要 **macOS 14+** 与 Xcode 命令行工具（`xcrun swiftc`）。

```sh
scripts/build.sh       # 编译生成 build/FreeSky.app
scripts/install.sh     # 安装到 /Applications/FreeSky.app，并软链 ~/.local/bin/freesky
freesky doctor         # 检查系统权限与可读性
```

> [!NOTE]
> 对 `/Applications` 有写权限时安装至 `/Applications/FreeSky.app`，否则自动安装至 `~/Applications/FreeSky.app`。

### 一次性授予 macOS 权限

macOS 判定辅助功能与录屏权限时看的是**发起启动的宿主应用**（例如终端或 IDE）。FreeSky 通过独立的 `/Applications/FreeSky.app` 隔离权限：当无权限的调用方运行 `freesky` 时，请求会经由本人专用的本地套接字转交给 `FreeSky.app` 执行。因此你只需给 **FreeSky** 授权一次，所有 Agent 宿主与终端都能开箱即用。

1. 打开 **FreeSky**（运行 `open -a FreeSky` 或 `freesky ui`），或执行 `freesky doctor --request-accessibility`。
2. 在 **系统设置 › 隐私与安全性 › 辅助功能**（macOS 27 中称为 **设备控制和数据访问**）中添加并勾选 `FreeSky.app`。
3. 在 **系统设置 › 隐私与安全性 › 录屏与系统录音** 中添加并勾选 `FreeSky.app`（可选，用于获取窗口截图）。
4. 运行 `freesky doctor`，确认 `accessibility: true`、`screen_recording: true` 且 `readable: true`。

### 第一个实测结果

在终端保持前台不动的情况下，全程在后台操作计算器：

```sh
freesky state --app com.apple.calculator --no-screenshot --text
freesky type  --app com.apple.calculator --text "12+3="
freesky state --app com.apple.calculator --no-screenshot --text
```

你会看到显示栏元素已变为 `15`，而你的终端窗口全程未失焦、未弹到最前。

<details>
<summary>避免每次重编译都要重新授权（本机固定签名证书）</summary>

`scripts/build.sh` 默认使用 ad-hoc 签名，每次重编译后签名变化会导致 macOS 重置权限。创建一次本机代码签名证书并写入 `.signing-identity`（已加入 `.gitignore`），后续重编译、重装即可自动保留权限：

```sh
scripts/make-signing-identity.sh   # 在登录钥匙串创建 "FreeSky Local Signing" 证书
```

</details>

---

## 接入任意 Agent

### MCP 服务端

FreeSky 内置标准 JSON-RPC 2.0 stdio MCP 服务：

```text
/Applications/FreeSky.app/Contents/MacOS/freesky mcp
```

默认 `callers.mode` 为 `"open"`，当前用户下的任意 MCP 客户端配好即可直接调用，也可直接在菜单栏 App 中一键复制配置。

**Claude Code**

```sh
claude mcp add freesky -- /Applications/FreeSky.app/Contents/MacOS/freesky mcp
```

**Codex CLI**

```sh
codex mcp add freesky -- /Applications/FreeSky.app/Contents/MacOS/freesky mcp
```

**Cursor、Claude Desktop、Windsurf、Antigravity 及通用 MCP 客户端**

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
<summary>各客户端配置文件路径与 ZCode 格式</summary>

- **Claude Desktop**：`~/Library/Application Support/Claude/claude_desktop_config.json`
- **Cursor**：`~/.cursor/mcp.json`（或项目内 `.cursor/mcp.json`）
- **Windsurf**：`~/.codeium/windsurf/mcp_config.json`
- **Codex CLI（`~/.codex/config.toml`）**：
  ```toml
  [mcp_servers.freesky]
  command = "/Applications/FreeSky.app/Contents/MacOS/freesky"
  args = ["mcp"]
  ```
- **ZCode（`~/.zcode/cli/config.json`）**：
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

#### 提供的 MCP 工具（11 个）

| 工具名 | 用途 | 主要参数 |
| --- | --- | --- |
| `list_apps` | 列出应用（运行中排前，含 `id`、`display_name`、`is_running`） | `include_installed`（默认 `true`） |
| `get_app_state` | 读取带编号 AX 树（默认结构化增量 Diff）+ 合成 PNG + 窗口列表 | `app`、`window_id`、`screenshot`、`launch`、`foreground`、`disable_diff`、`wait_for_settle` |
| `click` | 按元素下标或截图坐标点击 | `app`、`element_index`、`x`、`y`、`mouse_button`、`click_count`、`modifiers`、`key`、`duration`、`foreground`、`return_state` |
| `drag` | 从元素中心或 `(from_x, from_y)` 拖拽至 `(to_x, to_y)` | `app`、`element_index`、`from_x`、`from_y`、`to_x`、`to_y`、`foreground`、`return_state` |
| `scroll` | 在元素、指定坐标或窗口中心滚动 | `app`、`direction`（`up`/`down`/`left`/`right`/`u`/`d`/`l`/`r`）、`pages`（浮点）、`lines`、`foreground`、`return_state` |
| `type_text` | 输入文字（按当前键盘布局合成按键，非布局字符走 Unicode） | `app`、`text`、`element_index`、`foreground`、`return_state` |
| `press_key` | 按下 xdotool / Codex 风格键名（如 `super+c`、`Control_L+a`） | `app`、`key`、`element_index`、`duration`、`foreground`、`return_state` |
| `paste` | 粘贴 `text`、Markdown 富文本（`md`）或 `html` 并恢复原剪贴板 | `app`、`text`、`format`、`element_index`、`foreground`、`return_state` |
| `set_value` | 直接设值，支持搜索框与浏览器地址栏自动提交 | `app`、`element_index`、`value`、`submit`、`return_state` |
| `select_text` | 精确选中文本或在匹配词前后放置光标 | `app`、`element_index`、`text`、`prefix`、`suffix`、`selection_type`、`return_state` |
| `perform_secondary_action` | 触发 `Secondary Actions` 中列出的次级 AX 动作（如 `AXShowMenu`） | `app`、`element_index`、`action`、`return_state` |

- `list_apps` 与 `get_app_state` 均声明了 `annotations.readOnlyHint: true`。
- 所有动作工具均支持 `return_state: true`，在动作完成后自动等待界面稳定并附带最新增量 Diff 与截图，省去一次往返（若动作导致窗口关闭，会返回 `return_state_error` 而不会误判动作失败）。

---

### SDK 与 Skill

#### JavaScript SDK

零依赖 ESM 客户端（[`sdk/js/freesky.mjs`](./sdk/js/freesky.mjs)、[`sdk/js/freesky.d.ts`](./sdk/js/freesky.d.ts)），接口与 Codex 的 `@oai/sky` 兼容（`target: "mac"`）：

```js
import { sky } from "./sdk/js/freesky.mjs";

const apps = await sky.list_apps();
const state = await sky.get_app_state({ app: "com.apple.calculator" });
await sky.type_text({ app: "com.apple.calculator", text: "12+3=", return_state: true });
await sky.close();
```

#### Agent Skill

将 [`skills/freesky/SKILL.md`](./skills/freesky/SKILL.md) 软链到任意支持 Skill 的 Agent 目录（`~/.agents/skills/`、`~/.claude/skills/`、`~/.codex/skills/` 等）：

```sh
mkdir -p ~/.agents/skills/freesky
ln -sf "$(pwd)/skills/freesky/SKILL.md" ~/.agents/skills/freesky/SKILL.md
```

---

### CLI 参考

所有命令输出单行 JSON（加 `--pretty` 格式化），失败时退出码为 `1` 并返回 `{"ok": false, "error": {"code": ..., "message": ...}}`。`<id>` 支持 bundle ID、中文或英文应用名以及 `.app` 路径。

```sh
# 诊断与管理
freesky doctor [--request-accessibility] [--request-screen-recording] [--pretty]
freesky ui                                   # 启动菜单栏状态 App（内嵌独立实例）
freesky stop                                 # 立刻停止后台独立实例
freesky config [--pretty]                    # 查看配置文件路径与解析结果
freesky callers                              # 查看当前调用方策略、白名单与进程链
freesky callers mode open|allowlist          # 切换开放模式 / 白名单模式
freesky callers allow|deny <bundle id|路径>  # 增删调用方白名单
freesky apps approval prompt|none            # 开启 / 关闭逐 App 交互式审批弹窗

# 观察
freesky apps [--all]                         # 列出运行中应用（--all 含全部已安装应用）
freesky state --app <id> [--window N] [--no-screenshot] [--no-launch] [--foreground] [--text] [--diff|--no-diff] [--settle]

# 动作（均支持 --app、--foreground、--pretty）
freesky click --app <id> [--index N | --x X --y Y] [--button left|right|middle] [--count 1-3] [--modifiers super] [--key K] [--duration S]
freesky drag --app <id> [--index N | --x X --y Y] --to-x X --to-y Y
freesky scroll --app <id> [--index N | --x X --y Y] --direction up|down|left|right [--pages N] [--lines N]
freesky type --app <id> --text "..." [--index N]
freesky press --app <id> --key super+c [--duration S] [--index N]
freesky paste --app <id> --text "..." [--format text|md|html] [--index N]
freesky set-value --app <id> --index N --value "..." [--submit|--no-submit]
freesky select-text --app <id> --index N --text "..." [--prefix ..] [--suffix ..] [--selection-type text|cursor_before|cursor_after]
freesky perform-action --app <id> --index N --action AXShowMenu

# 服务与自测
freesky mcp                                  # 启动 stdio MCP 服务
freesky selftest                             # 运行免权限单元测试套件
freesky help | version
```

**错误码：**`callerNotAllowed`、`appNotAllowed`、`appApprovalDenied`、`permissionsNotGranted`、`screenLocked`、`invalidApp`、`invalidArgument`、`snapshotRequired`、`staleElementIndex`、`actionFailed`、`foregroundUnavailable`、`pointCovered`、`focusNotSettled`、`userStoppedSession`、`userIntervened`、`accessibilityError`、`captureFailed`、`windowNotFound`、`noWindow`、`configurationInvalid`、`unknownCommand`、`workerUnavailable`、`internalError`。

---

## 工作原理

```mermaid
flowchart LR
  Agent["MCP 客户端 / JS SDK"] -->|"stdio JSON-RPC"| Mcp["freesky mcp"]
  Script["CLI / Shell 脚本"] -->|"argv JSON"| Cli["freesky CLI"]
  Mcp --> Check["调用方与 App 策略校验"]
  Cli --> Check
  Check -->|"本进程已获 TCC 授权"| Local["直接执行"]
  Check -->|"缺少授权"| Worker["FreeSky.app 独立实例（0700 Unix 套接字）"]
  Menu["菜单栏 App（freesky ui）"] -->|"内嵌监听与实时状态"| Worker
```

- **权限隔离与无感热更新**：无权限宿主经由 `0700` 私有目录与 `getpeereid` 同用户校验的本地 Unix 套接字，将请求转交给已签名授权的 `FreeSky.app`（或内嵌在菜单栏 App 里的实例）执行。独立实例闲置 5 分钟自动退出；重装 `/Applications/FreeSky.app` 后，长连接 MCP 会话会自动检测新构建并切换，无需重启会话。
- **后台投递不抢焦点、不弹窗**：
  - **支持被遮挡后台窗口操作**：后台鼠标动作通过 `AXApplication` 命中目标进程内元素（`element(at:)`）后，直接向目标进程与窗口投递事件，不再因窗口被遮挡而误报 `pointCovered`（仅当坐标下无进程内 AX 元素且被其他窗口遮挡或位于另一空间时才拒绝）。
  - **持续 Z-Order 守护与无闪烁合成激活**：在合成激活与稳定等待（`enforce()` + `settle()`）期间通过 `CGSDisableUpdate` / `CGSReenableUpdate` 冻结窗口合成，并由持续运行的 `WindowOrderingObserver`（SkyLight `808` 事件 + AX 窗口/弹窗/菜单通知 + 动作后层级复检）即时以 `AXRaise` 保持用户前台窗口在最前，同时避免连续键盘操作重复点击标题栏。
  - **防抢键盘与菜单保护**：`FocusStealPreventer`（`CPSGetKeyFocusProcess` / `CPSReleaseKeyFocusWithID`）防止后台操作夺走用户键盘焦点；后台点击弹出菜单或触发 `AXShowMenu` 后会自动安装按 PID 过滤的鼠标事件抑制，避免外部鼠标点击误关菜单。
  - **跨进程面板路由**：系统“打开/存储”面板中的控件自动将鼠标与按键路由至实际宿主进程（结果附带 `pointer_events_sent_to_other_process` / `keys_sent_to_other_process`）。
- **高信噪比观察**：
  - **菜单合并与多窗无阴影截图**：自动将打开的 `AXMenu`、`AXSheet` 和 `AXPopover` 纳入带编号的 AX 树，`ScreenCaptureKit` 自动去阴影并叠加关联附着窗口（`SLSCopyAssociatedWindows`），`state --text` 在多窗口时首行附带 `# windows:` 摘要。
  - **增量 Diff 与智能等待**：结构化 LCS 增量 Diff（`diff: true`）在上下插入行后仍保持稳定，`URLShortener` 自动裁剪超长链接，`AXObserver` 驱动的 `wait_for_settle` 等待界面收敛，`AXScrollToVisible` 自动将视口外控件滚入可见，首次观察常见应用（iTerm2、Safari、Chrome、Arc、Slack、Notion、Music、Numbers、Clock、Spotify）时附带 `<app_specific_instructions>`。
- **非侵入式安全护栏**：
  - **目标窗口级柔光光标**：取消覆盖全局屏幕的浮动蓝框，仅在目标窗口自身层级（`order(.above, relativeTo: targetWindowId)`）绘制点击穿透且不进入截图（`sharingType = .none`）的柔和光标——目标窗口在后台被遮挡时完全不可见。
  - **全局 `Esc` 急停与人工接管检测**：执行期间按 `Esc` 立即中止（`userStoppedSession`）；用户在后台操控期间手动点击或输入目标应用时自动让出控制并返回 `userIntervened`，直到下一次 `get_app_state` 恢复。

---

## 配置与安全边界

配置文件位于 `~/Library/Application Support/FreeSky/config.json`（目录权限 `0700`，文件权限 `0600`），每次请求实时热加载：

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

- **调用方策略（`callers`）**：默认 `"open"`，允许当前用户的所有进程通过 `0700` 本地套接字调用。若需收紧，运行 `freesky callers mode allowlist` 并只放行具体宿主应用（切勿将 `/bin/zsh`、`node` 等通用解释器加入白名单）。
- **App 策略与审批（`apps`）**：在启动目标 App 前即拦截登录窗口、`SecurityAgent`、`LocalAuthentication.UIAgent`、屏保、钥匙串、Apple Passwords、FreeSky 自身及常见密码管理器。执行 `freesky apps approval prompt` 可开启每次控制前的交互式审批（“始终允许”写入 `apps.approved`）。
- **环境变量**：支持 `FREESKY_HOME`、`FREESKY_CONFIG` 与 `FREESKY_BIN`（供 JS SDK 与测试隔离使用）。
- **已知边界**：少数忽略后台合成事件的非原生界面（部分 Electron/Qt/Java 视图）或完全位于其他空间（Space）的窗口，可显式传 `foreground: true` 切到前台操作。

---

## 组件与验证

| 路径 | 说明 |
| --- | --- |
| [`Sources/`](./Sources) | 原生 Swift CLI、stdio MCP 服务、AX/截图引擎、后台输入/焦点/WindowServer SPI、菜单栏 App 与目标窗光标 |
| [`sdk/js/`](./sdk/js) | 零依赖 `@oai/sky` 兼容 JavaScript / TypeScript SDK |
| [`skills/freesky/SKILL.md`](./skills/freesky/SKILL.md) | 适用于 MCP、JS SDK 与 CLI 的通用 Agent Skill |
| [`Packaging/`](./Packaging) | `Info.plist` 应用清单与构建期图标生成器 |
| [`scripts/`](./scripts) | 构建、安装、签名证书、E2E、MCP、SDK 与防抢焦点实测脚本 |
| [`tests/fixture/`](./tests/fixture) | 供端到端验证使用的原生 AppKit 夹具应用 |

```sh
scripts/build.sh                                      # 编译 build/FreeSky.app
build/FreeSky.app/Contents/MacOS/freesky selftest     # 运行免权限单元测试
node --test tests/sdk.test.mjs                        # 用本地 JSON-RPC 夹具验证 SDK，无需安装或授权
node scripts/verify-sdk.mjs                           # 验证兼容 JS SDK（实连已安装 FreeSky）
scripts/verify-e2e.sh [--as-app] [--foreground] [--allow-permission-denial] [--oracle]
scripts/verify-hold.sh [--no-build] [--check]         # 防抢焦点实测（需键鼠空闲 90 秒）
```

### 致谢

辅助功能读取、窗口匹配与 ScreenCaptureKit 截图思路参考了 [REA](https://github.com/morluto/rea)（MIT）。后台事件投递、合成激活保持、跨进程面板路由与防抢焦点规则均基于公开行为分析以 Swift 独立重新实现，不复制或依赖任何第三方二进制。
