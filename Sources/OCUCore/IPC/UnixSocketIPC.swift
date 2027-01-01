import Foundation
import Darwin

public final class UnixSocketIPC: @unchecked Sendable {
    public static var defaultSocketPath: String {
        "/tmp/cux-\(getuid()).sock"
    }

    private var serverSocketFD: Int32 = -1
    private var isRunning = false
    private let acceptQueue = DispatchQueue(label: "org.computerusex.ipc.accept", qos: .userInteractive)
    private let clientQueue = DispatchQueue(label: "org.computerusex.ipc.client", qos: .userInteractive, attributes: .concurrent)
    private static let hudEventQueue = DispatchQueue(label: "org.computerusex.ipc.hud", qos: .userInteractive)

    public init() {}

    // MARK: - Daemon Socket Server (Runs inside ComputerUseX.app)

    public func startServer(socketPath: String = UnixSocketIPC.defaultSocketPath) throws {
        stopServer(socketPath: socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw OCUError(
                code: .ipcError,
                message: "Failed to create AF_UNIX socket (errno=\(errno)).",
                recoveryHint: "Check /tmp permissions."
            )
        }

        unlink(socketPath)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            close(fd)
            throw OCUError(
                code: .ipcError,
                message: "Socket path too long: \(socketPath)",
                recoveryHint: "Use a shorter path under /tmp."
            )
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let rawPtr = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            for (idx, ch) in pathBytes.enumerated() {
                rawPtr[idx] = ch
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard bindResult == 0 else {
            close(fd)
            throw OCUError(
                code: .ipcError,
                message: "Failed to bind socket at \(socketPath) (errno=\(errno)).",
                recoveryHint: "Remove stale socket file at \(socketPath)."
            )
        }

        chmod(socketPath, S_IRUSR | S_IWUSR)

        guard listen(fd, 16) == 0 else {
            close(fd)
            throw OCUError(
                code: .ipcError,
                message: "Failed to listen on socket \(socketPath).",
                recoveryHint: "Check system socket resources."
            )
        }

        serverSocketFD = fd
        isRunning = true

        acceptQueue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    public func stopServer(socketPath: String = UnixSocketIPC.defaultSocketPath) {
        isRunning = false
        if serverSocketFD >= 0 {
            close(serverSocketFD)
            serverSocketFD = -1
        }
        unlink(socketPath)
    }

    private func acceptLoop() {
        while isRunning && serverSocketFD >= 0 {
            var clientAddr = sockaddr_un()
            var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    accept(serverSocketFD, sockPtr, &clientLen)
                }
            }

            if clientFD < 0 {
                if !isRunning { break }
                continue
            }

            clientQueue.async {
                Self.handleClientConnection(clientFD)
            }
        }
    }

    private static func handleClientConnection(_ fd: Int32) {
        defer { close(fd) }
        var dataBuffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)

        while true {
            let bytesRead = read(fd, &chunk, chunk.count)
            if bytesRead <= 0 { break }
            dataBuffer.append(contentsOf: chunk[0..<bytesRead])
            if chunk[0..<bytesRead].contains(0x0A) { // newline delimiter
                break
            }
        }

        guard !dataBuffer.isEmpty else { return }
        if let newlineIndex = dataBuffer.firstIndex(of: 0x0A) {
            dataBuffer = dataBuffer.subdata(in: 0..<newlineIndex)
        }

        let response: IPCResponse
        if let request = try? JSONDecoder().decode(IPCRequest.self, from: dataBuffer) {
            if request.command == "hud_event" {
                response = hudEventQueue.sync {
                    OCUCommandExecutor.shared.execute(request, isDaemonContext: true)
                }
            } else {
                response = OCUCommandExecutor.shared.execute(request, isDaemonContext: true)
            }
        } else {
            response = IPCResponse(
                id: "invalid",
                ok: false,
                error: OCUError(
                    code: .invalidArguments,
                    message: "Failed to decode IPCRequest JSON.",
                    recoveryHint: "Ensure CLI and ComputerUseX.app versions match."
                )
            )
        }

        if var respData = try? JSONEncoder().encode(response) {
            respData.append(0x0A)
            _ = respData.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return 0 }
                return write(fd, base, respData.count)
            }
        }
    }

    // MARK: - Client & Automatic Daemon Routing

    public static func isDaemonReachable(socketPath: String = defaultSocketPath) -> Bool {
        guard FileManager.default.fileExists(atPath: socketPath) else { return false }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { return false }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let rawPtr = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            for (idx, ch) in pathBytes.enumerated() {
                rawPtr[idx] = ch
            }
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return res == 0
    }

    public static func sendRequest(
        _ request: IPCRequest,
        socketPath: String = defaultSocketPath
    ) throws -> IPCResponse {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw OCUError(
                code: .ipcError,
                message: "Could not allocate client socket.",
                recoveryHint: "Fallback to direct execution."
            )
        }
        defer { close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = socketPath.utf8CString
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            let rawPtr = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
            for (idx, ch) in pathBytes.enumerated() {
                rawPtr[idx] = ch
            }
        }

        let connectRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard connectRes == 0 else {
            throw OCUError(
                code: .ipcError,
                message: "Daemon socket not connected at \(socketPath).",
                recoveryHint: "Launch ComputerUseX.app or run in direct mode."
            )
        }

        var payload = try JSONEncoder().encode(request)
        payload.append(0x0A)
        _ = payload.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return 0 }
            return write(fd, base, payload.count)
        }

        var responseData = Data()
        var buffer = [UInt8](repeating: 0, count: 32768)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            responseData.append(contentsOf: buffer[0..<n])
            if buffer[0..<n].contains(0x0A) { break }
        }

        if let nl = responseData.firstIndex(of: 0x0A) {
            responseData = responseData.subdata(in: 0..<nl)
        }

        return try JSONDecoder().decode(IPCResponse.self, from: responseData)
    }

    private static let autoLaunchLock = NSLock()
    private static var lastAutoLaunchAttempt: Date? = nil
    private static let autoLaunchCooldown: TimeInterval = 15.0

    private static let nonAutoLaunchCommands: Set<String> = [
        "status",
        "hud_event",
        "audit",
        "insights",
        "optimize-report",
        "install_mcp",
        "install-mcp",
        "allow_app",
        "allow-app",
        "block_app",
        "block-app",
        "bill",
        "bills",
        "config",
        "session_finish",
        "reset_safety"
    ]

    /// Commands that drive desktop UI or visual feedback benefit from launching the HUD daemon.
    public static func shouldAutoLaunchDaemon(for command: String) -> Bool {
        !nonAutoLaunchCommands.contains(command)
    }

    /// Suppresses daemon auto-launch inside test runners, the daemon itself, or when explicitly disabled.
    public static func isAutoLaunchSuppressed(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        processName: String = ProcessInfo.processInfo.processName,
        executableName: String? = Bundle.main.executableURL?.lastPathComponent
    ) -> Bool {
        if environment["CUX_NO_AUTO_LAUNCH"] == "1" || environment["CUX_AUTO_LAUNCH_DAEMON"] == "0" {
            return true
        }
        if environment["XCTestConfigurationFilePath"] != nil || processName == "xctest" {
            return true
        }
        if executableName == "ComputerUseXApp" {
            return true
        }
        return false
    }

    /// Locates an installed `ComputerUseX.app` bundle containing `Contents/MacOS/ComputerUseXApp`.
    public static func resolveDaemonAppBundleURL(
        executablePath: String? = nil,
        searchPaths: [String]? = nil
    ) -> URL? {
        let fm = FileManager.default
        let resolvedExecPath = executablePath
            ?? Bundle.main.executableURL?.resolvingSymlinksInPath().path
            ?? CommandLine.arguments.first

        var candidates: [URL] = []
        if let execPath = resolvedExecPath, !execPath.isEmpty {
            let execURL = URL(fileURLWithPath: execPath).resolvingSymlinksInPath()
            let macOSDir = execURL.deletingLastPathComponent()
            let contentsDir = macOSDir.deletingLastPathComponent()
            let enclosingApp = contentsDir.deletingLastPathComponent()
            if macOSDir.lastPathComponent == "MacOS",
               contentsDir.lastPathComponent == "Contents",
               enclosingApp.pathExtension == "app" {
                candidates.append(enclosingApp)
            }
            // Sibling ComputerUseX.app (e.g. dist/cux alongside dist/ComputerUseX.app)
            candidates.append(macOSDir.appendingPathComponent("ComputerUseX.app", isDirectory: true))
        }

        let fallbackPaths = searchPaths ?? [
            "/Applications/ComputerUseX.app",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications/ComputerUseX.app")
        ]
        for path in fallbackPaths {
            candidates.append(URL(fileURLWithPath: path, isDirectory: true))
        }

        var seen = Set<String>()
        for bundleURL in candidates {
            let standardized = bundleURL.standardizedFileURL.path
            guard seen.insert(standardized).inserted else { continue }
            let appBinary = bundleURL
                .appendingPathComponent("Contents/MacOS/ComputerUseXApp")
                .path
            if fm.isExecutableFile(atPath: appBinary) {
                return bundleURL
            }
        }
        return nil
    }

    /// Launches `ComputerUseX.app` in the background (`open -g`) when its IPC socket is offline,
    /// waiting briefly for the socket to become reachable so visual HUD feedback renders on the first action.
    @discardableResult
    public static func ensureDaemonRunningIfInstalled(
        socketPath: String = defaultSocketPath,
        timeout: TimeInterval = 2.0
    ) -> Bool {
        if isDaemonReachable(socketPath: socketPath) {
            return true
        }
        if isAutoLaunchSuppressed() {
            return false
        }

        autoLaunchLock.lock()
        let now = Date()
        if let last = lastAutoLaunchAttempt, now.timeIntervalSince(last) < autoLaunchCooldown {
            autoLaunchLock.unlock()
            return isDaemonReachable(socketPath: socketPath)
        }
        lastAutoLaunchAttempt = now
        autoLaunchLock.unlock()

        guard let appURL = resolveDaemonAppBundleURL() else {
            return false
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-g", appURL.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            proc.waitUntilExit()
        } catch {
            return false
        }
        guard proc.terminationStatus == 0 else {
            return false
        }

        let deadline = Date().addingTimeInterval(max(0.0, timeout))
        while Date() < deadline {
            if isDaemonReachable(socketPath: socketPath) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return isDaemonReachable(socketPath: socketPath)
    }

    /// Executes request via ComputerUseX.app daemon if available and permitted,
    /// auto-launching ComputerUseX.app in the background when needed,
    /// or executes in-process (inheriting host Terminal/IDE TCC permissions) while
    /// streaming all visual HUD events live to ComputerUseX.app!
    public static func executeRoutingThroughDaemonIfAvailable(
        _ rawRequest: IPCRequest,
        preferDaemon: Bool = true
    ) -> IPCResponse {
        var request = rawRequest
        if request.command != "hud_event" {
            if request.sessionId == nil,
               let envSid = ProcessInfo.processInfo.environment["CUX_SESSION_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !envSid.isEmpty {
                request.sessionId = envSid
            }
            if let rawAgent = request.agentName, !rawAgent.isEmpty {
                request.agentName = SessionBillingManager.normalizeAgentDisplayName(rawAgent)
            }
            if request.agentName == nil || request.modelName == nil {
                let detected = SessionBillingManager.shared.detectCurrentOperator(
                    explicitAgent: request.agentName,
                    explicitModel: request.modelName
                )
                if request.agentName == nil {
                    request.agentName = SessionBillingManager.normalizeAgentDisplayName(detected.agentName)
                }
                if request.modelName == nil && !detected.modelName.isEmpty {
                    request.modelName = detected.modelName
                }
            }
            if request.clientPid == nil {
                request.clientPid = getpid()
            }
            if var innerSteps = request.steps, !innerSteps.isEmpty {
                for idx in innerSteps.indices {
                    if let stepAgent = innerSteps[idx].agentName, !stepAgent.isEmpty {
                        innerSteps[idx].agentName = SessionBillingManager.normalizeAgentDisplayName(stepAgent)
                    } else {
                        innerSteps[idx].agentName = request.agentName
                    }
                    if innerSteps[idx].modelName == nil || innerSteps[idx].modelName?.isEmpty == true {
                        innerSteps[idx].modelName = request.modelName
                    }
                    if innerSteps[idx].sessionId == nil {
                        innerSteps[idx].sessionId = request.sessionId
                    }
                    if innerSteps[idx].clientPid == nil {
                        innerSteps[idx].clientPid = request.clientPid
                    }
                }
                request.steps = innerSteps
            }
        }
        let disableDaemon = ProcessInfo.processInfo.environment["CUX_NO_DAEMON"] == "1"
        let effectivePreferDaemon = preferDaemon && !disableDaemon
        var daemonOnline = effectivePreferDaemon ? isDaemonReachable() : false
        if effectivePreferDaemon && !daemonOnline && shouldAutoLaunchDaemon(for: request.command) {
            daemonOnline = ensureDaemonRunningIfInstalled()
        }

        if effectivePreferDaemon && daemonOnline {
            // Check daemon permission status
            if let daemonStatusResp = try? sendRequest(IPCRequest(command: "status")),
               let daemonStatus = daemonStatusResp.status {
                let localAX = PermissionManager.shared.isAccessibilityGranted(prompt: false)
                // If daemon has AX permission (or command is hud_event/hud_demo), run inside daemon directly
                if daemonStatus.accessibilityGranted || !localAX || request.command == "hud_event" {
                    if let resp = try? sendRequest(request) {
                        return resp
                    }
                }
            }

            // Daemon is online for HUD, and local CLI process has inherited TCC permissions from host IDE/Terminal!
            // Bridge all HUD events from local process -> ComputerUseX.app HUD overlay in real time.
            KillSwitchMonitor.shared.setHUDHandler { event in
                let hudReq = IPCRequest(command: "hud_event", hudEvent: event)
                _ = try? sendRequest(hudReq)
            }
        }

        return OCUCommandExecutor.shared.execute(request, isDaemonContext: daemonOnline)
    }
}
