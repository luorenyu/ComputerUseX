import Foundation
import AppKit
import SwiftUI
import CoreGraphics
import QuartzCore
import OCUCore

/// Subclass of `NSPanel` that disables AppKit's automatic screen/menubar frame clamping,
/// matching Codex's `-[ComputerUse.ComputerUseCursor.Window constrainFrameRect:toScreen:]` while staying above full-screen windows.
public final class VirtualCursorNSWindow: NSPanel {
    public override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        return frameRect
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }
}

public final class VirtualCursorViewModel: ObservableObject, @unchecked Sendable {
    @Published public var isPressed: Bool = false
    @Published public var tiltAngleDegrees: Double = 0.0
    @Published public var stretchScale: Double = 1.0
    @Published public var isVisible: Bool = false
    @Published public var isIdle: Bool = false

    public init() {}
}

/// Manages the persistent, non-intrusive virtual cursor window (`ComputerUseCursor` equivalent).
/// Never moves the user's physical hardware cursor, drives 120Hz native Bézier glides on the main RunLoop,
/// stays softly dimmed during Agent thinking gaps, and auto-hides after 30s of inactivity.
public final class VirtualCursorWindowController: @unchecked Sendable {
    public static let shared = VirtualCursorWindowController()

    public let viewModel = VirtualCursorViewModel()
    private var cursorWindow: VirtualCursorNSWindow?
    private var trackedWindowID: UInt32?
    private var trackedPid: Int32?
    private var lastTrackedWindowOrigin: ScreenPoint?
    private var lastWindowOriginQueryTime: TimeInterval = 0
    private var currentScreenPoint: ScreenPoint = ScreenPoint(x: 400, y: 300)
    private var windowTrackTimer: Timer?
    private var glideTimer: Timer?
    private var isGliding: Bool = false
    private var idleWorkItem: DispatchWorkItem?
    private var autoHideWorkItem: DispatchWorkItem?

    // Tip anchor inside the compact 64x64 window: (18pt from left, 16pt from top => 48pt from bottom)
    private let windowWidth: Double = 64.0
    private let windowHeight: Double = 64.0
    private let tipOffsetX: Double = 18.0
    private let tipOffsetYFromBottom: Double = 48.0

    private init() {}

    private func runOnMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    private func ensureWindowCreatedOnMain() {
        if self.cursorWindow != nil { return }
        let rect = NSRect(x: 300, y: 300, width: self.windowWidth, height: self.windowHeight)
        let win = VirtualCursorNSWindow(
            contentRect: rect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        win.isOpaque = false
        win.backgroundColor = .clear
        win.hasShadow = false
        win.ignoresMouseEvents = true
        win.isFloatingPanel = true
        win.hidesOnDeactivate = false
        win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        win.contentView = NSHostingView(rootView: VirtualCursorRootView(viewModel: self.viewModel))
        self.cursorWindow = win

        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            self?.syncWithTargetWindowMoveIfNeeded()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.windowTrackTimer = timer
    }

    public func ensureWindowCreated() {
        runOnMain {
            self.ensureWindowCreatedOnMain()
        }
    }

    public func glideCursor(
        from start: ScreenPoint,
        to end: ScreenPoint,
        control1: ScreenPoint,
        control2: ScreenPoint,
        duration: TimeInterval,
        windowID: UInt32?,
        pid: Int32?,
        onFrame: ((ScreenPoint) -> Void)? = nil,
        onComplete: (() -> Void)? = nil
    ) {
        runOnMain {
            self.ensureWindowCreatedOnMain()
            guard let win = self.cursorWindow else { return }

            self.glideTimer?.invalidate()
            self.glideTimer = nil
            self.idleWorkItem?.cancel()
            self.autoHideWorkItem?.cancel()

            if let wid = windowID, wid > 0 {
                self.trackedWindowID = wid
                self.trackedPid = pid
            }

            self.currentScreenPoint = start
            self.viewModel.isPressed = false
            self.viewModel.isIdle = false
            self.viewModel.isVisible = true

            win.setFrameOrigin(self.appKitWindowOrigin(forTipAt: start))
            win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
            win.orderFrontRegardless()
            onFrame?(start)

            if duration <= 0.015 {
                self.isGliding = false
                self.currentScreenPoint = end
                win.setFrameOrigin(self.appKitWindowOrigin(forTipAt: end))
                self.viewModel.tiltAngleDegrees = 0.0
                self.viewModel.stretchScale = 1.0
                if let wid = self.trackedWindowID, wid > 0 {
                    self.lastTrackedWindowOrigin = self.queryWindowOrigin(windowID: wid)
                    self.lastWindowOriginQueryTime = CACurrentMediaTime()
                }
                onFrame?(end)
                onComplete?()
                self.scheduleIdleAndAutoHide()
                return
            }

            self.isGliding = true
            let startMediaTime = CACurrentMediaTime()
            let totalDist = max(200.0, start.distance(to: end))

            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] t in
                guard let self = self, let win = self.cursorWindow else {
                    t.invalidate()
                    return
                }
                let elapsed = CACurrentMediaTime() - startMediaTime
                let progress = min(1.0, max(0.0, elapsed / duration))
                let sample = CubicBezierTrajectory.evaluate(
                    from: start,
                    to: end,
                    control1: control1,
                    control2: control2,
                    progress: progress
                )

                self.currentScreenPoint = sample.point
                win.setFrameOrigin(self.appKitWindowOrigin(forTipAt: sample.point))

                let normalizedVx = sample.velocityX / totalDist
                let targetTilt = max(-16.0, min(16.0, normalizedVx * 9.0))
                self.viewModel.tiltAngleDegrees = progress >= 0.96 ? 0.0 : targetTilt
                self.viewModel.stretchScale = (progress < 0.92 && abs(normalizedVx) > 0.15) ? 1.04 : 1.0
                onFrame?(sample.point)

                if progress >= 1.0 {
                    t.invalidate()
                    self.glideTimer = nil
                    self.isGliding = false
                    self.viewModel.tiltAngleDegrees = 0.0
                    self.viewModel.stretchScale = 1.0
                    if let wid = self.trackedWindowID, wid > 0 {
                        self.lastTrackedWindowOrigin = self.queryWindowOrigin(windowID: wid)
                        self.lastWindowOriginQueryTime = CACurrentMediaTime()
                    }
                    onComplete?()
                    self.scheduleIdleAndAutoHide()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            self.glideTimer = timer
        }
    }

    public func moveCursor(
        to point: ScreenPoint,
        windowID: UInt32?,
        pid: Int32?,
        tiltAngle: Double = 0.0,
        label: String? = nil
    ) {
        runOnMain {
            self.ensureWindowCreatedOnMain()
            guard let win = self.cursorWindow else { return }

            self.glideTimer?.invalidate()
            self.glideTimer = nil
            self.isGliding = false
            self.idleWorkItem?.cancel()
            self.autoHideWorkItem?.cancel()

            self.currentScreenPoint = point
            let now = CACurrentMediaTime()
            if let wid = windowID, wid > 0 {
                let changed = self.trackedWindowID != wid
                self.trackedWindowID = wid
                self.trackedPid = pid
                if changed || (now - self.lastWindowOriginQueryTime) > 0.25 {
                    self.lastTrackedWindowOrigin = self.queryWindowOrigin(windowID: wid)
                    self.lastWindowOriginQueryTime = now
                }
            }

            let origin = self.appKitWindowOrigin(forTipAt: point)
            win.setFrameOrigin(origin)

            win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
            win.orderFrontRegardless()

            self.viewModel.isIdle = false
            self.viewModel.isVisible = true
            withAnimation(.interactiveSpring(response: 0.08, dampingFraction: 0.82)) {
                self.viewModel.tiltAngleDegrees = max(-18.0, min(18.0, tiltAngle))
                self.viewModel.stretchScale = abs(tiltAngle) > 2.5 ? 1.05 : 1.0
            }
            self.scheduleIdleAndAutoHide()
        }
    }

    public func setPressed(_ pressed: Bool, at point: ScreenPoint, windowID: UInt32?) {
        runOnMain {
            self.ensureWindowCreatedOnMain()
            self.glideTimer?.invalidate()
            self.glideTimer = nil
            self.isGliding = false
            self.idleWorkItem?.cancel()
            self.autoHideWorkItem?.cancel()

            self.currentScreenPoint = point
            if let win = self.cursorWindow {
                let origin = self.appKitWindowOrigin(forTipAt: point)
                win.setFrameOrigin(origin)
                win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
                win.orderFrontRegardless()
            }
            self.viewModel.isIdle = false
            self.viewModel.isVisible = true
            withAnimation(.spring(response: 0.12, dampingFraction: 0.65)) {
                self.viewModel.isPressed = pressed
                self.viewModel.tiltAngleDegrees = pressed ? -4.0 : 0.0
                self.viewModel.stretchScale = pressed ? 0.82 : 1.0
            }
            self.scheduleIdleAndAutoHide()
        }
    }

    public func hideCursor() {
        runOnMain {
            self.glideTimer?.invalidate()
            self.glideTimer = nil
            self.isGliding = false
            self.idleWorkItem?.cancel()
            self.autoHideWorkItem?.cancel()
            self.viewModel.isIdle = false
            self.viewModel.isVisible = false
            self.cursorWindow?.orderOut(nil)
        }
    }

    private func scheduleIdleAndAutoHide() {
        idleWorkItem?.cancel()
        autoHideWorkItem?.cancel()

        let idleItem = DispatchWorkItem { [weak self] in
            guard let self = self, self.viewModel.isVisible, !self.isGliding else { return }
            withAnimation(.easeInOut(duration: 0.35)) {
                self.viewModel.isIdle = true
                self.viewModel.isPressed = false
                self.viewModel.tiltAngleDegrees = 0.0
                self.viewModel.stretchScale = 1.0
            }
        }
        idleWorkItem = idleItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8, execute: idleItem)

        let hideItem = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isGliding else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                self.viewModel.isVisible = false
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.26) {
                if !self.viewModel.isVisible {
                    self.cursorWindow?.orderOut(nil)
                }
            }
        }
        autoHideWorkItem = hideItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 30.0, execute: hideItem)
    }

    private func appKitWindowOrigin(forTipAt point: ScreenPoint) -> NSPoint {
        let mainHeight = Double(CGDisplayBounds(CGMainDisplayID()).height)
        let nsX = point.x - tipOffsetX
        let nsY = (mainHeight - point.y) - tipOffsetYFromBottom
        return NSPoint(x: nsX, y: nsY)
    }

    private func queryWindowOrigin(windowID: UInt32) -> ScreenPoint? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowID)) as? [[String: Any]],
              let first = list.first,
              let bounds = first[kCGWindowBounds as String] as? [String: CGFloat],
              let x = bounds["X"],
              let y = bounds["Y"] else {
            return nil
        }
        return ScreenPoint(x: Double(x), y: Double(y))
    }

    private func syncWithTargetWindowMoveIfNeeded() {
        guard !isGliding,
              viewModel.isVisible,
              let wid = trackedWindowID, wid > 0,
              let win = cursorWindow,
              let currentOrigin = queryWindowOrigin(windowID: wid) else {
            return
        }

        if let prevOrigin = lastTrackedWindowOrigin {
            let dx = currentOrigin.x - prevOrigin.x
            let dy = currentOrigin.y - prevOrigin.y
            if abs(dx) > 0.5 || abs(dy) > 0.5 {
                currentScreenPoint = ScreenPoint(
                    x: currentScreenPoint.x + dx,
                    y: currentScreenPoint.y + dy
                )
                win.setFrameOrigin(appKitWindowOrigin(forTipAt: currentScreenPoint))
                win.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
                win.orderFrontRegardless()
            }
        }
        lastTrackedWindowOrigin = currentOrigin
    }
}

struct VirtualCursorRootView: View {
    @ObservedObject var viewModel: VirtualCursorViewModel

    var body: some View {
        ZStack(alignment: .topLeading) {
            if viewModel.isVisible {
                UnifiedGeminiCursorView(
                    isPressed: viewModel.isPressed,
                    tiltDegrees: viewModel.tiltAngleDegrees,
                    scale: CGFloat(viewModel.stretchScale)
                )
                .opacity(viewModel.isIdle ? 0.45 : 1.0)
                .offset(x: 18, y: 16)
            }
        }
        .frame(width: 64, height: 64, alignment: .topLeading)
    }
}
