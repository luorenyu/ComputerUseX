# Changelog

All notable changes to **ComputerUseX (`cux`)** are documented in this file.

## [1.2.0] - 2027-01-01

### 🛡️ Production Hardening (4 Core Upgrades)
- **Background-First + Refuse-Rather-Than-Steal Guardrails (`BackgroundGuard`)**:
  - Default action paths (`click`, `type`, `scroll`, `drag`, `press`, `upload_file`, `move`) stay background-first and return structured snake_case refusal codes (`background_unavailable`, `target_occluded`, `window_scope_unproven`, `focus_required`, `confirmation_required`) with actionable suggestions and inline focus receipts (`frontmost_app_before`, `frontmost_app_after`, `focus_stolen`, `space_switched`) instead of clicking through foreground windows, moving the physical mouse, or sending focus-stealing shortcuts (`cmd+l`, `cmd+shift+g`, `cmd+tab`, etc.) when `focus: true` is omitted.
- **Versioned Snapshots + Incremental Diff + 5-State Verification (`ElementSnapshotStore`, `PostActionVerifier`)**:
  - Monotonic `snapshot_id` (`s1`, `s2`, ...) persisted in `snapshot_history.json` (last 20 snapshots). Supports `s<id>:@e<N>` and explicit `snapshot_id` validation (rejecting stale/superseded/expired/window-mismatched refs with `stale_snapshot`) while keeping bare `@eN` backward compatible.
  - `cux snapshot --since latest|<snapshot_id>` (MCP `since`) returns compact incremental element deltas (`+`/`-`/`~`) and modal/alert detection.
  - Mutating actions attach `verification_status` (`verified` / `delivered` / `refused` / `unverifiable` / `suspected_noop`) via lightweight AX/window probes without per-step Vision OCR.
- **Chromium 144+ `DevToolsActivePort` + TTL Debug Grants + `nav_epoch` (`CDPClient`, `BrowserDebugGrantManager`, `BrowserNavigationEpochTracker`)**:
  - Auto-discovers `DevToolsActivePort` across Chrome/Edge/Arc/Brave/Chromium user data directories (flattened browser-level WebSocket sessions) with legacy port `9222` CDP and AppleScript (incl. Safari) fallback.
  - Explicit time-bounded debug grants (`cux browser grant --ttl 30m`, `revoke`, `auth-status`; MCP `grant`/`revoke`/`auth_status`, `ttl_seconds`) refusing unauthorized/expired CDP attaches with `browser_auth_required` / `browser_grant_expired`.
  - Per-tab/target `nav_epoch` returned on reads/snapshots and verified before browser actions (`nav_epoch_mismatch` on mid-action navigation).
- **Hardened `cux_batch` (`BatchExecutionEngine`)**:
  - Whole-batch preflight validation (schema, command allowlist, `max_steps` cap, ref/snapshot freshness, `confirm` gate, focus-stealing shortcuts) with zero side effects on failure.
  - Mid-batch circuit breaker halting immediately on step failure, structured refusal, unexpected modal/sheet/alert/window switch, or configurable `stop_on_noop`.
  - Skips redundant intermediate full-tree AX diffs when `trailing_diff: true` and `stop_on_noop: false`, attaching a single trailing incremental snapshot diff receipt relative to pre-batch baseline on both completion and halt.

### ⚡ Multi-Agent Concurrency & Session Isolation
- **Session-Scoped Multi-Agent Engine (`ExecutionSessionContext`, `CommandConcurrencyCoordinator`)**:
  - Full isolation via `--session-id` (MCP: `session_id`, env: `CUX_SESSION_ID`) across snapshots (`@eN` / `sN`), virtual cursor, telemetry, focus receipts, billing records, and Mini PiP previews.
  - Distinct background target windows execute concurrently; running `cux bill --finish` closes only that agent's bill and PiP preview without tearing down sibling sessions or fading the active glow while others remain.
  - Agent display-name normalization (`dsh` / `dsh-mcp-client` -> `dsh`) across `cux_batch` steps so mixed CLI/MCP workflows share one bill without inheriting another agent's sticky model.

### 🎨 Configurable Mini PiP Layouts & Softened Gemini Aurora HUD
- **3 Live-Switchable Mini PiP Layouts & Sizing (`PiPLayoutGeometry`, `cux config`)**:
  - Switch live between **`stacked`**, **`tabbed`**, and **`grid2x2`** layouts and adjust single-window width (`220–480 pt`) via `cux config --pip-layout ... --pip-width ...` or the Control Center **「后台预览小窗设置 (Mini PiP)」** panel.
  - Automatic transparent-margin and TipKit padding cropping with strictly centered preview fitting.
- **Balanced Soft Screen-Edge Aurora Glow (`OverlayHUDController`)**:
  - Tuned to be clearly visible yet soft and non-glaring across both foreground and background operations (outer bloom `opacity 0.26–0.32`, `lineWidth 7.0`, `blur 10`; inner edge `opacity 0.48–0.54`, `lineWidth 2.0`, shadow `blue 0.28 r=6`; target window frame `opacity 0.55`, `lineWidth 1.5`, shadow `blue 0.24 r=5`).
  - Enabled screen-edge glow during background `.pipTargetWindow`, `.setActiveGlow`, and `.statusPill` events (without adding bottom pill clutter on background ops) and kept glow active until the final concurrent agent session finishes.
  - Translucent frosted-glass bottom status capsule (`showHalo: false`, light shadow).

### ✨ Added
- **20 MCP Server Tools** (up from 17): added `cux_stream_start`, `cux_stream_stop`, and `cux_stream_status` backed by `DesktopFrameStream` / `StreamingSession`.
- **Chrome DevTools Protocol (CDP) browser transport** (`CDPClient`, zero dependencies via `URLSessionWebSocketTask`): tabs, navigate, JS eval and trusted mouse clicks go through CDP when Chrome is reachable, falling back to AppleScript otherwise. `cux browser debug` launches Chrome with `--remote-debugging-port` and a dedicated profile; `cux browser status` reports the active transport.
- **DOM-first browser snapshots**: `cux snapshot --app "Google Chrome"` reads the page DOM (no screenshot, no OCR) and returns `@eN|dom|role|x,y|label` elements backed by stable `data-cux-ref` ids. Clicking a DOM element reports `ERR_ELEMENT_STALE` if the page changed. Use `--no-dom` / `dom:false` (or `--som`) for the AX + OCR path.
- **New CLI commands & flags**: `cux config`, `cux insights` (`UILearningTelemetry`), partial/full background window geometry flags (`cux apps --app <name> --x/--y/--width/--height`), and privacy-sanitized v1.2.0 demo GIFs embedded in `README.md` / `README_CN.md`.
- **Bundle & Plugin Metadata**: bumped `CFBundleVersion` to `5` and Codex plugin version to `1.2.0`.

### 🔧 Improved & Fixed
- Skipped cross-Space coordinate clicks now report `ERR_ACTION_NOT_DISPATCHED`. For native searches, `type --clear --require-focus` checks the specific AX field's focus and reads back the value without sending Return. Targetless input now requires a recognized editable focus unless explicitly forced.
- `snapshot` prints `# needs_human:` on re-auth / passkey / captcha pages, `# url:` for browsers and `# warn:` when the snapshot window is not the front window's active tab.
- `type` with no target fails with `ERR_NO_FOCUSED_FIELD` when AX says focus is not an editable field (`--force` overrides); typing into browser fields nudges key-event validators; DOM elements are typed via CDP key events or a React-safe native setter.
- `scroll` in browsers uses CDP wheel / DOM / keys posted to the process; new `scroll --to top|bottom`.
- Clicking elements labelled Delete / Transfer / 删除 … requires `--confirm` (`confirm=true` in MCP; disable with `CUX_CONFIRM_DESTRUCTIVE=0`).
- `browser navigate` opens a new tab by default (`--same-tab` to replace) and reports the tab it landed on; `browser tabs` caps output and supports `--tab <filter>`; `click X Y` accepts positional coordinates.
- Fixed retry telemetry attribution and unified agent/model billing across `cux_batch` steps.

## [1.1.0] - 2026-10-28

### ✨ Added
- **Multi-Monitor & Cross-Space Zero-Interruption Engine**:
  - In-place background execution when a target application resides on a secondary display or another macOS Space, without pulling windows across displays or triggering macOS Space switches (`AppKitDefined` subtype 1/4 guarded on off-Space windows).
  - Non-intrusive window unminimizing (`AppWorkspaceController.reopenAppWindowIfNeeded`): unminimizes Dock-hidden windows and tucks them directly below the user's active foreground window (`order(.below, relativeTo:)`) when on the same display, or operates them directly in place on another display.
  - Off-Space `AXWindow` discovery via Cocoa accessibility remote tokens (`_AXUIElementCreateWithRemoteToken`) in ~25ms.
- **Smart Foreground vs. Background HUD Adaptation**:
  - Automatically detects when the target application window is already frontmost and unobstructed on its display (`SyntheticFocusEnforcer.isWindowFrontmostOnScreen`), suppressing the redundant Mini PiP preview window and showing a clean window border glow with the virtual pointer and click ripple.
- **Automatic Chromium / Electron UI Zoom Coordinate Calibration (`WindowZoomTransform`)**:
  - Automatically detects non-100% UI zoom levels (e.g., `90%`, `110%`, `125%`) in Electron/Chromium applications by comparing `AXWindow` screen bounds against the inner `BrowserRootView` (`AXGroup`) CSS bounds, applying bidirectional coordinate scaling for both screen visual alignment and `AXUIElementCopyElementAtPosition` hit-testing.
- **Client-Side Real-Time Operator & Model Detection**:
  - Inspects the full process ancestry (`KERN_PROCARGS2` executable path, arguments, and environment) inside the `cux` CLI client prior to Unix Socket IPC dispatch, ensuring accurate, real-time `Agent · Model` attribution across Antigravity, OpenAI Codex, Claude Code, OpenClaw, OpenCode, Cursor, Windsurf, Pi, MiniMaxCode, and Harness.
- **Post-Action Incremental Snapshot Diffs**:
  - Action commands (`click`, `type`, `press`, `scroll`) automatically return compact incremental UI diffs (`added`, `removed`, `changed`, `focus`) while preserving stable `@e1..@eN` element references from the preceding full snapshot.

### 🔧 Improved & Fixed
- **Universal Rich-Text Editor & Send Button Handling**:
  - Added `activateRichTextEditor` and universal placeholder/send-button detection across ProseMirror, Slate, Lexical, Draft.js, and native AppKit/SwiftUI text inputs.
  - Geometry-aware per-`AXWebArea` element budget (`maxElements = 500`, 260 per `AXWebArea` branch) so dense main content panes never starve left navigation sidebars.
  - Centralized transparent overlay and enterprise watermark window filtering (`isOverlayHelperWindow`).
  - Removed target element rounded-rectangle clutter on click and streamlined foreground HUD prompts.

## [1.0.0] - 2026-10-26

### ✨ Added
- **Tri-Modal Hybrid Grounding Engine**:
  - Millisecond `AXUIElement` accessibility tree traversal + on-device Apple `Vision` OCR (`VNRecognizeTextRequest`, `zh-Hans`/`en-US`) + Set-of-Marks (SoM) annotated screenshot rendering.
  - Incremental `AX Diff` and perceptual `dHash` image deduplication to cut multimodal LLM token consumption by 60–80%.
- **Zero-Focus Background Virtual Cursor & Persistent Live PiP Preview**:
  - Operates background macOS applications (such as WeChat, Chrome, Finder, Notes) without stealing the user's physical mouse or bringing background windows to the front.
  - Persistent bottom-right **Live Picture-in-Picture (PiP) Preview Window** that stays continuously visible throughout multi-step Agent tasks (including LLM thinking intervals) and closes automatically when the task finishes (`cux bill --finish`).
  - One-click window summoning from the PiP preview window to bring the target app to the foreground.
- **Google Gemini (Mobile Live & Desktop) UI Design System**:
  - Unified `GeminiUITheme` with deep obsidian surfaces (`#0D0F15`), 4-stop Gemini Aurora gradients, concave 4-point Gemini sparkle icons (`✦`), and diffused ambient aurora halos.
  - 100% unified aerodynamic cyber-blade pointer (`UnifiedGeminiCursorView`) across both the desktop virtual cursor and the Mini PiP preview window.
  - Multi-monitor single-screen HUD lock: screen-edge aurora glow and bottom status capsule lock strictly onto the display currently being operated on.
- **Main Control Center Window (`cux dashboard`)**:
  - Manage per-app authorization allowlists, interactive app consent prompts, zero-focus browser DOM/JS bridge settings, and background virtual cursor preferences.
  - View historical session bills, step-by-step execution timelines, and cumulative KPI metrics.
- **End-to-End Task Session Billing (`cux bill`)**:
  - Tracks active Agent name and LLM model (`--agent` / `--model` self-reporting + automatic MCP/environment detection).
  - Dual duration metrics: **Total End-to-End Task Duration (including Agent LLM thinking time) + ComputerUse Tool Execution Duration**.
  - Input/output token accounting and real-time USD / CNY cost calculation.
- **17 Universal MCP Tools & CLI Subcommands**:
  - `status`, `apps`, `snapshot`, `click`, `move`, `type`, `press`, `scroll`, `drag`, `wait`, `batch`, `clipboard`, `browser`, `watch`, `workflow`, `audit`, `bill`, `dashboard`, `hud-demo`.
