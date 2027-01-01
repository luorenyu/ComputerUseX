import Foundation

public final class MCPServer: @unchecked Sendable {
    public static let shared = MCPServer()
    public static let serverName = "computer-use-x"
    public static let serverVersion = "1.2.0"

    private init() {}

    public func runStdioLoop() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if let responseLine = handleJSONRPCLine(trimmed) {
                FileHandle.standardOutput.write(Data((responseLine + "\n").utf8))
            }
        }
    }

    public func handleJSONRPCLine(_ line: String) -> String? {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": NSNull(),
                "error": [
                    "code": -32700,
                    "message": "Parse error"
                ]
            ])
        }

        let method = json["method"] as? String ?? ""
        let id = json["id"]
        let params = json["params"] as? [String: Any] ?? [:]

        // Notifications (no id) do not require a response
        if id == nil || method.hasPrefix("notifications/") {
            return nil
        }

        switch method {
        case "initialize":
            let clientProtocol = params["protocolVersion"] as? String ?? "2024-11-05"
            if let clientInfo = params["clientInfo"] as? [String: Any],
               let clientName = clientInfo["name"] as? String {
                SessionBillingManager.shared.registerMCPClient(name: clientName)
            }
            return makeResultResponse(id: id, result: [
                "protocolVersion": clientProtocol,
                "capabilities": [
                    "tools": [
                        "listChanged": false
                    ]
                ],
                "serverInfo": [
                    "name": Self.serverName,
                    "version": Self.serverVersion
                ]
            ])

        case "ping":
            return makeResultResponse(id: id, result: [:])

        case "tools/list":
            return makeResultResponse(id: id, result: [
                "tools": Self.toolDefinitions()
            ])

        case "tools/call":
            guard let toolName = params["name"] as? String else {
                return makeErrorResponse(id: id, code: -32602, message: "Missing tool name")
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            let toolResult = dispatchToolCall(name: toolName, arguments: args)
            return makeResultResponse(id: id, result: toolResult)

        default:
            return makeErrorResponse(id: id, code: -32601, message: "Method not found: \(method)")
        }
    }

    private func dispatchToolCall(name: String, arguments: [String: Any]) -> [String: Any] {
        let req = buildIPCRequest(for: name, arguments: arguments)
        let resp = UnixSocketIPC.executeRoutingThroughDaemonIfAvailable(req)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        if !resp.ok {
            var payload: [String: Any] = [:]
            if let err = resp.error {
                payload["code"] = err.code.rawValue
                payload["message"] = err.message
                payload["recoveryHint"] = err.recoveryHint
                if let rc = err.refusalCode {
                    payload["refusal_code"] = rc.rawValue
                    payload["verification_status"] = ActionVerificationStatus.refused.rawValue
                }
            } else {
                payload["message"] = "Unknown error"
            }
            if let refusal = resp.refusal ?? resp.error?.refusal,
               let rData = try? JSONEncoder().encode(refusal),
               let rObj = try? JSONSerialization.jsonObject(with: rData) {
                payload["refusal"] = rObj
                if payload["refusal_code"] == nil {
                    payload["refusal_code"] = refusal.refusalCode.rawValue
                    payload["verification_status"] = ActionVerificationStatus.refused.rawValue
                }
            }
            if let out = resp.outcome,
               let oData = try? JSONEncoder().encode(out),
               let oObj = try? JSONSerialization.jsonObject(with: oData) {
                payload["outcome"] = oObj
            }
            if let report = resp.batchReport,
               let bData = try? JSONEncoder().encode(report),
               let bObj = try? JSONSerialization.jsonObject(with: bData) {
                payload["batch_report"] = bObj
            }
            if let diff = resp.snapshotDiff {
                payload["trailing_diff_compact"] = diff.formatCompact()
            }
            let errText: String
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
               let text = String(data: data, encoding: .utf8) {
                errText = text
            } else {
                errText = (try? String(data: encoder.encode(resp.error), encoding: .utf8)) ?? "Unknown error"
            }
            return [
                "isError": true,
                "content": [
                    [
                        "type": "text",
                        "text": errText
                    ]
                ]
            ]
        }

        var contentBlocks: [[String: Any]] = []

        if let report = resp.batchReport {
            var batchPayload: [String: Any] = [:]
            if let bData = try? JSONEncoder().encode(report),
               let bObj = try? JSONSerialization.jsonObject(with: bData) as? [String: Any] {
                batchPayload = bObj
            }
            if let strData = try? JSONSerialization.data(withJSONObject: batchPayload, options: [.prettyPrinted, .sortedKeys]),
               let str = String(data: strData, encoding: .utf8) {
                contentBlocks.append(["type": "text", "text": str])
            }
            if let diff = resp.snapshotDiff ?? report.trailingDiff {
                contentBlocks.append(["type": "text", "text": diff.formatCompact()])
            }
        } else if let diff = resp.snapshotDiff, req.since != nil {
            contentBlocks.append([
                "type": "text",
                "text": diff.formatCompact()
            ])
        } else if let snap = resp.snapshot {
            let useCompact = req.compact ?? true
            if useCompact {
                contentBlocks.append([
                    "type": "text",
                    "text": snap.formatCompact()
                ])
            } else {
                var copyWithoutBase64 = snap
                copyWithoutBase64.imageBase64 = nil
                if let textData = try? encoder.encode(copyWithoutBase64),
                   let textStr = String(data: textData, encoding: .utf8) {
                    contentBlocks.append([
                        "type": "text",
                        "text": textStr
                    ])
                }
            }
            if let b64 = snap.imageBase64, !b64.isEmpty {
                contentBlocks.append([
                    "type": "image",
                    "data": b64,
                    "mimeType": "image/png"
                ])
            }
        } else if let streaming = resp.streaming,
                  let data = try? encoder.encode(streaming),
                  let str = String(data: data, encoding: .utf8) {
            contentBlocks.append(["type": "text", "text": str])
        } else if let status = resp.status,
                  let data = try? encoder.encode(status),
                  let str = String(data: data, encoding: .utf8) {
            contentBlocks.append(["type": "text", "text": str])
        } else if let apps = resp.apps,
                  let data = try? encoder.encode(apps),
                  let str = String(data: data, encoding: .utf8) {
            contentBlocks.append(["type": "text", "text": str])
        } else if let grant = resp.browserGrant,
                  let data = try? encoder.encode(grant),
                  let str = String(data: data, encoding: .utf8) {
            contentBlocks.append(["type": "text", "text": str])
        } else if let bill = resp.bill {
            contentBlocks.append(["type": "text", "text": bill.formatReceiptText()])
        } else if let outcome = resp.outcome,
                  let data = try? encoder.encode(outcome),
                  let str = String(data: data, encoding: .utf8) {
            contentBlocks.append(["type": "text", "text": str])
        } else {
            contentBlocks.append(["type": "text", "text": "{\"ok\": true}"])
        }

        return [
            "isError": false,
            "content": contentBlocks
        ]
    }

    internal func buildIPCRequest(for toolName: String, arguments: [String: Any]) -> IPCRequest {
        var req = buildCoreIPCRequest(for: toolName, arguments: arguments)
        if req.agentName == nil, let a = (arguments["agent"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
            req.agentName = SessionBillingManager.normalizeAgentDisplayName(a)
        } else if let existing = req.agentName, !existing.isEmpty {
            req.agentName = SessionBillingManager.normalizeAgentDisplayName(existing)
        }
        if req.modelName == nil, let m = (arguments["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !m.isEmpty {
            req.modelName = m
        }
        if req.sessionId == nil, let s = (arguments["session_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            req.sessionId = s
        }
        if var innerSteps = req.steps, !innerSteps.isEmpty {
            for idx in innerSteps.indices {
                if let stepAgent = innerSteps[idx].agentName, !stepAgent.isEmpty {
                    innerSteps[idx].agentName = SessionBillingManager.normalizeAgentDisplayName(stepAgent)
                } else {
                    innerSteps[idx].agentName = req.agentName
                }
                if innerSteps[idx].modelName == nil || innerSteps[idx].modelName?.isEmpty == true {
                    innerSteps[idx].modelName = req.modelName
                }
                if innerSteps[idx].sessionId == nil {
                    innerSteps[idx].sessionId = req.sessionId
                }
            }
            req.steps = innerSteps
        }
        return req
    }

    private func buildCoreIPCRequest(for toolName: String, arguments: [String: Any]) -> IPCRequest {
        let normalized = toolName.replacingOccurrences(of: "ocu_", with: "cux_")
        switch normalized {
        case "cux_status":
            return IPCRequest(command: "status")
        case "cux_stream_start":
            return IPCRequest(command: "stream_start", windowOnly: arguments["window_only"] as? Bool ?? true, timeout: doubleVal(arguments["interval"]))
        case "cux_stream_stop":
            return IPCRequest(command: "stream_stop")
        case "cux_stream_status":
            return IPCRequest(command: "stream_status")
        case "cux_apps":
            return IPCRequest(
                command: "apps",
                app: arguments["app"] as? String,
                x: doubleVal(arguments["x"]),
                y: doubleVal(arguments["y"]),
                width: doubleVal(arguments["width"]),
                height: doubleVal(arguments["height"]),
                launch: arguments["launch"] as? Bool ?? true,
                focus: arguments["focus"] as? Bool ?? false,
                outputPath: arguments["path"] as? String
            )
        case "cux_snapshot":
            let winID = intVal(arguments["window_id"]).map { UInt32($0) }
            return IPCRequest(
                command: "snapshot",
                app: arguments["app"] as? String,
                windowID: winID,
                windowTitle: arguments["window_title"] as? String,
                ocr: arguments["ocr"] as? Bool ?? true,
                som: arguments["som"] as? Bool ?? false,
                focus: arguments["focus"] as? Bool ?? false,
                compact: arguments["compact"] as? Bool ?? true,
                windowOnly: arguments["window_only"] as? Bool ?? true,
                dedupImage: arguments["dedup_image"] as? Bool ?? true,
                dom: arguments["dom"] as? Bool,
                since: arguments["since"] as? String,
                outputPath: arguments["output"] as? String,
                agentName: arguments["agent"] as? String,
                modelName: arguments["model"] as? String
            )
        case "cux_browser":
            let parsedTTL: Int? = intVal(arguments["ttl_seconds"]) ?? (arguments["ttl"] as? String).flatMap { BrowserDebugGrantManager.parseTTLSeconds($0) }
            return IPCRequest(
                command: "browser",
                app: arguments["browser"] as? String,
                windowTitle: arguments["tab_filter"] as? String,
                role: arguments["action"] as? String ?? "tabs",
                target: arguments["selector"] as? String,
                text: (arguments["url"] as? String) ?? (arguments["js"] as? String) ?? (arguments["selector"] as? String) ?? (arguments["ttl"] as? String),
                launch: arguments["new_tab"] as? Bool ?? true,
                expectedNavEpoch: intVal(arguments["nav_epoch"]),
                ttlSeconds: parsedTTL,
                requireCDP: arguments["require_cdp"] as? Bool
            )
        case "cux_sandbox":
            return IPCRequest(
                command: "sandbox",
                app: arguments["app"] as? String,
                role: arguments["action"] as? String ?? "status"
            )
        case "cux_bill":
            return IPCRequest(
                command: "bill",
                submit: arguments["finish"] as? Bool ?? false,
                focus: arguments["show_popup"] as? Bool ?? true,
                agentName: arguments["agent"] as? String,
                modelName: arguments["model"] as? String
            )
        case "cux_query":
            let winID = intVal(arguments["window_id"]).map { UInt32($0) }
            return IPCRequest(
                command: "query",
                app: arguments["app"] as? String,
                windowID: winID,
                windowTitle: arguments["window_title"] as? String,
                role: arguments["role"] as? String,
                text: arguments["text"] as? String,
                ocr: arguments["ocr"] as? Bool ?? true,
                compact: arguments["compact"] as? Bool ?? true
            )
        case "cux_upload_file":
            return IPCRequest(
                command: "upload_file",
                app: arguments["app"] as? String,
                text: arguments["path"] as? String ?? "",
                focus: arguments["focus"] as? Bool ?? false,
                outputPath: arguments["path"] as? String
            )
        case "cux_secondary_action":
            return IPCRequest(
                command: "secondary_action",
                target: arguments["target"] as? String,
                text: arguments["action"] as? String ?? "AXShowMenu",
                snapshotId: arguments["snapshot_id"] as? String
            )
        case "cux_click":
            let btnStr = (arguments["button"] as? String)?.lowercased() ?? "left"
            return IPCRequest(
                command: "click",
                target: arguments["target"] as? String,
                x: doubleVal(arguments["x"]),
                y: doubleVal(arguments["y"]),
                dx: doubleVal(arguments["dx"]),
                dy: doubleVal(arguments["dy"]),
                button: MouseButton(rawValue: btnStr) ?? .left,
                clickCount: intVal(arguments["count"]) ?? 1,
                axNative: arguments["ax_native"] as? Bool ?? false,
                focus: arguments["focus"] as? Bool ?? false,
                confirm: arguments["confirm"] as? Bool,
                snapshotId: arguments["snapshot_id"] as? String,
                expectedNavEpoch: intVal(arguments["nav_epoch"])
            )
        case "cux_move":
            return IPCRequest(
                command: "move",
                target: arguments["target"] as? String,
                x: doubleVal(arguments["x"]),
                y: doubleVal(arguments["y"]),
                dx: doubleVal(arguments["dx"]),
                dy: doubleVal(arguments["dy"]),
                focus: arguments["focus"] as? Bool ?? false,
                snapshotId: arguments["snapshot_id"] as? String
            )
        case "cux_type":
            return IPCRequest(
                // An older daemon must reject verified input rather than silently treating it as unverified typing.
                command: arguments["require_focus"] as? Bool == true ? "type_verified" : "type",
                target: arguments["target"] as? String,
                x: doubleVal(arguments["x"]),
                y: doubleVal(arguments["y"]),
                dx: doubleVal(arguments["dx"]),
                dy: doubleVal(arguments["dy"]),
                text: arguments["text"] as? String ?? "",
                submit: arguments["submit"] as? Bool ?? false,
                clearFirst: arguments["clear"] as? Bool ?? false,
                focus: arguments["focus"] as? Bool ?? false,
                force: arguments["force"] as? Bool,
                snapshotId: arguments["snapshot_id"] as? String,
                expectedNavEpoch: intVal(arguments["nav_epoch"]),
                outputPath: (arguments["image"] as? String) ?? (arguments["file"] as? String)
            )
        case "cux_batch":
            let rawSteps = arguments["steps"] as? [[String: Any]] ?? []
            let parsedSteps = rawSteps.map { stepDict -> IPCRequest in
                let rawCmd = (stepDict["command"] as? String) ?? (stepDict["tool"] as? String) ?? "click"
                let stripped = rawCmd.replacingOccurrences(of: "cux_", with: "").replacingOccurrences(of: "ocu_", with: "")
                return buildIPCRequest(for: "cux_\(stripped)", arguments: stepDict)
            }
            let anyCompact = (arguments["compact"] as? Bool ?? false) || parsedSteps.contains(where: { $0.compact == true })
            return IPCRequest(
                command: "batch",
                focus: arguments["focus"] as? Bool,
                compact: anyCompact,
                confirm: arguments["confirm"] as? Bool,
                snapshotId: arguments["snapshot_id"] as? String,
                stopOnNoop: arguments["stop_on_noop"] as? Bool,
                maxSteps: intVal(arguments["max_steps"]),
                trailingDiff: arguments["trailing_diff"] as? Bool ?? true,
                steps: parsedSteps
            )
        case "cux_press":
            return IPCRequest(
                command: "press",
                keys: arguments["keys"] as? String ?? "",
                focus: arguments["focus"] as? Bool ?? false
            )
        case "cux_scroll":
            return IPCRequest(
                command: "scroll",
                target: arguments["target"] as? String,
                x: doubleVal(arguments["x"]),
                y: doubleVal(arguments["y"]),
                dx: doubleVal(arguments["dx"]) ?? 0,
                dy: doubleVal(arguments["dy"]) ?? -240,
                text: arguments["to"] as? String,
                focus: arguments["focus"] as? Bool ?? false,
                snapshotId: arguments["snapshot_id"] as? String
            )
        case "cux_drag":
            return IPCRequest(
                command: "drag",
                target: arguments["from"] as? String,
                toTarget: arguments["to"] as? String,
                x: doubleVal(arguments["from_x"]),
                y: doubleVal(arguments["from_y"]),
                toX: doubleVal(arguments["to_x"]),
                toY: doubleVal(arguments["to_y"]),
                focus: arguments["focus"] as? Bool ?? false,
                snapshotId: arguments["snapshot_id"] as? String,
                timeout: doubleVal(arguments["duration"])
            )
        case "cux_wait":
            return IPCRequest(
                command: "wait",
                text: arguments["text"] as? String,
                timeout: doubleVal(arguments["timeout"]) ?? 3.0
            )
        default:
            return IPCRequest(command: toolName)
        }
    }

    private func doubleVal(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let i = any as? Int { return Double(i) }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s) }
        return nil
    }

    private func intVal(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let d = any as? Double { return Int(d) }
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String { return Int(s) }
        return nil
    }

    private func makeResultResponse(id: Any?, result: [String: Any]) -> String? {
        encodeJSON([
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "result": result
        ])
    }

    private func makeErrorResponse(id: Any?, code: Int, message: String) -> String? {
        encodeJSON([
            "jsonrpc": "2.0",
            "id": id ?? NSNull(),
            "error": [
                "code": code,
                "message": message
            ]
        ])
    }

    private func encodeJSON(_ dict: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: []) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    public static func toolDefinitions() -> [[String: Any]] {
        [
            [
                "name": "cux_status",
                "description": "Check macOS Accessibility & Screen Recording permissions, daemon HUD connection status, screen bounds, and active app.",
                "inputSchema": [
                    "type": "object",
                    "properties": [:] as [String: Any]
                ]
            ],
            [
                "name": "cux_stream_start",
                "description": "Start continuous in-memory desktop frame capture for real-time Computer Use verification.",
                "inputSchema": ["type": "object", "properties": [
                    "interval": ["type": "number", "description": "Capture interval in seconds (minimum 0.033)."],
                    "window_only": ["type": "boolean", "description": "Capture the target window when available." ]
                ]]
            ],
            [
                "name": "cux_stream_stop",
                "description": "Stop continuous desktop frame capture and clear the in-memory frame buffer.",
                "inputSchema": ["type": "object", "properties": [:] as [String: Any]]
            ],
            [
                "name": "cux_stream_status",
                "description": "Get the current continuous desktop frame stream state and buffer status.",
                "inputSchema": ["type": "object", "properties": [:] as [String: Any]]
            ],
            [
                "name": "cux_apps",
                "description": "List running macOS GUI apps and their windows, pin/launch/resize a specific app in the background without stealing focus, or open a folder/file in Finder in the background (`path`). NEVER run bare shell `open <folder>` or `osascript ... activate`, which hijacks the user's foreground window.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app": ["type": "string", "description": "Optional app name or bundle ID to target or launch in background"],
                        "path": ["type": "string", "description": "Optional folder or file path to open/reveal in Finder in the background without stealing foreground focus"],
                        "launch": ["type": "boolean", "description": "Launch the app if not currently running (default: true)"],
                        "focus": ["type": "boolean", "description": "Bring the window to the foreground instead of background mode (default: false; only set true if user explicitly asked)"],
                        "x": ["type": "number", "description": "Optional window X coordinate to move/resize"],
                        "y": ["type": "number", "description": "Optional window Y coordinate to move/resize"],
                        "width": ["type": "number", "description": "Optional window width"],
                        "height": ["type": "number", "description": "Optional window height"]
                    ]
                ]
            ],
            [
                "name": "cux_snapshot",
                "description": "Inspect the active macOS application using Tri-Modal Grounding (AXUIElement tree + Apple Vision OCR + Set-of-Marks annotated screenshot). Returns interactive elements with @e1, @e2 references and exact screen coordinates.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app": ["type": "string", "description": "Optional application name to target (defaults to frontmost app)"],
                        "window_id": ["type": "integer", "description": "Optional window ID (#winID) to scope elements to a specific window"],
                        "window_title": ["type": "string", "description": "Optional window title substring to scope elements to a specific window"],
                        "focus": ["type": "boolean", "description": "Focus/activate the target app before scanning (default: false)"],
                        "window_only": ["type": "boolean", "description": "Capture and OCR only the target app's window to eliminate background desktop noise (default: true)"],
                        "compact": ["type": "boolean", "description": "Return token-compact tabular element output '@eX|src|role|x,y|label' (default: true)"],
                        "ocr": ["type": "boolean", "description": "Include Apple Vision OCR text detection for canvas/custom UI elements (default: true)"],
                        "dom": ["type": "boolean", "description": "For browser apps, read the page DOM as a text snapshot (no screenshot/OCR, default: true). Set false to force AX + OCR."],
                        "som": ["type": "boolean", "description": "Return a Set-of-Marks (SoM) annotated screenshot with @eX badges and coordinate rulers (default: false)"],
                        "since": ["type": "string", "description": "Return incremental diff relative to 'latest' or an explicit snapshot_id (e.g. 's3')"],
                        "output": ["type": "string", "description": "Optional file path to save the screenshot PNG"]
                    ]
                ]
            ],
            [
                "name": "cux_query",
                "description": "Fast, targeted query for UI elements matching a role (e.g. 'button', 'textField') and/or text substring without returning the entire window snapshot.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "app": ["type": "string", "description": "Optional application name to query"],
                        "window_id": ["type": "integer", "description": "Optional window ID filter"],
                        "window_title": ["type": "string", "description": "Optional window title substring filter"],
                        "role": ["type": "string", "description": "Optional role substring filter (e.g. 'button', 'textField', 'ocrText')"],
                        "text": ["type": "string", "description": "Optional label or value substring filter"],
                        "ocr": ["type": "boolean", "description": "Include Vision OCR elements if needed (default: true)"]
                    ]
                ]
            ],
            [
                "name": "cux_upload_file",
                "description": "Select and submit a local file path inside an open macOS NSOpenPanel / File Picker dialog using Cmd+Shift+G path navigation.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "path": ["type": "string", "description": "Absolute or ~/ file path to select in the open file dialog"],
                        "app": ["type": "string", "description": "Optional application name hosting the file dialog"],
                        "focus": ["type": "boolean", "description": "Explicitly allow bringing the file dialog to the foreground and sending Cmd+Shift+G (default: false; refused with focus_required unless true)"]
                    ],
                    "required": ["path"]
                ]
            ],
            [
                "name": "cux_secondary_action",
                "description": "Perform an Accessibility secondary action on an @eX element such as 'AXShowMenu' (context menu), 'AXIncrement', 'AXDecrement', 'AXConfirm', or 'AXCancel'.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "target": ["type": "string", "description": "Element reference like '@e1' or versioned 's3:@e1'"],
                        "action": ["type": "string", "description": "AX action name (default: 'AXShowMenu')"],
                        "snapshot_id": ["type": "string", "description": "Optional snapshot version ID to verify against before acting"]
                    ],
                    "required": ["target"]
                ]
            ],
            [
                "name": "cux_click",
                "description": "Click a UI element by reference (@e1), fuzzy label text, or screen (x, y) coordinates with optional relative offset (dx, dy), smooth Bézier cursor trajectory, and visual HUD ripple.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "target": ["type": "string", "description": "Element reference like '@e1', versioned 's3:@e1', or visible text label"],
                        "snapshot_id": ["type": "string", "description": "Optional snapshot version ID to validate target freshness (rejects stale_snapshot on mismatch)"],
                        "nav_epoch": ["type": "integer", "description": "Optional expected browser nav_epoch (rejects nav_epoch_mismatch if the page navigated)"],
                        "x": ["type": "number", "description": "Screen X coordinate (if target is not specified)"],
                        "y": ["type": "number", "description": "Screen Y coordinate (if target is not specified)"],
                        "dx": ["type": "number", "description": "Relative X offset in points from target anchor (e.g. -150 to click left of @e37)"],
                        "dy": ["type": "number", "description": "Relative Y offset in points from target anchor (e.g. -45 to click above @e37)"],
                        "button": ["type": "string", "enum": ["left", "right", "center"], "description": "Mouse button (default: left)"],
                        "count": ["type": "integer", "description": "Click count: 1 for single click, 2 for double click (default: 1)"],
                        "ax_native": ["type": "boolean", "description": "Try triggering native kAXPressAction without moving physical mouse first (default: false)"],
                        "focus": ["type": "boolean", "description": "Explicitly allow foreground activation or physical pointer fallback when target is occluded or off-Space (default: false)"],
                        "confirm": ["type": "boolean", "description": "Required to click elements whose label looks destructive/irreversible (Delete, Transfer, 删除...). Only set after the user approved that exact action."]
                    ]
                ]
            ],
            [
                "name": "cux_move",
                "description": "Smoothly move the mouse cursor to an element (@e1) or (x, y) coordinate (with optional dx, dy offset) along a human-like Bézier curve.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "target": ["type": "string", "description": "Element reference like '@e1' or label"],
                        "x": ["type": "number", "description": "Screen X coordinate"],
                        "y": ["type": "number", "description": "Screen Y coordinate"],
                        "dx": ["type": "number", "description": "Relative X offset from target"],
                        "dy": ["type": "number", "description": "Relative Y offset from target"],
                        "focus": ["type": "boolean", "description": "Explicitly allow moving the physical pointer (default: false)"]
                    ]
                ]
            ],
            [
                "name": "cux_type",
                "description": "Type text (English, Chinese, Emoji, or multi-line with Shift+Enter) and/or paste an image attachment into the focused field, a target element (@e1), a relative offset from @e1 (dx, dy), or (x, y) coordinates.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string", "description": "Text content to type (newlines automatically use Shift+Enter)"],
                        "image": ["type": "string", "description": "Optional local image file path (PNG/JPG) to paste into the input box via native Paste menu item"],
                        "target": ["type": "string", "description": "Optional element reference (@e1 or s3:@e1) to click before typing"],
                        "snapshot_id": ["type": "string", "description": "Optional snapshot version ID to validate target freshness"],
                        "nav_epoch": ["type": "integer", "description": "Optional expected browser nav_epoch (rejects nav_epoch_mismatch if the page navigated)"],
                        "x": ["type": "number", "description": "Optional X coordinate to click before typing"],
                        "y": ["type": "number", "description": "Optional Y coordinate to click before typing"],
                        "dx": ["type": "number", "description": "Optional relative X offset from target to click before typing"],
                        "dy": ["type": "number", "description": "Optional relative Y offset from target to click before typing"],
                        "clear": ["type": "boolean", "description": "Select all (Cmd+A) and delete existing text before typing (default: false)"],
                        "submit": ["type": "boolean", "description": "Press Return/Enter after typing (default: false)"],
                        "force": ["type": "boolean", "description": "Allow unverified focus when typing without a target; not for search or use with require_focus"],
                        "require_focus": ["type": "boolean", "description": "Verify that the explicit native AX field is focused, replace its value and read it back. Requires target and clear=true; no submit, image, force, or coordinate targeting. Use for search."],
                        "focus": ["type": "boolean", "description": "Explicitly allow foreground keyboard/pasteboard fallback when native AX/DOM input is unavailable (default: false)"]
                    ]
                ]
            ],
            [
                "name": "cux_batch",
                "description": "Execute a sequence of UI actions with whole-batch preflight validation (schema, refs, snapshot version, confirm gate, focus-stealing guard), mid-batch circuit breaker (failure, refusal, modal/sheet/window switch, optional stop_on_noop), and a single trailing incremental snapshot diff receipt.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "steps": [
                            "type": "array",
                            "description": "Ordered list of action step objects (e.g. [{\"command\":\"click\",\"target\":\"s1:@e22\"}, {\"command\":\"type\",\"target\":\"s1:@e37\",\"text\":\"你好\",\"submit\":true}])",
                            "items": ["type": "object"]
                        ],
                        "focus": ["type": "boolean", "description": "Default focus permission inherited by steps that omit focus (default: false)"],
                        "confirm": ["type": "boolean", "description": "Default confirm flag for destructive click steps (default: false)"],
                        "snapshot_id": ["type": "string", "description": "Default snapshot version ID inherited by steps for preflight freshness validation"],
                        "stop_on_noop": ["type": "boolean", "description": "Halt batch immediately if any step completes with suspected_noop (default: false)"],
                        "max_steps": ["type": "integer", "description": "Maximum allowed step count in preflight (default: 20, hard max: 50)"],
                        "trailing_diff": ["type": "boolean", "description": "Attach a single trailing incremental snapshot diff relative to pre-batch state (default: true)"],
                        "agent": ["type": "string", "description": "Optional operator Agent name propagated to all batch steps"],
                        "model": ["type": "string", "description": "Optional LLM model name propagated to all batch steps"],
                        "session_id": ["type": "string", "description": "Optional concurrent session ID isolating snapshots, cursor, and billing"]
                    ],
                    "required": ["steps"]
                ]
            ],
            [
                "name": "cux_press",
                "description": "Press a keyboard key or shortcut combination such as 'enter', 'escape', 'tab', 'cmd+c', 'cmd+shift+p', 'opt+space'.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "keys": ["type": "string", "description": "Key or shortcut combination (e.g. 'cmd+k', 'enter')"],
                        "focus": ["type": "boolean", "description": "Explicitly allow focus-stealing/global shortcuts (e.g. cmd+l, cmd+shift+g) or off-Space delivery (default: false; refused with focus_required unless true)"]
                    ],
                    "required": ["keys"]
                ]
            ],
            [
                "name": "cux_scroll",
                "description": "Scroll by pixel delta (dx, dy) at the current position or over a target element (@e1), or jump with to=top|bottom. In browsers it uses CDP / DOM scrolling or keys sent to the browser process, so covered windows scroll too.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "dy": ["type": "number", "description": "Vertical scroll delta in pixels (negative scrolls down, positive scrolls up)"],
                        "dx": ["type": "number", "description": "Horizontal scroll delta in pixels (default: 0)"],
                        "target": ["type": "string", "description": "Optional element reference (@e1 or s3:@e1) to hover before scrolling"],
                        "snapshot_id": ["type": "string", "description": "Optional snapshot version ID to validate target freshness"],
                        "nav_epoch": ["type": "integer", "description": "Optional expected browser nav_epoch (rejects nav_epoch_mismatch if the page navigated)"],
                        "x": ["type": "number", "description": "Optional X coordinate to hover before scrolling"],
                        "y": ["type": "number", "description": "Optional Y coordinate to hover before scrolling"],
                        "to": ["type": "string", "enum": ["top", "bottom"], "description": "Jump to the top or bottom of the page/view (overrides dx/dy)"],
                        "focus": ["type": "boolean", "description": "Explicitly allow foreground/fallback scroll when target is occluded or off-Space (default: false)"]
                    ]
                ]
            ],
            [
                "name": "cux_drag",
                "description": "Smoothly drag from one element/coordinate to another element/coordinate.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "from": ["type": "string", "description": "Start element reference (@e1 or s3:@e1)"],
                        "to": ["type": "string", "description": "Destination element reference (@e2 or s3:@e2)"],
                        "snapshot_id": ["type": "string", "description": "Optional snapshot version ID to validate target freshness"],
                        "nav_epoch": ["type": "integer", "description": "Optional expected browser nav_epoch (rejects nav_epoch_mismatch if the page navigated)"],
                        "from_x": ["type": "number", "description": "Start X coordinate"],
                        "from_y": ["type": "number", "description": "Start Y coordinate"],
                        "to_x": ["type": "number", "description": "Destination X coordinate"],
                        "to_y": ["type": "number", "description": "Destination Y coordinate"],
                        "duration": ["type": "number", "description": "Drag duration in seconds (default: 0.3)"],
                        "focus": ["type": "boolean", "description": "Explicitly allow physical HID cursor drag for non-titlebar drags (default: false; refused with background_unavailable unless true)"]
                    ]
                ]
            ],
            [
                "name": "cux_wait",
                "description": "Wait for specified text/element to appear on screen (via AX + OCR polling) or wait for a fixed duration.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "text": ["type": "string", "description": "Optional text to wait for on screen"],
                        "timeout": ["type": "number", "description": "Timeout or delay in seconds (default: 3.0)"]
                    ]
                ]
            ],
            [
                "name": "cux_browser",
                "description": "Zero-focus background browser DOM/JS bridge for Google Chrome, Arc, Edge, Brave, and Safari. Supports Chromium 144+ native DevToolsActivePort discovery, legacy port 9222 CDP, AppleScript fallback (incl. Safari), TTL debug authorization grants ('grant'/'revoke'/'auth_status'), and nav_epoch race guards.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "action": ["type": "string", "enum": ["tabs", "navigate", "eval", "click", "dom", "debug", "status", "grant", "revoke", "auth_status"], "description": "Browser operation (default: tabs)"],
                        "browser": ["type": "string", "description": "Optional browser name ('Google Chrome', 'Safari', 'Arc', 'Microsoft Edge', 'Brave Browser')"],
                        "url": ["type": "string", "description": "URL for 'navigate' action"],
                        "js": ["type": "string", "description": "JavaScript code for 'eval' action"],
                        "selector": ["type": "string", "description": "CSS selector, button text, or 'dN' DOM ref for 'click' action"],
                        "tab_filter": ["type": "string", "description": "Optional tab title or URL substring to target a specific background tab"],
                        "new_tab": ["type": "boolean", "description": "Open URL in a new tab (default: true). Set false to replace the current tab."],
                        "ttl_seconds": ["type": "integer", "description": "TTL in seconds for action='grant' (default: 1800 / 30m)"],
                        "ttl": ["type": "string", "description": "Optional human-friendly TTL string for action='grant' (e.g. '30m', '1h', '90s')"],
                        "nav_epoch": ["type": "integer", "description": "Expected browser nav_epoch; rejects with nav_epoch_mismatch if the page navigated since read"],
                        "require_cdp": ["type": "boolean", "description": "Require CDP transport (refuses with browser_auth_required/browser_grant_expired if unauthorized)"]
                    ]
                ]
            ],
            [
                "name": "cux_sandbox",
                "description": "Manage the Ghost Space peripheral window sandbox ('park' moves a target app window out of the user's central workspace while keeping its GPU surface live for PiP; 'restore' returns it to its original frame; 'status' checks screen lock and parked windows).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "action": ["type": "string", "enum": ["status", "park", "restore"], "description": "Sandbox action (default: status)"],
                        "app": ["type": "string", "description": "Application name to park or restore"]
                    ]
                ]
            ],
            [
                "name": "cux_bill",
                "description": "View or finalize the current ComputerUse session usage bill (shows Operator Agent, Model, Duration, Input/Output/Vision/Saved Tokens, and Cost in USD) and optionally pop up the visual receipt card on screen.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "finish": ["type": "boolean", "description": "Finalize and close the current session bill immediately (default: false)"],
                        "show_popup": ["type": "boolean", "description": "Display the visual receipt card on the user's screen (default: true)"],
                        "agent": ["type": "string", "description": "Optional override for operator Agent name"],
                        "model": ["type": "string", "description": "Optional override for LLM Model name"]
                    ]
                ]
            ]
        ]
    }
}
