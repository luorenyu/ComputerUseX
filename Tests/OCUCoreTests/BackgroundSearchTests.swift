import XCTest
@testable import OCUCore

final class BackgroundSearchTests: XCTestCase {
    func testOffSpaceClickWithoutNativeHandlerIsNotDispatched() {
        XCTAssertThrowsError(try MouseController.dispatchVirtualClick(
            nativeHandled: false, hasWindow: true, onCurrentSpace: false
        ) { XCTFail("Off-Space mouse event must not be posted") }) { error in
            XCTAssertEqual((error as? OCUError)?.code, .actionNotDispatched)
        }
    }

    func testNativeClickAcrossSpacesAndCoordinateClickOnSameSpace() throws {
        XCTAssertEqual(try MouseController.dispatchVirtualClick(
            nativeHandled: true, hasWindow: true, onCurrentSpace: false
        ) { XCTFail("Native click must not be repeated") }, "native")

        var eventsPosted = 0
        XCTAssertEqual(try MouseController.dispatchVirtualClick(
            nativeHandled: false, hasWindow: true, onCurrentSpace: true
        ) { eventsPosted += 1 }, "mouse-events-posted")
        XCTAssertEqual(eventsPosted, 1)
    }

    func testUnknownOrWrongFocusDoesNotWrite() {
        XCTAssertFalse(AXScanner.isEditableTextRole(nil))
        XCTAssertFalse(AXScanner.isEditableTextRole("none"))
        XCTAssertFalse(AXScanner.isEditableTextRole("AXStaticText"))
        XCTAssertTrue(AXScanner.isEditableTextRole("AXSearchField"))

        XCTAssertThrowsError(try AXScanner.replaceConfirmedValue(
            "Bart", hasFocus: { false },
            write: { XCTFail("Do not write to the chat composer"); return true },
            readBack: { XCTFail("No value was written"); return nil }
        )) { error in
            XCTAssertEqual((error as? OCUError)?.code, .noFocusedField)
        }
    }

    func testOCRSearchLabelIsNotAnEditableField() {
        let searchLabel = UIElementRef(ref: "@e5", source: .ocr, role: "ocrText", label: "搜索",
                                      frame: ScreenRect(x: 150, y: 55, width: 30, height: 14),
                                      appName: "微信", pid: 123, windowID: 303)
        XCTAssertThrowsError(try AXScanner.shared.replaceValueWithVerifiedFocus(of: searchLabel, text: "Bart")) { error in
            XCTAssertEqual((error as? OCUError)?.code, .noFocusedField)
        }
    }

    func testVerifiedInputRequiresExactValueReadBack() throws {
        XCTAssertThrowsError(try AXScanner.replaceConfirmedValue(
            "Bart", hasFocus: { true }, write: { true }, readBack: { "Bart draft" }
        )) { error in
            XCTAssertEqual((error as? OCUError)?.code, .inputUnverified)
        }
        try AXScanner.replaceConfirmedValue("Bart", hasFocus: { true }, write: { true }, readBack: { "Bart" })
    }

    func testIPCVerifiedInputRejectsSubmitAndStopsBatch() throws {
        let input = IPCRequest(command: "type_verified", target: "@e1", text: "Bart", submit: true,
                               clearFirst: true, virtualCursor: true)
        let decoded = try JSONDecoder().decode(IPCRequest.self, from: JSONEncoder().encode(input))
        let response = OCUCommandExecutor.shared.execute(IPCRequest(command: "batch", steps: [
            decoded, IPCRequest(command: "wait", timeout: 0)
        ]))
        XCTAssertFalse(response.ok)
        XCTAssertEqual(response.error?.code, .invalidArguments)
        XCTAssertEqual(response.batchOutcomes?.count, 0)
    }

    func testMCPAdvertisesVerifiedInput() throws {
        let tool = try XCTUnwrap(MCPServer.toolDefinitions().first { $0["name"] as? String == "cux_type" })
        let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
        let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
        XCTAssertNotNil(properties["require_focus"])
    }
}
