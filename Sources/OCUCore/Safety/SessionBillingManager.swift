import Foundation
import Darwin

/// Represents the identified AI Agent and LLM Model currently operating OpenComputerUse.
public struct AgentOperatorIdentity: Codable, Equatable, Sendable {
    public var agentName: String
    public var modelName: String
    public var clientPid: Int32
    public var sourceDescription: String

    public init(
        agentName: String,
        modelName: String,
        clientPid: Int32 = getpid(),
        sourceDescription: String = "auto"
    ) {
        self.agentName = agentName
        self.modelName = modelName
        self.clientPid = clientPid
        self.sourceDescription = sourceDescription
    }
}

/// Per-1M token pricing entry in USD.
public struct ModelPriceRate: Codable, Equatable, Sendable {
    public var modelFamily: String
    public var inputPerMillionUSD: Double
    public var outputPerMillionUSD: Double

    public init(modelFamily: String, inputPerMillionUSD: Double, outputPerMillionUSD: Double) {
        self.modelFamily = modelFamily
        self.inputPerMillionUSD = inputPerMillionUSD
        self.outputPerMillionUSD = outputPerMillionUSD
    }
}

/// Individual step recorded inside a ComputerUse session bill.
public struct UsageStepRecord: Codable, Equatable, Sendable {
    public var timestamp: String
    public var command: String
    public var targetApp: String?
    public var targetDescription: String
    public var elapsedMs: Int
    public var inputTokens: Int
    public var outputTokens: Int
    public var visionTokens: Int
    public var savedTokens: Int

    public init(
        timestamp: String = ISO8601DateFormatter().string(from: Date()),
        command: String,
        targetApp: String? = nil,
        targetDescription: String,
        elapsedMs: Int,
        inputTokens: Int,
        outputTokens: Int,
        visionTokens: Int,
        savedTokens: Int = 0
    ) {
        self.timestamp = timestamp
        self.command = command
        self.targetApp = targetApp
        self.targetDescription = targetDescription
        self.elapsedMs = elapsedMs
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.visionTokens = visionTokens
        self.savedTokens = savedTokens
    }
}

/// Complete receipt / bill for a ComputerUse session ("一次完整使用 ComputerUse 的账单").
public struct UsageSessionBill: Codable, Equatable, Sendable, Identifiable {
    public var id: String { billId }
    public var billId: String
    public var startTime: String
    public var endTime: String
    public var agentName: String
    public var modelName: String
    public var sessionKey: String?
    public var targetApps: [String]
    public var actionCount: Int
    public var totalDurationSeconds: Double
    public var activeExecutionMs: Int
    public var inputTokens: Int
    public var outputTokens: Int
    public var visionTokens: Int
    public var totalTokens: Int
    public var savedTokens: Int
    public var costUSD: Double
    public var savedCostUSD: Double
    public var steps: [UsageStepRecord]

    public init(
        billId: String = UUID().uuidString.prefix(8).lowercased(),
        startTime: String,
        endTime: String,
        agentName: String,
        modelName: String,
        sessionKey: String? = nil,
        targetApps: [String],
        actionCount: Int,
        totalDurationSeconds: Double,
        activeExecutionMs: Int,
        inputTokens: Int,
        outputTokens: Int,
        visionTokens: Int,
        totalTokens: Int,
        savedTokens: Int,
        costUSD: Double,
        savedCostUSD: Double,
        steps: [UsageStepRecord]
    ) {
        self.billId = billId
        self.startTime = startTime
        self.endTime = endTime
        self.agentName = agentName
        self.modelName = modelName
        self.sessionKey = sessionKey
        self.targetApps = targetApps
        self.actionCount = actionCount
        self.totalDurationSeconds = totalDurationSeconds
        self.activeExecutionMs = activeExecutionMs
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.visionTokens = visionTokens
        self.totalTokens = totalTokens
        self.savedTokens = savedTokens
        self.costUSD = costUSD
        self.savedCostUSD = savedCostUSD
        self.steps = steps
    }

    public var toolExecutionSeconds: Double {
        Double(activeExecutionMs) / 1000.0
    }

    public var formattedDurationSummary: String {
        let totalSec = max(totalDurationSeconds, toolExecutionSeconds)
        return String(
            format: "总耗时 %.2fs + ComputerUse工具调用耗时 %.2fs (%dms, 共 %d 步)",
            totalSec,
            toolExecutionSeconds,
            activeExecutionMs,
            actionCount
        )
    }

    public var formattedDurationCompact: String {
        let totalSec = max(totalDurationSeconds, toolExecutionSeconds)
        return String(
            format: "总耗时 %.1fs + 工具耗时 %.1fs (%d步)",
            totalSec,
            toolExecutionSeconds,
            actionCount
        )
    }

    public func formatReceiptText() -> String {
        let appsStr = targetApps.isEmpty ? "系统桌面" : targetApps.joined(separator: ", ")
        let cnyEstimate = costUSD * 7.20
        var lines: [String] = []
        lines.append("╔══════════════════════════════════════════════════════════════════╗")
        lines.append("║                   🧾 ComputerUseX 使用账单明细                    ║")
        lines.append("╠══════════════════════════════════════════════════════════════════╣")
        lines.append("║ 账单编号 (Bill ID)   : #\(billId) (\(endTime))")
        lines.append("║ 操作主体 (Agent)     : 🤖 \(agentName)")
        lines.append("║ 驱动模型 (Model)     : 🧠 \(modelName.isEmpty ? "-" : modelName)")
        lines.append("║ 操控应用 (Apps)      : 🖥️ \(appsStr)")
        lines.append("║ 耗时统计 (Duration)  : ⏱️ \(formattedDurationSummary)")
        lines.append("║ Token 消耗明细       : 📊 共 \(totalTokens) Tokens")
        lines.append("║   ├─ 输入 (Prompt)   : \(inputTokens) Tokens")
        lines.append("║   └─ 输出 (Snapshot) : \(outputTokens) Tokens (含视觉 Token: \(visionTokens))")
        lines.append("║ 折算费用 (Cost USD)  : 💵 $\(String(format: "%.5f", costUSD)) USD (约 ¥\(String(format: "%.4f", cnyEstimate)) CNY)")
        lines.append("╚══════════════════════════════════════════════════════════════════╝")
        return lines.joined(separator: "\n")
    }
}

/// Automatically detects which AI Agent and LLM Model is invoking `cux` and tracks concurrent per-session usage bills.
public final class SessionBillingManager: @unchecked Sendable {
    public static let shared = SessionBillingManager()

    private struct ActiveBillingSession {
        var sessionKey: String
        var billId: String
        var startDate: Date
        var lastActivityDate: Date
        var operatorIdentity: AgentOperatorIdentity
        var targetApps: [String] = []
        var steps: [UsageStepRecord] = []
        var inputTokens: Int = 0
        var outputTokens: Int = 0
        var visionTokens: Int = 0
        var savedTokens: Int = 0
        var executionMs: Int = 0
        var idleFinalizeWorkItem: DispatchWorkItem?
    }

    private let lock = NSLock()
    private let baseDirectoryOverride: URL?
    private var mcpClientName: String?
    private var mcpModelHint: String?
    private var lastExplicitAgent: String?
    private var lastExplicitModel: String?
    private var lastModelByAgent: [String: String] = [:]

    // Multi-session active billing dictionary keyed by `sessionKey`
    private var activeSessions: [String: ActiveBillingSession] = [:]
    private var lastActiveSessionKey: String? = nil

    /// Idle window (seconds) after which an active sequence of ComputerUse commands is finalized into a complete bill.
    /// Set to 300s (5 minutes) so multi-turn Agent workflows (where the LLM reasons, renders flowcharts, or runs tools
    /// for 30–180s between GUI steps) stay in one continuous task session bill instead of fragmenting.
    public var sessionIdleTimeoutSeconds: TimeInterval = 300.0

    private var effectiveBaseDirectory: URL {
        if let override = baseDirectoryOverride {
            try? FileManager.default.createDirectory(at: override, withIntermediateDirectories: true)
            return override
        }
        return AuditAndSecurityGuard.shared.baseDirectory
    }

    public var billsFileURL: URL {
        effectiveBaseDirectory.appendingPathComponent("bills.jsonl")
    }

    public var operatorStateFileURL: URL {
        effectiveBaseDirectory.appendingPathComponent("operator_context.json")
    }

    public init(baseDirectory: URL? = nil) {
        self.baseDirectoryOverride = baseDirectory
        loadPersistedOperatorContext()
    }

    public func resetForTesting() {
        lock.lock()
        for session in activeSessions.values {
            session.idleFinalizeWorkItem?.cancel()
        }
        activeSessions.removeAll()
        lastActiveSessionKey = nil
        mcpClientName = nil
        mcpModelHint = nil
        lastExplicitAgent = nil
        lastExplicitModel = nil
        lastModelByAgent.removeAll()
        lock.unlock()
        try? FileManager.default.removeItem(at: billsFileURL)
        try? FileManager.default.removeItem(at: operatorStateFileURL)
    }

    public func activeSessionKeys() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return Array(activeSessions.keys).sorted()
    }

    public static func resolveSessionKey(for request: IPCRequest, resolvedAgentName: String? = nil) -> String {
        if let sid = request.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            return "sid:\(sid)"
        }
        let rawAgent = resolvedAgentName ?? request.agentName ?? "default"
        let normAgent = normalizeAgentDisplayName(rawAgent).lowercased()
        let safeAgent = normAgent.isEmpty ? "default" : normAgent
        if let cpid = request.clientPid, cpid > 0 {
            return "agent:\(safeAgent):pid:\(cpid)"
        }
        return "agent:\(safeAgent)"
    }

    private func loadPersistedOperatorContext() {
        guard let data = try? Data(contentsOf: operatorStateFileURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        if let a = root["agentName"] as? String, !a.isEmpty {
            lastExplicitAgent = Self.normalizeAgentDisplayName(a)
        }
        if let m = root["modelName"] as? String, !m.isEmpty {
            lastExplicitModel = m
        }
        if let map = root["modelsByAgent"] as? [String: String] {
            for (k, v) in map where !k.isEmpty && !v.isEmpty {
                let norm = Self.normalizeAgentDisplayName(k)
                if Self.isModelCompatibleWithAgent(model: v, agent: norm) {
                    lastModelByAgent[norm] = v
                }
            }
        } else if let a = lastExplicitAgent, let m = lastExplicitModel,
                  Self.isModelCompatibleWithAgent(model: m, agent: a) {
            lastModelByAgent[a] = m
        }
    }

    private func savePersistedOperatorContext(agent: String?, model: String?) {
        var root: [String: Any] = [:]
        if let data = try? Data(contentsOf: operatorStateFileURL),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            root = existing
        }
        var modelsByAgent = (root["modelsByAgent"] as? [String: String]) ?? [:]
        if let a = agent, !a.isEmpty {
            let norm = Self.normalizeAgentDisplayName(a)
            root["agentName"] = norm
            if let m = model, !m.isEmpty {
                root["modelName"] = m
                modelsByAgent[norm] = m
            } else {
                root["modelName"] = ""
            }
        } else if let m = model, !m.isEmpty {
            root["modelName"] = m
        }
        root["modelsByAgent"] = modelsByAgent
        if let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: operatorStateFileURL, options: .atomic)
        }
    }

    // MARK: - Pricing Table

    public static func priceRate(for modelName: String) -> ModelPriceRate {
        let lower = modelName.lowercased()
        if lower.contains("argon") || lower.contains("gemini 4") || lower.contains("gemini-4") {
            return ModelPriceRate(modelFamily: "Gemini 4 Argon Medium", inputPerMillionUSD: 1.50, outputPerMillionUSD: 10.0)
        } else if lower.contains("opus") {
            return ModelPriceRate(modelFamily: "Claude Opus 4", inputPerMillionUSD: 15.0, outputPerMillionUSD: 75.0)
        } else if lower.contains("haiku") {
            return ModelPriceRate(modelFamily: "Claude 3.5 Haiku", inputPerMillionUSD: 0.80, outputPerMillionUSD: 4.0)
        } else if lower.contains("sonnet") || lower.contains("claude") {
            return ModelPriceRate(modelFamily: "Claude Sonnet 4", inputPerMillionUSD: 3.0, outputPerMillionUSD: 15.0)
        } else if lower.contains("flash") {
            return ModelPriceRate(modelFamily: "Gemini 2.5 Flash", inputPerMillionUSD: 0.15, outputPerMillionUSD: 0.60)
        } else if lower.contains("gemini") {
            return ModelPriceRate(modelFamily: "Gemini 2.5 Pro", inputPerMillionUSD: 1.25, outputPerMillionUSD: 10.0)
        } else if lower.contains("o3") || lower.contains("codex") || lower.contains("gpt-5") {
            return ModelPriceRate(modelFamily: "GPT-5 Codex / o3", inputPerMillionUSD: 2.0, outputPerMillionUSD: 8.0)
        } else if lower.contains("gpt-4o-mini") || lower.contains("gpt-4.1-mini") {
            return ModelPriceRate(modelFamily: "GPT-4.1 Mini", inputPerMillionUSD: 0.40, outputPerMillionUSD: 1.60)
        } else if lower.contains("gpt") {
            return ModelPriceRate(modelFamily: "GPT-4.1", inputPerMillionUSD: 2.0, outputPerMillionUSD: 8.0)
        }
        // Default blended frontier agent model rate ($2.50 / $10.00 per 1M)
        return ModelPriceRate(modelFamily: modelName, inputPerMillionUSD: 2.50, outputPerMillionUSD: 10.0)
    }

    public static func computeCostUSD(inputTokens: Int, outputTokens: Int, modelName: String) -> Double {
        let rate = priceRate(for: modelName)
        let inCost = (Double(inputTokens) / 1_000_000.0) * rate.inputPerMillionUSD
        let outCost = (Double(outputTokens) / 1_000_000.0) * rate.outputPerMillionUSD
        return inCost + outCost
    }

    // MARK: - Automatic Caller Agent & Model Detection

    public static func normalizeAgentDisplayName(_ rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower == "dsh" || lower == "dsh-mcp-client" || lower.hasPrefix("dsh-") || lower.hasPrefix("dsh_") || lower.contains("deepseek harness") {
            return "dsh"
        } else if lower.contains("antigravity") {
            return "Antigravity"
        } else if lower.contains("openclaw") || lower.contains("clawd") {
            return "OpenClaw"
        } else if lower.contains("claude") {
            return "Claude Code"
        } else if lower.contains("codex") {
            return "OpenAI Codex"
        } else if lower.contains("opencode") {
            return "OpenCode"
        } else if lower.contains("minimax") || lower.contains("mmx") || lower.contains("mcode") {
            return "MiniMaxCode"
        } else if lower.contains("harness") || lower.contains("hermes") {
            return "Harness"
        } else if lower == "pi" || lower.contains("pi-coding") || lower.contains("pi_agent") {
            return "Pi"
        } else if lower.contains("cursor") {
            return "Cursor Agent"
        } else if lower.contains("windsurf") {
            return "Windsurf Cascade"
        } else if lower.contains("gemini") {
            return "Gemini CLI"
        }
        return trimmed
    }

    public func registerMCPClient(name: String?, modelHint: String? = nil) {
        let normalizedName = name.map { Self.normalizeAgentDisplayName($0) }
        let inferredOrExplicitModel: String?
        if let m = modelHint?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
            inferredOrExplicitModel = m
        } else if let n = normalizedName, !n.isEmpty {
            let inferred = Self.inferModelForAgent(n, ancestryText: n.lowercased())
            inferredOrExplicitModel = inferred.isEmpty ? nil : inferred
        } else {
            inferredOrExplicitModel = nil
        }

        lock.lock()
        if let n = normalizedName, !n.isEmpty {
            mcpClientName = n
            lastExplicitAgent = n
            if let m = inferredOrExplicitModel, !m.isEmpty {
                mcpModelHint = m
                lastExplicitModel = m
                lastModelByAgent[n] = m
            } else {
                mcpModelHint = nil
            }
        } else if let m = inferredOrExplicitModel, !m.isEmpty {
            mcpModelHint = m
            lastExplicitModel = m
        }
        lock.unlock()
        if (normalizedName != nil && !normalizedName!.isEmpty) || (inferredOrExplicitModel != nil && !inferredOrExplicitModel!.isEmpty) {
            savePersistedOperatorContext(agent: normalizedName, model: inferredOrExplicitModel)
        }
    }

    /// Inspects explicit flags, environment variables, MCP handshake, live macOS process ancestry (`getppid()` chain with
    /// full executable path + command-line arguments), and persisted per-agent operator context to determine which AI Agent
    /// and LLM Model is currently operating ComputerUseX in real time.
    public func detectCurrentOperator(
        explicitAgent: String? = nil,
        explicitModel: String? = nil
    ) -> AgentOperatorIdentity {
        let env = ProcessInfo.processInfo.environment

        let cleanExplicitAgent = explicitAgent?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanExplicitModel = explicitModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedExplicitAgent = (cleanExplicitAgent != nil && !cleanExplicitAgent!.isEmpty)
            ? Self.normalizeAgentDisplayName(cleanExplicitAgent!)
            : nil

        lock.lock()
        let prevStickyAgent = lastExplicitAgent
        let currentMcpAgent = mcpClientName
        let currentMcpModel = mcpModelHint
        let storedModelMap = lastModelByAgent
        lock.unlock()

        // Walk parent process chain (up to 9 levels) to detect the live calling Agent process
        let ancestry = Self.collectProcessAncestry(maxDepth: 9)
        let joinedAncestry = ancestry.joined(separator: " | ").lowercased()
        let liveAncestryAgent = Self.detectAgentFromAncestryAndEnv(joinedAncestry: joinedAncestry, env: env)

        var resolvedAgent: String? = normalizedExplicitAgent
        if resolvedAgent == nil || resolvedAgent!.isEmpty {
            if let envAgent = env["CUX_AGENT"] ?? env["OCU_AGENT"] ?? env["MCP_CLIENT_NAME"], !envAgent.isEmpty {
                resolvedAgent = Self.normalizeAgentDisplayName(envAgent)
            } else if let mcpAgent = currentMcpAgent, !mcpAgent.isEmpty {
                resolvedAgent = Self.normalizeAgentDisplayName(mcpAgent)
            } else if let liveAgent = liveAncestryAgent, !liveAgent.isEmpty {
                resolvedAgent = liveAgent
            } else if let sticky = prevStickyAgent, !sticky.isEmpty {
                resolvedAgent = Self.normalizeAgentDisplayName(sticky)
            } else if FileManager.default.fileExists(atPath: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity").path) {
                resolvedAgent = "Antigravity"
            } else {
                resolvedAgent = "Terminal CLI Agent"
            }
        }

        let finalAgent = resolvedAgent ?? "Terminal CLI Agent"
        let agentOwnStickyModel = storedModelMap[finalAgent]

        var resolvedModel: String? = (cleanExplicitModel?.isEmpty == false) ? cleanExplicitModel : nil
        if resolvedModel == nil {
            if let envModel = env["CUX_MODEL"] ?? env["OCU_MODEL"] ?? env["ANTHROPIC_MODEL"] ?? env["OPENAI_MODEL"] ?? env["GEMINI_MODEL"] ?? env["MINIMAX_MODEL"],
               !envModel.isEmpty,
               Self.isModelCompatibleWithAgent(model: envModel, agent: finalAgent) {
                resolvedModel = envModel
            } else if let mcpMod = currentMcpModel,
                      !mcpMod.isEmpty,
                      currentMcpAgent == finalAgent,
                      Self.isModelCompatibleWithAgent(model: mcpMod, agent: finalAgent) {
                resolvedModel = mcpMod
            } else if let ownMod = agentOwnStickyModel,
                      !ownMod.isEmpty,
                      Self.isModelCompatibleWithAgent(model: ownMod, agent: finalAgent) {
                resolvedModel = ownMod
            } else {
                resolvedModel = Self.inferModelForAgent(finalAgent, ancestryText: joinedAncestry)
            }
        }

        let finalModel = resolvedModel ?? ""

        lock.lock()
        let prevForAgent = lastModelByAgent[finalAgent]
        let shouldPersist = (lastExplicitAgent != finalAgent) || (!finalModel.isEmpty && prevForAgent != finalModel)
        lastExplicitAgent = finalAgent
        if !finalModel.isEmpty {
            lastExplicitModel = finalModel
            lastModelByAgent[finalAgent] = finalModel
        }
        lock.unlock()

        if shouldPersist {
            savePersistedOperatorContext(agent: finalAgent, model: finalModel.isEmpty ? nil : finalModel)
        }

        return AgentOperatorIdentity(
            agentName: finalAgent,
            modelName: finalModel,
            clientPid: getpid(),
            sourceDescription: (cleanExplicitModel?.isEmpty == false) ? "agent-reported" : (finalModel.isEmpty ? "unknown" : "ancestry")
        )
    }

    private static func detectAgentFromAncestryAndEnv(joinedAncestry: String, env: [String: String]) -> String? {
        if joinedAncestry.contains("dsh-mcp-client") || joinedAncestry.contains("deepseek-harness") || joinedAncestry.contains("/dsh ") || env["DSH_AGENT"] != nil {
            return "dsh"
        } else if joinedAncestry.contains("antigravity") || env["ANTIGRAVITY_AGENT"] != nil || env["__CFBundleIdentifier"]?.lowercased().contains("antigravity") == true {
            return "Antigravity"
        } else if joinedAncestry.contains("openclaw") || joinedAncestry.contains("clawd") || env["OPENCLAW_HOME"] != nil {
            return "OpenClaw"
        } else if joinedAncestry.contains("claude") || env["CLAUDECODE"] != nil {
            return "Claude Code"
        } else if joinedAncestry.contains("codex") || env["CODEX_SANDBOX"] != nil {
            return "OpenAI Codex"
        } else if joinedAncestry.contains("opencode") || env["OPENCODE"] != nil {
            return "OpenCode"
        } else if joinedAncestry.contains("minimax") || joinedAncestry.contains("mmx") || joinedAncestry.contains("mcode") || env["MINIMAX_API_KEY"] != nil {
            return "MiniMaxCode"
        } else if joinedAncestry.contains("harness") || joinedAncestry.contains("hermes") || env["HARNESS_AGENT"] != nil {
            return "Harness"
        } else if joinedAncestry.contains("pi-coding") || joinedAncestry.contains("/pi ") || env["PI_AGENT_DIR"] != nil {
            return "Pi"
        } else if joinedAncestry.contains("cursor.app") || joinedAncestry.contains("cursor-") {
            return "Cursor Agent"
        } else if joinedAncestry.contains("windsurf") {
            return "Windsurf Cascade"
        } else if joinedAncestry.contains("gemini-cli") || joinedAncestry.contains("@google/gemini-cli") {
            return "Gemini CLI"
        }
        return nil
    }

    public static func isModelCompatibleWithAgent(model: String, agent: String) -> Bool {
        let lowerAgent = agent.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let lowerModel = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowerModel.isEmpty else { return false }
        // Never allow Antigravity's internal "Gemini 4 Argon" default to bleed into any other agent.
        if lowerModel.contains("argon") && !lowerAgent.contains("antigravity") {
            return false
        }
        if lowerAgent.contains("antigravity") {
            return lowerModel.contains("gemini") || lowerModel.contains("argon") || lowerModel.contains("claude")
        }
        if lowerAgent.contains("openclaw") {
            return true
        }
        if lowerAgent == "dsh" || lowerAgent.hasPrefix("dsh-") {
            return !lowerModel.contains("argon")
        }
        if lowerAgent.contains("codex") {
            return lowerModel.contains("codex") || lowerModel.contains("gpt") || lowerModel.contains("o1") || lowerModel.contains("o3") || lowerModel.contains("o4")
        }
        if lowerAgent.contains("claude") {
            return lowerModel.contains("claude") || lowerModel.contains("sonnet") || lowerModel.contains("opus") || lowerModel.contains("haiku")
        }
        if lowerAgent.contains("minimax") || lowerAgent.contains("mmx") {
            return lowerModel.contains("minimax") || lowerModel.contains("abab")
        }
        return true
    }

    public static func inferModelForAgent(_ agent: String, ancestryText: String) -> String {
        let lowerAgent = agent.lowercased()
        let home = FileManager.default.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment

        if lowerAgent == "dsh" || lowerAgent.hasPrefix("dsh-") {
            if let dshModel = env["DSH_MODEL"] ?? env["DEEPSEEK_MODEL"], !dshModel.isEmpty {
                return dshModel
            }
            return ""
        }

        if lowerAgent.contains("codex") {
            if let toml = try? String(contentsOf: home.appendingPathComponent(".codex/config.toml"), encoding: .utf8) {
                for line in toml.split(separator: "\n") {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("model") && trimmed.contains("=") {
                        let val = trimmed.split(separator: "=").last?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .replacingOccurrences(of: "\"", with: "")
                            .replacingOccurrences(of: "'", with: "")
                        if let v = val, !v.isEmpty { return v }
                    }
                }
            }
            return "gpt-5-codex"
        }

        if lowerAgent.contains("openclaw") {
            let clawConfigURL = home.appendingPathComponent(".openclaw/openclaw.json")
            if let data = try? Data(contentsOf: clawConfigURL),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let agents = root["agents"] as? [String: Any],
               let defaults = agents["defaults"] as? [String: Any],
               let modelDict = defaults["model"] as? [String: Any],
               let primary = modelDict["primary"] as? String,
               !primary.isEmpty {
                return primary
            }
            return "claude-sonnet-4"
        }

        if lowerAgent.contains("claude") {
            let claudeSettingsURL = home.appendingPathComponent(".claude/settings.json")
            if let data = try? Data(contentsOf: claudeSettingsURL),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let model = root["model"] as? String,
               !model.isEmpty {
                return model
            }
            return "claude-sonnet-4"
        }

        if lowerAgent.contains("minimax") || lowerAgent.contains("mmx") {
            return "MiniMax-M2.5"
        }

        if lowerAgent.contains("opencode") {
            return "claude-sonnet-4"
        }

        if lowerAgent.contains("pi") {
            return "claude-sonnet-4"
        }

        if lowerAgent.contains("harness") || lowerAgent.contains("hermes") {
            return "claude-sonnet-4"
        }

        if lowerAgent.contains("antigravity") {
            return "Gemini 4 Argon Medium"
        }

        if lowerAgent.contains("cursor") {
            return "claude-sonnet-4"
        }

        if lowerAgent.contains("gemini") {
            return "Gemini 2.5 Pro"
        }

        return ""
    }

    private static func collectProcessAncestry(maxDepth: Int) -> [String] {
        var results: [String] = []
        var pid = getpid()
        for _ in 0..<maxDepth {
            guard pid > 1 else { break }
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
            let rc = sysctl(&mib, 4, &info, &size, nil, 0)
            guard rc == 0 else { break }

            let comm = withUnsafePointer(to: &info.kp_proc.p_comm) { ptr -> String in
                let raw = UnsafeRawPointer(ptr).assumingMemoryBound(to: CChar.self)
                return String(cString: raw)
            }

            // Also resolve full executable path and command-line arguments via KERN_PROCARGS2
            // so Node/Electron/Python wrappers reveal their real parent Agent (e.g. Antigravity.app, openclaw, claude, codex)
            let procArgs = readProcessArguments(pid: pid)
            if !procArgs.isEmpty {
                results.append("\(comm) (\(procArgs))")
            } else {
                results.append(comm)
            }

            let ppid = info.kp_eproc.e_ppid
            if ppid == pid || ppid <= 1 { break }
            pid = ppid
        }
        return results
    }

    private static func readProcessArguments(pid: pid_t) -> String {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size < 65536 else {
            return ""
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else {
            return ""
        }
        var argc: Int32 = 0
        memcpy(&argc, &buffer, MemoryLayout<Int32>.size)
        let maxArgs = min(Int(max(1, argc)), 8)
        var pos = MemoryLayout<Int32>.size

        var tokens: [String] = []
        // First string is the executable path
        while pos < size && buffer[pos] == 0 { pos += 1 }
        let start = pos
        while pos < size && buffer[pos] != 0 { pos += 1 }
        if pos > start, let execPath = String(bytes: buffer[start..<pos], encoding: .utf8) {
            tokens.append(execPath)
        }
        // Skip null padding after execPath
        while pos < size && buffer[pos] == 0 { pos += 1 }

        // Read up to `maxArgs` argv strings
        for _ in 0..<maxArgs {
            guard pos < size else { break }
            let argStart = pos
            while pos < size && buffer[pos] != 0 { pos += 1 }
            if pos > argStart, let argStr = String(bytes: buffer[argStart..<pos], encoding: .utf8), !argStr.isEmpty {
                if argStr.count <= 220 {
                    tokens.append(argStr)
                }
            }
            pos += 1
        }
        return tokens.joined(separator: " ")
    }

    // MARK: - Real-Time Command Metering & Billing

    public static func estimateTokens(for text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var asciiCount = 0
        var nonAsciiCount = 0
        for scalar in text.unicodeScalars {
            if scalar.value < 128 {
                asciiCount += 1
            } else {
                nonAsciiCount += 1
            }
        }
        // ~4 ASCII chars per token, ~1.4 CJK/Unicode chars per token
        let estimated = Int((Double(asciiCount) / 3.8).rounded(.up)) + Int((Double(nonAsciiCount) / 1.4).rounded(.up))
        return max(1, estimated)
    }

    /// Immediately updates the active operator identity for this session and broadcasts `.operatorStatus`
    /// BEFORE a command starts executing — without finalizing or disrupting any other concurrent Agent session.
    public func notifyCommandStarting(request: IPCRequest, sessionKey: String? = nil) {
        let ignoredCommands: Set<String> = ["hud_event", "status", "bill", "bills", "audit", "dashboard", "open", "session_finish", "config"]
        if ignoredCommands.contains(request.command) {
            return
        }

        let identity = detectCurrentOperator(
            explicitAgent: request.agentName,
            explicitModel: request.modelName
        )
        let sk = sessionKey ?? ExecutionSessionContext.currentSessionKey ?? Self.resolveSessionKey(for: request, resolvedAgentName: identity.agentName)

        lock.lock()
        var actionCount = 0
        var totalTokens = 0
        var runningCost = 0.0
        if var existing = activeSessions[sk] {
            existing.operatorIdentity = identity
            existing.lastActivityDate = Date()
            activeSessions[sk] = existing
            actionCount = existing.steps.count
            totalTokens = existing.inputTokens + existing.outputTokens
            runningCost = Self.computeCostUSD(
                inputTokens: existing.inputTokens,
                outputTokens: existing.outputTokens,
                modelName: identity.modelName
            )
        }
        lastActiveSessionKey = sk
        lock.unlock()

        let targetDesc = request.target ?? request.app ?? request.command
        KillSwitchMonitor.shared.emitHUDEvent(
            .operatorStatus(
                agentName: identity.agentName,
                modelName: identity.modelName,
                currentAction: "\(request.command) → \(targetDesc)",
                actionCount: actionCount,
                totalTokens: totalTokens,
                costUSD: runningCost
            ),
            sessionKey: sk
        )
    }

    /// Records a single command execution into its own session bill and emits scoped live operator HUD updates.
    public func recordCommandUsage(
        request: IPCRequest,
        response: IPCResponse,
        elapsedMs: Int,
        sessionKey: String? = nil
    ) {
        let ignoredCommands: Set<String> = ["hud_event", "status", "bill", "bills", "audit", "batch", "dashboard", "open", "session_finish", "config"]
        if ignoredCommands.contains(request.command) {
            return
        }

        let identity = detectCurrentOperator(
            explicitAgent: request.agentName,
            explicitModel: request.modelName
        )
        let sk = sessionKey ?? ExecutionSessionContext.currentSessionKey ?? Self.resolveSessionKey(for: request, resolvedAgentName: identity.agentName)

        let reqData = (try? JSONEncoder().encode(request)) ?? Data()
        let reqStr = String(data: reqData, encoding: .utf8) ?? ""
        let stepInputTokens = 160 + Self.estimateTokens(for: reqStr)

        var stepOutputTokens = 45
        var stepVisionTokens = 0
        var stepSavedTokens = 0
        var targetApp: String? = request.app
        var targetDesc: String = request.target ?? request.command

        if let snap = response.snapshot {
            targetApp = snap.activeApp
            targetDesc = "\(snap.activeApp) (\(snap.elements.count) elements)"
            let compactStr = snap.formatCompact()
            stepOutputTokens = Self.estimateTokens(for: compactStr)
            stepSavedTokens += Int(Double(stepOutputTokens) * 1.4)

            if snap.imageDeduplicated == true {
                stepSavedTokens += 1150
            } else if snap.imageBase64 != nil || snap.annotatedScreenshotPath != nil || snap.screenshotPath != nil {
                stepVisionTokens = 1100
                stepOutputTokens += stepVisionTokens
            }
        } else if let out = response.outcome {
            targetDesc = out.targetDescription
            let outText = [out.action, out.targetDescription, out.details].compactMap { $0 }.joined(separator: " ")
            stepOutputTokens = max(28, Self.estimateTokens(for: outText))
            if out.details?.contains("focus:") == true || out.details?.contains("changed:") == true || out.details?.contains("added(") == true {
                stepSavedTokens += 950
            }
        }

        let now = Date()
        let snapApp = ElementSnapshotStore.shared.currentSnapshot(forSession: sk)?.activeApp

        lock.lock()
        var session = activeSessions[sk] ?? ActiveBillingSession(
            sessionKey: sk,
            billId: String(UUID().uuidString.prefix(8)).lowercased(),
            startDate: now.addingTimeInterval(-Double(max(1, elapsedMs)) / 1000.0),
            lastActivityDate: now,
            operatorIdentity: identity
        )
        session.lastActivityDate = now
        session.operatorIdentity = identity

        if let app = targetApp, !app.isEmpty, !session.targetApps.contains(app) {
            session.targetApps.append(app)
        } else if let snapApp, !snapApp.isEmpty, !session.targetApps.contains(snapApp) {
            session.targetApps.append(snapApp)
        }

        let stepRecord = UsageStepRecord(
            command: request.command,
            targetApp: targetApp ?? session.targetApps.last,
            targetDescription: targetDesc,
            elapsedMs: elapsedMs,
            inputTokens: stepInputTokens,
            outputTokens: stepOutputTokens,
            visionTokens: stepVisionTokens,
            savedTokens: stepSavedTokens
        )
        session.steps.append(stepRecord)
        session.inputTokens += stepInputTokens
        session.outputTokens += stepOutputTokens
        session.visionTokens += stepVisionTokens
        session.savedTokens += stepSavedTokens
        session.executionMs += max(1, elapsedMs)

        let totalTokens = session.inputTokens + session.outputTokens
        let runningCost = Self.computeCostUSD(
            inputTokens: session.inputTokens,
            outputTokens: session.outputTokens,
            modelName: identity.modelName
        )
        let actionCount = session.steps.count
        activeSessions[sk] = session
        lastActiveSessionKey = sk
        lock.unlock()

        KillSwitchMonitor.shared.emitHUDEvent(
            .operatorStatus(
                agentName: identity.agentName,
                modelName: identity.modelName,
                currentAction: "\(request.command) → \(targetDesc)",
                actionCount: actionCount,
                totalTokens: totalTokens,
                costUSD: runningCost
            ),
            sessionKey: sk
        )

        scheduleIdleSessionFinalize(for: sk)
    }

    private func scheduleIdleSessionFinalize(for sessionKey: String) {
        lock.lock()
        guard var session = activeSessions[sessionKey] else {
            lock.unlock()
            return
        }
        session.idleFinalizeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            _ = self.finalizeSessionIfActive(sessionKey: sessionKey, isIdleTimeout: true)
        }
        session.idleFinalizeWorkItem = item
        activeSessions[sessionKey] = session
        let timeout = sessionIdleTimeoutSeconds
        lock.unlock()

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: item)
    }

    private func resolveTargetSessionKeyLocked(sessionKey: String?, agentName: String?) -> String? {
        if let sk = sessionKey, activeSessions[sk] != nil {
            return sk
        }
        if let rawAgent = agentName?.trimmingCharacters(in: .whitespacesAndNewlines), !rawAgent.isEmpty {
            let norm = Self.normalizeAgentDisplayName(rawAgent)
            if let hit = activeSessions.values.first(where: { $0.operatorIdentity.agentName == norm }) {
                return hit.sessionKey
            }
            if let sk = sessionKey, sk.hasPrefix("sid:") {
                return nil
            }
        }
        if sessionKey == nil && agentName == nil {
            if let last = lastActiveSessionKey, activeSessions[last] != nil {
                return last
            }
            if activeSessions.count == 1 {
                return activeSessions.keys.first
            }
            return activeSessions.values.max(by: { $0.lastActivityDate < $1.lastActivityDate })?.sessionKey
        }
        return nil
    }

    private func buildBill(from session: ActiveBillingSession, effectiveEnd: Date, explicitInputTokens: Int? = nil, explicitOutputTokens: Int? = nil) -> UsageSessionBill {
        let activeSec = Double(session.executionMs) / 1000.0
        let totalWallSec = max(activeSec, effectiveEnd.timeIntervalSince(session.startDate))
        let inTok = explicitInputTokens ?? session.inputTokens
        let outTok = explicitOutputTokens ?? session.outputTokens
        let totTok = inTok + outTok
        let cost = Self.computeCostUSD(
            inputTokens: inTok,
            outputTokens: outTok,
            modelName: session.operatorIdentity.modelName
        )
        let savedCost = Self.computeCostUSD(
            inputTokens: session.savedTokens / 2,
            outputTokens: session.savedTokens / 2,
            modelName: session.operatorIdentity.modelName
        )
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return UsageSessionBill(
            billId: session.billId,
            startTime: formatter.string(from: session.startDate),
            endTime: formatter.string(from: effectiveEnd),
            agentName: session.operatorIdentity.agentName,
            modelName: session.operatorIdentity.modelName,
            sessionKey: session.sessionKey,
            targetApps: session.targetApps,
            actionCount: session.steps.count,
            totalDurationSeconds: totalWallSec,
            activeExecutionMs: session.executionMs,
            inputTokens: inTok,
            outputTokens: outTok,
            visionTokens: session.visionTokens,
            totalTokens: totTok,
            savedTokens: session.savedTokens,
            costUSD: cost,
            savedCostUSD: savedCost,
            steps: session.steps
        )
    }

    /// Returns a live snapshot of the requested (or most recent active) session bill, or the latest completed bill if idle.
    public func currentOrLatestBill(sessionKey: String? = nil, agentName: String? = nil) -> UsageSessionBill? {
        lock.lock()
        let effectiveKey = resolveTargetSessionKeyLocked(
            sessionKey: sessionKey ?? ExecutionSessionContext.currentSessionKey,
            agentName: agentName
        )
        if let key = effectiveKey, let session = activeSessions[key] {
            let bill = buildBill(from: session, effectiveEnd: Date())
            lock.unlock()
            return bill
        }
        lock.unlock()
        if let agentName {
            let norm = Self.normalizeAgentDisplayName(agentName)
            if let match = recentBills(limit: 20).last(where: { $0.agentName == norm }) {
                return match
            }
        }
        return recentBills(limit: 1).last
    }

    /// Finalizes ONLY the specified session (never affecting other concurrent sessions) and persists to `bills.jsonl`.
    @discardableResult
    public func finalizeSessionIfActive(
        sessionKey: String? = nil,
        agentName: String? = nil,
        explicitInputTokens: Int? = nil,
        explicitOutputTokens: Int? = nil,
        isIdleTimeout: Bool = false
    ) -> UsageSessionBill? {
        lock.lock()
        let resolvedKey = resolveTargetSessionKeyLocked(
            sessionKey: sessionKey ?? ExecutionSessionContext.currentSessionKey,
            agentName: agentName
        )
        guard let key = resolvedKey, var session = activeSessions.removeValue(forKey: key) else {
            lock.unlock()
            return nil
        }
        session.idleFinalizeWorkItem?.cancel()
        session.idleFinalizeWorkItem = nil
        if lastActiveSessionKey == key {
            lastActiveSessionKey = activeSessions.values.max(by: { $0.lastActivityDate < $1.lastActivityDate })?.sessionKey
        }
        guard !session.steps.isEmpty else {
            lock.unlock()
            return nil
        }
        let effectiveEnd = isIdleTimeout ? session.lastActivityDate : Date()
        let completedBill = buildBill(
            from: session,
            effectiveEnd: effectiveEnd,
            explicitInputTokens: explicitInputTokens,
            explicitOutputTokens: explicitOutputTokens
        )
        lock.unlock()

        persistBill(completedBill)
        KillSwitchMonitor.shared.emitHUDEvent(.sessionBillCompleted(completedBill), sessionKey: key)
        return completedBill
    }

    @discardableResult
    public func finalizeCurrentSessionIfActive(
        explicitInputTokens: Int? = nil,
        explicitOutputTokens: Int? = nil,
        isIdleTimeout: Bool = false
    ) -> UsageSessionBill? {
        finalizeSessionIfActive(
            sessionKey: ExecutionSessionContext.currentSessionKey,
            agentName: ExecutionSessionContext.currentAgentName,
            explicitInputTokens: explicitInputTokens,
            explicitOutputTokens: explicitOutputTokens,
            isIdleTimeout: isIdleTimeout
        )
    }

    private func persistBill(_ bill: UsageSessionBill) {
        lock.lock()
        defer { lock.unlock() }
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(bill),
              var line = String(data: data, encoding: .utf8) else {
            return
        }
        line.append("\n")
        guard let lineData = line.data(using: .utf8) else { return }

        if FileManager.default.fileExists(atPath: billsFileURL.path) {
            if let handle = try? FileHandle(forWritingTo: billsFileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: lineData)
            }
        } else {
            try? lineData.write(to: billsFileURL, options: .atomic)
        }
    }

    public func recentBills(limit: Int = 10) -> [UsageSessionBill] {
        lock.lock()
        defer { lock.unlock() }
        guard let content = try? String(contentsOf: billsFileURL, encoding: .utf8) else {
            return []
        }
        let lines = content.split(separator: "\n").suffix(max(1, limit))
        let decoder = JSONDecoder()
        return lines.compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return try? decoder.decode(UsageSessionBill.self, from: data)
        }
    }
}
