import XCTest
import CoreGraphics
@testable import OCUCore

final class MultiAgentAndUXHardeningTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cux-multiagent-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        KillSwitchMonitor.shared.setHUDHandler { _ in }
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeElement(
        _ ref: String,
        label: String,
        role: String = "button",
        app: String = "Calculator",
        pid: Int32 = 100,
        windowID: UInt32 = 500
    ) -> UIElementRef {
        UIElementRef(
            ref: ref,
            source: .ax,
            role: role,
            label: label,
            frame: ScreenRect(x: 20, y: 20, width: 60, height: 32),
            appName: app,
            pid: pid,
            windowID: windowID,
            windowTitle: app
        )
    }

    private func makeSnapshot(
        id: String,
        version: Int,
        app: String,
        pid: Int32,
        windowID: UInt32,
        elements: [UIElementRef]
    ) -> SnapshotResult {
        SnapshotResult(
            snapshotId: id,
            snapshotVersion: version,
            timestamp: ISO8601DateFormatter().string(from: Date()),
            activeApp: app,
            activePid: pid,
            windowID: windowID,
            windowTitle: app,
            screenBounds: ScreenRect(x: 0, y: 0, width: 640, height: 480),
            scaleFactor: 2.0,
            axCount: elements.count,
            ocrCount: 0,
            elements: elements
        )
    }

    // MARK: - Module A1: Agent Normalization, Model Non-Leakage & Unified Batch Bill

    func testAgentNormalizationAndZeroArgonLeakage() {
        XCTAssertEqual(SessionBillingManager.normalizeAgentDisplayName("dsh"), "dsh")
        XCTAssertEqual(SessionBillingManager.normalizeAgentDisplayName("dsh-mcp-client"), "dsh")
        XCTAssertEqual(SessionBillingManager.normalizeAgentDisplayName("DSH-Agent"), "dsh")
        XCTAssertEqual(SessionBillingManager.normalizeAgentDisplayName("deepseek harness"), "dsh")
        XCTAssertEqual(SessionBillingManager.normalizeAgentDisplayName("Antigravity"), "Antigravity")

        XCTAssertFalse(SessionBillingManager.isModelCompatibleWithAgent(model: "Gemini 4 Argon Medium", agent: "dsh"))
        XCTAssertFalse(SessionBillingManager.isModelCompatibleWithAgent(model: "Gemini 4 Argon Medium", agent: "OpenAI Codex"))
        XCTAssertTrue(SessionBillingManager.isModelCompatibleWithAgent(model: "Gemini 4 Argon Medium", agent: "Antigravity"))
        XCTAssertTrue(SessionBillingManager.isModelCompatibleWithAgent(model: "deepseek-reasoner", agent: "dsh"))

        XCTAssertEqual(SessionBillingManager.inferModelForAgent("dsh", ancestryText: "dsh"), "")
        XCTAssertEqual(SessionBillingManager.inferModelForAgent("SomeCustomAgent", ancestryText: "custom"), "")
        XCTAssertEqual(SessionBillingManager.inferModelForAgent("Antigravity", ancestryText: "antigravity"), "Gemini 4 Argon Medium")

        let billing = SessionBillingManager(baseDirectory: tempDir)
        let agyOp = billing.detectCurrentOperator(explicitAgent: "Antigravity", explicitModel: "Gemini 4 Argon Medium")
        XCTAssertEqual(agyOp.agentName, "Antigravity")
        XCTAssertEqual(agyOp.modelName, "Gemini 4 Argon Medium")

        // Persisted Antigravity model must NOT pollute dsh or unknown agents!
        let dshOp = billing.detectCurrentOperator(explicitAgent: "dsh-mcp-client", explicitModel: nil)
        XCTAssertEqual(dshOp.agentName, "dsh")
        XCTAssertNotEqual(dshOp.modelName, "Gemini 4 Argon Medium")
        XCTAssertFalse(dshOp.modelName.lowercased().contains("argon"))

        // Reloading from disk must preserve per-agent separation.
        let reloaded = SessionBillingManager(baseDirectory: tempDir)
        let reloadedDsh = reloaded.detectCurrentOperator(explicitAgent: "dsh", explicitModel: nil)
        XCTAssertEqual(reloadedDsh.agentName, "dsh")
        XCTAssertFalse(reloadedDsh.modelName.lowercased().contains("argon"))
        let reloadedAgy = reloaded.detectCurrentOperator(explicitAgent: "Antigravity", explicitModel: nil)
        XCTAssertEqual(reloadedAgy.modelName, "Gemini 4 Argon Medium")
    }

    func testMCPAndBatchPropagateNormalizedAgentAndModelIntoSingleBill() {
        let billing = SessionBillingManager(baseDirectory: tempDir)
        let built = MCPServer.shared.buildIPCRequest(
            for: "cux_batch",
            arguments: [
                "agent": "dsh-mcp-client",
                "model": "deepseek-v3",
                "session_id": "sess-batch-1",
                "steps": [
                    ["command": "click", "target": "@e1"],
                    ["command": "press", "keys": "enter"]
                ]
            ]
        )
        XCTAssertEqual(built.agentName, "dsh")
        XCTAssertEqual(built.modelName, "deepseek-v3")
        XCTAssertEqual(built.sessionId, "sess-batch-1")
        XCTAssertEqual(built.steps?.count, 2)
        for step in built.steps ?? [] {
            XCTAssertEqual(step.agentName, "dsh")
            XCTAssertEqual(step.modelName, "deepseek-v3")
            XCTAssertEqual(step.sessionId, "sess-batch-1")
        }

        // Mixed `dsh` and `dsh-mcp-client` calls merge into ONE single bill.
        let req1 = IPCRequest(command: "click", target: "@e1", agentName: "dsh", modelName: "deepseek-v3")
        let req2 = IPCRequest(command: "click", target: "@e2", agentName: "dsh-mcp-client", modelName: "deepseek-v3")
        billing.notifyCommandStarting(request: req1)
        billing.recordCommandUsage(request: req1, response: IPCResponse(id: req1.id, ok: true, outcome: ActionOutcome(action: "click", targetDescription: "4")), elapsedMs: 25)
        billing.notifyCommandStarting(request: req2)
        billing.recordCommandUsage(request: req2, response: IPCResponse(id: req2.id, ok: true, outcome: ActionOutcome(action: "click", targetDescription: "4")), elapsedMs: 30)

        XCTAssertEqual(billing.activeSessionKeys(), ["agent:dsh"])
        let bill = billing.finalizeSessionIfActive(agentName: "dsh")
        XCTAssertNotNil(bill)
        XCTAssertEqual(bill?.agentName, "dsh")
        XCTAssertEqual(bill?.modelName, "deepseek-v3")
        XCTAssertEqual(bill?.actionCount, 2)
        XCTAssertEqual(billing.recentBills(limit: 10).count, 1)
    }

    // MARK: - Module A2: Batch Skips Redundant Mid-Batch AX Diffs

    func testBatchSkipsIntermediateDiffWhenTrailingDiffEnabledAndNoStopOnNoop() {
        let store = ElementSnapshotStore(storageDirectory: tempDir)
        let snap = makeSnapshot(id: "s1", version: 1, app: "Calculator", pid: 100, windowID: 500, elements: [makeElement("@e1", label: "4")])
        store.saveSnapshot(snap)

        let engine = BatchExecutionEngine(snapshotStore: store)
        engine.baselineSnapshotProvider = { _ in snap }
        engine.postBatchSnapshotProvider = { _ in snap }
        engine.environmentBaselineProvider = { _ in BatchEnvironmentBaseline(frontmostPid: 1, targetPid: 100, targetWindowID: 500) }
        engine.interruptionDetector = { _, _ in .none }

        var capturedSkipFlags: [Bool?] = []
        engine.stepExecutor = { step, _ in
            capturedSkipFlags.append(step.skipPostActionDiff)
            return IPCResponse(id: step.id, ok: true, outcome: ActionOutcome(action: step.command, targetDescription: "4", verificationStatus: .delivered))
        }

        // Case 1: trailing_diff: true, stop_on_noop: false -> intermediate steps skip AX diff
        capturedSkipFlags.removeAll()
        let respFast = engine.execute(IPCRequest(
            command: "batch",
            stopOnNoop: false,
            trailingDiff: true,
            agentName: "dsh-mcp-client",
            modelName: "deepseek-v3",
            steps: [
                IPCRequest(command: "click", target: "s1:@e1"),
                IPCRequest(command: "click", target: "s1:@e1")
            ]
        ))
        XCTAssertTrue(respFast.ok)
        XCTAssertEqual(capturedSkipFlags, [true, true])

        // Case 2: stop_on_noop: true -> intermediate steps keep AX diff enabled
        capturedSkipFlags.removeAll()
        let respNoopCheck = engine.execute(IPCRequest(
            command: "batch",
            stopOnNoop: true,
            trailingDiff: true,
            steps: [
                IPCRequest(command: "click", target: "s1:@e1"),
                IPCRequest(command: "click", target: "s1:@e1")
            ]
        ))
        XCTAssertTrue(respNoopCheck.ok)
        XCTAssertEqual(capturedSkipFlags, [false, false])

        // Case 3: trailing_diff: false -> intermediate steps keep AX diff enabled
        capturedSkipFlags.removeAll()
        let respNoTrailing = engine.execute(IPCRequest(
            command: "batch",
            stopOnNoop: false,
            trailingDiff: false,
            steps: [
                IPCRequest(command: "click", target: "s1:@e1")
            ]
        ))
        XCTAssertTrue(respNoTrailing.ok)
        XCTAssertEqual(capturedSkipFlags, [false])

        // Deferred classification must return .delivered, not .suspectedNoop
        let pre = LightweightProbeState(appName: "Calc", pid: 1, windowID: 2, windowTitle: "Calc", probeSucceeded: true)
        let deferred = PostActionVerifier.classify(
            action: "click(ax-native)",
            dispatchKind: .nativeAX,
            preState: pre,
            postState: pre,
            diff: nil,
            frameChanged: nil,
            diffDeferred: true
        )
        XCTAssertEqual(deferred.status, .delivered)
    }

    // MARK: - Module A3: Focus Receipt Fields on RefusalDetails & ActionOutcome

    func testRefusalAndOutcomeExposeFocusReceiptFields() throws {
        let refusal = RefusalDetails(
            refusalCode: .focusRequired,
            reason: "Blocked",
            suggestion: "Use native action",
            requiresFocus: true,
            frontmostAppBefore: "Finder(10)",
            frontmostAppAfter: "Finder(10)",
            focusStolen: false,
            spaceSwitched: false
        )
        let rData = try JSONEncoder().encode(refusal)
        let rJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: rData) as? [String: Any])
        XCTAssertEqual(rJSON["frontmost_app_before"] as? String, "Finder(10)")
        XCTAssertEqual(rJSON["frontmost_app_after"] as? String, "Finder(10)")
        XCTAssertEqual(rJSON["focus_stolen"] as? Bool, false)
        XCTAssertEqual(rJSON["space_switched"] as? Bool, false)
        XCTAssertEqual(try JSONDecoder().decode(RefusalDetails.self, from: rData), refusal)

        let outcome = ActionOutcome(
            success: false,
            action: "press",
            targetDescription: "cmd+l",
            verificationStatus: .refused,
            refusalCode: .focusRequired,
            refusal: refusal,
            frontmostAppBefore: "Finder(10)",
            frontmostAppAfter: "Finder(10)",
            focusStolen: false,
            spaceSwitched: false
        )
        let oData = try JSONEncoder().encode(outcome)
        let oJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: oData) as? [String: Any])
        XCTAssertEqual(oJSON["frontmost_app_before"] as? String, "Finder(10)")
        XCTAssertEqual(oJSON["frontmost_app_after"] as? String, "Finder(10)")
        XCTAssertEqual(oJSON["focus_stolen"] as? Bool, false)
        XCTAssertEqual(oJSON["space_switched"] as? Bool, false)

        // Live executor refusal must populate focus receipt fields automatically.
        let resp = OCUCommandExecutor.shared.execute(IPCRequest(command: "press", keys: "cmd+l", focus: false))
        XCTAssertFalse(resp.ok)
        XCTAssertEqual(resp.refusal?.refusalCode, .focusRequired)
        XCTAssertNotNil(resp.refusal?.frontmostAppBefore)
        XCTAssertNotNil(resp.refusal?.frontmostAppAfter)
        XCTAssertEqual(resp.refusal?.focusStolen, false)
        XCTAssertEqual(resp.refusal?.spaceSwitched, false)
        XCTAssertEqual(resp.outcome?.frontmostAppBefore, resp.refusal?.frontmostAppBefore)
        XCTAssertEqual(resp.outcome?.frontmostAppAfter, resp.refusal?.frontmostAppAfter)
        XCTAssertEqual(resp.outcome?.focusStolen, false)
        XCTAssertEqual(resp.outcome?.spaceSwitched, false)
    }

    // MARK: - Module A4: Versioned Ref Parsing, Repeated Target Retry Filter & Session Isolation

    func testTelemetryVersionedRefAndRepeatedTargetRetryFiltering() {
        let telemetry = UILearningTelemetry(baseDirectory: tempDir)
        let btn4 = makeElement("@e38", label: "4", app: "Calculator", pid: 400, windowID: 900)
        let snap = makeSnapshot(id: "s1", version: 1, app: "Calculator", pid: 400, windowID: 900, elements: [btn4])

        let clickReq = IPCRequest(command: "click", target: "s1:@e38", agentName: "dsh", sessionId: "calc-a")
        let preCtx = telemetry.capturePreContext(for: clickReq, currentSnapshot: snap)
        XCTAssertEqual(preCtx.targetRef, "@e38")
        XCTAssertEqual(preCtx.targetRole, "button")
        XCTAssertEqual(preCtx.targetLabel, "4")

        // Pressing "4" twice with real UI change (entering "144") MUST NOT trigger repeated_target_retry!
        let changedDiff = PostActionDiffResult(
            summary: "changed: ~@e1[Display]='144'",
            afterAppName: "Calculator",
            afterWindowTitle: "Calculator",
            afterScreenSignature: "scr_calc",
            afterScreenSummary: "Calculator | 4",
            addedCount: 0,
            changedCount: 1,
            removedCount: 0,
            focusedDescription: nil,
            addedElementSamples: []
        )
        let noopDiff = PostActionDiffResult(
            summary: nil,
            afterAppName: "Calculator",
            afterWindowTitle: "Calculator",
            afterScreenSignature: preCtx.screenSignature,
            afterScreenSummary: preCtx.screenSummary,
            addedCount: 0,
            changedCount: 0,
            removedCount: 0,
            focusedDescription: nil,
            addedElementSamples: []
        )
        telemetry.recordCommand(
            request: clickReq,
            preContext: preCtx,
            snapshotResult: nil,
            perceptionMetrics: nil,
            outcome: ActionOutcome(action: "click(ax-native)", targetDescription: "s1:@e38 [button: 4]"),
            postActionDiff: changedDiff,
            error: nil,
            elapsedMs: 40,
            spaceSwitched: false,
            focusStolen: false,
            sessionKey: "sid:calc-a"
        )
        telemetry.recordCommand(
            request: clickReq,
            preContext: preCtx,
            snapshotResult: nil,
            perceptionMetrics: nil,
            outcome: ActionOutcome(action: "click(ax-native)", targetDescription: "s1:@e38 [button: 4]"),
            postActionDiff: changedDiff,
            error: nil,
            elapsedMs: 42,
            spaceSwitched: false,
            focusStolen: false,
            sessionKey: "sid:calc-a"
        )

        var events = telemetry.recentTelemetryEvents(limit: 10)
        XCTAssertEqual(events.count, 2)
        XCTAssertFalse(events[1].optimizationHints.contains(where: { $0.hasPrefix("repeated_target_retry") }))
        XCTAssertEqual(events[1].repeatedTargetStreak, 0)

        // Two consecutive NO-OP presses in session calc-a trigger repeated_target_retry(x2).
        // An interleaved press in session calc-b must NOT disrupt calc-a's counter.
        telemetry.recordCommand(
            request: clickReq,
            preContext: preCtx,
            snapshotResult: nil,
            perceptionMetrics: nil,
            outcome: ActionOutcome(action: "click(ax-native)", targetDescription: "s1:@e38 [button: 4]"),
            postActionDiff: noopDiff,
            error: nil,
            elapsedMs: 40,
            spaceSwitched: false,
            focusStolen: false,
            sessionKey: "sid:calc-a"
        )
        let otherReq = IPCRequest(command: "click", target: "s1:@e38", agentName: "Codex", sessionId: "calc-b")
        telemetry.recordCommand(
            request: otherReq,
            preContext: preCtx,
            snapshotResult: nil,
            perceptionMetrics: nil,
            outcome: ActionOutcome(action: "click(ax-native)", targetDescription: "s1:@e38 [button: 4]"),
            postActionDiff: changedDiff,
            error: nil,
            elapsedMs: 30,
            spaceSwitched: false,
            focusStolen: false,
            sessionKey: "sid:calc-b"
        )
        telemetry.recordCommand(
            request: clickReq,
            preContext: preCtx,
            snapshotResult: nil,
            perceptionMetrics: nil,
            outcome: ActionOutcome(action: "click(ax-native)", targetDescription: "s1:@e38 [button: 4]"),
            postActionDiff: noopDiff,
            error: nil,
            elapsedMs: 40,
            spaceSwitched: false,
            focusStolen: false,
            sessionKey: "sid:calc-a"
        )

        events = telemetry.recentTelemetryEvents(limit: 10)
        XCTAssertEqual(events.count, 5)
        XCTAssertTrue(events[4].optimizationHints.contains("repeated_target_retry(x2)"))
        XCTAssertEqual(events[3].repeatedTargetStreak, 0)
    }

    // MARK: - Module A5: Partial Window Move/Resize Geometry & Flag Parsing

    func testAppsFrameFlagParsingAndPartialFrameMerging() {
        let current = ScreenRect(x: 100, y: 120, width: 600, height: 400)
        XCTAssertEqual(
            AppWorkspaceController.resolveUpdatedWindowFrame(current: current, x: 24, y: 80, width: nil, height: nil),
            ScreenRect(x: 24, y: 80, width: 600, height: 400)
        )
        XCTAssertEqual(
            AppWorkspaceController.resolveUpdatedWindowFrame(current: current, x: nil, y: nil, width: 800, height: 500),
            ScreenRect(x: 100, y: 120, width: 800, height: 500)
        )
        XCTAssertEqual(
            AppWorkspaceController.resolveUpdatedWindowFrame(current: current, x: 50, y: nil, width: nil, height: 320),
            ScreenRect(x: 50, y: 120, width: 600, height: 320)
        )

        let parsedXY = AppWorkspaceController.parseAppsFrameFlags(resizeFlag: nil, xFlag: "24", yFlag: "80", widthFlag: nil, heightFlag: nil)
        XCTAssertEqual(parsedXY.x, 24)
        XCTAssertEqual(parsedXY.y, 80)
        XCTAssertNil(parsedXY.width)
        XCTAssertNil(parsedXY.height)

        let parsedOverride = AppWorkspaceController.parseAppsFrameFlags(resizeFlag: "1,2,300,400", xFlag: "99", yFlag: nil, widthFlag: nil, heightFlag: "555")
        XCTAssertEqual(parsedOverride.x, 99)
        XCTAssertEqual(parsedOverride.y, 2)
        XCTAssertEqual(parsedOverride.width, 300)
        XCTAssertEqual(parsedOverride.height, 555)

        // Calling apps executor with partial (x, y) routes into setFocusedWindowFrame (window resize error), NOT launch_app.
        let resp = OCUCommandExecutor.shared.execute(IPCRequest(command: "apps", app: "__NoSuchTestApp__", x: 24, y: 80))
        XCTAssertFalse(resp.ok)
        XCTAssertEqual(resp.error?.code, .appNotFound)
        XCTAssertTrue(resp.error?.message.contains("window resize") == true)
    }

    // MARK: - Module C: TipKit Transparent Padding Trimming & Fitted Rect Mapping

    func testTrimTransparentPaddingStripsTipKitOverhangAndMapsBounds() throws {
        // Synthetic 200x120 window mimicking macOS Calculator:
        // main body occupies x=[0..159], y=[24..119] (top-left coordinates)
        // small opaque TipKit bubble protrudes at x=[128..199], y=[0..23]
        let width = 200
        let height = 120
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        func fillRect(x0: Int, y0: Int, x1: Int, y1: Int) {
            for y in y0...y1 {
                for x in x0...x1 {
                    let idx = y * bytesPerRow + x * 4
                    buffer[idx] = 40
                    buffer[idx + 1] = 42
                    buffer[idx + 2] = 48
                    buffer[idx + 3] = 255
                }
            }
        }
        // Main calculator body (dense, ~80% width, ~80% height)
        fillRect(x0: 0, y0: 24, x1: 159, y1: 119)
        // Top-right protruding TipKit popover (~20% top strip, right overhang to x=199)
        fillRect(x0: 128, y0: 0, x1: 199, y1: 23)

        let provider = try XCTUnwrap(CGDataProvider(data: Data(buffer) as CFData))
        let img = try XCTUnwrap(CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        ))
        let origBounds = ScreenRect(x: 400, y: 300, width: 200, height: 120)
        let trimmed = ScreenCaptureService.trimTransparentPadding(img, originalBounds: origBounds)
        XCTAssertEqual(trimmed.image.width, 160)
        XCTAssertEqual(trimmed.image.height, 96)
        XCTAssertEqual(trimmed.contentBounds.x, 400, accuracy: 0.5)
        XCTAssertEqual(trimmed.contentBounds.y, 324, accuracy: 0.5)
        XCTAssertEqual(trimmed.contentBounds.width, 160, accuracy: 0.5)
        XCTAssertEqual(trimmed.contentBounds.height, 96, accuracy: 0.5)

        // Centered aspect-fit mapping check
        let fitted = PiPLayoutGeometry.computeAspectFittedRect(
            contentSize: CGSize(width: 160, height: 96),
            in: CGSize(width: 300, height: 300)
        )
        XCTAssertEqual(fitted.width, 300, accuracy: 0.5)
        XCTAssertEqual(fitted.height, 180, accuracy: 0.5)
        XCTAssertEqual(fitted.minX, 0, accuracy: 0.5)
        XCTAssertEqual(fitted.minY, 60, accuracy: 0.5)

        let centerPt = PiPLayoutGeometry.mapNormalizedPoint(normX: 0.5, normY: 0.5, into: fitted)
        XCTAssertEqual(centerPt.x, 150, accuracy: 0.5)
        XCTAssertEqual(centerPt.y, 150, accuracy: 0.5)

        let mappedRect = PiPLayoutGeometry.mapNormalizedRect(CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5), into: fitted)
        XCTAssertEqual(mappedRect.minX, 75, accuracy: 0.5)
        XCTAssertEqual(mappedRect.minY, 105, accuracy: 0.5)
        XCTAssertEqual(mappedRect.width, 150, accuracy: 0.5)
        XCTAssertEqual(mappedRect.height, 90, accuracy: 0.5)
    }

    // MARK: - Module D: Multi-Agent Concurrency Isolation

    func testSnapshotBillingCursorAndChoreographerIsolation() throws {
        // 1. ElementSnapshotStore bare `@e1` isolated by sessionKey
        let store = ElementSnapshotStore(storageDirectory: tempDir)
        let snapA = makeSnapshot(id: "s1", version: 1, app: "Calculator", pid: 100, windowID: 10, elements: [makeElement("@e1", label: "CalcFour", app: "Calculator", pid: 100, windowID: 10)])
        let snapB = makeSnapshot(id: "s2", version: 2, app: "Chrome", pid: 200, windowID: 20, elements: [makeElement("@e1", label: "ChromeTab", app: "Chrome", pid: 200, windowID: 20)])
        store.saveSnapshot(snapA, sessionKey: "sid:agent-a")
        store.saveSnapshot(snapB, sessionKey: "sid:agent-b")

        let resA = try store.resolveValidatedTarget("@e1", sessionKey: "sid:agent-a")
        let resB = try store.resolveValidatedTarget("@e1", sessionKey: "sid:agent-b")
        XCTAssertEqual(resA.element.label, "CalcFour")
        XCTAssertEqual(resB.element.label, "ChromeTab")

        // Versioned ref `s1:@e1` remains usable even after B captured `s2` on a different window!
        let verA = try store.resolveValidatedTarget("s1:@e1", sessionKey: "sid:agent-a")
        XCTAssertEqual(verA.element.label, "CalcFour")

        // 2. SessionBillingManager concurrent sessions never force-close each other
        let billing = SessionBillingManager(baseDirectory: tempDir)
        var scopedEvents: [String] = []
        KillSwitchMonitor.shared.setHUDHandler { event in
            if case .scoped(let sk, .sessionBillCompleted) = event {
                scopedEvents.append(sk)
            }
        }
        let reqA = IPCRequest(command: "click", target: "@e1", agentName: "dsh", modelName: "deepseek-v3", sessionId: "a")
        let reqB = IPCRequest(command: "click", target: "@e1", agentName: "Antigravity", modelName: "Gemini 4 Argon Medium", sessionId: "b")
        billing.recordCommandUsage(request: reqA, response: IPCResponse(id: reqA.id, ok: true, outcome: ActionOutcome(action: "click", targetDescription: "4")), elapsedMs: 10, sessionKey: "sid:a")
        billing.recordCommandUsage(request: reqB, response: IPCResponse(id: reqB.id, ok: true, outcome: ActionOutcome(action: "click", targetDescription: "Tab")), elapsedMs: 12, sessionKey: "sid:b")
        XCTAssertEqual(billing.activeSessionKeys(), ["sid:a", "sid:b"])

        let finishedA = billing.finalizeSessionIfActive(sessionKey: "sid:a")
        XCTAssertEqual(finishedA?.agentName, "dsh")
        XCTAssertEqual(billing.activeSessionKeys(), ["sid:b"])
        XCTAssertEqual(scopedEvents, ["sid:a"])

        let finishedB = billing.finalizeSessionIfActive(sessionKey: "sid:b")
        XCTAssertEqual(finishedB?.agentName, "Antigravity")
        XCTAssertEqual(billing.activeSessionKeys(), [])
        XCTAssertEqual(scopedEvents, ["sid:a", "sid:b"])

        // 3. MouseController & ActionVisualChoreographer isolated per session
        MouseController.shared.resetVirtualCursorForTesting(location: ScreenPoint(x: 10, y: 10), lastActivity: Date(), sessionKey: "sid:a")
        MouseController.shared.resetVirtualCursorForTesting(location: ScreenPoint(x: 900, y: 700), lastActivity: Date(), sessionKey: "sid:b")
        XCTAssertEqual(MouseController.shared.currentVirtualCursorSnapshot(sessionKey: "sid:a").location, ScreenPoint(x: 10, y: 10))
        XCTAssertEqual(MouseController.shared.currentVirtualCursorSnapshot(sessionKey: "sid:b").location, ScreenPoint(x: 900, y: 700))

        ActionVisualChoreographer.shared.beginBatch(sessionKey: "sid:a")
        XCTAssertTrue(ActionVisualChoreographer.shared.isBatchContext(forSession: "sid:a"))
        XCTAssertFalse(ActionVisualChoreographer.shared.isBatchContext(forSession: "sid:b"))
        ActionVisualChoreographer.shared.endBatch(sessionKey: "sid:a")
        XCTAssertFalse(ActionVisualChoreographer.shared.isBatchContext(forSession: "sid:a"))

        // 4. PiPSessionManagerState removing A keeps B active
        var pipState = PiPSessionManagerState()
        pipState.activate(sessionKey: "sid:a")
        pipState.activate(sessionKey: "sid:b")
        pipState.selectTab(sessionKey: "sid:a", pinned: true)
        pipState.remove(sessionKey: "sid:a")
        XCTAssertFalse(pipState.shouldHideAll)
        XCTAssertEqual(pipState.orderedKeys, ["sid:b"])
        XCTAssertEqual(pipState.selectedKey, "sid:b")
        pipState.remove(sessionKey: "sid:b")
        XCTAssertTrue(pipState.shouldHideAll)
    }

    func testCommandConcurrencyCoordinatorOverlapAndMutualExclusion() {
        let coord = CommandConcurrencyCoordinator()
        let queue = DispatchQueue(label: "test.cux.concurrency", attributes: .concurrent)

        // 1. Different background windows MUST run concurrently
        let reqW1 = IPCRequest(command: "snapshot", windowID: 101)
        let reqW2 = IPCRequest(command: "snapshot", windowID: 202)
        let sem1 = DispatchSemaphore(value: 0)
        let sem2 = DispatchSemaphore(value: 0)
        let doneGroup = DispatchGroup()
        let stateLock = NSLock()
        var overlapped = false

        doneGroup.enter()
        queue.async {
            coord.withLock(for: reqW1, sessionKey: "sid:1") {
                sem1.signal()
                if sem2.wait(timeout: .now() + 1.0) == .success {
                    stateLock.lock(); overlapped = true; stateLock.unlock()
                }
            }
            doneGroup.leave()
        }
        doneGroup.enter()
        queue.async {
            coord.withLock(for: reqW2, sessionKey: "sid:2") {
                sem2.signal()
                _ = sem1.wait(timeout: .now() + 1.0)
            }
            doneGroup.leave()
        }
        XCTAssertEqual(doneGroup.wait(timeout: .now() + 2.0), .success)
        XCTAssertTrue(overlapped, "Distinct background windows must execute concurrently")

        // 2. Same window MUST serialize (max concurrent == 1)
        var inFlight = 0
        var maxInFlight = 0
        let sameGroup = DispatchGroup()
        for idx in 0..<2 {
            sameGroup.enter()
            queue.async {
                coord.withLock(for: IPCRequest(command: "click", windowID: 303), sessionKey: "sid:\(idx)") {
                    stateLock.lock()
                    inFlight += 1
                    maxInFlight = max(maxInFlight, inFlight)
                    stateLock.unlock()
                    Thread.sleep(forTimeInterval: 0.05)
                    stateLock.lock()
                    inFlight -= 1
                    stateLock.unlock()
                }
                sameGroup.leave()
            }
        }
        XCTAssertEqual(sameGroup.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(maxInFlight, 1)

        // 3. Foreground/focus requests MUST serialize globally even on different windows
        inFlight = 0
        maxInFlight = 0
        let fgGroup = DispatchGroup()
        for (idx, wid) in [(0, UInt32(401)), (1, UInt32(402))] {
            fgGroup.enter()
            queue.async {
                coord.withLock(for: IPCRequest(command: "click", windowID: wid, focus: true), sessionKey: "sid:fg:\(idx)") {
                    stateLock.lock()
                    inFlight += 1
                    maxInFlight = max(maxInFlight, inFlight)
                    stateLock.unlock()
                    Thread.sleep(forTimeInterval: 0.05)
                    stateLock.lock()
                    inFlight -= 1
                    stateLock.unlock()
                }
                fgGroup.leave()
            }
        }
        XCTAssertEqual(fgGroup.wait(timeout: .now() + 2.0), .success)
        XCTAssertEqual(maxInFlight, 1)

        // 4. Nested batch lock on same thread must not deadlock
        let nestedReq = IPCRequest(command: "batch", windowID: 505, focus: true, steps: [IPCRequest(command: "click", windowID: 505, focus: true)])
        let completedNested = coord.withLock(for: nestedReq, sessionKey: "sid:nest") {
            coord.withLock(for: nestedReq.steps![0], sessionKey: "sid:nest") { true }
        }
        XCTAssertTrue(completedNested)
    }

    func testScopedAndPiPConfigHUDAnimationEventCodableRoundTrip() throws {
        let events: [HUDAnimationEvent] = [
            .scoped(sessionKey: "sid:dsh", event: .statusPill(title: "Hi", subtitle: "sub")),
            .pipConfigChanged(layoutMode: .grid2x2, windowWidth: 360)
        ]
        for ev in events {
            let data = try JSONEncoder().encode(ev)
            let decoded = try JSONDecoder().decode(HUDAnimationEvent.self, from: data)
            XCTAssertEqual(ev, decoded)
        }
    }

    // MARK: - Module E: Config Persistence & 3 PiP Layout Geometry Modes

    func testConfigBackwardCompatPersistenceAndLiveReload() throws {
        let cfgURL = tempDir.appendingPathComponent("config.json")
        let legacyJSON = """
        {
          "allowedApps": ["Calculator", "Google Chrome"],
          "blockedApps": ["1Password"],
          "auditLoggingEnabled": true,
          "autoPostActionDiff": true,
          "interactiveAppConsent": false
        }
        """
        try legacyJSON.write(to: cfgURL, atomically: true, encoding: .utf8)

        let guardInst = AuditAndSecurityGuard(baseDirectory: tempDir)
        let loaded = guardInst.loadConfig(reloadFromDisk: true)
        XCTAssertEqual(loaded.allowedApps, ["Calculator", "Google Chrome"])
        XCTAssertEqual(loaded.pipLayoutMode, .stacked)
        XCTAssertEqual(loaded.pipWindowWidth, 300.0)

        var receivedConfig: (PiPLayoutMode, Double)? = nil
        KillSwitchMonitor.shared.setHUDHandler { ev in
            if case .pipConfigChanged(let mode, let width) = ev {
                receivedConfig = (mode, width)
            }
        }
        let updated = guardInst.updatePiPSettings(layoutMode: .grid2x2, windowWidth: 999.0)
        XCTAssertEqual(updated.pipLayoutMode, .grid2x2)
        XCTAssertEqual(updated.pipWindowWidth, 480.0)
        XCTAssertEqual(receivedConfig?.0, .grid2x2)
        XCTAssertEqual(receivedConfig?.1, 480.0)

        // Verify disk JSON uses snake_case keys
        let diskObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: cfgURL)) as? [String: Any])
        XCTAssertEqual(diskObj["pip_layout_mode"] as? String, "grid2x2")
        XCTAssertEqual(diskObj["pip_window_width"] as? Double, 480.0)

        // Simulate external modification with bumped mtime
        Thread.sleep(forTimeInterval: 0.02)
        let externalJSON = """
        {
          "allowedApps": ["Calculator"],
          "pip_layout_mode": "tabbed",
          "pip_window_width": 240
        }
        """
        try externalJSON.write(to: cfgURL, atomically: true, encoding: .utf8)
        let bumpedDate = Date().addingTimeInterval(2.0)
        try FileManager.default.setAttributes([.modificationDate: bumpedDate], ofItemAtPath: cfgURL.path)
        let reloaded = guardInst.loadConfig()
        XCTAssertEqual(reloaded.pipLayoutMode, .tabbed)
        XCTAssertEqual(reloaded.pipWindowWidth, 240.0)
    }

    func testConfigExecutorCommandAndPiPLayoutGeometry() {
        // Test cux config read + invalid layout rejection
        let readResp = OCUCommandExecutor.shared.execute(IPCRequest(command: "config"))
        XCTAssertTrue(readResp.ok)
        XCTAssertNotNil(readResp.config)

        let badResp = OCUCommandExecutor.shared.execute(IPCRequest(command: "config", role: "invalid_mode"))
        XCTAssertFalse(badResp.ok)
        XCTAssertEqual(badResp.error?.code, .invalidArguments)

        // Geometry tests
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let calcBounds = ScreenRect(x: 0, y: 0, width: 640, height: 480)
        let chromeBounds = ScreenRect(x: 0, y: 0, width: 1200, height: 800)

        // Single window width scaling
        XCTAssertEqual(PiPLayoutGeometry.computeSinglePanelSize(for: calcBounds, preferredWidth: 240).width, 240)
        XCTAssertEqual(PiPLayoutGeometry.computeSinglePanelSize(for: calcBounds, preferredWidth: 300).width, 300)
        XCTAssertEqual(PiPLayoutGeometry.computeSinglePanelSize(for: calcBounds, preferredWidth: 400).width, 400)
        XCTAssertEqual(PiPLayoutGeometry.computeSinglePanelSize(for: calcBounds, preferredWidth: 100).width, 220)
        XCTAssertEqual(PiPLayoutGeometry.computeSinglePanelSize(for: calcBounds, preferredWidth: 900).width, 480)

        let fourSessions = [
            PiPSessionDescriptor(sessionKey: "s1", bounds: calcBounds),
            PiPSessionDescriptor(sessionKey: "s2", bounds: chromeBounds),
            PiPSessionDescriptor(sessionKey: "s3", bounds: calcBounds),
            PiPSessionDescriptor(sessionKey: "s4", bounds: chromeBounds)
        ]

        // Stacked: capped at 3 visible, overflow == 1, 12pt spacing
        let stacked = PiPLayoutGeometry.computeStackedLayout(sessions: fourSessions, preferredWidth: 300, visibleScreenFrame: screen)
        XCTAssertEqual(stacked.cards.count, 3)
        XCTAssertEqual(stacked.overflowCount, 1)
        XCTAssertEqual(stacked.cards[1].frame.minY - stacked.cards[0].frame.maxY, 12.0, accuracy: 0.5)
        XCTAssertEqual(stacked.totalHeight, stacked.cards[2].frame.maxY - stacked.cards[0].frame.minY, accuracy: 0.5)

        // Tabbed: no tab bar for 1 session, 30pt tab bar for >1
        let tabSingle = PiPLayoutGeometry.computeTabbedLayout(selectedBounds: calcBounds, sessionCount: 1, preferredWidth: 300, visibleScreenFrame: screen)
        XCTAssertEqual(tabSingle.tabBarHeight, 0.0)
        let tabMulti = PiPLayoutGeometry.computeTabbedLayout(selectedBounds: calcBounds, sessionCount: 3, preferredWidth: 300, visibleScreenFrame: screen)
        XCTAssertEqual(tabMulti.tabBarHeight, 30.0)
        XCTAssertEqual(tabMulti.frame.height, tabMulti.contentSize.height + 30.0, accuracy: 0.5)

        // Grid 2x2: 1 -> 1x1, 2 -> 2x1, 3/4 -> 2x2, 5 -> 2x2 + overflow 1
        let g1 = PiPLayoutGeometry.computeGrid2x2Layout(sessions: Array(fourSessions.prefix(1)), preferredWidth: 300, visibleScreenFrame: screen)
        XCTAssertEqual(g1.columns, 1)
        XCTAssertEqual(g1.rows, 1)

        let g2 = PiPLayoutGeometry.computeGrid2x2Layout(sessions: Array(fourSessions.prefix(2)), preferredWidth: 300, visibleScreenFrame: screen)
        XCTAssertEqual(g2.columns, 2)
        XCTAssertEqual(g2.rows, 1)

        let g4 = PiPLayoutGeometry.computeGrid2x2Layout(sessions: fourSessions, preferredWidth: 300, visibleScreenFrame: screen)
        XCTAssertEqual(g4.columns, 2)
        XCTAssertEqual(g4.rows, 2)
        XCTAssertEqual(g4.cells.count, 4)
        XCTAssertEqual(g4.overflowCount, 0)

        let fiveSessions = fourSessions + [PiPSessionDescriptor(sessionKey: "s5", bounds: calcBounds)]
        let g5 = PiPLayoutGeometry.computeGrid2x2Layout(sessions: fiveSessions, preferredWidth: 300, visibleScreenFrame: screen)
        XCTAssertEqual(g5.cells.count, 4)
        XCTAssertEqual(g5.overflowCount, 1)
    }
}
