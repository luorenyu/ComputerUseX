import Foundation
import AppKit
import CoreGraphics

public final class KeyboardController: @unchecked Sendable {
    public static let shared = KeyboardController()

    private static let keyCodeTable: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
        "return": 36, "enter": 36,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45,
        "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
        "delete": 51, "backspace": 51,
        "escape": 53, "esc": 53,
        "f17": 64, "clear": 71,
        "f5": 96, "f6": 97, "f7": 98, "f3": 99, "f8": 100, "f9": 101, "f11": 103,
        "f13": 105, "f16": 106, "f14": 107, "f10": 109, "f12": 111, "f15": 113,
        "help": 114, "home": 115, "pageup": 116, "forwarddelete": 117, "f4": 118,
        "end": 119, "f2": 120, "pagedown": 121, "f1": 122,
        "left": 123, "arrowleft": 123,
        "right": 124, "arrowright": 124,
        "down": 125, "arrowdown": 125,
        "up": 126, "arrowup": 126
    ]

    private init() {}

    /// Parses a shortcut combo like `"cmd+shift+p"`, `"ctrl+c"`, `"enter"`, `"opt+space"`
    public static func parseShortcut(_ combo: String) throws -> (flags: CGEventFlags, keyCode: CGKeyCode) {
        let parts = combo
            .lowercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !parts.isEmpty else {
            throw OCUError(
                code: .invalidArguments,
                message: "Empty key shortcut specification.",
                recoveryHint: "Pass a key or shortcut like 'enter', 'cmd+c', 'cmd+shift+p'."
            )
        }

        var flags = CGEventFlags()
        var targetKey: String? = nil

        for part in parts {
            switch part {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            case "fn":
                flags.insert(.maskSecondaryFn)
            default:
                targetKey = part
            }
        }

        guard let keyName = targetKey, let code = keyCodeTable[keyName] else {
            throw OCUError(
                code: .invalidArguments,
                message: "Unrecognized key '\(targetKey ?? combo)' in shortcut '\(combo)'.",
                recoveryHint: "Use standard key names like 'a'-'z', '0'-'9', 'enter', 'tab', 'space', 'escape', 'up', 'down', 'left', 'right'."
            )
        }

        return (flags, code)
    }

    public func pressShortcut(_ combo: String, virtualCursor: Bool? = nil, focus: Bool = false) throws -> ActionOutcome {
        let startTime = Date()
        let isVirtual = virtualCursor ?? MouseController.shared.useVirtualCursorByDefault
        try KillSwitchMonitor.shared.verifySafeToProceed()
        let (flags, keyCode) = try Self.parseShortcut(combo)

        let targetPid = resolveTargetPid(forVirtualMode: isVirtual)
        let targetCtx = MouseController.shared.lastResolvedTargetContext
        let env = BackgroundGuard.liveEnvironment(
            at: nil,
            pid: targetPid,
            windowID: targetCtx?.windowID,
            appName: ElementSnapshotStore.shared.currentSnapshot()?.activeApp
        )
        if let refusal = BackgroundGuard.evaluatePress(
            combo: combo,
            focus: focus,
            env: env,
            hasTargetPid: (targetPid ?? 0) > 0
        ) {
            throw OCUError.refused(refusal)
        }

        KillSwitchMonitor.shared.emitHUDEvent(
            .statusPill(title: "⌨️ 按键 \(combo)", subtitle: nil)
        )

        let userFrontmostApp = NSWorkspace.shared.frontmostApplication
        if focus, let pid = targetPid, pid > 0,
           let running = NSRunningApplication(processIdentifier: pid),
           NSWorkspace.shared.frontmostApplication?.processIdentifier != pid {
            running.unhide()
            running.activate()
            Thread.sleep(forTimeInterval: 0.12)
        }
        if flags == .maskCommand && keyCode == 0, let pid = targetPid, pid > 0 {
            AXScanner.shared.selectAllInFocusedElement(pid: pid)
        }
        postKeyCode(keyCode, flags: flags, targetPid: targetPid)
        // Preserve the user's foreground app. Background/process-targeted key
        // delivery should not activate the target as a normal fallback.
        _ = userFrontmostApp // preserve context for telemetry; never activate a target as a key fallback
        let ms = Int(Date().timeIntervalSince(startTime) * 1000)
        KillSwitchMonitor.shared.logAction("⌨️ Pressed \(combo)")
        return ActionOutcome(
            action: "press",
            targetDescription: combo,
            elapsedMs: ms
        )
    }

    public func typeText(
        _ text: String,
        target: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        dx: Double? = nil,
        dy: Double? = nil,
        clearFirst: Bool = false,
        submit: Bool = false,
        imagePath: String? = nil,
        virtualCursor: Bool? = nil,
        force: Bool = false,
        requireFocus: Bool = false,
        focus: Bool = false,
        expectedSnapshotId: String? = nil,
        expectedNavEpoch: Int? = nil
    ) throws -> ActionOutcome {
        let startTime = Date()
        let isVirtual = virtualCursor ?? MouseController.shared.useVirtualCursorByDefault
        if isVirtual {
            try KillSwitchMonitor.shared.verifySafeToProceed()
        } else {
            try KillSwitchMonitor.shared.verifySafeToProceed()
        }

        let userFrontmostApp = NSWorkspace.shared.frontmostApplication
        let offsetX = dx ?? 0
        let offsetY = dy ?? 0
        let hasOffset = (abs(offsetX) > 0.1 || abs(offsetY) > 0.1)
        let hasNewlines = text.contains("\n") || text.contains("\r")
        let hasImageAttachment = (imagePath != nil && !imagePath!.isEmpty)

        if requireFocus {
            let parsedTarget = try target.map { try ElementSnapshotStore.parseElementReference($0, explicitSnapshotId: expectedSnapshotId) }
            guard isVirtual, !force, !submit, clearFirst, !hasOffset, x == nil, y == nil,
                  !hasImageAttachment, !hasNewlines, !text.isEmpty,
                  let parsedTarget, parsedTarget.isElementRef else {
                throw OCUError(code: .invalidArguments,
                               message: "Verified input requires an explicit native field ref, --clear, and nonempty single-line text; it never submits.",
                               recoveryHint: "Use type @eN <text> --clear --require-focus without coordinates, --submit or --force.")
            }
            let resolved = try ElementSnapshotStore.shared.resolveValidatedTarget(
                target ?? parsedTarget.raw,
                expectedSnapshotId: expectedSnapshotId
            )
            let field = resolved.element
            try KillSwitchMonitor.shared.verifyAppAllowed(field.appName)
            try AXScanner.shared.replaceValueWithVerifiedFocus(of: field, text: text)
            return ActionOutcome(
                action: "type(ax-verified)",
                targetDescription: field.ref,
                point: field.centerPoint,
                details: "focus=verified, value=verified, submit=false",
                elapsedMs: Int(Date().timeIntervalSince(startTime) * 1000),
                verificationStatus: .verified,
                verificationReason: "Target AX field focus and exact value read-back verified.",
                snapshotId: resolved.snapshot.snapshotId
            )
        }

        let restoreUserFocusIfNeeded: (Int32?) -> Void = { pid in
            guard isVirtual,
                  let userApp = userFrontmostApp,
                  let tPid = pid,
                  userApp.processIdentifier != tPid else {
                return
            }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == tPid {
                userApp.activate()
            }
        }

        // DOM-backed element (from a DOM-first browser snapshot): type through the page so it receives real input events.
        if !hasImageAttachment, !text.isEmpty,
           let targetRef = target, !targetRef.isEmpty {
            let resolvedDOM = try ElementSnapshotStore.shared.resolveValidatedTarget(
                targetRef,
                expectedSnapshotId: expectedSnapshotId
            )
            if resolvedDOM.element.source == .dom, let domRef = resolvedDOM.element.domRef {
                let domEl = resolvedDOM.element
                do {
                    let preview = text.count > 28 ? String(text.prefix(28)) + "..." : text
                    let domOutcome = try ActionVisualChoreographer.shared.performVisualClick(
                        at: domEl.centerPoint,
                        targetRect: domEl.frame,
                        targetLabel: domEl.label,
                        statusTitle: "⌨️ [DOM输入] \"\(preview)\"",
                        statusSubtitle: submit ? "输入后自动提交" : nil,
                        button: .left,
                        clickCount: 1,
                        windowID: domEl.windowID,
                        pid: domEl.pid,
                        windowBounds: nil,
                        virtualCursor: isVirtual
                    ) {
                        try BrowserBridgeController.shared.typeIntoDOMRef(
                            domRef,
                            text: text,
                            clearFirst: clearFirst,
                            submit: submit,
                            browser: domEl.appName,
                            expectedNavEpoch: expectedNavEpoch ?? resolvedDOM.snapshot.navEpoch
                        )
                    }
                    return ActionOutcome(
                        action: domOutcome.action,
                        targetDescription: "\(domEl.ref) [\(domEl.role): \(domEl.label)]",
                        point: domEl.centerPoint,
                        details: domOutcome.details,
                        elapsedMs: Int(Date().timeIntervalSince(startTime) * 1000),
                        snapshotId: resolvedDOM.snapshot.snapshotId
                    )
                } catch let err as OCUError where err.code == .elementStale || err.code == .navEpochMismatch || err.code == .browserAuthRequired || err.code == .browserGrantExpired {
                    throw err
                } catch {
                    // DOM transport unavailable: fall through to the AX / keyboard paths.
                }
            }
        }

        // Fast Path A: When targeting an AX text field in virtual mode with no relative offset, try setting
        // kAXValueAttribute / kAXSelectedTextAttribute directly so background Cocoa/Electron apps
        // receive text (including multiline text) without stealing OS focus, switching Spaces, or touching clipboard.
        // Skip Fast Path A for browser rich-text/textarea controls (which reject direct AXValue writes) and when text
        // starts with "@" (mention popup trigger) or includes an image attachment.
        var attemptedNativeAXForTarget = false
        if isVirtual && !hasOffset && !text.hasPrefix("@") && !hasImageAttachment && !text.isEmpty,
           let targetRef = target, !targetRef.isEmpty,
           let el = try? ElementSnapshotStore.shared.resolveTarget(targetRef, expectedSnapshotId: expectedSnapshotId),
           el.source == .ax,
           !(BrowserBridgeController.shared.isBrowserApp(el.appName, pid: el.pid) && el.role == "textarea") {
            let winCtx = SyntheticFocusEnforcer.shared.resolveTargetWindow(
                at: el.centerPoint,
                preferredPid: el.pid,
                preferredAppName: el.appName
            )
            if AXScanner.shared.resolveLiveAXElement(for: el.ref, pid: el.pid) != nil {
                attemptedNativeAXForTarget = true
                let preview = text.count > 28 ? String(text.prefix(28)) + "..." : text
                if let wc = winCtx {
                    MouseController.shared.saveTargetContext(pid: wc.pid, windowID: wc.windowID, bounds: wc.bounds, appName: wc.appName)
                    KillSwitchMonitor.shared.emitHUDEvent(
                        .pipTargetWindow(pid: wc.pid, windowID: wc.windowID, appName: wc.appName, windowTitle: nil, windowBounds: wc.bounds)
                    )
                }
                let nativeSetOk: Bool = try ActionVisualChoreographer.shared.performVisualClick(
                    at: el.centerPoint,
                    targetRect: el.frame,
                    targetLabel: el.label,
                    statusTitle: "⌨️ [后台输入] \"\(preview)\"",
                    statusSubtitle: submit ? "输入后自动回车" : nil,
                    button: .left,
                    clickCount: 1,
                    windowID: winCtx?.windowID ?? el.windowID,
                    pid: el.pid,
                    windowBounds: winCtx?.bounds,
                    virtualCursor: true
                ) {
                    var ok = AXScanner.shared.performNativeSetValue(
                        ref: el.ref,
                        value: text,
                        clearFirst: clearFirst,
                        submit: submit,
                        pid: el.pid
                    )
                    if !ok {
                        _ = AXScanner.shared.performNativePress(ref: el.ref, pid: el.pid)
                        Thread.sleep(forTimeInterval: 0.04)
                        ok = AXScanner.shared.performNativeSetValue(
                            ref: el.ref,
                            value: text,
                            clearFirst: clearFirst,
                            submit: submit,
                            pid: el.pid
                        )
                    }
                    return ok
                }
                if nativeSetOk {
                    restoreUserFocusIfNeeded(el.pid)
                    if BrowserBridgeController.shared.isBrowserApp(el.appName, pid: el.pid) {
                        // AX value writes do not fire key events; pages that validate on keydown/keyup (or toggle
                        // buttons that way) never see the text. A bare Shift tap is side-effect free but wakes them up.
                        postKeyCode(56, flags: [], targetPid: el.pid)
                    }
                    if submit {
                        Thread.sleep(forTimeInterval: 0.05)
                        if !pressSendButtonVisually(pid: el.pid, windowID: winCtx?.windowID ?? el.windowID, windowBounds: winCtx?.bounds, virtualCursor: true) {
                            if let wc = winCtx {
                                SyntheticFocusEnforcer.shared.enforceBackgroundFocus(
                                    pid: wc.pid,
                                    windowID: wc.windowID,
                                    windowBounds: wc.bounds,
                                    activationPoint: el.centerPoint
                                )
                            }
                            Thread.sleep(forTimeInterval: 0.04)
                            postKeyCode(36, flags: [], targetPid: el.pid)
                        }
                    }
                    let ms = Int(Date().timeIntervalSince(startTime) * 1000)
                    KillSwitchMonitor.shared.logAction("⌨️ [AXValue] Typed \"\(preview)\" -> \(el.ref)")
                    return ActionOutcome(
                        action: "type(ax-native)",
                        targetDescription: "\(el.ref) [\(el.role): \(el.label)]",
                        point: el.centerPoint,
                        details: "length=\(text.count), submit=\(submit), mode=ax-value-background",
                        elapsedMs: ms
                    )
                }
            }
        }

        var clickedPoint: ScreenPoint? = nil
        var targetDesc = target ?? "focused field"
        if (target != nil && !target!.isEmpty) || (x != nil && y != nil) {
            let clickRes = try MouseController.shared.click(
                target: target,
                x: x,
                y: y,
                dx: dx,
                dy: dy,
                button: .left,
                clickCount: 1,
                virtualCursor: isVirtual,
                focus: focus,
                expectedSnapshotId: expectedSnapshotId
            )
            clickedPoint = clickRes.point
            targetDesc = clickRes.targetDescription
            Thread.sleep(forTimeInterval: 0.06)
        }

        let targetPid = resolveTargetPid(forVirtualMode: isVirtual)
        let targetCtx = MouseController.shared.lastResolvedTargetContext

        // Fast Path B: Position-based AXValue injection or Browser DOM injection for raw coordinates (e.g. type 2900 882)
        // or OCR elements in background browsers/apps, preventing keystrokes from leaking into the browser address bar!
        if isVirtual, let pid = targetPid, pid > 0 {
            // Never guess a position: with no target/coordinates the text goes to the focused field only.
            let effectivePt = clickedPoint
            if let pt = effectivePt {
                if !attemptedNativeAXForTarget && !text.hasPrefix("@") && !hasNewlines && !hasImageAttachment && !text.isEmpty &&
                    AXScanner.shared.performNativeSetValueAtPosition(pid: pid, point: pt, value: text, submit: submit) {
                    if submit {
                        Thread.sleep(forTimeInterval: 0.05)
                        if !pressSendButtonVisually(pid: pid, windowID: targetCtx?.windowID, windowBounds: targetCtx?.bounds, virtualCursor: true) {
                            postKeyCode(36, flags: [], targetPid: pid)
                        }
                    }
                    restoreUserFocusIfNeeded(pid)
                    if BrowserBridgeController.shared.isBrowserApp(nil, pid: pid) {
                        // See Fast Path A: wake key-event based page validators after the AX value write.
                        postKeyCode(56, flags: [], targetPid: pid)
                    }
                    let preview = text.count > 28 ? String(text.prefix(28)) + "..." : text
                    KillSwitchMonitor.shared.emitHUDEvent(
                        .statusPill(title: "⌨️ [后台输入] \"\(preview)\"", subtitle: submit ? "输入后自动回车" : nil)
                    )
                    let ms = Int(Date().timeIntervalSince(startTime) * 1000)
                    KillSwitchMonitor.shared.logAction("⌨️ [AXValue@Pos] Typed \"\(preview)\" at (\(Int(pt.x)),\(Int(pt.y)))")
                    return ActionOutcome(
                        action: "type(ax-pos)",
                        targetDescription: targetDesc,
                        point: pt,
                        details: "length=\(text.count), submit=\(submit), mode=ax-pos-background",
                        elapsedMs: ms
                    )
                }
                if !hasImageAttachment && !text.isEmpty &&
                   BrowserBridgeController.shared.isBrowserApp(nil, pid: pid),
                   BrowserBridgeController.shared.typeAtScreenPoint(
                       text: text,
                       point: pt,
                       windowBounds: targetCtx?.bounds,
                       clearFirst: clearFirst,
                       submit: submit,
                       browser: NSRunningApplication(processIdentifier: pid)?.localizedName
                   ) {
                    restoreUserFocusIfNeeded(pid)
                    let preview = text.count > 28 ? String(text.prefix(28)) + "..." : text
                    KillSwitchMonitor.shared.emitHUDEvent(
                        .statusPill(title: "⌨️ [DOM输入] \"\(preview)\"", subtitle: submit ? "输入后自动回车" : nil)
                    )
                    let ms = Int(Date().timeIntervalSince(startTime) * 1000)
                    KillSwitchMonitor.shared.logAction("⌨️ [BrowserDOM] Typed \"\(preview)\" at (\(Int(pt.x)),\(Int(pt.y)))")
                    return ActionOutcome(
                        action: "type(browser-dom)",
                        targetDescription: targetDesc,
                        point: pt,
                        details: "length=\(text.count), submit=\(submit), mode=browser-dom-background",
                        elapsedMs: ms
                    )
                }
            }
        }

        if !focus {
            let env = BackgroundGuard.liveEnvironment(
                at: clickedPoint,
                pid: targetPid,
                windowID: targetCtx?.windowID,
                appName: ElementSnapshotStore.shared.currentSnapshot()?.activeApp
            )
            if let refusal = BackgroundGuard.evaluateTypeFallback(
                focus: false,
                virtualCursor: isVirtual,
                handledByNativeOrDOM: false,
                env: env
            ) {
                throw OCUError.refused(refusal)
            }
        }

        if isVirtual, let ctx = targetCtx {
            SyntheticFocusEnforcer.shared.enforceBackgroundFocus(
                pid: ctx.pid,
                windowID: ctx.windowID,
                windowBounds: ctx.bounds,
                activationPoint: clickedPoint ?? ctx.bounds.center
            )
            // Re-assert Accessibility focus on the target text field AFTER enforceBackgroundFocus so AppKitDefined
            // subtype 1/4 never resets focus back to an outer container before keystrokes arrive!
            if let tRef = target, !tRef.isEmpty,
               let el = try? ElementSnapshotStore.shared.resolveTarget(tRef, expectedSnapshotId: expectedSnapshotId),
               el.source == .ax {
                _ = AXScanner.shared.performNativePress(ref: el.ref, pid: el.pid)
            } else if let pt = clickedPoint {
                AXScanner.shared.focusElementAtPosition(pid: ctx.pid, point: pt)
            }
            Thread.sleep(forTimeInterval: 0.04)
        }

        // Check after synthetic focus setup, not before it. Unknown focus is not permission to type.
        if !force, clickedPoint == nil, (target == nil || target!.isEmpty) {
            let pid = targetPid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
            let role = pid.flatMap { AXScanner.shared.focusedElementRole(pid: $0) }
            guard AXScanner.isEditableTextRole(role) else {
                throw OCUError(code: .noFocusedField,
                               message: "Could not confirm editable focus (\(role ?? "unknown")); no text was entered.",
                               recoveryHint: "Pass a fresh field ref with --clear --require-focus for search. Do not force input into an unverified field.")
            }
        }

        let preview = text.count > 28 ? String(text.prefix(28)) + "..." : (text.isEmpty && hasImageAttachment ? "[Image Attachment]" : text)
        KillSwitchMonitor.shared.emitHUDEvent(
            .statusPill(title: "⌨️ 输入文本: \"\(preview)\"", subtitle: submit ? "输入后自动回车" : nil)
        )

        if clearFirst {
            // Select all via AX (works in background Electron/AppKit without menu bar) + Cmd+A then Backspace
            let hasContentToClear: Bool
            if let pid = targetPid, pid > 0 {
                hasContentToClear = AXScanner.shared.selectAllInFocusedElement(pid: pid)
            } else {
                hasContentToClear = true
            }
            if hasContentToClear {
                postKeyCode(0, flags: .maskCommand, targetPid: targetPid)
                Thread.sleep(forTimeInterval: 0.03)
                postKeyCode(51, flags: [], targetPid: targetPid)
                Thread.sleep(forTimeInterval: 0.03)
            }
        }

        // Safe Unicode / clipboard transaction for reliable Chinese/Emoji/multiline injection
        if !text.isEmpty {
            injectTextViaSafePasteboardOrUnicode(text, targetPid: targetPid)
        }

        // Optional image attachment paste (`--image <path>`) with clipboard preservation
        if let imgPath = imagePath, !imgPath.isEmpty {
            if !text.isEmpty {
                postKeyCode(36, flags: .maskShift, targetPid: targetPid)
                Thread.sleep(forTimeInterval: 0.04)
            }
            try pasteImageFile(at: imgPath, targetPid: targetPid)
        }

        if submit {
            // Allow 80ms for ProseMirror/Slate/Lexical DOM state to update and remove `send-button-container--disable`
            Thread.sleep(forTimeInterval: 0.08)
            if let pid = targetPid,
               pressSendButtonVisually(pid: pid, windowID: targetCtx?.windowID, windowBounds: targetCtx?.bounds, virtualCursor: isVirtual) {
                // Sent via choreographed click + native AXPressAction on send-button-container
            } else {
                postKeyCode(36, flags: [], targetPid: targetPid) // Return key
            }
            if hasOffset,
               let targetRef = target,
               let anchorEl = try? ElementSnapshotStore.shared.resolveTarget(targetRef),
               (anchorEl.label.contains("发送") || anchorEl.label.lowercased() == "send") {
                Thread.sleep(forTimeInterval: 0.06)
                _ = try? MouseController.shared.click(
                    target: anchorEl.ref,
                    button: .left,
                    clickCount: 1,
                    virtualCursor: isVirtual
                )
            }
        }

        restoreUserFocusIfNeeded(targetPid)
        let ms = Int(Date().timeIntervalSince(startTime) * 1000)
        KillSwitchMonitor.shared.logAction("⌨️ Typed \"\(preview)\"")
        return ActionOutcome(
            action: "type",
            targetDescription: targetDesc,
            point: clickedPoint,
            details: "length=\(text.count), submit=\(submit), mode=\(isVirtual ? "virtual" : "physical")",
            elapsedMs: ms
        )
    }

    /// Scrolls a background app (typically a browser page) with keyboard events posted straight to `pid`.
    /// Wheel events go to whichever window is under the cursor, so they miss covered windows; keys do not.
    public func scrollWithKeys(dx: Double, dy: Double, to: String?, pid: Int32, pageHeight: Double) -> String {
        func tap(_ code: CGKeyCode, times: Int) {
            for _ in 0..<max(1, times) {
                postKeyCode(code, flags: [], targetPid: pid)
                Thread.sleep(forTimeInterval: 0.025)
            }
        }
        if let dest = to?.lowercased() {
            tap(dest == "top" ? 115 : 119, times: 1) // Home / End
            return "key \(dest == "top" ? "Home" : "End")"
        }
        var parts: [String] = []
        if abs(dy) > 0.5 {
            let page = max(300.0, pageHeight * 0.875)
            let down = dy < 0
            if abs(dy) >= page * 0.5 {
                let n = min(40, max(1, Int((abs(dy) / page).rounded())))
                tap(down ? 121 : 116, times: n) // PageDown / PageUp
                parts.append("\(n)x Page\(down ? "Down" : "Up")")
            } else {
                let n = min(30, max(1, Int((abs(dy) / 40.0).rounded())))
                tap(down ? 125 : 126, times: n) // Down / Up arrow
                parts.append("\(n)x \(down ? "Down" : "Up")")
            }
        }
        if abs(dx) > 0.5 {
            let right = dx < 0
            let n = min(30, max(1, Int((abs(dx) / 40.0).rounded())))
            tap(right ? 124 : 123, times: n)
            parts.append("\(n)x \(right ? "Right" : "Left")")
        }
        return "keys " + parts.joined(separator: ", ")
    }

    private func pressSendButtonVisually(
        pid: Int32,
        windowID: UInt32?,
        windowBounds: ScreenRect?,
        virtualCursor: Bool
    ) -> Bool {
        guard let btn = AXScanner.shared.findEnabledSendButton(pid: pid) else {
            return false
        }
        if let frame = btn.frame, frame.width > 4, frame.height > 4 {
            let pressed = try? ActionVisualChoreographer.shared.performVisualClick(
                at: frame.center,
                targetRect: frame,
                targetLabel: btn.label,
                statusTitle: "📤 点击发送「\(btn.label)」",
                button: .left,
                clickCount: 1,
                windowID: windowID,
                pid: pid,
                windowBounds: windowBounds,
                virtualCursor: virtualCursor
            ) {
                AXScanner.shared.pressAXElement(btn.element, pid: pid)
            }
            return pressed ?? false
        }
        return AXScanner.shared.pressAXElement(btn.element, pid: pid)
    }

    private func resolveTargetPid(forVirtualMode isVirtual: Bool) -> Int32? {
        guard isVirtual else { return nil }
        if let ctxPid = MouseController.shared.lastResolvedTargetContext?.pid, ctxPid > 0 {
            return ctxPid
        }
        if let snapPid = ElementSnapshotStore.shared.currentSnapshot()?.activePid, snapPid > 0 {
            return snapPid
        }
        return nil
    }

    private func injectTextViaSafePasteboardOrUnicode(_ text: String, targetPid: Int32?) {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        // When typing into a background application (targetPid != nil), prefer AX Edit->Paste menu injection for longer
        // strings, multiline payloads, or browsers (whose rich editors/contenteditable drop fast Unicode key chunks),
        // falling back to direct per-PID Unicode key events when menu paste is unavailable.
        // For multiline Unicode fallback, send `Shift+Enter` (`keyCode 36`, `.maskShift`) between lines so chat inputs
        // (Feishu, WeChat, Slack) insert soft line breaks instead of prematurely submitting.
        if let pid = targetPid {
            if (normalized.count > 12 || lines.count > 1 || BrowserBridgeController.shared.isBrowserApp(nil, pid: pid)),
               AXScanner.shared.performMenuItemPasteWithString(pid: pid, text: normalized) {
                return
            }
            for (lineIdx, line) in lines.enumerated() {
                let utf16 = Array(line.utf16)
                let chunkSize = 20
                var idx = 0
                while idx < utf16.count {
                    let end = min(idx + chunkSize, utf16.count)
                    var slice = Array(utf16[idx..<end])
                    if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                       let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                        down.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                        up.keyboardSetUnicodeString(stringLength: slice.count, unicodeString: &slice)
                        down.postToPid(pid)
                        Thread.sleep(forTimeInterval: 0.012)
                        up.postToPid(pid)
                        Thread.sleep(forTimeInterval: 0.012)
                    }
                    idx = end
                }
                if lineIdx + 1 < lines.count {
                    postKeyCode(36, flags: .maskShift, targetPid: pid)
                    Thread.sleep(forTimeInterval: 0.025)
                }
            }
            return
        }

        let pasteboard = NSPasteboard.general
        let previousString = pasteboard.string(forType: .string)

        pasteboard.clearContents()
        if pasteboard.setString(normalized, forType: .string) {
            Thread.sleep(forTimeInterval: 0.02)
            // Post Cmd+V (keyCode 9 = 'v')
            postKeyCode(9, flags: .maskCommand, targetPid: targetPid)
            Thread.sleep(forTimeInterval: 0.09)

            // Restore user's original clipboard content
            pasteboard.clearContents()
            if let old = previousString {
                pasteboard.setString(old, forType: .string)
            }
        } else {
            // Fallback to direct Unicode keyboard event
            let utf16 = Array(normalized.utf16)
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
               let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: utf16)
                if let pid = targetPid {
                    down.postToPid(pid)
                    up.postToPid(pid)
                } else {
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                }
            }
        }
    }

    /// Loads an image file into `NSPasteboard.general`, triggers Paste via Accessibility Menu Bar (`performMenuItemPaste`)
    /// or `Cmd+V`, and restores the user's previous clipboard contents.
    private func pasteImageFile(at path: String, targetPid: Int32?) throws {
        let expandedPath = (path as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expandedPath),
              let image = NSImage(contentsOfFile: expandedPath) else {
            throw OCUError(
                code: .invalidArguments,
                message: "Could not load image file at '\(path)'.",
                recoveryHint: "Verify that the image file path exists and is a valid PNG/JPEG/TIFF image."
            )
        }

        let pasteboard = NSPasteboard.general
        let savedString = pasteboard.string(forType: .string)
        let savedTiff = pasteboard.data(forType: .tiff)

        pasteboard.clearContents()
        pasteboard.writeObjects([image])
        Thread.sleep(forTimeInterval: 0.04)

        if let pid = targetPid, pid > 0 {
            if !AXScanner.shared.performMenuItemPaste(pid: pid) {
                postKeyCode(9, flags: .maskCommand, targetPid: pid)
            }
        } else {
            postKeyCode(9, flags: .maskCommand, targetPid: nil)
        }

        Thread.sleep(forTimeInterval: 0.22)

        pasteboard.clearContents()
        if let oldStr = savedString {
            pasteboard.setString(oldStr, forType: .string)
        } else if let oldTiff = savedTiff, let oldImg = NSImage(data: oldTiff) {
            pasteboard.writeObjects([oldImg])
        }
    }

    private func postKeyCode(_ keyCode: CGKeyCode, flags: CGEventFlags, targetPid: Int32? = nil) {
        if let pid = targetPid {
            SyntheticFocusEnforcer.shared.postSynthesizedKeyCode(keyCode, flags: flags, toPid: pid)
            return
        }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) else {
            return
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.018)
        up.post(tap: .cghidEventTap)
    }
}
