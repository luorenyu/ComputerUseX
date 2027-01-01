import Foundation

public final class OCUCommandExecutor: @unchecked Sendable {
    public static let shared = OCUCommandExecutor()
    public var customHUDDemoHandler: (() throws -> ActionOutcome)? = nil

    private struct CommandTelemetryState {
        let cmdStart: Date
        let initialPid: Int32?
        let initialWid: UInt32?
        var capturedDiff: PostActionDiffResult? = nil
        var capturedMetrics: PerceptionMetrics? = nil
        var capturedFrameMetrics: FrameVerificationMetrics? = nil
    }

    private init() {}

    public func execute(_ rawRequest: IPCRequest, isDaemonContext: Bool = false) -> IPCResponse {
        var request = rawRequest
        if let rawAgent = request.agentName, !rawAgent.isEmpty {
            request.agentName = SessionBillingManager.normalizeAgentDisplayName(rawAgent)
        }
        let sessionKey = ExecutionSessionContext.currentSessionKey
            ?? SessionBillingManager.resolveSessionKey(for: request, resolvedAgentName: request.agentName)
        return ExecutionSessionContext.withSession(
            sessionKey,
            agentName: request.agentName,
            modelName: request.modelName
        ) {
            CommandConcurrencyCoordinator.shared.withLock(for: request, sessionKey: sessionKey) {
                SessionBillingManager.shared.notifyCommandStarting(request: request, sessionKey: sessionKey)
                let startTime = Date()
                let response = executeCore(request, isDaemonContext: isDaemonContext, sessionKey: sessionKey)
                let elapsedMs = Int(Date().timeIntervalSince(startTime) * 1000)
                if response.ok {
                    SessionBillingManager.shared.recordCommandUsage(
                        request: request,
                        response: response,
                        elapsedMs: elapsedMs,
                        sessionKey: sessionKey
                    )
                }
                return response
            }
        }
    }

    private func applyFocusReceipt(_ receipt: FocusReceipt, to response: inout IPCResponse) {
        if var out = response.outcome {
            out.frontmostAppBefore = receipt.frontmostAppBefore
            out.frontmostAppAfter = receipt.frontmostAppAfter
            out.focusStolen = receipt.focusStolen
            out.spaceSwitched = receipt.spaceSwitched
            if var r = out.refusal {
                r.frontmostAppBefore = receipt.frontmostAppBefore
                r.frontmostAppAfter = receipt.frontmostAppAfter
                r.focusStolen = receipt.focusStolen
                r.spaceSwitched = receipt.spaceSwitched
                out.refusal = r
            }
            response.outcome = out
        }
        if var refusal = response.refusal {
            refusal.frontmostAppBefore = receipt.frontmostAppBefore
            refusal.frontmostAppAfter = receipt.frontmostAppAfter
            refusal.focusStolen = receipt.focusStolen
            refusal.spaceSwitched = receipt.spaceSwitched
            response.refusal = refusal
        }
        if var err = response.error, var refusal = err.refusal {
            refusal.frontmostAppBefore = receipt.frontmostAppBefore
            refusal.frontmostAppAfter = receipt.frontmostAppAfter
            refusal.focusStolen = receipt.focusStolen
            refusal.spaceSwitched = receipt.spaceSwitched
            err.refusal = refusal
            response.error = err
        }
    }

    private func executeCore(_ request: IPCRequest, isDaemonContext: Bool = false, sessionKey: String) -> IPCResponse {
        let currentSnap = ElementSnapshotStore.shared.currentSnapshot(forSession: sessionKey)
        let initialPid = currentSnap?.activePid
        let initialWid = request.windowID ?? currentSnap?.windowID
        let preContext = UILearningTelemetry.shared.capturePreContext(
            for: request,
            currentSnapshot: currentSnap
        )
        let focusToken = SpaceFocusMonitor.shared.beginCommandContext(
            request.command,
            targetPid: initialPid,
            targetWindowID: initialWid
        )
        defer { SpaceFocusMonitor.shared.endCommandContext(focusToken) }
        var telemetry = CommandTelemetryState(
            cmdStart: Date(),
            initialPid: initialPid,
            initialWid: initialWid
        )

        return ExecutionSessionContext.withFocusToken(focusToken) {
            do {
                var response = try dispatchCommand(request, isDaemonContext: isDaemonContext, telemetry: &telemetry)
                let receipt = SpaceFocusMonitor.shared.captureReceipt(
                    for: focusToken,
                    targetPid: initialPid,
                    targetWindowID: initialWid
                )
                applyFocusReceipt(receipt, to: &response)
                recordSuccessTelemetry(request: request, preContext: preContext, response: response, telemetry: telemetry, receipt: receipt, sessionKey: sessionKey)
                return response
            } catch let ocuErr as OCUError {
                let receipt = SpaceFocusMonitor.shared.captureReceipt(
                    for: focusToken,
                    targetPid: initialPid,
                    targetWindowID: initialWid
                )
                recordErrorTelemetry(request: request, preContext: preContext, error: ocuErr, cmdStart: telemetry.cmdStart, receipt: receipt, sessionKey: sessionKey)
                var enrichedErr = ocuErr
                if var r = enrichedErr.refusal {
                    r.frontmostAppBefore = receipt.frontmostAppBefore
                    r.frontmostAppAfter = receipt.frontmostAppAfter
                    r.focusStolen = receipt.focusStolen
                    r.spaceSwitched = receipt.spaceSwitched
                    enrichedErr.refusal = r
                }
                let refusedOutcome: ActionOutcome? = enrichedErr.refusalCode.map { rc in
                    ActionOutcome(
                        success: false,
                        action: request.command,
                        targetDescription: request.target ?? request.keys ?? request.app ?? "-",
                        details: enrichedErr.message,
                        elapsedMs: Int(Date().timeIntervalSince(telemetry.cmdStart) * 1000),
                        verificationStatus: .refused,
                        verificationReason: enrichedErr.message,
                        refusalCode: rc,
                        refusal: enrichedErr.refusal,
                        frontmostAppBefore: receipt.frontmostAppBefore,
                        frontmostAppAfter: receipt.frontmostAppAfter,
                        focusStolen: receipt.focusStolen,
                        spaceSwitched: receipt.spaceSwitched
                    )
                }
                var resp = IPCResponse(
                    id: request.id,
                    ok: false,
                    outcome: refusedOutcome,
                    refusal: enrichedErr.refusal,
                    error: enrichedErr
                )
                applyFocusReceipt(receipt, to: &resp)
                return resp
            } catch {
                let receipt = SpaceFocusMonitor.shared.captureReceipt(
                    for: focusToken,
                    targetPid: initialPid,
                    targetWindowID: initialWid
                )
                let wrapped = OCUError(
                    code: .actionFailed,
                    message: error.localizedDescription,
                    recoveryHint: "Run 'cux doctor' to verify permissions and system health."
                )
                recordErrorTelemetry(request: request, preContext: preContext, error: wrapped, cmdStart: telemetry.cmdStart, receipt: receipt, sessionKey: sessionKey)
                return IPCResponse(id: request.id, ok: false, error: wrapped)
            }
        }
    }

    private func recordSuccessTelemetry(
        request: IPCRequest,
        preContext: CommandPreExecutionContext,
        response: IPCResponse,
        telemetry: CommandTelemetryState,
        receipt: FocusReceipt,
        sessionKey: String
    ) {
        let elapsedMs = Int(Date().timeIntervalSince(telemetry.cmdStart) * 1000)
        UILearningTelemetry.shared.recordCommand(
            request: request,
            preContext: preContext,
            snapshotResult: response.snapshot,
            perceptionMetrics: telemetry.capturedMetrics,
            frameVerificationMetrics: telemetry.capturedFrameMetrics,
            outcome: response.outcome,
            postActionDiff: telemetry.capturedDiff,
            error: nil,
            elapsedMs: elapsedMs,
            spaceSwitched: receipt.spaceSwitched,
            focusStolen: receipt.focusStolen,
            sessionKey: sessionKey
        )
    }

    private func recordErrorTelemetry(
        request: IPCRequest,
        preContext: CommandPreExecutionContext,
        error err: OCUError,
        cmdStart: Date,
        receipt: FocusReceipt,
        sessionKey: String
    ) {
        let elapsedMs = Int(Date().timeIntervalSince(cmdStart) * 1000)
        UILearningTelemetry.shared.recordCommand(
            request: request,
            preContext: preContext,
            snapshotResult: nil,
            perceptionMetrics: nil,
            outcome: nil,
            postActionDiff: nil,
            error: err,
            elapsedMs: elapsedMs,
            spaceSwitched: receipt.spaceSwitched,
            focusStolen: receipt.focusStolen,
            sessionKey: sessionKey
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

    private func dispatchCommand(
        _ request: IPCRequest,
        isDaemonContext: Bool,
        telemetry: inout CommandTelemetryState
    ) throws -> IPCResponse {
        switch request.command {
        case "status":
            return handleStatus(request, isDaemonContext: isDaemonContext)
        case "stream_start":
            StreamingSessionManager.shared.start(
                interval: request.timeout ?? 0.1,
                windowID: request.windowID,
                windowOnly: request.windowOnly ?? true
            )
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
            return try handleApps(request)
        case "snapshot":
            return try handleSnapshot(request, telemetry: &telemetry)
        case "query":
            return try handleQuery(request)
        case "click":
            return try handleClick(request, telemetry: &telemetry)
        case "move":
            return try handleMove(request)
        case "type", "type_verified":
            return try handleType(request, telemetry: &telemetry)
        case "batch":
            return try handleBatch(request, isDaemonContext: isDaemonContext)
        case "press":
            return try handlePress(request, telemetry: &telemetry)
        case "scroll":
            return try handleScroll(request, telemetry: &telemetry)
        case "drag":
            return try handleDrag(request)
        case "upload_file", "upload-file":
            return try handleUploadFile(request)
        case "secondary_action", "secondary-action":
            return try handleSecondaryAction(request)
        case "install_mcp", "install-mcp":
            let outcome = try AuditAndSecurityGuard.shared.installMCPConfiguration(
                target: request.target ?? "all",
                binaryPath: request.outputPath
            )
            return IPCResponse(id: request.id, ok: true, outcome: outcome)
        case "audit":
            return handleAudit(request)
        case "allow_app", "allow-app":
            return try handleAppPermission(request, allow: true)
        case "block_app", "block-app":
            return try handleAppPermission(request, allow: false)
        case "browser":
            return try handleBrowser(request)
        case "sandbox":
            return try handleSandbox(request)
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
            return handleBill(request)
        case "config":
            return try handleConfig(request)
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
            return handleInsights(request, cmdStart: telemetry.cmdStart)
        default:
            throw OCUError(
                code: .invalidArguments,
                message: "Unknown command '\(request.command)'.",
                recoveryHint: "Valid commands: status, apps, snapshot, click, move, type, press, scroll, drag, wait, insights, stream_start, stream_stop, stream_status, hud_demo."
            )
        }
    }

    private func handleStatus(_ request: IPCRequest, isDaemonContext: Bool) -> IPCResponse {
        let cfg = AuditAndSecurityGuard.shared.loadConfig()
        var status = PermissionManager.shared.currentStatus(
            daemonConnected: isDaemonContext || UnixSocketIPC.isDaemonReachable(),
            socketPath: UnixSocketIPC.defaultSocketPath
        )
        status.screenLocked = VirtualDisplayManager.shared.isScreenLocked()
        status.activeOperator = SessionBillingManager.shared.detectCurrentOperator(
            explicitAgent: request.agentName,
            explicitModel: request.modelName
        )
        status.pipLayoutMode = cfg.pipLayoutMode
        status.pipWindowWidth = cfg.pipWindowWidth
        return IPCResponse(id: request.id, ok: true, status: status)
    }

    private func handleConfig(_ request: IPCRequest) throws -> IPCResponse {
        var parsedLayout: PiPLayoutMode? = request.pipLayoutMode
        if parsedLayout == nil, let rawRole = request.role?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRole.isEmpty {
            guard let mode = PiPLayoutMode.parse(rawRole) else {
                throw OCUError(
                    code: .invalidArguments,
                    message: "Invalid pip_layout_mode '\(rawRole)'.",
                    recoveryHint: "Use one of: stacked, tabbed, grid2x2."
                )
            }
            parsedLayout = mode
        }
        let requestedWidth = request.pipWindowWidth ?? request.width
        let updatedCfg: OCUSecurityConfig
        if parsedLayout != nil || requestedWidth != nil {
            updatedCfg = AuditAndSecurityGuard.shared.updatePiPSettings(
                layoutMode: parsedLayout,
                windowWidth: requestedWidth,
                emitHUD: true
            )
        } else {
            updatedCfg = AuditAndSecurityGuard.shared.loadConfig()
        }
        let outcome = ActionOutcome(
            action: (parsedLayout != nil || requestedWidth != nil) ? "config_update" : "config_read",
            targetDescription: "pip_layout_mode=\(updatedCfg.pipLayoutMode.rawValue), pip_window_width=\(Int(updatedCfg.pipWindowWidth))",
            details: "config_file=\(AuditAndSecurityGuard.shared.configFileURL.path)",
            elapsedMs: 1
        )
        return IPCResponse(id: request.id, ok: true, outcome: outcome, config: updatedCfg)
    }

    private func handleApps(_ request: IPCRequest) throws -> IPCResponse {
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
            if request.x != nil || request.y != nil || request.width != nil || request.height != nil {
                let outcome = try AppWorkspaceController.shared.setFocusedWindowFrame(
                    appName: appTarget,
                    x: request.x,
                    y: request.y,
                    width: request.width,
                    height: request.height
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
    }

    private func handleSnapshot(_ request: IPCRequest, telemetry: inout CommandTelemetryState) throws -> IPCResponse {
        // DOM-first: for browsers, prefer DOM when `dom=true` or CDP is available;
        // otherwise fall through to AX+OCR so native sheets and rich editors are represented accurately.
        let wantsDOM = (request.dom == true) || (request.dom == nil && CDPBridge.shared.isAvailable)
        if wantsDOM, request.som != true,
           let browserName = request.app, BrowserBridgeController.shared.isBrowserApp(browserName) {
            try AuditAndSecurityGuard.shared.verifyAppAllowed(appName: browserName)
            if var domSnap = BrowserBridgeController.shared.captureDOMSnapshot(appName: browserName, tabFilter: request.windowTitle) {
                telemetry.capturedMetrics = PerceptionMetrics(
                    snapshotId: domSnap.snapshotId,
                    axScanMs: 0,
                    captureMs: 0,
                    ocrMs: 0,
                    somMs: 0,
                    totalMs: Int(Date().timeIntervalSince(telemetry.cmdStart) * 1000),
                    axCount: 0,
                    ocrCount: 0,
                    domCount: domSnap.domCount,
                    imageDeduplicated: false
                )
                if let since = request.since, !since.isEmpty,
                   let baseSnap = try ElementSnapshotStore.shared.previousSnapshot(before: domSnap, matchingSince: since) {
                    let diff = ElementSnapshotStore.computeIncrementalDiff(from: baseSnap, to: domSnap)
                    domSnap.diff = diff
                    ElementSnapshotStore.shared.saveSnapshot(domSnap)
                    AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                        command: "snapshot",
                        app: domSnap.activeApp,
                        windowID: domSnap.windowID,
                        success: true,
                        details: "dom diff(\(baseSnap.snapshotId)->\(domSnap.snapshotId)) +\(diff.added.count) -\(diff.removed.count) ~\(diff.changed.count)",
                        elapsedMs: 0
                    ))
                    return IPCResponse(id: request.id, ok: true, snapshot: domSnap, snapshotDiff: diff)
                }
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
        telemetry.capturedMetrics = ElementSnapshotStore.shared.latestPerceptionMetrics()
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
        if let since = request.since, !since.isEmpty,
           let baseSnap = try ElementSnapshotStore.shared.previousSnapshot(before: snap, matchingSince: since) {
            let diff = ElementSnapshotStore.computeIncrementalDiff(from: baseSnap, to: snap)
            snap.diff = diff
            ElementSnapshotStore.shared.saveSnapshot(snap)
            AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
                command: "snapshot",
                app: snap.activeApp,
                windowID: snap.windowID,
                success: true,
                details: "diff(\(baseSnap.snapshotId)->\(snap.snapshotId)) +\(diff.added.count) -\(diff.removed.count) ~\(diff.changed.count)",
                elapsedMs: 0
            ))
            return IPCResponse(id: request.id, ok: true, snapshot: snap, snapshotDiff: diff)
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
    }

    private func handleQuery(_ request: IPCRequest) throws -> IPCResponse {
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
    }

    private func capturePostActionDiff(request: IPCRequest, telemetry: inout CommandTelemetryState, appendZeroDelta: Bool = false, outcome: inout ActionOutcome) {
        if request.skipPostActionDiff == true {
            return
        }
        if let frameResult = ElementSnapshotStore.shared.computePostActionDiffFrameFirst() {
            telemetry.capturedFrameMetrics = frameResult.metrics
            telemetry.capturedDiff = frameResult.diff
        } else if let diffDetail = ElementSnapshotStore.shared.computePostActionDiffWithDetail() {
            telemetry.capturedDiff = diffDetail
        }
        if let diffDetail = telemetry.capturedDiff {
            if let diff = diffDetail.summary {
                outcome.details = [outcome.details, diff].compactMap { $0 }.joined(separator: " | ")
            }
            if appendZeroDelta && !diffDetail.uiChanged {
                outcome.details = [outcome.details, "zero-delta: no UI change observed"].compactMap { $0 }.joined(separator: " | ")
            }
        }
    }

    private func handleClick(_ request: IPCRequest, telemetry: inout CommandTelemetryState) throws -> IPCResponse {
        let elemRef = request.target.flatMap { (try? ElementSnapshotStore.parseElementReference($0, explicitSnapshotId: request.snapshotId))?.ref }
        let preProbe = PostActionVerifier.captureLightweightProbe(
            pid: telemetry.initialPid,
            windowID: telemetry.initialWid,
            elementRef: elemRef
        )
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
            focus: request.focus ?? false,
            expectedSnapshotId: request.snapshotId,
            expectedNavEpoch: request.expectedNavEpoch
        )
        capturePostActionDiff(request: request, telemetry: &telemetry, appendZeroDelta: true, outcome: &outcome)
        let postProbe = PostActionVerifier.captureLightweightProbe(
            pid: MouseController.shared.lastResolvedTargetContext?.pid ?? telemetry.initialPid,
            windowID: MouseController.shared.lastResolvedTargetContext?.windowID ?? telemetry.initialWid,
            elementRef: elemRef
        )
        let classification = PostActionVerifier.classify(
            action: outcome.action,
            dispatchKind: PostActionVerifier.inferDispatchKind(fromAction: outcome.action, details: outcome.details),
            preState: preProbe,
            postState: postProbe,
            diff: telemetry.capturedDiff,
            frameChanged: telemetry.capturedFrameMetrics?.changed,
            diffDeferred: request.skipPostActionDiff == true
        )
        outcome.verificationStatus = classification.status
        outcome.verificationReason = classification.reason
        outcome.snapshotId = outcome.snapshotId ?? ElementSnapshotStore.shared.currentSnapshot()?.snapshotId
        AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
            command: "click",
            target: outcome.targetDescription,
            point: outcome.point,
            success: true,
            details: outcome.details,
            elapsedMs: outcome.elapsedMs
        ))
        return IPCResponse(id: request.id, ok: true, outcome: outcome)
    }

    private func handleMove(_ request: IPCRequest) throws -> IPCResponse {
        let startTime = Date()
        let destination: ScreenPoint
        let desc: String
        let offsetX = request.dx ?? 0
        let offsetY = request.dy ?? 0
        var targetPid: Int32? = nil
        var badgeLabel: String? = nil
        var targetRect: ScreenRect? = nil
        if let targetRef = request.target, !targetRef.isEmpty {
            let el = try ElementSnapshotStore.shared.resolveTarget(targetRef, expectedSnapshotId: request.snapshotId)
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
            let sk = ExecutionSessionContext.currentSessionKey
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.35) {
                KillSwitchMonitor.shared.emitHUDEvent(
                    .targetHighlight(rect: nil, label: nil, locked: false, windowID: nil, pid: targetPid),
                    sessionKey: sk
                )
            }
        }
        let outcome = ActionOutcome(
            action: "move",
            targetDescription: desc,
            point: destination,
            elapsedMs: Int(Date().timeIntervalSince(startTime) * 1000)
        )
        return IPCResponse(id: request.id, ok: true, outcome: outcome)
    }

    private func handleType(_ request: IPCRequest, telemetry: inout CommandTelemetryState) throws -> IPCResponse {
        let text = request.text ?? ""
        let imagePath = request.outputPath
        guard !text.isEmpty || (imagePath != nil && !imagePath!.isEmpty) else {
            throw OCUError(
                code: .invalidArguments,
                message: "Missing 'text' or '--image' parameter for type command.",
                recoveryHint: "Provide the text string to type or --image <path> to paste an image."
            )
        }
        let elemRef = request.target.flatMap { (try? ElementSnapshotStore.parseElementReference($0, explicitSnapshotId: request.snapshotId))?.ref }
        let preProbe = PostActionVerifier.captureLightweightProbe(
            pid: telemetry.initialPid,
            windowID: telemetry.initialWid,
            elementRef: elemRef
        )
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
            focus: request.focus ?? false,
            expectedSnapshotId: request.snapshotId,
            expectedNavEpoch: request.expectedNavEpoch
        )
        capturePostActionDiff(request: request, telemetry: &telemetry, outcome: &outcome)
        if outcome.verificationStatus == nil {
            let postProbe = PostActionVerifier.captureLightweightProbe(
                pid: MouseController.shared.lastResolvedTargetContext?.pid ?? telemetry.initialPid,
                windowID: MouseController.shared.lastResolvedTargetContext?.windowID ?? telemetry.initialWid,
                elementRef: elemRef
            )
            let classification = PostActionVerifier.classify(
                action: outcome.action,
                dispatchKind: PostActionVerifier.inferDispatchKind(fromAction: outcome.action, details: outcome.details),
                expectedText: text,
                preState: preProbe,
                postState: postProbe,
                diff: telemetry.capturedDiff,
                frameChanged: telemetry.capturedFrameMetrics?.changed,
                diffDeferred: request.skipPostActionDiff == true
            )
            outcome.verificationStatus = classification.status
            outcome.verificationReason = classification.reason
        }
        outcome.snapshotId = outcome.snapshotId ?? ElementSnapshotStore.shared.currentSnapshot()?.snapshotId
        AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
            command: "type",
            target: outcome.targetDescription,
            point: outcome.point,
            success: true,
            details: outcome.details,
            elapsedMs: outcome.elapsedMs
        ))
        return IPCResponse(id: request.id, ok: true, outcome: outcome)
    }

    private func handleBatch(_ request: IPCRequest, isDaemonContext: Bool) throws -> IPCResponse {
        BatchExecutionEngine.shared.execute(request, isDaemonContext: isDaemonContext)
    }

    private func handlePress(_ request: IPCRequest, telemetry: inout CommandTelemetryState) throws -> IPCResponse {
        guard let keys = request.keys, !keys.isEmpty else {
            throw OCUError(
                code: .invalidArguments,
                message: "Missing 'keys' parameter for press command.",
                recoveryHint: "Provide a key or shortcut like 'enter' or 'cmd+c'."
            )
        }
        let preProbe = PostActionVerifier.captureLightweightProbe(pid: telemetry.initialPid, windowID: telemetry.initialWid)
        var outcome = try KeyboardController.shared.pressShortcut(
            keys,
            virtualCursor: request.virtualCursor,
            focus: request.focus ?? false
        )
        capturePostActionDiff(request: request, telemetry: &telemetry, outcome: &outcome)
        let postProbe = PostActionVerifier.captureLightweightProbe(
            pid: MouseController.shared.lastResolvedTargetContext?.pid ?? telemetry.initialPid,
            windowID: MouseController.shared.lastResolvedTargetContext?.windowID ?? telemetry.initialWid
        )
        let classification = PostActionVerifier.classify(
            action: outcome.action,
            dispatchKind: PostActionVerifier.inferDispatchKind(fromAction: outcome.action, details: outcome.details),
            preState: preProbe,
            postState: postProbe,
            diff: telemetry.capturedDiff,
            frameChanged: telemetry.capturedFrameMetrics?.changed,
            diffDeferred: request.skipPostActionDiff == true
        )
        outcome.verificationStatus = classification.status
        outcome.verificationReason = classification.reason
        outcome.snapshotId = ElementSnapshotStore.shared.currentSnapshot()?.snapshotId
        AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
            command: "press",
            target: keys,
            success: true,
            details: outcome.details,
            elapsedMs: outcome.elapsedMs
        ))
        return IPCResponse(id: request.id, ok: true, outcome: outcome)
    }

    private func handleScroll(_ request: IPCRequest, telemetry: inout CommandTelemetryState) throws -> IPCResponse {
        let preProbe = PostActionVerifier.captureLightweightProbe(pid: telemetry.initialPid, windowID: telemetry.initialWid)
        var outcome = try MouseController.shared.scroll(
            dx: request.dx ?? 0,
            dy: request.dy ?? -240,
            target: request.target,
            x: request.x,
            y: request.y,
            to: request.text,
            focus: request.focus ?? false,
            expectedSnapshotId: request.snapshotId
        )
        capturePostActionDiff(request: request, telemetry: &telemetry, outcome: &outcome)
        let postProbe = PostActionVerifier.captureLightweightProbe(
            pid: MouseController.shared.lastResolvedTargetContext?.pid ?? telemetry.initialPid,
            windowID: MouseController.shared.lastResolvedTargetContext?.windowID ?? telemetry.initialWid
        )
        let classification = PostActionVerifier.classify(
            action: outcome.action,
            dispatchKind: PostActionVerifier.inferDispatchKind(fromAction: outcome.action, details: outcome.details),
            preState: preProbe,
            postState: postProbe,
            diff: telemetry.capturedDiff,
            frameChanged: telemetry.capturedFrameMetrics?.changed,
            diffDeferred: request.skipPostActionDiff == true
        )
        outcome.verificationStatus = classification.status
        outcome.verificationReason = classification.reason
        outcome.snapshotId = ElementSnapshotStore.shared.currentSnapshot()?.snapshotId
        AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
            command: "scroll",
            target: outcome.targetDescription,
            point: outcome.point,
            success: true,
            details: outcome.details,
            elapsedMs: outcome.elapsedMs
        ))
        return IPCResponse(id: request.id, ok: true, outcome: outcome)
    }

    private func handleDrag(_ request: IPCRequest) throws -> IPCResponse {
        let startPt: ScreenPoint
        let endPt: ScreenPoint
        if let fromRef = request.target, !fromRef.isEmpty {
            startPt = try ElementSnapshotStore.shared.resolveTarget(fromRef, expectedSnapshotId: request.snapshotId).centerPoint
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
            endPt = try ElementSnapshotStore.shared.resolveTarget(toRef, expectedSnapshotId: request.snapshotId).centerPoint
        } else if let tx = request.toX, let ty = request.toY {
            endPt = ScreenPoint(x: tx, y: ty)
        } else {
            throw OCUError(
                code: .invalidArguments,
                message: "Drag requires destination (--to @e2) or (--to-x, --to-y).",
                recoveryHint: "Specify destination coordinates or element reference."
            )
        }

        var outcome = try MouseController.shared.drag(
            from: startPt,
            to: endPt,
            duration: request.timeout ?? 0.30,
            focus: request.focus ?? false
        )
        let dragClassification = PostActionVerifier.classify(
            action: outcome.action,
            dispatchKind: PostActionVerifier.inferDispatchKind(fromAction: outcome.action, details: outcome.details),
            preState: nil,
            postState: nil
        )
        outcome.verificationStatus = dragClassification.status
        outcome.verificationReason = dragClassification.reason
        outcome.snapshotId = ElementSnapshotStore.shared.currentSnapshot()?.snapshotId
        AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
            command: "drag",
            target: outcome.targetDescription,
            point: outcome.point,
            success: true,
            details: outcome.details,
            elapsedMs: outcome.elapsedMs
        ))
        return IPCResponse(id: request.id, ok: true, outcome: outcome)
    }

    private func handleUploadFile(_ request: IPCRequest) throws -> IPCResponse {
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
    }

    private func handleSecondaryAction(_ request: IPCRequest) throws -> IPCResponse {
        guard let targetRef = request.target, !targetRef.isEmpty else {
            throw OCUError(
                code: .invalidArguments,
                message: "secondary-action requires a target element (@e1).",
                recoveryHint: "Pass --target @e1 --action AXShowMenu."
            )
        }
        let el = try ElementSnapshotStore.shared.resolveTarget(targetRef, expectedSnapshotId: request.snapshotId)
        let actionName = request.text ?? "AXShowMenu"
        let preProbe = PostActionVerifier.captureLightweightProbe(pid: el.pid, windowID: el.windowID, elementRef: el.ref)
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
            AXScanner.shared.performSecondaryAction(ref: el.ref, actionName: actionName, pid: el.pid)
        }
        guard ok else {
            throw OCUError(
                code: .actionFailed,
                message: "Secondary action '\(actionName)' failed on \(el.ref) [\(el.label)].",
                recoveryHint: "Try right-clicking via 'cux click --target \(el.ref) --right'."
            )
        }
        let postProbe = PostActionVerifier.captureLightweightProbe(pid: el.pid, windowID: el.windowID, elementRef: el.ref)
        let secClass = PostActionVerifier.classify(
            action: "secondary_action",
            dispatchKind: .nativeAX,
            preState: preProbe,
            postState: postProbe
        )
        let outcome = ActionOutcome(
            action: "secondary_action",
            targetDescription: "\(el.ref) [\(el.label)]",
            point: el.centerPoint,
            details: "action=\(actionName)",
            elapsedMs: 12,
            verificationStatus: secClass.status,
            verificationReason: secClass.reason,
            snapshotId: ElementSnapshotStore.shared.currentSnapshot()?.snapshotId
        )
        return IPCResponse(id: request.id, ok: true, outcome: outcome)
    }

    private func handleAudit(_ request: IPCRequest) -> IPCResponse {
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
    }

    private func handleAppPermission(_ request: IPCRequest, allow: Bool) throws -> IPCResponse {
        guard let appName = request.app ?? request.target ?? request.text, !appName.isEmpty else {
            throw OCUError(
                code: .invalidArguments,
                message: "\(allow ? "allow-app" : "block-app") requires an application name.",
                recoveryHint: "Pass --app <AppName>."
            )
        }
        let outcome = AuditAndSecurityGuard.shared.updateAppPermission(appName: appName, allow: allow)
        return IPCResponse(id: request.id, ok: true, outcome: outcome)
    }

    private func handleBrowser(_ request: IPCRequest) throws -> IPCResponse {
        let subAction = (request.role ?? "tabs").lowercased()
        switch subAction {
        case "tabs", "list":
            var tabs = try BrowserBridgeController.shared.listTabs(
                browser: request.app,
                requireCDP: request.requireCDP ?? false
            )
            var truncatedNote = ""
            if let f = request.windowTitle, !f.isEmpty {
                tabs = tabs.filter { $0.title.localizedCaseInsensitiveContains(f) || $0.url.localizedCaseInsensitiveContains(f) }
            } else if tabs.count > 40 {
                truncatedNote = "\n… +\(tabs.count - 40) more tabs hidden; narrow with --tab <title/url substring>"
                tabs = Array(tabs.prefix(40))
            }
            let summaryLines = tabs.map { t in
                let ep = t.navEpoch.map { " [epoch:\($0)]" } ?? ""
                return "\(t.isActive ? "★" : " ") [Win \(t.windowIndex) Tab \(t.tabIndex)]\(ep) \(t.title.prefix(80)) — \(t.url.prefix(120))"
            } + (truncatedNote.isEmpty ? [] : [truncatedNote])
            let out = ActionOutcome(
                action: "browser_tabs",
                targetDescription: "\(tabs.count) open tab(s) in \(BrowserBridgeController.shared.resolveBrowserAppName(preferred: request.app))",
                details: summaryLines.joined(separator: "\n"),
                elapsedMs: 15,
                navEpoch: tabs.first(where: \.isActive)?.navEpoch ?? tabs.first?.navEpoch
            )
            return IPCResponse(
                id: request.id,
                ok: true,
                outcome: out,
                browserTabs: tabs,
                navEpoch: out.navEpoch
            )
        case "navigate", "open":
            guard let url = request.text ?? request.target, !url.isEmpty else {
                throw OCUError(code: .invalidArguments, message: "browser navigate requires a URL.", recoveryHint: "Pass --url https://example.com")
            }
            let out = try BrowserBridgeController.shared.navigateURL(
                url,
                browser: request.app,
                newTab: request.launch ?? true,
                expectedNavEpoch: request.expectedNavEpoch,
                requireCDP: request.requireCDP ?? false
            )
            return IPCResponse(id: request.id, ok: true, outcome: out, navEpoch: out.navEpoch)
        case "eval", "js":
            guard let js = request.text ?? request.target, !js.isEmpty else {
                throw OCUError(code: .invalidArguments, message: "browser eval requires JavaScript code.", recoveryHint: "Pass --eval 'document.title'")
            }
            let out = try BrowserBridgeController.shared.evaluateJavaScript(
                js,
                browser: request.app,
                tabFilter: request.windowTitle,
                expectedNavEpoch: request.expectedNavEpoch,
                requireCDP: request.requireCDP ?? false
            )
            return IPCResponse(id: request.id, ok: true, outcome: out, navEpoch: out.navEpoch)
        case "click":
            guard let sel = request.target ?? request.text, !sel.isEmpty else {
                throw OCUError(code: .invalidArguments, message: "browser click requires a CSS selector or text.", recoveryHint: "Pass --selector 'button.submit'")
            }
            let out = try BrowserBridgeController.shared.clickDOMSelector(
                sel,
                browser: request.app,
                tabFilter: request.windowTitle,
                expectedNavEpoch: request.expectedNavEpoch,
                requireCDP: request.requireCDP ?? false
            )
            return IPCResponse(id: request.id, ok: true, outcome: out, navEpoch: out.navEpoch)
        case "debug", "launch-debug":
            let out = try BrowserBridgeController.shared.launchDebugBrowser(browser: request.app)
            return IPCResponse(id: request.id, ok: true, outcome: out)
        case "grant":
            let ttl = request.ttlSeconds ?? (request.text.flatMap { BrowserDebugGrantManager.parseTTLSeconds($0) }) ?? BrowserDebugGrantManager.defaultTTLSeconds
            let browsers = request.app.map { [$0] }
            let grant = CDPBridge.shared.grantManager.grant(
                ttlSeconds: ttl,
                browsers: browsers,
                grantedBy: request.agentName ?? "cli/mcp"
            )
            let out = ActionOutcome(
                action: "browser_grant",
                targetDescription: "Granted browser debug access (\(ttl)s)",
                details: grant.message,
                elapsedMs: 1
            )
            return IPCResponse(id: request.id, ok: true, outcome: out, browserGrant: grant)
        case "revoke":
            let grant = CDPBridge.shared.grantManager.revoke()
            let out = ActionOutcome(
                action: "browser_revoke",
                targetDescription: "Revoked browser debug access",
                details: grant.message,
                elapsedMs: 1
            )
            return IPCResponse(id: request.id, ok: true, outcome: out, browserGrant: grant)
        case "auth_status", "auth-status", "grant_status", "grant-status":
            let grant = CDPBridge.shared.grantManager.status(forBrowser: request.app)
            let out = ActionOutcome(
                action: "browser_auth_status",
                targetDescription: "grant=\(grant.state.rawValue)",
                details: grant.message,
                elapsedMs: 1
            )
            return IPCResponse(id: request.id, ok: true, outcome: out, browserGrant: grant)
        case "status":
            let grant = CDPBridge.shared.grantManager.status(forBrowser: request.app)
            let out = ActionOutcome(
                action: "browser_status",
                targetDescription: "transport",
                details: BrowserBridgeController.shared.transportStatus(browser: request.app),
                elapsedMs: 0
            )
            return IPCResponse(id: request.id, ok: true, outcome: out, browserGrant: grant)
        case "dom", "snapshot":
            let out = try BrowserBridgeController.shared.extractDOMSummary(
                browser: request.app,
                tabFilter: request.windowTitle,
                requireCDP: request.requireCDP ?? false
            )
            return IPCResponse(id: request.id, ok: true, outcome: out, navEpoch: out.navEpoch)
        default:
            let tabs = try BrowserBridgeController.shared.listTabs(browser: request.app)
            return IPCResponse(id: request.id, ok: true, browserTabs: tabs)
        }
    }

    private func handleSandbox(_ request: IPCRequest) throws -> IPCResponse {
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
    }

    private func handleBill(_ request: IPCRequest) -> IPCResponse {
        let sk = ExecutionSessionContext.currentSessionKey ?? SessionBillingManager.resolveSessionKey(for: request, resolvedAgentName: request.agentName)
        if request.submit == true || request.command == "session_finish" {
            if let finalized = SessionBillingManager.shared.finalizeSessionIfActive(sessionKey: sk, agentName: request.agentName) {
                return IPCResponse(id: request.id, ok: true, bill: finalized)
            } else if let latest = SessionBillingManager.shared.currentOrLatestBill(sessionKey: sk, agentName: request.agentName) {
                KillSwitchMonitor.shared.emitHUDEvent(.sessionBillCompleted(latest), sessionKey: sk)
                return IPCResponse(id: request.id, ok: true, bill: latest)
            }
        }
        if request.command == "bills" {
            let recent = SessionBillingManager.shared.recentBills(limit: request.clickCount ?? 10)
            return IPCResponse(id: request.id, ok: true, bill: recent.last, bills: recent)
        }
        if let current = SessionBillingManager.shared.currentOrLatestBill(sessionKey: sk, agentName: request.agentName) {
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
    }

    private func handleInsights(_ request: IPCRequest, cmdStart: Date) -> IPCResponse {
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
