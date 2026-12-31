import XCTest
@testable import OCUCore

final class BackgroundGuardTests: XCTestCase {
    private let unprovenEnv = WindowDeliveryEnvironment(
        targetPid: nil,
        targetWindowID: nil,
        targetAppName: nil,
        isOnCurrentSpace: false,
        isPointUnoccluded: false,
        hasLiveWindow: false
    )

    private let offSpaceEnv = WindowDeliveryEnvironment(
        targetPid: 42,
        targetWindowID: 1001,
        targetAppName: "Notes",
        isOnCurrentSpace: false,
        isPointUnoccluded: false,
        hasLiveWindow: true
    )

    private let occludedEnv = WindowDeliveryEnvironment(
        targetPid: 42,
        targetWindowID: 1001,
        targetAppName: "Notes",
        isOnCurrentSpace: true,
        isPointUnoccluded: false,
        isWindowFrontmost: false,
        occludingAppName: "Terminal",
        frontmostPid: 99,
        hasLiveWindow: true
    )

    private let clearEnv = WindowDeliveryEnvironment(
        targetPid: 42,
        targetWindowID: 1001,
        targetAppName: "Notes",
        isOnCurrentSpace: true,
        isPointUnoccluded: true,
        isWindowFrontmost: true,
        frontmostPid: 42,
        hasLiveWindow: true
    )

    func testFocusRequiredShortcutsAreCanonicalizedAndRefused() {
        for combo in ["cmd+l", "Command+L", "cmd+shift+g", "shift+cmd+g", "cmd+tab", "opt+space", "cmd+q"] {
            XCTAssertTrue(BackgroundGuard.isFocusRequiredShortcut(combo), "Expected focus_required for \(combo)")
            let refusal = BackgroundGuard.evaluatePress(combo: combo, focus: false, env: clearEnv, hasTargetPid: true)
            XCTAssertEqual(refusal?.refusalCode, .focusRequired)
            XCTAssertEqual(refusal?.requiresFocus, true)
            XCTAssertNil(BackgroundGuard.evaluatePress(combo: combo, focus: true, env: clearEnv, hasTargetPid: true))
        }
        XCTAssertFalse(BackgroundGuard.isFocusRequiredShortcut("cmd+c"))
        XCTAssertNil(BackgroundGuard.evaluatePress(combo: "cmd+c", focus: false, env: clearEnv, hasTargetPid: true))
    }

    func testPressRefusesUnprovenAndOffSpaceScopes() {
        XCTAssertEqual(
            BackgroundGuard.evaluatePress(combo: "enter", focus: false, env: unprovenEnv, hasTargetPid: false)?.refusalCode,
            .windowScopeUnproven
        )
        XCTAssertEqual(
            BackgroundGuard.evaluatePress(combo: "enter", focus: false, env: offSpaceEnv, hasTargetPid: true)?.refusalCode,
            .windowScopeUnproven
        )
        XCTAssertNil(
            BackgroundGuard.evaluatePress(combo: "enter", focus: true, env: offSpaceEnv, hasTargetPid: true)
        )
    }

    func testUploadFileRefusesWithoutFocusTrue() {
        let refusal = BackgroundGuard.evaluateUploadFile(focus: false, targetApp: "Google Chrome")
        XCTAssertEqual(refusal?.refusalCode, .focusRequired)
        XCTAssertEqual(refusal?.requiresFocus, true)
        XCTAssertNil(BackgroundGuard.evaluateUploadFile(focus: true, targetApp: "Google Chrome"))

        let resp = OCUCommandExecutor.shared.execute(IPCRequest(command: "upload_file", text: "/etc/hosts", focus: false))
        XCTAssertFalse(resp.ok)
        XCTAssertEqual(resp.refusal?.refusalCode, .focusRequired)
        XCTAssertEqual(resp.outcome?.verificationStatus, .refused)
    }

    func testCoordinateFallbackClickRefusesOccludedOffSpaceUnprovenAndPhysical() {
        XCTAssertNil(BackgroundGuard.evaluateCoordinateFallbackClick(
            focus: false, virtualCursor: true, nativeHandled: true, env: occludedEnv
        ))
        let occ = BackgroundGuard.evaluateCoordinateFallbackClick(
            focus: false, virtualCursor: true, nativeHandled: false, env: occludedEnv
        )
        XCTAssertEqual(occ?.refusalCode, .targetOccluded)
        XCTAssertEqual(occ?.occludingApp, "Terminal")

        XCTAssertEqual(BackgroundGuard.evaluateCoordinateFallbackClick(
            focus: false, virtualCursor: true, nativeHandled: false, env: offSpaceEnv
        )?.refusalCode, .windowScopeUnproven)
        XCTAssertEqual(BackgroundGuard.evaluateCoordinateFallbackClick(
            focus: false, virtualCursor: true, nativeHandled: false, env: unprovenEnv
        )?.refusalCode, .windowScopeUnproven)
        XCTAssertEqual(BackgroundGuard.evaluateCoordinateFallbackClick(
            focus: false, virtualCursor: false, nativeHandled: false, env: clearEnv
        )?.refusalCode, .focusRequired)
        XCTAssertNil(BackgroundGuard.evaluateCoordinateFallbackClick(
            focus: true, virtualCursor: true, nativeHandled: false, env: occludedEnv
        ))
    }

    func testDragAndScrollAndTypeRefusalContracts() {
        XCTAssertEqual(BackgroundGuard.evaluateDrag(focus: false, axWindowMoveHandled: false, env: clearEnv)?.refusalCode, .backgroundUnavailable)
        XCTAssertEqual(BackgroundGuard.evaluateDrag(focus: false, axWindowMoveHandled: false, env: occludedEnv)?.refusalCode, .targetOccluded)
        XCTAssertEqual(BackgroundGuard.evaluateDrag(focus: false, axWindowMoveHandled: false, env: unprovenEnv)?.refusalCode, .windowScopeUnproven)
        XCTAssertNil(BackgroundGuard.evaluateDrag(focus: false, axWindowMoveHandled: true, env: occludedEnv))
        XCTAssertNil(BackgroundGuard.evaluateDrag(focus: true, axWindowMoveHandled: false, env: clearEnv))

        XCTAssertEqual(BackgroundGuard.evaluateScroll(focus: false, handledByNativeOrDOM: false, env: occludedEnv)?.refusalCode, .targetOccluded)
        XCTAssertEqual(BackgroundGuard.evaluateScroll(focus: false, handledByNativeOrDOM: false, env: offSpaceEnv)?.refusalCode, .windowScopeUnproven)
        XCTAssertNil(BackgroundGuard.evaluateScroll(focus: false, handledByNativeOrDOM: true, env: occludedEnv))

        XCTAssertEqual(BackgroundGuard.evaluateTypeFallback(focus: false, virtualCursor: true, handledByNativeOrDOM: false, env: offSpaceEnv)?.refusalCode, .backgroundUnavailable)
        XCTAssertEqual(BackgroundGuard.evaluateTypeFallback(focus: false, virtualCursor: false, handledByNativeOrDOM: false, env: clearEnv)?.refusalCode, .focusRequired)
        XCTAssertNil(BackgroundGuard.evaluateTypeFallback(focus: false, virtualCursor: true, handledByNativeOrDOM: true, env: offSpaceEnv))
    }

    func testMCPPressRefusalSerializesStructuredRefusalFields() throws {
        let req = """
        {"jsonrpc":"2.0","id":99,"method":"tools/call","params":{"name":"cux_press","arguments":{"keys":"cmd+l"}}}
        """
        let line = try XCTUnwrap(MCPServer.shared.handleJSONRPCLine(req))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        let result = try XCTUnwrap(obj["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        let content = try XCTUnwrap((result["content"] as? [[String: Any]])?.first)
        let text = try XCTUnwrap(content["text"] as? String)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(payload["refusal_code"] as? String, "focus_required")
        XCTAssertEqual(payload["verification_status"] as? String, "refused")
        XCTAssertNotNil(payload["refusal"] as? [String: Any])
    }

    func testDispatchVirtualClickCarriesWindowScopeUnprovenRefusal() {
        XCTAssertThrowsError(try MouseController.dispatchVirtualClick(
            nativeHandled: false, hasWindow: true, onCurrentSpace: false, dispatch: {}
        )) { err in
            let ocu = err as? OCUError
            XCTAssertEqual(ocu?.code, .actionNotDispatched)
            XCTAssertEqual(ocu?.refusalCode, .windowScopeUnproven)
        }
    }

    func testDestructiveRefusalCodeRoundTrip() throws {
        let refusal = RefusalDetails(
            refusalCode: .confirmationRequired,
            reason: "Delete button requires confirmation",
            suggestion: "Re-run with confirm=true"
        )
        let data = try JSONEncoder().encode(refusal)
        let decoded = try JSONDecoder().decode(RefusalDetails.self, from: data)
        XCTAssertEqual(decoded, refusal)
    }
}
