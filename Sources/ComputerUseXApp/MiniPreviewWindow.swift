import Foundation
import AppKit
import SwiftUI
import CoreGraphics
import QuartzCore
import OCUCore

public final class MiniPreviewPanel: NSPanel {
    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }
}

public struct MiniPreviewRipple: Identifiable {
    public let id = UUID()
    public let normX: Double
    public let normY: Double
}

public final class MiniPreviewSessionModel: ObservableObject, Identifiable, @unchecked Sendable {
    public let sessionKey: String
    public var id: String { sessionKey }

    @Published public var isVisible: Bool = false
    @Published public var isBackgroundMode: Bool = false
    @Published public var targetPid: Int32 = 0
    @Published public var targetWindowID: UInt32 = 0
    @Published public var appName: String = "App"
    @Published public var windowTitle: String = ""
    @Published public var rawWindowBounds: ScreenRect = ScreenRect(x: 0, y: 0, width: 800, height: 760)
    @Published public var contentBounds: ScreenRect = ScreenRect(x: 0, y: 0, width: 800, height: 760)
    @Published public var previewImage: NSImage? = nil
    @Published public var wireframeElements: [UIElementRef] = []

    // Scaled cursor state in normalized contentBounds coordinates [0, 1]
    @Published public var showCursor: Bool = false
    @Published public var cursorNormX: Double = 0.5
    @Published public var cursorNormY: Double = 0.5
    @Published public var cursorPressed: Bool = false
    @Published public var cursorTiltDegrees: Double = 0.0
    @Published public var cursorBadge: String = "CUX"
    @Published public var statusText: String = "后台协作就绪"
    @Published public var operatorAgentName: String = "Agent"
    @Published public var operatorModelName: String = ""
    @Published public var operatorStepCount: Int = 0
    @Published public var operatorCostUSD: Double = 0.0

    // Scaled highlight rect in normalized contentBounds coordinates [0, 1]
    @Published public var highlightNormRect: CGRect? = nil
    @Published public var highlightLabel: String? = nil
    @Published public var highlightLocked: Bool = false
    @Published public var ripples: [MiniPreviewRipple] = []

    public var lastScreenPoint: ScreenPoint = ScreenPoint(x: 400, y: 300)
    public var windowBounds: ScreenRect {
        contentBounds.width >= 60 && contentBounds.height >= 60 ? contentBounds : rawWindowBounds
    }

    public var glideTimer: Timer?
    public var autoHideWorkItem: DispatchWorkItem?
    public var thinkingStatusWorkItem: DispatchWorkItem?
    public var isCapturingFrame: Bool = false

    public init(sessionKey: String) {
        self.sessionKey = sessionKey
    }

    public var displayOperatorLabel: String {
        if operatorModelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return operatorAgentName
        }
        return "\(operatorAgentName) · \(operatorModelName)"
    }
}

public final class MiniPreviewCoordinatorModel: ObservableObject, @unchecked Sendable {
    @Published public var isEnabled: Bool = true
    @Published public var layoutMode: PiPLayoutMode = .stacked
    @Published public var preferredWindowWidth: Double = OCUSecurityConfig.defaultPiPWindowWidth
    @Published public var sessions: [String: MiniPreviewSessionModel] = [:]
    @Published public var sessionState = PiPSessionManagerState()
    @Published public var overflowCount: Int = 0
    @Published public var compositeSize: CGSize = CGSize(width: 300, height: 220)
    @Published public var gridCellSize: CGSize = CGSize(width: 220, height: 165)
    @Published public var gridColumns: Int = 1
    @Published public var gridRows: Int = 1
    @Published public var tabBarHeight: Double = 0.0

    public var orderedActiveSessions: [MiniPreviewSessionModel] {
        sessionState.orderedKeys.compactMap { sessions[$0] }
    }

    public var selectedSession: MiniPreviewSessionModel? {
        if let key = sessionState.selectedKey, let s = sessions[key] {
            return s
        }
        return orderedActiveSessions.first
    }

    public init() {
        let cfg = AuditAndSecurityGuard.shared.loadConfig()
        self.layoutMode = cfg.pipLayoutMode
        self.preferredWindowWidth = cfg.pipWindowWidth
    }
}

/// Multi-agent Mini PiP Live Preview Portal supporting 3 user-configurable layouts (`stacked`, `tabbed`, `grid2x2`)
/// and live single-window scaling (`220...480pt`), with transparent-margin/TipKit cropping and strictly centered fitting.
public final class MiniPreviewWindowController: @unchecked Sendable {
    public static let shared = MiniPreviewWindowController()

    public let coordinator = MiniPreviewCoordinatorModel()
    private var stackedPanels: [String: MiniPreviewPanel] = [:]
    private var stackedPanelSizes: [String: CGSize] = [:]
    private var stackedPanelOverflows: [String: Int] = [:]
    private var compositePanel: MiniPreviewPanel?
    private var compositeMode: PiPLayoutMode?
    private var captureTimer: Timer?
    private let captureQueue = DispatchQueue(label: "org.computerusex.pip.capture", qos: .userInteractive)
    private var didRegisterWorkspaceObserver = false
    private var totalOccupiedHeightCached: Double = 0.0

    public var isAnyPreviewVisible: Bool {
        if Thread.isMainThread {
            return !coordinator.sessionState.shouldHideAll
        }
        return !coordinator.sessionState.orderedKeys.isEmpty
    }

    public var totalOccupiedBottomRightHeight: Double {
        if Thread.isMainThread {
            return totalOccupiedHeightCached
        }
        return totalOccupiedHeightCached
    }

    public var primaryVisibleWindowBounds: ScreenRect? {
        guard let primary = coordinator.selectedSession, primary.targetWindowID > 0 else { return nil }
        return primary.windowBounds
    }

    public var primaryVisibleAppName: String? {
        guard let primary = coordinator.selectedSession, primary.targetWindowID > 0 else { return nil }
        return primary.appName
    }

    public var primaryVisibleWindowID: UInt32 {
        coordinator.selectedSession?.targetWindowID ?? 0
    }

    private init() {}

    private func runOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    private func resolvedKey(_ explicit: String?) -> String {
        if let explicit, !explicit.isEmpty { return explicit }
        if let ctx = ExecutionSessionContext.currentSessionKey, !ctx.isEmpty { return ctx }
        return "default"
    }

    private func sessionOnMain(for key: String, createIfMissing: Bool = true) -> MiniPreviewSessionModel? {
        if let existing = coordinator.sessions[key] {
            return existing
        }
        guard createIfMissing else { return nil }
        let created = MiniPreviewSessionModel(sessionKey: key)
        coordinator.sessions[key] = created
        return created
    }

    private func visibleScreenFrame() -> CGRect {
        NSScreen.screens.first?.visibleFrame ?? NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func ensureTimerAndObserversOnMain() {
        if captureTimer == nil {
            let timer = Timer(timeInterval: 0.24, repeats: true) { [weak self] _ in
                self?.onPeriodicTick()
            }
            RunLoop.main.add(timer, forMode: .common)
            captureTimer = timer
        }
        if !didRegisterWorkspaceObserver {
            didRegisterWorkspaceObserver = true
            let nc = NSWorkspace.shared.notificationCenter
            let checkForegroundHandler: @Sendable (Notification) -> Void = { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    self?.evaluateForegroundVisibilityForAllSessions()
                }
            }
            nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main, using: checkForegroundHandler)
            nc.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: checkForegroundHandler)
        }
    }

    public func ensureWindowCreated() {
        runOnMain {
            self.ensureTimerAndObserversOnMain()
            let cfg = AuditAndSecurityGuard.shared.loadConfig()
            self.coordinator.layoutMode = cfg.pipLayoutMode
            self.coordinator.preferredWindowWidth = cfg.pipWindowWidth
        }
    }

    public func setEnabled(_ enabled: Bool) {
        runOnMain {
            self.coordinator.isEnabled = enabled
            if !enabled {
                self.hideAllPanelsOnMain()
            } else {
                self.relayoutPanelsOnMain()
            }
        }
    }

    public func clearTargetWindowID(sessionKey: String? = nil) {
        runOnMain {
            if let key = sessionKey, let session = self.coordinator.sessions[key] {
                session.targetWindowID = 0
                self.removeSessionOnMain(key)
            } else {
                for session in self.coordinator.sessions.values {
                    session.targetWindowID = 0
                }
            }
        }
    }

    public func applyConfig(layoutMode: PiPLayoutMode, windowWidth: Double) {
        let clamped = OCUSecurityConfig.clampPiPWindowWidth(windowWidth)
        runOnMain {
            let changed = (self.coordinator.layoutMode != layoutMode) || (abs(self.coordinator.preferredWindowWidth - clamped) > 0.5)
            guard changed else { return }
            self.coordinator.layoutMode = layoutMode
            self.coordinator.preferredWindowWidth = clamped
            self.relayoutPanelsOnMain()
        }
    }

    public func selectTab(sessionKey: String) {
        runOnMain {
            self.coordinator.sessionState.selectTab(sessionKey: sessionKey, pinned: true)
            self.relayoutPanelsOnMain()
            if let session = self.coordinator.sessions[sessionKey] {
                self.refreshThumbnail(for: session)
            }
        }
    }

    public func updateTargetWindow(
        pid: Int32,
        windowID: UInt32,
        appName: String,
        windowTitle: String?,
        windowBounds: ScreenRect,
        sessionKey: String? = nil
    ) {
        let key = resolvedKey(sessionKey)
        guard coordinator.isEnabled, windowID > 0 else { return }
        let lowerApp = appName.lowercased()
        if lowerApp.contains("computerusex") || lowerApp.contains("opencomputeruse") { return }

        runOnMain {
            self.ensureTimerAndObserversOnMain()
            guard let session = self.sessionOnMain(for: key) else { return }
            if session.targetWindowID != windowID {
                session.previewImage = nil
                session.wireframeElements = []
                session.rawWindowBounds = windowBounds
                session.contentBounds = windowBounds
            } else if windowBounds.width >= 80 && windowBounds.height >= 80 {
                // Only reset trimmed contentBounds if the window actually moved or resized meaningfully.
                let moved = abs(session.rawWindowBounds.x - windowBounds.x) > 4 ||
                    abs(session.rawWindowBounds.y - windowBounds.y) > 4 ||
                    abs(session.rawWindowBounds.width - windowBounds.width) > 4 ||
                    abs(session.rawWindowBounds.height - windowBounds.height) > 4
                if moved {
                    session.rawWindowBounds = windowBounds
                    session.contentBounds = windowBounds
                }
            }
            session.targetPid = pid
            session.targetWindowID = windowID
            session.appName = appName
            if let snap = ElementSnapshotStore.shared.snapshot(forPid: pid), !snap.elements.isEmpty {
                session.wireframeElements = snap.elements
            }
            if let title = windowTitle, !title.isEmpty {
                session.windowTitle = title
            }

            let isFront = SyntheticFocusEnforcer.shared.isWindowFrontmostOnScreen(windowID: windowID, pid: pid)
            session.isBackgroundMode = !isFront
            if isFront {
                self.removeSessionOnMain(key)
            } else {
                self.activateAndShowSessionOnMain(session)
                self.refreshThumbnail(for: session)
            }
        }
    }

    public func glideCursor(
        from start: ScreenPoint,
        to end: ScreenPoint,
        control1: ScreenPoint,
        control2: ScreenPoint,
        duration: TimeInterval,
        targetRect: ScreenRect?,
        targetLabel: String?,
        windowID: UInt32?,
        pid: Int32?,
        sessionKey: String? = nil
    ) {
        let key = resolvedKey(sessionKey)
        guard coordinator.isEnabled else { return }
        runOnMain {
            self.ensureTimerAndObserversOnMain()
            guard let session = self.sessionOnMain(for: key) else { return }
            session.glideTimer?.invalidate()
            session.glideTimer = nil
            session.lastScreenPoint = end
            if let wid = windowID, wid > 0 { session.targetWindowID = wid }
            if let p = pid, p > 0 { session.targetPid = p }
            if let rect = targetRect {
                self.showHighlightOnMain(session: session, rect: rect, label: targetLabel, locked: false)
            }
            self.activateAndShowSessionOnMain(session)
            self.refreshThumbnail(for: session)

            let bounds = session.windowBounds
            guard bounds.width > 10, bounds.height > 10 else { return }

            func applyPoint(_ pt: ScreenPoint, tilt: Double) {
                session.cursorNormX = max(0.0, min(1.0, (pt.x - bounds.x) / bounds.width))
                session.cursorNormY = max(0.0, min(1.0, (pt.y - bounds.y) / bounds.height))
                session.cursorTiltDegrees = tilt
                session.cursorPressed = false
                session.showCursor = true
            }

            applyPoint(start, tilt: 0.0)
            if duration <= 0.015 {
                applyPoint(end, tilt: 0.0)
                return
            }

            let startTime = CACurrentMediaTime()
            let totalDist = max(200.0, start.distance(to: end))
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak session] t in
                guard let session = session else {
                    t.invalidate()
                    return
                }
                let elapsed = CACurrentMediaTime() - startTime
                let progress = min(1.0, max(0.0, elapsed / duration))
                let sample = CubicBezierTrajectory.evaluate(
                    from: start,
                    to: end,
                    control1: control1,
                    control2: control2,
                    progress: progress
                )
                let normalizedVx = sample.velocityX / totalDist
                let tilt = progress >= 0.96 ? 0.0 : max(-16.0, min(16.0, normalizedVx * 9.0))
                let b = session.windowBounds
                if b.width > 10 && b.height > 10 {
                    session.cursorNormX = max(0.0, min(1.0, (sample.point.x - b.x) / b.width))
                    session.cursorNormY = max(0.0, min(1.0, (sample.point.y - b.y) / b.height))
                }
                session.cursorTiltDegrees = tilt
                session.cursorPressed = false
                session.showCursor = true
                if progress >= 1.0 {
                    t.invalidate()
                    session.glideTimer = nil
                    session.cursorTiltDegrees = 0.0
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            session.glideTimer = timer
        }
    }

    public func updateCursor(
        screenPoint: ScreenPoint,
        windowID: UInt32?,
        pid: Int32?,
        tiltAngle: Double,
        label: String?,
        sessionKey: String? = nil
    ) {
        let key = resolvedKey(sessionKey)
        guard coordinator.isEnabled else { return }
        runOnMain {
            self.ensureTimerAndObserversOnMain()
            guard let session = self.sessionOnMain(for: key) else { return }
            session.lastScreenPoint = screenPoint
            if let wid = windowID, wid > 0 { session.targetWindowID = wid }
            if let p = pid, p > 0 { session.targetPid = p }

            let bounds = session.windowBounds
            if bounds.width > 10 && bounds.height > 10 {
                let nx = max(0.0, min(1.0, (screenPoint.x - bounds.x) / bounds.width))
                let ny = max(0.0, min(1.0, (screenPoint.y - bounds.y) / bounds.height))
                withAnimation(.interactiveSpring(response: 0.12, dampingFraction: 0.78)) {
                    session.cursorNormX = nx
                    session.cursorNormY = ny
                    session.cursorTiltDegrees = max(-20.0, min(20.0, tiltAngle))
                    session.showCursor = true
                    if let lbl = label, !lbl.isEmpty {
                        session.cursorBadge = lbl
                    }
                }
            }
            let isFront = SyntheticFocusEnforcer.shared.isTargetPointVisibleOnDesktop(
                point: screenPoint,
                windowID: session.targetWindowID,
                pid: session.targetPid
            )
            session.isBackgroundMode = !isFront
            if isFront {
                self.removeSessionOnMain(key)
            } else {
                self.activateAndShowSessionOnMain(session)
                self.refreshThumbnail(for: session)
            }
        }
    }

    public func updateCursorPressed(_ pressed: Bool, screenPoint: ScreenPoint, sessionKey: String? = nil) {
        let key = resolvedKey(sessionKey)
        guard coordinator.isEnabled else { return }
        runOnMain {
            guard let session = self.sessionOnMain(for: key, createIfMissing: false) else { return }
            let b = session.windowBounds
            if b.width > 10 && b.height > 10 {
                session.cursorNormX = max(0.0, min(1.0, (screenPoint.x - b.x) / b.width))
                session.cursorNormY = max(0.0, min(1.0, (screenPoint.y - b.y) / b.height))
            }
            withAnimation(.spring(response: 0.15, dampingFraction: 0.65)) {
                session.cursorPressed = pressed
            }
            if !pressed {
                self.refreshThumbnail(for: session)
            }
        }
    }

    private func showHighlightOnMain(session: MiniPreviewSessionModel, rect: ScreenRect, label: String?, locked: Bool) {
        let b = session.windowBounds
        guard b.width > 10, b.height > 10 else { return }
        let nx = max(0.0, min(1.0, (rect.x - b.x) / b.width))
        let ny = max(0.0, min(1.0, (rect.y - b.y) / b.height))
        let nw = max(0.02, min(1.0 - nx, rect.width / b.width))
        let nh = max(0.02, min(1.0 - ny, rect.height / b.height))
        session.highlightNormRect = CGRect(x: nx, y: ny, width: nw, height: nh)
        session.highlightLabel = label
        session.highlightLocked = locked
    }

    public func showHighlight(rect: ScreenRect, label: String?, locked: Bool = false, sessionKey: String? = nil) {
        let key = resolvedKey(sessionKey)
        guard coordinator.isEnabled else { return }
        runOnMain {
            guard let session = self.sessionOnMain(for: key, createIfMissing: false) else { return }
            self.showHighlightOnMain(session: session, rect: rect, label: label, locked: locked)
        }
    }

    public func clearHighlight(sessionKey: String? = nil) {
        let key = resolvedKey(sessionKey)
        runOnMain {
            guard let session = self.sessionOnMain(for: key, createIfMissing: false) else { return }
            session.highlightNormRect = nil
            session.highlightLabel = nil
            session.highlightLocked = false
        }
    }

    public func addClickRipple(at point: ScreenPoint, sessionKey: String? = nil) {
        let key = resolvedKey(sessionKey)
        guard coordinator.isEnabled else { return }
        runOnMain {
            guard let session = self.sessionOnMain(for: key, createIfMissing: false) else { return }
            let b = session.windowBounds
            guard b.width > 10, b.height > 10 else { return }
            let nx = max(0.0, min(1.0, (point.x - b.x) / b.width))
            let ny = max(0.0, min(1.0, (point.y - b.y) / b.height))
            let ripple = MiniPreviewRipple(normX: nx, normY: ny)
            session.ripples.append(ripple)
            self.refreshThumbnail(for: session)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak session] in
                session?.ripples.removeAll { $0.id == ripple.id }
            }
        }
    }

    public func updateStatus(_ text: String, sessionKey: String? = nil) {
        let key = resolvedKey(sessionKey)
        runOnMain {
            guard let session = self.sessionOnMain(for: key, createIfMissing: false) else { return }
            session.statusText = GeminiPalette.cleanStatusText(text)
            if session.targetWindowID > 0 || session.targetPid > 0 {
                let isFront = SyntheticFocusEnforcer.shared.isTargetPointVisibleOnDesktop(
                    point: session.lastScreenPoint,
                    windowID: session.targetWindowID,
                    pid: session.targetPid
                )
                session.isBackgroundMode = !isFront
                if isFront {
                    self.removeSessionOnMain(key)
                    return
                }
                if session.isVisible {
                    self.scheduleAutoHide(for: session)
                }
            }
        }
    }

    public func updateOperatorTelemetry(
        agentName: String,
        modelName: String,
        stepCount: Int,
        costUSD: Double,
        sessionKey: String? = nil
    ) {
        let key = resolvedKey(sessionKey)
        runOnMain {
            guard let session = self.sessionOnMain(for: key) else { return }
            session.operatorAgentName = agentName
            session.operatorModelName = modelName
            session.operatorStepCount = stepCount
            session.operatorCostUSD = costUSD
        }
    }

    public func summonTargetWindow(sessionKey: String? = nil) {
        let key = resolvedKey(sessionKey)
        runOnMain {
            guard let session = self.coordinator.sessions[key] else { return }
            let pid = session.targetPid
            let wid = session.targetWindowID
            let pt = session.lastScreenPoint
            let badge = session.cursorBadge
            guard pid > 0, wid > 0 else { return }

            AXScanner.shared.raiseWindow(pid: pid, windowID: wid)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                session.isBackgroundMode = false
                session.statusText = "已唤起真实窗口至前台"
                VirtualCursorWindowController.shared.moveCursor(
                    to: pt,
                    windowID: wid,
                    pid: pid,
                    tiltAngle: 0.0,
                    label: badge
                )
                self.removeSessionOnMain(key)
            }
        }
    }

    public func hidePreview(sessionKey: String? = nil) {
        runOnMain {
            if let explicit = sessionKey, !explicit.isEmpty {
                self.removeSessionOnMain(explicit)
            } else {
                self.hideAllPanelsOnMain()
            }
        }
    }

    /// Transitions and closes ONLY the specified session (never affecting other concurrent sessions).
    public func completeAndHidePreview(sessionKey: String? = nil) {
        let key = resolvedKey(sessionKey)
        runOnMain {
            guard let session = self.coordinator.sessions[key] else { return }
            session.autoHideWorkItem?.cancel()
            session.thinkingStatusWorkItem?.cancel()
            guard session.isVisible else {
                self.removeSessionOnMain(key)
                return
            }
            session.statusText = "本次操作任务已完成"
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.removeSessionOnMain(key)
            }
            session.autoHideWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: item)
        }
    }

    private func activateAndShowSessionOnMain(_ session: MiniPreviewSessionModel) {
        guard coordinator.isEnabled, session.targetWindowID > 0 else { return }
        session.isVisible = true
        coordinator.sessionState.activate(sessionKey: session.sessionKey)
        relayoutPanelsOnMain()
        scheduleAutoHide(for: session)
    }

    private func removeSessionOnMain(_ key: String) {
        if let session = coordinator.sessions[key] {
            session.glideTimer?.invalidate()
            session.glideTimer = nil
            session.autoHideWorkItem?.cancel()
            session.thinkingStatusWorkItem?.cancel()
            session.isVisible = false
        }
        coordinator.sessionState.remove(sessionKey: key)
        if let panel = stackedPanels.removeValue(forKey: key) {
            panel.orderOut(nil)
            panel.close()
        }
        stackedPanelSizes.removeValue(forKey: key)
        stackedPanelOverflows.removeValue(forKey: key)
        relayoutPanelsOnMain()
    }

    private func hideAllPanelsOnMain() {
        for session in coordinator.sessions.values {
            session.glideTimer?.invalidate()
            session.glideTimer = nil
            session.autoHideWorkItem?.cancel()
            session.thinkingStatusWorkItem?.cancel()
            session.isVisible = false
        }
        for key in coordinator.sessionState.orderedKeys {
            coordinator.sessionState.remove(sessionKey: key)
        }
        for (_, panel) in stackedPanels {
            panel.orderOut(nil)
            panel.close()
        }
        stackedPanels.removeAll()
        stackedPanelSizes.removeAll()
        stackedPanelOverflows.removeAll()
        compositePanel?.orderOut(nil)
        totalOccupiedHeightCached = 0
        coordinator.overflowCount = 0
    }

    private func makePanel(frame: CGRect, rootView: AnyView) -> MiniPreviewPanel {
        let win = MiniPreviewPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = false
        win.isMovableByWindowBackground = true
        win.level = .floating
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let hosting = NSHostingView(rootView: rootView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.layer?.cornerRadius = 14
        hosting.layer?.masksToBounds = true
        win.contentView = hosting
        return win
    }

    private func relayoutPanelsOnMain() {
        guard coordinator.isEnabled, !coordinator.sessionState.shouldHideAll else {
            for (_, p) in stackedPanels { p.orderOut(nil) }
            compositePanel?.orderOut(nil)
            totalOccupiedHeightCached = 0
            coordinator.overflowCount = 0
            return
        }

        let screenFrame = visibleScreenFrame()
        let descriptors: [PiPSessionDescriptor] = coordinator.sessionState.orderedKeys.compactMap { key in
            guard let s = coordinator.sessions[key], s.isVisible, s.targetWindowID > 0 else { return nil }
            return PiPSessionDescriptor(sessionKey: key, bounds: s.windowBounds)
        }
        guard !descriptors.isEmpty else {
            for (_, p) in stackedPanels { p.orderOut(nil) }
            compositePanel?.orderOut(nil)
            totalOccupiedHeightCached = 0
            coordinator.overflowCount = 0
            return
        }

        let width = coordinator.preferredWindowWidth

        switch coordinator.layoutMode {
        case .stacked:
            compositePanel?.orderOut(nil)
            let layout = PiPLayoutGeometry.computeStackedLayout(
                sessions: descriptors,
                preferredWidth: width,
                visibleScreenFrame: screenFrame
            )
            coordinator.overflowCount = layout.overflowCount
            totalOccupiedHeightCached = layout.totalHeight

            let visibleKeys = Set(layout.cards.map(\.sessionKey))
            for (k, p) in Array(stackedPanels) where !visibleKeys.contains(k) {
                p.orderOut(nil)
                p.close()
                stackedPanels.removeValue(forKey: k)
                stackedPanelSizes.removeValue(forKey: k)
                stackedPanelOverflows.removeValue(forKey: k)
            }

            for (idx, card) in layout.cards.enumerated() {
                guard let session = coordinator.sessions[card.sessionKey] else { continue }
                let isTopCard = (idx == layout.cards.count - 1)
                let badgeOverflow = isTopCard ? layout.overflowCount : 0
                let cardView = AnyView(
                    MiniPreviewSingleCardRootView(
                        session: session,
                        cardSize: card.size,
                        overflowCount: badgeOverflow,
                        onSummon: { [weak self] in self?.summonTargetWindow(sessionKey: card.sessionKey) },
                        onClose: { [weak self] in self?.hidePreview(sessionKey: card.sessionKey) }
                    )
                )
                if let existing = stackedPanels[card.sessionKey] {
                    let prevSize = stackedPanelSizes[card.sessionKey] ?? .zero
                    let prevOverflow = stackedPanelOverflows[card.sessionKey] ?? 0
                    if abs(prevSize.width - card.size.width) > 1.0 || abs(prevSize.height - card.size.height) > 1.0 || prevOverflow != badgeOverflow {
                        let hosting = NSHostingView(rootView: cardView)
                        hosting.wantsLayer = true
                        hosting.layer?.backgroundColor = NSColor.clear.cgColor
                        hosting.layer?.cornerRadius = 14
                        hosting.layer?.masksToBounds = true
                        existing.contentView = hosting
                    }
                    existing.setFrame(card.frame, display: true, animate: false)
                    if !existing.isVisible { existing.orderFrontRegardless() }
                    stackedPanelSizes[card.sessionKey] = card.size
                    stackedPanelOverflows[card.sessionKey] = badgeOverflow
                } else {
                    let created = makePanel(frame: card.frame, rootView: cardView)
                    created.orderFrontRegardless()
                    stackedPanels[card.sessionKey] = created
                    stackedPanelSizes[card.sessionKey] = card.size
                    stackedPanelOverflows[card.sessionKey] = badgeOverflow
                }
            }

        case .tabbed:
            for (_, p) in stackedPanels { p.orderOut(nil) }
            let selectedDesc = descriptors.first(where: { $0.sessionKey == coordinator.sessionState.selectedKey }) ?? descriptors[0]
            let layout = PiPLayoutGeometry.computeTabbedLayout(
                selectedBounds: selectedDesc.bounds,
                sessionCount: descriptors.count,
                preferredWidth: width,
                visibleScreenFrame: screenFrame
            )
            coordinator.compositeSize = CGSize(width: layout.frame.width, height: layout.frame.height)
            coordinator.tabBarHeight = layout.tabBarHeight
            coordinator.overflowCount = 0
            totalOccupiedHeightCached = Double(layout.frame.height)

            if compositePanel == nil || compositeMode != .tabbed {
                compositePanel?.orderOut(nil)
                compositePanel?.close()
                let view = AnyView(
                    MiniPreviewTabbedRootView(
                        coordinator: coordinator,
                        onSelectTab: { [weak self] key in self?.selectTab(sessionKey: key) },
                        onSummon: { [weak self] key in self?.summonTargetWindow(sessionKey: key) },
                        onClose: { [weak self] key in self?.hidePreview(sessionKey: key) }
                    )
                )
                compositePanel = makePanel(frame: layout.frame, rootView: view)
                compositeMode = .tabbed
            }
            compositePanel?.setFrame(layout.frame, display: true, animate: false)
            if compositePanel?.isVisible == false {
                compositePanel?.orderFrontRegardless()
            }

        case .grid2x2:
            for (_, p) in stackedPanels { p.orderOut(nil) }
            let layout = PiPLayoutGeometry.computeGrid2x2Layout(
                sessions: descriptors,
                preferredWidth: width,
                visibleScreenFrame: screenFrame
            )
            coordinator.compositeSize = CGSize(width: layout.frame.width, height: layout.frame.height)
            coordinator.gridCellSize = layout.cellSize
            coordinator.gridColumns = layout.columns
            coordinator.gridRows = layout.rows
            coordinator.overflowCount = layout.overflowCount
            totalOccupiedHeightCached = Double(layout.frame.height)

            if compositePanel == nil || compositeMode != .grid2x2 {
                compositePanel?.orderOut(nil)
                compositePanel?.close()
                let view = AnyView(
                    MiniPreviewGridRootView(
                        coordinator: coordinator,
                        onSummon: { [weak self] key in self?.summonTargetWindow(sessionKey: key) },
                        onClose: { [weak self] key in self?.hidePreview(sessionKey: key) }
                    )
                )
                compositePanel = makePanel(frame: layout.frame, rootView: view)
                compositeMode = .grid2x2
            }
            compositePanel?.setFrame(layout.frame, display: true, animate: false)
            if compositePanel?.isVisible == false {
                compositePanel?.orderFrontRegardless()
            }
        }
    }

    private func scheduleAutoHide(for session: MiniPreviewSessionModel) {
        session.autoHideWorkItem?.cancel()
        session.thinkingStatusWorkItem?.cancel()

        let thinkingItem = DispatchWorkItem { [weak session] in
            guard let session, session.isVisible else { return }
            session.statusText = "Agent 正在分析与规划下一步..."
        }
        session.thinkingStatusWorkItem = thinkingItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: thinkingItem)

        let key = session.sessionKey
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.removeSessionOnMain(key)
        }
        session.autoHideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: item)
    }

    private func evaluateForegroundVisibilityForAllSessions() {
        let keys = coordinator.sessionState.orderedKeys
        for key in keys {
            guard let session = coordinator.sessions[key],
                  session.isVisible,
                  session.targetPid > 0 || session.targetWindowID > 0 else { continue }
            let isFront = SyntheticFocusEnforcer.shared.isTargetPointVisibleOnDesktop(
                point: session.lastScreenPoint,
                windowID: session.targetWindowID,
                pid: session.targetPid
            )
            session.isBackgroundMode = !isFront
            if isFront {
                removeSessionOnMain(key)
            }
        }
    }

    private func onPeriodicTick() {
        let cfg = AuditAndSecurityGuard.shared.loadConfig()
        if cfg.pipLayoutMode != coordinator.layoutMode || abs(cfg.pipWindowWidth - coordinator.preferredWindowWidth) > 0.5 {
            coordinator.layoutMode = cfg.pipLayoutMode
            coordinator.preferredWindowWidth = cfg.pipWindowWidth
            relayoutPanelsOnMain()
        }

        guard coordinator.isEnabled, !coordinator.sessionState.shouldHideAll else { return }
        switch coordinator.layoutMode {
        case .stacked:
            for key in coordinator.sessionState.orderedKeys.prefix(3) {
                if let session = coordinator.sessions[key] { refreshThumbnail(for: session) }
            }
        case .tabbed:
            if let selected = coordinator.selectedSession { refreshThumbnail(for: selected) }
        case .grid2x2:
            for key in coordinator.sessionState.orderedKeys.prefix(4) {
                if let session = coordinator.sessions[key] { refreshThumbnail(for: session) }
            }
        }
    }

    private func refreshThumbnail(for session: MiniPreviewSessionModel) {
        guard coordinator.isEnabled, session.isVisible else { return }
        let wid = session.targetWindowID
        let pid = session.targetPid
        guard wid > 0 else { return }
        if session.isCapturingFrame { return }
        session.isCapturingFrame = true

        captureQueue.async { [weak self, weak session] in
            defer {
                DispatchQueue.main.async { session?.isCapturingFrame = false }
            }
            guard let self, let session else { return }
            guard let captured = ScreenCaptureService.shared.captureWindowThumbnail(windowID: wid, maxDimension: 680) else {
                let snap = ElementSnapshotStore.shared.snapshot(forPid: pid) ?? ElementSnapshotStore.shared.currentSnapshot()
                let elements: [UIElementRef]
                if let s = snap, s.activePid == pid, !s.elements.isEmpty {
                    elements = s.elements
                } else if pid > 0 {
                    elements = AXScanner.shared.scanApplication(preferredWindowID: wid, updateLiveMap: false).elements
                } else {
                    elements = []
                }
                if !elements.isEmpty {
                    DispatchQueue.main.async { session.wireframeElements = elements }
                }
                return
            }

            let nsImage = NSImage(
                cgImage: captured.image,
                size: NSSize(width: captured.image.width, height: captured.image.height)
            )
            let isFront = SyntheticFocusEnforcer.shared.isWindowFrontmostOnScreen(windowID: wid, pid: pid)
            DispatchQueue.main.async {
                session.previewImage = nsImage
                let prevBounds = session.contentBounds
                if captured.bounds.width >= 60 && captured.bounds.height >= 60 {
                    session.contentBounds = captured.bounds
                    if abs(prevBounds.width - captured.bounds.width) > 2.0 || abs(prevBounds.height - captured.bounds.height) > 2.0 {
                        self.relayoutPanelsOnMain()
                    }
                }
                if session.isBackgroundMode != !isFront {
                    session.isBackgroundMode = !isFront
                    if !isFront {
                        VirtualCursorWindowController.shared.hideCursor()
                    }
                }
                if isFront {
                    self.removeSessionOnMain(session.sessionKey)
                }
            }
        }
    }
}

// MARK: - SwiftUI Views

struct MiniPreviewSingleCardRootView: View {
    @ObservedObject var session: MiniPreviewSessionModel
    let cardSize: CGSize
    var overflowCount: Int = 0
    let onSummon: () -> Void
    let onClose: () -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            MiniPreviewCardContentView(
                session: session,
                onSummon: onSummon,
                onClose: onClose
            )
            if overflowCount > 0 {
                Text("+\(overflowCount) 个任务")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(GeminiPalette.violet.opacity(0.88)))
                    .padding(.top, 36)
                    .padding(.trailing, 8)
            }
        }
        .frame(width: cardSize.width, height: cardSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(GeminiPalette.auroraGradient, lineWidth: 1.4)
        )
    }
}

struct MiniPreviewTabbedRootView: View {
    @ObservedObject var coordinator: MiniPreviewCoordinatorModel
    let onSelectTab: (String) -> Void
    let onSummon: (String) -> Void
    let onClose: (String) -> Void

    var body: some View {
        let sessions = coordinator.orderedActiveSessions
        let selected = coordinator.selectedSession
        VStack(spacing: 0) {
            if sessions.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(sessions) { s in
                            let isSelected = (s.sessionKey == selected?.sessionKey)
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(isSelected ? GeminiPalette.mint : GeminiPalette.skyBlue.opacity(0.5))
                                    .frame(width: 5, height: 5)
                                Text(s.operatorAgentName)
                                    .font(.system(size: 9.5, weight: isSelected ? .bold : .medium))
                                    .foregroundColor(.white.opacity(isSelected ? 1.0 : 0.72))
                                    .lineLimit(1)
                                if s.operatorCostUSD > 0 {
                                    Text(String(format: "$%.3f", s.operatorCostUSD))
                                        .font(.system(size: 8.5, design: .monospaced))
                                        .foregroundColor(GeminiPalette.mint)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                Button(action: { onClose(s.sessionKey) }) {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 7.5, weight: .bold))
                                        .foregroundColor(.white.opacity(0.75))
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(
                                Capsule()
                                    .fill(isSelected ? GeminiPalette.blue.opacity(0.45) : Color.white.opacity(0.08))
                            )
                            .contentShape(Rectangle())
                            .onTapGesture { onSelectTab(s.sessionKey) }
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
                .frame(height: 30)
                .background(GeminiPalette.canvasDeep.opacity(0.95))
            }

            if let selected {
                MiniPreviewCardContentView(
                    session: selected,
                    onSummon: { onSummon(selected.sessionKey) },
                    onClose: { onClose(selected.sessionKey) }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeminiPalette.canvasDeep
            }
        }
        .frame(width: coordinator.compositeSize.width, height: coordinator.compositeSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(GeminiPalette.auroraGradient, lineWidth: 1.4)
        )
    }
}

struct MiniPreviewGridRootView: View {
    @ObservedObject var coordinator: MiniPreviewCoordinatorModel
    let onSummon: (String) -> Void
    let onClose: (String) -> Void

    var body: some View {
        let visible = Array(coordinator.orderedActiveSessions.prefix(4))
        let cols = Array(
            repeating: GridItem(.fixed(coordinator.gridCellSize.width), spacing: 8),
            count: max(1, coordinator.gridColumns)
        )
        ZStack(alignment: .bottomTrailing) {
            GeminiPalette.canvasDeep
            if visible.count == 1, let only = visible.first {
                MiniPreviewCardContentView(
                    session: only,
                    onSummon: { onSummon(only.sessionKey) },
                    onClose: { onClose(only.sessionKey) }
                )
                .frame(width: coordinator.compositeSize.width, height: coordinator.compositeSize.height)
            } else {
                LazyVGrid(columns: cols, spacing: 8) {
                    ForEach(visible) { session in
                        MiniPreviewCardContentView(
                            session: session,
                            isCompactCell: true,
                            onSummon: { onSummon(session.sessionKey) },
                            onClose: { onClose(session.sessionKey) }
                        )
                        .frame(width: coordinator.gridCellSize.width, height: coordinator.gridCellSize.height)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(GeminiPalette.subtleBorderGradient, lineWidth: 0.9)
                        )
                    }
                }
                .padding(8)
            }
            if coordinator.overflowCount > 0 {
                Text("+\(coordinator.overflowCount) 更多")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(GeminiPalette.violet.opacity(0.9)))
                    .padding(10)
            }
        }
        .frame(width: coordinator.compositeSize.width, height: coordinator.compositeSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(GeminiPalette.auroraGradient, lineWidth: 1.4)
        )
    }
}

struct MiniPreviewCardContentView: View {
    @ObservedObject var session: MiniPreviewSessionModel
    var isCompactCell: Bool = false
    let onSummon: () -> Void
    let onClose: () -> Void
    @State private var isHovering: Bool = false

    var body: some View {
        GeometryReader { geo in
            let containerSize = CGSize(width: max(1.0, geo.size.width), height: max(1.0, geo.size.height))
            let contentSize: CGSize = {
                if let img = session.previewImage, img.size.width > 1, img.size.height > 1 {
                    return img.size
                }
                return CGSize(width: max(1.0, session.windowBounds.width), height: max(1.0, session.windowBounds.height))
            }()
            let fittedRect = PiPLayoutGeometry.computeAspectFittedRect(contentSize: contentSize, in: containerSize)

            ZStack(alignment: .topLeading) {
                // 1. Unified deep obsidian canvas backdrop
                GeminiPalette.canvasDeep

                // 2. Centered aspect-fit preview image (never stretched or left-aligned)
                if let img = session.previewImage {
                    Image(nsImage: img)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: containerSize.width, height: containerSize.height, alignment: .center)
                } else if !session.wireframeElements.isEmpty {
                    MiniPreviewWireframeView(
                        elements: session.wireframeElements,
                        windowBounds: session.windowBounds,
                        canvasSize: fittedRect.size
                    )
                    .frame(width: fittedRect.width, height: fittedRect.height)
                    .position(x: fittedRect.midX, y: fittedRect.midY)
                } else {
                    VStack(spacing: 6) {
                        GeminiSparkleIcon(size: isCompactCell ? 16 : 20, showHalo: false)
                        Text(session.appName)
                            .font(.system(size: isCompactCell ? 10 : 11.5, weight: .semibold))
                            .foregroundColor(.white.opacity(0.82))
                            .lineLimit(1)
                    }
                    .frame(width: containerSize.width, height: containerSize.height)
                }

                // Bottom subtle scrim for status readability
                VStack {
                    Spacer()
                    LinearGradient(
                        colors: [Color.clear, GeminiPalette.canvasDeep.opacity(0.32), GeminiPalette.canvasDeep.opacity(0.62)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 36)
                }
                .allowsHitTesting(false)

                // 3. Highlight box mapped into `fittedRect`
                if let normRect = session.highlightNormRect {
                    let mapped = PiPLayoutGeometry.mapNormalizedRect(normRect, into: fittedRect)
                    let hw = max(8.0, mapped.width)
                    let hh = max(6.0, mapped.height)
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(GeminiPalette.blue.opacity(session.highlightLocked ? 0.16 : 0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(GeminiPalette.auroraGradient, lineWidth: session.highlightLocked ? 1.5 : 1.0)
                                .opacity(0.75)
                        )
                        .frame(width: hw, height: hh)
                        .position(x: mapped.midX, y: mapped.midY)
                }

                // 4. Click ripples mapped into `fittedRect`
                ForEach(session.ripples) { ripple in
                    let pt = PiPLayoutGeometry.mapNormalizedPoint(normX: ripple.normX, normY: ripple.normY, into: fittedRect)
                    MiniPreviewRippleView()
                        .position(x: pt.x, y: pt.y)
                }

                // 5. Virtual cursor mapped into `fittedRect`
                if session.showCursor {
                    let pt = PiPLayoutGeometry.mapNormalizedPoint(normX: session.cursorNormX, normY: session.cursorNormY, into: fittedRect)
                    UnifiedGeminiCursorView(
                        isPressed: session.cursorPressed,
                        tiltDegrees: session.cursorTiltDegrees,
                        scale: isCompactCell ? 0.72 : 0.86
                    )
                    .offset(x: pt.x, y: pt.y)
                }

                // 6. Top Bar: Non-overlapping Agent/Model + fixed cost + independent right controls
                VStack {
                    HStack(spacing: 4) {
                        HStack(spacing: 4) {
                            GeminiSparkleIcon(size: isCompactCell ? 9.5 : 11, showHalo: false)
                            Text(isCompactCell ? session.operatorAgentName : session.displayOperatorLabel)
                                .font(.system(size: isCompactCell ? 8.5 : 9.5, weight: .semibold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .layoutPriority(0)
                            if session.operatorCostUSD > 0 {
                                Text(String(format: "$%.4f", session.operatorCostUSD))
                                    .font(.system(size: isCompactCell ? 8 : 9, weight: .bold, design: .monospaced))
                                    .foregroundColor(GeminiPalette.mint)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .layoutPriority(1)
                            }
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .frame(minWidth: 0)
                        .background(
                            Capsule()
                                .fill(GeminiPalette.canvasDeep.opacity(0.84))
                                .overlay(
                                    Capsule()
                                        .strokeBorder(GeminiPalette.subtleBorderGradient, lineWidth: 0.8)
                                )
                        )

                        Spacer(minLength: 4)

                        if isHovering {
                            HStack(spacing: 4) {
                                if !isCompactCell {
                                    Button(action: onSummon) {
                                        HStack(spacing: 2.5) {
                                            Image(systemName: "macwindow.on.rectangle")
                                                .font(.system(size: 8.5, weight: .bold))
                                            Text("唤起")
                                                .font(.system(size: 9.5, weight: .bold))
                                        }
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3.5)
                                        .background(
                                            Capsule()
                                                .fill(GeminiPalette.canvasDeep.opacity(0.90))
                                                .overlay(Capsule().strokeBorder(GeminiPalette.subtleBorderGradient, lineWidth: 0.8))
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }

                                Button(action: onClose) {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundColor(.white.opacity(0.92))
                                        .frame(width: 18, height: 18)
                                        .background(Circle().fill(GeminiPalette.canvasDeep.opacity(0.90)))
                                }
                                .buttonStyle(.plain)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            .layoutPriority(1)
                        }
                    }
                    .padding(6)

                    Spacer()

                    // 7. Bottom Status Bar
                    HStack(spacing: 5) {
                        GeminiSparkleIcon(size: isCompactCell ? 8.5 : 10, showHalo: false)
                        Text(session.statusText)
                            .font(.system(size: isCompactCell ? 8.5 : 9.5, weight: .medium))
                            .foregroundColor(.white.opacity(0.92))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule()
                            .fill(GeminiPalette.canvasDeep.opacity(0.84))
                            .overlay(
                                Capsule()
                                    .strokeBorder(GeminiPalette.subtleBorderGradient, lineWidth: 0.8)
                            )
                    )
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                onSummon()
            }
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.14)) {
                    isHovering = hovering
                }
            }
        }
    }
}

struct MiniPreviewRippleView: View {
    @State private var animate = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(GeminiPalette.auroraGradient, lineWidth: 1.6)
                .frame(width: animate ? 30 : 6, height: animate ? 30 : 6)
                .opacity(animate ? 0.0 : 0.65)
            Circle()
                .fill(GeminiPalette.skyBlue)
                .frame(width: 5, height: 5)
                .shadow(color: GeminiPalette.blue.opacity(0.35), radius: 3)
                .opacity(animate ? 0.0 : 0.65)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.48)) {
                animate = true
            }
        }
    }
}

struct MiniPreviewWireframeView: View {
    let elements: [UIElementRef]
    let windowBounds: ScreenRect
    let canvasSize: CGSize

    var body: some View {
        ZStack(alignment: .topLeading) {
            GeminiPalette.canvasDeep
            let winW = max(80.0, windowBounds.width)
            let winH = max(80.0, windowBounds.height)
            let w = max(1.0, canvasSize.width)
            let h = max(1.0, canvasSize.height)

            ForEach(Array(elements.prefix(90).enumerated()), id: \.offset) { _, el in
                let nx = max(0.0, min(1.0, (el.frame.x - windowBounds.x) / winW))
                let ny = max(0.0, min(1.0, (el.frame.y - windowBounds.y) / winH))
                let nw = max(0.015, min(1.0 - nx, el.frame.width / winW))
                let nh = max(0.015, min(1.0 - ny, el.frame.height / winH))
                let rw = max(6.0, nw * w)
                let rh = max(5.0, nh * h)
                let isInput = (el.role == "textarea" || el.role == "textfield" || el.role == "searchfield")
                let isButton = (el.role == "button")

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(
                            isInput
                                ? GeminiPalette.blue.opacity(0.18)
                                : (isButton ? Color.white.opacity(0.10) : Color.white.opacity(0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .strokeBorder(
                                    isInput
                                        ? GeminiPalette.skyBlue.opacity(0.55)
                                        : Color.white.opacity(isButton ? 0.24 : 0.11),
                                    lineWidth: 0.6
                                )
                        )
                    if rw >= 18 && rh >= 6 && !el.label.isEmpty && el.label != el.role {
                        Text(el.label)
                            .font(.system(size: max(5.5, min(7.5, rh * 0.55)), weight: isInput ? .semibold : .regular))
                            .foregroundColor(.white.opacity(isInput ? 0.92 : 0.72))
                            .lineLimit(1)
                            .padding(.horizontal, 2)
                    }
                }
                .frame(width: rw, height: rh)
                .position(x: nx * w + rw / 2.0, y: ny * h + rh / 2.0)
            }
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
    }
}
