import Foundation
import Darwin
import DisplayCore

public struct CLIEnvelope: Codable, Equatable {
    public let ok: Bool
    public let message: String?
    public let error: String?
    public let version: String?
    public let appRunning: Bool?
    public let status: AppStatusInfo?
    public let diagnose: DiagnoseInfo?
    public let displays: [DisplaySnapshotInfo]?
    public let profiles: [ProfileInfo]?
    public let profile: ProfileInfo?

    public init(ok: Bool, message: String? = nil, error: String? = nil, version: String? = nil,
                appRunning: Bool? = nil, status: AppStatusInfo? = nil, diagnose: DiagnoseInfo? = nil,
                displays: [DisplaySnapshotInfo]? = nil, profiles: [ProfileInfo]? = nil,
                profile: ProfileInfo? = nil) {
        self.ok = ok
        self.message = message
        self.error = error
        self.version = version
        self.appRunning = appRunning
        self.status = status
        self.diagnose = diagnose
        self.displays = displays
        self.profiles = profiles
        self.profile = profile
    }
}

public struct CLIEnvironment {
    public var version: String
    public var defaultStateDirectory: URL
    public var cliExecutableURL: URL
    public var makeDriver: () -> DisplayDriver
    public var makeControlClient: (StateFiles) -> ControlTransport
    public var launchApp: () throws -> Void
    public var pause: (TimeInterval) -> Void
    public var now: () -> Date
    public var writeStdout: (String) -> Void
    public var writeStderr: (String) -> Void
    public var runMCP: (_ cliExecutableURL: URL, _ stateDirectory: URL?) -> Int32

    public init(version: String,
                defaultStateDirectory: URL = StateFiles.defaultDirectory,
                cliExecutableURL: URL = MinimalDisplayCLI.defaultCLIExecutableURL(),
                makeDriver: @escaping () -> DisplayDriver = { SystemDisplayDriver() },
                makeControlClient: @escaping (StateFiles) -> ControlTransport = { ControlClient(files: $0) },
                launchApp: @escaping () throws -> Void = SystemAppLauncher.launch,
                pause: @escaping (TimeInterval) -> Void = Thread.sleep,
                now: @escaping () -> Date = Date.init,
                writeStdout: @escaping (String) -> Void = { text in
                    FileHandle.standardOutput.write(Data(text.utf8))
                },
                writeStderr: @escaping (String) -> Void = { text in
                    FileHandle.standardError.write(Data(text.utf8))
                },
                runMCP: @escaping (_ cliExecutableURL: URL, _ stateDirectory: URL?) -> Int32 = { cliURL, stateDir in
                    MCPServer.runStdio(cliExecutableURL: cliURL, stateDirectory: stateDir)
                }) {
        self.version = version
        self.defaultStateDirectory = defaultStateDirectory
        self.cliExecutableURL = cliExecutableURL
        self.makeDriver = makeDriver
        self.makeControlClient = makeControlClient
        self.launchApp = launchApp
        self.pause = pause
        self.now = now
        self.writeStdout = writeStdout
        self.writeStderr = writeStderr
        self.runMCP = runMCP
    }

    public static func live() -> CLIEnvironment {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? MinimalDisplayCLI.fallbackVersion
        return CLIEnvironment(version: version)
    }
}

public enum SystemAppLauncher {
    public static func locateAppBundle(executableURL: URL = MinimalDisplayCLI.defaultCLIExecutableURL()) -> URL? {
        let fm = FileManager.default
        if let envPath = ProcessInfo.processInfo.environment["MINIMAL_DISPLAY_APP"],
           !envPath.isEmpty, fm.fileExists(atPath: envPath) {
            return URL(fileURLWithPath: envPath)
        }
        var current = executableURL.resolvingSymlinksInPath().deletingLastPathComponent()
        while current.path != "/" {
            if current.pathExtension == "app" { return current }
            current.deleteLastPathComponent()
        }
        let candidates = [
            URL(fileURLWithPath: "/Applications/MinimalDisplay.app"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/MinimalDisplay.app"),
        ]
        for candidate in candidates where fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        return nil
    }

    public static func launch() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if let appURL = locateAppBundle() {
            process.arguments = ["-g", appURL.path]
        } else {
            process.arguments = ["-g", "-b", "local.waynewu.minimaldisplay"]
        }
        let stderrPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = stderrPipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let errText = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw DisplayFailure("无法启动 MinimalDisplay.app\(errText.isEmpty ? "" : "：\(errText)")。请确认已安装 MinimalDisplay.app 或设置 MINIMAL_DISPLAY_APP。")
        }
    }
}

public enum MinimalDisplayCLI {
    public static let fallbackVersion = "1.0.16"

    private static let recognizedFirstTokens: Set<String> = [
        "status", "displays", "diagnose", "profiles", "profile", "list",
        "switch", "activate", "restore", "app", "mcp", "help", "version",
        "--diagnose", "--restore", "--help", "-h", "--version", "-v",
        "--json", "--state-dir",
    ]

    public static func shouldHandle(arguments: [String]) -> Bool {
        let args = arguments.dropFirst().filter { !$0.hasPrefix("-psn_") }
        guard let first = args.first else { return false }
        if recognizedFirstTokens.contains(first) { return true }
        if first.hasPrefix("--state-dir=") { return true }
        return false
    }

    public static func defaultCLIExecutableURL() -> URL {
        var buffer = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(getpid(), &buffer, UInt32(buffer.count)) > 0 {
            let resolved = URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath()
            if FileManager.default.isExecutableFile(atPath: resolved.path) {
                return resolved
            }
        }
        if let execURL = Bundle.main.executableURL {
            return execURL.resolvingSymlinksInPath()
        }
        return URL(fileURLWithPath: "/Applications/MinimalDisplay.app/Contents/MacOS/minimal-display")
    }

    public static func runFromProcess(arguments: [String] = CommandLine.arguments) -> Int32 {
        let env = CLIEnvironment.live()
        return run(arguments: Array(arguments.dropFirst()), environment: env)
    }

    public static func run(arguments: [String], environment: CLIEnvironment = .live()) -> Int32 {
        var jsonMode = false
        var stateDirOverride: URL?
        var filtered: [String] = []

        var i = 0
        while i < arguments.count {
            let token = arguments[i]
            if token == "--json" {
                jsonMode = true
                i += 1
            } else if token == "--state-dir" {
                guard i + 1 < arguments.count else {
                    return emitError("缺少 --state-dir 参数值。", json: jsonMode, environment: environment)
                }
                stateDirOverride = URL(fileURLWithPath: arguments[i + 1], isDirectory: true)
                i += 2
            } else if token.hasPrefix("--state-dir=") {
                let value = String(token.dropFirst("--state-dir=".count))
                guard !value.isEmpty else {
                    return emitError("缺少 --state-dir 参数值。", json: jsonMode, environment: environment)
                }
                stateDirOverride = URL(fileURLWithPath: value, isDirectory: true)
                i += 1
            } else {
                filtered.append(token)
                i += 1
            }
        }

        let stateDir = stateDirOverride ?? environment.defaultStateDirectory
        let files = StateFiles(directory: stateDir)

        guard let rawCommand = filtered.first else {
            environment.writeStdout(usageText + "\n")
            return 0
        }

        let rest = Array(filtered.dropFirst())

        if rawCommand == "-h" || rawCommand == "--help" || rawCommand == "help" {
            environment.writeStdout(usageText + "\n")
            return 0
        }
        if rawCommand == "-v" || rawCommand == "--version" || rawCommand == "version" {
            if jsonMode {
                return emitJSON(CLIEnvelope(ok: true, version: environment.version), environment: environment)
            }
            environment.writeStdout("MinimalDisplay \(environment.version)\n")
            return 0
        }

        do {
            switch rawCommand {
            case "status":
                try rejectUnexpectedArgs(rest, command: "status")
                return try handleStatus(files: files, json: jsonMode, environment: environment)

            case "displays":
                try rejectUnexpectedArgs(rest, command: "displays")
                return try handleDisplays(json: jsonMode, environment: environment)

            case "diagnose", "--diagnose":
                try rejectUnexpectedArgs(rest, command: "diagnose")
                return try handleDiagnose(files: files, json: jsonMode, environment: environment)

            case "list":
                try rejectUnexpectedArgs(rest, command: "list")
                return try handleProfilesList(files: files, json: jsonMode, environment: environment)

            case "profiles", "profile":
                return try handleProfiles(args: rest, files: files, json: jsonMode, environment: environment)

            case "switch", "activate":
                return try handleSwitch(args: rest, files: files, json: jsonMode, environment: environment)

            case "restore", "--restore":
                try rejectUnexpectedArgs(rest, command: "restore")
                return try handleRestore(files: files, json: jsonMode, environment: environment)

            case "app":
                return try handleApp(args: rest, files: files, json: jsonMode, environment: environment)

            case "mcp":
                return try handleMCP(args: rest, stateDirOverride: stateDirOverride, environment: environment)

            default:
                return emitError("未知命令：\(rawCommand)。运行 `minimal-display --help` 查看用法。",
                                 json: jsonMode, environment: environment)
            }
        } catch {
            return emitError(error.localizedDescription, json: jsonMode, environment: environment)
        }
    }

    // MARK: - Subcommands

    private static func handleStatus(files: StateFiles, json: Bool, environment: CLIEnvironment) throws -> Int32 {
        let client = environment.makeControlClient(files)
        let status: AppStatusInfo
        do {
            let response = try client.send(ControlRequest(action: .status), timeout: 5)
            guard response.ok, let liveStatus = response.status else {
                throw DisplayFailure(response.error ?? "读取应用状态失败。")
            }
            status = liveStatus
        } catch ControlClientError.notRunning {
            let driver = environment.makeDriver()
            let displays = try driver.snapshot().map(DisplaySnapshotInfo.init)
            let record = try files.readRecovery()
            let store = ProfileStore(directory: files.directory)
            var readable = true
            var count = 0
            do {
                count = try store.load().count
            } catch {
                readable = false
            }
            status = AppStatusInfo(
                appRunning: false,
                status: "MinimalDisplay 未运行",
                activeProfile: nil,
                busy: false,
                guardReady: false,
                recoveryRequired: record != nil,
                apisAvailable: driver.virtualAPIAvailable && driver.disableAPIAvailable,
                configurationReadable: readable,
                profilesCount: count,
                displays: displays,
                hasPendingRecovery: record != nil,
                recoveryTargets: record?.disabled.map(\.id) ?? []
            )
        }

        if json {
            return emitJSON(CLIEnvelope(ok: true, status: status), environment: environment)
        }
        var lines: [String] = []
        lines.append("App running: \(status.appRunning)")
        lines.append("Status: \(status.status)")
        if let active = status.activeProfile {
            lines.append("Active virtual display: \(active.name) (\(active.label), pixels=\(active.pixelWidth)x\(active.pixelHeight), id=\(active.id.uuidString))")
        } else {
            lines.append("Active virtual display: none")
        }
        lines.append("APIs available: \(status.apisAvailable)")
        lines.append("Recovery guard ready: \(status.guardReady)")
        lines.append("Recovery required: \(status.recoveryRequired)")
        lines.append("Profiles: \(status.profilesCount)")
        lines.append("Active displays: \(status.displays.count)")
        for display in status.displays {
            lines.append("  \(formatDisplay(display))")
        }
        if status.hasPendingRecovery {
            lines.append("Pending recovery targets: \(status.recoveryTargets.map(String.init).joined(separator: ","))")
        }
        environment.writeStdout(lines.joined(separator: "\n") + "\n")
        return 0
    }

    private static func handleDisplays(json: Bool, environment: CLIEnvironment) throws -> Int32 {
        let driver = environment.makeDriver()
        let displays = try driver.snapshot().map(DisplaySnapshotInfo.init)
        if json {
            return emitJSON(CLIEnvelope(ok: true, displays: displays), environment: environment)
        }
        if displays.isEmpty {
            environment.writeStdout("当前没有检测到活动显示器。\n")
            return 0
        }
        let lines = displays.map(formatDisplay)
        environment.writeStdout(lines.joined(separator: "\n") + "\n")
        return 0
    }

    private static func handleDiagnose(files: StateFiles, json: Bool, environment: CLIEnvironment) throws -> Int32 {
        let client = environment.makeControlClient(files)
        let running: Bool
        do {
            let response = try client.send(ControlRequest(action: .status), timeout: 2)
            running = response.ok
        } catch ControlClientError.notRunning {
            running = false
        } catch {
            running = false
        }
        let driver = environment.makeDriver()
        let info = try DiagnoseInfo.collect(version: environment.version, driver: driver, files: files, appRunning: running)
        if json {
            return emitJSON(CLIEnvelope(ok: true, diagnose: info), environment: environment)
        }
        var lines = [
            "MinimalDisplay \(info.version)",
            "System: \(info.system)",
            "CGVirtualDisplay: \(info.virtualAPIAvailable)",
            "CGSConfigureDisplayEnabled: \(info.disableAPIAvailable)",
            "Privacy permissions required: \(info.privacyPermissionsRequired)",
            "Secure event input: \(info.secureEventInput)",
            "Input Monitoring authorized: \(info.inputMonitoringAuthorized)",
            "App running: \(info.appRunning)",
            "Control socket: \(info.controlSocketPath)",
        ]
        for display in info.displays {
            lines.append("display=\(display.id), builtin=\(display.builtin), origin=\(display.x),\(display.y), uuid=\(display.uuid)")
            if let mode = display.mode {
                lines.append("  mode=\(mode.width)x\(mode.height), pixels=\(mode.pixelWidth)x\(mode.pixelHeight), refresh=\(mode.refreshRate), modeID=\(mode.id)")
            }
        }
        if let bootScope = info.bootScope {
            lines.append("Recovery targets: \(info.recoveryTargets.map(String.init).joined(separator: ",")), bootScope=\(bootScope)")
        }
        environment.writeStdout(lines.joined(separator: "\n") + "\n")
        return 0
    }

    private static func handleProfiles(args: [String], files: StateFiles, json: Bool, environment: CLIEnvironment) throws -> Int32 {
        guard let sub = args.first else {
            return try handleProfilesList(files: files, json: json, environment: environment)
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "list", "ls":
            try rejectUnexpectedArgs(rest, command: "profiles list")
            return try handleProfilesList(files: files, json: json, environment: environment)
        case "add":
            return try handleProfilesAdd(args: rest, files: files, json: json, environment: environment)
        case "update", "edit":
            return try handleProfilesUpdate(args: rest, files: files, json: json, environment: environment)
        case "remove", "delete", "rm":
            return try handleProfilesRemove(args: rest, files: files, json: json, environment: environment)
        case "move":
            return try handleProfilesMove(args: rest, files: files, json: json, environment: environment)
        case "-h", "--help", "help":
            environment.writeStdout(usageText + "\n")
            return 0
        default:
            throw DisplayFailure("未知的 profiles 子命令：\(sub)。支持 list、add、update、remove、move。")
        }
    }

    private static func handleProfilesList(files: StateFiles, json: Bool, environment: CLIEnvironment) throws -> Int32 {
        let client = environment.makeControlClient(files)
        let profiles: [ProfileInfo]
        do {
            let response = try client.send(ControlRequest(action: .listProfiles), timeout: 5)
            guard response.ok, let list = response.profiles else {
                throw DisplayFailure(response.error ?? "读取虚拟屏配置失败。")
            }
            profiles = list
        } catch ControlClientError.notRunning {
            let store = ProfileStore(directory: files.directory)
            profiles = try store.load().map { ProfileInfo($0) }
        }

        if json {
            return emitJSON(CLIEnvelope(ok: true, profiles: profiles), environment: environment)
        }
        if profiles.isEmpty {
            environment.writeStdout("还没有虚拟屏配置。\n")
            return 0
        }
        let lines = profiles.enumerated().map { index, p in
            let marker = p.active ? " [使用中]" : (p.pendingApply ? " [待切换]" : "")
            return "\(index + 1). \(p.name)  \(p.label)  (像素 \(p.pixelWidth)×\(p.pixelHeight))  id=\(p.id.uuidString)\(marker)"
        }
        environment.writeStdout(lines.joined(separator: "\n") + "\n")
        return 0
    }

    private static func handleProfilesAdd(args: [String], files: StateFiles, json: Bool, environment: CLIEnvironment) throws -> Int32 {
        let parsed = try parseFlags(args, valueFlags: ["--name", "--width", "--height"], boolFlags: ["--hidpi", "--no-hidpi"])
        if parsed.positionals.count > 1 {
            throw DisplayFailure("多余的参数：\(parsed.positionals.dropFirst().joined(separator: " "))")
        }
        let name = parsed.values["--name"] ?? parsed.positionals.first
        guard let name else { throw DisplayFailure("请提供虚拟屏名称（--name）。") }
        let width = try parseRequiredInt(parsed.values["--width"], flag: "--width")
        let height = try parseRequiredInt(parsed.values["--height"], flag: "--height")
        let hiDPI = try parseHiDPIFlag(parsed.bools) ?? false

        let client = environment.makeControlClient(files)
        let profileInfo: ProfileInfo
        let message: String
        do {
            let response = try client.send(ControlRequest(action: .addProfile, name: name, width: width, height: height, hiDPI: hiDPI), timeout: 5)
            guard response.ok, let created = response.profile else {
                throw DisplayFailure(response.error ?? "添加虚拟屏配置失败。")
            }
            profileInfo = created
            message = response.message ?? "已添加虚拟屏「\(created.name)」。"
        } catch ControlClientError.notRunning {
            let created = try withOfflineProfileLock(files: files) { store -> DisplayProfile in
                var list = try store.load()
                let profile = try DisplayProfile(name: name, width: width, height: height, hiDPI: hiDPI).validated()
                list.append(profile)
                try store.save(list)
                return profile
            }
            profileInfo = ProfileInfo(created)
            message = "已添加虚拟屏「\(created.name)」。"
        }

        if json {
            return emitJSON(CLIEnvelope(ok: true, message: message, profile: profileInfo), environment: environment)
        }
        environment.writeStdout("\(message) (\(profileInfo.label), id=\(profileInfo.id.uuidString))\n")
        return 0
    }

    private static func handleProfilesUpdate(args: [String], files: StateFiles, json: Bool, environment: CLIEnvironment) throws -> Int32 {
        let parsed = try parseFlags(args, valueFlags: ["--name", "--width", "--height"], boolFlags: ["--hidpi", "--no-hidpi"])
        guard let target = parsed.positionals.first, parsed.positionals.count == 1 else {
            throw DisplayFailure("用法：profiles update <名称或ID> [--name <名称>] [--width <宽>] [--height <高>] [--hidpi|--no-hidpi]")
        }
        let newName = parsed.values["--name"]
        let newWidth = try parsed.values["--width"].map { try parseInt($0, flag: "--width") }
        let newHeight = try parsed.values["--height"].map { try parseInt($0, flag: "--height") }
        let newHiDPI = try parseHiDPIFlag(parsed.bools)
        guard newName != nil || newWidth != nil || newHeight != nil || newHiDPI != nil else {
            throw DisplayFailure("请至少提供一个要修改的字段（--name、--width、--height、--hidpi 或 --no-hidpi）。")
        }

        let client = environment.makeControlClient(files)
        let profileInfo: ProfileInfo
        let message: String
        do {
            let response = try client.send(
                ControlRequest(action: .updateProfile, target: target, name: newName, width: newWidth, height: newHeight, hiDPI: newHiDPI),
                timeout: 5
            )
            guard response.ok, let updated = response.profile else {
                throw DisplayFailure(response.error ?? "更新虚拟屏配置失败。")
            }
            profileInfo = updated
            message = response.message ?? "已更新虚拟屏「\(updated.name)」。"
        } catch ControlClientError.notRunning {
            let updated = try withOfflineProfileLock(files: files) { store -> DisplayProfile in
                var list = try store.load()
                var profile = try ProfileResolver.resolve(target, in: list)
                if let newName { profile.name = newName }
                if let newWidth { profile.width = newWidth }
                if let newHeight { profile.height = newHeight }
                if let newHiDPI { profile.hiDPI = newHiDPI }
                let validated = try profile.validated()
                if let index = list.firstIndex(where: { $0.id == validated.id }) {
                    list[index] = validated
                }
                try store.save(list)
                return validated
            }
            profileInfo = ProfileInfo(updated)
            message = "已更新虚拟屏「\(updated.name)」。"
        }

        if json {
            return emitJSON(CLIEnvelope(ok: true, message: message, profile: profileInfo), environment: environment)
        }
        environment.writeStdout("\(message) (\(profileInfo.label), id=\(profileInfo.id.uuidString))\n")
        return 0
    }

    private static func handleProfilesRemove(args: [String], files: StateFiles, json: Bool, environment: CLIEnvironment) throws -> Int32 {
        let parsed = try parseFlags(args, valueFlags: [], boolFlags: [])
        guard let target = parsed.positionals.first, parsed.positionals.count == 1 else {
            throw DisplayFailure("用法：profiles remove <名称或ID>")
        }
        let client = environment.makeControlClient(files)
        let profileInfo: ProfileInfo
        let message: String
        do {
            let response = try client.send(ControlRequest(action: .removeProfile, target: target), timeout: 5)
            guard response.ok, let removed = response.profile else {
                throw DisplayFailure(response.error ?? "删除虚拟屏配置失败。")
            }
            profileInfo = removed
            message = response.message ?? "已删除虚拟屏「\(removed.name)」。"
        } catch ControlClientError.notRunning {
            let removed = try withOfflineProfileLock(files: files) { store -> DisplayProfile in
                let list = try store.load()
                let profile = try ProfileResolver.resolve(target, in: list)
                let updated = list.filter { $0.id != profile.id }
                try store.save(updated)
                return profile
            }
            profileInfo = ProfileInfo(removed)
            message = "已删除虚拟屏「\(removed.name)」。"
        }

        if json {
            return emitJSON(CLIEnvelope(ok: true, message: message, profile: profileInfo), environment: environment)
        }
        environment.writeStdout("\(message)\n")
        return 0
    }

    private static func handleProfilesMove(args: [String], files: StateFiles, json: Bool, environment: CLIEnvironment) throws -> Int32 {
        let parsed = try parseFlags(args, valueFlags: [], boolFlags: ["--up", "--down"])
        let flagUp = parsed.bools["--up"] == true
        let flagDown = parsed.bools["--down"] == true
        if flagUp && flagDown {
            throw DisplayFailure("不能同时指定 --up 和 --down。")
        }
        let target: String
        let direction: ProfileMoveDirection
        if flagUp || flagDown {
            guard parsed.positionals.count == 1 else {
                throw DisplayFailure("用法：profiles move <名称或ID> <up|down>")
            }
            target = parsed.positionals[0]
            direction = flagUp ? .up : .down
        } else {
            guard parsed.positionals.count == 2,
                  let dir = ProfileMoveDirection(rawValue: parsed.positionals[1].lowercased()) else {
                throw DisplayFailure("用法：profiles move <名称或ID> <up|down>")
            }
            target = parsed.positionals[0]
            direction = dir
        }

        let client = environment.makeControlClient(files)
        let movedProfile: ProfileInfo
        let allProfiles: [ProfileInfo]
        let message: String
        do {
            let response = try client.send(ControlRequest(action: .moveProfile, target: target, direction: direction), timeout: 5)
            guard response.ok, let profile = response.profile, let list = response.profiles else {
                throw DisplayFailure(response.error ?? "移动虚拟屏配置失败。")
            }
            movedProfile = profile
            allProfiles = list
            message = response.message ?? "已移动虚拟屏「\(profile.name)」。"
        } catch ControlClientError.notRunning {
            let (profile, updated) = try withOfflineProfileLock(files: files) { store -> (DisplayProfile, [DisplayProfile]) in
                let list = try store.load()
                let profile = try ProfileResolver.resolve(target, in: list)
                let moved = try store.move(id: profile.id, by: direction.offset, in: list)
                return (profile, moved)
            }
            movedProfile = ProfileInfo(profile)
            allProfiles = updated.map { ProfileInfo($0) }
            message = "已移动虚拟屏「\(profile.name)」。"
        }

        if json {
            return emitJSON(CLIEnvelope(ok: true, message: message, profiles: allProfiles, profile: movedProfile), environment: environment)
        }
        environment.writeStdout("\(message)\n")
        return 0
    }

    private static func handleSwitch(args: [String], files: StateFiles, json: Bool, environment: CLIEnvironment) throws -> Int32 {
        let parsed = try parseFlags(args, valueFlags: ["--name", "--width", "--height"], boolFlags: ["--hidpi", "--no-hidpi", "--launch"])
        let shouldLaunch = parsed.bools["--launch"] == true
        let hasDimensions = parsed.values["--width"] != nil || parsed.values["--height"] != nil
        let target: String?
        let name: String?
        let width: Int?
        let height: Int?
        let hiDPI: Bool?

        if hasDimensions {
            guard parsed.positionals.isEmpty else {
                throw DisplayFailure("按分辨率切换时不要同时指定配置名称/ID；自定义名称请使用 --name。")
            }
            target = nil
            name = parsed.values["--name"]
            width = try parseRequiredInt(parsed.values["--width"], flag: "--width")
            height = try parseRequiredInt(parsed.values["--height"], flag: "--height")
            hiDPI = try parseHiDPIFlag(parsed.bools) ?? false
            // Validate locally before talking to IPC for fast feedback.
            _ = try DisplayProfile(name: name ?? "虚拟屏 \(width!)×\(height!)", width: width!, height: height!, hiDPI: hiDPI!).validated()
        } else {
            guard parsed.positionals.count == 1 else {
                throw DisplayFailure("用法：switch <配置名称或ID> [--launch] 或 switch --width <宽> --height <高> [--hidpi] [--name <名称>] [--launch]")
            }
            guard parsed.values["--name"] == nil, parsed.bools["--hidpi"] == nil, parsed.bools["--no-hidpi"] == nil else {
                throw DisplayFailure("切换已有配置时不支持 --name 或 --hidpi；如需修改请先使用 profiles update，或使用 --width/--height 临时切换。")
            }
            target = parsed.positionals[0]
            name = nil; width = nil; height = nil; hiDPI = nil
        }

        let request = ControlRequest(action: .activate, target: target, name: name, width: width, height: height, hiDPI: hiDPI)
        let client = environment.makeControlClient(files)

        func sendActivate() throws -> ControlResponse {
            try client.send(request, timeout: 35)
        }

        let response: ControlResponse
        do {
            response = try sendActivate()
        } catch ControlClientError.notRunning {
            guard shouldLaunch else {
                throw DisplayFailure("MinimalDisplay.app 未运行。虚拟屏需要由运行中的 MinimalDisplay.app 持续托管并由恢复进程保护，请先启动 MinimalDisplay.app，或添加 --launch 自动启动。")
            }
            _ = try launchAndWaitUntilReady(files: files, requireGuard: true, environment: environment)
            response = try sendActivate()
        }

        guard response.ok else {
            throw DisplayFailure(response.error ?? "切换虚拟屏失败。")
        }
        let message = response.message ?? "已切换虚拟屏。"
        if json {
            return emitJSON(CLIEnvelope(ok: true, message: message, status: response.status, profile: response.profile), environment: environment)
        }
        environment.writeStdout("\(message)\n")
        return 0
    }

    private static func handleRestore(files: StateFiles, json: Bool, environment: CLIEnvironment) throws -> Int32 {
        let client = environment.makeControlClient(files)
        do {
            let response = try client.send(ControlRequest(action: .restore), timeout: 35)
            guard response.ok else {
                throw DisplayFailure(response.error ?? "恢复物理屏失败。")
            }
            let message = response.message ?? "原屏幕已恢复。"
            if json {
                return emitJSON(CLIEnvelope(ok: true, message: message, status: response.status), environment: environment)
            }
            environment.writeStdout("\(message)\n")
            return 0
        } catch ControlClientError.notRunning {
            try files.prepare()
            let appLock = try InstanceLock(url: files.directory.appendingPathComponent("app.lock"))
            let guardLock = try InstanceLock(url: files.directory.appendingPathComponent("guard.lock"))
            let message: String = try withExtendedLifetime((appLock, guardLock)) {
                if let record = try files.readRecovery() {
                    let driver = environment.makeDriver()
                    try driver.restore(record)
                    try driver.restoreModes(record)
                    try files.clearRecovery()
                    return "原屏幕已恢复。"
                } else {
                    return "没有待恢复的屏幕记录。"
                }
            }
            if json {
                return emitJSON(CLIEnvelope(ok: true, message: message), environment: environment)
            }
            environment.writeStdout("\(message)\n")
            return 0
        }
    }

    private static func handleApp(args: [String], files: StateFiles, json: Bool, environment: CLIEnvironment) throws -> Int32 {
        guard let sub = args.first else {
            throw DisplayFailure("用法：app <status|launch|quit>")
        }
        let rest = Array(args.dropFirst())
        try rejectUnexpectedArgs(rest, command: "app \(sub)")

        let client = environment.makeControlClient(files)
        switch sub {
        case "status":
            do {
                let response = try client.send(ControlRequest(action: .status), timeout: 5)
                guard response.ok else { throw DisplayFailure(response.error ?? "读取状态失败。") }
                if json {
                    return emitJSON(CLIEnvelope(ok: true, appRunning: true, status: response.status), environment: environment)
                }
                environment.writeStdout("MinimalDisplay.app 正在运行（\(response.status?.status ?? "就绪")）。\n")
                return 0
            } catch ControlClientError.notRunning {
                if json {
                    return emitJSON(CLIEnvelope(ok: true, message: "MinimalDisplay.app 未运行。", appRunning: false), environment: environment)
                }
                environment.writeStdout("MinimalDisplay.app 未运行。\n")
                return 0
            }

        case "launch", "start":
            do {
                let response = try client.send(ControlRequest(action: .status), timeout: 2)
                if response.ok {
                    let message = "MinimalDisplay.app 已在运行。"
                    if json {
                        return emitJSON(CLIEnvelope(ok: true, message: message, appRunning: true, status: response.status), environment: environment)
                    }
                    environment.writeStdout("\(message)\n")
                    return 0
                }
            } catch ControlClientError.notRunning {
                // Expected; proceed to launch.
            }
            let status = try launchAndWaitUntilReady(files: files, requireGuard: false, environment: environment)
            let message = "MinimalDisplay.app 已启动。"
            if json {
                return emitJSON(CLIEnvelope(ok: true, message: message, appRunning: true, status: status), environment: environment)
            }
            environment.writeStdout("\(message)\n")
            return 0

        case "quit", "stop":
            do {
                let response = try client.send(ControlRequest(action: .quit), timeout: 5)
                guard response.ok else { throw DisplayFailure(response.error ?? "退出 MinimalDisplay.app 失败。") }
                let message = response.message ?? "正在退出 MinimalDisplay。"
                if json {
                    return emitJSON(CLIEnvelope(ok: true, message: message, appRunning: false), environment: environment)
                }
                environment.writeStdout("\(message)\n")
                return 0
            } catch ControlClientError.notRunning {
                let message = "MinimalDisplay.app 未运行。"
                if json {
                    return emitJSON(CLIEnvelope(ok: true, message: message, appRunning: false), environment: environment)
                }
                environment.writeStdout("\(message)\n")
                return 0
            }

        default:
            throw DisplayFailure("未知的 app 子命令：\(sub)。支持 status、launch、quit。")
        }
    }

    private static func handleMCP(args: [String], stateDirOverride: URL?, environment: CLIEnvironment) throws -> Int32 {
        let parsed = try parseFlags(args, valueFlags: ["--cli-path"], boolFlags: [])
        if !parsed.positionals.isEmpty {
            throw DisplayFailure("mcp 命令不接受位置参数：\(parsed.positionals.joined(separator: " "))")
        }
        let cliURL: URL
        if let customPath = parsed.values["--cli-path"] {
            cliURL = URL(fileURLWithPath: customPath)
        } else {
            cliURL = environment.cliExecutableURL
        }
        return environment.runMCP(cliURL, stateDirOverride)
    }

    // MARK: - Helpers

    private static func launchAndWaitUntilReady(files: StateFiles, requireGuard: Bool, environment: CLIEnvironment) throws -> AppStatusInfo {
        try environment.launchApp()
        let client = environment.makeControlClient(files)
        let deadline = environment.now().addingTimeInterval(12)
        var lastStatus: AppStatusInfo?
        while environment.now() < deadline {
            if let response = try? client.send(ControlRequest(action: .status), timeout: 2),
               response.ok, let status = response.status {
                lastStatus = status
                if !status.busy {
                    if status.recoveryRequired {
                        throw DisplayFailure("MinimalDisplay.app 启动后上次恢复尚未完成，请先运行 restore。")
                    }
                    if !requireGuard || status.guardReady {
                        return status
                    }
                }
            }
            environment.pause(0.2)
        }
        if let lastStatus, requireGuard, !lastStatus.guardReady {
            throw DisplayFailure("MinimalDisplay.app 已启动，但独立恢复进程在 12 秒内未就绪。")
        }
        throw DisplayFailure("等待 MinimalDisplay.app 启动并连接控制通道超时（12 秒）。")
    }

    private static func withOfflineProfileLock<T>(files: StateFiles, _ body: (ProfileStore) throws -> T) throws -> T {
        try files.prepare()
        let lock = try InstanceLock(url: files.directory.appendingPathComponent("app.lock"))
        return try withExtendedLifetime(lock) {
            try body(ProfileStore(directory: files.directory))
        }
    }

    private static func formatDisplay(_ display: DisplaySnapshotInfo) -> String {
        var text = "display=\(display.id), builtin=\(display.builtin), origin=\(display.x),\(display.y), uuid=\(display.uuid)"
        if let mode = display.mode {
            text += ", mode=\(mode.width)x\(mode.height), pixels=\(mode.pixelWidth)x\(mode.pixelHeight), refresh=\(mode.refreshRate)"
        }
        return text
    }

    private struct ParsedFlags {
        var positionals: [String] = []
        var values: [String: String] = [:]
        var bools: [String: Bool] = [:]
    }

    private static func parseFlags(_ args: [String], valueFlags: Set<String>, boolFlags: Set<String>) throws -> ParsedFlags {
        var result = ParsedFlags()
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg.hasPrefix("--") {
                if let eqIndex = arg.firstIndex(of: "=") {
                    let key = String(arg[..<eqIndex])
                    let value = String(arg[arg.index(after: eqIndex)...])
                    if valueFlags.contains(key) {
                        result.values[key] = value
                    } else if boolFlags.contains(key) {
                        guard let parsedBool = parseBoolLiteral(value) else {
                            throw DisplayFailure("参数 \(key) 的布尔值无效：\(value)。请使用 true 或 false。")
                        }
                        result.bools[key] = parsedBool
                    } else {
                        throw DisplayFailure("未知参数：\(key)")
                    }
                    i += 1
                } else if valueFlags.contains(arg) {
                    guard i + 1 < args.count else {
                        throw DisplayFailure("缺少 \(arg) 参数值。")
                    }
                    result.values[arg] = args[i + 1]
                    i += 2
                } else if boolFlags.contains(arg) {
                    result.bools[arg] = true
                    i += 1
                } else {
                    throw DisplayFailure("未知参数：\(arg)")
                }
            } else {
                result.positionals.append(arg)
                i += 1
            }
        }
        return result
    }

    private static func parseBoolLiteral(_ value: String) -> Bool? {
        switch value.lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return nil
        }
    }

    private static func parseHiDPIFlag(_ bools: [String: Bool]) throws -> Bool? {
        let hiDPI = bools["--hidpi"]
        let noHiDPI = bools["--no-hidpi"]
        if hiDPI != nil && noHiDPI != nil {
            throw DisplayFailure("不能同时指定 --hidpi 和 --no-hidpi。")
        }
        if let hiDPI { return hiDPI }
        if let noHiDPI { return !noHiDPI }
        return nil
    }

    private static func parseRequiredInt(_ raw: String?, flag: String) throws -> Int {
        guard let raw else { throw DisplayFailure("缺少必需参数：\(flag)。") }
        return try parseInt(raw, flag: flag)
    }

    private static func parseInt(_ raw: String, flag: String) throws -> Int {
        guard let value = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw DisplayFailure("参数 \(flag) 必须是整数，收到：\(raw)。")
        }
        return value
    }

    private static func rejectUnexpectedArgs(_ args: [String], command: String) throws {
        if !args.isEmpty {
            throw DisplayFailure("命令 `\(command)` 不接受额外参数：\(args.joined(separator: " "))")
        }
    }

    private static func emitJSON(_ envelope: CLIEnvelope, environment: CLIEnvironment) -> Int32 {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(envelope), let text = String(data: data, encoding: .utf8) {
            environment.writeStdout(text + "\n")
        }
        return envelope.ok ? 0 : 1
    }

    private static func emitError(_ message: String, json: Bool, environment: CLIEnvironment) -> Int32 {
        if json {
            _ = emitJSON(CLIEnvelope(ok: false, error: message), environment: environment)
        } else {
            environment.writeStderr("\(message)\n")
        }
        return 1
    }

    public static let usageText = """
    MinimalDisplay CLI — 手动控制 macOS 虚拟屏与物理屏恢复

    用法:
      minimal-display <command> [options]
      MinimalDisplay <command> [options]

    全局选项:
      --json                     以 JSON 格式输出结果
      --state-dir <path>         指定状态目录（默认 ~/Library/Application Support/MinimalDisplay）
      -h, --help                 显示帮助信息
      -v, --version              显示版本号

    命令:
      status                     查看应用运行状态、当前虚拟屏、恢复状态与活动显示器
      displays                   列出当前在线且活动的显示器及模式
      diagnose                   输出系统与显示接口只读诊断信息（兼容 --diagnose）

      profiles list              列出全部虚拟屏配置（简写: list）
      profiles add               添加虚拟屏配置:
                                   --name <名称> --width <宽> --height <高> [--hidpi]
      profiles update <目标>     修改虚拟屏配置（按名称或 ID）:
                                   [--name <名称>] [--width <宽>] [--height <高>] [--hidpi|--no-hidpi]
      profiles remove <目标>     删除虚拟屏配置（按名称或 ID，别名 delete）
      profiles move <目标> <up|down>
                                 上移或下移虚拟屏配置顺序

      switch <目标> [--launch]   切换到指定名称或 ID 的虚拟屏配置（别名 activate）
      switch --width <宽> --height <高> [--hidpi] [--name <名称>] [--launch]
                                 直接切换到临时虚拟屏分辨率（不修改配置列表）
      restore                    恢复全部原物理屏并关闭虚拟屏（兼容 --restore）

      app status                 检查 MinimalDisplay.app 是否运行
      app launch                 启动 MinimalDisplay.app 并等待控制通道就绪
      app quit                   优雅退出 MinimalDisplay.app（退出前自动恢复物理屏）

      mcp [--cli-path <path>]    基于本命令行启动 stdio MCP Server
    """
}
