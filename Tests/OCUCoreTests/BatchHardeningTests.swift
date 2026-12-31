import XCTest
@testable import OCUCore

final class BatchHardeningTests: XCTestCase {
    private var tempDir: URL!
    private var store: ElementSnapshotStore!
    private var engine: BatchExecutionEngine!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cux-batch-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = ElementSnapshotStore(storageDirectory: tempDir)
        engine = BatchExecutionEngine(snapshotStore: store)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeSnap(id: String, version: Int, elements: [UIElementRef], title: String = "Main") -> SnapshotResult {
        SnapshotResult(
            snapshotId: id,
            snapshotVersion: version,
            timestamp: ISO8601DateFormatter().string(from: Date()),
            activeApp: "DemoApp",
            activePid: 200,
            windowID: 800,
            windowTitle: title,
            screenBounds: ScreenRect(x: 0, y: 0, width: 800, height: 600),
            scaleFactor: 2.0,
            axCount: elements.count,
            ocrCount: 0,
            elements: elements
        )
    }

    private func makeEl(_ ref: String, label: String, role: String = "button", value: String? = nil) -> UIElementRef {
        UIElementRef(
            ref: ref,
            source: .ax,
            role: role,
            label: label,
            value: value,
            frame: ScreenRect(x: 10, y: 10, width: 80, height: 28),
            appName: "DemoApp",
            pid: 200,
            windowID: 800,
            windowTitle: "Main"
        )
    }

    func testPreflightRejectsInvalidAndUnsafeBatchesWithZeroSideEffects() {
        var executedCount = 0
        engine.stepExecutor = { _, _ in
            executedCount += 1
            return IPCResponse(id: "x", ok: true, outcome: ActionOutcome(action: "ok", targetDescription: "ok"))
        }

        let s1 = makeSnap(id: "s1", version: 1, elements: [makeEl("@e1", label: "Delete Account")])
        let s2 = makeSnap(id: "s2", version: 2, elements: [makeEl("@e1", label: "Delete Account"), makeEl("@e2", label: "Safe Button")])
        store.saveSnapshot(s1)
        store.saveSnapshot(s2)

        // 1. Unknown command
        let badCmd = engine.execute(IPCRequest(command: "batch", steps: [IPCRequest(command: "bogus")]))
        XCTAssertFalse(badCmd.ok)
        XCTAssertEqual(badCmd.batchReport?.preflightPassed, false)
        XCTAssertEqual(badCmd.batchReport?.executedSteps, 0)

        // 2. Step limit exceeded
        let many = (0..<6).map { _ in IPCRequest(command: "wait", timeout: 0.05) }
        let overLimit = engine.execute(IPCRequest(command: "batch", maxSteps: 5, steps: many))
        XCTAssertFalse(overLimit.ok)
        XCTAssertEqual(overLimit.refusal?.refusalCode, .batchPreflightFailed)
        XCTAssertEqual(overLimit.batchReport?.skippedSteps, 6)

        // 3. Focus-stealing shortcut refused in preflight
        let focusSteal = engine.execute(IPCRequest(command: "batch", steps: [
            IPCRequest(command: "click", target: "s2:@e2"),
            IPCRequest(command: "press", keys: "cmd+l")
        ]))
        XCTAssertFalse(focusSteal.ok)
        XCTAssertEqual(focusSteal.refusal?.refusalCode, .focusRequired)
        XCTAssertEqual(focusSteal.batchReport?.haltedAtStepIndex, 1)

        // 4. Stale snapshot version refused in preflight
        let stale = engine.execute(IPCRequest(command: "batch", steps: [
            IPCRequest(command: "click", target: "s1:@e1")
        ]))
        XCTAssertFalse(stale.ok)
        XCTAssertEqual(stale.refusal?.refusalCode, .staleSnapshot)

        // 5. Destructive click without confirm refused in preflight
        let destructive = engine.execute(IPCRequest(command: "batch", steps: [
            IPCRequest(command: "click", target: "s2:@e1")
        ]))
        XCTAssertFalse(destructive.ok)
        XCTAssertEqual(destructive.error?.code, .confirmationRequired)
        XCTAssertEqual(destructive.refusal?.refusalCode, .confirmationRequired)

        // 6. type_verified with submit=true preserves ERR_INVALID_ARGUMENTS
        let verifiedBad = engine.execute(IPCRequest(command: "batch", steps: [
            IPCRequest(command: "type_verified", target: "@e2", text: "hi", submit: true, clearFirst: true)
        ]))
        XCTAssertFalse(verifiedBad.ok)
        XCTAssertEqual(verifiedBad.error?.code, .invalidArguments)

        XCTAssertEqual(executedCount, 0, "Preflight failures must execute zero steps")
    }

    func testCircuitBreakerAndSingleTrailingDiffOnCompletionAndHalt() {
        let baseSnap = makeSnap(id: "s1", version: 1, elements: [makeEl("@e1", label: "Open"), makeEl("@e2", label: "Input", role: "textfield", value: "")])
        let postSnap = makeSnap(id: "s2", version: 2, elements: [makeEl("@e1", label: "Open"), makeEl("@e2", label: "Input", role: "textfield", value: "done"), makeEl("@e3", label: "Saved", role: "statictext")])
        store.saveSnapshot(baseSnap)

        var postSnapshotCalls = 0
        engine.baselineSnapshotProvider = { _ in baseSnap }
        engine.postBatchSnapshotProvider = { _ in
            postSnapshotCalls += 1
            return postSnap
        }
        engine.environmentBaselineProvider = { _ in BatchEnvironmentBaseline(frontmostPid: 10, targetPid: 200, targetWindowID: 800, sheetCount: 0) }
        engine.interruptionDetector = { _, _ in .none }

        // A. Normal completion -> 1 trailing diff call
        engine.stepExecutor = { step, _ in
            IPCResponse(id: step.id, ok: true, outcome: ActionOutcome(action: step.command, targetDescription: step.target ?? "-", verificationStatus: .verified))
        }
        let okResp = engine.execute(IPCRequest(command: "batch", steps: [
            IPCRequest(command: "click", target: "s1:@e1"),
            IPCRequest(command: "type", target: "s1:@e2", text: "done")
        ]))
        XCTAssertTrue(okResp.ok)
        XCTAssertEqual(okResp.batchReport?.executedSteps, 2)
        XCTAssertEqual(okResp.batchReport?.skippedSteps, 0)
        XCTAssertEqual(postSnapshotCalls, 1)
        XCTAssertEqual(okResp.snapshotDiff?.added.count, 1)
        XCTAssertEqual(okResp.snapshotDiff?.changed.count, 1)

        // B. Refusal halts immediately + single trailing diff attached
        postSnapshotCalls = 0
        var calls = 0
        engine.stepExecutor = { step, _ in
            calls += 1
            if calls == 2 {
                let refusal = RefusalDetails(refusalCode: .targetOccluded, reason: "Covered by Terminal", suggestion: "Pass focus: true", requiresFocus: true)
                return IPCResponse(id: step.id, ok: false, outcome: ActionOutcome(success: false, action: step.command, targetDescription: "s1:@e2", verificationStatus: .refused, refusalCode: .targetOccluded, refusal: refusal), refusal: refusal, error: OCUError.refused(refusal))
            }
            return IPCResponse(id: step.id, ok: true, outcome: ActionOutcome(action: step.command, targetDescription: "ok", verificationStatus: .verified))
        }
        let refusedResp = engine.execute(IPCRequest(command: "batch", steps: [
            IPCRequest(command: "click", target: "s1:@e1"),
            IPCRequest(command: "click", target: "s1:@e2"),
            IPCRequest(command: "wait", timeout: 0.1)
        ]))
        XCTAssertFalse(refusedResp.ok)
        XCTAssertEqual(refusedResp.batchReport?.haltedAtStepIndex, 1)
        XCTAssertEqual(refusedResp.batchReport?.haltReason, "target_occluded")
        XCTAssertEqual(refusedResp.batchReport?.executedSteps, 2)
        XCTAssertEqual(refusedResp.batchReport?.skippedSteps, 1)
        XCTAssertEqual(postSnapshotCalls, 1)
        XCTAssertNotNil(refusedResp.snapshotDiff)

        // C. Unexpected modal/sheet interruption halts batch
        postSnapshotCalls = 0
        engine.stepExecutor = { step, _ in
            IPCResponse(id: step.id, ok: true, outcome: ActionOutcome(action: step.command, targetDescription: "ok", verificationStatus: .verified))
        }
        engine.interruptionDetector = { _, _ in .unexpectedModalOrSheet("Confirm sheet popped up") }
        let modalResp = engine.execute(IPCRequest(command: "batch", steps: [
            IPCRequest(command: "click", target: "s1:@e1"),
            IPCRequest(command: "wait", timeout: 0.1)
        ]))
        XCTAssertFalse(modalResp.ok)
        XCTAssertEqual(modalResp.batchReport?.haltReason, "unexpected_modal_or_sheet")
        XCTAssertEqual(modalResp.batchReport?.haltedAtStepIndex, 0)
        XCTAssertEqual(modalResp.batchReport?.skippedSteps, 1)
        XCTAssertEqual(postSnapshotCalls, 1)

        // D. Unexpected window switch halts batch
        engine.interruptionDetector = { _, _ in .unexpectedWindowSwitch("Switched to Finder") }
        let switchResp = engine.execute(IPCRequest(command: "batch", steps: [
            IPCRequest(command: "click", target: "s1:@e1"),
            IPCRequest(command: "wait", timeout: 0.1)
        ]))
        XCTAssertFalse(switchResp.ok)
        XCTAssertEqual(switchResp.batchReport?.haltReason, "unexpected_window_switch")

        // E. stop_on_noop halts on suspected_noop
        engine.interruptionDetector = { _, _ in .none }
        engine.stepExecutor = { step, _ in
            IPCResponse(id: step.id, ok: true, outcome: ActionOutcome(action: step.command, targetDescription: "ok", verificationStatus: .suspectedNoop))
        }
        let noopResp = engine.execute(IPCRequest(command: "batch", stopOnNoop: true, steps: [
            IPCRequest(command: "click", target: "s1:@e1"),
            IPCRequest(command: "wait", timeout: 0.1)
        ]))
        XCTAssertFalse(noopResp.ok)
        XCTAssertEqual(noopResp.batchReport?.haltReason, "suspected_noop")
        XCTAssertEqual(noopResp.batchReport?.skippedSteps, 1)
    }

    func testMCPBatchSchemaAndContract() throws {
        let tools = MCPServer.toolDefinitions()
        let batch = try XCTUnwrap(tools.first { $0["name"] as? String == "cux_batch" })
        let schema = try XCTUnwrap(batch["inputSchema"] as? [String: Any])
        let props = try XCTUnwrap(schema["properties"] as? [String: Any])
        for key in ["steps", "focus", "confirm", "snapshot_id", "stop_on_noop", "max_steps", "trailing_diff"] {
            XCTAssertNotNil(props[key], "Missing cux_batch property \(key)")
        }

        let snap = try XCTUnwrap(tools.first { $0["name"] as? String == "cux_snapshot" })
        let snapProps = try XCTUnwrap((snap["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        XCTAssertNotNil(snapProps["since"])

        let browser = try XCTUnwrap(tools.first { $0["name"] as? String == "cux_browser" })
        let bProps = try XCTUnwrap((browser["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        XCTAssertNotNil(bProps["ttl_seconds"])
        XCTAssertNotNil(bProps["nav_epoch"])
        XCTAssertNotNil(bProps["require_cdp"])

        // Real MCP call rejected in preflight
        let reqLine = #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"cux_batch","arguments":{"steps":[{"command":"press","keys":"cmd+l"},{"command":"wait","timeout":0.1}]}}}"#
        let respLine = try XCTUnwrap(MCPServer.shared.handleJSONRPCLine(reqLine))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(respLine.utf8)) as? [String: Any])
        let result = try XCTUnwrap(obj["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        let text = try XCTUnwrap(((result["content"] as? [[String: Any]])?.first)?["text"] as? String)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(payload["refusal_code"] as? String, "focus_required")
        let report = try XCTUnwrap(payload["batch_report"] as? [String: Any])
        XCTAssertEqual(report["preflight_passed"] as? Bool, false)
        XCTAssertEqual(report["executed_steps"] as? Int, 0)
    }
}
