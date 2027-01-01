import Foundation
import OCUCore

struct OCUCLI {
    static let version = "1.2.0"

    static func main() {
        var rawArgs = Array(CommandLine.arguments.dropFirst())
        var leadingFlags: [String] = []
        // Allow global flags like --agent <name> or --model <name> before the subcommand
        while let firstToken = rawArgs.first, firstToken.hasPrefix("--") && firstToken != "--help" && firstToken != "--version" {
            leadingFlags.append(rawArgs.removeFirst())
            if let nextVal = rawArgs.first, !nextVal.hasPrefix("-") {
                leadingFlags.append(rawArgs.removeFirst())
            }
        }

        guard let first = rawArgs.first else {
            printHelp()
            return
        }

        switch first {
        case "-h", "--help", "help":
            printHelp()
            return
        case "-v", "--version", "version":
            print("cux (ComputerUseX) v\(version)")
            return
        case "mcp":
            MCPServer.shared.runStdioLoop()
            return
        case "doctor":
            runDoctor(jsonOutput: rawArgs.contains("--json") || leadingFlags.contains("--json"))
            return
        default:
            break
        }

        let subArgs = Array(rawArgs.dropFirst()) + leadingFlags
        let jsonOutput = subArgs.contains("--json")
        let req = parseSubcommand(command: first, args: subArgs)
        let resp = UnixSocketIPC.executeRoutingThroughDaemonIfAvailable(req)

        if jsonOutput {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(resp),
               let text = String(data: data, encoding: .utf8) {
                print(text)
            }
            if !resp.ok {
                Foundation.exit(1)
            }
            return
        }

        renderHumanReadable(resp, compact: req.compact ?? false)
        if !resp.ok {
            Foundation.exit(1)
        }
    }

    static func splitShellWords(_ input: String) -> [String] {
        var words: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        for ch in input {
            if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch.isWhitespace && !inSingle && !inDouble {
                if !current.isEmpty {
                    words.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            words.append(current)
        }
        return words
    }

    static func parseSubcommand(command: String, args: [String]) -> IPCRequest {
        var positional: [String] = []
        var flags: [String: String] = [:]
        var boolFlags: Set<String> = []

        let knownBoolFlags: Set<String> = [
            "compact", "som", "no-ocr", "full-screen", "dedup-image", "no-dedup-image",
            "right", "middle", "double", "ax-native",
            "virtual", "physical", "submit", "enter", "clear", "no-launch",
            "finish", "show", "new-tab", "same-tab", "no-dom", "confirm", "force", "require-focus",
            "focus", "diff", "require-cdp", "stop-on-noop", "no-trailing-diff"
        ]

        var i = 0
        while i < args.count {
            let token = args[i]
            if token.hasPrefix("--") {
                let key = String(token.dropFirst(2))
                if knownBoolFlags.contains(key) {
                    if i + 1 < args.count && (args[i + 1] == "true" || args[i + 1] == "false") {
                        if args[i + 1] == "true" { boolFlags.insert(key) }
                        flags[key] = args[i + 1]
                        i += 2
                    } else {
                        boolFlags.insert(key)
                        i += 1
                    }
                } else if i + 1 < args.count && (!args[i + 1].hasPrefix("--")) {
                    flags[key] = args[i + 1]
                    i += 2
                } else {
                    boolFlags.insert(key)
                    i += 1
                }
            } else if token.hasPrefix("-") && token.count > 1 && Double(token) == nil {
                // Short flag vs negative number (e.g. -240)
                let key = String(token.dropFirst(1))
                boolFlags.insert(key)
                i += 1
            } else {
                positional.append(token)
                i += 1
            }
        }

        var req: IPCRequest = {
            switch command {
            case "status":
                return IPCRequest(command: "status")

        case "reset":
            return IPCRequest(command: "reset_safety")

        case "hud-demo", "demo":
            return IPCRequest(command: "hud_demo")

        case "apps", "focus":
            let focusTarget = flags["focus"].flatMap { ($0 == "true" || $0 == "false") ? nil : $0 }
            let launchTarget = flags["launch"].flatMap { ($0 == "true" || $0 == "false") ? nil : $0 }
            let appName = focusTarget ?? launchTarget ?? flags["app"] ?? positional.first
            let folderPath = flags["path"] ?? flags["folder"]
            let frame = AppWorkspaceController.parseAppsFrameFlags(
                resizeFlag: flags["resize"],
                xFlag: flags["x"],
                yFlag: flags["y"],
                widthFlag: flags["width"],
                heightFlag: flags["height"]
            )
            return IPCRequest(
                command: "apps",
                app: appName,
                x: frame.x,
                y: frame.y,
                width: frame.width,
                height: frame.height,
                launch: launchTarget != nil || !boolFlags.contains("no-launch"),
                focus: command == "focus" || focusTarget != nil || boolFlags.contains("focus"),
                outputPath: folderPath
            )

        case "snapshot", "snap":
            let enableOCR = !boolFlags.contains("no-ocr")
            let enableSoM = boolFlags.contains("som") || (flags["som"] == "true")
            let focusFirst = boolFlags.contains("focus") || (flags["focus"] == "true")
            let compact = boolFlags.contains("compact") || (flags["compact"] == "true")
            let windowOnly = !boolFlags.contains("full-screen")
            let dedupImg = !boolFlags.contains("no-dedup-image")
            let winID = UInt32(flags["window-id"] ?? flags["window"] ?? "")
            return IPCRequest(
                command: "snapshot",
                app: flags["app"] ?? positional.first,
                windowID: winID,
                windowTitle: flags["window-title"] ?? flags["title"],
                ocr: enableOCR,
                som: enableSoM,
                focus: focusFirst,
                compact: compact,
                windowOnly: windowOnly,
                dedupImage: dedupImg,
                dom: boolFlags.contains("no-dom") ? false : nil,
                since: flags["since"] ?? (boolFlags.contains("diff") ? "latest" : nil),
                outputPath: flags["output"] ?? flags["out"],
                agentName: flags["agent"],
                modelName: flags["model"]
            )

        case "query", "find":
            let enableOCR = !boolFlags.contains("no-ocr")
            let compact = boolFlags.contains("compact") || (flags["compact"] == "true")
            let winID = UInt32(flags["window-id"] ?? flags["window"] ?? "")
            return IPCRequest(
                command: "query",
                app: flags["app"],
                windowID: winID,
                windowTitle: flags["window-title"] ?? flags["title"],
                role: flags["role"],
                text: flags["text"] ?? positional.first,
                ocr: enableOCR,
                compact: compact
            )

        case "upload-file", "upload":
            let filePath = flags["path"] ?? flags["file"] ?? positional.first ?? ""
            return IPCRequest(
                command: "upload_file",
                app: flags["app"],
                text: filePath,
                focus: boolFlags.contains("focus") || flags["focus"] == "true",
                outputPath: filePath
            )

        case "secondary-action", "action":
            let targetRef = flags["target"] ?? positional.first
            let actionName = flags["action"] ?? (positional.count > 1 ? positional[1] : "AXShowMenu")
            return IPCRequest(
                command: "secondary_action",
                target: targetRef,
                text: actionName,
                snapshotId: flags["snapshot-id"]
            )

        case "install-mcp":
            let targetClient = flags["target"] ?? flags["client"] ?? positional.first ?? "all"
            return IPCRequest(
                command: "install_mcp",
                target: targetClient
            )

        case "audit", "logs":
            let limit = Int(flags["limit"] ?? positional.first ?? "20") ?? 20
            return IPCRequest(
                command: "audit",
                clickCount: limit
            )

        case "insights", "optimize-report":
            let limit = Int(flags["limit"] ?? "500") ?? 500
            return IPCRequest(
                command: "insights",
                app: flags["app"] ?? positional.first,
                clickCount: limit
            )

        case "allow-app":
            return IPCRequest(
                command: "allow_app",
                app: flags["app"] ?? positional.first
            )

        case "block-app":
            return IPCRequest(
                command: "block_app",
                app: flags["app"] ?? positional.first
            )

        case "browser":
            let subAction = flags["action"] ?? positional.first ?? "tabs"
            let argVal = flags["url"] ?? flags["eval"] ?? flags["js"] ?? flags["selector"] ?? flags["ttl"] ?? (positional.count > 1 ? positional.dropFirst().joined(separator: " ") : nil)
            let ttlSeconds = flags["ttl-seconds"].flatMap { Int($0) } ?? flags["ttl"].flatMap { BrowserDebugGrantManager.parseTTLSeconds($0) }
            return IPCRequest(
                command: "browser",
                app: flags["app"] ?? flags["browser"],
                windowTitle: flags["tab"] ?? flags["window-title"],
                role: subAction,
                target: flags["selector"] ?? argVal,
                text: argVal,
                launch: !boolFlags.contains("same-tab"),
                expectedNavEpoch: flags["nav-epoch"].flatMap { Int($0) },
                ttlSeconds: ttlSeconds,
                requireCDP: boolFlags.contains("require-cdp") ? true : nil,
                agentName: flags["agent"],
                modelName: flags["model"]
            )

        case "sandbox":
            let subAction = flags["action"] ?? positional.first ?? "status"
            let appTarget = flags["app"] ?? (positional.count > 1 ? positional[1] : nil)
            return IPCRequest(
                command: "sandbox",
                app: appTarget,
                role: subAction
            )

        case "dashboard", "open":
            return IPCRequest(
                command: "dashboard",
                role: flags["tab"] ?? flags["section"] ?? positional.first ?? "control",
                agentName: flags["agent"],
                modelName: flags["model"]
            )

        case "bill":
            return IPCRequest(
                command: "bill",
                submit: boolFlags.contains("finish") || (positional.first == "finish"),
                focus: boolFlags.contains("show"),
                agentName: flags["agent"],
                modelName: flags["model"]
            )

        case "bills":
            let limit = Int(flags["limit"] ?? positional.first ?? "10") ?? 10
            return IPCRequest(
                command: "bills",
                clickCount: limit
            )

        case "config":
            let rawLayout = flags["pip-layout"] ?? flags["layout"]
            let rawWidth = flags["pip-width"] ?? flags["width"]
            return IPCRequest(
                command: "config",
                role: rawLayout,
                pipLayoutMode: rawLayout.flatMap { PiPLayoutMode.parse($0) },
                pipWindowWidth: rawWidth.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            )

        case "click":
            let btn: MouseButton
            if boolFlags.contains("right") || flags["button"] == "right" {
                btn = .right
            } else if boolFlags.contains("middle") || flags["button"] == "center" {
                btn = .center
            } else {
                btn = .left
            }
            let count = Int(flags["count"] ?? "") ?? (boolFlags.contains("double") ? 2 : 1)
            let isVirtual: Bool? = boolFlags.contains("physical") ? false : (boolFlags.contains("virtual") ? true : nil)
            // `click 2474 607` — positional screen coordinates.
            let positionalXY: (Double, Double)? = {
                guard flags["x"] == nil, flags["y"] == nil, flags["target"] == nil, positional.count >= 2,
                      let px = Double(positional[0]), let py = Double(positional[1]) else { return nil }
                return (px, py)
            }()
            return IPCRequest(
                command: "click",
                target: positionalXY == nil ? (flags["target"] ?? positional.first) : nil,
                x: positionalXY?.0 ?? Double(flags["x"] ?? ""),
                y: positionalXY?.1 ?? Double(flags["y"] ?? ""),
                dx: Double(flags["dx"] ?? flags["offset-x"] ?? ""),
                dy: Double(flags["dy"] ?? flags["offset-y"] ?? ""),
                button: btn,
                clickCount: count,
                axNative: boolFlags.contains("ax-native"),
                focus: boolFlags.contains("focus") || flags["focus"] == "true",
                confirm: boolFlags.contains("confirm") ? true : nil,
                snapshotId: flags["snapshot-id"],
                expectedNavEpoch: flags["nav-epoch"].flatMap { Int($0) },
                virtualCursor: isVirtual
            )

        case "move":
            let isVirtual: Bool? = boolFlags.contains("physical") ? false : (boolFlags.contains("virtual") ? true : nil)
            return IPCRequest(
                command: "move",
                target: flags["target"] ?? positional.first,
                x: Double(flags["x"] ?? ""),
                y: Double(flags["y"] ?? ""),
                dx: Double(flags["dx"] ?? flags["offset-x"] ?? ""),
                dy: Double(flags["dy"] ?? flags["offset-y"] ?? ""),
                focus: boolFlags.contains("focus") || flags["focus"] == "true",
                snapshotId: flags["snapshot-id"],
                virtualCursor: isVirtual
            )

        case "type":
            let targetRef: String?
            let textVal: String
            if let explicitTarget = flags["target"] {
                targetRef = explicitTarget
                textVal = flags["text"] ?? positional.joined(separator: " ")
            } else if positional.count >= 2 && positional[0].hasPrefix("@") {
                targetRef = positional[0]
                textVal = positional.dropFirst().joined(separator: " ")
            } else if positional.count == 1 && positional[0].hasPrefix("@") && (flags["text"] != nil || flags["image"] != nil || flags["file"] != nil) {
                targetRef = positional[0]
                textVal = flags["text"] ?? ""
            } else {
                targetRef = nil
                textVal = flags["text"] ?? positional.joined(separator: " ")
            }
            let isVirtual: Bool? = boolFlags.contains("physical") ? false : (boolFlags.contains("virtual") ? true : nil)
            return IPCRequest(
                command: boolFlags.contains("require-focus") ? "type_verified" : "type",
                target: targetRef,
                x: Double(flags["x"] ?? ""),
                y: Double(flags["y"] ?? ""),
                dx: Double(flags["dx"] ?? flags["offset-x"] ?? ""),
                dy: Double(flags["dy"] ?? flags["offset-y"] ?? ""),
                text: textVal,
                submit: boolFlags.contains("submit") || boolFlags.contains("enter"),
                clearFirst: boolFlags.contains("clear"),
                focus: boolFlags.contains("focus") || flags["focus"] == "true",
                force: boolFlags.contains("force") ? true : nil,
                snapshotId: flags["snapshot-id"],
                expectedNavEpoch: flags["nav-epoch"].flatMap { Int($0) },
                virtualCursor: isVirtual,
                outputPath: flags["image"] ?? flags["file"]
            )

        case "batch":
            var stepReqs: [IPCRequest] = []
            for item in positional {
                let words = splitShellWords(item)
                guard let subCmd = words.first else { continue }
                let subReq = parseSubcommand(command: subCmd, args: Array(words.dropFirst()))
                stepReqs.append(subReq)
            }
            let anyCompact = boolFlags.contains("compact") || stepReqs.contains(where: { $0.compact == true })
            let isVirtual: Bool? = boolFlags.contains("physical") ? false : (boolFlags.contains("virtual") ? true : nil)
            return IPCRequest(
                command: "batch",
                focus: boolFlags.contains("focus") ? true : nil,
                compact: anyCompact,
                confirm: boolFlags.contains("confirm") ? true : nil,
                snapshotId: flags["snapshot-id"],
                stopOnNoop: boolFlags.contains("stop-on-noop") ? true : nil,
                maxSteps: flags["max-steps"].flatMap { Int($0) },
                trailingDiff: boolFlags.contains("no-trailing-diff") ? false : true,
                virtualCursor: isVirtual,
                steps: stepReqs
            )

        case "press", "key":
            return IPCRequest(
                command: "press",
                keys: flags["keys"] ?? positional.first ?? "",
                focus: boolFlags.contains("focus") || flags["focus"] == "true"
            )

        case "scroll":
            var targetRef = flags["target"]
            var scrollDx = Double(flags["dx"] ?? "0") ?? 0
            var scrollDy = Double(flags["dy"] ?? "-240") ?? -240
            if let firstPos = positional.first {
                let lower = firstPos.lowercased()
                let mag = abs(Double(positional.dropFirst().first ?? flags["amount"] ?? "360") ?? 360)
                if lower == "down" {
                    scrollDy = -mag
                } else if lower == "up" {
                    scrollDy = mag
                } else if lower == "right" {
                    scrollDx = -mag
                    if flags["dy"] == nil { scrollDy = 0 }
                } else if lower == "left" {
                    scrollDx = mag
                    if flags["dy"] == nil { scrollDy = 0 }
                } else if targetRef == nil {
                    targetRef = firstPos
                }
            }
            return IPCRequest(
                command: "scroll",
                target: targetRef,
                x: Double(flags["x"] ?? ""),
                y: Double(flags["y"] ?? ""),
                dx: scrollDx,
                dy: scrollDy,
                text: flags["to"],
                focus: boolFlags.contains("focus") || flags["focus"] == "true",
                snapshotId: flags["snapshot-id"]
            )

        case "drag":
            var fromRef: String? = flags["from"]
            var toRef: String? = flags["to"]
            var fx = Double(flags["from-x"] ?? "")
            var fy = Double(flags["from-y"] ?? "")
            var tx = Double(flags["to-x"] ?? "")
            var ty = Double(flags["to-y"] ?? "")

            if let f = fromRef, f.contains(",") {
                let parts = f.split(separator: ",").compactMap { Double($0) }
                if parts.count == 2 { fx = parts[0]; fy = parts[1]; fromRef = nil }
            }
            if let t = toRef, t.contains(",") {
                let parts = t.split(separator: ",").compactMap { Double($0) }
                if parts.count == 2 { tx = parts[0]; ty = parts[1]; toRef = nil }
            }
            return IPCRequest(
                command: "drag",
                target: fromRef,
                toTarget: toRef,
                x: fx,
                y: fy,
                toX: tx,
                toY: ty,
                focus: boolFlags.contains("focus") || flags["focus"] == "true",
                snapshotId: flags["snapshot-id"],
                timeout: Double(flags["duration"] ?? "0.3")
            )

        case "wait":
            return IPCRequest(
                command: "wait",
                text: flags["text"] ?? positional.first,
                timeout: Double(flags["timeout"] ?? flags["seconds"] ?? "3.0")
            )

        default:
            return IPCRequest(
                command: command,
                agentName: flags["agent"],
                modelName: flags["model"]
            )
        }
        }()
        if req.agentName == nil { req.agentName = flags["agent"] }
        if req.modelName == nil { req.modelName = flags["model"] }
        if req.sessionId == nil { req.sessionId = flags["session-id"] }
        return req
    }

    static func renderHumanReadable(_ resp: IPCResponse, compact: Bool = false) {
        if !resp.ok {
            if let refusal = resp.refusal ?? resp.error?.refusal {
                print("🚫 [refused: \(refusal.refusalCode.rawValue)] \(refusal.reason)")
                print("💡 Suggestion: \(refusal.suggestion)")
            } else if let err = resp.error {
                print("❌ [\(err.code.rawValue)] \(err.message)")
                print("💡 Recovery Hint: \(err.recoveryHint)")
            } else {
                print("❌ Operation failed.")
            }
            if let report = resp.batchReport {
                print("   Batch: preflight=\(report.preflightPassed) executed=\(report.executedSteps)/\(report.totalSteps) skipped=\(report.skippedSteps) halt=\(report.haltReason ?? "-") @\(report.haltedAtStepIndex.map(String.init) ?? "-")")
            }
            if let diff = resp.snapshotDiff {
                print(diff.formatCompact())
            }
            return
        }

        if let st = resp.status {
            print("╔══════════════════════════════════════════════════════════════╗")
            print("║                  ComputerUseX (cux) Status                   ║")
            print("╠══════════════════════════════════════════════════════════════╣")
            print("║ Accessibility Permission : \(st.accessibilityGranted ? "✅ Granted" : "⚠️  Not Granted (Required for AX/Click)")")
            print("║ Screen Record Permission : \(st.screenRecordingGranted ? "✅ Granted" : "⚠️  Not Granted (Required for OCR/SoM)")")
            print("║ MenuBar HUD Daemon       : \(st.daemonConnected ? "🟢 Connected (\(st.socketPath))" : "⚪ Standalone Mode (App not running)")")
            print("║ Active Application       : \(st.activeApp ?? "None")")
            print("║ Screen Logical Bounds    : \(Int(st.screenBounds.width))×\(Int(st.screenBounds.height)) @\(Int(st.scaleFactor))x")
            print("║ Current Mouse Position   : (\(Int(st.mouseLocation.x)), \(Int(st.mouseLocation.y)))")
            if let op = st.activeOperator {
                let modelLabel = op.modelName.isEmpty ? "" : " [\(op.modelName)]"
                print("║ Current Operator Agent   : 🤖 \(op.agentName)\(modelLabel)")
            }
            if let mode = st.pipLayoutMode {
                let w = Int(st.pipWindowWidth ?? OCUSecurityConfig.defaultPiPWindowWidth)
                print("║ Mini PiP Layout & Width  : \(mode.rawValue) (\(mode.displayName)) · \(w)pt")
            }
            if let locked = st.screenLocked {
                print("║ Screen Lock State        : \(locked ? "🔒 Locked" : "🔓 Unlocked (Active Session)")")
            }
            print("║ Kill Switch (Opt+Esc)    : \(st.killSwitchTripped ? "🛑 Tripped (Run 'cux reset')" : "🟢 Armed & Safe")")
            print("╚══════════════════════════════════════════════════════════════╝")
        }

        if let cfg = resp.config {
            print("⚙️  ComputerUseX Config (\(AuditAndSecurityGuard.shared.configFileURL.path)):")
            print("   • pip_layout_mode  : \(cfg.pipLayoutMode.rawValue) (\(cfg.pipLayoutMode.displayName))")
            print("   • pip_window_width : \(Int(cfg.pipWindowWidth))pt")
            return
        }

        if let bills = resp.bills, !bills.isEmpty {
            print("🧾 Recent ComputerUseX Session Bills (\(bills.count)):")
            for b in bills {
                print(" • [#\(b.billId)] \(b.endTime) | 🤖 \(b.agentName) (\(b.modelName)) | ⏱️ \(b.formattedDurationCompact) | 📊 \(b.totalTokens) tok | 💵 $\(String(format: "%.5f", b.costUSD))")
            }
            if let latest = resp.bill {
                print("")
                print(latest.formatReceiptText())
            }
        } else if let bill = resp.bill {
            print(bill.formatReceiptText())
        }

        if let grant = resp.browserGrant {
            print("🔐 Browser Debug Grant [\(grant.state.rawValue)] authorized=\(grant.authorized) | \(grant.message)")
        }

        if let apps = resp.apps {
            print("Running GUI Applications (\(apps.count)):")
            for app in apps {
                let marker = app.isActive ? "★" : " "
                print(" \(marker) [PID \(app.pid)] \(app.name) (\(app.bundleId ?? "-")) — \(app.windows.count) window(s)")
                for win in app.windows.prefix(3) {
                    let title = win.title.isEmpty ? "(Untitled)" : win.title
                    print("      └─ #\(win.windowId) \"\(title)\" [\(Int(win.frame.x)),\(Int(win.frame.y)) \(Int(win.frame.width))×\(Int(win.frame.height))]")
                }
            }
        }

        if let report = resp.batchReport {
            print("📦 Batch Report: executed=\(report.executedSteps)/\(report.totalSteps), skipped=\(report.skippedSteps), preflight=\(report.preflightPassed), elapsed=\(report.elapsedMs)ms")
            if let diff = resp.snapshotDiff ?? report.trailingDiff {
                print(diff.formatCompact())
            }
            return
        }

        if let diff = resp.snapshotDiff {
            print(diff.formatCompact())
        } else if let snap = resp.snapshot {
            if compact {
                print(snap.formatCompact())
            } else {
                print("📸 Snapshot [\(snap.snapshotId)] — App: \(snap.activeApp) (PID \(snap.activePid)) | Window: \(snap.windowTitle ?? "-")")
                print("   Elements: \(snap.elements.count) total (AX: \(snap.axCount), Vision OCR: \(snap.ocrCount))")
                if let somPath = snap.annotatedScreenshotPath {
                    print("   SoM Annotated Image: \(somPath)")
                } else if let rawPath = snap.screenshotPath {
                    print("   Screenshot Image: \(rawPath)")
                }
                print("────────────────────────────────────────────────────────────────────────")
                for el in snap.elements {
                    let tag = el.ref.padding(toLength: 5, withPad: " ", startingAt: 0)
                    let src = el.source.rawValue.uppercased().padding(toLength: 3, withPad: " ", startingAt: 0)
                    let role = el.role.padding(toLength: 12, withPad: " ", startingAt: 0)
                    let coords = "(\(Int(el.centerPoint.x)),\(Int(el.centerPoint.y)))".padding(toLength: 11, withPad: " ", startingAt: 0)
                    let valSuffix = (el.value != nil && !el.value!.isEmpty && el.value != el.label) ? " = \"\(el.value!)\"" : ""
                    print(" \(tag) [\(src)] \(role) \(coords) \"\(el.label)\"\(valSuffix)")
                }
            }
        }

        if let insights = resp.insights {
            print(insights.formatReadableReport())
            return
        }

        if let outcome = resp.outcome {
            let ptStr = outcome.point.map { " @ (\($0.x), \($0.y))" } ?? ""
            let verifyStr = outcome.verificationStatus.map { " [\($0.rawValue)]" } ?? ""
            print("✅ [\(outcome.action)]\(verifyStr) \(outcome.targetDescription)\(ptStr) (\(outcome.elapsedMs)ms)")
            if let details = outcome.details {
                print("   Details: \(details)")
            }
            if let vr = outcome.verificationReason {
                print("   Verification: \(vr)")
            }
        }
    }

    static func runDoctor(jsonOutput: Bool) {
        let st = {
            if UnixSocketIPC.isDaemonReachable(),
               let resp = try? UnixSocketIPC.sendRequest(IPCRequest(command: "status")),
               let daemonSt = resp.status {
                return daemonSt
            }
            return PermissionManager.shared.currentStatus(
                daemonConnected: UnixSocketIPC.isDaemonReachable(),
                socketPath: UnixSocketIPC.defaultSocketPath
            )
        }()
        let toolsCount = MCPServer.toolDefinitions().count
        let appsCount = AppWorkspaceController.shared.listRunningApps().count

        if jsonOutput {
            let dict: [String: Any] = [
                "version": version,
                "accessibilityGranted": st.accessibilityGranted,
                "screenRecordingGranted": st.screenRecordingGranted,
                "daemonConnected": st.daemonConnected,
                "runningAppsCount": appsCount,
                "mcpToolsRegistered": toolsCount,
                "screenBounds": [
                    "width": st.screenBounds.width,
                    "height": st.screenBounds.height,
                    "scaleFactor": st.scaleFactor
                ]
            ]
            if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: data, encoding: .utf8) {
                print(str)
            }
            return
        }

        print("🩺 ComputerUseX (cux) v\(version) System Diagnostics")
        print("────────────────────────────────────────────────────────")
        print("1. [Permissions]")
        print("   • Accessibility (AXUIElement & CGEvent): \(st.accessibilityGranted ? "✅ Ready" : "⚠️  Not Granted (Open System Settings > Privacy > Accessibility)")")
        print("   • Screen Recording (OCR & SoM Capture) : \(st.screenRecordingGranted ? "✅ Ready" : "⚠️  Not Granted (Open System Settings > Privacy > Screen Recording)")")
        let installedBundle = UnixSocketIPC.resolveDaemonAppBundleURL()
        let daemonStatusText: String = {
            if st.daemonConnected {
                return "✅ Connected (\(st.socketPath))"
            }
            if let appURL = installedBundle {
                return "ℹ️  Not running (will auto-launch \(appURL.lastPathComponent) in background on next action)"
            }
            return "ℹ️  Not running (CLI/MCP will execute directly in standalone mode)"
        }()
        print("2. [Visual HUD Daemon]")
        print("   • ComputerUseX.app IPC Socket          : \(daemonStatusText)")
        print("3. [Display & Workspace]")
        print("   • Main Display                         : \(Int(st.screenBounds.width))×\(Int(st.screenBounds.height)) logical pts (@\(Int(st.scaleFactor))x Retina)")
        print("   • Active GUI Applications              : \(appsCount) apps detected (frontmost: \(st.activeApp ?? "None"))")
        print("4. [MCP Server Readiness]")
        print("   • Registered MCP Tools                 : ✅ \(toolsCount) tools ready (`cux mcp`)")
        print("────────────────────────────────────────────────────────")
    }

    static func printHelp() {
        print("""
        ComputerUseX (cux) v\(version) — Product-Grade Desktop Computer Use CLI & MCP Server

        USAGE:
          cux <command> [options]

        CORE COMMANDS:
          status                              Show permissions, HUD daemon status, screen & cursor info
          doctor                              Run full diagnostic check on permissions, OCR, and MCP readiness
          apps [--focus <app>] [--launch <app>] [--resize x,y,w,h | --x <num> --y <num> --width <num> --height <num>]
                                              List running GUI apps & windows, or background move/resize/launch an app
          config [--pip-layout <stacked|tabbed|grid2x2>] [--pip-width <220..480>]
                                              View or update persistent multi-agent Mini PiP layout mode and window width
          snapshot [--app <name>] [--window-id <id>] [--window-title <str>] [--focus] [--compact] [--som] [--diff | --since <latest|id>]
                                              Scan UI via AX Tree + Vision OCR (assigns monotonic sN IDs & @e1..@eN refs; --since returns incremental diff)
          query [<text>] [--app <name>] [--role <role>] [--window-title <str>] [--compact]
                                              Targeted fast lookup for matching UI elements without full dump
          click <sN:@eX|@eX|label|X Y> [--snapshot-id <id>] [--nav-epoch <N>] [--dx <num>] [--dy <num>] [--right] [--double] [--ax-native] [--confirm] [--focus]
          click --x <num> --y <num>           Smoothly move cursor with HUD ripple and click target (refuses occluded/off-Space without --focus)
          move <sN:@eX|@eX> [--snapshot-id <id>] [--dx <num>] [--dy <num>] | --x <num> --y <num> [--focus]
                                              Glide cursor along a cubic Bézier curve to target
          type [<sN:@eX|@eX>] [--snapshot-id <id>] [--nav-epoch <N>] [--dx <num>] [--dy <num>] [--x <num> --y <num>] <text> [--clear] [--submit] [--focus]
                                               Focus optional @eX (or offset/coords) and type text safely
          type <sN:@eX|@eX> <text> --clear --require-focus
                                               Verify native field focus and value without submitting
          upload-file <path> [--app <name>] [--focus]
                                              Select and submit a file path in NSOpenPanel (requires --focus)
          secondary-action <sN:@eX|@eX> [--snapshot-id <id>] [--action <AXShowMenu|AXIncrement|AXDecrement>]
                                              Invoke native AX secondary actions on an element
          browser <tabs|navigate|eval|click|dom|debug|status|grant|revoke|auth-status> [arg] [--app <browser>] [--ttl <30m>] [--nav-epoch <N>] [--require-cdp]
                                              Background browser bridge: Chromium 144+ DevToolsActivePort + legacy 9222 CDP + AppleScript fallback.
                                              Requires TTL grant ('browser grant --ttl 30m') when CDP endpoint is active; nav_epoch guards against navigation races.
          sandbox <status|park|restore> [<app>]
                                              Park/restore background windows in Ghost Space sandbox
          bill [--finish] [--show]            View or finalize current session bill (Agent, Model, Time, Tokens, $ USD)
          bills [--limit <N>]                 List historical ComputerUse usage bills
          allow-app <app> / block-app <app>   Manage per-app security allowlist & blocklist
          batch "<cmd1>" "<cmd2>" [...] [--focus] [--confirm] [--snapshot-id <id>] [--stop-on-noop] [--max-steps <N>] [--no-trailing-diff]
                                              Preflight-validated batch with mid-batch circuit breaker and single trailing incremental diff
          press <shortcut> [--focus]          Press key or combo (focus-stealing combos like cmd+l / cmd+shift+g refused without --focus)
          scroll --dy <pixels> [--dx <pixels>] [--target <sN:@eX|@eX>] [--snapshot-id <id>] [--focus]
                                              Smooth pixel scrolling (refuses occluded/off-Space without --focus)
          drag --from <sN:@e1|@e1|x,y> --to <sN:@e2|@e2|x,y> [--snapshot-id <id>] [--focus]
                                              Drag between two elements/points (AX titlebar move in background; non-titlebar requires --focus)
          wait [--text <query>] [--timeout <sec>]
                                              Wait for text to appear on screen or pause for N seconds
          install-mcp [all|claude|codex|gemini|cursor|windsurf|openclaw|opencode|pi|minimax|harness]
                                              One-click register ComputerUseX MCP & Skills into AI agents
          audit [--limit <N>]                 View recent structured security & action audit log entries
          insights [--app <name>] [--limit <N>]
                                              Generate periodic UI continuity & learned-path optimization report
          hud-demo                            Run interactive visual HUD trajectory & ripple showcase
          reset                               Reset Option+Escape emergency Kill Switch
          mcp                                 Start standard Model Context Protocol (MCP) stdio server

        GLOBAL FLAGS:
          --agent <name>                      Operator Agent name (normalized; e.g. dsh, Antigravity, Codex)
          --model <name>                      Operator LLM model name
          --session-id <id>                   Explicit session ID for concurrent multi-Agent isolation
          --json                              Output structured JSON response
          -h, --help                          Show this help message
          -v, --version                       Show version
        """)
    }
}

OCUCLI.main()
