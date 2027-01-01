import Foundation
import AppKit
import CoreGraphics

public struct SpaceFocusTraceEntry: Codable, Sendable {
    public var timestamp: String
    public var command: String
    public var subStep: String
    public var targetPid: Int32?
    public var targetWindowID: UInt32?
    public var frontmostAppBefore: String
    public var frontmostAppAfter: String
    public var targetOnCurrentSpaceBefore: Bool?
    public var targetOnCurrentSpaceAfter: Bool?
    public var spaceSwitched: Bool
    public var focusStolen: Bool
    public var details: String?
    public var elapsedMs: Int
}

public struct FocusReceipt: Equatable, Sendable {
    public var frontmostAppBefore: String
    public var frontmostAppAfter: String
    public var focusStolen: Bool
    public var spaceSwitched: Bool
    public var targetOnCurrentSpaceBefore: Bool?
    public var targetOnCurrentSpaceAfter: Bool?
    public var subSteps: [String]

    public init(
        frontmostAppBefore: String,
        frontmostAppAfter: String,
        focusStolen: Bool,
        spaceSwitched: Bool,
        targetOnCurrentSpaceBefore: Bool? = nil,
        targetOnCurrentSpaceAfter: Bool? = nil,
        subSteps: [String] = []
    ) {
        self.frontmostAppBefore = frontmostAppBefore
        self.frontmostAppAfter = frontmostAppAfter
        self.focusStolen = focusStolen
        self.spaceSwitched = spaceSwitched
        self.targetOnCurrentSpaceBefore = targetOnCurrentSpaceBefore
        self.targetOnCurrentSpaceAfter = targetOnCurrentSpaceAfter
        self.subSteps = subSteps
    }
}

public final class SpaceFocusMonitor: @unchecked Sendable {
    public static let shared = SpaceFocusMonitor()

    private struct CommandFocusContext {
        let commandName: String
        let startSnapshot: StateSnapshot
        var subSteps: [String] = []
        var spaceSwitched: Bool = false
        var focusStolen: Bool = false
    }

    private let lock = NSLock()
    private var spaceChangeCounter: Int = 0
    private var recentActivations: [(timestamp: Date, appName: String, pid: Int32)] = []
    private var activeContexts: [UUID: CommandFocusContext] = [:]
    private var lastFallbackContextId: UUID? = nil

    public struct StateSnapshot: Sendable {
        public let frontmostPid: Int32
        public let frontmostAppName: String
        public let targetPid: Int32?
        public let targetWindowID: UInt32?
        public let targetOnCurrentSpace: Bool?
        public let spaceChangeCounter: Int
        public let onScreenLayer0Windows: Set<UInt32>
    }

    public var traceFileURL: URL {
        AuditAndSecurityGuard.shared.baseDirectory.appendingPathComponent("space_focus_trace.jsonl")
    }

    private init() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.spaceChangeCounter += 1
            for id in self.activeContexts.keys {
                self.activeContexts[id]?.spaceSwitched = true
                self.activeContexts[id]?.subSteps.append("⚠️NSWorkspace.activeSpaceDidChangeNotification")
            }
            self.lock.unlock()
        }
        nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let self else { return }
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let name = app?.localizedName ?? "Unknown"
            let pid = app?.processIdentifier ?? 0
            self.lock.lock()
            self.recentActivations.append((Date(), name, pid))
            if self.recentActivations.count > 50 {
                self.recentActivations.removeFirst(self.recentActivations.count - 50)
            }
            if pid != 0 {
                for id in self.activeContexts.keys {
                    if let startSnap = self.activeContexts[id]?.startSnapshot, pid != startSnap.frontmostPid {
                        self.activeContexts[id]?.focusStolen = true
                        self.activeContexts[id]?.subSteps.append("⚠️AppActivated(\(name)#\(pid))")
                    }
                }
            }
            self.lock.unlock()
        }
    }

    /// Returns true if `windowID` (or any layer-0 window belonging to `pid` when `windowID == 0`)
    /// is present on the user's currently active macOS Space (`.optionOnScreenOnly`).
    public func isWindowOnCurrentSpace(windowID: UInt32, pid: Int32? = nil) -> Bool {
        guard let onScreenList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        if windowID > 0 {
            return onScreenList.contains { dict in
                (dict[kCGWindowNumber as String] as? UInt32) == windowID
            }
        }
        if let tPid = pid, tPid > 0 {
            return onScreenList.contains { dict in
                guard (dict[kCGWindowOwnerPID as String] as? Int32) == tPid,
                      let layer = dict[kCGWindowLayer as String] as? Int,
                      layer == 0,
                      let bounds = dict[kCGWindowBounds as String] as? [String: CGFloat] else {
                    return false
                }
                return (bounds["Width"] ?? 0) >= 80 && (bounds["Height"] ?? 0) >= 80
            }
        }
        return false
    }

    public func captureSnapshot(targetPid: Int32? = nil, targetWindowID: UInt32? = nil) -> StateSnapshot {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontPid = frontApp?.processIdentifier ?? 0
        let frontName = frontApp?.localizedName ?? "Unknown"
        let onScreenList = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var layer0Wins = Set<UInt32>()
        for dict in onScreenList {
            if let layer = dict[kCGWindowLayer as String] as? Int, layer == 0,
               let wid = dict[kCGWindowNumber as String] as? UInt32 {
                layer0Wins.insert(wid)
            }
        }
        let effWid = targetWindowID ?? (targetPid.flatMap { SyntheticFocusEnforcer.shared.pinnedWindowID(forPid: $0) })
        let onCurrSpace: Bool? = {
            if let wid = effWid, wid > 0 {
                return layer0Wins.contains(wid)
            }
            if let pid = targetPid, pid > 0 {
                return isWindowOnCurrentSpace(windowID: 0, pid: pid)
            }
            return nil
        }()
        lock.lock()
        let sc = spaceChangeCounter
        lock.unlock()
        return StateSnapshot(
            frontmostPid: frontPid,
            frontmostAppName: "\(frontName)(\(frontPid))",
            targetPid: targetPid,
            targetWindowID: effWid,
            targetOnCurrentSpace: onCurrSpace,
            spaceChangeCounter: sc,
            onScreenLayer0Windows: layer0Wins
        )
    }

    @discardableResult
    public func beginCommandContext(_ command: String, targetPid: Int32? = nil, targetWindowID: UInt32? = nil) -> UUID {
        let snap = captureSnapshot(targetPid: targetPid, targetWindowID: targetWindowID)
        let token = UUID()
        lock.lock()
        activeContexts[token] = CommandFocusContext(commandName: command, startSnapshot: snap)
        lastFallbackContextId = token
        lock.unlock()
        return token
    }

    public func endCommandContext(_ token: UUID) {
        lock.lock()
        activeContexts.removeValue(forKey: token)
        if lastFallbackContextId == token {
            lastFallbackContextId = nil
        }
        lock.unlock()
    }

    public func beginCommand(_ command: String, targetPid: Int32? = nil, targetWindowID: UInt32? = nil) {
        _ = beginCommandContext(command, targetPid: targetPid, targetWindowID: targetWindowID)
    }

    private func activeTokenLocked() -> UUID? {
        if let current = ExecutionSessionContext.currentFocusToken, activeContexts[current] != nil {
            return current
        }
        if let fallback = lastFallbackContextId, activeContexts[fallback] != nil {
            return fallback
        }
        return nil
    }

    @discardableResult
    public func traceSubStep<T>(
        _ subStep: String,
        targetPid: Int32? = nil,
        windowID: UInt32? = nil,
        details: String? = nil,
        block: () throws -> T
    ) rethrows -> T {
        let start = Date()
        let before = captureSnapshot(targetPid: targetPid, targetWindowID: windowID)
        let result = try block()
        let after = captureSnapshot(targetPid: targetPid, targetWindowID: windowID)
        let ms = Int(Date().timeIntervalSince(start) * 1000)

        let targetMovedToCurrentSpace = (before.targetOnCurrentSpace == false && after.targetOnCurrentSpace == true)
        let spaceSwitched = (after.spaceChangeCounter > before.spaceChangeCounter) || targetMovedToCurrentSpace
        let focusStolen = (before.frontmostPid != after.frontmostPid)

        lock.lock()
        let token = activeTokenLocked()
        let cmd = token.flatMap { activeContexts[$0]?.commandName } ?? "direct"
        var stepTag = "\(subStep)(\(ms)ms"
        if let onSpace = before.targetOnCurrentSpace {
            stepTag += onSpace ? ",sameSpace" : ",crossSpace"
        }
        if spaceSwitched {
            stepTag += ",⚠️SPACE_SWITCH"
            if let token { activeContexts[token]?.spaceSwitched = true }
        }
        if focusStolen {
            stepTag += ",⚠️FOCUS_STOLEN:\(before.frontmostAppName)->\(after.frontmostAppName)"
            if let token { activeContexts[token]?.focusStolen = true }
        }
        stepTag += ")"
        if let token {
            activeContexts[token]?.subSteps.append(stepTag)
        }
        lock.unlock()

        let entry = SpaceFocusTraceEntry(
            timestamp: ISO8601DateFormatter().string(from: Date()),
            command: cmd,
            subStep: subStep,
            targetPid: targetPid ?? before.targetPid,
            targetWindowID: windowID ?? before.targetWindowID,
            frontmostAppBefore: before.frontmostAppName,
            frontmostAppAfter: after.frontmostAppName,
            targetOnCurrentSpaceBefore: before.targetOnCurrentSpace,
            targetOnCurrentSpaceAfter: after.targetOnCurrentSpace,
            spaceSwitched: spaceSwitched,
            focusStolen: focusStolen,
            details: details,
            elapsedMs: ms
        )
        appendTraceEntry(entry)
        return result
    }

    public func recordSubStepMarker(_ marker: String) {
        lock.lock()
        if let token = activeTokenLocked() {
            activeContexts[token]?.subSteps.append(marker)
        }
        lock.unlock()
    }

    public func captureReceipt(
        for token: UUID? = nil,
        targetPid: Int32? = nil,
        targetWindowID: UInt32? = nil
    ) -> FocusReceipt {
        let sessionSnap = ElementSnapshotStore.shared.currentSnapshot()
        let endSnap = captureSnapshot(
            targetPid: targetPid ?? sessionSnap?.activePid,
            targetWindowID: targetWindowID ?? sessionSnap?.windowID
        )
        lock.lock()
        let resolvedToken = token ?? activeTokenLocked()
        let ctx = resolvedToken.flatMap { activeContexts[$0] }
        lock.unlock()

        let startSnap = ctx?.startSnapshot ?? endSnap
        let didSwitchSpace = (ctx?.spaceSwitched ?? false) || (endSnap.spaceChangeCounter > startSnap.spaceChangeCounter)
        let didStealFocus = (ctx?.focusStolen ?? false) || (startSnap.frontmostPid != endSnap.frontmostPid)

        return FocusReceipt(
            frontmostAppBefore: startSnap.frontmostAppName,
            frontmostAppAfter: endSnap.frontmostAppName,
            focusStolen: didStealFocus,
            spaceSwitched: didSwitchSpace,
            targetOnCurrentSpaceBefore: startSnap.targetOnCurrentSpace ?? endSnap.targetOnCurrentSpace,
            targetOnCurrentSpaceAfter: endSnap.targetOnCurrentSpace,
            subSteps: ctx?.subSteps ?? []
        )
    }

    public func enrichAuditRecord(_ record: inout AuditRecord) {
        let receipt = captureReceipt(targetWindowID: record.windowID)
        record.frontmostAppBefore = receipt.frontmostAppBefore
        record.frontmostAppAfter = receipt.frontmostAppAfter
        record.targetOnCurrentSpaceBefore = receipt.targetOnCurrentSpaceBefore
        record.targetOnCurrentSpaceAfter = receipt.targetOnCurrentSpaceAfter
        record.spaceSwitched = receipt.spaceSwitched
        record.focusStolen = receipt.focusStolen
        if !receipt.subSteps.isEmpty {
            record.subSteps = receipt.subSteps
        }
    }

    public func currentCommandFlags(for token: UUID? = nil) -> (spaceSwitched: Bool, focusStolen: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let resolvedToken = token ?? activeTokenLocked()
        guard let ctx = resolvedToken.flatMap({ activeContexts[$0] }) else {
            return (false, false)
        }
        return (ctx.spaceSwitched, ctx.focusStolen)
    }

    private func appendTraceEntry(_ entry: SpaceFocusTraceEntry) {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(entry),
              var line = String(data: data, encoding: .utf8) else {
            return
        }
        line.append("\n")
        guard let lineData = line.data(using: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        if FileManager.default.fileExists(atPath: traceFileURL.path) {
            if let handle = try? FileHandle(forWritingTo: traceFileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: lineData)
            }
        } else {
            try? lineData.write(to: traceFileURL, options: .atomic)
        }
    }
}

public struct AuditRecord: Codable, Sendable {
    public var timestamp: String
    public var command: String
    public var app: String?
    public var windowID: UInt32?
    public var target: String?
    public var point: ScreenPoint?
    public var success: Bool
    public var details: String?
    public var elapsedMs: Int
    public var frontmostAppBefore: String?
    public var frontmostAppAfter: String?
    public var targetOnCurrentSpaceBefore: Bool?
    public var targetOnCurrentSpaceAfter: Bool?
    public var spaceSwitched: Bool?
    public var focusStolen: Bool?
    public var subSteps: [String]?

    public init(
        timestamp: String = ISO8601DateFormatter().string(from: Date()),
        command: String,
        app: String? = nil,
        windowID: UInt32? = nil,
        target: String? = nil,
        point: ScreenPoint? = nil,
        success: Bool,
        details: String? = nil,
        elapsedMs: Int,
        frontmostAppBefore: String? = nil,
        frontmostAppAfter: String? = nil,
        targetOnCurrentSpaceBefore: Bool? = nil,
        targetOnCurrentSpaceAfter: Bool? = nil,
        spaceSwitched: Bool? = nil,
        focusStolen: Bool? = nil,
        subSteps: [String]? = nil
    ) {
        self.timestamp = timestamp
        self.command = command
        self.app = app
        self.windowID = windowID
        self.target = target
        self.point = point
        self.success = success
        self.details = details
        self.elapsedMs = elapsedMs
        self.frontmostAppBefore = frontmostAppBefore
        self.frontmostAppAfter = frontmostAppAfter
        self.targetOnCurrentSpaceBefore = targetOnCurrentSpaceBefore
        self.targetOnCurrentSpaceAfter = targetOnCurrentSpaceAfter
        self.spaceSwitched = spaceSwitched
        self.focusStolen = focusStolen
        self.subSteps = subSteps
    }
}

public enum PiPLayoutMode: String, Codable, CaseIterable, Equatable, Sendable, Identifiable {
    case stacked = "stacked"
    case tabbed = "tabbed"
    case grid2x2 = "grid2x2"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .stacked: return "纵向堆叠"
        case .tabbed: return "标签切换"
        case .grid2x2: return "四宫格"
        }
    }

    public static func parse(_ raw: String) -> PiPLayoutMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "stacked", "stack": return .stacked
        case "tabbed", "tab", "tabs": return .tabbed
        case "grid2x2", "grid", "2x2", "grid2×2": return .grid2x2
        default: return nil
        }
    }
}

public struct OCUSecurityConfig: Codable, Equatable, Sendable {
    public var allowedApps: [String]
    public var blockedApps: [String]
    public var auditLoggingEnabled: Bool
    public var autoPostActionDiff: Bool
    public var interactiveAppConsent: Bool
    public var pipLayoutMode: PiPLayoutMode
    public var pipWindowWidth: Double

    public static let defaultPiPWindowWidth: Double = 300.0
    public static let minPiPWindowWidth: Double = 220.0
    public static let maxPiPWindowWidth: Double = 480.0

    public static func clampPiPWindowWidth(_ value: Double) -> Double {
        max(minPiPWindowWidth, min(maxPiPWindowWidth, value)).rounded()
    }

    public static let defaultAllowedApps: [String] = [
        "WeChat",
        "iPhone Mirroring",
        "Google Chrome",
        "Android Studio",
        "Safari"
    ]

    public static let defaultBlockedApps: [String] = [
        "1Password",
        "Keychain Access",
        "钥匙串访问",
        "Bitwarden",
        "LastPass",
        "KeePassXC",
        "Passwords",
        "密码"
    ]

    enum CodingKeys: String, CodingKey {
        case allowedApps
        case blockedApps
        case auditLoggingEnabled
        case autoPostActionDiff
        case interactiveAppConsent
        case pipLayoutMode = "pip_layout_mode"
        case pipWindowWidth = "pip_window_width"
    }

    public init(
        allowedApps: [String] = Self.defaultAllowedApps,
        blockedApps: [String] = Self.defaultBlockedApps,
        auditLoggingEnabled: Bool = true,
        autoPostActionDiff: Bool = true,
        interactiveAppConsent: Bool = false,
        pipLayoutMode: PiPLayoutMode = .stacked,
        pipWindowWidth: Double = Self.defaultPiPWindowWidth
    ) {
        self.allowedApps = allowedApps
        self.blockedApps = blockedApps
        self.auditLoggingEnabled = auditLoggingEnabled
        self.autoPostActionDiff = autoPostActionDiff
        self.interactiveAppConsent = interactiveAppConsent
        self.pipLayoutMode = pipLayoutMode
        self.pipWindowWidth = Self.clampPiPWindowWidth(pipWindowWidth)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        allowedApps = try container.decodeIfPresent([String].self, forKey: .allowedApps) ?? Self.defaultAllowedApps
        blockedApps = try container.decodeIfPresent([String].self, forKey: .blockedApps) ?? Self.defaultBlockedApps
        auditLoggingEnabled = try container.decodeIfPresent(Bool.self, forKey: .auditLoggingEnabled) ?? true
        autoPostActionDiff = try container.decodeIfPresent(Bool.self, forKey: .autoPostActionDiff) ?? true
        interactiveAppConsent = try container.decodeIfPresent(Bool.self, forKey: .interactiveAppConsent) ?? false
        pipLayoutMode = try container.decodeIfPresent(PiPLayoutMode.self, forKey: .pipLayoutMode) ?? .stacked
        let rawWidth = try container.decodeIfPresent(Double.self, forKey: .pipWindowWidth) ?? Self.defaultPiPWindowWidth
        pipWindowWidth = Self.clampPiPWindowWidth(rawWidth)
    }
}

public final class AuditAndSecurityGuard: @unchecked Sendable {
    public static let shared = AuditAndSecurityGuard()

    private let lock = NSLock()
    private let baseDirectoryOverride: URL?
    private var cachedConfig: OCUSecurityConfig?
    private var cachedConfigModDate: Date?
    private var cachedConfigPath: String?
    private var sessionApprovedApps: Set<String> = []
    private var sessionDeniedApps: Set<String> = []

    public var baseDirectory: URL {
        let dir: URL
        if let override = baseDirectoryOverride {
            dir = override
        } else if let custom = ProcessInfo.processInfo.environment["CUX_HOME_DIR"], !custom.isEmpty {
            dir = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".computerusex", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public var configFileURL: URL {
        baseDirectory.appendingPathComponent("config.json")
    }

    public var auditFileURL: URL {
        baseDirectory.appendingPathComponent("audit.jsonl")
    }

    public init(baseDirectory: URL? = nil) {
        self.baseDirectoryOverride = baseDirectory
    }

    private func fileModificationDate(at url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
    }

    public func loadConfig(reloadFromDisk: Bool = false) -> OCUSecurityConfig {
        let cfgURL = configFileURL
        let path = cfgURL.path
        let diskModDate = fileModificationDate(at: cfgURL)

        lock.lock()
        defer { lock.unlock() }
        if !reloadFromDisk,
           let cached = cachedConfig,
           cachedConfigPath == path,
           cachedConfigModDate == diskModDate {
            return cached
        }
        if let data = try? Data(contentsOf: cfgURL),
           let decoded = try? JSONDecoder().decode(OCUSecurityConfig.self, from: data) {
            cachedConfig = decoded
            cachedConfigPath = path
            cachedConfigModDate = diskModDate
            return decoded
        }
        let defaultCfg = OCUSecurityConfig()
        cachedConfig = defaultCfg
        cachedConfigPath = path
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let encoded = try? encoder.encode(defaultCfg) {
            try? encoded.write(to: cfgURL, options: .atomic)
            cachedConfigModDate = fileModificationDate(at: cfgURL)
        }
        return defaultCfg
    }

    @discardableResult
    public func updatePiPSettings(
        layoutMode: PiPLayoutMode? = nil,
        windowWidth: Double? = nil,
        emitHUD: Bool = true
    ) -> OCUSecurityConfig {
        var cfg = loadConfig(reloadFromDisk: true)
        if let layoutMode {
            cfg.pipLayoutMode = layoutMode
        }
        if let windowWidth {
            cfg.pipWindowWidth = OCUSecurityConfig.clampPiPWindowWidth(windowWidth)
        }
        saveConfig(cfg)
        if emitHUD {
            KillSwitchMonitor.shared.emitHUDEvent(
                .pipConfigChanged(layoutMode: cfg.pipLayoutMode, windowWidth: cfg.pipWindowWidth)
            )
        }
        return cfg
    }

    /// Verifies that the target application is not on the sensitive credential/password manager blocklist
    /// unless explicitly added to `allowedApps` in `~/.opencomputeruse/config.json`.
    public func verifyAppAllowed(appName: String?, bundleId: String? = nil) throws {
        guard let name = appName, !name.isEmpty else { return }
        let config = loadConfig()
        let lowerName = name.lowercased()
        let lowerBundle = bundleId?.lowercased() ?? ""

        // Explicit allowlist overrides default blocklist
        if config.allowedApps.contains(where: {
            let pat = $0.lowercased()
            return lowerName.contains(pat) || (!lowerBundle.isEmpty && lowerBundle.contains(pat))
        }) {
            return
        }

        if config.blockedApps.contains(where: {
            let pat = $0.lowercased()
            return lowerName == pat || lowerName.contains(pat) || (!lowerBundle.isEmpty && lowerBundle.contains(pat))
        }) {
            throw OCUError(
                code: .blockedApp,
                message: "Access to sensitive application '\(name)' is blocked by ComputerUseX security guardrail.",
                recoveryHint: "Add '\(name)' to 'allowedApps' in ~/.computerusex/config.json if you explicitly want to automate it."
            )
        }

        // Per-App First-Time Interactive Consent Modal (when interactiveAppConsent is enabled)
        if config.interactiveAppConsent {
            lock.lock()
            let alreadyApproved = sessionApprovedApps.contains(lowerName)
            let alreadyDenied = sessionDeniedApps.contains(lowerName)
            lock.unlock()

            if alreadyDenied {
                throw OCUError(
                    code: .blockedApp,
                    message: "User denied ComputerUseX access to application '\(name)' for this session.",
                    recoveryHint: "Run 'cux allow-app \"\(name)\"' to grant access."
                )
            }

            if !alreadyApproved {
                let operatorIdentity = SessionBillingManager.shared.detectCurrentOperator()
                let granted = promptInteractiveAppConsent(
                    appName: name,
                    agentName: operatorIdentity.agentName,
                    modelName: operatorIdentity.modelName
                )
                if !granted {
                    throw OCUError(
                        code: .blockedApp,
                        message: "User declined interactive permission to operate '\(name)'.",
                        recoveryHint: "Approve the prompt or run 'cux allow-app \"\(name)\"'."
                    )
                }
            }
        }
    }

    public func setInteractiveConsentEnabled(_ enabled: Bool) {
        var cfg = loadConfig()
        cfg.interactiveAppConsent = enabled
        saveConfig(cfg)
    }

    public func saveConfig(_ config: OCUSecurityConfig) {
        var sanitized = config
        sanitized.pipWindowWidth = OCUSecurityConfig.clampPiPWindowWidth(config.pipWindowWidth)
        let cfgURL = configFileURL
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encoded = try? encoder.encode(sanitized)

        lock.lock()
        if let data = encoded {
            try? data.write(to: cfgURL, options: .atomic)
        }
        cachedConfig = sanitized
        cachedConfigPath = cfgURL.path
        cachedConfigModDate = fileModificationDate(at: cfgURL)
        lock.unlock()
    }

    public func updateAppPermission(appName: String, allow: Bool) -> ActionOutcome {
        var cfg = loadConfig()
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        lock.lock()
        if allow {
            sessionApprovedApps.insert(lower)
            sessionDeniedApps.remove(lower)
        } else {
            sessionDeniedApps.insert(lower)
            sessionApprovedApps.remove(lower)
        }
        lock.unlock()

        if allow {
            if !cfg.allowedApps.contains(where: { $0.lowercased() == lower }) {
                cfg.allowedApps.append(trimmed)
            }
            cfg.blockedApps.removeAll(where: { $0.lowercased() == lower })
        } else {
            if !cfg.blockedApps.contains(where: { $0.lowercased() == lower }) {
                cfg.blockedApps.append(trimmed)
            }
            cfg.allowedApps.removeAll(where: { $0.lowercased() == lower })
        }
        saveConfig(cfg)
        return ActionOutcome(
            action: allow ? "allow_app" : "block_app",
            targetDescription: "\(allow ? "Allowed" : "Blocked") app '\(trimmed)' in security policy",
            details: "Saved to \(configFileURL.path)",
            elapsedMs: 2
        )
    }

    public func removeAllowedApp(_ appName: String) {
        var cfg = loadConfig()
        let lower = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        cfg.allowedApps.removeAll { $0.lowercased() == lower }
        lock.lock()
        sessionApprovedApps.remove(lower)
        lock.unlock()
        saveConfig(cfg)
    }

    public func removeBlockedApp(_ appName: String) {
        var cfg = loadConfig()
        let lower = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        cfg.blockedApps.removeAll { $0.lowercased() == lower }
        lock.lock()
        sessionDeniedApps.remove(lower)
        lock.unlock()
        saveConfig(cfg)
    }

    /// Displays a native macOS modal authorization dialog on first access to an unapproved application.
    public func promptInteractiveAppConsent(appName: String, agentName: String, modelName: String) -> Bool {
        final class ConsentBox: @unchecked Sendable {
            var responseCode: NSApplication.ModalResponse = .alertThirdButtonReturn
        }
        let box = ConsentBox()
        let runModalBlock = {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "🤖 \(agentName) 请求操控「\(appName)」"
            alert.informativeText = """
            当前操作者: \(agentName)
            使用模型: \(modelName)
            目标应用: \(appName)

            是否允许该 Agent 通过 ComputerUseX 扫描并操作「\(appName)」？
            """
            alert.addButton(withTitle: "允许并加入白名单 (Always Allow)")
            alert.addButton(withTitle: "仅本次会话允许 (Allow Once)")
            alert.addButton(withTitle: "拒绝拦截 (Deny)")
            NSApp?.activate(ignoringOtherApps: true)
            box.responseCode = alert.runModal()
        }

        if Thread.isMainThread {
            runModalBlock()
        } else {
            DispatchQueue.main.sync(execute: runModalBlock)
        }

        let lower = appName.lowercased()
        switch box.responseCode {
        case .alertFirstButtonReturn:
            _ = updateAppPermission(appName: appName, allow: true)
            return true
        case .alertSecondButtonReturn:
            lock.lock()
            sessionApprovedApps.insert(lower)
            lock.unlock()
            return true
        default:
            lock.lock()
            sessionDeniedApps.insert(lower)
            lock.unlock()
            return false
        }
    }

    public func recordAudit(_ record: AuditRecord) {
        let config = loadConfig()
        guard config.auditLoggingEnabled else { return }
        var enriched = record
        SpaceFocusMonitor.shared.enrichAuditRecord(&enriched)
        lock.lock()
        defer { lock.unlock() }

        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(enriched),
              var line = String(data: data, encoding: .utf8) else {
            return
        }
        line.append("\n")
        guard let lineData = line.data(using: .utf8) else { return }

        if FileManager.default.fileExists(atPath: auditFileURL.path) {
            if let handle = try? FileHandle(forWritingTo: auditFileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: lineData)
            }
        } else {
            try? lineData.write(to: auditFileURL, options: .atomic)
        }
    }

    public func recentAuditRecords(limit: Int = 25) -> [AuditRecord] {
        lock.lock()
        defer { lock.unlock() }
        guard let content = try? String(contentsOf: auditFileURL, encoding: .utf8) else {
            return []
        }
        let lines = content.split(separator: "\n").suffix(max(1, limit))
        let decoder = JSONDecoder()
        return lines.compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? decoder.decode(AuditRecord.self, from: data)
        }
    }

    /// One-line MCP & Skill configuration installer for Claude Code/Desktop, Codex, Gemini/Antigravity, Cursor, Windsurf, OpenClaw, OpenCode, Pi, MiniMaxCode, and Harness.
    public func installMCPConfiguration(target: String = "all", binaryPath: String? = nil) throws -> ActionOutcome {
        let resolvedBin: String = {
            if let custom = binaryPath, !custom.isEmpty { return custom }
            let appBin = "/Applications/ComputerUseX.app/Contents/MacOS/cux"
            if FileManager.default.fileExists(atPath: appBin) { return appBin }
            let localBin = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/cux").path
            if FileManager.default.fileExists(atPath: localBin) { return localBin }
            return CommandLine.arguments.first ?? localBin
        }()

        let home = FileManager.default.homeDirectoryForCurrentUser
        let lowerTarget = target.lowercased()
        var updatedPaths: [String] = []

        func buildSkillMarkdown(forAgent agentLabel: String) -> String {
            return """
            ---
            name: computer-use-x
            description: "Controls macOS GUI applications and desktop interfaces in the background without stealing mouse focus using ComputerUseX (`cux`) hybrid perception (AXUIElement + Apple Vision OCR + SoM), persistent Live PiP preview window, and session billing."
            disable-model-invocation: false
            ---

            # ComputerUseX (`cux`) — Zero-Focus Desktop Computer Use Skill

            Use `cux_*` MCP tools (`cux_snapshot`, `cux_apps`, `cux_click`, `cux_type`, `cux_batch`, `cux_browser`, `cux_bill`) or the `cux` CLI (`\(resolvedBin)`) with `--agent "\(agentLabel)"` to inspect and operate macOS apps in the background without hijacking the user's physical mouse cursor or foreground window.

            ## Zero-Focus & Non-Interruption Rules (CRITICAL)
            - **NEVER run bare `open <folder>`, `open -R <file>`, `open -a Finder`, or `osascript -e 'tell application ... to activate'` in shell**: macOS Finder ignores `-g` on folder paths and yanks Finder in front of the user's active foreground app (e.g. Feishu / IDE).
            - **File/Icon Inspection First**: To inspect `.app` bundles, shortcut aliases, `Info.plist`, `.icns`, or custom `Icon\\r` resources, use headless CLI tools (`sips`, `plutil`, `mdls`, `qlmanage -t`) instead of opening Finder windows.
            - **Background Folder Access**: When a live Finder GUI window is genuinely required, open it via `cux_apps(app: "Finder", path: "<folder>")` or `\(resolvedBin) apps --app Finder --path "<folder>"` (never pass `focus: true` unless the user explicitly asked to bring a window to the front).

            ## Core CLI Workflow
            ```bash
            # 1. Inspect target app UI in background (assigns @e1..@eN references)
            \(resolvedBin) snapshot --app com.tencent.xinWeChat --compact --agent "\(agentLabel)"

            # 2. Use a fresh native AX ref for WeChat's top-left search field, not the message editor
            \(resolvedBin) type @e5 "Bart" --clear --require-focus --agent "\(agentLabel)"

            # 3. Inspect search results in a fresh snapshot of the same window, then finish
            \(resolvedBin) bill --finish --agent "\(agentLabel)"
            ```

            `query` filters the visible UI; it does not search contacts. For search, verify the keyword is in the search field and inspect the loaded results. Never use targetless typing, force, submit, or Return. If only OCR can see the field or focus cannot be confirmed, ask the user to open and fill search manually before reading results. Do not switch Spaces automatically.
            """
        }

        func installSkillFile(at skillDir: URL, agentLabel: String) throws {
            try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
            let skillFileURL = skillDir.appendingPathComponent("SKILL.md")
            try buildSkillMarkdown(forAgent: agentLabel).write(to: skillFileURL, atomically: true, encoding: .utf8)
            updatedPaths.append(skillFileURL.path)
        }

        func upsertJSONMCPServer(at fileURL: URL) throws {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            var root: [String: Any] = [:]
            if let existingData = try? Data(contentsOf: fileURL),
               let obj = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
                root = obj
            }
            var mcpServers = (root["mcpServers"] as? [String: Any]) ?? [:]
            mcpServers["computer-use-x"] = [
                "command": resolvedBin,
                "args": ["mcp"]
            ]
            root["mcpServers"] = mcpServers
            let outData = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
            try outData.write(to: fileURL, options: .atomic)
            updatedPaths.append(fileURL.path)
        }

        // Universal Agent Skills Hub (~/.agents/skills/computer-use-x/SKILL.md)
        if lowerTarget == "all" {
            try? installSkillFile(
                at: home.appendingPathComponent(".agents/skills/computer-use-x", isDirectory: true),
                agentLabel: "Agent"
            )
        }

        if lowerTarget == "all" || lowerTarget == "claude" {
            try upsertJSONMCPServer(at: home.appendingPathComponent(".claude.json"))
            try? installSkillFile(
                at: home.appendingPathComponent(".claude/skills/computer-use-x", isDirectory: true),
                agentLabel: "Claude Code"
            )
            let claudeDesktopDir = home.appendingPathComponent("Library/Application Support/Claude", isDirectory: true)
            if FileManager.default.fileExists(atPath: claudeDesktopDir.path) {
                try? upsertJSONMCPServer(at: claudeDesktopDir.appendingPathComponent("claude_desktop_config.json"))
            }
        }
        if lowerTarget == "all" || lowerTarget == "gemini" || lowerTarget == "antigravity" {
            try upsertJSONMCPServer(at: home.appendingPathComponent(".gemini/settings.json"))
            let agyDir = home.appendingPathComponent(".gemini/antigravity", isDirectory: true)
            if FileManager.default.fileExists(atPath: agyDir.path) {
                try? upsertJSONMCPServer(at: agyDir.appendingPathComponent("mcp_config.json"))
            }
        }
        if lowerTarget == "all" || lowerTarget == "cursor" {
            try upsertJSONMCPServer(at: home.appendingPathComponent(".cursor/mcp.json"))
        }
        if lowerTarget == "all" || lowerTarget == "windsurf" {
            let wsDir = home.appendingPathComponent(".codeium/windsurf", isDirectory: true)
            if lowerTarget == "windsurf" || FileManager.default.fileExists(atPath: wsDir.path) {
                try upsertJSONMCPServer(at: wsDir.appendingPathComponent("mcp_config.json"))
            }
        }
        if lowerTarget == "all" || lowerTarget == "openclaw" {
            let openclawDir = home.appendingPathComponent(".openclaw", isDirectory: true)
            if lowerTarget == "openclaw" || FileManager.default.fileExists(atPath: openclawDir.path) {
                try installSkillFile(
                    at: openclawDir.appendingPathComponent("skills/computer-use-x", isDirectory: true),
                    agentLabel: "OpenClaw"
                )
                let openclawJSON = openclawDir.appendingPathComponent("openclaw.json")
                var root: [String: Any] = [:]
                if let existingData = try? Data(contentsOf: openclawJSON),
                   let obj = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
                    root = obj
                }
                var mcpDict = (root["mcp"] as? [String: Any]) ?? [:]
                var serversDict = (mcpDict["servers"] as? [String: Any]) ?? [:]
                serversDict["computer-use-x"] = [
                    "command": resolvedBin,
                    "args": ["mcp"]
                ]
                mcpDict["servers"] = serversDict
                root["mcp"] = mcpDict
                if let outData = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
                    try? outData.write(to: openclawJSON, options: .atomic)
                    updatedPaths.append(openclawJSON.path)
                }
            }
        }
        if lowerTarget == "all" || lowerTarget == "opencode" {
            let opencodeConfigDir = home.appendingPathComponent(".config/opencode", isDirectory: true)
            if lowerTarget == "opencode" || FileManager.default.fileExists(atPath: opencodeConfigDir.path) || FileManager.default.fileExists(atPath: home.appendingPathComponent(".opencode").path) {
                try installSkillFile(
                    at: opencodeConfigDir.appendingPathComponent("skills/computer-use-x", isDirectory: true),
                    agentLabel: "OpenCode"
                )
                let opencodeJSON = opencodeConfigDir.appendingPathComponent("opencode.json")
                var root: [String: Any] = [:]
                if let existingData = try? Data(contentsOf: opencodeJSON),
                   let obj = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] {
                    root = obj
                }
                var mcpDict = (root["mcp"] as? [String: Any]) ?? [:]
                mcpDict["computer-use-x"] = [
                    "type": "local",
                    "command": [resolvedBin, "mcp"],
                    "enabled": true
                ]
                root["mcp"] = mcpDict
                if let outData = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
                    try? outData.write(to: opencodeJSON, options: .atomic)
                    updatedPaths.append(opencodeJSON.path)
                }
            }
        }
        if lowerTarget == "all" || lowerTarget == "pi" {
            let piDir = home.appendingPathComponent(".pi/agent", isDirectory: true)
            if lowerTarget == "pi" || FileManager.default.fileExists(atPath: home.appendingPathComponent(".pi").path) {
                try installSkillFile(
                    at: piDir.appendingPathComponent("skills/computer-use-x", isDirectory: true),
                    agentLabel: "Pi"
                )
                try upsertJSONMCPServer(at: piDir.appendingPathComponent("mcp.json"))
            }
        }
        if lowerTarget == "all" || lowerTarget == "minimax" || lowerTarget == "minimaxcode" || lowerTarget == "mmx" {
            let minimaxDir = home.appendingPathComponent(".minimax-code", isDirectory: true)
            if lowerTarget != "all" || FileManager.default.fileExists(atPath: minimaxDir.path) {
                try installSkillFile(
                    at: minimaxDir.appendingPathComponent("skills/computer-use-x", isDirectory: true),
                    agentLabel: "MiniMaxCode"
                )
                try upsertJSONMCPServer(at: minimaxDir.appendingPathComponent("mcp.json"))
            }
        }
        if lowerTarget == "all" || lowerTarget == "harness" || lowerTarget == "hermes" {
            let harnessDir = home.appendingPathComponent(".harness", isDirectory: true)
            if lowerTarget == "harness" || FileManager.default.fileExists(atPath: harnessDir.path) {
                try installSkillFile(
                    at: harnessDir.appendingPathComponent("skills/computer-use-x", isDirectory: true),
                    agentLabel: "Harness"
                )
                try upsertJSONMCPServer(at: harnessDir.appendingPathComponent("mcp.json"))
            }
            let hermesDir = home.appendingPathComponent(".hermes", isDirectory: true)
            if lowerTarget == "hermes" || FileManager.default.fileExists(atPath: hermesDir.path) {
                try installSkillFile(
                    at: hermesDir.appendingPathComponent("skills/computer-use-x", isDirectory: true),
                    agentLabel: "Harness"
                )
                let hermesYAML = hermesDir.appendingPathComponent("config.yaml")
                var yamlText = (try? String(contentsOf: hermesYAML, encoding: .utf8)) ?? ""
                if !yamlText.contains("computer-use-x:") {
                    if !yamlText.contains("mcp_servers:") {
                        yamlText.append("\nmcp_servers:\n")
                    }
                    yamlText.append("""
                      computer-use-x:
                        command: "\(resolvedBin)"
                        args: ["mcp"]
                        enabled: true
                    """)
                    try? yamlText.write(to: hermesYAML, atomically: true, encoding: .utf8)
                    updatedPaths.append(hermesYAML.path)
                }
            }
        }
        if lowerTarget == "all" || lowerTarget == "codex" {
            let codexDir = home.appendingPathComponent(".codex", isDirectory: true)
            let codexURL = codexDir.appendingPathComponent("config.toml")
            try FileManager.default.createDirectory(
                at: codexDir,
                withIntermediateDirectories: true
            )

            // 1. Install Codex Skill (~/.codex/skills/computer-use-x/SKILL.md)
            let skillDir = codexDir.appendingPathComponent("skills/computer-use-x", isDirectory: true)
            try FileManager.default.createDirectory(at: skillDir, withIntermediateDirectories: true)
            let skillMDContent = buildSkillMarkdown(forAgent: "Codex")
            let skillFileURL = skillDir.appendingPathComponent("SKILL.md")
            try skillMDContent.write(to: skillFileURL, atomically: true, encoding: .utf8)
            updatedPaths.append(skillFileURL.path)

            // 2. Install Codex Native Plugin Bundle (~/.computerusex/codex-marketplace & ~/.codex/plugins/cache/computer-use-x)
            let marketplaceRoot = self.baseDirectory.appendingPathComponent("codex-marketplace", isDirectory: true)
            let marketplaceMetaDir = marketplaceRoot.appendingPathComponent(".agents/plugins", isDirectory: true)
            let pluginBundleDir = marketplaceRoot.appendingPathComponent("plugins/computer-use-x", isDirectory: true)
            let codexPluginCacheDir = codexDir.appendingPathComponent("plugins/cache/computer-use-x/computer-use-x/1.2.0", isDirectory: true)

            for targetPluginDir in [pluginBundleDir, codexPluginCacheDir] {
                let metaDir = targetPluginDir.appendingPathComponent(".codex-plugin", isDirectory: true)
                let pSkillDir = targetPluginDir.appendingPathComponent("skills/computer-use-x", isDirectory: true)
                let assetsDir = targetPluginDir.appendingPathComponent("assets", isDirectory: true)
                try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: pSkillDir, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)

                let mcpJSON = """
                {
                  "mcpServers": {
                    "computer-use-x": {
                      "command": "\(resolvedBin)",
                      "args": ["mcp"],
                      "enabled": true
                    }
                  }
                }
                """
                try mcpJSON.write(to: targetPluginDir.appendingPathComponent(".mcp.json"), atomically: true, encoding: .utf8)
                try skillMDContent.write(to: pSkillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

                let pluginJSON = """
                {
                  "name": "computer-use-x",
                  "version": "1.2.0",
                  "description": "Zero-focus native macOS Computer Use engine (AXUIElement + Apple Vision OCR + Live PiP Preview + Gemini Aurora HUD + Session Billing).",
                  "author": {
                    "name": "ComputerUseX",
                    "url": "https://github.com/luorenyu/ComputerUseX"
                  },
                  "homepage": "https://github.com/luorenyu/ComputerUseX",
                  "repository": "https://github.com/luorenyu/ComputerUseX",
                  "license": "MIT",
                  "keywords": ["computer-use", "computer-use-x", "cux", "macos", "automation", "accessibility", "mcp"],
                  "skills": "./skills/",
                  "mcpServers": "./.mcp.json",
                  "interface": {
                    "displayName": "ComputerUseX",
                    "shortDescription": "Zero-focus background Computer Use engine with Live PiP & Gemini HUD",
                    "longDescription": "ComputerUseX (cux) lets Codex operate macOS desktop apps in the background without hijacking your physical mouse or stealing window focus, featuring Tri-Modal Grounding (AX + Vision OCR + SoM), a persistent bottom-right Live PiP preview window, and full task session billing.",
                    "developerName": "ComputerUseX",
                    "category": "Productivity",
                    "capabilities": ["Interactive", "Read", "Write"],
                    "websiteURL": "https://github.com/luorenyu/ComputerUseX",
                    "logo": "./assets/app-icon.png",
                    "logoDark": "./assets/app-icon.png",
                    "composerIcon": "./assets/app-icon.png",
                    "defaultPrompt": [
                      "Use ComputerUseX to inspect WeChat in the background and send a message",
                      "Open ComputerUseX Control Center and run the visual HUD demo",
                      "Check current ComputerUseX session billing receipt"
                    ],
                    "brandColor": "#4285F4",
                    "screenshots": []
                  }
                }
                """
                try pluginJSON.write(to: metaDir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)

                let bundledIcon = "/Applications/ComputerUseX.app/Contents/Resources/app-icon.png"
                if FileManager.default.fileExists(atPath: bundledIcon) {
                    let dstIcon = assetsDir.appendingPathComponent("app-icon.png")
                    try? FileManager.default.removeItem(at: dstIcon)
                    try? FileManager.default.copyItem(atPath: bundledIcon, toPath: dstIcon.path)
                }
            }

            try FileManager.default.createDirectory(at: marketplaceMetaDir, withIntermediateDirectories: true)
            let marketplaceJSON = """
            {
              "name": "computer-use-x",
              "plugins": [
                {
                  "name": "computer-use-x",
                  "source": {
                    "source": "local",
                    "path": "./plugins/computer-use-x"
                  },
                  "policy": {
                    "installation": "AVAILABLE",
                    "authentication": "ON_USE"
                  },
                  "category": "Productivity"
                }
              ]
            }
            """
            try marketplaceJSON.write(to: marketplaceMetaDir.appendingPathComponent("marketplace.json"), atomically: true, encoding: .utf8)

            // 3. Register Marketplace, Plugin, and MCP Server in ~/.codex/config.toml
            var toml = (try? String(contentsOf: codexURL, encoding: .utf8)) ?? ""
            var appendedBlocks: [String] = []

            let marketplaceHeader = "[marketplaces.computer-use-x]"
            if !toml.contains(marketplaceHeader) {
                appendedBlocks.append("""
                \(marketplaceHeader)
                source_type = "local"
                source = "\(marketplaceRoot.path)"
                """)
            }

            let pluginHeader = "[plugins.\"computer-use-x@computer-use-x\"]"
            if !toml.contains(pluginHeader) {
                appendedBlocks.append("""
                \(pluginHeader)
                enabled = true
                """)
            }

            let sectionHeader = "[mcp_servers.computer_use_x]"
            if !toml.contains(sectionHeader) {
                appendedBlocks.append("""
                \(sectionHeader)
                type = "stdio"
                command = "\(resolvedBin)"
                args = ["mcp"]
                """)
            }

            if !appendedBlocks.isEmpty {
                if !toml.isEmpty && !toml.hasSuffix("\n") { toml.append("\n") }
                toml.append("\n" + appendedBlocks.joined(separator: "\n\n") + "\n")
                try toml.write(to: codexURL, atomically: true, encoding: .utf8)
            }
            updatedPaths.append(codexURL.path)
        }

        return ActionOutcome(
            action: "install_mcp",
            targetDescription: "Installed computer-use-x MCP to \(updatedPaths.count) config(s)",
            details: updatedPaths.joined(separator: ", "),
            elapsedMs: 5
        )
    }
}
