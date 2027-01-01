import Foundation

public enum MotionProfile: String, Codable, Sendable {
    case fast
    case standard
    case presentation
    case instant

    public static func fromEnvironment() -> MotionProfile {
        let raw = (ProcessInfo.processInfo.environment["CUX_MOTION_PROFILE"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch raw {
        case "fast": return .fast
        case "presentation": return .presentation
        case "instant", "0", "none": return .instant
        default: return .standard
        }
    }

    public func glideDuration(forDistance distance: Double, isBatchStep: Bool = false) -> TimeInterval {
        let base: TimeInterval
        switch self {
        case .standard:
            base = distance < 8.0 ? 0.11 : min(0.50, max(0.26, 0.24 + distance * 0.00032))
        case .fast:
            base = distance < 8.0 ? 0.07 : min(0.30, max(0.16, 0.14 + distance * 0.00020))
        case .presentation:
            base = distance < 8.0 ? 0.16 : min(0.72, max(0.38, 0.36 + distance * 0.00045))
        case .instant:
            return 0.0
        }
        return isBatchStep ? base * 0.75 : base
    }

    public func settleDuration(isBatchStep: Bool = false) -> TimeInterval {
        switch self {
        case .standard: return isBatchStep ? 0.045 : 0.070
        case .fast: return 0.035
        case .presentation: return 0.110
        case .instant: return 0.0
        }
    }

    public func prePressLeadDuration(isBatchStep: Bool = false) -> TimeInterval {
        switch self {
        case .standard: return isBatchStep ? 0.045 : 0.065
        case .fast: return 0.040
        case .presentation: return 0.090
        case .instant: return 0.0
        }
    }

    public var releaseDelay: TimeInterval {
        switch self {
        case .standard: return 0.115
        case .fast: return 0.080
        case .presentation: return 0.160
        case .instant: return 0.01
        }
    }
}

/// Unified choreographed visual action pipeline:
/// Anticipate (status pill + target highlight) -> Glide (60/120Hz Bézier trajectory) ->
/// Settle -> Pre-Press + Click Ripple -> Execute Action -> Release + Clear Highlight.
public final class ActionVisualChoreographer: @unchecked Sendable {
    public static let shared = ActionVisualChoreographer()

    private let lock = NSLock()
    private var _profileOverride: MotionProfile? = nil
    private var _batchDepthBySession: [String: Int] = [:]

    private init() {}

    private func resolvedSessionKey(_ explicit: String?) -> String {
        if let s = explicit, !s.isEmpty { return s }
        if let s = ExecutionSessionContext.currentSessionKey, !s.isEmpty { return s }
        return "default"
    }

    public var profileOverride: MotionProfile? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _profileOverride
        }
        set {
            lock.lock()
            _profileOverride = newValue
            lock.unlock()
        }
    }

    public var effectiveProfile: MotionProfile {
        if let override = profileOverride {
            return override
        }
        return MotionProfile.fromEnvironment()
    }

    public func isBatchContext(forSession sessionKey: String? = nil) -> Bool {
        let sk = resolvedSessionKey(sessionKey)
        lock.lock()
        defer { lock.unlock() }
        return (_batchDepthBySession[sk] ?? 0) > 0
    }

    public var isBatchContext: Bool {
        isBatchContext(forSession: nil)
    }

    public func beginBatch(sessionKey: String? = nil) {
        let sk = resolvedSessionKey(sessionKey)
        lock.lock()
        _batchDepthBySession[sk, default: 0] += 1
        lock.unlock()
    }

    public func endBatch(sessionKey: String? = nil) {
        let sk = resolvedSessionKey(sessionKey)
        lock.lock()
        let next = max(0, (_batchDepthBySession[sk] ?? 0) - 1)
        if next == 0 {
            _batchDepthBySession.removeValue(forKey: sk)
        } else {
            _batchDepthBySession[sk] = next
        }
        lock.unlock()
    }

    /// Resolves the start point for a glide without ever overwriting it with the destination.
    /// When the virtual cursor is active in the current session on the same display, returns `previousPoint`.
    /// On first session entry, stale idle (> 30s), or cross-display transition, computes a natural
    /// 180-240pt entry origin on the target display so the user visibly watches the cursor glide into the target.
    public func resolveGlideStart(
        previousPoint: ScreenPoint?,
        isSessionActive: Bool,
        destination: ScreenPoint,
        windowBounds: ScreenRect?,
        displayBounds: ScreenRect
    ) -> ScreenPoint {
        if let prev = previousPoint, isSessionActive {
            let prevDisplay = PermissionManager.shared.displayContaining(point: prev).id
            let destDisplay = PermissionManager.shared.displayContaining(point: destination).id
            if prevDisplay == destDisplay {
                return prev
            }
        }

        let insetBounds = ScreenRect(
            x: displayBounds.x + 24.0,
            y: displayBounds.y + 24.0,
            width: max(40.0, displayBounds.width - 48.0),
            height: max(40.0, displayBounds.height - 48.0)
        )

        func clampToDisplay(_ pt: ScreenPoint) -> ScreenPoint {
            ScreenPoint(
                x: max(insetBounds.x, min(insetBounds.maxX, pt.x)),
                y: max(insetBounds.y, min(insetBounds.maxY, pt.y))
            )
        }

        if let wb = windowBounds, wb.width >= 160, wb.height >= 160,
           PermissionManager.shared.displayContaining(point: wb.center).id == PermissionManager.shared.displayContaining(point: destination).id {
            let center = wb.center
            let distToCenter = center.distance(to: destination)
            if distToCenter >= 160.0 && distToCenter <= 320.0 {
                return clampToDisplay(center)
            }
            if distToCenter > 320.0 {
                let dx = center.x - destination.x
                let dy = center.y - destination.y
                let scale = 220.0 / distToCenter
                return clampToDisplay(ScreenPoint(x: destination.x + dx * scale, y: destination.y + dy * scale))
            }
        }

        // Destination is near window center or no window bounds: pick a diagonal 210pt entry point on display
        let offsetX = (destination.x - displayBounds.x) > displayBounds.width * 0.45 ? -180.0 : 180.0
        let offsetY = (destination.y - displayBounds.y) > displayBounds.height * 0.45 ? -110.0 : 110.0
        let candidate = clampToDisplay(ScreenPoint(x: destination.x + offsetX, y: destination.y + offsetY))
        if candidate.distance(to: destination) >= 120.0 {
            return candidate
        }
        return clampToDisplay(ScreenPoint(x: destination.x - offsetX, y: destination.y - offsetY))
    }

    public func sleepWithKillSwitch(_ duration: TimeInterval) throws {
        guard duration > 0.001 else {
            try KillSwitchMonitor.shared.verifySafeToProceed()
            return
        }
        let deadline = Date().addingTimeInterval(duration)
        while true {
            try KillSwitchMonitor.shared.verifySafeToProceed()
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 {
                break
            }
            Thread.sleep(forTimeInterval: min(0.025, remaining))
        }
    }

    @discardableResult
    public func glideVirtualCursor(
        to destination: ScreenPoint,
        durationOverride: TimeInterval? = nil,
        targetRect: ScreenRect? = nil,
        targetLabel: String? = nil,
        statusTitle: String? = nil,
        statusSubtitle: String? = nil,
        windowID: UInt32? = nil,
        pid: Int32? = nil,
        windowBounds: ScreenRect? = nil
    ) throws -> (start: ScreenPoint, duration: TimeInterval) {
        try KillSwitchMonitor.shared.verifySafeToProceed()

        let profile = effectiveProfile
        let inBatch = isBatchContext

        // Stage 1: Anticipate
        KillSwitchMonitor.shared.emitHUDEvent(.setActiveGlow(true))
        if let title = statusTitle, !title.isEmpty {
            KillSwitchMonitor.shared.emitHUDEvent(.statusPill(title: title, subtitle: statusSubtitle))
        }
        if let rect = targetRect {
            KillSwitchMonitor.shared.emitHUDEvent(
                .targetHighlight(rect: rect, label: targetLabel, locked: false, windowID: windowID, pid: pid)
            )
        }

        let (prevLoc, isSessionActive) = MouseController.shared.currentVirtualCursorSnapshot()
        let displayBounds = PermissionManager.shared.displayContaining(point: destination).bounds
        let start = resolveGlideStart(
            previousPoint: prevLoc,
            isSessionActive: isSessionActive,
            destination: destination,
            windowBounds: windowBounds,
            displayBounds: displayBounds
        )
        let dist = start.distance(to: destination)
        let duration: TimeInterval
        if profile == .instant {
            duration = 0.0
        } else if let dOverride = durationOverride {
            duration = dOverride
        } else {
            duration = profile.glideDuration(forDistance: dist, isBatchStep: inBatch)
        }
        let (c1, c2) = CubicBezierTrajectory.controlPoints(from: start, to: destination)

        // Stage 2: Declarative Glide
        KillSwitchMonitor.shared.emitHUDEvent(
            .virtualCursorGlide(
                from: start,
                to: destination,
                control1: c1,
                control2: c2,
                duration: duration,
                targetRect: targetRect,
                targetLabel: targetLabel,
                windowID: windowID,
                pid: pid
            )
        )

        try sleepWithKillSwitch(duration)
        MouseController.shared.commitVirtualCursorLocation(destination)
        return (start, duration)
    }

    public func performVisualClick<T>(
        at point: ScreenPoint,
        targetRect: ScreenRect? = nil,
        targetLabel: String? = nil,
        statusTitle: String? = nil,
        statusSubtitle: String? = nil,
        button: MouseButton = .left,
        clickCount: Int = 1,
        windowID: UInt32? = nil,
        pid: Int32? = nil,
        windowBounds: ScreenRect? = nil,
        virtualCursor: Bool = true,
        action: () throws -> T
    ) throws -> T {
        let profile = effectiveProfile
        let inBatch = isBatchContext
        let settle = profile.settleDuration(isBatchStep: inBatch)
        let prePressLead = profile.prePressLeadDuration(isBatchStep: inBatch)
        let releaseDelay = profile.releaseDelay

        if virtualCursor {
            // Stage 1 & 2: Anticipate + Smooth Glide
            _ = try glideVirtualCursor(
                to: point,
                targetRect: targetRect,
                targetLabel: targetLabel,
                statusTitle: statusTitle,
                statusSubtitle: statusSubtitle,
                windowID: windowID,
                pid: pid,
                windowBounds: windowBounds
            )

            // Stage 3: Hover Settle & Target Lock-On
            if let rect = targetRect {
                KillSwitchMonitor.shared.emitHUDEvent(
                    .targetHighlight(rect: rect, label: targetLabel, locked: true, windowID: windowID, pid: pid)
                )
            }
            try sleepWithKillSwitch(settle)

            // Stage 4: Pre-Action Press + Click Ripple
            KillSwitchMonitor.shared.emitHUDEvent(
                .virtualCursorPressState(point: point, windowID: windowID, pid: pid, isPressed: true)
            )
            KillSwitchMonitor.shared.emitHUDEvent(
                .clickRipple(point: point, button: button, clickCount: clickCount)
            )
            try sleepWithKillSwitch(prePressLead)

            // Stage 5: Execute Real Action & Stage 6: Release
            do {
                let result = try action()
                schedulePressReleaseAndHighlightClear(
                    point: point,
                    windowID: windowID,
                    pid: pid,
                    releaseDelay: releaseDelay,
                    hasHighlight: targetRect != nil
                )
                return result
            } catch {
                schedulePressReleaseAndHighlightClear(
                    point: point,
                    windowID: windowID,
                    pid: pid,
                    releaseDelay: releaseDelay,
                    hasHighlight: targetRect != nil
                )
                throw error
            }
        } else {
            if let title = statusTitle, !title.isEmpty {
                KillSwitchMonitor.shared.emitHUDEvent(.statusPill(title: title, subtitle: statusSubtitle))
            }
            if let rect = targetRect {
                KillSwitchMonitor.shared.emitHUDEvent(
                    .targetHighlight(rect: rect, label: targetLabel, locked: false, windowID: windowID, pid: pid)
                )
            }
            try MouseController.shared.moveSmoothly(
                to: point,
                duration: profile == .instant ? 0.0 : nil,
                virtualCursor: false,
                windowID: windowID,
                pid: pid,
                label: targetLabel
            )
            if let rect = targetRect {
                KillSwitchMonitor.shared.emitHUDEvent(
                    .targetHighlight(rect: rect, label: targetLabel, locked: true, windowID: windowID, pid: pid)
                )
            }
            try sleepWithKillSwitch(settle)
            KillSwitchMonitor.shared.emitHUDEvent(
                .clickRipple(point: point, button: button, clickCount: clickCount)
            )
            try sleepWithKillSwitch(prePressLead)
            do {
                let result = try action()
                if targetRect != nil {
                    DispatchQueue.global().asyncAfter(deadline: .now() + releaseDelay + 0.32) {
                        KillSwitchMonitor.shared.emitHUDEvent(
                            .targetHighlight(rect: nil, label: nil, locked: false, windowID: windowID, pid: pid)
                        )
                    }
                }
                return result
            } catch {
                if targetRect != nil {
                    DispatchQueue.global().asyncAfter(deadline: .now() + releaseDelay + 0.32) {
                        KillSwitchMonitor.shared.emitHUDEvent(
                            .targetHighlight(rect: nil, label: nil, locked: false, windowID: windowID, pid: pid)
                        )
                    }
                }
                throw error
            }
        }
    }

    private func schedulePressReleaseAndHighlightClear(
        point: ScreenPoint,
        windowID: UInt32?,
        pid: Int32?,
        releaseDelay: TimeInterval,
        hasHighlight: Bool
    ) {
        let sk = ExecutionSessionContext.currentSessionKey
        DispatchQueue.global().asyncAfter(deadline: .now() + releaseDelay) {
            KillSwitchMonitor.shared.emitHUDEvent(
                .virtualCursorPressState(point: point, windowID: windowID, pid: pid, isPressed: false),
                sessionKey: sk
            )
        }
        if hasHighlight {
            DispatchQueue.global().asyncAfter(deadline: .now() + releaseDelay + 0.32) {
                KillSwitchMonitor.shared.emitHUDEvent(
                    .targetHighlight(rect: nil, label: nil, locked: false, windowID: windowID, pid: pid),
                    sessionKey: sk
                )
            }
        }
    }
}
