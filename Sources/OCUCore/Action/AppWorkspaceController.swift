import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

public final class AppWorkspaceController: @unchecked Sendable {
    public static let shared = AppWorkspaceController()

    private init() {}

    public func listRunningApps() -> [AppInfo] {
        let workspace = NSWorkspace.shared
        let windowList = currentWindowsByPID()

        let guiApps = workspace.runningApplications.filter { app in
            app.activationPolicy == .regular
        }

        return guiApps.map { app in
            let pid = app.processIdentifier
            return AppInfo(
                name: app.localizedName ?? app.bundleIdentifier ?? "Unknown",
                bundleId: app.bundleIdentifier,
                pid: pid,
                isActive: app.isActive,
                isHidden: app.isHidden,
                windows: windowList[pid] ?? []
            )
        }.sorted { a, b in
            if a.isActive != b.isActive {
                return a.isActive
            }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    public func focusOrLaunchApp(
        identifierOrName: String,
        launchIfNeeded: Bool = true,
        forceForeground: Bool = false
    ) throws -> ActionOutcome {
        try AuditAndSecurityGuard.shared.verifyAppAllowed(appName: identifierOrName)
        let startTime = Date()
        let lower = identifierOrName.lowercased()
        let workspace = NSWorkspace.shared
        let userFrontApp = workspace.frontmostApplication
        let useBackgroundMode = MouseController.shared.useVirtualCursorByDefault && !forceForeground

        if let running = workspace.runningApplications.first(where: { app in
            (app.localizedName?.lowercased() == lower) ||
            (app.bundleIdentifier?.lowercased() == lower) ||
            (app.localizedName?.lowercased().contains(lower) == true)
        }) {
            let name = running.localizedName ?? identifierOrName
            let pid = running.processIdentifier

            // In default Virtual Cursor / background mode, pin and target the application in the background
            // WITHOUT calling `running.activate()` or `kAXRaiseAction` (which would steal the user's window/input focus
            // or pop minimized windows onto the desktop).
            if useBackgroundMode {
                var scan = AXScanner.shared.scanApplication(
                    appNameFilter: name,
                    maxDepth: 10,
                    maxElements: 40
                )
                if !hasOnScreenWindow(pid: pid) || scan.windowFrame == nil {
                    if reopenAppWindowIfNeeded(
                        pid: pid,
                        appName: name,
                        preserveUserFocus: true,
                        preservingFrontmostApp: userFrontApp
                    ) {
                        scan = AXScanner.shared.scanApplication(
                            appNameFilter: name,
                            maxDepth: 10,
                            maxElements: 40
                        )
                    }
                }
                if let front = userFrontApp,
                   front.processIdentifier != pid,
                   workspace.frontmostApplication?.processIdentifier != front.processIdentifier {
                    front.activate()
                }
                let wid = scan.windowID ?? UInt32(listRunningApps().first(where: { $0.pid == pid })?.windows.first?.windowId ?? 0)
                let bounds = scan.windowFrame ?? listRunningApps().first(where: { $0.pid == pid })?.windows.first?.frame ?? PermissionManager.shared.mainScreenBounds()
                if wid > 0 {
                    MouseController.shared.saveTargetContext(
                        pid: pid,
                        windowID: wid,
                        bounds: bounds,
                        appName: name
                    )
                    KillSwitchMonitor.shared.emitHUDEvent(
                        .pipTargetWindow(
                            pid: pid,
                            windowID: wid,
                            appName: name,
                            windowTitle: scan.windowTitle,
                            windowBounds: bounds
                        )
                    )
                }
                KillSwitchMonitor.shared.emitHUDEvent(.statusPill(title: "🪟 已锁定后台目标: \(name)", subtitle: nil))
                return ActionOutcome(
                    action: "focus_app(background)",
                    targetDescription: name,
                    point: bounds.center,
                    details: "pid=\(pid), windowID=\(wid), mode=background-pinned",
                    elapsedMs: Int(Date().timeIntervalSince(startTime) * 1000)
                )
            }

            running.unhide()
            running.activate()
            let axApp = AXUIElementCreateApplication(pid)
            var winsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
               let wins = winsRef as? [AXUIElement], !wins.isEmpty {
                let unminimizedWins = wins.filter { w in
                    var minRef: CFTypeRef?
                    if AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute as CFString, &minRef) == .success,
                       let isMin = minRef as? Bool {
                        return !isMin
                    }
                    return true
                }
                if unminimizedWins.isEmpty, let firstMin = wins.first {
                    AXUIElementSetAttributeValue(firstMin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                    AXUIElementPerformAction(firstMin, kAXRaiseAction as CFString)
                } else if let topWin = unminimizedWins.first {
                    AXUIElementPerformAction(topWin, kAXRaiseAction as CFString)
                }
            }
            Thread.sleep(forTimeInterval: 0.22)
            KillSwitchMonitor.shared.emitHUDEvent(.statusPill(title: "🪟 已激活应用: \(name)", subtitle: nil))
            return ActionOutcome(
                action: "focus_app",
                targetDescription: name,
                details: "pid=\(pid)",
                elapsedMs: Int(Date().timeIntervalSince(startTime) * 1000)
            )
        }

        guard launchIfNeeded else {
            let available = listRunningApps().map(\.name).joined(separator: ", ")
            throw OCUError(
                code: .appNotFound,
                message: "Running application '\(identifierOrName)' not found.",
                recoveryHint: "Available running apps: [\(available)]. Pass launch=true to launch it."
            )
        }

        // Launch via `/usr/bin/open` (use `-g` in background mode so launching never steals foreground focus)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        let bgFlags = useBackgroundMode ? ["-g"] : []
        if identifierOrName.contains(".") && !identifierOrName.hasSuffix(".app") {
            proc.arguments = bgFlags + ["-b", identifierOrName]
        } else {
            proc.arguments = bgFlags + ["-a", identifierOrName]
        }
        try? proc.run()
        proc.waitUntilExit()

        guard proc.terminationStatus == 0 else {
            throw OCUError(
                code: .appNotFound,
                message: "Could not launch application '\(identifierOrName)'.",
                recoveryHint: "Verify the application name or bundle identifier."
            )
        }

        if useBackgroundMode {
            for _ in 0..<10 {
                Thread.sleep(forTimeInterval: 0.15)
                if let launched = workspace.runningApplications.first(where: { app in
                    (app.localizedName?.lowercased() == lower) ||
                    (app.bundleIdentifier?.lowercased() == lower) ||
                    (app.localizedName?.lowercased().contains(lower) == true)
                }), hasOnScreenWindow(pid: launched.processIdentifier) {
                    VirtualDisplayManager.shared.tuckWindowUnderFrontmost(
                        pid: launched.processIdentifier,
                        preservingFrontmostApp: userFrontApp
                    )
                    break
                }
            }
            if let front = userFrontApp, workspace.frontmostApplication?.processIdentifier != front.processIdentifier {
                front.activate()
            }
        } else {
            Thread.sleep(forTimeInterval: 0.35)
        }
        KillSwitchMonitor.shared.emitHUDEvent(.statusPill(title: "🚀 已后台唤起应用: \(identifierOrName)", subtitle: nil))
        return ActionOutcome(
            action: "launch_app",
            targetDescription: identifierOrName,
            elapsedMs: Int(Date().timeIntervalSince(startTime) * 1000)
        )
    }

    /// Opens a directory or reveals a file in Finder in the background WITHOUT stealing foreground focus from the user's
    /// active app (such as `飞书` or `Antigravity`). Because macOS Finder often ignores `open -g <folder>` and pops its
    /// window to the top of the desktop, this method pre-captures the user's active app, opens the folder, immediately
    /// tucks the Finder window underneath the foreground shield window, and restores the user's active app focus.
    public func openFolderInBackground(
        folderPath: String,
        forceForeground: Bool = false
    ) throws -> ActionOutcome {
        try AuditAndSecurityGuard.shared.verifyAppAllowed(appName: "Finder", bundleId: "com.apple.finder")
        let startTime = Date()
        let expandedPath = (folderPath as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expandedPath, isDirectory: &isDir) else {
            throw OCUError(
                code: .invalidArguments,
                message: "Path does not exist: \(expandedPath)",
                recoveryHint: "Provide a valid folder or file path."
            )
        }

        let workspace = NSWorkspace.shared
        let userFrontApp = workspace.frontmostApplication
        let preserveFocus = MouseController.shared.useVirtualCursorByDefault && !forceForeground

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        var args: [String] = []
        if preserveFocus {
            args.append("-g")
        }
        if isDir.boolValue {
            args.append(contentsOf: ["-a", "Finder", expandedPath])
        } else {
            args.append(contentsOf: ["-R", expandedPath])
        }
        proc.arguments = args
        try? proc.run()
        proc.waitUntilExit()

        let finderApp = workspace.runningApplications.first { $0.bundleIdentifier == "com.apple.finder" }
        let finderPid = finderApp?.processIdentifier ?? 0

        if preserveFocus {
            if let front = userFrontApp,
               front.processIdentifier != finderPid,
               workspace.frontmostApplication?.processIdentifier != front.processIdentifier {
                front.activate()
            }
            for _ in 0..<8 {
                if finderPid > 0 && hasOnScreenWindow(pid: finderPid) {
                    VirtualDisplayManager.shared.tuckWindowUnderFrontmost(
                        pid: finderPid,
                        preservingFrontmostApp: userFrontApp
                    )
                    break
                }
                Thread.sleep(forTimeInterval: 0.08)
            }
            if let front = userFrontApp,
               front.processIdentifier != finderPid,
               workspace.frontmostApplication?.processIdentifier != front.processIdentifier {
                front.activate()
            }
        } else {
            Thread.sleep(forTimeInterval: 0.20)
        }

        var wid: UInt32 = 0
        var bounds = PermissionManager.shared.mainScreenBounds()
        if finderPid > 0 {
            let folderName = ((isDir.boolValue ? expandedPath : (expandedPath as NSString).deletingLastPathComponent) as NSString).lastPathComponent
            let scan = AXScanner.shared.scanApplication(
                appNameFilter: finderApp?.localizedName ?? "Finder",
                windowTitleFilter: folderName.isEmpty ? nil : folderName,
                maxDepth: 10,
                maxElements: 40
            )
            wid = scan.windowID ?? UInt32(listRunningApps().first(where: { $0.pid == finderPid })?.windows.first?.windowId ?? 0)
            bounds = scan.windowFrame ?? bounds
            if wid > 0 {
                MouseController.shared.saveTargetContext(
                    pid: finderPid,
                    windowID: wid,
                    bounds: bounds,
                    appName: finderApp?.localizedName ?? "Finder"
                )
                KillSwitchMonitor.shared.emitHUDEvent(
                    .pipTargetWindow(
                        pid: finderPid,
                        windowID: wid,
                        appName: finderApp?.localizedName ?? "Finder",
                        windowTitle: scan.windowTitle,
                        windowBounds: bounds
                    )
                )
            }
        }

        KillSwitchMonitor.shared.emitHUDEvent(
            .statusPill(title: "📂 已后台打开目录", subtitle: (expandedPath as NSString).lastPathComponent)
        )
        return ActionOutcome(
            action: preserveFocus ? "open_folder(background)" : "open_folder",
            targetDescription: expandedPath,
            point: bounds.center,
            details: "pid=\(finderPid), windowID=\(wid), preserveFocus=\(preserveFocus)",
            elapsedMs: Int(Date().timeIntervalSince(startTime) * 1000)
        )
    }

    public func hasOnScreenWindow(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if VirtualDisplayManager.shared.isAppMinimizedOrHidden(pid: pid) {
            return false
        }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.4)
        var winsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
           let wins = winsRef as? [AXUIElement] {
            let unminimized = wins.filter { w in
                var titleRef: CFTypeRef?
                AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &titleRef)
                if let t = titleRef as? String, t.lowercased().contains("watermark") {
                    return false
                }
                var minRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute as CFString, &minRef) == .success,
                   let isMin = minRef as? Bool {
                    return !isMin
                }
                return true
            }
            if !unminimized.isEmpty {
                return true
            }
        }
        return !(currentWindowsByPID()[pid] ?? []).isEmpty
    }

    /// Ensures a running application that currently has 0 open windows across all Spaces (e.g. closed to Dock/tray via Cmd+W or minimized)
    /// reopens or unminimizes its primary window in the background and tucks it underneath the user's active foreground window (e.g. `Antigravity` / `飞书`).
    @discardableResult
    public func reopenAppWindowIfNeeded(
        pid: Int32,
        appName: String,
        preserveUserFocus: Bool = true,
        preservingFrontmostApp: NSRunningApplication? = nil
    ) -> Bool {
        guard pid > 0 else { return false }
        let userFrontApp = preservingFrontmostApp ?? NSWorkspace.shared.frontmostApplication
        if !VirtualDisplayManager.shared.isAppMinimizedOrHidden(pid: pid),
           !(currentWindowsByPID()[pid] ?? []).isEmpty {
            // Window already exists (possibly on another Space): never invoke `/usr/bin/open` which triggers a Space switch.
            return true
        }
        if VirtualDisplayManager.shared.ensureWindowUnminimizedInBackground(
            pid: pid,
            preservingFrontmostApp: userFrontApp
        ) {
            return true
        }
        if hasOnScreenWindow(pid: pid) {
            return true
        }

        let running = NSWorkspace.shared.runningApplications.first(where: { $0.processIdentifier == pid })
        let bundleId = running?.bundleIdentifier ?? ""
        let lowerApp = appName.lowercased()
        let isFinder = (bundleId == "com.apple.finder") || lowerApp == "finder" || lowerApp == "访达"

        // Special case for Finder (`com.apple.finder`): Finder is always running as the desktop shell.
        // Calling `/usr/bin/open -g -b com.apple.finder` either fails to open a folder window when 0 windows exist
        // OR sends `rapp` and steals foreground focus (`⚠️AppActivated(访达)`). Triggering Finder's `File -> New Finder Window`
        // (`Cmd+N`) via Accessibility Menu Bar creates a folder window cleanly in the background!
        if preserveUserFocus && isFinder {
            if AXScanner.shared.performMenuItemNewWindow(pid: pid) {
                for _ in 0..<6 {
                    Thread.sleep(forTimeInterval: 0.10)
                    if hasOnScreenWindow(pid: pid) {
                        VirtualDisplayManager.shared.tuckWindowUnderFrontmost(
                            pid: pid,
                            preservingFrontmostApp: userFrontApp
                        )
                        return true
                    }
                }
            }
        }

        // Only launch/reopen with `-g` (background, no foreground activation, no Space switch)
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        let bgFlags = preserveUserFocus ? ["-g"] : []
        if isFinder {
            let desktopPath = (NSHomeDirectory() as NSString).appendingPathComponent("Desktop")
            proc.arguments = bgFlags + ["-a", "Finder", desktopPath]
        } else if !bundleId.isEmpty {
            proc.arguments = bgFlags + ["-b", bundleId]
        } else {
            proc.arguments = bgFlags + ["-a", appName]
        }
        try? proc.run()
        proc.waitUntilExit()

        for _ in 0..<6 {
            Thread.sleep(forTimeInterval: 0.12)
            if hasOnScreenWindow(pid: pid) {
                if preserveUserFocus {
                    VirtualDisplayManager.shared.tuckWindowUnderFrontmost(
                        pid: pid,
                        preservingFrontmostApp: userFrontApp
                    )
                }
                return true
            }
        }
        if preserveUserFocus,
           let front = userFrontApp,
           front.processIdentifier != pid,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != front.processIdentifier {
            front.activate()
        }
        return false
    }

    public static func resolveUpdatedWindowFrame(
        current: ScreenRect,
        x: Double?,
        y: Double?,
        width: Double?,
        height: Double?
    ) -> ScreenRect {
        ScreenRect(
            x: x ?? current.x,
            y: y ?? current.y,
            width: width ?? current.width,
            height: height ?? current.height
        )
    }

    public static func parseAppsFrameFlags(
        resizeFlag: String?,
        xFlag: String?,
        yFlag: String?,
        widthFlag: String?,
        heightFlag: String?
    ) -> (x: Double?, y: Double?, width: Double?, height: Double?) {
        var rx: Double? = nil
        var ry: Double? = nil
        var rw: Double? = nil
        var rh: Double? = nil
        if let resizeStr = resizeFlag {
            let nums = resizeStr.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if nums.count == 4 {
                rx = nums[0]; ry = nums[1]; rw = nums[2]; rh = nums[3]
            }
        }
        if let s = xFlag, let v = Double(s.trimmingCharacters(in: .whitespaces)) { rx = v }
        if let s = yFlag, let v = Double(s.trimmingCharacters(in: .whitespaces)) { ry = v }
        if let s = widthFlag, let v = Double(s.trimmingCharacters(in: .whitespaces)) { rw = v }
        if let s = heightFlag, let v = Double(s.trimmingCharacters(in: .whitespaces)) { rh = v }
        return (rx, ry, rw, rh)
    }

    public func setFocusedWindowFrame(appName: String? = nil, rect: ScreenRect) throws -> ActionOutcome {
        try setFocusedWindowFrame(
            appName: appName,
            x: rect.x,
            y: rect.y,
            width: rect.width,
            height: rect.height
        )
    }

    public func setFocusedWindowFrame(
        appName: String? = nil,
        x: Double?,
        y: Double?,
        width: Double?,
        height: Double?
    ) throws -> ActionOutcome {
        let startTime = Date()
        let workspace = NSWorkspace.shared
        let targetApp: NSRunningApplication?

        if let name = appName, !name.isEmpty {
            let lower = name.lowercased()
            targetApp = workspace.runningApplications.first {
                $0.localizedName?.lowercased().contains(lower) == true ||
                $0.bundleIdentifier?.lowercased().contains(lower) == true
            }
        } else {
            targetApp = workspace.frontmostApplication
        }

        guard let app = targetApp else {
            throw OCUError(
                code: .appNotFound,
                message: "Target application not found for window resize.",
                recoveryHint: "Specify a running application name."
            )
        }

        let pid = app.processIdentifier
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.5)

        var resolvedWindow: AXUIElement? = nil
        var winRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
           let obj = winRef, CFGetTypeID(obj) == AXUIElementGetTypeID() {
            resolvedWindow = (obj as! AXUIElement)
        } else if AXUIElementCopyAttributeValue(axApp, kAXMainWindowAttribute as CFString, &winRef) == .success,
                  let obj = winRef, CFGetTypeID(obj) == AXUIElementGetTypeID() {
            resolvedWindow = (obj as! AXUIElement)
        } else if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winRef) == .success,
                  let wins = winRef as? [AXUIElement] {
            resolvedWindow = wins.first(where: { w in
                var minRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(w, kAXMinimizedAttribute as CFString, &minRef) == .success,
                   let isMin = minRef as? Bool {
                    return !isMin
                }
                return true
            }) ?? wins.first
        }

        guard let axWindow = resolvedWindow else {
            throw OCUError(
                code: .actionFailed,
                message: "Could not obtain window AXElement for '\(app.localizedName ?? "")'.",
                recoveryHint: "Ensure Accessibility permission is granted and the app has an open window."
            )
        }

        func readWindowFrame(_ window: AXUIElement) -> ScreenRect? {
            var posRef: CFTypeRef?
            var sizeRef: CFTypeRef?
            var pt = CGPoint.zero
            var sz = CGSize.zero
            let gotPos = AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success &&
                posRef.map { AXValueGetValue($0 as! AXValue, .cgPoint, &pt) } == true
            let gotSize = AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success &&
                sizeRef.map { AXValueGetValue($0 as! AXValue, .cgSize, &sz) } == true
            if gotPos && gotSize {
                return ScreenRect(x: Double(pt.x), y: Double(pt.y), width: Double(sz.width), height: Double(sz.height))
            }
            return nil
        }

        let currentFrame = readWindowFrame(axWindow)
            ?? currentWindowsByPID()[pid]?.first?.frame
            ?? PermissionManager.shared.mainScreenBounds()
        let desiredFrame = Self.resolveUpdatedWindowFrame(
            current: currentFrame,
            x: x,
            y: y,
            width: width,
            height: height
        )

        let wantsMove = (x != nil || y != nil)
        let wantsResize = (width != nil || height != nil)

        if wantsMove {
            var pt = CGPoint(x: desiredFrame.x, y: desiredFrame.y)
            if let posVal = AXValueCreate(.cgPoint, &pt) {
                AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, posVal)
            }
        }
        if wantsResize {
            var sz = CGSize(x: desiredFrame.width, y: desiredFrame.height)
            if let sizeVal = AXValueCreate(.cgSize, &sz) {
                AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sizeVal)
            }
        }

        let actualFrame = readWindowFrame(axWindow) ?? desiredFrame
        let wid = AXScanner.shared.cgWindowID(for: axWindow)
            ?? UInt32(currentWindowsByPID()[pid]?.first?.windowId ?? 0)
        if wid > 0 {
            let appDisplayName = app.localizedName ?? appName ?? "Window"
            MouseController.shared.saveTargetContext(
                pid: pid,
                windowID: wid,
                bounds: actualFrame,
                appName: appDisplayName
            )
            KillSwitchMonitor.shared.emitHUDEvent(
                .pipTargetWindow(
                    pid: pid,
                    windowID: wid,
                    appName: appDisplayName,
                    windowTitle: nil,
                    windowBounds: actualFrame
                )
            )
        }

        return ActionOutcome(
            action: wantsResize ? "resize_window" : "move_window",
            targetDescription: app.localizedName ?? "Window",
            point: actualFrame.center,
            details: "frame=(\(Int(actualFrame.x)), \(Int(actualFrame.y)), \(Int(actualFrame.width))x\(Int(actualFrame.height))), background=true",
            elapsedMs: Int(Date().timeIntervalSince(startTime) * 1000)
        )
    }

    public func waitForCondition(
        text: String? = nil,
        timeoutSeconds: Double = 5.0
    ) throws -> ActionOutcome {
        let startTime = Date()
        guard let query = text, !query.isEmpty else {
            let delay = max(0.05, min(30.0, timeoutSeconds))
            KillSwitchMonitor.shared.emitHUDEvent(.statusPill(title: "⏳ 等待 \(String(format: "%.1f", delay))s...", subtitle: nil))
            Thread.sleep(forTimeInterval: delay)
            return ActionOutcome(
                action: "wait",
                targetDescription: "\(delay)s",
                elapsedMs: Int(Date().timeIntervalSince(startTime) * 1000)
            )
        }

        let deadline = Date().addingTimeInterval(max(0.5, timeoutSeconds))
        let lower = query.lowercased()
        KillSwitchMonitor.shared.emitHUDEvent(.statusPill(title: "🔎 等待界面出现: \"\(query)\"", subtitle: nil))

        while Date() < deadline {
            try KillSwitchMonitor.shared.verifySafeToProceed()
            let snap = try ElementSnapshotStore.shared.captureSnapshot(enableOCR: true, enableSoM: false)
            if let found = snap.elements.first(where: { $0.label.lowercased().contains(lower) }) {
                return ActionOutcome(
                    action: "wait_for_text",
                    targetDescription: "\(found.ref) [\(found.label)]",
                    point: found.centerPoint,
                    details: "Found element \(found.ref) at (\(Int(found.centerPoint.x)), \(Int(found.centerPoint.y)))",
                    elapsedMs: Int(Date().timeIntervalSince(startTime) * 1000)
                )
            }
            Thread.sleep(forTimeInterval: 0.35)
        }

        throw OCUError(
            code: .timeout,
            message: "Timed out after \(timeoutSeconds)s waiting for text '\(query)' on screen.",
            recoveryHint: "Take a cux_snapshot to inspect the current UI state."
        )
    }

    /// Automates the macOS native File Picker (`NSOpenPanel` / `openAndSavePanelService`) in one command:
    /// temporarily focuses the target app if needed, sends `Cmd+Shift+G` (Go to Folder), pastes the absolute
    /// file path (while preserving the user's clipboard), confirms the path selection, confirms the Open dialog,
    /// and restores the user's previous foreground app.
    public func uploadFileInOpenPanel(filePath: String, appName: String? = nil, focus: Bool = false) throws -> ActionOutcome {
        let startTime = Date()
        try KillSwitchMonitor.shared.verifySafeToProceed()
        if let refusal = BackgroundGuard.evaluateUploadFile(focus: focus, targetApp: appName) {
            throw OCUError.refused(refusal)
        }
        let expandedPath = (filePath as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expandedPath) else {
            throw OCUError(
                code: .invalidArguments,
                message: "File to upload does not exist at path: \(expandedPath)",
                recoveryHint: "Provide a valid absolute file path."
            )
        }

        let userFrontmostApp = NSWorkspace.shared.frontmostApplication
        let resolvedAppName: String? = {
            if let app = appName, !app.isEmpty { return app }
            if let snapApp = ElementSnapshotStore.shared.currentSnapshot()?.activeApp, !snapApp.isEmpty {
                return snapApp
            }
            return nil
        }()

        let targetPID: Int32? = {
            if let name = resolvedAppName {
                let lower = name.lowercased()
                if let match = NSWorkspace.shared.runningApplications.first(where: {
                    ($0.localizedName?.lowercased() == lower) ||
                    ($0.bundleIdentifier?.lowercased() == lower) ||
                    ($0.localizedName?.lowercased().contains(lower) == true)
                }) {
                    return match.processIdentifier
                }
            }
            return MouseController.shared.lastResolvedTargetContext?.pid
                ?? ElementSnapshotStore.shared.currentSnapshot()?.activePid
        }()

        let runningApp = targetPID.flatMap { NSRunningApplication(processIdentifier: $0) }
        if let appToActivate = runningApp,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != appToActivate.processIdentifier {
            appToActivate.activate()
            Thread.sleep(forTimeInterval: 0.15)
        } else if let name = resolvedAppName, !name.isEmpty {
            _ = try? focusOrLaunchApp(identifierOrName: name, launchIfNeeded: false)
            Thread.sleep(forTimeInterval: 0.15)
        }

        KillSwitchMonitor.shared.emitHUDEvent(
            .statusPill(title: "📂 正在自动选择上传文件...", subtitle: (expandedPath as NSString).lastPathComponent)
        )

        // 1. Open "Go to Folder" sheet inside macOS NSOpenPanel via Cmd+Shift+G
        _ = try KeyboardController.shared.pressShortcut("cmd+shift+g", virtualCursor: false)
        Thread.sleep(forTimeInterval: 0.38)

        // 2. Paste the absolute file path via NSPasteboard (preserving previous clipboard text), then submit
        let pasteboard = NSPasteboard.general
        let previousString = pasteboard.string(forType: .string)
        pasteboard.clearContents()
        if pasteboard.setString(expandedPath, forType: .string) {
            Thread.sleep(forTimeInterval: 0.03)
            _ = try KeyboardController.shared.pressShortcut("cmd+v", virtualCursor: false)
            Thread.sleep(forTimeInterval: 0.15)
            pasteboard.clearContents()
            if let old = previousString {
                pasteboard.setString(old, forType: .string)
            }
        } else {
            _ = try KeyboardController.shared.typeText(expandedPath, clearFirst: true, submit: false, virtualCursor: false)
            Thread.sleep(forTimeInterval: 0.15)
        }

        _ = try KeyboardController.shared.pressShortcut("enter", virtualCursor: false)
        Thread.sleep(forTimeInterval: 0.42)

        // 3. Press Return again to confirm the Open dialog
        _ = try KeyboardController.shared.pressShortcut("enter", virtualCursor: false)
        Thread.sleep(forTimeInterval: 0.20)

        if let userApp = userFrontmostApp,
           userApp.processIdentifier != runningApp?.processIdentifier {
            userApp.activate()
        }

        let ms = Int(Date().timeIntervalSince(startTime) * 1000)
        return ActionOutcome(
            action: "upload_file",
            targetDescription: expandedPath,
            details: "Selected and submitted via macOS NSOpenPanel Cmd+Shift+G",
            elapsedMs: ms
        )
    }

    private func currentWindowsByPID() -> [Int32: [WindowInfo]] {
        var result: [Int32: [WindowInfo]] = [:]
        let onScreenList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        let allList = (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? onScreenList

        var onScreenIDs = Set<Int>()
        for dict in onScreenList {
            if let winId = dict[kCGWindowNumber as String] as? Int {
                onScreenIDs.insert(winId)
            }
        }

        var seenIDs = Set<Int>()
        // 1. Add all windows on the current Space first, then windows on other Spaces (so cross-Space apps are never mistaken for closed)
        for dict in (onScreenList + allList) {
            guard let pid = dict[kCGWindowOwnerPID as String] as? Int32,
                  let layer = dict[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let winId = dict[kCGWindowNumber as String] as? Int,
                  !seenIDs.contains(winId),
                  let boundsDict = dict[kCGWindowBounds as String] as? [String: CGFloat] else {
                continue
            }
            let alpha = (dict[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.01 else { continue }
            let x = Double(boundsDict["X"] ?? 0)
            let y = Double(boundsDict["Y"] ?? 0)
            let w = Double(boundsDict["Width"] ?? 0)
            let h = Double(boundsDict["Height"] ?? 0)
            let isOnCurrentSpace = onScreenIDs.contains(winId)
            // For off-Space windows (.optionAll), require standard main-window dimensions (>= 200x160) to ignore tiny helper surfaces
            if isOnCurrentSpace {
                guard w >= 40 && h >= 40 else { continue }
            } else {
                guard w >= 200 && h >= 160 else { continue }
            }
            seenIDs.insert(winId)

            let title = dict[kCGWindowName as String] as? String ?? ""
            let owner = dict[kCGWindowOwnerName as String] as? String ?? ""

            let info = WindowInfo(
                windowId: winId,
                title: title,
                appName: owner,
                pid: pid,
                frame: ScreenRect(x: x, y: y, width: w, height: h),
                isOnScreen: isOnCurrentSpace,
                layer: layer
            )
            result[pid, default: []].append(info)
        }
        for (pid, wins) in result {
            result[pid] = wins.sorted { a, b in
                if a.isOnScreen != b.isOnScreen { return a.isOnScreen }
                let aHasTitle = !a.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let bHasTitle = !b.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if aHasTitle != bHasTitle { return aHasTitle }
                return (a.frame.width * a.frame.height) > (b.frame.width * b.frame.height)
            }
        }
        return result
    }
}

extension CGSize {
    init(x: Double, y: Double) {
        self.init(width: x, height: y)
    }
}
