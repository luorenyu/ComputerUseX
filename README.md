# ComputerUseX (`cux`)

**Native macOS Desktop Perception & GUI Automation Engine for AI Agents (MCP Server, CLI & Client Plugins)**

[English](./README.md) | [简体中文](./README_CN.md) | [Security Policy](./SECURITY.md) | [Contributing](./CONTRIBUTING.md) | [Changelog](./CHANGELOG.md)

`ComputerUseX` (`cux`) is a native Swift 6 (zero external dependencies) desktop perception and GUI automation toolkit built for **OpenAI Codex, Claude Code / Desktop, OpenClaw, OpenCode, Pi, MiniMaxCode, Harness, Cursor, Windsurf, and Antigravity**.

It bridges AI Agents to desktop applications by combining macOS Accessibility trees (`AXUIElement`), on-device Apple `Vision` OCR, Set-of-Marks (`SoM`) visual grounding, DOM-first CDP/AppleScript browser control, and background event synthesis (`AXPress` / `CGEvent.postToPid`), allowing multiple Agents to inspect and operate desktop apps concurrently without hijacking your physical mouse or foreground window focus.

---

## ✨ What's New in v1.2.0 & Feature Demos

> Recorded live with zero foreground focus theft on macOS using neutral staging workspaces (100% privacy-sanitized).

### 1. Zero-Focus Actions, Versioned Refs & Structured Refusal Guardrails
Foreground work stays untouched and the physical mouse never moves while `cux` operates an occluded background window using versioned `sN:@eX` snapshots inside a centered Live PiP preview, and safely refuses focus-stealing shortcuts (`cmd+l`) with `focus_required` instead of grabbing focus.

![Zero-Focus Guardrails Demo](./assets/demos/zero-focus-guardrails.gif)

### 2. Multi-Agent Concurrency & Live Mini PiP Layouts
Run multiple session-isolated Agents (`--session-id`) in parallel against distinct background apps, hot-switch between **`stacked`**, **`tabbed`**, and **`grid2x2`** layouts, resize single-window width (`220–480 pt`) in real time, and close one Agent without closing the others.

![Multi-Agent Live PiP Demo](./assets/demos/multi-agent-pip.gif)

### 3. Soft Gemini Aurora Screen Glow & Control Center Settings
Balanced, low-distraction screen-edge aurora glow during foreground and background automation (clearly visible yet soft and non-glaring), paired with smooth Bézier pointer trajectories, subtle click ripples, a frosted-glass bottom pill, and live Mini PiP controls in `cux dashboard`.

![Soft HUD Glow & Control Center Demo](./assets/demos/soft-hud-glow.gif)

### v1.2.0 Highlights — 4 Production Hardening Upgrades & Multi-Agent UX
1. **Background-First Refuse-Rather-Than-Steal Guardrails (`BackgroundGuard`)**: Actions stay background-only by default and return structured snake_case refusal codes (`background_unavailable`, `target_occluded`, `window_scope_unproven`, `focus_required`, `confirmation_required`) with inline focus receipts (`frontmost_app_before`, `frontmost_app_after`, `focus_stolen`, `space_switched`) instead of clicking through foreground windows or sending focus-stealing combos unless `focus: true` / `--focus` is explicitly requested.
2. **Versioned Snapshots + Incremental Diff + 5-State Verification (`ElementSnapshotStore`, `PostActionVerifier`)**: Monotonic `snapshot_id` (`s1`, `s2`, ...) persisted across the last 20 snapshots. Versioned `s<id>:@e<N>` refs reject stale/superseded/window-mismatched targets with `stale_snapshot`; `--since latest|<id>` emits compact `+`/`-`/`~` deltas; mutating actions attach `verification_status` (`verified`, `delivered`, `refused`, `unverifiable`, `suspected_noop`).
3. **Chromium 144+ `DevToolsActivePort` + TTL Debug Grants + `nav_epoch` (`CDPClient`, `BrowserDebugGrantManager`, `BrowserNavigationEpochTracker`)**: Auto-discovers `DevToolsActivePort` across Chrome/Edge/Arc/Brave/Chromium profiles with legacy port `9222` CDP and AppleScript (incl. Safari) fallback. Requires explicit time-bounded grants (`cux browser grant --ttl 30m`, `auth-status`, `revoke`) and guards browser actions against mid-flight navigation races (`nav_epoch_mismatch`).
4. **Hardened `cux_batch` (`BatchExecutionEngine`)**: Runs whole-batch preflight validation (schema, allowlist, `max_steps` cap, ref freshness, `confirm` gate, focus guard) with zero side effects on failure, skips redundant intermediate full-tree AX diffs when `trailing_diff: true` and `stop_on_noop: false`, trips a circuit breaker on failure/refusal/modal/window switch/optional `--stop-on-noop`, and returns a single trailing incremental diff.
5. **Multi-Agent Concurrency & Configurable Mini PiP (`PiPLayoutGeometry`, `ExecutionSessionContext`)**: Per-session `--session-id` (`session_id` / `CUX_SESSION_ID`) isolation for snapshots, virtual cursor, focus receipts, telemetry, billing (with agent normalization), and Live PiP previews. Switch live between `stacked`, `tabbed`, and `grid2x2` layouts and `220–480 pt` widths via `cux config` or the Control Center, with automatic transparent-margin/TipKit cropping and centered fitting.

---

## 🚀 Quick Start & Installation

### 1. Install
```bash
# Option A: One-line installer (downloads prebuilt release binary or builds from source)
curl -fsSL https://raw.githubusercontent.com/luorenyu/ComputerUseX/main/scripts/install.sh | bash

# Option B: Clone & install from source
git clone https://github.com/luorenyu/ComputerUseX.git
cd ComputerUseX
./scripts/install.sh
```

The installer (or `cux install-mcp [all|codex|claude|openclaw|opencode|pi|minimax|harness|cursor|windsurf|gemini]`) automatically detects and configures your installed AI Agents:

| Supported AI Agent | Auto-Registered MCP Config | Auto-Installed Plugin / Skill Path |
| :--- | :--- | :--- |
| **OpenAI Codex** | `~/.codex/config.toml` | `~/.codex/plugins/cache/computer-use-x/...`<br/>`~/.codex/skills/computer-use-x/SKILL.md` |
| **Claude Code / Desktop** | `~/.claude.json`<br/>`~/Library/Application Support/Claude/claude_desktop_config.json` | `~/.claude/skills/computer-use-x/SKILL.md` |
| **OpenClaw** | `~/.openclaw/openclaw.json` (`mcp.servers`) | `~/.openclaw/skills/computer-use-x/SKILL.md` |
| **OpenCode** | `~/.config/opencode/opencode.json` (`mcp`) | `~/.config/opencode/skills/computer-use-x/SKILL.md` |
| **Pi (`pi-coding-agent`)** | `~/.pi/agent/mcp.json` | `~/.pi/agent/skills/computer-use-x/SKILL.md` |
| **MiniMaxCode (`mmx`)** | `~/.minimax-code/mcp.json` | `~/.minimax-code/skills/computer-use-x/SKILL.md` |
| **Harness / Hermes** | `~/.harness/mcp.json`<br/>`~/.hermes/config.yaml` | `~/.harness/skills/computer-use-x/SKILL.md` |
| **Cursor / Windsurf** | `~/.cursor/mcp.json`<br/>`~/.codeium/windsurf/mcp_config.json` | Global `~/.agents/skills/computer-use-x/SKILL.md` |
| **Antigravity / Gemini** | `~/.gemini/settings.json`<br/>`~/.gemini/antigravity/mcp_config.json` | Global `~/.agents/skills/computer-use-x/SKILL.md` |

### 2. Grant Permissions & Launch Companion App
```bash
open /Applications/ComputerUseX.app
cux dashboard
```
Enable **Accessibility** and **Screen Recording** permissions in the Control Center when prompted.

---

## 🛠️ Core Features & Usage

### 1. Hybrid UI Perception (`snapshot`, `query`, `wait`)
`cux` extracts interactive elements from any running application and assigns deterministic references (`@e1`, `@e2`, ...) paired with monotonic snapshot IDs (`s1`, `s2`, ...). If an app uses custom rendering (Electron, WeChat, canvas views) where `AXUIElement` nodes are missing, `cux` automatically falls back to Apple `Vision` OCR (`zh-Hans` + `en-US`) and merges results via IoU deduplication. Browser windows default to fast DOM-first snapshots (`--no-dom` forces AX + OCR).

```bash
# Capture compact snapshot (assigns monotonic s1, s2, ... snapshot IDs)
cux snapshot --app "Notes" --compact

# Capture only incremental changes since the previous or specified snapshot
cux snapshot --app "Notes" --since latest
cux snapshot --app "Notes" --since s1

# Generate a Set-of-Marks (SoM) annotated screenshot with @eX bounding boxes
cux snapshot --app "Safari" --som --output /tmp/safari_som.png

# Fast element lookup by role or text without dumping the full tree
cux query --app "Notes" --role button --text "New"

# Wait until specific text appears in the target app (polls AX + OCR)
cux wait "Send" --app "WeChat" --timeout 10
```

### 2. Background GUI Actions, Guardrails & Hardened Batches (`click`, `type`, `press`, `scroll`, `drag`, `batch`)
Actions default to native Accessibility calls (`AXPress`, `AXValue`) or window-targeted `CGEvent` synthesis, keeping your physical mouse and active foreground window untouched. Every response includes inline focus receipt fields (`frontmost_app_before`, `frontmost_app_after`, `focus_stolen`, `space_switched`) and a 5-state `verification_status` (`verified`, `delivered`, `refused`, `unverifiable`, `suspected_noop`).

```bash
# Act using versioned element refs (s<id>:@e<N>) to prevent stale_snapshot races
cux click s1:@e3 --snapshot-id s1
cux click "Search" --app "WeChat"
cux click --x 420 --y 310 --right
cux click @e9 --confirm                  # Required for destructive labels (Delete/Transfer/删除)

# Type multi-language text; --require-focus verifies native AX focus & value readback
cux type s1:@e5 "Hello from ComputerUseX" --clear --submit
cux type s1:@e5 "query" --clear --require-focus

# Focus-stealing shortcuts (cmd+l, cmd+shift+g, cmd+tab) refuse cleanly unless --focus is passed
cux press cmd+l                          # -> refusal_code: focus_required
cux press cmd+l --focus                  # Explicitly allowed foreground combo

# Scroll (supports --to top|bottom) or drag between elements
cux scroll --dy -300 --target s1:@e8
cux scroll --to bottom
cux drag --from s1:@e2 --to s1:@e9

# Preflight-validated batch with mid-batch circuit breaker & single trailing incremental diff
cux batch "click s1:@e3" "type s1:@e5 'Hello' --clear" --stop-on-noop
cux batch "click s1:@e3" "wait 0.5" --max-steps 10 --no-trailing-diff
```

### 3. Multi-Agent Concurrency & Live Mini PiP Config (`--session-id`, `config`, `apps`)
Isolate concurrent Agents targeting different background apps with `--session-id <id>` (MCP: `session_id`, env: `CUX_SESSION_ID`). Each session owns its own snapshot history, virtual cursor, focus receipts, telemetry, billing record, and Live PiP preview card—finishing one session closes only its own card.

```bash
# Run two isolated agents against distinct background apps concurrently
cux snapshot --app Calculator --compact --agent "Codex" --model "gpt-5.4" --session-id agent-1
cux snapshot --app TextEdit   --compact --agent "Claude Code" --session-id agent-2

# Switch live Mini PiP layout (stacked | tabbed | grid2x2) and single-window width (220..480 pt)
cux config --json
cux config --pip-layout tabbed --pip-width 300
cux config --pip-layout grid2x2 --pip-width 380

# Move or resize background windows without stealing focus
cux apps --app Calculator --x 100 --y 120
cux apps --app "Google Chrome" --width 1200 --height 800

# Finish only one session (leaves other agents and HUD glow running)
cux bill --finish --agent "Codex" --model "gpt-5.4" --session-id agent-1
```

### 4. Browser Inspection, Chromium 144+ CDP & TTL Grants (`browser`)
Inspect open tabs, extract DOM-first interactive snapshots, or evaluate JavaScript in **Chrome, Edge, Arc, Brave, and Safari** without bringing the browser window to the front. Automatically discovers Chromium 144+ `DevToolsActivePort` files, falls back to legacy port `9222` CDP or AppleScript (incl. Safari), enforces time-bounded TTL grants for CDP attaches, and rejects navigation races via `nav_epoch`.

```bash
# Grant and inspect time-bounded CDP debug authorization
cux browser grant --ttl 30m
cux browser auth-status
cux browser status

# List open tabs, navigate (new tab by default; --same-tab to replace), and extract DOM
cux browser tabs --app "Google Chrome"
cux browser dom --app "Google Chrome"
cux browser eval "document.title" --nav-epoch 1 --require-cdp

# Revoke CDP grant when finished
cux browser revoke
```

### 5. Access Control, Window Sandbox, Insights & Usage Tracking (`dashboard`, `sandbox`, `insights`, `bill`)
- **App Authorization & PiP Settings (`cux dashboard`)**: Manage global/allowlist app permissions, inspect billing history, and live-configure Mini PiP layout (`stacked` / `tabbed` / `grid2x2`) and width (`220–480 pt`).
- **Window Sandbox (`cux sandbox`)**: Move background target windows to a peripheral region (`park`) while keeping GPU surfaces live for PiP, and `restore` their original frame afterward.
- **UI Learning Insights (`cux insights`)**: Inspect continuity and learned-path optimization reports per app.
- **Session Telemetry (`cux bill`, `cux bills`)**: Record task duration, tool execution time, tokens, and USD/CNY cost across single or concurrent Agent workflows.

```bash
cux dashboard
cux sandbox park "WeChat"
cux sandbox restore
cux insights --app "Google Chrome" --limit 20
cux bill --finish --agent "Codex" --model "gpt-5.4"
```

### 6. MCP Server Tools Reference (20 Tools)
When running as an MCP server (`cux mcp`), the following **20** tools are exposed over `stdio` JSON-RPC 2.0:

| Tool | Description |
| :--- | :--- |
| `cux_status` | Check TCC permissions, daemon connection, screen geometry, active app, and cursor coordinates |
| `cux_stream_start` | Start continuous in-memory desktop frame capture for real-time verification |
| `cux_stream_stop` | Stop continuous desktop frame capture and clear the frame buffer |
| `cux_stream_status` | Query current continuous frame stream state and buffer telemetry |
| `cux_apps` | List running GUI apps/windows, launch/focus, open Finder paths quietly, or move/resize in background |
| `cux_snapshot` | Capture hybrid snapshot (`sN:@eX`, DOM-first for browsers) with `compact`, `since` incremental diff, and `som` |
| `cux_query` | Query matching UI elements by `role` or `text` without dumping the full tree |
| `cux_upload_file` | Select and confirm a local file path inside an open NSOpenPanel dialog (requires `focus: true`) |
| `cux_secondary_action` | Trigger native Accessibility actions (`AXShowMenu`, `AXIncrement`, `AXDecrement`, etc.) with `snapshot_id` |
| `cux_click` | Click by `sN:@eX`, label, or `(x, y)` with `snapshot_id`, `nav_epoch`, `confirm`, and `focus` guardrails |
| `cux_move` | Smoothly glide virtual pointer to `@eX` or `(x, y)` (physical move requires `focus: true`) |
| `cux_type` | Input text/image via `AXValue`, CDP/DOM, or pasteboard with `clear`, `submit`, `require_focus`, and `nav_epoch` |
| `cux_batch` | Preflight-validated batch with circuit breaker (`stop_on_noop`, modal/refusal halt) and single trailing diff |
| `cux_press` | Send key press or shortcut (focus-stealing combos like `cmd+l` refuse with `focus_required` unless `focus: true`) |
| `cux_scroll` | Pixel scrolling (`dx`, `dy`) or `to: top\|bottom` across native apps and background browser windows |
| `cux_drag` | Drag between refs/coords (background titlebar move native; non-titlebar requires `focus: true`) |
| `cux_wait` | Poll until target text appears on screen (AX + OCR) or sleep for fixed seconds |
| `cux_browser` | `tabs`/`navigate`/`eval`/`click`/`dom`/`debug`/`status`/`grant`/`revoke`/`auth_status` with `nav_epoch` & TTL grants |
| `cux_sandbox` | Park or restore background windows in Ghost Space sandbox |
| `cux_bill` | Query or finalize session telemetry and close only that session's Live PiP preview |

---

## 🏗️ Architecture Design

`ComputerUseX` consists of the `cux` CLI/MCP binary, the `ComputerUseX.app` companion daemon, and the shared `OCUCore` library, organized into **four layers**:

```mermaid
flowchart TB
    subgraph L1["1. Agent Protocol & Interface Layer"]
        direction LR
        L1_A["MCP Server (20 Tools · stdio JSON-RPC 2.0)"] ~~~ L1_B["cux CLI Subcommands"] ~~~ L1_C["Codex Plugin & Agent Skills"]
    end

    subgraph L2["2. Session Governance & Security Layer"]
        direction LR
        L2_A["BackgroundGuard & Focus Receipts"] ~~~ L2_B["CDP TTL Grants / Allowlist / Secure Input"] ~~~ L2_C["Session Isolation / Audit / Billing"]
    end

    subgraph L3["3. Core Perception & Action Engine Layer"]
        direction LR
        L3_A["Hybrid Perception Pipeline<br/>AXUIElement · Vision OCR · DOM · Versioned sN Diff · SoM"] ~~~ L3_B["Hybrid Action Execution Pipeline<br/>AXPress / postToPid / CDPClient / BatchEngine / Sandbox"]
    end

    subgraph L4["4. Companion Daemon & OS Layer"]
        direction LR
        L4_A["Unix Socket IPC & Concurrency"] ~~~ L4_B["ComputerUseX.app Control Center"] ~~~ L4_C["Multi-Agent Mini PiP & Soft Aurora HUD"]
    end

    L1 --> L2 --> L3 --> L4
```

### Layer Responsibilities & Module Mapping

| Layer | Core Modules | Source Path | Responsibilities |
| :--- | :--- | :--- | :--- |
| **1. Agent Protocol & Interface Layer** | `MCPServer`<br/>`cux` CLI<br/>`Plugins & Skills` | `Sources/OCUCore/MCP/`<br/>`Sources/cux/`<br/>`plugins/codex/` | Parses 20 MCP (`stdio` JSON-RPC 2.0) tools and CLI subcommands (`config`, `insights`, `browser grant`, etc.); provides the native Codex plugin and Agent Skill definitions. |
| **2. Session Governance & Security Layer** | `BackgroundGuard`<br/>`BrowserDebugGrantManager`<br/>`AuditAndSecurityGuard`<br/>`SessionBillingManager`<br/>`UILearningTelemetry` | `Sources/OCUCore/Safety/`<br/>`Sources/OCUCore/Models/` | Enforces background-first refusal codes and focus receipts; manages TTL grants for Chromium 144+ CDP attaches; enforces app allowlists, password/`SecureEventInput` shields, real-time agent normalization, per-session billing, and UI learning telemetry. |
| **3. Core Perception & Action Engine Layer** | **Perception**: `AXScanner` / `VisionOCRScanner` / `ScreenCaptureService` / `ElementSnapshotStore` / `PostActionVerifier` / `PiPLayoutGeometry` / `DesktopFrameStream`<br/>**Execution**: `MouseController` / `KeyboardController` / `ActionVisualChoreographer` / `AppWorkspaceController` / `BrowserBridgeController` / `BrowserNavigationEpochTracker` / `CDPClient` / `SyntheticFocusEnforcer` | `Sources/OCUCore/Perception/`<br/>`Sources/OCUCore/Action/`<br/>`Sources/OCUCore/Permissions/` | **Perception**: Off-Space `AXWindow` discovery + Chromium UI Zoom calibration + Apple `Vision` OCR + DOM-first browser snapshots + monotonic `sN` snapshot history (20) + `--since` incremental diffs + 5-state verification + PiP layout math & continuous frame streaming.<br/>**Execution**: 3-tier routing (`AXPress`/`AXValue` → background `CGEvent.postToPid` → explicit `--focus` fallback), `DevToolsActivePort`/CDP/AppleScript browser bridge with `nav_epoch`, and background window geometry/sandbox control. |
| **4. Companion Daemon & OS Layer** | `UnixSocketIPC`<br/>`BatchExecutionEngine`<br/>`CommandConcurrencyCoordinator`<br/>`ExecutionSessionContext`<br/>`ComputerUseXApp` | `Sources/OCUCore/IPC/`<br/>`Sources/ComputerUseXApp/` | Bridges stateless CLI/MCP calls over `/tmp/cux-<uid>.sock` with per-session concurrency isolation, preflighted batch execution with circuit breaking, the Control Center (`cux dashboard`), multi-agent Mini PiP (`stacked` / `tabbed` / `grid2x2`, TipKit margin cropping), and soft Gemini Aurora HUD. |

---

## 🧭 Extensibility & Future Architecture Roadmap

`ComputerUseX` keeps modular boundaries inside `Sources/OCUCore/` so the perception and execution pipeline can grow in these directions:

### 1. Cross-Platform OS Backends (Linux & Windows)
Upper layers (MCP Server, CLI router, Snapshot Diff Engine, Reference Mapping, Governance & Billing) operate on platform-agnostic structs. Future work abstracts OS drivers behind protocols:
- **macOS (Current)**: `AXUIElement` + Apple `Vision` + `CoreGraphics` + CDP.
- **Linux (Planned)**: `AT-SPI2` + `X11`/`Wayland` + ONNX/Tesseract OCR.
- **Windows (Planned)**: `IUIAutomation` + `WinRT GraphicsCapture` + `SendInput` / `Windows.Media.Ocr`.

### 2. Pluggable Local VLM & Custom Grounding Providers
For pure GPU-canvas surfaces (games, remote viewers, custom Flutter/Skia apps), introduce a `GroundingProvider` protocol enabling local Apple Silicon MLX / CoreML UI detectors (OmniParser, UI-TARS) to plug directly into the `@e1..@eN` fusion pipeline.

### 3. Extended CDP / WebDriver BiDi Observability
Direct **CDP WebSocket transport** (`DevToolsActivePort` auto-discovery, TTL grants, `nav_epoch`, DOM snapshots, trusted clicks/scroll/input) shipped in **v1.2.0**. Next steps extend it with full `Accessibility.getFullAXTree` shadow-DOM piercing, network request interception, console log streaming, and WebDriver BiDi compatibility.

### 4. Workflow Recording & Deterministic Replay (`cux record` / `cux replay`)
Record human actions into resilient semantic `cux batch` workflows (binding to role/title selectors rather than brittle coordinates) and export them as reusable Agent Skills.

### 5. Remote & VM Sandbox Execution Target (`cux --remote`)
Forward IPC commands over SSH or gRPC to an isolated **macOS Virtualization.framework VM** (e.g., Tart), streaming the Live PiP preview back to the host.

---

## 📂 Project Structure

```text
ComputerUseX/
├── Package.swift                       # Swift 6 package manifest (OCUCore, cux, ComputerUseXApp)
├── assets/demos/                       # Privacy-sanitized v1.2.0 feature demo GIFs
├── Sources/
│   ├── OCUCore/                        # Core engine library
│   │   ├── Models/                     # UIElementRef, SnapshotResult, IPC, Guardrail & Audit models
│   │   ├── Perception/                 # AXScanner, VisionOCRScanner, ElementSnapshotStore, PostActionVerifier, PiPLayoutGeometry, DesktopFrameStream, SoMAnnotator
│   │   ├── Action/                     # MouseController, KeyboardController, ActionVisualChoreographer, CDPClient, BrowserBridgeController, BrowserNavigationEpochTracker, AppWorkspaceController, SyntheticFocusEnforcer
│   │   ├── Permissions/                # PermissionManager & multi-display geometry discovery
│   │   ├── Safety/                     # BackgroundGuard, BrowserDebugGrantManager, AuditAndSecurityGuard, KillSwitchMonitor, RealtimeSafetyMonitor, SessionBillingManager, UILearningTelemetry
│   │   ├── IPC/                        # UnixSocketIPC, BatchExecutionEngine, CommandConcurrencyCoordinator, ExecutionSessionContext, StreamingSession, OCUCommandExecutor
│   │   └── MCP/                        # stdio JSON-RPC 2.0 MCP Server (20 tools)
│   ├── cux/                            # CLI & MCP executable entry point
│   └── ComputerUseXApp/                # Companion macOS MenuBar app, Control Center, VirtualCursor, Multi-Agent Mini PiP & Soft Aurora HUD
├── plugins/codex/                      # Native OpenAI Codex plugin (.codex-plugin & marketplace)
├── skills/computer-use-x/              # Agent Skill definition (SKILL.md)
├── scripts/                            # Build (build-app.sh) & one-click installer (install.sh)
└── Tests/OCUCoreTests/                 # Unit & concurrency test suite
```

---

## 🧪 Development & Testing

```bash
# Build release binaries and package ComputerUseX.app
./scripts/build-app.sh

# Run full unit test suite (daemon-isolated)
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

## 📄 License

Licensed under the [MIT License](./LICENSE).
