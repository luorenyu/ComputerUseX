import Foundation
import AppKit
import ApplicationServices

public struct BatchEnvironmentBaseline: Sendable, Equatable {
    public var frontmostPid: Int32?
    public var targetPid: Int32?
    public var targetWindowID: UInt32?
    public var sheetCount: Int
    public var openPanelVisible: Bool

    public init(
        frontmostPid: Int32? = nil,
        targetPid: Int32? = nil,
        targetWindowID: UInt32? = nil,
        sheetCount: Int = 0,
        openPanelVisible: Bool = false
    ) {
        self.frontmostPid = frontmostPid
        self.targetPid = targetPid
        self.targetWindowID = targetWindowID
        self.sheetCount = sheetCount
        self.openPanelVisible = openPanelVisible
    }
}

public enum BatchInterruptionSignal: Equatable, Sendable {
    case none
    case unexpectedModalOrSheet(String)
    case unexpectedWindowSwitch(String)

    public var haltReasonCode: String? {
        switch self {
        case .none: return nil
        case .unexpectedModalOrSheet: return "unexpected_modal_or_sheet"
        case .unexpectedWindowSwitch: return "unexpected_window_switch"
        }
    }

    public var message: String? {
        switch self {
        case .none: return nil
        case .unexpectedModalOrSheet(let msg): return msg
        case .unexpectedWindowSwitch(let msg): return msg
        }
    }
}

public struct BatchStepReport: Codable, Equatable, Sendable {
    public var index: Int
    public var command: String
    public var target: String?
    public var ok: Bool
    public var verificationStatus: ActionVerificationStatus?
    public var refusalCode: RefusalCode?
    public var message: String?
    public var elapsedMs: Int

    enum CodingKeys: String, CodingKey {
        case index
        case command
        case target
        case ok
        case verificationStatus = "verification_status"
        case refusalCode = "refusal_code"
        case message
        case elapsedMs = "elapsed_ms"
    }

    public init(
        index: Int,
        command: String,
        target: String? = nil,
        ok: Bool,
        verificationStatus: ActionVerificationStatus? = nil,
        refusalCode: RefusalCode? = nil,
        message: String? = nil,
        elapsedMs: Int = 0
    ) {
        self.index = index
        self.command = command
        self.target = target
        self.ok = ok
        self.verificationStatus = verificationStatus
        self.refusalCode = refusalCode
        self.message = message
        self.elapsedMs = elapsedMs
    }
}

public struct BatchExecutionReport: Codable, Equatable, Sendable {
    public var preflightPassed: Bool
    public var preflightError: String?
    public var totalSteps: Int
    public var executedSteps: Int
    public var skippedSteps: Int
    public var haltedAtStepIndex: Int?
    public var haltReason: String?
    public var haltMessage: String?
    public var stepReports: [BatchStepReport]
    public var trailingDiff: SnapshotDiffResult?
    public var elapsedMs: Int

    enum CodingKeys: String, CodingKey {
        case preflightPassed = "preflight_passed"
        case preflightError = "preflight_error"
        case totalSteps = "total_steps"
        case executedSteps = "executed_steps"
        case skippedSteps = "skipped_steps"
        case haltedAtStepIndex = "halted_at_step_index"
        case haltReason = "halt_reason"
        case haltMessage = "halt_message"
        case stepReports = "step_reports"
        case trailingDiff = "trailing_diff"
        case elapsedMs = "elapsed_ms"
    }

    public init(
        preflightPassed: Bool,
        preflightError: String? = nil,
        totalSteps: Int,
        executedSteps: Int,
        skippedSteps: Int,
        haltedAtStepIndex: Int? = nil,
        haltReason: String? = nil,
        haltMessage: String? = nil,
        stepReports: [BatchStepReport] = [],
        trailingDiff: SnapshotDiffResult? = nil,
        elapsedMs: Int = 0
    ) {
        self.preflightPassed = preflightPassed
        self.preflightError = preflightError
        self.totalSteps = totalSteps
        self.executedSteps = executedSteps
        self.skippedSteps = skippedSteps
        self.haltedAtStepIndex = haltedAtStepIndex
        self.haltReason = haltReason
        self.haltMessage = haltMessage
        self.stepReports = stepReports
        self.trailingDiff = trailingDiff
        self.elapsedMs = elapsedMs
    }
}

public struct BatchPreflightResult: Sendable {
    public var ok: Bool
    public var failedStepIndex: Int?
    public var error: OCUError?

    public static let passed = BatchPreflightResult(ok: true, failedStepIndex: nil, error: nil)
}

/// Hardened batch runner providing:
/// 1. Whole-batch preflight validation (schema, command allowlist, step limit, snapshot/ref freshness, confirm gate, focus-stealing guard) with zero side effects on failure.
/// 2. Mid-batch circuit breaker halting immediately on step failure, structured refusal, unexpected modal/sheet/window switch, or configurable `stop_on_noop`.
/// 3. Single trailing incremental snapshot diff receipt relative to pre-batch baseline (on both completion and halt).
public final class BatchExecutionEngine: @unchecked Sendable {
    public static let shared = BatchExecutionEngine()
    public static let defaultMaxSteps = 20
    public static let hardMaxSteps = 50

    public static let allowedCommands: Set<String> = [
        "click", "move", "type", "type_verified", "press", "scroll", "drag",
        "wait", "snapshot", "query", "secondary_action", "secondary-action",
        "upload_file", "upload-file", "browser", "apps"
    ]

    private static let mutatingCommands: Set<String> = [
        "click", "type", "type_verified", "press", "scroll", "drag",
        "secondary_action", "secondary-action", "upload_file", "upload-file"
    ]

    public var snapshotStore: ElementSnapshotStore
    public var stepExecutor: ((IPCRequest, Bool) -> IPCResponse)?
    public var baselineSnapshotProvider: ((IPCRequest) -> SnapshotResult?)?
    public var postBatchSnapshotProvider: ((SnapshotResult?) -> SnapshotResult?)?
    public var environmentBaselineProvider: ((SnapshotResult?) -> BatchEnvironmentBaseline)?
    public var interruptionDetector: ((BatchEnvironmentBaseline, IPCRequest) -> BatchInterruptionSignal)?

    public init(snapshotStore: ElementSnapshotStore = .shared) {
        self.snapshotStore = snapshotStore
    }

    public func preflight(request: IPCRequest) -> BatchPreflightResult {
        guard let steps = request.steps, !steps.isEmpty else {
            return BatchPreflightResult(
                ok: false,
                failedStepIndex: nil,
                error: OCUError(
                    code: .invalidArguments,
                    message: "Batch command requires a non-empty 'steps' array.",
                    recoveryHint: "Provide steps to execute sequentially."
                )
            )
        }

        let effectiveMaxSteps = max(1, min(Self.hardMaxSteps, request.maxSteps ?? Self.defaultMaxSteps))
        if steps.count > effectiveMaxSteps {
            let refusal = RefusalDetails(
                refusalCode: .batchPreflightFailed,
                reason: "Batch has \(steps.count) steps, exceeding limit of \(effectiveMaxSteps) (hard max: \(Self.hardMaxSteps)).",
                suggestion: "Split the batch into smaller chunks or increase max_steps up to \(Self.hardMaxSteps).",
                requiresFocus: false
            )
            return BatchPreflightResult(
                ok: false,
                failedStepIndex: nil,
                error: OCUError.refused(refusal, code: .batchPreflightFailed)
            )
        }

        var sawInBatchSnapshot = false
        for (idx, rawStep) in steps.enumerated() {
            let cmd = rawStep.command.lowercased()
            if cmd == "batch" {
                let refusal = RefusalDetails(
                    refusalCode: .batchPreflightFailed,
                    reason: "Nested batch step at index \(idx) is not allowed.",
                    suggestion: "Flatten nested steps into a single batch array.",
                    requiresFocus: false
                )
                return BatchPreflightResult(ok: false, failedStepIndex: idx, error: OCUError.refused(refusal, code: .batchPreflightFailed))
            }
            guard Self.allowedCommands.contains(cmd) else {
                return BatchPreflightResult(
                    ok: false,
                    failedStepIndex: idx,
                    error: OCUError(
                        code: .invalidArguments,
                        message: "Batch step \(idx) uses unsupported command '\(rawStep.command)'.",
                        recoveryHint: "Allowed batch commands: \(Self.allowedCommands.sorted().joined(separator: ", "))."
                    )
                )
            }

            let effFocus = rawStep.focus ?? request.focus ?? false
            let effConfirm = rawStep.confirm ?? request.confirm ?? false
            let effSnapshotId = rawStep.snapshotId ?? request.snapshotId

            if cmd == "snapshot" || cmd == "query" {
                sawInBatchSnapshot = true
                continue
            }

            // Parameter schema checks
            if let err = validateStepSchema(cmd: cmd, step: rawStep, index: idx, effFocus: effFocus) {
                return BatchPreflightResult(ok: false, failedStepIndex: idx, error: err)
            }

            // Validate snapshot versions, element refs, and destructive confirm gate before any in-batch snapshot refreshes refs.
            if !sawInBatchSnapshot {
                if let err = validateStepTargetAndConfirm(
                    cmd: cmd,
                    step: rawStep,
                    index: idx,
                    effSnapshotId: effSnapshotId,
                    effConfirm: effConfirm
                ) {
                    return BatchPreflightResult(ok: false, failedStepIndex: idx, error: err)
                }
            } else if rawStep.snapshotId != nil {
                // Explicit per-step snapshot_id must still be valid even after an in-batch snapshot.
                if let err = validateStepTargetAndConfirm(
                    cmd: cmd,
                    step: rawStep,
                    index: idx,
                    effSnapshotId: rawStep.snapshotId,
                    effConfirm: effConfirm
                ) {
                    return BatchPreflightResult(ok: false, failedStepIndex: idx, error: err)
                }
            }
        }

        return .passed
    }

    private func validateStepSchema(cmd: String, step: IPCRequest, index: Int, effFocus: Bool) -> OCUError? {
        switch cmd {
        case "click":
            let hasTarget = (step.target?.isEmpty == false)
            let hasCoords = (step.x != nil && step.y != nil)
            guard hasTarget || hasCoords else {
                return OCUError(
                    code: .invalidArguments,
                    message: "Batch step \(index) ('click') requires 'target' or both 'x' and 'y'.",
                    recoveryHint: "Supply a target ref like '@e1' or explicit (x, y) coordinates."
                )
            }
        case "type":
            let hasText = (step.text?.isEmpty == false)
            let hasImage = (step.outputPath?.isEmpty == false)
            guard hasText || hasImage else {
                return OCUError(
                    code: .invalidArguments,
                    message: "Batch step \(index) ('type') requires non-empty 'text' or 'image'.",
                    recoveryHint: "Provide text to type or an image path."
                )
            }
        case "type_verified":
            let hasText = (step.text?.isEmpty == false)
            let hasTarget = (step.target?.isEmpty == false)
            let hasOffset = abs(step.dx ?? 0) > 0.1 || abs(step.dy ?? 0) > 0.1
            let hasNewlines = (step.text?.contains("\n") == true) || (step.text?.contains("\r") == true)
            let isVirtual = step.virtualCursor ?? MouseController.shared.useVirtualCursorByDefault
            guard isVirtual,
                  step.force != true,
                  step.submit != true,
                  step.clearFirst == true,
                  !hasOffset,
                  step.x == nil,
                  step.y == nil,
                  (step.outputPath?.isEmpty != false),
                  !hasNewlines,
                  hasText,
                  hasTarget else {
                return OCUError(
                    code: .invalidArguments,
                    message: "Verified input requires an explicit native field ref, --clear, and nonempty single-line text; it never submits.",
                    recoveryHint: "Use type @eN <text> --clear --require-focus without coordinates, --submit or --force."
                )
            }
        case "press":
            guard let keys = step.keys, !keys.isEmpty else {
                return OCUError(
                    code: .invalidArguments,
                    message: "Batch step \(index) ('press') requires non-empty 'keys'.",
                    recoveryHint: "Provide a shortcut like 'enter' or 'cmd+c'."
                )
            }
            do {
                _ = try KeyboardController.parseShortcut(keys)
            } catch let ocuErr as OCUError {
                return ocuErr
            } catch {
                return OCUError(code: .invalidArguments, message: "Invalid shortcut '\(keys)' in step \(index).", recoveryHint: "Use standard key names.")
            }
            if !effFocus && BackgroundGuard.isFocusRequiredShortcut(keys) {
                let refusal = RefusalDetails(
                    refusalCode: .focusRequired,
                    reason: "Batch step \(index) ('press \(keys)') can steal foreground focus and is refused without focus: true.",
                    suggestion: "Pass focus: true on the step or batch, or remove the focus-stealing shortcut.",
                    requiresFocus: true
                )
                return OCUError.refused(refusal)
            }
        case "upload_file", "upload-file":
            guard let path = step.outputPath ?? step.text ?? step.target, !path.isEmpty else {
                return OCUError(
                    code: .invalidArguments,
                    message: "Batch step \(index) ('upload_file') requires a file path.",
                    recoveryHint: "Provide --path /absolute/path/to/file."
                )
            }
            if let refusal = BackgroundGuard.evaluateUploadFile(focus: effFocus, targetApp: step.app) {
                return OCUError.refused(refusal)
            }
            let expanded = (path as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expanded) else {
                return OCUError(
                    code: .invalidArguments,
                    message: "Batch step \(index) ('upload_file') path does not exist: \(expanded)",
                    recoveryHint: "Provide an existing local file path."
                )
            }
        case "drag":
            let hasStart = (step.target?.isEmpty == false) || (step.x != nil && step.y != nil)
            let hasEnd = (step.toTarget?.isEmpty == false) || (step.toX != nil && step.toY != nil)
            guard hasStart && hasEnd else {
                return OCUError(
                    code: .invalidArguments,
                    message: "Batch step \(index) ('drag') requires both start and destination.",
                    recoveryHint: "Specify from/to element refs or coordinates."
                )
            }
        case "secondary_action", "secondary-action":
            guard step.target?.isEmpty == false else {
                return OCUError(
                    code: .invalidArguments,
                    message: "Batch step \(index) ('secondary_action') requires a target element ref.",
                    recoveryHint: "Pass target: '@e1'."
                )
            }
        case "move":
            let hasTarget = (step.target?.isEmpty == false)
            let hasCoords = (step.x != nil && step.y != nil)
            guard hasTarget || hasCoords else {
                return OCUError(
                    code: .invalidArguments,
                    message: "Batch step \(index) ('move') requires 'target' or (x, y).",
                    recoveryHint: "Pass target or coordinates."
                )
            }
        default:
            break
        }
        return nil
    }

    private func validateStepTargetAndConfirm(
        cmd: String,
        step: IPCRequest,
        index: Int,
        effSnapshotId: String?,
        effConfirm: Bool
    ) -> OCUError? {
        guard let target = step.target, !target.isEmpty,
              ["click", "type", "type_verified", "move", "scroll", "drag", "secondary_action", "secondary-action"].contains(cmd) else {
            return nil
        }
        do {
            let parsed = try ElementSnapshotStore.parseElementReference(target, explicitSnapshotId: effSnapshotId)
            // Only enforce snapshot validation during preflight for explicit element refs (`@eN`, `s<id>:@eN`) or explicit `snapshot_id`.
            // Bare label lookups may resolve dynamically at runtime.
            if parsed.isElementRef || parsed.snapshotId != nil {
                let resolved = try snapshotStore.resolveValidatedTarget(
                    target,
                    expectedSnapshotId: effSnapshotId,
                    expectedApp: step.app,
                    expectedWindowID: step.windowID
                )
                if cmd == "click",
                   !effConfirm,
                   MouseController.destructiveGuardEnabled,
                   MouseController.isDestructiveLabel(resolved.element.label) {
                    let refusal = RefusalDetails(
                        refusalCode: .confirmationRequired,
                        reason: "Batch step \(index) clicks destructive element \(resolved.element.ref) \"\(resolved.element.label)\" without confirm: true.",
                        suggestion: "Ask the user to approve this action, then re-run the batch with confirm: true.",
                        requiresFocus: false,
                        targetApp: resolved.element.appName,
                        targetWindowID: resolved.element.windowID,
                        snapshotId: resolved.snapshot.snapshotId
                    )
                    return OCUError.refused(refusal, code: .confirmationRequired)
                }
            }
            if cmd == "drag", let toRef = step.toTarget, !toRef.isEmpty {
                let parsedTo = try ElementSnapshotStore.parseElementReference(toRef, explicitSnapshotId: effSnapshotId)
                if parsedTo.isElementRef || parsedTo.snapshotId != nil {
                    _ = try snapshotStore.resolveValidatedTarget(
                        toRef,
                        expectedSnapshotId: effSnapshotId,
                        expectedApp: step.app,
                        expectedWindowID: step.windowID
                    )
                }
            }
        } catch let ocuErr as OCUError {
            return ocuErr
        } catch {
            return OCUError(code: .invalidArguments, message: error.localizedDescription, recoveryHint: "Check step \(index) target reference.")
        }
        return nil
    }

    public func execute(_ request: IPCRequest, isDaemonContext: Bool = false) -> IPCResponse {
        let batchStart = Date()
        let steps = request.steps ?? []

        // Phase A: Whole-batch preflight (zero side effects on failure)
        let pre = preflight(request: request)
        if !pre.ok {
            let err = pre.error ?? OCUError(
                code: .batchPreflightFailed,
                message: "Batch preflight failed.",
                recoveryHint: "Fix the invalid step and retry."
            )
            let report = BatchExecutionReport(
                preflightPassed: false,
                preflightError: err.message,
                totalSteps: steps.count,
                executedSteps: 0,
                skippedSteps: steps.count,
                haltedAtStepIndex: pre.failedStepIndex,
                haltReason: err.refusalCode?.rawValue ?? "preflight_failed",
                haltMessage: err.message,
                stepReports: [],
                trailingDiff: nil,
                elapsedMs: Int(Date().timeIntervalSince(batchStart) * 1000)
            )
            return IPCResponse(
                id: request.id,
                ok: false,
                batchOutcomes: [],
                batchReport: report,
                refusal: err.refusal,
                error: err
            )
        }

        // Phase B: Sequential execution with mid-batch circuit breaker
        let sessionKey = ExecutionSessionContext.currentSessionKey ?? SessionBillingManager.resolveSessionKey(for: request)
        ActionVisualChoreographer.shared.beginBatch(sessionKey: sessionKey)
        defer { ActionVisualChoreographer.shared.endBatch(sessionKey: sessionKey) }

        let baselineSnap = baselineSnapshotProvider?(request) ?? snapshotStore.currentSnapshot(forSession: sessionKey)
        let baselineEnv = environmentBaselineProvider?(baselineSnap) ?? Self.captureLiveEnvironmentBaseline(from: baselineSnap)
        let runner = stepExecutor ?? { req, isDaemon in OCUCommandExecutor.shared.execute(req, isDaemonContext: isDaemon) }
        let trailingDiffEnabled = request.trailingDiff ?? true
        let batchStopOnNoop = request.stopOnNoop ?? false

        var outcomes: [ActionOutcome] = []
        var stepReports: [BatchStepReport] = []
        var lastSnapshot: SnapshotResult? = nil
        var haltedIdx: Int? = nil
        var haltReason: String? = nil
        var haltMessage: String? = nil
        var haltError: OCUError? = nil
        var haltRefusal: RefusalDetails? = nil

        for (idx, var step) in steps.enumerated() {
            if step.virtualCursor == nil { step.virtualCursor = request.virtualCursor }
            if step.focus == nil { step.focus = request.focus }
            if step.confirm == nil { step.confirm = request.confirm }
            if step.snapshotId == nil { step.snapshotId = request.snapshotId }
            if let outerAgent = request.agentName, !outerAgent.isEmpty {
                let normOuter = SessionBillingManager.normalizeAgentDisplayName(outerAgent)
                if let stepAgent = step.agentName, !stepAgent.isEmpty {
                    step.agentName = SessionBillingManager.normalizeAgentDisplayName(stepAgent)
                } else {
                    step.agentName = normOuter
                }
            } else if let stepAgent = step.agentName, !stepAgent.isEmpty {
                step.agentName = SessionBillingManager.normalizeAgentDisplayName(stepAgent)
            }
            if step.modelName == nil || step.modelName?.isEmpty == true {
                step.modelName = request.modelName
            }
            if step.sessionId == nil { step.sessionId = request.sessionId }
            if step.clientPid == nil { step.clientPid = request.clientPid }

            let stepStopOnNoop = step.stopOnNoop ?? batchStopOnNoop
            if trailingDiffEnabled && !stepStopOnNoop {
                step.skipPostActionDiff = true
            } else if step.skipPostActionDiff == nil {
                step.skipPostActionDiff = false
            }

            let stepStart = Date()
            let stepResp = runner(step, isDaemonContext)
            let stepMs = Int(Date().timeIntervalSince(stepStart) * 1000)
            let verifyStatus = stepResp.outcome?.verificationStatus ?? (stepResp.error?.refusalCode != nil ? .refused : nil)
            let refusalCode = stepResp.refusal?.refusalCode ?? stepResp.outcome?.refusalCode ?? stepResp.error?.refusalCode

            stepReports.append(BatchStepReport(
                index: idx,
                command: step.command,
                target: step.target ?? step.keys ?? step.app,
                ok: stepResp.ok,
                verificationStatus: verifyStatus,
                refusalCode: refusalCode,
                message: stepResp.ok ? stepResp.outcome?.verificationReason : stepResp.error?.message,
                elapsedMs: stepMs
            ))

            if let out = stepResp.outcome {
                outcomes.append(out)
            }
            if let snap = stepResp.snapshot {
                lastSnapshot = snap
                outcomes.append(ActionOutcome(
                    action: "snapshot",
                    targetDescription: "\(snap.activeApp) (\(snap.elements.count) elements)",
                    elapsedMs: stepMs,
                    snapshotId: snap.snapshotId
                ))
            }

            // Breaker 1: Failure or structured refusal
            if !stepResp.ok || verifyStatus == .refused || refusalCode != nil {
                haltedIdx = idx
                haltReason = refusalCode?.rawValue ?? "step_failed"
                haltMessage = stepResp.error?.message ?? stepResp.refusal?.reason ?? "Batch step \(idx) failed or was refused."
                haltRefusal = stepResp.refusal ?? stepResp.error?.refusal
                haltError = stepResp.error ?? OCUError(
                    code: .batchCircuitBroken,
                    message: haltMessage!,
                    recoveryHint: "Inspect step_reports and trailing_diff before retrying.",
                    refusalCode: refusalCode ?? .batchCircuitBroken,
                    refusal: haltRefusal
                )
                break
            }

            // Breaker 2: Unexpected modal/sheet/alert or window switch after mutating step
            let cmd = step.command.lowercased()
            let allowsFocusChange = (step.focus == true) || cmd == "apps" || cmd == "upload_file" || cmd == "upload-file"
            if Self.mutatingCommands.contains(cmd) && !allowsFocusChange {
                let signal = interruptionDetector?(baselineEnv, step) ?? Self.detectLiveInterruption(baseline: baselineEnv)
                if signal != .none {
                    haltedIdx = idx
                    haltReason = signal.haltReasonCode ?? "unexpected_interruption"
                    haltMessage = signal.message ?? "Unexpected UI interruption detected after step \(idx)."
                    let refusal = RefusalDetails(
                        refusalCode: .batchCircuitBroken,
                        reason: haltMessage!,
                        suggestion: "Inspect the trailing_diff to handle the modal/window change before resuming.",
                        requiresFocus: false,
                        targetApp: baselineSnap?.activeApp,
                        targetWindowID: baselineEnv.targetWindowID
                    )
                    haltRefusal = refusal
                    haltError = OCUError.refused(refusal, code: .batchCircuitBroken)
                    break
                }
            }

            // Breaker 3: Configurable stop_on_noop
            let shouldStopOnNoop = step.stopOnNoop ?? request.stopOnNoop ?? false
            if shouldStopOnNoop && verifyStatus == .suspectedNoop {
                haltedIdx = idx
                haltReason = "suspected_noop"
                haltMessage = "Batch step \(idx) ('\(step.command)') finished with suspected_noop and stop_on_noop is enabled."
                let refusal = RefusalDetails(
                    refusalCode: .batchCircuitBroken,
                    reason: haltMessage!,
                    suggestion: "Inspect trailing_diff and target state before retrying step \(idx).",
                    requiresFocus: false,
                    targetApp: baselineSnap?.activeApp,
                    targetWindowID: baselineEnv.targetWindowID
                )
                haltRefusal = refusal
                haltError = OCUError.refused(refusal, code: .batchCircuitBroken)
                break
            }

            if idx + 1 < steps.count && stepExecutor == nil {
                Thread.sleep(forTimeInterval: 0.08)
            }
        }

        // Phase C: Single trailing incremental snapshot diff receipt (always on completion OR mid-batch halt)
        let executedCount = stepReports.count
        let skippedCount = max(0, steps.count - executedCount)
        var trailingDiff: SnapshotDiffResult? = nil
        if trailingDiffEnabled && executedCount > 0 {
            let postSnap: SnapshotResult?
            if let provider = postBatchSnapshotProvider {
                postSnap = provider(baselineSnap)
            } else if let base = baselineSnap, base.activePid > 0 {
                // Lightweight AX-only capture (no OCR, no screenshot) to avoid heavy overhead.
                postSnap = try? snapshotStore.captureSnapshot(
                    appName: base.activeApp,
                    preferredWindowID: base.windowID,
                    focusFirst: false,
                    windowOnly: true,
                    enableOCR: false,
                    enableSoM: false,
                    dedupImage: false,
                    outputPath: nil,
                    includeBase64: false
                )
            } else {
                postSnap = lastSnapshot
            }
            if let base = baselineSnap, let after = postSnap {
                trailingDiff = ElementSnapshotStore.computeIncrementalDiff(from: base, to: after)
            }
        }

        let totalMs = Int(Date().timeIntervalSince(batchStart) * 1000)
        let report = BatchExecutionReport(
            preflightPassed: true,
            totalSteps: steps.count,
            executedSteps: executedCount,
            skippedSteps: skippedCount,
            haltedAtStepIndex: haltedIdx,
            haltReason: haltReason,
            haltMessage: haltMessage,
            stepReports: stepReports,
            trailingDiff: trailingDiff,
            elapsedMs: totalMs
        )

        if let err = haltError {
            return IPCResponse(
                id: request.id,
                ok: false,
                snapshot: lastSnapshot,
                snapshotDiff: trailingDiff,
                batchOutcomes: outcomes,
                batchReport: report,
                refusal: haltRefusal,
                error: err
            )
        }

        let summary = ActionOutcome(
            action: "batch(\(steps.count) steps)",
            targetDescription: outcomes.map { "\($0.action):\($0.targetDescription)" }.joined(separator: " -> "),
            point: outcomes.last?.point,
            details: trailingDiff.map { "diff: +\($0.added.count) -\($0.removed.count) ~\($0.changed.count)" },
            elapsedMs: totalMs,
            verificationStatus: .delivered,
            verificationReason: "All \(steps.count) batch steps executed."
        )
        return IPCResponse(
            id: request.id,
            ok: true,
            snapshot: lastSnapshot,
            snapshotDiff: trailingDiff,
            outcome: summary,
            batchOutcomes: outcomes,
            batchReport: report
        )
    }

    public static func captureLiveEnvironmentBaseline(from snapshot: SnapshotResult?) -> BatchEnvironmentBaseline {
        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let openPanel = SyntheticFocusEnforcer.shared.isOpenOrSavePanelOnScreen()
        var sheetCount = 0
        if let pid = snapshot?.activePid, pid > 0 {
            let probe = PostActionVerifier.captureLightweightProbe(pid: pid, windowID: snapshot?.windowID)
            sheetCount = probe.sheetCount
        }
        return BatchEnvironmentBaseline(
            frontmostPid: frontPid,
            targetPid: snapshot?.activePid,
            targetWindowID: snapshot?.windowID,
            sheetCount: sheetCount,
            openPanelVisible: openPanel
        )
    }

    public static func detectLiveInterruption(baseline: BatchEnvironmentBaseline) -> BatchInterruptionSignal {
        let nowOpenPanel = SyntheticFocusEnforcer.shared.isOpenOrSavePanelOnScreen()
        if !baseline.openPanelVisible && nowOpenPanel {
            return .unexpectedModalOrSheet("Unexpected macOS Open/Save file dialog appeared during batch execution.")
        }
        if let pid = baseline.targetPid, pid > 0 {
            let probe = PostActionVerifier.captureLightweightProbe(pid: pid, windowID: baseline.targetWindowID)
            if probe.sheetCount > baseline.sheetCount {
                return .unexpectedModalOrSheet("Unexpected modal sheet/alert appeared on target window (sheets: \(baseline.sheetCount)->\(probe.sheetCount)).")
            }
        }
        if let startFront = baseline.frontmostPid,
           let nowFront = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           nowFront != startFront {
            let nowName = NSRunningApplication(processIdentifier: nowFront)?.localizedName ?? "PID \(nowFront)"
            return .unexpectedWindowSwitch("Foreground window unexpectedly switched to '\(nowName)' during batch execution.")
        }
        return .none
    }
}
