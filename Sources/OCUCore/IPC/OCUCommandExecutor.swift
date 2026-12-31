import Foundation

public final class OCUCommandExecutor: @unchecked Sendable {
    public static let shared = OCUCommandExecutor()
    public var customHUDDemoHandler: (() throws -> ActionOutcome)? = nil

    private init() {}

    public func execute(_ request: IPCRequest, isDaemonContext: Bool = false) -> IPCResponse {
        SessionBillingManager.shared.notifyCommandStarting(request: request)
        let startTime = Date()
        let response = executeCore(request, isDaemonContext: isDaemonContext)
        let elapsedMs = Int(Date().timeIntervalSince(startTime) * 1000)
        if response.ok {
            SessionBillingManager.shared.recordCommandUsage(
                request: request,
                response: response,
                elapsedMs: elapsedMs
            )
        }
        return response
    }

    private func executeCore(_ request: IPCRequest, isDaemonContext: Bool = false) -> IPCResponse {
        let cmdStart = Date()
        let initialPid = ElementSnapshotStore.shared.currentSnapshot()?.activePid
        let initialWid = request.windowID ?? ElementSnapshotStore.shared.currentSnapshot()?.windowID
        let preContext = UILearningTelemetry.shared.capturePreContext(
            for: request,
            currentSnapshot: ElementSnapshotStore.shared.currentSnapshot()
        )
        SpaceFocusMonitor.shared.beginCommand(
            request.command,
            targetPid: initialPid,
            targetWindowID: initialWid
        )
        var capturedDiff: PostActionDiffResult? = nil
        var capturedMetrics: PerceptionMetrics? = nil
        var capturedFrameMetrics: FrameVerificationMetrics? = nil

        func recordSuccessTelemetry(response: IPCResponse) {
            let elapsedMs = Int(Date().timeIntervalSince(cmdStart) * 1000)
            let flags = SpaceFocusMonitor.shared.currentCommandFlags()
            UILearningTelemetry.shared.recordCommand(
                request: request,
                preContext: preContext,
                snapshotResult: response.snapshot,
                perceptionMetrics: capturedMetrics,
                frameVerificationMetrics: capturedFrameMetrics,
                outcome: response.outcome,
                postActionDiff: capturedDiff,
                error: nil,
                elapsedMs: elapsedMs,
                spaceSwitched: flags.spaceSwitched,
                focusStolen: flags.focusStolen
            )
        }

        func recordErrorTelemetry(_ err: OCUError) {
            let elapsedMs = Int(Date().timeIntervalSince(cmdStart) * 1000)
            let flags = SpaceFocusMonitor.shared.currentCommandFlags()
            UILearningTelemetry.shared.recordCommand(
                request: request,
                preContext: preContext,
                snapshotResult: nil,
                perceptionMetrics: nil,
                outcome: nil,
                postActionDiff: nil,
                error: err,
                elapsedMs: elapsedMs,
                spaceSwitched: flags.spaceSwitched,
                focusStolen: flags.focusStolen
            )
            if UILearningTelemetry.shared.shouldTrack(command: request.command) {
                AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                    command: request.command,
                    app: preContext.appName,
                    target: request.target ?? request.keys,
                    success: false,
                    details: "\(err.code.rawValue): \(err.message)",
                    elapsedMs: elapsedMs
                ))
            }
        }

        do {
            let response: IPCResponse = try {
                switch request.command {
            case "status":
                var status = PermissionManager.shared.currentStatus(
                    daemonConnected: isDaemonContext || UnixSocketIPC.isDaemonReachable(),
                    socketPath: UnixSocketIPC.defaultSocketPath
                )
                status.screenLocked = VirtualDisplayManager.shared.isScreenLocked()
                status.activeOperator = SessionBillingManager.shared.detectCurrentOperator(
                    explicitAgent: request.agentName,
                    explicitModel: request.modelName
                )
                return IPCResponse(id: request.id, ok: true, status: status)

                    case "stream_start":
                StreamingSessionManager.shared.start(interval: request.timeout ?? 0.1,
                                                      windowID: request.windowID,
                                                      windowOnly: request.windowOnly ?? true)
                return IPCResponse(id: request.id, ok: true, streaming: StreamingSessionManager.shared.status())

            case "stream_stop":
                StreamingSessionManager.shared.stop()
                return IPCResponse(id: request.id, ok: true, streaming: StreamingSessionManager.shared.status())

            case "stream_status":
                return IPCResponse(id: request.id, ok: true, streaming: StreamingSessionManager.shared.status())

            case "reset_safety":
                KillSwitchMonitor.shared.reset()
                let status = PermissionManager.shared.currentStatus(
                    daemonConnected: isDaemonContext || UnixSocketIPC.isDaemonReachable(),
                    socketPath: UnixSocketIPC.defaultSocketPath
                )
                return IPCResponse(id: request.id, ok: true, status: status)

            case "apps":
                if let folderPath = request.outputPath, !folderPath.isEmpty {
                    let outcome = try AppWorkspaceController.shared.openFolderInBackground(
                        folderPath: folderPath,
                        forceForeground: request.focus ?? false
                    )
                    AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                        command: "apps",
                        app: "Finder",
                        target: folderPath,
                        point: outcome.point,
                        success: true,
                        details: outcome.details,
                        elapsedMs: outcome.elapsedMs
                    ))
                    return IPCResponse(id: request.id, ok: true, outcome: outcome)
                }
                if let appTarget = request.app, !appTarget.isEmpty {
                    if let x = request.x, let y = request.y, let w = request.width, let h = request.height {
                        let outcome = try AppWorkspaceController.shared.setFocusedWindowFrame(
                            appName: appTarget,
                            rect: ScreenRect(x: x, y: y, width: w, height: h)
                        )
                        AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                            command: "apps",
                            app: appTarget,
                            target: "resize",
                            point: outcome.point,
                            success: true,
                            details: outcome.details,
                            elapsedMs: outcome.elapsedMs
                        ))
                        return IPCResponse(id: request.id, ok: true, outcome: outcome)
                    }
                    let outcome = try AppWorkspaceController.shared.focusOrLaunchApp(
                        identifierOrName: appTarget,
                        launchIfNeeded: request.launch ?? true,
                        forceForeground: request.focus ?? false
                    )
                    AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                        command: "apps",
                        app: appTarget,
                        target: outcome.action,
                        point: outcome.point,
                        success: true,
                        details: outcome.details,
                        elapsedMs: outcome.elapsedMs
                    ))
                    return IPCResponse(id: request.id, ok: true, outcome: outcome)
                }
                let apps = AppWorkspaceController.shared.listRunningApps()
                return IPCResponse(id: request.id, ok: true, apps: apps)

            case "snapshot":
                // DOM-first: for browsers, prefer DOM when `dom=true` or CDP is available;
                // otherwise fall through to AX+OCR so native sheets and rich editors are represented accurately.
                let wantsDOM = (request.dom == true) || (request.dom == nil && CDPBridge.shared.isAvailable)
                if wantsDOM, request.som != true,
                   let browserName = request.app, BrowserBridgeController.shared.isBrowserApp(browserName) {
                    try AuditAndSecurityGuard.shared.verifyAppAllowed(appName: browserName)
                    if let domSnap = BrowserBridgeController.shared.captureDOMSnapshot(appName: browserName, tabFilter: request.windowTitle) {
                        capturedMetrics = PerceptionMetrics(
                            snapshotId: domSnap.snapshotId,
                            axScanMs: 0,
                            captureMs: 0,
                            ocrMs: 0,
                            somMs: 0,
                            totalMs: Int(Date().timeIntervalSince(cmdStart) * 1000),
                            axCount: 0,
                            ocrCount: 0,
                            domCount: domSnap.domCount,
                            imageDeduplicated: false
                        )
                        AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                            command: "snapshot",
                            app: domSnap.activeApp,
                            windowID: domSnap.windowID,
                            success: true,
                            details: "dom elements=\(domSnap.elements.count)",
                            elapsedMs: 0
                        ))
                        return IPCResponse(id: request.id, ok: true, snapshot: domSnap)
                    }
                }
                var snap = try ElementSnapshotStore.shared.captureSnapshot(
                    appName: request.app,
                    preferredWindowID: request.windowID,
                    windowTitleFilter: request.windowTitle,
                    focusFirst: request.focus ?? false,
                    windowOnly: request.windowOnly ?? true,
                    enableOCR: request.ocr ?? true,
                    enableSoM: request.som ?? false,
                    dedupImage: request.dedupImage ?? true,
                    outputPath: request.outputPath,
                    includeBase64: request.som ?? false
                )
                capturedMetrics = ElementSnapshotStore.shared.latestPerceptionMetrics()
                // Browsers: tie the snapshot to the front window's active tab so multi-window mismatches are visible.
                if BrowserBridgeController.shared.isBrowserApp(snap.activeApp, pid: snap.activePid),
                   let tab = BrowserBridgeController.shared.activeTabInfo(browser: snap.activeApp) {
                    snap.pageURL = tab.url
                    let winTitle = (snap.windowTitle ?? "").lowercased()
                    let tabTitle = tab.title.lowercased()
                    if !tabTitle.isEmpty, !winTitle.contains(String(tabTitle.prefix(24))) {
                        snap.notice = "snapshot window \"\(snap.windowTitle ?? "-")\" is not the front window's active tab \"\(tab.title)\"; scope with --window-title or --window-id"
                    }
                    ElementSnapshotStore.shared.saveSnapshot(snap)
                }
                AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                    command: "snapshot",
                    app: snap.activeApp,
                    windowID: snap.windowID,
                    success: true,
                    details: "elements=\(snap.elements.count)",
                    elapsedMs: 0
                ))
                return IPCResponse(id: request.id, ok: true, snapshot: snap)

            case "query":
                let snap = try ElementSnapshotStore.shared.queryElements(
                    appName: request.app,
                    preferredWindowID: request.windowID,
                    windowTitleFilter: request.windowTitle,
                    textQuery: request.text ?? request.target,
                    roleFilter: request.role,
                    enableOCR: request.ocr ?? false
                )
                AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                    command: "query",
                    app: snap.activeApp,
                    windowID: snap.windowID,
                    target: request.text ?? request.target,
                    success: true,
                    details: "matched=\(snap.elements.count)",
                    elapsedMs: 0
                ))
                return IPCResponse(id: request.id, ok: true, snapshot: snap)

            case "click":
                var outcome = try MouseController.shared.click(
                    target: request.target,
                    x: request.x,
                    y: request.y,
                    dx: request.dx,
                    dy: request.dy,
                    button: request.button ?? .left,
                    clickCount: request.clickCount ?? 1,
                    axNative: request.axNative ?? false,
                    virtualCursor: request.virtualCursor,
                    confirm: request.confirm ?? false,
                    focus: request.focus ?? false
                )
                if let frameResult = ElementSnapshotStore.shared.computePostActionDiffFrameFirst() {
                    capturedFrameMetrics = frameResult.metrics
                    capturedDiff = frameResult.diff
                } else if let diffDetail = ElementSnapshotStore.shared.computePostActionDiffWithDetail() {
                    capturedDiff = diffDetail
                }
                if let diffDetail = capturedDiff {
                    if let diff = diffDetail.summary {
                        outcome.details = [outcome.details, diff].compactMap { $0 }.joined(separator: " | ")
                    }
                    if !diffDetail.uiChanged {
                        outcome.details = [outcome.details, "zero-delta: no UI change observed"].compactMap { $0 }.joined(separator: " | ")
                    }
                }
                AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                    command: "click",
                    target: outcome.targetDescription,
                    point: outcome.point,
                    success: true,
                    details: outcome.details,
                    elapsedMs: outcome.elapsedMs
                ))
                return IPCResponse(id: request.id, ok: true, outcome: outcome)

            case "move":
                let startTime = Date()
                let destination: ScreenPoint
                let desc: String
                let offsetX = request.dx ?? 0
                let offsetY = request.dy ?? 0
                var targetPid: Int32? = nil
                var badgeLabel: String? = nil
                var targetRect: ScreenRect? = nil
                if let targetRef = request.target, !targetRef.isEmpty {
                    let el = try ElementSnapshotStore.shared.resolveTarget(targetRef)
                    destination = ScreenPoint(x: el.centerPoint.x + offsetX, y: el.centerPoint.y + offsetY)
                    targetPid = el.pid
                    badgeLabel = el.label.isEmpty ? el.ref : el.label
                    targetRect = el.frame
                    if abs(offsetX) > 0.1 || abs(offsetY) > 0.1 {
                        desc = "\(el.ref) [\(el.label)] + offset(\(Int(offsetX)),\(Int(offsetY)))"
                    } else {
                        desc = "\(el.ref) [\(el.label)]"
                    }
                } else if let px = request.x, let py = request.y {
                    destination = ScreenPoint(x: px + offsetX, y: py + offsetY)
                    desc = "(\(Int(destination.x)), \(Int(destination.y)))"
                } else {
                    throw OCUError(
                        code: .invalidArguments,
                        message: "Move requires either a target (@e1) or (x, y) coordinates.",
                        recoveryHint: "Pass --target @e1 or --x 500 --y 300."
                    )
                }
                KillSwitchMonitor.shared.emitHUDEvent(.statusPill(title: "🧭 移动指针至 \(desc)", subtitle: nil))
                try MouseController.shared.moveSmoothly(
                    to: destination,
                    virtualCursor: request.virtualCursor,
                    pid: targetPid,
                    label: badgeLabel,
                    targetRect: targetRect,
                    focus: request.focus ?? false
                )
                if targetRect != nil {
                    DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) {
                        KillSwitchMonitor.shared.emitHUDEvent(.targetHighlight(rect: nil, label: nil, locked: false, windowID: nil, pid: targetPid))
                    }
                }
                let outcome = ActionOutcome(
                    action: "move",
                    targetDescription: desc,
                    point: destination,
                    elapsedMs: Int(Date().timeIntervalSince(startTime) * 1000)
                )
                return IPCResponse(id: request.id, ok: true, outcome: outcome)

            case "type", "type_verified":
                let text = request.text ?? ""
                let imagePath = request.outputPath
                guard !text.isEmpty || (imagePath != nil && !imagePath!.isEmpty) else {
                    throw OCUError(
                        code: .invalidArguments,
                        message: "Missing 'text' or '--image' parameter for type command.",
                        recoveryHint: "Provide the text string to type or --image <path> to paste an image."
                    )
                }
                var outcome = try KeyboardController.shared.typeText(
                    text,
                    target: request.target,
                    x: request.x,
                    y: request.y,
                    dx: request.dx,
                    dy: request.dy,
                    clearFirst: request.clearFirst ?? false,
                    submit: request.submit ?? false,
                    imagePath: imagePath,
                    virtualCursor: request.virtualCursor,
                    force: request.force ?? false,
                    requireFocus: request.command == "type_verified",
                    focus: request.focus ?? false
                )
                if let frameResult = ElementSnapshotStore.shared.computePostActionDiffFrameFirst() {
                    capturedFrameMetrics = frameResult.metrics
                    capturedDiff = frameResult.diff
                } else if let diffDetail = ElementSnapshotStore.shared.computePostActionDiffWithDetail() {
                    capturedDiff = diffDetail
                }
                if let diffDetail = capturedDiff {
                    if let diff = diffDetail.summary {
                        outcome.details = [outcome.details, diff].compactMap { $0 }.joined(separator: " | ")
                    }
                }
                AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                    command: "type",
                    target: outcome.targetDescription,
                    point: outcome.point,
                    success: true,
                    details: outcome.details,
                    elapsedMs: outcome.elapsedMs
                ))
                return IPCResponse(id: request.id, ok: true, outcome: outcome)

            case "batch":
                guard let steps = request.steps, !steps.isEmpty else {
                    throw OCUError(
                        code: .invalidArguments,
                        message: "Batch command requires a non-empty 'steps' array.",
                        recoveryHint: "Provide steps to execute sequentially."
                    )
                }
                ActionVisualChoreographer.shared.beginBatch()
                defer { ActionVisualChoreographer.shared.endBatch() }
                let batchStart = Date()
                var outcomes: [ActionOutcome] = []
                var lastSnapshot: SnapshotResult? = nil
                for (idx, var step) in steps.enumerated() {
                    if step.virtualCursor == nil {
                        step.virtualCursor = request.virtualCursor
                    }
                    if step.agentName == nil {
                        step.agentName = request.agentName
                    }
                    if step.modelName == nil {
                        step.modelName = request.modelName
                    }
                    let stepResp = execute(step, isDaemonContext: isDaemonContext)
                    if !stepResp.ok {
                        return IPCResponse(
                            id: request.id,
                            ok: false,
                            snapshot: lastSnapshot,
                            batchOutcomes: outcomes,
                            error: stepResp.error
                        )
                    }
                    if let out = stepResp.outcome {
                        outcomes.append(out)
                    }
                    if let snap = stepResp.snapshot {
                        lastSnapshot = snap
                        outcomes.append(ActionOutcome(
                            action: "snapshot",
                            targetDescription: "\(snap.activeApp) (\(snap.elements.count) elements)",
                            elapsedMs: 0
                        ))
                    }
                    if idx + 1 < steps.count {
                        Thread.sleep(forTimeInterval: 0.08)
                    }
                }
                let totalMs = Int(Date().timeIntervalSince(batchStart) * 1000)
                let summary = ActionOutcome(
                    action: "batch(\(steps.count) steps)",
                    targetDescription: outcomes.map { "\($0.action):\($0.targetDescription)" }.joined(separator: " -> "),
                    point: outcomes.last?.point,
                    elapsedMs: totalMs
                )
                return IPCResponse(
                    id: request.id,
                    ok: true,
                    snapshot: lastSnapshot,
                    outcome: summary,
                    batchOutcomes: outcomes
                )

            case "press":
                guard let keys = request.keys, !keys.isEmpty else {
                    throw OCUError(
                        code: .invalidArguments,
                        message: "Missing 'keys' parameter for press command.",
                        recoveryHint: "Provide a key or shortcut like 'enter' or 'cmd+c'."
                    )
                }
                var outcome = try KeyboardController.shared.pressShortcut(
                    keys,
                    virtualCursor: request.virtualCursor,
                    focus: request.focus ?? false
                )
                if let frameResult = ElementSnapshotStore.shared.computePostActionDiffFrameFirst() {
                    capturedFrameMetrics = frameResult.metrics
                    capturedDiff = frameResult.diff
                } else if let diffDetail = ElementSnapshotStore.shared.computePostActionDiffWithDetail() {
                    capturedDiff = diffDetail
                }
                if let diffDetail = capturedDiff {
                    if let diff = diffDetail.summary {
                        outcome.details = [outcome.details, diff].compactMap { $0 }.joined(separator: " | ")
                    }
                }
                AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                    command: "press",
                    target: keys,
                    success: true,
                    details: outcome.details,
                    elapsedMs: outcome.elapsedMs
                ))
                return IPCResponse(id: request.id, ok: true, outcome: outcome)

            case "scroll":
                var outcome = try MouseController.shared.scroll(
                    dx: request.dx ?? 0,
                    dy: request.dy ?? -240,
                    target: request.target,
                    x: request.x,
                    y: request.y,
                    to: request.text,
                    focus: request.focus ?? false
                )
                if let frameResult = ElementSnapshotStore.shared.computePostActionDiffFrameFirst() {
                    capturedFrameMetrics = frameResult.metrics
                    capturedDiff = frameResult.diff
                } else if let diffDetail = ElementSnapshotStore.shared.computePostActionDiffWithDetail() {
                    capturedDiff = diffDetail
                }
                if let diffDetail = capturedDiff {
                    if let diff = diffDetail.summary {
                        outcome.details = [outcome.details, diff].compactMap { $0 }.joined(separator: " | ")
                    }
                }
                AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                    command: "scroll",
                    target: outcome.targetDescription,
                    point: outcome.point,
                    success: true,
                    details: outcome.details,
                    elapsedMs: outcome.elapsedMs
                ))
                return IPCResponse(id: request.id, ok: true, outcome: outcome)

            case "drag":
                let startPt: ScreenPoint
                let endPt: ScreenPoint
                if let fromRef = request.target, !fromRef.isEmpty {
                    startPt = try ElementSnapshotStore.shared.resolveTarget(fromRef).centerPoint
                } else if let fx = request.x, let fy = request.y {
                    startPt = ScreenPoint(x: fx, y: fy)
                } else {
                    throw OCUError(
                        code: .invalidArguments,
                        message: "Drag requires start target (--from @e1) or (--x, --y).",
                        recoveryHint: "Specify both start and destination for drag."
                    )
                }

                if let toRef = request.toTarget, !toRef.isEmpty {
                    endPt = try ElementSnapshotStore.shared.resolveTarget(toRef).centerPoint
                } else if let tx = request.toX, let ty = request.toY {
                    endPt = ScreenPoint(x: tx, y: ty)
                } else {
                    throw OCUError(
                        code: .invalidArguments,
                        message: "Drag requires destination (--to @e2) or (--to-x, --to-y).",
                        recoveryHint: "Specify destination coordinates or element reference."
                    )
                }

                let outcome = try MouseController.shared.drag(
                    from: startPt,
                    to: endPt,
                    duration: request.timeout ?? 0.30,
                    focus: request.focus ?? false
                )
                AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                    command: "drag",
                    target: outcome.targetDescription,
                    point: outcome.point,
                    success: true,
                    details: outcome.details,
                    elapsedMs: outcome.elapsedMs
                ))
                return IPCResponse(id: request.id, ok: true, outcome: outcome)

            case "upload_file", "upload-file":
                guard let path = request.outputPath ?? request.text ?? request.target, !path.isEmpty else {
                    throw OCUError(
                        code: .invalidArguments,
                        message: "upload-file requires a file path (--path <file>).",
                        recoveryHint: "Pass --path /absolute/path/to/file."
                    )
                }
                let outcome = try AppWorkspaceController.shared.uploadFileInOpenPanel(
                    filePath: path,
                    appName: request.app,
                    focus: request.focus ?? false
                )
                AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                    command: "upload_file",
                    app: request.app,
                    target: path,
                    success: true,
                    details: outcome.details,
                    elapsedMs: outcome.elapsedMs
                ))
                return IPCResponse(id: request.id, ok: true, outcome: outcome)

            case "secondary_action", "secondary-action":
                guard let targetRef = request.target, !targetRef.isEmpty else {
                    throw OCUError(
                        code: .invalidArguments,
                        message: "secondary-action requires a target element (@e1).",
                        recoveryHint: "Pass --target @e1 --action AXShowMenu."
                    )
                }
                let el = try ElementSnapshotStore.shared.resolveTarget(targetRef)
                let actionName = request.text ?? "AXShowMenu"
                let winCtx = SyntheticFocusEnforcer.shared.resolveTargetWindow(
                    at: el.centerPoint,
                    preferredPid: el.pid,
                    preferredAppName: el.appName
                )
                if let wc = winCtx {
                    MouseController.shared.saveTargetContext(pid: wc.pid, windowID: wc.windowID, bounds: wc.bounds, appName: wc.appName)
                    KillSwitchMonitor.shared.emitHUDEvent(
                        .pipTargetWindow(pid: wc.pid, windowID: wc.windowID, appName: wc.appName, windowTitle: nil, windowBounds: wc.bounds)
                    )
                }
                let isVirtual = request.virtualCursor ?? MouseController.shared.useVirtualCursorByDefault
                let ok = try ActionVisualChoreographer.shared.performVisualClick(
                    at: el.centerPoint,
                    targetRect: el.frame,
                    targetLabel: el.label,
                    statusTitle: "🎯 \(actionName) · \(el.label)",
                    button: actionName == "AXShowMenu" ? .right : .left,
                    clickCount: 1,
                    windowID: winCtx?.windowID ?? el.windowID,
                    pid: el.pid,
                    windowBounds: winCtx?.bounds,
                    virtualCursor: isVirtual
                ) {
                    AXScanner.shared.performSecondaryAction(ref: el.ref, actionName: actionName)
                }
                guard ok else {
                    throw OCUError(
                        code: .actionFailed,
                        message: "Secondary action '\(actionName)' failed on \(el.ref) [\(el.label)].",
                        recoveryHint: "Try right-clicking via 'cux click --target \(el.ref) --right'."
                    )
                }
                let outcome = ActionOutcome(
                    action: "secondary_action",
                    targetDescription: "\(el.ref) [\(el.label)]",
                    point: el.centerPoint,
                    details: "action=\(actionName)",
                    elapsedMs: 12
                )
                return IPCResponse(id: request.id, ok: true, outcome: outcome)

            case "install_mcp", "install-mcp":
                let outcome = try AuditAndSecurityGuard.shared.installMCPConfiguration(
                    target: request.target ?? "all",
                    binaryPath: request.outputPath
                )
                return IPCResponse(id: request.id, ok: true, outcome: outcome)

            case "audit":
                let records = AuditAndSecurityGuard.shared.recentAuditRecords(limit: request.clickCount ?? 20)
                let lines = records.map { rec in
                    var telemetryParts: [String] = []
                    if let onSpace = rec.targetOnCurrentSpaceBefore {
                        telemetryParts.append(onSpace ? "sameSpace" : "crossSpace")
                    }
                    if let sw = rec.spaceSwitched {
                        telemetryParts.append("spaceSwitched=\(sw)")
                    }
                    if let fs = rec.focusStolen {
                        telemetryParts.append("focusStolen=\(fs)")
                    }
                    if let fb = rec.frontmostAppBefore, let fa = rec.frontmostAppAfter {
                        telemetryParts.append("front=\(fb)->\(fa)")
                    }
                    if let steps = rec.subSteps, !steps.isEmpty {
                        telemetryParts.append("steps=[\(steps.joined(separator: " -> "))]")
                    }
                    let telemetrySuffix = telemetryParts.isEmpty ? "" : " | " + telemetryParts.joined(separator: ", ")
                    return "[\(rec.timestamp)] \(rec.command) | target=\(rec.target ?? rec.app ?? "-") | ok=\(rec.success) | \(rec.details ?? "")\(telemetrySuffix) (\(rec.elapsedMs)ms)"
                }
                let outcome = ActionOutcome(
                    action: "audit",
                    targetDescription: "\(records.count) recent audit records (\(AuditAndSecurityGuard.shared.auditFileURL.path))",
                    details: lines.joined(separator: "\n"),
                    elapsedMs: 2
                )
                return IPCResponse(id: request.id, ok: true, outcome: outcome)

            case "allow_app", "allow-app":
                guard let appName = request.app ?? request.target ?? request.text, !appName.isEmpty else {
                    throw OCUError(
                        code: .invalidArguments,
                        message: "allow-app requires an application name.",
                        recoveryHint: "Pass --app <AppName>."
                    )
                }
                let outcome = AuditAndSecurityGuard.shared.updateAppPermission(appName: appName, allow: true)
                return IPCResponse(id: request.id, ok: true, outcome: outcome)

            case "block_app", "block-app":
                guard let appName = request.app ?? request.target ?? request.text, !appName.isEmpty else {
                    throw OCUError(
                        code: .invalidArguments,
                        message: "block-app requires an application name.",
                        recoveryHint: "Pass --app <AppName>."
                    )
                }
                let outcome = AuditAndSecurityGuard.shared.updateAppPermission(appName: appName, allow: false)
                return IPCResponse(id: request.id, ok: true, outcome: outcome)

            case "browser":
                let subAction = (request.role ?? "tabs").lowercased()
                switch subAction {
                case "tabs", "list":
                    var tabs = try BrowserBridgeController.shared.listTabs(browser: request.app)
                    // Keep output token-friendly: `--tab <substring>` filters by title/URL, otherwise cap the list.
                    var truncatedNote = ""
                    if let f = request.windowTitle, !f.isEmpty {
                        tabs = tabs.filter { $0.title.localizedCaseInsensitiveContains(f) || $0.url.localizedCaseInsensitiveContains(f) }
                    } else if tabs.count > 40 {
                        truncatedNote = "\n… +\(tabs.count - 40) more tabs hidden; narrow with --tab <title/url substring>"
                        tabs = Array(tabs.prefix(40))
                    }
                    let summaryLines = tabs.map { t in
                        "\(t.isActive ? "★" : " ") [Win \(t.windowIndex) Tab \(t.tabIndex)] \(t.title.prefix(80)) — \(t.url.prefix(120))"
                    } + (truncatedNote.isEmpty ? [] : [truncatedNote])
                    let out = ActionOutcome(
                        action: "browser_tabs",
                        targetDescription: "\(tabs.count) open tab(s) in \(BrowserBridgeController.shared.resolveBrowserAppName(preferred: request.app))",
                        details: summaryLines.joined(separator: "\n"),
                        elapsedMs: 15
                    )
                    return IPCResponse(id: request.id, ok: true, outcome: out, browserTabs: tabs)
                case "navigate", "open":
                    guard let url = request.text ?? request.target, !url.isEmpty else {
                        throw OCUError(code: .invalidArguments, message: "browser navigate requires a URL.", recoveryHint: "Pass --url https://example.com")
                    }
                    let out = try BrowserBridgeController.shared.navigateURL(url, browser: request.app, newTab: request.launch ?? true)
                    return IPCResponse(id: request.id, ok: true, outcome: out)
                case "eval", "js":
                    guard let js = request.text ?? request.target, !js.isEmpty else {
                        throw OCUError(code: .invalidArguments, message: "browser eval requires JavaScript code.", recoveryHint: "Pass --eval 'document.title'")
                    }
                    let out = try BrowserBridgeController.shared.evaluateJavaScript(js, browser: request.app, tabFilter: request.windowTitle)
                    return IPCResponse(id: request.id, ok: true, outcome: out)
                case "click":
                    guard let sel = request.target ?? request.text, !sel.isEmpty else {
                        throw OCUError(code: .invalidArguments, message: "browser click requires a CSS selector or text.", recoveryHint: "Pass --selector 'button.submit'")
                    }
                    let out = try BrowserBridgeController.shared.clickDOMSelector(sel, browser: request.app, tabFilter: request.windowTitle)
                    return IPCResponse(id: request.id, ok: true, outcome: out)
                case "debug", "launch-debug":
                    let out = try BrowserBridgeController.shared.launchDebugBrowser(browser: request.app)
                    return IPCResponse(id: request.id, ok: true, outcome: out)
                case "status":
                    let out = ActionOutcome(action: "browser_status", targetDescription: "transport", details: BrowserBridgeController.shared.transportStatus(), elapsedMs: 0)
                    return IPCResponse(id: request.id, ok: true, outcome: out)
                case "dom", "snapshot":
                    let out = try BrowserBridgeController.shared.extractDOMSummary(browser: request.app, tabFilter: request.windowTitle)
                    return IPCResponse(id: request.id, ok: true, outcome: out)
                default:
                    let tabs = try BrowserBridgeController.shared.listTabs(browser: request.app)
                    return IPCResponse(id: request.id, ok: true, browserTabs: tabs)
                }

            case "sandbox":
                let mode = (request.role ?? "status").lowercased()
                if mode == "park", let appName = request.app ?? request.target, !appName.isEmpty {
                    let out = try VirtualDisplayManager.shared.parkWindowInGhostSandbox(appName: appName)
                    return IPCResponse(id: request.id, ok: true, outcome: out)
                } else if mode == "restore" {
                    let out = VirtualDisplayManager.shared.restoreParkedWindows(appName: request.app ?? request.target)
                    return IPCResponse(id: request.id, ok: true, outcome: out)
                } else {
                    let locked = VirtualDisplayManager.shared.isScreenLocked()
                    let cgVirt = VirtualDisplayManager.shared.isCGVirtualDisplayRuntimeAvailable()
                    let parked = VirtualDisplayManager.shared.currentParkedWindows()
                    let out = ActionOutcome(
                        action: "sandbox_status",
                        targetDescription: "ScreenLocked=\(locked) | CGVirtualDisplayAvailable=\(cgVirt) | ParkedWindows=\(parked.count)",
                        details: parked.map { "\($0.appName) (#\($0.windowID))" }.joined(separator: ", "),
                        elapsedMs: 1
                    )
                    return IPCResponse(id: request.id, ok: true, outcome: out)
                }

            case "dashboard", "open":
                let secToken = (request.role ?? request.target ?? "control").lowercased()
                let marker = (secToken.contains("history") || secToken.contains("bill")) ? "__OPEN_DASHBOARD_HISTORY__" : "__OPEN_DASHBOARD_CONTROL__"
                KillSwitchMonitor.shared.emitHUDEvent(.statusPill(title: marker, subtitle: nil))
                return IPCResponse(
                    id: request.id,
                    ok: true,
                    outcome: ActionOutcome(
                        action: "dashboard",
                        targetDescription: "Opened ComputerUseX Main Control Center Window (\(secToken))",
                        elapsedMs: 5
                    )
                )

            case "bill", "bills", "session_finish":
                if request.submit == true || request.command == "session_finish" {
                    if let finalized = SessionBillingManager.shared.finalizeCurrentSessionIfActive() {
                        return IPCResponse(id: request.id, ok: true, bill: finalized)
                    } else if let latest = SessionBillingManager.shared.currentOrLatestBill() {
                        KillSwitchMonitor.shared.emitHUDEvent(.sessionBillCompleted(latest))
                        return IPCResponse(id: request.id, ok: true, bill: latest)
                    }
                }
                if request.command == "bills" {
                    let recent = SessionBillingManager.shared.recentBills(limit: request.clickCount ?? 10)
                    return IPCResponse(id: request.id, ok: true, bill: recent.last, bills: recent)
                }
                if let current = SessionBillingManager.shared.currentOrLatestBill() {
                    if request.focus == true {
                        KillSwitchMonitor.shared.emitHUDEvent(.statusPill(title: "__OPEN_DASHBOARD_HISTORY__", subtitle: nil))
                    }
                    return IPCResponse(id: request.id, ok: true, bill: current)
                } else {
                    let op = SessionBillingManager.shared.detectCurrentOperator(
                        explicitAgent: request.agentName,
                        explicitModel: request.modelName
                    )
                    let emptyBill = UsageSessionBill(
                        startTime: ISO8601DateFormatter().string(from: Date()),
                        endTime: ISO8601DateFormatter().string(from: Date()),
                        agentName: op.agentName,
                        modelName: op.modelName,
                        targetApps: [],
                        actionCount: 0,
                        totalDurationSeconds: 0.0,
                        activeExecutionMs: 0,
                        inputTokens: 0,
                        outputTokens: 0,
                        visionTokens: 0,
                        totalTokens: 0,
                        savedTokens: 0,
                        costUSD: 0.0,
                        savedCostUSD: 0.0,
                        steps: []
                    )
                    return IPCResponse(id: request.id, ok: true, bill: emptyBill)
                }

            case "wait":
                let outcome = try AppWorkspaceController.shared.waitForCondition(
                    text: request.text,
                    timeoutSeconds: request.timeout ?? 3.0
                )
                return IPCResponse(id: request.id, ok: true, outcome: outcome)

            case "hud_event":
                if let event = request.hudEvent {
                    KillSwitchMonitor.shared.emitHUDEvent(event)
                }
                return IPCResponse(
                    id: request.id,
                    ok: true,
                    outcome: ActionOutcome(action: "hud_event", targetDescription: "HUD overlay")
                )

            case "hud_demo":
                let outcome = try runHUDDemoShowcase()
                return IPCResponse(id: request.id, ok: true, outcome: outcome)

            case "insights", "optimize-report":
                let report = UILearningTelemetry.shared.generateInsightsReport(
                    appFilter: request.app ?? request.target,
                    limit: request.clickCount ?? 500
                )
                let outcome = ActionOutcome(
                    action: "insights",
                    targetDescription: "\(report.analyzedEvents) events analyzed (\(report.learnedScreenCount) screens, \(report.learnedTransitionCount) transitions)",
                    details: report.formatReadableReport(),
                    elapsedMs: Int(Date().timeIntervalSince(cmdStart) * 1000)
                )
                return IPCResponse(id: request.id, ok: true, outcome: outcome, insights: report)

            default:
                throw OCUError(
                    code: .invalidArguments,
                    message: "Unknown command '\(request.command)'.",
                    recoveryHint: "Valid commands: status, apps, snapshot, click, move, type, press, scroll, drag, wait, insights, stream_start, stream_stop, stream_status, hud_demo."
                )
            }
            }()
            recordSuccessTelemetry(response: response)
            return response
        } catch let ocuErr as OCUError {
            recordErrorTelemetry(ocuErr)
            let refusedOutcome: ActionOutcome? = ocuErr.refusalCode.map { rc in
                ActionOutcome(
                    success: false,
                    action: request.command,
                    targetDescription: request.target ?? request.keys ?? request.app ?? "-",
                    details: ocuErr.message,
                    elapsedMs: Int(Date().timeIntervalSince(cmdStart) * 1000),
                    verificationStatus: .refused,
                    verificationReason: ocuErr.message,
                    refusalCode: rc,
                    refusal: ocuErr.refusal
                )
            }
            return IPCResponse(
                id: request.id,
                ok: false,
                outcome: refusedOutcome,
                refusal: ocuErr.refusal,
                error: ocuErr
            )
        } catch {
            let wrapped = OCUError(
                code: .actionFailed,
                message: error.localizedDescription,
                recoveryHint: "Run 'cux doctor' to verify permissions and system health."
            )
            recordErrorTelemetry(wrapped)
            return IPCResponse(id: request.id, ok: false, error: wrapped)
        }
    }

    private func runHUDDemoShowcase() throws -> ActionOutcome {
        if let customHandler = customHUDDemoHandler {
            return try customHandler()
        }
        let startTime = Date()
        let activeDisplay = PermissionManager.shared.displayContaining(
            point: PermissionManager.shared.currentMouseLocation()
        )
        let bounds = activeDisplay.bounds
        let center = bounds.center
        let p0 = ScreenPoint(x: center.x - 240, y: center.y + 80)
        let p1 = ScreenPoint(x: center.x - 170, y: center.y - 95)
        let p2 = ScreenPoint(x: center.x + 185, y: center.y - 65)
        let p3 = ScreenPoint(x: center.x + 10, y: center.y + 115)

        KillSwitchMonitor.shared.reset()
        KillSwitchMonitor.shared.emitHUDEvent(
            .statusPill(title: "ComputerUseX 视觉引擎演示", subtitle: "Gemini 极光光晕 + 统一流光指针 + 贝塞尔平滑轨迹")
        )
        KillSwitchMonitor.shared.emitHUDEvent(.setActiveGlow(true))

        // Animate unified Gemini virtual cursor on foreground desktop (windowID: 0)
        func animateDemoPointer(from start: ScreenPoint, to end: ScreenPoint, duration: TimeInterval) throws {
            let steps = 20
            let pts = CubicBezierTrajectory.sample(from: start, to: end, steps: steps)
            let dt = max(0.008, duration / Double(pts.count))
            var prev = start
            for pt in pts {
                try KillSwitchMonitor.shared.verifySafeToProceed()
                let vx = pt.x - prev.x
                let tilt = max(-18.0, min(18.0, vx * 0.45))
                KillSwitchMonitor.shared.emitHUDEvent(
                    .virtualCursorMove(point: pt, windowID: 0, pid: 0, tiltAngle: tilt, label: nil)
                )
                prev = pt
                Thread.sleep(forTimeInterval: dt)
            }
            KillSwitchMonitor.shared.emitHUDEvent(
                .virtualCursorMove(point: end, windowID: 0, pid: 0, tiltAngle: 0.0, label: nil)
            )
        }

        let demoBox = ScreenRect(x: p1.x - 75, y: p1.y - 24, width: 150, height: 48)
        KillSwitchMonitor.shared.emitHUDEvent(.highlightElement(rect: demoBox, label: nil))
        try animateDemoPointer(from: p0, to: p1, duration: 0.34)
        KillSwitchMonitor.shared.emitHUDEvent(.virtualCursorPress(point: p1, windowID: 0, isPressed: true))
        KillSwitchMonitor.shared.emitHUDEvent(.clickRipple(point: p1, button: .left, clickCount: 1))
        Thread.sleep(forTimeInterval: 0.12)
        KillSwitchMonitor.shared.emitHUDEvent(.virtualCursorPress(point: p1, windowID: 0, isPressed: false))
        Thread.sleep(forTimeInterval: 0.18)

        let demoBox2 = ScreenRect(x: p2.x - 85, y: p2.y - 24, width: 170, height: 48)
        KillSwitchMonitor.shared.emitHUDEvent(.highlightElement(rect: demoBox2, label: nil))
        try animateDemoPointer(from: p1, to: p2, duration: 0.36)
        KillSwitchMonitor.shared.emitHUDEvent(.virtualCursorPress(point: p2, windowID: 0, isPressed: true))
        KillSwitchMonitor.shared.emitHUDEvent(.clickRipple(point: p2, button: .right, clickCount: 1))
        Thread.sleep(forTimeInterval: 0.12)
        KillSwitchMonitor.shared.emitHUDEvent(.virtualCursorPress(point: p2, windowID: 0, isPressed: false))
        Thread.sleep(forTimeInterval: 0.18)

        try animateDemoPointer(from: p2, to: p3, duration: 0.32)
        KillSwitchMonitor.shared.emitHUDEvent(.virtualCursorPress(point: p3, windowID: 0, isPressed: true))
        KillSwitchMonitor.shared.emitHUDEvent(.clickRipple(point: p3, button: .left, clickCount: 2))
        Thread.sleep(forTimeInterval: 0.14)
        KillSwitchMonitor.shared.emitHUDEvent(.virtualCursorPress(point: p3, windowID: 0, isPressed: false))
        KillSwitchMonitor.shared.emitHUDEvent(
            .statusPill(title: "HUD 视觉演示完成", subtitle: "按下 Option+Esc 可随时急停")
        )
        Thread.sleep(forTimeInterval: 0.35)
        KillSwitchMonitor.shared.emitHUDEvent(.virtualCursorHide)

        return ActionOutcome(
            action: "hud_demo",
            targetDescription: "Visual HUD Trajectory & Ripple Showcase",
            point: p3,
            elapsedMs: Int(Date().timeIntervalSince(startTime) * 1000)
        )
    }
}
