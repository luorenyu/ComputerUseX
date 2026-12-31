import Foundation
import Darwin

public enum CDPTransportSource: String, Codable, Equatable, Sendable {
    case devToolsActivePort = "devtools_active_port"
    case legacyPort = "legacy_port"
}

public struct CDPDiscoveredEndpoint: Codable, Equatable, Sendable {
    public var browser: String
    public var source: CDPTransportSource
    public var port: Int
    public var browserWebSocketURL: String?
    public var activePortFilePath: String?

    enum CodingKeys: String, CodingKey {
        case browser
        case source
        case port
        case browserWebSocketURL = "browser_ws_url"
        case activePortFilePath = "active_port_file_path"
    }

    public init(
        browser: String,
        source: CDPTransportSource,
        port: Int,
        browserWebSocketURL: String? = nil,
        activePortFilePath: String? = nil
    ) {
        self.browser = browser
        self.source = source
        self.port = port
        self.browserWebSocketURL = browserWebSocketURL
        self.activePortFilePath = activePortFilePath
    }
}

/// One debuggable page target reported by Chromium's `/json/list` or browser-level `Target.getTargets`.
public struct CDPTarget: Sendable, Equatable {
    public var id: String
    public var title: String
    public var url: String
    public var webSocketDebuggerURL: String
    public var port: Int
    public var browser: String?
    public var browserWebSocketURL: String?
    public var source: CDPTransportSource

    public init(
        id: String,
        title: String,
        url: String,
        webSocketDebuggerURL: String,
        port: Int,
        browser: String? = nil,
        browserWebSocketURL: String? = nil,
        source: CDPTransportSource = .legacyPort
    ) {
        self.id = id
        self.title = title
        self.url = url
        self.webSocketDebuggerURL = webSocketDebuggerURL
        self.port = port
        self.browser = browser
        self.browserWebSocketURL = browserWebSocketURL
        self.source = source
    }
}

private final class CDPResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

/// Chrome DevTools Protocol client built on `URLSession` (zero external dependencies).
///
/// Supports:
/// 1. Chromium 144+ native `chrome://inspect/#remote-debugging` discovery via `DevToolsActivePort`
///    inside Chrome/Edge/Arc/Brave/Chromium user data directories (flattened browser-level WebSocket sessions).
/// 2. Legacy `--remote-debugging-port=<port>` (`CUX_CDP_PORT`, default `9222`) HTTP `/json/list` discovery.
/// 3. TTL authorization boundary via `BrowserDebugGrantManager` before attaching or executing CDP commands.
public final class CDPBridge: @unchecked Sendable {
    public static let shared = CDPBridge()
    public var grantManager: BrowserDebugGrantManager

    public init(grantManager: BrowserDebugGrantManager = .shared) {
        self.grantManager = grantManager
    }

    public static let defaultPort = 9222
    public static let debugProfileDirectory = NSString(string: "~/.cux/chrome-debug-profile").expandingTildeInPath

    public var candidatePorts: [Int] {
        if let raw = ProcessInfo.processInfo.environment["CUX_CDP_PORT"] {
            let ports = raw.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            if !ports.isEmpty { return ports }
        }
        return [Self.defaultPort]
    }

    // MARK: - Chromium 144+ DevToolsActivePort Discovery

    /// Parses Chromium's two-line `DevToolsActivePort` file (`<port>\n<wsPath>`).
    public static func parseDevToolsActivePortFile(
        contents: String,
        browser: String,
        filePath: String
    ) -> CDPDiscoveredEndpoint? {
        let lines = contents
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard lines.count >= 2,
              let port = Int(lines[0]),
              (1...65535).contains(port) else {
            return nil
        }
        var wsPath = lines[1]
        if !wsPath.hasPrefix("/") {
            wsPath = "/\(wsPath)"
        }
        guard wsPath.hasPrefix("/devtools/") else {
            return nil
        }
        return CDPDiscoveredEndpoint(
            browser: browser,
            source: .devToolsActivePort,
            port: port,
            browserWebSocketURL: "ws://127.0.0.1:\(port)\(wsPath)",
            activePortFilePath: filePath
        )
    }

    public static func defaultChromiumUserDataDirectories() -> [(browser: String, dir: URL)] {
        if let envOverride = ProcessInfo.processInfo.environment["CUX_CHROMIUM_USER_DATA_DIRS"], !envOverride.isEmpty {
            return envOverride.split(separator: ":").compactMap { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                let parts = trimmed.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    let expanded = (String(parts[1]) as NSString).expandingTildeInPath
                    return (String(parts[0]), URL(fileURLWithPath: expanded, isDirectory: true))
                }
                let expanded = (trimmed as NSString).expandingTildeInPath
                return ("Google Chrome", URL(fileURLWithPath: expanded, isDirectory: true))
            }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let appSupport = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        return [
            ("Google Chrome", appSupport.appendingPathComponent("Google/Chrome", isDirectory: true)),
            ("Google Chrome Beta", appSupport.appendingPathComponent("Google/Chrome Beta", isDirectory: true)),
            ("Google Chrome Canary", appSupport.appendingPathComponent("Google/Chrome Canary", isDirectory: true)),
            ("Google Chrome Dev", appSupport.appendingPathComponent("Google/Chrome Dev", isDirectory: true)),
            ("Microsoft Edge", appSupport.appendingPathComponent("Microsoft Edge", isDirectory: true)),
            ("Arc", appSupport.appendingPathComponent("Arc/User Data", isDirectory: true)),
            ("Brave Browser", appSupport.appendingPathComponent("BraveSoftware/Brave-Browser", isDirectory: true)),
            ("Chromium", appSupport.appendingPathComponent("Chromium", isDirectory: true)),
            ("Google Chrome", URL(fileURLWithPath: Self.debugProfileDirectory, isDirectory: true))
        ]
    }

    /// Discovers Chromium 144+ `DevToolsActivePort` entries first, then legacy HTTP `/json/list` endpoints.
    /// Does NOT attach to pages or execute JS — safe for status/auth checks.
    public func discoverEndpoints(
        preferredBrowser: String? = nil,
        userDataDirectories: [(browser: String, dir: URL)]? = nil,
        probeLegacyPorts: Bool = true,
        verifyReachable: Bool = true
    ) -> [CDPDiscoveredEndpoint] {
        var endpoints: [CDPDiscoveredEndpoint] = []
        var seenPorts = Set<Int>()
        let dirs = userDataDirectories ?? Self.defaultChromiumUserDataDirectories()
        let orderedDirs: [(browser: String, dir: URL)] = {
            guard let pref = preferredBrowser?.lowercased(), !pref.isEmpty else { return dirs }
            let matching = dirs.filter { $0.browser.lowercased().contains(pref) || pref.contains($0.browser.lowercased()) }
            let rest = dirs.filter { !($0.browser.lowercased().contains(pref) || pref.contains($0.browser.lowercased())) }
            return matching + rest
        }()

        for (browser, dir) in orderedDirs {
            let portFile = dir.appendingPathComponent("DevToolsActivePort")
            guard FileManager.default.fileExists(atPath: portFile.path),
                  let content = try? String(contentsOf: portFile, encoding: .utf8),
                  let endpoint = Self.parseDevToolsActivePortFile(contents: content, browser: browser, filePath: portFile.path) else {
                continue
            }
            if verifyReachable && !Self.isLocalPortReachable(endpoint.port) {
                continue
            }
            if seenPorts.insert(endpoint.port).inserted {
                endpoints.append(endpoint)
            }
        }

        if probeLegacyPorts {
            for port in candidatePorts where !seenPorts.contains(port) {
                if let data = httpRequest(port: port, path: "/json/list", method: "GET"),
                   let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]],
                   !arr.isEmpty {
                    seenPorts.insert(port)
                    endpoints.append(CDPDiscoveredEndpoint(
                        browser: preferredBrowser ?? "Google Chrome",
                        source: .legacyPort,
                        port: port
                    ))
                }
            }
        }

        return endpoints
    }

    public static func isLocalPortReachable(_ port: Int, timeoutMs: Int32 = 200) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollRes = poll(&pfd, 1, timeoutMs)
        guard pollRes > 0 else { return false }
        var soErr: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 else { return false }
        return soErr == 0
    }

    public func hasReachableEndpoint(browser: String? = nil) -> Bool {
        !discoverEndpoints(preferredBrowser: browser).isEmpty
    }

    /// Returns true only when a CDP endpoint is reachable AND a valid TTL debug grant authorizes it.
    public var isAvailable: Bool {
        guard hasReachableEndpoint() else { return false }
        return grantManager.status().authorized
    }

    public func isAuthorizedAndAvailable(browser: String? = nil) -> Bool {
        guard hasReachableEndpoint(browser: browser) else { return false }
        return grantManager.status(forBrowser: browser).authorized
    }

    /// Lists debuggable page targets without bypassing TTL grant checks.
    public func authorizedPageTargets(browser: String? = nil) throws -> [CDPTarget] {
        try grantManager.requireAuthorized(forBrowser: browser)
        return fetchPageTargets(preferredBrowser: browser)
    }

    /// Compatibility helper used by existing callers: returns empty if unauthorized or no endpoint answers.
    public func pageTargets(browser: String? = nil) -> [CDPTarget] {
        guard grantManager.status(forBrowser: browser).authorized else { return [] }
        return fetchPageTargets(preferredBrowser: browser)
    }

    private func fetchPageTargets(preferredBrowser: String? = nil) -> [CDPTarget] {
        let endpoints = discoverEndpoints(preferredBrowser: preferredBrowser)
        for endpoint in endpoints {
            // Try HTTP /json/list first when available (works for legacy --remote-debugging-port)
            if let data = httpRequest(port: endpoint.port, path: "/json/list", method: "GET"),
               let arr = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
                let targets: [CDPTarget] = arr.compactMap { item in
                    guard (item["type"] as? String) == "page",
                          let id = item["id"] as? String,
                          let ws = item["webSocketDebuggerUrl"] as? String else { return nil }
                    let url = item["url"] as? String ?? ""
                    if url.hasPrefix("devtools://") || url.hasPrefix("chrome-extension://") { return nil }
                    return CDPTarget(
                        id: id,
                        title: item["title"] as? String ?? "",
                        url: url,
                        webSocketDebuggerURL: ws,
                        port: endpoint.port,
                        browser: endpoint.browser,
                        browserWebSocketURL: endpoint.browserWebSocketURL,
                        source: endpoint.source
                    )
                }
                if !targets.isEmpty { return targets }
            }
            // Chromium 144+ DevToolsActivePort native browser-level WebSocket (`Target.getTargets`)
            if endpoint.source == .devToolsActivePort, let browserWS = endpoint.browserWebSocketURL,
               let targets = try? fetchTargetsViaBrowserWebSocket(browserWS: browserWS, endpoint: endpoint),
               !targets.isEmpty {
                return targets
            }
        }
        return []
    }

    private func fetchTargetsViaBrowserWebSocket(browserWS: String, endpoint: CDPDiscoveredEndpoint) throws -> [CDPTarget] {
        guard let url = URL(string: browserWS) else { return [] }
        let results = try sendRawCommands(to: url, commands: [("Target.getTargets", [:])], sessionId: nil, timeout: 4.0)
        guard let infos = results.first?["targetInfos"] as? [[String: Any]] else { return [] }
        return infos.compactMap { info in
            guard (info["type"] as? String) == "page",
                  let id = info["targetId"] as? String else { return nil }
            let pageURL = info["url"] as? String ?? ""
            if pageURL.hasPrefix("devtools://") || pageURL.hasPrefix("chrome-extension://") { return nil }
            return CDPTarget(
                id: id,
                title: info["title"] as? String ?? "",
                url: pageURL,
                webSocketDebuggerURL: browserWS,
                port: endpoint.port,
                browser: endpoint.browser,
                browserWebSocketURL: browserWS,
                source: .devToolsActivePort
            )
        }
    }

    /// Picks the authorized target whose title or URL contains `filter`, otherwise the front-most page.
    public func resolveTarget(filter: String? = nil, browser: String? = nil) throws -> CDPTarget {
        try grantManager.requireAuthorized(forBrowser: browser)
        let targets = fetchPageTargets(preferredBrowser: browser)
        if let f = filter, !f.isEmpty,
           let hit = targets.first(where: { $0.title.localizedCaseInsensitiveContains(f) || $0.url.localizedCaseInsensitiveContains(f) }) {
            return hit
        }
        guard let first = targets.first else { throw Self.unavailableError() }
        return first
    }

    // MARK: - High level operations (TTL grant enforced)

    public func evaluate(_ js: String, tabFilter: String? = nil, browser: String? = nil) throws -> String {
        let target = try resolveTarget(filter: tabFilter, browser: browser)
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

    public func navigate(_ urlString: String, newTab: Bool, tabFilter: String? = nil, browser: String? = nil) throws {
        try grantManager.requireAuthorized(forBrowser: browser)
        if newTab {
            let targets = fetchPageTargets(preferredBrowser: browser)
            if let port = targets.first?.port,
               let encoded = urlString.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
               httpRequest(port: port, path: "/json/new?\(encoded)", method: "PUT") != nil {
                return
            }
            if let browserWS = targets.first?.browserWebSocketURL, let url = URL(string: browserWS) {
                _ = try sendRawCommands(to: url, commands: [("Target.createTarget", ["url": urlString])], sessionId: nil)
                return
            }
            throw OCUError(code: .actionFailed, message: "CDP failed to open a new tab.", recoveryHint: "Retry or use the AppleScript fallback.")
        }
        let target = try resolveTarget(filter: tabFilter, browser: browser)
        _ = try send(to: target, commands: [("Page.navigate", ["url": urlString])])
    }

    public func click(viewportX: Double, viewportY: Double, tabFilter: String? = nil, browser: String? = nil) throws {
        let target = try resolveTarget(filter: tabFilter, browser: browser)
        let base: [String: Any] = ["x": viewportX, "y": viewportY, "button": "left", "clickCount": 1]
        func mouse(_ type: String) -> (String, [String: Any]) {
            var p = base
            p["type"] = type
            return ("Input.dispatchMouseEvent", p)
        }
        _ = try send(to: target, commands: [mouse("mouseMoved"), mouse("mousePressed"), mouse("mouseReleased")])
    }

    public func insertText(_ text: String, tabFilter: String? = nil, browser: String? = nil) throws {
        let target = try resolveTarget(filter: tabFilter, browser: browser)
        _ = try send(to: target, commands: [("Input.insertText", ["text": text])])
    }

    public func typeText(_ text: String, tabFilter: String? = nil, browser: String? = nil) throws {
        let target = try resolveTarget(filter: tabFilter, browser: browser)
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

    public func pressEnter(tabFilter: String? = nil, browser: String? = nil) throws {
        let target = try resolveTarget(filter: tabFilter, browser: browser)
        let down: [String: Any] = ["type": "keyDown", "key": "Enter", "code": "Enter", "windowsVirtualKeyCode": 13, "text": "\r"]
        let up: [String: Any] = ["type": "keyUp", "key": "Enter", "code": "Enter", "windowsVirtualKeyCode": 13]
        _ = try send(to: target, commands: [("Input.dispatchKeyEvent", down), ("Input.dispatchKeyEvent", up)])
    }

    public func scroll(deltaX: Double, deltaY: Double, tabFilter: String? = nil, browser: String? = nil) throws {
        let target = try resolveTarget(filter: tabFilter, browser: browser)
        let size = try evaluate("JSON.stringify([window.innerWidth,window.innerHeight])", tabFilter: tabFilter, browser: browser)
        var cx = 400.0, cy = 300.0
        if let arr = (try? JSONSerialization.jsonObject(with: Data(size.utf8))) as? [NSNumber], arr.count == 2 {
            cx = arr[0].doubleValue / 2
            cy = arr[1].doubleValue / 2
        }
        let params: [String: Any] = ["type": "mouseWheel", "x": cx, "y": cy, "deltaX": deltaX, "deltaY": deltaY]
        _ = try send(to: target, commands: [("Input.dispatchMouseEvent", params)])
    }

    // MARK: - Process launch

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
            recoveryHint: "Enable 'chrome://inspect/#remote-debugging' in Chromium 144+, or run 'cux browser debug' to launch with --remote-debugging-port."
        )
    }

    /// Sends commands via either direct page WebSocket (`/devtools/page/<id>`) or flattened browser-level WebSocket (`Target.attachToTarget`).
    private func send(to target: CDPTarget, commands: [(String, [String: Any])], timeout: TimeInterval = 10) throws -> [[String: Any]] {
        if target.source == .devToolsActivePort, let browserWS = target.browserWebSocketURL, let url = URL(string: browserWS) {
            return try Self.runSync(timeout: timeout) {
                let task = URLSession.shared.webSocketTask(with: url)
                task.maximumMessageSize = 64 * 1024 * 1024
                task.resume()
                defer { task.cancel(with: .goingAway, reason: nil) }

                let attachPayload: [String: Any] = [
                    "id": 1,
                    "method": "Target.attachToTarget",
                    "params": ["targetId": target.id, "flatten": true]
                ]
                let attachData = try JSONSerialization.data(withJSONObject: attachPayload)
                try await task.send(.string(String(data: attachData, encoding: .utf8) ?? "{}"))

                var sessionId: String? = nil
                while sessionId == nil {
                    let msg = try await task.receive()
                    guard let obj = Self.decodeMessage(msg), (obj["id"] as? Int) == 1 else { continue }
                    if let err = obj["error"] as? [String: Any] {
                        throw OCUError(code: .actionFailed, message: "CDP attach error: \(err["message"] as? String ?? "unknown")", recoveryHint: "Refresh tabs and retry.")
                    }
                    sessionId = (obj["result"] as? [String: Any])?["sessionId"] as? String
                }
                guard let sid = sessionId else {
                    throw OCUError(code: .actionFailed, message: "CDP failed to obtain target sessionId.", recoveryHint: "Retry after confirming remote debugging is active.")
                }

                var results: [Int: [String: Any]] = [:]
                var nextId = 2
                var idList: [Int] = []
                for cmd in commands {
                    let cid = nextId
                    nextId += 1
                    idList.append(cid)
                    let payload: [String: Any] = [
                        "id": cid,
                        "sessionId": sid,
                        "method": cmd.0,
                        "params": cmd.1
                    ]
                    let data = try JSONSerialization.data(withJSONObject: payload)
                    try await task.send(.string(String(data: data, encoding: .utf8) ?? "{}"))
                }

                while results.count < idList.count {
                    let msg = try await task.receive()
                    guard let obj = Self.decodeMessage(msg), let id = obj["id"] as? Int, idList.contains(id) else { continue }
                    if let err = obj["error"] as? [String: Any] {
                        throw OCUError(code: .actionFailed, message: "CDP error: \(err["message"] as? String ?? "unknown")", recoveryHint: "The tab may have navigated or closed; re-run `cux snapshot`.")
                    }
                    results[id] = obj["result"] as? [String: Any] ?? [:]
                }

                // Best-effort detach
                let detachPayload: [String: Any] = ["id": nextId, "method": "Target.detachFromTarget", "params": ["sessionId": sid]]
                if let detachData = try? JSONSerialization.data(withJSONObject: detachPayload) {
                    try? await task.send(.string(String(data: detachData, encoding: .utf8) ?? "{}"))
                }
                return idList.map { results[$0] ?? [:] }
            }
        }
        guard let url = URL(string: target.webSocketDebuggerURL) else { throw Self.unavailableError() }
        return try sendRawCommands(to: url, commands: commands, sessionId: nil, timeout: timeout)
    }

    private func sendRawCommands(
        to url: URL,
        commands: [(String, [String: Any])],
        sessionId: String?,
        timeout: TimeInterval = 10
    ) throws -> [[String: Any]] {
        let payloads: [(Int, Data)] = try commands.enumerated().map { idx, cmd in
            var obj: [String: Any] = ["id": idx + 1, "method": cmd.0, "params": cmd.1]
            if let sid = sessionId { obj["sessionId"] = sid }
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
                guard let obj = Self.decodeMessage(message), let id = obj["id"] as? Int else { continue }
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

    private static func decodeMessage(_ message: URLSessionWebSocketTask.Message) -> [String: Any]? {
        let raw: Data
        switch message {
        case .string(let s): raw = Data(s.utf8)
        case .data(let d): raw = d
        @unknown default: return nil
        }
        return (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any]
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
