import Foundation
import AppKit
import CoreGraphics

/// Captures the observable window delivery safety state at a target point prior to event synthesis.
public struct WindowDeliveryEnvironment: Sendable, Equatable {
    public var targetPid: Int32?
    public var targetWindowID: UInt32?
    public var targetAppName: String?
    public var isOnCurrentSpace: Bool
    public var isPointUnoccluded: Bool
    public var isWindowFrontmost: Bool
    public var occludingAppName: String?
    public var frontmostPid: Int32?
    public var hasLiveWindow: Bool

    public init(
        targetPid: Int32? = nil,
        targetWindowID: UInt32? = nil,
        targetAppName: String? = nil,
        isOnCurrentSpace: Bool,
        isPointUnoccluded: Bool,
        isWindowFrontmost: Bool = false,
        occludingAppName: String? = nil,
        frontmostPid: Int32? = nil,
        hasLiveWindow: Bool = true
    ) {
        self.targetPid = targetPid
        self.targetWindowID = targetWindowID
        self.targetAppName = targetAppName
        self.isOnCurrentSpace = isOnCurrentSpace
        self.isPointUnoccluded = isPointUnoccluded
        self.isWindowFrontmost = isWindowFrontmost
        self.occludingAppName = occludingAppName
        self.frontmostPid = frontmostPid
        self.hasLiveWindow = hasLiveWindow
    }
}

/// Pure background-first guardrail evaluator: refuses unsafe actions with structured
/// `RefusalDetails` instead of clicking through foreground windows, moving the physical mouse,
/// or stealing OS focus when the caller has not explicitly passed `focus: true`.
public enum BackgroundGuard {
    /// Canonical modifier+key combinations that steal foreground focus, switch Spaces,
    /// invoke global OS chrome, or trigger modal/window-level side effects.
    public static let focusRequiredShortcuts: Set<String> = [
        "cmd+l",
        "cmd+shift+g",
        "cmd+tab",
        "cmd+shift+tab",
        "cmd+space",
        "opt+space",
        "ctrl+space",
        "cmd+q",
        "cmd+h",
        "cmd+m",
        "cmd+w",
        "cmd+n",
        "cmd+t",
        "cmd+shift+n",
        "cmd+o",
        "cmd+s",
        "cmd+p",
        "cmd+,",
        "cmd+ctrl+f",
        "ctrl+left",
        "ctrl+right",
        "ctrl+up",
        "ctrl+down"
    ]

    /// Normalizes a shortcut string into sorted canonical modifiers (`cmd`, `ctrl`, `opt`, `shift`, `fn`) + key.
    public static func canonicalizeShortcut(_ combo: String) -> String {
        let rawParts = combo
            .lowercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var modifiers = Set<String>()
        var key = ""
        for part in rawParts {
            switch part {
            case "cmd", "command", "meta", "super": modifiers.insert("cmd")
            case "ctrl", "control": modifiers.insert("ctrl")
            case "opt", "option", "alt": modifiers.insert("opt")
            case "shift": modifiers.insert("shift")
            case "fn": modifiers.insert("fn")
            default: key = part
            }
        }
        let orderedMods = ["cmd", "ctrl", "opt", "shift", "fn"].filter { modifiers.contains($0) }
        return (orderedMods + (key.isEmpty ? [] : [key])).joined(separator: "+")
    }

    public static func isFocusRequiredShortcut(_ combo: String) -> Bool {
        let canonical = canonicalizeShortcut(combo)
        return focusRequiredShortcuts.contains(canonical)
    }

    /// Queries live macOS windowing state for a target `(point, pid, windowID, appName)`.
    public static func liveEnvironment(
        at point: ScreenPoint?,
        pid: Int32?,
        windowID: UInt32?,
        appName: String? = nil
    ) -> WindowDeliveryEnvironment {
        let effPid = pid ?? 0
        let effWid = windowID ?? 0
        let hasLiveWindow = effPid > 0 && effWid > 0
        let frontmostPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard hasLiveWindow else {
            return WindowDeliveryEnvironment(
                targetPid: pid,
                targetWindowID: windowID,
                targetAppName: appName,
                isOnCurrentSpace: false,
                isPointUnoccluded: false,
                isWindowFrontmost: false,
                occludingAppName: nil,
                frontmostPid: frontmostPid,
                hasLiveWindow: false
            )
        }
        let onCurrentSpace = SpaceFocusMonitor.shared.isWindowOnCurrentSpace(windowID: effWid, pid: effPid)
        let isFrontmost = SyntheticFocusEnforcer.shared.isWindowFrontmostOnScreen(windowID: effWid, pid: effPid)
        let isUnoccluded: Bool
        let occludingApp: String?
        if let pt = point, onCurrentSpace {
            isUnoccluded = SyntheticFocusEnforcer.shared.isPointUnoccludedOnScreen(at: pt, forPid: effPid)
            occludingApp = isUnoccluded ? nil : SyntheticFocusEnforcer.shared.occludingWindowInfo(at: pt, forPid: effPid)?.appName
        } else {
            isUnoccluded = isFrontmost && onCurrentSpace
            occludingApp = nil
        }
        return WindowDeliveryEnvironment(
            targetPid: effPid,
            targetWindowID: effWid,
            targetAppName: appName,
            isOnCurrentSpace: onCurrentSpace,
            isPointUnoccluded: isUnoccluded,
            isWindowFrontmost: isFrontmost,
            occludingAppName: occludingApp,
            frontmostPid: frontmostPid,
            hasLiveWindow: true
        )
    }

    public static func evaluatePress(
        combo: String,
        focus: Bool,
        env: WindowDeliveryEnvironment,
        hasTargetPid: Bool
    ) -> RefusalDetails? {
        if focus { return nil }
        if isFocusRequiredShortcut(combo) {
            let canonical = canonicalizeShortcut(combo)
            return RefusalDetails(
                refusalCode: .focusRequired,
                reason: "Shortcut '\(canonical)' can steal foreground focus, switch Spaces, or trigger OS-level dialogs and is refused in background mode.",
                suggestion: "Retry with focus: true (CLI: --focus) if you explicitly want to bring the target app to the front, or use a native AX/browser action instead.",
                requiresFocus: true,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID
            )
        }
        if !hasTargetPid || !env.hasLiveWindow {
            return RefusalDetails(
                refusalCode: .windowScopeUnproven,
                reason: "Cannot prove target window ownership for background shortcut '\(combo)'.",
                suggestion: "Take a fresh cux_snapshot scoped to the target app/window first, or pass focus: true (CLI: --focus).",
                requiresFocus: false,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID
            )
        }
        if !env.isOnCurrentSpace {
            return RefusalDetails(
                refusalCode: .windowScopeUnproven,
                reason: "Target window is on another desktop Space; background keyboard shortcut '\(combo)' cannot be proven safe without switching Spaces.",
                suggestion: "Bring the target window onto the current Space or explicitly retry with focus: true (CLI: --focus).",
                requiresFocus: true,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID
            )
        }
        return nil
    }

    public static func evaluateUploadFile(focus: Bool, targetApp: String?) -> RefusalDetails? {
        if focus { return nil }
        return RefusalDetails(
            refusalCode: .focusRequired,
            reason: "File upload via macOS NSOpenPanel relies on activating the target window and sending Cmd+Shift+G, which steals foreground focus.",
            suggestion: "Retry with focus: true (CLI: --focus) only after confirming it is safe to foreground the file dialog.",
            requiresFocus: true,
            targetApp: targetApp
        )
    }

    public static func evaluateCoordinateFallbackClick(
        focus: Bool,
        virtualCursor: Bool,
        nativeHandled: Bool,
        env: WindowDeliveryEnvironment
    ) -> RefusalDetails? {
        if nativeHandled { return nil }
        if !virtualCursor && !focus {
            return RefusalDetails(
                refusalCode: .focusRequired,
                reason: "Physical mouse click moves the user cursor and requires explicit focus permission.",
                suggestion: "Use default background virtual mode (AX/DOM), or pass focus: true (CLI: --focus) to allow physical pointer input.",
                requiresFocus: true,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID
            )
        }
        if focus { return nil }
        if !env.hasLiveWindow || (env.targetPid ?? 0) <= 0 || (env.targetWindowID ?? 0) == 0 {
            return RefusalDetails(
                refusalCode: .windowScopeUnproven,
                reason: "Background coordinate click refused because target window ownership (PID/windowID) could not be proven.",
                suggestion: "Capture a fresh cux_snapshot for the intended app/window, target an AX/DOM element ref, or pass focus: true (CLI: --focus).",
                requiresFocus: false,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID
            )
        }
        if !env.isOnCurrentSpace {
            return RefusalDetails(
                refusalCode: .windowScopeUnproven,
                reason: "Background click refused because the target window is on another desktop Space and no native AX/DOM action handled it.",
                suggestion: "Move the target window onto the current Space, park/dock it with cux_sandbox, or explicitly pass focus: true (CLI: --focus).",
                requiresFocus: true,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID
            )
        }
        if !env.isPointUnoccluded {
            let blocker = env.occludingAppName.map { " by '\($0)'" } ?? ""
            return RefusalDetails(
                refusalCode: .targetOccluded,
                reason: "Background coordinate click refused because the target point is occluded\(blocker); synthesizing a click could fail or leak to the foreground window.",
                suggestion: "Prefer a native AX/DOM element ref, park/uncover the window (cux_sandbox), or explicitly retry with focus: true (CLI: --focus).",
                requiresFocus: true,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID,
                occludingApp: env.occludingAppName
            )
        }
        return nil
    }

    public static func evaluateDrag(
        focus: Bool,
        axWindowMoveHandled: Bool,
        env: WindowDeliveryEnvironment
    ) -> RefusalDetails? {
        if axWindowMoveHandled || focus { return nil }
        if !env.hasLiveWindow {
            return RefusalDetails(
                refusalCode: .windowScopeUnproven,
                reason: "Drag refused because target window ownership could not be proven for background execution.",
                suggestion: "Take a fresh cux_snapshot scoped to the target window, or explicitly retry with focus: true (CLI: --focus).",
                requiresFocus: true,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID
            )
        }
        if !env.isOnCurrentSpace {
            return RefusalDetails(
                refusalCode: .windowScopeUnproven,
                reason: "Drag refused because the target window is on another desktop Space.",
                suggestion: "Move the target window onto the current Space or retry with focus: true (CLI: --focus).",
                requiresFocus: true,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID
            )
        }
        if !env.isPointUnoccluded {
            let blocker = env.occludingAppName.map { " by '\($0)'" } ?? ""
            return RefusalDetails(
                refusalCode: .targetOccluded,
                reason: "Drag refused because the start point is occluded\(blocker); physical drag would interact with the foreground window.",
                suggestion: "Uncover/park the target window with cux_sandbox or explicitly retry with focus: true (CLI: --focus).",
                requiresFocus: true,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID,
                occludingApp: env.occludingAppName
            )
        }
        return RefusalDetails(
            refusalCode: .backgroundUnavailable,
            reason: "Non-titlebar drag requires hardware cursor movement (.cghidEventTap), which is disallowed without focus: true.",
            suggestion: "Use titlebar dragging (background AX window move) or explicitly retry with focus: true (CLI: --focus).",
            requiresFocus: true,
            targetApp: env.targetAppName,
            targetWindowID: env.targetWindowID
        )
    }

    public static func evaluateScroll(
        focus: Bool,
        handledByNativeOrDOM: Bool,
        env: WindowDeliveryEnvironment
    ) -> RefusalDetails? {
        if handledByNativeOrDOM || focus { return nil }
        if !env.hasLiveWindow {
            return RefusalDetails(
                refusalCode: .windowScopeUnproven,
                reason: "Background scroll refused because target window ownership could not be proven.",
                suggestion: "Take a fresh cux_snapshot for the target window, or pass focus: true (CLI: --focus).",
                requiresFocus: false,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID
            )
        }
        if !env.isOnCurrentSpace {
            return RefusalDetails(
                refusalCode: .windowScopeUnproven,
                reason: "Background scroll refused because the target window is on another desktop Space and CDP/DOM scrolling was unavailable.",
                suggestion: "Bring the window onto the current Space, enable browser CDP, or retry with focus: true (CLI: --focus).",
                requiresFocus: true,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID
            )
        }
        if !env.isPointUnoccluded {
            let blocker = env.occludingAppName.map { " by '\($0)'" } ?? ""
            return RefusalDetails(
                refusalCode: .targetOccluded,
                reason: "Background scroll refused because the target point is occluded\(blocker); scroll events risk hitting the wrong window.",
                suggestion: "For browsers enable CDP/DOM scroll, uncover the window with cux_sandbox, or retry with focus: true (CLI: --focus).",
                requiresFocus: true,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID,
                occludingApp: env.occludingAppName
            )
        }
        return nil
    }

    public static func evaluateTypeFallback(
        focus: Bool,
        virtualCursor: Bool,
        handledByNativeOrDOM: Bool,
        env: WindowDeliveryEnvironment
    ) -> RefusalDetails? {
        if handledByNativeOrDOM || focus { return nil }
        if !virtualCursor {
            return RefusalDetails(
                refusalCode: .focusRequired,
                reason: "Physical keyboard typing uses global HID/pasteboard events and requires focus: true.",
                suggestion: "Use default background AX/DOM typing, or explicitly retry with focus: true (CLI: --focus).",
                requiresFocus: true,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID
            )
        }
        if !env.hasLiveWindow || (env.targetPid ?? 0) <= 0 {
            return RefusalDetails(
                refusalCode: .windowScopeUnproven,
                reason: "Background typing refused because target window ownership (PID/windowID) could not be proven.",
                suggestion: "Capture a fresh cux_snapshot and target an editable @eN ref, or retry with focus: true (CLI: --focus).",
                requiresFocus: false,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID
            )
        }
        if !env.isOnCurrentSpace {
            return RefusalDetails(
                refusalCode: .backgroundUnavailable,
                reason: "Background keyboard synthesis is unavailable for an off-Space window when native AX/DOM input did not succeed.",
                suggestion: "Move the window onto the current Space or explicitly retry with focus: true (CLI: --focus).",
                requiresFocus: true,
                targetApp: env.targetAppName,
                targetWindowID: env.targetWindowID
            )
        }
        return nil
    }

    public static func evaluateMove(focus: Bool, virtualCursor: Bool) -> RefusalDetails? {
        if !virtualCursor && !focus {
            return RefusalDetails(
                refusalCode: .focusRequired,
                reason: "Physical pointer move warps the user mouse cursor and is refused without focus: true.",
                suggestion: "Use default virtual cursor mode or explicitly retry with focus: true (CLI: --focus).",
                requiresFocus: true
            )
        }
        return nil
    }
}
