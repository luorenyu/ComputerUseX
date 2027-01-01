import Foundation

public enum OCUErrorCode: String, Codable, Sendable {
    case permissionDenied = "ERR_PERMISSION_DENIED"
    case elementNotFound = "ERR_ELEMENT_NOT_FOUND"
    case elementStale = "ERR_ELEMENT_STALE"
    case staleSnapshot = "ERR_STALE_SNAPSHOT"
    case appNotFound = "ERR_APP_NOT_FOUND"
    case userAborted = "ERR_USER_ABORTED"
    case humanTakeover = "ERR_HUMAN_TAKEOVER"
    case confirmationRequired = "ERR_CONFIRMATION_REQUIRED"
    case noFocusedField = "ERR_NO_FOCUSED_FIELD"
    case actionNotDispatched = "ERR_ACTION_NOT_DISPATCHED"
    case inputUnverified = "ERR_INPUT_UNVERIFIED"
    case refused = "ERR_REFUSED"
    case browserAuthRequired = "ERR_BROWSER_AUTH_REQUIRED"
    case browserGrantExpired = "ERR_BROWSER_GRANT_EXPIRED"
    case navEpochMismatch = "ERR_NAV_EPOCH_MISMATCH"
    case batchPreflightFailed = "ERR_BATCH_PREFLIGHT_FAILED"
    case batchCircuitBroken = "ERR_BATCH_CIRCUIT_BROKEN"
    case blockedApp = "ERR_BLOCKED_SENSITIVE_APP"
    case invalidArguments = "ERR_INVALID_ARGUMENTS"
    case captureFailed = "ERR_SCREEN_CAPTURE_FAILED"
    case actionFailed = "ERR_ACTION_FAILED"
    case timeout = "ERR_TIMEOUT"
    case ipcError = "ERR_IPC_ERROR"
}

/// Unified snake_case refusal codes emitted when ComputerUseX declines to steal focus,
/// click through an occluded window, execute against stale state, or violate auth/batch guards.
public enum RefusalCode: String, Codable, Equatable, Sendable, CaseIterable {
    case backgroundUnavailable = "background_unavailable"
    case targetOccluded = "target_occluded"
    case windowScopeUnproven = "window_scope_unproven"
    case focusRequired = "focus_required"
    case staleSnapshot = "stale_snapshot"
    case confirmationRequired = "confirmation_required"
    case browserAuthRequired = "browser_auth_required"
    case browserGrantExpired = "browser_grant_expired"
    case navEpochMismatch = "nav_epoch_mismatch"
    case batchPreflightFailed = "batch_preflight_failed"
    case batchCircuitBroken = "batch_circuit_broken"
}

/// Unified post-action verification state attached to mutating action outcomes.
public enum ActionVerificationStatus: String, Codable, Equatable, Sendable, CaseIterable {
    case verified = "verified"
    case delivered = "delivered"
    case refused = "refused"
    case unverifiable = "unverifiable"
    case suspectedNoop = "suspected_noop"
}

public struct RefusalDetails: Codable, Equatable, Sendable {
    public var refusalCode: RefusalCode
    public var reason: String
    public var suggestion: String
    public var requiresFocus: Bool
    public var targetApp: String?
    public var targetWindowID: UInt32?
    public var occludingApp: String?
    public var snapshotId: String?
    public var expectedSnapshotId: String?
    public var currentNavEpoch: Int?
    public var expectedNavEpoch: Int?
    public var frontmostAppBefore: String?
    public var frontmostAppAfter: String?
    public var focusStolen: Bool?
    public var spaceSwitched: Bool?

    enum CodingKeys: String, CodingKey {
        case refusalCode = "refusal_code"
        case reason
        case suggestion
        case requiresFocus = "requires_focus"
        case targetApp = "target_app"
        case targetWindowID = "target_window_id"
        case occludingApp = "occluding_app"
        case snapshotId = "snapshot_id"
        case expectedSnapshotId = "expected_snapshot_id"
        case currentNavEpoch = "current_nav_epoch"
        case expectedNavEpoch = "expected_nav_epoch"
        case frontmostAppBefore = "frontmost_app_before"
        case frontmostAppAfter = "frontmost_app_after"
        case focusStolen = "focus_stolen"
        case spaceSwitched = "space_switched"
    }

    public init(
        refusalCode: RefusalCode,
        reason: String,
        suggestion: String,
        requiresFocus: Bool = false,
        targetApp: String? = nil,
        targetWindowID: UInt32? = nil,
        occludingApp: String? = nil,
        snapshotId: String? = nil,
        expectedSnapshotId: String? = nil,
        currentNavEpoch: Int? = nil,
        expectedNavEpoch: Int? = nil,
        frontmostAppBefore: String? = nil,
        frontmostAppAfter: String? = nil,
        focusStolen: Bool? = nil,
        spaceSwitched: Bool? = nil
    ) {
        self.refusalCode = refusalCode
        self.reason = reason
        self.suggestion = suggestion
        self.requiresFocus = requiresFocus
        self.targetApp = targetApp
        self.targetWindowID = targetWindowID
        self.occludingApp = occludingApp
        self.snapshotId = snapshotId
        self.expectedSnapshotId = expectedSnapshotId
        self.currentNavEpoch = currentNavEpoch
        self.expectedNavEpoch = expectedNavEpoch
        self.frontmostAppBefore = frontmostAppBefore
        self.frontmostAppAfter = frontmostAppAfter
        self.focusStolen = focusStolen
        self.spaceSwitched = spaceSwitched
    }
}

public struct OCUError: Error, LocalizedError, Codable, Equatable, Sendable {
    public var code: OCUErrorCode
    public var message: String
    public var recoveryHint: String
    public var refusalCode: RefusalCode?
    public var refusal: RefusalDetails?

    enum CodingKeys: String, CodingKey {
        case code
        case message
        case recoveryHint
        case refusalCode = "refusal_code"
        case refusal
    }

    public init(
        code: OCUErrorCode,
        message: String,
        recoveryHint: String,
        refusalCode: RefusalCode? = nil,
        refusal: RefusalDetails? = nil
    ) {
        self.code = code
        self.message = message
        self.recoveryHint = recoveryHint
        self.refusalCode = refusalCode ?? refusal?.refusalCode
        self.refusal = refusal
    }

    public static func refused(
        _ details: RefusalDetails,
        code: OCUErrorCode = .refused
    ) -> OCUError {
        OCUError(
            code: code,
            message: details.reason,
            recoveryHint: details.suggestion,
            refusalCode: details.refusalCode,
            refusal: details
        )
    }

    public var errorDescription: String? {
        if let rc = refusalCode {
            return "[\(code.rawValue) | refused:\(rc.rawValue)] \(message) (Hint: \(recoveryHint))"
        }
        return "[\(code.rawValue)] \(message) (Hint: \(recoveryHint))"
    }
}

public enum MouseButton: String, Codable, Sendable {
    case left = "left"
    case right = "right"
    case center = "center"
}

public struct PermissionStatus: Codable, Equatable, Sendable {
    public var accessibilityGranted: Bool
    public var screenRecordingGranted: Bool
    public var daemonConnected: Bool
    public var socketPath: String
    public var activeApp: String?
    public var mouseLocation: ScreenPoint
    public var screenBounds: ScreenRect
    public var scaleFactor: Double
    public var killSwitchTripped: Bool
    public var screenLocked: Bool?
    public var activeOperator: AgentOperatorIdentity?
    public var pipLayoutMode: PiPLayoutMode?
    public var pipWindowWidth: Double?

    enum CodingKeys: String, CodingKey {
        case accessibilityGranted
        case screenRecordingGranted
        case daemonConnected
        case socketPath
        case activeApp
        case mouseLocation
        case screenBounds
        case scaleFactor
        case killSwitchTripped
        case screenLocked
        case activeOperator
        case pipLayoutMode = "pip_layout_mode"
        case pipWindowWidth = "pip_window_width"
    }

    public init(
        accessibilityGranted: Bool,
        screenRecordingGranted: Bool,
        daemonConnected: Bool,
        socketPath: String,
        activeApp: String?,
        mouseLocation: ScreenPoint,
        screenBounds: ScreenRect,
        scaleFactor: Double,
        killSwitchTripped: Bool,
        screenLocked: Bool? = nil,
        activeOperator: AgentOperatorIdentity? = nil,
        pipLayoutMode: PiPLayoutMode? = nil,
        pipWindowWidth: Double? = nil
    ) {
        self.accessibilityGranted = accessibilityGranted
        self.screenRecordingGranted = screenRecordingGranted
        self.daemonConnected = daemonConnected
        self.socketPath = socketPath
        self.activeApp = activeApp
        self.mouseLocation = mouseLocation
        self.screenBounds = screenBounds
        self.scaleFactor = scaleFactor
        self.killSwitchTripped = killSwitchTripped
        self.screenLocked = screenLocked
        self.activeOperator = activeOperator
        self.pipLayoutMode = pipLayoutMode
        self.pipWindowWidth = pipWindowWidth
    }
}

public indirect enum HUDAnimationEvent: Codable, Equatable, Sendable {
    case setActiveGlow(Bool)
    case statusPill(title: String, subtitle: String?)
    case pointerTrail(points: [ScreenPoint])
    case highlightElement(rect: ScreenRect, label: String?)
    case clickRipple(point: ScreenPoint, button: MouseButton, clickCount: Int)
    case virtualCursorMove(point: ScreenPoint, windowID: UInt32?, pid: Int32?, tiltAngle: Double, label: String?)
    case virtualCursorPress(point: ScreenPoint, windowID: UInt32?, isPressed: Bool)
    case virtualCursorGlide(
        from: ScreenPoint,
        to: ScreenPoint,
        control1: ScreenPoint,
        control2: ScreenPoint,
        duration: Double,
        targetRect: ScreenRect?,
        targetLabel: String?,
        windowID: UInt32?,
        pid: Int32?
    )
    case virtualCursorPressState(
        point: ScreenPoint,
        windowID: UInt32?,
        pid: Int32?,
        isPressed: Bool
    )
    case targetHighlight(
        rect: ScreenRect?,
        label: String?,
        locked: Bool,
        windowID: UInt32?,
        pid: Int32?
    )
    case virtualCursorHide
    case pipTargetWindow(pid: Int32, windowID: UInt32, appName: String, windowTitle: String?, windowBounds: ScreenRect)
    case operatorStatus(agentName: String, modelName: String, currentAction: String, actionCount: Int, totalTokens: Int, costUSD: Double)
    case sessionBillCompleted(UsageSessionBill)
    case scoped(sessionKey: String, event: HUDAnimationEvent)
    case pipConfigChanged(layoutMode: PiPLayoutMode, windowWidth: Double)
    case clear
}

public struct ActionOutcome: Codable, Equatable, Sendable {
    public var success: Bool
    public var action: String
    public var targetDescription: String
    public var point: ScreenPoint?
    public var details: String?
    public var elapsedMs: Int
    public var verificationStatus: ActionVerificationStatus?
    public var verificationReason: String?
    public var refusalCode: RefusalCode?
    public var refusal: RefusalDetails?
    public var snapshotId: String?
    public var navEpoch: Int?
    public var frontmostAppBefore: String?
    public var frontmostAppAfter: String?
    public var focusStolen: Bool?
    public var spaceSwitched: Bool?

    enum CodingKeys: String, CodingKey {
        case success
        case action
        case targetDescription
        case point
        case details
        case elapsedMs
        case verificationStatus = "verification_status"
        case verificationReason = "verification_reason"
        case refusalCode = "refusal_code"
        case refusal
        case snapshotId = "snapshot_id"
        case navEpoch = "nav_epoch"
        case frontmostAppBefore = "frontmost_app_before"
        case frontmostAppAfter = "frontmost_app_after"
        case focusStolen = "focus_stolen"
        case spaceSwitched = "space_switched"
    }

    public init(
        success: Bool = true,
        action: String,
        targetDescription: String,
        point: ScreenPoint? = nil,
        details: String? = nil,
        elapsedMs: Int = 0,
        verificationStatus: ActionVerificationStatus? = nil,
        verificationReason: String? = nil,
        refusalCode: RefusalCode? = nil,
        refusal: RefusalDetails? = nil,
        snapshotId: String? = nil,
        navEpoch: Int? = nil,
        frontmostAppBefore: String? = nil,
        frontmostAppAfter: String? = nil,
        focusStolen: Bool? = nil,
        spaceSwitched: Bool? = nil
    ) {
        self.success = success
        self.action = action
        self.targetDescription = targetDescription
        self.point = point
        self.details = details
        self.elapsedMs = elapsedMs
        self.verificationStatus = verificationStatus
        self.verificationReason = verificationReason
        self.refusalCode = refusalCode ?? refusal?.refusalCode
        self.refusal = refusal
        self.snapshotId = snapshotId
        self.navEpoch = navEpoch
        self.frontmostAppBefore = frontmostAppBefore
        self.frontmostAppAfter = frontmostAppAfter
        self.focusStolen = focusStolen
        self.spaceSwitched = spaceSwitched
    }
}

public struct IPCRequest: Codable, Sendable {
    public var id: String
    public var command: String
    public var app: String?
    public var windowID: UInt32?
    public var windowTitle: String?
    public var role: String?
    public var target: String?
    public var toTarget: String?
    public var x: Double?
    public var y: Double?
    public var toX: Double?
    public var toY: Double?
    public var dx: Double?
    public var dy: Double?
    public var width: Double?
    public var height: Double?
    public var text: String?
    public var keys: String?
    public var button: MouseButton?
    public var clickCount: Int?
    public var ocr: Bool?
    public var som: Bool?
    public var axNative: Bool?
    public var submit: Bool?
    public var clearFirst: Bool?
    public var launch: Bool?
    public var focus: Bool?
    public var compact: Bool?
    public var windowOnly: Bool?
    public var dedupImage: Bool?
    /// Browser snapshots read the DOM instead of screenshot + OCR when true (default). `false` forces AX + OCR.
    public var dom: Bool?
    /// Acknowledges a destructive click (labels such as Delete / Transfer / 删除) after the user approved it.
    public var confirm: Bool?
    /// Types even when no editable focused field can be detected.
    public var force: Bool?
    /// Explicit snapshot version ID to validate element references against (`stale_snapshot` on mismatch).
    public var snapshotId: String?
    /// Incremental snapshot diff baseline (`"latest"` or an explicit `snapshot_id`).
    public var since: String?
    /// Expected browser navigation epoch for guarding against mid-action navigations (`nav_epoch_mismatch`).
    public var expectedNavEpoch: Int?
    /// TTL duration in seconds for `cux_browser` debug authorization grant (default: 1800 / 30m).
    public var ttlSeconds: Int?
    /// Forces CDP transport check (rejecting with auth error if unavailable/unauthorized).
    public var requireCDP: Bool?
    /// Stops `cux_batch` immediately if a step finishes with `suspected_noop`.
    public var stopOnNoop: Bool?
    /// Maximum allowed step count in `cux_batch` preflight (default: 20, hard max: 50).
    public var maxSteps: Int?
    /// Enables or disables the trailing single incremental diff receipt on `cux_batch` (default: true).
    public var trailingDiff: Bool?
    public var virtualCursor: Bool?
    public var timeout: Double?
    public var outputPath: String?
    public var agentName: String?
    public var modelName: String?
    public var sessionId: String?
    public var clientPid: Int32?
    public var skipPostActionDiff: Bool?
    public var pipLayoutMode: PiPLayoutMode?
    public var pipWindowWidth: Double?
    public var hudEvent: HUDAnimationEvent?
    public var steps: [IPCRequest]?

    public init(
        id: String = UUID().uuidString,
        command: String,
        app: String? = nil,
        windowID: UInt32? = nil,
        windowTitle: String? = nil,
        role: String? = nil,
        target: String? = nil,
        toTarget: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        toX: Double? = nil,
        toY: Double? = nil,
        dx: Double? = nil,
        dy: Double? = nil,
        width: Double? = nil,
        height: Double? = nil,
        text: String? = nil,
        keys: String? = nil,
        button: MouseButton? = nil,
        clickCount: Int? = nil,
        ocr: Bool? = nil,
        som: Bool? = nil,
        axNative: Bool? = nil,
        submit: Bool? = nil,
        clearFirst: Bool? = nil,
        launch: Bool? = nil,
        focus: Bool? = nil,
        compact: Bool? = nil,
        windowOnly: Bool? = nil,
        dedupImage: Bool? = nil,
        dom: Bool? = nil,
        confirm: Bool? = nil,
        force: Bool? = nil,
        snapshotId: String? = nil,
        since: String? = nil,
        expectedNavEpoch: Int? = nil,
        ttlSeconds: Int? = nil,
        requireCDP: Bool? = nil,
        stopOnNoop: Bool? = nil,
        maxSteps: Int? = nil,
        trailingDiff: Bool? = nil,
        virtualCursor: Bool? = nil,
        timeout: Double? = nil,
        outputPath: String? = nil,
        agentName: String? = nil,
        modelName: String? = nil,
        sessionId: String? = nil,
        clientPid: Int32? = nil,
        skipPostActionDiff: Bool? = nil,
        pipLayoutMode: PiPLayoutMode? = nil,
        pipWindowWidth: Double? = nil,
        hudEvent: HUDAnimationEvent? = nil,
        steps: [IPCRequest]? = nil
    ) {
        self.id = id
        self.command = command
        self.app = app
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.role = role
        self.target = target
        self.toTarget = toTarget
        self.x = x
        self.y = y
        self.toX = toX
        self.toY = toY
        self.dx = dx
        self.dy = dy
        self.width = width
        self.height = height
        self.text = text
        self.keys = keys
        self.button = button
        self.clickCount = clickCount
        self.ocr = ocr
        self.som = som
        self.axNative = axNative
        self.submit = submit
        self.clearFirst = clearFirst
        self.launch = launch
        self.focus = focus
        self.compact = compact
        self.windowOnly = windowOnly
        self.dedupImage = dedupImage
        self.dom = dom
        self.confirm = confirm
        self.force = force
        self.snapshotId = snapshotId
        self.since = since
        self.expectedNavEpoch = expectedNavEpoch
        self.ttlSeconds = ttlSeconds
        self.requireCDP = requireCDP
        self.stopOnNoop = stopOnNoop
        self.maxSteps = maxSteps
        self.trailingDiff = trailingDiff
        self.virtualCursor = virtualCursor
        self.timeout = timeout
        self.outputPath = outputPath
        self.agentName = agentName
        self.modelName = modelName
        self.sessionId = sessionId
        self.clientPid = clientPid
        self.skipPostActionDiff = skipPostActionDiff
        self.pipLayoutMode = pipLayoutMode
        self.pipWindowWidth = pipWindowWidth
        self.hudEvent = hudEvent
        self.steps = steps
    }
}

public struct IPCResponse: Codable, Sendable {
    public var id: String
    public var ok: Bool
    public var status: PermissionStatus?
    public var apps: [AppInfo]?
    public var snapshot: SnapshotResult?
    public var snapshotDiff: SnapshotDiffResult?
    public var outcome: ActionOutcome?
    public var batchOutcomes: [ActionOutcome]?
    public var batchReport: BatchExecutionReport?
    public var bill: UsageSessionBill?
    public var bills: [UsageSessionBill]?
    public var browserTabs: [BrowserTabInfo]?
    public var browserGrant: BrowserDebugGrantStatus?
    public var navEpoch: Int?
    public var insights: UIOptimizationReport?
    public var streaming: StreamingSessionStatus?
    public var config: OCUSecurityConfig?
    public var refusal: RefusalDetails?
    public var error: OCUError?

    public init(
        id: String,
        ok: Bool,
        status: PermissionStatus? = nil,
        apps: [AppInfo]? = nil,
        snapshot: SnapshotResult? = nil,
        snapshotDiff: SnapshotDiffResult? = nil,
        outcome: ActionOutcome? = nil,
        batchOutcomes: [ActionOutcome]? = nil,
        batchReport: BatchExecutionReport? = nil,
        bill: UsageSessionBill? = nil,
        bills: [UsageSessionBill]? = nil,
        browserTabs: [BrowserTabInfo]? = nil,
        browserGrant: BrowserDebugGrantStatus? = nil,
        navEpoch: Int? = nil,
        insights: UIOptimizationReport? = nil,
        streaming: StreamingSessionStatus? = nil,
        config: OCUSecurityConfig? = nil,
        refusal: RefusalDetails? = nil,
        error: OCUError? = nil
    ) {
        self.id = id
        self.ok = ok
        self.status = status
        self.apps = apps
        self.snapshot = snapshot
        self.snapshotDiff = snapshotDiff
        self.outcome = outcome
        self.batchOutcomes = batchOutcomes
        self.batchReport = batchReport
        self.bill = bill
        self.bills = bills
        self.browserTabs = browserTabs
        self.browserGrant = browserGrant
        self.navEpoch = navEpoch
        self.insights = insights
        self.streaming = streaming
        self.config = config
        self.refusal = refusal ?? error?.refusal
        self.error = error
    }
}
