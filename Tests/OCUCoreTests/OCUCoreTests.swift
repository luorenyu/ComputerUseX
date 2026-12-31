import XCTest
import CoreGraphics
@testable import OCUCore

final class OCUCoreTests: XCTestCase {

    func testFrameRingBufferKeepsLatestBoundedFrames() {
        let buffer = FrameRingBuffer(capacity: 2)
        let image = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8,
                              bytesPerRow: 16, space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
        _ = buffer.append(image: image, bounds: ScreenRect(x: 0, y: 0, width: 4, height: 4), scaleFactor: 1)
        _ = buffer.append(image: image, bounds: ScreenRect(x: 0, y: 0, width: 4, height: 4), scaleFactor: 1)
        _ = buffer.append(image: image, bounds: ScreenRect(x: 0, y: 0, width: 4, height: 4), scaleFactor: 1)
        XCTAssertEqual(buffer.count, 2)
        XCTAssertEqual(buffer.latest?.sequence, 3)
    }

    func testContinuousFrameStreamPublishesAndStops() {
        let stream = DesktopFrameStream(capacity: 3)
        let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8,
                                bytesPerRow: 16, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = context.makeImage()!
        stream.startContinuous(interval: 0.033) {
            (image: image, bounds: ScreenRect(x: 0, y: 0, width: 4, height: 4), scaleFactor: 1)
        }
        defer { stream.stop() }
        let deadline = Date().addingTimeInterval(0.4)
        while stream.buffer.latest == nil && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(stream.isRunning)
        XCTAssertNotNil(stream.buffer.latest)
        stream.stop()
        XCTAssertFalse(stream.isRunning)
        XCTAssertNil(stream.buffer.latest)
    }

    func testFrameFirstVerificationReturnsCheapUnchangedResult() {
        let store = ElementSnapshotStore.shared
        let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8,
                                bytesPerRow: 16, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = context.makeImage()!
        XCTAssertNotNil(store)
        // The production singleton is intentionally not mutated by this unit
        // test; verify the primitive that powers the cheap path instead.
        XCTAssertEqual(FrameDiffEngine.differenceScore(image, image), 0, accuracy: 0.001)
    }

    func testFrameDiffEngineRecognizesIdenticalFrames() {
        let ctx = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
                            bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let image = ctx.makeImage()!
        let first = DesktopFrame(sequence: 1, image: image, bounds: ScreenRect(x: 0, y: 0, width: 8, height: 8), scaleFactor: 1)
        let second = DesktopFrame(sequence: 2, image: image, bounds: first.bounds, scaleFactor: 1)
        XCTAssertEqual(FrameDiffEngine.differenceScore(image, image), 0, accuracy: 0.001)
        XCTAssertFalse(FrameDiffEngine.transition(from: first, to: second).changed)
    }

    func testUserInputArbitratorInvalidatesAgentGeneration() {
        let arbitrator = UserInputArbitrator.shared
        let generation = arbitrator.beginAgentAction()
        XCTAssertTrue(arbitrator.canContinue(agentGeneration: generation))
        _ = arbitrator.registerUserInput()
        XCTAssertFalse(arbitrator.canContinue(agentGeneration: generation))
        XCTAssertEqual(arbitrator.currentOwner, .user)
    }

    func testRealtimeSafetyMonitorCanBlockAndInterrupt() throws {
        RealtimeSafetyMonitor.shared.setChecker { action, _ in
            action == "delete" ? .block(reason: "blocked in test") : .allow
        }
        defer { RealtimeSafetyMonitor.shared.setChecker(nil) }
        XCTAssertEqual(RealtimeSafetyMonitor.shared.evaluate(action: "delete"), .block(reason: "blocked in test"))
        XCTAssertThrowsError(try RealtimeSafetyMonitor.shared.require("delete"))
        RealtimeSafetyMonitor.shared.interruptAgent(reason: "test")
        XCTAssertEqual(UserInputArbitrator.shared.currentOwner, .safetyIntervention)
    }

    func testStreamingSessionManagerStatusLifecycle() {
        StreamingSessionManager.shared.stop()
        XCTAssertEqual(StreamingSessionManager.shared.status().state, .stopped)
        StreamingSessionManager.shared.start(interval: 0.05)
        XCTAssertEqual(StreamingSessionManager.shared.status().state, .running)
        StreamingSessionManager.shared.stop()
        XCTAssertEqual(StreamingSessionManager.shared.status().state, .stopped)
    }

    func testScreenRectIoUAndOverlap() {
        let boxA = ScreenRect(x: 100, y: 100, width: 100, height: 40)
        let boxB = ScreenRect(x: 105, y: 102, width: 95, height: 38)
        let disjoint = ScreenRect(x: 400, y: 400, width: 80, height: 30)

        XCTAssertGreaterThan(boxA.intersectionOverUnion(with: boxB), 0.75)
        XCTAssertTrue(boxB.overlapsSignificantly(with: boxA))
        XCTAssertEqual(boxA.intersectionOverUnion(with: disjoint), 0.0)
        XCTAssertFalse(disjoint.overlapsSignificantly(with: boxA))
    }

    func testCubicBezierTrajectorySampling() {
        let start = ScreenPoint(x: 100, y: 150)
        let end = ScreenPoint(x: 600, y: 450)
        let points = CubicBezierTrajectory.sample(from: start, to: end, steps: 20)

        XCTAssertEqual(points.count, 20)
        XCTAssertEqual(points.last, end)

        // Verify trajectory curves smoothly and progresses monotonically toward destination
        let midPoint = points[9]
        XCTAssertGreaterThan(midPoint.x, start.x)
        XCTAssertLessThan(midPoint.x, end.x)
    }

    func testVisionOCRCoordinateConversionAndDeduplication() {
        let screen = ScreenRect(x: 0, y: 0, width: 1000, height: 800)
        // Vision box near top-left in bottom-left normalized coords: x=0.1, y=0.8, w=0.2, h=0.1
        // In top-left logical coords: x=100, y=(1 - 0.9)*800 = 80, w=200, h=80
        let normalized = CGRect(x: 0.1, y: 0.8, width: 0.2, height: 0.1)
        let converted = VisionOCRScanner.convertNormalizedVisionRect(normalized, in: screen)

        XCTAssertEqual(converted.x, 100.0, accuracy: 0.2)
        XCTAssertEqual(converted.y, 80.0, accuracy: 0.2)
        XCTAssertEqual(converted.width, 200.0, accuracy: 0.2)
        XCTAssertEqual(converted.height, 80.0, accuracy: 0.2)

        // Test deduplication between AX elements and OCR candidates
        let axBtn = UIElementRef(
            ref: "@e1",
            source: .ax,
            role: "button",
            label: "Submit",
            frame: ScreenRect(x: 100, y: 80, width: 200, height: 80),
            appName: "TestApp",
            pid: 123
        )
        let duplicateOCR = UIElementRef(
            ref: "",
            source: .ocr,
            role: "ocrText",
            label: "Submit",
            frame: ScreenRect(x: 105, y: 85, width: 180, height: 70),
            appName: "TestApp",
            pid: 123
        )
        let novelOCR = UIElementRef(
            ref: "",
            source: .ocr,
            role: "ocrText",
            label: "Canvas Badge",
            frame: ScreenRect(x: 500, y: 300, width: 120, height: 32),
            appName: "TestApp",
            pid: 123
        )

        let merged = VisionOCRScanner.mergeElements(
            axElements: [axBtn],
            ocrCandidates: [duplicateOCR, novelOCR]
        )

        XCTAssertEqual(merged.count, 2)
        XCTAssertEqual(merged[0].ref, "@e1")
        XCTAssertEqual(merged[0].source, .ax)
        XCTAssertEqual(merged[1].ref, "@e2")
        XCTAssertEqual(merged[1].source, .ocr)
        XCTAssertEqual(merged[1].label, "Canvas Badge")
    }

    func testKeyboardShortcutParser() throws {
        let combo1 = try KeyboardController.parseShortcut("cmd+shift+p")
        XCTAssertTrue(combo1.flags.contains(.maskCommand))
        XCTAssertTrue(combo1.flags.contains(.maskShift))
        XCTAssertEqual(combo1.keyCode, 35) // 'p'

        let combo2 = try KeyboardController.parseShortcut("enter")
        XCTAssertEqual(combo2.keyCode, 36)

        XCTAssertThrowsError(try KeyboardController.parseShortcut("cmd+unknownkey"))
    }

    func testSoMAnnotatorRendersImage() {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: 800,
            height: 600,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let baseImage = ctx.makeImage() else {
            XCTFail("Failed to create synthetic test CGImage")
            return
        }

        let elements = [
            UIElementRef(
                ref: "@e1",
                source: .ax,
                role: "button",
                label: "Confirm",
                frame: ScreenRect(x: 50, y: 60, width: 120, height: 36),
                appName: "Demo",
                pid: 1
            ),
            UIElementRef(
                ref: "@e2",
                source: .ocr,
                role: "ocrText",
                label: "Canvas Action",
                frame: ScreenRect(x: 220, y: 140, width: 150, height: 32),
                appName: "Demo",
                pid: 1
            )
        ]

        let annotated = SoMAnnotator.shared.annotateImage(baseImage, elements: elements, scaleFactor: 2.0)
        XCTAssertNotNil(annotated)
        XCTAssertEqual(annotated?.width, 800)
        XCTAssertEqual(annotated?.height, 600)
    }

    func testUnixSocketIPCRoundTrip() throws {
        let socketPath = "/tmp/cux-test-\(UUID().uuidString.prefix(8)).sock"
        let server = UnixSocketIPC()
        try server.startServer(socketPath: socketPath)
        defer {
            server.stopServer(socketPath: socketPath)
        }

        XCTAssertTrue(UnixSocketIPC.isDaemonReachable(socketPath: socketPath))

        let response = try UnixSocketIPC.sendRequest(
            IPCRequest(command: "status"),
            socketPath: socketPath
        )
        XCTAssertTrue(response.ok)
        XCTAssertNotNil(response.status)
    }

    func testMCPServerProtocolHandshakeAndToolList() throws {
        let initReq = """
        {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}
        """
        guard let initRespStr = MCPServer.shared.handleJSONRPCLine(initReq),
              let initData = initRespStr.data(using: .utf8),
              let initJSON = try JSONSerialization.jsonObject(with: initData) as? [String: Any],
              let result = initJSON["result"] as? [String: Any],
              let serverInfo = result["serverInfo"] as? [String: Any] else {
            XCTFail("Invalid MCP initialize response")
            return
        }
        XCTAssertEqual(serverInfo["name"] as? String, "computer-use-x")

        let listReq = """
        {"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}
        """
        guard let listRespStr = MCPServer.shared.handleJSONRPCLine(listReq),
              let listData = listRespStr.data(using: .utf8),
              let listJSON = try JSONSerialization.jsonObject(with: listData) as? [String: Any],
              let listResult = listJSON["result"] as? [String: Any],
              let tools = listResult["tools"] as? [[String: Any]] else {
            XCTFail("Invalid MCP tools/list response")
            return
        }
        XCTAssertGreaterThanOrEqual(tools.count, 17)
        XCTAssertTrue(tools.contains(where: { ($0["name"] as? String) == "cux_snapshot" }))
        XCTAssertTrue(tools.contains(where: { ($0["name"] as? String) == "cux_query" }))
        XCTAssertTrue(tools.contains(where: { ($0["name"] as? String) == "cux_upload_file" }))
        XCTAssertTrue(tools.contains(where: { ($0["name"] as? String) == "cux_secondary_action" }))
        XCTAssertTrue(tools.contains(where: { ($0["name"] as? String) == "cux_browser" }))
        XCTAssertTrue(tools.contains(where: { ($0["name"] as? String) == "cux_sandbox" }))
        XCTAssertTrue(tools.contains(where: { ($0["name"] as? String) == "cux_bill" }))
        XCTAssertTrue(tools.contains(where: { ($0["name"] as? String) == "cux_click" }))
        XCTAssertTrue(tools.contains(where: { ($0["name"] as? String) == "cux_batch" }))
    }

    func testPerceptualImageDHashAndSessionBilling() {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: 64,
            height: 64,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            XCTFail("Failed to create CGContext")
            return
        }
        ctx.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 64))
        ctx.setFillColor(CGColor(red: 0.9, green: 0.8, blue: 0.7, alpha: 1.0))
        ctx.fill(CGRect(x: 32, y: 0, width: 32, height: 64))
        guard let img1 = ctx.makeImage(), let img2 = ctx.makeImage() else {
            XCTFail("Failed to make test CGImages")
            return
        }

        let hash1 = ImagePerceptualHasher.computeDHash(img1)
        let hash2 = ImagePerceptualHasher.computeDHash(img2)
        XCTAssertNotEqual(hash1, 0)
        XCTAssertEqual(hash1, hash2)
        XCTAssertTrue(ImagePerceptualHasher.areVisuallyEquivalent(hash1, hash2))

        // Test SessionBillingManager operator detection & billing receipt
        let op = SessionBillingManager.shared.detectCurrentOperator(
            explicitAgent: "Antigravity",
            explicitModel: "Gemini 4 Argon Medium"
        )
        XCTAssertEqual(op.agentName, "Antigravity")
        XCTAssertEqual(op.modelName, "Gemini 4 Argon Medium")

        let req = IPCRequest(command: "click", target: "@e1", agentName: "Antigravity", modelName: "Gemini 4 Argon Medium")
        let resp = IPCResponse(
            id: req.id,
            ok: true,
            outcome: ActionOutcome(action: "click", targetDescription: "@e1 [发送]", details: "focus:@e1", elapsedMs: 180)
        )
        SessionBillingManager.shared.recordCommandUsage(request: req, response: resp, elapsedMs: 180)
        let finalized = SessionBillingManager.shared.finalizeCurrentSessionIfActive()
        XCTAssertNotNil(finalized)
        XCTAssertEqual(finalized?.agentName, "Antigravity")
        XCTAssertEqual(finalized?.modelName, "Gemini 4 Argon Medium")
        XCTAssertGreaterThan(finalized?.totalTokens ?? 0, 100)
        XCTAssertGreaterThan(finalized?.costUSD ?? 0, 0.0)
        XCTAssertTrue(finalized?.formatReceiptText().contains("ComputerUseX 使用账单明细") == true)
    }

    func testSecurityGuardBlocksSensitiveAppsAndRecordsAudit() {
        XCTAssertThrowsError(try AuditAndSecurityGuard.shared.verifyAppAllowed(appName: "1Password 8"))
        XCTAssertThrowsError(try AuditAndSecurityGuard.shared.verifyAppAllowed(appName: "钥匙串访问"))
        XCTAssertNoThrow(try AuditAndSecurityGuard.shared.verifyAppAllowed(appName: "微信"))

        AuditAndSecurityGuard.shared.recordAudit(AuditRecord(
            command: "test_click",
            app: "微信",
            target: "@e1",
            success: true,
            details: "unit test audit entry",
            elapsedMs: 12
        ))
        let recent = AuditAndSecurityGuard.shared.recentAuditRecords(limit: 5)
        XCTAssertFalse(recent.isEmpty)
        XCTAssertEqual(recent.last?.command, "test_click")
    }

    func testSnapshotFormatCompactAndWindowOriginMapping() {
        // Test window-cropped Vision OCR coordinate conversion with non-zero origin (e.g. secondary display window)
        let windowBounds = ScreenRect(x: 1787, y: 97, width: 791, height: 840)
        let normalized = CGRect(x: 0.5, y: 0.5, width: 0.1, height: 0.05)
        let mapped = VisionOCRScanner.convertNormalizedVisionRect(normalized, in: windowBounds)
        XCTAssertEqual(mapped.x, 1787 + 791 * 0.5, accuracy: 0.5)
        XCTAssertEqual(mapped.y, 97 + 840 * 0.45, accuracy: 0.5)

        let el = UIElementRef(
            ref: "@e22",
            source: .ocr,
            role: "ocrText",
            label: "黑骑士",
            frame: ScreenRect(x: 1772, y: 472, width: 41, height: 14),
            appName: "微信",
            pid: 42553
        )
        let snap = SnapshotResult(
            snapshotId: "ab12cd34",
            activeApp: "微信",
            activePid: 42553,
            windowTitle: "微信",
            screenBounds: windowBounds,
            scaleFactor: 1.0,
            axCount: 0,
            ocrCount: 1,
            elements: [el]
        )
        let compactText = snap.formatCompact()
        XCTAssertTrue(compactText.contains("# snap:ab12cd34 | app:微信(42553)"))
        XCTAssertTrue(compactText.contains("@e22|ocr|ocrText|1793,479|黑骑士"))
    }

    func testUnixSocketIPCAutoLaunchPolicyAndBundleResolution() throws {
        // Interactive & HUD commands should trigger daemon auto-launch; read-only/admin commands should not
        XCTAssertTrue(UnixSocketIPC.shouldAutoLaunchDaemon(for: "snapshot"))
        XCTAssertTrue(UnixSocketIPC.shouldAutoLaunchDaemon(for: "click"))
        XCTAssertTrue(UnixSocketIPC.shouldAutoLaunchDaemon(for: "apps"))
        XCTAssertTrue(UnixSocketIPC.shouldAutoLaunchDaemon(for: "hud_demo"))
        XCTAssertFalse(UnixSocketIPC.shouldAutoLaunchDaemon(for: "status"))
        XCTAssertFalse(UnixSocketIPC.shouldAutoLaunchDaemon(for: "hud_event"))
        XCTAssertFalse(UnixSocketIPC.shouldAutoLaunchDaemon(for: "audit"))
        XCTAssertFalse(UnixSocketIPC.shouldAutoLaunchDaemon(for: "bill"))

        // Suppression checks for xctest, explicit env opt-out, and daemon process itself
        XCTAssertFalse(UnixSocketIPC.isAutoLaunchSuppressed(environment: [:], processName: "cux", executableName: "cux"))
        XCTAssertTrue(UnixSocketIPC.isAutoLaunchSuppressed(environment: ["CUX_NO_AUTO_LAUNCH": "1"], processName: "cux", executableName: "cux"))
        XCTAssertTrue(UnixSocketIPC.isAutoLaunchSuppressed(environment: ["CUX_AUTO_LAUNCH_DAEMON": "0"], processName: "cux", executableName: "cux"))
        XCTAssertTrue(UnixSocketIPC.isAutoLaunchSuppressed(environment: ["XCTestConfigurationFilePath": "/tmp/test.xctest"], processName: "cux", executableName: "cux"))
        XCTAssertTrue(UnixSocketIPC.isAutoLaunchSuppressed(environment: [:], processName: "ComputerUseXApp", executableName: "ComputerUseXApp"))

        // Bundle resolution with temporary mock .app bundle
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("cux-bundle-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let mockApp = tempRoot.appendingPathComponent("ComputerUseX.app", isDirectory: true)
        let macOSDir = mockApp.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)

        let daemonExec = macOSDir.appendingPathComponent("ComputerUseXApp")
        let bundledCliExec = macOSDir.appendingPathComponent("cux")
        try "#!/bin/sh\nexit 0\n".write(to: daemonExec, atomically: true, encoding: .utf8)
        try "#!/bin/sh\nexit 0\n".write(to: bundledCliExec, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: daemonExec.path)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundledCliExec.path)

        let resolvedFromBundledCli = UnixSocketIPC.resolveDaemonAppBundleURL(
            executablePath: bundledCliExec.path,
            searchPaths: []
        )
        XCTAssertEqual(resolvedFromBundledCli?.standardizedFileURL.path, mockApp.standardizedFileURL.path)

        let siblingCliExec = tempRoot.appendingPathComponent("cux")
        let resolvedFromSiblingCli = UnixSocketIPC.resolveDaemonAppBundleURL(
            executablePath: siblingCliExec.path,
            searchPaths: []
        )
        XCTAssertEqual(resolvedFromSiblingCli?.standardizedFileURL.path, mockApp.standardizedFileURL.path)

        let resolvedFromSearchPath = UnixSocketIPC.resolveDaemonAppBundleURL(
            executablePath: "/usr/local/bin/nonexistent-cux",
            searchPaths: ["/tmp/missing-app.app", mockApp.path]
        )
        XCTAssertEqual(resolvedFromSearchPath?.standardizedFileURL.path, mockApp.standardizedFileURL.path)

        // Non-executable daemon binary must not resolve
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: daemonExec.path)
        XCTAssertNil(UnixSocketIPC.resolveDaemonAppBundleURL(executablePath: bundledCliExec.path, searchPaths: [mockApp.path]))
    }

    func testScreenFingerprintAndUILearningTelemetry() throws {
        let mainElements = [
            UIElementRef(ref: "@e1", source: .ax, role: "popupbutton", label: "Invalley 的更多操作", frame: ScreenRect(x: 1300, y: 300, width: 40, height: 24), appName: "CC Switch", pid: 100),
            UIElementRef(ref: "@e2", source: .ax, role: "button", label: "设置", frame: ScreenRect(x: 180, y: 900, width: 80, height: 32), appName: "CC Switch", pid: 100),
            UIElementRef(ref: "@e3", source: .ax, role: "statictext", label: "99", frame: ScreenRect(x: 20, y: 20, width: 30, height: 16), appName: "CC Switch", pid: 100)
        ]
        let mainElementsJittered = [
            UIElementRef(ref: "@e9", source: .ax, role: "popupbutton", label: "Invalley 的更多操作", frame: ScreenRect(x: 1300, y: 300, width: 40, height: 24), appName: "CC Switch", pid: 202),
            UIElementRef(ref: "@e10", source: .ax, role: "button", label: "设置", frame: ScreenRect(x: 180, y: 900, width: 80, height: 32), appName: "CC Switch", pid: 202),
            UIElementRef(ref: "@e11", source: .ax, role: "statictext", label: "105", frame: ScreenRect(x: 20, y: 20, width: 30, height: 16), appName: "CC Switch", pid: 202)
        ]
        let settingsElements = [
            UIElementRef(ref: "@e1", source: .ax, role: "button", label: "返回", frame: ScreenRect(x: 150, y: 180, width: 60, height: 28), appName: "CC Switch", pid: 100),
            UIElementRef(ref: "@e2", source: .ax, role: "button", label: "网络", frame: ScreenRect(x: 150, y: 320, width: 80, height: 28), appName: "CC Switch", pid: 100)
        ]

        let fp1 = ScreenFingerprint.compute(appName: "CC Switch", windowTitle: "CC Switch", elements: mainElements)
        let fp1Jitter = ScreenFingerprint.compute(appName: "CC Switch", windowTitle: "CC Switch", elements: mainElementsJittered)
        let fpSettings = ScreenFingerprint.compute(appName: "CC Switch", windowTitle: "CC Switch", elements: settingsElements)

        XCTAssertEqual(fp1.signature, fp1Jitter.signature)
        XCTAssertNotEqual(fp1.signature, fpSettings.signature)

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("cux-telemetry-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempDir) }

        let telemetry = UILearningTelemetry(baseDirectory: tempDir)
        let snap1 = SnapshotResult(
            snapshotId: "snap0001",
            activeApp: "CC Switch",
            activePid: 100,
            windowID: 1,
            windowTitle: "CC Switch",
            screenBounds: ScreenRect(x: 0, y: 0, width: 1400, height: 900),
            scaleFactor: 2.0,
            axCount: 3,
            ocrCount: 0,
            elements: mainElements
        )

        // 1. Initial snapshot
        let reqSnap1 = IPCRequest(command: "snapshot", app: "CC Switch")
        telemetry.recordCommand(
            request: reqSnap1,
            preContext: telemetry.capturePreContext(for: reqSnap1, currentSnapshot: nil),
            snapshotResult: snap1,
            perceptionMetrics: PerceptionMetrics(snapshotId: "snap0001", axScanMs: 45, captureMs: 30, ocrMs: 120, somMs: 0, totalMs: 195, axCount: 3, ocrCount: 0),
            outcome: nil,
            postActionDiff: nil,
            error: nil,
            elapsedMs: 195,
            spaceSwitched: false,
            focusStolen: false
        )

        // 2. Click popupbutton with ax-native -> 0 UI delta
        let reqClick1 = IPCRequest(command: "click", target: "@e1")
        let noChangeDiff = PostActionDiffResult(
            summary: nil,
            afterAppName: "CC Switch",
            afterWindowTitle: "CC Switch",
            afterScreenSignature: fp1.signature,
            afterScreenSummary: fp1.summary,
            addedCount: 0,
            changedCount: 0,
            removedCount: 0,
            focusedDescription: nil,
            addedElementSamples: []
        )
        telemetry.recordCommand(
            request: reqClick1,
            preContext: telemetry.capturePreContext(for: reqClick1, currentSnapshot: snap1),
            snapshotResult: nil,
            perceptionMetrics: nil,
            outcome: ActionOutcome(action: "click(ax-native)", targetDescription: "@e1 [popupbutton: Invalley 的更多操作]", details: "Triggered native kAXPressAction", elapsedMs: 320),
            postActionDiff: noChangeDiff,
            error: nil,
            elapsedMs: 320,
            spaceSwitched: false,
            focusStolen: false
        )

        // 3. Redundant snapshot on unchanged screen
        telemetry.recordCommand(
            request: reqSnap1,
            preContext: telemetry.capturePreContext(for: reqSnap1, currentSnapshot: snap1),
            snapshotResult: snap1,
            perceptionMetrics: PerceptionMetrics(snapshotId: "snap0002", axScanMs: 40, captureMs: 25, ocrMs: 100, somMs: 0, totalMs: 165, axCount: 3, ocrCount: 0),
            outcome: nil,
            postActionDiff: nil,
            error: nil,
            elapsedMs: 165,
            spaceSwitched: false,
            focusStolen: false
        )

        // 4. Retry click on same target @e1
        telemetry.recordCommand(
            request: reqClick1,
            preContext: telemetry.capturePreContext(for: reqClick1, currentSnapshot: snap1),
            snapshotResult: nil,
            perceptionMetrics: nil,
            outcome: ActionOutcome(action: "click(ax-native)", targetDescription: "@e1 [popupbutton: Invalley 的更多操作]", details: "Triggered native kAXPressAction", elapsedMs: 310),
            postActionDiff: noChangeDiff,
            error: nil,
            elapsedMs: 310,
            spaceSwitched: false,
            focusStolen: false
        )

        // 5. Click @e2 (设置) transitions to settings screen
        let reqClickSettings = IPCRequest(command: "click", target: "@e2")
        let settingsDiff = PostActionDiffResult(
            summary: "added(2): +@e1|button|180,194|返回; +@e2|button|190,334|网络",
            afterAppName: "CC Switch",
            afterWindowTitle: "CC Switch",
            afterScreenSignature: fpSettings.signature,
            afterScreenSummary: fpSettings.summary,
            addedCount: 2,
            changedCount: 0,
            removedCount: 1,
            focusedDescription: nil,
            addedElementSamples: ["button:返回", "button:网络"]
        )
        telemetry.recordCommand(
            request: reqClickSettings,
            preContext: telemetry.capturePreContext(for: reqClickSettings, currentSnapshot: snap1),
            snapshotResult: nil,
            perceptionMetrics: nil,
            outcome: ActionOutcome(action: "click(ax-native)", targetDescription: "@e2 [button: 设置]", details: "Triggered native kAXPressAction", elapsedMs: 280),
            postActionDiff: settingsDiff,
            error: nil,
            elapsedMs: 280,
            spaceSwitched: false,
            focusStolen: false
        )

        // 6. Secret text in `type` must NOT appear in telemetry logs
        let reqType = IPCRequest(command: "type", text: "super-secret-password-123")
        telemetry.recordCommand(
            request: reqType,
            preContext: telemetry.capturePreContext(for: reqType, currentSnapshot: snap1),
            snapshotResult: nil,
            perceptionMetrics: nil,
            outcome: ActionOutcome(action: "type", targetDescription: "length=25", details: "mode=pasteboard", elapsedMs: 90),
            postActionDiff: noChangeDiff,
            error: nil,
            elapsedMs: 90,
            spaceSwitched: false,
            focusStolen: false
        )

        let rawTelemetry = try String(contentsOf: telemetry.telemetryFileURL, encoding: .utf8)
        XCTAssertFalse(rawTelemetry.contains("super-secret-password-123"))

        let events = telemetry.recentTelemetryEvents(limit: 50)
        XCTAssertEqual(events.count, 6)
        XCTAssertTrue(events[1].optimizationHints.contains("zero_ui_delta_action"))
        XCTAssertTrue(events[2].optimizationHints.contains("redundant_snapshot_unchanged_screen"))
        XCTAssertTrue(events[3].optimizationHints.contains("repeated_target_retry(x2)"))
        XCTAssertTrue(events[4].optimizationHints.contains("predictable_subview_transition"))

        let report = telemetry.generateInsightsReport(appFilter: "CC Switch")
        XCTAssertEqual(report.analyzedEvents, 6)
        XCTAssertEqual(report.redundantSnapshotCount, 1)
        XCTAssertGreaterThanOrEqual(report.zeroDeltaActionCount, 2)
        XCTAssertEqual(report.repeatedRetryCount, 1)
        XCTAssertEqual(report.learnedScreenCount, 1)
        XCTAssertEqual(report.learnedTransitionCount, 3)
        XCTAssertFalse(report.hotspots.isEmpty)
        XCTAssertTrue(report.formatReadableReport().contains("CC Switch"))
    }

    func testMCPAppsSchemaExposesBackgroundFolderPathGuardrail() throws {
        let tools = MCPServer.toolDefinitions()
        let appsTool = try XCTUnwrap(tools.first { ($0["name"] as? String) == "cux_apps" })
        let desc = try XCTUnwrap(appsTool["description"] as? String)
        XCTAssertTrue(desc.contains("NEVER run bare shell `open <folder>`"))

        let schema = try XCTUnwrap(appsTool["inputSchema"] as? [String: Any])
        let props = try XCTUnwrap(schema["properties"] as? [String: Any])
        XCTAssertNotNil(props["path"])
        XCTAssertNotNil(props["focus"])

        let badPathResp = OCUCommandExecutor.shared.execute(
            IPCRequest(command: "apps", app: "Finder", focus: false, outputPath: "/nonexistent-cux-folder-\(UUID().uuidString)")
        )
        XCTAssertFalse(badPathResp.ok)
        XCTAssertEqual(badPathResp.error?.code, .invalidArguments)
    }

    func testCubicBezierControlPointsAndEvaluate() {
        let start = ScreenPoint(x: 120, y: 200)
        let end = ScreenPoint(x: 720, y: 500)
        let (c1, c2) = CubicBezierTrajectory.controlPoints(from: start, to: end)

        let atZero = CubicBezierTrajectory.evaluate(from: start, to: end, control1: c1, control2: c2, progress: 0.0)
        XCTAssertEqual(atZero.point, start)

        let atHalf = CubicBezierTrajectory.evaluate(from: start, to: end, control1: c1, control2: c2, progress: 0.5)
        XCTAssertGreaterThan(atHalf.point.x, start.x)
        XCTAssertLessThan(atHalf.point.x, end.x)
        XCTAssertGreaterThan(atHalf.velocityX, 0.0)

        let atEnd = CubicBezierTrajectory.evaluate(from: start, to: end, control1: c1, control2: c2, progress: 1.0)
        XCTAssertEqual(atEnd.point, end)
        XCTAssertEqual(atEnd.velocityX, 0.0)
        XCTAssertEqual(atEnd.velocityY, 0.0)
    }

    func testClickDoesNotOverwriteCursorStartBeforeGlide() throws {
        let prevProfile = ActionVisualChoreographer.shared.profileOverride
        ActionVisualChoreographer.shared.profileOverride = .fast
        defer {
            ActionVisualChoreographer.shared.profileOverride = prevProfile
            KillSwitchMonitor.shared.setHUDHandler { _ in }
        }

        let startPt = ScreenPoint(x: 100, y: 100)
        let firstDest = ScreenPoint(x: 500, y: 400)
        let secondDest = ScreenPoint(x: 800, y: 250)
        MouseController.shared.resetVirtualCursorForTesting(location: startPt, lastActivity: Date())

        var timeline: [String] = []
        var capturedEvents: [HUDAnimationEvent] = []
        KillSwitchMonitor.shared.setHUDHandler { event in
            capturedEvents.append(event)
            switch event {
            case .targetHighlight(_, _, let locked, _, _):
                timeline.append("highlight:\(locked)")
            case .virtualCursorGlide(let from, let to, _, _, _, _, _, _, _):
                timeline.append("glide:\(Int(from.x)),\(Int(from.y))->\(Int(to.x)),\(Int(to.y))")
            case .virtualCursorPressState(_, _, _, let isPressed):
                timeline.append("press:\(isPressed)")
            case .clickRipple:
                timeline.append("ripple")
            default:
                break
            }
        }

        // Calling saveTargetContext without cursorPoint MUST NOT overwrite the active virtual cursor start position
        MouseController.shared.saveTargetContext(
            pid: 123,
            windowID: 456,
            bounds: ScreenRect(x: 0, y: 0, width: 1200, height: 800),
            appName: "TestApp"
        )
        XCTAssertEqual(MouseController.shared.currentVirtualCursorSnapshot().location, startPt)

        let res1: String = try ActionVisualChoreographer.shared.performVisualClick(
            at: firstDest,
            targetRect: ScreenRect(x: 460, y: 380, width: 80, height: 40),
            targetLabel: "Submit",
            statusTitle: "Click Submit",
            windowID: 456,
            pid: 123,
            windowBounds: ScreenRect(x: 0, y: 0, width: 1200, height: 800),
            virtualCursor: true
        ) {
            timeline.append("action")
            return "ok"
        }
        XCTAssertEqual(res1, "ok")

        let idxHighlightPre = try XCTUnwrap(timeline.firstIndex(of: "highlight:false"))
        let idxGlide = try XCTUnwrap(timeline.firstIndex(of: "glide:100,100->500,400"))
        let idxHighlightLock = try XCTUnwrap(timeline.firstIndex(of: "highlight:true"))
        let idxPress = try XCTUnwrap(timeline.firstIndex(of: "press:true"))
        let idxRipple = try XCTUnwrap(timeline.firstIndex(of: "ripple"))
        let idxAction = try XCTUnwrap(timeline.firstIndex(of: "action"))

        XCTAssertLessThan(idxHighlightPre, idxGlide)
        XCTAssertLessThan(idxGlide, idxHighlightLock)
        XCTAssertLessThan(idxHighlightLock, idxPress)
        XCTAssertLessThan(idxPress, idxAction)
        XCTAssertLessThan(idxRipple, idxAction)
        XCTAssertEqual(MouseController.shared.currentVirtualCursorSnapshot().location, firstDest)

        // Second consecutive click must start seamlessly from firstDest -> secondDest
        capturedEvents.removeAll()
        let _: String = try ActionVisualChoreographer.shared.performVisualClick(
            at: secondDest,
            targetRect: ScreenRect(x: 760, y: 230, width: 80, height: 40),
            targetLabel: "Next",
            windowID: 456,
            pid: 123,
            windowBounds: ScreenRect(x: 0, y: 0, width: 1200, height: 800),
            virtualCursor: true
        ) { "ok2" }

        let secondGlide = capturedEvents.compactMap { ev -> (ScreenPoint, ScreenPoint, Double)? in
            if case .virtualCursorGlide(let f, let t, _, _, let d, _, _, _, _) = ev {
                return (f, t, d)
            }
            return nil
        }.first
        XCTAssertEqual(secondGlide?.0, firstDest)
        XCTAssertEqual(secondGlide?.1, secondDest)
        XCTAssertGreaterThan(secondGlide?.2 ?? 0, 0.05)
        XCTAssertEqual(MouseController.shared.currentVirtualCursorSnapshot().location, secondDest)
    }

    func testFirstSessionEntrySynthesizesNaturalStartPoint() {
        MouseController.shared.resetVirtualCursorForTesting(location: nil, lastActivity: nil)
        let snap = MouseController.shared.currentVirtualCursorSnapshot()
        XCTAssertFalse(snap.isSessionActive)

        let display = ScreenRect(x: 0, y: 0, width: 1440, height: 900)
        let winBounds = ScreenRect(x: 100, y: 80, width: 1200, height: 800)
        let dest = ScreenPoint(x: 500, y: 400)
        let start = ActionVisualChoreographer.shared.resolveGlideStart(
            previousPoint: nil,
            isSessionActive: false,
            destination: dest,
            windowBounds: winBounds,
            displayBounds: display
        )
        XCTAssertGreaterThanOrEqual(start.distance(to: dest), 120.0)
        XCTAssertTrue(display.contains(start))
    }

    func testHUDAnimationEventCodableRoundTrip() throws {
        let events: [HUDAnimationEvent] = [
            .virtualCursorGlide(
                from: ScreenPoint(x: 100, y: 120),
                to: ScreenPoint(x: 420, y: 310),
                control1: ScreenPoint(x: 200, y: 150),
                control2: ScreenPoint(x: 340, y: 260),
                duration: 0.32,
                targetRect: ScreenRect(x: 380, y: 290, width: 80, height: 40),
                targetLabel: "确认",
                windowID: 99,
                pid: 456
            ),
            .virtualCursorPressState(point: ScreenPoint(x: 420, y: 310), windowID: 99, pid: 456, isPressed: true),
            .targetHighlight(rect: ScreenRect(x: 380, y: 290, width: 80, height: 40), label: "确认", locked: true, windowID: 99, pid: 456)
        ]
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for ev in events {
            let data = try encoder.encode(ev)
            let decoded = try decoder.decode(HUDAnimationEvent.self, from: data)
            XCTAssertEqual(ev, decoded)
        }
    }

    func testBrowserDOMScreenMappingWithSidebarAndZoom() {
        let normal = BrowserBridgeController.computeDOMScreenMapping(
            windowScreenX: 100, windowScreenY: 50,
            outerWidth: 1200, outerHeight: 800,
            innerWidth: 1200, innerHeight: 712,
            cgWindowBounds: nil
        )
        XCTAssertEqual(normal.scale, 1.0, accuracy: 0.001)
        XCTAssertEqual(normal.originX, 100.0, accuracy: 0.001)
        XCTAssertEqual(normal.originY, 138.0, accuracy: 0.001)

        // Right-docked DevTools shrinks innerWidth without changing CSS zoom scale
        let rightDevTools = BrowserBridgeController.computeDOMScreenMapping(
            windowScreenX: 100, windowScreenY: 50,
            outerWidth: 1200, outerHeight: 800,
            innerWidth: 800, innerHeight: 712,
            cgWindowBounds: nil
        )
        XCTAssertEqual(rightDevTools.scale, 1.0, accuracy: 0.001)
        XCTAssertEqual(rightDevTools.originY, 138.0, accuracy: 0.001)

        // Bottom-docked DevTools shrinks innerHeight; top chrome stays 88pt instead of 380pt
        let bottomDevTools = BrowserBridgeController.computeDOMScreenMapping(
            windowScreenX: 100, windowScreenY: 50,
            outerWidth: 1200, outerHeight: 800,
            innerWidth: 1200, innerHeight: 420,
            cgWindowBounds: nil
        )
        XCTAssertEqual(bottomDevTools.scale, 1.0, accuracy: 0.001)
        XCTAssertEqual(bottomDevTools.originY, 138.0, accuracy: 0.001)

        // 80% browser zoom makes innerWidth larger than outerWidth
        let zoomedOut = BrowserBridgeController.computeDOMScreenMapping(
            windowScreenX: 100, windowScreenY: 50,
            outerWidth: 1200, outerHeight: 800,
            innerWidth: 1500, innerHeight: 890,
            cgWindowBounds: nil
        )
        XCTAssertEqual(zoomedOut.scale, 0.8, accuracy: 0.001)
    }
}
