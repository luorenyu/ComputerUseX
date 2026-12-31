import Foundation

/// One debuggable page target reported by Chromium's `/json/list` endpoint.
public struct CDPTarget: Sendable, Equatable {
    public var id: String
    public var title: String
    public var url: String
    public var webSocketDebuggerURL: String
    public var port: Int
}

private final class CDPResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

/// Minimal Chrome DevTools Protocol client built on `URLSession` (zero external dependencies).
///
/// Chromium browsers expose CDP only when launched with `--remote-debugging-port=<port>` (and, since Chrome 136,
/// a non-default `--user-data-dir`). `cux browser debug` launches such an instance. Ports are probed from the
/// `CUX_CDP_PORT` environment variable (comma separated, default `9222`). When no port answers, callers fall back
/// to the AppleScript bridge.
public final class CDPBridge: @unchecked Sendable {
    public static let shared = CDPBridge()
    private init() {}

    public static let defaultPort = 9222
    public static let debugProfileDirectory = NSString(string: "~/.cux/chrome-debug-profile").expandingTildeInPath

    public var candidatePorts: [Int] {
        if let raw = ProcessInfo.processInfo.environment["CUX_CDP_PORT"] {
            let ports = raw.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if !ports.isEmpty { return ports }
        }
        return [Self.defaultPort]
    }

    // MARK: - Discovery

    /// Returns page targets (front-most / most recently active first). Empty when no CDP endpoint answers.
    public func pageTargets() -> [CDPTarget] {
        for port in candidatePorts {
            guard let data = httpRequest(port: port, path: "/json/list", method: "GET"),
                  let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { continue }
            let targets: [CDPTarget] = arr.compactMap { item in
                guard (item["type"] as? String) == "page",
                      let id = item["id"] as? String,
                      let ws = item["webSocketDebuggerUrl"] as? String else { return nil }
                let url = item["url"] as? String ?? ""
                if url.hasPrefix("devtools://") || url.hasPrefix("chrome-extension://") { return nil }
                return CDPTarget(id: id, title: item["title"] as? String ?? "", url: url, webSocketDebuggerURL: ws, port: port)
            }
            if !targets.isEmpty { return targets }
        }
        return []
    }

    public var isAvailable: Bool { !pageTargets().isEmpty }

    /// Picks the target whose title or URL contains `filter`, otherwise the front-most page.
    public func resolveTarget(filter: String? = nil) -> CDPTarget? {
        let targets = pageTargets()
        if let f = filter, !f.isEmpty,
           let hit = targets.first(where: { $0.title.localizedCaseInsensitiveContains(f) || $0.url.localizedCaseInsensitiveContains(f) }) {
            return hit
        }
        return targets.first
    }

    // MARK: - High level operations

    /// Evaluates JavaScript in the page and returns the value rendered as a string. Awaits promises.
    public func evaluate(_ js: String, tabFilter: String? = nil) throws -> String {
        guard let target = resolveTarget(filter: tabFilter) else { throw Self.unavailableError() }
        let results = try send(
            to: target,
            commands: [("Runtime.evaluate", ["expression": js, "returnByValue": true, "awaitPromise": true, "userGesture": true])]
        )
        guard let res = results.last else { return "" }
        if let ex = res["exceptionDetails"] as? [String: Any] {
            let desc = ((ex["exception"] as? [String: Any])?["description"] as? String) ?? (ex["text"] as? String) ?? "JavaScript exception"
            throw OCUError(code: .actionFailed, message: "CDP JavaScript error: \(desc)", recoveryHint: "Check the script syntax.")
        }
        let remote = res["result"] as? [String: Any] ?? [:]
        if let value = remote["value"] {
            if let s = value as? String { return s }
            if value is NSNull { return "" }
            if let num = value as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() { return num.boolValue ? "true" : "false" }
            if JSONSerialization.isValidJSONObject(value),
               let d = try? JSONSerialization.data(withJSONObject: value),
               let s = String(data: d, encoding: .utf8) { return s }
            return "\(value)"
        }
        if (remote["type"] as? String) == "undefined" { return "" }
        return remote["description"] as? String ?? ""
    }

    /// Navigates the front tab, or opens a new tab (`PUT /json/new`).
    public func navigate(_ urlString: String, newTab: Bool, tabFilter: String? = nil) throws {
        if newTab {
            guard let port = pageTargets().first?.port else { throw Self.unavailableError() }
            let encoded = urlString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? urlString
            guard httpRequest(port: port, path: "/json/new?\(encoded)", method: "PUT") != nil else {
                throw OCUError(code: .actionFailed, message: "CDP failed to open a new tab.", recoveryHint: "Retry or use the AppleScript fallback.")
            }
            return
        }
        guard let target = resolveTarget(filter: tabFilter) else { throw Self.unavailableError() }
        _ = try send(to: target, commands: [("Page.navigate", ["url": urlString])])
    }

    /// Dispatches a trusted left click at viewport CSS-pixel coordinates (works for background tabs, no OS focus change).
    public func click(viewportX: Double, viewportY: Double, tabFilter: String? = nil) throws {
        guard let target = resolveTarget(filter: tabFilter) else { throw Self.unavailableError() }
        let base: [String: Any] = ["x": viewportX, "y": viewportY, "button": "left", "clickCount": 1]
        func mouse(_ type: String) -> (String, [String: Any]) {
            var p = base
            p["type"] = type
            return ("Input.dispatchMouseEvent", p)
        }
        _ = try send(to: target, commands: [mouse("mouseMoved"), mouse("mousePressed"), mouse("mouseReleased")])
    }

    /// Inserts text at the focused element as if typed (fires real `beforeinput` / `input` events, React-safe).
    public func insertText(_ text: String, tabFilter: String? = nil) throws {
        guard let target = resolveTarget(filter: tabFilter) else { throw Self.unavailableError() }
        _ = try send(to: target, commands: [("Input.insertText", ["text": text])])
    }

    /// Types text with trusted key events (keydown/keypress/input/keyup) so pages that validate on any of them react.
    /// Long or multi-line text falls back to `Input.insertText` plus one trailing keyup.
    public func typeText(_ text: String, tabFilter: String? = nil) throws {
        guard let target = resolveTarget(filter: tabFilter) else { throw Self.unavailableError() }
        if text.count <= 40, !text.contains("\n"), !text.contains("\r") {
            var commands: [(String, [String: Any])] = []
            for ch in text {
                let s = String(ch)
                commands.append(("Input.dispatchKeyEvent", ["type": "keyDown", "key": s, "text": s]))
                commands.append(("Input.dispatchKeyEvent", ["type": "keyUp", "key": s]))
            }
            _ = try send(to: target, commands: commands)
        } else {
            let last = String(text.last ?? " ")
            _ = try send(to: target, commands: [
                ("Input.insertText", ["text": text]),
                ("Input.dispatchKeyEvent", ["type": "keyUp", "key": last])
            ])
        }
    }

    /// Sends a trusted Enter key press to the page.
    public func pressEnter(tabFilter: String? = nil) throws {
        guard let target = resolveTarget(filter: tabFilter) else { throw Self.unavailableError() }
        let down: [String: Any] = ["type": "keyDown", "key": "Enter", "code": "Enter", "windowsVirtualKeyCode": 13, "text": "\r"]
        let up: [String: Any] = ["type": "keyUp", "key": "Enter", "code": "Enter", "windowsVirtualKeyCode": 13]
        _ = try send(to: target, commands: [("Input.dispatchKeyEvent", down), ("Input.dispatchKeyEvent", up)])
    }

    /// Scrolls with a trusted mouse-wheel event at the viewport centre. DOM convention: positive `deltaY` scrolls down.
    public func scroll(deltaX: Double, deltaY: Double, tabFilter: String? = nil) throws {
        guard let target = resolveTarget(filter: tabFilter) else { throw Self.unavailableError() }
        let size = try evaluate("JSON.stringify([window.innerWidth,window.innerHeight])", tabFilter: tabFilter)
        var cx = 400.0, cy = 300.0
        if let arr = (try? JSONSerialization.jsonObject(with: Data(size.utf8))) as? [NSNumber], arr.count == 2 {
            cx = arr[0].doubleValue / 2
            cy = arr[1].doubleValue / 2
        }
        let params: [String: Any] = ["type": "mouseWheel", "x": cx, "y": cy, "deltaX": deltaX, "deltaY": deltaY]
        _ = try send(to: target, commands: [("Input.dispatchMouseEvent", params)])
    }

    // MARK: - Process launch

    /// Launches a Chromium browser with a debugging port and a dedicated profile so CDP becomes available.
    public func launchDebugBrowser(appName: String, port: Int = CDPBridge.defaultPort) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = [
            "-g", "-a", appName, "--args",
            "--remote-debugging-port=\(port)",
            "--user-data-dir=\(Self.debugProfileDirectory)"
        ]
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            throw OCUError(code: .appNotFound, message: "Could not launch \(appName) with a debugging port.", recoveryHint: "Check the app name, e.g. 'Google Chrome'.")
        }
    }

    // MARK: - Transport

    static func unavailableError() -> OCUError {
        OCUError(
            code: .actionFailed,
            message: "No Chrome DevTools Protocol endpoint is reachable.",
            recoveryHint: "Run `cux browser debug` to launch Chrome with --remote-debugging-port, or set CUX_CDP_PORT."
        )
    }

    /// Opens one WebSocket, sends all commands in order, and returns each command's `result` object.
    private func send(to target: CDPTarget, commands: [(String, [String: Any])], timeout: TimeInterval = 10) throws -> [[String: Any]] {
        guard let url = URL(string: target.webSocketDebuggerURL) else { throw Self.unavailableError() }
        let payloads: [(Int, Data)] = try commands.enumerated().map { idx, cmd in
            let obj: [String: Any] = ["id": idx + 1, "method": cmd.0, "params": cmd.1]
            return (idx + 1, try JSONSerialization.data(withJSONObject: obj))
        }
        return try Self.runSync(timeout: timeout) {
            let task = URLSession.shared.webSocketTask(with: url)
            task.maximumMessageSize = 64 * 1024 * 1024
            task.resume()
            defer { task.cancel(with: .goingAway, reason: nil) }
            var results: [Int: [String: Any]] = [:]
            for (_, data) in payloads {
                try await task.send(.string(String(data: data, encoding: .utf8) ?? "{}"))
            }
            while results.count < payloads.count {
                let message = try await task.receive()
                let raw: Data
                switch message {
                case .string(let s): raw = Data(s.utf8)
                case .data(let d): raw = d
                @unknown default: continue
                }
                guard let obj = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
                      let id = obj["id"] as? Int else { continue }
                if let err = obj["error"] as? [String: Any] {
                    throw OCUError(
                        code: .actionFailed,
                        message: "CDP error: \(err["message"] as? String ?? "unknown")",
                        recoveryHint: "The tab may have navigated or closed; re-run `cux snapshot`."
                    )
                }
                results[id] = obj["result"] as? [String: Any] ?? [:]
            }
            return payloads.map { results[$0.0] ?? [:] }
        }
    }

    private func httpRequest(port: Int, path: String, method: String) -> Data? {
        guard let url = URL(string: "http://localhost:\(port)\(path)") else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 1.0)
        req.httpMethod = method
        let box = CDPResultBox<Data?>()
        let sem = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: req) { data, resp, _ in
            if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                box.result = .success(data)
            } else {
                box.result = .success(nil)
            }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + 1.5) == .timedOut {
            task.cancel()
            return nil
        }
        if case .success(let d)? = box.result { return d }
        return nil
    }

    private static func runSync<T>(timeout: TimeInterval, _ op: @escaping @Sendable () async throws -> T) throws -> T {
        let box = CDPResultBox<T>()
        let sem = DispatchSemaphore(value: 0)
        let task = Task.detached {
            do { box.result = .success(try await op()) } catch { box.result = .failure(error) }
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            task.cancel()
            throw OCUError(code: .timeout, message: "CDP request timed out.", recoveryHint: "Make sure the browser is responsive.")
        }
        return try box.result!.get()
    }
}
