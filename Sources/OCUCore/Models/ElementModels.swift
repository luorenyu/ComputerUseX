import Foundation

public enum ElementSource: String, Codable, Sendable {
    case ax = "ax"
    case ocr = "ocr"
    /// Element read from the browser DOM (CDP / AppleScript JS bridge).
    case dom = "dom"
}

public struct UIElementRef: Codable, Equatable, Sendable {
    public var ref: String
    public var source: ElementSource
    public var role: String
    public var label: String
    public var value: String?
    public var frame: ScreenRect
    public var centerPoint: ScreenPoint
    public var enabled: Bool
    public var focused: Bool
    public var appName: String
    public var pid: Int32
    public var windowID: UInt32?
    public var windowTitle: String?
    public var confidence: Double?
    /// Stable `data-cux-ref` id (e.g. `d3`) for `.dom` elements; used to click through the DOM instead of by pixel.
    public var domRef: String?

    public init(
        ref: String,
        source: ElementSource,
        role: String,
        label: String,
        value: String? = nil,
        frame: ScreenRect,
        enabled: Bool = true,
        focused: Bool = false,
        appName: String,
        pid: Int32,
        windowID: UInt32? = nil,
        windowTitle: String? = nil,
        confidence: Double? = nil,
        domRef: String? = nil
    ) {
        self.ref = ref
        self.source = source
        self.role = role
        self.label = label
        self.value = value
        self.frame = frame
        self.centerPoint = frame.center
        self.enabled = enabled
        self.focused = focused
        self.appName = appName
        self.pid = pid
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.confidence = confidence
        self.domRef = domRef
    }
}

public struct WindowInfo: Codable, Equatable, Sendable {
    public var windowId: Int
    public var title: String
    public var appName: String
    public var pid: Int32
    public var frame: ScreenRect
    public var isOnScreen: Bool
    public var layer: Int

    public init(
        windowId: Int,
        title: String,
        appName: String,
        pid: Int32,
        frame: ScreenRect,
        isOnScreen: Bool,
        layer: Int
    ) {
        self.windowId = windowId
        self.title = title
        self.appName = appName
        self.pid = pid
        self.frame = frame
        self.isOnScreen = isOnScreen
        self.layer = layer
    }
}

public struct AppInfo: Codable, Equatable, Sendable {
    public var name: String
    public var bundleId: String?
    public var pid: Int32
    public var isActive: Bool
    public var isHidden: Bool
    public var windows: [WindowInfo]

    public init(
        name: String,
        bundleId: String?,
        pid: Int32,
        isActive: Bool,
        isHidden: Bool,
        windows: [WindowInfo] = []
    ) {
        self.name = name
        self.bundleId = bundleId
        self.pid = pid
        self.isActive = isActive
        self.isHidden = isHidden
        self.windows = windows
    }
}

/// Identifies the app/window/page context a snapshot is bound to.
public struct SnapshotScope: Codable, Equatable, Sendable {
    public var appName: String
    public var pid: Int32
    public var windowID: UInt32?
    public var windowTitle: String?
    public var pageURL: String?

    public init(
        appName: String,
        pid: Int32,
        windowID: UInt32? = nil,
        windowTitle: String? = nil,
        pageURL: String? = nil
    ) {
        self.appName = appName
        self.pid = pid
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.pageURL = pageURL
    }
}

/// Parsed element reference supporting versioned (`s12:@e3`, `ab12cd34:@e3`), bare (`@e3`), and label queries.
public struct ParsedElementRef: Equatable, Sendable {
    public var snapshotId: String?
    public var ref: String
    public var isElementRef: Bool
    public var raw: String

    public init(snapshotId: String?, ref: String, isElementRef: Bool, raw: String) {
        self.snapshotId = snapshotId
        self.ref = ref
        self.isElementRef = isElementRef
        self.raw = raw
    }
}

public struct SnapshotElementChange: Codable, Equatable, Sendable {
    public var ref: String
    public var previousRef: String?
    public var source: String
    public var role: String
    public var label: String
    public var previousLabel: String?
    public var value: String?
    public var previousValue: String?
    public var centerX: Int
    public var centerY: Int
    public var changedFields: [String]

    enum CodingKeys: String, CodingKey {
        case ref
        case previousRef = "previous_ref"
        case source
        case role
        case label
        case previousLabel = "previous_label"
        case value
        case previousValue = "previous_value"
        case centerX = "center_x"
        case centerY = "center_y"
        case changedFields = "changed_fields"
    }

    public init(
        ref: String,
        previousRef: String? = nil,
        source: String,
        role: String,
        label: String,
        previousLabel: String? = nil,
        value: String? = nil,
        previousValue: String? = nil,
        centerX: Int,
        centerY: Int,
        changedFields: [String] = []
    ) {
        self.ref = ref
        self.previousRef = previousRef
        self.source = source
        self.role = role
        self.label = label
        self.previousLabel = previousLabel
        self.value = value
        self.previousValue = previousValue
        self.centerX = centerX
        self.centerY = centerY
        self.changedFields = changedFields
    }
}

/// Incremental difference between two snapshots (`since: "latest"` or `since: "<snapshot_id>"`).
public struct SnapshotDiffResult: Codable, Equatable, Sendable {
    public var baseSnapshotId: String
    public var currentSnapshotId: String
    public var appName: String
    public var windowID: UInt32?
    public var windowTitleBefore: String?
    public var windowTitleAfter: String?
    public var windowTitleChanged: Bool
    public var pageURLBefore: String?
    public var pageURLAfter: String?
    public var added: [SnapshotElementChange]
    public var removed: [SnapshotElementChange]
    public var changed: [SnapshotElementChange]
    public var unchangedCount: Int
    public var modalOrAlertDetected: Bool
    public var modalSummary: String?

    enum CodingKeys: String, CodingKey {
        case baseSnapshotId = "base_snapshot_id"
        case currentSnapshotId = "current_snapshot_id"
        case appName = "app_name"
        case windowID = "window_id"
        case windowTitleBefore = "window_title_before"
        case windowTitleAfter = "window_title_after"
        case windowTitleChanged = "window_title_changed"
        case pageURLBefore = "page_url_before"
        case pageURLAfter = "page_url_after"
        case added
        case removed
        case changed
        case unchangedCount = "unchanged_count"
        case modalOrAlertDetected = "modal_or_alert_detected"
        case modalSummary = "modal_summary"
    }

    public init(
        baseSnapshotId: String,
        currentSnapshotId: String,
        appName: String,
        windowID: UInt32? = nil,
        windowTitleBefore: String? = nil,
        windowTitleAfter: String? = nil,
        windowTitleChanged: Bool = false,
        pageURLBefore: String? = nil,
        pageURLAfter: String? = nil,
        added: [SnapshotElementChange] = [],
        removed: [SnapshotElementChange] = [],
        changed: [SnapshotElementChange] = [],
        unchangedCount: Int = 0,
        modalOrAlertDetected: Bool = false,
        modalSummary: String? = nil
    ) {
        self.baseSnapshotId = baseSnapshotId
        self.currentSnapshotId = currentSnapshotId
        self.appName = appName
        self.windowID = windowID
        self.windowTitleBefore = windowTitleBefore
        self.windowTitleAfter = windowTitleAfter
        self.windowTitleChanged = windowTitleChanged
        self.pageURLBefore = pageURLBefore
        self.pageURLAfter = pageURLAfter
        self.added = added
        self.removed = removed
        self.changed = changed
        self.unchangedCount = unchangedCount
        self.modalOrAlertDetected = modalOrAlertDetected
        self.modalSummary = modalSummary
    }

    public var hasChanges: Bool {
        !added.isEmpty || !removed.isEmpty || !changed.isEmpty || windowTitleChanged || pageURLBefore != pageURLAfter
    }

    public func formatCompact() -> String {
        var lines: [String] = []
        let widTag = windowID.map { "#\($0)" } ?? "-"
        lines.append("# diff:\(baseSnapshotId)->\(currentSnapshotId) | app:\(appName) | win:\(widTag) | +\(added.count) -\(removed.count) ~\(changed.count) =\(unchangedCount)")
        if windowTitleChanged {
            lines.append("# win_title: \"\(windowTitleBefore ?? "-")\" -> \"\(windowTitleAfter ?? "-")\"")
        }
        if let uBefore = pageURLBefore, let uAfter = pageURLAfter, uBefore != uAfter {
            lines.append("# url: \(uBefore) -> \(uAfter)")
        }
        if modalOrAlertDetected {
            lines.append("# modal_detected: \(modalSummary ?? "sheet/dialog/alert appeared")")
        }
        if !hasChanges {
            lines.append("# unchanged: no element or title deltas since \(baseSnapshotId)")
            return lines.joined(separator: "\n")
        }
        for el in added {
            let valPart = (el.value.flatMap { $0.isEmpty || $0 == el.label ? nil : "=\($0.prefix(120))" }) ?? ""
            lines.append("+ \(currentSnapshotId):\(el.ref)|\(el.source)|\(el.role)|\(el.centerX),\(el.centerY)|\(el.label)\(valPart)")
        }
        for el in removed {
            lines.append("- \(baseSnapshotId):\(el.ref)|\(el.source)|\(el.role)|\(el.centerX),\(el.centerY)|\(el.label)")
        }
        for el in changed {
            let fieldList = el.changedFields.joined(separator: ",")
            let valPart = (el.value.flatMap { $0.isEmpty ? nil : "=\($0.prefix(120))" }) ?? ""
            lines.append("~ \(currentSnapshotId):\(el.ref)|\(el.source)|\(el.role)|\(el.centerX),\(el.centerY)|\(el.label)\(valPart) [\(fieldList)]")
        }
        return lines.joined(separator: "\n")
    }
}

public struct SnapshotResult: Codable, Equatable, Sendable {
    public var snapshotId: String
    public var snapshotVersion: Int?
    public var timestamp: String
    public var activeApp: String
    public var activePid: Int32
    public var windowID: UInt32?
    public var windowTitle: String?
    public var screenBounds: ScreenRect
    public var scaleFactor: Double
    public var axCount: Int
    public var ocrCount: Int
    public var elements: [UIElementRef]
    public var screenshotPath: String?
    public var annotatedScreenshotPath: String?
    public var imageBase64: String?
    public var imageHash: String?
    public var imageDeduplicated: Bool?
    public var unchangedSinceSnapshotId: String?
    /// Number of `.dom` elements when the snapshot was built from the browser DOM (no screenshot / OCR).
    public var domCount: Int?
    public var pageURL: String?
    /// Browser navigation epoch associated with this snapshot (when captured from a browser tab).
    public var navEpoch: Int?
    /// Incremental diff attached when `since` is supplied.
    public var diff: SnapshotDiffResult?
    /// Advisory warning shown as `# warn:` (e.g. snapshot window differs from the browser's active tab).
    public var notice: String?

    public init(
        snapshotId: String = UUID().uuidString.prefix(8).lowercased(),
        snapshotVersion: Int? = nil,
        timestamp: String = ISO8601DateFormatter().string(from: Date()),
        activeApp: String,
        activePid: Int32,
        windowID: UInt32? = nil,
        windowTitle: String?,
        screenBounds: ScreenRect,
        scaleFactor: Double,
        axCount: Int,
        ocrCount: Int,
        elements: [UIElementRef],
        screenshotPath: String? = nil,
        annotatedScreenshotPath: String? = nil,
        imageBase64: String? = nil,
        imageHash: String? = nil,
        imageDeduplicated: Bool? = nil,
        unchangedSinceSnapshotId: String? = nil,
        domCount: Int? = nil,
        pageURL: String? = nil,
        navEpoch: Int? = nil,
        diff: SnapshotDiffResult? = nil,
        notice: String? = nil
    ) {
        self.snapshotId = snapshotId
        self.snapshotVersion = snapshotVersion
        self.timestamp = timestamp
        self.activeApp = activeApp
        self.activePid = activePid
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.screenBounds = screenBounds
        self.scaleFactor = scaleFactor
        self.axCount = axCount
        self.ocrCount = ocrCount
        self.elements = elements
        self.screenshotPath = screenshotPath
        self.annotatedScreenshotPath = annotatedScreenshotPath
        self.imageBase64 = imageBase64
        self.imageHash = imageHash
        self.imageDeduplicated = imageDeduplicated
        self.unchangedSinceSnapshotId = unchangedSinceSnapshotId
        self.domCount = domCount
        self.pageURL = pageURL
        self.navEpoch = navEpoch
        self.diff = diff
        self.notice = notice
    }

    public var scope: SnapshotScope {
        SnapshotScope(
            appName: activeApp,
            pid: activePid,
            windowID: windowID,
            windowTitle: windowTitle,
            pageURL: pageURL
        )
    }

    public func versionedRef(for element: UIElementRef) -> String {
        "\(snapshotId):\(element.ref)"
    }

    public func formatCompactDiff() -> String? {
        diff?.formatCompact()
    }

    /// Non-nil when the page looks like a step only the human can complete (re-authentication, passkey, captcha, login).
    /// Agents must stop and ask the user instead of trying to bypass it.
    public var humanActionHint: String? {
        let markers = [
            "confirm access", "sudo mode", "use passkey", "verify you are human", "i'm not a robot", "captcha",
            "two-factor authentication", "验证码", "人机验证", "安全验证", "扫码登录", "短信验证"
        ]
        var haystack = (windowTitle ?? "").lowercased()
        for el in elements.prefix(120) where el.role != "popupbutton" && el.role != "checkbox" && el.role != "radiobutton" && el.role != "tabgroup" { haystack += " " + el.label.lowercased() }
        guard let hit = markers.first(where: { haystack.contains($0) }) else { return nil }
        return "page requires human verification (matched \"\(hit)\"); stop and ask the user to complete it, do not attempt to bypass"
    }

    /// Formats the snapshot in a token-compact tabular form (`@eX|src|role|x,y|label`), saving ~60% LLM context tokens.
    public func formatCompact() -> String {
        var lines: [String] = []
        let b = screenBounds
        let boundsDesc = "[\(Int(b.x)),\(Int(b.y)) \(Int(b.width))x\(Int(b.height))]"
        let widTag = windowID != nil ? "#\(windowID!) " : ""
        lines.append("# snap:\(snapshotId) | app:\(activeApp)(\(activePid)) | win:\(widTag)\(windowTitle ?? "-") \(boundsDesc) | total:\(elements.count)(ax:\(axCount),ocr:\(ocrCount)\(domCount.map { ",dom:\($0)" } ?? ""))")
        if let pageURL { lines.append("# url:\(pageURL)") }
        if let navEpoch { lines.append("# nav_epoch:\(navEpoch)") }
        if let notice { lines.append("# warn: \(notice)") }
        if let hint = humanActionHint { lines.append("# needs_human: \(hint)") }
        if imageDeduplicated == true, let prevId = unchangedSinceSnapshotId {
            lines.append("# img_dedup: unchanged_since=\(prevId) (dHash=\(imageHash ?? "-"), base64 omitted to save tokens)")
        } else if let som = annotatedScreenshotPath {
            lines.append("# som:\(som)")
        } else if let raw = screenshotPath {
            lines.append("# img:\(raw)")
        }
        for el in elements {
            let cx = Int(el.centerPoint.x.rounded())
            let cy = Int(el.centerPoint.y.rounded())
            let valPart: String = {
                guard let v = el.value, !v.isEmpty, v != el.label else { return "" }
                let clipped = v.count <= 240 ? v : String(v.prefix(240)) + "..."
                return "=\(clipped)"
            }()
            lines.append("\(el.ref)|\(el.source.rawValue)|\(el.role)|\(cx),\(cy)|\(el.label)\(valPart)")
        }
        return lines.joined(separator: "\n")
    }
}
