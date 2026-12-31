import Foundation

public enum BrowserGrantState: String, Codable, Equatable, Sendable {
    case active = "active"
    case notGranted = "not_granted"
    case expired = "expired"
    case revoked = "revoked"
}

public struct BrowserDebugGrant: Codable, Equatable, Sendable {
    public var grantId: String
    public var grantedAt: String
    public var expiresAt: String
    public var ttlSeconds: Int
    public var browsers: [String]?
    public var grantedBy: String?
    public var revokedAt: String?

    enum CodingKeys: String, CodingKey {
        case grantId = "grant_id"
        case grantedAt = "granted_at"
        case expiresAt = "expires_at"
        case ttlSeconds = "ttl_seconds"
        case browsers
        case grantedBy = "granted_by"
        case revokedAt = "revoked_at"
    }

    public init(
        grantId: String = String(UUID().uuidString.prefix(8)).lowercased(),
        grantedAt: String,
        expiresAt: String,
        ttlSeconds: Int,
        browsers: [String]? = nil,
        grantedBy: String? = nil,
        revokedAt: String? = nil
    ) {
        self.grantId = grantId
        self.grantedAt = grantedAt
        self.expiresAt = expiresAt
        self.ttlSeconds = ttlSeconds
        self.browsers = browsers
        self.grantedBy = grantedBy
        self.revokedAt = revokedAt
    }
}

public struct BrowserDebugGrantStatus: Codable, Equatable, Sendable {
    public var state: BrowserGrantState
    public var authorized: Bool
    public var grantId: String?
    public var grantedAt: String?
    public var expiresAt: String?
    public var remainingSeconds: Int?
    public var browsers: [String]?
    public var grantedBy: String?
    public var revokedAt: String?
    public var message: String

    enum CodingKeys: String, CodingKey {
        case state
        case authorized
        case grantId = "grant_id"
        case grantedAt = "granted_at"
        case expiresAt = "expires_at"
        case remainingSeconds = "remaining_seconds"
        case browsers
        case grantedBy = "granted_by"
        case revokedAt = "revoked_at"
        case message
    }

    public init(
        state: BrowserGrantState,
        authorized: Bool,
        grantId: String? = nil,
        grantedAt: String? = nil,
        expiresAt: String? = nil,
        remainingSeconds: Int? = nil,
        browsers: [String]? = nil,
        grantedBy: String? = nil,
        revokedAt: String? = nil,
        message: String
    ) {
        self.state = state
        self.authorized = authorized
        self.grantId = grantId
        self.grantedAt = grantedAt
        self.expiresAt = expiresAt
        self.remainingSeconds = remainingSeconds
        self.browsers = browsers
        self.grantedBy = grantedBy
        self.revokedAt = revokedAt
        self.message = message
    }
}

/// Manages time-bounded (TTL) authorization grants for attaching to Chromium CDP remote debugging endpoints.
public final class BrowserDebugGrantManager: @unchecked Sendable {
    public static let shared = BrowserDebugGrantManager()
    public static let defaultTTLSeconds = 1800 // 30 minutes
    public static let maxTTLSeconds = 86400    // 24 hours

    private let lock = NSLock()
    private let customStorageURL: URL?

    public var storageURL: URL {
        if let custom = customStorageURL {
            let parent = custom.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            return custom
        }
        return AuditAndSecurityGuard.shared.baseDirectory.appendingPathComponent("browser_debug_grant.json")
    }

    public init(storageURL: URL? = nil) {
        self.customStorageURL = storageURL
    }

    /// Parses human-friendly TTL strings such as `"30m"`, `"1h"`, `"90s"`, or plain seconds `"1800"`.
    public static func parseTTLSeconds(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if let direct = Int(trimmed), direct > 0 {
            return min(maxTTLSeconds, direct)
        }
        let suffix = trimmed.last
        let numPart = String(trimmed.dropLast())
        guard let value = Int(numPart), value > 0 else { return nil }
        switch suffix {
        case "s": return min(maxTTLSeconds, value)
        case "m": return min(maxTTLSeconds, value * 60)
        case "h": return min(maxTTLSeconds, value * 3600)
        case "d": return min(maxTTLSeconds, value * 86400)
        default: return nil
        }
    }

    private func formatISO(_ date: Date) -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fmt.string(from: date)
    }

    private func parseISO(_ raw: String) -> Date? {
        let fmtFrac = ISO8601DateFormatter()
        fmtFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = fmtFrac.date(from: raw) { return d }
        return ISO8601DateFormatter().date(from: raw)
    }

    private func loadGrantLocked() -> BrowserDebugGrant? {
        guard let data = try? Data(contentsOf: storageURL),
              let grant = try? JSONDecoder().decode(BrowserDebugGrant.self, from: data) else {
            return nil
        }
        return grant
    }

    private func saveGrantLocked(_ grant: BrowserDebugGrant) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(grant) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }

    public func clearForTesting() {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: storageURL)
    }

    private static func browserMatches(_ target: String, allowedList: [String]) -> Bool {
        let normTarget = target.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normTarget.isEmpty else { return true }
        return allowedList.contains { entry in
            let normEntry = entry.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normEntry == normTarget { return true }
            if normEntry == "chrome" && normTarget.contains("chrome") { return true }
            if normEntry == "edge" && normTarget.contains("edge") { return true }
            if normEntry == "brave" && normTarget.contains("brave") { return true }
            if normEntry == "arc" && normTarget.contains("arc") { return true }
            return normTarget.contains(normEntry) || normEntry.contains(normTarget)
        }
    }

    @discardableResult
    public func grant(
        ttlSeconds: Int = BrowserDebugGrantManager.defaultTTLSeconds,
        browsers: [String]? = nil,
        grantedBy: String? = nil,
        now: Date = Date()
    ) -> BrowserDebugGrantStatus {
        let clampedTTL = max(1, min(Self.maxTTLSeconds, ttlSeconds))
        let normalizedBrowsers = browsers?
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let finalBrowsers = (normalizedBrowsers?.isEmpty == false) ? normalizedBrowsers : nil
        let expires = now.addingTimeInterval(TimeInterval(clampedTTL))
        let grantObj = BrowserDebugGrant(
            grantedAt: formatISO(now),
            expiresAt: formatISO(expires),
            ttlSeconds: clampedTTL,
            browsers: finalBrowsers,
            grantedBy: grantedBy ?? "explicit-grant",
            revokedAt: nil
        )
        lock.lock()
        saveGrantLocked(grantObj)
        lock.unlock()
        return evaluateStatus(grant: grantObj, forBrowser: nil, now: now)
    }

    @discardableResult
    public func revoke(now: Date = Date()) -> BrowserDebugGrantStatus {
        lock.lock()
        defer { lock.unlock() }
        guard var existing = loadGrantLocked() else {
            return BrowserDebugGrantStatus(
                state: .revoked,
                authorized: false,
                revokedAt: formatISO(now),
                message: "No active browser debug grant existed; debug access remains revoked."
            )
        }
        existing.revokedAt = formatISO(now)
        saveGrantLocked(existing)
        return BrowserDebugGrantStatus(
            state: .revoked,
            authorized: false,
            grantId: existing.grantId,
            grantedAt: existing.grantedAt,
            expiresAt: existing.expiresAt,
            remainingSeconds: 0,
            browsers: existing.browsers,
            grantedBy: existing.grantedBy,
            revokedAt: existing.revokedAt,
            message: "Browser debug grant '\(existing.grantId)' revoked immediately."
        )
    }

    public func status(forBrowser browser: String? = nil, now: Date = Date()) -> BrowserDebugGrantStatus {
        lock.lock()
        let grantObj = loadGrantLocked()
        lock.unlock()
        return evaluateStatus(grant: grantObj, forBrowser: browser, now: now)
    }

    private func evaluateStatus(grant: BrowserDebugGrant?, forBrowser browser: String?, now: Date) -> BrowserDebugGrantStatus {
        guard let g = grant else {
            return BrowserDebugGrantStatus(
                state: .notGranted,
                authorized: false,
                message: "No browser remote debugging grant active. Run 'cux browser grant --ttl 30m' (or MCP cux_browser action='grant')."
            )
        }
        if let revokedAt = g.revokedAt {
            return BrowserDebugGrantStatus(
                state: .revoked,
                authorized: false,
                grantId: g.grantId,
                grantedAt: g.grantedAt,
                expiresAt: g.expiresAt,
                remainingSeconds: 0,
                browsers: g.browsers,
                grantedBy: g.grantedBy,
                revokedAt: revokedAt,
                message: "Browser debug grant '\(g.grantId)' was revoked at \(revokedAt)."
            )
        }
        guard let expiryDate = parseISO(g.expiresAt) else {
            return BrowserDebugGrantStatus(
                state: .expired,
                authorized: false,
                grantId: g.grantId,
                grantedAt: g.grantedAt,
                expiresAt: g.expiresAt,
                remainingSeconds: 0,
                browsers: g.browsers,
                grantedBy: g.grantedBy,
                message: "Browser debug grant '\(g.grantId)' has an invalid expiration timestamp."
            )
        }
        let remaining = Int(expiryDate.timeIntervalSince(now).rounded(.down))
        if remaining <= 0 {
            return BrowserDebugGrantStatus(
                state: .expired,
                authorized: false,
                grantId: g.grantId,
                grantedAt: g.grantedAt,
                expiresAt: g.expiresAt,
                remainingSeconds: 0,
                browsers: g.browsers,
                grantedBy: g.grantedBy,
                message: "Browser debug grant '\(g.grantId)' expired at \(g.expiresAt)."
            )
        }
        if let reqBrowser = browser, !reqBrowser.isEmpty, let allowed = g.browsers, !allowed.isEmpty,
           !Self.browserMatches(reqBrowser, allowedList: allowed) {
            return BrowserDebugGrantStatus(
                state: .notGranted,
                authorized: false,
                grantId: g.grantId,
                grantedAt: g.grantedAt,
                expiresAt: g.expiresAt,
                remainingSeconds: remaining,
                browsers: g.browsers,
                grantedBy: g.grantedBy,
                message: "Active grant '\(g.grantId)' is scoped to [\(allowed.joined(separator: ", "))], not '\(reqBrowser)'."
            )
        }
        return BrowserDebugGrantStatus(
            state: .active,
            authorized: true,
            grantId: g.grantId,
            grantedAt: g.grantedAt,
            expiresAt: g.expiresAt,
            remainingSeconds: remaining,
            browsers: g.browsers,
            grantedBy: g.grantedBy,
            message: "Browser debug grant '\(g.grantId)' active (\(remaining)s remaining)."
        )
    }

    /// Throws structured `browser_auth_required` or `browser_grant_expired` if attaching to CDP is not currently authorized.
    public func requireAuthorized(forBrowser browser: String? = nil, now: Date = Date()) throws {
        let st = status(forBrowser: browser, now: now)
        if st.authorized { return }

        switch st.state {
        case .expired, .revoked:
            let refusal = RefusalDetails(
                refusalCode: .browserGrantExpired,
                reason: st.message,
                suggestion: "Re-authorize browser debugging with 'cux browser grant --ttl 30m' (MCP: cux_browser action='grant', ttl_seconds=1800).",
                requiresFocus: false,
                targetApp: browser
            )
            throw OCUError.refused(refusal, code: .browserGrantExpired)
        case .notGranted, .active:
            let refusal = RefusalDetails(
                refusalCode: .browserAuthRequired,
                reason: st.message,
                suggestion: "Grant temporary browser debugging access with 'cux browser grant --ttl 30m' (MCP: cux_browser action='grant', ttl_seconds=1800). Run 'cux browser revoke' anytime to revoke.",
                requiresFocus: false,
                targetApp: browser
            )
            throw OCUError.refused(refusal, code: .browserAuthRequired)
        }
    }
}
