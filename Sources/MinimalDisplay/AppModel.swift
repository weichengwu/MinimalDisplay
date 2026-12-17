import AppKit
import Combine
import DisplayCore

final class AppModel: ObservableObject {
    @Published private(set) var profiles: [DisplayProfile] = []
    @Published private(set) var active: DisplayProfile?
    @Published private(set) var busy = true
    @Published private(set) var guardReady = false
    @Published private(set) var status = "正在检查系统并恢复上次状态…"
    @Published var errorMessage: String?
    @Published private(set) var recoveryRequired = false
    private(set) var configurationReadable = true
    let files = StateFiles()
    let store = ProfileStore()
    let driver = SystemDisplayDriver()
    private let worker = DispatchQueue(label: "local.minimaldisplay.transitions", qos: .userInitiated)
    private let recoveryGuard = RecoveryGuardClient()
    private lazy var session = DisplaySession(driver: driver, files: files, guardReady: { [weak self] in self?.recoveryGuard.ready == true })
    private var heartbeatTimer: Timer?
    private var terminating = false
    private var startupRecoveryLock: InstanceLock?

    var APIsAvailable: Bool { driver.virtualAPIAvailable && driver.disableAPIAvailable }
    var canActivate: Bool { !busy && !terminating && !recoveryRequired && guardReady && APIsAvailable }
    var canEdit: Bool { !busy && !terminating && configurationReadable }

    func start(recoveryLock: InstanceLock) {
        startupRecoveryLock = recoveryLock
        do { profiles = try store.load() } catch {
            configurationReadable = false
            errorMessage = "无法读取虚拟屏配置，已保留原文件：\(error.localizedDescription)\n\(store.url.path)"
        }
        perform("正在恢复上次的显示状态…", reportFailure: true) { try self.session.restore() } completion: { [weak self] success in
            guard let self else { return }
            self.startupRecoveryLock = nil
            guard success else { return }
            self.status = "使用原屏幕"
            self.startRecoveryGuard()
        }
        heartbeatTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            do { try self.recoveryGuard.beat() } catch {
                self.errorMessage = "恢复心跳写入失败：\(error.localizedDescription)"
            }
            let ready = self.recoveryGuard.ready
            if self.guardReady != ready { self.guardReady = ready }
            if !ready, self.active != nil, !self.busy, !self.terminating { self.restore() }
        }
        // Tracking an NSMenu or a modal sheet must not look like a hung main thread.
        if let heartbeatTimer { RunLoop.main.add(heartbeatTimer, forMode: .common) }
    }

    private func startRecoveryGuard() {
        guard !terminating else { return }
        do {
            let executable = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/MinimalDisplayRecovery")
            guard FileManager.default.isExecutableFile(atPath: executable.path) else {
                throw DisplayFailure("找不到独立恢复程序，请使用打包后的完整 App。")
            }
            try recoveryGuard.start(executable: executable)
        } catch { errorMessage = "恢复进程启动失败：\(error.localizedDescription)" }
    }

    func activate(_ profile: DisplayProfile, reportFailure: Bool = true,
                  completion: ((Result<DisplayProfile, Error>) -> Void)? = nil) {
        if let reason = activationUnavailableReason {
            let error = DisplayFailure(reason)
            if reportFailure { errorMessage = error.localizedDescription }
            completion?(.failure(error))
            return
        }
        performResult("正在切换到 \(profile.name)…", reportFailure: reportFailure) {
            try self.session.activate(profile)
        } completion: { [weak self] result in
            guard let self else {
                completion?(.failure(DisplayFailure("应用已退出。")))
                return
            }
            switch result {
            case .success:
                if !self.busy, !self.terminating {
                    self.status = "\(profile.name)  \(profile.label)"
                }
                completion?(.success(profile))
            case .failure(let error):
                completion?(.failure(error))
            }
        }
    }
    func restore(reportFailure: Bool = true, completion: ((Bool) -> Void)? = nil) {
        restoreResult(reportFailure: reportFailure) { result in
            if case .success = result { completion?(true) } else { completion?(false) }
        }
    }
    func restoreResult(reportFailure: Bool = true, completion: ((Result<Void, Error>) -> Void)? = nil) {
        // Emergency restoration is allowed while another transition is in progress; serial queue orders it.
        performResult("正在恢复物理屏…", reportFailure: reportFailure) {
            try self.session.restore()
        } completion: { [weak self] result in
            switch result {
            case .success:
                self?.status = "使用原屏幕"
                self?.startRecoveryGuard()
                completion?(.success(()))
            case .failure(let error):
                completion?(.failure(error))
            }
        }
    }

    private var activationUnavailableReason: String? {
        if terminating { return "应用正在退出。" }
        if busy { return "当前正在执行显示切换或恢复，请稍后重试。" }
        if recoveryRequired { return "上次恢复尚未完成，请先恢复物理屏，再切换虚拟屏。" }
        if !APIsAvailable { return "当前系统不支持所需私有显示接口。" }
        if !guardReady { return "独立恢复进程未就绪，暂不可切换。" }
        return nil
    }

    private var editUnavailableReason: String? {
        if terminating { return "应用正在退出。" }
        if busy { return "当前正在执行显示切换或恢复，请稍后重试。" }
        if !configurationReadable { return "无法读取虚拟屏配置，请先检查 profiles.json。" }
        return nil
    }

    func statusSnapshot() -> AppStatusInfo {
        let displays = (try? driver.snapshot().map(DisplaySnapshotInfo.init)) ?? []
        let record = try? files.readRecovery()
        return AppStatusInfo(
            appRunning: true,
            status: status,
            activeProfile: active.map { ProfileInfo($0, activeProfile: $0) },
            busy: busy,
            guardReady: guardReady,
            recoveryRequired: recoveryRequired,
            apisAvailable: APIsAvailable,
            configurationReadable: configurationReadable,
            profilesCount: profiles.count,
            displays: displays,
            hasPendingRecovery: record != nil,
            recoveryTargets: record?.disabled.map(\.id) ?? []
        )
    }

    func handleControlRequest(_ request: ControlRequest, onQuit: @escaping () -> Void,
                              reply: @escaping (ControlResponse) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                reply(.failure("MinimalDisplay 已退出。"))
                return
            }
            switch request.action {
            case .status:
                reply(ControlResponse(ok: true, status: self.statusSnapshot()))

            case .listProfiles:
                let list = self.profiles.map { ProfileInfo($0, activeProfile: self.active) }
                reply(ControlResponse(ok: true, profiles: list))

            case .addProfile:
                if let reason = self.editUnavailableReason {
                    reply(.failure(reason)); return
                }
                guard let name = request.name, let width = request.width, let height = request.height else {
                    reply(.failure("添加虚拟屏需要提供名称、宽度和高度。")); return
                }
                do {
                    let profile = try DisplayProfile(name: name, width: width, height: height, hiDPI: request.hiDPI ?? false).validated()
                    var updated = self.profiles
                    updated.append(profile)
                    try self.store.save(updated)
                    self.profiles = updated
                    reply(ControlResponse(ok: true, message: "已添加虚拟屏「\(profile.name)」。",
                                          profile: ProfileInfo(profile, activeProfile: self.active)))
                } catch {
                    reply(.failure(error.localizedDescription))
                }

            case .updateProfile:
                if let reason = self.editUnavailableReason {
                    reply(.failure(reason)); return
                }
                guard let target = request.target else {
                    reply(.failure("请指定要编辑的虚拟屏名称或 ID。")); return
                }
                do {
                    var profile = try ProfileResolver.resolve(target, in: self.profiles)
                    if let name = request.name { profile.name = name }
                    if let width = request.width { profile.width = width }
                    if let height = request.height { profile.height = height }
                    if let hiDPI = request.hiDPI { profile.hiDPI = hiDPI }
                    let validated = try profile.validated()
                    var updated = self.profiles
                    if let index = updated.firstIndex(where: { $0.id == validated.id }) {
                        updated[index] = validated
                    }
                    try self.store.save(updated)
                    self.profiles = updated
                    reply(ControlResponse(ok: true, message: "已更新虚拟屏「\(validated.name)」。",
                                          profile: ProfileInfo(validated, activeProfile: self.active)))
                } catch {
                    reply(.failure(error.localizedDescription))
                }

            case .removeProfile:
                if let reason = self.editUnavailableReason {
                    reply(.failure(reason)); return
                }
                guard let target = request.target else {
                    reply(.failure("请指定要删除的虚拟屏名称或 ID。")); return
                }
                do {
                    let profile = try ProfileResolver.resolve(target, in: self.profiles)
                    guard self.active?.id != profile.id else {
                        reply(.failure("请先恢复物理屏，再删除正在使用的配置。")); return
                    }
                    let updated = self.profiles.filter { $0.id != profile.id }
                    try self.store.save(updated)
                    self.profiles = updated
                    reply(ControlResponse(ok: true, message: "已删除虚拟屏「\(profile.name)」。",
                                          profile: ProfileInfo(profile)))
                } catch {
                    reply(.failure(error.localizedDescription))
                }

            case .moveProfile:
                if let reason = self.editUnavailableReason {
                    reply(.failure(reason)); return
                }
                guard let target = request.target, let direction = request.direction else {
                    reply(.failure("请指定要移动的虚拟屏和方向（up/down）。")); return
                }
                do {
                    let profile = try ProfileResolver.resolve(target, in: self.profiles)
                    self.profiles = try self.store.move(id: profile.id, by: direction.offset, in: self.profiles)
                    let list = self.profiles.map { ProfileInfo($0, activeProfile: self.active) }
                    reply(ControlResponse(ok: true, message: "已移动虚拟屏「\(profile.name)」。",
                                          profiles: list,
                                          profile: ProfileInfo(profile, activeProfile: self.active)))
                } catch {
                    reply(.failure(error.localizedDescription))
                }

            case .activate:
                let profile: DisplayProfile
                do {
                    if let target = request.target {
                        profile = try ProfileResolver.resolve(target, in: self.profiles)
                    } else if let width = request.width, let height = request.height {
                        let name = request.name ?? "虚拟屏 \(width)×\(height)"
                        profile = try DisplayProfile(name: name, width: width, height: height, hiDPI: request.hiDPI ?? false).validated()
                    } else {
                        reply(.failure("请指定虚拟屏配置名称/ID，或提供 --width 与 --height。")); return
                    }
                } catch {
                    reply(.failure(error.localizedDescription)); return
                }
                self.files.log("Activate requested: cli (\(profile.name) \(profile.label))")
                self.activate(profile, reportFailure: false) { [weak self] result in
                    guard let self else {
                        reply(.failure("MinimalDisplay 已退出。")); return
                    }
                    switch result {
                    case .success(let activated):
                        reply(ControlResponse(ok: true,
                                              message: "已切换到 \(activated.name)（\(activated.label)）。",
                                              status: self.statusSnapshot(),
                                              profile: ProfileInfo(activated, activeProfile: self.active)))
                    case .failure(let error):
                        reply(.failure(error.localizedDescription))
                    }
                }

            case .restore:
                self.files.log("Restore requested: cli")
                self.restoreResult(reportFailure: false) { [weak self] result in
                    guard let self else {
                        reply(.failure("MinimalDisplay 已退出。")); return
                    }
                    switch result {
                    case .success:
                        self.files.log("Restore request completed: cli, success=true")
                        reply(ControlResponse(ok: true, message: "原屏幕已恢复。", status: self.statusSnapshot()))
                    case .failure(let error):
                        self.files.log("Restore request completed: cli, success=false")
                        reply(.failure(error.localizedDescription))
                    }
                }

            case .quit:
                self.files.log("Quit requested: cli")
                reply(ControlResponse(ok: true, message: "正在退出 MinimalDisplay。"))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { onQuit() }
            }
        }
    }
    func save(_ input: DisplayProfile) -> Bool {
        guard canEdit else { return false }
        do {
            let profile = try input.validated()
            var updated = profiles
            if let i = updated.firstIndex(where: { $0.id == profile.id }) { updated[i] = profile } else { updated.append(profile) }
            try store.save(updated)
            profiles = updated
            return true
        } catch { errorMessage = error.localizedDescription; return false }
    }
    func delete(_ profile: DisplayProfile) {
        guard canEdit else { return }
        guard active?.id != profile.id else { errorMessage = "请先恢复物理屏，再删除正在使用的配置。"; return }
        do {
            let updated = profiles.filter { $0.id != profile.id }
            try store.save(updated); profiles = updated
        } catch { errorMessage = error.localizedDescription }
    }

    func move(_ profile: DisplayProfile, by offset: Int) {
        guard canEdit else { return }
        do {
            profiles = try store.move(id: profile.id, by: offset, in: profiles)
        } catch { errorMessage = error.localizedDescription }
    }

    private var operations = 0
    private func perform(_ message: String, reportFailure: Bool = true, _ work: @escaping () throws -> Void,
                         completion: ((Bool) -> Void)? = nil) {
        performResult(message, reportFailure: reportFailure, work) { result in
            if case .success = result { completion?(true) } else { completion?(false) }
        }
    }
    private func performResult(_ message: String, reportFailure: Bool = true, _ work: @escaping () throws -> Void,
                               completion: ((Result<Void, Error>) -> Void)? = nil) {
        operations += 1; busy = true; status = message
        worker.async {
            let result = Result { try work() }
            let active = self.session.current
            let recoveryRequired = self.session.recoveryRequired || self.session.stalled
            DispatchQueue.main.async {
                self.operations -= 1; self.busy = self.operations > 0; self.active = active
                self.recoveryRequired = recoveryRequired
                if case .failure(let error) = result {
                    self.status = "恢复或切换未完成"
                    self.files.log(error.localizedDescription)
                    if reportFailure { self.errorMessage = error.localizedDescription }
                }
                completion?(result)
            }
        }
    }

    /// Best-effort cleanup. The caller exits on either result and enforces an 8-second limit.
    func shutdown(completion: @escaping (Bool) -> Void) {
        terminating = true
        restore(reportFailure: false) { [weak self] success in
            guard let self else { return }
            if success {
                self.recoveryGuard.stop()
                self.heartbeatTimer?.invalidate()
                completion(true)
            } else {
                completion(false)
            }
        }
    }
}
