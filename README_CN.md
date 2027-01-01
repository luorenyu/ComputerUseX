# ComputerUseX (`cux`)

**面向 AI Agent 的 macOS 原生桌面感知与 GUI 自动化引擎（MCP Server · CLI · 客户端插件）**

[English](./README.md) | [简体中文](./README_CN.md) | [安全架构](./SECURITY.md) | [贡献指南](./CONTRIBUTING.md) | [更新日志](./CHANGELOG.md)

`ComputerUseX` (`cux`) 是一款基于 **原生 Swift 6（零第三方依赖）** 构建的 macOS 桌面界面感知与 GUI 自动化工具，原生支持 **OpenAI Codex、Claude Code / Desktop、OpenClaw、OpenCode、Pi、MiniMaxCode、Harness、Cursor、Windsurf、Antigravity** 等主流 AI Agent。

通过将 macOS 原生无障碍树（`AXUIElement`）、端侧 Apple `Vision` OCR 识别、Set-of-Marks（`SoM`）视觉标注、DOM 优先的 CDP / AppleScript 浏览器桥接与后台事件合成（`AXPress` / `CGEvent.postToPid`）结合，`ComputerUseX` 让多个 Agent 能够并发读取并操控后台应用，无需抢占用户的物理鼠标或打断前台工作窗口。

---

## ✨ v1.2.0 核心亮点与特色演示

> 以下演示均在 macOS 真机上基于纯净中性工作区实录（100% 隐私脱敏），全程零焦点抢占。

### 1. 纯后台无打扰操控 · 版本化快照 · 结构化拒绝守卫
前台工作区稳如泰山、物理鼠标全程不动；后台通过带版本号的 `sN:@eX` 引用操作被遮挡窗口并在右下角居中 Live PiP 中实时呈像。遇到 `cmd+l` 等抢焦点快捷键时秒级返回 `focus_required` 结构化拒绝，绝不擅自抢焦点。

![纯后台无打扰操控与结构化拒绝演示](./assets/demos/zero-focus-guardrails.gif)

### 2. 多 Agent 并发隔离与三种 Mini PiP 实时布局切换
通过 `--session-id` 并发驱动多个会话隔离的 Agent 操控不同后台应用，支持在 **`stacked`（纵向堆叠）**、**`tabbed`（标签切换）** 与 **`grid2x2`（四宫格）** 之间实时热切换并动态调节单窗宽度（`220–480 pt`），结束单个 Agent 不会误关其他小窗。

![多 Agent 并发与 Mini PiP 布局切换演示](./assets/demos/multi-agent-pip.gif)

### 3. 柔和屏幕边缘光晕 · 虚拟光标与控制中心实时设置
调校至“清晰可见但浅淡不刺眼”的平衡档位：前台与后台操作期间柔和渲染 Gemini Aurora 边缘光晕，搭配丝滑贝塞尔虚拟光标、轻量点击波纹、半透明毛玻璃底部胶囊，以及 `cux dashboard` 控制中心内即改即生效的 Mini PiP 设置面板。

![柔和屏幕光晕与控制中心设置演示](./assets/demos/soft-hud-glow.gif)

### v1.2.0 四大底层生产加固与多 Agent 体验升级
1. **后台优先 · 拒绝替代抢焦点守卫（`BackgroundGuard`）**：所有默认动作（`click`/`type`/`scroll`/`drag`/`press`/`upload_file`/`move`）严格坚持后台优先，无法安全后台送达时返回结构化蛇形拒绝码（`background_unavailable`、`target_occluded`、`window_scope_unproven`、`focus_required`、`confirmation_required`）与内联焦点回执（`frontmost_app_before`、`frontmost_app_after`、`focus_stolen`、`space_switched`），除非显式传入 `focus: true` / `--focus`。
2. **版本化快照 + 增量 Diff + 五态后验（`ElementSnapshotStore`、`PostActionVerifier`）**：单调递增 `snapshot_id`（`s1`、`s2`…），保留最近 20 份历史快照；`s<id>:@e<N>` 自动拦截过期或跨窗口引用并返回 `stale_snapshot`；`--since latest|<id>` 仅输出 `+`/`-`/`~` 增量变化；写操作附带五态 `verification_status`（`verified` / `delivered` / `refused` / `unverifiable` / `suspected_noop`）。
3. **Chromium 144+ `DevToolsActivePort` 自动发现 + TTL 限时授权 + `nav_epoch`（`CDPClient`、`BrowserDebugGrantManager`、`BrowserNavigationEpochTracker`）**：自动探测 Chrome/Edge/Arc/Brave/Chromium 的 `DevToolsActivePort`，兼容旧版 `9222` CDP 与 AppleScript（含 Safari）兜底；CDP 调试连接须先通过 `cux browser grant --ttl 30m` 授权（`auth-status`/`revoke`）；浏览器操作校验 `nav_epoch` 防止导航竞态（`nav_epoch_mismatch`）。
4. **加固版 `cux_batch`（`BatchExecutionEngine`）**：执行前完成全量预检（Schema、白名单、`max_steps` 上限、引用新鲜度、`confirm` 门禁、抢焦点拦截），失败零副作用；`trailing_diff: true` 且 `stop_on_noop: false` 时自动跳过中间冗余全树 AX Diff；遇失败/拒绝/弹窗/切窗或可选 `--stop-on-noop` 立即熔断，并在结束或熔断处返回单次尾部增量 Diff。
5. **多 Agent 并发隔离与可配置 Mini PiP（`PiPLayoutGeometry`、`ExecutionSessionContext`）**：`--session-id`（MCP：`session_id`，环境变量：`CUX_SESSION_ID`）完整隔离快照、虚拟指针、焦点回执、遥测、计费（含 Agent 名称归一化）与实时画中画小窗；支持 `stacked` / `tabbed` / `grid2x2` 三种布局与 `220–480 pt` 宽度实时调整，自动裁剪透明边距/TipKit 留白并严格居中显示。

---

## 🚀 快速安装与启动

### 1. 安装
```bash
# 方式 A：一行命令自动安装（优先下载 GitHub Release 预编译包，或自动本地编译）
curl -fsSL https://raw.githubusercontent.com/luorenyu/ComputerUseX/main/scripts/install.sh | bash

# 方式 B：克隆源码并编译安装
git clone https://github.com/luorenyu/ComputerUseX.git
cd ComputerUseX
./scripts/install.sh
```

安装脚本（或手动执行 `cux install-mcp [all|codex|claude|openclaw|opencode|pi|minimax|harness|cursor|windsurf|gemini]`）会自动检测并完成以下客户端集成：

| 支持的 AI Agent | 自动注册的 MCP 配置文件 | 自动安装的插件 / Skill 路径 |
| :--- | :--- | :--- |
| **OpenAI Codex** | `~/.codex/config.toml` | `~/.codex/plugins/cache/computer-use-x/...`<br/>`~/.codex/skills/computer-use-x/SKILL.md` |
| **Claude Code / Desktop** | `~/.claude.json`<br/>`~/Library/Application Support/Claude/claude_desktop_config.json` | `~/.claude/skills/computer-use-x/SKILL.md` |
| **OpenClaw** | `~/.openclaw/openclaw.json` (`mcp.servers`) | `~/.openclaw/skills/computer-use-x/SKILL.md` |
| **OpenCode** | `~/.config/opencode/opencode.json` (`mcp`) | `~/.config/opencode/skills/computer-use-x/SKILL.md` |
| **Pi (`pi-coding-agent`)** | `~/.pi/agent/mcp.json` | `~/.pi/agent/skills/computer-use-x/SKILL.md` |
| **MiniMaxCode (`mmx`)** | `~/.minimax-code/mcp.json` | `~/.minimax-code/skills/computer-use-x/SKILL.md` |
| **Harness / Hermes** | `~/.harness/mcp.json`<br/>`~/.hermes/config.yaml` | `~/.harness/skills/computer-use-x/SKILL.md` |
| **Cursor / Windsurf** | `~/.cursor/mcp.json`<br/>`~/.codeium/windsurf/mcp_config.json` | 共享全局 `~/.agents/skills/computer-use-x/SKILL.md` |
| **Antigravity / Gemini** | `~/.gemini/settings.json`<br/>`~/.gemini/antigravity/mcp_config.json` | 共享全局 `~/.agents/skills/computer-use-x/SKILL.md` |

### 2. 授予系统权限并打开控制面板
```bash
open /Applications/ComputerUseX.app
cux dashboard
```
首次启动后，在「电脑操控中心」引导条中开启 macOS **辅助功能（Accessibility）** 与 **屏幕录制（Screen Recording）** 权限即可使用。

---

## 🛠️ 核心功能与使用指南

### 1. 混合界面感知（`snapshot` / `query` / `wait`）
`cux` 提取目标应用窗口的可交互控件，分配确定性引用（`@e1`, `@e2`, ...）与单调递增快照 ID（`s1`, `s2`, ...）。遇到自绘界面（Electron、微信、Canvas）缺失 AX 节点时，自动调用 Apple `Vision` OCR（`zh-Hans` + `en-US`）兜底并基于 IoU 去重融合。浏览器窗口默认走高速 DOM 优先快照（`--no-dom` 可切回 AX + OCR）。

```bash
# 获取精简快照（分配单调递增的 s1、s2... 快照 ID）
cux snapshot --app "Notes" --compact

# 增量模式：仅返回相比上一次或指定快照新增、移除或变化的节点
cux snapshot --app "Notes" --since latest
cux snapshot --app "Notes" --since s1

# 生成带 @eX 编号框标注的 Set-of-Marks (SoM) 截图
cux snapshot --app "Safari" --som --output /tmp/safari_som.png

# 按控件类型或文本快速检索元素（无需导出整棵 UI 树）
cux query --app "Notes" --role button --text "新建"

# 等待目标文本出现在界面上（自动轮询 AX 树 + OCR）
cux wait "发送" --app "WeChat" --timeout 10
```

### 2. 后台零焦点动作、守卫与加固批处理（`click` / `type` / `press` / `scroll` / `drag` / `batch`）
所有动作默认优先通过原生无障碍动作（`AXPress`、`AXValue`）或进程定向事件（`CGEvent.postToPid`）在后台送达，不移动物理鼠标、不把后台窗口拉到前台；每次回执均附带焦点状态字段（`frontmost_app_before`、`frontmost_app_after`、`focus_stolen`、`space_switched`）和五态 `verification_status`。

```bash
# 使用版本化引用 (s<id>:@e<N>) 防止 stale_snapshot 误操作
cux click s1:@e3 --snapshot-id s1
cux click "搜索" --app "WeChat"
cux click --x 420 --y 310 --right
cux click @e9 --confirm                  # Delete/Transfer/删除等高危按钮须显式确认

# 输入中英文文本；--require-focus 严格校验原生输入框焦点并回读结果值
cux type s1:@e5 "来自 ComputerUseX 的自动消息" --clear --submit
cux type s1:@e5 "关键词" --clear --require-focus

# 抢焦点快捷键默认拒绝，仅在明确需要时传 --focus
cux press cmd+l                          # -> refusal_code: focus_required
cux press cmd+l --focus                  # 显式放行

# 滚动视图（支持 --to top|bottom）或在两个元素之间拖拽
cux scroll --dy -300 --target s1:@e8
cux scroll --to bottom
cux drag --from s1:@e2 --to s1:@e9

# 批量预检 + 中途熔断 + 尾部单次增量 Diff 回执
cux batch "click s1:@e3" "type s1:@e5 '你好' --clear" --stop-on-noop
cux batch "click s1:@e3" "wait 0.5" --max-steps 10 --no-trailing-diff
```

### 3. 多 Agent 并发与 Mini PiP 实时配置（`--session-id` / `config` / `apps`）
使用 `--session-id <id>`（MCP：`session_id`，环境变量：`CUX_SESSION_ID`）隔离并发操控不同后台应用的 Agent。每个会话独立拥有快照历史、虚拟指针、焦点回执、计费账单与画中画卡片，结束单个会话仅关闭其自身小窗。

```bash
# 并行启动两个相互隔离的 Agent 会话
cux snapshot --app Calculator --compact --agent "Codex" --model "gpt-5.4" --session-id agent-1
cux snapshot --app TextEdit   --compact --agent "Claude Code" --session-id agent-2

# 实时热切换 Mini PiP 布局 (stacked | tabbed | grid2x2) 与单窗宽度 (220..480 pt)
cux config --json
cux config --pip-layout tabbed --pip-width 300
cux config --pip-layout grid2x2 --pip-width 380

# 后台无焦点移动或调整目标窗口几何尺寸
cux apps --app Calculator --x 100 --y 120
cux apps --app "Google Chrome" --width 1200 --height 800

# 仅结算并关闭 agent-1（不影响其他活跃 Agent 与屏幕光晕）
cux bill --finish --agent "Codex" --model "gpt-5.4" --session-id agent-1
```

### 4. 浏览器免焦点桥接 · Chromium 144+ CDP 与 TTL 授权（`browser`）
无需将浏览器切到前台，即可读取 **Chrome、Edge、Arc、Brave、Safari** 标签页、提取 DOM 优先交互快照或执行 JS。自动探测 Chromium 144+ `DevToolsActivePort`，兼容旧版 `9222` CDP 与 AppleScript（含 Safari）兜底，通过限时授权保护调试会话并用 `nav_epoch` 拦截页面导航竞态。

```bash
# 授予并查看有时效限制的 CDP 调试权限
cux browser grant --ttl 30m
cux browser auth-status
cux browser status

# 列出标签页、提取 DOM 或带 nav_epoch 守卫执行 JS
cux browser tabs --app "Google Chrome"
cux browser dom --app "Google Chrome"
cux browser eval "document.title" --nav-epoch 1 --require-cdp

# 完成后撤销 CDP 授权
cux browser revoke
```

### 5. 权限管控、窗口沙箱、学习洞察与任务账单（`dashboard` / `sandbox` / `insights` / `bill`）
- **应用授权与小窗设置（`cux dashboard`）**：管理“任意应用访问 / 白名单模式”、查看消费历史，并可视化调节 Mini PiP 布局（`stacked` / `tabbed` / `grid2x2`）与单窗宽度（`220–480 pt`）。
- **后台窗口沙箱（`cux sandbox`）**：将后台目标窗口停靠至屏幕边缘沙箱区（`park`），保持 GPU 表面实时刷新供 PiP 使用，结束后 `restore` 恢复原位。
- **界面学习洞察（`cux insights`）**：查看按应用统计的界面连续性与路径优化建议。
- **任务会话统计（`cux bill` / `cux bills`）**：统计整体耗时、工具执行耗时、Token 消耗及 USD/CNY 费用。

```bash
cux dashboard
cux sandbox park "WeChat"
cux sandbox restore
cux insights --app "Google Chrome" --limit 20
cux bill --finish --agent "Codex" --model "gpt-5.4"
```

### 6. MCP Server 工具列表（共 20 个工具）
以 MCP 模式运行（`cux mcp`）时，通过 `stdio` JSON-RPC 2.0 暴露以下 **20** 个标准工具：

| 工具名称 | 功能说明 |
| :--- | :--- |
| `cux_status` | 检查系统 TCC 权限、守护进程连接、屏幕分辨率、当前活跃应用与指针坐标 |
| `cux_stream_start` | 启动连续内存桌面帧捕获，用于实时动作验证 |
| `cux_stream_stop` | 停止连续桌面帧捕获并清空帧缓冲区 |
| `cux_stream_status` | 查看连续桌面帧流当前状态与缓冲信息 |
| `cux_apps` | 列出运行中应用/窗口，启动/聚焦、后台打开 Finder 路径或无焦点调整窗口位置与尺寸 |
| `cux_snapshot` | 获取混合快照（`sN:@eX`，浏览器默认 DOM 优先），支持 `compact`、`since` 增量 Diff 与 `som` |
| `cux_query` | 按 `role` 或 `text` 快速查找匹配控件，无需输出完整 UI 树 |
| `cux_upload_file` | 在 macOS 打开/保存文件对话框中选中并提交本地路径（需显式 `focus: true`） |
| `cux_secondary_action` | 触发原生无障碍次级动作（`AXShowMenu`、`AXIncrement` 等），支持 `snapshot_id` 校验 |
| `cux_click` | 按 `sN:@eX`、模糊文本或 `(x, y)` 点击，支持 `snapshot_id`、`nav_epoch`、`confirm` 与 `focus` 守卫 |
| `cux_move` | 平滑移动虚拟指针至 `@eX` 或 `(x, y)`（物理指针移动需显式 `focus: true`） |
| `cux_type` | 通过 `AXValue`、CDP/DOM 或事务性剪贴板输入文本/图片，支持 `clear`、`submit`、`require_focus`、`nav_epoch` |
| `cux_batch` | 全量预检 + 中途熔断（失败/拒绝/弹窗/可选 `stop_on_noop`）+ 尾部单次增量 Diff |
| `cux_press` | 发送按键或组合快捷键（`cmd+l` 等抢焦点组合默认返回 `focus_required`，除非 `focus: true`） |
| `cux_scroll` | 在原生应用或后台浏览器窗口上像素级滚动（`dx`, `dy`）或 `to: top\|bottom` |
| `cux_drag` | 在元素/坐标间拖拽（后台标题栏移动原生支持；非标题栏拖拽需显式 `focus: true`） |
| `cux_wait` | 轮询等待目标文本出现（AX + OCR）或固定等待指定秒数 |
| `cux_browser` | `tabs`/`navigate`/`eval`/`click`/`dom`/`debug`/`status`/`grant`/`revoke`/`auth_status`（含 `nav_epoch` 与 TTL 授权） |
| `cux_sandbox` | 在 Ghost Space 沙箱中停靠或恢复后台窗口 |
| `cux_bill` | 查询或结算会话遥测账单，并仅关闭当前会话的实时画中画预览 |

---

## 🏗️ 架构设计

`ComputerUseX` 由命令行/MCP 程序 `cux`、桌面常驻程序 `ComputerUseX.app` 以及共享核心库 `OCUCore` 组成，自上而下分为 **四层架构**：

```mermaid
flowchart TB
    subgraph L1["1. 协议与客户端接入层 (Agent Interface Layer)"]
        direction LR
        L1_A["MCP Server (20 Tools · stdio JSON-RPC 2.0)"] ~~~ L1_B["cux CLI 命令行"] ~~~ L1_C["Codex Plugin & Agent Skills"]
    end

    subgraph L2["2. 会话治理与安全审计层 (Governance & Security Layer)"]
        direction LR
        L2_A["BackgroundGuard & 焦点回执"] ~~~ L2_B["CDP TTL 授权 / 白名单 / 安全输入"] ~~~ L2_C["多会话隔离 / 审计 / 账单"]
    end

    subgraph L3["3. 核心感知与动作引擎层 (Core Perception & Action Engine)"]
        direction LR
        L3_A["多模态感知管线<br/>AXUIElement · Vision OCR · DOM · 版本化 sN Diff · SoM"] ~~~ L3_B["混合动作执行管线<br/>AXPress / postToPid / CDPClient / BatchEngine / Sandbox"]
    end

    subgraph L4["4. 守护进程与系统适配层 (Companion Daemon & OS Layer)"]
        direction LR
        L4_A["Unix Socket IPC 与并发协调"] ~~~ L4_B["ComputerUseX.app 电脑操控中心"] ~~~ L4_C["多 Agent Mini PiP & 柔和极光 HUD"]
    end

    L1 --> L2 --> L3 --> L4
```

### 各层职责与模块映射

| 架构分层 | 核心模块 | 源码目录 | 核心职责说明 |
| :--- | :--- | :--- | :--- |
| **第一层：协议与客户端接入层** | `MCPServer`<br/>`cux` CLI<br/>`Plugins & Skills` | `Sources/OCUCore/MCP/`<br/>`Sources/cux/`<br/>`plugins/codex/` | 解析 20 个 MCP（`stdio` JSON-RPC 2.0）工具与 CLI 子命令（`config`、`insights`、`browser grant` 等）；提供 Codex 原生插件与 Agent Skill。 |
| **第二层：会话治理与安全审计层** | `BackgroundGuard`<br/>`BrowserDebugGrantManager`<br/>`AuditAndSecurityGuard`<br/>`SessionBillingManager`<br/>`UILearningTelemetry` | `Sources/OCUCore/Safety/`<br/>`Sources/OCUCore/Models/` | 强制后台优先拒绝码与焦点回执；管理 Chromium 144+ CDP TTL 调试授权；执行应用白名单、密码/`SecureEventInput` 拦截、Agent 归一化、会话账单与界面学习遥测。 |
| **第三层：核心感知与动作引擎层** | **感知**：`AXScanner` / `VisionOCRScanner` / `ScreenCaptureService` / `ElementSnapshotStore` / `PostActionVerifier` / `PiPLayoutGeometry` / `DesktopFrameStream`<br/>**执行**：`MouseController` / `KeyboardController` / `ActionVisualChoreographer` / `AppWorkspaceController` / `BrowserBridgeController` / `BrowserNavigationEpochTracker` / `CDPClient` / `SyntheticFocusEnforcer` | `Sources/OCUCore/Perception/`<br/>`Sources/OCUCore/Action/`<br/>`Sources/OCUCore/Permissions/` | **感知**：跨桌面 `AXWindow` 发现 + Chromium 缩放校准 + Apple `Vision` OCR + 浏览器 DOM 优先快照 + 最近 20 份 `sN` 快照历史 + `--since` 增量 Diff + 五态后验 + PiP 布局计算与连续帧流。<br/>**执行**：三级路由（`AXPress`/`AXValue` → 后台 `CGEvent.postToPid` → 显式 `--focus` 兜底）、`DevToolsActivePort`/CDP/AppleScript 桥接与 `nav_epoch` 守卫、后台窗口几何调整与沙箱。 |
| **第四层：守护进程与系统适配层** | `UnixSocketIPC`<br/>`BatchExecutionEngine`<br/>`CommandConcurrencyCoordinator`<br/>`ExecutionSessionContext`<br/>`ComputerUseXApp` | `Sources/OCUCore/IPC/`<br/>`Sources/ComputerUseXApp/` | 通过 `/tmp/cux-<uid>.sock` 承载多会话并发隔离与预检批处理熔断，驱动「电脑操控中心」、三种布局多 Agent Mini PiP（含 TipKit 边距裁剪居中）与柔和 Gemini Aurora 光晕 HUD。 |

---

## 🧭 架构扩展能力与后续规划

`ComputerUseX` 在 `Sources/OCUCore/` 内保持清晰解耦，后续可沿以下方向扩展：

### 1. 跨平台系统驱动抽象（Linux & Windows）
上层协议、Diff 引擎、治理与计费均基于平台无关模型，后续可抽象统一驱动接口：
- **macOS（当前）**：`AXUIElement` + Apple `Vision` + `CoreGraphics` + CDP。
- **Linux（规划）**：`AT-SPI2` + `X11`/`Wayland` + ONNX/Tesseract OCR。
- **Windows（规划）**：`IUIAutomation` + `WinRT GraphicsCapture` + `SendInput` / `Windows.Media.Ocr`。

### 2. 可插拔的端侧视觉定位模型（Pluggable Grounding Providers）
面向纯 GPU 自绘界面（游戏、远程桌面、Flutter/Skia），引入 `GroundingProvider` 接口接入本地 MLX/CoreML 模型（如 OmniParser、UI-TARS）。

### 3. CDP / WebDriver BiDi 可观测性扩展
**v1.2.0 已落地 CDP 原生 WebSocket 传输**（`DevToolsActivePort` 自动发现、TTL 授权、`nav_epoch`、DOM 快照与可信点击/滚动/输入）。后续将进一步扩展 Shadow DOM 穿透 `Accessibility.getFullAXTree`、网络拦截、控制台日志流与 WebDriver BiDi 兼容。

### 4. 操作录制与确定性回放（`cux record` / `cux replay`）
将人工操作录制为基于语义选择器的 `cux batch` 脚本，并一键导出为可复用 Agent Skill。

### 5. 远程与虚拟机沙箱执行目标（`cux --remote`）
通过 SSH/gRPC 将指令转发至 `Virtualization.framework` 隔离虚拟机（如 Tart），同时把 Live PiP 预览回传至宿主机。

---

## 📂 代码目录结构

```text
ComputerUseX/
├── Package.swift                       # Swift 6 包配置 (OCUCore, cux, ComputerUseXApp)
├── assets/demos/                       # 隐私脱敏的 v1.2.0 特色功能演示动图 (GIF)
├── Sources/
│   ├── OCUCore/                        # 核心引擎库
│   │   ├── Models/                     # UIElementRef, SnapshotResult, IPC, 守卫与审计模型
│   │   ├── Perception/                 # AXScanner, VisionOCRScanner, ElementSnapshotStore, PostActionVerifier, PiPLayoutGeometry, DesktopFrameStream, SoMAnnotator
│   │   ├── Action/                     # MouseController, KeyboardController, ActionVisualChoreographer, CDPClient, BrowserBridgeController, BrowserNavigationEpochTracker, AppWorkspaceController, SyntheticFocusEnforcer
│   │   ├── Permissions/                # PermissionManager 与多显示器几何探测
│   │   ├── Safety/                     # BackgroundGuard, BrowserDebugGrantManager, AuditAndSecurityGuard, KillSwitchMonitor, RealtimeSafetyMonitor, SessionBillingManager, UILearningTelemetry
│   │   ├── IPC/                        # UnixSocketIPC, BatchExecutionEngine, CommandConcurrencyCoordinator, ExecutionSessionContext, StreamingSession, OCUCommandExecutor
│   │   └── MCP/                        # stdio JSON-RPC 2.0 MCP Server (20 个工具)
│   ├── cux/                            # CLI 与 MCP 命令行程序入口
│   └── ComputerUseXApp/                # 状态栏守护进程、电脑操控中心、虚拟指针、多 Agent Mini PiP 与柔和光晕 HUD
├── plugins/codex/                      # OpenAI Codex 原生插件包 (.codex-plugin & marketplace)
├── skills/computer-use-x/              # Agent Skill 技能定义 (SKILL.md)
├── scripts/                            # 应用打包脚本 (build-app.sh) 与一键安装脚本 (install.sh)
└── Tests/OCUCoreTests/                 # 单元测试与并发测试套件
```

---

## 🧪 本地编译与测试

```bash
# 编译 Release 二进制并打包 ComputerUseX.app
./scripts/build-app.sh

# 运行全量单元测试（守护进程隔离模式）
CUX_NO_DAEMON=1 swift test
```

---

## 📈 Star History

<a href="https://star-history.com/#luorenyu/ComputerUseX&Date">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=luorenyu/ComputerUseX&type=Date&theme=dark" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=luorenyu/ComputerUseX&type=Date" />
   <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=luorenyu/ComputerUseX&type=Date" />
 </picture>
</a>

---

## 📄 开源协议

本项目基于 [MIT License](./LICENSE) 开源。
