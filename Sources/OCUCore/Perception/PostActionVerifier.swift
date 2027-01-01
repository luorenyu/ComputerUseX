import Foundation
import AppKit
import ApplicationServices

public enum ActionDispatchKind: String, Sendable, Equatable {
    case nativeAX
    case browserDOM
    case browserCDP
    case synthesizedWindowEvent
    case hidForeground
    case windowAXMove
    case none
}

public struct LightweightProbeState: Equatable, Sendable {
    public var appName: String?
    public var pid: Int32?
    public var windowID: UInt32?
    public var windowTitle: String?
    public var focusedRole: String?
    public var focusedValue: String?
    public var targetValue: String?
    public var targetFocused: Bool?
    public var targetEnabled: Bool?
    public var sheetCount: Int
    public var pageURL: String?
    public var navEpoch: Int?
    public var probeSucceeded: Bool

    public init(
        appName: String? = nil,
        pid: Int32? = nil,
        windowID: UInt32? = nil,
        windowTitle: String? = nil,
        focusedRole: String? = nil,
        focusedValue: String? = nil,
        targetValue: String? = nil,
        targetFocused: Bool? = nil,
        targetEnabled: Bool? = nil,
        sheetCount: Int = 0,
        pageURL: String? = nil,
        navEpoch: Int? = nil,
        probeSucceeded: Bool = false
    ) {
        self.appName = appName
        self.pid = pid
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.focusedRole = focusedRole
        self.focusedValue = focusedValue
        self.targetValue = targetValue
        self.targetFocused = targetFocused
        self.targetEnabled = targetEnabled
        self.sheetCount = sheetCount
        self.pageURL = pageURL
        self.navEpoch = navEpoch
        self.probeSucceeded = probeSucceeded
    }
}

/// Lightweight AX/window-state post-action verifier classifying outcomes into
/// `verified`, `delivered`, `refused`, `unverifiable`, or `suspected_noop`
/// without invoking heavy full-screen Vision OCR on every step.
public enum PostActionVerifier {
    public static func inferDispatchKind(fromAction action: String, details: String? = nil) -> ActionDispatchKind {
        let lower = action.lowercased()
        let lowerDetails = (details ?? "").lowercased()
        if lower.contains("cdp") { return .browserCDP }
        if lower.contains("dom") { return .browserDOM }
        if lowerDetails.contains("ax-window-move") { return .windowAXMove }
        if lower.contains("ax-native") || lower.contains("ax-pos") || lower.contains("ax-verified") || lower.contains("secondary_action") {
            return .nativeAX
        }
        if lower.contains("virtual") || lower == "press" || lower == "scroll" {
            return .synthesizedWindowEvent
        }
        if lower == "click" || lower == "drag" || lower == "type" || lower == "upload_file" {
            return .hidForeground
        }
        return .none
    }

    public static func classify(
        action: String,
        dispatchKind: ActionDispatchKind,
        expectedText: String? = nil,
        preState: LightweightProbeState?,
        postState: LightweightProbeState?,
        diff: PostActionDiffResult? = nil,
        frameChanged: Bool? = nil,
        refused: Bool = false,
        diffDeferred: Bool = false
    ) -> (status: ActionVerificationStatus, reason: String) {
        if refused {
            return (.refused, "Action refused by safety or scope guard before side effects.")
        }

        let lowerAction = action.lowercased()
        if lowerAction.contains("ax-verified") {
            return (.verified, "Target AX field focus and exact value read-back verified.")
        }

        var changeReasons: [String] = []
        if frameChanged == true {
            changeReasons.append("frame changed")
        }
        if let d = diff, d.uiChanged {
            changeReasons.append("AX diff (+\(d.addedCount) ~\(d.changedCount) -\(d.removedCount))")
        }
        if let pre = preState, let post = postState, post.probeSucceeded {
            if pre.windowTitle != post.windowTitle && post.windowTitle != nil {
                changeReasons.append("window title changed")
            }
            if pre.pageURL != post.pageURL && post.pageURL != nil {
                changeReasons.append("page URL changed")
            }
            if pre.navEpoch != post.navEpoch && post.navEpoch != nil {
                changeReasons.append("nav_epoch changed")
            }
            if pre.sheetCount != post.sheetCount {
                changeReasons.append("sheet count changed (\(pre.sheetCount)->\(post.sheetCount))")
            }
            if pre.focusedRole != post.focusedRole && post.focusedRole != nil {
                changeReasons.append("focus role changed")
            }
            if pre.focusedValue != post.focusedValue && post.focusedValue != nil {
                changeReasons.append("focused value changed")
            }
            if pre.targetValue != post.targetValue && post.targetValue != nil {
                changeReasons.append("target value changed")
            }
            if pre.targetFocused != post.targetFocused && post.targetFocused != nil {
                changeReasons.append("target focus changed")
            }
            if pre.targetEnabled != post.targetEnabled && post.targetEnabled != nil {
                changeReasons.append("target enabled changed")
            }
        }

        if lowerAction.hasPrefix("type"), let expected = expectedText, !expected.isEmpty,
           let post = postState, post.probeSucceeded {
            let cleanExpected = expected.trimmingCharacters(in: .whitespacesAndNewlines)
            if let tv = post.targetValue, !cleanExpected.isEmpty, tv.contains(cleanExpected) {
                return (.verified, "Target AX value read-back contains expected text.")
            }
            if let fv = post.focusedValue, !cleanExpected.isEmpty, fv.contains(cleanExpected) {
                return (.verified, "Focused AX value read-back contains expected text.")
            }
        }

        if dispatchKind == .windowAXMove {
            return (.verified, "Background AX window move succeeded.")
        }

        if !changeReasons.isEmpty {
            return (.verified, "Observed post-action change: " + changeReasons.joined(separator: ", "))
        }

        if lowerAction == "browser_navigate" || lowerAction == "browser_eval" {
            if dispatchKind == .browserCDP || dispatchKind == .browserDOM {
                return (.delivered, "Command dispatched to browser runtime.")
            }
            return (.unverifiable, "Browser command completed without readable post-state delta.")
        }

        let trustedNativeDispatch = (dispatchKind == .nativeAX || dispatchKind == .browserDOM || dispatchKind == .browserCDP)

        if let post = postState, post.probeSucceeded {
            // AX probe succeeded and observed zero state/focus/value/diff deltas.
            if diffDeferred && frameChanged == nil && diff == nil {
                return (.delivered, "Dispatched; full AX diff deferred to batch trailing_diff.")
            }
            if frameChanged == false || (diff != nil && !diff!.uiChanged) || preState?.probeSucceeded == true {
                return (.suspectedNoop, "Lightweight AX/window probe succeeded but observed no UI, focus, or value change.")
            }
        }

        if diffDeferred {
            return (.delivered, "Dispatched; full AX diff deferred to batch trailing_diff.")
        }

        if trustedNativeDispatch {
            return (.delivered, "Dispatched via \(dispatchKind.rawValue); post-state could not confirm a delta.")
        }

        return (.unverifiable, "Action executed without a readable AX/window probe or frame delta.")
    }

    /// Reads lightweight AX/window attributes (~1-3ms) without invoking ScreenCaptureKit or Vision OCR.
    public static func captureLightweightProbe(
        pid: Int32?,
        windowID: UInt32?,
        elementRef: String? = nil
    ) -> LightweightProbeState {
        guard let targetPid = pid, targetPid > 0 else {
            return LightweightProbeState(probeSucceeded: false)
        }
        let running = NSRunningApplication(processIdentifier: targetPid)
        let axApp = AXUIElementCreateApplication(targetPid)
        AXUIElementSetMessagingTimeout(axApp, 0.25)

        var probe = LightweightProbeState(
            appName: running?.localizedName,
            pid: targetPid,
            windowID: windowID,
            probeSucceeded: false
        )

        var winRef: CFTypeRef?
        let gotWindow = (AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winRef) == .success) ||
                        (AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute as CFString, &winRef) == .success)
        if gotWindow, let w = winRef, CFGetTypeID(w) == AXUIElementGetTypeID() {
            let axWin = w as! AXUIElement
            var titleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axWin, kAXTitleAttribute as CFString, &titleRef) == .success {
                probe.windowTitle = titleRef as? String
            }
            var sheetsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axWin, "AXSheets" as CFString, &sheetsRef) == .success,
               let sheets = sheetsRef as? [AXUIElement] {
                probe.sheetCount = sheets.count
            }
            probe.probeSucceeded = true
        }

        var focRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedUIElementAttribute as CFString, &focRef) == .success,
           let focObj = focRef, CFGetTypeID(focObj) == AXUIElementGetTypeID() {
            let focEl = focObj as! AXUIElement
            var roleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(focEl, kAXRoleAttribute as CFString, &roleRef) == .success {
                probe.focusedRole = roleRef as? String
            }
            var valRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(focEl, kAXValueAttribute as CFString, &valRef) == .success {
                if let s = valRef as? String {
                    probe.focusedValue = String(s.prefix(240))
                } else if let n = valRef as? NSNumber {
                    probe.focusedValue = n.stringValue
                }
            }
            probe.probeSucceeded = true
        }

        if let ref = elementRef, ref.hasPrefix("@"),
           let targetEl = AXScanner.shared.resolveLiveAXElement(for: ref, pid: targetPid) {
            var valRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(targetEl, kAXValueAttribute as CFString, &valRef) == .success {
                if let s = valRef as? String {
                    probe.targetValue = String(s.prefix(240))
                } else if let n = valRef as? NSNumber {
                    probe.targetValue = n.stringValue
                }
            }
            var focBoolRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(targetEl, kAXFocusedAttribute as CFString, &focBoolRef) == .success {
                probe.targetFocused = (focBoolRef as? NSNumber)?.boolValue
            }
            var enBoolRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(targetEl, kAXEnabledAttribute as CFString, &enBoolRef) == .success {
                probe.targetEnabled = (enBoolRef as? NSNumber)?.boolValue
            }
            probe.probeSucceeded = true
        }

        return probe
    }
}
