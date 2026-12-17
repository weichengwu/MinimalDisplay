import XCTest
import Darwin
@testable import DisplayCore

final class ControlIPCTests: XCTestCase {
    private func makeShortTempDir() throws -> URL {
        // Keep Unix socket paths comfortably under sun_path's 104-byte limit.
        let dir = URL(fileURLWithPath: "/tmp/md-ipc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testUnixSocketRoundTripAndPermissions() throws {
        let dir = try makeShortTempDir()
        let files = StateFiles(directory: dir)
        let profile = DisplayProfile(name: "桌面", width: 1920, height: 1080, hiDPI: true)

        let server = ControlServer(files: files) { request, reply in
            switch request.action {
            case .listProfiles:
                reply(ControlResponse(ok: true, profiles: [ProfileInfo(profile, activeProfile: profile)]))
            case .activate:
                reply(ControlResponse(ok: true, message: "switched \(request.target ?? "")", profile: ProfileInfo(profile, activeProfile: profile)))
            default:
                reply(.failure("unexpected action: \(request.action.rawValue)"))
            }
        }
        try server.start()
        defer { server.stop() }

        let attrs = try FileManager.default.attributesOfItem(atPath: server.socketURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        let client = ControlClient(files: files)
        let listResp = try client.send(ControlRequest(action: .listProfiles), timeout: 5)
        XCTAssertTrue(listResp.ok)
        XCTAssertEqual(listResp.profiles?.count, 1)
        XCTAssertEqual(listResp.profiles?.first?.name, "桌面")
        XCTAssertEqual(listResp.profiles?.first?.active, true)
        XCTAssertEqual(listResp.profiles?.first?.pixelWidth, 3840)

        let actResp = try client.send(ControlRequest(action: .activate, target: "桌面"), timeout: 5)
        XCTAssertTrue(actResp.ok)
        XCTAssertEqual(actResp.message, "switched 桌面")

        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: server.socketURL.path))
        XCTAssertThrowsError(try client.send(ControlRequest(action: .status), timeout: 2)) { error in
            XCTAssertEqual(error as? ControlClientError, .notRunning)
        }
    }

    func testProfileResolverMatchingAndDisambiguation() throws {
        let p1 = DisplayProfile(name: "Tablet", width: 1180, height: 820, hiDPI: true)
        let p2 = DisplayProfile(name: "Desktop", width: 1920, height: 1080, hiDPI: false)
        let dup1 = DisplayProfile(name: "Work", width: 1920, height: 1080)
        let dup2 = DisplayProfile(name: "Work", width: 2560, height: 1440)
        let list = [p1, p2, dup1, dup2]

        XCTAssertEqual(try ProfileResolver.resolve(p1.id.uuidString, in: list).id, p1.id)
        XCTAssertEqual(try ProfileResolver.resolve(p1.id.uuidString.lowercased(), in: list).id, p1.id)
        XCTAssertEqual(try ProfileResolver.resolve("Tablet", in: list).id, p1.id)
        XCTAssertEqual(try ProfileResolver.resolve("tablet", in: list).id, p1.id)
        XCTAssertThrowsError(try ProfileResolver.resolve("Work", in: list)) { error in
            XCTAssertTrue(error.localizedDescription.contains("多个同名"))
        }
        XCTAssertThrowsError(try ProfileResolver.resolve("Missing", in: list)) { error in
            XCTAssertTrue(error.localizedDescription.contains("找不到"))
        }
    }
}
