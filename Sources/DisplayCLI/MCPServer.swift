import Foundation
import DisplayCore

public struct CLIProcessResult: Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public protocol CLISubprocessExecutor {
    func execute(arguments: [String]) -> CLIProcessResult
}

public final class ProcessCLIExecutor: CLISubprocessExecutor {
    public let executableURL: URL
    public let stateDirectory: URL?

    public init(executableURL: URL, stateDirectory: URL? = nil) {
        self.executableURL = executableURL
        self.stateDirectory = stateDirectory
    }

    public func execute(arguments: [String]) -> CLIProcessResult {
        var fullArguments = arguments
        if let stateDirectory {
            fullArguments.append(contentsOf: ["--state-dir", stateDirectory.path])
        }
        let process = Process()
        process.executableURL = executableURL
        process.arguments = fullArguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return CLIProcessResult(
                exitCode: 127,
                stdout: "",
                stderr: "无法执行 CLI (\(executableURL.path))：\(error.localizedDescription)"
            )
        }

        // Read both pipes concurrently before waitUntilExit to avoid deadlocks on large outputs.
        var stdoutData = Data()
        var stderrData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.wait()
        process.waitUntilExit()

        return CLIProcessResult(
            exitCode: process.terminationStatus,
            stdout: String(data: stdoutData, encoding: .utf8) ?? "",
            stderr: String(data: stderrData, encoding: .utf8) ?? ""
        )
    }
}

public final class MCPServer {
    public static let supportedProtocolVersions = ["2025-03-26", "2024-11-05"]
    public static let defaultProtocolVersion = "2024-11-05"

    private let executor: CLISubprocessExecutor
    private let serverVersion: String

    public init(executor: CLISubprocessExecutor, serverVersion: String = MinimalDisplayCLI.fallbackVersion) {
        self.executor = executor
        self.serverVersion = serverVersion
    }

    public static func defaultCLIExecutableURL(currentExecutable: URL = MinimalDisplayCLI.defaultCLIExecutableURL()) -> URL {
        let fm = FileManager.default
        if let envPath = ProcessInfo.processInfo.environment["MINIMAL_DISPLAY_CLI"],
           !envPath.isEmpty, fm.isExecutableFile(atPath: envPath) {
            return URL(fileURLWithPath: envPath)
        }
        let dir = currentExecutable.resolvingSymlinksInPath().deletingLastPathComponent()
        for candidateName in ["minimal-display", "MinimalDisplay"] {
            let candidate = dir.appendingPathComponent(candidateName)
            if fm.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return currentExecutable
    }

    public static func runStdio(cliExecutableURL: URL = defaultCLIExecutableURL(),
                                stateDirectory: URL? = nil,
                                serverVersion: String? = nil) -> Int32 {
        let resolvedVersion = serverVersion
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? MinimalDisplayCLI.fallbackVersion
        let executor = ProcessCLIExecutor(executableURL: cliExecutableURL, stateDirectory: stateDirectory)
        let server = MCPServer(executor: executor, serverVersion: resolvedVersion)
        server.serve(input: FileHandle.standardInput, output: FileHandle.standardOutput)
        return 0
    }

    public func serve(input: FileHandle, output: FileHandle) {
        var buffer = Data()
        while true {
            let chunk = input.availableData
            if chunk.isEmpty {
                // Process any trailing message without newline on EOF.
                let trimmed = trimWhitespace(buffer)
                if !trimmed.isEmpty, let response = handleMessage(trimmed) {
                    writeLine(response, to: output)
                }
                break
            }
            buffer.append(chunk)
            while let newlineIndex = buffer.firstIndex(of: 0x0A) {
                let lineData = Data(buffer[..<newlineIndex])
                buffer.removeSubrange(...newlineIndex)
                let trimmed = trimWhitespace(lineData)
                if trimmed.isEmpty { continue }
                if let response = handleMessage(trimmed) {
                    writeLine(response, to: output)
                }
            }
        }
    }

    /// Handle a single JSON-RPC 2.0 message. Returns `nil` for notifications.
    public func handleMessage(_ data: Data) -> Data? {
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            return encodeJSON(errorResponse(id: NSNull(), code: -32700, message: "Parse error: \(error.localizedDescription)"))
        }

        guard let request = object as? [String: Any] else {
            return encodeJSON(errorResponse(id: NSNull(), code: -32600, message: "Invalid Request: expected JSON object"))
        }

        let id = request["id"]
        guard let method = request["method"] as? String else {
            guard let id else { return nil }
            return encodeJSON(errorResponse(id: id, code: -32600, message: "Invalid Request: missing method"))
        }

        // JSON-RPC notifications have no "id" and must never receive a response.
        if id == nil || method.hasPrefix("notifications/") {
            return nil
        }

        let params = request["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let requestedVersion = params["protocolVersion"] as? String
            let negotiatedVersion = requestedVersion.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }
                ?? Self.defaultProtocolVersion
            let result: [String: Any] = [
                "protocolVersion": negotiatedVersion,
                "capabilities": [
                    "tools": [
                        "listChanged": false,
                    ],
                ],
                "serverInfo": [
                    "name": "minimal-display",
                    "version": serverVersion,
                ],
                "instructions": "MinimalDisplay MCP server backed by the minimal-display CLI. Use read-only tools (get_status, list_displays, list_profiles, diagnose) to inspect state before switching virtual displays or restoring physical displays.",
            ]
            return encodeJSON(successResponse(id: id!, result: result))

        case "ping":
            return encodeJSON(successResponse(id: id!, result: [:]))

        case "tools/list":
            return encodeJSON(successResponse(id: id!, result: ["tools": Self.toolDefinitions]))

        case "tools/call":
            guard let toolName = params["name"] as? String else {
                return encodeJSON(errorResponse(id: id!, code: -32602, message: "Invalid params: missing tool name"))
            }
            let toolArgs = params["arguments"] as? [String: Any] ?? [:]
            switch buildCLIArguments(toolName: toolName, arguments: toolArgs) {
            case .unknownTool:
                return encodeJSON(errorResponse(id: id!, code: -32602, message: "Unknown tool: \(toolName)"))
            case .invalidArguments(let message):
                return encodeJSON(successResponse(id: id!, result: makeToolResult(text: message, isError: true)))
            case .arguments(let cliArgs):
                let result = executor.execute(arguments: cliArgs)
                let stdoutTrimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                let stderrTrimmed = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let isError = result.exitCode != 0
                let text: String
                if !stdoutTrimmed.isEmpty {
                    text = stdoutTrimmed
                } else if !stderrTrimmed.isEmpty {
                    text = stderrTrimmed
                } else {
                    text = isError ? "CLI exited with status \(result.exitCode)" : "{\"ok\":true}"
                }
                return encodeJSON(successResponse(id: id!, result: makeToolResult(text: text, isError: isError)))
            }

        default:
            return encodeJSON(errorResponse(id: id!, code: -32601, message: "Method not found: \(method)"))
        }
    }

    // MARK: - CLI Argument Translation

    private enum ToolArgumentResolution {
        case arguments([String])
        case invalidArguments(String)
        case unknownTool
    }

    private func buildCLIArguments(toolName: String, arguments: [String: Any]) -> ToolArgumentResolution {
        switch toolName {
        case "get_status":
            return .arguments(["status", "--json"])

        case "list_displays":
            return .arguments(["displays", "--json"])

        case "diagnose":
            return .arguments(["diagnose", "--json"])

        case "list_profiles":
            return .arguments(["profiles", "list", "--json"])

        case "add_profile":
            guard let name = stringArg("name", in: arguments) else {
                return .invalidArguments("Missing required string parameter: name")
            }
            guard let width = intArg("width", in: arguments) else {
                return .invalidArguments("Missing required integer parameter: width")
            }
            guard let height = intArg("height", in: arguments) else {
                return .invalidArguments("Missing required integer parameter: height")
            }
            var args = ["profiles", "add", "--name", name, "--width", String(width), "--height", String(height)]
            if let hiDPI = boolArg("hidpi", in: arguments) {
                args.append(hiDPI ? "--hidpi" : "--no-hidpi")
            }
            args.append("--json")
            return .arguments(args)

        case "update_profile":
            guard let target = stringArg("target", in: arguments) else {
                return .invalidArguments("Missing required string parameter: target")
            }
            var args = ["profiles", "update", target]
            var changed = false
            if let name = stringArg("name", in: arguments) {
                args.append(contentsOf: ["--name", name]); changed = true
            }
            if let width = intArg("width", in: arguments) {
                args.append(contentsOf: ["--width", String(width)]); changed = true
            }
            if let height = intArg("height", in: arguments) {
                args.append(contentsOf: ["--height", String(height)]); changed = true
            }
            if let hiDPI = boolArg("hidpi", in: arguments) {
                args.append(hiDPI ? "--hidpi" : "--no-hidpi"); changed = true
            }
            guard changed else {
                return .invalidArguments("Provide at least one field to update: name, width, height, or hidpi")
            }
            args.append("--json")
            return .arguments(args)

        case "remove_profile":
            guard let target = stringArg("target", in: arguments) else {
                return .invalidArguments("Missing required string parameter: target")
            }
            return .arguments(["profiles", "remove", target, "--json"])

        case "move_profile":
            guard let target = stringArg("target", in: arguments) else {
                return .invalidArguments("Missing required string parameter: target")
            }
            guard let direction = stringArg("direction", in: arguments)?.lowercased(),
                  direction == "up" || direction == "down" else {
                return .invalidArguments("Parameter direction must be 'up' or 'down'")
            }
            return .arguments(["profiles", "move", target, direction, "--json"])

        case "switch_display":
            let target = stringArg("target", in: arguments)
            let width = intArg("width", in: arguments)
            let height = intArg("height", in: arguments)
            let name = stringArg("name", in: arguments)
            let hiDPI = boolArg("hidpi", in: arguments)
            let launch = boolArg("launch", in: arguments) ?? false

            var args = ["switch"]
            if let target {
                if width != nil || height != nil {
                    return .invalidArguments("Provide either target OR width/height, not both")
                }
                args.append(target)
            } else if let width, let height {
                args.append(contentsOf: ["--width", String(width), "--height", String(height)])
                if let name { args.append(contentsOf: ["--name", name]) }
                if let hiDPI { args.append(hiDPI ? "--hidpi" : "--no-hidpi") }
            } else {
                return .invalidArguments("Provide either target (profile name/ID) or both width and height")
            }
            if launch { args.append("--launch") }
            args.append("--json")
            return .arguments(args)

        case "restore_displays":
            return .arguments(["restore", "--json"])

        case "launch_app":
            return .arguments(["app", "launch", "--json"])

        case "quit_app":
            return .arguments(["app", "quit", "--json"])

        default:
            return .unknownTool
        }
    }

    // MARK: - Tool Schema Definitions

    public static let toolDefinitions: [[String: Any]] = [
        [
            "name": "get_status",
            "description": "Get MinimalDisplay status, including whether the menu bar app is running, active virtual display profile, recovery guard readiness, and active physical/virtual displays.",
            "inputSchema": [
                "type": "object",
                "properties": [:] as [String: Any],
                "additionalProperties": false,
            ],
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false,
            ],
        ],
        [
            "name": "list_displays",
            "description": "List currently online and active macOS displays with ID, UUID, builtin flag, origin coordinates, resolution, pixel dimensions, and refresh rate.",
            "inputSchema": [
                "type": "object",
                "properties": [:] as [String: Any],
                "additionalProperties": false,
            ],
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false,
            ],
        ],
        [
            "name": "diagnose",
            "description": "Collect read-only MinimalDisplay system diagnostics, private API availability, hotkey/input-monitoring state, control socket status, displays, and any pending recovery record.",
            "inputSchema": [
                "type": "object",
                "properties": [:] as [String: Any],
                "additionalProperties": false,
            ],
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false,
            ],
        ],
        [
            "name": "list_profiles",
            "description": "List all saved virtual display profiles in display order, including logical resolution, HiDPI flag, framebuffer pixels, and whether each profile is active.",
            "inputSchema": [
                "type": "object",
                "properties": [:] as [String: Any],
                "additionalProperties": false,
            ],
            "annotations": [
                "readOnlyHint": true,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false,
            ],
        ],
        [
            "name": "add_profile",
            "description": "Add a new virtual display profile. Width and height are logical UI dimensions (320-8192 standard, 160-4096 with hidpi=true; framebuffer pixels double automatically when hidpi is enabled).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "name": ["type": "string", "description": "Display profile name (1-80 characters)."],
                    "width": ["type": "integer", "description": "Logical interface width in points."],
                    "height": ["type": "integer", "description": "Logical interface height in points."],
                    "hidpi": ["type": "boolean", "description": "Enable 2x HiDPI rendering (default false)."],
                ],
                "required": ["name", "width", "height"],
                "additionalProperties": false,
            ],
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": false,
                "openWorldHint": false,
            ],
        ],
        [
            "name": "update_profile",
            "description": "Update an existing virtual display profile identified by name or UUID. Changes are saved immediately and take effect next time the profile is switched to.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "target": ["type": "string", "description": "Existing profile name or UUID."],
                    "name": ["type": "string", "description": "New profile name."],
                    "width": ["type": "integer", "description": "New logical interface width."],
                    "height": ["type": "integer", "description": "New logical interface height."],
                    "hidpi": ["type": "boolean", "description": "Set HiDPI mode on or off."],
                ],
                "required": ["target"],
                "additionalProperties": false,
            ],
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false,
            ],
        ],
        [
            "name": "remove_profile",
            "description": "Delete a saved virtual display profile by name or UUID. Refuses to delete a profile that is currently active.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "target": ["type": "string", "description": "Profile name or UUID to delete."],
                ],
                "required": ["target"],
                "additionalProperties": false,
            ],
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": true,
                "idempotentHint": false,
                "openWorldHint": false,
            ],
        ],
        [
            "name": "move_profile",
            "description": "Reorder a saved virtual display profile up or down in the list and menu bar.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "target": ["type": "string", "description": "Profile name or UUID."],
                    "direction": ["type": "string", "enum": ["up", "down"], "description": "Move direction."],
                ],
                "required": ["target", "direction"],
                "additionalProperties": false,
            ],
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": false,
                "openWorldHint": false,
            ],
        ],
        [
            "name": "switch_display",
            "description": "Switch to a virtual display and disable all original physical displays. Specify either a saved profile via target (name or UUID), or an ad-hoc resolution via width and height. Requires MinimalDisplay.app running (or set launch=true to start it first).",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "target": ["type": "string", "description": "Saved profile name or UUID."],
                    "width": ["type": "integer", "description": "Ad-hoc logical width (used instead of target)."],
                    "height": ["type": "integer", "description": "Ad-hoc logical height (used instead of target)."],
                    "hidpi": ["type": "boolean", "description": "Enable 2x HiDPI for ad-hoc mode (default false)."],
                    "name": ["type": "string", "description": "Optional name for ad-hoc virtual display."],
                    "launch": ["type": "boolean", "description": "Launch MinimalDisplay.app automatically if not running (default false)."],
                ],
                "additionalProperties": false,
            ],
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": true,
                "idempotentHint": false,
                "openWorldHint": false,
            ],
        ],
        [
            "name": "restore_displays",
            "description": "Restore all original physical displays (including original modes and arrangement) and close the active virtual display.",
            "inputSchema": [
                "type": "object",
                "properties": [:] as [String: Any],
                "additionalProperties": false,
            ],
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false,
            ],
        ],
        [
            "name": "launch_app",
            "description": "Launch MinimalDisplay.app in the background and wait until its local control socket is ready.",
            "inputSchema": [
                "type": "object",
                "properties": [:] as [String: Any],
                "additionalProperties": false,
            ],
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": false,
                "idempotentHint": true,
                "openWorldHint": false,
            ],
        ],
        [
            "name": "quit_app",
            "description": "Gracefully quit MinimalDisplay.app (which automatically restores physical displays before exiting).",
            "inputSchema": [
                "type": "object",
                "properties": [:] as [String: Any],
                "additionalProperties": false,
            ],
            "annotations": [
                "readOnlyHint": false,
                "destructiveHint": true,
                "idempotentHint": true,
                "openWorldHint": false,
            ],
        ],
    ]

    // MARK: - JSON-RPC Helpers

    private func stringArg(_ key: String, in dict: [String: Any]) -> String? {
        guard let value = dict[key] as? String else { return nil }
        return value
    }

    private func intArg(_ key: String, in dict: [String: Any]) -> Int? {
        guard let number = dict[key] as? NSNumber else { return nil }
        // Distinguish JSON booleans (CFBoolean) from actual integers.
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let doubleValue = number.doubleValue
        guard doubleValue.rounded() == doubleValue else { return nil }
        return number.intValue
    }

    private func boolArg(_ key: String, in dict: [String: Any]) -> Bool? {
        guard let number = dict[key] as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private func makeToolResult(text: String, isError: Bool) -> [String: Any] {
        [
            "content": [
                [
                    "type": "text",
                    "text": text,
                ],
            ],
            "isError": isError,
        ]
    }

    private func successResponse(id: Any, result: [String: Any]) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id,
            "result": result,
        ]
    }

    private func errorResponse(id: Any, code: Int, message: String) -> [String: Any] {
        [
            "jsonrpc": "2.0",
            "id": id,
            "error": [
                "code": code,
                "message": message,
            ],
        ]
    }

    private func encodeJSON(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func writeLine(_ data: Data, to handle: FileHandle) {
        var line = data
        line.append(0x0A)
        handle.write(line)
    }

    private func trimWhitespace(_ data: Data) -> Data {
        guard let text = String(data: data, encoding: .utf8) else { return data }
        return Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    }
}
