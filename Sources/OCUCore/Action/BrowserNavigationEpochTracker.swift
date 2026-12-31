import Foundation

public struct NavEpochRecord: Codable, Equatable, Sendable {
    public var targetKey: String
    public var epoch: Int
    public var lastURL: String
    public var lastTitle: String?
    public var lastDocumentToken: String?
    public var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case targetKey = "target_key"
        case epoch
        case lastURL = "last_url"
        case lastTitle = "last_title"
        case lastDocumentToken = "last_document_token"
        case updatedAt = "updated_at"
    }
}

/// Tracks per-tab/target navigation epochs so browser mutations fail with `nav_epoch_mismatch`
/// if a page navigated or reloaded between read/snapshot and action execution.
public final class BrowserNavigationEpochTracker: @unchecked Sendable {
    public static let shared = BrowserNavigationEpochTracker()

    /// Tiny JS probe that initializes a per-document token on first read and returns current URL/title/token.
    public static let navEpochProbeScript = #"""
    (function(){if(!window.__cuxNavToken){window.__cuxNavToken=Date.now().toString(36)+'-'+Math.random().toString(36).slice(2,8);}return JSON.stringify({url:location.href,title:document.title,token:window.__cuxNavToken});})()
    """#

    private let lock = NSLock()
    private let customStorageURL: URL?
    private var records: [String: NavEpochRecord] = [:]

    public var storageURL: URL {
        if let custom = customStorageURL {
            let parent = custom.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            return custom
        }
        return AuditAndSecurityGuard.shared.baseDirectory.appendingPathComponent("browser_nav_epochs.json")
    }

    public init(storageURL: URL? = nil) {
        self.customStorageURL = storageURL
        loadLocked()
    }

    public func clearForTesting() {
        lock.lock()
        records.removeAll()
        lock.unlock()
        try? FileManager.default.removeItem(at: storageURL)
    }

    private func loadLocked() {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([String: NavEpochRecord].self, from: data) else {
            return
        }
        records = decoded
    }

    private func saveLocked() {
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }

    public func currentEpoch(for targetKey: String) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        return records[targetKey]?.epoch
    }

    /// Observes the live `(url, title, documentToken)` for `targetKey`.
    /// Starts at epoch 1 and increments whenever `url` or `documentToken` changes.
    @discardableResult
    public func observe(
        targetKey: String,
        url: String,
        title: String? = nil,
        documentToken: String? = nil
    ) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let nowStr = ISO8601DateFormatter().string(from: Date())
        guard var rec = records[targetKey] else {
            let fresh = NavEpochRecord(
                targetKey: targetKey,
                epoch: 1,
                lastURL: url,
                lastTitle: title,
                lastDocumentToken: documentToken,
                updatedAt: nowStr
            )
            records[targetKey] = fresh
            saveLocked()
            return 1
        }
        let urlChanged = !url.isEmpty && rec.lastURL != url
        let tokenChanged: Bool = {
            guard let newTok = documentToken, !newTok.isEmpty else { return false }
            guard let oldTok = rec.lastDocumentToken, !oldTok.isEmpty else { return false }
            return oldTok != newTok
        }()
        if urlChanged || tokenChanged {
            rec.epoch += 1
        }
        if !url.isEmpty { rec.lastURL = url }
        if let t = title { rec.lastTitle = t }
        if let tok = documentToken, !tok.isEmpty { rec.lastDocumentToken = tok }
        rec.updatedAt = nowStr
        records[targetKey] = rec
        saveLocked()
        return rec.epoch
    }

    @discardableResult
    public func bumpOnNavigate(targetKey: String, newURL: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let nowStr = ISO8601DateFormatter().string(from: Date())
        let nextEpoch = (records[targetKey]?.epoch ?? 0) + 1
        records[targetKey] = NavEpochRecord(
            targetKey: targetKey,
            epoch: nextEpoch,
            lastURL: newURL,
            lastTitle: nil,
            lastDocumentToken: nil,
            updatedAt: nowStr
        )
        saveLocked()
        return nextEpoch
    }

    /// Observes current state and throws `nav_epoch_mismatch` if the target epoch no longer matches `expectedEpoch`.
    @discardableResult
    public func verify(
        targetKey: String,
        expectedEpoch: Int,
        currentURL: String,
        currentTitle: String? = nil,
        currentDocumentToken: String? = nil,
        browserName: String? = nil
    ) throws -> Int {
        let actual = observe(
            targetKey: targetKey,
            url: currentURL,
            title: currentTitle,
            documentToken: currentDocumentToken
        )
        if actual != expectedEpoch {
            let refusal = RefusalDetails(
                refusalCode: .navEpochMismatch,
                reason: "Browser target '\(targetKey)' navigated since snapshot (expected nav_epoch=\(expectedEpoch), current nav_epoch=\(actual), url='\(currentURL)').",
                suggestion: "Re-read the tab with cux_browser(action='dom') or cux_snapshot to obtain the current nav_epoch and fresh element refs before retrying.",
                requiresFocus: false,
                targetApp: browserName,
                currentNavEpoch: actual,
                expectedNavEpoch: expectedEpoch
            )
            throw OCUError.refused(refusal, code: .navEpochMismatch)
        }
        return actual
    }
}
