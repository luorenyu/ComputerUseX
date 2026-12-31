import Foundation

public enum RealtimeSafetyDecision: Sendable, Equatable {
    case allow
    case block(reason: String)
    case requireConfirmation(reason: String)
}

/// Lightweight synchronous safety gate for streaming actions. It is designed
/// to run before dispatch and can revoke an already-running agent generation.
public final class RealtimeSafetyMonitor: @unchecked Sendable {
    public static let shared = RealtimeSafetyMonitor()
    private let lock = NSLock()
    private var checker: ((String, String?) -> RealtimeSafetyDecision)?

    private init() {}

    public func setChecker(_ checker: ((String, String?) -> RealtimeSafetyDecision)?) {
        lock.withLock { self.checker = checker }
    }

    public func evaluate(action: String, target: String? = nil) -> RealtimeSafetyDecision {
        lock.withLock { checker?(action, target) ?? .allow }
    }

    public func require(_ action: String, target: String? = nil) throws {
        switch evaluate(action: action, target: target) {
        case .allow: return
        case .block(let reason):
            throw OCUError(code: .actionFailed, message: reason, recoveryHint: "The real-time safety monitor blocked this action.")
        case .requireConfirmation(let reason):
            throw OCUError(code: .confirmationRequired, message: reason, recoveryHint: "Confirm the action explicitly before retrying.")
        }
    }

    public func interruptAgent(reason: String) {
        UserInputArbitrator.shared.interveneForSafety()
        KillSwitchMonitor.shared.logAction("🛡️ Real-time safety interruption: \(reason)")
    }
}
