import Foundation
import CoreGraphics
import AppKit

private struct PersistedCursorState: Codable {
    var cursorLocation: ScreenPoint?
    var targetPid: Int32?
    var targetWindowID: UInt32?
    var targetWindowBounds: ScreenRect?
    var targetAppName: String?
}

public final class MouseController: @unchecked Sendable {
    public static let shared = MouseController()

    /// When enabled (default), OCU uses its own independent persistent Virtual Cursor window and
    /// `SyntheticFocusEnforcer` (`CGEventPostToPid`) instead of hijacking the user's physical mouse.
    public var useVirtualCursorByDefault: Bool = true

    private struct SessionCursorState {
        var virtualCursorLocation: ScreenPoint? = nil
        var lastCursorActivityAt: Date? = nil
        var lastTargetPid: Int32? = nil
        var lastTargetWindowID: UInt32? = nil
        var lastTargetWindowBounds: ScreenRect? = nil
        var lastTargetAppName: String? = nil
    }

    private let stateLock = NSLock()
    private var stateBySession: [String: SessionCursorState] = [:]

    private func resolvedSessionKey(_ explicit: String?) -> String {
        if let sk = explicit, !sk.isEmpty { return sk }
        if let sk = ExecutionSessionContext.currentSessionKey, !sk.isEmpty { return sk }
        return "default"
    }

    private var cursorStateFileURL: URL {
        ElementSnapshotStore.shared.cacheDirectory.appendingPathComponent("cursor_state.json")
    }

    private init() {
        loadPersistedState()
    }

    private func loadPersistedState() {
        guard FileManager.default.fileExists(atPath: cursorStateFileURL.path),
              let data = try? Data(contentsOf: cursorStateFileURL),
              let decoded = try? JSONDecoder().decode(PersistedCursorState.self, from: data) else {
            return
        }
        var initial = SessionCursorState()
        initial.virtualCursorLocation = decoded.cursorLocation
        initial.lastTargetPid = decoded.targetPid
        initial.lastTargetWindowID = decoded.targetWindowID
        initial.lastTargetWindowBounds = decoded.targetWindowBounds
        initial.lastTargetAppName = decoded.targetAppName
        stateBySession["default"] = initial
        if let pid = decoded.targetPid, let wid = decoded.targetWindowID, pid > 0, wid > 0 {
            SyntheticFocusEnforcer.shared.pinWindow(pid: pid, windowID: wid)
        }
    }

    private func persistStateLocked(for sessionKey: String) {
        guard let st = stateBySession[sessionKey] else { return }
        let state = PersistedCursorState(
            cursorLocation: st.virtualCursorLocation,
            targetPid: st.lastTargetPid,
            targetWindowID: st.lastTargetWindowID,
            targetWindowBounds: st.lastTargetWindowBounds,
            targetAppName: st.lastTargetAppName
        )
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: cursorStateFileURL, options: .atomic)
        }
    }

    public func saveTargetContext(
        pid: Int32,
        windowID: UInt32,
        bounds: ScreenRect,
        appName: String? = nil,
        cursorPoint: ScreenPoint? = nil,
        sessionKey: String? = nil
    ) {
        let sk = resolvedSessionKey(sessionKey)
        stateLock.lock()
        var st = stateBySession[sk] ?? SessionCursorState()
        st.lastTargetPid = pid
        st.lastTargetWindowID = windowID
        st.lastTargetWindowBounds = bounds
        if let name = appName, !name.isEmpty {
            st.lastTargetAppName = name
        }
        if let pt = cursorPoint {
            st.virtualCursorLocation = pt
            st.lastCursorActivityAt = Date()
        } else if st.virtualCursorLocation == nil && bounds.width > 10 && bounds.height > 10 {
            st.virtualCursorLocation = bounds.center
        }
        stateBySession[sk] = st
        persistStateLocked(for: sk)
        stateLock.unlock()
        SyntheticFocusEnforcer.shared.pinWindow(pid: pid, windowID: windowID)
    }

    public func currentVirtualCursorSnapshot(sessionIdleThreshold: TimeInterval = 30.0, sessionKey: String? = nil) -> (location: ScreenPoint?, isSessionActive: Bool) {
        let sk = resolvedSessionKey(sessionKey)
        stateLock.lock()
        let st = stateBySession[sk]
        stateLock.unlock()
        guard let loc = st?.virtualCursorLocation else { return (nil, false) }
        if let act = st?.lastCursorActivityAt {
            return (loc, Date().timeIntervalSince(act) <= sessionIdleThreshold)
        }
        return (loc, false)
    }

    public func commitVirtualCursorLocation(_ point: ScreenPoint, sessionKey: String? = nil) {
        let sk = resolvedSessionKey(sessionKey)
        stateLock.lock()
        var st = stateBySession[sk] ?? SessionCursorState()
        st.virtualCursorLocation = point
        st.lastCursorActivityAt = Date()
        stateBySession[sk] = st
        persistStateLocked(for: sk)
        stateLock.unlock()
    }

    public func resetVirtualCursorForTesting(location: ScreenPoint?, lastActivity: Date? = nil, sessionKey: String? = nil) {
        let sk = resolvedSessionKey(sessionKey)
        stateLock.lock()
        var st = stateBySession[sk] ?? SessionCursorState()
        st.virtualCursorLocation = location
        st.lastCursorActivityAt = lastActivity
        stateBySession[sk] = st
        stateLock.unlock()
    }

    public var currentVirtualOrPhysicalLocation: ScreenPoint {
        let sk = resolvedSessionKey(nil)
        stateLock.lock()
        let st = stateBySession[sk]
        stateLock.unlock()
        if let loc = st?.virtualCursorLocation {
            return loc
        }
        if let bounds = st?.lastTargetWindowBounds, bounds.width > 10, bounds.height > 10 {
            return bounds.center
        }
        if let snapBounds = ElementSnapshotStore.shared.currentSnapshot(forSession: sk)?.screenBounds,
           snapBounds.width > 10, snapBounds.height > 10 {
            return snapBounds.center
        }
        return PermissionManager.shared.currentMouseLocation()
    }

    public func lastResolvedTargetContext(forSession sessionKey: String? = nil) -> (pid: Int32, windowID: UInt32, bounds: ScreenRect)? {
        let sk = resolvedSessionKey(sessionKey)
        stateLock.lock()
        let st = stateBySession[sk]
        stateLock.unlock()
        if let pid = st?.lastTargetPid, let wid = st?.lastTargetWindowID, let b = st?.lastTargetWindowBounds {
            return (pid, wid, b)
        }
        if let snap = ElementSnapshotStore.shared.currentSnapshot(forSession: sk),
           snap.activePid > 0,
           let wid = snap.windowID, wid > 0 {
            return (snap.activePid, wid, snap.screenBounds)
        }
        return nil
    }

    public var lastResolvedTargetContext: (pid: Int32, windowID: UInt32, bounds: ScreenRect)? {
        lastResolvedTargetContext(forSession: nil)
    }

    private func resolveEffectivePreferredTarget(
        at point: ScreenPoint,
        explicitPid: Int32? = nil,
        explicitApp: String? = nil,
        sessionKey: String? = nil
    ) -> (pid: Int32?, appName: String?) {
        if explicitPid != nil || (explicitApp != nil && !explicitApp!.isEmpty) {
            return (explicitPid, explicitApp)
        }
        let sk = resolvedSessionKey(sessionKey)
        if let snap = ElementSnapshotStore.shared.currentSnapshot(forSession: sk),
           snap.activePid > 0 {
            let padded = ScreenRect(
                x: snap.screenBounds.x - 24,
                y: snap.screenBounds.y - 24,
                width: snap.screenBounds.width + 48,
                height: snap.screenBounds.height + 48
            )
            if padded.contains(point) {
                return (snap.activePid, snap.activeApp)
            }
        }
        stateLock.lock()
        let st = stateBySession[sk]
        stateLock.unlock()
        if let pid = st?.lastTargetPid, let bounds = st?.lastTargetWindowBounds {
            let padded = ScreenRect(
                x: bounds.x - 24,
                y: bounds.y - 24,
                width: bounds.width + 48,
                height: bounds.height + 48
            )
            if padded.contains(point) {
                return (pid, st?.lastTargetAppName)
            }
        }
        return (nil, nil)
    }

    public func moveSmoothly(
        to destination: ScreenPoint,
        duration: TimeInterval? = nil,
        virtualCursor: Bool? = nil,
        windowID: UInt32? = nil,
        pid: Int32? = nil,
        label: String? = nil,
        targetRect: ScreenRect? = nil,
        focus: Bool = false
    ) throws {
        let actionGeneration = UserInputArbitrator.shared.beginAgentAction()
        let isVirtual = virtualCursor ?? useVirtualCursorByDefault
        if let refusal = BackgroundGuard.evaluateMove(focus: focus, virtualCursor: isVirtual) {
            throw OCUError.refused(refusal)
        }
        try RealtimeSafetyMonitor.shared.require("move", target: label)
        if isVirtual {
            try KillSwitchMonitor.shared.verifySafeToProceed()
            guard UserInputArbitrator.shared.canContinue(agentGeneration: actionGeneration) else { throw OCUError(code: .actionFailed, message: "User input took control during agent movement.", recoveryHint: "Retry after the user releases control.") }
            let pref = resolveEffectivePreferredTarget(at: destination, explicitPid: pid)
            let resolvedWin = SyntheticFocusEnforcer.shared.resolveTargetWindow(
                at: destination,
                preferredPid: pref.pid,
                preferredAppName: pref.appName
            )
            let effWinID = windowID ?? resolvedWin?.windowID
            let effPid = pref.pid ?? resolvedWin?.pid

            if let rw = resolvedWin {
                saveTargetContext(
                    pid: rw.pid,
                    windowID: rw.windowID,
                    bounds: rw.bounds,
                    appName: rw.appName
                )
                KillSwitchMonitor.shared.emitHUDEvent(
                    .pipTargetWindow(
                        pid: rw.pid,
                        windowID: rw.windowID,
                        appName: rw.appName,
                        windowTitle: nil,
                        windowBounds: rw.bounds
                    )
                )
            }

            _ = try ActionVisualChoreographer.shared.glideVirtualCursor(
                to: destination,
                durationOverride: duration,
                targetRect: targetRect,
                targetLabel: label,
                windowID: effWinID,
                pid: effPid,
                windowBounds: resolvedWin?.bounds
            )
            return
        }

        KillSwitchMonitor.shared.clearAgentMouseTracking()
        try KillSwitchMonitor.shared.verifySafeToProceed()
        let start = PermissionManager.shared.currentMouseLocation()
        let distance = start.distance(to: destination)
        let effectiveDuration = duration ?? ActionVisualChoreographer.shared.effectiveProfile.glideDuration(forDistance: distance, isBatchStep: ActionVisualChoreographer.shared.isBatchContext)

        if distance < 2.0 || effectiveDuration <= 0.005 {
            postMouseMove(to: destination)
            KillSwitchMonitor.shared.recordAgentMousePosition(destination)
            return
        }

        let steps = max(6, min(24, Int(distance / 40.0) + 6))
        let points = CubicBezierTrajectory.sample(from: start, to: destination, steps: steps)
        let stepInterval = max(0.005, effectiveDuration / Double(points.count))

        KillSwitchMonitor.shared.emitHUDEvent(.setActiveGlow(true))

        for pt in points {
            try KillSwitchMonitor.shared.verifySafeToProceed()
            guard UserInputArbitrator.shared.canContinue(agentGeneration: actionGeneration) else { throw OCUError(code: .actionFailed, message: "User input took control during agent movement.", recoveryHint: "Retry after the user releases control.") }
            postMouseMove(to: pt)
            KillSwitchMonitor.shared.recordAgentMousePosition(pt)
            Thread.sleep(forTimeInterval: stepInterval)
        }
    }

    /// Destructive-action guard: clicking an element whose label reads like delete / transfer / 删除 needs `--confirm`.
    /// Disable globally with `CUX_CONFIRM_DESTRUCTIVE=0`.
    static var destructiveGuardEnabled: Bool {
        ProcessInfo.processInfo.environment["CUX_CONFIRM_DESTRUCTIVE"] != "0"
    }

    static func isDestructiveLabel(_ label: String) -> Bool {
        let l = label.lowercased()
        guard !l.isEmpty, l.count <= 80 else { return false }
        let words = ["delete", "remove", "erase", "destroy", "purge", "wipe", "transfer ownership", "deactivate",
                     "revoke", "permanently", "unsubscribe", "close account", "drop table",
                     "删除", "移除", "清空", "销毁", "注销", "转让", "彻底", "永久", "停用", "解除绑定"]
        return words.contains { l.contains($0) }
    }

    public func click(
        target: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        dx: Double? = nil,
        dy: Double? = nil,
        button: MouseButton = .left,
        clickCount: Int = 1,
        axNative: Bool = false,
        virtualCursor: Bool? = nil,
        confirm: Bool = false,
        focus: Bool = false,
        expectedSnapshotId: String? = nil,
        expectedNavEpoch: Int? = nil
    ) throws -> ActionOutcome {
        let startTime = Date()
        let actionGeneration = UserInputArbitrator.shared.beginAgentAction()
        let isVirtual = virtualCursor ?? useVirtualCursorByDefault
        try RealtimeSafetyMonitor.shared.require("click", target: target)
        if isVirtual {
            try KillSwitchMonitor.shared.verifySafeToProceed()
        } else {
            try KillSwitchMonitor.shared.verifySafeToProceed()
        }

        var resolvedElement: UIElementRef? = nil
        var resolvedSnapshotId: String? = expectedSnapshotId
        var resolvedNavEpoch: Int? = expectedNavEpoch
        var targetPoint: ScreenPoint
        let targetDesc: String
        let offsetX = dx ?? 0
        let offsetY = dy ?? 0
        let hasOffset = (abs(offsetX) > 0.1 || abs(offsetY) > 0.1)

        if let targetRef = target, !targetRef.isEmpty {
            let resolved = try ElementSnapshotStore.shared.resolveValidatedTarget(
                targetRef,
                expectedSnapshotId: expectedSnapshotId
            )
            let el = resolved.element
            resolvedSnapshotId = resolved.snapshot.snapshotId
            if resolvedNavEpoch == nil { resolvedNavEpoch = resolved.snapshot.navEpoch }
            try KillSwitchMonitor.shared.verifyAppAllowed(el.appName)
            if !confirm, Self.destructiveGuardEnabled, Self.isDestructiveLabel(el.label) {
                let refusal = RefusalDetails(
                    refusalCode: .confirmationRequired,
                    reason: "\(el.ref) \"\(el.label)\" looks destructive or irreversible; not clicked.",
                    suggestion: "Ask the user to approve this exact action, then repeat the click with --confirm (MCP: confirm=true).",
                    requiresFocus: false,
                    targetApp: el.appName,
                    targetWindowID: el.windowID
                )
                throw OCUError.refused(refusal, code: .confirmationRequired)
            }
            resolvedElement = el
            targetPoint = ScreenPoint(x: el.centerPoint.x + offsetX, y: el.centerPoint.y + offsetY)
            if hasOffset {
                targetDesc = "\(el.ref) [\(el.role): \(el.label)] + offset(\(Int(offsetX)),\(Int(offsetY)))"
            } else {
                targetDesc = "\(el.ref) [\(el.role): \(el.label)]"
            }
        } else if let px = x, let py = y {
            targetPoint = ScreenPoint(x: px + offsetX, y: py + offsetY)
            targetDesc = "(\(Int(targetPoint.x)), \(Int(targetPoint.y)))"
        } else {
            let current = isVirtual ? currentVirtualOrPhysicalLocation : PermissionManager.shared.currentMouseLocation()
            targetPoint = ScreenPoint(x: current.x + offsetX, y: current.y + offsetY)
            targetDesc = "current (\(Int(targetPoint.x)), \(Int(targetPoint.y)))"
        }

        // Pre-scroll DOM element into view BEFORE cursor glide so live screen rect matches actual post-scroll location!
        var preparedDOMTarget: BrowserBridgeController.PreparedDOMTarget? = nil
        var highlightRect: ScreenRect? = resolvedElement?.frame
        if let el = resolvedElement,
           el.source == .dom,
           let domRef = el.domRef,
           button == .left,
           clickCount == 1,
           !hasOffset {
            do {
                let prepared = try BrowserBridgeController.shared.prepareDOMRefForClick(
                    domRef,
                    browser: el.appName,
                    tabFilter: nil,
                    expectedNavEpoch: resolvedNavEpoch
                )
                preparedDOMTarget = prepared
                targetPoint = prepared.screenRect.center
                highlightRect = prepared.screenRect
            } catch let err as OCUError where err.code == .elementStale || err.code == .navEpochMismatch || err.code == .browserAuthRequired || err.code == .browserGrantExpired {
                throw err
            } catch {
                // Transport unavailable: continue with snapshot coordinates below.
            }
        }

        if highlightRect == nil {
            highlightRect = ScreenRect(x: targetPoint.x - 16.0, y: targetPoint.y - 16.0, width: 32.0, height: 32.0)
        }

        let pref = resolveEffectivePreferredTarget(
            at: targetPoint,
            explicitPid: resolvedElement?.pid,
            explicitApp: resolvedElement?.appName
        )
        let winContext = SyntheticFocusEnforcer.shared.resolveTargetWindow(
            at: targetPoint,
            preferredPid: pref.pid,
            preferredAppName: pref.appName
        )
        if let wc = winContext {
            saveTargetContext(
                pid: wc.pid,
                windowID: wc.windowID,
                bounds: wc.bounds,
                appName: wc.appName
            )

            KillSwitchMonitor.shared.emitHUDEvent(
                .pipTargetWindow(
                    pid: wc.pid,
                    windowID: wc.windowID,
                    appName: wc.appName,
                    windowTitle: nil,
                    windowBounds: wc.bounds
                )
            )
        }

        let currentCtx: (pid: Int32, windowID: UInt32, bounds: ScreenRect)? = lastResolvedTargetContext(forSession: nil)
        let currentSnap = ElementSnapshotStore.shared.currentSnapshot()
        let effPid: Int32 = winContext?.pid ?? resolvedElement?.pid ?? pref.pid ?? currentSnap?.activePid ?? 0
        let effWid: UInt32 = winContext?.windowID ?? resolvedElement?.windowID ?? currentCtx?.windowID ?? currentSnap?.windowID ?? 0
        let effBounds: ScreenRect = winContext?.bounds ?? currentCtx?.bounds ?? currentSnap?.screenBounds ?? ScreenRect(x: 0, y: 0, width: 1200, height: 800)
        let effAppName: String? = winContext?.appName ?? resolvedElement?.appName ?? pref.appName ?? currentSnap?.activeApp

        let userFrontmostApp = NSWorkspace.shared.frontmostApplication
        let isBackgroundWindow: Bool = {
            guard let wc = winContext else { return true }
            return !SyntheticFocusEnforcer.shared.isWindowFrontmostOnScreen(windowID: wc.windowID, pid: wc.pid)
        }()

        let restoreUserFocusIfNeeded: (Int32?) -> Void = { targetPid in
            guard isVirtual,
                  let userApp = userFrontmostApp,
                  let tPid = targetPid,
                  userApp.processIdentifier != tPid else {
                return
            }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == tPid {
                userApp.activate()
            }
        }

        return try ActionVisualChoreographer.shared.performVisualClick(
            at: targetPoint,
            targetRect: highlightRect,
            targetLabel: resolvedElement?.label ?? targetDesc,
            statusTitle: "🖱️ \(isVirtual ? "[虚拟指针]" : "") 点击 \(targetDesc)",
            statusSubtitle: "\(button.rawValue) ×\(clickCount)",
            button: button,
            clickCount: clickCount,
            windowID: effWid,
            pid: effPid,
            windowBounds: effBounds,
            virtualCursor: isVirtual
        ) {
            guard UserInputArbitrator.shared.canContinue(agentGeneration: actionGeneration) else { throw OCUError(code: .actionFailed, message: "User input took control before agent click.", recoveryHint: "Retry after the user releases control.") }
            if let prepared = preparedDOMTarget {
                do {
                    let domOutcome = try BrowserBridgeController.shared.executePreparedDOMClick(prepared, tabFilter: nil)
                    KillSwitchMonitor.shared.logAction("🖱️ DOM click \(targetDesc)")
                    return ActionOutcome(
                        action: domOutcome.action,
                        targetDescription: targetDesc,
                        point: targetPoint,
                        details: domOutcome.details,
                        elapsedMs: Int(Date().timeIntervalSince(startTime) * 1000),
                        snapshotId: resolvedSnapshotId
                    )
                } catch let err as OCUError where err.code == .elementStale {
                    throw err
                } catch {
                    // Transport unavailable: continue with coordinate-based click below.
                }
            }

            if (axNative || isVirtual) && !hasOffset,
               let el = resolvedElement,
               el.source == .ax,
               button == .left,
               clickCount == 1 {
                let isBrowserOnCurrentSpace = BrowserBridgeController.shared.isBrowserApp(el.appName, pid: el.pid)
                    && SpaceFocusMonitor.shared.isWindowOnCurrentSpace(windowID: winContext?.windowID ?? el.windowID ?? 0, pid: el.pid)
                if (axNative || !isBrowserOnCurrentSpace),
                   AXScanner.shared.performNativePress(ref: el.ref, pid: el.pid) {
                    restoreUserFocusIfNeeded(el.pid)
                    let ms = Int(Date().timeIntervalSince(startTime) * 1000)
                    KillSwitchMonitor.shared.logAction("🖱️ AXPress \(targetDesc)")
                    return ActionOutcome(
                        action: "click(ax-native)",
                        targetDescription: targetDesc,
                        point: targetPoint,
                        details: "Triggered native kAXPressAction (background=\(isBackgroundWindow))",
                        elapsedMs: ms,
                        snapshotId: resolvedSnapshotId
                    )
                }
            }

            if isVirtual {
                var detailParts: [String] = ["mode=virtual", "pid=\(effPid)", "windowID=\(effWid)"]

                var nativeOrDomHandled = false
                let isBrowserOnSpace = BrowserBridgeController.shared.isBrowserApp(effAppName, pid: effPid)
                    && SpaceFocusMonitor.shared.isWindowOnCurrentSpace(windowID: effWid, pid: effPid)
                if button == .left && clickCount == 1 && effPid > 0 && (!isBrowserOnSpace || axNative) {
                    if let axHitDesc = AXScanner.shared.performNativePressAtPosition(pid: effPid, point: targetPoint) {
                        detailParts.append("axHit=\(axHitDesc)")
                        nativeOrDomHandled = true
                    } else if BrowserBridgeController.shared.isBrowserApp(effAppName, pid: effPid),
                              let domHit = BrowserBridgeController.shared.clickAtScreenPointOrLabel(
                                  point: targetPoint,
                                  windowBounds: effBounds,
                                  label: resolvedElement?.label,
                                  browser: effAppName
                              ) {
                        detailParts.append("domHit=\(domHit)")
                        nativeOrDomHandled = true
                    }
                }

                defer { restoreUserFocusIfNeeded(effPid) }
                if !nativeOrDomHandled && !focus {
                    let env = BackgroundGuard.liveEnvironment(
                        at: targetPoint,
                        pid: effPid > 0 ? effPid : nil,
                        windowID: effWid > 0 ? effWid : nil,
                        appName: effAppName
                    )
                    if let refusal = BackgroundGuard.evaluateCoordinateFallbackClick(
                        focus: false,
                        virtualCursor: isVirtual,
                        nativeHandled: false,
                        env: env
                    ) {
                        if !env.isOnCurrentSpace {
                            SpaceFocusMonitor.shared.recordSubStepMarker("performBackgroundClick(skipped-crossSpace)")
                            throw OCUError.refused(refusal, code: .actionNotDispatched)
                        }
                        throw OCUError.refused(refusal)
                    }
                }
                if !nativeOrDomHandled && focus && effPid > 0,
                   let running = NSRunningApplication(processIdentifier: effPid),
                   NSWorkspace.shared.frontmostApplication?.processIdentifier != effPid {
                    running.unhide()
                    running.activate()
                    Thread.sleep(forTimeInterval: 0.12)
                }
                let dispatch = try Self.dispatchVirtualClick(
                    nativeHandled: nativeOrDomHandled,
                    hasWindow: effPid > 0 && effWid > 0,
                    onCurrentSpace: focus ? true : SpaceFocusMonitor.shared.isWindowOnCurrentSpace(windowID: effWid, pid: effPid)
                ) {
                    AXScanner.shared.focusElementAtPosition(pid: effPid, point: targetPoint)
                    SyntheticFocusEnforcer.shared.performBackgroundClick(
                        at: targetPoint,
                        button: button,
                        clickCount: clickCount,
                        pid: effPid,
                        windowID: effWid,
                        windowBounds: effBounds
                    )
                }
                detailParts.append("dispatch=\(dispatch)")

                let ms = Int(Date().timeIntervalSince(startTime) * 1000)
                KillSwitchMonitor.shared.logAction("🖱️ [Virtual] Clicked \(targetDesc) -> PID \(effPid) Win #\(effWid)")
                return ActionOutcome(
                    action: "click(virtual)",
                    targetDescription: targetDesc,
                    point: targetPoint,
                    details: detailParts.joined(separator: ", "),
                    elapsedMs: ms,
                    snapshotId: resolvedSnapshotId
                )
            }

            if !focus {
                let env = BackgroundGuard.liveEnvironment(
                    at: targetPoint,
                    pid: effPid > 0 ? effPid : nil,
                    windowID: effWid > 0 ? effWid : nil,
                    appName: effAppName
                )
                if let refusal = BackgroundGuard.evaluateCoordinateFallbackClick(
                    focus: false,
                    virtualCursor: false,
                    nativeHandled: false,
                    env: env
                ) {
                    throw OCUError.refused(refusal)
                }
            }
            let cgPoint = targetPoint.cgPoint
            let (downType, upType, cgButton) = mouseEventTypes(for: button)

            for i in 1...max(1, clickCount) {
                try KillSwitchMonitor.shared.verifySafeToProceed()
                if let downEvent = CGEvent(
                    mouseEventSource: nil,
                    mouseType: downType,
                    mouseCursorPosition: cgPoint,
                    mouseButton: cgButton
                ), let upEvent = CGEvent(
                    mouseEventSource: nil,
                    mouseType: upType,
                    mouseCursorPosition: cgPoint,
                    mouseButton: cgButton
                ) {
                    downEvent.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                    upEvent.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                    downEvent.post(tap: .cghidEventTap)
                    Thread.sleep(forTimeInterval: 0.025)
                    upEvent.post(tap: .cghidEventTap)
                    if i < clickCount {
                        Thread.sleep(forTimeInterval: 0.04)
                    }
                }
            }

            KillSwitchMonitor.shared.recordAgentMousePosition(targetPoint)
            let ms = Int(Date().timeIntervalSince(startTime) * 1000)
            KillSwitchMonitor.shared.logAction("🖱️ Clicked \(targetDesc)")
            return ActionOutcome(
                action: "click",
                targetDescription: targetDesc,
                point: targetPoint,
                details: "button=\(button.rawValue), count=\(clickCount)",
                elapsedMs: ms
            )
        }
    }

    static func dispatchVirtualClick(
        nativeHandled: Bool,
        hasWindow: Bool,
        onCurrentSpace: @autoclosure () -> Bool,
        dispatch: () -> Void
    ) throws -> String {
        if nativeHandled { return "native" }
        guard hasWindow else {
            let refusal = RefusalDetails(
                refusalCode: .windowScopeUnproven,
                reason: "No target window for the background click.",
                suggestion: "Take a fresh snapshot of the intended window before retrying.",
                requiresFocus: false
            )
            throw OCUError.refused(refusal, code: .actionNotDispatched)
        }
        guard onCurrentSpace() else {
            SpaceFocusMonitor.shared.recordSubStepMarker("performBackgroundClick(skipped-crossSpace)")
            let refusal = RefusalDetails(
                refusalCode: .windowScopeUnproven,
                reason: "Background click was not sent: the target window is on another desktop Space and no native action handled it.",
                suggestion: "Do not type or press Return. Ask the user to bring that window onto the current Space, or explicitly pass focus: true, then take a fresh snapshot.",
                requiresFocus: true
            )
            throw OCUError.refused(refusal, code: .actionNotDispatched)
        }
        dispatch()
        return "mouse-events-posted"
    }

    public func drag(
        from startPoint: ScreenPoint,
        to endPoint: ScreenPoint,
        duration: TimeInterval = 0.30,
        focus: Bool = false
    ) throws -> ActionOutcome {
        let startTime = Date()
        let actionGeneration = UserInputArbitrator.shared.beginAgentAction()
        try KillSwitchMonitor.shared.verifySafeToProceed()
        try RealtimeSafetyMonitor.shared.require("drag")

        let startWin = SyntheticFocusEnforcer.shared.resolveTargetWindow(at: startPoint, preferredPid: lastResolvedTargetContext?.pid)
        // Check background-first safety BEFORE moving any pointer or triggering ripples/HID drag events.
        let isTitlebarBackgroundMove = startWin.map { rw in
            !SyntheticFocusEnforcer.shared.isWindowFrontmostOnScreen(windowID: rw.windowID, pid: rw.pid) &&
            startPoint.y >= rw.bounds.y && (startPoint.y - rw.bounds.y) <= 40.0
        } ?? false
        if !focus && !isTitlebarBackgroundMove {
            let env = BackgroundGuard.liveEnvironment(
                at: startPoint,
                pid: startWin?.pid,
                windowID: startWin?.windowID,
                appName: startWin?.appName
            )
            if let refusal = BackgroundGuard.evaluateDrag(focus: false, axWindowMoveHandled: false, env: env) {
                throw OCUError.refused(refusal)
            }
        }
        if let rw = startWin {
            saveTargetContext(pid: rw.pid, windowID: rw.windowID, bounds: rw.bounds, appName: rw.appName)
            KillSwitchMonitor.shared.emitHUDEvent(
                .pipTargetWindow(pid: rw.pid, windowID: rw.windowID, appName: rw.appName, windowTitle: nil, windowBounds: rw.bounds)
            )
        }

        let startHighlight = ScreenRect(x: startPoint.x - 16, y: startPoint.y - 16, width: 32, height: 32)
        if useVirtualCursorByDefault {
            _ = try ActionVisualChoreographer.shared.glideVirtualCursor(
                to: startPoint,
                targetRect: startHighlight,
                targetLabel: "拖拽起点",
                statusTitle: "✊ 拖拽操作",
                statusSubtitle: "(\(Int(startPoint.x)),\(Int(startPoint.y))) → (\(Int(endPoint.x)),\(Int(endPoint.y)))",
                windowID: startWin?.windowID,
                pid: startWin?.pid,
                windowBounds: startWin?.bounds
            )
            try ActionVisualChoreographer.shared.sleepWithKillSwitch(
                ActionVisualChoreographer.shared.effectiveProfile.settleDuration(isBatchStep: ActionVisualChoreographer.shared.isBatchContext)
            )
            KillSwitchMonitor.shared.emitHUDEvent(
                .virtualCursorPressState(point: startPoint, windowID: startWin?.windowID, pid: startWin?.pid, isPressed: true)
            )
            KillSwitchMonitor.shared.emitHUDEvent(.clickRipple(point: startPoint, button: .left, clickCount: 1))
            try ActionVisualChoreographer.shared.sleepWithKillSwitch(
                ActionVisualChoreographer.shared.effectiveProfile.prePressLeadDuration(isBatchStep: ActionVisualChoreographer.shared.isBatchContext)
            )
        } else {
            KillSwitchMonitor.shared.emitHUDEvent(
                .statusPill(
                    title: "✊ 拖拽操作",
                    subtitle: "(\(Int(startPoint.x)),\(Int(startPoint.y))) → (\(Int(endPoint.x)),\(Int(endPoint.y)))"
                )
            )
            try moveSmoothly(to: startPoint, duration: 0.14, virtualCursor: false)
            Thread.sleep(forTimeInterval: 0.05)
            KillSwitchMonitor.shared.emitHUDEvent(.clickRipple(point: startPoint, button: .left, clickCount: 1))
        }

        // Background window title-bar drag fast-path: animate cursor + window position together!
        if let rw = startWin,
           !SyntheticFocusEnforcer.shared.isWindowFrontmostOnScreen(windowID: rw.windowID, pid: rw.pid),
           startPoint.y >= rw.bounds.y && (startPoint.y - rw.bounds.y) <= 40.0 {
            let deltaX = endPoint.x - startPoint.x
            let deltaY = endPoint.y - startPoint.y
            let newOrigin = ScreenPoint(x: rw.bounds.x + deltaX, y: rw.bounds.y + deltaY)
            if AXScanner.shared.moveWindowBackground(pid: rw.pid, windowID: rw.windowID, to: ScreenPoint(x: rw.bounds.x + deltaX * 0.08, y: rw.bounds.y + deltaY * 0.08)) {
                let effDragDuration = max(0.22, duration)
                let (c1, c2) = CubicBezierTrajectory.controlPoints(from: startPoint, to: endPoint, curvature: 0.04)
                KillSwitchMonitor.shared.emitHUDEvent(
                    .virtualCursorGlide(
                        from: startPoint,
                        to: endPoint,
                        control1: c1,
                        control2: c2,
                        duration: effDragDuration,
                        targetRect: ScreenRect(x: endPoint.x - 16, y: endPoint.y - 16, width: 32, height: 32),
                        targetLabel: "拖拽终点",
                        windowID: rw.windowID,
                        pid: rw.pid
                    )
                )
                let moveSteps = 12
                let stepDt = effDragDuration / Double(moveSteps)
                for step in 1...moveSteps {
                    try KillSwitchMonitor.shared.verifySafeToProceed()
                    let t = Double(step) / Double(moveSteps)
                    let eased = 1.0 - pow(1.0 - t, 3.0)
                    let curOrigin = ScreenPoint(x: rw.bounds.x + deltaX * eased, y: rw.bounds.y + deltaY * eased)
                    _ = AXScanner.shared.moveWindowBackground(pid: rw.pid, windowID: rw.windowID, to: curOrigin)
                    if step < moveSteps {
                        Thread.sleep(forTimeInterval: stepDt)
                    }
                }
                _ = AXScanner.shared.moveWindowBackground(pid: rw.pid, windowID: rw.windowID, to: newOrigin)
                commitVirtualCursorLocation(endPoint)
                KillSwitchMonitor.shared.emitHUDEvent(
                    .virtualCursorPressState(point: endPoint, windowID: rw.windowID, pid: rw.pid, isPressed: false)
                )
                KillSwitchMonitor.shared.emitHUDEvent(.clickRipple(point: endPoint, button: .left, clickCount: 1))
                KillSwitchMonitor.shared.emitHUDEvent(.targetHighlight(rect: nil, label: nil, locked: false, windowID: rw.windowID, pid: rw.pid))
                let ms = Int(Date().timeIntervalSince(startTime) * 1000)
                let desc = "(\(Int(startPoint.x)),\(Int(startPoint.y))) -> (\(Int(endPoint.x)),\(Int(endPoint.y)))"
                return ActionOutcome(
                    action: "drag",
                    targetDescription: desc,
                    point: endPoint,
                    details: "method=ax-window-move, winID=\(rw.windowID)",
                    elapsedMs: ms
                )
            }
            if !focus {
                let env = BackgroundGuard.liveEnvironment(
                    at: startPoint,
                    pid: startWin?.pid,
                    windowID: startWin?.windowID,
                    appName: startWin?.appName
                )
                if let refusal = BackgroundGuard.evaluateDrag(focus: false, axWindowMoveHandled: false, env: env) {
                    throw OCUError.refused(refusal)
                }
            }
        }

        let gestureEventNumber = Int64(CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown)) + 1

        guard let downEvent = CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseDown,
            mouseCursorPosition: startPoint.cgPoint,
            mouseButton: .left
        ) else {
            throw OCUError(
                code: .actionFailed,
                message: "Could not create mouse down event for drag.",
                recoveryHint: "Verify Accessibility permission is enabled."
            )
        }
        downEvent.setIntegerValueField(.mouseEventNumber, value: gestureEventNumber)
        downEvent.post(tap: .cghidEventTap)
        KillSwitchMonitor.shared.recordAgentMousePosition(startPoint)
        Thread.sleep(forTimeInterval: 0.06)

        let points = CubicBezierTrajectory.sample(from: startPoint, to: endPoint, steps: 20, curvature: 0.04)
        let stepInterval = max(0.006, duration / Double(points.count))
        let (dc1, dc2) = CubicBezierTrajectory.controlPoints(from: startPoint, to: endPoint, curvature: 0.04)
        let dragCtx = lastResolvedTargetContext
        if useVirtualCursorByDefault {
            KillSwitchMonitor.shared.emitHUDEvent(
                .virtualCursorGlide(
                    from: startPoint,
                    to: endPoint,
                    control1: dc1,
                    control2: dc2,
                    duration: Double(points.count) * stepInterval,
                    targetRect: ScreenRect(x: endPoint.x - 16, y: endPoint.y - 16, width: 32, height: 32),
                    targetLabel: nil,
                    windowID: startWin?.windowID ?? dragCtx?.windowID,
                    pid: startWin?.pid ?? dragCtx?.pid
                )
            )
        }

        var prevPt = startPoint
        for pt in points {
            try KillSwitchMonitor.shared.verifySafeToProceed()
            guard UserInputArbitrator.shared.canContinue(agentGeneration: actionGeneration) else { throw OCUError(code: .actionFailed, message: "User input took control during agent drag.", recoveryHint: "Retry after the user releases control.") }
            let dx = pt.x - prevPt.x
            let dy = pt.y - prevPt.y
            if let dragEvent = CGEvent(
                mouseEventSource: nil,
                mouseType: .leftMouseDragged,
                mouseCursorPosition: pt.cgPoint,
                mouseButton: .left
            ) {
                dragEvent.setIntegerValueField(.mouseEventNumber, value: gestureEventNumber)
                dragEvent.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx.rounded()))
                dragEvent.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy.rounded()))
                dragEvent.setDoubleValueField(.mouseEventDeltaX, value: dx)
                dragEvent.setDoubleValueField(.mouseEventDeltaY, value: dy)
                dragEvent.post(tap: .cghidEventTap)
                KillSwitchMonitor.shared.recordAgentMousePosition(pt)
            }
            prevPt = pt
            Thread.sleep(forTimeInterval: stepInterval)
        }

        if let upEvent = CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseUp,
            mouseCursorPosition: endPoint.cgPoint,
            mouseButton: .left
        ) {
            upEvent.setIntegerValueField(.mouseEventNumber, value: gestureEventNumber)
            upEvent.post(tap: .cghidEventTap)
        }
        commitVirtualCursorLocation(endPoint)
        if useVirtualCursorByDefault {
            KillSwitchMonitor.shared.emitHUDEvent(
                .virtualCursorPressState(point: endPoint, windowID: startWin?.windowID ?? dragCtx?.windowID, pid: startWin?.pid ?? dragCtx?.pid, isPressed: false)
            )
        }
        KillSwitchMonitor.shared.emitHUDEvent(.clickRipple(point: endPoint, button: .left, clickCount: 1))
        KillSwitchMonitor.shared.emitHUDEvent(.targetHighlight(rect: nil, label: nil, locked: false, windowID: startWin?.windowID ?? dragCtx?.windowID, pid: startWin?.pid ?? dragCtx?.pid))

        let ms = Int(Date().timeIntervalSince(startTime) * 1000)
        let desc = "(\(Int(startPoint.x)),\(Int(startPoint.y))) -> (\(Int(endPoint.x)),\(Int(endPoint.y)))"
        KillSwitchMonitor.shared.logAction("✊ Dragged \(desc)")
        return ActionOutcome(
            action: "drag",
            targetDescription: desc,
            point: endPoint,
            details: "method=hid-delta-drag",
            elapsedMs: ms
        )
    }

    public func scroll(
        dx: Double = 0,
        dy: Double,
        target: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        to destination: String? = nil,
        focus: Bool = false,
        expectedSnapshotId: String? = nil
    ) throws -> ActionOutcome {
        let startTime = Date()
        let actionGeneration = UserInputArbitrator.shared.beginAgentAction()
        try KillSwitchMonitor.shared.verifySafeToProceed()
        try RealtimeSafetyMonitor.shared.require("scroll", target: target ?? destination)

        var targetPoint: ScreenPoint? = nil
        var targetElement: UIElementRef? = nil
        var preferredPid: Int32? = nil
        var preferredApp: String? = nil
        if let targetRef = target, !targetRef.isEmpty {
            let el = try ElementSnapshotStore.shared.resolveTarget(targetRef, expectedSnapshotId: expectedSnapshotId)
            targetElement = el
            targetPoint = el.centerPoint
            preferredPid = el.pid
            preferredApp = el.appName
        } else if let px = x, let py = y {
            targetPoint = ScreenPoint(x: px, y: py)
        }

        let fallbackCenter: ScreenPoint = {
            let sk = resolvedSessionKey(nil)
            stateLock.lock()
            let st = stateBySession[sk]
            let savedLoc = st?.virtualCursorLocation
            let savedBounds = st?.lastTargetWindowBounds
            let savedPid = st?.lastTargetPid
            stateLock.unlock()
            if let snap = ElementSnapshotStore.shared.currentSnapshot(forSession: sk),
               snap.screenBounds.width > 40, snap.screenBounds.height > 40 {
                if let loc = savedLoc, snap.screenBounds.contains(loc), savedPid == snap.activePid {
                    return loc
                }
                return snap.screenBounds.center
            }
            if let b = savedBounds, b.width > 40, b.height > 40 {
                if let loc = savedLoc, b.contains(loc) {
                    return loc
                }
                return b.center
            }
            return currentVirtualOrPhysicalLocation
        }()

        let scrollPoint = targetPoint ?? fallbackCenter
        let pref = resolveEffectivePreferredTarget(
            at: scrollPoint,
            explicitPid: preferredPid,
            explicitApp: preferredApp
        )
        let winContext = SyntheticFocusEnforcer.shared.resolveTargetWindow(
            at: scrollPoint,
            preferredPid: pref.pid,
            preferredAppName: pref.appName
        )

        if let wc = winContext {
            saveTargetContext(pid: wc.pid, windowID: wc.windowID, bounds: wc.bounds, appName: wc.appName)
            KillSwitchMonitor.shared.emitHUDEvent(
                .pipTargetWindow(pid: wc.pid, windowID: wc.windowID, appName: wc.appName, windowTitle: nil, windowBounds: wc.bounds)
            )
        }

        let isBrowser = winContext.map { BrowserBridgeController.shared.isBrowserApp($0.appName, pid: $0.pid) } ?? false
        let scrollTitle = isBrowser ? "🛞 滚动网页" : "🛞 滚动视图"
        let scrollSub = destination.map { "to \($0)" } ?? "dx=\(Int(dx)), dy=\(Int(dy))"

        if useVirtualCursorByDefault {
            _ = try ActionVisualChoreographer.shared.glideVirtualCursor(
                to: scrollPoint,
                targetRect: targetElement?.frame,
                targetLabel: targetElement?.label,
                statusTitle: scrollTitle,
                statusSubtitle: scrollSub,
                windowID: winContext?.windowID,
                pid: winContext?.pid,
                windowBounds: winContext?.bounds
            )
            try ActionVisualChoreographer.shared.sleepWithKillSwitch(
                ActionVisualChoreographer.shared.effectiveProfile.settleDuration(isBatchStep: ActionVisualChoreographer.shared.isBatchContext)
            )
        } else if let pt = targetPoint {
            KillSwitchMonitor.shared.emitHUDEvent(.statusPill(title: scrollTitle, subtitle: scrollSub))
            try moveSmoothly(to: pt, duration: 0.14, virtualCursor: false, windowID: winContext?.windowID, pid: winContext?.pid)
            Thread.sleep(forTimeInterval: 0.05)
        } else {
            KillSwitchMonitor.shared.emitHUDEvent(.statusPill(title: scrollTitle, subtitle: scrollSub))
        }

        defer {
            if targetElement != nil {
                let sk = ExecutionSessionContext.currentSessionKey
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
                    KillSwitchMonitor.shared.emitHUDEvent(
                        .targetHighlight(rect: nil, label: nil, locked: false, windowID: winContext?.windowID, pid: winContext?.pid),
                        sessionKey: sk
                    )
                }
            }
        }

        // Browsers: never rely on wheel events (they hit whichever window is under the cursor, e.g. a covered Chrome
        // window silently ignores them). Use CDP wheel events, a DOM scroll, or keys posted straight to the process.
        if let wc = winContext, isBrowser {
            var mode = ""
            var cdpDone = false
            if CDPBridge.shared.isAvailable {
                do {
                    if let dest = destination?.lowercased() {
                        _ = try CDPBridge.shared.evaluate("window.scrollTo(0, \(dest == "top" ? "0" : "document.documentElement.scrollHeight"))")
                    } else {
                        try CDPBridge.shared.scroll(deltaX: -dx, deltaY: -dy)
                    }
                    mode = "cdp"
                    cdpDone = true
                } catch {}
            }
            if !cdpDone, destination == nil,
               BrowserBridgeController.shared.scrollAtScreenPoint(dx: dx, dy: dy, point: scrollPoint, windowBounds: wc.bounds, browser: wc.appName) {
                mode = "dom-js"
                cdpDone = true
            }
            if !cdpDone {
                let env = BackgroundGuard.liveEnvironment(
                    at: scrollPoint,
                    pid: wc.pid,
                    windowID: wc.windowID,
                    appName: wc.appName
                )
                if let refusal = BackgroundGuard.evaluateScroll(focus: focus, handledByNativeOrDOM: false, env: env) {
                    throw OCUError.refused(refusal)
                }
                mode = KeyboardController.shared.scrollWithKeys(
                    dx: dx, dy: dy, to: destination, pid: wc.pid, pageHeight: wc.bounds.height
                ) + " (unverified: page must have focus, not a text field)"
            }
            let ms = Int(Date().timeIntervalSince(startTime) * 1000)
            KillSwitchMonitor.shared.logAction("🛞 Browser scroll via \(mode)")
            return ActionOutcome(
                action: "scroll(browser)",
                targetDescription: destination.map { "to \($0)" } ?? "dx=\(Int(dx)), dy=\(Int(dy))",
                point: scrollPoint,
                details: "mode=\(mode)",
                elapsedMs: ms
            )
        }

        let steps = 8
        let stepDx = Int32((dx / Double(steps)).rounded())
        let stepDy = Int32((dy / Double(steps)).rounded())
        let scrollLoc = scrollPoint.cgPoint

        if !focus {
            let env = BackgroundGuard.liveEnvironment(
                at: scrollPoint,
                pid: winContext?.pid,
                windowID: winContext?.windowID,
                appName: winContext?.appName
            )
            if let refusal = BackgroundGuard.evaluateScroll(focus: false, handledByNativeOrDOM: false, env: env) {
                throw OCUError.refused(refusal)
            }
        }

        if useVirtualCursorByDefault, let wc = winContext {
            if BrowserBridgeController.shared.isBrowserApp(wc.appName, pid: wc.pid) {
                BrowserBridgeController.shared.scrollAtScreenPoint(
                    dx: dx,
                    dy: dy,
                    point: scrollPoint,
                    windowBounds: wc.bounds,
                    browser: wc.appName
                )
            }
            for stepIdx in 0..<steps {
                try KillSwitchMonitor.shared.verifySafeToProceed()
                guard UserInputArbitrator.shared.canContinue(agentGeneration: actionGeneration) else { throw OCUError(code: .actionFailed, message: "User input took control during agent scroll.", recoveryHint: "Retry after the user releases control.") }
                let phase: Int64 = (stepIdx == 0) ? 1 : ((stepIdx == steps - 1) ? 4 : 2)
                SyntheticFocusEnforcer.shared.postSynthesizedScrollEvent(
                    at: scrollPoint,
                    dx: stepDx,
                    dy: stepDy,
                    pid: wc.pid,
                    windowID: wc.windowID,
                    windowBounds: wc.bounds,
                    phase: phase
                )
                Thread.sleep(forTimeInterval: 0.012)
            }
        } else {
            for _ in 0..<steps {
                try KillSwitchMonitor.shared.verifySafeToProceed()
                if let scrollEvent = CGEvent(
                    scrollWheelEvent2Source: nil,
                    units: .pixel,
                    wheelCount: 2,
                    wheel1: stepDy,
                    wheel2: stepDx,
                    wheel3: 0
                ) {
                    scrollEvent.location = scrollLoc
                    scrollEvent.post(tap: .cghidEventTap)
                }
                Thread.sleep(forTimeInterval: 0.014)
            }
        }

        let ms = Int(Date().timeIntervalSince(startTime) * 1000)
        KillSwitchMonitor.shared.logAction("🛞 Scrolled dx=\(Int(dx)), dy=\(Int(dy)) at (\(Int(scrollPoint.x)),\(Int(scrollPoint.y)))")
        return ActionOutcome(
            action: "scroll",
            targetDescription: "dx=\(Int(dx)), dy=\(Int(dy))",
            point: scrollPoint,
            elapsedMs: ms
        )
    }

    private func postMouseMove(to point: ScreenPoint) {
        CGWarpMouseCursorPosition(point.cgPoint)
        CGAssociateMouseAndMouseCursorPosition(1)
        if let moveEvent = CGEvent(
            mouseEventSource: nil,
            mouseType: .mouseMoved,
            mouseCursorPosition: point.cgPoint,
            mouseButton: .left
        ) {
            moveEvent.post(tap: .cghidEventTap)
        }
    }

    private func mouseEventTypes(for button: MouseButton) -> (CGEventType, CGEventType, CGMouseButton) {
        switch button {
        case .left:
            return (.leftMouseDown, .leftMouseUp, .left)
        case .right:
            return (.rightMouseDown, .rightMouseUp, .right)
        case .center:
            return (.otherMouseDown, .otherMouseUp, .center)
        }
    }
}
