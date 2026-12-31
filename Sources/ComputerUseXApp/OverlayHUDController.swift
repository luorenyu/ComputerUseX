import Foundation
import AppKit
import SwiftUI
import QuartzCore
import OCUCore

public struct RippleItem: Identifiable {
    public let id = UUID()
    public let point: ScreenPoint
    public let button: MouseButton
    public let clickCount: Int
    public let createdAt = Date()
}

public struct TrailSamplePoint: Identifiable {
    public let id = UUID()
    public let point: ScreenPoint
    public let timestamp: TimeInterval
}

public final class HUDViewModel: ObservableObject, @unchecked Sendable {
    @Published public var isHUDEnabled: Bool = true
    @Published public var activeScreenID: CGDirectDisplayID = CGMainDisplayID()
    @Published public var showBorderGlow: Bool = false
    @Published public var pillTitle: String? = nil
    @Published public var pillSubtitle: String? = nil
    @Published public var operatorBadgeText: String = "Antigravity · Gemini 4 Argon Medium"
    @Published public var targetWindowBounds: ScreenRect? = nil
    @Published public var targetAppName: String? = nil
    @Published public var trailPoints: [ScreenPoint] = []
    @Published public var trailSegments: [TrailSamplePoint] = []
    @Published public var highlightRect: ScreenRect? = nil
    @Published public var highlightLabel: String? = nil
    @Published public var highlightLocked: Bool = false
    @Published public var ripples: [RippleItem] = []
    @Published public var recentLogs: [String] = []

    private var fadeWorkItem: DispatchWorkItem?
    private var trailFadeTimer: Timer?
    private var highlightClearItem: DispatchWorkItem?
    private var currentTargetPid: Int32 = 0
    private var currentTargetWindowID: UInt32 = 0
    private var currentTargetBounds: ScreenRect? = nil
    private var lastDesktopVisible: Bool = true

    public init() {}

    public func updateActiveScreen(for point: ScreenPoint) {
        let resolvedID = PermissionManager.shared.displayContaining(point: point).id
        if self.activeScreenID != resolvedID {
            self.activeScreenID = resolvedID
        }
    }

    public func refreshFallbackActiveScreen() {
        if NSApp.isActive {
            if let dashRect = MainDashboardWindowController.shared.currentWindowScreenRect() {
                updateActiveScreen(for: dashRect.center)
            } else {
                updateActiveScreen(for: PermissionManager.shared.currentMouseLocation())
            }
            return
        }
        let pipVM = MiniPreviewWindowController.shared.viewModel
        if pipVM.targetWindowID > 0 && pipVM.windowBounds.width > 10 && pipVM.windowBounds.height > 10 {
            updateActiveScreen(for: pipVM.windowBounds.center)
        } else if let ctx = MouseController.shared.lastResolvedTargetContext, ctx.bounds.width > 10 {
            updateActiveScreen(for: ctx.bounds.center)
        } else if let snapBounds = ElementSnapshotStore.shared.currentSnapshot()?.screenBounds, snapBounds.width > 10 {
            updateActiveScreen(for: snapBounds.center)
        } else {
            updateActiveScreen(for: PermissionManager.shared.currentMouseLocation())
        }
    }

    private var isTargetInBackground: Bool {
        if currentTargetWindowID == 0 && currentTargetPid == 0 {
            let pipVM = MiniPreviewWindowController.shared.viewModel
            guard pipVM.isEnabled, pipVM.targetWindowID > 0 else { return false }
            return !lastDesktopVisible
        }
        return !lastDesktopVisible
    }

    private func shouldShowOnDesktop(at point: ScreenPoint?, windowID: UInt32?, pid: Int32?) -> Bool {
        let effWid = (windowID ?? 0) > 0 ? (windowID ?? 0) : currentTargetWindowID
        let effPid = (pid ?? 0) > 0 ? (pid ?? 0) : currentTargetPid
        if effWid == 0 && effPid == 0 {
            lastDesktopVisible = true
            return true
        }
        if let pt = point {
            let visible = SyntheticFocusEnforcer.shared.isTargetPointVisibleOnDesktop(
                point: pt,
                windowID: effWid,
                pid: effPid
            )
            lastDesktopVisible = visible
            return visible
        }
        if let b = currentTargetBounds, b.width >= 40, b.height >= 40 {
            let visible = SyntheticFocusEnforcer.shared.isWindowFrontmostOnScreen(
                windowID: effWid,
                pid: effPid
            )
            lastDesktopVisible = visible
            return visible
        }
        return lastDesktopVisible
    }

    private func appendTrailPoint(_ point: ScreenPoint) {
        let now = CACurrentMediaTime()
        trailSegments.append(TrailSamplePoint(point: point, timestamp: now))
        if trailSegments.count > 42 {
            trailSegments.removeFirst(trailSegments.count - 42)
        }
        ensureTrailFadeTimerRunning()
    }

    private func ensureTrailFadeTimerRunning() {
        if trailFadeTimer != nil { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] t in
            guard let self = self else {
                t.invalidate()
                return
            }
            let cutoff = CACurrentMediaTime() - 0.26
            self.trailSegments.removeAll { $0.timestamp < cutoff }
            if self.trailSegments.isEmpty {
                t.invalidate()
                self.trailFadeTimer = nil
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        trailFadeTimer = timer
    }

    private func scheduleHighlightAutoClear(after seconds: TimeInterval = 2.5) {
        highlightClearItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            withAnimation(.easeOut(duration: 0.22)) {
                self?.highlightRect = nil
                self?.highlightLabel = nil
                self?.highlightLocked = false
            }
        }
        highlightClearItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    public func handle(_ event: HUDAnimationEvent) {
        let apply = { [weak self] in
            guard let self = self, self.isHUDEnabled else { return }

            switch event {
            case .pipTargetWindow(let pid, let windowID, let appName, let windowTitle, let windowBounds):
                if windowBounds.width > 10 && windowBounds.height > 10 {
                    self.updateActiveScreen(for: windowBounds.center)
                }
                self.currentTargetPid = pid
                self.currentTargetWindowID = windowID
                self.currentTargetBounds = windowBounds
                MiniPreviewWindowController.shared.updateTargetWindow(
                    pid: pid,
                    windowID: windowID,
                    appName: appName,
                    windowTitle: windowTitle,
                    windowBounds: windowBounds
                )
                let isFront = (windowID == 0) || SyntheticFocusEnforcer.shared.isWindowFrontmostOnScreen(windowID: windowID, pid: pid)
                self.lastDesktopVisible = isFront
                if isFront && windowBounds.width >= 80 && windowBounds.height >= 80 {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        self.targetWindowBounds = windowBounds
                        self.targetAppName = appName
                        self.showBorderGlow = true
                        if self.pillTitle == nil {
                            self.pillTitle = "正在操控「\(appName)」"
                            self.pillSubtitle = nil
                        }
                    }
                    self.scheduleAutoFade()
                } else {
                    self.targetWindowBounds = nil
                    self.targetAppName = nil
                }

            case .setActiveGlow(let active):
                if active {
                    self.refreshFallbackActiveScreen()
                }
                if !self.lastDesktopVisible && self.currentTargetWindowID > 0 {
                    self.showBorderGlow = false
                    self.targetWindowBounds = nil
                    self.targetAppName = nil
                    return
                }
                withAnimation(.easeInOut(duration: 0.25)) {
                    self.showBorderGlow = active
                }
                if active {
                    self.scheduleAutoFade()
                }

            case .statusPill(let title, let subtitle):
                if title == "__OPEN_DASHBOARD_CONTROL__" {
                    MainDashboardWindowController.shared.showWindow(section: .control)
                    return
                }
                if title == "__OPEN_DASHBOARD_HISTORY__" {
                    MainDashboardWindowController.shared.showWindow(section: .history)
                    return
                }
                let cleanedTitle = GeminiPalette.cleanStatusText(title)
                let isLocalToast = cleanedTitle.contains("已复制") || cleanedTitle.contains("已安装")
                let isDashboardDemo = cleanedTitle.contains("视觉引擎演示")
                    || cleanedTitle.contains("面板操控演示")
                    || (NSApp.isActive && MainDashboardWindowController.shared.currentWindowScreenRect() != nil)

                if isLocalToast {
                    let pt = MainDashboardWindowController.shared.currentWindowScreenRect()?.center
                        ?? PermissionManager.shared.currentMouseLocation()
                    self.updateActiveScreen(for: pt)
                    self.targetWindowBounds = nil
                    self.targetAppName = nil
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                        self.pillTitle = cleanedTitle
                        self.pillSubtitle = subtitle
                        self.showBorderGlow = false
                    }
                    self.scheduleAutoFade()
                    return
                }

                if isDashboardDemo {
                    let dashRect = MainDashboardWindowController.shared.currentWindowScreenRect()
                    self.updateActiveScreen(for: dashRect?.center ?? PermissionManager.shared.currentMouseLocation())
                    MiniPreviewWindowController.shared.viewModel.targetWindowID = 0
                    self.currentTargetWindowID = 0
                    self.currentTargetPid = 0
                    self.lastDesktopVisible = true
                    self.targetWindowBounds = dashRect
                    self.targetAppName = "ComputerUseX"
                } else {
                    self.refreshFallbackActiveScreen()
                }
                MiniPreviewWindowController.shared.updateStatus(cleanedTitle)
                if !isDashboardDemo && !self.lastDesktopVisible && self.currentTargetWindowID > 0 {
                    self.showBorderGlow = false
                    self.targetWindowBounds = nil
                    self.targetAppName = nil
                    self.pillTitle = nil
                    self.pillSubtitle = nil
                    return
                }
                let pipVM = MiniPreviewWindowController.shared.viewModel
                if !isDashboardDemo && pipVM.targetWindowID > 0 && pipVM.windowBounds.width >= 80 {
                    self.targetWindowBounds = pipVM.windowBounds
                    self.targetAppName = pipVM.appName
                }
                let fgTitle = cleanedTitle.replacingOccurrences(of: "[后台点击]", with: "[前台操控]")
                    .replacingOccurrences(of: "[后台输入]", with: "[前台输入]")
                withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                    self.pillTitle = fgTitle
                    self.pillSubtitle = subtitle
                    self.showBorderGlow = true
                }
                self.scheduleAutoFade()

            case .pointerTrail(let points):
                let now = CACurrentMediaTime()
                self.trailSegments = points.enumerated().map { idx, pt in
                    TrailSamplePoint(point: pt, timestamp: now - Double(points.count - idx) * 0.01)
                }
                if !self.trailSegments.isEmpty {
                    self.ensureTrailFadeTimerRunning()
                }

            case .highlightElement(let rect, let label):
                self.updateActiveScreen(for: rect.center)
                MiniPreviewWindowController.shared.showHighlight(rect: rect, label: label, locked: false)
                if self.shouldShowOnDesktop(at: rect.center, windowID: nil, pid: nil) {
                    withAnimation(.easeOut(duration: 0.14)) {
                        self.highlightRect = rect
                        self.highlightLabel = label
                        self.highlightLocked = false
                    }
                    self.scheduleHighlightAutoClear()
                } else {
                    self.highlightRect = nil
                    self.highlightLabel = nil
                }

            case .targetHighlight(let rect, let label, let locked, let windowID, let pid):
                if let rect = rect {
                    self.updateActiveScreen(for: rect.center)
                    if let wid = windowID, wid > 0 { self.currentTargetWindowID = wid }
                    if let p = pid, p > 0 { self.currentTargetPid = p }
                    MiniPreviewWindowController.shared.showHighlight(rect: rect, label: label, locked: locked)
                    if self.shouldShowOnDesktop(at: rect.center, windowID: windowID, pid: pid) {
                        withAnimation(.easeOut(duration: 0.12)) {
                            self.highlightRect = rect
                            self.highlightLabel = label
                            self.highlightLocked = locked
                        }
                        self.scheduleHighlightAutoClear()
                    } else {
                        self.highlightRect = nil
                        self.highlightLabel = nil
                        self.highlightLocked = false
                    }
                } else {
                    self.highlightClearItem?.cancel()
                    MiniPreviewWindowController.shared.clearHighlight()
                    withAnimation(.easeOut(duration: 0.20)) {
                        self.highlightRect = nil
                        self.highlightLabel = nil
                        self.highlightLocked = false
                    }
                }

            case .clickRipple(let point, let button, let clickCount):
                self.updateActiveScreen(for: point)
                MiniPreviewWindowController.shared.addClickRipple(at: point)
                if !self.shouldShowOnDesktop(at: point, windowID: nil, pid: nil) {
                    return
                }
                let ripple = RippleItem(point: point, button: button, clickCount: clickCount)
                self.ripples.append(ripple)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.68) { [weak self] in
                    self?.ripples.removeAll { $0.id == ripple.id }
                }
                self.scheduleAutoFade()

            case .virtualCursorGlide(let from, let to, let c1, let c2, let duration, let targetRect, let targetLabel, let windowID, let pid):
                self.updateActiveScreen(for: to)
                if let wid = windowID, wid > 0 { self.currentTargetWindowID = wid }
                if let p = pid, p > 0 { self.currentTargetPid = p }
                let showOnDesktop = self.shouldShowOnDesktop(at: to, windowID: windowID, pid: pid)
                if showOnDesktop {
                    MiniPreviewWindowController.shared.hidePreview()
                    if let rect = targetRect {
                        withAnimation(.easeOut(duration: 0.12)) {
                            self.highlightRect = rect
                            self.highlightLabel = targetLabel
                            self.highlightLocked = false
                        }
                        self.scheduleHighlightAutoClear()
                    }
                    VirtualCursorWindowController.shared.glideCursor(
                        from: from,
                        to: to,
                        control1: c1,
                        control2: c2,
                        duration: duration,
                        windowID: windowID,
                        pid: pid,
                        onFrame: { [weak self] pt in
                            self?.appendTrailPoint(pt)
                        }
                    )
                } else {
                    VirtualCursorWindowController.shared.hideCursor()
                    self.highlightRect = nil
                    self.highlightLabel = nil
                    self.trailSegments.removeAll()
                    MiniPreviewWindowController.shared.glideCursor(
                        from: from,
                        to: to,
                        control1: c1,
                        control2: c2,
                        duration: duration,
                        targetRect: targetRect,
                        targetLabel: targetLabel,
                        windowID: windowID,
                        pid: pid
                    )
                }

            case .virtualCursorPressState(let point, let windowID, let pid, let isPressed):
                self.updateActiveScreen(for: point)
                if let wid = windowID, wid > 0 { self.currentTargetWindowID = wid }
                if let p = pid, p > 0 { self.currentTargetPid = p }
                MiniPreviewWindowController.shared.updateCursorPressed(isPressed, screenPoint: point)
                if self.shouldShowOnDesktop(at: point, windowID: windowID, pid: pid) {
                    VirtualCursorWindowController.shared.setPressed(isPressed, at: point, windowID: windowID)
                } else {
                    VirtualCursorWindowController.shared.hideCursor()
                }

            case .virtualCursorMove(let point, let windowID, let pid, let tiltAngle, let label):
                self.updateActiveScreen(for: point)
                if let wid = windowID, wid > 0 { self.currentTargetWindowID = wid }
                if let p = pid, p > 0 { self.currentTargetPid = p }
                MiniPreviewWindowController.shared.updateCursor(
                    screenPoint: point,
                    windowID: windowID,
                    pid: pid,
                    tiltAngle: tiltAngle,
                    label: label
                )
                if self.shouldShowOnDesktop(at: point, windowID: windowID, pid: pid) {
                    self.appendTrailPoint(point)
                    VirtualCursorWindowController.shared.moveCursor(
                        to: point,
                        windowID: windowID,
                        pid: pid,
                        tiltAngle: tiltAngle,
                        label: label
                    )
                } else {
                    VirtualCursorWindowController.shared.hideCursor()
                }

            case .virtualCursorPress(let point, let windowID, let isPressed):
                self.updateActiveScreen(for: point)
                if let wid = windowID, wid > 0 { self.currentTargetWindowID = wid }
                MiniPreviewWindowController.shared.updateCursorPressed(isPressed, screenPoint: point)
                if self.shouldShowOnDesktop(at: point, windowID: windowID, pid: nil) {
                    VirtualCursorWindowController.shared.setPressed(
                        isPressed,
                        at: point,
                        windowID: windowID
                    )
                } else {
                    VirtualCursorWindowController.shared.hideCursor()
                }

            case .virtualCursorHide:
                VirtualCursorWindowController.shared.hideCursor()

            case .operatorStatus(let agentName, let modelName, let currentAction, let actionCount, let totalTokens, let costUSD):
                self.operatorBadgeText = "\(agentName) · \(modelName)"
                MiniPreviewWindowController.shared.updateOperatorTelemetry(
                    agentName: agentName,
                    modelName: modelName,
                    stepCount: actionCount,
                    costUSD: costUSD
                )
                SessionBillWindowController.shared.updateLiveOperator(
                    agentName: agentName,
                    modelName: modelName,
                    currentAction: currentAction,
                    actionCount: actionCount,
                    totalTokens: totalTokens,
                    costUSD: costUSD
                )
                MainDashboardWindowController.shared.refreshData()

            case .sessionBillCompleted(let bill):
                // Silently record the completed bill without popping up the bottom-right floating bill receipt,
                // and close the Mini PiP preview window now that the task session is truly complete.
                SessionBillWindowController.shared.recordCompletedBillSilently(bill)
                MiniPreviewWindowController.shared.completeAndHidePreview()
                VirtualCursorWindowController.shared.hideCursor()
                withAnimation(.easeOut(duration: 0.25)) {
                    self.showBorderGlow = false
                    self.targetWindowBounds = nil
                    self.targetAppName = nil
                    self.pillTitle = nil
                    self.pillSubtitle = nil
                    self.highlightRect = nil
                    self.highlightLabel = nil
                    self.highlightLocked = false
                    self.trailSegments = []
                }
                MainDashboardWindowController.shared.refreshData()

            case .clear:
                withAnimation(.easeOut(duration: 0.2)) {
                    self.showBorderGlow = false
                    self.targetWindowBounds = nil
                    self.targetAppName = nil
                    self.pillTitle = nil
                    self.pillSubtitle = nil
                    self.trailPoints = []
                    self.trailSegments = []
                    self.highlightRect = nil
                    self.highlightLabel = nil
                    self.highlightLocked = false
                    self.ripples = []
                }
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    public func appendLog(_ entry: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            let stamped = "[\(formatter.string(from: Date()))] \(entry)"
            self.recentLogs.insert(stamped, at: 0)
            if self.recentLogs.count > 25 {
                self.recentLogs.removeLast()
            }
        }
    }

    private func scheduleAutoFade() {
        fadeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            withAnimation(.easeInOut(duration: 0.45)) {
                self?.showBorderGlow = false
                self?.targetWindowBounds = nil
                self?.targetAppName = nil
                self?.pillTitle = nil
                self?.pillSubtitle = nil
            }
        }
        fadeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.2, execute: item)
    }
}

public final class OverlayHUDWindowController: @unchecked Sendable {
    public static let shared = OverlayHUDWindowController()
    public let viewModel = HUDViewModel()
    private var panels: [NSPanel] = []
    private var screenObserverRegistered = false

    private init() {}

    public func setupOverlayWindow() {
        DispatchQueue.main.async {
            if !self.screenObserverRegistered {
                self.screenObserverRegistered = true
                NotificationCenter.default.addObserver(
                    forName: NSApplication.didChangeScreenParametersNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    self?.rebuildOverlayPanels()
                }
            }
            guard self.panels.isEmpty else { return }
            self.rebuildOverlayPanels()
        }
    }

    private func rebuildOverlayPanels() {
        for p in self.panels {
            p.orderOut(nil)
            p.close()
        }
        self.panels.removeAll()

        for screen in NSScreen.screens {
            let screenNumber = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            let cgBounds = CGDisplayBounds(screenNumber)
            let originOffset = ScreenPoint(x: Double(cgBounds.origin.x), y: Double(cgBounds.origin.y))

            let overlayPanel = NSPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            overlayPanel.isOpaque = false
            overlayPanel.backgroundColor = .clear
            overlayPanel.hasShadow = false
            overlayPanel.ignoresMouseEvents = true
            overlayPanel.level = .screenSaver
            overlayPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            overlayPanel.contentView = NSHostingView(
                rootView: OverlayHUDRootView(
                    viewModel: self.viewModel,
                    screenID: screenNumber,
                    screenOrigin: originOffset
                )
            )
            overlayPanel.orderFrontRegardless()
            self.panels.append(overlayPanel)
        }
    }
}

struct OverlayHUDRootView: View {
    @ObservedObject var viewModel: HUDViewModel
    let screenID: CGDirectDisplayID
    let screenOrigin: ScreenPoint

    init(
        viewModel: HUDViewModel,
        screenID: CGDirectDisplayID = CGMainDisplayID(),
        screenOrigin: ScreenPoint = ScreenPoint(x: 0, y: 0)
    ) {
        self.viewModel = viewModel
        self.screenID = screenID
        self.screenOrigin = screenOrigin
    }

    private var isCurrentActiveScreen: Bool {
        viewModel.activeScreenID == screenID
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                // 1. Screen Edge Gemini Live Aurora Halo Border (Locked strictly to the currently active screen)
                if viewModel.showBorderGlow && isCurrentActiveScreen {
                    ZStack {
                        // Outer Soft Diffused Aurora Bloom
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        GeminiPalette.skyBlue.opacity(0.65),
                                        GeminiPalette.blue.opacity(0.70),
                                        GeminiPalette.violet.opacity(0.75),
                                        GeminiPalette.coral.opacity(0.65),
                                        GeminiPalette.skyBlue.opacity(0.65)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 12.0
                            )
                            .blur(radius: 14)

                        // Crisp Inner Gemini Aurora Edge
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        GeminiPalette.skyBlue.opacity(0.90),
                                        GeminiPalette.blue.opacity(0.88),
                                        GeminiPalette.violet.opacity(0.90),
                                        GeminiPalette.coral.opacity(0.85),
                                        GeminiPalette.skyBlue.opacity(0.90)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 3.5
                            )
                            .shadow(color: GeminiPalette.blue.opacity(0.65), radius: 10)
                            .shadow(color: GeminiPalette.violet.opacity(0.55), radius: 18)
                    }
                    .ignoresSafeArea()
                    .transition(.opacity)
                }

                // 1B. Target Foreground Window Subtle Border Frame (when operating a topmost window)
                if viewModel.showBorderGlow,
                   isCurrentActiveScreen,
                   let winBounds = viewModel.targetWindowBounds,
                   winBounds.width >= 80,
                   winBounds.height >= 80 {
                    let localX = winBounds.x - screenOrigin.x
                    let localY = winBounds.y - screenOrigin.y

                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(
                            GeminiPalette.auroraGradient,
                            lineWidth: 2.2
                        )
                        .shadow(color: GeminiPalette.blue.opacity(0.55), radius: 8)
                        .shadow(color: GeminiPalette.violet.opacity(0.35), radius: 12)
                        .frame(width: winBounds.width, height: winBounds.height)
                        .position(
                            x: localX + winBounds.width / 2.0,
                            y: localY + winBounds.height / 2.0
                        )
                        .transition(.opacity)
                }

                // 2. Comet Pointer Trail (High-performance Canvas on active screen)
                if isCurrentActiveScreen && viewModel.trailSegments.count >= 2 {
                    PointerTrailCanvasView(
                        samples: viewModel.trailSegments,
                        screenOrigin: screenOrigin
                    )
                    .allowsHitTesting(false)
                }

                // 3. Target Lock-On Element Highlight Box
                if isCurrentActiveScreen,
                   let hRect = viewModel.highlightRect,
                   hRect.width >= 4, hRect.height >= 4 {
                    TargetHighlightOverlayView(
                        rect: hRect,
                        label: viewModel.highlightLabel,
                        locked: viewModel.highlightLocked,
                        screenOrigin: screenOrigin
                    )
                    .allowsHitTesting(false)
                }

                // 4. Click Ripples (Locked to the active screen)
                if isCurrentActiveScreen {
                    ForEach(viewModel.ripples) { ripple in
                        ClickRippleView(ripple: ripple)
                            .position(
                                x: ripple.point.x - screenOrigin.x,
                                y: ripple.point.y - screenOrigin.y
                            )
                    }
                }

                // 5. Floating Bottom Gemini Live Status Capsule (Locked strictly to the currently active screen)
                if isCurrentActiveScreen, let title = viewModel.pillTitle {
                    VStack {
                        Spacer()
                        ZStack {
                            // Ambient Aurora Halo behind the Pill
                            Capsule()
                                .fill(GeminiPalette.auroraHorizontalGradient)
                                .frame(width: 380, height: 54)
                                .blur(radius: 18)
                                .opacity(0.42)

                            HStack(spacing: 14) {
                                GeminiSparkleIcon(size: 20, showHalo: true)

                                VStack(alignment: .leading, spacing: 2.5) {
                                    Text(viewModel.operatorBadgeText)
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(GeminiPalette.auroraHorizontalGradient)
                                    Text(title)
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundColor(.white)
                                    if let sub = viewModel.pillSubtitle, !sub.isEmpty {
                                        Text(sub)
                                            .font(.system(size: 11, weight: .regular, design: .monospaced))
                                            .foregroundColor(Color.white.opacity(0.75))
                                    }
                                }

                                Text("Opt+Esc 急停")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundColor(.white.opacity(0.92))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4)
                                    .background(
                                        Capsule()
                                            .fill(GeminiPalette.surfaceElevated.opacity(0.45))
                                            .overlay(Capsule().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.8))
                                    )
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 11)
                            .background(
                                Capsule()
                                    // Semi-transparent frosted glass: blurred backdrop + light dark tint so the
                                    // content behind the pill stays visible while text remains readable.
                                    .fill(.ultraThinMaterial)
                                    .overlay(Capsule().fill(GeminiPalette.canvasDeep.opacity(0.38)))
                                    .overlay(
                                        Capsule()
                                            .strokeBorder(GeminiPalette.auroraGradient, lineWidth: 1.4)
                                    )
                                    .shadow(color: GeminiPalette.blue.opacity(0.35), radius: 12, y: 2)
                                    .shadow(color: Color.black.opacity(0.45), radius: 14, y: 6)
                            )
                        }
                        .padding(.bottom, 54)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .ignoresSafeArea()
    }
}

struct PointerTrailCanvasView: View {
    let samples: [TrailSamplePoint]
    let screenOrigin: ScreenPoint

    var body: some View {
        Canvas { context, _ in
            let now = CACurrentMediaTime()
            let count = samples.count
            guard count >= 2 else { return }

            for i in 1..<count {
                let p0 = samples[i - 1]
                let p1 = samples[i]
                let dist = p0.point.distance(to: p1.point)
                if dist > 220.0 || dist < 0.2 { continue }

                let age = max(0.0, now - p1.timestamp)
                let ageFactor = max(0.0, min(1.0, 1.0 - (age / 0.24)))
                let posFactor = Double(i) / Double(count - 1)
                let alpha = ageFactor * (0.20 + 0.80 * posFactor)
                guard alpha > 0.02 else { continue }

                let pt0 = CGPoint(x: p0.point.x - screenOrigin.x, y: p0.point.y - screenOrigin.y)
                let pt1 = CGPoint(x: p1.point.x - screenOrigin.x, y: p1.point.y - screenOrigin.y)
                var path = Path()
                path.move(to: pt0)
                path.addLine(to: pt1)

                let width = CGFloat(0.9 + 4.6 * posFactor * ageFactor)
                let color: Color = posFactor > 0.65
                    ? GeminiPalette.skyBlue
                    : (posFactor > 0.30 ? GeminiPalette.blue : GeminiPalette.violet)

                context.stroke(
                    path,
                    with: .color(color.opacity(alpha * 0.35)),
                    style: StrokeStyle(lineWidth: width + 3.2, lineCap: .round, lineJoin: .round)
                )
                context.stroke(
                    path,
                    with: .color(color.opacity(alpha * 0.90)),
                    style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
                )
            }
        }
        .ignoresSafeArea()
    }
}

struct TargetHighlightOverlayView: View {
    let rect: ScreenRect
    let label: String?
    let locked: Bool
    let screenOrigin: ScreenPoint

    var body: some View {
        let pad: Double = locked ? 4.0 : 8.0
        let w = max(16.0, rect.width + pad)
        let h = max(16.0, rect.height + pad)
        let cx = (rect.x - screenOrigin.x) + rect.width / 2.0
        let cy = (rect.y - screenOrigin.y) + rect.height / 2.0

        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(GeminiPalette.blue.opacity(locked ? 0.14 : 0.07))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(GeminiPalette.auroraGradient, lineWidth: locked ? 2.4 : 1.6)
                )
                .shadow(color: GeminiPalette.blue.opacity(locked ? 0.65 : 0.38), radius: locked ? 10 : 6)
                .shadow(color: GeminiPalette.violet.opacity(locked ? 0.45 : 0.25), radius: 14)

            if let lbl = label, !lbl.isEmpty {
                let displayLbl = GeminiPalette.cleanStatusText(lbl)
                if !displayLbl.isEmpty {
                    Text(String(displayLbl.prefix(24)))
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(
                            Capsule()
                                .fill(GeminiPalette.canvasDeep.opacity(0.90))
                                .overlay(Capsule().strokeBorder(GeminiPalette.auroraHorizontalGradient, lineWidth: 1.0))
                        )
                        .offset(x: 0, y: -22)
                }
            }
        }
        .frame(width: w, height: h)
        .position(x: cx, y: cy)
        .scaleEffect(locked ? 1.0 : 1.02)
        .animation(.spring(response: 0.18, dampingFraction: 0.72), value: locked)
    }
}

struct ClickRippleView: View {
    let ripple: RippleItem
    @State private var innerAnimate = false
    @State private var outerAnimate = false

    private var strokeGradient: LinearGradient {
        switch ripple.button {
        case .left:
            return GeminiPalette.auroraGradient
        case .right:
            return LinearGradient(colors: [GeminiPalette.peach, GeminiPalette.coral], startPoint: .topLeading, endPoint: .bottomTrailing)
        case .center:
            return LinearGradient(colors: [GeminiPalette.violet, GeminiPalette.blue], startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }

    var body: some View {
        ZStack {
            // Outer luminous aurora wave
            Circle()
                .stroke(strokeGradient, lineWidth: outerAnimate ? 1.8 : 3.2)
                .frame(width: outerAnimate ? 74 : 12, height: outerAnimate ? 74 : 12)
                .shadow(color: GeminiPalette.blue.opacity(0.75), radius: 8)
                .opacity(outerAnimate ? 0.0 : 0.92)

            // Fast crisp inner impact ring
            Circle()
                .stroke(Color.white.opacity(0.90), lineWidth: 2.2)
                .frame(width: innerAnimate ? 46 : 8, height: innerAnimate ? 46 : 8)
                .opacity(innerAnimate ? 0.0 : 0.98)

            if ripple.clickCount >= 2 {
                Circle()
                    .stroke(strokeGradient, lineWidth: 2.2)
                    .frame(width: outerAnimate ? 96 : 18, height: outerAnimate ? 96 : 18)
                    .opacity(outerAnimate ? 0.0 : 0.85)
            }

            // Bright core flash dot
            Circle()
                .fill(Color.white)
                .frame(width: innerAnimate ? 12 : 7, height: innerAnimate ? 12 : 7)
                .shadow(color: GeminiPalette.skyBlue, radius: 6)
                .opacity(innerAnimate ? 0.0 : 0.95)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.38)) {
                innerAnimate = true
            }
            withAnimation(.easeOut(duration: 0.58)) {
                outerAnimate = true
            }
        }
    }
}
