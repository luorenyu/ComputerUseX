import Foundation

/// Lightweight thread-local execution context carrying the active session key,
/// operator identity, and request-local focus trace token across synchronous call frames
/// (including nested `cux_batch` -> step executions).
public enum ExecutionSessionContext {
    private static let sessionKeyDictKey = "org.computerusex.context.sessionKey"
    private static let agentNameDictKey = "org.computerusex.context.agentName"
    private static let modelNameDictKey = "org.computerusex.context.modelName"
    private static let focusTokenDictKey = "org.computerusex.context.focusToken"

    public static var currentSessionKey: String? {
        Thread.current.threadDictionary[sessionKeyDictKey] as? String
    }

    public static var currentAgentName: String? {
        Thread.current.threadDictionary[agentNameDictKey] as? String
    }

    public static var currentModelName: String? {
        Thread.current.threadDictionary[modelNameDictKey] as? String
    }

    public static var currentFocusToken: UUID? {
        Thread.current.threadDictionary[focusTokenDictKey] as? UUID
    }

    public static func withSession<T>(
        _ sessionKey: String?,
        agentName: String? = nil,
        modelName: String? = nil,
        _ body: () throws -> T
    ) rethrows -> T {
        let dict = Thread.current.threadDictionary
        let prevSession = dict[sessionKeyDictKey]
        let prevAgent = dict[agentNameDictKey]
        let prevModel = dict[modelNameDictKey]

        if let sk = sessionKey, !sk.isEmpty {
            dict[sessionKeyDictKey] = sk
        } else {
            dict.removeObject(forKey: sessionKeyDictKey)
        }
        if let agent = agentName, !agent.isEmpty {
            dict[agentNameDictKey] = agent
        }
        if let model = modelName {
            dict[modelNameDictKey] = model
        }

        defer {
            if let prevSession {
                dict[sessionKeyDictKey] = prevSession
            } else {
                dict.removeObject(forKey: sessionKeyDictKey)
            }
            if let prevAgent {
                dict[agentNameDictKey] = prevAgent
            } else {
                dict.removeObject(forKey: agentNameDictKey)
            }
            if let prevModel {
                dict[modelNameDictKey] = prevModel
            } else {
                dict.removeObject(forKey: modelNameDictKey)
            }
        }
        return try body()
    }

    public static func withFocusToken<T>(_ token: UUID, _ body: () throws -> T) rethrows -> T {
        let dict = Thread.current.threadDictionary
        let prevToken = dict[focusTokenDictKey]
        dict[focusTokenDictKey] = token
        defer {
            if let prevToken {
                dict[focusTokenDictKey] = prevToken
            } else {
                dict.removeObject(forKey: focusTokenDictKey)
            }
        }
        return try body()
    }
}
