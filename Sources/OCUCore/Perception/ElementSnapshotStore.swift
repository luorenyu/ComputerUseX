import Foundation

public enum PostActionVerificationPolicy: String, Codable, Sendable {
    case frameFirst
    case incremental
    case full
}
import AppKit
import CoreGraphics
import ApplicationServices

public final class ElementSnapshotStore: @unchecked Sendable {
    public static let shared = ElementSnapshotStore()

    private let lock = NSLock()
    private var latestSnapshot: SnapshotResult?
    private var snapshotsByPid: [Int32: SnapshotResult] = [:]
    private var lastImageHash: UInt64 = 0
    private var lastImageSnapshotId: String? = nil
    private var lastImagePid: Int32 = 0
    private var lastMetrics: PerceptionMetrics? = nil

    public var cacheDirectory: URL {
        let dir: URL
        if let custom = ProcessInfo.processInfo.environment["CUX_HOME_DIR"], !custom.isEmpty {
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

    private init() {
        loadFromDiskIfNeeded()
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
        let newSnapshotId = String(UUID().uuidString.prefix(8)).lowercased()

        if let img = capturedImage {
            let dHash = ImagePerceptualHasher.computeDHash(img)
            computedHashHex = ImagePerceptualHasher.formatHex(dHash)

            lock.lock()
            let prevHash = lastImageHash
            let prevId = lastImageSnapshotId
            let prevPid = lastImagePid
            if dedupImage && prevPid == axScan.pid && prevId != nil && ImagePerceptualHasher.areVisuallyEquivalent(dHash, prevHash) {
                isDeduplicated = true
                unchangedSinceId = prevId
            } else {
                lastImageHash = dHash
                lastImageSnapshotId = newSnapshotId
                lastImagePid = axScan.pid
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

    public func saveSnapshot(_ snapshot: SnapshotResult) {
        lock.lock()
        latestSnapshot = snapshot
        if snapshot.activePid > 0 {
            snapshotsByPid[snapshot.activePid] = snapshot
        }
        lock.unlock()

        var diskCopy = snapshot
        diskCopy.imageBase64 = nil
        if let data = try? JSONEncoder().encode(diskCopy) {
            try? data.write(to: snapshotFileURL, options: .atomic)
        }
    }

    public func snapshot(forPid pid: Int32) -> SnapshotResult? {
        guard pid > 0 else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return snapshotsByPid[pid]
    }

    public func latestPerceptionMetrics() -> PerceptionMetrics? {
        lock.lock()
        defer { lock.unlock() }
        return lastMetrics
    }

    public func currentSnapshot() -> SnapshotResult? {
        lock.lock()
        if let snap = latestSnapshot {
            lock.unlock()
            return snap
        }
        lock.unlock()
        loadFromDiskIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        return latestSnapshot
    }

    public func resolveTarget(_ target: String) throws -> UIElementRef {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OCUError(
                code: .invalidArguments,
                message: "Empty target reference.",
                recoveryHint: "Provide a valid element reference like '@e1' or coordinates."
            )
        }

        if let snapshot = currentSnapshot() {
            let normalizedRef = trimmed.hasPrefix("@") ? trimmed.lowercased() : "@\(trimmed.lowercased())"
            if let exactRef = snapshot.elements.first(where: { $0.ref.lowercased() == normalizedRef }) {
                return exactRef
            }

            let lowerQuery = trimmed.lowercased()
            if let exactLabel = snapshot.elements.first(where: { $0.label.lowercased() == lowerQuery }) {
                return exactLabel
            }
            if let partialLabel = snapshot.elements.first(where: { $0.label.lowercased().contains(lowerQuery) }) {
                return partialLabel
            }
        }

        let freshSnapshot = try captureSnapshot(enableOCR: true, enableSoM: false)
        let normalizedRef = trimmed.hasPrefix("@") ? trimmed.lowercased() : "@\(trimmed.lowercased())"
        if let exactRef = freshSnapshot.elements.first(where: { $0.ref.lowercased() == normalizedRef }) {
            return exactRef
        }
        let lowerQuery = trimmed.lowercased()
        if let match = freshSnapshot.elements.first(where: { $0.label.lowercased().contains(lowerQuery) }) {
            return match
        }

        throw OCUError(
            code: .elementNotFound,
            message: "Could not find UI element matching '\(target)' in active window '\(freshSnapshot.activeApp)'.",
            recoveryHint: "Call cux_snapshot (with --ocr or --som) to inspect available @e1..@eN references."
        )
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
    public func computePostActionDiffWithDetail(preferredPid: Int32? = nil) -> PostActionDiffResult? {
        guard AuditAndSecurityGuard.shared.loadConfig().autoPostActionDiff else {
            return nil
        }
        let prevSnap = currentSnapshot()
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
        guard FileManager.default.fileExists(atPath: snapshotFileURL.path),
              let data = try? Data(contentsOf: snapshotFileURL),
              let decoded = try? JSONDecoder().decode(SnapshotResult.self, from: data) else {
            return
        }
        lock.lock()
        latestSnapshot = decoded
        lock.unlock()
    }
}
