import Foundation

/// Deadlock-free execution lock manager for concurrent multi-Agent requests.
/// - Distinct background target windows execute concurrently.
/// - Requests targeting the same window/pid serialize on a per-target `NSRecursiveLock`.
/// - Requests requiring foreground focus or physical HID input serialize globally FIRST,
///   avoiding lock-inversion deadlocks and never self-deadlocking on nested `batch` steps.
public final class CommandConcurrencyCoordinator: @unchecked Sendable {
    public static let shared = CommandConcurrencyCoordinator()

    private let physicalOrForegroundLock = NSRecursiveLock()
    private let mapLock = NSLock()
    private var targetLocks: [String: NSRecursiveLock] = [:]

    private static let unlockedMetadataCommands: Set<String> = [
        "status",
        "hud_event",
        "audit",
        "insights",
        "optimize-report",
        "bill",
        "bills",
        "session_finish",
        "config",
        "stream_status",
        "reset_safety",
        "dashboard",
        "open"
    ]

    public init() {}

    public func requiresGlobalForegroundLock(
        _ request: IPCRequest,
        useVirtualDefault: Bool = MouseController.shared.useVirtualCursorByDefault
    ) -> Bool {
        let cmd = request.command.lowercased()
        if Self.unlockedMetadataCommands.contains(cmd) {
            return false
        }
        if cmd == "upload_file" || cmd == "upload-file" || cmd == "hud_demo" {
            return true
        }
        if request.focus == true || request.virtualCursor == false || !useVirtualDefault {
            return true
        }
        if cmd == "batch", let steps = request.steps {
            return steps.contains { step in
                requiresGlobalForegroundLock(step, useVirtualDefault: useVirtualDefault)
            }
        }
        return false
    }

    public func targetLockKey(for request: IPCRequest, sessionKey: String) -> String? {
        let cmd = request.command.lowercased()
        if Self.unlockedMetadataCommands.contains(cmd) {
            return nil
        }
        if let wid = request.windowID, wid > 0 {
            return "win:\(wid)"
        }
        if let snap = ElementSnapshotStore.shared.currentSnapshot(forSession: sessionKey) {
            if let wid = snap.windowID, wid > 0 {
                return "win:\(wid)"
            }
            if snap.activePid > 0 {
                return "pid:\(snap.activePid)"
            }
        }
        if let ctx = MouseController.shared.lastResolvedTargetContext(forSession: sessionKey) {
            if ctx.windowID > 0 {
                return "win:\(ctx.windowID)"
            }
            if ctx.pid > 0 {
                return "pid:\(ctx.pid)"
            }
        }
        if let app = request.app?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty {
            return "app:\(app.lowercased())"
        }
        return "session:\(sessionKey)"
    }

    public func withLock<T>(
        for request: IPCRequest,
        sessionKey: String,
        _ body: () throws -> T
    ) rethrows -> T {
        let needsGlobal = requiresGlobalForegroundLock(request)
        let targetKey = targetLockKey(for: request, sessionKey: sessionKey)
        let targetLock: NSRecursiveLock? = targetKey.map { key in
            mapLock.lock()
            defer { mapLock.unlock() }
            if let existing = targetLocks[key] {
                return existing
            }
            let created = NSRecursiveLock()
            targetLocks[key] = created
            return created
        }

        if needsGlobal {
            physicalOrForegroundLock.lock()
        }
        if let tLock = targetLock {
            tLock.lock()
        }
        defer {
            if let tLock = targetLock {
                tLock.unlock()
            }
            if needsGlobal {
                physicalOrForegroundLock.unlock()
            }
        }
        return try body()
    }
}
