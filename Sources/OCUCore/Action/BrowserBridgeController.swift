import Foundation
import AppKit
import CoreGraphics
import ApplicationServices

public struct BrowserTabInfo: Codable, Equatable, Sendable {
    public var browser: String
    public var windowIndex: Int
    public var tabIndex: Int
    public var title: String
    public var url: String
    public var isActive: Bool
    public var navEpoch: Int?

    enum CodingKeys: String, CodingKey {
        case browser
        case windowIndex
        case tabIndex
        case title
        case url
        case isActive
        case navEpoch = "nav_epoch"
    }

    public init(
        browser: String,
        windowIndex: Int,
        tabIndex: Int,
        title: String,
        url: String,
        isActive: Bool,
        navEpoch: Int? = nil
    ) {
        self.browser = browser
        self.windowIndex = windowIndex
        self.tabIndex = tabIndex
        self.title = title
        self.url = url
        self.isActive = isActive
        self.navEpoch = navEpoch
    }
}

/// Hybrid AX + Browser DOM / CDP / AppleScript JavaScript Bridge (`ocu browser`).
/// Enables zero-focus background tab enumeration, URL navigation, DOM element inspection,
/// CSS selector clicking, and JavaScript evaluation across Chromium browsers (Google Chrome, Arc,
/// Microsoft Edge, Brave Browser) and Safari without stealing user foreground focus.
public final class BrowserBridgeController: @unchecked Sendable {
    public static let shared = BrowserBridgeController()

    public static let supportedChromiumBrowsers: [String] = [
        "Google Chrome",
        "Arc",
        "Microsoft Edge",
        "Brave Browser",
        "Chromium"
    ]

    private let lock = NSLock()
    private var pinnedAppleScriptWindowIDByBrowser: [String: Int] = [:]
    private var pinnedCGWindowIDByBrowser: [String: UInt32] = [:]

    private init() {}

    private func pinnedWindowIDs(for browser: String) -> (asWinID: Int?, cgWinID: UInt32?) {
        lock.lock()
        defer { lock.unlock() }
        return (pinnedAppleScriptWindowIDByBrowser[browser], pinnedCGWindowIDByBrowser[browser])
    }

    private func setPinnedWindowIDs(for browser: String, asWinID: Int?, cgWinID: UInt32?) {
        lock.lock()
        if let asId = asWinID {
            pinnedAppleScriptWindowIDByBrowser[browser] = asId
        } else {
            pinnedAppleScriptWindowIDByBrowser.removeValue(forKey: browser)
        }
        if let cgId = cgWinID, cgId > 0 {
            pinnedCGWindowIDByBrowser[browser] = cgId
        } else {
            pinnedCGWindowIDByBrowser.removeValue(forKey: browser)
        }
        lock.unlock()
    }

    public func clearPinnedWindowIDs(for browser: String) {
        lock.lock()
        pinnedAppleScriptWindowIDByBrowser.removeValue(forKey: browser)
        pinnedCGWindowIDByBrowser.removeValue(forKey: browser)
        lock.unlock()
        if let app = runningApp(named: browser) {
            SyntheticFocusEnforcer.shared.unpinWindow(forPid: app.processIdentifier)
        }
    }

    public func isMediaOrVideoSite(url: String, title: String) -> Bool {
        let lowerURL = url.lowercased()
        let lowerTitle = title.lowercased()
        let domains = [
            "bilibili.com", "youtube.com", "youtu.be", "twitch.tv",
            "douyin.com", "netflix.com", "iqiyi.com", "v.qq.com",
            "youku.com", "acfun.cn", "nicovideo.jp", "spotify.com", "vimeo.com"
        ]
        if domains.contains(where: { lowerURL.contains($0) }) {
            return true
        }
        if lowerTitle.contains("bilibili") || lowerTitle.contains("哔哩哔哩") || lowerTitle.contains("youtube") {
            return true
        }
        return false
    }

    public func sameRegistrableDomain(_ urlA: String, _ urlB: String) -> Bool {
        func extractBaseDomain(_ raw: String) -> String? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
            guard var host = URL(string: withScheme)?.host?.lowercased(), !host.isEmpty else { return nil }
            for prefix in ["www.", "m.", "mobile."] {
                if host.hasPrefix(prefix) {
                    host = String(host.dropFirst(prefix.count))
                    break
                }
            }
            if host == "twitter.com" || host.hasSuffix(".twitter.com") {
                return "x.com"
            }
            let parts = host.split(separator: ".").map(String.init)
            guard parts.count >= 2 else { return host }
            let multiPartSuffixes: Set<String> = ["co.uk", "com.cn", "net.cn", "org.cn", "co.jp", "com.au", "com.tw", "com.hk"]
            if parts.count >= 3 {
                let tail2 = "\(parts[parts.count - 2]).\(parts[parts.count - 1])"
                if multiPartSuffixes.contains(tail2) {
                    return "\(parts[parts.count - 3]).\(tail2)"
                }
            }
            return "\(parts[parts.count - 2]).\(parts[parts.count - 1])"
        }
        guard let a = extractBaseDomain(urlA), let b = extractBaseDomain(urlB) else {
            return false
        }
        return a == b
    }

    private func runningApp(named appName: String) -> NSRunningApplication? {
        let lower = appName.lowercased()
        return NSWorkspace.shared.runningApplications.first {
            $0.localizedName?.lowercased() == lower || $0.localizedName?.lowercased().contains(lower) == true
        }
    }

    private func browserCGWindowIDs(pid: Int32) -> [UInt32] {
        guard pid > 0,
              let infoList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return infoList.compactMap { dict in
            guard let ownerPid = dict[kCGWindowOwnerPID as String] as? Int32,
                  ownerPid == pid,
                  let layer = dict[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let wid = dict[kCGWindowNumber as String] as? UInt32,
                  let bounds = dict[kCGWindowBounds as String] as? [String: CGFloat] else {
                return nil
            }
            let w = Double(bounds["Width"] ?? 0)
            let h = Double(bounds["Height"] ?? 0)
            guard w >= 80, h >= 80 else { return nil }
            return wid
        }
    }

    private func windowBounds(forWindowID wid: UInt32) -> ScreenRect? {
        guard wid > 0,
              let infoList = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(wid)) as? [[String: Any]],
              let first = infoList.first,
              let bounds = first[kCGWindowBounds as String] as? [String: CGFloat] else {
            return nil
        }
        let w = Double(bounds["Width"] ?? 0)
        let h = Double(bounds["Height"] ?? 0)
        guard w >= 40, h >= 40 else { return nil }
        return ScreenRect(x: Double(bounds["X"] ?? 0), y: Double(bounds["Y"] ?? 0), width: w, height: h)
    }

    private func isFrontWindowFullScreen(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.4)
        for attr in [kAXFocusedWindowAttribute as String, kAXMainWindowAttribute as String] {
            var winRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, attr as CFString, &winRef) == .success,
               let win = winRef, CFGetTypeID(win) == AXUIElementGetTypeID() {
                var fsRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win as! AXUIElement, "AXFullScreen" as CFString, &fsRef) == .success,
                   let fs = fsRef as? Bool {
                    return fs
                }
            }
        }
        return false
    }

    private func hasOpenSheet(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.35)
        for attr in [kAXFocusedWindowAttribute as String, kAXMainWindowAttribute as String] {
            var winRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, attr as CFString, &winRef) == .success,
               let win = winRef, CFGetTypeID(win) == AXUIElementGetTypeID() {
                var sheetsRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win as! AXUIElement, "AXSheets" as CFString, &sheetsRef) == .success,
                   let sheets = sheetsRef as? [AXUIElement], !sheets.isEmpty {
                    return true
                }
            }
        }
        return false
    }

    /// Returns true if the target application name or PID corresponds to a supported Chromium or Safari browser.
    public func isBrowserApp(_ appName: String? = nil, pid: Int32? = nil) -> Bool {
        let resolvedName: String = {
            if let name = appName, !name.isEmpty { return name }
            if let p = pid, p > 0, let running = NSRunningApplication(processIdentifier: p) {
                return running.localizedName ?? running.bundleIdentifier ?? ""
            }
            return ""
        }().lowercased()
        guard !resolvedName.isEmpty else { return false }
        let keywords = ["chrome", "safari", "arc", "edge", "brave", "chromium"]
        return keywords.contains { resolvedName.contains($0) }
    }

    /// Zero-focus DOM fallback click at a screen coordinate `(point.x, point.y)` or matching text label inside a browser window.
    public func clickAtScreenPointOrLabel(
        point: ScreenPoint,
        windowBounds: ScreenRect,
        label: String? = nil,
        browser: String? = nil
    ) -> String? {
        guard windowBounds.width > 80, windowBounds.height > 80 else { return nil }
        let relX = max(0.0, min(1.0, (point.x - windowBounds.x) / windowBounds.width))
        let distFromBottom = max(0.0, windowBounds.maxY - point.y)
        let safeLabel = (label ?? "")
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let js = """
        (function() {
            var vx = Math.round(window.innerWidth * \(String(format: "%.5f", relX)));
            var vy = Math.round(window.innerHeight - \(String(format: "%.1f", distFromBottom)));
            var el = (vx >= 0 && vy >= 0 && vx <= window.innerWidth && vy <= window.innerHeight) ? document.elementFromPoint(vx, vy) : null;
            var lbl = '\(safeLabel)';
            if (lbl.length > 0 && (!el || (el.innerText || el.value || '').indexOf(lbl) === -1)) {
                var cands = Array.from(document.querySelectorAll('button,a,input,[role="button"],[role="tab"],[role="menuitem"],span,div'));
                var best = null;
                var bestDist = 999999;
                for (var i = 0; i < cands.length; i++) {
                    var n = cands[i];
                    var txt = (n.innerText || n.value || n.getAttribute('aria-label') || '').trim();
                    if (txt === lbl || (txt.length <= lbl.length + 12 && txt.indexOf(lbl) !== -1)) {
                        var r = n.getBoundingClientRect();
                        if (r.width > 4 && r.height > 4) {
                            var d = Math.hypot((r.left + r.width/2) - vx, (r.top + r.height/2) - vy);
                            if (d < bestDist) { bestDist = d; best = n; }
                        }
                    }
                }
                if (best && bestDist < 260) { el = best; }
            }
            if (!el) return '';
            if (el.focus) el.focus();
            var opts = {bubbles: true, cancelable: true, view: window, clientX: vx, clientY: vy};
            el.dispatchEvent(new MouseEvent('mousedown', opts));
            el.dispatchEvent(new MouseEvent('mouseup', opts));
            el.click();
            return (el.tagName || 'EL') + ':' + ((el.innerText || el.value || '').trim().slice(0, 32));
        })()
        """
        if let outcome = try? evaluateJavaScript(js, browser: browser),
           let details = outcome.details,
           !details.isEmpty && details != "(undefined)" {
            return details
        }
        return nil
    }

    /// Zero-focus DOM text injection at a screen coordinate `(point.x, point.y)` or into `document.activeElement` in a browser.
    public func typeAtScreenPoint(
        text: String,
        point: ScreenPoint?,
        windowBounds: ScreenRect?,
        clearFirst: Bool,
        submit: Bool,
        browser: String? = nil
    ) -> Bool {
        let normalizedText = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let literal = Self.jsLiteral(normalizedText)
        var relX = -1.0
        var distFromBottom = -1.0
        if let pt = point, let wb = windowBounds, wb.width > 80, wb.height > 80 {
            relX = max(0.0, min(1.0, (pt.x - wb.x) / wb.width))
            distFromBottom = max(0.0, wb.maxY - pt.y)
        }
        let js = """
        (function() {
            var el = null;
            if (\(relX >= 0 ? "true" : "false")) {
                var vx = Math.round(window.innerWidth * \(String(format: "%.5f", max(0, relX))));
                var vy = Math.round(window.innerHeight - \(String(format: "%.1f", max(0, distFromBottom))));
                var hit = document.elementFromPoint(vx, vy);
                while (hit && hit !== document.body) {
                    var tag = (hit.tagName || '').toLowerCase();
                    if (tag === 'textarea' || tag === 'input' || hit.isContentEditable || hit.getAttribute('contenteditable') === 'true' || hit.getAttribute('role') === 'textbox') {
                        el = hit; break;
                    }
                    hit = hit.parentElement;
                }
            }
            if (!el) {
                var act = document.activeElement;
                if (act && act !== document.body) el = act;
            }
            if (!el) {
                el = document.querySelector('textarea:not([disabled]), input[type="text"]:not([disabled]), [contenteditable="true"], [role="textbox"]');
            }
            if (!el) return 'ERR_NO_INPUT';
            el.focus();
            var val = \(literal);
            var tag = (el.tagName || '').toLowerCase();
            if (tag === 'textarea' || tag === 'input') {
                var proto = tag === 'textarea' ? window.HTMLTextAreaElement.prototype : window.HTMLInputElement.prototype;
                var setter = Object.getOwnPropertyDescriptor(proto, 'value');
                var nextVal = \(clearFirst ? "val" : "(el.value || '') + val");
                if (setter && setter.set) { setter.set.call(el, nextVal); } else { el.value = nextVal; }
                el.dispatchEvent(new Event('input', {bubbles: true}));
                el.dispatchEvent(new Event('change', {bubbles: true}));
            } else {
                var range = document.createRange();
                range.selectNodeContents(el);
                if (!\(clearFirst ? "true" : "false")) { range.collapse(false); }
                var sel = window.getSelection();
                if (sel) { sel.removeAllRanges(); sel.addRange(range); }
                var ok = document.execCommand('insertText', false, val);
                if (!ok) {
                    el.dispatchEvent(new InputEvent('beforeinput', {inputType: 'insertText', data: val, bubbles: true, cancelable: true}));
                    document.execCommand('insertText', false, val);
                }
            }
            if (\(submit ? "true" : "false")) {
                el.dispatchEvent(new KeyboardEvent('keydown', {key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true}));
                if (el.form) el.form.requestSubmit ? el.form.requestSubmit() : el.form.submit();
            }
            var finalLen = (tag === 'textarea' || tag === 'input') ? (el.value || '').length : (el.innerText || el.textContent || '').trim().length;
            return finalLen > 0 ? 'OK_TYPED' : 'ERR_EMPTY_AFTER_TYPE';
        })()
        """
        if let outcome = try? evaluateJavaScript(js, browser: browser),
           let details = outcome.details,
           details.contains("OK_TYPED") {
            return true
        }
        return false
    }

    /// Zero-focus DOM scroll at a screen coordinate `(point.x, point.y)` inside a browser window (supports inner scrollable containers).
    @discardableResult
    public func scrollAtScreenPoint(
        dx: Double,
        dy: Double,
        point: ScreenPoint,
        windowBounds: ScreenRect,
        browser: String? = nil
    ) -> Bool {
        guard windowBounds.width > 80, windowBounds.height > 80 else { return false }
        let relX = max(0.0, min(1.0, (point.x - windowBounds.x) / windowBounds.width))
        let distFromBottom = max(0.0, windowBounds.maxY - point.y)
        // In macOS CGEvent scroll wheel convention used by `cux scroll`, negative `dy` (e.g. -240, -1000) scrolls DOWN
        // (increasing DOM `scrollTop`), whereas positive `dy` scrolls UP (decreasing DOM `scrollTop`).
        let domDeltaY = Int((-dy).rounded())
        let domDeltaX = Int((-dx).rounded())
        let js = """
        (function() {
            var vx = Math.round(window.innerWidth * \(String(format: "%.5f", relX)));
            var vy = Math.round(window.innerHeight - \(String(format: "%.1f", distFromBottom)));
            var el = document.elementFromPoint(vx, vy);
            var target = null;
            while (el && el !== document.body && el !== document.documentElement) {
                var st = window.getComputedStyle(el);
                var oy = st ? st.overflowY : '';
                if ((oy === 'auto' || oy === 'scroll' || oy === 'overlay') && el.scrollHeight > el.clientHeight + 4) {
                    target = el; break;
                }
                el = el.parentElement;
            }
            var deltaY = \(domDeltaY);
            var deltaX = \(domDeltaX);
            if (target) {
                var beforeTop = target.scrollTop;
                target.scrollBy({left: deltaX, top: deltaY, behavior: 'instant'});
                if (target.scrollTop !== beforeTop) return 'SCROLLED_EL';
            }
            var beforeWinY = window.scrollY;
            window.scrollBy({left: deltaX, top: deltaY, behavior: 'instant'});
            if (window.scrollY !== beforeWinY) return 'SCROLLED_WIN';
            var all = document.querySelectorAll('div, main, section, article, ul');
            var best = null;
            var bestArea = 0;
            for (var i = 0; i < all.length; i++) {
                var c = all[i];
                if (c.scrollHeight > c.clientHeight + 16 && c.clientWidth > 180 && c.clientHeight > 120) {
                    var cst = window.getComputedStyle(c);
                    var coy = cst ? cst.overflowY : '';
                    if (coy === 'auto' || coy === 'scroll' || coy === 'overlay') {
                        var area = c.clientWidth * c.clientHeight;
                        if (area > bestArea) { bestArea = area; best = c; }
                    }
                }
            }
            if (best) {
                best.scrollBy({left: deltaX, top: deltaY, behavior: 'instant'});
                return 'SCROLLED_SPA_CONTAINER';
            }
            return 'SCROLLED_WIN';
        })()
        """
        if let outcome = try? evaluateJavaScript(js, browser: browser),
           let details = outcome.details,
           details.contains("SCROLLED_") {
            return true
        }
        return false
    }

    /// Resolves the target running browser application name (defaults to Google Chrome or Safari if running).
    public func resolveBrowserAppName(preferred: String? = nil) -> String {
        if let pref = preferred, !pref.isEmpty {
            let lower = pref.lowercased()
            if lower == "chrome" { return "Google Chrome" }
            if lower == "edge" { return "Microsoft Edge" }
            if lower == "brave" { return "Brave Browser" }
            if lower == "arc" { return "Arc" }
            if lower == "safari" { return "Safari" }
            return pref
        }

        let runningNames = Set(NSWorkspace.shared.runningApplications.compactMap { $0.localizedName })
        for candidate in Self.supportedChromiumBrowsers + ["Safari"] {
            if runningNames.contains(candidate) {
                return candidate
            }
        }
        return "Google Chrome"
    }

    /// Lists open tabs across windows in the target browser without bringing the browser to the foreground.
    /// Enforces TTL debug grant when a Chromium CDP endpoint is reachable (or `requireCDP == true`).
    public func listTabs(browser: String? = nil, requireCDP: Bool = false) throws -> [BrowserTabInfo] {
        let appName = resolveBrowserAppName(preferred: browser)
        let isSafari = appName.lowercased().contains("safari")

        if !isSafari {
            let hasCDP = CDPBridge.shared.hasReachableEndpoint(browser: appName)
            if hasCDP || requireCDP {
                try CDPBridge.shared.grantManager.requireAuthorized(forBrowser: appName)
                let targets = CDPBridge.shared.pageTargets(browser: appName)
                if !targets.isEmpty {
                    return targets.enumerated().map { idx, t in
                        let key = "\(appName):cdp:\(t.id)"
                        let epoch = BrowserNavigationEpochTracker.shared.observe(targetKey: key, url: t.url, title: t.title)
                        return BrowserTabInfo(browser: appName, windowIndex: 1, tabIndex: idx + 1, title: t.title, url: t.url, isActive: idx == 0, navEpoch: epoch)
                    }
                }
                if requireCDP {
                    throw CDPBridge.unavailableError()
                }
            }
        }

        let scriptSource: String
        if isSafari {
            scriptSource = """
            set output to ""
            tell application "Safari"
                set winIdx to 1
                repeat with w in windows
                    set tabIdx to 1
                    set curTab to current tab of w
                    repeat with t in tabs of w
                        set isAct to (t is curTab)
                        set output to output & winIdx & "\t" & tabIdx & "\t" & isAct & "\t" & (name of t) & "\t" & (URL of t) & "\n"
                        set tabIdx to tabIdx + 1
                    end repeat
                    set winIdx to winIdx + 1
                end repeat
            end tell
            return output
            """
        } else {
            scriptSource = """
            set output to ""
            tell application "\(appName)"
                set winIdx to 1
                repeat with w in windows
                    set tabIdx to 1
                    set activeIdx to active tab index of w
                    repeat with t in tabs of w
                        set isAct to (tabIdx is equal to activeIdx)
                        set output to output & winIdx & "\t" & tabIdx & "\t" & isAct & "\t" & (title of t) & "\t" & (URL of t) & "\n"
                        set tabIdx to tabIdx + 1
                    end repeat
                    set winIdx to winIdx + 1
                end repeat
            end tell
            return output
            """
        }

        let raw = try runAppleScript(scriptSource)
        var tabs: [BrowserTabInfo] = []
        for line in raw.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 5 else { continue }
            let wIdx = Int(parts[0]) ?? 1
            let tIdx = Int(parts[1]) ?? 1
            let active = parts[2].lowercased() == "true"
            let title = parts[3]
            let url = parts[4]
            let epoch = BrowserNavigationEpochTracker.shared.observe(
                targetKey: "\(appName):w\(wIdx):t\(tIdx)",
                url: url,
                title: title
            )
            tabs.append(BrowserTabInfo(
                browser: appName,
                windowIndex: wIdx,
                tabIndex: tIdx,
                title: title,
                url: url,
                isActive: active,
                navEpoch: epoch
            ))
        }
        return tabs
    }

    private struct ChromiumWindowMeta {
        let id: Int
        let index: Int
        let activeURL: String
        let activeTitle: String
    }

    private func inspectChromiumWindows(appName: String) -> [ChromiumWindowMeta] {
        let script = """
        set out to ""
        tell application "\(appName)"
            repeat with w in windows
                try
                    set out to out & (id of w as string) & (ASCII character 9) & (index of w as string) & (ASCII character 9) & (URL of active tab of w) & (ASCII character 9) & (title of active tab of w) & "\\n"
                end try
            end repeat
        end tell
        return out
        """
        guard let raw = try? runAppleScript(script) else { return [] }
        var items: [ChromiumWindowMeta] = []
        for line in raw.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 4,
                  let wid = Int(parts[0].trimmingCharacters(in: .whitespaces)),
                  let widx = Int(parts[1].trimmingCharacters(in: .whitespaces)) else {
                continue
            }
            items.append(ChromiumWindowMeta(
                id: wid,
                index: widx,
                activeURL: parts[2],
                activeTitle: parts[3]
            ))
        }
        return items.sorted { $0.index < $1.index }
    }

    private func matchCGWindowID(pid: Int32, preferredTitle: String, excludedIDs: Set<UInt32> = []) -> UInt32? {
        guard pid > 0,
              let infoList = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let lowerTitle = preferredTitle.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        var candidates: [(wid: UInt32, title: String)] = []
        for dict in infoList {
            guard let ownerPid = dict[kCGWindowOwnerPID as String] as? Int32,
                  ownerPid == pid,
                  let layer = dict[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let wid = dict[kCGWindowNumber as String] as? UInt32,
                  !excludedIDs.contains(wid),
                  let bounds = dict[kCGWindowBounds as String] as? [String: CGFloat] else {
                continue
            }
            let w = Double(bounds["Width"] ?? 0)
            let h = Double(bounds["Height"] ?? 0)
            guard w >= 80, h >= 80 else { continue }
            let t = (dict[kCGWindowName as String] as? String) ?? ""
            candidates.append((wid, t))
        }
        if !lowerTitle.isEmpty {
            let prefix = String(lowerTitle.prefix(24))
            if let exact = candidates.first(where: { $0.title.lowercased().contains(prefix) }) {
                return exact.wid
            }
        }
        return candidates.first?.wid
    }

    /// Navigates the active tab (or opens a new tab) to a URL in the background without stealing focus.
    /// Automatically isolates into a tucked background browser window when the user is watching media in `front window`
    /// or actively using the browser on a different site so the user's current view is never interrupted.
    private func enforceCDPGrantIfNeeded(appName: String, requireCDP: Bool) throws -> Bool {
        let isSafari = appName.lowercased().contains("safari")
        if isSafari {
            if requireCDP { throw CDPBridge.unavailableError() }
            return false
        }
        let reachable = CDPBridge.shared.hasReachableEndpoint(browser: appName)
        if reachable || requireCDP {
            try CDPBridge.shared.grantManager.requireAuthorized(forBrowser: appName)
            return reachable
        }
        return false
    }

    private func navEpochTargetKey(appName: String, tabFilter: String?) -> String {
        if let f = tabFilter, !f.isEmpty {
            return "\(appName):filter:\(f.lowercased())"
        }
        return "\(appName):active"
    }

    private func probeLiveNavState(appName: String, tabFilter: String?, useCDP: Bool) -> (url: String, title: String?, token: String?)? {
        let probeJS = BrowserNavigationEpochTracker.navEpochProbeScript
        let raw: String?
        if useCDP {
            raw = try? CDPBridge.shared.evaluate(probeJS, tabFilter: tabFilter, browser: appName)
        } else {
            raw = try? evaluateJavaScriptRawAppleScript(probeJS, appName: appName, tabFilter: tabFilter)
        }
        guard let str = raw,
              let data = str.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let url = obj["url"] as? String else {
            return nil
        }
        return (url, obj["title"] as? String, obj["token"] as? String)
    }

    private func verifyNavEpochIfNeeded(
        expectedNavEpoch: Int?,
        appName: String,
        tabFilter: String?,
        useCDP: Bool
    ) throws -> Int? {
        let key = navEpochTargetKey(appName: appName, tabFilter: tabFilter)
        guard let expected = expectedNavEpoch else {
            return BrowserNavigationEpochTracker.shared.currentEpoch(for: key)
        }
        if let live = probeLiveNavState(appName: appName, tabFilter: tabFilter, useCDP: useCDP) {
            return try BrowserNavigationEpochTracker.shared.verify(
                targetKey: key,
                expectedEpoch: expected,
                currentURL: live.url,
                currentTitle: live.title,
                currentDocumentToken: live.token,
                browserName: appName
            )
        }
        if let known = BrowserNavigationEpochTracker.shared.currentEpoch(for: key), known != expected {
            let refusal = RefusalDetails(
                refusalCode: .navEpochMismatch,
                reason: "Browser target '\(key)' nav_epoch mismatch (expected \(expected), current \(known)).",
                suggestion: "Re-read the tab with cux_browser(action='dom') or cux_snapshot before retrying.",
                requiresFocus: false,
                targetApp: appName,
                currentNavEpoch: known,
                expectedNavEpoch: expected
            )
            throw OCUError.refused(refusal, code: .navEpochMismatch)
        }
        return expected
    }

    public func navigateURL(
        _ urlString: String,
        browser: String? = nil,
        newTab: Bool = false,
        expectedNavEpoch: Int? = nil,
        requireCDP: Bool = false
    ) throws -> ActionOutcome {
        let start = Date()
        let appName = resolveBrowserAppName(preferred: browser)
        let escapedURL = urlString.replacingOccurrences(of: "\"", with: "\\\"")
        let isSafari = appName.lowercased().contains("safari")
        let useCDP = try enforceCDPGrantIfNeeded(appName: appName, requireCDP: requireCDP)
        _ = try verifyNavEpochIfNeeded(expectedNavEpoch: expectedNavEpoch, appName: appName, tabFilter: nil, useCDP: useCDP)
        let navKey = navEpochTargetKey(appName: appName, tabFilter: nil)

        if !isSafari, useCDP,
           (try? CDPBridge.shared.navigate(urlString, newTab: newTab, browser: appName)) != nil {
            let epoch = BrowserNavigationEpochTracker.shared.bumpOnNavigate(targetKey: navKey, newURL: urlString)
            return ActionOutcome(
                action: "browser_navigate",
                targetDescription: "\(appName) -> \(urlString)",
                details: "background navigation via CDP (\(newTab ? "new tab" : "active tab")), nav_epoch=\(epoch)",
                elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
                navEpoch: epoch
            )
        }
        if requireCDP {
            throw CDPBridge.unavailableError()
        }

        if isSafari {
            let script: String
            if newTab {
                script = """
                tell application "Safari"
                    if (count of windows) is 0 then make new document with properties {URL:"\(escapedURL)"}
                    tell front window
                        set current tab to (make new tab with properties {URL:"\(escapedURL)"})
                    end tell
                end tell
                """
            } else {
                script = """
                tell application "Safari"
                    if (count of windows) is 0 then
                        make new document with properties {URL:"\(escapedURL)"}
                    else
                        set URL of current tab of front window to "\(escapedURL)"
                    end if
                end tell
                """
            }
            _ = try runAppleScript(script)
            var landed = ""
            if let tab = activeTabInfo(browser: appName) {
                landed = " → Win \(tab.windowIndex) Tab \(tab.tabIndex): \(tab.title.prefix(60)) — \(tab.url.prefix(100))"
            }
            return ActionOutcome(
                action: "browser_navigate",
                targetDescription: "\(appName) -> \(urlString)",
                details: "background navigation (\(newTab ? "new tab" : "same tab"))\(landed)",
                elapsedMs: Int(Date().timeIntervalSince(start) * 1000)
            )
        }

        let windows = inspectChromiumWindows(appName: appName)
        let chromePid = runningApp(named: appName)?.processIdentifier ?? 0

        // 1. Reuse already pinned isolated background window if still open
        if let pinnedASID = pinnedWindowIDs(for: appName).asWinID {
            if let pinnedWin = windows.first(where: { $0.id == pinnedASID }) {
                let isBlank = pinnedWin.activeURL.isEmpty || pinnedWin.activeURL.hasPrefix("chrome://newtab") || pinnedWin.activeURL.hasPrefix("about:blank")
                let navInPinnedScript: String
                if !newTab || isBlank || sameRegistrableDomain(pinnedWin.activeURL, urlString) {
                    navInPinnedScript = """
                    tell application "\(appName)"
                        set URL of active tab of window id \(pinnedASID) to "\(escapedURL)"
                    end tell
                    """
                } else {
                    navInPinnedScript = """
                    tell application "\(appName)"
                        tell window id \(pinnedASID)
                            make new tab with properties {URL:"\(escapedURL)"}
                        end tell
                    end tell
                    """
                }
                _ = try runAppleScript(navInPinnedScript)
                let cgWid = pinnedWindowIDs(for: appName).cgWinID ?? matchCGWindowID(pid: chromePid, preferredTitle: pinnedWin.activeTitle)
                if let wid = cgWid, wid > 0, chromePid > 0 {
                    setPinnedWindowIDs(for: appName, asWinID: pinnedASID, cgWinID: wid)
                    SyntheticFocusEnforcer.shared.pinWindow(pid: chromePid, windowID: wid)
                    if let bounds = windowBounds(forWindowID: wid) {
                        MouseController.shared.saveTargetContext(pid: chromePid, windowID: wid, bounds: bounds, appName: appName)
                        KillSwitchMonitor.shared.emitHUDEvent(.pipTargetWindow(pid: chromePid, windowID: wid, appName: appName, windowTitle: nil, windowBounds: bounds))
                    }
                }
                var landed = ""
                if let tab = activeTabInfo(browser: appName) {
                    landed = " → Win \(tab.windowIndex) Tab \(tab.tabIndex): \(tab.title.prefix(60)) — \(tab.url.prefix(100))"
                }
                return ActionOutcome(
                    action: "browser_navigate",
                    targetDescription: "\(appName) -> \(urlString)",
                    details: "background navigation in pinned window\(landed)",
                    elapsedMs: Int(Date().timeIntervalSince(start) * 1000)
                )
            } else {
                clearPinnedWindowIDs(for: appName)
            }
        }

        // 2. Decide whether to isolate into a background window to avoid interrupting foreground video/browsing
        if let front = windows.first {
            let isBrowserFrontmost = (NSWorkspace.shared.frontmostApplication?.localizedName == appName)
            let frontIsPlayingMedia = isMediaOrVideoSite(url: front.activeURL, title: front.activeTitle)
            let isDifferentSite = !front.activeURL.isEmpty &&
                !front.activeURL.hasPrefix("chrome://newtab") &&
                !front.activeURL.hasPrefix("about:blank") &&
                !sameRegistrableDomain(front.activeURL, urlString)
            let frontFullScreen = chromePid > 0 ? isFrontWindowFullScreen(pid: chromePid) : false

            if isDifferentSite && (frontIsPlayingMedia || (isBrowserFrontmost && !frontFullScreen)) {
                let nonFrontWindows = Array(windows.dropFirst())
                if let reusableBG = nonFrontWindows.first(where: {
                    $0.activeURL.isEmpty ||
                    $0.activeURL.hasPrefix("chrome://newtab") ||
                    $0.activeURL.hasPrefix("about:blank") ||
                    sameRegistrableDomain($0.activeURL, urlString)
                }) ?? nonFrontWindows.first {
                    let isBlankBG = reusableBG.activeURL.isEmpty || reusableBG.activeURL.hasPrefix("chrome://newtab") || reusableBG.activeURL.hasPrefix("about:blank")
                    let reuseScript: String
                    if !newTab || isBlankBG || sameRegistrableDomain(reusableBG.activeURL, urlString) {
                        reuseScript = """
                        tell application "\(appName)"
                            set URL of active tab of window id \(reusableBG.id) to "\(escapedURL)"
                            set index of window id \(front.id) to 1
                        end tell
                        """
                    } else {
                        reuseScript = """
                        tell application "\(appName)"
                            tell window id \(reusableBG.id)
                                make new tab with properties {URL:"\(escapedURL)"}
                            end tell
                            set index of window id \(front.id) to 1
                        end tell
                        """
                    }
                    let userFrontApp = NSWorkspace.shared.frontmostApplication
                    _ = try runAppleScript(reuseScript)
                    if let uApp = userFrontApp, uApp.processIdentifier != chromePid,
                       NSWorkspace.shared.frontmostApplication?.processIdentifier == chromePid {
                        uApp.activate()
                    }
                    let frontCGWid = matchCGWindowID(pid: chromePid, preferredTitle: front.activeTitle)
                    let bgCGWid = matchCGWindowID(
                        pid: chromePid,
                        preferredTitle: reusableBG.activeTitle,
                        excludedIDs: frontCGWid.map { [$0] } ?? []
                    )
                    if let wid = bgCGWid, wid > 0, chromePid > 0 {
                        setPinnedWindowIDs(for: appName, asWinID: reusableBG.id, cgWinID: wid)
                        SyntheticFocusEnforcer.shared.pinWindow(pid: chromePid, windowID: wid)
                        let bounds = windowBounds(forWindowID: wid) ?? ScreenRect(x: 0, y: 0, width: 1000, height: 700)
                        MouseController.shared.saveTargetContext(pid: chromePid, windowID: wid, bounds: bounds, appName: appName)
                        KillSwitchMonitor.shared.emitHUDEvent(.pipTargetWindow(pid: chromePid, windowID: wid, appName: appName, windowTitle: nil, windowBounds: bounds))
                    } else {
                        setPinnedWindowIDs(for: appName, asWinID: reusableBG.id, cgWinID: nil)
                    }
                    return ActionOutcome(
                        action: "browser_navigate",
                        targetDescription: "\(appName) -> \(urlString)",
                        details: "isolated background window navigation (reused Win id=\(reusableBG.id), windowID=\(bgCGWid ?? 0), preserving user active tab)",
                        elapsedMs: Int(Date().timeIntervalSince(start) * 1000)
                    )
                } else if !frontFullScreen {
                    let beforeCGWids = Set(browserCGWindowIDs(pid: chromePid))
                    let userFrontApp = NSWorkspace.shared.frontmostApplication
                    var topUserChromeAXWin: AXUIElement? = nil
                    if chromePid > 0 && userFrontApp?.processIdentifier == chromePid {
                        let axApp = AXUIElementCreateApplication(chromePid)
                        AXUIElementSetMessagingTimeout(axApp, 0.4)
                        var winRef: CFTypeRef?
                        if AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &winRef) == .success,
                           let w = winRef, CFGetTypeID(w) == AXUIElementGetTypeID() {
                            topUserChromeAXWin = (w as! AXUIElement)
                        }
                    }

                    let isolateScript = """
                    tell application "\(appName)"
                        set userWin to front window
                        set userBounds to bounds of userWin
                        set bgWin to make new window
                        set URL of active tab of bgWin to "\(escapedURL)"
                        try
                            set bounds of bgWin to {(item 1 of userBounds) + 20, (item 2 of userBounds) + 20, (item 3 of userBounds) - 20, (item 4 of userBounds) - 20}
                        end try
                        set index of userWin to 1
                        return (id of bgWin as string)
                    end tell
                    """
                    let bgASIDRaw = try runAppleScript(isolateScript)
                    let bgASWinID = Int(bgASIDRaw.trimmingCharacters(in: .whitespacesAndNewlines))

                    if userFrontApp?.processIdentifier == chromePid, let userAXWin = topUserChromeAXWin {
                        _ = AXUIElementPerformAction(userAXWin, kAXRaiseAction as CFString)
                    } else if let uApp = userFrontApp,
                              NSWorkspace.shared.frontmostApplication?.processIdentifier == chromePid {
                        uApp.activate()
                    }

                    Thread.sleep(forTimeInterval: 0.12)
                    let afterCGWids = browserCGWindowIDs(pid: chromePid)
                    let bgCGWinID = afterCGWids.first(where: { !beforeCGWids.contains($0) })

                    setPinnedWindowIDs(for: appName, asWinID: bgASWinID, cgWinID: bgCGWinID)
                    if let wid = bgCGWinID, wid > 0, chromePid > 0 {
                        SyntheticFocusEnforcer.shared.pinWindow(pid: chromePid, windowID: wid)
                        let bounds = windowBounds(forWindowID: wid) ?? ScreenRect(x: 0, y: 0, width: 1000, height: 700)
                        MouseController.shared.saveTargetContext(pid: chromePid, windowID: wid, bounds: bounds, appName: appName)
                        KillSwitchMonitor.shared.emitHUDEvent(.pipTargetWindow(pid: chromePid, windowID: wid, appName: appName, windowTitle: nil, windowBounds: bounds))
                    }

                    return ActionOutcome(
                        action: "browser_navigate",
                        targetDescription: "\(appName) -> \(urlString)",
                        details: "isolated background window navigation (windowID=\(bgCGWinID ?? 0), preserving user active tab)",
                        elapsedMs: Int(Date().timeIntervalSince(start) * 1000)
                    )
                }
            }
        }

        // 3. Direct navigation when isolation is not needed
        let script: String
        if newTab {
            script = """
            tell application "\(appName)"
                if (count of windows) is 0 then
                    make new window
                end if
                tell front window
                    make new tab with properties {URL:"\(escapedURL)"}
                end tell
            end tell
            """
        } else {
            script = """
            tell application "\(appName)"
                if (count of windows) is 0 then
                    make new window
                end if
                set URL of active tab of front window to "\(escapedURL)"
            end tell
            """
        }

        _ = try runAppleScript(script)
        var landed = ""
        if let tab = activeTabInfo(browser: appName) {
            landed = " → Win \(tab.windowIndex) Tab \(tab.tabIndex): \(tab.title.prefix(60)) — \(tab.url.prefix(100))"
        }
        let epoch = BrowserNavigationEpochTracker.shared.bumpOnNavigate(targetKey: navKey, newURL: urlString)
        return ActionOutcome(
            action: "browser_navigate",
            targetDescription: "\(appName) -> \(urlString)",
            details: "background navigation (\(newTab ? "new tab" : "same tab"))\(landed), nav_epoch=\(epoch)",
            elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
            navEpoch: epoch
        )
    }

    private func evaluateJavaScriptRawAppleScript(_ jsCode: String, appName: String, tabFilter: String?) throws -> String {
        let escapedJS = jsCode
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")
        let isSafari = appName.lowercased().contains("safari")
        let script: String
        if isSafari {
            script = """
            tell application "Safari"
                return do JavaScript "\(escapedJS)" in current tab of front window
            end tell
            """
        } else if let filter = tabFilter, !filter.isEmpty {
            let escapedFilter = filter.replacingOccurrences(of: "\"", with: "\\\"")
            script = """
            tell application "\(appName)"
                repeat with w in windows
                    repeat with t in tabs of w
                        if (title of t contains "\(escapedFilter)") or (URL of t contains "\(escapedFilter)") then
                            return execute t javascript "\(escapedJS)"
                        end if
                    end repeat
                end repeat
                return execute active tab of front window javascript "\(escapedJS)"
            end tell
            """
        } else {
            script = """
            tell application "\(appName)"
                return execute active tab of front window javascript "\(escapedJS)"
            end tell
            """
        }
        return try runAppleScript(script)
    }

    /// Evaluates JavaScript in the target browser's active tab (or pinned background window / tab matching filter) in the background.
    public func evaluateJavaScript(
        _ jsCode: String,
        browser: String? = nil,
        tabFilter: String? = nil,
        expectedNavEpoch: Int? = nil,
        requireCDP: Bool = false
    ) throws -> ActionOutcome {
        let start = Date()
        let appName = resolveBrowserAppName(preferred: browser)
        let useCDP = try enforceCDPGrantIfNeeded(appName: appName, requireCDP: requireCDP)
        let epoch = try verifyNavEpochIfNeeded(expectedNavEpoch: expectedNavEpoch, appName: appName, tabFilter: tabFilter, useCDP: useCDP)
        if !appName.lowercased().contains("safari"), useCDP {
            let value = try CDPBridge.shared.evaluate(jsCode, tabFilter: tabFilter, browser: appName)
            return ActionOutcome(
                action: "browser_eval",
                targetDescription: "\(appName) JS Evaluation (CDP)",
                details: value.isEmpty ? "(undefined)" : value,
                elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
                navEpoch: epoch
            )
        }
        if requireCDP {
            throw CDPBridge.unavailableError()
        }
        let escapedJS = jsCode
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: " ")

        let isSafari = appName.lowercased().contains("safari")
        if !isSafari, (tabFilter == nil || tabFilter!.isEmpty), let asID = pinnedWindowIDs(for: appName).asWinID {
            let pinnedScript = """
            tell application "\(appName)"
                if exists window id \(asID) then
                    return execute active tab of window id \(asID) javascript "\(escapedJS)"
                else
                    return "__PINNED_WINDOW_MISSING__"
                end if
            end tell
            """
            let pinnedResult = try runAppleScript(pinnedScript)
            if pinnedResult != "__PINNED_WINDOW_MISSING__" {
                return ActionOutcome(
                    action: "browser_eval",
                    targetDescription: "\(appName) JS Evaluation",
                    details: pinnedResult.isEmpty ? "(undefined)" : pinnedResult,
                    elapsedMs: Int(Date().timeIntervalSince(start) * 1000)
                )
            }
            clearPinnedWindowIDs(for: appName)
        }

        let script: String
        if isSafari {
            script = """
            tell application "Safari"
                return do JavaScript "\(escapedJS)" in current tab of front window
            end tell
            """
        } else if let filter = tabFilter, !filter.isEmpty {
            let escapedFilter = filter.replacingOccurrences(of: "\"", with: "\\\"")
            script = """
            tell application "\(appName)"
                repeat with w in windows
                    repeat with t in tabs of w
                        if (title of t contains "\(escapedFilter)") or (URL of t contains "\(escapedFilter)") then
                            return execute t javascript "\(escapedJS)"
                        end if
                    end repeat
                end repeat
                return execute active tab of front window javascript "\(escapedJS)"
            end tell
            """
        } else {
            script = """
            tell application "\(appName)"
                return execute active tab of front window javascript "\(escapedJS)"
            end tell
            """
        }

        let result = try runAppleScript(script)
        return ActionOutcome(
            action: "browser_eval",
            targetDescription: "\(appName) JS Evaluation",
            details: result.isEmpty ? "(undefined)" : result,
            elapsedMs: Int(Date().timeIntervalSince(start) * 1000)
        )
    }

    // MARK: - DOM snapshot & reference-based clicking

    public struct PreparedDOMTarget: Sendable {
        public var domRef: String
        public var name: String
        public var viewportX: Double
        public var viewportY: Double
        public var screenRect: ScreenRect
        public var pid: Int32
        public var windowID: UInt32?
        public var windowBounds: ScreenRect
        public var appName: String
        public var useCDP: Bool
    }

    /// Computes accurate screen origin + scale mapping from browser viewport coordinates to macOS screen coordinates,
    /// handling sidebars / right-docked DevTools (`iw < effW - 120`), bottom-docked DevTools (`rawChrome > 240`),
    /// and browser zoom levels (`iw > effW + 2` or moderate zoom).
    public static func computeDOMScreenMapping(
        windowScreenX sx: Double,
        windowScreenY sy: Double,
        outerWidth ow: Double,
        outerHeight oh: Double,
        innerWidth iw: Double,
        innerHeight ih: Double,
        cgWindowBounds: ScreenRect?
    ) -> (originX: Double, originY: Double, scale: Double) {
        let hasCG = (cgWindowBounds?.width ?? 0) >= 80 && (cgWindowBounds?.height ?? 0) >= 80
        let effX = hasCG ? cgWindowBounds!.x : sx
        let effY = hasCG ? cgWindowBounds!.y : sy
        let effW = hasCG ? cgWindowBounds!.width : ow
        let effH = hasCG ? cgWindowBounds!.height : oh

        let scale: Double
        if iw > 0 {
            if iw > effW + 2.0 {
                scale = max(0.25, min(5.0, effW / iw))
            } else if iw < effW - 120.0 {
                // Docked sidebar or right-hand DevTools reduces innerWidth without changing CSS zoom scale
                scale = 1.0
            } else {
                let raw = effW / iw
                scale = abs(raw - 1.0) <= 0.04 ? 1.0 : max(0.25, min(5.0, raw))
            }
        } else {
            scale = 1.0
        }

        let rawChrome = effH - ih * scale
        let chromeTop: Double
        if rawChrome >= 0.0 && rawChrome <= 240.0 {
            chromeTop = rawChrome
        } else if rawChrome > 240.0 {
            // Bottom-docked DevTools shrinks innerHeight; estimate standard Chromium tab + toolbar height
            chromeTop = 88.0
        } else {
            chromeTop = 0.0
        }

        return (effX, effY + chromeTop, scale)
    }

    /// JavaScript that tags every visible interactive element with `data-cux-ref="dN"` and returns a JSON description.
    /// Written without line comments so it survives the single-line AppleScript transport.
    private static func domSnapshotScript(maxElements: Int) -> String {
        #"""
        (function(){
        var MAX=\#(maxElements);
        var old=document.querySelectorAll('[data-cux-ref]');
        for(var k=0;k<old.length;k++){old[k].removeAttribute('data-cux-ref');}
        var sel='a[href],button,input,textarea,select,summary,h1,h2,h3,h4,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=switch],[role=radio],[role=option],[role=combobox],[role=textbox],[role=searchbox],[contenteditable=""],[contenteditable="true"],[onclick],[tabindex]:not([tabindex="-1"])';
        var nodes=Array.prototype.slice.call(document.querySelectorAll(sel));
        var vw=window.innerWidth,vh=window.innerHeight;
        var out=[];
        for(var i=0;i<nodes.length&&out.length<MAX;i++){
        var el=nodes[i];
        var r=el.getBoundingClientRect();
        if(r.width<2||r.height<2){continue;}
        if(r.bottom<0||r.right<0||r.top>vh||r.left>vw){continue;}
        var cs=window.getComputedStyle(el);
        if(cs.visibility==='hidden'||cs.display==='none'||parseFloat(cs.opacity)===0){continue;}
        var tag=el.tagName.toLowerCase();
        var role=el.getAttribute('role');
        if(!role){role=(tag==='a')?'link':(tag==='input')?(el.type||'text'):(/^h[1-4]$/.test(tag))?'heading':tag;}
        var name=(el.getAttribute('aria-label')||el.innerText||el.placeholder||el.title||el.alt||el.value||'').replace(/\s+/g,' ').trim().slice(0,80);
        var val=null;
        if((tag==='input'&&el.type!=='password'&&el.type!=='checkbox'&&el.type!=='radio')||tag==='textarea'||tag==='select'){val=String(el.value||'').slice(0,120);}
        var ref='d'+(out.length+1);
        el.setAttribute('data-cux-ref',ref);
        out.push({ref:ref,role:role,name:name,value:val,x:r.left,y:r.top,w:r.width,h:r.height,disabled:el.disabled===true,checked:(el.checked===true)?true:null,focused:document.activeElement===el});
        }
        return JSON.stringify({title:document.title,url:location.href,navToken:(window.__cuxNavToken||(window.__cuxNavToken=Date.now().toString(36)+'-'+Math.random().toString(36).slice(2,8))),sx:window.screenX,sy:window.screenY,ow:window.outerWidth,oh:window.outerHeight,iw:vw,ih:vh,dpr:window.devicePixelRatio||1,vvScale:(window.visualViewport&&window.visualViewport.scale)||1,els:out});
        })()
        """#
    }

    /// Builds a screenshot-free, OCR-free snapshot from the page DOM (CDP when available, AppleScript JS otherwise).
    /// Returns `nil` when the DOM cannot be read so callers can fall back to AX + OCR.
    public func captureDOMSnapshot(appName: String?, tabFilter: String? = nil, maxElements: Int = 150) -> SnapshotResult? {
        let resolved = resolveBrowserAppName(preferred: appName)
        let pid = NSWorkspace.shared.runningApplications.first { $0.localizedName == resolved }?.processIdentifier ?? 0
        if SyntheticFocusEnforcer.shared.isOpenOrSavePanelOnScreen() {
            return nil
        }
        if pid > 0 && hasOpenSheet(pid: pid) {
            return nil
        }
        guard let outcome = try? evaluateJavaScript(Self.domSnapshotScript(maxElements: maxElements), browser: resolved, tabFilter: tabFilter),
              let details = outcome.details,
              let data = details.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawEls = obj["els"] as? [[String: Any]] else { return nil }

        func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
        let iw = max(1.0, num(obj["iw"]))
        let ih = max(1.0, num(obj["ih"]))
        let sx = num(obj["sx"])
        let sy = num(obj["sy"])
        let ow = num(obj["ow"])
        let oh = num(obj["oh"])

        let rawWindowRect = ScreenRect(x: sx, y: sy, width: ow, height: oh)
        let pageTitle = obj["title"] as? String
        let effWid: UInt32? = pinnedWindowIDs(for: resolved).cgWinID
            ?? (pid > 0 ? SyntheticFocusEnforcer.shared.pinnedWindowID(forPid: pid) : nil)
            ?? SyntheticFocusEnforcer.shared.resolveTargetWindow(
                at: rawWindowRect.center,
                preferredPid: pid > 0 ? pid : nil,
                preferredAppName: resolved
            )?.windowID

        let cgBounds = effWid.flatMap { windowBounds(forWindowID: $0) }
        let windowRect = cgBounds ?? rawWindowRect
        let mapping = Self.computeDOMScreenMapping(
            windowScreenX: sx,
            windowScreenY: sy,
            outerWidth: ow,
            outerHeight: oh,
            innerWidth: iw,
            innerHeight: ih,
            cgWindowBounds: cgBounds
        )

        if let wid = effWid, wid > 0, pid > 0 {
            MouseController.shared.saveTargetContext(
                pid: pid,
                windowID: wid,
                bounds: windowRect,
                appName: resolved
            )
            KillSwitchMonitor.shared.emitHUDEvent(
                .pipTargetWindow(
                    pid: pid,
                    windowID: wid,
                    appName: resolved,
                    windowTitle: pageTitle,
                    windowBounds: windowRect
                )
            )
        }

        var elements: [UIElementRef] = []
        for (idx, e) in rawEls.enumerated() {
            let frame = ScreenRect(
                x: mapping.originX + num(e["x"]) * mapping.scale,
                y: mapping.originY + num(e["y"]) * mapping.scale,
                width: num(e["w"]) * mapping.scale,
                height: num(e["h"]) * mapping.scale
            )
            elements.append(UIElementRef(
                ref: "@e\(idx + 1)",
                source: .dom,
                role: e["role"] as? String ?? "element",
                label: e["name"] as? String ?? "",
                value: (e["value"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                frame: frame,
                enabled: (e["disabled"] as? Bool) != true,
                focused: (e["focused"] as? Bool) == true,
                appName: resolved,
                pid: pid,
                windowID: effWid,
                windowTitle: pageTitle,
                domRef: e["ref"] as? String
            ))
        }

        let pageURL = obj["url"] as? String
        let navToken = obj["navToken"] as? String
        let navKey = navEpochTargetKey(appName: resolved, tabFilter: tabFilter)
        let navEpoch = BrowserNavigationEpochTracker.shared.observe(
            targetKey: navKey,
            url: pageURL ?? "",
            title: pageTitle,
            documentToken: navToken
        )
        let allocated = ElementSnapshotStore.shared.allocateNextSnapshotVersion()
        let snapshot = SnapshotResult(
            snapshotId: allocated.id,
            snapshotVersion: allocated.version,
            activeApp: resolved,
            activePid: pid,
            windowID: effWid,
            windowTitle: pageTitle,
            screenBounds: windowRect,
            scaleFactor: PermissionManager.shared.mainScreenScaleFactor(),
            axCount: 0,
            ocrCount: 0,
            elements: elements,
            domCount: elements.count,
            pageURL: pageURL,
            navEpoch: navEpoch
        )
        ElementSnapshotStore.shared.saveSnapshot(snapshot)
        return snapshot
    }

    /// Scrolls a DOM ref into view FIRST and computes its post-scroll live screen coordinates before cursor glide.
    public func prepareDOMRefForClick(
        _ domRef: String,
        browser: String? = nil,
        tabFilter: String? = nil,
        expectedNavEpoch: Int? = nil,
        requireCDP: Bool = false
    ) throws -> PreparedDOMTarget {
        let appName = resolveBrowserAppName(preferred: browser)
        let safeRef = domRef.filter { $0.isLetter || $0.isNumber }
        let useCDP = try enforceCDPGrantIfNeeded(appName: appName, requireCDP: requireCDP)
        _ = try verifyNavEpochIfNeeded(expectedNavEpoch: expectedNavEpoch, appName: appName, tabFilter: tabFilter, useCDP: useCDP)
        func stale() -> OCUError {
            OCUError(code: .elementStale, message: "DOM element \(domRef) is no longer on the page.", recoveryHint: "Run `cux snapshot` again to refresh element references.")
        }

        let locate = #"""
        (function(){var el=document.querySelector('[data-cux-ref="\#(safeRef)"]');if(!el){return 'ERR_STALE';}el.scrollIntoView({block:'center',inline:'center'});var r=el.getBoundingClientRect();return JSON.stringify({x:r.left,y:r.top,w:r.width,h:r.height,cx:r.left+r.width/2,cy:r.top+r.height/2,sx:window.screenX,sy:window.screenY,ow:window.outerWidth,oh:window.outerHeight,iw:window.innerWidth,ih:window.innerHeight,name:(el.getAttribute('aria-label')||el.innerText||el.value||'').replace(/\s+/g,' ').trim().slice(0,48)});})()
        """#

        let locatedRaw: String
        if useCDP {
            locatedRaw = try CDPBridge.shared.evaluate(locate, tabFilter: tabFilter)
        } else {
            locatedRaw = try evaluateJavaScript(locate, browser: appName, tabFilter: tabFilter).details ?? ""
        }
        guard locatedRaw != "ERR_STALE",
              let obj = (try? JSONSerialization.jsonObject(with: Data(locatedRaw.utf8))) as? [String: Any] else {
            throw stale()
        }
        func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
        let sx = num(obj["sx"])
        let sy = num(obj["sy"])
        let ow = num(obj["ow"])
        let oh = num(obj["oh"])
        let iw = max(1.0, num(obj["iw"]))
        let ih = max(1.0, num(obj["ih"]))
        let rawWinRect = ScreenRect(x: sx, y: sy, width: ow, height: oh)

        let pid = NSWorkspace.shared.runningApplications.first { $0.localizedName == appName }?.processIdentifier ?? 0
        let effWid: UInt32? = pinnedWindowIDs(for: appName).cgWinID
            ?? (pid > 0 ? SyntheticFocusEnforcer.shared.pinnedWindowID(forPid: pid) : nil)
            ?? SyntheticFocusEnforcer.shared.resolveTargetWindow(
                at: rawWinRect.center,
                preferredPid: pid > 0 ? pid : nil,
                preferredAppName: appName
            )?.windowID
        let cgBounds = effWid.flatMap { windowBounds(forWindowID: $0) }
        let winBounds = cgBounds ?? rawWinRect
        let mapping = Self.computeDOMScreenMapping(
            windowScreenX: sx,
            windowScreenY: sy,
            outerWidth: ow,
            outerHeight: oh,
            innerWidth: iw,
            innerHeight: ih,
            cgWindowBounds: cgBounds
        )
        let screenRect = ScreenRect(
            x: mapping.originX + num(obj["x"]) * mapping.scale,
            y: mapping.originY + num(obj["y"]) * mapping.scale,
            width: max(8.0, num(obj["w"]) * mapping.scale),
            height: max(8.0, num(obj["h"]) * mapping.scale)
        )
        return PreparedDOMTarget(
            domRef: safeRef,
            name: obj["name"] as? String ?? "",
            viewportX: num(obj["cx"]),
            viewportY: num(obj["cy"]),
            screenRect: screenRect,
            pid: pid,
            windowID: effWid,
            windowBounds: winBounds,
            appName: appName,
            useCDP: useCDP
        )
    }

    @discardableResult
    public func executePreparedDOMClick(_ prepared: PreparedDOMTarget, tabFilter: String? = nil) throws -> ActionOutcome {
        let start = Date()
        func stale() -> OCUError {
            OCUError(code: .elementStale, message: "DOM element \(prepared.domRef) is no longer on the page.", recoveryHint: "Run `cux snapshot` again to refresh element references.")
        }

        if prepared.useCDP {
            try CDPBridge.shared.click(viewportX: prepared.viewportX, viewportY: prepared.viewportY, tabFilter: tabFilter)
            return ActionOutcome(
                action: "click(dom-cdp)",
                targetDescription: "\(prepared.domRef) \(prepared.name)",
                point: prepared.screenRect.center,
                details: "Trusted CDP mouse click at viewport (\(Int(prepared.viewportX)), \(Int(prepared.viewportY)))",
                elapsedMs: Int(Date().timeIntervalSince(start) * 1000)
            )
        }

        let js = #"""
        (function(){var el=document.querySelector('[data-cux-ref="\#(prepared.domRef)"]');if(!el){return 'ERR_STALE';}var r=el.getBoundingClientRect();var cx=r.left+r.width/2,cy=r.top+r.height/2;if(el.focus){el.focus();}var o={bubbles:true,cancelable:true,composed:true,view:window,clientX:cx,clientY:cy,button:0,buttons:1};if(typeof PointerEvent==='function'){el.dispatchEvent(new PointerEvent('pointerdown',o));}el.dispatchEvent(new MouseEvent('mousedown',o));var upOpts={bubbles:true,cancelable:true,composed:true,view:window,clientX:cx,clientY:cy,button:0,buttons:0};if(typeof PointerEvent==='function'){el.dispatchEvent(new PointerEvent('pointerup',upOpts));}el.dispatchEvent(new MouseEvent('mouseup',upOpts));el.click();return 'CLICKED_DOM: <'+el.tagName.toLowerCase()+'> '+(el.innerText||el.value||'').trim().slice(0,48);})()
        """#
        let out = try evaluateJavaScript(js, browser: prepared.appName, tabFilter: tabFilter)
        if out.details == "ERR_STALE" { throw stale() }
        return ActionOutcome(
            action: "click(dom-js)",
            targetDescription: prepared.domRef,
            point: prepared.screenRect.center,
            details: out.details,
            elapsedMs: Int(Date().timeIntervalSince(start) * 1000)
        )
    }

    /// Clicks an element previously tagged by `captureDOMSnapshot` (`dN`). Uses trusted CDP mouse events when
    /// available and a DOM `click()` otherwise. Throws `.elementStale` when the page changed since the snapshot.
    @discardableResult
    public func clickDOMRef(_ domRef: String, browser: String? = nil, tabFilter: String? = nil) throws -> ActionOutcome {
        let prepared = try prepareDOMRefForClick(domRef, browser: browser, tabFilter: tabFilter)
        return try executePreparedDOMClick(prepared, tabFilter: tabFilter)
    }

    /// JS string literal (including quotes) for safe embedding of arbitrary text into generated scripts.
    private static func jsLiteral(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [text]),
              let arr = String(data: data, encoding: .utf8) else { return "\"\"" }
        return String(arr.dropFirst().dropLast())
    }

    /// Types into a DOM element (`dN`) so the page sees real input events: CDP `Input.insertText` when available,
    /// otherwise the native value setter plus `input` / `change` events (works with React/Vue controlled inputs).
    @discardableResult
    public func typeIntoDOMRef(
        _ domRef: String,
        text: String,
        clearFirst: Bool,
        submit: Bool,
        browser: String? = nil,
        tabFilter: String? = nil,
        expectedNavEpoch: Int? = nil,
        requireCDP: Bool = false
    ) throws -> ActionOutcome {
        let start = Date()
        let appName = resolveBrowserAppName(preferred: browser)
        let safeRef = domRef.filter { $0.isLetter || $0.isNumber }
        let literal = Self.jsLiteral(text)
        let useCDP = try enforceCDPGrantIfNeeded(appName: appName, requireCDP: requireCDP)
        let epoch = try verifyNavEpochIfNeeded(expectedNavEpoch: expectedNavEpoch, appName: appName, tabFilter: tabFilter, useCDP: useCDP)
        func stale() -> OCUError {
            OCUError(code: .elementStale, message: "DOM element \(domRef) is no longer on the page.", recoveryHint: "Run `cux snapshot` again to refresh element references.")
        }

        if !appName.lowercased().contains("safari"), useCDP {
            let prepare = #"""
            (function(){var el=document.querySelector('[data-cux-ref="\#(safeRef)"]');if(!el){return 'ERR_STALE';}el.scrollIntoView({block:'center',inline:'center'});el.focus();var clear=\#(clearFirst ? "true" : "false");if(el.isContentEditable){if(clear){document.execCommand('selectAll');}}else if(typeof el.select==='function'&&typeof el.value==='string'){if(clear){el.select();}else{var n=el.value.length;try{el.setSelectionRange(n,n);}catch(e){}}}return 'OK';})()
            """#
            if try CDPBridge.shared.evaluate(prepare, tabFilter: tabFilter, browser: appName) == "ERR_STALE" { throw stale() }
            try CDPBridge.shared.typeText(text, tabFilter: tabFilter, browser: appName)
            if submit { try CDPBridge.shared.pressEnter(tabFilter: tabFilter, browser: appName) }
            return ActionOutcome(
                action: "type(dom-cdp)",
                targetDescription: domRef,
                details: "length=\(text.count), submit=\(submit), mode=cdp-key-events (trusted keydown/input/keyup)",
                elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
                navEpoch: epoch
            )
        }

        let js = #"""
        (function(){var el=document.querySelector('[data-cux-ref="\#(safeRef)"]');if(!el){return 'ERR_STALE';}el.scrollIntoView({block:'center',inline:'center'});el.focus();var t=\#(literal);var clear=\#(clearFirst ? "true" : "false");if(el.isContentEditable){if(clear){document.execCommand('selectAll');}document.execCommand('insertText',false,t);}else{var proto=(el.tagName==='TEXTAREA')?HTMLTextAreaElement.prototype:HTMLInputElement.prototype;var setter=Object.getOwnPropertyDescriptor(proto,'value').set;setter.call(el,clear?t:(el.value+t));el.dispatchEvent(new Event('input',{bubbles:true}));el.dispatchEvent(new Event('change',{bubbles:true}));}\#(submit ? "el.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',code:'Enter',keyCode:13,bubbles:true}));el.dispatchEvent(new KeyboardEvent('keyup',{key:'Enter',code:'Enter',keyCode:13,bubbles:true}));if(el.form&&typeof el.form.requestSubmit==='function'){el.form.requestSubmit();}" : ""))return 'TYPED_DOM';})()
        """#
        let out = try evaluateJavaScript(js, browser: appName, tabFilter: tabFilter)
        if out.details == "ERR_STALE" { throw stale() }
        return ActionOutcome(
            action: "type(dom-js)",
            targetDescription: domRef,
            details: "length=\(text.count), submit=\(submit), mode=js-native-setter+input-events",
            elapsedMs: Int(Date().timeIntervalSince(start) * 1000)
        )
    }

    /// Active tab of the pinned automation window (or front window) via AppleScript, without page JavaScript —
    /// lets snapshots and navigation report accurate window/tab context.
    public func activeTabInfo(browser: String? = nil) -> BrowserTabInfo? {
        let appName = resolveBrowserAppName(preferred: browser)
        guard NSWorkspace.shared.runningApplications.contains(where: { $0.localizedName == appName }) else { return nil }
        if appName.lowercased().contains("safari") {
            let script = "tell application \"Safari\" to return \"1\" & (ASCII character 9) & (name of current tab of front window) & (ASCII character 9) & (URL of current tab of front window)"
            guard let raw = try? runAppleScript(script) else { return nil }
            let parts = raw.components(separatedBy: "\t")
            guard parts.count >= 3 else { return nil }
            return BrowserTabInfo(browser: appName, windowIndex: 1, tabIndex: Int(parts[0]) ?? 1, title: parts[1], url: parts[2], isActive: true)
        }

        if let asID = pinnedWindowIDs(for: appName).asWinID {
            let pinnedScript = """
            tell application "\(appName)"
                if exists window id \(asID) then
                    return (index of window id \(asID) as string) & (ASCII character 9) & (active tab index of window id \(asID) as string) & (ASCII character 9) & (title of active tab of window id \(asID)) & (ASCII character 9) & (URL of active tab of window id \(asID))
                else
                    return "__PINNED_WINDOW_MISSING__"
                end if
            end tell
            """
            if let raw = try? runAppleScript(pinnedScript) {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed == "__PINNED_WINDOW_MISSING__" {
                    clearPinnedWindowIDs(for: appName)
                } else {
                    let parts = raw.components(separatedBy: "\t")
                    if parts.count >= 4 {
                        return BrowserTabInfo(
                            browser: appName,
                            windowIndex: Int(parts[0]) ?? 1,
                            tabIndex: Int(parts[1]) ?? 1,
                            title: parts[2],
                            url: parts[3],
                            isActive: true
                        )
                    }
                }
            }
        }

        let script = "tell application \"\(appName)\" to return (active tab index of front window as string) & (ASCII character 9) & (title of active tab of front window) & (ASCII character 9) & (URL of active tab of front window)"
        guard let raw = try? runAppleScript(script) else { return nil }
        let parts = raw.components(separatedBy: "\t")
        guard parts.count >= 3 else { return nil }
        return BrowserTabInfo(browser: appName, windowIndex: 1, tabIndex: Int(parts[0]) ?? 1, title: parts[1], url: parts[2], isActive: true)
    }

    /// Clicks a DOM element by `dN` reference, CSS selector, or text content in the background,
    /// animating the virtual cursor, target highlight, and click ripple onto the element's live screen position first.
    public func clickDOMSelector(
        _ selectorOrText: String,
        browser: String? = nil,
        tabFilter: String? = nil,
        expectedNavEpoch: Int? = nil,
        requireCDP: Bool = false
    ) throws -> ActionOutcome {
        let trimmed = selectorOrText.trimmingCharacters(in: .whitespaces)
        let refCandidate = trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
        if refCandidate.range(of: #"^d\d+$"#, options: .regularExpression) != nil {
            let prepared = try prepareDOMRefForClick(
                refCandidate,
                browser: browser,
                tabFilter: tabFilter,
                expectedNavEpoch: expectedNavEpoch,
                requireCDP: requireCDP
            )
            if let wid = prepared.windowID, wid > 0, prepared.pid > 0 {
                MouseController.shared.saveTargetContext(pid: prepared.pid, windowID: wid, bounds: prepared.windowBounds, appName: prepared.appName)
                KillSwitchMonitor.shared.emitHUDEvent(
                    .pipTargetWindow(pid: prepared.pid, windowID: wid, appName: prepared.appName, windowTitle: nil, windowBounds: prepared.windowBounds)
                )
            }
            return try ActionVisualChoreographer.shared.performVisualClick(
                at: prepared.screenRect.center,
                targetRect: prepared.screenRect,
                targetLabel: prepared.name.isEmpty ? prepared.domRef : prepared.name,
                statusTitle: "🖱️ 浏览器点击 \(prepared.name.isEmpty ? prepared.domRef : prepared.name)",
                button: .left,
                clickCount: 1,
                windowID: prepared.windowID,
                pid: prepared.pid > 0 ? prepared.pid : nil,
                windowBounds: prepared.windowBounds,
                virtualCursor: MouseController.shared.useVirtualCursorByDefault
            ) {
                try executePreparedDOMClick(prepared, tabFilter: tabFilter)
            }
        }

        let appName = resolveBrowserAppName(preferred: browser)
        let safeQuery = selectorOrText
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        let locateJS = """
        (function() {
            var old = document.querySelectorAll('[data-cux-click-tmp]');
            for (var k = 0; k < old.length; k++) { old[k].removeAttribute('data-cux-click-tmp'); }
            var el = null;
            try { el = document.querySelector('\(safeQuery)'); } catch (e) {}
            if (!el) {
                var nodes = Array.from(document.querySelectorAll('a,button,input,[role="button"],span,div'));
                el = nodes.find(function(n) { return (n.innerText || n.value || '').trim().indexOf('\(safeQuery)') !== -1; });
            }
            if (!el) return 'ERR_DOM_NOT_FOUND';
            el.scrollIntoView({block: 'center', inline: 'center'});
            el.setAttribute('data-cux-click-tmp', '1');
            var r = el.getBoundingClientRect();
            return JSON.stringify({
                x: r.left, y: r.top, w: r.width, h: r.height,
                cx: r.left + r.width / 2, cy: r.top + r.height / 2,
                sx: window.screenX, sy: window.screenY, ow: window.outerWidth, oh: window.outerHeight,
                iw: window.innerWidth, ih: window.innerHeight,
                label: (el.innerText || el.value || el.id || '\(safeQuery)').slice(0, 48).trim()
            });
        })()
        """
        let located = try evaluateJavaScript(
            locateJS,
            browser: appName,
            tabFilter: tabFilter,
            expectedNavEpoch: expectedNavEpoch,
            requireCDP: requireCDP
        )
        let rawDetails = located.details ?? ""
        if rawDetails == "ERR_DOM_NOT_FOUND" || rawDetails.isEmpty {
            return ActionOutcome(action: "browser_click", targetDescription: selectorOrText, details: "ERR_DOM_NOT_FOUND: \(selectorOrText)")
        }

        if let data = rawDetails.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            func num(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
            let sx = num(obj["sx"]), sy = num(obj["sy"]), ow = num(obj["ow"]), oh = num(obj["oh"])
            let iw = max(1.0, num(obj["iw"])), ih = max(1.0, num(obj["ih"]))
            let rawWinRect = ScreenRect(x: sx, y: sy, width: ow, height: oh)
            let pid = NSWorkspace.shared.runningApplications.first { $0.localizedName == appName }?.processIdentifier ?? 0
            let effWid: UInt32? = pinnedWindowIDs(for: appName).cgWinID
                ?? (pid > 0 ? SyntheticFocusEnforcer.shared.pinnedWindowID(forPid: pid) : nil)
                ?? SyntheticFocusEnforcer.shared.resolveTargetWindow(at: rawWinRect.center, preferredPid: pid > 0 ? pid : nil, preferredAppName: appName)?.windowID
            let cgBounds = effWid.flatMap { windowBounds(forWindowID: $0) }
            let winBounds = cgBounds ?? rawWinRect
            let mapping = Self.computeDOMScreenMapping(
                windowScreenX: sx, windowScreenY: sy, outerWidth: ow, outerHeight: oh,
                innerWidth: iw, innerHeight: ih, cgWindowBounds: cgBounds
            )
            let screenRect = ScreenRect(
                x: mapping.originX + num(obj["x"]) * mapping.scale,
                y: mapping.originY + num(obj["y"]) * mapping.scale,
                width: max(8.0, num(obj["w"]) * mapping.scale),
                height: max(8.0, num(obj["h"]) * mapping.scale)
            )
            let label = (obj["label"] as? String) ?? selectorOrText
            if let wid = effWid, wid > 0, pid > 0 {
                MouseController.shared.saveTargetContext(pid: pid, windowID: wid, bounds: winBounds, appName: appName)
                KillSwitchMonitor.shared.emitHUDEvent(.pipTargetWindow(pid: pid, windowID: wid, appName: appName, windowTitle: nil, windowBounds: winBounds))
            }
            return try ActionVisualChoreographer.shared.performVisualClick(
                at: screenRect.center,
                targetRect: screenRect,
                targetLabel: label,
                statusTitle: "🖱️ 浏览器点击 \(label)",
                button: .left,
                clickCount: 1,
                windowID: effWid,
                pid: pid > 0 ? pid : nil,
                windowBounds: winBounds,
                virtualCursor: MouseController.shared.useVirtualCursorByDefault
            ) {
                let clickTmpJS = """
                (function() {
                    var el = document.querySelector('[data-cux-click-tmp="1"]');
                    if (!el) return 'ERR_DOM_NOT_FOUND';
                    el.removeAttribute('data-cux-click-tmp');
                    if (el.focus) el.focus();
                    var r = el.getBoundingClientRect();
                    var cx = r.left + r.width / 2, cy = r.top + r.height / 2;
                    var o = {bubbles: true, cancelable: true, view: window, clientX: cx, clientY: cy};
                    el.dispatchEvent(new MouseEvent('mousedown', o));
                    el.dispatchEvent(new MouseEvent('mouseup', o));
                    el.click();
                    return 'CLICKED_DOM: <' + el.tagName.toLowerCase() + '> ' + (el.innerText || el.value || el.id || '').slice(0, 48).trim();
                })()
                """
                return try evaluateJavaScript(clickTmpJS, browser: appName, tabFilter: tabFilter)
            }
        }

        return located
    }

    /// Returns the compact DOM text snapshot (`@eN|dom|role|x,y|label`) of the active tab.
    public func extractDOMSummary(browser: String? = nil, tabFilter: String? = nil, requireCDP: Bool = false) throws -> ActionOutcome {
        let start = Date()
        let appName = resolveBrowserAppName(preferred: browser)
        _ = try enforceCDPGrantIfNeeded(appName: appName, requireCDP: requireCDP)
        guard let snap = captureDOMSnapshot(appName: browser, tabFilter: tabFilter) else {
            throw OCUError(
                code: .actionFailed,
                message: "Could not read the page DOM.",
                recoveryHint: "Enable 'chrome://inspect/#remote-debugging' (Chromium 144+) + run 'cux browser grant --ttl 30m', or enable 'View > Developer > Allow JavaScript from Apple Events'."
            )
        }
        return ActionOutcome(
            action: "browser_dom",
            targetDescription: "\(snap.activeApp): \(snap.windowTitle ?? "")",
            details: snap.formatCompact(),
            elapsedMs: Int(Date().timeIntervalSince(start) * 1000),
            navEpoch: snap.navEpoch
        )
    }

    /// Launches a Chromium browser with a CDP debugging port (dedicated profile) and reports transport status.
    public func launchDebugBrowser(browser: String? = nil) throws -> ActionOutcome {
        let appName = resolveBrowserAppName(preferred: browser)
        try CDPBridge.shared.launchDebugBrowser(appName: appName)
        return ActionOutcome(
            action: "browser_debug",
            targetDescription: appName,
            details: "Launched with --remote-debugging-port=\(CDPBridge.defaultPort) --user-data-dir=\(CDPBridge.debugProfileDirectory). Authorize with 'cux browser grant --ttl 30m'.",
            elapsedMs: 0
        )
    }

    /// Reports discovered transports (Chromium 144+ `DevToolsActivePort`, legacy CDP ports, AppleScript fallback) and TTL grant state.
    public func transportStatus(browser: String? = nil) -> String {
        let endpoints = CDPBridge.shared.discoverEndpoints(preferredBrowser: browser)
        let grant = CDPBridge.shared.grantManager.status(forBrowser: browser)
        if endpoints.isEmpty {
            return "cdp: unavailable (no DevToolsActivePort or legacy port \(CDPBridge.shared.candidatePorts)) — AppleScript fallback available | grant: \(grant.state.rawValue) (\(grant.message))"
        }
        let epDesc = endpoints.map { ep in
            "\(ep.browser)[\(ep.source.rawValue):\(ep.port)]"
        }.joined(separator: ", ")
        if !grant.authorized {
            return "cdp: discovered [\(epDesc)] | grant: \(grant.state.rawValue) — run 'cux browser grant --ttl 30m' before attaching | \(grant.message)"
        }
        let count = CDPBridge.shared.pageTargets(browser: browser).count
        return "cdp: authorized [\(epDesc)], \(count) page tab(s) | grant: active (\(grant.remainingSeconds ?? 0)s remaining)"
    }

    private func runAppleScript(_ source: String) throws -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", source]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let outStr = (String(data: outData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let errStr = (String(data: errData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        if proc.terminationStatus != 0 {
            let hint: String
            if errStr.localizedCaseInsensitiveContains("JavaScript from Apple Events") {
                hint = "In Chrome/Safari menu bar, enable 'View > Developer > Allow JavaScript from Apple Events'."
            } else {
                hint = "Ensure the browser is running and Automation permission is granted."
            }
            throw OCUError(
                code: .actionFailed,
                message: "Browser bridge AppleScript failed: \(errStr)",
                recoveryHint: hint
            )
        }
        return outStr
    }
}
