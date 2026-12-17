import Foundation
import Carbon.HIToolbox
import CoreGraphics

public struct DisplayModeInfo: Codable, Equatable {
    public let id: Int32
    public let width: Int
    public let height: Int
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let refreshRate: Double

    public init(id: Int32, width: Int, height: Int, pixelWidth: Int, pixelHeight: Int, refreshRate: Double) {
        self.id = id
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.refreshRate = refreshRate
    }

    public init(_ saved: SavedDisplayMode) {
        self.id = saved.id
        self.width = saved.width
        self.height = saved.height
        self.pixelWidth = saved.pixelWidth
        self.pixelHeight = saved.pixelHeight
        self.refreshRate = saved.refreshRate
    }
}

public struct DisplaySnapshotInfo: Codable, Equatable {
    public let id: UInt32
    public let uuid: String
    public let x: Int32
    public let y: Int32
    public let builtin: Bool
    public let mode: DisplayModeInfo?

    public init(id: UInt32, uuid: String, x: Int32, y: Int32, builtin: Bool, mode: DisplayModeInfo?) {
        self.id = id
        self.uuid = uuid
        self.x = x
        self.y = y
        self.builtin = builtin
        self.mode = mode
    }

    public init(_ saved: SavedDisplay) {
        self.id = saved.id
        self.uuid = saved.uuid
        self.x = saved.x
        self.y = saved.y
        self.builtin = saved.builtin
        self.mode = saved.mode.map(DisplayModeInfo.init)
    }
}

public struct ProfileInfo: Codable, Equatable {
    public let id: UUID
    public let name: String
    public let width: Int
    public let height: Int
    public let hiDPI: Bool
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let label: String
    public let active: Bool
    public let pendingApply: Bool

    public init(_ profile: DisplayProfile, activeProfile: DisplayProfile? = nil) {
        self.id = profile.id
        self.name = profile.name
        self.width = profile.width
        self.height = profile.height
        self.hiDPI = profile.hiDPI
        self.pixelWidth = profile.pixelWidth
        self.pixelHeight = profile.pixelHeight
        self.label = profile.label
        self.active = activeProfile == profile
        self.pendingApply = activeProfile?.id == profile.id && activeProfile != profile
    }
}

public struct AppStatusInfo: Codable, Equatable {
    public let appRunning: Bool
    public let status: String
    public let activeProfile: ProfileInfo?
    public let busy: Bool
    public let guardReady: Bool
    public let recoveryRequired: Bool
    public let apisAvailable: Bool
    public let configurationReadable: Bool
    public let profilesCount: Int
    public let displays: [DisplaySnapshotInfo]
    public let hasPendingRecovery: Bool
    public let recoveryTargets: [UInt32]

    public init(appRunning: Bool, status: String, activeProfile: ProfileInfo?, busy: Bool,
                guardReady: Bool, recoveryRequired: Bool, apisAvailable: Bool,
                configurationReadable: Bool, profilesCount: Int, displays: [DisplaySnapshotInfo],
                hasPendingRecovery: Bool, recoveryTargets: [UInt32]) {
        self.appRunning = appRunning
        self.status = status
        self.activeProfile = activeProfile
        self.busy = busy
        self.guardReady = guardReady
        self.recoveryRequired = recoveryRequired
        self.apisAvailable = apisAvailable
        self.configurationReadable = configurationReadable
        self.profilesCount = profilesCount
        self.displays = displays
        self.hasPendingRecovery = hasPendingRecovery
        self.recoveryTargets = recoveryTargets
    }
}

public struct DiagnoseInfo: Codable, Equatable {
    public let version: String
    public let system: String
    public let virtualAPIAvailable: Bool
    public let disableAPIAvailable: Bool
    public let privacyPermissionsRequired: String
    public let secureEventInput: Bool
    public let inputMonitoringAuthorized: Bool
    public let appRunning: Bool
    public let controlSocketPath: String
    public let displays: [DisplaySnapshotInfo]
    public let recoveryTargets: [UInt32]
    public let bootScope: String?

    public init(version: String, system: String, virtualAPIAvailable: Bool, disableAPIAvailable: Bool,
                privacyPermissionsRequired: String = "none (manual display control)",
                secureEventInput: Bool, inputMonitoringAuthorized: Bool,
                appRunning: Bool, controlSocketPath: String,
                displays: [DisplaySnapshotInfo], recoveryTargets: [UInt32], bootScope: String?) {
        self.version = version
        self.system = system
        self.virtualAPIAvailable = virtualAPIAvailable
        self.disableAPIAvailable = disableAPIAvailable
        self.privacyPermissionsRequired = privacyPermissionsRequired
        self.secureEventInput = secureEventInput
        self.inputMonitoringAuthorized = inputMonitoringAuthorized
        self.appRunning = appRunning
        self.controlSocketPath = controlSocketPath
        self.displays = displays
        self.recoveryTargets = recoveryTargets
        self.bootScope = bootScope
    }

    public static func collect(version: String, driver: DisplayDriver, files: StateFiles,
                               appRunning: Bool,
                               secureEventInput: Bool = IsSecureEventInputEnabled(),
                               inputMonitoringAuthorized: Bool = CGPreflightListenEventAccess()) throws -> DiagnoseInfo {
        let displays = try driver.snapshot().map(DisplaySnapshotInfo.init)
        let record = try files.readRecovery()
        return DiagnoseInfo(
            version: version,
            system: ProcessInfo.processInfo.operatingSystemVersionString,
            virtualAPIAvailable: driver.virtualAPIAvailable,
            disableAPIAvailable: driver.disableAPIAvailable,
            secureEventInput: secureEventInput,
            inputMonitoringAuthorized: inputMonitoringAuthorized,
            appRunning: appRunning,
            controlSocketPath: ControlSocket.url(in: files).path,
            displays: displays,
            recoveryTargets: record?.disabled.map(\.id) ?? [],
            bootScope: record.map { $0.bootSessionID ?? "unavailable" }
        )
    }
}

public enum ProfileMoveDirection: String, Codable, Equatable {
    case up
    case down

    public var offset: Int {
        switch self {
        case .up: return -1
        case .down: return 1
        }
    }
}

public struct ControlRequest: Codable, Equatable {
    public enum Action: String, Codable, Equatable {
        case status
        case listProfiles
        case addProfile
        case updateProfile
        case removeProfile
        case moveProfile
        case activate
        case restore
        case quit
    }

    public let action: Action
    public let target: String?
    public let name: String?
    public let width: Int?
    public let height: Int?
    public let hiDPI: Bool?
    public let direction: ProfileMoveDirection?

    public init(action: Action, target: String? = nil, name: String? = nil,
                width: Int? = nil, height: Int? = nil, hiDPI: Bool? = nil,
                direction: ProfileMoveDirection? = nil) {
        self.action = action
        self.target = target
        self.name = name
        self.width = width
        self.height = height
        self.hiDPI = hiDPI
        self.direction = direction
    }
}

public struct ControlResponse: Codable, Equatable {
    public let ok: Bool
    public let message: String?
    public let error: String?
    public let status: AppStatusInfo?
    public let profiles: [ProfileInfo]?
    public let profile: ProfileInfo?

    public init(ok: Bool, message: String? = nil, error: String? = nil,
                status: AppStatusInfo? = nil, profiles: [ProfileInfo]? = nil,
                profile: ProfileInfo? = nil) {
        self.ok = ok
        self.message = message
        self.error = error
        self.status = status
        self.profiles = profiles
        self.profile = profile
    }

    public static func failure(_ error: String) -> ControlResponse {
        ControlResponse(ok: false, error: error)
    }
}

public enum ProfileResolver {
    /// Resolve a user-supplied profile identifier by UUID, exact name, or unique case-insensitive name.
    public static func resolve(_ query: String, in profiles: [DisplayProfile]) throws -> DisplayProfile {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DisplayFailure("请指定虚拟屏配置名称或 ID。")
        }
        if let uuid = UUID(uuidString: trimmed),
           let byID = profiles.first(where: { $0.id == uuid }) {
            return byID
        }
        let exactMatches = profiles.filter { $0.name == trimmed }
        if exactMatches.count == 1 { return exactMatches[0] }
        if exactMatches.count > 1 {
            let ids = exactMatches.map { $0.id.uuidString }.joined(separator: ", ")
            throw DisplayFailure("存在多个同名虚拟屏「\(trimmed)」，请改用 ID 指定：\(ids)")
        }
        let ciMatches = profiles.filter { $0.name.compare(trimmed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }
        if ciMatches.count == 1 { return ciMatches[0] }
        if ciMatches.count > 1 {
            let ids = ciMatches.map { "\($0.name) (\($0.id.uuidString))" }.joined(separator: ", ")
            throw DisplayFailure("存在多个匹配「\(trimmed)」的虚拟屏，请改用精确名称或 ID：\(ids)")
        }
        throw DisplayFailure("找不到虚拟屏配置「\(trimmed)」。")
    }
}
