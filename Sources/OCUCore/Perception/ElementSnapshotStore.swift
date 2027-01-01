import Foundation

public enum PostActionVerificationPolicy: String, Codable, Sendable {
    case frameFirst
    case incremental
    case full
}
import AppKit
import CoreGraphics
import ApplicationServices

public struct LiveWindowState: Sendable, Equatable {
    public var exists: Bool
    public var pid: Int32?
    public var appName: String?
    public var windowID: UInt32?
    public var windowTitle: String?
    public var sheetCount: Int

    public init(
        exists: Bool,
        pid: Int32? = nil,
        appName: String? = nil,
        windowID: UInt32? = nil,
        windowTitle: String? = nil,
        sheetCount: Int = 0
    ) {
        self.exists = exists
        self.pid = pid
        self.appName = appName
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.sheetCount = sheetCount
    }
}

private struct PersistedSnapshotHistory: Codable {
    var nextSequence: Int
    var snapshots: [SnapshotResult]
}

public final class ElementSnapshotStore: @unchecked Sendable {
    public static let shared = ElementSnapshotStore()
    public static let maxHistoryCount = 40

    private let lock = NSLock()
    private let customStorageDirectory: URL?
    private var latestSnapshot: SnapshotResult?
    private var latestSnapshotBySession: [String: SnapshotResult] = [:]
    private var snapshotsByPid: [Int32: SnapshotResult] = [:]
    private var snapshotHistory: [SnapshotResult] = []
    private var nextSnapshotSeq: Int = 1
    private var lastImageHash: UInt64 = 0
    private var lastImageSnapshotId: String? = nil
    private var lastImagePid: Int32 = 0
    private var lastImageStateBySession: [String: (hash: UInt64, snapshotId: String, pid: Int32)] = [:]
    private var lastMetrics: PerceptionMetrics? = nil

    /// Optional injectable window-state inspector for unit tests verifying `stale_snapshot` on closed/switched windows.
    public var liveWindowInspector: ((Int32, UInt32?) -> LiveWindowState?)? = nil

    /// Default snapshot age limit before bare/versioned refs are rejected as `stale_snapshot` (env: `CUX_SNAPSHOT_TTL_SECONDS`).
    public static var defaultTTLSeconds: TimeInterval {
        if let raw = ProcessInfo.processInfo.environment["CUX_SNAPSHOT_TTL_SECONDS"],
           let secs = TimeInterval(raw), secs > 0 {
            return secs
        }
        return 300.0
    }

    public var cacheDirectory: URL {
        let dir: URL
        if let customDir = customStorageDirectory {
            dir = customDir
        } else if let custom = ProcessInfo.processInfo.environment["CUX_HOME_DIR"], !custom.isEmpty {
            dir = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".computerusex", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public var snapshotFileURL: URL {
        cacheDirectory.appendingPathComponent("last_snapshot.json")
    }

    public var historyFileURL: URL {
        cacheDirectory.appendingPathComponent("snapshot_history.json")
    }

    public init(storageDirectory: URL? = nil) {
        self.customStorageDirectory = storageDirectory
        loadFromDiskIfNeeded()
    }

    public func allocateNextSnapshotVersion() -> (id: String, version: Int) {
        lock.lock()
        defer { lock.unlock() }
        let seq = max(1, nextSnapshotSeq)
        nextSnapshotSeq = seq + 1
        return ("s\(seq)", seq)
    }

    public func resetForTesting() {
        lock.lock()
        latestSnapshot = nil
        latestSnapshotBySession.removeAll()
        snapshotsByPid.removeAll()
        snapshotHistory.removeAll()
        nextSnapshotSeq = 1
        lastImageHash = 0
        lastImageSnapshotId = nil
        lastImagePid = 0
        lastImageStateBySession.removeAll()
        lastMetrics = nil
        liveWindowInspector = nil
        lock.unlock()
        try? FileManager.default.removeItem(at: snapshotFileURL)
        try? FileManager.default.removeItem(at: historyFileURL)
    }

    public func captureSnapshot(
        appName: String? = nil,
        preferredWindowID: UInt32? = nil,
        windowTitleFilter: String? = nil,
        focusFirst: Bool = false,
        windowOnly: Bool = true,
        enableOCR: Bool = true,
        enableSoM: Bool = false,
        dedupImage: Bool = true,
        outputPath: String? = nil,
        includeBase64: Bool = false
    ) throws -> SnapshotResult {
        try AuditAndSecurityGuard.shared.verifyAppAllowed(appName: appName)
        let perceptionStart = Date()
        let userFrontApp = NSWorkspace.shared.frontmostApplication
        let preserveFocus = !focusFirst || MouseController.shared.useVirtualCursorByDefault

        if focusFirst, let targetApp = appName, !targetApp.isEmpty {
            _ = try? AppWorkspaceController.shared.focusOrLaunchApp(
                identifierOrName: targetApp,
                launchIfNeeded: true
            )
        }

        KillSwitchMonitor.shared.emitHUDEvent(
            .statusPill(title: "🔍 正在扫描界面元素 (Snapshot)...", subtitle: appName ?? "当前窗口")
        )

        // 1. Scan Accessibility Tree. If the target app is not running yet, or is minimized in the Dock (`Cmd+M`)
        //    or closed (`Cmd+W`), automatically launch/unminimize it in the background and tuck its window
        //    directly underneath the user's active foreground window (e.g. `Antigravity` / `飞书`).
        var axScan = AXScanner.shared.scanApplication(
            appNameFilter: appName,
            preferredWindowID: preferredWindowID,
            windowTitleFilter: windowTitleFilter
        )
        if let targetApp = appName, !targetApp.isEmpty {
            if axScan.pid == 0 {
                // Target app is not running yet -> launch in background (`open -g`) and tuck under frontmost window
                if (try? AppWorkspaceController.shared.focusOrLaunchApp(
                    identifierOrName: targetApp,
                    launchIfNeeded: true
                )) != nil {
                    axScan = AXScanner.shared.scanApplication(
                        appNameFilter: appName,
                        preferredWindowID: preferredWindowID,
                        windowTitleFilter: windowTitleFilter
                    )
                }
            } else if axScan.windowFrame == nil || VirtualDisplayManager.shared.isAppMinimizedOrHidden(pid: axScan.pid) {
                // Target app is running in Dock (0 windows or minimized via Cmd+M / hidden via Cmd+H) ->
                // unminimize/reopen and tuck underneath the user's active foreground window (e.g. Antigravity / 飞书)!
                if AppWorkspaceController.shared.reopenAppWindowIfNeeded(
                    pid: axScan.pid,
                    appName: axScan.appName.isEmpty ? targetApp : axScan.appName,
                    preserveUserFocus: preserveFocus,
                    preservingFrontmostApp: userFrontApp
                ) {
                    axScan = AXScanner.shared.scanApplication(
                        appNameFilter: appName,
                        preferredWindowID: preferredWindowID,
                        windowTitleFilter: windowTitleFilter
                    )
                }
            }
            if preserveFocus,
               let front = userFrontApp,
               axScan.pid > 0,
               front.processIdentifier != axScan.pid,
               NSWorkspace.shared.frontmostApplication?.processIdentifier != front.processIdentifier {
                front.activate()
            }
        } else if focusFirst && !MouseController.shared.useVirtualCursorByDefault && axScan.pid > 0 {
            if VirtualDisplayManager.shared.ensureWindowUnminimizedInBackground(
                pid: axScan.pid,
                preservingFrontmostApp: userFrontApp
            ) {
                axScan = AXScanner.shared.scanApplication(
                    appNameFilter: appName,
                    preferredWindowID: preferredWindowID,
                    windowTitleFilter: windowTitleFilter
                )
            }
        }
        try AuditAndSecurityGuard.shared.verifyAppAllowed(appName: axScan.appName)
        var axElements = axScan.elements
        if windowOnly, let winRect = axScan.windowFrame {
            // Allow 240pt tolerance around `winRect` because Electron/Chromium apps (like Feishu) can report a clipped
            // `CGWindowList` bounds when the window is partially moved near a screen edge, while its AX elements remain at their full window coordinates!
            let paddedWinRect = ScreenRect(
                x: winRect.x - 450.0,
                y: winRect.y - 120.0,
                width: winRect.width + 900.0,
                height: winRect.height + 240.0
            )
            let inWinAX = axElements.filter { $0.frame.intersectionArea(with: paddedWinRect) > 0 }
            if !inWinAX.isEmpty {
                axElements = inWinAX
            }
        }
        // Keep exact 1:1 pairing between each AX UIElementRef and its live AXUIElement before any re-indexing
        let pairedRawAX: [AXUIElement?] = axElements.map { axScan.rawAXMap[$0.ref] }
        var reindexedAX: [UIElementRef] = []
        var updatedAXMap: [String: AXUIElement] = [:]
        for (idx, var el) in axElements.enumerated() {
            let newRef = "@e\(idx + 1)"
            el.ref = newRef
            reindexedAX.append(el)
            if let raw = pairedRawAX[idx] {
                updatedAXMap[newRef] = raw
            }
        }
        axElements = reindexedAX
        AXScanner.shared.updateLiveElementMap(updatedAXMap, pid: axScan.pid)
        var ocrElements: [UIElementRef] = []
        var capturedImage: CGImage? = nil
        var displayBounds = axScan.windowFrame ?? PermissionManager.shared.displayContaining(
            point: PermissionManager.shared.mainScreenBounds().center
        ).bounds
        var scaleFactor = PermissionManager.shared.mainScreenScaleFactor()

        if let wid = axScan.windowID, wid > 0, axScan.pid > 0 {
            MouseController.shared.saveTargetContext(
                pid: axScan.pid,
                windowID: wid,
                bounds: displayBounds,
                appName: axScan.appName
            )
            KillSwitchMonitor.shared.emitHUDEvent(
                .pipTargetWindow(
                    pid: axScan.pid,
                    windowID: wid,
                    appName: axScan.appName,
                    windowTitle: axScan.windowTitle,
                    windowBounds: displayBounds
                )
            )
        }

        // 2. Capture the target window (or display if !windowOnly) if OCR, SoM, or outputPath is requested
        let axDoneDate = Date()
        let axScanMs = Int(axDoneDate.timeIntervalSince(perceptionStart) * 1000)
        var captureMs = 0
        var ocrMs = 0
        var somMs = 0

        // AX-rich native applications expose enough semantic information to
        // avoid the expensive Vision path unless explicitly requested.
        let isLikelyCanvas = axElements.contains { $0.role.lowercased().contains("web") || $0.role.lowercased().contains("canvas") }
        let autoOCR = enableOCR && (axElements.count < 12 || isLikelyCanvas)
        let needsScreenImage = autoOCR || enableSoM || (outputPath != nil) || includeBase64 || (axElements.count < 12)
        if needsScreenImage {
            let capStart = Date()
            if let capture = try? ScreenCaptureService.shared.captureDisplayImage(
                for: axScan.windowFrame,
                pid: axScan.pid,
                preferredWindowID: axScan.windowID,
                windowOnly: windowOnly
            ) {
                capturedImage = capture.image
                displayBounds = capture.logicalBounds
                scaleFactor = capture.scaleFactor
            }
            captureMs = Int(Date().timeIntervalSince(capStart) * 1000)
        }

        // 3. Run Apple Vision OCR supplemental detection if requested or AX elements are sparse
        if (autoOCR || axElements.count < 12), let img = capturedImage {
            let ocrStart = Date()
            var candidates = VisionOCRScanner.shared.recognizeTextElements(
                in: img,
                screenBounds: displayBounds,
                appName: axScan.appName,
                pid: axScan.pid,
                windowTitle: axScan.windowTitle
            )
            // Strictly filter out background desktop noise when windowOnly is active and windowFrame is valid
            if windowOnly, let winRect = axScan.windowFrame {
                let inWindow = candidates.filter { $0.frame.intersectionArea(with: winRect) > 0 }
                if !inWindow.isEmpty {
                    candidates = inWindow
                }
            }

            let merged = VisionOCRScanner.mergeElements(axElements: axElements, ocrCandidates: candidates)
            ocrElements = merged.filter { $0.source == .ocr }
            axElements = merged.filter { $0.source == .ax }
            ocrMs = Int(Date().timeIntervalSince(ocrStart) * 1000)
        }

        let allElements = axElements + ocrElements

        // 4. Generate Set-of-Marks (SoM) annotated screenshot if requested + Perceptual Image Deduplication (dHash)
        var rawPath: String? = nil
        var annotatedPath: String? = nil
        var base64String: String? = nil
        var computedHashHex: String? = nil
        var isDeduplicated: Bool = false
        var unchangedSinceId: String? = nil
        let allocated = allocateNextSnapshotVersion()
        let newSnapshotId = allocated.id
        let newSnapshotVersion = allocated.version

        if let img = capturedImage {
            let dHash = ImagePerceptualHasher.computeDHash(img)
            computedHashHex = ImagePerceptualHasher.formatHex(dHash)

            let effectiveSession = ExecutionSessionContext.currentSessionKey
            lock.lock()
            let prevState: (hash: UInt64, snapshotId: String?, pid: Int32) = effectiveSession
                .flatMap { lastImageStateBySession[$0] }
                .map { (hash: $0.hash, snapshotId: $0.snapshotId, pid: $0.pid) }
                ?? (hash: lastImageHash, snapshotId: lastImageSnapshotId, pid: lastImagePid)
            if dedupImage && prevState.pid == axScan.pid && prevState.snapshotId != nil && ImagePerceptualHasher.areVisuallyEquivalent(dHash, prevState.hash) {
                isDeduplicated = true
                unchangedSinceId = prevState.snapshotId
            } else {
                lastImageHash = dHash
                lastImageSnapshotId = newSnapshotId
                lastImagePid = axScan.pid
                if let sk = effectiveSession, !sk.isEmpty {
                    lastImageStateBySession[sk] = (dHash, newSnapshotId, axScan.pid)
                }
            }
            lock.unlock()

            if enableSoM {
                let somStart = Date()
                if let annotated = SoMAnnotator.shared.annotateImage(
                    img,
                    elements: allElements,
                    scaleFactor: scaleFactor,
                    displayBounds: displayBounds
                ) {
                    let targetOut = outputPath ?? cacheDirectory.appendingPathComponent("latest_som.png").path
                    try? ScreenCaptureService.shared.savePNG(annotated, to: targetOut)
                    annotatedPath = targetOut
                    if includeBase64 && !isDeduplicated,
                       let pngData = ScreenCaptureService.shared.encodePNGData(annotated) {
                        base64String = pngData.base64EncodedString()
                    }
                }
                somMs = Int(Date().timeIntervalSince(somStart) * 1000)
            } else if let customOut = outputPath {
                try? ScreenCaptureService.shared.savePNG(img, to: customOut)
                rawPath = customOut
                if includeBase64 && !isDeduplicated,
                   let pngData = ScreenCaptureService.shared.encodePNGData(img) {
                    base64String = pngData.base64EncodedString()
                }
            } else if includeBase64 && !isDeduplicated,
                      let pngData = ScreenCaptureService.shared.encodePNGData(img) {
                base64String = pngData.base64EncodedString()
            }
        }

        let snapshot = SnapshotResult(
            snapshotId: newSnapshotId,
            snapshotVersion: newSnapshotVersion,
            activeApp: axScan.appName,
            activePid: axScan.pid,
            windowID: axScan.windowID,
            windowTitle: axScan.windowTitle,
            screenBounds: displayBounds,
            scaleFactor: scaleFactor,
            axCount: axElements.count,
            ocrCount: ocrElements.count,
            elements: allElements,
            screenshotPath: rawPath,
            annotatedScreenshotPath: annotatedPath,
            imageBase64: base64String,
            imageHash: computedHashHex,
            imageDeduplicated: isDeduplicated ? true : nil,
            unchangedSinceSnapshotId: unchangedSinceId
        )

        saveSnapshot(snapshot)
        let metrics = PerceptionMetrics(
            snapshotId: newSnapshotId,
            axScanMs: axScanMs,
            captureMs: captureMs,
            ocrMs: ocrMs,
            somMs: somMs,
            totalMs: Int(Date().timeIntervalSince(perceptionStart) * 1000),
            axCount: axElements.count,
            ocrCount: ocrElements.count,
            domCount: nil,
            imageDeduplicated: isDeduplicated
        )
        lock.lock()
        lastMetrics = metrics
        lock.unlock()
        if let wid = axScan.windowID, wid > 0, axScan.pid > 0 {
            KillSwitchMonitor.shared.emitHUDEvent(
                .pipTargetWindow(
                    pid: axScan.pid,
                    windowID: wid,
                    appName: axScan.appName,
                    windowTitle: axScan.windowTitle,
                    windowBounds: displayBounds
                )
            )
        }
        KillSwitchMonitor.shared.emitHUDEvent(
            .statusPill(
                title: "✅ 快照完成 (\(allElements.count) 个元素)",
                subtitle: "AX: \(axElements.count) | OCR: \(ocrElements.count)"
            )
        )
        return snapshot
    }

    public func saveSnapshot(_ snapshot: SnapshotResult, sessionKey: String? = nil) {
        var diskCopy = snapshot
        diskCopy.imageBase64 = nil
        let effectiveSession = sessionKey ?? ExecutionSessionContext.currentSessionKey

        lock.lock()
        latestSnapshot = snapshot
        if let sk = effectiveSession, !sk.isEmpty {
            latestSnapshotBySession[sk] = snapshot
        }
        if snapshot.activePid > 0 {
            snapshotsByPid[snapshot.activePid] = snapshot
        }
        if let v = snapshot.snapshotVersion, v >= nextSnapshotSeq {
            nextSnapshotSeq = v + 1
        } else if snapshot.snapshotId.hasPrefix("s"),
                  let parsed = Int(snapshot.snapshotId.dropFirst()),
                  parsed >= nextSnapshotSeq {
            nextSnapshotSeq = parsed + 1
        }
        if let existingIdx = snapshotHistory.firstIndex(where: { $0.snapshotId == snapshot.snapshotId }) {
            snapshotHistory[existingIdx] = diskCopy
        } else {
            snapshotHistory.append(diskCopy)
            if snapshotHistory.count > Self.maxHistoryCount {
                snapshotHistory.removeFirst(snapshotHistory.count - Self.maxHistoryCount)
            }
        }
        let persistedHistory = PersistedSnapshotHistory(
            nextSequence: nextSnapshotSeq,
            snapshots: snapshotHistory
        )
        lock.unlock()

        if let data = try? JSONEncoder().encode(diskCopy) {
            try? data.write(to: snapshotFileURL, options: .atomic)
        }
        if let hData = try? JSONEncoder().encode(persistedHistory) {
            try? hData.write(to: historyFileURL, options: .atomic)
        }
    }

    public func snapshot(byId id: String) -> SnapshotResult? {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lock.lock()
        if snapshotHistory.isEmpty && latestSnapshot == nil {
            lock.unlock()
            loadFromDiskIfNeeded()
            lock.lock()
        }
        defer { lock.unlock() }
        if let found = snapshotHistory.last(where: { $0.snapshotId.lowercased() == trimmed.lowercased() }) {
            return found
        }
        if let latest = latestSnapshot, latest.snapshotId.lowercased() == trimmed.lowercased() {
            return latest
        }
        return nil
    }

    public func snapshot(forPid pid: Int32) -> SnapshotResult? {
        guard pid > 0 else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return snapshotsByPid[pid]
    }

    public func previousSnapshot(before current: SnapshotResult, matchingSince since: String) throws -> SnapshotResult? {
        let trimmed = since.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased() == "latest" {
            lock.lock()
            let history = snapshotHistory
            lock.unlock()
            let candidates = history.filter { $0.snapshotId != current.snapshotId }
            if let sameWin = candidates.last(where: {
                $0.activeApp.lowercased() == current.activeApp.lowercased() &&
                ($0.windowID == current.windowID || $0.windowID == nil || current.windowID == nil)
            }) {
                return sameWin
            }
            if let sameApp = candidates.last(where: {
                $0.activeApp.lowercased() == current.activeApp.lowercased()
            }) {
                return sameApp
            }
            return candidates.last
        }
        guard let found = snapshot(byId: trimmed) else {
            let refusal = RefusalDetails(
                refusalCode: .staleSnapshot,
                reason: "Requested diff baseline snapshot '\(trimmed)' was not found in history.",
                suggestion: "Run cux_snapshot without 'since' to establish a fresh baseline, or pass since: \"latest\".",
                requiresFocus: false,
                snapshotId: current.snapshotId,
                expectedSnapshotId: trimmed
            )
            throw OCUError.refused(refusal, code: .staleSnapshot)
        }
        return found
    }

    /// Computes a compact incremental diff between `base` and `current` snapshots using stable semantic matching.
    public static func computeIncrementalDiff(from base: SnapshotResult, to current: SnapshotResult) -> SnapshotDiffResult {
        func makeKeyCounts(_ elements: [UIElementRef]) -> [(key: String, el: UIElementRef)] {
            var seen: [String: Int] = [:]
            return elements.map { el in
                if el.source == .dom, let domRef = el.domRef, !domRef.isEmpty {
                    return ("dom:\(domRef)", el)
                }
                let semantic = "\(el.source.rawValue)|\(el.role.lowercased())|\(el.label.trimmingCharacters(in: .whitespacesAndNewlines))"
                let occ = seen[semantic, default: 0]
                seen[semantic] = occ + 1
                return ("\(semantic)#\(occ)", el)
            }
        }

        let baseKeyed = makeKeyCounts(base.elements)
        let currKeyed = makeKeyCounts(current.elements)
        let baseMap = Dictionary(uniqueKeysWithValues: baseKeyed)
        let currMap = Dictionary(uniqueKeysWithValues: currKeyed)

        var added: [SnapshotElementChange] = []
        var removed: [SnapshotElementChange] = []
        var changed: [SnapshotElementChange] = []
        var unchangedCount = 0

        for (key, currEl) in currKeyed {
            guard let prevEl = baseMap[key] else {
                added.append(SnapshotElementChange(
                    ref: currEl.ref,
                    source: currEl.source.rawValue,
                    role: currEl.role,
                    label: currEl.label,
                    value: currEl.value,
                    centerX: Int(currEl.centerPoint.x.rounded()),
                    centerY: Int(currEl.centerPoint.y.rounded())
                ))
                continue
            }
            var deltas: [String] = []
            if (prevEl.value ?? "") != (currEl.value ?? "") { deltas.append("value") }
            if prevEl.focused != currEl.focused { deltas.append("focused") }
            if prevEl.enabled != currEl.enabled { deltas.append("enabled") }
            if prevEl.label != currEl.label { deltas.append("label") }
            let dx = abs(prevEl.centerPoint.x - currEl.centerPoint.x)
            let dy = abs(prevEl.centerPoint.y - currEl.centerPoint.y)
            if dx > 4.0 || dy > 4.0 { deltas.append("frame") }

            if deltas.isEmpty {
                unchangedCount += 1
            } else {
                changed.append(SnapshotElementChange(
                    ref: currEl.ref,
                    previousRef: prevEl.ref,
                    source: currEl.source.rawValue,
                    role: currEl.role,
                    label: currEl.label,
                    previousLabel: prevEl.label != currEl.label ? prevEl.label : nil,
                    value: currEl.value,
                    previousValue: prevEl.value != currEl.value ? prevEl.value : nil,
                    centerX: Int(currEl.centerPoint.x.rounded()),
                    centerY: Int(currEl.centerPoint.y.rounded()),
                    changedFields: deltas
                ))
            }
        }

        for (key, prevEl) in baseKeyed where currMap[key] == nil {
            removed.append(SnapshotElementChange(
                ref: prevEl.ref,
                source: prevEl.source.rawValue,
                role: prevEl.role,
                label: prevEl.label,
                value: prevEl.value,
                centerX: Int(prevEl.centerPoint.x.rounded()),
                centerY: Int(prevEl.centerPoint.y.rounded())
            ))
        }

        let modalRoles: Set<String> = ["sheet", "dialog", "alert", "systemdialog"]
        let modalHits = added.filter { ch in
            let r = ch.role.lowercased()
            let l = ch.label.lowercased()
            return modalRoles.contains(r) || r.contains("sheet") || r.contains("alert") ||
                   l.contains("确定") && l.contains("取消")
        }
        let modalDetected = !modalHits.isEmpty
        let modalSummary = modalHits.first.map { "\($0.role): \($0.label)" }

        let titleChanged = (base.windowTitle ?? "") != (current.windowTitle ?? "")
        return SnapshotDiffResult(
            baseSnapshotId: base.snapshotId,
            currentSnapshotId: current.snapshotId,
            appName: current.activeApp,
            windowID: current.windowID,
            windowTitleBefore: base.windowTitle,
            windowTitleAfter: current.windowTitle,
            windowTitleChanged: titleChanged,
            pageURLBefore: base.pageURL,
            pageURLAfter: current.pageURL,
            added: added,
            removed: removed,
            changed: changed,
            unchangedCount: unchangedCount,
            modalOrAlertDetected: modalDetected,
            modalSummary: modalSummary
        )
    }

    public func latestPerceptionMetrics() -> PerceptionMetrics? {
        lock.lock()
        defer { lock.unlock() }
        return lastMetrics
    }

    public func currentSnapshot(forSession sessionKey: String? = nil) -> SnapshotResult? {
        let effectiveSession = sessionKey ?? ExecutionSessionContext.currentSessionKey
        lock.lock()
        if let sk = effectiveSession, !sk.isEmpty, let sessionSnap = latestSnapshotBySession[sk] {
            lock.unlock()
            return sessionSnap
        }
        if let snap = latestSnapshot {
            lock.unlock()
            return snap
        }
        lock.unlock()
        loadFromDiskIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        if let sk = effectiveSession, !sk.isEmpty, let sessionSnap = latestSnapshotBySession[sk] {
            return sessionSnap
        }
        return latestSnapshot
    }

    /// Parses versioned refs (`s12:@e3`, `ab12cd34:@e3`), bare refs (`@e3`), or label queries.
    public static func parseElementReference(_ raw: String, explicitSnapshotId: String? = nil) throws -> ParsedElementRef {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicit = explicitSnapshotId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanExplicit = (explicit?.isEmpty == false) ? explicit : nil

        if let colonRange = trimmed.range(of: ":@") {
            let snapPart = String(trimmed[..<colonRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let refPart = String(trimmed[trimmed.index(after: colonRange.lowerBound)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !snapPart.isEmpty && refPart.lowercased().hasPrefix("@e") {
                if let exp = cleanExplicit, exp.lowercased() != snapPart.lowercased() {
                    let refusal = RefusalDetails(
                        refusalCode: .staleSnapshot,
                        reason: "Conflicting snapshot IDs: target '\(trimmed)' specifies '\(snapPart)' while snapshot_id parameter specifies '\(exp)'.",
                        suggestion: "Use a single consistent snapshot version ID from the latest cux_snapshot.",
                        requiresFocus: false,
                        snapshotId: snapPart,
                        expectedSnapshotId: exp
                    )
                    throw OCUError.refused(refusal, code: .staleSnapshot)
                }
                return ParsedElementRef(snapshotId: snapPart, ref: refPart.lowercased(), isElementRef: true, raw: trimmed)
            }
        }

        let lower = trimmed.lowercased()
        let isBareRef = lower.range(of: #"^@e\d+$"#, options: .regularExpression) != nil
        return ParsedElementRef(
            snapshotId: cleanExplicit,
            ref: isBareRef ? lower : trimmed,
            isElementRef: isBareRef,
            raw: trimmed
        )
    }

    private func isSnapshotSuperseded(_ snap: SnapshotResult) -> SnapshotResult? {
        lock.lock()
        let history = snapshotHistory
        lock.unlock()
        guard let idx = history.lastIndex(where: { $0.snapshotId == snap.snapshotId }) else {
            return nil
        }
        let newer = history.suffix(from: idx + 1)
        if let wid = snap.windowID, wid > 0 {
            if let hit = newer.last(where: { $0.windowID == wid }) {
                return hit
            }
        }
        if snap.activePid > 0 {
            if let hit = newer.last(where: { $0.activePid == snap.activePid && ($0.windowID == snap.windowID || $0.windowID == nil || snap.windowID == nil) }) {
                return hit
            }
        }
        if let hit = newer.last(where: { $0.activeApp.lowercased() == snap.activeApp.lowercased() && ($0.windowID == snap.windowID || $0.windowID == nil || snap.windowID == nil) }) {
            return hit
        }
        return nil
    }

    private func parseTimestamp(_ raw: String) -> Date? {
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = isoFrac.date(from: raw) { return d }
        let iso = ISO8601DateFormatter()
        return iso.date(from: raw)
    }

    private func validateSnapshotFreshnessAndScope(
        _ snap: SnapshotResult,
        requestedSnapshotId: String?,
        expectedApp: String?,
        expectedWindowID: UInt32?,
        maxAgeSeconds: TimeInterval?,
        now: Date
    ) throws {
        if let expApp = expectedApp, !expApp.isEmpty,
           !snap.activeApp.lowercased().contains(expApp.lowercased()) &&
           !expApp.lowercased().contains(snap.activeApp.lowercased()) {
            let refusal = RefusalDetails(
                refusalCode: .staleSnapshot,
                reason: "Snapshot '\(snap.snapshotId)' belongs to '\(snap.activeApp)', not requested app '\(expApp)'.",
                suggestion: "Take a fresh cux_snapshot for '\(expApp)' before acting.",
                requiresFocus: false,
                targetApp: snap.activeApp,
                targetWindowID: snap.windowID,
                snapshotId: snap.snapshotId,
                expectedSnapshotId: requestedSnapshotId
            )
            throw OCUError.refused(refusal, code: .staleSnapshot)
        }
        if let expWid = expectedWindowID, expWid > 0, let snapWid = snap.windowID, snapWid > 0, snapWid != expWid {
            let refusal = RefusalDetails(
                refusalCode: .staleSnapshot,
                reason: "Snapshot '\(snap.snapshotId)' is bound to window #\(snapWid), not requested window #\(expWid).",
                suggestion: "Take a fresh cux_snapshot scoped to window #\(expWid).",
                requiresFocus: false,
                targetApp: snap.activeApp,
                targetWindowID: snapWid,
                snapshotId: snap.snapshotId,
                expectedSnapshotId: requestedSnapshotId
            )
            throw OCUError.refused(refusal, code: .staleSnapshot)
        }
        if let requested = requestedSnapshotId, let superseding = isSnapshotSuperseded(snap) {
            let refusal = RefusalDetails(
                refusalCode: .staleSnapshot,
                reason: "Snapshot '\(requested)' has been superseded by newer snapshot '\(superseding.snapshotId)' for '\(snap.activeApp)'.",
                suggestion: "Use element refs from '\(superseding.snapshotId)' (e.g. \(superseding.snapshotId):@e1) or run a fresh cux_snapshot.",
                requiresFocus: false,
                targetApp: snap.activeApp,
                targetWindowID: snap.windowID,
                snapshotId: superseding.snapshotId,
                expectedSnapshotId: requested
            )
            throw OCUError.refused(refusal, code: .staleSnapshot)
        }
        let ttl = maxAgeSeconds ?? Self.defaultTTLSeconds
        if ttl > 0, let snapDate = parseTimestamp(snap.timestamp) {
            let age = now.timeIntervalSince(snapDate)
            if age > ttl {
                let refusal = RefusalDetails(
                    refusalCode: .staleSnapshot,
                    reason: "Snapshot '\(snap.snapshotId)' is \(Int(age))s old (exceeds TTL of \(Int(ttl))s).",
                    suggestion: "Capture a fresh cux_snapshot before retrying this action.",
                    requiresFocus: false,
                    targetApp: snap.activeApp,
                    targetWindowID: snap.windowID,
                    snapshotId: snap.snapshotId,
                    expectedSnapshotId: requestedSnapshotId
                )
                throw OCUError.refused(refusal, code: .staleSnapshot)
            }
        }
        if let inspector = liveWindowInspector, let live = inspector(snap.activePid, snap.windowID) {
            if !live.exists {
                let refusal = RefusalDetails(
                    refusalCode: .staleSnapshot,
                    reason: "Target window for snapshot '\(snap.snapshotId)' ('\(snap.activeApp)') is no longer open.",
                    suggestion: "Verify the app window is open and take a fresh cux_snapshot.",
                    requiresFocus: false,
                    targetApp: snap.activeApp,
                    targetWindowID: snap.windowID,
                    snapshotId: snap.snapshotId,
                    expectedSnapshotId: requestedSnapshotId
                )
                throw OCUError.refused(refusal, code: .staleSnapshot)
            }
            if let liveApp = live.appName, !liveApp.isEmpty,
               !liveApp.lowercased().contains(snap.activeApp.lowercased()) &&
               !snap.activeApp.lowercased().contains(liveApp.lowercased()) {
                let refusal = RefusalDetails(
                    refusalCode: .staleSnapshot,
                    reason: "Window ownership changed from '\(snap.activeApp)' to '\(liveApp)' since snapshot '\(snap.snapshotId)'.",
                    suggestion: "Take a fresh cux_snapshot before acting.",
                    requiresFocus: false,
                    targetApp: liveApp,
                    targetWindowID: live.windowID,
                    snapshotId: snap.snapshotId,
                    expectedSnapshotId: requestedSnapshotId
                )
                throw OCUError.refused(refusal, code: .staleSnapshot)
            }
            if let liveWid = live.windowID, let snapWid = snap.windowID, snapWid > 0, liveWid > 0, liveWid != snapWid {
                let refusal = RefusalDetails(
                    refusalCode: .staleSnapshot,
                    reason: "Window ID changed from #\(snapWid) to #\(liveWid) since snapshot '\(snap.snapshotId)'.",
                    suggestion: "Take a fresh cux_snapshot before acting.",
                    requiresFocus: false,
                    targetApp: snap.activeApp,
                    targetWindowID: liveWid,
                    snapshotId: snap.snapshotId,
                    expectedSnapshotId: requestedSnapshotId
                )
                throw OCUError.refused(refusal, code: .staleSnapshot)
            }
        }
    }

    /// Resolves and validates a versioned (`s1:@e2`), bare (`@e2`), or label target against snapshot history,
    /// TTL, and window ownership. Rejects stale/mismatched snapshots with `refusal_code: "stale_snapshot"`.
    public func resolveValidatedTarget(
        _ target: String,
        expectedSnapshotId: String? = nil,
        expectedApp: String? = nil,
        expectedWindowID: UInt32? = nil,
        maxAgeSeconds: TimeInterval? = nil,
        now: Date = Date(),
        sessionKey: String? = nil
    ) throws -> (element: UIElementRef, snapshot: SnapshotResult) {
        let effectiveSession = sessionKey ?? ExecutionSessionContext.currentSessionKey
        let parsed = try Self.parseElementReference(target, explicitSnapshotId: expectedSnapshotId)
        guard !parsed.raw.isEmpty else {
            throw OCUError(
                code: .invalidArguments,
                message: "Empty target reference.",
                recoveryHint: "Provide a valid element reference like '@e1', 's1:@e1', or coordinates."
            )
        }

        if let snapId = parsed.snapshotId {
            guard let targetSnap = snapshot(byId: snapId) else {
                let latestId = currentSnapshot(forSession: effectiveSession)?.snapshotId
                let refusal = RefusalDetails(
                    refusalCode: .staleSnapshot,
                    reason: "Snapshot '\(snapId)' does not exist or has been evicted from history.",
                    suggestion: latestId.map { "Use a ref from latest snapshot '\($0)' or capture a fresh cux_snapshot." } ?? "Capture a fresh cux_snapshot first.",
                    requiresFocus: false,
                    snapshotId: latestId,
                    expectedSnapshotId: snapId
                )
                throw OCUError.refused(refusal, code: .staleSnapshot)
            }
            try validateSnapshotFreshnessAndScope(
                targetSnap,
                requestedSnapshotId: snapId,
                expectedApp: expectedApp,
                expectedWindowID: expectedWindowID,
                maxAgeSeconds: maxAgeSeconds,
                now: now
            )
            if parsed.isElementRef {
                if let exact = targetSnap.elements.first(where: { $0.ref.lowercased() == parsed.ref }) {
                    return (exact, targetSnap)
                }
            } else {
                let lowerQ = parsed.ref.lowercased()
                if let exact = targetSnap.elements.first(where: { $0.label.lowercased() == lowerQ }) {
                    return (exact, targetSnap)
                }
                if let partial = targetSnap.elements.first(where: { $0.label.lowercased().contains(lowerQ) }) {
                    return (partial, targetSnap)
                }
            }
            throw OCUError(
                code: .elementNotFound,
                message: "Element '\(parsed.ref)' not found in snapshot '\(targetSnap.snapshotId)' ('\(targetSnap.activeApp)').",
                recoveryHint: "Call cux_snapshot to inspect available refs for '\(targetSnap.activeApp)'."
            )
        }

        // Backward-compatible bare `@eN` resolution: binds to the current session's latest snapshot and verifies TTL + window scope.
        if parsed.isElementRef, let snapshot = currentSnapshot(forSession: effectiveSession) {
            try validateSnapshotFreshnessAndScope(
                snapshot,
                requestedSnapshotId: nil,
                expectedApp: expectedApp,
                expectedWindowID: expectedWindowID,
                maxAgeSeconds: maxAgeSeconds,
                now: now
            )
            if let exactRef = snapshot.elements.first(where: { $0.ref.lowercased() == parsed.ref }) {
                return (exactRef, snapshot)
            }
            throw OCUError(
                code: .elementNotFound,
                message: "Could not find element '\(parsed.ref)' in current snapshot '\(snapshot.snapshotId)' ('\(snapshot.activeApp)').",
                recoveryHint: "Call cux_snapshot to inspect available @e1..@eN references."
            )
        }

        // Non-`@eN` label lookup or no existing snapshot: preserve existing search + fresh capture fallback.
        if let snapshot = currentSnapshot(forSession: effectiveSession) {
            let lowerQuery = parsed.raw.lowercased()
            if let exactLabel = snapshot.elements.first(where: { $0.label.lowercased() == lowerQuery }) {
                try validateSnapshotFreshnessAndScope(
                    snapshot,
                    requestedSnapshotId: nil,
                    expectedApp: expectedApp,
                    expectedWindowID: expectedWindowID,
                    maxAgeSeconds: maxAgeSeconds,
                    now: now
                )
                return (exactLabel, snapshot)
            }
            if let partialLabel = snapshot.elements.first(where: { $0.label.lowercased().contains(lowerQuery) }) {
                try validateSnapshotFreshnessAndScope(
                    snapshot,
                    requestedSnapshotId: nil,
                    expectedApp: expectedApp,
                    expectedWindowID: expectedWindowID,
                    maxAgeSeconds: maxAgeSeconds,
                    now: now
                )
                return (partialLabel, snapshot)
            }
        }

        let freshSnapshot = try captureSnapshot(appName: expectedApp, preferredWindowID: expectedWindowID, enableOCR: true, enableSoM: false)
        let normalizedRef = parsed.raw.hasPrefix("@") ? parsed.raw.lowercased() : "@\(parsed.raw.lowercased())"
        if let exactRef = freshSnapshot.elements.first(where: { $0.ref.lowercased() == normalizedRef }) {
            return (exactRef, freshSnapshot)
        }
        let lowerQuery = parsed.raw.lowercased()
        if let match = freshSnapshot.elements.first(where: { $0.label.lowercased().contains(lowerQuery) }) {
            return (match, freshSnapshot)
        }

        throw OCUError(
            code: .elementNotFound,
            message: "Could not find UI element matching '\(target)' in active window '\(freshSnapshot.activeApp)'.",
            recoveryHint: "Call cux_snapshot (with --ocr or --som) to inspect available @e1..@eN references."
        )
    }

    public func resolveTarget(_ target: String, expectedSnapshotId: String? = nil, sessionKey: String? = nil) throws -> UIElementRef {
        try resolveValidatedTarget(target, expectedSnapshotId: expectedSnapshotId, sessionKey: sessionKey).element
    }

    /// Instant targeted element lookup (`ocu query`) without full screenshot encoding overhead.
    /// Updates the live snapshot in memory so returned `@eXX` references can be clicked immediately.
    public func queryElements(
        appName: String? = nil,
        preferredWindowID: UInt32? = nil,
        windowTitleFilter: String? = nil,
        textQuery: String? = nil,
        roleFilter: String? = nil,
        enableOCR: Bool = false
    ) throws -> SnapshotResult {
        let effectiveApp = appName ?? currentSnapshot()?.activeApp
        let snap = try captureSnapshot(
            appName: effectiveApp,
            preferredWindowID: preferredWindowID,
            windowTitleFilter: windowTitleFilter,
            focusFirst: false,
            windowOnly: true,
            enableOCR: enableOCR,
            enableSoM: false,
            outputPath: nil,
            includeBase64: false
        )
        let filtered = snap.elements.filter { el in
            var matches = true
            if let q = textQuery, !q.isEmpty {
                let lq = q.lowercased()
                let labelHit = el.label.lowercased().contains(lq)
                let valHit = el.value?.lowercased().contains(lq) ?? false
                matches = matches && (labelHit || valHit)
            }
            if let r = roleFilter, !r.isEmpty {
                matches = matches && el.role.lowercased().contains(r.lowercased())
            }
            return matches
        }
        return SnapshotResult(
            snapshotId: snap.snapshotId,
            timestamp: snap.timestamp,
            activeApp: snap.activeApp,
            activePid: snap.activePid,
            windowID: snap.windowID,
            windowTitle: snap.windowTitle,
            screenBounds: snap.screenBounds,
            scaleFactor: snap.scaleFactor,
            axCount: filtered.filter { $0.source == .ax }.count,
            ocrCount: filtered.filter { $0.source == .ocr }.count,
            elements: filtered
        )
    }

    /// Computes a compact, bounded post-action AX diff so the LLM immediately sees what changed
    /// after a click/type/press/scroll without needing a separate full `snapshot` round-trip.
    public func computePostActionDiff(preferredPid: Int32? = nil) -> String? {
        computePostActionDiffWithDetail(preferredPid: preferredPid)?.summary
    }

    /// Prefer the live desktop stream for post-action verification. A stable
    /// frame returns immediately; only a detected visual transition falls back
    /// to the existing AX diff, preserving accuracy for real UI changes.
    public func computePostActionDiffFrameFirst(preferredPid: Int32? = nil, policy: PostActionVerificationPolicy = .frameFirst) -> (diff: PostActionDiffResult?, metrics: FrameVerificationMetrics)? {
        if policy == .full {
            return (computePostActionDiffWithDetail(preferredPid: preferredPid), FrameVerificationMetrics(mode: "full-ax", elapsedMs: 0, changed: true, animating: false))
        }
        let stream = DesktopFrameStream.shared
        guard let current = stream.buffer.latest,
              let previous = stream.buffer.frame(before: current.sequence) else {
            return nil
        }
        let transition = FrameDiffEngine.transition(from: previous, to: current)
        let metrics = FrameVerificationMetrics(
            mode: transition.changed ? (policy == .incremental ? "frame-diff+incremental-ax" : "frame-diff+ax-fallback") : "frame-diff",
            elapsedMs: Int(transition.elapsedMilliseconds.rounded()),
            changed: transition.changed,
            animating: transition.isAnimating
        )
        guard transition.changed else {
            let snap = currentSnapshot()
            return (PostActionDiffResult(summary: "frame-diff: unchanged",
                                          afterAppName: snap?.activeApp ?? "",
                                          afterWindowTitle: snap?.windowTitle,
                                          afterScreenSignature: nil,
                                          afterScreenSummary: nil,
                                          addedCount: 0, changedCount: 0,
                                          removedCount: 0, focusedDescription: nil,
                                          addedElementSamples: []), metrics)
        }
        return (computePostActionDiffWithDetail(preferredPid: preferredPid), metrics)
    }

    /// Computes both the compact post-action AX diff string and structured UI transition telemetry.
    public func computePostActionDiffWithDetail(preferredPid: Int32? = nil, sessionKey: String? = nil) -> PostActionDiffResult? {
        guard AuditAndSecurityGuard.shared.loadConfig().autoPostActionDiff else {
            return nil
        }
        let prevSnap = currentSnapshot(forSession: sessionKey)
        // DOM snapshots have no AX baseline to diff against; callers re-run `snapshot` to observe the page.
        if prevSnap?.domCount != nil { return nil }
        let targetAppName: String? = {
            if let pid = preferredPid, pid > 0,
               let running = AppWorkspaceController.shared.listRunningApps().first(where: { $0.pid == pid }) {
                return running.name
            }
            return prevSnap?.activeApp
        }()
        let axScan = AXScanner.shared.scanApplication(
            appNameFilter: targetAppName,
            preferredWindowID: prevSnap?.windowID,
            maxDepth: 28,
            maxElements: 200,
            updateLiveMap: false
        )
        guard axScan.pid > 0 else { return nil }

        var parts: [String] = []
        var focusedDesc: String? = nil
        if let foc = axScan.elements.first(where: { $0.focused }) {
            let valDesc = (foc.value != nil && !foc.value!.isEmpty) ? "='\(foc.value!.prefix(30))'" : ""
            let desc = "focus:\(foc.ref)[\(foc.role):\(foc.label.prefix(24))\(valDesc)]"
            parts.append(desc)
            focusedDesc = desc
        }

        var changedCount = 0
        var addedCount = 0
        var removedCount = 0
        var addedSamples: [String] = []

        if let prev = prevSnap, prev.activePid == axScan.pid {
            let prevByLabelRole = Dictionary(
                prev.elements.map { ("\($0.role)|\($0.label)", $0.value ?? "") },
                uniquingKeysWith: { first, _ in first }
            )
            var currentKeys = Set<String>()
            var changed: [String] = []
            var added: [String] = []
            for el in axScan.elements {
                let key = "\(el.role)|\(el.label)"
                currentKeys.insert(key)
                if let oldVal = prevByLabelRole[key] {
                    let newVal = el.value ?? ""
                    if oldVal != newVal && !newVal.isEmpty {
                        changed.append("~\(el.ref)[\(el.label.prefix(18))]='\(newVal.prefix(24))'")
                    }
                } else {
                    let cx = Int(el.centerPoint.x.rounded())
                    let cy = Int(el.centerPoint.y.rounded())
                    added.append("+\(el.ref)|\(el.role)|\(cx),\(cy)|\(el.label.prefix(24))")
                    if addedSamples.count < 6 && !el.label.isEmpty {
                        addedSamples.append("\(el.role):\(el.label.prefix(24))")
                    }
                }
            }
            for prevKey in prevByLabelRole.keys where !currentKeys.contains(prevKey) {
                removedCount += 1
            }
            changedCount = changed.count
            addedCount = added.count
            if !changed.isEmpty {
                parts.append("changed: " + changed.prefix(4).joined(separator: ", "))
            }
            if !added.isEmpty {
                parts.append("added(\(added.count)): " + added.prefix(5).joined(separator: "; "))
            }
        }

        let afterFingerprint = ScreenFingerprint.compute(
            appName: axScan.appName,
            windowTitle: axScan.windowTitle,
            elements: axScan.elements
        )

        // IMPORTANT: Do NOT overwrite `latestSnapshot` or `AXScanner.shared.liveElementMap` here!
        // Keeping `@e1..@eN` stable across multi-step click/type sequences ensures that an Agent
        // referencing multiple `@e` IDs from a single `cux snapshot` never hits shifted indices.
        return PostActionDiffResult(
            summary: parts.isEmpty ? nil : parts.joined(separator: " | "),
            afterAppName: axScan.appName,
            afterWindowTitle: axScan.windowTitle,
            afterScreenSignature: afterFingerprint.signature,
            afterScreenSummary: afterFingerprint.summary,
            addedCount: addedCount,
            changedCount: changedCount,
            removedCount: removedCount,
            focusedDescription: focusedDesc,
            addedElementSamples: addedSamples
        )
    }

    private func loadFromDiskIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        if FileManager.default.fileExists(atPath: historyFileURL.path),
           let data = try? Data(contentsOf: historyFileURL),
           let decoded = try? JSONDecoder().decode(PersistedSnapshotHistory.self, from: data) {
            nextSnapshotSeq = max(nextSnapshotSeq, decoded.nextSequence)
            snapshotHistory = Array(decoded.snapshots.suffix(Self.maxHistoryCount))
            if latestSnapshot == nil {
                latestSnapshot = snapshotHistory.last
            }
            for snap in snapshotHistory where snap.activePid > 0 {
                snapshotsByPid[snap.activePid] = snap
            }
        }
        if FileManager.default.fileExists(atPath: snapshotFileURL.path),
           let data = try? Data(contentsOf: snapshotFileURL),
           let decoded = try? JSONDecoder().decode(SnapshotResult.self, from: data) {
            latestSnapshot = decoded
            if let v = decoded.snapshotVersion, v >= nextSnapshotSeq {
                nextSnapshotSeq = v + 1
            } else if decoded.snapshotId.hasPrefix("s"),
                      let parsed = Int(decoded.snapshotId.dropFirst()),
                      parsed >= nextSnapshotSeq {
                nextSnapshotSeq = parsed + 1
            }
            if !snapshotHistory.contains(where: { $0.snapshotId == decoded.snapshotId }) {
                snapshotHistory.append(decoded)
                if snapshotHistory.count > Self.maxHistoryCount {
                    snapshotHistory.removeFirst(snapshotHistory.count - Self.maxHistoryCount)
                }
            }
            if decoded.activePid > 0 {
                snapshotsByPid[decoded.activePid] = decoded
            }
        }
    }
}
