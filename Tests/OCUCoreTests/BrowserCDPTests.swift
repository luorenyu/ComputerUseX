import XCTest
@testable import OCUCore

/// Live CDP tests are skipped unless a Chromium page is reachable on `CUX_CDP_PORT` (default 9222).
final class BrowserCDPTests: XCTestCase {
    func testDOMSnapshotAndRefClickViaCDP() throws {
        try XCTSkipUnless(CDPBridge.shared.isAvailable, "No CDP endpoint available")
        let nav = "data:text/html,<title>T</title><button id=b onclick=\"document.title='clicked'\">Go</button><input placeholder=Name>"
        try CDPBridge.shared.navigate(nav, newTab: false)
        Thread.sleep(forTimeInterval: 0.5)

        let snap = try XCTUnwrap(BrowserBridgeController.shared.captureDOMSnapshot(appName: "Google Chrome"))
        XCTAssertEqual(snap.axCount, 0)
        XCTAssertEqual(snap.ocrCount, 0)
        XCTAssertNil(snap.screenshotPath)
        let button = try XCTUnwrap(snap.elements.first { $0.label == "Go" })
        XCTAssertEqual(button.source, .dom)
        XCTAssertEqual(button.role, "button")
        XCTAssertTrue(snap.elements.contains { $0.label == "Name" })

        let out = try BrowserBridgeController.shared.clickDOMRef(try XCTUnwrap(button.domRef), browser: "Google Chrome")
        XCTAssertEqual(out.action, "click(dom-cdp)")
        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(try CDPBridge.shared.evaluate("document.title"), "clicked")

        XCTAssertThrowsError(try BrowserBridgeController.shared.clickDOMRef("d999", browser: "Google Chrome")) { err in
            XCTAssertEqual((err as? OCUError)?.code, .elementStale)
        }
    }

    func testCompactFormatIncludesDOMCount() {
        let snap = SnapshotResult(
            activeApp: "Google Chrome", activePid: 1, windowTitle: "T",
            screenBounds: ScreenRect(x: 0, y: 0, width: 100, height: 100), scaleFactor: 2,
            axCount: 0, ocrCount: 0, elements: [], domCount: 3, pageURL: "https://example.com"
        )
        let text = snap.formatCompact()
        XCTAssertTrue(text.contains("dom:3"))
        XCTAssertTrue(text.contains("# url:https://example.com"))
    }
}

final class HumanActionHintTests: XCTestCase {
    private func snap(title: String, labels: [String]) -> SnapshotResult {
        let els = labels.enumerated().map { i, l in
            UIElementRef(ref: "@e\(i + 1)", source: .ocr, role: "ocrText", label: l,
                         frame: ScreenRect(x: 0, y: 0, width: 10, height: 10), appName: "Chrome", pid: 1)
        }
        return SnapshotResult(activeApp: "Chrome", activePid: 1, windowTitle: title,
                              screenBounds: ScreenRect(x: 0, y: 0, width: 10, height: 10), scaleFactor: 1,
                              axCount: 0, ocrCount: els.count, elements: els)
    }

    func testDetectsReauthenticationPage() {
        let s = snap(title: "Confirm access - Google Chrome", labels: ["Use passkey"])
        XCTAssertNotNil(s.humanActionHint)
        XCTAssertTrue(s.formatCompact().contains("# needs_human:"))
    }

    func testOrdinaryPageHasNoHint() {
        XCTAssertNil(snap(title: "General - Google Chrome", labels: ["Delete this repository"]).humanActionHint)
    }
}

final class DestructiveGuardTests: XCTestCase {
    func testDestructiveLabels() {
        XCTAssertTrue(MouseController.isDestructiveLabel("Delete this repository"))
        XCTAssertTrue(MouseController.isDestructiveLabel("永久删除"))
        XCTAssertTrue(MouseController.isDestructiveLabel("Transfer ownership"))
        XCTAssertFalse(MouseController.isDestructiveLabel("Submit"))
        XCTAssertFalse(MouseController.isDestructiveLabel(""))
    }
}
