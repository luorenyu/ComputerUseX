---
name: computer-use-x
description: "Controls macOS GUI applications and desktop interfaces using Tri-Modal Grounding (AXUIElement Accessibility Tree + Apple Vision OCR + Set-of-Marks annotated screenshots), smooth Bézier cursor trajectories, visual HUD feedback, and safe multi-language keyboard input. Use when the user asks to operate macOS apps, click buttons, fill native forms, inspect desktop windows, or automate GUI workflows."
---

# ComputerUseX (`cux`) — Desktop Computer Use Skill

`cux` gives AI Agents full desktop GUI perception and control on macOS with zero coordinate drift and visual HUD feedback.

## Core Workflow: Observe -> Act -> Verify -> Finish Bill

Always follow the **Snapshot (`@e1`) -> Action -> Verify -> Finish Bill** loop, and pass `--agent` and `--model` (e.g. `--agent "Antigravity" --model "Gemini 4 Argon Medium"`) on your first command so ComputerUseX displays your exact Agent & LLM Model in real time:

1. **Capture Tri-Modal Background Snapshot (with Agent & Model self-reporting)**:
   ```bash
   cux snapshot --app "WeChat" --compact --agent "Antigravity" --model "Gemini 4 Argon Medium"
   # Or with Set-of-Marks (SoM) annotated screenshot saved to disk:
   cux snapshot --app "WeChat" --som --output /tmp/cux_som.png
   ```
   `cux snapshot` returns numbered interactive elements (`@e1`, `@e2`, ...) combining the native `AXUIElement` tree and Apple `Vision` OCR, and opens the persistent bottom-right Mini PiP preview window for the entire duration of the task.
2. **Act by Element Reference (`@eX`) or Batch**:
   ```bash
   # Single click element @e3 with smooth Bézier virtual cursor:
   cux click @e3

   # Click and type Chinese/English/Emoji safely in background and press Return:
   cux type @e5 "ComputerUseX 桌面自动化" --clear --submit

   # Execute multiple steps in one batch:
   cux batch "click @e3" "snapshot --app com.tencent.xinWeChat --compact"
   ```
3. **Finalize Task & Close Preview Window (`cux bill --finish`)**:
   When the user's task is complete, ALWAYS run:
   ```bash
   cux bill --finish --agent "Antigravity" --model "Gemini 4 Argon Medium"
   ```
   This closes the bottom-right Mini PiP preview window and records the complete session bill (showing Total Task Duration + ComputerUse Tool Execution Duration, Token usage, and USD/CNY cost).

## Safety & Zero-Focus Guardrails
- **Refuse Rather Than Steal**: Actions default to background-only delivery and return structured `refusal_code` (`background_unavailable`, `target_occluded`, `window_scope_unproven`, `focus_required`, `stale_snapshot`, `confirmation_required`, `browser_auth_required`, `browser_grant_expired`, `nav_epoch_mismatch`, `batch_preflight_failed`, `batch_circuit_broken`) instead of clicking through foreground windows or stealing focus. Pass `focus: true` (`--focus`) only when explicitly safe and intended.
- **Versioned Refs & Verification**: Prefer `s<id>:@e<N>` refs (or `snapshot_id`), incremental diffs (`--since latest` / `since`), and inspect `verification_status` (`verified`, `delivered`, `refused`, `unverifiable`, `suspected_noop`).
- **Browser TTL Grants & `nav_epoch`**: Chromium 144+ `DevToolsActivePort` and legacy CDP require an active grant (`cux browser grant --ttl 30m`, revoke via `cux browser revoke`). Pass `nav_epoch` on browser mutations to reject navigation races (`nav_epoch_mismatch`).
- **Batch Safety**: `cux_batch` runs whole-batch preflight before executing any step, trips a circuit breaker on failure/refusal/modal/window switch/optional `stop_on_noop`, and returns one trailing incremental diff.
- **Never Steal Foreground Focus**: NEVER run bare `open <folder>`, `open -R <file>`, `open -a Finder`, or `osascript -e 'tell application ... to activate'` in shell while the user is working — macOS Finder ignores `-g` on folder paths and pulls Finder in front of the user's active window.
- **Headless Icon/Bundle Inspection First**: When checking `.app` icons, custom `Icon\r` resources, `.icns`, or `Info.plist`, prefer headless CLI (`sips`, `plutil`, `mdls`, `qlmanage -t`) over opening GUI folder windows. If a Finder window is truly required, use `cux apps --app Finder --path "<folder>"` (or MCP `cux_apps(app: "Finder", path: "<folder>")`) so ComputerUseX keeps Finder tucked behind the user's foreground window.
- **Kill Switch (`Option + Escape`)**: Immediately aborts any running agent action. Reset with `cux reset`.
- **Human Takeover Detection**: If the user physically moves the mouse while the agent is moving the pointer, `cux` yields control immediately with `ERR_HUMAN_TAKEOVER`.

## Search WeChat Contacts Without Sending

1. Snapshot `com.tencent.xinWeChat` (not the English display name, which can match a helper process). Use the main chat window's ID if there are multiple windows. `query` only filters observed UI; it does not search contacts.
2. Locate the **top-left search input**, not the right-hand message box. If there is a native AX input ref, run `cux type @eN "Bart" --clear --require-focus` (MCP: `target`, `text`, `clear: true`, `require_focus: true`). This requires verified focus and reads the exact value back. Do not use bare `type`, `--force`, `--submit`, or a separate Return to search.
3. Take another snapshot of the same window; verify the keyword in the search field and inspect the results list for the matching contact. Retry observation briefly if the list is loading. Do not conclude “not found” without observing a loaded result state. A hit in a conversation or message preview is not a contact result.
4. If the field is OCR-only or the tool reports `ERR_ACTION_NOT_DISPATCHED`, `ERR_NO_FOCUSED_FIELD`, or `ERR_INPUT_UNVERIFIED`, stop typing. Do not switch Spaces yourself. Ask the user to open the search box and enter the keyword manually, then verify the results in a fresh snapshot.
