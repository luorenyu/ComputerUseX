import Foundation

/// Deterministic, position-independent fingerprint for a UI view/screen state.
public struct ScreenFingerprint: Codable, Equatable, Sendable {
    public var signature: String
    public var summary: String

    public init(signature: String, summary: String) {
        self.signature = signature
        self.summary = summary
    }

    private static let priorityRoles: Set<String> = [
        "button", "tab", "radiobutton", "checkbox", "popupbutton",
        "menuitem", "textfield", "combobox", "link", "searchfield",
        "switch", "slider", "outline", "toolbar"
    ]

    /// Computes a deterministic 64-bit FNV-1a fingerprint from app identity, normalized window title/URL,
    /// and structural element `(role|label)` tokens (ignoring volatile PIDs, window IDs, and `@e` indices).
    public static func compute(
        appName: String,
        windowTitle: String?,
        pageURL: String? = nil,
        elements: [UIElementRef]
    ) -> ScreenFingerprint {
        let cleanApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let normApp = cleanApp.lowercased()

        let normContext: String = {
            if let urlStr = pageURL,
               let comps = URLComponents(string: urlStr),
               let host = comps.host, !host.isEmpty {
                let path = comps.path.isEmpty ? "/" : comps.path
                return "\(host.lowercased())\(path.lowercased())"
            }
            let rawTitle = (windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if rawTitle == "-" { return "" }
            return rawTitle.lowercased()
        }()

        var primaryTokens: [String] = []
        var secondaryTokens: [String] = []
        var seen = Set<String>()
        var summaryLabels: [String] = []
        var seenSummary = Set<String>()

        for el in elements {
            let role = el.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let label = el.label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, label.count <= 48 else { continue }
            // Skip purely numeric badges/counters so live counts don't fragment screen identity
            if Double(label) != nil { continue }

            let token = "\(role)|\(label.lowercased())"
            guard seen.insert(token).inserted else { continue }

            if priorityRoles.contains(role) {
                primaryTokens.append(token)
                if seenSummary.insert(label).inserted && summaryLabels.count < 5 {
                    summaryLabels.append(String(label.prefix(20)))
                }
            } else if role == "statictext" || role == "heading" || role == "ocrtext" {
                secondaryTokens.append(token)
            }
        }

        let selectedTokens = Array((primaryTokens.sorted() + secondaryTokens.sorted()).prefix(24))
        let canonical = ([normApp, normContext] + selectedTokens).joined(separator: "\n")

        var hash: UInt64 = 0xcbf29ce484222325
        for byte in canonical.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        let sig = "scr_" + String(format: "%016llx", hash)

        if summaryLabels.isEmpty {
            let fallbackLabels = elements
                .map { $0.label.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && $0.count <= 24 }
                .prefix(4)
            summaryLabels = Array(fallbackLabels)
        }
        let titlePart = (windowTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let head = cleanApp.isEmpty ? "Unknown" : cleanApp
        let body: String = {
            if !summaryLabels.isEmpty {
                return summaryLabels.joined(separator: ", ")
            }
            return titlePart.isEmpty || titlePart == "-" ? "empty" : String(titlePart.prefix(40))
        }()
        return ScreenFingerprint(signature: sig, summary: "\(head) | \(body)")
    }
}

public struct PerceptionMetrics: Codable, Equatable, Sendable {
    public var snapshotId: String
    public var axScanMs: Int
    public var captureMs: Int
    public var ocrMs: Int
    public var somMs: Int
    public var totalMs: Int
    public var axCount: Int
    public var ocrCount: Int
    public var domCount: Int?
    public var imageDeduplicated: Bool

    public init(
        snapshotId: String,
        axScanMs: Int,
        captureMs: Int,
        ocrMs: Int,
        somMs: Int,
        totalMs: Int,
        axCount: Int,
        ocrCount: Int,
        domCount: Int? = nil,
        imageDeduplicated: Bool = false
    ) {
        self.snapshotId = snapshotId
        self.axScanMs = axScanMs
        self.captureMs = captureMs
        self.ocrMs = ocrMs
        self.somMs = somMs
        self.totalMs = totalMs
        self.axCount = axCount
        self.ocrCount = ocrCount
        self.domCount = domCount
        self.imageDeduplicated = imageDeduplicated
    }
}

public struct PostActionDiffResult: Sendable {
    public var summary: String?
    public var afterAppName: String
    public var afterWindowTitle: String?
    public var afterScreenSignature: String?
    public var afterScreenSummary: String?
    public var addedCount: Int
    public var changedCount: Int
    public var removedCount: Int
    public var focusedDescription: String?
    public var addedElementSamples: [String]

    public var uiChanged: Bool {
        addedCount > 0 || changedCount > 0 || removedCount > 0
    }
}

public struct FrameVerificationMetrics: Codable, Equatable, Sendable {
    public let mode: String
    public let elapsedMs: Int
    public let changed: Bool
    public let animating: Bool

    public init(mode: String, elapsedMs: Int, changed: Bool, animating: Bool) {
        self.mode = mode
        self.elapsedMs = elapsedMs
        self.changed = changed
        self.animating = animating
    }
}

public struct CommandPreExecutionContext: Sendable {
    public var appName: String?
    public var windowTitle: String?
    public var pageURL: String?
    public var screenSignature: String?
    public var screenSummary: String?
    public var targetRef: String?
    public var targetRole: String?
    public var targetLabel: String?
    public var targetSource: String?
    public var normalizedPoint: ScreenPoint?

    public init(
        appName: String? = nil,
        windowTitle: String? = nil,
        pageURL: String? = nil,
        screenSignature: String? = nil,
        screenSummary: String? = nil,
        targetRef: String? = nil,
        targetRole: String? = nil,
        targetLabel: String? = nil,
        targetSource: String? = nil,
        normalizedPoint: ScreenPoint? = nil
    ) {
        self.appName = appName
        self.windowTitle = windowTitle
        self.pageURL = pageURL
        self.screenSignature = screenSignature
        self.screenSummary = screenSummary
        self.targetRef = targetRef
        self.targetRole = targetRole
        self.targetLabel = targetLabel
        self.targetSource = targetSource
        self.normalizedPoint = normalizedPoint
    }
}

public struct UITelemetryEvent: Codable, Sendable {
    public var timestamp: String
    public var command: String
    public var actionMode: String?
    public var agentName: String?
    public var modelName: String?
    public var appName: String?
    public var windowTitleBefore: String?
    public var windowTitleAfter: String?
    public var pageURL: String?
    public var screenSignatureBefore: String?
    public var screenSignatureAfter: String?
    public var screenSummaryAfter: String?
    public var screenChanged: Bool
    public var targetRef: String?
    public var targetRole: String?
    public var targetLabel: String?
    public var targetSource: String?
    public var normalizedPoint: ScreenPoint?
    public var success: Bool
    public var errorCode: String?
    public var errorMessage: String?
    public var elapsedMs: Int
    public var gapSincePrevCommandMs: Int?
    public var axCount: Int?
    public var ocrCount: Int?
    public var domCount: Int?
    public var imageDeduplicated: Bool?
    public var axScanMs: Int?
    public var captureMs: Int?
    public var ocrMs: Int?
    public var somMs: Int?
    public var frameVerificationMode: String?
    public var frameVerificationMs: Int?
    public var frameChanged: Bool?
    public var frameAnimating: Bool?
    public var estimatedTokens: Int?
    public var uiDeltaAddedCount: Int?
    public var uiDeltaChangedCount: Int?
    public var uiDeltaRemovedCount: Int?
    public var uiDeltaSamples: [String]?
    public var actionEffective: Bool?
    public var sameScreenStreak: Int
    public var consecutiveUnchangedSnapshots: Int
    public var snapshotAfterActionDiff: Bool
    public var repeatedTargetStreak: Int
    public var spaceSwitched: Bool?
    public var focusStolen: Bool?
    public var optimizationHints: [String]
}

public struct LearnedElementEntry: Codable, Equatable, Sendable {
    public var role: String
    public var label: String
    public var source: String
    public var normalizedX: Double
    public var normalizedY: Double
    public var interactionCount: Int
}

public struct LearnedScreenProfile: Codable, Equatable, Sendable {
    public var appName: String
    public var screenSignature: String
    public var screenSummary: String
    public var windowTitleSample: String?
    public var visitCount: Int
    public var lastSeen: String
    public var topElements: [LearnedElementEntry]
}

public struct ModeEffectivenessStats: Codable, Equatable, Sendable {
    public var attempts: Int
    public var effective: Int
    public var totalElapsedMs: Int

    public var effectivenessRate: Double {
        attempts > 0 ? Double(effective) / Double(attempts) : 0.0
    }

    public var avgElapsedMs: Int {
        attempts > 0 ? totalElapsedMs / attempts : 0
    }
}

public struct TransitionOutcomeSummary: Codable, Equatable, Sendable {
    public var toScreenSignature: String
    public var toScreenSummary: String?
    public var toWindowTitle: String?
    public var count: Int
    public var sampleAddedElements: [String]
}

public struct LearnedTransitionEdge: Codable, Equatable, Sendable {
    public var appName: String
    public var fromScreenSignature: String
    public var fromScreenSummary: String?
    public var command: String
    public var targetRole: String?
    public var targetLabel: String?
    public var targetSource: String?
    public var attemptCount: Int
    public var effectiveCount: Int
    public var zeroDeltaCount: Int
    public var totalElapsedMs: Int
    public var modeStats: [String: ModeEffectivenessStats]
    public var outcomes: [String: TransitionOutcomeSummary]
    public var lastSeen: String

    public var avgElapsedMs: Int {
        attemptCount > 0 ? totalElapsedMs / attemptCount : 0
    }

    public var effectivenessRate: Double {
        attemptCount > 0 ? Double(effectiveCount) / Double(attemptCount) : 0.0
    }

    public var preferredActionMode: String? {
        modeStats
            .sorted { lhs, rhs in
                if lhs.value.effectivenessRate != rhs.value.effectivenessRate {
                    return lhs.value.effectivenessRate > rhs.value.effectivenessRate
                }
                if lhs.value.effective != rhs.value.effective {
                    return lhs.value.effective > rhs.value.effective
                }
                return lhs.value.avgElapsedMs < rhs.value.avgElapsedMs
            }
            .first?.key
    }
}

public struct UIKnowledgeStore: Codable, Equatable, Sendable {
    public var version: Int = 1
    public var updatedAt: String
    public var screens: [String: LearnedScreenProfile]
    public var transitions: [String: LearnedTransitionEdge]

    public init(
        version: Int = 1,
        updatedAt: String = ISO8601DateFormatter().string(from: Date()),
        screens: [String: LearnedScreenProfile] = [:],
        transitions: [String: LearnedTransitionEdge] = [:]
    ) {
        self.version = version
        self.updatedAt = updatedAt
        self.screens = screens
        self.transitions = transitions
    }
}

public struct UIOptimizationHotspot: Codable, Equatable, Sendable {
    public var category: String
    public var appName: String
    public var description: String
    public var count: Int
    public var avgElapsedMs: Int
    public var recommendation: String
}

public struct UIOptimizationReport: Codable, Equatable, Sendable {
    public var generatedAt: String
    public var telemetryFilePath: String
    public var knowledgeFilePath: String
    public var analyzedEvents: Int
    public var successCount: Int
    public var errorCount: Int
    public var snapshotCount: Int
    public var redundantSnapshotCount: Int
    public var snapshotAfterDiffCount: Int
    public var zeroDeltaActionCount: Int
    public var repeatedRetryCount: Int
    public var maxSameScreenStreak: Int
    public var avgToolElapsedMs: Int
    public var avgAgentGapMs: Int?
    public var avgAxScanMs: Int?
    public var avgOcrMs: Int?
    public var frameVerificationCount: Int
    public var avgFrameVerificationMs: Int?
    public var frameFallbackCount: Int
    public var learnedScreenCount: Int
    public var learnedTransitionCount: Int
    public var hotspots: [UIOptimizationHotspot]
    public var topLearnedTransitions: [LearnedTransitionEdge]

    public func formatReadableReport() -> String {
        var lines: [String] = []
        lines.append("📊 ComputerUseX (cux) UI 持续性操作与习得性优化报告")
        lines.append("────────────────────────────────────────────────────────────────────────")
        lines.append("• 分析事件数: \(analyzedEvents) (成功 \(successCount) / 失败 \(errorCount)) | 平均工具耗时: \(avgToolElapsedMs)ms" + (avgAgentGapMs.map { " | 平均思考间隔: \($0)ms" } ?? ""))
        let axPart = avgAxScanMs.map { "AX \($0)ms" } ?? "AX -"
        let ocrPart = avgOcrMs.map { "OCR \($0)ms" } ?? "OCR -"
        let framePart = frameVerificationCount > 0 ? "Frame ×\(frameVerificationCount) (avg \(avgFrameVerificationMs ?? 0)ms, AX fallback \(frameFallbackCount))" : "Frame -"
        lines.append("• 感知统计  : Snapshot ×\(snapshotCount) (\(axPart), \(ocrPart)) | \(framePart) | 冗余重复快照: \(redundantSnapshotCount) | Diff 后立即快照: \(snapshotAfterDiffCount)")
        lines.append("• 连续性摩擦: 零 UI 变化动作: \(zeroDeltaActionCount) | 连续重复点击/操作: \(repeatedRetryCount) | 单界面最大连续操作步数: \(maxSameScreenStreak)")
        lines.append("• UI 习得库 : 已记录界面 \(learnedScreenCount) 个 | 已习得状态转移路径 \(learnedTransitionCount) 条")
        lines.append("• 日志位置  : \(telemetryFilePath)")
        lines.append("              \(knowledgeFilePath)")

        if !hotspots.isEmpty {
            lines.append("")
            lines.append("🔥 优化热点与建议 (Hotspots & Recommendations):")
            for (idx, item) in hotspots.prefix(10).enumerated() {
                lines.append("  \(idx + 1). [\(item.category)] \(item.appName) — \(item.description) (×\(item.count), avg \(item.avgElapsedMs)ms)")
                lines.append("     ↳ 建议: \(item.recommendation)")
            }
        }

        if !topLearnedTransitions.isEmpty {
            lines.append("")
            lines.append("🧠 已习得的 UI 界面跳转与操作经验 (Learned UI Paths):")
            for edge in topLearnedTransitions.prefix(12) {
                let targetDesc = [edge.targetRole, edge.targetLabel].compactMap { $0 }.joined(separator: ":")
                let effPct = Int((edge.effectivenessRate * 100.0).rounded())
                let mode = edge.preferredActionMode ?? "-"
                let topOutcome = edge.outcomes.values.max(by: { $0.count < $1.count })
                let destDesc: String = {
                    guard let out = topOutcome else { return "-" }
                    if out.toScreenSignature == "same_screen" {
                        if !out.sampleAddedElements.isEmpty {
                            return "同界面局部变化 (\(out.sampleAddedElements.prefix(3).joined(separator: ", ")))"
                        }
                        return "同界面保持"
                    }
                    return out.toScreenSummary ?? out.toWindowTitle ?? out.toScreenSignature
                }()
                let fromDesc = edge.fromScreenSummary ?? edge.fromScreenSignature
                lines.append("  • [\(edge.appName)] \(fromDesc)")
                lines.append("    --[\(edge.command) \(targetDesc.isEmpty ? "-" : targetDesc) | mode=\(mode), 有效率=\(effPct)% (\(edge.effectiveCount)/\(edge.attemptCount)), \(edge.avgElapsedMs)ms]--> \(destDesc)")
            }
        }

        lines.append("────────────────────────────────────────────────────────────────────────")
        return lines.joined(separator: "\n")
    }
}

/// Captures structured UI optimization telemetry (`ui_telemetry.jsonl`) and builds a persistent
/// cross-session UI state & transition knowledge graph (`ui_knowledge.json`).
public final class UILearningTelemetry: @unchecked Sendable {
    public static let shared = UILearningTelemetry()

    private let lock = NSLock()
    private let baseDirectoryOverride: URL?

    private struct SessionTelemetryState {
        var lastCommandDate: Date? = nil
        var lastCommandProvidedDiff: Bool = false
        var lastSnapshotSignature: String? = nil
        var consecutiveUnchangedSnapshots: Int = 0
        var activeScreenSignature: String? = nil
        var sameScreenStreak: Int = 0
        var lastTargetKey: String? = nil
        var lastTargetDate: Date? = nil
        var repeatedTargetStreak: Int = 0
    }

    // Per-session continuous-operation state (protected by `lock`)
    private var stateBySession: [String: SessionTelemetryState] = [:]
    private var cachedKnowledge: UIKnowledgeStore? = nil

    private func resolvedSessionKey(explicit: String?, request: IPCRequest? = nil) -> String {
        if let explicit, !explicit.isEmpty { return explicit }
        if let ctx = ExecutionSessionContext.currentSessionKey, !ctx.isEmpty { return ctx }
        if let req = request { return SessionBillingManager.resolveSessionKey(for: req) }
        return "default"
    }

    private static let ignoredCommands: Set<String> = [
        "status", "hud_event", "audit", "insights", "bill", "bills",
        "install_mcp", "install-mcp", "allow_app", "allow-app",
        "block_app", "block-app", "hud_demo"
    ]

    public init(baseDirectory: URL? = nil) {
        self.baseDirectoryOverride = baseDirectory
    }

    public var baseDirectory: URL {
        if let override = baseDirectoryOverride {
            try? FileManager.default.createDirectory(at: override, withIntermediateDirectories: true)
            return override
        }
        return AuditAndSecurityGuard.shared.baseDirectory
    }

    public var telemetryFileURL: URL {
        baseDirectory.appendingPathComponent("ui_telemetry.jsonl")
    }

    public var knowledgeFileURL: URL {
        baseDirectory.appendingPathComponent("ui_knowledge.json")
    }

    public func shouldTrack(command: String) -> Bool {
        !Self.ignoredCommands.contains(command)
    }

    /// Captures lightweight pre-execution UI state purely from in-memory caches (zero AX/IO cost).
    public func capturePreContext(
        for request: IPCRequest,
        currentSnapshot: SnapshotResult?
    ) -> CommandPreExecutionContext {
        guard shouldTrack(command: request.command), let snap = currentSnapshot else {
            return CommandPreExecutionContext(appName: request.app)
        }

        let fp = ScreenFingerprint.compute(
            appName: snap.activeApp,
            windowTitle: snap.windowTitle,
            pageURL: snap.pageURL,
            elements: snap.elements
        )

        var matchedEl: UIElementRef? = nil
        var parsedRefToken: String? = nil
        if let target = request.target, !target.isEmpty {
            let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = try? ElementSnapshotStore.parseElementReference(trimmed, explicitSnapshotId: request.snapshotId) {
                if parsed.isElementRef {
                    parsedRefToken = parsed.ref
                    let lookupSnap = parsed.snapshotId.flatMap { ElementSnapshotStore.shared.snapshot(byId: $0) } ?? snap
                    matchedEl = lookupSnap.elements.first(where: { $0.ref.lowercased() == parsed.ref })
                        ?? snap.elements.first(where: { $0.ref.lowercased() == parsed.ref })
                } else {
                    let q = parsed.ref.lowercased()
                    matchedEl = snap.elements.first(where: { $0.label.lowercased() == q })
                        ?? snap.elements.first(where: { $0.label.lowercased().contains(q) })
                }
            } else {
                let normRef = trimmed.hasPrefix("@") ? trimmed.lowercased() : "@\(trimmed.lowercased())"
                matchedEl = snap.elements.first(where: { $0.ref.lowercased() == normRef })
                    ?? snap.elements.first(where: { $0.label.lowercased() == trimmed.lowercased() })
                    ?? snap.elements.first(where: { $0.label.lowercased().contains(trimmed.lowercased()) })
            }
        }

        let normPt: ScreenPoint? = {
            let b = snap.screenBounds
            guard b.width > 1, b.height > 1 else { return nil }
            let rawPt: ScreenPoint? = {
                if let px = request.x, let py = request.y {
                    return ScreenPoint(x: px + (request.dx ?? 0), y: py + (request.dy ?? 0))
                }
                if let el = matchedEl {
                    return ScreenPoint(x: el.centerPoint.x + (request.dx ?? 0), y: el.centerPoint.y + (request.dy ?? 0))
                }
                return nil
            }()
            guard let pt = rawPt else { return nil }
            let nx = ((pt.x - b.x) / b.width * 1000.0).rounded() / 1000.0
            let ny = ((pt.y - b.y) / b.height * 1000.0).rounded() / 1000.0
            return ScreenPoint(x: nx, y: ny)
        }()

        return CommandPreExecutionContext(
            appName: request.app ?? snap.activeApp,
            windowTitle: snap.windowTitle,
            pageURL: snap.pageURL,
            screenSignature: fp.signature,
            screenSummary: fp.summary,
            targetRef: matchedEl?.ref ?? parsedRefToken ?? (request.target?.hasPrefix("@") == true ? request.target : nil),
            targetRole: matchedEl?.role,
            targetLabel: matchedEl?.label ?? (request.command == "press" ? request.keys : nil),
            targetSource: matchedEl?.source.rawValue,
            normalizedPoint: normPt
        )
    }

    public func recordCommand(
        request: IPCRequest,
        preContext: CommandPreExecutionContext,
        snapshotResult: SnapshotResult?,
        perceptionMetrics: PerceptionMetrics?,
        frameVerificationMetrics: FrameVerificationMetrics? = nil,
        outcome: ActionOutcome?,
        postActionDiff: PostActionDiffResult?,
        error: OCUError?,
        elapsedMs: Int,
        spaceSwitched: Bool?,
        focusStolen: Bool?,
        sessionKey: String? = nil
    ) {
        guard shouldTrack(command: request.command) else { return }
        guard AuditAndSecurityGuard.shared.loadConfig().auditLoggingEnabled else { return }

        let now = Date()
        let isoNow = ISO8601DateFormatter().string(from: now)

        let postFingerprint: ScreenFingerprint? = {
            if let snap = snapshotResult {
                return ScreenFingerprint.compute(
                    appName: snap.activeApp,
                    windowTitle: snap.windowTitle,
                    pageURL: snap.pageURL,
                    elements: snap.elements
                )
            }
            if let sig = postActionDiff?.afterScreenSignature,
               let sum = postActionDiff?.afterScreenSummary {
                return ScreenFingerprint(signature: sig, summary: sum)
            }
            return nil
        }()

        let effAppName = snapshotResult?.activeApp ?? postActionDiff?.afterAppName ?? preContext.appName
        let winTitleAfter = snapshotResult?.windowTitle ?? postActionDiff?.afterWindowTitle ?? preContext.windowTitle
        let sigBefore = preContext.screenSignature
        let sigAfter = postFingerprint?.signature ?? sigBefore
        let titleChanged = (preContext.windowTitle != nil && winTitleAfter != nil && preContext.windowTitle != winTitleAfter)
        let deltaChanged = postActionDiff?.uiChanged ?? false
        let screenChanged = (sigBefore != nil && sigAfter != nil && sigBefore != sigAfter)
            || titleChanged
            || deltaChanged
            || (snapshotResult != nil && snapshotResult?.imageDeduplicated != true && sigBefore != sigAfter)

        let actionMode = Self.extractActionMode(command: request.command, outcome: outcome)

        let isTypeAction = request.command == "type" || request.command == "type_verified"
        let isInteractiveAction = ["click", "press", "type", "type_verified", "secondary_action", "secondary-action", "drag", "scroll"]
            .contains(request.command)
        let actionEffective: Bool? = {
            guard isInteractiveAction else { return nil }
            if error != nil { return false }
            if postActionDiff == nil && request.skipPostActionDiff == true {
                return nil
            }
            if isTypeAction {
                return deltaChanged || screenChanged || (postActionDiff?.focusedDescription != nil)
            }
            return deltaChanged || screenChanged || (postActionDiff?.focusedDescription != nil && titleChanged)
        }()

        let targetKey: String? = {
            guard isInteractiveAction else { return nil }
            let tDesc = preContext.targetLabel ?? preContext.targetRef ?? request.keys ?? outcome?.targetDescription
            guard let t = tDesc, !t.isEmpty else { return nil }
            return "\(effAppName ?? "-")::\(sigBefore ?? "-")::\(request.command)::\(preContext.targetRole ?? "-")::\(t.lowercased())"
        }()

        let estimatedTokens: Int? = snapshotResult.map { snap in
            let textChars = snap.formatCompact().count
            let imageBonus = (snap.imageBase64?.isEmpty == false) ? 1024 : 0
            return max(20, textChars / 4) + imageBonus
        }

        let sk = resolvedSessionKey(explicit: sessionKey, request: request)
        lock.lock()
        var st = stateBySession[sk] ?? SessionTelemetryState()
        let gapMs = st.lastCommandDate.map { Int(now.timeIntervalSince($0) * 1000) }
        st.lastCommandDate = now

        var hints: [String] = []
        var snapAfterDiff = false

        if request.command == "snapshot" || request.command == "query" {
            let currentSig = postFingerprint?.signature
            if let cur = currentSig, let prev = st.lastSnapshotSignature, cur == prev {
                st.consecutiveUnchangedSnapshots += 1
                if request.command == "snapshot" {
                    hints.append("redundant_snapshot_unchanged_screen")
                }
            } else {
                st.consecutiveUnchangedSnapshots = 0
            }
            if request.command == "snapshot", st.lastCommandProvidedDiff, !screenChanged {
                snapAfterDiff = true
                hints.append("snapshot_after_post_action_diff")
            }
            st.lastSnapshotSignature = currentSig
            st.lastCommandProvidedDiff = false
        } else {
            st.lastCommandProvidedDiff = (postActionDiff?.summary != nil)
        }

        if let effSig = sigAfter ?? sigBefore {
            if effSig == st.activeScreenSignature {
                st.sameScreenStreak += 1
            } else {
                st.activeScreenSignature = effSig
                st.sameScreenStreak = 1
            }
        } else {
            st.sameScreenStreak = 0
        }

        if isInteractiveAction && st.sameScreenStreak >= 3 {
            hints.append("same_screen_continuous_ops(streak=\(st.sameScreenStreak))")
        }

        if let tk = targetKey {
            let withinRetryWindow = st.lastTargetDate.map { now.timeIntervalSince($0) <= 30.0 } ?? false
            let confirmedNoEffect = (actionEffective == false) && !screenChanged
            if tk == st.lastTargetKey && withinRetryWindow && confirmedNoEffect && st.repeatedTargetStreak >= 1 {
                st.repeatedTargetStreak += 1
                hints.append("repeated_target_retry(x\(st.repeatedTargetStreak))")
            } else if confirmedNoEffect {
                st.repeatedTargetStreak = 1
            } else {
                st.repeatedTargetStreak = 0
            }
            st.lastTargetKey = tk
            st.lastTargetDate = now
        } else if request.command != "snapshot" && request.command != "query" {
            st.repeatedTargetStreak = 0
        }

        if actionEffective == false && error == nil {
            hints.append("zero_ui_delta_action")
        }
        if isInteractiveAction && error == nil && ((sigBefore != nil && sigAfter != nil && sigBefore != sigAfter) || (postActionDiff?.addedCount ?? 0) >= 2) {
            hints.append("predictable_subview_transition")
        }
        if let metrics = perceptionMetrics, metrics.totalMs > 400 {
            hints.append("slow_perception(\(metrics.totalMs)ms)")
        }
        if spaceSwitched == true || focusStolen == true {
            hints.append("focus_or_space_disruption")
        }
        if let err = error {
            hints.append("command_error:\(err.code.rawValue)")
        }

        let currentStreak = st.sameScreenStreak
        let currentUnchangedSnaps = st.consecutiveUnchangedSnapshots
        let currentRepeatStreak = st.repeatedTargetStreak
        stateBySession[sk] = st
        lock.unlock()

        // Privacy: never log typed text value; keep targetLabel only for non-secret structural labels
        let safeTargetLabel: String? = isTypeAction
            ? preContext.targetLabel
            : (preContext.targetLabel ?? (request.command == "press" ? request.keys : nil))

        let event = UITelemetryEvent(
            timestamp: isoNow,
            command: request.command,
            actionMode: actionMode,
            agentName: request.agentName,
            modelName: request.modelName,
            appName: effAppName,
            windowTitleBefore: preContext.windowTitle,
            windowTitleAfter: winTitleAfter,
            pageURL: snapshotResult?.pageURL ?? preContext.pageURL,
            screenSignatureBefore: sigBefore,
            screenSignatureAfter: sigAfter,
            screenSummaryAfter: postFingerprint?.summary,
            screenChanged: screenChanged,
            targetRef: preContext.targetRef,
            targetRole: preContext.targetRole,
            targetLabel: safeTargetLabel,
            targetSource: preContext.targetSource,
            normalizedPoint: preContext.normalizedPoint,
            success: error == nil,
            errorCode: error?.code.rawValue,
            errorMessage: error?.message,
            elapsedMs: elapsedMs,
            gapSincePrevCommandMs: gapMs,
            axCount: perceptionMetrics?.axCount ?? snapshotResult?.axCount,
            ocrCount: perceptionMetrics?.ocrCount ?? snapshotResult?.ocrCount,
            domCount: perceptionMetrics?.domCount ?? snapshotResult?.domCount,
            imageDeduplicated: snapshotResult?.imageDeduplicated,
            axScanMs: perceptionMetrics?.axScanMs,
            captureMs: perceptionMetrics?.captureMs,
            ocrMs: perceptionMetrics?.ocrMs,
            somMs: perceptionMetrics?.somMs,
            frameVerificationMode: frameVerificationMetrics?.mode,
            frameVerificationMs: frameVerificationMetrics?.elapsedMs,
            frameChanged: frameVerificationMetrics?.changed,
            frameAnimating: frameVerificationMetrics?.animating,
            estimatedTokens: estimatedTokens,
            uiDeltaAddedCount: postActionDiff?.addedCount,
            uiDeltaChangedCount: postActionDiff?.changedCount,
            uiDeltaRemovedCount: postActionDiff?.removedCount,
            uiDeltaSamples: postActionDiff?.addedElementSamples,
            actionEffective: actionEffective,
            sameScreenStreak: currentStreak,
            consecutiveUnchangedSnapshots: currentUnchangedSnaps,
            snapshotAfterActionDiff: snapAfterDiff,
            repeatedTargetStreak: currentRepeatStreak,
            spaceSwitched: spaceSwitched,
            focusStolen: focusStolen,
            optimizationHints: hints
        )

        appendTelemetryEvent(event)
        updateKnowledgeBase(
            event: event,
            snapshotResult: snapshotResult,
            postActionDiff: postActionDiff,
            preContext: preContext,
            postFingerprint: postFingerprint
        )
    }

    private static func extractActionMode(command: String, outcome: ActionOutcome?) -> String? {
        guard let outcome else { return command }
        if outcome.action == "click(ax-native)" { return "ax-native" }
        if let details = outcome.details {
            if details.contains("mode=virtual") { return "virtual" }
            if details.contains("mode=physical") { return "physical" }
            if details.contains("mode=ax-value-background") { return "ax-value-background" }
            if details.contains("mode=pasteboard") { return "pasteboard" }
            if details.contains("mode=keys") { return "keys" }
            if details.contains("Triggered native kAXPressAction") { return "ax-native" }
        }
        return outcome.action
    }

    private func appendTelemetryEvent(_ event: UITelemetryEvent) {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(event),
              var line = String(data: data, encoding: .utf8) else {
            return
        }
        line.append("\n")
        guard let lineData = line.data(using: .utf8) else { return }

        lock.lock()
        defer { lock.unlock() }
        if FileManager.default.fileExists(atPath: telemetryFileURL.path) {
            if let handle = try? FileHandle(forWritingTo: telemetryFileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: lineData)
            }
        } else {
            try? lineData.write(to: telemetryFileURL, options: .atomic)
        }
    }

    public func loadKnowledgeStore() -> UIKnowledgeStore {
        lock.lock()
        defer { lock.unlock() }
        return loadKnowledgeStoreLocked()
    }

    private func loadKnowledgeStoreLocked() -> UIKnowledgeStore {
        if let cached = cachedKnowledge {
            return cached
        }
        if let data = try? Data(contentsOf: knowledgeFileURL),
           let decoded = try? JSONDecoder().decode(UIKnowledgeStore.self, from: data) {
            cachedKnowledge = decoded
            return decoded
        }
        let fresh = UIKnowledgeStore()
        cachedKnowledge = fresh
        return fresh
    }

    private func saveKnowledgeStoreLocked(_ store: UIKnowledgeStore) {
        var bounded = store
        // Cap store size so periodic reads and writes stay <1ms
        if bounded.screens.count > 200 {
            let keep = bounded.screens.sorted { $0.value.lastSeen > $1.value.lastSeen }.prefix(200)
            bounded.screens = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        if bounded.transitions.count > 500 {
            let keep = bounded.transitions.sorted { $0.value.lastSeen > $1.value.lastSeen }.prefix(500)
            bounded.transitions = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        cachedKnowledge = bounded
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(bounded) {
            try? data.write(to: knowledgeFileURL, options: .atomic)
        }
    }

    private func updateKnowledgeBase(
        event: UITelemetryEvent,
        snapshotResult: SnapshotResult?,
        postActionDiff: PostActionDiffResult?,
        preContext: CommandPreExecutionContext,
        postFingerprint: ScreenFingerprint?
    ) {
        guard let appName = event.appName, !appName.isEmpty else { return }
        let appKey = appName.lowercased()

        lock.lock()
        defer { lock.unlock() }
        var store = loadKnowledgeStoreLocked()
        store.updatedAt = event.timestamp
        var mutated = false

        // 1. Learn/refresh screen profile whenever a full snapshot or post-action screen fingerprint exists
        if let snap = snapshotResult, let fp = postFingerprint {
            let screenKey = "\(appKey)::\(fp.signature)"
            var profile = store.screens[screenKey] ?? LearnedScreenProfile(
                appName: appName,
                screenSignature: fp.signature,
                screenSummary: fp.summary,
                windowTitleSample: snap.windowTitle,
                visitCount: 0,
                lastSeen: event.timestamp,
                topElements: []
            )
            profile.visitCount += 1
            profile.lastSeen = event.timestamp
            profile.screenSummary = fp.summary
            if let wt = snap.windowTitle, !wt.isEmpty, wt != "-" {
                profile.windowTitleSample = wt
            }

            if profile.topElements.isEmpty {
                let bounds = snap.screenBounds
                var sampled: [LearnedElementEntry] = []
                for el in snap.elements where !el.label.isEmpty && el.label.count <= 48 {
                    let nx = bounds.width > 1 ? ((el.centerPoint.x - bounds.x) / bounds.width * 1000.0).rounded() / 1000.0 : 0.0
                    let ny = bounds.height > 1 ? ((el.centerPoint.y - bounds.y) / bounds.height * 1000.0).rounded() / 1000.0 : 0.0
                    sampled.append(LearnedElementEntry(
                        role: el.role,
                        label: el.label,
                        source: el.source.rawValue,
                        normalizedX: nx,
                        normalizedY: ny,
                        interactionCount: 0
                    ))
                    if sampled.count >= 20 { break }
                }
                profile.topElements = sampled
            }
            store.screens[screenKey] = profile
            mutated = true
        }

        // 2. Learn action -> screen/delta transition edge for interactive actions
        if let effective = event.actionEffective, let fromSig = preContext.screenSignature {
            let roleKey = event.targetRole ?? "-"
            let labelKey = (event.targetLabel ?? event.targetRef ?? "-").lowercased()
            let edgeKey = "\(appKey)::\(fromSig)::\(event.command)::\(roleKey)::\(labelKey)"

            var edge = store.transitions[edgeKey] ?? LearnedTransitionEdge(
                appName: appName,
                fromScreenSignature: fromSig,
                fromScreenSummary: preContext.screenSummary,
                command: event.command,
                targetRole: event.targetRole,
                targetLabel: event.targetLabel ?? event.targetRef,
                targetSource: event.targetSource,
                attemptCount: 0,
                effectiveCount: 0,
                zeroDeltaCount: 0,
                totalElapsedMs: 0,
                modeStats: [:],
                outcomes: [:],
                lastSeen: event.timestamp
            )
            edge.attemptCount += 1
            if effective {
                edge.effectiveCount += 1
            } else {
                edge.zeroDeltaCount += 1
            }
            edge.totalElapsedMs += event.elapsedMs
            edge.lastSeen = event.timestamp
            if edge.fromScreenSummary == nil {
                edge.fromScreenSummary = preContext.screenSummary
            }

            let modeKey = event.actionMode ?? event.command
            var mStats = edge.modeStats[modeKey] ?? ModeEffectivenessStats(attempts: 0, effective: 0, totalElapsedMs: 0)
            mStats.attempts += 1
            if effective { mStats.effective += 1 }
            mStats.totalElapsedMs += event.elapsedMs
            edge.modeStats[modeKey] = mStats

            let destSig: String = {
                if let afterSig = event.screenSignatureAfter, afterSig != fromSig {
                    return afterSig
                }
                return "same_screen"
            }()
            var outSummary = edge.outcomes[destSig] ?? TransitionOutcomeSummary(
                toScreenSignature: destSig,
                toScreenSummary: destSig == "same_screen" ? preContext.screenSummary : event.screenSummaryAfter,
                toWindowTitle: event.windowTitleAfter,
                count: 0,
                sampleAddedElements: []
            )
            outSummary.count += 1
            if destSig != "same_screen", let s = event.screenSummaryAfter {
                outSummary.toScreenSummary = s
            }
            if let wt = event.windowTitleAfter, !wt.isEmpty {
                outSummary.toWindowTitle = wt
            }
            if outSummary.sampleAddedElements.isEmpty, let samples = postActionDiff?.addedElementSamples, !samples.isEmpty {
                outSummary.sampleAddedElements = Array(samples.prefix(6))
            }
            edge.outcomes[destSig] = outSummary
            store.transitions[edgeKey] = edge
            mutated = true

            // Increment interaction count on the matching learned element if known
            let fromScreenKey = "\(appKey)::\(fromSig)"
            if var fromScreen = store.screens[fromScreenKey],
               let lbl = event.targetLabel,
               let idx = fromScreen.topElements.firstIndex(where: { $0.label == lbl && ($0.role == event.targetRole || event.targetRole == nil) }) {
                fromScreen.topElements[idx].interactionCount += 1
                store.screens[fromScreenKey] = fromScreen
            }
        }

        if mutated {
            saveKnowledgeStoreLocked(store)
        }
    }

    public func recentTelemetryEvents(limit: Int = 500, appFilter: String? = nil) -> [UITelemetryEvent] {
        lock.lock()
        let content = try? String(contentsOf: telemetryFileURL, encoding: .utf8)
        lock.unlock()

        guard let content else { return [] }
        let decoder = JSONDecoder()
        let allEvents = content.split(separator: "\n").compactMap { line -> UITelemetryEvent? in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? decoder.decode(UITelemetryEvent.self, from: data)
        }
        let filtered: [UITelemetryEvent] = {
            guard let filter = appFilter?.trimmingCharacters(in: .whitespacesAndNewlines), !filter.isEmpty else {
                return allEvents
            }
            return allEvents.filter { ($0.appName ?? "").localizedCaseInsensitiveContains(filter) }
        }()
        return Array(filtered.suffix(max(1, limit)))
    }

    /// Aggregates `ui_telemetry.jsonl` and `ui_knowledge.json` into a periodic optimization report.
    public func generateInsightsReport(appFilter: String? = nil, limit: Int = 500) -> UIOptimizationReport {
        let events = recentTelemetryEvents(limit: limit, appFilter: appFilter)
        let store = loadKnowledgeStore()

        let filteredScreens = store.screens.values.filter { s in
            guard let filter = appFilter, !filter.isEmpty else { return true }
            return s.appName.localizedCaseInsensitiveContains(filter)
        }
        let filteredTransitions = store.transitions.values.filter { t in
            guard let filter = appFilter, !filter.isEmpty else { return true }
            return t.appName.localizedCaseInsensitiveContains(filter)
        }

        let successCount = events.filter { $0.success }.count
        let errorCount = events.count - successCount
        let snapEvents = events.filter { $0.command == "snapshot" }
        let redundantSnaps = events.filter { $0.optimizationHints.contains("redundant_snapshot_unchanged_screen") }
        let snapAfterDiff = events.filter { $0.snapshotAfterActionDiff }
        let zeroDelta = events.filter { $0.actionEffective == false && $0.success }
        let retries = events.filter { $0.repeatedTargetStreak >= 2 }
        let maxStreak = events.map(\.sameScreenStreak).max() ?? 0
        let avgToolMs = events.isEmpty ? 0 : events.map(\.elapsedMs).reduce(0, +) / events.count

        let validGaps = events.compactMap(\.gapSincePrevCommandMs).filter { $0 >= 0 && $0 <= 300_000 }
        let avgGapMs = validGaps.isEmpty ? nil : validGaps.reduce(0, +) / validGaps.count

        let axTimings = events.compactMap(\.axScanMs)
        let avgAxMs = axTimings.isEmpty ? nil : axTimings.reduce(0, +) / axTimings.count
        let ocrTimings = events.compactMap(\.ocrMs).filter { $0 > 0 }
        let avgOcrMs = ocrTimings.isEmpty ? nil : ocrTimings.reduce(0, +) / ocrTimings.count

        var hotspots: [UIOptimizationHotspot] = []

        // 1. Group zero-delta / ineffective action hotspots from learned transitions
        for edge in filteredTransitions where edge.zeroDeltaCount > 0 {
            let targetDesc = [edge.targetRole, edge.targetLabel].compactMap { $0 }.joined(separator: ":")
            let modes = edge.modeStats.map { "\($0.key)=\($0.value.effective)/\($0.value.attempts)" }.sorted().joined(separator: ", ")
            hotspots.append(UIOptimizationHotspot(
                category: "零变化/重试动作",
                appName: edge.appName,
                description: "\(edge.command) \(targetDesc) 出现 \(edge.zeroDeltaCount) 次无 UI 变化 (modes: \(modes))",
                count: edge.zeroDeltaCount,
                avgElapsedMs: edge.avgElapsedMs,
                recommendation: "针对此控件 (\(edge.targetRole ?? "element")) 检查是否应改用 AXShowMenu / 物理或后台坐标点击，或调整 action fallback 策略。"
            ))
        }

        // 2. Redundant snapshot hotspots by app
        var snapsByApp: [String: [UITelemetryEvent]] = [:]
        for ev in redundantSnaps + snapAfterDiff {
            snapsByApp[ev.appName ?? "Unknown", default: []].append(ev)
        }
        for (app, list) in snapsByApp {
            let wastedTokens = list.compactMap(\.estimatedTokens).reduce(0, +)
            let avgMs = list.map(\.elapsedMs).reduce(0, +) / max(1, list.count)
            hotspots.append(UIOptimizationHotspot(
                category: "冗余快照/连续操作",
                appName: app,
                description: "画面未变或 post-action diff 已返回变化后仍触发完整 snapshot（约浪费 \(wastedTokens) tokens）",
                count: list.count,
                avgElapsedMs: avgMs,
                recommendation: "连续同界面操作可复用已有 @e 引用或使用 cux batch；仅在界面签名/标题发生预期跳转时再 snapshot。"
            ))
        }

        // 3. Slow perception hotspots
        let slowSnaps = snapEvents.filter { ($0.axScanMs ?? 0) + ($0.ocrMs ?? 0) > 400 || $0.elapsedMs > 500 }
        if !slowSnaps.isEmpty {
            let grouped = Dictionary(grouping: slowSnaps) { $0.appName ?? "Unknown" }
            for (app, list) in grouped {
                let avgMs = list.map(\.elapsedMs).reduce(0, +) / list.count
                hotspots.append(UIOptimizationHotspot(
                    category: "慢速界面感知",
                    appName: app,
                    description: "snapshot 耗时偏高（平均 \(avgMs)ms）",
                    count: list.count,
                    avgElapsedMs: avgMs,
                    recommendation: "对 AX 树足够丰富的页面可优先 --no-ocr 或 cux query 局部检索，减少全屏 OCR 开销。"
                ))
            }
        }

        // 4. Command error hotspots
        let errEvents = events.filter { !$0.success }
        if !errEvents.isEmpty {
            let grouped = Dictionary(grouping: errEvents) { "\($0.appName ?? "Unknown")::\($0.errorCode ?? "error")" }
            for (_, list) in grouped {
                let first = list[0]
                hotspots.append(UIOptimizationHotspot(
                    category: "执行失败/异常",
                    appName: first.appName ?? "Unknown",
                    description: "\(first.command) \(first.targetLabel ?? first.targetRef ?? "") 报错 \(first.errorCode ?? "error"): \(first.errorMessage ?? "")",
                    count: list.count,
                    avgElapsedMs: list.map(\.elapsedMs).reduce(0, +) / list.count,
                    recommendation: "检查目标元素匹配策略或界面刷新时机，必要时触发自动重试或刷新快照。"
                ))
            }
        }

        hotspots.sort {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0.avgElapsedMs > $1.avgElapsedMs
        }

        let sortedTransitions = filteredTransitions.sorted {
            if $0.attemptCount != $1.attemptCount { return $0.attemptCount > $1.attemptCount }
            return $0.effectivenessRate > $1.effectivenessRate
        }

        let frameEvents = events.filter { $0.frameVerificationMode != nil }
        let frameFallbacks = frameEvents.filter { ($0.frameVerificationMode ?? "").contains("fallback") || ($0.frameVerificationMode ?? "").contains("incremental") }
        let avgFrameMs: Int? = {
            let values = frameEvents.compactMap(\.frameVerificationMs)
            guard !values.isEmpty else { return nil }
            return values.reduce(0, +) / values.count
        }()

        return UIOptimizationReport(
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            telemetryFilePath: telemetryFileURL.path,
            knowledgeFilePath: knowledgeFileURL.path,
            analyzedEvents: events.count,
            successCount: successCount,
            errorCount: errorCount,
            snapshotCount: snapEvents.count,
            redundantSnapshotCount: redundantSnaps.count,
            snapshotAfterDiffCount: snapAfterDiff.count,
            zeroDeltaActionCount: zeroDelta.count,
            repeatedRetryCount: retries.count,
            maxSameScreenStreak: maxStreak,
            avgToolElapsedMs: avgToolMs,
            avgAgentGapMs: avgGapMs,
            avgAxScanMs: avgAxMs,
            avgOcrMs: avgOcrMs,
            frameVerificationCount: frameEvents.count,
            avgFrameVerificationMs: avgFrameMs,
            frameFallbackCount: frameFallbacks.count,
            learnedScreenCount: filteredScreens.count,
            learnedTransitionCount: filteredTransitions.count,
            hotspots: hotspots,
            topLearnedTransitions: Array(sortedTransitions.prefix(20))
        )
    }
}
