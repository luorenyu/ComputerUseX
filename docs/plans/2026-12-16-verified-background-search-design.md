# Verified background search

Keep desktop Spaces and foreground focus under user control. A background click should distinguish a dispatched action from a coordinate click that was never sent. A successful dispatch by itself is not proof that an input has focus.

- Preserve native AX/DOM click paths across Spaces. If neither handles the action and macOS coordinate dispatch is skipped, return an explicit error. A batch must stop at that error.
- Add an opt-in `require_focus` / `--require-focus` mode for search and other non-submitting native text entry. Require a snapshot target, confirm it is an editable AX control, and read back both the focused element and final value. Do not fall back to typing into an unrelated field, use the clipboard, or submit. Make targetless keyboard entry fail when focus cannot be read, unless explicitly forced.
- For WeChat, select the main window by bundle ID, locate the top-left search field, enter a short keyword without Return, then inspect the search results separately. OCR may verify visible results but does not establish editable focus. If the app exposes no search field through AX, ask the user to open and fill search manually, then inspect it. Never infer “no contact” from an unsupported input or an absent match in the initial window.

Verify the cross-Space routing, the rejected focus/value cases, the no-submit request contract, and IPC/CLI forwarding through regression tests. Keep live testing read-only when the target cannot be proven or the installed daemon is not running the new build.
