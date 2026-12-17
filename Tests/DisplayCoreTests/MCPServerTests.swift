import XCTest
@testable import DisplayCore
@testable import DisplayCLI

private final class MockCLIExecutor: CLISubprocessExecutor {
    var recordedArguments: [[String]] = []
    var nextResult = CLIProcessResult(exitCode: 0, stdout: "{\"ok\":true}\n", stderr: "")

    func execute(arguments: [String]) -> CLIProcessResult {
        recordedArguments.append(arguments)
        return nextResult
    }
}

final class MCPServerTests: XCTestCase {
    private func send(_ object: [String: Any], to server: MCPServer) throws -> [String: Any]? {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let responseData = server.handleMessage(data) else { return nil }
        XCTAssertFalse(responseData.contains(0x0A), "MCP stdio JSON-RPC response must be single-line")
        return try JSONSerialization.jsonObject(with: responseData) as? [String: Any]
    }

    func testHandshakePingAndToolsList() throws {
        let executor = MockCLIExecutor()
        let server = MCPServer(executor: executor, serverVersion: "1.0.16")

        let initResp = try send([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": ["protocolVersion": "2025-03-26", "clientInfo": ["name": "test", "version": "1.0"]],
        ], to: server)
        let initResult = try XCTUnwrap(initResp?["result"] as? [String: Any])
        XCTAssertEqual(initResult["protocolVersion"] as? String, "2025-03-26")
        let serverInfo = try XCTUnwrap(initResult["serverInfo"] as? [String: Any])
        XCTAssertEqual(serverInfo["name"] as? String, "minimal-display")
        XCTAssertEqual(serverInfo["version"] as? String, "1.0.16")

        let notifResp = try send([
            "jsonrpc": "2.0",
            "method": "notifications/initialized",
        ], to: server)
        XCTAssertNil(notifResp)

        let pingResp = try send(["jsonrpc": "2.0", "id": 2, "method": "ping"], to: server)
        XCTAssertNotNil(pingResp?["result"])

        let listResp = try send(["jsonrpc": "2.0", "id": 3, "method": "tools/list"], to: server)
        let listResult = try XCTUnwrap(listResp?["result"] as? [String: Any])
        let tools = try XCTUnwrap(listResult["tools"] as? [[String: Any]])
        let names = Set(tools.compactMap { $0["name"] as? String })
        XCTAssertEqual(names, [
            "get_status", "list_displays", "diagnose",
            "list_profiles", "add_profile", "update_profile", "remove_profile", "move_profile",
            "switch_display", "restore_displays", "launch_app", "quit_app",
        ])
    }

    func testToolCallTranslatesArgumentsToCLIAndHandlesErrors() throws {
        let executor = MockCLIExecutor()
        let server = MCPServer(executor: executor)

        _ = try send([
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": [
                "name": "add_profile",
                "arguments": ["name": "iPad", "width": 1180, "height": 820, "hidpi": true],
            ],
        ], to: server)
        XCTAssertEqual(executor.recordedArguments.last,
                       ["profiles", "add", "--name", "iPad", "--width", "1180", "--height", "820", "--hidpi", "--json"])

        _ = try send([
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": [
                "name": "switch_display",
                "arguments": ["target": "iPad", "launch": true],
            ],
        ], to: server)
        XCTAssertEqual(executor.recordedArguments.last, ["switch", "iPad", "--launch", "--json"])

        _ = try send([
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": [
                "name": "switch_display",
                "arguments": ["width": 1920, "height": 1080, "hidpi": false, "name": "Temp"],
            ],
        ], to: server)
        XCTAssertEqual(executor.recordedArguments.last,
                       ["switch", "--width", "1920", "--height", "1080", "--name", "Temp", "--no-hidpi", "--json"])

        executor.nextResult = CLIProcessResult(exitCode: 1, stdout: "{\"ok\":false,\"error\":\"boom\"}\n", stderr: "")
        let failResp = try send([
            "jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": ["name": "restore_displays", "arguments": [:]],
        ], to: server)
        let failResult = try XCTUnwrap(failResp?["result"] as? [String: Any])
        XCTAssertEqual(failResult["isError"] as? Bool, true)

        let unknownTool = try send([
            "jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": ["name": "nonexistent_tool", "arguments": [:]],
        ], to: server)
        let errorObj = try XCTUnwrap(unknownTool?["error"] as? [String: Any])
        XCTAssertEqual(errorObj["code"] as? Int, -32602)

        let badArgs = try send([
            "jsonrpc": "2.0", "id": 6, "method": "tools/call",
            "params": ["name": "add_profile", "arguments": ["name": "Bad", "width": true, "height": 1080]],
        ], to: server)
        let badResult = try XCTUnwrap(badArgs?["result"] as? [String: Any])
        XCTAssertEqual(badResult["isError"] as? Bool, true)
    }

    func testEndToEndCLIBackedMCPServerWithIsolatedStateDirectory() throws {
        // Locate the built minimal-display CLI next to the test bundle / build products directory.
        let testBundleURL = Bundle(for: MCPServerTests.self).bundleURL
        let buildDir = testBundleURL.deletingLastPathComponent()
        let cliURL = buildDir.appendingPathComponent("minimal-display")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: cliURL.path),
                          "minimal-display binary not built at \(cliURL.path)")

        let stateDir = URL(fileURLWithPath: "/tmp/md-mcp-e2e-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stateDir) }

        let executor = ProcessCLIExecutor(executableURL: cliURL, stateDirectory: stateDir)
        let server = MCPServer(executor: executor, serverVersion: "1.0.16")

        let addResp = try send([
            "jsonrpc": "2.0", "id": 10, "method": "tools/call",
            "params": [
                "name": "add_profile",
                "arguments": ["name": "MCP屏", "width": 1600, "height": 900, "hidpi": true],
            ],
        ], to: server)
        let addResult = try XCTUnwrap(addResp?["result"] as? [String: Any])
        XCTAssertEqual(addResult["isError"] as? Bool, false)
        let addText = try XCTUnwrap(((addResult["content"] as? [[String: Any]])?.first)?["text"] as? String)
        let addEnvelope = try JSONDecoder().decode(CLIEnvelope.self, from: Data(addText.utf8))
        XCTAssertTrue(addEnvelope.ok)
        XCTAssertEqual(addEnvelope.profile?.name, "MCP屏")
        XCTAssertEqual(addEnvelope.profile?.pixelWidth, 3200)

        let listResp = try send([
            "jsonrpc": "2.0", "id": 11, "method": "tools/call",
            "params": ["name": "list_profiles", "arguments": [:]],
        ], to: server)
        let listResult = try XCTUnwrap(listResp?["result"] as? [String: Any])
        XCTAssertEqual(listResult["isError"] as? Bool, false)
        let listText = try XCTUnwrap(((listResult["content"] as? [[String: Any]])?.first)?["text"] as? String)
        let listEnvelope = try JSONDecoder().decode(CLIEnvelope.self, from: Data(listText.utf8))
        XCTAssertEqual(listEnvelope.profiles?.map(\.name), ["MCP屏"])

        let rmResp = try send([
            "jsonrpc": "2.0", "id": 12, "method": "tools/call",
            "params": ["name": "remove_profile", "arguments": ["target": "MCP屏"]],
        ], to: server)
        let rmResult = try XCTUnwrap(rmResp?["result"] as? [String: Any])
        XCTAssertEqual(rmResult["isError"] as? Bool, false)
    }

    func testRealMCPExecutableStdioFramingEndToEnd() throws {
        let buildDir = Bundle(for: MCPServerTests.self).bundleURL.deletingLastPathComponent()
        let mcpURL = buildDir.appendingPathComponent("minimal-display-mcp")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: mcpURL.path),
                          "minimal-display-mcp binary not built at \(mcpURL.path)")

        let stateDir = URL(fileURLWithPath: "/tmp/md-mcp-stdio-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stateDir) }

        let process = Process()
        process.executableURL = mcpURL
        process.arguments = ["--state-dir", stateDir.path]
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        try process.run()

        let messages = [
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\",\"clientInfo\":{\"name\":\"e2e\",\"version\":\"1\"}}}",
            "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}",
            "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"list_profiles\",\"arguments\":{}}}",
        ]
        stdinPipe.fileHandleForWriting.write(Data((messages.joined(separator: "\n") + "\n").utf8))
        try stdinPipe.fileHandleForWriting.close()

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        XCTAssertEqual(process.terminationStatus, 0, "stderr: \(String(data: errData, encoding: .utf8) ?? "")")
        XCTAssertTrue(errData.isEmpty)
        let lines = (String(data: outData, encoding: .utf8) ?? "")
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(lines.count, 3, "Expected 3 responses (initialize, tools/list, tools/call; notification produces no response)")

        let resp1 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        XCTAssertEqual(resp1["id"] as? Int, 1)
        let resp2 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        XCTAssertEqual(resp2["id"] as? Int, 2)
        let resp3 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[2].utf8)) as? [String: Any])
        XCTAssertEqual(resp3["id"] as? Int, 3)
        let callResult = try XCTUnwrap(resp3["result"] as? [String: Any])
        XCTAssertEqual(callResult["isError"] as? Bool, false)
    }
}
