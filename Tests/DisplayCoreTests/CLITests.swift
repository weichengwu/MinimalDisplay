import XCTest
@testable import DisplayCore
@testable import DisplayCLI

private final class CLIMockDriver: DisplayDriver {
    var virtualAPIAvailable = true
    var disableAPIAvailable = true
    var displays: [SavedDisplay] = [
        SavedDisplay(id: 1, uuid: "UUID-BUILTIN", x: 0, y: 0, builtin: true,
                     mode: SavedDisplayMode(width: 1512, height: 982, pixelWidth: 3024, pixelHeight: 1964, refreshRate: 120, ioFlags: 0, id: 10)),
    ]
    var restoredRecords: [RecoveryRecord] = []
    var restoredModeRecords: [RecoveryRecord] = []

    func snapshot() throws -> [SavedDisplay] { displays }
    func create(_ profile: DisplayProfile) throws -> VirtualScreen { fatalError("unused in CLI unit tests") }
    func isActive(_ id: UInt32) -> Bool { displays.contains(where: { $0.id == id }) }
    func matches(_ id: UInt32, profile: DisplayProfile) -> Bool { true }
    func makeMain(_ id: UInt32) throws {}
    func disable(_ displays: [SavedDisplay]) throws {}
    func restore(_ record: RecoveryRecord) throws { restoredRecords.append(record) }
    func restoreModes(_ record: RecoveryRecord) throws { restoredModeRecords.append(record) }
}

final class CLITests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = URL(fileURLWithPath: "/tmp/md-cli-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func runCLI(_ args: [String], dir: URL, driver: CLIMockDriver = CLIMockDriver(),
                        launchApp: @escaping () throws -> Void = {}) -> (code: Int32, stdout: String, stderr: String) {
        var out = ""
        var err = ""
        let env = CLIEnvironment(
            version: "1.0.16-test",
            defaultStateDirectory: dir,
            makeDriver: { driver },
            makeControlClient: { ControlClient(files: $0) },
            launchApp: launchApp,
            pause: { _ in },
            now: Date.init,
            writeStdout: { out += $0 },
            writeStderr: { err += $0 }
        )
        let code = MinimalDisplayCLI.run(arguments: args, environment: env)
        return (code, out, err)
    }

    func testShouldHandleRecognizesCLICommandsAndIgnoresGUILaunchArgs() {
        XCTAssertFalse(MinimalDisplayCLI.shouldHandle(arguments: ["/Applications/MinimalDisplay.app/Contents/MacOS/MinimalDisplay"]))
        XCTAssertFalse(MinimalDisplayCLI.shouldHandle(arguments: ["MinimalDisplay", "-psn_0_12345"]))
        XCTAssertFalse(MinimalDisplayCLI.shouldHandle(arguments: ["MinimalDisplay", "-NSDocumentRevisionsDebugMode", "YES"]))

        XCTAssertTrue(MinimalDisplayCLI.shouldHandle(arguments: ["MinimalDisplay", "status"]))
        XCTAssertTrue(MinimalDisplayCLI.shouldHandle(arguments: ["MinimalDisplay", "--diagnose"]))
        XCTAssertTrue(MinimalDisplayCLI.shouldHandle(arguments: ["MinimalDisplay", "--restore"]))
        XCTAssertTrue(MinimalDisplayCLI.shouldHandle(arguments: ["MinimalDisplay", "--json", "profiles", "list"]))
        XCTAssertTrue(MinimalDisplayCLI.shouldHandle(arguments: ["MinimalDisplay", "mcp"]))
    }

    func testOfflineProfileCRUDAndOrderingRoundTrip() throws {
        let dir = try makeTempDir()

        let add1 = runCLI(["profiles", "add", "--name", "平板", "--width", "1180", "--height", "820", "--hidpi", "--json"], dir: dir)
        XCTAssertEqual(add1.code, 0)
        let env1 = try JSONDecoder().decode(CLIEnvelope.self, from: Data(add1.stdout.utf8))
        XCTAssertTrue(env1.ok)
        XCTAssertEqual(env1.profile?.name, "平板")
        XCTAssertEqual(env1.profile?.hiDPI, true)
        XCTAssertEqual(env1.profile?.pixelWidth, 2360)

        let add2 = runCLI(["profiles", "add", "--name", "桌面", "--width", "1920", "--height", "1080", "--json"], dir: dir)
        XCTAssertEqual(add2.code, 0)

        let move = runCLI(["profiles", "move", "桌面", "up", "--json"], dir: dir)
        XCTAssertEqual(move.code, 0)
        let moveEnv = try JSONDecoder().decode(CLIEnvelope.self, from: Data(move.stdout.utf8))
        XCTAssertEqual(moveEnv.profiles?.map(\.name), ["桌面", "平板"])

        let update = runCLI(["profiles", "update", "平板", "--width", "1280", "--no-hidpi", "--json"], dir: dir)
        XCTAssertEqual(update.code, 0)
        let updateEnv = try JSONDecoder().decode(CLIEnvelope.self, from: Data(update.stdout.utf8))
        XCTAssertEqual(updateEnv.profile?.width, 1280)
        XCTAssertEqual(updateEnv.profile?.hiDPI, false)
        XCTAssertEqual(updateEnv.profile?.pixelWidth, 1280)

        let remove = runCLI(["profiles", "remove", "桌面", "--json"], dir: dir)
        XCTAssertEqual(remove.code, 0)

        let list = runCLI(["profiles", "list", "--json"], dir: dir)
        XCTAssertEqual(list.code, 0)
        let listEnv = try JSONDecoder().decode(CLIEnvelope.self, from: Data(list.stdout.utf8))
        XCTAssertEqual(listEnv.profiles?.map(\.name), ["平板"])
    }

    func testOfflineStatusDisplaysDiagnoseAndEmergencyRestore() throws {
        let dir = try makeTempDir()
        let driver = CLIMockDriver()
        let files = StateFiles(directory: dir)
        try files.writeRecovery(RecoveryRecord(displays: driver.displays, disabled: driver.displays))

        let status = runCLI(["status", "--json"], dir: dir, driver: driver)
        XCTAssertEqual(status.code, 0)
        let statusEnv = try JSONDecoder().decode(CLIEnvelope.self, from: Data(status.stdout.utf8))
        XCTAssertEqual(statusEnv.status?.appRunning, false)
        XCTAssertEqual(statusEnv.status?.hasPendingRecovery, true)
        XCTAssertEqual(statusEnv.status?.displays.count, 1)

        let displays = runCLI(["displays", "--json"], dir: dir, driver: driver)
        XCTAssertEqual(displays.code, 0)
        let displaysEnv = try JSONDecoder().decode(CLIEnvelope.self, from: Data(displays.stdout.utf8))
        XCTAssertEqual(displaysEnv.displays?.first?.uuid, "UUID-BUILTIN")

        let diag = runCLI(["--diagnose", "--json"], dir: dir, driver: driver)
        XCTAssertEqual(diag.code, 0)
        let diagEnv = try JSONDecoder().decode(CLIEnvelope.self, from: Data(diag.stdout.utf8))
        XCTAssertEqual(diagEnv.diagnose?.version, "1.0.16-test")
        XCTAssertEqual(diagEnv.diagnose?.appRunning, false)
        XCTAssertEqual(diagEnv.diagnose?.recoveryTargets, [1])

        let restore = runCLI(["--restore", "--json"], dir: dir, driver: driver)
        XCTAssertEqual(restore.code, 0)
        XCTAssertEqual(driver.restoredRecords.count, 1)
        XCTAssertEqual(driver.restoredModeRecords.count, 1)
        XCTAssertNil(try files.readRecovery())
    }

    func testSwitchRequiresRunningAppUnlessLaunchFlagStartsServer() throws {
        let dir = try makeTempDir()
        let files = StateFiles(directory: dir)
        let driver = CLIMockDriver()

        let failed = runCLI(["switch", "桌面", "--json"], dir: dir, driver: driver)
        XCTAssertEqual(failed.code, 1)
        let failedEnv = try JSONDecoder().decode(CLIEnvelope.self, from: Data(failed.stdout.utf8))
        XCTAssertFalse(failedEnv.ok)
        XCTAssertTrue(failedEnv.error?.contains("--launch") == true)

        var server: ControlServer?
        defer { server?.stop() }
        var receivedRequests: [ControlRequest] = []
        let targetProfile = DisplayProfile(name: "桌面", width: 1920, height: 1080, hiDPI: true)

        let launched = runCLI(["switch", "桌面", "--launch", "--json"], dir: dir, driver: driver, launchApp: {
            let s = ControlServer(files: files) { req, reply in
                receivedRequests.append(req)
                switch req.action {
                case .status:
                    reply(ControlResponse(ok: true, status: AppStatusInfo(
                        appRunning: true, status: "使用原屏幕", activeProfile: nil, busy: false,
                        guardReady: true, recoveryRequired: false, apisAvailable: true,
                        configurationReadable: true, profilesCount: 1, displays: [],
                        hasPendingRecovery: false, recoveryTargets: []
                    )))
                case .activate:
                    reply(ControlResponse(ok: true, message: "已切换到 桌面。", profile: ProfileInfo(targetProfile, activeProfile: targetProfile)))
                default:
                    reply(.failure("unexpected"))
                }
            }
            try s.start()
            server = s
        })

        XCTAssertEqual(launched.code, 0)
        let launchedEnv = try JSONDecoder().decode(CLIEnvelope.self, from: Data(launched.stdout.utf8))
        XCTAssertTrue(launchedEnv.ok)
        XCTAssertEqual(launchedEnv.profile?.name, "桌面")
        XCTAssertTrue(receivedRequests.contains(where: { $0.action == .activate && $0.target == "桌面" }))
    }

    func testAdHocSwitchAndValidationErrors() throws {
        let dir = try makeTempDir()
        let files = StateFiles(directory: dir)
        var captured: ControlRequest?
        let server = ControlServer(files: files) { req, reply in
            captured = req
            let p = DisplayProfile(name: req.name ?? "虚拟屏", width: req.width ?? 1920, height: req.height ?? 1080, hiDPI: req.hiDPI ?? false)
            reply(ControlResponse(ok: true, message: "ok", profile: ProfileInfo(p, activeProfile: p)))
        }
        try server.start()
        defer { server.stop() }

        let adHoc = runCLI(["switch", "--width", "2560", "--height", "1440", "--hidpi", "--name", "临时屏", "--json"], dir: dir)
        XCTAssertEqual(adHoc.code, 0)
        XCTAssertEqual(captured?.action, .activate)
        XCTAssertNil(captured?.target)
        XCTAssertEqual(captured?.width, 2560)
        XCTAssertEqual(captured?.height, 1440)
        XCTAssertEqual(captured?.hiDPI, true)
        XCTAssertEqual(captured?.name, "临时屏")

        let badSize = runCLI(["switch", "--width", "5000", "--height", "1080", "--hidpi", "--json"], dir: dir)
        XCTAssertEqual(badSize.code, 1)
        let badEnv = try JSONDecoder().decode(CLIEnvelope.self, from: Data(badSize.stdout.utf8))
        XCTAssertFalse(badEnv.ok)
        XCTAssertTrue(badEnv.error?.contains("160–4096") == true)
    }
}
