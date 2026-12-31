import XCTest
@testable import OCUCore

final class BrowserHardeningTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cux-browser-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testParseDevToolsActivePortFileValidAndInvalid() {
        let valid = "49231\n/devtools/browser/abc-123-def\n"
        let ep = CDPBridge.parseDevToolsActivePortFile(
            contents: valid,
            browser: "Google Chrome",
            filePath: "/tmp/Google/Chrome/DevToolsActivePort"
        )
        XCTAssertEqual(ep?.browser, "Google Chrome")
        XCTAssertEqual(ep?.source, .devToolsActivePort)
        XCTAssertEqual(ep?.port, 49231)
        XCTAssertEqual(ep?.browserWebSocketURL, "ws://127.0.0.1:49231/devtools/browser/abc-123-def")

        // Invalid ports / paths
        XCTAssertNil(CDPBridge.parseDevToolsActivePortFile(contents: "0\n/devtools/browser/x", browser: "Chrome", filePath: "p"))
        XCTAssertNil(CDPBridge.parseDevToolsActivePortFile(contents: "99999\n/devtools/browser/x", browser: "Chrome", filePath: "p"))
        XCTAssertNil(CDPBridge.parseDevToolsActivePortFile(contents: "9222\n/not-devtools/x", browser: "Chrome", filePath: "p"))
        XCTAssertNil(CDPBridge.parseDevToolsActivePortFile(contents: "9222", browser: "Chrome", filePath: "p"))
    }

    func testMultiBrowserDevToolsActivePortDiscoveryPriority() throws {
        let chromeDir = tempDir.appendingPathComponent("chrome", isDirectory: true)
        let edgeDir = tempDir.appendingPathComponent("edge", isDirectory: true)
        let arcDir = tempDir.appendingPathComponent("arc", isDirectory: true)
        let braveDir = tempDir.appendingPathComponent("brave", isDirectory: true)
        for d in [chromeDir, edgeDir, arcDir, braveDir] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        try "41001\n/devtools/browser/chrome-id\n".write(to: chromeDir.appendingPathComponent("DevToolsActivePort"), atomically: true, encoding: .utf8)
        try "41002\n/devtools/browser/edge-id\n".write(to: edgeDir.appendingPathComponent("DevToolsActivePort"), atomically: true, encoding: .utf8)
        try "41003\n/devtools/browser/brave-id\n".write(to: braveDir.appendingPathComponent("DevToolsActivePort"), atomically: true, encoding: .utf8)

        let bridge = CDPBridge()
        let dirs: [(browser: String, dir: URL)] = [
            ("Google Chrome", chromeDir),
            ("Microsoft Edge", edgeDir),
            ("Arc", arcDir),
            ("Brave Browser", braveDir)
        ]
        let found = bridge.discoverEndpoints(preferredBrowser: "Microsoft Edge", userDataDirectories: dirs, probeLegacyPorts: false, verifyReachable: false)
        XCTAssertEqual(found.count, 3)
        XCTAssertEqual(found[0].browser, "Microsoft Edge")
        XCTAssertEqual(found[0].port, 41002)
        XCTAssertEqual(found[1].browser, "Google Chrome")
        XCTAssertEqual(found[2].browser, "Brave Browser")
    }

    func testTTLGrantLifecycleAndScopeEnforcement() throws {
        let grantFile = tempDir.appendingPathComponent("grant.json")
        let mgr = BrowserDebugGrantManager(storageURL: grantFile)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)

        // Initially not granted -> browser_auth_required
        XCTAssertEqual(mgr.status(now: t0).state, .notGranted)
        XCTAssertThrowsError(try mgr.requireAuthorized(forBrowser: "Google Chrome", now: t0)) { err in
            XCTAssertEqual((err as? OCUError)?.refusalCode, .browserAuthRequired)
        }

        // Parse TTL strings
        XCTAssertEqual(BrowserDebugGrantManager.parseTTLSeconds("30m"), 1800)
        XCTAssertEqual(BrowserDebugGrantManager.parseTTLSeconds("1h"), 3600)
        XCTAssertEqual(BrowserDebugGrantManager.parseTTLSeconds("45s"), 45)
        XCTAssertEqual(BrowserDebugGrantManager.parseTTLSeconds("600"), 600)
        XCTAssertNil(BrowserDebugGrantManager.parseTTLSeconds("0m"))

        // Grant scoped to Google Chrome for 30m
        let active = mgr.grant(ttlSeconds: 1800, browsers: ["Google Chrome"], grantedBy: "unit-test", now: t0)
        XCTAssertEqual(active.state, .active)
        XCTAssertTrue(active.authorized)
        XCTAssertEqual(active.remainingSeconds, 1800)

        // Matching browser authorized
        XCTAssertNoThrow(try mgr.requireAuthorized(forBrowser: "Google Chrome", now: t0.addingTimeInterval(300)))
        XCTAssertNoThrow(try mgr.requireAuthorized(forBrowser: "Chrome", now: t0.addingTimeInterval(300)))

        // Different browser rejected with browser_auth_required
        XCTAssertThrowsError(try mgr.requireAuthorized(forBrowser: "Microsoft Edge", now: t0.addingTimeInterval(300))) { err in
            XCTAssertEqual((err as? OCUError)?.refusalCode, .browserAuthRequired)
        }

        // Expired after TTL -> browser_grant_expired
        XCTAssertThrowsError(try mgr.requireAuthorized(forBrowser: "Google Chrome", now: t0.addingTimeInterval(1801))) { err in
            XCTAssertEqual((err as? OCUError)?.refusalCode, .browserGrantExpired)
        }

        // Immediate revoke while otherwise active -> browser_grant_expired
        _ = mgr.grant(ttlSeconds: 1800, now: t0)
        let revoked = mgr.revoke(now: t0.addingTimeInterval(10))
        XCTAssertEqual(revoked.state, .revoked)
        XCTAssertFalse(revoked.authorized)
        XCTAssertThrowsError(try mgr.requireAuthorized(forBrowser: "Google Chrome", now: t0.addingTimeInterval(11))) { err in
            XCTAssertEqual((err as? OCUError)?.refusalCode, .browserGrantExpired)
        }
    }

    func testNavEpochTrackingAndMismatchRefusal() throws {
        let tracker = BrowserNavigationEpochTracker(storageURL: tempDir.appendingPathComponent("epochs.json"))
        let key = "Google Chrome:active"

        let e1 = tracker.observe(targetKey: key, url: "https://example.com/a", title: "A", documentToken: "tok-1")
        XCTAssertEqual(e1, 1)
        // Same URL + same token -> epoch stays 1
        XCTAssertEqual(tracker.observe(targetKey: key, url: "https://example.com/a", title: "A", documentToken: "tok-1"), 1)
        // Same URL + new document token (reload) -> epoch increments to 2
        let e2 = tracker.observe(targetKey: key, url: "https://example.com/a", title: "A", documentToken: "tok-2")
        XCTAssertEqual(e2, 2)
        // URL change -> epoch increments to 3
        XCTAssertThrowsError(
            try tracker.verify(targetKey: key, expectedEpoch: 2, currentURL: "https://example.com/b", currentTitle: "B", currentDocumentToken: "tok-3", browserName: "Google Chrome")
        ) { err in
            let ocu = err as? OCUError
            XCTAssertEqual(ocu?.code, .navEpochMismatch)
            XCTAssertEqual(ocu?.refusalCode, .navEpochMismatch)
            XCTAssertEqual(ocu?.refusal?.expectedNavEpoch, 2)
            XCTAssertEqual(ocu?.refusal?.currentNavEpoch, 3)
        }
        // Matching epoch passes
        XCTAssertEqual(try tracker.verify(targetKey: key, expectedEpoch: 3, currentURL: "https://example.com/b", currentDocumentToken: "tok-3"), 3)
    }

    func testBrowserGrantRevokeAuthStatusViaIPCAndMCP() throws {
        let prevHome = getenv("CUX_HOME_DIR").map { String(cString: $0) }
        setenv("CUX_HOME_DIR", tempDir.path, 1)
        defer {
            if let old = prevHome {
                setenv("CUX_HOME_DIR", old, 1)
            } else {
                unsetenv("CUX_HOME_DIR")
            }
        }

        let grantResp = OCUCommandExecutor.shared.execute(IPCRequest(command: "browser", role: "grant", ttlSeconds: 300))
        XCTAssertTrue(grantResp.ok)
        XCTAssertEqual(grantResp.browserGrant?.state, .active)
        XCTAssertEqual(grantResp.browserGrant?.authorized, true)

        let statusLine = try XCTUnwrap(MCPServer.shared.handleJSONRPCLine(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"cux_browser","arguments":{"action":"auth_status"}}}"#))
        XCTAssertTrue(statusLine.contains("active"))

        let revokeResp = OCUCommandExecutor.shared.execute(IPCRequest(command: "browser", role: "revoke"))
        XCTAssertTrue(revokeResp.ok)
        XCTAssertEqual(revokeResp.browserGrant?.state, .revoked)

        // With requireCDP=true after revoke, browser tabs must refuse with browser_grant_expired
        let deniedResp = OCUCommandExecutor.shared.execute(IPCRequest(command: "browser", app: "Google Chrome", role: "tabs", requireCDP: true))
        XCTAssertFalse(deniedResp.ok)
        XCTAssertEqual(deniedResp.refusal?.refusalCode, .browserGrantExpired)
    }
}
