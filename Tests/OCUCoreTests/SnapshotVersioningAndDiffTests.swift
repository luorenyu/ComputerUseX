import XCTest
@testable import OCUCore

final class SnapshotVersioningAndDiffTests: XCTestCase {
    private var tempDir: URL!
    private var store: ElementSnapshotStore!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cux-snap-test-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = ElementSnapshotStore(storageDirectory: tempDir)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func makeSnapshot(
        id: String,
        version: Int? = nil,
        app: String = "Notes",
        pid: Int32 = 101,
        windowID: UInt32 = 501,
        title: String = "Main",
        timestamp: Date = Date(),
        elements: [UIElementRef]
    ) -> SnapshotResult {
        SnapshotResult(
            snapshotId: id,
            snapshotVersion: version,
            timestamp: ISO8601DateFormatter().string(from: timestamp),
            activeApp: app,
            activePid: pid,
            windowID: windowID,
            windowTitle: title,
            screenBounds: ScreenRect(x: 0, y: 0, width: 800, height: 600),
            scaleFactor: 2.0,
            axCount: elements.filter { $0.source == .ax }.count,
            ocrCount: elements.filter { $0.source == .ocr }.count,
            elements: elements
        )
    }

    private func el(_ ref: String, role: String, label: String, value: String? = nil, x: Double = 10, y: Double = 10, focused: Bool = false, enabled: Bool = true) -> UIElementRef {
        UIElementRef(
            ref: ref,
            source: .ax,
            role: role,
            label: label,
            value: value,
            frame: ScreenRect(x: x, y: y, width: 80, height: 28),
            enabled: enabled,
            focused: focused,
            appName: "Notes",
            pid: 101,
            windowID: 501,
            windowTitle: "Main"
        )
    }

    func testMonotonicVersionAllocationPersistsAcrossReload() {
        let a = store.allocateNextSnapshotVersion()
        XCTAssertEqual(a.id, "s1")
        XCTAssertEqual(a.version, 1)
        store.saveSnapshot(makeSnapshot(id: a.id, version: a.version, elements: [el("@e1", role: "button", label: "OK")]))

        let b = store.allocateNextSnapshotVersion()
        XCTAssertEqual(b.id, "s2")
        XCTAssertEqual(b.version, 2)
        store.saveSnapshot(makeSnapshot(id: b.id, version: b.version, elements: [el("@e1", role: "button", label: "OK")]))

        let reloaded = ElementSnapshotStore(storageDirectory: tempDir)
        let c = reloaded.allocateNextSnapshotVersion()
        XCTAssertEqual(c.id, "s3")
        XCTAssertEqual(c.version, 3)
        XCTAssertNotNil(reloaded.snapshot(byId: "s1"))
        XCTAssertNotNil(reloaded.snapshot(byId: "s2"))
    }

    func testParseElementReferenceFormatsAndConflict() throws {
        let p1 = try ElementSnapshotStore.parseElementReference("s12:@e3")
        XCTAssertEqual(p1.snapshotId, "s12")
        XCTAssertEqual(p1.ref, "@e3")
        XCTAssertTrue(p1.isElementRef)

        let p2 = try ElementSnapshotStore.parseElementReference("ab12cd34:@e7", explicitSnapshotId: "ab12cd34")
        XCTAssertEqual(p2.snapshotId, "ab12cd34")
        XCTAssertEqual(p2.ref, "@e7")

        let p3 = try ElementSnapshotStore.parseElementReference("@e5")
        XCTAssertNil(p3.snapshotId)
        XCTAssertEqual(p3.ref, "@e5")
        XCTAssertTrue(p3.isElementRef)

        let p4 = try ElementSnapshotStore.parseElementReference("Save")
        XCTAssertFalse(p4.isElementRef)

        XCTAssertThrowsError(try ElementSnapshotStore.parseElementReference("s1:@e2", explicitSnapshotId: "s2")) { err in
            XCTAssertEqual((err as? OCUError)?.refusalCode, .staleSnapshot)
        }
    }

    func testStaleSnapshotRejections() throws {
        let now = Date()
        let s1 = makeSnapshot(id: "s1", version: 1, timestamp: now, elements: [el("@e1", role: "button", label: "First")])
        let s2 = makeSnapshot(id: "s2", version: 2, timestamp: now, elements: [el("@e1", role: "button", label: "Second")])
        store.saveSnapshot(s1)
        store.saveSnapshot(s2)

        // Unknown version
        XCTAssertThrowsError(try store.resolveValidatedTarget("s999:@e1", now: now)) { err in
            XCTAssertEqual((err as? OCUError)?.refusalCode, .staleSnapshot)
        }
        // Superseded version
        XCTAssertThrowsError(try store.resolveValidatedTarget("s1:@e1", now: now)) { err in
            XCTAssertEqual((err as? OCUError)?.refusalCode, .staleSnapshot)
        }
        // Current version works
        let ok = try store.resolveValidatedTarget("s2:@e1", now: now)
        XCTAssertEqual(ok.element.label, "Second")
        // Backward-compatible bare ref binds to latest
        let bare = try store.resolveValidatedTarget("@e1", now: now)
        XCTAssertEqual(bare.snapshot.snapshotId, "s2")
        // Mismatched app/window
        XCTAssertThrowsError(try store.resolveValidatedTarget("@e1", expectedApp: "Safari", now: now)) { err in
            XCTAssertEqual((err as? OCUError)?.refusalCode, .staleSnapshot)
        }
        XCTAssertThrowsError(try store.resolveValidatedTarget("s2:@e1", expectedWindowID: 999, now: now)) { err in
            XCTAssertEqual((err as? OCUError)?.refusalCode, .staleSnapshot)
        }
        // Expired TTL
        XCTAssertThrowsError(try store.resolveValidatedTarget("s2:@e1", maxAgeSeconds: 60, now: now.addingTimeInterval(120))) { err in
            XCTAssertEqual((err as? OCUError)?.refusalCode, .staleSnapshot)
        }
        // Closed live window
        store.liveWindowInspector = { _, _ in LiveWindowState(exists: false) }
        XCTAssertThrowsError(try store.resolveValidatedTarget("s2:@e1", now: now)) { err in
            XCTAssertEqual((err as? OCUError)?.refusalCode, .staleSnapshot)
        }
        // Changed live window ID
        store.liveWindowInspector = { _, _ in LiveWindowState(exists: true, pid: 101, appName: "Notes", windowID: 777) }
        XCTAssertThrowsError(try store.resolveValidatedTarget("@e1", now: now)) { err in
            XCTAssertEqual((err as? OCUError)?.refusalCode, .staleSnapshot)
        }
    }

    func testIncrementalSnapshotDiffAndModalDetection() throws {
        let s1 = makeSnapshot(
            id: "s1",
            version: 1,
            title: "Inbox",
            elements: [
                el("@e1", role: "button", label: "Send", enabled: true),
                el("@e2", role: "textfield", label: "Draft", value: "hi", focused: false),
                el("@e3", role: "button", label: "Archive")
            ]
        )
        let s2 = makeSnapshot(
            id: "s2",
            version: 2,
            title: "Confirm",
            elements: [
                el("@e1", role: "button", label: "Send", enabled: false),
                el("@e2", role: "textfield", label: "Draft", value: "hello world", focused: true),
                el("@e3", role: "sheet", label: "Confirm Delete", x: 200, y: 200)
            ]
        )
        store.saveSnapshot(s1)
        store.saveSnapshot(s2)

        let prevLatest = try XCTUnwrap(store.previousSnapshot(before: s2, matchingSince: "latest"))
        XCTAssertEqual(prevLatest.snapshotId, "s1")

        let diff = ElementSnapshotStore.computeIncrementalDiff(from: prevLatest, to: s2)
        XCTAssertEqual(diff.added.count, 1)
        XCTAssertEqual(diff.added[0].role, "sheet")
        XCTAssertEqual(diff.removed.count, 1)
        XCTAssertEqual(diff.removed[0].label, "Archive")
        XCTAssertEqual(diff.changed.count, 2)
        XCTAssertTrue(diff.windowTitleChanged)
        XCTAssertTrue(diff.modalOrAlertDetected)

        let compact = diff.formatCompact()
        XCTAssertTrue(compact.contains("# diff:s1->s2"))
        XCTAssertTrue(compact.contains("+ s2:@e3|ax|sheet|"))
        XCTAssertTrue(compact.contains("- s1:@e3|ax|button|"))
        XCTAssertTrue(compact.contains("~ s2:@e2|ax|textfield|"))
        XCTAssertTrue(compact.contains("# modal_detected:"))

        XCTAssertThrowsError(try store.previousSnapshot(before: s2, matchingSince: "s404")) { err in
            XCTAssertEqual((err as? OCUError)?.refusalCode, .staleSnapshot)
        }
    }

    func testAllFiveActionVerificationStates() {
        let refused = PostActionVerifier.classify(action: "click", dispatchKind: .none, preState: nil, postState: nil, refused: true)
        XCTAssertEqual(refused.status, .refused)

        let pre = LightweightProbeState(appName: "Notes", pid: 10, windowID: 20, windowTitle: "A", focusedValue: "old", probeSucceeded: true)
        let postChanged = LightweightProbeState(appName: "Notes", pid: 10, windowID: 20, windowTitle: "A", focusedValue: "new hello", probeSucceeded: true)
        let verified = PostActionVerifier.classify(
            action: "type", dispatchKind: .nativeAX, expectedText: "hello", preState: pre, postState: postChanged
        )
        XCTAssertEqual(verified.status, .verified)

        let postSame = LightweightProbeState(appName: "Notes", pid: 10, windowID: 20, windowTitle: "A", focusedValue: "old", probeSucceeded: true)
        let noop = PostActionVerifier.classify(
            action: "click", dispatchKind: .nativeAX, preState: pre, postState: postSame, frameChanged: false
        )
        XCTAssertEqual(noop.status, .suspectedNoop)

        let delivered = PostActionVerifier.classify(
            action: "click(ax-native)", dispatchKind: .nativeAX, preState: nil, postState: LightweightProbeState(probeSucceeded: false)
        )
        XCTAssertEqual(delivered.status, .delivered)

        let unverifiable = PostActionVerifier.classify(
            action: "click(virtual)", dispatchKind: .synthesizedWindowEvent, preState: nil, postState: LightweightProbeState(probeSucceeded: false)
        )
        XCTAssertEqual(unverifiable.status, .unverifiable)
    }

    func testClickWithUnknownVersionedRefFailsWithStaleSnapshot() {
        let resp = OCUCommandExecutor.shared.execute(IPCRequest(command: "click", target: "s9999:@e1"))
        XCTAssertFalse(resp.ok)
        XCTAssertEqual(resp.refusal?.refusalCode, .staleSnapshot)
        XCTAssertEqual(resp.outcome?.verificationStatus, .refused)
    }
}
